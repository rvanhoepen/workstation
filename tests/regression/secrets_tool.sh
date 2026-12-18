#!/usr/bin/env bash
# scripts/manage-secrets.py (./bootstrap.sh secret ...): import Wi-Fi from a mock
# NetworkManager, set other secrets, round-trip through real sops/age with a
# throwaway key, in a disposable private repo. Synthetic values only.
# Needs: python3-yaml, mise (sops/age at the pinned versions), passwordless sudo
# for the "passphrase readable only by root" case (CI runners and the test image).
# shellcheck source=tests/regression/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO"

W="$(mktemp -d)"; trap 'rm -rf "$W" "$OUT"' EXIT
pin() { python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["mise_tools"][sys.argv[2]])' "$REPO/group_vars/all.yml" "$1"; }
SOPS_PIN="$(pin aqua:getsops/sops)"; AGE_PIN="$(pin aqua:FiloSottile/age)"
[[ -n $SOPS_PIN && -n $AGE_PIN ]] || fail "could not read the sops/age pins"
tools() {
  (cd / && MISE_GLOBAL_CONFIG_FILE=/etc/mise/config.toml mise exec \
    "aqua:getsops/sops@$SOPS_PIN" "aqua:FiloSottile/age@$AGE_PIN" -- "$@")
}
P="$W/private"
st() { tools python3 "$REPO/scripts/manage-secrets.py" --private-dir "$P" "$@"; }
dec() { tools sops decrypt --output-type json "$P/secrets/$1.sops.yaml"; }
field() { dec "$1" | python3 -c "import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))" "$2"; }
rnd() { od -An -N8 -tx1 /dev/urandom | tr -d ' \n'; }
PSK_HOME="home-$(rnd)"; PSK_ROOT="root-$(rnd)"; PSK_NEW="new-$(rnd)"; TOKEN="C1$(rnd)"; RPW="restic-$(rnd)"; AWS="aws-$(rnd)"

# Throwaway age key and a disposable private repo.
tools age-keygen -o "$W/key.txt" 2>/dev/null; RECIPIENT="$(tools age-keygen -y "$W/key.txt")"
tools age-keygen -o "$W/other.txt" 2>/dev/null
export SOPS_AGE_KEY_FILE="$W/key.txt"
cp -r tests/fixtures/private "$P"; git -C "$P" init -q

# Mock nmcli: fixture next to the script (sudo drops the environment).
mkdir "$W/nm"
cat >"$W/nm/nmcli" <<'PY'
#!/usr/bin/env python3
import json, os, sys
d = os.path.dirname(os.path.abspath(__file__))
conns = json.load(open(os.path.join(d, "nm.json")))
open(os.path.join(d, "argv.log"), "a").write(" ".join(sys.argv[1:]) + "\n")
a = sys.argv[1:]
esc = lambda s: s.replace("\\", "\\\\").replace(":", "\\:")
if a[:5] == ["--terse", "--fields", "NAME,UUID,TYPE", "connection", "show"]:
    for c in conns:
        print(":".join(esc(c[k]) for k in ("name", "uuid", "type")))
    sys.exit(0)
secrets = a[0] == "--show-secrets"
if secrets:
    a = a[1:]
assert a[0] == "--get-values" and a[2:5] == ["connection", "show", "uuid"], a
c = next(c for c in conns if c["uuid"] == a[5])
f = a[1]
if f == "802-11-wireless-security.psk":
    ok = secrets and (not c.get("root_only") or os.geteuid() == 0)
    print(esc(c.get("psk", "")) if ok else "")
else:
    print(esc(str(c.get(f, ""))))
PY
chmod +x "$W/nm/nmcli"
nmjson() {  # nmjson HOME_PSK
  cat >"$W/nm/nm.json" <<EOF
[
 {"name": "Home Net", "uuid": "u1", "type": "802-11-wireless", "802-11-wireless.ssid": "Home Net",
  "802-11-wireless-security.key-mgmt": "wpa-psk", "psk": "$1", "802-11-wireless.hidden": "no",
  "connection.autoconnect": "yes", "connection.autoconnect-priority": "10"},
 {"name": "Office:5G", "uuid": "u2", "type": "802-11-wireless", "802-11-wireless.ssid": "Office:5G",
  "802-11-wireless-security.key-mgmt": "sae", "psk": "$PSK_ROOT", "root_only": true,
  "802-11-wireless.hidden": "yes", "connection.autoconnect": "no", "connection.autoconnect-priority": "0"},
 {"name": "Corp", "uuid": "u3", "type": "802-11-wireless", "802-11-wireless.ssid": "Corp",
  "802-11-wireless-security.key-mgmt": "wpa-eap"},
 {"name": "Cafe", "uuid": "u4", "type": "802-11-wireless", "802-11-wireless.ssid": "Cafe",
  "802-11-wireless-security.key-mgmt": ""},
 {"name": "workstation-home", "uuid": "u5", "type": "802-11-wireless", "802-11-wireless.ssid": "Home Net",
  "802-11-wireless-security.key-mgmt": "wpa-psk"},
 {"name": "Wired", "uuid": "u6", "type": "802-3-ethernet"}
]
EOF
}
nmjson "$PSK_HOME"
export WORKSTATION_NMCLI="$W/nm/nmcli"
all_secrets=("$PSK_HOME" "$PSK_ROOT" "$PSK_NEW" "$TOKEN" "$RPW" "$AWS")
no_plaintext() {  # no synthetic secret in the command output or anywhere in the repo
  local s
  for s in "${all_secrets[@]}"; do
    expect_absent "$1 (output)" "$s" "$OUT"
    expect_absent "$1 (repo files)" "$s" "$P"
  done
}

echo "== preconditions"
expect_fail "no .sops.yaml: refuses, explains" ".sops.yaml is missing" st show wifi
printf 'creation_rules:\n  - path_regex: secrets/.*\\.sops\\.yaml$\n    age: %s\n' "$RECIPIENT" >"$P/.sops.yaml"
expect_fail "not a git checkout: refuses" "is not a checkout" tools python3 "$REPO/scripts/manage-secrets.py" --private-dir "$W" show wifi

echo "== wifi-import"
expect_fail "no TTY and no --select: refuses" "needs a terminal" st wifi-import
expect_fail "unknown SSID: refuses" "not saved on this machine: Nope" st wifi-import --select "Home Net,Nope"
[[ ! -e $P/secrets/wifi.sops.yaml ]] || fail "file written after a refused import"
expect_ok "imports WPA2 + WPA3 networks (one readable only via sudo)" st wifi-import --select "Home Net,Office:5G"
{ grep -qF "skipped 'Corp': security 'wpa-eap'" "$OUT" && grep -qF "skipped 'Cafe': security 'open'" "$OUT" \
  && grep -qF "skipped 'workstation-home': created by this repo" "$OUT"; } || fail "skipped networks not reported"
ok "enterprise, open and repo-managed profiles skipped with reasons"
grep -q -- '--show-secrets' "$W/nm/argv.log" || fail "psk not requested with --show-secrets"
no_plaintext "passphrases never printed or written in plaintext"
expect_ok "result is a well-formed sops file" python3 scripts/check-secrets.py --sops-file "$P/secrets/wifi.sops.yaml"
[[ $(field wifi 'sorted(n["id"] for n in d["wifi_networks"])') == "['home-net', 'office-5g']" ]] || fail "ids"
[[ $(field wifi '[n["password"] for n in d["wifi_networks"] if n["id"]=="home-net"][0]') == "$PSK_HOME" ]] || fail "home psk"
[[ $(field wifi '[n["password"] for n in d["wifi_networks"] if n["id"]=="office-5g"][0]') == "$PSK_ROOT" ]] || fail "root-only psk"
[[ $(field wifi '[(n["security"], n["hidden"], n["autoconnect"], n["priority"]) for n in d["wifi_networks"] if n["id"]=="office-5g"][0]') == "('sae', True, False, 0)" ]] \
  || fail "settings not imported"
ok "decrypts to the imported networks: ids from SSIDs (':' handled), passphrases, WPA3, hidden, autoconnect, priority"
[[ -z $(find "$P/secrets" -name '.tmp-*') ]] || fail "temp files left behind"; ok "no temp files left behind"
before="$(sha256sum "$P/secrets/wifi.sops.yaml")"
nmjson "$PSK_NEW"
expect_ok "re-import without --replace (no TTY): keeps existing entries" st wifi-import --select "Home Net"
{ grep -qF "kept the existing entry for 'Home Net'" "$OUT" && [[ $(sha256sum "$P/secrets/wifi.sops.yaml") == "$before" ]]; } \
  || fail "existing entry changed without confirmation"
ok "existing entry kept; file untouched"
expect_ok "--replace updates the passphrase" st wifi-import --select "Home Net" --replace
[[ $(field wifi '[n["password"] for n in d["wifi_networks"] if n["id"]=="home-net"][0]') == "$PSK_NEW" ]] || fail "not replaced"
[[ $(field wifi 'len(d["wifi_networks"])') == 2 ]] || fail "replace duplicated the entry"
ok "replaced in place (same id, no duplicate)"
expect_ok "show wifi masks passphrases" st show wifi
grep -qF "home-net: ssid 'Home Net', wpa-psk, password ********" "$OUT" || fail "show output"
no_plaintext "show prints no secret"
before="$(sha256sum "$P/secrets/wifi.sops.yaml")"
SOPS_AGE_KEY_FILE="$W/other.txt" expect_fail "unauthorised identity can't merge" "could not decrypt" st wifi-import --select "Home Net" --replace
[[ $(sha256sum "$P/secrets/wifi.sops.yaml") == "$before" ]] || fail "file changed after failed decryption"; ok "file unchanged after the failure"

echo "== set / unset"
printf '%s\n' "bad token!" | expect_fail "invalid Pro token rejected by the schema" "unexpected format" st set ubuntu-pro --stdin
[[ ! -e $P/secrets/ubuntu-pro.sops.yaml ]] || fail "invalid token written"
printf '%s\n' "$TOKEN" | expect_ok "Ubuntu Pro token (stdin)" st set ubuntu-pro --stdin
[[ $(field ubuntu-pro 'd["UBUNTU_PRO_TOKEN"]') == "$TOKEN" ]] || fail "token"
printf '%s\n' "C1other" | expect_fail "existing token not replaced without confirmation" "left unchanged" st set ubuntu-pro --stdin
printf '%s\n' "$AWS" | expect_fail "backups-env before a password: refuses" "set backups-password first" st set backups-env AWS_ACCESS_KEY_ID --stdin
printf '%s\n' "short" | expect_fail "short restic password rejected" "at least 12 characters" st set backups-password --stdin
printf '%s\n' "$RPW" | expect_ok "restic password (stdin)" st set backups-password --stdin
printf '%s\n' "$AWS" | expect_ok "repository credential" st set backups-env AWS_ACCESS_KEY_ID --stdin
printf '%s\n' "x" | expect_fail "arbitrary env var rejected" "not a supported repository credential" st set backups-env LD_PRELOAD --stdin
[[ $(field backups 'd["restic_password"]') == "$RPW" && $(field backups 'd["restic_env"]["AWS_ACCESS_KEY_ID"]') == "$AWS" ]] || fail "backups content"
ok "backups file holds the password and the credential"
expect_fail "changing an existing password needs confirmation" "left unchanged" st set backups-password --generate
expect_ok "generated password (--yes)" st set backups-password --generate --yes
grep -qF "restic key add" "$OUT" || fail "no warning about the repository's own password"
new="$(field backups 'd["restic_password"]')"
[[ $new != "$RPW" && ${#new} -ge 32 ]] || fail "password not regenerated"
expect_absent "generated password not printed" "$new" "$OUT"
[[ $(field backups 'd["restic_env"]["AWS_ACCESS_KEY_ID"]') == "$AWS" ]] || fail "credential lost on password change"
ok "generated, not printed; warns about restic key add; keeps the credentials"
expect_ok "unset a credential" st unset backups-env AWS_ACCESS_KEY_ID
[[ $(field backups '"restic_env" in d') == False ]] || fail "not unset"
no_plaintext "no secret printed or in plaintext anywhere"
if git -C "$P" status --porcelain --ignored --untracked-files=all \
    | grep -vqE '^\?\? (secrets/(wifi|ubuntu-pro|backups)\.sops\.yaml|\.sops\.yaml|README\.md|\.gitignore|config/.*)$'; then
  git -C "$P" status --porcelain --ignored --untracked-files=all >&2; fail "unexpected files written to the private repo"
fi
ok "only the secrets files were written"
done_suite
