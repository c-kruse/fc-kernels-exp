# Built-in Linux kernel facilities for lightweight Kubernetes in Firecracker

## Executive summary

This experiment starts from E2B's immutable x86_64 Linux 6.1.158 config,
normalizes it with `olddefconfig`, keeps `CONFIG_MODULES=n`, and tests
distribution-specific built-in additions inside Firecracker. The evidence at
this checkpoint supports one narrow default change and three opt-in
compatibility candidates, but it does **not** support calling any complete
distribution profile globally minimal yet.

The smallest independently measured default improvement is:

```text
CONFIG_NETFILTER_XT_MATCH_STATISTIC=y
```

Kube-proxy's iptables proxier emits probabilistic `-m statistic` rules for
non-final Service endpoints. The same facility was observed in passing Kind
and Minikube clusters. An exact full-Minukube-profile-minus-STATISTIC ablation
runtime-verified `CONFIG_MODULES=n`, reached two Ready nodes, then captured
kube-proxy's `iptables-restore` rejection and failed the unchanged first
ClusterIP request. The normalized baseline-to-STATISTIC-only build delta is
+1,176 stripped ELF bytes; the deterministic gzip proxy changed by -640 bytes,
which is treated as compression noise rather than shrinkage.

Three broader profiles have complete functional passes:

- **Kind v0.29.0/default kindnet:** one Firecracker VM, rootless Podman, two
  Kind nodes, complete core and extended policy validation, direct-routed
  cross-node traffic, and a bounded NFQUEUE no-listener fail-open test. Its
  three direct requests have built full-minus-one kernels, but their runtime
  ablations and two additional timing samples remain pending.
- **Minikube v1.38.1/bundled Calico v3.31.3:** one Firecracker VM, two nested
  Docker nodes, complete core and extended policy validation, NodePort and
  LoadBalancer validation, real protocol-4 cross-node IPIP traffic, and three
  passing timing/memory samples. STATISTIC and conditional HASH_IPPORT have
  independent negative runtime evidence. Six other direct-symbol runtime
  ablations remain pending.
- **K3s v1.36.2+k3s1/Flannel VXLAN:** one Firecracker VM, one rootless K3s
  node, complete core and extended policy validation, and NodePort and
  LoadBalancer checks from the namespaces where the adapter exposes them. The
  strict pass verifies exact runtime config identity and deterministic cgroup,
  resolver, image-platform, and runtime-namespace preconditions. Official K3s
  rootless constraints limit this topology to one node, so VXLAN evidence is
  initialization-only, never cross-node packet evidence. WireGuard and every
  direct-symbol ablation remain untested.

## Immutable baseline and terminology

| Input | Immutable identity |
|---|---|
| Config repository commit | `73169668f5d988f55c86ba8f3c2a0e3a7ef0500a` |
| Config path | `configs/x86_64/6.1.158.config` |
| Baseline seed SHA-256 | `77ee21da28aa02b21a8df6134623686409236829dfa3328a1d447de4bdffd370` |
| Normalized baseline SHA-256 | `cf9783393cb375e85003890927f3dde8b0d8cc6e5eb0c3d9b734a30d259772da` |
| Linux source commit | `f25518b8776ed1c6cb9b599f2d425d94b2996a49` |
| Upstream Git tree | `d01e8ad837ee0f3d3b5f83bab181cac922dacdf0` |
| Downstream patch SHA-256 | `a817adea1cfbcb4984a73ddacaf947cf7323edf66130384d092b4b49eda01b51` |
| Builder image | `sha256:3f68d5f534066e9a3780ea9b0d425c2f8145a39c7a608a1316be46a1d63a877a` |
| Build command | `make -s -C /src O=/work ARCH=x86_64 -j8 vmlinux` |
| Firecracker | v1.16.1, `2fd0171309af7e24cf8dafc8a6f921c1434c49b5f9349bb996b7ed0a4deb8aa7` |

The prepared source identity is the upstream commit/tree plus the downstream
patch hash. The tree ID is not mislabeled as a patched-content digest.

The baseline seed is always extracted from the full commit:

```bash
git show 73169668f5d988f55c86ba8f3c2a0e3a7ef0500a:configs/x86_64/6.1.158.config
```

The experiment preserves separate baseline seed, normalized baseline,
profile fragment, merged profile seed, profile-resolved config, requested seed
delta, effective resolved delta, and Kconfig closure. In particular, seed
`CONFIG_NFT_QUEUE=y` is ineffective in the normalized baseline and becomes
effective in the Kind profile only after its dependency is enabled.

Every substantive pass and ablation verifies `/proc/config.gz` against the
bound resolved config. A pass requires `CONFIG_MODULES=n`, no `=m` values, no
loaded modules, and no module files.

## Requested built-in profiles

These are candidate compatibility fragments, not assertions that every line
is independently minimal.

### Shared kube-proxy iptables support

```text
CONFIG_NETFILTER_XT_MATCH_STATISTIC=y
```

This belongs to kube-proxy, not Kind, Flannel, Calico, or a distribution.

### Kind v0.29.0 default kindnet

```text
CONFIG_NETFILTER_XT_MATCH_STATISTIC=y
CONFIG_NETFILTER_NETLINK_QUEUE=y
CONFIG_NF_TABLES_INET=y
```

Resolved closure adds `CONFIG_NFT_QUEUE=y` and
`CONFIG_NFT_REJECT_INET=y`. Kind pins kube-network-policies v0.8.0, queue
101, `FailOpen=true`, and `table inet kindnet-network-policies`. The source
trace in `kind/SOURCE_TRACE.md` binds the immutable Kind, policy-controller,
go-nfqueue, Kubernetes, and Linux Kconfig locations.

### K3s v1.36.2+k3s1 wireguard-native candidate

```text
CONFIG_NETFILTER_XT_MATCH_STATISTIC=y
CONFIG_IP_SET=y
CONFIG_IP_SET_HASH_IP=y
CONFIG_IP_SET_HASH_NET=y
CONFIG_NETFILTER_XT_SET=y
CONFIG_NETFILTER_XT_MATCH_PHYSDEV=y
CONFIG_NETFILTER_XT_MATCH_LIMIT=y
CONFIG_NETFILTER_XT_TARGET_NFLOG=y
```

The normalized baseline already enables WireGuard and its complete resolved
closure. Explicitly disabling `CONFIG_WIREGUARD` removes the associated
BIG_KEYS, BLAKE2S, CHACHA, CURVE25519, POLY1305, generic crypto-library,
`NET_IP_TUNNEL`, and `NET_UDP_TUNNEL` paths. That is Kconfig closure proof,
not a passing K3s runtime.

### K3s stock Flannel VXLAN candidate

The stock candidate is the wireguard-native fragment plus:

```text
CONFIG_VXLAN=y
```

`CONFIG_NETFILTER_NETLINK_LOG=y` is closure from NFLOG. PHYSDEV, LIMIT, and
NFLOG remain separate direct requests and require separate runtime ablations.

### Minikube v1.38.1 bundled Calico base

```text
CONFIG_NETFILTER_XT_MATCH_STATISTIC=y
CONFIG_NET_IPIP=y
CONFIG_IP_SET=y
CONFIG_IP_SET_HASH_IP=y
CONFIG_IP_SET_HASH_NET=y
CONFIG_NETFILTER_XT_SET=y
CONFIG_IP_NF_MATCH_RPFILTER=y
```

The bundled Calico manifest sets IPIP `Always` and VXLAN `Never`. Kconfig adds
`CONFIG_INET_TUNNEL=y` as closure. Runtime evidence attributes the tunnel,
ipsets, xt_set rules, and raw-table rpfilter rule to Calico Felix rather than
to Minikube's Docker driver.

For the tested named-port policy, add:

```text
CONFIG_IP_SET_HASH_IPPORT=y
```

The base config is byte-identical to the expanded passing config minus only
HASH_IPPORT. It passed the unchanged core suite and failed the unchanged first
named-port case with repeated `Can't find ip_set type hash:ip,port` errors.
The expanded profile passed the same case and captured Felix creating and
populating `hash:ip,port` sets. HASH_IPPORT is therefore conditional on
supporting that broader policy path.

## Functional evidence

### Kind pass

Run `kind-pass-20260719T183020Z` binds:

- kernel `270b31264aa5b3da9ec30c996d7d0e0a0be5c88402b5d3ef6ffa6724ea3ba6da`;
- resolved/runtime config
  `b903e4392e3689051a5c6c35f7f7ffc9f6a26dcf7deef98d8636895055eea0db`;
- strict `SHA256SUMS`
  `af9f4019902427989229fd003bec8076da4fae9b48b8ee79da3479b5b481682c`;
- unchanged core validator
  `1c7e22a4ac7085927d18ae55eb806c6c9f455d696e5e88c0e980e31fe16ce80c`;
- unchanged extended validator
  `4107023c66e70527186efe24eb433f404cda9b5050928d6f949f195a0e44d7e1`.

Kind v0.29.0 ran Kubernetes v1.33.1 on two Ready nodes under rootless Podman
4.3.1. Core validation observed three ready endpoints and all three identities
over new connections. Baseline policy and all six extended cases passed.

Cross-node direct pod IP, Service, selected allow, unselected deny, and policy
deletion restoration passed with the server pinned to the worker and clients
to the control-plane. Worker `eth0` counters rose by 124 RX and 82 TX packets
during 20 new requests. No VXLAN, Geneve, or IPIP device was present, so this
is direct-routed veth/bridge evidence, not overlay evidence.

The no-listener test stopped kubelet, killed kindnetd on both nodes, captured
empty NFQUEUE listener files, retained queue-101 bypass expressions, observed
a previously denied new connection succeed below kubelet, restored the
controller and denial, then deleted policy and restored access. It proves only
the surviving-expression/no-listener fail-open path.

### Minikube/Calico pass

Run `minikube-named-pass-04` binds:

- kernel `5866ad3512fbb6d224b26dea7b4b58493124b5749c2e461987ca615ab0ba8f31`;
- resolved/runtime config
  `5c2b2462e975c1758ca2170d18aac14c03600182ac2aac7da9828562810faa38`;
- strict `SHA256SUMS`
  `4b691f30e609085c3a5526895decd6e78b8544b6ce3e46a852a6d2ec7ccaf43a`;
- the same unchanged core and extended validator hashes as Kind.

Minikube v1.38.1 ran Kubernetes v1.35.1 with bundled Calico v3.31.3 on two
Ready Docker-driver nodes. Core validation and all six extended cases passed.
Runtime image IDs bind the exact Calico, Kubernetes, and workload digests.

Pinned cross-node tests passed direct pod IP, Service, policy allow/deny, and
policy deletion restoration. The capture contains protocol-4 packets between
outer node addresses `192.168.49.3` and `192.168.49.2`, carrying inner pod
traffic in both directions. `tunl0` aggregate counters increased from 2,880 to
2,990 and reciprocal BIRD routes were retained. This is actual cross-node IPIP
evidence, not interface initialization.

### K3s VXLAN pass and retained negative attempts

Run `k3s-vxlan-ocifix-20260719T224546Z` binds:

- kernel `08b924a04ccf6cdc7ec6acfbadbac380e509965064cc8639f5808f230ce414f8`;
- resolved/runtime config
  `ecc400aea1fd4cae67343c8a08b89dc7e93ffb534d48240d0dbd250cfe5ff2ab`;
- strict `SHA256SUMS`
  `5cdf9e8dd3c72052cc7a612ee488622ca8bbaa8aaa2f8fad17c89d06296f6d33`;
- unchanged core validator
  `1c7e22a4ac7085927d18ae55eb806c6c9f455d696e5e88c0e980e31fe16ce80c`;
- unchanged extended validator
  `4107023c66e70527186efe24eb433f404cda9b5050928d6f949f195a0e44d7e1`.

The strict validator passed. The run booted one microVM and one Ready rootless
K3s node, proved byte-identical `/proc/config.gz`, `CONFIG_MODULES=n`, no
`=m` values, and complete cgroup-v2 delegation through `kubepods`. Core
validation observed three Ready endpoints, all three identities over 90 new
connections, selected allow, unselected deny, and restoration after policy
deletion. All six extended cases passed: named ingress port, ingress and egress
`ipBlock`, selector egress, namespace selector, and combined namespace plus pod
selector.

The adapter selected the actual rootless containerd user, network, and mount
namespace tuple and verified its socket before preload. The locally pulled
pause tag resolved to OCI index
`74c4244427b7312c5b901fe0f67cbc53683d06f4f24c6faee65d4182bf0fa893`;
its exactly one Linux/amd64 descriptor selected manifest
`c2280d2f5f56cf9c9a01bb64b2db4651e35efd6d62a54dcfc12049fe6449c5e4`.
Rootless-runtime NodePort and LoadBalancer checks passed, as did the guest-root
LoadBalancer check. Guest-root NodePort loopback was unreachable. No inbound
port was forwarded from the outer host, which is recorded as not tested/not
reachable rather than relabeled guest evidence.

The requested Flannel backend was VXLAN and initialization artifacts were
retained, but a one-node rootless cluster cannot exercise a cross-node overlay.
This pass therefore establishes profile/runtime viability and policy/Service
behavior only; it does not establish encapsulated VXLAN traffic, WireGuard
viability, or direct-symbol minimality.

Earlier evidence remains negative. `k3s-vxlan-pass-20260719T175434Z`, whose
`SHA256SUMS` file has SHA-256
`554d38199dbfa9818d03f22b3194b4a9d7ea5cca7b860b6ffee58f193320d9ce`,
reached one Ready node but failed while the fixture resolver prevented pause
image pulls. `k3s-vxlan-retry-20260719T180700Z`, whose `SHA256SUMS` file has
SHA-256 `11da95e91751a9b0b7c7daac687befd585bc07ccd369e7d332336a4cee67a1f9`,
was terminated before Firecracker launch while waiting for the runtime lock
and is correctly `blocked` with zero microVMs/nodes and no runtime identity.
Neither run is kernel-symbol evidence.

## Ablation matrix

| Profile | Removed direct symbol | Runtime result | Collateral / interpretation |
|---|---|---|---|
| Minikube expanded | `NETFILTER_XT_MATCH_STATISTIC` | **Fail**: kube-proxy restore rejected missing match; first ClusterIP timed out | None; exact full-minus-one |
| Minikube expanded | `IP_SET_HASH_IPPORT` | **Fail** at unchanged named-port case; core passed | None; byte-identical preserved base run |
| Minikube expanded | `NET_IPIP` | Not run; kernel built | `INET_TUNNEL` removed |
| Minikube expanded | `IP_SET` | Not run; kernel built | Entire ipset menu, retained HASH/XT_SET requests resolve absent |
| Minikube expanded | `IP_SET_HASH_IP` | Not run; kernel built | None |
| Minikube expanded | `IP_SET_HASH_NET` | Not run; kernel built | None |
| Minikube expanded | `NETFILTER_XT_SET` | Not run; kernel built | None |
| Minikube expanded | `IP_NF_MATCH_RPFILTER` | Not run; kernel built | None |
| Kind | `NETFILTER_XT_MATCH_STATISTIC` | Not run; kernel built | NFT_QUEUE and NFT_REJECT_INET remain |
| Kind | `NETFILTER_NETLINK_QUEUE` | Not run; kernel built | NFT_QUEUE becomes absent |
| Kind | `NF_TABLES_INET` | Not run; kernel built | NFT_REJECT_INET becomes absent |
| K3s | Every direct symbol | Not run | PHYSDEV, LIMIT, and NFLOG must remain independent |

No complete profile is called minimal while these direct-symbol runtime
ablations are outstanding. Closure symbols are not promoted to direct
requirements and are not assigned artificial independent ablations.

## Conditional feature matrix

| Capability | Kind | Minikube/Calico | K3s |
|---|---|---|---|
| Multi-endpoint Services, iptables mode | Pass; STATISTIC observed | Pass; STATISTIC exact ablation fails | Pass; no K3s-specific ablation |
| Baseline ingress NetworkPolicy | Pass | Pass with base and expanded profiles | Pass |
| Named-port policy | Pass through NFQUEUE controller | Pass only with conditional HASH_IPPORT | Pass |
| Ingress/egress `ipBlock` | Pass | Pass | Pass |
| Selector egress | Pass | Pass | Pass |
| Namespace and namespace+pod selectors | Pass | Pass | Pass |
| Cross-node datapath | Direct routed; not overlay | IPIP protocol 4 proven | Unsupported in tested rootless topology |
| VXLAN packets | Not applicable | Manifest disables VXLAN | Initialization only; no cross-node packet test |
| WireGuard peers/handshake/counters | Not applicable | Not applicable | Not tested; initialization candidate only |

## Reachability matrix

| Profile/source namespace | NodePort | LoadBalancer |
|---|---|---|
| Kind `rootless_runtime` | Pass | Pass via cloud-provider-kind |
| Kind `guest_root` | Pass | Not tested |
| Kind `kubernetes_pod` | Pass | Not tested |
| Kind `nested_node_container` | Pass | Not tested |
| Kind `firecracker_launcher_namespace` | Pass | Not tested |
| Kind `outer_firecracker_host` | Not routed/not tested | Not routed/not tested |
| Minikube `guest_root` | Pass on both nodes | Pass via `minikube tunnel` |
| Minikube `kubernetes_pod` | Pass | Pass |
| Minikube `nested_node_container` | Pass | Pass |
| Minikube `rootless_runtime` | Not applicable | Not applicable |
| Minikube `outer_firecracker_host` | Not feasible in helper-owned TAP topology | Not feasible |
| K3s `rootless_runtime` | Pass at `10.41.0.100:30080` | Pass at `127.0.0.1:8080` |
| K3s `guest_root` | Loopback unreachable | Pass at `127.0.0.1:8080` |
| K3s `outer_firecracker_host` | Not forwarded/not tested | Not forwarded/not tested |

The privileged Firecracker helper/container namespace is never mislabeled as
the Fedora outer host.

## Footprint comparison

All rows use the same source, patch, builder, `-j8` build, stripped
Firecracker ELF, deterministic `gzip -n -9` proxy, and section method.

| Variant | ELF bytes | Delta | gzip proxy bytes | Delta |
|---|---:|---:|---:|---:|
| Normalized baseline | 55,961,032 | 0 | 14,661,435 | 0 |
| STATISTIC only | 55,962,208 | +1,176 | 14,660,795 | -640 |
| Kind candidate | 55,981,888 | +20,856 | 14,677,946 | +16,511 |
| Minikube Calico base | 56,051,672 | +90,640 | 14,723,978 | +62,543 |
| K3s wireguard-native candidate | 56,052,648 | +91,616 | 14,732,564 | +71,129 |
| Minikube Calico + named ports | 56,066,984 | +105,952 | 14,735,723 | +74,288 |
| K3s VXLAN candidate | 56,102,280 | +141,248 | 14,780,825 | +119,390 |

The gzip column is a reproducible compression proxy, not a booted `bzImage`.

Three passing Minikube expanded-profile samples used an in-lock timing method:
`minikube-named-pass-04`, `minikube-named-sample-05`, and
`minikube-named-sample-06`. Their `SHA256SUMS` file hashes are respectively
`4b691f30e609085c3a5526895decd6e78b8544b6ce3e46a852a6d2ec7ccaf43a`,
`7083b75ec292f217ffee0822f8350c6190cfbc5b34c4ccf2a9e8fba667d160d0`,
and `9f71f432bd5d7dbb32a291807c5c8573120ed431c3f85d7dba228209fb75871f`.

| Metric | Samples | Mean | Sample SD | Range |
|---|---|---:|---:|---:|
| Boot to userspace | 15.59, 14.62, 15.17 s | 15.13 s | 0.49 s | 0.97 s |
| Boot to cluster Ready | 137.50, 125.91, 129.79 s | 131.07 s | 5.90 s | 11.59 s |
| Pre-Minikube `MemAvailable` | 5,762,456; 5,761,312; 5,758,836 KiB | 5,760,868 KiB | 1,850 KiB | 3,620 KiB |
| Ready-idle `MemAvailable` | 4,015,144; 4,042,632; 4,020,568 KiB | 4,026,115 KiB | 14,559 KiB | 27,488 KiB |

Kind has only one valid sample: 2.09 seconds to userspace, 90.00 seconds to
cluster Ready, and 5,818,056/5,128,496 KiB available before Kubernetes/at
Ready. K3s also has only one valid passing sample: 3.45 seconds to userspace,
59.89 seconds to cluster Ready, and 5,817,400/4,241,192 KiB available before
K3s/at Ready. Neither profile has a variance claim.

## Security and attack-surface notes

- **STATISTIC** exposes probabilistic xtables matching to privileged guest
  network configuration. Its code-size cost is very small, but that does not
  make it categorically safe.
- **NFQUEUE/nft queue** allows selected packets and metadata to cross into a
  userspace policy controller. Kind's observed bypass behavior is deliberately
  fail-open when the queue expression survives but no listener is present.
- **IPIP and VXLAN** add tunnel parsing and encapsulation paths. A privileged
  guest can configure those facilities even when Kubernetes is absent.
- **WireGuard** and its crypto/tunnel closure are already present in the
  normalized baseline. The candidate K3s wireguard-native fragment does not
  add that closure, but it would exercise it.
- **ipset** exposes mutable address, network, and tuple collections;
  **xt_set** exposes their lookup path to xtables.
- The tested profiles retain substantial existing xtables/nftables surface.
  This report records additions and ownership rather than claiming the
  baseline firewall stack is minimal.
- `CONFIG_MODULES=n` prevents runtime attack-surface expansion by module
  loading, but built-in facilities remain reachable after privileged
  configuration.

## Recommendation and options

1. **Default improvement — recommend:** add built-in
   `CONFIG_NETFILTER_XT_MATCH_STATISTIC=y`. It has direct source attribution,
   passing observations in two distributions, an exact negative ablation, and
   measured build cost.
2. **Documented lightweight K3s wireguard-native profile — do not recommend
   yet:** its build is smaller than stock VXLAN and the required WireGuard
   closure is already baseline, but no complete wireguard-native run passed.
3. **Stock K3s VXLAN compatibility — viable one-node opt-in candidate, not
   minimal:** exact runtime identity and the complete policy/Service suites
   passed. The supported rootless topology proves initialization only, not
   cross-node VXLAN traffic; all direct-symbol ablations remain outstanding.
4. **Broader Kind support — viable opt-in candidate, not minimal:** the full
   profile passed with precise NFQUEUE and direct cross-node evidence. Runtime
   ablations and repeated measurements remain outstanding.
5. **Optional Calico/union profile — measured opt-in compatibility profile,
   not minimal:** the expanded Minikube profile passed three times and proved
   IPIP. Keep HASH_IPPORT conditional on named-port support. Remaining
   direct-symbol ablations prevent a minimality claim.

## Reproduction

Prepare immutable source, config, and a kernel with:

```bash
source=$(experiments/kubernetes/scripts/prepare-source.sh)
experiments/kubernetes/scripts/prepare-config.sh \
  PROFILE experiments/kubernetes/profiles/PROFILE.fragment "$source" OUT/config
experiments/kubernetes/scripts/build-kernel.sh \
  OUT/config/profile.resolved.config "$source" OUT/kernel
```

Profile adapters and exact prerequisites are documented in:

- `kind/REPORT.md` and `kind/run-profile.sh`;
- `profiles/minikube/REPORT.md` and `profiles/minikube/run.sh`;
- `k3s/README.md` and `k3s/run.sh`.

Every completed evidence run is finalized with:

```bash
experiments/kubernetes/scripts/hash-artifacts.sh results/runs/RUN_ID
experiments/kubernetes/scripts/validate-run.py results/runs/RUN_ID
```

The complete artifact contract, validator semantics, resource allocations,
and seed/resolved terminology are in `README.md`.

## Limitations and completion blockers

- Expensive work remains serialized after earlier host OOM kills. New large
  mutable artifacts should use the mounted NFS share; no evidence disk may be
  removed without explicit approval, and no new runtime/build is authorized at
  this checkpoint.
- Kind has one of three required passing timing samples and no direct-symbol
  runtime ablations.
- Minikube has three passing samples and two exact negative ablations, but six
  direct-symbol runtime ablations remain.
- K3s has one strict VXLAN pass but no repeated timing sample or direct-symbol
  runtime ablation. WireGuard remains untested, and the supported rootless
  topology cannot prove cross-node VXLAN or WireGuard traffic.
- Outer-host reachability is unavailable in the helper-owned TAP topologies;
  guest or launcher reachability is not substituted for it.
- Debian package repositories were not snapshot-pinned for profile rootfs
  preparation. Exact installed versions and helper image identities are
  retained.
- The report therefore recommends only the independently measured shared
  STATISTIC change. All broader "minimal" claims remain intentionally withheld.
