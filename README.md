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
./bootstrap.sh secrets       # 4: private config + sops-encrypted secrets (Ubuntu Pro, Wi-Fi), YubiKey-decrypted
./bootstrap.sh personalize   # 5: your dotfiles via chezmoi (DOTFILES_REPO, default <github login>/dotfiles)
```

Any time:

```bash
./bootstrap.sh verify            # read-only health report: PASS / WARNING / FAIL / NOT CONFIGURED / ...
./bootstrap.sh provision --check # what provisioning would change; changes nothing
./bootstrap.sh update-dotfiles   # fetch dotfiles (fast-forward only) and apply
./bootstrap.sh private status    # private config repo: commit, remote, local changes
./bootstrap.sh private update    # fetch, validate, show, confirm, fast-forward
./bootstrap.sh backup            # optional restic backups (docs/backup-and-recovery.md)
```

Log out/in afterwards (docker/wireshark groups, GNOME extensions). Reboot if drivers or microcode were installed; it never reboots for you.
Upgrades are explicit: `./bootstrap.sh upgrade` (apt within the release, Flatpak, GNOME extensions installed by this repo; reports held-back packages, Snap refreshes, newer mise pins and Nerd Fonts releases to review). Provisioning itself never upgrades.

Rules, architecture and conventions live in [AGENTS.md](AGENTS.md).

## What gets installed

Each tool has exactly one source.

| Source | What |
|---|---|
| **APT** | build-essential, git, zsh, tmux, ripgrep, fd, bat, jq, btop, htop, httpie, mkcert, shellcheck, yamllint, ansible-lint, restic, fwupd, lynis, yubikey-manager, pcscd, libfido2, ufw, unattended-upgrades · **vendor repos** (fingerprint-verified keys): gh, mise, Docker, Chrome, Cloudflare WARP · **hardware** (physical machines): CPU microcode, BlueZ, `ubuntu-drivers install` (e.g. NVIDIA) · **desktop**: GNOME Tweaks, GNOME Disks, Wireshark, CUPS, SANE, PipeWire/WirePlumber, ubuntu-restricted-extras (opt-in EULA), fonts (Inter, Noto, Noto CJK, Noto Color Emoji) |
| **mise** (pinned, `/etc/mise/config.toml`) | neovim, tree-sitter, lazygit, lazydocker, starship, fzf, eza, zoxide, delta, atuin, zellij, yq, uv, chezmoi, gitleaks, pre-commit, actionlint, zizmor, bitwarden (`bw`), sops, age, age-plugin-yubikey |
| **Flatpak** | Bruno, Beekeeper Studio, Kate, Bitwarden, Obsidian, Slack, LibreOffice, LocalSend, Flatseal, Extension Manager, Mission Center, Remmina, VLC, Spotify, Pinta |
| other | Ghostty (apt if available, else Snap) · JetBrains Mono Nerd Font (pinned, checksum-verified) · GNOME extensions: Tiling Shell, Caffeine, Blur My Shell (compatible version for your Shell) |

Desktop items install only on graphical machines (`workstation_desktop: auto`).

## Supported platforms

| Tier | Platforms | Tested |
|---|---|---|
| primary | Ubuntu 24.04 (noble), 26.04 (resolute), amd64 | CI containers + manual desktop VM checklist |
| secondary | Debian 12 (bookworm), 13 (trixie), amd64 | CI containers |
| best-effort | derivatives of the above (Mint, Pop!_OS, LMDE) | not tested |
| experimental | arm64 | not tested |

Other releases fail clearly unless you set `workstation_allow_untested_release: true`.
Containers can't test the desktop session, hardware, Flatpak, Snap, ufw or YubiKeys: see [docs/manual-testing.md](docs/manual-testing.md).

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
- **Private, all your machines:** an optional private config repo (below).
- **One machine:** `cp local.yml.example local.yml` (gitignored, auto-loaded). For example, open LocalSend's port with `ufw_rules`, or set `accept_mscorefonts_eula: true`.
- **One-off:** `./bootstrap.sh provision --tags mise --check --diff`, `--skip-tags desktop,docker`, `-e workstation_desktop=false`.

Precedence (later wins): `group_vars/all.yml` < private `config/defaults.yml` < private `config/machines/<profile>.yml` < `local.yml` < `-e`.

## Private configuration repo (optional)

Personal, non-public configuration lives in a separate private Git repo (any host: GitHub, Forgejo, Gitea, plain SSH), checked out **next to** this one as `../workstation-private`. It holds data only: allow-listed settings (`config/`) and sops-encrypted secrets (`secrets/ubuntu-pro.sops.yaml`, `wifi.sops.yaml`, `backups.sops.yaml`). Baseline provisioning never needs it.

```yaml
# local.yml (or WORKSTATION_PRIVATE_REPO / WORKSTATION_MACHINE_PROFILE / WORKSTATION_PRIVATE_DIR)
private_repo: git@git.example.com:you/workstation-private.git
machine_profile: laptop
private_repo_host_fingerprints: ["SHA256:..."]   # only for a host not yet in known_hosts; from a TRUSTED channel
```

- **Cloned only when needed** (`./bootstrap.sh secrets`, asks first on a TTY), staged and validated before it's moved into place. A failed clone leaves nothing behind.
- **Never pulled implicitly.** `./bootstrap.sh private update` fetches, validates the incoming tree, shows the commits, asks, then fast-forwards. Local changes and rewritten history stop it; nothing is forced, and a different remote is never switched to.
- **SSH host keys** are trusted only if already in `known_hosts` or matching a fingerprint you supplied. `ssh-keyscan` output alone is never trusted.
- **Validated, never executed.** `scripts/private_config.py` accepts only the fields in its `SCHEMA`. Private config can't disable ufw or automatic updates, change mise pins or verification, add apt repositories, point at other executables, or contain templates. Errors name the field, never the value. Git hooks are disabled for its checkouts.
- The repo's own README documents layout and schemas. To create one, start from an empty private repo and follow it.

## Secrets

- Encrypted with sops + age to your YubiKey (age-plugin-yubikey) **and** an offline recovery key; stored in the private repo.
- Phase 4 decrypts **only the files needed** for enabled features (an attached Ubuntu Pro token isn't decrypted at all), validates each in memory against its schema, and passes it to Ansible as one environment variable scoped to that `ansible-playbook` process. No facts, no fact cache, no temp files, `no_log` on every consuming task. Check mode never decrypts.
- Without a private repo, `SECRETS_FILE=path/to/file.sops.yaml ./bootstrap.sh secrets` still attaches Ubuntu Pro from a file holding `UBUNTU_PRO_TOKEN`.
- `scripts/check-secrets.py` (pre-commit, CI, bootstrap) rejects any secret file that isn't fully sops-encrypted. `.gitignore` is default-deny under `secrets/`. gitleaks runs in pre-commit **and** CI.
- **Wi-Fi:** NetworkManager stores passphrases in plaintext root-only (`0600`) files under `/etc/NetworkManager/system-connections/`. That's how NetworkManager works; full-disk encryption protects them at rest. Existing profiles with the same SSID are reported, never overwritten; nothing is activated or disconnected.

## Backups and disaster recovery

Optional, encrypted, versioned backups with restic: `./bootstrap.sh backup` (off until configured; never initialises a repository, deletes snapshots or schedules anything unless you ask). Restore steps and the full machine-loss procedure: [docs/backup-and-recovery.md](docs/backup-and-recovery.md).

## Development and CI

```bash
tests/lint.sh                    # shellcheck, yamllint, ansible syntax + ansible-lint, actionlint, regression suites, gitleaks, zizmor
tests/lint.sh regression         # only the cheap isolated regression suites (tests/regression/)
tests/integration.sh debian:12   # clean install, regressions, idempotency in a disposable container (needs Docker, ~8 GB free)
pre-commit run --all-files       # the same checks as git hooks (installed by the `hooks` role)
```

| Workflow | Runs on | What |
|---|---|---|
| `lint` | PRs, push to main | `tests/lint.sh lint`; job `regression`: `tests/lint.sh regression` |
| `security` | PRs, push to main, weekly, manual | gitleaks (full history, redacted), zizmor |
| `integration` | PRs, push to main, weekly, manual | `tests/integration.sh` on Ubuntu 24.04/26.04, Debian 12/13 + aggregate `integration` check |

The integration test receives only tracked files (no `local.yml`, ignored or untracked files, `.git`, or private checkout), with no bind mounts. New files must be `git add`ed to be tested.
CI needs no personal secrets and never touches a real private repo: it uses a synthetic fixture repo, a throwaway age key, a local SSH server and a mock Ubuntu Pro client. Containers can't test desktop/hardware/YubiKey features; use [docs/manual-testing.md](docs/manual-testing.md).
Dependency updates: Dependabot (GitHub Actions) and Renovate (mise pins, Nerd Fonts, CI's mise). Neither automerges.
Recommended repository settings: [docs/github-settings.md](docs/github-settings.md).

## Notes

- ufw is enabled with no inbound openings by default. Ports published by **Docker bypass ufw**; bind local services to `127.0.0.1`.
- Membership of the `docker` group is root-equivalent.
