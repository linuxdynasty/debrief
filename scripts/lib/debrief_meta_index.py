#!/usr/bin/env python3
"""SQLite metadata index & header-sniff cache (<cache_dir>/meta_index.db).

Pure Python 3 stdlib (sqlite3). Keeps Stage 1 preparation and Stage 2/aggregate
window queries O(window) on 10k+ session caches while staying 100% transparent
to synthetic tests that drop *.json files directly into <cache_dir>/meta/.
"""
import hashlib
import json
import os
import sqlite3
import subprocess
import time
import urllib.parse

import debrief_common
from debrief_common import safe_key

INDEX_DB_NAME = "meta_index.db"

_SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS meta_entries (
    harness TEXT NOT NULL,
    session_id TEXT NOT NULL,
    meta_path TEXT NOT NULL,
    source_path TEXT NOT NULL DEFAULT '',
    source_mtime REAL NOT NULL DEFAULT 0.0,
    source_size INTEGER NOT NULL DEFAULT -1,
    first_epoch REAL NOT NULL DEFAULT 0.0,
    last_epoch REAL NOT NULL DEFAULT 0.0,
    meta_version INTEGER NOT NULL DEFAULT 0,
    config_hash TEXT NOT NULL DEFAULT '',
    file_mtime REAL NOT NULL DEFAULT 0.0,
    file_size INTEGER NOT NULL DEFAULT -1,
    PRIMARY KEY (harness, session_id)
);
CREATE INDEX IF NOT EXISTS idx_meta_entries_last_epoch ON meta_entries (last_epoch);
CREATE INDEX IF NOT EXISTS idx_meta_entries_harness_last_epoch ON meta_entries (harness, last_epoch);
CREATE INDEX IF NOT EXISTS idx_meta_entries_source_path ON meta_entries (source_path);
CREATE INDEX IF NOT EXISTS idx_meta_entries_meta_path ON meta_entries (meta_path);

CREATE TABLE IF NOT EXISTS source_files (
    source_path TEXT NOT NULL,
    harness TEXT NOT NULL,
    mtime REAL NOT NULL DEFAULT 0.0,
    size INTEGER NOT NULL DEFAULT -1,
    session_id TEXT NOT NULL DEFAULT '',
    is_valid INTEGER NOT NULL DEFAULT 0,
    schema_version INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (harness, source_path)
);
CREATE INDEX IF NOT EXISTS idx_source_files_harness ON source_files (harness);

CREATE TABLE IF NOT EXISTS git_cache (
    repo_common_dir TEXT NOT NULL,
    head_sha TEXT NOT NULL,
    kind TEXT NOT NULL,
    scope_key TEXT NOT NULL,
    payload_json TEXT NOT NULL,
    updated_at REAL NOT NULL DEFAULT 0.0,
    PRIMARY KEY (repo_common_dir, head_sha, kind, scope_key)
);
CREATE INDEX IF NOT EXISTS idx_git_cache_repo_kind ON git_cache (repo_common_dir, kind);
"""

_UPSERT_META_SQL = """
INSERT INTO meta_entries (
    harness, session_id, meta_path, source_path, source_mtime, source_size,
    first_epoch, last_epoch, meta_version, config_hash, file_mtime, file_size
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(harness, session_id) DO UPDATE SET
    meta_path = excluded.meta_path,
    source_path = CASE WHEN excluded.source_path != '' THEN excluded.source_path ELSE meta_entries.source_path END,
    source_mtime = excluded.source_mtime,
    source_size = CASE WHEN excluded.source_size >= 0 THEN excluded.source_size ELSE meta_entries.source_size END,
    first_epoch = excluded.first_epoch,
    last_epoch = excluded.last_epoch,
    meta_version = excluded.meta_version,
    config_hash = excluded.config_hash,
    file_mtime = excluded.file_mtime,
    file_size = excluded.file_size
"""


def norm_source_path(path):
    s = str(path or "").strip()
    if not s:
        return ""
    if "#" in s:
        base, frag = s.rsplit("#", 1)
        return f"{os.path.abspath(base)}#{frag}"
    return os.path.abspath(s)


_norm_source_path = norm_source_path


def _safe_float(val, default=0.0):
    try:
        return float(val) if val is not None else default
    except (TypeError, ValueError):
        return default


def _safe_int(val, default=0):
    try:
        return int(val) if val is not None else default
    except (TypeError, ValueError):
        return default


def _close_quietly(conn):
    if conn is not None:
        try:
            conn.close()
        except sqlite3.Error:
            pass


def effective_last_epoch(meta):
    """Return session activity epoch: last_epoch -> first_epoch -> last_ts -> first_ts -> source_mtime."""
    if not isinstance(meta, dict):
        return 0.0
    for key in ("last_epoch", "first_epoch"):
        fval = _safe_float(meta.get(key), 0.0)
        if fval > 0:
            return fval
    for key in ("last_ts", "first_ts"):
        ep = debrief_common.ts_to_epoch(meta.get(key))
        if ep is not None and ep > 0:
            return float(ep)
    return _safe_float(meta.get("source_mtime"), 0.0)


def compute_cache_config_hash(aliases=None, tiers_file=None):
    """Deterministic short SHA-256 covering Stage 1 schema, aliases, and model tiers."""
    if aliases is None:
        aliases = debrief_common.ALIASES
    norm_aliases = sorted(
        (str(k).strip(), str(v).strip())
        for k, v in (aliases.items() if isinstance(aliases, dict) else ())
        if str(k).strip() and str(v).strip()
    )
    skill_aliases_env = (os.environ.get("DEBRIEF_SKILL_ALIASES") or "").strip()
    target = (tiers_file if tiers_file is not None else (os.environ.get("DEBRIEF_MODEL_TIERS_FILE") or "")).strip()
    tiers_sig = ""
    if target:
        resolved = os.path.abspath(os.path.expanduser(target))
        try:
            st = os.stat(resolved)
            with open(resolved, "rb") as fh:
                body_sha = hashlib.sha256(fh.read()).hexdigest()
            tiers_sig = f"{resolved}|{st.st_mtime:.6f}|{st.st_size}|{body_sha}"
        except OSError:
            tiers_sig = f"{resolved}|missing"
    payload = json.dumps(
        {
            "meta_version": debrief_common.META_SCHEMA_VERSION,
            "aliases": norm_aliases,
            "skill_aliases_env": skill_aliases_env,
            "model_tiers": tiers_sig,
        },
        sort_keys=True, separators=(",", ":"),
    ).encode("utf-8")
    return hashlib.sha256(payload).hexdigest()[:16]


def _init_schema(conn):
    conn.execute("PRAGMA busy_timeout=5000")
    for pragma in ("PRAGMA journal_mode=WAL", "PRAGMA synchronous=NORMAL"):
        try:
            conn.execute(pragma)
        except sqlite3.OperationalError:
            pass
    conn.executescript(_SCHEMA_SQL)
    cols = {r[1] for r in conn.execute("PRAGMA table_info(source_files)").fetchall()}
    if "schema_version" not in cols:
        conn.execute("ALTER TABLE source_files ADD COLUMN schema_version INTEGER NOT NULL DEFAULT 0")
    conn.commit()


def _unlink_db_files(db_path):
    for suffix in ("", "-wal", "-shm"):
        try:
            os.unlink(db_path + suffix)
        except OSError:
            pass


def _open_readonly(db_path):
    if not os.path.isfile(db_path):
        return None
    conn = None
    try:
        uri = "file:%s?mode=ro" % urllib.parse.quote(os.path.abspath(db_path))
        conn = sqlite3.connect(uri, uri=True, timeout=5.0)
        conn.execute("PRAGMA busy_timeout=5000")
        conn.execute("SELECT 1 FROM meta_entries LIMIT 1")
        return conn
    except sqlite3.Error:
        _close_quietly(conn)
        return None


def open_meta_index(cache_dir, readonly=False):
    """Open <cache_dir>/meta_index.db in WAL mode with safe read-only fallback."""
    if not cache_dir:
        return None
    abs_dir = os.path.abspath(cache_dir)
    db_path = os.path.join(abs_dir, INDEX_DB_NAME)
    if readonly:
        return _open_readonly(db_path)
    try:
        os.makedirs(abs_dir, exist_ok=True)
    except OSError:
        return _open_readonly(db_path)
    for attempt in range(2):
        conn = None
        try:
            conn = sqlite3.connect(db_path, timeout=5.0)
            _init_schema(conn)
            return conn
        except sqlite3.OperationalError as exc:
            _close_quietly(conn)
            msg = str(exc).lower()
            if attempt == 0 and ("malformed" in msg or "not a database" in msg):
                _unlink_db_files(db_path)
                continue
            return _open_readonly(db_path)
        except sqlite3.DatabaseError:
            _close_quietly(conn)
            if attempt == 0:
                _unlink_db_files(db_path)
                continue
            return None
        except OSError:
            return _open_readonly(db_path)
    return None


def _meta_row_tuple(meta, meta_path, source_path="", source_mtime=None, source_size=-1, config_hash="", file_stat=None):
    harness = str(meta.get("harness") or "").strip()
    sid = str(meta.get("id") or "").strip()
    ap = os.path.abspath(meta_path)
    src_mt = _safe_float(source_mtime if source_mtime is not None else meta.get("source_mtime"), 0.0)
    src_sz = _safe_int(source_size if (source_size is not None and source_size >= 0) else meta.get("source_size"), -1)
    if file_stat is not None:
        f_mt, f_sz = float(file_stat.st_mtime), int(file_stat.st_size)
    else:
        try:
            st = os.stat(ap)
            f_mt, f_sz = float(st.st_mtime), int(st.st_size)
        except OSError:
            f_mt, f_sz = 0.0, -1
    return (
        harness, sid, ap, _norm_source_path(source_path or meta.get("source_path") or ""), src_mt, src_sz,
        _safe_float(meta.get("first_epoch"), 0.0), effective_last_epoch(meta),
        _safe_int(meta.get("meta_version"), 0), str(config_hash or meta.get("cache_config_hash") or ""),
        f_mt, f_sz,
    )


def upsert_meta(conn, meta, meta_path, source_path="", source_mtime=None, source_size=-1, config_hash="", commit=True):
    """Atomically upsert one meta entry into meta_index.db."""
    if conn is None or not isinstance(meta, dict):
        return False
    row = _meta_row_tuple(meta, meta_path, source_path, source_mtime, source_size, config_hash)
    if not row[0] or not row[1]:
        return False
    try:
        conn.execute(_UPSERT_META_SQL, row)
        if commit:
            conn.commit()
        return True
    except sqlite3.Error:
        return False


def lookup_by_source(conn, harness, source_path):
    """Look up canonical (session_id, meta_path, ...) for a harness source transcript."""
    if conn is None or not harness or not source_path:
        return None
    try:
        row = conn.execute(
            "SELECT session_id, meta_path, source_mtime, source_size, meta_version, config_hash "
            "FROM meta_entries WHERE harness = ? AND source_path = ? LIMIT 1",
            (str(harness), _norm_source_path(source_path)),
        ).fetchone()
    except sqlite3.Error:
        return None
    if not row:
        return None
    return {
        "session_id": row[0], "meta_path": row[1],
        "source_mtime": float(row[2] or 0.0), "source_size": int(row[3] if row[3] is not None else -1),
        "meta_version": int(row[4] or 0), "config_hash": str(row[5] or ""),
    }


def load_source_index(conn, harnesses=None):
    """Bulk-load {(harness, source_path): meta_entry_dict} in a single SQLite query."""
    if conn is None:
        return {}
    try:
        if harnesses:
            h_list = [str(h) for h in harnesses if str(h)]
            if not h_list:
                return {}
            sql = (
                "SELECT harness, source_path, session_id, meta_path, source_mtime, "
                "source_size, meta_version, config_hash "
                f"FROM meta_entries WHERE source_path != '' AND harness IN ({','.join('?' for _ in h_list)})"
            )
            rows = conn.execute(sql, h_list).fetchall()
        else:
            rows = conn.execute(
                "SELECT harness, source_path, session_id, meta_path, source_mtime, "
                "source_size, meta_version, config_hash "
                "FROM meta_entries WHERE source_path != ''"
            ).fetchall()
    except sqlite3.Error:
        return {}
    out = {}
    for h, sp, sid, mp, smt, ssz, mver, cfgh in rows:
        if not h or not sp:
            continue
        out[(str(h), str(sp))] = {
            "session_id": str(sid or ""),
            "meta_path": str(mp or ""),
            "source_mtime": float(smt or 0.0),
            "source_size": int(ssz if ssz is not None else -1),
            "meta_version": int(mver or 0),
            "config_hash": str(cfgh or ""),
        }
    return out


def find_git_root_dir(path):
    """Walk up from realpath(path) to nearest dir containing '.git', else None."""
    if not path:
        return None
    cur = os.path.realpath(path)
    if not os.path.isdir(cur):
        cur = os.path.dirname(cur)
    while cur:
        if os.path.exists(os.path.join(cur, ".git")):
            return cur
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return None


def resolve_git_identity(path, memo=None):
    """Resolve (repo_common_dir, head_sha, toplevel) once per repo via git rev-parse."""
    if not path:
        return None, None, None
    cwd = os.path.realpath(path)
    if not os.path.isdir(cwd):
        cwd = os.path.dirname(cwd)
    if not cwd or not os.path.isdir(cwd):
        return None, None, None
    if not os.environ.get("GIT_DIR"):
        git_root = find_git_root_dir(cwd)
        if not git_root:
            return None, None, None
        probe_dir = git_root
    else:
        probe_dir = os.path.realpath(cwd)
    if memo is not None and probe_dir in memo:
        return memo[probe_dir]
    try:
        out = subprocess.check_output(
            ["git", "-C", probe_dir, "rev-parse", "--git-common-dir", "HEAD", "--show-toplevel"],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=5,
        )
        lines = [ln.strip() for ln in out.splitlines() if ln.strip()]
        if len(lines) < 3:
            res = (None, None, None)
        else:
            common_raw, head_sha, toplevel_raw = lines[0], lines[1], lines[2]
            common_dir = (
                os.path.realpath(common_raw)
                if os.path.isabs(common_raw)
                else os.path.realpath(os.path.join(probe_dir, common_raw))
            )
            toplevel = os.path.realpath(toplevel_raw)
            res = (common_dir, head_sha, toplevel) if (common_dir and head_sha) else (None, None, None)
    except Exception:
        res = (None, None, None)
    if memo is not None:
        memo[probe_dir] = res
    return res


def get_git_cache(conn, repo_common_dir, head_sha, kind, scope_key):
    """Return cached JSON payload from git_cache on hit, else None."""
    if conn is None or not repo_common_dir or not head_sha or not kind:
        return None
    try:
        row = conn.execute(
            "SELECT payload_json FROM git_cache "
            "WHERE repo_common_dir = ? AND head_sha = ? AND kind = ? AND scope_key = ? LIMIT 1",
            (str(repo_common_dir), str(head_sha), str(kind), str(scope_key or "")),
        ).fetchone()
    except sqlite3.Error:
        return None
    if not row or not row[0]:
        return None
    try:
        return json.loads(row[0])
    except ValueError:
        return None


def put_git_cache(conn, repo_common_dir, head_sha, kind, scope_key, payload, commit=True):
    """Persist JSON payload into git_cache. Returns False gracefully on read-only/error."""
    if conn is None or not repo_common_dir or not head_sha or not kind:
        return False
    try:
        body = json.dumps(payload, sort_keys=True, separators=(",", ":"))
        conn.execute(
            "INSERT INTO git_cache (repo_common_dir, head_sha, kind, scope_key, payload_json, updated_at) "
            "VALUES (?, ?, ?, ?, ?, ?) "
            "ON CONFLICT(repo_common_dir, head_sha, kind, scope_key) DO UPDATE SET "
            "payload_json = excluded.payload_json, updated_at = excluded.updated_at",
            (str(repo_common_dir), str(head_sha), str(kind), str(scope_key or ""), body, time.time()),
        )
        if commit:
            conn.commit()
        return True
    except (sqlite3.Error, TypeError, ValueError):
        return False


def delete_by_meta_path(conn, meta_path, commit=True):
    """Remove any meta_entries row pointing at meta_path."""
    if conn is None or not meta_path:
        return False
    try:
        conn.execute("DELETE FROM meta_entries WHERE meta_path = ?", (os.path.abspath(meta_path),))
        if commit:
            conn.commit()
        return True
    except sqlite3.Error:
        return False


def sync_from_meta_dir(conn, meta_dir, parsed_out=None):
    """Lazily synchronize meta_entries with meta_dir, parsing ONLY new/changed JSON files."""
    stats = {"added": 0, "updated": 0, "removed": 0, "skipped": 0}
    if conn is None or not os.path.isdir(meta_dir):
        return stats
    abs_meta_dir = os.path.abspath(meta_dir)
    prefix = abs_meta_dir + os.sep
    try:
        existing_rows = conn.execute(
            "SELECT harness, session_id, meta_path, file_mtime, file_size, source_mtime FROM meta_entries"
        ).fetchall()
    except sqlite3.Error:
        return stats

    by_path = {mp: (h, sid, float(fmt or 0.0), int(fsz if fsz is not None else -1)) for h, sid, mp, fmt, fsz, _ in existing_rows}
    by_key = {(h, sid): (mp, float(smt or 0.0)) for h, sid, mp, _, _, smt in existing_rows}
    disk_paths, to_upsert, stale_keys = set(), {}, set()

    try:
        with os.scandir(abs_meta_dir) as it:
            for entry in it:
                if not entry.name.endswith(".json"):
                    continue
                try:
                    if not entry.is_file():
                        continue
                    st = entry.stat()
                except OSError:
                    continue
                ap = os.path.abspath(entry.path)
                disk_paths.add(ap)
                prev = by_path.get(ap)
                if prev is not None and abs(prev[2] - st.st_mtime) < 1e-6 and prev[3] == st.st_size:
                    stats["skipped"] += 1
                    continue
                meta = debrief_common.read_json(ap)
                h = str(meta.get("harness") or "").strip() if isinstance(meta, dict) else ""
                sid = str(meta.get("id") or "").strip() if isinstance(meta, dict) else ""
                if not h or not sid:
                    if prev is not None:
                        stale_keys.add((prev[0], prev[1]))
                    continue
                row = _meta_row_tuple(meta, ap, file_stat=st)
                key = (h, sid)
                if prev is not None and (prev[0], prev[1]) != key:
                    stale_keys.add((prev[0], prev[1]))
                canon_name = safe_key(h, sid) + ".json"
                cand_score = (row[4], 1 if entry.name == canon_name else 0)
                if key in to_upsert and cand_score <= to_upsert[key][1]:
                    continue
                if key not in to_upsert and key in by_key:
                    old_path, old_smt = by_key[key]
                    if old_path != ap and os.path.isfile(old_path):
                        if cand_score <= (old_smt, 1 if os.path.basename(old_path) == canon_name else 0):
                            continue
                to_upsert[key] = (row, cand_score)
                if parsed_out is not None:
                    parsed_out[ap] = meta
    except OSError:
        return stats

    to_delete_set = {
        (h, sid) for mp, (h, sid, _, _) in by_path.items()
        if mp.startswith(prefix) and mp not in disk_paths and (h, sid) not in to_upsert
    }
    to_delete_set.update(sk for sk in stale_keys if sk not in to_upsert)
    to_delete = list(to_delete_set)
    if not to_upsert and not to_delete:
        return stats
    try:
        for key, (row, _) in to_upsert.items():
            stats["updated" if key in by_key else "added"] += 1
            conn.execute(_UPSERT_META_SQL, row)
        if to_delete:
            conn.executemany("DELETE FROM meta_entries WHERE harness = ? AND session_id = ?", to_delete)
            stats["removed"] = len(to_delete)
        conn.commit()
    except sqlite3.Error:
        stats["write_error"] = True
    return stats


def query_meta_paths(conn, harnesses, since_ep=0.0):
    """Return [(harness, session_id, meta_path, source_mtime)] matching window and harnesses."""
    if conn is None or not harnesses:
        return []
    h_list = [str(h) for h in harnesses]
    sql = f"SELECT harness, session_id, meta_path, source_mtime FROM meta_entries WHERE harness IN ({','.join('?' for _ in h_list)})"
    params = list(h_list)
    if since_ep:
        sql += " AND last_epoch >= ?"
        params.append(float(since_ep))
    try:
        return list(conn.execute(sql, params).fetchall())
    except sqlite3.Error:
        return []


def _accept_meta(metas, m, h_set, since_ep):
    if not isinstance(m, dict) or m.get("harness") not in h_set:
        return
    if since_ep and effective_last_epoch(m) < float(since_ep):
        return
    sid = str(m.get("id") or "")
    if not sid:
        return
    k = safe_key(m["harness"], sid)
    mt = _safe_float(m.get("source_mtime"), 0.0)
    if k not in metas or mt > _safe_float(metas[k].get("source_mtime"), 0.0):
        metas[k] = m


def _scan_meta_dir_fallback(meta_dir, harnesses, since_ep=0.0):
    metas, h_set = {}, set(harnesses)
    try:
        with os.scandir(meta_dir) as it:
            for entry in it:
                if entry.name.endswith(".json"):
                    _accept_meta(metas, debrief_common.read_json(entry.path), h_set, since_ep)
    except OSError:
        pass
    return metas


def load_metas_for_window(cache_dir, harnesses, since_ep=0.0):
    """Load only in-window session metas via SQLite index (O(window) JSON reads on warm cache)."""
    meta_dir = os.path.join(cache_dir, "meta")
    if not os.path.isdir(meta_dir) or not harnesses:
        return {}
    conn = open_meta_index(cache_dir)
    if conn is None:
        return _scan_meta_dir_fallback(meta_dir, harnesses, since_ep)
    try:
        parsed_during_sync = {}
        sync_stats = sync_from_meta_dir(conn, meta_dir, parsed_out=parsed_during_sync)
        if sync_stats.get("write_error"):
            return _scan_meta_dir_fallback(meta_dir, harnesses, since_ep)
        rows = query_meta_paths(conn, harnesses, since_ep=since_ep)
    finally:
        _close_quietly(conn)

    metas, h_set = {}, set(harnesses)
    for _, _, mpath, _ in rows:
        m = parsed_during_sync.get(mpath)
        if m is None:
            m = debrief_common.read_json(mpath)
        _accept_meta(metas, m, h_set, since_ep)
    return metas


class SourceSniffCache:
    """In-memory + SQLite-backed header-sniff cache for Codex/Pi/Cursor discovery."""

    def __init__(self, conn):
        self._conn = conn
        self._mem = {}
        self._pending = []

    def _load_harness(self, harness):
        if harness in self._mem:
            return self._mem[harness]
        bucket = {}
        if self._conn is not None:
            try:
                rows = self._conn.execute(
                    "SELECT source_path, mtime, size, session_id, is_valid "
                    "FROM source_files WHERE harness = ? AND schema_version = ?",
                    (harness, debrief_common.META_SCHEMA_VERSION),
                ).fetchall()
                for sp, mt, sz, sid, ok in rows:
                    bucket[sp] = (float(mt or 0.0), int(sz if sz is not None else -1), str(sid or ""), bool(ok))
            except sqlite3.Error:
                pass
        self._mem[harness] = bucket
        return bucket

    def get(self, harness, path, mtime, size):
        """Return (is_valid, session_id) on exact (mtime, size) cache hit, else None."""
        hit = self._load_harness(harness).get(os.path.abspath(path))
        if hit is not None and abs(hit[0] - float(mtime)) < 1e-3 and hit[1] == int(size):
            return hit[3], hit[2]
        return None

    def put(self, harness, path, mtime, size, session_id, is_valid):
        ap, mt, sz, sid, ok = os.path.abspath(path), float(mtime), int(size), str(session_id or ""), bool(is_valid)
        self._load_harness(harness)[ap] = (mt, sz, sid, ok)
        self._pending.append((ap, str(harness), mt, sz, sid, 1 if ok else 0, debrief_common.META_SCHEMA_VERSION))

    def flush(self):
        if self._conn is None or not self._pending:
            self._pending.clear()
            return
        try:
            self._conn.executemany(
                "INSERT INTO source_files (source_path, harness, mtime, size, session_id, is_valid, schema_version) "
                "VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(harness, source_path) DO UPDATE SET "
                "mtime=excluded.mtime, size=excluded.size, session_id=excluded.session_id, "
                "is_valid=excluded.is_valid, schema_version=excluded.schema_version",
                self._pending,
            )
            self._conn.commit()
        except sqlite3.Error:
            pass
        self._pending.clear()
