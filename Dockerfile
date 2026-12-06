# SPDX-License-Identifier: Apache-2.0
FROM erlang:28 AS build
WORKDIR /src
COPY rebar.config rebar.lock* ./
RUN rebar3 get-deps && rebar3 as prod compile --deps_only
COPY . .
RUN rebar3 as prod release

FROM debian:bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates libssl3 libncurses6 curl \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --uid 10001 --home /app notifier
WORKDIR /app
COPY --from=build --chown=notifier /src/_build/prod/rel/erlang_notifier ./
USER notifier
ENV HTTP_PORT=8080
EXPOSE 8080
HEALTHCHECK --interval=15s --timeout=3s CMD curl -fsS http://localhost:${HTTP_PORT}/health || exit 1
CMD ["bin/erlang_notifier", "foreground"]
