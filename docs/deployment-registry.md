# Registry Image Deployment Guide

This project deploys using prebuilt Docker Hub images and a pull-based rollout on the VM.

## 1. GitHub repository secrets

Add the following repository secrets:

- `DOCKER_USERNAME`: Docker Hub username
- `DOCKER_PASSWORD`: Docker Hub access token/password
- `ENV_PRODUCTION`: Full multiline contents of production `.env.production`

This deployment flow assumes the `deploy` job runs on a self-hosted runner installed on your VM.

## 2. VM prerequisites

On the VM, ensure these are installed:

- Docker Engine + Docker Compose v2
- Git (required by `actions/checkout` on self-hosted runners)
- A Cloudflare Origin CA certificate for `sdc-cloud.me` and `*.sdc-cloud.me` installed in `/etc/ssl/chirper-origin/` (see [`origin-ca.md`](origin-ca.md))
- GitHub Actions self-hosted runner service (Linux x64 label)
- Self-hosted runner service user must have Docker access (typically in `docker` group)

Quick preflight check on VM (as runner user):

```bash
docker --version
docker compose version
id
```

If the runner user is not in the `docker` group, add it and restart runner service.

Clone the project to `~/Chirper`:

```bash
git clone <your-repo-url> ~/Chirper
cd ~/Chirper
```

Create and configure a dedicated production env file at `~/Chirper/.env.production`.
Set all required production variables directly in that file.

If you deploy via GitHub Actions, this file is generated from the `ENV_PRODUCTION` secret at runtime.

For manual local compose commands on VM, export image coordinates first:

```bash
export DOCKER_USERNAME=<your-dockerhub-username>
export IMAGE_TAG=<immutable-tag-or-sha>
```

In CI deploy runs, these two variables are injected by the workflow automatically.

Generate your app key with:

```bash
docker compose --env-file .env.production -f compose.prod.yaml run --rm app php artisan key:generate --show
```

Copy the output to `APP_KEY=` in `.env.production`.
Then update `ENV_PRODUCTION` in repository secrets with the final multiline content.

At minimum:

- `APP_ENV=production`
- `APP_DEBUG=false`
- `APP_KEY=<generated key>`
- `DB_CONNECTION=pgsql`
- `DB_HOST=pgsql`
- `DB_PORT=5432`
- `DB_DATABASE=<your-db-name>`
- `DB_USERNAME=<your-db-user>`
- `DB_PASSWORD=<your-db-password>`
- `SESSION_DRIVER=database`
- `CACHE_STORE=database`
- `APP_URL=https://sdc-cloud.me`
- `TURNSTILE_SITE_KEY=<your-turnstile-site-key>`
- `TURNSTILE_SECRET_KEY=<your-turnstile-secret-key>`

## 3. CI/CD behavior

Workflow file: `.github/workflows/deploy.yaml`

- On push to `main`:
  - Build app and nginx images using production Dockerfiles.
  - Push tags: `latest` and `${GITHUB_SHA}`.
  - Deploy `${GITHUB_SHA}` directly on self-hosted VM runner after checking out code in `GITHUB_WORKSPACE`.
  - Materialize `.env.production` from `ENV_PRODUCTION` and run Compose with `--env-file .env.production`.
  - Run `php artisan migrate --force`.
- Manual deploy (`workflow_dispatch`):
  - Deploy any tag by setting `image_tag` (for rollback/redeploy).

## 4. Rollback

In GitHub Actions, run workflow manually with:

- `image_tag=<previous_sha>`

The workflow will pull that tag and redeploy.

> **Limit:** images built before the switch to Cloudflare Origin CA (`95dbb6f` and earlier) cannot be
> rolled back to this way. Their nginx configuration reads `/etc/ssl/letsencrypt`, which
> `compose.prod.yaml` on `main` no longer mounts, so nginx would fail to start. To go back that far,
> revert the Origin CA commit on `main` and make sure the VM has a valid Let's Encrypt certificate.

## 5. Notes

- `compose.yaml` remains for local development.
- `compose.prod.yaml` is for VM deployment only.
- CI deployment writes `.env.production` from `ENV_PRODUCTION` at runtime.
- CI injects `DOCKER_USERNAME` and `IMAGE_TAG` at runtime; keep `.env.production` focused on app/database/runtime settings.
- `compose.prod.yaml` maps `80:80` and `443:443` for HTTP + HTTPS.
- The Origin CA certificate and key are mounted from VM `/etc/ssl/chirper-origin` to container `/etc/ssl/origin` (read-only). Cloudflare SSL/TLS mode must be `Full (strict)` and the DNS records must stay proxied (orange cloud).
- `deploy-prod.sh` fails the deployment if the certificate served by nginx is missing or expired, and prints a warning when it expires within 30 days.
- Development Nginx uses `docker/nginx/default.conf` (HTTP only); production image uses `docker/nginx/default.prod.conf` (TLS + redirect).
- Current setup assumes public Docker Hub repositories.
- PostgreSQL data is persisted in the `sail-pgsql` volume. If DB credentials are changed in `ENV_PRODUCTION`, deployment now syncs the database role password before app startup.
