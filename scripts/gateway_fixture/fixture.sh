#!/bin/bash
# A throwaway Hermes gateway for app tests: the installed gateway code, a fake model and a fault-injecting proxy.
# Everything runs in a sandbox that can only write to its own folder and can't read ~/.hermes or the keychain.
#
#   fixture.sh start          gateway 19333, model 19334, proxy 19335 (point the app here), proxy control 19336
#   fixture.sh crash          kill the gateway mid-run and start it again
#   fixture.sh restart        stop the gateway cleanly and start it again
#   fixture.sh stop           stop everything and delete the folder
#
# The push plugin of this checkout is installed for every agent, with a throwaway key: alerts are recorded in
# home/ios-push/notifications.sqlite and can't leave, because the sandbox only reaches this Mac.
#
# Sign in with audit-user / audit-local-only. HERMES_FIXTURE_DIR and HERMES_PAYLOAD override the locations.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
payload="${HERMES_PAYLOAD:-/Applications/Hermes Agent.app/Contents/Resources/agent-payload}"
folder="${HERMES_FIXTURE_DIR:-${TMPDIR:-/tmp}/hermes-ios-fixture}"
mkdir -p "$folder"
folder="$(cd "$folder" && pwd -P)"
home="$folder/home"
python="$(ls -d "$payload"/tools/python-3*/bin/python3 | tail -1)"
site="$(ls -d "$payload"/venv/lib/python3*/site-packages | tail -1)"
# The gateway falls back to a short socket path when its home is deep; only that one folder is opened.
socket="/private/tmp/hermes-gw-$(printf %s "$home" | shasum -a 256 | cut -c1-16)"

listener() { lsof -nP -tiTCP:"$1" -sTCP:LISTEN 2>/dev/null || true; }
# Never touch a process this script did not start.
stop_port() {
    local pid; pid="$(listener "$1")"
    [[ -n "$pid" ]] || return 0
    ps -o command= -p "$pid" | grep -qE "$2" || { echo "Port $1 belongs to another process ($pid)." >&2; exit 1; }
    kill -"$3" "$pid"
    for _ in $(seq 1 60); do kill -0 "$pid" 2>/dev/null || return 0; sleep 0.5; done
    kill -9 "$pid"
}

configure() {
    cat > "$1/config.yaml" <<Y
model: {provider: custom, default: gateway-fixture, base_url: "http://127.0.0.1:19334/v1"}
terminal: {backend: local, cwd: "$home"}
compression: {enabled: false}
approvals: {mode: manual}
updates: {check: false}
webapp: {enabled: true, host: 127.0.0.1, port: 19333, public_url: "http://hermes-fixture.test"}
dashboard: {public_url: "http://hermes-fixture.test"}
plugins: {enabled: [hermes-ios-push]}
Y
    printf 'OPENAI_API_KEY=local-fixture\nOPENAI_BASE_URL=http://127.0.0.1:19334/v1\n' > "$1/.env"
}

install_push() {
    local at
    for at in "$home" "$home"/profiles/*; do
        rm -rf "$at/plugins/hermes-ios-push"; mkdir -p "$at/plugins"
        cp -R "$here/../../server/hermes-ios-push" "$at/plugins/"
    done
    [[ ! -e "$home/ios-push/apns.json" ]] || return 0
    mkdir -p -m 700 "$home/ios-push"
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 2>/dev/null | sed '/-----/d' | tr -d '\n' > "$home/ios-push/throwaway-key"
    # Stands in for the password manager that starts the sender: run --task <name> <credential>:<field>=<ENV>... -- <command>
    cat > "$home/ios-push/runner" <<R
#!/bin/bash
while [[ "\$1" != "--" ]]; do shift; done; shift
export HERMES_APNS_KEY_ID=FIXTUREKEY HERMES_APNS_TEAM_ID=FIXTURE001 HERMES_APNS_KEY="\$(cat "$home/ios-push/throwaway-key")"
exec "\$@"
R
    chmod 700 "$home/ios-push/runner"
    printf '{"vault": {"command": "%s", "credential": "fixture", "key_id": "id", "team_id": "team", "key": "key"}}\n' "$home/ios-push/runner" > "$home/ios-push/apns.json"
}

prepare() {
    mkdir -p "$home/profiles" "$folder/user"
    configure "$home"
    printf 'HERMES_DASHBOARD_BASIC_AUTH_USERNAME=audit-user\nHERMES_DASHBOARD_BASIC_AUTH_PASSWORD=audit-local-only\nHERMES_DASHBOARD_BASIC_AUTH_SECRET=fixture-signing-secret-000000000000000\n' >> "$home/.env"
    for agent in ${HERMES_FIXTURE_AGENTS:-research studio finance inbox calendar travel reports design legal sales support growth recipes garden library archive ops}; do
        mkdir -p "$home/profiles/$agent"
        configure "$home/profiles/$agent"
        printf 'name: %s\ndescription: Fixture agent\n' "$agent" > "$home/profiles/$agent/profile.yaml"
    done
    cat > "$folder/fixture.sb" <<S
(version 1)
(allow default)
(deny file-write*)
(allow file-write* (subpath "$folder") (subpath "/dev") (subpath "$socket"))
(deny file-read* (subpath "$HOME/.hermes") (subpath "$HOME/Library/Keychains"))
(deny network-outbound)
(allow network-outbound (remote ip "localhost:*") (subpath "$folder") (subpath "$socket"))
(deny signal (target others))
S
}

gateway() {
    mkdir -p -m 700 "$socket"
    install_push
    (cd "$home" && nohup env -i PATH=/usr/bin:/bin LANG=en_US.UTF-8 HOME="$folder/user" TMPDIR="$folder/user" \
        XDG_STATE_HOME="$folder/user/state" HERMES_GATEWAY_LOCK_DIR="$folder/user/locks" HERMES_HOME="$home" PYTHONDONTWRITEBYTECODE=1 \
        HERMES_SITE="$site" PYTHONPATH="$payload/hermes-agent:$site" \
        sandbox-exec -f "$folder/fixture.sb" "$python" -P -c "import os, site, sys; sys.argv[0]='hermes'; site.addsitedir(os.environ['HERMES_SITE']); from hermes_cli.main import main; sys.exit(main())" \
        gateway run --sessions-only -v >> "$folder/gateway.log" 2>&1 &) > /dev/null 2>&1
    for _ in $(seq 1 180); do
        [[ "$(curl -s -o /dev/null -w '%{http_code}' -m 2 http://127.0.0.1:19333/api/status)" == 200 ]] && { echo "Gateway ready on 19333, app address http://127.0.0.1:19335"; return 0; }
        sleep 0.5
    done
    tail -20 "$folder/gateway.log" >&2; exit 1
}

case "${1:-}" in
start)
    for port in 19333 19334 19335 19336; do [[ -z "$(listener $port)" ]] || { echo "Port $port is in use." >&2; exit 1; }; done
    prepare
    nohup "$python" -I "$here/model.py" 19334 "$folder/model.log" > "$folder/model.out" 2>&1 &
    nohup env HERMES_FIXTURE_DIR="$folder" HERMES_PAYLOAD="$payload" PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$site" "$python" -P "$here/proxy.py" "$folder/proxy.log" > "$folder/proxy.out" 2>&1 &
    gateway ;;
crash) stop_port 19333 "gateway run --sessions-only" KILL; gateway ;;
restart) stop_port 19333 "gateway run --sessions-only" TERM; gateway ;;
stop)
    stop_port 19333 "gateway run --sessions-only" TERM
    stop_port 19334 "gateway_fixture/model.py" TERM
    stop_port 19335 "gateway_fixture/proxy.py" TERM
    rm -rf "$folder" "$socket" ;;
*) sed -n '2,12p' "$0"; exit 2 ;;
esac
