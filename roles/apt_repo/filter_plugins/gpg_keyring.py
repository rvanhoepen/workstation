# Parses `gpg --show-keys --with-colons` output for roles/apt_repo.
#
# A keyring is acceptable only if its set of PRIMARY keys is exactly what we
# authorised: every required primary key present, and no primary key that isn't
# required or explicitly allowed (documented vendor key rotation). Subkeys of an
# accepted primary key are fine; that's how vendors sign.
from __future__ import annotations


def gpg_primary_fingerprints(colons):
    """Primary-key fingerprints, in order. Subkey fingerprints are excluded."""
    # Each `pub`/`sub` record is followed by an `fpr` record holding its fingerprint.
    fprs, pending = [], None
    for line in str(colons).splitlines():
        fields = line.split(":")
        rec = fields[0]
        if rec in ("pub", "sec"):
            pending = "primary"
        elif rec in ("sub", "ssb"):
            pending = "subkey"
        elif rec == "fpr" and pending and len(fields) > 9:
            if pending == "primary":
                fprs.append(fields[9].upper())
            pending = None
    return fprs


def gpg_revoked_primaries(colons):
    """Primary keys whose validity field says revoked."""
    out = []
    lines = str(colons).splitlines()
    for i, line in enumerate(lines):
        fields = line.split(":")
        if fields[0] == "pub" and len(fields) > 1 and fields[1] == "r":
            for nxt in lines[i + 1:]:
                nf = nxt.split(":")
                if nf[0] == "fpr":
                    out.append(nf[9].upper())
                    break
    return out


def gpg_keyring_problems(colons, rc, required, rotation=None):
    """List of reasons to reject a keyring (empty list = acceptable)."""
    required = [str(f).upper().replace(" ", "") for f in (required or [])]
    allowed = set(required) | {str(f).upper().replace(" ", "") for f in (rotation or [])}
    if int(rc) != 0:
        return ["not a readable OpenPGP keyring (gpg failed: malformed or corrupted)"]
    primaries = gpg_primary_fingerprints(colons)
    if not primaries:
        return ["contains no OpenPGP primary key (malformed or empty)"]
    problems = []
    missing = [f for f in required if f not in primaries]
    if missing:
        problems.append("missing required key(s): " + ", ".join(missing))
    unexpected = [f for f in primaries if f not in allowed]
    if unexpected:
        problems.append("contains UNAUTHORISED key(s): " + ", ".join(unexpected))
    revoked = [f for f in gpg_revoked_primaries(colons) if f in required]
    if revoked:
        problems.append("required key(s) revoked: " + ", ".join(revoked))
    return problems


class FilterModule:
    def filters(self):
        return {
            "gpg_primary_fingerprints": gpg_primary_fingerprints,
            "gpg_keyring_problems": gpg_keyring_problems,
        }
