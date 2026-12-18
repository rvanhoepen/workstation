#!/usr/bin/env bash
# scripts/private_config.py: schema of the private config repo, decrypted-secret
# schemas, URL validation and remote comparison. Pure Python + PyYAML + git.
# shellcheck source=tests/regression/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO"

W="$(mktemp -d)"; trap 'rm -rf "$W" "$OUT"' EXIT
pc() { python3 scripts/private_config.py "$@"; }
secret() { printf '%s' "$2" | pc validate-secret "$1"; }  # payload on stdin, as bootstrap.sh does
PW="pw-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"

repo() {  # fresh synthetic private checkout in $W/p
  rm -rf "$W/p"; cp -r tests/fixtures/private "$W/p"; git -C "$W/p" init -q
}

echo "== config schema"
repo
expect_ok   "fixture defaults are valid"                 pc load-config "$W/p" "" "$W/out.json"
[[ $(stat -c %a "$W/out.json") == 600 ]] || fail "merged config not 0600"; ok "merged config written 0600"
expect_ok   "machine profile 'ci' is valid"              pc load-config "$W/p" ci "$W/out.json"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["backup_enable"] is True and d["ubuntu_pro_enable"] is True' "$W/out.json" \
  || fail "profile values not merged over defaults"; ok "profile merged over defaults"
expect_fail "unknown machine profile rejected"           "WORKSTATION_PRIVATE_PROFILE_UNKNOWN" pc load-config "$W/p" laptop "$W/out.json"
expect_fail "invalid profile name rejected"              "lowercase letters" pc load-config "$W/p" "../etc" "$W/out.json"
for field in "ufw_enable: false" "unattended_upgrades: false" "ubuntu_pro_cli: /tmp/evil" "mise_tools: {}" \
             "extra_apt_repos: []" "ansible_become_pass: x" "secrets_dir: /tmp"; do
  repo; echo "$field" >>"$W/p/config/defaults.yml"
  expect_fail "unsupported field rejected: ${field%%:*}" "unsupported field '${field%%:*}'" pc load-config "$W/p" "" "$W/out.json"
done
repo; echo 'extra_packages: ["{{ lookup(\"pipe\", \"id\") }}"]' >>"$W/p/config/defaults.yml"
expect_fail "Jinja in values rejected"                   "templates" pc load-config "$W/p" "" "$W/out.json"
repo; echo 'install_docker: "yes"' >>"$W/p/config/defaults.yml"
expect_fail "wrong type rejected"                        "must be true or false" pc load-config "$W/p" "" "$W/out.json"
repo; echo 'ufw_rules: [{port: "22", proto: tcp, source: any}]' >>"$W/p/config/defaults.yml"
expect_fail "unsupported nested field rejected"          "only port, proto, comment, rule" pc load-config "$W/p" "" "$W/out.json"
repo; touch "$W/p/run.sh"
expect_fail "unexpected top-level file rejected"         "unexpected 'run.sh'" pc load-config "$W/p" "" "$W/out.json"
repo; mkdir -p "$W/p/secrets"; touch "$W/p/secrets/vpn.sops.yaml"
expect_fail "unsupported secrets file rejected"          "unsupported secrets file" pc load-config "$W/p" "" "$W/out.json"
repo; expect_ok "check-tree: defaults + all profiles" pc check-tree "$W/p"
printf 'ufw_enable: false\n' >"$W/p/config/machines/bad.yml"
expect_fail "check-tree validates EVERY profile, not just the selected one" "machines/bad.yml: unsupported field 'ufw_enable'" pc check-tree "$W/p"
repo; rm -rf "$W/p/.git"
expect_fail "not a git checkout rejected"                "not a git checkout" pc load-config "$W/p" "" "$W/out.json"

echo "== decrypted secret schemas (values never printed)"
good='{"wifi_networks": [{"id": "home", "ssid": "Example Home", "security": "wpa-psk", "password": "'"$PW"'", "autoconnect": true, "priority": 100},
                         {"id": "office", "ssid": "Example Office", "security": "sae", "password": "'"$PW"'"}]}'
expect_ok   "valid Wi-Fi payload"                        secret wifi "$good"
expect_fail "enterprise field rejected"   "unsupported field(s) ['eap']" secret wifi '{"wifi_networks": [{"id": "w", "ssid": "W", "security": "wpa-psk", "password": "'"$PW"'", "eap": "peap"}]}'
expect_absent "password not printed" "$PW" "$OUT"
expect_fail "bad id rejected"             "wifi_networks[0].id" secret wifi '{"wifi_networks": [{"id": "Home Net", "ssid": "W", "security": "wpa-psk", "password": "'"$PW"'"}]}'
expect_fail "short password rejected"     ".password: 8-63" secret wifi '{"wifi_networks": [{"id": "w", "ssid": "W", "security": "wpa-psk", "password": "short"}]}'
expect_absent "short password not printed" '"short"' "$OUT"
expect_fail "unknown security rejected"   ".security" secret wifi '{"wifi_networks": [{"id": "w", "ssid": "W", "security": "wep", "password": "'"$PW"'"}]}'
expect_fail "duplicate id rejected"       "duplicate id" secret wifi '{"wifi_networks": [{"id": "w", "ssid": "A", "security": "sae", "password": "'"$PW"'"}, {"id": "w", "ssid": "B", "security": "sae", "password": "'"$PW"'"}]}'
expect_fail "ssid with ';' rejected"      ".ssid" secret wifi '{"wifi_networks": [{"id": "w", "ssid": "a;b", "security": "sae", "password": "'"$PW"'"}]}'
expect_fail "extra top-level key rejected" "only 'wifi_networks'" secret wifi '{"wifi_networks": [], "vpn": {}}'
TOK="C1$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"  # synthetic, generated per run
expect_ok   "valid Ubuntu Pro payload"    secret ubuntu-pro '{"UBUNTU_PRO_TOKEN": "'"$TOK"'"}'
expect_fail "missing token rejected"      "exactly one key, UBUNTU_PRO_TOKEN" secret ubuntu-pro '{"OTHER": "x"}'
expect_ok   "valid backups payload"       secret backups '{"restic_password": "'"$PW"'", "restic_env": {"AWS_ACCESS_KEY_ID": "x", "AWS_SECRET_ACCESS_KEY": "y"}}'
expect_fail "arbitrary env var rejected"  "not a supported repository credential" secret backups '{"restic_password": "'"$PW"'", "restic_env": {"LD_PRELOAD": "/tmp/x.so"}}'
expect_fail "non-JSON rejected"           "not a mapping" secret wifi 'garbage'

echo "== repository URLs (any Git host)"
for u in "git@git.example.com:user/workstation-private.git" "ssh://git@git.example.com:2222/user/repo.git" \
         "https://git.example.com/user/repo.git" "/srv/git/private.git" "file:///srv/git/private.git" "user/repo"; do
  expect_ok "accepted: $u" pc validate-url "$u"
done
expect_fail "credentials in URL rejected" "credentials in the URL" pc validate-url "https://user:token@git.example.com/u/r.git"
expect_fail "plain http rejected"         "unauthenticated transport" pc validate-url "http://git.example.com/u/r.git"
expect_fail "git:// rejected"             "unauthenticated transport" pc validate-url "git://git.example.com/u/r.git"
expect_fail "option injection rejected"   "invalid characters" pc validate-url "--upload-pack=touch /tmp/x"
expect_fail "shell metacharacters rejected" "invalid characters" pc validate-url 'ssh://h/r;id'
[[ $(pc ssh-host "ssh://git@h.example:2222/u/r") == "h.example 2222" ]] || fail "ssh-host port"
[[ $(pc ssh-host "git@h.example:u/r.git") == "h.example 22" ]] || fail "ssh-host scp-like"
[[ -z $(pc ssh-host "https://h.example/u/r") ]] || fail "ssh-host for https"
ok "SSH host/port extraction"
expect_ok   "same remote: scp-like vs ssh:// with .git" pc same-remote "git@h.example:u/r.git" "ssh://git@h.example/u/r"
expect_ok   "same remote: file:// vs path"              pc same-remote "file:///srv/r.git" "/srv/r"
if pc same-remote "git@h.example:u/r.git" "git@h.example:u/other.git"; then fail "different remote not detected"; fi
ok "different remote detected"
[[ -z $(pc ssh-host "https://git.example.com/u/r.git") ]] || fail "https URL treated as SSH"
ok "https URL is not mistaken for scp-like SSH"
done_suite
