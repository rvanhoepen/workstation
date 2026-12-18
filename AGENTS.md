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
| 4 | secrets | `bootstrap.sh secrets` → `configure-secrets.yml` | private repo (or `SECRETS_FILE`), YubiKey | clones the private repo if absent; decrypts only the needed sops files; Ubuntu Pro, Wi-Fi profiles |
| 5 | personalize | `personalize.yml` | dotfiles repo | chezmoi apply, then tools the dotfiles declare (`update-dotfiles`: fast-forward first) |
| – | upgrade | `upgrade.yml` | sudo | explicit upgrades (apt within release, Flatpak, GNOME extensions); reports outdated pins and Snap refreshes |
| – | backup | `bootstrap.sh backup` → `backup.yml` | private repo, YubiKey | optional restic backups (off until configured) |
| – | verify | `scripts/verify.py` | nothing | read-only health report |
| – | private status/update | `bootstrap.sh` | Git host access | private checkout status; explicit fast-forward update |
| – | secret ... | `scripts/manage-secrets.py` | private repo, YubiKey | edits the private repo's encrypted secrets (Wi-Fi import, tokens); never commits, never run by provisioning |

- `bootstrap.sh` holds what needs a TTY (sudo, interactive logins, YubiKey PIN/touch) and the secret/private-repo plumbing that must happen outside Ansible (decryption, clone/update). All other system logic lives in Ansible.
- Python helpers in `scripts/` (`private_config.py`, `check-secrets.py`, `manage-secrets.py`, `verify.py`) and role `files/` run with **`/usr/bin/python3`** (apt `python3-yaml`), never `python3` from PATH: a user's mise-managed Python lacks the modules.
- **Check mode** (`--check`/`-C`) changes nothing: no apt update, no installs, no clone, no `known_hosts` entry, no decryption. Tasks whose prerequisites would only be installed report what they would do.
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
| **Flatpak** (Flathub) | GUI applications whose Flatpak is **vendor-verified** on Flathub | `flatpak_apps` |
| **Snap** (Snap Store) | GUI applications without a verified Flatpak, from the vendor's own (Store-verified) publisher account, e.g. Spotify, Slack, VLC | `snap_apps` (publisher pinned and checked), `roles/snaps` |

Choosing a source for a new tool:
1. Configuration rather than software? → **chezmoi** (dotfiles repo, not here).
2. GUI app that needs system integration (groups, setuid, udev, daemons: Wireshark, GNOME Disks)? → **APT**.
3. GUI app with a **verified** Flatpak (`curl -s https://flathub.org/api/v2/verification/<id>/status`)? → **Flatpak**.
4. GUI app whose Flatpak is unverified (community wrapper)? Evaluate it individually: the vendor's **official Snap** (`snap info <name>`: publisher marked `**`/✓) → **Snap**; no official Snap → **APT** (distro, or the vendor's signed repo).
5. Dev runtime, or a CLI where recent versions matter, or apt ships the wrong/an old tool (apt `yq` is a different program; apt `fzf` lacks `--zsh`)? → **mise**.
6. Otherwise (system utility, daemon, needs privileges/groups/udev/setuid, drivers) → **APT**, distro repo first, vendor repo only if needed.

When an app is already installed from a different source than the one declared, roles report it with migration steps and do **not** install a second copy (Ghostty, `snap_apps`).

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

- **Ghostty**: apt when `apt-cache policy` shows a candidate (checked at runtime, never assumed from the release number), else **Snap** (not on Flathub, no vendor apt repo). Lives in its own role, not `snap_apps`, because of that apt/Snap choice.
- **Nerd Fonts**: no apt/flatpak package. Pinned GitHub release (`nerd_fonts_version`), verified against a SHA-256 pinned **in this repo** (`nerd_fonts_sha256`; the release's own `SHA-256.txt` comes from the same place as the archive, so it proves nothing). Staged, then swapped in atomically, into `~/.local/share/fonts`; a failed download or checksum leaves the installed version intact.
- **GNOME Shell extensions**: from extensions.gnome.org, the canonical source. The role installs only a version EGO lists as compatible with the running Shell major version, and skips with a message otherwise. EGO publishes no checksums or signatures, so integrity relies on HTTPS.
- **Flatpak verification**: availability on Flathub does not mean the vendor maintains the package. `flatpak_apps` marks each app's Flathub verification status. Unverified ones that remain (e.g. Beekeeper Studio) were evaluated individually; prefer moving them to an official Snap or APT.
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
- Use SOPS + age for the minimum secrets required to restore a workstation. Prefer hardware-backed YubiKey PIV recipients (`age-plugin-yubikey`) plus an independently secured recovery recipient (the private repo's `.sops.yaml.example`).
- Use hardware-backed FIDO2 SSH keys (`ed25519-sk`) for authentication and Git signing. Never generate, export or copy conventional SSH private keys automatically. Phase 3 only loads resident-key *handles* and asks before every step.
- Use Bitwarden CLI only when necessary. Never unlock the entire password vault during general software installation.
- Secret-handling Ansible tasks must use `no_log: true` and `diff: false`.
- Never pass plaintext secrets through command-line arguments, write them to logs or persist them in temporary files without appropriate protections. Phase 4 decrypts only the files needed for enabled features (`sops decrypt` into memory), validates each against its schema, and passes it as one `WORKSTATION_SECRET_*` variable scoped to that `ansible-playbook` process. Roles read it through lazy role vars, never facts (`ansible_env` is not gathered). When a tool needs a file, use a root/user-only `0600` temp file removed in an `always:` block. `scripts/manage-secrets.py` edits secret files the same way: decrypt to a pipe, encrypt from stdin.
- Secret-bearing files must have restrictive permissions (`0600` or stricter).
- Never commit decrypted SOPS files, private age identities, session tokens or recovery credentials. `.gitignore` blocks the common forms; gitleaks runs as a pre-commit hook **and in CI**, since local hooks can be bypassed.
- Encrypted secrets may be committed, but private personal and employer-specific configuration lives in the separate private repository (below), never in this one.
- Never modify YubiKey PINs, reset hardware keys or overwrite existing cryptographic identities automatically.

## Private configuration repo (`workstation-private`)

Optional companion repo, checked out **next to** this one (`../workstation-private`, or `private_dir`); never inside it, never a submodule. It holds **data only**: `config/defaults.yml`, `config/machines/<profile>.yml` and `secrets/{ubuntu-pro,wifi,backups}.sops.yaml`. Its own `AGENTS.md` and `README.md` describe it.

- **Settings:** `private_repo`, `private_dir`, `machine_profile`, plus `private_repo_host_fingerprints`. Read from env `WORKSTATION_PRIVATE_REPO`/`_DIR`/`WORKSTATION_MACHINE_PROFILE`, then `local.yml`, then `group_vars`. Never hardcode URLs, users, hosts or IPs in this repo; no credentials in URLs (rejected).
- **Precedence**, later wins: `group_vars/all.yml` < private `config/defaults.yml` < private `config/machines/<profile>.yml` < `local.yml` < `-e`.
- **Validated, never executed:** `scripts/private_config.py` allow-lists fields (`SCHEMA`) and top-level entries, checks types, and rejects templates. Private config can't touch ufw, unattended upgrades, mise pins or settings, apt repos, executable paths or `ansible_*`. Adding a field means changing the schema, the role and the tests here first. Its git hooks are disabled; bootstrap never runs anything from it.
- **Lifecycle:** cloned only by `./bootstrap.sh secrets` when absent (staged, validated, then moved into place). Provisioning applies the existing checkout and never pulls. `./bootstrap.sh private update` fetches, validates the incoming tree, shows it, asks, and fast-forwards; it stops on local changes, divergence or a different remote, and never forces.
- **SSH host trust:** a host is trusted only if already in `known_hosts` or if it matches a fingerprint from a trusted channel. `ssh-keyscan` alone is never proof. `StrictHostKeyChecking=yes` is always set.
- **When working on this repo**, also keep the private checkout current, fast-forward only (`./bootstrap.sh private update`, or `git -C ../workstation-private pull --ff-only`). Report divergence instead of resolving it. Never decrypt, print or create plaintext secrets; editing them is the user's job (`./bootstrap.sh secret ...` with their YubiKey).
- **CI never uses the real private repo**: synthetic fixtures (`tests/fixtures/private`), a throwaway age key, a local SSH server and a mock Pro client.
- **Wi-Fi:** NetworkManager keyfiles, root `0600`, portable (no interface or MAC binding), WPA2/WPA3 personal only. Conflicts with existing profiles are reported; nothing is overwritten, activated or disconnected. NetworkManager keeps PSKs in plaintext root-only files; that's documented, not worked around.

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
- **mise tools in Ansible:** never a bare `mise exec -- <tool>`. It loads the user's and every parent directory's mise config and **auto-installs their tools**, so provisioning would install whatever the user pinned. Resolve the baseline binary with `mise exec <backend>@<pin> -- sh -c 'command -v <tool>'` from `chdir: /`, with `MISE_GLOBAL_CONFIG_FILE=/etc/mise/config.toml` and `MISE_EXEC_AUTO_INSTALL=false`, then run that path (`roles/hooks`, `roles/dotfiles`). Installs go through `roles/mise/tasks/install.yml`. Don't assume shims or `mise activate`.
- **No interactive prompts in Ansible.** Anything needing a TTY goes in `bootstrap.sh` and must refuse to run (or skip) without one.
- Gotchas: `ansible_managed` exists only in templates (write a literal comment in `copy: content:`); `.gitignore` has no inline comments; ansible-lint's `name[template]` wants Jinja only at the end of task names.

## Testing and CI

Run these before declaring work done. CI runs exactly the same scripts.

| Check | Local command | CI workflow (job) |
|---|---|---|
| ShellCheck, yamllint, Ansible/Python syntax, secret-file structure, ansible-lint (`production`), actionlint | `tests/lint.sh lint` | `lint.yml` (`lint`) |
| Regression suites (apt keyring verification, secret files, private config schema, secrets tool, test-export isolation) | `tests/lint.sh regression` | `lint.yml` (`regression`) |
| Gitleaks over full history (redacted) | `tests/lint.sh security-gitleaks` | `security.yml` (`gitleaks`) |
| zizmor workflow audit | `tests/lint.sh security-zizmor` | `security.yml` (`zizmor`) |
| Clean install, assertions, idempotency | `tests/integration.sh [image]` | `integration.yml` (`install (<image>)` → aggregate `integration`) |

- **Tool versions.** apt linters come from `base_packages`; actionlint, zizmor and gitleaks run via `mise exec <backend>@<pin>` using the pins in `group_vars/all.yml`. Never add a second, test-only tool inventory. CI installs mise itself with `tests/ci-install-mise.sh` (pinned, GPG-signature-verified).
- **Integration test** (`tests/integration.sh`), in a disposable container (non-root user; passwordless sudo exists only in that image), with stdin closed and no secrets:
  - The container gets a **sanitized export**: tracked files only, with working-tree content (`--export`). No `local.yml`, no ignored or untracked files, no `.git`, no private checkout, no bind mounts, no Docker socket. New files must be `git add`ed to be tested.
  - Runs: check mode (missing prerequisites, fresh machine, provisioned machine, each with a filesystem snapshot comparison); provision ×2; keyring tampering; vendor desktop repos ×2; Ghostty source handling; Nerd Font and GNOME extension installs against a mock extensions.gnome.org, including failure recovery; phase 4 against a local SSH Git server with a synthetic private repo, throwaway age key, mock Pro client and Wi-Fi profiles; private repo lifecycle; backups with a local restic repository; phase 5 chezmoi cases; `verify`.
  - Asserts: `failed=0 unreachable=0`; repeat runs `changed=0`; distro detection and tier; every `base_packages` entry and `mise_tools` pin installed, isolated from a hostile user mise config; managed-file owner/mode; toggles; specific error markers for every refusal; synthetic secrets never in logs (including `-vvv`).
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
- **Regression tests** assert the specific outcome: exit status **and** an error marker (whitespace-insensitive, since Ansible wraps messages). Absence checks distinguish "not found" from grep errors. A suite that couldn't resolve a pin or fixture fails; it never silently passes.
- **Containers can't test** desktop sessions, Flatpak, GNOME Shell, Snap, ufw, the Docker daemon, hardware, YubiKey, interactive auth, real NetworkManager, systemd timers or real Ubuntu Pro. Use `docs/manual-testing.md`, and say explicitly what was not verified.
- Recommended repo settings and the required check names are in `docs/github-settings.md`. Don't change remote settings without approval.
