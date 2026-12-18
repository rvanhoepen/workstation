#!/usr/bin/env python3
"""Manage the private repo's encrypted secrets.  Run via ./bootstrap.sh secret ...

    wifi-import [--select SSID[,SSID...]] [--replace]
                                  import Wi-Fi networks saved on THIS machine (NetworkManager,
                                  WPA2/WPA3 personal only) into secrets/wifi.sops.yaml
    set ubuntu-pro                Ubuntu Pro token        -> secrets/ubuntu-pro.sops.yaml
    set backups-password [--generate]
                                  restic password         -> secrets/backups.sops.yaml
    set backups-env NAME          repository credential (AWS_*, B2_*, ...) -> backups.sops.yaml
    unset backups-env NAME
    show ubuntu-pro|wifi|backups  structure with every value masked

Secret values are read from hidden prompts (or with --stdin, one per line, for
automation and tests), never from the command line. Plaintext stays in memory:
existing files are decrypted into a pipe (YubiKey touch/PIN as usual), changes are
encrypted from stdin (sops --filename-override), validated with the schema
bootstrap.sh uses (scripts/private_config.py), structurally checked
(scripts/check-secrets.py), and only then atomically replace the file.
Nothing is committed: review with `git diff --stat` in the private repo, then commit.
Never run by provisioning; this tool only edits files.
"""
import argparse
import getpass
import importlib.util
import json
import os
import re
import secrets as pysecrets
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
FILES = {"ubuntu-pro": "ubuntu-pro.sops.yaml", "wifi": "wifi.sops.yaml", "backups": "backups.sops.yaml"}
# Tests substitute a mock; on a real machine this is NetworkManager's nmcli.
NMCLI = os.environ.get("WORKSTATION_NMCLI", "nmcli")
MASK = "********"


def _module(name, filename):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, filename))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


pc = _module("private_config", "private_config.py")


class Abort(Exception):
    pass


# --- Encrypted files ---------------------------------------------------------------
class Store:
    def __init__(self, private_dir):
        self.dir = os.path.realpath(private_dir)
        self.cfg = os.path.join(self.dir, ".sops.yaml")
        if not os.path.isdir(os.path.join(self.dir, ".git")):
            raise Abort(f"{self.dir} is not a checkout of the private repo")
        if not os.path.isfile(self.cfg):
            raise Abort(".sops.yaml is missing in the private repo: create it from .sops.yaml.example "
                        "with your PUBLIC recipients (YubiKey + offline recovery key) first")
        check_structure(self.cfg, encrypted=False)  # recipients config: public keys only

    def path(self, kind):
        return os.path.join(self.dir, "secrets", FILES[kind])

    @staticmethod
    def rel(kind):
        return f"secrets/{FILES[kind]}"

    def _sops(self, args, data=None):
        # stdout captured (plaintext/ciphertext stays in memory); stderr goes to the
        # terminal so YubiKey PIN/touch prompts and sops errors are visible.
        try:
            return subprocess.run(["sops", "--config", self.cfg, *args], cwd=self.dir, input=data,
                                  stdout=subprocess.PIPE, check=False)
        except FileNotFoundError:
            raise Abort("sops not found: run this through ./bootstrap.sh secret (pinned tools)")

    def load(self, kind):
        path = self.path(kind)
        if not os.path.exists(path):
            return None
        check_structure(path)
        print(f"Decrypting {self.rel(kind)} (your YubiKey may ask for its PIN or a touch)...", file=sys.stderr)
        p = self._sops(["decrypt", "--output-type", "json", path])
        if p.returncode != 0:
            raise Abort(f"could not decrypt {self.rel(kind)}: identity not authorised, YubiKey missing, or file corrupted")
        try:
            doc = json.loads(p.stdout)
        except ValueError:
            raise Abort(f"{self.rel(kind)} did not decrypt to a mapping")
        if not isinstance(doc, dict):
            raise Abort(f"{self.rel(kind)} did not decrypt to a mapping")
        return doc

    def save(self, kind, doc):
        pc.SECRET_VALIDATORS[kind](doc)  # same schema as bootstrap.sh; messages never contain values
        p = self._sops(["encrypt", "--filename-override", self.rel(kind), "--input-type", "json",
                        "--output-type", "yaml"], json.dumps(doc).encode())
        if p.returncode != 0 or not p.stdout:
            raise Abort(f"sops could not encrypt {self.rel(kind)} (check the recipients in .sops.yaml)")
        sdir = os.path.dirname(self.path(kind))
        os.makedirs(sdir, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=sdir, prefix=".tmp-", suffix=".sops.yaml")
        try:
            with os.fdopen(fd, "wb") as f:
                f.write(p.stdout)
            os.chmod(tmp, 0o644)  # ciphertext; git doesn't keep modes beyond +x anyway
            check_structure(tmp)
            os.replace(tmp, self.path(kind))
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)
        print(f"Wrote {self.rel(kind)} (encrypted). Not committed: review with "
              f"`git -C {self.dir} diff --stat`, then commit.")


def check_structure(path, encrypted=True):
    mode = ["--sops-file"] if encrypted else []
    p = subprocess.run([sys.executable, os.path.join(HERE, "check-secrets.py"), *mode, path],
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=False)
    if p.returncode != 0:
        sys.stderr.write(p.stdout)
        raise Abort(f"{path} failed the secret-file check (see above)")


# --- Input ---------------------------------------------------------------------------
def ask_secret(prompt, args, confirm=False):
    if args.stdin:
        line = sys.stdin.readline()
        if not line:
            raise Abort("expected another value on stdin")
        return line.rstrip("\n")
    if not sys.stdin.isatty():
        raise Abort("needs a terminal for hidden input (or --stdin)")
    value = getpass.getpass(prompt)
    if confirm and getpass.getpass("Again: ") != value:
        raise Abort("the two entries don't match")
    return value


def ask_yes(question, args):
    if args.yes:
        return True
    if args.stdin or not sys.stdin.isatty():
        return False
    return input(f"{question} [y/N] ").strip().lower().startswith("y")


# --- NetworkManager ----------------------------------------------------------------
def split_terse(line):
    """Split nmcli terse output on unescaped ':' and unescape '\\:' and '\\\\'."""
    out, cur, i = [], [], 0
    while i < len(line):
        c = line[i]
        if c == "\\" and i + 1 < len(line):
            cur.append(line[i + 1])
            i += 2
            continue
        if c == ":":
            out.append("".join(cur))
            cur = []
        else:
            cur.append(c)
        i += 1
    out.append("".join(cur))
    return out


def nmcli(args, sudo=False):
    cmd = [NMCLI, *args]
    if sudo:
        cmd = ["sudo", *([] if sys.stdin.isatty() else ["-n"]), *cmd]
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False)
    except FileNotFoundError:
        raise Abort("nmcli not found: NetworkManager isn't installed")
    return p.returncode, p.stdout


def nm_get(uuid, field, secrets=False, sudo=False):
    rc, out = nmcli([*(["--show-secrets"] if secrets else []), "--get-values", field,
                     "connection", "show", "uuid", uuid], sudo=sudo)
    return split_terse(out.rstrip("\n"))[0] if rc == 0 else ""


def saved_wifi():
    rc, out = nmcli(["--terse", "--fields", "NAME,UUID,TYPE", "connection", "show"])
    if rc != 0:
        raise Abort("nmcli could not list connections (is NetworkManager running?)")
    nets, skipped = [], []
    for line in out.splitlines():
        parts = split_terse(line)
        if len(parts) != 3 or parts[2] != "802-11-wireless":
            continue
        name, uuid = parts[0], parts[1]
        if name.startswith("workstation-"):
            skipped.append((name, "created by this repo already"))
            continue
        km = nm_get(uuid, "802-11-wireless-security.key-mgmt")
        if km not in ("wpa-psk", "sae"):
            skipped.append((name, f"security '{km or 'open'}' isn't WPA2/WPA3 personal"))
            continue
        prio = nm_get(uuid, "connection.autoconnect-priority")
        nets.append({"name": name, "uuid": uuid, "ssid": nm_get(uuid, "802-11-wireless.ssid"), "security": km,
                     "hidden": nm_get(uuid, "802-11-wireless.hidden") == "yes",
                     "autoconnect": nm_get(uuid, "connection.autoconnect") != "no",
                     "priority": int(prio) if re.fullmatch(r"-?\d+", prio or "") else 0})
    return nets, skipped


def read_psk(net):
    psk = nm_get(net["uuid"], "802-11-wireless-security.psk", secrets=True)
    if not psk:  # system-owned secrets of other users' profiles need root
        psk = nm_get(net["uuid"], "802-11-wireless-security.psk", secrets=True, sudo=True)
    return psk


def slug(ssid, taken):
    base = re.sub(r"[^a-z0-9]+", "-", ssid.lower()).strip("-")[:28] or "wifi"
    cand, n = base, 2
    while cand in taken:
        cand, n = f"{base}-{n}", n + 1
    return cand


def cmd_wifi_import(store, args):
    nets, skipped = saved_wifi()
    for name, why in skipped:
        print(f"  skipped '{name}': {why}")
    if not nets:
        print("No WPA2/WPA3-personal Wi-Fi networks saved on this machine.")
        return
    if args.select is not None:
        wanted = set(args.select.split(","))
        chosen = [n for n in nets if n["ssid"] in wanted]
        missing = wanted - {n["ssid"] for n in chosen}
        if missing:
            raise Abort(f"not saved on this machine: {', '.join(sorted(missing))}")
    else:
        if not sys.stdin.isatty():
            raise Abort("needs a terminal to choose networks (or --select)")
        print("Saved Wi-Fi networks:")
        for i, n in enumerate(nets, 1):
            print(f"  {i:2}. {n['ssid']}  ({'WPA3' if n['security'] == 'sae' else 'WPA2/WPA3'}{', hidden' if n['hidden'] else ''})")
        reply = input("Import which? (e.g. 1,3 or 'all'; empty = none) ").strip().lower()
        if reply == "all":
            chosen = nets
        else:
            try:
                chosen = [nets[int(x) - 1] for x in re.split(r"[ ,]+", reply) if x]
            except (ValueError, IndexError):
                raise Abort("invalid selection")
    if not chosen:
        print("Nothing selected.")
        return

    entries = []
    for n in chosen:
        psk = read_psk(n)
        if not psk:
            print(f"  skipped '{n['ssid']}': its passphrase couldn't be read (stored in a user keyring, or sudo was refused)")
            continue
        entries.append({"ssid": n["ssid"], "security": n["security"], "password": psk,
                        "autoconnect": n["autoconnect"], "priority": n["priority"], "hidden": n["hidden"]})
    if not entries:
        raise Abort("no passphrases could be read; nothing changed")

    doc = store.load("wifi") or {"wifi_networks": []}
    nets_out = doc.setdefault("wifi_networks", [])
    by_ssid = {n.get("ssid"): n for n in nets_out}
    added, replaced = [], []
    for e in entries:
        if e["ssid"] in by_ssid:
            if args.replace or ask_yes(f"'{e['ssid']}' is already in {store.rel('wifi')}. Replace it?", args):
                by_ssid[e["ssid"]].update(e)
                replaced.append(by_ssid[e["ssid"]]["id"])
            else:
                print(f"  kept the existing entry for '{e['ssid']}'")
            continue
        e = {"id": slug(e["ssid"], {n["id"] for n in nets_out}), **e}
        nets_out.append(e)
        added.append(e["id"])
    if not added and not replaced:
        print("Nothing changed.")
        return
    store.save("wifi", doc)
    print(f"Added: {', '.join(added) or 'none'}; replaced: {', '.join(replaced) or 'none'}.")
    print("Applied on a machine by ./bootstrap.sh secrets when network_profiles_enable: true (private config).")


def cmd_set(store, args):
    if args.what == "ubuntu-pro":
        if os.path.exists(store.path("ubuntu-pro")) and not ask_yes(f"Replace the token in {store.rel('ubuntu-pro')}?", args):
            raise Abort("left unchanged")
        token = ask_secret("Ubuntu Pro token (https://ubuntu.com/pro/dashboard): ", args).strip()
        store.save("ubuntu-pro", {"UBUNTU_PRO_TOKEN": token})  # no need to decrypt the old one
    elif args.what == "backups-password":
        doc = store.load("backups") or {}
        if doc.get("restic_password"):
            print("WARNING: this changes the password stored here, NOT the restic repository's.\n"
                  "  For an existing repository: `restic key add` with the new password first, verify it,\n"
                  "  then `restic key remove` the old key; otherwise backups stop working.")
            if not ask_yes("Replace the stored restic password?", args):
                raise Abort("left unchanged")
        if args.generate:
            doc["restic_password"] = pysecrets.token_urlsafe(32)
            print("Generated a random password (not shown). Write it down OFFLINE now:\n"
                  f"  sops decrypt {store.rel('backups')}   (losing it means losing the backups)")
        else:
            doc["restic_password"] = ask_secret("restic password (12+ characters): ", args, confirm=True)
        store.save("backups", doc)
    elif args.what == "backups-env":
        if not args.name:
            raise Abort("usage: set backups-env NAME")
        doc = store.load("backups")
        if not doc:
            raise Abort("set backups-password first")
        doc.setdefault("restic_env", {})[args.name] = ask_secret(f"{args.name}: ", args)
        store.save("backups", doc)


def cmd_unset(store, args):
    doc = store.load("backups")
    if not doc or args.name not in doc.get("restic_env", {}):
        raise Abort(f"{args.name} is not set")
    del doc["restic_env"][args.name]
    if not doc["restic_env"]:
        del doc["restic_env"]
    store.save("backups", doc)


def cmd_show(store, args):
    doc = store.load(args.kind)
    if doc is None:
        print(f"{store.rel(args.kind)}: not created yet")
        return
    print(f"{store.rel(args.kind)}:")
    if args.kind == "wifi":
        for n in doc.get("wifi_networks", []):
            print(f"  - {n.get('id')}: ssid '{n.get('ssid')}', {n.get('security')}, password {MASK}, "
                  f"autoconnect {n.get('autoconnect', True)}, priority {n.get('priority', 0)}, hidden {n.get('hidden', False)}")
    else:
        for k, v in doc.items():
            if isinstance(v, dict):
                print(f"  {k}:")
                for k2 in v:
                    print(f"    {k2}: {MASK}")
            else:
                print(f"  {k}: {MASK}")


def main(argv):
    ap = argparse.ArgumentParser(prog="./bootstrap.sh secret", description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--private-dir", required=True, help=argparse.SUPPRESS)
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--stdin", action="store_true", help="read secret values from stdin, one per line")
    common.add_argument("--yes", action="store_true", help="answer yes to confirmations")
    sub = ap.add_subparsers(dest="cmd", required=True)
    w = sub.add_parser("wifi-import", parents=[common])
    w.add_argument("--select", help="comma-separated SSIDs instead of the interactive menu")
    w.add_argument("--replace", action="store_true", help="replace entries for SSIDs already in the file")
    s = sub.add_parser("set", parents=[common])
    s.add_argument("what", choices=["ubuntu-pro", "backups-password", "backups-env"])
    s.add_argument("name", nargs="?")
    s.add_argument("--generate", action="store_true", help="backups-password: generate a random one")
    u = sub.add_parser("unset", parents=[common])
    u.add_argument("what", choices=["backups-env"])
    u.add_argument("name")
    sh = sub.add_parser("show", parents=[common])
    sh.add_argument("kind", choices=sorted(FILES))
    args = ap.parse_args(argv)
    try:
        store = Store(args.private_dir)
        {"wifi-import": cmd_wifi_import, "set": cmd_set, "unset": cmd_unset, "show": cmd_show}[args.cmd](store, args)
    except pc.Invalid as e:
        print(f"INVALID: {e}", file=sys.stderr)
        return 1
    except Abort as e:
        print(f"ERROR: {e}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("\nAborted; nothing changed.", file=sys.stderr)
        return 130
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
