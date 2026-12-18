# shellcheck shell=bash
# Shared helpers for tests/regression/*.sh. Assertions check the SPECIFIC expected
# outcome (exit status AND a marker in the output), so an unrelated failure can
# never count as a pass.
set -Eeuo pipefail
# System tools first: `python3` must be /usr/bin/python3 (with python3-yaml), not a
# user runtime such as a mise-managed Python. Same as CI.
export PATH="/usr/bin:$PATH"

# shellcheck disable=SC2034  # used by the suites that source this file
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASSED=0
SUITE="${SUITE:-$(basename "$0" .sh)}"
OUT="$(mktemp)"
trap 'rm -f "$OUT"' EXIT

fail() { printf '\033[1;31mFAIL [%s]: %s\033[0m\n' "$SUITE" "$*" >&2; exit 1; }
ok()   { PASSED=$((PASSED + 1)); printf '  \033[32mok\033[0m %s\n' "$*"; }

# expect_ok DESC CMD...   : CMD must exit 0.
expect_ok() {
  local desc=$1; shift
  if "$@" >"$OUT" 2>&1; then ok "$desc"; else tail -30 "$OUT" >&2; fail "$desc (exit $?)"; fi
}

# expect_fail DESC MARKER CMD...   : CMD must exit non-zero AND print MARKER (non-empty).
expect_fail() {
  local desc=$1 marker=$2; shift 2
  [[ -n $marker ]] || fail "$desc: expect_fail needs a non-empty marker"
  if "$@" >"$OUT" 2>&1; then tail -30 "$OUT" >&2; fail "$desc: expected failure, got success"; fi
  # Whitespace-insensitive (Ansible's YAML output wraps long messages) and undoes
  # YAML single-quote escaping ('' -> ').
  tr -s '[:space:]' ' ' <"$OUT" | sed "s/''/'/g" | grep -qF -- "$marker" || { tail -30 "$OUT" >&2; fail "$desc: failed, but not with '$marker'"; }
  ok "$desc"
}

# expect_absent DESC NEEDLE FILE...   : grep must say "not found" (exit 1), not error (exit 2).
expect_absent() {
  local desc=$1 needle=$2 rc=0; shift 2
  grep -rqF -- "$needle" "$@" || rc=$?
  case $rc in
    1) ok "$desc" ;;
    0) fail "$desc: found where it must not be" ;;
    *) fail "$desc: grep error (rc=$rc); can't prove absence" ;;
  esac
}

done_suite() { printf '\033[1;32mPASS\033[0m [%s]: %d checks\n' "$SUITE" "$PASSED"; }
