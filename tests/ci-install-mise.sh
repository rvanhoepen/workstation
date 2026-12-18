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

# The key file must hold exactly ONE primary key, the pinned one (subkeys are fine).
# A rotated key fails here on purpose: verify the new one out-of-band, then update
# the pin here and in roles/mise.
primaries="$(gpg --homedir gnupg --batch --show-keys --with-colons key.pub \
  | awk -F: '$1=="pub"{want=1; next} $1=="sub"{want=0; next} $1=="fpr" && want {print $10; want=0}')"
[[ $primaries == "$MISE_KEY_FINGERPRINT" ]] \
  || { echo "mise key file: expected only primary key $MISE_KEY_FINGERPRINT, got: ${primaries:-none}" >&2; exit 1; }
gpg --homedir gnupg --batch --quiet --import key.pub

# Clearsigned checksums: --decrypt verifies the signature and emits the signed text.
# VALIDSIG field 11 is the PRIMARY key of the signing (sub)key, so a signature by a
# legitimate subkey of the pinned key is accepted, and nothing else is.
gpg --homedir gnupg --batch --status-fd 3 --output SHASUMS256.txt --decrypt SHASUMS256.asc 3>status 2>/dev/null
awk -v fpr="$MISE_KEY_FINGERPRINT" '$1=="[GNUPG:]" && $2=="VALIDSIG" && $12==fpr {ok=1} END {exit !ok}' status \
  || { echo "SHASUMS256.asc is not validly signed by $MISE_KEY_FINGERPRINT (or one of its subkeys)" >&2; exit 1; }
[[ $(grep -cE "  (\./)?${asset}\$" SHASUMS256.txt) == 1 ]] || { echo "no unique checksum for $asset" >&2; exit 1; }
grep -E "  (\./)?${asset}\$" SHASUMS256.txt | sed 's#  \./#  #' | sha256sum -c --strict -

# Expected layout: the binary at mise/bin/mise; extract only that member.
listing="$(tar -tzf "$asset")"   # not piped into grep -q: SIGPIPE + pipefail would misreport
grep -qx 'mise/bin/mise' <<<"$listing" || { echo "unexpected archive layout in $asset" >&2; exit 1; }
mkdir -p "$DEST"
tar -xzf "$asset" -C "$DEST" --strip-components=1 mise/bin/mise
echo "$DEST/bin" >> "${GITHUB_PATH:-/dev/null}"
"$DEST/bin/mise" --version
