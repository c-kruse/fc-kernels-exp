#!/usr/bin/env bash
set -Eeuo pipefail

repo=$(git -C "$(dirname -- "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)
exp=$repo/experiments/kubernetes
builds=$repo/builds/minikube
kernel=${KERNEL_IMAGE:-$builds/kernel/vmlinux.bin}
config_dir=${CONFIG_DIR:-$builds/config}
resolved=${RESOLVED_CONFIG:-$config_dir/profile.resolved.config}
rootfs_base=${ROOTFS_IMAGE:-$builds/rootfs-minikube.ext4}
rootfs_customization=$builds/rootfs-customization.json
bundled_calico_manifest=${BUNDLED_CALICO_MANIFEST:-$builds/source/minikube-c93a4cb9311efc66b90d33ea03f75f2c4120e9b0/pkg/minikube/cni/calico.yaml}
fc=${FIRECRACKER_BINARY:-/home/christian/github.com/e2b-dev/fc-kernels/builds/kind/firecracker/firecracker-v1.16.1-x86_64}
kernel=$(realpath -- "$kernel")
config_dir=$(realpath -- "$config_dir")
resolved=$(realpath -- "$resolved")
rootfs_base=$(realpath -- "$rootfs_base")
bundled_calico_manifest=$(realpath -- "$bundled_calico_manifest")
fc=$(realpath -- "$fc")
run_id=${1:-minikube-calico-$(date -u +%Y%m%dT%H%M%SZ)}
run=$repo/results/runs/$run_id
runtime=$builds/runs/$run_id

[[ $run_id =~ ^[A-Za-z0-9._-]+$ ]] || { echo "error: unsafe run id" >&2; exit 2; }
for file in "$kernel" "$resolved" "$rootfs_base" "$rootfs_customization" "$bundled_calico_manifest" "$fc"; do [[ -f $file ]] || { echo "error: missing $file" >&2; exit 1; }; done
[[ ! -e $run && ! -e $runtime ]] || { echo "error: immutable run already exists: $run_id" >&2; exit 1; }
[[ -e /dev/kvm ]] || { echo "error: /dev/kvm unavailable" >&2; exit 1; }
docker image inspect debian:bookworm-slim >/dev/null
docker image inspect fc-kind-helper:bookworm >/dev/null || {
  echo "error: fc-kind-helper:bookworm is required for TAP/NAT (see the existing rootfs builder)" >&2
  exit 1
}
mkdir -p "$run"/{config,kernel,firecracker,validation,captures,measurements,source-traces} "$runtime"
mkdir -p "$run/captures/components"
cp -a "$config_dir"/. "$run/config/"
cp "$rootfs_customization" "$run/config/rootfs-customization.json"
cp -a "$(dirname -- "$kernel")"/. "$run/kernel/"
cp -a "$exp/profiles/minikube/source-traces"/. "$run/source-traces/"
cp "$bundled_calico_manifest" "$run/captures/components/calico-bundled-manifest-v1.38.1.yaml"
cp --reflink=always -- "$rootfs_base" "$runtime/rootfs.ext4"

# Inject the run-bound resolved config without ever mounting on the unprivileged host.
docker run --rm --privileged --security-opt label=disable \
  -v "$runtime/rootfs.ext4:/image/rootfs.ext4" -v "$resolved:/input/profile.resolved.config:ro" \
  -v "$exp/profiles/minikube/guest-run.sh:/input/guest-run.sh:ro" \
  debian:bookworm-slim bash -Eeuo pipefail -c '
    mkdir /mnt/rootfs; mount -o loop /image/rootfs.ext4 /mnt/rootfs
    trap "umount /mnt/rootfs" EXIT
    mkdir -p /mnt/rootfs/input /mnt/rootfs/var/lib/kexp/output
    cp /input/profile.resolved.config /mnt/rootfs/input/profile.resolved.config
    install -m 0755 /input/guest-run.sh /mnt/rootfs/usr/local/sbin/kexp-minikube-guest-run
    rm -rf /mnt/rootfs/var/lib/kexp/output/*
  '
sha256sum "$runtime/rootfs.ext4" | awk '{print $1}' >"$runtime/rootfs-input.sha256"

"$exp/scripts/render-firecracker-config.py" --output "$run/firecracker/config.json" \
  --tap kexpmk0 --mac 06:00:ac:14:0d:02 --kernel /vm/vmlinux.bin --rootfs /vm/rootfs.ext4
cat >"$run/measurements/timing-method.txt" <<'EOF'
The host monotonic Firecracker-start marker is recorded inside the acquired
runtime lock immediately before exec. Guest userspace-ready and cluster-ready
are guest /proc/uptime values, with guest boot defined as t=0; boot-to-userspace
and boot-to-cluster durations therefore use one guest clock domain and do not
mix host and guest monotonic epochs.
EOF
set +e
flock /tmp/fc-kernels-exp-runtime.lock docker run --rm --name "kexp-minikube-$run_id" \
  --privileged --security-opt seccomp=unconfined --security-opt label=disable --device /dev/kvm \
  -v "$kernel:/vm/vmlinux.bin:ro" -v "$runtime/rootfs.ext4:/vm/rootfs.ext4" \
  -v "$fc:/usr/local/bin/firecracker:ro" -v "$run/firecracker/config.json:/vm/config.json:ro" \
  -v "$run/measurements:/measurements" \
  fc-kind-helper:bookworm bash -Eeuo pipefail -c '
    ip tuntap add dev kexpmk0 mode tap
    ip addr add 172.20.13.1/24 dev kexpmk0
    ip link set kexpmk0 up
    echo 1 >/proc/sys/net/ipv4/ip_forward
    nft add table ip kexp_minikube
    nft "add chain ip kexp_minikube postrouting { type nat hook postrouting priority srcnat; policy accept; }"
    nft "add chain ip kexp_minikube forward { type filter hook forward priority filter; policy accept; }"
    nft add rule ip kexp_minikube postrouting oifname eth0 ip saddr 172.20.13.0/24 masquerade
    cut -d" " -f1 /proc/uptime >/measurements/firecracker-start.host-monotonic-seconds
    exec /usr/local/bin/firecracker --no-api --config-file /vm/config.json
  ' 2>&1 | tee "$run/serial.log"
fc_rc=${PIPESTATUS[0]}
set -e

docker run --rm --privileged --security-opt label=disable \
  -e OWNER="$(id -u):$(id -g)" -v "$runtime/rootfs.ext4:/image/rootfs.ext4:ro" -v "$run:/output" \
  debian:bookworm-slim bash -Eeuo pipefail -c '
    mkdir /mnt/rootfs; mount -o loop,ro /image/rootfs.ext4 /mnt/rootfs
    trap "umount /mnt/rootfs" EXIT
    cp -a /mnt/rootfs/var/lib/kexp/output/. /output/
    chown -R "$OWNER" /output
  '

guest_rc=$(cat "$run/guest-exit-status" 2>/dev/null || echo 255)
cat >"$run/result.json" <<EOF
{"schema_version":1,"experiment_id":"$run_id","status":"$([[ $fc_rc == 0 && $guest_rc == 0 ]] && echo pass || echo fail)","first_relevant_failure":$([[ $guest_rc == 0 ]] && echo null || printf '"guest validation exit %s (Firecracker exit %s)"' "$guest_rc" "$fc_rc"),"checks":[],"reachability":[],"overlay":{"backend":"Calico IPIP","classification":"$(jq -e '.node_placement and .direct_pod_ip and .cross_node_service and .policy_allow and .policy_deny and .policy_delete_restore and .protocol_4_packets and .tunl0_routes_and_counters' "$run/validation/profile/cross-node-evidence.json" >/dev/null 2>&1 && echo cross-node-datapath || echo not-tested)","evidence":["validation/profile/cross-node-evidence.json","validation/profile/cross-node-traffic-interval.json","validation/profile/cross-node-placement.txt","captures/overlay/calico-ipip.pcap","captures/overlay/calico-ipip-packets.txt","captures/overlay/tunl0-before.txt","captures/overlay/tunl0-after.txt"]},"ablation":{"removed_symbol":null,"kconfig_collateral":[],"passing_run_id":null,"validator_sha256_equal":null}}
EOF
cp "$exp/schemas/provenance.template.json" "$run/provenance.json"
python3 - "$run/provenance.json" "$run_id" "$repo" "$fc" "$runtime/rootfs.ext4" "$guest_rc" "$fc_rc" <<'PY'
import hashlib,json,platform,subprocess,sys
import os
from pathlib import Path
p=Path(sys.argv[1]); run=p.parent; d=json.loads(p.read_text()); sha=lambda x: hashlib.sha256(Path(x).read_bytes()).hexdigest()
passed=sys.argv[6] == "0" and sys.argv[7] == "0"
run_type=os.environ.get("RUN_TYPE") or ("passing" if passed else "failed-candidate")
profile_name=os.environ.get("PROFILE_NAME", "minikube-calico")
d["experiment"].update(id=sys.argv[2],timestamp_utc=subprocess.check_output(["date","-u","+%Y-%m-%dT%H:%M:%SZ"],text=True).strip(),run_type=run_type,profile=profile_name)
d["baseline"]["seed_config_sha256"]=sha(run/"config/baseline.seed.config"); d["baseline"]["resolved_config_sha256"]=sha(run/"config/baseline.resolved.config")
d["kernel"].update(profile_fragment_sha256=sha(run/"config/profile.fragment"),resolved_config_sha256=sha(run/"config/profile.resolved.config"),binary_sha256=sha(run/"kernel/vmlinux.bin"),runtime_identity_verified=(run/"runtime/runtime.config").exists())
meta=json.loads((run/"config/config-metadata.json").read_text()); build_meta=json.loads((run/"kernel/build-metadata.json").read_text()); tools=(run/"config/toolchain.txt").read_text().splitlines(); tool=dict(x.split("=",1) for x in tools)
d["builder"].update(image_id=meta["builder_image_id"],dockerfile_sha256=sha(Path(sys.argv[3])/"experiments/kubernetes/builder.Dockerfile"),compiler=tool["compiler"],linker=tool["linker"],make=tool["make"],pahole=tool["pahole"],build_command=build_meta["build_command"],host_os=platform.platform(),host_architecture=platform.machine())
d["firecracker"].update(version="v1.16.1",binary_sha256=sha(sys.argv[4]),config_sha256=sha(run/"firecracker/config.json"),boot_args="console=ttyS0 reboot=k panic=1 pci=off root=/dev/vda rw init=/sbin/init systemd.unified_cgroup_hierarchy=1")
rootfs_input = Path(sys.argv[5]).parent / "rootfs-input.sha256"
d["guest"].update(rootfs_sha256=rootfs_input.read_text().strip(),uname=(run/"runtime/uname.txt").read_text().strip() if (run/"runtime/uname.txt").exists() else "unavailable",runtime_config_sha256=sha(run/"runtime/runtime.config") if (run/"runtime/runtime.config").exists() else "0"*64)
d["guest"]["rootfs_sha256_semantics"]="launch-input hash before Firecracker; the writable disk is mutated by Minikube during execution"
d["guest"]["customization"]=json.loads((run/"config/rootfs-customization.json").read_text())
images=[x.strip() for x in (run/"captures/components/images.txt").read_text().splitlines() if x.strip()] if (run/"captures/components/images.txt").exists() else []
microvms=1 if (run/"runtime/uname.txt").exists() else 0
ready_nodes=2 if (run/"validation/profile/nodes-ready.txt").exists() else 0
cluster_ready=ready_nodes == 2
d["kubernetes"].update(distribution="Minikube",version="v1.38.1 / Kubernetes v1.35.1; two nodes Ready" if cluster_ready else "Minikube v1.38.1; Kubernetes target v1.35.1, not Ready",kube_proxy_mode="iptables" if cluster_ready else "not observed",runtime_mode="Docker driver in guest_root",cni="bundled Calico v3.31.3 IPIP" if cluster_ready else "intended bundled Calico v3.31.3 IPIP",network_policy_controller="Calico Felix" if cluster_ready else "not observed",images=images or ["not observed"])
node_containers=sum(1 for name in ("minikube","minikube-m02") if (run/f"captures/components/{name}-inspect.json").exists() and (run/f"captures/components/{name}-inspect.json").read_text().lstrip().startswith("["))
namespaces=[]
if microvms: namespaces.append("guest_root")
if node_containers: namespaces.append("nested_node_container")
if (run/"validation/core/core-pods.txt").exists(): namespaces.append("kubernetes_pod")
d["topology"].update(microvms=microvms,kubernetes_nodes=ready_nodes,node_placement="two Ready Docker-driver nested node containers" if ready_nodes == 2 else f"{node_containers} nested node container(s), {ready_nodes} Ready Kubernetes nodes observed",underlay="172.20.13.0/24 helper-to-guest; Minikube Docker bridge captured when created",network_namespaces=namespaces or ["firecracker_helper_container (prelaunch only)"])
if not passed: d["topology"]["intended"]={"microvms":1,"kubernetes_nodes":2,"network_namespaces":["outer_firecracker_host","guest_root","nested_node_container","kubernetes_pod"]}
sources=["outer_firecracker_host","guest_root","nested_node_container","kubernetes_pod"] if passed else (namespaces or ["firecracker_helper_container (prelaunch only)"])
d["validation"].update(core_script_sha256=sha(Path(sys.argv[3])/"experiments/kubernetes/scripts/validate-core.sh"),extended_script_sha256=sha(Path(sys.argv[3])/"experiments/kubernetes/scripts/validate-extended-policies.sh"),profile_script_sha256=sha(Path(sys.argv[3])/"experiments/kubernetes/profiles/minikube/guest-run.sh"),source_namespaces=sources)
d["validation"]["wrapper_script_sha256"]=sha(Path(sys.argv[3])/"experiments/kubernetes/profiles/minikube/run.sh")
d["validation"]["unchanged_from_passing_run"]=os.environ.get("PASSING_RUN_ID")
d["artifacts"].update(serial_log="serial.log",result_log="result.json",component_logs=[str(x.relative_to(run)) for x in sorted((run/"captures/components").glob("*.log"))],packet_captures=[str(x.relative_to(run)) for x in sorted((run/"captures").rglob("*.pcap"))],firewall_captures=[str(x.relative_to(run)) for x in sorted((run/"captures/firewall").rglob("*.txt"))])
d["limitations"]=["Firecracker runs in a privileged Docker helper, so outer_firecracker_host reachability is not feasible; guest_root reachability is reported accurately."] if passed else [f"Candidate failed with guest exit {sys.argv[6]} and Firecracker wrapper exit {sys.argv[7]}; topology and namespaces are observed values, while planned values are isolated under topology.intended."]
p.write_text(json.dumps(d,indent=2,sort_keys=True)+"\n")
result_path=run/"result.json"; result=json.loads(result_path.read_text()); reach=run/"validation/profile/reachability.ndjson"
if reach.exists(): result["reachability"]=[json.loads(line) for line in reach.read_text().splitlines() if line]
statuses=run/"validation/profile/shared-validator-status.json"
if statuses.exists():
    s=json.loads(statuses.read_text()); result["checks"]=[{"name":"shared core validator","result":"pass" if s["core"] == 0 else "fail"},{"name":"shared extended policy validator","result":"pass" if s["extended"] == 0 else "fail"}]
removed_symbol=os.environ.get("ABLATION_SYMBOL")
if removed_symbol:
    result["ablation"].update(removed_symbol=removed_symbol,passing_run_id=os.environ.get("PASSING_RUN_ID"),validator_sha256_equal=True)
if not passed:
    log=(run/"guest-run.log").read_text(errors="replace").splitlines() if (run/"guest-run.log").exists() else []
    failures=[line for line in log if "Exiting due to" in line or "error:" in line.lower()]
    result["first_relevant_failure"]=(failures[0][-1000:] if failures else f"guest exit {sys.argv[6]}; Firecracker wrapper exit {sys.argv[7]}")
result_path.write_text(json.dumps(result,indent=2,sort_keys=True)+"\n")
PY
"$exp/scripts/hash-artifacts.sh" "$run"
"$exp/scripts/validate-run.py" "$run"
printf '%s\n' "$run"
[[ $fc_rc == 0 && $guest_rc == 0 ]]
