#!/usr/bin/env bash
#
# Static + security checks. Same script locally and in CI.
#   tests/lint.sh [lint|security|all]     default: all
#   (security-gitleaks / security-zizmor run one scanner; used by CI jobs)
#
# Tools: shellcheck, yamllint, ansible-lint, ansible from apt (base_packages);
# actionlint, zizmor, gitleaks via mise at the versions pinned in group_vars/all.yml
# (`mise exec <backend>@<version>`), so local runs and CI use identical versions.
# Set GH_TOKEN to enable zizmor's online audits (CI passes the read-only job token).
set -Eeuo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

MODE="${1:-all}"
failures=()

# Tools that read these reject empty values; treat empty as unset.
[[ -n ${GITHUB_TOKEN:-} ]] || unset GITHUB_TOKEN
[[ -n ${GH_TOKEN:-} ]] || unset GH_TOKEN

step() { printf '\n\033[1m== %s\033[0m\n' "$1"; }
run()  { local name=$1; shift; step "$name"; if "$@"; then echo "ok"; else failures+=("$name"); fi; }

# Pinned version of a mise tool from group_vars/all.yml (single source of truth).
pin() {
  python3 -c 'import sys, yaml; print(yaml.safe_load(open("group_vars/all.yml"))["mise_tools"][sys.argv[1]])' "$1"
}
mx() { local spec=$1; shift; mise exec "${spec}@$(pin "$spec")" -- "$@"; }

shell_scripts() { git ls-files -z -- '*.sh' | xargs -0 -r printf '%s\n'; }

lint() {
  # shellcheck disable=SC2046  # word splitting of the file list is intended
  run shellcheck shellcheck $(shell_scripts)
  run yamllint yamllint --strict .
  run "ansible syntax" ansible-playbook --syntax-check provision.yml personalize.yml secrets.yml upgrade.yml
  run ansible-lint ansible-lint
  run actionlint mx aqua:rhysd/actionlint actionlint
}

# --redact: findings never print the secret value.
gitleaks_scan() { run "gitleaks (full history)" mx aqua:gitleaks/gitleaks gitleaks git --redact --verbose .; }

zizmor_scan() {
  if [[ -n ${GH_TOKEN:-} ]]; then
    run zizmor mx aqua:zizmorcore/zizmor zizmor --persona regular .github/workflows
  else
    run "zizmor (offline)" mx aqua:zizmorcore/zizmor zizmor --persona regular --offline .github/workflows
  fi
}

case "$MODE" in
  lint) lint ;;
  security) gitleaks_scan; zizmor_scan ;;
  security-gitleaks) gitleaks_scan ;;
  security-zizmor) zizmor_scan ;;
  all) lint; gitleaks_scan; zizmor_scan ;;
  *) echo "usage: $0 [lint|security|security-gitleaks|security-zizmor|all]" >&2; exit 2 ;;
esac

if ((${#failures[@]})); then
  printf '\n\033[1;31mFAILED: %s\033[0m\n' "${failures[*]}"
  exit 1
fi
printf '\n\033[1;32mAll %s checks passed.\033[0m\n' "$MODE"
