#!/usr/bin/env python3
"""Structural checks for dashboards/live-video.json that helm unittest cannot express.

Run: python3 -I charts/monitoring/tests/live_video_dashboard_check.py
"""
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
DASHBOARD = os.path.join(HERE, "..", "dashboards", "live-video.json")

NEW_TITLES = [
    "Viewers per teamspace",
    "Relay video in / out (Mbit/s)",
    "Open camera connections",
    "Dialer sessions by result (per hour)",
    "Allocations",
    "Connections by listener",
    "Traffic by listener (Mbit/s)",
    "Viewers and egress per camera",
]

# Every series of these families must pin its scrape job.
JOB_FAMILIES = {
    "paths": "media-relay",
    "wg_media_dialer": "media-dialer",
    "stunner_": "stunner-browser",
}


def panels(rows):
    for panel in rows:
        yield panel
        if panel.get("type") == "row":
            yield from panels(panel.get("panels", []))


def main():
    errors = []
    with open(DASHBOARD, encoding="utf-8") as fh:
        dashboard = json.load(fh)
    all_panels = list(panels(dashboard["panels"]))

    titles = {p.get("title") for p in all_panels}
    for title in NEW_TITLES:
        if title not in titles:
            errors.append(f"missing panel title: {title}")

    ids = [p["id"] for p in all_panels]
    duplicates = sorted({i for i in ids if ids.count(i) > 1})
    if duplicates:
        errors.append(f"duplicate panel ids: {duplicates}")

    for panel in all_panels:
        for target in panel.get("targets", []):
            expr = target.get("expr", "")
            for family, job in JOB_FAMILIES.items():
                if family not in expr:
                    continue
                if re.search(r'\bjob="%s"' % re.escape(job), expr) is None:
                    errors.append(
                        f'panel {panel["id"]} ({panel.get("title")}): {family} expr '
                        f'does not pin job="{job}": {expr}'
                    )

    if errors:
        for err in errors:
            print(f"FAIL {err}")
        return 1
    print(f"OK {len(all_panels)} panels, {len(NEW_TITLES)} new titles present, ids unique, jobs pinned")
    return 0


if __name__ == "__main__":
    sys.exit(main())
