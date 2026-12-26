# Architecture & Internal Implementation

`erlang-notifier` is a single OTP application that normalizes incoming push requests from REST, RabbitMQ, and XMPP into a common internal event model and dispatches them through per-provider worker pools.

## Overall Application Architecture

```text
  +---------------------------+     +------------------------------+     +--------------------------+
  | REST / MongooseIM HTTP    |     | RabbitMQ (Generic & MIM)     |     | ejabberd (XEP-0114)      |
  | notifier_notification_    |     | notifier_amqp_consumer       |     | notifier_xmpp_component  |
  | handler                   |     | notifier_mongooseim_amqp     |     | notifier_xmpp_push       |
  +-------------+-------------+     +--------------+---------------+     +------------+-------------+
                |                                  |                                  |
                v                                  v                                  v
       notifier_event:parse/1             notifier_event:parse/1             notifier_event:parse/1
                |                                  |                                  | (direct deliver/2)
                +----------------------------------+----------------------------------+
                                                   |
                                                   v
                                         notifier_dispatch
                                  (resolve_targets, dedupe, pmap)
                                          /               \
                                         v                 v
                            notifier_fcm_pool        notifier_apns_pool
                            (worker_pool)            (worker_pool)
                                  |                         |
                                  v                         v
                            notifier_fcm             notifier_apns
                        (notifier_fcm_oauth)    (notifier_apns_auth)
                                  |                         |
                                  v                         v
                          FCM HTTP v1 API           APNs HTTP/2 API
                                  \                       /
                                   v                     v
                                 notifier_token_store (PostgreSQL)
                             mark_success(Token) / delete(Token)
```

## Application Startup Sequence (`erlang_notifier_app:start/2`)

Boot order is strictly sequenced so no ingress accepts traffic before its dependencies are ready:

1. `notifier_config:load/0`: Loads configuration settings from OS env > `sys.config` > defaults.
2. Pre-flight config validation (fails boot immediately on invalid config):
   - `MONGOOSEIM_HTTP_ROUTE` (when `API_ENABLED=true`).
   - `MONGOOSEIM_AMQP_*` (when `AMQP_ENABLED=true`).
   - `XMPP_COMPONENT_*` (when `XMPP_COMPONENT_ENABLED=true`).
3. `notifier_metrics:setup/0`: Declares Prometheus counters/gauges and attaches the logger handler.
4. `notifier_pool:start/0`: Starts `notifier_fcm_pool` (`FCM_POOL_SIZE`) and `notifier_apns_pool` (`APNS_POOL_SIZE`).
5. `erlang_notifier_sup:start_link/0`: Starts `rdbms_pool` (`poolboy`, if `TOKEN_STORE=postgres`), `notifier_fcm_oauth`, and `notifier_apns_auth`.
6. `notifier_migrate:run/0`: Runs `priv/migrations/*.sql` under a PostgreSQL transaction-scoped advisory lock (only if `TOKEN_STORE=postgres`).
7. `erlang_notifier_sup:start_amqp/0`: Starts `notifier_amqp_sup` (only if `AMQP_ENABLED=true`, after migrations).
8. `erlang_notifier_sup:start_xmpp/1`: Starts `notifier_xmpp_sup` (only if `XMPP_COMPONENT_ENABLED=true`).
9. `start_http/0`: Starts Cowboy HTTP listener `notifier_http_listener` on `HTTP_PORT` (only if `API_ENABLED=true`).

## Supervision Tree

```text
erlang_notifier_sup (one_for_one, 5/10s)
├── rdbms_pool (poolboy, optional: TOKEN_STORE=postgres)
│   └── rdbms_worker (epgsql connections)
├── notifier_fcm_oauth (gen_server: RS256 OAuth2 token cache)
├── notifier_apns_auth (gen_server: ES256 JWT cache)
├── notifier_amqp_sup (one_for_one, optional: AMQP_ENABLED=true)
│   ├── notifier_amqp_conn (gen_server: shared AMQP connection + reconnect)
│   ├── notifier_amqp_consumer (1..AMQP_CONSUMERS workers)
│   └── notifier_mongooseim_amqp (optional: MONGOOSEIM_AMQP_QUEUE non-empty)
└── notifier_xmpp_sup (one_for_all, optional: XMPP_COMPONENT_ENABLED=true)
    ├── notifier_xmpp_workers (simple_one_for_one temporary workers)
    └── notifier_xmpp_keeper (backoff restarter for notifier_xmpp_component)
        └── notifier_xmpp_component (XEP-0114 TCP stream)
```

*(Delivery worker pools `notifier_fcm_pool` and `notifier_apns_pool` are managed by `worker_pool`.)*

## Common Internal Event Model & Dispatch

All ingresses normalize payloads via `notifier_event:parse/1` into a common `event()` map:
- `id`: Binary correlation ID (UUIDv4 generated if omitted).
- `type`: `notification` | `data` | `voip`.
- `user_ids`: List of recipient user IDs (up to 1000).
- `tokens`: List of explicit `#{token, provider, platform}` targets.
- `notification`: Map with `title`, `body`, `image`, `sound`, `badge`.
- `data`: Arbitrary JSON map (stringified when sent to FCM).
- `priority`: `high` | `normal` (defaults to `high`).
- `ttl`: Optional integer seconds (`voip` defaults to `0`).
- `collapse_key`: Optional binary.
- `providers`: Filter list (`[fcm, apns_voip]`).
- `exclude_device_ids`: List of `device_id` strings to skip during `user_ids` expansion.

### Target Resolution & Deduplication (`notifier_dispatch:resolve_targets/1`)
1. If `TOKEN_STORE=postgres`, queries `notifier_token_store:lookup(UserId, Providers)` for each user in `user_ids`. It returns `{ok, Targets}` or `{error, Reason}`, and the first failure fails the whole event.
2. Filters out any stored target whose `device_id` is in `exclude_device_ids`.
3. Concatenates explicit `tokens ++ Kept` and deduplicates by `{Provider, Token}` while preserving order.
4. Returns `{error, token_store_disabled}` if `user_ids` were given with `TOKEN_STORE=none` and no explicit `tokens`, or `{error, no_targets}` if the token store answered and the resolved list is empty. If the token store itself fails (database error, timeout), it returns `{error, token_store_unavailable}`, never `no_targets`: callers must retry or report 503, not drop the event.

### Sync vs Async Delivery & Bookkeeping
- **Asynchronous (`submit/1`)**: Enqueues each target via `notifier_pool:enqueue/2` (`wpool:cast`) and returns immediately with `{ok, #{id, targets}}`.
- **Synchronous (`submit_sync/1`)**: Spawns monitored parallel workers via `pmap/2` with a 30,000 ms overall deadline (`?SYNC_TIMEOUT_MS`). Overdue workers are killed and reported as `{failed, timeout, sync_timeout}`.
- **Outcomes & Bookkeeping (`deliver/2`)**:
  - `ok` → calls `notifier_token_store:mark_success(Token)` (updates `last_success`).
  - `{dead, Status, _}` (FCM `UNREGISTERED` / invalid token; APNs `410` / `BadDeviceToken`) → logs `token_dead` (`***`) and deletes the token from PostgreSQL.
  - `{failed, Status, Detail}` (429, 5xx, timeout, payload error, `not_configured`) → token is **preserved**.

## Key Module Responsibilities

| Module | Responsibility |
| :--- | :--- |
| `erlang_notifier_app` | Boot sequencing, pre-flight config checks, Cowboy listener lifecycle |
| `notifier_config` | Loads settings (`OS env > sys.config > default`), validates XMPP & MongooseIM config |
| `notifier_event` | Parses and validates REST/AMQP payloads into `event()` |
| `notifier_dispatch` | Resolves targets, deduplicates, runs async/sync dispatch, updates token store |
| `notifier_pool` | Starts and routes work to `notifier_fcm_pool` and `notifier_apns_pool` |
| `notifier_api` | Shared HTTP helpers: Bearer `API_KEY` auth (`crypto:hash_equals/2`), JSON parsing, replies |
| `notifier_notification_handler` | Unified `POST /v3/notification` (async `202` and `?sync=true` `200`) and `POST /v3/notification/:device_id` (MongooseIM `mod_push_service_mongoosepush` v3) |
| `notifier_token_handler` | `POST /v1/tokens` and `DELETE /v1/tokens` |
| `notifier_health_handler` | `GET /health` component status snapshot |
| `notifier_metrics_handler` / `notifier_metrics` | `GET /metrics` Prometheus exposition and counters |
| `notifier_fcm` / `notifier_fcm_oauth` | FCM HTTP v1 payload builder, 3-attempt retries, RS256 OAuth2 cache |
| `notifier_apns` / `notifier_apns_auth` | APNs VoIP HTTP/2 payload/header builder, 3-attempt retries, ES256 JWT cache |
| `notifier_amqp_conn` / `notifier_amqp_consumer` | Shared AMQP connection with backoff; generic JSON event consumer |
| `notifier_mongooseim_amqp` | Native MongooseIM `mod_event_pusher_rabbit` consumer & JID normalizer |
| `notifier_xmpp_*` | XEP-0114 external component, XML parser, stanza redaction, worker supervisor |
| `notifier_token_db` / `notifier_migrate` / `rdbms_pgsql` | PostgreSQL token CRUD and advisory-locked SQL migrations |
