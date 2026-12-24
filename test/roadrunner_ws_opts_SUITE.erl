-module(roadrunner_ws_opts_SUITE).
-moduledoc """
Per-upgrade WebSocket options (`t:roadrunner_ws_handler:upgrade_opts/0`)
and the listener `ws` options they fall back to: compression, the idle
timeout, size caps and the session process's GC settings, and an upgrade
whose options the session cannot run with. The handler is
`roadrunner_ws_opts_handler`; each route's state carries the options.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_testcase/2, end_per_testcase/2]).
%% The logger handler `invalid_upgrade_reports_a_crash` adds.
-export([log/2]).
-export([
    compress_off_by_default/1,
    listener_accepts_compression/1,
    listener_compression_settings/1,
    upgrade_declines_compression/1,
    listener_declines_compression/1,
    idle_session_closes/1,
    traffic_keeps_session_open/1,
    listener_idle_timeout/1,
    tls_idle_session_closes/1,
    tls_echo_past_active_window/1,
    tls_once_session_reads_large_frames/1,
    tcp_echo_past_active_window/1,
    tls_closed_before_arm_exits_cleanly/1,
    upgrade_frame_cap/1,
    default_frame_cap/1,
    default_message_cap/1,
    upgrade_frame_cap_raises_message_cap/1,
    upgrade_rejects_infinite_frame_cap/1,
    upgrade_rejects_unsafe_headers/1,
    invalid_upgrade_after_a_pipelined_request/1,
    invalid_upgrade_reports_a_crash/1,
    invalid_upgrade_frees_its_slot/1,
    invalid_session_setting_frees_its_connection/1,
    upgrade_gc_settings/1,
    every_option_accepted/1
]).

-define(H, roadrunner_ws_opts_handler).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        compress_off_by_default,
        listener_accepts_compression,
        listener_compression_settings,
        upgrade_declines_compression,
        listener_declines_compression,
        idle_session_closes,
        traffic_keeps_session_open,
        listener_idle_timeout,
        tls_idle_session_closes,
        tls_echo_past_active_window,
        tls_once_session_reads_large_frames,
        tcp_echo_past_active_window,
        tls_closed_before_arm_exits_cleanly,
        upgrade_frame_cap,
        default_frame_cap,
        default_message_cap,
        upgrade_frame_cap_raises_message_cap,
        upgrade_rejects_infinite_frame_cap,
        upgrade_rejects_unsafe_headers,
        invalid_upgrade_after_a_pipelined_request,
        invalid_upgrade_reports_a_crash,
        invalid_upgrade_frees_its_slot,
        invalid_session_setting_frees_its_connection,
        upgrade_gc_settings,
        every_option_accepted
    ].

init_per_testcase(Case, Config) ->
    {ok, _} = roadrunner_listener:start_link(
        ?MODULE,
        maps:merge(maps:merge(listener_tls(Case), listener_slots(Case)), #{
            port => 0,
            ws => listener_ws(Case),
            routes => [
                {~"/ws", ?H, #{report => self(), opts => upgrade_opts(Case)}},
                {~"/ok", roadrunner_keepalive_handler, undefined}
            ]
        })
    ),
    [{port, roadrunner_listener:port(?MODULE)} | watch(Case, Config)].

end_per_testcase(Case, Config) ->
    ok = unwatch(Case, Config),
    ok = roadrunner_listener:stop(?MODULE).

%% The crash case watches the listener's request events and the
%% handler-crash log, which the test config's `critical` level would drop.
watch(invalid_upgrade_reports_a_crash = Case, Config) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    Self = self(),
    ok = telemetry:attach_many(
        Case,
        [
            [roadrunner, request, start],
            [roadrunner, request, stop],
            [roadrunner, request, exception]
        ],
        fun
            (Event, _Measurements, #{listener_name := ?MODULE} = Metadata, _) ->
                Self ! {telemetry_event, Event, Metadata};
            (_Event, _Measurements, _OtherListener, _) ->
                ok
        end,
        []
    ),
    #{level := Level} = logger:get_primary_config(),
    ok = logger:set_primary_config(level, error),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => #{report => Self}}),
    [{logger_level, Level} | Config];
%% The slot case learns which process served a connection from the
%% listener's close event, which fires in it, to wait for it to exit.
watch(invalid_session_setting_frees_its_connection = Case, Config) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    Self = self(),
    ok = telemetry:attach(
        Case,
        [roadrunner, listener, conn_close],
        fun
            (_Event, _Measurements, #{listener_name := ?MODULE, peer := Peer}, _) ->
                Self ! {conn_closed, Peer, self()};
            (_Event, _Measurements, _OtherListener, _) ->
                ok
        end,
        []
    ),
    Config;
watch(_Case, Config) ->
    Config.

unwatch(invalid_upgrade_reports_a_crash = Case, Config) ->
    ok = logger:remove_handler(?MODULE),
    ok = logger:set_primary_config(level, ?config(logger_level, Config)),
    telemetry:detach(Case);
unwatch(invalid_session_setting_frees_its_connection = Case, _Config) ->
    telemetry:detach(Case);
unwatch(_Case, _Config) ->
    ok.

%% A handler-crash report goes to the test, with the peer of the request
%% it was logged for; anything else logged is dropped.
log(
    #{msg := {report, #{msg := "roadrunner handler crashed"} = Report}, meta := #{peer := Peer}},
    #{config := #{report := Pid}}
) ->
    Pid ! {crash_log, Peer, Report},
    ok;
log(_Event, _Config) ->
    ok.

%% One request, or one connection, at a time, the next one refused while
%% it lasts, and no reaper to give back a slot a crashed connection kept.
listener_slots(invalid_upgrade_frees_its_slot) ->
    #{
        max_concurrent_requests => 1,
        overload_mode => {shed, #{}},
        slot_reconciliation => disabled
    };
listener_slots(invalid_session_setting_frees_its_connection) ->
    #{max_clients => 1, slot_reconciliation => disabled};
listener_slots(_Case) ->
    #{}.

listener_tls(Case) when
    Case =:= tls_idle_session_closes;
    Case =:= tls_echo_past_active_window;
    Case =:= tls_once_session_reads_large_frames;
    Case =:= tls_closed_before_arm_exits_cleanly
->
    {ok, _} = application:ensure_all_started(ssl),
    #{tls => roadrunner_test_certs:server_opts()};
listener_tls(_Case) ->
    #{}.

listener_ws(listener_declines_compression) ->
    #{compress => false};
listener_ws(Case) when
    Case =:= listener_accepts_compression; Case =:= upgrade_declines_compression
->
    #{compress => true};
listener_ws(listener_compression_settings) ->
    #{compress => #{server_window_bits => 12, client_window_bits => 12, mem_level => 4}};
listener_ws(listener_idle_timeout) ->
    #{idle_timeout => 100};
listener_ws(_Case) ->
    #{}.

upgrade_opts(upgrade_declines_compression) ->
    #{compress => false};
upgrade_opts(Case) when
    Case =:= idle_session_closes;
    Case =:= tls_idle_session_closes
->
    #{idle_timeout => 100};
upgrade_opts(traffic_keeps_session_open) ->
    %% The gaps between echoes (60 ms) stay well inside it on a loaded run.
    #{idle_timeout => 300};
upgrade_opts(tls_once_session_reads_large_frames) ->
    #{active => once};
upgrade_opts(tcp_echo_past_active_window) ->
    #{active => 4};
upgrade_opts(upgrade_frame_cap) ->
    #{max_frame_size => 4};
upgrade_opts(upgrade_frame_cap_raises_message_cap) ->
    #{max_frame_size => 2097152};
upgrade_opts(Case) when
    Case =:= upgrade_rejects_infinite_frame_cap;
    Case =:= invalid_upgrade_after_a_pipelined_request;
    Case =:= invalid_upgrade_reports_a_crash;
    Case =:= invalid_upgrade_frees_its_slot
->
    #{max_frame_size => infinity};
upgrade_opts(upgrade_rejects_unsafe_headers) ->
    #{headers => [{~"x-a", ~"a\r\nb"}]};
upgrade_opts(invalid_session_setting_frees_its_connection) ->
    #{fullsweep_after => -1};
upgrade_opts(upgrade_gc_settings) ->
    #{fullsweep_after => 7, max_heap_size => 1000000};
upgrade_opts(every_option_accepted) ->
    #{
        headers => [{~"x-session", ~"1"}],
        compress => false,
        idle_timeout => 60000,
        max_frame_size => 1024,
        max_message_size => 4096,
        recv_buffer => 2048,
        hibernate_after => 60000,
        active => once,
        fullsweep_after => 10,
        max_heap_size => 1000000
    };
upgrade_opts(_Case) ->
    #{}.

%% =============================================================================
%% Compression
%% =============================================================================

compress_off_by_default(Config) ->
    {_Sock, Head, _Pid} = upgrade(Config, deflate_offer()),
    ?assertEqual(nomatch, binary:match(Head, ~"sec-websocket-extensions")).

listener_accepts_compression(Config) ->
    {_Sock, Head, _Pid} = upgrade(Config, deflate_offer()),
    ?assertNotEqual(nomatch, binary:match(Head, ~"sec-websocket-extensions: permessage-deflate")).

listener_compression_settings(Config) ->
    %% A browser-style offer (`client_max_window_bits` bare): the 101
    %% announces both smaller windows.
    {_Sock, Head, _Pid} = upgrade(
        Config,
        [~"Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits\r\n"]
    ),
    ?assertNotEqual(
        nomatch,
        binary:match(
            Head,
            ~"sec-websocket-extensions: permessage-deflate; server_max_window_bits=12; client_max_window_bits=12"
        )
    ).

upgrade_declines_compression(Config) ->
    {_Sock, Head, _Pid} = upgrade(Config, deflate_offer()),
    ?assertEqual(nomatch, binary:match(Head, ~"sec-websocket-extensions")).

listener_declines_compression(Config) ->
    {_Sock, Head, _Pid} = upgrade(Config, deflate_offer()),
    ?assertEqual(nomatch, binary:match(Head, ~"sec-websocket-extensions")).

%% =============================================================================
%% Idle timeout
%% =============================================================================

idle_session_closes(Config) ->
    %% Nothing from the client: a 1001 close within two intervals.
    {Sock, _Head, _Pid} = upgrade(Config, []),
    ?assertEqual(<<16#88, 2, 1001:16>>, recv_frame(Sock, 1000)),
    ?assertEqual({terminated, timeout}, terminated()).

traffic_keeps_session_open(Config) ->
    %% Eight echoes 60 ms apart span more than one 300 ms interval; each one
    %% is answered, then the silence after them closes the session.
    {Sock, _Head, _Pid} = upgrade(Config, []),
    ok = lists:foreach(
        fun(_) ->
            receive
            after 60 -> ok
            end,
            ok = gen_tcp:send(Sock, masked(16#81, ~"hi")),
            ?assertEqual(<<16#81, 2, "hi">>, recv_frame(Sock, 1000))
        end,
        lists:seq(1, 8)
    ),
    ?assertEqual(<<16#88, 2, 1001:16>>, recv_frame(Sock, 1000)),
    ?assertEqual({terminated, timeout}, terminated()).

listener_idle_timeout(Config) ->
    {Sock, _Head, _Pid} = upgrade(Config, []),
    ?assertEqual(<<16#88, 2, 1001:16>>, recv_frame(Sock, 1000)).

tls_idle_session_closes(Config) ->
    %% Over TLS the idle check reads the TLS socket's byte count.
    {ok, Sock} = ssl:connect(
        {127, 0, 0, 1},
        ?config(port, Config),
        [binary, {active, false}, {verify, verify_none}],
        5000
    ),
    ok = ssl:send(Sock, upgrade_request([])),
    {ok, Bytes} = ssl:recv(Sock, 0, 5000),
    ?assertMatch(<<"HTTP/1.1 101", _/binary>>, Bytes),
    _ = session(),
    ?assertEqual({terminated, timeout}, terminated()).

tls_once_session_reads_large_frames(Config) ->
    %% A TLS session reading with `{active, once}` keeps the listener's
    %% read buffer (its records run up to 16 KB) instead of adapting it,
    %% and answers large and small frames alike.
    {ok, Sock} = ssl:connect(
        {127, 0, 0, 1},
        ?config(port, Config),
        [binary, {active, false}, {verify, verify_none}],
        5000
    ),
    ok = ssl:send(Sock, upgrade_request([])),
    {ok, Bytes} = ssl:recv(Sock, 0, 5000),
    ?assertMatch(<<"HTTP/1.1 101", _/binary>>, Bytes),
    Big = binary:copy(~"x", 20000),
    ok = ssl:send(Sock, masked16(16#81, Big)),
    ?assertEqual({ok, <<16#81, 126, 20000:16, Big/binary>>}, ssl:recv(Sock, 20004, 5000)),
    ok = ssl:send(Sock, masked(16#81, ~"hi")),
    ?assertEqual({ok, <<16#81, 2, "hi">>}, ssl:recv(Sock, 4, 5000)).

tls_echo_past_active_window(Config) ->
    %% A TLS session reads with `{active, N}`; more echoes than one arm
    %% allows make ssl report the socket passive, and the session re-arms
    %% it and keeps answering.
    {ok, Sock} = ssl:connect(
        {127, 0, 0, 1},
        ?config(port, Config),
        [binary, {active, false}, {verify, verify_none}],
        5000
    ),
    ok = ssl:send(Sock, upgrade_request([])),
    {ok, Bytes} = ssl:recv(Sock, 0, 5000),
    ?assertMatch(<<"HTTP/1.1 101", _/binary>>, Bytes),
    ok = lists:foreach(
        fun(_) ->
            ok = ssl:send(Sock, masked(16#81, ~"hi")),
            ?assertEqual({ok, <<16#81, 2, "hi">>}, ssl:recv(Sock, 4, 1000))
        end,
        lists:seq(1, 20)
    ).

tls_closed_before_arm_exits_cleanly(_Config) ->
    %% A TLS socket that is already closed when the session arms it for
    %% `{active, N}` ends the session normally instead of crashing it.
    {ok, LSock} = ssl:listen(0, [binary, {active, false} | roadrunner_test_certs:server_opts()]),
    {ok, {_, Port}} = ssl:sockname(LSock),
    Client = spawn_link(fun() ->
        {ok, _} = ssl:connect(
            {127, 0, 0, 1}, Port, [binary, {active, false}, {verify, verify_none}], 5000
        ),
        receive
            stop -> ok
        end
    end),
    {ok, Accepted} = ssl:transport_accept(LSock, 5000),
    {ok, Sock} = ssl:handshake(Accepted, 5000),
    ok = ssl:close(Sock),
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        ws_max_frame_size => 1024,
        ws_max_message_size => 1024,
        ws_hibernate_after => infinity,
        ws_idle_timeout => infinity,
        ws_active => undefined,
        ws_buffer => undefined,
        handler_spawn_opts => []
    }),
    {module, _} = code:ensure_loaded(roadrunner_ws_echo_handler),
    {Pid, Ref} = spawn_monitor(fun() ->
        roadrunner_ws_session:serve(
            fun() -> exit(normal) end,
            {
                {ssl, Sock},
                roadrunner_ws_echo_handler,
                undefined,
                {?MODULE, undefined},
                none,
                <<>>,
                ProtoOpts
            }
        )
    end),
    receive
        {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(normal, Reason)
    after 5000 -> ct:fail(session_still_running)
    end,
    Client ! stop,
    ok = ssl:close(LSock).

tcp_echo_past_active_window(Config) ->
    %% An upgrade reading with `{active, 4}`: more echoes than one arm
    %% allows make the socket passive, and the session re-arms it and
    %% keeps answering.
    {Sock, _Head, _Pid} = upgrade(Config, []),
    ok = lists:foreach(
        fun(_) ->
            ok = gen_tcp:send(Sock, masked(16#81, ~"hi")),
            ?assertEqual(<<16#81, 2, "hi">>, recv_frame(Sock, 1000))
        end,
        lists:seq(1, 10)
    ).

%% =============================================================================
%% Size caps and process settings
%% =============================================================================

upgrade_frame_cap(Config) ->
    {Sock, _Head, _Pid} = upgrade(Config, []),
    ok = gen_tcp:send(Sock, masked(16#81, ~"hello")),
    ?assertEqual(<<16#88, 2, 1009:16>>, recv_frame(Sock, 1000)),
    ?assertEqual({terminated, {error, max_frame_size}}, terminated()).

default_frame_cap(Config) ->
    %% A frame declaring one byte over 1 MB closes on its header.
    {Sock, _Head, _Pid} = upgrade(Config, []),
    ok = gen_tcp:send(Sock, <<16#82, (16#80 bor 127), 1048577:64, 1, 2, 3, 4>>),
    ?assertEqual(<<16#88, 2, 1009:16>>, recv_frame(Sock, 5000)),
    ?assertEqual({terminated, {error, max_frame_size}}, terminated()).

default_message_cap(Config) ->
    %% Two fragments, each under the frame cap, close once their total
    %% passes 1 MB: on the continuation's header, before its payload.
    {Sock, _Head, _Pid} = upgrade(Config, []),
    ok = gen_tcp:send(Sock, masked64(16#02, binary:copy(~"a", 614400))),
    ok = gen_tcp:send(Sock, <<16#80, (16#80 bor 127), 614400:64, 1, 2, 3, 4>>),
    ?assertEqual(<<16#88, 2, 1009:16>>, recv_frame(Sock, 5000)),
    ?assertEqual({terminated, {error, max_message_size}}, terminated()).

upgrade_frame_cap_raises_message_cap(Config) ->
    %% An upgrade raising only `max_frame_size` above the listener's
    %% message cap takes a single frame up to it.
    {Sock, _Head, _Pid} = upgrade(Config, []),
    ok = gen_tcp:send(Sock, masked64(16#82, binary:copy(~"a", 1572864))),
    ok = gen_tcp:send(Sock, masked(16#81, ~"hi")),
    ?assertEqual(<<16#81, 2, "hi">>, recv_frame(Sock, 5000)).

upgrade_gc_settings(Config) ->
    {_Sock, _Head, Pid} = upgrade(Config, []),
    ?assertEqual(
        7, proplists:get_value(fullsweep_after, element(2, process_info(Pid, garbage_collection)))
    ),
    ?assertMatch({max_heap_size, #{size := 1000000}}, process_info(Pid, max_heap_size)).

every_option_accepted(Config) ->
    {Sock, Head, _Pid} = upgrade(Config, deflate_offer()),
    ?assertNotEqual(nomatch, binary:match(Head, ~"x-session: 1")),
    ?assertEqual(nomatch, binary:match(Head, ~"sec-websocket-extensions")),
    ok = gen_tcp:send(Sock, masked(16#81, ~"hi")),
    ?assertEqual(<<16#81, 2, "hi">>, recv_frame(Sock, 1000)).

%% =============================================================================
%% Invalid upgrades
%% =============================================================================

upgrade_rejects_infinite_frame_cap(Config) ->
    %% A size cap outside `limit()` is a handler bug, answered before any
    %% 101 as a handler crash is: a 500 that closes the connection, so no
    %% frame is ever read under no cap at all.
    Sock = connect(Config),
    ok = gen_tcp:send(Sock, upgrade_request([])),
    ?assertEqual([{500, ~"close"}], responses(recv_all(Sock, <<>>))).

upgrade_rejects_unsafe_headers(Config) ->
    %% A 101 header with a CR, LF or NUL cannot go on the wire. It is found
    %% as the answer to the upgrade is worked out, before anything is sent,
    %% and answered as the size cap above is.
    Sock = connect(Config),
    ok = gen_tcp:send(Sock, upgrade_request([])),
    ?assertEqual([{500, ~"close"}], responses(recv_all(Sock, <<>>))).

invalid_upgrade_after_a_pipelined_request(Config) ->
    %% The response queued for a request pipelined ahead of the upgrade goes
    %% out once, then the 500.
    Sock = connect(Config),
    ok = gen_tcp:send(Sock, [~"GET /ok HTTP/1.1\r\nHost: x\r\n\r\n", upgrade_request([])]),
    ?assertEqual([{200, undefined}, {500, ~"close"}], responses(recv_all(Sock, <<>>))).

invalid_upgrade_reports_a_crash(Config) ->
    %% Reported as a handler crash: `request_exception`, no `request_stop`,
    %% and the handler-crash log, all before the connection closes. Only
    %% this connection's are read: a session an earlier case left open can
    %% still end under the same listener name.
    Sock = connect(Config),
    {ok, {_, Port}} = inet:sockname(Sock),
    ok = gen_tcp:send(Sock, upgrade_request([])),
    _ = recv_all(Sock, <<>>),
    Reason = {invalid_ws_upgrade_opt, max_frame_size, infinity},
    ?assertMatch({[roadrunner, request, start], _}, request_event(Port)),
    ?assertMatch(
        {[roadrunner, request, exception], #{kind := error, reason := Reason}},
        request_event(Port)
    ),
    ?assertMatch(#{handler := ?H, class := error, reason := Reason}, crash_log(Port)),
    %% Each of them fired before the close the client read.
    receive
        {telemetry_event, Event, #{peer := {_, Port}}} -> ct:fail({unexpected, Event})
    after 0 -> ok
    end.

invalid_upgrade_frees_its_slot(Config) ->
    %% The refused upgrade's request slot is back once its connection
    %% closes: the next connection's request is served, not shed.
    Sock = connect(Config),
    ok = gen_tcp:send(Sock, upgrade_request([])),
    _ = recv_all(Sock, <<>>),
    Next = connect(Config),
    ok = gen_tcp:send(Next, ~"GET /ok HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
    ?assertMatch([{200, _}], responses(recv_all(Next, <<>>))).

invalid_session_setting_frees_its_connection(Config) ->
    %% A setting the runtime refuses only as the session starts, after the
    %% 101, ends the session as a crash in it does: the connection's slot is
    %% back once it closes, so the next connection is served. The close
    %% lingers until the client closes too, and the slot is given back
    %% only as the connection's process exits, so the next connection
    %% waits for that exit, not for the close it reads.
    Sock = connect(Config),
    {ok, {_, Port}} = inet:sockname(Sock),
    ok = gen_tcp:send(Sock, upgrade_request([])),
    ?assertMatch(<<"HTTP/1.1 101", _/binary>>, recv_all(Sock, <<>>)),
    ok = gen_tcp:close(Sock),
    ok = conn_exited(Port),
    Next = connect(Config),
    ok = gen_tcp:send(Next, ~"GET /ok HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
    ?assertMatch([{200, _}], responses(recv_all(Next, <<>>))).

%% =============================================================================
%% Helpers
%% =============================================================================

deflate_offer() ->
    [~"Sec-WebSocket-Extensions: permessage-deflate\r\n"].

connect(Config) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}], 5000
    ),
    Sock.

%% Everything the server sends until it closes.
recv_all(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} -> recv_all(Sock, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc
    end.

%% Each response in `Bytes`, in order: its status and its `connection`
%% header (`undefined` without one).
responses(<<>>) ->
    [];
responses(Bytes) ->
    [Head, Rest] = binary:split(Bytes, ~"\r\n\r\n"),
    [<<"HTTP/1.1 ", Code:3/binary, _/binary>> | Lines] = binary:split(Head, ~"\r\n", [global]),
    Fields = [list_to_tuple(binary:split(Line, ~": ")) || Line <- Lines],
    Length = binary_to_integer(proplists:get_value(~"content-length", Fields, ~"0")),
    <<_Body:Length/binary, Next/binary>> = Rest,
    [{binary_to_integer(Code), proplists:get_value(~"connection", Fields)} | responses(Next)].

%% The next request event of the connection from the client's `Port`.
request_event(Port) ->
    receive
        {telemetry_event, Event, #{peer := {_, Port}} = Metadata} -> {Event, Metadata}
    after 5000 -> ct:fail(no_request_event)
    end.

%% The handler-crash report logged for the connection from `Port`.
crash_log(Port) ->
    receive
        {crash_log, {_, Port}, Report} -> Report
    after 5000 -> ct:fail(no_crash_log)
    end.

%% Wait until the process that served the connection from the client's
%% `Port` has exited: its close event names it, and it may be gone by the
%% time it is monitored.
conn_exited(Port) ->
    receive
        {conn_closed, {_, Port}, Pid} ->
            Ref = monitor(process, Pid),
            receive
                {'DOWN', Ref, process, Pid, _} -> ok
            after 5000 -> ct:fail(conn_not_exited)
            end
    after 5000 -> ct:fail(no_conn_close)
    end.

%% Upgrade and return the socket, the 101's head and the session pid.
upgrade(Config, Extra) ->
    Sock = connect(Config),
    ok = gen_tcp:send(Sock, upgrade_request(Extra)),
    Head = recv_head(Sock, <<>>),
    ?assertMatch(<<"HTTP/1.1 101", _/binary>>, Head),
    {Sock, Head, session()}.

upgrade_request(Extra) ->
    [
        ~"GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
        ~"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n",
        Extra,
        ~"\r\n"
    ].

recv_head(Sock, Acc) ->
    case binary:match(Acc, ~"\r\n\r\n") of
        nomatch ->
            {ok, Data} = gen_tcp:recv(Sock, 0, 5000),
            recv_head(Sock, <<Acc/binary, Data/binary>>);
        _ ->
            Acc
    end.

session() ->
    receive
        {session, Pid} -> Pid
    after 5000 -> ct:fail(no_session)
    end.

terminated() ->
    receive
        {terminated, _} = Msg -> Msg
    after 5000 -> ct:fail(no_terminate)
    end.

%% One unmasked server frame with a payload under 126 bytes.
recv_frame(Sock, Timeout) ->
    {ok, <<Op, Len>>} = gen_tcp:recv(Sock, 2, Timeout),
    {ok, Payload} = gen_tcp:recv(Sock, Len, Timeout),
    <<Op, Len, Payload/binary>>.

%% A masked client frame with a 16-bit payload length (126 to 65535 bytes).
masked16(OpByte, Payload) ->
    Key = <<1, 2, 3, 4>>,
    KeyBin = binary:copy(Key, (byte_size(Payload) div 4) + 1),
    <<KeySlice:(byte_size(Payload))/binary, _/binary>> = KeyBin,
    <<OpByte, (16#80 bor 126), (byte_size(Payload)):16, Key/binary,
        (crypto:exor(Payload, KeySlice))/binary>>.

%% A masked client frame with a 64-bit payload length.
masked64(OpByte, Payload) ->
    Key = <<1, 2, 3, 4>>,
    KeyBin = binary:copy(Key, (byte_size(Payload) div 4) + 1),
    <<KeySlice:(byte_size(Payload))/binary, _/binary>> = KeyBin,
    <<OpByte, (16#80 bor 127), (byte_size(Payload)):64, Key/binary,
        (crypto:exor(Payload, KeySlice))/binary>>.

masked(OpByte, Payload) ->
    Key = <<1, 2, 3, 4>>,
    KeyBin = binary:copy(Key, (byte_size(Payload) div 4) + 1),
    <<KeySlice:(byte_size(Payload))/binary, _/binary>> = KeyBin,
    <<OpByte, (16#80 bor byte_size(Payload)), Key/binary, (crypto:exor(Payload, KeySlice))/binary>>.
