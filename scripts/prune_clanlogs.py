#!/usr/bin/env python3
"""
Archive clan_logs rows the Idle Clans API no longer returns, then shrink the DB.

The cutoff is the oldest timestamp the API still returns. Older rows are moved
to an archive SQLite database and the live database is VACUUMed. Unsent rows are
never moved.

Usage:
    uv run python scripts/prune_clanlogs.py --dry-run
    uv run python scripts/prune_clanlogs.py
    uv run python scripts/prune_clanlogs.py --db data/idle_clans.db --archive data/archive.db

The database and API URL default to DATABASE_URL and CLAN_LOG_URL, read from the
environment or .env.
"""

import argparse
import json
import os
import sqlite3
import sys
import urllib.error
import urllib.request
from contextlib import closing
from datetime import datetime, timezone
from pathlib import Path

DEFAULT_CLAN_LOG_URL = "https://query.idleclans.com/api/Clan/logs/clan/KlutzCo"
PAGE_SIZE = 500  # maximum accepted by the API
COLUMNS = "clan_name, member_username, message, timestamp, message_sent, log_type"
ELIGIBLE = "timestamp < ? AND message_sent = 1"


def setting(name: str) -> str:
    """Read a setting from the environment, falling back to ./.env."""
    if os.getenv(name):
        return os.environ[name]
    env_file = Path(".env")
    if env_file.exists():
        for line in env_file.read_text(encoding="utf-8").splitlines():
            key, sep, value = line.partition("=")
            if sep and key.strip() == name:
                return value.strip().strip("\"'")
    return ""


def fetch_cutoff(base_url: str) -> tuple[str, int]:
    """Page through the whole API log; return its oldest timestamp and entry count."""
    timestamps = []
    skip = 0
    while True:
        url = f"{base_url}?limit={PAGE_SIZE}&skip={skip}"
        try:
            with urllib.request.urlopen(url, timeout=30) as resp:
                page = json.load(resp)
        except urllib.error.HTTPError as e:
            # The API answers 404 once skip is past the last entry
            if e.code == 404 and skip > 0:
                break
            raise
        if not page:
            break
        timestamps += [datetime.fromisoformat(item["timestamp"]) for item in page]
        skip += len(page)

    if not timestamps:
        sys.exit("Error: the API returned no logs, nothing was changed.")
    # Same text format as the DB column, so string comparison is correct
    oldest = min(timestamps).astimezone(timezone.utc)
    return oldest.strftime("%Y-%m-%dT%H:%M:%SZ"), len(timestamps)


def backup(conn: sqlite3.Connection, db_path: Path) -> Path:
    stamp = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
    path = db_path.with_name(f"{db_path.stem}_backup_{stamp}.db")
    with closing(sqlite3.connect(path)) as target:
        conn.backup(target)
    return path


def archive_rows(conn: sqlite3.Connection, archive_path: Path, cutoff: str) -> int:
    """Move eligible rows into the archive in a single transaction."""
    schema = conn.execute(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'clan_logs'"
    ).fetchone()[0]

    archive_path.parent.mkdir(parents=True, exist_ok=True)
    with closing(sqlite3.connect(archive_path)) as archive:
        exists = archive.execute(
            "SELECT 1 FROM sqlite_master WHERE name = 'clan_logs'"
        ).fetchone()
        if not exists:
            archive.execute(schema)
            archive.commit()

    conn.execute("ATTACH DATABASE ? AS archive", (str(archive_path),))
    with conn:
        # ids are left out: SQLite can reuse them in the live DB after a delete
        conn.execute(
            f"INSERT OR IGNORE INTO archive.clan_logs ({COLUMNS}) "
            f"SELECT {COLUMNS} FROM main.clan_logs WHERE {ELIGIBLE}",
            (cutoff,),
        )
        deleted = conn.execute(f"DELETE FROM main.clan_logs WHERE {ELIGIBLE}", (cutoff,)).rowcount
    conn.execute("DETACH DATABASE archive")
    return deleted


def main():
    parser = argparse.ArgumentParser(description=__doc__.strip().splitlines()[0])
    parser.add_argument("--db", type=Path, help="live database (default: from DATABASE_URL)")
    parser.add_argument("--archive", type=Path, help="default: <db name>_archive.db next to the DB")
    parser.add_argument("--dry-run", action="store_true", help="report only, change nothing")
    parser.add_argument("--no-backup", action="store_true", help="skip the full copy taken first")
    args = parser.parse_args()

    db_path = args.db
    if db_path is None:
        url = setting("DATABASE_URL")
        if not url.startswith("sqlite") or ":///" not in url:
            sys.exit("Error: DATABASE_URL is not a SQLite URL, pass --db.")
        db_path = Path(url.split(":///", 1)[1])
    if not db_path.is_file():
        sys.exit(f"Error: database not found: {db_path}")
    archive_path = args.archive or db_path.with_name(f"{db_path.stem}_archive.db")
    if archive_path.resolve() == db_path.resolve():
        sys.exit("Error: the archive must be a different file from the database.")

    base_url = (setting("CLAN_LOG_URL") or DEFAULT_CLAN_LOG_URL).partition("?")[0]
    cutoff, api_count = fetch_cutoff(base_url)

    with closing(sqlite3.connect(db_path, timeout=30)) as conn:
        total = conn.execute("SELECT COUNT(*) FROM clan_logs").fetchone()[0]
        eligible = conn.execute(
            f"SELECT COUNT(*) FROM clan_logs WHERE {ELIGIBLE}", (cutoff,)
        ).fetchone()[0]

        print(f"Database:      {db_path} ({db_path.stat().st_size:,} bytes, {total:,} log rows)")
        print(f"API:           {api_count:,} entries, oldest {cutoff}")
        print(f"To archive:    {eligible:,} rows into {archive_path}")

        if args.dry_run:
            print("Dry run, nothing was changed.")
            return
        if not eligible:
            print("Nothing to archive.")
            return

        if not args.no_backup:
            print(f"Backup:        {backup(conn, db_path)}")
        print(f"Archived:      {archive_rows(conn, archive_path, cutoff):,} rows")
        conn.execute("VACUUM")

    print(f"Database size: {db_path.stat().st_size:,} bytes")


if __name__ == "__main__":
    main()
