#!/usr/bin/env bash
set -Eeuo pipefail

ACTION="${1:-}"
case "$ACTION" in start|stop|status|doctor|destroy) ;; *) echo "Usage: $0 {start|stop|status|doctor|destroy}" >&2; exit 2 ;; esac

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="$REPO_DIR/.env"
RUNTIME_DIR="$REPO_DIR/.runtime"
PID_FILE="$RUNTIME_DIR/ngrok.pid"
NGROK_LOG="$RUNTIME_DIR/ngrok.log"
NGROK_ERROR_LOG="$RUNTIME_DIR/ngrok.error.log"
GITLAB_COMPOSE="$REPO_DIR/compose.yml"
RUNNER_COMPOSE="$REPO_DIR/runner.compose.yml"
VOLUMES=(gitlab-lab-config gitlab-lab-logs gitlab-lab-data gitlab-runner-config)

info() { printf '[INFO] %s\n' "$*"; }
ok() { printf '[ OK ] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; }

[[ -f "$ENV_FILE" ]] || { fail 'Missing .env. Copy .env.example to .env first.'; exit 1; }
# shellcheck disable=SC1090
source "$ENV_FILE"
: "${GITLAB_EXTERNAL_URL:?GITLAB_EXTERNAL_URL is required in .env}"
: "${GITLAB_IMAGE:?GITLAB_IMAGE is required in .env}"
: "${RUNNER_IMAGE:?RUNNER_IMAGE is required in .env}"

compose() { docker compose --env-file "$ENV_FILE" -f "$1" "${@:2}"; }

managed_pid() { [[ -s "$PID_FILE" ]] && cat "$PID_FILE" || true; }

stop_ngrok() {
    local pid; pid="$(managed_pid)"
    [[ -n "$pid" ]] || return 0
    if kill -0 "$pid" 2>/dev/null; then
        kill -INT "$pid" 2>/dev/null || true
        for _ in {1..10}; do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
        kill "$pid" 2>/dev/null || true
        ok "Stopped managed ngrok process $pid."
    else
        info 'Managed ngrok process is already stopped.'
    fi
    rm -f "$PID_FILE"
}

ngrok_url() { curl -fsS --max-time 3 http://127.0.0.1:4040/api/tunnels 2>/dev/null | sed -n 's/.*"public_url":"\(https:[^"]*\)".*/\1/p' | head -n1; }

start_ngrok() {
    mkdir -p "$RUNTIME_DIR"
    local pid; pid="$(managed_pid)"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then info "Managed ngrok is already running with PID $pid."; return; fi
    ngrok http 80 --url "$GITLAB_EXTERNAL_URL" >"$NGROK_LOG" 2>"$NGROK_ERROR_LOG" &
    echo $! > "$PID_FILE"
    info "Started ngrok with PID $(cat "$PID_FILE")."
}

wait_ngrok() {
    local actual=''
    for _ in {1..30}; do
        actual="$(ngrok_url || true)"
        [[ -n "$actual" ]] && break
        sleep 2
    done
    [[ "$actual" == "${GITLAB_EXTERNAL_URL%/}" ]] || { fail "ngrok URL is '$actual', expected '$GITLAB_EXTERNAL_URL'."; exit 1; }
    ok "ngrok forwarding is active at $actual."
}

wait_gitlab() {
    for attempt in {1..450}; do
        curl -fsS --max-time 3 http://127.0.0.1/ >/dev/null 2>&1 && { ok 'GitLab HTTP service is responding locally.'; return; }
        (( attempt % 30 == 0 )) && info "GitLab is still initializing ($((attempt * 2 / 60)) minutes elapsed)."
        sleep 2
    done
    fail 'GitLab did not respond locally within 900 seconds (15 minutes). Check docker logs gitlab-lab if it remains unavailable.'; exit 1
}

sync_runner_url() {
    local current_line current_url update_script
    current_line="$(docker exec gitlab-runner sh -lc "grep -m1 '^[[:space:]]*url[[:space:]]*=' /etc/gitlab-runner/config.toml" 2>/dev/null || true)"
    [[ -n "$current_line" ]] || { info 'Runner config.toml is not present yet. URL sync will occur after registration.'; return; }
    current_url="$(printf '%s' "$current_line" | sed -n 's/^[[:space:]]*url[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p')"
    [[ "$current_url" == "$GITLAB_EXTERNAL_URL" ]] && { ok 'Runner URL already matches GitLab URL.'; return; }
    update_script='if [ -f /etc/gitlab-runner/config.toml ]; then sed -i -E "s#^[[:space:]]*url[[:space:]]*=.*#url = \"${NEW_RUNNER_URL}\"#" /etc/gitlab-runner/config.toml; else exit 3; fi'
    docker exec -e "NEW_RUNNER_URL=$GITLAB_EXTERNAL_URL" gitlab-runner sh -lc "$update_script" || { fail 'Could not update the Runner URL in config.toml.'; exit 1; }
    docker restart gitlab-runner >/dev/null || { fail 'Runner URL changed, but the Runner could not be restarted.'; exit 1; }
    ok "Runner URL updated to $GITLAB_EXTERNAL_URL and Runner restarted."
}

show_status() {
    printf '\nGitLab URL: %s\n' "$GITLAB_EXTERNAL_URL"
    docker ps -a --filter 'name=^gitlab-lab$' --filter 'name=^gitlab-runner$' --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}' || true
    printf '%s\n' '--- Volumes ---'
    for volume in "${VOLUMES[@]}"; do docker volume inspect "$volume" >/dev/null 2>&1 && echo "[present] $volume" || echo "[missing] $volume"; done
    local pid actual; pid="$(managed_pid)"; actual="$(ngrok_url || true)"
    [[ -n "$pid" ]] && echo "ngrok PID: $pid" || echo 'ngrok PID: not managed by this repository'
    [[ -n "$actual" ]] && echo "ngrok HTTPS: $actual" || echo 'ngrok HTTPS: unavailable'
    curl -fsS --max-time 3 http://127.0.0.1/ >/dev/null 2>&1 && echo 'GitLab local HTTP: responding' || echo 'GitLab local HTTP: unavailable'
    if docker exec gitlab-runner test -f /etc/gitlab-runner/config.toml >/dev/null 2>&1; then
        local runner_line runner_url
        runner_line="$(docker exec gitlab-runner sh -lc "grep -m1 '^[[:space:]]*url[[:space:]]*=' /etc/gitlab-runner/config.toml" 2>/dev/null || true)"
        runner_url="$(printf '%s' "$runner_line" | sed -n 's/^[[:space:]]*url[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p')"
        echo "Runner URL: ${runner_url:-unavailable}"
        [[ "$runner_url" == "$GITLAB_EXTERNAL_URL" ]] && echo 'Runner URL match: yes' || echo 'Runner URL match: no'
        echo 'Runner config: present'
    else
        echo 'Runner config: missing or Runner unavailable'
    fi
}

doctor() {
    local failed=0
    for tool in docker ngrok curl; do command -v "$tool" >/dev/null 2>&1 && ok "$tool is installed." || { fail "$tool is not installed or not on PATH."; failed=1; }; done
    if command -v docker >/dev/null 2>&1; then docker compose version >/dev/null 2>&1 && ok 'Docker Compose v2 is available.' || { fail 'Docker Compose v2 is unavailable.'; failed=1; }; fi
    if command -v ngrok >/dev/null 2>&1; then ngrok config check >/dev/null 2>&1 && ok 'ngrok configuration is valid.' || { fail 'ngrok configuration is missing or invalid.'; failed=1; }; fi
    [[ -f "$GITLAB_COMPOSE" ]] && ok 'compose.yml exists.' || { fail 'compose.yml is missing.'; failed=1; }
    [[ -f "$RUNNER_COMPOSE" ]] && ok 'runner.compose.yml exists.' || { fail 'runner.compose.yml is missing.'; failed=1; }
    docker info >/dev/null 2>&1 && ok 'Docker Engine is reachable.' || { fail 'Docker Engine is not reachable.'; failed=1; }
    for port in 80 2222; do if command -v ss >/dev/null 2>&1 && ss -ltn "sport = :$port" | grep -q LISTEN; then info "Port $port has a listener."; else ok "Port $port has no detected listener."; fi; done
    [[ -n "$(ngrok_url || true)" ]] && ok 'ngrok local API is responding.' || info 'ngrok local API is not responding.'
    [[ "$GITLAB_EXTERNAL_URL" =~ ^https://[^/]+$ ]] && ok 'GITLAB_EXTERNAL_URL has a valid HTTPS shape.' || { fail 'GITLAB_EXTERNAL_URL must be a single HTTPS URL.'; failed=1; }
    return "$failed"
}

case "$ACTION" in
    start) command -v docker >/dev/null || { fail 'Docker is not installed or not on PATH.'; exit 1; }; command -v ngrok >/dev/null || { fail 'ngrok is not installed or not on PATH.'; exit 1; }; start_ngrok; wait_ngrok; compose "$GITLAB_COMPOSE" up -d; wait_gitlab; compose "$RUNNER_COMPOSE" up -d; sync_runner_url; ok 'GitLab and Runner are started.'; show_status ;;
    stop) set +e; compose "$RUNNER_COMPOSE" down; runner_exit=$?; compose "$GITLAB_COMPOSE" down; gitlab_exit=$?; stop_ngrok; set -e; [[ $runner_exit -eq 0 && $gitlab_exit -eq 0 ]] || { fail 'One or more Compose shutdown commands failed.'; exit 1; }; ok 'Temporary stop complete. Volumes and images were preserved.' ;;
    status) show_status ;;
    doctor) doctor ;;
    destroy) read -r -p 'This removes GitLab data volumes permanently. Type DESTROY GITLAB LAB to continue: ' confirmation; [[ "$confirmation" == 'DESTROY GITLAB LAB' ]] || { warn 'Cancelled.'; exit 0; }; set +e; compose "$RUNNER_COMPOSE" down; runner_exit=$?; compose "$GITLAB_COMPOSE" down; gitlab_exit=$?; stop_ngrok; set -e; [[ $runner_exit -eq 0 && $gitlab_exit -eq 0 ]] || { fail 'One or more Compose shutdown commands failed.'; exit 1; }; for volume in "${VOLUMES[@]}"; do docker volume rm "$volume" || warn "Volume $volume was not removed."; done; read -r -p 'Remove the configured GitLab and Runner images too? (y/N): ' remove_images; if [[ "$remove_images" =~ ^[Yy]([Ee][Ss])?$ ]]; then docker image rm "$GITLAB_IMAGE" || warn "Image $GITLAB_IMAGE was retained."; docker image rm "$RUNNER_IMAGE" || warn "Image $RUNNER_IMAGE was retained."; fi; ok 'Permanent lab cleanup complete. ngrok itself was not uninstalled.' ;;
esac
