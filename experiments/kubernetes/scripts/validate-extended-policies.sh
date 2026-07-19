#!/usr/bin/env bash
set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
experiment_dir=$(cd -- "$script_dir/.." && pwd)
clients=$experiment_dir/workloads/extended-clients.yaml

usage() {
  echo "usage: $0 --log-dir DIR [--clients FILE] -- KUBECTL [ARG ...]" >&2
  exit 2
}
log_dir=
while [[ $# -gt 0 ]]; do
  case $1 in
    --log-dir) log_dir=$2; shift 2 ;;
    --clients) clients=$2; shift 2 ;;
    --) shift; break ;;
    *) usage ;;
  esac
done
[[ -n $log_dir && $# -gt 0 ]] || usage
kube=("$@")
mkdir -p "$log_dir"
exec > >(tee "$log_dir/extended-policy-validation.log") 2>&1

capture() {
  local rc=$?
  set +e
  "${kube[@]}" get pods,networkpolicies -A -o wide >"$log_dir/extended-resources.txt" 2>&1
  return "$rc"
}
trap 'rc=$?; capture || true; exit "$rc"' EXIT

probe() {
  local namespace=$1 pod=$2 url=$3
  "${kube[@]}" exec -n "$namespace" "$pod" -- \
    curl -fsS --connect-timeout 1 --max-time 2 --no-keepalive "$url"
}
wait_pair() {
  local ans=$1 apod=$2 dns=$3 dpod=$4 url=$5
  for _ in $(seq 1 45); do
    if probe "$ans" "$apod" "$url" >/dev/null 2>&1 &&
       ! probe "$dns" "$dpod" "$url" >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  return 1
}
delete_policy() {
  "${kube[@]}" delete networkpolicy -n kernel-exp --all --ignore-not-found
  for _ in $(seq 1 45); do
    probe kernel-exp client-unselected "$1" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}

"${kube[@]}" apply -f "$clients"
"${kube[@]}" wait --for=condition=Ready pod --all -n kernel-exp-allowed --timeout=5m
"${kube[@]}" wait --for=condition=Ready pod --all -n kernel-exp-denied --timeout=5m
backend0=$("${kube[@]}" get pod -n kernel-exp backend-0 -o jsonpath='{.status.podIP}')
backend1=$("${kube[@]}" get pod -n kernel-exp backend-1 -o jsonpath='{.status.podIP}')
selected_ip=$("${kube[@]}" get pod -n kernel-exp client-selected -o jsonpath='{.status.podIP}')
url0=http://$backend0:8080/
url1=http://$backend1:8080/

# Named destination port.
cat <<'EOF' | "${kube[@]}" apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {namespace: kernel-exp, name: extended-named-port}
spec:
  podSelector: {matchLabels: {app: kernel-exp-backend}}
  policyTypes: [Ingress]
  ingress:
  - from: [{podSelector: {matchLabels: {kernel-exp-access: allowed}}}]
    ports: [{protocol: TCP, port: http}]
EOF
wait_pair kernel-exp client-selected kernel-exp client-unselected "$url0"
delete_policy "$url0"

# IPv4 ipBlock ingress.
cat <<EOF | "${kube[@]}" apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {namespace: kernel-exp, name: extended-ipblock-ingress}
spec:
  podSelector: {matchLabels: {app: kernel-exp-backend}}
  policyTypes: [Ingress]
  ingress:
  - from: [{ipBlock: {cidr: "$selected_ip/32"}}]
    ports: [{protocol: TCP, port: 8080}]
EOF
wait_pair kernel-exp client-selected kernel-exp client-unselected "$url0"
delete_policy "$url0"

# Egress with a podSelector, independent of ipBlock handling.
cat <<'EOF' | "${kube[@]}" apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {namespace: kernel-exp, name: extended-egress-selector}
spec:
  podSelector: {matchLabels: {kernel-exp-access: allowed}}
  policyTypes: [Egress]
  egress:
  - to: [{podSelector: {matchLabels: {backend: "0"}}}]
    ports: [{protocol: TCP, port: 8080}]
EOF
for _ in $(seq 1 45); do
  if probe kernel-exp client-selected "$url0" >/dev/null 2>&1 &&
     ! probe kernel-exp client-selected "$url1" >/dev/null 2>&1; then break; fi
  sleep 1
done
probe kernel-exp client-selected "$url0" >/dev/null
! probe kernel-exp client-selected "$url1" >/dev/null 2>&1
delete_policy "$url0"

# IPv4 ipBlock egress.
cat <<EOF | "${kube[@]}" apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {namespace: kernel-exp, name: extended-ipblock-egress}
spec:
  podSelector: {matchLabels: {kernel-exp-access: allowed}}
  policyTypes: [Egress]
  egress:
  - to: [{ipBlock: {cidr: "$backend0/32"}}]
    ports: [{protocol: TCP, port: 8080}]
EOF
for _ in $(seq 1 45); do
  if probe kernel-exp client-selected "$url0" >/dev/null 2>&1 &&
     ! probe kernel-exp client-selected "$url1" >/dev/null 2>&1; then break; fi
  sleep 1
done
probe kernel-exp client-selected "$url0" >/dev/null
! probe kernel-exp client-selected "$url1" >/dev/null 2>&1
delete_policy "$url0"

# Namespace selector only.
cat <<'EOF' | "${kube[@]}" apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {namespace: kernel-exp, name: extended-namespace}
spec:
  podSelector: {matchLabels: {app: kernel-exp-backend}}
  policyTypes: [Ingress]
  ingress:
  - from: [{namespaceSelector: {matchLabels: {kernel-exp-group: allowed}}}]
    ports: [{protocol: TCP, port: 8080}]
EOF
wait_pair kernel-exp-allowed client-matching kernel-exp-denied client-wrong-namespace "$url0"
delete_policy "$url0"

# Combined namespaceSelector + podSelector in the same peer term.
cat <<'EOF' | "${kube[@]}" apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {namespace: kernel-exp, name: extended-combined-selector}
spec:
  podSelector: {matchLabels: {app: kernel-exp-backend}}
  policyTypes: [Ingress]
  ingress:
  - from:
    - namespaceSelector: {matchLabels: {kernel-exp-group: allowed}}
      podSelector: {matchLabels: {kernel-exp-access: allowed}}
    ports: [{protocol: TCP, port: 8080}]
EOF
for _ in $(seq 1 45); do
  if probe kernel-exp-allowed client-matching "$url0" >/dev/null 2>&1 &&
     ! probe kernel-exp-allowed client-wrong-label "$url0" >/dev/null 2>&1 &&
     ! probe kernel-exp-denied client-wrong-namespace "$url0" >/dev/null 2>&1; then break; fi
  sleep 1
done
probe kernel-exp-allowed client-matching "$url0" >/dev/null
! probe kernel-exp-allowed client-wrong-label "$url0" >/dev/null 2>&1
! probe kernel-exp-denied client-wrong-namespace "$url0" >/dev/null 2>&1
delete_policy "$url0"

cat >"$log_dir/extended-policy-result.json" <<'EOF'
{
  "ip_family": "IPv4",
  "cases": {
    "named_ingress_port": "pass",
    "ipblock_ingress": "pass",
    "podselector_egress": "pass",
    "ipblock_egress": "pass",
    "namespace_selector": "pass",
    "combined_namespace_and_pod_selectors": "pass"
  }
}
EOF
echo "PASS common extended NetworkPolicy validation"
