#!/usr/bin/env bash
# Run an already-installed Caddy binary natively — no Docker, downloads, or sudo.
#   ./run-caddy-native.sh
#   ./run-caddy-native.sh --status|--stop|--reload
# Public entrypoint: http://<server-ip>/   (port 80; admin portal on :8081)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CADDYFILE="$ROOT/Caddyfile"
STATE_DIR="$ROOT/.monitoring/native"
LOGS_DIR="$STATE_DIR/logs"
RUN_DIR="$STATE_DIR/run"
PID_FILE="$RUN_DIR/caddy.pid"
CADDY="${CADDY_BIN:-caddy}"

is_running() {
  [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null
}

if ! command -v "$CADDY" >/dev/null 2>&1; then
  echo "Caddy is not installed or not on PATH. Install it yourself, then retry; this script does not download binaries or use sudo."
  exit 1
fi

case "${1:-}" in
  --stop)
    if is_running; then
      kill -TERM "$(cat "$PID_FILE")"
      for _ in {1..10}; do
        is_running || break
        sleep 0.5
      done
      if is_running; then
        echo "Caddy did not stop; inspect $LOGS_DIR/caddy.log"
        exit 1
      fi
      rm -f "$PID_FILE"
      echo "Caddy stopped"
    else
      rm -f "$PID_FILE"
      echo "Caddy is not running"
    fi
    exit 0 ;;
  --reload)
    is_running || { echo "Caddy is not running"; exit 1; }
    CADDY_ADMIN=127.0.0.1:2019 "$CADDY" reload --config "$CADDYFILE" --adapter caddyfile; exit 0 ;;
  --status)
    if is_running; then
      echo "Caddy running (PID $(cat "$PID_FILE"))"
    else
      echo "Caddy is not running"
    fi
    exit 0 ;;
  "")
    ;;
  *)
    echo "Usage: $0 [--status|--stop|--reload]"
    exit 2 ;;
esac

if is_running; then
  echo "Caddy already running (PID $(cat "$PID_FILE")). Use --reload or --stop."
  exit 0
fi

mkdir -p "$RUN_DIR" "$LOGS_DIR"
CADDY_ADMIN=127.0.0.1:2019 "$CADDY" validate --config "$CADDYFILE" --adapter caddyfile
nohup env CADDY_ADMIN=127.0.0.1:2019 "$CADDY" run --config "$CADDYFILE" --adapter caddyfile >"$LOGS_DIR/caddy.log" 2>&1 </dev/null &
echo $! > "$PID_FILE"
sleep 2
if is_running; then
  echo "Caddy running (PID $(cat "$PID_FILE")); logs: $LOGS_DIR/caddy.log"
  echo "App:   http://127.0.0.1/"
  echo "Admin: http://127.0.0.1:8081/"
else
  rm -f "$PID_FILE"
  echo "Caddy failed to start — see $LOGS_DIR/caddy.log"
  exit 1
fi
