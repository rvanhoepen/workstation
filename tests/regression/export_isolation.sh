#!/usr/bin/env bash
# The integration test container receives ONLY tracked files (with their working-
# tree content), via tests/integration.sh --export. Proven on a disposable clone
# with synthetic personal files, so nothing in your real checkout is touched.
# shellcheck source=tests/regression/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

W="$(mktemp -d)"; trap 'rm -rf "$W" "$OUT"' EXIT
CANARY="canary-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"

# Disposable copy of the repo's tracked files, committed in a fresh repo.
mkdir "$W/repo"
(cd "$REPO" && git ls-files -z --cached | xargs -0 -r cp --parents -t "$W/repo" 2>/dev/null) || true  # deleted-but-tracked paths are skipped
git -C "$W/repo" init -q
git -C "$W/repo" add -A
git -C "$W/repo" -c user.email=t@example.invalid -c user.name=t commit -qm base

# Synthetic personal files: ignored, untracked, and a private checkout nearby.
printf 'ufw_rules: [{port: "1", comment: %s}]\n' "$CANARY" >"$W/repo/local.yml"
mkdir -p "$W/repo/secrets"; printf 'TOKEN: %s\n' "$CANARY" >"$W/repo/secrets/plain.yaml"
printf 'API_KEY=%s\n' "$CANARY" >"$W/repo/.env"
printf '%s\n' "$CANARY" >"$W/repo/untracked-notes.txt"
mkdir -p "$W/workstation-private/secrets"; printf '%s\n' "$CANARY" >"$W/workstation-private/secrets/x"
# A reviewed working-tree change to a tracked file IS exported.
printf '\n# reviewed change %s\n' "marker-ok" >>"$W/repo/README.md"

bash "$W/repo/tests/integration.sh" --export "$W/export.tar"
mkdir "$W/x"; tar -xf "$W/export.tar" -C "$W/x"

for f in local.yml secrets/plain.yaml .env untracked-notes.txt .git; do
  [[ ! -e $W/x/src/$f ]] || fail "$f was exported"
done
ok "ignored, untracked and git metadata are not exported"
expect_absent "no personal value anywhere in the export" "$CANARY" "$W/x"
[[ ! -e $W/x/workstation-private ]] || fail "private checkout exported"; ok "the private checkout next to the repo is not exported"
grep -q "marker-ok" "$W/x/src/README.md" || fail "working-tree change to a tracked file was not exported"
ok "working-tree changes to tracked files are exported (reviewable changes can be tested)"
[[ -f $W/x/src/bootstrap.sh && -f $W/x/src/tests/fixtures/private/config/defaults.yml ]] || fail "tracked files or fixtures missing"
ok "tracked files and test fixtures are exported"
docker_lines="$(grep -E 'docker (run|create)' "$REPO/tests/integration.sh" || true)"
if grep -qE -- '(^| )(-v|--volume|--mount)( |=)' <<<"$docker_lines"; then fail "integration.sh bind-mounts host paths"; fi
if grep -q 'docker.sock' "$REPO/tests/integration.sh"; then fail "integration.sh references the Docker socket"; fi
ok "integration.sh uses no bind mounts and no Docker socket"
done_suite
