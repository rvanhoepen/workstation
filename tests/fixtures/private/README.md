# Synthetic private config repo (tests only)

Used by tests/integration.sh as a stand-in for a real `workstation-private` repo.
The test adds `secrets/*.sops.yaml` encrypted at runtime to a throwaway age key.
Nothing here is real.
