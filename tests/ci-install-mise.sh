#!/usr/bin/env bash
#
# CI only: install a pinned mise binary, verified against mise's GPG-signed
# SHASUMS256 (same release key the workstation pins in roles/mise). CI then runs
# lint/security tools at the exact versions pinned in group_vars/all.yml
# (`mise exec <backend>@<version>`), so there's no second tool inventory.
#
# Workstations get mise from its apt repo instead (roles/mise); this script
# never runs there.
set -Eeuo pipefail

MISE_VERSION="v2026.12.11"
# Public OpenPGP fingerprint (not a secret); same as roles/mise key_fingerprints.
MISE_KEY_FINGERPRINT="24853EC9F655CE80B48E6C3A8B81C9D17413A06D"  # gitleaks:allow (public key fingerprint)
DEST="${1:-${RUNNER_TEMP:?set RUNNER_TEMP or pass a destination dir}/mise}"

case "$(uname -m)" in
  x86_64) arch=x64 ;;
  aarch64) arch=arm64 ;;
  *) echo "unsupported arch $(uname -m)" >&2; exit 1 ;;
esac
asset="mise-${MISE_VERSION}-linux-${arch}.tar.gz"
base="https://github.com/jdx/mise/releases/download/${MISE_VERSION}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
mkdir -m 700 gnupg

curl -fsSLo key.pub https://mise.jdx.dev/gpg-key.pub
curl -fsSLO "$base/SHASUMS256.asc"
curl -fsSLO "$base/$asset"

gpg --homedir gnupg --batch --quiet --import key.pub
gpg --homedir gnupg --batch --with-colons --list-keys \
  | awk -F: '$1=="fpr"{print $10}' | grep -qx "$MISE_KEY_FINGERPRINT" \
  || { echo "mise signing key fingerprint mismatch" >&2; exit 1; }

# Clearsigned checksums: --decrypt verifies the signature and emits the signed text.
gpg --homedir gnupg --batch --status-fd 3 --output SHASUMS256.txt --decrypt SHASUMS256.asc 3>status 2>/dev/null
grep -q "^\[GNUPG:\] VALIDSIG $MISE_KEY_FINGERPRINT " status \
  || { echo "SHASUMS256.asc is not validly signed by $MISE_KEY_FINGERPRINT" >&2; exit 1; }
grep -E "  (\./)?${asset}\$" SHASUMS256.txt | sed 's#  \./#  #' | sha256sum -c --strict -

mkdir -p "$DEST"
tar -xzf "$asset" -C "$DEST" --strip-components=1 mise/bin/mise
echo "$DEST/bin" >> "${GITHUB_PATH:-/dev/null}"
"$DEST/bin/mise" --version
