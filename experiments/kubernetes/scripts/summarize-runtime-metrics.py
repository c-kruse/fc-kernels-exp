#!/usr/bin/env python3
"""Summarize repeated timing/memory samples without implying single-run precision."""

from __future__ import annotations

import argparse
import csv
import json
import statistics
from pathlib import Path


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("input", type=Path, help="CSV with run_id and numeric measurement columns")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    with args.input.open(newline="", encoding="utf-8") as stream:
        rows = list(csv.DictReader(stream))
    if len(rows) < 3:
        raise SystemExit("at least three repeated samples are required")
    columns = [column for column in rows[0] if column != "run_id"]
    summary: dict[str, object] = {"sample_count": len(rows), "metrics": {}}
    for column in columns:
        values = [float(row[column]) for row in rows]
        summary["metrics"][column] = {
            "mean": statistics.fmean(values),
            "sample_standard_deviation": statistics.stdev(values),
            "minimum": min(values),
            "maximum": max(values),
            "samples": values,
        }
    args.output.write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
