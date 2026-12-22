#!/usr/bin/env python3
"""Lightweight pure-NumPy/Pillow InsightFace SCRFD + ArcFace ONNX engine."""
import numpy as np
import onnxruntime as ort
from PIL import Image

# Standard ArcFace 112x112 5-point reference landmarks
ARCFACE_DST = np.array([
    [38.2946, 51.6963],  # left eye
    [73.5318, 51.5014],  # right eye
    [56.0252, 71.7366],  # nose
    [41.5493, 92.3655],  # left mouth corner
    [70.7299, 92.2041],  # right mouth corner
], dtype=np.float32)


def umeyama_similarity(src: np.ndarray, dst: np.ndarray) -> np.ndarray:
    """Compute 2x3 similarity transform matrix mapping src (5,2) -> dst (5,2)."""
    num = src.shape[0]
    src_mean = src.mean(axis=0)
    dst_mean = dst.mean(axis=0)
    src_demean = src - src_mean
    dst_demean = dst - dst_mean
    A = dst_demean.T @ src_demean / num
    d = np.ones((2,), dtype=np.float64)
    if np.linalg.det(A) < 0:
        d[1] = -1
    U, S, Vt = np.linalg.svd(A)
    rank = np.linalg.matrix_rank(A)
    T = np.eye(3, dtype=np.float64)
    if rank == 0:
        return T[:2]
    if rank == 1:
        if np.linalg.det(U) * np.linalg.det(Vt) > 0:
            T[:2, :2] = U @ Vt
        else:
            s = d[1]
            d[1] = -1
            T[:2, :2] = U @ np.diag(d) @ Vt
            d[1] = s
    else:
        T[:2, :2] = U @ np.diag(d) @ Vt
    var_src = (src_demean ** 2).sum() / num
    scale = (S @ d) / (var_src + 1e-12)
    T[:2, :2] *= scale
    T[:2, 2] = dst_mean - T[:2, :2] @ src_mean
    return T


def align_face_112(im: Image.Image, kps: np.ndarray) -> Image.Image:
    """Warp RGB PIL Image using 5-point landmarks -> 112x112 aligned crop."""
    T = umeyama_similarity(kps.astype(np.float64), ARCFACE_DST.astype(np.float64))
    T_inv = np.linalg.inv(T)
    coeffs = (T_inv[0, 0], T_inv[0, 1], T_inv[0, 2],
              T_inv[1, 0], T_inv[1, 1], T_inv[1, 2])
    return im.transform((112, 112), Image.AFFINE, coeffs, resample=Image.BILINEAR)


def nms(boxes: np.ndarray, scores: np.ndarray, iou_thr: float = 0.4):
    x1, y1, x2, y2 = boxes[:, 0], boxes[:, 1], boxes[:, 2], boxes[:, 3]
    areas = (x2 - x1 + 1) * (y2 - y1 + 1)
    order = scores.argsort()[::-1]
    keep = []
    while order.size > 0:
        i = order[0]
        keep.append(int(i))
        xx1 = np.maximum(x1[i], x1[order[1:]])
        yy1 = np.maximum(y1[i], y1[order[1:]])
        xx2 = np.minimum(x2[i], x2[order[1:]])
        yy2 = np.minimum(y2[i], y2[order[1:]])
        w = np.maximum(0.0, xx2 - xx1 + 1)
        h = np.maximum(0.0, yy2 - yy1 + 1)
        inter = w * h
        ovr = inter / (areas[i] + areas[order[1:]] - inter + 1e-12)
        inds = np.where(ovr <= iou_thr)[0]
        order = order[inds + 1]
    return keep


class FaceEngine:
    def __init__(self, det_path: str, rec_path: str, det_size: int = 640, threads: int = 2):
        so = ort.SessionOptions()
        so.intra_op_num_threads = threads
        so.inter_op_num_threads = 1
        so.log_severity_level = 3
        self.det_sess = ort.InferenceSession(det_path, sess_options=so, providers=["CPUExecutionProvider"])
        self.rec_sess = ort.InferenceSession(rec_path, sess_options=so, providers=["CPUExecutionProvider"])
        self.det_input = self.det_sess.get_inputs()[0].name
        self.rec_input = self.rec_sess.get_inputs()[0].name
        self.det_size = det_size
        self.strides = (8, 16, 32)
        self.num_anchors = 2
        self._anchor_cache = {}

    def _anchors(self, h, w, stride):
        key = (h, w, stride)
        if key not in self._anchor_cache:
            ys, xs = np.mgrid[:h, :w]
            centers = np.stack([xs, ys], axis=-1).astype(np.float32) * stride
            centers = np.stack([centers] * self.num_anchors, axis=2).reshape(-1, 2)
            self._anchor_cache[key] = centers
        return self._anchor_cache[key]

    def detect(self, im: Image.Image, score_thr: float = 0.5, iou_thr: float = 0.4):
        """Return list of (bbox_xyxy, score, kps_5x2) in original image coordinates."""
        orig_w, orig_h = im.size
        im_ratio = float(orig_h) / orig_w
        if im_ratio > 1.0:
            new_h = self.det_size
            new_w = max(1, int(new_h / im_ratio))
        else:
            new_w = self.det_size
            new_h = max(1, int(new_w * im_ratio))
        det_scale = float(new_h) / orig_h
        resized = im.resize((new_w, new_h), Image.BILINEAR)
        canvas = Image.new("RGB", (self.det_size, self.det_size), (0, 0, 0))
        canvas.paste(resized, (0, 0))

        blob = (np.asarray(canvas, dtype=np.float32) - 127.5) / 128.0
        blob = blob.transpose(2, 0, 1)[None, ...]
        outs = self.det_sess.run(None, {self.det_input: blob})

        scores_list, bboxes_list, kpss_list = [], [], []
        for idx, stride in enumerate(self.strides):
            scores = outs[idx].reshape(-1)
            bbox_preds = outs[idx + 3].reshape(-1, 4) * stride
            kps_preds = outs[idx + 6].reshape(-1, 10) * stride
            fh = self.det_size // stride
            fw = self.det_size // stride
            ac = self._anchors(fh, fw, stride)
            pos = np.where(scores >= score_thr)[0]
            if pos.size == 0:
                continue
            sc = scores[pos]
            bp = bbox_preds[pos]
            kp = kps_preds[pos]
            acp = ac[pos]
            x1 = acp[:, 0] - bp[:, 0]
            y1 = acp[:, 1] - bp[:, 1]
            x2 = acp[:, 0] + bp[:, 2]
            y2 = acp[:, 1] + bp[:, 3]
            boxes = np.stack([x1, y1, x2, y2], axis=-1)
            kps = np.empty((pos.size, 5, 2), dtype=np.float32)
            for k in range(5):
                kps[:, k, 0] = acp[:, 0] + kp[:, k * 2]
                kps[:, k, 1] = acp[:, 1] + kp[:, k * 2 + 1]
            scores_list.append(sc)
            bboxes_list.append(boxes)
            kpss_list.append(kps)

        if not scores_list:
            return []
        all_scores = np.concatenate(scores_list)
        all_boxes = np.concatenate(bboxes_list) / det_scale
        all_kps = np.concatenate(kpss_list) / det_scale
        keep = nms(all_boxes, all_scores, iou_thr)
        return [(all_boxes[i], float(all_scores[i]), all_kps[i]) for i in keep]

    def embed_crops(self, crops: list[Image.Image]) -> np.ndarray:
        """Compute L2-normalized (N, 512) ArcFace embeddings for 112x112 RGB PIL crops."""
        if not crops:
            return np.zeros((0, 512), dtype=np.float32)
        arr = np.stack([np.asarray(c, dtype=np.float32) for c in crops], axis=0)
        arr = (arr - 127.5) / 127.5
        arr = arr.transpose(0, 3, 1, 2)
        embs = self.rec_sess.run(None, {self.rec_input: arr})[0].astype(np.float32)
        norms = np.linalg.norm(embs, axis=1, keepdims=True) + 1e-12
        return embs / norms

    def detect_and_embed(self, im: Image.Image, score_thr: float = 0.5, return_crops: bool = False):
        dets = self.detect(im, score_thr=score_thr)
        if not dets:
            return []
        crops = [align_face_112(im, kps) for _, _, kps in dets]
        embs = self.embed_crops(crops)
        if return_crops:
            return [(dets[i][0], dets[i][1], embs[i], crops[i]) for i in range(len(dets))]
        return [(dets[i][0], dets[i][1], embs[i]) for i in range(len(dets))]


class ArcFaceEmbedder:
    """Standalone 112x112 -> 512-dim ArcFace ONNX embedder (e.g. glintr100.onnx)."""

    def __init__(self, rec_path: str, threads: int = 2):
        so = ort.SessionOptions()
        so.intra_op_num_threads = threads
        so.inter_op_num_threads = 1
        so.log_severity_level = 3
        self.sess = ort.InferenceSession(rec_path, sess_options=so, providers=["CPUExecutionProvider"])
        self.input_name = self.sess.get_inputs()[0].name

    def embed_crops(self, crops: list[Image.Image]) -> np.ndarray:
        if not crops:
            return np.zeros((0, 512), dtype=np.float32)
        arr = np.stack([np.asarray(c, dtype=np.float32) for c in crops], axis=0)
        arr = (arr - 127.5) / 127.5
        arr = arr.transpose(0, 3, 1, 2)
        embs = self.sess.run(None, {self.input_name: arr})[0].astype(np.float32)
        norms = np.linalg.norm(embs, axis=1, keepdims=True) + 1e-12
        return embs / norms
