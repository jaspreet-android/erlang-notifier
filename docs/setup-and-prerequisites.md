# Setup, Prerequisites & Preflight Validation

This guide covers everything required to prepare, validate, install, and run `erlang-notifier` from a fresh machine.

---

## Required Inputs Before You Start

Do **not** start configuring services until you have collected the inputs required for your chosen integration. Never guess credentials, project IDs, or device tokens.

### 1. Runtime & Build Requirements (Always Required for Source Builds)
- **Operating System**: Linux (e.g. Ubuntu 22.04/24.04) or macOS (Docker image uses `erlang:28` build + `debian:bookworm-slim` runtime).
- **Erlang/OTP**: **28 or newer** (`rebar.config` enforces `{minimum_otp_vsn, "28"}`).
- **Rebar3**: **3.22+** recommended (must support OTP 28).
- **Build & Runtime Tools**: `git`, `curl`, `python3`, `nc` / `lsof`.
- **Network & Ports**:
  - Outbound HTTPS (`443`) to `oauth2.googleapis.com` and `fcm.googleapis.com` (FCM), and `api.push.apple.com` / `api.sandbox.push.apple.com` (APNs VoIP).
  - Inbound TCP on `HTTP_PORT` (default `8080`) when `API_ENABLED=true`.
  - TCP `5432` to PostgreSQL (`TOKEN_STORE=postgres`), TCP `5672` to RabbitMQ (`AMQP_ENABLED=true`), TCP `5275` to ejabberd (`XMPP_COMPONENT_ENABLED=true`).
- **File Permissions**: On host/local runs, keep secret files (`.p8`, `service-account.json`, `.env`) `chmod 600`. In Docker (`Dockerfile` runs as `USER notifier`, UID `10001`), ensure mounted files in `./secrets` are readable by UID `10001` (e.g. `chmod 644` or `chown 10001`).

### 2. Firebase Requirements (Required for FCM Delivery)
- **Firebase Project & Project ID**: Created in [Firebase Console](https://console.firebase.google.com/) (Project Settings > General).
- **Service Account JSON (`FCM_SERVICE_ACCOUNT_JSON`)**: Generated in Firebase Console > Project Settings > Service accounts > Generate new private key. Requires `Firebase Cloud Messaging API` enabled and `cloudmessaging.messages.create` IAM permission.
- **Valid FCM Device Registration Token**: Obtained at runtime from a mobile/web client app registered to the **same** Firebase project. Without a real device token, FCM returns `404 UNREGISTERED` or `400 INVALID_ARGUMENT`.
- **Missing/Invalid Impact**: If `FCM_SERVICE_ACCOUNT_JSON` is missing or unreadable, `erlang-notifier` boots degraded (`"fcm":"not_configured"` on `/health`) and FCM deliveries return `not_configured`.

### 3. APNs Requirements (Required for `apns_voip` PushKit Delivery)
- **Apple Developer Account** with an APNs Auth Key (`.p8`).
- **Auth Key File (`APNS_AUTH_KEY_P8`)**: Downloaded once from Apple Developer > Certificates, Identifiers & Profiles > Keys.
- **Key ID (`APNS_KEY_ID`)** and **Team ID (`APNS_TEAM_ID`)**: 10-character identifiers from the Apple Developer portal.
- **Bundle ID (`APNS_TOPIC`)**: Your iOS app's bundle ID **without** `.voip` (e.g. `com.example.app`; `notifier_apns` appends `.voip` automatically).
- **Environment (`APNS_USE_SANDBOX`)**: `true` for Xcode debug builds, `false` for TestFlight/App Store.
- **VoIP Device Token**: PushKit (`PKPushRegistry`) token from an iOS device; standard APNs alert tokens fail with `400 BadDeviceToken`.
- **Missing/Invalid Impact**: Missing any of the 4 required APNs values leaves `apns_voip` as `not_configured`.

### 4. PostgreSQL Requirements (Required for `TOKEN_STORE=postgres` & MongooseIM RabbitMQ)
- **Server**: PostgreSQL 14+ (Docker Compose uses `postgres:17`).
- **Credentials**: Host, port (`5432`), database name, username, password, and `POSTGRES_SSL` (`true` outside localhost/private LAN).
- **Permissions**: Database user must have `CREATE` / `USAGE` on `public` schema so `notifier_migrate` can apply `priv/migrations/001_device_tokens.sql` under a transaction-scoped advisory lock on boot.
- **Missing/Invalid Impact**: If `TOKEN_STORE=postgres` and PostgreSQL is unreachable or credentials fail, `erlang-notifier` **crashes on boot** (`migrations_failed`).

### 5. RabbitMQ Requirements (Required for `AMQP_ENABLED=true`)
- **Server**: RabbitMQ 3.12+ (Docker Compose uses `rabbitmq:4-management`).
- **Credentials**: Host, port (`5672`), username, password, virtual host (`/`). Note: RabbitMQ's built-in `guest` user is restricted to `localhost` by default.
- **Permissions**: Configure/write/read permissions (`".*" ".*" ".*"`) on the target vhost when `AMQP_DECLARE=true`.
- **Missing/Invalid Impact**: If RabbitMQ is down at boot, `erlang-notifier` still starts and `notifier_amqp_conn` retries with exponential backoff (`/health` shows `"amqp":"disconnected"`).

### 6. XMPP Server Requirements (Assumed Already Installed & Functioning)
- **MongooseIM 6.6.0** (5.1.0 manually verified; 6.6.0 configured): Stock server with `mod_push_service_mongoosepush` (HTTP) or `mod_event_pusher_rabbit` (RabbitMQ), XMPP domain, client accounts, and admin/SSH access to merge `mongooseim.toml`.
- **ejabberd**: Server with `ejabberd_service` external component listener (`5275`), `mod_push`, component domain, and shared secret.

---

## Fresh Installation (macOS & Ubuntu)

### macOS (Homebrew)
```bash
brew update
brew install erlang rebar3 git curl python3
# Optional, depending on integration:
brew install postgresql@17 rabbitmq

# Start PostgreSQL and/or RabbitMQ if installed:
brew services start postgresql@17
brew services start rabbitmq
```

### Ubuntu (22.04 / 24.04)
```bash
sudo apt-get update
sudo apt-get install -y git curl python3 netcat-openbsd lsof build-essential autoconf libssl-dev libncurses-dev

# Install Erlang/OTP 28+ (e.g. via asdf, kerl, or Erlang Solutions repository) and rebar3:
# Verify OTP version is 28+ before proceeding:
erl -eval 'io:format("~s~n", [erlang:system_info(otp_release)]), halt().' -noshell
rebar3 version

# Optional, depending on integration:
sudo apt-get install -y postgresql rabbitmq-server
sudo systemctl enable --now postgresql rabbitmq-server
```

---

## Database & RabbitMQ Setup (One-Time)

### PostgreSQL Database, User & Permissions
Replace `<DB_PASSWORD>` with a strong password (use `notifier` only for local sample setups):
```bash
# On macOS (uses current user as superuser) or Ubuntu (sudo -u postgres):
psql -U postgres -c "CREATE USER notifier WITH PASSWORD '<DB_PASSWORD>';"
psql -U postgres -c "CREATE DATABASE notifier OWNER notifier;"
psql -U postgres -d notifier -c "GRANT ALL PRIVILEGES ON DATABASE notifier TO notifier;"
psql -U postgres -d notifier -c "GRANT USAGE, CREATE ON SCHEMA public TO notifier;"
```
Verify connectivity:
```bash
PGPASSWORD='<DB_PASSWORD>' psql -h localhost -p 5432 -U notifier -d notifier -c 'SELECT 1;'
```
On first boot with `TOKEN_STORE=postgres`, `notifier_migrate` automatically creates the `device_tokens` table and indexes.

### RabbitMQ User, Vhost & Permissions
For remote connections (non-`localhost`), create a dedicated user because `guest` is restricted to `localhost`:
```bash
rabbitmqctl add_user notifier '<RMQ_PASSWORD>'
rabbitmqctl set_permissions -p / notifier ".*" ".*" ".*"
# Verify listeners and user:
rabbitmq-diagnostics listeners
rabbitmqctl list_users
```
Verify TCP reachability from any remote host:
```bash
nc -vz -w 5 <AMQP_HOST> 5672
```

---

## Preflight Validation Commands

1. **Erlang/OTP (28+) & Rebar3**:
   ```bash
   erl -eval 'io:format("~s~n", [erlang:system_info(otp_release)]), halt().' -noshell
   rebar3 version && rebar3 compile
   ```
2. **Firebase Service Account JSON**:
   ```bash
   python3 -c 'import json, os; d=json.load(open(os.environ.get("FCM_SERVICE_ACCOUNT_JSON", "secrets/service-account.json"))); assert d.get("type")=="service_account" and "private_key" in d and "client_email" in d; print("OK project_id=" + d["project_id"])'
   ```
3. **APNs `.p8` Key (If Using `apns_voip`)**:
   ```bash
   test -r "${APNS_AUTH_KEY_P8:-secrets/AuthKey.p8}" && head -n 1 "${APNS_AUTH_KEY_P8:-secrets/AuthKey.p8}"
   # Expect: -----BEGIN PRIVATE KEY-----
   ```
4. **Port Availability**:
   ```bash
   lsof -i :${HTTP_PORT:-8080} -sTCP:LISTEN
   ```

---

## Installation & Startup Paths

### Path 1: Local Source Build (Direct FCM, Stateless)
```bash
git clone https://github.com/jaspreet-android/erlang-notifier.git && cd erlang-notifier
rebar3 compile
mkdir -p secrets
# Place Firebase service account JSON at secrets/service-account.json (chmod 600)
export API_ENABLED=true
export HTTP_PORT=8080
export TOKEN_STORE=none
export FCM_SERVICE_ACCOUNT_JSON="$PWD/secrets/service-account.json"
export FCM_PROJECT_ID="$(python3 -c 'import json; print(json.load(open("secrets/service-account.json"))["project_id"])')"
rebar3 shell
```
Verify health: `curl -i http://localhost:8080/health` (expect `200 OK` with `"fcm":"configured"`).

### Path 2: Docker Compose (`Dockerfile` + `docker-compose.yml`)
`docker-compose.yml` runs `notifier` (built from `erlang:28` + `debian:trixie-slim` as UID `10001`), `postgres:17` (`5432:5432`, `notifier`/`notifier`/`notifier`), and `rabbitmq:4-management` (`5672:5672`, `15672:15672`). It overrides `TOKEN_STORE=postgres`, `POSTGRES_HOST=postgres`, `AMQP_ENABLED=true`, and `AMQP_HOST=rabbitmq`, and mounts `./secrets:/run/secrets:ro`.

1. Check Docker availability:
   ```bash
   docker --version && docker compose version
   ```
2. Prepare credentials and `.env`:
   ```bash
   test -f .env && echo "WARNING: .env already exists; back it up first!" || cp .env.example .env
   mkdir -p secrets
   # Place service-account.json (and optional AuthKey.p8) in ./secrets/
   # Ensure UID 10001 inside the container can read mounted secrets:
   chmod 644 secrets/service-account.json
   ```
3. In `.env`, set container paths:
   ```dotenv
   API_KEY=replace-with-strong-random-key
   FCM_SERVICE_ACCOUNT_JSON=/run/secrets/service-account.json
   FCM_PROJECT_ID=your-firebase-project-id
   ```
4. Start the full stack, or start only PostgreSQL and RabbitMQ when running `erlang-notifier` locally:
   ```bash
   # Full stack (notifier + postgres + rabbitmq)
   docker compose up --build -d

   # Or only PostgreSQL and RabbitMQ (when running notifier via rebar3 shell)
   docker compose up -d postgres rabbitmq
   ```
5. Check running containers, logs, and health:
   ```bash
   docker compose ps
   docker compose logs -f notifier
   curl -i http://localhost:8080/health
   ```
6. Stop services safely without deleting persistent data (do not pass `-v`):
   ```bash
   docker compose down
   ```

### Path 3: Embedding in an OTP App (`examples/otp_app`)
`examples/otp_app/rebar.config` declares `{erlang_notifier, "0.3.0"}` (not yet published on Hex) and defaults `http_port` to `8081` so it does not collide with a standalone gateway on `8080`. Follow [examples/otp_app/README.md](../examples/otp_app/README.md) for the complete `_checkouts/erlang_notifier` symlink and `sys.config` setup.

### Path 4: Production Release Build
```bash
rebar3 as prod release
set -a; source .env; set +a
_build/prod/rel/erlang_notifier/bin/erlang_notifier foreground
```

---

## One-Time Setup vs Routine Startup

### One-Time Setup (Perform Once)
- Install Erlang/OTP 28+, Rebar3, and (if used) PostgreSQL / RabbitMQ.
- Create Firebase service account JSON (and/or Apple `.p8` key).
- Create PostgreSQL database/user/permissions and RabbitMQ user/vhost/permissions.
- Save your environment configuration (e.g. `.env` with `chmod 600`).
- Merge integration settings into MongooseIM or ejabberd (after backing up existing configs).

### Routine Startup Checklist (After Reboot / Terminal Restart)
1. Ensure PostgreSQL and RabbitMQ are running (if enabled).
2. Load your saved environment into the shell:
   ```bash
   set -a; source .env; set +a
   ```
3. Start `erlang-notifier` (`rebar3 shell`, release binary, or `docker compose up -d`).
4. Verify `curl -s http://localhost:${HTTP_PORT:-8080}/health` shows all expected components as `configured` / `postgres` / `connected`.
5. **Do not** recreate databases, users, or queues. Only re-register device tokens (`POST /v1/tokens`) or XMPP push subscriptions if a device token rotated or a DB was wiped.
