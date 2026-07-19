#!/usr/bin/env bash
set -Eeuo pipefail
[[ $# == 3 ]] || { echo "usage: $0 <vxlan|wireguard-native> <prepared-source> <output-directory>" >&2; exit 2; }
profile=$1; source_dir=$(realpath -- "$2"); out=$3
case $profile in
  vxlan) symbols=(NETFILTER_XT_MATCH_STATISTIC VXLAN IP_SET IP_SET_HASH_IP IP_SET_HASH_NET NETFILTER_XT_SET NETFILTER_XT_MATCH_PHYSDEV NETFILTER_XT_MATCH_LIMIT NETFILTER_XT_TARGET_NFLOG) ;;
  wireguard-native) symbols=(NETFILTER_XT_MATCH_STATISTIC IP_SET IP_SET_HASH_IP IP_SET_HASH_NET NETFILTER_XT_SET NETFILTER_XT_MATCH_PHYSDEV NETFILTER_XT_MATCH_LIMIT NETFILTER_XT_TARGET_NFLOG) ;;
  *) exit 2 ;;
esac
[[ ! -e $out ]] || { echo "error: output exists: $out" >&2; exit 1; }; mkdir -p "$out"
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(git -C "$script_dir" rev-parse --show-toplevel)
foundation=37b86cf4ed7e76bb371060b813a6ee40f39f8876
fragment_path=experiments/kubernetes/profiles/k3s-vxlan.fragment
[[ $profile == wireguard-native ]] && fragment_path=experiments/kubernetes/profiles/k3s-wireguard.fragment
git -C "$repo" show "$foundation:$fragment_path" >"$out/passing.fragment"
for symbol in "${symbols[@]}"; do
  run="$out/CONFIG_${symbol}"; fragment="$out/CONFIG_${symbol}.fragment"
  awk -v assignment="CONFIG_${symbol}=y" '$0 != assignment' "$out/passing.fragment" >"$fragment"
  [[ $(wc -l <"$fragment") -eq $(($(wc -l <"$out/passing.fragment") - 1)) ]] || { echo "error: CONFIG_${symbol} is not a direct assignment" >&2; exit 1; }
  "$script_dir/../scripts/prepare-config.sh" "k3s-$profile-ablate-CONFIG_${symbol}" "$fragment" "$source_dir" "$run"
  diff -u "$out/passing.fragment" "$fragment" >"$run/fragment-vs-pass.diff" || true
done
printf '%s\n' "Each directory was independently merged with the immutable baseline seed and resolved with olddefconfig. config-delta.json is semantic delta versus normalized baseline; fragment-vs-pass.diff and effective-resolved.diff preserve direct removal and Kconfig collateral (including NETFILTER_NETLINK_LOG for NFLOG)." >"$out/README"
