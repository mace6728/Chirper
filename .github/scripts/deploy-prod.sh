#!/usr/bin/env bash
set -euo pipefail

cd "${GITHUB_WORKSPACE:-$(pwd)}"

if ! command -v docker >/dev/null 2>&1; then
  echo "Deploy failed: docker command is not available on this runner"
  exit 1
fi

if ! docker compose version >/dev/null 2>&1; then
  echo "Deploy failed: docker compose is not available on this runner"
  exit 1
fi

if [ ! -f compose.prod.yaml ]; then
  echo "Deploy failed: compose.prod.yaml not found in ${GITHUB_WORKSPACE:-$(pwd)}"
  exit 1
fi

if [ ! -f .env.production ]; then
  echo "Deploy failed: .env.production not found in ${GITHUB_WORKSPACE:-$(pwd)}"
  exit 1
fi

: "${DOCKER_USERNAME:?Deploy failed: DOCKER_USERNAME is required}"
: "${DOCKER_PASSWORD:?Deploy failed: DOCKER_PASSWORD is required}"
: "${IMAGE_TAG:?Deploy failed: IMAGE_TAG is required}"

# Keep compose resources (containers/networks/volumes) stable across runs.
COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-chirper}"

compose_prod() {
  docker compose -p "$COMPOSE_PROJECT_NAME" --env-file .env.production -f compose.prod.yaml "$@"
}

# Ensure Compose uses workflow-provided image coordinates instead of file defaults.
export DOCKER_USERNAME IMAGE_TAG

echo "$DOCKER_PASSWORD" | docker login -u "$DOCKER_USERNAME" --password-stdin

compose_prod pull app nginx
compose_prod up -d --wait pgsql

DB_DATABASE="$(grep -E '^DB_DATABASE=' .env.production | head -n1 | cut -d'=' -f2- | tr -d '"')"
DB_USERNAME="$(grep -E '^DB_USERNAME=' .env.production | head -n1 | cut -d'=' -f2- | tr -d '"')"
DB_PASSWORD="$(grep -E '^DB_PASSWORD=' .env.production | head -n1 | cut -d'=' -f2- | tr -d '"')"

if [ -z "$DB_DATABASE" ] || [ -z "$DB_USERNAME" ] || [ -z "$DB_PASSWORD" ]; then
  echo "Deploy failed: DB_DATABASE, DB_USERNAME, or DB_PASSWORD is empty in .env.production"
  exit 1
fi

if ! printf '%s' "$DB_USERNAME" | grep -qE '^[a-zA-Z_][a-zA-Z0-9_]*$'; then
  echo "Deploy failed: DB_USERNAME '$DB_USERNAME' contains characters that are not allowed in a PostgreSQL role name"
  exit 1
fi

# Keep DB credentials in sync when pgsql data volume already exists.
# On a fresh volume POSTGRES_USER=DB_USERNAME is the superuser, so ALTER ROLE works directly.
# On a pre-existing volume that was initialised with a different superuser (e.g. 'postgres'),
# the role may be missing; fall back to the 'postgres' superuser and create it there.
DB_PASSWORD_ESCAPED="$(printf '%s' "$DB_PASSWORD" | sed "s/'/''/g")"
if ! compose_prod exec -T pgsql psql \
     -v ON_ERROR_STOP=1 \
     -U "$DB_USERNAME" \
     -d "$DB_DATABASE" \
     -c "ALTER ROLE \"$DB_USERNAME\" WITH PASSWORD '$DB_PASSWORD_ESCAPED';" \
     2>/dev/null
then
  echo "Could not connect as '$DB_USERNAME'; attempting role upsert via the 'postgres' superuser."
  compose_prod exec -T pgsql psql \
    -v ON_ERROR_STOP=1 \
    -U postgres \
    -d postgres \
    -c "DO \$\$
        BEGIN
          IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '$DB_USERNAME') THEN
            CREATE ROLE \"$DB_USERNAME\" WITH LOGIN PASSWORD '$DB_PASSWORD_ESCAPED';
            GRANT ALL PRIVILEGES ON DATABASE \"$DB_DATABASE\" TO \"$DB_USERNAME\";
          ELSE
            ALTER ROLE \"$DB_USERNAME\" WITH PASSWORD '$DB_PASSWORD_ESCAPED';
          END IF;
        END
        \$\$;"
fi

compose_prod up -d app
compose_prod up -d nginx

if ! compose_prod exec -T app sh -lc 'test -f public/build/manifest.json'; then
  echo "Deploy failed: missing Vite manifest at /var/www/html/public/build/manifest.json inside app image"
  echo "Ensure docker/app/Dockerfile.prod builds frontend assets (npm run build) before publishing the app image."
  exit 1
fi

if ! compose_prod exec -T nginx sh -lc 'test -f /var/www/html/public/build/manifest.json'; then
  echo "Deploy failed: missing Vite manifest at /var/www/html/public/build/manifest.json inside nginx image"
  echo "Ensure docker/nginx/Dockerfile.prod builds frontend assets (npm run build) before publishing the nginx image."
  exit 1
fi

APP_ASSET_PATHS="$(compose_prod exec -T app php -r '
$manifestPath = "public/build/manifest.json";
$manifest = json_decode(file_get_contents($manifestPath), true);
if (!is_array($manifest)) {
    fwrite(STDERR, "Invalid Vite manifest in app image\n");
    exit(1);
}

$entries = ["resources/css/app.css", "resources/js/app.js"];
foreach ($entries as $entry) {
    if (!isset($manifest[$entry]["file"])) {
        fwrite(STDERR, "Missing Vite entry in app manifest: {$entry}\n");
        exit(1);
    }
    echo "build/{$manifest[$entry]["file"]}\n";
}
')"

while IFS= read -r asset_path; do
  [ -z "$asset_path" ] && continue

  if ! compose_prod exec -T app sh -lc "test -f /var/www/html/public/$asset_path"; then
    echo "Deploy failed: app image is missing expected Vite asset /var/www/html/public/$asset_path"
    exit 1
  fi

  if ! compose_prod exec -T nginx sh -lc "test -f /var/www/html/public/$asset_path"; then
    echo "Deploy failed: nginx image is missing Vite asset /var/www/html/public/$asset_path"
    echo "Ensure app and nginx images are rebuilt from the same frontend source revision."
    exit 1
  fi
done <<< "$APP_ASSET_PATHS"

compose_prod exec -T app php artisan migrate:status --no-interaction
compose_prod exec -T app php artisan migrate --pretend --force --no-interaction
compose_prod exec -T app php artisan migrate --force --no-interaction

# Smoke test: verify endpoint from APP_URL and force local resolution.
# Tries HTTPS first (-k: the Cloudflare Origin CA certificate is not publicly trusted; its
# validity is checked separately below); falls back to HTTP to support both TLS termination modes.
APP_URL="$(grep -E '^APP_URL=' .env.production | head -n1 | cut -d'=' -f2- | tr -d '"')"
if [ -z "$APP_URL" ]; then
  echo "Smoke test failed: APP_URL is not set in .env.production"
  exit 1
fi

APP_HOST="$(printf '%s' "$APP_URL" | sed -E 's#^https?://([^/]+).*$#\1#')"
if [ -z "$APP_HOST" ]; then
  echo "Smoke test failed: cannot parse host from APP_URL=$APP_URL"
  exit 1
fi

echo "Smoke test target: https://$APP_HOST/"

if ! command -v curl >/dev/null 2>&1; then
  echo "Smoke test failed: curl is required on the self-hosted runner"
  exit 1
fi

attempt=1
max_attempts=10
while [ "$attempt" -le "$max_attempts" ]; do
  if curl -fsSk --connect-timeout 5 --max-time 15 --resolve "$APP_HOST:443:127.0.0.1" -o /dev/null "https://$APP_HOST/" || \
     curl -fsS --connect-timeout 5 --max-time 15 --resolve "$APP_HOST:80:127.0.0.1"  -o /dev/null "http://$APP_HOST/"; then
    echo "Smoke test passed on attempt $attempt"
    break
  fi

  if [ "$attempt" -eq "$max_attempts" ]; then
    echo "Smoke test failed after $max_attempts attempts"
    echo "--- curl diagnostics ---"
    curl -vk --connect-timeout 5 --max-time 15 --resolve "$APP_HOST:443:127.0.0.1" -o /dev/null "https://$APP_HOST/" 2>&1 || true
    curl -v --connect-timeout 5 --max-time 15 --resolve "$APP_HOST:80:127.0.0.1"  -o /dev/null "http://$APP_HOST/"  2>&1 || true
    echo "--- compose status ---"
    compose_prod ps
    compose_prod logs --tail=80 app nginx
    compose_prod exec -T app sh -lc 'tail -n 120 storage/logs/laravel.log || true'
    exit 1
  fi

  attempt=$((attempt + 1))
  sleep 3
done

# Certificate check: the smoke test above falls back to HTTP (which only returns a 301),
# so an expired or missing TLS certificate would otherwise go unnoticed until Cloudflare
# starts answering 526. Origin CA certificates are not publicly trusted, so inspect the
# certificate itself instead of relying on curl's verification.
if command -v openssl >/dev/null 2>&1; then
  CERT_PEM="$(echo | timeout 10 openssl s_client -connect 127.0.0.1:443 -servername "$APP_HOST" 2>/dev/null | openssl x509 2>/dev/null || true)"

  if [ -z "$CERT_PEM" ]; then
    echo "Certificate check failed: no TLS certificate served on 127.0.0.1:443 for $APP_HOST"
    compose_prod logs --tail=40 nginx
    exit 1
  fi

  CERT_NOT_AFTER="$(printf '%s\n' "$CERT_PEM" | openssl x509 -noout -enddate | cut -d= -f2)"

  if ! printf '%s\n' "$CERT_PEM" | openssl x509 -noout -checkend 0 >/dev/null; then
    echo "Certificate check failed: the TLS certificate for $APP_HOST expired on $CERT_NOT_AFTER"
    exit 1
  fi

  if ! printf '%s\n' "$CERT_PEM" | openssl x509 -noout -checkend $((30 * 86400)) >/dev/null; then
    echo "::warning::TLS certificate for $APP_HOST expires within 30 days ($CERT_NOT_AFTER)"
  else
    echo "Certificate check passed (valid until $CERT_NOT_AFTER)"
  fi
else
  echo "Certificate check skipped: openssl is not available on the runner"
fi

compose_prod ps
docker image prune -f
