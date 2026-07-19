#!/usr/bin/env python3
"""Emit semantic seed/resolved Kconfig deltas and enforce experiment invariants."""

from __future__ import annotations

import argparse
import json
import re
from pathlib import Path

ASSIGNMENT = re.compile(r"^(CONFIG_[A-Za-z0-9_]+)=(.*)$")
DISABLED = re.compile(r"^# (CONFIG_[A-Za-z0-9_]+) is not set$")


def config(path: Path) -> dict[str, str]:
    result: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        match = ASSIGNMENT.match(line)
        if match:
            result[match.group(1)] = match.group(2)
            continue
        match = DISABLED.match(line)
        if match:
            result[match.group(1)] = "n"
    return result


def state(values: dict[str, str], symbol: str) -> str:
    return values.get(symbol, "absent")


def changes(left: dict[str, str], right: dict[str, str]) -> list[dict[str, str]]:
    return [
        {"symbol": symbol, "before": state(left, symbol), "after": state(right, symbol)}
        for symbol in sorted(left.keys() | right.keys())
        if state(left, symbol) != state(right, symbol)
    ]


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--baseline-seed", type=Path, required=True)
    parser.add_argument("--baseline-resolved", type=Path, required=True)
    parser.add_argument("--profile-seed", type=Path, required=True)
    parser.add_argument("--profile-resolved", type=Path, required=True)
    parser.add_argument("--fragment", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--strict", action="store_true")
    args = parser.parse_args()

    baseline_seed = config(args.baseline_seed)
    baseline_resolved = config(args.baseline_resolved)
    profile_seed = config(args.profile_seed)
    profile_resolved = config(args.profile_resolved)
    requested = config(args.fragment)
    seed_delta = changes(baseline_seed, profile_seed)
    resolved_delta = changes(baseline_resolved, profile_resolved)
    closure = [item for item in resolved_delta if item["symbol"] not in requested]

    requested_rows = []
    errors = []
    for symbol, requested_state in sorted(requested.items()):
        row = {
            "symbol": symbol,
            "requested": requested_state,
            "baseline_seed": state(baseline_seed, symbol),
            "profile_seed": state(profile_seed, symbol),
            "baseline_resolved": state(baseline_resolved, symbol),
            "profile_resolved": state(profile_resolved, symbol),
        }
        requested_rows.append(row)
        if row["profile_resolved"] != requested_state:
            errors.append(
                f"{symbol}: requested {requested_state}, resolved {row['profile_resolved']}"
            )

    if state(profile_resolved, "CONFIG_MODULES") != "n":
        errors.append("CONFIG_MODULES must resolve to n")
    modules = sorted(symbol for symbol, value in profile_resolved.items() if value == "m")
    if modules:
        errors.append("module-valued symbols are forbidden: " + ", ".join(modules))

    output = {
        "requested": requested_rows,
        "seed_delta": seed_delta,
        "effective_resolved_delta": resolved_delta,
        "kconfig_closure": closure,
        "invariants": {
            "config_modules": state(profile_resolved, "CONFIG_MODULES"),
            "module_valued_symbols": modules,
            "errors": errors,
        },
    }
    args.output.write_text(json.dumps(output, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    if args.strict and errors:
        for error in errors:
            print(f"error: {error}")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
