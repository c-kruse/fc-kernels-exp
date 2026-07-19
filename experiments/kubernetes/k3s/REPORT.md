# K3s profile evidence report

## Strict VXLAN profile pass

Run `k3s-vxlan-ocifix-20260719T224546Z`, retained at
`/home/christian/mnt/extra/fc-kernels-exp/k3s/results/runs/`, completed as a
strict pass. Its compact identities are:

| Artifact | SHA-256 |
|---|---|
| `provenance.json` | `d4317ee587e87fa022b8fbf14da1d8800ddd58c61882f8af0da37ba5e13bea72` |
| `result.json` | `3c52fa8ddedd6ee95232e2acf94afc3c7efc2aa3bbefbbdc112dab16d986d670` |
| `SHA256SUMS` | `5cdf9e8dd3c72052cc7a612ee488622ca8bbaa8aaa2f8fad17c89d06296f6d33` |
| Core validator | `1c7e22a4ac7085927d18ae55eb806c6c9f455d696e5e88c0e980e31fe16ce80c` |
| Extended validator | `4107023c66e70527186efe24eb433f404cda9b5050928d6f949f195a0e44d7e1` |
| Core result | `2f688598e82a6dd77faf16354943a42b0a8fa2ddfb80a8bf641ca89665a596f5` |
| Extended result | `cb30f9073264cda836f468125ba8873506e1bd57fd0ebe26e778ac736090bd90` |
| Pause platform descriptor | `89350d7ff29bda4c543e6e81fe3de47d67e5741f4d5d82f825476f533937b928` |

The run booted kernel
`08b924a04ccf6cdc7ec6acfbadbac380e509965064cc8639f5808f230ce414f8`
and verified `/proc/config.gz` byte-for-byte against resolved config
`ecc400aea1fd4cae67343c8a08b89dc7e93ffb534d48240d0dbd250cfe5ff2ab`,
with `CONFIG_MODULES=n` and no `=m` values. K3s/Kubernetes
`v1.36.2+k3s1` reached one Ready rootless node. The unchanged core validator
observed three Ready endpoints and three identities over 90 new connections;
allow, deny, and policy-deletion semantics passed. The unchanged extended
validator passed named-port, ingress and egress `ipBlock`, selector egress,
namespace-selector, and combined namespace-plus-pod-selector cases.

The adapter verified the actual rootless containerd user/network/mount
namespace tuple, complete cgroup-v2 delegation, exact resolver behavior, and
the containerd socket before image preload. The pause image's local OCI index
`74c4244427b7312c5b901fe0f67cbc53683d06f4f24c6faee65d4182bf0fa893`
selected exactly one Linux/amd64 manifest,
`c2280d2f5f56cf9c9a01bb64b2db4651e35efd6d62a54dcfc12049fe6449c5e4`.

Rootless-runtime NodePort and LoadBalancer checks passed. Guest-root
LoadBalancer passed while guest-root NodePort loopback was unreachable. No
outer-host port was forwarded, so outer-host reachability remains honestly not
tested/not reachable. Userspace readiness was 3.45 seconds guest uptime and
cluster readiness 59.89 seconds. `MemAvailable` was 5,817,400 KiB before K3s
and 4,241,192 KiB at cluster readiness. This is one sample, not a variance
claim.

The requested backend was Flannel VXLAN, but the officially supported rootless
topology contains only one node. Overlay evidence is therefore strictly
**initialization-only**: the run does not prove cross-node encapsulated VXLAN
traffic. WireGuard and all direct-symbol runtime ablations remain untested, so
neither K3s profile is called minimal.

## Observed kernel footprint

All entries use the same source commit, downstream patch, builder image, build
command, and `CONFIG_MODULES=n`. The compressed value is deterministic
`gzip -n -9` of the Firecracker ELF, not a separately booted kernel image.
Paths and hashes are additionally bound in `footprints/vxlan.json` and
`footprints/wireguard-native.json`.

| Profile | Kernel SHA-256 | Bytes | Gzip proxy | Build duration | Delta from baseline | Gzip delta |
|---|---|---:|---:|---:|---:|---:|
| Normalized baseline | `8262a650ada0256021da68c0a149f8192a9fbd355878a09d2695e20fda73d23e` | 55,961,032 | 14,661,435 | 659 s | — | — |
| K3s wireguard-native | `be48a1c1bf10b6fc1d973737144fb0b443284856f1b523f5e3ac19065bf3ef2e` | 56,052,648 | 14,732,564 | 536 s | +91,616 | +71,129 |
| Stock K3s Flannel VXLAN | `08b924a04ccf6cdc7ec6acfbadbac380e509965064cc8639f5808f230ce414f8` | 56,102,280 | 14,780,825 | 585 s | +141,248 | +119,390 |

Observed direct profile comparison: with the policy facilities held equivalent,
the stock VXLAN profile is 49,632 bytes larger uncompressed and 48,261 bytes
larger under the gzip proxy than the wireguard-native profile. The gzip values
are footprint proxies and can include compression-layout noise; they are not
runtime memory measurements.

Artifact locations:

- Baseline: `/home/christian/fc-kernels-exp-results/shared/baseline/kernel/`
- VXLAN: `/home/christian/fc-kernels-exp-results/k3s/builds/vxlan/`
- WireGuard: `/home/christian/fc-kernels-exp-results/k3s/builds/wireguard/`

The VXLAN row now has the separately bound strict one-node runtime above.
WireGuard runtime viability, cross-node overlay traffic, repeated timing, and
all direct-symbol ablation conclusions remain unclaimed.
