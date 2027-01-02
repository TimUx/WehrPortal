#!/usr/bin/env bash
# Starts the production image with its real stack (PostgreSQL, Redis, worker) and checks that it works:
# health, login page, login with a link, then every page without parameters. The unit and feature tests
# never start the image, so an incompatible PHP version or a broken startup is only seen here.
#
#   docker/smoke-test.sh           build the image from this checkout and test it
#   KEEP=1 docker/smoke-test.sh    leave the stack running afterwards
set -euo pipefail
cd "$(dirname "$0")/.."

export COMPOSE_PROJECT_NAME=wehrportal-smoke
export APP_KEY="base64:$(head -c 32 /dev/urandom | base64)"
export DB_PASSWORD=smoke ADMIN_EMAILS=admin@example.com MAIL_MAILER=log APP_URL=http://localhost:8080 APP_BIND=127.0.0.1
# Deprecations go to the container log too (the app discards them by default), so the check at the end sees them
override=$(mktemp --suffix=.yml)
cat > "$override" <<'YAML'
services:
  app:
    environment:
      - LOG_DEPRECATIONS_CHANNEL=stderr
  worker:
    environment:
      - LOG_DEPRECATIONS_CHANNEL=stderr
YAML
compose=(docker compose --env-file /dev/null -f docker-compose.yml -f docker-compose.build.yml -f "$override")
jar=$(mktemp)
body=$(mktemp)

finish() {
    code=$?
    if [ "$code" -ne 0 ]; then
        "${compose[@]}" logs --tail=80 app worker || true
    fi
    [ -n "${KEEP:-}" ] || "${compose[@]}" down --volumes --remove-orphans >/dev/null 2>&1 || true
    rm -f "$jar" "$body" "$override"
    exit "$code"
}
trap finish EXIT

# get <path or URL>: prints the status; redirects are not followed
get() {
    local url=$1
    [[ $url == http* ]] || url=$APP_URL$url
    curl -s -o "$body" -w '%{http_code}' --max-time 60 -b "$jar" -c "$jar" "$url" || true
}

expect() {
    local status
    status=$(get "$2")
    if [ "$status" != "$1" ]; then
        echo "FAIL $2: $status instead of $1"
        exit 1
    fi
    echo "ok   $2 $status"
}

artisan() {
    "${compose[@]}" exec -T app php artisan "$@"
}

# Always a fresh installation (a kept stack has another APP_KEY)
"${compose[@]}" down --volumes --remove-orphans >/dev/null 2>&1 || true
"${compose[@]}" up -d --build

echo "Waiting for the app ..."
for _ in $(seq 1 90); do
    [ "$(get /up)" = 200 ] && break
    sleep 2
done
echo "PHP $("${compose[@]}" exec -T app php -r 'echo PHP_VERSION;'), $(artisan --version)"
expect 200 /up
expect 200 /anmelden
expect 302 /

# Every module on, so that their pages are checked too
artisan tinker --execute='App\Models\Module::query()->update(["is_active" => true]); Illuminate\Support\Facades\Cache::flush();' >/dev/null
link=$(artisan tinker --execute='echo "LINK=".app(App\Services\Invitation::class)->create(App\Models\User::where("email", "admin@example.com")->firstOrFail())["url"].PHP_EOL;' | sed -n 's/^LINK=//p' | tr -d '\r')
expect 200 "$link"
token=$(grep -o 'name="_token" value="[^"]*"' "$body" | head -1 | sed 's/.*value="//; s/"$//')
status=$(curl -s -o "$body" -w '%{http_code}' --max-time 60 -b "$jar" -c "$jar" --data-urlencode "_token=$token" "$link")
[ "$status" = 302 ] || { echo "FAIL login: $status"; exit 1; }
echo "ok   login"
expect 200 /
expect 200 /admin

# Pages without parameters: anything but a server error is fine here (redirects, 403 and 404 by design)
checked=0
failed=0
while read -r path; do
    status=$(get "/$path")
    checked=$((checked + 1))
    if [[ ! $status =~ ^[234] ]]; then
        echo "FAIL /$path $status"
        failed=$((failed + 1))
    fi
done < <(artisan route:list --json | python3 -c '
import json, sys
for route in json.load(sys.stdin):
    if "GET" in route["method"].split("|") and "{" not in route["uri"] and not route.get("domain"):
        print(route["uri"].lstrip("/"))
' | sort -u)
echo "$checked pages checked, $failed failed"
[ "$checked" -gt 50 ] && [ "$failed" -eq 0 ]

# The session survived, and nothing failed on the way (Laravel logs a deprecation as a warning "... on line 12")
expect 200 /
if "${compose[@]}" logs app worker 2>&1 | grep -E 'production\.(ERROR|CRITICAL|EMERGENCY)|production\.WARNING: .* on line [0-9]+|PHP (Fatal|Deprecated)|Deprecated:'; then
    echo "FAIL errors in the log"
    exit 1
fi
echo "Smoke test passed"
