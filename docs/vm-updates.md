# Ubuntu updates on the VMs

Both VMs install every available package update daily and reboot at night when an
update needs it. The owner turns this on once per VM, from the laptop:

```bash
just vm-auto-updates micro-1
just vm-auto-updates arm-1
```

`scripts/vm-auto-updates.sh` writes
`/etc/apt/apt.conf.d/52infrastructure-auto-updates` over SSH, enables the two apt
timers and starts a first run at once. Running it again is safe. Status: tested with
stubs and, for the settings, in an Ubuntu 26.04 container; not yet run on the VMs.

| What       | Setting                                                                                     |
| ---------- | ------------------------------------------------------------------------------------------- |
| Which      | every apt repository configured on the VM (`origin=*`); Ubuntu's default is security only   |
| When       | Ubuntu's `apt-daily-upgrade.timer`, once a day                                              |
| Reboot     | only if `/var/run/reboot-required` exists: micro-1 at 04:00 UTC, arm-1 at 04:30 UTC         |
| Config     | a changed config file keeps the VM's version (`--force-confold`), `sshd_config` for example |

- The reboot times are after the 03:00 UTC database backup and never the same for both
  VMs. A reboot of arm-1 takes authentik and pgAdmin offline for some minutes, one of
  micro-1 the Digger backend.
- Ubuntu releases some updates in phases, so `apt list --upgradable` is not always empty.
- Nothing checks a VM after its reboot, except that the alarm "no writes for 1 hour"
  ([authentik.md](authentik.md)) sends an email if the database on arm-1 stays away.
- Log on the VM: `/var/log/unattended-upgrades/unattended-upgrades.log`.
- Turn it off, on the VM: `sudo systemctl disable --now apt-daily-upgrade.timer`, and
  `sudo shutdown -c` for a reboot that is already scheduled.
- Not covered: k3s, the images in the cluster and on micro-1, and the pinned cloudflared
  of arm-1 ([pipeline.md](pipeline.md#dependabot-pull-requests)).
