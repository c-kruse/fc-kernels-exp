#!/usr/bin/env bash
set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
experiment_dir=$(cd -- "$script_dir/.." && pwd)
# shellcheck source=../experiment.env
source "$experiment_dir/experiment.env"

usage() {
  echo "usage: $0 <profile.resolved.config> <prepared-source> <output-directory>" >&2
  exit 2
}
[[ $# == 3 ]] || usage
resolved=$(realpath -- "$1")
source_dir=$(realpath -- "$2")
output=$3
builder=${KERNEL_EXP_BUILDER_IMAGE:-$REFERENCE_BUILDER_IMAGE}
jobs=${KERNEL_EXP_BUILD_JOBS:-$(nproc)}

[[ -f $resolved && -f $source_dir/.kernel-experiment-source.json ]] || { echo "error: invalid config or source" >&2; exit 1; }
[[ ! -e $output ]] || { echo "error: output already exists: $output" >&2; exit 1; }
docker image inspect "$builder" >/dev/null
mkdir -p "$output"
output=$(realpath -- "$output")
work=$(mktemp -d "${KERNEL_EXP_BUILD_TMP:-/tmp}/fc-kernel-build.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
cp "$resolved" "$work/.config"

exec 9>"$BUILD_LOCK"
flock 9
started=$(date -u +%Y-%m-%dT%H:%M:%SZ)
start_epoch=$(date +%s)
docker run --rm --user "$(id -u):$(id -g)" --security-opt label=disable \
  -e HOME=/tmp -v "$source_dir:/src:ro" -v "$work:/work" -v "$resolved:/input/resolved.config:ro" \
  -v "$output:/out" "$builder" bash -Eeuo pipefail -c "
    make -s -C /src O=/work ARCH=$KERNEL_ARCH olddefconfig
    cmp /input/resolved.config /work/.config
    make -s -C /src O=/work ARCH=$KERNEL_ARCH -j$jobs vmlinux
    make -s -C /src O=/work ARCH=$KERNEL_ARCH kernelrelease > /out/kernelrelease.txt
    objcopy --strip-debug /work/vmlinux /out/vmlinux.bin
    gzip -n -9 -c /out/vmlinux.bin > /out/vmlinux.bin.gz
    size --format=sysv /work/vmlinux > /out/sections.txt
    readelf -S -W /work/vmlinux > /out/elf-sections.txt
  " 2>&1 | tee "$output/build.log"
finished=$(date -u +%Y-%m-%dT%H:%M:%SZ)
duration=$(($(date +%s) - start_epoch))
builder_id=$(docker image inspect "$builder" --format '{{.Id}}')
binary_sha=$(sha256sum "$output/vmlinux.bin" | awk '{print $1}')
binary_bytes=$(stat -c %s "$output/vmlinux.bin")
gzip_bytes=$(stat -c %s "$output/vmlinux.bin.gz")

python3 - "$output/build-metadata.json" <<PY
import json
from pathlib import Path

data = {
    "started_utc": "$started",
    "finished_utc": "$finished",
    "duration_seconds": $duration,
    "builder_image_requested": "$builder",
    "builder_image_id": "$builder_id",
    "build_command": "make -s -C /src O=/work ARCH=$KERNEL_ARCH -j$jobs vmlinux",
    "architecture": "$KERNEL_ARCH",
    "jobs": $jobs,
    "kernel_binary": "vmlinux.bin",
    "kernel_binary_sha256": "$binary_sha",
    "kernel_binary_bytes": $binary_bytes,
    "kernel_binary_gzip_n9_bytes": $gzip_bytes,
    "compressed_measurement_note": "gzip -n -9 of the Firecracker ELF; not a separately booted bzImage",
}
Path("$output/build-metadata.json").write_text(
    json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8"
)
PY
(
  cd "$output"
  sha256sum build.log build-metadata.json elf-sections.txt kernelrelease.txt \
    sections.txt vmlinux.bin vmlinux.bin.gz >kernel.SHA256SUMS
)
printf '%s\n' "$output"
