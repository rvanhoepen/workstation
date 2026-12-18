#!/usr/bin/env python3
"""Structural validation of secret files, without any decryption key.

    scripts/check-secrets.py [FILE...]     no args: every tracked or staged candidate

Used by pre-commit, CI (tests/lint.sh) and bootstrap.sh (before decrypting). It
prints file names and reasons only, never file contents.

What it proves: a file LOOKS like a complete sops/age encryption. Every value is a
sops ENC[...] envelope, the sops metadata (MAC, age recipients) is present, and
nothing is left in plaintext. What it cannot prove without a key: that the
ciphertext is authentic or decryptable. sops checks the MAC when it decrypts
(phase 4), and that is the authenticated step.

Policy for files under a `secrets/` directory: default deny. Allowed:
  *.sops.yaml / *.sops.yml   fully encrypted: every value is a sops ENC[...] envelope
  *.age                      age-encrypted (binary or armored)
  .sops.yaml(.example)       sops config: public recipients only
  README.md                  documentation, must not contain key material
"""
import os
import re
import subprocess
import sys

import yaml

ENC_RE = re.compile(
    r"^ENC\[AES256_GCM,data:[A-Za-z0-9+/=]*,iv:[A-Za-z0-9+/=]+,tag:[A-Za-z0-9+/=]+,"
    r"type:(str|int|float|bool|bytes|comment)\]$"
)
PRIVATE_KEY_MARKERS = ("AGE-SECRET-KEY-", "AGE-PLUGIN-YUBIKEY-", "-----BEGIN OPENSSH PRIVATE KEY",
                       "-----BEGIN PRIVATE KEY", "-----BEGIN RSA PRIVATE KEY", "-----BEGIN EC PRIVATE KEY")
PARTIAL_ENCRYPTION_OPTIONS = ("encrypted_regex", "unencrypted_regex", "encrypted_suffix",
                              "encrypted_comment_regex", "unencrypted_comment_regex")
SOPS_REQUIRED = ("mac", "lastmodified", "version")


def candidates():
    """Tracked + staged files that are, or claim to be, secrets."""
    out = subprocess.run(["git", "ls-files", "-z", "--cached"], capture_output=True, check=True).stdout
    files = [f for f in out.decode().split("\0") if f]
    return sorted(f for f in files if is_candidate(f))


def is_candidate(path):
    base = os.path.basename(path)
    return (
        "/secrets/" in f"/{path}"
        or re.search(r"\.sops\.(ya?ml|json)$", base) is not None
        or base.endswith(".age")
        or base in (".sops.yaml", ".sops.yaml.example")
    )


def has_key_material(text):
    return any(m in text for m in PRIVATE_KEY_MARKERS)


def check_sops_config(path, text):
    if has_key_material(text):
        return "contains private key material (only PUBLIC recipients belong in a sops config)"
    try:
        doc = yaml.safe_load(text)
    except yaml.YAMLError:
        return "not valid YAML"
    if not isinstance(doc, dict) or not isinstance(doc.get("creation_rules"), list):
        return "sops config without a creation_rules list"
    return None


def check_sops_file(path, text):
    if has_key_material(text):
        return "contains private key material"
    try:
        doc = yaml.safe_load(text)
    except yaml.YAMLError:
        return "not valid YAML (corrupted?)"
    if not isinstance(doc, dict):
        return "not a YAML mapping"
    meta = doc.get("sops")
    if not isinstance(meta, dict):
        return "no sops metadata: this file is NOT encrypted"
    for k in SOPS_REQUIRED:
        if k not in meta:
            return f"sops metadata lacks '{k}' (truncated or hand-edited?)"
    if not isinstance(meta["mac"], str) or not ENC_RE.match(meta["mac"]):
        return "sops MAC is missing or malformed"
    for opt in PARTIAL_ENCRYPTION_OPTIONS:
        if opt in meta:
            return f"partial encryption ({opt}) is not allowed: every value must be encrypted"
    recipients = meta.get("age") or []
    if not recipients:
        return "no age recipients in the sops metadata"
    for r in recipients:
        if not isinstance(r, dict) or not str(r.get("recipient", "")).startswith("age1"):
            return "malformed age recipient entry"
        if "BEGIN AGE ENCRYPTED FILE" not in str(r.get("enc", "")):
            return "age recipient without an encrypted data key"
    data = {k: v for k, v in doc.items() if k != "sops"}
    if not data:
        return "no secrets in the file"
    return check_leaves(data, "")


def check_leaves(node, where):
    """Every leaf must be a sops ENC[...] envelope; no key may opt out of encryption."""
    if isinstance(node, dict):
        for key, value in node.items():
            path = f"{where}.{key}" if where else str(key)
            if str(key).endswith("_unencrypted"):
                return f"key {path!r} uses the _unencrypted suffix: not allowed"
            reason = check_leaves(value, path)
            if reason:
                return reason
        return None
    if isinstance(node, list):
        for i, value in enumerate(node):
            reason = check_leaves(value, f"{where}[{i}]")
            if reason:
                return reason
        return None
    if not isinstance(node, str) or not ENC_RE.match(node):
        return f"value at {where} is not a sops ENC[...] envelope (PLAINTEXT?)"
    return None


def check_age_file(path, raw):
    if raw.startswith(b"age-encryption.org/v1\n") or raw.startswith(b"-----BEGIN AGE ENCRYPTED FILE-----"):
        return None
    return "not an age-encrypted file"


def check(path):
    base = os.path.basename(path)
    try:
        raw = open(path, "rb").read()
    except OSError as e:
        return f"unreadable ({e.strerror})"
    if base.endswith(".age"):
        return check_age_file(path, raw)
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return "binary file where text was expected"
    if base in (".sops.yaml", ".sops.yaml.example"):
        return check_sops_config(path, text)
    if re.search(r"\.sops\.(ya?ml|json)$", base):
        return check_sops_file(path, text)
    if "/secrets/" in f"/{path}" and base == "README.md":
        return "contains private key material" if has_key_material(text) else None
    if "/secrets/" in f"/{path}":
        return "not allowed in secrets/ (default deny: only *.sops.yaml, *.age, .sops.yaml.example, README.md)"
    return None


def main(argv):
    if argv[:1] == ["--sops-file"]:  # bootstrap.sh: validate as a sops file whatever its name
        failed = 0
        for f in argv[1:]:
            try:
                reason = check_sops_file(f, open(f, encoding="utf-8").read())
            except (OSError, UnicodeDecodeError):
                reason = "unreadable or not text"
            print(f"FAIL {f}: {reason}" if reason else f"ok   {f}")
            failed += bool(reason)
        return 1 if failed else 0
    files = argv or candidates()
    failed = 0
    for f in files:
        reason = check(f)
        if reason:
            failed += 1
            print(f"FAIL {f}: {reason}")
        else:
            print(f"ok   {f}")
    if not files:
        print("no secret files to check")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
