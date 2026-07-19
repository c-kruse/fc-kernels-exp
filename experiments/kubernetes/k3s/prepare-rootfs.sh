#!/usr/bin/env bash
set -Eeuo pipefail

usage() { echo "usage: $0 <reflink-rootfs-copy> <k3s-binary> <ssh-public-key> <resolved-config> <metadata-json>" >&2; exit 2; }
[[ $# == 5 ]] || usage
image=$(realpath -- "$1"); k3s=$(realpath -- "$2"); pub=$(realpath -- "$3"); config=$(realpath -- "$4"); metadata=$5
[[ -f $image && -f $k3s && -f $pub && -f $config ]] || usage
expected=65a55ec56c24eab44383086166ec620a491952b7e23941a49ddca6e8a4c4b4de
[[ $(sha256sum "$k3s" | cut -d' ' -f1) == "$expected" ]] || { echo "error: unexpected K3s binary hash" >&2; exit 1; }
exp=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
image_dir=$(dirname "$image"); image_base=$(basename "$image")
metadata=$(realpath -m -- "$metadata"); mkdir -p "$(dirname "$metadata")"
helper_image=debian:bookworm-slim@sha256:63a496b5d3b99214b39f5ed70eb71a61e590a77979c79cbee4faf991f8c0783e
docker image inspect "$helper_image" >/dev/null 2>&1 || docker pull "$helper_image" >/dev/null
helper_image_id=$(docker image inspect "$helper_image" --format '{{.Id}}')

# The source fixture is never mounted: the caller supplies its per-run reflink.
docker run --rm --privileged --security-opt label=disable \
  -v "$image_dir:/image" -v "$k3s:/inputs/k3s:ro" -v "$pub:/inputs/key.pub:ro" -v "$config:/inputs/profile.resolved.config:ro" \
  -v "$exp:/inputs/experiment:ro" "$helper_image" bash -Eeuo pipefail -c '
img=/image/'"$image_base"'; m=$(mktemp -d); trap "umount $m 2>/dev/null || true; rmdir $m" EXIT
mount -o loop "$img" "$m"
mount --bind /dev "$m/dev"; mount -t proc proc "$m/proc"; mount -t sysfs sys "$m/sys"
trap "umount -R $m/dev $m/proc $m/sys 2>/dev/null || true; umount $m 2>/dev/null || true; rmdir $m" EXIT
rm -f "$m/etc/resolv.conf"
cp /etc/resolv.conf "$m/etc/resolv.conf"
chroot "$m" apt-get update
DEBIAN_FRONTEND=noninteractive chroot "$m" apt-get install -y --no-install-recommends \
  openssh-server rootlesskit slirp4netns uidmap dbus-user-session fuse-overlayfs \
  iproute2 iptables nftables ipset wireguard-tools curl ca-certificates python3 procps util-linux
# The fixture may carry numeric ownership that is meaningful only in its
# original image. OpenSSH rejects included client configuration unless every
# path is root-owned and non-writable by group/other.
chown 0:0 "$m/etc/ssh" "$m/etc/ssh/ssh_config" "$m/etc/ssh/ssh_config.d"
find "$m/etc/ssh/ssh_config.d" -type f -exec chown 0:0 {} + -exec chmod 0644 {} +
chmod 0755 "$m/etc/ssh" "$m/etc/ssh/ssh_config.d"; chmod 0644 "$m/etc/ssh/ssh_config"
chroot "$m" useradd -m -u 1000 -s /bin/bash k3s
echo k3s:100000:65536 >>"$m/etc/subuid"; echo k3s:100000:65536 >>"$m/etc/subgid"
mkdir -p "$m/home/k3s/.ssh" "$m/opt/kernel-exp/config"; cat /inputs/key.pub >"$m/home/k3s/.ssh/authorized_keys"
cp /inputs/k3s "$m/usr/local/bin/k3s"; cp -a /inputs/experiment/scripts /inputs/experiment/workloads /inputs/experiment/k3s "$m/opt/kernel-exp/"
cp /inputs/profile.resolved.config "$m/opt/kernel-exp/config/"
chmod 700 "$m/home/k3s/.ssh"; chmod 600 "$m/home/k3s/.ssh/authorized_keys"; chmod 755 "$m/usr/local/bin/k3s"
chmod 755 "$m/opt/kernel-exp/k3s/guest-run.sh" "$m/opt/kernel-exp/scripts/"*.sh
chown -R 1000:1000 "$m/home/k3s"
mkdir -p "$m/etc/systemd/system/user@1000.service.d" "$m/var/lib/systemd/linger"
touch "$m/var/lib/systemd/linger/k3s"
cat >"$m/etc/systemd/system/user@1000.service.d/delegate.conf" <<EOF
[Service]
Delegate=yes
EOF
cat >"$m/etc/sysctl.d/90-k3s-rootless.conf" <<EOF
net.ipv4.ip_forward=1
EOF
mkdir -p "$m/etc/systemd/network"; cat >"$m/etc/systemd/network/10-eth0.network" <<EOF
[Match]
Name=eth0
[Network]
Address=172.20.12.2/24
Gateway=172.20.12.1
DNS=1.1.1.1
DNS=8.8.8.8
EOF
chroot "$m" systemctl enable ssh systemd-networkd
chroot "$m" dpkg-query -W -f="\${Package}\t\${Version}\n" >"/image/rootfs-preparation-packages.tsv"
sync
'
python3 - "$metadata" "$image" "$k3s" "$helper_image" "$helper_image_id" <<'PY'
import hashlib,json,sys
def h(path):
    digest=hashlib.sha256()
    with open(path,'rb') as stream:
        for chunk in iter(lambda: stream.read(1024*1024), b''): digest.update(chunk)
    return digest.hexdigest()
json.dump({"rootfs_copy_sha256_after_prepare":h(sys.argv[2]),"k3s_sha256":h(sys.argv[3]),
 "dependency_versions_artifact":"runtime/rootfs-preparation-packages.tsv",
 "customization_image":sys.argv[4],"customization_image_id":sys.argv[5],
 "apt_source":"Debian Bookworm configured repositories; repository snapshots are not content-addressed, so the exact installed package list is authoritative and rebuild availability is not guaranteed"},open(sys.argv[1],'w'),indent=2,sort_keys=True)
open(sys.argv[1],'a').write('\n')
PY
