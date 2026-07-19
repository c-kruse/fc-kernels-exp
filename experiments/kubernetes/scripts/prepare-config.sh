#!/usr/bin/env bash
set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
experiment_dir=$(cd -- "$script_dir/.." && pwd)
repo_dir=$(git -C "$experiment_dir" rev-parse --show-toplevel)
# shellcheck source=../experiment.env
source "$experiment_dir/experiment.env"

usage() {
  echo "usage: $0 <profile-name> <fragment> <prepared-source> <output-directory>" >&2
  exit 2
}
[[ $# == 4 ]] || usage
profile=$1
fragment=$(realpath -- "$2")
source_dir=$(realpath -- "$3")
output=$4
builder=${KERNEL_EXP_BUILDER_IMAGE:-$REFERENCE_BUILDER_IMAGE}

[[ -f $source_dir/.kernel-experiment-source.json ]] || { echo "error: source was not made by prepare-source.sh" >&2; exit 1; }
[[ -f $fragment ]] || { echo "error: fragment not found: $fragment" >&2; exit 1; }
[[ ! -e $output ]] || { echo "error: output already exists: $output" >&2; exit 1; }
docker image inspect "$builder" >/dev/null
mkdir -p "$output"
output=$(realpath -- "$output")
trap 'rm -rf -- "$output/.baseline-work" "$output/.profile-work"' EXIT

git -C "$repo_dir" cat-file -e "$BASELINE_COMMIT^{commit}"
git -C "$repo_dir" show "$BASELINE_COMMIT:$BASELINE_CONFIG_PATH" >"$output/baseline.seed.config"
cp -- "$fragment" "$output/profile.fragment"
mkdir "$output/.baseline-work" "$output/.profile-work"
cp "$output/baseline.seed.config" "$output/.baseline-work/.config"

run_olddefconfig() {
  local work=$1
  docker run --rm --user "$(id -u):$(id -g)" --security-opt label=disable \
    -e HOME=/tmp -v "$source_dir:/src:ro" -v "$work:/work" "$builder" \
    make -s -C /src O=/work ARCH="$KERNEL_ARCH" olddefconfig
}

exec 9>"$BUILD_LOCK"
flock 9
run_olddefconfig "$output/.baseline-work"
cp "$output/.baseline-work/.config" "$output/baseline.resolved.config"

KCONFIG_CONFIG="$output/.profile-work/.config" \
  "$source_dir/scripts/kconfig/merge_config.sh" -m -O "$output/.profile-work" \
  "$output/baseline.seed.config" "$output/profile.fragment" \
  >"$output/merge-config.log"
cp "$output/.profile-work/.config" "$output/profile.seed.config"
run_olddefconfig "$output/.profile-work"
cp "$output/.profile-work/.config" "$output/profile.resolved.config"

diff -u "$output/baseline.seed.config" "$output/baseline.resolved.config" \
  >"$output/baseline-normalization.diff" || true
diff -u "$output/baseline.seed.config" "$output/profile.seed.config" \
  >"$output/requested-seed.diff" || true
diff -u "$output/baseline.resolved.config" "$output/profile.resolved.config" \
  >"$output/effective-resolved.diff" || true

"$script_dir/config-delta.py" \
  --baseline-seed "$output/baseline.seed.config" \
  --baseline-resolved "$output/baseline.resolved.config" \
  --profile-seed "$output/profile.seed.config" \
  --profile-resolved "$output/profile.resolved.config" \
  --fragment "$output/profile.fragment" \
  --output "$output/config-delta.json" --strict

builder_id=$(docker image inspect "$builder" --format '{{.Id}}')
docker run --rm --entrypoint sh "$builder" -c \
  'printf "compiler="; gcc --version | head -1; printf "linker="; ld --version | head -1; printf "make="; make --version | head -1; printf "pahole="; pahole --version' \
  >"$output/toolchain.txt"
cp "$source_dir/.kernel-experiment-source.json" "$output/kernel-source.json"
python3 - "$output/config-metadata.json" <<PY
import json
from pathlib import Path

data = {
    "profile": "$profile",
    "baseline_repository": "$BASELINE_REPOSITORY",
    "baseline_commit": "$BASELINE_COMMIT",
    "baseline_config_path": "$BASELINE_CONFIG_PATH",
    "kernel_source_repository": "$KERNEL_SOURCE_REPOSITORY",
    "kernel_source_commit": "$KERNEL_SOURCE_COMMIT",
    "kernel_source_tag": "$KERNEL_SOURCE_TAG",
    "kernel_patch_sha256": "$KERNEL_PATCH_SHA256",
    "architecture": "$KERNEL_ARCH",
    "builder_image_requested": "$builder",
    "builder_image_id": "$builder_id",
    "normalization_command": "make -s -C /src O=/work ARCH=$KERNEL_ARCH olddefconfig",
}
Path("$output/config-metadata.json").write_text(
    json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8"
)
PY
(
  cd "$output"
  sha256sum baseline.seed.config baseline.resolved.config profile.fragment \
    profile.seed.config profile.resolved.config baseline-normalization.diff \
    requested-seed.diff effective-resolved.diff config-delta.json \
    config-metadata.json kernel-source.json toolchain.txt >config.SHA256SUMS
)
printf '%s\n' "$output"
