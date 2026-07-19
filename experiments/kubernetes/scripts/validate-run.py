#!/usr/bin/env python3
"""Validate the common run contract and every artifact hash."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
from pathlib import Path

HASH = re.compile(r"^[0-9a-f]{64}$")
REQUIRED_PROVENANCE = [
    "schema_version",
    "experiment.id",
    "experiment.timestamp_utc",
    "experiment.run_type",
    "baseline.repository",
    "baseline.commit",
    "baseline.config_path",
    "baseline.seed_config_sha256",
    "baseline.resolved_config_sha256",
    "kernel.source_repository",
    "kernel.source_commit",
    "kernel.patch_sha256",
    "kernel.release",
    "kernel.architecture",
    "kernel.modules",
    "kernel.profile_fragment_sha256",
    "kernel.resolved_config_sha256",
    "kernel.binary_sha256",
    "builder.image_id",
    "builder.compiler",
    "builder.linker",
    "builder.build_command",
    "firecracker.version",
    "firecracker.binary_sha256",
    "firecracker.config_sha256",
    "firecracker.boot_args",
    "guest.rootfs_sha256",
    "guest.uname",
    "guest.runtime_config_sha256",
    "topology.kubernetes_nodes",
    "topology.microvms",
    "validation.core_script_sha256",
    "validation.extended_script_sha256",
    "validation.source_namespaces",
    "kubernetes.distribution",
    "kubernetes.version",
    "kubernetes.kube_proxy_mode",
    "kubernetes.images",
]


def dotted(data: object, path: str) -> object:
    current = data
    for part in path.split("."):
        if not isinstance(current, dict) or part not in current:
            raise KeyError(path)
        current = current[part]
    return current


def meaningful(value: object) -> bool:
    return value is not None and value != "" and value != "PENDING" and value != [] and value != {}


def verify_sums(root: Path) -> list[str]:
    errors = []
    sums = root / "SHA256SUMS"
    if not sums.is_file():
        return ["SHA256SUMS is missing"]
    for line in sums.read_text(encoding="utf-8").splitlines():
        digest, relative = line.split(maxsplit=1)
        relative = relative.lstrip("*")
        path = root / relative
        if not path.is_file():
            errors.append(f"hashed artifact missing: {relative}")
            continue
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != digest:
            errors.append(f"hash mismatch: {relative}")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("run_directory", type=Path)
    parser.add_argument("--allow-incomplete", action="store_true")
    args = parser.parse_args()
    root = args.run_directory.resolve()
    errors: list[str] = []
    try:
        provenance = json.loads((root / "provenance.json").read_text(encoding="utf-8"))
        result = json.loads((root / "result.json").read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        print(f"error: {error}")
        return 1
    for path in REQUIRED_PROVENANCE:
        try:
            value = dotted(provenance, path)
        except KeyError:
            errors.append(f"missing provenance field: {path}")
            continue
        if not args.allow_incomplete and not meaningful(value):
            errors.append(f"incomplete provenance field: {path}")
    if provenance.get("kernel", {}).get("modules") is not False:
        errors.append("kernel.modules must be false")
    for name, value in _walk(provenance):
        if name.endswith("sha256") and meaningful(value) and not HASH.fullmatch(str(value)):
            errors.append(f"invalid SHA-256 at {name}: {value}")
    if result.get("experiment_id") != provenance.get("experiment", {}).get("id"):
        errors.append("result experiment_id does not match provenance")
    if result.get("status") not in {"pass", "fail", "blocked"}:
        errors.append("result.status must be pass, fail, or blocked")
    if not args.allow_incomplete:
        errors.extend(verify_sums(root))
    for error in errors:
        print(f"error: {error}")
    return bool(errors)


def _walk(value: object, prefix: str = ""):
    if isinstance(value, dict):
        for key, child in value.items():
            name = f"{prefix}.{key}" if prefix else key
            yield from _walk(child, name)
    else:
        yield prefix, value


if __name__ == "__main__":
    raise SystemExit(main())
