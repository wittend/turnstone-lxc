# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.0] - 2026-12-04

### Added

- `turnstone-lxc.sh` — menu-driven installer for a single-node Turnstone
  cluster in a Proxmox VE / Incus LXC container (Debian 12+ / Ubuntu 22.04+,
  systemd). Installs uv + a Python 3.13 venv, pulls the latest **stable**
  release from PyPI, writes hardened systemd units (console + server) modeled
  on upstream `deploy/systemd`, and manages lifecycle: install, update
  (PyPI version check), configure, start/stop/restart, status, logs,
  uninstall. Optional local PostgreSQL provisioning; SQLite by default.
  Secrets live in `/etc/turnstone/config.toml` (0640 root:turnstone), not env.
- `make-container.sh` — community-scripts style host-side helper for Proxmox:
  lists vztemplates, creates the LXC (storage/size/RAM/cores/unprivileged/
  network prompts), boots it, waits for the IP, injects an SSH key, copies
  the installer in.
- `curl | bash` one-liner support for both scripts (tty-aware prompts; the
  host helper fetches the installer from GitHub when piped in).
- `tests/smoke.sh` — syntax, shellcheck, and menu EOF smoke test.

### Fixed (found during end-to-end test on PVE 9.3.1, unprivileged Debian 13)

- `install()` function name shadowed the `install` shell builtin
  (`install -d …` recursed forever) → renamed to `run_install()`.
- uv installer: current release has no `--bin-dir` flag → install with
  `XDG_BIN_HOME=/usr/local/bin`.
- `config.toml` was 0600 root — the `turnstone` service user could not read
  it → 0640 root:turnstone.
- PVE 9 removed the `pvesm template` subcommand → template listing uses
  `pvesm list <store>`.
- Menu loops now exit cleanly on EOF (non-interactive use) instead of
  spinning.
