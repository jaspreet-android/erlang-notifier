# XMPP push component (XEP-0114 / partial XEP-0357)

erlang-notifier can act as an **XMPP push service**: an external component
(XEP-0114, `jabber:component:accept`) that connects to your XMPP server and
receives the push publishes that ejabberd's `mod_push` sends for XEP-0357
"push-enabled" sessions. Each publish is delivered as a high-priority FCM
**data** message to the device token the client registered.

**It is disabled by default.** Nothing XMPP-related starts unless
`XMPP_COMPONENT_ENABLED=true`. With it off, REST, RabbitMQ, FCM, APNs and the
token store behave exactly as before.

> **Partial XEP-0357 support.** This is an "app server" for the publish side
> only. It does not implement publish-options credential checks (`secret`),
> APNs/VoIP delivery, user/JID-to-token mapping or any client-side
> enable/disable handling (that is the XMPP server's job). It is not a fully
> compliant XEP-0357 push service.

## Architecture

```
client ──<enable/> (token in publish-options)──► ejabberd (mod_push)
                                                    │ XEP-0114 TCP stream
                                                    ▼
                         notifier_xmpp_component ──► worker ──► notifier_dispatch:deliver/2 ──► FCM
```

Supervision (`src/xmpp/`), started under `erlang_notifier_sup` only when enabled:

- `notifier_xmpp_sup` (permanent) with two children, in start order:
  - `notifier_xmpp_workers`: `simple_one_for_one` supervisor of temporary
    delivery workers. A sibling of the component, so a component crash never
    kills a worker during its token bookkeeping.
  - `notifier_xmpp_keeper`: starts `notifier_xmpp_component` and restarts it
    after any exit with backoff (5 s doubling to 5 min, reset after 10 min up).
    A crashing component can neither loop tightly nor take REST/RabbitMQ down.
- `notifier_xmpp_component`: owns one TCP connection. Connects, sends the
  stream header and `<handshake/>` (`hex(sha1(StreamId ++ Secret))`), then
  handles stanzas. Connection loss is handled inside the component with its
  own reconnect backoff (`XMPP_COMPONENT_RECONNECT_MIN_MS` to `_MAX_MS`,
  +/-20% jitter, reset after a successful handshake). A whitespace keepalive is
  sent while connected.
- Each publish runs in a temporary worker that calls
  `notifier_dispatch:deliver/2` directly (no REST or RabbitMQ hop). The IQ is
  answered after FCM replies.
- Every job is tagged with the connection generation it arrived on. A result
  for an older generation (the connection dropped meanwhile) is discarded, never
  written to the new stream.
- Workers are never killed on timeout: `deliver/2` does token bookkeeping
  (mark success, delete dead tokens) after the provider answers. An overdue
  worker keeps its in-flight slot until it ends; it is bounded by the provider
  HTTP timeout and the token-store pool timeout.

The XMPP config is validated at boot: if enabled but invalid, the application
fails to start with `{invalid_xmpp_config, Errors}` and logs
`xmpp_config_invalid`.

## Configuration

All settings are OS environment variables (or the lowercase key in
`sys.config`, e.g. `xmpp_component_domain`), defined in `SETTINGS` in
`src/core/notifier_config.erl` and validated by
`notifier_config:xmpp_component_config/0`. Validation runs only when enabled.

| Variable | Default | Validation | Purpose |
|---|---|---|---|
| `XMPP_COMPONENT_ENABLED` | `false` | boolean | Start the component. |
| `XMPP_COMPONENT_HOST` | `localhost` | non-empty | XMPP server's component listener host. |
| `XMPP_COMPONENT_PORT` | `5275` | 1..65535 | Component listener port. |
| `XMPP_COMPONENT_DOMAIN` | (empty) | required, bare domain | The component's domain (e.g. `push.example.com`); lowercased. Publishes addressed elsewhere get `cancel/item-not-found`. |
| `XMPP_COMPONENT_SECRET` | (empty) | required, non-empty | Shared secret of the component listener. Never logged. |
| `XMPP_COMPONENT_ALLOWED_FROM` | (empty) | required, comma-separated bare domains | Exact sender allow-list: the XMPP server domains allowed to publish (e.g. `localhost`). Lowercased; no `@`, `/` or wildcards. |
| `XMPP_COMPONENT_MAX_INFLIGHT` | `100` | 1..10000 | Max concurrent deliveries; excess publishes get `wait/resource-constraint` at once. The limit counts the live children of `notifier_xmpp_workers`, so workers that outlive a component restart still count against it. |
| `XMPP_COMPONENT_DELIVERY_TIMEOUT_MS` | `20000` | 1000..120000 | Reply deadline per publish; after it the IQ is answered `wait/remote-server-timeout`. |
| `XMPP_COMPONENT_MAX_STANZA_BYTES` | `65536` | 1024..1048576 | Largest accepted stanza; larger input closes the stream with `policy-violation`. |
| `XMPP_COMPONENT_RECONNECT_MIN_MS` | `1000` | 100..3600000 | Initial reconnect delay. |
| `XMPP_COMPONENT_RECONNECT_MAX_MS` | `60000` | `RECONNECT_MIN_MS`..3600000 | Reconnect delay cap. |
| `XMPP_COMPONENT_INCLUDE_SUMMARY` | `false` | boolean | Forward `last_message_sender` / `last_message_body` from the push summary to FCM. Off by default because they are message content. |

FCM must be configured (`FCM_SERVICE_ACCOUNT_JSON`, see the main README);
without it publishes fail with a temporary `wait` error.

## ejabberd configuration

An external component listener and `mod_push` (values are placeholders; keep
the secret out of version control):

```yaml
listen:
  -
    port: 5275
    ip: "127.0.0.1"
    module: ejabberd_service
    hosts:
      "push.example.com":
        password: "<component secret>"

modules:
  mod_push: {}
```

Then run the notifier with, for a server whose users are `@localhost`:

```bash
XMPP_COMPONENT_ENABLED=true
XMPP_COMPONENT_HOST=127.0.0.1
XMPP_COMPONENT_PORT=5275
XMPP_COMPONENT_DOMAIN=push.example.com
XMPP_COMPONENT_SECRET=<component secret>
XMPP_COMPONENT_ALLOWED_FROM=localhost
```

`mod_push`'s `include_sender` / `include_body` options control what ejabberd
puts in the summary; the notifier forwards those fields only with
`XMPP_COMPONENT_INCLUDE_SUMMARY=true`.

## Client enablement and publish flow

1. The client gets an FCM registration token on the device.
2. It enables push on its XMPP session (XEP-0357), putting the token in the
   publish-options form:

```xml
<iq type='set' id='push-1'>
  <enable xmlns='urn:xmpp:push:0' jid='push.example.com' node='any-node-id'>
    <x xmlns='jabber:x:data' type='submit'>
      <field var='FORM_TYPE'><value>http://jabber.org/protocol/pubsub#publish-options</value></field>
      <field var='token'><value>FCM_TOKEN</value></field>
      <field var='provider'><value>fcm</value></field>
      <field var='platform'><value>android</value></field>
    </x>
  </enable>
</iq>
```

3. When the client is offline or its stream is hibernated and a message
   arrives, ejabberd sends the component an IQ publish (below).
4. The component validates it, delivers an FCM data message and replies to the
   IQ according to the outcome.

The FCM data message carries `xmpp_push=1`, `xmpp_node`, `xmpp_server` (the
sender domain), `message_count` and `pending_subscription_count` when present,
and `last_message_sender` / `last_message_body` only with
`XMPP_COMPONENT_INCLUDE_SUMMARY=true`. The app should wake up and fetch
messages over XMPP.

## Stanza contract

Accepted publish (`iq type='set'`, in the `jabber:component:accept` stream):

```xml
<iq type='set' id='...' from='localhost' to='push.example.com'>
  <pubsub xmlns='http://jabber.org/protocol/pubsub'>
    <publish node='any-node-id'>
      <item>
        <notification xmlns='urn:xmpp:push:0'>
          <x xmlns='jabber:x:data'>  <!-- optional -->
            <field var='FORM_TYPE'><value>urn:xmpp:push:summary</value></field>
            <field var='message-count'><value>1</value></field>
          </x>
        </notification>
      </item>
    </publish>
    <publish-options>
      <x xmlns='jabber:x:data' type='submit'>
        <field var='FORM_TYPE'><value>http://jabber.org/protocol/pubsub#publish-options</value></field>
        <field var='token'><value>FCM_TOKEN</value></field>
      </x>
    </publish-options>
  </pubsub>
</iq>
```

Rules (`src/xmpp/notifier_xmpp_push.erl`):

- `id` (up to 256 bytes), `from` and `to` must be present and valid. `to` must
  equal `XMPP_COMPONENT_DOMAIN` (case-insensitive).
- `from` must be a bare domain (no `@`, no `/`) exactly in
  `XMPP_COMPONENT_ALLOWED_FROM`.
- `node`: required, 1..1024 bytes. `<item>` and `<notification
  xmlns='urn:xmpp:push:0'>` are required.
- Publish-options: `FORM_TYPE` must be
  `http://jabber.org/protocol/pubsub#publish-options`. Each field at most once.
  - `token` (required): 1..4096 bytes of printable ASCII.
  - `provider` (optional, default `fcm`): only `fcm`. Anything else, including
    `apns_voip`, is answered `cancel/feature-not-implemented`.
  - `platform` (optional, default `unknown`): `android`, `ios`, `web` or
    `unknown`.
  - Other fields (including `secret`) are ignored.
- Summary (`urn:xmpp:push:summary`) is optional and advisory: counts must be
  numbers; sender up to 256 and body up to 512 bytes. A malformed summary is
  dropped, never fatal.
- `iq type='get'` with an empty disco#info query gets identity `pubsub/push`
  and features `disco#info` and `urn:xmpp:push:0`. Other IQs get
  `cancel/service-unavailable`. IQ results/errors, `<message>` and
  `<presence>` are dropped.

## Replies: temporary `wait` vs permanent errors

ejabberd's `mod_push` **disables the push session on any error whose type is
not `wait`**. Only three situations do that on purpose: a dead token, a
malformed publish, and an unauthorised sender or wrong recipient.

| Situation | Reply |
|---|---|
| Delivered | IQ result |
| Token dead (FCM `UNREGISTERED` / invalid) | `cancel` / `item-not-found` |
| Any other provider failure (`{failed, Status, _}`, see below) | `wait` / `internal-server-error` |
| Delivery worker crashed | `wait` / `internal-server-error` |
| Delivery timeout | `wait` / `remote-server-timeout` |
| Too many in flight | `wait` / `resource-constraint` |
| Malformed publish | `modify` / `bad-request` |
| Unsupported provider | `cancel` / `feature-not-implemented` |
| Sender domain not allowed | `auth` / `forbidden` |
| Wrong `to` domain | `cancel` / `item-not-found` |

If the connection drops before a result is ready, no reply is sent for that
publish (results from an older connection generation are discarded).

Provider failures in detail. The component does not interpret the status: every
`{failed, Status, Detail}` from `notifier_dispatch:deliver/2` becomes
`wait` / `internal-server-error` (metric label `delivery_failed`). That
includes failures that are not really temporary, so that a configuration
problem on our side never makes ejabberd delete users' push sessions:

| FCM situation (`notifier_fcm:send/2`) | Outcome | Reply |
|---|---|---|
| No service account loaded (`notifier_fcm_oauth:get_token/0` returns `{error, not_configured}`) | `{failed, not_configured, fcm_credentials_missing}`, no HTTP call | `wait` |
| Service account loaded but no project id | `{failed, not_configured, no_project_id}`, no HTTP call | `wait` |
| OAuth token minting fails | `{failed, auth_error, Reason}` | `wait` |
| FCM answers 401 twice (one re-auth retry) or 403 | `{failed, auth_error, Body}` | `wait` |
| 429, 5xx or transport error after 3 attempts (250 ms, 500 ms backoff) | `{failed, rate_limited \| server_error \| transport_error, _}` | `wait` |
| 400 not about the token (payload problem) | `{failed, invalid_payload, _}` | `wait` |
| Other HTTP status | `{failed, unexpected, _}` | `wait` |
| Provider crash (caught in `notifier_dispatch`) | `{failed, internal_error, _}` | `wait` |
| 404 `UNREGISTERED`, or 400 naming the registration token | `{dead, unregistered \| invalid_token, _}` (token deleted from the store if present) | `cancel` / `item-not-found` |

Consequence: with FCM not configured the component still connects and
answers every publish `wait` / `internal-server-error` at once. `wait` only
means ejabberd keeps the push session; it does not mean anything retries the
notification. Neither the component nor ejabberd queues or resends it, so
that notification is lost; the user gets a push again only when a later
event makes ejabberd send a new publish. Fixing FCM needs a notifier
restart, which is itself a disconnection window (see below), so clients may
have to enable push again afterwards.

The only retries are inside `notifier_fcm` (up to 3 attempts for 429, 5xx
and transport errors, 250 ms then 500 ms apart, plus one re-auth retry on
401). They all run within `XMPP_COMPONENT_DELIVERY_TIMEOUT_MS`. If the
deadline passes first, the publish is answered `wait` /
`remote-server-timeout`; the worker is not stopped, so FCM may still deliver
that push afterwards, and its late result is discarded.

## Security

- **Sender allow-list.** Only exact bare server domains in
  `XMPP_COMPONENT_ALLOWED_FROM` may publish. The listener should also be bound
  to a private address (the example uses `127.0.0.1`).
- **Token-ownership limitation (known).** The component does not check that the
  token in a publish belongs to the user whose session triggered it, and it
  does not implement the XEP-0357 `secret` publish option. A user of an
  allowed server can enable push with any FCM token and cause data messages to
  that device. The payload carries no message content by default. This is a
  documented, accepted limitation.
- **No logging of tokens, secrets or payloads.** Logs carry event ids, outcome
  tags and reason tags only.
- **Secret handling.** The secret is wrapped in a function before it goes into
  supervisor child specs and process state, so supervisor reports, crash
  reports and printed configs show `#Fun<...>` instead of the value.
  `format_status/1` on the component and keeper hides the secret, drops the XML
  parser buffer, reduces jobs to a count and reduces the last message and exit
  reason to a tag. A component crash logs only the class, a reason tag and up
  to three call frames without arguments.
  - Function wrapping **is not encryption and not a security boundary**. The
    secret is in node memory in clear.
  - `sys:get_state/1` returns the raw process state (queued jobs, JIDs, the
    wrapped secret), and anyone who can run code on the node can unwrap it.
    **Access to the Erlang node (remote shell, distribution cookie) is
    privileged** and must be protected accordingly.

## Disconnection, replicas and rolling deploys

- While the component is disconnected, ejabberd cannot deliver publishes to
  it and returns an error to `mod_push`, which **disables (deletes) the
  affected push sessions**. Those users get no more pushes until their client
  enables push again.
- Clients should re-send `<enable/>` on every login/resume, so a lost push
  session heals on the next connection.
- **Replicas:** run the component in one instance only (set
  `XMPP_COMPONENT_ENABLED=true` on a single replica) unless you have verified
  how your ejabberd version handles several connections for the same component
  domain. This has not been verified against real ejabberd.
- **Rolling deploys:** each restart of the XMPP-enabled instance is a
  disconnection window. Keep it short (start the new instance promptly; the
  component reconnects from `XMPP_COMPONENT_RECONNECT_MIN_MS`) and deploy
  when traffic is low.

## Observability

- `/health` has `components.xmpp`: `disabled`, `connected`, `connecting`
  (handshake in progress), `disconnected` (reconnecting), `restarting` (keeper
  waiting after a crash) or `down`.
- `notifier_xmpp_inflight` is the live worker count. After a component crash the keeper resets it to 0, the restarted component recounts the surviving workers at once, and a refresh every second lowers it as they finish. In that first second the gauge can briefly read below the true worker count; the `max_inflight` limit itself always uses the live count.
- Metrics: `notifier_xmpp_connected` (gauge), `notifier_xmpp_inflight` (gauge),
  `notifier_xmpp_stanzas_total{result}` and
  `notifier_xmpp_component_restarts_total`.

## End-to-end verification with ejabberd (10-Step Setup Flow)

1. **Prerequisites**:
   - **XMPP server (Ubuntu/Linux)**: ejabberd running with `ejabberd_service` listener (port `5275`) and `mod_push: {}`.
   - **Notifier host (Mac/Linux)**: Erlang/OTP 28+, Rebar3, `curl`, and TCP reachability to `<XMPP_SERVER_HOST>:5275`.
2. **Required credentials and configuration**: Firebase `secrets/service-account.json`, `fcm_project_id`, shared component secret (`<component secret>`), component domain (`push.example.com`), and allowed sender domain (`<XMPP_DOMAIN>`).
3. **Exact terminal commands**:
   - On **XMPP server**: back up `/etc/ejabberd/ejabberd.yml` before merging the listener and `mod_push: {}`.
   - On **notifier host**: `test -f config/sys.local.config || cp config/sys.config config/sys.local.config`
4. **Exact configuration files and values**: Merge `ejabberd_service` + `mod_push: {}` into `/etc/ejabberd/ejabberd.yml` on the XMPP server; set `xmpp_component_enabled = true`, `xmpp_component_host`, `xmpp_component_port = 5275`, `xmpp_component_domain`, `xmpp_component_secret`, `xmpp_component_allowed_from`, `xmpp_component_include_summary = false`, `fcm_service_account_json`, and `fcm_project_id` in `config/sys.local.config` on the notifier host.
5. **Service startup order**: Start/reload ejabberd first, then start `erlang-notifier` (`rebar3 shell --config config/sys.local.config`) and verify `curl -s http://localhost:8080/health` reports `"xmpp":"connected"` and `"fcm":"configured"`.
6. **Token registration**: From an XMPP client logged into ejabberd, send the `<enable xmlns='urn:xmpp:push:0' .../>` IQ shown in *Client enablement and publish flow* above.
7. **Test XMPP packet**: Disconnect the push-enabled client so it is offline, then send a chat `<message to='bob@<XMPP_DOMAIN>' type='chat'><body>Hello</body></message>` from another account.
8. **Expected response**: `<iq type='result' id='push-1'/>` on registration; `<iq type='result' .../>` from `erlang-notifier` on the IQ publish.
9. **Method to verify notification delivery**: Confirm the high-priority FCM data message (`xmpp_push=1`, `xmpp_node`, `xmpp_server`) arrives on the device and check `notifier_xmpp_stanzas_total{result="delivered"}` on `GET /metrics`.
10. **Common failure symptoms and fixes**: See *Troubleshooting* below.

## Local testing

Automated (no XMPP server needed; ejabberd is simulated):

```bash
rebar3 eunit
rebar3 ct --suite=test/notifier_xmpp_component_SUITE
make test
```

## Troubleshooting

- `xmpp_config_invalid` at boot: the error list names each bad setting
  (e.g. `xmpp_component_secret_missing`, `xmpp_component_allowed_from_invalid`).
- Health stays `connecting` / handshake fails: wrong secret, or
  `XMPP_COMPONENT_DOMAIN` is not a host of the `ejabberd_service` listener.
- Health `disconnected`: listener host/port unreachable; check
  `XMPP_COMPONENT_HOST` / `_PORT` and the listener `ip`.
- Publishes answered `auth/forbidden`: the user's server domain is missing
  from `XMPP_COMPONENT_ALLOWED_FROM`.
- Publishes answered `wait/internal-server-error`: FCM not configured
  (`notifier_deliveries_total{provider="fcm",status="not_configured"}` and the
  `fcm_not_configured` warning at boot) or failing (`auth_error`,
  `server_error`, `rate_limited`, `transport_error`, `invalid_payload`).
- Push stops for a user after a notifier restart: the session was disabled
  while the component was down; the client must enable push again.

## Known limitations

- Partial XEP-0357: publish side only, FCM only, no `secret` check, no
  token-ownership check.
- `apns_voip` and APNs delivery are out of scope.
- No JID-to-user mapping; the token store is not consulted for XMPP publishes
  (dead tokens are still removed from it if present).
- Replica and rolling-deploy behaviour against real ejabberd is unverified.
- `sys:get_state/1` exposes raw state to anyone with node access.
