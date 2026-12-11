#!/bin/bash
# Release smoke test: runs the built server image, the bundled CLI client, the SEA client binary and the
# npm package tarball against each other on loopback. Name resolution needs no mocking (*.localhost
# resolves to loopback); a throwaway CA signs the wildcard cert the server loads as its ACME cert, so
# Let's Encrypt is never contacted. See smoke-test/CHECKLIST.md.
# Usage: bash smoke-test/run.sh [image]   (default docker.io/faulpeltz/dertunnel:latest)
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
ST="$REPO/smoke-test"
WORK="$ST/.work"
IMAGE="${1:-docker.io/faulpeltz/dertunnel:latest}"
BASE="tun.localhost"
PORT="${SMOKE_PORT:-4430}"
DNS_PORT="${SMOKE_DNS_PORT:-5300}"
ECHO_PORT="${SMOKE_ECHO_PORT:-18431}"
HARNESS_DNS_PORT="${SMOKE_HARNESS_DNS_PORT:-15353}"
CTR="dertunnel-smoke"
VERSION="$(node -p 'require(process.argv[1]).version' "$REPO/package.json")"
TGZ="$REPO/dist/faulpeltz-dertunnel-$VERSION.tgz"

failures=0
pids=()

section() { printf '\n== %s\n' "$*"; }
pass() { printf '  \e[32mPASS\e[0m %s\n' "$*"; }
fail() { printf '  \e[31mFAIL\e[0m %s\n' "$*"; failures=$((failures + 1)); }
info() { printf '  info %s\n' "$*"; }
die() { printf '\e[31m%s\e[0m\n' "$*" >&2; exit 2; }
expect() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', expected '$3')"; fi; }
retry() {
    local tries=$1; shift
    for ((i = 0; i < tries; i++)); do "$@" && return 0; sleep 0.5; done
    return 1
}
strip_ansi() { sed 's/\x1b\[[0-9;?]*[A-Za-z]//g' "$1" | tr -d '\r'; }
status() { "${CURL[@]}" -o /dev/null -w '%{http_code}' "$@" 2>/dev/null; }
cleanup() {
    podman logs "$CTR" > "$WORK/server.log" 2>&1
    for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null; done
    podman rm -f "$CTR" > /dev/null 2>&1
}

section "Preflight: v$VERSION, image $IMAGE"
for cmd in podman openssl dig curl script node getent ss; do
    command -v "$cmd" > /dev/null || die "missing command: $cmd"
done
getent hosts "service.$BASE" | grep -qE '^(127\.|::1 )' ||
    die "service.$BASE does not resolve to loopback (needs nss-myhostname or systemd-resolved)"
for f in "$REPO/dist/dertunnel-client.js" "$REPO/build/dertunnel-client-linux" "$TGZ"; do
    [ -f "$f" ] || die "missing $f: run npm run package first"
done
podman image exists "$IMAGE" || die "image $IMAGE not found: podman build --pull . -t $IMAGE"
podman container exists "$CTR" && die "container $CTR exists: podman rm -f $CTR"
for p in "$PORT" "$ECHO_PORT"; do ss -Hltn "sport = :$p" | grep -q . && die "port $p/tcp is in use"; done
for p in "$DNS_PORT" "$HARNESS_DNS_PORT"; do ss -Hlun "sport = :$p" | grep -q . && die "port $p/udp is in use"; done
pass "tools, *.localhost resolution, build outputs, image, free ports"

section "Setup: throwaway CA, wildcard cert as the server's ACME cert, admin token"
rm -rf "$WORK" && mkdir -p "$WORK/ca" "$WORK/data" "$WORK/home" "$WORK/home-sea" "$WORK/npmpkg"
trap cleanup EXIT
(
    cd "$WORK/ca" || exit 1
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout ca.key -out ca.crt \
        -days 30 -subj "/CN=dertunnel smoke CA" -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" &&
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout leaf.key -out leaf.csr \
        -subj "/CN=*.$BASE" &&
    printf 'subjectAltName=DNS:*.%s,DNS:%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' \
        "$BASE" "$BASE" > leaf.ext &&
    openssl x509 -req -in leaf.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out leaf.crt -days 60 \
        -extfile leaf.ext
) > "$WORK/ca/openssl.log" 2>&1 || die "certificate setup failed, see $WORK/ca/openssl.log"
# the server uses a valid cert from its ACME cert dir and only asks Let's Encrypt when there is none
cp "$WORK/ca/leaf.crt" "$WORK/data/acme_tunnel.crt"
cp "$WORK/ca/leaf.key" "$WORK/data/acme_tunnel.key"
ADMIN="$(head -c 24 /dev/urandom | base64 | tr -d '/+=')"
CURL=(curl -sS --max-time 20 --cacert "$WORK/ca/ca.crt")
# every node client below (CLI, SEA binary, npm package) validates the server cert against the test CA
export NODE_EXTRA_CA_CERTS="$WORK/ca/ca.crt"
pass "CA and *.$BASE cert in $WORK/ca"

section "Server image, env-only first run as in the README docker-compose example"
start_server() {
    podman run -d --name "$CTR" \
        -p "127.0.0.1:$PORT:4430" -p "[::1]:$PORT:4430" -p "127.0.0.1:$DNS_PORT:5300/udp" \
        -v "$WORK/data:/dertunnel/data" \
        -e DERTUNNEL_BASE_DOMAIN="$BASE" \
        -e DERTUNNEL_DNS_TARGET_HOST=dertunnel.localhost \
        -e DERTUNNEL_ADMIN_SECRET_TOKEN="$ADMIN" \
        -e DERTUNNEL_ACME_EMAIL=smoke@example.org \
        "$IMAGE" > /dev/null
}
server_up() { podman logs "$CTR" 2>&1 | grep -q "Startup complete"; }
server_settled() { server_up || [ "$(podman inspect -f '{{.State.Running}}' "$CTR")" = false ]; }
start_server || die "podman run failed"
retry 20 server_settled
if ! server_up && podman logs "$CTR" 2>&1 | grep -q "clients.json"; then
    info "known issue: env-only first run exits without data/clients.json, retrying with an empty one"
    cp "$ST/testdata/empty-clients.json" "$WORK/data/clients.json"
    podman start "$CTR" > /dev/null
    retry 20 server_settled
fi
server_up || { podman logs "$CTR"; die "server did not start"; }
pass "server started"
expect "server version" "$(podman logs "$CTR" 2>&1 | grep -o 'DERTUNNEL SERVER v[0-9.]*' | tail -1)" \
    "DERTUNNEL SERVER v$VERSION"
podman logs "$CTR" 2>&1 | grep -q "issued by 'CN=dertunnel smoke CA'" &&
    pass "ACME path loaded the pre-seeded cert" || fail "server did not load the pre-seeded cert"

section "DNS server (dig @127.0.0.1 -p $DNS_PORT)"
dq() { dig +tries=1 +time=2 @127.0.0.1 -p "$DNS_PORT" "$@"; }
expect "A in the zone answers a CNAME to the target" "$(dq +short "demo.$BASE" A)" "dertunnel.localhost."
expect "A with 0x20 mixed case" "$(dq +short DeMo.TuN.LocalHost A | tr '[:upper:]' '[:lower:]')" \
    "dertunnel.localhost."
expect "A at the zone apex" "$(dq +short "$BASE" A)" "dertunnel.localhost."
expect "TXT without a pending challenge: NOERROR, no answer" \
    "$(dq "_acme-challenge.$BASE" TXT | grep -oE 'status: [A-Z]+|ANSWER: [0-9]+' | tr '\n' ' ')" \
    "status: NOERROR ANSWER: 0 "
if dq example.com A | grep -q "status:"; then info "out-of-zone query answered"
else info "out-of-zone query gets no reply (current behavior)"; fi

section "Admin API and UI (https://admin.$BASE:$PORT)"
ADM="https://admin.$BASE:$PORT"
expect "no credentials: 401" "$(status "$ADM/api/info")" 401
expect "wrong admin token: 401" "$(status -u admin:wrongtoken123 "$ADM/api/info")" 401
expect "info: base domain and valid cert" "$("${CURL[@]}" -u "admin:$ADMIN" "$ADM/api/info" |
    node -p 'const j = JSON.parse(require("fs").readFileSync(0)); `${j.baseDomain} ${j.certificateInfo?.valid}`')" \
    "$BASE true"
expect "UI index.html" "$(status -u "admin:$ADMIN" "$ADM/")" 200
expect "UI bundle.js" "$(status -u "admin:$ADMIN" "$ADM/bundle.js")" 200
"${CURL[@]}" -u "admin:$ADMIN" -H 'content-type: application/json' -d '{"user":"smoke"}' \
    "$ADM/api/clients" > "$WORK/client.json"
TOKEN="$(node -p 'require(process.argv[1]).token ?? ""' "$WORK/client.json" 2>/dev/null)"
[ -n "$TOKEN" ] || die "creating a user failed: $(cat "$WORK/client.json")"
pass "created user smoke"
expect "clients lists the user" "$("${CURL[@]}" -u "admin:$ADMIN" "$ADM/api/clients")" \
    '{"clients":[{"name":"smoke","endpoints":[]}]}'
expect "reserved name api.$BASE is dropped" "$(status "https://api.$BASE:$PORT/")" 000
expect "unknown endpoint is dropped" "$(status "https://nobody.$BASE:$PORT/")" 000

section "Local echo server (127.0.0.1:$ECHO_PORT)"
node "$ST/echo-server.mjs" "$ECHO_PORT" > "$WORK/echo.log" 2>&1 &
pids+=($!)
retry 20 curl -sf -o /dev/null "http://127.0.0.1:$ECHO_PORT/" || die "echo server did not start"
pass "echo server up"

section "Bundled CLI client, configured only from a stored client config (written by conf 15)"
CONF="$WORK/home/.config/dertunnel-nodejs/config.json"
mkdir -p "$(dirname "$CONF")"
node -e 'const [tpl, out, url, token] = process.argv.slice(1); const fs = require("fs");
    fs.writeFileSync(out, fs.readFileSync(tpl, "utf8").replace("__SERVICE_URL__", url).replace("__TOKEN__", token));' \
    "$ST/testdata/client-config.json" "$CONF" "https://service.$BASE:$PORT" "$TOKEN"
env -u DERTUNNEL_TOKEN HOME="$WORK/home" XDG_CONFIG_HOME= \
    node "$REPO/dist/dertunnel-client.js" smokecli "$ECHO_PORT" > "$WORK/cli.log" 2>&1 &
pids+=($!)
cli_connected() { grep -q "Connected - public endpoint: smokecli.$BASE" "$WORK/cli.log"; }
retry 30 cli_connected && pass "connected with the stored config" || fail "CLI did not connect, see $WORK/cli.log"
expect "stored config still holds user and token" "$(node -p 'const c = require(process.argv[1]);
    `${c.configured} ${c.user} ${c.token === process.argv[2]}`' "$CONF" "$TOKEN")" "true smoke true"

section "Traffic through https://smokecli.$BASE:$PORT"
EP="https://smokecli.$BASE:$PORT"
expect "GET with a query string" "$("${CURL[@]}" "$EP/hello?x=1&y=two" |
    node -p 'const j = JSON.parse(require("fs").readFileSync(0)); `${j.method} ${j.url} ${j.host}`')" \
    "GET /hello?x=1&y=two smokecli.$BASE:$PORT"
head -c 2097152 /dev/urandom > "$WORK/body.bin"
expect "POST 2 MB, body hash matches" "$("${CURL[@]}" --data-binary "@$WORK/body.bin" \
    -H 'content-type: application/octet-stream' "$EP/upload" |
    node -p 'JSON.parse(require("fs").readFileSync(0)).bodySha256')" \
    "$(sha256sum < "$WORK/body.bin" | cut -d' ' -f1)"
expect "GET 8 MB, download hash matches" "$("${CURL[@]}" "$EP/big" | sha256sum | cut -d' ' -f1)" \
    "$(curl -s "http://127.0.0.1:$ECHO_PORT/big" | sha256sum | cut -d' ' -f1)"
expect "20 concurrent requests all 200" "$(seq 1 20 |
    xargs -P 20 -I{} "${CURL[@]}" -o /dev/null -w '%{http_code}\n' "$EP/c/{}" | sort | uniq -c | tr -s ' ')" \
    " 20 200"

section "Reconnect after a server restart"
podman restart -t 2 "$CTR" > /dev/null
tunnel_ok() { [ "$(status "$EP/after-restart")" = 200 ]; }
retry 30 tunnel_ok && pass "tunnel serves again after the restart" || fail "tunnel did not come back within 15s"

section "SEA client binary in a pty (TUI header and request inspector)"
# script without a parent terminal makes a 0x0 pty, where the TUI drops every inspected request
env HOME="$WORK/home-sea" XDG_CONFIG_HOME= DERTUNNEL_TOKEN="$TOKEN" timeout 20 script -qfec \
    "stty rows 40 cols 120; '$REPO/build/dertunnel-client-linux' -s https://service.$BASE:$PORT smoketty $ECHO_PORT" \
    "$WORK/tty.log" > /dev/null 2>&1 &
pids+=($!)
sea_connected() { strip_ansi "$WORK/tty.log" 2>/dev/null | grep -q "Connected - public endpoint: smoketty.$BASE"; }
if retry 30 sea_connected; then
    pass "SEA binary connected"
    status "https://smoketty.$BASE:$PORT/tty-get?q=1" > /dev/null
    "${CURL[@]}" -o /dev/null -H 'content-type: text/plain' -d 'hello=world' "https://smoketty.$BASE:$PORT/tty-post"
    sleep 1.5 # the TUI renders throttled
    screen="$(strip_ansi "$WORK/tty.log")"
    grep -qF "DERTUNNEL v$VERSION" <<< "$screen" && pass "TUI header shows v$VERSION" || fail "TUI header without v$VERSION"
    grep -qF "200 GET /tty-get?q=1" <<< "$screen" && pass "inspector lists the GET" || fail "inspector misses the GET, see $WORK/tty.log"
    grep -qF "200 POST /tty-post" <<< "$screen" && pass "inspector lists the POST" || fail "inspector misses the POST, see $WORK/tty.log"
else
    fail "SEA binary did not connect, see $WORK/tty.log"
fi
kill "${pids[-1]}" 2>/dev/null

section "npm package $(basename "$TGZ")"
SFW="$(command -v sfw > /dev/null && echo sfw)"
(
    cd "$WORK/npmpkg" &&
    echo '{"name": "smoke-npm", "private": true}' > package.json &&
    $SFW npm install --ignore-scripts --no-audit --no-fund "$TGZ" > npm-install.log 2>&1
) || fail "installing the tarball failed, see $WORK/npmpkg/npm-install.log"
expect "installed version" "$(node -p 'require(process.argv[1]).version' \
    "$WORK/npmpkg/node_modules/@faulpeltz/dertunnel/package.json" 2>/dev/null)" "$VERSION"
cp "$ST/npm-consumer.cjs" "$ST/types-check.ts" "$WORK/npmpkg/"
if (cd "$WORK/npmpkg" && SMOKE_PORT="$PORT" SMOKE_ECHO_PORT="$ECHO_PORT" \
    timeout 20 node npm-consumer.cjs "$WORK/client.json") > "$WORK/npm-consumer.log" 2>&1; then
    sed 's/^/    /' "$WORK/npm-consumer.log"
    pass "connectTunnel, traffic, callbacks, shutdown, exits on its own"
else
    sed 's/^/    /' "$WORK/npm-consumer.log"
    fail "npm consumer test"
fi
# .work lies inside the repo: --ignoreConfig keeps tsc away from the repo's tsconfig.json
(cd "$WORK/npmpkg" && "$REPO/node_modules/.bin/tsc" --ignoreConfig --noEmit --strict --module nodenext \
    --moduleResolution nodenext --target es2022 --typeRoots "$REPO/node_modules/@types" --types node \
    types-check.ts) > "$WORK/types-check.log" 2>&1 && pass "typings compile" || fail "typings, see $WORK/types-check.log"

section "ACME DNS-01 pieces (host harness from src/, no Let's Encrypt)"
(cd "$REPO" && node -r esbuild-register "$ST/acme-dns-check.ts" "$HARNESS_DNS_PORT") > "$WORK/acme-dns.log" 2>&1
harness=$?
sed 's/^/    /' "$WORK/acme-dns.log"
[ "$harness" = 0 ] && pass "challenge TXT answer and wildcard CSR" || fail "ACME DNS-01 harness"

section "Server log"
podman logs "$CTR" > "$WORK/server.log" 2>&1
expect "no unhandled or unexpected server errors" \
    "$(grep -cE 'UNHANDLED_ERROR|Unexpected server error|TLS server error' "$WORK/server.log")" 0
info "$(grep -c 'Client connected' "$WORK/server.log") client connects, $(grep -c 'Client disconnected' "$WORK/server.log") disconnects"

section "Result"
if [ "$failures" = 0 ]; then
    printf '\e[32mall checks passed\e[0m, logs in %s\n' "$WORK"
else
    printf '\e[31m%d check(s) failed\e[0m, logs in %s\n' "$failures" "$WORK"
fi
[ "$failures" = 0 ]
