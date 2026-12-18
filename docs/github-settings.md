# Recommended GitHub repository settings

These are **recommendations**. Nothing in this repo changes remote settings;
apply them by hand (or ask explicitly for them to be applied).

## Branch protection / ruleset for `main`

- Require a pull request before merging.
- Require status checks to pass, using these **stable check names**:
  - `lint`, `regression`: `.github/workflows/lint.yml`
  - `gitleaks`, `zizmor`: `.github/workflows/security.yml`
  - `integration`: the aggregate job in `.github/workflows/integration.yml`.
    Require this one, **not** the individual `install (<image>)` legs. It runs
    with `if: always()` and fails unless every matrix leg succeeded, so a
    cancelled or skipped leg can't satisfy the requirement.
- Require branches to be up to date before merging.
- Block force pushes.
- Block deletion of `main`.
- Require signed commits (SSH signing with the FIDO2 key from phase 3 works).
- Restrict who can bypass the rules (ideally nobody; at most the repo admin, for emergencies).

## Code security

- Enable secret scanning and **push protection**.
- Enable Dependabot alerts and Dependabot security updates.
- Dependabot version updates are configured in `.github/dependabot.yml` (GitHub Actions only).
- Renovate (`renovate.json`) handles mise pins, Nerd Fonts and CI's mise binary. It
  needs the Renovate GitHub App installed on the repo. Automerge is off.

## Actions

- Settings → Actions → General:
  - Workflow permissions: **Read repository contents** (read-only default).
  - Disable "Allow GitHub Actions to create and approve pull requests".
  - Require actions to be pinned to a full-length commit SHA (where available).
  - Allow only GitHub-owned actions plus explicitly allowed ones. Today the
    workflows use only `actions/checkout`.
- Fork PRs: require approval for workflows from outside collaborators.
- Never use `pull_request_target` for untrusted code; never self-hosted runners
  for public PRs.

## Future enhancements (not implemented)

- OpenSSF Scorecard workflow.
- Scheduled full-system VM testing (see docs/manual-testing.md).
- Integration legs for Linux Mint, Pop!_OS, LMDE and ARM64.
- Ubuntu Security Guide (`usg`) audit on Ubuntu Pro machines.
- Documentation link checking (`lychee`) and Markdown linting (`markdownlint-cli2`).
