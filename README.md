# erlang-notifier

An Erlang/OTP push notification gateway that accepts events over REST, RabbitMQ, or XMPP (XEP-0114/XEP-0357) and delivers them through **Firebase Cloud Messaging (FCM HTTP v1)** and **Apple Push Notification service (APNs VoIP / PushKit)**.

## Problem Statement

Messaging backends, XMPP servers, and microservices often need a single, fault-tolerant service that:
- Normalizes push events from REST APIs, message queues, and XMPP servers into one delivery pipeline.
- Manages provider authentication (Google OAuth2 RS256 JWTs for FCM, Apple ES256 JWTs for APNs), connection pooling, and retries.
- Optionally persists user-to-device token mappings in PostgreSQL and automatically prunes dead tokens (`UNREGISTERED`, `410`).
- Integrates with **stock MongooseIM 6.6.0** (without modifying MongooseIM source) and **ejabberd** (`mod_push`).

## Supported Providers & Integration Methods

| Category | Supported | Notes |
| :--- | :--- | :--- |
| **Push Providers** | **FCM HTTP v1** (`fcm`), **APNs VoIP / PushKit** (`apns_voip`) | Standard APNs alert/background pushes are **not** supported directly (use FCM's APNs bridge for iOS alerts, or `apns_voip` for CallKit). |
| **REST API** | `POST /v3/notification`, `POST /v3/notification/:device_id`, `POST /v1/tokens`, `DELETE /v1/tokens`, `GET /health`, `GET /metrics`, `/api-docs` | Collection endpoint supports async (`202`) or sync (`?sync=true`, `200`); `:device_id` is sync (`200`). Bearer auth via `API_KEY`. |
| **Generic RabbitMQ** | `AMQP_ENABLED=true` (`AMQP_QUEUE=notifier.events`) | Consumes `notifier_event` JSON objects/arrays from RabbitMQ. |
| **MongooseIM 6.6.0 (Native HTTP)** | `POST /v3/notification/:device_id` (`mod_push_service_mongoosepush`) | Handled by the unified notification handler; FCM `alert` and `data` supported, `service: "apns"` returns HTTP `501` (non-410). |
| **MongooseIM 6.6.0 (Native RabbitMQ)** | `MONGOOSEIM_AMQP_QUEUE` (`mod_event_pusher_rabbit`) | Consumes `chat_msg_recv` and `groupchat_msg_recv`; requires `TOKEN_STORE=postgres`. |
| **ejabberd (XMPP Component)** | `XMPP_COMPONENT_ENABLED=true` (XEP-0114 / XEP-0357) | Connects as an external XMPP push component; see [docs/xmpp-push-component.md](docs/xmpp-push-component.md). |
| **Erlang/OTP Library** | Hex/Rebar3 dependency (`erlang_notifier`) | Embeddable OTP application; see [examples/otp_app/README.md](examples/otp_app/README.md). |

## High-Level Architecture

```text
  REST Clients / MongooseIM HTTP ──▶ Cowboy HTTP (:8080) ──┐
  RabbitMQ (Generic / MongooseIM) ─▶ AMQP Consumers ────────┼─▶ notifier_dispatch ─▶ Worker Pools ─▶ FCM / APNs VoIP
  ejabberd (XEP-0114 / XEP-0357) ──▶ XMPP Component ────────┘          │                                      │
                                                                       ▼                                      ▼
                                                             PostgreSQL (device_tokens) ◀─────── dead-token pruning / mark_success
```

See [docs/architecture.md](docs/architecture.md) for supervision trees, startup order, and detailed sequence diagrams.

## Required Inputs Before You Start

Before installing or starting `erlang-notifier`, gather the inputs required for your chosen integration. **Do not guess** credentials, project IDs, or device tokens.

| Deployment / Integration | Erlang/OTP 28+ & Rebar3 | FCM Service Account + Project ID + Device Token | APNs `.p8` Key + Key/Team ID + Topic | PostgreSQL | RabbitMQ | XMPP Server (MongooseIM 6.6.0 / ejabberd) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **1. Starting the notifier (degraded)** | Mandatory | Optional | Optional | Optional (`TOKEN_STORE=none`) | Optional (`AMQP_ENABLED=false`) | Optional |
| **2. Direct FCM notifications** | Mandatory | Mandatory | Optional | Optional (explicit `tokens`) | Optional | Optional |
| **3. Supported APNs VoIP notifications** | Mandatory | Optional | Mandatory | Optional (explicit `tokens`) | Optional | Optional |
| **4. Persistent token storage (`user_id`)** | Mandatory | Provider-dependent | Provider-dependent | Mandatory (`TOKEN_STORE=postgres`) | Optional | Optional |
| **5. Generic RabbitMQ events** | Mandatory | Provider-dependent | Provider-dependent | Recommended (`user_id` lookup) | Mandatory (`AMQP_ENABLED=true`) | Optional |
| **6. Native MongooseIM HTTP** | Mandatory | Mandatory (FCM) | Not supported (`501`) | Optional (stateless token in URL) | Optional | Mandatory (MongooseIM 6.6.0) |
| **7. Native MongooseIM RabbitMQ** | Mandatory | Mandatory (FCM) | Not supported | Mandatory (`TOKEN_STORE=postgres`) | Mandatory (`MONGOOSEIM_AMQP_QUEUE`) | Mandatory (MongooseIM 6.6.0) |
| **8. ejabberd XMPP Component** | Mandatory | Mandatory (FCM) | Not supported | Optional (stateless) | Optional | Mandatory (ejabberd `mod_push`) |

For detailed instructions on obtaining and validating every prerequisite, see [docs/setup-and-prerequisites.md](docs/setup-and-prerequisites.md).

## Quick Start (Direct FCM via Local Shell)

> **Important:** `rebar3 shell --config config/sys.local.config` loads `config/sys.local.config` (without auto-loading `.env`; Docker Compose loads `.env` via `env_file: .env`).

1. **Install and verify required software** (Erlang/OTP 28+, Rebar3, `git`, and `curl`; see [docs/setup-and-prerequisites.md](docs/setup-and-prerequisites.md) for OS install commands):
   ```bash
   erl -eval 'io:format("~s~n", [erlang:system_info(otp_release)]), halt().' -noshell
   rebar3 version
   ```
2. **Open a terminal, clone the repository, and navigate into it** (skip `git clone` if you already have the folder):
   ```bash
   git clone https://github.com/jaspreet-android/erlang-notifier.git
   cd erlang-notifier
   ```
3. **Install dependencies and compile**:
   ```bash
   rebar3 compile
   ```
4. **Place your Firebase service account JSON**:
   ```bash
   mkdir -p secrets
   cp /path/to/your/service-account.json secrets/service-account.json
   chmod 600 secrets/service-account.json
   ```
5. **Create `config/sys.local.config` (back up any existing file before overwriting)**:
   ```bash
   test -f config/sys.local.config && echo "WARNING: config/sys.local.config already exists; back it up first!" || cp config/sys.config config/sys.local.config
   ```
6. **Edit `config/sys.local.config`**:
   Set your Firebase credentials (and optional API key) in `config/sys.local.config`:
   - `{fcm_service_account_json, "secrets/service-account.json"}`
   - `{fcm_project_id, <<"your-firebase-project-id">>}`
   - `{api_key, <<"replace-with-strong-random-key">>}` (optional for local testing; `config/sys.config` defaults to `<<>>`, which disables Bearer auth)
7. **Start the application**:
   ```bash
   rebar3 shell --config config/sys.local.config
   ```
8. **Verify `/health` (in a second terminal)**:
   ```bash
   curl -i http://localhost:8080/health
   ```
   Expect `HTTP/1.1 200 OK` with `"fcm":"configured"`.
9. **Send your first notification**:
   Replace `YOUR_FCM_DEVICE_TOKEN` (and add `-H 'Authorization: Bearer ...'` if `api_key` is set):
   ```bash
   curl -i -X POST 'http://localhost:8080/v3/notification?sync=true' \
     -H 'Content-Type: application/json' \
     -d '{
       "service": "fcm",
       "tokens": [{"token": "YOUR_FCM_DEVICE_TOKEN", "provider": "fcm", "platform": "android"}],
       "alert": {"title": "Hello", "body": "Direct FCM test"},
       "data": {"source": "quickstart"}
     }'
   ```
   Expect `HTTP/1.1 200 OK` with `{"id":"...","results":[{"provider":"fcm","status":"ok","token":"YOUR_FCM_DEVICE_TOKEN"}],"success":true}`.

## Configuration Overview

`erlang_notifier` reads its settings at boot via `notifier_config:load/0`. Configuration changes require an application restart; see [docs/configuration.md](docs/configuration.md#how-configuration-is-loaded) for loading and precedence rules.

- **Key feature flags**: `API_ENABLED` (default `true`), `AMQP_ENABLED` (default `false`), `XMPP_COMPONENT_ENABLED` (default `false`).
- **Ports & Web Console proxy**: Standalone/Docker `erlang-notifier` defaults `HTTP_PORT` to `8080`. The OTP example (`examples/otp_app/config/sys.config.example`) and Web Console dev proxy (`web/vite.config.js`, `DEV_PROXY_TARGET`) default to `8081` to avoid colliding with a standalone gateway on `8080`. Set `DEV_PROXY_TARGET=http://localhost:8080` before `npm run dev` to target a standalone/Docker backend on `8080` (or start the backend with `HTTP_PORT=8081`); see [web/README.md](web/README.md) for `DEV_PROXY_TARGET` and `VITE_API_BASE_URL`.
- **Token store mode**: `TOKEN_STORE=none` (default, stateless) or `TOKEN_STORE=postgres` (runs migrations on boot and enables `/v1/tokens` and `user_id` lookup).
- **Full reference**: See [docs/configuration.md](docs/configuration.md) for the complete configuration reference and ready-to-use deployment profiles.

### Embedding as a Dependency

To embed `erlang_notifier` in another Erlang/OTP application, see [examples/otp_app/README.md](examples/otp_app/README.md) and [examples/otp_app/config/sys.config.example](examples/otp_app/config/sys.config.example):
- **Add the dependency**: Add `{erlang_notifier, "0.3.0"}` to `deps` in `rebar.config` and include `erlang_notifier` in your `.app.src` `applications` list.
- **`sys.config` keys & types**: Keys are lowercase atoms matching `SETTINGS` in `src/core/notifier_config.erl` (for example `{http_port, 8081}`, `{api_key, <<"change-me">>}`, `{apns_use_sandbox, true}`, `{fcm_service_account_json, "secrets/service-account.json"}`). Use integers for ports/pool sizes, booleans for flags, binaries (`<<"...">>`) for keys/IDs/topics, and strings (`"..."`) for file paths.
- **Test against local repo**: Symlink `_checkouts/erlang_notifier -> ../../..` inside your app (as shown in `examples/otp_app/README.md`) to test against this local checkout instead of Hex.

## Detailed Documentation

- [Setup, Prerequisites & Preflight Validation](docs/setup-and-prerequisites.md) — Required inputs, preflight commands, fresh installation, OTP example, and Docker.
- [Configuration Reference](docs/configuration.md) — Complete configuration reference, precedence rules, shell quoting, and deployment profiles.
- [Architecture & Internals](docs/architecture.md) — Supervision tree, boot sequence, event normalization, worker pools, and retry semantics.
- [REST API Reference](docs/rest-api.md) — All HTTP endpoints, schemas, status codes, auth rules, and `curl` examples.
- [Providers, PostgreSQL & Generic RabbitMQ](docs/providers-and-storage.md) — FCM setup, APNs VoIP setup, PostgreSQL migrations/pooling, and generic AMQP.
- [Native MongooseIM 6.6.0 Integration](docs/mongooseim-integration.md) — Native HTTP (`mod_push_service_mongoosepush`) and RabbitMQ (`mod_event_pusher_rabbit`) setup, switching configs, and verified LAN reference.
- [ejabberd XMPP Push Component](docs/xmpp-push-component.md) — XEP-0114 / XEP-0357 external push component setup and testing.
- [Testing, Verification Status & Troubleshooting](docs/operations-testing-troubleshooting.md) — Automated tests, verified vs unverified matrix, and symptom-based troubleshooting.
- [Security Policy](SECURITY.md) — Auth boundaries, secret handling, log redaction, and known security limitations.
- [Setup Using an AI Coding Agent](docs/ai-agent-setup.md) — Reusable prompt and strict execution protocol for AI coding agents.

## Setup Using an AI Coding Agent

You can hand this repository to an AI coding agent with the prompt below. The agent will inspect your environment, ask only for missing credentials/tokens/access, configure services safely with backups, and validate delivery end-to-end.

```text
Read README.md and docs/ai-agent-setup.md. Set up erlang-notifier for <YOUR_INTEGRATION: direct-fcm | postgres | rabbitmq | mongooseim-http | mongooseim-rabbitmq | ejabberd>. Inspect my environment first, run preflight checks, ask me for any missing mandatory inputs (never guess credentials, tokens, or IPs), back up existing configs before editing, start services, and verify notification delivery.
```

See [docs/ai-agent-setup.md](docs/ai-agent-setup.md) for the full agent protocol and human-input checklist.

## Known Limitations

- **APNs**: Only `apns_voip` (PushKit) is supported. Standard APNs alert/background notifications are not implemented directly (use FCM's APNs bridge for iOS alerts); MongooseIM HTTP requests with `service: "apns"` return HTTP `501`.
- **MongooseIM HTTP Auth**: Unmodified MongooseIM 6.6.0 does not send custom `Authorization: Bearer` headers. If `API_KEY` is set on `erlang-notifier`, you must inject the header via a reverse proxy or leave `API_KEY` empty on an isolated private network / mTLS boundary.
- **Simultaneous MongooseIM HTTP + RabbitMQ**: No cross-integration deduplication exists; enabling both for the same chat messages will produce duplicate notifications.
