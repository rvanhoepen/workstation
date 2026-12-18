#!/usr/bin/env bash
# roles/apt_repo keyring verification against disposable, locally generated keys.
# Needs: ansible-playbook, gpg. Cases needing root-owned files use passwordless
# sudo when available (CI, test containers) and are reported as skipped otherwise.
# shellcheck source=tests/regression/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

W="$(mktemp -d)"
cleanup_w() { sudo -n rm -rf "$W" 2>/dev/null || rm -rf "$W"; rm -f "$OUT"; }
trap cleanup_w EXIT
export GNUPGHOME="$W/gnupg"; mkdir -m 700 "$GNUPGHOME"

newkey() {  # newkey NAME -> prints primary fingerprint
  gpg --batch --quiet --passphrase '' --quick-gen-key "regression-$1 <$1@example.invalid>" ed25519 sign never
  gpg --batch --with-colons --list-keys "$1@example.invalid" | awk -F: '$1=="fpr"{print $10; exit}'
}
export_keys() { gpg --batch --export "$@"; }  # binary keyring of the given keys

A="$(newkey a)"; B="$(newkey b)"; C="$(newkey c)"
# Legitimate subkeys on A (signing + encryption), as real vendor keys have.
gpg --batch --quiet --passphrase '' --quick-add-key "$A" ed25519 sign never
gpg --batch --quiet --passphrase '' --quick-add-key "$A" cv25519 encr never

export_keys "$A" >"$W/a.gpg"
export_keys "$B" >"$W/b.gpg"
export_keys "$A" "$B" >"$W/ab.gpg"
gpg --batch --armor --export "$A" >"$W/a.asc"
head -c 600 /dev/urandom >"$W/garbage.gpg"
printf -- '-----BEGIN PGP PUBLIC KEY BLOCK-----\n\nnot a key\n-----END PGP PUBLIC KEY BLOCK-----\n' >"$W/malformed.asc"
mkdir -m 700 "$W/scratch"

verify() {  # verify KEYRING REQUIRED_JSON [ROTATION_JSON]
  ansible-playbook "$REPO/tests/regression/apt_keyring.yml" -e mode=verify -e "keyring=$1" \
    -e "{\"required\": $2, \"rotation\": ${3:-[]}}" -e "gnupg_home=$W/scratch"
}
role() {  # role KEY_URL KEY_PATH REQUIRED_JSON
  ansible-playbook "$REPO/tests/regression/apt_keyring.yml" -e mode=role -e "key_url=$1" \
    -e "key_path=$2" -e "{\"required\": $3}"
}

cd "$REPO"
echo "== apt keyring verification (disposable keys)"
expect_ok   "1. correct key accepted"                          verify "$W/a.gpg" "[\"$A\"]"
expect_ok   "1b. armored correct key accepted"                 verify "$W/a.asc" "[\"$A\"]"
expect_fail "2. wrong key rejected"            "UNAUTHORISED"  verify "$W/b.gpg" "[\"$A\"]"
expect_fail "3. missing required key rejected" "missing required key(s): $C" verify "$W/a.gpg" "[\"$A\", \"$C\"]"
expect_fail "4. expected + extra key rejected" "UNAUTHORISED key(s): $B" verify "$W/ab.gpg" "[\"$A\"]"
expect_ok   "4b. extra key allowed only via documented rotation" verify "$W/ab.gpg" "[\"$A\"]" "[\"$B\"]"
[[ $(gpg --show-keys --with-colons "$W/a.gpg" | grep -c '^sub:') -ge 2 ]] || fail "test key A lacks subkeys"
expect_ok   "5. primary key with legitimate subkeys accepted"  verify "$W/a.gpg" "[\"$A\"]"
expect_fail "6. random bytes rejected"   "WORKSTATION_APT_KEY_REJECTED" verify "$W/garbage.gpg" "[\"$A\"]"
expect_fail "6b. malformed armor rejected" "WORKSTATION_APT_KEY_REJECTED" verify "$W/malformed.asc" "[\"$A\"]"

echo "== whole role: download path"
expect_fail "downloaded key with an extra key is rejected before install" "UNAUTHORISED" \
  role "file://$W/ab.gpg" "$W/installed/new.gpg" "[\"$A\"]"
[[ ! -e $W/installed/new.gpg ]] || fail "rejected key was installed"
ok "rejected key was not installed"

echo "== whole role: existing keyring"
cp "$W/ab.gpg" "$W/user-owned.gpg"
expect_fail "7a. existing keyring not owned by root rejected" "must be a regular root:root file" \
  role "file:///nonexistent" "$W/user-owned.gpg" "[\"$A\"]"
if sudo -n true 2>/dev/null; then
  sudo install -o root -g root -m 0644 "$W/ab.gpg" "$W/root-ab.gpg"
  expect_fail "7. existing root-owned keyring with an unexpected key rejected" "UNAUTHORISED key(s): $B" \
    role "file:///nonexistent" "$W/root-ab.gpg" "[\"$A\"]"
  cmp -s "$W/ab.gpg" "$W/root-ab.gpg" || fail "rejected keyring was modified"
  ok "7. rejected keyring left untouched"
  sudo install -o root -g root -m 0666 "$W/a.gpg" "$W/root-writable.gpg"
  expect_fail "7c. world-writable keyring rejected" "must be a regular root:root file" \
    role "file:///nonexistent" "$W/root-writable.gpg" "[\"$A\"]"
  sudo install -o root -g root -m 0644 "$W/a.gpg" "$W/root-a.gpg"
  expect_ok "8. existing correct root-owned keyring accepted" role "file:///nonexistent" "$W/root-a.gpg" "[\"$A\"]"
else
  echo "  SKIPPED (no passwordless sudo): cases 7, 7c, 8 need a root-owned keyring"
fi
done_suite
