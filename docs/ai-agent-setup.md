# Setup Using an AI Coding Agent

This guide provides a deterministic protocol for an AI coding agent to configure, start, and validate `erlang-notifier` on a user's environment without guessing credentials or breaking existing configs.

## Reusable Prompt for Users

```text
Read README.md and docs/ai-agent-setup.md. Set up erlang-notifier for <INTEGRATION: direct-fcm | postgres | rabbitmq | mongooseim-http | mongooseim-rabbitmq | ejabberd>. Inspect my environment first, run preflight checks, ask me for any missing mandatory inputs (never guess credentials, tokens, or IPs), back up existing configs before editing, start services, and verify notification delivery.
```

## Mandatory Agent Protocol

1. **Read Documentation First**: Read `README.md`, `docs/setup-and-prerequisites.md`, `docs/configuration.md`, and the target integration doc (`docs/providers-and-storage.md`, `docs/mongooseim-integration.md`, or `docs/xmpp-push-component.md`).
2. **Identify Scope & Prerequisites**: Determine the requested integration and look up its row in the Requirements Matrix (`docs/setup-and-prerequisites.md`).
3. **Inspect Environment & Run Preflight Checks**:
   - Check OS, `erl` OTP version (must be `28+`), `rebar3 version`, `rebar3 compile`, port availability (`lsof`), and any existing `.env` or `secrets/` files.
   - Check reachability of PostgreSQL, RabbitMQ, or XMPP servers only if required by the selected integration.
4. **Identify Missing Human Inputs & Ask Up Front**:
   - List every missing mandatory input, why it is needed, where to obtain it, which step is blocked, and what independent steps (like compiling) can proceed.
   - **Human-only inputs** include: Firebase `service-account.json`, real device registration tokens, Apple `.p8` key + Key ID + Team ID + Bundle ID, remote SSH/admin access, and physical device delivery confirmation.
   5. **Configure Safely**:
      - **Back up** any existing config file (`config/sys.local.config`, `mongooseim.toml`, `rabbitmq.conf`, `.env`) before modifying it.
      - For local shell runs, copy `config/sys.config` to `config/sys.local.config`, edit the required tuples, and start with `rebar3 shell --config config/sys.local.config` (remember OS environment variables override `sys.config`, and `.env` is not auto-loaded outside Docker Compose).
      - Single-quote values containing `#` (e.g. `MONGOOSEIM_AMQP_ROUTING_KEYS='#.chat_msg_recv,#.groupchat_msg_recv'`).
6. **Start & Validate**:
   - Start services in dependency order (PostgreSQL / RabbitMQ -> `erlang-notifier` -> XMPP server if applicable).
   - Verify `GET /health` shows expected `configured` / `postgres` / `connected` states.
   - Test direct notification delivery (`POST /v3/notification?sync=true`) and then integration-specific E2E delivery.
7. **Report Honestly**:
   - Report exact commands run, observed HTTP/AMQP responses, physical device confirmation (from the user), and any unverified or remaining items.

## Strict Agent Prohibitions

An AI coding agent must **never**:
- Guess credentials, API keys, Firebase project IDs, device tokens, server IPs, or ports.
- Substitute dummy/fake tokens and claim real notification delivery succeeded.
- Overwrite existing `mongooseim.toml`, `rabbitmq.conf`, or database data without a backup and explicit need.
- Repeatedly retry a failing service when a mandatory credential or dependency is missing.
- Print or commit secrets (`service-account.json`, `.p8`, `.env`, passwords, or raw device tokens) in logs or reports.
