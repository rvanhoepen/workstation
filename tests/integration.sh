#!/usr/bin/env bash
#
# Clean-install + idempotency test in a disposable container.
#   tests/integration.sh [IMAGE]      default: ubuntu:24.04
#
# Host side: checks disk space, builds tests/Dockerfile for IMAGE, runs this same
# script with --inside in a throwaway container, always removes container + image.
# Inside: provisions (stdin closed), asserts installed state, re-runs, asserts
# changed=0; exercises toggles, the vendor desktop repos, phase 4 with a synthetic
# sops secret, and phase 5 with fixture dotfiles. No personal secrets anywhere.
#
# Not testable in containers (see docs/manual-testing.md): desktop session, Flatpak,
# GNOME, Snap, ufw, Docker daemon, hardware, YubiKey, interactive auth, Ubuntu Pro.
set -Eeuo pipefail

# =============================================================================
# Host side
# =============================================================================
host() {
  local image="${1:-ubuntu:24.04}"
  local root min_free_gb="${MIN_FREE_GB:-8}" docker_root free_gb tag name
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  tag="workstation-test:${image//[:\/]/-}"
  name="workstation-test-${image//[:\/]/-}-$$"

  docker_root="$(docker info -f '{{.DockerRootDir}}')"
  free_gb="$(df --output=avail -B1G "$docker_root" 2>/dev/null | tail -1 | tr -d ' ')"
  if [[ -z $free_gb || $free_gb -lt $min_free_gb ]]; then
    echo "Refusing to run: ${free_gb:-?} GB free under $docker_root (need $min_free_gb)." >&2
    exit 1
  fi

  # Only ever remove what this run created; never prune shared Docker state.
  trap 'docker rm -f "'"$name"'" >/dev/null 2>&1 || true; docker rmi -f "'"$tag"'" >/dev/null 2>&1 || true' EXIT
  docker build --pull -q -t "$tag" --build-arg IMAGE="$image" -f "$root/tests/Dockerfile" "$root/tests" >/dev/null
  docker run --name "$name" -v "$root":/src:ro "$tag" bash /src/tests/integration.sh --inside "$image"
}

# =============================================================================
# Inside the container (user `tester`, passwordless sudo in this image only)
# =============================================================================
LOGS="$HOME/logs"
NOT_TESTED=()
PASSED=0

fail() {
  printf '\n\033[1;31mFAIL: %s\033[0m\n' "$*" >&2
  exit 1
}
ok() { PASSED=$((PASSED + 1)); printf '  \033[32mok\033[0m %s\n' "$*"; }
section() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

# Run a bootstrap phase with stdin closed; on failure show the useful part of the log.
phase() {
  local log="$LOGS/$1.log"; shift
  if ! ./bootstrap.sh "$@" </dev/null >"$log" 2>&1; then
    grep -E -A20 '^(fatal|failed):|FAILED!|^xx ' "$log" | head -80 >&2 || tail -60 "$log" >&2
    fail "./bootstrap.sh $* (log: $log)"
  fi
}

recap() { grep -A1 'PLAY RECAP' "$1" | tail -1; }

expect_clean_recap() {
  local r; r="$(recap "$1")"
  [[ $r == *" failed=0 "* && $r == *" unreachable=0 "* ]] || fail "failures in $1: $r"
}

expect_idempotent() {
  local r; r="$(recap "$1")"
  expect_clean_recap "$1"
  if [[ $r != *" changed=0 "* ]]; then
    echo "Tasks that changed on the repeat run:" >&2
    grep -B3 -E '^changed:' "$1" | grep -E '^TASK' >&2 || true
    fail "not idempotent ($1): $r"
  fi
  ok "idempotent: $(basename "$1" .log)"
}

# Values from group_vars/all.yml: the single inventory; tests don't keep their own list.
gv() { python3 -c 'import sys, yaml, json; print(json.dumps(yaml.safe_load(open("group_vars/all.yml"))[sys.argv[1]]))' "$1"; }

apt_installed() { [[ $(dpkg-query -W -f='${Status}' "$1" 2>/dev/null) == "install ok installed" ]]; }

expect_file() {  # path owner:group mode
  [[ -e $1 ]] || fail "missing managed file $1"
  local actual; actual="$(stat -c '%U:%G %a' "$1")"
  [[ $actual == "$2 $3" ]] || fail "$1 is $actual, expected $2 $3"
  ok "$1 ($2 $3)"
}

inside() {
  local image="$1"
  mkdir -p "$LOGS"
  cp -a /src "$HOME/ws"
  cd "$HOME/ws"
  local arch; arch="$(dpkg --print-architecture)"
  # shellcheck disable=SC1091
  . /etc/os-release

  # Container-unsupported roles are skipped by tag and reported as NOT TESTED below.
  local args=(-e workstation_desktop=false --skip-tags firewall)

  section "Phase 1+2: provision (run 1, stdin closed, no secrets)"
  phase provision1 provision "${args[@]}"
  expect_clean_recap "$LOGS/provision1.log"
  ok "provision completed"

  section "Distribution detection"
  local expect_id=$ID
  [[ " ${ID_LIKE:-} " == *" ubuntu "* ]] && expect_id=ubuntu
  grep -q "${expect_id}/${UBUNTU_CODENAME:-${VERSION_CODENAME}} ${arch}, desktop=False" "$LOGS/provision1.log" \
    || fail "platform summary wrong: $(grep -m1 'desktop=' "$LOGS/provision1.log")"
  ok "detected ${expect_id}/${UBUNTU_CODENAME:-${VERSION_CODENAME}} ${arch}"

  section "APT packages (base_packages + vendor repos)"
  local pkg
  while read -r pkg; do
    apt_installed "$pkg" || fail "apt package $pkg not installed"
  done < <(gv base_packages | python3 -c 'import json,sys; print("\n".join(json.load(sys.stdin)))')
  ok "all $(gv base_packages | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))') base_packages installed"
  for pkg in gh mise unattended-upgrades docker-ce docker-ce-cli containerd.io; do
    apt_installed "$pkg" || fail "apt package $pkg not installed"
  done
  ok "vendor/system packages: gh mise unattended-upgrades docker-ce"

  section "Toggles"
  for pkg in flatpak gnome-tweaks google-chrome-stable cloudflare-warp wireshark; do
    apt_installed "$pkg" && fail "$pkg installed although workstation_desktop=false"
  done
  ok "desktop roles skipped when workstation_desktop=false"
  id -nG | tr ' ' '\n' | grep -qx docker || getent group docker | grep -q "\btester\b" || fail "tester not in docker group"
  ok "install_docker=true: user added to docker group"

  section "mise tools (mise_tools pins)"
  local spec ver
  while IFS=$'\t' read -r spec ver; do
    mise where "${spec}@${ver}" >/dev/null 2>&1 || fail "mise tool ${spec}@${ver} not installed"
  done < <(gv mise_tools | python3 -c 'import json,sys; [print(f"{k}\t{v}") for k, v in json.load(sys.stdin).items()]')
  ok "all $(gv mise_tools | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))') pinned mise tools installed"
  mise exec -- nvim --version >/dev/null || fail "nvim not runnable via mise"
  ok "tools runnable via mise exec"

  section "Managed files: ownership and permissions"
  expect_file /etc/mise/config.toml root:root 644
  expect_file /etc/apt/apt.conf.d/52workstation-auto-upgrades root:root 644
  expect_file /usr/share/keyrings/githubcli-archive-keyring.gpg root:root 644
  expect_file /etc/apt/keyrings/mise-archive-keyring.gpg root:root 644
  expect_file /etc/apt/keyrings/docker.asc root:root 644
  [[ -x .git/hooks/pre-commit ]] || fail "pre-commit hook not installed in the checkout"
  ok ".git/hooks/pre-commit installed"
  grep -q '"aqua:neovim/neovim" = "' /etc/mise/config.toml || fail "/etc/mise/config.toml lacks pinned backends"
  ok "/etc/mise/config.toml has explicit backends"

  section "No interactive authentication required"
  gh auth status >/dev/null 2>&1 && fail "gh unexpectedly authenticated"
  ok "provisioned without any GitHub login"
  if ./bootstrap.sh identity </dev/null >"$LOGS/identity.log" 2>&1; then
    fail "identity phase ran without a TTY"
  fi
  grep -q "interactive" "$LOGS/identity.log" || fail "identity phase refused for the wrong reason: $(tail -2 "$LOGS/identity.log")"
  ok "identity phase refuses to run without a TTY"

  section "Phase 2 idempotency (run 2)"
  phase provision2 provision "${args[@]}"
  expect_idempotent "$LOGS/provision2.log"

  section "Vendor desktop apt repos (install only; no desktop session)"
  if [[ $arch == amd64 ]]; then
    phase vendor1 provision -e workstation_desktop=true --tags chrome,warp
    expect_clean_recap "$LOGS/vendor1.log"
    apt_installed google-chrome-stable || fail "google-chrome-stable not installed"
    apt_installed cloudflare-warp || fail "cloudflare-warp not installed"
    expect_file /usr/share/keyrings/google-chrome.gpg root:root 644
    expect_file /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg root:root 644
    ok "chrome + warp installed from fingerprint-verified repos"
    phase vendor2 provision -e workstation_desktop=true --tags chrome,warp
    expect_idempotent "$LOGS/vendor2.log"
  else
    NOT_TESTED+=("chrome/warp repos on $arch")
  fi

  section "Phase 4: secrets with a synthetic sops/age secret"
  local tmp token
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064  # expand $tmp now
  trap "rm -rf '$tmp'" EXIT
  token="synthetic-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  mise exec -- age-keygen -o "$tmp/key.txt" 2>/dev/null
  printf 'UBUNTU_PRO_TOKEN: %s\n' "$token" >"$tmp/plain.yaml"
  mise exec -- sops encrypt --age "$(mise exec -- age-keygen -y "$tmp/key.txt")" \
    --input-type yaml --output-type yaml "$tmp/plain.yaml" >"$tmp/test.sops.yaml"
  rm -f "$tmp/plain.yaml"
  grep -q "$token" "$tmp/test.sops.yaml" && fail "synthetic secret not encrypted"
  # If the image ships the Ubuntu Pro client, don't try to attach with a fake token.
  local pro_args=()
  [[ -x /usr/bin/pro ]] && pro_args=(-e ubuntu_pro_enable=false)
  SOPS_AGE_KEY_FILE="$tmp/key.txt" SECRETS_FILE="$tmp/test.sops.yaml" phase secrets1 secrets "${pro_args[@]}"
  expect_clean_recap "$LOGS/secrets1.log"
  grep -rq "$token" "$LOGS" && fail "secret value leaked into logs"
  ok "secrets phase ran; secret value never appeared in output"
  if ansible-playbook secrets.yml </dev/null >"$LOGS/secrets-guard.log" 2>&1; then
    fail "secrets.yml ran outside sops exec-env"
  fi
  ok "secrets.yml refuses to run without decrypted secrets"
  rm -rf "$tmp"
  NOT_TESTED+=("Ubuntu Pro attach (no real token; role skips without the pro client)")

  section "Phase 5: personalize with fixture dotfiles"
  mkdir -p "$HOME/dots"
  cp -a tests/fixtures/dotfiles/. "$HOME/dots/"
  git -C "$HOME/dots" init -q -b main
  git -C "$HOME/dots" add -A
  git -C "$HOME/dots" -c user.email=ci@example.invalid -c user.name=ci commit -qm fixture
  DOTFILES_REPO="file://$HOME/dots" phase personalize1 personalize
  expect_clean_recap "$LOGS/personalize1.log"
  [[ $(cat "$HOME/.config/workstation-fixture/marker") == applied-by-chezmoi ]] || fail "fixture dotfiles not applied"
  mise where "aqua:sharkdp/hyperfine@1.19.0" >/dev/null 2>&1 || fail "tool declared by dotfiles not installed"
  ok "dotfiles applied; dotfiles-declared mise tool installed"
  DOTFILES_REPO="file://$HOME/dots" phase personalize2 personalize
  expect_idempotent "$LOGS/personalize2.log"

  NOT_TESTED+=(
    "desktop session: Flatpak apps, GNOME extensions, fonts, Ghostty/Snap"
    "ufw (firewall tag skipped)" "Docker daemon (package/group only)"
    "hardware: microcode, ubuntu-drivers, Bluetooth (skipped in containers)"
    "YubiKey / FIDO2 / interactive gh auth"
  )
  section "Result for $image"
  printf '\033[1;32mPASS\033[0m: %d checks.\n' "$PASSED"
  printf 'NOT TESTED here (see docs/manual-testing.md):\n'
  printf '  - %s\n' "${NOT_TESTED[@]}"
}

if [[ ${1:-} == --inside ]]; then
  inside "${2:?image}"
else
  host "$@"
fi
