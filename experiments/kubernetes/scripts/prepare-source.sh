#!/usr/bin/env bash
set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
experiment_dir=$(cd -- "$script_dir/.." && pwd)
repo_dir=$(git -C "$experiment_dir" rev-parse --show-toplevel)
# shellcheck source=../experiment.env
source "$experiment_dir/experiment.env"

usage() {
  cat >&2 <<EOF
usage: $0 [destination] [kernel-git-repository]

Materialize the exact upstream source commit without generated files, then
apply the committed E2B patch. The default destination is shared tmpfs and the
default object source is the prior local Amazon Linux clone.
EOF
  exit 2
}

[[ $# -le 2 ]] || usage
destination=${1:-/dev/shm/fc-kernels-exp-linux-${KERNEL_SOURCE_COMMIT:0:12}}
kernel_git=${2:-/home/christian/github.com/e2b-dev/fc-kernels/linux}
marker=$destination/.kernel-experiment-source.json
patch=$repo_dir/$KERNEL_PATCH_PATH

if [[ -f $marker ]]; then
  python3 - "$marker" "$KERNEL_SOURCE_COMMIT" "$KERNEL_PATCH_SHA256" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data["source_commit"] == sys.argv[2], data
assert data["patch_sha256"] == sys.argv[3], data
PY
  printf '%s\n' "$destination"
  exit 0
fi
[[ ! -e $destination ]] || { echo "error: refusing non-experiment destination: $destination" >&2; exit 1; }
[[ -d $kernel_git ]] || { echo "error: kernel git repository not found: $kernel_git" >&2; exit 1; }
[[ $(sha256sum "$patch" | awk '{print $1}') == "$KERNEL_PATCH_SHA256" ]] || {
  echo "error: downstream patch hash differs from experiment.env" >&2
  exit 1
}
git -C "$kernel_git" cat-file -e "$KERNEL_SOURCE_COMMIT^{commit}"

exec 9>"$BUILD_LOCK.source"
flock 9
if [[ -f $marker ]]; then
  printf '%s\n' "$destination"
  exit 0
fi

parent=$(dirname -- "$destination")
mkdir -p "$parent"
temporary=$(mktemp -d "$parent/.kernel-source.XXXXXXXX")
trap 'rm -rf -- "$temporary"' EXIT
git -C "$kernel_git" archive --format=tar "$KERNEL_SOURCE_COMMIT" | tar -xf - -C "$temporary"
patch -d "$temporary" -p1 --forward <"$patch"

source_tree=$(git -C "$kernel_git" show -s --format=%T "$KERNEL_SOURCE_COMMIT")
python3 - "$temporary/.kernel-experiment-source.json" <<PY
import json
from pathlib import Path

data = {
    "source_repository": "$KERNEL_SOURCE_REPOSITORY",
    "source_commit": "$KERNEL_SOURCE_COMMIT",
    "source_tree": "$source_tree",
    "source_tag": "$KERNEL_SOURCE_TAG",
    "patch_path": "$KERNEL_PATCH_PATH",
    "patch_sha256": "$KERNEL_PATCH_SHA256",
}
Path("$temporary/.kernel-experiment-source.json").write_text(
    json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8"
)
PY
mv -- "$temporary" "$destination"
trap - EXIT
printf '%s\n' "$destination"
