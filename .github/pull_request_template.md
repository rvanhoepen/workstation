## What and why

<!-- What does this change, and why? -->

## Checklist

- [ ] `tests/lint.sh` passes locally (or explain why not)
- [ ] Ownership rule respected: no tool installed by a second package manager (AGENTS.md)
- [ ] New downloads/repos are pinned and verified (fingerprint / checksum / signature); no `curl | sh`
- [ ] No new inbound ports, passwordless sudo, reboots or overwrites of config this repo doesn't own
- [ ] Phases 1–2 still need no secrets or accounts
- [ ] Idempotent: `tests/integration.sh` (or CI) shows `changed=0` on the second run
- [ ] Still works on ansible-core 2.14 (Debian 12)
- [ ] Features containers can't test are listed below with how they were verified (docs/manual-testing.md)

## Not covered by CI / manual verification

<!-- e.g. "GNOME extension install verified on Ubuntu 24.04 desktop VM", or "not verified" -->
