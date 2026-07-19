#!/usr/bin/env bash
set -Eeuo pipefail
[[ $# == 3 ]] || { echo "usage: $0 <vxlan|wireguard-native> <passing-profile.resolved.config> <output-directory>" >&2; exit 2; }
profile=$1; passing=$(realpath -- "$2"); out=$3
case $profile in
  vxlan) symbols=(NETFILTER_XT_MATCH_STATISTIC VXLAN IP_SET IP_SET_HASH_IP IP_SET_HASH_NET NETFILTER_XT_SET NETFILTER_XT_MATCH_PHYSDEV NETFILTER_XT_MATCH_LIMIT NETFILTER_XT_TARGET_NFLOG) ;;
  wireguard-native) symbols=(NETFILTER_XT_MATCH_STATISTIC IP_SET IP_SET_HASH_IP IP_SET_HASH_NET NETFILTER_XT_SET NETFILTER_XT_MATCH_PHYSDEV NETFILTER_XT_MATCH_LIMIT NETFILTER_XT_TARGET_NFLOG) ;;
  *) exit 2 ;;
esac
[[ ! -e $out ]] || { echo "error: output exists: $out" >&2; exit 1; }; mkdir -p "$out"
for symbol in "${symbols[@]}"; do
  file="$out/CONFIG_${symbol}.config"; cp -- "$passing" "$file"
  # Exactly one assignment is changed.  In particular NFLOG does not disable
  # NETFILTER_NETLINK_LOG, so that dependency is retained as collateral.
  sed -i -E "s/^(CONFIG_${symbol})=.*/# \\1 is not set/" "$file"
  grep -Fxq "# CONFIG_${symbol} is not set" "$file" || { echo "error: CONFIG_${symbol} absent" >&2; exit 1; }
done
printf '%s\n' "Run olddefconfig separately on each generated seed and preserve its diff as ablation collateral." >"$out/README"
