-module(roadrunner_unknown_opts_SUITE).
-moduledoc """
What a listener logs of options that it does not know: one warning at its start
and one when its routes are reloaded, with their names and never a value.
""".

-behaviour(ct_suite).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    one_warning_at_the_start/1,
    none_for_known_options/1,
    none_when_the_start_fails/1,
    one_warning_when_routes_are_reloaded/1,
    many_are_cut/1
]).
-export([handle/1, log/2]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        one_warning_at_the_start,
        none_for_known_options,
        none_when_the_start_fails,
        one_warning_when_routes_are_reloaded,
        many_are_cut
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(roadrunner),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(_Case, Config) ->
    #{level := Level} = logger:get_primary_config(),
    ok = logger:set_primary_config(level, warning),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => self(), level => warning}),
    [{level, Level} | Config].

end_per_testcase(_Case, Config) ->
    _ = roadrunner:stop_listener(?MODULE),
    ok = logger:remove_handler(?MODULE),
    ok = logger:set_primary_config(level, proplists:get_value(level, Config)).

one_warning_at_the_start(_Config) ->
    {ok, _} = start(#{send_stall_timeout => 5000, password => "secret-4711", max_client => 5}),
    [Report] = warnings(),
    ?assertMatch(
        #{
            listener := ?MODULE,
            count := 3,
            unknown := [
                {listener, max_client, "did you mean max_clients?"},
                {listener, password, "belongs into tls => [...]"},
                {listener, send_stall_timeout, "belongs into {http2, " ++ _}
            ]
        },
        Report#{unknown := lists:sort(maps:get(unknown, Report))}
    ),
    ?assertEqual(nomatch, binary:match(term_to_binary(Report), ~"4711")).

none_for_known_options(_Config) ->
    {ok, _} = start(#{
        max_clients => 5, protocols => [http1, {http2, #{send_stall_timeout => 5000}}]
    }),
    ?assertEqual([], warnings()).

%% The error is what counts then.
none_when_the_start_fails(_Config) ->
    {error, _} = start(#{max_client => 5, max_clients => none}),
    ?assertEqual([], warnings()).

one_warning_when_routes_are_reloaded(_Config) ->
    {ok, _} = start(#{routes => [{~"/", ?MODULE}]}),
    ok = roadrunner_listener:reload_routes(?MODULE, [
        #{path => ~"/", handler => ?MODULE, method => [~"GET"]}
    ]),
    ?assertMatch(
        [
            #{
                listener := ?MODULE,
                unknown := [{{route, ~"/"}, method, "did you mean methods?"}]
            }
        ],
        warnings()
    ).

many_are_cut(_Config) ->
    {ok, _} = start(#{
        routes => [
            #{path => <<"/", (integer_to_binary(N))/binary>>, handler => ?MODULE, method => []}
         || N <- lists:seq(1, 100)
        ]
    }),
    [#{count := 100, unknown := Unknown}] = warnings(),
    ?assertEqual(20, length(Unknown)).

start(Opts) ->
    roadrunner:start_listener(?MODULE, maps:merge(#{port => 0, routes => ?MODULE}, Opts)).

handle(Req) ->
    {{200, [], ~"ok"}, Req}.

%% The listener's own warnings. It logs before the start or the reload returns,
%% and a logger handler runs in the process that logs.
warnings() ->
    receive
        {logged, #{level := warning, msg := {report, #{unknown := _} = Report}}} ->
            [Report | warnings()];
        {logged, _Other} ->
            warnings()
    after 0 -> []
    end.

log(Event, #{config := Test}) ->
    _ = Test ! {logged, Event},
    ok.
