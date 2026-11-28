# Host side: the lab VM

The lab runs in a QEMU/KVM virtual machine so that agents working without permission
prompts are separated from the host by a hypervisor and from the local network by the
host firewall. These are the files used on the reference host (Debian 13, QEMU 10).

- `labvm.service`: systemd unit. Creates the tap interface `labtap0` (host `10.77.0.1`,
  VM `10.77.0.2`), starts QEMU and drops it to the unprivileged user `labvm`. Replace
  `/dev/VG/labvm` with the VM's disk (a logical volume holding the Debian
  `genericcloud` image written with `qemu-img convert -O raw`).
- `labvm-stop`: installed as `/usr/local/sbin/labvm-stop`; clean guest shutdown.
- `nftables-lab.nft`: firewall rules to merge into the host ruleset. Also needs
  `net.ipv4.ip_forward = 1`.
- `cloud-init/`: first-boot settings. Build the seed with
  `genisoimage -output seed.iso -volid cidata -joliet -rock user-data meta-data network-config`
  (`meta-data` holds `instance-id` and `local-hostname`).

Inside the VM: Docker from docker.com, the user `lab` in the `docker` group, Claude Code
installed for `lab`, this repository cloned to `~/agent-lab`, then `./setup.sh`.
