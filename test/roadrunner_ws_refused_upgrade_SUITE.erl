-module(roadrunner_ws_refused_upgrade_SUITE).
-moduledoc """
A WebSocket upgrade refused before any 101 (a handshake answered 400 or
426, a handler module that cannot serve a session answered 500) ends its
request with the status that went out, in `request_stop`, whether the
handler returned the upgrade or a send fun asked for it.
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_group/2, end_per_group/2, init_per_testcase/2, end_per_testcase/2]).
-export([forward/4, handle/1]).
-export([
    bad_handshake_reports_400/1,
    http10_handshake_reports_400/1,
    handshake_without_get_reports_400/1,
    unsupported_version_reports_426/1,
    handler_without_session_reports_500/1
]).

-define(KEY, ~"dGhlIHNhbXBsZSBub25jZQ==").

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [{group, returned}, {group, send}].

groups() ->
    Cases = [
        bad_handshake_reports_400,
        http10_handshake_reports_400,
        handshake_without_get_reports_400,
        unsupported_version_reports_426,
        handler_without_session_reports_500
    ],
    [{returned, [], Cases}, {send, [], Cases}].

init_per_suite(Config) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_group(Group, Config) ->
    [{shape, Group} | Config].

end_per_group(_Group, _Config) ->
    ok.

init_per_testcase(Case, Config) ->
    {ok, _} = roadrunner_listener:start_link(Case, #{
        port => 0,
        routes => [
            {~"/", ?MODULE, ?config(shape, Config)},
            {~"/nosession", ?MODULE, ?config(shape, Config)}
        ]
    }),
    ok = telemetry:attach(
        {?MODULE, Case}, [roadrunner, request, stop], fun ?MODULE:forward/4, self()
    ),
    [{listener, Case}, {port, roadrunner_listener:port(Case)} | Config].

end_per_testcase(Case, Config) ->
    ok = telemetry:detach({?MODULE, Case}),
    ok = roadrunner_listener:stop(?config(listener, Config)).

forward(Event, _Measurements, Metadata, Pid) ->
    Pid ! {Event, Metadata}.

%% The upgrade, to `roadrunner_ws_echo_handler` or, at `/nosession`, to
%% this module, which has no `handle_frame/2`: returned, or from a send fun.
handle(Req) ->
    Mod =
        case roadrunner_req:path(Req) of
            ~"/nosession" -> ?MODULE;
            _ -> roadrunner_ws_echo_handler
        end,
    case roadrunner_req:state(Req) of
        returned ->
            {{websocket, Mod, no_state}, Req};
        send ->
            {{send, [], fun(Req1) -> send_upgrade(Mod, Req1) end}, Req}
    end.

send_upgrade(Mod, Req) ->
    {error, rejected} = roadrunner_send:websocket(Mod, no_state, #{}, Req),
    Req.

%% --- testcases ---

bad_handshake_reports_400(Config) ->
    %% No `Sec-WebSocket-Key`.
    refused(Config, ~"/", [{~"sec-websocket-version", ~"13"}], 400).

http10_handshake_reports_400(Config) ->
    %% `Upgrade` counts for nothing in an HTTP/1.0 request (RFC 9110 §7.8), so
    %% what is a good handshake in HTTP/1.1 is one without it.
    Headers = [{~"sec-websocket-key", ?KEY}, {~"sec-websocket-version", ~"13"}],
    refused(Config, ~"GET", ~"HTTP/1.0", ~"/", Headers, 400),
    %% Also when the client wants to keep the connection.
    refused(Config, ~"GET", ~"HTTP/1.0", ~"/", [{~"connection", ~"keep-alive"} | Headers], 400).

handshake_without_get_reports_400(Config) ->
    %% A handshake is a GET (RFC 6455 §4.1).
    Headers = [{~"sec-websocket-key", ?KEY}, {~"sec-websocket-version", ~"13"}],
    [
        refused(Config, Method, ~"HTTP/1.1", ~"/", Headers, 400)
     || Method <- [~"POST", ~"PUT", ~"OPTIONS"]
    ].

unsupported_version_reports_426(Config) ->
    refused(Config, ~"/", [{~"sec-websocket-key", ?KEY}, {~"sec-websocket-version", ~"8"}], 426).

handler_without_session_reports_500(Config) ->
    Headers = [{~"sec-websocket-key", ?KEY}, {~"sec-websocket-version", ~"13"}],
    refused(Config, ~"/nosession", Headers, 500).

%% --- helpers ---

refused(Config, Path, Headers, Status) ->
    refused(Config, ~"GET", ~"HTTP/1.1", Path, Headers, Status).

refused(Config, Method, Version, Path, Headers, Status) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}], 5000
    ),
    ok = gen_tcp:send(Sock, [
        Method,
        ~" ",
        Path,
        ~" ",
        Version,
        ~"\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
        [[Name, ~": ", Value, ~"\r\n"] || {Name, Value} <- Headers],
        ~"\r\n"
    ]),
    StatusLine = <<"HTTP/1.1 ", (integer_to_binary(Status))/binary>>,
    {ok, Reply} = gen_tcp:recv(Sock, byte_size(StatusLine), 5000),
    ?assertEqual(StatusLine, Reply),
    %% The answer says that the connection closes, and it does.
    Rest = recv_until_closed(Sock, <<>>),
    ?assertMatch({match, _}, re:run(Rest, ~"\r\nconnection: ([a-z]+, )?close\r\n")),
    Listener = ?config(listener, Config),
    receive
        {[roadrunner, request, stop], #{listener_name := Listener} = Metadata} ->
            ?assertMatch(#{status := Status, response_kind := websocket}, Metadata)
    after 5000 -> ct:fail(no_request_stop)
    end,
    ok = gen_tcp:close(Sock).

recv_until_closed(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} -> recv_until_closed(Sock, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc
    end.
