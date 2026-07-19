# Kind v0.29.0 built-in kernel profile experiment

## Passing candidate

The first complete pass is `kind-pass-20260719T183020Z`, stored at
`/home/christian/fc-kernels-exp-results/kind/results/runs/kind-pass-20260719T183020Z`.
Its strict manifest hashes are:

| artifact | SHA-256 |
|---|---|
| `provenance.json` | `c248a0c44e4b2a41b93800f1716f94fe944b89601c2b1f41ec0d829086d3c0f3` |
| `result.json` | `808d2d331d8d83c4573c3cb168d075696a0f08358b92bdacfa61f6fac7807bda` |
| `SHA256SUMS` | `af9f4019902427989229fd003bec8076da4fae9b48b8ee79da3479b5b481682c` |

`hash-artifacts.sh`, strict `validate-run.py`, `sha256sum -c`, and a direct
comparison of the resolved and runtime configs all pass. The launch rootfs is
`a0c2e209c2d8f6d749c20e603a5810cc729b5bc2109a59bf1966932782605a99`.
The Firecracker ELF is
`270b31264aa5b3da9ec30c996d7d0e0a0be5c88402b5d3ef6ffa6724ea3ba6da`
(55,981,888 bytes; deterministic gzip proxy 14,677,946 bytes). The resolved
and runtime config SHA-256 is
`b903e4392e3689051a5c6c35f7f7ffc9f6a26dcf7deef98d8636895055eea0db`.
Runtime evidence proves byte equality, `CONFIG_MODULES=n`, no loaded modules,
and no module files.

The bound validator hashes are:

| validator | SHA-256 |
|---|---|
| profile | `a47318b36455782c8d5c135a0930368f6cd0bcd72ef251182aa787e494ec9fd0` |
| core | `1c7e22a4ac7085927d18ae55eb806c6c9f455d696e5e88c0e980e31fe16ce80c` |
| extended | `4107023c66e70527186efe24eb433f404cda9b5050928d6f949f195a0e44d7e1` |

## Observed functional evidence

- Kind v0.29.0 ran Kubernetes v1.33.1 on two Ready nodes under rootless
  Podman 4.3.1 with cgroup v2, netavark, and the vfs storage driver.
- The node reference and observed digest were
  `kindest/node:v1.33.1@sha256:050072256b9a903bd914c0b2866828150cb229cea0efe5892e2b644d5dd3b34f`.
  The default kindnet runtime tag was
  `docker.io/kindest/kindnetd:v20250512-df8de77b`, runtime image-ID prefix
  `409467f978b4a`, with independently resolved linux/amd64 registry digest
  `sha256:07a4b3fe0077a0ae606cc0a200fc25a28fa64dcc30b8d311b461089969449f9a`.
- System, kindnet, kube-proxy, and workload readiness passed. The unchanged
  core validator observed exactly three ready endpoints, all three backend
  identities over 90 new connections, selected ingress allow, unselected
  deny, and restoration after deletion.
- Every unchanged extended case passed separately: named destination port,
  IPv4 ingress `ipBlock`, selector egress, IPv4 egress `ipBlock`, namespace
  selector, and combined namespace plus pod selectors.
- Captures contain kube-proxy's generated `-m statistic` rules and kindnet's
  `table inet kindnet-network-policies`, queue 101 bypass expressions, and
  healthy NFQUEUE listener state. `STATISTIC` is attributed only to
  kube-proxy iptables mode.
- NodePort passed from `rootless_runtime`, `guest_root`, `kubernetes_pod`,
  `nested_node_container`, and `firecracker_launcher_namespace`.
  LoadBalancer passed from `rootless_runtime` through cloud-provider-kind
  v0.11.1. The Fedora `outer_firecracker_host` had no route into the launcher
  namespace and is accurately recorded as not tested, not as host reachability.

## Cross-node evidence is direct routing, not an overlay

The server was pinned to the worker and both clients to the taint-tolerating
control-plane. Direct pod-IP, Service, healthy policy allow/deny, and policy
deletion all passed across nodes. Route and interface captures show no VXLAN,
Geneve, or IPIP tunnel device. During 20 controlled new direct requests, the
worker `eth0` counters increased from 19,429 to 19,553 received packets and
6,550 to 6,632 transmitted packets. The classification is therefore a
cross-node direct-routed veth/bridge datapath, not encapsulation. A tunnel
device was never used as a proxy for packet evidence.

## Controller failure and fail-open scope

Healthy-controller policy first denied the unselected client. With kubelet
stopped to prevent restart, kindnetd was sent `SIGKILL` on both nodes. Both
controller-down `/proc/net/netfilter/nfnetlink_queue` captures are empty,
proving no queue listener, while both nft captures retain `queue flags bypass
to 101`. A new connection that had been denied was then allowed through a
below-kubelet `crictl exec` probe. Restarting kubelet/controller restored
denial, and deleting the policy restored access.

This observation is limited to the runtime no-listener path for packets that
reach surviving bypass queue expressions. It does not claim that arbitrary
logic failures in a live controller fail open. The source-inferred parse-error,
queue-full, construction-failure, and asynchronous-run behavior is kept
separate in `SOURCE_TRACE.md`.

## Config closure and pending independent ablations

The direct requests are `NETFILTER_XT_MATCH_STATISTIC`,
`NETFILTER_NETLINK_QUEUE`, and `NF_TABLES_INET`. `NFT_QUEUE` and
`NFT_REJECT_INET` are closure, not direct requests. In particular, seed
`CONFIG_NFT_QUEUE=y` is absent from normalized baseline and becomes effective
only when `NETFILTER_NETLINK_QUEUE` is enabled. `NFT_REJECT_INET` becomes
effective because `NF_TABLES_INET` is enabled and `NFT_REJECT=y` already.

The immutable full-fragment SHA-256 is
`613b3f73032dcd5983a88ccf9d40b10d1447bed6a55c08130b85fbea0b44883b`.
Generated full-minus-one fragments are:

| removed direct request | fragment SHA-256 | resolved collateral |
|---|---|---|
| `STATISTIC` | `72d216a25a366d1e88a1c2f5a106aadc2c38d8764a83db6920676c07d5c76074` | `NFT_QUEUE=y`, `NFT_REJECT_INET=y` remain |
| `NETFILTER_NETLINK_QUEUE` | `69c1f46c8256d0f885971ff122a91c91d50e770790a5757422d80651e0243348` | `NFT_QUEUE` becomes absent; `NFT_REJECT_INET=y` remains |
| `NF_TABLES_INET` | `d4d21c0b44b9fda5b54d5f4eb1a1ac1449328932349a4438f52e1685e1a54124` | `NFT_REJECT_INET` becomes absent; `NFT_QUEUE=y` remains |

Their config evidence is under
`/home/christian/fc-kernels-exp-results/kind/ablations/configs/`. The
identically built kernels are:

| removed direct request | resolved config SHA-256 | kernel SHA-256 | ELF bytes | gzip proxy bytes |
|---|---|---|---:|---:|
| `STATISTIC` | `3607fab39509fc39422e827f422e736b970e2b121742946e4d45eefdc5f3b927` | `86ea858532d9bc2b84fe7b0b25fdab7ed06d5e60763222d5f82220b1960ecf9d` | 55,980,720 | 14,681,409 |
| `NETFILTER_NETLINK_QUEUE` | `00c56e23146bd34482b9f0500adc5458be4421fe4aab7fb726433ca803ba5b26` | `412c655593b3705ae9944a54efab4f1d0ca4dc745e01707c43d7436258d8602a` | 55,968,152 | 14,666,413 |
| `NF_TABLES_INET` | `d65c253533bbc9af4ef3e0cea75cae86cd402bd99e3ed2d4d4323c1cfdcbd1f6` | `61de9f9096865c3539804937767ab935dd741a23a1620c0cf23c497ac6774b67` | 55,975,944 | 14,677,056 |

Build metadata, section reports, binaries, and hashes are under
`/home/christian/fc-kernels-exp-results/kind/ablations/builds/`. Runtime
ablations remain blocked by the explicit resource gate. No closure symbol will
be mislabeled as a direct ablation. The shared STATISTIC-only kernel is
basic-Service/footprint evidence, not any of these full-minus-one Kind
ablations.

## Footprint and attack-surface status

The identically built shared normalized baseline is
`8262a650ada0256021da68c0a149f8192a9fbd355878a09d2695e20fda73d23e`
(55,961,032 bytes; gzip proxy 14,661,435 bytes). The passing profile adds
20,856 ELF bytes and 16,511 gzip-proxy bytes; section reports are preserved.
One fresh passing sample measured 2.09 seconds to userspace, 90.00 seconds to
cluster Ready, and `MemAvailable` of 5,818,056 KiB before Kubernetes and
5,128,496 KiB at Ready. It is explicitly only sample 1 of the required 3 and
is not yet a variance claim.

The profile makes NFQUEUE userspace packet delivery, nftables inet/queue
expressions, and the xtables statistic match reachable to privileged guest
network configuration. NFQUEUE additionally exposes selected packet headers
to kindnetd userspace. These notes do not declare the facilities categorically
safe or unsafe. `CONFIG_MODULES=n` prevents expanding the reachable kernel
surface by loading modules at runtime.

## Failed and blocked evidence

All failed candidates remain semantically `fail`, strictly hashed, and locally
preserved. The initial wrapper-regex candidate is not reinterpreted as a pass:

| run ID | first profile-owned failure |
|---|---|
| `kind-pass-20260719T172520Z` | nft queue assertion expected a different textual nft syntax |
| `kind-pass-20260719T173326Z` | pinned control-plane clients lacked the control-plane taint toleration |
| `kind-pass-20260719T175400Z` | pinned node image did not contain `tcpdump` |
| `kind-pass-20260719T180237Z` | controller-down probe incorrectly depended on stopped kubelet |
| `kind-pass-20260719T180919Z` | `crictl --name` matched container rather than pod name |

Two more fresh passing footprint samples and the three independent ablation
runtimes are blocked pending explicit deletion/compression approval. Existing
run disks have not been deleted.
