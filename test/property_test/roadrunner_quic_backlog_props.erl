-module(roadrunner_quic_backlog_props).
-moduledoc """
Property-based tests for `roadrunner_quic_backlog`.

Datagrams of random sizes come for a few connections, are taken from their
mailboxes in part, and connections end. Whatever the order: a connection's
count is what was let in and not taken yet, no connection has more than its
limit, those far behind have no more than the total together, and a datagram
that leaves its connection within the part that is always free is let in.
""".

-compile(export_all).
-compile(nowarn_export_all).

-include_lib("common_test/include/ct_property_test.hrl").

-define(M, roadrunner_quic_backlog).

%% The limits, as the module has them.
-define(WINDOW, 1048576).
-define(OVERHEAD, 424).
-define(FREE, 32768).
-define(TOGETHER, 16777216).

-define(CONNS, 12).

conn() ->
    integer(1, ?CONNS).

size() ->
    oneof([integer(0, 100), 1200, integer(100, 1500), 65527]).

op() ->
    frequency([
        {6, {come, conn(), size(), oneof([1, 10, 400, 3000])}},
        {3, {take, conn(), oneof([1, 10, 1000, all])}},
        {1, {finish, conn()}}
    ]).

prop_limits() ->
    ?FORALL(
        Ops,
        non_empty(list(op())),
        begin
            Conns = #{N => {pid(), ?M:new(), []} || N <- lists:seq(1, ?CONNS)},
            {Result, Left} = run(Ops, ?M:crowd(?WINDOW, 1), Conns),
            _ = [exit(Pid, kill) || {Pid, _, _} <- maps:values(Left)],
            Result
        end
    ).

pid() ->
    spawn(fun() ->
        receive
            stop -> ok
        end
    end).

run([], _Crowd, Conns) ->
    {true, Conns};
run([{come, N, Size, Times} | Ops], Crowd, Conns) ->
    #{N := Conn} = Conns,
    case come(Times, Size, Crowd, Conn) of
        {ok, Crowd1, Conn1} ->
            Conns1 = Conns#{N := Conn1},
            case holds(Conns1) of
                true -> run(Ops, Crowd1, Conns1);
                false -> {false, Conns1}
            end;
        false ->
            {false, Conns}
    end;
run([{take, N, Count} | Ops], Crowd, Conns) ->
    #{N := {Pid, Backlog, Waiting}} = Conns,
    {Taken, Left} =
        case Count of
            all -> {Waiting, []};
            _ -> lists:split(min(Count, length(Waiting)), Waiting)
        end,
    ok = lists:foreach(fun(Size) -> ok = ?M:taken(Size, Backlog) end, Taken),
    run(Ops, Crowd, Conns#{N := {Pid, Backlog, Left}});
run([{finish, N} | Ops], Crowd, Conns) ->
    #{N := {Pid, _, _}} = Conns,
    Mon = monitor(process, Pid),
    Pid ! stop,
    receive
        {'DOWN', Mon, process, Pid, _Reason} -> ok
    end,
    run(Ops, Crowd, Conns#{N := {pid(), ?M:new(), []}}).

come(0, _Size, Crowd, Conn) ->
    {ok, Crowd, Conn};
come(Times, Size, Crowd, {Pid, Backlog, Waiting}) ->
    Before = atomics:get(Backlog, 1),
    case ?M:admit(Size, Pid, Backlog, Crowd) of
        ok -> come(Times - 1, Size, Crowd, {Pid, Backlog, [Size | Waiting]});
        {ok, Crowd1} -> come(Times - 1, Size, Crowd1, {Pid, Backlog, [Size | Waiting]});
        {full, _Crowd1} when Before + Size + ?OVERHEAD =< ?FREE -> false;
        {full, Crowd1} -> come(Times - 1, Size, Crowd1, {Pid, Backlog, Waiting})
    end.

holds(Conns) ->
    Counts = [
        {atomics:get(Backlog, 1), lists:sum(Waiting) + length(Waiting) * ?OVERHEAD}
     || {_Pid, Backlog, Waiting} <- maps:values(Conns)
    ],
    lists:all(fun({Count, Waiting}) -> Count =:= Waiting end, Counts) andalso
        lists:all(fun({Count, _}) -> Count =< 2 * ?WINDOW end, Counts) andalso
        lists:sum([Count || {Count, _} <- Counts, Count > ?FREE]) =< ?TOGETHER.
