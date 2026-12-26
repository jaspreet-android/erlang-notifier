# Configuration Reference

`erlang-notifier` follows twelve-factor configuration via OS environment variables, loaded at boot by `notifier_config:load/0` (`src/core/notifier_config.erl`).

## How Configuration Is Loaded

1. **Precedence**: `OS environment variable` > `sys.config` (`application:get_env(erlang_notifier, Key)`) > `built-in default`.
2. **No `.env` Auto-Loading**: When running locally (`rebar3 shell`, `make run`, or an OTP release), `erlang-notifier` does **not** read `.env` files automatically. Only Docker Compose (`env_file: .env`) injects `.env` automatically.
3. **Loading `.env` in a Shell**:
   ```bash
   set -a
   source .env
   set +a
   ```
4. **Restart Required**: Configuration is read into the Erlang application environment at boot. Changing any variable requires restarting the node.
5. **Shell Quoting for `#`**: Variables containing `#` (such as `MONGOOSEIM_AMQP_ROUTING_KEYS=#.chat_msg_recv,#.groupchat_msg_recv`) must be quoted in bash/zsh so `#` is not treated as a comment:
   ```bash
   export MONGOOSEIM_AMQP_ROUTING_KEYS='#.chat_msg_recv,#.groupchat_msg_recv'
   ```
   In `.env` files (for `docker compose` or `source .env`), unquoted `#` after `=` is safe in Docker Compose, though single-quoting is recommended for shell `source .env` portability.

## Type Parsing Rules

- `bool`: `true`, `1`, `yes`, `on` (case-insensitive, trimmed) evaluate to `true`; everything else evaluates to `false`.
- `int`: Trimmed base-10 integer; invalid values crash `notifier_config:load/0` at boot with `{invalid_integer_env, Var, Value}`.
- `bin_list`: Comma-separated list, trimmed, empty entries dropped.
- `str` / `bin` / `atom`: Empty string `""` or unset falls back to `sys.config` or default.

---

## Complete Configuration Reference

### HTTP API & Authentication

| Variable | Purpose | Type | Accepted Values | Default | Mandatory / Conditional | Validation & Failure Effect |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `API_ENABLED` | Enable Cowboy HTTP listener (`/v1/*`, `/v3/*`, `/health`, `/metrics`, `/api-docs`) | `bool` | `true`, `false` | `true` | Optional | When `false`, no HTTP port is bound and `/health` / `/metrics` are unavailable. |
| `HTTP_PORT` | TCP port for Cowboy HTTP listener | `int` | `1`–`65535` | `8080` | Optional (used when `API_ENABLED=true`) | Invalid integer crashes boot; port in use or privileged (`<1024`) fails boot (`http_listen_failed`). |
| `API_KEY` | Bearer token for `/v3/notification`, `/v3/notification/:device_id`, `/v1/tokens` | `bin` | Any non-empty string, or empty to disable | `""` | Optional (Recommended in production) | Empty disables auth! See [SECURITY.md](../SECURITY.md) for MongooseIM HTTP auth limitation. |

### Token Store & PostgreSQL

| Variable | Purpose | Type | Accepted Values | Default | Mandatory / Conditional | Validation & Failure Effect |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `TOKEN_STORE` | Persistent device token backend | `atom` | `none`, `postgres` | `none` | Mandatory (`postgres`) for `/v1/tokens`, `user_id` events, and MongooseIM RabbitMQ | With `none`, `/v1/tokens` returns `503` and `user_id` events return `409` (HTTP) or `reject` (MongooseIM AMQP). |
| `TOKENS_PER_USER_LIMIT` | Max tokens returned per user lookup | `int` | Positive integer | `100` | Optional | Truncates excess rows and logs `tokens_truncated` warning. |
| `POSTGRES_HOST` | PostgreSQL hostname or IP | `str` | Hostname / IP | `localhost` | Conditional (`TOKEN_STORE=postgres`) | Unreachable host causes `notifier_migrate:run/0` to crash boot (`migrations_failed`). |
| `POSTGRES_PORT` | PostgreSQL TCP port | `int` | `1`–`65535` | `5432` | Conditional (`TOKEN_STORE=postgres`) | Invalid integer crashes boot; wrong port fails migrations at boot. |
| `POSTGRES_USER` | PostgreSQL username | `str` | Valid DB role | `notifier` | Conditional (`TOKEN_STORE=postgres`) | Wrong user fails DB authentication at boot. |
| `POSTGRES_PASSWORD` | PostgreSQL password | `str` | String | `""` | Conditional (`TOKEN_STORE=postgres` if DB requires password) | Wrong password fails DB authentication at boot. **Keep secret.** |
| `POSTGRES_DATABASE` | PostgreSQL database name | `str` | Existing DB name | `notifier` | Conditional (`TOKEN_STORE=postgres`) | Missing DB fails migrations at boot. |
| `POSTGRES_POOL_SIZE` | `poolboy` worker count (`max_overflow` fixed at `5`) | `int` | Positive integer | `10` | Optional | Too low may queue DB queries under high concurrency. |
| `POSTGRES_SSL` | Enable TLS for `epgsql` connections | `bool` | `true`, `false` | `false` | Optional (Recommended outside localhost) | Fails connection if server does not support SSL when `true`. |

### RabbitMQ (Generic Event Consumer)

| Variable | Purpose | Type | Accepted Values | Default | Mandatory / Conditional | Validation & Failure Effect |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `AMQP_ENABLED` | Start RabbitMQ connection and consumers | `bool` | `true`, `false` | `false` | Mandatory (`true`) for Generic or MongooseIM RabbitMQ | When `false`, no AMQP connection or consumers start. |
| `AMQP_HOST` | RabbitMQ broker hostname or IP | `str` | Hostname / IP | `localhost` | Conditional (`AMQP_ENABLED=true`) | Unreachable host logs warnings and retries connection with backoff (`notifier_amqp_conn`). |
| `AMQP_PORT` | RabbitMQ AMQP TCP port | `int` | `1`–`65535` | `5672` | Conditional (`AMQP_ENABLED=true`) | Wrong port causes connection retry loop. |
| `AMQP_USER` | RabbitMQ username | `bin` | Valid broker user | `guest` | Conditional (`AMQP_ENABLED=true`) | Note: RabbitMQ `guest` only works on `localhost` by default. |
| `AMQP_PASSWORD` | RabbitMQ password | `bin` | String | `guest` | Conditional (`AMQP_ENABLED=true`) | Wrong password fails AMQP auth and retries. **Keep secret.** |
| `AMQP_VHOST` | RabbitMQ virtual host | `bin` | Existing vhost | `/` | Conditional (`AMQP_ENABLED=true`) | Missing vhost or missing permissions fails connection. |
| `AMQP_HEARTBEAT` | AMQP heartbeat interval (seconds) | `int` | Non-negative integer | `30` | Optional | `0` disables heartbeats. |
| `AMQP_CONSUMERS` | Number of generic `notifier_amqp_consumer` workers | `int` | Positive integer | `2` | Optional | Does not affect `notifier_mongooseim_amqp` (which runs 1 dedicated worker). |
| `AMQP_PREFETCH` | Channel `basic.qos` prefetch count (shared by generic and MongooseIM consumers) | `int` | Positive integer | `50` | Optional | Higher values increase throughput and in-flight memory. |
| `AMQP_QUEUE` | Generic event queue name | `bin` | Non-empty queue name | `notifier.events` | Conditional (`AMQP_ENABLED=true`) | Must differ from `MONGOOSEIM_AMQP_QUEUE`. |
| `AMQP_EXCHANGE` | Generic event exchange name | `bin` | Exchange name (or `""` for default exchange) | `notifier` | Optional | Declared durable when `AMQP_DECLARE=true`. |
| `AMQP_EXCHANGE_TYPE` | Generic exchange type | `bin` | `topic`, `direct`, `fanout`, `headers` | `topic` | Optional | Mismatch with existing broker exchange causes `PRECONDITION_FAILED`. |
| `AMQP_ROUTING_KEYS` | Comma-separated routing keys bound to `AMQP_QUEUE` | `bin_list` | Comma-separated strings | `#` | Optional | Used when `AMQP_DECLARE=true` and `AMQP_EXCHANGE` is non-empty. |
| `AMQP_DECLARE` | Auto-declare exchanges, queues, and bindings on subscribe | `bool` | `true`, `false` | `true` | Optional | When `false`, queue/exchange/bindings must already exist in RabbitMQ. |

### Firebase Cloud Messaging (FCM HTTP v1)

| Variable | Purpose | Type | Accepted Values | Default | Mandatory / Conditional | Validation & Failure Effect |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `FCM_SERVICE_ACCOUNT_JSON` | Path to Google service-account JSON file | `str` | Readable file path | `""` | Mandatory for FCM delivery | If empty/missing/invalid JSON, node boots degraded (`fcm_not_configured`) and FCM deliveries return `not_configured`. |
| `FCM_PROJECT_ID` | Override Firebase project ID | `bin` | Firebase project ID | `""` (uses `project_id` from JSON) | Optional (defaults to JSON `project_id`) | Mismatch with device token's project causes FCM `403`/`404` `SENDER_ID_MISMATCH`. |
| `FCM_POOL_SIZE` | `notifier_fcm_pool` worker count | `int` | Positive integer | `20` | Optional | Controls max concurrent outbound FCM HTTP v1 requests. |

### Apple Push Notification Service (APNs VoIP / PushKit Only)

| Variable | Purpose | Type | Accepted Values | Default | Mandatory / Conditional | Validation & Failure Effect |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `APNS_AUTH_KEY_P8` | Path to Apple `.p8` Auth Key file | `str` | Readable PEM file path | `""` | Mandatory for `apns_voip` delivery | Missing/invalid file boots degraded (`apns_not_configured`). |
| `APNS_KEY_ID` | 10-character Apple Key ID | `bin` | String | `""` | Mandatory for `apns_voip` delivery | Missing value leaves APNs `not_configured`. |
| `APNS_TEAM_ID` | 10-character Apple Developer Team ID | `bin` | String | `""` | Mandatory for `apns_voip` delivery | Missing value leaves APNs `not_configured`. |
| `APNS_TOPIC` | App bundle ID (without `.voip`; `.voip` is appended automatically) | `bin` | Reverse-DNS bundle ID | `""` | Mandatory for `apns_voip` delivery | Missing value leaves APNs `not_configured`. |
| `APNS_USE_SANDBOX` | Use `api.sandbox.push.apple.com` instead of `api.push.apple.com` | `bool` | `true`, `false` | `false` | Optional (`true` for Xcode debug builds) | Wrong environment causes APNs `400 BadDeviceToken`. |
| `APNS_POOL_SIZE` | `notifier_apns_pool` worker count | `int` | Positive integer | `20` | Optional | Controls max concurrent outbound APNs HTTP/2 requests. |

### Native MongooseIM 6.6.0 Integration

| Variable | Purpose | Type | Accepted Values | Default | Mandatory / Conditional | Validation & Failure Effect |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `MONGOOSEIM_HTTP_ROUTE` | Cowboy route for unified notification HTTP push (derives both `<prefix>` and `<prefix>/:device_id`) | `str` | Path starting with `/`, ending with `/:device_id` | `/v3/notification/:device_id` | Optional (used when `API_ENABLED=true`) | Must not conflict with reserved routes (`/v1/tokens`, `/health`, `/metrics`, `/api-docs`, or legacy `/v1/events`). A route whose prefix is the parent of a reserved route is also rejected: `/v1/:device_id` would shadow `/v1/tokens`. Invalid route crashes boot. |
| `MONGOOSEIM_AMQP_QUEUE` | Queue name for `mod_event_pusher_rabbit` consumer | `bin` | Non-empty queue name, or empty to disable | `""` | Mandatory (non-empty) for MongooseIM RabbitMQ | Must differ from `AMQP_QUEUE` (`mongooseim_amqp_queue_conflict` crashes boot). Requires `TOKEN_STORE=postgres` when `AMQP_ENABLED=true` (`mongooseim_amqp_requires_token_store` fails boot). |
| `MONGOOSEIM_AMQP_EXCHANGES` | Comma-separated MongooseIM exchanges to declare/bind | `bin_list` | Exchange names | `chat_msg,groupchat_msg` | Optional (when `MONGOOSEIM_AMQP_QUEUE` is set) | Declared with `durable=false` to match MongooseIM 6.6.0 `mongoose_amqp.erl`. |
| `MONGOOSEIM_AMQP_EXCHANGE_TYPE` | Exchange type for MongooseIM exchanges | `bin` | `topic`, `direct`, `fanout`, `headers` | `topic` | Optional | Non-empty string required when MongooseIM AMQP is enabled. |
| `MONGOOSEIM_AMQP_ROUTING_KEYS` | Comma-separated routing keys bound to `MONGOOSEIM_AMQP_QUEUE` | `bin_list` | Routing key patterns | `#.chat_msg_recv,#.groupchat_msg_recv` | Optional | Quote `#` in shell exports! |
| `MONGOOSEIM_AMQP_INCLUDE_SUMMARY` | Include message content (sender, body, and any summary fields in `data`) in the FCM payload built from MongooseIM RabbitMQ events | `bool` | `true`, `false` | `false` | Optional | Privacy trade-off: with `false` the whole FCM payload, including `data`, carries no message content. Applies to both `chat_msg` and `groupchat_msg` events. |

### XMPP External Push Component (XEP-0114 / XEP-0357, e.g. ejabberd)

| Variable | Purpose | Type | Accepted Values | Default | Mandatory / Conditional | Validation & Failure Effect |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `XMPP_COMPONENT_ENABLED` | Start XEP-0114 external XMPP component | `bool` | `true`, `false` | `false` | Mandatory (`true`) for ejabberd/XEP-0114 | Boot validates all XMPP settings and fails on invalid config. |
| `XMPP_COMPONENT_HOST` | XMPP server hostname/IP | `str` | Non-empty hostname/IP | `localhost` | Conditional (`XMPP_COMPONENT_ENABLED=true`) | Empty crashes boot (`xmpp_component_host_missing`). |
| `XMPP_COMPONENT_PORT` | XMPP external component TCP port | `int` | `1`–`65535` | `5275` | Conditional (`XMPP_COMPONENT_ENABLED=true`) | Out of range crashes boot (`xmpp_component_port_invalid`). |
| `XMPP_COMPONENT_DOMAIN` | Component JID domain (e.g. `push.example.com`) | `bin` | Bare domain (no `@`, `/`, space, `*`, <=1023 bytes) | `""` | Mandatory when `XMPP_COMPONENT_ENABLED=true` | Invalid/empty crashes boot (`xmpp_component_domain_invalid`). |
| `XMPP_COMPONENT_SECRET` | Shared XEP-0114 component secret | `bin` | Non-empty string | `""` | Mandatory when `XMPP_COMPONENT_ENABLED=true` | Empty crashes boot (`xmpp_component_secret_missing`). **Keep secret.** |
| `XMPP_COMPONENT_ALLOWED_FROM` | Allowed sender XMPP domains | `bin_list` | Comma-separated bare domains | `""` (empty = reject all) | Mandatory (at least 1) when `XMPP_COMPONENT_ENABLED=true` | Empty list crashes boot; stanzas from unlisted domains are rejected. |
| `XMPP_COMPONENT_MAX_INFLIGHT` | Max concurrent in-flight XMPP push deliveries | `int` | `1`–`10000` | `100` | Optional | Excess stanzas receive `<resource-constraint/>`. |
| `XMPP_COMPONENT_DELIVERY_TIMEOUT_MS` | Per-stanza delivery timeout (ms) | `int` | `1000`–`120000` | `20000` | Optional | Out of range crashes boot. |
| `XMPP_COMPONENT_MAX_STANZA_BYTES` | Max incoming XML stanza size (bytes) | `int` | `1024`–`1048576` | `65536` | Optional | Out of range crashes boot. |
| `XMPP_COMPONENT_RECONNECT_MIN_MS` | Min reconnect backoff (ms) | `int` | `100`–`3600000` | `1000` | Optional | Must be `<= XMPP_COMPONENT_RECONNECT_MAX_MS`. |
| `XMPP_COMPONENT_RECONNECT_MAX_MS` | Max reconnect backoff (ms) | `int` | `RECONNECT_MIN_MS`–`3600000` | `60000` | Optional | Must be `>= XMPP_COMPONENT_RECONNECT_MIN_MS`. |
| `XMPP_COMPONENT_INCLUDE_SUMMARY` | Include `last-message-body` in notification body | `bool` | `true`, `false` | `false` | Optional | Privacy trade-off: `false` avoids leaking message body in push text. |

---

## Deployment Environment Profiles (Independently Reproducible)

For local shell or release runs, save a profile to `.env` (`chmod 600 .env`) and load it with `set -a; source .env; set +a` before starting `erlang-notifier`.

### Profile A: Direct FCM (Stateless, No Database/RabbitMQ)
```dotenv
API_ENABLED=true
HTTP_PORT=8080
API_KEY=replace-with-strong-random-key
TOKEN_STORE=none
AMQP_ENABLED=false
XMPP_COMPONENT_ENABLED=false
FCM_SERVICE_ACCOUNT_JSON=/absolute/path/to/secrets/service-account.json
FCM_PROJECT_ID=your-firebase-project-id
```

### Profile B: REST + PostgreSQL + Generic RabbitMQ
```dotenv
API_ENABLED=true
HTTP_PORT=8080
API_KEY=replace-with-strong-random-key
TOKEN_STORE=postgres
POSTGRES_HOST=localhost
POSTGRES_PORT=5432
POSTGRES_USER=notifier
POSTGRES_PASSWORD=replace-with-db-password
POSTGRES_DATABASE=notifier
POSTGRES_SSL=false
AMQP_ENABLED=true
AMQP_HOST=localhost
AMQP_PORT=5672
AMQP_USER=notifier
AMQP_PASSWORD=replace-with-rmq-password
AMQP_VHOST=/
AMQP_QUEUE=notifier.events
AMQP_EXCHANGE=notifier
AMQP_ROUTING_KEYS=#
AMQP_DECLARE=true
FCM_SERVICE_ACCOUNT_JSON=/absolute/path/to/secrets/service-account.json
FCM_PROJECT_ID=your-firebase-project-id
```

### Profile C: Native MongooseIM 6.6.0 HTTP Integration (Isolated LAN / Behind Proxy)
```dotenv
API_ENABLED=true
HTTP_PORT=8080
API_KEY=
TOKEN_STORE=none
AMQP_ENABLED=false
XMPP_COMPONENT_ENABLED=false
MONGOOSEIM_HTTP_ROUTE=/v3/notification/:device_id
FCM_SERVICE_ACCOUNT_JSON=/absolute/path/to/secrets/service-account.json
FCM_PROJECT_ID=your-firebase-project-id
```
Note: `API_KEY` is empty here because stock MongooseIM 6.6.0 cannot send `Authorization: Bearer`. Use an isolated network/mTLS or inject `Authorization: Bearer` at a reverse proxy.

### Profile D: Native MongooseIM 6.6.0 RabbitMQ Integration
```dotenv
API_ENABLED=true
HTTP_PORT=8080
API_KEY=replace-with-strong-random-key
TOKEN_STORE=postgres
POSTGRES_HOST=localhost
POSTGRES_PORT=5432
POSTGRES_USER=notifier
POSTGRES_PASSWORD=replace-with-db-password
POSTGRES_DATABASE=notifier
POSTGRES_SSL=false
AMQP_ENABLED=true
AMQP_HOST=localhost
AMQP_PORT=5672
AMQP_USER=notifier
AMQP_PASSWORD=replace-with-rmq-password
AMQP_VHOST=/
AMQP_DECLARE=true
MONGOOSEIM_AMQP_QUEUE=mongooseim.events
MONGOOSEIM_AMQP_EXCHANGES=chat_msg,groupchat_msg
MONGOOSEIM_AMQP_EXCHANGE_TYPE=topic
MONGOOSEIM_AMQP_ROUTING_KEYS='#.chat_msg_recv,#.groupchat_msg_recv'
FCM_SERVICE_ACCOUNT_JSON=/absolute/path/to/secrets/service-account.json
FCM_PROJECT_ID=your-firebase-project-id
```
Token registration uses `http://localhost:8080/v1/tokens` with `-H 'Authorization: Bearer replace-with-strong-random-key'` matching `HTTP_PORT` and `API_KEY` above.
