-module(roadrunner_quic_backlog).
-moduledoc false.

%% The datagrams that wait for the process of a QUIC connection, and how many
%% may.
%%
%% The listener hands every datagram on to its connection's process, which may
%% be behind. Flow control only holds a client to what it may have sent on its
%% streams, so what waits has a limit of its own here. A datagram past it is
%% dropped. To the client that is a lost packet like any other: it sends again
%% what has to arrive, and slows down (RFC 9002 §7).
%%
%% A connection's backlog is a count of bytes in an atomic, which the listener
%% finds next to the connection in the routing table. It adds a datagram as it
%% hands it on (`admit/4`), and the connection takes it off as it comes out of
%% its mailbox (`taken/2`), whatever becomes of it then.
%%
%% One connection may have twice its flow-control window waiting (`crowd/1`).
%% A client has no more than one window of stream data on its way, and all of
%% that fits, in packets of 1200 bytes and with what each of them takes
%% besides.
%%
%% The connections of a listener together have a limit too, counted over those
%% with more than ?FREE each (the crowd): the listener's share of ?TOGETHER,
%% which is for all listeners of the pool. It is ?MOST_SHARE at most, what
%% each of eight gets, and at least what one connection may have. When it is
%% full, the crowd gets no more. Any connection may have ?FREE, whatever the others have: one in
%% its handshake, or one that keeps up, never meets a limit. The count is the
%% listener's own, from what it saw as it handed datagrams on, so a connection
%% that ends has nothing to give back. It is too high once connections catch
%% up, and made anew when it seems full.

-export([new/0, crowd/2, admit/4, taken/2]).

-export_type([t/0, crowd/0]).

%% What a waiting datagram takes besides its bytes, on a 64-bit system: the
%% message with the client's address, and the binary's own header.
-define(OVERHEAD, 424).
-define(FREE, 32768).
-define(TOGETHER, 134217728).
-define(MOST_SHARE, 16777216).
%% The milliseconds between two counts of a crowd that stays full. It has
%% ?MOST_SHARE div ?FREE connections at most.
-define(RECOUNT, 10).

-record(crowd, {
    %% The most a single connection may have waiting. It has ?FREE however low
    %% this is.
    most :: non_neg_integer(),
    %% The most the crowd may have waiting.
    share :: pos_integer(),
    %% The connections with more than ?FREE waiting, with the most the listener
    %% saw of each since it last counted them, and the sum of that.
    members = #{} :: #{pid() => {t(), pos_integer()}},
    waiting = 0 :: non_neg_integer(),
    counted_at :: integer()
}).

-opaque t() :: atomics:atomics_ref().

-opaque crowd() :: #crowd{}.

%% The backlog of a new connection.
-doc false.
-spec new() -> t().
new() ->
    atomics:new(1, []).

%% The crowd of a new listener, whose connections have a flow-control window of
%% `Window` bytes, one of `Listeners` in its pool.
-doc false.
-spec crowd(non_neg_integer(), pos_integer()) -> crowd().
crowd(Window, Listeners) ->
    Most = 2 * Window,
    #crowd{
        most = Most,
        share = max(Most, min(?MOST_SHARE, ?TOGETHER div Listeners)),
        counted_at = erlang:monotonic_time(millisecond) - ?RECOUNT
    }.

%% Whether a datagram of `Size` bytes may wait for the connection `Pid`: it may
%% (`ok`, with the crowd if that changed) and counts from now on, so it has to
%% be handed on, or there is too much already (`full`).
-doc false.
-spec admit(non_neg_integer(), pid(), t(), crowd()) -> ok | {ok | full, crowd()}.
admit(Size, Pid, Backlog, Crowd) ->
    case add(Size, Pid, Backlog, Crowd) of
        full -> admit_full(Size, Pid, Backlog, Crowd);
        Admitted -> Admitted
    end.

%% A datagram of `Size` bytes waits no more.
-doc false.
-spec taken(non_neg_integer(), t()) -> ok.
taken(Size, Backlog) ->
    atomics:sub(Backlog, 1, Size + ?OVERHEAD).

-spec add(non_neg_integer(), pid(), t(), crowd()) -> ok | {ok, crowd()} | full.
add(Size, Pid, Backlog, Crowd) ->
    case atomics:add_get(Backlog, 1, Size + ?OVERHEAD) of
        Waiting when Waiting =< ?FREE ->
            ok;
        Waiting ->
            case join(Pid, Backlog, Waiting, Crowd) of
                full ->
                    ok = taken(Size, Backlog),
                    full;
                Joined ->
                    Joined
            end
    end.

%% Whether the connection may have `Waiting` bytes, more than ?FREE.
-spec join(pid(), t(), pos_integer(), crowd()) -> ok | {ok, crowd()} | full.
join(_Pid, _Backlog, Waiting, #crowd{most = Most}) when Waiting > Most ->
    full;
join(Pid, Backlog, Waiting, Crowd) ->
    #crowd{members = Members, waiting = Together, share = Share} = Crowd,
    case Together + Waiting - seen(Pid, Members) of
        Together1 when Together1 =< Together ->
            ok;
        Together1 when Together1 =< Share ->
            Members1 = Members#{Pid => {Backlog, Waiting}},
            {ok, Crowd#crowd{members = Members1, waiting = Together1}};
        _ ->
            full
    end.

-spec seen(pid(), #{pid() => {t(), pos_integer()}}) -> non_neg_integer().
seen(Pid, Members) ->
    case Members of
        #{Pid := {_Backlog, Waiting}} -> Waiting;
        #{} -> 0
    end.

%% There seems to be too much. There may be less by now, so the crowd is
%% counted again, but not for every datagram that comes while it stays full.
-spec admit_full(non_neg_integer(), pid(), t(), crowd()) -> {ok | full, crowd()}.
admit_full(Size, Pid, Backlog, #crowd{counted_at = CountedAt} = Crowd) ->
    case erlang:monotonic_time(millisecond) of
        Now when Now - CountedAt < ?RECOUNT ->
            {full, Crowd};
        Now ->
            Crowd1 = count_again(Now, Crowd),
            case add(Size, Pid, Backlog, Crowd1) of
                {ok, _Crowd2} = Admitted -> Admitted;
                OkOrFull -> {OkOrFull, Crowd1}
            end
    end.

-spec count_again(integer(), crowd()) -> crowd().
count_again(Now, #crowd{members = Members} = Crowd) ->
    Still = maps:filtermap(
        fun(Pid, {Backlog, _Seen}) ->
            case atomics:get(Backlog, 1) of
                Waiting when Waiting > ?FREE ->
                    is_process_alive(Pid) andalso {true, {Backlog, Waiting}};
                _ ->
                    false
            end
        end,
        Members
    ),
    Crowd#crowd{
        members = Still,
        waiting = lists:sum([Waiting || _Pid := {_Backlog, Waiting} <- Still]),
        counted_at = Now
    }.
