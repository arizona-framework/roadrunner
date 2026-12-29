-module(roadrunner_acceptor).
-moduledoc false.

-include("roadrunner_proto_opts.hrl").

%% Acceptor process — spins on `gen_tcp:accept/1` for a listen socket
%% and hands each accepted connection off to a `roadrunner_conn` worker.
%%
%% Spawn-linked to the owning `roadrunner_listener`: a listener stop
%% closes the listen socket, the acceptor's `accept/1` says so
%% (`listen_socket_closed/2`), and the acceptor exits cleanly. Every
%% other accept error is reported via telemetry and retried, so the
%% pool never silently drains. The listener starts a new acceptor for one
%% that ends while it serves (`roadrunner_listener:replace_acceptor/3`). How
%% the retry paces depends on the
%% error class (`accept_error_class/1`): per-connection failures — an
%% aborted connection — retry immediately, since they arrive at
%% connection rate and sleeping per event would throttle the whole
%% pool; resource errors (`emfile`/`enfile`/`system_limit` descriptor
%% exhaustion when `max_clients` sits above the OS `ulimit -n`, and
%% anything unrecognized) back off briefly first.
%%
%% Every connection needs a process, on TLS several. When the node has none to
%% spare, the acceptor cannot start the connection, or not even refuse it, and
%% `ssl` may have left it a socket it does not know of. So it gives the
%% connection's place back, reports the error and ends (`give_up/2`): whatever
%% it held closes with it. The listener starts a new one once there is room.
%% Unrelated acceptor crashes propagate back via the link; when they repeat
%% they take the listener down for supervisor restart. Connection workers are spawned **without** a
%% link so that a crash in one connection does not bring down the
%% acceptor.
%%
%% Acceptors run at `high` process priority by default (the listener's
%% `accept_priority` option). A pending connection waits in the kernel
%% accept queue, where the client already sees it as connected and has
%% usually sent its first request; at `normal` priority an acceptor
%% queues behind every busy connection process before it can take the
%% next one, so under load new connections wait a long time. At `high`
%% priority the acceptor runs ahead of them, and the connection process
%% it starts runs at `normal` priority like any other. The guard is the
%% `max_clients` cap: while connections are being rejected there the
%% acceptor drops to `normal`, so a connection flood at the cap cannot
%% take scheduler time from the connections already admitted, and it
%% goes back to `high` on the next admitted connection. The priority is
%% carried in the loop, so it is only set when it changes.
%%
%% Taking a connection makes the server pay for its kernel receive
%% buffer: on Linux the socket is charged to the server's memory cgroup
%% as it is accepted, bytes already queued included, and a client that
%% keeps sending fills the buffer until the connection reads it. A burst
%% of clients that each send a large request at once (oversized heads, a
%% flood of them) would have a `high` acceptor take them all, with full
%% buffers, before their connection processes read them. So on plain TCP
%% the listener counts the bytes new connections hold beyond what an
%% ordinary first request takes (`?HELD_ALLOWANCE`), and after every
%% `?TURN_BYTES` counted a `high` acceptor gives the connections it
%% started a turn before it takes more (`give_turn/0`). The acceptor
%% checks the sockets it takes (`held/2`): one in `?CHECK_EVERY` while
%% they hold no more than the allowance, and every one after one that held
%% more, so ordinary traffic pays for a check on few of its accepts. A
%% socket that holds more is started with `{shoot, read_now}`, which has
%% its connection read its first request head in its first turn
%% (`roadrunner_conn_loop`). A connection taken before its client's bytes
%% came in counts them itself, when its first HTTP/1.1 request head
%% outgrows its first read or the close after that request lingers, as a
%% refusal's does (`count_held/2`, `roadrunner_conn_loop:count_first_held/1`
%% for what it leaves out). A
%% burst of large requests is then taken in step with the server reading
%% it, while the rest waits in the kernel queue, where it is not charged
%% to the server. The turn is one yield behind the connections in the
%% acceptor's run queue, not a wait: a handler that takes longer, or a
%% connection another scheduler runs, is not waited for.
%%
%% A burst of connections is taken in turns whatever its clients send. A
%% `high` acceptor runs ahead of every connection in its run queue, so one
%% that took a burst whole would keep its scheduler until the kernel queue
%% was empty, and the connections already served there would wait that
%% long. So on plain TCP an acceptor asks Linux after every `?LOOK_EVERY`
%% connections how many more wait in its queue (`queued/2`), and gives a
%% turn while at least `?BURST` do. The rest of the burst waits in the
%% queue meanwhile, so the queue has to hold it (`socket_backlog`). A turn
%% lasts until the scheduler has run every connection ahead of the acceptor,
%% which takes long on a server with more work than it can do. The acceptor
%% may then take connections for half as long before the next one
%% (`next_turn/2`), or the queue would fill up and new clients be dropped.
%%
%% The TLS handshake is NOT run here. `roadrunner_transport:accept/1`
%% returns the socket pre-handshake and the connection process
%% completes it at `shoot` (`roadrunner_conn_loop`), so handshake time
%% — bounded by `tls_handshake_timeout` — is paid by the connection it
%% belongs to and never parks an acceptor. A failed handshake is
%% reported by that connection as `listener_accept_error` with a
%% `{handshake, _}` reason, the same event this
%% pool emits for its own accept failures.

%% Back-off between retries after a resource-class accept error. Bounds
%% the retry/telemetry rate and gives the box a moment to reclaim
%% descriptors before the next `accept/1`.
-define(ACCEPT_ERROR_BACKOFF_MS, 100).

%% The kernel memory a new connection's socket may hold without counting
%% toward a turn: an ordinary first request holds a few kilobytes at most.
-define(HELD_ALLOWANCE, 8192).
%% The bytes counted, across the listener, between two turns an acceptor
%% gives for them (`give_turn/0`).
-define(TURN_BYTES, 2097152).
%% While the sockets it checks hold no more than the allowance, an acceptor
%% checks one in this many.
-define(CHECK_EVERY, 8).
%% How many connections a `high` acceptor takes between two looks at its
%% queue, and how many waiting there make a burst.
-define(LOOK_EVERY, 128).
-define(BURST, 64).
%% An acceptor that gave a turn may take connections for that turn's time
%% divided by this before it gives the next one (`next_turn/2`).
-define(TURN_SHARE, 2).
%% The cells of `#proto_opts.accept_steps`: the bytes counted and the turns
%% given for them.
-define(COUNTED, 1).
-define(TURNS, 2).

%% An acceptor's own part of the steps.
-record(pace, {
    %% The listener's counted bytes as of the last turn this acceptor gave
    %% for them.
    turned = 0 :: non_neg_integer(),
    %% The admitted sockets to take unchecked before the next check.
    skip = 0 :: non_neg_integer(),
    %% The connections taken since the last look at the queue.
    taken = 0 :: non_neg_integer(),
    %% When the acceptor may give its next turn for a burst, in monotonic
    %% microseconds.
    next_turn :: integer()
}).

%% Linux's `SOL_SOCKET` level and its `SO_MEMINFO` option, whose first
%% value is the memory the socket's receive queue holds (`held/2`).
-define(SOL_SOCKET, 1).
-define(SO_MEMINFO, 55).

-export([start_link/3]).
-export([
    accept_error_class/1,
    listen_socket_closed/2,
    hand_over/3,
    pace_after_error/1,
    priority_after/2,
    held/2,
    over_allowance/1,
    next_skip/1,
    turn_due/2,
    queued/2,
    turn_allowed/2,
    next_turn/2,
    give_turn/0,
    count_held/2,
    turns/1,
    with_process/3,
    may_leave_socket/2,
    tls_accepted/1
]).

-doc """
Spawn-link an acceptor process bound to `LSocket` with the given
`ProtoOpts` (handler + body limits) and a 1-based pool index. Each
accepted socket is handed to a `roadrunner_conn` worker that consumes
the same opts. The index is used in the `proc_lib` label so
`observer` distinguishes `{roadrunner_acceptor, ListenerName, 1}`,
`{..., 2}`, etc., per listener.
""".
-spec start_link(roadrunner_transport:socket(), roadrunner_conn:proto_opts(), pos_integer()) ->
    {ok, pid()}.
start_link(LSocket, #proto_opts{listener_name = ListenerName} = ProtoOpts, Index) ->
    Pid = proc_lib:spawn_link(fun() ->
        proc_lib:set_label({roadrunner_acceptor, ListenerName, Index}),
        Pace = #pace{next_turn = erlang:monotonic_time(microsecond)},
        loop(LSocket, ProtoOpts, initial_priority(ProtoOpts), Pace)
    end),
    {ok, Pid}.

%% The acceptor's priority state: `high` or `normal` when the listener
%% accepts promptly (it switches between them at the `max_clients` cap),
%% `fixed` when `accept_priority => normal` keeps it at `normal` for good.
-type priority() :: high | normal | fixed.

-spec initial_priority(roadrunner_conn:proto_opts()) -> priority().
initial_priority(#proto_opts{accept_priority = high}) ->
    _ = process_flag(priority, high),
    high;
initial_priority(#proto_opts{accept_priority = normal}) ->
    fixed.

-spec loop(roadrunner_transport:socket(), roadrunner_conn:proto_opts(), priority(), #pace{}) ->
    ok.
loop(LSocket, ProtoOpts, Priority, Pace) ->
    case accept(LSocket) of
        {ok, Socket} ->
            {Next, Pace1} = handle_accepted(Socket, ProtoOpts, Priority, Pace),
            loop(LSocket, ProtoOpts, Next, look(Next, LSocket, Pace1));
        {error, Reason} ->
            case listen_socket_closed(Reason, LSocket) of
                true ->
                    %% The listener closed it: it is stopping. Exit cleanly;
                    %% the linked listener tears the rest of the pool down.
                    ok;
                false ->
                    %% Any other accept error: surface it and keep accepting —
                    %% exiting here would silently drain the pool and leave the
                    %% listener permanently deaf with no diagnostic. Pacing is
                    %% per error class; see `accept_error_class/1`.
                    case may_leave_socket(Reason, LSocket) of
                        true ->
                            give_up(ProtoOpts, Reason);
                        false ->
                            ok = report(ProtoOpts, Reason),
                            ok = pace_after_error(accept_error_class(Reason)),
                            loop(LSocket, ProtoOpts, Priority, Pace)
                    end
            end
    end.

%% `ssl` starts the connection's processes as part of the accept. When it cannot,
%% it answers with an error or raises one, in words of its own that depend on the OTP
%% release: `cannot_start_tls` stands for all of them.
-spec accept(roadrunner_transport:socket()) ->
    {ok, roadrunner_transport:socket()} | {error, term()}.
accept({ssl, _} = LSocket) ->
    try
        tls_accepted(roadrunner_transport:accept(LSocket))
    catch
        error:_ -> {error, cannot_start_tls}
    end;
accept(LSocket) ->
    roadrunner_transport:accept(LSocket).

%% Exported for a direct test; not part of any public API.
-doc false.
-spec tls_accepted({ok, roadrunner_transport:socket()} | {error, term()}) ->
    {ok, roadrunner_transport:socket()} | {error, atom()}.
tls_accepted({error, Reason}) when not is_atom(Reason) -> {error, cannot_start_tls};
tls_accepted(Accepted) -> Accepted.

%% Whether an accept that failed may have left this process a socket: on TLS, unless
%% the error is one of the TCP accept, which then accepted none. Exported for a
%% direct test; not part of any public API.
-doc false.
-spec may_leave_socket(term(), roadrunner_transport:socket()) -> boolean().
may_leave_socket(Reason, {ssl, _}) ->
    not lists:member(Reason, [econnaborted, emfile, enfile]);
may_leave_socket(_Reason, _LSocket) ->
    false.

-spec report(roadrunner_conn:proto_opts(), term()) -> ok.
report(#proto_opts{listener_name = ListenerName}, Reason) ->
    roadrunner_event:listener_accept_error(ListenerName, Reason).

%% End after an error that may have left this process something to close: the
%% socket of a connection that was accepted and not started, which `ssl` keeps
%% to itself. It closes with its owner. The listener takes this reason for no
%% fault of the acceptor.
-spec give_up(roadrunner_conn:proto_opts(), term()) -> no_return().
give_up(ProtoOpts, Reason) ->
    ok = report(ProtoOpts, Reason),
    exit({shutdown, {no_process, Reason}}).

%% Run what starts a process for a connection just accepted. With none to spare,
%% give the connection's `max_clients` place back, if it has one, and give up: it
%% was taken before the start, and no process is registered that the listener could
%% find it by. Exported for a direct test; not part of any public API.
-doc false.
-spec with_process(fun(() -> Result), has_place | no_place, roadrunner_conn:proto_opts()) ->
    Result.
with_process(Start, Place, ProtoOpts) ->
    try
        Start()
    catch
        error:system_limit ->
            _ =
                Place =:= has_place andalso
                    roadrunner_conn:release_slot(roadrunner_conn:close_opts(ProtoOpts)),
            give_up(ProtoOpts, system_limit)
    end.

%% Whether an accept error means that the listener closed its listen
%% socket. An acceptor waiting in `accept/1` is told `closed`. Erlang's
%% `socket` backend answers a call made after the close with `einval`,
%% which other causes give too, so there the socket itself is asked.
%% Exported for exhaustive unit coverage; not part of any public API.
-doc false.
-spec listen_socket_closed(term(), roadrunner_transport:socket()) -> boolean().
listen_socket_closed(closed, _LSocket) ->
    true;
listen_socket_closed(einval, LSocket) ->
    case roadrunner_transport:port(LSocket) of
        {ok, _Port} -> false;
        {error, _Closed} -> true
    end;
listen_socket_closed(_Reason, _LSocket) ->
    false.

%% The priority an acceptor takes after handing off (`admitted`) or
%% turning away (`rejected`) a connection. A rejection means the listener
%% is at `max_clients`: the acceptor drops to `normal` so accepting and
%% closing a flood of connections at the cap competes fairly with the
%% connections already admitted, and it returns to `high` once a
%% connection is admitted again. `fixed` never changes. Exported for
%% exhaustive unit coverage; not part of any public API.
-doc false.
-spec priority_after(admitted | rejected, priority()) -> priority().
priority_after(_Admission, fixed) -> fixed;
priority_after(admitted, _Priority) -> high;
priority_after(rejected, _Priority) -> normal.

%% Apply a priority change; a priority that stays the same costs nothing.
-spec set_priority(priority(), priority()) -> priority().
set_priority(Same, Same) ->
    Same;
set_priority(_Old, New) ->
    _ = process_flag(priority, New),
    New.

%% Classify a non-`closed` accept error for retry pacing. Exported for
%% exhaustive unit coverage; not part of any public API.
%%
%% `retry` — per-connection events that arrive at connection rate:
%% `econnaborted` (peer reset between the kernel queue and our accept;
%% bursts under SYN-flood conditions). Sleeping on these would let plain
%% noise cap the whole accept pool at `acceptors / backoff` accepts per
%% second.
%%
%% `backoff` — resource exhaustion (`emfile`/`enfile`/`system_limit`),
%% where hammering `accept/1` cannot help until the box reclaims
%% descriptors, and any error this module doesn't recognize, where a
%% brief pause bounds the retry/telemetry rate if it turns out to be
%% persistent.
-doc false.
-spec accept_error_class(term()) -> retry | backoff.
accept_error_class(econnaborted) -> retry;
accept_error_class(_Resource) -> backoff.

%% Wait out the retry pacing for an accept error of the given class
%% before the next `accept/1`. Exported alongside `accept_error_class/1`
%% for exhaustive unit coverage; not part of any public API.
-doc false.
-spec pace_after_error(retry | backoff) -> ok.
pace_after_error(retry) ->
    ok;
pace_after_error(backoff) ->
    receive
    after ?ACCEPT_ERROR_BACKOFF_MS -> ok
    end.

%% Admit or reject an accepted socket and return the acceptor's next
%% priority and pace. The priority is set before the connection is started
%% or closed, so whatever the client sees next already runs under it.
-spec handle_accepted(
    roadrunner_transport:socket(), roadrunner_conn:proto_opts(), priority(), #pace{}
) ->
    {priority(), #pace{}}.
handle_accepted(Socket, ProtoOpts, Priority, Pace) ->
    case roadrunner_conn:try_acquire_slot(ProtoOpts) of
        true ->
            Next = set_priority(Priority, priority_after(admitted, Priority)),
            {Over, Pace1} = check(Next, Socket, ProtoOpts, Pace),
            {ok, ConnPid} = with_process(
                fun() -> roadrunner_conn:start(Socket, ProtoOpts) end, has_place, ProtoOpts
            ),
            ok = hand_over(Socket, ConnPid, shoot(Over)),
            {Next, pace(Next, ProtoOpts, Pace1)};
        false ->
            %% Over max_clients — drop the new connection on the floor, but
            %% make the drop observable: bump the cumulative reject counter
            %% (surfaced via `roadrunner_listener:info/1`) and emit
            %% `listener_conn_rejected`. No `peername` lookup
            %% here — this is the floodable path, so it stays cheap.
            Next = set_priority(Priority, priority_after(rejected, Priority)),
            #proto_opts{rejected_counter = RejectedCounter, listener_name = ListenerName} =
                ProtoOpts,
            ok = atomics:add(RejectedCounter, 1, 1),
            ok = roadrunner_event:listener_conn_rejected(ListenerName, max_clients),
            %% On TLS that takes a process too.
            ok = with_process(
                fun() -> roadrunner_transport:refuse(Socket) end, no_place, ProtoOpts
            ),
            {Next, Pace}
    end.

%% Give a connection process its socket and tell it to start. A drain that
%% begins right now can reach the process first: it then closes the socket,
%% gives its slot back and ends, so the socket is gone here. That is no
%% reason to crash, which would take the draining listener down with every
%% connection it still waits for. Exported for a direct test.
-doc false.
-spec hand_over(roadrunner_transport:socket(), pid(), shoot | {shoot, read_now}) -> ok.
hand_over(Socket, ConnPid, Shoot) ->
    _ = roadrunner_transport:controlling_process(Socket, ConnPid),
    ConnPid ! Shoot,
    ok.

%% How much kernel memory a socket's receive queue holds: Linux's
%% `SO_MEMINFO`, read on plain TCP. Taken before the connection process
%% exists, it counts what the client sent before the connection was taken.
%% 0 where the kernel does not tell, and on TLS, where the client sends
%% its ClientHello and waits. `OsType` is `os:type()`. Exported for
%% exhaustive unit coverage; not part of any public API.
-doc false.
-spec held(roadrunner_transport:socket(), {atom(), atom()}) -> non_neg_integer().
held({gen_tcp, S}, {unix, linux}) ->
    case inet:getopts(S, [{raw, ?SOL_SOCKET, ?SO_MEMINFO, 4}]) of
        {ok, [{raw, ?SOL_SOCKET, ?SO_MEMINFO, <<Bytes:32/native>>}]} -> Bytes;
        _NotTold -> 0
    end;
held(_Socket, _OsType) ->
    0.

%% What a socket holding `Held` bytes counts toward a turn: what it holds
%% beyond `?HELD_ALLOWANCE`. Exported for exhaustive unit coverage; not
%% part of any public API.
-doc false.
-spec over_allowance(non_neg_integer()) -> non_neg_integer().
over_allowance(Held) ->
    max(0, Held - ?HELD_ALLOWANCE).

%% The sockets to take unchecked after one that counted `Over` bytes: none
%% after one that counted some, `?CHECK_EVERY - 1` after one that did not.
%% Exported for exhaustive unit coverage; not part of any public API.
-doc false.
-spec next_skip(non_neg_integer()) -> non_neg_integer().
next_skip(0) -> ?CHECK_EVERY - 1;
next_skip(_Over) -> 0.

%% Whether the bytes counted, `Counted` now and `Turned` as of the last
%% turn the acceptor gave for them, make the next one due. Exported for
%% exhaustive unit coverage; not part of any public API.
-doc false.
-spec turn_due(non_neg_integer(), non_neg_integer()) -> boolean().
turn_due(Counted, Turned) ->
    Counted - Turned >= ?TURN_BYTES.

%% Check an admitted socket, if this one is due a check, and count what it
%% holds beyond the allowance: the bytes counted, 0 for a socket left
%% unchecked or holding no more. Only a `high` acceptor checks: at
%% `accept_priority => normal` (`fixed`) it takes turns with the
%% connections anyway.
-spec check(high | fixed, roadrunner_transport:socket(), roadrunner_conn:proto_opts(), #pace{}) ->
    {non_neg_integer(), #pace{}}.
check(fixed, _Socket, _ProtoOpts, Pace) ->
    {0, Pace};
check(high, Socket, #proto_opts{accept_steps = Steps}, #pace{skip = 0} = Pace) ->
    Over = over_allowance(held(Socket, os:type())),
    ok = count(Steps, Over),
    {Over, Pace#pace{skip = next_skip(Over)}};
check(high, _Socket, _ProtoOpts, #pace{skip = Skip} = Pace) ->
    {0, Pace#pace{skip = Skip - 1}}.

-spec count(atomics:atomics_ref(), non_neg_integer()) -> ok.
count(_Steps, 0) ->
    ok;
count(Steps, Over) ->
    atomics:add(Steps, ?COUNTED, Over).

%% The `shoot` a connection gets: one whose socket counted bytes reads its
%% first request head as it starts.
-spec shoot(non_neg_integer()) -> shoot | {shoot, read_now}.
shoot(0) -> shoot;
shoot(_Over) -> {shoot, read_now}.

%% Give a turn once the bytes counted since the last one this acceptor
%% gave for them make it due, and count it.
-spec pace(high | fixed, roadrunner_conn:proto_opts(), #pace{}) -> #pace{}.
pace(high, #proto_opts{accept_steps = Steps}, #pace{turned = Turned} = Pace) ->
    Counted = atomics:get(Steps, ?COUNTED),
    case turn_due(Counted, Turned) of
        true ->
            %% It serves a burst as well: the look starts its count over.
            Given = turn(Pace),
            ok = atomics:add(Steps, ?TURNS, 1),
            Given#pace{turned = Counted, taken = 0};
        false ->
            Pace
    end;
pace(fixed, _ProtoOpts, Pace) ->
    Pace.

%% After every `?LOOK_EVERY` connections taken at `high`, look at the queue
%% and give a turn while a burst waits there, unless the acceptor still has
%% time of its own from the last one.
-spec look(priority(), roadrunner_transport:socket(), #pace{}) -> #pace{}.
look(high, LSocket, #pace{taken = Taken} = Pace) when Taken + 1 >= ?LOOK_EVERY ->
    case queued(LSocket, os:type()) of
        Waiting when Waiting >= ?BURST -> burst_turn(Pace#pace{taken = 0});
        _NoBurst -> Pace#pace{taken = 0}
    end;
look(high, _LSocket, #pace{taken = Taken} = Pace) ->
    Pace#pace{taken = Taken + 1};
look(_NormalOrFixed, _LSocket, Pace) ->
    Pace.

-spec burst_turn(#pace{}) -> #pace{}.
burst_turn(#pace{next_turn = Next} = Pace) ->
    case turn_allowed(erlang:monotonic_time(microsecond), Next) of
        true -> turn(Pace);
        false -> Pace
    end.

%% Give a turn, and note when the next one for a burst may come.
-spec turn(#pace{}) -> #pace{}.
turn(Pace) ->
    Start = erlang:monotonic_time(microsecond),
    ok = give_turn(),
    Pace#pace{next_turn = next_turn(Start, erlang:monotonic_time(microsecond))}.

%% Whether the acceptor may give a turn at `Now`: not before `Next`, what
%% `next_turn/2` said after the last one. Exported so tests can trace it;
%% not part of any public API.
-doc false.
-spec turn_allowed(integer(), integer()) -> boolean().
turn_allowed(Now, Next) ->
    Now >= Next.

%% When the next turn for a burst may be given, after one that lasted from
%% `Start` to `End`. The more time the connections had, the more the acceptor
%% gets for the clients still waiting. It is a point in time, so what is left
%% of it runs out when the burst ends early. Exported for exhaustive unit
%% coverage; not part of any public API.
-doc false.
-spec next_turn(integer(), integer()) -> integer().
next_turn(Start, End) ->
    End + (End - Start) div ?TURN_SHARE.

%% How many connections wait in a listen socket's queue: Linux's
%% `TCP_INFO`, read on plain TCP. 0 where the kernel does not tell, and on
%% a TLS listen socket, where taking a connection waits on the `ssl`
%% application's processes, which lets others run (a TLS listener behind
%% the PROXY protocol listens on plain TCP, so it is read there). `OsType`
%% is `os:type()`. Exported for exhaustive unit coverage; not part of any
%% public API.
-doc false.
-spec queued(roadrunner_transport:socket(), {atom(), atom()}) -> non_neg_integer().
queued({gen_tcp, _} = LSocket, OsType) ->
    case roadrunner_transport:listen_queue(LSocket, OsType) of
        {Waiting, _Most} -> Waiting;
        undefined -> 0
    end;
queued(_LSocket, _OsType) ->
    0.

%% Let the connections this acceptor started run before it takes another:
%% at `normal` it yields behind them in the run queue, then it takes
%% `high` back. Exported so tests can trace it; not part of any public
%% API.
-doc false.
-spec give_turn() -> ok.
give_turn() ->
    _ = process_flag(priority, normal),
    true = erlang:yield(),
    _ = process_flag(priority, high),
    ok.

%% Count what a connection's socket still holds beyond the allowance once
%% its first HTTP/1.1 request head outgrew its first read, or the close
%% after that request lingers, as a refusal's does
%% (`roadrunner_conn_loop:count_first_held/1`): a connection its acceptor
%% took before its client's bytes came in, or did not check, counts them
%% itself, so the turns given for counted bytes follow them too. Nothing
%% counts behind `accept_priority => normal`. Exported for the connection
%% loop; not part of any public API.
-doc false.
-spec count_held(roadrunner_transport:socket(), roadrunner_conn:proto_opts()) -> ok.
count_held(_Socket, #proto_opts{accept_steps = undefined}) ->
    ok;
count_held(_Socket, #proto_opts{accept_priority = normal}) ->
    ok;
count_held(Socket, #proto_opts{accept_steps = Steps}) ->
    count(Steps, over_allowance(held(Socket, os:type()))).

%% The turns a listener's acceptors gave for counted bytes (`accept_turns`
%% in `roadrunner_listener:info/1`). Those given only because a burst was
%% waiting (`look/3`) are not among them. Not part of any public API.
-doc false.
-spec turns(atomics:atomics_ref()) -> non_neg_integer().
turns(Steps) ->
    atomics:get(Steps, ?TURNS).
