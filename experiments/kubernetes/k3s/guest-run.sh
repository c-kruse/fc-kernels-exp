#!/usr/bin/env bash
# Executed over SSH as the unprivileged k3s user.  All evidence paths are in
# the shared experiment tree copied into the guest image.
set -Eeuo pipefail

[[ $# == 2 ]] || { echo "usage: $0 <vxlan|wireguard-native> <evidence-dir>" >&2; exit 2; }
backend=$1
out=$2
case $backend in vxlan|wireguard-native) ;; *) exit 2 ;; esac
mkdir -p "$out"/{runtime,measurements,validation/core,validation/extended,validation/profile,captures/{components,firewall,overlay}}
exec > >(tee "$out/captures/components/guest-run.log") 2>&1
sampler_pid=
sampler_stop=
finish() {
  rc=$?; trap - EXIT; set +e
  [[ -z $sampler_stop ]] || touch "$sampler_stop"
  if [[ -n $sampler_pid ]]; then
    kill "$sampler_pid" 2>/dev/null || true
    wait "$sampler_pid" 2>/dev/null || true
  fi
  journalctl --user -u kexp-k3s --no-pager >"$out/captures/components/k3s.log"
  /usr/local/bin/k3s kubectl get events -A --sort-by=.lastTimestamp >"$out/captures/components/events.txt" 2>&1
  /usr/local/bin/k3s kubectl describe pods -A >"$out/captures/components/pods-describe.txt" 2>&1
  grep -i flannel "$out/captures/components/k3s.log" >"$out/captures/components/flannel.log" || true
  grep -Ei 'kube-router|network.?policy' "$out/captures/components/k3s.log" >"$out/captures/components/kube-router.log" || true
  grep -i kube-proxy "$out/captures/components/k3s.log" >"$out/captures/components/kube-proxy.log" || true
  grep -Ei 'service.?lb|svclb' "$out/captures/components/k3s.log" >"$out/captures/components/servicelb.log" || true
  exit "$rc"
}
trap finish EXIT

uid=$(id -u)
export XDG_RUNTIME_DIR=/run/user/$uid
export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus
systemctl --user is-active default.target
test "$(stat -fc %T /sys/fs/cgroup)" = cgroup2fs
test "$(id -u)" -ne 0
grep -E '^(Uid|Gid|NSpid):' /proc/self/status >"$out/runtime/rootless-process-identity.txt"
printf 'network_namespace=guest_root\nprocess_identity=unprivileged_uid_%s\n' "$(id -u)" >"$out/runtime/guest-run-context.txt"
stat -fc %T /sys/fs/cgroup >"$out/runtime/cgroup-filesystem.txt"

/opt/kernel-exp/scripts/verify-runtime-kernel.sh \
  /opt/kernel-exp/config/profile.resolved.config "$out/runtime"
printf 'phase,value,unit\n' >"$out/measurements/memavailable.csv"
awk '/MemAvailable:/ {print "pre_k3s," $2 "," $3}' /proc/meminfo >>"$out/measurements/memavailable.csv"
printf 'event,guest_uptime_seconds\nuserspace_ready,%s\n' "$(cut -d' ' -f1 /proc/uptime)" >"$out/measurements/guest-timestamps.csv"

args=(server --rootless --write-kubeconfig-mode=600)
[[ $backend == wireguard-native ]] && args+=(--flannel-backend=wireguard-native)
# Rootless K3s manages its own RootlessKit parent process.  A transient user
# unit gives it the delegated user@.service cgroup and deterministic logs.
systemd-run --user --unit=kexp-k3s --property=Delegate=yes \
  /usr/local/bin/k3s "${args[@]}"
required_controllers=(cpu cpuset io memory pids)
has_controllers() {
  local file=$1; shift
  local value
  value=$(<"$file")
  for controller in "$@"; do
    [[ " $value " == *" $controller "* ]] || return 1
  done
}
cgroup_snapshot() {
  local root=$1
  printf 'path=%s\ncontrollers=%s\nsubtree_control=%s\n' \
    "$root" "$(<"$root/cgroup.controllers")" "$(<"$root/cgroup.subtree_control")"
  printf '%s\n' 'root_processes:'
  while read -r pid; do
    [[ -n $pid ]] || continue
    printf 'pid=%s comm=%s\n' "$pid" "$(cat "/proc/$pid/comm" 2>/dev/null || echo gone)"
  done <"$root/cgroup.procs"
  if [[ -d $root/k3s_evac ]]; then
    printf 'k3s_evac_controllers=%s\nk3s_evac_processes:\n' "$(<"$root/k3s_evac/cgroup.controllers")"
    while read -r pid; do
      [[ -n $pid ]] || continue
      printf 'pid=%s comm=%s\n' "$pid" "$(cat "/proc/$pid/comm" 2>/dev/null || echo gone)"
    done <"$root/k3s_evac/cgroup.procs"
  fi
}
control_group=
for _ in $(seq 1 50); do
  control_group=$(systemctl --user show kexp-k3s -p ControlGroup --value)
  [[ -n $control_group ]] && break
  systemctl --user is-failed --quiet kexp-k3s && { journalctl --user -u kexp-k3s --no-pager >"$out/captures/components/k3s-delegation-failure.log"; exit 1; }
  sleep .1
done
[[ -n $control_group ]]
cgroup_root=/sys/fs/cgroup$control_group
printf 'control_group=%s\ncgroup_root=%s\n' "$control_group" "$cgroup_root" >"$out/runtime/cgroup-delegation-path.txt"
[[ -d $cgroup_root ]]
has_controllers "$cgroup_root/cgroup.controllers" "${required_controllers[@]}"
cgroup_snapshot "$cgroup_root" >"$out/runtime/cgroup-delegation-before.txt"
for _ in $(seq 1 50); do
  [[ -d $cgroup_root/k3s_evac ]] && break
  systemctl --user is-failed --quiet kexp-k3s && { journalctl --user -u kexp-k3s --no-pager >"$out/captures/components/k3s-delegation-failure.log"; exit 1; }
  sleep .1
done
[[ -d $cgroup_root/k3s_evac ]]
: >"$out/runtime/cgroup-delegation-repair.txt"
delegation_ready=false
for attempt in $(seq 1 100); do
  {
    printf 'attempt=%d\n' "$attempt"
    while read -r pid; do
      [[ -n $pid ]] || continue
      printf 'move pid=%s comm=%s\n' "$pid" "$(cat "/proc/$pid/comm" 2>/dev/null || echo gone)"
      if ! printf '%s\n' "$pid" >"$cgroup_root/k3s_evac/cgroup.procs"; then
        grep -Fxq "$pid" "$cgroup_root/cgroup.procs" && exit 1
      fi
    done <"$cgroup_root/cgroup.procs"
    for controller in "${required_controllers[@]}"; do
      if ! has_controllers "$cgroup_root/cgroup.subtree_control" "$controller"; then
        printf 'enable controller=%s\n' "$controller"
        if ! printf '+%s\n' "$controller" >"$cgroup_root/cgroup.subtree_control"; then
          [[ -s $cgroup_root/cgroup.procs ]] || exit 1
        fi
      fi
    done
  } >>"$out/runtime/cgroup-delegation-repair.txt" 2>&1
  systemctl --user is-failed --quiet kexp-k3s && { journalctl --user -u kexp-k3s --no-pager >"$out/captures/components/k3s-delegation-failure.log"; exit 1; }
  if [[ ! -s $cgroup_root/cgroup.procs ]] &&
     has_controllers "$cgroup_root/cgroup.subtree_control" "${required_controllers[@]}" &&
     has_controllers "$cgroup_root/k3s_evac/cgroup.controllers" "${required_controllers[@]}"; then
    delegation_ready=true
    break
  fi
  sleep .05
done
cgroup_snapshot "$cgroup_root" >"$out/runtime/cgroup-delegation-final.txt"
[[ $delegation_ready == true && ! -s $cgroup_root/cgroup.procs ]]
has_controllers "$cgroup_root/cgroup.subtree_control" "${required_controllers[@]}"
has_controllers "$cgroup_root/k3s_evac/cgroup.controllers" "${required_controllers[@]}"
for _ in $(seq 1 180); do
  /usr/local/bin/k3s kubectl get --raw=/readyz >/dev/null 2>&1 && break
  systemctl --user is-failed --quiet kexp-k3s && { journalctl --user -u kexp-k3s --no-pager >"$out/captures/components/k3s-readiness-failure.log"; exit 1; }
  sleep 2
done
/usr/local/bin/k3s kubectl get --raw=/readyz

# Find the actual non-guest RootlessKit network namespace before preloading.
declare -A seen=()
rootless_pid=
guest_netns=$(readlink /proc/self/ns/net)
for pid in $(pgrep -u "$(id -u)" -f '/usr/local/bin/k3s|k3s server' || true); do
  netns=$(readlink "/proc/$pid/ns/net" 2>/dev/null || true)
  [[ -n $netns && $netns != "$guest_netns" && -z ${seen[$netns]:-} ]] || continue
  mntns=$(readlink "/proc/$pid/ns/mnt" 2>/dev/null || true)
  [[ -n $mntns ]] || continue
  seen[$netns]=1
  printf '%s %s %s\n' "$pid" "$netns" "$mntns" >>"$out/runtime/rootless-network-namespaces.txt"
  [[ -n $rootless_pid ]] || rootless_pid=$pid
done
[[ -n $rootless_pid ]]
rootless_netns=$(readlink "/proc/$rootless_pid/ns/net")
rootless_mntns=$(readlink "/proc/$rootless_pid/ns/mnt")
printf 'pid=%s\nnetwork_namespace=%s\nmount_namespace=%s\n' \
  "$rootless_pid" "$rootless_netns" "$rootless_mntns" >"$out/runtime/containerd-preload-target.txt"
ctr=(nsenter -t "$rootless_pid" -U -m -n --preserve-credentials /usr/local/bin/k3s ctr)
nsenter -t "$rootless_pid" -U -m -n --preserve-credentials \
  /usr/bin/stat -Lc 'path=%n type=%F mode=%a uid=%u gid=%g' /run/k3s/containerd/containerd.sock \
  >"$out/runtime/containerd-socket.txt"
nsenter -t "$rootless_pid" -U -m -n --preserve-credentials \
  /usr/bin/test -S /run/k3s/containerd/containerd.sock

# Bind resolver/connectivity and image availability before readiness timing.
cat /etc/resolv.conf >"$out/runtime/guest-root-resolv.conf"
getent ahostsv4 registry-1.docker.io >"$out/runtime/guest-root-registry-dns.txt"
curl -fsS --max-time 10 https://registry-1.docker.io/v2/ >"$out/runtime/guest-root-registry-v2.txt" 2>&1 || [[ $? == 22 ]]
nsenter -t "$rootless_pid" -U -m -n --preserve-credentials /bin/sh -c \
  'stat -c "path=%N type=%F mode=%a uid=%u gid=%g" /etc/resolv.conf; cat /etc/resolv.conf' \
  >"$out/runtime/rootless-runtime-resolv-before.txt"
grep -Fxq 'nameserver 10.41.0.3' "$out/runtime/rootless-runtime-resolv-before.txt"
# RootlessKit replaces the copied-up resolver with slirp's built-in DNS.  The
# guest resolver was just proven reachable from this network namespace, so use
# it in the same mount namespace as containerd instead of crossing nested DNS
# proxies.  Keep both states and require exact equality after the correction.
nsenter -t "$rootless_pid" -U -m -n --preserve-credentials /bin/sh -c \
  'cat "$1" > /etc/resolv.conf' sh "$out/runtime/guest-root-resolv.conf"
nsenter -t "$rootless_pid" -U -m -n --preserve-credentials /usr/bin/cmp \
  /etc/resolv.conf "$out/runtime/guest-root-resolv.conf"
nsenter -t "$rootless_pid" -U -m -n --preserve-credentials /bin/sh -c \
  'stat -c "path=%N type=%F mode=%a uid=%u gid=%g" /etc/resolv.conf; cat /etc/resolv.conf' \
  >"$out/runtime/rootless-runtime-resolv-final.txt"
cmp /etc/resolv.conf "$out/runtime/guest-root-resolv.conf"
nsenter -t "$rootless_pid" -U -m -n --preserve-credentials /usr/bin/getent \
  ahostsv4 registry-1.docker.io >"$out/runtime/rootless-runtime-registry-dns.txt"
nsenter -t "$rootless_pid" -U -m -n --preserve-credentials /usr/bin/curl \
  -fsS --max-time 10 https://registry-1.docker.io/v2/ \
  >"$out/runtime/rootless-runtime-registry-v2.txt" 2>&1 || [[ $? == 22 ]]
# Go's resolver throttles resolv.conf reload checks to once every five seconds.
sleep 6

pause=docker.io/rancher/mirrored-pause:3.6
pause_linux_amd64=sha256:c2280d2f5f56cf9c9a01bb64b2db4651e35efd6d62a54dcfc12049fe6449c5e4
images=(
  "$pause"
  'docker.io/hashicorp/http-echo@sha256:2c213d6c05a0f68adfe9c7fe1a78a314e5c4fee783e2ee8592d49f10d0c4513f'
  'docker.io/curlimages/curl@sha256:88a9abad9d958340e48564f9bdcdaa29916a2984be59314da709f8bbc0eef6f7'
)
: >"$out/captures/components/image-preload.log"
for image in "${images[@]}"; do
  pulled=false
  for attempt in $(seq 1 10); do
    if "${ctr[@]}" images pull --platform linux/amd64 "$image" >>"$out/captures/components/image-preload.log" 2>&1; then pulled=true; break; fi
    printf 'retry image=%s attempt=%d\n' "$image" "$attempt" >>"$out/captures/components/image-preload.log"
    sleep 3
  done
  [[ $pulled == true ]]
done
"${ctr[@]}" images list >"$out/captures/components/container-images-pre-validation.txt"
pause_index=$(awk -v image="$pause" '$1 == image {print $3; found=1; exit} END {exit !found}' \
  "$out/captures/components/container-images-pre-validation.txt")
[[ $pause_index =~ ^sha256:[0-9a-f]{64}$ ]]
"${ctr[@]}" content get "$pause_index" >"$out/captures/components/pause-image-index.json"
[[ $(sha256sum "$out/captures/components/pause-image-index.json" | cut -d' ' -f1) == "${pause_index#sha256:}" ]]
python3 - "$out/captures/components/pause-image-index.json" "$pause_index" "$pause_linux_amd64" \
  "$out/validation/profile/pause-image-platform.json" <<'PY'
import json, sys
source, index_digest, expected_manifest, output = sys.argv[1:]
with open(source, encoding="utf-8") as stream:
    index = json.load(stream)
matches = [descriptor for descriptor in index.get("manifests", [])
           if descriptor.get("platform", {}).get("os") == "linux"
           and descriptor.get("platform", {}).get("architecture") == "amd64"]
if len(matches) != 1 or matches[0].get("digest") != expected_manifest:
    raise SystemExit("pause image index does not select the expected linux/amd64 manifest")
with open(output, "w", encoding="utf-8") as stream:
    json.dump({"index_digest": index_digest, "selected_descriptor": matches[0]},
              stream, indent=2, sort_keys=True)
    stream.write("\n")
PY

# API readiness alone does not establish a usable node datapath.
/usr/local/bin/k3s kubectl wait --for=condition=Ready node --all --timeout=5m
kubepods=$cgroup_root/kubepods
[[ -d $kubepods ]]
printf 'path=%s\ncontrollers=%s\nsubtree_control=%s\n' \
  "$kubepods" "$(<"$kubepods/cgroup.controllers")" "$(<"$kubepods/cgroup.subtree_control")" \
  >"$out/runtime/kubepods-cgroup-final.txt"
has_controllers "$kubepods/cgroup.controllers" cpu cpuset memory pids
has_controllers "$kubepods/cgroup.subtree_control" cpu cpuset memory pids
/usr/local/bin/k3s kubectl wait --for=condition=Ready pod -n kube-system -l k8s-app=kube-dns --timeout=10m
/usr/local/bin/k3s kubectl wait --for=condition=Ready pod -n kube-system -l k8s-app=metrics-server --timeout=10m
/usr/local/bin/k3s kubectl wait --for=condition=Ready pod -n kube-system -l app=local-path-provisioner --timeout=10m
printf 'cluster_ready,%s\n' "$(cut -d' ' -f1 /proc/uptime)" >>"$out/measurements/guest-timestamps.csv"
awk '/MemAvailable:/ {print "cluster_ready," $2 "," $3}' /proc/meminfo >>"$out/measurements/memavailable.csv"

/usr/local/bin/k3s --version >"$out/captures/components/k3s-version.txt"
/usr/local/bin/k3s kubectl version -o json >"$out/captures/components/kubernetes-version.json"
systemctl --user show kexp-k3s >"$out/captures/components/k3s-unit.txt"
systemctl --user status kexp-k3s --no-pager >"$out/captures/components/k3s-status.txt" || true
journalctl --user -u kexp-k3s --no-pager >"$out/captures/components/k3s.log"
/usr/local/bin/k3s kubectl get nodes,pods,svc -A -o wide >"$out/captures/components/resources-before-validation.txt"
/usr/local/bin/k3s kubectl -n kube-system get ds,deploy -o yaml >"$out/captures/components/system-controllers.yaml"
/usr/local/bin/k3s kubectl get node -o json >"$out/captures/components/nodes.json"

# These commands are deliberately best-effort captures, not test assertions.
# The rootless namespace is not registered in /run/netns. Capture guest_root
# first, then discover every distinct network namespace owned by the K3s user
# and enter it together with its owning user namespace.
capture_network() {
  local tag=$1; shift
  local runner=("$@")
  "${runner[@]}" /usr/sbin/ip -details address >"$out/captures/overlay/${tag}interfaces.txt" 2>&1 || true
  "${runner[@]}" /usr/sbin/ip route show table all >"$out/captures/overlay/${tag}routes.txt" 2>&1 || true
  "${runner[@]}" /usr/sbin/bridge fdb show >"$out/captures/overlay/${tag}fdb.txt" 2>&1 || true
  "${runner[@]}" /usr/bin/wg show all dump >"$out/captures/overlay/${tag}wireguard.txt" 2>&1 || true
  "${runner[@]}" /usr/sbin/iptables-save >"$out/captures/firewall/${tag}iptables-save.txt" 2>&1 || true
  "${runner[@]}" /usr/sbin/nft list ruleset >"$out/captures/firewall/${tag}nft-ruleset.txt" 2>&1 || true
  "${runner[@]}" /usr/sbin/ipset save >"$out/captures/firewall/${tag}ipset-save.txt" 2>&1 || true
}
capture_network guest-root-
while read -r pid netns mntns; do
  capture_network "rootless-runtime-pid${pid}-" nsenter -t "$pid" -U -n --preserve-credentials
done <"$out/runtime/rootless-network-namespaces.txt"

/opt/kernel-exp/scripts/validate-core.sh --log-dir "$out/validation/core" -- /usr/local/bin/k3s kubectl
sampler_stop=$out/validation/profile/dataplane-sampler.stop
sampler_log=$out/captures/firewall/extended-policy-dataplane-samples.txt
rm -f "$sampler_stop"; : >"$sampler_log"
(
  sample=0
  while [[ ! -e $sampler_stop ]]; do
    printf '\n=== sample=%d timestamp=%s iptables-save ===\n' "$sample" "$(date -u +%Y-%m-%dT%H:%M:%S.%NZ)"
    nsenter -t "$rootless_pid" -U -n --preserve-credentials /usr/sbin/iptables-save
    printf '\n=== sample=%d ipset-save ===\n' "$sample"
    nsenter -t "$rootless_pid" -U -n --preserve-credentials /usr/sbin/ipset save
    sample=$((sample+1)); sleep .2
  done
) >>"$sampler_log" 2>&1 & sampler_pid=$!
set +e
/opt/kernel-exp/scripts/validate-extended-policies.sh --log-dir "$out/validation/extended" -- /usr/local/bin/k3s kubectl
extended_rc=$?
set -e
touch "$sampler_stop"; wait "$sampler_pid" || true
sampler_pid=
capture_network "rootless-runtime-post-policies-pid${rootless_pid}-" nsenter -t "$rootless_pid" -U -n --preserve-credentials
(( extended_rc == 0 )) || exit "$extended_rc"
"${ctr[@]}" images list >"$out/captures/components/container-images.txt"

# Probe the two exposure adapters from each feasible non-pod source here.
# Pod-origin Service behavior is already exercised by the shared validator.
python3 - "$out/validation/profile/exposure.json" "$rootless_pid" <<'PY'
import json,subprocess,sys
def kubectl(*a): return subprocess.check_output(("/usr/local/bin/k3s","kubectl",*a),text=True).strip()
records=[]
services={s["metadata"]["name"]:s for s in json.loads(kubectl("get","service","-n","kernel-exp","-o","json"))["items"]}
node_ip=kubectl("get","node","-o","jsonpath={.items[0].status.addresses[?(@.type=='InternalIP')].address}")
ingress=services["backend-loadbalancer"].get("status",{}).get("loadBalancer",{}).get("ingress",[])
lb_address=(ingress[0].get("ip") or ingress[0].get("hostname")) if ingress else node_ip
tests=[("NodePort",services["backend-nodeport"],"nodePort",node_ip),("LoadBalancer",services["backend-loadbalancer"],"port",lb_address)]
for adapter,service,port_field,runtime_address in tests:
  port=service["spec"]["ports"][0][port_field]
  for namespace,address,prefix in (("guest_root","127.0.0.1:"+str(port),()),("rootless_runtime",runtime_address+":"+str(port),("nsenter","-t",sys.argv[2],"-U","-n","--preserve-credentials"))):
    if not sys.argv[2] and namespace=="rootless_runtime":
      records.append({"source_namespace":namespace,"destination_address":address,"adapter":adapter,"result":"not-tested","evidence":"no discovered rootless namespace PID"}); continue
    rc=subprocess.run((*prefix,"curl","-fsS","--max-time","3","http://"+address+"/"),stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
    records.append({"source_namespace":namespace,"destination_address":address,"adapter":adapter,"result":"reachable" if rc.returncode==0 else "unreachable","evidence":rc.stdout[-500:]})
json.dump(records,open(sys.argv[1],"w"),indent=2); open(sys.argv[1],"a").write("\n")
PY

# Single-node rootless K3s cannot establish a cross-node overlay.  Device,
# route, FDB, and peer captures above are initialization evidence only.
python3 - "$out/validation/profile/actual.json" "$backend" <<'PY'
import glob, json, pathlib, subprocess, sys
def sh(*a): return subprocess.run(a, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT).stdout.strip()
controllers=sh("/usr/local/bin/k3s", "kubectl", "-n", "kube-system", "get", "deploy,ds", "-o", "name")
def captures(pattern):
    return "\n".join(pathlib.Path(p).read_text(errors="replace") for p in glob.glob(pattern))
iptables=captures(sys.argv[1].rsplit('/validation/profile/',1)[0]+"/captures/firewall/rootless-runtime-*-iptables-save.txt")
ipsets=captures(sys.argv[1].rsplit('/validation/profile/',1)[0]+"/captures/firewall/rootless-runtime-*-ipset-save.txt")
version=json.loads(sh("/usr/local/bin/k3s", "kubectl", "version", "-o", "json"))
data = {"requested_flannel_backend": sys.argv[2],
        "server_version": sh("/usr/local/bin/k3s", "--version"),
        "kubernetes_server_version": version.get("serverVersion", {}).get("gitVersion", "unavailable"),
        "kubernetes_server_commit": version.get("serverVersion", {}).get("gitCommit", "unavailable"),
        "server_command": sh("systemctl", "--user", "show", "kexp-k3s", "-p", "ExecStart"),
        "kube_proxy_mode": "iptables" if "-m statistic" in iptables else "unverified",
        "network_policy_enabled": "KUBE-ROUTER" in iptables or "KUBE-ROUTER" in ipsets,
        "servicelb_enabled": "svclb" in sh("/usr/local/bin/k3s", "kubectl", "get", "pods", "-A", "-o", "name"),
        "overlay_classification": "initialization-only",
        "overlay_limitation": "single-node rootless K3s; no cross-node claim"}
open(sys.argv[1], "w").write(json.dumps(data, indent=2, sort_keys=True)+"\n")
if data["kube_proxy_mode"] != "iptables" or not data["network_policy_enabled"] or not data["servicelb_enabled"]:
    raise SystemExit("required rootless-runtime kube-proxy/policy/ServiceLB evidence is absent")
PY
touch "$out/runtime/guest-success"
