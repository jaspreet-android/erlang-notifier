# REST API Reference

When `API_ENABLED=true` (default), `erlang-notifier` starts a Cowboy HTTP listener on `HTTP_PORT` (default `8080`).

## Authentication

- When `API_KEY` is non-empty, `POST /v3/notification`, `POST /v3/notification/:device_id`, `POST /v1/tokens`, and `DELETE /v1/tokens` require:
  ```text
  Authorization: Bearer <API_KEY>
  ```
  Checked via constant-time `crypto:hash_equals/2` (`notifier_api:authorize/1`). Missing or invalid headers return `401` (`{"error":"unauthorized","message":"missing or invalid API key"}`).
- When `API_KEY` is empty (`""`), those endpoints accept unauthenticated requests.
- `GET /health`, `GET /metrics`, and `/api-docs` are **always unauthenticated**.
- **MongooseIM 6.6.0 limitation**: Stock MongooseIM `mod_push_service_mongoosepush` cannot send custom `Authorization: Bearer` headers. Either leave `API_KEY` empty on an isolated private network, or inject the header at a reverse proxy.

## Accepted vs Delivered

- **Asynchronous (`POST /v3/notification`, default)**: Returns `202 Accepted` once targets are resolved and queued on `notifier_fcm_pool` / `notifier_apns_pool`. `202` does **not** guarantee the mobile device received the push.
- **Synchronous (`POST /v3/notification?sync=true`, `?sync=1`, or `POST /v3/notification/:device_id`)**: Waits up to 30 seconds (`?SYNC_TIMEOUT_MS`) for all per-device outcomes. The collection endpoint returns `200 OK` with `success: true` only if **every** target returned `ok`; the `:device_id` endpoint maps the single-device outcome directly to MongooseIM HTTP status codes (`200`, `410`, `429`, `501`, `502`, `503`, `504`).

---

## Endpoints

### 1. `POST /v3/notification` — Submit Notification (Collection)

*(Collection route derived from `MONGOOSEIM_HTTP_ROUTE` by stripping `/:device_id`; defaults to `/v3/notification`.)*

- **Auth**: Bearer `API_KEY` (if set)
- **Query params**: `sync` (`true` | `1` for synchronous delivery; otherwise async)
- **Body fields** (unified MongooseIM-based schema):
  - `service` (string, optional): `"fcm"` | `"apns_voip"` | `"apns"` (`"apns"` returns `501 unsupported_provider`).
  - `type` (string, optional): `"notification"` | `"data"` | `"voip"` (auto-inferred from `alert`/`data` when omitted; `"voip"` supports mixed `apns_voip` + `fcm` targets).
  - `id` (string, optional): Correlation ID (UUIDv4 generated if omitted).
  - `tokens` (array of objects, optional): Explicit targets `[{"token": "...", "provider": "fcm"|"apns_voip", "platform": "android"|"ios"|"web"|"unknown"}]`.
  - `user_id` (string, optional) / `user_ids` (array of strings, max 1000, optional): Requires `TOKEN_STORE=postgres`.
  - `alert` (object, optional): `title`, `body`, `image`, `sound`, `badge` (integer >= 0), `tag`, `click_action`.
  - `data` (object, optional): Arbitrary JSON key-value pairs.
  - `priority` (string, optional, default `"high"`): `"high"` | `"normal"`.
  - `time_to_live` (integer seconds, `0..2419200`, optional; `voip` defaults to `0`).
  - `collapse_key` (string, optional).
  - `providers` (array, optional): Filter targets to `["fcm", "apns_voip"]` (must not conflict with `service`).
  - `exclude_device_ids` (array of strings, optional): Exclude specific `device_id`s during `user_ids` lookup.
  - `mode` (`"prod"` | `"dev"`), `topic` (string), `mutable_content` (boolean): Optional MongooseIM-compatible metadata fields. Accepted and validated, but **not applied** by the current provider implementation.

**Synchronous FCM example**:
```bash
curl -i -X POST 'http://localhost:8080/v3/notification?sync=true' \
  -H 'Content-Type: application/json' \
  -H 'Authorization: Bearer YOUR_API_KEY' \
  -d '{
    "service": "fcm",
    "tokens": [{"token": "YOUR_FCM_TOKEN", "provider": "fcm", "platform": "android"}],
    "alert": {"title": "Hello", "body": "Test message", "badge": 1},
    "data": {"chat_id": "42"}
  }'
```
- **200 OK (sync)**: `{"id":"...","success":true,"results":[{"token":"...","provider":"fcm","status":"ok"}]}`
- **202 Accepted (async)**: `{"id":"...","targets":1}`
- **400 Bad Request**: Invalid JSON or event (`invalid_request` / `invalid_event`). Validation is strict: unknown top-level keys are rejected, and nothing is delivered. Common mistakes return a hint: `ttl` (use `time_to_live`) and `notification` (use `alert`).
- **401 Unauthorized**: Missing/invalid `API_KEY`.
- **404 Not Found**: `no_targets` (the token store answered and no registered device matches `user_ids`).
- **503 Service Unavailable**: `token_store_unavailable` (the token store, e.g. PostgreSQL, failed, so the recipients are unknown; nothing was sent). Retry later. This is distinct from `no_targets` and applies to `?sync=true` and async requests alike.
- **409 Conflict**: `token_store_disabled` (`user_id`/`user_ids` sent while `TOKEN_STORE=none`).
- **501 Not Implemented**: `unsupported_provider` (`service: "apns"`).

---

### 2. `POST /v3/notification/:device_id` — Native MongooseIM HTTP Push

*(Route path configurable via `MONGOOSEIM_HTTP_ROUTE`; must start with `/` and contain `:device_id`.)*

- **Auth**: Bearer `API_KEY` (if set).
- **Path param**: `:device_id` (non-empty device push token, max 4096 bytes).
- **Body**:
  - `service` (required): `"fcm"` (supported) or `"apns"` (returns HTTP `501`).
  - Exactly one of `alert` (object: `title`, `body`, `sound`, `badge`, `tag`, `click_action`) or `data` (object).
  - Optional: `priority` (`"high"` | `"normal"`), `time_to_live` (integer seconds), plus `mode`, `topic`, and `mutable_content` (accepted and validated for MongooseIM compatibility, but **not applied** by the current provider implementation).

**Alert example**:
```bash
curl -i -X POST 'http://localhost:8080/v3/notification/YOUR_FCM_TOKEN' \
  -H 'Content-Type: application/json' \
  -d '{
    "service": "fcm",
    "mode": "prod",
    "priority": "high",
    "time_to_live": 300,
    "alert": {"title": "alice@localhost", "body": "Hello!", "sound": "default"}
  }'
```
- **200 OK**: `{"id":"...","status":"ok"}`
- **400**: Invalid JSON/payload (`invalid_request` / `invalid_payload`). Unknown keys are rejected with the offending key named, and no delivery is attempted. `ttl` and `notification` return a hint (use `time_to_live` and `alert`). `mode`, `topic` and `mutable_content` stay accepted.
- **410**: Permanently dead token (`UNREGISTERED` or token `INVALID_ARGUMENT`) — MongooseIM removes the subscription.
- **429**: Provider rate limited (subscription preserved).
- **501**: `service: "apns"` (`unsupported_provider`, non-410 so subscription is preserved).
- **502 / 503 / 504**: Provider delivery/auth error, `not_configured`, or timeout (subscription preserved).

---

### 3. `POST /v1/tokens` & `DELETE /v1/tokens` — Device Token Registry

Requires `TOKEN_STORE=postgres` (returns `503 token_store_disabled` when `none`).

**Register (`POST /v1/tokens`)**:
- Required: `user_id` (string), `token` (string).
- Optional: `provider` (`"fcm"` default | `"apns_voip"`), `platform` (`"android"` | `"ios"` | `"web"` | `"unknown"`), `device_id` (string; replaces older tokens for the same `(user_id, device_id, provider)`), `app_version` (string), `voip_token` (string; registers a second `apns_voip` row alongside).
```bash
curl -i -X POST http://localhost:8080/v1/tokens \
  -H 'Content-Type: application/json' \
  -d '{
    "user_id": "bob@localhost",
    "provider": "fcm",
    "platform": "android",
    "token": "YOUR_FCM_TOKEN"
  }'
```
- **204 No Content**: Registered.

**Unregister (`DELETE /v1/tokens`)**:
```bash
curl -i -X DELETE http://localhost:8080/v1/tokens \
  -H 'Content-Type: application/json' \
  -d '{"user_id": "bob@localhost", "token": "YOUR_FCM_TOKEN"}'
```
- **204 No Content**: Removed (or was absent).

---

### 4. `GET /health`, `GET /metrics`, `GET /api-docs`

- **`GET /health`** (`200 OK`, always unauthenticated):
  ```json
  {
    "status": "ok",
    "components": {
      "fcm": "configured",
      "apns_voip": "not_configured",
      "token_store": "postgres",
      "amqp": "connected",
      "xmpp": "disabled"
    }
  }
  ```
- **`GET /metrics`** (`200 OK`, Prometheus text format): Exposes `notifier_events_total`, `notifier_deliveries_total`, and `notifier_xmpp_*` metrics.
- **`GET /api-docs`**: Interactive Swagger UI generated from `trails` metadata.
