-module(roadrunner_conn).
-moduledoc false.

-include("roadrunner_proto_opts.hrl").
-include("roadrunner_body_reader.hrl").

%% Public connection-process API and pure helpers.
%%
%% `start/2` spawns the per-connection process — `roadrunner_conn_loop`,
%% a tail-recursive loop with phase tracking via `proc_lib:set_label/1`
%% for observer / recon visibility.
%%
%% The other public functions are pure-ish helpers; many are also called
%% directly from `roadrunner_req` (manual body buffering) and from
%% `roadrunner_conn_tests.erl`'s closure-driven unit tests.
%%
%% Per-connection behavior — keep-alive (capped by
%% `max_keep_alive_requests`, idle-bound by `keep_alive_timeout`),
%% `Expect: 100-continue`, HEAD body suppression, anti-Slowloris rate
%% check (`min_bytes_per_second`), the five handler return shapes
%% (`{Status, Headers, Body}`, `{stream, ...}`, `{loop, ...}`,
%% `{sendfile, ...}`, `{websocket, ...}`) — lives in `roadrunner_conn_loop`
%% and the response-shape-specific modules (`roadrunner_stream_response`,
%% `roadrunner_loop_response`, `roadrunner_ws_session`).
%%
%% The 4xx/5xx error responses (400 on parse failure, 408 on
%% first-request silence, 413 on oversized bodies, 500 on handler
%% crashes) are emitted via the `send_*/1` helpers exported here. Idle
%% keep-alive timeouts and slow-client rate violations close the
%% connection silently — no response to a peer that wasn't going to
%% read it anyway.

-export([
    start/2,
    start_process/3,
    warn_no_process/1,
    parse_loop/2,
    read_body/5,
    peer/1,
    try_acquire_slot/1,
    release_slot/1,
    try_acquire_request_slot/2,
    acquire_request_slot/5,
    cancel_slot_wait/2,
    release_request_slot/4,
    release_request_slots/4,
    hand_off_request_slots/7,
    reclaim_request_slots/4,
    with_slot_cell/1,
    consume_body_reader/2,
    arrival_timeout/1,
    hibernate_wait/1,
    register_for_drain/2,
    unregister_for_drain/1,
    close/3,
    leave/1
]).
%% Internal helpers shared with `roadrunner_conn_loop`. Marked `-doc false`
%% individually so they stay invisible to the public API surface but
%% are still reachable across the module boundary. They live here
%% (rather than inside the conn-loop module) because the closure-driven
%% unit tests in `roadrunner_conn_tests.erl` exercise the body-state
%% machinery directly through these functions.
-export([
    make_recv/4,
    armed/1,
    disarmed/0,
    drain_check_interval_ms/0,
    rate_ok/3,
    rate_deadline/3,
    body_framing/1,
    generate_request_id/1,
    set_request_logger_metadata/1,
    send_continue/1,
    expects_continue/1,
    refine_conn_label/2,
    scheme/1,
    conn_info/1,
    make_body_reader/6,
    make_reader_recv/3,
    body_source/0,
    own_reader/1,
    latest_reader/1,
    closes_after/1,
    bodyless/0,
    finish_body/1,
    forget_reader/0,
    stream_body_reader/5,
    with_body_reader/5,
    kept_headers/1,
    with_arrived_body_reader/4,
    continue_before_stream/1,
    skip_continue/1,
    send_body/4,
    send_body_error/3,
    demand_body/1,
    body_message/2,
    await_body/1,
    withdraw_body/1,
    drain_reader/1,
    close_opts/1,
    keep_alive_decision/2,
    says_close/1,
    send_request_timeout/1,
    send_bad_request/1,
    send_status/2,
    parse_error_status/1,
    send_payload_too_large/1,
    send_retry_later/3,
    rate_limit_check/6,
    resolve_rate_limit/2,
    resolve_real_ip/2,
    rate_limit/3,
    rate_limit_spend/7,
    throttled_telemetry/3,
    rate_limit_evict_full/4,
    new_linger_budget/1,
    linger_counts/1,
    prune_lingering/1,
    linger/3,
    send_internal_error/1,
    send_not_found/1,
    send_method_not_allowed/2,
    resolve_handler/2,
    body_cap/2,
    route_body_cap/3,
    expect_answer/3,
    with_client_ip/3,
    with_logged_query/2,
    allow_header_value/1,
    response_status/1,
    final_response/3,
    checked_response/1,
    returned/1,
    response_kind/1,
    has_content/2,
    head_response/2,
    no_content_headers/2,
    take_request_slot/5
]).

-export_type([
    body_source/0,
    proto_opts/0,
    close_opts/0,
    dispatch/0,
    rate_limit/0,
    rate_limit_state/0,
    rate_limit_client/0,
    rate_limit_bucket/0,
    overload/0,
    slot_cell/0,
    inflight_counter/0,
    linger_budget/0,
    resolved/0,
    body_reader/0,
    h1_body_reader/0,
    stream_body_reader/0,
    read_result/0,
    read_result/1
]).

%% The part of `proto_opts()` a connection's close path reads
%% (`release_slot/1`, `unregister_for_drain/1`): what a WebSocket session
%% keeps for its whole lifetime instead of the full listener options: the
%% live-connection counter and the drain registry (`undefined` for none).
-type close_opts() :: {counters:counters_ref(), ets:table() | undefined}.

%% A request's routing outcome (`resolve_handler/2`): the handler, its
%% bindings, pipeline and state, and the matched route's limits;
%% `not_implemented` for a method the server does not know, on a path that a
%% route has; or `listener_gone` when the listener's routes went with it.
-type resolved() ::
    {ok, module(), roadrunner_router:bindings(), roadrunner_middleware:next(), term(),
        roadrunner_router:limits()}
    | {method_not_allowed, [binary()]}
    | not_implemented
    | not_found
    | listener_gone.

-on_load(init_patterns/0).

-define(CONN_COMMA_CP_KEY, {?MODULE, conn_comma_cp}).

%% When a process last logged that the node has no process to spare, and how long it
%% then keeps quiet about it (`warn_no_process/1`).
-define(WARNED_PDKEY, {?MODULE, warned_no_process}).
-define(WARN_NO_PROCESS_MS, 60000).

%% A conn's own count of the in-flight slots it holds (`with_slot_cell/1`),
%% or `undefined` when the listener has no ceiling.
-type slot_cell() :: atomics:atomics_ref() | undefined.

%% The listener's live count of in-flight requests under
%% `max_concurrent_requests`, or `undefined` when the listener has no ceiling.
-type inflight_counter() :: counters:counters_ref() | undefined.

%% The listener's cap on connections lingering at once (`linger/3`): a
%% table with a row per connection lingering now, the cumulative count of
%% closes that skipped their linger over the cap, and the cap.
-type linger_budget() :: {ets:table(), atomics:atomics_ref(), pos_integer()}.

-doc """
How a request over the listener-wide `max_concurrent_requests` ceiling
is handled. `refuse` is the default and today's behavior: reject it
immediately. The queue form parks it until a slot frees, so handler
memory stays bounded without shedding the request; it carries the
listener's queue process, the atomic that counts the requests parked
(read on every acquire and release, so no request skips ahead of a parked
one and a release sends no message while nobody waits), the wait deadline
in milliseconds, and `max_queued`. The shed form answers it `503` with the
`Retry-After` seconds it carries.
""".
-type overload() ::
    refuse
    | {queue, pid(), atomics:atomics_ref(), pos_integer(), pos_integer()}
    | {shed, pos_integer()}.

%% A listener with one handler has its limits here when there are any.
-type dispatch() ::
    {handler, module(), roadrunner_middleware:next(), State :: term()}
    | {handler, module(), roadrunner_middleware:next(), State :: term(), roadrunner_router:limits()}
    | {router, ListenerName :: atom()}.

%% A request's body reader in manual body mode (`roadrunner_body_reader.hrl`),
%% carried on the request under `body_reader`: HTTP/1.1 parses the body's
%% framing off the socket, HTTP/2 and HTTP/3 pull the stream's DATA from
%% the connection process.
-type body_reader() :: h1_body_reader() | stream_body_reader().
-type h1_body_reader() :: #h1_body_reader{}.
-type stream_body_reader() :: #stream_body_reader{}.

%% What a body read gives back: the bytes read and the reader to continue
%% with (`ok` when the body is done, `more` when there is more to read), or
%% the error that ended the read.
-type read_result(Reader) ::
    {ok, iodata(), Reader} | {more, iodata(), Reader} | {error, term()}.
-type read_result() :: read_result(body_reader()).

%% The connection options (`#proto_opts{}`, `roadrunner_proto_opts.hrl`),
%% built once per listener by `roadrunner_listener:build_proto_opts/2`.
-type proto_opts() :: #proto_opts{}.

%% Resolved per-peer rate-limit config, built by `roadrunner_listener` when the
%% `rate_limit` opt is set: `rate` requests per `period` seconds with a `burst`
%% bucket capacity (`roadrunner_rate_limit:bucket/1`), the ETS `table` holding
%% each peer's bucket, and the `sweep_interval` (ms) between passes that drop
%% the buckets full again. The cumulative refusal count lives in the top-level
%% `rate_limited_counter`.
-type rate_limit() :: #{
    rate := pos_integer(),
    burst => pos_integer(),
    period => pos_integer(),
    sweep_interval := pos_integer(),
    table := ets:table()
}.

%% The per-connection rate-limit guard state cached on each conn loop's record:
%% the `{Rate, Cap, Cost, Table, Counter, Client}` resolved from `proto_opts` +
%% the peer once at setup (see `resolve_rate_limit/2`), with `Cap`/`Cost`
%% already derived so the per-request check does no arithmetic. `Client` is
%% the peer's address, or `local` for a Unix domain socket's peer. It is
%% `undefined` when the guard is off or a TCP peer's address is unknown.
%% Checked by `rate_limit/3`.
-type rate_limit_state() ::
    {
        pos_integer(),
        pos_integer(),
        pos_integer(),
        ets:table(),
        atomics:atomics_ref(),
        rate_limit_client()
    }
    | undefined.

%% Who a rate limit bucket counts: the request's client address, or `local`
%% for a Unix domain socket's clients with no resolved address, who share
%% one bucket.
-type rate_limit_client() :: inet:ip_address() | local.

%% The key of a rate limit bucket row: the client alone in the listener's
%% store, or a route's key (`roadrunner_route_rate_limit:state()`) and the
%% client in the route store.
-type rate_limit_bucket() ::
    rate_limit_client() | {roadrunner_route_rate_limit:state(), rate_limit_client()}.

-doc """
Spawn an unlinked connection process for the accepted `Socket` and the
shared `ProtoOpts` (handler module, body limits, ...).

The caller (typically `roadrunner_acceptor`) must transfer socket
ownership via `roadrunner_transport:controlling_process/2` and then
send the process the atom `shoot` to release it.
""".
-spec start(roadrunner_transport:socket(), proto_opts()) -> {ok, pid()}.
start(Socket, #proto_opts{} = ProtoOpts) ->
    {ok, _Pid} = roadrunner_conn_loop:start(Socket, ProtoOpts).

%% Run what starts a process and `Go` on with it, in a process that serves many
%% connections and must not end because the node has none to spare: `Else` then,
%% with a warning (`warn_no_process/1`).
-doc false.
-spec start_process(fun(() -> {ok, pid()}), fun((pid()) -> Result), Result) -> Result.
start_process(Start, Go, Else) ->
    try Start() of
        {ok, Pid} -> Go(Pid)
    catch
        error:system_limit ->
            ok = warn_no_process(system_limit),
            Else
    end.

%% Log that new connections cannot be started, `Reason` being what the first try
%% ended with, mostly that the node has no process to spare: once for the state, not for each
%% connection it costs, as a node that is full has no time for thousands of lines.
%% The calling process, one that lives as long as its listener, keeps when it said
%% so, and says it again after `?WARN_NO_PROCESS_MS` at the earliest.
-doc false.
-spec warn_no_process(term()) -> ok.
warn_no_process(Reason) ->
    Now = erlang:monotonic_time(millisecond),
    case get(?WARNED_PDKEY) of
        Before when is_integer(Before), Now - Before < ?WARN_NO_PROCESS_MS ->
            ok;
        _ ->
            _ = put(?WARNED_PDKEY, Now),
            logger:warning(#{
                what => cannot_start_connections,
                reason => Reason,
                process_count => erlang:system_info(process_count),
                process_limit => erlang:system_info(process_limit)
            })
    end.

-doc """
Register connection process `Pid` in its listener's drain
registry so `roadrunner_listener:drain/2`, `notify_drain/2` and `stop/1`
can send it `{roadrunner_drain, Deadline}`. A lock-free ETS insert, so
connection starts never queue behind a registry process. Skipped when
the listener opted out with `graceful_drain => false`, or when the
proto_opts carry no registry (requests built by hand in tests).

Called before a connection accepts any work, and paired with
`unregister_for_drain/1` on every exit path. An HTTP/1.1 or HTTP/2 conn
is registered by the acceptor right after spawning it, so a drain that
begins before the new process first runs still reaches it. An HTTP/3
conn loop registers itself. A process outside the conn lifecycle
registers through
`roadrunner_listener:register_for_drain/2` instead.
""".
-spec register_for_drain(pid(), proto_opts()) -> ok.
register_for_drain(_Pid, #proto_opts{graceful_drain = false}) ->
    ok;
register_for_drain(_Pid, #proto_opts{drain_table = undefined}) ->
    ok;
register_for_drain(Pid, #proto_opts{drain_table = Table, slot_cell = Cell}) ->
    %% The row carries the conn's in-flight cell, so the listener's reaper
    %% can reclaim the slots of a conn that died without its exit path.
    try ets:insert(Table, {Pid, Cell}) of
        true -> ok
    catch
        error:badarg ->
            %% The listener ended, and the registry with it, while an acceptor
            %% still had this connection in hand. Nobody else would tell it.
            Pid ! {roadrunner_drain, erlang:monotonic_time(millisecond)},
            ok
    end.

-doc """
How long, in milliseconds, an HTTP/2 or HTTP/3 client has to finish a request
head, or a body the connection buffers (`auto` mode), from when it began: the
longer of the two deadlines HTTP/1.1 reads a request within, `request_timeout`
for a connection's first and `keep_alive_timeout` (at least 1 s, as those
connections' idle timeout) for the next, so an upload HTTP/1.1 has time for is
never cut short there.
""".
-spec arrival_timeout(proto_opts()) -> non_neg_integer().
arrival_timeout(#proto_opts{
    request_timeout = RequestTimeout, keep_alive_timeout = KeepAliveTimeout
}) ->
    max(RequestTimeout, max(KeepAliveTimeout, 1000)).

-doc """
How long the processes of an HTTP/3 connection wait for a message before they
hibernate: the listener's `hibernate_after`, `infinity` when it is unset.
""".
-spec hibernate_wait(proto_opts()) -> timeout().
hibernate_wait(#proto_opts{hibernate_after = 0}) -> infinity;
hibernate_wait(#proto_opts{hibernate_after = Ms}) -> Ms.

-doc """
Remove the calling process from its listener's drain registry, paired
with `register_for_drain/2`. The listener owns the table, and `stop/1`
does not wait for in-flight conns, so a conn that outlives its listener
finds no registry to leave and that is fine.
""".
-spec unregister_for_drain(close_opts()) -> ok.
unregister_for_drain({_Counter, undefined}) ->
    ok;
unregister_for_drain({_Counter, Table}) ->
    try ets:delete(Table, self()) of
        true -> ok
    catch
        error:badarg -> ok
    end.

-doc """
Try to bump the live-connection counter under `max_clients`. Returns
`true` on success (caller may proceed to spawn a conn), `false` if
the cap is already met (caller must close the accepted socket).

The check is racy by a small amount. The counter uses `counters` with
`write_concurrency`, so `counters:get/2` returns an eventually-consistent
sum across per-scheduler sub-counters: a fresh increment on one
scheduler may not be visible to a concurrent read on another for a
short window. Combined with the increment / rollback pattern, this
allows the count to briefly observe a value slightly above the cap
before rollbacks reconcile. The overshoot is bounded by the number of
acceptors in flight at the moment of the storm: bounded and harmless.

## Slot leak under abnormal exits

The slot is released by `close/2` on every normal exit path (handler
crash, parse error, drain stop, peer close), once the connection's socket
is closed. Under `exit(Pid, kill)`, sent by a supervisor or by an operator
using `recon:proc_count/2`-style cleanup, the runtime skips the cleanup
funnel, so the slot stays taken until the `slot_reconciliation` reaper (on
by default) finds the conn dead with its row still in the drain registry
and gives it back. A listener without that registry (`graceful_drain =>
false`) gets it back when it restarts.
""".
-spec try_acquire_slot(proto_opts()) -> boolean().
try_acquire_slot(#proto_opts{client_counter = Ref, max_clients = Max}) ->
    ok = counters:add(Ref, 1, 1),
    case counters:get(Ref, 1) of
        N when N =< Max ->
            true;
        _ ->
            ok = counters:sub(Ref, 1, 1),
            false
    end.

-doc """
Close the calling connection's socket, then take the connection out of
the drain registry and give its slot back (`leave/1`).

In that order: a client that does not read what it was sent keeps the
socket, the unsent bytes and this process alive
(`roadrunner_transport:close_sent/1`), so it has to count toward
`max_clients`, and a drain has to wait for it and be able to kill it. The
slot comes back even when the close raises. A drain does not wait for a
TLS client to answer the close, as other closes do.
""".
-spec close(roadrunner_transport:socket(), close_opts(), roadrunner_event_handler:close_reason()) ->
    ok.
close(Socket, Close, Reason) ->
    Answer =
        case Reason of
            drained -> no_wait;
            _ -> wait
        end,
    try
        roadrunner_transport:close_sent(Socket, Answer)
    after
        ok = leave(Close)
    end.

-doc """
Take the calling connection, its socket closed, out of the drain registry
and give its slot back. A connection killed before this keeps both, and
the listener's reaper gives the slot back with the row it removes.
""".
-spec leave(close_opts()) -> ok.
leave(Close) ->
    %% A kill takes effect where a process is scheduled out. Yielding first
    %% leaves a full turn for the two steps below, so none falls between
    %% them, where the slot would be lost with no row left to tell.
    true = erlang:yield(),
    ok = unregister_for_drain(Close),
    release_slot(Close).

-doc "Decrement the live-connection counter, paired with `try_acquire_slot/1`.".
-spec release_slot(close_opts()) -> ok.
release_slot({Ref, _Table}) ->
    ok = counters:sub(Ref, 1, 1),
    ok.

%% The close-path slice of `ProtoOpts` (`close_opts()`).
-doc false.
-spec close_opts(proto_opts()) -> close_opts().
close_opts(#proto_opts{client_counter = Counter, drain_table = Table}) ->
    {Counter, Table}.

-doc """
Try to bump the live in-flight-request counter under
`max_concurrent_requests`. Returns `true` if a worker may be spawned,
`false` if the listener is already at the ceiling (caller must refuse the
stream). `infinity` short-circuits to `true` with no counter touch, so an
unconfigured listener pays nothing on the hot path.

Same eventually-consistent overshoot contract as `try_acquire_slot/1`: the
`counters` ref uses `write_concurrency`, so a brief read slightly above the
cap is possible before rollbacks reconcile, bounded by in-flight admissions.
Paired with `release_request_slot/4`, which must run exactly once per
successfully-acquired worker (tie it to the worker monitor-ref removal so a
worker is released by its `DOWN`, or by the listener's slot keeper once the
conn has handed it over at its clean exit, never both).

The `Max` and `Counter` are cached on the connection loop record at setup so
the per-stream path passes them directly instead of re-reading `proto_opts`.
""".
-spec try_acquire_request_slot(
    roadrunner_listener:request_cap(), inflight_counter()
) ->
    boolean().
try_acquire_request_slot(infinity, _Counter) ->
    true;
try_acquire_request_slot(Max, Counter) ->
    ok = counters:add(Counter, 1, 1),
    case counters:get(Counter, 1) of
        N when N =< Max ->
            true;
        _ ->
            ok = counters:sub(Counter, 1, 1),
            false
    end.

%% Resolve the per-connection `rate_limit_state()` from `proto_opts` + the
%% (constant-per-conn) peer once at setup, or `undefined` when the guard is
%% off, so the per-request check is a single branch on a cached value. The
%% peer's bucket key is baked in here: a TCP peer's address, or `local` for
%% a Unix domain socket's peer, so the catch-all covers a missing TCP peer as
%% well as a `rate_limit` of `undefined`.
-doc false.
-spec resolve_rate_limit(
    proto_opts(), roadrunner_event_handler:peer()
) -> rate_limit_state().
resolve_rate_limit(
    #proto_opts{rate_limit = #{table := Table} = RateLimit, rate_limited_counter = Counter},
    {IP, _Port}
) ->
    %% Bake the derived `Cost` (units/request) and `Cap` (bucket capacity),
    %% and the peer's bucket key, here, once per connection, so the
    %% per-request `rate_limit_check/6` does no arithmetic.
    {Rate, Cap, Cost} = roadrunner_rate_limit:bucket(RateLimit),
    {Rate, Cap, Cost, Table, Counter, roadrunner_rate_limit:client_key(IP)};
resolve_rate_limit(
    #proto_opts{
        rate_limit = #{table := Table} = RateLimit,
        rate_limited_counter = Counter,
        unix_socket = true
    },
    undefined
) ->
    %% A Unix domain socket's clients have no address: the ones `real_ip`
    %% resolves none for share one bucket, so the limit still holds.
    {Rate, Cap, Cost} = roadrunner_rate_limit:bucket(RateLimit),
    {Rate, Cap, Cost, Table, Counter, local};
resolve_rate_limit(_ProtoOpts, _Peer) ->
    undefined.

%% The connection's `real_ip` trust (`roadrunner_real_ip:peer_trust/2`),
%% resolved once at setup. A listener without `real_ip`, the default, skips
%% the call so its connections never load `roadrunner_real_ip`: startup time
%% is dominated by code loading.
-doc false.
-spec resolve_real_ip(
    proto_opts(), roadrunner_event_handler:peer()
) -> roadrunner_real_ip:trust().
resolve_real_ip(#proto_opts{real_ip = undefined}, _Peer) ->
    undefined;
resolve_real_ip(#proto_opts{real_ip = RealIp, unix_socket = true}, undefined) ->
    roadrunner_real_ip:unix_trust(RealIp);
resolve_real_ip(#proto_opts{real_ip = RealIp}, Peer) ->
    roadrunner_real_ip:peer_trust(RealIp, Peer).

%% The per-peer rate-limit gate every protocol runs before it dispatches a
%% request: `allow`, or `{deny, RetryAfterSecs}` once the throttle is counted
%% and its telemetry emitted, leaving the protocol to send its own 429, or
%% `listener_gone` when the bucket store went with the listener. The
%% guard being off (`undefined`, which also covers a connection with no peer
%% IP) always allows. The bucket is the request's resolved client IP behind a
%% trusted proxy (`real_ip`), else the peer's, baked into the state.
-doc false.
-spec rate_limit(rate_limit_state(), roadrunner_req:request(), atom()) ->
    allow | {deny, pos_integer()} | listener_gone.
rate_limit(undefined, _Req, _ListenerName) ->
    allow;
rate_limit({Rate, Cap, Cost, Table, Counter, PeerKey}, Req, ListenerName) ->
    rate_limit_spend(Table, rate_limit_key(Req, PeerKey), Rate, Cap, Cost, Counter, ListenerName).

%% The bucket key of one request: its resolved client IP's key
%% (`roadrunner_rate_limit:client_key/1`), else the peer's.
-spec rate_limit_key(roadrunner_req:request(), rate_limit_client()) -> rate_limit_client().
rate_limit_key(#{client_ip := IP}, _PeerKey) -> roadrunner_rate_limit:client_key(IP);
rate_limit_key(_Req, PeerKey) -> PeerKey.

%% Spend one request from the bucket under `Key` in `Table` now: `allow`, or
%% `{deny, RetryAfterSecs}` once the throttle is counted in `Counter` and its
%% telemetry emitted, or `listener_gone` (`rate_limit_check/6`). The
%% listener's per-peer limit (`rate_limit/3`) and a route's own
%% (`roadrunner_route_rate_limit`) both spend through it, each from its own
%% store.
-doc false.
-spec rate_limit_spend(
    ets:table(),
    rate_limit_bucket(),
    pos_integer(),
    pos_integer(),
    pos_integer(),
    atomics:atomics_ref(),
    atom()
) -> allow | {deny, pos_integer()} | listener_gone.
rate_limit_spend(Table, Key, Rate, Cap, Cost, Counter, ListenerName) ->
    NowMs = erlang:monotonic_time(millisecond),
    maybe
        {deny, _} = Deny ?= rate_limit_check(Table, Key, Rate, Cap, Cost, NowMs),
        ok = throttled_telemetry(ListenerName, Counter, rate_limit),
        Deny
    end.

-doc """
Per-peer token-bucket check, the per-source sibling of
`try_acquire_request_slot/2`. Reads the bucket under `Key` (the peer's IP in
the listener's store, a route and a client IP in the route store of
`roadrunner_route_rate_limit`) from the ETS `Table` (a never-seen key starts
full), refills it for the elapsed time, and tries to spend one request. `allow` on success, `{deny, RetryAfterSecs}`
when the bucket is empty. The read-refill-write is last-write-wins: concurrent
connections from one IP can overshoot the bucket by a bounded amount, the same
contract `try_acquire_request_slot/2` documents.

`listener_gone` when `Table` no longer exists: the listener owns it, and a
connection can outlive the listener (`roadrunner_listener:stop/1` does not
wait for its connections).

`NowMs` is `erlang:monotonic_time(millisecond)` (passed in so the bucket math is
deterministically testable).
""".
-spec rate_limit_check(
    ets:table(),
    rate_limit_bucket(),
    pos_integer(),
    pos_integer(),
    pos_integer(),
    integer()
) ->
    allow | {deny, pos_integer()} | listener_gone.
rate_limit_check(Table, Key, Rate, Cap, Cost, NowMs) ->
    %% `Cap` (bucket capacity) and `Cost` (units per request) are resolved once
    %% per connection (see `resolve_rate_limit/2`), not per request. A
    %% never-seen peer starts at a full bucket (`Cap`) and needs no refill; an
    %% existing one is refilled for the elapsed time in place (no intermediate
    %% tuple).
    %%
    %% Only the ETS calls are guarded: each raises `badarg` on a table that
    %% no longer exists, the one gone with its listener. The bucket math
    %% runs outside the `try`, in its `of` part.
    try ets:lookup(Table, Key) of
        Found ->
            Refilled =
                case Found of
                    [{Key, Units, LastMs}] ->
                        roadrunner_rate_limit:refill(Units, LastMs, NowMs, Rate, Cap);
                    [] ->
                        Cap
                end,
            case roadrunner_rate_limit:spend(Refilled, Cost) of
                denied ->
                    %% Nothing spent, so the bucket stays as it is: a refill
                    %% from its stored level and time reaches the same level
                    %% later, and a key is only denied once it has a row (a
                    %% new one starts full).
                    {deny, roadrunner_rate_limit:retry_after_secs(Refilled, Rate, Cost)};
                Remaining ->
                    try ets:insert(Table, {Key, Remaining, NowMs}) of
                        true -> allow
                    catch
                        error:badarg -> listener_gone
                    end
            end
    catch
        error:badarg -> listener_gone
    end.

-doc """
Record a throttled request, refused for `Reason` (the per-peer rate limit
or the listener's concurrent-request ceiling): bump the cumulative
counter and emit `request_throttled`.
""".
-spec throttled_telemetry(atom(), atomics:atomics_ref(), rate_limit | max_concurrent_requests) ->
    ok.
throttled_telemetry(ListenerName, Counter, Reason) ->
    ok = atomics:add(Counter, 1, 1),
    roadrunner_event:request_throttled(ListenerName, Reason).

-doc """
Evict every per-peer bucket that has refilled to its capacity `Cap` by `NowMs`
(refilling `Rate` units a millisecond), in one `select_delete` pass, returning
the number evicted. A full bucket is the same as none (a never-seen peer starts
full), so dropping it hands no peer anything back, while a bucket still
refilling stays however long its peer is idle: a peer cannot reset its limit by
waiting. A single pass (rather than a per-tick row budget) is what actually
bounds the store to the peers inside their refill window: a budget would cap
eviction below the rate new buckets are created under a high-cardinality scan,
letting the table grow without limit. The pass runs on the listener gen_server
(control plane, off the request path), so a full traversal every sweep tick is
cheap.
""".
-spec rate_limit_evict_full(ets:table(), integer(), pos_integer(), pos_integer()) ->
    non_neg_integer().
rate_limit_evict_full(Table, NowMs, Rate, Cap) ->
    %% Row is `{IP, Units, LastMs}`.
    Spec = [{{'_', '$1', '$2'}, [roadrunner_rate_limit:full_guard(NowMs, Rate, Cap)], [true]}],
    ets:select_delete(Table, Spec).

-doc """
Take an in-flight slot, or park the request when the listener is in
queue mode. The fast path is `try_acquire_request_slot/2`, a `counters`
operation, with one `atomics` read before it in queue mode.

In queue mode the requests are served first in, first out: while any
request is parked, one whose park is still on its way to the queue
process included, a new one parks behind it instead of taking a slot
that frees before the queue process hands it to the oldest. A request
that finds `max_queued` requests parked and no slot free is refused
here, without a message to the queue process, unless it found the queue
empty a moment before: that one raced the park that filled it, and it
wakes the queue process as it is refused.

Returns `true` when the slot is held and the caller may spawn its
worker, `false` when the caller should refuse the request exactly as it
does today (in queue mode, a full queue), `{shed, RetryAfterSecs}` when
the listener sheds instead and the caller answers `503` with that
`Retry-After`, and `queued` when the request is parked. A parked caller
MUST NOT block: it returns to its loop and later receives
`{roadrunner_slot, Token, granted | timeout | full}`. `granted` means the
slot is already held on its behalf, so a caller that has since dropped
the request has to release it rather than ignore it.

`Token` only has to be unique within the calling process; the stream id
is the natural choice.
""".
-spec acquire_request_slot(
    roadrunner_listener:request_cap(),
    inflight_counter(),
    slot_cell(),
    overload(),
    term()
) -> true | false | queued | {shed, pos_integer()}.
acquire_request_slot(infinity, _Counter, _Cell, _Overload, _Token) ->
    true;
acquire_request_slot(
    Max, Counter, Cell, {queue, _Pid, Waiters, _Timeout, _MaxQueued} = Queue, Token
) ->
    case roadrunner_overload_queue:waiting(Waiters) of
        true -> park(Queue, Max, Counter, Cell, Token);
        false -> take_request_slot(Max, Counter, Cell, Queue, Token)
    end;
acquire_request_slot(Max, Counter, Cell, Overload, Token) ->
    take_request_slot(Max, Counter, Cell, Overload, Token).

%% The path of a request that found nobody parked. Exported for a direct
%% test of the queue mode race below, where the count of parked requests
%% rises between that check and this one.
-doc false.
-spec take_request_slot(pos_integer(), inflight_counter(), slot_cell(), overload(), term()) ->
    true | false | queued | {shed, pos_integer()}.
take_request_slot(Max, Counter, Cell, Overload, Token) ->
    case try_acquire_request_slot(Max, Counter) of
        true ->
            ok = atomics:add(Cell, 1, 1),
            true;
        false ->
            park_after_fast_path(Overload, Max, Counter, Cell, Token)
    end.

%% A request that found nobody parked, failed to take a slot, and then
%% found the queue full raced a park that filled it. Its own attempt and
%% the queue process's attempt for the oldest can both fail on the
%% other's passing add, and it can read that add as every slot taken, so
%% it wakes the queue process as it is refused: a slot both let go of
%% cannot sit free while the oldest waits. Requests that see the queue
%% full from the start never come this way, so a flood over a full queue
%% still sends nothing.
-spec park_after_fast_path(overload(), pos_integer(), inflight_counter(), slot_cell(), term()) ->
    false | queued | {shed, pos_integer()}.
park_after_fast_path(
    {queue, Pid, _Waiters, _Timeout, _MaxQueued} = Queue, Max, Counter, Cell, Token
) ->
    case park(Queue, Max, Counter, Cell, Token) of
        false ->
            ok = roadrunner_overload_queue:note_release(Pid),
            false;
        Parked ->
            Parked
    end;
park_after_fast_path(Overload, Max, Counter, Cell, Token) ->
    park(Overload, Max, Counter, Cell, Token).

%% A full queue with every slot taken refuses here, from the count the
%% parking requests keep, so a flood over it never reaches the queue
%% process. With a slot free the request parks even so: the queue process
%% serves the queue before it decides, so the slot cannot sit free while
%% the oldest waits. Requests that raced others to the last place are
%% refused there instead (`full`).
-spec park(overload(), pos_integer(), inflight_counter(), slot_cell(), term()) ->
    false | queued | {shed, pos_integer()}.
park(refuse, _Max, _Counter, _Cell, _Token) ->
    false;
park({queue, Pid, Waiters, Timeout, MaxQueued}, Max, Counter, Cell, Token) ->
    case atomics:get(Waiters, 1) >= MaxQueued andalso counters:get(Counter, 1) >= Max of
        true ->
            false;
        false ->
            ok = roadrunner_overload_queue:enqueue(Pid, Waiters, Token, Cell, Timeout),
            queued
    end;
park({shed, _RetryAfter} = Shed, _Max, _Counter, _Cell, _Token) ->
    Shed.

-doc """
Withdraw a parked request, because its stream was reset or its
connection is going away. Racing an in-flight grant is expected: the
caller may still receive `granted` afterwards and must release that slot.
""".
-spec cancel_slot_wait(overload(), term()) -> ok.
cancel_slot_wait({queue, Pid, _Waiters, _Timeout, _MaxQueued}, Token) ->
    roadrunner_overload_queue:cancel(Pid, Token);
cancel_slot_wait(_NeverParks, _Token) ->
    ok.

-doc """
Decrement the in-flight-request counter and the conn's own cell, paired
with `acquire_request_slot/5` (or a queue grant), and wake a parked
request if one is waiting.

The wake is guarded by an atomic read rather than sent unconditionally,
so a listener in queue mode that is not at its ceiling pays one extra
`atomics:get/2` per request and no message.
""".
-spec release_request_slot(
    roadrunner_listener:request_cap(), inflight_counter(), slot_cell(), overload()
) -> ok.
release_request_slot(infinity, _Counter, _Cell, _Overload) ->
    ok;
release_request_slot(_Max, Counter, Cell, Overload) ->
    ok = atomics:sub(Cell, 1, 1),
    ok = counters:sub(Counter, 1, 1),
    notify_release(Overload).

-spec notify_release(overload()) -> ok.
notify_release({queue, Pid, Waiters, _Timeout, _MaxQueued}) ->
    case roadrunner_overload_queue:waiting(Waiters) of
        true -> roadrunner_overload_queue:note_release(Pid);
        false -> ok
    end;
notify_release(_NeverParks) ->
    ok.

-doc """
Release `N` in-flight slots at once, taken out of a conn's cell by
`reclaim_request_slots/4` or the slot keeper. `N = 0` and `infinity` are
no-ops.
""".
-spec release_request_slots(
    roadrunner_listener:request_cap(),
    inflight_counter(),
    non_neg_integer(),
    overload()
) -> ok.
release_request_slots(_Max, _Counter, 0, _Overload) ->
    ok;
release_request_slots(infinity, _Counter, _N, _Overload) ->
    ok;
release_request_slots(_Max, Counter, N, Overload) ->
    ok = counters:sub(Counter, 1, N),
    notify_release(Overload).

-doc """
Give a connection its own in-flight cell when the listener has a finite
`max_concurrent_requests`: an `atomics` cell holding the number of slots
the conn holds (its running workers, plus grants on their way to it).
Every release the conn makes takes one off it, and a conn that is gone
has its cell emptied with `atomics:exchange/3` by whichever of its exit
path, the slot keeper or the listener's reaper sees it first, so each
slot is released exactly once.
""".
-spec with_slot_cell(proto_opts()) -> proto_opts().
with_slot_cell(#proto_opts{slot_keeper = undefined} = ProtoOpts) ->
    ProtoOpts;
with_slot_cell(ProtoOpts) ->
    ProtoOpts#proto_opts{slot_cell = atomics:new(1, [])}.

-doc """
Release every slot still in a dead conn's cell (`undefined` for a conn
with no ceiling). The listener's reaper calls it for a conn that died
without its exit path.
""".
-spec reclaim_request_slots(
    slot_cell(), roadrunner_listener:request_cap(), inflight_counter(), overload()
) -> ok.
reclaim_request_slots(undefined, _Max, _Counter, _Overload) ->
    ok;
reclaim_request_slots(Cell, Max, Counter, Overload) ->
    release_request_slots(Max, Counter, atomics:exchange(Cell, 1, 0), Overload).

-doc """
The in-flight slots an HTTP/2 or HTTP/3 connection still holds as it
closes, all counted in its `Cell`. `Workers` are its stream workers still
running (or not yet seen ending): they keep their slots after the
connection is gone, handed to the listener's slot `Keeper`, which releases
each one when its worker ends. Workers are monitored, not linked, so they
can outlive their connection; releasing their slots with it would let a
client that drops and reopens connections run handlers past
`max_concurrent_requests`. What the cell holds beyond the workers are
grants that raced the close, released at once. `Keeper` comes with its
`stopping` flag (`roadrunner_overload_queue:stopping_ref/1`).

A connection that `Parked` a request, its keeper still there when it last
looked, goes through the keeper even with no worker left: the keeper
withdraws its parked requests and then empties the cell again, so a grant
sent before the withdrawal is released rather than lost.

The slots stay in the cell through the hand-off, and the flag is read
after it is sent. A keeper that stopped with its listener, which the
connection outlived, set the flag before it read the hand-offs in its
mailbox: one sent after that is never read, so the connection empties the
cell itself, and whichever of the two empties it first takes the slots.
So does a connection whose keeper is gone without setting the flag
(killed, with its listener or on its own).
Its workers then stop counting: the connections left from before the stop
can still admit requests against the listener's counter, and a slot nothing
will release would shrink their ceiling for good. No new connection comes
to run more handlers on the slots let go early.
""".
-spec hand_off_request_slots(
    {pid(), atomics:atomics_ref()},
    atomics:atomics_ref(),
    [pid()],
    boolean(),
    pos_integer(),
    counters:counters_ref(),
    overload()
) -> ok.
hand_off_request_slots(_Keeper, Cell, [], false, Max, Counter, Overload) ->
    reclaim_request_slots(Cell, Max, Counter, Overload);
hand_off_request_slots({Keeper, Stopping}, Cell, Workers, _Parked, Max, Counter, Overload) ->
    ok = roadrunner_overload_queue:adopt(Keeper, Cell, Workers),
    %% A keeper killed outright never set its flag: being gone says the
    %% same.
    case atomics:get(Stopping, 1) =:= 0 andalso is_process_alive(Keeper) of
        true -> ok;
        false -> reclaim_request_slots(Cell, Max, Counter, Overload)
    end.

-doc false.
-spec refine_conn_label(
    proto_opts(), roadrunner_event_handler:peer()
) -> ok.
refine_conn_label(#proto_opts{listener_name = ListenerName}, Peer) ->
    proc_lib:set_label({roadrunner_conn, ListenerName, Peer}),
    ok.

%% 64 random bits in lowercase hex — collision-resistant for billions of
%% requests, short enough to embed in log lines.
%%
%% `/1` accepts a per-conn buffer of pre-generated ids and returns
%% `{RequestId, NewBuffer}` — caller threads the buffer through its own
%% state. A refill draws 256 random bytes in one `crypto:strong_rand_bytes/1`
%% call and hex-encodes them in one `binary:encode_hex/2` call, so ~32
%% requests share both, and each request takes the next 16 characters:
%% ~70 ns per id with the refill amortized, against ~76 ns hexing each
%% id's 8 bytes through a lookup table. Each slice still carries a full
%% 64 bits of independent entropy — the batch boundary doesn't reduce
%% randomness. The slice is copied out, so an id kept past its request (a
%% log line, a trace) doesn't hold the whole 512-byte batch alive.

-define(REQ_ID_BATCH_BYTES, 256).

-doc false.
-spec generate_request_id(binary()) -> {binary(), binary()}.
generate_request_id(<<Id:16/binary, Rest/binary>>) ->
    {binary:copy(Id), Rest};
generate_request_id(_Empty) ->
    %% Buffer drained (or never initialized) — refill with one NIF call and
    %% one encode.
    <<Id:16/binary, Rest/binary>> =
        binary:encode_hex(crypto:strong_rand_bytes(?REQ_ID_BATCH_BYTES), lowercase),
    {binary:copy(Id), Rest}.

%% Replaces (not merges) the conn process's logger metadata so a
%% keep-alive request never inherits the previous request's correlation.
%% A request resolved behind a trusted proxy (`real_ip`) also carries its
%% `client_ip`.
-doc false.
-spec set_request_logger_metadata(roadrunner_req:request()) -> ok.
set_request_logger_metadata(#{client_ip := ClientIP} = Req) ->
    logger:set_process_metadata((request_logger_metadata(Req))#{client_ip => ClientIP});
set_request_logger_metadata(Req) ->
    logger:set_process_metadata(request_logger_metadata(Req)).

%% The path as the client sent it, without the query, as
%% `roadrunner_req:raw_path/1` has it: a log shows how a path was written, but
%% many a log prints all metadata on each line, and links carry secrets behind
%% the `?`.
%% A listener with `log => #{query => true}` has the query beside it.
-spec request_logger_metadata(roadrunner_req:request()) -> logger:metadata().
request_logger_metadata(#{log_query := true} = Req) ->
    Metadata = request_logger_metadata(maps:remove(log_query, Req)),
    case roadrunner_req:qs(Req) of
        ~"" -> Metadata;
        Query -> Metadata#{query => Query}
    end;
request_logger_metadata(#{request_id := RequestId, method := Method, peer := Peer} = Req) ->
    #{
        request_id => RequestId,
        method => Method,
        path => roadrunner_req:raw_path(Req),
        peer => Peer
    }.

-define(RECV_BYTES_PDKEY, {?MODULE, recv_bytes}).

%% The `N` an HTTP/1 connection armed its socket with (`{active, N}`),
%% `queued` once it disarmed it with reads possibly still in the mailbox,
%% or unset while it reads passively as it always has. Body reads run
%% inside handler code, through closures that cannot see the loop state,
%% so the connection records it here (`armed/1`, `disarmed/0`), once per
%% connection rather than per request.
-define(ACTIVE_PDKEY, {?MODULE, active}).

%% Record that this HTTP/1 connection's socket is armed with
%% `{active, N}`: body reads then take its reads from the mailbox.
-doc false.
-spec armed(pos_integer()) -> ok.
armed(N) ->
    _ = put(?ACTIVE_PDKEY, N),
    ok.

%% Record that the socket reads passively again, after reads it
%% delivered while armed, which the mailbox may still hold.
-doc false.
-spec disarmed() -> ok.
disarmed() ->
    _ = put(?ACTIVE_PDKEY, queued),
    ok.

%% The manual-mode body reader of the request in flight, as its last read
%% left it (`own_reader/1`, `remember_reader/2`).
-define(READER_PDKEY, {?MODULE, body_reader}).
%% The HTTP/1.1 body whose read failed in this process, and why, for a later
%% read of it to fail the same way.
-define(FAILED_PDKEY, {?MODULE, failed_body}).
%% How much of an unread body a drain reads before it drops it and reads on
%% (`drain_reader/1`).
-define(DRAIN_STEP, 65536).
%% How many dropped bytes a linger lets pile up before it collects them
%% (`linger/3`). Under a header flood, 16 KB measured about 14% less
%% memory per lingering connection than 64 KB.
-define(LINGER_COLLECT_BYTES, 16384).

%% Drain-detection cap when in passive recv. Each recv call is bounded
%% to at most this many ms so the conn re-checks its mailbox for
%% `{roadrunner_drain, _}` between blocks. Trade-off: shorter = lower
%% drain latency, more recv NIF calls; longer = the opposite. 100 ms
%% matches typical ops-tooling expectations for graceful-drain
%% detection.
-define(DRAIN_CHECK_INTERVAL_MS, 100).

%% Milliseconds the server waits for the first byte of a body, when the
%% request's deadline leaves that much (`silence/3`).
-define(FIRST_BODY_BYTE_TIMEOUT, 10_000).

%% What came in of a request before its body is read (`make_recv/4`): the
%% bytes of all of it, the head included, and those behind the head.
-type sent() :: {Request :: non_neg_integer(), Body :: non_neg_integer()}.

%% Build a recv closure with a single overall deadline plus a rolling
%% rate check.
%%
%% Rate enforcement (anti-Slowloris): track the request's bytes received
%% and the time spent waiting on the socket for its body, the sum of every
%% recv's wait, the drain-check ticks included. After 1 s of such waiting,
%% require the bytes to average `MinRate` bytes/sec over it, otherwise
%% return `{error, slow_client}`. Time spent between reads, by the handler
%% before its first read or between two of them, or by a stream it is
%% writing to, is not waiting on the client and does not count. The
%% counters are a per-request atomics ref allocated lazily on the first
%% recv (see `recv_byte_counter/1`), so a request with no body to read
%% from the socket skips the allocation entirely.
%%
%% The average starts with the body's first byte. Clients that build a body
%% after its head, or pipe one from a program, may need seconds for it, and
%% until then hold no more than an idle connection, but for the slot of
%% `max_concurrent_requests` a request can hold. So the wait for that byte
%% has a limit of its own, `?FIRST_BODY_BYTE_TIMEOUT`, and ends as the
%% request's deadline does.
%%
%% `Sent` is what came in before the first read. All of it counts toward
%% the average, the head too: it is the client's sending as much as what
%% the reads bring, so a client that sent a small first piece, or most of
%% its body with the head, and then pauses is not taken for a silent one.
%% Any pipelined bytes behind the body count as well, a harmless
%% over-count.
-doc false.
-spec make_recv(roadrunner_transport:socket(), integer(), non_neg_integer(), sent()) ->
    fun(() -> {ok, binary()} | {error, request_timeout | slow_client | drained | term()}).
make_recv(Socket, Deadline, MinRate, Sent) ->
    _ = erase(?RECV_BYTES_PDKEY),
    fun() -> recv_body_chunk(Socket, Deadline, MinRate, Sent) end.

%% `make_recv/4` for a manual-mode body reader, which keeps its deadline
%% itself (`roadrunner_req:set_body_timeout/2` moves it) and hands it to
%% each read.
-doc false.
-spec make_reader_recv(roadrunner_transport:socket(), non_neg_integer(), sent()) ->
    fun((roadrunner_req:deadline()) -> {ok, binary()} | {error, term()}).
make_reader_recv(Socket, MinRate, Sent) ->
    _ = erase(?RECV_BYTES_PDKEY),
    Source = body_source(),
    fun(Deadline) ->
        case reads_from(Source) of
            connection ->
                recv_body_chunk(Socket, Deadline, MinRate, Sent);
            socket ->
                Now = erlang:monotonic_time(microsecond),
                recv_body_passive(Socket, Deadline, MinRate, Sent, Now);
            nowhere ->
                {error, not_owner}
        end
    end.

%% Who may read this body off the socket: the connection's process, and how
%% it reads. An armed socket leaves the body in the connection's mailbox,
%% which another process cannot see: the socket would give that one the bytes
%% behind those, and the connection would take the ones left for the next
%% request. So such a read is refused, which leaves the body unaccounted
%% for, and the connection closes.
-type body_source() :: {pid(), pos_integer() | queued | undefined}.

-doc false.
-spec body_source() -> body_source().
body_source() ->
    {self(), get(?ACTIVE_PDKEY)}.

-spec reads_from(body_source()) -> connection | socket | nowhere.
reads_from({Conn, _Mode}) when Conn =:= self() -> connection;
reads_from({_Conn, undefined}) -> socket;
reads_from({_Conn, _Mode}) -> nowhere.

%% One drain-aware body read, kept out of the closure so a
%% chunk-timeout tick can recurse without rebuilding it.
%%
%% Each read is bounded by `?DRAIN_CHECK_INTERVAL_MS` rather than by the
%% whole remaining deadline, so a peer that stalls mid-body still
%% notices a graceful drain. Passive recv cannot see the mailbox, so
%% without the cap a half-sent body would park here for the entire
%% `request_timeout`, outlive the drain deadline and be hard-killed by
%% `roadrunner_listener:drain/2` — turning a graceful drain into a
%% forced one and reporting `{timeout, N}` rather than `{ok, drained}`.
%% This is the same cap the header path takes in
%% `roadrunner_conn_loop:recv_passive/3`, for the same reason. Normal
%% traffic never pays for it: the next chunk of a body already in flight
%% arrives in microseconds, so the cap only fires for a client that
%% stopped sending.
%%
%% Once the deadline has passed nothing more is read, on the socket or
%% from the mailbox, though more bytes may wait there: a read with no time
%% left still returns those, so a client that sends faster than its body is
%% read would never be cut off. A timeout with time still left on the
%% deadline is a drain-check tick and loops; one without is the
%% request_timeout itself. The clock is read in microseconds, so short
%% waits add up to what they took rather than to whole milliseconds.
-spec recv_body_chunk(
    roadrunner_transport:socket(),
    roadrunner_req:deadline(),
    non_neg_integer(),
    sent()
) ->
    {ok, binary()} | {error, request_timeout | slow_client | drained | term()}.
recv_body_chunk(Socket, Deadline, MinRate, Sent) ->
    Now = erlang:monotonic_time(microsecond),
    case get(?ACTIVE_PDKEY) of
        undefined ->
            recv_body_passive(Socket, Deadline, MinRate, Sent, Now);
        queued ->
            recv_body_queued(Socket, Deadline, MinRate, Sent, Now);
        N ->
            case remaining(Deadline, Now div 1000) of
                %% It reads nothing either once the time is up.
                0 -> recv_body_passive(Socket, Deadline, MinRate, Sent, Now);
                _ -> recv_body_active(Socket, Deadline, MinRate, Sent, N, Now)
            end
    end.

%% A body read on a socket disarmed with reads still in the mailbox:
%% those come first, in order, with no wait, then the socket.
-spec recv_body_queued(
    roadrunner_transport:socket(),
    roadrunner_req:deadline(),
    non_neg_integer(),
    sent(),
    integer()
) ->
    {ok, binary()} | {error, request_timeout | slow_client | drained | term()}.
recv_body_queued(Socket, Deadline, MinRate, Sent, Now) ->
    {DataTag, _ClosedTag, _ErrorTag} = roadrunner_transport:messages(Socket),
    Sock = roadrunner_transport:message_socket(Socket),
    receive
        {DataTag, Sock, Data} ->
            counted(Data, 0, MinRate, Sent)
    after 0 ->
        recv_body_passive(Socket, Deadline, MinRate, Sent, Now)
    end.

%% `Now`, in microseconds, is when this read started waiting.
%%
%% Bytes that have come are never held against the client. One that sent too little so
%% far gets no more time (`standing/2`), but what is there already is taken: on a server
%% with much to do this process may have got its turn late, long after they came.
-spec recv_body_passive(
    roadrunner_transport:socket(),
    roadrunner_req:deadline(),
    non_neg_integer(),
    sent(),
    integer()
) ->
    {ok, binary()} | {error, request_timeout | slow_client | drained | term()}.
recv_body_passive(Socket, Deadline, MinRate, Sent, Now) ->
    Remaining = remaining(Deadline, Now div 1000),
    case drain_pending() of
        drain ->
            {error, drained};
        ok when Remaining =:= 0 ->
            {error, request_timeout};
        ok ->
            Standing = standing(MinRate, Sent),
            Wait =
                case Standing of
                    ok -> min(Remaining, ?DRAIN_CHECK_INTERVAL_MS);
                    {error, _} -> 0
                end,
            Result = roadrunner_transport:recv(Socket, 0, Wait),
            Then = erlang:monotonic_time(microsecond),
            case Result of
                {ok, Data} ->
                    counted(Data, Then - Now, MinRate, Sent);
                {error, timeout} when Wait =:= Remaining ->
                    {error, request_timeout};
                {error, timeout} when Wait =:= 0 ->
                    Standing;
                {error, timeout} ->
                    %% A drain-check tick, where silence counts toward the
                    %% rate as well.
                    ok = add_wait(Then - Now, MinRate, Sent),
                    case remaining(Deadline, Then div 1000) of
                        0 -> after_the_deadline(roadrunner_transport:recv(Socket, 0, 0));
                        _ -> recv_body_passive(Socket, Deadline, MinRate, Sent, Then)
                    end;
                {error, _} = E ->
                    E
            end
    end.

%% The deadline passed while this process waited for its turn. What came before it is
%% taken with one last read. The next one finds that the time is up.
-spec after_the_deadline({ok, binary()} | {error, term()}) -> {ok, binary()} | {error, term()}.
after_the_deadline({error, timeout}) -> {error, request_timeout};
after_the_deadline(Result) -> Result.

%% A body read on a socket armed with `{active, N}`: the bytes arrive as
%% messages, so it waits in `receive`, which also sees a drain the moment
%% it is sent (no `?DRAIN_CHECK_INTERVAL_MS` tick needed). It matches
%% only socket messages and the drain, so the rest of the mailbox, which
%% in manual body buffering may hold messages meant for the handler, is
%% left alone. The socket's passive message arms it again. With a minimum
%% rate the wait wakes every `?DRAIN_CHECK_INTERVAL_MS` to hold a silent
%% peer to it, which the bytes alone cannot do once they stop. `Now`, in
%% microseconds, is when this wait started.
%%
%% As a passive read does, it takes bytes that are there also from a client that sent
%% too little so far, or whose time is up. A process that gets its turn late is given
%% the end of its wait before them.
-spec recv_body_active(
    roadrunner_transport:socket(),
    roadrunner_req:deadline(),
    non_neg_integer(),
    sent(),
    pos_integer(),
    integer()
) ->
    {ok, binary()} | {error, request_timeout | slow_client | drained | term()}.
recv_body_active(Socket, Deadline, MinRate, Sent, N, Now) ->
    {DataTag, ClosedTag, ErrorTag} = roadrunner_transport:messages(Socket),
    Sock = roadrunner_transport:message_socket(Socket),
    PassiveTag = roadrunner_transport:passive_message(Socket),
    Remaining = remaining(Deadline, Now div 1000),
    Standing = standing(MinRate, Sent),
    Wait =
        case Standing of
            ok -> rate_tick(Remaining, MinRate);
            {error, _} -> 0
        end,
    receive
        {DataTag, Sock, Data} ->
            counted(Data, erlang:monotonic_time(microsecond) - Now, MinRate, Sent);
        {PassiveTag, Sock} ->
            case roadrunner_transport:setopts(Socket, [{active, N}]) of
                ok ->
                    Then = erlang:monotonic_time(microsecond),
                    ok = add_wait(Then - Now, MinRate, Sent),
                    recv_body_active(Socket, Deadline, MinRate, Sent, N, Then);
                {error, _} = E ->
                    E
            end;
        {ClosedTag, Sock} ->
            {error, closed};
        {ErrorTag, Sock, Reason} ->
            {error, Reason};
        {roadrunner_drain, _DrainDeadline} ->
            {error, drained}
    after Wait ->
        case Wait of
            Remaining ->
                ok = roadrunner_transport:catch_up(Socket),
                receive
                    {DataTag, Sock, Data} -> {ok, Data}
                after 0 -> {error, request_timeout}
                end;
            0 ->
                Standing;
            _Tick ->
                Then = erlang:monotonic_time(microsecond),
                ok = add_wait(Then - Now, MinRate, Sent),
                ok =
                    case standing(MinRate, Sent) of
                        ok -> ok;
                        {error, _} -> roadrunner_transport:catch_up(Socket)
                    end,
                recv_body_active(Socket, Deadline, MinRate, Sent, N, Then)
        end
    end.

%% How long an armed body read waits: the time left on its deadline, cut
%% to a tick when a minimum rate needs checking while the peer is silent.
-spec rate_tick(timeout(), non_neg_integer()) -> timeout().
rate_tick(Remaining, 0) ->
    Remaining;
rate_tick(Remaining, _MinRate) ->
    min(Remaining, ?DRAIN_CHECK_INTERVAL_MS).

%% Whether a body read may wait for more, by the bytes that came so far and
%% the time spent waiting for them. The wait for the body's first byte ends
%% as the request's deadline does, a later one by the rate. Without a
%% minimum rate only the deadline ends either.
-spec standing(non_neg_integer(), sent()) -> ok | {error, request_timeout | slow_client}.
standing(0, _Sent) ->
    ok;
standing(MinRate, Sent) ->
    Counter = recv_byte_counter(Sent),
    WaitedMs = atomics:get(Counter, 2) div 1000,
    Total = atomics:get(Counter, 1),
    case body_begun(Total, Sent) of
        false when WaitedMs =< ?FIRST_BODY_BYTE_TIMEOUT -> ok;
        false -> {error, request_timeout};
        true -> hold_to_rate(WaitedMs, Total, MinRate)
    end.

%% Whether a byte of the body has come: with the head, or since, when the
%% request has more bytes than it had then.
-spec body_begun(non_neg_integer(), sent()) -> boolean().
body_begun(Total, {Request, Body}) ->
    Body > 0 orelse Total > Request.

-spec hold_to_rate(non_neg_integer(), non_neg_integer(), non_neg_integer()) ->
    ok | {error, slow_client}.
hold_to_rate(WaitedMs, Total, MinRate) ->
    case rate_ok(WaitedMs, Total, MinRate) of
        true -> ok;
        false -> {error, slow_client}
    end.

%% Waiting that ended without bytes counts toward the next check.
-spec add_wait(integer(), non_neg_integer(), sent()) -> ok.
add_wait(_Waited, 0, _Sent) ->
    ok;
add_wait(Waited, _MinRate, Sent) ->
    atomics:add(recv_byte_counter(Sent), 2, Waited).

%% Milliseconds left before `Deadline`, none once it has passed.
-spec remaining(roadrunner_req:deadline(), integer()) -> timeout().
remaining(infinity, _Now) ->
    infinity;
remaining(Deadline, Now) ->
    max(0, Deadline - Now).

%% A body read's bytes, counted toward the request's running rate after
%% `Waited` more microseconds of waiting for them. The body's first ones
%% start the count of that time, so the wait for them is not in it.
%% Without a minimum rate there is nothing to count.
-spec counted(binary(), integer(), non_neg_integer(), sent()) -> {ok, binary()}.
counted(Data, _Waited, 0, _Sent) ->
    {ok, Data};
counted(Data, Waited, _MinRate, Sent) ->
    Counter = recv_byte_counter(Sent),
    Total = atomics:add_get(Counter, 1, byte_size(Data)),
    ok =
        case body_begun(Total - byte_size(Data), Sent) of
            false -> atomics:put(Counter, 2, 0);
            true -> atomics:add(Counter, 2, Waited)
        end,
    {ok, Data}.

%% Zero-timeout look for a queued drain. Unlike
%% `roadrunner_conn_loop:drain_mailbox_check/0`, which also discards
%% every other message it finds, this matches selectively and leaves the
%% rest of the mailbox untouched: in `manual` body buffering the handler
%% itself drives these reads, so the conn's mailbox may already hold
%% messages meant for the handler (a `{loop, ...}` response's pushes,
%% say). Dropping those would lose user data. The loop's own version
%% runs before any handler code, where nothing else can be waiting.
-spec drain_pending() -> drain | ok.
drain_pending() ->
    receive
        {roadrunner_drain, _Deadline} -> drain
    after 0 ->
        ok
    end.

%% Cap on a single passive recv, shared with
%% `roadrunner_conn_loop:recv_passive/3`. Exposed as a function because
%% the two paths live in different modules and the value must not drift.
-doc false.
-spec drain_check_interval_ms() -> pos_integer().
drain_check_interval_ms() ->
    ?DRAIN_CHECK_INTERVAL_MS.

%% Get-or-create the per-request body counters: slot 1 the request's bytes
%% received, slot 2 the microseconds spent waiting for its body, from the
%% body's first byte on once that is there. Allocated lazily
%% on the first recv so a bodyless or fully-buffered request (whose recv
%% closure is never invoked) skips the `atomics` allocation; memoized in
%% the process dictionary until `make_recv/4` or `make_reader_recv/3`
%% resets it for the next request. It starts from what came in before the
%% first read, which the recv closure carries, so a process the handler
%% spawned to read the body, whose dictionary the closure never reset,
%% counts that too. Process-local state is safe
%% because the HTTP/1 connection process reads one request body at a
%% time.
-spec recv_byte_counter(sent()) -> atomics:atomics_ref().
recv_byte_counter({Request, _Body}) ->
    case get(?RECV_BYTES_PDKEY) of
        undefined ->
            Ref = atomics:new(2, [{signed, false}]),
            ok = atomics:put(Ref, 1, Request),
            _ = put(?RECV_BYTES_PDKEY, Ref),
            Ref;
        Ref ->
            Ref
    end.

-doc false.
%% A 1-second grace lets a slow handshake / TLS session start without
%% being misclassified. After that, the running average must meet the
%% minimum or the client is dropped. `MinRate = 0` falls through and
%% always passes — the inequality `Total * 1000 >= 0` is trivially true.
-spec rate_ok(integer(), non_neg_integer(), non_neg_integer()) -> boolean().
rate_ok(ElapsedMs, _Total, _MinRate) when ElapsedMs =< 1000 -> true;
rate_ok(ElapsedMs, Total, MinRate) -> Total * 1000 >= MinRate * ElapsedMs.

%% The earliest time, on the clock `Start` is read from, at which `Total`
%% bytes received since `Start` fail `rate_ok/3`: past the grace, and
%% past the point where they average below `MinRate`. `infinity` when no
%% rate is set. Lets a wait for more bytes end exactly when silence would
%% fail the rate, instead of polling for it.
-doc false.
-spec rate_deadline(integer(), non_neg_integer(), non_neg_integer()) -> integer() | infinity.
rate_deadline(_Start, _Total, 0) ->
    infinity;
rate_deadline(Start, Total, MinRate) ->
    Start + max(1001, Total * 1000 div MinRate + 1).

-doc false.
-spec peer(roadrunner_transport:socket()) -> roadrunner_event_handler:peer().
peer(Socket) ->
    case roadrunner_transport:peername(Socket) of
        %% A Unix domain socket's peer has no address.
        {ok, {local, _}} -> undefined;
        {ok, Peer} -> Peer;
        {error, _} -> undefined
    end.

%% The connection's `t:roadrunner_req:conn_info/0`, built once per
%% connection and carried on each request: it reads the socket only when
%% `roadrunner_req:sockname/1`, `peercert/1` or `tls_info/1` asks.
-doc false.
-spec conn_info(roadrunner_transport:socket()) -> roadrunner_req:conn_info().
conn_info(Socket) ->
    fun
        (sockname) -> roadrunner_transport:sockname(Socket);
        (peercert) -> roadrunner_transport:peercert(Socket);
        (tls_info) -> roadrunner_transport:tls_info(Socket)
    end.

-doc false.
-spec scheme(roadrunner_transport:socket()) -> http | https.
scheme({gen_tcp, _}) -> http;
scheme({ssl, _}) -> https;
scheme({fake, _}) -> http.

-doc false.
-spec resolve_handler(dispatch(), roadrunner_req:request()) -> resolved().
resolve_handler({handler, Mod, Pipeline, State}, _Req) ->
    {ok, Mod, #{}, Pipeline, State, undefined};
resolve_handler({handler, Mod, Pipeline, State, Limits}, _Req) ->
    {ok, Mod, #{}, Pipeline, State, Limits};
resolve_handler({router, ListenerName}, Req) ->
    %% Routes are stored in `persistent_term` by `roadrunner_listener` so
    %% the lookup is O(1) and `roadrunner_listener:reload_routes/2` can
    %% atomically swap the table without bouncing the listener. The
    %% listener erases them as it stops, and a connection can outlive it
    %% (`roadrunner_listener:stop/1` does not wait for its connections):
    %% the request then finds them gone. A lookup with a default costs what
    %% one without does.
    case persistent_term:get({roadrunner_routes, ListenerName}, undefined) of
        undefined ->
            listener_gone;
        Compiled ->
            Method = roadrunner_req:method(Req),
            case roadrunner_router:resolve(Method, roadrunner_req:raw_path(Req), Compiled) of
                {method_not_allowed, _Allowed} = NotAllowed ->
                    case roadrunner_router:implements(Method, Compiled) of
                        true -> NotAllowed;
                        false -> not_implemented
                    end;
                Resolved ->
                    Resolved
            end
    end.

%% The body cap of a resolved request: its route's `max_content_length` when
%% the route sets one, else the listener's `Default`.
-doc false.
-spec body_cap(resolved(), non_neg_integer()) -> roadrunner_router:body_limit().
body_cap({ok, _Handler, _Bindings, _Pipeline, _State, undefined}, Default) ->
    Default;
body_cap({ok, _Handler, _Bindings, _Pipeline, _State, {undefined, _Ceiling}}, Default) ->
    Default;
body_cap({ok, _Handler, _Bindings, _Pipeline, _State, {Max, _Ceiling}}, _Default) ->
    Max;
body_cap({ok, _Handler, _Bindings, _Pipeline, _State, {undefined, _Ceiling, _Fresh}}, Default) ->
    Default;
body_cap({ok, _Handler, _Bindings, _Pipeline, _State, {Max, _Ceiling, _Fresh}}, _Default) ->
    Max;
body_cap({ok, _Handler, _Bindings, _Pipeline, _State, Max}, _Default) ->
    Max;
body_cap(_Resolved, Default) ->
    Default.

%% The body cap of an HTTP/2 or HTTP/3 request from its decoded field
%% section: the `max_content_length` of the route its `:method` and `:path`
%% resolve to, else the listener's `Default` (no such route setting one, a
%% listener without routes, or a section missing either field, which
%% dispatch then rejects). Those connections otherwise leave routing to the
%% stream worker, so this runs only when a body would outgrow `Default` or
%% an `Expect: 100-continue` request needs its answer now. Routes gone with
%% the listener leave `Default` too: the stream worker then refuses the
%% request (`resolve_handler/2`), its body held to the listener's cap
%% until then.
-doc false.
-spec route_body_cap(dispatch(), roadrunner_http:headers(), non_neg_integer()) ->
    roadrunner_router:body_limit().
route_body_cap({router, ListenerName}, Headers, Default) ->
    case {lists:keyfind(~":method", 1, Headers), lists:keyfind(~":path", 1, Headers)} of
        {{_, Method}, {_, Target}} ->
            case persistent_term:get({roadrunner_routes, ListenerName}, undefined) of
                undefined ->
                    Default;
                Compiled ->
                    body_cap(
                        roadrunner_router:resolve(
                            Method, roadrunner_req:target_path(Target), Compiled
                        ),
                        Default
                    )
            end;
        _ ->
            Default
    end;
route_body_cap(_Handler, _Headers, Default) ->
    Default.

%% What an HTTP/2 or HTTP/3 stream keeps of its request's headers once the request
%% is built, for its body still to come: what `route_body_cap/3` looks at, and the
%% length it is held to. The request has all of them, and the stream can outlive
%% it, for as long as its client leaves the response. A value can be a slice of all
%% that came with it, so it gets bytes of its own.
-doc false.
-spec kept_headers(roadrunner_http:headers()) -> roadrunner_http:headers().
kept_headers(Headers) ->
    [{Name, roadrunner_bin:own(Value, 1)} || {Name, Value} <- Headers, is_kept(Name)].

-spec is_kept(binary()) -> boolean().
is_kept(~":method") -> true;
is_kept(~":path") -> true;
is_kept(~"content-length") -> true;
is_kept(_Name) -> false.

%% How an HTTP/2 or HTTP/3 request whose body is still to come is answered
%% for its `Expect` field (RFC 9110 §10.1.1, HTTP/2 and HTTP/3 being "HTTP/1.1
%% or later"): `too_large` when it expects `100-continue` with a declared
%% `content-length` already over its route's body cap, the 413 its body would
%% earn anyway (the route looked up only then); `continue` when it otherwise
%% expects `100-continue`, the 100
%% that asks for the body; `malformed` when it expects `100-continue` with a
%% `content-length` that isn't one valid length (repeated, not digits, or
%% past 2^63 - 1), a malformed request (RFC 9113 §8.1.1, RFC 9114 §4.1.2)
%% that gets no 100; `none` when it expects nothing. HTTP/1.1 decides
%% from the request's framing instead (`roadrunner_conn_loop:expect_answer/4`).
-doc false.
-spec expect_answer(proto_opts(), roadrunner_http:headers(), non_neg_integer()) ->
    none | continue | too_large | malformed.
expect_answer(ProtoOpts, Headers, MaxCL) ->
    case lists:keyfind(~"expect", 1, Headers) of
        {_, Expect} ->
            case
                roadrunner_http:expectation(Expect) =:= continue andalso
                    roadrunner_http:request_content_length(Headers)
            of
                {ok, Declared} ->
                    #proto_opts{dispatch = Dispatch} = ProtoOpts,
                    case Declared > route_body_cap(Dispatch, Headers, MaxCL) of
                        true -> too_large;
                        false -> continue
                    end;
                false ->
                    none;
                none ->
                    continue;
                error ->
                    malformed
            end;
        false ->
            none
    end.

%% A request with its client's address (`client_ip`) when its connection is
%% from a trusted proxy (`RealIp`, `roadrunner_real_ip:peer_trust/2`),
%% resolved from the request's forwarding header; `undefined` trust, the
%% common case, leaves the request as it is.
-doc false.
-spec with_client_ip(
    roadrunner_req:request(),
    roadrunner_real_ip:trust(),
    roadrunner_event_handler:peer()
) -> roadrunner_req:request().
with_client_ip(Req, undefined, _Peer) ->
    Req;
with_client_ip(#{headers := Headers} = Req, RealIp, undefined) ->
    %% A Unix domain socket's client, trusted as the nearest hop: a client
    %% address only when the header names one.
    case roadrunner_real_ip:resolve(RealIp, undefined, Headers) of
        undefined -> Req;
        IP -> Req#{client_ip => IP}
    end;
with_client_ip(#{headers := Headers} = Req, RealIp, {PeerIP, _Port}) ->
    Req#{client_ip => roadrunner_real_ip:resolve(RealIp, PeerIP, Headers)}.

%% Mark a request of a listener with `log => #{query => true}`, so that what tells of the
%% request, here and in an event handler, knows it may name the query.
-doc false.
-spec with_logged_query(roadrunner_req:request(), proto_opts()) -> roadrunner_req:request().
with_logged_query(Req, #proto_opts{log_query = false}) -> Req;
with_logged_query(Req, #proto_opts{log_query = true}) -> Req#{log_query => true}.

%% The `Allow` header value for a `405`, built from the methods
%% `roadrunner_router:match/3` reports as accepted on the path. Flattened here
%% because the HPACK and QPACK encoders size header values with `byte_size/1`,
%% so h2 and h3 need a binary rather than the iodata the HTTP/1 writer takes.
-doc false.
-spec allow_header_value([binary()]) -> binary().
allow_header_value(Allowed) ->
    iolist_to_binary(lists:join(~", ", Allowed)).

%% Read a whole body framed by `Framing` (from `body_framing/1`). A
%% request without one (`none`) has no body to read, so the conn loop
%% answers it without coming here.
-doc false.
-spec read_body(
    roadrunner_http1:framing(),
    binary(),
    fun(() -> {ok, binary()} | {error, term()}),
    non_neg_integer(),
    {pos_integer(), pos_integer(), pos_integer()}
) ->
    {ok, Body :: iodata(), Leftover :: binary()}
    | {error,
        content_length_too_large
        | bad_content_length
        | bad_transfer_encoding
        | term()}.
read_body(chunked, Buffered, RecvFun, MaxCL, TrailerLimits) ->
    read_chunked(Buffered, RecvFun, MaxCL, <<>>, TrailerLimits, 0);
read_body({content_length, N}, _Buffered, _RecvFun, MaxCL, _TrailerLimits) when N > MaxCL ->
    {error, content_length_too_large};
read_body({content_length, N}, Buffered, RecvFun, _MaxCL, _TrailerLimits) ->
    read_body_until(N, Buffered, RecvFun);
read_body({error, _} = Err, _Buffered, _RecvFun, _MaxCL, _TrailerLimits) ->
    Err.

%% RFC 9110 §10.1.1: send the interim `HTTP/1.1 100 Continue` to a
%% client that gates its body on it. The conn loop decides when
%% (`Expect: 100-continue` and no body bytes in hand yet, see
%% `expects_continue/1`).
-doc false.
-spec send_continue(roadrunner_transport:socket()) -> ok.
send_continue(Socket) ->
    _ = roadrunner_transport:send(Socket, ~"HTTP/1.1 100 Continue\r\n\r\n"),
    ok.

%% Whether the request carries an `Expect: 100-continue` the server
%% answers with the interim 100. Never for HTTP/1.0: RFC 9110 §10.1.1
%% ignores an HTTP/1.0 client's expectation, and §15.2 forbids sending it
%% a 1xx response.
-doc false.
-spec expects_continue(roadrunner_req:request()) -> boolean().
expects_continue(#{version := {1, 0}}) ->
    false;
expects_continue(#{cached_decisions := Decisions}) ->
    roadrunner_http1:expectation(Decisions) =:= continue;
expects_continue(Req) ->
    %% Manually-built request maps (tests, middleware) skip the parse-time
    %% precompute — fall back to parsing the header.
    case roadrunner_req:header_normalized(~"expect", Req) of
        undefined -> false;
        Value -> roadrunner_http:expectation(Value) =:= continue
    end.

-doc false.
-spec make_body_reader(
    roadrunner_http1:body_framing(),
    binary(),
    fun((roadrunner_req:deadline()) -> {ok, binary()} | {error, term()}),
    roadrunner_router:body_limit(),
    {pos_integer(), pos_integer(), pos_integer()},
    integer()
) -> h1_body_reader().
make_body_reader(Framing, Buffered, Recv, Max, TrailerLimits, Deadline) ->
    ok = forget_reader(),
    #h1_body_reader{
        framing = Framing,
        buffered = Buffered,
        bytes_read = 0,
        pending = <<>>,
        done = false,
        recv = Recv,
        deadline = Deadline,
        request_deadline = Deadline,
        id = erlang:unique_integer(),
        max = Max,
        trailer_limits = TrailerLimits,
        chunk_left = 0,
        ledger = new_ledger(Framing)
    }.

%% What all copies of a body's reader share: how many reads it has had, `-1`
%% while one is under way and for good once one failed. A request without a
%% body needs none.
-spec new_ledger(roadrunner_http1:body_framing()) -> atomics:atomics_ref() | none.
new_ledger(none) -> none;
new_ledger(_Framing) -> atomics:new(1, []).

%% The connection keeps the reader it hands to a handler, and the later ones
%% its own process reads with (`moved/1`), so the request the handler gives
%% back decides nothing by itself (`latest_reader/1`).
-doc false.
-spec own_reader(h1_body_reader()) -> ok.
own_reader(Reader) ->
    _ = put(?READER_PDKEY, Reader),
    ok.

%% The body reader of an HTTP/2 request in manual body mode: its DATA is
%% delimited by the stream, so the reader pulls what the connection has
%% received through `recv` (`stream_recv/2`) until the stream's end, held to
%% `Max` bytes. A request whose stream already ended with its headers has no
%% body to pull (`Done`).
-doc false.
-spec stream_body_reader(pid(), pos_integer(), integer(), non_neg_integer(), boolean()) ->
    stream_body_reader().
stream_body_reader(Conn, StreamId, Deadline, Max, Done) ->
    #stream_body_reader{
        buffered = <<>>,
        bytes_read = 0,
        done = Done,
        recv = stream_recv(Conn, StreamId),
        deadline = Deadline,
        id = erlang:unique_integer(),
        max = Max,
        source = {Conn, StreamId}
    }.

%% A manual-mode request whose body arrived whole before dispatch (an
%% HTTP/3 request in one chunk) reads it through a stream reader as well:
%% its `body` gives way to a reader whose one pull hands over those bytes
%% as the end of the body, so reads with a `length` and the `Max` cap work
%% as for a body still arriving. `Len` is the body's size, which the
%% connection counted as it arrived: `0` is a stream that ended with its
%% headers, with nothing to pull.
-doc false.
-spec with_arrived_body_reader(
    roadrunner_req:request(), iodata(), non_neg_integer(), non_neg_integer()
) ->
    roadrunner_req:request().
with_arrived_body_reader(Req, Body, Len, Max) ->
    Reader = #stream_body_reader{
        buffered = <<>>,
        bytes_read = 0,
        done = Len =:= 0,
        recv = fun(_Deadline) -> {ok, Body, true} end,
        deadline = infinity,
        id = erlang:unique_integer(),
        max = Max
    },
    (maps:remove(body, Req))#{body_reader => Reader}.

%% A request whose handler reads its body as it arrives (HTTP/2 and HTTP/3
%% in manual mode): its buffered `body` gives way to a stream body reader
%% pulling from this connection process, until `Timeout` ms from now and
%% held to `Max` bytes. `ContinueOwed` marks a client holding its body back
%% for a 100 Continue, which a streaming response asks this connection for
%% before it starts (`continue_before_stream/1`).
-doc false.
-spec with_body_reader(
    roadrunner_req:request(), pos_integer(), non_neg_integer(), non_neg_integer(), boolean()
) ->
    roadrunner_req:request().
with_body_reader(Req, StreamId, Timeout, Max, ContinueOwed) ->
    Deadline = erlang:monotonic_time(millisecond) + Timeout,
    Reader0 = stream_body_reader(self(), StreamId, Deadline, Max, false),
    Reader =
        case ContinueOwed of
            true -> Reader0#stream_body_reader{continue = {self(), StreamId}};
            false -> Reader0
        end,
    (maps:remove(body, Req))#{body_reader => Reader}.

%% RFC 9110 §10.1.1, for a response about to stream (`stream`, `loop`) while
%% its client still holds the body back for the 100 Continue left to the
%% first read: the 100 goes out first, so a handler that reads the body as it
%% streams gets it, and no 100 lands after the final response. On HTTP/1.1
%% this process sends it; on HTTP/2 and HTTP/3 the connection does, ahead of
%% the response the worker sends next, and answers once it has. A complete
%% response (buffered, `sendfile`) does not ask: the client is answered, and
%% a body no handler reads is never asked for.
-doc false.
-spec continue_before_stream(roadrunner_req:request()) -> ok.
continue_before_stream(#{body_reader := #h1_body_reader{continue = {Socket, Owed, _Source}}}) ->
    send_continue_once(Owed, Socket);
continue_before_stream(#{body_reader := #stream_body_reader{continue = {Conn, StreamId}}}) ->
    MRef = monitor(process, Conn),
    Conn ! {roadrunner_continue, self(), StreamId},
    receive
        {roadrunner_continued, StreamId} -> ok;
        {'DOWN', MRef, process, Conn, _} -> ok
    end,
    true = demonitor(MRef, [flush]),
    ok;
continue_before_stream(_Req) ->
    ok.

%% A final response sent by a `roadrunner_send` fun while the 100 Continue
%% is still owed: the fun may read the body after it, and an interim
%% response goes before the final one, never after (RFC 9110 §15.2), so no
%% later read sends it. On HTTP/1.1 the reader's flag is set; on HTTP/2 and
%% HTTP/3 the connection is told, ahead of the reads it orders after it.
-doc false.
-spec skip_continue(roadrunner_req:request()) -> ok.
skip_continue(#{body_reader := #h1_body_reader{continue = {_Socket, Owed, _Source}}}) ->
    atomics:put(Owed, 1, 1);
skip_continue(#{body_reader := #stream_body_reader{continue = {Conn, StreamId}}}) ->
    _ = Conn ! {roadrunner_skip_continue, StreamId},
    ok;
skip_continue(_Req) ->
    ok.

%% The HTTP/1.1 100 Continue a body reader owes, asked for by its first read
%% and by a response that streams first (`continue_before_stream/1`), from
%% any copy of the request: sent once, by whichever asks first.
-spec send_continue_once(atomics:atomics_ref(), roadrunner_transport:socket()) -> ok.
send_continue_once(Owed, Socket) ->
    case atomics:exchange(Owed, 1, 1) of
        0 -> send_continue(Socket);
        1 -> ok
    end.

%% The connection's answer to a stream body reader's demand (`stream_recv/2`
%% receives it): DATA, `Fin` marking the body's end.
-doc false.
-spec send_body(pid(), pos_integer(), iodata(), boolean()) -> ok.
send_body(Reader, StreamId, Data, Fin) ->
    _ = Reader ! {roadrunner_body, StreamId, Data, Fin},
    ok.

%% The read failing with `Reason`, for a reader waiting on it (`undefined`:
%% none is).
-doc false.
-spec send_body_error(pid() | undefined, pos_integer(), atom()) -> ok.
send_body_error(undefined, _StreamId, _Reason) ->
    ok;
send_body_error(Reader, StreamId, Reason) ->
    _ = Reader ! {roadrunner_body_error, StreamId, Reason},
    ok.

%% The recv of a stream body reader, run in the worker that reads the body:
%% ask the connection for the stream's next DATA and wait for it, until the
%% reader's `Deadline`. The connection answers with what it holds, or with
%% the next DATA to arrive, and `Fin` once the stream has ended; a stream it
%% no longer has, or a connection that goes away, ends the read.
-spec stream_recv(pid(), pos_integer()) ->
    fun((roadrunner_req:deadline()) -> {ok, iodata(), boolean()} | {error, term()}).
stream_recv(Conn, StreamId) ->
    fun(Deadline) ->
        MRef = monitor(process, Conn),
        Conn ! {roadrunner_body_demand, self(), StreamId},
        await_reply(Conn, StreamId, MRef, Deadline)
    end.

%% Wait for the connection's answer to the demand sent before, until
%% `Deadline`, watching it with `MRef`, which is taken down after.
-spec await_reply(pid(), non_neg_integer(), reference(), roadrunner_req:deadline()) ->
    {ok, iodata(), boolean()} | {error, term()}.
await_reply(Conn, StreamId, MRef, Deadline) ->
    Timeout = remaining(Deadline, erlang:monotonic_time(millisecond)),
    Result =
        receive
            {roadrunner_body, StreamId, Data, Fin} -> {ok, Data, Fin};
            {roadrunner_body_error, StreamId, Reason} -> {error, Reason};
            {'DOWN', MRef, process, Conn, _} -> {error, closed}
        after Timeout -> withdraw_demand(Conn, StreamId, MRef)
        end,
    true = demonitor(MRef, [flush]),
    Result.

%% A read in two steps, for a process that waits on messages of its own as
%% the body arrives (`roadrunner_grpc:recv_async/1`): `demand_body/1` asks
%% the connection for the next DATA without waiting, the answer lands in
%% the mailbox, and `body_message/2` takes it in. `ready` is a reader whose
%% next `next_chunk` read returns at once: bytes an earlier read left over,
%% a body that has ended or failed, or one that arrived whole. The caller
%% watches the connection itself; `await_body/1` waits for the answer
%% instead, and `withdraw_body/1` takes the demand back.
-doc false.
-spec demand_body(body_reader()) -> demanded | ready.
demand_body(
    #stream_body_reader{source = {Conn, StreamId}, buffered = Buf, done = false} = BS
) ->
    case iolist_size(Buf) =:= 0 andalso not read_failed(BS) of
        true ->
            _ = Conn ! {roadrunner_body_demand, self(), StreamId},
            demanded;
        false ->
            ready
    end;
demand_body(_BS) ->
    ready.

%% The connection's answer to `demand_body/1`'s demand, as a `next_chunk`
%% read returns it, or `ignore` for any other message. An empty DATA that
%% does not end the body comes back as `more` with no bytes.
-doc false.
-spec body_message(term(), body_reader()) ->
    read_result()
    | ignore.
body_message(
    {roadrunner_body, StreamId, Data, Fin}, #stream_body_reader{source = {_Conn, StreamId}} = BS
) ->
    delivered(BS, {ok, Data, Fin});
body_message(
    {roadrunner_body_error, StreamId, Reason},
    #stream_body_reader{source = {_Conn, StreamId}} = BS
) ->
    delivered(BS, {error, Reason});
body_message(_Message, _BS) ->
    ignore.

%% Wait for the answer to `demand_body/1`'s demand, until the reader's
%% deadline, as a `next_chunk` read would.
-doc false.
-spec await_body(body_reader()) ->
    read_result().
await_body(#stream_body_reader{source = {Conn, StreamId}, deadline = Deadline} = BS) ->
    MRef = monitor(process, Conn),
    delivered(BS, await_reply(Conn, StreamId, MRef, Deadline)).

%% Take `demand_body/1`'s demand back, as a read that timed out does: the
%% body ends with `request_timeout`, and DATA handed over before is dropped.
-doc false.
-spec withdraw_body(body_reader()) -> {error, request_timeout}.
withdraw_body(#stream_body_reader{source = {Conn, StreamId}} = BS) ->
    MRef = monitor(process, Conn),
    Result = withdraw_demand(Conn, StreamId, MRef),
    true = demonitor(MRef, [flush]),
    delivered(BS, Result).

%% The connection's answer taken into the reader, all of it handed out.
-spec delivered(stream_body_reader(), {ok, iodata(), boolean()} | {error, term()}) ->
    read_result(stream_body_reader()).
delivered(BS, Answer) ->
    Result =
        case pulled(BS, Answer) of
            {ok, #stream_body_reader{buffered = Data, done = true} = BS1} ->
                {ok, Data, BS1#stream_body_reader{buffered = <<>>}};
            {ok, #stream_body_reader{buffered = Data} = BS1} ->
                {more, Data, BS1#stream_body_reader{buffered = <<>>}};
            {error, _} = E ->
                E
        end,
    remember_reader(BS, Result).

%% A read that timed out takes its demand back from the connection, which
%% answers once it holds no more for this worker; anything it handed over
%% before is dropped, so no late DATA lands in a mailbox nobody reads it
%% from (a `{loop, ...}` handler's, say).
-spec withdraw_demand(pid(), pos_integer(), reference()) -> {error, request_timeout}.
withdraw_demand(Conn, StreamId, MRef) ->
    Conn ! {roadrunner_body_withdraw, self(), StreamId},
    receive
        {roadrunner_body_withdrawn, StreamId} -> ok;
        {'DOWN', MRef, process, Conn, _} -> ok
    end,
    ok = drop_delivered(StreamId),
    {error, request_timeout}.

-spec drop_delivered(pos_integer()) -> ok.
drop_delivered(StreamId) ->
    receive
        {roadrunner_body, StreamId, _Data, _Fin} -> drop_delivered(StreamId);
        {roadrunner_body_error, StreamId, _Reason} -> drop_delivered(StreamId)
    after 0 -> ok
    end.

-doc false.
-spec body_framing(roadrunner_req:request()) ->
    roadrunner_http1:framing().
body_framing(#{cached_decisions := Decisions} = Req) ->
    version_framing(roadrunner_http1:framing(Decisions), Req);
body_framing(#{headers := Headers} = Req) ->
    %% Manually-built request maps without cached_decisions: compute them
    %% so both paths frame the body by the same rules.
    version_framing(
        roadrunner_http1:framing(roadrunner_http1:compute_cached_decisions(Headers)), Req
    ).

%% RFC 9112 §6.1: an HTTP/1.0 message with Transfer-Encoding MUST be
%% treated as if its framing is faulty and the connection closed after it.
%% An HTTP/1.0 peer may not know chunked at all, and a proxy on its path may
%% frame the body by Content-Length or by close instead, so its length
%% cannot be determined reliably: answer it as RFC 9112 §6.3 answers a
%% request whose length is unreliable, 400 and close, rather than read a
%% body the hops may disagree on. That includes a list ending in chunked
%% after an unsupported coding, which HTTP/1.1 answers 501. Any other
%% Transfer-Encoding is already a 400 on every version.
-spec version_framing(
    roadrunner_http1:framing(),
    roadrunner_req:request()
) ->
    roadrunner_http1:framing().
version_framing(chunked, #{version := {1, 1}}) -> chunked;
version_framing({error, unsupported_transfer_coding} = Err, #{version := {1, 1}}) -> Err;
version_framing(chunked, _Req) -> {error, bad_transfer_encoding};
version_framing({error, unsupported_transfer_coding}, _Req) -> {error, bad_transfer_encoding};
version_framing(Framing, _Req) -> Framing.

-spec read_body_until(
    non_neg_integer(),
    binary(),
    fun(() -> {ok, binary()} | {error, term()})
) ->
    {ok, iodata(), binary()} | {error, term()}.
read_body_until(N, Buffered, _RecvFun) when byte_size(Buffered) >= N ->
    <<Body:N/binary, Leftover/binary>> = Buffered,
    {ok, Body, Leftover};
read_body_until(N, Buffered, RecvFun) ->
    %% The auto-path body field is `iodata()` so handlers that only need
    %% `iolist_size/1` or want to forward the body via `gen_tcp:send/2`
    %% never pay the flatten cost. Handlers requiring a flat binary
    %% (e.g. pattern matching, `roadrunner_qs:parse/1`) call
    %% `iolist_to_binary/1` themselves.
    gather(N - byte_size(Buffered), RecvFun, roadrunner_http:append_body([], Buffered)).

%% The next `Need` bytes off the wire, behind the body so far, and what came
%% past them. Small pieces are gathered (`roadrunner_http:append_body/2`), so a
%% body that comes a few bytes at a time takes about the memory of its bytes.
-spec gather(pos_integer(), fun(() -> {ok, binary()} | {error, term()}), iolist()) ->
    {ok, iolist(), Leftover :: binary()} | {error, term()}.
gather(Need, RecvFun, Body) ->
    case RecvFun() of
        {ok, Data} when byte_size(Data) >= Need ->
            <<Piece:Need/binary, Leftover/binary>> = Data,
            {ok, roadrunner_http:append_body(Body, Piece), Leftover};
        {ok, Data} ->
            gather(Need - byte_size(Data), RecvFun, roadrunner_http:append_body(Body, Data));
        {error, _} = E ->
            E
    end.

%% Read chunks until the size-0 last-chunk, concatenating decoded data
%% into the result. Caps the accumulated body at MaxCL — a malicious
%% client cannot stream unbounded chunked bytes past the configured
%% limit. `Left` is what a large chunk still lacks: its data goes to the
%% body as it arrives, so a chunk costs the same in whatever pieces it
%% comes. Kept in the buffer until it is whole, it would be parsed, and so
%% copied, once per read.
-spec read_chunked(
    binary(),
    fun(() -> {ok, binary()} | {error, term()}),
    non_neg_integer(),
    binary(),
    {pos_integer(), pos_integer(), pos_integer()},
    non_neg_integer()
) ->
    {ok, binary(), binary()} | {error, content_length_too_large | term()}.
read_chunked(Buf, RecvFun, MaxCL, Body, TrailerLimits, Left0) ->
    %% `parse_chunk_part/4` rejects a declared chunk size over the
    %% remaining budget on its size line, so an oversized chunk can't
    %% buffer past the cap before this loop sees it.
    case roadrunner_http1:parse_chunk_part(Buf, TrailerLimits, MaxCL - byte_size(Body), Left0) of
        {ok, last, _Trailers, Leftover} ->
            %% Bytes after the size-0 last-chunk + trailer block are
            %% pipelined-next-request leftover; thread them up so the
            %% conn can feed them into the next parse.
            {ok, Body, Leftover};
        {ok, Data, Rest} ->
            %% Append each chunk to the body as it is decoded. Rebuilding
            %% `<<Data/binary, More/binary>>` on the way back up a body
            %% recursion copied the tail at every level, O(n^2) in the
            %% chunk count (64 x 1 KB chunks: 85 us against 14 us).
            read_chunked(Rest, RecvFun, MaxCL, <<Body/binary, Data/binary>>, TrailerLimits, 0);
        {part, Data, Left} ->
            case RecvFun() of
                {ok, More} ->
                    read_chunked(
                        More, RecvFun, MaxCL, <<Body/binary, Data/binary>>, TrailerLimits, Left
                    );
                {error, _} = E ->
                    E
            end;
        {extension, Length, Left, Rest} ->
            %% Not content, but off the limit too: it could be any length.
            read_chunked(Rest, RecvFun, MaxCL - Length, Body, TrailerLimits, Left);
        {more, _} ->
            case RecvFun() of
                {ok, More} ->
                    read_chunked(
                        roadrunner_bin:append(Buf, More), RecvFun, MaxCL, Body, TrailerLimits, Left0
                    );
                {error, _} = E ->
                    E
            end;
        {error, _} = E ->
            E
    end.

%% Read and discard, in steps of `?DRAIN_STEP` bytes, whatever the handler
%% left in a manual-mode `body_reader`, returning any post-body leftover bytes that belong to a
%% pipelined next request. `roadrunner_conn_loop`'s finishing phase
%% threads `Leftover` forward into the next `reading_request` parse so
%% pipelined clients get their N+1 request seen; a WebSocket session's
%% close path, which keeps the reader but not the request, drains it too.
-doc false.
-spec drain_reader(h1_body_reader()) -> {ok, binary()} | {error, term()}.
drain_reader(BS) ->
    %% A step at a time, each dropped before the next: the body may be as
    %% large as its cap allows, or have none (`max_content_length =>
    %% infinity`), and only its end is wanted. As for the handler's
    %% reads, the rate counts only the time the drain waits on the client.
    case consume_reader(BS, {length, ?DRAIN_STEP}) of
        {more, _Bytes, BS1} -> drain_reader(BS1);
        {ok, _Bytes, #h1_body_reader{buffered = Leftover}} -> {ok, Leftover};
        {error, _} = E -> E
    end.

%% The reader that knows where the request's body stands, to drain it from
%% there: the connection's own when its process did the reading, else the one
%% in the request the handler gave back (`none` without one), when another
%% process did. An error when neither is up to date, `body_lost` or what a
%% read failed with: a read failed, is still under way, or its result was not
%% given back. Bytes were then taken off the socket that nobody here knows
%% of, and what follows them must not be taken for the next request.
%%
%% The reader is the connection's from here on: the ledger is taken for good,
%% as by a read that never ends, so a process the handler left with a copy
%% takes nothing off the socket while the connection drains it, or after.
-doc false.
-spec latest_reader(body_reader() | none) -> {ok, h1_body_reader()} | {error, term()}.
latest_reader(Returned) ->
    %% Looked at and taken in one step, so no read can begin in between.
    Take = fun(Ledger) -> atomics:exchange(Ledger, 1, -1) end,
    up_to_date(erase(?READER_PDKEY), Returned, Take).

%% Whether the connection cannot go on past this request's body, as far as
%% can be told before it drains: `latest_reader/1` would find no reader, or
%% one of a body that is never read, held back for a 100 Continue nobody
%% asked for or declared over its cap. A read in another process can still
%% begin before the drain.
-doc false.
-spec closes_after(body_reader() | none) -> boolean().
closes_after(Returned) ->
    case up_to_date(get(?READER_PDKEY), Returned, fun(Ledger) -> atomics:get(Ledger, 1) end) of
        {ok, #h1_body_reader{framing = none}} -> false;
        {ok, #h1_body_reader{continue = {_, _, _}}} -> true;
        {ok, #h1_body_reader{framing = {content_length, N}, max = Max}} -> N > Max;
        {ok, _Chunked} -> false;
        {error, _Reason} -> true
    end.

-spec up_to_date(
    h1_body_reader() | undefined, body_reader() | none, fun((atomics:atomics_ref()) -> integer())
) ->
    {ok, h1_body_reader()} | {error, term()}.
up_to_date(#h1_body_reader{ledger = none} = Own, _Returned, _ReadsOf) ->
    {ok, Own};
up_to_date(#h1_body_reader{ledger = Ledger, reads = Reads, id = Id} = Own, Returned, ReadsOf) ->
    %% The one given back first: it has the deadline the handler set.
    case {ReadsOf(Ledger), Returned} of
        {Now, #h1_body_reader{ledger = Ledger, reads = Now}} -> {ok, Returned};
        {Reads, _} -> {ok, Own};
        _ -> {error, failure(Id)}
    end;
up_to_date(undefined, _Returned, _ReadsOf) ->
    {error, body_lost}.

-spec failure(integer()) -> term().
failure(Id) ->
    case get(?FAILED_PDKEY) of
        {Id, Reason} -> Reason;
        _ -> body_lost
    end.

%% Whether the request in flight, one in manual mode, has no body at all.
-doc false.
-spec bodyless() -> boolean().
bodyless() ->
    case get(?READER_PDKEY) of
        #h1_body_reader{framing = none} -> true;
        _ -> false
    end.

%% Take the body to its end, from where the handler's reads left it, and
%% return the bytes after it: what a WebSocket session starts from. A body
%% the client still holds back for a 100 Continue is asked for, where a
%% plain response leaves it unsent. By the request's own deadline at the
%% latest, whatever the handler moved its reads to.
-doc false.
-spec finish_body(h1_body_reader() | none) -> {ok, binary()} | {error, term()}.
finish_body(Reader) ->
    case latest_reader(Reader) of
        {error, _} = Error ->
            Error;
        {ok, #h1_body_reader{deadline = Deadline, request_deadline = RequestDeadline} = Latest} ->
            drain_reader(Latest#h1_body_reader{deadline = min(Deadline, RequestDeadline)})
    end.

%% Drop the reader the last read left, which holds what it read off the
%% socket past the body: a WebSocket session has those bytes now, and lives
%% on in this process.
-doc false.
-spec forget_reader() -> ok.
forget_reader() ->
    _ = erase(?READER_PDKEY),
    _ = erase(?FAILED_PDKEY),
    ok.

%% Whether a read of this body failed (`remember_reader/2`), which ends it.
-spec read_failed(stream_body_reader()) -> boolean().
read_failed(#stream_body_reader{id = Id}) ->
    case get(?READER_PDKEY) of
        {failed, Id, _Reason} -> true;
        _ -> false
    end.

-doc """
Consume bytes from a manual-mode `body_reader()`. Returns either the
final tail (`{ok, Bytes, NewState}` — the body has been fully drained)
or a partial chunk (`{more, Bytes, NewState}` — more is still pending).
Used by `roadrunner_req:read_body/1,2`; not part of the public API.

`Mode` is `all` (drain to end) or `{length, N}` (read up to `N`
bytes — content-length framing only; chunked falls through to a
full read).
""".
-spec consume_body_reader(
    body_reader(), all | next_chunk | {length, non_neg_integer()}
) ->
    read_result().
consume_body_reader(#stream_body_reader{id = Id} = BS, Mode) ->
    case get(?READER_PDKEY) of
        {failed, Id, Reason} -> {error, Reason};
        _ -> remember_reader(BS, consume_reader(BS, Mode))
    end;
consume_body_reader(#h1_body_reader{ledger = none} = BS, Mode) ->
    consume_reader(BS, Mode);
consume_body_reader(#h1_body_reader{id = Id, ledger = Ledger, reads = Reads} = BS, Mode) ->
    case get(?FAILED_PDKEY) of
        {Id, Reason} ->
            {error, Reason};
        _ ->
            case atomics:compare_exchange(Ledger, 1, Reads, -1) of
                ok -> settle(BS, consume_reader(BS, Mode));
                %% An older copy: the body was read past it, or a read failed
                %% or is under way.
                _Now -> {error, body_already_read}
            end
    end.

%% A read of the body is over: the ledger moves on, unless it failed.
-spec settle(h1_body_reader(), read_result()) -> read_result().
settle(#h1_body_reader{id = Id}, {error, Reason} = Error) ->
    _ = put(?FAILED_PDKEY, {Id, Reason}),
    Error;
settle(#h1_body_reader{ledger = Ledger, reads = Reads}, {Tag, Bytes, BS}) ->
    BS1 = BS#h1_body_reader{reads = Reads + 1},
    ok = atomics:put(Ledger, 1, Reads + 1),
    ok = moved(BS1),
    {Tag, Bytes, BS1}.

%% In the connection's own process, a read of its current body moves the
%% reader it keeps (`own_reader/1`).
-spec moved(h1_body_reader()) -> ok.
moved(#h1_body_reader{ledger = Ledger} = BS) ->
    case get(?READER_PDKEY) of
        #h1_body_reader{ledger = Ledger} -> own_reader(BS);
        _ -> ok
    end.

%% A failed read ends the body: a read gathers what it takes from several
%% receives before it returns, and one that fails partway has taken bytes no
%% copy of the reader knows of, so every later read of that body fails the
%% same way (`consume_body_reader/2`) instead of reading on from the wrong
%% place.
-spec remember_reader(stream_body_reader(), read_result()) -> read_result().
remember_reader(#stream_body_reader{id = Id}, {error, Reason} = E) ->
    _ = put(?READER_PDKEY, {failed, Id, Reason}),
    E;
remember_reader(_BS, {_, _Bytes, BS} = Result) ->
    _ = put(?READER_PDKEY, BS),
    Result.

-spec consume_reader(
    body_reader(), all | next_chunk | {length, non_neg_integer()}
) ->
    read_result().
consume_reader(#h1_body_reader{continue = {Socket, Owed, Source}} = BS, Mode) ->
    %% The client is holding its body back for a 100 Continue the conn left
    %% to this first read (`roadrunner_conn_loop:read_body/8`): send it,
    %% then read. The rate counts only the time the reads wait, so none is
    %% counted before the client could start sending. Not for a read that is
    %% refused.
    case reads_from(Source) of
        nowhere ->
            {error, not_owner};
        _ ->
            ok = send_continue_once(Owed, Socket),
            consume_reader(BS#h1_body_reader{continue = undefined}, Mode)
    end;
consume_reader(#stream_body_reader{} = BS, all) ->
    stream_collect(BS, infinity, [], 0);
consume_reader(#stream_body_reader{} = BS, {length, N}) ->
    stream_collect(BS, N, [], 0);
consume_reader(#stream_body_reader{} = BS, next_chunk) ->
    stream_next(BS);
consume_reader(#h1_body_reader{framing = none} = BS, _Mode) ->
    %% Per RFC 9112 §6.3: no framing means the body is empty.
    %% Any `buffered` bytes are pipelined-next-request leftovers —
    %% preserve them in the body_reader's `buffered` field so
    %% `roadrunner_conn_loop`'s finishing phase can thread them into
    %% the next `reading_request` parse for full pipelining support.
    {ok, <<>>, BS};
consume_reader(
    #h1_body_reader{framing = {content_length, N}, bytes_read = Read} = BS, _Mode
) when Read >= N ->
    {ok, <<>>, BS};
consume_reader(#h1_body_reader{framing = {content_length, N}, max = Max}, _Mode) when N > Max ->
    %% A declared length over the cap fails every read, one of a piece as
    %% much as one of the whole body, before any of it is read.
    {error, content_length_too_large};
consume_reader(
    #h1_body_reader{
        framing = {content_length, N},
        bytes_read = Read,
        buffered = Buf,
        recv = Recv,
        deadline = Deadline
    } = BS,
    Mode
) ->
    Remaining = N - Read,
    Want =
        case Mode of
            all -> Remaining;
            next_chunk -> Remaining;
            {length, L} -> min(Remaining, L)
        end,
    case fill_n(Want, Buf, fun() -> Recv(Deadline) end) of
        {ok, Bytes, NewBuf} ->
            NewRead = Read + iolist_size(Bytes),
            NewState = BS#h1_body_reader{buffered = NewBuf, bytes_read = NewRead},
            case NewRead >= N of
                true -> {ok, Bytes, NewState};
                false -> {more, Bytes, NewState}
            end;
        {error, _} = E ->
            E
    end;
consume_reader(#h1_body_reader{framing = chunked} = BS, all) ->
    %% Drain everything left: any pending decoded bytes plus all
    %% remaining chunks, accumulated in one return. Iodata stays unflattened
    %% so callers that only need `iolist_size/1` or want to forward via
    %% `gen_tcp:send/2` skip a flatten.
    chunked_collect(BS, infinity, []);
consume_reader(#h1_body_reader{framing = chunked} = BS, {length, N}) ->
    chunked_collect(BS, N, []);
consume_reader(#h1_body_reader{framing = chunked} = BS, next_chunk) ->
    next_chunk(BS).
%% Non-chunked framing (none, content_length) is handled by the
%% earlier clauses above — `next_chunk` is treated as a full drain
%% inside those, since there are no chunk boundaries to honor.

%% Gather up to `Want` bytes of a stream body (`infinity`: all of them),
%% the bytes an earlier length-bounded read left in `buffered` first, then
%% more from the connection. `Acc` holds what is gathered, `Got` its size.
%% The result is `ok` once the body has ended with nothing left over, else
%% `more`.
-spec stream_collect(
    stream_body_reader(), infinity | non_neg_integer(), iolist(), non_neg_integer()
) ->
    read_result(stream_body_reader()).
stream_collect(#stream_body_reader{buffered = Buf, done = Done} = BS, Want, Acc, Got) ->
    Size = iolist_size(Buf),
    case Want of
        infinity when Done ->
            {ok, [Acc, Buf], BS#stream_body_reader{buffered = <<>>}};
        _ when is_integer(Want), Got + Size >= Want ->
            Take = Want - Got,
            <<Head:Take/binary, Rest/binary>> = iolist_to_binary(Buf),
            Status =
                case Done andalso Rest =:= <<>> of
                    true -> ok;
                    false -> more
                end,
            {Status, [Acc, Head], BS#stream_body_reader{buffered = Rest}};
        _ when Done ->
            {ok, [Acc, Buf], BS#stream_body_reader{buffered = <<>>}};
        _ ->
            case stream_pull(BS) of
                {ok, BS1} ->
                    Acc1 = roadrunner_http:append_body(Acc, Buf, Size),
                    stream_collect(BS1, Want, Acc1, Got + Size);
                {error, _} = E ->
                    E
            end
    end.

%% The next piece of a stream body: what an earlier read left over, else the
%% next DATA the connection hands over.
-spec stream_next(stream_body_reader()) ->
    read_result(stream_body_reader()).
stream_next(#stream_body_reader{buffered = Buf, done = Done} = BS) ->
    case iolist_size(Buf) of
        0 when Done ->
            {ok, <<>>, BS};
        0 ->
            case stream_pull(BS#stream_body_reader{buffered = <<>>}) of
                {ok, BS1} -> stream_next(BS1);
                {error, _} = E -> E
            end;
        _ when Done ->
            {ok, Buf, BS#stream_body_reader{buffered = <<>>}};
        _ ->
            {more, Buf, BS#stream_body_reader{buffered = <<>>}}
    end.

%% One round with the connection: its DATA becomes `buffered` (empty
%% before), held to the reader's `max`.
-spec stream_pull(stream_body_reader()) ->
    {ok, stream_body_reader()} | {error, term()}.
stream_pull(#stream_body_reader{recv = Recv, deadline = Deadline} = BS) ->
    pulled(BS, Recv(Deadline)).

%% A round's answer: its DATA becomes `buffered`, held to the reader's
%% `max`.
-spec pulled(stream_body_reader(), {ok, iodata(), boolean()} | {error, term()}) ->
    {ok, stream_body_reader()} | {error, term()}.
pulled(#stream_body_reader{bytes_read = Read, max = Max} = BS, {ok, Data, Fin}) ->
    case Read + iolist_size(Data) of
        Total when Total > Max ->
            {error, content_length_too_large};
        Total ->
            {ok, BS#stream_body_reader{buffered = Data, bytes_read = Total, done = Fin}}
    end;
pulled(_BS, {error, _} = E) ->
    E.

%% Pull decoded chunked-body bytes out of `BS` until either `Want`
%% bytes are collected or the body is fully drained. `Want` is either
%% `infinity` (drain to end — caller asked for `all`) or a positive
%% integer (caller asked for `{length, N}`). Returns
%% `{ok | more, Bytes, BS2}` with Bytes as iodata (propagated through
%% `consume_body_reader` to the public API unflattened).
-spec chunked_collect(h1_body_reader(), infinity | non_neg_integer(), iolist()) ->
    read_result(h1_body_reader()).
chunked_collect(#h1_body_reader{pending = Pending} = BS, Want, Acc) when
    Want =/= infinity, byte_size(Pending) >= Want
->
    %% Pending alone satisfies the request — no need to look at the
    %% wire. The body may or may not have more bytes; we always tag
    %% `more` here and let the next call detect end-of-body via the
    %% `done` clause below.
    <<Take:Want/binary, RestPending/binary>> = Pending,
    {more, [Acc, Take], BS#h1_body_reader{pending = RestPending}};
chunked_collect(#h1_body_reader{pending = Pending} = BS, Want, Acc) when byte_size(Pending) > 0 ->
    %% Take everything pending, then try to fill more from the wire.
    NewWant =
        case Want of
            infinity -> infinity;
            N -> N - byte_size(Pending)
        end,
    chunked_collect(
        BS#h1_body_reader{pending = <<>>}, NewWant, roadrunner_http:append_body(Acc, Pending)
    );
chunked_collect(#h1_body_reader{done = true} = BS, _Want, Acc) ->
    {ok, Acc, BS};
chunked_collect(
    #h1_body_reader{
        buffered = Buf,
        recv = Recv,
        deadline = Deadline,
        max = Max,
        bytes_read = Read,
        trailer_limits = TrailerLimits,
        chunk_left = Left0
    } = BS,
    Want,
    Acc
) ->
    case roadrunner_http1:parse_chunk_part(Buf, TrailerLimits, budget(Max, Read), Left0) of
        {ok, Data, Rest} ->
            NewRead = Read + byte_size(Data),
            BS2 = BS#h1_body_reader{
                buffered = Rest, bytes_read = NewRead, pending = Data, chunk_left = 0
            },
            chunked_collect(BS2, Want, Acc);
        {part, <<>>, Left} ->
            case Recv(Deadline) of
                {ok, More} ->
                    chunked_collect(
                        BS#h1_body_reader{buffered = More, chunk_left = Left}, Want, Acc
                    );
                {error, _} = E ->
                    E
            end;
        {part, Data, Left} ->
            NewRead = Read + byte_size(Data),
            BS2 = BS#h1_body_reader{
                buffered = <<>>, bytes_read = NewRead, pending = Data, chunk_left = Left
            },
            chunked_collect(BS2, Want, Acc);
        {extension, Length, Left, Rest} ->
            BS2 = BS#h1_body_reader{
                buffered = Rest, bytes_read = Read + Length, chunk_left = Left
            },
            chunked_collect(BS2, Want, Acc);
        {ok, last, _Trailers, Rest} ->
            chunked_collect(BS#h1_body_reader{buffered = Rest, done = true}, Want, Acc);
        {more, _} ->
            case Recv(Deadline) of
                {ok, More} ->
                    chunked_collect(
                        BS#h1_body_reader{buffered = roadrunner_bin:append(Buf, More)}, Want, Acc
                    );
                {error, _} = E ->
                    E
            end;
        {error, _} = E ->
            E
    end.

%% What a chunked body may still bring under its reader's `max`: no cap
%% for a route that sets `max_content_length => infinity`.
-spec budget(roadrunner_router:body_limit(), non_neg_integer()) -> roadrunner_router:body_limit().
budget(infinity, _Read) -> infinity;
budget(Max, Read) -> Max - Read.

%% Pull exactly one decoded chunk out of a chunked body_reader. Pending
%% bytes (left over from a length-bounded read) are returned first; if
%% pending is empty, parse the next wire chunk. End-of-body returns
%% `{ok, <<>>, BS}`.
-spec next_chunk(h1_body_reader()) ->
    {ok, binary(), h1_body_reader()}
    | {more, binary(), h1_body_reader()}
    | {error, term()}.
next_chunk(#h1_body_reader{pending = Pending} = BS) when byte_size(Pending) > 0 ->
    {more, Pending, BS#h1_body_reader{pending = <<>>}};
next_chunk(#h1_body_reader{done = true} = BS) ->
    {ok, <<>>, BS};
next_chunk(
    #h1_body_reader{
        buffered = Buf,
        recv = Recv,
        deadline = Deadline,
        max = Max,
        bytes_read = Read,
        trailer_limits = TrailerLimits,
        chunk_left = Left0
    } = BS
) ->
    case roadrunner_http1:parse_chunk_part(Buf, TrailerLimits, budget(Max, Read), Left0) of
        {ok, Data, Rest} ->
            NewRead = Read + byte_size(Data),
            {more, Data, BS#h1_body_reader{buffered = Rest, bytes_read = NewRead, chunk_left = 0}};
        {part, <<>>, Left} ->
            case Recv(Deadline) of
                {ok, More} -> next_chunk(BS#h1_body_reader{buffered = More, chunk_left = Left});
                {error, _} = E -> E
            end;
        {part, Data, Left} ->
            NewRead = Read + byte_size(Data),
            {more, Data, BS#h1_body_reader{
                buffered = <<>>, bytes_read = NewRead, chunk_left = Left
            }};
        {extension, Length, Left, Rest} ->
            next_chunk(BS#h1_body_reader{
                buffered = Rest, bytes_read = Read + Length, chunk_left = Left
            });
        {ok, last, _Trailers, Rest} ->
            {ok, <<>>, BS#h1_body_reader{buffered = Rest, done = true}};
        {more, _} ->
            case Recv(Deadline) of
                {ok, More} ->
                    next_chunk(BS#h1_body_reader{buffered = roadrunner_bin:append(Buf, More)});
                {error, _} = E ->
                    E
            end;
        {error, _} = E ->
            E
    end.

-spec fill_n(non_neg_integer(), binary(), fun(() -> {ok, binary()} | {error, term()})) ->
    {ok, iodata(), binary()} | {error, term()}.
fill_n(N, Buf, _Recv) when byte_size(Buf) >= N ->
    <<Bytes:N/binary, Rest/binary>> = Buf,
    {ok, Bytes, Rest};
fill_n(N, Buf, Recv) ->
    %% The iolist propagates through `consume_body_reader` to the caller
    %% unflattened so callers that only need `iolist_size/1` (or want to
    %% forward via `gen_tcp:send/2`) avoid an O(total-body) copy.
    gather(N - byte_size(Buf), Recv, roadrunner_http:append_body([], Buf)).

-doc false.
-spec parse_loop(binary(), fun(() -> {ok, binary()} | {error, term()})) ->
    {ok, roadrunner_req:request(), binary()} | {error, term()}.
parse_loop(Buf, RecvFun) ->
    case roadrunner_http1:parse_request(Buf) of
        {ok, Req, Rest} ->
            {ok, Req, Rest};
        {more, _} ->
            case RecvFun() of
                {ok, Data} -> parse_loop(roadrunner_bin:append(Buf, Data), RecvFun);
                {error, _} = E -> E
            end;
        {error, _} = E ->
            E
    end.

%% RFC 9110 §15.2: a 1xx is interim and cannot be a final response. The
%% single-response handler API cannot express "interim 1xx then final", so
%% a returned 1xx is always a misuse, whatever the response shape; replace
%% it with a buffered 500 rather than put an invalid final 1xx on the wire.
%% Every protocol runs this before sending, so the response it sends,
%% reports to telemetry and decides keep-alive on is the 500. Legitimate
%% interim 100-continue is sent by `send_continue/1`, not this path;
%% a `{websocket, _, _}` upgrade (status 101) is not a handler 1xx.
-doc false.
-spec final_response(h1 | h2 | h3, module(), roadrunner_handler:response()) ->
    roadrunner_handler:response().
final_response(_Protocol, _Handler, {websocket, _, _} = Response) ->
    Response;
final_response(_Protocol, Handler, {websocket, _, _, Headers}) when is_list(Headers) ->
    %% The 0.11 shape: the upgrade options became a map in 0.12. Named in
    %% the log, so the upgrade fails loudly instead of as a bare crash.
    logger:error(#{
        msg => "roadrunner websocket upgrade options must be a map, as #{headers => Headers}",
        handler => Handler
    }),
    {500, [{~"content-type", ~"text/plain"}], ~"Internal Server Error"};
final_response(_Protocol, _Handler, {websocket, _, _, _} = Response) ->
    Response;
final_response(Protocol, Handler, Response) ->
    case response_status(Response) of
        Status when Status >= 100, Status =< 199 ->
            logger:error(#{
                msg => interim_message(Protocol),
                handler => Handler,
                status => Status
            }),
            {500, [{~"content-type", ~"text/plain"}], ~"Internal Server Error"};
        _ ->
            Response
    end.

-spec interim_message(h1 | h2 | h3) -> string().
interim_message(h1) ->
    "roadrunner h1 handler returned an interim 1xx status as a final response";
interim_message(h2) ->
    "roadrunner h2 handler returned an interim 1xx status as a final response";
interim_message(h3) ->
    "roadrunner h3 handler returned an interim 1xx status as a final response".

%% What a handler returned, if it is a response with a request.
-doc false.
-spec returned(term()) -> roadrunner_handler:result().
returned({_Response, _Req} = Result) -> Result;
returned(Other) -> error({bad_return, Other}).

%% Whether a returned response has a shape that can be sent; another one is a
%% crash of the handler, before any of it is sent.
-doc false.
-spec checked_response(roadrunner_handler:response()) -> roadrunner_handler:response().
checked_response({Status, _, _} = Response) when is_integer(Status) ->
    Response;
checked_response({stream, Status, _, Fun} = Response) when
    is_integer(Status), is_function(Fun, 1)
->
    Response;
checked_response({loop, Status, _, _} = Response) when is_integer(Status) ->
    Response;
checked_response({sendfile, Status, _, {_, Offset, Length}} = Response) when
    is_integer(Status), is_integer(Offset), is_integer(Length)
->
    Response;
checked_response({websocket, Mod, _} = Response) when is_atom(Mod) ->
    Response;
checked_response({websocket, Mod, _, Opts} = Response) when is_atom(Mod), is_map(Opts) ->
    Response;
checked_response(Response) ->
    error({bad_return, Response}).

%% Order matters — `{websocket, _, _}` is a 3-tuple too, so the
%% atom-tagged variants must precede the buffered catch-all.
-doc false.
-spec response_status(roadrunner_handler:response()) -> roadrunner_http:status().
response_status({websocket, _, _, _}) -> 101;
response_status({stream, Status, _, _}) -> Status;
response_status({loop, Status, _, _}) -> Status;
response_status({sendfile, Status, _, _}) -> Status;
response_status({websocket, _, _}) -> 101;
response_status({Status, _, _}) when is_integer(Status) -> Status;
response_status(Response) -> error({bad_return, Response}).

-doc false.
-spec response_kind(roadrunner_handler:response()) ->
    buffered | stream | loop | sendfile | websocket.
response_kind({websocket, _, _, _}) -> websocket;
response_kind({stream, _, _, _}) -> stream;
response_kind({loop, _, _, _}) -> loop;
response_kind({sendfile, _, _, _}) -> sendfile;
response_kind({websocket, _, _}) -> websocket;
%% The status guard keeps `{send, ...}` out: its kind is the response
%% its fun sent, which the dispatch sites report themselves.
response_kind({Status, _, _}) when is_integer(Status) -> buffered.

%% Whether a response carries content. One to a HEAD request never does (RFC 9110
%% §9.3.2), nor does a 204 or a 304 (§6.4.1).
-doc false.
-spec has_content(binary(), roadrunner_http:status()) -> boolean().
has_content(~"HEAD", _Status) -> false;
has_content(_Method, Status) -> Status =/= 204 andalso Status =/= 304.

%% RFC 9110 §9.3.2: a HEAD response carries the same headers the GET
%% would but no content. Collapse the body-bearing shapes (buffered,
%% sendfile) to a header-only response on a HEAD request, and for a 204 or
%% a 304, which never carry content (RFC 9110 §6.4.1); the streaming
%% shapes (stream / loop) are left to the handler, matching h1 (which
%% strips only buffered + sendfile). Used by the h2 / h3 workers, which
%% otherwise have no method-aware response step — h1 handles HEAD
%% directly in `dispatch_response/4`.
-doc false.
-spec head_response(roadrunner_handler:response(), binary()) -> roadrunner_handler:response().
head_response({sendfile, Status, Headers, _Spec}, ~"HEAD") ->
    {Status, Headers, <<>>};
head_response({Status, Headers, _Body}, ~"HEAD") when is_integer(Status) ->
    {Status, Headers, <<>>};
head_response({sendfile, Status, Headers, _Spec}, _Method) when Status =:= 204; Status =:= 304 ->
    {Status, no_content_headers(Status, Headers), <<>>};
head_response({Status, Headers, _Body}, _Method) when Status =:= 204; Status =:= 304 ->
    {Status, no_content_headers(Status, Headers), <<>>};
head_response(Response, _Method) ->
    Response.

%% A 204 names no `content-length` (RFC 9110 §8.6); a 304 may, for the
%% content a 200 would have.
-doc false.
-spec no_content_headers(204 | 304, roadrunner_http:headers()) -> roadrunner_http:headers().
no_content_headers(204, Headers) ->
    [Header || {Name, _} = Header <- Headers, Name =/= ~"content-length"];
no_content_headers(304, Headers) ->
    Headers.

%% HTTP/1.0 default close. HTTP/1.1 keep-alive unless either side
%% set Connection: close.
-doc false.
-spec keep_alive_decision(roadrunner_req:request(), roadrunner_http:headers()) ->
    keep_alive | close.
%% Common-case fast path: HTTP/1.1, parser-cached request `Connection`
%% empty or exactly `keep-alive` (what browsers send; on HTTP/1.1 it
%% carries no `close` token, so it decides the same as empty), response
%% has no `connection` header → `keep_alive` directly. Skips the
%% lowercase + has_token dance (~120 ns for `keep-alive`) entirely.
keep_alive_decision(#{version := {1, 1}, cached_decisions := Decisions} = Req, RespHeaders) when
    is_list(RespHeaders)
->
    case roadrunner_http1:connection_lower(Decisions) of
        ReqConn when ReqConn =:= <<>>; ReqConn =:= ~"keep-alive" ->
            case lists:keymember(~"connection", 1, RespHeaders) of
                false -> keep_alive;
                true -> keep_alive_decision_full(Req, RespHeaders)
            end;
        _ ->
            keep_alive_decision_full(Req, RespHeaders)
    end;
keep_alive_decision(Req, RespHeaders) ->
    keep_alive_decision_full(Req, RespHeaders).

-spec keep_alive_decision_full(roadrunner_req:request(), roadrunner_http:headers()) ->
    keep_alive | close.
keep_alive_decision_full(Req, RespHeaders) ->
    ReqConn = req_connection_lower(Req),
    RespConn = roadrunner_bin:ascii_lowercase(resp_connection_token(RespHeaders)),
    Close = ~"close",
    case roadrunner_req:version(Req) of
        {1, 0} ->
            %% RFC 9112 §9.3 + RFC 9110 §7.6.1: HTTP/1.0 default is close, but
            %% `Connection: keep-alive` from client opts in (so long
            %% as the response doesn't force close). `andalso` short-
            %% circuits on the keep-alive check so the response-side
            %% `has_token` only fires when the client opted in.
            case
                has_token(ReqConn, ~"keep-alive") andalso
                    not has_token(ReqConn, Close) andalso
                    not has_token(RespConn, Close)
            of
                true -> keep_alive;
                false -> close
            end;
        {1, 1} ->
            %% `orelse` short-circuits on ReqClose = true so the
            %% response-side `has_token` only fires when the client
            %% didn't already say `close`.
            case has_token(ReqConn, Close) orelse has_token(RespConn, Close) of
                true -> close;
                false -> keep_alive
            end
    end.

%% Returns the request's `Connection` header value, lowercased. Reads from
%% `cached_decisions` when present (parser populates it once per request)
%% and falls back to a per-call lowercase for manually-built request maps.
-spec req_connection_lower(roadrunner_req:request()) -> binary().
req_connection_lower(#{cached_decisions := Decisions}) ->
    roadrunner_http1:connection_lower(Decisions);
req_connection_lower(Req) ->
    case roadrunner_req:header_normalized(~"connection", Req) of
        undefined -> ~"";
        V -> roadrunner_bin:ascii_lowercase(V)
    end.

%% Whether response headers have the `close` connection option.
-doc false.
-spec says_close(roadrunner_http:headers()) -> boolean().
says_close(Headers) ->
    has_token(roadrunner_bin:ascii_lowercase(resp_connection_token(Headers)), ~"close").

-spec resp_connection_token(roadrunner_http:headers()) -> binary().
resp_connection_token(Headers) ->
    case header_value(~"connection", Headers) of
        undefined -> ~"";
        V -> V
    end.

%% RFC 9110 §7.6.1: `Connection` is a comma-separated list of tokens, so
%% match `Token` against each comma-split, OWS-trimmed element, not as a
%% substring (`Connection: enclosed` must not match the `close` token).
%% Two fast paths skip the split/trim/persistent_term for the common
%% values: an empty header (the response side is almost always `<<>>`)
%% has no token, and a single-token value equals the token outright
%% (`Connection: close` / `keep-alive`).
-spec has_token(binary(), binary()) -> boolean().
has_token(<<>>, _Token) ->
    false;
has_token(Token, Token) ->
    true;
has_token(Value, Token) ->
    CommaCp = persistent_term:get(?CONN_COMMA_CP_KEY),
    lists:any(
        fun(Part) -> roadrunner_bin:trim_ows(Part) =:= Token end,
        binary:split(Value, CommaCp, [global])
    ).

-spec init_patterns() -> ok.
init_patterns() ->
    persistent_term:put(?CONN_COMMA_CP_KEY, binary:compile_pattern(~",")),
    ok.

-spec header_value(binary(), roadrunner_http:headers()) -> binary() | undefined.
header_value(Name, Headers) ->
    case lists:keyfind(Name, 1, Headers) of
        {_, V} -> V;
        false -> undefined
    end.

-doc false.
-spec send_bad_request(roadrunner_transport:socket()) -> ok | {error, term()}.
send_bad_request(Socket) ->
    send_status(Socket, 400).

%% Send a bare status line (empty body, `Connection: close`) for a request
%% rejected before any handler runs. Like every framework-built final
%% response below, it carries `Date` (RFC 9110 §6.6.1: MUST on 2xx-4xx),
%% through `roadrunner_http1:response/4` with no `Alt-Svc`.
-doc false.
-spec send_status(roadrunner_transport:socket(), roadrunner_http:status()) ->
    ok | {error, term()}.
send_status(Socket, Status) ->
    Resp = roadrunner_http1:response(
        Status,
        [{~"content-length", ~"0"}, {~"connection", ~"close"}],
        ~"",
        undefined
    ),
    roadrunner_transport:send(Socket, Resp, 0).

%% Map an `roadrunner_http1:parse_request/2` error reason to its HTTP
%% status. Size-limit overruns get the RFC-specific codes (414 URI Too
%% Long per RFC 9110 §15.5.15, 431 Request Header Fields Too Large per
%% RFC 6585 §5), a method the server doesn't implement gets 501 (RFC 9110
%% §15.6.2), an expectation it can't meet gets 417 (RFC 9110 §10.1.1), and
%% every other malformed-input reason is a generic 400. HTTP/2 and HTTP/3
%% answer their requests' 501 and 417 from here too.
-doc false.
-spec parse_error_status(atom()) -> roadrunner_http:status().
parse_error_status(request_line_too_long) -> 414;
parse_error_status(not_implemented) -> 501;
parse_error_status(unsupported_transfer_coding) -> 501;
parse_error_status(unsupported_expectation) -> 417;
parse_error_status(header_too_long) -> 431;
parse_error_status(header_block_too_long) -> 431;
parse_error_status(too_many_headers) -> 431;
parse_error_status(_) -> 400.

%% Close gently after a response sent while the client may still be sending
%% its request (RFC 9112 §9.6): closing a socket with unread input makes the
%% kernel send a reset, which can wipe the response from the client before it
%% reads it. So the write side is shut first, telling the client the response
%% is complete, and what still comes is read and dropped until the client
%% closes or `Timeout` ms pass, a bound a client sending on cannot stretch.
%% `0` skips it, for the close to follow at once.
%% A lingering connection holds its process, its socket and what the client
%% keeps sending, so the listener caps how many linger at once (`Budget`,
%% its `max_lingering`): over the cap the close follows at once, and the
%% skip is counted for `roadrunner_listener:info/1`. Refusals are not the
%% only closes that linger (an HTTP/1.1 close at `max_keep_alive_requests`
%% or after a handler's closing response with pipelined bytes in hand,
%% every HTTP/2 GOAWAY, the end of a WebSocket session), but a
%% well-behaved client closes within a round trip, so the cap binds only
%% under a flood of refusals, or when more connections than the cap are
%% closing at once, as when many WebSocket sessions end together.
%% What is dropped is collected every `?LINGER_COLLECT_BYTES`: each read
%% hands the process a fresh binary, and a client that sends as fast as it
%% can would otherwise pile up garbage until the process next collects,
%% hundreds of kilobytes per lingering connection.
%% The listener owns the budget's table, and a connection can outlive it
%% (`roadrunner_listener:stop/1` does not wait for its connections): with
%% the table gone there is no cap left to count against, and the
%% connection lingers all the same.
-doc false.
-spec linger(roadrunner_transport:socket(), non_neg_integer(), linger_budget()) -> ok.
linger(_Socket, 0, _Budget) ->
    ok;
linger(Socket, Timeout, {Table, Skipped, Max}) ->
    %% The connection's row is what counts it, so one killed while it
    %% lingers, which skips the `after` below, leaves a row for a dead
    %% process, and the listener's slot reaper drops it
    %% (`prune_lingering/1`).
    case count_lingering(Table) of
        Lingering when is_integer(Lingering), Lingering > Max ->
            ok = uncount_lingering(Table),
            atomics:add(Skipped, 1, 1);
        _ ->
            try
                linger_read(Socket, Timeout)
            after
                ok = uncount_lingering(Table)
            end
    end.

%% Count the calling connection as lingering, and return how many linger
%% now: `undefined` once the listener and its table are gone.
-spec count_lingering(ets:table()) -> non_neg_integer() | undefined.
count_lingering(Table) ->
    try ets:insert(Table, {self()}) of
        true -> ets:info(Table, size)
    catch
        error:badarg -> undefined
    end.

-spec uncount_lingering(ets:table()) -> ok.
uncount_lingering(Table) ->
    try ets:delete(Table, self()) of
        true -> ok
    catch
        error:badarg -> ok
    end.

%% A new budget of `Max` connections lingering at once, none lingering yet.
%% Its table is owned by the caller, the listener.
-doc false.
-spec new_linger_budget(pos_integer()) -> linger_budget().
new_linger_budget(Max) ->
    Table = ets:new(roadrunner_lingering, [
        set, public, {write_concurrency, true}, {decentralized_counters, false}
    ]),
    {Table, atomics:new(1, []), Max}.

%% How many connections linger now, and how many closes skipped their
%% linger over the cap so far.
-doc false.
-spec linger_counts(linger_budget()) -> {non_neg_integer(), non_neg_integer()}.
linger_counts({Table, Skipped, _Max}) ->
    {ets:info(Table, size), atomics:get(Skipped, 1)}.

%% Drop the rows of connections that died lingering without their exit
%% path (killed), so the cap does not shrink by one for each of them.
-doc false.
-spec prune_lingering(linger_budget()) -> ok.
prune_lingering({Table, _Skipped, _Max}) ->
    ets:foldl(
        fun({Pid}, ok) ->
            case is_process_alive(Pid) of
                true ->
                    ok;
                false ->
                    true = ets:delete(Table, Pid),
                    ok
            end
        end,
        ok,
        Table
    ).

-spec linger_read(roadrunner_transport:socket(), pos_integer()) -> ok.
linger_read(Socket, Timeout) ->
    _ = roadrunner_transport:shutdown(Socket, write),
    %% The reads below are passive: a socket armed with `{active, N}`
    %% would fail them at once and close with input still unread.
    _ =
        case erase(?ACTIVE_PDKEY) of
            N when is_integer(N) -> roadrunner_transport:setopts(Socket, [{active, false}]);
            _Passive -> ok
        end,
    linger_until(Socket, erlang:monotonic_time(millisecond) + Timeout, 0).

-spec linger_until(roadrunner_transport:socket(), integer(), non_neg_integer()) -> ok.
linger_until(Socket, Deadline, Dropped) ->
    case Deadline - erlang:monotonic_time(millisecond) of
        Left when Left > 0 ->
            case roadrunner_transport:recv(Socket, 0, Left) of
                {ok, Data} ->
                    linger_until(Socket, Deadline, collect_dropped(Dropped + byte_size(Data)));
                {error, _} ->
                    ok
            end;
        _ ->
            ok
    end.

%% The bytes dropped since the last collection, collecting once they reach
%% `?LINGER_COLLECT_BYTES`.
-spec collect_dropped(non_neg_integer()) -> non_neg_integer().
collect_dropped(Dropped) when Dropped >= ?LINGER_COLLECT_BYTES ->
    true = erlang:garbage_collect(),
    0;
collect_dropped(Dropped) ->
    Dropped.

-spec send_payload_too_large(roadrunner_transport:socket()) -> ok | {error, term()}.
send_payload_too_large(Socket) ->
    Resp = roadrunner_http1:response(
        413,
        [{~"content-length", ~"0"}, {~"connection", ~"close"}],
        ~"",
        undefined
    ),
    roadrunner_transport:send(Socket, Resp, 0).

%% A `429` (over the per-peer rate) or `503` (shed at the in-flight
%% ceiling) that tells the client when to come back, then closes.
-spec send_retry_later(roadrunner_transport:socket(), 429 | 503, pos_integer()) ->
    ok | {error, term()}.
send_retry_later(Socket, Status, RetryAfterSecs) ->
    Resp = roadrunner_http1:response(
        Status,
        [
            {~"content-length", ~"0"},
            {~"connection", ~"close"},
            {~"retry-after", integer_to_binary(RetryAfterSecs)}
        ],
        ~"",
        undefined
    ),
    roadrunner_transport:send(Socket, Resp, 0).

-doc false.
-spec send_not_found(roadrunner_transport:socket()) -> ok | {error, term()}.
send_not_found(Socket) ->
    Resp = roadrunner_http1:response(
        404,
        [{~"content-length", ~"0"}, {~"connection", ~"close"}],
        ~"",
        undefined
    ),
    roadrunner_transport:send(Socket, Resp, 0).

-doc false.
-spec send_method_not_allowed(roadrunner_transport:socket(), [binary()]) -> ok | {error, term()}.
send_method_not_allowed(Socket, Allowed) ->
    Resp = roadrunner_http1:response(
        405,
        [
            {~"allow", iolist_to_binary(lists:join(~", ", Allowed))},
            {~"content-length", ~"0"},
            {~"connection", ~"close"}
        ],
        ~"",
        undefined
    ),
    roadrunner_transport:send(Socket, Resp, 0).

-doc false.
-spec send_request_timeout(roadrunner_transport:socket()) -> ok | {error, term()}.
send_request_timeout(Socket) ->
    Resp = roadrunner_http1:response(
        408,
        [{~"content-length", ~"0"}, {~"connection", ~"close"}],
        ~"",
        undefined
    ),
    roadrunner_transport:send(Socket, Resp, 0).

-doc false.
-spec send_internal_error(roadrunner_transport:socket()) -> ok | {error, term()}.
send_internal_error(Socket) ->
    Resp = roadrunner_http1:response(
        500,
        [{~"content-length", ~"0"}, {~"connection", ~"close"}],
        ~"",
        undefined
    ),
    roadrunner_transport:send(Socket, Resp, 0).
