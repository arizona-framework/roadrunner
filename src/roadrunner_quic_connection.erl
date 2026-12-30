-module(roadrunner_quic_connection).
-moduledoc false.

%% The thin proc_lib shell over the pure `roadrunner_quic_conn_state`
%% decision core (a hand-rolled receive loop, never a gen_statem, mirroring
%% `roadrunner_conn_loop_http2`). The core owns the whole connection state
%% and every decision; this shell owns only the irreducible I/O: the shared
%% UDP socket handle (for sending), the peer address, the listener's
%% connection-id registry, the conn_state value, and the single loss/PTO
%% timer.
%%
%% The QUIC socket is passive and shared across connections (SO_REUSEPORT),
%% so the shell never reads it. The listener reads the socket and routes
%% each datagram to the owning connection as a `{quic_datagram, Peer,
%% Bytes}` message; the shell only sends on the socket. Every message drives
%% one conn_state entry point (datagrams and final writes that wait here
%% together share one, `waiting_datagrams/2` and `gather_finals/3`), and the
%% returned effects are performed here:
%% `{send, Datagram}` goes out the socket to the peer, `send_on` comes back to
%% the core for the packets that follow the ones just sent, `{arm_timer, Kind,
%% AtMs}` sets the one deadline the core wants, and `{register_cid, CID}` /
%% `{unregister_cid, CID}` route a connection id the core issued to this
%% process in the registry, or stop routing one the peer retired (RFC 9000
%% §5.1), and `{register_reset, Token}` / `{unregister_reset, Token}` do the
%% same for a client stateless reset token (§10.3.1). A closing connection
%% removes its own rows as it exits; the
%% listener reaps those of one that crashes. The datagram's source address
%% goes to the core with it: when the client moves (RFC 9000 §9), `{migrate,
%% Peer}` points every later `{send, _}` at the new address, and `{send_to,
%% Peer, Datagram}` sends a probing packet to an address the connection is
%% not on. The shell re-arms its
%% timer lazily: a later deadline leaves an earlier armed timer running, and
%% when that one fires ahead of the deadline it is just re-armed, so a
%% deadline that keeps moving later (a PTO pushed back by each ACK) costs no
%% timer work per datagram. Only an earlier deadline cancels and re-arms. A
%% stale fire (from a timer cancelled after its message was queued) is
%% dropped by a timer-reference match.
%%
%% Synchronous control calls from the owner or listener arrive as
%% `{quic_call, From, Ref, Request}` and stream writes as `{quic_send, From,
%% Ref, Sid, IoData, Fin}`; both are answered with a `{reply, From, Ref,
%% Result}` effect (delivered as `From ! {quic_reply, Ref, Result}`). A
%% stream's final write can instead come one way, as `{quic_send_final, Sid,
%% IoData}`, which is never answered. Owner
%% notifications go out as async `{emit, Owner, Event}` effects (`Owner !
%% {quic, self(), Event}`). The connection only ever sends to the owner
%% asynchronously, so it never blocks on it.

-include("roadrunner_crash.hrl").

-export([start/10]).
-export([init/11]).
%% Re-entered when a hibernated process wakes.
-export([run/1]).

-export_type([opts/0]).

%% The least and the most heap of this process while its connection is busy, in
%% words (`roadrunner_busy_heap`): 54 and 950 KB, steps of the emulator's
%% heap-size ladder. One with a hundred requests open keeps thousands of words,
%% and one with many large responses on their way about twenty thousand. The
%% listener's `max` is the lower one of the two by default, at 363 KB.
-define(BUSY_HEAP, {6772, 121536}).

%% What the connection's process does about its own memory.
-type opts() :: #{
    %% The most heap, in words, it works on while the connection is busy
    %% (`roadrunner_busy_heap`). Unset, it never gets more than the emulator
    %% gives it.
    busy_heap => pos_integer() | undefined,
    %% The milliseconds without a message after which it hibernates. Unset, it
    %% never does.
    hibernate_after => timeout()
}.

%% How many bytes of final writes are gathered for one send pass, each counted
%% as ?LEAST_FINAL at the least, so 64 writes at most: the first does not wait
%% long for the others.
-define(GATHERED_FINALS, 65536).
-define(LEAST_FINAL, 1024).

%% The most datagrams processed before one send pass answers them: enough to
%% spare a busy connection most of its passes, few enough that the client's
%% acknowledgment and the other messages waiting here are not held up long.
-define(MAX_BATCH, 16).

-type address() :: {inet:ip_address(), inet:port_number()}.

-record(shell, {
    socket :: roadrunner_quic_socket:socket(),
    peer :: {inet:ip_address(), inet:port_number()},
    conn :: roadrunner_quic_conn_state:t(),
    %% The armed timer and the time it fires at, never after `deadline`.
    timer :: {reference(), integer()} | undefined,
    %% The core's current deadline: the timer kind to run, and when.
    deadline :: {atom(), integer()} | undefined,
    %% Counts the handshakes not finished, so it is told when this one is.
    listener :: pid(),
    %% The listener's connection-id routing table, where the ids the core
    %% issues are routed to this process.
    registry :: roadrunner_quic_cid_registry:t(),
    %% What waits in this process's mailbox by the listener's count.
    backlog :: roadrunner_quic_backlog:t(),
    %% How busy the connection is, for the heap of this process.
    busy :: roadrunner_busy_heap:counter(),
    hibernate_after :: timeout()
}).

%% =============================================================================
%% Start
%% =============================================================================

-doc """
Spawn a connection shell over the (shared) socket, with the listener's
`Registry` to route the ids the connection issues and its `Settings`, for the
client at `Peer` (the connection state's `new/7` takes the rest). The first
Initial arrives later as a `{quic_datagram, _, _}` message, the same as every
subsequent datagram, and each counts in `Backlog` until it is taken from the
mailbox. The process that calls this is the connection's listener, which is
sent `{quic_connected, Pid}` once the handshake is finished.
""".
-spec start(
    roadrunner_quic_socket:socket(),
    roadrunner_quic_cid_registry:t(),
    roadrunner_quic_conn_state:settings(),
    {inet:ip_address(), inet:port_number()},
    binary(),
    binary(),
    binary(),
    roadrunner_quic_conn_state:validated(),
    roadrunner_quic_backlog:t(),
    opts()
) -> {ok, pid()}.
start(Socket, Registry, Settings, Peer, DCID, SCID, PeerSCID, Validated, Backlog, Opts) ->
    Args = [
        self(), Socket, Registry, Settings, Peer, DCID, SCID, PeerSCID, Validated, Backlog, Opts
    ],
    {ok, proc_lib:spawn_opt(?MODULE, init, Args, [])}.

-doc false.
-spec init(
    pid(),
    roadrunner_quic_socket:socket(),
    roadrunner_quic_cid_registry:t(),
    roadrunner_quic_conn_state:settings(),
    {inet:ip_address(), inet:port_number()},
    binary(),
    binary(),
    binary(),
    roadrunner_quic_conn_state:validated(),
    roadrunner_quic_backlog:t(),
    opts()
) ->
    ok | no_return().
init(Listener, Socket, Registry, Settings, Peer, DCID, SCID, PeerSCID, Validated, Backlog, Opts) ->
    proc_lib:set_label({?MODULE, Peer}),
    Now = erlang:monotonic_time(millisecond),
    run(#shell{
        socket = Socket,
        peer = Peer,
        conn = roadrunner_quic_conn_state:new(
            Settings, DCID, SCID, PeerSCID, Peer, Validated, Now
        ),
        timer = undefined,
        deadline = undefined,
        listener = Listener,
        registry = Registry,
        backlog = Backlog,
        busy = roadrunner_busy_heap:counter(
            roadrunner_busy_heap:new(maps:get(busy_heap, Opts, undefined), ?BUSY_HEAP, sweep)
        ),
        hibernate_after = maps:get(hibernate_after, Opts, infinity)
    }).

%% =============================================================================
%% Loop
%% =============================================================================

%% The loop, from the start and from each time the process wakes from
%% hibernation. Its state holds the connection's keys, which a crash must not
%% print.
-doc false.
-spec run(#shell{}) -> ok | no_return().
run(State) ->
    try
        loop(State)
    catch
        Class:Reason:Stack when ?IS_CRASH(Class, Reason) ->
            roadrunner_redact:crash(Class, Reason, Stack)
    end.

-spec loop(#shell{}) -> ok | no_return().
loop(#shell{hibernate_after = HibernateAfter} = State) ->
    receive
        {system, From, Req} ->
            roadrunner_loop_sys:handle_system(Req, From, State, fun loop/1);
        {'$gen_call', From, _Request} ->
            ok = roadrunner_loop_sys:gen_call_unsupported(From),
            loop(State);
        {'$gen_cast', _Request} ->
            loop(State);
        {quic_call, From, Ref, sockname} ->
            %% The local address is the shared socket's, which only the shell
            %% holds; the core never needs it.
            _ = (From ! {quic_reply, Ref, roadrunner_quic_socket:sockname(State#shell.socket)}),
            loop(State);
        {quic_call, From, Ref, Request} ->
            Now = erlang:monotonic_time(millisecond),
            {Conn, Effects} = roadrunner_quic_conn_state:handle_call(
                From, Ref, Request, Now, State#shell.conn
            ),
            continue(perform(Effects, Now, State#shell{conn = Conn}));
        {quic_send, From, Ref, Sid, IoData, Fin} ->
            Now = erlang:monotonic_time(millisecond),
            {Conn, Effects} = roadrunner_quic_conn_state:handle_send(
                From, Ref, Sid, IoData, Fin, Now, State#shell.conn
            ),
            continue(perform(Effects, Now, State#shell{conn = Conn}));
        {quic_send_final, Sid, IoData} ->
            Now = erlang:monotonic_time(millisecond),
            %% Another one can only wait with more than one request open.
            Finals =
                case roadrunner_quic_conn_state:open_requests(State#shell.conn) of
                    Open when Open > 1 -> gather_finals(Sid, IoData, ?GATHERED_FINALS);
                    _ -> [{Sid, IoData}]
                end,
            {Conn, Effects} = roadrunner_quic_conn_state:handle_send_finals(
                Finals, Now, State#shell.conn
            ),
            continue(length(Finals), perform(Effects, Now, State#shell{conn = Conn}));
        {quic_send_later, Sid, IoData} ->
            Now = erlang:monotonic_time(millisecond),
            {Conn, Effects} = roadrunner_quic_conn_state:handle_send_later(
                Sid, IoData, Now, State#shell.conn
            ),
            continue(perform(Effects, Now, State#shell{conn = Conn}));
        {quic_consumed, Sid, Bytes} ->
            Now = erlang:monotonic_time(millisecond),
            {Conn, Effects} = roadrunner_quic_conn_state:handle_consumed(
                Sid, Bytes, Now, State#shell.conn
            ),
            continue(perform(Effects, Now, State#shell{conn = Conn}));
        {quic_mark, Mark} ->
            Now = erlang:monotonic_time(millisecond),
            {Conn, Effects} = roadrunner_quic_conn_state:handle_mark(Mark, Now, State#shell.conn),
            continue(perform(Effects, Now, State#shell{conn = Conn}));
        {quic_datagram, Peer, Datagram} ->
            ok = roadrunner_quic_backlog:taken(byte_size(Datagram), State#shell.backlog),
            Now = erlang:monotonic_time(millisecond),
            Datagrams = [Datagram | waiting_datagrams(Peer, State)],
            {Conn, Effects} = roadrunner_quic_conn_state:handle_datagrams(
                Now, Peer, Datagrams, State#shell.conn
            ),
            continue(length(Datagrams), perform(Effects, Now, State#shell{conn = Conn}));
        {timeout, TRef, ?MODULE} ->
            continue(fire_timer(TRef, State));
        roadrunner_check_heap ->
            ok = roadrunner_busy_heap:check(State#shell.busy),
            loop(State);
        roadrunner_settle_heap ->
            ok = roadrunner_busy_heap:settle(State#shell.busy),
            loop(State);
        _Other ->
            loop(State)
    after HibernateAfter ->
        %% The armed timer wakes it as any other message does.
        proc_lib:hibernate(?MODULE, run, [State])
    end.

%% A final write and those that wait here behind it, up to `Room` bytes, to go
%% out together: a busy client's small responses then share packets, sends and
%% ACKs. They may be taken ahead of what else waits. Most of that comes from
%% other processes, so this is an order it could have come in as well, and the
%% owner's own final writes depend on none of the messages it sent before them
%% without waiting for an answer.
-spec gather_finals(non_neg_integer(), iodata(), integer()) ->
    [{non_neg_integer(), iodata()}, ...].
gather_finals(Sid, IoData, Room) ->
    [{Sid, IoData} | waiting_finals(Room - max(?LEAST_FINAL, iolist_size(IoData)))].

-spec waiting_finals(integer()) -> [{non_neg_integer(), iodata()}].
waiting_finals(Room) when Room > 0 ->
    receive
        {quic_send_final, Sid, IoData} -> gather_finals(Sid, IoData, Room)
    after 0 ->
        []
    end;
waiting_finals(_Room) ->
    [].

%% The datagrams that wait here behind one from `Peer`, to be answered
%% together with it: a busy connection then sends one acknowledgment, and
%% arms its timer once, for all of them. Only once it is established, so the
%% end of the handshake and what follows a close are each handled as they
%% come, and only from the client's own address, as what a datagram from
%% another one asks for goes out on the path it came by (RFC 9000 §8.2.2).
-spec waiting_datagrams(address(), #shell{}) -> [binary()].
waiting_datagrams(Peer, #shell{peer = Peer, conn = Conn, backlog = Backlog}) ->
    case roadrunner_quic_conn_state:phase(Conn) of
        connected -> waiting_from(Peer, ?MAX_BATCH - 1, Backlog);
        _ -> []
    end;
waiting_datagrams(_Peer, _State) ->
    [].

-spec waiting_from(address(), non_neg_integer(), roadrunner_quic_backlog:t()) -> [binary()].
waiting_from(_Peer, 0, _Backlog) ->
    [];
waiting_from(Peer, Max, Backlog) ->
    receive
        {quic_datagram, Peer, Datagram} ->
            ok = roadrunner_quic_backlog:taken(byte_size(Datagram), Backlog),
            [Datagram | waiting_from(Peer, Max - 1, Backlog)]
    after 0 ->
        []
    end.

%% Resume the loop, or exit normally once the pure core has moved to the
%% `closed` phase. proc_lib treats a normal return as a clean process exit,
%% and the owner already knows of the close: it made it, or heard the
%% {closed, _} emit as the connection began to close. The only teardown
%% left is the connection's routing rows: it removes its own, so the
%% listener reaps a normal exit without scanning the registry.
-spec continue(#shell{}) -> ok | no_return().
continue(State) ->
    continue(1, State).

%% The same after `Messages` handled at once.
-spec continue(pos_integer(), #shell{}) -> ok | no_return().
continue(Messages, #shell{conn = Conn, registry = Registry} = State) ->
    case roadrunner_quic_conn_state:phase(Conn) of
        closed ->
            ok = roadrunner_quic_cid_registry:remove_all(
                Registry, roadrunner_quic_conn_state:routes(Conn), self()
            ),
            roadrunner_quic_cid_registry:remove_resets(
                Registry, roadrunner_quic_conn_state:reset_routes(Conn), self()
            );
        connected ->
            ok = roadrunner_busy_heap:count(Messages, State#shell.busy),
            loop(State);
        _ ->
            %% No heap for a client that may not be at the address it names,
            %% nor for a connection that ends.
            loop(State)
    end.

%% Act on a fired timer only when it is still the armed one; a stale fire
%% (the timer was cancelled after this message was queued) is dropped. A
%% timer armed for an earlier deadline than the current one is re-armed for
%% the rest of the wait; once the deadline is reached the core runs it.
-spec fire_timer(reference(), #shell{}) -> #shell{}.
fire_timer(TRef, #shell{timer = {TRef, _}, deadline = {Kind, AtMs}, conn = Conn} = State) ->
    Now = erlang:monotonic_time(millisecond),
    case AtMs =< Now of
        true ->
            {Conn1, Effects} = roadrunner_quic_conn_state:handle_timeout(Now, Kind, Conn),
            perform(Effects, Now, State#shell{conn = Conn1, timer = undefined, deadline = undefined});
        false ->
            arm(AtMs, Now, State)
    end;
fire_timer(_TRef, State) ->
    State.

%% =============================================================================
%% Effects
%% =============================================================================

%% Perform the effects in order. A run of consecutive sends goes to the
%% socket in one call, so it can hand them to the kernel together (GSO).
-spec perform([roadrunner_quic_conn_state:effect()], integer(), #shell{}) -> #shell{}.
perform([{send, _} | _] = Effects, Now, #shell{socket = Socket, peer = {Ip, Port}} = State) ->
    {Datagrams, Rest} = take_sends(Effects),
    ok = roadrunner_quic_socket:send_batch(Socket, Ip, Port, Datagrams),
    perform(Rest, Now, State);
perform([send_on | Rest], Now, #shell{conn = Conn0} = State) ->
    %% The clock has moved on while the packets before were built.
    SentOn = erlang:monotonic_time(millisecond),
    {Conn, Effects} = roadrunner_quic_conn_state:send_on(SentOn, Conn0),
    perform(Rest, Now, perform(Effects, SentOn, State#shell{conn = Conn}));
perform([Effect | Rest], Now, State) ->
    perform(Rest, Now, perform_effect(Effect, Now, State));
perform([], _Now, State) ->
    State.

-spec take_sends([roadrunner_quic_conn_state:effect()]) ->
    {[iolist()], [roadrunner_quic_conn_state:effect()]}.
take_sends([{send, Datagram} | Rest]) ->
    {Datagrams, Tail} = take_sends(Rest),
    {[Datagram | Datagrams], Tail};
take_sends(Effects) ->
    {[], Effects}.

-spec perform_effect(roadrunner_quic_conn_state:effect(), integer(), #shell{}) -> #shell{}.
perform_effect({emit, Owner, {connected, _} = Event}, _Now, State) ->
    _ = State#shell.listener ! {quic_connected, self()},
    _ = Owner ! {quic, self(), Event},
    ok = roadrunner_busy_heap:settle_later(State#shell.busy),
    State;
perform_effect({emit, Owner, Event}, _Now, State) ->
    _ = Owner ! {quic, self(), Event},
    State;
perform_effect({reply, To, Ref, Result}, _Now, State) ->
    _ = To ! {quic_reply, Ref, Result},
    State;
perform_effect({register_cid, CID}, _Now, #shell{registry = Registry} = State) ->
    ok = roadrunner_quic_cid_registry:add(Registry, CID, self(), State#shell.backlog),
    State;
perform_effect({unregister_cid, CID}, _Now, #shell{registry = Registry} = State) ->
    ok = roadrunner_quic_cid_registry:remove(Registry, CID, self()),
    State;
perform_effect({register_reset, Token}, _Now, #shell{registry = Registry} = State) ->
    ok = roadrunner_quic_cid_registry:add_reset(Registry, Token, self(), State#shell.backlog),
    State;
perform_effect({unregister_reset, Token}, _Now, #shell{registry = Registry} = State) ->
    ok = roadrunner_quic_cid_registry:remove_resets(Registry, [Token], self()),
    State;
perform_effect({send_to, {Ip, Port}, Datagram}, _Now, #shell{socket = Socket} = State) ->
    %% A send error is a lost datagram, as for the batched sends.
    _ = roadrunner_quic_socket:send(Socket, Ip, Port, Datagram),
    State;
perform_effect({migrate, Peer}, _Now, State) ->
    State#shell{peer = Peer};
perform_effect({arm_timer, Kind, AtMs}, Now, #shell{timer = Timer} = State0) ->
    State = State0#shell{deadline = {Kind, AtMs}},
    case Timer of
        {_TRef, ArmedAt} when ArmedAt =< AtMs ->
            %% The armed timer fires first; fire_timer/2 re-arms from there.
            State;
        {TRef, _ArmedAt} ->
            _ = erlang:cancel_timer(TRef),
            arm(AtMs, Now, State);
        undefined ->
            arm(AtMs, Now, State)
    end.

-spec arm(integer(), integer(), #shell{}) -> #shell{}.
arm(AtMs, Now, State) ->
    TRef = erlang:start_timer(max(0, AtMs - Now), self(), ?MODULE),
    State#shell{timer = {TRef, AtMs}}.
