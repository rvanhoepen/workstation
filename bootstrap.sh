#!/usr/bin/env bash
#
# Workstation provisioning for Debian/Ubuntu, in explicit phases.
#
#   sudo apt install -y git
#   git clone <this repo> ~/code/workstation && cd ~/code/workstation
#   ./bootstrap.sh                 # phases 1+2: needs no accounts and no secrets
#
# Usage: ./bootstrap.sh [PHASE] [ANSIBLE-PLAYBOOK ARGS...]
#
# Phases:
#   provision        (default) 1: install Ansible  2: system + software (provision.yml)
#   identity         3: GitHub CLI login (optional), FIDO2 SSH key handles from security
#                       keys, trusted SSH host keys for your Git servers (interactive)
#   secrets          4: get the private config repo if configured (clone only if missing),
#                       decrypt only the needed sops files, apply configure-secrets.yml
#   personalize      5: apply your dotfiles with chezmoi (first run: clone them)
#   update-dotfiles  5: fetch newer dotfiles (fast-forward only), then apply
#   private status   show the private checkout's remote and commit
#   private update   fetch, show and fast-forward the private checkout (never forced)
#   secret ...       edit the private repo's ENCRYPTED secrets (nothing is committed):
#                      secret wifi-import            import Wi-Fi networks saved on this machine
#                      secret set ubuntu-pro         token via a hidden prompt
#                      secret set backups-password [--generate]
#                      secret set|unset backups-env NAME
#                      secret show ubuntu-pro|wifi|backups   values masked
#   upgrade          explicit upgrades: apt (within release), Flatpak, GNOME extensions;
#                    reports newer mise / Nerd Fonts releases than the pins
#   backup           optional restic backups (backup.yml); credentials from secrets
#   verify           read-only health report (no sudo, no changes, no network)
#
# Extra arguments go to ansible-playbook, e.g.
#   ./bootstrap.sh provision --check --diff      # dry run: installs nothing, not even Ansible
#   ./bootstrap.sh provision --tags mise
#   ./bootstrap.sh provision --skip-tags desktop,docker
#
# Configuration precedence, lowest first (later wins):
#   1. group_vars/all.yml                         public defaults
#   2. <private>/config/defaults.yml              private defaults (schema-validated)
#   3. <private>/config/machines/<profile>.yml    explicit machine profile (schema-validated)
#   4. local.yml                                  this checkout only, gitignored
#   5. -e on the command line
# private_repo / private_dir / machine_profile themselves come from (highest first):
#   WORKSTATION_PRIVATE_REPO / WORKSTATION_PRIVATE_DIR / WORKSTATION_MACHINE_PROFILE,
#   then local.yml, then group_vars/all.yml.
#
# Other environment:
#   DOTFILES_REPO   chezmoi source for the first `personalize` ("user/repo" or URL).
#   SECRETS_FILE    without a private repo: a local sops file with UBUNTU_PRO_TOKEN.
#
# Every phase is idempotent and safe to re-run.
set -Eeuo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_DIR"

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m!!  %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mxx  %s\033[0m\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^set -Eeuo/{/^set -Eeuo/d; s/^# \{0,1\}//; p}' "$0"; }
interactive() { [[ -t 0 && -t 1 ]]; }
confirm() { local reply; read -r -p "$1 [y/N] " reply; [[ $reply == [yY]* ]]; }

PHASE=provision
SUBCOMMAND=""
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  provision|identity|secrets|personalize|update-dotfiles|upgrade|backup|verify) PHASE=$1; shift ;;
  secret)
    PHASE=secret; shift
    [[ -n ${1:-} && ${1:-} != -* ]] || die "Usage: ./bootstrap.sh secret wifi-import|set|unset|show ... (see --help)" ;;
  private)
    PHASE=private; shift
    case "${1:-}" in status|update) SUBCOMMAND=$1; shift ;; *) die "Usage: ./bootstrap.sh private status|update" ;; esac ;;
  ""|-*) ;;
  *) die "Unknown phase '$1'. See --help." ;;
esac
ANSIBLE_ARGS=("$@")

# --check / -C (also in short-option clusters like -CD): a dry run. Nothing is
# installed or updated, not even Ansible or the apt index; nothing is decrypted.
CHECK_MODE=false
for _a in "${ANSIBLE_ARGS[@]}"; do
  [[ $_a == --check || $_a =~ ^-[A-Za-z]*C[A-Za-z]*$ ]] && CHECK_MODE=true
done

# --- Sanity checks ---------------------------------------------------------------
[[ $EUID -ne 0 ]] || die "Run as your normal user, not root (sudo is used where needed)."
command -v apt-get >/dev/null || die "apt-get not found: this repo targets Debian/Ubuntu."
command -v sudo >/dev/null    || die "sudo not found. As root: apt install sudo && usermod -aG sudo $USER, then log in again."

# --- Cleanup: sudo keepalive and temp files, on success, failure and signals -------
SUDO_KEEPALIVE_PID=""
TMP_PATHS=()
cleanup() {
  [[ -n $SUDO_KEEPALIVE_PID ]] && kill "$SUDO_KEEPALIVE_PID" 2>/dev/null
  ((${#TMP_PATHS[@]})) && rm -rf -- "${TMP_PATHS[@]}"
  return 0
}
trap cleanup EXIT                # runs on normal exit and on `set -e` failures
trap 'exit 130' INT              # turn signals into an exit so the EXIT trap fires
trap 'exit 143' TERM
need_sudo() {
  log "Requesting sudo (asked once for this run)"
  sudo -n true 2>/dev/null || sudo -v
  # Also exits on its own if this script dies without running the trap (e.g. SIGKILL).
  ( while sleep 50; do kill -0 "$$" 2>/dev/null || exit; sudo -n true || exit; done ) 2>/dev/null &
  SUDO_KEEPALIVE_PID=$!
}
# One private (0700) temp dir per run, removed on exit; all temp paths live inside it.
SESSION_TMP="$(mktemp -d)"
TMP_PATHS+=("$SESSION_TMP")

# Always the system interpreter: `python3` on PATH may be a user runtime (e.g. a
# mise-managed Python) without python3-yaml, or with different modules.
PYTHON=/usr/bin/python3
have_python_yaml() { "$PYTHON" -c 'import yaml' 2>/dev/null; }
pcfg() { "$PYTHON" "$REPO_DIR/scripts/private_config.py" "$@"; }

# --- Configuration ------------------------------------------------------------------
# get VAR: value from group_vars/all.yml, then the validated private config, then local.yml.
CONFIG_FILES=(group_vars/all.yml)
get() { pcfg get "$1" "${CONFIG_FILES[@]}"; }

setting() {  # setting ENV_NAME VAR: environment beats local.yml beats group_vars
  local env_value="${!1:-}"
  if [[ -n $env_value ]]; then echo "$env_value"; return; fi
  local files=(group_vars/all.yml); [[ -f local.yml ]] && files+=(local.yml)
  pcfg get "$2" "${files[@]}"
}

PRIVATE_REPO="" PRIVATE_DIR="" MACHINE_PROFILE="" PRIVATE_CONFIG_JSON=""
resolve_settings() {  # needs python3-yaml (installed in phase 1)
  if have_python_yaml; then
    PRIVATE_REPO="$(setting WORKSTATION_PRIVATE_REPO private_repo)"
    PRIVATE_DIR="$(setting WORKSTATION_PRIVATE_DIR private_dir)"
    MACHINE_PROFILE="$(setting WORKSTATION_MACHINE_PROFILE machine_profile)"
  fi
  # Outside this checkout by default, never inside it.
  PRIVATE_DIR="$(realpath -m -- "${PRIVATE_DIR:-$REPO_DIR/../workstation-private}")"
  case "$PRIVATE_DIR/" in "$REPO_DIR"/*) die "private_dir must be outside this repository ($PRIVATE_DIR)." ;; esac
  export WORKSTATION_PRIVATE_DIR="$PRIVATE_DIR"
}
resolve_settings

# Validate the private checkout's config against the schema and turn it into one
# vars file (only supported fields). Applied as-is: never pulled here.
load_private_config() {
  if [[ ! -d $PRIVATE_DIR/.git ]]; then
    [[ -z $MACHINE_PROFILE ]] || die "WORKSTATION_PRIVATE_PROFILE_UNKNOWN: machine_profile '$MACHINE_PROFILE' is set but there is no private checkout at $PRIVATE_DIR."
    return 0
  fi
  PRIVATE_CONFIG_JSON="$SESSION_TMP/private-config.json"
  pcfg load-config "$PRIVATE_DIR" "$MACHINE_PROFILE" "$PRIVATE_CONFIG_JSON" \
    || die "WORKSTATION_PRIVATE_CONFIG_INVALID: the private config in $PRIVATE_DIR was rejected (see above). Nothing was applied."
  CONFIG_FILES=(group_vars/all.yml "$PRIVATE_CONFIG_JSON")
  echo "Using private config from $PRIVATE_DIR${MACHINE_PROFILE:+ (machine profile: $MACHINE_PROFILE)} at $(git -C "$PRIVATE_DIR" rev-parse --short HEAD)"
}

apply_overrides() {
  local extra=()
  [[ -n $PRIVATE_CONFIG_JSON ]] && extra+=(-e "@$PRIVATE_CONFIG_JSON")
  if [[ -f local.yml ]]; then
    echo "Using per-machine overrides from local.yml"
    extra+=(-e @local.yml)
    CONFIG_FILES+=(local.yml)
  fi
  ANSIBLE_ARGS=("${extra[@]}" "${ANSIBLE_ARGS[@]}")
}

playbook() { ansible-playbook "$1" "${ANSIBLE_ARGS[@]}"; }

pin() { "$PYTHON" -c 'import sys, yaml; print(yaml.safe_load(open("group_vars/all.yml"))["mise_tools"][sys.argv[1]])' "$1"; }

# Security-sensitive tools at exactly the pinned versions, with only the system mise
# config loaded: a user or project mise config can't swap versions or weaken settings.
pinned_secrets_tools() {
  local specs=() s
  for s in aqua:getsops/sops aqua:FiloSottile/age github:str4d/age-plugin-yubikey; do
    specs+=("$s@$(pin "$s")")
  done
  (cd / && MISE_GLOBAL_CONFIG_FILE=/etc/mise/config.toml mise exec "${specs[@]}" -- "$@")
}

# --- SSH host identity ---------------------------------------------------------------
# A Git server is trusted only if its host key is already in known_hosts, or matches
# a fingerprint obtained through an independent channel (private_repo_host_fingerprints
# in local.yml, or WORKSTATION_PRIVATE_HOST_FINGERPRINT). ssh-keyscan output on its
# own is never trusted.
known_host() {  # known_host HOSTSPEC
  ssh-keygen -F "$1" -f "$HOME/.ssh/known_hosts" >/dev/null 2>&1 \
    || { [[ -f /etc/ssh/ssh_known_hosts ]] && ssh-keygen -F "$1" -f /etc/ssh/ssh_known_hosts >/dev/null 2>&1; }
}

ensure_host_key() {  # ensure_host_key HOST PORT
  local host=$1 port=$2 spec line fp matched=false pins=()
  [[ $port == 22 ]] && spec="$host" || spec="[$host]:$port"
  known_host "$spec" && return 0
  if [[ -n ${WORKSTATION_PRIVATE_HOST_FINGERPRINT:-} ]]; then
    pins=("$WORKSTATION_PRIVATE_HOST_FINGERPRINT")
  elif [[ -f local.yml ]]; then
    mapfile -t pins < <(pcfg get private_repo_host_fingerprints local.yml)
  fi
  if ((${#pins[@]} == 0)) || [[ -z ${pins[0]} ]]; then die "WORKSTATION_HOST_UNKNOWN: $spec is not in ~/.ssh/known_hosts.
    Obtain its SSH host key fingerprint through a trusted channel (server console, its admin,
    your provider's published fingerprints), then either run ./bootstrap.sh identity to add it,
    or set private_repo_host_fingerprints: [\"SHA256:...\"] in local.yml."
  fi
  install -d -m 700 "$HOME/.ssh"
  while IFS= read -r line; do
    [[ -z $line || $line == \#* ]] && continue
    fp="$(ssh-keygen -lf - <<<"$line" 2>/dev/null | awk '{print $2}')" || continue
    local p
    for p in "${pins[@]}"; do
      if [[ -n $fp && $fp == "$p" ]]; then
        printf '%s\n' "$line" >>"$HOME/.ssh/known_hosts"; matched=true
        echo "Trusted $spec host key $fp (matched the pinned fingerprint)."
      fi
    done
  done < <(ssh-keyscan -p "$port" -T 10 "$host" 2>/dev/null || true)
  chmod 600 "$HOME/.ssh/known_hosts" 2>/dev/null || true
  $matched || die "WORKSTATION_HOST_KEY_MISMATCH: no host key offered by $spec matches the pinned fingerprint(s). Not trusting it."
}

# git over SSH: host keys strictly verified (overrides any user ssh config), no
# prompts when there is no terminal.
private_git() {
  local batch=no; interactive || batch=yes
  GIT_SSH_COMMAND="ssh -o StrictHostKeyChecking=yes -o BatchMode=$batch" GIT_TERMINAL_PROMPT=0 \
    git -c core.hooksPath=/dev/null -c protocol.file.allow=always "$@"
}

classify_git_error() {  # classify_git_error STDERR_FILE -> dies with a specific code
  local f=$1
  if grep -qiE 'Permission denied|Authentication failed|could not read Username|publickey' "$f"; then
    die "WORKSTATION_PRIVATE_AUTH_FAILED: the Git server rejected authentication. Is your SSH key (or credential helper) set up? ./bootstrap.sh identity"
  elif grep -qiE 'Host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED' "$f"; then
    die "WORKSTATION_HOST_KEY_MISMATCH: the Git server's host key doesn't match known_hosts. Not continuing."
  elif grep -qiE 'not found|does not exist|does not appear to be a git repository' "$f"; then
    die "WORKSTATION_PRIVATE_NOT_FOUND: repository not found (or no access)."
  fi
  die "WORKSTATION_PRIVATE_FETCH_FAILED: git failed (network or server error); see above. The existing checkout, if any, is unchanged."
}

# Make sure the private checkout exists and points at private_repo. Clones only if
# missing (into a temp dir first, so a failed clone leaves nothing half-done).
ensure_private_checkout() {
  [[ -n $PRIVATE_REPO ]] || return 0
  pcfg validate-url "$PRIVATE_REPO" >/dev/null || die "WORKSTATION_PRIVATE_URL_INVALID: private_repo is not an acceptable repository URL (see above)."
  if [[ -d $PRIVATE_DIR/.git ]]; then
    local remote; remote="$(git -C "$PRIVATE_DIR" remote get-url origin 2>/dev/null || true)"
    pcfg same-remote "$remote" "$PRIVATE_REPO" \
      || die "WORKSTATION_PRIVATE_REMOTE_MISMATCH: $PRIVATE_DIR tracks a different remote than private_repo. Not switching remotes; fix it by hand."
    return 0
  fi
  [[ -e $PRIVATE_DIR ]] && die "$PRIVATE_DIR exists but is not a git checkout; move it away or set private_dir."
  [[ -d $(dirname "$PRIVATE_DIR") ]] || die "Parent directory of $PRIVATE_DIR does not exist."
  if $CHECK_MODE; then  # changes nothing: no clone, no known_hosts entry
    log "Check mode: would clone the private config repo into $PRIVATE_DIR (not cloned; its config is not applied in this run)"
    return 0
  fi
  local hp; hp="$(pcfg ssh-host "$PRIVATE_REPO")"
  # shellcheck disable=SC2086  # "host port"
  [[ -z $hp ]] || ensure_host_key $hp
  log "Cloning the private config repo into $PRIVATE_DIR"
  if interactive; then confirm "Clone $PRIVATE_REPO into $PRIVATE_DIR?" || die "Aborted."; fi
  local stage err
  stage="$(mktemp -d "$(dirname "$PRIVATE_DIR")/.workstation-private.XXXXXX")"; TMP_PATHS+=("$stage")
  err="$SESSION_TMP/git.err"
  if ! private_git clone --quiet --no-recurse-submodules -- "$PRIVATE_REPO" "$stage/repo" 2>"$err"; then
    sed 's/^/    git: /' "$err" >&2
    classify_git_error "$err"
  fi
  pcfg load-config "$stage/repo" "$MACHINE_PROFILE" "$SESSION_TMP/check.json" \
    || die "WORKSTATION_PRIVATE_CONFIG_INVALID: the cloned private repo was rejected (see above); not installed."
  mv -T "$stage/repo" "$PRIVATE_DIR"
  echo "Private checkout at $PRIVATE_DIR ($(git -C "$PRIVATE_DIR" rev-parse --short HEAD))."
}

# --- Phase 1 + 2 ------------------------------------------------------------------
# python3-apt: Ansible's apt module needs it in check mode (it can't self-install then).
BOOTSTRAP_PACKAGES=(git curl ca-certificates gnupg ansible python3-yaml python3-apt)

phase_provision() {
  if $CHECK_MODE; then
    local missing=() p
    for p in "${BOOTSTRAP_PACKAGES[@]}"; do
      [[ $(dpkg-query -W -f='${Status}' "$p" 2>/dev/null) == "install ok installed" ]] || missing+=("$p")
    done
    ((${#missing[@]} == 0)) || die "WORKSTATION_CHECK_PREREQS: check mode installs nothing, and these prerequisites are missing: ${missing[*]}.
    Install them first (sudo apt-get install ${missing[*]}) or run ./bootstrap.sh without --check."
    load_private_config; apply_overrides
    need_sudo
    log "Phase 1: skipped (check mode: no apt update, no installs)"
    log "Phase 2: provision (check mode)"
    playbook provision.yml
    return
  fi
  need_sudo
  log "Phase 1: bootstrap (${BOOTSTRAP_PACKAGES[*]} from apt)"
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${BOOTSTRAP_PACKAGES[@]}" >/dev/null
  resolve_settings
  load_private_config; apply_overrides
  log "Phase 2: provision"
  playbook provision.yml
  log "Provisioning done."
  cat <<'EOF'
Next (each optional, in order):
  ./bootstrap.sh identity      security-key SSH handles, Git server host keys, GitHub login
  ./bootstrap.sh secrets       private config repo + encrypted secrets (Ubuntu Pro, Wi-Fi)
  ./bootstrap.sh personalize   dotfiles via chezmoi
  ./bootstrap.sh verify        read-only health report
Log out and back in for group changes (docker, wireshark) and new GNOME extensions.
Reboot if drivers or microcode were installed.
EOF
}

# --- Phase 3 ------------------------------------------------------------------------
# Interactive and outside Ansible. Never generates, exports or copies conventional
# private keys; never edits git config (chezmoi's job); never weakens host-key checks.
SK_TYPES_RE='^(sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) '

gh_logged_in() { command -v gh >/dev/null && gh auth status --hostname github.com >/dev/null 2>&1; }

gh_check_storage() {
  local out; out="$(gh auth status --hostname github.com 2>&1)" || return 0
  if grep -q '(keyring)' <<<"$out"; then
    echo "gh token is stored in the system keyring."
  else
    warn "gh is NOT using the system keyring for its token (plaintext file or env var)."
    warn "Fix: make sure a Secret Service keyring is running (GNOME Keyring), then: gh auth logout && ./bootstrap.sh identity"
  fi
}

gh_ensure_scope() {
  local status; status="$(gh auth status --hostname github.com 2>&1 || true)"
  grep -q "'$1'" <<<"$status" && return 0
  confirm "Registering keys needs the extra GitHub token scope '$1'. Request it now (browser)?" || return 1
  gh auth refresh --hostname github.com --scopes "$1"
}

# Load resident key HANDLES (useless without the physical key) from one or more keys.
import_resident_keys() {
  local tmp label pub base dest
  while confirm "Load resident FIDO2 SSH key handles from a security key? (insert ONE key now; PIN/touch needed)"; do
    tmp="$(mktemp -d -p "$SESSION_TMP")"
    if ! (cd "$tmp" && ssh-keygen -K); then
      warn "No resident keys loaded from this key."; continue
    fi
    read -r -p "Label for this security key (e.g. primary, backup): " label
    label="${label//[^A-Za-z0-9_-]/}"; label="${label:-key}"
    shopt -s nullglob
    for pub in "$tmp"/*.pub; do
      if ! grep -qE "$SK_TYPES_RE" "$pub"; then
        warn "${pub##*/} is not a hardware-backed key; ignored."; continue
      fi
      base="$(basename "$pub" .pub)"; dest="$HOME/.ssh/${base}_${label}"
      if [[ -e $dest || -e $dest.pub ]]; then
        if cmp -s "$pub" "$dest.pub"; then echo "${dest##*/} already present."; continue; fi
        warn "${dest##*/} exists with a DIFFERENT key; not overwriting. Use another label."; continue
      fi
      install -m 600 "${pub%.pub}" "$dest"
      install -m 644 "$pub" "$dest.pub"
      echo "Saved ${dest##*/}: $(ssh-keygen -lf "$dest.pub")"
    done
    shopt -u nullglob
  done
}

# Trust a Git server's SSH host key, only after comparing it with a fingerprint the
# user obtained independently (server console, admin, provider docs).
trust_git_hosts() {
  local hostport host port spec expected line fp found
  while confirm "Add a trusted SSH host key for a Git server (e.g. your Forgejo/Gitea)?"; do
    read -r -p "Host[:port]: " hostport
    host="${hostport%%:*}"; port="${hostport#*:}"; [[ $port == "$hostport" ]] && port=22
    [[ $host =~ ^[A-Za-z0-9.-]+$ && $port =~ ^[0-9]+$ ]] || { warn "Invalid host or port."; continue; }
    [[ $port == 22 ]] && spec="$host" || spec="[$host]:$port"
    if known_host "$spec"; then echo "$spec is already in known_hosts."; continue; fi
    read -r -p "Expected fingerprint from a trusted channel (SHA256:...): " expected
    found=false
    while IFS= read -r line; do
      [[ -z $line || $line == \#* ]] && continue
      fp="$(ssh-keygen -lf - <<<"$line" 2>/dev/null | awk '{print $2}')"
      if [[ $fp == "$expected" ]]; then
        printf '%s\n' "$line" >>"$HOME/.ssh/known_hosts"; chmod 600 "$HOME/.ssh/known_hosts"
        echo "Trusted $spec ($fp)."; found=true
      fi
    done < <(ssh-keyscan -p "$port" -T 10 "$host" 2>/dev/null || true)
    $found || warn "No key offered by $spec matches $expected. NOT added."
  done
}

# Register one public key on GitHub as $2 (authentication | signing), unless present.
gh_register_key() {
  local pub=$1 kind=$2 api scope material out
  case $kind in
    authentication) api=user/keys; scope=admin:public_key ;;
    signing) api=user/ssh_signing_keys; scope=admin:ssh_signing_key ;;
  esac
  gh_ensure_scope "$scope" || { warn "Skipped: no '$scope' scope."; return 0; }
  material="$(cut -d' ' -f1,2 "$pub")"
  if ! out="$(gh api --paginate "$api" --jq '.[].key' 2>&1)"; then
    warn "Could not list your GitHub $kind keys (network/permission problem): $out"; return 0
  fi
  if grep -qxF "$material" <<<"$out"; then
    echo "${pub##*/} is already a GitHub $kind key."; return 0
  fi
  if out="$(gh ssh-key add "$pub" --type "$kind" --title "$(hostname -s) ${pub##*/}" 2>&1)"; then
    echo "Added ${pub##*/} as a $kind key."
  else
    case $out in
      *"already"*) echo "${pub##*/} is already registered on GitHub ($kind)." ;;
      *"HTTP 401"*|*"HTTP 403"*|*"HTTP 404"*) warn "GitHub refused ($kind): permission or authentication problem: $out" ;;
      *) warn "Adding the $kind key failed (network or other error): $out" ;;
    esac
  fi
}

phase_identity() {
  $CHECK_MODE && die "The identity phase is interactive and has no check mode."
  interactive || die "The identity phase is interactive; run it from a terminal."
  install -d -m 700 "$HOME/.ssh"

  log "Phase 3: identity: FIDO2 SSH keys (security keys)"
  command -v ssh-keygen >/dev/null && import_resident_keys
  local pub sk_pubs=()
  shopt -s nullglob
  for pub in "$HOME"/.ssh/*.pub; do grep -qE "$SK_TYPES_RE" "$pub" && sk_pubs+=("$pub"); done
  shopt -u nullglob
  if ((${#sk_pubs[@]})); then
    echo "Hardware-backed SSH keys in ~/.ssh (they may belong to different security keys):"
    for pub in "${sk_pubs[@]}"; do echo "  ${pub##*/}: $(ssh-keygen -lf "$pub")"; done
  else
    cat <<'EOF'
No hardware-backed SSH key in ~/.ssh. Key generation is never automated; to create one:
  ssh-keygen -t ed25519-sk -O resident -O verify-required -O application=ssh:git -C "you@host"
EOF
  fi

  log "Phase 3: identity: Git server host keys"
  trust_git_hosts

  log "Phase 3: identity: GitHub CLI (optional)"
  command -v gh >/dev/null || { echo "gh not installed; skipping."; return 0; }
  if gh_logged_in; then
    echo "Already logged in to GitHub."
  elif confirm "Log in to GitHub with the gh CLI (browser/device flow)?"; then
    # --skip-ssh-key: gh must not generate or upload a conventional SSH key.
    gh auth login --hostname github.com --skip-ssh-key
  fi
  gh_logged_in || return 0
  gh_check_storage
  local login; login="$(gh api user --jq .login 2>/dev/null)" || login="?"
  echo "GitHub account: $login"
  for pub in "${sk_pubs[@]}"; do
    if confirm "Register ${pub##*/} with '$login' as an AUTHENTICATION key?"; then gh_register_key "$pub" authentication; fi
    if confirm "Register ${pub##*/} with '$login' as a SIGNING key?"; then gh_register_key "$pub" signing; fi
  done
  echo "Git signing config (gpg.format=ssh, user.signingkey, commit.gpgsign) belongs in your dotfiles."
}

# --- Private checkout lifecycle ---------------------------------------------------
phase_private() {
  [[ -d $PRIVATE_DIR/.git ]] || die "No private checkout at $PRIVATE_DIR (run ./bootstrap.sh secrets with private_repo set)."
  local remote; remote="$(git -C "$PRIVATE_DIR" remote get-url origin 2>/dev/null || echo "(none)")"
  if [[ -n $PRIVATE_REPO ]] && ! pcfg same-remote "$remote" "$PRIVATE_REPO"; then
    die "WORKSTATION_PRIVATE_REMOTE_MISMATCH: $PRIVATE_DIR tracks $remote, not private_repo. Not switching remotes."
  fi
  case $SUBCOMMAND in
    status)
      echo "Private checkout: $PRIVATE_DIR"
      echo "Remote:           $remote"
      echo "Commit:           $(git -C "$PRIVATE_DIR" log -1 --format='%h %cs %s')"
      echo "Local changes:    $(git -C "$PRIVATE_DIR" status --porcelain | wc -l) file(s)"
      git -C "$PRIVATE_DIR" rev-parse -q --verify '@{u}' >/dev/null \
        && echo "Upstream (as of last fetch): $(git -C "$PRIVATE_DIR" rev-list --left-right --count 'HEAD...@{u}' | awk '{print $1" ahead, "$2" behind"}')"
      ;;
    update)
      [[ -z $(git -C "$PRIVATE_DIR" status --porcelain) ]] \
        || die "$PRIVATE_DIR has local changes; they are preserved. Commit or stash them, then retry."
      local hp err="$SESSION_TMP/git.err"; hp="$(pcfg ssh-host "$remote")"
      # shellcheck disable=SC2086
      [[ -z $hp ]] || ensure_host_key $hp
      private_git -C "$PRIVATE_DIR" fetch --quiet origin 2>"$err" || { sed 's/^/    git: /' "$err" >&2; classify_git_error "$err"; }
      git -C "$PRIVATE_DIR" rev-parse -q --verify '@{u}' >/dev/null || die "The current branch has no upstream."
      if [[ $(git -C "$PRIVATE_DIR" rev-parse HEAD) == $(git -C "$PRIVATE_DIR" rev-parse '@{u}') ]]; then
        echo "Already up to date ($(git -C "$PRIVATE_DIR" rev-parse --short HEAD))."; return 0
      fi
      git -C "$PRIVATE_DIR" merge-base --is-ancestor HEAD '@{u}' \
        || die "WORKSTATION_PRIVATE_DIVERGED: upstream history was rewritten or you have local commits. Nothing changed; resolve it by hand (never forced)."
      echo "Incoming changes:"; git -C "$PRIVATE_DIR" log --oneline 'HEAD..@{u}'; git -C "$PRIVATE_DIR" diff --stat HEAD '@{u}'
      # Validate the incoming tree before moving to it.
      local tree="$SESSION_TMP/incoming"; mkdir -p "$tree"
      git -C "$PRIVATE_DIR" archive '@{u}' | tar -x -C "$tree"; mkdir "$tree/.git"
      pcfg load-config "$tree" "$MACHINE_PROFILE" "$SESSION_TMP/check.json" \
        || die "WORKSTATION_PRIVATE_CONFIG_INVALID: the incoming private config is invalid; checkout left unchanged."
      if interactive; then confirm "Fast-forward to these changes?" || die "Aborted; checkout unchanged."; fi
      git -C "$PRIVATE_DIR" merge --ff-only --quiet '@{u}'
      echo "Updated to $(git -C "$PRIVATE_DIR" rev-parse --short HEAD). Apply with ./bootstrap.sh secrets (and provision)."
      ;;
  esac
}

# --- Phase 4 ------------------------------------------------------------------------
# Decrypt ONE sops file into the shell variable named $1 (JSON), after structural
# and schema validation. Values live only in this process's memory until exported
# to ansible-playbook's environment.
decrypt_secret() {  # decrypt_secret VAR KIND FILE
  local var=$1 kind=$2 file=$3 json
  "$PYTHON" scripts/check-secrets.py --sops-file "$file" >&2 \
    || die "WORKSTATION_SECRETS_FILE_INVALID: $file is not a well-formed sops-encrypted file (see above)."
  if ! json="$(pinned_secrets_tools sops decrypt --output-type json "$file")"; then
    die "WORKSTATION_DECRYPT_FAILED: sops could not decrypt $file (see sops' message above: identity not authorised, YubiKey missing, or file corrupted)."
  fi
  printf '%s' "$json" | pcfg validate-secret "$kind" \
    || die "WORKSTATION_SECRET_SCHEMA: decrypted $file does not match the supported '$kind' schema (see above)."
  printf -v "$var" '%s' "$json"
}

pro_attached() {  # true if the Pro client reports attached (no secret needed)
  local cli; cli="$(get ubuntu_pro_cli)"
  [[ -x $cli ]] && "$cli" status --format json 2>/dev/null | "$PYTHON" -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("attached") else 1)'
}

# shellcheck source=/dev/null
is_ubuntu() { (. /etc/os-release; [[ " $ID ${ID_LIKE:-} " == *" ubuntu "* ]]); }

phase_secrets() {
  $CHECK_MODE || interactive || warn "No TTY: decryption only works with a non-interactive age identity (e.g. CI's synthetic key)."
  ensure_private_checkout
  load_private_config; apply_overrides
  need_sudo
  log "Phase 4: secrets"

  # Which encrypted files this run needs: only enabled features, only existing files.
  local sdir="$PRIVATE_DIR/secrets" pro_file="" wifi_file="" wanted=()
  if [[ -d $PRIVATE_DIR/.git ]]; then
    [[ -f $sdir/ubuntu-pro.sops.yaml ]] && pro_file="$sdir/ubuntu-pro.sops.yaml"
    [[ -f $sdir/wifi.sops.yaml ]] && wifi_file="$sdir/wifi.sops.yaml"
  elif [[ -n ${SECRETS_FILE:-} ]]; then
    [[ -f $SECRETS_FILE ]] || die "WORKSTATION_SECRETS_FILE_MISSING: no secrets file at $SECRETS_FILE."
    pro_file="$(realpath -- "$SECRETS_FILE")"   # local workflow: a file with UBUNTU_PRO_TOKEN
  elif $CHECK_MODE && [[ -n $PRIVATE_REPO ]]; then
    :  # check mode, repo not cloned yet (reported above): nothing to inspect
  else
    die "WORKSTATION_SECRETS_NONE: no private repo (private_repo / WORKSTATION_PRIVATE_REPO) and no SECRETS_FILE. See README.md, 'Secrets'."
  fi
  if [[ -n $pro_file ]]; then
    if [[ $(get ubuntu_pro_enable) != True ]] || ! is_ubuntu; then pro_file=""
    elif pro_attached; then echo "Ubuntu Pro already attached: its token is not decrypted."; pro_file=""
    fi
  fi
  [[ -n $wifi_file && $(get network_profiles_enable) != True ]] && wifi_file=""
  [[ -n $pro_file ]] && wanted+=(ubuntu-pro)
  [[ -n $wifi_file ]] && wanted+=(wifi)
  if ((${#wanted[@]} == 0)); then echo "Nothing needs a secret on this machine."; fi

  if $CHECK_MODE; then
    # Check mode never decrypts or unlocks anything.
    log "Check mode: secrets are NOT decrypted (would need: ${wanted[*]:-nothing})"
    WORKSTATION_SECRETS_LOADED=check-mode WORKSTATION_SECRETS_WANTED="${wanted[*]}" \
      ANSIBLE_CACHE_PLUGIN=memory playbook configure-secrets.yml
    return
  fi
  local pro_json="" wifi_json=""
  [[ -n $pro_file ]] && decrypt_secret pro_json ubuntu-pro "$pro_file"
  [[ -n $wifi_file ]] && decrypt_secret wifi_json wifi "$wifi_file"
  # Only the decrypted payloads this run needs, only in ansible-playbook's
  # environment; in-memory fact cache, no kept module files.
  (
    [[ -n $pro_json ]] && export WORKSTATION_SECRET_UBUNTU_PRO="$pro_json"
    [[ -n $wifi_json ]] && export WORKSTATION_SECRET_WIFI="$wifi_json"
    # shellcheck disable=SC2030  # scoped to this subshell on purpose
    export WORKSTATION_SECRETS_LOADED=1 ANSIBLE_CACHE_PLUGIN=memory ANSIBLE_KEEP_REMOTE_FILES=0
    playbook configure-secrets.yml
  )
}

# --- Phase 5 ------------------------------------------------------------------------
phase_personalize() {
  load_private_config; apply_overrides
  log "Phase 5: personalize"
  playbook personalize.yml
}

phase_update-dotfiles() {
  load_private_config; apply_overrides
  log "Phase 5: update dotfiles (fast-forward only), then apply"
  ANSIBLE_ARGS+=(-e dotfiles_update=true)
  playbook personalize.yml
}

phase_upgrade() {
  load_private_config; apply_overrides
  need_sudo
  log "Upgrade"
  playbook upgrade.yml
}

phase_backup() {
  load_private_config; apply_overrides
  need_sudo
  log "Backups (optional)"
  local f="$PRIVATE_DIR/secrets/backups.sops.yaml"
  if $CHECK_MODE; then
    WORKSTATION_SECRETS_LOADED=check-mode ANSIBLE_CACHE_PLUGIN=memory playbook backup.yml
    return
  fi
  [[ -f $f ]] || die "WORKSTATION_SECRETS_FILE_MISSING: backups need $f (restic_password, optional restic_env)."
  local json=""
  decrypt_secret json backups "$f"
  (
    # shellcheck disable=SC2031  # scoped to this subshell on purpose
    export WORKSTATION_SECRET_BACKUPS="$json" WORKSTATION_SECRETS_LOADED=1 ANSIBLE_CACHE_PLUGIN=memory ANSIBLE_KEEP_REMOTE_FILES=0
    playbook backup.yml
  )
}

# Edits the private repo's encrypted secrets with the pinned sops/age tools.
# Never run by provisioning; changes stay uncommitted for you to review.
phase_secret() {
  have_python_yaml || die "python3-yaml is missing: run ./bootstrap.sh (phase 1) first."
  [[ -d $PRIVATE_DIR/.git ]] || die "No private checkout at $PRIVATE_DIR. Clone or create it first (README.md, 'Private configuration repo')."
  pinned_secrets_tools "$PYTHON" -I "$REPO_DIR/scripts/manage-secrets.py" --private-dir "$PRIVATE_DIR" "${ANSIBLE_ARGS[@]}"
}

phase_verify() {
  [[ -x $PYTHON ]] || die "$PYTHON not found."
  "$PYTHON" scripts/verify.py
}

"phase_$PHASE"
