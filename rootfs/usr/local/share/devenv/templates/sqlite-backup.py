#!/usr/bin/env python3
"""Template: copy into the app repo (e.g. deploy/sqlite-backup.py) and run it
from the image's entrypoint BEFORE `manage.py migrate`.

Takes a consistent online copy of every SQLite database in DATA_DIR (default
/data) using SQLite's backup API, which is safe while the app is running and
works in WAL mode. Copies go to DATA_DIR/backups/<name>-<UTC timestamp>.sqlite3.
It keeps the newest BACKUP_KEEP copies per database (default 10). Set
BACKUP_ON_START=false to skip. Uses the standard library only.
"""
import os
import sqlite3
import sys
from datetime import datetime, timezone
from pathlib import Path


def main() -> int:
    if os.environ.get("BACKUP_ON_START", "true").lower() in {"0", "false", "no"}:
        return 0
    data = Path(os.environ.get("DATA_DIR", "/data"))
    keep = int(os.environ.get("BACKUP_KEEP", "10"))
    out = data / "backups"
    out.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")

    dbs = [p for p in data.glob("*.sqlite3") if p.is_file()]
    for db in dbs:
        if db.stat().st_size == 0:
            continue
        dest = out / f"{db.stem}-{stamp}.sqlite3"
        src = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
        dst = sqlite3.connect(dest)
        try:
            with dst:
                src.backup(dst)
        finally:
            src.close()
            dst.close()
        os.chmod(dest, 0o600)
        print(f"[backup] {db.name} -> {dest}", flush=True)

        old = sorted(out.glob(f"{db.stem}-*.sqlite3"))[:-keep] if keep > 0 else []
        for f in old:
            f.unlink(missing_ok=True)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # a failed backup must stop the migration
        print(f"[backup] FAILED: {exc}", file=sys.stderr, flush=True)
        sys.exit(1)
