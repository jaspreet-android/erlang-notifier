# Security Policy

## Reporting a Vulnerability

Please **do not** open a public issue for security problems. Use GitHub's [private vulnerability reporting](../../security/advisories/new) for this repository. We aim to acknowledge reports within 3 working days.

## Authentication & Network Boundaries

- **API Key (`API_KEY`)**: When `API_KEY` is non-empty, `POST /v3/notification`, `POST /v3/notification/:device_id`, `POST /v1/tokens`, and `DELETE /v1/tokens` require `Authorization: Bearer <API_KEY>` (checked via constant-time `crypto:hash_equals/2`).
- **Empty `API_KEY` Behaviour**: If `API_KEY` is unset or empty (`<<>>`), `notifier_api:authorize/1` allows all requests without authentication. Only leave `API_KEY` empty on an isolated private network or behind an authenticating reverse proxy / mTLS gateway.
- **Unauthenticated Endpoints**: `GET /health`, `GET /metrics`, and `/api-docs` are always unauthenticated when `API_ENABLED=true`. Restrict access at your ingress/firewall in production.
- **Token Registration Trust**: `/v1/tokens` trusts the `user_id` supplied by the caller. Never expose `/v1/tokens` directly to mobile clients without an authenticating gateway that enforces `user_id` ownership.
- **MongooseIM 6.6.0 HTTP Auth Limitation**: Stock MongooseIM 6.6.0 (`mod_push_service_mongoosepush` / `mongoose_wpool_http`) cannot send custom `Authorization: Bearer` headers. In production, place an mTLS or header-injecting reverse proxy in front of `erlang-notifier` so `API_KEY` remains enabled.

## Credential & Secret Handling

- **Never commit secrets**: Keep `.env`, `secrets/`, `*.json` service accounts, and `*.p8` private keys out of version control.
- **Least-privilege file permissions**: Set `chmod 600` on Firebase service-account JSON files, APNs `.p8` keys, and `.env` files. Mount them read-only (`:ro`) in Docker/containers.
- **Firebase IAM**: Use a dedicated service account with only the `Firebase Cloud Messaging API Admin` (or `cloudmessaging.messages.create`) permission.
- **Database & Broker Transport**: Set `POSTGRES_SSL=true` when PostgreSQL is not on a trusted local/private network. Create a dedicated RabbitMQ user with least-privilege vhost/exchange/queue permissions rather than using `guest`.

## Device Token Sensitivity & Log Redaction

Device push tokens are bearer-equivalent credentials for reaching a user's device.

- **Current Log Redaction**:
  - `notifier_dispatch.erl`, `notifier_fcm.erl`, `notifier_apns.erl`, `notifier_notification_handler.erl`, and `notifier_xmpp_redact.erl` redact device tokens to `***` in structured logs.
- **HTTP Path Token Exposure (MongooseIM)**: `mod_push_service_mongoosepush` places the device token in the URL path (`POST /v3/notification/:device_id`). Terminate TLS at your reverse proxy and **disable or redact HTTP path logging** on proxies and load balancers.
- **Synchronous REST Response**: `POST /v3/notification?sync=true` returns the full `token` string inside each `results[]` entry (`notifier_notification_handler.erl`). Ensure callers do not log raw `?sync=true` response bodies.
