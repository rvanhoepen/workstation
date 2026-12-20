#!/usr/bin/env bash
#
# Clean-install, regression and idempotency test in a disposable container.
#   tests/integration.sh [IMAGE]          default: ubuntu:24.04
#   tests/integration.sh --export FILE    write the sanitized checkout tarball only
#
# Host side: checks disk space, builds tests/Dockerfile (no build context), copies a
# SANITIZED export into a fresh container (tracked files only, with their working-
# tree content: no ignored/untracked files, no .git, no local.yml), runs this script
# with --inside, and removes only the container and image it created.
# No bind mounts, no Docker socket, no host environment forwarded, no secrets.
#
# Not testable in containers (docs/manual-testing.md): desktop session, real
# Flatpak/GNOME/Snap, ufw, Docker daemon, hardware, YubiKey, interactive auth, real
# NetworkManager, real Ubuntu Pro, systemd timers.
set -Eeuo pipefail

# =============================================================================
# Host side
# =============================================================================
export_checkout() {  # export_checkout ROOT OUT.tar
  local root=$1 out=$2
  # Tracked (or staged) paths that exist in the working tree; their current content.
  git -C "$root" ls-files -z --cached \
    | (cd "$root" && while IFS= read -r -d '' f; do [[ -f $f || -L $f ]] && printf '%s\0' "$f"; done) \
    | tar -C "$root" --no-recursion --transform 's,^,src/,' \
        --owner=0 --group=0 --numeric-owner --mode='go-w,go+rX' --null -T - -cf "$out"
}

host() {
  local image="${1:-ubuntu:24.04}"
  local root min_free_gb="${MIN_FREE_GB:-8}" docker_root free_gb tag name suffix tarball
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  suffix="$$-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
  tag="workstation-test:${image//[:\/]/-}-$suffix"
  name="workstation-test-${image//[:\/]/-}-$suffix"

  docker_root="$(docker info -f '{{.DockerRootDir}}')"
  free_gb="$(df --output=avail -B1G "$docker_root" 2>/dev/null | tail -1 | tr -d ' ')"
  if [[ -z $free_gb || $free_gb -lt $min_free_gb ]]; then
    echo "Refusing to run: ${free_gb:-?} GB free under $docker_root (need $min_free_gb)." >&2
    exit 1
  fi

  tarball="$(mktemp)"
  # Only ever remove what this run created; never prune shared Docker state.
  # shellcheck disable=SC2064  # expand now
  trap "docker rm -f '$name' >/dev/null 2>&1 || true; docker rmi -f '$tag' >/dev/null 2>&1 || true; rm -f '$tarball'" EXIT
  export_checkout "$root" "$tarball"
  docker build --pull -q -t "$tag" --build-arg IMAGE="$image" - <"$root/tests/Dockerfile" >/dev/null
  docker create --name "$name" "$tag" bash /src/tests/integration.sh --inside "$image" >/dev/null
  docker cp - "$name:/" <"$tarball"
  docker start -a "$name"
}

# =============================================================================
# Inside the container (user `tester`, passwordless sudo in this image only)
# =============================================================================
LOGS="$HOME/logs"
NOT_TESTED=()
PASSED=0

fail() { printf '\n\033[1;31mFAIL: %s\033[0m\n' "$*" >&2; exit 1; }
ok() { PASSED=$((PASSED + 1)); printf '  \033[32mok\033[0m %s\n' "$*"; }
section() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

# phase LOGNAME ARGS...: ./bootstrap.sh ARGS with stdin closed; must succeed.
phase() {
  local log="$LOGS/$1.log"; shift
  if ! ./bootstrap.sh "$@" </dev/null >"$log" 2>&1; then
    grep -E -A20 '^(fatal|failed):|FAILED!|^xx ' "$log" | head -80 >&2 || tail -60 "$log" >&2
    fail "./bootstrap.sh $* (log: $log)"
  fi
}

# phase_fail LOGNAME MARKER ARGS...: must FAIL, and with MARKER in the output.
phase_fail() {
  local log="$LOGS/$1.log" marker=$2; shift 2
  if ./bootstrap.sh "$@" </dev/null >"$log" 2>&1; then
    tail -30 "$log" >&2; fail "./bootstrap.sh $* succeeded, expected failure '$marker'"
  fi
  # Whitespace-insensitive: Ansible's YAML output wraps long messages.
  norm_log "$log" | grep -qF -- "$marker" || { tail -30 "$log" >&2; fail "./bootstrap.sh $* failed, but not with '$marker'"; }
}

# logged LOG TEXT: TEXT appears in LOG, ignoring how Ansible wrapped the message.
# Also undoes YAML single-quote escaping ('' -> '), used when a message contains ': '.
norm_log() { tr -s '[:space:]' ' ' <"$1" | sed "s/''/'/g"; }
logged() { norm_log "$1" | grep -qF -- "$2"; }

recap() { grep -A1 'PLAY RECAP' "$1" | tail -1; }

expect_clean_recap() {
  local r; r="$(recap "$1")"
  [[ -n $r ]] || fail "no PLAY RECAP in $1"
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

# expect_absent DESC NEEDLE PATH...: grep must report "not found" (1), not an error (2).
# Paths that don't exist are skipped (nothing there to leak into); sockets, FIFOs
# and devices are skipped. Any other grep error fails: absence must be provable.
expect_absent() {
  local desc=$1 needle=$2 rc=0 p paths=(); shift 2
  for p in "$@"; do sudo test -e "$p" && paths+=("$p"); done
  ((${#paths[@]})) || { ok "$desc (none of the paths exist)"; return; }
  sudo grep -rqF --devices=skip -- "$needle" "${paths[@]}" 2>"$LOGS/.absent.err" || rc=$?
  case $rc in
    1) ok "$desc" ;;
    0) fail "$desc: found in $*" ;;
    *) cat "$LOGS/.absent.err" >&2; fail "$desc: grep error (rc=$rc); can't prove absence" ;;
  esac
}

# Values from group_vars/all.yml: the single inventory; tests don't keep their own list.
gv() { python3 -c 'import sys, yaml, json; print(json.dumps(yaml.safe_load(open("group_vars/all.yml"))[sys.argv[1]]))' "$1"; }
apt_installed() { [[ $(dpkg-query -W -f='${Status}' "$1" 2>/dev/null) == "install ok installed" ]]; }

expect_file() {  # path owner:group mode
  sudo test -e "$1" || fail "missing managed file $1"
  local actual; actual="$(sudo stat -c '%U:%G %a' "$1")"
  [[ $actual == "$2 $3" ]] || fail "$1 is $actual, expected $2 $3"
  ok "$1 ($2 $3)"
}

# State that check mode must not touch (Ansible's own ~/.ansible and the logs aside).
snapshot() {
  sudo find /etc /usr/share/keyrings /usr/local /var/lib/apt/lists /var/lib/dpkg/status /opt "$HOME" -xdev \
    \( -path "$LOGS" -o -path "$HOME/.ansible" -o -path "$HOME/.cache" -o -name __pycache__ -o -path /etc/mtab \) -prune \
    -o -type d -printf '%p d %m %u\n' \
    -o -printf '%p %y %m %u %s %T@\n' 2>/dev/null | sort >"$1"
  # Directories without mtimes: Ansible's own ~/.ansible and __pycache__ (excluded
  # above) touch their parents; any real change shows up as an entry difference.
}
expect_same_snapshot() {
  if ! diff -q "$1" "$2" >/dev/null; then
    diff "$1" "$2" | head -20 >&2; fail "$3: check mode changed the system"
  fi
  ok "$3: nothing on disk changed"
}

sha() { sudo sha256sum "$1" | cut -d' ' -f1; }
tools() {  # sops/age at the pinned versions, system mise config only
  local sops age
  sops="$(cd "$WS" && gv mise_tools | python3 -c 'import json,sys; print(json.load(sys.stdin)["aqua:getsops/sops"])')"
  age="$(cd "$WS" && gv mise_tools | python3 -c 'import json,sys; print(json.load(sys.stdin)["aqua:FiloSottile/age"])')"
  [[ -n $sops && -n $age ]] || fail "could not read the sops/age pins"
  (cd / && MISE_GLOBAL_CONFIG_FILE=/etc/mise/config.toml mise exec "aqua:getsops/sops@$sops" "aqua:FiloSottile/age@$age" -- "$@")
}
encrypt() {  # encrypt PLAINTEXT_FILE OUT_FILE (to the test recipient)
  tools sops encrypt --age "$RECIPIENT" --input-type yaml --output-type yaml "$1" >"$2"
}

inside() {
  local image="$1" arch
  mkdir -p "$LOGS"
  WS="$HOME/ws"
  cp -r /src "$WS"
  cd "$WS"
  arch="$(dpkg --print-architecture)"
  # shellcheck disable=SC1091
  . /etc/os-release
  local is_ubuntu=false; [[ " $ID ${ID_LIKE:-} " == *" ubuntu "* ]] && is_ubuntu=true

  # Container-unsupported roles are skipped by tag and reported as NOT TESTED below.
  local args=(-e workstation_desktop=false --skip-tags firewall)

  section "Test checkout isolation"
  [[ ! -e local.yml && ! -e .env && ! -d .git ]] || fail "personal or git files reached the container"
  git init -q -b main && git add -A && git -c user.email=ci@example.invalid -c user.name=ci commit -qm "test checkout"
  [[ -z $(git status --porcelain --ignored) ]] || fail "ignored/untracked files in the test checkout: $(git status --porcelain --ignored | head -3)"
  ok "only tracked files arrived; fresh git checkout created for the hook test"

  section "Check mode on a fresh machine"
  phase_fail check-noprereqs WORKSTATION_CHECK_PREREQS provision --check
  apt_installed ansible && fail "check mode installed Ansible"
  ok "check mode with missing prerequisites fails clearly and installs nothing"
  sudo apt-get update -qq
  local prereqs; prereqs="$(sed -n 's/^BOOTSTRAP_PACKAGES=(\(.*\))$/\1/p' bootstrap.sh)"
  [[ -n $prereqs ]] || fail "could not read BOOTSTRAP_PACKAGES from bootstrap.sh"
  # shellcheck disable=SC2086  # package list
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $prereqs >/dev/null
  snapshot "$LOGS/snap-fresh-before"
  phase check-fresh provision --check -e workstation_desktop=true --skip-tags firewall
  expect_clean_recap "$LOGS/check-fresh.log"
  snapshot "$LOGS/snap-fresh-after"
  expect_same_snapshot "$LOGS/snap-fresh-before" "$LOGS/snap-fresh-after" "fresh-machine check mode (incl. desktop roles)"

  section "Pre-existing user files and user mise config"
  mkdir -p "$HOME/.local" && mkdir -m 700 "$HOME/.local/bin"
  ln -s /bin/true "$HOME/.local/bin/bat"
  mkdir -p "$HOME/.config/mise/conf.d"
  printf '[settings]\naqua.cosign = false\naqua.slsa = false\n[tools]\n"aqua:junegunn/fzf" = "0.50.0"\n' >"$HOME/.config/mise/config.toml"
  printf '[tools]\n"aqua:sharkdp/hyperfine" = "1.18.0"\n' >"$HOME/.config/mise/conf.d/extra.toml"
  ok "created: ~/.local/bin (0700), user's own bat symlink, user mise config overriding fzf and weakening verification"

  section "Phase 1+2: provision (run 1, stdin closed, no secrets, no private repo)"
  phase provision1 provision "${args[@]}"
  expect_clean_recap "$LOGS/provision1.log"
  ok "baseline provisioning without any private repository"

  section "Distribution detection and support tier"
  local expect_id=$ID tier
  [[ " ${ID_LIKE:-} " == *" ubuntu "* ]] && expect_id=ubuntu
  [[ $expect_id == ubuntu ]] && tier=primary || tier=secondary
  [[ $arch == amd64 ]] || tier=experimental
  logged "$LOGS/provision1.log" "${expect_id}/${UBUNTU_CODENAME:-${VERSION_CODENAME}} ${arch}, desktop=False, user=tester, tier=${tier}" \
    || fail "platform summary wrong: $(grep -m1 'desktop=' "$LOGS/provision1.log")"
  ok "detected ${expect_id}/${UBUNTU_CODENAME:-${VERSION_CODENAME}} ${arch} (tier $tier)"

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
    if apt_installed "$pkg"; then fail "$pkg installed although workstation_desktop=false"; fi
  done
  ok "desktop roles skipped when workstation_desktop=false"
  getent group docker | cut -d: -f4 | tr ',' '\n' | grep -qx tester || fail "tester not in docker group"
  ok "install_docker=true: user added to docker group"

  section "mise: pinned baseline, isolated from user config"
  local spec ver
  while IFS=$'\t' read -r spec ver; do
    mise where "${spec}@${ver}" >/dev/null 2>&1 || fail "mise tool ${spec}@${ver} not installed"
  done < <(gv mise_tools | python3 -c 'import json,sys; [print(f"{k}\t{v}") for k, v in json.load(sys.stdin).items()]')
  ok "all $(gv mise_tools | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))') pinned mise tools installed"
  if mise where "aqua:junegunn/fzf@0.50.0" >/dev/null 2>&1; then fail "user config's fzf 0.50.0 was installed by baseline provisioning"; fi
  if mise where "aqua:sharkdp/hyperfine@1.18.0" >/dev/null 2>&1; then fail "conf.d tool was installed by baseline provisioning"; fi
  ok "user config (incl. conf.d) did not change what the baseline installs"
  grep -q 'aqua.cosign = true' /etc/mise/config.toml || fail "/etc/mise/config.toml lacks verification settings"
  grep -q '"aqua:neovim/neovim" = "' /etc/mise/config.toml || fail "/etc/mise/config.toml lacks pinned backends"
  ok "/etc/mise/config.toml has explicit backends and verification settings"

  section "Existing user files preserved"
  [[ $(stat -c %a "$HOME/.local/bin") == 700 ]] || fail "\$HOME/.local/bin mode changed"
  [[ $(readlink "$HOME/.local/bin/bat") == /bin/true ]] || fail "user's bat symlink was replaced"
  logged "$LOGS/provision1.log" "bat already exists and isn't a symlink to /usr/bin/batcat" || fail "conflicting bat link not reported"
  [[ $(readlink "$HOME/.local/bin/fd") == /usr/bin/fdfind ]] || fail "fd link not created"
  ok "\$HOME/.local/bin keeps mode 0700; user's bat link kept and reported; missing fd link created"

  section "Managed files: ownership and permissions"
  expect_file /etc/mise/config.toml root:root 644
  expect_file /etc/apt/apt.conf.d/52workstation-auto-upgrades root:root 644
  expect_file /usr/share/keyrings/githubcli-archive-keyring.gpg root:root 644
  expect_file /etc/apt/keyrings/mise-archive-keyring.gpg root:root 644
  expect_file /etc/apt/keyrings/docker.asc root:root 644
  [[ -x .git/hooks/pre-commit ]] || fail "pre-commit hook not installed in the checkout"
  ok ".git/hooks/pre-commit installed"

  section "No interactive authentication required"
  if gh auth status >/dev/null 2>&1; then fail "gh unexpectedly authenticated"; fi
  ok "provisioned without any GitHub login"
  phase_fail identity "interactive" identity
  ok "identity phase refuses to run without a TTY"

  section "Phase 2 idempotency (run 2)"
  phase provision2 provision "${args[@]}"
  expect_idempotent "$LOGS/provision2.log"

  section "Check mode on a provisioned machine"
  snapshot "$LOGS/snap-prov-before"
  phase check-provisioned provision --check --diff "${args[@]}"
  expect_idempotent "$LOGS/check-provisioned.log"
  snapshot "$LOGS/snap-prov-after"
  expect_same_snapshot "$LOGS/snap-prov-before" "$LOGS/snap-prov-after" "provisioned-machine check mode"

  section "Regression suites (isolated logic, with root-owned fixtures)"
  local t
  for t in apt_keyring check_secrets private_config export_isolation; do
    bash "tests/regression/$t.sh" >"$LOGS/regression-$t.log" 2>&1 || { tail -30 "$LOGS/regression-$t.log" >&2; fail "regression suite $t"; }
    ok "regression: $t ($(grep -oE '[0-9]+ checks' "$LOGS/regression-$t.log" | tail -1))"
  done

  section "Installed vendor keyring with an unexpected extra key"
  local orig; orig="$(mktemp)"
  sudo cp /etc/apt/keyrings/docker.asc "$orig"
  GNUPGHOME="$(mktemp -d)" bash -c 'gpg --batch --quiet --passphrase "" --quick-gen-key "intruder <i@example.invalid>" ed25519 sign never \
    && gpg --batch --armor --export i@example.invalid' | sudo tee -a /etc/apt/keyrings/docker.asc >/dev/null
  local tampered; tampered="$(sha /etc/apt/keyrings/docker.asc)"
  phase_fail keyring-tampered "contains UNAUTHORISED key(s)" provision --tags docker "${args[@]}"
  [[ $(sha /etc/apt/keyrings/docker.asc) == "$tampered" ]] || fail "tampered keyring was silently replaced"
  ok "extra key in an installed keyring fails the run; file left for inspection"
  sudo install -o root -g root -m 0666 "$orig" /etc/apt/keyrings/docker.asc
  phase_fail keyring-writable "must be a regular root:root file" provision --tags docker "${args[@]}"
  ok "world-writable installed keyring fails the run"
  sudo install -o root -g root -m 0644 "$orig" /etc/apt/keyrings/docker.asc
  phase keyring-restored provision --tags docker "${args[@]}"
  expect_idempotent "$LOGS/keyring-restored.log"

  section "Vendor desktop apt repos (install only; no desktop session)"
  if [[ $arch == amd64 ]]; then
    phase vendor1 provision -e workstation_desktop=true --tags chrome,warp
    expect_clean_recap "$LOGS/vendor1.log"
    apt_installed google-chrome-stable || fail "google-chrome-stable not installed"
    if logged "$LOGS/vendor1.log" "WARNING: cloudflare-client has no apt repo"; then
      NOT_TESTED+=("Cloudflare WARP on ${VERSION_CODENAME} (vendor publishes no repo; skipped with a warning)")
    else
      apt_installed cloudflare-warp || fail "cloudflare-warp not installed"
      expect_file /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg root:root 644
    fi
    expect_file /usr/share/keyrings/google-chrome.gpg root:root 644
    ok "chrome + warp installed from fingerprint-verified repos"
    phase vendor2 provision -e workstation_desktop=true --tags chrome,warp
    expect_idempotent "$LOGS/vendor2.log"
  else
    NOT_TESTED+=("chrome/warp repos on $arch")
  fi

  section "Ghostty source handling"
  phase_fail ghostty-invalid "ghostty_method must be auto, apt or snap" provision -e workstation_desktop=true --tags ghostty -e ghostty_method=flatpak
  ok "invalid ghostty_method rejected"
  if apt-cache policy ghostty | grep -q 'Candidate: [0-9]'; then
    phase ghostty1 provision -e workstation_desktop=true --tags ghostty
    apt_installed ghostty || fail "ghostty not installed from apt"
    phase_fail ghostty-conflict "installed via apt but ghostty_method is snap" provision -e workstation_desktop=true --tags ghostty -e ghostty_method=snap
    apt_installed snapd && fail "snapd installed although Ghostty already came from apt"
    ok "apt Ghostty kept; forcing snap fails with migration steps instead of a second copy"
    phase ghostty2 provision -e workstation_desktop=true --tags ghostty
    expect_idempotent "$LOGS/ghostty2.log"
  else
    NOT_TESTED+=("Ghostty install (no apt package on ${VERSION_CODENAME}; the Snap path needs snapd, not available in containers)")
  fi

  section "Nerd Font: pinned checksum, transactional install"
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq fontconfig >/dev/null
  local fdir="$HOME/.local/share/fonts/NerdFonts/JetBrainsMono" fsum
  phase font1 provision -e workstation_desktop=true --tags nerd_fonts
  { [[ $(cat "$fdir/.version") == v3.5.1 ]] && compgen -G "$fdir/*.ttf" >/dev/null; } || fail "Nerd Font not installed"
  ok "JetBrainsMono Nerd Font installed and recorded"
  phase font2 provision -e workstation_desktop=true --tags nerd_fonts
  expect_idempotent "$LOGS/font2.log"
  fsum="$(find "$fdir" -type f -exec sha256sum {} + | sort | sha256sum)"
  phase_fail font-badsum "did not match" provision -e workstation_desktop=true --tags nerd_fonts \
    -e nerd_fonts_version=v3.4.0 -e '{"nerd_fonts_sha256": {"JetBrainsMono": "0000000000000000000000000000000000000000000000000000000000000000"}}'
  [[ $(find "$fdir" -type f -exec sha256sum {} + | sort | sha256sum) == "$fsum" ]] || fail "failed upgrade damaged the installed font"
  [[ -z $(ls -A "$HOME/.local/share/workstation-staging/fonts" 2>/dev/null) ]] || fail "staging leftovers after failure"
  ok "failed download (checksum) leaves the working version intact, no leftovers"
  mv "$fdir" "$fdir.aside" && mkdir "$fdir" && echo mine >"$fdir/user-file"
  phase_fail font-unmanaged "wasn't installed by this repo" provision -e workstation_desktop=true --tags nerd_fonts
  [[ $(cat "$fdir/user-file") == mine ]] || fail "unmanaged font dir touched"
  rm -rf "$fdir" && mv "$fdir.aside" "$fdir"
  ok "unmanaged dir at the font path is reported and left alone"

  section "GNOME extensions (mock extensions.gnome.org)"
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq libglib2.0-bin >/dev/null
  local stub="$HOME/gnome-shell-stub" cat_json="$HOME/ego-catalog.json" ego_pid edir="$HOME/.local/share/gnome-shell/extensions"
  printf '#!/bin/sh\necho "GNOME Shell 46.0"\n' >"$stub" && chmod +x "$stub"
  echo '{"good@test": {"version": 1, "shell": ["46"]}}' >"$cat_json"
  python3 tests/fixtures/mock_ego.py 8765 "$cat_json" & ego_pid=$!
  for _ in $(seq 50); do curl -fs "http://127.0.0.1:8765/extension-info/?uuid=good@test&shell_version=46" >/dev/null && break; sleep 0.1; done
  local g=(-e workstation_desktop=true -e "gnome_shell_cmd=$stub" -e gnome_ego_url=http://127.0.0.1:8765
           -e '{"gnome_extensions": ["good@test", "absent@test"]}')
  phase gnome1 provision --tags gnome "${g[@]}"
  [[ -f $edir/good@test/metadata.json && -f $edir/good@test/schemas/gschemas.compiled && $(cat "$edir/good@test/.workstation-version") == 1 ]] \
    || fail "extension not installed with compiled schemas and version record"
  logged "$LOGS/gnome1.log" "absent@test: extensions.gnome.org has no release compatible" || fail "missing release not reported"
  ok "compatible release installed (schemas compiled, version recorded); missing release reported"
  phase gnome2 provision --tags gnome "${g[@]}"
  expect_idempotent "$LOGS/gnome2.log"
  echo '{"good@test": {"version": 2, "shell": ["46"]}}' >"$cat_json"
  phase gnome3 provision --tags gnome "${g[@]}"
  expect_idempotent "$LOGS/gnome3.log"
  ok "provisioning keeps the installed version when a newer one is published"
  phase gnome-upgrade upgrade --tags gnome "${g[@]}"
  [[ $(cat "$edir/good@test/.workstation-version") == 2 ]] || fail "upgrade did not install version 2"
  ok "upgrade installs the newer compatible release"
  local kind before
  before="$(find "$edir/good@test" -type f -exec sha256sum {} + | sort | sha256sum)"
  for kind in traversal:"unsafe path" symlink:"link or special file" wronguuid:"uuid" notzip:"not a valid zip"; do
    echo "{\"good@test\": {\"version\": 3, \"shell\": [\"46\"], \"kind\": \"${kind%%:*}\"}}" >"$cat_json"
    phase_fail "gnome-bad-${kind%%:*}" "${kind#*:}" upgrade --tags gnome "${g[@]}"
    [[ $(find "$edir/good@test" -type f -exec sha256sum {} + | sort | sha256sum) == "$before" ]] || fail "bad archive (${kind%%:*}) damaged the installed extension"
  done
  [[ ! -e $HOME/escape.txt && -z $(ls -A "$HOME/.local/share/workstation-staging/gnome-extensions" 2>/dev/null) ]] || fail "leftovers after rejected archives"
  ok "path traversal, symlink, wrong uuid and corrupt archives rejected; installed version intact"
  mkdir -p "$edir/user@test" && echo '{"uuid": "user@test", "version": 1, "shell-version": ["45"]}' >"$edir/user@test/metadata.json"
  echo '{"user@test": {"version": 9, "shell": ["46"]}}' >"$cat_json"
  local gu=(-e workstation_desktop=true -e "gnome_shell_cmd=$stub" -e gnome_ego_url=http://127.0.0.1:8765 -e '{"gnome_extensions": ["user@test"]}')
  phase gnome-user provision --tags gnome "${gu[@]}"
  logged "$LOGS/gnome-user.log" "doesn't list GNOME Shell 46 as supported" || fail "incompatible installed extension not reported"
  phase gnome-user-upgrade upgrade --tags gnome "${gu[@]}"
  logged "$LOGS/gnome-user-upgrade.log" "installed outside this repo" || fail "user-installed extension not reported"
  [[ $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$edir/user@test/metadata.json") == 1 ]] || fail "user-installed extension replaced"
  ok "user-installed extension: incompatibility reported, never replaced"
  kill "$ego_pid"
  # The real API: the response shape the role relies on.
  curl -fsS "https://extensions.gnome.org/extension-info/?uuid=caffeine%40patapon.info&shell_version=46" \
    | python3 -c 'import json,re,sys; d=json.load(sys.stdin); assert str(d["version"]).isdigit() and re.match(r"^/download-extension/[A-Za-z0-9._@%-]+\.shell-extension\.zip\?version_tag=[0-9]+$", d["download_url"]), d' \
    || fail "real extensions.gnome.org response has an unexpected shape"
  ok "real extensions.gnome.org API response has the shape the role validates"

  secrets_tests "$is_ubuntu"
  backup_tests
  dotfiles_tests

  section "verify phase (read-only report)"
  local rc=0
  ./bootstrap.sh verify </dev/null >"$LOGS/verify.log" 2>&1 || rc=$?
  { [[ $rc -le 1 ]] && grep -q '^Summary: ' "$LOGS/verify.log" && ! grep -q Traceback "$LOGS/verify.log"; } || { tail -20 "$LOGS/verify.log" >&2; fail "verify crashed (rc=$rc)"; }
  grep -qE 'PASS +Pinned mise tools: all' "$LOGS/verify.log" || fail "verify did not confirm the mise pins"
  grep -qE 'PASS +Last successful backup' "$LOGS/verify.log" || fail "verify did not see the backup status"
  grep -qE 'PASS +Private repo checkout' "$LOGS/verify.log" || fail "verify did not report the private checkout"
  expect_absent "verify output contains no SSID or secret" "CI Home" "$LOGS/verify.log"
  ok "verify ran read-only and reported (rc=$rc)"

  NOT_TESTED+=(
    "desktop session: real Flatpak apps, GNOME Shell loading extensions, font rendering"
    "ufw (firewall tag skipped)" "Docker daemon (package/group only)"
    "hardware: microcode, ubuntu-drivers, Bluetooth (skipped in containers)"
    "YubiKey / FIDO2 / PIV age identity / interactive identity phase"
    "real NetworkManager loading profiles (no daemon in containers; files and permissions verified)"
    "real Ubuntu Pro attach (mock client only)" "systemd backup timers (script run directly)"
  )
  section "Result for $image"
  printf '\033[1;32mPASS\033[0m: %d checks.\n' "$PASSED"
  printf 'NOT TESTED here (see docs/manual-testing.md):\n'
  printf '  - %s\n' "${NOT_TESTED[@]}"
}

# -----------------------------------------------------------------------------
# Phase 4 + private repo, against a local SSH Git server with synthetic data.
# -----------------------------------------------------------------------------
secrets_tests() {
  local is_ubuntu=$1
  section "Phase 4 setup: SSH Git server, synthetic private repo, throwaway age key"
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server openssh-client network-manager >/dev/null
  sudo install -d -o root -g root -m 0700 /etc/NetworkManager/system-connections
  local W="$HOME/p4"; mkdir -p "$W" "$HOME/srv" "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
  TOKEN="C1synthetic$(od -An -N10 -tx1 /dev/urandom | tr -d ' \n')"
  PSK="psk-$(od -An -N10 -tx1 /dev/urandom | tr -d ' \n')"
  RPW="restic-$(od -An -N10 -tx1 /dev/urandom | tr -d ' \n')"
  tools age-keygen -o "$W/key.txt" 2>/dev/null; RECIPIENT="$(tools age-keygen -y "$W/key.txt")"
  tools age-keygen -o "$W/other.txt" 2>/dev/null
  export SOPS_AGE_KEY_FILE="$W/key.txt"

  # Throwaway SSH server on 127.0.0.1:2222 and a test-only client key (CI fixture
  # inside this disposable container; provisioning never generates SSH keys).
  ssh-keygen -q -t ed25519 -N '' -f "$W/host_ed25519"
  ssh-keygen -q -t ed25519 -N '' -f "$HOME/.ssh/id_ed25519"
  cp "$HOME/.ssh/id_ed25519.pub" "$W/authorized_keys"
  cat >"$W/sshd_config" <<EOF
Port 2222
ListenAddress 127.0.0.1
HostKey $W/host_ed25519
AuthorizedKeysFile $W/authorized_keys
PidFile $W/sshd.pid
StrictModes no
UsePAM no
PasswordAuthentication no
EOF
  /usr/sbin/sshd -f "$W/sshd_config"
  local fpr; fpr="$(ssh-keygen -lf "$W/host_ed25519.pub" | awk '{print $2}')"
  local URL="ssh://tester@127.0.0.1:2222/home/tester/srv/private.git"

  # Synthetic private repo: fixture config + secrets encrypted now.
  git init -q --bare "$HOME/srv/private.git"
  local P="$W/work"; cp -r tests/fixtures/private "$P"; mkdir -p "$P/secrets"
  printf 'creation_rules:\n  - path_regex: secrets/.*\\.sops\\.yaml$\n    age: %s\n' "$RECIPIENT" >"$P/.sops.yaml"
  printf 'UBUNTU_PRO_TOKEN: %s\n' "$TOKEN" >"$W/pro.yaml"; encrypt "$W/pro.yaml" "$P/secrets/ubuntu-pro.sops.yaml"
  cat >"$W/wifi.yaml" <<EOF
wifi_networks:
  - {id: home, ssid: "CI Home", security: wpa-psk, password: "$PSK", autoconnect: true, priority: 100}
  - {id: office, ssid: "CI Office", security: sae, password: "$PSK", priority: 50, hidden: true}
  - {id: conflict, ssid: "CI Conflict", security: wpa-psk, password: "$PSK"}
EOF
  encrypt "$W/wifi.yaml" "$P/secrets/wifi.sops.yaml"
  printf 'restic_password: %s\n' "$RPW" >"$W/backups.yaml"; encrypt "$W/backups.yaml" "$P/secrets/backups.sops.yaml"
  rm -f "$W/pro.yaml" "$W/wifi.yaml" "$W/backups.yaml"
  python3 scripts/check-secrets.py "$P"/secrets/*.sops.yaml "$P/.sops.yaml" >/dev/null || fail "fixture secrets not valid"
  git -C "$P" init -q -b main && git -C "$P" add -A && git -C "$P" -c user.email=ci@example.invalid -c user.name=ci commit -qm "synthetic private config"
  git -C "$P" push -q "$HOME/srv/private.git" main
  git -C "$HOME/srv/private.git" symbolic-ref HEAD refs/heads/main

  # Existing NetworkManager profiles this repo must not touch.
  printf '[connection]\nid=Unrelated\ntype=wifi\n[wifi]\nssid=Unrelated Net\n[wifi-security]\nkey-mgmt=wpa-psk\npsk=unrelated-secret\n' \
    | sudo install -o root -g root -m 0600 /dev/stdin /etc/NetworkManager/system-connections/unrelated.nmconnection
  printf '[connection]\nid=Manual\ntype=wifi\n[wifi]\nssid=CI Conflict\n[wifi-security]\nkey-mgmt=wpa-psk\npsk=manual-secret\n' \
    | sudo install -o root -g root -m 0600 /dev/stdin /etc/NetworkManager/system-connections/manual.nmconnection
  local unrelated_sum manual_sum
  unrelated_sum="$(sha /etc/NetworkManager/system-connections/unrelated.nmconnection)"
  manual_sum="$(sha /etc/NetworkManager/system-connections/manual.nmconnection)"
  # Mock Pro client via local.yml (this checkout only).
  printf 'ubuntu_pro_cli: %s/tests/fixtures/mock-pro\n' "$WS" >local.yml
  sudo rm -rf /tmp/mock-pro
  ok "SSH server, bare private repo, synthetic encrypted secrets, pre-existing Wi-Fi profiles"

  section "Phase 4: failures before anything is retrieved"
  phase_fail secrets-none WORKSTATION_SECRETS_NONE secrets
  SECRETS_FILE=/nonexistent phase_fail secrets-missing WORKSTATION_SECRETS_FILE_MISSING secrets
  WORKSTATION_PRIVATE_REPO="http://127.0.0.1/x.git" phase_fail url-http WORKSTATION_PRIVATE_URL_INVALID secrets
  WORKSTATION_PRIVATE_REPO="https://u:pw@example.invalid/x.git" phase_fail url-creds WORKSTATION_PRIVATE_URL_INVALID secrets
  ok "no source configured / missing file / invalid URLs fail with specific errors"
  WORKSTATION_PRIVATE_REPO="$URL" phase_fail host-unknown WORKSTATION_HOST_UNKNOWN secrets
  [[ ! -s $HOME/.ssh/known_hosts ]] || fail "unknown host key was trusted"
  ok "unknown SSH host key is never trusted (not in known_hosts, no pinned fingerprint)"
  WORKSTATION_PRIVATE_REPO="$URL" WORKSTATION_PRIVATE_HOST_FINGERPRINT="SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" \
    phase_fail host-mismatch WORKSTATION_HOST_KEY_MISMATCH secrets
  [[ ! -s $HOME/.ssh/known_hosts ]] || fail "mismatching host key was trusted"
  ok "host key not matching the pinned fingerprint is rejected"
  mv "$W/authorized_keys" "$W/authorized_keys.off"
  WORKSTATION_PRIVATE_REPO="$URL" WORKSTATION_PRIVATE_HOST_FINGERPRINT="$fpr" phase_fail auth-fail WORKSTATION_PRIVATE_AUTH_FAILED secrets
  mv "$W/authorized_keys.off" "$W/authorized_keys"
  grep -q "Trusted \[127.0.0.1\]:2222 host key $fpr" "$LOGS/auth-fail.log" || fail "pinned host key not added"
  { [[ ! -e $HOME/workstation-private ]] && [[ -z $(compgen -G "$HOME/.workstation-private.*") ]]; } || fail "failed clone left a checkout or staging dir"
  ok "pinned fingerprint trusted; authentication failure reported; nothing left behind"

  if $is_ubuntu; then
    section "Phase 4: local SOPS-file workflow (no private repo)"
    printf 'UBUNTU_PRO_TOKEN: %s\n' "$TOKEN" >"$W/pro.yaml"; encrypt "$W/pro.yaml" "$W/local.sops.yaml"; rm -f "$W/pro.yaml"
    SECRETS_FILE="$W/local.sops.yaml" phase secrets-local secrets
    [[ -f /tmp/mock-pro/attached && $(cat /tmp/mock-pro/token-sha256) == $(printf '%s' "$TOKEN" | sha256sum | cut -d' ' -f1) ]] \
      || fail "local SECRETS_FILE token not consumed"
    ok "SECRETS_FILE with UBUNTU_PRO_TOKEN still works without a private repo"
    sudo rm -rf /tmp/mock-pro
  fi

  section "Phase 4: check mode before the first clone"
  local kh_before; kh_before="$(sha256sum "$HOME/.ssh/known_hosts" 2>/dev/null || true)"
  WORKSTATION_PRIVATE_REPO="$URL" phase secrets-check-noclone secrets --check
  logged "$LOGS/secrets-check-noclone.log" "would clone the private config repo" || fail "check mode did not report the clone"
  [[ ! -e $HOME/workstation-private && $(sha256sum "$HOME/.ssh/known_hosts" 2>/dev/null || true) == "$kh_before" ]] \
    || fail "check mode cloned or changed known_hosts"
  ok "check mode reports the clone but clones nothing and trusts no host key"

  section "Phase 4: clone the private repo and apply"
  local env=(WORKSTATION_PRIVATE_REPO="$URL" WORKSTATION_MACHINE_PROFILE=ci)
  env "${env[@]}" WORKSTATION_MACHINE_PROFILE=laptop bash -c './bootstrap.sh secrets </dev/null' >"$LOGS/profile-unknown.log" 2>&1 \
    && fail "unknown machine profile accepted"
  grep -q WORKSTATION_PRIVATE_PROFILE_UNKNOWN "$LOGS/profile-unknown.log" || fail "unknown profile: wrong error"
  ok "unknown machine profile rejected"
  env "${env[@]}" bash -c './bootstrap.sh secrets </dev/null' >"$LOGS/secrets1.log" 2>&1 || { tail -40 "$LOGS/secrets1.log"; fail "secrets phase"; }
  expect_clean_recap "$LOGS/secrets1.log"
  [[ -d $HOME/workstation-private/.git ]] || fail "private repo not cloned next to the checkout"
  logged "$LOGS/secrets1.log" "machine profile: ci" || fail "machine profile not applied"
  ok "private repo cloned outside the public checkout; machine profile applied"
  local d=/etc/NetworkManager/system-connections n
  for n in home office; do
    expect_file "$d/workstation-$n.nmconnection" root:root 600
  done
  # Pattern on stdin: sudo closes inherited fds (no <(...)), and the PSK stays out of argv.
  printf 'psk=%s\n' "$PSK" | sudo grep -qxFf - "$d/workstation-home.nmconnection" || fail "psk not written"
  { sudo grep -qx 'ssid=CI Home' "$d/workstation-home.nmconnection" && sudo grep -qx 'key-mgmt=sae' "$d/workstation-office.nmconnection" \
    && sudo grep -qx 'hidden=true' "$d/workstation-office.nmconnection" && sudo grep -qx 'autoconnect-priority=100' "$d/workstation-home.nmconnection"; } \
    || fail "profile content wrong"
  # Glob expanded by root (the dir is 0700); only "not found" (rc 1) passes.
  local hw_rc=0
  sudo bash -c 'grep -qE "^(interface-name|mac-address)" "$1"/workstation-*.nmconnection' _ "$d" || hw_rc=$?
  [[ $hw_rc == 1 ]] || fail "profile bound to hardware, or profiles unreadable (grep rc=$hw_rc)"
  ok "profiles: WPA2-PSK and WPA3-SAE, priority, hidden; portable (no interface/MAC)"
  logged "$LOGS/secrets1.log" "CONFLICT: Wi-Fi network 'conflict' was skipped" || fail "conflict not reported"
  sudo test ! -e "$d/workstation-conflict.nmconnection" || fail "conflicting network written"
  [[ $(sha "$d/manual.nmconnection") == "$manual_sum" && $(sha "$d/unrelated.nmconnection") == "$unrelated_sum" ]] || fail "existing profiles modified"
  ok "existing profile with the same SSID reported, never overwritten; unrelated profile untouched"
  logged "$LOGS/secrets1.log" "NetworkManager is not running; changed profiles load when it starts" || fail "no-NM case not reported"
  if $is_ubuntu; then
    [[ -f /tmp/mock-pro/attached ]] || fail "mock Pro not attached"
    [[ $(cat /tmp/mock-pro/token-sha256) == $(printf '%s' "$TOKEN" | sha256sum | cut -d' ' -f1) ]] || fail "wrong token consumed"
    [[ $(cat /tmp/mock-pro/config-stat) == "root:root 600" ]] || fail "attach config was $(cat /tmp/mock-pro/config-stat)"
    [[ ! -e $(cat /tmp/mock-pro/config-path) ]] || fail "attach config not removed after success"
    expect_absent "token never on the pro command line" "$TOKEN" /tmp/mock-pro/argv.log
    ok "mock Pro: synthetic token consumed via a root 0600 attach config, removed afterwards"
  else
    NOT_TESTED+=("Ubuntu Pro role on $ID (Ubuntu only)")
  fi
  expect_absent "synthetic secrets absent from logs" "$TOKEN" "$LOGS"
  expect_absent "Wi-Fi passphrase absent from logs" "$PSK" "$LOGS"

  section "Phase 4: repeat, verbose, failures"
  env "${env[@]}" bash -c './bootstrap.sh secrets </dev/null' >"$LOGS/secrets2.log" 2>&1 || fail "secrets repeat"
  expect_idempotent "$LOGS/secrets2.log"
  if $is_ubuntu; then
    logged "$LOGS/secrets2.log" "already attached: its token is not decrypted" || fail "attached machine still decrypted the token"
    ok "already attached: token not even decrypted"
    sudo rm -f /tmp/mock-pro/attached
  fi
  env "${env[@]}" bash -c './bootstrap.sh secrets -vvv </dev/null' >"$LOGS/secrets-vvv.log" 2>&1 || fail "verbose secrets run"
  expect_absent "secrets absent from -vvv output" "$TOKEN" "$LOGS/secrets-vvv.log"
  expect_absent "passphrase absent from -vvv output" "$PSK" "$LOGS/secrets-vvv.log"
  expect_absent "no secret in Ansible's dirs or /tmp" "$TOKEN" "$HOME/.ansible" /tmp /root/.ansible
  if $is_ubuntu; then
    sudo rm -f /tmp/mock-pro/attached; sudo touch /tmp/mock-pro/fail
    env "${env[@]}" bash -c './bootstrap.sh secrets </dev/null' >"$LOGS/pro-fail.log" 2>&1 && fail "failed attach not reported"
    grep -q WORKSTATION_PRO_ATTACH_FAILED "$LOGS/pro-fail.log" || fail "attach failure: wrong error"
    [[ ! -e $(cat /tmp/mock-pro/config-path) ]] || fail "attach config left behind after failure"
    sudo rm -f /tmp/mock-pro/fail
    ok "failed mock attach reported; attach config removed after failure"
    local c="$HOME/workstation-private/secrets/ubuntu-pro.sops.yaml"
    printf 'OTHER: x\n' >"$W/o.yaml"; encrypt "$W/o.yaml" "$c"; rm -f "$W/o.yaml"
    env "${env[@]}" bash -c './bootstrap.sh secrets </dev/null' >"$LOGS/pro-schema.log" 2>&1 && fail "missing token accepted"
    grep -q WORKSTATION_SECRET_SCHEMA "$LOGS/pro-schema.log" || fail "missing token: wrong error"
    git -C "$HOME/workstation-private" checkout -q -- secrets/ubuntu-pro.sops.yaml
    ok "secrets file without the required key rejected (schema)"
  fi
  local wf="$HOME/workstation-private/secrets/wifi.sops.yaml"
  python3 - "$wf" <<'PY'
import re, sys
s = open(sys.argv[1]).read(); m = re.search(r"data:([A-Za-z0-9+/]{4})", s)
c = "B" if m.group(1)[0] != "B" else "C"; open(sys.argv[1], "w").write(s[:m.start(1)] + c + s[m.start(1) + 1:])
PY
  env "${env[@]}" bash -c './bootstrap.sh secrets </dev/null' >"$LOGS/tampered.log" 2>&1 && fail "tampered ciphertext accepted"
  grep -q WORKSTATION_DECRYPT_FAILED "$LOGS/tampered.log" || fail "tampered: wrong error"
  git -C "$HOME/workstation-private" checkout -q -- secrets/wifi.sops.yaml
  ok "tampered ciphertext: sops refuses (MAC), run stops"
  printf 'wifi_networks: []\n' >"$wf"
  env "${env[@]}" bash -c './bootstrap.sh secrets </dev/null' >"$LOGS/plaintext.log" 2>&1 && fail "plaintext secrets file accepted"
  grep -q WORKSTATION_SECRETS_FILE_INVALID "$LOGS/plaintext.log" || fail "plaintext: wrong error"
  git -C "$HOME/workstation-private" checkout -q -- secrets/wifi.sops.yaml
  ok "plaintext under an encrypted name rejected before decryption"
  env "${env[@]}" SOPS_AGE_KEY_FILE="$W/other.txt" bash -c './bootstrap.sh secrets </dev/null' >"$LOGS/wrong-id.log" 2>&1 && fail "unauthorised identity decrypted"
  grep -q WORKSTATION_DECRYPT_FAILED "$LOGS/wrong-id.log" || fail "unauthorised identity: wrong error"
  ok "unauthorised age identity cannot decrypt"
  if ansible-playbook configure-secrets.yml </dev/null >"$LOGS/guard.log" 2>&1; then fail "configure-secrets.yml ran directly"; fi
  grep -q WORKSTATION_SECRETS_GUARD "$LOGS/guard.log" || fail "guard: wrong error"
  if WORKSTATION_SECRETS_LOADED=check-mode ansible-playbook configure-secrets.yml </dev/null >"$LOGS/guard2.log" 2>&1; then fail "check-mode marker accepted outside check mode"; fi
  grep -q WORKSTATION_SECRETS_GUARD "$LOGS/guard2.log" || fail "guard2: wrong error"
  ok "direct invocation refused by the guard (specific error)"
  WORKSTATION_PRIVATE_REPO="ssh://tester@127.0.0.1:2222/home/tester/srv/other.git" bash -c './bootstrap.sh secrets </dev/null' >"$LOGS/remote.log" 2>&1 \
    && fail "different remote accepted"
  grep -q WORKSTATION_PRIVATE_REMOTE_MISMATCH "$LOGS/remote.log" || fail "remote mismatch: wrong error"
  ok "existing checkout with a different remote: refused, not switched"
  env "${env[@]}" bash -c './bootstrap.sh secrets </dev/null' >"$LOGS/secrets3.log" 2>&1 || fail "secrets after failures"
  expect_clean_recap "$LOGS/secrets3.log"
  ok "after all failures, a normal run succeeds (safe retry)"

  section "Phase 4: check mode"
  snapshot "$LOGS/snap-sec-before"
  env "${env[@]}" bash -c './bootstrap.sh secrets --check </dev/null' >"$LOGS/secrets-check.log" 2>&1 || fail "secrets --check"
  expect_clean_recap "$LOGS/secrets-check.log"
  logged "$LOGS/secrets-check.log" "secrets are NOT decrypted" || fail "check mode decrypted secrets"
  snapshot "$LOGS/snap-sec-after"
  expect_same_snapshot "$LOGS/snap-sec-before" "$LOGS/snap-sec-after" "secrets check mode"

  section "Private repo lifecycle: status, explicit update, invalid and rewritten upstream"
  env "${env[@]}" bash -c './bootstrap.sh private status </dev/null' >"$LOGS/private-status.log" 2>&1 || fail "private status"
  { grep -q "^Commit: " "$LOGS/private-status.log" && grep -q "^Remote: *$URL" "$LOGS/private-status.log"; } || fail "status output"
  local head0; head0="$(git -C "$HOME/workstation-private" rev-parse HEAD)"
  echo "# reviewed change" >>"$P/config/defaults.yml"
  git -C "$P" -c user.email=ci@example.invalid -c user.name=ci commit -qam "valid change" && git -C "$P" push -q "$HOME/srv/private.git" main
  env "${env[@]}" bash -c './bootstrap.sh secrets </dev/null' >"$LOGS/no-pull.log" 2>&1 || fail "secrets after upstream change"
  [[ $(git -C "$HOME/workstation-private" rev-parse HEAD) == "$head0" ]] || fail "provisioning pulled upstream changes"
  ok "provisioning applies the existing checkout; never pulls"
  env "${env[@]}" bash -c './bootstrap.sh private update </dev/null' >"$LOGS/private-update.log" 2>&1 || { tail -20 "$LOGS/private-update.log"; fail "private update"; }
  [[ $(git -C "$HOME/workstation-private" rev-parse HEAD) == $(git -C "$P" rev-parse HEAD) ]] || fail "update did not fast-forward"
  logged "$LOGS/private-update.log" "valid change" || fail "incoming changes not shown"
  ok "explicit update shows incoming commits and fast-forwards"
  local head1; head1="$(git -C "$HOME/workstation-private" rev-parse HEAD)"
  echo "ufw_enable: false" >>"$P/config/defaults.yml"
  git -C "$P" -c user.email=ci@example.invalid -c user.name=ci commit -qam "invalid change" && git -C "$P" push -q "$HOME/srv/private.git" main
  env "${env[@]}" bash -c './bootstrap.sh private update </dev/null' >"$LOGS/private-invalid.log" 2>&1 && fail "invalid upstream config accepted"
  { grep -q WORKSTATION_PRIVATE_CONFIG_INVALID "$LOGS/private-invalid.log" && [[ $(git -C "$HOME/workstation-private" rev-parse HEAD) == "$head1" ]]; } \
    || fail "invalid update not rejected or checkout moved"
  ok "invalid upstream config (ufw_enable) rejected before the checkout moves"
  git -C "$P" reset -q --hard HEAD~2 && echo "# rewritten" >>"$P/README.md"
  git -C "$P" -c user.email=ci@example.invalid -c user.name=ci commit -qam "rewritten history" && git -C "$P" push -qf "$HOME/srv/private.git" main
  env "${env[@]}" bash -c './bootstrap.sh private update </dev/null' >"$LOGS/private-diverged.log" 2>&1 && fail "rewritten history accepted"
  { grep -q WORKSTATION_PRIVATE_DIVERGED "$LOGS/private-diverged.log" && [[ $(git -C "$HOME/workstation-private" rev-parse HEAD) == "$head1" ]]; } \
    || fail "diverged update not refused or checkout moved"
  ok "rewritten upstream history refused; never force-pulled"
  echo "local edit" >>"$HOME/workstation-private/README.md"
  env "${env[@]}" bash -c './bootstrap.sh private update </dev/null' >"$LOGS/private-dirty.log" 2>&1 && fail "update with local changes"
  { logged "$LOGS/private-dirty.log" "local changes; they are preserved" && grep -q "local edit" "$HOME/workstation-private/README.md"; } || fail "local changes not preserved"
  git -C "$HOME/workstation-private" checkout -q -- README.md
  ok "local changes block the update and are preserved"
  expect_absent "no secret anywhere in the logs" "$TOKEN" "$LOGS"
  expect_absent "no passphrase anywhere in the logs" "$PSK" "$LOGS"
  rm -f local.yml
}

# -----------------------------------------------------------------------------
backup_tests() {
  section "Backups (optional; local restic repository)"
  local env=(WORKSTATION_MACHINE_PROFILE=ci)
  mkdir -p "$HOME/backup-src/sub" && echo "data-1" >"$HOME/backup-src/a.txt" && head -c 100000 /dev/urandom >"$HOME/backup-src/sub/b.bin"
  env "${env[@]}" bash -c './bootstrap.sh backup </dev/null' >"$LOGS/backup-noinit.log" 2>&1 && fail "backup without an initialised repo"
  logged "$LOGS/backup-noinit.log" "isn't initialised" || fail "uninitialised repo: wrong error"
  [[ ! -e $HOME/restic-repo ]] || fail "repository created without backup_init"
  ok "no repository is created without -e backup_init=true"
  env "${env[@]}" bash -c './bootstrap.sh backup -e backup_init=true </dev/null' >"$LOGS/backup1.log" 2>&1 || { tail -30 "$LOGS/backup1.log"; fail "backup setup"; }
  expect_clean_recap "$LOGS/backup1.log"
  expect_file /etc/workstation-backup root:root 700
  expect_file /etc/workstation-backup/restic-password root:root 600
  expect_file /etc/workstation-backup/restic.env root:root 600
  env "${env[@]}" bash -c './bootstrap.sh backup </dev/null' >"$LOGS/backup2.log" 2>&1 || fail "backup repeat"
  expect_idempotent "$LOGS/backup2.log"
  # Run the service the way systemd would (no systemd in containers): password via a
  # credentials dir readable only by the service user, env from the root-only files.
  local cred="$HOME/cred"; install -d -m 700 "$cred"
  sudo install -o tester -m 600 /etc/workstation-backup/restic-password "$cred/restic-password"
  run_backup() {
    sudo bash -c 'set -a; . /etc/workstation-backup/restic.env; . /etc/workstation-backup/backup.env; set +a
      exec runuser -u tester -- env RESTIC_PASSWORD_FILE='"$cred"'/restic-password RESTIC_REPOSITORY="$RESTIC_REPOSITORY" \
        BACKUP_FORGET_ARGS="$BACKUP_FORGET_ARGS" RESTIC_CACHE_DIR='"$HOME"'/.cache/restic /usr/local/libexec/workstation-backup "$0"' "$1"
  }
  local i; for i in 1 2 3 4; do echo "run $i" >"$HOME/backup-src/a.txt"; run_backup backup >>"$LOGS/backup-run.log" 2>&1 || fail "backup run $i"; done
  [[ -s /var/lib/workstation-backup/last-success ]] || fail "no success status"
  local snaps; snaps="$(RESTIC_PASSWORD_FILE="$cred/restic-password" restic -r "$HOME/restic-repo" snapshots --json | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')"
  [[ $snaps == 3 ]] || fail "retention keep_last=3 not applied ($snaps snapshots)"
  ok "backups run as the user; retention keep_last=3 applied"
  RESTIC_PASSWORD_FILE="$cred/restic-password" restic -r "$HOME/restic-repo" restore latest --target "$HOME/restored" >/dev/null
  diff -r "$HOME/backup-src" "$HOME/restored$HOME/backup-src" >/dev/null || fail "restored data differs"
  ok "restore of the latest snapshot matches the source"
  run_backup check >>"$LOGS/backup-run.log" 2>&1 || fail "integrity check"
  [[ -s /var/lib/workstation-backup/last-check ]] || fail "no check status"
  ok "integrity check runs and records its time"
  sudo sed -i "s#^RESTIC_REPOSITORY=.*#RESTIC_REPOSITORY=$HOME/missing-repo#" /etc/workstation-backup/restic.env
  if run_backup backup >>"$LOGS/backup-run.log" 2>&1; then fail "backup to a missing repo succeeded"; fi
  [[ -s /var/lib/workstation-backup/last-failure ]] || fail "failure not recorded"
  ok "a failed backup is recorded for verify"
  sleep 1; run_backup_fix() { sudo sed -i "s#^RESTIC_REPOSITORY=.*#RESTIC_REPOSITORY=$HOME/restic-repo#" /etc/workstation-backup/restic.env; }
  run_backup_fix; run_backup backup >>"$LOGS/backup-run.log" 2>&1 || fail "backup after fix"
  expect_absent "restic password absent from logs" "$RPW" "$LOGS"
}

# -----------------------------------------------------------------------------
dotfiles_tests() {
  section "Phase 5: personalize (chezmoi) with fixture dotfiles"
  local D="$HOME/dots" M="$HOME/.config/workstation-fixture/marker"
  DOTFILES_REPO="file://$HOME/nonexistent" phase_fail dots-badinit WORKSTATION_DOTFILES_INIT_FAILED personalize
  [[ ! -e $HOME/.local/share/chezmoi ]] || [[ -n $(ls -A "$HOME/.local/share/chezmoi") ]] || fail "empty source dir left behind"
  ok "failed initialisation reported; nothing half-done left"
  mkdir -p "$D"; cp -a tests/fixtures/dotfiles/. "$D/"
  git -C "$D" init -q -b main && git -C "$D" add -A && git -C "$D" -c user.email=ci@example.invalid -c user.name=ci commit -qm fixture
  DOTFILES_REPO="file://$D" phase dots1 personalize
  expect_clean_recap "$LOGS/dots1.log"
  [[ $(cat "$M") == applied-by-chezmoi ]] || fail "fixture dotfiles not applied"
  mise where "aqua:sharkdp/hyperfine@1.19.0" >/dev/null 2>&1 || fail "tool declared by dotfiles not installed"
  ok "safe retry: dotfiles cloned and applied; dotfiles-declared mise tool installed"
  DOTFILES_REPO="file://$D" phase dots2 personalize
  expect_idempotent "$LOGS/dots2.log"
  echo "edited by hand" >"$M"
  DOTFILES_REPO="file://$D" phase_fail dots-conflict WORKSTATION_DOTFILES_CONFLICT personalize
  [[ $(cat "$M") == "edited by hand" ]] || fail "locally modified file was overwritten"
  ok "locally modified managed file (git unchanged): detected, reported, not overwritten"
  rm "$M"
  DOTFILES_REPO="file://$D" phase dots3 personalize
  { grep -q 'changed=[1-9]' "$LOGS/dots3.log" && [[ $(cat "$M") == applied-by-chezmoi ]]; } || fail "deleted managed file not restored as a change"
  ok "deleted managed file restored and reported as a change"
  mkdir -p "$D/dot_config/workstation-fixture" && echo "second" >"$D/dot_config/workstation-fixture/new"
  git -C "$D" add -A && git -C "$D" -c user.email=ci@example.invalid -c user.name=ci commit -qm "upstream change"
  DOTFILES_REPO="file://$D" phase dots4 personalize
  expect_idempotent "$LOGS/dots4.log"
  [[ ! -e $HOME/.config/workstation-fixture/new ]] || fail "personalize fetched upstream changes"
  ok "personalize applies the existing checkout; new upstream commit not fetched"
  DOTFILES_REPO="file://$D" phase dots-update update-dotfiles
  [[ $(cat "$HOME/.config/workstation-fixture/new") == second ]] || fail "update-dotfiles did not apply the new commit"
  ok "update-dotfiles fetches (fast-forward) and applies"
  DOTFILES_REPO="file://$HOME/other-dots" phase_fail dots-remote WORKSTATION_DOTFILES_REMOTE_MISMATCH personalize
  ok "different dotfiles remote refused, not switched"
}

if [[ ${1:-} == --inside ]]; then
  inside "${2:?image}"
elif [[ ${1:-} == --export ]]; then
  export_checkout "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" "${2:?output tarball}"
else
  host "$@"
fi
