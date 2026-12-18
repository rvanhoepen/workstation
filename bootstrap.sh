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
#   provision     (default) 1: install Ansible  2: system + software (provision.yml)
#   identity      3: GitHub CLI login, YubiKey FIDO2 SSH keys (interactive, asks first)
#   secrets       4: decrypt $SECRETS_FILE with sops (YubiKey), apply secrets.yml
#   personalize   5: chezmoi dotfiles + tools they declare (personalize.yml)
#   upgrade       explicit upgrades: apt (within release), flatpak; lists outdated mise pins
#
# Extra arguments go to ansible-playbook, e.g.
#   ./bootstrap.sh provision --tags mise --check --diff
#   ./bootstrap.sh provision --skip-tags desktop,docker
#
# Environment:
#   DOTFILES_REPO   chezmoi source for `personalize` ("user/repo" or URL).
#                   Default: "<GitHub login>/dotfiles" (needs `identity` first).
#   SECRETS_FILE    sops file for `secrets`. Default: secrets/workstation.sops.yaml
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
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  provision|identity|secrets|personalize|upgrade) PHASE=$1; shift ;;
  ""|-*) ;;
  *) die "Unknown phase '$1'. See --help." ;;
esac
ANSIBLE_ARGS=("$@")
# Per-machine overrides live in local.yml (gitignored); see local.yml.example.
[[ -f local.yml ]] && ANSIBLE_ARGS=(-e @local.yml "${ANSIBLE_ARGS[@]}")

# --- Sanity checks ---------------------------------------------------------------
[[ $EUID -ne 0 ]] || die "Run as your normal user, not root (sudo is used where needed)."
command -v apt-get >/dev/null || die "apt-get not found: this repo targets Debian/Ubuntu."
command -v sudo >/dev/null    || die "sudo not found. As root: apt install sudo && usermod -aG sudo $USER, then log in again."

# --- sudo: ask once, keep the timestamp fresh until this script exits -------------
SUDO_KEEPALIVE_PID=""
cleanup() { [[ -n $SUDO_KEEPALIVE_PID ]] && kill "$SUDO_KEEPALIVE_PID" 2>/dev/null; return 0; }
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

playbook() { ansible-playbook "$1" "${ANSIBLE_ARGS[@]}"; }

mise_x() { mise exec -- "$@"; }

# --- Phase 1 + 2 ------------------------------------------------------------------
phase_provision() {
  need_sudo
  log "Phase 1: bootstrap (git, curl, gnupg, ansible from apt)"
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq git curl ca-certificates gnupg ansible >/dev/null
  log "Phase 2: provision"
  playbook provision.yml
  log "Provisioning done."
  cat <<'EOF'
Next (each optional, in order):
  ./bootstrap.sh identity      GitHub login, YubiKey SSH keys
  ./bootstrap.sh secrets       Ubuntu Pro etc. from the sops-encrypted secrets file
  ./bootstrap.sh personalize   dotfiles via chezmoi
Log out and back in for group changes (docker, wireshark) and new GNOME extensions.
Reboot if drivers or microcode were installed.
EOF
}

# --- Phase 3 ------------------------------------------------------------------------
phase_identity() {
  interactive || die "The identity phase is interactive; run it from a terminal."
  command -v gh >/dev/null || die "gh not installed; run ./bootstrap.sh provision first."

  log "Phase 3: identity: GitHub CLI"
  if gh auth status --hostname github.com >/dev/null 2>&1; then
    echo "Already logged in to GitHub."
  elif confirm "Log in to GitHub with the gh CLI (browser/device flow)?"; then
    gh auth login --hostname github.com
    gh auth setup-git --hostname github.com
  fi

  log "Phase 3: identity: FIDO2 SSH keys (YubiKey)"
  if ! ykman list 2>/dev/null | grep -q .; then
    warn "No YubiKey detected (is it plugged in? is pcscd running?). Skipping."
    return 0
  fi
  install -d -m 700 "$HOME/.ssh"
  shopt -s nullglob
  local sk_pubs=("$HOME"/.ssh/id_*_sk*.pub)
  if ((${#sk_pubs[@]})); then
    echo "Existing security-key SSH keys: ${sk_pubs[*]##*/}"
  elif confirm "Load resident FIDO2 SSH key handles from the YubiKey into ~/.ssh (asks for PIN/touch)?"; then
    # Writes key *handles* (useless without the YubiKey); prompts before overwriting files.
    (cd "$HOME/.ssh" && ssh-keygen -K) || warn "No resident keys loaded."
    sk_pubs=("$HOME"/.ssh/id_*_sk*.pub)
  fi
  if ((${#sk_pubs[@]} == 0)); then
    cat <<'EOF'
No FIDO2 SSH key yet. Key generation is never automated; to create one on the YubiKey:
  ssh-keygen -t ed25519-sk -O resident -O verify-required -O application=ssh:github -C "you@host"
then re-run: ./bootstrap.sh identity
EOF
    return 0
  fi
  if gh auth status --hostname github.com >/dev/null 2>&1; then
    local pub
    for pub in "${sk_pubs[@]}"; do
      if confirm "Add ${pub##*/} to GitHub as an authentication AND signing key?"; then
        gh ssh-key add "$pub" --type authentication --title "$(hostname) ${pub##*/}" || warn "Not added (already on GitHub?)."
        gh ssh-key add "$pub" --type signing --title "$(hostname) ${pub##*/}" || warn "Not added (already on GitHub?)."
      fi
    done
  fi
  echo "Git signing config (gpg.format=ssh, user.signingkey, commit.gpgsign) belongs in your dotfiles."
}

# --- Phase 4 ------------------------------------------------------------------------
phase_secrets() {
  # Usually needs a terminal for the YubiKey PIN/touch; sops fails clearly without one.
  interactive || warn "No TTY: decryption only works with a non-interactive age identity (e.g. CI's synthetic key)."
  local file="${SECRETS_FILE:-secrets/workstation.sops.yaml}"
  [[ -f $file ]] || die "No secrets file at $file. See README.md, 'Secrets'."
  need_sudo
  log "Phase 4: secrets ($file)"
  # sops decrypts in memory and passes the values to ansible-playbook as environment
  # variables only: no plaintext file, no secrets on any command line.
  local cmd
  cmd="WORKSTATION_SECRETS_LOADED=1 ansible-playbook secrets.yml"
  ((${#ANSIBLE_ARGS[@]})) && cmd+=" $(printf '%q ' "${ANSIBLE_ARGS[@]}")"
  mise_x sops exec-env "$file" "$cmd"
}

# --- Phase 5 ------------------------------------------------------------------------
phase_personalize() {
  log "Phase 5: personalize"
  playbook personalize.yml
}

phase_upgrade() {
  need_sudo
  log "Upgrade"
  playbook upgrade.yml
}

"phase_$PHASE"
