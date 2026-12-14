## What & why

## How it was tested

<!-- What you ran and clicked through, and against which setup
     (e.g. HTTP_PORT, API_KEY set or not, TOKEN_STORE=postgres or not, browser).
     Delete the section below that your change doesn't touch. -->

### Backend (Erlang, `src/`, `test/`)

- [ ] `make check` passes (fmt, xref, dialyzer, eunit, ct); it starts Postgres and RabbitMQ with Docker for the integration tests
- [ ] EUnit / Common Test tests added or updated for the change

### Web console (`web/`)

- [ ] `npm run lint`, `npm test` and `npm run build` pass in `web/`
- [ ] Tests added or updated for the change
- [ ] Screenshots attached for UI changes

## Docs

- [ ] README, `.env.example` and `web/.env.example` updated if behaviour or configuration changed
