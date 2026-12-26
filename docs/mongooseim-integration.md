# Native MongooseIM 6.6.0 Integration

`erlang-notifier` supports **unmodified, stock MongooseIM 6.6.0** through configuration alone using MongooseIM's built-in push and RabbitMQ modules. **No custom MongooseIM adapter, source modification, or patch is required.**

Assume MongooseIM 6.6.0 is already installed and functioning. *(Verification status: MongooseIM 5.1.0 was manually verified end-to-end; configuration examples below are updated and verified against official MongooseIM 6.6.0 documentation and marked as configured until live 6.6.0 testing is completed.)* Two native integration paths are supported (use one or the other, not both for the same messages):
1. **Native HTTP Push (`mod_push_service_mongoosepush`)**: MongooseIM sends XEP-0357 push requests to `POST /v3/notification/:device_id` on `erlang-notifier` (`API_ENABLED=true`). **Stateless**: does **not** require `TOKEN_STORE=postgres`; the device token is registered via XMPP `<enable xmlns='urn:xmpp:push:0' .../>`.
2. **Native RabbitMQ Events (`mod_event_pusher_rabbit`)**: MongooseIM publishes chat/groupchat events to RabbitMQ topic exchanges, and `erlang-notifier` consumes `chat_msg_recv` / `groupchat_msg_recv`, resolves tokens from PostgreSQL (`TOKEN_STORE=postgres`), and dispatches pushes. **Stateful**: requires PostgreSQL token registration via `POST /v1/tokens` (no XMPP push IQ needed).

## Supported Providers & Key Limitations
- **FCM (`service: fcm`)**: Supported for both `alert` and `data` pushes.
- **APNs (`service: apns`)**: Standard APNs alert/background pushes are **not** supported in this phase (`apns_voip` PushKit remains available on `POST /v3/notification`). Native HTTP requests with `service: apns` return **HTTP 501** (`unsupported_provider`, non-410) so MongooseIM preserves push subscriptions.
- **No cross-integration deduplication**: Enabling both HTTP push and RabbitMQ push for the same messages will send duplicate notifications.
- **RabbitMQ is not offline-only**: `mod_event_pusher_rabbit` emits events for all received messages regardless of recipient online/offline state, whereas `mod_push_service_mongoosepush` triggers according to MongooseIM's XEP-0357 offline/hibernated push rules.

---

## Safely Backing Up & Merging `mongooseim.toml`

1. **Always back up** your existing configuration before editing:
   ```bash
   sudo cp /etc/mongooseim/mongooseim.toml /etc/mongooseim/mongooseim.toml.bak
   ```
2. **Never replace** your entire `mongooseim.toml` with the snippets below — merge only the integration sections into your existing file and avoid duplicate `[modules.mod_event_pusher]` or `[outgoing_pools...]` TOML headers.
3. Do not enable unrelated modules that reference an unconfigured RDBMS pool (for example, `mod_private` defaults to RDBMS in some configs and will fail startup if no RDBMS pool exists).

---

## 1. Native HTTP Integration (`mod_push_service_mongoosepush`)

```text
XMPP client ──▶ MongooseIM (mod_event_pusher.push + mod_push_service_mongoosepush)
                     │ POST /v3/notification/:device_id
                     ▼
               erlang-notifier ──▶ notifier_dispatch ──▶ FCM ──▶ Mobile device
```

### 10-Step Setup Flow (Notifier Host vs XMPP Server)
1. **Prerequisites**:
   - **XMPP server (Ubuntu/Linux)**: Stock MongooseIM 6.6.0 running with two test accounts (`alice@<XMPP_DOMAIN>`, `bob@<XMPP_DOMAIN>`).
   - **Notifier host (Mac/Linux)**: Erlang/OTP 28+, Rebar3, `curl`, and reachability from the XMPP server to `<NOTIFIER_HOST>:<NOTIFIER_PORT>`.
2. **Required credentials and configuration**: Firebase `secrets/service-account.json` and `fcm_project_id`. Note: unmodified MongooseIM 6.6.0 cannot send `Authorization: Bearer` headers, so leave `api_key` empty (`<<>>`) on a private network or inject the header at a reverse proxy.
3. **Exact terminal commands**:
   - On **XMPP server**: `sudo cp /etc/mongooseim/mongooseim.toml /etc/mongooseim/mongooseim.toml.bak`
   - On **notifier host**: `test -f config/sys.local.config || cp config/sys.config config/sys.local.config`
4. **Exact configuration files and values**: Merge the TOML sections below into `/etc/mongooseim/mongooseim.toml` on the XMPP server; set `api_enabled`, `http_port`, `api_key`, `token_store = none`, `amqp_enabled = false`, `mongooseim_http_route`, `fcm_service_account_json`, and `fcm_project_id` in `config/sys.local.config` on the notifier host.
5. **Service startup order**: Start `erlang-notifier` first (`rebar3 shell --config config/sys.local.config`), verify `curl -i http://<NOTIFIER_HOST>:<NOTIFIER_PORT>/health` from the XMPP server, then restart MongooseIM (`sudo mongooseimctl restart`).
6. **Token registration**: Sent by Bob's XMPP client via XEP-0357 `<enable xmlns='urn:xmpp:push:0' .../>` (no `/v1/tokens` call).
7. **Test XMPP packet**: Disconnect Bob, then send `<message to='bob@<XMPP_DOMAIN>' type='chat' id='test-push-01'><body>Testing MongooseIM native HTTP notification</body></message>` from Alice.
8. **Expected response**: `<iq type='result' id='push-enable-1'/>` on registration; `HTTP 200 OK` (`{"id":"...","status":"ok"}`) from `POST /v3/notification/YOUR_FCM_TOKEN`.
9. **Verify delivery**: Confirm the push arrives on Bob's physical device (`HTTP 200` in logs only confirms FCM acceptance).
10. **Common failures & fixes**: `401` (non-empty `api_key` without proxy), no HTTP call (Bob is still online or wrong `pubsub.<XMPP_DOMAIN>`), `501` (`service=apns` is unsupported; subscription preserved).

### MongooseIM `mongooseim.toml` Additions
Merge these sections into `/etc/mongooseim/mongooseim.toml` (replace `<NOTIFIER_HOST>` and `<NOTIFIER_PORT>`):
```toml
[outgoing_pools.http.mongoose_push_http]
  scope = "global"
  workers = 50

  [outgoing_pools.http.mongoose_push_http.connection]
    host = "http://<NOTIFIER_HOST>:<NOTIFIER_PORT>"   # Use HTTPS/reverse proxy in production
    path_prefix = "/"
    request_timeout = 10000

[modules.mod_pubsub]
  plugins = ["push"]

[modules.mod_event_pusher]
  [modules.mod_event_pusher.push]
    backend = "mnesia"
    wpool.workers = 100
    virtual_pubsub_hosts = ["pubsub.@HOST@"]

[modules.mod_push_service_mongoosepush]
  pool_name = "mongoose_push_http"
  api_version = "v3"
  max_http_connections = 100

[modules.mod_offline]
  backend = "mnesia"
```

### Notifier Configuration & Auth Limitation
```bash
export API_ENABLED=true
export HTTP_PORT=<NOTIFIER_PORT>
export API_KEY=
export TOKEN_STORE=none
export AMQP_ENABLED=false
export MONGOOSEIM_HTTP_ROUTE=/v3/notification/:device_id
export FCM_SERVICE_ACCOUNT_JSON=/path/to/secrets/service-account.json
```
- **Auth limitation**: Unmodified MongooseIM 6.6.0 cannot send custom `Authorization: Bearer` headers. Either leave `API_KEY` empty on an isolated private network / mTLS boundary, or inject `Authorization: Bearer <API_KEY>` at a reverse proxy.
- **Connectivity check** (from MongooseIM host): `curl -i http://<NOTIFIER_HOST>:<NOTIFIER_PORT>/health`

### XEP-0357 Push Registration & Notification Test
1. Connect two XMPP accounts (e.g. `alice@<XMPP_DOMAIN>` and `bob@<XMPP_DOMAIN>`) to `<XMPP_SERVER_HOST>:5222`.
2. In **Bob's** XMPP XML Console, register the FCM device token via XEP-0357 (no `/v1/tokens` call needed):
```xml
<iq type='set' id='push-enable-1'>
  <enable xmlns='urn:xmpp:push:0'
          jid='pubsub.<XMPP_DOMAIN>'
          node='bob-android'>
    <x xmlns='jabber:x:data' type='submit'>
      <field var='FORM_TYPE'>
        <value>http://jabber.org/protocol/pubsub#publish-options</value>
      </field>
      <field var='service'>
        <value>fcm</value>
      </field>
      <field var='device_id'>
        <value>YOUR_FCM_TOKEN</value>
      </field>
      <field var='silent'>
        <value>false</value>
      </field>
    </x>
  </enable>
</iq>
```
Expect `<iq type='result' id='push-enable-1'/>`.
3. **Disconnect Bob** so he is offline, then send a message from **Alice's** XML Console:
```xml
<message to='bob@<XMPP_DOMAIN>' type='chat' id='test-push-01'>
  <body>Testing MongooseIM native HTTP notification</body>
</message>
```
MongooseIM invokes `POST /v3/notification/YOUR_FCM_TOKEN`. Verify on the physical device (HTTP `200` on notifier logs alone does not prove device delivery; check FCM delivery on the phone).

---

## 2. Native RabbitMQ Integration (`mod_event_pusher_rabbit`)

```text
XMPP client ──▶ MongooseIM (mod_event_pusher.rabbit) ──▶ RabbitMQ (chat_msg / groupchat_msg)
                                                               │
                                                               ▼
Mobile device ◀── FCM ◀── notifier_dispatch ◀── PostgreSQL ◀── notifier_mongooseim_amqp
```

### 10-Step Setup Flow (Notifier Host vs XMPP Server)
1. **Prerequisites**:
   - **XMPP server (Ubuntu/Linux)**: Stock MongooseIM 6.6.0 with two test accounts (`alice@<XMPP_DOMAIN>`, `bob@<XMPP_DOMAIN>`).
   - **Notifier host (Mac/Linux)**: Erlang/OTP 28+, Rebar3, `curl`, PostgreSQL (`token_store = postgres` is **mandatory**), and RabbitMQ reachable from both MongooseIM and `erlang-notifier`.
2. **Required credentials and configuration**: Firebase `secrets/service-account.json` and `fcm_project_id`, PostgreSQL credentials, RabbitMQ credentials, and optional `api_key`.
3. **Exact terminal commands**:
   - On **XMPP server**: `sudo cp /etc/mongooseim/mongooseim.toml /etc/mongooseim/mongooseim.toml.bak`
   - On **notifier host**: `docker compose up -d postgres rabbitmq && test -f config/sys.local.config || cp config/sys.config config/sys.local.config`
4. **Exact configuration files and values**: Merge `[outgoing_pools.rabbit.event_pusher]` and `[modules.mod_event_pusher.rabbit]` into `/etc/mongooseim/mongooseim.toml` on the XMPP server; set `token_store = postgres`, `pg_*`, `amqp_enabled = true`, `amqp_*`, `mongooseim_amqp_queue = <<"mongooseim.events">>`, `mongooseim_amqp_exchanges`, `mongooseim_amqp_routing_keys`, `mongooseim_amqp_include_summary = false`, and FCM settings in `config/sys.local.config` on the notifier host.
5. **Service startup order**: Start PostgreSQL and RabbitMQ first, then start `erlang-notifier` (`rebar3 shell --config config/sys.local.config`) so exchanges/queues are declared, verify `curl -s http://localhost:8080/health` reports `"token_store":"postgres"` and `"amqp":"connected"`, then restart MongooseIM (`sudo mongooseimctl restart`).
6. **Token registration**: Register Bob's FCM token against his **lowercase bare JID** via `POST /v1/tokens` (see below).
7. **Test XMPP packet**: Send `<message to='bob@<XMPP_DOMAIN>' type='chat' id='test-rmq-01'><body>Testing MongooseIM native RabbitMQ</body></message>` from Alice.
8. **Expected response**: `HTTP/1.1 204 No Content` on `POST /v1/tokens`; `rabbitmqctl list_queues name consumers` shows `mongooseim.events` with `1` consumer.
9. **Verify delivery**: Confirm the push arrives on Bob's physical device (`mongooseim_amqp_include_summary = false` strips sender/body from FCM by default).
10. **Common failures & fixes**: `token_store` not `postgres` (startup/routing fails), `"amqp":"disconnected"` (RabbitMQ bound only to `127.0.0.1` or wrong credentials), no bindings (`erlang-notifier` not started with `amqp_declare = true`).

### MongooseIM `mongooseim.toml` Additions
Merge these sections into `/etc/mongooseim/mongooseim.toml` (replace `<AMQP_HOST>`, `<AMQP_USER>`, `<AMQP_PASSWORD>`):
```toml
[outgoing_pools.rabbit.event_pusher]
  workers = 10

  [outgoing_pools.rabbit.event_pusher.connection]
    host = "<AMQP_HOST>"
    port = 5672
    username = "<AMQP_USER>"
    password = "<AMQP_PASSWORD>"
    confirms_enabled = false

[modules.mod_event_pusher]
  [modules.mod_event_pusher.rabbit]
    presence_exchange.name = "presence"
    chat_msg_exchange.name = "chat_msg"
    chat_msg_exchange.sent_topic = "chat_msg_sent"
    chat_msg_exchange.recv_topic = "chat_msg_recv"
    groupchat_msg_exchange.name = "groupchat_msg"
    groupchat_msg_exchange.sent_topic = "groupchat_msg_sent"
    groupchat_msg_exchange.recv_topic = "groupchat_msg_recv"
```

### Notifier Environment Configuration
```bash
export API_ENABLED=true
export HTTP_PORT=<NOTIFIER_PORT>
export API_KEY=replace-with-strong-random-key
export TOKEN_STORE=postgres
export POSTGRES_HOST=localhost
export POSTGRES_PORT=5432
export POSTGRES_USER=notifier
export POSTGRES_PASSWORD=YOUR_POSTGRES_PASSWORD
export POSTGRES_DATABASE=notifier
export POSTGRES_SSL=false

export AMQP_ENABLED=true
export AMQP_HOST=<AMQP_HOST>
export AMQP_PORT=5672
export AMQP_USER=<AMQP_USER>
export AMQP_PASSWORD=<AMQP_PASSWORD>
export AMQP_VHOST=/
export AMQP_DECLARE=true

export MONGOOSEIM_AMQP_QUEUE=mongooseim.events
export MONGOOSEIM_AMQP_EXCHANGES=chat_msg,groupchat_msg
export MONGOOSEIM_AMQP_EXCHANGE_TYPE=topic
export MONGOOSEIM_AMQP_ROUTING_KEYS='#.chat_msg_recv,#.groupchat_msg_recv'
export MONGOOSEIM_AMQP_INCLUDE_SUMMARY=false   # default; see Privacy below
export FCM_SERVICE_ACCOUNT_JSON=/path/to/secrets/service-account.json
```
> **Shell quoting:** Always single-quote `'#.chat_msg_recv,#.groupchat_msg_recv'` in shell exports so `#` is not treated as a comment.

### Privacy: message content in pushes
`MONGOOSEIM_AMQP_INCLUDE_SUMMARY` (default `false`) controls whether message content reaches FCM. With `false`, the whole FCM payload, including `data`, has no sender or body, for both `chat_msg` and `groupchat_msg` events. Set it to `true` only if you accept message text passing through the push provider.

### Delivery, retries and consumer restarts
- Each subscription uses a unique consumer tag. An ack, retry or requeue that belongs to an older subscription (for example after a reconnect) is dropped, never applied to the new channel.
- Only failures to submit a delivery (token store or worker pool unavailable) are requeued, after a short delay so the broker does not redeliver in a tight loop. Other failures (malformed events, unknown users) are rejected without requeue.
- If a subscribe fails, the channel is closed and unlinked before the retry, so failed attempts do not leak channels.
- Do not enable the HTTP and RabbitMQ integrations together for the same events: there is no deduplication, so users get duplicate notifications.

### PostgreSQL Token Registration & Notification Test (No XMPP Push IQ Needed)
Register Bob's FCM token against his **lowercase bare JID** via `POST /v1/tokens`:
```bash
curl -i -X POST http://<NOTIFIER_HOST>:<NOTIFIER_PORT>/v1/tokens \
  -H 'Authorization: Bearer replace-with-strong-random-key' \
  -H 'Content-Type: application/json' \
  -d '{
    "user_id": "bob@<XMPP_DOMAIN>",
    "provider": "fcm",
    "platform": "android",
    "token": "YOUR_FCM_TOKEN"
  }'
```
Expect `HTTP/1.1 204 No Content`.

Validate RabbitMQ queue/bindings and send a test XMPP message from Alice to Bob:
```bash
rabbitmqctl list_queues name consumers messages
rabbitmqctl list_bindings
```
Confirm `mongooseim.events` has `1` consumer and bindings for `#.chat_msg_recv` / `#.groupchat_msg_recv`. Then send an XMPP message to `bob@<XMPP_DOMAIN>` and confirm delivery on the physical device.

### Cross-Machine RabbitMQ Connectivity Note
If MongooseIM and RabbitMQ run on separate hosts, ensure RabbitMQ is not bound exclusively to `127.0.0.1` (for example, check `NODE_IP_ADDRESS` in `rabbitmq-env.conf` and `listeners.tcp.*` in `rabbitmq.conf`) and verify `nc -vz -w 5 <AMQP_HOST> 5672` from the MongooseIM host.

---

## 3. Switching Between HTTP and RabbitMQ Configs

Keep separate backups of your **complete** working `mongooseim.toml` files (never overwrite with partial snippets):
```bash
# Save full working configs after verifying each mode
sudo cp /etc/mongooseim/mongooseim.toml /etc/mongooseim/mongooseim.toml.http-working
sudo cp /etc/mongooseim/mongooseim.toml /etc/mongooseim/mongooseim.toml.rabbit-working

# Switch cleanly (e.g. to RabbitMQ)
sudo mongooseimctl stop
sudo cp /etc/mongooseim/mongooseim.toml.rabbit-working /etc/mongooseim/mongooseim.toml
sudo mongooseimctl start
sudo mongooseimctl status
```
