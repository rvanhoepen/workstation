#!/usr/bin/env python3
"""Read-only workstation health report: ./bootstrap.sh verify

No sudo, no changes, no network, no secrets. Every check reports one of:
PASS, WARNING, FAIL, NOT CONFIGURED, NOT APPLICABLE, NOT VERIFIED.
Missing optional features are NOT CONFIGURED, never FAIL. When a fact can't be
determined reliably (e.g. needs root), the result is NOT VERIFIED rather than a
guess. Output avoids identifiers: no serials, MACs, SSIDs, hostnames or URLs.
Exit status: 1 if any FAIL, else 0.
"""
import glob
import json
import os
import re
import shutil
import subprocess
import sys

try:
    import tomllib
except ImportError:  # Python < 3.11
    tomllib = None
try:
    import yaml
except ImportError:
    yaml = None

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOME = os.path.expanduser("~")
COLORS = {"PASS": "32", "WARNING": "33", "FAIL": "31", "NOT CONFIGURED": "36",
          "NOT APPLICABLE": "90", "NOT VERIFIED": "35"}
results = []


def report(status, section, check, detail=""):
    results.append(status)
    tty = sys.stdout.isatty()
    label = f"\033[{COLORS[status]}m{status:<14}\033[0m" if tty else f"{status:<14}"
    print(f"  {label} {check}{(': ' + detail) if detail else ''}")


def section(name):
    print(f"\n{name}")


def run(*cmd, timeout=10):
    """(rc, stdout) of a read-only command; rc 127 if it doesn't exist."""
    if not shutil.which(cmd[0]):
        return 127, ""
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, cwd="/")
        return p.returncode, p.stdout.strip()
    except (subprocess.TimeoutExpired, OSError):
        return 124, ""


def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return None


def dpkg_installed(pkg):
    rc, out = run("dpkg-query", "-W", "-f=${Status}", pkg)
    return rc == 0 and out == "install ok installed"


def systemctl(*args):
    return run("systemctl", *args)[1]


def load_vars():
    if yaml is None:
        return None
    try:
        with open(os.path.join(REPO, "group_vars", "all.yml")) as f:
            v = yaml.safe_load(f)
    except OSError:
        return None
    local = os.path.join(REPO, "local.yml")
    if os.path.exists(local):
        with open(local) as f:
            v.update(yaml.safe_load(f) or {})
    return v


def os_release():
    d = {}
    for line in (read("/etc/os-release") or "").splitlines():
        if "=" in line:
            k, _, val = line.partition("=")
            d[k] = val.strip('"')
    return d


# ---------------------------------------------------------------------------
def check_os(v):
    section("Operating system")
    osr = os_release()
    ident = f"{osr.get('ID', '?')} {osr.get('VERSION_ID', '?')} ({osr.get('VERSION_CODENAME', '?')})"
    rc, arch = run("dpkg", "--print-architecture")
    report("PASS", "os", "Distribution", f"{ident}, {arch or '?'}, kernel {os.uname().release}")
    like = f" {osr.get('ID', '')} {osr.get('ID_LIKE', '')} "
    upstream = "ubuntu" if " ubuntu " in like else ("debian" if " debian " in like else None)
    codename = osr.get("UBUNTU_CODENAME") or osr.get("VERSION_CODENAME")
    supported = (v or {}).get("supported_codenames", {})
    if upstream is None:
        report("FAIL", "os", "Supported platform", "not Debian/Ubuntu-based")
    elif codename not in supported.get(upstream, []):
        report("WARNING", "os", "Supported platform", f"{upstream}/{codename} is not a tested release")
    elif osr.get("ID") != upstream:
        report("WARNING", "os", "Supported platform", "derivative distribution: best-effort support")
    elif arch != "amd64":
        report("WARNING", "os", "Supported platform", f"{arch}: experimental")
    else:
        report("PASS", "os", "Supported platform", "primary" if upstream == "ubuntu" else "secondary (container-tested)")
    if os.path.exists("/var/run/reboot-required"):
        report("WARNING", "os", "Pending reboot", "a reboot is required")
    else:
        report("PASS", "os", "Pending reboot", "none")


def check_security(v):
    section("Security")
    # Secure Boot
    if not os.path.isdir("/sys/firmware/efi"):
        report("NOT APPLICABLE", "sec", "Secure Boot", "legacy BIOS boot")
    else:
        files = glob.glob("/sys/firmware/efi/efivars/SecureBoot-*")
        try:
            data = open(files[0], "rb").read() if files else b""
            report("PASS" if data[-1:] == b"\x01" else "WARNING", "sec", "Secure Boot",
                   "enabled" if data[-1:] == b"\x01" else "disabled")
        except OSError:
            report("NOT VERIFIED", "sec", "Secure Boot", "efivars not readable")
    # Disk encryption: is / on (or above) a dm-crypt device?
    rc, src = run("findmnt", "-no", "SOURCE", "/")
    if rc == 0 and src:
        rc, tree = run("lsblk", "-s", "-no", "TYPE", src)
        if rc == 0 and tree:
            enc = "crypt" in tree.split()
            report("PASS" if enc else "WARNING", "sec", "Root filesystem encryption",
                   "on an encrypted (dm-crypt) device" if enc else "no dm-crypt layer found under /")
        else:
            report("NOT VERIFIED", "sec", "Root filesystem encryption", "could not inspect the block device stack")
    else:
        report("NOT VERIFIED", "sec", "Root filesystem encryption", "could not find the root device")
    aa = (read("/sys/module/apparmor/parameters/enabled") or "").strip()
    report("PASS" if aa == "Y" else ("WARNING" if aa else "NOT VERIFIED"), "sec", "AppArmor",
           "enabled" if aa == "Y" else ("disabled" if aa else "status unavailable"))
    # ufw: config files are world-readable; `ufw status` itself needs root.
    ufw_conf = read("/etc/ufw/ufw.conf")
    if ufw_conf is None:
        report("FAIL" if (v or {}).get("ufw_enable") else "NOT CONFIGURED", "sec", "Firewall (ufw)", "not installed")
    else:
        enabled = re.search(r"^ENABLED=yes", ufw_conf, re.M) is not None
        default = read("/etc/default/ufw") or ""
        deny_in = re.search(r'^DEFAULT_INPUT_POLICY="(DROP|REJECT)"', default, re.M) is not None
        if enabled and deny_in:
            report("PASS", "sec", "Firewall (ufw)", "enabled, incoming denied by default (rules need root to list)")
        else:
            report("FAIL" if (v or {}).get("ufw_enable") else "WARNING", "sec", "Firewall (ufw)",
                   f"enabled={enabled}, default incoming denied={deny_in}")
    rc, out = run("apt-config", "dump", "APT::Periodic::Unattended-Upgrade")
    on = '"1"' in out
    timer = systemctl("is-enabled", "apt-daily-upgrade.timer")
    report("PASS" if on and timer == "enabled" else "FAIL", "sec", "Automatic security updates",
           f"Unattended-Upgrade={'1' if on else '0'}, apt-daily-upgrade.timer {timer or 'unknown'}")
    gdm = read("/etc/gdm3/custom.conf") or read("/etc/gdm3/daemon.conf") or ""
    if re.search(r"^\s*AutomaticLoginEnable\s*=\s*true", gdm, re.M | re.I):
        report("WARNING", "sec", "Automatic login", "enabled in GDM: anyone with the device gets a session")
    elif gdm:
        report("PASS", "sec", "Automatic login", "disabled")
    else:
        report("NOT APPLICABLE", "sec", "Automatic login", "GDM not installed")
    rc, out = run("pro", "status", "--format", "json")
    if rc == 127:
        report("NOT APPLICABLE", "sec", "Ubuntu Pro", "client not installed")
    else:
        try:
            st = json.loads(out)
            if st.get("attached"):
                on = sorted(s["name"] for s in st.get("services", []) if s.get("status") == "enabled")
                report("PASS", "sec", "Ubuntu Pro", f"attached; enabled: {', '.join(on) or 'none'}")
            else:
                report("NOT CONFIGURED", "sec", "Ubuntu Pro", "not attached (./bootstrap.sh secrets)")
        except ValueError:
            report("NOT VERIFIED", "sec", "Ubuntu Pro", "could not read status")
    ssh = systemctl("is-active", "ssh")
    report("WARNING" if ssh == "active" else "PASS", "sec", "SSH server",
           "running: reachable from the network unless firewalled" if ssh == "active" else "not running")
    rc, out = run("ss", "-H", "-tuln")
    if rc == 0:
        public = set()
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 5:
                local = parts[4]
                addr, _, port = local.rpartition(":")
                if not re.match(r"^(127\.|\[::1\]|::1|\[?fe80|%lo)", addr.strip("[]")) and "%lo" not in addr:
                    public.add(f"{parts[0]}/{port}")
        report("WARNING" if public else "PASS", "sec", "Listening on non-loopback addresses",
               ", ".join(sorted(public)) if public else "nothing")
    else:
        report("NOT VERIFIED", "sec", "Listening services", "ss not available")
    rc, out = run("ykman", "list")
    if rc == 127:
        report("NOT CONFIGURED", "sec", "Hardware security key", "ykman not installed")
    else:
        n = len([line for line in out.splitlines() if line.strip()])
        report("PASS" if n else "NOT CONFIGURED", "sec", "Hardware security key",
               f"{n} YubiKey(s) connected" if n else "none connected right now")
    keys = [p for p in glob.glob(os.path.join(HOME, ".ssh", "*.pub"))
            if (read(p) or "").startswith(("sk-ssh-ed25519@", "sk-ecdsa-sha2-nistp256@"))]
    report("PASS" if keys else "NOT CONFIGURED", "sec", "Hardware-backed SSH keys",
           f"{len(keys)} in ~/.ssh" if keys else "none (./bootstrap.sh identity)")


def check_hardware():
    section("Hardware")
    virt = run("systemd-detect-virt")[1]
    if virt and virt != "none":
        report("NOT APPLICABLE", "hw", "Microcode / drivers", f"virtual machine or container ({virt})")
    else:
        cpu = read("/proc/cpuinfo") or ""
        pkg = "intel-microcode" if "GenuineIntel" in cpu else ("amd64-microcode" if "AuthenticAMD" in cpu else None)
        if pkg:
            report("PASS" if dpkg_installed(pkg) else "WARNING", "hw", "CPU microcode",
                   f"{pkg} {'installed' if dpkg_installed(pkg) else 'missing'}")
        else:
            report("NOT APPLICABLE", "hw", "CPU microcode", "unknown CPU vendor")
        rc, out = run("lspci")
        if rc == 0 and re.search(r"(VGA|3D).*NVIDIA", out):
            rc, _ = run("nvidia-smi")
            report("PASS" if rc == 0 else "FAIL", "hw", "NVIDIA driver",
                   "nvidia-smi works" if rc == 0 else "NVIDIA GPU present but nvidia-smi fails (reboot pending?)")
        else:
            report("NOT APPLICABLE", "hw", "NVIDIA driver", "no NVIDIA GPU")
    trim = systemctl("is-enabled", "fstrim.timer")
    report("PASS" if trim == "enabled" else "WARNING", "hw", "SSD TRIM timer", f"fstrim.timer {trim or 'unknown'}")
    report("PASS" if shutil.which("fwupdmgr") else "NOT CONFIGURED", "hw", "Firmware update tooling",
           "fwupd installed (updates are never applied automatically)" if shutil.which("fwupdmgr") else "fwupd missing")
    tools = [t for t in ("smartctl", "nvme") if shutil.which(t)]
    report("PASS" if tools else "NOT CONFIGURED", "hw", "Storage health tooling",
           ", ".join(tools) if tools else "smartmontools / nvme-cli not installed")


def check_dev(v):
    section("Development")
    if v is None:
        report("NOT VERIFIED", "dev", "Inventory", "python3-yaml missing; can't read group_vars")
        return
    if dpkg_installed("docker-ce"):
        active = systemctl("is-active", "docker")
        report("PASS" if active == "active" else "WARNING", "dev", "Docker", f"installed, service {active or 'unknown'}")
        rc, groups = run("id", "-nG")
        report("PASS" if "docker" in groups.split() else "WARNING", "dev", "docker group",
               "member (root-equivalent)" if "docker" in groups.split() else "not a member yet (log out/in)")
    else:
        report("NOT CONFIGURED" if not v.get("install_docker") else "FAIL", "dev", "Docker", "not installed")
    missing = [p for p in v.get("base_packages", []) if not dpkg_installed(p)]
    report("PASS" if not missing else "FAIL", "dev", "APT base packages",
           f"all {len(v.get('base_packages', []))} installed" if not missing else f"missing: {', '.join(missing)}")
    if not shutil.which("mise"):
        report("FAIL", "dev", "mise", "not installed")
    else:
        env = dict(os.environ, MISE_GLOBAL_CONFIG_FILE="/etc/mise/config.toml")
        miss = []
        for tool, ver in v.get("mise_tools", {}).items():
            p = subprocess.run(["mise", "where", f"{tool}@{ver}"], capture_output=True, cwd="/", env=env)
            if p.returncode != 0:
                miss.append(f"{tool}@{ver}")
        report("PASS" if not miss else "FAIL", "dev", "Pinned mise tools",
               f"all {len(v.get('mise_tools', {}))} installed" if not miss else f"missing: {', '.join(miss)}")
    check_duplicates(v)
    report("PASS" if shutil.which("gh") else "FAIL", "dev", "GitHub CLI", "installed" if shutil.which("gh") else "missing")
    src = os.path.expanduser(v.get("dotfiles_source_dir", "~/.local/share/chezmoi"))
    report("PASS" if os.path.isdir(os.path.join(src, ".git")) else "NOT CONFIGURED", "dev", "chezmoi dotfiles",
           "initialised" if os.path.isdir(os.path.join(src, ".git")) else "not initialised (./bootstrap.sh personalize)")


# apt package names that would duplicate a mise-managed tool (ownership rule).
APT_TWINS = {"neovim": "neovim", "fzf": "fzf", "yq": "yq", "eza": "eza", "zoxide": "zoxide", "delta": "git-delta",
             "atuin": "atuin", "zellij": "zellij", "lazygit": "lazygit", "starship": "starship", "chezmoi": "chezmoi",
             "gitleaks": "gitleaks", "pre-commit": "pre-commit", "uv": "uv", "age": "age", "actionlint": "actionlint"}
FLATPAK_TWINS = {"org.libreoffice.LibreOffice": "libreoffice-core", "org.videolan.VLC": "vlc", "org.kde.kate": "kate",
                 "org.remmina.Remmina": "remmina", "com.slack.Slack": "slack-desktop",
                 "md.obsidian.Obsidian": "obsidian", "com.bitwarden.desktop": "bitwarden"}


def snap_names():
    if not shutil.which("snap"):
        return set()
    rc, out = run("snap", "list", "--unicode=never")
    return {line.split()[0] for line in out.splitlines()[1:] if line.strip()}
BIN_NAMES = {"neovim": "nvim", "delta": "delta", "clients": "bw"}


def check_duplicates(v):
    dups = []
    baseline = {t.split("/")[-1]: t for t in v.get("mise_tools", {})}
    for short, tool in baseline.items():
        pkg = APT_TWINS.get(short)
        if pkg and dpkg_installed(pkg):
            dups.append(f"{short}: mise ({tool}) and apt ({pkg})")
        binary = BIN_NAMES.get(short, short)
        if os.path.exists(f"/usr/local/bin/{binary}"):
            dups.append(f"{short}: mise and a manual install in /usr/local/bin/{binary}")
    user_cfg = os.path.join(HOME, ".config", "mise", "config.toml")
    if tomllib and os.path.exists(user_cfg):
        try:
            with open(user_cfg, "rb") as f:
                user_tools = tomllib.load(f).get("tools", {})
            for name in user_tools:
                short = name.split("/")[-1].split(":")[-1]
                if name not in v.get("mise_tools", {}) and short in baseline:
                    dups.append(f"{short}: baseline {baseline[short]} and your mise config ('{name}')")
        except (OSError, ValueError):
            pass
    for app, pkg in FLATPAK_TWINS.items():
        if app in v.get("flatpak_apps", []) and dpkg_installed(pkg):
            rc, out = run("flatpak", "list", "--app", "--columns=application")
            if app in out.split():
                dups.append(f"{app}: Flatpak and apt ({pkg})")
    snaps = snap_names()
    flatpaks = run("flatpak", "list", "--app", "--columns=application")[1].split()
    for app in v.get("snap_apps", []):
        others = [f"apt ({app.get('apt', app['name'])})" for _ in [0] if dpkg_installed(app.get("apt", app["name"]))]
        others += [f"Flatpak ({app['flatpak']})" for _ in [0] if app.get("flatpak") in flatpaks]
        if app["name"] in snaps and others:
            dups.append(f"{app['name']}: Snap and {' and '.join(others)}")
    report("WARNING" if dups else "PASS", "dev", "Duplicate installations (one source per tool)",
           "; ".join(dups) if dups else "none found")


def check_desktop(v):
    section("Desktop")
    rc, out = run("gnome-shell", "--version")
    if rc != 0:
        report("NOT APPLICABLE", "desk", "GNOME Shell", "not installed")
        return
    major = re.search(r"(\d+)", out).group(1)
    report("PASS", "desk", "GNOME Shell", out)
    if v is None:
        report("NOT VERIFIED", "desk", "Extensions, Flatpak and Snap apps", "python3-yaml missing; can't read group_vars")
    ext_dir = os.path.join(HOME, ".local/share/gnome-shell/extensions")
    for uuid in (v or {}).get("gnome_extensions", []):
        meta_s = read(os.path.join(ext_dir, uuid, "metadata.json"))
        if meta_s is None:
            report("FAIL", "desk", f"Extension {uuid}", "not installed")
            continue
        try:
            meta = json.loads(meta_s)
        except ValueError:
            report("FAIL", "desk", f"Extension {uuid}", "unreadable metadata.json")
            continue
        shells = [str(s).split(".")[0] for s in meta.get("shell-version", [])]
        report("PASS" if major in shells else "WARNING", "desk", f"Extension {uuid}",
               f"version {meta.get('version', '?')}" + ("" if major in shells else f", doesn't list Shell {major}"))
    rc, fonts = run("fc-list", ":", "family")
    for fam in ("Inter", "Noto Sans", "Noto Sans CJK", "Noto Color Emoji", "JetBrainsMono Nerd Font"):
        report("PASS" if fam in fonts else "FAIL", "desk", f"Font {fam}", "present" if fam in fonts else "missing")
    rc, out = run("flatpak", "list", "--app", "--columns=application")
    if rc == 127:
        report("FAIL", "desk", "Flatpak", "not installed")
    elif v is not None:
        miss = [a for a in v.get("flatpak_apps", []) if a not in out.split()]
        report("PASS" if not miss else "FAIL", "desk", "Flatpak apps", "all installed" if not miss else f"missing: {', '.join(miss)}")
    snaps = snap_names()
    flatpaks = out.split()
    for app in (v or {}).get("snap_apps", []):
        if app["name"] in snaps:
            report("PASS", "desk", f"Snap {app['name']}", "installed")
        elif dpkg_installed(app.get("apt", app["name"])) or app.get("flatpak") in flatpaks:
            report("WARNING", "desk", f"Snap {app['name']}", "installed from another source (apt/Flatpak); see the provisioning log for migration steps")
        else:
            report("FAIL", "desk", f"Snap {app['name']}", "not installed")
    apt_g, snap_g = dpkg_installed("ghostty"), "ghostty" in snaps
    if apt_g and snap_g:
        report("WARNING", "desk", "Ghostty", "installed from BOTH apt and Snap")
    else:
        report("PASS" if apt_g or snap_g else "FAIL", "desk", "Ghostty",
               "apt" if apt_g else ("snap" if snap_g else "not installed"))
    for unit, what in (("pipewire", "PipeWire"), ("wireplumber", "WirePlumber")):
        st = run("systemctl", "--user", "is-active", unit)[1]
        report("PASS" if st == "active" else "WARNING", "desk", what, st or "unknown")
    cups = systemctl("is-active", "cups")
    report("PASS" if cups == "active" else "WARNING", "desk", "CUPS", cups or "unknown")


def check_private():
    section("Private configuration")
    d = os.environ.get("WORKSTATION_PRIVATE_DIR") or os.path.realpath(os.path.join(REPO, "..", "workstation-private"))
    if not os.path.isdir(os.path.join(d, ".git")):
        report("NOT CONFIGURED", "priv", "Private repo checkout", "none (optional)")
    else:
        rc, head = run("git", "-C", d, "log", "-1", "--format=%h %cs")
        rc2, dirty = run("git", "-C", d, "status", "--porcelain")
        report("PASS" if not dirty and head else "WARNING", "priv", "Private repo checkout",
               (f"commit {head}" if head else "no commits yet") + (f", {len(dirty.splitlines())} uncommitted change(s)" if dirty else ", clean"))
    rc, out = run("nmcli", "-t", "-f", "NAME", "connection", "show")
    if rc == 127:
        report("NOT APPLICABLE", "priv", "Wi-Fi profiles from this repo", "NetworkManager not installed")
    elif rc != 0:
        report("NOT VERIFIED", "priv", "Wi-Fi profiles from this repo", "nmcli failed")
    else:
        n = len([x for x in out.splitlines() if x.startswith("workstation-")])
        report("PASS" if n else "NOT CONFIGURED", "priv", "Wi-Fi profiles from this repo", f"{n} profile(s)")


def check_backups(v):
    section("Backups")
    report("PASS" if shutil.which("restic") else "FAIL", "bak", "restic", "installed" if shutil.which("restic") else "missing")
    if not os.path.exists("/etc/workstation-backup/backup.env"):
        report("NOT CONFIGURED", "bak", "Backup configuration", "none (./bootstrap.sh backup; see docs/backup-and-recovery.md)")
        return
    report("PASS", "bak", "Backup configuration", "present")
    timer = systemctl("is-enabled", "workstation-backup.timer")
    report("PASS" if timer == "enabled" else "NOT CONFIGURED", "bak", "Backup timer", timer or "not installed")
    ok = read("/var/lib/workstation-backup/last-success")
    bad = read("/var/lib/workstation-backup/last-failure")
    if bad and (not ok or bad.strip() > ok.strip()):
        report("FAIL", "bak", "Last backup", f"FAILED at {bad.strip()} (journalctl -u workstation-backup)")
    elif ok:
        report("PASS", "bak", "Last successful backup", ok.strip())
    else:
        report("NOT VERIFIED", "bak", "Last successful backup", "no backup has completed yet")
    chk = read("/var/lib/workstation-backup/last-check")
    report("PASS" if chk else "NOT VERIFIED", "bak", "Last integrity check", chk.strip() if chk else "none yet")


def main():
    v = load_vars()
    print("Workstation verification (read-only)")
    check_os(v)
    check_security(v)
    check_hardware()
    check_dev(v)
    check_desktop(v)
    check_private()
    check_backups(v)
    counts = {s: results.count(s) for s in COLORS if results.count(s)}
    print("\nSummary: " + ", ".join(f"{n} {s}" for s, n in counts.items()))
    return 1 if "FAIL" in results else 0


if __name__ == "__main__":
    sys.exit(main())
