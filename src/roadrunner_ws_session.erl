-module(roadrunner_ws_session).
-moduledoc false.

%% Per-connection WebSocket session — runs the frame loop in the
%% connection's own process (a hand-rolled loop, never a gen_statem,
%% mirroring `roadrunner_conn_loop_http2` / `roadrunner_quic_connection`)
%% after the conn's `{websocket, Mod, State}` dispatch.
%%
%% `start/7` answers the upgrade (handshake check, handler check, 101) and
%% hands back `{upgrade, Run}`; the conn calls `Run(Finish)` and the
%% session takes over the process, on the socket the conn already owns:
%% no second process, no ownership transfer, no monitor. When the session
%% ends — peer close frame, recv error, frame parse error, handler-driven
%% `{close, _}` or a handler crash — it calls `Finish()`, the conn's own
%% close path (`roadrunner_conn_loop:ws_finish/3`), which fires
%% `request_stop` and `listener_conn_close`, releases the listener slot
%% and exits. The whole session runs under one `try` (`guarded/2`), so a
%% crash, in a handler callback or in the session's handling of what one
%% returned, still takes that path and the slot is released at once.
%% What a `try` cannot catch (an exit signal from a linked process, a
%% `max_heap_size` kill, `exit(Pid, kill)`) ends the connection process
%% itself; its listener slot is then released by the listener's slot
%% reconciliation.
%%
%% Phases (plain functions, not gen_statem states):
%% - `serve/2` — set the process up for the session (label, GC
%%   settings, state), then `begin_session/1` runs the optional handler
%%   `init/1`. A drain (or stray) that arrived first stays queued and is
%%   handled by `recv_loop` afterwards.
%% - `recv_loop/1` — parse/dispatch frames as they arrive; the socket is
%%   in active-once mode so bytes arrive as messages and the process is
%%   back in its `receive` between frames.
%%
%% ## Active-mode reads
%%
%% The loop uses active-once reads (`roadrunner_transport:setopts(_,
%% [{active, once}])`): `arm_and_recv/2` arms then receives, so between
%% frames the process is idle in `receive` and an `erlang:hibernate/3`
%% continuation can take effect. Without active mode we'd be blocked
%% inside `roadrunner_transport:recv/3` and hibernation would be a no-op.
%% With the `active` option set to `N` (TLS sessions default to 16), the
%% session instead arms `{active, N}` once and re-arms only when the
%% transport reports the socket passive (`arm_active/1`): that saves a
%% socket call per message, and on TLS every re-arm is a synchronous call
%% into the ssl connection process.
%%
%% ## Outbound coalescing
%%
%% Replies are not written as they're dispatched: every outbound frame
%% (handler replies, auto-pongs, closes) is encoded onto `#data.out`
%% and the whole accumulation goes out in ONE `send` when the session
%% parks (`arm_and_recv/2`) or exits with a close. A drain pass over a
%% delivery carrying many frames — a pipelined client, or active-once
%% coalescing under load — thus pays one write instead of one per
%% reply, and the peer receives the batch as one segment. A single
%% frame per delivery (the idle-session common case) flushes
%% immediately after its dispatch, so per-message latency is unchanged.
%%
%% ## Session hibernation
%%
%% Two complementary ways for an idle session's heap to drop to ~1KB
%% until the next inbound event wakes it — for an idle WebSocket
%% session this is the difference between holding ~5–8KB of process
%% memory indefinitely vs. ~1KB:
%%
%% - **Handler opt-in, per event.** The `roadrunner_ws_handler`
%%   callback supports an optional 4-tuple return shape:
%%   `{reply, OutFrames, NewState, Opts}` and `{ok, NewState, Opts}`,
%%   where `Opts` is a list that may contain `hibernate`. When
%%   present, the process hibernates after this event is fully
%%   processed — for handlers that know "this session just went
%%   quiet" at the moment they return. 3-tuple returns
%%   (`{reply, OutFrames, NewState}`, `{ok, NewState}`,
%%   `{close, NewState}`) stay valid — the 4-tuple is purely additive.
%% - **Idle timeout, per listener.** The `ws.hibernate_after` opt
%%   hibernates any session after that many milliseconds of
%%   `recv_loop` silence — no handler code, and a busy session never
%%   pays because the next frame arrives before the timer. Off
%%   (`infinity`) by default.
%%
%% ## Optional handler callbacks
%%
%% `terminate/2` runs once from `exit_clean/2`, the funnel every orderly
%% end goes through, with the reason the session ended.
%%
%% `init/1` runs once as the session begins (`begin_session/1`),
%% **before** the first inbound frame; the handler can push priming
%% frames or refuse the session by returning `{close, _}`. `handle_info/2`
%% receives any non-transport info message (a pubsub broadcast a handler
%% subscribed to in `init/1`, an exit signal from a linked worker, etc.)
%% and returns the same shape as `handle_frame/2`. Both are
%% `-optional_callbacks` — handlers that don't export them get the
%% old behavior (no init action, stray info dropped silently). Whether
%% each is exported is cached in `#data` at session start so the BIF
%% check doesn't run on every event.
%%
%% Events: `ws_upgrade` fires once the handler is validated, just
%% before the 101 is written; its
%% span then rides along on the `ws_frame_in` / `ws_frame_out` /
%% `ws_frame_rejected` events the session fires for every frame.

-export([start/7]).
-export([serve/2]).

-export_type([run/0, finish/0]).
-export([recv_loop/1, resume/1]).
-export([unmask_slice/3]).

%% What the session calls when it ends: the connection's close path,
%% which never returns.
-type finish() :: fun(() -> no_return()).

%% The session `start/7` hands back, run with the connection's `finish()`.
-type run() :: fun((finish()) -> no_return()).

-type ws_context() :: {
    atom(), roadrunner_event_handler:peer(), binary() | undefined
}.

%% Cached results of `erlang:function_exported/3` for the optional
%% callbacks. Computed once in `init/1` and read on every event so the BIF
%% call doesn't run on the hot path (handle_info can fire per pubsub
%% message; caching turns a ~50ns BIF into a record read). They live in
%% their own record, held in one `#data{}` field, so the per-frame
%% `Data#data{...}` updates don't copy them.
-record(callbacks, {
    init :: boolean(),
    handle_info :: boolean(),
    handle_drain :: boolean(),
    handle_control :: boolean(),
    terminate :: boolean()
}).

%% Idle timeout (the `idle_timeout` upgrade / listener opt). When set, a
%% timer fires every interval and the session closes if the socket's
%% received-byte count (`roadrunner_transport:recv_count/1`) did not move
%% since the last fire (`recv`): nothing runs per frame. `timer` is the
%% armed timer's reference, `undefined` with no timeout, so the
%% `recv_loop/1` clause matching it never fires. Its own record, like
%% `#callbacks{}`, keeps the per-frame `#data{}` copies small.
-record(idle, {
    timeout :: pos_integer() | infinity,
    timer :: reference() | undefined,
    recv = 0 :: non_neg_integer()
}).

-record(data, {
    socket :: roadrunner_transport:socket(),
    buffer :: binary(),
    mod :: module(),
    mod_state :: term(),
    %% The event handler's WebSocket span, from `ws_upgrade`.
    span :: roadrunner_event_handler:span(),
    callbacks :: #callbacks{},
    %% permessage-deflate (RFC 7692) state. `pmd_params = undefined`
    %% means the extension was NOT negotiated; the session bypasses
    %% all compression machinery on the hot path.
    pmd_params :: roadrunner_ws:permessage_deflate_params() | undefined,
    inflate_z :: zlib:zstream() | undefined,
    deflate_z :: zlib:zstream() | undefined,
    %% In-progress message reassembly state. WebSocket data messages
    %% (text / binary) MAY span multiple fragments at the wire level
    %% (RFC 6455 §5.4). The session reassembles them before dispatch
    %% so the user handler always sees a complete message. Control
    %% frames may interleave between data fragments and don't disturb
    %% this state.
    %%
    %% `msg_acc = undefined` means no fragmented message is in
    %% progress. While in progress, the iodata accumulates fragment
    %% payloads (still compressed when `msg_compressed` is true);
    %% `msg_opcode` is the leading frame's opcode (text | binary)
    %% used to dispatch the complete message.
    msg_acc :: undefined | iodata(),
    msg_opcode :: undefined | text | binary,
    msg_compressed :: boolean(),
    %% Inbound size caps (from listener `proto_opts`, set once in
    %% `init/1`). `max_frame_size` bounds a single frame's declared
    %% payload — enforced in `process_buffer/2` against the peeked
    %% header before the body is buffered. `max_message_size` bounds a
    %% reassembled message via `msg_size`, the running charged size of
    %% the fragments (each charged at least `?WS_FRAGMENT_OVERHEAD` so
    %% empty/tiny fragments can't grow `msg_acc` unbounded); under
    %% permessage-deflate it also caps the decompressed size
    %% (`finalize_message/3`). Over either cap closes with 1009.
    max_frame_size :: non_neg_integer(),
    max_message_size :: non_neg_integer(),
    %% Idle hibernation timeout (from the listener's `ws.hibernate_after`
    %% opt, set once in `init/1`). `infinity` (the default) makes the
    %% recv_loop's `after` clause dead by the receive's own semantics —
    %% the timer never arms, so the default costs nothing per message.
    hibernate_after :: pos_integer() | infinity,
    idle :: #idle{},
    msg_size = 0 :: non_neg_integer(),
    %% Trailing UTF-8 bytes carried over from a previous fragment that
    %% form the start of a multi-byte sequence whose continuation
    %% bytes haven't arrived yet. RFC 6455 §8.1 + §5.4 require that
    %% text-message UTF-8 be validated **incrementally** (close 1007
    %% as soon as an invalid sequence is detected, not just at
    %% end-of-message). At most 3 bytes — the longest valid prefix of
    %% an incomplete UTF-8 sequence is 3 bytes (4-byte sequences are
    %% the maximum). Reset to `<<>>` between messages.
    %% NOT used for compressed messages — the compressed wire bytes
    %% aren't UTF-8 until inflated; validation runs on the inflated
    %% binary at FIN time.
    utf8_pending = <<>> :: binary(),
    %% Count of payload bytes already validated for the in-progress
    %% frame at the wire level. Lets the session sneak-peek the
    %% buffer between TCP chunks of a text frame and validate ONLY
    %% the new bytes — Autobahn 6.4.3/6.4.4 fail-fast cases where the
    %% invalid UTF-8 sequence arrives mid-frame across multiple TCP
    %% packets. Reset on every complete frame parse.
    frame_validated = 0 :: non_neg_integer(),
    %% The cumulative UNMASKED bytes of the in-progress frame —
    %% accumulated by `early_validate_text/3` as a side-effect of the
    %% byte-level UTF-8 check it runs. When this buffer's size reaches
    %% the frame's total payload length we hand it directly to
    %% `roadrunner_ws:parse_frame/2` (via the `pre_unmasked` opt)
    %% instead of letting it re-unmask the masked bytes — which on
    %% 1 KB+ text frames was 40% of own time per fprof. Reset
    %% alongside `frame_validated`.
    unmasked_buf = <<>> :: binary(),
    %% What the frame begun in `buffer` still lacks, once its header is read
    %% and within the caps, else 0. Until then what comes is only added to
    %% the buffer (`frame_piece/2`), whose match would make the next append
    %% copy it all: a large frame would cost its size once per read.
    frame_left = 0 :: non_neg_integer(),
    %% The mask key of that frame when it is text checked as it arrives.
    frame_mask = undefined :: undefined | binary(),
    %% Encoded outbound frames queued during the current buffer-drain
    %% pass, written in ONE send by `flush_out/1` before every park and
    %% before a close-frame exit. Order is dispatch order. Always empty
    %% while the session is idle in `recv_loop/1`.
    out = [] :: iodata(),
    %% How the socket is read: `once` re-arms after every message, `N`
    %% arms `{active, N}` and re-arms on the transport's passive message
    %% (the `active` option, `arm_active/1`).
    active :: once | 1..32767,
    %% The adaptive inet `buffer` (`arm_and_recv/2`): the size set now, the
    %% size the session falls back to and the cap it grows to, in one field
    %% so the record every message updates stays small. `undefined` when
    %% the buffer is fixed (an explicit `ws.recv_buffer`, a TLS socket, or
    %% a session reading with `{active, N}`). While it is grown, the small
    %% messages in a row since are counted in the process dictionary
    %% (`?BUF_SMALL_RUN`, `arm_after_message/3`), so a message rewrites no
    %% record for the count.
    buf :: {Cur :: pos_integer(), Base :: pos_integer(), Max :: pos_integer()} | undefined,
    %% The heap floor (`raise_heap_floor/1`): the `min_heap_size` kept
    %% between events, the size the session started at, the cap, and the
    %% least heap an event must have needed to raise it (`ws.heap_floor`'s
    %% `max` and `min`).
    %% `undefined` when the floor is off or its cap is no higher than
    %% the session's own `min_heap_size`. The events left
    %% before it is learned again are counted in the process dictionary
    %% (`?HEAP_FLOOR_LEFT`), so an event that leaves the floor as it was
    %% does not rewrite this record.
    heap_floor ::
        {
            Floor :: pos_integer(),
            Base :: pos_integer(),
            Cap :: pos_integer(),
            Min :: non_neg_integer()
        }
        | undefined,
    %% The connection's close path, called by `guarded/2` once the
    %% session has ended.
    finish :: finish()
}).

%% Per-message DEFLATE trailer (RFC 7692 §7.2.1). Sender strips it
%% from the deflate output; receiver appends it before inflating to
%% terminate the deflate block.
-define(PMD_TAIL, <<0, 0, 16#FF, 16#FF>>).

%% Per-fragment charge (bytes) added to the running message size on top
%% of the payload. Each accumulated fragment costs ~32 bytes of cons
%% cells in `msg_acc` regardless of its payload, so without a floor a
%% flood of empty/tiny continuation frames would grow the heap while
%% the payload-byte total stayed under `max_message_size`. Charging at
%% least this much per fragment keeps real reassembly memory bounded by
%% the cap (this is ~2x the actual cons-cell cost, a safe over-estimate).
-define(WS_FRAGMENT_OVERHEAD, 64).
%% Events between relearning the heap floor (`raise_heap_floor/1`), and
%% the process dictionary key that counts them down.
-define(HEAP_FLOOR_RELEARN, 16).
%% Small messages in a row after which a grown adaptive buffer goes back to
%% its base (`arm_after_message/3`).
-define(BUF_SHRINK_AFTER, 16).
-define(BUF_SMALL_RUN, '$roadrunner_ws_buf_small_run').
-define(HEAP_FLOOR_LEFT, '$roadrunner_ws_heap_floor_left').

-type past() :: binary() | fun(() -> {ok, binary()} | rejected).

-doc """
Answer a WebSocket upgrade and hand back the session to run. Checks the
handshake and the handler, applies `ws.recv_buffer`, fires
`ws_upgrade` and writes the 101, then returns `{upgrade, Run}`: the
caller (the connection process) calls `Run(Finish)` when it is ready,
and the session runs its frame loop **in the caller's process**, on the
socket the caller owns, until the session ends and calls `Finish()`,
the caller's own close path, which never returns.

Returns `rejected` when the handshake check fails (426 for a
`Sec-WebSocket-Version` other than 13, 400 otherwise) or the handler
module cannot serve a session (not loadable, or no `handle_frame/2`:
500), all sent before any 101 and carrying `connection: close`, so the
caller just runs its normal close path.

`Past` is any bytes the conn already read past the upgrade request (a
client that pipelines its first frame in the handshake segment). They seed
the session buffer so the first frame isn't lost. Or a fun that returns them
as `{ok, Bytes}`, called once nothing refuses the upgrade, or `rejected` when
the request has no end to start from, that answer already sent.
""".
-spec start(
    roadrunner_transport:socket(),
    roadrunner_req:request(),
    module(),
    term(),
    roadrunner_ws_handler:upgrade_opts(),
    past(),
    roadrunner_conn:proto_opts()
) -> {upgrade, run()} | rejected.
start(Socket, Req, Mod, State, Opts, Past, ListenerOpts) ->
    #{ws_compress := Compress} = ProtoOpts = session_opts(Opts, ListenerOpts),
    Headers = roadrunner_req:headers(Req),
    case roadrunner_ws:handshake_response(Headers, maps:get(headers, Opts, []), Compress) of
        {ok, Status, RespHeaders, _, Negotiated} ->
            UpgradeResp = roadrunner_http1:response(Status, RespHeaders, ~""),
            upgrade(Socket, Req, Mod, State, UpgradeResp, Negotiated, Past, ProtoOpts);
        {error, unsupported_websocket_version} ->
            _ = send_upgrade_required(Socket),
            rejected;
        {error, _} ->
            _ = roadrunner_conn:send_bad_request(Socket),
            rejected
    end.

%% The listener's `ws_*` settings with the upgrade's own options laid over
%% them (`t:roadrunner_ws_handler:upgrade_opts/0`); `headers` goes to the
%% handshake. An unknown option is a handler bug and crashes here.
-spec session_opts(roadrunner_ws_handler:upgrade_opts(), roadrunner_conn:proto_opts()) ->
    roadrunner_conn:proto_opts().
session_opts(Opts, ListenerOpts) when map_size(Opts) =:= 0 ->
    ListenerOpts;
session_opts(Opts, ListenerOpts) ->
    maps:fold(fun session_opt/3, ListenerOpts, Opts).

-spec session_opt(atom(), term(), roadrunner_conn:proto_opts()) -> roadrunner_conn:proto_opts().
session_opt(headers, _Headers, Opts) ->
    Opts;
session_opt(compress, V, Opts) ->
    Opts#{ws_compress := roadrunner_ws:compress_config(V)};
session_opt(idle_timeout, V, Opts) ->
    Opts#{ws_idle_timeout := V};
session_opt(max_frame_size, V, Opts) ->
    Opts#{ws_max_frame_size := V};
session_opt(max_message_size, V, Opts) ->
    Opts#{ws_max_message_size := V};
session_opt(recv_buffer, V, Opts) ->
    Opts#{ws_buffer := V};
session_opt(active, V, Opts) ->
    Opts#{ws_active := V};
session_opt(hibernate_after, V, Opts) ->
    Opts#{ws_hibernate_after := V};
session_opt(heap_floor, false, Opts) ->
    Opts#{ws_heap_floor_max := 0};
session_opt(heap_floor, #{} = Floor, #{ws_heap_floor_min := Min, ws_heap_floor_max := Cap} = Opts) ->
    %% Keys the upgrade leaves out keep the listener's.
    Opts#{
        ws_heap_floor_min := maps:get(min, Floor, Min),
        ws_heap_floor_max := maps:get(max, Floor, Cap)
    };
session_opt(Flag, V, #{handler_spawn_opts := Spawn} = Opts) when
    Flag =:= fullsweep_after; Flag =:= min_heap_size; Flag =:= max_heap_size
->
    Opts#{handler_spawn_opts := lists:keystore(Flag, 1, Spawn, {Flag, V})}.

%% RFC 6455 §4.4: a handshake asking for a version the server doesn't
%% speak gets an error status and a `Sec-WebSocket-Version` listing the
%% versions it does. A 426 MUST carry `Upgrade` (RFC 9110 §15.5.22), and
%% a sender of `Upgrade` MUST list the `upgrade` connection option
%% (RFC 9110 §7.8).
-spec send_upgrade_required(roadrunner_transport:socket()) -> ok | {error, term()}.
send_upgrade_required(Socket) ->
    Resp = roadrunner_http1:response(
        426,
        [
            {~"upgrade", ~"websocket"},
            {~"sec-websocket-version", ~"13"},
            {~"content-length", ~"0"},
            {~"connection", ~"upgrade, close"}
        ],
        ~"",
        undefined
    ),
    roadrunner_transport:send(Socket, Resp).

-spec upgrade(
    roadrunner_transport:socket(),
    roadrunner_req:request(),
    module(),
    term(),
    iodata(),
    roadrunner_ws:negotiated(),
    past(),
    roadrunner_conn:proto_opts()
) -> {upgrade, run()} | rejected.
upgrade(Socket, Req, Mod, State, UpgradeResp, Negotiated, Past, ProtoOpts) ->
    %% The handler is checked **before** the 101 goes out, so a module
    %% that cannot serve a session is answered 500 with no upgrade on the
    %% wire.
    case
        code:ensure_loaded(Mod) =:= {module, Mod} andalso
            erlang:function_exported(Mod, handle_frame, 2) andalso
            past_request(Past)
    of
        {ok, Buffered} ->
            ok = apply_ws_buffer(Socket, ProtoOpts),
            {ListenerName, Peer, RequestId} = ws_context(Req),
            Span = roadrunner_event:ws_upgrade(ListenerName, Peer, RequestId, Mod),
            _ = roadrunner_event:response_send(
                roadrunner_transport:send(Socket, UpgradeResp), websocket_upgrade_response
            ),
            Args = {Socket, Mod, State, {ListenerName, Span}, Negotiated, Buffered, ProtoOpts},
            {upgrade, fun(Finish) -> serve(Finish, Args) end};
        rejected ->
            rejected;
        false ->
            _ = roadrunner_conn:send_internal_error(Socket),
            rejected
    end.

-spec past_request(past()) -> {ok, binary()} | rejected.
past_request(Past) when is_function(Past, 0) -> Past();
past_request(Buffered) -> {ok, Buffered}.

%% Apply the `ws.recv_buffer` listener opt before the 101 goes out,
%% while the conn still owns the socket: a fixed size for the session's
%% lifetime, or adaptive (the default). `undefined` keeps the socket's
%% buffer. A setopts failure means the socket already died; the session
%% discovers that on its first receive, so the result is ignored rather
%% than special-cased.
-spec apply_ws_buffer(roadrunner_transport:socket(), roadrunner_conn:proto_opts()) -> ok.
apply_ws_buffer(_Socket, #{ws_buffer := undefined}) ->
    ok;
apply_ws_buffer(Socket, #{ws_buffer := {adaptive, Base, Max}, ws_active := Active}) ->
    _ =
        case {read_mode(Active, Socket), Socket} of
            {once, {ssl, _}} ->
                %% A TLS socket keeps reading with `recv_buffer`
                %% (`adaptive_buf/3`).
                ok;
            {once, _} ->
                %% Drops the socket from the buffer it read the upgrade
                %% with (`idle_recv_buffer`, or larger after a large body)
                %% to the session's base, once per upgrade;
                %% `arm_and_recv/2` grows it from there for a large frame.
                roadrunner_transport:setopts(Socket, [{buffer, Base}]);
            {_N, {ssl, _}} ->
                %% A TLS socket already reads with `recv_buffer`.
                ok;
            {_N, _Plain} ->
                %% `{active, N}` cannot resize per message, so a plain
                %% socket reads with `recv_buffer`, as it did before it
                %% started at `idle_recv_buffer`.
                roadrunner_transport:setopts(Socket, [{buffer, Max}])
        end,
    ok;
apply_ws_buffer(Socket, #{ws_buffer := Buffer}) ->
    _ = roadrunner_transport:setopts(Socket, [{buffer, Buffer}]),
    ok.

%% The adaptive buffer's base and cap for a session: only an `once`
%% session on plain TCP adapts, since it re-arms per message and so can
%% resize in the same call, and only below a listener `recv_buffer` larger
%% than the base. A TLS socket keeps reading with `recv_buffer`: its
%% records are up to 16 KB, so a smaller buffer would split them. Anything
%% else keeps the buffer it has.
-spec adaptive_buf(
    pos_integer() | {adaptive, pos_integer(), pos_integer()} | undefined,
    once | 1..32767,
    roadrunner_transport:socket()
) ->
    {pos_integer(), pos_integer(), pos_integer()} | undefined.
adaptive_buf({adaptive, Base, Max}, once, {Transport, _}) when Max > Base, Transport =/= ssl ->
    {Base, Base, Max};
adaptive_buf(_WsBuffer, _Mode, _Socket) ->
    undefined.

%% Run the session in the calling process until it ends, then call
%% `Finish()`. The process takes the session's label and its garbage
%% collection settings (the listener's `handler_spawn` options with the
%% upgrade's own `fullsweep_after`, `min_heap_size` and `max_heap_size`
%% laid over them), so a session behaves as it would in a process of its
%% own. The handler module is loaded and valid (`upgrade/8` checked it),
%% which `erlang:function_exported/3` below relies on. Exported for the
%% session tests, which run it in a process of their own with a `Finish`
%% that just exits.
-doc false.
-spec serve(finish(), {
    roadrunner_transport:socket(),
    module(),
    term(),
    {atom(), roadrunner_event_handler:span()},
    roadrunner_ws:negotiated(),
    binary(),
    roadrunner_conn:proto_opts()
}) -> no_return().
serve(
    Finish,
    {Socket, Mod, State, {ListenerName, Span}, Negotiated, Buffered, ProtoOpts}
) ->
    proc_lib:set_label({?MODULE, ListenerName}),
    #{
        handler_spawn_opts := SpawnOpts,
        ws_max_frame_size := MaxFrame,
        ws_max_message_size := MaxMsg,
        ws_hibernate_after := HibernateAfter,
        ws_idle_timeout := IdleTimeout,
        ws_active := Active,
        ws_buffer := WsBuffer
    } = ProtoOpts,
    ok = apply_gc_settings(SpawnOpts),
    HeapFloor = heap_floor(ProtoOpts),
    Mode = read_mode(Active, Socket),
    Buf = adaptive_buf(WsBuffer, Mode, Socket),
    {PmdParams, InflateZ, DeflateZ} = init_pmd(Negotiated),
    Data = #data{
        socket = Socket,
        buffer = Buffered,
        mod = Mod,
        mod_state = State,
        span = Span,
        callbacks = #callbacks{
            init = erlang:function_exported(Mod, init, 1),
            handle_info = erlang:function_exported(Mod, handle_info, 2),
            handle_drain = erlang:function_exported(Mod, handle_drain, 2),
            handle_control = erlang:function_exported(Mod, handle_control, 2),
            terminate = erlang:function_exported(Mod, terminate, 2)
        },
        pmd_params = PmdParams,
        inflate_z = InflateZ,
        deflate_z = DeflateZ,
        max_frame_size = MaxFrame,
        max_message_size = MaxMsg,
        hibernate_after = HibernateAfter,
        idle = #idle{timeout = IdleTimeout},
        active = Mode,
        buf = Buf,
        heap_floor = HeapFloor,
        msg_acc = undefined,
        msg_opcode = undefined,
        msg_compressed = false,
        msg_size = 0,
        utf8_pending = <<>>,
        frame_validated = 0,
        unmasked_buf = <<>>,
        out = [],
        finish = Finish
    },
    guarded(fun() -> start_session(Data) end, Data).

%% Arm the idle timer and the socket, then begin; a socket that is already
%% gone ends the session there (`finished`).
-spec start_session(#data{}) -> finished.
start_session(Data) ->
    maybe
        #data{} ?= Idle = arm_idle(Data),
        #data{} ?= Armed = arm_active(Idle),
        begin_session(Armed)
    end.

%% Run `Body` (the session, or the rest of it after a hibernate) under one
%% `try`, then hand over to the connection's close path (`Finish`), which
%% never returns. The session runs in the connection process, so anything
%% that raises while it runs, in a handler callback or in the session's
%% handling of what the callback returned (a malformed return, an invalid
%% close code, a failed encode), is caught here and ends the session the
%% way a clean close does: the socket is closed and the listener slot
%% released at once, as when the session had a process of its own and
%% the connection saw it die. `Finish` runs outside the `try`, since its
%% own `exit(normal)` is how the connection ends. Hibernating discards
%% the stack, `try` included, so the session resumes through `resume/1`,
%% which guards again.
-spec guarded(fun(() -> finished), #data{}) -> no_return().
guarded(Body, #data{finish = Finish} = Data) ->
    try Body() of
        finished -> ok
    catch
        Class:Reason:Stack -> ok = session_crashed(Class, Reason, Stack, Data)
    end,
    Finish().

%% Hibernate continuation: back into `recv_loop/1`, guarded.
-doc false.
-spec resume(#data{}) -> no_return().
resume(Data) ->
    guarded(fun() -> recv_loop(Data) end, Data).

%% Apply the session's garbage collection settings to the running
%% process: `process_flag/2` takes the same keys a spawn would.
-spec apply_gc_settings([proc_lib:start_spawn_option()]) -> ok.
apply_gc_settings(SpawnOpts) ->
    _ = [
        process_flag(Flag, Value)
     || {Flag, Value} <- SpawnOpts,
        Flag =:= fullsweep_after orelse Flag =:= min_heap_size orelse Flag =:= max_heap_size
    ],
    ok.

%% Set up the inflate / deflate contexts when permessage-deflate was
%% negotiated. Inflate uses the client's max-window-bits (server's
%% inflate decompresses what the client deflated). Deflate uses the
%% server's max-window-bits. RFC 7692 §7.2.1 specifies raw DEFLATE
%% (no zlib header), so windowBits is negative in zlib's convention.
-spec init_pmd(roadrunner_ws:negotiated()) ->
    {undefined, undefined, undefined}
    | {roadrunner_ws:permessage_deflate_params(), zlib:zstream(), zlib:zstream()}.
init_pmd(none) ->
    {undefined, undefined, undefined};
init_pmd({permessage_deflate, Params, _ResponseValue}) ->
    #{
        client_max_window_bits := ClientWB,
        server_max_window_bits := ServerWB,
        mem_level := MemLevel
    } = Params,
    InflateZ = zlib:open(),
    ok = zlib:inflateInit(InflateZ, -ClientWB),
    DeflateZ = zlib:open(),
    ok = zlib:deflateInit(DeflateZ, default, deflated, -ServerWB, MemLevel, default),
    {Params, InflateZ, DeflateZ}.

%% The optional handler `init/1` runs once, before any frame. A drain or
%% stray message that arrived first stays queued for `recv_loop/1`.
-spec begin_session(#data{}) -> finished.
begin_session(#data{callbacks = #callbacks{init = true}, mod = Mod, mod_state = State} = Data) ->
    apply_handler_result(Mod:init(State), Data, false, fun enter_frame_loop/2, normal);
begin_session(Data) ->
    enter_frame_loop(Data, false).

%% The `active` option for this session's socket. Unset, plain TCP reads
%% with `once`: a re-arm there is a cheap port call, the gap between arms
%% lets several frames gather into one delivery, and a socket that stays
%% armed is polled with a later wake-up (measured slower per message).
%% TLS reads with `{active, 16}`, as HTTP/2 does: there each re-arm is a
%% synchronous call into the ssl connection process.
-spec read_mode(once | 1..32767 | undefined, roadrunner_transport:socket()) ->
    once | 1..32767.
read_mode(undefined, {ssl, _}) -> 16;
read_mode(undefined, _Socket) -> once;
read_mode(Active, _Socket) -> Active.

%% Arm the socket for `N` reads when the session reads with
%% `{active, N}`: it then stays armed until the transport reports it
%% passive (`recv_loop/1`), so no message pays a re-arm. An `once`
%% session is armed per message by `arm_and_recv/2` instead.
-spec arm_active(#data{}) -> #data{} | finished.
arm_active(#data{active = once} = Data) ->
    Data;
arm_active(#data{socket = Socket, active = N} = Data) ->
    case roadrunner_transport:setopts(Socket, [{active, N}]) of
        ok -> Data;
        {error, Reason} -> exit_clean({error, Reason}, Data)
    end.

%% Arm the idle timer from the socket's received-byte count now.
-spec arm_idle(#data{}) -> #data{} | finished.
arm_idle(#data{idle = #idle{timeout = infinity}} = Data) ->
    Data;
arm_idle(#data{socket = Socket} = Data) ->
    case roadrunner_transport:recv_count(Socket) of
        {ok, Count} -> rearm_idle(Count, Data);
        {error, Reason} -> exit_clean({error, Reason}, Data)
    end.

-spec rearm_idle(non_neg_integer(), #data{}) -> #data{}.
rearm_idle(Count, #data{idle = #idle{timeout = Timeout} = Idle} = Data) ->
    Data#data{
        idle = Idle#idle{recv = Count, timer = erlang:start_timer(Timeout, self(), ws_idle)}
    }.

%% The idle timer fired: close with 1001 if the client sent nothing since
%% the last fire, else wait another interval.
-spec idle_check(#data{}) -> finished.
idle_check(#data{socket = Socket, idle = #idle{recv = Last}} = Data) ->
    case roadrunner_transport:recv_count(Socket) of
        {ok, Last} -> flush_and_exit(timeout, queue_frame(Data, close, <<1001:16>>));
        {ok, Count} -> recv_loop(rearm_idle(Count, Data));
        {error, Reason} -> exit_clean({error, Reason}, Data)
    end.

%% Enter the frame loop. A client that pipelined its first frame in the
%% same segment as the upgrade handshake had those bytes seeded into the
%% buffer at init — process them before arming; otherwise arm and wait.
%% `Hibernate` carries a handler `init/1` hibernate opt to the first park.
-spec enter_frame_loop(#data{}, boolean()) -> finished.
enter_frame_loop(#data{buffer = <<>>} = Data, Hibernate) ->
    arm_and_recv(Data, Hibernate);
enter_frame_loop(Data, Hibernate) ->
    process_buffer(Data, Hibernate).

%% Inbound frame loop. `arm_and_recv/2` arms the socket active-once before
%% each receive, so between frames the process is idle here and a
%% hibernate continuation can take effect. `{system,_,_}` / `'$gen_call'`
%% / `'$gen_cast'` are handled via `roadrunner_loop_sys` (preserving the
%% OTP sys protocol) BEFORE the `Other -> handle_info_msg` catch-all, so a
%% system message never leaks to the handler's `handle_info/2`. Only a
%% data message consumes the active-once; sys / cast / info do not, so
%% those clauses loop without re-arming. A message of another socket, one
%% the handler opened, goes to `handle_info/2` like any other.
-spec recv_loop(#data{}) -> finished.
recv_loop(
    #data{
        socket = Socket, hibernate_after = HibernateAfter, idle = #idle{timer = IdleTimer}
    } = Data
) ->
    {DataTag, ClosedTag, ErrorTag} = roadrunner_transport:messages(Socket),
    Sock = roadrunner_transport:message_socket(Socket),
    PassiveTag = roadrunner_transport:passive_message(Socket),
    receive
        {system, From, Req} ->
            roadrunner_loop_sys:handle_system(Req, From, Data, fun recv_loop/1);
        {'$gen_call', From, _Request} ->
            ok = roadrunner_loop_sys:gen_call_unsupported(From),
            recv_loop(Data);
        {'$gen_cast', _Request} ->
            recv_loop(Data);
        {DataTag, Sock, Bytes} ->
            process_input(Data, Bytes);
        {ClosedTag, Sock} ->
            exit_clean({error, closed}, Data);
        {ErrorTag, Sock, Reason} ->
            exit_clean({error, Reason}, Data);
        {PassiveTag, Sock} ->
            %% The session used up its `{active, N}` reads (`arm_active/1`).
            case arm_active(Data) of
                #data{} = Armed -> recv_loop(Armed);
                finished -> finished
            end;
        {timeout, IdleTimer, ws_idle} ->
            idle_check(Data);
        {roadrunner_drain, Deadline} ->
            %% Drain broadcast — dispatch to optional handle_drain/2 and
            %% drop. Drain messages never reach handle_info/2 so handlers
            %% don't have to pattern-match on a framework-internal shape.
            handle_drain_msg(Deadline, Data, false);
        Other ->
            %% Forward to handler's optional handle_info/2 if exported,
            %% otherwise drop. Mirrors handle_frame's reply / hibernate /
            %% close return shapes.
            handle_info_msg(Other, Data, false)
    after HibernateAfter ->
        %% `ws.hibernate_after` idle window elapsed — park until the next
        %% message. The socket stays armed active-once, so an inbound
        %% frame (or a forwarded drain, or a handler info message) wakes
        %% the continuation straight back into this receive. With the
        %% default `infinity` this clause never fires. The heap floor
        %% drops first, or the session would wake at it.
        erlang:hibernate(?MODULE, resume, [reset_heap_floor(Data)])
    end.

%% Run the handler's optional `terminate/2` with why the session ended
%% and release the permessage-deflate zlib contexts, then return
%% `finished` to `guarded/2`, which hands over to the connection's close
%% path. All normal termination paths funnel through here; a crash goes
%% through `session_crashed/4` instead (no `terminate/2`, as before).
%% Releasing the zlib contexts here frees their working buffers now, not
%% when the process exits.
-spec exit_clean(roadrunner_ws_handler:terminate_reason(), #data{}) -> finished.
exit_clean(Reason, #data{inflate_z = InflateZ, deflate_z = DeflateZ} = Data) ->
    ok = terminate(Reason, Data),
    close_zlib(InflateZ),
    close_zlib(DeflateZ),
    finished.

%% Something raised while the session ran (`guarded/2`). An exit with
%% `normal`, `shutdown` or `{shutdown, _}` (a handler ending its session on
%% purpose, or `sys:terminate/2`) is not logged, as such an exit was quiet
%% when the session had a process of its own; anything else is logged like
%% an HTTP handler crash.
-spec session_crashed(error | exit | throw, term(), list(), #data{}) -> ok.
session_crashed(Class, Reason, Stack, #data{mod = Mod, inflate_z = InflateZ, deflate_z = DeflateZ}) ->
    ok = log_crash(Class, Reason, Stack, Mod),
    close_zlib(InflateZ),
    close_zlib(DeflateZ).

-spec log_crash(error | exit | throw, term(), list(), module()) -> ok.
log_crash(exit, normal, _Stack, _Mod) ->
    ok;
log_crash(exit, shutdown, _Stack, _Mod) ->
    ok;
log_crash(exit, {shutdown, _}, _Stack, _Mod) ->
    ok;
log_crash(Class, Reason, Stack, Mod) ->
    logger:error(#{
        msg => "roadrunner websocket session crashed",
        handler => Mod,
        class => Class,
        reason => Reason,
        stacktrace => Stack
    }).

-spec terminate(roadrunner_ws_handler:terminate_reason(), #data{}) -> ok.
terminate(Reason, #data{callbacks = #callbacks{terminate = true}, mod = Mod, mod_state = State}) ->
    _ = Mod:terminate(Reason, State),
    ok;
terminate(_Reason, #data{callbacks = #callbacks{terminate = false}}) ->
    ok.

-spec close_zlib(zlib:zstream() | undefined) -> ok.
close_zlib(undefined) -> ok;
close_zlib(Z) -> zlib:close(Z).

%% --- frame dispatch ---

%% Drain every complete frame out of the buffer in a single pass,
%% accumulating any handler-requested `hibernate` opt. When the buffer
%% doesn't hold a full frame, re-arm the socket (hibernating first if a
%% handler asked) and wait for more bytes.
%%
%% The empty-buffer head skips the peek machinery outright: after the
%% common one-frame-per-delivery dispatch the loop re-enters here with
%% nothing buffered, and the general clause would build the parse opts
%% and run the full header peek on zero bytes just to conclude
%% `{more, _}` — a second whole peek chain per frame. A partially
%% validated frame always has its bytes in the buffer, so an empty
%% buffer implies clean per-frame state and re-arming directly is
%% behavior-identical.
%%
%% With no message in progress, a complete data frame at the head of
%% the buffer takes `dispatch_whole_frame/6`: one match, one unmask and
%% validation pass, and one `#data{}` update per frame. The general
%% path (`process_partial/2`) builds the peek header, validates
%% incrementally and updates the record at each step, which allocated
%% enough per small frame to force a garbage collection on most of them.
-spec process_buffer(#data{}, boolean()) -> finished.
process_buffer(#data{buffer = <<>>} = Data, HibernateAcc) ->
    arm_and_recv(Data, HibernateAcc);
process_buffer(#data{buffer = Buf, msg_acc = undefined, frame_validated = 0} = Data, HibernateAcc) ->
    case whole_frame(Buf, Data) of
        {Opcode, Compressed, Payload, Rest} ->
            dispatch_whole_frame(Opcode, Compressed, Payload, Rest, Data, HibernateAcc);
        partial ->
            process_partial(Data, HibernateAcc)
    end;
process_buffer(Data, HibernateAcc) ->
    process_partial(Data, HibernateAcc).

%% Bytes just delivered by the socket. With nothing buffered and no
%% message in progress they are tried as a whole frame straight away, so
%% the common one-frame delivery never stores them in `#data.buffer`.
-spec process_input(#data{}, binary()) -> finished.
process_input(#data{buffer = <<>>, msg_acc = undefined, frame_validated = 0} = Data, Bytes) ->
    case whole_frame(Bytes, Data) of
        {Opcode, Compressed, Payload, Rest} ->
            dispatch_whole_frame(Opcode, Compressed, Payload, Rest, Data, false);
        partial ->
            process_partial(Data#data{buffer = Bytes}, false)
    end;
process_input(#data{frame_left = Left} = Data, Bytes) when Left > byte_size(Bytes) ->
    frame_piece(Data, Bytes);
process_input(#data{buffer = Buf} = Data, Bytes) ->
    process_buffer(Data#data{buffer = roadrunner_bin:append(Buf, Bytes), frame_left = 0}, false).

%% More of the frame begun, though not the end of it. Text is checked as it
%% comes, so invalid UTF-8 closes at once (RFC 6455 §8.1).
-spec frame_piece(#data{}, binary()) -> finished.
frame_piece(#data{buffer = Buf, frame_left = Left, frame_mask = MaskKey} = Data0, Bytes) ->
    Data = Data0#data{
        buffer = roadrunner_bin:append(Buf, Bytes), frame_left = Left - byte_size(Bytes)
    },
    case MaskKey of
        undefined ->
            arm_rest(Data);
        _ ->
            case validate_text_piece(Bytes, MaskKey, Data) of
                {ok, Data1} -> arm_rest(Data1);
                invalid_utf8 -> close_with(close_invalid_payload(), reset_msg(Data))
            end
    end.

%% Wait for the rest of a frame whose header is read, `Buf` holding what
%% came of it.
-spec await_rest(#data{}, binary(), map(), boolean()) -> finished.
await_rest(Data, Buf, #{payload_offset := Off, total_payload_len := Len} = Header, Hibernate) ->
    MaskKey =
        case Header of
            #{opcode := text, rsv1 := false, mask_key := Key} -> Key;
            #{} -> undefined
        end,
    arm_and_recv(
        Data#data{frame_left = Off + Len - byte_size(Buf), frame_mask = MaskKey}, Hibernate
    ).

%% `arm_and_recv/2` without a look at the buffer: the socket's was sized for
%% the frame when its header was read.
-spec arm_rest(#data{}) -> finished.
arm_rest(#data{active = N} = Data) when is_integer(N) ->
    flush_and_wait(Data, false);
arm_rest(Data) ->
    arm_once([{active, once}], Data, false).

%% A whole data frame at the head of `Buf` (`roadrunner_ws:match_data_frame/2`,
%% compressed only once permessage-deflate is negotiated) within both
%% size caps, with its payload unmasked and, for uncompressed text, valid
%% UTF-8. Anything else is `partial`, so the general path handles it
%% exactly as before: an oversize frame closes with 1009 (a compressed
%% frame is charged against `max_message_size` as a single fragment, the
%% same as there), and invalid UTF-8 closes with 1007 after the events
%% that path fires for it.
-spec whole_frame(binary(), #data{}) ->
    {text | binary, boolean(), binary(), binary()} | partial.
whole_frame(Buf, #data{pmd_params = Pmd, max_message_size = MaxMsg} = Data) ->
    case roadrunner_ws:match_data_frame(Buf, Pmd =/= undefined) of
        {Opcode, Compressed, MaskKey, Masked, Rest} ->
            Size = byte_size(Masked),
            case frame_within_cap(Size, Data) andalso charged_size(Compressed, Size) =< MaxMsg of
                true ->
                    valid_whole(
                        Opcode, Compressed, roadrunner_ws:unmask_words(Masked, MaskKey), Rest
                    );
                false ->
                    partial
            end;
        partial ->
            partial
    end.

-spec valid_whole(text | binary, boolean(), binary(), binary()) ->
    {text | binary, boolean(), binary(), binary()} | partial.
valid_whole(text, false, Payload, Rest) ->
    case is_valid_utf8(Payload) of
        true -> {text, false, Payload, Rest};
        false -> partial
    end;
valid_whole(Opcode, Compressed, Payload, Rest) ->
    {Opcode, Compressed, Payload, Rest}.

-spec charged_size(boolean(), non_neg_integer()) -> non_neg_integer().
charged_size(false, Size) -> Size;
charged_size(true, Size) -> max(Size, ?WS_FRAGMENT_OVERHEAD).

%% Hand a whole frame (`whole_frame/2`: unmasked, uncompressed text
%% already valid UTF-8) to the handler, inflating and validating a
%% compressed one first. No message is in progress (`msg_acc = undefined`,
%% `frame_validated = 0`), so the per-message fields already hold their
%% reset values and are left untouched. `ws_frame_in` reports the wire
%% size, as on the general path.
-spec dispatch_whole_frame(text | binary, boolean(), binary(), binary(), #data{}, boolean()) ->
    finished.
dispatch_whole_frame(Opcode, false, Payload, Rest, Data, Hibernate) ->
    ok = roadrunner_event:ws_frame_in(Data#data.span, Opcode, byte_size(Payload)),
    dispatch_message(Opcode, Payload, Rest, Data, Hibernate);
dispatch_whole_frame(Opcode, true, Compressed, Rest, Data, Hibernate) ->
    ok = roadrunner_event:ws_frame_in(Data#data.span, Opcode, byte_size(Compressed)),
    case complete_message(Opcode, true, Compressed, Data) of
        {ok, Payload} -> dispatch_message(Opcode, Payload, Rest, Data, Hibernate);
        finished -> finished
    end.

%% Hand a complete message to the handler. When the reply is the only
%% output and nothing else is buffered, it goes out directly instead of
%% through `#data.out`.
-spec dispatch_message(text | binary, binary(), binary(), #data{}, boolean()) -> finished.
dispatch_message(Opcode, Payload, Rest, Data, Hibernate) ->
    #data{socket = Socket, span = Span, mod = Mod, mod_state = State, out = Out} = Data,
    Frame = #{fin => true, rsv1 => false, opcode => Opcode, payload => Payload},
    case Mod:handle_frame(Frame, State) of
        {reply, [_ | _] = OutFrames, NewState} when Rest =:= <<>>, Out =:= [] ->
            _ = roadrunner_transport:send(Socket, encode_frames(Data, Span, OutFrames)),
            arm_after_message(
                byte_size(Payload), Data#data{buffer = <<>>, mod_state = NewState}, Hibernate
            );
        {reply, OutFrames, NewState} ->
            %% More frames buffered (a pipelining client) or output
            %% already queued: queue the reply in the same update that
            %% advances the buffer, and keep draining.
            process_buffer(queue_reply(Data, Rest, OutFrames, NewState), Hibernate);
        {ok, NewState} when Rest =:= <<>> ->
            %% Same single update as above, without a reply.
            arm_after_message(
                byte_size(Payload), Data#data{buffer = <<>>, mod_state = NewState}, Hibernate
            );
        {ok, NewState} ->
            process_buffer(Data#data{buffer = Rest, mod_state = NewState}, Hibernate);
        Result ->
            apply_handler_result(
                Result, Data#data{buffer = Rest}, Hibernate, fun process_buffer/2, normal
            )
    end.

-spec process_partial(#data{}, boolean()) -> finished.
process_partial(#data{buffer = Buf, pmd_params = Pmd} = Data, HibernateAcc) ->
    Opts =
        case Pmd of
            undefined -> #{};
            _ -> #{allow_rsv1 => true}
        end,
    case early_validate_text(Data, Buf, Opts) of
        {frame, #{total_payload_len := TotalLen} = Header, Data1} ->
            case frame_within_cap(TotalLen, Data1) of
                false ->
                    %% Declared frame payload exceeds `max_frame_size`.
                    %% The header is in hand but the body isn't buffered
                    %% yet — close now (RFC 6455 §7.4 code 1009) instead
                    %% of letting the `{more, _}` re-arm keep reading.
                    close_oversize(max_frame_size, TotalLen, Data1);
                true ->
                    process_parsed_frame(Data1, Buf, Header, HibernateAcc)
            end;
        {more, Data1} ->
            arm_and_recv(Data1, HibernateAcc);
        {error, _} ->
            %% RFC 6455 §5.5.1 / §7.4.1: a header-level framing violation
            %% (bad opcode, RSV, unmasked client frame, fragmented or
            %% oversize control, or a 64-bit length with the high bit set)
            %% the header peek already rejected — send a 1002 Close rather
            %% than dropping the TCP connection silently.
            close_with(close_protocol_error(), Data);
        invalid_utf8 ->
            close_with(close_invalid_payload(), reset_msg(Data))
    end.

-spec process_parsed_frame(#data{}, binary(), map(), boolean()) -> finished.
process_parsed_frame(Data1, Buf, Header, HibernateAcc) ->
    %% `Header` was decoded by the peek in `early_validate_text/3`;
    %% `parse_frame_known` reuses it (no second decode) and only needs to
    %% confirm the body is fully buffered. Header-level protocol errors
    %% were already surfaced upstream, so there's no `{error, _}` here.
    case roadrunner_ws:parse_frame_known(Buf, Header, pre_unmasked(Data1, Header)) of
        {ok, #{opcode := Opcode} = Frame, NewBuffer} ->
            ok = roadrunner_event:ws_frame_in(
                Data1#data.span, Opcode, payload_size(Frame)
            ),
            %% Frame parsed. Carry `frame_validated` into handle_frame
            %% so accumulate_fragment can skip redundant per-fragment
            %% UTF-8 validation. The reset happens AFTER fragment-level
            %% dispatch (in `reset_msg/1`), so the next frame's
            %% wire-level cursor starts from zero.
            handle_frame(
                Frame,
                Data1#data{buffer = NewBuffer},
                HibernateAcc
            );
        {more, _} ->
            await_rest(Data1, Buf, Header, HibernateAcc)
    end.

%% Hand the cached unmasked payload to `parse_frame_known` when (and only
%% when) `early_validate_text/3` has unmasked the entire payload as a
%% side-effect of UTF-8 validation. Keeps the parse from redundantly
%% unmasking the same bytes a second time — saved ~40% of own time on the
%% WS text hot path.
-spec pre_unmasked(#data{}, map()) -> binary() | undefined.
pre_unmasked(#data{unmasked_buf = Buf}, #{total_payload_len := TotalLen}) when
    byte_size(Buf) =:= TotalLen, TotalLen > 0
->
    Buf;
pre_unmasked(_Data, _Header) ->
    undefined.

%% Per-frame size cap. The peeked header reveals the frame's declared
%% payload length before the body is buffered, so an oversized frame is
%% rejected on the header alone (≤14 bytes seen) rather than after the
%% `{more, _}` re-arm reads the whole payload. Only reached once the peek
%% has a full header, so the length is always known here.
-spec frame_within_cap(non_neg_integer(), #data{}) -> boolean().
frame_within_cap(TotalLen, #data{max_frame_size = Max}) ->
    TotalLen =< Max.

%% Sneak-peek a partially-buffered frame and validate any NEW
%% text-payload bytes that have arrived since the last process_buffer
%% pass. This is the fail-fast path for Autobahn 6.4.3/6.4.4 cases —
%% invalid UTF-8 spread across multiple TCP chunks of a SINGLE frame
%% gets caught before the frame even completes.
%%
%% Skipped when the in-progress frame isn't a fresh text data frame
%% (binary, control, continuation, or compressed all bypass — they
%% have their own validation paths or no encoding constraint).
%% Returns the decoded peek header so the caller hands it straight to
%% `roadrunner_ws:parse_frame_known/3` (no second header decode):
%% - `{frame, Header, Data}` — full header peeked (text payload bytes
%%   so far validated + unmasked into `Data`'s `unmasked_buf`);
%% - `{more, Data}` — header not fully buffered yet, re-arm for the rest;
%% - `{error, Reason}` — a header-level protocol violation the peek
%%   already rejects (bad opcode/RSV/length, unmasked, oversized or
%%   fragmented control), surfaced here so we don't re-decode to find it;
%% - `invalid_utf8` — a text payload byte broke UTF-8 (close 1007).
-spec early_validate_text(#data{}, binary(), roadrunner_ws:parse_opts()) ->
    {frame, map(), #data{}} | {more, #data{}} | {error, term()} | invalid_utf8.
early_validate_text(Data, Buf, Opts) ->
    case roadrunner_ws:peek_frame_header(Buf, Opts) of
        {ok,
            #{
                opcode := text,
                rsv1 := false,
                mask_key := MaskKey,
                payload_offset := Off,
                total_payload_len := TotalLen
            } = Header,
            Available} ->
            #data{frame_validated = AlreadyValidated} = Data,
            ToValidate = min(Available, TotalLen) - AlreadyValidated,
            case ToValidate > 0 of
                false ->
                    {frame, Header, Data};
                true ->
                    Slice = binary:part(Buf, Off + AlreadyValidated, ToValidate),
                    case validate_text_piece(Slice, MaskKey, Data) of
                        {ok, Data1} -> {frame, Header, Data1};
                        invalid_utf8 -> invalid_utf8
                    end
            end;
        {ok, Header, _Available} ->
            %% Header is peekable but the in-progress frame isn't a
            %% fresh uncompressed text frame (binary / control /
            %% continuation / compressed). No incremental UTF-8
            %% validation applies; hand the decoded header straight on so
            %% the parse reuses it and the size cap still sees the length.
            {frame, Header, Data};
        {more, undefined} ->
            %% Header isn't fully buffered yet — re-arm for the rest.
            {more, Data};
        {error, _} = Err ->
            Err
    end.

%% Check the next bytes of a text frame's payload, still masked, and keep
%% them unmasked.
-spec validate_text_piece(binary(), binary(), #data{}) -> {ok, #data{}} | invalid_utf8.
validate_text_piece(Piece, MaskKey, Data) ->
    #data{frame_validated = Validated, utf8_pending = Pending, unmasked_buf = UnmaskedBuf} = Data,
    Unmasked = unmask_slice(Piece, MaskKey, Validated),
    case validate_incremental(text, false, Pending, Unmasked) of
        {ok, NewPending} ->
            {ok, Data#data{
                utf8_pending = NewPending,
                frame_validated = Validated + byte_size(Piece),
                unmasked_buf = roadrunner_bin:append(UnmaskedBuf, Unmasked)
            }};
        invalid_utf8 ->
            invalid_utf8
    end.

%% Unmask `Slice` where its first byte sits at `Offset` into the
%% logical payload (so the mask-key cycle is right). RFC 6455 §5.3
%% mask: payload[i] = masked[i] XOR maskKey[i mod 4].
-doc false.
-spec unmask_slice(binary(), binary(), non_neg_integer()) -> binary().
unmask_slice(Slice, <<MaskKey:32>>, Offset) ->
    %% Rotate the 32-bit mask so its byte at the slice's logical
    %% start lines up with bit position 0 — same trick as cowlib's
    %% `cow_ws:unmask/3`. After rotation the slice unmasks exactly like a
    %% whole payload, through `roadrunner_ws:unmask_words/2`.
    Left = (Offset rem 4) * 8,
    Right = 32 - Left,
    Rotated = (MaskKey bsl Left) + (MaskKey bsr Right),
    %% After bsl by Left bits the value can exceed 32 bits — mask
    %% back to 32 bits so the bxor in the loop preserves the byte
    %% alignment invariant.
    Rotated32 = Rotated band 16#FFFFFFFF,
    roadrunner_ws:unmask_words(Slice, Rotated32).

%% Re-arm the active-once socket and receive the next message, hibernating
%% first when a handler opted in (`Hibernate`). The hibernate continuation
%% re-enters `recv_loop/1` on the next message; the socket is armed before
%% parking so that message wakes it. Exits cleanly if the socket is dead
%% (a peer-closed socket mid-frame is a normal end-of-session event, not a
%% crash). Mirrors the conn-loop `arm_and_recv` + `recv_more_hib` pattern.
-spec arm_and_recv(#data{}, boolean()) -> finished.
arm_and_recv(#data{active = N} = Data, Hibernate) when is_integer(N) ->
    %% Read with `{active, N}`: the socket stays armed until the
    %% transport reports it passive (`arm_active/1`), so there is nothing
    %% to re-arm per message.
    flush_and_wait(Data, Hibernate);
arm_and_recv(#data{buffer = <<>>} = Data, Hibernate) ->
    arm_once([{active, once}], Data, Hibernate);
arm_and_recv(#data{buf = undefined} = Data, Hibernate) ->
    arm_once([{active, once}], Data, Hibernate);
arm_and_recv(#data{buf = {Max, _Base, Max}} = Data, Hibernate) ->
    %% Already at its cap.
    arm_once([{active, once}], Data, Hibernate);
arm_and_recv(#data{buffer = Buffered, buf = {Cur, Base, Max}} = Data, Hibernate) ->
    %% A frame is partly buffered: grow the buffer so the rest of it,
    %% and the frames like it that follow, arrive in one read.
    case frame_wire_size(Buffered) of
        Size when Size > Cur ->
            Want = min(round_up(Size), Max),
            arm_once(
                [{active, once}, {buffer, Want}], Data#data{buf = {Want, Base, Max}}, Hibernate
            );
        _Size ->
            arm_once([{active, once}], Data, Hibernate)
    end.

%% Re-arm after dispatching a whole message of `Size` bytes that arrived
%% with nothing else buffered. A buffer the session grew for large frames
%% goes back to its base after `?BUF_SHRINK_AFTER` messages smaller than
%% the base in a row, so a connection that sent one upload does not keep
%% the large buffer, while one mixing large and small messages does not
%% resize around every small one. Only a grown buffer counts.
-spec arm_after_message(non_neg_integer(), #data{}, boolean()) -> finished.
arm_after_message(Size, #data{buf = {Cur, Base, Max}} = Data, Hibernate) when Cur > Base ->
    case {Size < Base, get(?BUF_SMALL_RUN)} of
        {true, Run} when Run =:= ?BUF_SHRINK_AFTER - 1 ->
            _ = erase(?BUF_SMALL_RUN),
            arm_once(
                [{active, once}, {buffer, Base}], Data#data{buf = {Base, Base, Max}}, Hibernate
            );
        {true, undefined} ->
            _ = put(?BUF_SMALL_RUN, 1),
            arm_and_recv(Data, Hibernate);
        {true, Run} ->
            _ = put(?BUF_SMALL_RUN, Run + 1),
            arm_and_recv(Data, Hibernate);
        {false, undefined} ->
            arm_and_recv(Data, Hibernate);
        {false, _Run} ->
            %% A large message breaks the run of small ones.
            _ = erase(?BUF_SMALL_RUN),
            arm_and_recv(Data, Hibernate)
    end;
arm_after_message(_Size, Data, Hibernate) ->
    arm_and_recv(Data, Hibernate).

-spec arm_once([gen_tcp:option()], #data{}, boolean()) -> finished.
arm_once(Opts, #data{socket = Socket} = Data0, Hibernate) ->
    %% Everything queued during the drain pass that led here goes out
    %% in one write before the park — see `flush_out/1`.
    Data = flush_out(Data0),
    case roadrunner_transport:setopts(Socket, Opts) of
        ok -> wait(Data, Hibernate);
        {error, Reason} -> exit_clean({error, Reason}, Data)
    end.

%% The wire size of the client frame starting `Buf` (RFC 6455 §5.2: a
%% client frame is always masked, so the 4-byte key is counted), or 0
%% while its length is not buffered yet.
-spec frame_wire_size(binary()) -> non_neg_integer().
frame_wire_size(<<_:9, Len:7, _/binary>>) when Len < 126 -> 6 + Len;
frame_wire_size(<<_:9, 126:7, Len:16, _/binary>>) -> 8 + Len;
frame_wire_size(<<_:9, 127:7, Len:64, _/binary>>) -> 14 + Len;
frame_wire_size(_Buf) -> 0.

-spec round_up(non_neg_integer()) -> non_neg_integer().
round_up(Size) -> (Size + 4095) band (bnot 4095).

%% Flush and wait WITHOUT re-arming, after a message that did not come
%% from the socket (`handle_info/2`, `handle_drain/2`, a dropped stray).
%% Only an inbound data message uses up the active-once, and the session
%% only reaches `recv_loop/1` with the socket armed, so it is still armed
%% here; a second `setopts` would be a wasted driver call on every
%% server push.
-spec flush_and_wait(#data{}, boolean()) -> finished.
flush_and_wait(Data, Hibernate) ->
    wait(flush_out(Data), Hibernate).

%% Back to `recv_loop/1`, hibernating first when a handler asked, with the
%% heap floor dropped so the session wakes at its base.
-spec wait(#data{}, boolean()) -> finished.
wait(Data, true) -> erlang:hibernate(?MODULE, resume, [reset_heap_floor(Data)]);
wait(Data, false) -> recv_loop(Data).

%% Under full sweeps a session's heap starts each event small and grows
%% over several collections to what the event needs, so a handler that
%% turns a message from another process into a sizeable push (a rendered
%% diff, encoded) collects several times per push. After each
%% `handle_info/2` that needed at least `heap_floor`'s `min`, the session
%% keeps that heap as its floor (`min_heap_size`, up to its `max`), so
%% the next push starts at that size. Only `handle_info/2` teaches it:
%% inbound frames, which a session answers in a couple of microseconds,
%% run no floor code at all. An idle session collects nothing, so it holds
%% the heap its last event left either way. Every `?HEAP_FLOOR_RELEARN`
%% messages while raised, and before the session hibernates, the floor
%% drops back to the size the session started at, so one whose pushes got
%% smaller gives the heap back.
-spec heap_floor(roadrunner_conn:proto_opts()) ->
    {pos_integer(), pos_integer(), pos_integer(), non_neg_integer()} | undefined.
heap_floor(#{ws_heap_floor_min := Min, ws_heap_floor_max := Cap}) ->
    %% After `apply_gc_settings/1`: the session's own `min_heap_size`, as
    %% the emulator rounded it, or the emulator's default.
    {min_heap_size, Base} = erlang:process_info(self(), min_heap_size),
    case Cap > Base of
        true ->
            {Base, Base, Cap, Min};
        false ->
            undefined
    end;
heap_floor(#{}) ->
    undefined.

%% Rewrites the record only when the floor changes, and counts toward
%% relearning only while the floor is raised: at the base, a message pays
%% one heap read and nothing else.
-spec raise_heap_floor(#data{}) -> #data{}.
raise_heap_floor(#data{heap_floor = undefined} = Data) ->
    Data;
raise_heap_floor(#data{heap_floor = {Base, Base, Cap, _Min}} = Data) ->
    raise_heap_floor(Base, Cap, Data);
raise_heap_floor(#data{heap_floor = {Floor, _Base, Cap, _Min}} = Data) ->
    case get(?HEAP_FLOOR_LEFT) of
        0 ->
            reset_heap_floor(Data);
        Left ->
            _ = put(?HEAP_FLOOR_LEFT, Left - 1),
            raise_heap_floor(Floor, Cap, Data)
    end.

-spec raise_heap_floor(pos_integer(), pos_integer(), #data{}) -> #data{}.
raise_heap_floor(Cap, Cap, Data) ->
    %% At the cap already: nothing to raise, so skip reading the heap.
    Data;
raise_heap_floor(Floor, Cap, #data{heap_floor = {Floor, Base, Cap, Min}} = Data) ->
    {heap_size, Heap} = erlang:process_info(self(), heap_size),
    case min(Heap, Cap) of
        Needed when Needed > Floor, Heap >= Min ->
            _ = erlang:process_flag(min_heap_size, Needed),
            _ =
                case Floor of
                    Base -> put(?HEAP_FLOOR_LEFT, ?HEAP_FLOOR_RELEARN);
                    _ -> ok
                end,
            Data#data{heap_floor = {Needed, Base, Cap, Min}};
        _ ->
            Data
    end.

%% Back to the base; the relearn count starts again when the floor next
%% rises (`raise_heap_floor/3`). Dropping the floor
%% resizes nothing: the heap shrinks only at a collection that finds it
%% mostly empty.
-spec reset_heap_floor(#data{}) -> #data{}.
reset_heap_floor(#data{heap_floor = {Floor, Base, Cap, Min}} = Data) when Floor > Base ->
    _ = erlang:process_flag(min_heap_size, Base),
    Data#data{heap_floor = {Base, Base, Cap, Min}};
reset_heap_floor(Data) ->
    Data.

-spec handle_frame(roadrunner_ws:frame(), #data{}, boolean()) -> finished.
handle_frame(#{opcode := close, payload := P}, Data, _Hibernate) ->
    %% RFC 6455 §5.5.1: when echoing a close, the typical behavior is
    %% to send back the same status code the peer sent. But the peer
    %% may also send a malformed close (invalid status code, bad
    %% UTF-8 reason, 1-byte payload). Per §7.4.1 the server then
    %% MUST close with 1002 (protocol error) instead of echoing.
    Reply = close_reply(P),
    flush_and_exit(remote, queue_frame(Data, close, Reply));
handle_frame(#{opcode := ping, payload := P} = Frame, Data, Hibernate) ->
    %% The pong is the session's (RFC 6455 §5.5.2); the handler only sees
    %% the ping, if it asked to.
    control_frame(Frame, queue_frame(Data, pong, P), Hibernate);
handle_frame(#{opcode := pong} = Frame, Data, Hibernate) ->
    control_frame(Frame, Data, Hibernate);
handle_frame(
    #{fin := true, rsv1 := false, opcode := Op, payload := P} = Frame,
    #data{msg_acc = undefined, utf8_pending = Pending, max_message_size = MaxMsg} = Data,
    Hibernate
) when
    (Op =:= text orelse Op =:= binary), byte_size(P) =< MaxMsg
->
    %% A complete, unfragmented, uncompressed data message delivered in
    %% one frame, with no message already in progress, that missed
    %% `dispatch_whole_frame/6` (it arrived over several reads, is over
    %% 64 KB, or is text that is not valid UTF-8). The parsed `Frame` is
    %% already byte-identical
    %% to what the reassembly path would synthesize, so dispatch it
    %% directly and skip the fragment machinery (classify, the `[P]`
    %% cons, `finalize_message`, and the synthesized map). Wire-level
    %% UTF-8 ran incrementally; FIN only adds "no trailing incomplete
    %% sequence". Oversized (> `max_message_size`), compressed (RSV1) and
    %% mid-fragmentation frames fall through to the reassembly path below.
    case fragment_validate_fin(Op, false, Pending, P, Data) of
        ok ->
            dispatch_data_frame(Frame, reset_msg(Data), Hibernate);
        invalid_utf8 ->
            close_with(close_invalid_payload(), reset_msg(Data))
    end;
handle_frame(Frame, Data, Hibernate) ->
    %% Data frames (text / binary / continuation). Per RFC 6455 §5.4 a
    %% message MAY be fragmented across multiple frames at the wire
    %% level; the session reassembles them and dispatches the COMPLETE
    %% message to the user handler. Per RFC 7692, the first fragment
    %% of a compressed message has RSV1=1 — we track that flag for the
    %% whole message so the FIN handler knows to inflate.
    case classify_data_frame(Frame, Data) of
        {message_start, NewData} ->
            accumulate_fragment(Frame, NewData, Hibernate);
        message_continuation ->
            accumulate_fragment(Frame, Data, Hibernate);
        protocol_error ->
            %% Continuation arrived without a non-FIN start frame, OR
            %% a new data frame arrived mid-message. RFC 6455 §5.4
            %% says close with code 1002.
            close_with(close_protocol_error(), Data)
    end.

%% RFC 6455 §5.4 fragmentation rules:
%%   - Data message starts with text/binary, FIN=0 (multi-fragment) or
%%     FIN=1 (single-fragment).
%%   - Continuation frames carry on the message; FIN=1 closes it.
%%   - Once a non-FIN message has started, NO new text/binary may
%%     arrive until FIN; only continuations are valid mid-message.
-spec classify_data_frame(roadrunner_ws:frame(), #data{}) ->
    {message_start, #data{}} | message_continuation | protocol_error.
classify_data_frame(#{opcode := continuation}, #data{msg_acc = undefined}) ->
    protocol_error;
classify_data_frame(#{opcode := continuation}, _Data) ->
    message_continuation;
classify_data_frame(#{opcode := Op}, #data{msg_acc = Acc}) when
    Acc =/= undefined, (Op =:= text orelse Op =:= binary)
->
    protocol_error;
classify_data_frame(#{rsv1 := Rsv1, opcode := Op}, Data) when Op =:= text orelse Op =:= binary ->
    {message_start, Data#data{msg_opcode = Op, msg_compressed = Rsv1}}.

-spec accumulate_fragment(roadrunner_ws:frame(), #data{}, boolean()) -> finished.
accumulate_fragment(
    #{fin := false, payload := P} = _Frame,
    #data{
        msg_acc = Acc,
        msg_opcode = Op,
        msg_compressed = Compressed,
        msg_size = Size,
        max_message_size = MaxMsg
    } = Data,
    Hibernate
) ->
    NewSize = Size + max(byte_size(P), ?WS_FRAGMENT_OVERHEAD),
    case NewSize > MaxMsg of
        true ->
            %% Charged message size exceeds `max_message_size`. Close
            %% with 1009 instead of buffering more — this stops a
            %% continuation flood that never sets fin=1, including one
            %% built from empty/tiny frames (each charged the per-
            %% fragment overhead so the cap bounds real memory).
            close_oversize(max_message_size, NewSize, Data);
        false ->
            case fragment_validate(Op, Compressed, Data#data.utf8_pending, P, Data) of
                {ok, NewPending} ->
                    NewAcc =
                        case Acc of
                            undefined -> [P];
                            _ -> [Acc, P]
                        end,
                    process_buffer(
                        Data#data{
                            msg_acc = NewAcc,
                            msg_size = NewSize,
                            utf8_pending = NewPending,
                            %% Reset wire-level cursor + unmasked-buffer so
                            %% the NEXT frame's bytes are validated and
                            %% accumulated from scratch when they arrive.
                            frame_validated = 0,
                            unmasked_buf = <<>>
                        },
                        Hibernate
                    );
                invalid_utf8 ->
                    %% RFC 6455 §8.1: close 1007 on the first invalid
                    %% UTF-8 byte sequence — don't wait for FIN.
                    close_with(close_invalid_payload(), reset_msg(Data))
            end
    end;
accumulate_fragment(
    #{fin := true, payload := P} = _Frame,
    #data{msg_size = Size, max_message_size = MaxMsg} = Data,
    _Hibernate
) when Size + max(byte_size(P), ?WS_FRAGMENT_OVERHEAD) > MaxMsg ->
    %% The final fragment pushes the charged message size over
    %% `max_message_size` — close with 1009. (For compressed messages
    %% this bounds the wire-level accumulated payload.)
    close_oversize(max_message_size, Size + max(byte_size(P), ?WS_FRAGMENT_OVERHEAD), Data);
accumulate_fragment(
    #{fin := true, payload := P} = _Frame,
    #data{
        msg_acc = Acc,
        msg_opcode = Op,
        msg_compressed = Compressed,
        utf8_pending = Pending
    } = Data,
    Hibernate
) ->
    case fragment_validate_fin(Op, Compressed, Pending, P, Data) of
        ok ->
            AssembledIolist =
                case Acc of
                    undefined -> [P];
                    _ -> [Acc, P]
                end,
            Reset = reset_msg(Data),
            case complete_message(Op, Compressed, AssembledIolist, Reset) of
                {ok, Payload} ->
                    Synthesized = #{fin => true, rsv1 => false, opcode => Op, payload => Payload},
                    dispatch_data_frame(Synthesized, Reset, Hibernate);
                finished ->
                    finished
            end;
        invalid_utf8 ->
            close_with(close_invalid_payload(), reset_msg(Data))
    end.

%% Assemble a complete message's payload: inflate it when compressed and
%% check the inflated bytes are UTF-8 for text (the wire bytes were
%% deflate, so nothing was validated on the way in). Uncompressed text
%% was already validated incrementally. When the message is unusable it
%% closes the session instead (1009 over `max_message_size` after
%% inflating, 1002 for a corrupt stream, 1007 for bad UTF-8) and returns
%% `finished`.
-spec complete_message(text | binary, boolean(), iodata(), #data{}) -> {ok, binary()} | finished.
complete_message(Op, Compressed, Iolist, Data) ->
    case finalize_message(Data, Iolist, Compressed) of
        {ok, Payload} ->
            case post_finalize_validate(Op, Compressed, Payload) of
                ok -> {ok, Payload};
                invalid_utf8 -> close_with(close_invalid_payload(), Data)
            end;
        {error, {message_too_big, Size}} ->
            close_oversize(max_message_size, Size, Data);
        {error, _} ->
            close_with(close_protocol_error(), Data)
    end.

%% Validate the FIN fragment's bytes against the carried pending
%% prefix. For text messages, the fragment must complete any
%% in-progress sequence — incomplete UTF-8 trailing the message is
%% invalid. Compressed messages defer validation to post_finalize
%% because the wire bytes are deflate, not UTF-8.
-spec validate_fin_fragment(text | binary, boolean(), binary(), binary()) ->
    ok | invalid_utf8.
validate_fin_fragment(binary, _Compressed, _Pending, _Bytes) ->
    ok;
validate_fin_fragment(text, true, _Pending, _Bytes) ->
    ok;
validate_fin_fragment(text, false, Pending, Bytes) ->
    %% `roadrunner_bin:append/2` hands back the bare binary when nothing
    %% is pending, which lets the UTF-8 BIF take its fast binary path
    %% (measured well ahead of a pre-concat copy or an iodata list).
    case unicode:characters_to_binary(roadrunner_bin:append(Pending, Bytes), utf8, utf8) of
        Bin when is_binary(Bin) -> ok;
        %% Trailing bytes that didn't form a complete sequence are
        %% invalid at FIN time per RFC 6455 §8.1.
        {incomplete, _, _} -> invalid_utf8;
        {error, _, _} -> invalid_utf8
    end.

%% Skip fragment-level UTF-8 validation when the wire-level
%% `early_validate_text` already processed every byte of this
%% fragment (or the fragment is empty / non-text where validation is
%% a no-op anyway).
-spec fragment_validate(text | binary, boolean(), binary(), binary(), #data{}) ->
    {ok, binary()} | invalid_utf8.
fragment_validate(_Op, _Compressed, Pending, P, #data{frame_validated = Cursor}) when
    Cursor >= byte_size(P)
->
    {ok, Pending};
fragment_validate(Op, Compressed, Pending, P, _Data) ->
    validate_incremental(Op, Compressed, Pending, P).

%% Same idea for FIN: wire-level already validated, but FIN brings
%% the additional constraint that no incomplete sequence may trail
%% the message.
-spec fragment_validate_fin(text | binary, boolean(), binary(), binary(), #data{}) ->
    ok | invalid_utf8.
fragment_validate_fin(Op, Compressed, Pending, P, #data{frame_validated = Cursor}) when
    Cursor >= byte_size(P)
->
    case {Op, Compressed} of
        {text, false} when Pending =/= <<>> -> invalid_utf8;
        _ -> ok
    end;
fragment_validate_fin(Op, Compressed, Pending, P, _Data) ->
    validate_fin_fragment(Op, Compressed, Pending, P).

%% Compressed messages need their inflated payload validated; their
%% wire bytes are deflate, so per-fragment UTF-8 validation was
%% skipped. Uncompressed messages were validated incrementally and
%% don't need a redundant full-message check. RFC 6455 §8.1: text
%% payloads MUST be valid UTF-8; binary ones have no constraint.
-spec post_finalize_validate(text | binary, boolean(), binary()) ->
    ok | invalid_utf8.
post_finalize_validate(text, true, Payload) ->
    case is_valid_utf8(Payload) of
        true -> ok;
        false -> invalid_utf8
    end;
post_finalize_validate(_Op, _Compressed, _Payload) ->
    ok.

-spec reset_msg(#data{}) -> #data{}.
reset_msg(Data) ->
    Data#data{
        msg_acc = undefined,
        msg_opcode = undefined,
        msg_compressed = false,
        msg_size = 0,
        utf8_pending = <<>>,
        frame_validated = 0,
        unmasked_buf = <<>>
    }.

%% RFC 6455 §8.1 strict UTF-8 validation: validate each text-fragment
%% payload as it arrives rather than waiting for FIN. Carries forward
%% any trailing **incomplete** multi-byte sequence (legitimate — its
%% continuation bytes will arrive in the next fragment) but rejects
%% any **invalid** sequence immediately.
%%
%% Skipped for binary messages (no encoding requirement) and for
%% compressed messages (the wire bytes are deflate-compressed, not
%% UTF-8; the inflated payload is validated at FIN time instead).
-spec validate_incremental(text | binary, boolean(), binary(), binary()) ->
    {ok, NewPending :: binary()} | invalid_utf8.
validate_incremental(binary, _Compressed, _Pending, _Bytes) ->
    {ok, <<>>};
validate_incremental(text, true, _Pending, _Bytes) ->
    {ok, <<>>};
validate_incremental(text, false, Pending, Bytes) ->
    %% Empty `Pending` (the common case) hands the validator the payload
    %% binary as-is — the BIF's fast binary path beats a pre-concat copy
    %% and an iodata list alike.
    case unicode:characters_to_binary(roadrunner_bin:append(Pending, Bytes), utf8, utf8) of
        Bin when is_binary(Bin) ->
            %% Fully-valid (no trailing incomplete sequence).
            {ok, <<>>};
        {incomplete, _Valid, Incomplete} ->
            %% Valid up to a trailing incomplete sequence. Most are
            %% legitimately mid-codepoint, but some byte combos are
            %% already provably-invalid before all continuation bytes
            %% arrive — fail-fast on those per RFC 6455 §8.1.
            case incomplete_is_provably_invalid(Incomplete) of
                true -> invalid_utf8;
                false -> {ok, Incomplete}
            end;
        {error, _Valid, _Rest} ->
            invalid_utf8
    end.

%% Detect UTF-8 byte prefixes that can't extend to any valid codepoint
%% even with more continuation bytes. Catches Autobahn 6.4.x cases —
%% out-of-range codepoints (F4 9X+...), overlongs (E0 0..9F, F0 0..8F),
%% surrogates (ED A0..BF), and 5/6-byte legacy starts (F5..FF).
-spec incomplete_is_provably_invalid(binary()) -> boolean().
incomplete_is_provably_invalid(<<16#F4, B, _/binary>>) when B >= 16#90 -> true;
incomplete_is_provably_invalid(<<16#E0, B, _/binary>>) when B < 16#A0 -> true;
incomplete_is_provably_invalid(<<16#ED, B, _/binary>>) when B >= 16#A0 -> true;
incomplete_is_provably_invalid(<<16#F0, B, _/binary>>) when B < 16#90 -> true;
%% F5..FF as a leading byte is always invalid — no codepoint mapping.
incomplete_is_provably_invalid(<<F, _/binary>>) when F >= 16#F5 -> true;
incomplete_is_provably_invalid(_) -> false.

%% Returns either a plain assembled binary (when the message was
%% uncompressed) or the inflated bytes (when RSV1 was set on the
%% start frame).
-spec finalize_message(#data{}, iodata(), boolean()) -> {ok, binary()} | {error, term()}.
finalize_message(_Data, Iolist, false) ->
    {ok, iolist_to_binary(Iolist)};
finalize_message(
    #data{inflate_z = Z, pmd_params = Params, max_message_size = MaxMsg}, Iolist, true
) ->
    %% zlib takes iodata, so the deflate tail rides along without copying
    %% the compressed payload into a new binary first.
    try bounded_inflate(Z, [Iolist, ?PMD_TAIL], MaxMsg) of
        {ok, Inflated} ->
            case Params of
                #{client_no_context_takeover := true} -> ok = zlib:inflateReset(Z);
                #{} -> ok
            end,
            {ok, Inflated};
        {error, _} = Err ->
            %% Over the decompressed cap — the connection is about to be
            %% closed (1009), so the inflate stream isn't reset for reuse.
            Err
    catch
        _:Reason -> {error, Reason}
    end.

%% Inflate `Compressed` in bounded chunks, enforcing `Max` on the
%% running decompressed total. permessage-deflate (RFC 7692) lets a
%% small high-ratio frame expand to GiB; `zlib:inflate/2` materializes
%% all of it at once. `zlib:safeInflate/2` yields one bounded chunk per
%% call, so we stop and reject the moment the output would cross the cap
%% rather than allocating the whole bomb.
-spec bounded_inflate(zlib:zstream(), iodata(), non_neg_integer()) ->
    {ok, binary()} | {error, {message_too_big, non_neg_integer()}}.
bounded_inflate(Z, Compressed, Max) ->
    bounded_inflate(zlib:safeInflate(Z, Compressed), Z, Max, 0, []).

-spec bounded_inflate(
    {continue | finished, iolist()}, zlib:zstream(), non_neg_integer(), non_neg_integer(), iolist()
) -> {ok, binary()} | {error, {message_too_big, non_neg_integer()}}.
bounded_inflate({continue, Output}, Z, Max, Total, Acc) ->
    NewTotal = Total + iolist_size(Output),
    case NewTotal > Max of
        true -> {error, {message_too_big, NewTotal}};
        false -> bounded_inflate(zlib:safeInflate(Z, []), Z, Max, NewTotal, [Acc, Output])
    end;
bounded_inflate({finished, Output}, _Z, Max, Total, Acc) ->
    Final = Total + iolist_size(Output),
    case Final > Max of
        true -> {error, {message_too_big, Final}};
        false -> {ok, iolist_to_binary([Acc, Output])}
    end.

%% RFC 6455 §7.4: 1002 = protocol error.
-spec close_protocol_error() -> binary().
close_protocol_error() ->
    <<1002:16>>.

%% RFC 6455 §7.4: 1007 = invalid frame payload data (e.g. bad UTF-8 in
%% a text frame).
-spec close_invalid_payload() -> binary().
close_invalid_payload() ->
    <<1007:16>>.

%% RFC 6455 §7.4: 1009 = message too big — a single frame's declared
%% payload, a reassembled message, or an inflated payload exceeded the
%% configured cap.
-spec close_message_too_big() -> binary().
close_message_too_big() ->
    <<1009:16>>.

-spec close_with(binary(), #data{}) -> finished.
close_with(StatusBin, Data) ->
    close_with(error_reason(StatusBin), StatusBin, Data).

-spec close_with(term(), binary(), #data{}) -> finished.
close_with(Reason, StatusBin, Data) ->
    flush_and_exit({error, Reason}, queue_frame(Data, close, StatusBin)).

%% The `terminate/2` reason for a close the session sends on a client error.
-spec error_reason(binary()) -> protocol_error | invalid_payload.
error_reason(<<1002:16>>) -> protocol_error;
error_reason(<<1007:16>>) -> invalid_payload.

%% Close with 1009 because an inbound size cap was exceeded, emitting
%% `ws_frame_rejected` first so operators can see the
%% rejection (and its reason + offending size) — a plain close frame
%% doesn't distinguish a cap rejection from a normal close.
-spec close_oversize(max_frame_size | max_message_size, non_neg_integer(), #data{}) ->
    finished.
close_oversize(Reason, Size, #data{span = Span} = Data) ->
    ok = roadrunner_event:ws_frame_rejected(Span, Reason, Size),
    close_with(Reason, close_message_too_big(), reset_msg(Data)).

%% Build the payload for the close-handshake reply. RFC 6455 §5.5.1
%% says servers typically echo the received status code back, BUT
%% only if the peer's close was well-formed. §7.4.1 + §5.5.1
%% reject malformed closes with 1002 (protocol error). Cases:
%%
%% - Empty payload                       → echo empty.
%% - Two-byte status code that's valid   → echo just the code
%%                                          (drop the peer's reason).
%% - Two-byte valid code + invalid UTF-8 → reply 1002.
%% - Invalid status code (reserved, etc.) → reply 1002.
%% - One-byte (malformed)                → reply 1002.
-spec close_reply(binary()) -> binary().
close_reply(<<>>) ->
    <<>>;
close_reply(<<Code:16, Reason/binary>>) ->
    case is_valid_close_code(Code) andalso is_valid_utf8(Reason) of
        true -> <<Code:16>>;
        false -> close_protocol_error()
    end;
close_reply(_) ->
    close_protocol_error().

%% Per RFC 6455 §7.4.1 / §7.4.2 and the IANA WebSocket Close Code
%% Number Registry:
%%   - 1000-1003, 1007-1014: assigned, may appear on the wire (1004/1005/1006
%%     are reserved, MUST NOT appear; 1012 service restart, 1013 try again
%%     later and 1014 bad gateway are IANA-registered after RFC 6455).
%%   - 3000-4999: registered (3xxx) or application-private (4xxx) ranges.
%% Anything else is invalid.
-spec is_valid_close_code(non_neg_integer()) -> boolean().
is_valid_close_code(Code) when Code >= 3000, Code =< 4999 -> true;
is_valid_close_code(1000) -> true;
is_valid_close_code(1001) -> true;
is_valid_close_code(1002) -> true;
is_valid_close_code(1003) -> true;
is_valid_close_code(1007) -> true;
is_valid_close_code(1008) -> true;
is_valid_close_code(1009) -> true;
is_valid_close_code(1010) -> true;
is_valid_close_code(1011) -> true;
is_valid_close_code(1012) -> true;
is_valid_close_code(1013) -> true;
is_valid_close_code(1014) -> true;
is_valid_close_code(_) -> false.

-spec is_valid_utf8(binary()) -> boolean().
is_valid_utf8(<<>>) ->
    true;
is_valid_utf8(Bin) ->
    case unicode:characters_to_binary(Bin, utf8, utf8) of
        Out when is_binary(Out) -> true;
        _ -> false
    end.

%% A ping or pong, to the optional `handle_control/2`; dropped without it.
-spec control_frame(roadrunner_ws:frame(), #data{}, boolean()) -> finished.
control_frame(
    Frame,
    #data{callbacks = #callbacks{handle_control = true}, mod = Mod, mod_state = State} = Data,
    Hibernate
) ->
    apply_handler_result(
        Mod:handle_control(Frame, State), Data, Hibernate, fun process_buffer/2, normal
    );
control_frame(_Frame, #data{callbacks = #callbacks{handle_control = false}} = Data, Hibernate) ->
    process_buffer(Data, Hibernate).

-spec dispatch_data_frame(roadrunner_ws:frame(), #data{}, boolean()) -> finished.
dispatch_data_frame(Frame, #data{mod = Mod, mod_state = State} = Data, Hibernate) ->
    apply_handler_result(
        Mod:handle_frame(Frame, State), Data, Hibernate, fun process_buffer/2, normal
    ).

-spec handle_info_msg(term(), #data{}, boolean()) -> finished.
handle_info_msg(
    Msg,
    #data{callbacks = #callbacks{handle_info = true}, mod = Mod, mod_state = State} = Data,
    Hibernate
) ->
    Result = Mod:handle_info(Msg, State),
    apply_handler_result(Result, raise_heap_floor(Data), Hibernate, fun flush_and_wait/2, normal);
handle_info_msg(_Msg, #data{callbacks = #callbacks{handle_info = false}} = Data, _Hibernate) ->
    recv_loop(Data).

-spec handle_drain_msg(integer(), #data{}, boolean()) -> finished.
handle_drain_msg(
    Deadline,
    #data{callbacks = #callbacks{handle_drain = true}, mod = Mod, mod_state = State} = Data,
    Hibernate
) ->
    apply_handler_result(
        Mod:handle_drain(Deadline, State), Data, Hibernate, fun flush_and_wait/2, shutdown
    );
handle_drain_msg(
    _Deadline, #data{callbacks = #callbacks{handle_drain = false}} = Data, _Hibernate
) ->
    recv_loop(Data).

%% Apply a handler callback's return. `Continue` is the next step on a
%% non-close return: `fun process_buffer/2` after handle_frame (drain any
%% more buffered frames), `fun flush_and_wait/2` after handle_info/drain
%% (the socket is still armed), `fun enter_frame_loop/2` after the
%% optional init/1.
%% `CloseReason` is what `terminate/2` gets on a `close` return: `shutdown`
%% from `handle_drain/2`, `normal` otherwise.
-spec apply_handler_result(
    roadrunner_ws_handler:result(),
    #data{},
    boolean(),
    fun((#data{}, boolean()) -> finished),
    normal | shutdown
) -> finished.
apply_handler_result(Result, Data, Hibernate, Continue, CloseReason) ->
    case Result of
        {reply, OutFrames, NewState} ->
            Continue(queue_reply(Data, Data#data.buffer, OutFrames, NewState), Hibernate);
        {reply, OutFrames, NewState, Opts} when is_list(Opts) ->
            Continue(
                queue_reply(Data, Data#data.buffer, OutFrames, NewState),
                Hibernate orelse lists:member(hibernate, Opts)
            );
        {ok, NewState} ->
            Continue(Data#data{mod_state = NewState}, Hibernate);
        {ok, NewState, Opts} when is_list(Opts) ->
            Continue(
                Data#data{mod_state = NewState},
                Hibernate orelse lists:member(hibernate, Opts)
            );
        {close, NewState} ->
            flush_and_exit(CloseReason, queue_frame(Data#data{mod_state = NewState}, close, ~""));
        {close, Code, Reason, NewState} ->
            flush_and_exit(
                CloseReason,
                queue_frame(Data#data{mod_state = NewState}, close, close_payload(Code, Reason))
            );
        {close, Code, Reason, OutFrames, NewState} ->
            %% The frames, then the close, in the same write.
            Queued = queue_frames(Data#data{mod_state = NewState}, OutFrames),
            flush_and_exit(CloseReason, queue_frame(Queued, close, close_payload(Code, Reason)))
    end.

%% Build the wire payload for a handler-driven close. RFC 6455 §5.5.1
%% lays out the format: 2-byte big-endian status code followed by the
%% UTF-8 reason. Validate both — emitting a malformed close would
%% violate §7.4 / §8.1 and the peer would (correctly) close us with
%% 1002. A handler that supplies bad inputs has a bug; let it crash
%% with a tagged error rather than silently send garbage.
-spec close_payload(roadrunner_ws:close_code(), iodata()) -> binary().
close_payload(Code, Reason) ->
    ReasonBin = iolist_to_binary(Reason),
    %% A close is a control frame: its payload, the 2-byte code and the
    %% reason, is at most 125 bytes (RFC 6455 §5.5).
    case
        is_valid_close_code(Code) andalso byte_size(ReasonBin) =< 123 andalso
            is_valid_utf8(ReasonBin)
    of
        true -> <<Code:16, ReasonBin/binary>>;
        false -> error({invalid_close_payload, Code, ReasonBin})
    end.

%% --- helpers ---

%% The request fields the session's `ws_upgrade` event carries, taken
%% in the conn so the session is not handed the whole request.
-spec ws_context(roadrunner_req:request()) -> ws_context().
ws_context(Req) ->
    {
        maps:get(listener_name, Req, undefined),
        maps:get(peer, Req, undefined),
        maps:get(request_id, Req, undefined)
    }.

-spec payload_size(roadrunner_ws:frame()) -> non_neg_integer().
payload_size(#{payload := P}) -> byte_size(P).

%% Queue a single outbound frame on the pending accumulator, emitting
%% `ws_frame_out` at queue time so the event handler sees every
%% frame the session writes (auto-pong, close, and unary handler
%% replies) in dispatch order.
%%
%% When permessage-deflate is active and the opcode is text/binary the
%% payload is deflated and emitted with RSV1=1. Control frames (close
%% / ping / pong) and continuations are NEVER compressed — RFC 7692
%% §6.1 forbids compressing control frames; continuations carry no
%% RSV1 even inside a compressed message (we never emit a
%% multi-fragment outbound message anyway, so the question is moot).
-spec queue_frame(#data{}, roadrunner_ws:opcode(), iodata()) -> #data{}.
queue_frame(#data{span = Span, out = Out} = Data, Opcode, Payload) ->
    Size = iolist_size(Payload),
    ok = roadrunner_event:ws_frame_out(Span, Opcode, Size),
    Data#data{out = [Out | encode_outbound(Data, Opcode, Payload, Size)]}.

%% Queue a handler `{reply, [...]}` batch — one event per frame (so
%% the event handler can count by opcode), encoded in one walk.
-spec queue_frames(#data{}, [{roadrunner_ws:opcode(), iodata()}]) -> #data{}.
queue_frames(#data{span = Span, out = Out} = Data, OutFrames) ->
    Data#data{out = [Out | encode_frames(Data, Span, OutFrames)]}.

%% Queue a handler's `{reply, ...}` and take its new state, with the
%% buffer the session continues from, in a single `#data{}` update: on
%% a small-frame stream each extra record copy is a large share of what
%% the session allocates per message.
-spec queue_reply(#data{}, binary(), [{roadrunner_ws:opcode(), iodata()}], term()) -> #data{}.
queue_reply(#data{span = Span, out = Out} = Data, Buffer, OutFrames, NewState) ->
    Data#data{
        buffer = Buffer,
        mod_state = NewState,
        out = [Out | encode_frames(Data, Span, OutFrames)]
    }.

%% Write everything queued since the last flush in ONE `send` and reset
%% the accumulator. Called before every park (`arm_and_recv/2`) and
%% before a close-frame exit, so a buffer-drain pass that dispatched
%% many frames pays one write instead of one per reply — under bursty
%% inbound traffic (a pipelined client, a fragmented delivery carrying
%% several frames) the syscall count drops by the batch factor. A send
%% failure is discovered on the next receive (closed/error message),
%% the same as the immediate-send shape it replaces.
-spec flush_out(#data{}) -> #data{}.
flush_out(#data{out = []} = Data) ->
    Data;
flush_out(#data{socket = Socket, out = Out} = Data) ->
    _ = roadrunner_transport:send(Socket, Out),
    Data#data{out = []}.

%% Flush pending frames (typically ending in a just-queued close) and
%% end the session.
-spec flush_and_exit(roadrunner_ws_handler:terminate_reason(), #data{}) -> finished.
flush_and_exit(Reason, Data) ->
    exit_clean(Reason, flush_out(Data)).

-spec encode_frames(
    #data{}, roadrunner_event_handler:span(), [{roadrunner_ws:opcode(), iodata()}]
) -> iodata().
encode_frames(_Data, _Span, []) ->
    [];
encode_frames(Data, Span, [{Op, Payload} | Rest]) ->
    Size = iolist_size(Payload),
    ok = roadrunner_event:ws_frame_out(Span, Op, Size),
    [encode_outbound(Data, Op, Payload, Size) | encode_frames(Data, Span, Rest)].

%% `Size` is the payload's, measured once by the caller for its event; only the
%% compressed path needs another, of its deflated bytes.
-spec encode_outbound(#data{}, roadrunner_ws:opcode(), iodata(), non_neg_integer()) -> iodata().
encode_outbound(#data{pmd_params = undefined}, Opcode, Payload, Size) ->
    %% No PMD negotiated — straight encode.
    roadrunner_ws:encode_frame_sized(Opcode, Payload, Size);
encode_outbound(_Data, Opcode, Payload, Size) when
    Opcode =:= close; Opcode =:= ping; Opcode =:= pong; Opcode =:= continuation
->
    %% Control frames must not be compressed (RFC 7692 §6.1). We
    %% never emit continuation outbound either, but treat it the
    %% same as a control for safety.
    roadrunner_ws:encode_frame_sized(Opcode, Payload, Size);
encode_outbound(Data, Opcode, Payload, _Size) ->
    %% text / binary with PMD — deflate, strip per-message tail,
    %% emit single frame with RSV1=1.
    Compressed = deflate_message(Data, Payload),
    roadrunner_ws:encode_frame(Opcode, Compressed, true, #{rsv1 => true}).

%% Deflate a full message payload. A zlib failure raises, and the
%% session's `guarded/2` ends it as a crash, closing the zlib streams.
%% Strips the trailing 4-byte deflate tail per RFC 7692 §7.2.1 —
%% receivers append it back before inflating.
-spec deflate_message(#data{}, iodata()) -> binary().
deflate_message(#data{deflate_z = Z, pmd_params = Params}, Payload) ->
    Iolist = zlib:deflate(Z, Payload, sync),
    case Params of
        #{server_no_context_takeover := true} -> ok = zlib:deflateReset(Z);
        #{} -> ok
    end,
    Bin = iolist_to_binary(Iolist),
    %% Strip the per-message tail (last 4 bytes of `0x00 0x00 0xff 0xff`).
    %% `sync` flush always emits these, so it's safe to chop.
    Size = byte_size(Bin),
    binary:part(Bin, 0, Size - 4).
