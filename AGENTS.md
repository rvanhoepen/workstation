# AGENTS.md

Ansible-driven provisioning for Debian/Ubuntu workstations: fresh install → `git clone` → `./bootstrap.sh` → operational.
Read this before changing anything; `README.md` is the user-facing overview.

**Ansible owns system state, chezmoi owns declarative user configuration, and applications own their runtime state.**

## Phases

Provisioning is split into explicit phases, each run on its own: `./bootstrap.sh [phase]`.

| # | Phase | Entry point | Needs | Does |
|---|---|---|---|---|
| 1 | bootstrap | `bootstrap.sh` (`provision`) | sudo | apt prerequisites, installs Ansible |
| 2 | provision | `provision.yml` | sudo | system state + all software. **No secrets, no accounts, no GitHub login.** |
| 3 | identity | `bootstrap.sh identity` (bash, interactive) | YubiKey, TTY | optional `gh auth login`; load FIDO2 SSH key handles; add keys to GitHub |
| 4 | secrets | `bootstrap.sh secrets` → `secrets.yml` | YubiKey, sops file | decrypts with sops, applies secret-dependent config (e.g. Ubuntu Pro) |
| 5 | personalize | `personalize.yml` | dotfiles repo | chezmoi apply, then tools the dotfiles declare |
| – | upgrade | `upgrade.yml` | sudo | explicit upgrades (apt within release, flatpak); reports outdated mise pins |

- `bootstrap.sh` holds only what needs a TTY (sudo, interactive logins, YubiKey PIN/touch). All other logic lives in Ansible.
- Phases 1–2 must succeed on a machine with no personal secrets and no network accounts.
- Later phases may depend on earlier ones, never the reverse.

## Ownership model

### Software: exactly one source per tool

**Never install the same tool through two package managers.**

| Source | Owns | Declared in |
|---|---|---|
| **APT**, distro repos | System utilities, daemons, drivers, microcode, libraries, fonts, GUI tools needing system integration (GNOME Tweaks, Disks, Wireshark) | `base_packages`, `desktop_packages`, role tasks |
| **APT**, vendor repos | Software the vendor ships best as .deb + signed repo: `gh`, `mise`, Docker, Chrome, Cloudflare WARP | one role each, via `roles/apt_repo` |
| **mise** | Dev runtimes and fast-moving / versioned CLI tools (pinned) | `mise_tools` → `/etc/mise/config.toml` |
| **Flatpak** (Flathub) | GUI applications | `flatpak_apps` |

Choosing a source for a new tool:
1. Configuration rather than software? → **chezmoi** (dotfiles repo, not here).
2. GUI app on Flathub that doesn't need deep system access? → **Flatpak**.
3. Dev runtime, or a CLI where recent versions matter, or apt ships the wrong/an old tool (apt `yq` is a different program; apt `fzf` lacks `--zsh`)? → **mise**.
4. Otherwise (system utility, daemon, needs privileges/groups/udev/setuid, drivers) → **APT**, distro repo first, vendor repo only if needed.

Before adding a tool, grep `group_vars/all.yml` and `roles/` to make sure no other source already provides it. When moving a tool between sources, remove it from the old source in the same change.

### Configuration

| Configuration | Owner |
|---|---|
| `/etc/*` system configuration | Ansible |
| systemd system services | Ansible |
| APT repositories and signing keys | Ansible |
| System-wide mise configuration (`/etc/mise/config.toml`) | Ansible |
| GNOME extension *installation* | Ansible |
| Shell configuration | chezmoi |
| Git configuration (incl. signing) | chezmoi |
| `~/.config/*` (incl. `~/.config/mise/config.toml`, nvim) | chezmoi |
| GNOME user preferences (incl. which extensions are enabled) | chezmoi |
| Application-generated state | the application itself |
| Runtime credentials | secrets manager / system keyring |

Ansible must not write to files chezmoi owns, and vice versa.

### Documented exceptions (keep this list short)

- **Ghostty**: apt when `apt-cache policy` shows a candidate (checked at runtime, never assumed from the release number), else **Snap**. This is the repo's only Snap, because Ghostty isn't on Flathub and has no vendor apt repo.
- **Nerd Fonts**: no apt/flatpak package. Pinned GitHub release (`nerd_fonts_version`), verified against the release's `SHA-256.txt`, installed to `~/.local/share/fonts`.
- **GNOME Shell extensions**: from extensions.gnome.org, the canonical source. The role installs only a version EGO lists as compatible with the running Shell major version, and skips with a message otherwise. EGO publishes no checksums or signatures, so integrity relies on HTTPS.
- **Flatpak verification**: availability on Flathub does not mean the vendor maintains the package. `flatpak_apps` marks each app's Flathub verification status; unverified ones are community wrappers.
- **pre-commit hook environments**: hooks use `language: system` to run tools this repo already installs. The only third-party hook repo is pinned to a commit SHA.

## Supply-chain security

- Prefer official distribution repositories and official vendor distribution channels.
- Never execute unreviewed remote scripts (`curl | sh`, `wget | bash`).
- Verify downloaded artifacts against published checksums or signatures where available. Every vendor apt key is checked against a pinned fingerprint before install, and re-checked on every run (`roles/apt_repo`). If a vendor doesn't publish a fingerprint (Cloudflare), say so in a comment and pin the reviewed one.
- Scope APT repository signing keys using `Signed-By`. Never use `apt-key` or disable signature verification.
- Pin security-sensitive tooling and downloaded artifacts to reviewed versions. Avoid floating `latest` versions during provisioning. mise tools are pinned *with an explicit backend* (`aqua:owner/repo`), so a registry change can't silently switch a tool to a third-party plugin.
- Never disable TLS certificate verification to work around installation failures.
- Review mise backends and plugins before introducing them; treat third-party plugins as executable code. Prefer `aqua:`, which verifies checksums plus cosign/SLSA/GitHub attestations when published (enforced via `mise_settings`). Avoid `asdf:`/`vfox:` plugins.
- Do not introduce unofficial PPAs, Flatpak remotes or package repositories without explicit approval.
- Do not automatically execute code from newly cloned repositories without establishing trust. In practice: no automatic plugin syncs (e.g. LazyVim/lazy.nvim); `chezmoi init` runs only in phase 5, against the repo the user explicitly names; `.mise.toml` files in random repos are not auto-trusted.
- Pin CI actions to full commit SHAs, and checkout with `persist-credentials: false`.

## Secrets and identity

- The base provisioning process (phases 1–2) must succeed without access to personal secrets.
- Secret-dependent configuration belongs in a separate, explicitly invoked provisioning stage (phase 4).
- Use SOPS + age for the minimum secrets required to restore a workstation. Prefer hardware-backed YubiKey PIV recipients (`age-plugin-yubikey`) plus an independently secured recovery recipient (see `secrets/.sops.yaml.example`).
- Use hardware-backed FIDO2 SSH keys (`ed25519-sk`) for authentication and Git signing. Never generate, export or copy conventional SSH private keys automatically. Phase 3 only loads resident-key *handles* and asks before every step.
- Use Bitwarden CLI only when necessary. Never unlock the entire password vault during general software installation.
- Secret-handling Ansible tasks must use `no_log: true` and `diff: false`.
- Never pass plaintext secrets through command-line arguments, write them to logs or persist them in temporary files without appropriate protections. Phase 4 passes secrets as environment variables via `sops exec-env`; when a tool needs a file, use a root/user-only `0600` temp file removed in an `always:` block.
- Secret-bearing files must have restrictive permissions (`0600` or stricter).
- Never commit decrypted SOPS files, private age identities, session tokens or recovery credentials. `.gitignore` blocks the common forms; gitleaks runs as a pre-commit hook **and in CI**, since local hooks can be bypassed.
- Encrypted secrets may be committed, but private personal and employer-specific configuration should preferably live in a separate private repository.
- Never modify YubiKey PINs, reset hardware keys or overwrite existing cryptographic identities automatically.

## Safety boundaries

Never perform the following without explicit user approval:

- Remove user files, existing configuration or application data.
- Repartition disks, modify encryption or change bootloader configuration.
- Change Secure Boot, TPM or firmware settings. (`ubuntu-drivers` uses Canonical-signed modules, so Secure Boot is untouched; `fwupd` is installed but never run to flash firmware.)
- Reset authentication credentials or hardware security keys.
- Disable AppArmor, firewall protections or automatic security updates.
- Enable passwordless sudo. (The test container image does this for itself only.)
- Open inbound network ports or enable remotely accessible services. `ufw_rules` is empty by default; openings are per-machine opt-in.
- Automatically reboot or log out the user. Say when a reboot or re-login is needed.
- Perform distribution upgrades. `upgrade.yml` upgrades packages within the installed release only.
- Overwrite existing configuration that is not owned by this repository. Add our own drop-in instead (e.g. `/etc/apt/apt.conf.d/52workstation-auto-upgrades` rather than editing `20auto-upgrades`).

Prefer non-destructive, additive changes. Report configuration conflicts instead of silently overwriting them (e.g. an installed apt key with the wrong fingerprint fails the run; it is never replaced).

Also note: Docker-published container ports bypass ufw rules (Docker inserts iptables rules ahead of ufw). Bind local services to `127.0.0.1`.

## Engineering rules

| Area | Rule |
|---|---|
| Idempotency | Repeated runs with identical inputs and unchanged upstream package state report `changed=0`. Explicit upgrades may report changes. |
| Versioning | Distinguish reproducible installation (provisioning installs pinned / present versions, never upgrades) from explicit upgrades (`upgrade.yml`, bumping pins). |
| Handlers | Restart services only when relevant configuration changes. |
| Downloads | Verify checksums or signatures where available. |
| Check mode | Never execute mutating commands during check mode. Read-only queries set `check_mode: false` so `--check` still reports correctly. |
| Unsupported platforms | Fail clearly instead of guessing compatibility (`tasks/platform.yml` asserts distro and arch). |
| Error handling | Never use `ignore_errors: true`. Use `failed_when` with a comment explaining why a non-zero exit is expected. |
| File permissions | Declare owner, group and mode explicitly for managed files (`root:root` for system files). |
| Shell commands | Prefer `command` (with `argv`) over `shell` unless shell features are required. |
| Temporary files | Clean up temp files in `always:` blocks, so sensitive ones are removed even when tasks fail. |
| Dependencies | Do not introduce new dependencies without a clear justification (comment it where declared). |

Ansible specifics:
- **Run as the user.** Plays have `become: false`, and tasks add `become: true` only where root is needed. Use `ansible_user_id` and `ansible_env.HOME`.
- **Compatibility floor: ansible-core 2.14** (Debian 12's apt `ansible`). Avoid `deb822_repository` and `systemd_service` (2.15) and `meta: end_role` (2.18). Use only `ansible.builtin.*` and `community.general.*` (bundled with apt `ansible`). No Galaxy requirements unless unavoidable.
- **Fully qualified module names.** Every role has a tag of the same name. Optional features get an `install_*` toggle in `group_vars/all.yml`.
- **Vendor apt repos** go through `roles/apt_repo` with `key_fingerprints`. Key paths and source file names must match the vendor's docs, so machines set up by hand don't hit `Signed-By` conflicts. Use `deb_arch`/`distro_codename`; never hardcode `amd64`/`noble` unless the vendor ships a single arch (Chrome).
- **Distro identity:** use `distro_id`/`distro_codename` (handles Mint/Pop!_OS/LMDE via `ID_LIKE`/`UBUNTU_CODENAME`), not `ansible_distribution*`.
- **Desktop-only roles** are gated by `is_desktop` and tagged `desktop` plus their own tag. Hardware roles are skipped when `ansible_virtualization_role == 'guest'`.
- **mise tools in Ansible:** run them via `mise exec -- <tool>`; don't assume shims or `mise activate`.
- **No interactive prompts in Ansible.** Anything needing a TTY goes in `bootstrap.sh` and must refuse to run (or skip) without one.
- Gotchas: `ansible_managed` exists only in templates (write a literal comment in `copy: content:`); `.gitignore` has no inline comments; ansible-lint's `name[template]` wants Jinja only at the end of task names.

## Testing and CI

Run these before declaring work done. CI runs exactly the same scripts.

| Check | Local command | CI workflow (job) |
|---|---|---|
| ShellCheck, yamllint, Ansible syntax, ansible-lint (`production`), actionlint | `tests/lint.sh lint` | `lint.yml` (`lint`) |
| Gitleaks over full history (redacted) | `tests/lint.sh security-gitleaks` | `security.yml` (`gitleaks`) |
| zizmor workflow audit | `tests/lint.sh security-zizmor` | `security.yml` (`zizmor`) |
| Clean install, assertions, idempotency | `tests/integration.sh [image]` | `integration.yml` (`install (<image>)` → aggregate `integration`) |

- **Tool versions.** apt linters come from `base_packages`; actionlint, zizmor and gitleaks run via `mise exec <backend>@<pin>` using the pins in `group_vars/all.yml`. Never add a second, test-only tool inventory. CI installs mise itself with `tests/ci-install-mise.sh` (pinned, GPG-signature-verified).
- **Integration test** (`tests/integration.sh`), in a disposable container (non-root user; passwordless sudo exists only in that image), with stdin closed and no secrets:
  - Runs provision ×2, the vendor desktop repos (Chrome/WARP) ×2, phase 4 with a throwaway age key and a synthetic token (asserting the value never reaches logs), and phase 5 ×2 with `tests/fixtures/dotfiles`.
  - Asserts: `failed=0 unreachable=0`; the second run is `changed=0`; distro detection; every `base_packages` entry and every `mise_tools` pin installed (read from `group_vars`); managed-file owner/mode; toggles; and that no auth is needed.
  - Prints a **NOT TESTED** list. Never report those items as passing.
- **Idempotency** means `changed=0` on repeat runs with identical inputs and unchanged upstream state. Fix non-idempotent tasks; never paper over them with `changed_when: false`.
- **Matrix:** `ubuntu:24.04`, `ubuntu:26.04`, `debian:12` (ansible-core 2.14 floor), `debian:13`. The images are deliberately unpinned, so the weekly scheduled run tests what a fresh install gets today.
- **Workflow rules:**
  - `permissions: contents: read` at the top level; widen per job only when needed.
  - Actions pinned to full SHAs with a `# vX.Y.Z` comment; `persist-credentials: false`.
  - Pass untrusted or matrix values through `env:`, never `${{ }}` inside `run:`. No `pull_request_target`.
  - `timeout-minutes` on every job; concurrency cancels superseded PR runs only.
  - CI uses zero personal secrets (only the read-only `github.token`).
- **Dependency updates:** Dependabot handles GitHub Actions only. Renovate (`renovate.json`, custom regex managers) handles mise pins, `nerd_fonts_version` and CI's `MISE_VERSION`. Never configure both for the same dependency, and never enable automerge.
- **Exceptions must be narrow and justified in place:**
  - `.ansible-lint` skips only `var-naming[no-role-prefix]` (explained there).
  - One `# noqa: command-instead-of-module` (`systemctl get-default` has no module equivalent).
  - One `gitleaks:allow` on a public key fingerprint.
- **Check free disk space first.** `tests/integration.sh` refuses below `MIN_FREE_GB` (default 8). It only removes its own container/image and never prunes shared Docker state.
- **Containers can't test** desktop sessions, Flatpak, GNOME, Snap, ufw, the Docker daemon, hardware, YubiKey, interactive auth or Ubuntu Pro. Use `docs/manual-testing.md`, and say explicitly what was not verified.
- Recommended repo settings and the required check names are in `docs/github-settings.md`. Don't change remote settings without approval.
