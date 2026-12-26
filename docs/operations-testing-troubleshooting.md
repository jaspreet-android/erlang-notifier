# Testing, Verification Status & Troubleshooting

## 1. Automated Tests & Quality Checks

Run all commands from the repository root (`Makefile` targets):

| Check | Command | External Services Needed | What It Validates |
| :--- | :--- | :--- | :--- |
| **Format check** | `make fmt-check` (`rebar3 fmt --check`) | None | Code formatting compliance |
| **Compile** | `make compile` (`rebar3 compile`) | None | Erlang/OTP 28+ compilation |
| **Xref** | `make xref` (`rebar3 xref`) | None | Undefined/unused function calls |
| **Dialyzer** | `make dialyzer` (`rebar3 dialyzer`) | None | Static type & contract checks |
| **EUnit** | `make eunit` (`rebar3 eunit`) | None | Unit tests (`notifier_event`, `notifier_config`, `notifier_credentials`, `notifier_xmpp_*`) |
| **Common Test (offline)** | `make ct` (`rebar3 ct --cover`) | None (DB/AMQP groups skip) | REST API suite, boot matrix, XMPP component suite and `notifier_mongooseim_SUITE` |
| **Full CI (`test-all` / `check`)** | `make check` | Docker (Postgres + RabbitMQ) | `fmt-check`, `compile`, `xref`, `dialyzer`, EUnit, and all CT suites |

> **Important:** Automated tests simulate MongooseIM requests and use **mocked** FCM/APNs endpoints. Passing `make check` proves code and protocol correctness, **not** live mobile device delivery. Live delivery requires real Firebase/APNs credentials and a physical device token.

### Manual End-to-End Validation Checklist
1. Run `curl -s http://localhost:${HTTP_PORT:-8080}/health` and confirm all enabled components are `configured` / `postgres` / `connected`.
2. Send a synchronous direct FCM test via `POST /v3/notification?sync=true` (or `POST /v3/notification/<DEVICE_TOKEN>`) and confirm `200 OK` + notification on the physical device.
3. If using `TOKEN_STORE=postgres`, register a token via `POST /v1/tokens` (`204`), then send a `user_id` notification via `POST /v3/notification?sync=true`.
4. If using MongooseIM HTTP or RabbitMQ, send an XMPP message from Alice to Bob (offline for HTTP push) and confirm mobile delivery.

---

## 2. Verified Functionality vs Remaining Limitations

| Area | Status | Notes |
| :--- | :--- | :--- |
| **Code & automated suites** | **Verified (with local PG & RabbitMQ)** | `fmt-check`, `compile`, `xref`, `dialyzer`, `eunit` (178/178), and `ct` (97/97, including all PostgreSQL and RabbitMQ cases in `notifier_integration_SUITE` against local services; push providers mocked at HTTP seam) pass. |
| **Stock MongooseIM 5.1.0 (no source patch)** | **Manually verified** | Tested on Ubuntu with `erlang-notifier` on macOS (`examples/otp_app`). |
| **Stock MongooseIM 6.6.0 (no source patch)** | **Configured for 6.6.0** | Docs and config updated for MongooseIM 6.6.0; live E2E against 6.6.0 not yet manually verified. |
| **Native MongooseIM HTTP (`POST /v3/notification/:device_id`)** | **Manually verified** | Tested with Psi+ XEP-0357 registration and actual Android FCM delivery. |
| **Native MongooseIM RabbitMQ (`mod_event_pusher_rabbit`)** | **Manually verified** | Tested cross-machine with PostgreSQL token lookup (`POST /v1/tokens`) and actual Android FCM delivery. |
| **Cross-machine RabbitMQ LAN listener** | **Manually verified** | Verified with foreground `rabbitmq-server` after removing `NODE_IP_ADDRESS=127.0.0.1` and binding LAN IP. |
| **APNs VoIP (`apns_voip`)** | Automated tests only | Live iOS PushKit (`apns_voip`) device delivery **not** manually verified (distinct from iOS FCM delivery via FCM's APNs bridge). |
| **ejabberd XMPP component (`XMPP_COMPONENT_ENABLED`)** | **Manually verified (FCM)** | Live ejabberd XEP-0114 / XEP-0357 FCM delivery manually verified by the user; replica/rolling-deploy behaviour and `apns_voip` over XMPP remain unverified/out of scope. |
| **Simultaneous HTTP + RabbitMQ** | **Not supported (duplicates)** | No cross-integration deduplication; do not enable both for the same messages. |
| **Production TLS / mTLS / reverse proxy** | **Not verified in recent run** | Recent E2E testing used an isolated trusted LAN (`http://<NOTIFIER_HOST>:<NOTIFIER_PORT>`). |
| **RabbitMQ background service after listener edit** | **Not verified** | Foreground `rabbitmq-server` was verified; `brew services` restart after config edit was not. |

---

## 3. Troubleshooting (Organized by Symptom)

### Notifier Fails to Boot
- **`{invalid_xmpp_config, Errors}` / `mongooseim_amqp_queue_conflict` / `mongooseim_amqp_requires_token_store` / `invalid_mongooseim_http_route`**:
  - **Cause**: Invalid env var (e.g. `MONGOOSEIM_AMQP_QUEUE` equals `AMQP_QUEUE`, `MONGOOSEIM_AMQP_QUEUE` is set while `TOKEN_STORE` is not `postgres`, or `MONGOOSEIM_HTTP_ROUTE` missing `:device_id`).
  - **Fix**: Check [docs/configuration.md](configuration.md) and fix the env var before restarting.
- **`migrations_failed` / `econnrefused` on port `5432`**:
  - **Cause**: `TOKEN_STORE=postgres` is set, but PostgreSQL is down, unreachable, or credentials/permissions failed.
  - **Diagnostic**: `PGPASSWORD="$POSTGRES_PASSWORD" psql -h "$POSTGRES_HOST" -p "$POSTGRES_PORT" -U "$POSTGRES_USER" -d "$POSTGRES_DATABASE" -c 'SELECT 1;'`
  - **Fix**: Start PostgreSQL, verify user/database/schema permissions, and retry.

### Health Check Shows `not_configured` or `disconnected`
- **`fcm: not_configured`** even though `.env` exists:
  - **Cause**: `.env` is not auto-loaded in local shell (`rebar3 shell`), or `FCM_SERVICE_ACCOUNT_JSON` path is unreadable.
  - **Fix**: Run `set -a; source .env; set +a` before starting the VM, and verify `test -r $FCM_SERVICE_ACCOUNT_JSON`.
- **`amqp: disconnected`**:
  - **Diagnostic**: `nc -vz -w 5 <AMQP_HOST> 5672` and `rabbitmq-diagnostics listeners`.
  - **Fix**: Ensure RabbitMQ is running, listening on the target interface (not only `127.0.0.1`), and firewall allows TCP `5672`.

### Cross-Machine RabbitMQ Issues
- **Ubuntu MongooseIM cannot reach macOS RabbitMQ on port 5672**:
  - **Cause**: Homebrew RabbitMQ often defaults to `NODE_IP_ADDRESS=127.0.0.1` in `/opt/homebrew/etc/rabbitmq/rabbitmq-env.conf`.
  - **Fix**: Back up `/opt/homebrew/etc/rabbitmq/rabbitmq-env.conf`, remove loopback-only restriction, bind LAN IP in `rabbitmq.conf` (`listeners.tcp.2 = <LAN_IP>:5672`), and restart (`rabbitmq-server`).
- **Remote RabbitMQ auth failure (`ACCESS_REFUSED`)**:
  - **Cause**: Using `guest` remotely (RabbitMQ restricts `guest` to `localhost`) or missing vhost permissions.
  - **Fix**: Create a dedicated user (`rabbitmqctl add_user ...`) and grant permissions on `/`.
- **Messages published to RabbitMQ but no notification sent**:
  - **Diagnostic**: `rabbitmqctl list_queues name consumers messages` and `rabbitmqctl list_bindings`.
  - **Fix**: Verify `mongooseim.events` has a consumer (`MONGOOSEIM_AMQP_QUEUE` set), `chat_msg` / `groupchat_msg` are bound with `#.chat_msg_recv,#.groupchat_msg_recv` (quoted in shell!), `TOKEN_STORE=postgres` is enabled, and the recipient's **lowercase bare JID** (`bob@localhost`) is registered via `POST /v1/tokens`.

### MongooseIM HTTP Push Issues
- **MongooseIM fails to start (`nodedown` / `mod_private` RDBMS error)** after editing `mongooseim.toml`:
  - **Cause**: Replaced `mongooseim.toml` with a partial snippet instead of merging into the existing config, or enabled modules requiring an unconfigured RDBMS pool.
  - **Diagnostic**: `sudo mongooseimctl status` and `sudo mongooseimctl live`.
  - **Fix**: Restore from your backup (`mongooseim.toml.bak`), merge only the required `[outgoing_pools.http.mongoose_push_http]`, `[modules.mod_pubsub]`, `[modules.mod_event_pusher.push]`, `[modules.mod_push_service_mongoosepush]`, and `[modules.mod_offline]` sections without duplicating TOML headers.
- **Offline messages do not trigger push**:
  - **Cause**: `mod_offline` or `virtual_pubsub_hosts` missing, or recipient did not send `<enable xmlns='urn:xmpp:push:0' .../>` IQ.
- **Notifier unreachable from MongooseIM machine (`econnrefused` / timeout)**:
  - **Diagnostic**: Run `curl -i http://<NOTIFIER_IP>:8081/health` from the MongooseIM host.
  - **Fix**: Check `HTTP_PORT` matches `mongooseim.toml` (`8081` vs `8080`) and allow the port in the host firewall.
- **Corrupted routing keys or XML after copy-paste**:
  - **Cause**: Rich-text chat apps can convert quotes/hashes or strip `#` in shell commands.
  - **Fix**: Always single-quote `export MONGOOSEIM_AMQP_ROUTING_KEYS='#.chat_msg_recv,#.groupchat_msg_recv'` in shell.

### FCM Delivery Errors
- **`404 UNREGISTERED`**: Device token expired or app uninstalled. Obtain a fresh FCM token from the device.
- **`403 SENDER_ID_MISMATCH`**: `FCM_PROJECT_ID` / `service-account.json` does not match the Firebase project compiled into the mobile app.
- **`401` on `/v3/notification/:device_id`**: `API_KEY` is set on `erlang-notifier` while stock MongooseIM 6.6.0 cannot send `Authorization: Bearer`. Clear `API_KEY` on an isolated LAN or inject the header at a reverse proxy.
