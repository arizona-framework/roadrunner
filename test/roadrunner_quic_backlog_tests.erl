-module(roadrunner_quic_backlog_tests).

-include_lib("eunit/include/eunit.hrl").

-define(M, roadrunner_quic_backlog).

%% The limits, as the module has them.
-define(WINDOW, 1048576).
-define(OVERHEAD, 424).
-define(FREE, 32768).
-define(TOGETHER, 16777216).

%% A connection that takes each datagram before the next one comes meets no
%% limit, however many there are.
keeping_up_is_never_too_much_test() ->
    Backlog = ?M:new(),
    Crowd = ?M:crowd(?WINDOW, 1),
    lists:foreach(
        fun(_N) ->
            ?assertEqual(ok, ?M:admit(1200, self(), Backlog, Crowd)),
            ok = ?M:taken(1200, Backlog)
        end,
        lists:seq(1, 10000)
    ),
    ?assertEqual(0, waiting(Backlog)).

%% A window of stream data in packets of 1200 bytes fits, and twice as much
%% does not. The same goes for any size, with what a datagram takes besides
%% its bytes.
one_connection_is_limited_by_its_window_test() ->
    lists:foreach(
        fun(Size) ->
            Backlog = ?M:new(),
            {Count, _Crowd} = fill(Size, self(), Backlog, ?M:crowd(?WINDOW, 1)),
            ?assert(Size < 1200 orelse Count * Size >= ?WINDOW),
            ?assertEqual(Count * (Size + ?OVERHEAD), waiting(Backlog)),
            ?assert(waiting(Backlog) =< 2 * ?WINDOW),
            ?assert(waiting(Backlog) + Size + ?OVERHEAD > 2 * ?WINDOW)
        end,
        [0, 21, 1200, 1452, 65527]
    ).

%% A window too small to say anything still leaves each connection the part
%% that is always free.
a_small_window_leaves_the_free_part_test() ->
    Backlog = ?M:new(),
    {_Count, _Crowd} = fill(100, self(), Backlog, ?M:crowd(0, 1)),
    ?assert(waiting(Backlog) =< ?FREE),
    ?assert(waiting(Backlog) + 100 + ?OVERHEAD > ?FREE).

%% What is dropped does not count, and each datagram taken makes room for
%% another of its size.
a_taken_datagram_makes_room_test() ->
    Backlog = ?M:new(),
    {_Count, Crowd} = fill(1200, self(), Backlog, ?M:crowd(?WINDOW, 1)),
    Full = waiting(Backlog),
    ?assertMatch({full, _}, ?M:admit(1200, self(), Backlog, Crowd)),
    ?assertEqual(Full, waiting(Backlog)),
    ok = ?M:taken(1200, Backlog),
    ?assertEqual(ok, ?M:admit(1200, self(), Backlog, Crowd)),
    ?assertEqual(Full, waiting(Backlog)).

%% Connections that are all behind share a total, and each of them has the
%% free part besides, those that come once the total is reached too.
connections_together_are_limited_test() ->
    Backlogs = [{Pid, ?M:new()} || Pid <- pids(40)],
    Crowd = fill_all(1200, Backlogs, ?M:crowd(?WINDOW, 1)),
    ?assert(waiting_past_free(Backlogs) =< ?TOGETHER),
    ?assert(waiting_past_free(Backlogs) > ?TOGETHER - 2 * ?WINDOW),
    Least = ?FREE - 1200 - ?OVERHEAD,
    ?assert(lists:all(fun({_Pid, Backlog}) -> waiting(Backlog) > Least end, Backlogs)),
    %% One in its handshake is let in as if nothing waited.
    New = ?M:new(),
    ?assertEqual(ok, ?M:admit(1200, self(), New, Crowd)),
    ok = stop(Backlogs).

%% However often the connections of a full crowd ask, and however often it is
%% counted again meanwhile, no more is let in.
a_full_crowd_stays_within_its_total_test() ->
    Backlogs = [{Pid, ?M:new()} || Pid <- pids(20)],
    %% Every one gets some 800 KB, less than it may have alone.
    Crowd = fill_round(1200, Backlogs, ?M:crowd(?WINDOW, 1)),
    Until = erlang:monotonic_time(millisecond) + 100,
    ok = keep_asking(Until, Backlogs, Crowd),
    ?assert(waiting_past_free(Backlogs) =< ?TOGETHER),
    ok = stop(Backlogs).

%% Room that connections of a full crowd make, by catching up or by ending, is
%% there for the others.
room_in_a_full_crowd_is_found_test() ->
    [{Pid1, Backlog1}, {Pid2, _} | _] = Backlogs = [{Pid, ?M:new()} || Pid <- pids(9)],
    Crowd0 = fill_all(1200, Backlogs, ?M:crowd(?WINDOW, 1)),
    {Pid9, Backlog9} = lists:last(Backlogs),
    ?assert(waiting(Backlog9) =< ?FREE),
    %% The first one catches up.
    ok = ?M:taken(waiting(Backlog1) - ?OVERHEAD, Backlog1),
    ?assertEqual(0, waiting(Backlog1)),
    Crowd1 = until_admitted(Pid9, Backlog9, Crowd0),
    {_Count, Crowd2} = fill(1200, Pid9, Backlog9, Crowd1),
    ?assert(waiting(Backlog9) > ?WINDOW),
    ?assertMatch({full, _}, ?M:admit(?FREE, Pid1, Backlog1, Crowd2)),
    %% The second one ends with all it had waiting.
    ok = stop([{Pid2, none}]),
    _Crowd = until_admitted(?FREE, Pid1, Backlog1, Crowd2),
    ?assert(waiting(Backlog1) > ?FREE),
    ok = stop(Backlogs).

%% The listeners of a pool share the limit, but each keeps room for a
%% connection and gets no more than one of eight.
more_listeners_have_smaller_shares_test() ->
    lists:foreach(
        fun({Listeners, Share}) ->
            Backlogs = [{Pid, ?M:new()} || Pid <- pids(12)],
            _Crowd = fill_all(1200, Backlogs, ?M:crowd(?WINDOW, Listeners)),
            Waiting = waiting_past_free(Backlogs),
            ?assert(Waiting =< Share),
            ?assert(Waiting > Share - 2 * ?WINDOW),
            ok = stop(Backlogs)
        end,
        [
            {1, 16777216},
            {8, 16777216},
            {12, 11184810},
            {16, 8388608},
            {32, 4194304},
            {64, 2097152},
            {1024, 2097152}
        ]
    ).

%% =============================================================================
%% Helpers
%% =============================================================================

waiting(Backlog) ->
    atomics:get(Backlog, 1).

waiting_past_free(Backlogs) ->
    lists:sum([waiting(Backlog) || {_Pid, Backlog} <- Backlogs, waiting(Backlog) > ?FREE]).

%% Admits datagrams of `Size` bytes until one is too much, and says how many.
fill(Size, Pid, Backlog, Crowd) ->
    fill(Size, Pid, Backlog, Crowd, 0).

fill(Size, Pid, Backlog, Crowd, Count) ->
    case ?M:admit(Size, Pid, Backlog, Crowd) of
        ok -> fill(Size, Pid, Backlog, Crowd, Count + 1);
        {ok, Crowd1} -> fill(Size, Pid, Backlog, Crowd1, Count + 1);
        {full, Crowd1} -> {Count, Crowd1}
    end.

%% Fills one connection after the other.
fill_all(Size, Backlogs, Crowd) ->
    lists:foldl(
        fun({Pid, Backlog}, Crowd0) ->
            {_Count, Crowd1} = fill(Size, Pid, Backlog, Crowd0),
            Crowd1
        end,
        Crowd,
        Backlogs
    ).

%% Fills them all together, a datagram each in turn.
fill_round(Size, Backlogs, Crowd) ->
    case lists:foldl(ask(Size), {full, Crowd}, Backlogs) of
        {full, Crowd1} -> Crowd1;
        {ok, Crowd1} -> fill_round(Size, Backlogs, Crowd1)
    end.

%% Asks for one datagram more, and says if any was let in.
ask(Size) ->
    fun({Pid, Backlog}, {Any, Crowd}) ->
        case ?M:admit(Size, Pid, Backlog, Crowd) of
            ok -> {ok, Crowd};
            {ok, Crowd1} -> {ok, Crowd1};
            {full, Crowd1} -> {Any, Crowd1}
        end
    end.

keep_asking(Until, Backlogs, Crowd) ->
    {_Any, Crowd1} = lists:foldl(ask(1200), {full, Crowd}, Backlogs),
    case erlang:monotonic_time(millisecond) < Until of
        true -> keep_asking(Until, Backlogs, Crowd1);
        false -> ok
    end.

%% A full crowd is counted again every few milliseconds at most, so room in it
%% is found soon but not at once. The time limit of the test ends this loop if
%% it never is.
until_admitted(Pid, Backlog, Crowd) ->
    until_admitted(1200, Pid, Backlog, Crowd).

until_admitted(Size, Pid, Backlog, Crowd) ->
    case ?M:admit(Size, Pid, Backlog, Crowd) of
        {ok, Crowd1} -> Crowd1;
        {full, Crowd1} -> until_admitted(Size, Pid, Backlog, Crowd1)
    end.

pids(Count) ->
    [
        spawn(fun() ->
            receive
                stop -> ok
            end
        end)
     || _ <- lists:seq(1, Count)
    ].

stop(Backlogs) ->
    lists:foreach(
        fun({Pid, _Backlog}) ->
            Mon = monitor(process, Pid),
            Pid ! stop,
            receive
                {'DOWN', Mon, process, Pid, _Reason} -> ok
            end
        end,
        Backlogs
    ).
