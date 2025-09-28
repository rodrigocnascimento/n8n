# n8n Self-Hosted Stack

This repository provisions a production-ready n8n instance backed by Postgres using Docker Compose. It also includes a helper script for consistent backups and an optional runner image with ffmpeg support for media-heavy workflows.

## Project Layout
- `docker-compose.yml` – n8n + Postgres stack with sensible defaults, health checks, and secure cookie settings for reverse proxies or tunnels.
- `Dockerfile` – builds a custom `n8n` runner image that layers ffmpeg on top of `docker.n8n.io/n8nio/runner`.
- `backup-n8n.zsh` – Zsh script that performs logical Postgres dumps, copies the `.n8n` application folder, and can take a physical volume snapshot.
- `backups/` – default destination for generated backups (initial folder populated with an example timestamped backup).

## Prerequisites
- Docker Engine 24+ and the Docker Compose plugin 2+
- `zsh` (required to execute the backup script)
- A public URL or tunnel (e.g., Cloudflare Tunnel) if you plan to expose webhooks or the editor outside your LAN

## Configuration
Copy `.env.example` to `.env` and update the values to match your environment. The compose file already works without customisation, but keeping secrets in `.env` avoids editing the YAML directly and makes upgrades easier.

```bash
POSTGRES_USER=n8n
POSTGRES_PASSWORD="change-me"   # Generate a long, unique password
POSTGRES_DB=n8n
TZ=America/Belem
N8N_EDITOR_BASE_URL=https://n8n.example.com
WEBHOOK_URL=https://n8n.example.com
N8N_SECURE_COOKIE=true
N8N_SESSION_COOKIE_SAME_SITE=lax
```

**Keep the Postgres credentials in sync.** The password must match for both the `postgres` service and the `n8n` service; otherwise n8n will fail its health checks. When using special characters in `POSTGRES_PASSWORD`, quote the value in `.env` (e.g., `POSTGRES_PASSWORD="s3cure!pass"`).

By default `N8N_RUNNERS_ENABLED` is set to `true`. That flag expects at least one runner container to be online. If you are not operating runners, set `N8N_RUNNERS_ENABLED=false` or comment the variable out.

## Quick Start
1. **Pull images (or build them later):** `docker compose pull`
2. **Start the stack:** `docker compose up -d`
3. **Watch the logs:** `docker compose logs -f n8n`
4. When n8n reports `Server ready on port 5678`, open `https://n8n.example.com` (or `http://localhost:5678` if working locally) and complete the onboarding wizard.

The services expose:
- n8n editor & API on host port `5678`
- Postgres on host port `5435` (only expose this when you need direct DB access)

Persistent data lives in the named volumes `n8n_data` and `postgres_data`.

## Using the Runner Image With ffmpeg
Some nodes (AI, media processing) require ffmpeg binaries. The included `Dockerfile` extends the official runner image with ffmpeg already installed. Build it and reference it from your compose file when you add runner services:

```bash
docker build -t n8n-runner-ffmpeg:latest .
```

Example service stub to drop into `docker-compose.yml`:

```yaml
  runner:
    image: n8n-runner-ffmpeg:latest
    restart: unless-stopped
    environment:
      N8N_RUNNER_BROKER_URL: redis://redis:6379
      N8N_RUNNER_INSTANCE_TYPE: default
    depends_on:
      - n8n
```

Adjust the broker configuration to match your runner topology. If you are not deploying runners yet, skip this section and disable `N8N_RUNNERS_ENABLED`.

## Backup Strategy
Run the `backup-n8n.zsh` script to snapshot both the database and the `.n8n` application folder.

```bash
zsh ./backup-n8n.zsh            # logical DB dump + .n8n folder copy
zsh ./backup-n8n.zsh --keep 7   # keep only the last 7 days of backups
zsh ./backup-n8n.zsh --physical # add a physical postgres volume snapshot (requires brief downtime)
```

What the script does:
1. Verifies the `postgres-n8n` and `n8n` containers are running.
2. Executes `pg_dump` inside the Postgres container and compresses the output.
3. Copies `/home/node/.n8n` from the n8n container to the backup folder.
4. Optionally stops Postgres, tars the `postgres_data` volume, and restarts the container when `--physical` is supplied.
5. Writes everything into `./backups/n8n_backup_<timestamp>`.

### Restore Cheatsheet
- **n8n app data:** `docker compose cp ./backups/<dir>/n8n_app/.n8n n8n:/home/node/.n8n`
- **Postgres (logical dump):** `gunzip -c postgres_<db>_<timestamp>.sql.gz | docker exec -i postgres-n8n psql -U <user> -d <db>`
- **Postgres (physical snapshot):** restore the tarball into a fresh volume and point your compose file to it.

## Maintenance
- Update to the latest n8n/runner/Postgres images: `docker compose pull && docker compose up -d`
- Review logs periodically: `docker compose logs --tail 200 n8n`
- Rotate secrets (JWT encryption key, webhook secrets) through environment variables or n8n’s settings.
- Monitor disk usage of `n8n_data`, `postgres_data`, and `backups/` to avoid running out of space.

## Troubleshooting
- **n8n cannot reach Postgres:** confirm the password matches on both services and that the `postgres` container is healthy.
- **Port conflicts:** change host ports in `docker-compose.yml` (e.g., `5679:5678`) if something else is already bound.
- **HTTPS cookies rejected:** ensure `N8N_EDITOR_BASE_URL` and `WEBHOOK_URL` use `https://` when `N8N_SECURE_COOKIE=true` so browsers accept the secure cookies.
