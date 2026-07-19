#!/usr/bin/env bash
set -Eeuo pipefail

[[ $# == 1 ]] || { echo "usage: $0 <run-directory>" >&2; exit 2; }
run_dir=$(realpath -- "$1")
[[ -f $run_dir/provenance.json && -f $run_dir/result.json ]] || {
  echo "error: provenance.json and result.json are required before hashing" >&2
  exit 1
}
temporary=$(mktemp "$run_dir/.SHA256SUMS.XXXXXXXX")
trap 'rm -f -- "$temporary"' EXIT
(
  cd "$run_dir"
  find . -type f ! -name SHA256SUMS ! -name '.SHA256SUMS.*' -print0 \
    | sort -z | xargs -0 -r sha256sum
) >"$temporary"
mv "$temporary" "$run_dir/SHA256SUMS"
trap - EXIT
