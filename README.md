# infra

Public-facing base layer for my homelab. It serves the demos of my portfolio,
one per subdomain of `albandavid.com`.

Nothing is opened on the home router. The public reaches the demos through a
Cloudflare Tunnel, which is an **outbound** connection; administration goes
through Tailscale. Idle demos are shut down automatically and woken up on the
first visit, so a 5 GiB VM can host more demos than it could keep running.

## Architecture

```mermaid
flowchart TB
    visitor([Visitor]) -->|HTTPS| cf[Cloudflare edge<br/>TLS termination, Always Use HTTPS]
    cf -. outbound tunnel .-> cfd

    subgraph mac["Mac mini M1 — macOS, hypervisor only"]
        subgraph vm["Ubuntu VM — Lima, 5 GiB, Docker"]
            subgraph proxynet["docker network: proxy"]
                cfd[cloudflared] -->|http://traefik:80| tr[Traefik]
                tr -->|routes| demo["demos<br/>test.albandavid.com, ..."]
                tr -->|routes, path allowlist| kuma[Uptime Kuma]
                tr -->|waiting page| sab[Sablier]
            end

            subgraph sockettraefik["docker network: socket-traefik (internal)"]
                spt["socket-proxy-traefik<br/>read-only"]
            end
            subgraph socketsablier["docker network: socket-sablier (internal)"]
                sps["socket-proxy-sablier<br/>read-only + start/stop"]
            end

            tr -.->|"tcp:2375, discovery"| spt
            sab -.->|"tcp:2375, start/stop"| sps
            spt -->|"/var/run/docker.sock :ro"| sock[(Docker socket)]
            sps -->|"/var/run/docker.sock :ro"| sock
            sab ==>|"starts / stops"| demo
        end
    end

    admin([Me, over Tailscale]) -.->|"ssh -L, loopback only"| vm
```

A request to a sleeping demo: Cloudflare → cloudflared → Traefik → the Sablier
middleware intercepts it → Sablier starts the container → the visitor gets a
self-refreshing waiting page → once the container answers, the request is
proxied through. After the inactivity window with no traffic, Sablier stops it
again.

## Services

Every image is pinned to an exact version. Nothing uses `latest`.

| Service | Image | Role |
|---|---|---|
| `cloudflared` | `cloudflare/cloudflared:2026.10.7` | Outbound tunnel to Cloudflare. The only path in from the internet. |
| `traefik` | `traefik:v3.7.18` | Reverse proxy. Routes each hostname to a demo, applies middlewares. |
| `sablier` | `sablierapp/sablier:1.18.0` | Starts demos on demand, stops them after inactivity. |
| `uptime-kuma` | `louislam/uptime-kuma:2.5.9` | Monitoring. Only its status page is public. |
| `socket-proxy-traefik` | `lscr.io/linuxserver/socket-proxy:3.4.7-r0-ls104` | Read-only window onto the Docker API, for Traefik's discovery. |
| `socket-proxy-sablier` | `lscr.io/linuxserver/socket-proxy:3.4.7-r0-ls104` | Same, plus start/stop, for Sablier. |
| `whoami` (demo) | `traefik/whoami:v1.12.0` | Test demo, in `examples/whoami/`. |

The Traefik Sablier middleware is the plugin `github.com/sablierapp/sablier-traefik-plugin`
at `v1.4.0`, declared in `traefik/traefik.yml` and loaded at runtime.

Uptime Kuma note: upstream still points the `latest` Docker tag at the 1.x
line, to avoid dragging existing users across a breaking major. 2.5.9 is a
regular, non-prerelease 2.x release and this is a fresh install, so it is
pinned to 2.5.9.

### Memory budget

Roughly 4 GiB is reserved for the demos; this base layer is meant to fit in
0.6–0.8 GiB. Every service declares a `mem_limit`:

| Service | `mem_limit` |
|---|---|
| `traefik` | 128 MiB |
| `uptime-kuma` | 320 MiB |
| `sablier` | 96 MiB |
| `cloudflared` | 64 MiB |
| each socket proxy | 32 MiB |

Those are ceilings, not reservations; actual usage is well below the total.
Check it with `docker stats --no-stream`.

## Security choices

**Two socket proxies, not one.** Handing `/var/run/docker.sock` to a container
is handing it root on the host. Only the two proxies mount the socket, and they
mount it read-only, each on its own `internal` Docker network with no route to
the internet. Traefik and Sablier reach the Docker API over TCP through their
own proxy and nothing else. The split matters because the two need different
rights: Traefik only needs to read, so its proxy is strictly read-only
(`POST=0`); Sablier also needs to start and stop containers.

**Sablier's proxy stays read-only too, on purpose.** Sablier's documentation
asks for `POST=1`, because after stopping a container Sablier calls
`POST /containers/{id}/wait` to confirm the stop and the proxy has no
`ALLOW_WAIT` flag for that one call. This stack refuses `POST=1` anyway:
measured on this host, `CONTAINERS=1` + `POST=1` also lets
`POST /containers/{id}/exec` through — HTTP 201, despite `EXEC=0`, because the
`CONTAINERS` rule matches first. A compromised Sablier would then get command
execution inside every container on the host, which is exactly what the proxy
is supposed to prevent. `ALLOW_START` / `ALLOW_STOP` work even with `POST=0`,
so stopping and starting still works.

The price is cosmetic log noise. **Expect two lines like this in Sablier's log
on every shutdown — they are normal here:**

```
ERR docker/container_stop.go:82 cannot wait for container to stop ... 403 Forbidden
ERR sablier/instance_expired.go:48 instance expired could not be stopped from provider ... 403 Forbidden
```

The container *is* stopped; only the follow-up confirmation is refused. Two
consecutive wake/serve/auto-stop cycles were verified in this state.

**No published ports for public traffic.** The tunnel is outbound, so Traefik
needs no host port at all: `cloudflared` talks to `traefik:80` over the `proxy`
network. The only published ports are bound to `127.0.0.1` of the VM, for
administration over an SSH tunnel:

| What | VM loopback | How to reach it |
|---|---|---|
| Traefik dashboard / API | `127.0.0.1:8080` | `ssh -L 8080:127.0.0.1:8080 homelab-vm` |
| Uptime Kuma admin | `127.0.0.1:3001` | `ssh -L 3001:127.0.0.1:3001 homelab-vm` |

Verify with `docker ps --format '{{.Names}}\t{{.Ports}}'`: nothing should be on
`0.0.0.0`. Note that published Docker ports bypass `ufw`, so binding to the
loopback — not a firewall rule — is what keeps these private.

The Traefik dashboard runs with `api.insecure: true`, i.e. without
authentication. It is on its own entrypoint, never on `web`, so it is
unreachable from the internet. Residual exposure, accepted: another container
on the `proxy` network could read it. Traefik's API is read-only, so that
discloses configuration but changes nothing. Set `api: false` in
`traefik/traefik.yml` if you would rather not have it at all.

**Real visitor IPs, not spoofable.** Traffic always arrives from `cloudflared`,
so the `web` entrypoint trusts `X-Forwarded-*` only from the `proxy` subnet
(`forwardedHeaders.trustedIPs`). That subnet is `172.18.0.0/16` today and the
value in `traefik/traefik.yml` must match it — see the rebuild procedure below,
which pins it. Both entrypoints also set `aliasHeadersStrategy: delete`:
without it, a visitor could bypass the restriction by sending
`X_Forwarded_For`, which Go treats as a different header but a CGI/PHP/nginx
backend reads as the same variable.

**Uptime Kuma is public only as a status page.** Uptime Kuma serves its whole
SPA from a catch-all Express route, so a host-only rule would publish the admin
UI. The public router is therefore a path allowlist, built from the 2.5.9
source rather than guessed — `server/routers/status-page-router.js` for the
status routes and the static mounts in `server/server.js` for the assets:

- allowed: `/status`, `/status-page`, `/status/*`, `/api/status-page/*`,
  `/assets/*`, `/upload/*`, and the icons from `public/`
  (`/favicon.ico`, `/icon.svg`, `/icon.png`, `/icon-192x192.png`,
  `/icon-512x512.png`, `/apple-touch-icon.png`, `/manifest.json`,
  `/robots.txt`);
- refused, so Traefik answers 404: `/`, `/dashboard`, `/setup`, `/metrics`,
  everything under `/api/` that is not `status-page`, and **`/socket.io/*`**.

That last one carries the weight: Uptime Kuma's admin UI *and its login* both
run over socket.io. With it blocked, authentication cannot even be attempted
from the internet, so the admin UI is unusable there even though the SPA shell
could load.

**Reusable security headers.** `traefik/dynamic/middlewares.yml` defines
`security-headers@file`: `X-Frame-Options: DENY`, `nosniff`, a one-year HSTS
(`forceSTSHeader` is required because Traefik only ever sees plain HTTP behind
cloudflared), a strict `Referrer-Policy`, a closed `Permissions-Policy`, and no
`Server` / `X-Powered-By`. `stsIncludeSubdomains` is deliberately off: each
demo is a leaf hostname, so it would buy nothing and commit their subdomains
for a year.

**CI can run exactly one thing, on its own account.** The `deploy` user has
no valid password; its only authorized key carries `restrict,
command="/usr/local/bin/homelab-deploy"` — OpenSSH ignores whatever command
the client asked for and runs that script instead, every time, no exceptions.
The restriction comes entirely from that `authorized_keys` entry, not from the
shell: the forced command still runs *through* the user's login shell
(sshd(8): "All commands are run under the user's login shell"), so the shell
has to be a real one (`/bin/bash`) — `nologin` was tried first and silently
defeats the whole mechanism, since it refuses to run anything regardless of
what's asked of it. The script itself re-validates both arguments against a
strict regex before touching anything (see `scripts/homelab-deploy`). On top
of that, Tailscale's ACLs let `tag:ci` reach `tag:homelab` on `tcp:22`
only — nothing else, in either direction — so even a fully leaked CI SSH
*and* Tailscale credential still can't reach the Traefik dashboard, Uptime
Kuma's admin port, or anything else bound to the VM's loopback. And GitHub
Actions never holds a Tailscale credential at all: it authenticates by
workload identity federation, trading a GitHub-signed OIDC token (scoped to
this exact repo and branch) for Tailscale access, each run.

**The OIDC subject includes numeric IDs, not just names.** Setting up the
federation trust credential (Tailscale admin console → Trust credentials →
Credential → OpenID Connect → issuer GitHub), the natural-looking subject
`repo:albandvd/*:ref:refs/heads/main` was rejected every time with a 403 at
token exchange. The console's own error page quotes the subject GitHub
*actually* sent: `repo:albandvd@85735744/homepage@1475638256:ref:refs/heads/main`
— GitHub now suffixes both the account and the repo with their immutable
numeric IDs (so that renaming a repo can't inherit an old repo's trust by
reusing its name). The account id is stable across every repo under this
account; only the repo id changes. The working subject is:

```
repo:albandvd@85735744/*:ref:refs/heads/main
```

If this ever needs recreating, don't guess the subject — push once, let it
fail, and the error page on the credential will quote the exact string to
match.

## Adding a demo

Since step 6, a demo is its own **GitHub repository** that deploys itself: a
`git push` to `main` builds its image and redeploys it, via the reusable
workflow this repo publishes. Nothing is run by hand on the VM. `homepage`
(static, always on) and `examples/whoami/` (the Sablier-managed template) are
the two references.

A new demo repo needs four things:

**1. `Dockerfile`** — anything that serves on a port, built for `linux/arm64`
(the build job targets that platform natively).

**2. `docker-compose.prod.yml`** at the repo root — this is what the VM
actually runs; it is *not* `docker-compose.yml` from local dev:

```yaml
networks:
  proxy:
    external: true

services:
  ospf:
    image: ghcr.io/albandvd/ospf:${IMAGE_TAG:-latest}  # set by the deploy script
    restart: unless-stopped        # unless-stopped, never always:
                                    # Sablier must be able to keep it stopped
    networks: [proxy]
    mem_limit: 512m
    healthcheck:                    # lets Sablier know when it is really ready
      test: ["CMD", "/app/healthcheck"]
      interval: 5s
    labels:
      - sablier.enable=true
      - sablier.group=ospf

      - traefik.http.middlewares.ospf-sablier.plugin.sablier.group=ospf
      - traefik.http.middlewares.ospf-sablier.plugin.sablier.sablierUrl=http://sablier:10000
      - traefik.http.middlewares.ospf-sablier.plugin.sablier.sessionDuration=10m
      - traefik.http.middlewares.ospf-sablier.plugin.sablier.dynamic.displayName=OSPF
      # Keep monitoring probes from holding the demo awake forever
      - traefik.http.middlewares.ospf-sablier.plugin.sablier.ignoreUserAgent[0]=(?i)uptime-kuma

      - traefik.enable=true
      - traefik.docker.allownonrunning=true
      - traefik.http.routers.ospf.rule=Host(`ospf.albandavid.com`)
      - traefik.http.routers.ospf.entrypoints=web
      - traefik.http.routers.ospf.middlewares=security-headers@file,ospf-sablier@docker
      - traefik.http.services.ospf.loadbalancer.server.port=8080
```

A page meant to stay always on (like `homepage`) simply drops every
`sablier.*` label and the matching middleware — see
`docker-compose.prod.yml` in `albandvd/homepage` for that shorter shape.

**3. The calling workflow**, e.g. `.github/workflows/deploy.yml` in the demo's
own repo:

```yaml
name: Build and deploy
on:
  push:
    branches: [main]

jobs:
  deploy:
    uses: albandvd/infra/.github/workflows/deploy.yml@main
    permissions:
      contents: read
      packages: write
      id-token: write
    secrets:
      DEPLOY_SSH_KEY: ${{ secrets.DEPLOY_SSH_KEY }}
```

**4. The deploy secret**, once per repo: `scripts/add-deploy-secret <owner/repo>`
from this repo (reuses the one CI keypair; nothing to generate per project).

That's it — no Cloudflare change (the tunnel already routes
`*.albandavid.com` to Traefik) and nothing to touch on the VM. The first push
to `main` creates `/srv/apps/<repo>` there automatically.

### What actually happens on push

1. GitHub builds the image natively on an arm64 runner and pushes
   `ghcr.io/albandvd/<repo>:sha-<commit>` and `:latest`.
2. The `deploy` job authenticates to Tailscale via OIDC (workload identity
   federation — no stored Tailscale credential in the demo repo at all), then
   SSHes to `deploy@homelab-vm.<tailnet>.ts.net` as `<repo> <commit-sha>`.
3. On the VM, that SSH key can run **exactly one thing**:
   `/usr/local/bin/homelab-deploy` (an OpenSSH forced command — see
   `scripts/homelab-deploy`). It validates both arguments strictly, fetches
   that exact commit into `/srv/apps/<repo>` (`git fetch --depth 1` +
   `checkout --force --detach`, which never touches untracked files like a
   per-app `.env`), then `docker compose -f docker-compose.prod.yml pull && up
   -d --remove-orphans`.

A broken workflow run can, at worst, fail to deploy *that* repo. It has no
access to anything else on the VM — not the socle, not another app's
`.env`, not a shell.

### Why `traefik.docker.allownonrunning=true`

Traefik's Docker provider normally ignores containers that are not running, so
a sleeping demo's route would disappear and the first visit would 404 — the
request would never reach the Sablier middleware that is supposed to wake it
up. Traefik v3.6 added this per-container label (PR #10645), which is what the
Sablier plugin documentation recommends for the Docker provider, and it is why
Traefik is pinned to v3.7.x here.

The alternative is to declare each sleeping demo's router and service in
Traefik's file provider instead, where they exist independently of any
container. It was not chosen: it would split every demo's configuration across
two repositories — the route here, the container there — and a demo should be
one self-contained Compose file. With the label, nothing about this base layer
changes when a demo is added.

Two consequences to know. `restart: always` would fight Sablier, since Docker
would immediately restart what Sablier stops; use `unless-stopped`. And a demo
with no healthcheck makes Sablier log `container running without healthcheck`
and fall back to treating "started" as "ready" — `traefik/whoami` is built
`FROM scratch` and has no shell, so the test demo cannot have one, but real
demos should.

## Deploying

Two different mechanisms, by design — a broken demo workflow must never be
able to touch the socle:

- **This repo (the socle)**: Ansible, run by hand from the MacBook. Change a
  file here, commit, push to `main`, then `make apply`. CI never touches
  `infra` at all.
- **A demo**: `git push` to its own repo's `main`. See "Adding a demo" above.

```bash
make apply     # applies ansible/site.yml to the already-provisioned VM
make check     # same, but --check --diff: shows what would change
```

`make apply` is idempotent: run it twice, the second run reports `changed=0`.

## Secrets (SOPS + age)

Every secret this repo needs lives encrypted under `secrets/*.sops.yaml`
(see `secrets/README.md` for what each file holds). The private age key that
decrypts them exists in exactly two places: Bitwarden, and
`~/.config/sops/age/keys.txt` on the MacBook. It is never generated, read, or
displayed by anything other than the person running these commands by hand.

```bash
age-keygen -o ~/.config/sops/age/keys.txt
```

Edit a secret: `sops secrets/<file>.sops.yaml` — opens the decrypted content
in `$EDITOR`, re-encrypts on save. Decryption only ever happens on the
MacBook (the Ansible controller): `community.sops`'s `load_vars` action
decrypts a file locally and the result is pushed to the VM only by tasks
that are explicitly marked `no_log: true`, so it never appears in Ansible's
own output.

A pre-commit hook (`.pre-commit-config.yaml`, `pre-commit install` once) and
a GitHub Action (`.github/workflows/gitleaks.yml`) both run
[gitleaks](https://github.com/gitleaks/gitleaks) against every commit and
the full history, as a safety net — this repo is public.

## Rebuilding from scratch

Everything about the VM's configuration lives in `ansible/`, driven from the
MacBook. `lima/homelab.yaml` only gives the VM its shape (CPU/RAM/disk, no
shared folders) — nothing it provisions anymore.

1. **Tools, once**: `brew install ansible sops age gitleaks pre-commit` (see
   versions below), `ansible-galaxy collection install -r
   ansible/requirements.yml` (also run automatically by every `make` target).

2. **The age key**, if this MacBook doesn't have one yet (see "Secrets"
   above) — restore it from Bitwarden rather than generating a new one, or
   every `secrets/*.sops.yaml` file becomes unreadable.

3. **Create the VM** on the Mac mini (`ssh homelab`, from a freshly pulled
   clone of this repo):

   ```bash
   limactl start --name=homelab lima/homelab.yaml
   limactl autostart enable --condition=boot homelab
   ```

4. **Remove the old Tailscale node first**, if this is a genuine rebuild and
   not a first install — otherwise the new VM registers as `homelab-vm-1`
   and every hardcoded `homelab-vm.<tailnet>.ts.net` reference (the CI
   workflow, `ansible/files/known_hosts`) breaks. In the Tailscale admin
   console: the old `homelab-vm` node → Remove.

5. **`make bootstrap`** from this repo on the MacBook. Discovers Lima's
   current SSH port on the Mac mini, restores the pinned SSH host key,
   joins Tailscale as `homelab-vm`, then runs the rest of `ansible/site.yml`
   (Docker, the `deploy` user, cloning and starting the socle). See
   `ansible/roles/` for exactly what each role does.

6. **Restore Uptime Kuma's data**: `scripts/backup-uptime-kuma restore
   <archive.tar.gz>` (see the latest archive under
   `~/homelab-backups/uptime-kuma/` on the MacBook).

7. **`make apply` a second time** — should report `changed=0`.

8. **Cloudflare side** (dashboard, unchanged by a VM rebuild): a tunnel whose
   public hostnames `albandavid.com` and `*.albandavid.com` point to
   `http://traefik:80`, a `CNAME *` to the tunnel, "Always Use HTTPS"
   enabled.

Everything else — Docker, Tailscale, the `deploy` user and its forced
command, the socle, the demos — comes back on its own. No command is ever
typed by hand on the VM itself.

## Repository layout

```
docker-compose.yml          the base layer: proxies, tunnel, Traefik, Sablier, Uptime Kuma
traefik/traefik.yml         static config: entrypoints, providers, Sablier plugin
traefik/dynamic/            file provider, mounted read-only: reusable middlewares
sablier/sablier.yml         provider, inactivity window, waiting-page strategy
examples/whoami/            the test demo, and the template for real ones
lima/homelab.yaml           VM shape only — Ansible provisions everything else
ansible/site.yml            the one playbook; roles/ has one role per concern
ansible/files/known_hosts   the VM's pinned SSH host key — same line as deploy.yml
secrets/*.sops.yaml         encrypted secrets (SOPS + age) — see secrets/README.md
scripts/homelab-deploy      the CI's forced command: all it can ever run on the VM
scripts/add-deploy-secret   wires a new demo repo's DEPLOY_SSH_KEY secret
scripts/backup-uptime-kuma  backup/restore for the Uptime Kuma volume
.github/workflows/deploy.yml  reusable build-and-deploy workflow, called by demo repos
.env.example                names of the required variables, no values
Makefile                     make bootstrap / apply / check — see `make help`
```
