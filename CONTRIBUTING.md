# Contributing

Thanks for helping! Bug reports, docs fixes and pull requests are welcome.

## Development setup

Requirements: Erlang/OTP 28+ and rebar3. Docker is needed for the
integration tests (`make test-all`, `make check`).

```bash
make compile
make up          # optional: PostgreSQL + RabbitMQ for the integration suite
make test        # eunit + common test; integration groups skip without services
make test-all    # starts PostgreSQL + RabbitMQ, runs all tests, stops them
make check       # what CI runs: fmt check, xref, dialyzer, then make test-all
```

The `notifier_api_SUITE` runs without any external service. The
`notifier_integration_SUITE` groups skip themselves when PostgreSQL or
RabbitMQ is not reachable (see the `POSTGRES_*` / `AMQP_*` env vars).

## Guidelines

- Run `make fmt` before committing (erlfmt, enforced in CI).
- Every behaviour change comes with a test. Providers are mocked at the
  HTTP seams (`notifier_httpc`, `notifier_apns_http`), never at OTP modules.
- Structured logs only: `?LOG_*(#{what => snake_case_event, ...})`. Every
  `what` automatically becomes a Prometheus counter, so keep labels low
  cardinality and never log full device tokens or credentials.
- New configuration goes through `notifier_config` and `.env.example`.
- Keep pull requests focused, and describe the motivation in the PR.

## Licensing

By contributing you agree that your contributions are licensed under the
Apache License 2.0 (see `LICENSE`), as described in section 5 of that
license. New source files start with:

```erlang
%%%----------------------------------------------------------------------
%%% File    : <filename>.erl
%%% Author  : Jaspreet
%%% Purpose : <description>
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------
```

## Code of conduct

This project follows the [Contributor Covenant 2.1](https://www.contributor-covenant.org/version/2/1/code_of_conduct/).
Be kind; report unacceptable behaviour through the maintainers' contact
listed in the repository profile.
