-module(roadrunner_busy_heap).
-moduledoc false.

%% A larger heap for the process of a connection while the connection is busy.
%%
%% Such a process keeps its state from one message to the next, some hundred
%% to some thousand words, and nearly all else it makes is garbage by then. The
%% emulator gives a heap little room beyond what is alive, so a process with a
%% lot to do collects about once a message. While it is busy it gets a
%% `min_heap_size` with more room, and its next collection takes the heap there
%% (`raise/2`).
%%
%% The room grows with the square root of both what is alive and the work the
%% process does in a second, in reductions. A collection copies the first, and
%% the garbage of the second fills the room and calls for the next one. Shared
%% out like this, the memory that all processes have together saves the most
%% work (Kirisame, Shenoy, Panchekha: Optimal Heap Limits for Reducing Browser
%% Memory Use, OOPSLA 2022). A process that is barely busy gets little, and as
%% a machine does only so much work a second, only so many processes get a lot,
%% whatever their clients want. A collection also has a price of its own, so
%% there is a least. And there is a most: messages that wait count as alive, so
%% in a server that falls behind every such heap would grow with its mailbox.
%%
%% Once the process is not busy, all that is taken back at once (`drop/1`): a
%% heap only shrinks at a collection, and a process with little to do may not
%% make any for as long as it lives.
%%
%% `count/1` and `check/1` find out how busy a process is: it is while it
%% handles ?MESSAGES messages within ?PERIOD ms, until a period in which it
%% handles fewer. The process calls `count/1` for every message, or `count/2`
%% for several it handles at once, and `check/1` when it gets the message
%% `roadrunner_check_heap`.
%%
%% A process that is not busy keeps the garbage of what it did at first, a TLS
%% handshake for instance, for as long as it does little. So one that calls
%% `settle_later/1` when that is over gets the message `roadrunner_settle_heap`
%% a period later, for which it calls `settle/1`.

-export([new/3, raise/2, drop/1]).
-export([counter/1, count/1, count/2, check/1]).
-export([settle_later/1, settle/1]).

-export_type([heap/0, counter/0]).

%% What memory costs against the work it saves: the more, the less room. At this
%% price a connection with up to about a hundred small requests a second holds
%% what it did on the heap of the emulator's choice.
-define(PRICE, 9).
%% A process with more than this part of its most alive is left to the
%% emulator: there is too little room to get for what a full sweep copies.
-define(MOST_ALIVE, 2).
-define(MESSAGES, 64).
-define(PERIOD, 1000).
%% With this many times the messages since its heap was sized, a process has it
%% sized again before the period is over: as much more work is twice the room.
-define(MORE, 4).

%% The `min_heap_size` of a process that is not busy, the least and the most it
%% gets while it is, and its policy meanwhile.
-opaque heap() :: {non_neg_integer(), pos_integer(), pos_integer(), policy()}.

%% `sweep` is for a process under the emulator's generational policy. That one
%% spares a collection some copying, at the price of an old heap about as large
%% as the young one, with garbage in it. With a lot of room collections are
%% rare, and full sweeps do without. `keep` leaves the policy as it is, for a
%% process whose options the user sets.
-type policy() :: keep | sweep.

%% What the process has counted, in an `atomics` array rather than in its state:
%% a count for each message would copy the state each time, garbage on a heap
%% that has no room for it as long as the process is not busy.
-opaque counter() :: {heap(), atomics:atomics_ref()} | undefined.

%% The messages of this period after which there is something to do, and how
%% many are missing, below zero until then. Together they say how many it was.
-define(GOAL, 1).
-define(MISSING, 2).
%% When the period began, by the monotonic clock in milliseconds, and the
%% reductions the process had done by then.
-define(SINCE, 3).
-define(DONE, 4).
%% 1 while the process is busy.
-define(BUSY, 5).

%% For the calling process, with `Least` to `Most` words while it is busy, but no
%% more than `Cap`, the `max` of the listener's `handler_spawn.heap_floor`.
%% `undefined` where that is off, and where the process has a `max_heap_size`,
%% which a larger heap could take it over.
-doc false.
-spec new(pos_integer() | undefined, {pos_integer(), pos_integer()}, policy()) ->
    heap() | undefined.
new(undefined, _Sizes, _Policy) ->
    undefined;
new(Cap, {Least, Most0}, Policy) ->
    Most = min(Cap, Most0),
    {min_heap_size, Base} = erlang:process_info(self(), min_heap_size),
    case erlang:process_info(self(), max_heap_size) of
        {max_heap_size, #{size := 0}} when Most > Base -> {Base, min(Least, Most), Most, Policy};
        {max_heap_size, _} -> undefined
    end.

%% Take the heap to what the calling process needs for `Reductions` in a period,
%% at its next collection. It collects first, as only a full collection tells
%% what is alive: under the generational policy what the last one kept is the
%% young part of it, and the old heap holds garbage as well.
-doc false.
-spec raise(heap(), non_neg_integer()) -> ok.
raise({Base, Least, Most, Policy} = Heap, Reductions) ->
    true = erlang:garbage_collect(),
    {garbage_collection_info, Info} = erlang:process_info(self(), garbage_collection_info),
    {recent_size, Alive} = lists:keyfind(recent_size, 1, Info),
    case ?MOST_ALIVE * Alive =< Most of
        true ->
            Room = trunc(math:sqrt(Alive * Reductions / ?PRICE)),
            Size = min(Most, max(Least, Alive + Room)),
            _ = erlang:process_flag(min_heap_size, max(Base, Size)),
            full_sweeps(Policy, 0);
        false ->
            leave_to_emulator(Heap)
    end.

%% Take it back, at once. A collection that finds a quarter to three quarters
%% of the heap alive leaves it at its size; the one after it does not.
-doc false.
-spec drop(heap()) -> ok.
drop(Heap) ->
    ok = leave_to_emulator(Heap),
    true = erlang:garbage_collect(),
    true = erlang:garbage_collect(),
    ok.

-spec leave_to_emulator(heap()) -> ok.
leave_to_emulator({Base, _Least, _Most, Policy}) ->
    _ = erlang:process_flag(min_heap_size, Base),
    {fullsweep_after, Default} = erlang:system_info(fullsweep_after),
    full_sweeps(Policy, Default).

-spec full_sweeps(policy(), non_neg_integer()) -> ok.
full_sweeps(sweep, After) ->
    _ = erlang:process_flag(fullsweep_after, After),
    ok;
full_sweeps(keep, _After) ->
    ok.

-doc false.
-spec counter(heap() | undefined) -> counter().
counter(undefined) ->
    undefined;
counter(Heap) ->
    Counts = atomics:new(5, []),
    ok = start_over(Counts),
    {Heap, Counts}.

%% One more message handled.
-doc false.
-spec count(counter()) -> ok.
count(Counter) ->
    count(1, Counter).

%% `Messages` more, handled at once.
-doc false.
-spec count(pos_integer(), counter()) -> ok.
count(Messages, {Heap, Counts}) ->
    case atomics:add_get(Counts, ?MISSING, Messages) of
        Missing when Missing < 0 -> ok;
        _ -> goal_reached(Heap, Counts, atomics:get(Counts, ?BUSY))
    end;
count(_Messages, undefined) ->
    ok.

%% As many messages as make a process busy, or as may call for more room.
-spec goal_reached(heap(), atomics:atomics_ref(), integer()) -> ok.
goal_reached(Heap, Counts, 0) ->
    case elapsed(Counts) < ?PERIOD of
        true -> busy(Heap, Counts);
        false -> start_over(Counts)
    end;
goal_reached(Heap, Counts, 1) ->
    ok = raise(Heap, work(Counts)),
    Handled = handled(Counts),
    set_goal(Counts, ?MORE * Handled, Handled).

%% The end of a period while busy.
-doc false.
-spec check(counter()) -> ok.
check({Heap, Counts}) ->
    case handled(Counts) >= ?MESSAGES of
        true ->
            busy(Heap, Counts);
        false ->
            ok = drop(Heap),
            start_over(Counts)
    end.

-doc false.
-spec settle_later(counter()) -> ok.
settle_later(undefined) ->
    ok;
settle_later({_Heap, _Counts}) ->
    _ = erlang:send_after(?PERIOD, self(), roadrunner_settle_heap),
    ok.

%% A process that is busy by then collects anyway.
-doc false.
-spec settle(counter()) -> ok.
settle({Heap, Counts}) ->
    case atomics:get(Counts, ?BUSY) of
        0 -> drop(Heap);
        1 -> ok
    end.

%% The first period while busy, or one more.
-spec busy(heap(), atomics:atomics_ref()) -> ok.
busy(Heap, Counts) ->
    ok = raise(Heap, work(Counts)),
    _ = erlang:send_after(?PERIOD, self(), roadrunner_check_heap),
    ok = atomics:put(Counts, ?BUSY, 1),
    new_period(Counts, ?MORE * handled(Counts)).

%% Count from now on, as a process that is not busy.
-spec start_over(atomics:atomics_ref()) -> ok.
start_over(Counts) ->
    ok = atomics:put(Counts, ?BUSY, 0),
    new_period(Counts, ?MESSAGES).

-spec new_period(atomics:atomics_ref(), pos_integer()) -> ok.
new_period(Counts, Goal) ->
    ok = atomics:put(Counts, ?SINCE, erlang:monotonic_time(millisecond)),
    ok = atomics:put(Counts, ?DONE, reductions()),
    set_goal(Counts, Goal, 0).

-spec set_goal(atomics:atomics_ref(), pos_integer(), non_neg_integer()) -> ok.
set_goal(Counts, Goal, Handled) ->
    ok = atomics:put(Counts, ?GOAL, Goal),
    atomics:put(Counts, ?MISSING, Handled - Goal).

%% The messages handled in this period so far.
-spec handled(atomics:atomics_ref()) -> non_neg_integer().
handled(Counts) ->
    atomics:get(Counts, ?GOAL) + atomics:get(Counts, ?MISSING).

%% The work of a period, going by this one so far. When that is short it says
%% little about the rest, so no more than ?MORE times what was done.
-spec work(atomics:atomics_ref()) -> non_neg_integer().
work(Counts) ->
    Done = reductions() - atomics:get(Counts, ?DONE),
    min(?MORE * Done, Done * ?PERIOD div max(1, elapsed(Counts))).

-spec elapsed(atomics:atomics_ref()) -> integer().
elapsed(Counts) ->
    erlang:monotonic_time(millisecond) - atomics:get(Counts, ?SINCE).

-spec reductions() -> non_neg_integer().
reductions() ->
    {reductions, Reductions} = erlang:process_info(self(), reductions),
    Reductions.
