%%%----------------------------------------------------------------------
%%% File    : erlang_notifier_sup.erl
%%% Author  : Jaspreet
%%% Purpose : Top-level supervisor
%%%
%%% Copyright 2026 Wingtrill
%%% SPDX-License-Identifier: Apache-2.0
%%%----------------------------------------------------------------------

%%% @doc
%%% Top-level supervisor.
%%%
%%% Children: the PostgreSQL pool (only with `TOKEN_STORE=postgres'),
%%% the FCM OAuth cache, the APNs JWT cache, and, added later by
%%% {@link erlang_notifier_app} once migrations have run, the AMQP
%%% subtree (only with `AMQP_ENABLED=true') and the XMPP subtree (only
%%% with `XMPP_COMPONENT_ENABLED=true').
%%% @end
-module(erlang_notifier_sup).
-behaviour(supervisor).

-export([start_link/0, start_amqp/0, start_xmpp/1, init/1]).

-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

-spec start_amqp() -> supervisor:startchild_ret().
start_amqp() ->
    supervisor:start_child(?MODULE, #{
        id => notifier_amqp_sup,
        start => {notifier_amqp_sup, start_link, []},
        type => supervisor,
        shutdown => infinity
    }).

%% `permanent': the crash-prone part (the connection) is restarted with
%% backoff by notifier_xmpp_keeper inside this subtree, so the subtree
%% itself never fails on a bad connection or a component bug; a crash of
%% the component can neither loop tightly nor take REST and RabbitMQ down.
-spec start_xmpp(map()) -> supervisor:startchild_ret().
start_xmpp(Cfg) ->
    supervisor:start_child(?MODULE, #{
        id => notifier_xmpp_sup,
        start => {notifier_xmpp_sup, start_link, [Cfg]},
        restart => permanent,
        type => supervisor,
        shutdown => infinity
    }).

init([]) ->
    Db =
        case notifier_config:token_store_enabled() of
            true -> [db_pool_spec()];
            false -> []
        end,
    Children =
        Db ++
            [
                #{id => notifier_fcm_oauth, start => {notifier_fcm_oauth, start_link, []}},
                #{id => notifier_apns_auth, start => {notifier_apns_auth, start_link, []}}
            ],
    {ok, {#{strategy => one_for_one, intensity => 5, period => 10}, Children}}.

db_pool_spec() ->
    G = fun notifier_config:get/1,
    PoolArgs = [
        {name, {local, rdbms_pool}},
        {worker_module, rdbms_worker},
        {size, G(pg_pool_size)},
        {max_overflow, 5}
    ],
    WorkerArgs = [
        {host, G(pg_host)},
        {port, G(pg_port)},
        {username, G(pg_user)},
        {password, G(pg_password)},
        {database, G(pg_database)},
        {ssl, G(pg_ssl)}
    ],
    poolboy:child_spec(rdbms_pool, PoolArgs, WorkerArgs).
