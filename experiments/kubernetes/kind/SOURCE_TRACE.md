# Kind v0.29.0 kernel source trace

All links below name immutable commits. Runtime observations and ablations are
reported separately so that source inference is not presented as test output.

## Pinned distribution and policy implementation

Kind v0.29.0 is commit
[`200b3aac0b5ff698426715db9b4d13288bd470a3`](https://github.com/kubernetes-sigs/kind/tree/200b3aac0b5ff698426715db9b4d13288bd470a3).
Its kindnetd `go.mod` pins `sigs.k8s.io/kube-network-policies v0.8.0`
([lines 5-14](https://github.com/kubernetes-sigs/kind/blob/200b3aac0b5ff698426715db9b4d13288bd470a3/images/kindnetd/go.mod#L5-L14)).
The image build compiles `./cmd/kindnetd` and starts `/bin/kindnetd`
([lines 29-41](https://github.com/kubernetes-sigs/kind/blob/200b3aac0b5ff698426715db9b4d13288bd470a3/images/kindnetd/Dockerfile#L29-L41)).
The default CNI image constant is
`docker.io/kindest/kindnetd:v20250512-df8de77b`
([lines 20-25](https://github.com/kubernetes-sigs/kind/blob/200b3aac0b5ff698426715db9b4d13288bd470a3/pkg/build/nodeimage/const_cni.go#L20-L25))
and the generated DaemonSet uses that constant
([lines 107-110](https://github.com/kubernetes-sigs/kind/blob/200b3aac0b5ff698426715db9b4d13288bd470a3/pkg/build/nodeimage/const_cni.go#L107-L110)).
The linux/amd64 registry digest observed independently with `skopeo inspect
--override-os linux --override-arch amd64` is
`sha256:07a4b3fe0077a0ae606cc0a200fc25a28fa64dcc30b8d311b461089969449f9a`;
the run captures bind the image actually present in the node.

Kind configures the embedded policy controller with `FailOpen: true`, queue ID
101, and nft table name `kindnet-network-policies`
([lines 212-242](https://github.com/kubernetes-sigs/kind/blob/200b3aac0b5ff698426715db9b4d13288bd470a3/images/kindnetd/cmd/kindnetd/main.go#L212-L242)).
Kube-network-policies v0.8.0 is commit
[`d661fc1da10423068b97136e00e43fe819fe1e00`](https://github.com/kubernetes-sigs/kube-network-policies/tree/d661fc1da10423068b97136e00e43fe819fe1e00).
It creates the configured table with `TableFamilyINet`
([lines 707-724](https://github.com/kubernetes-sigs/kube-network-policies/blob/d661fc1da10423068b97136e00e43fe819fe1e00/pkg/networkpolicy/controller.go#L707-L724)),
opens queue 101 with the NFQUEUE fail-open flag when configured
([lines 436-464](https://github.com/kubernetes-sigs/kube-network-policies/blob/d661fc1da10423068b97136e00e43fe819fe1e00/pkg/networkpolicy/controller.go#L436-L464)),
and emits nft queue expressions with `QueueFlagBypass`
([lines 855-909](https://github.com/kubernetes-sigs/kube-network-policies/blob/d661fc1da10423068b97136e00e43fe819fe1e00/pkg/networkpolicy/controller.go#L855-L909)).
The pinned `go-nfqueue` v1.3.2 dependency opens a `NETLINK_NETFILTER`
socket
([lines 292-308](https://github.com/florianl/go-nfqueue/blob/v1.3.2/nfqueue.go#L292-L308))
and binds the protocol family and requested queue
([lines 169-183](https://github.com/florianl/go-nfqueue/blob/v1.3.2/nfqueue.go#L169-L183)).

Fail-open has a narrow runtime meaning. The nft `bypass` flag permits packets
that reach a surviving queue expression when no userspace listener is bound;
the NFQUEUE fail-open flag covers queue-full handling; and packet parse errors
default to accept in this configuration
([lines 470-483](https://github.com/kubernetes-sigs/kube-network-policies/blob/d661fc1da10423068b97136e00e43fe819fe1e00/pkg/networkpolicy/controller.go#L470-L483)).
It does not establish that arbitrary logic errors in a live controller allow
traffic. If controller construction fails, Kind logs that it is skipping
NetworkPolicy rather than terminating kindnetd
([lines 228-243](https://github.com/kubernetes-sigs/kind/blob/200b3aac0b5ff698426715db9b4d13288bd470a3/images/kindnetd/cmd/kindnetd/main.go#L228-L243)).

## Kconfig closure

In Amazon Linux commit
[`f25518b8776ed1c6cb9b599f2d425d94b2996a49`](https://github.com/amazonlinux/linux/tree/f25518b8776ed1c6cb9b599f2d425d94b2996a49),
the upstream Git tree object is
`d01e8ad837ee0f3d3b5f83bab181cac922dacdf0`. That object identifies the
unpatched upstream commit tree; it is not a patched-tree hash. The prepared
source identity is the pair of that upstream commit/tree and downstream patch
SHA-256 `a817adea1cfbcb4984a73ddacaf947cf7323edf66130384d092b4b49eda01b51`.
`NETFILTER_NETLINK_QUEUE` selects `NETFILTER_NETLINK`
([lines 51-57](https://github.com/amazonlinux/linux/blob/f25518b8776ed1c6cb9b599f2d425d94b2996a49/net/netfilter/Kconfig#L51-L57)),
and `NFT_QUEUE` depends on `NETFILTER_NETLINK_QUEUE`
([lines 577-582](https://github.com/amazonlinux/linux/blob/f25518b8776ed1c6cb9b599f2d425d94b2996a49/net/netfilter/Kconfig#L577-L582)).
The immutable seed requests `CONFIG_NFT_QUEUE=y`, but the normalized baseline
omits it because `CONFIG_NETFILTER_NETLINK_QUEUE=n`. It becomes effective only
when the Kind fragment enables that dependency and is therefore closure, not a
direct profile request.

`NF_TABLES_INET` depends on IPv6 and selects the IPv4 and IPv6 nft backends
([lines 483-490](https://github.com/amazonlinux/linux/blob/f25518b8776ed1c6cb9b599f2d425d94b2996a49/net/netfilter/Kconfig#L483-L490)).
`NFT_REJECT_INET` depends on `NF_TABLES_INET` and defaults to the already
enabled `NFT_REJECT` value
([lines 590-602](https://github.com/amazonlinux/linux/blob/f25518b8776ed1c6cb9b599f2d425d94b2996a49/net/netfilter/Kconfig#L590-L602)).
Consequently `NFT_REJECT_INET=y` is closure when the profile requests the inet
table family. Whether it is independently required is determined by collateral
and runtime ablation, not by treating every closure symbol as required.

## kube-proxy ownership of `STATISTIC`

The pinned node runs Kubernetes v1.33.1, commit
[`8adc0f041b8e7ad1d30e29cc59c6ae7a15e19828`](https://github.com/kubernetes/kubernetes/tree/8adc0f041b8e7ad1d30e29cc59c6ae7a15e19828).
Linux defaults kube-proxy to its iptables proxier
([lines 59-65](https://github.com/kubernetes/kubernetes/blob/8adc0f041b8e7ad1d30e29cc59c6ae7a15e19828/cmd/kube-proxy/app/server_linux.go#L59-L65)),
and that proxier writes one probabilistic endpoint rule per non-final endpoint:
`-m statistic --mode random --probability ...`
([lines 1592-1635](https://github.com/kubernetes/kubernetes/blob/8adc0f041b8e7ad1d30e29cc59c6ae7a15e19828/pkg/proxy/iptables/proxier.go#L1592-L1635)).
It installs those generated NAT rules through iptables restore
([lines 1525-1547](https://github.com/kubernetes/kubernetes/blob/8adc0f041b8e7ad1d30e29cc59c6ae7a15e19828/pkg/proxy/iptables/proxier.go#L1525-L1547)).
Thus `CONFIG_NETFILTER_XT_MATCH_STATISTIC` belongs only to kube-proxy's tested
iptables mode, not to kindnet or its NetworkPolicy implementation.
