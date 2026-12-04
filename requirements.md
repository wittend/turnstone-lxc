# Requirements

What this project is for, what it must do, and what it deliberately does not.
Keep this file current as the project evolves — it is the reference for
deciding what to build and what to skip.

## Goals

- A community-scripts.org style, **menu-driven one-shot installer** for
  [Turnstone](https://github.com/turnstonelabs/turnstone) (self-hosted AI
  agent orchestration) inside a single LXC container on Proxmox VE or Incus.
- The installer must be **re-runnable** (finish an interrupted install) and
  **updatable** from the menu: check PyPI for the latest *stable* release
  and upgrade in place (venv upgrade + unit rewrite + restart).
- Match upstream practice: hardened systemd units, secrets in
  `config.toml` (not environment), console and server as separate services
  under a dedicated cgroup slice, dedicated unprivileged `turnstone` user.
- Work on the boring path: Debian 12+/Ubuntu 22.04+, systemd, root in the
  container. Python 3.13 managed by **uv** (uv downloads its own
  interpreter — the base image needs no Python packages).
- Turnstone is installed from the **PyPI stable track**, not git.

## Constraints

- Must run as **root inside the LXC** (the host-side helper runs as root on
  the PVE host).
- Single node per container; one container = one complete Turnstone node
  (console + server + SQLite).
- The fleet convention is **unprivileged** containers with
  `--features nesting=1`; the installer must not assume host access.
- Personal project, maintained by one person — plain bash, no framework,
  `shellcheck` clean.

## Non-goals

- **No Docker** — the container *is* the isolation; Docker-in-LXC adds
  nothing here.
- No multi-node cluster management (join additional nodes with upstream's
  `deploy/systemd` units pointing at this container's console).
- No TLS/ACME in the installer — keep the dashboard on LAN/tailnet or front
  it with Caddy/Tailscale.
- No Windows/macOS, no distros without systemd.

## Notes

- Test matrix so far: PVE 9.3.1, kernel 7.0.14, unprivileged Debian 13
  (trixie), Turnstone 1.9.4 — full lifecycle verified (create → install →
  configure → uninstall → destroy). See README "Tested".
- PVE 9 API notes: no `pvesm template` subcommand (use `pvesm list <store>`);
  templates are registered on the `local` store even when the container
  rootfs lives on a ZFS/LVM store.
- Incus path is documented (README) but untested in CI — keep it simple.
