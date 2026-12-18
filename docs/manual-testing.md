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
| Fonts | Inter, Noto, Noto CJK, emoji present (`fc-list`); JetBrains Mono Nerd Font in `~/.local/share/fonts/NerdFonts` with `.version` | `desktop` |
| GNOME extensions | Tiling Shell, Caffeine, Blur My Shell installed under `~/.local/share/gnome-shell/extensions`; incompatible Shell versions are skipped with a message; enabling happens via dotfiles | `gnome`, phase 5 |
| Ghostty | 24.04: installed via Snap; 26.04+: via apt (check `apt-cache policy ghostty` was honoured) | `ghostty` |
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
| sops + YubiKey | Decrypt `secrets/workstation.sops.yaml` with the YubiKey PIV identity (PIN + touch) | phase 4 |
| Ubuntu Pro | `./bootstrap.sh secrets` attaches; `pro status` shows attached; token not in any log/shell history | phase 4 (`ubuntu_pro`) |
| Re-run | Second `./bootstrap.sh` on the VM reports `changed=0` (with the desktop roles included) | all |

Also out of scope for automation entirely (never automated; see AGENTS.md safety
boundaries): Secure Boot/MOK changes, full-disk encryption, firmware flashing.

## Future: automated VM testing

Scheduled full-system VM runs (e.g. a nested-virt runner booting a desktop image
and running the playbook, then the checklist above) would cover most of this table.
Not implemented yet.
