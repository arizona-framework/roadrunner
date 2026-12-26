-module(roadrunner_http2_loop_response_tests).

-include_lib("eunit/include/eunit.hrl").

-behaviour(roadrunner_handler).
-export([handle/1, handle_info/3]).

%% Test handler. State is a list of `{push, IoData} | stop` directives;
%% each handle_info pops one directive and acts on it.
handle(Req) ->
    {{200, [], ~""}, Req}.

handle_info(go, Push, [{push, Data} | Rest]) ->
    ok = Push(Data),
    self() ! go,
    {ok, Rest};
handle_info(go, _Push, [stop | _]) ->
    {stop, undefined};
%% Disconnect tests run the loop with the probe pid as state.
handle_info({roadrunner_disconnect, Reason}, _Push, Probe) when is_pid(Probe) ->
    Probe ! {handler_got_disconnect, Reason},
    {ok, Probe};
%% Push tests report what each push returned, and keep looping, or stop
%% once a push failed.
handle_info(Info, Push, {report_pushes, Probe} = State) ->
    Probe ! {pushed, Info, Push(~"x")},
    {ok, State};
handle_info(Info, Push, {report_empty_pushes, Probe} = State) ->
    Probe ! {pushed, Info, Push(<<>>)},
    {ok, State};
handle_info(Info, Push, {stop_on_error, Probe} = State) ->
    case Push(~"x") of
        ok ->
            {ok, State};
        Error ->
            Probe ! {pushed, Info, Error},
            {stop, State}
    end.

%% --- empty push is a no-op ---

empty_push_skips_data_frame_test() ->
    %% `make_push(_, _)/1` short-circuits on empty data: pushing <<>>
    %% must not trigger an `h2_send_data` request to the conn.
    %% Sequence: handler pushes <<>>, then non-empty ~"x", then stops.
    %% The fake conn logs send events; we expect:
    %%   - 1 send_headers (run/5 prelude)
    %%   - 1 send_data carrying ~"x" (the non-empty push)
    %%   - 1 send_data carrying <<>> with END_STREAM (the stop)
    {FakeConn, Worker} = spawn_loop([{push, <<>>}, {push, ~"x"}, stop]),
    Worker ! go,
    ok = wait_for_exit(Worker, 1000),
    Sends = collect_sends(FakeConn),
    ?assertEqual(
        [
            {send_headers, 1, 200, [], false},
            {send_data, 1, ~"x", false},
            {send_data, 1, <<>>, true}
        ],
        Sends
    ),
    FakeConn ! stop.

%% --- sync exits on h2_stream_reset ---

sync_exits_on_stream_reset_test() ->
    %% When the conn replies `{h2_send_reset, Ref, StreamId, Why}` instead
    %% of `{h2_send_ack, Ref}`, `sync/2` raises `exit(stream_reset)`. The
    %% conn drives this when the peer has cancelled the stream.
    {FakeConn, Worker} = spawn_loop([{push, ~"hi"}, stop]),
    %% Tell the fake conn to RST_STREAM the next send_data instead of
    %% acking.
    FakeConn ! {reset_next, 1},
    MRef = erlang:monitor(process, Worker),
    Worker ! go,
    receive
        {'DOWN', MRef, process, Worker, Reason} ->
            ?assertEqual(stream_reset, Reason)
    after 1000 ->
        error(worker_did_not_exit)
    end,
    FakeConn ! stop.

%% --- client disconnect delivers {roadrunner_disconnect, _} ---

%% A peer RST_STREAM arriving while the loop is idle (surfaced by the
%% conn as `{h2_stream_reset, StreamId, Why}`) delivers
%% `{roadrunner_disconnect, reset}` and ends the loop with no END_STREAM
%% DATA frame. Spawned so the fake conn's `{sends, _}` reply can't bleed
%% into a sibling test's mailbox.
loop_delivers_disconnect_on_stream_reset_test_() ->
    {spawn, fun() ->
        {FakeConn, Worker} = spawn_loop_with_state(self()),
        ok = wait_until_looping(Worker),
        Worker ! {h2_stream_reset, 1, peer},
        ok = wait_for_exit(Worker, 1000),
        ?assertEqual(reset, recv_disconnect()),
        ?assertEqual([{send_headers, 1, 200, [], false}], collect_sends(FakeConn)),
        FakeConn ! stop
    end}.

%% The conn process dying (the worker's monitor `'DOWN'`) delivers
%% `{roadrunner_disconnect, conn_down}` and ends the loop.
loop_delivers_disconnect_on_conn_down_test_() ->
    {spawn, fun() ->
        {FakeConn, Worker} = spawn_loop_with_state(self()),
        ok = wait_until_looping(Worker),
        Worker ! {'DOWN', make_ref(), process, FakeConn, killed},
        ok = wait_for_exit(Worker, 1000),
        ?assertEqual(conn_down, recv_disconnect()),
        ?assertEqual([{send_headers, 1, 200, [], false}], collect_sends(FakeConn)),
        FakeConn ! stop
    end}.

%% `run/5` monitors the conn itself (the worker does not), so the conn
%% really dying, not just a `'DOWN'` message, reaches the idle loop.
loop_monitors_the_conn_test_() ->
    {spawn, fun() ->
        {FakeConn, Worker} = spawn_loop_with_state(self()),
        ok = wait_until_looping(Worker),
        exit(FakeConn, kill),
        ok = wait_for_exit(Worker, 1000),
        ?assertEqual(conn_down, recv_disconnect())
    end}.

%% A push from the handler's `{roadrunner_disconnect, conn_down}` returns
%% `{error, closed}` at once instead of waiting forever on an ack from a
%% conn that is gone.
push_from_conn_down_disconnect_returns_error_test_() ->
    {spawn, fun() ->
        {FakeConn, Worker} = spawn_loop_with_state({report_pushes, self()}),
        WorkerMon = monitor(process, Worker),
        ok = wait_until_looping(Worker),
        exit(FakeConn, kill),
        ?assertEqual({{roadrunner_disconnect, conn_down}, {error, closed}}, recv_push()),
        ?assertEqual(normal, recv_down(WorkerMon))
    end}.

%% An empty push from that disconnect is a no-op, as ever.
empty_push_from_conn_down_disconnect_is_ok_test_() ->
    {spawn, fun() ->
        {FakeConn, Worker} = spawn_loop_with_state({report_empty_pushes, self()}),
        WorkerMon = monitor(process, Worker),
        ok = wait_until_looping(Worker),
        exit(FakeConn, kill),
        ?assertEqual({{roadrunner_disconnect, conn_down}, ok}, recv_push()),
        ?assertEqual(normal, recv_down(WorkerMon))
    end}.

%% A handler that stops once a push found the conn gone ends normally,
%% with nothing left to finish on the wire.
stop_after_failed_push_ends_normally_test_() ->
    {spawn, fun() ->
        Self = self(),
        FakeConn = spawn(fun() -> fake_conn_dies_on_data(Self) end),
        Worker = spawn(fun() ->
            roadrunner_http2_loop_response:run(
                FakeConn, 1, 200, [], {?MODULE, {stop_on_error, Self}}
            )
        end),
        WorkerMon = monitor(process, Worker),
        ok = wait_until_looping(Worker),
        Worker ! go,
        ?assertEqual({go, {error, closed}}, recv_push()),
        ?assertEqual(normal, recv_down(WorkerMon))
    end}.

%% A push that finds the conn gone mid-send returns `{error, closed}`
%% instead of exiting the worker, and the loop still ends with the
%% handler's disconnect.
push_to_gone_conn_returns_error_test_() ->
    {spawn, fun() ->
        Self = self(),
        FakeConn = spawn(fun() -> fake_conn_dies_on_data(Self) end),
        Worker = spawn(fun() ->
            roadrunner_http2_loop_response:run(
                FakeConn, 1, 200, [], {?MODULE, {report_pushes, Self}}
            )
        end),
        WorkerMon = monitor(process, Worker),
        ok = wait_until_looping(Worker),
        Worker ! go,
        ?assertEqual({go, {error, closed}}, recv_push()),
        ?assertEqual({{roadrunner_disconnect, conn_down}, {error, closed}}, recv_push()),
        ?assertEqual(normal, recv_down(WorkerMon))
    end}.

%% --- OTP messages are answered, not delivered to the handler ---

loop_answers_otp_messages_test() ->
    %% `gen_server:call` gets `{error, not_supported}` (not a hang),
    %% `sys:get_state/1` returns the loop state, and `gen_server:cast` is
    %% a no-op that leaves the loop running.
    {FakeConn, Worker} = spawn_loop([stop]),
    ?assertEqual({error, not_supported}, gen_server:call(Worker, ping)),
    ?assertEqual([stop], sys:get_state(Worker)),
    ok = gen_server:cast(Worker, noop),
    ?assertEqual([stop], sys:get_state(Worker)),
    %% Drive the loop to stop so the worker exits cleanly.
    Worker ! go,
    ok = wait_for_exit(Worker, 1000),
    FakeConn ! stop.

%% --- helpers ---

spawn_loop(Directives) ->
    Self = self(),
    FakeConn = spawn(fun() -> fake_conn_loop(Self, []) end),
    Worker = spawn(fun() ->
        roadrunner_http2_loop_response:run(FakeConn, 1, 200, [], {?MODULE, Directives})
    end),
    {FakeConn, Worker}.

spawn_loop_with_state(State) ->
    Self = self(),
    FakeConn = spawn(fun() -> fake_conn_loop(Self, []) end),
    Worker = spawn(fun() ->
        roadrunner_http2_loop_response:run(FakeConn, 1, 200, [], {?MODULE, State})
    end),
    {FakeConn, Worker}.

%% Block until the worker has sent its headers and is idle in
%% `info_loop`. `sys:get_state/1` is answered only from the loop, so it
%% returns only after the worker is past its headers
%% (`roadrunner_http2_worker_sync:send_headers/5`) — without this a
%% disconnect message could be intercepted by the sync receive. A monitor
%% set before this call is in place once it returns, so the worker cannot
%% end ahead of it when another process's death ends it.
wait_until_looping(Worker) ->
    _ = sys:get_state(Worker, 1000),
    ok.

recv_push() ->
    receive
        {pushed, Info, Result} -> {Info, Result}
    after 1000 -> error(no_push_reported)
    end.

recv_down(Mon) ->
    receive
        {'DOWN', Mon, process, _, Reason} -> Reason
    after 1000 -> error(worker_did_not_exit)
    end.

%% A conn that acks the response HEADERS, then dies on the first DATA.
fake_conn_dies_on_data(Reporter) ->
    receive
        {h2_send_headers, From, Ref, _StreamId, _Status, _Headers, _EndStream} ->
            From ! {h2_send_ack, Ref},
            fake_conn_dies_on_data(Reporter);
        {h2_send_data, _From, _Ref, _StreamId, _Bin, _Size, _EndStream} ->
            exit(gone)
    end.

recv_disconnect() ->
    receive
        {handler_got_disconnect, Reason} -> Reason
    after 1000 -> error(no_disconnect_delivered)
    end.

fake_conn_loop(Reporter, Sends) ->
    fake_conn_loop(Reporter, Sends, undefined).

%% ResetStreamId = undefined means ack every h2_send_data normally;
%% set to a stream id by `{reset_next, _}` to make the next matching
%% h2_send_data reply with `{h2_send_reset, Ref, StreamId, peer}` instead.
fake_conn_loop(Reporter, Sends, ResetStreamId) ->
    receive
        stop ->
            Reporter ! {sends, lists:reverse(Sends)};
        {dump, From} ->
            From ! {sends, lists:reverse(Sends)},
            fake_conn_loop(Reporter, Sends, ResetStreamId);
        {reset_next, StreamId} ->
            fake_conn_loop(Reporter, Sends, StreamId);
        {h2_send_headers, From, Ref, StreamId, Status, Headers, EndStream} ->
            From ! {h2_send_ack, Ref},
            fake_conn_loop(
                Reporter,
                [{send_headers, StreamId, Status, Headers, EndStream} | Sends],
                ResetStreamId
            );
        {h2_send_data, From, Ref, StreamId, _Bin, _Size, _EndStream} when
            StreamId =:= ResetStreamId
        ->
            From ! {h2_send_reset, Ref, StreamId, peer},
            %% Worker exits via sync/1; revert to normal mode in case
            %% more messages arrive (they should not).
            fake_conn_loop(Reporter, Sends, undefined);
        {h2_send_data, From, Ref, StreamId, Bin, _Size, EndStream} ->
            From ! {h2_send_ack, Ref},
            fake_conn_loop(
                Reporter, [{send_data, StreamId, Bin, EndStream} | Sends], ResetStreamId
            )
    end.

wait_for_exit(Pid, Timeout) ->
    MRef = erlang:monitor(process, Pid),
    receive
        {'DOWN', MRef, process, Pid, _} -> ok
    after Timeout ->
        error(worker_did_not_finish)
    end.

collect_sends(FakeConn) ->
    FakeConn ! {dump, self()},
    receive
        {sends, Sends} -> Sends
    after 1000 ->
        error(no_sends_received)
    end.
