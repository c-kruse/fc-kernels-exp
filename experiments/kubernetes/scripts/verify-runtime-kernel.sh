#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  echo "usage: $0 <expected-resolved-config> <output-directory>" >&2
  exit 2
}
[[ $# == 2 ]] || usage
expected=$(realpath -- "$1")
output=$2
mkdir -p "$output"

uname -a >"$output/uname.txt"
cat /proc/version >"$output/proc-version.txt"
cat /proc/cmdline >"$output/proc-cmdline.txt"
[[ -r /proc/config.gz ]] || { echo "error: /proc/config.gz unavailable" >&2; exit 1; }
zcat /proc/config.gz >"$output/runtime.config"
grep -Fx '# CONFIG_MODULES is not set' "$output/runtime.config"
if [[ -r /proc/modules ]]; then
  cat /proc/modules >"$output/proc-modules.txt"
  [[ ! -s $output/proc-modules.txt ]] || { echo "error: runtime module list is non-empty" >&2; exit 1; }
else
  printf 'unavailable because CONFIG_MODULES=n\n' >"$output/proc-modules.txt"
fi
find /lib/modules -type f -print 2>/dev/null >"$output/lib-modules-files.txt" || true
[[ ! -s $output/lib-modules-files.txt ]] || { echo "error: module files present in guest" >&2; exit 1; }
diff -u "$expected" "$output/runtime.config" >"$output/expected-runtime.diff" || {
  echo "error: runtime config differs from the bound resolved config" >&2
  exit 1
}
sha256sum "$expected" "$output/runtime.config" >"$output/runtime-config.SHA256SUMS"
