#!/usr/bin/env bash
set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
experiment_dir=$(cd -- "$script_dir/.." && pwd)
repo_dir=$(git -C "$experiment_dir" rev-parse --show-toplevel)
# shellcheck source=../experiment.env
source "$experiment_dir/experiment.env"

usage() {
  echo "usage: $0 <run-directory> <rootfs> <kernel> <firecracker> <ssh-key>" >&2
  exit 2
}
[[ $# == 5 ]] || usage
run=$(realpath -- "$1")
rootfs=$(realpath -- "$2")
kernel=$(realpath -- "$3")
firecracker=$(realpath -- "$4")
ssh_key=$(realpath -- "$5")
runtime_image=${KIND_RUNTIME_IMAGE:-kexp-kind-runtime:bookworm}

for path in "$rootfs" "$kernel" "$firecracker" "$ssh_key" \
  "$run/firecracker/config.json" "$run/config/profile.resolved.config"; do
  [[ -f $path ]] || { echo "error: missing required artifact: $path" >&2; exit 1; }
done
docker image inspect "$runtime_image" >/dev/null
cp "$script_dir/validate-profile.sh" "$run/validation/profile/validator.sh"
cp "$script_dir/cross-node.yaml" "$run/validation/profile/cross-node.fixture.yaml"

flock "$RUNTIME_LOCK" docker run --rm --name kexp-kind-profile-run \
  --privileged --security-opt seccomp=unconfined --security-opt label=disable --device /dev/kvm \
  -v "$kernel:/vm/vmlinux.bin:ro" -v "$rootfs:/vm/rootfs.ext4" \
  -v "$firecracker:/usr/local/bin/firecracker:ro" \
  -v "$run/firecracker/config.json:/vm/config.json:ro" -v "$run:/run-artifacts" \
  -v "$ssh_key:/ssh/id_ed25519:ro" -v "$repo_dir:/repo:ro" \
  "$runtime_image" bash -Eeuo pipefail -c '
    fc_pid=
    cleanup() {
      [[ -z ${fc_pid:-} ]] || { kill "$fc_pid" 2>/dev/null || true; wait "$fc_pid" 2>/dev/null || true; }
      chown -R 1000:1000 /run-artifacts
    }
    trap cleanup EXIT
    ip tuntap add dev kexpki0 mode tap
    ip addr add 172.20.11.1/24 dev kexpki0
    ip link set kexpki0 up
    echo 1 >/proc/sys/net/ipv4/ip_forward
    nft add table ip kexp_kind_nat
    nft "add chain ip kexp_kind_nat postrouting { type nat hook postrouting priority srcnat; policy accept; }"
    nft "add chain ip kexp_kind_nat forward { type filter hook forward priority filter; policy accept; }"
    nft add rule ip kexp_kind_nat postrouting oifname eth0 ip saddr 172.20.11.0/24 masquerade
    nft list ruleset >/run-artifacts/captures/firewall/firecracker-launcher-namespace-nft.txt
    ip -details addr >/run-artifacts/runtime/firecracker-launcher-addresses.txt
    ip route >/run-artifacts/runtime/firecracker-launcher-routes.txt
    printf "firecracker_start_monotonic_seconds,%s\n" "$(cut -d" " -f1 /proc/uptime)" \
      > /run-artifacts/measurements/timestamps.csv
    firecracker --no-api --config-file /vm/config.json </dev/null \
      >/run-artifacts/serial.log 2>&1 &
    fc_pid=$!
    for _ in $(seq 1 120); do
      if nc -z -w1 172.20.11.2 22; then break; fi
      kill -0 "$fc_pid"
      sleep 1
    done
    cut -d" " -f1 /proc/uptime | sed "s/^/userspace_ready_monotonic_seconds,/" \
      >>/run-artifacts/measurements/timestamps.csv
    opts=(-i /ssh/id_ed25519 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ServerAliveInterval=30)
    ssh "${opts[@]}" root@172.20.11.2 \
      "mkdir -p /home/kind/run /home/kind/experiment; chown -R kind:kind /home/kind/run /home/kind/experiment; awk \"/MemAvailable/ {print}\" /proc/meminfo" \
      | tee /run-artifacts/measurements/memory-before-kubernetes.txt
    scp "${opts[@]}" -r /repo/experiments/kubernetes/* kind@172.20.11.2:/home/kind/experiment/
    scp "${opts[@]}" /run-artifacts/config/profile.resolved.config root@172.20.11.2:/root/profile.resolved.config
    ssh "${opts[@]}" root@172.20.11.2 \
      "/home/kind/experiment/scripts/verify-runtime-kernel.sh /root/profile.resolved.config /root/runtime-identity"
    scp "${opts[@]}" -r root@172.20.11.2:/root/runtime-identity/* /run-artifacts/runtime/
    ssh "${opts[@]}" root@172.20.11.2 \
      "uname -a; cat /proc/version; cat /proc/cmdline; cat /etc/os-release; podman --version" \
      >/run-artifacts/runtime/guest-identity.txt
    ssh "${opts[@]}" kind@172.20.11.2 \
      "systemd-run --scope --user -p Delegate=yes env KIND_EXPERIMENTAL_PROVIDER=podman kind create cluster --config /home/kind/experiment/kind/cluster.yaml --image kindest/node:v1.33.1@sha256:050072256b9a903bd914c0b2866828150cb229cea0efe5892e2b644d5dd3b34f --wait 10m" \
      | tee /run-artifacts/runtime/kind-create.log
    ssh "${opts[@]}" kind@172.20.11.2 \
      "KUBECONFIG=/home/kind/.kube/config kubectl wait --for=condition=Ready node --all --timeout=10m"
    cut -d" " -f1 /proc/uptime | sed "s/^/cluster_ready_monotonic_seconds,/" \
      >>/run-artifacts/measurements/timestamps.csv
    ssh "${opts[@]}" root@172.20.11.2 "awk \"/MemAvailable/ {print}\" /proc/meminfo" \
      | tee /run-artifacts/measurements/memory-cluster-ready.txt
    set +e
    ssh "${opts[@]}" kind@172.20.11.2 \
      "KUBECONFIG=/home/kind/.kube/config /home/kind/experiment/kind/validate-profile.sh --log-dir /home/kind/run/validation/profile -- kubectl" \
      | tee /run-artifacts/validation/profile/remote-console.log
    profile_rc=${PIPESTATUS[0]}
    set -e
    scp "${opts[@]}" -r kind@172.20.11.2:/home/kind/run/* /run-artifacts/ || true
    ssh "${opts[@]}" kind@172.20.11.2 \
      "KIND_EXPERIMENTAL_PROVIDER=podman KUBECONFIG=/home/kind/.kube/config kind export logs /home/kind/kind-export --name kexp-kind-profile >/dev/null 2>&1 || true"
    scp "${opts[@]}" -r kind@172.20.11.2:/home/kind/kind-export \
      /run-artifacts/captures/components/ || true
    ssh "${opts[@]}" root@172.20.11.2 \
      "curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:30080/" \
      >/run-artifacts/validation/profile/nodeport-guest-root.txt || true
    if curl -fsS --connect-timeout 2 --max-time 5 http://172.20.11.2:30080/ \
      >/run-artifacts/validation/profile/nodeport-launcher.txt; then
      launcher_result=pass
    else
      launcher_result=fail
    fi
    jq -cn --arg source_namespace firecracker_launcher_namespace \
      --arg destination_address 172.20.11.2:30080 --arg adapter rootlessport \
      --arg result "$launcher_result" --arg evidence validation/profile/nodeport-launcher.txt \
      "{\$source_namespace,\$destination_address,\$adapter,\$result,\$evidence}" \
      >>/run-artifacts/validation/profile/reachability.jsonl
    if test -s /run-artifacts/validation/profile/nodeport-guest-root.txt; then guest_result=pass; else guest_result=fail; fi
    jq -cn --arg source_namespace guest_root --arg destination_address 127.0.0.1:30080 \
      --arg adapter rootlessport --arg result "$guest_result" \
      --arg evidence validation/profile/nodeport-guest-root.txt \
      "{\$source_namespace,\$destination_address,\$adapter,\$result,\$evidence}" \
      >>/run-artifacts/validation/profile/reachability.jsonl
    exit "$profile_rc"
  '
