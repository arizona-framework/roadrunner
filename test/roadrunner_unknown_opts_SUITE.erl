-module(roadrunner_unknown_opts_SUITE).
-moduledoc """
A listener does not start with options that it does not know, and refuses
routes with them. The error has their names, and never a value.
""".

-behaviour(ct_suite).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    names_and_hints_without_values/1,
    starts_with_known_options/1,
    other_faults_have_their_own_error/1,
    refuses_a_new_table/1,
    many_are_cut/1
]).
-export([handle/1]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        names_and_hints_without_values,
        starts_with_known_options,
        other_faults_have_their_own_error,
        refuses_a_new_table,
        many_are_cut
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(roadrunner),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(_Case, Config) ->
    %% A start that fails ends with the process that asked for it.
    _ = process_flag(trap_exit, true),
    Config.

end_per_testcase(_Case, _Config) ->
    case whereis(?MODULE) of
        undefined -> ok;
        _ -> roadrunner_listener:stop(?MODULE)
    end.

names_and_hints_without_values(_Config) ->
    {error, {Reason, _Stack}} = start(#{
        send_stall_timeout => 5000, password => "secret-4711", max_client => 5
    }),
    {unknown_listener_opts, 3, Unknown} = Reason,
    ?assertMatch(
        [
            {listener, max_client, "did you mean max_clients?"},
            {listener, password, "belongs into tls => [...]"},
            {listener, send_stall_timeout, "belongs into {http2, " ++ _}
        ],
        lists:sort(Unknown)
    ),
    ?assertEqual(nomatch, binary:match(term_to_binary(Reason), ~"4711")).

starts_with_known_options(_Config) ->
    {ok, _} = start(#{
        max_clients => 5, protocols => [http1, {http2, #{send_stall_timeout => 5000}}]
    }).

%% Of what is wrong in another way, the error for that is told.
other_faults_have_their_own_error(_Config) ->
    [
        begin
            {error, {Reason, _}} = start(Opts),
            ?assertNotEqual(unknown_listener_opts, element(1, Reason))
        end
     || Opts <- [
            #{max_clients => none, max_client => 5},
            #{routes => [#{handler => ?MODULE}]},
            #{routes => [#{path => no_binary, handler => ?MODULE, method => []}]},
            #{routes => [{~"/", ?MODULE} | improper]},
            #{middlewares => not_a_list},
            #{routes => [#{path => ~"/", handler => ?MODULE, overload_mode => {other, #{}}}]}
        ]
    ].

%% The table it has stays.
refuses_a_new_table(_Config) ->
    {ok, _} = start(#{routes => [{~"/", ?MODULE}]}),
    ?assertEqual(
        {error, {unknown_listener_opts, 1, [{{route, ~"/"}, method, "did you mean methods?"}]}},
        roadrunner_listener:reload_routes(?MODULE, [
            #{path => ~"/", handler => ?MODULE, method => [~"GET"]}
        ])
    ),
    ok = roadrunner_listener:reload_routes(?MODULE, [{~"/", ?MODULE}]).

many_are_cut(_Config) ->
    {error, {{unknown_listener_opts, 100, Unknown}, _}} = start(#{
        routes => [
            #{path => <<"/", (integer_to_binary(N))/binary>>, handler => ?MODULE, method => []}
         || N <- lists:seq(1, 100)
        ]
    }),
    ?assertEqual(20, length(Unknown)).

start(Opts) ->
    roadrunner_listener:start_link(?MODULE, maps:merge(#{port => 0, routes => ?MODULE}, Opts)).

handle(Req) ->
    {{200, [], ~"ok"}, Req}.
