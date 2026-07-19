# K3s Firecracker adapter

This adapter runs one Firecracker VM and one **rootless** K3s
`v1.36.2+k3s1` server. K3s documents multiple rootless processes and
multi-node rootless clusters as unsupported. Consequently both VXLAN and
wireguard-native are classified only as **initialization-only**; these scripts
never make a cross-node datapath claim.

Prerequisites are the paths bound in `run.sh`, Docker for rootfs customization,
`slirp4netns`, unprivileged user namespaces, writable `/dev/kvm`, and a built kernel/config
artifact. No source rootfs is modified. Each run uses `cp --reflink=always`,
records hashes of source and copy, and holds
`/tmp/fc-kernels-exp-runtime.lock` throughout runtime activity. The privileged
Docker helper only customizes that copy. Apt installs from the image's Debian
Bookworm repositories and records exact package versions inside the image and
the preparation metadata points to that record.

The Firecracker launcher itself runs in an unprivileged user/network namespace.
`slirp4netns` supplies outbound connectivity and the adapter routes the reserved
guest subnet through it; no host routes, TAP devices, or firewall rules are
created outside that namespace.

```bash
experiments/kubernetes/k3s/run.sh RUN_ID vxlan CONFIG_DIR VMLINUX \
  /home/christian/github.com/e2b-dev/fc-kernels/builds/kind/rootfs.ext4
experiments/kubernetes/k3s/run.sh RUN_ID wireguard-native CONFIG_DIR VMLINUX \
  /home/christian/github.com/e2b-dev/fc-kernels/builds/kind/rootfs.ext4
```

The wrapper retains and hashes failed runs. It uses the reserved
`172.20.12.0/24` allocation and `kexpk30`; `kexpk31` remains recorded as
reserved. Shared validators and runtime verification are copied unchanged into
the guest and invoked directly.

Generate one-symbol ablation seeds from a passing resolved config with:

```bash
experiments/kubernetes/k3s/generate-ablation.sh vxlan PASSING_CONFIG OUT_DIR
```

Each output is only a seed. Run kernel `olddefconfig`, preserve the resulting
collateral diff, build, and execute it as a distinct immutable run. The NFLOG
seed changes only `CONFIG_NETFILTER_XT_TARGET_NFLOG`; it intentionally leaves
`CONFIG_NETFILTER_NETLINK_LOG` untouched.
