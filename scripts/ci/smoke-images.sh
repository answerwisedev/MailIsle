#!/bin/sh
set -eu
image=${1:?Missing image name}
revision=${2:?Missing commit}
run="mailisle-ci-$(printf '%s' "$revision" | cut -c1-12)-$$"

cleanup() {
    docker rm -f "$run-web" "$run-server" >/dev/null 2>&1 || true
    docker network rm "$run" >/dev/null 2>&1 || true
}
trap cleanup EXIT HUP INT TERM

docker network create "$run" >/dev/null
docker run -d --name "$run-server" --network "$run" --network-alias mailisle-server \
    --memory 768m --cpus 0.5 --tmpfs /app/data:uid=10001,gid=10001,mode=0700 \
    "$image:server-$revision" >/dev/null

ready=false
for attempt in $(seq 1 40); do
    if docker exec "$run-server" curl --fail --silent http://127.0.0.1:8086/api/v1/system/status >/dev/null 2>&1; then
        ready=true
        break
    fi
    sleep 2
done
[ "$ready" = true ] || { echo 'Backend container did not become ready' >&2; exit 1; }
[ "$(docker inspect --format '{{.Config.User}}' "$run-server")" = '10001:10001' ]
code=$(docker exec "$run-server" curl --silent -o /dev/null -w '%{http_code}' http://127.0.0.1:8086/api/v1/accounts)
[ "$code" = 401 ] || { echo 'Backend authentication smoke failed' >&2; exit 1; }
docker exec "$run-server" test -r /app/data/credentials.key

docker run -d --name "$run-web" --network "$run" \
    -e NUXT_PUBLIC_SITE_URL=https://mailisle.com \
    -e NUXT_PUBLIC_API_BASE=https://api.mailisle.com \
    -e NUXT_API_SERVER_BASE=http://mailisle-server:8086 \
    "$image:web-$revision" >/dev/null

ready=false
for attempt in $(seq 1 20); do
    if docker exec "$run-web" curl --fail --silent http://127.0.0.1:3000/healthz >/dev/null 2>&1; then
        ready=true
        break
    fi
    sleep 1
done
[ "$ready" = true ] || { echo 'Web container did not become ready' >&2; exit 1; }
home=$(docker exec "$run-web" curl --fail --silent --show-error http://127.0.0.1:3000/)
if ! printf '%s\n' "$home" | grep -Eq '<title>[^<]*MailIsle[^<]*</title>' ||
   ! printf '%s\n' "$home" | grep -Eq '<h1([[:space:]][^>]*)?>[[:space:]]*[^[:space:]<]'; then
    echo 'Web smoke failed: missing MailIsle title or server-rendered landing heading' >&2
    exit 1
fi
echo 'Container smoke passed: non-root backend, persistent key path, protected API, and Nuxt 3 SSR Web.'
