-module(roadrunner_quic_test_h3_SUITE).
-moduledoc false.

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([native_client_get/1, native_client_post/1, native_client_waits_for_credit/1]).
-export([native_client_grants_connection_credit/1]).
-export([quic_port_of_ephemeral_co_listener/1, quic_port_without_http3/1]).
-export([ephemeral_pool_port_is_not_shared/1]).
-export([
    collect_reports_a_close/1,
    collect_all_reports_a_close/1,
    get_peer_settings_reports_a_close/1
]).

%% RFC 9114 §8.1.
-define(H3_GENERAL_PROTOCOL_ERROR, 16#101).
-define(H3_STREAM_CREATION_ERROR, 16#103).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        native_client_get,
        native_client_post,
        native_client_waits_for_credit,
        native_client_grants_connection_credit,
        quic_port_of_ephemeral_co_listener,
        quic_port_without_http3,
        ephemeral_pool_port_is_not_shared,
        collect_reports_a_close,
        collect_all_reports_a_close,
        get_peer_settings_reports_a_close
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(crypto),
    {ok, _} = application:ensure_all_started(ssl),
    %% Neither the native server nor the native client needs the `quic` app.
    Config.

end_per_suite(_Config) ->
    ok.

%% A default single-handler h3 listener per testcase (start_link binds it to
%% the testcase process, RFC-legal h3 responses only).
init_per_testcase(_Case, Config) ->
    {ok, _} = roadrunner_listener:start_link(?MODULE, #{
        port => 0,
        protocols => [http3],
        tls => roadrunner_test_certs:server_opts(),
        routes => roadrunner_h3_test_handler
    }),
    [{port, roadrunner_listener:port(?MODULE)} | Config].

end_per_testcase(_Case, _Config) ->
    _ = roadrunner_listener:stop(?MODULE),
    ok.

%% =============================================================================
%% The native HTTP/3 client drives the native h3 server end to end, no dep.
%% =============================================================================

native_client_get(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port),
    {Status, _Headers, Body} = roadrunner_quic_test_h3:get(Conn, ~"/method"),
    ok = roadrunner_quic_test_h3:close(Conn),
    ?assertEqual(200, Status),
    ?assertEqual(~"GET", Body).

native_client_post(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port),
    {Status, _Headers, Body} = roadrunner_quic_test_h3:post(Conn, ~"/echo", ~"hello there"),
    ok = roadrunner_quic_test_h3:close(Conn),
    ?assertEqual(200, Status),
    ?assertEqual(~"hello there", Body).

%% A body past the server's stream window: the client sends up to the window
%% and waits there until the server's MAX_STREAM_DATA lets it send the rest
%% (RFC 9000 §4.1).
native_client_waits_for_credit(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port, #{blocked_events => true}),
    Body = binary:copy(~"x", 300000),
    {Status, _Headers, Echoed} = roadrunner_quic_test_h3:post(Conn, ~"/echo", Body),
    ok = roadrunner_quic_test_h3:close(Conn),
    ?assertEqual(200, Status),
    ?assertEqual(Body, Echoed),
    receive
        {quic_test_blocked, Conn, _StreamId} -> ok
    after 0 -> ct:fail(client_never_waited)
    end.

%% Responses past the client's connection window, each within its stream's:
%% the client gives the server credit again with MAX_DATA as it takes them in
%% (RFC 9000 §4.1), so none of them stalls.
native_client_grants_connection_credit(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, Port),
    Body = binary:copy(~"x", 300000),
    Answers = [roadrunner_quic_test_h3:post(Conn, ~"/echo", Body) || _ <- lists:seq(1, 5)],
    ok = roadrunner_quic_test_h3:close(Conn),
    ?assertEqual(
        lists:duplicate(5, {200, true}),
        [{Status, Echoed =:= Body} || {Status, _Headers, Echoed} <- Answers]
    ).

%% =============================================================================
%% quic_port/1
%% =============================================================================

%% An h3-only listener's `port/1` is its UDP port already. A co-listener on
%% `port => 0` gets a UDP port apart from its TCP one: `quic_port/1` reads
%% it back, and HTTP/3 answers there.
quic_port_of_ephemeral_co_listener(_Config) ->
    ?assertEqual(roadrunner_listener:port(?MODULE), roadrunner_listener:quic_port(?MODULE)),
    {ok, _} = roadrunner_listener:start_link(quic_port_co, #{
        port => 0,
        protocols => [http1, http2, http3],
        tls => roadrunner_test_certs:server_opts(),
        routes => roadrunner_h3_test_handler
    }),
    QuicPort = roadrunner_listener:quic_port(quic_port_co),
    ?assert(is_integer(QuicPort)),
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, QuicPort),
    {Status, _Headers, Body} = roadrunner_quic_test_h3:get(Conn, ~"/method"),
    ok = roadrunner_quic_test_h3:close(Conn),
    ok = roadrunner_listener:stop(quic_port_co),
    ?assertEqual({200, ~"GET"}, {Status, Body}).

quic_port_without_http3(_Config) ->
    {ok, _} = roadrunner_listener:start_link(quic_port_tcp, #{
        port => 0,
        routes => roadrunner_h3_test_handler
    }),
    QuicPort = roadrunner_listener:quic_port(quic_port_tcp),
    ok = roadrunner_listener:stop(quic_port_tcp),
    ?assertEqual(undefined, QuicPort).

%% With many reuseport sockets alive, a reuseport bind on port 0 is now and
%% then given a port one of them holds (on Linux, about 1 in 30 with 1000
%% held). The port a pool gets for `port => 0` is picked so it never is.
ephemeral_pool_port_is_not_shared(_Config) ->
    Held = [
        Socket
     || _ <- lists:seq(1, 1000), {ok, Socket} <- [gen_udp:open(0, [{reuseport, true}])]
    ],
    HeldPorts = sets:from_list([Port || Socket <- Held, {ok, Port} <- [inet:port(Socket)]]),
    Open = fun(Port) -> gen_udp:open(Port, [{reuseport, true}]) end,
    Shared = [
        Port
     || _ <- lists:seq(1, 300),
        {ok, Port, Claim} <- [roadrunner_port_claim:claim(udp, 0, [], Open)],
        ok =:= gen_udp:close(Claim),
        sets:is_element(Port, HeldPorts)
    ],
    lists:foreach(fun gen_udp:close/1, Held),
    ?assertEqual([], Shared).

%% =============================================================================
%% A server close ends the client's wait
%% =============================================================================

%% The server closes the connection while a response is still to come: the
%% wait for it ends with the close, not a timeout, and so does a later one.
collect_reports_a_close(Config) ->
    {Conn, StreamId} = closed_while_waiting(Config),
    First = roadrunner_quic_test_h3:collect(Conn, StreamId),
    Later = roadrunner_quic_test_h3:collect(Conn, StreamId),
    ok = roadrunner_quic_test_h3:close(Conn),
    ?assertEqual({error, {closed, ?H3_STREAM_CREATION_ERROR}}, First),
    ?assertEqual({error, {closed, ?H3_STREAM_CREATION_ERROR}}, Later).

%% The same for `collect_all/2`, after which the test still gets the close.
collect_all_reports_a_close(Config) ->
    {Conn, StreamId} = closed_while_waiting(Config),
    Result = roadrunner_quic_test_h3:collect_all(Conn, StreamId),
    Left =
        receive
            {quic_test_closed, Conn, Code} -> Code
        after 0 -> none
        end,
    ok = roadrunner_quic_test_h3:close(Conn),
    ?assertEqual({error, {closed, ?H3_STREAM_CREATION_ERROR}}, Result),
    ?assertEqual(?H3_STREAM_CREATION_ERROR, Left).

%% A client that allows no unidirectional stream leaves the server no room
%% for its control stream (RFC 9114 §6.2), so it closes the connection
%% before any SETTINGS: asking for them reports the close, every time.
get_peer_settings_reports_a_close(Config) ->
    {ok, Conn} = roadrunner_quic_test_h3:connect(
        {127, 0, 0, 1}, ?config(port, Config), #{max_streams_uni => 0}
    ),
    First = roadrunner_quic_test_h3:get_peer_settings(Conn),
    Later = roadrunner_quic_test_h3:get_peer_settings(Conn),
    ok = roadrunner_quic_test_h3:close(Conn),
    ?assertEqual({error, {closed, ?H3_GENERAL_PROTOCOL_ERROR}}, First),
    ?assertEqual({error, {closed, ?H3_GENERAL_PROTOCOL_ERROR}}, Later).

%% =============================================================================
%% Helpers
%% =============================================================================

%% A POST whose body never comes, so no response either, then a second
%% control stream, which the server closes the connection for (RFC 9114
%% §6.2.1).
closed_while_waiting(Config) ->
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, ?config(port, Config)),
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(
        Conn,
        [
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", ~"/echo"}
        ],
        false
    ),
    Control = roadrunner_quic_test_conn:open_uni(Conn),
    ok = roadrunner_quic_test_conn:send(
        Conn,
        Control,
        [
            roadrunner_quic_h3_frame:encode_stream_type(control),
            roadrunner_quic_h3_frame:encode_settings(#{qpack_max_table_capacity => 0})
        ],
        false
    ),
    {Conn, StreamId}.
