#!/usr/bin/env bash
# scripts/check-secrets.py + .gitignore default-deny, with a real sops/age round
# trip on a throwaway key. Needs: python3-yaml, mise (sops/age at the pinned versions).
# shellcheck source=tests/regression/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO"

W="$(mktemp -d)"; trap 'rm -rf "$W" "$OUT"' EXIT
# Pinned versions, resolved here (not inside `cd /`); a lookup failure stops the suite.
pin() { python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["mise_tools"][sys.argv[2]])' "$REPO/group_vars/all.yml" "$1"; }
SOPS_PIN="$(pin aqua:getsops/sops)"; AGE_PIN="$(pin aqua:FiloSottile/age)"
[[ -n $SOPS_PIN && -n $AGE_PIN ]] || fail "could not read the sops/age pins"
tools() {
  (cd / && MISE_GLOBAL_CONFIG_FILE=/etc/mise/config.toml mise exec \
    "aqua:getsops/sops@$SOPS_PIN" "aqua:FiloSottile/age@$AGE_PIN" -- "$@")
}
check() { python3 scripts/check-secrets.py "$@"; }
CANARY="canary-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"

echo "== .gitignore: default deny under secrets/"
for f in secrets/plain.yaml secrets/notes.txt secrets/sub/x.sops.yaml x.decrypted.yaml; do
  git check-ignore -q "$f" || fail "$f is not ignored"
done
ok "plaintext files under secrets/ (and decrypted copies) are ignored"
for f in secrets/a.sops.yaml secrets/b.age secrets/README.md secrets/.sops.yaml.example configure-secrets.yml; do
  if git check-ignore -q "$f"; then fail "$f is ignored but must be committable"; fi
done
ok "encrypted files, docs and the configure-secrets.yml playbook are not ignored"

echo "== encrypted file validation (no key needed)"
tools age-keygen -o "$W/key.txt" 2>/dev/null
RECIPIENT="$(tools age-keygen -y "$W/key.txt")"
mkdir -p "$W/secrets"
printf 'wifi_networks:\n  - id: home\n    ssid: Example\n    security: wpa-psk\n    password: %s\n    priority: 5\n' "$CANARY" >"$W/plain.yaml"
tools sops encrypt --age "$RECIPIENT" --input-type yaml --output-type yaml "$W/plain.yaml" >"$W/secrets/wifi.sops.yaml"
expect_ok   "correctly encrypted sops file passes"            check "$W/secrets/wifi.sops.yaml"
cp "$W/plain.yaml" "$W/secrets/fake.sops.yaml"
expect_fail "plaintext under an encrypted-looking name fails" "NOT encrypted" check "$W/secrets/fake.sops.yaml"
expect_absent "the plaintext value is never printed" "$CANARY" "$OUT"
sed 's/^\(\s*mac: \).*/\1ENC[broken]/' "$W/secrets/wifi.sops.yaml" >"$W/secrets/badmac.sops.yaml"
expect_fail "malformed MAC fails" "MAC is missing or malformed" check "$W/secrets/badmac.sops.yaml"
head -n 4 "$W/secrets/wifi.sops.yaml" >"$W/secrets/truncated.sops.yaml"
expect_fail "truncated file fails" "no sops metadata" check "$W/secrets/truncated.sops.yaml"
python3 - "$W/secrets/wifi.sops.yaml" "$W/secrets/partial.sops.yaml" "$CANARY" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1])); d["wifi_networks"][0]["password"] = sys.argv[3]
yaml.safe_dump(d, open(sys.argv[2], "w"))
PY
expect_fail "one plaintext value among encrypted ones fails" "PLAINTEXT" check "$W/secrets/partial.sops.yaml"
expect_absent "the plaintext value is never printed" "$CANARY" "$OUT"
tools sops encrypt --age "$RECIPIENT" --encrypted-regex '^password$' --input-type yaml --output-type yaml "$W/plain.yaml" >"$W/secrets/regex.sops.yaml"
expect_fail "partial encryption (encrypted_regex) fails" "partial encryption" check "$W/secrets/regex.sops.yaml"
printf 'not: [valid' >"$W/secrets/broken.sops.yaml"
expect_fail "corrupted YAML fails" "not valid YAML" check "$W/secrets/broken.sops.yaml"
printf 'notes\n' >"$W/secrets/notes.txt"
expect_fail "any other file under secrets/ fails (default deny)" "default deny" check "$W/secrets/notes.txt"
tools age -r "$RECIPIENT" -o "$W/secrets/blob.age" "$W/plain.yaml"
expect_ok   "age-encrypted file passes" check "$W/secrets/blob.age"
cp "$W/plain.yaml" "$W/secrets/plain.age"
expect_fail "plaintext named .age fails" "not an age-encrypted file" check "$W/secrets/plain.age"

echo "== sops config: public recipients only"
printf 'creation_rules:\n  - path_regex: secrets/.*\\.sops\\.yaml$\n    age: %s\n' "$RECIPIENT" >"$W/.sops.yaml"
expect_ok   "public recipients are allowed" check "$W/.sops.yaml"
cat "$W/key.txt" >>"$W/.sops.yaml"
expect_fail "a private age identity is rejected" "private key material" check "$W/.sops.yaml"
expect_absent "the identity is never printed" "AGE-SECRET-KEY-" "$OUT"

echo "== decryption still authenticates (structure alone proves nothing)"
SOPS_AGE_KEY_FILE="$W/key.txt" expect_ok "valid file decrypts with the right key" tools sops decrypt "$W/secrets/wifi.sops.yaml"
python3 - "$W/secrets/wifi.sops.yaml" "$W/secrets/tampered.sops.yaml" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
# flip one base64 character of the first ENC data field: structure stays valid
m = re.search(r"data:([A-Za-z0-9+/]{4})", s)
c = m.group(1)[0]; r = "B" if c != "B" else "C"
open(sys.argv[2], "w").write(s[:m.start(1)] + r + s[m.start(1) + 1:])
PY
expect_ok "tampered file still looks structurally valid" check "$W/secrets/tampered.sops.yaml"
SOPS_AGE_KEY_FILE="$W/key.txt" expect_fail "...but sops refuses to decrypt it" "rror" tools sops decrypt "$W/secrets/tampered.sops.yaml"
done_suite
