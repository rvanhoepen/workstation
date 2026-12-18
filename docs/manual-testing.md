# Manual / VM testing checklist

Container CI (`tests/integration.sh`) can't exercise the features below. Before
merging a change that touches one of them, test it on a real machine or a full VM
(e.g. a GNOME desktop install in virt-manager/GNOME Boxes), and record what you
verified in the PR. **Untested is not the same as passed.** Say "not verified"
when that's the case.

Suggested VM: fresh Ubuntu 24.04 (and/or 26.04) Desktop, normal user with sudo,
snapshot before running `./bootstrap.sh`.

| Area | What to verify | Roles / phase |
|---|---|---|
| Desktop detection | `desktop=True` in the platform summary on a graphical install | `tasks/platform.yml` |
| Flatpak | Flathub remote added; every `flatpak_apps` entry installed and launches | `desktop` |
| Snap apps | Spotify, Slack, VLC installed as Snaps from the pinned publishers and launch; an app already installed via apt/Flatpak (e.g. apt `vlc`) is reported with migration steps, **not** installed twice; a changed publisher in `snap_apps` fails with `WORKSTATION_SNAP_PUBLISHER` | `snaps` |
| Fonts | Inter, Noto, Noto CJK, emoji present (`fc-list`); JetBrains Mono Nerd Font in `~/.local/share/fonts/NerdFonts` with `.version` | `desktop` |
| GNOME extensions | Tiling Shell, Caffeine, Blur My Shell installed under `~/.local/share/gnome-shell/extensions`; incompatible Shell versions are skipped with a message; enabling happens via dotfiles | `gnome`, phase 5 |
| Ghostty | 24.04: installed via Snap; 26.04+: via apt (check `apt-cache policy ghostty` was honoured); `ghostty_method` contradicting an existing install fails with migration steps | `ghostty` |
| Chrome / WARP | Launch Chrome; `warp-cli status` works; no duplicate apt sources (`apt update` prints no "configured multiple times") | `chrome`, `warp` |
| Wireshark | Capture works as the user after re-login (`wireshark` group) | `wireshark` |
| Printing / scanning | CUPS web UI on `localhost:631`; `scanimage -L` sees a network scanner | `desktop` |
| Audio | PipeWire running (`wpctl status`); Bluetooth headset connects with audio | `desktop`, `hardware` |
| ufw | `sudo ufw status verbose`: active, deny incoming, only `ufw_rules` open | `security` (tag `firewall`) |
| Docker daemon | `docker run --rm hello-world` after re-login; published ports bypass ufw (expected, documented) | `docker` |
| Hardware | Microcode package for the CPU vendor; `ubuntu-drivers install` on an NVIDIA machine, reboot, `nvidia-smi`; Secure Boot still enabled (`mokutil --sb-state`) | `hardware` |
| Unattended upgrades | `apt-config dump | grep Periodic` shows our drop-in values | `security` |
| YubiKey | `ykman list`; phase 3 loads resident FIDO2 key handles; `ssh -T git@github.com` with the key | phase 3 |
| GitHub auth | `./bootstrap.sh identity` interactive login; keys added as auth + signing | phase 3 |
| sops + YubiKey | `./bootstrap.sh secrets` decrypts the private repo's files with the YubiKey PIV identity (PIN + touch), only those needed; the offline recovery identity decrypts too | phase 4 |
| Private repo over SSH | First `./bootstrap.sh secrets` with `private_repo` set: an unknown host is refused until its fingerprint is confirmed (`identity` or `private_repo_host_fingerprints`); clone asks first; `private status` / `private update` behave as documented | phase 4 |
| Ubuntu Pro | `./bootstrap.sh secrets` attaches (real client); `pro status` shows attached; second run doesn't decrypt the token; token not in any log/shell history | phase 4 (`ubuntu_pro`) |
| Wi-Fi profiles | `secrets/wifi.sops.yaml` networks appear in `nmcli connection show` as `workstation-<id>` (root `0600` files); a network with the same SSID added by hand is reported, not overwritten; nothing disconnects; connecting works on a second machine (portable profile) | phase 4 (`network_profiles`) |
| Secrets tool | `./bootstrap.sh secret wifi-import` lists saved networks (SSIDs only), imports the chosen ones (asks for sudo if needed), YubiKey touch to merge; `secret show wifi` masks passphrases; `git diff --stat` in the private repo shows only the encrypted file | `scripts/manage-secrets.py` |
| Backups | `./bootstrap.sh backup -e backup_init=true` against a real target (USB disk/SFTP); `systemctl start workstation-backup`; timer listed in `systemctl list-timers` only with `backup_timer_enable`; restore a file per `docs/backup-and-recovery.md`; `verify` shows the last success | `backup` |
| Disaster recovery | On a wiped VM: follow `docs/backup-and-recovery.md` end to end, including with the recovery key instead of the YubiKey | all |
| verify | `./bootstrap.sh verify` on the provisioned VM: no FAIL; WARNINGs explained (e.g. reboot pending); no SSIDs, serials or URLs in the output | `scripts/verify.py` |
| Re-run | Second `./bootstrap.sh` on the VM reports `changed=0` (with the desktop roles included) | all |
| Check mode on the desktop | `./bootstrap.sh provision --check --diff` on the provisioned VM reports `changed=0` and changes nothing | all |

Also out of scope for automation entirely (never automated; see AGENTS.md safety
boundaries): Secure Boot/MOK changes, full-disk encryption, firmware flashing.

## Future: automated VM testing

Scheduled full-system VM runs (e.g. a nested-virt runner booting a desktop image
and running the playbook, then the checklist above) would cover most of this table.
Not implemented yet.
