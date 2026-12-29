-module(roadrunner_busy_heap_SUITE).
-moduledoc """
The larger heap of a busy connection's process (`roadrunner_busy_heap`): in
a process of the test, in the process of an HTTP/2 connection, and in the two
of an HTTP/3 one.
Whether a process is busy goes by the clock. So a case that needs a busy one
sends messages until they came fast enough, and one that needs a process
with little to do lets a period pass.
""".

-behaviour(ct_suite).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([
    room_grows_with_what_is_alive_and_the_work/1,
    garbage_in_the_old_heap_is_not_alive/1,
    process_that_keeps_little_gets_the_least/1,
    heap_stays_within_its_cap/1,
    process_that_keeps_much_is_left_to_the_emulator/1,
    start_heap_is_the_least/1,
    dropped_heap_shrinks_at_once/1,
    dropped_heap_shrinks_with_more_of_it_alive/1,
    full_sweeps_last_as_long_as_the_heap/1,
    user_limits_win/1,
    busy_process_keeps_a_larger_heap/1,
    heap_grows_within_a_period/1,
    first_messages_stand_for_the_period/1,
    messages_handled_at_once_all_count/1,
    process_with_little_to_do_keeps_its_heap/1,
    process_without_a_heap_to_give_counts_nothing/1,
    process_settles_unless_it_is_busy/1,
    busy_http2_connection_works_on_a_larger_heap/1,
    http2_connection_follows_the_heap_floor_option/1,
    new_http2_connection_settles/1,
    busy_http3_connection_works_on_larger_heaps/1,
    http3_connection_with_much_under_way_gets_room/1,
    http3_connection_follows_the_heap_floor_option/1,
    client_without_a_handshake_gets_no_larger_heap/1,
    new_http3_connection_settles/1,
    idle_http3_connection_hibernates/1
]).

-define(M, roadrunner_busy_heap).
%% The messages in a period that make a process busy.
-define(MESSAGES, 64).
%% What the listener allows, and the most the case's process gets.
-define(CAP, 100000).
-define(MOST, 28690).
%% Words a case keeps alive, and reductions in a period: with what else its
%% process holds, the sizes for this much work, and for 4, 16 and 64 times as
%% much, are each well inside one step of the emulator's heap sizes.
-define(KEPT, 1800).
-define(WORK, 40000).

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [
        room_grows_with_what_is_alive_and_the_work,
        garbage_in_the_old_heap_is_not_alive,
        process_that_keeps_little_gets_the_least,
        heap_stays_within_its_cap,
        process_that_keeps_much_is_left_to_the_emulator,
        start_heap_is_the_least,
        dropped_heap_shrinks_at_once,
        dropped_heap_shrinks_with_more_of_it_alive,
        full_sweeps_last_as_long_as_the_heap,
        user_limits_win,
        busy_process_keeps_a_larger_heap,
        heap_grows_within_a_period,
        first_messages_stand_for_the_period,
        messages_handled_at_once_all_count,
        process_with_little_to_do_keeps_its_heap,
        process_without_a_heap_to_give_counts_nothing,
        process_settles_unless_it_is_busy,
        busy_http2_connection_works_on_a_larger_heap,
        http2_connection_follows_the_heap_floor_option,
        new_http2_connection_settles,
        busy_http3_connection_works_on_larger_heaps,
        http3_connection_with_much_under_way_gets_room,
        http3_connection_follows_the_heap_floor_option,
        client_without_a_handshake_gets_no_larger_heap,
        new_http3_connection_settles,
        idle_http3_connection_hibernates
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    Config.

end_per_suite(_Config) ->
    ok.

%% =============================================================================
%% The heap
%% =============================================================================

%% Twice the room for four times the work, or four times as much alive. The next
%% collection takes the heap there.
room_grows_with_what_is_alive_and_the_work(_Config) ->
    _ = [
        in_process([{fullsweep_after, 0}], fun() ->
            Kept = words(Words),
            ok = ?M:raise(heap(), Work),
            ?assertEqual(rounded(Words + Room), min_heap_size()),
            true = erlang:garbage_collect(),
            ?assert(info(heap_size) >= Words + Room),
            kept(Kept)
        end)
     || {Words, Work, Room} <- [
            {?KEPT, ?WORK, 2828},
            {?KEPT, 4 * ?WORK, 5656},
            {?KEPT, 16 * ?WORK, 11313},
            {?KEPT div 4, 4 * ?WORK, 2828}
        ]
    ],
    ok.

%% Data that survived two generational collections is in the old heap, and
%% stays there as garbage.
garbage_in_the_old_heap_is_not_alive(_Config) ->
    in_process([{fullsweep_after, 65535}], fun() ->
        Kept = words(?KEPT),
        ok = old_garbage(words(20000)),
        ?assert(old_heap_size() >= 20000),
        ok = ?M:raise(heap(), ?WORK),
        ?assertEqual(rounded(?KEPT + 2828), min_heap_size()),
        kept(Kept)
    end).

%% A collection has a price of its own, however little it copies.
process_that_keeps_little_gets_the_least(_Config) ->
    in_process([], fun() ->
        ok = ?M:raise(?M:new(?CAP, {20000, ?MOST}, keep), ?WORK),
        ?assertEqual(rounded(20000), min_heap_size())
    end).

heap_stays_within_its_cap(_Config) ->
    in_process([], fun() ->
        ok = ?M:raise(?M:new(3000, {20000, ?MOST}, keep), ?WORK),
        ?assertEqual(rounded(3000), min_heap_size())
    end),
    in_process([], fun() ->
        Kept = words(?KEPT),
        ok = ?M:raise(?M:new(5 * ?KEPT, {100, ?MOST}, keep), 64 * ?WORK),
        ?assertEqual(rounded(5 * ?KEPT), min_heap_size()),
        kept(Kept)
    end),
    %% Nor more than that, whatever the listener allows.
    in_process([], fun() ->
        Kept = words(6000),
        ok = ?M:raise(heap(), 64 * ?WORK),
        ?assertEqual(rounded(?MOST), min_heap_size()),
        kept(Kept)
    end).

%% With more than half of its most alive, a full sweep copies too much for the
%% room there is.
process_that_keeps_much_is_left_to_the_emulator(_Config) ->
    {fullsweep_after, Default} = erlang:system_info(fullsweep_after),
    in_process([], fun() ->
        Base = min_heap_size(),
        Heap = ?M:new(?CAP, {100, ?MOST}, sweep),
        Kept = words(?KEPT),
        ok = ?M:raise(Heap, ?WORK),
        ?assert(min_heap_size() > Base),
        More = words(?MOST div 2),
        ok = ?M:raise(Heap, ?WORK),
        ?assertEqual(Base, min_heap_size()),
        ?assertEqual(Default, fullsweep_after()),
        kept([Kept, More])
    end).

%% Of a listener that sets a `min_heap_size` larger than what the process
%% needs.
start_heap_is_the_least(_Config) ->
    in_process([{min_heap_size, 5000}], fun() ->
        Base = min_heap_size(),
        ok = ?M:raise(heap(), ?WORK),
        ?assertEqual(Base, min_heap_size())
    end).

dropped_heap_shrinks_at_once(_Config) ->
    in_process([], fun() ->
        Base = min_heap_size(),
        Heap = heap(),
        Kept = words(?KEPT),
        ok = ?M:raise(Heap, 64 * ?WORK),
        true = erlang:garbage_collect(),
        ok = ?M:drop(Heap),
        ?assertEqual(Base, min_heap_size()),
        ?assert(info(total_heap_size) < 8 * ?KEPT),
        kept(Kept)
    end).

%% One collection leaves it at its size, with a little more than a quarter of
%% it alive among garbage.
dropped_heap_shrinks_with_more_of_it_alive(_Config) ->
    in_process([], fun() ->
        Heap = heap(),
        Kept = words(5000),
        ok = ?M:raise(Heap, 64 * ?WORK),
        true = erlang:garbage_collect(),
        Raised = info(total_heap_size),
        More = words(Raised div 4 - 4500),
        ok = kept(words(Raised div 2)),
        ok = ?M:drop(Heap),
        ?assert(info(total_heap_size) < Raised),
        kept([Kept, More])
    end).

%% Only for a process that asked for them.
full_sweeps_last_as_long_as_the_heap(_Config) ->
    {fullsweep_after, Default} = erlang:system_info(fullsweep_after),
    in_process([], fun() ->
        Heap = ?M:new(?CAP, {100, ?MOST}, sweep),
        ?assertEqual(Default, fullsweep_after()),
        ok = ?M:raise(Heap, ?WORK),
        ?assertEqual(0, fullsweep_after()),
        ok = ?M:drop(Heap),
        ?assertEqual(Default, fullsweep_after())
    end),
    in_process([{fullsweep_after, 7}], fun() ->
        Heap = heap(),
        ok = ?M:raise(Heap, ?WORK),
        ?assertEqual(7, fullsweep_after()),
        ok = ?M:drop(Heap),
        ?assertEqual(7, fullsweep_after())
    end).

%% No larger heap without the listener's `heap_floor`, nor for a process that
%% has as much from the start, nor for one with a `max_heap_size`, which it
%% could be taken over.
user_limits_win(_Config) ->
    in_process([], fun() -> ?assertEqual(undefined, ?M:new(undefined, {100, ?MOST}, sweep)) end),
    in_process([{min_heap_size, 50000}], fun() ->
        ?assertEqual(undefined, ?M:new(50000, {100, 60000}, sweep))
    end),
    in_process([{max_heap_size, 1000000}], fun() -> ?assertEqual(undefined, heap()) end).

%% =============================================================================
%% When a process is busy
%% =============================================================================

%% Its heap is sized anew every period, for the work of the last one, and taken
%% back after the first one with few messages, whatever they made it do.
busy_process_keeps_a_larger_heap(_Config) ->
    in_process([{fullsweep_after, 0}], fun() ->
        Base = min_heap_size(),
        Kept = words(?KEPT),
        Counter = ?M:counter(heap()),
        ok = until_busy(Counter),
        ok = work_hard(),
        ok = counted(?MESSAGES, Counter),
        ok = await_check(),
        ok = ?M:check(Counter),
        ?assertEqual(rounded(?MOST), min_heap_size()),
        %% Less if the period took longer than a second.
        ok = work(?WORK),
        ok = counted(?MESSAGES, Counter),
        ok = await_check(),
        ok = ?M:check(Counter),
        ?assert(min_heap_size() > Base),
        ?assert(min_heap_size() =< rounded(?KEPT + 2828)),
        ok = work_hard(),
        ok = counted(?MESSAGES - 1, Counter),
        ok = await_check(),
        ok = ?M:check(Counter),
        ?assertEqual(Base, min_heap_size()),
        %% A second time is no different, and comes to an end as well.
        ok = until_busy(Counter),
        ?assert(min_heap_size() > Base),
        ok = await_check(),
        ok = ?M:check(Counter),
        ?assertEqual(Base, min_heap_size()),
        kept(Kept)
    end).

%% With four times the messages since its heap was sized there is no waiting
%% for the end of the period, and the same again.
heap_grows_within_a_period(_Config) ->
    in_process([{fullsweep_after, 0}], fun() ->
        Kept = words(?KEPT),
        Counter = ?M:counter(heap()),
        ok = until_busy(Counter),
        ok = counted(4 * ?MESSAGES, Counter),
        Sized = min_heap_size(),
        ok = work_hard(),
        ok = counted(12 * ?MESSAGES - 1, Counter),
        ?assertEqual(Sized, min_heap_size()),
        ok = ?M:count(Counter),
        ?assertEqual(rounded(?MOST), min_heap_size()),
        kept(Kept)
    end).

%% A process that got them in no time will do more in the rest of the period: it
%% has the heap for four times their work.
first_messages_stand_for_the_period(_Config) ->
    in_process([{fullsweep_after, 0}], fun() ->
        Kept = words(?KEPT),
        Heap = heap(),
        ok = until(fun() ->
            Counter = ?M:counter(Heap),
            ok = work(?WORK),
            ok = until_busy(Counter),
            Sized = min_heap_size(),
            ok = ?M:drop(Heap),
            Sized =:= rounded(?KEPT + 5656)
        end),
        kept(Kept)
    end).

%% Handled together they are no fewer: one short of enough does nothing, and
%% the next ones take the count past it.
messages_handled_at_once_all_count(_Config) ->
    in_process([], fun() ->
        Kept = words(?KEPT),
        Counter = ?M:counter(heap()),
        Base = min_heap_size(),
        ok = until(fun() ->
            ok = ?M:count(?MESSAGES - 1, Counter),
            ?assertEqual(Base, min_heap_size()),
            ok = ?M:count(?MESSAGES, Counter),
            min_heap_size() > Base
        end),
        kept(Kept)
    end).

%% However many messages there are in all. It becomes busy as any other once
%% they come fast.
process_with_little_to_do_keeps_its_heap(_Config) ->
    in_process([], fun() ->
        Base = min_heap_size(),
        Kept = words(?KEPT),
        Counter = ?M:counter(heap()),
        ok = counted(?MESSAGES - 1, Counter),
        ok = period_passes(),
        ok = counted(?MESSAGES - 1, Counter),
        ok = period_passes(),
        ?assertEqual(Base, min_heap_size()),
        ok = until_busy(Counter),
        ?assert(min_heap_size() > Base),
        kept(Kept)
    end).

process_without_a_heap_to_give_counts_nothing(_Config) ->
    in_process([], fun() ->
        Base = min_heap_size(),
        ok = counted(?MESSAGES, ?M:counter(undefined)),
        ?assertEqual(Base, min_heap_size())
    end).

%% What a process did at first leaves its heap a period later. A busy one keeps
%% its larger heap, and one without a heap to give is not asked.
process_settles_unless_it_is_busy(_Config) ->
    in_process([{fullsweep_after, 65535}], fun() ->
        Counter = ?M:counter(?M:new(?CAP, {100, ?MOST}, sweep)),
        ok = old_garbage(words(20000)),
        ok = ?M:settle_later(Counter),
        receive
            roadrunner_settle_heap -> ok = ?M:settle(Counter)
        end,
        ?assert(info(total_heap_size) < 5000),
        Kept = words(?KEPT),
        ok = until_busy(Counter),
        Raised = min_heap_size(),
        ok = ?M:settle(Counter),
        ?assertEqual(Raised, min_heap_size()),
        kept(Kept)
    end),
    in_process([], fun() ->
        ok = ?M:settle_later(?M:counter(undefined)),
        ok = period_passes(),
        ?assertEqual({messages, []}, process_info(self(), messages))
    end).

%% =============================================================================
%% HTTP/2 connections
%% =============================================================================

%% The connection's process gets one, and gives it back once the client is
%% quiet.
busy_http2_connection_works_on_a_larger_heap(_Config) ->
    with_http2_connection(#{}, fun(Conn, Process) ->
        Base = min_heap_size(Process),
        Conn1 = ask_until(fun() -> min_heap_size(Process) > Base end, 40, Conn),
        ok = until(fun() -> min_heap_size(Process) =:= Base end),
        ask(40, Conn1)
    end).

%% `handler_spawn`'s `heap_floor` turns it off, or limits it.
http2_connection_follows_the_heap_floor_option(_Config) ->
    Off = fun(Conn, Process) ->
        Base = min_heap_size(Process),
        Conn1 = lists:foldl(fun(_, C) -> ask(40, C) end, Conn, lists:seq(1, 10)),
        ?assertEqual(Base, min_heap_size(Process)),
        Conn1
    end,
    with_http2_connection(#{handler_spawn => #{heap_floor => false}}, Off),
    with_http2_connection(#{handler_spawn => #{opts => [{max_heap_size, 10000000}]}}, Off),
    %% One request at a time keeps little enough alive for so small a heap,
    %% and its work calls for a larger one.
    with_http2_connection(#{handler_spawn => #{heap_floor => #{max => 3000}}}, fun(Conn, Process) ->
        Conn1 = ask_until(fun() -> min_heap_size(Process) =:= rounded(3000) end, 1, Conn),
        lists:foldl(
            fun(_, C) ->
                C1 = ask(1, C),
                ?assert(min_heap_size(Process) =< rounded(3000)),
                C1
            end,
            Conn1,
            lists:seq(1, 200)
        )
    end).

%% What a TLS handshake and the first frames left goes a second later, also when
%% the client asks for nothing by then.
new_http2_connection_settles(_Config) ->
    _ = erlang:trace(new_processes, true, ['receive', garbage_collection]),
    with_http2_connection(#{}, fun(Conn, Process) ->
        receive
            {trace, Process, 'receive', roadrunner_settle_heap} -> ok
        end,
        receive
            {trace, Process, gc_major_start, _} -> ok
        end,
        _ = erlang:trace(new_processes, false, ['receive', garbage_collection]),
        Conn
    end).

%% =============================================================================
%% HTTP/3 connections
%% =============================================================================

%% The QUIC connection's process and the HTTP/3 one both get theirs, and both
%% give it back once the client is quiet.
busy_http3_connection_works_on_larger_heaps(_Config) ->
    with_connection(#{}, fun(Conn, Processes) ->
        Base = min_heap_sizes(Processes),
        ok = until(fun() ->
            ok = burst(Conn),
            larger(min_heap_sizes(Processes), Base)
        end),
        ok = until(fun() -> min_heap_sizes(Processes) =:= Base end),
        ok = burst(Conn)
    end).

%% Ninety uploads begun, each with gaps in it, are nearly 30,000 words alive in
%% the QUIC connection's process. That is much, but the default `max` still
%% leaves room beyond it.
http3_connection_with_much_under_way_gets_room(_Config) ->
    with_connection(#{}, fun(Conn, [Quic, _Http3]) ->
        _ = [upload_with_gaps(Conn) || _ <- lists:seq(1, 90)],
        ok = until(fun() ->
            _ = [
                ok = roadrunner_quic_test_conn:send_frames(Conn, [ping])
             || _ <- lists:seq(1, ?MESSAGES)
            ],
            min_heap_size(Quic) =:= rounded(46422)
        end)
    end).

%% `handler_spawn`'s `heap_floor` turns it off, or limits it.
http3_connection_follows_the_heap_floor_option(_Config) ->
    with_connection(#{handler_spawn => #{heap_floor => false}}, fun(Conn, Processes) ->
        Base = min_heap_sizes(Processes),
        _ = [ok = burst(Conn) || _ <- lists:seq(1, 10)],
        ?assertEqual(Base, min_heap_sizes(Processes))
    end),
    with_connection(#{handler_spawn => #{heap_floor => #{max => 6000}}}, fun(Conn, [Quic, _]) ->
        ok = until(fun() ->
            {200, _, _} = roadrunner_quic_test_h3:get(Conn, ~"/"),
            min_heap_size(Quic) =:= rounded(6000)
        end)
    end),
    %% It turns the option off for every process, though the limit itself does
    %% not reach the QUIC connection's.
    with_connection(#{handler_spawn => #{opts => [{max_heap_size, 10000000}]}}, fun(
        Conn, Processes
    ) ->
        Base = min_heap_sizes(Processes),
        _ = [ok = burst(Conn) || _ <- lists:seq(1, 10)],
        ?assertEqual(Base, min_heap_sizes(Processes))
    end).

%% Any stranger can send datagrams from an address that is not theirs. The
%% call comes back after all of them.
client_without_a_handshake_gets_no_larger_heap(_Config) ->
    {ok, Socket} = roadrunner_quic_socket:open(0, #{}),
    Peer = {{127, 0, 0, 1}, 4433},
    {ok, Conn} = roadrunner_quic_connection:start(
        Socket,
        roadrunner_quic_cid_registry:new(),
        settings(),
        Peer,
        ~"client-1",
        ~"server-1",
        ~"client-2",
        false,
        roadrunner_quic_backlog:new(),
        #{busy_heap => ?CAP}
    ),
    Base = min_heap_size(Conn),
    _ = [Conn ! {quic_datagram, Peer, ~"nothing"} || _ <- lists:seq(1, 20 * ?MESSAGES)],
    {ok, _} = roadrunner_quic:sockname(Conn),
    ?assertEqual(Base, min_heap_size(Conn)),
    exit(Conn, kill),
    ok = roadrunner_quic_socket:close(Socket).

%% The handshake leaves garbage in the QUIC connection's process, which a client
%% that asks for little would have it keep.
new_http3_connection_settles(_Config) ->
    _ = erlang:trace(new_processes, true, ['receive']),
    with_connection(#{}, fun(_Conn, [Quic, _Http3]) ->
        receive
            {trace, Quic, 'receive', roadrunner_settle_heap} -> ok
        end,
        %% Whatever comes after is handled after it.
        {ok, _} = roadrunner_quic:sockname(Quic),
        0 = erlang:trace(new_processes, false, ['receive']),
        {garbage_collection_info, Info} = process_info(Quic, garbage_collection_info),
        ?assertEqual(0, proplists:get_value(old_heap_block_size, Info))
    end).

%% With the listener's `hibernate_after` both processes hibernate, busy ones
%% as well once they are idle, and wake for the next request.
idle_http3_connection_hibernates(_Config) ->
    Hibernated = fun(Processes) ->
        [process_info(P, current_function) || P <- Processes] =:=
            [{current_function, {erlang, hibernate, 3}} || _ <- Processes]
    end,
    with_connection(#{hibernate_after => 50}, fun(Conn, Processes) ->
        Base = min_heap_sizes(Processes),
        ok = until(fun() -> Hibernated(Processes) end),
        ok = until(fun() ->
            ok = burst(Conn),
            larger(min_heap_sizes(Processes), Base)
        end),
        ok = until(fun() ->
            Hibernated(Processes) andalso min_heap_sizes(Processes) =:= Base
        end),
        {200, _, _} = roadrunner_quic_test_h3:get(Conn, ~"/"),
        ok = until(fun() -> Hibernated(Processes) end),
        %% Someone who looks at them wakes them once, and gets an answer. To
        %% wake is no message more.
        [_Quic, Http3] = Processes,
        ?assertEqual(
            1,
            messages_counted(Http3, fun() ->
                _ = [sys:get_state(P) || P <- Processes],
                until(fun() -> Hibernated(Processes) end)
            end)
        )
    end).

%% =============================================================================
%% Helpers
%% =============================================================================

%% For a process that keeps enough to get more than the least.
heap() ->
    ?M:new(?CAP, {100, ?MOST}, keep).

%% Work that calls for the most heap, even if the period takes ten times as long.
work_hard() ->
    work(500 * ?WORK).

%% `N` reductions, no more than 4000 of which the emulator takes at a time.
work(N) ->
    lists:foreach(fun(_) -> true = erlang:bump_reductions(4000) end, lists:seq(1, N div 4000)).

%% `N` words of data, in a list the caller has to keep.
words(N) ->
    lists:seq(1, N div 2).

%% Two collections that find `Data` alive take it to the old heap.
old_garbage(Data) ->
    _ = [erlang:garbage_collect(self(), [{type, minor}]) || _ <- [1, 2, 3]],
    kept(Data).

fullsweep_after() ->
    {garbage_collection, Info} = process_info(self(), garbage_collection),
    proplists:get_value(fullsweep_after, Info).

old_heap_size() ->
    {garbage_collection_info, Info} = process_info(self(), garbage_collection_info),
    proplists:get_value(old_heap_size, Info).

%% Keeps `Data` alive up to here.
kept(Data) ->
    true = erlang:phash2(Data) >= 0,
    ok.

%% The heap size the emulator makes of `Words`.
rounded(Words) ->
    Self = self(),
    Pid = spawn_opt(fun() -> Self ! {self(), min_heap_size()} end, [{min_heap_size, Words}]),
    receive
        {Pid, Rounded} -> Rounded
    end.

min_heap_size() ->
    min_heap_size(self()).

min_heap_size(Pid) ->
    {min_heap_size, Words} = process_info(Pid, min_heap_size),
    Words.

%% The headers of an upload and ten pieces of its body, each behind a gap.
upload_with_gaps(Conn) ->
    Stream = roadrunner_quic_test_conn:open_bidi(Conn),
    Head = iolist_to_binary(
        roadrunner_quic_h3_frame:encode_headers(
            roadrunner_qpack:encode([
                {~":method", ~"POST"},
                {~":scheme", ~"https"},
                {~":authority", ~"localhost"},
                {~":path", ~"/"}
            ])
        )
    ),
    Pieces = [
        {stream, Stream, byte_size(Head) + 40 * N, binary:copy(~"x", 20), false}
     || N <- lists:seq(1, 10)
    ],
    ok = roadrunner_quic_test_conn:send_frames(Conn, [{stream, Stream, 0, Head, false} | Pieces]).

%% How many messages `Pid` counts while `Fun` runs.
messages_counted(Pid, Fun) ->
    MFA = {?M, count, 1},
    1 = erlang:trace_pattern(MFA, true, []),
    1 = erlang:trace(Pid, true, [call]),
    ok = Fun(),
    Delivered = erlang:trace_delivered(Pid),
    receive
        {trace_delivered, Pid, Delivered} -> ok
    end,
    1 = erlang:trace(Pid, false, [call]),
    1 = erlang:trace_pattern(MFA, false, []),
    calls(Pid, 0).

calls(Pid, N) ->
    receive
        {trace, Pid, call, _} -> calls(Pid, N + 1)
    after 0 -> N
    end.

min_heap_sizes(Pids) ->
    [min_heap_size(Pid) || Pid <- Pids].

larger(Sizes, Base) ->
    lists:all(fun({Size, Least}) -> Size > Least end, lists:zip(Sizes, Base)).

info(Item) ->
    {Item, Value} = process_info(self(), Item),
    Value.

%% The case's process has a heap of its own, so each runs in a new one.
in_process(SpawnOpts, Fun) ->
    {Pid, Ref} = spawn_opt(Fun, [monitor | SpawnOpts]),
    receive
        {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(normal, Reason)
    end.

counted(N, Counter) ->
    lists:foreach(fun(_) -> ok = ?M:count(Counter) end, lists:seq(1, N)).

%% One message at a time, so the process is busy with none counted since.
until_busy(Counter) ->
    until_busy(Counter, min_heap_size()).

until_busy(Counter, Base) ->
    ok = ?M:count(Counter),
    case min_heap_size() of
        Base -> until_busy(Counter, Base);
        _ -> ok
    end.

await_check() ->
    receive
        roadrunner_check_heap -> ok
    end.

%% At least the second of a period, by the clock the module reads.
period_passes() ->
    Ref = erlang:start_timer(1100, self(), period),
    receive
        {timeout, Ref, period} -> ok
    end.

until(Done) ->
    case Done() of
        true -> ok;
        false -> until(Done)
    end.

%% `Fun` with a client's connection to an HTTP/2 listener, which it returns, and
%% the server's process for it.
with_http2_connection(Opts, Fun) ->
    {ok, _} = roadrunner_listener:start_link(?MODULE, Opts#{
        port => 0, protocols => [http2], routes => roadrunner_hello_handler
    }),
    %% One of the case before may still be on its way out.
    Others = http2_connections(),
    {ok, Conn} = roadrunner_bench_client:open(
        {127, 0, 0, 1}, roadrunner_listener:port(?MODULE), h2c
    ),
    [Process] = http2_connections() -- Others,
    ok = roadrunner_bench_client:close(Fun(Conn, Process)),
    ok = roadrunner_listener:stop(?MODULE).

http2_connections() ->
    [
        Pid
     || Pid <- processes(),
        {roadrunner_conn_loop_http2, ?MODULE, _Peer} <- [proc_lib:get_label(Pid)]
    ].

%% `N` HTTP/2 requests at once, and their answers.
ask(N, Conn) ->
    {ok, Conn1} = roadrunner_bench_client:request_many(Conn, N),
    Conn1.

ask_until(Done, N, Conn) ->
    Conn1 = ask(N, Conn),
    case Done() of
        true -> Conn1;
        false -> ask_until(Done, N, Conn1)
    end.

%% `Fun` with a client's connection to an HTTP/3 listener, and the server's
%% two processes for it. One request does not make them busy.
with_connection(Opts, Fun) ->
    {ok, _} = roadrunner_listener:start_link(?MODULE, Opts#{
        port => 0,
        protocols => [http3],
        tls => roadrunner_test_certs:server_opts(),
        routes => roadrunner_hello_handler
    }),
    {ok, Conn} = roadrunner_quic_test_h3:connect(
        {127, 0, 0, 1}, roadrunner_listener:port(?MODULE)
    ),
    {200, _, _} = roadrunner_quic_test_h3:get(Conn, ~"/"),
    [{Http3, Quic}] = [
        {Pid, QuicPid}
     || Pid <- processes(),
        {roadrunner_conn_loop_http3, ?MODULE, QuicPid} <- [proc_lib:get_label(Pid)]
    ],
    _ = Fun(Conn, [Quic, Http3]),
    ok = roadrunner_quic_test_h3:close(Conn),
    ok = roadrunner_listener:stop(?MODULE).

%% 40 requests at once.
burst(Conn) ->
    Headers = [
        {~":method", ~"GET"},
        {~":scheme", ~"https"},
        {~":authority", ~"localhost"},
        {~":path", ~"/"}
    ],
    Streams = [
        Stream
     || _ <- lists:seq(1, 40),
        {ok, Stream} <- [roadrunner_quic_test_h3:open_request(Conn, Headers)]
    ],
    40 = length([
        ok
     || Stream <- Streams, {200, _, _} <- [roadrunner_quic_test_h3:collect(Conn, Stream)]
    ]),
    ok.

settings() ->
    Opts = roadrunner_test_certs:server_opts(),
    {cert, Cert} = lists:keyfind(cert, 1, Opts),
    {key, {KeyType, Key}} = lists:keyfind(key, 1, Opts),
    roadrunner_quic_conn_state:settings(
        [Cert],
        public_key:der_decode(KeyType, Key),
        ~"h3",
        roadrunner_quic_transport_params:new([{max_idle_timeout, 30000}]),
        roadrunner_secret:new(crypto:strong_rand_bytes(32)),
        roadrunner_secret:new(crypto:strong_rand_bytes(32)),
        on_receipt,
        infinity,
        infinity
    ).
