# Changelog

All notable changes are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project
uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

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
