# Backups and disaster recovery

## What restores what

| Lost | Comes back from | Needs |
|---|---|---|
| Installed software, system config | this public repo (`./bootstrap.sh`) | nothing personal |
| Personal settings, Wi-Fi, Ubuntu Pro | private config repo (`workstation-private`) | access to its Git host + a YubiKey **or** the offline recovery age key |
| Shell, editor, git, GNOME preferences | dotfiles repo (chezmoi) | access to its Git host |
| Your data (home directory, projects) | restic backups | restic repository + `restic_password` |
| SSH / signing identity | the YubiKey itself (resident FIDO2 keys) | the YubiKey + its PIN |

Nothing in this repo can recreate the YubiKey, the recovery key or the restic
password. **Keep these offline, apart from the machine:**

- [ ] the offline **age recovery identity** (`AGE-SECRET-KEY-...`), printed or in a safe
- [ ] the **restic password** (it's also in `secrets/backups.sops.yaml`, but that's
      only useful while you can still decrypt), plus where the repository lives
- [ ] a **second YubiKey** enrolled as a sops recipient and in GitHub (auth + signing)
- [ ] the **LUKS recovery passphrase** for the disk
- [ ] Git host account recovery codes (GitHub 2FA recovery codes, etc.)

Test the recovery key now and then without the YubiKey, in a throwaway shell:
`SOPS_AGE_KEY_FILE=/path/to/recovery.txt sops decrypt secrets/wifi.sops.yaml >/dev/null && echo ok`.

## Backups (`./bootstrap.sh backup`)

restic: encrypted, deduplicated, versioned snapshots to a local disk, SFTP, S3 or a
REST server. It's off by default, and nothing happens until you configure it.

1. **Configure** in the private repo's `config/defaults.yml` (or a machine profile,
   or `local.yml`):

   ```yaml
   backup_enable: true
   backup_repository: sftp:nas:/srv/restic/laptop   # or /mnt/usb/restic, s3:..., rest:https://...
   backup_paths: ["~"]
   backup_retention: {keep_daily: 7, keep_weekly: 4, keep_monthly: 12}   # empty = never delete
   backup_timer_enable: true                         # daily backup + weekly integrity check
   ```

2. **Credentials:** `sops secrets/backups.sops.yaml` in the private repo:
   `restic_password` (at least 12 characters), plus `restic_env` for cloud keys
   (`AWS_*`, `B2_*`, ...). Schema: the private repo's `secrets/README.md`.

3. **Create the repository once:** `./bootstrap.sh backup -e backup_init=true`.
   Without this flag a missing repository is an error, so a typo in the URL can't
   silently start a new, empty repository.

4. **Run one now:** `sudo systemctl start workstation-backup.service`, and follow it
   with `journalctl -u workstation-backup -f`.

How it runs:
- A system service with `User=<you>`. systemd reads the root-only (`0600`)
  credentials from `/etc/workstation-backup/` and hands the password to the
  service through its credentials directory, so it never appears in a command line,
  the environment of other processes, or a world-readable file.
- `--one-file-system`, cache directories and `backup_excludes` are skipped.
- `forget --prune` runs **only** when `backup_retention` is set.
- The weekly check reads 5% of the data each time (`restic check --read-data-subset=5%`).
- Status timestamps go to `/var/lib/workstation-backup/`. `./bootstrap.sh verify`
  reports the last success, last failure and last check.

### Restore

```sh
# credentials, as root, without putting the password on the command line
sudo -s
set -a; . /etc/workstation-backup/restic.env; set +a
export RESTIC_PASSWORD_FILE=/etc/workstation-backup/restic-password

restic snapshots --tag workstation
restic ls latest /home/you/projects/foo                # find it
restic restore latest --target /tmp/restore --include /home/you/projects/foo
restic mount /mnt/restic                               # or browse all snapshots (FUSE)
```

Restore into a separate directory and copy back what you need, rather than
restoring over live data. `chown -R you:you` afterwards if you restored as root.

## Disaster recovery: new or wiped machine

1. **Install** Ubuntu 24.04/26.04 (or Debian 12/13) with full-disk encryption. Create
   your user; don't enable automatic login.
2. **Baseline:**
   ```sh
   sudo apt install -y git
   git clone https://github.com/<you>/workstation.git ~/code/workstation
   cd ~/code/workstation && ./bootstrap.sh
   ```
   No secrets or accounts needed. Reboot if drivers or microcode were installed.
3. **Identity:** `./bootstrap.sh identity`. Logs into `gh`, loads the YubiKey's
   resident SSH key handles, and offers to register them with GitHub and to trust
   Git hosts (only after you confirm their fingerprints).
4. **Decryption key:** put the YubiKey age identity stub in
   `~/.config/sops/age/keys.txt`:
   `age-plugin-yubikey --identity >> ~/.config/sops/age/keys.txt`.
   Without the YubiKey, use the offline recovery identity instead, temporarily
   (`chmod 600`, delete it afterwards).
5. **Private config and secrets:** set `private_repo` (and `machine_profile`) in
   `local.yml`, then run `./bootstrap.sh secrets`. This clones the private repo and
   applies Ubuntu Pro and Wi-Fi.
6. **Dotfiles:** `./bootstrap.sh personalize`.
7. **Data:** `./bootstrap.sh backup` (no `backup_init`, since the repository
   exists), then restore as above. Re-enable the timer only after the restore, so
   the first new snapshot isn't an empty home directory.
8. **Check:** `./bootstrap.sh verify`, then log out and back in.

If the old machine was **stolen**, rotate before restoring:
- Ubuntu Pro: detach it in the dashboard.
- Wi-Fi passphrases: the PSKs were readable by root on that disk. If it wasn't
  encrypted, change them.
- The restic password, if the disk wasn't encrypted: `restic key add` the new one,
  then `restic key remove` the old one.
- Remove the lost machine's SSH keys from GitHub. A lost YubiKey's resident keys:
  remove them too, and re-encrypt the sops files without its recipient
  (`sops updatekeys`).
