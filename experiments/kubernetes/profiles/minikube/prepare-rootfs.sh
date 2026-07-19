#!/usr/bin/env bash
set -Eeuo pipefail

repo=$(git -C "$(dirname -- "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)
profile=$repo/experiments/kubernetes/profiles/minikube
builds=$repo/builds/minikube
base=$builds/rootfs-base.ext4
minikube=$builds/downloads/minikube-linux-amd64
output=${1:-$builds/rootfs-minikube.ext4}
output=$(realpath -m -- "$output")

[[ -f $base && -f $minikube ]] || {
  echo "error: expected $base and $minikube" >&2
  exit 1
}
[[ ! -e $output ]] || { echo "error: refusing to replace $output" >&2; exit 1; }
[[ $(sha256sum "$minikube" | awk '{print $1}') == 099477eaf248bcb5bcea8ce78a2898e93ac01461c35189da1848c3de82ecd22e ]] || {
  echo "error: minikube v1.38.1 checksum mismatch" >&2
  exit 1
}
mkdir -p "$(dirname -- "$output")"
cp --reflink=always -- "$base" "$output"

helper=debian:bookworm-slim
docker image inspect "$helper" >/dev/null
docker run --rm --privileged --security-opt label=disable \
  -v "$output:/image/rootfs.ext4" \
  -v "$minikube:/input/minikube:ro" \
  -v "$profile/guest-run.sh:/input/guest-run:ro" \
  -v "$repo/experiments/kubernetes:/input/experiment:ro" \
  "$helper" bash -Eeuo pipefail -c '
    mkdir /mnt/rootfs
    mount -o loop /image/rootfs.ext4 /mnt/rootfs
    trap "umount /mnt/rootfs" EXIT
    install -m 0755 /input/minikube /mnt/rootfs/usr/local/bin/minikube
    install -m 0755 /input/guest-run /mnt/rootfs/usr/local/sbin/kexp-minikube-guest-run
    mkdir -p /mnt/rootfs/opt/kernel-experiment
    cp -a /input/experiment/scripts /input/experiment/workloads /mnt/rootfs/opt/kernel-experiment/
    cat >/mnt/rootfs/etc/systemd/system/kexp-minikube.service <<EOF
[Unit]
Description=One-shot Minikube/Calico kernel experiment
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/kexp-minikube-guest-run
StandardOutput=journal+console
StandardError=journal+console
[Install]
WantedBy=multi-user.target
EOF
    cat >/mnt/rootfs/etc/systemd/network/10-eth0.network <<EOF
[Match]
Name=eth0
[Network]
Address=172.20.13.2/24
Gateway=172.20.13.1
DNS=1.1.1.1
DNS=8.8.8.8
EOF
    printf "kexp-minikube\n" >/mnt/rootfs/etc/hostname
    printf "127.0.0.1 localhost\n127.0.1.1 kexp-minikube\n" >/mnt/rootfs/etc/hosts
    # The fixture uses a systemd-resolved runtime symlink, which is dangling
    # while the filesystem is mounted offline.  Give apt the helper resolver,
    # then restore the guest systemd-resolved arrangement.
    rm -f /mnt/rootfs/etc/resolv.conf
    cat /etc/resolv.conf >/mnt/rootfs/etc/resolv.conf
    chroot /mnt/rootfs sh -c "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends jq ipset tcpdump sudo && command -v nsenter && rm -rf /var/lib/apt/lists/*"
    rm -f /mnt/rootfs/etc/resolv.conf
    ln -s /run/systemd/resolve/stub-resolv.conf /mnt/rootfs/etc/resolv.conf
    chroot /mnt/rootfs systemctl enable kexp-minikube.service
  '
sync
helper_id=$(docker image inspect "$helper" --format '{{.Id}}')
helper_digest=$(docker image inspect "$helper" --format '{{index .RepoDigests 0}}')
packages=$(docker run --rm --privileged --security-opt label=disable \
  -v "$output:/image/rootfs.ext4:ro" "$helper" bash -Eeuo pipefail -c '
    mkdir /mnt/rootfs
    mount -o loop,ro,noload /image/rootfs.ext4 /mnt/rootfs
    trap "umount /mnt/rootfs" EXIT
    chroot /mnt/rootfs dpkg-query -W -f="\${Package}=\${Version}\n" jq ipset tcpdump sudo util-linux
  ')
jq -n \
  --arg helper_image_requested "$helper" \
  --arg helper_image_id "$helper_id" \
  --arg helper_image_digest "$helper_digest" \
  --arg fixture_path "$base" \
  --arg fixture_sha256 "13f6623b7794b5324d0203366178096666559a8f2399a2f65448700210fa6404" \
  --arg minikube_sha256 "$(sha256sum "$minikube" | awk '{print $1}')" \
  --arg preparation_script_sha256 "$(sha256sum "$0" | awk '{print $1}')" \
  --arg packages "$packages" \
  '{helper_image_requested:$helper_image_requested,helper_image_id:$helper_image_id,helper_image_digest:$helper_image_digest,fixture_path:$fixture_path,fixture_sha256:$fixture_sha256,minikube_sha256:$minikube_sha256,preparation_script_sha256:$preparation_script_sha256,installed_packages:($packages|split("\n")|map(select(length>0)))}' \
  >"$builds/rootfs-customization.json"
printf '%s\n' "$output"
