#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  echo "usage: $0 <run-id> <vxlan|wireguard-native> <config-artifact-dir> <kernel-artifact-dir> <rootfs-source> [results-root]" >&2
  exit 2
}
[[ $# -ge 5 && $# -le 6 ]] || usage
run_id=$1; profile=$2; config=$(realpath -- "$3"); kernel_dir=$(realpath -- "$4"); source_rootfs=$(realpath -- "$5")
kernel=$kernel_dir/vmlinux.bin
results=${6:-results/runs}; case $profile in vxlan|wireguard-native) ;; *) usage ;; esac
[[ $run_id =~ ^[A-Za-z0-9._-]+$ ]] || { echo "error: unsafe run id" >&2; exit 2; }
[[ -f $config/profile.resolved.config && -f $kernel_dir/build-metadata.json && -f $kernel && -f $source_rootfs ]] || usage
expected_rootfs=/home/christian/github.com/e2b-dev/fc-kernels/builds/kind/rootfs.ext4
expected_fc=/home/christian/github.com/e2b-dev/fc-kernels/builds/kind/firecracker/firecracker-v1.16.1-x86_64
k3s=/tmp/k3s-inputs/k3s
[[ $source_rootfs == "$expected_rootfs" && -x $expected_fc && -f $k3s ]] || { echo "error: required fixture missing or rootfs is not the bound fixture" >&2; exit 1; }
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd); shared=$(cd -- "$script_dir/.." && pwd)
run=$(realpath -m -- "$results/$run_id"); [[ ! -e $run ]] || { echo "error: immutable run exists: $run" >&2; exit 1; }
mkdir -p "$run"/{config,kernel,firecracker,runtime,validation/{core,extended,profile},captures/{components,firewall,overlay},measurements,source-traces}
status=fail; first_failure=null
secure_key_dir=
finish() {
  rc=$?; trap - EXIT
  [[ -z $secure_key_dir ]] || rm -rf -- "$secure_key_dir"
  runtime_verified=false
  if [[ -s $run/runtime/runtime.config && -f $run/runtime/expected-runtime.diff && ! -s $run/runtime/expected-runtime.diff ]] &&
     grep -Fxq '# CONFIG_MODULES is not set' "$run/runtime/runtime.config" &&
     ! grep -Eq '^CONFIG_[A-Z0-9_]+=m$' "$run/runtime/runtime.config"; then
    runtime_verified=true
  fi
  if [[ $rc == 0 && $runtime_verified == true && -f $run/runtime/guest-success &&
        -s $run/validation/core/core-result.json && -s $run/validation/extended/extended-policy-result.json &&
        -s $run/validation/profile/actual.json && -s $run/validation/profile/exposure.json &&
        -s $run/captures/components/nodes.json && -s $run/runtime/rootless-network-namespaces.txt &&
        -s $run/runtime/cgroup-delegation-path.txt && -s $run/runtime/cgroup-delegation-before.txt &&
        -s $run/runtime/cgroup-delegation-repair.txt && -s $run/runtime/cgroup-delegation-final.txt &&
        -s $run/runtime/kubepods-cgroup-final.txt &&
        -s $run/runtime/containerd-preload-target.txt && -s $run/runtime/containerd-socket.txt &&
        -s $run/runtime/rootless-runtime-resolv-before.txt && -s $run/runtime/rootless-runtime-resolv-final.txt &&
        -s $run/runtime/rootless-runtime-registry-dns.txt && -s $run/runtime/rootless-runtime-registry-v2.txt &&
        -s $run/captures/components/pause-image-index.json && -s $run/validation/profile/pause-image-platform.json &&
        -s $run/runtime/outer-firecracker-host-network.txt && -s $run/runtime/firecracker-launcher-network.txt &&
        -s $run/runtime/guest-run-context.txt && -s $run/measurements/host-timestamps.csv &&
        -s $run/measurements/guest-timestamps.csv && -s $run/measurements/memavailable.csv ]] &&
     grep -q '^firecracker_start,' "$run/measurements/host-timestamps.csv" &&
     grep -q '^userspace_ssh_ready,' "$run/measurements/host-timestamps.csv" &&
     grep -q '^cluster_ready,' "$run/measurements/guest-timestamps.csv" &&
     grep -q '^pre_k3s,' "$run/measurements/memavailable.csv" &&
     grep -q '^cluster_ready,' "$run/measurements/memavailable.csv" &&
     python3 -c 'import json,sys; nodes=json.load(open(sys.argv[1])).get("items",[]); raise SystemExit(len(nodes) != 1)' "$run/captures/components/nodes.json"; then
    status=pass
  fi
  python3 - "$run" "$run_id" "$profile" "$status" "$first_failure" "$source_rootfs" "$expected_fc" "$shared" <<'PY'
import datetime, glob, hashlib, json, os, platform, sys
r,rid,p,status,failure,source,fc,shared=sys.argv[1:]
def h(path):
    if not os.path.isfile(path): return None
    digest=hashlib.sha256()
    with open(path,'rb') as stream:
        for chunk in iter(lambda: stream.read(1024*1024), b''): digest.update(chunk)
    return digest.hexdigest()
def load(path, default=None):
    try:
        with open(path, encoding='utf-8') as stream: return json.load(stream)
    except Exception: return default if default is not None else {}
def text(path, default=None):
    try:
        with open(path, encoding='utf-8', errors='replace') as stream: return stream.read().strip()
    except OSError: return default
def relative(paths): return [os.path.relpath(path,r) for path in paths]
actual={}
actual=load(r+'/validation/profile/actual.json')
config=load(r+'/config/config-metadata.json'); build=load(r+'/kernel/build-metadata.json')
rootfs=load(r+'/runtime/rootfs-preparation.json'); fc_config=load(r+'/firecracker/config.json')
kubernetes_version=load(r+'/captures/components/kubernetes-version.json')
kubernetes_server=kubernetes_version.get('serverVersion',{})
toolchain=dict(line.split('=',1) for line in text(r+'/config/toolchain.txt','').splitlines() if '=' in line)
images=[line for line in text(r+'/captures/components/container-images.txt','').splitlines()[1:] if line]
if not images: images=['hashicorp/http-echo@sha256:2c213d6c05a0f68adfe9c7fe1a78a314e5c4fee783e2ee8592d49f10d0c4513f','curlimages/curl@sha256:88a9abad9d958340e48564f9bdcdaa29916a2984be59314da709f8bbc0eef6f7']
runtime_config=r+'/runtime/runtime.config'
uname=text(r+'/runtime/uname.txt')
runtime_verified=os.path.isfile(runtime_config) and os.path.isfile(r+'/runtime/expected-runtime.diff') and os.path.getsize(r+'/runtime/expected-runtime.diff') == 0 and '# CONFIG_MODULES is not set' in text(runtime_config,'').splitlines() and not any(line.endswith('=m') for line in text(runtime_config,'').splitlines())
match=__import__('re').search(r'-ablate-(CONFIG_[A-Z0-9_]+)$',config.get('profile',''))
ablation_symbol=match.group(1) if match else os.environ.get('K3S_ABLATION_SYMBOL')
run_type='ablation' if ablation_symbol else ('passing' if status == 'pass' else 'attempt')
nodes=load(r+'/captures/components/nodes.json',{}).get('items',[])
observed_namespaces=[]
if os.path.isfile(r+'/runtime/outer-firecracker-host-network.txt'): observed_namespaces.append('outer_firecracker_host')
if os.path.isfile(r+'/runtime/firecracker-launcher-network.txt'): observed_namespaces.append('firecracker_launcher_namespace')
if os.path.isfile(r+'/runtime/guest-run-context.txt'): observed_namespaces.append('guest_root')
if os.path.isfile(r+'/runtime/rootless-network-namespaces.txt'): observed_namespaces.append('rootless_runtime')
if os.path.isfile(r+'/validation/core/core-result.json'): observed_namespaces.append('kubernetes_pod')
prov={"schema_version":1,"experiment":{"id":rid,"timestamp_utc":datetime.datetime.now(datetime.timezone.utc).isoformat(),"run_type":run_type,"profile":"k3s-"+p},
 "baseline":{"repository":config.get('baseline_repository'),"commit":config.get('baseline_commit'),"config_path":config.get('baseline_config_path'),"seed_config_sha256":h(r+'/config/baseline.seed.config'),"resolved_config_sha256":h(r+'/config/baseline.resolved.config')},
 "kernel":{"source_repository":config.get('kernel_source_repository'),"source_commit":config.get('kernel_source_commit'),"source_tag":config.get('kernel_source_tag'),"patch_sha256":config.get('kernel_patch_sha256'),"release":"6.1.158","architecture":config.get('architecture'),"modules":False,"profile_fragment_sha256":h(r+'/config/profile.fragment'),"resolved_config_sha256":h(r+'/config/profile.resolved.config'),"binary_sha256":h(r+'/kernel/vmlinux.bin'),"runtime_identity_verified":runtime_verified},
 "builder":{"image_id":build.get('builder_image_id'),"dockerfile_sha256":h(shared+'/builder.Dockerfile'),"compiler":toolchain.get('compiler'),"linker":toolchain.get('linker'),"make":toolchain.get('make'),"pahole":toolchain.get('pahole'),"build_command":build.get('build_command'),"host_os":platform.platform(),"host_architecture":platform.machine()},
 "firecracker":{"version":"v1.16.1","binary_sha256":h(fc),"config_sha256":h(r+'/firecracker/config.json'),"boot_args":fc_config.get('boot-source',{}).get('boot_args'),"vcpu_count":fc_config.get('machine-config',{}).get('vcpu_count'),"memory_mib":fc_config.get('machine-config',{}).get('mem_size_mib')},
 "guest":{"distribution":"Debian Bookworm fixture, freshly K3s-provisioned","rootfs_source_sha256":h(source),"rootfs_sha256":rootfs.get('rootfs_copy_sha256_after_prepare'),"init":"systemd","cgroup_mode":"v2","uname":uname,"runtime_config_sha256":h(runtime_config) if os.path.isfile(runtime_config) else None,"runtime_config_artifact":"runtime/runtime.config"},
 "kubernetes":{"distribution":"K3s","version":actual.get('kubernetes_server_version') or kubernetes_server.get('gitVersion'),"k3s_version":actual.get('server_version') or text(r+'/captures/components/k3s-version.txt'),"kube_proxy_mode":actual.get('kube_proxy_mode'),"runtime_mode":"rootless","cni":"Flannel "+p,"flannel_version":"v0.28.4","network_policy_controller":"K3s kube-router fork v2.6.3-k3s1","network_policy_enabled":actual.get('network_policy_enabled'),"servicelb_enabled":actual.get('servicelb_enabled'),"images":images},
 "topology":{"microvms":1 if uname else 0,"kubernetes_nodes":len(nodes),"node_placement":"single rootless K3s server in one Firecracker guest" if nodes else None,"underlay":"172.20.12.0/24; kexpk30 (kexpk31 reserved)","network_namespaces":observed_namespaces,"intended":{"microvms":1,"kubernetes_nodes":1,"network_namespaces":["outer_firecracker_host","firecracker_launcher_namespace","guest_root","rootless_runtime","kubernetes_pod"]},"identity_note":"guest-run is UID 1000 in guest_root network namespace; rootless_runtime is the child K3s network namespace"},
 "validation":{"core_script_sha256":h(shared+'/scripts/validate-core.sh'),"extended_script_sha256":h(shared+'/scripts/validate-extended-policies.sh'),"profile_script_sha256":h(shared+'/k3s/guest-run.sh'),"source_namespaces":["outer_firecracker_host","guest_root","rootless_runtime","kubernetes_pod"],"unchanged_from_passing_run":os.environ.get('K3S_PASSING_RUN_ID')},
 "artifacts":{"serial_log":"serial.log","result_log":"captures/components/guest-run.log","component_logs":relative(glob.glob(r+'/captures/components/*')),"packet_captures":relative(glob.glob(r+'/captures/overlay/*')),"firewall_captures":relative(glob.glob(r+'/captures/firewall/*'))},
 "limitations":["Official K3s rootless documentation states multi-node/multi-process rootless clusters are unsupported; this run therefore cannot create cross-node encapsulated traffic.","Rootfs apt repositories are not snapshot-pinned; exact installed versions and a content-bound customization image are recorded."]}
reachability=load(r+'/validation/profile/exposure.json',[])
reachability.append({"source_namespace":"outer_firecracker_host","destination_address":"none forwarded from firecracker_launcher_namespace","adapter":"NodePort and LoadBalancer","result":"not-tested/not-reachable","evidence":"the unprivileged slirp4netns launcher namespace has no inbound host port forwarding; no guest-root path is mislabeled as outer-host reachability"})
passing_id=os.environ.get('K3S_PASSING_RUN_ID'); passing=os.path.join(os.path.dirname(r),passing_id) if passing_id else None
def symbols(path):
    values={}
    for line in text(path,'').splitlines():
        if line.startswith('CONFIG_') and '=' in line: key,value=line.split('=',1); values[key]=value
        elif line.startswith('# CONFIG_') and line.endswith(' is not set'): values[line[2:-11]]='n'
    return values
collateral=[]
if ablation_symbol and passing:
    before=symbols(passing+'/config/profile.resolved.config'); after=symbols(r+'/config/profile.resolved.config')
    collateral=[{"symbol":key,"before":before.get(key,'absent'),"after":after.get(key,'absent')} for key in sorted(set(before)|set(after)) if before.get(key,'absent') != after.get(key,'absent') and key != ablation_symbol]
validator_equal=None
if passing:
    old=load(passing+'/provenance.json').get('validation',{}); new=prov['validation']
    validator_equal=all(old.get(key)==new.get(key) for key in ('core_script_sha256','extended_script_sha256','profile_script_sha256'))
failure_source=text(r+'/captures/components/guest-run.log') or text(r+'/runtime/adapter-failure.txt') or text(r+'/runtime/adapter.log') or text(r+'/serial.log')
failure_detail=None
if status != 'pass' and failure_source:
    lines=failure_source.splitlines()
    relevant=[line for line in lines if __import__('re').search(r'error|fail|fatal|panic|timed out|not found|denied|unavailable|terminated|cancel',line,__import__('re').I)]
    failure_detail=(relevant[0] if relevant else lines[-1])[:2000]
result_status='pass' if status == 'pass' else ('fail' if os.path.isfile(r+'/captures/components/guest-run.log') else 'blocked')
result={"schema_version":1,"experiment_id":rid,"status":result_status,"first_relevant_failure":failure_detail,"checks":[{"name":"core","result":"pass" if os.path.isfile(r+'/validation/core/core-result.json') else "not-completed"},{"name":"extended-policies","result":"pass" if os.path.isfile(r+'/validation/extended/extended-policy-result.json') else "not-completed"},{"name":"runtime-kernel-identity","result":"pass" if runtime_verified else "not-completed"}],"reachability":reachability,"overlay":{"backend":p,"classification":"initialization-only","evidence":relative(glob.glob(r+'/captures/overlay/*'))},"ablation":{"removed_symbol":ablation_symbol,"kconfig_collateral":collateral,"passing_run_id":passing_id,"validator_sha256_equal":validator_equal}}
json.dump(prov,open(r+'/provenance.json','w'),indent=2,sort_keys=True); open(r+'/provenance.json','a').write('\n')
json.dump(result,open(r+'/result.json','w'),indent=2,sort_keys=True); open(r+'/result.json','a').write('\n')
PY
  "$shared/scripts/hash-artifacts.sh" "$run"
  if [[ $status == pass ]]; then
    "$shared/scripts/validate-run.py" "$run" || rc=$?
  else
    "$shared/scripts/validate-run.py" --allow-incomplete "$run" || rc=$?
  fi
  exit "$rc"
}
trap finish EXIT
exec > >(tee -a "$run/runtime/adapter.log") 2>&1

# Install the result trap before any run mutation so provisioning and other
# prelaunch failures retain the observable provenance and exact failure.
cp -a "$config"/. "$run/config/"; cp -a "$kernel_dir"/. "$run/kernel/"
cp --reflink=auto --sparse=always "$source_rootfs" "$run/rootfs.ext4"
python3 - "$source_rootfs" "$run/rootfs.ext4" "$run/runtime/rootfs-copy.json" <<'PY'
import json, subprocess, sys
source, destination, output = sys.argv[1:]
data = {
    "command": "cp --reflink=auto --sparse=always SOURCE DESTINATION",
    "source": source,
    "destination": destination,
    "destination_filesystem": subprocess.check_output(
        ["stat", "-f", "-c", "%T", destination], text=True
    ).strip(),
    "reflink_mode": "auto; physical block sharing is not asserted",
    "sparse_mode": "always",
}
with open(output, "w", encoding="utf-8") as stream:
    json.dump(data, stream, indent=2, sort_keys=True)
    stream.write("\n")
PY
sha256sum "$source_rootfs" "$run/rootfs.ext4" >"$run/rootfs.SHA256SUMS"
secure_key_dir=$(mktemp -d /dev/shm/k3s-experiment-ssh.XXXXXXXX)
chmod 0700 "$secure_key_dir"
secure_key=$secure_key_dir/id_ed25519
ssh-keygen -q -t ed25519 -N '' -f "$secure_key"
chmod 0600 "$secure_key"; chmod 0644 "$secure_key.pub"
[[ $(stat -c %a "$secure_key_dir") == 700 && $(stat -c %a "$secure_key") == 600 ]]
cp "$secure_key.pub" "$run/runtime/ssh-key.pub"
python3 - "$secure_key" "$run/runtime/ephemeral-ssh-key.json" <<'PY'
import hashlib, json, os, stat, sys
key, output = sys.argv[1:]
def mode(path): return stat.S_IMODE(os.stat(path).st_mode)
with open(key + ".pub", "rb") as stream:
    public_sha256 = hashlib.sha256(stream.read()).hexdigest()
data = {
    "private_key_storage": "ephemeral local tmpfs; never copied to run storage",
    "private_key_retention": "removed by the run EXIT cleanup on every path",
    "private_key_directory_mode": format(mode(os.path.dirname(key)), "04o"),
    "private_key_mode": format(mode(key), "04o"),
    "public_key_artifact": "runtime/ssh-key.pub",
    "public_key_sha256": public_sha256,
}
with open(output, "w", encoding="utf-8") as stream:
    json.dump(data, stream, indent=2, sort_keys=True)
    stream.write("\n")
PY
"$script_dir/prepare-rootfs.sh" "$run/rootfs.ext4" "$k3s" "$run/runtime/ssh-key.pub" \
  "$run/config/profile.resolved.config" "$run/runtime/rootfs-preparation.json"
mv "$run/rootfs-preparation-packages.tsv" "$run/runtime/rootfs-preparation-packages.tsv"

"$shared/scripts/render-firecracker-config.py" --output "$run/firecracker/config.json" \
  --kernel "$run/kernel/vmlinux.bin" --rootfs "$run/rootfs.ext4" --tap kexpk30 --mac 06:00:ac:14:0c:02
sha256sum "$expected_fc" >"$run/firecracker/binary.SHA256SUM"

# The explicit lock covers namespace setup, Firecracker, and all runtime work.
# slirp4netns gives the otherwise-isolated unprivileged namespace outbound
# connectivity; traffic from the guest TAP is routed and masqueraded through
# that interface.  This avoids requiring sudo or changing host networking.
exec 9>/tmp/fc-kernels-exp-runtime.lock; flock 9
{
  printf 'namespace=outer_firecracker_host\n'
  ip -details address
  ip route show table all
} >"$run/runtime/outer-firecracker-host-network.txt"
ready=$run/runtime/firecracker-launcher-netns.ready
rm -f "$ready"
unshare -Urn --map-root-user bash -Eeuo pipefail -c '
run=$1; fc=$2; profile=$3; adapter=$4; key=$6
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
  printf "namespace=firecracker_launcher_namespace\n"
  ip -details address
  ip route show table all
  iptables-save
} >"$run/runtime/firecracker-launcher-network.txt"
printf "event,host_monotonic_seconds\nfirecracker_start,%s\n" "$(cut -d" " -f1 /proc/uptime)" >"$run/measurements/host-timestamps.csv"
"$fc" --no-api --config-file "$run/firecracker/config.json" >"$run/serial.log" 2>&1 & fcpid=$!
trap "kill $fcpid 2>/dev/null || true; wait $fcpid 2>/dev/null || true" EXIT
# Host-owned Fedora client configuration appears as overflow UID 65534 inside
# this mapped user namespace and is therefore rejected by OpenSSH. The run
# needs no host configuration; use only the explicit command-line settings.
ssh=(ssh -F /dev/null -i "$key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 k3s@172.20.12.2)
ssh_ready=false
for _ in $(seq 1 180); do if "${ssh[@]}" true >/dev/null 2>&1; then ssh_ready=true; break; fi; sleep 1; done
if [[ $ssh_ready != true ]]; then
  printf "SSH readiness timed out; inspect serial.log\n" >"$run/runtime/adapter-failure.txt"
  exit 124
fi
printf "userspace_ssh_ready,%s\n" "$(cut -d" " -f1 /proc/uptime)" >>"$run/measurements/host-timestamps.csv"
set +e
"${ssh[@]}" /opt/kernel-exp/k3s/guest-run.sh "$profile" /home/k3s/evidence
guest_rc=$?
scp -q -F /dev/null -i "$key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -r k3s@172.20.12.2:/home/k3s/evidence/. "$run/"
copy_rc=$?
set -e
if (( copy_rc != 0 )); then
  printf "guest evidence copy failed with rc=%d after guest rc=%d\n" "$copy_rc" "$guest_rc" >"$run/runtime/adapter-failure.txt"
  exit "$copy_rc"
fi
if (( guest_rc != 0 )); then
  printf "guest validation failed with rc=%d; retained guest-run.log is authoritative\n" "$guest_rc" >"$run/runtime/adapter-failure.txt"
fi
exit "$guest_rc"
' bash "$run" "$expected_fc" "$profile" "$script_dir" "$ready" "$secure_key" &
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
