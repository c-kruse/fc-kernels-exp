# K3s Firecracker adapter

This adapter runs one Firecracker VM and one **rootless** K3s
`v1.36.2+k3s1` server. K3s documents multiple rootless processes and
multi-node rootless clusters as unsupported. Consequently both VXLAN and
wireguard-native are classified only as **initialization-only**; these scripts
never make a cross-node datapath claim.

Prerequisites are the paths bound in `run.sh`, Docker for rootfs customization,
`slirp4netns`, unprivileged user namespaces, writable `/dev/kvm`, and built
kernel/config artifact directories. No source rootfs is modified. Each run uses
`cp --reflink=auto --sparse=always`: local filesystems may share reflinked
blocks, while filesystems such as NFS receive a sparse independent copy. The
copy command and destination filesystem are recorded without asserting that
physical sharing occurred. Each run records hashes of source and copy and holds
`/tmp/fc-kernels-exp-runtime.lock` throughout runtime activity. The privileged
Docker helper only customizes that copy. Apt installs from the image's Debian
Bookworm repositories and records exact package versions inside the image and
the preparation metadata points to that record.

The Firecracker launcher itself runs in an unprivileged user/network namespace,
recorded as `firecracker_launcher_namespace`, not as the Fedora
`outer_firecracker_host`.
`slirp4netns` supplies outbound connectivity and the adapter routes the reserved
guest subnet through it; no host routes, TAP devices, or firewall rules are
created outside that namespace. Because no inbound port is forwarded, the real
outer-host NodePort/LoadBalancer path is explicitly recorded as not reachable,
not inferred from a guest or launcher-namespace probe. The SSH guest runner is
an unprivileged UID in the `guest_root` network namespace; its process identity
does not make that network namespace `rootless_runtime`.

```bash
experiments/kubernetes/k3s/run.sh RUN_ID vxlan CONFIG_DIR KERNEL_DIR \
  /home/christian/github.com/e2b-dev/fc-kernels/builds/kind/rootfs.ext4
experiments/kubernetes/k3s/run.sh RUN_ID wireguard-native CONFIG_DIR KERNEL_DIR \
  /home/christian/github.com/e2b-dev/fc-kernels/builds/kind/rootfs.ext4
```

The wrapper retains and hashes failed runs. It uses the reserved
`172.20.12.0/24` allocation and `kexpk30`; `kexpk31` remains recorded as
reserved. Shared validators and runtime verification are copied unchanged into
the guest and invoked directly.

Generate and resolve one-symbol ablation fragments independently from the
immutable baseline seed with:

```bash
experiments/kubernetes/k3s/generate-ablation.sh vxlan \
  /dev/shm/fc-kernels-exp-linux-f25518b8776e OUT_DIR
```

Each output contains its own fragment, merged seed, `olddefconfig` result,
semantic delta against the normalized baseline, and fragment delta against the
passing profile. In particular, omitting the direct NFLOG assignment records
the revealed `CONFIG_NETFILTER_NETLINK_LOG` collateral instead of pinning a
value inherited from the passing resolved config. Build and execute each as a
distinct immutable run.
