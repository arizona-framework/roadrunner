-module(roadrunner_pipelined_responses_SUITE).
-moduledoc """
The responses to pipelined requests are written together, but a connection
does not collect more than 64 KB and one response of them: large ones go
out while the requests behind them still wait, and a client that sends many
requests for large responses and reads none has the connection wait on the
socket, until `send_timeout` closes it. Once a write fails the requests
behind it are not answered.

The handler answers with a body of its own for each request, so what is
collected is held in memory rather than shared.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([handle/1]).
-export([
    large_responses_go_out_ahead_of_the_rest/1,
    large_responses_go_out_ahead_of_the_rest_over_tls/1,
    client_that_reads_nothing_is_not_served_on/1,
    client_that_leaves_is_not_served_on/1
]).

%% Over the 64 KB that are collected, and far over what the kernel takes
%% for a client that reads nothing.
-define(LARGE, 100000).
-define(HUGE, 2097152).
%% As many as fit in the read buffer a connection starts with.
-define(MANY, 100).

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [
        large_responses_go_out_ahead_of_the_rest,
        large_responses_go_out_ahead_of_the_rest_over_tls,
        client_that_reads_nothing_is_not_served_on,
        client_that_leaves_is_not_served_on
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(Case, Config) ->
    {ok, _} = roadrunner_listener:start_link(
        Case, maps:merge(#{port => 0, routes => [{~"/:body", ?MODULE, self()}]}, opts(Case))
    ),
    [{listener, Case}, {port, roadrunner_listener:port(Case)} | Config].

end_per_testcase(_Case, Config) ->
    ok = roadrunner_listener:stop(?config(listener, Config)).

opts(large_responses_go_out_ahead_of_the_rest) ->
    #{};
opts(large_responses_go_out_ahead_of_the_rest_over_tls) ->
    #{tls => roadrunner_test_certs:server_opts()};
opts(client_that_reads_nothing_is_not_served_on) ->
    #{send_timeout => 1000};
opts(client_that_leaves_is_not_served_on) ->
    #{}.

%% `/large` and `/huge` answer with that much, `/wait` once the test says
%% so. An HTTP/1.1 handler runs in the connection's process.
handle(#{bindings := #{~"body" := Body}} = Req) ->
    {{200, [], body(Body, roadrunner_req:state(Req))}, Req}.

body(~"large", _Test) ->
    binary:copy(~"l", ?LARGE);
body(~"huge", Test) ->
    Test ! {serving, self()},
    binary:copy(~"h", ?HUGE);
body(~"wait", Test) ->
    Test ! {waiting, self()},
    receive
        go -> ~"done"
    end.

%% =============================================================================
%% Cases
%% =============================================================================

large_responses_go_out_ahead_of_the_rest(Config) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}], 5000
    ),
    go_out_ahead(gen_tcp, Sock).

large_responses_go_out_ahead_of_the_rest_over_tls(Config) ->
    ClientOpts = [{verify, verify_none} | roadrunner_test_certs:client_opts()],
    {ok, Sock} = ssl:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false} | ClientOpts], 5000
    ),
    go_out_ahead(ssl, Sock).

client_that_reads_nothing_is_not_served_on(Config) ->
    {Sock, Conn} = flood(Config),
    ok = not_served_on(Conn, Config),
    ok = gen_tcp:close(Sock).

client_that_leaves_is_not_served_on(Config) ->
    {Sock, Conn} = flood(Config),
    ok = gen_tcp:close(Sock),
    not_served_on(Conn, Config).

%% =============================================================================
%% Helpers
%% =============================================================================

%% Send many requests for huge responses at once, and read none.
flood(Config) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}, {recbuf, 4096}], 5000
    ),
    ok = gen_tcp:send(Sock, binary:copy(request(~"/huge"), ?MANY)),
    receive
        {serving, Conn} -> {Sock, Conn}
    after 5000 -> ct:fail(not_served)
    end.

%% The connection ends. The kernel took what it holds for this client, a few
%% responses, and nothing past those was asked of the handler.
not_served_on(Conn, Config) ->
    Ref = monitor(process, Conn),
    receive
        {'DOWN', Ref, process, Conn, Reason} ->
            %% `noproc` when it was gone before the monitor.
            ?assert(lists:member(Reason, [normal, noproc]))
    after 30000 -> ct:fail(still_open)
    end,
    Served = 1 + served(Conn),
    ct:log("~b of ~b requests served", [Served, ?MANY]),
    ?assert(Served < ?MANY),
    ?assertMatch(#{active_clients := 0}, roadrunner_listener:info(?config(listener, Config))),
    ok.

served(Conn) ->
    receive
        {serving, Conn} -> 1 + served(Conn)
    after 0 -> 0
    end.

%% Both large responses arrive in full while the third request, sent with
%% them, is still in its handler.
go_out_ahead(Transport, Sock) ->
    ok = Transport:send(Sock, [request(~"/large"), request(~"/large"), request(~"/wait")]),
    Handler =
        receive
            {waiting, Pid} -> Pid
        after 5000 -> ct:fail(not_waiting)
        end,
    Rest = response(Transport, Sock, ?LARGE, response(Transport, Sock, ?LARGE, <<>>)),
    ?assertEqual(<<>>, Rest),
    Handler ! go,
    ?assertEqual(<<>>, response(Transport, Sock, 4, Rest)),
    ok = Transport:close(Sock).

request(Path) ->
    <<"GET ", Path/binary, " HTTP/1.1\r\nHost: x\r\n\r\n">>.

%% Read one response with a body of `Size` bytes; what came behind it.
response(Transport, Sock, Size, Acc) ->
    case binary:split(Acc, ~"\r\n\r\n") of
        [<<"HTTP/1.1 200", _/binary>>, <<_:Size/binary, Rest/binary>>] ->
            Rest;
        _Partial ->
            {ok, Data} = Transport:recv(Sock, 0, 5000),
            response(Transport, Sock, Size, <<Acc/binary, Data/binary>>)
    end.
