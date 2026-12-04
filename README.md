# turnstone-lxc

A **community-scripts.org style, menu-driven installer** for
[Turnstone](https://github.com/turnstonelabs/turnstone) (currently stable:
**1.9.4** on PyPI) that runs in a **Proxmox VE or Incus LXC container**.

One container, one menu, everything you need:

```
1) Install Turnstone     5) Stop     9) Uninstall
2) Update Turnstone      6) Restart  0) Exit
3) Configure Turnstone   7) Logs
4) Start Turnstone       8) Status
```

## What it does

Installs a complete **single-node cluster** natively (no Docker):

| Component | What | Default |
|---|---|---|
| `turnstone-console` | Cluster dashboard + ACME (first-admin setup, Models tab) | `:8090` |
| `turnstone-server` | Server node (workstreams + LLM gateway) | `:8080` |
| Database | SQLite (default) or local PostgreSQL, your choice | `/var/lib/turnstone/turnstone.db` |

- Python **3.13** venv in `/opt/turnstone-venv`, managed by
  [uv](https://github.com/astral-sh/uv) (uv downloads its own interpreter —
  works on any Debian 12+/Ubuntu 22.04+ LXC template).
- `turnstone` comes from **PyPI (stable track)**; the *Update* menu option
  checks PyPI for the latest stable release and upgrades in place, then
  rewrites units and restarts.
- Both services run as the unprivileged `turnstone` user under systemd, as
  hardened units modeled on upstream's
  [`deploy/systemd`](https://github.com/turnstonelabs/turnstone/tree/main/deploy/systemd)
  (secrets in `config.toml`, not the environment, `ProtectSystem=strict`,
  slice memory caps, …).
- Node identity (ID, advertise URL, console URL) lives in a systemd drop-in —
  no secrets in env, matching upstream practice.
- **`make-container.sh`** (host-side companion, Proxmox): a community-scripts
  style menu that creates the LXC itself — template picker, storage + size,
  RAM/cores, unprivileged, network — then boots it and drops the installer in.

## Files in this repo

```
turnstone-lxc/
├── turnstone-lxc.sh     # in-container installer menu (the deliverable)
├── make-container.sh    # host-side PVE container creator (companion)
├── requirements.md      # goals / constraints / non-goals
├── CHANGELOG.md
├── LICENSE              # MIT
├── CODE_OF_CONDUCT.md
└── tests/
    ├── smoke.sh         # bash -n + shellcheck + menu-EOF regression (no root needed)
    └── README.md
```

## File layout

```
/opt/turnstone-venv/                          Python 3.13 venv
/etc/turnstone/config.toml                    secrets + DB config (0640 root:turnstone)
/etc/turnstone/lxc-install.env                installer state (ports, node id)
/etc/systemd/system/turnstone.slice           shared memory/task budget
/etc/systemd/system/turnstone-console.service
/etc/systemd/system/turnstone-server.service
/etc/systemd/system/turnstone-server.service.d/node.conf
/var/lib/turnstone/                           state dir + SQLite DB + workspace/
/var/log/turnstone/
```

## Create the container

Requirements: **systemd** init (the default for both PVE and Incus),
Debian 12+ or Ubuntu 22.04+, ~2 GB RAM, ~2 GB disk (Python venv + DB).

### Proxmox VE — the easy way (recommended)

**One-liner** (on the PVE host, needs sudo):
```bash
curl -fsSL https://raw.githubusercontent.com/wittend/turnstone-lxc/main/make-container.sh | sudo bash
```

**...or the classic way:**
```bash
scp make-container.sh turnstone-lxc.sh pve:~/
ssh pve
sudo bash ~/make-container.sh    # menu: pick template, review options, create, boot
```

The helper (community-scripts style, run as root on the PVE host) lists the
available vztemplates, then asks for: VMID, hostname, **root storage + size**
(your choice — e.g. the ZFS store if `local` is nearly full), memory, cores,
unprivileged (default **yes**, with `nesting=1`), bridge, static IP,
nameservers. It boots the container, waits for the IP, injects your SSH key,
copies `turnstone-lxc.sh` in, and prints the `ssh` command.

### Proxmox VE — manually

```bash
# find the template's store id (the directory name is NOT always the store id)
pvesm status
pvesm template <store>

pct create 200 <store>:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst \
  --hostname turnstone \
  --memory 2048 --cores 2 --swap 512 \
  --rootfs <store>:10 \
  --unprivileged 1 --features nesting=1 \
  --ostype debian --onboot 1 --tags turnstone \
  --net0 name=eth0,bridge=vmbr0,firewall=1,gw=10.0.0.1,ip=10.0.0.244/23,type=veth \
  --nameserver "1.1.1.1 8.8.8.8"

pct start 200

# PVE 9 pct create has no --ssh-key — inject the key after boot:
pct exec 200 -- sh -c 'mkdir -p /root/.ssh && chmod 700 /root/.ssh'
cat ~/.ssh/id_ed25519.pub | pct exec 200 -- sh -c 'cat >> /root/.ssh/authorized_keys'
scp turnstone-lxc.sh root@10.0.0.244:/root/
```

> PVE default start mode is `systemd` — that's what we need. If a container
> was created with sysvinit, set it in *Options → Start mode*.

### Incus

```bash
# systemd is the default init for the stock images
incus launch images:debian/13 turnstone \
  --device root=disk,pool=default,size=8GiB \
  --device eth0=nic,net=incusbr \
  -m 2GiB

# give root a shell (Incus images default to a disabled root shell):
incus config set turnstone root.shell /bin/bash
incus config set turnstone root.password '<password>'
incus ssh turnstone
```

Either way you want an interactive root shell — the installer runs as root.

## Install

From the container:

```bash
curl -fsSL https://raw.githubusercontent.com/wittend/turnstone-lxc/main/turnstone-lxc.sh | bash
```

or copy `turnstone-lxc.sh` in and run `bash turnstone-lxc.sh`. Direct
(non-interactive) actions also work: `bash turnstone-lxc.sh install|update|status|…`
— and when piped, `curl -fsSL …/turnstone-lxc.sh | bash -s -- status`.
Interactive prompts read from the terminal even when the script is piped in.

The installer asks for:

1. Console port (default `8090`), server port (default `8080`)
2. Node ID (default: hostname)
3. Advertise URL (default: `http://<container-ip>:8080`) — override this if
   you front the container with a proxy or use a stable hostname
4. Database backend: **SQLite** (recommended for a single container) or a
   local **PostgreSQL** (auto-installed and provisioned)

When it finishes it offers to create the first **admin** user, then prints
the dashboard URL: `http://<container-ip>:8090`.

### First steps after install

1. Open the dashboard, sign in as admin.
2. **Models tab** → add your model backend (local vLLM / llama.cpp
   OpenAI-compatible endpoint, or Anthropic/OpenAI/Google keys). Nodes boot
   fine without a model; add them whenever.
3. Optionally set the `workspace` mount point on the LXC (PVE: *Hardware →
   Add → Mount point*; Incus: a disk device) to give the agent a persistent
   scratch directory beyond the container fs.

## Tested

End-to-end tested 2026-12-04 on PVE 9.3.1 (kernel 7.0.14), unprivileged
Debian 13 (trixie) container, rootfs on a ZFS store, single node:

- install from PyPI (1.9.4), both services `active`, dashboard HTTP 200,
  `/health` ok on console + server, `create-admin` + `list-users` work,
  status / update / stop / start / restart menu paths all pass
- the node reports `"status":"degraded"` on `/health` **until you add a
  model backend** in the dashboard (Models tab) — that's expected
- right after first start the health probe may warn once (the server takes
  ~5 s to come up); menu option 8 re-checks anytime

## Notes

- **Plain HTTP.** In upstream stacks the console sits behind Caddy (TLS).
  This installer serves the console directly on `0.0.0.0:8090` — keep the
  container off the public internet (firewall the LXC NIC to your LAN/tailnet)
  or put a TLS proxy (Caddy/nginx/Tailscale serve) in front.
- **Updates.** Menu option 2 (or `bash turnstone-lxc.sh update`) reads the
  latest *stable* PyPI version, upgrades the venv, rewrites units, restarts.
  Pre-release track: `uv pip install --python /opt/turnstone-venv/bin/python \
  turnstone --pre` manually, if you want it.
- **Backups.** Copy `/var/lib/turnstone` (SQLite DB + history) and
  `/etc/turnstone/config.toml` (JWT secret + DB creds). Losing `config.toml`
  with a PostgreSQL backend means re-entering its password.
- **Multiple nodes.** This installer creates exactly one node per container.
  For a multi-node cluster, run the upstream
  [`deploy/systemd`](https://github.com/turnstonelabs/turnstone/tree/main/deploy/systemd)
  server unit on additional hosts and point their `node.conf` at this
  container's console (`TURNSTONE_CONSOLE_URL`, `TURNSTONE_ACME_EXTERNAL_URL`)
  — see upstream `docs/docker.md` "Join a bare-metal host".
- **Logs.** `journalctl -u turnstone-console -u turnstone-server -f`
- **Diagnose.** `su turnstone -s /bin/bash -c 'TURNSTONE_CONFIG=/etc/turnstone/config.toml /opt/turnstone-venv/bin/turnstone-doctor --report'`
  (upstream's read-only health checker)

## Uninstall

Menu option 9 (asks for `yes`, and separately whether to also delete the
data in `/var/lib/turnstone`). Local PostgreSQL, if installed, is left in
place.
