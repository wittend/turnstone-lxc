# Tests

## Smoke test (no root, no LXC, no network)

```bash
bash tests/smoke.sh
```

Covers: `bash -n` syntax, `shellcheck` (when available), entry-point usage
output, and the menu EOF-exit regression (the old infinite
"Invalid choice" loop from the `install`-builtin shadowing bug).

## End-to-end (real hardware, manual)

Documented in the main README ("Create the container" + "Tested"):

1. On the PVE host:
   `curl -fsSL …/make-container.sh | sudo bash`
2. In the new container:
   `curl -fsSL …/turnstone-lxc.sh | bash` → option 1
3. Verify: dashboard on `:8090`, `/health` on `:8080`,
   `turnstone-admin list-users`, menu options 2/4/5/6/8/9.

Last full E2E run: PVE 9.3.1, unprivileged Debian 13, Turnstone 1.9.4,
2026-12-04 — full lifecycle passed (create → install → uninstall → destroy).
