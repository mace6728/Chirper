# 🐦 Chirper

A small Twitter-style microblogging app built with **Laravel 12**, deployed with **Docker, GitHub Actions and Cloudflare**. It started as a practice project; the interesting part is everything around the feed: social sign-in, bot protection, a tested authorization model, and a production pipeline with rollback and self-healing.

> Live demo: <https://sdc-cloud.me> — a practice domain registered for one year, so the link may stop working.

<p align="center">
  <img src="docs/screenshots/home-signed-in.png" alt="Signed-in home feed with the chirp form" width="720">
</p>

## Features

- **Chirps**: post, edit and delete short messages (max 255 characters). The home feed shows the latest 50.
- **Ownership rules**: only the author can edit or delete a chirp (`ChirpPolicy`), enforced on the server and covered by tests.
- **Accounts**: email + password registration and login. Login attempts are rate limited (5 per minute per email + IP).
- **Social sign-in**: Google and GitHub through Laravel Socialite. A provider account is linked to an existing user when the email matches; otherwise a new user is created.
- **Bot protection**: Cloudflare Turnstile on the login and registration forms, verified server-side (`TurnstileVerifier`).
- **Production deployment**: prebuilt Docker images, pull-based rollout on a VM, database migrations, smoke tests, TLS certificate check, one-click rollback.

## Screenshots

| Sign in | Home (signed out) |
| --- | --- |
| <img src="docs/screenshots/login.png" alt="Sign in page" width="380"> | <img src="docs/screenshots/home-guest.png" alt="Home feed for signed-out visitors" width="380"> |

## Tech stack

| Area | Choice |
| --- | --- |
| Backend | PHP 8.4, Laravel 12, Eloquent, Laravel Socialite |
| Frontend | Blade components, Tailwind CSS 4, daisyUI 5, Vite 7 |
| Database | SQLite for local development and tests, PostgreSQL 18 in production |
| Tests | Pest 4 (30 tests), Laravel Pint for code style |
| Runtime | Docker (PHP-FPM + nginx + PostgreSQL), Docker Compose |
| CI/CD | GitHub Actions, self-hosted runner, Docker Hub |
| Edge | Cloudflare (proxy, TLS, Turnstile) |

## Architecture

```
Browser ──HTTPS──▶ Cloudflare ──HTTPS (Origin CA)──▶ nginx ──FastCGI──▶ PHP-FPM (Laravel) ──▶ PostgreSQL
                   edge cert,                         TLS, static                              sessions, cache,
                   Turnstile                          assets, gzip                             chirps, users
```

- The `app` and `nginx` images are built separately from `docker/app/Dockerfile.prod` and `docker/nginx/Dockerfile.prod`. Both build the Vite assets, and the deploy script verifies that the two images contain the same build manifest.
- nginx terminates TLS with a **Cloudflare Origin CA certificate** mounted read-only from the VM. Cloudflare runs in *Full (strict)* mode. See [`docs/origin-ca.md`](docs/origin-ca.md).

## Getting started (local)

Requirements: PHP 8.2+ with the `pdo_sqlite`, `mbstring`, `intl`, `zip` and `bcmath` extensions, Composer, Node.js 22 (Vite 7 needs 20.19+ or 22.12+).

```bash
git clone https://github.com/mace6728/Chirper.git
cd Chirper
composer setup        # install dependencies, create .env, app key, database, build assets
```

Seed a few demo users and chirps (all demo users have the password `password`):

```bash
php artisan db:seed --class=ChirpSeeder
```

Start the development server (app, queue worker, log viewer and Vite):

```bash
composer dev
```

Open <http://localhost:8000> and sign in as `alice@example.com` / `password`.

### Turnstile and social sign-in

Sign in and sign up are **disabled until both Turnstile keys are set**. `.env.example` ships with Cloudflare's public testing keys, so the challenge always passes locally. For a real deployment create a Turnstile widget in the Cloudflare dashboard and replace `TURNSTILE_SITE_KEY` / `TURNSTILE_SECRET_KEY`.

Google and GitHub sign-in are optional. Create an OAuth app with each provider, set the callback URL to `http://localhost:8000/auth/{google,github}/callback`, and fill in `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`, `GITHUB_CLIENT_ID` and `GITHUB_CLIENT_SECRET`.

## Tests and code style

```bash
composer test                # Pest, in-memory SQLite, no external services
./vendor/bin/pint --test     # code style check (CI runs this too)
```

## Project structure

```
app/Http/Controllers/        ChirpController, Auth/{Login,Register,Logout,OAuthController}
app/Policies/ChirpPolicy.php only the author can update or delete a chirp
app/Services/                TurnstileVerifier (server-side Turnstile check)
resources/views/             Blade views and components (layout, chirp, social buttons)
tests/                       Pest feature and unit tests
docker/                      app and nginx images (dev and prod)
compose.yaml                 local stack (app, nginx, PostgreSQL)
compose.prod.yaml            production stack, pulled from Docker Hub
.github/workflows/           test.yaml (pull requests), deploy.yaml (main)
.github/scripts/             deploy-prod.sh, deploy-self-heal.sh
docs/                        deployment guide, Origin CA guide, screenshots
```

## CI/CD

- **Pull requests**: install dependencies, run the Pest suite, check formatting with Pint.
- **Push to `main`**: run the tests, detect which part changed (app, nginx or docs only), build and push only the images that changed, then deploy on a self-hosted runner. The deploy script starts PostgreSQL first, syncs the database role, starts the app and nginx, verifies the frontend assets, runs migrations, and finishes with an HTTP smoke test and a TLS certificate check. If the first attempt fails, a self-heal script restarts the stack and the deployment is retried once.
- **Rollback**: re-run the *Build and Deploy* workflow manually with `image_tag=<previous commit sha>`. Images built before the switch to Origin CA need an extra step; see the [deployment guide](docs/deployment-registry.md#4-rollback).

Full instructions, including the required secrets, are in [`docs/deployment-registry.md`](docs/deployment-registry.md).

## What I learned

In 2026 the site went down with Cloudflare error **526**: the 90-day Let's Encrypt certificate on the origin had expired. The VM's certbot timer did try to renew it, but every attempt failed: certbot was set up to validate through nginx on the host, while the site had moved to nginx in Docker. Nothing raised an alert either: the only check was the smoke test, which runs during deployments, and it would have accepted the plain-HTTP redirect anyway. The fix was structural rather than a one-off renewal:

- switch the origin to a **Cloudflare Origin CA certificate** (valid up to 15 years, no renewal job),
- make the deploy fail when the certificate nginx serves is missing or expired, and warn when it expires within 30 days (this runs only on deployments, so it is not continuous monitoring),
- document the setup in [`docs/origin-ca.md`](docs/origin-ca.md).

## Roadmap

Ideas for taking it further: follow other users, likes and replies, profile pages, pagination for the feed, notifications through the queue, and a health-check endpoint for uptime monitoring.

## License

The Laravel framework and this project are open-sourced software licensed under the [MIT license](https://opensource.org/licenses/MIT).
