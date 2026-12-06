#!/usr/bin/env python
"""Remove test fixtures left in the database by test runs (dry run by default).

Before ``tests/conftest.py`` grew its guard, the suite could fall back to the
development database when ``TEST_DATABASE_URL`` was not set, so ``storyaudit``
accumulated hundreds of fixture scans (``Concurrency …``, ``mode fixture …``,
``Cost probe``, ``Narrative Audit · example.com`` …). They are not client data
and only slow the UI down.

The keep-list is deliberately explicit:

* every scan referenced by an audit request for a real site (anything that is
  not ``example.com``) — a client audit is never removed by this tool;
* the quality probes on real brands (``issoft``, ``exadel``, ``leverx``) that
  ``HANDOFF.md`` §0.13 refers to.

Everything else is selected. ``audit_requests`` are deleted together with their
scan by the same foreign-key-aware cascade that ``scripts/delete_scan.py`` uses.

    python scripts/purge_test_data.py             # summary and a sample
    python scripts/purge_test_data.py --limit 60  # longer sample
    python scripts/purge_test_data.py --apply     # actually delete

There is no undo; a backup is cheap (``scripts/backup-db.ps1``).
"""

from __future__ import annotations

import argparse
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from sqlalchemy import text  # noqa: E402

from app.db import get_engine, get_session_factory  # noqa: E402
from scripts.delete_scan import ScanDeleter  # noqa: E402

SAMPLE_LIMIT = 20

# A scan is kept when a real (non-example.com) request points at it. ``ya.ru`` is
# kept by the same rule even though its ingestion failed: a failure is evidence.
_SELECT = text(
    """
    SELECT s.id, s.title, s.status, s.audit_phase, r.website_url
    FROM scans s
    LEFT JOIN audit_requests r ON r.scan_id = s.id
    WHERE NOT EXISTS (
        SELECT 1 FROM audit_requests real
        WHERE real.scan_id = s.id
          AND real.website_url NOT LIKE '%example.com%'
    )
      AND s.title NOT ILIKE '%issoft%'
      AND s.title NOT ILIKE '%exadel%'
      AND s.title NOT ILIKE '%leverx%'
    ORDER BY s.created_at, s.id
    """
)

_REQUESTS = text(
    """
    SELECT status, count(*)
    FROM audit_requests
    WHERE scan_id = ANY(:scan_ids)
    GROUP BY status
    ORDER BY 2 DESC
    """
)


def _summary(rows: list, key) -> list[tuple[str, int]]:
    counts: dict[str, int] = {}
    for row in rows:
        counts[key(row)] = counts.get(key(row), 0) + 1
    return sorted(counts.items(), key=lambda item: -item[1])


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--apply", action="store_true", help="actually delete (default: dry run)")
    parser.add_argument(
        "--limit", type=int, default=SAMPLE_LIMIT, help="how many scan titles to print"
    )
    args = parser.parse_args()

    with get_session_factory()() as session:
        rows = session.execute(_SELECT).all()
        total_scans = session.scalar(text("SELECT count(*) FROM scans"))
        total_requests = session.scalar(text("SELECT count(*) FROM audit_requests"))
        if not rows:
            print("nothing to delete: every scan is referenced by a real request or is a quality probe")
            return 0

        scan_ids = [str(row.id) for row in rows]
        requests = session.execute(_REQUESTS, {"scan_ids": scan_ids}).all()
        requests_to_delete = sum(row[1] for row in requests)

        print(f"scans in database:    {total_scans}")
        print(f"scans to delete:      {len(rows)}")
        print(f"audit_requests total: {total_requests}")
        print(f"audit_requests to delete: {requests_to_delete}")
        print()
        print("scans by status / phase:")
        for (status, phase), count in _summary(rows, lambda row: (row.status, row.audit_phase)):
            print(f"  {status:<10} {phase:<16} {count}")
        print()
        print("audit_requests by status:")
        for status, count in requests:
            print(f"  {status:<10} {count}")
        print()
        print(f"sample of {min(args.limit, len(rows))} scans to delete:")
        for row in rows[: args.limit]:
            label = row.title if len(row.title) <= 55 else row.title[:54] + "…"
            print(f"  {row.id}  {row.status:<9} {label}")
        if len(rows) > args.limit:
            print(f"  … and {len(rows) - args.limit} more")

        deleter = ScanDeleter(get_engine())
        counts = deleter.execute(session, scan_ids, dry_run=not args.apply)

    print()
    print(("deleted" if args.apply else "would delete") + " rows by table:")
    for table, count in sorted(counts.items(), key=lambda item: -item[1]):
        if count:
            print(f"  {table:<28} {count}")
    even = sum(counts.values())
    touched = sum(1 for count in counts.values() if count)
    print(f"{'deleted' if args.apply else 'would delete'}: {even} row(s) across {touched} table(s)")
    if not args.apply:
        print("dry run: nothing was changed. Re-run with --apply to delete.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
