#!/usr/bin/env bash
# shellcheck disable=SC2129 # records are emitted only after individual probes pass
set -Eeuo pipefail

export HOME=/root
export MINIKUBE_HOME=/root/.minikube
export KUBECONFIG=/root/.kube/config
mkdir -p /root/.kube

out=/var/lib/kexp/output
exp=/opt/kernel-experiment
core=$out/validation/core
extended=$out/validation/extended
profile=$out/validation/profile
mkdir -p "$core" "$extended" "$profile" "$out/captures"/{components,firewall,overlay} "$out/runtime" "$out/measurements"
exec > >(tee "$out/guest-run.log") 2>&1

finish() {
  rc=$?
  set +e
  capture_all
  printf '%s\n' "$rc" >"$out/guest-exit-status"
  sync
  systemctl reboot
  exit "$rc"
}
trap finish EXIT

capture_cmd() { local file=$1; shift; "$@" >"$file" 2>&1 || printf 'command failed (%s): %q\n' "$?" "$*" >>"$file"; }
node_ipset() {
  local node=$1 pid
  pid=$(docker inspect -f '{{.State.Pid}}' "$node")
  nsenter -t "$pid" -n ipset save
}
capture_all() {
  trap - EXIT
  local node
  capture_cmd "$out/captures/components/resources.yaml" kubectl get nodes,pods,services,endpointslices,networkpolicies -A -o yaml
  capture_cmd "$out/captures/components/images.txt" kubectl get pods -A -o 'jsonpath={range .items[*]}{.metadata.namespace}{"\t"}{.metadata.name}{"\t"}{range .status.containerStatuses[*]}{.imageID}{" "}{end}{"\n"}{end}'
  capture_cmd "$out/captures/components/calico-node.log" kubectl -n kube-system logs -l k8s-app=calico-node --all-containers --prefix --tail=-1
  capture_cmd "$out/captures/components/calico-kube-controllers.log" kubectl -n kube-system logs -l k8s-app=calico-kube-controllers --all-containers --prefix --tail=-1
  capture_cmd "$out/captures/components/kube-proxy.log" kubectl -n kube-system logs -l k8s-app=kube-proxy --tail=-1 --prefix
  capture_cmd "$out/captures/components/minikube.log" minikube logs --file=-
  capture_cmd "$out/captures/components/minikube-profile-files.txt" find /root/.minikube -maxdepth 6 -type f -printf '%p\n'
  capture_cmd "$out/captures/components/docker-images.txt" docker image ls --no-trunc --digests
  capture_cmd "$out/captures/components/docker-info.json" docker info --format '{{json .}}'
  for node in minikube minikube-m02; do
    mkdir -p "$out/captures/firewall/$node" "$out/captures/overlay/$node"
    capture_cmd "$out/captures/firewall/$node/iptables-save.txt" docker exec "$node" iptables-save
    capture_cmd "$out/captures/firewall/$node/nft-ruleset.txt" docker exec "$node" nft list ruleset
    capture_cmd "$out/captures/firewall/$node/ipset-save.txt" node_ipset "$node"
    capture_cmd "$out/captures/overlay/$node/interfaces.txt" docker exec "$node" ip -details address
    capture_cmd "$out/captures/overlay/$node/routes.txt" docker exec "$node" ip -details route show table all
    capture_cmd "$out/captures/overlay/$node/tunl0.txt" docker exec "$node" ip -s -d link show tunl0
    capture_cmd "$out/captures/components/$node-inspect.json" docker inspect "$node"
    capture_cmd "$out/captures/components/$node-runtime.txt" docker exec "$node" sh -c 'docker --version; crictl version; uname -a'
    docker cp "$node:/etc/kubernetes/addons/calico.yaml" "$out/captures/components/calico-bundled-manifest-$node.yaml" 2>"$out/captures/components/calico-bundled-manifest-$node.error" || true
  done
  capture_cmd "$out/captures/components/calico-ippools.yaml" kubectl get ippools.crd.projectcalico.org -o yaml
}

cut -d' ' -f1 /proc/uptime >"$out/measurements/guest-userspace-ready.monotonic-seconds"
awk '/^MemAvailable:/ {print $2}' /proc/meminfo >"$out/measurements/pre-minikube-memavailable-kib"
cat /proc/stat >"$out/measurements/pre-minikube-proc-stat.txt"
cp /input/profile.resolved.config /tmp/profile.resolved.config
"$exp/scripts/verify-runtime-kernel.sh" /tmp/profile.resolved.config "$out/runtime"
systemctl is-active --quiet docker
minikube version --output=json | tee "$profile/minikube-version.json"
[[ $(minikube version --short) == v1.38.1 ]]

# Calico is Minikube's bundled addon; no external manifest is substituted.
minikube start --driver=docker --force --nodes=2 --cni=calico --container-runtime=docker \
  --wait=all --wait-timeout=12m --extra-config=kube-proxy.mode=iptables
kubectl wait --for=condition=Ready node --all --timeout=5m
kubectl wait --for=condition=Ready pod -A --all --timeout=8m
cut -d' ' -f1 /proc/uptime >"$out/measurements/cluster-ready.monotonic-seconds"
awk '/^MemAvailable:/ {print $2}' /proc/meminfo >"$out/measurements/idle-ready-memavailable-kib"
cat /proc/stat >"$out/measurements/idle-ready-proc-stat.txt"
printf 'Two /proc/stat snapshots bound to userspace-ready and cluster-ready; no workload-normalized steady-state CPU claim.\n' >"$out/measurements/cpu-method.txt"
kubectl version -o json >"$profile/kubernetes-version.json"
kubectl get nodes -o wide >"$profile/nodes-ready.txt"
kubectl -n kube-system get configmap kube-proxy -o yaml >"$profile/kube-proxy-config.yaml"
kubectl -n kube-system logs -l k8s-app=kube-proxy --tail=-1 >"$profile/kube-proxy-mode.log"
grep -Ehi 'proxy mode.*iptables|Using iptables Proxier' "$profile/kube-proxy-mode.log" >"$profile/kube-proxy-mode-evidence.txt"

set +e
"$exp/scripts/validate-core.sh" --log-dir "$core" -- kubectl
core_rc=$?
# Sample both node dataplanes while the unchanged validator creates and
# removes each policy.  A final snapshot alone can miss conditional ipsets.
(
  for _ in $(seq 1 180); do
    for node in minikube minikube-m02; do
      printf '\n===== %s %s =====\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$node"
      node_ipset "$node" 2>&1
      docker exec "$node" iptables-save 2>&1
    done
    sleep 1
  done
) >"$profile/extended-dataplane-watch.txt" & watcher_pid=$!
"$exp/scripts/validate-extended-policies.sh" --log-dir "$extended" -- kubectl
extended_rc=$?
kill "$watcher_pid" 2>/dev/null
wait "$watcher_pid" 2>/dev/null
set -e
printf '{"core":%d,"extended":%d}\n' "$core_rc" "$extended_rc" >"$profile/shared-validator-status.json"

# Record generated statistic and Felix named-port set/rule paths after policy tests.
for node in minikube minikube-m02; do
  docker exec "$node" iptables-save | grep -- '-m statistic' >"$profile/$node-statistic-rules.txt" || true
  node_ipset "$node" | grep -E 'hash:ip,port|cali.*(port|named)' >"$profile/$node-named-port-sets.txt" || true
done

# Separate pinned cross-node direct-pod and Service datapath proof.
kubectl run -n kernel-exp overlay-server --image="$(kubectl get pod -n kernel-exp backend-0 -o jsonpath='{.spec.containers[0].image}')" \
  --overrides='{"spec":{"nodeName":"minikube","containers":[{"name":"overlay-server","image":"hashicorp/http-echo@sha256:2c213d6c05a0f68adfe9c7fe1a78a314e5c4fee783e2ee8592d49f10d0c4513f","args":["-listen=:8080","-text=calico-cross-node"]}]}}'
kubectl run -n kernel-exp overlay-client --image="$(kubectl get pod -n kernel-exp client-selected -o jsonpath='{.spec.containers[0].image}')" \
  --labels=overlay-access=allowed --overrides='{"spec":{"nodeName":"minikube-m02","containers":[{"name":"overlay-client","image":"curlimages/curl@sha256:88a9abad9d958340e48564f9bdcdaa29916a2984be59314da709f8bbc0eef6f7","command":["sleep","3600"]}]}}'
kubectl run -n kernel-exp overlay-denied --image="$(kubectl get pod -n kernel-exp client-selected -o jsonpath='{.spec.containers[0].image}')" \
  --labels=overlay-access=denied --overrides='{"spec":{"nodeName":"minikube-m02","containers":[{"name":"overlay-denied","image":"curlimages/curl@sha256:88a9abad9d958340e48564f9bdcdaa29916a2984be59314da709f8bbc0eef6f7","command":["sleep","3600"]}]}}'
kubectl label pod -n kernel-exp overlay-server overlay-server=true
kubectl wait -n kernel-exp --for=condition=Ready pod/overlay-server pod/overlay-client pod/overlay-denied --timeout=5m
kubectl get pod -n kernel-exp overlay-server overlay-client overlay-denied -o wide >"$profile/cross-node-placement.txt"
grep -E '^overlay-server .* minikube ' "$profile/cross-node-placement.txt"
grep -E '^overlay-(client|denied) .* minikube-m02 ' "$profile/cross-node-placement.txt"
server_ip=$(kubectl get pod -n kernel-exp overlay-server -o jsonpath='{.status.podIP}')
kubectl expose pod -n kernel-exp overlay-server --name=overlay-service --port=80 --target-port=8080
for node in minikube minikube-m02; do
  docker exec "$node" sh -c 'ip -s -d link show tunl0; ip route show dev tunl0' >>"$out/captures/overlay/tunl0-before.txt"
  docker exec "$node" sh -c 'printf "%s %s\n" "$(cat /sys/class/net/tunl0/statistics/rx_packets)" "$(cat /sys/class/net/tunl0/statistics/tx_packets)"' | sed "s/^/$node /" >>"$out/captures/overlay/tunl0-counters-before.txt"
done
start_ns=$(date +%s%N)
timeout 120 tcpdump -ni any -w /tmp/calico-ipip.pcap 'ip proto 4' & tcpdump_pid=$!
sleep 2
kubectl exec -n kernel-exp overlay-client -- curl -fsS "http://$server_ip:8080/" | tee "$profile/cross-node-direct.txt"
kubectl exec -n kernel-exp overlay-client -- curl -fsS http://overlay-service/ | tee "$profile/cross-node-service.txt"
kubectl exec -n kernel-exp overlay-denied -- curl -fsS "http://$server_ip:8080/" >"$profile/cross-node-denied-before-policy.txt"
cat <<'EOF' | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {namespace: kernel-exp, name: overlay-cross-node-policy}
spec:
  podSelector: {matchLabels: {overlay-server: "true"}}
  policyTypes: [Ingress]
  ingress:
  - from: [{podSelector: {matchLabels: {overlay-access: allowed}}}]
    ports: [{protocol: TCP, port: 8080}]
EOF
policy_ready=false
for _ in $(seq 1 45); do
  if kubectl exec -n kernel-exp overlay-client -- curl -fsS --connect-timeout 1 --max-time 2 "http://$server_ip:8080/" >/dev/null 2>&1 &&
     ! kubectl exec -n kernel-exp overlay-denied -- curl -fsS --connect-timeout 1 --max-time 2 "http://$server_ip:8080/" >/dev/null 2>&1; then
    policy_ready=true
    break
  fi
  sleep 1
done
[[ $policy_ready == true ]]
printf 'selected=allowed\nunselected=denied\n' >"$profile/cross-node-policy-active.txt"
kubectl delete networkpolicy -n kernel-exp overlay-cross-node-policy
policy_restored=false
for _ in $(seq 1 45); do
  if kubectl exec -n kernel-exp overlay-denied -- curl -fsS --connect-timeout 1 --max-time 2 "http://$server_ip:8080/" >/dev/null 2>&1; then policy_restored=true; break; fi
  sleep 1
done
[[ $policy_restored == true ]]
printf 'unselected=restored\n' >"$profile/cross-node-policy-deleted.txt"
wait "$tcpdump_pid" || true
end_ns=$(date +%s%N)
jq -n --argjson start_ns "$start_ns" --argjson end_ns "$end_ns" '{clock:"guest CLOCK_REALTIME via date +%s%N",capture_filter:"ip proto 4",generated_traffic_start_ns:$start_ns,generated_traffic_end_ns:$end_ns}' >"$profile/cross-node-traffic-interval.json"
cp /tmp/calico-ipip.pcap "$out/captures/overlay/calico-ipip.pcap"
tcpdump -nn -r /tmp/calico-ipip.pcap >"$out/captures/overlay/calico-ipip-packets.txt" 2>&1
for node in minikube minikube-m02; do
  docker exec "$node" sh -c 'ip -s -d link show tunl0; ip route show dev tunl0' >>"$out/captures/overlay/tunl0-after.txt"
  docker exec "$node" sh -c 'printf "%s %s\n" "$(cat /sys/class/net/tunl0/statistics/rx_packets)" "$(cat /sys/class/net/tunl0/statistics/tx_packets)"' | sed "s/^/$node /" >>"$out/captures/overlay/tunl0-counters-after.txt"
done
grep -q 'calico-cross-node' "$profile/cross-node-direct.txt"
grep -q 'calico-cross-node' "$profile/cross-node-service.txt"
grep -Eq 'IP .* > .*: IP ' "$out/captures/overlay/calico-ipip-packets.txt"
before_packets=$(awk '{sum += $2 + $3} END {print sum+0}' "$out/captures/overlay/tunl0-counters-before.txt")
after_packets=$(awk '{sum += $2 + $3} END {print sum+0}' "$out/captures/overlay/tunl0-counters-after.txt")
(( after_packets > before_packets ))
grep -Eq '^10\.244\.[0-9.]+/[0-9]+ via 192\.168\.49\.[0-9]+ proto bird onlink' "$out/captures/overlay/tunl0-after.txt"
jq -n '{node_placement:true,direct_pod_ip:true,cross_node_service:true,policy_allow:true,policy_deny:true,policy_delete_restore:true,protocol_4_packets:true,tunl0_routes_and_counters:true}' >"$profile/cross-node-evidence.json"

# Guest-root reachability. Minikube tunnel supplies the LoadBalancer adapter.
node_port=$(kubectl get service -n kernel-exp backend-nodeport -o jsonpath='{.spec.ports[0].nodePort}')
: >"$profile/reachability.ndjson"
for node in minikube minikube-m02; do
  ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$node")
  response=$(curl -fsS --retry 10 --retry-delay 1 "http://$ip:$node_port/")
  jq -cn --arg d "$ip:$node_port" --arg e "$response" '{source_namespace:"guest_root",destination_address:$d,adapter:"NodePort",result:"pass",evidence:$e}' >>"$profile/reachability.ndjson"
done
node_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' minikube)
response=$(kubectl exec -n kernel-exp overlay-client -- curl -fsS "http://$node_ip:$node_port/")
jq -cn --arg d "$node_ip:$node_port" --arg e "$response" '{source_namespace:"kubernetes_pod",destination_address:$d,adapter:"NodePort",result:"pass",evidence:$e}' >>"$profile/reachability.ndjson"
response=$(docker exec minikube curl -fsS "http://$node_ip:$node_port/")
jq -cn --arg d "$node_ip:$node_port" --arg e "$response" '{source_namespace:"nested_node_container",destination_address:$d,adapter:"NodePort",result:"pass",evidence:$e}' >>"$profile/reachability.ndjson"
minikube tunnel --cleanup=false >"$profile/minikube-tunnel.log" 2>&1 & tunnel_pid=$!
for _ in $(seq 1 90); do
  lb=$(kubectl get service -n kernel-exp backend-loadbalancer -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
  [[ -n $lb ]] && response=$(curl -fsS --connect-timeout 2 "http://$lb:8080/") && break
  sleep 1
done
[[ -n ${lb:-} && -n ${response:-} ]]
jq -cn --arg d "$lb:8080" --arg e "$response" '{source_namespace:"guest_root",destination_address:$d,adapter:"minikube tunnel",result:"pass",evidence:$e}' >>"$profile/reachability.ndjson"
response=$(kubectl exec -n kernel-exp overlay-client -- curl -fsS "http://$lb:8080/")
jq -cn --arg d "$lb:8080" --arg e "$response" '{source_namespace:"kubernetes_pod",destination_address:$d,adapter:"minikube tunnel",result:"pass",evidence:$e}' >>"$profile/reachability.ndjson"
response=$(docker exec minikube curl -fsS "http://$lb:8080/")
jq -cn --arg d "$lb:8080" --arg e "$response" '{source_namespace:"nested_node_container",destination_address:$d,adapter:"minikube tunnel",result:"pass",evidence:$e}' >>"$profile/reachability.ndjson"
jq -cn '{source_namespace:"outer_firecracker_host",destination_address:null,adapter:"Firecracker TAP inside privileged helper namespace",result:"not-feasible",evidence:"No route into helper-owned TAP namespace; not mislabeled as host reachability."}' >>"$profile/reachability.ndjson"
jq -cn '{source_namespace:"rootless_runtime",destination_address:null,adapter:"not applicable",result:"not-applicable",evidence:"This profile intentionally uses rootful Docker driver/runtime."}' >>"$profile/reachability.ndjson"
kill "$tunnel_pid" 2>/dev/null || true

[[ $core_rc == 0 && $extended_rc == 0 ]]
