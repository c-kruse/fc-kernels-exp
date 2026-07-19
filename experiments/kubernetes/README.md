# Firecracker lightweight-Kubernetes kernel experiment

This directory is the shared, auditable contract for the Kind, K3s, and
Minikube/Calico branches. Candidate fragments are hypotheses until source
traces, a passing run, and independent ablations support them. No result may
be called “minimal” merely because a cluster reached Ready.

## Immutable baseline and vocabulary

The baseline repository commit is
`73169668f5d988f55c86ba8f3c2a0e3a7ef0500a`; its seed config is always
extracted with:

```bash
git show 73169668f5d988f55c86ba8f3c2a0e3a7ef0500a:configs/x86_64/6.1.158.config
```

It is never copied from a working tree. The kernel source is Amazon Linux
commit `f25518b8776ed1c6cb9b599f2d425d94b2996a49`, tag
`kernel-6.1.158-180.293.amzn2`, plus the committed downstream patch whose
SHA-256 is in `experiment.env`. The baseline seed SHA-256 is
`77ee21da28aa02b21a8df6134623686409236829dfa3328a1d447de4bdffd370`.
With the reference Debian 12 builder (`gcc 12.2.0`, binutils 2.40, pahole
1.24), the normalized baseline SHA-256 is
`cf9783393cb375e85003890927f3dde8b0d8cc6e5eb0c3d9b734a30d259772da`.
Normalization has substantial real closure because the committed seed carries
older compiler-generated values and assignments behind disabled menus. That
closure belongs to `baseline-normalization.diff`, never to a profile delta.
In particular, seed `CONFIG_NFT_QUEUE=y` is absent from the normalized
baseline and becomes effective in the Kind profile only after its dependency
is enabled.

Terms have one meaning throughout the experiment:

- **baseline seed config**: exact committed text extracted by `git show`;
- **normalized baseline config**: that seed after reference-builder
  `olddefconfig`;
- **profile fragment**: only intentional assignments;
- **profile seed config**: baseline seed with the fragment merged, before
  Kconfig resolution;
- **profile-resolved config**: complete profile `.config` after
  `olddefconfig`;
- **requested seed delta**: semantic assignments changed by the fragment;
- **effective resolved delta**: normalized baseline versus profile-resolved;
- **Kconfig closure**: effective changes not directly assigned by the
  fragment.

`CONFIG_MODULES=n` and zero `=m` symbols are hard failures in
`config-delta.py`. Every passing guest must additionally run
`verify-runtime-kernel.sh`, proving that `/proc/config.gz` equals its bound
profile-resolved config, `/proc/modules` is empty or unavailable, and no
module files exist.

## Reproduce configs and builds

All measured configs and builds use the content-addressed builder in
`experiment.env`. `builder.Dockerfile` documents its pinned base and package
versions. The scripts record the actual image ID and toolchain. To reconstruct
the clean patched source and a Kind candidate:

```bash
source=$(experiments/kubernetes/scripts/prepare-source.sh)
experiments/kubernetes/scripts/prepare-config.sh \
  kind experiments/kubernetes/profiles/kind.fragment "$source" /tmp/kind-config
experiments/kubernetes/scripts/build-kernel.sh \
  /tmp/kind-config/profile.resolved.config "$source" /tmp/kind-kernel
```

`prepare-config.sh` preserves the seed, normalized baseline, merged profile
seed, resolved profile, raw diffs, semantic `config-delta.json`, toolchain,
source provenance, and hashes. `build-kernel.sh` re-runs `olddefconfig` and
requires a byte-identical config before compiling. It preserves the stripped
Firecracker ELF, its deterministic gzip-size proxy, section reports, build
command, image ID, timings, and hashes. The gzip number is not mislabeled as a
booted `bzImage`.

Clean source is shared read-only from `/dev/shm`; compile output is temporary
under `/tmp`; only measured binaries and evidence belong under a branch's
`results/` directory. Build scripts serialize automatically on
`/tmp/fc-kernels-exp-build.lock`.

## Run artifact contract

Every pass, failure, ablation, and repeated measurement is a separate,
immutable run directory:

```text
results/runs/<run-id>/
  provenance.json
  result.json
  config/
    baseline.seed.config
    baseline.resolved.config
    baseline-normalization.diff
    profile.fragment
    profile.seed.config
    requested-seed.diff
    profile.resolved.config
    effective-resolved.diff
    config-delta.json
  kernel/
    vmlinux.bin
    vmlinux.bin.gz
    build-metadata.json
    sections.txt
  firecracker/
    config*.json
  runtime/
    runtime.config
    uname.txt
    proc-version.txt
    proc-cmdline.txt
  validation/
    core/
    extended/
    profile/
  captures/
    components/
    firewall/
    overlay/
  measurements/
  source-traces/
  serial.log
  SHA256SUMS
```

Start from the JSON templates in `schemas/`. A run manifest binds full source
commits, component versions and image digests, builder, exact build command,
all config/kernel/rootfs/Firecracker hashes, guest identity, topology,
validator hashes, and named network namespaces. `result.json` records every
check, exposure path, overlay classification, and ablation collateral. Finish
only after:

```bash
experiments/kubernetes/scripts/hash-artifacts.sh results/runs/<run-id>
experiments/kubernetes/scripts/validate-run.py results/runs/<run-id>
```

Failed runs are retained and hashed. Never replace errors with ignored return
codes or weaken a validator for an ablation.

## Shared validation semantics

The profile wrapper owns cluster creation and distribution-specific captures;
it must call the shared validators unchanged. `validate-core.sh` requires:

1. all nodes Ready (the wrapper also proves system/CNI/policy pods healthy);
2. exactly three ready EndpointSlice addresses;
3. all three backend identities over 90 new TCP connections;
4. baseline IPv4 ingress policy using destination and source `podSelector`
   plus numeric TCP/8080: selected allowed, unselected denied, restored after
   deletion.

`validate-extended-policies.sh` separately covers named destination ports,
IPv4 `ipBlock` ingress, selector egress, IPv4 `ipBlock` egress,
`namespaceSelector`, and combined namespace+pod selectors. A profile may pass
the baseline while failing an extended conditional feature; report that
distinction instead of claiming complete NetworkPolicy support.

Profile wrappers additionally must:

- record kube-proxy's actual mode and capture the generated `-m statistic`
  rules;
- test NodePort and LoadBalancer from each feasible source and emit records
  shaped as `{source_namespace,destination_address,adapter,result,evidence}`;
- name namespaces precisely: `outer_firecracker_host`, `guest_root`,
  `rootless_runtime`, `kubernetes_pod`, or `nested_node_container`;
- capture component logs, `iptables-save`, `nft list ruleset`, and `ipset
  save` where applicable;
- use at least two Kubernetes nodes for an overlay claim. A tunnel device is
  initialization evidence only. Cross-node classification requires pinned
  pod placement, direct pod-IP traffic, cross-node Service and policy checks,
  routes/FDB/peers, an underlay capture, and backend-specific packet evidence.

Expected packet evidence is UDP VXLAN plus FDB for Flannel VXLAN; peers,
handshake, increasing counters, encrypted UDP and no plaintext payload for
WireGuard; and protocol 4 packets plus `tunl0` routes for Calico IPIP.

## Ablations and source traces

Starting from the passing resolved profile, disable one directly requested
profile-unique symbol, run `olddefconfig`, preserve all Kconfig collateral,
build, boot, and run validators with hashes identical to the passing run.
Create a new run for every symbol. If Kconfig reselects a symbol, classify it
as a selected dependency and preserve the proof; do not call it an independent
ablation. K3s `PHYSDEV`, `LIMIT`, and `NFLOG` must each be separate runs.

Every claimed symbol gets a `source-traces/*.json` record based on
`schemas/source-trace.template.json`. Permalinks must contain immutable commit
hashes and the record must separate distribution owner, concrete userspace
rule/operation, absent-feature failure, passing evidence, Kconfig closure, and
ablation status. `STATISTIC` belongs to kube-proxy iptables mode, not a CNI.

## Footprint method

Build the normalized baseline and every passing profile with the same script,
source, image, and job count. Compare `vmlinux.bin`, deterministic gzip proxy,
and section reports. Runtime samples use identical Firecracker machine config
and rootfs and record monotonic timestamps for Firecracker start, userspace
ready, and cluster Ready; guest `MemAvailable` before Kubernetes and after
Ready; and steady-state CPU method. Collect at least three fresh runs per
reported profile in CSV and summarize with `summarize-runtime-metrics.py`.

Report NFQUEUE, tunnel parsers, xtables/nftables, and ipset as additional
reachable kernel facilities without declaring them categorically safe or
unsafe. Note which require privileged guest configuration and that
`CONFIG_MODULES=n` prevents runtime expansion by loading modules.

## Shared versus profile-owned work

Shared here: immutable inputs, candidate fragments, normalization/build and
hashing, Firecracker config shape, workload images/resources, validation
semantics, runtime identity check, metrics summary, manifest/result/source
trace shapes, and resource locks.

Profile branches own only runtime adapters and evidence:

- **Kind**: rootless Podman, Kind v0.29.0, kindnet/kube-network-policies v0.8.0,
  cloud-provider-kind; NFQUEUE/nft source trace and fail-open scope.
- **K3s**: rootless v1.36.2+k3s1; separate VXLAN and wireguard-native runs;
  Flannel, kube-proxy, kube-router policy and ServiceLB ownership.
- **Minikube**: v1.38.1 Docker driver and bundled Calico v3.31.3; exact bundled
  IPIP pool config, Felix set/raw-table paths, and conditional hash:ip,port.

The boss integrates branch evidence; profile branches must not edit the shared
validators or schemas after their validator hash is bound to a passing run.
No branch is pushed and no history is rewritten without user approval.

## Resource allocation

All runners share one 8-vCPU/32-GiB host. Kernel builds use the automatic
build lock. Firecracker and nested-runtime work must explicitly hold:

```bash
flock /tmp/fc-kernels-exp-runtime.lock <profile-launch-command>
```

Reserved outer-underlay ranges and names prevent accidental overlap:

| profile | subnet | TAP names | object prefix |
|---|---|---|---|
| Kind | `172.20.11.0/24` | `kexpki0`, `kexpki1` | `kexp-kind-` |
| K3s | `172.20.12.0/24` | `kexpk30`, `kexpk31` | `kexp-k3s-` |
| Minikube | `172.20.13.0/24` | `kexpmk0`, `kexpmk1` | `kexp-minikube-` |

Profile-specific internal networks must also be recorded in provenance. Do
not call guest-root or rootless-runtime reachability “host reachability.”
