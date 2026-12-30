-module(roadrunner_ws_session).
-moduledoc false.

-include("roadrunner_proto_opts.hrl").
-include("roadrunner_crash.hrl").

%% Per-connection WebSocket session — runs the frame loop in the
%% connection's own process (a hand-rolled loop, never a gen_statem,
%% mirroring `roadrunner_conn_loop_http2` / `roadrunner_quic_connection`)
%% after the conn's `{websocket, Mod, State}` dispatch.
%%
%% `handshake/3` works out the answer to the upgrade (the session's
%% settings, the handshake check, the 101) before anything is sent, and
%% `start/6` sends it (after the handler check) and hands back
%% `{upgrade, Run}`; the conn calls `Run(Finish)` and the
%% session takes over the process, on the socket the conn already owns:
%% no second process, no ownership transfer, no monitor. When the session
%% ends — peer close frame, recv error, frame parse error, handler-driven
%% `{close, _}` or a handler crash — it calls `Finish()`, the conn's own
%% close path (`roadrunner_conn_loop:ws_finish/3`), which fires
%% `request_stop` and `listener_conn_close`, releases the listener slot
%% and exits. The whole session runs under one `try` (`guarded/2`), and
%% its setup under another (`serve/2`), so a crash, in a handler callback,
%% in the session's handling of what one returned, or in a setting the
%% runtime refuses, still takes that path and the slot is released at
%% once.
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
%%
%% ## Unfinished-message budget
%%
%% `max_message_size` bounds what one session holds of a fragmented
%% message, but such a message stays held until its client sends the
%% rest. The listener's `ws.max_unfinished_bytes` bounds what all its
%% sessions hold that way together (`unfinished_budget()`): a fragment
%% that leaves its message unfinished, the first one included, takes its
%% charged size from the budget, and the message gives it all back when
%% its final fragment arrives or the session ends. A fragment the budget
%% cannot hold closes its session: with 1013 (try again later) when the
%% messages already held fill the budget, which frees up as they end, or
%% with 1009 (message too big) when what the message would hold, that
%% fragment included, is alone more than the whole budget. The final
%% fragment takes nothing. A message that arrives in a single frame never
%% touches the budget, nor does one whose final fragment is read with its
%% first: it is handed on without waiting, as a single frame is. With
%% `infinity` nothing touches it.
%%
%% A session keeps what it holds in a cell of its own, created at its first
%% fragment and listed in the budget's table, so a session killed while it
%% holds part of a message (an exit signal, `max_heap_size`,
%% `exit(Pid, kill)`), which skips its exit path, has its bytes given back by
%% the listener's reaper (`prune_unfinished/1`). Each step moves the
%% listener's count and the cell one after the other, in the order that
%% leaves a kill between the two with bytes still counted, never with bytes
%% held but not counted.

-export([handshake/3, start/6]).
-export([serve/2]).
-export([new_unfinished_budget/1, unfinished_counts/1, prune_unfinished/1]).

-export_type([handshake/0, run/0, finish/0, unfinished_budget/0]).
-export([recv_loop/1, resume/1]).
-export([unmask_slice/3, ends_ahead/1]).

%% What the session calls when it ends: the connection's close path,
%% which never returns.
-type finish() :: fun(() -> no_return()).

%% The session `start/6` hands back, run with the connection's `finish()`.
-type run() :: fun((finish()) -> no_return()).

%% The bytes read past the upgrade request, asked for once the upgrade is
%% certain (`start/6`).
-type past_request() :: fun(() -> {ok, binary()} | {rejected, roadrunner_http:status()}).

%% The answer to an upgrade request, worked out by `handshake/3` before
%% anything is sent: the 101 with the negotiated extension and the
%% session's settings, or the refusal the handshake check calls for.
-opaque handshake() ::
    {upgrade, iodata(), roadrunner_ws:negotiated(), roadrunner_conn:proto_opts()}
    | upgrade_required
    | bad_request.

%% What `serve/2` runs a session from: the socket, the handler and its
%% state, the listener's name with the `ws_upgrade` span, the negotiated
%% extension, the bytes already read past the upgrade, and the session's
%% settings.
-type serve_args() :: {
    roadrunner_transport:socket(),
    module(),
    term(),
    {atom(), roadrunner_event_handler:span()},
    roadrunner_ws:negotiated(),
    binary(),
    roadrunner_conn:proto_opts()
}.

-type ws_context() :: {
    atom(), roadrunner_event_handler:peer(), binary() | undefined
}.

%% A listener's budget for the bytes its sessions hold in unfinished
%% messages (`new_unfinished_budget/1`): a table with a row
%% `{Session, Cell}` for each session that has held some, `Cell` counting
%% what it holds now; the counts, the bytes all sessions hold
%% (`?UNFINISHED_HELD`) and the sessions closed over the budget so far
%% (`?UNFINISHED_REJECTED`); and the budget. The listener owns the table.
%% `undefined` when the budget is `infinity`, which counts nothing.
-type unfinished_budget() ::
    {ets:table(), atomics:atomics_ref(), roadrunner_listener:limit()} | undefined.

%% Why the budget could not hold a fragment (`hold_unfinished/3`): the
%% messages already held fill it, or what the message would hold with it is
%% alone more than all of it.
-type refusal() :: full | too_big.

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
    timeout :: roadrunner_listener:wait_ms(),
    timer :: reference() | undefined,
    recv = 0 :: non_neg_integer()
}).

%% What the session decides once, in `serve/2`, and never changes: the
%% socket and how it is read, the handler and the callbacks it exports,
%% the negotiated compression, the listener's caps and the connection's
%% close path. Kept apart from `#data{}` so each update of that record,
%% several per message, copies one field for all of them.
-record(ws_cfg, {
    socket :: roadrunner_transport:socket(),
    mod :: module(),
    listener_name :: atom(),
    %% The event handler's WebSocket span, from `ws_upgrade`.
    span :: roadrunner_event_handler:span(),
    callbacks :: #callbacks{},
    %% permessage-deflate (RFC 7692) state. `pmd_params = undefined`
    %% means the extension was NOT negotiated; the session bypasses
    %% all compression machinery on the hot path.
    pmd_params :: roadrunner_ws:permessage_deflate_params() | undefined,
    inflate_z :: zlib:zstream() | undefined,
    deflate_z :: zlib:zstream() | undefined,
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
    %% The listener's budget for unfinished messages, `undefined` when it
    %% is `infinity` (`start_unfinished/2`).
    unfinished :: unfinished_budget(),
    %% Idle hibernation timeout (from the listener's `ws.hibernate_after`
    %% opt, set once in `init/1`). `infinity` (the default) makes the
    %% recv_loop's `after` clause dead by the receive's own semantics —
    %% the timer never arms, so the default costs nothing per message.
    hibernate_after :: roadrunner_listener:wait_ms(),
    %% How the socket is read: `once` re-arms after every message, `N`
    %% arms `{active, N}` and re-arms on the transport's passive message
    %% (the `active` option, `arm_active/1`).
    active :: roadrunner_listener:active(),
    %% The connection's close path, called by `guarded/2` once the
    %% session has ended.
    finish :: finish()
}).

-record(data, {
    %% The session's fixed settings, see `#ws_cfg{}`.
    cfg :: #ws_cfg{},
    buffer :: binary(),
    mod_state :: term(),
    %% In-progress message reassembly state. WebSocket data messages
    %% (text / binary) MAY span multiple fragments at the wire level
    %% (RFC 6455 §5.4). The session reassembles them before dispatch
    %% so the user handler always sees a complete message. Control
    %% frames may interleave between data fragments and don't disturb
    %% this state.
    %%
    %% `msg_acc = undefined` means no fragmented message is in
    %% progress. While in progress, the payload bytes so far (still
    %% compressed when `msg_compressed` is true) are `msg_acc`, an iolist
    %% of exact-size chunks, followed by `msg_pieces`, the unmasked
    %% payloads received since the last chunk (`msg_pieces_size` bytes in
    %% `msg_pieces_count` payloads). Pieces are joined into a chunk once
    %% they reach `?WS_REASSEMBLY_CHUNK` bytes or
    %% `?WS_REASSEMBLY_PIECES` payloads (`add_piece/2`): each unmasked
    %% payload carries a header and spare capacity of its own, which for a
    %% long message of small fragments came to several times the bytes
    %% received. `msg_opcode` is the leading frame's opcode
    %% (text | binary) used to dispatch the complete message.
    msg_acc :: undefined | iodata(),
    msg_pieces = [] :: iodata(),
    msg_pieces_size = 0 :: non_neg_integer(),
    msg_pieces_count = 0 :: non_neg_integer(),
    msg_opcode :: undefined | text | binary,
    msg_compressed :: boolean(),
    idle :: #idle{},
    msg_size = 0 :: non_neg_integer(),
    %% Whether the message in progress counts against the listener's budget
    %% for unfinished messages: from its first fragment, unless its final
    %% fragment was read with it (`start_unfinished/2`).
    msg_counted = false :: boolean(),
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
    %% pass, written in ONE send by `flush_out/1` before every park,
    %% before a close-frame exit and whenever the replies queued reach
    %% `?FLUSH_SIZE` bytes. Order is dispatch order. Always empty
    %% while the session is idle in `recv_loop/1`.
    out = [] :: iodata(),
    %% About how many bytes `out` holds (its payloads), so its send does not
    %% measure it again (`roadrunner_transport:send/3`).
    out_size = 0 :: non_neg_integer(),
    %% Pongs queued on `out` since the last flush. Past `?MAX_PONGS`, the
    %% pings read before the flush are answered only by the pong for the
    %% latest one (RFC 6455 §5.5.3): `pong` holds its payload until
    %% `release_pong/1` queues it last. A client that floods pings and
    %% reads nothing queues at most 17 pongs per flush, not one per ping
    %% (`queue_pong/2`).
    pongs = 0 :: non_neg_integer(),
    pong = undefined :: binary() | undefined,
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
        | undefined
}).

%% The rounds of inflating a message takes for free, and what each further
%% one adds, at least, toward `max_message_size` (`bounded_inflate/6`).
-define(FREE_INFLATE_ROUNDS, 16).
-define(INFLATE_ROUND_OVERHEAD, 64).

%% Per-message DEFLATE trailer (RFC 7692 §7.2.1). Sender strips it
%% from the deflate output; receiver appends it before inflating to
%% terminate the deflate block.
-define(PMD_TAIL, <<0, 0, 16#FF, 16#FF>>).
%% The pongs a session queues between two flushes before it answers only
%% the latest ping (`#data.pongs`).
-define(MAX_PONGS, 16).

%% The payload bytes queued on `out` that write it before the drain pass
%% ends (`queue_reply/4`).
-define(FLUSH_SIZE, 65536).

%% Least charge (bytes) a fragment adds to the running message size.
%% Without a floor a flood of empty continuation frames would never
%% reach `max_message_size` and would keep the session busy for as long
%% as the peer likes.
-define(WS_FRAGMENT_OVERHEAD, 64).
%% When a fragmented message's pieces are joined into one exact-size
%% chunk (`add_piece/2`): at this many bytes (or an eighth of
%% `max_message_size`, when that is less), or this many payloads. An
%% unmasked payload holds up to half its size again in spare capacity,
%% and a small one costs more in headers than in bytes, so joining bounds
%% that overhead to one chunk's worth. A message within both limits is
%% joined once, when it completes, as before. 1 MB is above the binary
%% allocator's default single-block carrier threshold (512 KB), so each
%% chunk gets a carrier of its own that goes back whole when the message
%% ends, instead of leaving holes in shared carriers.
-define(WS_REASSEMBLY_CHUNK, 1048576).
-define(WS_REASSEMBLY_PIECES, 1024).
%% Events between relearning the heap floor (`raise_heap_floor/1`), and
%% the process dictionary key that counts them down.
-define(HEAP_FLOOR_RELEARN, 16).
%% Small messages in a row after which a grown adaptive buffer goes back to
%% its base (`arm_after_message/3`).
-define(BUF_SHRINK_AFTER, 16).
%% The largest size cap an upgrade may set, the listener's `limit()`
%% (`0..16#7FFFFFFF`), checked here because upgrade options are not
%% validated before they reach the session.
-define(WS_SIZE_LIMIT, 16#7FFFFFFF).
%% A message of at least `?LARGE_MESSAGE` bytes is collected
%% `?COLLECT_AFTER` milliseconds later (`collect_later/1`); the process
%% dictionary key holds the timer armed for it.
-define(LARGE_MESSAGE, 65536).
-define(COLLECT_AFTER, 1000).
-define(COLLECT_TIMER, '$roadrunner_ws_collect_timer').
-define(BUF_SMALL_RUN, '$roadrunner_ws_buf_small_run').
-define(HEAP_FLOOR_LEFT, '$roadrunner_ws_heap_floor_left').
%% The cells of an `unfinished_budget()`'s counts, and the process
%% dictionary key holding the session's own cell once it has taken from the
%% budget. The dictionary, not `#data{}`, holds it, so a crash, which ends
%% the session with the `#data{}` it began with (`guarded/2`), still finds
%% it, and a session that never takes from the budget carries nothing.
-define(UNFINISHED_HELD, 1).
-define(UNFINISHED_REJECTED, 2).
-define(UNFINISHED_CELL, '$roadrunner_ws_unfinished_cell').

-doc """
Work out the answer to a WebSocket upgrade request, before anything is
sent: the session's settings (the listener's `ws_*` settings with the
upgrade's own options laid over them), and the 101 with the negotiated
extension, or the refusal the handshake check calls for (426 for a
`Sec-WebSocket-Version` other than 13, 400 otherwise). An HTTP/1.0 request
and one that is not a `GET` are refused with 400 whatever their headers: a
server ignores `Upgrade` in HTTP/1.0 (RFC 9110 §7.8), and a handshake is a
`GET` in HTTP/1.1 (RFC 6455 §4.1).

Raises for upgrade options the session cannot run with, such as a key
`t:roadrunner_ws_handler:upgrade_opts/0` does not list, a size cap
outside `t:roadrunner_listener:limit/0`, or `headers` that cannot go in a
response. The caller answers that as a handler crash: nothing was sent
and the socket is as it was.
""".
-spec handshake(
    roadrunner_req:request(), roadrunner_ws_handler:upgrade_opts(), roadrunner_conn:proto_opts()
) -> handshake().
handshake(#{version := Version, method := Method}, Opts, ListenerOpts) when
    Version =:= {1, 0}; Method =/= ~"GET"
->
    %% Bad options are the handler's fault here too.
    #proto_opts{} = session_opts(Opts, ListenerOpts),
    bad_request;
handshake(Req, Opts, ListenerOpts) ->
    #proto_opts{ws_compress = Compress} = ProtoOpts = session_opts(Opts, ListenerOpts),
    Headers = roadrunner_req:headers(Req),
    case roadrunner_ws:handshake_response(Headers, maps:get(headers, Opts, []), Compress) of
        {ok, Status, RespHeaders, _, Negotiated} ->
            {upgrade, roadrunner_http1:response(Status, RespHeaders, ~""), Negotiated, ProtoOpts};
        {error, unsupported_websocket_version} ->
            upgrade_required;
        {error, _} ->
            bad_request
    end.

-doc """
Answer a WebSocket upgrade as `handshake/3` worked out, and hand back the
session to run. Checks the handler, applies `ws.recv_buffer`, fires
`ws_upgrade` and writes the 101, then returns `{upgrade, Run}`: the
caller (the connection process) calls `Run(Finish)` when it is ready,
and the session runs its frame loop **in the caller's process**, on the
socket the caller owns, until the session ends and calls `Finish()`,
the caller's own close path, which never returns.

Returns `{rejected, Status}` when the handshake check failed (426 for a
`Sec-WebSocket-Version` other than 13, 400 otherwise) or the handler
module cannot serve a session (not loadable, or no `handle_frame/2`:
500), all sent before any 101 and carrying `connection: close`, so the
caller just runs its normal close path, reporting `Status`.

`PastRequest` is called once neither refuses the upgrade, and returns any
bytes the conn already read past the upgrade request (a client that
pipelines its first frame in the handshake segment), which seed the session
buffer so the first frame isn't lost; or `{rejected, Status}` when the
request has no end to start from, that answer already sent.
""".
-spec start(
    roadrunner_transport:socket(),
    roadrunner_req:request(),
    module(),
    term(),
    handshake(),
    past_request()
) -> {upgrade, run()} | {rejected, roadrunner_http:status()}.
start(Socket, Req, Mod, State, {upgrade, UpgradeResp, Negotiated, ProtoOpts}, PastRequest) ->
    upgrade(Socket, Req, Mod, State, UpgradeResp, Negotiated, PastRequest, ProtoOpts);
start(Socket, _Req, _Mod, _State, upgrade_required, _PastRequest) ->
    _ = send_upgrade_required(Socket),
    {rejected, 426};
start(Socket, _Req, _Mod, _State, bad_request, _PastRequest) ->
    _ = roadrunner_conn:send_bad_request(Socket),
    {rejected, 400}.

%% The listener's `ws_*` settings with the upgrade's own options laid over
%% them (`t:roadrunner_ws_handler:upgrade_opts/0`); `headers` goes to the
%% handshake. An unknown option is a handler bug and crashes here.
-spec session_opts(roadrunner_ws_handler:upgrade_opts(), roadrunner_conn:proto_opts()) ->
    roadrunner_conn:proto_opts().
session_opts(Opts, ListenerOpts) when map_size(Opts) =:= 0 ->
    ListenerOpts;
session_opts(Opts, ListenerOpts) ->
    message_cap(Opts, maps:fold(fun session_opt/3, ListenerOpts, Opts)).

%% An upgrade that sets `max_frame_size` but not `max_message_size` takes
%% the message cap up to the frame cap, as the listener's `ws` option does,
%% so a frame the session accepts is never over its message cap.
-spec message_cap(roadrunner_ws_handler:upgrade_opts(), roadrunner_conn:proto_opts()) ->
    roadrunner_conn:proto_opts().
message_cap(#{max_message_size := _}, ProtoOpts) ->
    ProtoOpts;
message_cap(#{max_frame_size := Frame}, #proto_opts{ws_max_message_size = Msg} = ProtoOpts) ->
    ProtoOpts#proto_opts{ws_max_message_size = max(Frame, Msg)};
message_cap(#{}, ProtoOpts) ->
    ProtoOpts.

-spec session_opt(atom(), term(), roadrunner_conn:proto_opts()) -> roadrunner_conn:proto_opts().
session_opt(headers, _Headers, Opts) ->
    Opts;
session_opt(compress, V, Opts) ->
    Opts#proto_opts{ws_compress = roadrunner_ws:compress_config(V)};
session_opt(idle_timeout, V, Opts) ->
    Opts#proto_opts{ws_idle_timeout = V};
session_opt(max_frame_size, V, Opts) when is_integer(V), V >= 0, V =< ?WS_SIZE_LIMIT ->
    Opts#proto_opts{ws_max_frame_size = V};
session_opt(max_message_size, V, Opts) when is_integer(V), V >= 0, V =< ?WS_SIZE_LIMIT ->
    Opts#proto_opts{ws_max_message_size = V};
session_opt(Cap, V, _Opts) when Cap =:= max_frame_size; Cap =:= max_message_size ->
    %% A size cap outside `limit()` (`infinity` among them) would let a
    %% frame's payload be read in full before any cap is checked.
    error({invalid_ws_upgrade_opt, Cap, V});
session_opt(recv_buffer, V, Opts) ->
    Opts#proto_opts{ws_buffer = V};
session_opt(active, V, Opts) ->
    Opts#proto_opts{ws_active = V};
session_opt(hibernate_after, V, Opts) ->
    Opts#proto_opts{ws_hibernate_after = V};
session_opt(heap_floor, false, Opts) ->
    Opts#proto_opts{ws_heap_floor_max = 0};
session_opt(
    heap_floor, #{} = Floor, #proto_opts{ws_heap_floor_min = Min, ws_heap_floor_max = Cap} = Opts
) ->
    %% Keys the upgrade leaves out keep the listener's.
    Opts#proto_opts{
        ws_heap_floor_min = maps:get(min, Floor, Min),
        ws_heap_floor_max = maps:get(max, Floor, Cap)
    };
session_opt(Flag, V, #proto_opts{handler_spawn_opts = Spawn} = Opts) when
    Flag =:= fullsweep_after; Flag =:= min_heap_size; Flag =:= max_heap_size
->
    Opts#proto_opts{handler_spawn_opts = lists:keystore(Flag, 1, Spawn, {Flag, V})}.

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
    roadrunner_transport:send(Socket, Resp, 0).

-spec upgrade(
    roadrunner_transport:socket(),
    roadrunner_req:request(),
    module(),
    term(),
    iodata(),
    roadrunner_ws:negotiated(),
    past_request(),
    roadrunner_conn:proto_opts()
) -> {upgrade, run()} | {rejected, roadrunner_http:status()}.
upgrade(Socket, Req, Mod, State, UpgradeResp, Negotiated, PastRequest, ProtoOpts) ->
    %% The handler is checked **before** the 101 goes out, so a module
    %% that cannot serve a session is answered 500 with no upgrade on the
    %% wire.
    case
        code:ensure_loaded(Mod) =:= {module, Mod} andalso
            erlang:function_exported(Mod, handle_frame, 2) andalso PastRequest()
    of
        {ok, Buffered} ->
            ok = apply_ws_buffer(Socket, ProtoOpts),
            {ListenerName, Peer, RequestId} = ws_context(Req),
            Span = roadrunner_event:ws_upgrade(ListenerName, Peer, RequestId, Mod),
            _ = roadrunner_event:response_send(
                roadrunner_transport:send(Socket, UpgradeResp, 0), websocket_upgrade_response
            ),
            Args = {Socket, Mod, State, {ListenerName, Span}, Negotiated, Buffered, ProtoOpts},
            {upgrade, fun(Finish) -> serve(Finish, Args) end};
        {rejected, _Status} = Rejected ->
            Rejected;
        false ->
            _ = roadrunner_conn:send_internal_error(Socket),
            {rejected, 500}
    end.

%% Apply the `ws.recv_buffer` listener opt before the 101 goes out,
%% while the conn still owns the socket: a fixed size for the session's
%% lifetime, or adaptive (the default). `undefined` keeps the socket's
%% buffer. A setopts failure means the socket already died; the session
%% discovers that on its first receive, so the result is ignored rather
%% than special-cased.
-spec apply_ws_buffer(roadrunner_transport:socket(), roadrunner_conn:proto_opts()) -> ok.
apply_ws_buffer(_Socket, #proto_opts{ws_buffer = undefined}) ->
    ok;
apply_ws_buffer(Socket, #proto_opts{ws_buffer = {adaptive, Base, Max}, ws_active = Active}) ->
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
apply_ws_buffer(Socket, #proto_opts{ws_buffer = Buffer}) ->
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
    roadrunner_listener:active(),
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
%% which `erlang:function_exported/3` below relies on. Those settings, and
%% the negotiated zlib ones, are first used here, after the 101: one the
%% runtime refuses ends the session as a crash in it does. Exported for the
%% session tests, which run it in a process of their own with a `Finish`
%% that just exits.
-doc false.
-spec serve(finish(), serve_args()) -> no_return().
serve(Finish, {_Socket, Mod, _State, {ListenerName, _Span}, _Negotiated, _Buffered, _Opts} = Args) ->
    proc_lib:set_label({?MODULE, ListenerName}),
    try session_data(Finish, Args) of
        Data -> guarded(fun() -> start_session(Data) end, Data#data.cfg)
    catch
        Class:Reason:Stack ->
            ok = log_crash(Class, Reason, Stack, Mod, ListenerName),
            Finish()
    end.

%% The process set up for the session, and the session's state.
-spec session_data(finish(), serve_args()) -> #data{}.
session_data(
    Finish,
    {Socket, Mod, State, {ListenerName, Span}, Negotiated, Buffered, ProtoOpts}
) ->
    #proto_opts{
        handler_spawn_opts = SpawnOpts,
        ws_max_frame_size = MaxFrame,
        ws_max_message_size = MaxMsg,
        ws_unfinished = Unfinished,
        ws_hibernate_after = HibernateAfter,
        ws_idle_timeout = IdleTimeout,
        ws_active = Active,
        ws_buffer = WsBuffer
    } = ProtoOpts,
    ok = apply_gc_settings(SpawnOpts),
    HeapFloor = heap_floor(ProtoOpts),
    Mode = read_mode(Active, Socket),
    Buf = adaptive_buf(WsBuffer, Mode, Socket),
    {PmdParams, InflateZ, DeflateZ} = init_pmd(Negotiated),
    #data{
        cfg = #ws_cfg{
            socket = Socket,
            mod = Mod,
            listener_name = ListenerName,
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
            unfinished = Unfinished,
            hibernate_after = HibernateAfter,
            active = Mode,
            finish = Finish
        },
        buffer = Buffered,
        mod_state = State,
        idle = #idle{timeout = IdleTimeout},
        buf = Buf,
        heap_floor = HeapFloor,
        msg_acc = undefined,
        msg_opcode = undefined,
        msg_compressed = false,
        msg_size = 0,
        utf8_pending = <<>>,
        frame_validated = 0,
        unmasked_buf = <<>>,
        out = []
    }.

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
%%
%% The `try` takes the settings only: the handler's state and the read buffer it was
%% started with would stay alive for as long as the session runs.
-spec guarded(fun(() -> finished), #ws_cfg{}) -> no_return().
guarded(Body, #ws_cfg{finish = Finish} = Cfg) ->
    try Body() of
        finished -> ok
    catch
        Class:Reason:Stack -> ok = session_crashed(Class, Reason, Stack, Cfg)
    end,
    Finish().

%% Hibernate continuation: back into `recv_loop/1`, guarded.
-doc false.
-spec resume(#data{}) -> no_return().
resume(Data) ->
    %% The connection's close path has no other `try` left around it.
    try
        guarded(fun() -> recv_loop(Data) end, Data#data.cfg)
    catch
        Class:Reason:Stack when ?IS_CRASH(Class, Reason) ->
            roadrunner_redact:crash(Class, Reason, Stack)
    end.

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
%%
%% A message may end in a block with BFINAL set (RFC 7692 §7.2.3.5), which
%% ends the deflate stream zlib reads. `reset` starts the next one, for the
%% rest of that message and the messages after it; by default zlib drops
%% whatever follows, so they would come out empty.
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
    ok = zlib:inflateInit(InflateZ, -ClientWB, reset),
    DeflateZ = zlib:open(),
    ok = zlib:deflateInit(DeflateZ, default, deflated, -ServerWB, MemLevel, default),
    {Params, InflateZ, DeflateZ}.

%% The optional handler `init/1` runs once, before any frame. A drain or
%% stray message that arrived first stays queued for `recv_loop/1`.
-spec begin_session(#data{}) -> finished.
begin_session(
    #data{cfg = #ws_cfg{callbacks = #callbacks{init = true}, mod = Mod}, mod_state = State} = Data
) ->
    apply_handler_result(Mod:init(State), Data, false, fun enter_frame_loop/2, normal);
begin_session(Data) ->
    enter_frame_loop(Data, false).

%% The `active` option for this session's socket. Unset, plain TCP reads
%% with `once`: a re-arm there is a cheap port call, the gap between arms
%% lets several frames gather into one delivery, and a socket that stays
%% armed is polled with a later wake-up (measured slower per message).
%% TLS reads with `{active, 16}`, as HTTP/2 does: there each re-arm is a
%% synchronous call into the ssl connection process.
-spec read_mode(roadrunner_listener:active() | undefined, roadrunner_transport:socket()) ->
    roadrunner_listener:active().
read_mode(undefined, {ssl, _}) -> 16;
read_mode(undefined, _Socket) -> once;
read_mode(Active, _Socket) -> Active.

%% Arm the socket for `N` reads when the session reads with
%% `{active, N}`: it then stays armed until the transport reports it
%% passive (`recv_loop/1`), so no message pays a re-arm. An `once`
%% session is armed per message by `arm_and_recv/2` instead.
-spec arm_active(#data{}) -> #data{} | finished.
arm_active(#data{cfg = #ws_cfg{active = once}} = Data) ->
    Data;
arm_active(#data{cfg = #ws_cfg{socket = Socket, active = N}} = Data) ->
    case roadrunner_transport:setopts(Socket, [{active, N}]) of
        ok -> Data;
        {error, Reason} -> exit_clean({error, Reason}, Data)
    end.

%% Arm the idle timer from the socket's received-byte count now.
-spec arm_idle(#data{}) -> #data{} | finished.
arm_idle(#data{idle = #idle{timeout = infinity}} = Data) ->
    Data;
arm_idle(#data{cfg = #ws_cfg{socket = Socket}} = Data) ->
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
idle_check(#data{cfg = #ws_cfg{socket = Socket}, idle = #idle{recv = Last}} = Data) ->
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
        cfg = #ws_cfg{socket = Socket, hibernate_after = HibernateAfter},
        idle = #idle{timer = IdleTimer}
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
        {timeout, _Timer, ws_collect} ->
            _ = erase(?COLLECT_TIMER),
            true = erlang:garbage_collect(),
            recv_loop(Data);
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
        hibernate(Data)
    end.

%% Give back what the session holds of an unfinished message to the
%% listener's budget, run the handler's optional `terminate/2` with why the
%% session ended and release the permessage-deflate zlib contexts, then
%% return `finished` to `guarded/2`, which hands over to the connection's
%% close path. All normal termination paths funnel through here; a crash
%% goes through `session_crashed/4` instead (no `terminate/2`, as before).
%% Releasing the zlib contexts here frees their working buffers now, not
%% when the process exits.
-spec exit_clean(roadrunner_ws_handler:terminate_reason(), #data{}) -> finished.
exit_clean(
    Reason, #data{cfg = #ws_cfg{inflate_z = InflateZ, deflate_z = DeflateZ} = Cfg} = Data
) ->
    ok = release_unfinished(Cfg),
    ok = terminate(Reason, Data),
    close_zlib(InflateZ),
    close_zlib(DeflateZ),
    finished.

%% Something raised while the session ran (`guarded/2`). An exit with
%% `normal`, `shutdown` or `{shutdown, _}` (a handler ending its session on
%% purpose, or `sys:terminate/2`) is not logged, as such an exit was quiet
%% when the session had a process of its own; anything else is logged like
%% an HTTP handler crash. What the session held of an unfinished message
%% goes back to the listener's budget first.
-spec session_crashed(error | exit | throw, term(), list(), #ws_cfg{}) -> ok.
session_crashed(
    Class,
    Reason,
    Stack,
    #ws_cfg{
        mod = Mod, listener_name = ListenerName, inflate_z = InflateZ, deflate_z = DeflateZ
    } = Cfg
) ->
    ok = release_unfinished(Cfg),
    ok = log_crash(Class, Reason, Stack, Mod, ListenerName),
    close_zlib(InflateZ),
    close_zlib(DeflateZ).

-spec log_crash(error | exit | throw, term(), list(), module(), atom()) -> ok.
log_crash(exit, normal, _Stack, _Mod, _ListenerName) ->
    ok;
log_crash(exit, shutdown, _Stack, _Mod, _ListenerName) ->
    ok;
log_crash(exit, {shutdown, _}, _Stack, _Mod, _ListenerName) ->
    ok;
log_crash(Class, Reason, Stack, Mod, ListenerName) ->
    {Shown, ShownStack} = roadrunner_crash_log:shown(
        ListenerName, Reason, Stack
    ),
    logger:error(#{
        msg => "roadrunner websocket session crashed",
        handler => Mod,
        class => Class,
        reason => Shown,
        stacktrace => ShownStack
    }).

-spec terminate(roadrunner_ws_handler:terminate_reason(), #data{}) -> ok.
terminate(Reason, #data{
    cfg = #ws_cfg{callbacks = #callbacks{terminate = true}, mod = Mod}, mod_state = State
}) ->
    _ = Mod:terminate(Reason, State),
    ok;
terminate(_Reason, #data{cfg = #ws_cfg{callbacks = #callbacks{terminate = false}}}) ->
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
arm_rest(#data{cfg = #ws_cfg{active = N}} = Data) when is_integer(N) ->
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
whole_frame(Buf, #data{cfg = #ws_cfg{pmd_params = Pmd, max_message_size = MaxMsg}} = Data) ->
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
    ok = roadrunner_event:ws_frame_in(Data#data.cfg#ws_cfg.span, Opcode, byte_size(Payload)),
    dispatch_message(Opcode, Payload, Rest, Data, Hibernate);
dispatch_whole_frame(Opcode, true, Compressed, Rest, Data, Hibernate) ->
    ok = roadrunner_event:ws_frame_in(Data#data.cfg#ws_cfg.span, Opcode, byte_size(Compressed)),
    case complete_message(Opcode, true, Compressed, Data) of
        {ok, Payload} ->
            %% Only an inflated message can be large here: an uncompressed
            %% one over 64 KB takes the general path.
            ok = collect_later(byte_size(Payload)),
            dispatch_message(Opcode, Payload, Rest, Data, Hibernate);
        finished ->
            finished
    end.

%% Hand a complete message to the handler. When the reply is the only
%% output (no frame and no pong queued) and nothing else is buffered, it
%% goes out directly instead of through `#data.out`.
-spec dispatch_message(text | binary, binary(), binary(), #data{}, boolean()) -> finished.
dispatch_message(Opcode, Payload, Rest, Data, Hibernate) ->
    #data{
        cfg = #ws_cfg{socket = Socket, span = Span, mod = Mod},
        mod_state = State,
        out = Out,
        pong = Pong
    } =
        Data,
    Frame = #{fin => true, rsv1 => false, opcode => Opcode, payload => Payload},
    case Mod:handle_frame(Frame, State) of
        {reply, [_ | _] = OutFrames, NewState} when
            Rest =:= <<>>, Out =:= [], Pong =:= undefined
        ->
            case encode_frames(Data, Span, OutFrames) of
                {Encoded, Size} ->
                    _ = roadrunner_transport:send(Socket, Encoded, Size),
                    arm_after_message(
                        byte_size(Payload),
                        Data#data{buffer = <<>>, mod_state = NewState},
                        Hibernate
                    );
                {Encoded, Size, {close, ClosePayload}} ->
                    close_after(
                        Data#data{
                            buffer = <<>>, mod_state = NewState, out = Encoded, out_size = Size
                        },
                        ClosePayload,
                        normal
                    )
            end;
        {reply, OutFrames, NewState} ->
            %% More frames buffered (a pipelining client) or output
            %% already queued: queue the reply in the same update that
            %% advances the buffer, and keep draining.
            case queue_reply(Data, Rest, OutFrames, NewState) of
                {close, Queued, ClosePayload} -> close_after(Queued, ClosePayload, normal);
                Queued -> process_buffer(Queued, Hibernate)
            end;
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
process_partial(#data{cfg = #ws_cfg{pmd_params = Pmd}, buffer = Buf} = Data, HibernateAcc) ->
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
process_parsed_frame(
    #data{msg_acc = Acc} = Data1, Buf, #{opcode := continuation} = Header, HibernateAcc
) when
    Acc =/= undefined
->
    continuation_frame(Data1, Buf, Header, HibernateAcc);
process_parsed_frame(Data1, Buf, Header, HibernateAcc) ->
    %% `Header` was decoded by the peek in `early_validate_text/3`;
    %% `parse_frame_known` reuses it (no second decode) and only needs to
    %% confirm the body is fully buffered. Header-level protocol errors
    %% were already surfaced upstream, so there's no `{error, _}` here.
    case roadrunner_ws:parse_frame_known(Buf, Header, pre_unmasked(Data1, Header)) of
        {ok, #{opcode := Opcode} = Frame, NewBuffer} ->
            ok = roadrunner_event:ws_frame_in(
                Data1#data.cfg#ws_cfg.span, Opcode, payload_size(Frame)
            ),
            %% Frame parsed. The start of a fragmented text message was
            %% already validated as it arrived (`early_validate_text`),
            %% so `start_message/3` does not validate it again. The
            %% reset happens after dispatch (in `reset_msg/1`), so the
            %% next frame's wire-level cursor starts from zero.
            handle_frame(
                Frame,
                Data1#data{buffer = NewBuffer},
                HibernateAcc
            );
        {more, _} ->
            await_rest(Data1, Buf, Header, HibernateAcc)
    end.

%% A continuation frame of the message in progress. The message cap is
%% checked on the header alone, so a frame that would take the message
%% past `max_message_size` closes with 1009 before its body is read.
%% Otherwise, once the whole frame is buffered, a frame that leaves a
%% counted message unfinished takes its charged size from the listener's
%% budget (`take_unfinished/4`), closing the session when the budget cannot
%% hold it; then its payload is unmasked, checked as UTF-8 for an
%% uncompressed text message, and added to the message, the final frame
%% completing it.
-spec continuation_frame(#data{}, binary(), map(), boolean()) -> finished.
continuation_frame(Data, Buf, #{total_payload_len := Len} = Header, Hibernate) ->
    #data{cfg = #ws_cfg{max_message_size = MaxMsg}, msg_size = Size} = Data,
    case Size + max(Len, ?WS_FRAGMENT_OVERHEAD) of
        NewSize when NewSize > MaxMsg ->
            close_oversize(max_message_size, NewSize, Data);
        NewSize ->
            #{payload_offset := Off, mask_key := <<MaskKey:32>>, fin := Fin} = Header,
            case Buf of
                <<_:Off/binary, Masked:Len/binary, Rest/binary>> ->
                    ok = roadrunner_event:ws_frame_in(Data#data.cfg#ws_cfg.span, continuation, Len),
                    case take_unfinished(Fin, NewSize - Size, NewSize, Data) of
                        ok ->
                            add_continuation(
                                Fin,
                                roadrunner_ws:unmask_words(Masked, MaskKey),
                                Data#data{buffer = Rest, msg_size = NewSize},
                                Hibernate
                            );
                        Refusal ->
                            close_unfinished(Refusal, NewSize, Data)
                    end;
                _ ->
                    await_rest(Data, Buf, Header, Hibernate)
            end
    end.

%% Take a continuation frame's unmasked payload: check it, then either
%% wait for the next fragment or hand the complete message on.
-spec add_continuation(boolean(), binary(), #data{}, boolean()) -> finished.
add_continuation(false, P, Data, Hibernate) ->
    #data{msg_opcode = Op, msg_compressed = Compressed, utf8_pending = Pending} = Data,
    case validate_piece(Op, Compressed, Pending, P) of
        {ok, NewPending} ->
            process_buffer(add_piece(P, Data#data{utf8_pending = NewPending}), Hibernate);
        invalid_utf8 ->
            close_with(close_invalid_payload(), reset_msg(Data))
    end;
add_continuation(true, P, Data, Hibernate) ->
    %% The message is no longer unfinished: what it held goes back to the
    %% listener's budget before it is checked and handed on.
    ok = give_back_unfinished(Data),
    #data{
        msg_acc = Acc,
        msg_pieces = Pieces,
        msg_opcode = Op,
        msg_compressed = Compressed,
        utf8_pending = Pending
    } = Data,
    case validate_piece(Op, Compressed, Pending, P) of
        {ok, <<>>} ->
            Reset = reset_msg(Data),
            case complete_message(Op, Compressed, [Acc, Pieces, P], Reset) of
                {ok, Payload} ->
                    Synthesized = #{fin => true, rsv1 => false, opcode => Op, payload => Payload},
                    dispatch_data_frame(Synthesized, Reset, Hibernate);
                finished ->
                    finished
            end;
        _ ->
            %% Bad UTF-8, or a multi-byte sequence the message ends inside
            %% (RFC 6455 §8.1).
            close_with(close_invalid_payload(), reset_msg(Data))
    end.

%% UTF-8 check of a continuation's payload for an uncompressed text
%% message (`validate_incremental/2`). Binary and compressed messages
%% have nothing to check here.
-spec validate_piece(text | binary, boolean(), binary(), binary()) ->
    {ok, binary()} | invalid_utf8.
validate_piece(text, false, Pending, P) ->
    validate_incremental(Pending, P);
validate_piece(_Op, _Compressed, _Pending, _P) ->
    {ok, <<>>}.

%% Add a fragment's unmasked payload to the message, joining the pieces
%% into one exact-size chunk once they reach `?WS_REASSEMBLY_CHUNK` bytes
%% (or an eighth of `max_message_size`) or `?WS_REASSEMBLY_PIECES`
%% payloads.
-spec add_piece(binary(), #data{}) -> #data{}.
add_piece(P, Data) ->
    #data{
        cfg = #ws_cfg{max_message_size = MaxMsg},
        msg_acc = Acc,
        msg_pieces = Pieces,
        msg_pieces_size = Size,
        msg_pieces_count = Count
    } = Data,
    case {Size + byte_size(P), Count + 1} of
        {NewSize, NewCount} when
            NewSize >= ?WS_REASSEMBLY_CHUNK;
            NewSize >= MaxMsg div 8;
            NewCount >= ?WS_REASSEMBLY_PIECES
        ->
            Data#data{
                msg_acc = [Acc, iolist_to_binary([Pieces, P])],
                msg_pieces = [],
                msg_pieces_size = 0,
                msg_pieces_count = 0
            };
        {NewSize, NewCount} ->
            Data#data{
                msg_pieces = [Pieces, P], msg_pieces_size = NewSize, msg_pieces_count = NewCount
            }
    end.

%% Whether a message whose first fragment just arrived counts against the
%% listener's budget (`true`, its first fragment having taken `Size`), or
%% why the budget cannot hold that fragment. With no budget nothing counts.
%% Neither does a message whose final fragment was read with its first
%% (`ends_ahead/1`): it is handed on without waiting for more bytes, as a
%% single frame is, so what it holds stays within what was read, like a
%% single frame's.
-spec start_unfinished(pos_integer(), #data{}) -> boolean() | refusal().
start_unfinished(_Size, #data{cfg = #ws_cfg{unfinished = undefined}}) ->
    false;
start_unfinished(Size, #data{buffer = Rest} = Data) ->
    case ends_ahead(Rest) of
        true ->
            false;
        false ->
            case hold_unfinished(Size, Size, Data) of
                ok -> true;
                Refusal -> Refusal
            end
    end.

%% Whether `Buf`, the bytes read after a message's first fragment, holds the
%% message's final fragment whole, with nothing before it but whole
%% fragments that leave the message unfinished and whole pings and pongs.
%% Only the frame headers are read. Anything else (an incomplete frame, a
%% close, a new message, a first byte the session rejects) answers `false`,
%% and the message counts. A frame the session refuses before the final one
%% closes it there, so a message read whole is never held waiting.
%% Each frame is a masked client frame: the 7-bit length takes values below
%% 126 only, so a 16- or 64-bit length is never read as one.
-doc false.
-spec ends_ahead(binary()) -> boolean().
ends_ahead(<<B0, 1:1, Len:7, _MaskKey:32, _:Len/binary, Rest/binary>>) when Len < 126 ->
    ahead(B0, Rest);
ends_ahead(<<B0, 1:1, 126:7, Len:16, _MaskKey:32, _:Len/binary, Rest/binary>>) ->
    ahead(B0, Rest);
ends_ahead(<<B0, 1:1, 127:7, Len:64, _MaskKey:32, _:Len/binary, Rest/binary>>) ->
    ahead(B0, Rest);
ends_ahead(_Buf) ->
    false.

%% A whole frame's first byte (FIN, RSV and opcode): a final continuation
%% ends the message; a continuation that does not, a ping or a pong lets the
%% walk go on.
-spec ahead(byte(), binary()) -> boolean().
ahead(16#80, _Rest) -> true;
ahead(16#00, Rest) -> ends_ahead(Rest);
ahead(16#89, Rest) -> ends_ahead(Rest);
ahead(16#8A, Rest) -> ends_ahead(Rest);
ahead(_B0, _Rest) -> false.

%% Take a fragment's charged size (`Charge`) from the listener's budget when
%% it leaves a counted message unfinished (`take_unfinished/4`), the message
%% then holding `Held` bytes, this fragment's included. The final fragment
%% (`Fin`) takes nothing: it ends the message, which gives back what it held
%% (`give_back_unfinished/1`). A message that does not count takes nothing.
-spec take_unfinished(boolean(), pos_integer(), pos_integer(), #data{}) -> ok | refusal().
take_unfinished(true, _Charge, _Held, _Data) ->
    ok;
take_unfinished(false, _Charge, _Held, #data{msg_counted = false}) ->
    ok;
take_unfinished(false, Charge, Held, Data) ->
    hold_unfinished(Charge, Held, Data).

%% Take `Charge` bytes from the budget for a message then holding `Held`. A
%% fragment the budget cannot hold is counted as rejected instead and closes
%% its session (`close_unfinished/3`): `too_big` when the message alone is
%% more than the whole budget, which no wait would change, so the listener's
%% count is left alone; `full` when the messages already held leave no room
%% for it. A session that has no cell yet (its first fragment to count) is
%% refused on a read of the count when the fragment cannot fit, so a
%% refusal creates nothing; otherwise its cell is created before the count
%% moves, so nothing is allocated between the two (an allocation can set
%% off the collection that enforces `max_heap_size`). The count moves first
%% and the cell after it, so a kill between the two leaves `Charge`
%% counted, never given back without being held.
-spec hold_unfinished(pos_integer(), pos_integer(), #data{}) -> ok | refusal().
hold_unfinished(_Charge, Held, #data{cfg = #ws_cfg{unfinished = {_Holders, Counts, Max}}}) when
    Held > Max
->
    ok = atomics:add(Counts, ?UNFINISHED_REJECTED, 1),
    too_big;
hold_unfinished(Charge, Held, #data{cfg = #ws_cfg{unfinished = {Holders, Counts, Max}}}) ->
    case get(?UNFINISHED_CELL) of
        undefined ->
            case atomics:get(Counts, ?UNFINISHED_HELD) + Charge of
                Total when Total > Max ->
                    ok = atomics:add(Counts, ?UNFINISHED_REJECTED, 1),
                    full;
                _Total ->
                    take_held(Charge, Held, Counts, Max, new_unfinished_cell(Holders))
            end;
        Cell ->
            take_held(Charge, Held, Counts, Max, Cell)
    end.

-spec take_held(
    pos_integer(),
    pos_integer(),
    atomics:atomics_ref(),
    roadrunner_listener:limit(),
    atomics:atomics_ref()
) -> ok | full.
take_held(Charge, Held, Counts, Max, Cell) ->
    case atomics:add_get(Counts, ?UNFINISHED_HELD, Charge) of
        Total when Total > Max ->
            ok = atomics:sub(Counts, ?UNFINISHED_HELD, Charge),
            ok = atomics:add(Counts, ?UNFINISHED_REJECTED, 1),
            full;
        _Total ->
            atomics:put(Cell, 1, Held)
    end.

%% The session's own count of what it holds, created and listed in the
%% budget's table (`Holders`) the first time it takes from the budget
%% (`hold_unfinished/3`), so the listener's reaper can find it should the
%% session be killed. The listener owns the table, and a session can
%% outlive it (`roadrunner_listener:stop/1` does not wait for its
%% connections): with the table gone there is no reaper left to list it
%% for, and the session still counts against the budget.
-spec new_unfinished_cell(ets:table()) -> atomics:atomics_ref().
new_unfinished_cell(Holders) ->
    Cell = atomics:new(1, []),
    _ = put(?UNFINISHED_CELL, Cell),
    try ets:insert(Holders, {self(), Cell}) of
        true -> Cell
    catch
        error:badarg -> Cell
    end.

%% A message's final fragment arrived: give back what the message held,
%% when it counts. It took from the budget at its first fragment, so the
%% session has its cell. The cell is emptied first, as in
%% `release_unfinished/1`.
-spec give_back_unfinished(#data{}) -> ok.
give_back_unfinished(#data{msg_counted = false}) ->
    ok;
give_back_unfinished(#data{cfg = #ws_cfg{unfinished = {_Holders, Counts, _Max}}}) ->
    atomics:sub(Counts, ?UNFINISHED_HELD, atomics:exchange(get(?UNFINISHED_CELL), 1, 0)).

%% The session ends: give back what it holds of an unfinished message and
%% drop its row from the budget's table. The cell is emptied with an
%% exchange before the listener's count is lowered, so the reaper
%% (`prune_unfinished/1`), should the session be killed before its row goes,
%% finds nothing left to give back, and a kill between the two leaves the
%% bytes counted.
-spec release_unfinished(#ws_cfg{}) -> ok.
release_unfinished(#ws_cfg{unfinished = undefined}) ->
    ok;
release_unfinished(#ws_cfg{unfinished = {Holders, Counts, _Max}}) ->
    case erase(?UNFINISHED_CELL) of
        undefined ->
            ok;
        Cell ->
            ok = atomics:sub(Counts, ?UNFINISHED_HELD, atomics:exchange(Cell, 1, 0)),
            try ets:delete(Holders, self()) of
                true -> ok
            catch
                error:badarg -> ok
            end
    end.

%% A new budget of `Max` bytes for the listener's sessions to hold in
%% unfinished messages, none held yet, or `undefined` for `infinity`, which
%% counts nothing. Its table is owned by the caller, the listener.
-doc false.
-spec new_unfinished_budget(roadrunner_listener:limit_or_infinity()) -> unfinished_budget().
new_unfinished_budget(infinity) ->
    undefined;
new_unfinished_budget(Max) ->
    Holders = ets:new(roadrunner_ws_unfinished, [set, public, {write_concurrency, true}]),
    {Holders, atomics:new(2, []), Max}.

%% The budget, the bytes counted against it now (what the listener's
%% sessions hold in unfinished messages, and for an instant a fragment
%% being refused), and how many sessions were closed over the budget so
%% far: none of either with `infinity`, which counts nothing.
-doc false.
-spec unfinished_counts(unfinished_budget()) ->
    {roadrunner_listener:limit_or_infinity(), non_neg_integer(), non_neg_integer()}.
unfinished_counts(undefined) ->
    {infinity, 0, 0};
unfinished_counts({_Holders, Counts, Max}) ->
    {Max, atomics:get(Counts, ?UNFINISHED_HELD), atomics:get(Counts, ?UNFINISHED_REJECTED)}.

%% Give back what sessions killed while they held part of a message (which
%% skipped `release_unfinished/1`) still hold, and drop their rows. The
%% listener's slot reaper calls it each tick. Each cell is emptied with an
%% exchange, so a session whose own exit gave back gives back nothing here.
-doc false.
-spec prune_unfinished(unfinished_budget()) -> ok.
prune_unfinished(undefined) ->
    ok;
prune_unfinished({Holders, Counts, _Max}) ->
    ets:foldl(
        fun({Pid, Cell}, ok) ->
            case is_process_alive(Pid) of
                true ->
                    ok;
                false ->
                    ok = atomics:sub(Counts, ?UNFINISHED_HELD, atomics:exchange(Cell, 1, 0)),
                    true = ets:delete(Holders, Pid),
                    ok
            end
        end,
        ok,
        Holders
    ).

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
frame_within_cap(TotalLen, #data{cfg = #ws_cfg{max_frame_size = Max}}) ->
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
    case validate_incremental(Pending, Unmasked) of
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
arm_and_recv(#data{cfg = #ws_cfg{active = N}} = Data, Hibernate) when is_integer(N) ->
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
arm_once(Opts, #data{cfg = #ws_cfg{socket = Socket}} = Data0, Hibernate) ->
    %% Everything queued during the drain pass that led here goes out
    %% in one write before the park — see `flush_out/1`.
    Data = flush_out(Data0),
    case roadrunner_transport:arm_once(Socket, Opts) of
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
wait(Data, true) -> hibernate(Data);
wait(Data, false) -> recv_loop(Data).

%% Hibernating collects, so a collection still to come (`collect_later/1`),
%% or due already, would only wake the session for nothing.
-spec hibernate(#data{}) -> no_return().
hibernate(Data) ->
    _ =
        case erase(?COLLECT_TIMER) of
            undefined ->
                ok;
            Timer ->
                erlang:cancel_timer(Timer) =:= false andalso
                    receive
                        {timeout, Timer, ws_collect} -> ok
                    after 0 -> ok
                    end
        end,
    erlang:hibernate(?MODULE, resume, [reset_heap_floor(Data)]).

%% Have the session collect once, a second after a large message. The
%% handler is done with the message by then, but its bytes, and those it
%% was read and reassembled from, are garbage a process that runs nothing
%% never collects: an idle session kept its last large message for good,
%% outside the listener's budget for unfinished ones. Waiting costs a busy
%% session at most one collection a second, whatever it receives.
-spec collect_later(non_neg_integer()) -> ok.
collect_later(Size) when Size < ?LARGE_MESSAGE ->
    ok;
collect_later(_Size) ->
    case get(?COLLECT_TIMER) of
        undefined ->
            _ = put(?COLLECT_TIMER, erlang:start_timer(?COLLECT_AFTER, self(), ws_collect)),
            ok;
        _Timer ->
            ok
    end.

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
heap_floor(#proto_opts{ws_heap_floor_min = Min, ws_heap_floor_max = Cap}) ->
    %% After `apply_gc_settings/1`: the session's own `min_heap_size`, as
    %% the emulator rounded it, or the emulator's default, and its own
    %% `max_heap_size`, the upgrade's included. With a `max_heap_size` the
    %% floor is off, as for the connection: a raised `min_heap_size` makes
    %% every collection hold larger heaps, so it could take the session
    %% over the limit when its own data would not.
    {min_heap_size, Base} = erlang:process_info(self(), min_heap_size),
    case erlang:process_info(self(), max_heap_size) of
        {max_heap_size, #{size := 0}} when Cap > Base ->
            ok = start_from_live_data(Base),
            {Base, Base, Cap, Min};
        {max_heap_size, _} ->
            undefined
    end.

%% A session that runs in an HTTP/1.1 connection gets the heap the
%% requests before it left: nothing collects between requests, so one
%% large response, or the connection's own floor, leaves it grown. The
%% floor learns from the heap's size after an event, so a session holding
%% that heap would raise its floor on its first event, however small.
%% Collecting once, when the heap is over the session's base, starts it
%% from its own live data instead. It runs after `apply_gc_settings/1`,
%% so the collection sizes the heap by the session's settings, its own
%% `min_heap_size` included, rather than the connection's.
-spec start_from_live_data(pos_integer()) -> ok.
start_from_live_data(Base) ->
    case erlang:process_info(self(), heap_size) of
        {heap_size, Heap} when Heap > Base ->
            true = erlang:garbage_collect(),
            ok;
        {heap_size, _} ->
            ok
    end.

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
    %% to send back the same status code the peer sent, and `terminate/2`
    %% gets the code and reason. But the peer may also send a malformed
    %% close (invalid status code, bad UTF-8 reason, 1-byte payload).
    %% Per §7.4.1 the server then MUST close with 1002 (protocol error)
    %% instead of echoing, which is a client error like any other.
    case P of
        <<>> ->
            flush_and_exit(remote, queue_frame(Data, close, <<>>));
        <<Code:16, Reason/binary>> ->
            case is_valid_close_code(Code) andalso is_valid_utf8(Reason) of
                true ->
                    flush_and_exit({remote, Code, Reason}, queue_frame(Data, close, <<Code:16>>));
                false ->
                    close_with(close_protocol_error(), Data)
            end;
        _ ->
            close_with(close_protocol_error(), Data)
    end;
handle_frame(#{opcode := ping, payload := P} = Frame, Data, Hibernate) ->
    %% The pong is the session's (RFC 6455 §5.5.2); the handler only sees
    %% the ping, if it asked to.
    control_frame(Frame, queue_pong(Data, P), Hibernate);
handle_frame(#{opcode := pong} = Frame, Data, Hibernate) ->
    control_frame(Frame, Data, Hibernate);
handle_frame(
    #{fin := true, rsv1 := false, opcode := Op, payload := P} = Frame,
    #data{cfg = #ws_cfg{max_message_size = MaxMsg}, msg_acc = undefined, utf8_pending = Pending} =
        Data,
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
    case fin_utf8(Op, Pending) of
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
    %% whole message so the FIN handler knows to inflate. The message's
    %% continuation frames take `continuation_frame/4` and never reach
    %% here.
    case classify_data_frame(Frame, Data) of
        {message_start, NewData} ->
            start_message(Frame, NewData, Hibernate);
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
    {message_start, #data{}} | protocol_error.
classify_data_frame(#{opcode := continuation}, _Data) ->
    protocol_error;
classify_data_frame(#{opcode := Op}, #data{msg_acc = Acc}) when
    Acc =/= undefined, (Op =:= text orelse Op =:= binary)
->
    protocol_error;
classify_data_frame(#{rsv1 := Rsv1, opcode := Op}, Data) when Op =:= text orelse Op =:= binary ->
    {message_start, Data#data{msg_opcode = Op, msg_compressed = Rsv1}}.

%% The first frame of a message that missed the direct dispatch: one with
%% FIN=0 that more fragments will follow, or a whole message that is
%% compressed or over `max_message_size`.
-spec start_message(roadrunner_ws:frame(), #data{}, boolean()) -> finished.
start_message(
    #{payload := P}, #data{cfg = #ws_cfg{max_message_size = MaxMsg}} = Data, _Hibernate
) when
    max(byte_size(P), ?WS_FRAGMENT_OVERHEAD) > MaxMsg
->
    %% The frame alone takes the charged message size over
    %% `max_message_size`: close with 1009. (For compressed messages
    %% this bounds the wire-level payload.)
    close_oversize(max_message_size, max(byte_size(P), ?WS_FRAGMENT_OVERHEAD), Data);
start_message(#{fin := false, payload := P}, Data, Hibernate) ->
    %% The payload is the message's first piece, and the first the message
    %% takes from the listener's budget when it counts against it
    %% (`start_unfinished/2`). Its UTF-8, for uncompressed text, was checked
    %% as it arrived (`early_validate_text/3`), which left any unfinished
    %% multi-byte sequence in `utf8_pending` for the next fragment to
    %% complete.
    Size = max(byte_size(P), ?WS_FRAGMENT_OVERHEAD),
    case start_unfinished(Size, Data) of
        Counted when is_boolean(Counted) ->
            process_buffer(
                add_piece(P, Data#data{
                    msg_acc = [],
                    msg_size = Size,
                    msg_counted = Counted,
                    %% Reset the wire-level cursor and unmasked buffer so the
                    %% NEXT frame starts from scratch.
                    frame_validated = 0,
                    unmasked_buf = <<>>
                }),
                Hibernate
            );
        Refusal ->
            close_unfinished(Refusal, Size, Data)
    end;
start_message(
    #{fin := true, payload := P},
    #data{msg_opcode = Op, msg_compressed = Compressed} = Data,
    Hibernate
) ->
    %% A whole compressed message (an uncompressed one within the cap
    %% took the direct dispatch in `handle_frame/3`); its UTF-8 is checked
    %% once inflated.
    Reset = reset_msg(Data),
    case complete_message(Op, Compressed, P, Reset) of
        {ok, Payload} ->
            Synthesized = #{fin => true, rsv1 => false, opcode => Op, payload => Payload},
            dispatch_data_frame(Synthesized, Reset, Hibernate);
        finished ->
            finished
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

%% A text message whose bytes were all checked as they arrived is valid
%% only if no multi-byte sequence is left open at its end (RFC 6455
%% §8.1): `Pending` holds what was left over. Binary messages have no
%% such constraint.
-spec fin_utf8(text | binary, binary()) -> ok | invalid_utf8.
fin_utf8(text, <<_, _/binary>>) -> invalid_utf8;
fin_utf8(_Op, _Pending) -> ok.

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
        msg_counted = false,
        utf8_pending = <<>>,
        frame_validated = 0,
        unmasked_buf = <<>>,
        msg_pieces = [],
        msg_pieces_size = 0,
        msg_pieces_count = 0
    }.

%% RFC 6455 §8.1 strict UTF-8 validation: validate each text-fragment
%% payload as it arrives rather than waiting for FIN. Carries forward
%% any trailing **incomplete** multi-byte sequence (legitimate — its
%% continuation bytes will arrive in the next fragment) but rejects
%% any **invalid** sequence immediately.
%%
%% Only uncompressed text is checked this way: binary messages have no
%% encoding requirement, and the wire bytes of a compressed message are
%% deflate, not UTF-8 (the inflated payload is validated at FIN time
%% instead).
-spec validate_incremental(binary(), binary()) -> {ok, NewPending :: binary()} | invalid_utf8.
validate_incremental(Pending, Bytes) ->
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
    #data{cfg = #ws_cfg{inflate_z = Z, pmd_params = Params, max_message_size = MaxMsg}},
    Iolist,
    true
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
    bounded_inflate(zlib:safeInflate(Z, Compressed), Z, Max, 0, 0, []).

%% A round ends when its output buffer is full (16 KB), or at a block with
%% BFINAL set, which ends a deflate stream (`init_pmd/1`): a message of tiny
%% streams takes a round for every two bytes, with little or nothing to show
%% for it. So past the few rounds a message may take that way, each counts
%% as `?INFLATE_ROUND_OVERHEAD` bytes at least, which bounds the rounds by
%% `max_message_size` as well. A full round is far over that, so what an
%% ordinary message is charged is its size.
-spec bounded_inflate(
    {continue | finished, iolist()},
    zlib:zstream(),
    non_neg_integer(),
    non_neg_integer(),
    non_neg_integer(),
    iolist()
) -> {ok, binary()} | {error, {message_too_big, non_neg_integer()}}.
bounded_inflate({continue, Output}, Z, Max, Total, Rounds, Acc) ->
    case Total + round_charge(Rounds, iolist_size(Output)) of
        NewTotal when NewTotal > Max ->
            {error, {message_too_big, NewTotal}};
        NewTotal ->
            bounded_inflate(
                zlib:safeInflate(Z, []), Z, Max, NewTotal, Rounds + 1, gather(Acc, Output)
            )
    end;
bounded_inflate({finished, Output}, _Z, Max, Total, _Rounds, Acc) ->
    Final = Total + iolist_size(Output),
    case Final > Max of
        true -> {error, {message_too_big, Final}};
        false -> {ok, iolist_to_binary([Acc, Output])}
    end.

-spec round_charge(non_neg_integer(), non_neg_integer()) -> non_neg_integer().
round_charge(Rounds, Size) when Rounds < ?FREE_INFLATE_ROUNDS -> Size;
round_charge(_Rounds, Size) -> max(Size, ?INFLATE_ROUND_OVERHEAD).

-spec gather(iolist(), iolist()) -> iolist().
gather(Acc, []) -> Acc;
gather(Acc, Output) -> [Acc, Output].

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
%% configured cap, or an unfinished message alone would hold more than the
%% listener's whole budget for unfinished messages.
-spec close_message_too_big() -> binary().
close_message_too_big() ->
    <<1009:16>>.

%% The IANA WebSocket Close Code Number Registry: 1013 = try again later,
%% "a temporary condition, e.g. it is overloaded and is casting off some
%% of its clients". The messages held fill the listener's budget for
%% unfinished messages: this one would fit in it, and the budget frees up as
%% they end, so a client may send it again later.
-spec close_try_again_later() -> binary().
close_try_again_later() ->
    <<1013:16>>.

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

%% Close with 1009 because an inbound size cap was exceeded.
-spec close_oversize(max_frame_size | max_message_size, non_neg_integer(), #data{}) -> finished.
close_oversize(Reason, Size, Data) ->
    close_rejected(Reason, close_message_too_big(), Size, Data).

%% Close because the listener's budget for unfinished messages cannot hold
%% a fragment (`hold_unfinished/3`): with 1013 when the messages held fill
%% it, with 1009 when what this message would hold with the fragment is
%% alone more than all of it. `Size` is the size the message would have
%% reached.
-spec close_unfinished(refusal(), pos_integer(), #data{}) -> finished.
close_unfinished(full, Size, Data) ->
    close_rejected(max_unfinished_bytes, close_try_again_later(), Size, Data);
close_unfinished(too_big, Size, Data) ->
    close_rejected(max_unfinished_bytes, close_message_too_big(), Size, Data).

%% Emit `ws_frame_rejected` first so operators can see the rejection (and
%% its reason + offending size) — a plain close frame doesn't distinguish a
%% cap rejection from a normal close.
-spec close_rejected(
    roadrunner_event_handler:ws_reject_reason(), binary(), non_neg_integer(), #data{}
) -> finished.
close_rejected(Reason, Status, Size, #data{cfg = #ws_cfg{span = Span}} = Data) ->
    ok = roadrunner_event:ws_frame_rejected(Span, Reason, Size),
    close_with(Reason, Status, reset_msg(Data)).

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
    #data{
        cfg = #ws_cfg{callbacks = #callbacks{handle_control = true}, mod = Mod}, mod_state = State
    } = Data,
    Hibernate
) ->
    apply_handler_result(
        Mod:handle_control(Frame, State), Data, Hibernate, fun process_buffer/2, normal
    );
control_frame(
    _Frame, #data{cfg = #ws_cfg{callbacks = #callbacks{handle_control = false}}} = Data, Hibernate
) ->
    process_buffer(Data, Hibernate).

-spec dispatch_data_frame(roadrunner_ws:frame(), #data{}, boolean()) -> finished.
dispatch_data_frame(
    #{payload := Payload} = Frame,
    #data{cfg = #ws_cfg{mod = Mod}, mod_state = State} = Data,
    Hibernate
) ->
    ok = collect_later(byte_size(Payload)),
    apply_handler_result(
        Mod:handle_frame(Frame, State), Data, Hibernate, fun process_buffer/2, normal
    ).

-spec handle_info_msg(term(), #data{}, boolean()) -> finished.
handle_info_msg(
    Msg,
    #data{cfg = #ws_cfg{callbacks = #callbacks{handle_info = true}, mod = Mod}, mod_state = State} =
        Data,
    Hibernate
) ->
    Result = Mod:handle_info(Msg, State),
    apply_handler_result(Result, raise_heap_floor(Data), Hibernate, fun flush_and_wait/2, normal);
handle_info_msg(
    _Msg, #data{cfg = #ws_cfg{callbacks = #callbacks{handle_info = false}}} = Data, _Hibernate
) ->
    recv_loop(Data).

-spec handle_drain_msg(integer(), #data{}, boolean()) -> finished.
handle_drain_msg(
    Deadline,
    #data{cfg = #ws_cfg{callbacks = #callbacks{handle_drain = true}, mod = Mod}, mod_state = State} =
        Data,
    Hibernate
) ->
    apply_handler_result(
        Mod:handle_drain(Deadline, State), Data, Hibernate, fun flush_and_wait/2, shutdown
    );
handle_drain_msg(
    _Deadline, #data{cfg = #ws_cfg{callbacks = #callbacks{handle_drain = false}}} = Data, _Hibernate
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
            case queue_reply(Data, Data#data.buffer, OutFrames, NewState) of
                {close, Queued, ClosePayload} -> close_after(Queued, ClosePayload, CloseReason);
                Queued -> Continue(Queued, Hibernate)
            end;
        {reply, OutFrames, NewState, Opts} when is_list(Opts) ->
            case queue_reply(Data, Data#data.buffer, OutFrames, NewState) of
                {close, Queued, ClosePayload} ->
                    close_after(Queued, ClosePayload, CloseReason);
                Queued ->
                    Continue(Queued, Hibernate orelse lists:member(hibernate, Opts))
            end;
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
            %% The frames, then the close, in the same write. A close among
            %% the frames is the one sent, and this one is dropped.
            case queue_frames(Data#data{mod_state = NewState}, OutFrames) of
                {close, Queued, ClosePayload} ->
                    close_after(Queued, ClosePayload, CloseReason);
                Queued ->
                    close_after(Queued, close_payload(Code, Reason), CloseReason)
            end
    end.

%% End the session with a close frame after what is queued, the same way
%% for a `{close, ...}` return and for a `close` frame in a reply's list:
%% the held pong goes before the close (`queue_frame/3`), nothing after
%% it (RFC 6455 §5.5.1), and the session ends once it is written.
-spec close_after(#data{}, iodata(), roadrunner_ws_handler:terminate_reason()) -> finished.
close_after(Data, Payload, CloseReason) ->
    flush_and_exit(CloseReason, queue_frame(Data, close, Payload)).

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
queue_frame(#data{pong = Pong} = Data, close, Payload) when is_binary(Pong) ->
    %% The held pong goes out before the close, after which nothing may
    %% be sent (RFC 6455 §5.5.1).
    queue_frame(release_pong(Data), close, Payload);
queue_frame(
    #data{cfg = #ws_cfg{span = Span}, out = Out, out_size = OutSize} = Data, Opcode, Payload
) ->
    Size = iolist_size(Payload),
    ok = roadrunner_event:ws_frame_out(Span, Opcode, Size),
    Data#data{
        out = [Out | encode_outbound(Data, Opcode, Payload, Size)], out_size = OutSize + Size
    }.

%% Queue a handler `{reply, [...]}` batch — one event per frame (so
%% the event handler can count by opcode), encoded in one walk.
%% A `close` frame in the list ends it: the frames after it are dropped,
%% and `{close, Data, Payload}` hands the close to `close_after/3`.
-spec queue_frames(#data{}, [{roadrunner_ws:opcode(), iodata()}]) ->
    #data{} | {close, #data{}, iodata()}.
queue_frames(#data{cfg = #ws_cfg{span = Span}, out = Out, out_size = OutSize} = Data, OutFrames) ->
    case encode_frames(Data, Span, OutFrames) of
        {Encoded, Size} ->
            Data#data{out = [Out | Encoded], out_size = OutSize + Size};
        {Encoded, Size, {close, Payload}} ->
            {close, Data#data{out = [Out | Encoded], out_size = OutSize + Size}, Payload}
    end.

%% Queue a handler's `{reply, ...}` and take its new state, with the
%% buffer the session continues from, in a single `#data{}` update: on
%% a small-frame stream each extra record copy is a large share of what
%% the session allocates per message.
%% What is queued is written once it reaches `?FLUSH_SIZE` bytes, so a
%% client that sends many small frames in one read, each with a large
%% reply, and does not read, has the session wait on its socket
%% (`send_timeout`) instead of holding every reply.
%% A `close` frame in the list ends it, as in `queue_frames/2`.
-spec queue_reply(#data{}, binary(), [{roadrunner_ws:opcode(), iodata()}], term()) ->
    #data{} | {close, #data{}, iodata()}.
queue_reply(
    #data{cfg = #ws_cfg{span = Span}, out = Out, out_size = OutSize} = Data,
    Buffer,
    OutFrames,
    NewState
) ->
    case encode_frames(Data, Span, OutFrames) of
        {Encoded, Size} when OutSize + Size < ?FLUSH_SIZE ->
            Data#data{
                buffer = Buffer,
                mod_state = NewState,
                out = [Out | Encoded],
                out_size = OutSize + Size
            };
        {Encoded, Size} ->
            flush_out(Data#data{
                buffer = Buffer,
                mod_state = NewState,
                out = [Out | Encoded],
                out_size = OutSize + Size
            });
        {Encoded, Size, {close, Payload}} ->
            {close,
                Data#data{
                    buffer = Buffer,
                    mod_state = NewState,
                    out = [Out | Encoded],
                    out_size = OutSize + Size
                },
                Payload}
    end.

%% Write everything queued since the last flush in ONE `send` and reset
%% the accumulator. Called before every park (`arm_and_recv/2`), before a
%% close-frame exit and when `?FLUSH_SIZE` bytes are queued, so a buffer-drain pass that dispatched
%% many frames pays one write instead of one per reply — under bursty
%% inbound traffic (a pipelined client, a fragmented delivery carrying
%% several frames) the syscall count drops by the batch factor. A send
%% failure is discovered on the next receive (closed/error message),
%% the same as the immediate-send shape it replaces.
-spec flush_out(#data{}) -> #data{}.
flush_out(#data{out = [], pong = undefined} = Data) ->
    Data;
flush_out(
    #data{cfg = #ws_cfg{socket = Socket}, out = Out, out_size = OutSize, pong = undefined} = Data
) ->
    _ = roadrunner_transport:send(Socket, Out, OutSize),
    Data#data{out = [], out_size = 0, pongs = 0};
flush_out(Data) ->
    %% A held pong goes last: a close frame, which must end the write,
    %% released it already (`queue_frame/3`).
    flush_out(release_pong(Data)).

%% Pongs keep the order of their pings: each ping's pong is queued as it
%% is read, up to `?MAX_PONGS` since the last flush. Past that only the
%% latest ping is answered (RFC 6455 §5.5.3): its payload is held, each
%% later ping replacing it, and `release_pong/1` queues its pong after
%% everything queued so far, when the session flushes or queues a close.
%% A write thus carries at most `?MAX_PONGS + 1` pongs, each a whole frame
%% between whole frames (the session never fragments what it sends). The
%% pong and its count go in one `#data{}` update.
-spec queue_pong(#data{}, binary()) -> #data{}.
queue_pong(
    #data{cfg = #ws_cfg{span = Span}, pongs = N, out = Out, out_size = OutSize} = Data, Payload
) when
    N < ?MAX_PONGS
->
    Size = byte_size(Payload),
    ok = roadrunner_event:ws_frame_out(Span, pong, Size),
    Data#data{
        out = [Out | encode_outbound(Data, pong, Payload, Size)],
        out_size = OutSize + Size,
        pongs = N + 1
    };
queue_pong(Data, Payload) ->
    Data#data{pong = Payload}.

-spec release_pong(#data{}) -> #data{}.
release_pong(#data{cfg = #ws_cfg{span = Span}, out = Out, out_size = OutSize, pong = Pong} = Data) ->
    Size = byte_size(Pong),
    ok = roadrunner_event:ws_frame_out(Span, pong, Size),
    Data#data{
        out = [Out | encode_outbound(Data, pong, Pong, Size)],
        out_size = OutSize + Size,
        pong = undefined
    }.

%% Flush pending frames (typically ending in a just-queued close) and
%% end the session.
-spec flush_and_exit(roadrunner_ws_handler:terminate_reason(), #data{}) -> finished.
flush_and_exit(Reason, Data) ->
    exit_clean(Reason, flush_out(Data)).

%% The frames encoded, with the sum of their payload sizes. A `close`
%% frame stops the list: it is not encoded here, the frames after it are
%% dropped, and its payload comes back third so the caller ends the
%% session with it (`close_after/3`). Each frame is encoded before the ones
%% after it: with permessage-deflate the frames share one deflate stream,
%% which must see them in the order they go on the wire. The encoded
%% frames gather in a left-nested iolist, `[Acc | Frame]`, which keeps that
%% order with no result tuple per frame.
-spec encode_frames(
    #data{}, roadrunner_event_handler:span(), [{roadrunner_ws:opcode(), iodata()}]
) -> {iodata(), non_neg_integer()} | {iodata(), non_neg_integer(), {close, iodata()}}.
encode_frames(Data, Span, Frames) ->
    encode_frames(Data, Span, Frames, [], 0).

-spec encode_frames(
    #data{},
    roadrunner_event_handler:span(),
    [{roadrunner_ws:opcode(), iodata()}],
    iodata(),
    non_neg_integer()
) -> {iodata(), non_neg_integer()} | {iodata(), non_neg_integer(), {close, iodata()}}.
encode_frames(_Data, _Span, [], Acc, AccSize) ->
    {Acc, AccSize};
encode_frames(_Data, _Span, [{close, Payload} | _Dropped], Acc, AccSize) ->
    {Acc, AccSize, {close, Payload}};
encode_frames(Data, Span, [{Op, Payload} | Rest], Acc, AccSize) ->
    Size = iolist_size(Payload),
    ok = roadrunner_event:ws_frame_out(Span, Op, Size),
    Frame = encode_outbound(Data, Op, Payload, Size),
    encode_frames(Data, Span, Rest, [Acc | Frame], AccSize + Size).

%% `Size` is the payload's, measured once by the caller for its event; only the
%% compressed path needs another, of its deflated bytes.
-spec encode_outbound(#data{}, roadrunner_ws:opcode(), iodata(), non_neg_integer()) -> iodata().
encode_outbound(#data{cfg = #ws_cfg{pmd_params = undefined}}, Opcode, Payload, Size) ->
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
deflate_message(#data{cfg = #ws_cfg{deflate_z = Z, pmd_params = Params}}, Payload) ->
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
