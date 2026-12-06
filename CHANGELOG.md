# Changelog

All notable changes are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project
uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added
- Event API (`POST /v1/events`, async or `?sync=true`) and RabbitMQ consumer sharing one event schema.
- FCM HTTP v1 delivery (notification / data) with OAuth token caching and 401 refresh.
- APNs VoIP (PushKit) delivery over HTTP/2 with ES256 provider tokens.
- Optional PostgreSQL token store with `/v1/tokens` registration and versioned migrations.
- Dead-token cleanup, bounded retries for 429/5xx/transport errors.
- `/health`, Prometheus `/metrics`, OpenAPI UI at `/api-docs`.
