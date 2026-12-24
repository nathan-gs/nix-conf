#!/usr/bin/env python3
"""Incremental InsightFace photo tagger -> native PhotoPrism labels (person-<name>, has-face)."""
import json
import os
import re
import sqlite3
import sys
import time
import unicodedata
import urllib.request
from datetime import datetime

import numpy as np
from PIL import Image

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from face_engine import FaceEngine

WORK_DIR = os.environ.get("FT_WORK_DIR", "/var/lib/face-tagger")
MODEL_DIR = os.environ.get("FT_MODEL_DIR", f"{WORK_DIR}/models")
THUMB_ROOT = os.environ.get("FT_THUMB_ROOT", "/var/lib/photoprism/cache/thumbnails")
DET_MODEL = f"{MODEL_DIR}/det_10g.onnx"
REC_MODEL = f"{MODEL_DIR}/glintr100.onnx"
REFS_NPZ = os.environ.get("FT_REFS_NPZ", f"{WORK_DIR}/refs_r100.npz")
IGNORED_NPZ = os.environ.get("FT_IGNORED_NPZ", f"{WORK_DIR}/ignored.npz")
IGNORE_THR = float(os.environ.get("FT_IGNORE_THR", "0.65"))
STATE_DB = f"{WORK_DIR}/state.db"
PHOTOS_TSV = os.environ.get("FT_PHOTOS_TSV", f"{WORK_DIR}/all_photos.tsv")
API = os.environ.get("FT_API", "http://127.0.0.1:2342/api/v1")

DET_THR = 0.55
MATCH_THR = 0.45
MARGIN_THR = 0.05
STRONG_THR = 0.55
UNKNOWN_MIN_DET = 0.70
UNKNOWN_MIN_PX = 24
THREADS = int(os.environ.get("FT_THREADS", "2"))
def load_people_config(work_dir: str) -> dict:
    path = f"{work_dir}/people.json"
    if not os.path.isfile(path):
        return {}
    with open(path, "r", encoding="utf-8") as f:
        return json.load(f)


def _parse_birth_ym(val) -> tuple[int, int]:
    s = str(val).strip()
    if "-" in s:
        parts = s.split("-", 1)
        return int(parts[0]), int(parts[1])
    return int(s), 1


_PEOPLE_CFG = load_people_config(WORK_DIR)
MIN_BIRTH_YM: dict[str, tuple[int, int]] = {
    str(k): _parse_birth_ym(v) for k, v in (_PEOPLE_CFG.get("min_birth_year") or {}).items()
}
MIN_BIRTH_YEAR: dict[str, int] = {k: ym[0] for k, ym in MIN_BIRTH_YM.items()}


def log(msg: str):
    print(msg, flush=True)


def slugify_person(name: str) -> str:
    s = unicodedata.normalize("NFKD", name).encode("ascii", "ignore").decode("ascii")
    s = re.sub(r"[^a-z0-9]+", "-", s.lower()).strip("-")
    return f"person-{s}"


def api_get_json(path: str):
    url = f"{API}{path}"
    with urllib.request.urlopen(url, timeout=30) as resp:
        return json.loads(resp.read().decode("utf-8"))


def fetch_all_photos_api():
    """Fetch (photo_uid, file_hash, year) for all active images via PhotoPrism API."""
    rows = []
    seen = set()
    offset = 0
    page_size = 1000
    while True:
        batch = api_get_json(
            f"/photos?count={page_size}&offset={offset}&merged=true&type=image&order=newest"
        )
        if not batch:
            break
        for p in batch:
            uid = p.get("UID")
            fhash = p.get("Hash")
            yr = str(p.get("Year", ""))
            mo = str(p.get("Month", "1") or "1")
            if uid and fhash and uid not in seen:
                seen.add(uid)
                rows.append((uid, fhash, f"{yr}-{mo}"))
        offset += page_size
    return rows


def api_post_label(photo_uid: str, label_name: str, uncertainty: int = 10):
    url = f"{API}/photos/{photo_uid}/label"
    data = json.dumps({"Name": label_name, "Uncertainty": uncertainty}).encode("utf-8")
    req = urllib.request.Request(url, data=data, method="POST")
    req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=15) as resp:
        resp.read()


CORE_FAMILY: set[str] = set(_PEOPLE_CFG.get("core_family") or [])
EXTENDED_FAMILY: set[str] = set(_PEOPLE_CFG.get("extended_family") or [])
WORK_PEOPLE: set[str] = set(_PEOPLE_CFG.get("work_people") or [])


def format_people_names(names: list[str]) -> str:
    if not names:
        return ""
    name_set = set(names)
    others = [n for n in names if n not in CORE_FAMILY]
    core_present = [n for n in names if n in CORE_FAMILY]

    def join_list(items: list[str]) -> str:
        if len(items) == 1:
            return items[0]
        if len(items) == 2:
            return f"{items[0]} & {items[1]}"
        return ", ".join(items[:-1]) + f" & {items[-1]}"

    def group_word(people: list[str]) -> str:
        if all(n in EXTENDED_FAMILY for n in people):
            return "family"
        if all(n in WORK_PEOPLE for n in people):
            return "collaborators"
        return "friends"

    # Full core family present -> collapse to "Family"
    if CORE_FAMILY.issubset(name_set):
        if not others:
            return "Family"
        if len(others) <= 2:
            return join_list(["Family"] + others)
        gw = group_word(others)
        return "Family & relatives" if gw == "family" else f"Family & {gw}"

    # Up to 3 people: list every name explicitly
    if len(names) <= 3:
        return join_list(names)

    # Larger groups (> 3 people): keep core family named, summarize the rest
    gw = group_word(others)
    if core_present:
        return f"{join_list(core_present)} & {gw}"

    if gw == "family":
        return "Extended family"
    if gw == "collaborators":
        return "Collaborators"
    return "Group"


def fix_person_title(photo_uid: str, slug_to_name: dict[str, str]):
    """Replace PhotoPrism 'Person-*' title prefix or fill completely empty titles with tagged people."""
    detail = api_get_json(f"/photos/{photo_uid}")
    title = (detail.get("Title") or "").strip()
    if title and not title.lower().startswith("person-"):
        return False
    person_slugs = sorted(
        l["Label"]["Slug"]
        for l in (detail.get("Labels") or [])
        if l.get("Label") and l["Label"].get("Slug", "").startswith("person-")
    )
    if not person_slugs:
        return False
    display_names = [
        slug_to_name.get(s) or s[len("person-"):].replace("-", " ").title()
        for s in person_slugs
    ]
    people_str = format_people_names(display_names)
    if " / " in title:
        _, rest = title.split(" / ", 1)
        new_title = f"{people_str} / {rest}"
    elif not title and int(detail.get("Year") or 0) > 1900:
        new_title = f"{people_str} / {int(detail['Year'])}"
    else:
        new_title = people_str
    if len(new_title) > 100:
        new_title = new_title[:97].rstrip() + "..."
    req = urllib.request.Request(
        f"{API}/photos/{photo_uid}",
        data=json.dumps({"Title": new_title, "TitleSrc": "manual"}).encode("utf-8"),
        method="PUT",
    )
    req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=15) as resp:
        resp.read()
    return True


def init_db():
    conn = sqlite3.connect(STATE_DB)
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("""
        CREATE TABLE IF NOT EXISTS processed (
            photo_uid TEXT PRIMARY KEY,
            face_count INTEGER,
            labels_json TEXT,
            ts TEXT
        )
    """)
    conn.execute("""
        CREATE TABLE IF NOT EXISTS unknown_faces (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            photo_uid TEXT,
            det_score REAL,
            box_px INTEGER,
            embedding BLOB
        )
    """)
    conn.commit()
    return conn


def match_embedding(
    emb: np.ndarray,
    ref_embs: np.ndarray,
    ref_names: np.ndarray,
    face_px: int = 100,
    photo_year: int = 0,
    ref_years: np.ndarray | None = None,
    photo_month: int = 1,
):
    raw_sims = ref_embs @ emb
    adj_sims = raw_sims
    if photo_year > 1900 and ref_years is not None:
        # Gentle year-proximity nudge for ranking & margin (raw similarity still gates thresholds).
        adj_sims = raw_sims.copy()
        valid = ref_years > 1900
        diff = np.abs(ref_years - photo_year)
        adj_sims[valid & (diff == 0)] += 0.02
        adj_sims[valid & (diff == 1)] += 0.01
        adj_sims[valid & (diff >= 4)] -= 0.01

    order = np.argsort(adj_sims)[::-1]
    best_person = None
    best_adj = -1.0
    best_sim = -1.0
    second_adj = -1.0
    seen_best = False
    for idx in order[:40]:
        p = str(ref_names[idx])
        # Birth year/month sanity guard (prevents pre-birth sibling/cousin mix-ups)
        min_ym = MIN_BIRTH_YM.get(p)
        if min_ym and photo_year > 1900 and (photo_year, photo_month or 1) < min_ym:
            continue
        sa = float(adj_sims[idx])
        if not seen_best:
            best_person = p
            best_adj = sa
            best_sim = float(raw_sims[idx])
            seen_best = True
        elif p != best_person:
            second_adj = sa
            break
    if best_person is None:
        return None, -1.0
    top5_names = {str(ref_names[idx]) for idx in order[:5]}
    top5_unanimous = (len(top5_names) == 1 and best_person in top5_names)
    margin = best_adj - second_adj

    if best_sim >= STRONG_THR:
        return best_person, best_sim
    if best_sim >= MATCH_THR and margin >= MARGIN_THR:
        return best_person, best_sim
    # Allow 0.40+ when all top-5 nearest reference embeddings agree unanimously.
    if top5_unanimous and best_sim >= 0.40:
        return best_person, best_sim
    # Allow 0.38+ when all top-5 agree unanimously with a clear margin (>= 0.08)
    # over the second-best person (catches side angles / expressions of known family).
    if top5_unanimous and best_sim >= 0.38 and margin >= 0.08:
        return best_person, best_sim
    return None, best_sim


def main():
    limit = int(os.environ.get("FT_LIMIT", "0"))
    dry_run = os.environ.get("FT_DRY_RUN", "0") == "1"

    if not os.path.isfile(REFS_NPZ) or not os.path.isfile(DET_MODEL) or not os.path.isfile(REC_MODEL):
        log(f"Missing models or refs.npz in {WORK_DIR}; nothing to do.")
        return

    log(f"Starting InsightFace photo tagger (work_dir={WORK_DIR}, limit={limit}, dry_run={dry_run})")
    refs = np.load(REFS_NPZ, allow_pickle=False)
    ref_embs = refs["embs"].astype(np.float32)
    ref_names = refs["names"]
    ref_years = np.array([int(y) if str(y).isdigit() else -1 for y in refs["years"]], dtype=np.int32)
    slug_map = {str(n): slugify_person(str(n)) for n in set(ref_names.tolist())}
    slug_to_name = {v: k for k, v in slug_map.items()}
    log(f"Loaded {len(ref_embs)} reference embeddings for {len(slug_map)} people")
    ignored_embs = None
    if os.path.isfile(IGNORED_NPZ):
        ign = np.load(IGNORED_NPZ, allow_pickle=False)
        if "embs" in ign and len(ign["embs"]) > 0:
            ignored_embs = ign["embs"].astype(np.float32)
            log(f"Loaded {len(ignored_embs)} ignored embeddings from {IGNORED_NPZ}")

    conn = init_db()
    done = {r[0] for r in conn.execute("SELECT photo_uid FROM processed")}
    log(f"Already processed in state.db: {len(done)}")

    rows = []
    if os.path.isfile(PHOTOS_TSV):
        with open(PHOTOS_TSV, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                parts = line.rstrip("\n").split("\t")
                if len(parts) < 3:
                    continue
                uid, fhash, yr = parts[0], parts[1], parts[2]
                if uid in done:
                    continue
                rows.append((uid, fhash, yr))
                if limit and len(rows) >= limit:
                    break
    else:
        log("Fetching active image list from PhotoPrism API...")
        for uid, fhash, yr in fetch_all_photos_api():
            if uid in done:
                continue
            rows.append((uid, fhash, yr))
            if limit and len(rows) >= limit:
                break

    total = len(rows)
    log(f"Photos to process this run: {total}")
    if total == 0:
        conn.close()
        return

    engine = FaceEngine(DET_MODEL, REC_MODEL, det_size=640, threads=THREADS)
    t0 = time.time()
    n_proc = n_with_face = n_unknown = n_err = n_miss = 0
    person_hits = {}

    for i, (uid, fhash, yr) in enumerate(rows, 1):
        base_t = f"{THUMB_ROOT}/{fhash[0]}/{fhash[1]}/{fhash[2]}/{fhash}"
        tp = f"{base_t}_1280x1024_fit.jpg"
        if not os.path.isfile(tp):
            tp = f"{base_t}_720x720_fit.jpg"
        if not os.path.isfile(tp):
            n_miss += 1
            continue
        try:
            with Image.open(tp) as im:
                im = im.convert("RGB")
            results = engine.detect_and_embed(im, score_thr=DET_THR)
        except Exception:
            n_err += 1
            continue

        labels = set()
        has_unknown = False
        if results:
            n_with_face += 1
            try:
                if "-" in str(yr):
                    ys, ms = str(yr).split("-", 1)
                    iyr, imo = int(ys), int(ms or 1)
                else:
                    iyr, imo = int(yr), 1
            except ValueError:
                iyr, imo = 0, 1
            for box, sc, emb in results:
                bw = int(min(box[2] - box[0], box[3] - box[1]))
                if bw < UNKNOWN_MIN_PX:
                    continue
                person, sim = match_embedding(
                    emb, ref_embs, ref_names, face_px=bw, photo_year=iyr, ref_years=ref_years, photo_month=imo
                )
                if person and (sc >= UNKNOWN_MIN_DET or sim >= STRONG_THR):
                    labels.add(slug_map[person])
                    person_hits[person] = person_hits.get(person, 0) + 1
                elif not person:
                    if sc >= UNKNOWN_MIN_DET and bw >= UNKNOWN_MIN_PX:
                        if ignored_embs is not None and float(np.max(ignored_embs @ emb)) >= IGNORE_THR:
                            continue
                        n_unknown += 1
                        has_unknown = True
                        if not dry_run:
                            conn.execute(
                                "INSERT INTO unknown_faces (photo_uid, det_score, box_px, embedding) VALUES (?, ?, ?, ?)",
                                (uid, float(sc), bw, emb.astype(np.float16).tobytes()),
                            )
            if has_unknown:
                labels.add("has-unknown")
            labels.add("has-face")

        # Post person-* labels first; has-unknown and has-face strictly last (and higher uncertainty
        # so they never take over PhotoPrism's photo title).
        ordered_labels = sorted(l for l in labels if l not in ("has-unknown", "has-face"))
        if "has-unknown" in labels:
            ordered_labels.append("has-unknown")
        if "has-face" in labels:
            ordered_labels.append("has-face")

        if ordered_labels and not dry_run:
            for lbl in ordered_labels:
                unc = 50 if lbl in ("has-unknown", "has-face") else 25
                try:
                    api_post_label(uid, lbl, uncertainty=unc)
                except Exception as e:
                    n_err += 1
                    if n_err <= 20:
                        log(f"WARN label {uid} -> {lbl}: {e}")
            try:
                fix_person_title(uid, slug_to_name)
            except Exception as e:
                n_err += 1
                if n_err <= 20:
                    log(f"WARN title {uid}: {e}")

        if not dry_run:
            conn.execute(
                "INSERT OR REPLACE INTO processed (photo_uid, face_count, labels_json, ts) VALUES (?, ?, ?, ?)",
                (uid, len(results), json.dumps(sorted(labels)), datetime.now().isoformat(timespec="seconds")),
            )
            conn.commit()

        n_proc += 1
        if n_proc % 200 == 0:
            elapsed = time.time() - t0
            rate = n_proc / elapsed if elapsed > 0 else 0
            eta_m = ((total - i) / rate / 60.0) if rate > 0 else 0
            log(
                f"Progress: {i}/{total} (proc={n_proc}, faces={n_with_face}, unknown={n_unknown}, "
                f"miss={n_miss}, err={n_err}) yr={yr} rate={rate:.2f} img/s ETA={eta_m:.0f}m"
            )

    if not dry_run:
        conn.commit()
    conn.close()

    top = sorted(person_hits.items(), key=lambda x: -x[1])[:20]
    log(f"DONE! proc={n_proc}, with_face={n_with_face}, unknown_saved={n_unknown}, miss={n_miss}, err={n_err} in {time.time()-t0:.1f}s")
    if top:
        log("Top matched people: " + ", ".join(f"{k}={v}" for k, v in top))


if __name__ == "__main__":
    main()
