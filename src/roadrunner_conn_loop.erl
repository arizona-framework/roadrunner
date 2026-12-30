-module(roadrunner_conn_loop).
-moduledoc false.

-include("roadrunner_proto_opts.hrl").
-include("roadrunner_request.hrl").
-include("roadrunner_crash.hrl").
-include("roadrunner_body_reader.hrl").

%% Tail-recursive per-connection process for HTTP/1.1.
%%
%% The lifecycle (`awaiting_shoot → reading_request → reading_body →
%% dispatching → finishing → loop or close`) is expressed as direct
%% function calls between phase functions. No `gen_statem` dispatch,
%% no per-request timer arms in the steady state.
%%
%% ## Recv paths
%%
%% Waiting for the **first byte** of a request (`recv_idle/3`) is
%% active-mode: `{active, once}` + `receive`, parked until bytes, a close
%% or a drain arrive. A conn can sit here for the whole keep-alive
%% window, so it must cost nothing while it does — and a drain is seen
%% the moment it is sent. The deadline rides the receive's own `after`,
%% so there is still no `start_timer` / `cancel_timer` per request.
%%
%% Reading the **rest of a request already in flight** is **passive
%% recv** — `gen_tcp:recv(Socket, 0, ChunkTimeout)`, which bypasses
%% `gen_tcp_socket`'s gen_statem dispatch (saves ~7 % CPU on the hot
%% path: `gen:do_call/4`, `recv_data_deliver/4`, `gen_statem:loop/3`,
%% `nif_getopt/3`). Passive recv cannot see the mailbox, so it wakes
%% every `roadrunner_conn:drain_check_interval_ms/0` (100 ms) to look
%% for a drain; that only applies mid-request, where the peer is already
%% sending and a graceful drain would let the request finish regardless.
%% The body read in `roadrunner_conn:recv_body_chunk/4` is the same
%% shape for the same reason.
%%
%% Keeping the poll off the idle path matters because its cost scales
%% with *connections* rather than requests: 1024 idle keep-alive conns
%% polling at 100 ms burned ~1.2 cores doing nothing, which is invisible
%% at saturation but dominates a mostly-idle server.
%%
%% When the listener sets `hibernate_after => Ms > 0`, the first-byte
%% wait instead uses `recv_active/4`, whose `after Ms` clause has
%% a window to call `erlang:hibernate/3` between keep-alive iterations so
%% the conn's heap GCs and shrinks — only `receive` supports hibernation;
%% passive recv blocks the process inside a NIF.
%%
%% ## Phase introspection vs hot-path cost
%%
%% The label set on the conn process via `proc_lib:set_label/1` is
%% written **at most twice per conn** on plain TCP, three times on TLS:
%% once at `init_loop` time (`{roadrunner_conn, awaiting_shoot,
%% ListenerName}`), once more on a TLS listener when `shoot` starts the
%% handshake (`{roadrunner_conn, tls_handshake, ListenerName}` — the one
%% pre-serve phase that can park for up to `tls_handshake_timeout` on a
%% silent peer, so an `observer` snapshot must tell it apart from a conn
%% that was never shot), and once in `refine_conn_label/2`, which
%% rewrites it to include the peer. The phases AFTER that (read_request,
%% read_body, dispatching, finishing) run in microseconds on the happy
%% path — too fast for an operator's `observer` snapshot to catch a
%% specific phase anyway. Per-phase label updates measured ~1.2 % CPU on
%% hello (4 writes/req, each touching the process dictionary) and
%% contributed to run-to-run variance. Stuck conns still surface via the
%% conn-entry label and the `reading_request` idle window (where
%% hibernation parks the process).
%%
%% ## Stability features preserved
%%
%% Drain via registry broadcast, slot tracking via atomics, full event
%% pairing (`request_start` then `request_stop | request_exception` on
%% one span), HEAD body suppression, `Expect: 100-continue`,
%% anti-Slowloris rate-check on the request-read phase, all five
%% response shapes (buffered, `{stream, ...}`, `{loop, ...}`,
%% `{sendfile, ...}`, `{websocket, ...}`).

-export([start/2]).

%% Internal entries, invoked via `proc_lib:spawn_opt/4` and via
%% `erlang:hibernate/3`. Must stay exported so the runtime can
%% re-enter them after wake-from-hibernate.
-export([init_loop/2, recv_request_bytes_hib/3, sniff_recv_hib/3]).

%% The bytes of queued pipelined responses that have them written before
%% the burst is over (`queue_response/3`), and what each counts toward it
%% beside its body, for its head: about 128 responses without a body are a
%% write too.
-define(FLUSH_SIZE, 65536).
-define(HEAD_SIZE, 512).

%% How long `ssl` may take to close the socket of a failed handshake. It takes
%% at most 5 s for its alert and 5 s more for the client to close.
-define(TLS_CLOSE_TIMEOUT, 15000).

%% What an HTTP/1.x client reads from a listener without `http1`.
-define(NO_HTTP1,
    ~"HTTP/1.1 is not enabled on this port. Use HTTP/2: over TLS, offer h2 with ALPN; without TLS, start with the HTTP/2 connection preface.\n"
).

%% What the connection decides once, when it is shot, and never changes:
%% the socket, the listener options it reads per request, and what it
%% resolved for its peer. Kept apart from `#loop_state{}` so each update
%% of that record copies one field for all of them.
-record(h1_cfg, {
    socket :: roadrunner_transport:socket(),
    proto_opts :: roadrunner_conn:proto_opts(),
    listener_name :: atom(),
    %% The event handler's span from `roadrunner_event:listener_accept/2`,
    %% fired once the peer is settled. Paired with `listener_conn_close`
    %% in `exit_clean/5`.
    conn_span :: roadrunner_event_handler:span(),
    peer :: roadrunner_event_handler:peer(),
    %% What the process dictionary held before the first request
    %% (`roadrunner_leftovers:forget/1`).
    kept :: roadrunner_leftovers:kept(),
    %% The connection queries each request carries (`roadrunner_req:sockname/1`
    %% and the rest), built once per connection.
    conn_info :: roadrunner_req:conn_info(),
    scheme = http :: http | https,
    %% Conn-stable values pulled from `proto_opts` once at `shoot`
    %% time so the per-request hot path doesn't re-`maps:get` them.
    %% Saves ~8 hash lookups per request.
    requests_counter :: atomics:atomics_ref() | undefined,
    dispatch :: roadrunner_conn:dispatch() | undefined,
    middlewares = [] :: roadrunner_middleware:middlewares(),
    max_content_length = 0 :: non_neg_integer(),
    max_keep_alive_requests = infinity :: roadrunner_listener:request_cap(),
    %% Read-phase deadlines: `request_timeout` for the first request on a
    %% fresh conn, `keep_alive_timeout` for keep-alive loop-backs. Picked
    %% by `phase_timeout/1` per `phase`.
    request_timeout = 0 :: non_neg_integer(),
    keep_alive_timeout = 0 :: non_neg_integer(),
    %% `auto` reads the full body synchronously; `manual` builds a
    %% body_reader the handler pulls from. Drives `read_body_phase/3`.
    body_buffering = auto :: roadrunner_listener:body_buffering(),
    %% Precomputed `Alt-Svc` value (h3 co-serving), or `undefined`.
    %% Prepended to every response, by `roadrunner_http1:response/4` for
    %% the keep-alive shapes and `roadrunner_http:auto_headers/2` for
    %% stream / loop.
    alt_svc = undefined :: binary() | undefined,
    %% HTTP/1 inbound size limits as the
    %% `{max_request_line, max_header_line, max_header_block, max_header_count}`
    %% tuple `roadrunner_http1:parse_request/2` takes. Cached from the
    %% `http1_*` proto_opts keys at `shoot` (defaults match the parser's
    %% own `?MAX_*` macros).
    http1_limits = {8192, 8192, 10240, 100} ::
        {pos_integer(), pos_integer(), pos_integer(), pos_integer()},
    %% Anti-slowloris on the request-read phase, cached from
    %% `proto_opts.min_bytes_per_second` at `shoot`. When > 0,
    %% `recv_passive/3` closes the conn if the bytes received since
    %% `#loop_state.recv_phase_start` average below it after a 1 s grace
    %% (matches `roadrunner_conn:rate_ok/3`).
    min_rate = 0 :: non_neg_integer(),
    %% Per-peer rate-limit guard resolved from `proto_opts` + peer once at
    %% `shoot` (`undefined` when off — the common case, a single branch in
    %% `dispatch_phase/3`).
    rate_limit = undefined :: roadrunner_conn:rate_limit_state(),
    %% The `real_ip` trust config when the peer is a trusted proxy, decided
    %% once per connection (`roadrunner_real_ip:peer_trust/2`); `undefined`
    %% otherwise, the common case, so the request path resolves nothing.
    real_ip = undefined :: roadrunner_real_ip:trust()
}).

%% Loop-state record carried through every phase. Allocated once on
%% the transition out of `awaiting_shoot` and pattern-matched (not
%% reconstructed) thereafter, so the per-request hot path stays
%% allocation-light.
-record(loop_state, {
    %% The connection's fixed settings, see `#h1_cfg{}`.
    cfg :: #h1_cfg{},
    %% `first` for the first request on a fresh conn; `keep_alive` for
    %% subsequent loop-back iterations. Drives the timeout selection
    %% (request_timeout vs keep_alive_timeout) and the silent-vs-408
    %% behavior in `recv_request_bytes/3`'s `after` clause.
    phase = first :: first | keep_alive,
    %% Cumulative successfully-served requests on this conn. Bumped
    %% in `run_pipeline/4` after each successful dispatch; checked in
    %% `finishing_phase/3` against `max_keep_alive_requests`.
    requests_served = 0 :: non_neg_integer(),
    %% Bytes received but not yet parsed. Empty on first iteration;
    %% populated mid-recv when `parse_request/1` returns `{more, _}`,
    %% AND on the keep-alive loop-back when a prior request's body
    %% drain leaves post-body bytes (RFC 9112 §9.3.2 pipelining).
    buffered = <<>> :: binary(),
    %% Pre-generated `request_id`s. Filled lazily (on first request)
    %% by `roadrunner_conn:generate_request_id/1` — 256 random bytes
    %% hex-encoded per batch, 16 characters sliced per request. Empty
    %% buffer triggers a refill. Threaded via the loop_state to
    %% avoid process-dictionary writes.
    req_id_buffer = <<>> :: binary(),
    %% `{Idle, Max}` while the socket still reads with its small
    %% `idle_recv_buffer`: the first body with more than `Idle` bytes still
    %% to come grows it to `Max` for good (`grow_buffer/3`), and a request
    %% head larger than `Idle` grows it to `?HEAD_RECV_BUFFER`
    %% (`grow_for_head/1`), which becomes the new `Idle`. `undefined` once
    %% grown to `Max`, or when the listener has nothing to grow.
    grow_buffer = undefined :: {pos_integer(), pos_integer()} | undefined,
    %% `{Floor, Least, Base, Cap}`: the `min_heap_size` this process keeps
    %% between requests (`Floor`), at least `Least` once it has served one
    %% and raised towards `Cap` to the heap its requests need
    %% (`raise_heap_floor/1`), and dropped back to `Base` before it
    %% hibernates or runs a WebSocket session (`reset_heap_floor/1`).
    %% `undefined` when the listener's `handler_spawn.heap_floor` is `false`.
    heap_floor = undefined ::
        {pos_integer(), pos_integer(), pos_integer(), pos_integer()} | undefined,
    %% How `recv_request_bytes/3` waits for bytes: the socket's read mode
    %% (`read_mode/2`), paired with `proto_opts.hibernate_after` when that
    %% is set. `once` arms the socket before each request and reads the
    %% rest of one passively; with hibernation the whole request is read
    %% in `receive`. `N` arms it with `{active, N}` once per connection,
    %% takes every read from the mailbox, and arms it again on the passive
    %% message, so a request costs no socket call: on TLS each is a call
    %% into the TLS connection process. Writer-owned responses get a
    %% passive socket (`disarm/1`). One field for both keeps the record,
    %% copied on every update, at its size: an extra field measured as a
    %% higher GC share and fewer requests per second on plain TCP.
    recv_mode = once :: recv_mode(),
    %% The request-read window `#h1_cfg.min_rate` is checked against.
    %% `recv_phase_bytes` is reset at every `read_request_phase` entry, to 0
    %% or to a pipelined leftover's size. The window opens at the first byte
    %% of that request (per-request window, idle keep-alive gap excluded). A
    %% head that comes whole, the usual one, needs none, so the clock is only
    %% read for it once a head turns out to be incomplete (`anchored/2`).
    %% `over` once the one read after the request's deadline is made
    %% (`recv_passive/3`).
    recv_phase_start = undefined :: integer() | undefined | over,
    recv_phase_bytes = 0 :: non_neg_integer(),
    %% The listener's in-flight ceiling, which an HTTP/1 request joins only
    %% in `shed` overload mode (`undefined` otherwise, the common case, a
    %% single branch per request). `idle` between requests, `held` from the
    %% slot's acquire in `admit/4` until the request ends, so an exit path
    %% knows whether it has a slot to hand back. A request to a route with
    %% its own `max_concurrent_requests` wraps it in `route` for as long as
    %% it holds the route's slot, so the record keeps its size.
    request_slot = undefined :: request_slot(),
    %% Encoded buffered responses queued while the keep-alive loop spins
    %% on pipelined requests already sitting in `buffered`, written in
    %% ONE send by `flush_out/1` the moment the loop is about to touch
    %% the socket (next-request recv, an interim 100, a body drain, a
    %% writer-owned response, an error send) or exit, or once they come to
    %% `?FLUSH_SIZE` bytes. Non-empty only between a queued response and
    %% that next write.
    out = [] :: iodata(),
    %% About how many bytes `out` holds (its bodies, and `?HEAD_SIZE` for
    %% each head), so its send does not measure it again
    %% (`roadrunner_transport:send/3`).
    out_size = 0 :: non_neg_integer()
}).

-type recv_mode() ::
    roadrunner_listener:active() | {roadrunner_listener:active(), pos_integer()}.

-type request_slot() ::
    undefined
    | {
        idle | held,
        pos_integer(),
        counters:counters_ref(),
        atomics:atomics_ref(),
        roadrunner_conn:overload()
    }
    | {route, roadrunner_route_keeper:ceiling(), roadrunner_route_keeper:token(), request_slot()}.

%% Idle ms before the conn hibernates (the listener's `hibernate_after`),
%% `infinity` for never.
-type hibernate_after() :: roadrunner_listener:wait_ms().

%% A WebSocket upgrade that left the loop (`dispatch_websocket/5`): the
%% session to run after its 101, or the status it was refused with, each
%% with the state its queued responses were flushed from, or the crash of
%% options it could not run with, with the state as it was, since nothing
%% was sent.
-type ws_upgrade() ::
    {ws_upgrade, roadrunner_ws_session:run(), #loop_state{}}
    | {ws_rejected, roadrunner_http:status(), #loop_state{}}
    | {ws_crashed, error | exit | throw, term(), erlang:stacktrace(), #loop_state{}}.

%% A response whose bytes could not be built (`dispatch_response/4`): the
%% crash, with the state to answer it from, before any of it was sent.
-type response_crashed() ::
    {response_crashed, error | exit | throw, term(), erlang:stacktrace(), #loop_state{}}.

-type writer_crashed() ::
    {writer_crashed, error | exit | throw, term(), erlang:stacktrace(), #loop_state{}}.

%% How a connection reads its first HTTP/1.1 request head: `read_now` when
%% its acceptor found its socket holding more than an ordinary first
%% request (`read_sent/2`), `wait` otherwise.
-type first_read() :: wait | read_now.

-spec start(roadrunner_transport:socket(), roadrunner_conn:proto_opts()) ->
    {ok, pid()}.
start(Socket, #proto_opts{handler_spawn_opts = SpawnOpts} = ProtoOpts0) ->
    %% Its own in-flight cell when the ceiling is finite, created here so
    %% the drain-registry row the listener's reaper reads carries it.
    ProtoOpts = roadrunner_conn:with_slot_cell(ProtoOpts0),
    %% Unlinked from the acceptor, so a single-conn crash never reaches the
    %% acceptor pool. Spawned without an init-ack wait: the acceptor hands
    %% the socket over (`controlling_process` then `! shoot`) and goes back
    %% to `accept` without waiting for this process to be scheduled. It is
    %% registered for drain here, in the acceptor, so a drain that begins
    %% before the new process first runs still reaches it.
    Pid = proc_lib:spawn_opt(?MODULE, init_loop, [Socket, ProtoOpts], SpawnOpts),
    ok = roadrunner_conn:register_for_drain(Pid, ProtoOpts),
    {ok, Pid}.

-doc false.
-spec init_loop(roadrunner_transport:socket(), roadrunner_conn:proto_opts()) ->
    no_return().
init_loop(Socket, #proto_opts{listener_name = ListenerName} = ProtoOpts) ->
    proc_lib:set_label({roadrunner_conn, awaiting_shoot, ListenerName}),
    %% The state of the connection, HTTP/2's too, holds requests, which a
    %% crash must not print. Hibernation drops this `try`, so each function
    %% that a hibernated process wakes in has its own.
    try
        awaiting_shoot(Socket, ProtoOpts, ListenerName)
    catch
        Class:Reason:Stack when ?IS_CRASH(Class, Reason) ->
            roadrunner_redact:crash(Class, Reason, Stack)
    end.

-spec awaiting_shoot(roadrunner_transport:socket(), roadrunner_conn:proto_opts(), atom()) ->
    no_return().
awaiting_shoot(Socket0, ProtoOpts, ListenerName) ->
    receive
        shoot ->
            shot(Socket0, ProtoOpts, ListenerName, wait);
        {shoot, read_now} ->
            %% The acceptor found the socket holding more than an ordinary
            %% first request: its client sent a large request before the
            %% connection was taken (`roadrunner_acceptor`).
            shot(Socket0, ProtoOpts, ListenerName, read_now);
        {roadrunner_drain, _Deadline} ->
            %% Drain before `shoot` — no telemetry was fired yet (accept
            %% pairs with `shoot`), so no listener_conn_close either. Just
            %% close the socket and release the slot. A TLS handshake has not
            %% begun, so `ssl` would close nothing: `refuse/1` does.
            ok = roadrunner_transport:refuse(Socket0),
            ok = roadrunner_conn:leave(roadrunner_conn:close_opts(ProtoOpts)),
            exit(normal);
        _Stray ->
            %% Stray-msg tolerance — gen_statem drops unmatched info events
            %% silently; we do the same so a buggy library can't crash the
            %% conn with a typo'd message.
            awaiting_shoot(Socket0, ProtoOpts, ListenerName)
    end.

%% Socket ownership has just transferred from the acceptor. Three things
%% happen before the first request is read, in this order. If the
%% listener enabled the PROXY protocol, the header an L4 balancer
%% prepended is read off the raw stream first, because it arrives in
%% plaintext before any TLS bytes. Then, on a TLS listener, the handshake
%% runs here, in the connection it belongs to, so a slow or silent peer
%% costs only this process and never parks an acceptor (see
%% `roadrunner_transport:handshake/2,3`); plain TCP passes straight
%% through. Then the peer is served, its first request head read at once
%% if the acceptor said so (`read_now`, `read_sent/2`).
-spec shot(roadrunner_transport:socket(), roadrunner_conn:proto_opts(), atom(), first_read()) ->
    no_return().
shot(Socket0, ProtoOpts, ListenerName, FirstRead) ->
    OsPeer = roadrunner_conn:peer(Socket0),
    case proxy_protocol_stage(Socket0, ProtoOpts, OsPeer) of
        {ok, Peer, Buffered} ->
            ok = label_handshake(Socket0, ProtoOpts, ListenerName),
            case tls_handshake(Socket0, ProtoOpts) of
                {ok, Socket} ->
                    serve(Socket, ProtoOpts, ListenerName, Peer, Buffered, FirstRead);
                {error, {handshake, _} = Reason} ->
                    handshake_failed(Socket0, ProtoOpts, ListenerName, Reason)
            end;
        {close, drained} ->
            %% A drain while the header was still on its way: closed as a
            %% drain before `shoot` is.
            exit_unaccepted(Socket0, roadrunner_conn:close_opts(ProtoOpts));
        {close, Reason} ->
            %% Malformed/absent PROXY header on a proxy_protocol listener, or
            %% a peer gone before sending one: a misconfigured upstream, or a
            %% direct client on a port meant for the balancer. Report it the
            %% way a failed handshake is reported, so it is visible rather
            %% than a silent close, then release the slot. No accept
            %% telemetry has fired yet (it pairs with the real peer in
            %% serve/6), so no conn_close either.
            ok = roadrunner_event:listener_accept_error(
                ListenerName, {proxy_protocol, Reason}
            ),
            exit_unaccepted(Socket0, roadrunner_conn:close_opts(ProtoOpts))
    end.

%% A TLS listener behind a PROXY-protocol balancer accepts plain TCP and
%% carries the TLS options in `tls_upgrade`; every other TLS listener hands
%% out a pre-handshake `ssl` socket. Plain TCP passes through unchanged.
-spec tls_handshake(roadrunner_transport:socket(), roadrunner_conn:proto_opts()) ->
    {ok, roadrunner_transport:socket()} | {error, {handshake, term()}}.
tls_handshake(Socket, #proto_opts{tls_upgrade = undefined, tls_handshake_timeout = HsTimeout}) ->
    roadrunner_transport:handshake(Socket, HsTimeout);
tls_handshake(Socket, #proto_opts{tls_upgrade = TlsOpts, tls_handshake_timeout = HsTimeout}) ->
    roadrunner_redact:with_secret(TlsOpts, fun(Opened) ->
        roadrunner_transport:handshake(Socket, Opened, HsTimeout)
    end).

-spec handshake_failed(
    roadrunner_transport:socket(), roadrunner_conn:proto_opts(), atom(), {handshake, term()}
) -> no_return().
handshake_failed(Socket, ProtoOpts, ListenerName, Reason) ->
    %% A garbage ClientHello, a TLS alert, a peer gone mid-handshake, or the
    %% `tls_handshake_timeout` bound — routine noise on an internet-facing
    %% TLS port. Surface it as the same accept_error event the acceptor pool
    %% emits for its own failures, then release the slot. No accept
    %% telemetry has fired (it pairs with the peer in serve/6), so no
    %% conn_close either. `handshake/2` already closed a timed-out socket,
    %% and on any other failure (every failure, for the `handshake/3`
    %% upgrade) `ssl` closes it itself, but only once the client closed its
    %% side or 5 s went by, unless it sent so much that it is closed at once
    %% (`roadrunner_transport:await_closed/2`). The slot is held until then: a
    %% client could otherwise hold sockets past `max_clients` with bytes that
    %% are no TLS.
    ok = roadrunner_event:listener_accept_error(ListenerName, Reason),
    try
        roadrunner_transport:await_closed(Socket, ?TLS_CLOSE_TIMEOUT)
    after
        ok = roadrunner_conn:leave(roadrunner_conn:close_opts(ProtoOpts))
    end,
    exit(normal).

%% The handshake is the one pre-serve phase that can block for a while (up
%% to `tls_handshake_timeout` on a silent peer), so a TLS conn is relabelled
%% for its duration; `refine_conn_label/2` takes over once the peer is being
%% served. A TLS conn is either a pre-handshake `ssl` socket or, behind a
%% PROXY-protocol balancer, a plain socket about to be upgraded. Plain TCP
%% has no handshake and keeps the `awaiting_shoot` label until then.
-spec label_handshake(roadrunner_transport:socket(), roadrunner_conn:proto_opts(), atom()) ->
    ok.
label_handshake(Socket, #proto_opts{tls_upgrade = TlsUpgrade}, ListenerName) ->
    case TlsUpgrade =/= undefined orelse roadrunner_conn:scheme(Socket) =:= https of
        true -> proc_lib:set_label({roadrunner_conn, tls_handshake, ListenerName});
        false -> ok
    end.

%% Begin serving a connection once the peer is settled (the real client when
%% the PROXY protocol is on). Fires the accept telemetry, refines the proc_lib
%% label, then forks to HTTP/2 (ALPN `h2`, or its first bytes) or HTTP/1.
%% `Buffered` seeds the read buffer with any bytes a coalesced segment carried
%% after a stripped PROXY header (empty on the normal path). `FirstRead` is
%% how the first HTTP/1.1 head is read (`read_sent/2`).
-spec serve(
    roadrunner_transport:socket(),
    roadrunner_conn:proto_opts(),
    atom(),
    roadrunner_event_handler:peer(),
    binary(),
    first_read()
) -> no_return().
serve(Socket, ProtoOpts, ListenerName, Peer, Buffered, FirstRead) ->
    ok = roadrunner_conn:refine_conn_label(ProtoOpts, Peer),
    Scheme = roadrunner_conn:scheme(Socket),
    ConnSpan = roadrunner_event:listener_accept(ListenerName, Peer),
    case http2_negotiated(Socket) of
        true ->
            %% ALPN landed on `h2` (TLS listener). The HTTP/2 path takes over;
            %% slot release and `listener_conn_close` happen inside the h2
            %% module.
            roadrunner_conn_loop_http2:enter(
                Socket, ProtoOpts, ListenerName, Peer, ConnSpan, Buffered
            );
        false ->
            #proto_opts{
                requests_counter = RequestsCounter,
                dispatch = Dispatch,
                middlewares = Middlewares,
                max_content_length = MaxContentLength,
                max_keep_alive_requests = MaxKeepAliveRequests,
                min_bytes_per_second = MinRate,
                request_timeout = RequestTimeout,
                keep_alive_timeout = KeepAliveTimeout,
                body_buffering = BodyBuffering,
                grow_recv_buffer = GrowBuffer,
                http1_active = Active,
                hibernate_after = HibernateAfter,
                alt_svc = AltSvc,
                http1_max_request_line = MaxRequestLine,
                http1_max_header_line = MaxHeaderLine,
                http1_max_header_block = MaxHeaderBlock,
                http1_max_header_count = MaxHeaderCount
            } = ProtoOpts,
            S = #loop_state{
                cfg = #h1_cfg{
                    socket = Socket,
                    proto_opts = ProtoOpts,
                    listener_name = ListenerName,
                    conn_span = ConnSpan,
                    peer = Peer,
                    kept = roadrunner_leftovers:kept(),
                    conn_info = roadrunner_conn:conn_info(Socket),
                    scheme = Scheme,
                    requests_counter = RequestsCounter,
                    dispatch = Dispatch,
                    middlewares = Middlewares,
                    max_content_length = MaxContentLength,
                    max_keep_alive_requests = MaxKeepAliveRequests,
                    min_rate = MinRate,
                    request_timeout = RequestTimeout,
                    keep_alive_timeout = KeepAliveTimeout,
                    body_buffering = BodyBuffering,
                    alt_svc = AltSvc,
                    http1_limits = {MaxRequestLine, MaxHeaderLine, MaxHeaderBlock, MaxHeaderCount},
                    rate_limit = roadrunner_conn:resolve_rate_limit(ProtoOpts, Peer),
                    real_ip = roadrunner_conn:resolve_real_ip(ProtoOpts, Peer)
                },
                buffered = Buffered,
                grow_buffer = GrowBuffer,
                heap_floor = heap_floor(ProtoOpts),
                recv_mode = recv_mode(read_mode(Active, Socket), HibernateAfter),
                request_slot = request_slot(ProtoOpts)
            },
            case told_by_first_bytes(Scheme, ProtoOpts) of
                true ->
                    %% Where only HTTP/2 can follow, a client has the time to
                    %% open that, not the longer one for a first request.
                    Timeout =
                        case serves_http1(ProtoOpts) of
                            true -> RequestTimeout;
                            false -> roadrunner_conn_loop_http2:handshake_timeout()
                        end,
                    Deadline = erlang:monotonic_time(millisecond) + Timeout,
                    sniff_preface(read_sent(FirstRead, S), Deadline);
                false ->
                    start_reading(read_sent(FirstRead, S))
            end
    end.

%% True when a connection that did not negotiate `h2` picks its protocol from
%% its first bytes (`sniff_preface/2`): on a plain-TCP listener that serves
%% HTTP/2, and on any that does not serve HTTP/1.1, where another start than
%% HTTP/2's is refused. A TLS connection without `h2` is HTTP/1.1 where that is
%% served (RFC 9113 §3.2), and a plain-TCP `[http1]` listener reads its first
%% request with no detour.
-spec told_by_first_bytes(http | https, roadrunner_conn:proto_opts()) -> boolean().
told_by_first_bytes(http, #proto_opts{protocols = Protocols}) -> lists:member(http2, Protocols);
told_by_first_bytes(https, ProtoOpts) -> not serves_http1(ProtoOpts).

-spec serves_http1(roadrunner_conn:proto_opts()) -> boolean().
serves_http1(#proto_opts{protocols = Protocols}) -> lists:member(http1, Protocols).

%% --- protocol detection from the first bytes ---
%%
%% On a port shared by both protocols, and on one without HTTP/1.1.
%%
%% A client with prior knowledge of HTTP/2 opens with the 24-byte
%% connection preface `PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n` (RFC 9113
%% §3.3, §3.4); no HTTP/1.1 request can start that way (the `PRI` method
%% is reserved for it, RFC 7540 §11.6). The first bytes therefore decide the
%% protocol: the whole preface hands the connection, those bytes included,
%% to the HTTP/2 loop; bytes that leave the preface go to the HTTP/1.1
%% loop as the start of its first request, or are refused where `http1` is
%% not listed (`refuse_http1/2`). Only a proper prefix of the
%% preface waits for more, so an HTTP/1.1 request is told apart at its
%% first byte, its second for `POST`, `PUT` and `PATCH` (its fifth for a
%% `PRI` request), and its first
%% read is the one `recv_idle/3` would have made: no extra read and no
%% extra wait. The wait for the first bytes keeps the bounds of the wait
%% for a first request: `request_timeout` (with its 408), drains and
%% `hibernate_after` act as they do in `recv_active/4`. A client still
%% short of the whole preface is not held to `min_bytes_per_second`,
%% just as a prior-knowledge HTTP/2 client is not: it can hold the
%% connection for `request_timeout` at most, its first SETTINGS frame
%% included, as the HTTP/2 loop takes the deadline over. An HTTP/1.1 request leaves
%% the preface within its first bytes and is measured from its first byte
%% on.
%%
%% `Upgrade: h2c` (RFC 7540 §3.2) is not offered: RFC 9113 §3.1 deprecates
%% it, and an HTTP/1.1 request carrying it is served as HTTP/1.1, which a
%% server may do with any upgrade it does not take (RFC 9110 §7.8).
-spec sniff_preface(#loop_state{}, integer()) -> no_return().
sniff_preface(#loop_state{cfg = #h1_cfg{proto_opts = ProtoOpts}, buffered = Buf} = S, Deadline) ->
    case roadrunner_conn_loop_http2:preface(Buf) of
        http1 ->
            case serves_http1(ProtoOpts) of
                true ->
                    ok = arm_reading(S),
                    handle_request_bytes(proxy_leftover(S), Deadline);
                false ->
                    refuse_http1(S, Deadline)
            end;
        http2 ->
            enter_http2(S, Deadline);
        more ->
            Now = erlang:monotonic_time(millisecond),
            sniff_recv(anchored(S, Now), Deadline, Now)
    end.

-spec enter_http2(#loop_state{}, integer()) -> no_return().
enter_http2(
    #loop_state{
        cfg = #h1_cfg{
            socket = Socket,
            proto_opts = ProtoOpts,
            listener_name = ListenerName,
            peer = Peer,
            conn_span = ConnSpan
        },
        buffered = Buf
    },
    Deadline
) ->
    roadrunner_conn_loop_http2:enter(
        Socket, ProtoOpts, ListenerName, Peer, ConnSpan, Buf, Deadline
    ).

%% The first bytes are not HTTP/2's, on a listener without `http1`. An
%% HTTP/1.x request is answered in HTTP/1.1, so whoever sent it reads why: 505,
%% which asks for the reason and what is served instead (RFC 9110 §15.6.6).
%% Anything else goes to the HTTP/2 loop, which ends it.
-spec refuse_http1(#loop_state{}, integer()) -> no_return().
refuse_http1(
    #loop_state{
        cfg = #h1_cfg{socket = Socket, listener_name = ListenerName, peer = Peer}, buffered = Buf
    } = S,
    Deadline
) ->
    case roadrunner_http1:parse_request_line(Buf) of
        {more, _} ->
            Now = erlang:monotonic_time(millisecond),
            sniff_recv(anchored(S, Now), Deadline, Now);
        {error, Reason} when Reason =/= not_implemented ->
            enter_http2(S, Deadline);
        Http1 ->
            Body =
                case Http1 of
                    {ok, ~"HEAD", _, _, _} -> ~"";
                    _ -> ?NO_HTTP1
                end,
            ok = roadrunner_event:request_rejected(ListenerName, Peer, http1_not_enabled),
            _ = roadrunner_transport:send(
                Socket,
                roadrunner_http1:response(
                    505,
                    [
                        {~"content-type", ~"text/plain; charset=utf-8"},
                        {~"content-length", integer_to_binary(byte_size(?NO_HTTP1))},
                        {~"connection", ~"close"}
                    ],
                    Body,
                    undefined
                )
            ),
            exit_lingering(S, rejected)
    end.

%% A first request told apart from bytes that came in behind a PROXY
%% header, which no read counted: they are the request's first bytes, as
%% a pipelined leftover's are in `read_request_phase/1`.
-spec proxy_leftover(#loop_state{}) -> #loop_state{}.
proxy_leftover(#loop_state{recv_phase_bytes = 0, buffered = Buf} = S) ->
    S#loop_state{recv_phase_bytes = request_bytes(Buf)};
proxy_leftover(S) ->
    S.

%% One read toward `sniff_preface/2`, armed `{active, once}` and parked
%% in `receive` like `recv_idle/3`, so a drain is seen at once. The socket
%% is passive again when the bytes arrive, as both loops expect it.
-spec sniff_recv(#loop_state{}, integer(), integer()) -> no_return().
sniff_recv(S, Deadline, Now) ->
    arm_active_once(S),
    sniff_wait(S, Deadline, Now).

%% The wait itself, on a socket armed already (`arm_active_once/1`).
-spec sniff_wait(#loop_state{}, integer(), integer()) -> no_return().
sniff_wait(
    #loop_state{
        cfg = #h1_cfg{socket = Socket, proto_opts = ProtoOpts},
        buffered = Buf,
        recv_phase_bytes = PhaseBytes,
        recv_mode = Mode
    } = S,
    Deadline,
    Now
) ->
    {DataTag, ClosedTag, ErrorTag} = roadrunner_transport:messages(Socket),
    Sock = roadrunner_transport:message_socket(Socket),
    HibernateAfter = hibernate_after(Mode),
    Remaining = max(0, Deadline - Now),
    receive
        {DataTag, Sock, Bytes} ->
            %% The slowloris window opens at the first byte, so an HTTP/1.1
            %% request is measured from there once it is told apart.
            case PhaseBytes of
                0 ->
                    sniff_preface(first_bytes(S, Buf, Bytes), Deadline);
                _ ->
                    sniff_preface(
                        S#loop_state{
                            buffered = roadrunner_bin:append(Buf, Bytes),
                            recv_phase_bytes = PhaseBytes + byte_size(Bytes)
                        },
                        Deadline
                    )
            end;
        {ClosedTag, Sock} ->
            exit_normal(S, peer_closed);
        {ErrorTag, Sock, Reason} ->
            exit_normal(S, {transport, Reason});
        {roadrunner_drain, _DrainDeadline} = Drain ->
            case serves_http1(ProtoOpts) of
                true ->
                    exit_normal(S, drained);
                false ->
                    %% The HTTP/2 loop says so with a GOAWAY.
                    _ = self() ! Drain,
                    enter_http2(S, Deadline)
            end;
        _Stray ->
            sniff_wait(S, Deadline, erlang:monotonic_time(millisecond))
    after min(HibernateAfter, Remaining) ->
        case Remaining =< HibernateAfter of
            true when Remaining > 0 ->
                %% Round again, for what came in time (`recv_active/4`).
                ok = roadrunner_transport:catch_up(Socket),
                sniff_wait(S, Deadline, erlang:monotonic_time(millisecond));
            true ->
                %% A client that said nothing where only HTTP/2 is served is
                %% not told so in HTTP/1.1.
                _ = serves_http1(ProtoOpts) andalso timeout_response(S),
                exit_normal(S, request_timeout);
            false ->
                S1 = reset_heap_floor(S),
                TRef = erlang:start_timer(Deadline, self(), ?MODULE, [{abs, true}]),
                erlang:hibernate(?MODULE, sniff_recv_hib, [S1, Deadline, TRef])
        end
    end.

%% Hibernate continuation of `sniff_recv/3`, as `recv_request_bytes_hib/3`
%% is of `recv_active/4`.
-doc false.
-spec sniff_recv_hib(#loop_state{}, integer(), reference()) -> no_return().
sniff_recv_hib(S, Deadline, TRef) ->
    try
        ok = cancel_deadline_timer(S, TRef),
        sniff_wait(S, Deadline, erlang:monotonic_time(millisecond))
    catch
        Class:Reason:Stack when ?IS_CRASH(Class, Reason) ->
            roadrunner_redact:crash(Class, Reason, Stack)
    end.

-spec hibernate_after(recv_mode()) -> hibernate_after().
hibernate_after({_Mode, HibernateAfter}) -> HibernateAfter;
hibernate_after(_Mode) -> infinity.

%% `{http1, #{active => ...}}`, or by transport when unset: `{active, 16}`
%% on TLS, where every arm is a call into the TLS connection process, and
%% `once` on plain TCP, where `{active, N}` measured no faster.
-spec read_mode(roadrunner_listener:active() | undefined, roadrunner_transport:socket()) ->
    roadrunner_listener:active().
read_mode(undefined, {ssl, _}) -> 16;
read_mode(undefined, _Socket) -> once;
read_mode(Mode, _Socket) -> Mode.

-spec recv_mode(roadrunner_listener:active(), non_neg_integer()) -> recv_mode().
recv_mode(Mode, 0) -> Mode;
recv_mode(Mode, HibernateAfter) -> {Mode, HibernateAfter}.

%% The socket's read mode, without the hibernation it may be paired with.
-spec active_count(recv_mode()) -> roadrunner_listener:active().
active_count({Mode, _HibernateAfter}) -> Mode;
active_count(Mode) -> Mode.

%% `{active, N}` is armed once, here, and again only on the socket's
%% passive message; `once` arms before each request instead.
-spec start_reading(#loop_state{}) -> no_return().
start_reading(S) ->
    ok = arm_reading(S),
    read_request_phase(S).

-spec arm_reading(#loop_state{}) -> ok.
arm_reading(#loop_state{recv_mode = Mode} = S) ->
    case active_count(Mode) of
        once -> ok;
        N -> arm_active_n(S, N)
    end.

%% HTTP/1 requests count against `max_concurrent_requests` only when the
%% listener sheds over it: in `refuse` and `queue` modes the ceiling bounds
%% the multiplexed protocols' handler processes, which `max_clients`
%% already does for HTTP/1, while a shed budget that HTTP/1 traffic could
%% run past would shed nothing.
-spec request_slot(roadrunner_conn:proto_opts()) ->
    undefined
    | {
        idle,
        pos_integer(),
        counters:counters_ref(),
        atomics:atomics_ref(),
        roadrunner_conn:overload()
    }.
request_slot(#proto_opts{
    overload = {shed, _} = Overload,
    max_concurrent_requests = Max,
    inflight_counter = Counter,
    slot_cell = Cell
}) ->
    {idle, Max, Counter, Cell, Overload};
request_slot(_ProtoOpts) ->
    undefined.

%% Read and strip a PROXY-protocol header when the listener enabled it. Returns
%% `{ok, Peer, Leftover}` — the real client peer on a PROXY command, the OS peer
%% on a LOCAL/UNKNOWN one — or `{close, Reason}` on a malformed header or read
%% error, with the parser's or the transport's reason. With the opt off the OS
%% peer passes straight through and no bytes are read.
%%
%% On a TLS listener (`tls_upgrade` set) the header is followed by the
%% ClientHello, and bytes read past the header cannot be handed back to `ssl`,
%% so the header is read exactly and `Leftover` is always empty. On plain TCP
%% whatever arrived with the header is kept as the start of the first request.
%%
%% The whole header shares one deadline, so a peer that dribbles it out a
%% byte at a time cannot hold the connection past that budget by restarting
%% a per-read timeout. On plain TCP the reads also count toward
%% `min_bytes_per_second`, like the request head that follows, and a drain
%% closes a connection still waiting for its header at once
%% (`{close, drained}`, `await_proxy_bytes/6`). On TLS the header is read
%% with plain reads, which take no byte of the handshake behind it but see
%% no drain: a drain waits for such a connection until its
%% `tls_handshake_timeout`, or kills it at the drain's own deadline.
-spec proxy_protocol_stage(
    roadrunner_transport:socket(),
    roadrunner_conn:proto_opts(),
    roadrunner_event_handler:peer()
) -> {ok, roadrunner_event_handler:peer(), binary()} | {close, term()}.
proxy_protocol_stage(_Socket, #proto_opts{proxy_protocol = false}, OsPeer) ->
    {ok, OsPeer, <<>>};
proxy_protocol_stage(
    Socket,
    #proto_opts{proxy_protocol = true, tls_upgrade = TlsOpts, tls_handshake_timeout = Timeout},
    OsPeer
) when TlsOpts =/= undefined ->
    %% The header read is connection setup like the handshake that follows
    %% it, so it shares the handshake bound rather than `request_timeout`:
    %% a peer that connects and sends nothing holds its slot no longer here
    %% than on a TLS listener without the PROXY protocol.
    case read_proxy_header_exact(Socket, erlang:monotonic_time(millisecond) + Timeout) of
        {ok, Peer, <<>>} -> {ok, Peer, <<>>};
        {local, <<>>} -> {ok, OsPeer, <<>>};
        {error, Reason} -> {close, Reason}
    end;
proxy_protocol_stage(
    Socket,
    #proto_opts{
        proxy_protocol = true, request_timeout = Timeout, min_bytes_per_second = MinRate
    },
    OsPeer
) ->
    %% On plain TCP the header arrives in the bytes that start the first
    %% request, so it gets the budget that request's head gets.
    Deadline = erlang:monotonic_time(millisecond) + Timeout,
    read_proxy_header(Socket, Deadline, MinRate, OsPeer, 0, <<>>).

%% A v1 header (CRLF included) never exceeds 107 bytes (HAProxy spec §2.1).
-define(PROXY_V1_MAX, 107).
%% Every this many requests a connection drops its heap floor and learns it
%% again (`raise_heap_floor/1`).
-define(HEAP_FLOOR_RELEARN, 16).
%% The least heap floor, in words, of a connection that has served a
%% request (`raise_heap_floor/1`): a step of the emulator's heap-size ladder.
-define(HEAP_FLOOR_LEAST, 2586).
%% What a socket reads request heads with once one did not fit its
%% `idle_recv_buffer` (`grow_for_head/1`).
-define(HEAD_RECV_BUFFER, 16384).

%% Exact read for the TLS case. Six bytes tell v1 (`PROXY `) from v2 (the
%% first six bytes of its signature); a v2 prefix then declares the length of
%% the rest, while a v1 line is read in one call with the socket in `line`
%% packet mode, bounded at the spec's 107 bytes.
-spec read_proxy_header_exact(roadrunner_transport:socket(), integer()) ->
    {ok, {inet:ip_address(), inet:port_number()}, binary()}
    | {local, binary()}
    | more
    | {error, term()}.
read_proxy_header_exact(Socket, Deadline) ->
    maybe
        {ok, Head} ?= roadrunner_transport:recv(Socket, 6, time_left(Deadline)),
        {ok, Header} ?= read_proxy_header_rest(Head, Socket, Deadline),
        roadrunner_proxy_protocol:parse(Header)
    end.

-spec read_proxy_header_rest(binary(), roadrunner_transport:socket(), integer()) ->
    {ok, binary()} | {error, term()}.
read_proxy_header_rest(~"PROXY ", Socket, Deadline) ->
    read_proxy_v1_line(Socket, time_left(Deadline));
read_proxy_header_rest(Head, Socket, Deadline) ->
    maybe
        {ok, Rest} ?= roadrunner_transport:recv(Socket, 10, time_left(Deadline)),
        Prefix = <<Head/binary, Rest/binary>>,
        {ok, Len} ?= roadrunner_proxy_protocol:v2_body_length(Prefix),
        {ok, Body} ?= recv_exact(Socket, Len, time_left(Deadline)),
        {ok, <<Prefix/binary, Body/binary>>}
    end.

%% `recv(_, 0, _)` would return whatever is buffered, which here could be the
%% first bytes of the ClientHello; a header with no address block has nothing
%% more to read.
-spec recv_exact(roadrunner_transport:socket(), non_neg_integer(), timeout()) ->
    {ok, binary()} | {error, term()}.
recv_exact(_Socket, 0, _Timeout) ->
    {ok, <<>>};
recv_exact(Socket, Len, Timeout) ->
    roadrunner_transport:recv(Socket, Len, Timeout).

%% The rest of a v1 line after `PROXY `, up to and including its LF, in one
%% read: `{packet, line}` makes the driver stop at the newline, so the
%% ClientHello behind it stays buffered for the upgrade, and `packet_size`
%% caps the line at the spec's bound (a longer one fails with `emsgsize`).
%% Raw mode is restored either way; on a failure the conn closes anyway.
-spec read_proxy_v1_line(roadrunner_transport:socket(), timeout()) ->
    {ok, binary()} | {error, term()}.
read_proxy_v1_line(Socket, Timeout) ->
    ok = roadrunner_transport:setopts(Socket, [{packet, line}, {packet_size, ?PROXY_V1_MAX - 6}]),
    Result = roadrunner_transport:recv(Socket, 0, Timeout),
    ok = roadrunner_transport:setopts(Socket, [{packet, raw}, {packet_size, 0}]),
    case Result of
        {ok, Line} when
            byte_size(Line) >= 2, binary_part(Line, byte_size(Line) - 2, 2) =:= ~"\r\n"
        ->
            {ok, <<"PROXY ", Line/binary>>};
        {ok, _LfOnly} ->
            %% The spec's line ends in CRLF; a bare LF is not a header.
            {error, v1_malformed};
        {error, _} = E ->
            E
    end.

%% Plain TCP: read each arrival with `{active, once}`, accumulating until `roadrunner_proxy_protocol:parse/1` decides. The parser
%% bounds the header size (v1 107 bytes, v2 by its declared length), so `Acc`
%% cannot grow without bound. Every read waits only for what is left of the
%% header's `Deadline`, and once the header has begun, only until the bytes
%% so far fall below `MinRate` (`roadrunner_conn:rate_deadline/3`, with its
%% grace) from `Start`, the arrival of the first byte, as the request head's
%% bytes do: a peer that goes silent partway is closed then, not at the
%% deadline. Over-reading is fine here: leftover bytes are the start of the
%% first request and are threaded into its parse.
-spec read_proxy_header(
    roadrunner_transport:socket(),
    integer(),
    non_neg_integer(),
    roadrunner_event_handler:peer(),
    integer(),
    binary()
) -> {ok, roadrunner_event_handler:peer(), binary()} | {close, term()}.
read_proxy_header(Socket, Deadline, MinRate, OsPeer, Start, Acc) ->
    case roadrunner_transport:setopts(Socket, [{active, once}]) of
        ok -> await_proxy_bytes(Socket, Deadline, MinRate, OsPeer, Start, Acc);
        {error, Reason} -> {close, Reason}
    end.

%% The wait for the next bytes of the header, on a socket armed
%% `{active, once}`: parked in `receive` with no wakeup until bytes, a
%% close, a drain or the time is up, so a connection waiting for its
%% header costs nothing while it waits and sees a drain at once. The
%% socket is passive again once its bytes arrive, as the loops that read
%% the first request expect.
-spec await_proxy_bytes(
    roadrunner_transport:socket(),
    integer(),
    non_neg_integer(),
    roadrunner_event_handler:peer(),
    integer(),
    binary()
) -> {ok, roadrunner_event_handler:peer(), binary()} | {close, term()}.
await_proxy_bytes(Socket, Deadline, MinRate, OsPeer, Start, Acc) ->
    Wake =
        case Acc of
            <<>> -> Deadline;
            _ -> min(Deadline, roadrunner_conn:rate_deadline(Start, byte_size(Acc), MinRate))
        end,
    {DataTag, ClosedTag, ErrorTag} = roadrunner_transport:messages(Socket),
    Sock = roadrunner_transport:message_socket(Socket),
    Left = time_left(Wake),
    receive
        {DataTag, Sock, Bytes} ->
            %% No rate check here: more bytes only raise the average, and
            %% the next wait ends where the new total falls below it.
            Start1 =
                case Acc of
                    <<>> -> erlang:monotonic_time(millisecond);
                    _ -> Start
                end,
            parsed_proxy_header(
                Socket, Deadline, MinRate, OsPeer, Start1, <<Acc/binary, Bytes/binary>>
            );
        {ClosedTag, Sock} ->
            {close, closed};
        {ErrorTag, Sock, Reason} ->
            {close, Reason};
        {roadrunner_drain, _DrainDeadline} ->
            {close, drained};
        _Stray ->
            await_proxy_bytes(Socket, Deadline, MinRate, OsPeer, Start, Acc)
    after Left ->
        case Wake of
            _ when Left > 0 ->
                %% Round again, for what came in time (`recv_active/4`).
                await_proxy_bytes(Socket, Deadline, MinRate, OsPeer, Start, Acc);
            Deadline ->
                {close, timeout};
            _RateDeadline ->
                {close, slow_client}
        end
    end.

-spec parsed_proxy_header(
    roadrunner_transport:socket(),
    integer(),
    non_neg_integer(),
    roadrunner_event_handler:peer(),
    integer(),
    binary()
) -> {ok, roadrunner_event_handler:peer(), binary()} | {close, term()}.
parsed_proxy_header(Socket, Deadline, MinRate, OsPeer, Start, Buf) ->
    case roadrunner_proxy_protocol:parse(Buf) of
        {ok, Peer, Rest} -> {ok, Peer, Rest};
        {local, Rest} -> {ok, OsPeer, Rest};
        more -> read_proxy_header(Socket, Deadline, MinRate, OsPeer, Start, Buf);
        {error, Reason} -> {close, Reason}
    end.

%% Milliseconds left before `Deadline`, none once it has passed (a zero
%% timeout still returns bytes already buffered).
-spec time_left(integer()) -> non_neg_integer().
time_left(Deadline) ->
    max(0, Deadline - erlang:monotonic_time(millisecond)).

%% True iff the TLS handshake negotiated `h2`. Plain TCP and TLS
%% sessions where the client picked `http/1.1` (or sent no ALPN)
%% fall through to HTTP/1.1. h2 ALPN is advertised when the listener
%% lists `http2` in its `protocols` opt — that derivation runs in
%% `roadrunner_transport:build_tls_opts/2` (or the user can override
%% `alpn_preferred_protocols` explicitly inside `tls`).
-spec http2_negotiated(roadrunner_transport:socket()) -> boolean().
http2_negotiated(Socket) ->
    case roadrunner_transport:negotiated_alpn(Socket) of
        {ok, ~"h2"} -> true;
        _ -> false
    end.

%% --- read_request phase ---
%%
%% Active-mode header read. Each iteration:
%%
%%   1. `setopts({active, once})` so the next inbound packet arrives
%%      as a `{TcpTag, Sock, Bytes}` info event.
%%   2. `receive` matches the data tag (accumulate + parse), the
%%      closed/error tags (clean exit), `{roadrunner_drain, _}`
%%      (clean exit), or stray messages (drop and re-loop).
%%   3. The receive's `after RequestTimeout` clause handles
%%      slowloris — no `start_timer` / `cancel_timer` per iteration.
%%
%% Re-entered for every keep-alive iteration; pipelined leftover from
%% the previous request is already in `buffered` and parsed first
%% before any new recv.
-spec read_request_phase(#loop_state{}) -> no_return().
read_request_phase(#loop_state{buffered = Buf} = S) ->
    Timeout = phase_timeout(S),
    %% Compute an *absolute* deadline once. Each iteration's `after`
    %% clause decays it — `recv_request_bytes/3` recomputes
    %% `Deadline - now` so a slow client that drips bytes can NOT keep
    %% extending the receive's timeout. Mirrors gen_statem's one-shot
    %% `state_timeout` semantics in a hand-rolled receive.
    Now = erlang:monotonic_time(millisecond),
    Deadline = Now + Timeout,
    %% Reset the per-request byte counter. The slowloris rate window is
    %% anchored at the first byte actually received (`anchored/2`), NOT at
    %% phase entry, so an idle keep-alive gap before a reused connection's
    %% next request is not counted as slow transmission.
    %% `recv_phase_bytes =:= 0` is the "no byte yet this request" signal the
    %% reads key off.
    S1 = S#loop_state{recv_phase_bytes = request_bytes(Buf), recv_phase_start = undefined},
    case Buf of
        <<>> ->
            recv_request_bytes(S1, Deadline, Now);
        _ ->
            %% Pipelined leftover from a prior keep-alive iteration —
            %% try parsing it before reading more bytes. If the parse
            %% returns `{more, _}` we'll fall back to recv_request_bytes.
            %% The leftover is this request's first bytes, so the rate
            %% window starts then with them: a peer that stops partway
            %% through a pipelined head is held to the rate like any other.
            %% A leftover that is only the CRLF a client may send after a
            %% body (`request_bytes/1`) counts as no bytes, so
            %% the connection still waits idle for its next request.
            handle_request_bytes(S1, Deadline)
    end.

%% How many of a request buffer's bytes are the request's, past the one
%% empty line RFC 9112 §2.2 lets a client send before its request line
%% (the parser skips it too). A buffer of only that line, or of its first
%% byte, holds none: the request has not begun, so the connection still
%% waits idle for it, with no rate window, until its deadline.
%% `first_bytes/3` and the pipelined-leftover path count with it.
-spec request_bytes(binary()) -> non_neg_integer().
request_bytes(<<"\r\n", Rest/binary>>) -> byte_size(Rest);
request_bytes(<<"\r">>) -> 0;
request_bytes(Buf) -> byte_size(Buf).

%% A request's first read: `Bytes` joins the buffer, whose request bytes
%% count from now on.
-spec first_bytes(#loop_state{}, binary(), binary()) -> #loop_state{}.
first_bytes(S, Buf, Bytes) ->
    NewBuf = roadrunner_bin:append(Buf, Bytes),
    S#loop_state{buffered = NewBuf, recv_phase_bytes = request_bytes(NewBuf)}.

%% A head that is not complete yet: the slowloris window opens now with the
%% first bytes of it, just parsed, unless it did so already. While there are
%% none (only the empty line a client may send first) it stays shut, and the
%% next read counts them again.
-spec anchored(#loop_state{}, integer()) -> #loop_state{}.
anchored(#loop_state{recv_phase_start = undefined, recv_phase_bytes = Bytes} = S, Now) when
    Bytes > 0
->
    S#loop_state{recv_phase_start = Now};
anchored(S, _Now) ->
    S.

%% First requests use `request_timeout`; keep-alive loop-backs use
%% `keep_alive_timeout` (typically shorter — connections that have
%% nothing to do drop faster).
-spec phase_timeout(#loop_state{}) -> non_neg_integer().
phase_timeout(#loop_state{cfg = #h1_cfg{request_timeout = T}, phase = first}) ->
    T;
phase_timeout(#loop_state{cfg = #h1_cfg{keep_alive_timeout = T}, phase = keep_alive}) ->
    T.

%% `Now` is the time read just before, for how long to wait at most.
-spec recv_request_bytes(#loop_state{}, integer(), integer()) -> no_return().
recv_request_bytes(S0, Deadline, Now) ->
    %% About to block on the socket for the next request — everything
    %% queued during the pipelined drain goes out in one write first.
    case flush_out(S0) of
        #loop_state{recv_mode = once, recv_phase_bytes = 0} = S ->
            %% Waiting for the first byte of a request: the conn may sit
            %% here for the whole keep-alive window, so block in `receive`
            %% rather than poll. Passive recv cannot see the mailbox, so
            %% that path has to wake every `?DRAIN_CHECK_INTERVAL_MS` just
            %% to look for a drain — a cost per *connection* rather than
            %% per request, which idle keep-alive connections pay forever.
            recv_idle(S, Deadline, Now);
        #loop_state{recv_mode = once} = S ->
            %% Mid-request: the peer is already sending and the remaining
            %% bytes are in flight, so passive recv blocks briefly. A drain
            %% must not cut an in-flight request short anyway.
            recv_passive(S, Deadline, Now);
        #loop_state{recv_mode = {once, Ms}} = S ->
            case fast_enough(S, Now) of
                true ->
                    arm_active_once(S),
                    recv_active(S, Deadline, Ms, Now);
                false ->
                    %% It would not wait, and an armed socket brings what is there a
                    %% moment too late for that. A passive read takes it.
                    recv_passive(S, Deadline, Now)
            end;
        #loop_state{recv_mode = {_N, Ms}} = S ->
            %% `{active, N}`: the socket is already armed, every read is a
            %% message.
            recv_active(S, Deadline, Ms, Now);
        S ->
            recv_active(S, Deadline, infinity, Now)
    end.

%% Idle wait for the next request on a keep-alive connection. Armed
%% active-once and parked in `receive`, so the process costs nothing until
%% bytes, a close or a drain arrive — and a drain is picked up the instant
%% it is sent instead of on the next poll tick. The deadline rides the
%% receive's own `after` clause: no `send_after` / `cancel_timer` pair per
%% request, which is what kept the passive path cheap.
-spec recv_idle(#loop_state{}, integer(), integer()) -> no_return().
recv_idle(S, Deadline, Now) ->
    arm_active_once(S),
    wait_idle(S, Deadline, Now).

%% The wait itself, on a socket armed already (`arm_active_once/1`).
-spec wait_idle(#loop_state{}, integer(), integer()) -> no_return().
wait_idle(#loop_state{cfg = #h1_cfg{socket = Socket}, buffered = Buf} = S, Deadline, Now) ->
    {DataTag, ClosedTag, ErrorTag} = roadrunner_transport:messages(Socket),
    Sock = roadrunner_transport:message_socket(Socket),
    receive
        {DataTag, Sock, Bytes} ->
            %% The anti-slowloris window opens at this first byte rather
            %% than at phase entry, so the idle keep-alive gap that just
            %% ended is not counted as slow transmission. No rate check
            %% here: the window is zero-length at its own anchor, so the
            %% first chunk always passes. `recv_passive/3` measures every
            %% chunk after it.
            handle_request_bytes(first_bytes(S, Buf, Bytes), Deadline);
        {ClosedTag, Sock} ->
            exit_normal(S, peer_closed);
        {ErrorTag, Sock, Reason} ->
            exit_normal(S, {transport, Reason});
        {roadrunner_drain, _DrainDeadline} ->
            exit_normal(S, drained);
        _Stray ->
            wait_idle(S, Deadline, erlang:monotonic_time(millisecond))
    after max(0, Deadline - Now) ->
        case Deadline > Now of
            true ->
                %% Round again, for what came in time (`recv_active/4`).
                ok = roadrunner_transport:catch_up(Socket),
                wait_idle(S, Deadline, erlang:monotonic_time(millisecond));
            false ->
                timeout_response(S),
                exit_normal(S, timeout_reason(S))
        end
    end.

%% Passive-mode recv path — reads the remainder of a request whose first
%% byte `recv_idle/3` already took. Bypasses `gen_tcp_socket`'s gen_statem
%% dispatch entirely — direct `gen_tcp:recv` call into the kernel via the
%% prim_socket NIF.
%%
%% Drain detection: zero-timeout receive before each blocking recv
%% drains pending `{roadrunner_drain, _}` and stray messages from the
%% mailbox. Each recv is capped at
%% `roadrunner_conn:drain_check_interval_ms/0` so a drain delivered
%% while we're blocked surfaces within ~100 ms.
%%
%% That cap looks removable now that the idle wait parks in `receive`
%% and sees a drain immediately, since a drain should not cut an
%% in-flight request short anyway. It is not. It bounds how long a conn
%% stalled MID-request takes to notice: a peer that sent half its
%% headers and went away would otherwise sit here for the whole
%% `request_timeout`, outlive the drain deadline, and be hard-killed by
%% `roadrunner_listener:drain/2` instead of exiting cleanly — turning a
%% graceful drain into a forced one and reporting `{timeout, N}` rather
%% than `{ok, drained}`. The body read takes the same cap, for the same
%% reason, in `roadrunner_conn:recv_body_chunk/4`. Normal traffic never
%% pays for it: the next chunk of a request already in flight arrives in
%% microseconds, so the cap only fires for a client that stopped
%% sending.
%%
%% Request-timeout: tracked via the absolute `Deadline`. `{error,
%% timeout}` from recv with `Remaining =< ChunkTimeout` means the
%% request_timeout actually fired; otherwise it's a drain-check tick
%% and we loop.
%%
%% Anti-slowloris: a peer whose bytes average below `min_rate` after the 1 s
%% grace gets no more time (`fast_enough/2`), silent or not. The window is
%% already anchored at the request's first bytes, which `recv_idle/3` read, the
%% only way into this path, so every chunk measured here is a genuine
%% continuation of a request already in flight. What is there already is taken
%% from it all the same: on a server with much to do this process may have got
%% its turn late, long after the bytes came.
-spec recv_passive(#loop_state{}, integer(), integer()) -> no_return().
recv_passive(#loop_state{recv_phase_start = over} = S, _Deadline, _Now) ->
    %% The read after the deadline did not bring the rest.
    timeout_response(S),
    exit_normal(S, timeout_reason(S));
recv_passive(#loop_state{cfg = #h1_cfg{socket = Socket}} = S, Deadline, Now) ->
    case drain_mailbox_check() of
        drain ->
            exit_normal(S, drained);
        ok ->
            Remaining = max(0, Deadline - Now),
            Wait =
                case fast_enough(S, Now) of
                    true -> min(Remaining, roadrunner_conn:drain_check_interval_ms());
                    false -> 0
                end,
            case roadrunner_transport:recv(Socket, 0, Wait) of
                {ok, Bytes} ->
                    #loop_state{
                        buffered = Buf, recv_phase_bytes = PhaseBytes, recv_phase_start = Start
                    } = S,
                    more_request_bytes(
                        S#loop_state{
                            buffered = roadrunner_bin:append(Buf, Bytes),
                            recv_phase_bytes = PhaseBytes + byte_size(Bytes),
                            recv_phase_start =
                                case Remaining of
                                    0 -> over;
                                    _ -> Start
                                end
                        },
                        byte_size(Bytes),
                        Deadline
                    );
                {error, timeout} when Wait =:= Remaining ->
                    %% True request/keep-alive timeout — the deadline
                    %% has elapsed.
                    timeout_response(S),
                    exit_normal(S, timeout_reason(S));
                {error, timeout} when Wait =:= 0 ->
                    %% Slowloris: silent close. No 408; the peer wasn't going
                    %% to read it anyway.
                    exit_normal(S, slow_client);
                {error, timeout} ->
                    %% Drain-check tick: loop back to the mailbox drain + recv.
                    recv_passive(S, Deadline, erlang:monotonic_time(millisecond));
                {error, Reason} ->
                    %% Peer close, kernel error, etc. Silent exit.
                    exit_normal(S, transport_reason(Reason))
            end
    end.

%% Whether the bytes of the request so far are enough for the time since its first
%% one. Cheap when `min_rate = 0`.
-spec fast_enough(#loop_state{}, integer()) -> boolean().
fast_enough(#loop_state{recv_phase_start = over}, _Now) ->
    false;
fast_enough(
    #loop_state{
        cfg = #h1_cfg{min_rate = MinRate}, recv_phase_start = Start, recv_phase_bytes = Bytes
    },
    Now
) ->
    Bytes =:= 0 orelse roadrunner_conn:rate_ok(Now - Start, Bytes, MinRate).

%% Zero-timeout drain of the mailbox. Returns `drain` if a drain
%% message was queued, otherwise drops every other message and
%% returns `ok`. Stray messages don't queue forever — drained on
%% every recv iteration. Safe to discard them here because this runs
%% before any handler code; the body read's check
%% (`roadrunner_conn:recv_body_chunk/4`) matches selectively instead,
%% since by then the mailbox can hold messages meant for the handler.
-spec drain_mailbox_check() -> drain | ok.
drain_mailbox_check() ->
    receive
        {roadrunner_drain, _Deadline} -> drain;
        _Stray -> drain_mailbox_check()
    after 0 ->
        ok
    end.

%% Recv path in `receive`: every read of an `{active, N}` socket, and
%% every read of an `{active, once}` one when the conn hibernates. The
%% receive's `after` covers the hibernate trigger, the request/keep-alive
%% deadline and, mid-request, the moment silence would drop the bytes so
%% far below `min_rate` (`Wake`, the earlier of the two): it waits
%% `min(HibernateAfter, Remaining)`, and on firing either closes the conn
%% (the deadline or the rate came first) or hibernates (`infinity` never
%% does). A busy conn therefore arms no timer per recv. Only a conn about
%% to hibernate arms one, an absolute `start_timer` at `Wake`, because a
%% hibernated process only wakes on a message: without it an idle conn
%% would outlive its `keep_alive_timeout` / `request_timeout`, or a
%% stalled one its rate, for as long as the peer stays silent. On wake
%% the function re-enters via `recv_request_bytes_hib/3`, which drops
%% that timer first.
%%
%% A wait that ran out goes round once more, without waiting. On a server
%% with much to do this process may have got its turn late, and then it is
%% given the timeout before the bytes that had come in time. Once only: a
%% peer that sends too little gains no further wait by it.
-spec recv_active(#loop_state{}, integer(), hibernate_after(), integer()) -> no_return().
recv_active(
    #loop_state{
        cfg = #h1_cfg{socket = Socket, min_rate = MinRate},
        buffered = Buf,
        recv_phase_start = PhaseStart,
        recv_phase_bytes = PhaseBytes
    } = S,
    Deadline,
    HibernateAfter,
    Now
) ->
    {DataTag, ClosedTag, ErrorTag} = roadrunner_transport:messages(Socket),
    Sock = roadrunner_transport:message_socket(Socket),
    PassiveTag = roadrunner_transport:passive_message(Socket),
    Active = active_count(S#loop_state.recv_mode),
    %% Waiting for a request's first byte is idle time, not slow sending,
    %% so the rate only bounds the wait once the request has begun.
    Wake =
        case PhaseBytes of
            0 -> Deadline;
            _ -> min(Deadline, roadrunner_conn:rate_deadline(PhaseStart, PhaseBytes, MinRate))
        end,
    Remaining = max(0, Wake - Now),
    receive
        {DataTag, Sock, Bytes} ->
            %% The slowloris window opens at the first byte of the
            %% request (`PhaseBytes =:= 0`), not at phase entry, so an
            %% idle keep-alive gap before a reused connection's next
            %% request is not counted as slow transmission. No rate check
            %% here: more bytes only raise the average, and the next wait
            %% ends at `Wake` from the new total, so a peer below the rate
            %% is closed there, as soon as it leaves a gap.
            case PhaseBytes of
                0 ->
                    handle_request_bytes(first_bytes(S, Buf, Bytes), Deadline);
                _ ->
                    more_request_bytes(
                        S#loop_state{
                            buffered = roadrunner_bin:append(Buf, Bytes),
                            recv_phase_bytes = PhaseBytes + byte_size(Bytes)
                        },
                        byte_size(Bytes),
                        Deadline
                    )
            end;
        {ClosedTag, Sock} ->
            exit_normal(S, peer_closed);
        {ErrorTag, Sock, Reason} ->
            exit_normal(S, {transport, Reason});
        {PassiveTag, Sock} when Active =/= once ->
            %% Only an `{active, N}` socket goes passive.
            ok = arm_active_n(S, Active),
            recv_active(S, Deadline, HibernateAfter, erlang:monotonic_time(millisecond));
        {roadrunner_drain, _Deadline} ->
            exit_normal(S, drained);
        _Stray ->
            recv_active(S, Deadline, HibernateAfter, erlang:monotonic_time(millisecond))
    after min(HibernateAfter, Remaining) ->
        case Remaining =< HibernateAfter of
            true when Remaining =:= 0 ->
                rate_or_deadline_passed(S, Wake, Deadline);
            true ->
                ok = roadrunner_transport:catch_up(Socket),
                recv_active(S, Deadline, HibernateAfter, erlang:monotonic_time(millisecond));
            false ->
                %% Idle window elapsed with the deadline still ahead.
                %% The heap GCs and shrinks; the next inbound packet,
                %% or the `Wake` timer, wakes the conn.
                %% The floor drops first, or the conn would wake at it.
                S1 = reset_heap_floor(S),
                TRef = erlang:start_timer(Wake, self(), ?MODULE, [{abs, true}]),
                erlang:hibernate(?MODULE, recv_request_bytes_hib, [S1, Deadline, TRef])
        end
    end.

%% `recv_active/4`'s wait ran out at `Wake`: the request/keep-alive
%% deadline, or, before it, the point where the silent peer's bytes fell
%% below `min_rate`.
-spec rate_or_deadline_passed(#loop_state{}, integer(), integer()) -> no_return().
rate_or_deadline_passed(S, Deadline, Deadline) ->
    timeout_response(S),
    exit_normal(S, timeout_reason(S));
rate_or_deadline_passed(S, _Wake, _Deadline) ->
    exit_normal(S, slow_client).

%% Hibernate continuation. Drops the deadline timer armed before
%% hibernating, then goes on with the wait it left, on a socket that is
%% armed still or whose message is what woke the conn
%% (`arm_active_once/1`). If the timer is what woke it, its message is
%% consumed here and the deadline, now in the past, times the conn out on
%% the next receive.
-doc false.
-spec recv_request_bytes_hib(#loop_state{}, integer(), reference()) -> no_return().
recv_request_bytes_hib(#loop_state{recv_mode = {_Mode, HibernateAfter}} = S, Deadline, TRef) ->
    try
        ok = cancel_deadline_timer(S, TRef),
        recv_active(S, Deadline, HibernateAfter, erlang:monotonic_time(millisecond))
    catch
        Class:Reason:Stack when ?IS_CRASH(Class, Reason) ->
            roadrunner_redact:crash(Class, Reason, Stack)
    end.

-spec cancel_deadline_timer(#loop_state{}, reference()) -> ok.
cancel_deadline_timer(#loop_state{cfg = #h1_cfg{socket = Socket}}, TRef) ->
    case erlang:cancel_timer(TRef) of
        false ->
            %% Already fired: its message is queued or on its way, and
            %% nothing else consumes it, so wait for it here.
            receive
                {timeout, TRef, ?MODULE} -> roadrunner_transport:catch_up(Socket)
            end;
        _Left ->
            ok
    end.

%% Slowloris on first request → 408. Idle keep-alive timeout →
%% silent close (peer wasn't waiting on bytes).
-spec timeout_response(#loop_state{}) -> ok.
timeout_response(#loop_state{cfg = #h1_cfg{socket = Socket}, phase = first}) ->
    _ = roadrunner_conn:send_request_timeout(Socket),
    ok;
timeout_response(#loop_state{phase = keep_alive}) ->
    ok.

%% `New` more bytes of a head that did not parse yet: parse it again if they
%% may complete it (`roadrunner_http1:parse_head_again/2`), else read on.
-spec more_request_bytes(#loop_state{}, pos_integer(), integer()) -> no_return().
more_request_bytes(#loop_state{buffered = Buf} = S, New, Deadline) ->
    case roadrunner_http1:parse_head_again(Buf, New) of
        true -> handle_request_bytes(S, Deadline);
        false -> recv_request_bytes(S, Deadline, erlang:monotonic_time(millisecond))
    end.

%% Try parsing the accumulated buffer. On `{more, _}` we re-arm and
%% wait for more bytes; on `{ok, Req, Rest}` we've parsed a full
%% request and dispatch into the body/handler phase; on `{error, _}`
%% we send 400 and exit.
-spec handle_request_bytes(#loop_state{}, integer()) -> no_return().
handle_request_bytes(
    #loop_state{
        cfg = #h1_cfg{
            socket = Socket,
            listener_name = ListenerName,
            peer = Peer,
            conn_info = ConnInfo,
            scheme = Scheme,
            requests_counter = ReqCounter,
            http1_limits = Http1Limits
        }
    } = S,
    Deadline
) ->
    Buf = S#loop_state.buffered,
    case roadrunner_http1:parse_request(Buf, Http1Limits) of
        {ok, Req0, Rest} ->
            _ = atomics:add(ReqCounter, 1, 1),
            {RequestId, NewBuffer} = roadrunner_conn:generate_request_id(
                S#loop_state.req_id_buffer
            ),
            Req1 = Req0#{
                peer => Peer,
                conn_info => ConnInfo,
                scheme => Scheme,
                request_id => RequestId,
                listener_name => ListenerName
            },
            Req2 = roadrunner_conn:with_client_ip(Req1, S#loop_state.cfg#h1_cfg.real_ip, Peer),
            Req = roadrunner_conn:with_logged_query(Req2, S#loop_state.cfg#h1_cfg.proto_opts),
            ok = roadrunner_conn:set_request_logger_metadata(Req),
            %% Counted on the connection as on the listener, once the head
            %% parses: whatever answers the request from here on (its
            %% handler, the router, a 500 for a crash).
            read_body_phase(
                S#loop_state{
                    buffered = Rest,
                    req_id_buffer = NewBuffer,
                    requests_served = S#loop_state.requests_served + 1
                },
                Req,
                Deadline
            );
        {more, _} ->
            %% Need more bytes to complete the request line/headers.
            %% `recv_request_bytes/3` dispatches to passive (default)
            %% or active+hibernate; either path arms whatever it
            %% needs. Don't call `arm_active_once` here — passive
            %% mode would silently leak the resulting `{tcp, _, _}`
            %% delivery into the mailbox.
            Now = erlang:monotonic_time(millisecond),
            recv_request_bytes(grow_for_head(anchored(S, Now)), Deadline, Now);
        {error, Reason} ->
            logger:debug(#{
                msg => "roadrunner rejecting malformed request",
                peer => Peer,
                listener_name => ListenerName,
                reason => Reason
            }),
            ok = roadrunner_event:request_rejected(ListenerName, Peer, Reason),
            %% Size-limit overruns get the RFC-specific status (414 for an
            %% over-long request line, 431 for oversized/too-many headers);
            %% other malformed input is a generic 400. Queued pipelined
            %% responses go out first so the client attributes the error
            %% to the right request.
            S2 = flush_out(S),
            _ = roadrunner_conn:send_status(Socket, roadrunner_conn:parse_error_status(Reason)),
            exit_lingering(S2, rejected)
    end.

%% --- read_body phase ---
%%
%% Auto-buffering reads the full body synchronously via the recv
%% closure (passive `gen_tcp:recv` with the request_timeout deadline).
%% Manual buffering builds a body_reader the handler will pull from
%% via `roadrunner_req:read_body/1,2`.
%%
%% The framing is decided once, up front. An auto-mode request without
%% `Content-Length` or `Transfer-Encoding` has no body (RFC 9112 §6.3),
%% so it skips the recv closure entirely: the bodyless GET is the
%% common request, and nothing about it reads the socket. Any bytes
%% already buffered are the next pipelined request and stay in
%% `buffered`.
%%
%% The per-peer rate limit is checked first, from the headers alone, so a
%% request over its rate is answered 429 before any of its body is read.
%% The request is then routed, once, before its body is read: the match is
%% the one dispatch uses, and a matched route's own `max_content_length`
%% caps the body in place of the listener's, for the read itself, the
%% `100 Continue` decision and the early 413 alike. A route with its own
%% `max_concurrent_requests` gives the request a slot of it next, or turns
%% it away, and a shed listener's in-flight ceiling comes after that, the
%% same way: a request over either is answered 503 before its body is read,
%% any `100 Continue` is sent, or a handler runs. A request no route
%% answers (404, 405) takes neither slot. One that finds the listener's
%% rate-limit store or routes gone with it is refused (`refuse_gone/2`).
-spec read_body_phase(#loop_state{}, roadrunner_req:request(), integer()) -> no_return().
read_body_phase(
    #loop_state{cfg = #h1_cfg{rate_limit = RateLimit, listener_name = ListenerName}} = S,
    Req,
    Deadline
) ->
    case roadrunner_conn:rate_limit(RateLimit, Req, ListenerName) of
        allow ->
            route(S, Req, Deadline, S#loop_state.phase =:= first);
        {deny, RetryAfter} ->
            refuse_retry_later(S, 429, RetryAfter, roadrunner_conn:body_framing(Req));
        listener_gone ->
            refuse_gone(S, Req)
    end.

%% Route the request, then take the slots it needs.
%%
%% A handler that waits for messages runs in a process that had no request before this
%% one. So unless this process is `New`, the connection goes on in another first: where
%% the route's limits say so (`t:roadrunner_router:limits/0`), and for a client that asks
%% for a WebSocket.
-spec route(#loop_state{}, roadrunner_req:request(), integer(), boolean()) -> no_return().
route(#loop_state{cfg = #h1_cfg{dispatch = Dispatch}} = S, Req, Deadline, New) ->
    Resolved = roadrunner_conn:resolve_handler(Dispatch, Req),
    case Resolved of
        {ok, _Handler, _Bindings, _Pipeline, _State, {_Body, _Ceiling, _Fresh}} when not New ->
            go_on_in_new_process(S, Req, Deadline);
        {ok, _Handler, _Bindings, _Pipeline, _State, _Limits} when
            not New, is_map_key(asks_for_websocket, Req)
        ->
            go_on_in_new_process(S, Req, Deadline);
        {ok, _Handler, _Bindings, _Pipeline, _State, {_Body, undefined, _Fresh}} ->
            admit(S, Req, Deadline, Resolved);
        {ok, _Handler, _Bindings, _Pipeline, _State, {_Body, Ceiling, _Fresh}} ->
            take_route_slot(S, Req, Deadline, Resolved, Ceiling);
        {ok, _Handler, _Bindings, _Pipeline, _State, {_Body, Ceiling}} ->
            take_route_slot(S, Req, Deadline, Resolved, Ceiling);
        listener_gone ->
            refuse_gone(S, Req);
        _NoCeiling ->
            admit(S, Req, Deadline, Resolved)
    end.

%% The new process starts with the heap this one has learned its requests to need, and
%% routes the request again. The answers to requests pipelined ahead go out first, as they
%% would ahead of a stream. On a node without a process to spare the request is turned
%% away, as by a route that is full.
-spec go_on_in_new_process(#loop_state{}, roadrunner_req:request(), integer()) -> no_return().
go_on_in_new_process(S0, Req, Deadline) ->
    #loop_state{
        cfg = #h1_cfg{socket = Socket, proto_opts = ProtoOpts, kept = Kept},
        recv_mode = Mode,
        heap_floor = HeapFloor
    } = S = flush_out(S0),
    #proto_opts{handler_spawn_opts = SpawnOpts0} = ProtoOpts,
    SpawnOpts =
        case HeapFloor of
            undefined ->
                SpawnOpts0;
            {Floor, _Least, _Base, _Cap} ->
                lists:keystore(min_heap_size, 1, SpawnOpts0, {min_heap_size, Floor})
        end,
    no_process = roadrunner_fresh_process:go_on(
        Socket,
        active_count(Mode),
        SpawnOpts,
        roadrunner_leftovers:handed_on(Kept),
        ProtoOpts,
        fun(More) -> route(with_more(S, More), Req, Deadline, true) end
    ),
    refuse_route(S, Req, 1).

%% Bytes that came behind the request's head before its body is read.
-spec with_more(#loop_state{}, binary()) -> #loop_state{}.
with_more(S, ~"") ->
    S;
with_more(#loop_state{buffered = Buffered, recv_phase_bytes = Bytes} = S, More) ->
    S#loop_state{
        buffered = roadrunner_bin:append(Buffered, More),
        recv_phase_bytes = Bytes + byte_size(More)
    }.

%% A request that found its listener's routes or rate-limit store gone: the
%% connection outlived the listener (`roadrunner_listener:stop/1` does not
%% wait for its connections) and read the request before the stop's notice
%% reached it, or was never told, the listener keeping no registry
%% (`graceful_drain => false`). Nothing the request asks for is served any
%% more, so it is answered 503 before any handler runs and the connection
%% closes, as on a drain, lingering over a body the client may be sending.
-spec refuse_gone(#loop_state{}, roadrunner_req:request()) -> no_return().
refuse_gone(S, Req) ->
    S1 = flush_out(S),
    _ = roadrunner_conn:send_status(S1#loop_state.cfg#h1_cfg.socket, 503),
    case roadrunner_conn:body_framing(Req) of
        none -> exit_normal(S1, drained);
        _ -> exit_lingering(S1, drained)
    end.

%% A slot of the route's own `max_concurrent_requests`, waiting for one in
%% queue mode, or the request is turned away with a 503. The time spent
%% waiting is added to the request's deadline, so a request let in late
%% still has its full time to send its body.
-spec take_route_slot(
    #loop_state{},
    roadrunner_req:request(),
    integer(),
    roadrunner_conn:resolved(),
    roadrunner_route_keeper:ceiling()
) -> no_return().
take_route_slot(#loop_state{request_slot = Slot} = S, Req, Deadline, Resolved, Ceiling) ->
    Asked = erlang:monotonic_time(millisecond),
    case roadrunner_route_keeper:acquire(Ceiling) of
        {ok, Token} ->
            Waited = erlang:monotonic_time(millisecond) - Asked,
            admit(
                S#loop_state{request_slot = {route, Ceiling, Token, Slot}},
                Req,
                Deadline + Waited,
                Resolved
            );
        {refused, RetryAfter} ->
            refuse_route(S, Req, RetryAfter)
    end.

%% A request its route turned away. One without a body is answered like any
%% other response, `Retry-After` and all, and the connection carries on: a
%% route at its ceiling is no reason to close a connection that may next ask
%% for a route that is not. One with a body to come closes after the 503,
%% lingering over that body as for any refusal ahead of its read.
-spec refuse_route(#loop_state{}, roadrunner_req:request(), pos_integer()) -> no_return().
refuse_route(S, Req, RetryAfter) ->
    case roadrunner_conn:body_framing(Req) of
        none ->
            Headers = [{~"retry-after", integer_to_binary(RetryAfter)}],
            run_pipeline(S, roadrunner_route_keeper, without_body(S, Req), fun(Req1) ->
                {{503, Headers, ~""}, Req1}
            end);
        Framing ->
            refuse_retry_later(S, 503, RetryAfter, Framing)
    end.

%% A bodyless request as its handler would get it. In manual mode its reader
%% holds the requests pipelined behind it (`pipelined_leftover/2`).
-spec without_body(#loop_state{}, roadrunner_req:request()) -> roadrunner_req:request().
without_body(#loop_state{cfg = #h1_cfg{body_buffering = manual}} = S, Req) ->
    Reader = manual_reader(S, none, 0, erlang:monotonic_time(millisecond)),
    ok = roadrunner_conn:own_reader(Reader),
    Req#{body_reader => Reader};
without_body(_S, Req) ->
    Req#{body => <<>>}.

%% Take the request's in-flight slot when HTTP/1 is under the ceiling
%% (shed mode), or shed it: 503 + `Retry-After`, counted and reported as a
%% throttled request, as the multiplexed protocols do. A request no route
%% answers runs no handler, so it takes no slot.
-spec admit(#loop_state{}, roadrunner_req:request(), integer(), roadrunner_conn:resolved()) ->
    no_return().
admit(#loop_state{request_slot = undefined} = S, Req, Deadline, Resolved) ->
    route_and_read(S, Req, Deadline, Resolved);
admit(#loop_state{request_slot = Slot} = S, Req, Deadline, Resolved) ->
    case unrouted(Resolved) orelse take_request_slot(Slot) of
        true ->
            route_and_read(S, Req, Deadline, Resolved);
        {ok, Held} ->
            route_and_read(S#loop_state{request_slot = Held}, Req, Deadline, Resolved);
        {shed, RetryAfter} ->
            #loop_state{
                cfg = #h1_cfg{
                    proto_opts = #proto_opts{throttled_counter = Throttled}, listener_name = Name
                }
            } = S,
            ok = roadrunner_conn:throttled_telemetry(Name, Throttled, max_concurrent_requests),
            refuse_retry_later(S, 503, RetryAfter, roadrunner_conn:body_framing(Req))
    end.

-spec unrouted(roadrunner_conn:resolved()) -> boolean().
unrouted({ok, _Handler, _Bindings, _Pipeline, _State, _Limits}) -> false;
unrouted(_NotFoundOrNotAllowed) -> true.

%% The listener's slot, under the route's when the request holds one.
-spec take_request_slot(request_slot()) -> {ok, request_slot()} | {shed, pos_integer()}.
take_request_slot(undefined) ->
    {ok, undefined};
take_request_slot({idle, Max, Counter, Cell, Overload}) ->
    case roadrunner_conn:acquire_request_slot(Max, Counter, Cell, Overload, h1) of
        true -> {ok, {held, Max, Counter, Cell, Overload}};
        {shed, _RetryAfter} = Shed -> Shed
    end;
take_request_slot({route, Ceiling, Token, Slot}) ->
    case take_request_slot(Slot) of
        {ok, Held} -> {ok, {route, Ceiling, Token, Held}};
        {shed, _RetryAfter} = Shed -> Shed
    end.

%% Hand the request's in-flight slots back once it has ended: before the
%% next request on a kept-alive connection, on the way out, or as a
%% WebSocket session starts.
-spec release_request_slot(#loop_state{}) -> #loop_state{}.
release_request_slot(#loop_state{request_slot = {held, Max, Counter, Cell, Overload}} = S) ->
    ok = roadrunner_conn:release_request_slot(Max, Counter, Cell, Overload),
    S#loop_state{request_slot = {idle, Max, Counter, Cell, Overload}};
release_request_slot(#loop_state{request_slot = {route, Ceiling, Token, Slot}} = S) ->
    ok = roadrunner_route_keeper:release(Ceiling, Token),
    release_request_slot(S#loop_state{request_slot = Slot});
release_request_slot(S) ->
    S.

%% A request of a route with its own ceiling ran its handler in this
%% process, so what it built (a decoded body, a parsed form) is garbage on
%% this heap once it ends. Collected before the route's slot goes back, so
%% a connection kept alive, or a WebSocket session, does not hold on to
%% it; the ceiling then bounds that memory too.
-spec collect_route_heap(#loop_state{}) -> #loop_state{}.
collect_route_heap(#loop_state{request_slot = {route, _Ceiling, _Token, _Slot}} = S) ->
    true = erlang:garbage_collect(),
    S;
collect_route_heap(S) ->
    S.

%% Over its rate (429) or shed (503): queued pipelined responses go out
%% first so the response + close cannot overtake them, and the close
%% lingers over a body the client may be sending.
-spec refuse_retry_later(
    #loop_state{},
    429 | 503,
    pos_integer(),
    roadrunner_http1:framing()
) -> no_return().
refuse_retry_later(#loop_state{cfg = #h1_cfg{socket = Socket}} = S, Status, RetryAfter, Framing) ->
    S1 = flush_out(S),
    _ = roadrunner_conn:send_retry_later(Socket, Status, RetryAfter),
    case Framing of
        none -> exit_normal(S1, rejected);
        _ -> exit_lingering(S1, rejected)
    end.

-spec route_and_read(
    #loop_state{}, roadrunner_req:request(), integer(), roadrunner_conn:resolved()
) -> no_return().
route_and_read(#loop_state{cfg = #h1_cfg{body_buffering = BodyMode}} = S, Req, Deadline, Resolved) ->
    case {BodyMode, roadrunner_conn:body_framing(Req)} of
        {auto, none} ->
            dispatch_phase(S, Req#{body => <<>>}, Resolved);
        {manual, {error, FramingReason}} ->
            S2 = flush_out(S),
            ok = rejection(S2, FramingReason),
            _ = roadrunner_conn:send_status(
                S2#loop_state.cfg#h1_cfg.socket, roadrunner_conn:parse_error_status(FramingReason)
            ),
            exit_lingering(S2, rejected);
        {_, Framing} ->
            MaxCL = roadrunner_conn:body_cap(Resolved, S#loop_state.cfg#h1_cfg.max_content_length),
            case expect_answer(S, Req, Framing, MaxCL) of
                too_large ->
                    %% The client holds back a body over its cap for a 100:
                    %% the 413 goes out before it sends a byte of it, so
                    %% there is nothing to drain.
                    refuse_too_large(S);
                Answer ->
                    read_body(
                        BodyMode,
                        Answer,
                        grow_buffer(S, Framing, MaxCL),
                        Req,
                        Framing,
                        MaxCL,
                        Resolved,
                        Deadline
                    )
            end
    end.

%% A socket starts with the small `idle_recv_buffer`, which bounds what an
%% idle connection holds. A body larger than that, still to come, would
%% then arrive in many small reads, so before reading one the socket grows
%% to `recv_buffer` and keeps it for the rest of the connection: the driver
%% hands a freed buffer back to the next read that fits in it, so shrinking
%% again would not release it. Chunked bodies grow it too, as their size
%% is not known up front.
%% A declared length over the body cap `MaxCL` leaves it small: that body is
%% refused (413) without a read of it, and the reads that linger over it
%% are dropped.
%% A request head that filled the idle buffer and is still incomplete:
%% a client with large heads (many cookies) sends them on every request,
%% and a head split across reads costs about half a request again, so the
%% socket reads heads with `?HEAD_RECV_BUFFER` from here on. Bodies still
%% grow it to `Max` (`grow_buffer/3`). A first request head that outgrew
%% the idle buffer also counts what its socket still holds toward the
%% acceptors' turns (`count_first_held/1`).
-spec grow_for_head(#loop_state{}) -> #loop_state{}.
grow_for_head(#loop_state{grow_buffer = {Idle, _Max}, buffered = Buffered} = S) when
    byte_size(Buffered) >= Idle, Idle < ?HEAD_RECV_BUFFER
->
    ok = count_first_held(S),
    grow_head_buffer(S);
grow_for_head(S) ->
    S.

%% Grow the socket's buffer to the size request heads are read with, unless
%% it is that size or larger already.
-spec grow_head_buffer(#loop_state{}) -> #loop_state{}.
grow_head_buffer(#loop_state{grow_buffer = {Idle, Max}} = S) when Idle < ?HEAD_RECV_BUFFER ->
    Head = min(?HEAD_RECV_BUFFER, Max),
    _ = roadrunner_transport:setopts(S#loop_state.cfg#h1_cfg.socket, [{buffer, Head}]),
    S#loop_state{grow_buffer = head_grown(Head, Max)};
grow_head_buffer(S) ->
    S.

-spec head_grown(pos_integer(), pos_integer()) -> {pos_integer(), pos_integer()} | undefined.
head_grown(Max, Max) -> undefined;
head_grown(Head, Max) -> {Head, Max}.

-spec grow_buffer(
    #loop_state{},
    roadrunner_http1:framing(),
    roadrunner_router:body_limit()
) -> #loop_state{}.
grow_buffer(#loop_state{grow_buffer = undefined} = S, _Framing, _MaxCL) ->
    S;
grow_buffer(#loop_state{grow_buffer = {Idle, Max}, buffered = Buffered} = S, Framing, MaxCL) ->
    case large_body(Framing, byte_size(Buffered), Idle, MaxCL) of
        true ->
            _ = roadrunner_transport:setopts(S#loop_state.cfg#h1_cfg.socket, [{buffer, Max}]),
            S#loop_state{grow_buffer = undefined};
        false ->
            S
    end.

-spec large_body(
    roadrunner_http1:framing(),
    non_neg_integer(),
    pos_integer(),
    roadrunner_router:body_limit()
) -> boolean().
large_body(none, _Buffered, _Idle, _MaxCL) -> false;
large_body(chunked, _Buffered, _Idle, _MaxCL) -> true;
large_body({content_length, N}, _Buffered, _Idle, MaxCL) when N > MaxCL -> false;
large_body({content_length, N}, Buffered, Idle, _MaxCL) -> N - Buffered > Idle;
large_body({error, _}, _Buffered, _Idle, _MaxCL) -> false.

%% Under full sweeps (the default `fullsweep_after, 0`) a connection's heap
%% starts each request small and grows over several collections to what the
%% request needs. Keeping the heap the last request needed as the floor
%% (`min_heap_size`, up to `Cap`) lets the next request start at that size,
%% so a handler building a sizeable response collects a few times per
%% request instead of several. Sampled when the handler returns, before the
%% response is encoded. The heap's size changes only when the process
%% collects, so for a `{send, ...}` fun, which runs after the sample, the
%% next request reads what the fun grew the heap to. Raising the floor
%% resizes nothing at once either: the emulator keeps the new
%% `min_heap_size`, and the next collection sizes the heap to at least it.
%% A full sweep never shrinks the heap below the floor, so the floor does
%% not follow each request down; instead, every `?HEAP_FLOOR_RELEARN`
%% requests it drops back to `Least` and the next request sets it again.
%% Dropping it resizes nothing: the heap shrinks only at a collection that
%% finds it mostly empty, which a connection whose requests still need the
%% heap never makes, while one now serving smaller requests gives the
%% memory back.
%%
%% The floor never drops under `Least` (`?HEAP_FLOOR_LEAST`, or `Cap` when
%% that is lower) once the connection has served a request. The floor a
%% request teaches is the smallest heap that fits it, so a request that
%% allocates little still fills that heap and collects about once each
%% time. Such a heap is small, so a collection there costs mostly its
%% fixed price rather than the copying of what is live, and a larger heap
%% saves most of those collections for a few kilobytes. A connection that
%% has not served a request yet keeps `Base`.
-spec heap_floor(roadrunner_conn:proto_opts()) ->
    {pos_integer(), pos_integer(), pos_integer(), pos_integer()} | undefined.
heap_floor(#proto_opts{heap_floor = undefined}) ->
    undefined;
heap_floor(#proto_opts{heap_floor = Cap}) ->
    %% The base is the size this process was spawned with: the listener's
    %% `handler_spawn` `min_heap_size`, as the emulator rounded it up, or
    %% the emulator's default.
    {min_heap_size, Base} = erlang:process_info(self(), min_heap_size),
    %% With a `max_heap_size` the floor is off, the least one included: a
    %% raised `min_heap_size` makes every collection hold larger heaps, so
    %% it could take the connection over the limit when its own data would
    %% not. The limit is the one this process was spawned with, the
    %% listener's or the emulator's default then; a later change of the
    %% default (`erlang:system_flag/2`) does not reach it.
    case erlang:process_info(self(), max_heap_size) of
        {max_heap_size, #{size := 0}} when Cap > Base ->
            {Base, min(max(?HEAP_FLOOR_LEAST, Base), Cap), Base, Cap};
        {max_heap_size, _} ->
            undefined
    end.

-spec raise_heap_floor(#loop_state{}) -> #loop_state{}.
raise_heap_floor(#loop_state{heap_floor = undefined} = S) ->
    S;
raise_heap_floor(#loop_state{requests_served = Served} = S) when
    Served rem ?HEAP_FLOOR_RELEARN =:= 0
->
    #loop_state{heap_floor = {Floor, Least, Base, Cap}} = S,
    case Floor of
        Least ->
            S;
        _ ->
            _ = erlang:process_flag(min_heap_size, Least),
            S#loop_state{heap_floor = {Least, Least, Base, Cap}}
    end;
raise_heap_floor(#loop_state{heap_floor = {Cap, _Least, _Base, Cap}} = S) ->
    %% At the cap already: nothing to raise, so skip reading the heap.
    S;
raise_heap_floor(#loop_state{heap_floor = {Floor, Least, Base, Cap}} = S) ->
    {heap_size, Heap} = erlang:process_info(self(), heap_size),
    case min(max(Heap, Least), Cap) of
        Needed when Needed > Floor ->
            _ = erlang:process_flag(min_heap_size, Needed),
            S#loop_state{heap_floor = {Needed, Least, Base, Cap}};
        _ ->
            S
    end.

%% Back to `Base` before the process hibernates (it would otherwise wake at
%% the floor), runs a WebSocket session, which sizes its own heap, or
%% starts a `stream` or `loop` response, which can hold the connection for
%% long.
-spec reset_heap_floor(#loop_state{}) -> #loop_state{}.
reset_heap_floor(#loop_state{heap_floor = {Floor, Least, Base, Cap}} = S) when Floor > Base ->
    _ = erlang:process_flag(min_heap_size, Base),
    S#loop_state{heap_floor = {Base, Least, Base, Cap}};
reset_heap_floor(S) ->
    S.

%% RFC 9110 §10.1.1: how a request is answered for its `Expect` field before
%% its body is read. A client holding its body back for `Expect:
%% 100-continue` (no body bytes came with the headers, so it did wait) is
%% sent `too_large`, the 413 its body would earn, when its declared length is
%% over the body cap `MaxCL`, or else `continue`, the 100 that asks for it,
%% when the framing promises a body. `none` for everything else.
-spec expect_answer(
    #loop_state{},
    roadrunner_req:request(),
    roadrunner_http1:framing(),
    roadrunner_router:body_limit()
) -> continue | too_large | none.
expect_answer(#loop_state{buffered = ~""}, Req, Framing, MaxCL) ->
    case roadrunner_conn:expects_continue(Req) of
        true ->
            case Framing of
                chunked -> continue;
                {content_length, N} when N > MaxCL -> too_large;
                {content_length, N} when N > 0 -> continue;
                _ -> none
            end;
        false ->
            none
    end;
expect_answer(_S, _Req, _Framing, _MaxCL) ->
    none.

%% Read the body (auto mode) or hand the handler its reader (manual mode),
%% with the request's `Expect` answered. Auto mode asks for the body now.
%% Manual mode lets the middlewares and the handler decide from the
%% request's headers whether its body is wanted: the 100 goes out when the
%% handler first reads it (`roadrunner_conn:consume_body_reader/2` sends it,
%% from the body reader's `continue`). A handler that answers without
%% reading never asks: the client sends nothing, and the connection closes
%% after the response, as the client may still send the body once it stops
%% waiting. Queued pipelined responses go out ahead of the 100 either way.
%% The manual reads' minimum byte rate counts only the time they wait on
%% the client, so neither the wait for the 100 nor the time the handler
%% takes before or between its reads counts against it.
-spec read_body(
    roadrunner_listener:body_buffering(),
    continue | none,
    #loop_state{},
    roadrunner_req:request(),
    roadrunner_http1:framing(),
    roadrunner_router:body_limit(),
    roadrunner_conn:resolved(),
    integer()
) -> no_return().
read_body(
    auto,
    continue,
    #loop_state{cfg = #h1_cfg{socket = Socket}} = S,
    Req,
    Framing,
    MaxCL,
    Resolved,
    Deadline
) ->
    S1 = flush_out(S),
    ok = roadrunner_conn:send_continue(Socket),
    read_auto_body(S1, Req, Framing, MaxCL, Resolved, Deadline);
read_body(auto, none, S, Req, Framing, MaxCL, Resolved, Deadline) ->
    read_auto_body(S, Req, Framing, MaxCL, Resolved, Deadline);
read_body(manual, Answer, S, Req, Framing, MaxCL, Resolved, Deadline) ->
    BodyState = manual_reader(S, Framing, MaxCL, Deadline),
    case Answer of
        continue ->
            #loop_state{cfg = #h1_cfg{socket = Socket}} = S,
            Owed = atomics:new(1, []),
            Reader = BodyState#h1_body_reader{
                continue = {Socket, Owed, roadrunner_conn:body_source()}
            },
            ok = roadrunner_conn:own_reader(Reader),
            dispatch_phase(flush_out(S), Req#{body_reader => Reader}, Resolved);
        none ->
            ok = roadrunner_conn:own_reader(BodyState),
            dispatch_phase(S, Req#{body_reader => BodyState}, Resolved)
    end.

%% The reader of a manual-mode request, over what came with its head.
-spec manual_reader(
    #loop_state{}, roadrunner_http1:framing(), roadrunner_router:body_limit(), integer()
) -> #h1_body_reader{}.
manual_reader(
    #loop_state{buffered = Buffered, recv_phase_bytes = Request} = S, Framing, MaxCL, Deadline
) ->
    #loop_state{cfg = #h1_cfg{socket = Socket, min_rate = MinRate}} = S,
    roadrunner_conn:make_body_reader(
        Framing,
        Buffered,
        roadrunner_conn:make_reader_recv(Socket, MinRate, {Request, byte_size(Buffered)}),
        MaxCL,
        trailer_limits(S),
        Deadline
    ).

%% Auto mode with a body (or a framing error the read reports): read it
%% all before dispatch, under the request's body cap `MaxCL`; `Resolved` is
%% the request's routing, for dispatch.
-spec read_auto_body(
    #loop_state{},
    roadrunner_req:request(),
    roadrunner_http1:framing(),
    non_neg_integer(),
    roadrunner_conn:resolved(),
    integer()
) -> no_return().
read_auto_body(
    #loop_state{cfg = #h1_cfg{socket = Socket}, buffered = Buffered} = S,
    Req,
    Framing,
    MaxCL,
    Resolved,
    Deadline
) ->
    Recv = body_recv(S, Deadline),
    case roadrunner_conn:read_body(Framing, Buffered, Recv, MaxCL, trailer_limits(S)) of
        {ok, Body, Leftover} ->
            %% Leftover is bytes past the body — feed it
            %% back to the next read_request_phase iteration
            %% as pipelined leftover.
            dispatch_phase(S#loop_state{buffered = Leftover}, Req#{body => Body}, Resolved);
        {error, content_length_too_large} ->
            refuse_too_large(S);
        {error, request_timeout} ->
            S2 = flush_out(S),
            _ = roadrunner_conn:send_request_timeout(Socket),
            exit_normal(S2, request_timeout);
        {error, slow_client} ->
            exit_normal(S, slow_client);
        {error, drained} ->
            %% Listener draining while the peer was still
            %% uploading. No response: the request never
            %% completed, and the conn is going away anyway.
            exit_normal(S, drained);
        {error, BodyReason} ->
            S2 = flush_out(S),
            ok = rejection(S2, BodyReason),
            %% A chunked body's trailer block obeys the same header
            %% limits as request headers, so an oversized/too-many
            %% trailer reason maps to 431 the same way.
            _ = roadrunner_conn:send_status(
                Socket, roadrunner_conn:parse_error_status(BodyReason)
            ),
            exit_lingering(S2, rejected)
    end.

%% The body's recv closure: passive reads bounded by the request
%% deadline, with the anti-slowloris rate over the time they wait. All of
%% the request that is in already counts, `recv_phase_bytes`.
-spec body_recv(#loop_state{}, integer()) ->
    fun(() -> {ok, binary()} | {error, term()}).
body_recv(
    #loop_state{
        cfg = #h1_cfg{socket = Socket, min_rate = MinRate},
        buffered = Buffered,
        recv_phase_bytes = Request
    },
    Deadline
) ->
    roadrunner_conn:make_recv(Socket, Deadline, MinRate, {Request, byte_size(Buffered)}).

%% Trailer headers (chunked bodies) obey the same caps as request
%% headers; the request-line cap doesn't apply to a trailer block.
-spec trailer_limits(#loop_state{}) -> {pos_integer(), pos_integer(), pos_integer()}.
trailer_limits(#loop_state{
    cfg = #h1_cfg{http1_limits = {_ReqLine, MaxHdrLine, MaxHdrBlock, MaxHdrCount}}
}) ->
    {MaxHdrLine, MaxHdrBlock, MaxHdrCount}.

%% --- dispatch phase ---
%%
%% Take the request's resolved handler (routed in `route/3`),
%% run its middleware pipeline bracketed by request_start / request_stop |
%% request_exception telemetry. The 5 returned response shapes (buffered,
%% stream, loop, sendfile, websocket) dispatch to their respective
%% writers via `dispatch_response/4`; a `{send, ...}` fun writes its
%% own response (`send_phase/7`).
-spec dispatch_phase(#loop_state{}, roadrunner_req:request(), roadrunner_conn:resolved()) ->
    no_return().
dispatch_phase(#loop_state{cfg = #h1_cfg{socket = Socket}} = S, Req, Resolved) ->
    case Resolved of
        {ok, Handler, Bindings, Pipeline, _State, _Limits} ->
            run_pipeline(S, Handler, Req#{bindings => Bindings}, Pipeline);
        {method_not_allowed, Allowed} ->
            %% Path matched but no route answers this method: 405 + Allow
            %% before any pipeline runs (the method gate is a routing
            %% decision, ahead of per-route middleware).
            S1 = flush_out(S),
            _ = roadrunner_conn:send_method_not_allowed(Socket, Allowed),
            exit_unread(S1);
        not_implemented ->
            %% As above, for a method that no route of the listener answers.
            S1 = flush_out(S),
            _ = roadrunner_conn:send_status(Socket, 501),
            exit_unread(S1);
        not_found ->
            S1 = flush_out(S),
            _ = roadrunner_conn:send_not_found(Socket),
            exit_unread(S1)
    end.

-spec run_pipeline(
    #loop_state{},
    module(),
    roadrunner_req:request(),
    roadrunner_middleware:next()
) -> no_return().
run_pipeline(S, Handler, #{method := Method} = Req, Pipeline) ->
    Span = roadrunner_event:request_start(Req),
    try checked_result(S, Handler, Method, Pipeline(Req)) of
        {{send, Headers, Fun}, Req2} ->
            send_phase(raise_heap_floor(S), Handler, Method, Req2, Headers, Fun, Span);
        {Response, Req2} when element(1, Response) =:= stream; element(1, Response) =:= loop ->
            writer_phase(raise_heap_floor(S), Handler, Method, Req2, Response, Span);
        {Response, Req2} ->
            S2 = raise_heap_floor(S),
            case dispatch_response(S2, Handler, asked_with(Method, Req2), Response) of
                {ws_upgrade, Run, S3} ->
                    %% The 101 is out: the WebSocket session now runs in
                    %% this process until it ends and calls the close path
                    %% `ws_finish/3` builds. `request_stop` fires there, so
                    %% its timing (response writer finished) matches the
                    %% other writer-owned shapes.
                    Run(
                        ws_finish(
                            release_request_slot(collect_route_heap(reset_heap_floor(S3))),
                            Span,
                            Response
                        )
                    );
                {ws_crashed, Class, Reason, Stack, S3} ->
                    %% Upgrade options the session cannot run with: a
                    %% handler bug, found before anything was sent.
                    handler_crashed(S3, Handler, Span, Class, Reason, Stack);
                {ws_rejected, Status, S3} ->
                    %% The upgrade was refused, its 400, 426 or 500 already
                    %% sent: that is the status the request ends with.
                    ok = roadrunner_event:request_stop(Span, Status, websocket),
                    finishing_phase(S3, Req2, Response);
                {response_crashed, Class, Reason, Stack, S3} ->
                    %% A response that cannot be put on the wire (a header
                    %% with CR, LF or NUL, a value that is not a binary, a file
                    %% that is not there): a handler bug, found before any of
                    %% it was sent.
                    handler_crashed(S3, Handler, Span, Class, Reason, Stack);
                {cut, S3} ->
                    %% The file could not be sent to its end (it is shorter
                    %% than its length, or the socket failed): the client was
                    %% told of more than it gets, so nothing can follow. Nor
                    %% can it when a write within a pipelined burst failed.
                    ok = roadrunner_event:request_stop(
                        Span,
                        roadrunner_conn:response_status(Response),
                        roadrunner_conn:response_kind(Response)
                    ),
                    exit_unread(S3);
                #loop_state{} = S3 ->
                    ok = roadrunner_event:request_stop(
                        Span,
                        roadrunner_conn:response_status(Response),
                        roadrunner_conn:response_kind(Response)
                    ),
                    finishing_phase(S3, Req2, Response)
            end
    catch
        Class:Reason:Stack ->
            handler_crashed(S, Handler, Span, Class, Reason, Stack)
    end.

%% A `{stream, ...}` or `{loop, ...}` response, which can last for as long as the client
%% stays. Nothing here may keep the request, its body or the response alive until then,
%% so what the end needs of them is taken out before.
-spec writer_phase(
    #loop_state{},
    module(),
    binary(),
    roadrunner_req:request(),
    roadrunner_handler:response(),
    roadrunner_event_handler:span()
) -> no_return().
writer_phase(S, Handler, Method, Req, Response, Span) ->
    Status = roadrunner_conn:response_status(Response),
    Kind = roadrunner_conn:response_kind(Response),
    Unread = maps:with([body_reader], Req),
    case dispatch_response(S, Handler, asked_with(Method, Req), Response) of
        #loop_state{} = S1 ->
            ok = roadrunner_event:request_stop(Span, Status, Kind),
            writer_finish(S1, Unread);
        {response_crashed, Class, Reason, Stack, S1} ->
            %% As for the other shapes: found before any of it was sent.
            handler_crashed(S1, Handler, Span, Class, Reason, Stack);
        {writer_crashed, Class, Reason, Stack, S1} ->
            %% A stream fun or a loop's `handle_info/3` raised with
            %% the head already sent, often on a write to a client
            %% that is gone: the connection only closes.
            ok = report_crash(S1, Handler, Span, Class, Reason, Stack),
            exit_unread(S1)
    end.

%% The request with the method that its client sent. A middleware may give the handler
%% another one, but the client reads the response as one to its own.
-spec asked_with(binary(), roadrunner_req:request()) -> roadrunner_req:request().
asked_with(Method, #{method := Method} = Req) -> Req;
asked_with(Method, Req) -> Req#{method := Method}.

%% A handler crash: `request_exception`, the crash logged, then a 500
%% after any queued pipelined responses, and the connection closes.
-spec handler_crashed(
    #loop_state{},
    module(),
    roadrunner_event_handler:span(),
    error | exit | throw,
    term(),
    erlang:stacktrace()
) -> no_return().
handler_crashed(S0, Handler, Span, Class, Reason, Stack) ->
    ok = report_crash(S0, Handler, Span, Class, Reason, Stack),
    #loop_state{cfg = #h1_cfg{socket = Socket}} = S = flush_out(S0),
    _ = roadrunner_conn:send_internal_error(Socket),
    exit_unread(S).

-spec report_crash(
    #loop_state{},
    module(),
    roadrunner_event_handler:span(),
    error | exit | throw,
    term(),
    erlang:stacktrace()
) -> ok.
report_crash(
    #loop_state{cfg = #h1_cfg{listener_name = ListenerName}}, Handler, Span, Class, Reason, Stack
) ->
    ok = roadrunner_event:request_exception(Span, Class, Reason, Stack),
    {Shown, ShownStack} = roadrunner_crash_log:shown(
        ListenerName, Reason, Stack
    ),
    logger:error(#{
        msg => "roadrunner handler crashed",
        handler => Handler,
        class => Class,
        reason => Shown,
        stacktrace => ShownStack
    }).

%% The handler's return, its response ready to be sent. It runs under the
%% handler's `try`, so a return of another shape is answered as a crash of
%% the handler, before any of it is sent.
%%
%% Keep-alive-vs-close is decided here, BEFORE the response is sent, so a
%% server-initiated close (count ceiling) lands on the wire as
%% `Connection: close` — see `ensure_close_signaled/4`. A handler-returned
%% 1xx becomes a 500 first, so the close signal, the response sent and
%% telemetry all see the 500.
-spec checked_result(#loop_state{}, module(), Method :: binary(), roadrunner_handler:result()) ->
    roadrunner_handler:result().
checked_result(_S, _Handler, _Method, {{send, Headers, Fun}, Req} = Result) when
    is_list(Headers), is_function(Fun, 1), ?IS_REQUEST(Req)
->
    Result;
checked_result(S, Handler, Method, {Response0, Req}) when ?IS_REQUEST(Req) ->
    Response = roadrunner_conn:checked_response(
        roadrunner_conn:final_response(h1, Handler, Response0)
    ),
    {ensure_close_signaled(S, Method, Req, Response), Req};
checked_result(_S, _Handler, _Method, Returned) ->
    error({bad_return, Returned}).

%% Run a `{send, ...}` fun. One that caught a crash of the writer is a crash of
%% the handler too, and what went out is unknown then, so the connection only
%% closes.
-spec run_sender(
    module(),
    roadrunner_send:sender(),
    roadrunner_http:headers(),
    roadrunner_req:request(),
    roadrunner_send_writer:emit()
) -> roadrunner_send_writer:outcome().
run_sender(Handler, Fun, Headers, Req, Emit) ->
    try
        roadrunner_send_writer:run(Handler, Fun, Headers, Req, Emit)
    catch
        Class:Reason:Stack -> {crashed, Class, Reason, Stack, open}
    end.

%% A `{send, Headers, Fun}` response: the fun writes the wire itself, as
%% it runs, through `send_emit/3`; this process then finishes the
%% request on what it sent, as it does for the shape that was sent. The fun
%% runs under its own `try` (`roadrunner_send_writer:run/5`): a crash before a
%% final response is answered 500, as a handler crash is, and one after it
%% closes the connection.
-spec send_phase(
    #loop_state{},
    module(),
    Method :: binary(),
    roadrunner_req:request(),
    roadrunner_http:headers(),
    roadrunner_send:sender(),
    roadrunner_event_handler:span()
) -> no_return().
send_phase(S0, Handler, Method, Req, Headers, Fun, Span) ->
    %% Queued pipelined responses go out ahead of anything the fun sends.
    #loop_state{cfg = #h1_cfg{socket = Socket}} = S = flush_out(S0),
    case run_sender(Handler, Fun, Headers, Req, send_emit(S, Handler, Method)) of
        {done, {websocket, _Status, {session, Upgrade, Run}}, _Req2} ->
            %% The fun answered with an upgrade: run the session here, as
            %% for a returned one; `request_stop` fires when it ends.
            Run(
                ws_finish(
                    release_request_slot(collect_route_heap(reset_heap_floor(S))),
                    Span,
                    Upgrade
                )
            );
        {done, {Kind, Status, SentHeaders}, Req2} ->
            ok = roadrunner_event:request_stop(Span, Status, Kind),
            send_finish(S, Req2, Kind, SentHeaders);
        {closed, {Kind, Status, _SentHeaders}} ->
            %% The fun stopped on purpose (`{shutdown, _}`): what it read of
            %% the body is unknown, so the connection closes.
            ok = roadrunner_event:request_stop(Span, Status, Kind),
            exit_unread(S);
        {crashed, Class, Reason, Stack, Sent} ->
            ok = report_crash(S, Handler, Span, Class, Reason, Stack),
            _ = crash_answer(Sent, Socket),
            exit_unread(S)
    end.

%% A 500 for a fun that crashed before its final response; after it, the
%% connection only closes.
-spec crash_answer(none | complete | open, roadrunner_transport:socket()) ->
    ok | {error, term()}.
crash_answer(none, Socket) -> roadrunner_conn:send_internal_error(Socket);
crash_answer(_Sent, _Socket) -> ok.

%% A complete or file response is keep-alive eligible on the headers it went
%% out with, a streamed one closes, as for the shapes themselves.
-spec send_finish(
    #loop_state{},
    roadrunner_req:request(),
    buffered | stream | sendfile | websocket,
    roadrunner_http:headers() | rejected
) -> no_return().
send_finish(S, Req, Kind, _Headers) when Kind =:= stream; Kind =:= websocket ->
    %% A refused upgrade already answered and closes, as for a returned one.
    writer_finish(S, Req);
send_finish(S, Req, _Kind, Headers) ->
    buffered_finish(S, Req, Headers).

%% `roadrunner_send`'s writer for this connection. Each final response
%% goes out at once, `Connection: close` added when the server closes after
%% it (`with_close_if_closing/5`, on the request the fun holds then), and
%% reports the headers it went out with for the keep-alive decision. A
%% complete one answers the client, so a 100 Continue still owed is not
%% sent after it (`roadrunner_conn:skip_continue/1`); a stream sends it
%% first. `Method` is the one that the client sent (`asked_with/2`).
-spec send_emit(#loop_state{}, module(), Method :: binary()) -> roadrunner_send_writer:emit().
send_emit(#loop_state{cfg = #h1_cfg{socket = Socket, alt_svc = AltSvc}} = S, Handler, Method) ->
    fun
        ({inform, Status, Headers}, Req) ->
            send_interim(Socket, Status, Headers, AltSvc, Req);
        ({reply, Status, Headers0, Body}, Req) ->
            ok = roadrunner_conn:skip_continue(Req),
            Headers = with_close_if_closing(S, Method, Req, Status, Headers0),
            Size = body_size(Body),
            Resp = roadrunner_http1:response(
                Status,
                framed(Method, Status, Headers, Size),
                reply_body(Method, Status, Body),
                AltSvc
            ),
            Result = roadrunner_event:response_send(
                roadrunner_transport:send(Socket, Resp, reply_size(Method, Status, Size)),
                buffered_response
            ),
            {Result, Status, Headers};
        ({stream, Status, Headers}, Req) ->
            %% The heap floor drops before the stream starts, as for a
            %% returned one. The connection closes after a stream, so the
            %% state it leaves is never read again.
            #loop_state{} = disarm(reset_heap_floor(S)),
            ok = roadrunner_conn:continue_before_stream(Req),
            {Framing, Head} = stream_head(Status, Headers, AltSvc, asked_with(Method, Req)),
            {Result, Send} = roadrunner_stream_response:start(Socket, Head, Framing),
            {roadrunner_send_writer:started(Result, Send), Status, Headers};
        ({sendfile, Status, Headers0, Spec}, Req) ->
            ok = roadrunner_conn:skip_continue(Req),
            Headers = with_close_if_closing(S, Method, Req, Status, Headers0),
            File = {sendfile, Status, Headers, Spec},
            case dispatch_response(S, Handler, asked_with(Method, Req), File) of
                #loop_state{} ->
                    {ok, Status, Headers};
                {response_crashed, error, {unreadable_file, Reason}, [], _S} ->
                    {{unread, Reason}, Status, Headers};
                {cut, _S} ->
                    %% Nothing can follow, as for a returned one. The client
                    %% learns it now, whatever the fun still does. A TLS
                    %% socket closed while active says nothing more, so it is
                    %% made passive first: a read of the rest of the request
                    %% body then ends at once.
                    #loop_state{} = disarm(S),
                    ok = roadrunner_transport:close_sent(Socket, wait),
                    {ok, Status, with_close(Headers)}
            end;
        ({websocket, Mod, State, Opts} = Upgrade, Req) ->
            case dispatch_websocket(S, asked_with(Method, Req), Mod, State, Opts) of
                {ws_upgrade, Run, _S} ->
                    {ok, 101, {session, Upgrade, Run}};
                {ws_rejected, Status, _S} ->
                    {{error, rejected}, Status, rejected};
                {ws_crashed, Class, Reason, Stack, _S} ->
                    %% Nothing went out and the socket is as it was: the
                    %% call raises in the fun, which crashes before a final
                    %% response and is answered 500, or catches it and
                    %% answers itself.
                    erlang:raise(Class, Reason, Stack)
            end;
        ({cancel_after, _Ms}, _Req) ->
            %% The fun runs in the connection process itself: nothing
            %% could stop it at the deadline.
            {error, not_supported};
        (monitor_connection, _Req) ->
            %% It ends with the connection process it runs in.
            {error, not_supported}
    end.

%% RFC 9110 §15.2: a server MUST NOT send a 1xx response to an HTTP/1.0
%% client, so an interim response to one is skipped.
-spec send_interim(
    roadrunner_transport:socket(),
    roadrunner_http:status(),
    roadrunner_http:headers(),
    binary() | undefined,
    roadrunner_req:request()
) -> ok | {error, term()}.
send_interim(_Socket, _Status, _Headers, _AltSvc, #{version := {1, 0}}) ->
    ok;
send_interim(Socket, Status, Headers, AltSvc, _Req) ->
    roadrunner_event:response_send(
        roadrunner_transport:send(
            Socket, roadrunner_http1:response(Status, Headers, ~"", AltSvc), 0
        ),
        interim_response
    ).

%% A response to HEAD (RFC 9110 §9.3.2), a 204 and a 304 (§6.4.1) and a 205 (§15.3.6)
%% carry no content.
-spec reply_body(binary(), roadrunner_http:status(), iodata()) -> iodata().
reply_body(~"HEAD", _Status, _Body) -> ~"";
reply_body(_Method, Status, _Body) when Status =:= 204; Status =:= 205; Status =:= 304 -> ~"";
reply_body(_Method, _Status, Body) -> Body.

-spec reply_size(binary(), roadrunner_http:status(), non_neg_integer()) -> non_neg_integer().
reply_size(~"HEAD", _Status, _Size) -> 0;
reply_size(_Method, Status, _Size) when Status =:= 204; Status =:= 205; Status =:= 304 -> 0;
reply_size(_Method, _Status, Size) -> Size.

%% RFC 9112 §9.6: a server that closes the connection after a response SHOULD
%% say so on it, also when the client asked for the close. A close the client
%% cannot infer (`max_keep_alive_requests` reached, and the other cases
%% `with_close_if_closing/5` lists) matters most: a fronting proxy (nginx,
%% ngrok) then stops reusing the connection, instead of racing a request onto
%% it. Buffered + sendfile share Content-Length framing and are keep-alive
%% eligible, so they get the header here. Websocket has already switched
%% protocols (its 101 carried `Connection: Upgrade`), and the head of a
%% stream / loop always has the header (`roadrunner_stream_response:head/3`),
%% so the three pass through this helper untouched.
-spec ensure_close_signaled(
    #loop_state{}, Method :: binary(), roadrunner_req:request(), roadrunner_handler:response()
) -> roadrunner_handler:response().
ensure_close_signaled(S, Method, Req, {Status, Headers, Body}) when is_integer(Status) ->
    {Status, with_close_if_closing(S, Method, Req, Status, Headers), Body};
ensure_close_signaled(S, Method, Req, {sendfile, Status, Headers, Spec}) when is_integer(Status) ->
    {sendfile, Status, with_close_if_closing(S, Method, Req, Status, Headers), Spec};
ensure_close_signaled(_S, _Method, _Req, Response) ->
    Response.

%% Prepend `Connection: close` when the connection closes after this response:
%% the client asked for that, or sent HTTP/1.0 without `keep-alive` (the
%% response says HTTP/1.1, where a connection stays open unless told), this
%% request trips the keep-alive ceiling, the handler answered without asking
%% for a body the client holds back for a 100 Continue (`read_body/8`; RFC 9110
%% §10.1.1 asks a server answering before the body to say whether it closes),
%% or the request declared a manual-mode body over its cap, which is never
%% read, or whose read failed or is unaccounted for
%% (`roadrunner_conn:closes_after/1`), so the connection cannot go on past it.
%% So it does after content that the handler has put a transfer coding on
%% itself, as then only the handler knows where it ends (`own_coding/3`).
%% In the common case the response has no `connection` header, so the prepend
%% is the only token; if a handler set one without `close`, `close` is the
%% first token on the wire and takes precedence (RFC 9112 §9.6). Every other
%% case is left byte-for-byte unchanged.
-spec with_close_if_closing(
    #loop_state{},
    Method :: binary(),
    roadrunner_req:request(),
    roadrunner_http:status(),
    roadrunner_http:headers()
) -> roadrunner_http:headers().
with_close_if_closing(S, Method, Req, Status, Headers) ->
    case own_coding(Method, Status, Headers) orelse body_ends_connection(S, Req) of
        true -> with_close(Headers);
        false -> close_if_last(S, Req, Headers)
    end.

-spec body_ends_connection(#loop_state{}, roadrunner_req:request()) -> boolean().
body_ends_connection(#loop_state{cfg = #h1_cfg{body_buffering = manual}}, Req) ->
    roadrunner_conn:closes_after(maps:get(body_reader, Req, none));
body_ends_connection(_S, _Req) ->
    false.

%% Whether content goes out that the handler has put a transfer coding on itself, as chunks.
-spec own_coding(Method :: binary(), roadrunner_http:status(), roadrunner_http:headers()) ->
    boolean().
own_coding(~"HEAD", _Status, _Headers) -> false;
own_coding(_Method, Status, _Headers) when Status =:= 204; Status =:= 205; Status =:= 304 -> false;
own_coding(_Method, _Status, Headers) -> is_coded(Headers).

-spec is_coded(roadrunner_http:headers()) -> boolean().
is_coded([{Name, _} | Rest]) ->
    roadrunner_http:framing_field(Name) =:= coding orelse is_coded(Rest);
is_coded([]) ->
    false.

%% The response that reaches `max_keep_alive_requests` is the
%% connection's last. An integer sorts below every atom, so `infinity` is
%% never reached. Below that the client decides: the handler's headers are
%% left out, as one that asks for the close says it itself.
-spec close_if_last(#loop_state{}, roadrunner_req:request(), roadrunner_http:headers()) ->
    roadrunner_http:headers().
close_if_last(
    #loop_state{cfg = #h1_cfg{max_keep_alive_requests = Max}, requests_served = Served},
    _Req,
    Headers
) when
    Served >= Max
->
    with_close(Headers);
close_if_last(_S, Req, Headers) ->
    case roadrunner_conn:keep_alive_decision(Req, []) of
        keep_alive -> Headers;
        close -> with_close(Headers)
    end.

-spec with_close(roadrunner_http:headers()) -> roadrunner_http:headers().
with_close(Headers) ->
    case roadrunner_conn:says_close(Headers) of
        true -> Headers;
        false -> [{~"connection", ~"close"} | Headers]
    end.

%% Queue an encoded buffered response — or write it now. `buffered`
%% still holding inbound bytes means at least a fragment of the next
%% pipelined request is already in hand, so the response can wait for
%% the batch: it reaches the wire in one `flush_out/1` write at the
%% next socket boundary, and a pipelined burst pays one send instead
%% of one per response (the client receives the batch as one segment).
%% An empty `buffered` sends at dispatch — the same send point as the
%% immediate-send shape this replaces. The first clause is the
%% non-pipelined common case and touches NO loop-state (a measured
%% ~3-4% of single-in-flight throughput was two record copies per
%% request); the second closes out a burst by flushing the batch with
%% its last response appended. The last flushes within a burst, once the
%% batch has come to `?FLUSH_SIZE`, so a connection never holds more than
%% that and one response: a client that pipelines small requests for large
%% responses and reads none of them has it wait on the socket. When that
%% write fails nothing can follow, and the requests behind it are not
%% answered.
-spec queue_response(#loop_state{}, iodata(), non_neg_integer()) ->
    #loop_state{} | {cut, #loop_state{}}.
queue_response(
    #loop_state{cfg = #h1_cfg{socket = Socket}, buffered = <<>>, out = []} = S, Resp, Size
) ->
    _ = roadrunner_event:response_send(
        roadrunner_transport:send(Socket, Resp, Size), buffered_response
    ),
    S;
queue_response(#loop_state{buffered = <<>>, out = Out, out_size = OutSize} = S, Resp, Size) ->
    flush_out(S#loop_state{out = [Out | Resp], out_size = OutSize + Size + ?HEAD_SIZE});
queue_response(#loop_state{out = Out, out_size = OutSize} = S, Resp, Size) when
    OutSize + Size < ?FLUSH_SIZE
->
    S#loop_state{out = [Out | Resp], out_size = OutSize + Size + ?HEAD_SIZE};
queue_response(
    #loop_state{cfg = #h1_cfg{socket = Socket}, out = Out, out_size = OutSize} = S, Resp, Size
) ->
    Sent = roadrunner_event:response_send(
        roadrunner_transport:send(Socket, [Out | Resp], OutSize + Size), buffered_response
    ),
    S1 = S#loop_state{out = [], out_size = 0},
    case Sent of
        ok -> S1;
        {error, _} -> {cut, S1}
    end.

%% Write everything queued since the last flush in ONE send and reset
%% the accumulator. A send failure funnels through the same
%% `response_send` failure telemetry the per-response sends used, and
%% is otherwise discovered on the next socket operation — identical to
%% the immediate-send shape this replaces.
-spec flush_out(#loop_state{}) -> #loop_state{}.
flush_out(#loop_state{out = []} = S) ->
    S;
flush_out(#loop_state{cfg = #h1_cfg{socket = Socket}, out = Out, out_size = OutSize} = S) ->
    _ = roadrunner_event:response_send(
        roadrunner_transport:send(Socket, Out, OutSize), buffered_response
    ),
    S#loop_state{out = [], out_size = 0}.

%% Dispatches the 5 response shapes that match the
%% `roadrunner_handler:result/0` type. Stream / loop /
%% sendfile / websocket force connection close (the underlying
%% writers manage their own keep-alive semantics — generally none).
%% Buffered responses (the 3-tuple shapes) are QUEUED, not sent — see
%% `queue_response/2`; writer-owned shapes flush the queue first so
%% wire order matches dispatch order. Returns the updated loop state,
%% `{ws_upgrade, Run, _}` when a WebSocket upgrade was answered,
%% `{ws_rejected, Status, _}` when it was refused with `Status`,
%% `{ws_crashed, ...}` when its options could not be run with, or
%% `{response_crashed, ...}` when the response's head could not be
%% encoded (`roadrunner_http1:encode_headers/1` refuses a header with CR,
%% LF or NUL, or one that is not a binary), or `{writer_crashed, ...}` when
%% a stream or a loop raised after its head went out (`run_writer/2`). The
%% encode runs under its own `try`, so a valid response pays for no
%% separate check.
-spec dispatch_response(
    #loop_state{},
    module(),
    roadrunner_req:request(),
    roadrunner_handler:response()
) -> #loop_state{} | {cut, #loop_state{}} | ws_upgrade() | response_crashed() | writer_crashed().
dispatch_response(S0, _Handler, Req, {websocket, Mod, State}) when is_atom(Mod) ->
    dispatch_websocket(S0, Req, Mod, State, #{});
dispatch_response(S0, _Handler, Req, {websocket, Mod, State, Opts}) when
    is_atom(Mod), is_map(Opts)
->
    dispatch_websocket(S0, Req, Mod, State, Opts);
dispatch_response(
    #loop_state{cfg = #h1_cfg{socket = Socket, alt_svc = AltSvc}} = S0,
    _Handler,
    Req,
    {stream, Status, Headers0, Fun}
) when
    is_function(Fun, 1)
->
    %% The stream writer owns the wire from here — flush queued
    %% responses ahead of its first bytes, and the 100 a client may still
    %% hold its body back for ahead of the head. The heap floor drops
    %% first: a stream can run for long, and would otherwise hold the
    %% heap the requests before it needed for all that time.
    try stream_head(Status, Headers0, AltSvc, Req) of
        {Framing, Head} ->
            S = flush_out(disarm(reset_heap_floor(S0))),
            ok = roadrunner_conn:continue_before_stream(Req),
            run_writer(S, fun() -> roadrunner_stream_response:run(Socket, Head, Fun, Framing) end)
    catch
        Class:Reason:Stack -> {response_crashed, Class, Reason, Stack, S0}
    end;
dispatch_response(
    #loop_state{cfg = #h1_cfg{socket = Socket, alt_svc = AltSvc}} = S0,
    Handler,
    Req,
    {loop, Status, Headers0, LoopState}
) when
    is_integer(Status)
->
    %% A loop response lives as long as its handler keeps it, so the heap
    %% floor drops first, as for a stream.
    try stream_head(Status, Headers0, AltSvc, Req) of
        {Framing, Head} ->
            S = flush_out(disarm(reset_heap_floor(S0))),
            ok = roadrunner_conn:continue_before_stream(Req),
            run_writer(S, fun() ->
                roadrunner_loop_response:run(Socket, Head, Handler, LoopState, Framing)
            end)
    catch
        Class:Reason:Stack -> {response_crashed, Class, Reason, Stack, S0}
    end;
dispatch_response(
    #loop_state{cfg = #h1_cfg{socket = Socket, alt_svc = AltSvc}} = S0,
    _Handler,
    #{method := Method},
    {sendfile, Status, Headers0, {Filename, Offset, Length}}
) when
    is_integer(Status)
->
    %% The file goes out on its own (via kernel sendfile when it is large),
    %% so queued responses are flushed ahead of it.
    try roadrunner_http1:response(Status, framed(Method, Status, Headers0, Length), ~"", AltSvc) of
        Head ->
            S = flush_out(S0),
            case Status of
                _ when Method =:= ~"HEAD"; Status =:= 204; Status =:= 205; Status =:= 304 ->
                    _ = roadrunner_event:response_send(
                        roadrunner_transport:send(Socket, Head, 0), sendfile_response_head
                    ),
                    S;
                _ ->
                    case roadrunner_transport:send_file(Socket, Head, Filename, Offset, Length) of
                        {unread, Reason} ->
                            {response_crashed, error, {unreadable_file, Reason}, [], S};
                        SendResult ->
                            _ = roadrunner_event:response_send(SendResult, sendfile_body),
                            case SendResult of
                                ok -> S;
                                {error, _} -> {cut, S}
                            end
                    end
            end
    catch
        Class:Reason:Stack -> {response_crashed, Class, Reason, Stack, S0}
    end;
%% Buffered (3-tuple) response shape. RFC 9110 §9.3.2: HEAD must NOT
%% include a message body — match on `method := ~"HEAD"` in the
%% function head and emit the response with an empty body. Free
%% pattern-match dispatch (no `maps:get(method, _)` per response).
dispatch_response(
    #loop_state{cfg = #h1_cfg{alt_svc = AltSvc}} = S,
    _Handler,
    #{method := ~"HEAD"},
    {Status, Headers0, Body}
) when
    is_integer(Status)
->
    try
        Headers = framed(~"HEAD", Status, Headers0, body_size(Body)),
        roadrunner_http1:response(Status, Headers, ~"", AltSvc)
    of
        Resp -> queue_response(S, Resp, 0)
    catch
        Class:Reason:Stack -> {response_crashed, Class, Reason, Stack, S}
    end;
dispatch_response(S, Handler, Req, {Status, Headers, Body}) when
    (Status =:= 204 orelse Status =:= 205 orelse Status =:= 304), Body =/= ~""
->
    %% None carries content (RFC 9110 §6.4.1, §15.3.6): the client would read the
    %% body as the start of the next response.
    dispatch_response(S, Handler, Req, {Status, Headers, ~""});
dispatch_response(
    #loop_state{cfg = #h1_cfg{alt_svc = AltSvc}} = S,
    _Handler,
    #{method := Method},
    {Status, Headers0, Body}
) when
    is_integer(Status)
->
    try
        Size = body_size(Body),
        roadrunner_http1:response(Status, framed(Method, Status, Headers0, Size), Body, AltSvc)
    of
        Resp -> queue_response(S, Resp, Size)
    catch
        Class:Reason:Stack -> {response_crashed, Class, Reason, Stack, S}
    end.

%% How the body of a stream or a loop goes out, with the head that says so.
-spec stream_head(
    roadrunner_http:status(),
    roadrunner_http:headers(),
    binary() | undefined,
    roadrunner_req:request()
) -> {roadrunner_stream_response:framing(), iodata()}.
stream_head(Status, Headers, AltSvc, Req) ->
    Framing = roadrunner_stream_response:framing(Req, Status),
    AutoHeaders = roadrunner_http:auto_headers(Headers, AltSvc),
    {Framing, roadrunner_stream_response:head(Status, AutoHeaders, Framing)}.

%% Run a stream's or a loop's writer, the handler's code in this process:
%% a raise is returned, so the connection still ends through its close path
%% and gives its slots back. An exit OTP takes for a stop on purpose
%% (`sys:terminate/2` ends a loop with one) is no crash.
-spec run_writer(#loop_state{}, fun(() -> term())) -> #loop_state{} | writer_crashed().
run_writer(S, Run) ->
    try Run() of
        _ -> S
    catch
        exit:Reason when Reason =:= normal; Reason =:= shutdown -> S;
        exit:{shutdown, _} -> S;
        Class:Reason:Stack -> {writer_crashed, Class, Reason, Stack, S}
    end.

%% The headers that a whole response or a file goes out with. Where its content ends is
%% for the server to say, as it knows how much goes out (`Size`): the `content-length` is
%% that of the body (RFC 9112 §6.3). The handler's stays where nobody else knows it: in a
%% 304, which has that of the 200 it stands for, and in a response to HEAD whose body the
%% handler left out, which has that of the GET (RFC 9110 §8.6). A 204 has none, and a 205
%% has no content (§15.3.6). A 1xx never comes here (`roadrunner_conn:final_response/3`).
%% A `transfer-encoding` of the handler's stays, alone (RFC 9112 §6.2): it has coded the
%% body itself then, and the connection ends with the response (`own_coding/3`).
-spec framed(binary(), roadrunner_http:status(), roadrunner_http:headers(), non_neg_integer()) ->
    roadrunner_http:headers().
framed(_Method, 204, Headers, _Size) ->
    roadrunner_http:without_framing(Headers);
framed(_Method, 205, Headers, _Size) ->
    [{~"content-length", ~"0"} | roadrunner_http:without_framing(Headers)];
framed(_Method, 304, Headers, _Size) ->
    as_stated(Headers);
framed(~"HEAD", _Status, Headers, 0) ->
    case stated(Headers) of
        none -> sized(Headers, 0);
        _ -> as_stated(Headers)
    end;
framed(_Method, _Status, Headers, Size) ->
    sized(Headers, Size).

%% `Headers` with `Size` as the length of the content. One that says so already stays as
%% it is.
-spec sized(roadrunner_http:headers(), non_neg_integer()) -> roadrunner_http:headers().
sized(Headers, Size) ->
    Length = integer_to_binary(Size),
    case stated(Headers) of
        none -> [{~"content-length", Length} | Headers];
        Length -> Headers;
        coded -> coding_alone(Headers);
        _ -> [{~"content-length", Length} | roadrunner_http:without_framing(Headers)]
    end.

%% `Headers` with what the handler states itself: a coding, or a length that is one plain
%% number.
-spec as_stated(roadrunner_http:headers()) -> roadrunner_http:headers().
as_stated(Headers) ->
    maybe
        Length = <<_/binary>> ?= stated(Headers),
        {ok, _} ?= roadrunner_bin:digits_to_integer(Length),
        Headers
    else
        none -> Headers;
        coded -> coding_alone(Headers);
        _ -> roadrunner_http:without_framing(Headers)
    end.

-spec coding_alone(roadrunner_http:headers()) -> roadrunner_http:headers().
coding_alone(Headers) ->
    [
        Header
     || {Name, _} = Header <- Headers,
        Field <- [roadrunner_http:framing_field(Name)],
        Field =:= none orelse Field =:= coding
    ].

%% What the handler's headers say about where the content ends: nothing, that it is coded,
%% or its one `content-length`.
-spec stated(roadrunner_http:headers()) -> none | coded | binary() | unclear.
stated([]) ->
    none;
stated([{~"content-length", Length} | Rest]) when is_binary(Length) ->
    case stated(Rest) of
        none -> Length;
        coded -> coded;
        _ -> unclear
    end;
stated([{Name, _} | Rest]) ->
    case {roadrunner_http:framing_field(Name), stated(Rest)} of
        {none, Stated} -> Stated;
        {coding, _} -> coded;
        {_, coded} -> coded;
        _ -> unclear
    end.

-spec body_size(iodata()) -> non_neg_integer().
body_size(Body) when is_binary(Body) -> byte_size(Body);
body_size(Body) -> iolist_size(Body).

-spec dispatch_websocket(
    #loop_state{},
    roadrunner_req:request(),
    module(),
    term(),
    roadrunner_ws_handler:upgrade_opts()
) -> ws_upgrade().
dispatch_websocket(
    #loop_state{cfg = #h1_cfg{proto_opts = ListenerOpts}} = S, Req, Mod, State, Opts
) ->
    %% The answer to the upgrade is worked out first, before anything is sent
    %% or the socket is touched: options the session cannot run with raise
    %% here, a handler crash that leaves the connection as it was.
    try roadrunner_ws_session:handshake(Req, Opts, ListenerOpts) of
        Handshake -> start_websocket(S, Req, Mod, State, Handshake)
    catch
        Class:Reason:Stack -> {ws_crashed, Class, Reason, Stack, S}
    end.

-spec start_websocket(
    #loop_state{},
    roadrunner_req:request(),
    module(),
    term(),
    roadrunner_ws_session:handshake()
) -> ws_upgrade().
start_websocket(S0, Req, Mod, State, Handshake) ->
    %% Queued pipelined responses must precede the 101 (or the 400, 426
    %% or 500 reject) on the wire. The session arms the socket itself, so it
    %% starts from a passive one.
    #loop_state{cfg = #h1_cfg{socket = Socket}} = S = flush_out(disarm(S0)),
    %% `start/6` returns right after the 101 with the session to run in
    %% this process (`Run`). A rejected upgrade (its answer already sent,
    %% `connection: close`) falls through to the normal websocket
    %% finishing path, which reports the status it was refused with.
    %% The bytes past the request are asked for once the upgrade is certain,
    %% so a refused one never waits for a body.
    case
        roadrunner_ws_session:start(Socket, Req, Mod, State, Handshake, fun() ->
            past_request(S, Req)
        end)
    of
        %% The flushed state rides along so the caller never re-flushes
        %% the already-written batch from a stale pre-flush state.
        {upgrade, Run} -> {ws_upgrade, Run, S};
        {rejected, Status} -> {ws_rejected, Status, S}
    end.

%% The bytes read past the upgrade request, the client's first frames. The
%% session begins once the request is complete (RFC 9110 §7.8), so in manual
%% mode its body is taken to the end first: left there, it would be read as
%% frames. One that cannot be, over its cap, cut short or malformed, leaves
%% no place for a session to start from, and is answered as in auto mode.
-spec past_request(#loop_state{}, roadrunner_req:request()) ->
    {ok, binary()} | {rejected, roadrunner_http:status()}.
past_request(#loop_state{cfg = #h1_cfg{body_buffering = manual, socket = Socket}}, Req) ->
    case roadrunner_conn:finish_body(maps:get(body_reader, Req, none)) of
        {ok, _} = Past ->
            ok = roadrunner_conn:forget_reader(),
            Past;
        {error, content_length_too_large} ->
            _ = roadrunner_conn:send_payload_too_large(Socket),
            {rejected, 413};
        {error, request_timeout} ->
            _ = roadrunner_conn:send_request_timeout(Socket),
            {rejected, 408};
        {error, _} ->
            _ = roadrunner_conn:send_bad_request(Socket),
            {rejected, 400}
    end;
past_request(#loop_state{buffered = Buffered}, _Req) ->
    {ok, Buffered}.

%% --- finishing phase ---
%%
%% Drain any unread manual-mode body bytes, then decide keep-alive
%% vs close. Buffered (3-tuple) and sendfile responses share the
%% same wire framing: a Content-Length header followed by exactly
%% that many body bytes. Both are keep-alive eligible. Stream /
%% loop / websocket writers emit arbitrary frame sequences with
%% their own lifecycle and force close.
%%
%% On keep-alive, recurse into `read_request_phase` with phase
%% flipped to `keep_alive`, the request-specific scratch fields
%% reset to defaults, and any pipelined leftover bytes carried in
%% `buffered` so the next iteration can parse them without waiting
%% on more inbound packets.
%% Pattern-matched on the response shape directly so we skip the
%% cross-module call to `roadrunner_conn:response_kind/1`.
-spec finishing_phase(#loop_state{}, roadrunner_req:request(), roadrunner_handler:response()) ->
    no_return().
finishing_phase(S, Req, {Status, Headers, _Body}) when is_integer(Status) ->
    buffered_finish(S, Req, Headers);
finishing_phase(S, Req, {sendfile, Status, Headers, _}) when is_integer(Status) ->
    buffered_finish(S, Req, Headers);
finishing_phase(S, Req, _Response) ->
    writer_finish(S, Req).

%% Stream / loop / websocket: writer owns the wire. In auto-mode the body is
%% already fully read; manual-mode may have leftover that needs draining,
%% or, when it cannot be, lingering over.
-spec writer_finish(#loop_state{}, roadrunner_req:request()) -> no_return().
writer_finish(S, Req) ->
    case drain_body_if_manual(S, Req) of
        {ok, _Leftover} -> exit_normal(S, normal);
        {error, _} -> exit_lingering(S, normal)
    end.

-spec buffered_finish(
    #loop_state{},
    roadrunner_req:request(),
    roadrunner_http:headers()
) -> no_return().
buffered_finish(S0, Req, Headers) ->
    %% A manual-mode request whose body the handler left (partly) unread
    %% is about to be drained, and the drain can read the socket — the
    %% just-queued response goes out first so a client that watches for
    %% it while still uploading isn't kept waiting on its own upload.
    %% Bodyless manual requests (framing `none`, the pipelined-GET
    %% hot path) and auto mode (body consumed pre-dispatch) skip the
    %% flush and keep coalescing.
    S =
        case S0 of
            #loop_state{cfg = #h1_cfg{body_buffering = auto}} ->
                S0;
            #loop_state{} ->
                case roadrunner_conn:bodyless() of
                    true -> S0;
                    false -> flush_out(S0)
                end
        end,
    case drain_body_if_manual(S, Req) of
        {ok, ManualLeftover} ->
            case roadrunner_conn:keep_alive_decision(Req, Headers) of
                close ->
                    %% Either the client/handler asked to close, or
                    %% `with_close_if_closing/5` added `Connection: close`
                    %% because this request tripped `max_keep_alive_requests`
                    %% — both land here, and both close the connection.
                    exit_closing(S, Req, ManualLeftover);
                keep_alive ->
                    Leftover = pipelined_leftover(S, ManualLeftover),
                    S1 = release_request_slot(collect_route_heap(S)),
                    %% The only way from one request to the next: every other
                    %% end of a request ends the connection or its HTTP/1.1.
                    #loop_state{cfg = #h1_cfg{socket = Socket, kept = Kept}} = S1,
                    ok = roadrunner_leftovers:forget(Kept),
                    ok = roadrunner_leftovers:drop_messages(Socket),
                    read_request_phase(S1#loop_state{
                        phase = keep_alive,
                        buffered = Leftover
                    })
            end;
        {error, _} ->
            %% Drain failure (a body over its cap, never asked for, or
            %% broken) — close, lingering over what the client may still
            %% be sending.
            exit_lingering(S, normal)
    end.

%% Close after a response that said `Connection: close`. When the server
%% chose to close, the client may already have pipelined more requests
%% behind that response: closing with them unread would send a reset that
%% can wipe the response before the client reads it, so the close lingers
%% over them (RFC 9112 §9.6). At the request ceiling that is always a
%% possibility. Below it, the close lingers only when pipelined bytes are
%% already in hand, so a connection that served its one request closes at
%% once; and not when the client asked to close, as it then had no business
%% pipelining after that request.
-spec exit_closing(#loop_state{}, roadrunner_req:request(), binary()) -> no_return().
exit_closing(
    #loop_state{cfg = #h1_cfg{max_keep_alive_requests = Max}, requests_served = Served} = S,
    _Req,
    _ManualLeftover
) when
    Served >= Max
->
    exit_lingering(S, normal);
exit_closing(S, Req, ManualLeftover) ->
    case pipelined_leftover(S, ManualLeftover) of
        <<>> ->
            exit_normal(S, normal);
        _Pipelined ->
            %% With no response headers, the decision is the client's alone.
            case roadrunner_conn:keep_alive_decision(Req, []) of
                keep_alive -> exit_lingering(S, normal);
                close -> exit_normal(S, normal)
            end
    end.

%% The close path a WebSocket session runs in this process once it ends:
%% the websocket finishing path (`request_stop`, a linger, then the
%% connection's own exit). The upgrade's in-flight slot is already back:
%% a session is a connection, which `max_clients` bounds, and an exit
%% signal that kills it would skip this path and leave a held slot taken
%% for good. It captures only what that path reads, so the session does
%% not keep the connection state, the upgrade request and the full
%% listener options live for its whole lifetime: those were most of the
%% process's live data, and every full-sweep collection would copy them
%% again.
-spec ws_finish(
    #loop_state{},
    roadrunner_event_handler:span(),
    roadrunner_handler:response()
) -> roadrunner_ws_session:finish().
ws_finish(
    #loop_state{
        cfg = #h1_cfg{socket = Socket, proto_opts = ProtoOpts, conn_span = ConnSpan},
        requests_served = Served
    },
    Span,
    Response
) ->
    Close = roadrunner_conn:close_opts(ProtoOpts),
    #proto_opts{http1_linger_timeout = Linger, linger_budget = Budget} = ProtoOpts,
    Status = roadrunner_conn:response_status(Response),
    Kind = roadrunner_conn:response_kind(Response),
    fun() ->
        ok = roadrunner_event:request_stop(Span, Status, Kind),
        %% A session can end with frames the client sent after its last
        %% read still unread, or on their way, such as the frames a client
        %% sends before it reads the close frame. Closing over them makes
        %% the kernel reset the connection, which can wipe the close frame
        %% before the client reads it, so the close lingers as an HTTP/1.1
        %% one does (`roadrunner_conn:linger/3`). The linger reads
        %% passively, and the session may have left the socket armed.
        _ = roadrunner_transport:setopts(Socket, [{active, false}]),
        ok = roadrunner_conn:linger(Socket, Linger, Budget),
        exit_clean(Socket, Close, ConnSpan, Served, normal)
    end.

%% A manual-mode body's reader owns its post-body leftover (returned by
%% `drain_manual/1`). Auto-mode stashes the leftover in the loop state's
%% `buffered` field — set by `read_auto_body/4` from the body read, or
%% left as is by `read_body_phase/3` for a request with no body.
-spec pipelined_leftover(#loop_state{}, binary()) -> binary().
pipelined_leftover(#loop_state{cfg = #h1_cfg{body_buffering = manual}}, ManualLeftover) ->
    ManualLeftover;
pipelined_leftover(#loop_state{buffered = Buf}, _ManualLeftover) ->
    Buf.

%% In auto-mode the body has already been fully read by
%% `read_body_phase`, so there is nothing to drain. In manual-mode the
%% handler may have left bytes unread.
-spec drain_body_if_manual(#loop_state{}, roadrunner_req:request()) ->
    {ok, binary()} | {error, term()}.
drain_body_if_manual(#loop_state{cfg = #h1_cfg{body_buffering = manual}}, Req) ->
    drain_manual(Req);
drain_body_if_manual(_S, _Req) ->
    {ok, <<>>}.

%% Read a manual-mode body to its end from where it stands
%% (`roadrunner_conn:latest_reader/1`), and return what follows it.
-spec drain_manual(roadrunner_req:request()) -> {ok, binary()} | {error, term()}.
drain_manual(Req) ->
    case roadrunner_conn:latest_reader(maps:get(body_reader, Req, none)) of
        {ok, Reader} -> drain_latest(Reader);
        {error, _} = Error -> Error
    end.

-spec drain_latest(roadrunner_conn:h1_body_reader()) -> {ok, binary()} | {error, term()}.
drain_latest(#h1_body_reader{continue = {_, _, _}}) ->
    %% The handler answered without asking for the body (`read_body/8`):
    %% no 100 went out and the client is holding the body back, so there is
    %% nothing to drain, and the connection closes.
    {error, body_not_requested};
drain_latest(#h1_body_reader{deadline = Deadline, request_deadline = RequestDeadline} = Reader) ->
    %% Not past the request's own deadline, whatever the handler moved its
    %% reads to (`roadrunner_req:set_body_timeout/2`): a client that stops
    %% sending the rest of a body nobody wants must not hold the
    %% connection.
    roadrunner_conn:drain_reader(Reader#h1_body_reader{deadline = min(Deadline, RequestDeadline)}).

%% 413 + close for a body over its cap, after any queued pipelined
%% responses, lingering over the body the client may be sending.
-spec refuse_too_large(#loop_state{}) -> no_return().
refuse_too_large(S) ->
    S1 = flush_out(S),
    ok = rejection(S1, content_length_too_large),
    _ = roadrunner_conn:send_payload_too_large(S1#loop_state.cfg#h1_cfg.socket),
    exit_lingering(S1, rejected).

%% Close after a response sent before the request was read to its end,
%% lingering over what the client may still be sending
%% (`roadrunner_conn:linger/3`) for the listener's `http1` `linger_timeout`.
-spec exit_lingering(#loop_state{}, roadrunner_event_handler:close_reason()) -> no_return().
exit_lingering(
    #loop_state{
        cfg = #h1_cfg{
            socket = Socket,
            proto_opts = #proto_opts{http1_linger_timeout = Linger, linger_budget = Budget}
        }
    } = S,
    Reason
) ->
    %% The request is over; its slot is not held through the linger.
    S1 = flush_out(release_request_slot(S)),
    ok = count_unread_held(S1),
    ok = roadrunner_conn:linger(Socket, Linger, Budget),
    exit_normal(S1, Reason).

%% Close after a response sent ahead of the handler, or for its crash: a
%% manual-mode body the request frames may still be on its way, so the
%% close lingers. An auto-mode body was read before dispatch.
-spec exit_unread(#loop_state{}) -> no_return().
exit_unread(#loop_state{cfg = #h1_cfg{body_buffering = manual}} = S) ->
    case roadrunner_conn:bodyless() of
        true -> exit_normal(S, normal);
        false -> exit_lingering(S, normal)
    end;
exit_unread(S) ->
    exit_normal(S, normal).

-spec rejection(#loop_state{}, atom()) -> ok.
rejection(#loop_state{cfg = #h1_cfg{listener_name = ListenerName, peer = Peer}}, Reason) ->
    roadrunner_event:request_rejected(ListenerName, Peer, Reason).

%% Hand a writer-owned response (stream, loop, WebSocket) a passive
%% socket, as `once` leaves it after a request: it reads the socket
%% itself, or runs handler code that receives on the mailbox. Reads
%% already queued stay queued, in order, for whoever reads next: a body
%% reader takes them before the socket (`roadrunner_conn:disarmed/0`),
%% and the WebSocket session and the loop response read socket messages
%% themselves. Only the passive message goes, so it never reaches
%% handler code. These responses close the connection after them, so
%% the socket is never armed again.
-spec disarm(#loop_state{}) -> #loop_state{}.
disarm(#loop_state{recv_mode = Mode} = S) ->
    case active_count(Mode) of
        once -> S;
        _N -> passive(S)
    end.

-spec passive(#loop_state{}) -> #loop_state{}.
passive(#loop_state{cfg = #h1_cfg{socket = Socket}} = S) ->
    _ = roadrunner_transport:setopts(Socket, [{active, false}]),
    ok = roadrunner_conn:disarmed(),
    ok = drop_passive(
        roadrunner_transport:passive_message(Socket), roadrunner_transport:message_socket(Socket)
    ),
    S#loop_state{recv_mode = once}.

-spec drop_passive(atom(), term()) -> ok.
drop_passive(PassiveTag, Sock) ->
    receive
        {PassiveTag, Sock} -> drop_passive(PassiveTag, Sock)
    after 0 ->
        ok
    end.

%% Arm `{active, N}`: at the connection's start and on each passive
%% message. A failed arm means the socket is gone.
-spec arm_active_n(#loop_state{}, pos_integer()) -> ok.
arm_active_n(#loop_state{cfg = #h1_cfg{socket = Socket}} = S, N) ->
    case roadrunner_transport:setopts(Socket, [{active, N}]) of
        ok -> roadrunner_conn:armed(N);
        {error, Reason} -> exit_normal(S, transport_reason(Reason))
    end.

%% Arm `{active, once}`, only when the message of the last arm was taken:
%% the arm lasts until a message uses it up, however the process that waits
%% for it is woken. Armed again with that message in the mailbox, the socket
%% would leave a second one there, for reads off the socket to miss.
-spec arm_active_once(#loop_state{}) -> ok.
arm_active_once(#loop_state{cfg = #h1_cfg{socket = Socket}} = S) ->
    %% On socket failure (peer RST during the gap, kernel-side close)
    %% we can't `setopts` — exit cleanly instead of crashing.
    case roadrunner_transport:arm_once(Socket, [{active, once}]) of
        ok -> ok;
        {error, Reason} -> exit_normal(S, transport_reason(Reason))
    end.

%% A timed-out read waited for the connection's first request, or
%% idled between requests on a kept-alive one.
-spec timeout_reason(#loop_state{}) -> request_timeout | keep_alive_timeout.
timeout_reason(#loop_state{phase = first}) -> request_timeout;
timeout_reason(#loop_state{phase = keep_alive}) -> keep_alive_timeout.

-spec transport_reason(term()) -> roadrunner_event_handler:close_reason().
transport_reason(closed) -> peer_closed;
transport_reason(Reason) -> {transport, Reason}.

%% Convenience wrapper around `exit_clean/5` that pulls fields off
%% the loop state. Most exit paths in the read/dispatch/finishing
%% phases fire `listener_conn_close` (accept already fired during
%% `shoot`), carrying why the connection ended.
-spec exit_normal(#loop_state{}, roadrunner_event_handler:close_reason()) -> no_return().
exit_normal(S, Reason) ->
    #loop_state{
        cfg = #h1_cfg{socket = Socket, proto_opts = ProtoOpts, conn_span = ConnSpan},
        requests_served = Served
    } = flush_out(release_request_slot(S)),
    exit_clean(Socket, roadrunner_conn:close_opts(ProtoOpts), ConnSpan, Served, Reason).

%% Funnel for every clean exit path once the connection was accepted.
%% Fires the paired `listener_conn_close` event, then closes the socket,
%% releases the listener slot, and exits normally.
%%
%% **Limitation**: under `exit(Pid, kill)` this funnel is skipped — the
%% runtime tears the process down without giving it a chance to run
%% any cleanup. Same OTP semantics as `terminate/3` callbacks. The slot
%% then comes back through the listener's slot reconciliation.
-spec exit_clean(
    roadrunner_transport:socket(),
    roadrunner_conn:close_opts(),
    roadrunner_event_handler:span(),
    non_neg_integer(),
    roadrunner_event_handler:close_reason()
) -> no_return().
exit_clean(Socket, Close, ConnSpan, Served, Reason) ->
    ok = roadrunner_event:listener_conn_close(ConnSpan, Served, Reason),
    ok = roadrunner_conn:close(Socket, Close, Reason),
    exit(normal).

%% Exit over a PROXY header (a drain while it was on its way, or a bad
%% one), before `listener_accept` fired, so no `listener_conn_close` pairs
%% with it. The socket is still plain TCP:
%% close the socket, release the listener slot, and exit normally.
-spec exit_unaccepted(roadrunner_transport:socket(), roadrunner_conn:close_opts()) ->
    no_return().
exit_unaccepted(Socket, Close) ->
    ok = roadrunner_conn:close(Socket, Close, normal),
    exit(normal).

%% A connection whose socket its acceptor found holding more than an
%% ordinary first request (`read_now`) reads what its client already sent
%% as it starts, in one read with the buffer a request head grows to
%% (`grow_head_buffer/1`), so a first head that fits that read is parsed,
%% and answered or refused, in this first turn, the turn its acceptor
%% gives it before taking more connections
%% (`roadrunner_acceptor:give_turn/0`). A read that finds nothing (the
%% bytes were a PROXY header, or a TLS handshake took them) falls back to
%% the wait every connection makes, and a client gone since ends the
%% connection as a read would (`peer_closed` for a close). A connection
%% with bytes in hand already, those that came in behind a PROXY header,
%% parses them first, as any connection does, its buffer grown all the
%% same: they may be a whole request whose client then closed its side,
%% and a read at once would find only that close and end the connection
%% before the request is answered. Every other connection waits for its
%% first bytes as usual (`wait`).
-spec read_sent(first_read(), #loop_state{}) -> #loop_state{}.
read_sent(read_now, #loop_state{cfg = #h1_cfg{socket = Socket}, buffered = <<>>} = S0) ->
    S = grow_head_buffer(S0),
    case roadrunner_transport:recv(Socket, 0, 0) of
        {ok, Bytes} -> first_bytes(S, <<>>, Bytes);
        {error, timeout} -> S;
        {error, Reason} -> exit_normal(S, transport_reason(Reason))
    end;
read_sent(read_now, S) ->
    %% Bytes in hand: no read now, but the buffer grows all the same, which
    %% also tells `count_first_held/1` that the acceptor counted this one.
    grow_head_buffer(S);
read_sent(wait, S) ->
    S.

%% A connection's first request counts what its socket still holds beyond
%% an ordinary request toward the `high` acceptors' turns
%% (`roadrunner_acceptor:count_held/2`), so a burst of clients that each
%% sent a large request head is taken in step even when its connections
%% were taken before their bytes came in. It counts once: when its head
%% outgrows the idle buffer, or, for a request that never grew it, when
%% its close lingers (`count_unread_held/1`), after a refusal or over
%% requests the client may have pipelined. A request
%% its acceptor counted (`read_now`) grew the buffer already, in
%% `read_sent/2`. What is counted is bounded on purpose: a body read in
%% (the buffer grows for it, `grow_buffer/3`), a later request on a kept
%% alive connection, an idle buffer as large as heads are read with or as
%% `recv_buffer` (nothing grows then), and HTTP/2 count nothing here, only
%% when an acceptor checks their socket.
-spec count_first_held(#loop_state{}) -> ok.
count_first_held(#loop_state{phase = first, cfg = #h1_cfg{socket = Socket, proto_opts = ProtoOpts}}) ->
    roadrunner_acceptor:count_held(Socket, ProtoOpts);
count_first_held(#loop_state{phase = keep_alive}) ->
    ok.

-spec count_unread_held(#loop_state{}) -> ok.
count_unread_held(#loop_state{grow_buffer = {Idle, _Max}} = S) when Idle < ?HEAD_RECV_BUFFER ->
    count_first_held(S);
count_unread_held(_S) ->
    ok.
