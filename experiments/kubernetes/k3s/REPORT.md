# K3s profile evidence report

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

Runtime timing, memory, functional, and ablation conclusions remain unclaimed
until their separately bound runs satisfy the complete pass/evidence gates.
