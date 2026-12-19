#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="$ROOT/.monitoring/native"
RUN_DIR="$STATE_DIR/run"
LOG_DIR="$STATE_DIR/logs"
DATA_DIR="$STATE_DIR/data"
PROM_PID="$RUN_DIR/prometheus.pid"
NODE_PID="$RUN_DIR/node-exporter.pid"
GRAFANA_PID="$RUN_DIR/grafana.pid"
POSTGRES_EXPORTER_PID="$RUN_DIR/postgres-exporter.pid"

resolve_binary() {
  local override="$1"
  shift
  if [ -n "$override" ]; then
    command -v "$override" 2>/dev/null || {
      echo "Executable not found: $override" >&2
      return 1
    }
    return
  fi
  local candidate
  for candidate in "$@"; do
    if command -v "$candidate" >/dev/null 2>&1; then
      command -v "$candidate"
      return 0
    fi
  done
  return 1
}

is_running() {
  [ -f "$1" ] && kill -0 "$(cat "$1")" 2>/dev/null
}

load_monitoring_env_file() {
  local env_file="$ROOT/.env"
  local line key value

  [ -r "$env_file" ] || {
    echo "Cannot read $env_file; add DB monitoring settings there or export them in the shell." >&2
    return 1
  }

  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" == *=* ]] || continue

    key="${line%%=*}"
    key="${key//[[:space:]]/}"
    case "$key" in
      DB_MONITOR_HOST|DB_MONITOR_PORT|DB_MONITOR_DATABASE|DB_MONITOR_USER|DB_MONITOR_PASSWORD|DB_SSLMODE)
        ;;
      *)
        continue
        ;;
    esac

    # Exported process values win, including intentionally empty values.
    [[ -v "$key" ]] && continue

    value="${line#*=}"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    if [ "${#value}" -ge 2 ]; then
      if [[ "$value" == \"*\" ]]; then
        value="${value:1:${#value}-2}"
      elif [[ "$value" == \'*\' ]]; then
        value="${value:1:${#value}-2}"
      fi
    fi
    printf -v "$key" '%s' "$value"
    export "$key"
  done < "$env_file"
}

start_process() {
  local name="$1"
  local pid_file="$2"
  local log_file="$3"
  shift 3

  if is_running "$pid_file"; then
    echo "$name already running (PID $(cat "$pid_file"))"
    return 0
  fi
  rm -f "$pid_file"
  nohup "$@" >"$log_file" 2>&1 </dev/null &
  local pid=$!
  echo "$pid" >"$pid_file"
  sleep 1
  if kill -0 "$pid" 2>/dev/null; then
    echo "$name started (PID $pid); log: $log_file"
  else
    rm -f "$pid_file"
    echo "$name failed to start; inspect $log_file" >&2
    return 1
  fi
}

start_postgres_exporter() {
  local exporter_bin="$1"
  local log_file="$LOG_DIR/postgres-exporter.log"
  if is_running "$POSTGRES_EXPORTER_PID"; then
    echo "postgres_exporter already running (PID $(cat "$POSTGRES_EXPORTER_PID"))"
    return 0
  fi
  rm -f "$POSTGRES_EXPORTER_PID"
  (
    export DATA_SOURCE_URI="${DB_MONITOR_HOST}:${DB_MONITOR_PORT:-5432}/${DB_MONITOR_DATABASE:-farm360_auth}?sslmode=${DB_SSLMODE:-prefer}"
    export DATA_SOURCE_USER="$DB_MONITOR_USER"
    export DATA_SOURCE_PASS="$DB_MONITOR_PASSWORD"
    exec "$exporter_bin" --web.listen-address=127.0.0.1:9187
  ) >"$log_file" 2>&1 </dev/null &
  local pid=$!
  echo "$pid" >"$POSTGRES_EXPORTER_PID"
  sleep 1
  if kill -0 "$pid" 2>/dev/null; then
    echo "postgres_exporter started (PID $pid); log: $log_file"
  else
    rm -f "$POSTGRES_EXPORTER_PID"
    echo "postgres_exporter failed to start; inspect $log_file" >&2
    return 1
  fi
}

stop_process() {
  local name="$1"
  local pid_file="$2"
  if ! is_running "$pid_file"; then
    rm -f "$pid_file"
    echo "$name is not running"
    return 0
  fi
  local pid
  pid="$(cat "$pid_file")"
  kill -TERM "$pid"
  for _ in {1..10}; do
    if ! kill -0 "$pid" 2>/dev/null; then
      rm -f "$pid_file"
      echo "$name stopped"
      return 0
    fi
    sleep 0.5
  done
  echo "$name did not stop; inspect $LOG_DIR" >&2
  return 1
}

validate_db_monitor_env() {
  load_monitoring_env_file
  local missing=()
  [ -n "${DB_MONITOR_HOST:-}" ] || missing+=(DB_MONITOR_HOST)
  [ -n "${DB_MONITOR_USER:-}" ] || missing+=(DB_MONITOR_USER)
  [ -n "${DB_MONITOR_PASSWORD:-}" ] || missing+=(DB_MONITOR_PASSWORD)
  if [ "${#missing[@]}" -gt 0 ]; then
    echo "Missing required database monitoring settings: ${missing[*]}. Set them in Scripts/.env or export them in the shell; application DB credentials are not used." >&2
    return 1
  fi
}

start_native() {
  local prometheus_bin node_exporter_bin postgres_exporter_bin
  validate_db_monitor_env
  prometheus_bin="$(resolve_binary "${PROMETHEUS_BIN:-}" prometheus)" || {
    echo "Prometheus is not installed or not on PATH. See the native monitoring setup instructions in README.md." >&2
    return 1
  }
  node_exporter_bin="$(resolve_binary "${NODE_EXPORTER_BIN:-}" node_exporter prometheus-node-exporter)" || {
    echo "node_exporter is not installed or not on PATH. See the native monitoring setup instructions in README.md." >&2
    return 1
  }
  postgres_exporter_bin="$(resolve_binary "${POSTGRES_EXPORTER_BIN:-}" postgres_exporter prometheus-postgres-exporter)" || {
    echo "postgres_exporter is not installed or not on PATH. See the native monitoring setup instructions in README.md." >&2
    return 1
  }
  mkdir -p "$RUN_DIR" "$LOG_DIR" "$DATA_DIR/prometheus"
  start_process node_exporter "$NODE_PID" "$LOG_DIR/node-exporter.log" \
    "$node_exporter_bin" --web.listen-address=127.0.0.1:9100
  start_postgres_exporter "$postgres_exporter_bin"
  start_process Prometheus "$PROM_PID" "$LOG_DIR/prometheus.log" \
    "$prometheus_bin" \
    --config.file="$ROOT/monitoring/prometheus-native.yml" \
    --storage.tsdb.path="$DATA_DIR/prometheus" \
    --storage.tsdb.retention.time="${PROMETHEUS_RETENTION:-15d}" \
    --web.listen-address="${PROMETHEUS_LISTEN_ADDRESS:-127.0.0.1:9090}"
  echo "Prometheus: http://127.0.0.1:9090"
  echo "Host metrics: http://127.0.0.1:9100/metrics (loopback only)"
  echo "PostgreSQL exporter: http://127.0.0.1:9187/metrics (loopback only)"
}

start_grafana() {
  local grafana_bin
  grafana_bin="$(resolve_binary "${GRAFANA_SERVER_BIN:-}" grafana-server)" || {
    echo "grafana-server is not installed or not on PATH. See the native monitoring setup instructions in README.md." >&2
    return 1
  }
  if ! is_running "$PROM_PID"; then
    echo "Start Prometheus first with: ./monitoring-native.sh start" >&2
    return 1
  fi
  if [ -z "${GRAFANA_ADMIN_PASSWORD:-}" ]; then
    echo "Set GRAFANA_ADMIN_PASSWORD in the current shell before starting Grafana." >&2
    return 1
  fi
  local provisioning_dir="$STATE_DIR/provisioning"
  mkdir -p "$RUN_DIR" "$LOG_DIR" "$DATA_DIR/grafana" "$DATA_DIR/grafana-plugins" \
    "$provisioning_dir/datasources" "$provisioning_dir/dashboards"
  cp "$ROOT/monitoring/grafana/provisioning/datasources/prometheus-native.yml" \
    "$provisioning_dir/datasources/prometheus.yml"
  sed "s|/etc/grafana/provisioning/dashboards|$ROOT/monitoring/grafana/provisioning/dashboards|" \
    "$ROOT/monitoring/grafana/provisioning/dashboards/provider.yml" \
    >"$provisioning_dir/dashboards/provider.yml"
  if is_running "$GRAFANA_PID"; then
    echo "Grafana already running (PID $(cat "$GRAFANA_PID"))"
    return 0
  fi
  rm -f "$GRAFANA_PID"
  nohup env \
    GF_PATHS_DATA="$DATA_DIR/grafana" \
    GF_PATHS_LOGS="$LOG_DIR/grafana" \
    GF_PATHS_PLUGINS="$DATA_DIR/grafana-plugins" \
    GF_PATHS_PROVISIONING="$provisioning_dir" \
    GF_SERVER_HTTP_ADDR=127.0.0.1 \
    GF_SERVER_HTTP_PORT="${GRAFANA_PORT:-3000}" \
    GF_SECURITY_ADMIN_USER="${GRAFANA_ADMIN_USER:-admin}" \
    GF_SECURITY_ADMIN_PASSWORD="$GRAFANA_ADMIN_PASSWORD" \
    GF_USERS_ALLOW_SIGN_UP=false \
    GF_AUTH_ANONYMOUS_ENABLED=false \
    "$grafana_bin" --homepath="${GRAFANA_HOME:-/usr/share/grafana}" \
    >"$LOG_DIR/grafana.log" 2>&1 </dev/null &
  local pid=$!
  echo "$pid" >"$GRAFANA_PID"
  sleep 2
  if kill -0 "$pid" 2>/dev/null; then
    echo "Grafana started (PID $pid); log: $LOG_DIR/grafana.log"
    echo "Grafana: http://127.0.0.1:${GRAFANA_PORT:-3000}"
  else
    rm -f "$GRAFANA_PID"
    echo "Grafana failed to start; inspect $LOG_DIR/grafana.log" >&2
    return 1
  fi
}

status_process() {
  local name="$1"
  local pid_file="$2"
  if is_running "$pid_file"; then
    echo "$name running (PID $(cat "$pid_file"))"
  else
    echo "$name stopped"
  fi
}

case "${1:-}" in
  check-config)
    validate_db_monitor_env
    echo "Database monitoring configuration is complete; password value was not displayed."
    ;;
  start)
    start_native
    ;;
  start-grafana)
    start_grafana
    ;;
  stop)
    stop_process Grafana "$GRAFANA_PID"
    stop_process Prometheus "$PROM_PID"
    stop_process postgres_exporter "$POSTGRES_EXPORTER_PID"
    stop_process node_exporter "$NODE_PID"
    ;;
  stop-grafana)
    stop_process Grafana "$GRAFANA_PID"
    ;;
  status)
    status_process node_exporter "$NODE_PID"
    status_process postgres_exporter "$POSTGRES_EXPORTER_PID"
    status_process Prometheus "$PROM_PID"
    status_process Grafana "$GRAFANA_PID"
    ;;
  *)
    echo "Usage: $0 {check-config|start|start-grafana|stop|stop-grafana|status}" >&2
    exit 2
    ;;
esac
