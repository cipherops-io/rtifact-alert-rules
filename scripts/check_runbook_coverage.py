#!/usr/bin/env python3
"""Fail when an alert points at a structured (YAML) runbook that has no entry for it.

forge picks the runbook entry for a firing alert by matching the alert title
against each common_alerts[] entry's name and patterns. An alert whose name
appears in no entry still gets an entry: the one that shares the most words
with its title (e.g. CNPGClusterLowCacheHitRatio got the XID-wraparound steps).
The RCA then runs the wrong diagnostics.

For every alert in rules/ whose `runbook` label is a .yaml/.yml file, this
script requires:

  * exactly one common_alerts[] entry lists the alert name (case-insensitive)
    as its `name` or in its `patterns`.

Markdown runbooks are skipped: forge does not run steps from them.

Exits non-zero if any alert fails.
"""

from __future__ import annotations

import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent


def entry_names(entry: dict) -> set[str]:
    names = {str(entry.get("name") or "").lower()}
    names.update(str(p).lower() for p in (entry.get("patterns") or []))
    names.discard("")
    return names


def main() -> int:
    runbooks: dict[str, list[dict]] = {}
    errors: list[str] = []
    checked = 0

    for rule_file in sorted((ROOT / "rules").rglob("*.yml")):
        doc = yaml.safe_load(rule_file.read_text()) or {}
        for group in doc.get("groups") or []:
            for rule in group.get("rules") or []:
                alert = rule.get("alert")
                if not alert:
                    continue
                runbook = str((rule.get("labels") or {}).get("runbook") or "")
                if not runbook.endswith((".yaml", ".yml")):
                    continue
                if runbook not in runbooks:
                    path = ROOT / runbook
                    if not path.exists():
                        runbooks[runbook] = []
                    else:
                        data = yaml.safe_load(path.read_text()) or {}
                        runbooks[runbook] = [
                            e for e in (data.get("common_alerts") or []) if isinstance(e, dict)
                        ]
                checked += 1
                owners = [e.get("name") for e in runbooks[runbook] if alert.lower() in entry_names(e)]
                where = f"{rule_file.relative_to(ROOT)}: {alert}"
                if not owners:
                    errors.append(
                        f"{where}: no common_alerts entry in {runbook} lists this alert in name/patterns "
                        "— forge would run another entry's steps for it"
                    )
                elif len(owners) > 1:
                    errors.append(f"{where}: listed by several entries in {runbook}: {', '.join(map(str, owners))}")

    for e in errors:
        print(f"ERROR {e}")
    if errors:
        print(f"\n{len(errors)} alert(s) without exactly one runbook entry ({checked} checked).")
        return 1
    print(f"Runbook coverage OK: {checked} alerts with YAML runbooks each have exactly one entry.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
