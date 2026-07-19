# Minikube v1.38.1 / Calico v3.31.3 kernel experiment

## Status and interpretation

This report distinguishes runtime observations from source inference and
blocked work. The expanded candidate has a complete passing run and three
valid timing samples, but it is not called minimal while six independent
direct-symbol runtime ablations remain:

- **Observed baseline-policy candidate:** `minikube-base-pass-03` booted the
  base fragment, verified `CONFIG_MODULES=n`, brought two nodes Ready, and
  passed the unchanged core validator.  It failed the unchanged extended
  validator when Calico requested unavailable `hash:ip,port` sets.
- **Observed conditional expansion:** `minikube-named-pass-03` used the base
  fragment plus `CONFIG_IP_SET_HASH_IPPORT=y`.  The named-port case completed,
  and Felix logged `IP_AND_PORT`, `setType="hash:ip,port"`, its members, and
  the generated policy reference. That run later encountered an
  etcd request timeout while creating the third extended case,
  `extended-egress-selector`.  This is recorded as a transient control-plane
  failure, not as a kernel-symbol failure and not as an extended-suite pass.
- **Observed full expanded pass:** `minikube-named-pass-04` verified the same
  expanded kernel and runtime config with `CONFIG_MODULES=n`, brought both
  nodes and system pods Ready, and passed the unchanged core and all-six-case
  extended validators. Its `SHA256SUMS` file has SHA-256
  `4b691f30e609085c3a5526895decd6e78b8544b6ce3e46a852a6d2ec7ccaf43a`.
- **Observed cross-node datapath:** the pinned cross-node checks observed
  direct pod IP, Service traffic, policy
  allow/deny/delete restoration, reciprocal `tunl0` routes and counters, and
  protocol-4 packets with both outer-node and inner-pod endpoints.
- **Observed reachability:** pass-04 reached NodePort and the
  `minikube tunnel` LoadBalancer from `guest_root`, `kubernetes_pod`, and
  `nested_node_container`. The outer Firecracker host is explicitly
  not feasible in the helper-owned TAP topology.
- **Observed repeatability:** pass-04 plus `minikube-named-sample-05` and
  `minikube-named-sample-06` provide three valid in-lock timing/memory samples.

## Immutable inputs and build closure

| Input | Identity |
|---|---|
| Branch baseline | `73169668f5d988f55c86ba8f3c2a0e3a7ef0500a` |
| Shared foundation source | `37b86cf4ed7e76bb371060b813a6ee40f39f8876` |
| Foundation cherry-pick | `be56f8f` |
| Linux source | Amazon Linux `f25518b8776ed1c6cb9b599f2d425d94b2996a49` |
| Upstream source tree object | `d01e8ad837ee0f3d3b5f83bab181cac922dacdf0` |
| Downstream patch SHA-256 | `a817adea1cfbcb4984a73ddacaf947cf7323edf66130384d092b4b49eda01b51` |
| Clean prepared source | `/dev/shm/fc-kernels-exp-linux-f25518b8776e` |
| Minikube binary | v1.38.1, `099477eaf248bcb5bcea8ce78a2898e93ac01461c35189da1848c3de82ecd22e` |
| Minikube source | `c93a4cb9311efc66b90d33ea03f75f2c4120e9b0` |
| Kubernetes | v1.35.1, source `8fea90b45245ef5c8ba54e7ae044d3e777c22500` |
| Calico | bundled v3.31.3, source `2e3c880bcabff580ddd7a08340878ede207f37be` |
| Firecracker | v1.16.1, `2fd0171309af7e24cf8dafc8a6f921c1434c49b5f9349bb996b7ed0a4deb8aa7` |
| Builder | `sha256:3f68d5f534066e9a3780ea9b0d425c2f8145a39c7a608a1316be46a1d63a877a` |
| Exact build command | `make -s -C /src O=/work ARCH=x86_64 -j8 vmlinux` |

`source_tree=d01e8ad…` is the upstream Git tree object for source commit
`f25518b…`, before applying the downstream patch.  Prepared-source identity is
the pair of that source commit/tree and patch SHA-256 `a817adea…`; no separate
patched-content tree digest was calculated or claimed.

The base resolved config is
`779ed13666ed2f0d4f5cc820eb8656d8262a05748d32f5ffcfe15d7355cfbff9`.
The expanded resolved config is
`5c2b2462e975c1758ca2170d18aac14c03600182ac2aac7da9828562810faa38`.
Both resolve `CONFIG_MODULES=n` with zero `=m` symbols.  The base closure adds
`CONFIG_INET_TUNNEL=y` and exposes disabled ipset menu entries.  The named-port
fragment adds exactly `CONFIG_IP_SET_HASH_IPPORT=y` over that base.

The pinned Minikube source manifest has SHA-256
`c7c07205a2c973f1537364785dcd1045880e7faa69796980ccc55cf075049090`.
At lines 7189-7193 it sets `CALICO_IPV4POOL_IPIP=Always` and
`CALICO_IPV4POOL_VXLAN=Never`.  Runtime pool capture independently observed
CIDR `10.244.0.0/16`, `ipipMode: Always`, `vxlanMode: Never`,
`natOutgoing: true`, and `allowedUses: [Workload, Tunnel]`.  These are
Minikube-bundled Calico configuration and Felix behavior, not a general
property of Minikube's Docker driver.

## Runtime identities and component pins

The substantive base, expanded, passing-sample, and STATISTIC-ablation runs
used for conclusions runtime-verified `/proc/config.gz` against their bound
resolved configs and verified no modules or module files. The observed Calico
images in the full passing run were:

- `quay.io/calico/node@sha256:f2339c4ff3a57228cbc39a1f67ab81abded1997d843e0e0b1e86664c7c4eb6c0`
- `quay.io/calico/kube-controllers@sha256:3470040e0995deb6f6e23245a5149c9db1fc698a8a49da376cabe8dece62a0dd`

Kube-proxy ran in iptables mode and both nodes had generated
`-m statistic --mode random --probability` Service endpoint rules.  The
runtime image list also binds every Kubernetes system and workload image
digest.  The rootfs helper records its image ID/digest and exact `ipset`,
`jq`, `sudo`, `tcpdump`, and `util-linux` package versions.  Every launch uses
a reflink copy, and provenance calls its pre-Firecracker SHA-256 the
**launch-input hash**, because Minikube mutates the writable disk.

## Named-port decision

The base run is the independent omission test. Its unchanged core validator
passed, then the first extended case repeatedly produced:

```text
Can't find ip_set type hash:ip,port
```

The first rejection is `minikube-base-pass-03/serial.log:614`; the validator
curl exited 28. In the expanded runs, the same unchanged named-port case
created, enforced, and deleted successfully. Felix emitted members such as
`10.244.205.193,tcp:8080`, type `IP_AND_PORT`, creation type
`hash:ip,port`, a selector `hash:net` set, and the generated named-port policy
reference. Pass-04 subsequently completed the entire unchanged extended suite.
Therefore:

- the base fragment is the observed **baseline NetworkPolicy candidate**;
- `CONFIG_IP_SET_HASH_IPPORT` is a conditionally proven requirement for the
  broader named-port suite;
- it is not added merely by convention.

## True two-node IPIP observation

`minikube-named-pass-03` and the later complete pass pinned the server to
`minikube` at
`10.244.120.68` and clients to `minikube-m02` at `10.244.205.200` and
`10.244.205.201`.  It observed:

1. direct cross-node pod-IP response `calico-cross-node`;
2. cross-node Service response `calico-cross-node`;
3. selected client allowed, unselected client denied, and unselected access
   restored after deleting the separate pinned policy;
4. reciprocal BIRD routes via `192.168.49.2` and `192.168.49.3` on `tunl0`;
5. aggregate before/after `tunl0` packet counters increasing from 2880 to
   2990 during the bound traffic interval;
6. 110 captured protocol-4 packets, including outer
   `192.168.49.3 > 192.168.49.2` carrying inner
   `10.244.205.200 > 10.244.120.68`, and replies in the reverse direction.

This supports a **cross-node-datapath** conclusion for that profile check,
not merely tunnel initialization. The first observed candidate remained a
failure because of its unrelated etcd timeout; pass-04 repeated the profile
checks and completed both unchanged validators.

## Generated dataplane objects and ownership

Runtime captures and immutable source traces establish:

- kube-proxy owns the iptables `STATISTIC` rules;
- Calico Felix owns `tunl0`, IPIP host allow rules, and protocol-4 traffic;
- Felix generated `hash:ip` for `this-host`;
- Felix generated `hash:net` for pools, masquerade pools, all-hosts,
  DSCP/network sets, and policy selectors in this version;
- the named-port calculation generated `hash:ip,port` only when that path was
  active;
- Felix emitted `-m set --match-set` xt_set references for host, pool,
  masquerade, selector, and named-port sets;
- Felix installed its static raw-table anti-spoof rule using
  `-m rpfilter --validmark --invert -j DROP`.

The observed selector type is `hash:net`, not `hash:ip`; the report preserves
that discrepancy rather than forcing the initial hypothesis.

## Footprint and measurement status

`evidence/footprint.csv` compares the normalized baseline, shared
STATISTIC-only service build, base Calico build, and named-port expansion with
the same source, builder, `-j8` command, stripped ELF method, deterministic
gzip proxy, and section reporting.  Relative to normalized baseline:

- base Calico: +90,640 ELF bytes and +62,543 gzip-proxy bytes;
- expanded named-port: +105,952 ELF bytes and +74,288 gzip-proxy bytes;
- named-port increment over base: +15,312 ELF bytes and +11,745 gzip bytes.

The gzip proxy is not a booted `bzImage`, and its non-monotonic STATISTIC-only
delta (-640 bytes) is not interpreted as source-size shrinkage.

`minikube-named-pass-03` is excluded from timing statistics because its host
start marker preceded runtime-lock acquisition.  The corrected method records
the host marker inside the lock immediately before Firecracker exec and uses
guest `/proc/uptime` with guest boot as `t=0` for boot-to-userspace and
boot-to-cluster durations. The three valid expanded-profile samples are
`minikube-named-pass-04`, `minikube-named-sample-05`, and
`minikube-named-sample-06`:

| Metric | Samples | Mean | Sample SD | Range |
|---|---|---:|---:|---:|
| Boot to userspace | 15.59, 14.62, 15.17 s | 15.13 s | 0.49 s | 0.97 s |
| Boot to cluster Ready | 137.50, 125.91, 129.79 s | 131.07 s | 5.90 s | 11.59 s |
| Pre-Minikube `MemAvailable` | 5,762,456; 5,761,312; 5,758,836 KiB | 5,760,868 KiB | 1,850 KiB | 3,620 KiB |
| Ready-idle `MemAvailable` | 4,015,144; 4,042,632; 4,020,568 KiB | 4,026,115 KiB | 14,559 KiB | 27,488 KiB |

The sample-05 and sample-06 `SHA256SUMS` file hashes are respectively
`7083b75ec292f217ffee0822f8350c6190cfbc5b34c4ccf2a9e8fba667d160d0`
and `9f71f432bd5d7dbb32a291807c5c8573120ed431c3f85d7dba228209fb75871f`.
No normalized-baseline variance claim is made.

## Ablation and attack-surface status

`evidence/ablation-config-matrix.json` records prepared independent configs.
For `CONFIG_IP_SET`, the full expanded fragment is retained and only
`CONFIG_IP_SET` is disabled.  Kconfig then removes the ipset menu, including
the still-requested `HASH_IP`, `HASH_IPPORT`, `HASH_NET`, and `XT_SET`; those
unresolved requests are preserved as collateral proof rather than edited out.
The shared STATISTIC-only service kernel is basic-Service attribution and
footprint evidence only; because it omits Calico facilities, it is not the
Minikube full-minus-STATISTIC ablation.  `minikube-ablation-statistic-01` is
that exact ablation: its passing-config comparison differs only at
`CONFIG_NETFILTER_XT_MATCH_STATISTIC`, with zero collateral.  Its unchanged
core suite failed after kube-proxy rejected the missing extension, while its
unchanged direct-pod extended policy suite passed.

The explicit HASH_IPPORT ablation config is byte-identical to the preserved
`minikube-base-pass-03` config (`779ed136…`) and differs from the expanded
passing config only at `CONFIG_IP_SET_HASH_IPPORT`.  That run directly
observed Felix attempting the `hash:ip,port` path, passed core, and failed the
unchanged named-port case.  Remaining runtime ablations are pending; no
cluster-Ready-only result will count as a pass.

Under `CONFIG_MODULES=n`, runtime module loading cannot expand these
facilities, but built-in code remains reachable when privileged guest
configuration activates it.  IPIP adds IPv4-in-IPv4 encapsulation and parser
paths; ipset adds mutable address/network/tuple set machinery; xt_set exposes
set lookups to xtables; rpfilter adds route-based anti-spoof matching; and
STATISTIC adds probabilistic packet matching.  These are additional reachable
kernel facilities, not categorical vulnerability or safety findings.

## Reproduction and validation commands

```bash
experiments/kubernetes/scripts/prepare-config.sh \
  minikube-calico-named-port builds/minikube-named-port-input.fragment \
  /dev/shm/fc-kernels-exp-linux-f25518b8776e builds/minikube-named/config
KERNEL_EXP_BUILD_JOBS=8 experiments/kubernetes/scripts/build-kernel.sh \
  builds/minikube-named/config/profile.resolved.config \
  /dev/shm/fc-kernels-exp-linux-f25518b8776e builds/minikube-named/kernel
PROFILE_NAME=minikube-calico-named-port \
CONFIG_DIR=builds/minikube-named/config \
KERNEL_IMAGE=builds/minikube-named/kernel/vmlinux.bin \
ROOTFS_IMAGE=builds/minikube/rootfs-minikube-v3.ext4 \
  experiments/kubernetes/profiles/minikube/run.sh RUN_ID
experiments/kubernetes/scripts/hash-artifacts.sh results/runs/RUN_ID
experiments/kubernetes/scripts/validate-run.py results/runs/RUN_ID
```

All Firecracker launches are serialized by
`/tmp/fc-kernels-exp-runtime.lock`; kernel builds use the shared automatic
build lock.  No shared validator, schema, or profile fragment was edited.
