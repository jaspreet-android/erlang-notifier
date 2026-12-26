# Changelog

All notable changes are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project
uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Fixed
- **Route collision**: `MONGOOSEIM_HTTP_ROUTE` is rejected at boot when its prefix is the parent of a reserved route (for example `/v1/:device_id` shadowing `/v1/tokens`).
- **AMQP requeue**: each MongooseIM consumer subscription has a unique consumer tag, so stale acks, retries and requeues are dropped. Only submit failures (token store or pool) are requeued, after a delay; other failures are rejected.
- **Strict HTTP validation**: `POST /v3/notification` and `/v3/notification/:device_id` reject unknown keys with `400` and trigger no delivery. `ttl` and `notification` return hints for `time_to_live` and `alert`; `mode`, `topic` and `mutable_content` are still accepted.
- **AMQP subscribe failure**: a failed subscribe now closes and unlinks its channel instead of leaking it.
- **XMPP in-flight limit**: `XMPP_COMPONENT_MAX_INFLIGHT` and the `notifier_xmpp_inflight` gauge count the live workers, so workers that survive a component restart are still counted, and the gauge recovers as they finish.
- **Privacy**: new `MONGOOSEIM_AMQP_INCLUDE_SUMMARY` (default `false`) controls whether message content reaches FCM, including the `data` payload, for chat and groupchat events.
- **Token store failures**: a PostgreSQL error while resolving recipients is `token_store_unavailable` (HTTP `503`, including `?sync=true`), no longer `no_targets`. The generic RabbitMQ consumer requeues such a message after 5 s instead of acking it. For array bodies, all events are resolved before any delivery is enqueued, so a retry does not duplicate notifications.
- **XMPP in-flight gauge**: the keeper refreshes `notifier_xmpp_inflight` during the restart backoff while workers finish.

### Added
- **ejabberd integration**: an optional XEP-0114 external component that handles XEP-0357 push
  publishes from ejabberd and delivers them through the shared dispatch pipeline. Enabled with
  `XMPP_COMPONENT_ENABLED=true` and configured through `XMPP_COMPONENT_*`; the configuration is
  validated at boot, the connection reconnects with backoff, the secret is redacted from logs,
  and `/health` reports `components.xmpp`.
- **Native MongooseIM 6.6.0 HTTP integration**: `POST /v3/notification/:device_id` accepts
  MongooseIM push-service requests (FCM; `service: "apns"` returns `501`). Provider outcomes map to
  MongooseIM status codes, so permanently dead tokens return `410`. The route is set with
  `MONGOOSEIM_HTTP_ROUTE`.
- **Native MongooseIM 6.6.0 RabbitMQ integration**: a consumer for `mod_event_pusher_rabbit`
  messages, enabled by `MONGOOSEIM_AMQP_QUEUE` (with `AMQP_ENABLED=true`), with configurable
  `MONGOOSEIM_AMQP_EXCHANGES`, `MONGOOSEIM_AMQP_EXCHANGE_TYPE` and `MONGOOSEIM_AMQP_ROUTING_KEYS`.
  It requires `TOKEN_STORE=postgres`, because MongooseIM events carry user ids only.
- **Independent ingress configuration**: `API_ENABLED` (default `true`), `AMQP_ENABLED` and
  `XMPP_COMPONENT_ENABLED` switch the HTTP API, the RabbitMQ consumers and the XMPP component on
  and off in any combination. `/health` and `/metrics` are served by the HTTP listener, so they
  are unavailable when `API_ENABLED=false`.
- **Unified notification API**: `POST /v3/notification` (collection, asynchronous by default,
  `?sync=true` to wait for delivery) shares one handler and one dispatch pipeline with the
  MongooseIM route.
- Documentation in `docs/`: architecture, configuration, REST API, providers and storage,
  MongooseIM integration, XMPP push component, setup, operations and troubleshooting, and AI-agent
  setup.
- Tests: `notifier_mongooseim_SUITE` (MongooseIM HTTP and RabbitMQ contracts and flows),
  `notifier_xmpp_component_SUITE` with XMPP unit tests, and `notifier_boot_matrix_SUITE`, which
  boots every API, AMQP and XMPP combination.

### Changed
- **Breaking**: `POST /v1/events` is removed, together with its handler. It now returns `404`.
  Migrate to `POST /v3/notification` (same `Authorization: Bearer` key, `202` for asynchronous and
  `?sync=true` for synchronous delivery). The request body now uses `alert` (was `notification`),
  `time_to_live` (was `ttl`) and an optional `service` (`fcm` or `apns_voip`). `tokens`,
  `user_id`, `user_ids`, `data`, `priority`, `collapse_key`, `providers` and `exclude_device_ids`
  keep their names. `/v1/tokens` is unchanged. See `docs/rest-api.md`.
- With `MONGOOSEIM_AMQP_QUEUE` set and `AMQP_ENABLED=true`, boot now fails with
  `mongooseim_amqp_requires_token_store` unless `TOKEN_STORE=postgres`, instead of starting a
  consumer that rejects every event. Generic RabbitMQ consumption still works with
  `TOKEN_STORE=none`, and `MONGOOSEIM_AMQP_QUEUE` is not checked while AMQP is disabled.
- `make test` and `make test-all` run the MongooseIM tests with the rest of the suites; the
  PostgreSQL- and RabbitMQ-backed groups skip when those services are unreachable.

## [0.3.0] - 2026-12-16

### Added
- Web console (`web/`): a React dashboard (health, component status, metrics) and an
  API Explorer for `GET /health`, `GET /metrics`, `POST /v1/events` and `/v1/tokens`,
  with a Settings dialog for the API key, base URL and timeout (#10).
- CI job for the web console: lint, Vitest unit tests and production build (#10).
- Tests for the `/v1/tokens` validation errors (#8).
- Example OTP application in `examples/otp_app` that uses erlang_notifier from Hex.
- Feature-request issue template.

### Changed
- CI runs `make check` with the integration tests (`make test-all`) and requires 80% test coverage.
- `AMQP_HEARTBEAT` documented in `.env.example` and the README (#7).

The Erlang application itself is unchanged from 0.2.1.

## [0.2.1] - 2026-12-07

### Changed
- Swagger UI: `POST /v1/events` offers three examples (visible notification, silent data,
  incoming call) that address devices by token, and documents the `409` response.
- README: API docs (Swagger UI) section with its URL, three curl examples, and
  `apns_topic` documented as the bundle ID without `.voip`.

## [0.2.0] - 2026-12-07

### Changed
- **Requires Erlang/OTP 28 or later** (was 26), because cowboy_swagger 4 and trails 3 need OTP 28.
- Dependencies updated: cowboy 2.21.0, gun 2.8.0, epgsql 4.8.0, amqp_client 4.3.8,
  prometheus 6.1.3, prometheus_cowboy 0.2.0, prometheus_httpd 2.1.15, worker_pool 7.0.0,
  trails 3.0.0, cowboy_swagger 4.0.0, poolboy 1.5.2; meck 1.2.0 for tests.

### Added
- `make test-all` starts PostgreSQL and RabbitMQ, runs every test, then stops them.
- README: using erlang_notifier as a rebar3 dependency, configured through `sys.config`.

### Fixed
- OpenAPI `info.version` now comes from the application version instead of a hard-coded value.
- Integration tests default to the docker-compose PostgreSQL password.
- OpenAPI `tags` and `produces` are written as binaries, so they encode as JSON strings
  under cowboy_swagger 4.

## [0.1.0] - 2026-12-06

### Added
- Event API (`POST /v1/events`, async or `?sync=true`) and RabbitMQ consumer sharing one event schema.
- FCM HTTP v1 delivery (notification / data) with OAuth token caching and 401 refresh.
- APNs VoIP (PushKit) delivery over HTTP/2 with ES256 provider tokens.
- Optional PostgreSQL token store with `/v1/tokens` registration and versioned migrations.
- Dead-token cleanup, bounded retries for 429/5xx/transport errors.
- `/health`, Prometheus `/metrics`, OpenAPI UI at `/api-docs`.
