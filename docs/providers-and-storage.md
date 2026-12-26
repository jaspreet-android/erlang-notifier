# Providers, PostgreSQL & Generic RabbitMQ

## 1. Firebase Cloud Messaging (FCM HTTP v1)

`erlang-notifier` delivers Android, Web, and iOS (via FCM's APNs bridge) notifications using the **FCM HTTP v1 API**.

### Obtaining Credentials from Scratch
1. Open the [Firebase Console](https://console.firebase.google.com/) and select (or create) your project.
2. Go to **Project Settings** -> **Service accounts**.
3. Click **Generate new private key** and download the JSON file.
4. Store it securely on the notifier host (e.g. `./secrets/service-account.json` with `chmod 600`).
5. Extract `project_id` from the JSON (or copy it from **Project Settings** -> **General**).

### Configuration
- `FCM_SERVICE_ACCOUNT_JSON`: Path to the service account JSON file (mandatory for FCM).
- `FCM_PROJECT_ID`: Firebase project ID (optional if present in the JSON; recommended to set explicitly).
- `FCM_POOL_SIZE` (default `20`): Worker pool size (`notifier_fcm_pool`).

### Runtime Behavior
- **OAuth2**: `notifier_fcm_oauth` signs an RS256 JWT using the service account's `private_key` and exchanges it for a Google OAuth2 bearer token, refreshing 60 seconds before expiry (or immediately on `401`).
- **Retries**: Up to 3 attempts with exponential backoff on HTTP `429`, `5xx`, and transport errors.
- **Dead Tokens**: `404 UNREGISTERED` and invalid registration token `400` errors return `{dead, ...}` and automatically delete the token from PostgreSQL when `TOKEN_STORE=postgres`.
- **Missing Credentials**: If `FCM_SERVICE_ACCOUNT_JSON` is unset or unreadable, `GET /health` reports `"fcm":"not_configured"` and FCM sends return `{failed, not_configured, ...}` without crashing the node.

### 10-Step Setup Flow (Direct HTTP Notification)
1. **Prerequisites**: Erlang/OTP 28+, Rebar3, `curl`, and a Firebase project with a service account JSON.
2. **Required credentials and configuration**: `secrets/service-account.json`, `fcm_project_id`, and optional `api_key`.
3. **Exact terminal commands**:
   ```bash
   mkdir -p secrets
   cp /path/to/service-account.json secrets/service-account.json
   chmod 600 secrets/service-account.json
   test -f config/sys.local.config || cp config/sys.config config/sys.local.config
   ```
4. **Exact configuration file and values**: In `config/sys.local.config`, set `fcm_service_account_json` and `fcm_project_id` (and `api_key` if securing `/v3/*`).
5. **Service startup order**: Run `rebar3 shell --config config/sys.local.config` and verify `curl -s http://localhost:8080/health` returns `"fcm":"configured"`.
6. **Token registration**: Not required—pass the device token inline in the `tokens` array.
7. **Test command**:
   ```bash
   curl -i -X POST 'http://localhost:8080/v3/notification?sync=true' \
     -H 'Content-Type: application/json' \
     -d '{
       "service": "fcm",
       "tokens": [{"token": "YOUR_FCM_DEVICE_TOKEN", "provider": "fcm", "platform": "android"}],
       "alert": {"title": "Test", "body": "FCM delivery check"}
     }'
   ```
8. **Expected response**: `HTTP/1.1 200 OK` with `{"id":"...","results":[{"provider":"fcm","status":"ok","token":"YOUR_FCM_DEVICE_TOKEN"}],"success":true}`.
9. **Verify delivery**: Confirm the notification appears on the target Android/iOS device.
10. **Common failures & fixes**: `fcm_not_configured` (invalid JSON path), `401 Unauthorized` (missing `Authorization: Bearer` header when `api_key` is set), `404 UNREGISTERED` (stale device token).

---

## 2. Apple Push Notification Service (APNs VoIP / PushKit)

`erlang-notifier` supports **APNs VoIP (PushKit)** over HTTP/2 (`apns-push-type: voip`). Standard APNs alert and background pushes are **not** supported directly; use FCM's APNs bridge for regular iOS notifications.

### Obtaining Credentials from Scratch
1. In the [Apple Developer Portal](https://developer.apple.com/account/), go to **Certificates, Identifiers & Profiles** -> **Keys**.
2. Create a new key with **Apple Push Notifications service (APNs)** enabled and download the `.p8` file.
3. Record the **Key ID** (10 characters) and your **Team ID** (10 characters, top-right of Developer Portal).
4. Note your iOS app's **Bundle ID** (e.g. `com.example.app`). Do **not** append `.voip`—`erlang-notifier` appends `.voip` automatically for `apns-topic`.

### Configuration
- `APNS_AUTH_KEY_P8`: Path to the `.p8` private key file.
- `APNS_KEY_ID`: 10-character Key ID.
- `APNS_TEAM_ID`: 10-character Team ID.
- `APNS_TOPIC`: Base Bundle ID (e.g. `com.example.app`; `.voip` is appended automatically).
- `APNS_USE_SANDBOX`: `true` for development/sandbox (`api.sandbox.push.apple.com`), `false` for production (`api.push.apple.com`).
- `APNS_POOL_SIZE` (default `20`): Worker pool size (`notifier_apns_pool`).

### Runtime Behavior
- **JWT Caching**: `notifier_apns_auth` mints an ES256 JWT and caches it for 50 minutes (refreshed early on `ExpiredProviderToken`).
- **Retries**: Up to 3 attempts on `429`, `5xx`, and transport errors.
- **Dead Tokens**: HTTP `410` or `BadDeviceToken` returns `{dead, ...}` and deletes the token from PostgreSQL.
- **Android Pairing**: `type: "voip"` events also deliver high-priority data messages to `fcm` targets when present.

### 10-Step Setup Flow (APNs VoIP)
1. **Prerequisites**: Erlang/OTP 28+, Rebar3, `curl`, an Apple Developer account, and an iOS app with PushKit (`voip`) enabled.
2. **Required credentials and configuration**: `.p8` Auth Key file, 10-char `apns_key_id`, 10-char `apns_team_id`, base `apns_topic` (Bundle ID without `.voip`), and `apns_use_sandbox` (`true` for Xcode/sandbox, `false` for production).
3. **Exact terminal commands**:
   ```bash
   mkdir -p secrets
   cp /path/to/AuthKey_XXXXXXXXXX.p8 secrets/AuthKey_XXXXXXXXXX.p8
   chmod 600 secrets/AuthKey_XXXXXXXXXX.p8
   test -f config/sys.local.config || cp config/sys.config config/sys.local.config
   ```
4. **Exact configuration file and values**: In `config/sys.local.config`, uncomment and set `apns_auth_key_p8`, `apns_key_id`, `apns_team_id`, `apns_topic`, and `apns_use_sandbox`.
5. **Service startup order**: Start `rebar3 shell --config config/sys.local.config` and verify `curl -s http://localhost:8080/health` reports `"apns_voip":"configured"`.
6. **Token registration**: Optional—pass the PushKit token inline in `tokens` (or register via `POST /v1/tokens` with `"provider":"apns_voip"` when `token_store = postgres`).
7. **Test command**:
   ```bash
   curl -i -X POST 'http://localhost:8080/v3/notification?sync=true' \
     -H 'Content-Type: application/json' \
     -d '{
       "type": "voip",
       "tokens": [{"token": "YOUR_PUSHKIT_VOIP_TOKEN", "provider": "apns_voip", "platform": "ios"}],
       "data": {"call_id": "call-123", "caller": "Alice"}
     }'
   ```
8. **Expected response**: `HTTP/1.1 200 OK` with `{"id":"...","results":[{"provider":"apns_voip","status":"ok","token":"YOUR_PUSHKIT_VOIP_TOKEN"}],"success":true}`.
9. **Verify delivery**: Confirm the iOS app's `PKPushRegistry` delegate receives the VoIP payload on a physical iOS device.
10. **Common failures & fixes**: `BadDeviceToken` (`apns_use_sandbox` mismatch with build environment), `InvalidProviderToken` (wrong `apns_key_id`/`apns_team_id`), `DeviceTokenNotForTopic` (wrong `apns_topic`).

---

## 3. PostgreSQL Token Store

Enable persistent token storage with `token_store = postgres` (or `TOKEN_STORE=postgres`; default is `none`, stateless).

### Configuration
- `TOKEN_STORE=postgres`
- `POSTGRES_HOST` (default `localhost`), `POSTGRES_PORT` (default `5432`)
- `POSTGRES_USER` (default `notifier`), `POSTGRES_PASSWORD` (application default `""` empty string; Docker Compose sample password `notifier`)
- `POSTGRES_DATABASE` (default `notifier`), `POSTGRES_SSL` (default `false`)
- `POSTGRES_POOL_SIZE` (default `10`)

### Migrations & Schema
On boot, `notifier_migrate` acquires a PostgreSQL transaction-scoped advisory lock (`pg_advisory_xact_lock`) and applies `priv/migrations/001_device_tokens.sql`, creating the `device_tokens` table:
- Enforces **one `user_id` per `(provider, token)`** (re-registering a token for a new user reassigns ownership).
- Replaces older tokens for the same `(user_id, device_id, provider)` when `device_id` is supplied.
- Tracks `last_success` timestamps on successful delivery and deletes tokens on provider dead-token responses (`{dead, ...}`).

### 10-Step Setup Flow (PostgreSQL)
1. **Prerequisites**: PostgreSQL running locally or via Docker (`docker compose up -d postgres`), plus Erlang/OTP 28+, Rebar3, and `curl` (and FCM or APNs configured if sending live pushes).
2. **Required credentials and configuration**: PostgreSQL host, port, database, user, and password (matching your local DB or Docker Compose's `notifier`/`notifier`).
3. **Exact terminal commands**:
   ```bash
   docker compose up -d postgres
   test -f config/sys.local.config || cp config/sys.config config/sys.local.config
   ```
4. **Exact configuration file and values**: In `config/sys.local.config`, set `{token_store, postgres}`, uncomment `pg_host`, `pg_port`, `pg_user`, `pg_password`, `pg_database`, and ensure `pg_password` matches your database.
5. **Service startup order**: Start PostgreSQL first (verify `pg_isready`), then start `rebar3 shell --config config/sys.local.config` and check `curl -s http://localhost:8080/health` reports `"token_store":"postgres"`.
6. **Token registration**:
   ```bash
   curl -i -X POST http://localhost:8080/v1/tokens \
     -H 'Content-Type: application/json' \
     -d '{"user_id":"alice","provider":"fcm","platform":"android","token":"YOUR_FCM_DEVICE_TOKEN"}'
   ```
   Expect `HTTP/1.1 204 No Content`.
7. **Test command**:
   ```bash
   curl -i -X POST 'http://localhost:8080/v3/notification?sync=true' \
     -H 'Content-Type: application/json' \
     -d '{"user_id":"alice","alert":{"title":"Hi","body":"Via PostgreSQL"}}'
   ```
8. **Expected response**: `HTTP/1.1 200 OK` with `"success":true` (or `"status":"failed"` if FCM is unconfigured).
9. **Verify delivery**: Confirm the push arrives on Alice's device and `SELECT user_id, provider, last_success FROM device_tokens;` updates.
10. **Common failures & fixes**: `503` on `/v1/tokens` (`token_store` is still `none`), auth failure on boot (wrong `pg_password`), `no_targets` (token not registered for `user_id`).

---

## 4. Generic RabbitMQ Integration

For generic backend event ingestion (distinct from MongooseIM's `MONGOOSEIM_AMQP_*` consumer), enable the standard AMQP consumer:

```bash
export AMQP_ENABLED=true
export AMQP_HOST=localhost
export AMQP_PORT=5672
export AMQP_USER=guest
export AMQP_PASSWORD=guest
export AMQP_VHOST=/
export AMQP_QUEUE=notifier.events
export AMQP_EXCHANGE=notifier
export AMQP_ROUTING_KEYS='#'
export AMQP_PREFETCH=50
export AMQP_DECLARE=true
```

### Message Format & Ack Semantics
- **Payload**: UTF-8 JSON matching the `notifier_event` schema (`type`, `user_id`/`user_ids`/`tokens`, `notification`, `data`, `priority`, `ttl`, `collapse_key`, `providers`, `exclude_device_ids` — either a single event object or a JSON array of event objects; `alert` is for HTTP requests only).
- **Acknowledgements**:
  - Valid events are dispatched asynchronously and `basic.ack`-ed. Note: `basic.ack` only confirms that the message was valid and accepted for async dispatch—it does **not** prove physical device delivery.
  - Malformed JSON or invalid event schemas are rejected with `basic.reject` (`requeue=false`), routing to a dead-letter exchange if configured on your broker.
  - If the token store (PostgreSQL) fails while resolving recipients, the message is not acked: it is requeued with `basic.reject` (`requeue=true`) after 5 seconds. For a JSON array body, every event is resolved first and deliveries are enqueued only if all of them resolved, so a retry never duplicates notifications from the same message. A user with no registered tokens is still acked (`no_targets`).
- **Reconnects**: `notifier_amqp_conn` reconnects automatically with exponential backoff.

### 10-Step Setup Flow (Generic RabbitMQ)
1. **Prerequisites**: RabbitMQ running locally or via Docker (`docker compose up -d rabbitmq`), plus Erlang/OTP 28+, Rebar3, and `curl`.
2. **Required credentials and configuration**: AMQP host, port, user, password, vhost, exchange (`notifier`), and queue (`notifier.events`).
3. **Exact terminal commands**:
   ```bash
   docker compose up -d rabbitmq
   test -f config/sys.local.config || cp config/sys.config config/sys.local.config
   ```
4. **Exact configuration file and values**: In `config/sys.local.config`, set `{amqp_enabled, true}`, uncomment `amqp_host`, `amqp_port`, `amqp_user`, `amqp_password`, `amqp_vhost`, `amqp_queue`, `amqp_exchange`, `amqp_routing_keys`, `amqp_declare` (and `token_store = postgres` if resolving `user_id`).
5. **Service startup order**: Start RabbitMQ first, then start `rebar3 shell --config config/sys.local.config` and verify `curl -s http://localhost:8080/health` reports `"amqp":"connected"`.
6. **Token registration**: Optional if sending inline `tokens`; required via `POST /v1/tokens` (with `token_store = postgres`) if publishing `user_id` events.
7. **Test command**:
   ```bash
   curl -u guest:guest -H 'content-type:application/json' -X POST http://localhost:15672/api/exchanges/%2f/notifier/publish \
     -d '{"properties":{},"routing_key":"events","payload":"{\"tokens\":[{\"token\":\"YOUR_FCM_DEVICE_TOKEN\",\"provider\":\"fcm\",\"platform\":\"android\"}],\"notification\":{\"title\":\"AMQP\",\"body\":\"RabbitMQ test\"}}","payload_encoding":"string"}'
   ```
8. **Expected response**: `{"routed":true}` from RabbitMQ.
9. **Verify delivery**: Confirm `rabbitmqctl list_queues name consumers` shows `notifier.events` with `2` consumers (the default `AMQP_CONSUMERS=2`) and check `erlang-notifier` logs (or device) for delivery.
10. **Common failures & fixes**: `"amqp":"disconnected"` (broker unreachable or wrong credentials), `404` on publish (`amqp_declare` not `true` or notifier not started yet), messages rejected (`invalid_json` or `invalid_event` in logs).
