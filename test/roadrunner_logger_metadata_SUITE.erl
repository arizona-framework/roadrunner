-module(roadrunner_logger_metadata_SUITE).
-moduledoc """
The `logger` metadata a handler's process has while it runs, on every protocol:
what the request is, and of its query, which can hold secrets, nothing unless the
listener has `log => #{query => true}`.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_group/2, end_per_group/2]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([h1/1, h2/1, h2c/1, h3/1]).

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [{group, Group} || Group <- [by_default, off, on]].

groups() ->
    [{Group, [], [h1, h2, h2c, h3]} || Group <- [by_default, off, on]].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started([ssl, roadrunner]),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_group(by_default, Config) -> [{log, #{}} | Config];
init_per_group(off, Config) -> [{log, #{log => #{query => false}}} | Config];
init_per_group(on, Config) -> [{log, #{log => #{query => true}}} | Config].

end_per_group(_Group, _Config) ->
    ok.

init_per_testcase(Case, Config) ->
    {ok, _} = roadrunner_listener:start_link(?MODULE, (maps:merge(
        opts(Case), ?config(log, Config)
    ))#{
        port => 0,
        routes => roadrunner_logger_probe_handler,
        real_ip => #{trusted_hops => 1}
    }),
    Port =
        case Case of
            h3 -> roadrunner_listener:quic_port(?MODULE);
            _ -> roadrunner_listener:port(?MODULE)
        end,
    [{port, Port} | Config].

end_per_testcase(_Case, _Config) ->
    ok = roadrunner_listener:stop(?MODULE).

opts(h1) -> #{protocols => [http1]};
opts(h2) -> #{protocols => [http2], tls => roadrunner_test_certs:server_opts()};
opts(h2c) -> #{protocols => [http2]};
opts(h3) -> #{protocols => [http3], tls => roadrunner_test_certs:server_opts()}.

h1(Config) -> the_query_is_where_it_was_asked_for(h1, Config).
h2(Config) -> the_query_is_where_it_was_asked_for(h2, Config).
h2c(Config) -> the_query_is_where_it_was_asked_for(h2c, Config).
h3(Config) -> the_query_is_where_it_was_asked_for(h3, Config).

the_query_is_where_it_was_asked_for(Protocol, Config) ->
    {ok, Conn0} = roadrunner_bench_client:open("127.0.0.1", ?config(port, Config), Protocol),
    {With, Conn1} = metadata(Conn0, ~"/%72eset?token=secret&x=?"),
    ?assertMatch(
        #{
            method := ~"GET",
            path := ~"/%72eset",
            client_ip := {10, 1, 1, 1},
            peer := _,
            request_id := _
        },
        With
    ),
    case ?config(log, Config) of
        #{log := #{query := true}} ->
            ?assertMatch(#{query := ~"token=secret&x=?"}, With);
        #{} ->
            ?assertEqual(nomatch, binary:match(term_to_binary(With), ~"secret"))
    end,
    %% The next request has nothing of it, nor an empty one of its own.
    {Without, Conn2} = metadata(Conn1, ~"/%72eset"),
    {Empty, Conn3} = metadata(Conn2, ~"/%72eset?"),
    [
        begin
            ?assertMatch(#{path := ~"/%72eset"}, Metadata),
            ?assertNot(is_map_key(query, Metadata))
        end
     || Metadata <- [Without, Empty]
    ],
    roadrunner_bench_client:close(Conn3).

metadata(Conn0, Target) ->
    {ok, 200, _Headers, Body, Conn} = roadrunner_bench_client:request(
        Conn0, ~"GET", Target, [{~"x-forwarded-for", ~"10.1.1.1"}], ~""
    ),
    #{logger_metadata := Metadata} = binary_to_term(Body),
    {Metadata, Conn}.
