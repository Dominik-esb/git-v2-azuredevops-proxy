#!/bin/sh
# IP allowlist end-to-end test (ALLOWED_CIDRS, TRUSTED_PROXIES): clients with fixed addresses on a
# private Docker network check who gets in, that X-Forwarded-For only counts when it comes from a
# trusted proxy, and that a bad value stops the container instead of opening it up.
#
#   docker build -t git-proxy:test . && tests/access.sh git-proxy:test
set -eu

IMAGE="${1:-git-proxy:test}"
NAME="git-proxy-access-$$"
NET="${ACCESS_TEST_NET:-10.231.250}"   # first three octets of an unused /24
WORK=$(mktemp -d)
TOKEN=access-test-token
PROXY="$NET.10"

cleanup() {
    status=$?
    if [ "$status" -ne 0 ]; then
        echo "--- container logs ---"
        docker logs "$NAME" 2>&1 | tail -40 || true
    fi
    docker rm -f "$NAME" "$NAME-allowed" "$NAME-blocked" "$NAME-gateway" >/dev/null 2>&1 || true
    docker network rm "$NAME" >/dev/null 2>&1 || true
    rm -rf "$WORK"
    exit "$status"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok - $*"; }
git_() { git -c user.name=t -c user.email=t@example.com -c init.defaultBranch=main "$@"; }

# ── Fake upstream, proxy and clients ──────────────────────────────────────────
git_ init -q "$WORK/seed"
git_ -C "$WORK/seed" commit -q --allow-empty -m seed
git_ clone -q --bare "$WORK/seed" "$WORK/upstream/demo"
chmod -R a+rwX "$WORK"

docker network create --subnet "$NET.0/24" "$NAME" >/dev/null
docker run -d --name "$NAME" --network "$NAME" --ip "$PROXY" \
    -e AZURE_DEVOPS_URL=file:///upstream/demo -e AZURE_PAT=unused \
    -e GIT_PROXY_TOKEN_SCOPE=global -e GIT_PROXY_TOKEN="$TOKEN" \
    -e ALLOWED_CIDRS="$NET.20/32, 203.0.113.0/24 2001:db8::/32" \
    -e TRUSTED_PROXIES="$NET.40" \
    -v "$WORK/upstream:/upstream" "$IMAGE" >/dev/null
for client in allowed:20 blocked:30 gateway:40; do
    docker run -d --init --name "$NAME-${client%:*}" --network "$NAME" --ip "$NET.${client#*:}" \
        --entrypoint sleep "$IMAGE" 600 >/dev/null
done

# code <client> <url> [curl options]: the HTTP status that client gets.
code() {
    from="$1"; url="$2"; shift 2
    docker exec "$NAME-$from" curl -sk --noproxy '*' --max-time 10 -o /dev/null -w '%{http_code}' "$@" "$url" || true
}
expect() { # <status> <description> <client> <url> [curl options]
    want="$1"; what="$2"; shift 2
    got=$(code "$@")
    [ "$got" = "$want" ] || fail "$what: expected $want, got $got"
    pass "$what"
}
REFS="demo.git/info/refs?service=git-upload-pack"
HTTP="http://$PROXY:8080"
HTTPS="https://$PROXY:8443"

i=0
until [ "$(code allowed "$HTTP/health")" = 200 ]; do
    i=$((i + 1)); [ "$i" -ge 60 ] && fail "proxy did not become healthy"
    sleep 1
done

# ── Direct clients ────────────────────────────────────────────────────────────
expect 200 "allowed address with a token"                  allowed "$HTTP/$REFS" -u "git:$TOKEN"
expect 401 "allowed address still needs a token"           allowed "$HTTP/$REFS"
expect 200 "allowed address sees the status page"          allowed "$HTTP/"
expect 403 "blocked address with a valid token (HTTP)"     blocked "$HTTP/$REFS" -u "git:$TOKEN"
expect 403 "blocked address with a valid token (HTTPS)"    blocked "$HTTPS/$REFS" -u "git:$TOKEN"
expect 403 "blocked address cannot push"                   blocked "$HTTP/demo.git/git-receive-pack" -u "git:$TOKEN" -X POST
expect 403 "blocked address cannot see the status page"    blocked "$HTTP/"
expect 403 "blocked address cannot read status.json"       blocked "$HTTPS/status.json"
expect 200 "health check stays open to every address"      blocked "$HTTP/health"

# ── X-Forwarded-For ───────────────────────────────────────────────────────────
expect 403 "forged X-Forwarded-For from an untrusted address" blocked "$HTTP/$REFS" -u "git:$TOKEN" -H "X-Forwarded-For: 203.0.113.5"
expect 200 "allowed client behind a trusted proxy"         gateway "$HTTP/$REFS" -u "git:$TOKEN" -H "X-Forwarded-For: 203.0.113.5"
expect 200 "allowed IPv6 client behind a trusted proxy"    gateway "$HTTP/$REFS" -u "git:$TOKEN" -H "X-Forwarded-For: 2001:db8::5"
expect 403 "blocked client behind a trusted proxy"         gateway "$HTTP/$REFS" -u "git:$TOKEN" -H "X-Forwarded-For: 198.51.100.1"
expect 403 "forged entry in front of the real client"      gateway "$HTTP/$REFS" -u "git:$TOKEN" -H "X-Forwarded-For: 203.0.113.5, 198.51.100.1"
expect 403 "trusted proxy is not itself an allowed client" gateway "$HTTP/$REFS" -u "git:$TOKEN"

# ── Bad values stop the container ─────────────────────────────────────────────
rejects() { # <variable> <value> [expected message]
    out=$(docker run --rm -e "$1=$2" -e AZURE_DEVOPS_URL=file:///nonexistent -e AZURE_PAT=unused \
        "$IMAGE" timeout 20 /start.sh 2>&1) && fail "$1='$2' was accepted"
    printf '%s' "$out" | grep -q "${3:-ERROR: $1}" || fail "$1='$2': no clear error message, got: $out"
    pass "rejects $1='$2'"
}
rejects ALLOWED_CIDRS "10.0.0.0/33"
rejects ALLOWED_CIDRS "10.0.0.0/8 10.0.0.999"
rejects ALLOWED_CIDRS "office.example.com"
rejects ALLOWED_CIDRS "all"
rejects ALLOWED_CIDRS "10.0.0.0/8; allow all"
rejects ALLOWED_CIDRS " , "
rejects ALLOWED_CIDRS "1::2::3" 'invalid parameter "1::2::3"'
rejects TRUSTED_PROXIES "gateway.example.com"

echo "all access tests passed"
