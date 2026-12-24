#!/usr/bin/env python3
"""Cluster unmatched face embeddings and rename clusters into known people."""
import json
import os
import re
import sqlite3
import sys
import unicodedata
import urllib.error
import urllib.request

import numpy as np

WORK_DIR = os.environ.get("FT_WORK_DIR", "/var/lib/face-tagger")
REFS_NPZ = os.environ.get("FT_REFS_NPZ", f"{WORK_DIR}/refs_r100.npz")
IGNORED_NPZ = os.environ.get("FT_IGNORED_NPZ", f"{WORK_DIR}/ignored.npz")
STATE_DB = f"{WORK_DIR}/state.db"
API = os.environ.get("FT_API", "http://127.0.0.1:2342/api/v1")

CLUSTER_THR = float(os.environ.get("FT_CLUSTER_THR", "0.58"))
MIN_PHOTOS = int(os.environ.get("FT_MIN_PHOTOS", "5"))
YEAR_WINDOW = int(os.environ.get("FT_CLUSTER_YEAR_WINDOW", "1"))
MIN_EVENTS = int(os.environ.get("FT_CLUSTER_MIN_EVENTS", "2"))


def slugify(name: str) -> str:
    s = unicodedata.normalize("NFKD", name).encode("ascii", "ignore").decode("ascii")
    return re.sub(r"[^a-z0-9]+", "-", s.lower()).strip("-")


def api_json(method: str, path: str, body=None):
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(f"{API}{path}", data=data, method=method)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode("utf-8"))


def init_cluster_tables(conn):
    conn.execute("""
        CREATE TABLE IF NOT EXISTS unknown_clusters (
            cluster_slug TEXT PRIMARY KEY,
            centroid BLOB,
            photo_count INTEGER
        )
    """)
    conn.execute("""
        CREATE TABLE IF NOT EXISTS unknown_cluster_members (
            cluster_slug TEXT,
            face_id INTEGER,
            photo_uid TEXT,
            PRIMARY KEY (cluster_slug, face_id)
        )
    """)
    conn.commit()


def fetch_photo_meta(target_uids: set[str]) -> dict[str, tuple[int, str, str]]:
    """Fetch (year, YYYY-MM-DD, path) per photo_uid from PhotoPrism API."""
    meta: dict[str, tuple[int, str, str]] = {}
    offset = 0
    page_size = 1000
    while len(meta) < len(target_uids):
        batch = api_json("GET", f"/photos?count={page_size}&offset={offset}&merged=true&type=image&order=newest")
        if not batch:
            break
        for p in batch:
            uid = p.get("UID")
            if uid in target_uids and uid not in meta:
                try:
                    yr = int(p.get("Year") or 0)
                except (TypeError, ValueError):
                    yr = 0
                yr = yr if yr > 1900 else 0
                ymd = f"{p.get('Year') or 0}-{p.get('Month') or 0}-{p.get('Day') or 0}"
                path = str(p.get("Path") or "")
                meta[uid] = (yr, ymd, path)
        offset += page_size
    return meta


def cmd_cluster():
    if not os.path.isfile(STATE_DB):
        print(f"No state.db found at {STATE_DB}")
        sys.exit(1)

    conn = sqlite3.connect(STATE_DB, timeout=60)
    conn.execute("PRAGMA busy_timeout=60000;")
    init_cluster_tables(conn)

    rows = conn.execute("SELECT id, photo_uid, embedding FROM unknown_faces").fetchall()
    if not rows:
        print("No unknown faces stored yet.")
        return

    ids = np.array([r[0] for r in rows], dtype=np.int64)
    uids = [r[1] for r in rows]
    embs = np.stack([np.frombuffer(r[2], dtype=np.float16).astype(np.float32) for r in rows], axis=0)
    embs /= (np.linalg.norm(embs, axis=1, keepdims=True) + 1e-12)

    uid_meta = fetch_photo_meta(set(uids)) if (YEAR_WINDOW >= 0 or MIN_EVENTS > 1) else {}
    face_years = [uid_meta[u][0] if u in uid_meta else 0 for u in uids]
    seed_thr = max(0.0, CLUSTER_THR - 0.03)

    print(
        f"Clustering {len(rows)} unknown face embeddings "
        f"(thr={CLUSTER_THR}, seed_thr={seed_thr:.2f}, year_window=±{YEAR_WINDOW}y, "
        f"min_photos={MIN_PHOTOS}, min_events={MIN_EVENTS})..."
    )

    # Greedy centroid clustering with fixed seed anchor + fixed capture-year window.
    # Prevents centroid drift from bridging lookalike siblings or multi-year age gaps.
    centroids = []
    seeds = []
    seed_years = []
    members = []
    for i in range(len(rows)):
        e = embs[i]
        fy = face_years[i]
        if centroids:
            sims = np.stack(centroids) @ e
            seed_sims = np.stack(seeds) @ e
            best = -1
            best_sim = -1.0
            for j in np.argsort(sims)[::-1]:
                sc = float(sims[j])
                if sc < CLUSTER_THR:
                    break
                if float(seed_sims[j]) < seed_thr:
                    continue
                sy = seed_years[j]
                if YEAR_WINDOW >= 0 and fy > 0 and sy > 0 and abs(fy - sy) > YEAR_WINDOW:
                    continue
                best = int(j)
                best_sim = sc
                break
            if best >= 0:
                members[best].append(i)
                c = centroids[best] * (len(members[best]) - 1) + e
                centroids[best] = c / (np.linalg.norm(c) + 1e-12)
                continue
        centroids.append(e.copy())
        seeds.append(e.copy())
        seed_years.append(fy)
        members.append([i])

    # Keep only clusters spanning >= MIN_PHOTOS unique photos AND >= MIN_EVENTS
    # distinct folders or capture days (hides single-event weddings/conferences while
    # keeping their embeddings in unknown_faces in case the person recurs later).
    big = []
    skipped_single_event = 0
    for c, mem in zip(centroids, members):
        uniq_uids = sorted({uids[idx] for idx in mem})
        if len(uniq_uids) < MIN_PHOTOS:
            continue
        if MIN_EVENTS > 1:
            days = {uid_meta[u][1] for u in uniq_uids if u in uid_meta and uid_meta[u][1]}
            paths = {uid_meta[u][2] for u in uniq_uids if u in uid_meta and uid_meta[u][2]}
            if len(days) < MIN_EVENTS and len(paths) < MIN_EVENTS:
                skipped_single_event += 1
                continue
        big.append((len(uniq_uids), c, mem, uniq_uids))
    big.sort(key=lambda x: -x[0])
    if skipped_single_event:
        print(f"Hid {skipped_single_event} single-event cluster(s) (kept in unknown_faces for future matches).")

    # Clear previous cluster mappings
    conn.execute("DELETE FROM unknown_clusters")
    conn.execute("DELETE FROM unknown_cluster_members")

    # Build new slug -> set(photo_uid) map so stale unknown-NN labels from prior
    # re-numberings can be stripped cleanly from PhotoPrism.
    new_clusters = {}
    for rank, (cnt, centroid, mem, uniq_uids) in enumerate(big, 1):
        new_clusters[f"unknown-{rank:02d}"] = set(uniq_uids)

    labels = api_json("GET", "/labels?count=1000&all=true")
    stale_removed = 0
    for lbl in labels:
        lslug = lbl.get("Slug", "")
        lid = lbl.get("ID")
        if not lslug.startswith("unknown-") or lid is None:
            continue
        keep = new_clusters.get(lslug, set())
        try:
            cur_photos = api_json("GET", f"/photos?count=1000&q=label:{lslug}&merged=true")
        except Exception:
            continue
        for p in cur_photos:
            puid = p.get("UID")
            if puid and puid not in keep:
                try:
                    api_json("DELETE", f"/photos/{puid}/label/{lid}")
                    stale_removed += 1
                except urllib.error.HTTPError as e:
                    if e.code != 404:
                        print(f"  WARN removing stale {lslug} on {puid}: {e}")
    if stale_removed:
        print(f"Removed {stale_removed} stale unknown-NN label assignments from prior runs.")

    print(f"Found {len(big)} recurring unknown people (>= {MIN_PHOTOS} photos):")
    clustered_uids = set()
    for rank, (cnt, centroid, mem, uniq_uids) in enumerate(big, 1):
        slug = f"unknown-{rank:02d}"
        conn.execute(
            "INSERT INTO unknown_clusters (cluster_slug, centroid, photo_count) VALUES (?, ?, ?)",
            (slug, centroid.astype(np.float16).tobytes(), cnt),
        )
        for idx in mem:
            conn.execute(
                "INSERT OR IGNORE INTO unknown_cluster_members (cluster_slug, face_id, photo_uid) VALUES (?, ?, ?)",
                (slug, int(ids[idx]), uids[idx]),
            )
        for puid in uniq_uids:
            try:
                api_json("POST", f"/photos/{puid}/label", {"Name": slug, "Uncertainty": 50})
                clustered_uids.add(puid)
            except Exception as e:
                print(f"  WARN labeling {puid} -> {slug}: {e}")
        print(f"  {slug}: {cnt} photos ({len(mem)} faces)")

    # Drop has-unknown only from photos that have no remaining unclustered unknown faces.
    if clustered_uids:
        sorted_uids = sorted(clustered_uids)
        p_ph = ",".join("?" for _ in sorted_uids)
        still_unclustered = {
            r[0]
            for r in conn.execute(
                f"""
                SELECT DISTINCT uf.photo_uid
                FROM unknown_faces uf
                LEFT JOIN unknown_cluster_members m ON m.face_id = uf.id
                WHERE uf.photo_uid IN ({p_ph}) AND m.face_id IS NULL
                """,
                sorted_uids,
            ).fetchall()
        }
        labels = api_json("GET", "/labels?count=1000&all=true")
        has_unknown_id = next((l.get("ID") for l in labels if l.get("Slug") == "has-unknown"), None)
        if has_unknown_id is not None:
            cleared = 0
            for puid in sorted_uids:
                if puid not in still_unclustered:
                    try:
                        api_json("DELETE", f"/photos/{puid}/label/{has_unknown_id}")
                        cleared += 1
                    except urllib.error.HTTPError as e:
                        if e.code != 404:
                            print(f"  WARN removing has-unknown on {puid}: {e}")
                    except Exception as e:
                        print(f"  WARN removing has-unknown on {puid}: {e}")
            print(
                f"Removed redundant has-unknown from {cleared} clustered photos "
                f"({len(still_unclustered)} kept due to other unknown faces)."
            )

    # Refresh label preview thumbnails so renumbered unknown-NN labels don't keep stale covers.
    labels_now = api_json("GET", "/labels?count=1000&all=true")
    thumbs_updated = 0
    for lbl in labels_now:
        lslug = lbl.get("Slug", "")
        luid = lbl.get("UID")
        if not lslug.startswith("unknown-") or not luid or lslug not in new_clusters:
            continue
        try:
            cur_p = api_json("GET", f"/photos?count=1&q=label:{lslug}&merged=true")
            if cur_p:
                phash = cur_p[0].get("Hash", "")
                if phash and lbl.get("Thumb") != phash:
                    api_json("PUT", f"/labels/{luid}", {"Thumb": phash})
                    thumbs_updated += 1
        except Exception:
            pass
    if thumbs_updated:
        print(f"Refreshed preview thumbnails on {thumbs_updated} unknown-NN labels.")

    conn.commit()
    conn.close()
    print("\nBrowse those labels in PhotoPrism, then run:")
    print("  photoprism-face-rename unknown-01 \"Full Name\"")


def cmd_rename_person(old_name: str, new_name: str):
    """Rename an existing enrolled person in refs_r100.npz and migrate their PhotoPrism label."""
    old_clean = old_name.strip()
    if old_clean.lower().startswith("person-"):
        old_clean = old_clean[len("person-"):]
    old_slug = slugify(old_clean)
    new_slug = slugify(new_name)
    old_label = f"person-{old_slug}"
    new_label = f"person-{new_slug}"

    refs = np.load(REFS_NPZ, allow_pickle=False)
    ref_names = [str(n) for n in refs["names"].tolist()]
    matched_idx = [i for i, n in enumerate(ref_names) if slugify(n) == old_slug]
    if matched_idx:
        old_display = sorted({ref_names[i] for i in matched_idx})
        for i in matched_idx:
            ref_names[i] = new_name
        tmp_npz = f"{REFS_NPZ}.tmp.npz"
        np.savez(
            tmp_npz,
            embs=refs["embs"].astype(np.float32),
            names=np.array(ref_names),
            years=refs["years"],
        )
        os.replace(tmp_npz, REFS_NPZ)
        print(f"Renamed {len(matched_idx)} refs {old_display} -> '{new_name}' in {REFS_NPZ}")
    else:
        print(f"Note: no refs for '{old_name}' (slug '{old_slug}') in {REFS_NPZ}; checking PhotoPrism labels...")

    if old_label == new_label:
        print(f"Label slug unchanged ({old_label}); no PhotoPrism migration needed.")
        return

    labels = api_json("GET", "/labels?count=1000&all=true")
    old_label_id = next((l.get("ID") for l in labels if l.get("Slug") == old_label), None)
    if old_label_id is None:
        if not matched_idx:
            print(f"Label '{old_label}' not found in PhotoPrism either.")
            sys.exit(1)
        print(f"Label '{old_label}' not found in PhotoPrism; skipped photo migration.")
        return

    photos = []
    seen = set()
    offset = 0
    while True:
        batch = api_json("GET", f"/photos?count=1000&offset={offset}&q=label:{old_label}&merged=true")
        if not batch:
            break
        for p in batch:
            uid = p.get("UID")
            if uid and uid not in seen:
                seen.add(uid)
                photos.append(uid)
        offset += len(batch)

    migrated = 0
    errors = 0
    for uid in photos:
        try:
            api_json("POST", f"/photos/{uid}/label", {"Name": new_label, "Uncertainty": 10})
            try:
                api_json("DELETE", f"/photos/{uid}/label/{old_label_id}")
            except urllib.error.HTTPError as e:
                if e.code != 404:
                    raise
            migrated += 1
        except Exception as e:
            print(f"  WARN migrating {uid}: {e}")
            errors += 1

    print(f"Migrated {old_label} -> {new_label} on {migrated} photos (errors={errors}).")


def load_valid_groups(work_dir: str) -> list[str]:
    path = f"{work_dir}/people.json"
    if not os.path.isfile(path):
        return []
    with open(path, "r", encoding="utf-8") as f:
        cfg = json.load(f)
    g_prios = cfg.get("group_priorities") or {}
    return list(g_prios.keys())


def assign_person_group(person_name: str, group: str, work_dir: str):
    """Assign a person's slug to a group in people.json (atomic write)."""
    path = f"{work_dir}/people.json"
    if not os.path.isfile(path):
        return
    with open(path, "r", encoding="utf-8") as f:
        cfg = json.load(f)
    g_prios = cfg.get("group_priorities") or {}
    if group not in g_prios:
        valid = ", ".join(g_prios.keys())
        print(f"Unknown group '{group}'. Valid groups: {valid}")
        sys.exit(1)
    pslug = slugify(person_name)
    groups = cfg.setdefault("groups", {})
    for g in list(groups.keys()):
        if pslug in groups[g]:
            groups[g] = [x for x in groups[g] if x != pslug]
    groups.setdefault(group, []).append(pslug)
    groups[group] = sorted(set(groups[group]))
    cfg["core_family"] = groups.get("core_family", [])
    cfg["extended_family"] = sorted(
        set(groups.get("close_family", []))
        | set(groups.get("family", []))
        | set(groups.get("distant_family", []))
    )
    cfg["work_people"] = sorted(
        set(groups.get("close_work", []))
        | set(groups.get("work", []))
        | set(groups.get("distant_work", []))
    )
    tmp = f"{path}.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2, ensure_ascii=False)
        f.write("\n")
    os.replace(tmp, path)
    print(f"Assigned '{pslug}' to group '{group}' (prio={g_prios[group]}) in {path}")


def cmd_rename(cluster_slug: str, person_name: str, group: str | None = None):
    cluster_slug = cluster_slug.strip()
    person_name = person_name.strip()
    group = group.strip() if group else None
    valid_groups = load_valid_groups(WORK_DIR)

    if not cluster_slug or not person_name:
        print("Usage: photoprism-face-rename <unknown-XX> \"<Name>\" <group>")
        print("       photoprism-face-rename \"<Existing Name>\" \"<New Name>\" [group]")
        if valid_groups:
            print(f"Groups: {', '.join(valid_groups)}")
        sys.exit(1)

    if not cluster_slug.lower().startswith("unknown-"):
        if group and valid_groups and group not in valid_groups:
            print(f"Unknown group '{group}'. Valid groups: {', '.join(valid_groups)}")
            sys.exit(1)
        cmd_rename_person(cluster_slug, person_name)
        if group:
            assign_person_group(person_name, group, WORK_DIR)
        return

    if valid_groups:
        if not group:
            print("Error: <group> is required when renaming an unknown-XX cluster.")
            print("Usage: photoprism-face-rename <unknown-XX> \"<Name>\" <group>")
            print(f"Valid groups: {', '.join(valid_groups)}")
            sys.exit(1)
        if group not in valid_groups:
            print(f"Unknown group '{group}'. Valid groups: {', '.join(valid_groups)}")
            sys.exit(1)

    cluster_slug = cluster_slug.lower()
    target_label = f"person-{slugify(person_name)}"
    conn = sqlite3.connect(STATE_DB, timeout=60)
    conn.execute("PRAGMA busy_timeout=60000;")
    init_cluster_tables(conn)

    mem_rows = conn.execute(
        "SELECT face_id, photo_uid FROM unknown_cluster_members WHERE cluster_slug = ?",
        (cluster_slug,),
    ).fetchall()
    if not mem_rows:
        print(f"Cluster '{cluster_slug}' not found in {STATE_DB}. Run photoprism-face-cluster first.")
        sys.exit(1)

    face_ids = [r[0] for r in mem_rows]
    photo_uids = sorted({r[1] for r in mem_rows})

    # Fetch embeddings to enroll into refs.npz (up to 15 clean diverse faces)
    placeholders = ",".join("?" for _ in face_ids)
    emb_rows = conn.execute(
        f"SELECT photo_uid, embedding FROM unknown_faces WHERE id IN ({placeholders}) ORDER BY det_score DESC, box_px DESC LIMIT 15",
        face_ids,
    ).fetchall()
    new_embs = np.stack([np.frombuffer(r[1], dtype=np.float16).astype(np.float32) for r in emb_rows], axis=0)
    new_embs /= (np.linalg.norm(new_embs, axis=1, keepdims=True) + 1e-12)
    new_names = np.array([person_name] * len(new_embs))
    uid_year_cache: dict[str, str] = {}
    resolved_years: list[str] = []
    for puid, _ in emb_rows:
        if puid not in uid_year_cache:
            yr_str = "unknown"
            try:
                detail = api_json("GET", f"/photos/{puid}")
                yr = int((detail or {}).get("Year") or 0)
                if yr > 1900:
                    yr_str = str(yr)
            except Exception:
                pass
            uid_year_cache[puid] = yr_str
        resolved_years.append(uid_year_cache[puid])
    new_years = np.array(resolved_years)

    # Check which photos still have other unknown faces BEFORE mutating SQLite
    # and commit the DB changes before touching refs.npz so a lock error can never
    # enroll duplicate embeddings.
    conn.execute(f"DELETE FROM unknown_faces WHERE id IN ({placeholders})", face_ids)
    conn.execute("DELETE FROM unknown_cluster_members WHERE cluster_slug = ?", (cluster_slug,))
    conn.execute("DELETE FROM unknown_clusters WHERE cluster_slug = ?", (cluster_slug,))

    # Retroactively match any remaining unknown_faces in state.db against the newly
    # enrolled embeddings (no image re-embedding needed — vectors are already stored).
    retro_thr = float(os.environ.get("FT_RETRO_THR", "0.58"))
    rem_rows = conn.execute("SELECT id, photo_uid, embedding FROM unknown_faces").fetchall()
    retro_face_ids = []
    retro_photo_uids = set()
    if rem_rows and retro_thr > 0:
        rem_embs = np.stack(
            [np.frombuffer(r[2], dtype=np.float16).astype(np.float32) for r in rem_rows],
            axis=0,
        )
        rem_embs /= (np.linalg.norm(rem_embs, axis=1, keepdims=True) + 1e-12)
        best_sims = np.max(rem_embs @ new_embs.T, axis=1)
        for idx in np.where(best_sims >= retro_thr)[0]:
            retro_face_ids.append(rem_rows[int(idx)][0])
            retro_photo_uids.add(rem_rows[int(idx)][1])
        if retro_face_ids:
            for k in range(0, len(retro_face_ids), 500):
                ch = retro_face_ids[k:k + 500]
                rph = ",".join("?" for _ in ch)
                conn.execute(f"DELETE FROM unknown_faces WHERE id IN ({rph})", ch)
                conn.execute(f"DELETE FROM unknown_cluster_members WHERE face_id IN ({rph})", ch)

    all_photo_uids = sorted(set(photo_uids) | retro_photo_uids)
    still_unknown = set()
    if all_photo_uids:
        for k in range(0, len(all_photo_uids), 500):
            ch = all_photo_uids[k:k + 500]
            p_ph = ",".join("?" for _ in ch)
            still_unknown.update(
                r[0]
                for r in conn.execute(
                    f"SELECT DISTINCT photo_uid FROM unknown_faces WHERE photo_uid IN ({p_ph})",
                    ch,
                ).fetchall()
            )
    conn.commit()
    conn.close()

    # Enroll into refs.npz only after the SQLite transaction succeeded.
    # Canonicalize person_name to any existing name with the same normalized slug
    # so e.g. "Nikolai" merges into "Nikolaï" instead of splitting into two keys.
    refs = np.load(REFS_NPZ, allow_pickle=False)
    target_slug = slugify(person_name)
    for existing_name in set(refs["names"].tolist()):
        if slugify(str(existing_name)) == target_slug:
            if str(existing_name) != person_name:
                print(f"Canonicalized '{person_name}' -> existing name '{existing_name}'")
                person_name = str(existing_name)
                new_names = np.array([person_name] * len(new_embs))
            break
    merged_embs = np.concatenate([refs["embs"].astype(np.float32), new_embs], axis=0)
    merged_names = np.concatenate([refs["names"], new_names], axis=0)
    merged_years = np.concatenate([refs["years"], new_years], axis=0)
    tmp_npz = f"{REFS_NPZ}.tmp.npz"
    np.savez(tmp_npz, embs=merged_embs, names=merged_names, years=merged_years)
    os.replace(tmp_npz, REFS_NPZ)
    print(f"Enrolled {len(new_embs)} embeddings for '{person_name}' into {REFS_NPZ}")

    # Relabel photos in PhotoPrism: add person-<slug>, remove old unknown-XX label
    labels = api_json("GET", "/labels?count=1000&all=true")
    old_label_id = None
    for lbl in labels:
        if lbl.get("Slug") == cluster_slug:
            old_label_id = lbl.get("ID")
            break

    cluster_uid_set = set(photo_uids)
    for puid in all_photo_uids:
        try:
            unc = 10 if puid in cluster_uid_set else 25
            api_json("POST", f"/photos/{puid}/label", {"Name": target_label, "Uncertainty": unc})
            if puid in cluster_uid_set and old_label_id is not None:
                api_json("DELETE", f"/photos/{puid}/label/{old_label_id}")
        except Exception as e:
            print(f"  WARN updating {puid}: {e}")

    # Drop has-unknown only from photos that have NO remaining unknown faces
    has_unknown_id = None
    for lbl in labels:
        if lbl.get("Slug") == "has-unknown":
            has_unknown_id = lbl.get("ID")
            break
    cleared_hu = 0
    if has_unknown_id is not None and all_photo_uids:
        for puid in all_photo_uids:
            if puid not in still_unknown:
                try:
                    api_json("DELETE", f"/photos/{puid}/label/{has_unknown_id}")
                    cleared_hu += 1
                except urllib.error.HTTPError as e:
                    if e.code != 404:
                        print(f"  WARN removing has-unknown on {puid}: {e}")
                except Exception as e:
                    print(f"  WARN removing has-unknown on {puid}: {e}")

    extra_photos = len(retro_photo_uids - cluster_uid_set)
    print(
        f"Renamed {cluster_slug} -> {target_label} on {len(photo_uids)} photos "
        f"(retroactively matched {len(retro_face_ids)} other unknown faces across {extra_photos} extra photos; "
        f"cleared has-unknown on {cleared_hu})."
    )
    if group:
        assign_person_group(person_name, group, WORK_DIR)
    print("Future photos of this person will be tagged automatically by face-tagger.")


def load_priority_map(work_dir: str) -> dict[str, int]:
    """Load slug -> priority map from people.json groups (falling back to legacy lists)."""
    path = f"{work_dir}/people.json"
    if not os.path.isfile(path):
        return {}
    with open(path, "r", encoding="utf-8") as f:
        cfg = json.load(f)
    prio_map: dict[str, int] = {}
    groups = cfg.get("groups") or {}
    g_prios = cfg.get("group_priorities") or {}
    if groups and g_prios:
        for grp, names in groups.items():
            if grp not in g_prios:
                continue
            p = int(g_prios[grp])
            for n in (names or []):
                prio_map[f"person-{slugify(str(n))}"] = p
        return prio_map
    for grp, p in (("core_family", 100), ("extended_family", 50), ("work_people", 3)):
        for n in (cfg.get(grp) or []):
            prio_map[f"person-{slugify(str(n))}"] = p
    return prio_map


PRIORITY_MAP = load_priority_map(WORK_DIR)


def cmd_sync_priorities():
    labels = api_json("GET", "/labels?count=1000&all=true")
    updated = 0
    for lbl in labels:
        slug = lbl.get("Slug", "")
        uid = lbl.get("UID")
        if not uid:
            continue
        if slug in PRIORITY_MAP:
            want = PRIORITY_MAP[slug]
        elif slug.startswith("person-"):
            want = 10
        elif slug == "has-face":
            want = -10
        elif slug == "has-unknown":
            want = -6
        elif slug.startswith("unknown-"):
            want = -5
        else:
            continue
        if lbl.get("Priority") != want:
            api_json("PUT", f"/labels/{uid}", {"Priority": want})
            updated += 1
    print(f"Synced label priorities ({updated} updated).")


def cmd_ignore(cluster_slug: str, note: str = ""):
    cluster_slug = cluster_slug.strip().lower()
    note = note.strip()
    if not cluster_slug:
        print("Usage: photoprism-face-ignore <unknown-XX> [note]")
        sys.exit(1)

    conn = sqlite3.connect(STATE_DB, timeout=60)
    conn.execute("PRAGMA busy_timeout=60000;")
    init_cluster_tables(conn)

    mem_rows = conn.execute(
        "SELECT face_id, photo_uid FROM unknown_cluster_members WHERE cluster_slug = ?",
        (cluster_slug,),
    ).fetchall()
    if not mem_rows:
        print(f"Cluster '{cluster_slug}' not found in {STATE_DB}. Run photoprism-face-cluster first.")
        conn.close()
        sys.exit(1)

    face_ids = [r[0] for r in mem_rows]
    photo_uids = sorted({r[1] for r in mem_rows})
    placeholders = ",".join("?" for _ in face_ids)
    emb_rows = conn.execute(
        f"SELECT embedding FROM unknown_faces WHERE id IN ({placeholders}) ORDER BY det_score DESC, box_px DESC LIMIT 15",
        face_ids,
    ).fetchall()
    new_embs = np.stack([np.frombuffer(r[0], dtype=np.float16).astype(np.float32) for r in emb_rows], axis=0)
    new_embs /= (np.linalg.norm(new_embs, axis=1, keepdims=True) + 1e-12)

    conn.execute(f"DELETE FROM unknown_faces WHERE id IN ({placeholders})", face_ids)
    conn.execute("DELETE FROM unknown_cluster_members WHERE cluster_slug = ?", (cluster_slug,))
    conn.execute("DELETE FROM unknown_clusters WHERE cluster_slug = ?", (cluster_slug,))

    # Also sweep any other remaining unknown_faces matching this ignored cluster.
    ignore_thr = float(os.environ.get("FT_IGNORE_THR", "0.65"))
    rem_rows = conn.execute("SELECT id, photo_uid, embedding FROM unknown_faces").fetchall()
    sweep_face_ids = []
    sweep_photo_uids = set()
    if rem_rows and ignore_thr > 0:
        rem_embs = np.stack(
            [np.frombuffer(r[2], dtype=np.float16).astype(np.float32) for r in rem_rows],
            axis=0,
        )
        rem_embs /= (np.linalg.norm(rem_embs, axis=1, keepdims=True) + 1e-12)
        best_sims = np.max(rem_embs @ new_embs.T, axis=1)
        for idx in np.where(best_sims >= ignore_thr)[0]:
            sweep_face_ids.append(rem_rows[int(idx)][0])
            sweep_photo_uids.add(rem_rows[int(idx)][1])
        if sweep_face_ids:
            for k in range(0, len(sweep_face_ids), 500):
                ch = sweep_face_ids[k:k + 500]
                rph = ",".join("?" for _ in ch)
                conn.execute(f"DELETE FROM unknown_faces WHERE id IN ({rph})", ch)
                conn.execute(f"DELETE FROM unknown_cluster_members WHERE face_id IN ({rph})", ch)

    all_photo_uids = sorted(set(photo_uids) | sweep_photo_uids)
    still_unknown = set()
    if all_photo_uids:
        for k in range(0, len(all_photo_uids), 500):
            ch = all_photo_uids[k:k + 500]
            p_ph = ",".join("?" for _ in ch)
            still_unknown.update(
                r[0]
                for r in conn.execute(
                    f"SELECT DISTINCT photo_uid FROM unknown_faces WHERE photo_uid IN ({p_ph})",
                    ch,
                ).fetchall()
            )
    conn.commit()
    conn.close()

    # Persist ignored embeddings (+ optional note) so future tagging runs skip them automatically.
    new_notes = np.array([note] * len(new_embs), dtype=str)
    if os.path.isfile(IGNORED_NPZ):
        old_ign = np.load(IGNORED_NPZ, allow_pickle=False)
        old_embs = old_ign["embs"].astype(np.float32)
        if "notes" in old_ign:
            old_notes = old_ign["notes"].astype(str)
        else:
            old_notes = np.array([""] * len(old_embs), dtype=str)
        merged_embs = np.concatenate([old_embs, new_embs], axis=0)
        merged_notes = np.concatenate([old_notes, new_notes], axis=0)
    else:
        merged_embs = new_embs
        merged_notes = new_notes
    tmp_npz = f"{IGNORED_NPZ}.tmp.npz"
    np.savez(tmp_npz, embs=merged_embs, notes=merged_notes)
    os.replace(tmp_npz, IGNORED_NPZ)

    labels = api_json("GET", "/labels?count=1000&all=true")
    old_label_id = next((l.get("ID") for l in labels if l.get("Slug") == cluster_slug), None)
    has_unknown_id = next((l.get("ID") for l in labels if l.get("Slug") == "has-unknown"), None)
    cleared_hu = 0
    for puid in all_photo_uids:
        if old_label_id is not None and puid in photo_uids:
            try:
                api_json("DELETE", f"/photos/{puid}/label/{old_label_id}")
            except urllib.error.HTTPError as e:
                if e.code != 404:
                    print(f"  WARN removing {cluster_slug} on {puid}: {e}")
        if has_unknown_id is not None and puid not in still_unknown:
            try:
                api_json("DELETE", f"/photos/{puid}/label/{has_unknown_id}")
                cleared_hu += 1
            except urllib.error.HTTPError as e:
                if e.code != 404:
                    print(f"  WARN removing has-unknown on {puid}: {e}")

    note_suffix = f" ({note})" if note else ""
    extra_photos = len(sweep_photo_uids - set(photo_uids))
    print(
        f"Ignored {cluster_slug}{note_suffix}: saved {len(new_embs)} embeddings to {IGNORED_NPZ} "
        f"(total={len(merged_embs)}), removed {len(face_ids)} cluster faces + {len(sweep_face_ids)} matching faces "
        f"({extra_photos} extra photos; cleared has-unknown on {cleared_hu})."
    )


def main():
    if len(sys.argv) < 2:
        print("Usage: manage_unknowns.py <cluster | rename <unknown-XX> <Name> | ignore <unknown-XX> [note] | sync-priorities>")
        sys.exit(1)
    cmd = sys.argv[1]
    if cmd == "cluster":
        cmd_cluster()
    elif cmd == "rename":
        if len(sys.argv) < 4:
            valid = load_valid_groups(WORK_DIR)
            print("Usage: photoprism-face-rename <unknown-XX> \"<Name>\" <group>")
            print("       photoprism-face-rename \"<Existing Name>\" \"<New Name>\" [group]")
            if valid:
                print(f"Valid groups: {', '.join(valid)}")
            sys.exit(1)
        group_arg = sys.argv[4] if len(sys.argv) >= 5 else None
        cmd_rename(sys.argv[2], sys.argv[3], group_arg)
    elif cmd == "ignore":
        if len(sys.argv) < 3:
            print("Usage: photoprism-face-ignore <unknown-XX> [note]")
            sys.exit(1)
        cmd_ignore(sys.argv[2], " ".join(sys.argv[3:]))
    elif cmd == "sync-priorities":
        cmd_sync_priorities()
    else:
        print(f"Unknown command: {cmd}")
        sys.exit(1)


if __name__ == "__main__":
    main()
