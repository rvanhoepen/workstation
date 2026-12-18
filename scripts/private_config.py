#!/usr/bin/env python3
"""Validation for the optional private configuration repo (workstation-private).

The private repo is DATA, consumed by explicitly supported Ansible roles. Nothing
from it is loaded as unrestricted Ansible variables: only the fields in SCHEMA
below are accepted, with their types checked, and no value may contain Jinja
(which Ansible would evaluate, e.g. lookup('pipe', ...)). Diagnostics name fields
and files, never values.

    private_config.py load-config PRIVATE_DIR PROFILE OUT.json   validate + merge config
    private_config.py check-tree PRIVATE_DIR                      validate layout + every profile
    private_config.py validate-secret KIND < decrypted.json       KIND: ubuntu-pro | wifi | backups
    private_config.py validate-url URL                            prints the normalised URL
    private_config.py ssh-host URL                                prints "host port" for SSH URLs
    private_config.py same-remote URL1 URL2                       exit 0 if they name the same repo
    private_config.py get VAR FILE...                             VAR's value, later files win
"""
import json
import os
import re
import sys

import yaml

# ---------------------------------------------------------------------------
# Non-secret configuration: config/defaults.yml, config/machines/<profile>.yml
# ---------------------------------------------------------------------------
BOOL = ("bool",)
PKG_RE = r"^[a-z0-9][a-z0-9+.-]{1,62}$"
FLATPAK_RE = r"^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+){2,}$"
EXT_RE = r"^[A-Za-z0-9._-]+@[A-Za-z0-9._-]+$"
PATH_RE = r"^(~|/)[A-Za-z0-9._/-]*$"

SCHEMA = {
    # feature toggles (they can only turn optional features on/off)
    "workstation_desktop": ("bool_or_auto",),
    "install_docker": BOOL,
    "install_chrome": BOOL,
    "install_cloudflare_warp": BOOL,
    "install_wireshark": BOOL,
    "install_bluetooth": BOOL,
    "install_ubuntu_drivers": BOOL,
    "install_ubuntu_restricted_extras": BOOL,
    "accept_mscorefonts_eula": BOOL,
    "ubuntu_pro_enable": BOOL,
    "network_profiles_enable": BOOL,
    "ghostty_method": ("enum", ["auto", "apt", "snap"]),
    "user_shell": ("enum", ["", "/bin/bash", "/usr/bin/bash", "/bin/zsh", "/usr/bin/zsh", "/usr/bin/fish"]),
    # lists of things to install (validated names; never repos or URLs)
    "extra_packages": ("list", PKG_RE),
    "flatpak_apps": ("list", FLATPAK_RE),
    "gnome_extensions": ("list", EXT_RE),
    "nerd_fonts": ("list", r"^[A-Za-z0-9]+$"),
    # explicit inbound openings (opt-in per machine; ufw itself can't be disabled here)
    "ufw_rules": ("ufw_rules",),
    # personalization
    "dotfiles_repo": ("url",),
    "dotfiles_source_dir": ("str", r"^~/[A-Za-z0-9._/-]+$"),
    # backups (optional feature; credentials live in secrets/backups.sops.yaml)
    "backup_enable": BOOL,
    "backup_timer_enable": BOOL,
    "backup_repository": ("str", r"^[^\s{}]+$"),
    "backup_paths": ("list", PATH_RE),
    "backup_excludes": ("list", r"^[^\n{}]+$"),
    "backup_schedule": ("str", r"^[A-Za-z0-9 :*/,.-]+$"),
    "backup_check_schedule": ("str", r"^[A-Za-z0-9 :*/,.-]+$"),
    "backup_retention": ("retention",),
}
# Deliberately NOT accepted (examples): ufw_enable, unattended_upgrades, mise_tools,
# mise_settings, extra_apt_repos, ubuntu_pro_cli, anything ansible_*: private config
# must not disable protections, add package sources or redirect trusted executables.

PROFILE_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,40}$")
ALLOWED_TOP = {"README.md", "AGENTS.md", ".gitignore", ".sops.yaml", ".sops.yaml.example", ".pre-commit-config.yaml",
               ".gitleaks.toml", ".github", "config", "secrets", "docs", ".git"}
SECRET_FILES = {"ubuntu-pro.sops.yaml": "ubuntu-pro", "wifi.sops.yaml": "wifi", "backups.sops.yaml": "backups"}


class Invalid(Exception):
    pass


def no_jinja(where, value):
    if isinstance(value, str) and re.search(r"\{\{|\{%|\{#", value):
        raise Invalid(f"{where}: templates ({{{{ }}}}, {{% %}}) are not allowed in private config")


def check_field(where, kind, value):
    t = kind[0]
    if t == "bool":
        if not isinstance(value, bool):
            raise Invalid(f"{where}: must be true or false")
    elif t == "bool_or_auto":
        if not (isinstance(value, bool) or value == "auto"):
            raise Invalid(f"{where}: must be true, false or auto")
    elif t == "enum":
        if value not in kind[1]:
            raise Invalid(f"{where}: must be one of {kind[1]}")
    elif t == "str":
        if not isinstance(value, str) or not re.match(kind[1], value):
            raise Invalid(f"{where}: invalid value")
    elif t == "list":
        if not isinstance(value, list):
            raise Invalid(f"{where}: must be a list")
        for i, item in enumerate(value):
            no_jinja(f"{where}[{i}]", item)
            if not isinstance(item, str) or not re.match(kind[1], item):
                raise Invalid(f"{where}[{i}]: invalid entry")
    elif t == "url":
        validate_url(value, where)
    elif t == "ufw_rules":
        if not isinstance(value, list):
            raise Invalid(f"{where}: must be a list")
        for i, r in enumerate(value):
            if not isinstance(r, dict) or set(r) - {"port", "proto", "comment", "rule"}:
                raise Invalid(f"{where}[{i}]: only port, proto, comment, rule are supported")
            if not re.match(r"^\d{1,5}(:\d{1,5})?$", str(r.get("port", ""))):
                raise Invalid(f"{where}[{i}].port: must be a port or range like 8000:8010")
            if r.get("proto", "any") not in ("tcp", "udp", "any"):
                raise Invalid(f"{where}[{i}].proto: tcp, udp or any")
            if r.get("rule", "allow") not in ("allow", "limit"):
                raise Invalid(f"{where}[{i}].rule: allow or limit")
            no_jinja(f"{where}[{i}].comment", r.get("comment", ""))
    elif t == "retention":
        keys = {"keep_last", "keep_daily", "keep_weekly", "keep_monthly", "keep_yearly"}
        if not isinstance(value, dict) or not value or set(value) - keys:
            raise Invalid(f"{where}: a mapping of {sorted(keys)}")
        for k, v in value.items():
            if not isinstance(v, int) or isinstance(v, bool) or not 1 <= v <= 1000:
                raise Invalid(f"{where}.{k}: integer 1..1000")
    no_jinja(where, value)


def validate_config_doc(path):
    try:
        doc = yaml.safe_load(open(path, encoding="utf-8")) or {}
    except yaml.YAMLError:
        raise Invalid(f"{path}: not valid YAML")
    if not isinstance(doc, dict):
        raise Invalid(f"{path}: must be a mapping of settings")
    for key, value in doc.items():
        if key not in SCHEMA:
            raise Invalid(f"{path}: unsupported field '{key}' (see scripts/private_config.py SCHEMA)")
        check_field(f"{path}: {key}", SCHEMA[key], value)
    return doc


def check_tree(private_dir):
    """Layout, defaults and EVERY machine profile (pre-commit hook in the private repo)."""
    machines = os.path.join(private_dir, "config", "machines")
    profiles = sorted(f[:-4] for f in os.listdir(machines) if f.endswith(".yml")) if os.path.isdir(machines) else []
    for name in os.listdir(machines) if os.path.isdir(machines) else []:
        if not name.endswith(".yml") or not PROFILE_RE.match(name[:-4]):
            raise Invalid(f"config/machines/{name}: profiles are <name>.yml, name in [a-z0-9_-]")
    devnull = os.devnull
    load_config(private_dir, "", devnull)
    for prof in profiles:
        load_config(private_dir, prof, devnull)
    print(f"private config OK: defaults + {len(profiles)} machine profile(s)")


def load_config(private_dir, profile, out):
    if not os.path.isdir(os.path.join(private_dir, ".git")):
        raise Invalid(f"{private_dir} is not a git checkout")
    for entry in os.listdir(private_dir):
        if entry not in ALLOWED_TOP:
            raise Invalid(f"unexpected '{entry}' at the top of the private repo (supported: {sorted(ALLOWED_TOP - {'.git'})})")
    secrets_dir = os.path.join(private_dir, "secrets")
    if os.path.isdir(secrets_dir):
        for entry in os.listdir(secrets_dir):
            if entry not in SECRET_FILES and entry not in ("README.md", ".gitkeep"):
                raise Invalid(f"secrets/{entry}: unsupported secrets file (supported: {sorted(SECRET_FILES)})")
    merged = {}
    defaults = os.path.join(private_dir, "config", "defaults.yml")
    if os.path.exists(defaults):
        merged.update(validate_config_doc(defaults))
    if profile:
        if not PROFILE_RE.match(profile):
            raise Invalid("machine_profile: lowercase letters, digits, '-' and '_' only")
        prof = os.path.join(private_dir, "config", "machines", f"{profile}.yml")
        if not os.path.exists(prof):
            raise Invalid(f"WORKSTATION_PRIVATE_PROFILE_UNKNOWN: no config/machines/{profile}.yml in the private repo")
        merged.update(validate_config_doc(prof))
    fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(merged, f)


# ---------------------------------------------------------------------------
# Decrypted secrets (validated in memory; values are never printed)
# ---------------------------------------------------------------------------
WIFI_FIELDS = {"id", "ssid", "security", "password", "autoconnect", "priority", "hidden"}


def validate_wifi(doc):
    if set(doc) - {"wifi_networks"}:
        raise Invalid("wifi: only 'wifi_networks' is supported")
    nets = doc.get("wifi_networks")
    if not isinstance(nets, list) or not nets:
        raise Invalid("wifi: wifi_networks must be a non-empty list")
    ids, ssids = set(), set()
    for i, n in enumerate(nets):
        where = f"wifi_networks[{i}]"
        if not isinstance(n, dict):
            raise Invalid(f"{where}: must be a mapping")
        extra = set(n) - WIFI_FIELDS
        if extra:
            raise Invalid(f"{where}: unsupported field(s) {sorted(extra)} (enterprise/certificate Wi-Fi is not supported)")
        nid = n.get("id")
        if not isinstance(nid, str) or not re.match(r"^[a-z0-9][a-z0-9_-]{0,31}$", nid):
            raise Invalid(f"{where}.id: 1-32 chars, lowercase letters, digits, '-', '_'")
        where = f"wifi network '{nid}'"
        if nid in ids:
            raise Invalid(f"{where}: duplicate id")
        ids.add(nid)
        ssid = n.get("ssid")
        if not isinstance(ssid, str) or not 1 <= len(ssid.encode()) <= 32 or not re.match(r"^[\x20-\x7e]+$", ssid) \
                or ssid != ssid.strip() or ";" in ssid or "\\" in ssid:
            raise Invalid(f"{where}.ssid: 1-32 printable ASCII characters, no ';' or '\\' or edge spaces")
        if ssid in ssids:
            raise Invalid(f"{where}: duplicate ssid")
        ssids.add(ssid)
        if n.get("security") not in ("wpa-psk", "sae"):
            raise Invalid(f"{where}.security: wpa-psk (WPA2/WPA3-transition) or sae (WPA3-only)")
        pw = n.get("password")
        if not isinstance(pw, str) or not (re.match(r"^[\x20-\x7e]{8,63}$", pw) or re.match(r"^[0-9a-fA-F]{64}$", pw)):
            raise Invalid(f"{where}.password: 8-63 printable ASCII characters (or 64 hex digits)")
        if not isinstance(n.get("autoconnect", True), bool) or not isinstance(n.get("hidden", False), bool):
            raise Invalid(f"{where}: autoconnect/hidden must be true or false")
        pr = n.get("priority", 0)
        if not isinstance(pr, int) or isinstance(pr, bool) or not -999 <= pr <= 999:
            raise Invalid(f"{where}.priority: integer -999..999")


def validate_ubuntu_pro(doc):
    if set(doc) != {"UBUNTU_PRO_TOKEN"}:
        raise Invalid("ubuntu-pro: exactly one key, UBUNTU_PRO_TOKEN")
    if not isinstance(doc["UBUNTU_PRO_TOKEN"], str) or not re.match(r"^[A-Za-z0-9_-]{8,128}$", doc["UBUNTU_PRO_TOKEN"]):
        raise Invalid("ubuntu-pro: UBUNTU_PRO_TOKEN has an unexpected format")


def validate_backups(doc):
    if set(doc) - {"restic_password", "restic_env"} or "restic_password" not in doc:
        raise Invalid("backups: restic_password (required) and restic_env (optional mapping) only")
    if not isinstance(doc["restic_password"], str) or len(doc["restic_password"]) < 12:
        raise Invalid("backups: restic_password must be a string of at least 12 characters")
    env = doc.get("restic_env", {})
    if not isinstance(env, dict):
        raise Invalid("backups: restic_env must be a mapping")
    for k, v in env.items():
        if not re.match(r"^(AWS|B2|AZURE|GOOGLE|RCLONE|OS|ST|SWIFT|RESTIC_REST)_[A-Z0-9_]+$", str(k)) or k.startswith("RESTIC_PASSWORD"):
            raise Invalid(f"backups: restic_env key '{k}' is not a supported repository credential variable")
        if not isinstance(v, str) or "\n" in v:
            raise Invalid(f"backups: restic_env {k} must be a single-line string")


SECRET_VALIDATORS = {"wifi": validate_wifi, "ubuntu-pro": validate_ubuntu_pro, "backups": validate_backups}


# ---------------------------------------------------------------------------
# Repository URLs (any Git host: GitHub, Forgejo, Gitea, plain SSH)
# ---------------------------------------------------------------------------
SCP_RE = re.compile(r"^(?P<user>[A-Za-z0-9._-]+@)?(?P<host>[A-Za-z0-9.-]+):(?P<path>(?!//)[A-Za-z0-9._~/-]+)$")
SSH_RE = re.compile(r"^ssh://(?P<user>[A-Za-z0-9._-]+@)?(?P<host>[A-Za-z0-9.-]+|\[[0-9a-fA-F:]+\])(:(?P<port>\d+))?/(?P<path>[A-Za-z0-9._~/-]+)$")
HTTPS_RE = re.compile(r"^https://(?P<host>[A-Za-z0-9.-]+)(:\d+)?/(?P<path>[A-Za-z0-9._~/-]+)$")
FILE_RE = re.compile(r"^(file://)?/[A-Za-z0-9._~/-]+$")


def validate_url(url, where="URL"):
    if not isinstance(url, str) or not url:
        raise Invalid(f"{where}: empty")
    no_jinja(where, url)
    if re.match(r"^https?://[^/]*@", url):
        raise Invalid(f"{where}: credentials in the URL are not allowed (use SSH keys or a credential helper)")
    if url.startswith("http://") or url.startswith("git://"):
        raise Invalid(f"{where}: unauthenticated transport ({url.split(':')[0]}) is not allowed; use SSH or HTTPS")
    if url.startswith("-") or any(c in url for c in " \t\n'\"`$;|&"):
        raise Invalid(f"{where}: invalid characters")
    if re.match(r"^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)?$", url):  # chezmoi-style "user" or "user/repo"
        return url
    for rx in (SSH_RE, SCP_RE, HTTPS_RE, FILE_RE):
        if rx.match(url):
            return url
    raise Invalid(f"{where}: unsupported URL (use ssh://, user@host:path, https:// or a local path)")


def ssh_host(url):
    m = SSH_RE.match(url)
    if m:
        return m.group("host").strip("[]"), m.group("port") or "22"
    m = SCP_RE.match(url)
    if m and not url.startswith("/"):
        return m.group("host"), "22"
    return None


def normalise(url):
    u = url.strip().rstrip("/")
    u = re.sub(r"\.git$", "", u)
    if u.startswith("file://"):
        u = u[len("file://"):]
    m = SCP_RE.match(u)
    if m and not u.startswith("/"):
        u = f"ssh://{m.group('user') or ''}{m.group('host')}/{m.group('path')}"
    u = re.sub(r"^ssh://([^/]+):22/", r"ssh://\1/", u)
    return u.lower()


def main(argv):
    cmd, args = (argv[0], argv[1:]) if argv else ("", [])
    try:
        if cmd == "load-config" and len(args) == 3:
            load_config(*args)
        elif cmd == "check-tree" and len(args) == 1:
            check_tree(args[0])
        elif cmd == "validate-secret" and len(args) == 1 and args[0] in SECRET_VALIDATORS:
            try:
                doc = json.load(sys.stdin)
            except ValueError:
                raise Invalid(f"{args[0]}: decrypted content is not a mapping")
            if not isinstance(doc, dict):
                raise Invalid(f"{args[0]}: decrypted content is not a mapping")
            doc.pop("sops", None)
            SECRET_VALIDATORS[args[0]](doc)
        elif cmd == "validate-url" and len(args) == 1:
            print(validate_url(args[0]))
        elif cmd == "ssh-host" and len(args) == 1:
            hp = ssh_host(args[0])
            if hp:
                print(*hp)
        elif cmd == "same-remote" and len(args) == 2:
            return 0 if normalise(args[0]) == normalise(args[1]) else 1
        elif cmd == "get" and len(args) >= 2:
            value = None
            for f in args[1:]:
                with open(f, encoding="utf-8") as fh:
                    doc = (json.load(fh) if f.endswith(".json") else yaml.safe_load(fh)) or {}
                value = doc.get(args[0], value)
            print("\n".join(map(str, value)) if isinstance(value, list) else ("" if value is None else value))
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except Invalid as e:
        print(f"INVALID: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
