-module(roadrunner_ws_control_flood_SUITE).
-moduledoc """
A client that sends nothing but pings, or pongs nobody asked for, as fast
as it can, is closed with 1008 (policy violation) and reported as a
`control_frame_flood`, and one that pings now and then is served for good.

How the bytes of a flood reach the session is up to the network, so a
case does not count on them being read together: it goes on sending until
the session closes, which a session that lets a flood pass never does.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    ping_flood_closes_with_1008/1,
    ping_flood_over_tls_closes_with_1008/1,
    pong_flood_closes_with_1008/1,
    pings_with_their_pongs_read_never_close/1
]).

%% The frames of one write of a flood.
-define(FLOOD, 2000).

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [
        ping_flood_closes_with_1008,
        ping_flood_over_tls_closes_with_1008,
        pong_flood_closes_with_1008,
        pings_with_their_pongs_read_never_close
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = roadrunner_test_event_handler:start(),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(Case, Config) ->
    {Transport, Opts} =
        case Case of
            ping_flood_over_tls_closes_with_1008 ->
                {ssl, #{tls => roadrunner_test_certs:server_opts()}};
            _ ->
                {gen_tcp, #{}}
        end,
    {ok, _} = roadrunner_listener:start_link(
        ?MODULE, Opts#{port => 0, routes => [{~"/ws", roadrunner_ws_upgrade_handler}]}
    ),
    [{port, roadrunner_listener:port(?MODULE)}, {transport, Transport} | Config].

end_per_testcase(_Case, _Config) ->
    ok = roadrunner_listener:stop(?MODULE).

%% =============================================================================
%% Cases
%% =============================================================================

ping_flood_closes_with_1008(Config) ->
    flood_closes(16#89, Config).

ping_flood_over_tls_closes_with_1008(Config) ->
    flood_closes(16#89, Config).

pong_flood_closes_with_1008(Config) ->
    flood_closes(16#8A, Config).

pings_with_their_pongs_read_never_close(Config) ->
    %% Far more pings than a flood may have waiting, but never more than
    %% 100 at once.
    Transport = ?config(transport, Config),
    Sock = upgrade(Transport, Config),
    Frames = [binary:copy(control(16#89), 100), text(~"sync")],
    _ = lists:foldl(
        fun(_, Acc) ->
            ok = Transport:send(Sock, Frames),
            {sync, Rest} = until_sync_or_close(Transport, Sock, Acc),
            Rest
        end,
        <<>>,
        lists:seq(1, 20)
    ),
    ok = Transport:close(Sock).

%% =============================================================================
%% Helpers
%% =============================================================================

%% Flood until the session closes: the close is the last the client reads,
%% and the listener's event handler is told why.
flood_closes(OpByte, Config) ->
    Transport = ?config(transport, Config),
    Sock = upgrade(Transport, Config),
    Id = attach_rejected(),
    Close = flood(Transport, Sock, binary:copy(control(OpByte), ?FLOOD), <<>>),
    ?assertEqual(<<16#88, 2, 1008:16>>, Close),
    receive
        {Id, Reason, Size} -> ?assertEqual({control_frame_flood, 4}, {Reason, Size})
    after 5000 -> ct:fail(no_frame_rejected)
    end,
    ok = telemetry:detach(Id),
    _ = Transport:close(Sock),
    ok.

%% One write of the flood, with a text frame behind it: its echo means that
%% the session took this write in small enough reads to serve it, so another
%% follows.
flood(Transport, Sock, Frames, Acc) ->
    _ = Transport:send(Sock, [Frames, text(~"sync")]),
    case until_sync_or_close(Transport, Sock, Acc) of
        {sync, Rest} -> flood(Transport, Sock, Frames, Rest);
        {close, Frame} -> Frame
    end.

%% Read past the pongs to the echo of `sync`, with what came behind it, or to
%% the close frame.
until_sync_or_close(Transport, Sock, Acc) ->
    case Acc of
        <<16#8A, Len, _:Len/binary, Rest/binary>> ->
            until_sync_or_close(Transport, Sock, Rest);
        <<16#81, 4, "sync", Rest/binary>> ->
            {sync, Rest};
        <<16#88, Len, _:Len/binary, _/binary>> ->
            {close, binary:part(Acc, 0, 2 + Len)};
        _Partial ->
            {ok, Bytes} = Transport:recv(Sock, 0, 5000),
            until_sync_or_close(Transport, Sock, <<Acc/binary, Bytes/binary>>)
    end.

attach_rejected() ->
    Self = self(),
    Id = make_ref(),
    ok = telemetry:attach(
        Id,
        [roadrunner, ws, frame_rejected],
        fun(_Event, #{size := Size}, #{listener_name := Name, reason := Reason}, _) ->
            case Name of
                ?MODULE -> Self ! {Id, Reason, Size};
                _ -> ok
            end
        end,
        undefined
    ),
    Id.

upgrade(Transport, Config) ->
    {ok, Sock} = connect(Transport, ?config(port, Config)),
    ok = Transport:send(Sock, [
        ~"GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
        ~"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    ]),
    ?assertMatch(<<"HTTP/1.1 101", _/binary>>, recv_head(Transport, Sock, <<>>)),
    Sock.

connect(gen_tcp, Port) ->
    gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 5000);
connect(ssl, Port) ->
    ClientOpts = [{verify, verify_none} | roadrunner_test_certs:client_opts()],
    ssl:connect({127, 0, 0, 1}, Port, [binary, {active, false} | ClientOpts], 5000).

%% The 101's head; the session sends nothing before the client does.
recv_head(Transport, Sock, Acc) ->
    case binary:match(Acc, ~"\r\n\r\n") of
        nomatch ->
            {ok, Data} = Transport:recv(Sock, 0, 5000),
            recv_head(Transport, Sock, <<Acc/binary, Data/binary>>);
        {At, 4} ->
            ?assertEqual(At + 4, byte_size(Acc)),
            Acc
    end.

%% A masked control frame carrying `ping`, and a masked text frame.
control(OpByte) ->
    <<OpByte, 16#84, 1, 2, 3, 4, (mask(~"ping"))/binary>>.

text(Payload) ->
    <<16#81, (16#80 bor byte_size(Payload)), 1, 2, 3, 4, (mask(Payload))/binary>>.

mask(<<Payload:4/binary>>) ->
    crypto:exor(Payload, <<1, 2, 3, 4>>).
