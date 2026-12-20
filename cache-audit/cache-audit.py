#!/usr/bin/env python3
"""Report the Actions cache pool for one repository.

Reads the `gh cache list --json` array on stdin and writes a
Markdown report to stdout and the step summary: pool size
against the budget, entries and size by cache class and by
ref class, stale entries, top key prefixes, and the largest
entries with their ages. Key classification is a bounded
heuristic over the key shapes the shared actions and buildx
emit; an unrecognized key reports as other.
"""

import json
import os
import re
import sys
from datetime import datetime, timezone

GB = 1_000_000_000


def fail(message):
    print(f"::error::{message}", file=sys.stderr)
    sys.exit(2)


def parse_time(value, field):
    if not isinstance(value, str) or not value:
        fail(f"cache entry has no {field}")
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        fail(f"cache entry has an unparsable {field}: {value}")
    if parsed.tzinfo is None:
        fail(f"cache entry has a timezone-free {field}: {value}")
    return parsed


def classify(key):
    if key.startswith("v0-rust"):
        return "rust"
    if key.startswith(("buildkit-", "index-", "manifest-")):
        return "docker"
    if "sccache" in key:
        return "sccache"
    if key.startswith(("apt-", "dod-")):
        return "apt-dod"
    return "other"


def ref_class(ref):
    if ref == "refs/heads/main":
        return "main"
    if ref.startswith("refs/pull/"):
        return "pull"
    if ref.startswith("refs/tags/") or "/refs/tags/" in ref:
        return "tag"
    return "other-branch"


def key_prefix(key):
    # A trailing hash segment names one generation; stripping
    # every trailing hash groups generations under one prefix.
    prefix = re.sub(r"#\d+$", "", key)
    while True:
        stripped = re.sub(r"[-:][0-9a-fA-F]{6,64}$", "", prefix)
        if stripped == prefix or not stripped:
            return prefix
        prefix = stripped


def gb(size):
    return f"{size / GB:.2f}"


def main():
    repository = os.environ.get("REPOSITORY", "")
    budget_gb = float(os.environ.get("BUDGET_GB", "10"))
    stale_days = int(os.environ.get("STALE_DAYS", "7"))
    fail_over = os.environ.get("FAIL_OVER_BUDGET", "false") == "true"
    limit = int(os.environ.get("LIMIT", "1000"))
    now_value = os.environ.get("CACHE_AUDIT_NOW", "")
    now = parse_time(now_value, "now") if now_value else datetime.now(timezone.utc)

    try:
        entries = json.load(sys.stdin)
    except (json.JSONDecodeError, UnicodeDecodeError) as error:
        fail(f"cache list is not a JSON array: {error}")
    if not isinstance(entries, list):
        fail("cache list is not a JSON array")

    rows = []
    for entry in entries:
        if not isinstance(entry, dict):
            fail("cache entry is not an object")
        key = entry.get("key")
        ref = entry.get("ref")
        size = entry.get("sizeInBytes")
        if not isinstance(key, str) or not key:
            fail("cache entry has no key")
        if not isinstance(ref, str) or not ref:
            fail(f"cache entry {key} has no ref")
        if not isinstance(size, int) or isinstance(size, bool) or size < 0:
            fail(f"cache entry {key} has no valid sizeInBytes")
        rows.append(
            {
                "key": key,
                "ref": ref,
                "size": size,
                "created": parse_time(entry.get("createdAt"), "createdAt"),
                "accessed": parse_time(
                    entry.get("lastAccessedAt"), "lastAccessedAt"
                ),
                "class": classify(key),
                "ref_class": ref_class(ref),
                "prefix": key_prefix(key),
            }
        )

    total = sum(row["size"] for row in rows)
    budget = budget_gb * GB
    percent = (100.0 * total / budget) if budget else 0.0
    over = total > budget
    stale = [
        row for row in rows if (now - row["accessed"]).days > stale_days
    ]
    stale_size = sum(row["size"] for row in stale)

    lines = [f"## Cache audit {repository}", ""]
    pool = (
        f"- pool: {gb(total)} GB of {budget_gb:g} GB budget "
        f"({percent:.0f}%), {len(rows)} entries"
    )
    if len(rows) >= limit:
        pool += (
            f"; the list stops at the limit of {limit}, "
            "so the pool total is a lower bound"
        )
    lines.append(pool)
    lines.append(
        f"- stale (not accessed in over {stale_days} d): "
        f"{len(stale)} entries, {gb(stale_size)} GB"
    )
    if rows:
        oldest = min(rows, key=lambda row: row["created"])
        coldest = min(rows, key=lambda row: row["accessed"])
        lines.append(
            f"- oldest entry created {oldest['created'].date()} "
            f"({(now - oldest['created']).days} d); least recently "
            f"accessed {coldest['accessed'].date()} "
            f"({(now - coldest['accessed']).days} d)"
        )

    def table(title, groups):
        lines.extend(["", f"### {title}", "", "| group | entries | GB | share |",
                      "|---|---|---|---|"])
        for name, group in sorted(
            groups.items(), key=lambda item: -sum(r["size"] for r in item[1])
        ):
            size = sum(r["size"] for r in group)
            share = (100.0 * size / total) if total else 0.0
            lines.append(
                f"| {name} | {len(group)} | {gb(size)} | {share:.0f}% |"
            )

    by_class = {}
    by_ref = {}
    by_prefix = {}
    for row in rows:
        by_class.setdefault(row["class"], []).append(row)
        by_ref.setdefault(row["ref_class"], []).append(row)
        by_prefix.setdefault(row["prefix"], []).append(row)
    table("By cache class", by_class)
    table("By ref class", by_ref)

    lines.extend(
        ["", "### Top key prefixes", "",
         "| prefix | entries | GB | newest created |",
         "|---|---|---|---|"]
    )
    prefixes = sorted(
        by_prefix.items(), key=lambda item: -sum(r["size"] for r in item[1])
    )[:10]
    for prefix, group in prefixes:
        size = sum(r["size"] for r in group)
        newest = max(r["created"] for r in group).date()
        lines.append(
            f"| `{prefix.replace('|', chr(92) + '|')}` | {len(group)} "
            f"| {gb(size)} | {newest} |"
        )

    lines.extend(
        ["", "### Largest entries", "",
         "| GB | ref | created | last accessed | key |",
         "|---|---|---|---|---|"]
    )
    for row in sorted(rows, key=lambda r: -r["size"])[:10]:
        key = row["key"].replace("|", "\\|")
        if len(key) > 80:
            key = key[:77] + "..."
        lines.append(
            f"| {gb(row['size'])} | {row['ref']} | {row['created'].date()} "
            f"| {row['accessed'].date()} | `{key}` |"
        )
    lines.append("")

    report = "\n".join(lines)
    print(report)
    summary = os.environ.get("GITHUB_STEP_SUMMARY", "")
    if summary:
        with open(summary, "a", encoding="utf-8") as handle:
            handle.write(report + "\n")
    output = os.environ.get("GITHUB_OUTPUT", "")
    if output:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"pool-bytes={total}\n")
            handle.write(f"pool-percent={percent:.0f}\n")
            handle.write(f"over-budget={'true' if over else 'false'}\n")

    if over:
        print(
            f"::warning::cache pool {gb(total)} GB is over the "
            f"{budget_gb:g} GB budget for {repository}: eviction "
            "churn drops the least recently used generations"
        )
        if fail_over:
            print(
                f"::error::cache pool over budget for {repository}",
                file=sys.stderr,
            )
            sys.exit(1)


if __name__ == "__main__":
    main()
