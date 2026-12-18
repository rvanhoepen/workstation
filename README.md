# workstation

Ansible-driven provisioning for Debian/Ubuntu workstations (also Mint, Pop!_OS, LMDE; amd64/arm64).

```bash
sudo apt install -y git
git clone https://github.com/<you>/workstation.git ~/code/workstation
cd ~/code/workstation
./bootstrap.sh            # phases 1+2: no accounts, no secrets needed
```

Then, optionally and in order:

```bash
./bootstrap.sh identity      # 3: GitHub CLI login, YubiKey FIDO2 SSH keys (asks before each step)
./bootstrap.sh secrets       # 4: sops-encrypted secrets (e.g. Ubuntu Pro), decrypted with your YubiKey
./bootstrap.sh personalize   # 5: your dotfiles via chezmoi (DOTFILES_REPO, default <github login>/dotfiles)
```

Log out/in afterwards (docker/wireshark groups, GNOME extensions). Reboot if drivers or microcode were installed; it never reboots for you.
Upgrades are explicit: `./bootstrap.sh upgrade` (apt within the release, Flatpak, plus a report of newer mise releases to review).

Rules, architecture and conventions live in [AGENTS.md](AGENTS.md).

## What gets installed

Each tool has exactly one source.

| Source | What |
|---|---|
| **APT** | build-essential, git, zsh, tmux, ripgrep, fd, bat, jq, btop, htop, httpie, mkcert, shellcheck, yamllint, ansible-lint, restic, fwupd, lynis, yubikey-manager, pcscd, libfido2, ufw, unattended-upgrades · **vendor repos** (fingerprint-verified keys): gh, mise, Docker, Chrome, Cloudflare WARP · **hardware** (physical machines): CPU microcode, BlueZ, `ubuntu-drivers install` (e.g. NVIDIA) · **desktop**: GNOME Tweaks, GNOME Disks, Wireshark, CUPS, SANE, PipeWire/WirePlumber, ubuntu-restricted-extras (opt-in EULA), fonts (Inter, Noto, Noto CJK, Noto Color Emoji) |
| **mise** (pinned, `/etc/mise/config.toml`) | neovim, tree-sitter, lazygit, lazydocker, starship, fzf, eza, zoxide, delta, atuin, zellij, yq, uv, chezmoi, gitleaks, pre-commit, actionlint, zizmor, bitwarden (`bw`), sops, age, age-plugin-yubikey |
| **Flatpak** | Bruno, Beekeeper Studio, Kate, Bitwarden, Obsidian, Slack, LibreOffice, LocalSend, Flatseal, Extension Manager, Mission Center, Remmina, VLC, Pinta |
| other | Ghostty (apt if available, else Snap) · JetBrains Mono Nerd Font (pinned, checksum-verified) · GNOME extensions: Tiling Shell, Caffeine, Blur My Shell (compatible version for your Shell) |

Desktop items install only on graphical machines (`workstation_desktop: auto`).

## What your dotfiles (chezmoi) should provide

This repo installs software and owns system state; your dotfiles own user configuration:
- `eval "$(mise activate zsh)"` (puts the mise tools on PATH), plus `starship init`, `zoxide init`, `atuin init`, `fzf --zsh`
- git config: `delta` as pager; SSH commit signing (`gpg.format ssh`, `user.signingkey` = your `*_sk` key)
- `~/.config/nvim` (e.g. LazyVim, with `lazy-lock.json` committed), Ghostty config
- GNOME preferences, including which extensions are enabled, e.g. a `run_onchange_` script:
  ```bash
  gsettings set org.gnome.shell enabled-extensions "['tilingshell@ferrarodomenico.com', 'caffeine@patapon.info', 'blur-my-shell@aunetx', 'ubuntu-dock@ubuntu.com']"
  gsettings set org.gnome.shell disabled-extensions "['tiling-assistant@ubuntu.com']"   # conflicts with Tiling Shell
  ```

## Customising

- **All machines:** `group_vars/all.yml` (package lists, `mise_tools` pins, `flatpak_apps`, toggles like `install_docker`).
- **One machine:** `cp local.yml.example local.yml` (gitignored, auto-loaded). For example, open LocalSend's port with `ufw_rules`, or set `accept_mscorefonts_eula: true`.
- **One-off:** `./bootstrap.sh provision --tags mise --check --diff`, `--skip-tags desktop,docker`, `-e workstation_desktop=false`.

## Secrets

- Phase 4 reads `secrets/workstation.sops.yaml` (flat `KEY: value`, e.g. `UBUNTU_PRO_TOKEN`), encrypted to your YubiKey (age-plugin-yubikey) plus an offline recovery key. Set-up steps are in `secrets/.sops.yaml.example`.
- Secrets reach Ansible only as environment variables via `sops exec-env`; tasks use `no_log`.
- `.gitignore` blocks plaintext secrets and keys; gitleaks runs in pre-commit **and** CI.

## Development and CI

```bash
tests/lint.sh                    # shellcheck, yamllint, ansible syntax + ansible-lint, actionlint, gitleaks, zizmor
tests/integration.sh debian:12   # clean install + idempotency in a disposable container (needs Docker, ~8 GB free)
pre-commit run --all-files       # the same checks as git hooks (installed by the `hooks` role)
```

| Workflow | Runs on | What |
|---|---|---|
| `lint` | PRs, push to main | `tests/lint.sh lint` |
| `security` | PRs, push to main, weekly, manual | gitleaks (full history, redacted), zizmor |
| `integration` | PRs, push to main, weekly, manual | `tests/integration.sh` on Ubuntu 24.04/26.04, Debian 12/13 + aggregate `integration` check |

CI needs no personal secrets. Containers can't test desktop/hardware/YubiKey features; use [docs/manual-testing.md](docs/manual-testing.md).
Dependency updates: Dependabot (GitHub Actions) and Renovate (mise pins, Nerd Fonts, CI's mise). Neither automerges.
Recommended repository settings: [docs/github-settings.md](docs/github-settings.md).

## Notes

- ufw is enabled with no inbound openings by default. Ports published by **Docker bypass ufw**; bind local services to `127.0.0.1`.
- Membership of the `docker` group is root-equivalent.
