#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  echo "usage: $0 <run-id> <vxlan|wireguard-native> <config-artifact-dir> <kernel> <rootfs-source> [results-root]" >&2
  exit 2
}
[[ $# -ge 5 && $# -le 6 ]] || usage
run_id=$1; profile=$2; config=$(realpath -- "$3"); kernel=$(realpath -- "$4"); source_rootfs=$(realpath -- "$5")
results=${6:-results/runs}; case $profile in vxlan|wireguard-native) ;; *) usage ;; esac
[[ $run_id =~ ^[A-Za-z0-9._-]+$ ]] || { echo "error: unsafe run id" >&2; exit 2; }
[[ -f $config/profile.resolved.config && -f $kernel && -f $source_rootfs ]] || usage
expected_rootfs=/home/christian/github.com/e2b-dev/fc-kernels/builds/kind/rootfs.ext4
expected_fc=/home/christian/github.com/e2b-dev/fc-kernels/builds/kind/firecracker/firecracker-v1.16.1-x86_64
k3s=/tmp/k3s-inputs/k3s
[[ $source_rootfs == "$expected_rootfs" && -x $expected_fc && -f $k3s ]] || { echo "error: required fixture missing or rootfs is not the bound fixture" >&2; exit 1; }
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd); shared=$(cd -- "$script_dir/.." && pwd)
run=$(realpath -m -- "$results/$run_id"); [[ ! -e $run ]] || { echo "error: immutable run exists: $run" >&2; exit 1; }
mkdir -p "$run"/{config,kernel,firecracker,runtime,validation/{core,extended,profile},captures/{components,firewall,overlay},measurements,source-traces}
cp -a "$config"/. "$run/config/"; cp -- "$kernel" "$run/kernel/vmlinux.bin"
cp --reflink=always "$source_rootfs" "$run/rootfs.ext4"
sha256sum "$source_rootfs" "$run/rootfs.ext4" >"$run/rootfs.SHA256SUMS"
ssh-keygen -q -t ed25519 -N '' -f "$run/runtime/ssh-key"
"$script_dir/prepare-rootfs.sh" "$run/rootfs.ext4" "$k3s" "$run/runtime/ssh-key.pub" \
  "$run/config/profile.resolved.config" "$run/runtime/rootfs-preparation.json"
mv "$run/rootfs-preparation-packages.tsv" "$run/runtime/rootfs-preparation-packages.tsv"

"$shared/scripts/render-firecracker-config.py" --output "$run/firecracker/config.json" \
  --kernel "$run/kernel/vmlinux.bin" --rootfs "$run/rootfs.ext4" --tap kexpk30 --mac 06:00:ac:14:0c:02
sha256sum "$expected_fc" >"$run/firecracker/binary.SHA256SUM"

status=fail; first_failure="adapter or validation failed"
finish() {
  rc=$?; [[ $rc == 0 ]] && status=pass && first_failure=null
  python3 - "$run" "$run_id" "$profile" "$status" "$first_failure" "$source_rootfs" "$expected_fc" "$kernel" "$shared" <<'PY'
import hashlib,json,os,sys,datetime
r,rid,p,status,failure,source,fc,kernel,shared=sys.argv[1:]
h=lambda x: hashlib.sha256(open(x,'rb').read()).hexdigest()
actual={}
try: actual=json.load(open(r+'/validation/profile/actual.json'))
except Exception: pass
prov={"schema_version":1,"experiment":{"id":rid,"timestamp_utc":datetime.datetime.now(datetime.timezone.utc).isoformat(),"run_type":"passing","profile":"k3s-"+p},
 "kernel":{"modules":False,"binary_sha256":h(kernel),"resolved_config_sha256":h(r+'/config/profile.resolved.config'),"runtime_identity_verified":status=="pass"},
 "firecracker":{"version":"v1.16.1","binary_sha256":h(fc),"config_sha256":h(r+'/firecracker/config.json')},
 "guest":{"rootfs_source_sha256":h(source),"rootfs_sha256":h(r+'/rootfs.ext4'),"cgroup_mode":"v2"},
 "kubernetes":{"distribution":"K3s","version":actual.get('server_version','unavailable'),"kube_proxy_mode":actual.get('kube_proxy_mode','unavailable'),"runtime_mode":"rootless","cni":"Flannel "+p,"network_policy_controller":"embedded kube-router","servicelb_enabled":actual.get('servicelb_enabled','unavailable')},
 "topology":{"microvms":1,"kubernetes_nodes":1,"underlay":"172.20.12.0/24; kexpk30 (kexpk31 reserved)","network_namespaces":["outer_firecracker_host","guest_root","rootless_runtime","kubernetes_pod"]},
 "validation":{"core_script_sha256":h(shared+'/scripts/validate-core.sh'),"extended_script_sha256":h(shared+'/scripts/validate-extended-policies.sh'),"profile_script_sha256":h(shared+'/k3s/guest-run.sh'),"source_namespaces":["guest_root","rootless_runtime","kubernetes_pod"]},
 "limitations":["K3s documents multiple rootless processes and multi-node rootless clusters as unsupported; overlay evidence is initialization-only."]}
result={"schema_version":1,"experiment_id":rid,"status":status,"first_relevant_failure":None if failure=='null' else failure,"checks":[],"reachability":[],"overlay":{"backend":p,"classification":"initialization-only","evidence":["captures/overlay"]},"ablation":{"removed_symbol":None,"kconfig_collateral":[],"passing_run_id":None,"validator_sha256_equal":None}}
json.dump(prov,open(r+'/provenance.json','w'),indent=2,sort_keys=True); open(r+'/provenance.json','a').write('\n')
json.dump(result,open(r+'/result.json','w'),indent=2,sort_keys=True); open(r+'/result.json','a').write('\n')
PY
  "$shared/scripts/hash-artifacts.sh" "$run" || true
  exit "$rc"
}
trap finish EXIT

# The explicit lock covers namespace setup, Firecracker, and all runtime work.
# slirp4netns gives the otherwise-isolated unprivileged namespace outbound
# connectivity; traffic from the guest TAP is routed and masqueraded through
# that interface.  This avoids requiring sudo or changing host networking.
exec 9>/tmp/fc-kernels-exp-runtime.lock; flock 9
ready=$run/runtime/outer-netns.ready
rm -f "$ready"
unshare -Urn --map-root-user bash -Eeuo pipefail -c '
run=$1; fc=$2; profile=$3; adapter=$4
touch "$5"
for _ in $(seq 1 100); do ip link show tap0 >/dev/null 2>&1 && break; sleep .1; done
ip link show tap0 >/dev/null
ip link set lo up
ip tuntap add dev kexpk30 mode tap; ip addr add 172.20.12.1/24 dev kexpk30; ip link set kexpk30 up
sysctl -qw net.ipv4.ip_forward=1
iptables -t nat -A POSTROUTING -s 172.20.12.0/24 -o tap0 -j MASQUERADE
iptables -A FORWARD -i kexpk30 -o tap0 -j ACCEPT
iptables -A FORWARD -i tap0 -o kexpk30 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
{
  printf "namespace=outer_firecracker_host\n"
  ip -details address
  ip route show table all
  iptables-save
} >"$run/runtime/outer-firecracker-host-network.txt"
"$fc" --no-api --config-file "$run/firecracker/config.json" >"$run/serial.log" 2>&1 & fcpid=$!
trap "kill $fcpid 2>/dev/null || true; wait $fcpid 2>/dev/null || true" EXIT
ssh=(ssh -i "$run/runtime/ssh-key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 k3s@172.20.12.2)
for _ in $(seq 1 180); do "${ssh[@]}" true >/dev/null 2>&1 && break; sleep 1; done
"${ssh[@]}" /opt/kernel-exp/k3s/guest-run.sh "$profile" /home/k3s/evidence
scp -q -i "$run/runtime/ssh-key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -r k3s@172.20.12.2:/home/k3s/evidence/. "$run/"
' bash "$run" "$expected_fc" "$profile" "$script_dir" "$ready" &
runtime_pid=$!
for _ in $(seq 1 100); do [[ -e $ready ]] && break; sleep .1; done
[[ -e $ready ]] || { echo "error: outer runtime namespace did not initialize" >&2; exit 1; }
slirp4netns --configure --mtu=1500 "$runtime_pid" tap0 >"$run/runtime/slirp4netns.log" 2>&1 &
slirp_pid=$!
trap 'kill "$slirp_pid" "$runtime_pid" 2>/dev/null || true' INT TERM
set +e
wait "$runtime_pid"; runtime_rc=$?
set -e
kill "$slirp_pid" 2>/dev/null || true
wait "$slirp_pid" 2>/dev/null || true
exit "$runtime_rc"
