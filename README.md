# FarmSight 360 — Platform Documentation & Setup Guide

Welcome to **FarmSight 360**, a comprehensive multi-tenant agricultural management, shared workforce directory, and service-provider marketplace platform.

FarmSight 360 uses a **Decentralized 4-Database-per-Service Architecture** where each backend microservice exclusively owns its PostgreSQL database (`farm360_auth`, `farm360_farm`, `farm360_worker`, `farm360_sp`) with zero cross-database SQL joins. Cross-service communication occurs strictly over token-authenticated internal HTTP APIs (`X-Internal-Token`), and the entire platform is exposed through a unified **Caddy Reverse Proxy** (`:80` for Farmer/SP portal, `:8081` for Super Admin portal).

---

## 🏛 Ecosystem & 4-Database Decentralized Architecture

```text
                             ┌────────────────────────────┐
                             │    Caddy Reverse Proxy     │
                             │  :80 (App)  /  :8081 (Adm) │
                             └─────────────┬──────────────┘
                                           │
               ┌───────────────────────────┼───────────────────────────┐
               │                           │                           │
               ▼                           ▼                           ▼
  ┌─────────────────────────┐ ┌─────────────────────────┐ ┌─────────────────────────┐
  │    farm360_frontend     │ │      farm360_admin      │ │ Third-Party / Webhooks  │
  │       (Port 5173)       │ │       (Port 5174)       │ │ Razorpay / UPI Gateways │
  └────────────┬────────────┘ └────────────┬────────────┘ └────────────┬────────────┘
               │                           │                           │
 ══════════════╪═══════════════════════════╪═══════════════════════════╪══════════════
               │                           │                           │
               ▼                           ▼                           ▼
┌─────────────────────────────────────────────────────────────────────────────────────┐
│                 BACKEND MICROSERVICES CLUSTER (Internal HTTP Mesh)                  │
│   (Protected via X-Internal-Token; /auth/internal/*, /farm/internal/*, /internal/*  │
│    blocked at Caddy on :80 and :8081)                                               │
├─────────────────────────────────────────────────────────────────────────────────────┤
│                                                                                     │
│  ┌────────────────┐   ┌────────────────┐   ┌────────────────┐   ┌────────────────┐  │
│  │  auth-service  │◄─►│  farm-service  │◄─►│ worker-service │   │   sp-service   │  │
│  │  (Port 4000)   │   │  (Port 4001)   │   │  (Port 4002)   │   │  (Port 4003)   │  │
│  └───────┬────────┘   └───────┬────────┘   └───────┬────────┘   └───────┬────────┘  │
│          │                    ▲                    │                    │           │
│          │                    └────────────────────┼────────────────────┘           │
│          │                       Internal HTTP Sync (X-Internal-Token)              │
└──────────┼────────────────────┬────────────────────┼────────────────────┼───────────┘
           │                    │                    │                    │
           ▼                    ▼                    ▼                    ▼
  ┌────────────────┐   ┌────────────────┐   ┌────────────────┐   ┌────────────────┐
  │ `farm360_auth` │   │ `farm360_farm` │   │`farm360_worker`│   │  `farm360_sp`  │
  │ (Postgres 5432)│   │ (Postgres 5432)│   │ (Postgres 5432)│   │ (Postgres 5432)│
  ├────────────────┤   ├────────────────┤   ├────────────────┤   ├────────────────┤
  │ • users        │   │ • farms        │   │ • workers      │   │ • sp_users     │
  │   (farms_cache)│   │ • crops        │   │   (per-farm)   │   │ • sp_services  │
  │ • refresh_     │   │ • crop_harvests│   │ • worker_      │   │ • sp_capacity  │
  │   tokens       │   │ • crop_segreg. │   │   balances     │   │ • sp_blocked_  │
  │ • password_    │   │ • crop_sales   │   │ • worker_      │   │   dates        │
  │   reset_tokens │   │ • inventory_*  │   │   wage_history │   │ • sp_bookings  │
  │                │   │ • service_     │   │ • worker_att.  │   │ • sp_invoices* │
  │                │   │   payments     │   │ • worker_txs   │   │ • sp_payments  │
  │                │   │ • dashboard_   │   │ • labor/settle │   │ • sp_refresh_  │
  │                │   │   cache        │   │   summaries    │   │   tokens       │
  │                │   │ • revocations  │   │ • revocations  │   │                │
  └────────────────┘   └────────────────┘   └────────────────┘   └────────────────┘
```

---

## 🗄️ Key Decentralized Data Design Principles

1. **4 Isolated PostgreSQL Databases**:
   - **`farm360_auth` (`auth-service :4000`)**: Owns `users` (including `default_farm_id` and `farms_cache` JSONB), `refresh_tokens`, and `password_reset_tokens`.
   - **`farm360_farm` (`farm-service :4001`)**: Owns `farms`, `crops`, `crop_harvests`, `crop_segregations`, `crop_sales`, `inventory_categories`, `inventory_items` (with trigger-maintained `avg_unit_cost`), `inventory_transactions`, `service_payments`, `farm_dashboard_cache`, and `access_revocations`.
   - **`farm360_worker` (`worker-service :4002`)**: Owns per-farm `workers` (`user_id`, `farm_id`), `worker_balances` (daily wage, role, loan & deposit balance, `settled_through`, `is_active`), `worker_wage_history`, `worker_attendance`, `worker_transactions`, `monthly_labor_summary`, `worker_settlement_summary`, `access_revocations`, and the `farm_workers` read view.
   - **`farm360_sp` (`sp-service :4003`)**: Owns `sp_users`, `sp_services`, `sp_capacity`, `sp_blocked_dates`, `sp_bookings`, `sp_invoices`, `sp_invoice_items`, `sp_invoice_events`, `sp_payments`, and `sp_refresh_tokens`.
2. **Composite `(user_id, farm_id)` Ownership**:
   - Every farm-scoped table in `farm360_farm` and `farm360_worker` stamps both `user_id` and `farm_id` via PostgreSQL triggers, enabling `O(1)` user-level queries and cascading tenant purges without cross-DB joins.
3. **Isolated Per-Farm Workforce (`009_per_farm_workers.sql`)**:
   - Each farm maintains its own private worker roster (`workers` + 1-to-1 `worker_balances`), allowing independent farmers to add the same worker without cross-tenant blocking or data exposure, while preserving effective-dated wage history and settle-and-lock payroll ledgers.

---

## 🚀 Environment Setup Guide (Standalone vs. Docker)

You can run the full FarmSight 360 stack either **natively (Standalone)** on Linux/macOS/EC2 or via **Docker Compose**.

### Option A: Standalone (Native Local / EC2) Setup

#### 1. Prerequisites
- **Node.js** v18+ or v20+ LTS & **npm** v9+
- **PostgreSQL** v14+ running on `localhost:5432`
- **Caddy** v2+ (optional, for single-origin reverse proxy on `:80` and `:8081`)

#### 2. Prepare the sibling application repositories

The application repositories (`farm360_db`, `farm360_backend`, `farm360_frontend`, and `farm360_admin`) are siblings of this `Scripts` directory. Install their Node.js dependencies in those repositories and configure their environment files before starting the application. These monitoring files do not install or change application dependencies.

For a fresh native setup, install the JavaScript dependencies from this directory:
```bash
(cd ../farm360_db && npm ci)
(cd ../farm360_backend/auth-service && npm ci)
(cd ../farm360_backend/farm-service && npm ci)
(cd ../farm360_backend/worker-service && npm ci)
(cd ../farm360_backend/sp-service && npm ci)
(cd ../farm360_frontend && npm ci)
(cd ../farm360_admin && npm ci)
```

For database setup, run the script from this directory:
```bash
../farm360_db/setup-db.sh
cd ../farm360_db && node run_migrations.js
cd ../Scripts
```

*(Optional)* If migrating from an older single-DB `farm360` installation, copy existing rows into the 4 new databases idempotently:
```bash
node ../farm360_db/migrate_legacy_data.js
```

> **Note on `setup.sh`:** `Scripts/setup.sh` automates system package installation (`apt`, `dnf`, or `pacman`), Node.js (`NODE_MAJOR=20` by default), PostgreSQL installation, `npm ci`/`npm install`, `.env` file creation from `.env.example`, and launching `start.sh` (pass `--no-start` to skip launching, or pass `start.sh` flags such as `--prod`). Note that `setup.sh` expects the `farm360_*` project folders and `start.sh` in its own directory (`ROOT`).

#### 3. Start All Services (`./start.sh`)
```bash
./start.sh                    # Checks all 4 DBs, runs migrations, starts 4 backend services + frontend + admin + Caddy
./start.sh --prod             # Use `npm start` instead of `npm run dev` for backend services
./start.sh --skip-migrations  # Skip the database migration check
./start.sh --no-caddy         # Skip starting the Caddy reverse proxy
./start.sh --restart          # Stop + start all services and Caddy
./start.sh --stop             # Stop all background services and Caddy
```

`start.sh` writes service logs to `Scripts/.logs/<service>.log` (and migration logs to `Scripts/.logs/migrations.log`) and records background PIDs in `Scripts/.logs/farm360.pids`.

#### 4. Caddy Reverse Proxy (`./run-caddy-native.sh`)

`./start.sh` starts Caddy automatically unless `--no-caddy` is passed, and `./start.sh --stop` stops it. You can also manage Caddy directly:
```bash
./run-caddy-native.sh           # Validate Caddyfile and start Caddy in the background
./run-caddy-native.sh --status  # Check whether native Caddy is running
./run-caddy-native.sh --reload  # Reload Caddyfile via 127.0.0.1:2019
./run-caddy-native.sh --stop    # Stop native Caddy
```

The native Caddy runner requires an already-installed Caddy v2 executable on `PATH` (or `CADDY_BIN`); it does not download binaries or invoke `sudo`. It stores its PID and logs under `Scripts/.monitoring/native/run/caddy.pid` and `Scripts/.monitoring/native/logs/caddy.log`. Its admin API listens on `127.0.0.1:2019`, and Caddy's `/metrics` endpoint is therefore available only to local scrapers. The public `:80` and `:8081` sites return `404` for `/metrics*` and for internal routes (`/auth/internal/*`, `/farm/internal/*`, `/internal/*`). On `:80`, `/admin/*` also returns `404` (Super Admin APIs are isolated to `:8081`). For `/farm/*` and `/workers*` / `/attendance*` / `/finance*`, requests with `Accept: *text/html*` fall through to the SPA frontend/admin, while API requests are proxied to `farm-service` (`:4001`) and `worker-service` (`:4002`). Binding the public site to port 80 may require a capability on Linux; if needed, grant it yourself with `sudo setcap cap_net_bind_service=+ep "$(command -v caddy)"` after installing Caddy.

#### 5. Native Prometheus and Grafana (no Docker)

The native collector uses local binaries and stores its data, logs, and PID files under the ignored `Scripts/.monitoring/native/` directory. It does not download software, install packages, or invoke `sudo`.

On Ubuntu/Debian, install Prometheus and node_exporter with APT, then add Grafana's official APT repository and install Grafana. These are explicit user-run commands; the Scripts helper itself does not install software:
```bash
sudo apt-get update
sudo apt-get install -y prometheus prometheus-node-exporter prometheus-postgres-exporter curl gpg
sudo install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://apt.grafana.com/gpg.key | sudo gpg --dearmor -o /etc/apt/keyrings/grafana.gpg
echo "deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main" | sudo tee /etc/apt/sources.list.d/grafana.list
sudo apt-get update
sudo apt-get install -y grafana
```

Those packages may start their own system services. Stop/disable the package-managed instances before using the Scripts-local processes and ports:
```bash
sudo systemctl disable --now prometheus.service prometheus-node-exporter.service prometheus-postgres-exporter.service grafana-server.service
```

Install Caddy v2 separately if you want the native reverse proxy and its metrics; use Caddy's official installation instructions for your Linux distribution. The runner will not fetch it.

Start the application and Caddy first, then start native Prometheus, node_exporter, and postgres_exporter:
```bash
./start.sh
./monitoring-native.sh check-config
./monitoring-native.sh start
./monitoring-native.sh status
```

If Prometheus was already running from an earlier native setup, stop and start the Scripts-managed monitoring processes once so it reads the updated scrape configuration. This stops only the monitoring processes recorded by `monitoring-native.sh`, not the application services or database:
```bash
./monitoring-native.sh stop
./monitoring-native.sh start
```

Prometheus listens on `127.0.0.1:9090`; node_exporter listens on `127.0.0.1:9100`. The native config scrapes Caddy at `127.0.0.1:2019/metrics` and the four services at `127.0.0.1:4000/metrics`, `:4001/metrics`, `:4002/metrics`, and `:4003/metrics`. Keep those listeners private; the services and Caddy must be running for their targets to be healthy. Check `http://127.0.0.1:9090/targets` and confirm each application endpoint returns Prometheus text before relying on the data.

##### PostgreSQL metrics and least-privilege login

The exporter connects to one database (by default `farm360_auth`) and reads PostgreSQL's cluster-wide database statistics, so one exporter covers the four FarmSight databases on the same PostgreSQL instance. Create its login on that instance using an existing PostgreSQL administrator; it has the built-in `pg_monitor` read-only monitoring role and `CONNECT` only to the selected exporter database. Do not grant it `SUPERUSER`, application ownership, or write privileges.

For a local PostgreSQL instance, open an admin session:
```bash
sudo -u postgres psql -d farm360_auth
```

For RDS or another remote instance, connect to the target database with its administrator account instead:
```bash
psql "host=<database-host> port=<database-port> dbname=farm360_auth user=<database-admin> sslmode=require"
```

In the interactive `psql` session, run:
```sql
CREATE ROLE farm360_monitor WITH LOGIN INHERIT;
GRANT pg_monitor TO farm360_monitor;
GRANT CONNECT ON DATABASE farm360_auth TO farm360_monitor;
```

Then set a strong password without putting it in SQL history:
```text
\password farm360_monitor
```
The exporter reads global database stats (including `datname` labels for the FarmSight databases) through `pg_monitor`; it does not need to connect to every database. If you change `DB_MONITOR_DATABASE`, grant `CONNECT` to that database instead. Set `DB_MONITOR_HOST`, `DB_MONITOR_PORT`, `DB_MONITOR_DATABASE`, `DB_MONITOR_USER`, and `DB_SSLMODE` in the shell before starting native monitoring. Enter the password without echoing or placing it in shell history:
```bash
export DB_MONITOR_HOST=127.0.0.1
export DB_MONITOR_PORT=5432
export DB_MONITOR_DATABASE=farm360_auth
export DB_MONITOR_USER=farm360_monitor
export DB_SSLMODE=prefer
read -rsp 'PostgreSQL monitor password: ' DB_MONITOR_PASSWORD
export DB_MONITOR_PASSWORD
echo
./monitoring-native.sh start
```
For RDS, set the hostname and port to the RDS endpoint and use TLS (`DB_SSLMODE=require`, or `verify-full` with the provider CA available to lib/pq). The native exporter listens only on `127.0.0.1:9187`; Prometheus scrapes it there. If `DB_MONITOR_*` / `DB_SSLMODE` variables are not exported in the shell, `monitoring-native.sh` reads only those monitoring keys from `Scripts/.env` (exported shell variables take precedence). It never writes the password to disk or prints it; the exporter keeps it in its process environment until stopped. Keep any shell variable set only while needed and clear it after stopping monitoring with `unset DB_MONITOR_PASSWORD`.

Grafana is optional. Set `GRAFANA_ADMIN_PASSWORD` in the current shell (it is not read from `.env` by `monitoring-native.sh`), then start its process; its UI binds only to loopback:
```bash
read -rsp 'Grafana admin password: ' GRAFANA_ADMIN_PASSWORD
export GRAFANA_ADMIN_PASSWORD
echo
./monitoring-native.sh start-grafana
unset GRAFANA_ADMIN_PASSWORD
```

Open Grafana at `http://127.0.0.1:3000`; the Prometheus datasource and Farm360 Operations Overview dashboard are provisioned from this directory. Stop only Grafana with `./monitoring-native.sh stop-grafana`, or stop all Scripts-managed native monitoring processes with `./monitoring-native.sh stop`. cAdvisor/container-level metrics are Docker-only; the native mode uses node_exporter for host CPU, memory, and filesystem metrics.

---

### Option B: Docker Compose Setup

Docker Compose runs the 4 backend microservices, migration runner, frontend, admin console, and Caddy reverse proxy in containers while connecting to your PostgreSQL instance (either on the host via `db-proxy` or an external RDS/Postgres host).

#### 1. Prepare Environment File
Copy `Scripts/.env.docker.example` to `Scripts/.env` (or keep your existing `Scripts/.env`; do not overwrite a populated `.env` with the example). Configure:
- **Database**: `DB_HOST`, `DB_PORT`, `DB_USER`, `DB_PASSWORD`, `AUTH_DB_NAME`, `FARM_DB_NAME`, `WORKER_DB_NAME`, `SP_DB_NAME`. In this Compose file, `db-proxy` uses host networking and listens on host port `5433` (forwarding to `127.0.0.1:5432`); use `DB_HOST=host.docker.internal` and `DB_PORT=5433` for local host PostgreSQL. For RDS use its endpoint and port `5432`, and set `DB_SSLMODE=require` (or `verify-full` with the provider CA available).
- **Secrets**: `JWT_SECRET`, `REFRESH_TOKEN_SECRET`, `SP_JWT_SECRET`, `SP_REFRESH_TOKEN_SECRET`, `INTERNAL_SERVICE_TOKEN`, `SUPER_ADMIN_SECRET`.
- **Monitoring & Postgres Exporter**: `GRAFANA_ADMIN_USER` (default `admin`), a unique `GRAFANA_ADMIN_PASSWORD`, and dedicated `DB_MONITOR_USER=farm360_monitor`, `DB_MONITOR_PASSWORD`, `DB_MONITOR_DATABASE` (default `farm360_auth`), `DB_SSLMODE` (default `prefer`). Do not reuse `DB_USER`/`DB_PASSWORD`. `DB_HOST` and `DB_PORT` are reused for the exporter connection (`host.docker.internal:host-gateway` is explicitly added to `postgres-exporter`).
- **Ports & Retention (optional)**: `PROMETHEUS_PORT` (`9090`), `GRAFANA_PORT` (`3000`), `PROMETHEUS_RETENTION` (`15d`), `PROMETHEUS_RETENTION_SIZE` (`10GB`), `CADDY_ADMIN_SUBNET` (`172.30.250.0/29`), `CADDY_ADMIN_IP` (`172.30.250.2`). If `172.30.250.0/29` conflicts with a local or Docker route, change `CADDY_ADMIN_SUBNET` and choose an unused `CADDY_ADMIN_IP` inside it.
- **App URL & Optional Integrations**: `FRONTEND_URL`, CloudWatch (`CLOUDWATCH_ENABLED`, `AWS_REGION`, `CLOUDWATCH_LOG_GROUP`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`), and SMTP (`SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASS`).

The Docker monitoring UI ports (`127.0.0.1:9090` and `127.0.0.1:3000`) bind to loopback only, while Caddy exposes `80`, `443`, and `8081`.

#### 2. Ensure the 4 Databases Exist in PostgreSQL
If using host PostgreSQL, run once on the host:
```bash
../farm360_db/setup-db.sh
```

#### 3. Build and Launch Containers
```bash
# Build images, run the one-shot 4-DB migration container, and start all services + Caddy
docker compose up -d --build

# Include monitoring services
docker compose up -d prometheus grafana node-exporter cadvisor

# View logs
docker compose logs -f

# Check container health
docker compose ps

# Stop stack
docker compose down
```

Prometheus scrapes the four service `/metrics` endpoints on the Compose network, Caddy's admin metrics endpoint on a dedicated internal network shared only with Prometheus, node_exporter, and cAdvisor. Prometheus (`127.0.0.1:9090`) and Grafana (`127.0.0.1:3000`) are host-loopback only. Caddy's unauthenticated admin API has no published host port and is not attached to its public application interface; both public Caddy sites explicitly deny `/metrics`. cAdvisor requires privileged Docker host/container visibility. Prometheus keeps 15 days by default, capped at 10 GB; set `PROMETHEUS_RETENTION`, `PROMETHEUS_RETENTION_SIZE`, `PROMETHEUS_PORT`, and `GRAFANA_PORT` in `.env` to override these defaults.

After startup, check `http://127.0.0.1:9090/targets` and ensure each application endpoint responds in Prometheus text format. The current backend service apps register their metrics middleware and `GET /metrics` handler on the existing service ports. This Scripts-only change configures collection and does not edit backend source; if a target is down, first confirm that the service is running and bound on the expected port.

PostgreSQL collection uses a dedicated `postgres-exporter` on the private Compose network with no published port. It reuses `DB_HOST`/`DB_PORT` for connectivity and uses only `DB_MONITOR_USER`/`DB_MONITOR_PASSWORD` for authentication. Apply the same `pg_monitor` role and `CONNECT` grant described in the native setup section before starting it. For the existing local host proxy, `host.docker.internal:5433` is explicitly available to the exporter via `extra_hosts`; this avoids depending on Compose DNS for the host-networked `db-proxy` service. One exporter connection provides cluster-wide `pg_stat_database` metrics labelled by database; exporter/database reachability, connection utilization, deadlocks, low cache hit ratio, and replica lag alerts are included. Replication metrics report zero on a primary and meaningful lag on a standby. The dashboard adds database connection utilization, deadlocks, cache hit ratio, and replica lag.

#### Cloud monitoring integrations

CloudWatch and Azure Monitor ingestion are not configured by these changes. A provider agent running on the same host can scrape the loopback-native endpoints (`127.0.0.1:4000-4003/metrics`, Caddy at `127.0.0.1:2019/metrics`, and postgres_exporter at `127.0.0.1:9187/metrics`) using that provider's Prometheus scrape configuration. In Compose, service and postgres_exporter metrics are only available on the private Compose network; run an authorized collector on that network or arrange private, authenticated connectivity. For RDS, the AWS/Azure managed database monitoring integrations can provide provider-native database telemetry beyond PostgreSQL exporter metrics. Do not publish backend or Caddy admin ports publicly. Configure provider credentials, destinations, retention, and alerting separately; alternatively configure a Prometheus `remote_write` destination in a controlled environment. Managed-service metrics, query insights, and provider agents are not configured here.

Prometheus alert rules cover scrape failures, elevated application/Caddy 5xx rates, host CPU/memory/disk pressure, and (in Compose) container CPU/memory. They are evaluated locally; notification delivery requires separately configuring Alertmanager or a provider integration.

---

## 🌐 Access URLs & Documentation Index

| Component | Via Caddy Proxy (Recommended) | Direct Local Port | Database | Documentation |
|---|---|---|---|---|
| **Farmer & SP Web App** (`farm360_frontend`) | `http://localhost` (`:80`) | `http://localhost:5173` | — | [farm360_frontend/README.md](../farm360_frontend/README.md) |
| **Super Admin Console** (`farm360_admin`) | `http://localhost:8081` (`:8081`) | `http://localhost:5174` | — | [farm360_admin/README.md](../farm360_admin/README.md) |
| **Backend Master Guide** (`farm360_backend`) | — | — | All 4 DBs | [farm360_backend/README.md](../farm360_backend/README.md) |
| **Auth Service** (`auth-service`) | `http://localhost/auth/*`, `/uploads/*` (`:80` & `:8081`); `/admin/*` (`:8081` only) | `http://localhost:4000` | `farm360_auth` | [farm360_backend/auth-service/README.md](../farm360_backend/auth-service/README.md) |
| **Farm Service** (`farm-service`) | `http://localhost/farm/*` (non-HTML API requests) | `http://localhost:4001` | `farm360_farm` | [farm360_backend/farm-service/README.md](../farm360_backend/farm-service/README.md) |
| **Worker Service** (`worker-service`) | `http://localhost/workers*`, `/attendance*`, `/finance*` (non-HTML API requests) | `http://localhost:4002` | `farm360_worker` | [farm360_backend/worker-service/README.md](../farm360_backend/worker-service/README.md) |
| **SP Service** (`sp-service`) | `http://localhost/api/sp/*` | `http://localhost:4003` | `farm360_sp` | [farm360_backend/sp-service/README.md](../farm360_backend/sp-service/README.md) |
| **4-Database Migrations** (`farm360_db`) | — | `localhost:5432` | All 4 DBs | [farm360_db/README.md](../farm360_db/README.md) |
| **SP Database Guide** (`farm360_db/sp`) | — | `localhost:5432` | `farm360_sp` | [farm360_db/sp/README.md](../farm360_db/sp/README.md) |
| **Centralized Docs Hub** (`docs`) | — | — | — | [docs/README.md](../docs/README.md) |
