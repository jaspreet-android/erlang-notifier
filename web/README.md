# Erlang Notifier — Web Console

A React + Vite Web Console for `erlang-notifier` to inspect gateway health and Prometheus metrics, test push events, and register or unregister device tokens against the backend REST API.

## 1. Overview

The Web Console (`web/`) is a companion frontend for the `erlang-notifier` Erlang/OTP push gateway. It communicates directly with the gateway's REST API without duplicating delivery, retry, or provider credential logic.

## 2. Technology Stack

| Technology | Version | Purpose |
| --- | --- | --- |
| React | `^19.3.1` | UI component framework |
| JavaScript (JSX) | ES Modules | Application language |
| Vite | `^8.4.0` | Development server, dev proxy, and production bundler |
| React Router (`react-router-dom`) | `^7.18.7` | Client-side routing |
| Tailwind CSS (`@tailwindcss/vite`) | `^4.3.5` | Utility-first styling |
| Lucide React | `^1.91.0` | Iconography |
| ESLint | `^10.15.0` | Linting (`@eslint/js`, `react-hooks`, `react-refresh`) |
| Vitest | `vitest` | Unit testing (`npm test`) |

## 3. Navigation and Features

The console uses a shared responsive layout (`ConsoleLayout`) with live backend connection status in the header and two top-level views:

- **Dashboard (`/`)**:
  - Displays live `GET /health` status and latency.
  - Shows component status badges (`fcm`, `apns_voip`, `token_store`, `amqp`).
  - Shows a live `GET /metrics` snapshot (`notifier_deliveries_total`, `notifier_events_total`, and metric family count).
  - Lists the five supported backend REST endpoints.
- **API Explorer (`/api-explorer`)**:
  - Lists the five interactive API testers and opens each in its own route:
    1. **`GET /health`** (`/api-explorer/health`): Check gateway liveness and component status.
    2. **`GET /metrics`** (`/api-explorer/metrics`): Fetch raw Prometheus text-exposition metrics.
    3. **`POST /v3/notification`** (`/api-explorer/notifications`): Build and send `notification` (`alert` with at least `title` or `body`), `data`, or `voip` (`caller_name`, `call_id`) payloads using the unified MongooseIM-based schema. Supports collection-level (`POST /v3/notification`) or device-specific (`POST /v3/notification/:device_id`) delivery, direct `tokens` targeting or `user_id` / `user_ids` targeting (requires `TOKEN_STORE=postgres` and prior registration via `POST /v1/tokens`), `service`, `exclude_device_ids`, `priority`, `time_to_live`, `collapse_key`, custom `data` key/value pairs, and `?sync=true` to inspect per-device delivery results.
    4. **`POST /v1/tokens`** (`/api-explorer/tokens/register`): Register or refresh a device token (`user_id`, `token`, `platform`, `provider`, plus optional `device_id`, `app_version`, `voip_token`).
    5. **`DELETE /v1/tokens`** (`/api-explorer/tokens/unregister`): Unregister a device token (`user_id`, `token`).

## 4. Project Structure

```text
web/
├── public/
│   ├── favicon.svg
│   └── icons.svg
├── src/
│   ├── assets/
│   ├── components/
│   │   └── ui/
│   │       ├── Alert.jsx
│   │       ├── Badge.jsx
│       │       ├── Button.jsx
│       │       ├── Card.jsx
│       │       ├── EmptyState.jsx
│       │       └── Field.jsx
│   ├── constants/
│   │   └── api.js
│   ├── context/
│   │   ├── BackendConnectionContext.js
│   │   └── BackendConnectionProvider.jsx
│   ├── hooks/
│   │   └── useBackendConnection.jsx
│   ├── layouts/
│   │   └── ConsoleLayout.jsx
│   ├── pages/
│   │   ├── ApiExplorer/
│   │   │   ├── ApiExplorerPage.jsx
│   │   │   ├── EventsBuilderForm.jsx
│   │   │   ├── JsonHighlight.jsx
│   │   │   ├── ResponsePanel.jsx
│   │   │   ├── TokensForms.jsx
│   │   │   └── endpoints.js
│   │   └── Dashboard/
│   │       └── DashboardPage.jsx
│   ├── services/
│   │   └── api/
│   │       └── client.js
│   ├── utils/
│   │   ├── prometheusParser.js
│   │   └── tokenMask.js
│   ├── App.css
│   ├── App.jsx
│   ├── index.css
│   └── main.jsx
├── eslint.config.js
├── index.html
├── package.json
├── vite.config.js
└── README.md
```

## 5. Prerequisites

- **Node.js** and **npm**
- A running **`erlang-notifier`** backend (with `TOKEN_STORE=postgres` enabled when using `POST /v1/tokens`, `DELETE /v1/tokens`, or user-based event targeting)

## 6. Setup and Startup

From the repository root:

```bash
cd web
npm install
npm run dev
```

## 7. Backend Connection (Dev Proxy and `VITE_API_BASE_URL`)

- **Development proxy (`DEV_PROXY_TARGET`)**: `web/vite.config.js` proxies `/v1`, `/v3`, `/health`, `/metrics`, and `/api-docs` (`changeOrigin: true`) to `DEV_PROXY_TARGET` or **`http://localhost:8081`** by default. Because `DEV_PROXY_TARGET` is server-side only (no `VITE_` prefix), browser requests stay same-origin and avoid CORS issues. Because the Erlang backend defaults `HTTP_PORT` to `8080`, either start the backend with `HTTP_PORT=8081` or set `DEV_PROXY_TARGET=http://localhost:8080` (in `web/.env` or your environment) before running `npm run dev`.
- **Production API base URL (`VITE_API_BASE_URL`)**: `web/src/constants/api.js` sets `DEFAULT_API_BASE_URL` to `import.meta.env.VITE_API_BASE_URL || ''`. Leave it unset for same-origin hosting behind a reverse proxy, or set it at build time only when the frontend is served from a different origin (with CORS handled by a proxy).
- **Runtime Settings UI**: Click **Settings** (or **API Key Set**) in the console header to configure the API key, API base URL, request timeout (`1000`–`120000` ms), and 30-second health-check auto-refresh.

## 8. Authentication

- When `API_KEY` is configured on the backend, `/v1/*` and `/v3/*` routes require `Authorization: Bearer <API_KEY>` (`/health` and `/metrics` are unauthenticated).
- Configure the API key in the console header's **Settings** modal. It is stored only in `sessionStorage` (`erlang_notifier_api_key_session`) and sent as `Authorization: Bearer <token>` by `web/src/services/api/client.js`. When `API_KEY` is empty on the backend, no key is needed.

## 9. Build and Validation

From `web/`:

```bash
npm run lint      # Run ESLint
npm test          # Run Vitest unit tests
npm run build     # Build production bundle into web/dist/
npm run preview   # Preview the production bundle locally
```

## 10. Security and Limitations

- **No provider credentials in the frontend**: Firebase service account JSON and APNs `.p8` keys stay strictly on the backend.
- **Device token masking**: `maskToken` (`web/src/utils/tokenMask.js`) masks device tokens in response result tables.
- **No token-listing endpoint**: The backend does not expose a token-listing route; token management is limited to `POST /v1/tokens` and `DELETE /v1/tokens`.
- **CORS**: The Erlang Cowboy listener does not emit CORS headers by default, so cross-origin requests without the Vite proxy or a reverse proxy will be blocked by the browser.

## 11. Related Documentation

- [Root README](../README.md)
- [Contribution Guidelines](../CONTRIBUTING.md)
- [Apache License 2.0](../LICENSE)
