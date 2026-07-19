#!/usr/bin/env bash
set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
experiment_dir=$(cd -- "$script_dir/.." && pwd)
workload=$experiment_dir/workloads/core.yaml
policy=$experiment_dir/workloads/baseline-policy.yaml

usage() {
  cat >&2 <<EOF
usage: $0 --log-dir DIR [--workload FILE] [--policy FILE] -- KUBECTL [ARG ...]

The command after -- must be the exact kubectl invocation for the profile.
This script is intentionally distribution-neutral and must remain unchanged
between passing and ablation runs.
EOF
  exit 2
}

log_dir=
while [[ $# -gt 0 ]]; do
  case $1 in
    --log-dir) log_dir=$2; shift 2 ;;
    --workload) workload=$2; shift 2 ;;
    --policy) policy=$2; shift 2 ;;
    --) shift; break ;;
    *) usage ;;
  esac
done
[[ -n $log_dir && $# -gt 0 ]] || usage
kube=("$@")
mkdir -p "$log_dir"
exec > >(tee "$log_dir/core-validation.log") 2>&1

capture() {
  local rc=$?
  set +e
  "${kube[@]}" get nodes,pods,services,endpointslices,networkpolicies -A -o wide >"$log_dir/resources.txt" 2>&1
  "${kube[@]}" get endpointslice -n kernel-exp -l kubernetes.io/service-name=backend-clusterip -o yaml >"$log_dir/endpointslices.yaml" 2>&1
  "${kube[@]}" -n kube-system get configmap kube-proxy -o yaml >"$log_dir/kube-proxy-config.yaml" 2>&1 || true
  "${kube[@]}" -n kube-system logs -l k8s-app=kube-proxy --all-containers --tail=-1 >"$log_dir/kube-proxy.log" 2>&1 || true
  return "$rc"
}
trap 'rc=$?; capture || true; exit "$rc"' EXIT

probe() {
  local pod=$1 url=$2
  "${kube[@]}" exec -n "${3:-kernel-exp}" "$pod" -- \
    curl -fsS --connect-timeout 1 --max-time 2 --no-keepalive "$url"
}
wait_policy_state() {
  local selected=$1 unselected=$2 url=$3 expected=$4
  for _ in $(seq 1 45); do
    if probe "$selected" "$url" >/dev/null 2>&1; then
      if [[ $expected == denied ]] && ! probe "$unselected" "$url" >/dev/null 2>&1; then return 0; fi
      if [[ $expected == restored ]] && probe "$unselected" "$url" >/dev/null 2>&1; then return 0; fi
    fi
    sleep 1
  done
  return 1
}

"${kube[@]}" wait --for=condition=Ready node --all --timeout=5m
"${kube[@]}" apply -f "$workload"
"${kube[@]}" wait --for=condition=Ready pod --all -n kernel-exp --timeout=5m
"${kube[@]}" get pod -n kernel-exp -o wide >"$log_dir/core-pods.txt"

addresses=$("${kube[@]}" get endpointslice -n kernel-exp -l kubernetes.io/service-name=backend-clusterip \
  -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]}{"\n"}{end}' | sed '/^$/d' | sort -u)
[[ $(wc -l <<<"$addresses") == 3 ]]
not_ready=$("${kube[@]}" get endpointslice -n kernel-exp -l kubernetes.io/service-name=backend-clusterip \
  -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready}{"\n"}{end}' | grep -c false || true)
[[ $not_ready == 0 ]]
printf '%s\n' "$addresses" >"$log_dir/ready-endpoint-addresses.txt"

observed=$(for _ in $(seq 1 90); do
  probe client-selected http://backend-clusterip.kernel-exp.svc.cluster.local/
done | sort -u)
for id in 0 1 2; do grep -Fxq "kernel-exp-backend-$id" <<<"$observed"; done
printf '%s\n' "$observed" >"$log_dir/observed-service-identities.txt"

backend_ip=$("${kube[@]}" get pod -n kernel-exp backend-0 -o jsonpath='{.status.podIP}')
probe client-selected "http://$backend_ip:8080/" >/dev/null
probe client-unselected "http://$backend_ip:8080/" >/dev/null
"${kube[@]}" apply -f "$policy"
wait_policy_state client-selected client-unselected "http://$backend_ip:8080/" denied
"${kube[@]}" delete -f "$policy"
wait_policy_state client-selected client-unselected "http://$backend_ip:8080/" restored

cat >"$log_dir/core-result.json" <<EOF
{
  "ready_endpoint_count": 3,
  "unique_backend_identities": 3,
  "new_connection_attempts": 90,
  "baseline_policy": {
    "ip_family": "IPv4",
    "direction": "ingress",
    "peer": "podSelector",
    "port": 8080,
    "protocol": "TCP",
    "selected_client": "allowed",
    "unselected_client": "denied",
    "after_deletion": "restored"
  }
}
EOF
echo "PASS common core validation"
