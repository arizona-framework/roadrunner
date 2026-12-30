-module(roadrunner_quic_listener).
-moduledoc false.

%% A single native QUIC listener: one UDP socket, a connection-id routing
%% table, and the per-connection spawn ordering. A hand-rolled proc_lib
%% receive loop (never a gen_server, mirroring the connection shell), driving
%% the socket in `active => once` mode so datagrams interleave with monitor
%% and system messages in one loop.
%%
%% Each datagram is routed by its Destination Connection ID
%% (`roadrunner_quic_cid_registry`): a hit forwards `{quic_datagram, Peer,
%% Bytes}` to the owning connection, or drops it when too much waits there
%% already (`roadrunner_quic_backlog`); a miss on a QUIC v1 Initial spawns a new
%% connection; a miss on an unsupported-version long header answers with a
%% Version Negotiation packet (RFC 9000 §5.2.2); a miss on a short header
%% goes to the connection a client stateless reset token in its last 16
%% bytes names, or else draws a Stateless Reset of our own (§10.3), so a
%% client the server has forgotten (after a restart, say) stops at once
%% instead of waiting out its idle timeout. Spawning follows the strict
%% ordering the handshake depends on
%% (RFC 9000): spawn the connection, link it (so the
%% listener's own shutdown tears its connections down, and a connection's death
%% reaps its routing rows), register its CIDs (so a fast follow-up datagram
%% already routes), run the connection_handler to get the application owner,
%% install the owner SYNCHRONOUSLY (so ownership transfers before the handshake
%% can complete and race the `{connected, _}` event), and only then feed the
%% first Initial. Slot limiting, telemetry, and drain stay in the owner the
%% handler returns; the listener owns none of them. A first Initial carrying
%% an address validation token one of our connections issued with NEW_TOKEN
%% (RFC 9000 §8.1.3) for the address it came from, still good and not spent
%% before, starts its connection with the address validated, so the
%% server's first flight is not held to three times what the client sent.
%%
%% A new server Source Connection ID is generated per connection at a fixed
%% length, so short-header 1-RTT packets (which carry no CID-length field)
%% demux by slicing that many leading bytes. The spare ids a connection issues
%% once connected (RFC 9000 §5.1.1) have the same length, and the connection
%% routes them itself through the same registry. A connection that closes
%% removes all its rows as it exits, so the listener only reaps (with a scan
%% of the registry) those of one that crashes. `roadrunner_quic_listener_sup`
%% runs a SO_REUSEPORT pool of these listeners sharing one injected registry.

-export([start_link/1, get_port/1, stop/1]).
-export([new_accept_gate/0, close_accept_gate/1]).
-export([close_connections/1]).
-export([init/1]).
%% Exported for exhaustive eunit branch coverage of the pure routing decision.
-export([classify/2]).
%% Exported for direct eunit branch coverage of the Stateless Reset size and
%% rate rules (RFC 9000 §10.3, §10.3.3).
-export([reset_size/1, reset_budget/2]).
%% `take_unvalidated/3` is exported for direct eunit coverage of the budget,
%% its race between two listeners included.
-export([new_unvalidated_budget/2, take_unvalidated/3]).

-export_type([opts/0, accept_gate/0, unvalidated_budget/0]).

-include("roadrunner_quic.hrl").

%% Must match roadrunner_quic_conn_state's ?SCID_LEN: the server issues SCIDs
%% of this length so short-header packets demux by slicing it.
-define(SCID_LEN, 8).
%% QUIC version 1 (RFC 9000 §15); also defined in roadrunner_quic_send.
-define(QUIC_V1, 16#00000001).
%% The versions advertised in a Version Negotiation packet (RFC 9000 §17.2.1).
%% A reserved 0x?a?a?a?a "grease" version (§6.3) is an optional addition.
-define(SUPPORTED_VERSIONS, [?QUIC_V1]).
%% RFC 9000 §14.1: a server MUST discard an Initial packet carried in a UDP
%% datagram whose payload is smaller than 1200 bytes, so a too-small Initial
%% never spawns a connection (clients pad Initial datagrams to this floor).
-define(MIN_INITIAL_DATAGRAM, 1200).
%% Datagrams the shared socket delivers per re-arm: large enough that the
%% per-batch `{active, N}` setopts is a small fraction of the per-datagram work,
%% small enough that the listener mailbox between re-arms stays bounded.
-define(ACTIVE_N, 100).
%% RFC 9000 §10.3: a Stateless Reset is at least 21 bytes (5 before its
%% 16-byte token), and short-header packets smaller than that are never
%% valid, so only a larger one draws a reset, which is smaller still
%% (§10.3.3).
-define(MIN_STATELESS_RESET, 21).
-define(RESET_TOKEN_LEN, 16).
%% RFC 9000 §10.3: a reset answering a packet of 43 bytes or fewer SHOULD be
%% one byte shorter. One answering a larger packet is between 43 bytes (at
%% least 41 makes it hard to tell from a 1-RTT packet, §10.3.3) and this
%% many, whatever the trigger's size, so a forgotten client sending full
%% packets gets small answers.
-define(MAX_STATELESS_RESET, 64).
%% Stateless Resets a listener sends per second (RFC 9000 §10.3.3: an
%% endpoint can stop sending them past a limit). Each answers a packet to an
%% unknown connection, so the limit bounds what a flood of junk short
%% headers draws, while a forgotten client, which sends a few packets
%% before its reset arrives, is still answered.
-define(RESET_LIMIT, 100).
%% H3_NO_ERROR (RFC 9114 §8.1): the code a connection closes with when its
%% listener shuts down. Every connection here speaks HTTP/3 (its ALPN).
-define(H3_NO_ERROR, 16#0100).
%% How long the listeners shutting down wait, in all, for their connections
%% to send their CONNECTION_CLOSE before they close their sockets. Each
%% connection only has to reach the request in its mailbox, so this bounds
%% the wait on one that is far behind, not the usual case.
-define(SHUTDOWN_CLOSE_TIMEOUT, 1000).

%% How long after its start a listener looks for connections in its pool's table
%% that have ended (`tidy_later/1`): long enough for those of a listener that just
%% crashed to be gone too.
-define(TIDY_AFTER, 1000).

%% Whether a listener takes new connections. Shared by a whole pool, so one
%% write stops every listener in it (and a restarted listener keeps it, as
%% the gate rides in its child spec). Closing it only refuses new clients:
%% datagrams for connections already registered still route.
-opaque accept_gate() :: atomics:atomics_ref().

-type opts() :: #{
    port := inet:port_number(),
    cert_chain := [binary()],
    signer := roadrunner_quic_tls_auth:signer(),
    %% Where each new connection finds the certificate instead, as it can be renewed.
    cert_store => roadrunner_quic_cert:store(),
    alpn := binary(),
    transport_params := roadrunner_quic_transport_params:params(),
    connection_handler := fun((pid()) -> {ok, pid()} | {error, term()}),
    reuseport => boolean(),
    %% Local interface to bind. Unset binds all interfaces; set to a
    %% specific address (e.g. `{127,0,0,1}`) to bind that one only.
    ip => inet:ip_address(),
    %% With an IPv6 `ip`, whether the socket serves IPv6 clients only. Unset,
    %% the operating system decides.
    ipv6_v6only => boolean(),
    %% The connection-id routing table. A SO_REUSEPORT pool injects one shared
    %% table (owned by the pool supervisor) so a datagram landing on any pool
    %% socket routes to the owning connection; a standalone listener omits it
    %% and creates (and owns) its own.
    registry => roadrunner_quic_cid_registry:t(),
    %% When a request stream's receive credit is granted back
    %% (`roadrunner_quic_conn_state:settings/9`); `on_receipt` by default.
    stream_credit => on_receipt | on_read,
    %% How long what waits for the client's flow-control credit may, and the
    %% error code its stream is reset with then; `infinity` by default.
    send_stall => roadrunner_quic_conn_state:send_stall(),
    %% How long a client may acknowledge nothing of what is in flight before
    %% its connection closes; `infinity` by default.
    send_timeout => pos_integer() | infinity,
    %% When set and closed, a datagram that would start a new connection is
    %% dropped (RFC 9000 lets a server ignore an Initial). Unset, the
    %% listener always accepts.
    accept_gate => accept_gate(),
    %% What the listeners of a pool may start together for clients whose
    %% address is not validated; past it a new client is sent a Retry first
    %% (RFC 9000 §8.1.2). Unset, none ever is.
    unvalidated_budget => unvalidated_budget(),
    %% Counts the datagrams dropped because too much waited for their
    %% connection already.
    dropped_datagrams => atomics:atomics_ref(),
    %% How many listeners the pool has, this one included, as they share what
    %% may wait for their connections (`roadrunner_quic_backlog:crowd/2`); 1
    %% by default.
    listeners => pos_integer(),
    %% Handed to each connection's process (`t:roadrunner_quic_connection:opts/0`).
    conn_opts => roadrunner_quic_connection:opts()
}.

%% A rate shared by the listeners that hold it: a connection moves the time in
%% the atomic one interval on, and may start while that is no more than the
%% burst ahead of the clock (all in monotonic microseconds). Any period then
%% starts one for each interval in it, plus a burst.
-opaque unvalidated_budget() :: {
    atomics:atomics_ref(), Interval :: pos_integer(), Burst :: pos_integer()
}.

%% The Destination Connection IDs last sent a Retry that a listener
%% remembers (`admit_unvalidated/5`).
-define(MAX_RETRIED, 64).

-record(listener, {
    socket :: roadrunner_quic_socket:socket(),
    port :: inet:port_number(),
    %% The process that started (and is linked to) the listener — the pool
    %% supervisor, or a standalone owner. Its `'EXIT'` is a shutdown request.
    parent :: pid(),
    registry :: roadrunner_quic_cid_registry:t(),
    %% What every connection shares (the certificate, ALPN, base transport
    %% parameters, the registry's keys and the stream credit mode).
    settings :: roadrunner_quic_conn_state:settings(),
    cert_store :: roadrunner_quic_cert:store() | undefined,
    handler :: fun((pid()) -> {ok, pid()} | {error, term()}),
    accept_gate :: accept_gate() | undefined,
    %% The second (monotonic) the Stateless Resets counted were sent in, and
    %% how many (RFC 9000 §10.3.3).
    resets = undefined :: undefined | {integer(), non_neg_integer()},
    unvalidated_budget :: unvalidated_budget() | undefined,
    %% What waits for the connections that are behind.
    crowd :: roadrunner_quic_backlog:crowd(),
    dropped_datagrams :: atomics:atomics_ref(),
    conn_opts :: roadrunner_quic_connection:opts(),
    %% The Destination Connection IDs a Retry last answered, newest first, at
    %% most ?MAX_RETRIED.
    retried = [] :: [binary()],
    %% Whether the connections were already asked to close
    %% (`close_connections/1`), so the shutdown that follows does not ask
    %% and wait again.
    connections_told = false :: boolean()
}).

%% =============================================================================
%% API
%% =============================================================================

-doc """
Start a listener bound to `port` (0 picks an ephemeral port, read back with
get_port/1). Returns once the socket is bound, so a bind failure surfaces
synchronously as `{error, _}`.
""".
-spec start_link(opts()) -> {ok, pid()} | {error, term()}.
start_link(Opts) ->
    proc_lib:start_link(?MODULE, init, [Opts]).

-doc "The port the listener is bound to.".
-spec get_port(pid()) -> inet:port_number().
get_port(Pid) ->
    gen_server:call(Pid, get_port).

-doc "Stop the listener and close its socket.".
-spec stop(pid()) -> ok.
stop(Pid) ->
    gen_server:call(Pid, stop).

-doc "A new, open accept gate, to pass as the `accept_gate` opt.".
-spec new_accept_gate() -> accept_gate().
new_accept_gate() ->
    atomics:new(1, [{signed, false}]).

-doc "Close the gate: every listener holding it stops taking new connections.".
-spec close_accept_gate(accept_gate()) -> ok.
close_accept_gate(Gate) ->
    atomics:put(Gate, 1, 1).

-doc """
Have every connection of `Listeners` (a pool's) tell its client the
connection is going away, with a CONNECTION_CLOSE carrying H3_NO_ERROR
(RFC 9114 §5.2), and take no new connection, before the pool stops and
takes them down. The listeners work at once, against one deadline, and
each answers once its connections did or the deadline passed; their
sockets stay open. A listener already gone is skipped.
""".
-spec close_connections([pid()]) -> ok.
close_connections(Listeners) ->
    Deadline = erlang:monotonic_time(millisecond) + ?SHUTDOWN_CLOSE_TIMEOUT,
    Requests = [
        gen_server:send_request(Listener, {close_connections, Deadline})
     || Listener <- Listeners
    ],
    lists:foreach(
        fun(Request) ->
            %% Each answers by the deadline, after a last pass of its
            %% mailbox; the margin covers that pass.
            Wait = max(0, Deadline - erlang:monotonic_time(millisecond)) + 100,
            _ = gen_server:receive_response(Request, Wait),
            ok
        end,
        Requests
    ).

%% =============================================================================
%% Loop
%% =============================================================================

-doc false.
-spec init(opts()) -> no_return().
init(Opts) ->
    try
        start(Opts)
    catch
        %% Its state holds the keys of the pool, which a crash must not print.
        Class:Reason:Stack -> roadrunner_redact:raise(Class, Reason, Stack)
    end.

-spec start(opts()) -> no_return().
start(
    #{
        port := Port,
        cert_chain := CertChain,
        signer := Signer,
        alpn := Alpn,
        transport_params := TransportParams,
        connection_handler := Handler
    } = Opts
) ->
    %% Trap exits and link each spawned connection (in spawn_connection): a
    %% crashed connection's `'EXIT'` reaps its routing rows, and the
    %% listener's own shutdown then tears its connections down (so their
    %% owners and stream workers stop), matching the dep's listener-stop
    %% semantics the drain relies on.
    process_flag(trap_exit, true),
    [Parent | _] = get('$ancestors'),
    ReusePort = maps:get(reuseport, Opts, false),
    SocketOpts = (maps:with([ip, ipv6_v6only], Opts))#{
        active => ?ACTIVE_N, reuseport => ReusePort
    },
    case roadrunner_quic_socket:open(Port, SocketOpts) of
        {ok, Socket} ->
            {ok, {_Ip, BoundPort}} = roadrunner_quic_socket:sockname(Socket),
            proc_lib:set_label({?MODULE, BoundPort}),
            proc_lib:init_ack({ok, self()}),
            %% A pool injects one shared registry; a standalone listener owns its
            %% own. Either way the listener never deletes the table on stop, so a
            %% shared one outlives any single listener.
            Registry =
                case Opts of
                    #{registry := Injected} -> tidy_later(Injected);
                    #{} -> roadrunner_quic_cid_registry:new()
                end,
            Settings = roadrunner_quic_conn_state:settings(
                CertChain,
                Signer,
                Alpn,
                TransportParams,
                roadrunner_quic_cid_registry:reset_key(Registry),
                roadrunner_quic_cid_registry:token_key(Registry),
                maps:get(stream_credit, Opts, on_receipt),
                maps:get(send_stall, Opts, infinity),
                maps:get(send_timeout, Opts, infinity)
            ),
            loop(#listener{
                socket = Socket,
                port = BoundPort,
                parent = Parent,
                registry = Registry,
                settings = Settings,
                cert_store = maps:get(cert_store, Opts, undefined),
                handler = Handler,
                accept_gate = maps:get(accept_gate, Opts, undefined),
                unvalidated_budget = maps:get(unvalidated_budget, Opts, undefined),
                crowd = roadrunner_quic_backlog:crowd(
                    roadrunner_quic_transport_params:initial_max_data(TransportParams),
                    maps:get(listeners, Opts, 1)
                ),
                dropped_datagrams = maps:get(dropped_datagrams, Opts, atomics:new(1, [])),
                conn_opts = maps:get(conn_opts, Opts, #{})
            });
        {error, Reason} ->
            proc_lib:init_ack({error, Reason}),
            exit(normal)
    end.

%% This listener may take the place of one that crashed, whose connections ended
%% with it before they could take their ids out of the shared table.
-spec tidy_later(roadrunner_quic_cid_registry:t()) -> roadrunner_quic_cid_registry:t().
tidy_later(Registry) ->
    _ = erlang:send_after(?TIDY_AFTER, self(), {?MODULE, tidy}),
    Registry.

-spec loop(#listener{}) -> no_return().
loop(#listener{socket = Socket, parent = Parent} = State) ->
    receive
        {?MODULE, tidy} ->
            ok = roadrunner_quic_cid_registry:delete_dead(State#listener.registry),
            loop(State);
        {system, From, Req} ->
            roadrunner_loop_sys:handle_system(Req, From, State, fun loop/1);
        {'$gen_call', From, get_port} ->
            ok = gen_server:reply(From, State#listener.port),
            loop(State);
        {'$gen_call', From, {close_connections, Deadline}} ->
            ok = close_gate(State#listener.accept_gate),
            ok = close_connections(Parent, Deadline),
            ok = gen_server:reply(From, ok),
            loop(State#listener{connections_told = true});
        {'$gen_call', From, stop} ->
            ok = gen_server:reply(From, ok),
            ok = roadrunner_quic_socket:close(Socket),
            exit(normal);
        {'$gen_call', From, _Request} ->
            ok = roadrunner_loop_sys:gen_call_unsupported(From),
            loop(State);
        {'$gen_cast', _Request} ->
            loop(State);
        {'EXIT', Parent, Reason} ->
            %% The (pool supervisor) parent is shutting us down: tell the
            %% clients, close the socket and exit with its reason so our
            %% linked connections are torn down with us (their owners and
            %% stream workers then stop on the loss). A pool stopped through
            %% `roadrunner_quic_listener_sup:stop/1` told them already
            %% (`close_connections/1`), all its listeners within one
            %% deadline: one that did not answer by then is not waited for
            %% again here, as the supervisor stops its listeners one by one.
            %% A pool torn down otherwise has each listener ask and wait in
            %% turn, up to `?SHUTDOWN_CLOSE_TIMEOUT` each.
            ok = shutdown_connections(Parent, State#listener.connections_told),
            ok = roadrunner_quic_socket:close(Socket),
            exit(Reason);
        {'EXIT', _Pid, normal} ->
            %% A linked connection closed: it removed its own routing rows on
            %% the way out (one delete per id), so there is nothing to reap.
            loop(State);
        {'EXIT', Pid, _Reason} ->
            %% A linked connection crashed or was killed (or our teardown
            %% reaped it), leaving its routing rows; drop them. delete_pid keys
            %% on the pid, so it only reaps that connection's ids, at the cost
            %% of a scan of the whole registry.
            ok = roadrunner_quic_cid_registry:delete_pid(State#listener.registry, Pid),
            loop(State);
        Message ->
            loop(handle_message(Message, State))
    end.

-spec shutdown_connections(pid(), boolean()) -> ok.
shutdown_connections(_Parent, true) ->
    ok;
shutdown_connections(Parent, false) ->
    close_connections(Parent, erlang:monotonic_time(millisecond) + ?SHUTDOWN_CLOSE_TIMEOUT).

-spec close_gate(accept_gate() | undefined) -> ok.
close_gate(undefined) ->
    ok;
close_gate(Gate) ->
    close_accept_gate(Gate).

%% Before the listener goes, and its connections with it, each established
%% connection sends its client a CONNECTION_CLOSE with H3_NO_ERROR (RFC 9114
%% §5.2), so the client learns at once that the connection is gone instead
%% of when its idle timeout runs out. The connections are the listener's
%% links other than its parent (the socket's port is one too). They are all
%% asked at once, and each answers once its close is on the socket, which
%% must stay open until then; one that does not answer by `Deadline`, or is
%% gone first, is not waited for further.
-spec close_connections(pid(), integer()) -> ok.
close_connections(Parent, Deadline) ->
    {links, Links} = process_info(self(), links),
    await_shutdowns(
        maps:from_list([shutdown_call(Pid) || Pid <- Links, is_pid(Pid), Pid =/= Parent]),
        Parent,
        Deadline
    ).

%% A `{shutdown, _}` control call, sent without waiting on its answer (see
%% `roadrunner_quic` for the call's shape).
-spec shutdown_call(pid()) -> {reference(), pid()}.
shutdown_call(Conn) ->
    Mon = monitor(process, Conn),
    _ = Conn ! {quic_call, self(), Mon, {shutdown, ?H3_NO_ERROR}},
    {Mon, Conn}.

%% The answers, in whatever order they come: each receive takes the first
%% one in the mailbox, so many connections cost one pass each, not a scan
%% for each in turn. A connection that answered can end before the others
%% do; its normal exit, which the loop would only drop, is dropped here too,
%% so the exits do not pile up ahead of the answers still to come.
-spec await_shutdowns(#{reference() => pid()}, pid(), integer()) -> ok.
await_shutdowns(Pending, _Parent, _Deadline) when map_size(Pending) =:= 0 ->
    ok;
await_shutdowns(Pending, Parent, Deadline) ->
    receive
        {quic_reply, Mon, ok} when is_map_key(Mon, Pending) ->
            true = demonitor(Mon, [flush]),
            await_shutdowns(maps:remove(Mon, Pending), Parent, Deadline);
        {'DOWN', Mon, process, _Conn, _Reason} when is_map_key(Mon, Pending) ->
            await_shutdowns(maps:remove(Mon, Pending), Parent, Deadline);
        {'EXIT', Pid, normal} when Pid =/= Parent ->
            await_shutdowns(Pending, Parent, Deadline)
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        _ = [demonitor(Mon, [flush]) || Mon := _Conn <- Pending],
        ok
    end.

%% A datagram from the active socket is routed; the socket delivers up to
%% `?ACTIVE_N` datagrams before a `passive` notice, at which point we re-arm
%% the whole batch in one syscall. Anything else is a stray message and dropped.
-spec handle_message(term(), #listener{}) -> #listener{}.
handle_message(Message, #listener{socket = Socket} = State) ->
    case roadrunner_quic_socket:from_message(Socket, Message) of
        {ok, Peer, Datagram} ->
            route(Datagram, Peer, State);
        passive ->
            ok = roadrunner_quic_socket:activate(Socket, ?ACTIVE_N),
            State;
        ignore ->
            State
    end.

%% =============================================================================
%% Routing
%% =============================================================================

%% Execute a datagram's routing decision: forward to the owning connection,
%% spawn one for a new client, answer with Version Negotiation or a
%% Stateless Reset, or drop.
-spec route(binary(), {inet:ip_address(), inet:port_number()}, #listener{}) -> #listener{}.
route(Datagram, Peer, #listener{registry = Registry} = State) ->
    case classify(Datagram, Registry) of
        {forward, ConnPid, Backlog} ->
            forward(Datagram, Peer, ConnPid, Backlog, State);
        {spawn, ClientDCID, ClientSCID} ->
            case accepting(State) andalso opens(Datagram, ClientDCID) of
                true -> admit(Datagram, Peer, ClientDCID, ClientSCID, State);
                false -> State
            end;
        {version_negotiation, ClientDCID, ClientSCID} ->
            send_version_negotiation(ClientDCID, ClientSCID, Peer, State);
        {stateless_reset, DCID} ->
            send_stateless_reset(DCID, byte_size(Datagram), Peer, State);
        drop ->
            State
    end.

-spec forward(
    binary(),
    {inet:ip_address(), inet:port_number()},
    pid(),
    roadrunner_quic_backlog:t(),
    #listener{}
) -> #listener{}.
forward(Datagram, Peer, ConnPid, Backlog, #listener{crowd = Crowd} = State) ->
    case roadrunner_quic_backlog:admit(byte_size(Datagram), ConnPid, Backlog, Crowd) of
        ok ->
            _ = ConnPid ! {quic_datagram, Peer, Datagram},
            State;
        {ok, Crowd1} ->
            _ = ConnPid ! {quic_datagram, Peer, Datagram},
            State#listener{crowd = Crowd1};
        {full, Crowd1} ->
            ok = atomics:add(State#listener.dropped_datagrams, 1, 1),
            State#listener{crowd = Crowd1}
    end.

-spec accepting(#listener{}) -> boolean().
accepting(#listener{accept_gate = undefined}) ->
    true;
accepting(#listener{accept_gate = Gate}) ->
    atomics:get(Gate, 1) =:= 0.

%% Whether a client made this Initial: its first packet opens with the keys
%% its Destination Connection ID gives (RFC 9001 §5.2). A packet that does not
%% is discarded (RFC 9000 §5.2: only a valid Initial starts a connection), so
%% it costs a key derivation and one decryption here, and no process and no
%% `max_clients` slot. What it holds is left to the connection: this process
%% serves every client, and a 64 KB datagram of one-byte frames takes
%% milliseconds to decode. Its size is no reason to drop it: a client may send
%% as much as the path takes (RFC 9000 §14.1). The connection opens the
%% datagram again for itself: that keeps every datagram on one path there, for
%% a few microseconds per new connection.
-spec opens(binary(), binary()) -> boolean().
opens(Datagram, DCID) ->
    maybe
        {ok, Packet, _Rest} ?= roadrunner_quic_packet:coalesced_split(Datagram),
        Keys = #{initial => roadrunner_quic_keys:initial_client(DCID)},
        roadrunner_quic_recv:authentic(Packet, ?SCID_LEN, Keys)
    else
        _ -> false
    end.

%% What a new client's Initial gets, by its token. One that validates the
%% client's address starts its connection. An invalid Retry token closes it:
%% the client takes no second Retry, so it would only time out (RFC 9000
%% §8.1.3). Any other token is no token (`token_validates/3`), and such a
%% client starts a connection too, unless `unvalidated_budget` is spent on
%% clients like it: then it is sent a Retry, which costs it a round trip
%% and the server nothing to remember. That keeps Initials sent from
%% addresses that are not the sender's from holding the listener's slots: the
%% connections they start are bounded, and clients at real addresses still
%% get in.
-spec admit(
    binary(), {inet:ip_address(), inet:port_number()}, binary(), binary(), #listener{}
) -> #listener{}.
admit(Datagram, {Ip, _Port} = Peer, DCID, SCID, #listener{registry = Registry} = State) ->
    Token = initial_token(Datagram),
    Now = erlang:system_time(second),
    Opened = with_token_key(Registry, fun(Key) ->
        roadrunner_quic_token:open_retry(Key, Token, Peer, DCID, Now)
    end),
    case Opened of
        {ok, ODCID} ->
            spawn_connection(Datagram, Peer, DCID, SCID, {retry, ODCID}, State);
        invalid ->
            refuse_token(DCID, SCID, Peer, State);
        none ->
            case token_validates(Token, Ip, Registry) of
                true -> spawn_connection(Datagram, Peer, DCID, SCID, true, State);
                false -> admit_unvalidated(Datagram, Peer, DCID, SCID, State)
            end
    end.

%% A client whose first Initial drew a Retry gets one for every further
%% Initial to the same id too: a ClientHello in two datagrams must not have
%% its second half start a connection because the budget had room again in
%% between. The client drops the later ones (RFC 9000 §17.2.5.2) unless the
%% first was lost, and starts over with the token, so that connection would
%% only hold a slot. The kernel gives a client's datagrams to one listener.
-spec admit_unvalidated(
    binary(), {inet:ip_address(), inet:port_number()}, binary(), binary(), #listener{}
) -> #listener{}.
admit_unvalidated(
    Datagram,
    Peer,
    DCID,
    SCID,
    #listener{unvalidated_budget = Budget, retried = Retried} = State
) ->
    case not lists:member(DCID, Retried) andalso take_unvalidated(Budget) of
        true ->
            spawn_connection(Datagram, Peer, DCID, SCID, false, State);
        false ->
            %% Copied, not to keep the datagram it is a view into.
            Retried1 = [binary:copy(DCID) | lists:sublist(Retried, ?MAX_RETRIED - 1)],
            send_retry(DCID, SCID, Peer, State#listener{retried = Retried1})
    end.

-doc """
A budget for listeners to share: no more than `Count` connections, burst
included, in any `Period` milliseconds.
""".
-spec new_unvalidated_budget(pos_integer(), pos_integer()) -> unvalidated_budget().
new_unvalidated_budget(Count, Period) ->
    %% A fifth of the period as burst, over six fifths of `Period / Count` for
    %% each, adds up to `Count`.
    Interval = max(1, Period * 1200 div Count),
    Ref = atomics:new(1, []),
    ok = atomics:put(Ref, 1, erlang:monotonic_time(microsecond)),
    {Ref, Interval, max(Interval, Period * 200)}.

-spec take_unvalidated(unvalidated_budget() | undefined) -> boolean().
take_unvalidated(undefined) ->
    true;
take_unvalidated({Ref, _Interval, _Burst} = Budget) ->
    take_unvalidated(Budget, erlang:monotonic_time(microsecond), atomics:get(Ref, 1)).

%% Take one from the budget at `Now`, its atomic last seen at `Seen`: another
%% listener that moved it since makes this one look again.
-doc false.
-spec take_unvalidated(unvalidated_budget(), integer(), integer()) -> boolean().
take_unvalidated({Ref, Interval, Burst} = Budget, Now, Seen) ->
    case max(Seen, Now) + Interval of
        Next when Next - Now > Burst ->
            false;
        Next ->
            case atomics:compare_exchange(Ref, 1, Seen, Next) of
                ok -> true;
                Moved -> take_unvalidated(Budget, Now, Moved)
            end
    end.

%% The token of a datagram's Initial, empty when it carries none (or one too
%% long to be ours).
-spec initial_token(binary()) -> binary().
initial_token(Datagram) ->
    case roadrunner_quic_packet:initial_token(Datagram) of
        {ok, Token} -> Token;
        error -> <<>>
    end.

%% RFC 9000 §8.1.2, §17.2.5: the client is to send its Initial again, with
%% the token, to the fresh id the Retry comes from. Everything the server
%% needs then is in the token.
-spec send_retry(
    binary(), binary(), {inet:ip_address(), inet:port_number()}, #listener{}
) -> #listener{}.
send_retry(ClientDCID, ClientSCID, {Ip, Port} = Peer, #listener{socket = Socket} = State) ->
    RetrySCID = crypto:strong_rand_bytes(?SCID_LEN),
    Token = with_token_key(State#listener.registry, fun(Key) ->
        roadrunner_quic_token:new_retry(Key, Peer, RetrySCID, ClientDCID)
    end),
    Retry = roadrunner_quic_packet:encode_retry(ClientSCID, RetrySCID, ClientDCID, Token),
    _ = roadrunner_quic_socket:send(Socket, Ip, Port, Retry),
    State.

%% Close with INVALID_TOKEN (RFC 9000 §8.1.3) without a connection to do it:
%% one Initial of the 1200 bytes the client's had at least, so it amplifies
%% nothing.
-spec refuse_token(
    binary(), binary(), {inet:ip_address(), inet:port_number()}, #listener{}
) -> #listener{}.
refuse_token(ClientDCID, ClientSCID, {Ip, Port}, #listener{socket = Socket} = State) ->
    Code = roadrunner_quic_error:code_int(invalid_token),
    Close = #quic_entry{
        frames = [{connection_close, transport, Code, 0, <<>>}],
        keys = roadrunner_quic_keys:initial_server(ClientDCID),
        pn = 0
    },
    {Datagram, _Sent} = roadrunner_quic_send:datagram(
        #{initial => Close}, ClientSCID, crypto:strong_rand_bytes(?SCID_LEN)
    ),
    _ = roadrunner_quic_socket:send(Socket, Ip, Port, Datagram),
    State.

%% RFC 9000 §17.2.1: a Version Negotiation packet lists the versions the server
%% supports and echoes the client's connection ids swapped (our destination id
%% is the client's source id, our source id is the client's destination id) so
%% the client accepts it. It consumes the whole datagram; exactly one is sent
%% per received datagram.
-spec send_version_negotiation(
    binary(), binary(), {inet:ip_address(), inet:port_number()}, #listener{}
) -> #listener{}.
send_version_negotiation(ClientDCID, ClientSCID, {Ip, Port}, #listener{socket = Socket} = State) ->
    Datagram = roadrunner_quic_packet:encode_version_negotiation(
        ClientSCID, ClientDCID, ?SUPPORTED_VERSIONS
    ),
    _ = roadrunner_quic_socket:send(Socket, Ip, Port, Datagram),
    State.

%% RFC 9000 §10.3: answer a short-header packet for a connection we do not
%% have with a Stateless Reset carrying the token of its Destination
%% Connection ID under the registry's reset key, the token a connection that
%% issued the id announced. Every reset is smaller than the packet that drew
%% it (§10.3.3 MUST, so two endpoints cannot loop, and far below the
%% three-times amplification bound, §10.3), and past ?RESET_LIMIT a second
%% none is sent.
-spec send_stateless_reset(
    binary(), pos_integer(), {inet:ip_address(), inet:port_number()}, #listener{}
) -> #listener{}.
send_stateless_reset(DCID, Size, {Ip, Port}, #listener{resets = Resets} = State) ->
    case reset_budget(erlang:monotonic_time(second), Resets) of
        {ok, Resets1} ->
            #listener{socket = Socket, registry = Registry} = State,
            Token = roadrunner_quic_cid_registry:reset_token(
                roadrunner_quic_cid_registry:reset_key(Registry), DCID
            ),
            Reset = roadrunner_quic_packet:encode_stateless_reset(Token, reset_size(Size)),
            _ = roadrunner_quic_socket:send(Socket, Ip, Port, Reset),
            State#listener{resets = Resets1};
        exhausted ->
            State
    end.

%% The size of the Stateless Reset answering a packet of `Trigger` bytes
%% (more than ?MIN_STATELESS_RESET): one byte shorter up to 43 bytes (RFC
%% 9000 §10.3 SHOULD), otherwise a random size from 43 bytes to the smaller
%% of ?MAX_STATELESS_RESET and one byte short of the trigger, so its size
%% does not mark it either (§10.3.3).
-doc false.
-spec reset_size(pos_integer()) -> pos_integer().
reset_size(Trigger) when Trigger =< 43 ->
    Trigger - 1;
reset_size(Trigger) ->
    Max = min(Trigger - 1, ?MAX_STATELESS_RESET),
    42 + rand:uniform(Max - 42).

%% Count one more Stateless Reset sent in second `Now`: allowed while fewer
%% than ?RESET_LIMIT went out in it (RFC 9000 §10.3.3).
-doc false.
-spec reset_budget(integer(), undefined | {integer(), non_neg_integer()}) ->
    {ok, {integer(), non_neg_integer()}} | exhausted.
reset_budget(Now, {Now, Count}) when Count < ?RESET_LIMIT ->
    {ok, {Now, Count + 1}};
reset_budget(Now, {Now, _Count}) ->
    exhausted;
reset_budget(Now, _Resets) ->
    {ok, {Now, 1}}.

%% Decide a datagram's fate from its connection ids and the routing table (a
%% pure decision given the table): `{forward, Pid, Backlog}` to the owning connection,
%% `{spawn, DCID, SCID}` for a QUIC v1 Initial (at the RFC 9000 §14.1 1200-byte
%% floor) to an unknown id (carrying the client's source id, which the server's
%% replies address per §7.2), `{version_negotiation, DCID, SCID}` for an unsupported
%% version at that floor (RFC 9000 §5.2.2), `{stateless_reset, DCID}` for a
%% short-header packet to an unknown id large enough to answer (§10.3), or
%% `drop` otherwise: a malformed packet, a short header too small to answer, a
%% v1 Initial below the floor, or an unsupported-version packet below it (a
%% server MUST discard those). A short header to an unknown id whose last 16
%% bytes are a client's stateless reset token is forwarded to the
%% connection holding it, which checks it (§10.3.1). The forward path is
%% size-unconditional; the owning connection enforces §14.1 on its own
%% received Initials.
-doc false.
-spec classify(binary(), roadrunner_quic_cid_registry:t()) ->
    {forward, pid(), roadrunner_quic_backlog:t()}
    | {spawn, binary(), binary()}
    | {version_negotiation, binary(), binary()}
    | {stateless_reset, binary()}
    | drop.
classify(Datagram, Registry) ->
    case roadrunner_quic_packet:dcid(Datagram, ?SCID_LEN) of
        {ok, DCID} ->
            case roadrunner_quic_cid_registry:lookup(Registry, DCID) of
                {ok, ConnPid, Backlog} -> {forward, ConnPid, Backlog};
                error -> classify_unrouted(Datagram, DCID, Registry)
            end;
        {error, _Reason} ->
            %% A datagram whose routable connection id could not be read: a
            %% short header shorter than the fixed id length, or a long header
            %% carrying a connection id longer than v1 allows. It is no known
            %% connection and no v1 Initial, but an unsupported-version long
            %% header still triggers Version Negotiation (connection-id length
            %% must not gate that decision, RFC 9000 §17.2.1).
            maybe_version_negotiation(Datagram)
    end.

%% An unknown destination id at the §14.1 floor: a v1 Initial starts a
%% connection; anything else falls through to the Version Negotiation check. The
%% client's source id is read alongside the routing id: the server addresses its
%% replies with it (RFC 9000 §7.2), distinct from the client's destination id
%% (which derives the Initial keys and echoes as original_destination_connection_id).
%% A floor-sized v1 Initial always carries both ids, so long_header_info succeeds.
-spec classify_unrouted(binary(), binary(), roadrunner_quic_cid_registry:t()) ->
    {forward, pid(), roadrunner_quic_backlog:t()}
    | {spawn, binary(), binary()}
    | {version_negotiation, binary(), binary()}
    | {stateless_reset, binary()}
    | drop.
classify_unrouted(<<0:1, _:7, _/binary>> = Datagram, DCID, Registry) ->
    classify_short(Datagram, DCID, Registry);
classify_unrouted(Datagram, DCID, _Registry) ->
    case is_v1_initial(Datagram) andalso byte_size(Datagram) >= ?MIN_INITIAL_DATAGRAM of
        true ->
            {ok, _Version, _DCID, SCID} = roadrunner_quic_packet:long_header_info(Datagram),
            {spawn, DCID, SCID};
        false ->
            maybe_version_negotiation(Datagram)
    end.

%% A short header to no connection id we route (RFC 9000 §10.3.1): its last
%% 16 bytes may be the stateless reset token of a client that has lost its
%% state, whose reset carries random bytes where our id would be, so the
%% connection holding that token gets it. Any other one large enough draws a
%% Stateless Reset of ours; one too small to hold a reset is no valid packet
%% (§10.3) and is dropped.
-spec classify_short(binary(), binary(), roadrunner_quic_cid_registry:t()) ->
    {forward, pid(), roadrunner_quic_backlog:t()} | {stateless_reset, binary()} | drop.
classify_short(Datagram, DCID, Registry) when byte_size(Datagram) >= ?MIN_STATELESS_RESET ->
    Skip = byte_size(Datagram) - ?RESET_TOKEN_LEN,
    <<_:Skip/binary, Tail/binary>> = Datagram,
    case roadrunner_quic_cid_registry:lookup_reset(Registry, Tail) of
        {ok, ConnPid, Backlog} -> {forward, ConnPid, Backlog};
        error when byte_size(Datagram) > ?MIN_STATELESS_RESET -> {stateless_reset, DCID};
        error -> drop
    end;
classify_short(_Datagram, _DCID, _Registry) ->
    drop.

%% RFC 9000 §5.2.2: answer an unsupported-version long header (one we cannot
%% serve, and which is not itself a Version Negotiation packet, version 0) with
%% Version Negotiation, provided the datagram is at the 1200-byte floor; a
%% server MUST drop smaller such packets, and short headers never negotiate.
-spec maybe_version_negotiation(binary()) -> {version_negotiation, binary(), binary()} | drop.
maybe_version_negotiation(Datagram) when byte_size(Datagram) >= ?MIN_INITIAL_DATAGRAM ->
    case roadrunner_quic_packet:long_header_info(Datagram) of
        {ok, Version, DCID, SCID} when
            Version =/= 0, Version =/= ?QUIC_V1
        ->
            {version_negotiation, DCID, SCID};
        _ ->
            drop
    end;
maybe_version_negotiation(_Datagram) ->
    drop.

-spec is_v1_initial(binary()) -> boolean().
is_v1_initial(<<1:1, _Fixed:1, 0:2, _TypeSpecific:4, Version:32, _/binary>>) ->
    Version =:= ?QUIC_V1;
is_v1_initial(_Datagram) ->
    false.

%% What the connections share, with the certificate as it is now.
-spec settings(#listener{}) -> roadrunner_quic_conn_state:settings().
settings(#listener{settings = Settings, cert_store = undefined}) ->
    Settings;
settings(#listener{settings = Settings, cert_store = Store}) ->
    {Leaf, Chain, Signer} = roadrunner_quic_cert:current(Store),
    roadrunner_quic_conn_state:with_certificate([Leaf | Chain], Signer, Settings).

%% Spawn a connection for a new client and feed it its first Initial, in the
%% order the handshake depends on: spawn -> link -> register both connection
%% ids -> run the handler for the owner -> install the owner synchronously ->
%% feed. `ClientSCID` is the client's source id; the connection addresses its
%% replies with it (RFC 9000 §7.2), while `ClientDCID` is the routing id (also
%% the Initial-key and original_destination_connection_id anchor).
-spec spawn_connection(
    binary(),
    {inet:ip_address(), inet:port_number()},
    binary(),
    binary(),
    roadrunner_quic_conn_state:validated(),
    #listener{}
) ->
    #listener{}.
spawn_connection(
    Datagram,
    Peer,
    ClientDCID,
    ClientSCID,
    Validated,
    #listener{socket = Socket, registry = Registry, handler = Handler} = State
) ->
    Settings = settings(State),
    ServerSCID = crypto:strong_rand_bytes(?SCID_LEN),
    Backlog = roadrunner_quic_backlog:new(),
    Start = fun() ->
        roadrunner_quic_connection:start(
            Socket,
            Registry,
            Settings,
            Peer,
            ClientDCID,
            ServerSCID,
            ClientSCID,
            Validated,
            Backlog,
            State#listener.conn_opts
        )
    end,
    Go = fun(ConnPid) ->
        true = link(ConnPid),
        ok = roadrunner_quic_cid_registry:register_pair(
            Registry, ClientDCID, ServerSCID, ConnPid, Backlog
        ),
        ok = install_owner(ConnPid, Handler),
        forward(Datagram, Peer, ConnPid, Backlog, State)
    end,
    %% Without a process to spare it is as if the datagram had been lost: the client
    %% sends it again.
    roadrunner_conn:start_process(Start, Go, State).

%% The key address validation tokens are sealed under.
-spec with_token_key(roadrunner_quic_cid_registry:t(), fun((<<_:256>>) -> Result)) -> Result.
with_token_key(Registry, Fun) ->
    roadrunner_redact:with_secret(roadrunner_quic_cid_registry:token_key(Registry), Fun).

%% RFC 9000 §8.1.3: whether the Initial's NEW_TOKEN token validates the client's
%% address: one of ours, sealed for the IP the datagram came from, still
%% within its lifetime, and not spent before (§8.1.4: replay MUST be
%% prevented or limited). Any other token, including one this server cannot
%% open after losing its secret, is no token at all: the connection goes on
%% unvalidated rather than failing.
-spec token_validates(binary(), inet:ip_address(), roadrunner_quic_cid_registry:t()) -> boolean().
token_validates(<<>>, _Ip, _Registry) ->
    false;
token_validates(Token, Ip, Registry) ->
    maybe
        Now = erlang:system_time(second),
        {ok, Id} ?=
            with_token_key(Registry, fun(Key) ->
                roadrunner_quic_token:open(Key, Token, Ip, Now)
            end),
        roadrunner_quic_cid_registry:spend_token(
            Registry, Id, roadrunner_quic_token:oldest(Now)
        )
    else
        _ -> false
    end.

%% Run the connection_handler to get the application owner and install it
%% synchronously. On a refusal (e.g. {error, max_clients}) the owner is simply
%% not installed; the connection will idle out (graceful refusal is a later
%% slice).
-spec install_owner(pid(), fun((pid()) -> {ok, pid()} | {error, term()})) -> ok.
install_owner(ConnPid, Handler) ->
    case Handler(ConnPid) of
        {ok, Owner} when is_pid(Owner) ->
            set_owner_sync(ConnPid, Owner);
        {error, no_process} ->
            %% Logged already, once for all of them.
            ok;
        {error, Reason} ->
            logger:warning(#{what => quic_connection_handler_refused, reason => Reason}),
            ok
    end.

%% The synchronous set_owner round-trip (mirrors the connection's control-call
%% wire): the connection records the owner before any datagram drives the
%% handshake, so the {connected, _} event cannot race ahead of ownership. A
%% private monitor guards against the connection dying before it replies (e.g.
%% a crash in its init): without it the loop would block here forever, which in
%% a pool is a silent loss of one listener. The connection's id rows are reaped
%% by the loop's own monitor (set in spawn_connection), so the abort here only
%% skips the now-moot ownership install.
-spec set_owner_sync(pid(), pid()) -> ok.
set_owner_sync(ConnPid, Owner) ->
    MonRef = monitor(process, ConnPid),
    _ = ConnPid ! {quic_call, self(), MonRef, {set_owner, Owner}},
    receive
        {quic_reply, MonRef, ok} ->
            _ = demonitor(MonRef, [flush]),
            ok;
        {'DOWN', MonRef, process, ConnPid, _Reason} ->
            ok
    end.
