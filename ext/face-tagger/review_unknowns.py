#!/usr/bin/env python3
"""Generate cropped-face contact sheet (PNG + HTML) for active unknown-NN clusters."""
import base64
import io
import json
import math
import os
import sqlite3
import sys
import urllib.request
from collections import Counter

import numpy as np
from PIL import Image, ImageDraw, ImageFont

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from face_engine import FaceEngine

WORK_DIR = os.environ.get("FT_WORK_DIR", "/var/lib/face-tagger")
MODEL_DIR = os.environ.get("FT_MODEL_DIR", f"{WORK_DIR}/models")
REFS_NPZ = os.environ.get("FT_REFS_NPZ", f"{WORK_DIR}/refs_r100.npz")
STATE_DB = f"{WORK_DIR}/state.db"
API = os.environ.get("FT_API", "http://127.0.0.1:2342/api/v1")
OUT_DIR = os.environ.get("FT_REVIEW_OUT_DIR", "/var/tmp/face-tagger")
THREADS = int(os.environ.get("FT_THREADS", "2"))

THUMB = 96
MAX_THUMBS = 4
CARD_W = 460
CARD_H = THUMB + 60
COLS = 3
PAD = 14


def api_get_json(path: str):
    with urllib.request.urlopen(f"{API}{path}", timeout=15) as resp:
        return json.loads(resp.read().decode("utf-8"))


def crop_face(im: Image.Image, bbox, size: int = THUMB, pad: float = 0.35) -> Image.Image:
    w_img, h_img = im.size
    x1, y1, x2, y2 = bbox
    w, h = x2 - x1, y2 - y1
    cx, cy = (x1 + x2) / 2, (y1 + y2) / 2
    side = max(w, h) * (1 + pad * 2)
    sx1 = max(0, int(cx - side / 2))
    sy1 = max(0, int(cy - side / 2))
    sx2 = min(w_img, int(cx + side / 2))
    sy2 = min(h_img, int(cy + side / 2))
    return im.crop((sx1, sy1, sx2, sy2)).resize((size, size), Image.LANCZOS)


def main():
    if not os.path.isfile(STATE_DB):
        print(f"No state.db found at {STATE_DB}")
        sys.exit(1)

    det_model = f"{MODEL_DIR}/det_10g.onnx"
    rec_model = f"{MODEL_DIR}/glintr100.onnx"
    eng = FaceEngine(det_model, rec_model, threads=THREADS)

    conn = sqlite3.connect(STATE_DB, timeout=60)
    conn.execute("PRAGMA busy_timeout=60000;")
    clusters = conn.execute(
        "SELECT cluster_slug, photo_count FROM unknown_clusters ORDER BY photo_count DESC"
    ).fetchall()
    if not clusters:
        print("No active unknown clusters found in state.db.")
        return

    refs = np.load(REFS_NPZ, allow_pickle=False)
    rembs = refs["embs"].astype(np.float32)
    rnames = [str(x) for x in refs["names"]]

    print(f"Generating review sheets for {len(clusters)} active unknown clusters...")

    img_cache: dict[str, tuple[Image.Image | None, list, tuple[int, str]]] = {}

    def get_photo_faces(uid: str):
        if uid in img_cache:
            return img_cache[uid]
        try:
            p = api_get_json(f"/photos/{uid}")
            h = p.get("Hash") or (p.get("Files") or [{}])[0].get("Hash")
            meta = (int(p.get("Year") or 0), str(p.get("Path") or ""))
            if not h:
                img_cache[uid] = (None, [], meta)
                return img_cache[uid]
            with urllib.request.urlopen(f"{API}/t/{h}/public/fit_1280", timeout=15) as r:
                im = Image.open(io.BytesIO(r.read())).convert("RGB")
            faces = eng.detect_and_embed(im, score_thr=0.55)
            img_cache[uid] = (im, faces, meta)
        except Exception:
            img_cache[uid] = (None, [], (0, ""))
        return img_cache[uid]

    rows_n = max(1, math.ceil(len(clusters) / COLS))
    canvas = Image.new(
        "RGB",
        (COLS * (CARD_W + PAD) + PAD, rows_n * (CARD_H + PAD) + PAD + 44),
        (24, 24, 28),
    )
    draw = ImageDraw.Draw(canvas)
    try:
        font_b = ImageFont.truetype("/run/current-system/sw/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", 14)
        font_s = ImageFont.truetype("/run/current-system/sw/share/fonts/truetype/dejavu/DejaVuSans.ttf", 11)
    except Exception:
        font_b = ImageFont.load_default()
        font_s = font_b

    draw.text(
        (PAD, 12),
        f"PhotoPrism Unknown Clusters Review ({len(clusters)} active clusters)",
        fill=(240, 240, 245),
        font=font_b,
    )

    html_cards = []
    for idx, (slug, cnt) in enumerate(clusters):
        rows = conn.execute(
            """
            SELECT m.photo_uid, uf.embedding, uf.det_score, uf.box_px
            FROM unknown_cluster_members m
            JOIN unknown_faces uf ON uf.id = m.face_id
            WHERE m.cluster_slug = ?
            ORDER BY uf.det_score DESC, uf.box_px DESC
            """,
            (slug,),
        ).fetchall()
        if not rows:
            continue
        embs = np.stack([np.frombuffer(r[1], dtype=np.float16).astype(np.float32) for r in rows], axis=0)
        embs /= np.linalg.norm(embs, axis=1, keepdims=True) + 1e-12
        centroid = embs.mean(axis=0)
        centroid /= np.linalg.norm(centroid) + 1e-12
        sims = rembs @ centroid
        bi = int(np.argmax(sims))
        top_name, top_sim = rnames[bi], float(sims[bi])

        crops = []
        years, paths = set(), Counter()
        seen_u = set()
        for puid, emb_b, _, _ in rows:
            if puid in seen_u:
                continue
            seen_u.add(puid)
            fe = np.frombuffer(emb_b, dtype=np.float16).astype(np.float32)
            fe /= np.linalg.norm(fe) + 1e-12
            im, faces, (yr, pth) = get_photo_faces(puid)
            if yr > 1900:
                years.add(yr)
            if pth:
                paths[pth] += 1
            if im is not None and faces and len(crops) < MAX_THUMBS:
                best_f = max(faces, key=lambda f: float(f[2] @ fe))
                if float(best_f[2] @ fe) >= 0.45:
                    crops.append(crop_face(im, best_f[0], THUMB))
            if len(crops) >= MAX_THUMBS and len(seen_u) >= 8:
                break

        col = idx % COLS
        row = idx // COLS
        x = PAD + col * (CARD_W + PAD)
        y = 44 + PAD + row * (CARD_H + PAD)
        draw.rounded_rectangle([x, y, x + CARD_W, y + CARD_H], radius=8, fill=(38, 38, 44), outline=(70, 70, 80))

        yr_str = f"{min(years)}-{max(years)}" if len(years) > 1 else (str(next(iter(years))) if years else "?")
        top_path = (paths.most_common(1)[0][0] if paths else "")[:38]
        draw.text((x + 10, y + 8), f"{slug}  ({cnt} photos, {yr_str})", fill=(255, 220, 120), font=font_b)
        sim_col = (120, 230, 140) if top_sim >= 0.45 else (180, 180, 190)
        draw.text((x + 10, y + 26), f"closest: {top_name[:24]} ({top_sim:.2f}) | {top_path}", fill=sim_col, font=font_s)

        tx = x + 10
        ty = y + 48
        for c in crops:
            canvas.paste(c, (tx, ty))
            tx += THUMB + 10

        b64s = []
        for c in crops:
            buf = io.BytesIO()
            c.save(buf, format="JPEG", quality=85)
            b64s.append(base64.b64encode(buf.getvalue()).decode("ascii"))
        imgs_html = "".join(f'<img src="data:image/jpeg;base64,{b}">' for b in b64s)
        hi = "hi" if top_sim >= 0.45 else ""
        html_cards.append(
            f'<div class="card"><div class="hdr"><b>{slug}</b> ({cnt} photos, {yr_str})</div>'
            f'<div class="sub">closest: <span class="{hi}">{top_name} ({top_sim:.2f})</span> · {top_path}</div>'
            f'<div class="row">{imgs_html}</div>'
            f'<div class="cmd"><code>photoprism-face-rename {slug} "Name" &lt;group&gt;</code> · '
            f'<code>photoprism-face-ignore {slug} "note"</code></div></div>'
        )
        if (idx + 1) % 12 == 0 or (idx + 1) == len(clusters):
            print(f"  rendered {idx + 1}/{len(clusters)}", flush=True)

    os.makedirs(OUT_DIR, exist_ok=True)
    out_png = os.path.join(OUT_DIR, "unknown-review.png")
    out_html = os.path.join(OUT_DIR, "unknown-review.html")
    canvas.save(out_png)
    with open(out_html, "w", encoding="utf-8") as f:
        f.write(
            "<!doctype html><html><head><meta charset='utf-8'><title>Unknown Clusters Review</title>"
            "<style>body{background:#18181c;color:#eee;font-family:system-ui,sans-serif;padding:16px}"
            ".grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(440px,1fr));gap:12px}"
            ".card{background:#26262c;border:1px solid #444;border-radius:8px;padding:10px}"
            ".hdr{color:#ffd978;font-size:15px}.sub{color:#bbb;font-size:12px;margin:4px 0 8px}"
            ".hi{color:#78e68c;font-weight:600}.row{display:flex;gap:8px;margin-bottom:8px}"
            ".row img{width:96px;height:96px;object-fit:cover;border-radius:4px}"
            ".cmd{font-size:11px;color:#9aa}code{background:#1a1a1f;padding:2px 4px;border-radius:3px}</style></head>"
            f"<body><h2>Unknown Clusters Review ({len(clusters)} active clusters)</h2><div class='grid'>{''.join(html_cards)}</div></body></html>"
        )
    print(f"Saved {out_png} ({canvas.size[0]}x{canvas.size[1]})")
    print(f"Saved {out_html}")


if __name__ == "__main__":
    main()
