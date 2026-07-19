#!/usr/bin/env python3
"""Render a canonical Firecracker config for one experiment microVM."""

from __future__ import annotations

import argparse
import json
from pathlib import Path


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--kernel", default="/vm/vmlinux.bin")
    parser.add_argument("--rootfs", default="/vm/rootfs.ext4")
    parser.add_argument("--tap", required=True)
    parser.add_argument("--mac", required=True)
    parser.add_argument("--vcpu", type=int, default=4)
    parser.add_argument("--memory-mib", type=int, default=6144)
    parser.add_argument(
        "--boot-args",
        default=(
            "console=ttyS0 reboot=k panic=1 pci=off root=/dev/vda rw "
            "init=/sbin/init systemd.unified_cgroup_hierarchy=1"
        ),
    )
    args = parser.parse_args()
    config = {
        "boot-source": {"kernel_image_path": args.kernel, "boot_args": args.boot_args},
        "drives": [
            {
                "drive_id": "rootfs",
                "path_on_host": args.rootfs,
                "is_root_device": True,
                "is_read_only": False,
            }
        ],
        "network-interfaces": [
            {"iface_id": "eth0", "guest_mac": args.mac, "host_dev_name": args.tap}
        ],
        "machine-config": {
            "vcpu_count": args.vcpu,
            "mem_size_mib": args.memory_mib,
            "smt": False,
        },
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(
        json.dumps(config, separators=(",", ":"), sort_keys=True) + "\n", encoding="utf-8"
    )


if __name__ == "__main__":
    main()
