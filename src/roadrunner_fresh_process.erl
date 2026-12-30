-module(roadrunner_fresh_process).
-moduledoc false.

-include("roadrunner_proto_opts.hrl").
-include("roadrunner_crash.hrl").

%% An HTTP/1.1 connection goes on in a new process before a handler that waits for
%% messages.
%%
%% HTTP/2 and HTTP/3 run each request in a process of its own. The requests of an HTTP/1.1
%% connection run in its process, one after the other, and `roadrunner_leftovers` clears
%% the dictionary and the mailbox between them. A handler that waits for messages gets a
%% process of its own here too: the old one hands the connection over and ends, and its
%% links, monitors, timers, names, flags and tables end with it.
%%
%% Which requests get one, `roadrunner_conn_loop:route/4` decides.
%%
%% The old process, in this order (`hand_over/5`):
%%
%% - starts the new one, which watches it and waits;
%% - gives it the socket, and takes what the socket has sent until then;
%% - gives it its row in the drain table: by that row the listener tells a connection of a
%%   drain, and gives back the place of one that died;
%% - tells it to go on, with what it took from the socket, and ends.
%%
%% The new one goes on once the old one is gone, so a name or a table that had is free
%% again. If it is gone without a word, it was killed, and the new one ends too: at any
%% time the connection is one process, and one row holds its place.
%%
%% ## A drain meanwhile
%%
%% The listener reads the drain table once and tells who is in it. It can meet the old
%% process, the new one, both, or, reading while the row changes hands, none, and what it
%% tells the old one can come too late. So it counts in the table as it begins and as it
%% is done (`telling/2`, `told/1`): an odd number says it is on it. The old process reads
%% the number before it hands its row over, the new one after the old one is gone, and
%% both wait while it is odd. The same number says that nothing came between. With
%% another one the new process sees to it that it has that drain, once, whoever of the
%% two was told. Of two drains in that short time it may have the last one only.

-export([go_on/6]).
-export([telling/2, told/1]).

%% The new process, started by name.
-export([take_over/6]).

%% A point where a test can stop one of the processes (`roadrunner_route_pause`).
-ifdef(COMMON_TEST).
-define(PAUSE(Point), roadrunner_route_pause:here(Point)).
-else.
-define(PAUSE(Point), ok).
-endif.

%% The key of the row in the drain table that counts the listener's drains.
-define(NOTICE, drain_notice).

%% The last drain the listener told its connections: `none` so far, or `gone` with the
%% listener and its table.
-type notice() :: none | {Number :: pos_integer(), Deadline :: integer()} | gone.

%% What the socket had sent the old process when it changed hands: the bytes, and whether
%% it is still `armed`, went `passive` after them, or was `closed`.
-type read_ahead() :: {iodata(), armed | passive | closed}.

%% Go on with the connection of the calling process in a new one, which runs `GoOn` with
%% the bytes that the socket had sent by then. The calling process ends, unless the node
%% has no process to spare. `Active` is how the connection reads its socket, `once` for
%% one that is passive by now.
-spec go_on(
    roadrunner_transport:socket(),
    roadrunner_listener:active(),
    [proc_lib:start_spawn_option()],
    roadrunner_leftovers:handed_on(),
    roadrunner_conn:proto_opts(),
    fun((binary()) -> no_return())
) -> no_process | no_return().
go_on(Socket, Active, SpawnOpts, HandedOn, ProtoOpts, GoOn) ->
    Table = drain_table(ProtoOpts),
    Notice = notice(Table),
    Args = [self(), Socket, Active, HandedOn, Table, GoOn],
    try
        ok = ?PAUSE(starting),
        proc_lib:spawn_opt(?MODULE, take_over, Args, SpawnOpts)
    of
        New -> hand_over(New, Socket, Active, {Table, ProtoOpts#proto_opts.slot_cell}, Notice)
    catch
        error:system_limit -> no_process
    end.

-spec hand_over(
    pid(),
    roadrunner_transport:socket(),
    roadrunner_listener:active(),
    {ets:table() | undefined, roadrunner_conn:slot_cell()},
    notice()
) -> no_return().
hand_over(New, Socket, Active, Registered, Notice) ->
    ok = ?PAUSE(started),
    Given = roadrunner_transport:give_away(Socket, New),
    Ahead = read_ahead(Active, Given, Socket),
    ok = ?PAUSE(socket_handed_over),
    ok = hand_over_row(Registered, New),
    New ! {?MODULE, self(), Ahead, Notice, heard()},
    ok = ?PAUSE(told),
    exit(normal).

%% The new process.
-spec take_over(
    pid(),
    roadrunner_transport:socket(),
    roadrunner_listener:active(),
    roadrunner_leftovers:handed_on(),
    ets:table() | undefined,
    fun((binary()) -> no_return())
) -> no_return().
take_over(Old, Socket, Active, HandedOn, Table, GoOn) ->
    Down = monitor(process, Old),
    ok = roadrunner_leftovers:take_over(HandedOn),
    %% The connection's state holds a request, which a crash must not print.
    try
        receive
            {?MODULE, Old, {Bytes, Reads}, Notice, Heard} ->
                receive
                    {'DOWN', Down, process, Old, _Normal} -> ok
                end,
                ok = hear(Notice, Heard, Table),
                ok = read_on(Reads, Active, Socket),
                GoOn(iolist_to_binary(Bytes));
            {'DOWN', Down, process, Old, _Killed} ->
                exit(normal)
        end
    catch
        Class:Reason:Stack when ?IS_CRASH(Class, Reason) ->
            roadrunner_redact:crash(Class, Reason, Stack)
    end.

%% --- the socket ---

%% What an armed socket sent before it changed hands, in order: all of it is here by now,
%% and what comes from now on goes to the new process. A passive one sends nothing. One
%% that has ended could not be given away. The handler of a client that has left still
%% runs, as it would have in the old process, and the connection finds the end behind it.
-spec read_ahead(
    roadrunner_listener:active(), ok | {error, term()}, roadrunner_transport:socket()
) -> read_ahead().
read_ahead(once, _Given, _Socket) ->
    {~"", armed};
read_ahead(_N, Given, Socket) ->
    {Data, _Closed, _Error} = roadrunner_transport:messages(Socket),
    Passive = roadrunner_transport:passive_message(Socket),
    Sock = roadrunner_transport:message_socket(Socket),
    case Given of
        ok -> read_ahead(Data, Passive, Sock, [], armed);
        {error, _} -> read_ahead(Data, Passive, Sock, [], closed)
    end.

-spec read_ahead(atom(), atom(), term(), iodata(), armed | passive | closed) -> read_ahead().
read_ahead(Data, Passive, Sock, Taken, Reads) ->
    receive
        {Data, Sock, Bytes} -> read_ahead(Data, Passive, Sock, [Taken | Bytes], Reads);
        {Passive, Sock} -> read_ahead(Data, Passive, Sock, Taken, passive)
    after 0 ->
        {Taken, Reads}
    end.

-spec read_on(
    armed | passive | closed, roadrunner_listener:active(), roadrunner_transport:socket()
) ->
    ok.
read_on(armed, _Active, _Socket) ->
    ok;
read_on(passive, N, Socket) ->
    case roadrunner_transport:setopts(Socket, [{active, N}]) of
        ok -> ok;
        {error, _} -> read_on(closed, N, Socket)
    end;
read_on(closed, _N, Socket) ->
    {_Data, Closed, _Error} = roadrunner_transport:messages(Socket),
    self() ! {Closed, roadrunner_transport:message_socket(Socket)},
    ok.

%% --- the row in the drain table ---

%% A listener with `graceful_drain => false` has its connections in no table.
-spec drain_table(roadrunner_conn:proto_opts()) -> ets:table() | undefined.
drain_table(#proto_opts{graceful_drain = false}) -> undefined;
drain_table(#proto_opts{drain_table = Table}) -> Table.

%% Both rows change in one step, so the place of the connection, which the listener gives
%% back for the row of a process that died, is held by one of them at any time. A table
%% that is gone went with the listener.
-spec hand_over_row({ets:table() | undefined, roadrunner_conn:slot_cell()}, pid()) -> ok.
hand_over_row({undefined, _Cell}, _New) ->
    ok;
hand_over_row({Table, Cell}, New) ->
    try
        true = ets:insert(Table, [{New, Cell}, {self(), no_slot}]),
        ok = ?PAUSE(row_handed_over),
        true = ets:delete(Table, self()),
        ?PAUSE(row_gone)
    catch
        error:badarg -> ok
    end.

%% --- drains ---

%% The listener begins to tell its connections of a drain, and has told them all.
-spec telling(ets:table(), integer()) -> ok.
telling(Table, Deadline) ->
    _ = ets:update_counter(Table, ?NOTICE, {2, 1}, {?NOTICE, 0, Deadline}),
    true = ets:update_element(Table, ?NOTICE, {3, Deadline}),
    ok.

-spec told(ets:table()) -> ok.
told(Table) ->
    _ = ets:update_counter(Table, ?NOTICE, {2, 1}),
    ok.

%% The last drain, once all have been told of it.
-spec notice(ets:table() | undefined) -> notice().
notice(undefined) ->
    none;
notice(Table) ->
    try ets:lookup(Table, ?NOTICE) of
        [] ->
            none;
        [{?NOTICE, Number, Deadline}] when Number band 1 =:= 0 ->
            {Number, Deadline};
        [_Telling] ->
            receive
            after 1 -> notice(Table)
            end
    catch
        error:badarg -> gone
    end.

%% The new process hears of the drains the old one was told of, `Heard`, and of one that
%% came since `Before`, each once.
-spec hear(notice(), [integer()], ets:table() | undefined) -> ok.
hear(Before, Heard, Table) ->
    case notice(Table) of
        Before when Heard =:= [] -> ok;
        Before -> tell_self(Heard ++ heard());
        gone -> tell_self(or_now(Heard ++ heard()));
        {_Number, Deadline} -> tell_self(Heard ++ heard() ++ [Deadline])
    end.

%% A listener that stopped has told its connections, and one that was killed never will.
-spec or_now([integer()]) -> [integer()].
or_now([]) -> [erlang:monotonic_time(millisecond)];
or_now(Deadlines) -> Deadlines.

-spec tell_self([integer()]) -> ok.
tell_self(Deadlines) ->
    lists:foreach(
        fun(Deadline) -> self() ! {roadrunner_drain, Deadline} end, lists:uniq(Deadlines)
    ).

%% The drains the calling process was told of and has not acted on.
-spec heard() -> [integer()].
heard() ->
    receive
        {roadrunner_drain, Deadline} -> [Deadline | heard()]
    after 0 ->
        []
    end.
