.PHONY: all compile test test-all eunit ct check fmt dialyzer xref rel docker up down shell clean

all: compile

compile:
	rebar3 compile

## Unit tests + Common Test (integration groups skip without Postgres/RabbitMQ)
test: eunit ct

## Unit + integration tests with Postgres/RabbitMQ started and stopped for you
test-all:
	docker compose up -d --wait postgres rabbitmq
	$(MAKE) test; status=$$?; docker compose down; exit $$status

eunit:
	rebar3 eunit

ct:
	rebar3 ct --cover

## Everything CI runs
check: compile xref dialyzer test
	rebar3 fmt --check

fmt:
	rebar3 fmt

dialyzer:
	rebar3 dialyzer

xref:
	rebar3 xref

rel:
	rebar3 as prod release

shell:
	rebar3 shell

docker:
	docker build -t erlang-notifier .

## Local Postgres + RabbitMQ for the integration tests
up:
	docker compose up -d postgres rabbitmq

down:
	docker compose down

clean:
	rm -rf _build
