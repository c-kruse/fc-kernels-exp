#!/usr/bin/env bash
set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
experiment_dir=$(cd -- "$script_dir/.." && pwd)
cluster=${KIND_CLUSTER_NAME:-kexp-kind-profile}
control_plane=$cluster-control-plane
worker=$cluster-worker
log_dir=

usage() {
  echo "usage: $0 --log-dir DIR -- KUBECTL [ARG ...]" >&2
  exit 2
}
while [[ $# -gt 0 ]]; do
  case $1 in
    --log-dir) log_dir=$2; shift 2 ;;
    --) shift; break ;;
    *) usage ;;
  esac
done
[[ -n $log_dir && $# -gt 0 ]] || usage
kube=("$@")
mkdir -p "$log_dir" "$log_dir/../core" "$log_dir/../extended" \
  "$log_dir/../../captures/components" "$log_dir/../../captures/firewall" \
  "$log_dir/../../captures/overlay"
captures=$(realpath "$log_dir/../../captures")
exec > >(tee "$log_dir/profile-validation.log") 2>&1

provider_pid=
cleanup() {
  [[ -z ${provider_pid:-} ]] || kill "$provider_pid" 2>/dev/null || true
}
trap cleanup EXIT

probe() {
  local namespace=$1 pod=$2 url=$3
  "${kube[@]}" exec -n "$namespace" "$pod" -- \
    curl -fsS --connect-timeout 1 --max-time 3 --no-keepalive "$url"
}
wait_denied() {
  local namespace=$1 allowed=$2 denied=$3 url=$4
  for _ in $(seq 1 45); do
    if probe "$namespace" "$allowed" "$url" >/dev/null 2>&1 &&
       ! probe "$namespace" "$denied" "$url" >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  return 1
}
reachability() {
  local source=$1 destination=$2 adapter=$3 result=$4 evidence=$5
  jq -cn --arg source_namespace "$source" --arg destination_address "$destination" \
    --arg adapter "$adapter" --arg result "$result" --arg evidence "$evidence" \
    '{$source_namespace,$destination_address,$adapter,$result,$evidence}' \
    >>"$log_dir/reachability.jsonl"
}

kind version | tee "$log_dir/kind-version.txt"
podman version | tee "$log_dir/podman-version.txt"
podman info --format json >"$log_dir/podman-info.json"
[[ $(jq -r '.host.security.rootless' "$log_dir/podman-info.json") == true ]]
[[ $(jq -r '.host.cgroupVersion' "$log_dir/podman-info.json") == v2 ]]
cloud-provider-kind --gateway-channel disabled --enable-lb-port-mapping \
  >"$captures/components/cloud-provider-kind.log" 2>&1 &
provider_pid=$!

"${kube[@]}" wait --for=condition=Ready node --all --timeout=10m
"${kube[@]}" wait --for=condition=Ready pod --all -A --timeout=10m
"${kube[@]}" get nodes,pods -A -o wide >"$log_dir/readiness.txt"
"${kube[@]}" -n kube-system get daemonset kindnet kube-proxy -o wide \
  >"$log_dir/system-readiness.txt"

"$experiment_dir/scripts/validate-core.sh" --log-dir "$log_dir/../core" -- "${kube[@]}"
"$experiment_dir/scripts/validate-extended-policies.sh" --log-dir "$log_dir/../extended" -- "${kube[@]}"

for node in "$control_plane" "$worker"; do
  podman exec "$node" iptables-save >"$captures/firewall/$node-iptables-save.txt"
  podman exec "$node" nft list ruleset >"$captures/firewall/$node-nft-ruleset.txt"
  podman exec "$node" sh -c 'cat /proc/net/netfilter/nfnetlink_queue 2>/dev/null || true' \
    >"$captures/firewall/$node-nfnetlink-queue.txt"
  podman exec "$node" ip -details link >"$captures/overlay/$node-links.txt"
  podman exec "$node" ip route show table all >"$captures/overlay/$node-routes.txt"
done
grep -q -- '-m statistic' "$captures/firewall/$control_plane-iptables-save.txt"
grep -q 'table inet kindnet-network-policies' "$captures/firewall/$control_plane-nft-ruleset.txt"
grep -Eq 'queue .*bypass.*101' "$captures/firewall/$control_plane-nft-ruleset.txt"
"${kube[@]}" -n kube-system logs -l k8s-app=kindnet --all-containers --tail=-1 \
  >"$captures/components/kindnet.log"
"${kube[@]}" -n kube-system logs -l k8s-app=kube-proxy --all-containers --tail=-1 \
  >"$captures/components/kube-proxy.log"

node_port=30080
if curl -fsS --connect-timeout 2 --max-time 5 "http://127.0.0.1:$node_port/" >"$log_dir/nodeport-rootless.txt"; then
  reachability rootless_runtime "127.0.0.1:$node_port" rootlessport pass "$log_dir/nodeport-rootless.txt"
else
  reachability rootless_runtime "127.0.0.1:$node_port" rootlessport fail "$log_dir/nodeport-rootless.txt"
  exit 1
fi
node_ip=$("${kube[@]}" get node "$control_plane" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
if probe kernel-exp client-selected "http://$node_ip:$node_port/" >"$log_dir/nodeport-pod.txt"; then
  reachability kubernetes_pod "$node_ip:$node_port" kube-proxy-iptables pass "$log_dir/nodeport-pod.txt"
else
  reachability kubernetes_pod "$node_ip:$node_port" kube-proxy-iptables fail "$log_dir/nodeport-pod.txt"
  exit 1
fi
if podman exec "$worker" curl -fsS --connect-timeout 2 --max-time 5 \
  "http://$node_ip:$node_port/" >"$log_dir/nodeport-node.txt"; then
  reachability nested_node_container "$node_ip:$node_port" kube-proxy-iptables pass "$log_dir/nodeport-node.txt"
else
  reachability nested_node_container "$node_ip:$node_port" kube-proxy-iptables fail "$log_dir/nodeport-node.txt"
  exit 1
fi

lb_ip=
for _ in $(seq 1 90); do
  lb_ip=$("${kube[@]}" -n kernel-exp get svc backend-loadbalancer \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
  [[ -n $lb_ip ]] && break
  sleep 2
done
[[ -n $lb_ip ]]
lb_container=$(podman ps --filter 'name=kindccm-' --format '{{.Names}}' | head -1)
lb_port=$(podman port "$lb_container" 8080/tcp | head -1 | sed 's/.*://')
curl -fsS --connect-timeout 2 --max-time 5 "http://127.0.0.1:$lb_port/" >"$log_dir/loadbalancer-rootless.txt"
reachability rootless_runtime "$lb_ip:8080" cloud-provider-kind-rootless-port pass \
  "$log_dir/loadbalancer-rootless.txt"

"${kube[@]}" apply -f "$script_dir/cross-node.yaml"
"${kube[@]}" wait --for=condition=Ready pod --all -n kernel-exp-cross-node --timeout=5m
server_ip=$("${kube[@]}" -n kernel-exp-cross-node get pod server-worker -o jsonpath='{.status.podIP}')
wait_denied kernel-exp-cross-node client-control-plane denied-control-plane "http://$server_ip:8080/"
probe kernel-exp-cross-node client-control-plane "http://$server_ip:8080/" \
  >"$log_dir/cross-node-direct.txt"
probe kernel-exp-cross-node client-control-plane \
  http://cross-node-service.kernel-exp-cross-node.svc.cluster.local/ \
  >"$log_dir/cross-node-service.txt"
if probe kernel-exp-cross-node denied-control-plane "http://$server_ip:8080/" >/dev/null 2>&1; then
  echo "cross-node denied client unexpectedly reached the server" >&2
  exit 1
fi
rx_before=$(podman exec "$worker" cat /sys/class/net/eth0/statistics/rx_packets)
tx_before=$(podman exec "$worker" cat /sys/class/net/eth0/statistics/tx_packets)
for _ in $(seq 1 20); do
  probe kernel-exp-cross-node client-control-plane "http://$server_ip:8080/" >/dev/null
done
rx_after=$(podman exec "$worker" cat /sys/class/net/eth0/statistics/rx_packets)
tx_after=$(podman exec "$worker" cat /sys/class/net/eth0/statistics/tx_packets)
((rx_after > rx_before && tx_after > tx_before))
jq -cn --argjson request_count 20 --argjson rx_before "$rx_before" \
  --argjson rx_after "$rx_after" --argjson tx_before "$tx_before" \
  --argjson tx_after "$tx_after" \
  '{$request_count,$rx_before,$rx_after,$tx_before,$tx_after}' \
  >"$captures/overlay/cross-node-eth0-counters.json"
if grep -Eqi 'vxlan|geneve|ipip' "$captures/overlay/$control_plane-links.txt" \
  "$captures/overlay/$worker-links.txt"; then
  echo "unexpected tunnel device in default kindnet datapath" >&2
  exit 1
fi
cat >"$log_dir/cross-node-result.json" <<EOF
{"nodes":2,"server_node":"$worker","client_node":"$control_plane","direct_pod_ip":"pass","service":"pass","policy":"pass","classification":"cross-node direct routed veth/bridge datapath; not an overlay"}
EOF

# Crash the embedded policy controller without allowing kubelet to restart it.
# Existing nft queue rules retain `bypass`, so the no-listener scope is tested
# independently from healthy-controller enforcement above and below.
denied_pod=$(podman exec "$control_plane" crictl pods --name denied-control-plane -q | head -1)
[[ -n $denied_pod ]]
denied_container=$(podman exec "$control_plane" crictl ps --pod "$denied_pod" -q | head -1)
[[ -n $denied_container ]]
for node in "$control_plane" "$worker"; do
  podman exec "$node" systemctl stop kubelet
  podman exec "$node" pkill -9 kindnetd || true
done
sleep 2
for node in "$control_plane" "$worker"; do
  podman exec "$node" sh -c 'cat /proc/net/netfilter/nfnetlink_queue 2>/dev/null || true' \
    >"$captures/firewall/$node-nfnetlink-queue-controller-down.txt"
  podman exec "$node" nft list table inet kindnet-network-policies \
    >"$captures/firewall/$node-nft-controller-down.txt"
done
grep -Eq 'queue .*bypass.*101' "$captures/firewall/$worker-nft-controller-down.txt"
for _ in $(seq 1 20); do
  if podman exec "$control_plane" crictl exec "$denied_container" \
    curl -fsS --connect-timeout 1 --max-time 3 --no-keepalive "http://$server_ip:8080/" \
    >"$log_dir/controller-down-bypass.txt" 2>&1; then break; fi
  sleep 1
done
podman exec "$control_plane" crictl exec "$denied_container" \
  curl -fsS --connect-timeout 1 --max-time 3 --no-keepalive "http://$server_ip:8080/" >/dev/null
for node in "$control_plane" "$worker"; do podman exec "$node" systemctl start kubelet; done
"${kube[@]}" wait --for=condition=Ready node --all --timeout=5m
"${kube[@]}" -n kube-system rollout status daemonset/kindnet --timeout=5m
wait_denied kernel-exp-cross-node client-control-plane denied-control-plane "http://$server_ip:8080/"
"${kube[@]}" -n kernel-exp-cross-node delete networkpolicy cross-node-ingress
for _ in $(seq 1 45); do
  if probe kernel-exp-cross-node denied-control-plane "http://$server_ip:8080/" >/dev/null 2>&1; then break; fi
  sleep 1
done
probe kernel-exp-cross-node denied-control-plane "http://$server_ip:8080/" >/dev/null
cat >"$log_dir/controller-failure.json" <<'EOF'
{"healthy_controller_policy":"denied","controller_processes":"SIGKILL while kubelet stopped","queue_listener":"absent","nft_queue_flag":"bypass","controller_down_result":"previously denied new connection allowed","restored_controller_policy":"denied","after_policy_deletion":"restored","scope":"runtime no-listener path for packets reaching surviving queue expressions; not arbitrary live-controller logic failures"}
EOF

"${kube[@]}" version -o json >"$log_dir/kubernetes-version.json"
"${kube[@]}" get nodes -o json >"$log_dir/nodes.json"
"${kube[@]}" -n kube-system get daemonset kindnet -o json >"$log_dir/kindnet.json"
podman images --digests --no-trunc >"$log_dir/podman-images.txt"
podman ps --no-trunc >"$log_dir/podman-containers.txt"
echo "PASS Kind profile validation"
