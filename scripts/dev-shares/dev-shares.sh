#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/.orbstack/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="$SCRIPT_DIR/docker-compose.yml"
PROJECT_NAME="${SHAREKEEPER_COMPOSE_PROJECT:-sharekeeper-dev-shares}"

STATE_DIR="${TMPDIR:-/tmp}/sharekeeper-dev-shares"
SMB_PID_FILE="$STATE_DIR/smb-dns-sd.pid"
WEBDAV_PID_FILE="$STATE_DIR/webdav-dns-sd.pid"
SMB_LOG_FILE="$STATE_DIR/smb-dns-sd.log"
WEBDAV_LOG_FILE="$STATE_DIR/webdav-dns-sd.log"

DEV_USER="${SHAREKEEPER_DEV_USER:-alice}"
DEV_PASS="${SHAREKEEPER_DEV_PASS:-sharekeeper}"
SMB_PORT="${SHAREKEEPER_SMB_PORT:-1445}"
WEBDAV_PORT="${SHAREKEEPER_WEBDAV_PORT:-18080}"
WEBDAV_BASEURL="${SHAREKEEPER_WEBDAV_BASEURL:-/dav}"
SMB_INSTANCE="${SHAREKEEPER_SMB_INSTANCE:-ShareKeeper Dev SMB}"
WEBDAV_INSTANCE="${SHAREKEEPER_WEBDAV_INSTANCE:-ShareKeeper Dev WebDAV}"

LOCAL_HOSTNAME="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"

log() {
    printf '[dev-shares] %s\n' "$*"
}

fail() {
    printf '[dev-shares] ERROR: %s\n' "$*" >&2
    exit 1
}

compose() {
    docker compose -p "$PROJECT_NAME" -f "$COMPOSE_FILE" "$@"
}

ensure_orbstack() {
    if ! command -v docker >/dev/null 2>&1; then
        fail "docker CLI not found (checked ~/.orbstack/bin, /opt/homebrew/bin, /usr/local/bin)."
    fi

    if docker info >/dev/null 2>&1; then
        return 0
    fi

    if command -v orb >/dev/null 2>&1; then
        log "Starting OrbStack..."
        orb start >/dev/null 2>&1 || true
    elif [ -d "/Applications/OrbStack.app" ]; then
        log "Opening OrbStack.app..."
        open -ga /Applications/OrbStack.app
    else
        fail "Docker daemon is not running and OrbStack was not found."
    fi

    local attempt=0
    while ! docker info >/dev/null 2>&1; do
        attempt=$((attempt + 1))
        if [ "$attempt" -ge 30 ]; then
            fail "Timed out waiting for Docker daemon / OrbStack to become ready."
        fi
        sleep 1
    done
}

wait_for_port() {
    local host="$1"
    local port="$2"
    local label="$3"
    local attempts="${4:-60}"
    local i=0

    while ! nc -z "$host" "$port" >/dev/null 2>&1; do
        i=$((i + 1))
        if [ "$i" -ge "$attempts" ]; then
            fail "Timed out waiting for $label on $host:$port"
        fi
        sleep 1
    done
}

wait_for_webdav() {
    local attempts="${1:-60}"
    local i=0
    local code="000"

    while true; do
        code="$(curl -s -o /dev/null -w '%{http_code}' -X PROPFIND \
            "http://127.0.0.1:${WEBDAV_PORT}${WEBDAV_BASEURL}/" \
            -H 'Depth: 1' 2>/dev/null || printf '000')"
        if [ "$code" = "401" ] || [ "$code" = "207" ] || [ "$code" = "200" ]; then
            return 0
        fi
        i=$((i + 1))
        if [ "$i" -ge "$attempts" ]; then
            fail "Timed out waiting for WebDAV server on 127.0.0.1:${WEBDAV_PORT}${WEBDAV_BASEURL}/ (last HTTP code: $code)"
        fi
        sleep 1
    done
}

wait_for_smb() {
    local attempts="${1:-45}"
    local i=0

    while ! compose exec -T smb smbclient -L 127.0.0.1 -U "${DEV_USER}%${DEV_PASS}" -m SMB3 >/dev/null 2>&1; do
        i=$((i + 1))
        if [ "$i" -ge "$attempts" ]; then
            fail "Timed out waiting for Samba share listing inside container"
        fi
        sleep 1
    done
}

stop_pid_file() {
    local pid_file="$1"
    if [ ! -f "$pid_file" ]; then
        return 0
    fi

    local pid
    pid="$(cat "$pid_file" 2>/dev/null || true)"
    rm -f "$pid_file"

    if [ -n "$pid" ] && kill -0 "$pid" >/dev/null 2>&1; then
        local cmd
        cmd="$(ps -p "$pid" -o comm= 2>/dev/null || true)"
        case "$cmd" in
            *dns-sd*)
                kill "$pid" >/dev/null 2>&1 || true
                sleep 0.2
                kill -9 "$pid" >/dev/null 2>&1 || true
                ;;
        esac
    fi
}

start_bonjour_advertisers() {
    local with_smb_txt="${1:-0}"
    mkdir -p "$STATE_DIR"

    stop_pid_file "$SMB_PID_FILE"
    stop_pid_file "$WEBDAV_PID_FILE"

    if [ "$with_smb_txt" = "1" ]; then
        nohup /usr/bin/dns-sd -R "$SMB_INSTANCE" _smb._tcp local "$SMB_PORT" "path=Media" \
            </dev/null >"$SMB_LOG_FILE" 2>&1 &
    else
        nohup /usr/bin/dns-sd -R "$SMB_INSTANCE" _smb._tcp local "$SMB_PORT" \
            </dev/null >"$SMB_LOG_FILE" 2>&1 &
    fi
    local smb_pid="$!"
    disown "$smb_pid" 2>/dev/null || true
    printf '%s\n' "$smb_pid" >"$SMB_PID_FILE"

    local txt_path="${WEBDAV_BASEURL#/}"
    if [ -n "$txt_path" ]; then
        nohup /usr/bin/dns-sd -R "$WEBDAV_INSTANCE" _webdav._tcp local "$WEBDAV_PORT" "path=$txt_path" \
            </dev/null >"$WEBDAV_LOG_FILE" 2>&1 &
    else
        nohup /usr/bin/dns-sd -R "$WEBDAV_INSTANCE" _webdav._tcp local "$WEBDAV_PORT" \
            </dev/null >"$WEBDAV_LOG_FILE" 2>&1 &
    fi
    local webdav_pid="$!"
    disown "$webdav_pid" 2>/dev/null || true
    printf '%s\n' "$webdav_pid" >"$WEBDAV_PID_FILE"

    sleep 1

    kill -0 "$smb_pid" >/dev/null 2>&1 || fail "dns-sd SMB advertiser failed to stay running (see $SMB_LOG_FILE)"
    kill -0 "$webdav_pid" >/dev/null 2>&1 || fail "dns-sd WebDAV advertiser failed to stay running (see $WEBDAV_LOG_FILE)"
}

seed_sample_files() {
    compose exec -T smb sh -eu -c '
        for dir in /shares/media /shares/backups /shares/public; do
            mkdir -p "$dir"
            if [ ! -f "$dir/README.txt" ]; then
                printf "ShareKeeper dev SMB share (%s)\n" "$(basename "$dir")" >"$dir/README.txt"
            fi
        done
    ' >/dev/null

    compose exec -T webdav sh -eu -c '
        mkdir -p /data/Documents /data/Photos
        if [ ! -f /data/Documents/README.txt ]; then
            printf "ShareKeeper dev WebDAV share\n" >/data/Documents/README.txt
        fi
    ' >/dev/null
}

print_connection_info() {
    cat <<EOF

ShareKeeper Dev Shares Ready
----------------------------
Host (Bonjour): ${LOCAL_HOSTNAME}.local
Credentials:    user=${DEV_USER}  pass=${DEV_PASS}

SMB (_smb._tcp):
  Instance:     ${SMB_INSTANCE}
  Port:         ${SMB_PORT}
  Shares:       Media (rw, user), Backups (rw, user), Public (ro, guest)
  URL:          smb://${LOCAL_HOSTNAME}.local:${SMB_PORT}/Media

WebDAV (_webdav._tcp, TXT path=${WEBDAV_BASEURL#/}):
  Instance:     ${WEBDAV_INSTANCE}
  Port:         ${WEBDAV_PORT}
  Base URL:     http://${LOCAL_HOSTNAME}.local:${WEBDAV_PORT}${WEBDAV_BASEURL}/
  Alt URL:      http://127.0.0.1:${WEBDAV_PORT}${WEBDAV_BASEURL}/

Stop with:
  $0 down
EOF
}

cmd_up() {
    local with_smb_txt=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --with-smb-txt)
                with_smb_txt=1
                ;;
            *)
                fail "Unknown option for up: $1"
                ;;
        esac
        shift
    done

    ensure_orbstack
    log "Starting containers via docker compose..."
    compose up -d --remove-orphans

    wait_for_port 127.0.0.1 "$SMB_PORT" "SMB port" 60
    wait_for_smb 45
    wait_for_webdav 90
    seed_sample_files

    log "Starting macOS Bonjour (dns-sd) advertisers..."
    start_bonjour_advertisers "$with_smb_txt"
    print_connection_info
}

cmd_down() {
    local clean=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --clean)
                clean=1
                ;;
            *)
                fail "Unknown option for down: $1"
                ;;
        esac
        shift
    done

    stop_pid_file "$SMB_PID_FILE"
    stop_pid_file "$WEBDAV_PID_FILE"

    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        if [ "$clean" = "1" ]; then
            log "Stopping containers and removing volumes..."
            compose down -v --remove-orphans
        else
            log "Stopping containers..."
            compose down --remove-orphans
        fi
    else
        log "Docker daemon not running; stopped dns-sd advertisers only."
    fi

    if [ "$clean" = "1" ]; then
        rm -rf "$STATE_DIR"
    fi
}

cmd_status() {
    printf '== Docker Compose (%s) ==\n' "$PROJECT_NAME"
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        compose ps
    else
        printf 'Docker daemon not running.\n'
    fi

    printf '\n== Bonjour Advertisers ==\n'
    for pair in "SMB:$SMB_PID_FILE" "WebDAV:$WEBDAV_PID_FILE"; do
        local label="${pair%%:*}"
        local pid_file="${pair#*:}"
        if [ -f "$pid_file" ]; then
            local pid
            pid="$(cat "$pid_file" 2>/dev/null || true)"
            if [ -n "$pid" ] && kill -0 "$pid" >/dev/null 2>&1; then
                printf '%-7s running (pid %s)\n' "$label" "$pid"
            else
                printf '%-7s stale pidfile (%s)\n' "$label" "${pid:-empty}"
            fi
        else
            printf '%-7s stopped\n' "$label"
        fi
    done
}

cmd_logs() {
    ensure_orbstack
    compose logs "$@"
}

run_with_timeout() {
    local seconds="$1"
    shift
    perl -e '
        my $t = shift @ARGV;
        my $pid = fork();
        die "fork failed: $!" unless defined $pid;
        if ($pid == 0) {
            exec @ARGV or die "exec failed: $!";
        }
        local $SIG{ALRM} = sub {
            kill "TERM", $pid;
            select(undef, undef, undef, 0.2);
            kill "KILL", $pid;
        };
        alarm($t);
        waitpid($pid, 0);
        alarm(0);
    ' "$seconds" "$@"
}

assert_bonjour_browse() {
    local service_type="$1"
    local expected_name="$2"
    local out
    out="$(run_with_timeout 4 /usr/bin/dns-sd -B "$service_type" local 2>&1 || true)"
    printf '%s\n' "$out" | grep -F "$expected_name" >/dev/null || {
        printf '%s\n' "$out" >&2
        fail "Bonjour browse ($service_type) did not find instance '$expected_name'"
    }
    log "PASS: dns-sd -B $service_type found '$expected_name'"
}

assert_bonjour_resolve() {
    local instance_name="$1"
    local service_type="$2"
    local expected_port="$3"
    local expected_txt="${4:-}"
    local out
    out="$(run_with_timeout 4 /usr/bin/dns-sd -L "$instance_name" "$service_type" local 2>&1 || true)"
    printf '%s\n' "$out" | grep -E "can be reached at .*:${expected_port}\b" >/dev/null || {
        printf '%s\n' "$out" >&2
        fail "Bonjour resolve ($instance_name $service_type) did not resolve port $expected_port"
    }
    if [ -n "$expected_txt" ]; then
        printf '%s\n' "$out" | grep -F "$expected_txt" >/dev/null || {
            printf '%s\n' "$out" >&2
            fail "Bonjour resolve ($instance_name $service_type) missing TXT '$expected_txt'"
        }
    fi
    log "PASS: dns-sd -L '$instance_name' $service_type resolved port $expected_port${expected_txt:+ ($expected_txt)}"
}

cmd_test() {
    local ephemeral=0
    local up_args=()

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --ephemeral)
                ephemeral=1
                ;;
            --with-smb-txt)
                up_args+=("--with-smb-txt")
                ;;
            *)
                fail "Unknown option for test: $1"
                ;;
        esac
        shift
    done

    if [ "$ephemeral" = "1" ]; then
        trap 'cmd_down --clean' EXIT
    fi

    if [ "${#up_args[@]}" -gt 0 ]; then
        cmd_up "${up_args[@]}"
    else
        cmd_up
    fi

    log "Running smoke checks..."

    assert_bonjour_browse "_smb._tcp" "$SMB_INSTANCE"
    assert_bonjour_browse "_webdav._tcp" "$WEBDAV_INSTANCE"
    assert_bonjour_resolve "$SMB_INSTANCE" "_smb._tcp" "$SMB_PORT"
    assert_bonjour_resolve "$WEBDAV_INSTANCE" "_webdav._tcp" "$WEBDAV_PORT" "path=${WEBDAV_BASEURL#/}"

    local unauth_code
    unauth_code="$(curl -s -o /dev/null -w '%{http_code}' -X PROPFIND \
        "http://127.0.0.1:${WEBDAV_PORT}${WEBDAV_BASEURL}/" -H 'Depth: 1')"
    [ "$unauth_code" = "401" ] || fail "Expected WebDAV unauthenticated PROPFIND HTTP 401, got $unauth_code"
    log "PASS: WebDAV unauthenticated PROPFIND returned 401"

    local propfind_file="$STATE_DIR/propfind.xml"
    local auth_code
    auth_code="$(curl -s -o "$propfind_file" -w '%{http_code}' -u "${DEV_USER}:${DEV_PASS}" \
        -X PROPFIND "http://${LOCAL_HOSTNAME}.local:${WEBDAV_PORT}${WEBDAV_BASEURL}/" -H 'Depth: 1')"
    [ "$auth_code" = "207" ] || fail "Expected WebDAV authenticated PROPFIND HTTP 207 via ${LOCAL_HOSTNAME}.local, got $auth_code"
    grep -F "Documents" "$propfind_file" >/dev/null || fail "WebDAV PROPFIND missing 'Documents' collection"
    grep -F "Photos" "$propfind_file" >/dev/null || fail "WebDAV PROPFIND missing 'Photos' collection"
    log "PASS: WebDAV PROPFIND via ${LOCAL_HOSTNAME}.local:${WEBDAV_PORT}${WEBDAV_BASEURL}/ returned 207 with Documents & Photos"

    local readme_body
    readme_body="$(curl -sf -u "${DEV_USER}:${DEV_PASS}" \
        "http://${LOCAL_HOSTNAME}.local:${WEBDAV_PORT}${WEBDAV_BASEURL}/Documents/README.txt")"
    printf '%s' "$readme_body" | grep -F "ShareKeeper dev WebDAV share" >/dev/null || fail "Unexpected WebDAV README.txt content"
    log "PASS: WebDAV GET /Documents/README.txt succeeded"

    local smb_out
    smb_out="$(compose exec -T smb smbclient -L 127.0.0.1 -U "${DEV_USER}%${DEV_PASS}" -m SMB3)"
    printf '%s\n' "$smb_out" | grep -F "Media" >/dev/null || fail "SMB listing missing 'Media'"
    printf '%s\n' "$smb_out" | grep -F "Backups" >/dev/null || fail "SMB listing missing 'Backups'"
    printf '%s\n' "$smb_out" | grep -F "Public" >/dev/null || fail "SMB listing missing 'Public'"
    log "PASS: Samba inside container exports Media, Backups, Public"

    local host_smb_out
    host_smb_out="$(/usr/bin/smbutil view "//${DEV_USER}:${DEV_PASS}@${LOCAL_HOSTNAME}.local:${SMB_PORT}" 2>&1)" || {
        printf '%s\n' "$host_smb_out" >&2
        fail "macOS host smbutil view failed against //${DEV_USER}:***@${LOCAL_HOSTNAME}.local:${SMB_PORT}"
    }
    printf '%s\n' "$host_smb_out" | grep -F "Media" >/dev/null || fail "macOS smbutil view output missing 'Media'"
    printf '%s\n' "$host_smb_out" | grep -F "Backups" >/dev/null || fail "macOS smbutil view output missing 'Backups'"
    printf '%s\n' "$host_smb_out" | grep -F "Public" >/dev/null || fail "macOS smbutil view output missing 'Public'"
    log "PASS: macOS smbutil view enumerated Media, Backups, Public via ${LOCAL_HOSTNAME}.local:${SMB_PORT}"

    log "ALL SMOKE CHECKS PASSED."
}

usage() {
    cat <<EOF
Usage: $(basename "$0") <command> [options]

Commands:
  up [--with-smb-txt]          Start SMB + WebDAV containers and Bonjour advertisers
  down [--clean]               Stop Bonjour advertisers and containers (--clean removes volumes)
  status                       Show container and Bonjour advertiser status
  logs [compose-log-args...]   Show container logs
  test [--ephemeral]           Run end-to-end Bonjour, WebDAV, and SMB smoke tests

Environment overrides:
  SHAREKEEPER_DEV_USER         Default: alice
  SHAREKEEPER_DEV_PASS         Default: sharekeeper
  SHAREKEEPER_SMB_PORT         Default: 1445
  SHAREKEEPER_WEBDAV_PORT      Default: 18080
  SHAREKEEPER_WEBDAV_BASEURL   Default: /dav
  SHAREKEEPER_BIND_HOST        Default: 0.0.0.0
EOF
}

main() {
    local cmd="${1:-}"
    if [ -z "$cmd" ]; then
        usage
        exit 1
    fi
    shift

    case "$cmd" in
        up)
            cmd_up "$@"
            ;;
        down)
            cmd_down "$@"
            ;;
        status)
            cmd_status "$@"
            ;;
        logs)
            cmd_logs "$@"
            ;;
        test)
            cmd_test "$@"
            ;;
        -h|--help|help)
            usage
            ;;
        *)
            usage >&2
            fail "Unknown command: $cmd"
            ;;
    esac
}

main "$@"
