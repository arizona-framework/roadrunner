-module(roadrunner_conn_loop_http3).
-moduledoc false.

-include("roadrunner_proto_opts.hrl").
-include("roadrunner_crash.hrl").
-include("roadrunner_http3_control.hrl").

%% HTTP/3 connection owner loop (RFC 9114) — the h3 analogue of
%% `roadrunner_conn_loop_http2`. One process per QUIC connection,
%% spawned by `roadrunner_listener`'s `connection_handler` and made the
%% connection owner by the QUIC listener.
%%
%% roadrunner owns this loop and applies its own rules (slot tracking,
%% drain group, telemetry, dispatch, response shapes, crash isolation);
%% the native `roadrunner_quic` stack provides the transport
%% (`roadrunner_quic_listener` drives the UDP socket, `roadrunner_quic` the
%% per-connection control + streams) and the codecs
%% (`roadrunner_quic_h3_frame` for framing, `roadrunner_qpack` for QPACK).
%%
%% The loop receives QUIC stream events as messages from the connection
%% process:
%%
%%   {quic, Conn, {connected, Alpn}}            handshake complete
%%   {quic, Conn, {stream_data, StreamId, Bin, Fin}}
%%                                              the first of a stream opens it
%%   {quic, Conn, {stream_reset, StreamId, ErrorCode}}
%%   {quic, Conn, {stop_sending, StreamId, ErrorCode}}
%%   {quic, Conn, {stream_released, StreamId}}  the last word on a stream
%%                                              this loop released
%%   {quic, Conn, {send_stalled, StreamId}}     response reset, the client
%%                                              granting no credit for it
%%   {quic, Conn, {peer_changed, Peer}}         client moved (RFC 9000 §9)
%%   {quic, Conn, {closed, Reason}}             connection closed
%%
%% On `connected` it opens its own control stream and sends SETTINGS
%% (advertising the QPACK dynamic table capacity the peer's encoder may
%% use, and how many request streams may wait on it). Request streams (client-initiated
%% bidirectional, `StreamId rem 4 =:= 0`) accumulate HEADERS + DATA
%% frames; on the stream FIN a per-stream `roadrunner_http3_stream_worker`
%% is spawned to dispatch the request and write the response.
%% Peer-initiated unidirectional streams (`rem 4 =:= 2`) are demultiplexed
%% by stream type (RFC 9114 §6.2): the peer control stream is validated
%% (exactly one, SETTINGS as its first frame, no request frames; its
%% SETTINGS_MAX_FIELD_SECTION_SIZE is passed to every worker started after
%% it, which keeps response headers within it, RFC 9114 §4.2.2), the
%% peer's QPACK encoder stream fills the dynamic table (see "QPACK" below),
%% its decoder stream is checked against our static-only encoder (only
%% Stream Cancellations are valid), a client-initiated push stream is
%% refused, and unknown stream types are ignored. A violation on any of
%% these closes the connection with the matching RFC 9114 §8.1 / RFC 9204
%% §6 error code.
%%
%% QPACK (RFC 9204): only the decoder uses the dynamic table; the field
%% sections this side sends are static-only. The peer's encoder-stream
%% instructions are applied in order as they arrive, and each chunk that
%% added entries is answered with an Insert Count Increment on our decoder
%% stream (opened with the first one). A request's field section is
%% decoded in the event that completes its HEADERS frame, unless its
%% Required Insert Count is past the inserts received so far: the stream is
%% then blocked (§2.1.2, §2.2.1). Its frames from that HEADERS frame (or
%% its trailers) on stay unread in its buffer, with whatever else arrives
%% on it, and once the encoder stream brings the inserts it needs they are
%% read as if they had just arrived. At most `qpack_blocked_streams` (an
%% http3 opt, advertised as SETTINGS_QPACK_BLOCKED_STREAMS) are blocked at
%% once; one more is QPACK_DECOMPRESSION_FAILED. A blocked request holds no
%% in-flight slot, like one still arriving: it takes one at dispatch, after
%% its section is decoded. Every decoded section with a non-zero Required
%% Insert Count is acknowledged right after it is decoded (never before, so
%% the encoder keeps the entries it references until then, §2.1.1),
%% trailers included; a request stream abandoned or reset before its
%% sections are all decoded, a blocked one included, gets a Stream
%% Cancellation (§4.4.2). A section with Required Insert Count 0, every
%% section of a peer that never uses the table, takes the static-only
%% decoder, as before, and never blocks.
%%
%% On a graceful drain (a `{roadrunner_drain, _}` message from the
%% listener) it sends a GOAWAY on its control stream (RFC 9114 §5.2),
%% refuses request streams opened at or beyond the GOAWAY id with
%% H3_REQUEST_REJECTED, passes the drain message on to every stream
%% worker (so a `{loop, ...}` handler can wind down), lets in-flight
%% requests finish, and asks the QUIC connection to close once it has
%% sent every response
%% (`roadrunner_quic:close_when_done/3`); the listener force-exits it at
%% the deadline if a request is still running. The QUIC connection, not
%% this loop, decides when the last response is out: a worker's buffered
%% response goes to it one way, so the worker's exit (which releases the
%% request's in-flight slot here) can come before the connection has the
%% bytes, and flow control can hold them after.
%%
%% All response shapes are supported (buffered, `stream`, `loop`,
%% `sendfile`). WebSocket over h3 (RFC 9220 Extended CONNECT) is not
%% implemented and answers 501 in the worker.

-export([start/2, started/3]).
-export([init/2]).
%% Re-entered when a hibernated process wakes.
-export([awake/1]).
%% Exported for unit testing of the pure request-stream frame folding,
%% the pure peer-uni-stream state machine, and the QUIC close-reason
%% mapping; not part of any public surface.
-export([
    decode_request_frames/3,
    decode_request_frames/4,
    decode_request_frames/5,
    new_request_stream/1,
    request_stream/1,
    request_stream_fields/1,
    uni_event/4,
    uni_reset/1,
    closed_reason/1
]).

%% The least and the most heap of this process while its connection is busy, in
%% words (`roadrunner_busy_heap`): 13 and 88 KB, steps of the emulator's
%% heap-size ladder. It keeps a few hundred words itself.
-define(BUSY_HEAP, {1598, 10958}).

%% RFC 9114 §8.1 / RFC 9204 §8.3 error codes.
-define(H3_NO_ERROR, 16#0100).
-define(H3_GENERAL_PROTOCOL_ERROR, 16#0101).
-define(H3_INTERNAL_ERROR, 16#0102).
-define(H3_STREAM_CREATION_ERROR, 16#0103).
-define(H3_CLOSED_CRITICAL_STREAM, 16#0104).
-define(H3_FRAME_UNEXPECTED, 16#0105).
-define(H3_FRAME_ERROR, 16#0106).
-define(H3_EXCESSIVE_LOAD, 16#0107).
-define(H3_SETTINGS_ERROR, 16#0109).
-define(H3_MISSING_SETTINGS, 16#010A).
-define(H3_REQUEST_REJECTED, 16#010B).
-define(H3_REQUEST_CANCELLED, 16#010C).
-define(H3_MESSAGE_ERROR, 16#010E).
-define(H3_ID_ERROR, 16#0108).
-define(H3_QPACK_DECOMPRESSION_FAILED, 16#0200).
-define(H3_QPACK_ENCODER_STREAM_ERROR, 16#0201).
-define(H3_QPACK_DECODER_STREAM_ERROR, 16#0202).

%% Longest prefixed-integer continuation a QPACK decoder stream
%% instruction may carry: a value is at most 62 bits, which 6 prefix bits
%% plus 9 continuation bytes of 7 bits each cover.
-define(MAX_QPACK_INT_CONTINUATION, 9).

%% Default SETTINGS_QPACK_BLOCKED_STREAMS (RFC 9204 §5): how many request
%% streams may wait on the encoder stream at once. Clients reference an
%% entry they are not yet sure arrived only when this is above 0, and
%% without that most never insert at all. 16 is nginx's default; an encoder
%% that would risk more uses acknowledged entries or literals instead.
%% Overridable per listener via the `qpack_blocked_streams` http3 opt; 0
%% allows none, and a section that would block then fails.
-define(QPACK_BLOCKED_STREAMS, 16).

%% Default cap on the encoded request field section (the HEADERS block).
%% The body is bounded by `max_content_length`; this bounds header memory
%% so a peer cannot make the conn buffer an unbounded header block.
%% Over-cap answers 431. Overridable per listener via the `max_header_block`
%% http3 opt. h1 and h2 have their own header-block caps (each separately
%% configurable; h1 defaults to 10240, h2 to 16384).
-define(MAX_HEADER_BLOCK, 16384).

%% Default SETTINGS_MAX_FIELD_SECTION_SIZE (RFC 9114 §7.2.4.1): 2x the
%% encoded-block cap, mirroring the h2 MAX_HEADER_LIST_SIZE default. The
%% decoded field section is always larger than the compressed block (the
%% +32/field overhead alone), so the headroom means the decoded gate only
%% fires on genuinely huge header sets; tracks `max_header_block` when set.
-define(DEFAULT_MAX_FIELD_SECTION_SIZE, (2 * ?MAX_HEADER_BLOCK)).

%% The largest frame taken whole on the client's control stream: SETTINGS is
%% a few dozen bytes, and an ID at most 8. A longer one is refused from its
%% length with H3_EXCESSIVE_LOAD (RFC 9114 §10.5).
-define(MAX_CONTROL_FRAME, 16384).

%% The bytes a manual-mode stream has unread, those of frames that carry no
%% body included, before a worker waiting on it gives their QUIC credit
%% back (`reader_waits/3`): a quarter of the request stream's 256 KiB
%% window (`roadrunner_quic_listener_sup`), whose credit is refilled once
%% more than a quarter of it is consumed past the last grant
%% (`roadrunner_quic_flow`). A client that has used all its credit, with no
%% grant on the way, leaves at least three quarters of the window held, so
%% a waiting worker always gives it more; with less held the client has
%% credit left, or a grant on the way, and what it sends gives the credit
%% back as it arrives (`body_in/3`). A stream blocked on QPACK inserts is
%% the exception: what arrives while it waits for them is held apart, its
%% credit coming back once they come (`resume/2`). If the window, or the
%% share of it `roadrunner_quic_flow` refills at, ever changes, keep this
%% at most what a client out of credit leaves held.
-define(WAITING_RELEASE, 65536).

%% A critical stream role can be claimed at most once per connection.
-type critical_role() :: control | qpack_encoder | qpack_decoder.
-type critical_set() :: #{critical_role() => true}.

%% Per peer-uni-stream state: `pending` while the leading stream-type
%% varint is still arriving, `control` once it is known to be the peer
%% control stream (with the frame it is in + its SETTINGS once seen,
%% `false` before), `qpack_encoder` for the peer's encoder stream (holding
%% the bytes of an instruction not fully received yet and how many more it
%% takes, at least; `uni_event/4` hands the stream's bytes back this way and,
%% once it misses none, `encoder_stream_in/3` applies them),
%% `qpack_decoder` for its decoder stream (tracking how many continuation
%% bytes of an instruction's integer it is inside, `none` between
%% instructions), and `drain` for an unknown stream type whose bytes we
%% read and discard.
-type uni_state() ::
    {pending, binary()}
    | {control, roadrunner_quic_h3_frame:partial(), #h3_control{}}
    | {qpack_encoder, binary(), Missing :: integer()}
    | {qpack_decoder, qpack_continuation()}
    | drain.

-type qpack_continuation() :: none | 0..?MAX_QPACK_INT_CONTINUATION.

%% A request stream still being received, held in `streams` by stream id
%% (built by `new_request_stream/1`). A manual-mode one stays while its
%% worker reads the body.
-record(h3_stream, {
    %% The frame the stream is in (`roadrunner_quic_h3_frame:read/3`),
    %% `<<>>` between two.
    partial = <<>> :: roadrunner_quic_h3_frame:partial(),
    %% While the stream is blocked, everything from the field section it
    %% waits on.
    buf = <<>> :: binary(),
    header_block = undefined :: undefined | binary(),
    %% The decoded field section, once decoded: as the HEADERS frame
    %% arrives for a request with a body to come (`await_body/4`), else
    %% at dispatch. Once the request is built with its body still to come,
    %% only what that needs of it (`roadrunner_conn:kept_headers/1`), and
    %% `header_block` is empty.
    headers = undefined :: undefined | roadrunner_http:headers(),
    body = [] :: iodata(),
    body_len = 0 :: non_neg_integer(),
    %% Raw stream bytes received and not yet handed back to QUIC flow
    %% control. Only manual mode counts them: its request streams' credit
    %% is granted as the worker reads (`deliver/3`), or waits on bytes it
    %% cannot read yet (`reader_waits/3`).
    unreleased = 0 :: non_neg_integer(),
    %% The listener's `max_content_length` until a body outgrows it and
    %% its route raises it (`raise_body_cap/5`), to `infinity` for a
    %% route that sets no cap.
    body_cap :: roadrunner_router:body_limit(),
    %% RFC 9114 §4.1 request frame sequence: HEADERS, then DATA, then
    %% optional trailing HEADERS, then nothing.
    frame_state = expecting_headers :: expecting_headers | expecting_data | expecting_done,
    %% Set while the stream waits on QPACK inserts (`block_stream/5`): the
    %% Required Insert Count, whether its FIN came, and the bytes held
    %% since it blocked.
    blocked = undefined :: undefined | {pos_integer(), boolean(), non_neg_integer()},
    %% A manual-mode request dispatched with its body still to come
    %% (`dispatch_reading/4`). The fields below it are its body's:
    %% `reader` the worker waiting for DATA, if one is; `continue_owed` a
    %% 100 Continue the client holds its body back for, sent on the
    %% worker's first ask; `body_error` why the body cannot be read, told
    %% to the worker instead; `declared` the request's `content-length`,
    %% checked as DATA arrives; `fin` whether the body ended.
    manual = false :: boolean(),
    reader = undefined :: undefined | pid(),
    continue_owed = false :: boolean(),
    body_error = undefined :: undefined | content_length_too_large | closed,
    declared = undefined :: undefined | none | error | {ok, non_neg_integer()},
    fin = false :: boolean(),
    %% When the field section of a request whose body is still to come was
    %% decoded, in `erlang:monotonic_time(millisecond)` (`headers_at/1`).
    %% Unset for a request decoded at dispatch.
    headers_at = undefined :: undefined | integer(),
    %% An auto-mode request whose body is still to come, built and charged to
    %% its client's rate as its headers came in (`request_arriving/4`): what
    %% is left for dispatch is its body, held to `declared`.
    request = undefined :: undefined | roadrunner_req:request()
}).

%% The request streams still being received, by id. One answered before its
%% client finished it is `discarding`: what still comes of it is dropped, and
%% nothing of what came is kept.
-type streams() :: #{non_neg_integer() => #h3_stream{} | discarding}.

%% What the connection decides once, when its loop starts, and never
%% changes: the QUIC connection, the listener options it reads per
%% request and its in-flight ceiling. Kept apart from `#h3{}` so each
%% update of that record copies one field for all of them.
-record(h3_cfg, {
    conn :: pid(),
    proto_opts :: roadrunner_conn:proto_opts(),
    %% The heap floor this connection starts its workers at
    %% (`roadrunner_stream_worker:conn_heap_floor/1`).
    heap_floor = undefined :: roadrunner_stream_worker:conn_heap_floor(),
    listener_name :: atom(),
    %% The connection queries each request carries, built once: they ask
    %% the QUIC connection (`conn_info/1`).
    conn_info :: roadrunner_req:conn_info(),
    %% The event handler's span from `listener_accept`.
    conn_span :: roadrunner_event_handler:span(),
    %% SETTINGS_QPACK_BLOCKED_STREAMS as advertised (RFC 9204 §2.1.2).
    qpack_blocked_streams = ?QPACK_BLOCKED_STREAMS :: non_neg_integer(),
    max_content_length :: non_neg_integer(),
    %% How long the client has to finish a request's field section, or a
    %% body the loop buffers (`roadrunner_conn:arrival_timeout/1`).
    arrival_timeout :: non_neg_integer(),
    %% `auto` buffers a request's body and dispatches at the stream's FIN;
    %% `manual` dispatches at the end of the headers and hands the worker
    %% the body as it reads (`dispatch_reading/4`). Read from proto_opts.
    body_buffering = auto :: roadrunner_listener:body_buffering(),
    %% Cap on the encoded request field section (HEADERS block). Read from
    %% proto_opts at conn start; defaults to `?MAX_HEADER_BLOCK`.
    max_header_block = ?MAX_HEADER_BLOCK :: pos_integer(),
    %% Cap on the DECODED field-section size (RFC 9114 §7.2.4.1
    %% SETTINGS_MAX_FIELD_SECTION_SIZE): advertised on the control stream
    %% (so conformant clients self-limit, §4.2.2) and enforced after QPACK
    %% decode in `dispatch_request/2`. Read from proto_opts; defaults to
    %% `2 * max_header_block`.
    max_field_section_size = ?DEFAULT_MAX_FIELD_SECTION_SIZE :: pos_integer(),
    %% In-flight-request slot accounting (cross-listener cap). `infinity`
    %% (default) disables it; `inflight_counter` is the shared gauge. Read
    %% from proto_opts at `init/2` so the per-stream acquire/release passes
    %% them to `roadrunner_conn` directly. See `dispatch_decoded/5`.
    max_concurrent_requests = infinity :: roadrunner_listener:request_cap(),
    inflight_counter :: roadrunner_conn:inflight_counter(),
    %% The loop's own count of the slots it holds
    %% (`roadrunner_conn:with_slot_cell/1`), `undefined` with no ceiling.
    slot_cell = undefined :: roadrunner_conn:slot_cell(),
    %% What happens to a request that arrives over the ceiling: refuse it
    %% (the default) or park it until a slot frees. Read from proto_opts
    %% alongside the two fields above.
    overload = refuse :: roadrunner_conn:overload(),
    %% How busy the connection is, for the heap of this process.
    busy :: roadrunner_busy_heap:counter(),
    %% The milliseconds without a message after which this process hibernates
    %% (`roadrunner_conn:hibernate_wait/1`).
    hibernate_after :: timeout()
}).

-record(h3, {
    %% The connection's fixed settings, see `#h3_cfg{}`.
    cfg :: #h3_cfg{},
    peer :: roadrunner_event_handler:peer(),
    %% Pre-generated `request_id`s (hex), sliced 16 characters at a
    %% time and refilled by `roadrunner_conn:generate_request_id/1`.
    req_id_buffer = <<>> :: binary(),
    streams = #{} :: streams(),
    %% Of those, the ones not dispatched yet with more to come: since when
    %% (`erlang:monotonic_time(millisecond)`) the client has had to finish
    %% the part it is sending, its field section and then its body, and
    %% whether the stream holds an in-flight slot (`slot_before_body/4`).
    %% Only a request that takes more than one chunk gets here.
    arriving = #{} :: #{non_neg_integer() => {integer(), boolean()}},
    %% The one timer that checks them (`refuse_unfinished/1`), armed as one
    %% starts to wait unless it is already.
    arrival_timer = undefined :: reference() | undefined,
    %% Worker monitor ref => StreamId, for correlating `'DOWN'`.
    worker_refs = #{} :: #{reference() => non_neg_integer()},
    %% StreamId => worker pid, so a peer reset of a dispatched stream can
    %% be routed to its worker (`{roadrunner_stream_reset, _, _}`).
    worker_pids = #{} :: #{non_neg_integer() => pid()},
    %% Dispatched streams whose response was cancelled (`cancel_response/2`):
    %% released to the QUIC connection once their worker ends
    %% (`release_cancelled/2`), so a write after the reset finds the stream
    %% stopped rather than opening it again.
    cancelled = #{} :: #{non_neg_integer() => []},
    %% Streams released to the QUIC connection (`release_stream/2`) whose
    %% `stream_released` has not come yet: what it sent of them before is
    %% still in the mailbox, and dropped as it is read.
    released = #{} :: #{non_neg_integer() => []},
    %% StreamId => peer-uni-stream state (see `uni_event/4`).
    uni = #{} :: #{non_neg_integer() => uni_state()},
    %% Critical stream roles already claimed, so a duplicate control or
    %% QPACK stream is rejected (RFC 9114 §6.2.1, §7.2.1).
    critical = #{} :: critical_set(),
    %% Our control stream id, set on `connected` — GOAWAY is sent on it.
    control_stream_id = undefined :: non_neg_integer() | undefined,
    %% The QPACK dynamic table the peer's encoder stream fills (RFC 9204
    %% §3.2), bounded by the capacity advertised in our SETTINGS.
    qpack :: roadrunner_qpack_table:t(),
    %% Blocked request streams (RFC 9204 §2.2.1): StreamId => the Required
    %% Insert Count it waits for. The stream's own entry carries a
    %% `blocked` marker too (`block_stream/5`).
    blocked = #{} :: #{non_neg_integer() => pos_integer()},
    %% Our QPACK decoder stream (RFC 9204 §4.2), opened with the first
    %% instruction it carries: the Insert Count Increment for the first
    %% insert, which comes before any section can need acknowledging.
    decoder_stream_id = undefined :: non_neg_integer() | undefined,
    %% Highest client-initiated request stream id accepted, so a drain
    %% GOAWAY can name the first request we will not process.
    last_request_id = 0 :: non_neg_integer(),
    %% Set once a graceful drain starts (RFC 9114 §5.2): the GOAWAY id we
    %% sent. While set, the connection is draining and request streams at
    %% or beyond it are refused. `undefined` means not draining.
    goaway_id = undefined :: non_neg_integer() | undefined,
    %% The `Deadline` of the drain message that started the drain, handed
    %% to every stream worker started while draining (`start_worker/3`).
    %% `undefined` until then.
    drain_deadline = undefined :: integer() | undefined,
    %% The client's SETTINGS_MAX_FIELD_SECTION_SIZE (RFC 9114 §4.2.2), read
    %% off its control stream; `infinity` (the §7.2.4.1 default) until its
    %% SETTINGS arrive or when they leave it out. Each stream worker gets
    %% the value current when it starts and keeps its response within it.
    peer_max_field_section_size = infinity :: roadrunner_stream_worker:peer_limit(),
    %% Requests parked waiting for an in-flight slot, already assembled.
    %% The loop must NOT block waiting: it releases slots by processing
    %% its own workers' `DOWN` messages, so a blocked loop would wait on
    %% something only it can deliver.
    awaiting_slot = #{} :: #{non_neg_integer() => roadrunner_req:request()},
    %% Whether a request ever parked here: the conn's exit then goes through
    %% the slot keeper, which withdraws what it parked before emptying its
    %% cell, so a grant on its way is released rather than lost.
    parked = false :: boolean(),
    %% Per-peer rate-limit guard resolved from proto_opts + peer at conn start
    %% (`undefined` when off). Checked in `dispatch_decoded/5`.
    rate_limit = undefined :: roadrunner_conn:rate_limit_state(),
    %% The `real_ip` trust config when the peer is a trusted proxy, decided
    %% once per connection (`roadrunner_real_ip:peer_trust/2`); `undefined`
    %% otherwise, the common case, so the request path resolves nothing.
    real_ip = undefined :: roadrunner_real_ip:trust()
}).

-doc """
Spawn the connection-owner loop for a freshly accepted QUIC
connection. Called from the QUIC listener's `connection_handler` (in
the listener's process) before ownership is transferred, so the
`max_clients` slot is acquired here, synchronously: on refusal the
connection is closed and `{error, max_clients}` is returned, and the
QUIC listener never transfers ownership to (or `set_owner_sync`s) a
connection we will not serve. On success the loop is spawned unlinked,
so a connection crash never reaches the listener, and it releases the
slot in `terminate/1`.
""".
-spec start(pid(), roadrunner_conn:proto_opts()) ->
    {ok, pid()} | {error, max_clients | no_process}.
start(ConnPid, ProtoOpts) ->
    case roadrunner_conn:try_acquire_slot(ProtoOpts) of
        false ->
            %% Over `max_clients` — refuse before ownership transfer.
            %% `try_acquire_slot/1` already rolled the counter back.
            _ = roadrunner_quic:close(ConnPid, ?H3_NO_ERROR),
            {error, max_clients};
        true ->
            #proto_opts{handler_spawn_opts = SpawnOpts} = ProtoOpts,
            Start = fun() ->
                {ok, proc_lib:spawn_opt(?MODULE, init, [ConnPid, ProtoOpts], SpawnOpts)}
            end,
            Loop = roadrunner_conn:start_process(Start, fun(Pid) -> Pid end, no_process),
            started(Loop, ConnPid, ProtoOpts)
    end.

%% The loop, or, with no process to spare for it, the place given back and the
%% connection closed, as over `max_clients`. Exported for a direct test.
-doc false.
-spec started(pid() | no_process, pid(), roadrunner_conn:proto_opts()) ->
    {ok, pid()} | {error, no_process}.
started(no_process, ConnPid, ProtoOpts) ->
    ok = roadrunner_conn:release_slot(roadrunner_conn:close_opts(ProtoOpts)),
    _ = roadrunner_quic:close(ConnPid, ?H3_NO_ERROR),
    {error, no_process};
started(Loop, _ConnPid, _ProtoOpts) ->
    {ok, Loop}.

-doc false.
-spec init(pid(), roadrunner_conn:proto_opts()) -> ok.
init(Conn, ProtoOpts0) ->
    #proto_opts{listener_name = ListenerName} =
        ProtoOpts = roadrunner_conn:with_slot_cell(ProtoOpts0),
    proc_lib:set_label({roadrunner_conn_loop_http3, ListenerName, Conn}),
    %% The `max_clients` slot was acquired by `start/2` (in the listener
    %% process); it is released in `terminate/1`.
    ok = roadrunner_conn:register_for_drain(self(), ProtoOpts),
    %% Share fate with the QUIC connection process. This loop dying takes the
    %% connection down through the link; the connection dying without a
    %% `closed` event reaches the loop as an `'EXIT'` message, so it still
    %% gives its slots back (`terminate/2`). Only a loop killed outright
    %% leaves them to slot reconciliation, as an h1 or h2 conn does.
    _ = process_flag(trap_exit, true),
    true = link(Conn),
    %% `remote_addr` is set at connection creation, so peername is
    %% available from the start (idle / handshaking states). A connection
    %% whose first datagram closed it can be gone already.
    case while_up(fun roadrunner_quic:peername/1, Conn) of
        {ok, Peer} ->
            %% The state holds requests, which a crash must not print.
            try
                run(Conn, Peer, ProtoOpts)
            catch
                Class:Reason:Stack when ?IS_CRASH(Class, Reason) ->
                    roadrunner_redact:crash(Class, Reason, Stack)
            end;
        {error, closed} ->
            release_conn(ProtoOpts)
    end.

-spec run(pid(), {inet:ip_address(), inet:port_number()}, roadrunner_conn:proto_opts()) -> ok.
run(Conn, Peer, ProtoOpts) ->
    #proto_opts{
        listener_name = ListenerName,
        max_content_length = MaxContentLength,
        http3_max_header_block = MaxHeaderBlock,
        http3_max_field_section_size = MaxFieldSectionSize,
        http3_qpack_max_table_capacity = QpackMaxTableCapacity,
        http3_qpack_blocked_streams = QpackBlockedStreams,
        body_buffering = BodyBuffering,
        max_concurrent_requests = MaxConcReq,
        inflight_counter = InflightCounter,
        slot_cell = SlotCell,
        overload = Overload,
        tls_handshake_timeout = HandshakeTimeout
    } = ProtoOpts,
    ConnSpan = roadrunner_event:listener_accept(ListenerName, Peer),
    _ = erlang:start_timer(HandshakeTimeout, self(), tls_handshake),
    loop(#h3{
        cfg = #h3_cfg{
            conn = Conn,
            proto_opts = ProtoOpts,
            heap_floor = roadrunner_stream_worker:conn_heap_floor(ProtoOpts),
            listener_name = ListenerName,
            conn_info = conn_info(Conn),
            conn_span = ConnSpan,
            max_content_length = MaxContentLength,
            arrival_timeout = roadrunner_conn:arrival_timeout(ProtoOpts),
            qpack_blocked_streams = QpackBlockedStreams,
            body_buffering = BodyBuffering,
            max_header_block = MaxHeaderBlock,
            max_field_section_size = MaxFieldSectionSize,
            max_concurrent_requests = MaxConcReq,
            inflight_counter = InflightCounter,
            slot_cell = SlotCell,
            overload = Overload,
            busy = roadrunner_busy_heap:counter(
                roadrunner_busy_heap:new(ProtoOpts#proto_opts.heap_floor, ?BUSY_HEAP, keep)
            ),
            hibernate_after = roadrunner_conn:hibernate_wait(ProtoOpts)
        },
        peer = Peer,
        qpack = roadrunner_qpack_table:new(QpackMaxTableCapacity),
        rate_limit = roadrunner_conn:resolve_rate_limit(ProtoOpts, Peer),
        real_ip = roadrunner_conn:resolve_real_ip(ProtoOpts, Peer)
    }).

-spec loop(#h3{}) -> ok.
loop(#h3{cfg = #h3_cfg{busy = Busy}} = State) ->
    ok = roadrunner_busy_heap:count(Busy),
    wait(State).

%% Where a hibernated process goes on, without the count: the message that
%% wakes it is counted once it is handled, as any other. Hibernation dropped
%% the `try` of `init/2`.
-doc false.
-spec awake(#h3{}) -> ok.
awake(State) ->
    try
        wait(State)
    catch
        Class:Reason:Stack when ?IS_CRASH(Class, Reason) ->
            roadrunner_redact:crash(Class, Reason, Stack)
    end.

-spec wait(#h3{}) -> ok.
wait(#h3{cfg = #h3_cfg{conn = Conn, busy = Busy, hibernate_after = HibernateAfter}} = State) ->
    receive
        {quic, Conn, {connected, _Info}} ->
            next(send_control_stream(State));
        {quic, Conn, {stream_data, StreamId, Data, Fin}} ->
            next(handle_stream_data(State, StreamId, Data, Fin));
        {quic, Conn, {mark, Mark}} ->
            %% All that came before is dealt with, whatever became of it: the
            %% client's credit for it goes back only now, so one whose frames
            %% or QPACK instructions take this loop longer than they take to
            %% send is held to one window ahead of it, not to what the mailbox
            %% can hold.
            ok = roadrunner_quic:mark(Conn, Mark),
            loop(State);
        {quic, Conn, {stream_reset, StreamId, _ErrorCode}} ->
            next(handle_stream_reset(State, StreamId));
        {quic, Conn, {stop_sending, StreamId, _ErrorCode}} ->
            next(handle_stop_sending(State, StreamId));
        {quic, Conn, {stream_released, StreamId}} ->
            loop(State#h3{released = maps:remove(StreamId, State#h3.released)});
        {quic, Conn, {send_stalled, StreamId}} ->
            loop(send_stalled(State, StreamId));
        {quic, Conn, {peer_changed, Peer}} ->
            loop(peer_changed(State, Peer));
        {quic, Conn, {closed, Reason}} ->
            terminate(State, closed_reason(Reason));
        {'EXIT', _From, Reason} ->
            %% The QUIC connection ended without a `closed` event. The exit
            %% takes it down too, should the signal be anyone else's.
            ok = terminate(State, closed_reason({local, connection_down})),
            exit({shutdown, Reason});
        {'DOWN', MonRef, process, Pid, Reason} ->
            ok = roadrunner_route_keeper:worker_down(Pid),
            loop(handle_worker_down(State, MonRef, Reason));
        {roadrunner_route_slot, _Worker, _Ceiling, _K} = Note ->
            %% A stream worker took a slot of its route's ceiling owned by this
            %% process, without the route's keeper: it is freed on the worker's
            %% `'DOWN'`, which comes after this message. Every receive of this
            %% process that takes a worker's `'DOWN'` must take this message
            %% too, so the two are handled in the order they came
            %% (`roadrunner_route_keeper`).
            ok = roadrunner_route_keeper:noted(Note),
            loop(State);
        {roadrunner_worker_heap, Started, Heap} ->
            #h3{cfg = #h3_cfg{heap_floor = HeapFloor}} = State,
            ok = roadrunner_stream_worker:learn(HeapFloor, Started, Heap),
            loop(State);
        {roadrunner_body_demand, Worker, StreamId} ->
            loop(handle_body_demand(State, Worker, StreamId));
        {roadrunner_body_withdraw, Worker, StreamId} ->
            loop(withdraw_body_demand(State, Worker, StreamId));
        {roadrunner_continue, Worker, StreamId} ->
            loop(handle_continue(State, Worker, StreamId));
        {roadrunner_skip_continue, StreamId} ->
            loop(skip_continue(State, StreamId));
        {roadrunner_slot, StreamId, Outcome} ->
            loop(handle_slot(State, StreamId, Outcome));
        {roadrunner_cancel_stream, StreamId} ->
            loop(cancel_stream(State, StreamId, deadline));
        {timeout, _TRef, unfinished_request} ->
            loop(refuse_unfinished(State#h3{arrival_timer = undefined}));
        {roadrunner_drain, Deadline} ->
            drain(State, Deadline);
        {timeout, _TRef, tls_handshake} ->
            handshake_timeout(State);
        {system, From, Req} ->
            %% Left in the mailbox, it would end every hibernation at once.
            roadrunner_loop_sys:handle_system(Req, From, State, fun loop/1);
        roadrunner_check_heap ->
            ok = roadrunner_busy_heap:check(Busy),
            loop(State)
        %% No catch-all: like the h2 connection loop, the owner uses a
        %% selective receive. The native transport only ever sends it the
        %% `{quic, Conn, Event}` notifications matched above, so an unmatched
        %% message stays queued rather than being silently dropped.
    after HibernateAfter ->
        proc_lib:hibernate(?MODULE, awake, [State])
    end.

%% Go on with what an event left, or end on the error it found.
-spec next(handle_result()) -> ok.
next({close, State, Code, Reason}) -> conn_error(State, Code, Reason);
next(State) -> loop(State).

%% The QUIC connection followed the client to another address (RFC 9000
%% §9), or back to the old one after a failed validation. Requests
%% dispatched from now on report it as their peer, and the per-peer rate
%% limit and the `real_ip` proxy trust are decided again for it, as both
%% depend on the address the requests come from. Requests already
%% dispatched keep the address they saw; the connection's `listener_accept`
%% span keeps the handshake address.
%% The connection queries for HTTP/3: the local address is the listener's
%% UDP socket's and the TLS session the QUIC connection's. The server asks
%% no client certificate over QUIC. A request can outlive its connection
%% (a handler that keeps it), and a query then fails as it does on a closed
%% HTTP/1.1 or HTTP/2 socket, instead of exiting the caller.
-spec conn_info(pid()) -> roadrunner_req:conn_info().
conn_info(Conn) ->
    fun
        (sockname) -> while_up(fun roadrunner_quic:sockname/1, Conn);
        (peercert) -> {error, no_peercert};
        (tls_info) -> while_up(fun roadrunner_quic:tls_info/1, Conn)
    end.

%% Run a call to the QUIC connection that may find it gone. The loop makes
%% all of its calls through this, with nothing to do about a failure: its
%% mailbox holds the `closed` event or the `'EXIT'` that ends it.
-spec while_up(fun((pid()) -> T), pid()) -> T | {error, closed}.
while_up(Call, Conn) ->
    try
        Call(Conn)
    catch
        exit:{quic_conn_down, _} -> {error, closed}
    end.

%% Fire-and-forget writes and aborts on a stream: a connection that is
%% closing, or gone, has no use for them. The connection answers each at once
%% (`roadrunner_quic:queue_data/3`), never once the bytes are out: this loop
%% must not wait on credit only the client can grant, or it reads no more
%% events, enforces no deadline and hears of no drain for as long as the
%% client likes.
-spec send_data(pid(), non_neg_integer(), iodata()) -> ok.
send_data(Conn, StreamId, IoData) ->
    _ = while_up(fun(C) -> roadrunner_quic:queue_data(C, StreamId, IoData) end, Conn),
    ok.

-spec reset_stream(pid(), non_neg_integer(), non_neg_integer()) -> ok.
reset_stream(Conn, StreamId, ErrorCode) ->
    _ = while_up(fun(C) -> roadrunner_quic:reset_stream(C, StreamId, ErrorCode) end, Conn),
    ok.

-spec stop_sending(pid(), non_neg_integer(), non_neg_integer()) -> ok.
stop_sending(Conn, StreamId, ErrorCode) ->
    _ = while_up(fun(C) -> roadrunner_quic:stop_sending(C, StreamId, ErrorCode) end, Conn),
    ok.

-spec peer_changed(#h3{}, {inet:ip_address(), inet:port_number()}) -> #h3{}.
peer_changed(#h3{cfg = #h3_cfg{proto_opts = ProtoOpts}} = State, Peer) ->
    State#h3{
        peer = Peer,
        rate_limit = roadrunner_conn:resolve_rate_limit(ProtoOpts, Peer),
        real_ip = roadrunner_conn:resolve_real_ip(ProtoOpts, Peer)
    }.

%% Open the server control stream and send SETTINGS on the `connected`
%% event (RFC 9114 §6.2.1: each side opens one control stream and sends
%% SETTINGS as its first frame). Ownership transfers in the handshaking
%% state, so `connected` is delivered to this loop exactly once. The
%% control stream stays open (no FIN) for the connection's lifetime.
%%
%% The SETTINGS send is fire-and-forget (`_ =`, as in `start_drain/2`): a
%% peer that closes right after the handshake (e.g. rejecting a field
%% section) leaves the connection draining, so the bytes are dropped. That
%% is an expected race, not a fault — the queued `{closed, _}` event
%% terminates the loop cleanly, so there is nothing to recover and no reason
%% to crash on it.
%%
%% The open itself fails only on the peer's stream limit (RFC 9000 §4.6).
%% RFC 9114 §6.2 says a peer's transport parameters MUST allow at least
%% three unidirectional streams, and the control stream is the first one
%% this server opens, so a refused open means the peer broke that rule:
%% close with H3_GENERAL_PROTOCOL_ERROR (§8.1, no more specific code fits).
%% Waiting for a MAX_STREAMS instead could wait forever, and §6.2 does not
%% oblige the peer to send one. A peer allowing one or two streams is also
%% out of spec, but it leaves room for the control stream and, with two,
%% the QPACK decoder stream (`open_decoder_stream/2`), everything this
%% server opens, so it is served rather than refused.
-spec send_control_stream(#h3{}) -> handle_result().
send_control_stream(#h3{cfg = #h3_cfg{conn = Conn}} = State) ->
    case while_up(fun roadrunner_quic:open_unidirectional_stream/1, Conn) of
        {ok, CtrlStreamId} ->
            send_settings(State, CtrlStreamId);
        {error, stream_limit} ->
            {close, State, ?H3_GENERAL_PROTOCOL_ERROR, ~"peer allows no unidirectional stream"};
        {error, closed} ->
            State
    end.

%% Send the stream-type prefix and SETTINGS on the freshly opened control
%% stream.
-spec send_settings(#h3{}, non_neg_integer()) -> #h3{}.
send_settings(
    #h3{
        cfg = #h3_cfg{
            conn = Conn,
            max_field_section_size = MaxFieldSection,
            qpack_blocked_streams = BlockedStreams
        },
        qpack = Qpack
    } = State,
    CtrlStreamId
) ->
    Prefix = roadrunner_quic_h3_frame:encode_stream_type(control),
    Settings = roadrunner_quic_h3_frame:encode_settings(#{
        qpack_max_table_capacity => roadrunner_qpack_table:max_capacity(Qpack),
        qpack_blocked_streams => BlockedStreams,
        max_field_section_size => MaxFieldSection,
        %% A reserved "GREASE" setting (RFC 9114 §7.2.4.1): an identifier of
        %% the form 0x1f*N+0x21 a conformant peer MUST ignore, sent so peers
        %% that mishandle unknown settings are shaken out early rather than
        %% letting the wire format ossify. The identifier and value are
        %% otherwise arbitrary.
        16#1f21 => 0
    }),
    ok = send_data(Conn, CtrlStreamId, [Prefix, Settings]),
    State#h3{control_stream_id = CtrlStreamId}.

%% `tls_handshake_timeout` after the connection began, whatever its client
%% sent since: one still mid-handshake (no control stream, which opens with
%% `connected`) is closed, as on TLS over TCP, so an unfinished handshake
%% holds its slot no longer than that. The timer is not cancelled when the
%% handshake completes: it fires once and finds the control stream open.
-spec handshake_timeout(#h3{}) -> ok.
handshake_timeout(#h3{control_stream_id = undefined} = State) ->
    close_connection(
        State,
        ?H3_NO_ERROR,
        ~"handshake timeout",
        closed_reason({local, handshake_timeout})
    );
handshake_timeout(State) ->
    loop(State).

%% The listener is draining. A connection still mid-handshake has no
%% control stream for a GOAWAY and no request yet, so it is closed outright
%% (silently: QUIC sends nothing before the handshake keys exist), which
%% frees its slot at once. An established connection drains gracefully:
%% GOAWAY, refuse new requests, let in-flight ones finish, and the QUIC
%% connection closes once their responses are out, ending this loop with
%% `{closed, drained}`. The listener force-exits us at the deadline if a
%% request is still running then.
-spec drain(#h3{}, integer()) -> ok.
drain(#h3{control_stream_id = undefined} = State, _Deadline) ->
    close_connection(State, ?H3_NO_ERROR, ~"graceful shutdown", drained);
drain(State, Deadline) ->
    loop(start_drain(State, Deadline)).

%% Begin a graceful drain (RFC 9114 §5.2): send a GOAWAY on the control
%% stream naming the first request-stream id we will not process
%% (`last_request_id + 4`, the next client-initiated bidirectional id),
%% mark the connection draining so later request streams are refused, and
%% have the QUIC connection close once every response is sent. A repeated
%% drain message changes nothing. Without a control stream there is no
%% connection to wind down: `drain/2` closes one that has not reached
%% `connected` (which opens it), and one that was gone by then has its end in
%% the mailbox.
%%
%% Every stream worker also gets the same `{roadrunner_drain, Deadline}`
%% this loop did. The handler runs in the worker, not here, so this is how
%% a `{loop, ...}` response (an SSE stream, say) learns of the drain and
%% can wind down, as it does on HTTP/1.1, where it runs in the connection
%% process. Every worker gets it, not only loop ones, again as on
%% HTTP/1.1: a worker still in `handle/1` may be about to answer with a
%% loop, and one that is not just leaves it unread. Workers started later
%% get it as they start (`start_worker/3`), and a repeated drain sends
%% nothing, so each worker hears of the drain once.
%%
%% The close waits on the QUIC connection's streams rather than on this
%% loop's workers: every request accepted below the GOAWAY id still owes a
%% response on its stream until its FIN is sent or the stream is reset,
%% whether its worker is running, gone with its bytes held by flow control,
%% or gone with its final write still on the way (that write and the
%% worker's `'DOWN'` go to different processes, so either can come first).
%% A request parked for an in-flight slot, or still being received, owes
%% one too, and so does one blocked on the encoder stream (RFC 9204
%% §2.2.1): it is served once the inserts it waits for arrive, and if they
%% never do, the listener's drain deadline ends the connection, as it does
%% for a request still running. A request at or beyond the GOAWAY id is
%% reset when it arrives, so it holds nothing open.
-spec start_drain(#h3{}, integer()) -> #h3{}.
start_drain(#h3{drain_deadline = Deadline} = State, _Deadline) when is_integer(Deadline) ->
    State;
start_drain(#h3{control_stream_id = undefined} = State, _Deadline) ->
    State;
start_drain(
    #h3{
        cfg = #h3_cfg{conn = Conn},
        control_stream_id = CtrlId,
        last_request_id = LastId,
        worker_pids = WorkerPids
    } = State,
    Deadline
) ->
    GoawayId = LastId + 4,
    ok = send_data(Conn, CtrlId, roadrunner_quic_h3_frame:encode_goaway(GoawayId)),
    _ = while_up(
        fun(C) -> roadrunner_quic:close_when_done(C, ?H3_NO_ERROR, ~"graceful shutdown") end, Conn
    ),
    ok = maps:foreach(
        fun(_StreamId, Pid) ->
            _ = (Pid ! {roadrunner_drain, Deadline}),
            ok
        end,
        WorkerPids
    ),
    State#h3{goaway_id = GoawayId, drain_deadline = Deadline}.

%% Spawn the worker for `StreamId`. A worker started once the drain has
%% begun (a request below the GOAWAY id still being received, or one
%% parked for an in-flight slot) gets the drain message right away, as
%% the workers already running did in `start_drain/2`.
-spec start_worker(#h3{}, non_neg_integer(), roadrunner_req:request()) -> {pid(), reference()}.
start_worker(
    #h3{
        cfg = #h3_cfg{conn = Conn, proto_opts = ProtoOpts, heap_floor = HeapFloor},
        peer_max_field_section_size = PeerLimit,
        drain_deadline = Deadline
    },
    StreamId,
    Req
) ->
    {WorkerPid, _MonRef} =
        Worker = roadrunner_http3_stream_worker:start(
            Conn,
            StreamId,
            Req,
            ProtoOpts,
            PeerLimit,
            roadrunner_stream_worker:heap_floor(HeapFloor, StreamId, h3)
        ),
    _ =
        case Deadline of
            undefined -> ok;
            _ -> WorkerPid ! {roadrunner_drain, Deadline}
        end,
    Worker.

%% Track the highest request stream id accepted, for the drain GOAWAY id.
-spec note_request_id(#h3{}, non_neg_integer()) -> #h3{}.
note_request_id(#h3{last_request_id = Last} = State, StreamId) when StreamId > Last ->
    State#h3{last_request_id = StreamId};
note_request_id(State, _StreamId) ->
    State.

%% What an event leaves of the loop: its state, or an error that closes the
%% connection (RFC 9114 §8) with the state as it stood by then. The event may
%% have started a handler before it, which the loop then ends knowing of
%% (`hand_off_slots/1`).
-type handle_result() :: #h3{} | {close, #h3{}, non_neg_integer(), binary()}.

-spec handle_stream_data(#h3{}, non_neg_integer(), binary(), boolean()) -> handle_result().
handle_stream_data(State, StreamId, Data, Fin) ->
    case StreamId rem 4 of
        %% Client-initiated bidirectional stream — an HTTP/3 request.
        0 ->
            handle_request_stream(State, StreamId, Data, Fin);
        %% Client-initiated unidirectional (control / QPACK / push /
        %% unknown) — demultiplexed by stream type (RFC 9114 §6.2).
        2 ->
            handle_uni_stream(State, StreamId, Data, Fin)
        %% Server-initiated ids (1, 3) only carry data this side writes,
        %% so inbound `stream_data` for one cannot occur.
    end.

-spec handle_request_stream(#h3{}, non_neg_integer(), binary(), boolean()) -> handle_result().
handle_request_stream(#h3{released = Released} = State, StreamId, _Data, _Fin) when
    is_map_key(StreamId, Released)
->
    State;
handle_request_stream(#h3{goaway_id = GoawayId} = State, StreamId, _Data, _Fin) when
    is_integer(GoawayId), StreamId >= GoawayId
->
    %% RFC 9114 §5.2: a request stream opened at or beyond the GOAWAY id
    %% will not be processed — reject it with H3_REQUEST_REJECTED.
    reset_and_drop(State, StreamId, ?H3_REQUEST_REJECTED);
handle_request_stream(State0, StreamId, Data, Fin) ->
    #h3{streams = Streams} = State = note_request_id(State0, StreamId),
    Stream0 =
        case Streams of
            #{StreamId := Stream} -> Stream;
            _ -> new_request_stream(State#h3.cfg#h3_cfg.max_content_length)
        end,
    case Stream0 of
        discarding ->
            %% The stream was already answered (413). Residual in-flight
            %% body must be ignored — it is continued body on an answered
            %% request, NOT a new header-less request, so it must not trip
            %% the DATA-before-HEADERS check or re-trigger a 413. The
            %% marker is freed when the client finishes (FIN) or resets
            %% the stream, so it never outlives the stream.
            case Fin of
                true -> State#h3{streams = maps:remove(StreamId, Streams)};
                false -> State
            end;
        #h3_stream{manual = true, body_error = Error} when Error =/= undefined ->
            %% A manual-mode body that cannot be read (over its cap): what
            %% still comes is dropped, its credit kept, so the client soon
            %% stops; the worker answers, and its exit ends the stream.
            State#h3{streams = Streams#{StreamId := Stream0#h3_stream{fin = Fin}}};
        #h3_stream{blocked = {_, _, _}} ->
            blocked_in(State, StreamId, Stream0, Data, Fin);
        #h3_stream{} ->
            request_frames(State, StreamId, Stream0, Data, byte_size(Data), Fin)
    end.

%% Read a request stream's frames on from `Bytes`, `Received` of them not
%% counted before. A stream the encoder stream unblocks comes back here with
%% everything it held (`resume/2`).
-spec request_frames(
    #h3{}, non_neg_integer(), #h3_stream{}, binary(), non_neg_integer(), boolean()
) ->
    handle_result().
request_frames(
    #h3{cfg = #h3_cfg{proto_opts = ProtoOpts, max_header_block = MaxHdrBlock}} = State,
    StreamId,
    Stream0,
    Bytes,
    Received,
    Fin
) ->
    case decode_request_frames(Bytes, Stream0, ProtoOpts, MaxHdrBlock, State#h3.qpack) of
        {ok, Stream1} ->
            frames_in(State, StreamId, Stream0, Stream1, Received, Fin);
        {ok, Stream1, {section_ack, Ric}} ->
            %% Trailers that used the dynamic table were decoded, and are
            %% acknowledged like any other section.
            State1 = section_acknowledged(State, StreamId, Ric),
            frames_in(State1, StreamId, Stream0, Stream1, Received, Fin);
        {malformed_trailers, 0} ->
            malformed_trailers(State, StreamId, Stream0, Fin);
        {malformed_trailers, Ric} ->
            malformed_trailers(section_acknowledged(State, StreamId, Ric), StreamId, Stream0, Fin);
        {blocked, Ric, Stream1} ->
            %% The frames before the blocked section are applied as usual,
            %% the stream's FIN still to come after it.
            blocked_after(
                frames_in(State, StreamId, Stream0, Stream1, Received, false), StreamId, Ric, Fin
            );
        too_large when Stream0#h3_stream.manual ->
            body_over_cap(State, StreamId, Stream0, Fin);
        too_large ->
            refuse_request(State, StreamId, Fin, 413, ~"Payload Too Large");
        headers_too_large when Stream0#h3_stream.manual ->
            %% Trailers over the cap, the handler at work on its answer.
            malformed_trailers(State, StreamId, Stream0, Fin);
        headers_too_large ->
            refuse_request(State, StreamId, Fin, 431, ~"Request Header Fields Too Large");
        {conn_error, Code, Reason} ->
            {close, State, Code, Reason}
    end.

%% A request whose trailers carry a pseudo-header is malformed (RFC 9114
%% §4.1.2, §4.3): its stream is reset, and a worker reading its body told.
-spec malformed_trailers(#h3{}, non_neg_integer(), #h3_stream{}, boolean()) -> #h3{}.
malformed_trailers(State, StreamId, #h3_stream{manual = false}, _Fin) ->
    reset_and_drop(State, StreamId, ?H3_MESSAGE_ERROR);
malformed_trailers(#h3{streams = Streams} = State, StreamId, Stream, Fin) ->
    ok = roadrunner_conn:send_body_error(Stream#h3_stream.reader, StreamId, closed),
    Ended = Stream#h3_stream{reader = undefined, fin = Fin},
    reset_and_drop(
        State#h3{streams = Streams#{StreamId := Ended}}, StreamId, ?H3_MESSAGE_ERROR
    ).

%% A field section on the stream (its request headers, or its trailers)
%% needs inserts the encoder stream has not brought yet, and the frames
%% before it are in. The stream blocks on it, unless those frames already
%% ended the request (refused, or reset as malformed). A refused one whose
%% FIN came with them has nothing more to discard.
-spec blocked_after(handle_result(), non_neg_integer(), pos_integer(), boolean()) ->
    handle_result().
blocked_after(#h3{streams = Streams} = State, StreamId, Ric, Fin) ->
    case Streams of
        #{StreamId := discarding} when Fin ->
            State#h3{streams = maps:remove(StreamId, Streams)};
        #{StreamId := discarding} ->
            State;
        #{StreamId := Stream} ->
            block_stream(State, StreamId, Stream, Ric, Fin);
        _ ->
            State
    end;
blocked_after({close, _, _, _} = Close, _StreamId, _Ric, _Fin) ->
    Close.

%% The stream is blocked (RFC 9204 §2.2.1) until the inserts arrive, `buf`
%% holding its frames from the section it waits on. One more blocked
%% stream than the SETTINGS_QPACK_BLOCKED_STREAMS this side advertised is
%% QPACK_DECOMPRESSION_FAILED (§2.1.2). The stream's `blocked` marker holds
%% the Required Insert Count, whether its FIN came, and how many bytes
%% arrived after it blocked, which a manual-mode stream counts toward the
%% credit it gives back only once it is unblocked: until then they stay in
%% its flow-control window, as §2.2.1 asks.
-spec block_stream(#h3{}, non_neg_integer(), #h3_stream{}, pos_integer(), boolean()) ->
    handle_result().
block_stream(
    #h3{cfg = #h3_cfg{qpack_blocked_streams = Max}, blocked = Blocked, streams = Streams} = State,
    StreamId,
    Stream,
    Ric,
    Fin
) when map_size(Blocked) < Max ->
    blocked_bytes(
        State#h3{
            blocked = Blocked#{StreamId => Ric},
            streams = Streams#{StreamId => Stream#h3_stream{blocked = {Ric, Fin, 0}}}
        },
        StreamId
    );
block_stream(State, _StreamId, _Stream, _Ric, _Fin) ->
    {close, State, ?H3_QPACK_DECOMPRESSION_FAILED, ~"too many QPACK blocked streams"}.

%% More of a blocked stream, held unread behind the section it waits on.
-spec blocked_in(#h3{}, non_neg_integer(), #h3_stream{}, binary(), boolean()) -> #h3{}.
blocked_in(
    #h3{streams = Streams} = State,
    StreamId,
    #h3_stream{buf = Buf, blocked = {Ric, _Fin, Held}} = Stream,
    Data,
    Fin
) ->
    Held1 = Held + byte_size(Data),
    Stream1 = Stream#h3_stream{buf = <<Buf/binary, Data/binary>>, blocked = {Ric, Fin, Held1}},
    blocked_bytes(State#h3{streams = Streams#{StreamId := Stream1}}, StreamId).

%% What a blocked stream may hold. A manual-mode stream gives back no QUIC
%% credit, until it is unblocked, for what arrives while it is blocked, so
%% its window bounds what it takes in then, on top of what came before the
%% block. An
%% auto-mode stream's credit comes back as its bytes are read in, so it is
%% bounded here: by its body cap plus two field sections' worth (the
%% request's and its trailers'), frame headers counted. Its route, which
%% may allow a larger body, cannot be known before its headers are
%% decoded, so past that it is refused as a body over the listener's cap.
-spec blocked_bytes(#h3{}, non_neg_integer()) -> #h3{}.
blocked_bytes(#h3{cfg = #h3_cfg{body_buffering = manual}} = State, _StreamId) ->
    State;
blocked_bytes(
    #h3{cfg = #h3_cfg{max_header_block = MaxHdrBlock}, streams = Streams} = State, StreamId
) ->
    #{
        StreamId := #h3_stream{
            buf = Buf, body_len = Len, body_cap = Cap, blocked = {_, Fin, _}
        }
    } = Streams,
    case byte_size(Buf) + Len > Cap + 2 * MaxHdrBlock of
        false ->
            State;
        true ->
            #h3{streams = #{StreamId := Stream}} = State1 = forget_blocked(State, StreamId),
            case Stream#h3_stream.manual of
                %% Trailers of a request no route answers, its worker at work.
                true -> body_over_cap(State1, StreamId, Stream, Fin);
                false -> refuse_request(State1, StreamId, Fin, 413, ~"Payload Too Large")
            end
    end.

%% A stream going away is not blocked any more, if it was.
-spec not_blocked(#h3{}, non_neg_integer()) -> #h3{}.
not_blocked(#h3{blocked = Blocked} = State, StreamId) when is_map_key(StreamId, Blocked) ->
    forget_blocked(State, StreamId);
not_blocked(State, _StreamId) ->
    State.

%% A stream that is no longer blocked leaves the blocked set and loses its
%% `blocked` marker, and what it held with it.
-spec forget_blocked(#h3{}, non_neg_integer()) -> #h3{}.
forget_blocked(#h3{blocked = Blocked, streams = Streams} = State, StreamId) ->
    #{StreamId := Stream} = Streams,
    State#h3{
        blocked = maps:remove(StreamId, Blocked),
        streams = Streams#{StreamId := Stream#h3_stream{blocked = undefined, buf = <<>>}}
    }.

%% Inserts just arrived: every blocked stream whose Required Insert Count
%% they reach is read now, in stream order, as if all it held had just
%% arrived (RFC 9204 §2.2.1). One may block again, on its trailers.
-spec unblock(handle_result()) -> handle_result().
unblock(#h3{blocked = Blocked} = State) when map_size(Blocked) =:= 0 ->
    State;
unblock(#h3{blocked = Blocked, qpack = Table} = State) ->
    Inserted = roadrunner_qpack_table:insert_count(Table),
    resume(State, lists:sort([StreamId || StreamId := Ric <- Blocked, Ric =< Inserted]));
unblock({close, _, _, _} = Close) ->
    Close.

-spec resume(handle_result(), [non_neg_integer()]) -> handle_result().
resume({close, _, _, _} = Close, _StreamIds) ->
    Close;
resume(State, []) ->
    State;
resume(#h3{streams = Streams} = State, [StreamId | Rest]) ->
    #{StreamId := #h3_stream{buf = Buf, blocked = {_Ric, Fin, Held}}} = Streams,
    #h3{streams = #{StreamId := Stream}} = State1 = forget_blocked(State, StreamId),
    resume(request_frames(State1, StreamId, Stream, Buf, Held, Fin), Rest).

%% A request stream's frames from this chunk are applied: a body read by a
%% manual-mode worker takes them, the stream's FIN dispatches the request,
%% and otherwise the request waits for the rest of its body. A FIN inside a
%% frame is a connection error (RFC 9114 §7.1): what came of a cut DATA
%% frame must never pass for a whole body.
-spec frames_in(
    #h3{}, non_neg_integer(), #h3_stream{}, #h3_stream{}, non_neg_integer(), boolean()
) ->
    handle_result().
frames_in(State, _StreamId, _Stream0, #h3_stream{partial = Partial}, _Received, true) when
    Partial =/= <<>>
->
    {close, State, ?H3_FRAME_ERROR, ~"stream ended inside a frame"};
frames_in(#h3{streams = Streams} = State, StreamId, Stream0, Stream1, Received, Fin) ->
    %% The stream with this chunk counted, which `await_body/4` stores
    %% again once it decodes the headers.
    Stream2 = unreleased(Stream1, Received, State),
    State1 = State#h3{streams = Streams#{StreamId => Stream2}},
    case {Stream2, Fin} of
        {#h3_stream{manual = true}, _} -> body_in(State1, StreamId, Fin);
        {_, true} -> dispatch_request(State1, StreamId);
        {_, false} -> await_body(arriving(State1, StreamId), StreamId, Stream0, Stream2)
    end.

%% A request with more to come than this chunk: it has `arrival_timeout`
%% from its first one to bring its whole field section.
-spec arriving(#h3{}, non_neg_integer()) -> #h3{}.
arriving(#h3{arriving = Arriving} = State, StreamId) when is_map_key(StreamId, Arriving) ->
    State;
arriving(State, StreamId) ->
    arrival_began(State, StreamId, false).

%% The client has `arrival_timeout` from now for what comes next, the
%% stream holding an in-flight slot already or not (`Slot`).
-spec arrival_began(#h3{}, non_neg_integer(), boolean()) -> #h3{}.
arrival_began(#h3{arriving = Arriving} = State, StreamId, Slot) ->
    Now = erlang:monotonic_time(millisecond),
    arm_arrival_timer(State#h3{arriving = Arriving#{StreamId => {Now, Slot}}}).

-spec arm_arrival_timer(#h3{}) -> #h3{}.
arm_arrival_timer(
    #h3{cfg = #h3_cfg{arrival_timeout = Timeout}, arrival_timer = undefined} = State
) ->
    State#h3{arrival_timer = start_arrival_timer(Timeout)};
arm_arrival_timer(State) ->
    State.

-spec start_arrival_timer(non_neg_integer()) -> reference().
start_arrival_timer(Timeout) ->
    erlang:start_timer(Timeout, self(), unfinished_request).

%% A stream that stops arriving, however it does, gives back the in-flight
%% slot it took for its body, unless its worker takes it over
%% (`dispatch_with_slot/3`).
-spec settled(#h3{}, non_neg_integer()) -> #h3{}.
settled(#h3{arriving = Arriving} = State, StreamId) ->
    case Arriving of
        #{StreamId := {_Since, true}} ->
            give_back_slot(State#h3{arriving = maps:remove(StreamId, Arriving)});
        #{StreamId := {_Since, false}} ->
            State#h3{arriving = maps:remove(StreamId, Arriving)};
        #{} ->
            State
    end.

%% The arrival timer fired. A request still not whole after
%% `arrival_timeout` is answered 408, as on HTTP/1.1, and the rest of it
%% discarded: what else the client sends (a PING, another stream) gives it
%% no more time. Only that stream ends, its field section unfinished or
%% waiting on QPACK inserts included, as no stream holds up another here.
%% The timer is armed again for the next request to run out. A body a
%% handler reads (`manual` mode) has its read's deadline instead.
-spec refuse_unfinished(#h3{}) -> #h3{}.
refuse_unfinished(#h3{cfg = #h3_cfg{arrival_timeout = Timeout}, arriving = Arriving} = State) ->
    Now = erlang:monotonic_time(millisecond),
    Left = #{StreamId => Since + Timeout - Now || StreamId := {Since, _Slot} <- Arriving},
    Expired = [StreamId || StreamId := StreamLeft <- Left, StreamLeft =< 0],
    State1 = lists:foldl(fun refuse_late/2, State, Expired),
    case [StreamLeft || _StreamId := StreamLeft <- Left, StreamLeft > 0] of
        [] -> State1;
        Waiting -> State1#h3{arrival_timer = start_arrival_timer(lists:min(Waiting))}
    end.

-spec refuse_late(non_neg_integer(), #h3{}) -> #h3{}.
refuse_late(StreamId, #h3{streams = Streams} = State) ->
    %% One blocked on QPACK inserts may have its FIN in already.
    Fin =
        case Streams of
            #{StreamId := #h3_stream{blocked = {_Ric, BlockedFin, _Held}}} -> BlockedFin;
            #{StreamId := #h3_stream{}} -> false
        end,
    refuse_request(not_blocked(State, StreamId), StreamId, Fin, 408, ~"Request Timeout").

%% Take the in-flight slot of a request whose body the loop is about to
%% buffer, as its headers come in, so `max_concurrent_requests` bounds the
%% bodies held as well as the handlers, and one over it is refused before it
%% sends its body, as on HTTP/2. A request no route answers would hold a slot
%% for a body nobody reads: its 404 or 405 goes out now instead, from a
%% worker started as in manual mode, and its body is discarded. In queue mode
%% a request waits for its slot with its body in hand, so it asks for one
%% only then (`dispatch_with_slot/3`).
-spec slot_before_body(#h3{}, non_neg_integer(), #h3_stream{}, boolean()) -> handle_result().
slot_before_body(
    #h3{cfg = #h3_cfg{max_concurrent_requests = infinity}} = State, StreamId, _Stream, Continue
) ->
    body_arriving(State, StreamId, false, Continue);
slot_before_body(#h3{cfg = #h3_cfg{overload = Overload}} = State, StreamId, _Stream, Continue) when
    element(1, Overload) =:= queue
->
    body_arriving(State, StreamId, false, Continue);
slot_before_body(
    #h3{cfg = #h3_cfg{proto_opts = #proto_opts{dispatch = Dispatch}}} = State,
    StreamId,
    #h3_stream{request = Req} = Stream,
    Continue
) ->
    case roadrunner_conn:resolve_handler(Dispatch, Req) of
        {ok, _Handler, _Bindings, _Pipeline, _State, _Limits} ->
            case acquire_slot(State, StreamId) of
                true ->
                    body_arriving(State, StreamId, true, Continue);
                false ->
                    ok = count_request(State),
                    ok = throttle_stream(State),
                    reset_and_drop(State, StreamId, ?H3_REQUEST_REJECTED);
                {shed, RetryAfter} ->
                    ok = count_request(State),
                    ok = throttle_stream(State),
                    refuse_arriving(State, StreamId, 503, RetryAfter)
            end;
        _Unanswered ->
            ok = count_request(State),
            State1 = reading(State, StreamId, Stream#h3_stream.declared, Continue),
            dispatch_with_slot(State1, StreamId, with_body(Req, reading, StreamId, State1))
    end.

%% Wait for the body of an admitted request, asked for with a 100 when the
%% client waits for one. It has `arrival_timeout` to arrive.
-spec body_arriving(#h3{}, non_neg_integer(), boolean(), boolean()) -> #h3{}.
body_arriving(State, StreamId, Slot, true) ->
    send_continue(arrival_began(State, StreamId, Slot), StreamId);
body_arriving(State, StreamId, Slot, false) ->
    arrival_began(State, StreamId, Slot).

-spec acquire_slot(#h3{}, non_neg_integer()) -> boolean() | queued | {shed, pos_integer()}.
acquire_slot(#h3{cfg = Cfg}, StreamId) ->
    roadrunner_conn:acquire_request_slot(
        Cfg#h3_cfg.max_concurrent_requests,
        Cfg#h3_cfg.inflight_counter,
        Cfg#h3_cfg.slot_cell,
        Cfg#h3_cfg.overload,
        StreamId
    ).

%% Count a request, whatever answers it from here on.
-spec count_request(#h3{}) -> ok.
count_request(#h3{cfg = #h3_cfg{proto_opts = #proto_opts{requests_counter = Counter}}}) ->
    atomics:add(Counter, 1, 1).

%% A request whose body is still to come. When its HEADERS frame has just
%% arrived, the field section is decoded now rather than at dispatch, so a
%% request expecting `100-continue` gets the immediate answer RFC 9110
%% §10.1.1 requires (HTTP/3 being "HTTP/1.1 or later") instead of leaving
%% the client to time out its wait. It is decoded once either way: the
%% stream keeps the headers for dispatch. A body that already outgrew the
%% listener's cap in the same chunk had them decoded for its route
%% (`raise_body_cap/4`).
-spec await_body(#h3{}, non_neg_integer(), #h3_stream{}, #h3_stream{}) -> handle_result().
await_body(
    State,
    StreamId,
    #h3_stream{header_block = undefined},
    #h3_stream{header_block = Block, headers = undefined} = Stream1
) when
    is_binary(Block)
->
    case decode_section(State, StreamId, Block) of
        {ok, Headers, State1} ->
            Streams = State1#h3.streams,
            Decoded = Stream1#h3_stream{
                headers = Headers, headers_at = erlang:monotonic_time(millisecond)
            },
            State2 = State1#h3{streams = Streams#{StreamId := Decoded}},
            answer_expectation(State2, StreamId, Headers);
        {conn_error, Code, Reason} ->
            {close, State, Code, Reason}
    end;
await_body(
    State, StreamId, #h3_stream{header_block = undefined}, #h3_stream{headers = Headers}
) when
    is_list(Headers)
->
    answer_expectation(State, StreamId, Headers);
await_body(State, _StreamId, _Stream0, _Stream1) ->
    State.

%% A request with its headers in and a body to come. In manual mode it is
%% dispatched now, its worker reading the body, and a 100 Continue it asks
%% for goes out on the first read. In auto mode the loop buffers the body,
%% once it has settled everything it can from the headers.
-spec answer_expectation(#h3{}, non_neg_integer(), roadrunner_http:headers()) -> handle_result().
answer_expectation(#h3{cfg = #h3_cfg{body_buffering = auto}} = State, StreamId, Headers) ->
    request_arriving(State, StreamId, Headers);
answer_expectation(State, StreamId, Headers) ->
    case expected(State, StreamId, Headers) of
        {refused, State1} -> State1;
        Answer -> dispatch_reading(State, StreamId, Headers, Answer =:= continue)
    end.

%% RFC 9110 §10.1.1: whether the request asks for a 100 Continue, or was
%% refused for what it declares: a 413 when its `content-length` is already
%% over its route's body cap, the status the body would earn anyway.
-spec expected(#h3{}, non_neg_integer(), roadrunner_http:headers()) ->
    none | continue | {refused, #h3{}}.
expected(
    #h3{cfg = #h3_cfg{proto_opts = ProtoOpts, max_content_length = MaxLen}} = State,
    StreamId,
    Headers
) ->
    case roadrunner_conn:expect_answer(ProtoOpts, Headers, MaxLen) of
        too_large ->
            {refused, refuse_request(State, StreamId, false, 413, ~"Payload Too Large")};
        malformed ->
            {refused, reset_and_drop(State, StreamId, ?H3_MESSAGE_ERROR)};
        Answer ->
            Answer
    end.

%% An auto-mode request whose body is still to come is taken as far as its
%% headers allow before any of the body is held, in the order a request
%% without one is: checked and built, charged to its client's rate, answered
%% if it expects something, and given its in-flight slot
%% (`slot_before_body/4`). Charged first, a client over its rate cannot fill
%% the ceiling with uploads it never finishes. Whatever ends it later (a 408,
%% a reset), it stays charged. The built request waits on the stream for its
%% body (`dispatch_request/2`).
-spec request_arriving(#h3{}, non_neg_integer(), roadrunner_http:headers()) -> handle_result().
request_arriving(
    #h3{cfg = #h3_cfg{max_field_section_size = MaxSize}, streams = Streams} = State,
    StreamId,
    Headers
) ->
    Declared = roadrunner_http:request_content_length(Headers),
    case roadrunner_http:header_list_size(Headers) > MaxSize of
        true ->
            refuse_request(State, StreamId, false, 431, ~"Request Header Fields Too Large");
        false when Declared =:= error ->
            reset_and_drop(State, StreamId, ?H3_MESSAGE_ERROR);
        false ->
            #{StreamId := Stream} = Streams,
            case new_request(State, Headers, reading, headers_at(Stream)) of
                {{ok, Req}, State1} ->
                    Arriving = Stream#h3_stream{
                        header_block = <<>>,
                        headers = roadrunner_conn:kept_headers(Headers),
                        request = Req,
                        declared = Declared
                    },
                    charge_arriving(
                        State1#h3{streams = Streams#{StreamId := Arriving}}, StreamId, Headers, Req
                    );
                {{error, Reason}, State1} when
                    Reason =:= not_implemented; Reason =:= unsupported_expectation
                ->
                    Status = roadrunner_conn:parse_error_status(Reason),
                    refuse_request(State1, StreamId, false, Status, [], ~"");
                {{error, _}, State1} ->
                    reset_and_drop(State1, StreamId, ?H3_MESSAGE_ERROR)
            end
    end.

-spec charge_arriving(
    #h3{}, non_neg_integer(), roadrunner_http:headers(), roadrunner_req:request()
) -> handle_result().
charge_arriving(
    #h3{cfg = #h3_cfg{listener_name = ListenerName}, rate_limit = RateLimit, streams = Streams} =
        State,
    StreamId,
    Headers,
    Req
) ->
    #{StreamId := Stream} = Streams,
    case roadrunner_conn:rate_limit(RateLimit, Req, ListenerName) of
        allow ->
            case expected(State, StreamId, Headers) of
                {refused, State1} -> State1;
                Answer -> slot_before_body(State, StreamId, Stream, Answer =:= continue)
            end;
        {deny, RetryAfter} ->
            ok = count_request(State),
            refuse_arriving(State, StreamId, 429, RetryAfter);
        listener_gone ->
            ok = count_request(State),
            refuse_gone(State, StreamId)
    end.

%% A request refused with its body still to come, to be tried again later.
-spec refuse_arriving(#h3{}, non_neg_integer(), 429 | 503, pos_integer()) -> #h3{}.
refuse_arriving(State, StreamId, Status, RetryAfter) ->
    Headers = [{~"retry-after", integer_to_binary(RetryAfter)}],
    refuse_request(State, StreamId, false, Status, Headers, ~"").

%% The interim `100 (Continue)`: a HEADERS frame with `:status` alone and
%% no FIN, the final response following on the same stream, behind it when the
%% client's credit holds the 100 back.
-spec send_continue(#h3{}, non_neg_integer()) -> #h3{}.
send_continue(State, StreamId) ->
    Continue = roadrunner_quic_h3_frame:encode_headers(
        roadrunner_qpack:encode([{~":status", ~"100"}])
    ),
    ok = send_data(State#h3.cfg#h3_cfg.conn, StreamId, Continue),
    State.

%% Answer a request refused before dispatch: 413 for a body over its cap,
%% 431 for an oversized field section, 408 for one that took too long, 503
%% for one shed before its body, with a QPACK Stream Cancellation (RFC 9204
%% §4.4.2). A client still sending (no FIN yet) is asked to stop, and the
%% stream becomes `discarding`, with nothing kept of what came, so residual
%% body is dropped rather than mistaken for a new request; its FIN or reset
%% frees the marker. When the FIN came with this chunk, nothing more arrives
%% on the stream, so it is dropped now: a marker would never be freed.
-spec refuse_request(
    #h3{}, non_neg_integer(), boolean(), roadrunner_http:status(), binary()
) -> #h3{}.
refuse_request(State, StreamId, Fin, Status, Body) ->
    Headers = [{~"content-type", ~"text/plain"}],
    refuse_request(State, StreamId, Fin, Status, Headers, Body).

-spec refuse_request(
    #h3{},
    non_neg_integer(),
    boolean(),
    roadrunner_http:status(),
    roadrunner_http:headers(),
    binary()
) -> #h3{}.
refuse_request(State0, StreamId, Fin, Status, Headers, Body) ->
    #h3{cfg = #h3_cfg{conn = Conn}, streams = Streams} = State = settled(State0, StreamId),
    ok = roadrunner_http3_stream_worker:send_buffered(Conn, StreamId, Status, Headers, Body),
    %% Its field section may never be decoded (a 431's, a 413's on a
    %% single-handler listener), and trailers may still come.
    ok = stream_cancellation(State, StreamId),
    case Fin of
        true ->
            drop_stream(State, StreamId);
        false ->
            ok = stop_sending(Conn, StreamId, ?H3_NO_ERROR),
            State#h3{streams = Streams#{StreamId => discarding}}
    end.

%% Dispatch a manual-mode request whose body is still to come: its worker
%% starts now and reads the body as it asks (`handle_body_demand/3`), the
%% stream's QUIC credit given back with each delivery (`deliver/3`) and,
%% once it is `?WAITING_RELEASE` bytes or more, as the worker waits on
%% bytes it cannot read (`reader_waits/3`: frames that carry no body). A
%% stream so holds at most one window past what its worker has read, plus
%% the trailers it is still receiving, and a window more while they wait on
%% QPACK inserts. A 100 Continue the client holds its body back for
%% (`ContinueOwed`) goes out on the first ask. A malformed `content-length`
%% is a malformed request.
-spec dispatch_reading(#h3{}, non_neg_integer(), roadrunner_http:headers(), boolean()) ->
    handle_result().
dispatch_reading(State, StreamId, Headers, ContinueOwed) ->
    Declared = roadrunner_http:request_content_length(Headers),
    #h3{streams = #{StreamId := Reading}} =
        State1 = reading(State, StreamId, Declared, ContinueOwed),
    case Declared of
        error -> reset_and_drop(State1, StreamId, ?H3_MESSAGE_ERROR);
        _ -> dispatch_headers(State1, StreamId, Reading, Headers)
    end.

%% The stream's body is for its worker to read from here on, whatever the
%% listener's mode: its DATA and trailers go by this flag.
-spec reading(
    #h3{}, non_neg_integer(), none | error | {ok, non_neg_integer()}, boolean()
) -> #h3{}.
reading(#h3{streams = Streams} = State, StreamId, Declared, ContinueOwed) ->
    #{StreamId := #h3_stream{headers = Headers} = Stream} = Streams,
    Reading = Stream#h3_stream{
        header_block = <<>>,
        headers = roadrunner_conn:kept_headers(Headers),
        manual = true,
        reader = undefined,
        continue_owed = ContinueOwed,
        body_error = undefined,
        declared = Declared,
        fin = false,
        request = undefined
    },
    State#h3{streams = Streams#{StreamId := Reading}}.

%% Count a chunk's raw bytes toward what a manual-mode stream hands back to
%% QUIC flow control once its worker reads them (`deliver/3`) or waits on
%% them (`reader_waits/3`).
-spec unreleased(#h3_stream{}, non_neg_integer(), #h3{}) -> #h3_stream{}.
unreleased(#h3_stream{unreleased = Unreleased} = Stream, Received, #h3{
    cfg = #h3_cfg{body_buffering = manual}
}) ->
    Stream#h3_stream{unreleased = Unreleased + Received};
unreleased(Stream, _Received, _State) ->
    Stream.

%% DATA, or the FIN ending it, for a dispatched manual-mode stream, `body`
%% already holding it. A body that outruns its declared `content-length`, or
%% ends short of it, is malformed (RFC 9114 §4.1.2): the read fails and the
%% stream is reset. Otherwise the worker waiting for DATA gets it now, or it
%% waits for the worker's next ask.
-spec body_in(#h3{}, non_neg_integer(), boolean()) -> #h3{}.
body_in(#h3{streams = Streams} = State, StreamId, Fin) ->
    #{
        StreamId := #h3_stream{body_len = Len, declared = Declared, reader = Reader} = Stream
    } = Streams,
    Stream1 = Stream#h3_stream{fin = Fin},
    case roadrunner_http:body_length_fits(Declared, Len, Fin) of
        false ->
            ok = roadrunner_conn:send_body_error(Reader, StreamId, closed),
            Ended = Stream1#h3_stream{reader = undefined},
            reset_and_drop(
                State#h3{streams = Streams#{StreamId := Ended}}, StreamId, ?H3_MESSAGE_ERROR
            );
        true when is_pid(Reader) ->
            deliver(State, StreamId, Stream1);
        true ->
            State#h3{streams = Streams#{StreamId := Stream1}}
    end.

%% Hand a manual-mode stream's received DATA to its waiting worker, `Fin`
%% marking the body's end, and, before the body's end, give back the QUIC
%% credit of the raw bytes counted so far (`unreleased`), those of a frame
%% still arriving included; bytes taken in while the stream waits on QPACK
%% inserts count only from `resume/2`.
-spec deliver(#h3{}, non_neg_integer(), #h3_stream{}) -> #h3{}.
deliver(
    #h3{cfg = #h3_cfg{conn = Conn}, streams = Streams} = State,
    StreamId,
    #h3_stream{reader = Reader, body = Body, fin = Fin, unreleased = Unreleased} = Stream
) ->
    %% The credit goes back first, so it is already queued at the QUIC
    %% connection by the time the worker, and whatever it tells the client,
    %% sees the DATA.
    ok =
        case Fin orelse Unreleased =:= 0 of
            true -> ok;
            false -> roadrunner_quic:consumed(Conn, StreamId, Unreleased)
        end,
    ok = roadrunner_conn:send_body(Reader, StreamId, Body, Fin),
    Delivered = Stream#h3_stream{body = [], reader = undefined, unreleased = 0},
    State#h3{streams = Streams#{StreamId := Delivered}}.

%% A manual-mode body past its cap: the worker's read fails with
%% `content_length_too_large`, as on HTTP/1.1 and HTTP/2, for the handler to
%% answer. Its bytes, and the rest of the body, are dropped and their credit
%% kept, so the client soon stops sending.
-spec body_over_cap(#h3{}, non_neg_integer(), #h3_stream{}, boolean()) -> #h3{}.
body_over_cap(#h3{streams = Streams} = State, StreamId, #h3_stream{reader = Reader} = Stream0, Fin) ->
    %% The rest of it, trailers included, is dropped undecoded: the encoder
    %% is told now (RFC 9204 §4.4.2).
    ok = stream_cancellation(State, StreamId),
    ok = roadrunner_conn:send_body_error(Reader, StreamId, content_length_too_large),
    Refused = Stream0#h3_stream{
        partial = <<>>,
        body = [],
        reader = undefined,
        body_error = content_length_too_large,
        fin = Fin
    },
    State#h3{streams = Streams#{StreamId := Refused}}.

%% The worker of a manual-mode stream asks for its body's next DATA
%% (`roadrunner_conn:stream_body_reader/5`). The first ask sends a 100
%% Continue the client is holding its body back for. It gets what has
%% arrived, the body's end once it came, or, with nothing yet, the next
%% DATA as it arrives (`reader_waits/3`). A body that cannot be read fails
%% the read, and a stream that is gone or being discarded ends it.
-spec handle_body_demand(#h3{}, pid(), non_neg_integer()) -> #h3{}.
handle_body_demand(#h3{streams = Streams} = State, Worker, StreamId) ->
    case Streams of
        #{StreamId := #h3_stream{manual = true, body_error = undefined} = Stream} ->
            State1 =
                case Stream of
                    #h3_stream{continue_owed = true} -> send_continue(State, StreamId);
                    _ -> State
                end,
            Asked = Stream#h3_stream{reader = Worker, continue_owed = false},
            #h3_stream{body = Body, fin = Fin} = Asked,
            case Fin orelse iolist_size(Body) > 0 of
                true -> deliver(State1, StreamId, Asked);
                false -> reader_waits(State1, StreamId, Asked)
            end;
        #{StreamId := #h3_stream{manual = true, body_error = Reason}} ->
            ok = roadrunner_conn:send_body_error(Worker, StreamId, Reason),
            State;
        _ ->
            ok = roadrunner_conn:send_body_error(Worker, StreamId, closed),
            State
    end.

%% A worker asks with nothing to read yet and waits for the next DATA
%% (`body_in/3`). With `?WAITING_RELEASE` bytes or more held unread, their
%% QUIC credit goes back now: they are frames that carry no body, one of
%% which can be larger than the stream's window, and with their credit held
%% a client that has used all of it could never send the DATA the worker
%% waits for.
-spec reader_waits(#h3{}, non_neg_integer(), #h3_stream{}) -> #h3{}.
reader_waits(
    #h3{cfg = #h3_cfg{conn = Conn}, streams = Streams} = State,
    StreamId,
    #h3_stream{unreleased = Unreleased} = Stream
) when Unreleased >= ?WAITING_RELEASE ->
    ok = roadrunner_quic:consumed(Conn, StreamId, Unreleased),
    State#h3{streams = Streams#{StreamId := Stream#h3_stream{unreleased = 0}}};
reader_waits(#h3{streams = Streams} = State, StreamId, Stream) ->
    State#h3{streams = Streams#{StreamId := Stream}}.

%% A worker's body read timed out (`roadrunner_conn:stream_recv/2`) and
%% takes its demand back: DATA arriving later stays with the stream
%% instead of going to a worker no longer reading. The answer tells the
%% worker that whatever was handed to it before has arrived.
-spec withdraw_body_demand(#h3{}, pid(), non_neg_integer()) -> #h3{}.
withdraw_body_demand(#h3{streams = Streams} = State, Worker, StreamId) ->
    _ = Worker ! {roadrunner_body_withdrawn, StreamId},
    case Streams of
        #{StreamId := #h3_stream{reader = Worker} = Stream} ->
            State#h3{streams = Streams#{StreamId := Stream#h3_stream{reader = undefined}}};
        #{} ->
            State
    end.

%% A worker about to stream its response while the 100 Continue is still
%% owed (`roadrunner_conn:continue_before_stream/1`): it goes out now, before
%% this answer lets the worker send its response, and no later read sends
%% another. The worker waits for the answer either way.
-spec handle_continue(#h3{}, pid(), non_neg_integer()) -> #h3{}.
handle_continue(#h3{streams = Streams} = State, Worker, StreamId) ->
    State1 =
        case Streams of
            #{StreamId := #h3_stream{continue_owed = true, body_error = undefined} = Stream} ->
                Sent = send_continue(State, StreamId),
                Sent#h3{streams = Streams#{StreamId := Stream#h3_stream{continue_owed = false}}};
            _ ->
                State
        end,
    _ = Worker ! {roadrunner_continued, StreamId},
    State1.

%% A worker about to send a complete response while the 100 Continue is
%% still owed (`roadrunner_conn:skip_continue/1`): the worker writes it
%% straight to the QUIC connection, so a read after it would put the 100 on
%% a stream already finished. No read sends it.
-spec skip_continue(#h3{}, non_neg_integer()) -> #h3{}.
skip_continue(#h3{streams = Streams} = State, StreamId) ->
    case Streams of
        #{StreamId := #h3_stream{continue_owed = true} = Stream} ->
            State#h3{streams = Streams#{StreamId := Stream#h3_stream{continue_owed = false}}};
        _ ->
            State
    end.

%% A peer reset of a dispatched manual-mode stream ends its body: a waiting
%% read fails, as does any later one, and a `discarding` marker has nothing
%% left to wait for.
-spec reading_reset(#h3{}, non_neg_integer()) -> #h3{}.
reading_reset(#h3{streams = Streams} = State, StreamId) ->
    case Streams of
        #{StreamId := discarding} ->
            State#h3{streams = maps:remove(StreamId, Streams)};
        #{StreamId := #h3_stream{manual = true, reader = Reader} = Stream} ->
            ok = roadrunner_conn:send_body_error(Reader, StreamId, closed),
            Ended = Stream#h3_stream{reader = undefined, body_error = closed, fin = true},
            State#h3{streams = Streams#{StreamId := Ended}};
        _ ->
            State
    end.

%% Advance a peer-initiated unidirectional stream by one chunk. The
%% per-stream and connection-wide critical-role state lives in the `#h3`
%% record; the decision logic is the pure `uni_event/4` (unit-tested),
%% so this wrapper just slices the relevant state in and folds the
%% result back.
-spec handle_uni_stream(#h3{}, non_neg_integer(), binary(), boolean()) -> handle_result().
handle_uni_stream(#h3{uni = Uni, critical = Critical} = State, StreamId, Data, Fin) ->
    UniState = maps:get(StreamId, Uni, {pending, <<>>}),
    case uni_event(UniState, Critical, Data, Fin) of
        {conn_error, Code, Reason} ->
            {close, State, Code, Reason};
        {drop, Critical1} ->
            State#h3{uni = maps:remove(StreamId, Uni), critical = Critical1};
        {{qpack_encoder, Instructions, Missing}, Critical1} when Missing =< 0 ->
            encoder_stream_in(State#h3{critical = Critical1}, StreamId, Instructions);
        {{control, _, #h3_control{settings = PeerSettings}} = UniState1, Critical1} ->
            State#h3{
                uni = Uni#{StreamId => UniState1},
                critical = Critical1,
                peer_max_field_section_size = peer_max_field_section_size(PeerSettings)
            };
        {UniState1, Critical1} ->
            State#h3{uni = Uni#{StreamId => UniState1}, critical = Critical1}
    end.

%% The client's SETTINGS_MAX_FIELD_SECTION_SIZE, `infinity` when it sent
%% none (RFC 9114 §7.2.4.1) or its SETTINGS have not arrived yet.
-spec peer_max_field_section_size(false | map()) -> roadrunner_stream_worker:peer_limit().
peer_max_field_section_size(#{max_field_section_size := MaxFieldSection}) -> MaxFieldSection;
peer_max_field_section_size(_PeerSettings) -> infinity.

%% The peer's encoder stream (RFC 9204 §4.3): apply its instructions to the
%% dynamic table in order, keep the bytes of one not fully received yet,
%% and tell the encoder about the new entries. A bad instruction is
%% QPACK_ENCODER_STREAM_ERROR (`roadrunner_qpack:encoder_instructions/2`).
-spec encoder_stream_in(#h3{}, non_neg_integer(), binary()) -> handle_result().
encoder_stream_in(#h3{qpack = Table, uni = Uni} = State, StreamId, Instructions) ->
    case roadrunner_qpack:encoder_instructions(Instructions, Table) of
        {ok, Table1, Pending, Missing} ->
            unblock(
                insert_count_increment(State#h3{
                    qpack = Table1, uni = Uni#{StreamId => {qpack_encoder, Pending, Missing}}
                })
            );
        {error, _} ->
            {close, State, ?H3_QPACK_ENCODER_STREAM_ERROR, ~"invalid QPACK encoder instruction"}
    end.

%% An Insert Count Increment (RFC 9204 §4.4.3) bringing the encoder's Known
%% Received Count up to every insert applied so far, sent once per chunk
%% of the encoder stream that added any. It goes out before the Section
%% Acknowledgments of the streams those inserts unblock (`unblock/1`), as
%% the decoder stream has to start with one (`open_decoder_stream/2`). An
%% encoder that may not risk blocking a stream references only entries it
%% knows arrived, so it must hear of each insert, and this is how.
-spec insert_count_increment(#h3{}) -> handle_result().
insert_count_increment(#h3{qpack = Table} = State) ->
    case roadrunner_qpack_table:take_increment(Table) of
        {0, _} ->
            State;
        {Increment, Table1} ->
            open_decoder_stream(
                State#h3{qpack = Table1}, roadrunner_qpack:insert_count_increment(Increment)
            )
    end.

%% Send a decoder instruction, opening our decoder stream (RFC 9204 §4.2)
%% with its stream-type prefix for the first one. Only an Insert Count
%% Increment can be first: a Section Acknowledgment or Stream Cancellation
%% needs an insert before it (`decoder_instruction/2`). A refused open
%% means the peer allows fewer than the three unidirectional streams RFC
%% 9114 §6.2 requires (we open two), as for the control stream.
-spec open_decoder_stream(#h3{}, iodata()) -> handle_result().
open_decoder_stream(
    #h3{cfg = #h3_cfg{conn = Conn}, decoder_stream_id = undefined} = State, Instruction
) ->
    case while_up(fun roadrunner_quic:open_unidirectional_stream/1, Conn) of
        {ok, StreamId} ->
            Prefix = roadrunner_quic_h3_frame:encode_stream_type(qpack_decoder),
            ok = send_data(Conn, StreamId, [Prefix, Instruction]),
            State#h3{decoder_stream_id = StreamId};
        {error, stream_limit} ->
            {close, State, ?H3_GENERAL_PROTOCOL_ERROR, ~"peer allows no QPACK decoder stream"};
        {error, closed} ->
            State
    end;
open_decoder_stream(State, Instruction) ->
    ok = decoder_instruction(State, Instruction),
    State.

%% Send a decoder instruction on the open decoder stream. The RFC sets no time
%% for it (RFC 9204 §2.2.2), and a client that uses the dynamic table draws one
%% with each request: so it goes out with the response, or whatever else is sent
%% next, rather than in a packet of its own. A connection already closing has no
%% use for it. Nor has one that was gone when the first insert asked for the
%% stream: there is none then, and what the client sent before the end is
%% still read, up to the `closed` event or the `'EXIT'` behind it.
-spec decoder_instruction(#h3{}, iodata()) -> ok.
decoder_instruction(#h3{decoder_stream_id = undefined}, _Instruction) ->
    ok;
decoder_instruction(#h3{cfg = #h3_cfg{conn = Conn}, decoder_stream_id = StreamId}, Instruction) ->
    roadrunner_quic:send_later(Conn, StreamId, Instruction).

%% A Section Acknowledgment (RFC 9204 §4.4.1) for a field section just
%% decoded on `StreamId` with a non-zero Required Insert Count `Ric`, which
%% also raises the encoder's Known Received Count to `Ric` (§2.1.4).
-spec section_acknowledged(#h3{}, non_neg_integer(), pos_integer()) -> #h3{}.
section_acknowledged(#h3{qpack = Table} = State, StreamId, Ric) ->
    ok = decoder_instruction(State, roadrunner_qpack:section_acknowledgment(StreamId)),
    State#h3{qpack = roadrunner_qpack_table:acknowledge(Ric, Table)}.

%% A Stream Cancellation (RFC 9204 §4.4.2) for a request stream abandoned
%% or reset before every field section on it was decoded, so the encoder
%% can drop its references to the dynamic table on that stream. Until the
%% encoder has inserted an entry no section can reference one, so nothing
%% is sent (and no decoder stream exists yet).
-spec stream_cancellation(#h3{}, non_neg_integer()) -> ok.
stream_cancellation(#h3{qpack = Table} = State, StreamId) ->
    case roadrunner_qpack_table:insert_count(Table) of
        0 -> ok;
        _ -> decoder_instruction(State, roadrunner_qpack:stream_cancellation(StreamId))
    end.

%% The Stream Cancellation of a request stream stopped before any of it was
%% read. A parked one had its field section decoded, and acknowledged.
-spec unread_section_cancelled(#h3{}, non_neg_integer()) -> ok.
unread_section_cancelled(#h3{awaiting_slot = Awaiting}, StreamId) when
    is_map_key(StreamId, Awaiting)
->
    ok;
unread_section_cancelled(State, StreamId) ->
    stream_cancellation(State, StreamId).

%% Decode a request stream's field section (RFC 9204 §4.5). One with a
%% Required Insert Count of 0 (first byte 0) takes the static-only decoder
%% and needs no acknowledgment; one that uses the dynamic table is decoded
%% against it and acknowledged. A section that fails to decode is a
%% connection error (§2.2.3, §6).
-spec decode_section(#h3{}, non_neg_integer(), binary()) ->
    {ok, roadrunner_http:headers(), #h3{}} | {conn_error, non_neg_integer(), binary()}.
decode_section(State, _StreamId, <<0, _/binary>> = Block) ->
    case roadrunner_qpack:decode(Block) of
        {ok, Headers} -> {ok, Headers, State};
        {error, _} -> qpack_decompression_failed()
    end;
decode_section(#h3{qpack = Table} = State, StreamId, Block) ->
    case roadrunner_qpack:decode(Block, Table) of
        {ok, Headers, Ric} -> {ok, Headers, section_acknowledged(State, StreamId, Ric)};
        {error, _} -> qpack_decompression_failed()
    end.

%% A RESET_STREAM aborts a stream. For a critical stream (peer control /
%% QPACK) that is a connection error of type H3_CLOSED_CRITICAL_STREAM
%% (RFC 9114 §6.2.1, §7.2.1); for any other stream (a request stream, a
%% not-yet-typed or unknown uni stream) it just drops the per-stream
%% state we hold. A reset request stream also gets a QPACK Stream
%% Cancellation (RFC 9204 §4.4.2): sections on it may be undecoded. A
%% blocked one stops being blocked (§2.2.2.2).
-spec handle_stream_reset(#h3{}, non_neg_integer()) -> handle_result().
handle_stream_reset(#h3{released = Released} = State, StreamId) when
    is_map_key(StreamId, Released)
->
    State;
handle_stream_reset(#h3{uni = Uni} = State0, StreamId) ->
    case Uni of
        #{StreamId := UniState} ->
            case uni_reset(UniState) of
                critical ->
                    {close, State0, ?H3_CLOSED_CRITICAL_STREAM, ~"peer reset a critical stream"};
                noncritical ->
                    State0#h3{uni = maps:remove(StreamId, Uni)}
            end;
        _ ->
            ok = stream_cancellation(State0, StreamId),
            #h3{worker_pids = WorkerPids} =
                State = settled(not_blocked(State0, StreamId), StreamId),
            case WorkerPids of
                #{StreamId := WorkerPid} ->
                    %% Peer cancelled a dispatched request stream. Abandon
                    %% the response (`cancel_response/2`) and tell the
                    %% worker, so a `{loop, ...}` handler gets its
                    %% disconnect and a write or read fails; the worker's
                    %% exit then releases the slot and drops the stream via
                    %% `handle_worker_down/3`.
                    ok = cancel_response(State, StreamId),
                    _ = (WorkerPid ! {roadrunner_stream_reset, StreamId, peer}),
                    Cancelled = State#h3.cancelled,
                    reading_reset(State#h3{cancelled = Cancelled#{StreamId => []}}, StreamId);
                _ ->
                    %% Still mid-receive, parked for a slot, or already
                    %% gone. Drop the frame-accumulation entry and
                    %% withdraw any parked request; a grant already in
                    %% flight still arrives and `handle_slot/3` gives
                    %% that slot back. A request not answered yet never
                    %% will be: abandon its response too, and with no
                    %% worker left to write, release the stream. An answer
                    %% already complete (its FIN out) is left as it is
                    %% (`do_reset_stream` sends nothing on it).
                    ok = cancel_response(State, StreamId),
                    release_stream(withdraw_parked(State, StreamId), StreamId)
            end
    end.

%% Withdraw a request parked for an in-flight slot. Only a stream in
%% `awaiting_slot` has a park to withdraw, so the reset of any other one
%% sends the queue process nothing, as on HTTP/2. A grant already in
%% flight still arrives, and `handle_slot/3` gives that slot back.
-spec withdraw_parked(#h3{}, non_neg_integer()) -> #h3{}.
withdraw_parked(#h3{awaiting_slot = Awaiting} = State, StreamId) ->
    case Awaiting of
        #{StreamId := _} ->
            ok = roadrunner_conn:cancel_slot_wait(State#h3.cfg#h3_cfg.overload, StreamId),
            State#h3{awaiting_slot = maps:remove(StreamId, Awaiting)};
        #{} ->
            State
    end.

%% A peer STOP_SENDING (RFC 9000 §3.5): it will not read our response. The
%% QUIC connection already reset our sending side; the request side may
%% still be sending, and the peer is asked to stop (`stop_unanswered/3`).
%% A dispatched request
%% is cancelled as for a RESET_STREAM: its worker is told and its reads
%% fail. Our own unidirectional streams (control, QPACK encoder and
%% decoder) are all critical: the peer may not stop one (RFC 9114 §6.2.1).
-spec handle_stop_sending(#h3{}, non_neg_integer()) -> handle_result().
handle_stop_sending(State, StreamId) when StreamId rem 4 =:= 3 ->
    {close, State, ?H3_CLOSED_CRITICAL_STREAM, ~"peer stopped a critical stream"};
handle_stop_sending(#h3{released = Released} = State, StreamId) when
    is_map_key(StreamId, Released)
->
    State;
handle_stop_sending(#h3{worker_pids = WorkerPids} = State, StreamId) ->
    case WorkerPids of
        #{StreamId := WorkerPid} ->
            _ = (WorkerPid ! {roadrunner_stream_reset, StreamId, peer}),
            Cancelled = State#h3.cancelled,
            reading_stopped(State#h3{cancelled = Cancelled#{StreamId => []}}, StreamId);
        #{} ->
            end_undispatched(State, StreamId)
    end.

%% End a request stream no worker serves and no answer can go out on any
%% more, the QUIC connection having reset our sending side. A request parked
%% for an in-flight slot leaves the queue (`awaiting_slot` holds a complete
%% auto-mode one; a manual-mode one keeps its stream). With no worker to write
%% to it, the stream is released now; a dispatched one is when its worker ends
%% (`release_cancelled/2`).
-spec end_undispatched(#h3{}, non_neg_integer()) -> #h3{}.
end_undispatched(#h3{streams = Streams} = State, StreamId) ->
    State1 = withdraw_parked(State, StreamId),
    State2 =
        case Streams of
            #{StreamId := Stream} ->
                stop_unanswered(State1, StreamId, Stream);
            #{} ->
                %% Parked with its request complete, or stopped before any of
                %% the request came: what may still come of it will not be
                %% read, and a field section among it is not decoded.
                ok = stop_sending(State#h3.cfg#h3_cfg.conn, StreamId, ?H3_NO_ERROR),
                ok = unread_section_cancelled(State, StreamId),
                State1
        end,
    release_stream(State2, StreamId).

%% The QUIC connection reset a stream the client granted no credit for in all
%% of `send_stall_timeout`. A worker still answering on it is told as on a
%% client's reset. With none, what waited was a response whose worker is done,
%% the answer to a request refused, or the 100 Continue of one still arriving
%% or parked for a slot, which no answer can follow now.
-spec send_stalled(#h3{}, non_neg_integer()) -> #h3{}.
send_stalled(#h3{released = Released} = State, StreamId) when is_map_key(StreamId, Released) ->
    State;
send_stalled(#h3{worker_pids = WorkerPids} = State, StreamId) when
    is_map_key(StreamId, WorkerPids)
->
    cancel_stream(State, StreamId, send_stall);
send_stalled(State, StreamId) ->
    end_undispatched(State, StreamId).

%% Cancel a request stream at its worker's deadline
%% (`roadrunner_send_writer:cancel_after/2`, `Why` `deadline`) or as its
%% response stalled (`send_stall`), as the peer cancelling it
%% would: the response, if not complete, is reset with H3_REQUEST_CANCELLED
%% (RFC 9114 §4.1.1, `cancel_response/2`), the worker is told why, so its next
%% write or read fails, and its read stops, the rest of the request being
%% discarded once it ends. The slot is held until then (`cancelled`). A
%% stream gone, or cancelled already, is left alone: ids are never reused.
-spec cancel_stream(#h3{}, non_neg_integer(), roadrunner_stream_worker:reset_why()) -> #h3{}.
cancel_stream(#h3{worker_pids = WorkerPids, cancelled = Cancelled} = State, StreamId, Why) ->
    case WorkerPids of
        #{StreamId := WorkerPid} when not is_map_key(StreamId, Cancelled) ->
            ok = cancel_response(State, StreamId),
            _ = (WorkerPid ! {roadrunner_stream_reset, StreamId, Why}),
            reading_stopped(State#h3{cancelled = Cancelled#{StreamId => []}}, StreamId);
        #{} ->
            State
    end.

%% A request stream not dispatched whose answer the peer will not read. One
%% blocked on QPACK inserts holds its end in its `blocked` marker, which
%% `drop_stream/2` reads; any other is still receiving its request, unless
%% it ended (a manual-mode stream's `fin`): the rest is then discarded.
-spec stop_unanswered(#h3{}, non_neg_integer(), #h3_stream{} | discarding) -> #h3{}.
stop_unanswered(State, _StreamId, discarding) ->
    %% Answered already, its body being discarded: the peer was asked to
    %% stop then.
    State;
stop_unanswered(#h3{blocked = Blocked} = State, StreamId, #h3_stream{fin = Fin}) ->
    case {is_map_key(StreamId, Blocked), Fin} of
        {true, _} ->
            drop_stream(State, StreamId);
        {false, true} ->
            ok = stream_cancellation(State, StreamId),
            drop_stream(State, StreamId);
        {false, false} ->
            discard_stream(State, StreamId)
    end.

%% Release a request stream to the QUIC connection: this loop writes to it no
%% more and is done reading it, so the connection drops what the peer still
%% sends on it, tells nothing more of it, and may prune it (giving its stream
%% credit back) once the peer's side ends. What the connection told of it
%% before is already in the mailbox and is not looked for there, as finding it
%% would take a walk through all that is queued: it is dropped as its turn
%% comes, up to the `stream_released` that ends it. So none of it is read as a
%% fresh request on a stream whose credit is coming back (the peer may send
%% STOP_SENDING and then a request on the same stream in one packet).
-spec release_stream(#h3{}, non_neg_integer()) -> #h3{}.
release_stream(#h3{cfg = #h3_cfg{conn = Conn}} = State, StreamId) ->
    _ = while_up(fun(C) -> roadrunner_quic:release_stream(C, StreamId) end, Conn),
    #h3{streams = Streams, cancelled = Cancelled, released = Released} = State,
    State#h3{
        streams = maps:remove(StreamId, Streams),
        cancelled = maps:remove(StreamId, Cancelled),
        released = Released#{StreamId => []}
    }.

%% A reader of a stream whose response the peer stopped: its read fails,
%% but the stream keeps its end of body as it is, so the rest the peer
%% sends is discarded once the worker ends (`drop_stream/2`).
-spec reading_stopped(#h3{}, non_neg_integer()) -> #h3{}.
reading_stopped(#h3{blocked = Blocked} = State, StreamId) when is_map_key(StreamId, Blocked) ->
    %% Its trailers wait on QPACK inserts: they are dropped undecoded, so
    %% the stream stops being blocked (no Section Acknowledgment may follow
    %% the Stream Cancellation sent below, RFC 9204 §4.4.1), keeping the
    %% end of body its marker held.
    #h3{streams = #{StreamId := #h3_stream{blocked = {_Ric, Fin, _Held}}}} = State,
    #h3{streams = #{StreamId := Stream} = Streams} = State1 = forget_blocked(State, StreamId),
    reading_stopped(
        State1#h3{streams = Streams#{StreamId := Stream#h3_stream{fin = Fin}}}, StreamId
    );
reading_stopped(#h3{streams = Streams} = State, StreamId) ->
    case Streams of
        #{StreamId := #h3_stream{manual = true, reader = Reader} = Stream} ->
            %% Its trailers, if they come, are dropped undecoded: the
            %% encoder is told now (RFC 9204 §4.4.2).
            ok = stream_cancellation(State, StreamId),
            ok = roadrunner_conn:send_body_error(Reader, StreamId, closed),
            State#h3{
                streams = Streams#{
                    StreamId := Stream#h3_stream{reader = undefined, body_error = closed}
                }
            };
        _ ->
            State
    end.

%% A request the peer cancelled (RESET_STREAM or STOP_SENDING, RFC 9114
%% §4.1.1) is not answered, or not any further: after a RESET_STREAM, reset
%% our sending side with H3_REQUEST_CANCELLED, so the stream's response
%% direction ends too instead of staying open. After a STOP_SENDING the QUIC
%% layer has already sent that RESET_STREAM back, with the peer's own code
%% (RFC 9000 §3.5), so this one finds the send side ended and sends
%% nothing. Only for a stream whose answer is not complete: one already
%% answered (`discarding` the rest of its body, or gone) has its FIN out.
-spec cancel_response(#h3{}, non_neg_integer()) -> ok.
cancel_response(#h3{cfg = #h3_cfg{conn = Conn}}, StreamId) ->
    reset_stream(Conn, StreamId, ?H3_REQUEST_CANCELLED).

%% A cancelled stream's worker ended: it writes no more, so the QUIC
%% connection may drop the stream once the peer's side ends too.
-spec release_cancelled(#h3{}, non_neg_integer()) -> #h3{}.
release_cancelled(#h3{cancelled = Cancelled} = State, StreamId) when
    is_map_key(StreamId, Cancelled)
->
    release_stream(State, StreamId);
release_cancelled(State, _StreamId) ->
    State.

%% RFC 9114 §7.2.8: HTTP/2-reserved frame types → H3_FRAME_UNEXPECTED;
%% malformed frames (§7.1) → H3_FRAME_ERROR.
-spec frame_error_code(term()) -> non_neg_integer().
frame_error_code({h2_reserved_frame, _}) -> ?H3_FRAME_UNEXPECTED;
frame_error_code(_) -> ?H3_FRAME_ERROR.

%% A frame that failed to decode on a request stream. A control-stream frame
%% type is unexpected there whatever its payload holds (RFC 9114 §7.2.3 -
%% §7.2.7), so its type decides the error before its payload does.
-spec request_frame_error_code(term()) -> non_neg_integer().
request_frame_error_code({frame_error, Type, _}) when
    Type =:= settings;
    Type =:= goaway;
    Type =:= max_push_id;
    Type =:= cancel_push;
    Type =:= push_promise
->
    ?H3_FRAME_UNEXPECTED;
request_frame_error_code(Reason) ->
    frame_error_code(Reason).

-spec new_request_stream(roadrunner_router:body_limit()) -> #h3_stream{}.
new_request_stream(BodyCap) ->
    #h3_stream{body_cap = BodyCap}.

%% A request stream with `Fields` set over a fresh one's, and a stream's
%% fields by name: the unit tests build and inspect streams through these.
-spec request_stream(#{atom() => term()}) -> #h3_stream{}.
request_stream(Fields) ->
    Base = tl(tuple_to_list(new_request_stream(0))),
    list_to_tuple([
        h3_stream
        | [
            maps:get(Name, Fields, Value)
         || {Name, Value} <- lists:zip(record_info(fields, h3_stream), Base)
        ]
    ]).

-spec request_stream_fields(#h3_stream{}) -> #{atom() => term()}.
request_stream_fields(Stream) ->
    maps:from_list(lists:zip(record_info(fields, h3_stream), tl(tuple_to_list(Stream)))).

-type decode_result() ::
    {ok, #h3_stream{}}
    | {ok, #h3_stream{}, {section_ack, pos_integer()}}
    | {blocked, pos_integer(), #h3_stream{}}
    | too_large
    | headers_too_large
    | {malformed_trailers, non_neg_integer()}
    | {conn_error, non_neg_integer(), binary()}.

%% Read a request stream's HTTP/3 frames on from `Bytes`, applying the
%% request frame-sequence rules and folding payloads into the accumulated
%% request, DATA as it comes. The frame `Bytes` ends in stays in `partial`
%% for the next `stream_data` message. `{ok, Stream, {section_ack, Ric}}`
%% means trailers that use the QPACK dynamic table were decoded and are owed
%% a Section Acknowledgment. `{blocked, Ric, Stream}` means a field section
%% needs inserts the table has not received (RFC 9204 §2.2.1): its HEADERS
%% frame and everything after it are left in `buf`, unread, for when they
%% have. `Qpack` is the connection's dynamic table, which a field section
%% decoded here (`raise_body_cap/5`, trailers) resolves against; the 3- and
%% 4-arity forms use an empty one.
-spec decode_request_frames(binary(), #h3_stream{}, roadrunner_conn:proto_opts()) ->
    decode_result().
decode_request_frames(Bytes, Stream, ProtoOpts) ->
    decode_request_frames(Bytes, Stream, ProtoOpts, ?MAX_HEADER_BLOCK).

-spec decode_request_frames(binary(), #h3_stream{}, roadrunner_conn:proto_opts(), pos_integer()) ->
    decode_result().
decode_request_frames(Bytes, Stream, ProtoOpts, MaxHdrBlock) ->
    decode_request_frames(Bytes, Stream, ProtoOpts, MaxHdrBlock, roadrunner_qpack_table:new(0)).

-spec decode_request_frames(
    binary(), #h3_stream{}, roadrunner_conn:proto_opts(), pos_integer(), roadrunner_qpack_table:t()
) -> decode_result().
decode_request_frames(
    Bytes, #h3_stream{partial = Partial} = Stream, ProtoOpts, MaxHdrBlock, Qpack
) ->
    Len = Stream#h3_stream.body_len,
    case read_request_frames(Bytes, Partial, Stream, ProtoOpts, MaxHdrBlock, Qpack) of
        {ok, Stream1} -> {ok, own_pieces(Bytes, Len, Stream1)};
        {ok, Stream1, SectionAck} -> {ok, own_pieces(Bytes, Len, Stream1), SectionAck};
        {blocked, Ric, Stream1} -> {blocked, Ric, own_pieces(Bytes, Len, Stream1)};
        Refused -> Refused
    end.

%% The pieces of a body are views, and keep all of the packet or packets their
%% chunk `Bytes` is a part of alive. Where what it brought of the body, past
%% the `Len` bytes there were, is less than an eighth of that, the rest being
%% frames of an unknown type or not for this stream, they are copied out: a
%% body so holds at most about 8 times its bytes. Decided for the chunk, not
%% for each piece: small ones that fill it together waste nothing.
-spec own_pieces(binary(), non_neg_integer(), #h3_stream{}) -> #h3_stream{}.
own_pieces(Bytes, Len, #h3_stream{body = Body, body_len = NewLen} = Stream) when NewLen > Len ->
    case binary:referenced_byte_size(Bytes) > 8 * (NewLen - Len) of
        true -> Stream#h3_stream{body = roadrunner_http:own_body(Body, NewLen - Len, 8)};
        false -> Stream
    end;
own_pieces(_Bytes, _Len, Stream) ->
    Stream.

-spec read_request_frames(
    binary(),
    roadrunner_quic_h3_frame:partial(),
    #h3_stream{},
    roadrunner_conn:proto_opts(),
    pos_integer(),
    roadrunner_qpack_table:t()
) -> decode_result().
read_request_frames(Bytes, Partial, Stream, ProtoOpts, MaxHdrBlock, Qpack) ->
    case roadrunner_quic_h3_frame:read(Bytes, Partial, MaxHdrBlock) of
        {ok, Frame, Rest, Partial1} ->
            case apply_frame(Frame, Stream, ProtoOpts, Qpack) of
                {ok, Stream1} ->
                    read_request_frames(Rest, Partial1, Stream1, ProtoOpts, MaxHdrBlock, Qpack);
                {ok, Stream1, SectionAck} ->
                    with_section_ack(
                        read_request_frames(
                            Rest, Partial1, Stream1, ProtoOpts, MaxHdrBlock, Qpack
                        ),
                        SectionAck
                    );
                {blocked, Ric} ->
                    {headers, Block} = Frame,
                    Unread = [roadrunner_quic_h3_frame:encode_headers(Block), Rest],
                    {blocked, Ric, Stream#h3_stream{
                        partial = Partial1, buf = iolist_to_binary(Unread)
                    }};
                Other ->
                    Other
            end;
        {more, Partial1} ->
            {ok, Stream#h3_stream{partial = Partial1}};
        {error, Reason} ->
            %% A frame-level decode failure is a connection error per
            %% RFC 9114 §7.1 (malformed frame) and §7.2.8
            %% (HTTP/2-reserved frame type).
            {conn_error, request_frame_error_code(Reason), ~"frame error"}
    end.

%% A Section Acknowledgment owed for trailers stays owed through the frames
%% after them, unless they fail the request.
-spec with_section_ack(decode_result(), {section_ack, pos_integer()}) -> decode_result().
with_section_ack({ok, Stream}, SectionAck) -> {ok, Stream, SectionAck};
with_section_ack(Other, _SectionAck) -> Other.

%% Apply one frame, or a piece of a DATA one, against the request
%% frame-sequence state machine (RFC 9114 §4.1). An out-of-sequence or
%% control-stream-only frame on a request stream is a connection error of type
%% H3_FRAME_UNEXPECTED (§4.1, §7.2.4); unknown/reserved frames are
%% ignored (§9). Trailers (a HEADERS after the body) are accepted but
%% not surfaced by the buffered path. They are decoded all the same, within
%% the request headers' size cap: a pseudo-header among them makes the
%% request malformed (§4.3), and those that use the QPACK dynamic table are
%% to be acknowledged, so the encoder can let go of the entries they
%% reference (RFC 9204 §2.2.2.1). A field section that
%% needs inserts not received yet is `{blocked, Ric}` (§2.2.1), checked from
%% its prefix alone for request headers, which are decoded later.
-spec apply_frame(
    roadrunner_quic_h3_frame:frame(),
    #h3_stream{},
    roadrunner_conn:proto_opts(),
    roadrunner_qpack_table:t()
) ->
    {ok, #h3_stream{}}
    | {ok, #h3_stream{}, {section_ack, pos_integer()}}
    | {blocked, pos_integer()}
    | too_large
    | headers_too_large
    | {malformed_trailers, non_neg_integer()}
    | {conn_error, non_neg_integer(), binary()}.
apply_frame({too_large, headers}, #h3_stream{frame_state = FrameState}, _ProtoOpts, _Qpack) when
    FrameState =:= expecting_headers; FrameState =:= expecting_data
->
    %% Over `max_header_block`: refused from its length, with none of it held.
    headers_too_large;
apply_frame(
    {headers, <<Eric, _/binary>> = Block},
    #h3_stream{frame_state = expecting_headers} = Stream,
    _ProtoOpts,
    Qpack
) when Eric =/= 0 ->
    case roadrunner_qpack:blocked(Block, Qpack) of
        ok -> {ok, headers_in(Block, Stream)};
        {blocked, _Ric} = Blocked -> Blocked
    end;
apply_frame(
    {headers, Block}, #h3_stream{frame_state = expecting_headers} = Stream, _ProtoOpts, _Qpack
) ->
    {ok, headers_in(Block, Stream)};
apply_frame(
    {headers, Block}, #h3_stream{frame_state = expecting_data} = Stream, _ProtoOpts, Qpack
) ->
    case roadrunner_qpack:decode(Block, Qpack) of
        {ok, Trailers, Ric} ->
            Stream1 = Stream#h3_stream{frame_state = expecting_done},
            case roadrunner_http:has_pseudo_header(Trailers) of
                true -> {malformed_trailers, Ric};
                false when Ric =:= 0 -> {ok, Stream1};
                false -> {ok, Stream1, {section_ack, Ric}}
            end;
        {error, {qpack, blocked, Ric}} ->
            {blocked, Ric};
        {error, _} ->
            qpack_decompression_failed()
    end;
apply_frame({data, <<>>}, #h3_stream{frame_state = expecting_data} = Stream, _ProtoOpts, _Qpack) ->
    %% A DATA frame with nothing in it, or nothing yet, adds nothing to the
    %% body: kept, a stream of them would grow the body's iolist by a cons
    %% per two bytes received, with nothing counted against its cap.
    {ok, Stream};
apply_frame(
    {data, Payload}, #h3_stream{frame_state = expecting_data} = Stream, ProtoOpts, Qpack
) ->
    #h3_stream{body = Body, body_len = Len, body_cap = Cap} = Stream,
    NewLen = Len + byte_size(Payload),
    case NewLen > Cap of
        true ->
            raise_body_cap(Stream, Payload, NewLen, ProtoOpts, Qpack);
        false ->
            Body1 = roadrunner_http:append_body(Body, Payload),
            {ok, Stream#h3_stream{body = Body1, body_len = NewLen}}
    end;
apply_frame({unknown, _Type}, Stream, _ProtoOpts, _Qpack) ->
    {ok, Stream};
apply_frame(_Frame, _Stream, _ProtoOpts, _Qpack) ->
    %% DATA before HEADERS, a frame after trailers, or a control-stream
    %% frame (SETTINGS / GOAWAY / MAX_PUSH_ID / CANCEL_PUSH / PUSH_PROMISE)
    %% on a request stream — RFC 9114 §4.1 / §7.2: H3_FRAME_UNEXPECTED.
    {conn_error, ?H3_FRAME_UNEXPECTED, ~"unexpected frame on request stream"}.

%% A request's field section, for its HEADERS frame. It stays, and the fields
%% decoded from it are views of it, for as long as the body takes to come: a
%% small one is copied out of the chunk it came in (`roadrunner_bin:own/2`).
-spec headers_in(binary(), #h3_stream{}) -> #h3_stream{}.
headers_in(Block, Stream) ->
    Stream#h3_stream{
        header_block = roadrunner_bin:own(Block, 8), frame_state = expecting_data
    }.

%% A DATA payload that takes the body to `NewLen` bytes, past the stream's
%% cap (the listener's `max_content_length`, at first): the request's route
%% may set a larger one. Looked up only here, once per raise, and kept on
%% the stream after. The field section is decoded first when its HEADERS
%% frame came in this same chunk, and kept for dispatch. One that uses the
%% QPACK dynamic table is not kept: it is decoded again once the chunk is
%% in (`await_body/4`, `dispatch_request/2`), against the same table, and
%% acknowledged there, where the connection state is at hand. A listener
%% with a single handler has no route to look up.
-spec raise_body_cap(
    #h3_stream{},
    binary(),
    non_neg_integer(),
    roadrunner_conn:proto_opts(),
    roadrunner_qpack_table:t()
) ->
    {ok, #h3_stream{}} | too_large | {conn_error, non_neg_integer(), binary()}.
raise_body_cap(
    _Stream, _Payload, _NewLen, #proto_opts{dispatch = {handler, _, _, _}}, _Qpack
) ->
    too_large;
raise_body_cap(
    #h3_stream{headers = undefined, header_block = Block} = Stream,
    Payload,
    NewLen,
    ProtoOpts,
    Qpack
) ->
    case roadrunner_qpack:decode(Block, Qpack) of
        {ok, Headers, 0} ->
            Decoded = Stream#h3_stream{
                headers = Headers, headers_at = erlang:monotonic_time(millisecond)
            },
            route_body_cap(Decoded, Headers, Payload, NewLen, ProtoOpts);
        {ok, Headers, _Ric} ->
            route_body_cap(Stream, Headers, Payload, NewLen, ProtoOpts);
        {error, _} ->
            qpack_decompression_failed()
    end;
raise_body_cap(#h3_stream{headers = Headers} = Stream, Payload, NewLen, ProtoOpts, _Qpack) ->
    route_body_cap(Stream, Headers, Payload, NewLen, ProtoOpts).

-spec route_body_cap(
    #h3_stream{},
    roadrunner_http:headers(),
    binary(),
    non_neg_integer(),
    roadrunner_conn:proto_opts()
) ->
    {ok, #h3_stream{}} | too_large.
route_body_cap(
    #h3_stream{body = Body, body_cap = Cap} = Stream,
    Headers,
    Payload,
    NewLen,
    #proto_opts{dispatch = Dispatch}
) ->
    case roadrunner_conn:route_body_cap(Dispatch, Headers, Cap) of
        RouteCap when NewLen =< RouteCap ->
            Body1 = roadrunner_http:append_body(Body, Payload),
            {ok, Stream#h3_stream{body = Body1, body_len = NewLen, body_cap = RouteCap}};
        _ ->
            too_large
    end.

-type uni_result() ::
    {uni_state() | drop, critical_set()} | {conn_error, non_neg_integer(), binary()}.

%% Advance one peer-initiated unidirectional stream by a chunk of bytes
%% (RFC 9114 §6.2). `Critical` is the connection-wide set of claimed
%% critical roles, threaded through so a duplicate control / QPACK
%% stream is rejected. Returns the new per-stream state (or `drop` when
%% the stream is finished and needs no further tracking) plus the
%% updated claim set, or a connection error. Pure — the `#h3` plumbing
%% is in `handle_uni_stream/4`.
-spec uni_event(uni_state(), critical_set(), binary(), boolean()) -> uni_result().
uni_event({pending, Buf}, Critical, Data, Fin) ->
    uni_classify(<<Buf/binary, Data/binary>>, Critical, Fin);
uni_event({control, Partial, Control}, Critical, Data, Fin) ->
    uni_control(Data, Partial, Control, Critical, Fin);
uni_event({qpack_encoder, Pending, Missing}, Critical, Data, Fin) ->
    %% Not looked at until it misses nothing: the emulator adds to a binary
    %% in place only while nothing has matched on it.
    Pending1 = <<Pending/binary, Data/binary>>,
    qpack_stream_open({qpack_encoder, Pending1, Missing - byte_size(Data)}, Critical, Fin);
uni_event({qpack_decoder, Continuation}, Critical, Data, Fin) ->
    uni_qpack_decoder(Data, Continuation, Critical, Fin);
uni_event(drain, Critical, _Data, Fin) ->
    uni_drain(Critical, Fin).

%% Read the leading stream-type varint and dispatch on it.
-spec uni_classify(binary(), critical_set(), boolean()) -> uni_result().
uni_classify(Buf, Critical, Fin) ->
    case roadrunner_quic_h3_frame:decode_stream_type(Buf) of
        {more, _} ->
            uni_more(Buf, Critical, Fin);
        {ok, control, Rest} ->
            case claim(Critical, control) of
                {error, dup} ->
                    {conn_error, ?H3_STREAM_CREATION_ERROR, ~"duplicate control stream"};
                {ok, Critical1} ->
                    uni_control(Rest, <<>>, #h3_control{}, Critical1, Fin)
            end;
        {ok, qpack_encoder, Rest} ->
            uni_qpack(Critical, qpack_encoder, Rest, Fin);
        {ok, qpack_decoder, Rest} ->
            uni_qpack(Critical, qpack_decoder, Rest, Fin);
        {ok, push, _Rest} ->
            %% RFC 9114 §6.2.2 / §7.2.5: only servers open push streams.
            {conn_error, ?H3_STREAM_CREATION_ERROR, ~"client-initiated push stream"};
        {ok, {unknown, _Type}, _Rest} ->
            %% RFC 9114 §6.2.3: an unknown stream type carries no
            %% obligation; read and discard it.
            uni_drain(Critical, Fin)
    end.

%% The stream-type varint has not fully arrived yet. If the peer also
%% closed the stream there is no type to enforce, so just drop it.
-spec uni_more(binary(), critical_set(), boolean()) -> uni_result().
uni_more(_Buf, Critical, true) ->
    {drop, Critical};
uni_more(Buf, Critical, false) ->
    {{pending, Buf}, Critical}.

%% A QPACK encoder / decoder stream (RFC 9204 §4.2). One of each only; a
%% decoder stream's instructions are checked from the first byte after the
%% stream type, and an encoder stream's are handed back, in its state, for
%% `encoder_stream_in/3` to apply to the dynamic table.
-spec uni_qpack(critical_set(), qpack_encoder | qpack_decoder, binary(), boolean()) ->
    uni_result().
uni_qpack(Critical, Role, Rest, Fin) ->
    case claim(Critical, Role) of
        {error, dup} ->
            {conn_error, ?H3_STREAM_CREATION_ERROR, ~"duplicate QPACK stream"};
        {ok, Critical1} ->
            uni_qpack_instructions(Role, Rest, Critical1, Fin)
    end.

-spec uni_qpack_instructions(qpack_encoder | qpack_decoder, binary(), critical_set(), boolean()) ->
    uni_result().
uni_qpack_instructions(qpack_encoder, Data, Critical, Fin) ->
    qpack_stream_open({qpack_encoder, Data, 0}, Critical, Fin);
uni_qpack_instructions(qpack_decoder, Data, Critical, Fin) ->
    uni_qpack_decoder(Data, none, Critical, Fin).

%% The peer's decoder stream. Our encoder never uses the dynamic table, so
%% every field section we send has a Required Insert Count of 0: a Section
%% Acknowledgment (RFC 9204 §4.4.1) or an Insert Count Increment (§4.4.3)
%% is QPACK_DECODER_STREAM_ERROR. A Stream Cancellation (01xxxxxx, a 6-bit
%% prefixed stream id, §4.4.2) is valid and skipped; `Continuation` counts
%% the bytes of its integer's continuation read so far.
-spec uni_qpack_decoder(binary(), qpack_continuation(), critical_set(), boolean()) ->
    uni_result().
uni_qpack_decoder(<<2#01:2, Prefix:6, Rest/binary>>, none, Critical, Fin) when Prefix < 16#3F ->
    uni_qpack_decoder(Rest, none, Critical, Fin);
uni_qpack_decoder(<<2#01:2, _:6, Rest/binary>>, none, Critical, Fin) ->
    uni_qpack_decoder(Rest, 0, Critical, Fin);
uni_qpack_decoder(<<_, _/binary>>, none, _Critical, _Fin) ->
    {conn_error, ?H3_QPACK_DECODER_STREAM_ERROR, ~"invalid QPACK decoder instruction"};
uni_qpack_decoder(<<0:1, _:7, Rest/binary>>, _Count, Critical, Fin) ->
    uni_qpack_decoder(Rest, none, Critical, Fin);
uni_qpack_decoder(<<1:1, _:7, Rest/binary>>, Count, Critical, Fin) when
    Count < ?MAX_QPACK_INT_CONTINUATION
->
    uni_qpack_decoder(Rest, Count + 1, Critical, Fin);
uni_qpack_decoder(<<_, _/binary>>, _Count, _Critical, _Fin) ->
    {conn_error, ?H3_QPACK_DECODER_STREAM_ERROR, ~"QPACK decoder integer too long"};
uni_qpack_decoder(<<>>, Continuation, Critical, Fin) ->
    qpack_stream_open({qpack_decoder, Continuation}, Critical, Fin).

%% A QPACK stream's bytes so far are valid; the peer closing it is
%% H3_CLOSED_CRITICAL_STREAM (RFC 9204 §4.2).
-spec qpack_stream_open(uni_state(), critical_set(), boolean()) -> uni_result().
qpack_stream_open(_UniState, _Critical, true) ->
    {conn_error, ?H3_CLOSED_CRITICAL_STREAM, ~"peer closed a QPACK stream"};
qpack_stream_open(UniState, Critical, false) ->
    {UniState, Critical}.

%% Validate the bytes of the peer control stream against the control-frame
%% sequence rules, then (if not closed) keep the frame they end in and what
%% the frames set (`#h3_control{}`).
-spec uni_control(
    binary(), roadrunner_quic_h3_frame:partial(), #h3_control{}, critical_set(), boolean()
) -> uni_result().
uni_control(Bytes, Partial, Control, Critical, Fin) ->
    case validate_control_frames(Bytes, Partial, Control) of
        {conn_error, _, _} = ConnError ->
            ConnError;
        {ok, Partial1, Control1} ->
            case Fin of
                true ->
                    %% RFC 9114 §6.2.1: the control stream is critical and
                    %% MUST NOT be closed.
                    {conn_error, ?H3_CLOSED_CRITICAL_STREAM, ~"peer closed the control stream"};
                false ->
                    {{control, Partial1, Control1}, Critical}
            end
    end.

%% Bytes on an unknown stream type, which we only drain; once closed it
%% needs no further tracking.
-spec uni_drain(critical_set(), boolean()) -> uni_result().
uni_drain(Critical, true) ->
    {drop, Critical};
uni_drain(Critical, false) ->
    {drain, Critical}.

%% Claim a critical stream role, rejecting a second of the same kind.
-spec claim(critical_set(), critical_role()) -> {ok, critical_set()} | {error, dup}.
claim(Critical, Role) when is_map_key(Role, Critical) ->
    {error, dup};
claim(Critical, Role) ->
    {ok, Critical#{Role => true}}.

%% Read and validate the control-stream frames on from `Bytes` (RFC 9114
%% §7.2). SETTINGS MUST be the first frame and MUST appear only once;
%% request frames (DATA / HEADERS / PUSH_PROMISE) are forbidden; other
%% frames (GOAWAY / MAX_PUSH_ID / CANCEL_PUSH / reserved) are allowed, the
%% IDs they carry checked (`control_frame/2`).
%% The frame `Bytes` ends in is returned, to be read on with the next chunk.
-spec validate_control_frames(binary(), roadrunner_quic_h3_frame:partial(), #h3_control{}) ->
    {ok, roadrunner_quic_h3_frame:partial(), #h3_control{}}
    | {conn_error, non_neg_integer(), binary()}.
validate_control_frames(Bytes, Partial, Control) ->
    case roadrunner_quic_h3_frame:read(Bytes, Partial, ?MAX_CONTROL_FRAME) of
        {ok, Frame, Rest, Partial1} ->
            case control_frame(Frame, Control) of
                {ok, Control1} -> validate_control_frames(Rest, Partial1, Control1);
                {conn_error, _, _} = ConnError -> ConnError
            end;
        {more, Partial1} ->
            {ok, Partial1, Control};
        {error, {frame_error, settings, malformed_varint}} ->
            %% RFC 9114 §7.1: a SETTINGS payload that ends inside an
            %% identifier / value pair → H3_FRAME_ERROR.
            {conn_error, ?H3_FRAME_ERROR, ~"truncated SETTINGS frame"};
        {error, {frame_error, settings, _}} ->
            %% RFC 9114 §7.2.4 / §7.2.4.1: a forbidden HTTP/2 setting or
            %% a duplicate identifier → H3_SETTINGS_ERROR.
            {conn_error, ?H3_SETTINGS_ERROR, ~"invalid SETTINGS frame"};
        {error, {frame_error, push_promise, _}} ->
            %% RFC 9114 §7.2.5: PUSH_PROMISE never belongs on the control
            %% stream, malformed or not → H3_FRAME_UNEXPECTED.
            {conn_error, ?H3_FRAME_UNEXPECTED, ~"request frame on control stream"};
        {error, Reason} ->
            {conn_error, frame_error_code(Reason), ~"control frame error"}
    end.

%% One control frame against what the earlier ones set. The client's
%% MAX_PUSH_ID MUST NOT go down (RFC 9114 §7.2.7) and its GOAWAY MUST NOT
%% name an ID above its last one (§5.2). A CANCEL_PUSH MUST name a push ID
%% a PUSH_PROMISE has mentioned (§7.2.3), and roadrunner never sends one,
%% so every CANCEL_PUSH breaks that rule. Each is H3_ID_ERROR.
-spec control_frame(roadrunner_quic_h3_frame:frame(), #h3_control{}) ->
    {ok, #h3_control{}} | {conn_error, non_neg_integer(), binary()}.
control_frame({settings, PeerSettings}, #h3_control{settings = false} = Control) ->
    {ok, Control#h3_control{settings = PeerSettings}};
control_frame({too_large, Name}, #h3_control{settings = Settings}) when
    Name =:= settings, Settings =:= false;
    Name =:= goaway;
    Name =:= max_push_id;
    Name =:= cancel_push
->
    %% For its size, whatever else is wrong with it: h3spec has it so for a
    %% GOAWAY of a gigabyte ahead of SETTINGS.
    {conn_error, ?H3_EXCESSIVE_LOAD, ~"control frame too large"};
control_frame(_Frame, #h3_control{settings = false}) ->
    %% RFC 9114 §6.2.1: SETTINGS MUST be the first frame on the control
    %% stream — anything before it is H3_MISSING_SETTINGS.
    {conn_error, ?H3_MISSING_SETTINGS, ~"SETTINGS expected as first control frame"};
control_frame({settings, _}, _Control) ->
    %% RFC 9114 §7.2.4: SETTINGS occurs at most once.
    {conn_error, ?H3_FRAME_UNEXPECTED, ~"duplicate SETTINGS on control stream"};
control_frame({max_push_id, Id}, #h3_control{max_push_id = Max}) when
    Max =/= undefined, Id < Max
->
    {conn_error, ?H3_ID_ERROR, ~"MAX_PUSH_ID went down"};
control_frame({max_push_id, Id}, Control) ->
    {ok, Control#h3_control{max_push_id = Id}};
control_frame({cancel_push, _Id}, _Control) ->
    {conn_error, ?H3_ID_ERROR, ~"CANCEL_PUSH for a push never promised"};
control_frame({goaway, Id}, #h3_control{goaway_id = Last}) when
    Last =/= undefined, Id > Last
->
    {conn_error, ?H3_ID_ERROR, ~"GOAWAY ID went up"};
control_frame({goaway, Id}, Control) ->
    {ok, Control#h3_control{goaway_id = Id}};
control_frame(Frame, Control) ->
    case is_control_allowed(Frame) of
        true -> {ok, Control};
        false -> {conn_error, ?H3_FRAME_UNEXPECTED, ~"request frame on control stream"}
    end.

%% RFC 9114 §7.2: DATA / HEADERS / PUSH_PROMISE belong on request (or
%% push) streams, never the control stream, however long; everything else
%% (GOAWAY, MAX_PUSH_ID, CANCEL_PUSH, reserved/grease) is fine after
%% SETTINGS. One too large that is left here is one of the first three, or
%% a second SETTINGS.
-spec is_control_allowed(roadrunner_quic_h3_frame:frame()) -> boolean().
is_control_allowed({data, _}) -> false;
is_control_allowed({headers, _}) -> false;
is_control_allowed({push_promise, _, _}) -> false;
is_control_allowed({too_large, _}) -> false;
is_control_allowed(_Frame) -> true.

%% Whether a RESET_STREAM on a tracked uni stream is on a critical
%% stream (so it must close the connection).
-spec uni_reset(uni_state()) -> critical | noncritical.
uni_reset({control, _, _}) -> critical;
uni_reset({qpack_encoder, _, _}) -> critical;
uni_reset({qpack_decoder, _}) -> critical;
uni_reset(_UniState) -> noncritical.

-spec dispatch_request(#h3{}, non_neg_integer()) -> handle_result().
dispatch_request(#h3{streams = Streams} = State, StreamId) ->
    case maps:get(StreamId, Streams) of
        #h3_stream{header_block = undefined} ->
            %% Stream ended with no HEADERS frame — a malformed message
            %% (RFC 9114 §4.1): stream error H3_MESSAGE_ERROR.
            reset_and_drop(State, StreamId, ?H3_MESSAGE_ERROR);
        #h3_stream{request = Req, declared = Declared, body = Body, body_len = Len} when
            is_map(Req)
        ->
            %% Built and charged with its headers (`request_arriving/4`).
            case roadrunner_http:body_length_fits(Declared, Len, true) of
                true ->
                    ok = count_request(State),
                    dispatch_with_slot(State, StreamId, Req#{body := Body});
                false ->
                    reset_and_drop(State, StreamId, ?H3_MESSAGE_ERROR)
            end;
        #h3_stream{headers = undefined, header_block = Block} = Stream ->
            %% QPACK decode happens here (not in the worker) because a
            %% decompression failure is a CONNECTION error per RFC 9204
            %% §2.2 — the dynamic-table state is unrecoverable — whereas
            %% a malformed message is a per-stream error. The dynamic
            %% table lives here too, and the section is decoded against
            %% it now, as its HEADERS frame completes.
            case decode_section(State, StreamId, Block) of
                {ok, Headers, State1} -> dispatch_headers(State1, StreamId, Stream, Headers);
                {conn_error, Code, Reason} -> {close, State, Code, Reason}
            end;
        #h3_stream{headers = Headers} = Stream ->
            dispatch_headers(State, StreamId, Stream, Headers)
    end.

-spec qpack_decompression_failed() -> {conn_error, non_neg_integer(), binary()}.
qpack_decompression_failed() ->
    {conn_error, ?H3_QPACK_DECOMPRESSION_FAILED, ~"QPACK decompression failed"}.

-spec dispatch_headers(#h3{}, non_neg_integer(), #h3_stream{}, roadrunner_http:headers()) ->
    handle_result().
dispatch_headers(State, StreamId, Stream, Headers) ->
    case roadrunner_http:header_list_size(Headers) > State#h3.cfg#h3_cfg.max_field_section_size of
        true ->
            %% RFC 9114 §4.2.2: the decoded field section exceeds the
            %% MAX_FIELD_SECTION_SIZE we advertised. The section was
            %% decoded (and acknowledged), so there's no decoder state to
            %% desync — answer 431 and drop the stream.
            respond_field_section_too_large(State, StreamId);
        false ->
            dispatch_decoded(State, StreamId, Headers, request_body(Stream), headers_at(Stream))
    end.

%% When the request's field section was decoded: as its HEADERS frame
%% arrived with a body still to come (`await_body/4`, `raise_body_cap/5`),
%% else now, at dispatch.
-spec headers_at(#h3_stream{}) -> integer().
headers_at(#h3_stream{headers_at = undefined}) -> erlang:monotonic_time(millisecond);
headers_at(#h3_stream{headers_at = At}) -> At.

%% The body a request is dispatched with: the one buffered, or, for a
%% manual-mode stream still receiving it, `reading` (a body reader).
-spec request_body(#h3_stream{}) -> iodata() | reading.
request_body(#h3_stream{manual = true}) -> reading;
request_body(#h3_stream{body = Body}) -> Body.

%% RFC 9114 §4.2.2: a request whose decoded field section exceeds the
%% advertised MAX_FIELD_SECTION_SIZE gets 431. The request stream has
%% already ended (we dispatch at stream close), so no `stop_sending` is
%% needed — just answer and drop the stream.
-spec respond_field_section_too_large(#h3{}, non_neg_integer()) -> #h3{}.
respond_field_section_too_large(#h3{cfg = #h3_cfg{conn = Conn}} = State, StreamId) ->
    ok = roadrunner_http3_stream_worker:send_buffered(
        Conn,
        StreamId,
        431,
        [{~"content-type", ~"text/plain"}],
        ~"Request Header Fields Too Large"
    ),
    drop_stream(State, StreamId).

-spec dispatch_decoded(
    #h3{}, non_neg_integer(), roadrunner_http:headers(), iodata() | reading, integer()
) ->
    handle_result().
dispatch_decoded(State, StreamId, Headers, Body, HeadersAt) ->
    {Built, State1} = new_request(State, Headers, Body, HeadersAt),
    case Built of
        {error, Reason} when Reason =:= not_implemented; Reason =:= unsupported_expectation ->
            %% A well-formed request roadrunner can't serve, answered as on
            %% HTTP/1.1, then the stream dropped: 501 for a CONNECT (no
            %% tunnels), 417 for an expectation other than `100-continue`.
            ok = roadrunner_http3_stream_worker:send_buffered(
                State1#h3.cfg#h3_cfg.conn,
                StreamId,
                roadrunner_conn:parse_error_status(Reason),
                [],
                ~""
            ),
            drop_stream(State1, StreamId);
        {error, _} ->
            %% Malformed request (bad/missing pseudo-headers, a
            %% connection-specific header) — RFC 9114 §4.1.2 / §4.2:
            %% stream error H3_MESSAGE_ERROR.
            reset_and_drop(State1, StreamId, ?H3_MESSAGE_ERROR);
        {ok, Req0} ->
            %% Counted once its request is built, as HTTP/1.1 counts one
            %% once its head parses: whatever answers it from here on.
            ok = count_request(State),
            Req = with_body(Req0, Body, StreamId, State),
            case rate_limit_refused(State1, StreamId, Req) of
                {refused, State2} ->
                    %% Per-peer rate exceeded: 429 + Retry-After sent, stream
                    %% dropped. 429 (not H3_REQUEST_REJECTED) so the client backs
                    %% off per Retry-After instead of retrying immediately. Or
                    %% the listener's bucket store is gone: the stream reset.
                    State2;
                ok ->
                    dispatch_with_slot(State1, StreamId, Req)
            end
    end.

%% The request its field section makes, with its id and its client's address
%% (`real_ip`).
-spec new_request(#h3{}, roadrunner_http:headers(), iodata() | reading, integer()) ->
    {{ok, roadrunner_req:request()} | {error, roadrunner_http3_request:build_error()}, #h3{}}.
new_request(#h3{peer = Peer, real_ip = RealIp} = State, Headers, Body, HeadersAt) ->
    {ReqId, NewBuf} = roadrunner_conn:generate_request_id(State#h3.req_id_buffer),
    RequestContext = roadrunner_http:request_context(
        Peer,
        State#h3.cfg#h3_cfg.conn_info,
        https,
        State#h3.cfg#h3_cfg.listener_name,
        ReqId,
        HeadersAt
    ),
    State1 = State#h3{req_id_buffer = NewBuf},
    case build_request(Headers, Body, RequestContext) of
        {ok, Req0} ->
            Req = roadrunner_conn:with_client_ip(Req0, RealIp, Peer),
            {{ok, roadrunner_conn:with_logged_query(Req, State#h3.cfg#h3_cfg.proto_opts)}, State1};
        {error, _} = Error ->
            {Error, State1}
    end.

-spec build_request(
    roadrunner_http:headers(), iodata() | reading, roadrunner_http:request_context()
) ->
    {ok, roadrunner_req:request()} | {error, roadrunner_http3_request:build_error()}.
build_request(Headers, reading, RequestContext) ->
    roadrunner_http3_request:from_headers_reading(Headers, RequestContext);
build_request(Headers, Body, RequestContext) ->
    roadrunner_http3_request:from_headers(Headers, Body, RequestContext).

%% A manual-mode request reads its body through a reader instead of the
%% buffered `body`, within the listener's `request_timeout`. One whose body
%% came whole with its headers (HEADERS, DATA and FIN in one chunk) reads it
%% through a reader too, so a read with a `length` gets pieces of that
%% length whatever way the body arrived.
-spec with_body(roadrunner_req:request(), iodata() | reading, non_neg_integer(), #h3{}) ->
    roadrunner_req:request().
with_body(Req, reading, StreamId, #h3{
    cfg = #h3_cfg{proto_opts = #proto_opts{request_timeout = Timeout}, max_content_length = MaxLen},
    streams = Streams
}) ->
    #{StreamId := #h3_stream{continue_owed = ContinueOwed}} = Streams,
    roadrunner_conn:with_body_reader(Req, StreamId, Timeout, MaxLen, ContinueOwed);
with_body(Req, Body, StreamId, #h3{
    cfg = #h3_cfg{body_buffering = manual, max_content_length = MaxLen}, streams = Streams
}) ->
    #{StreamId := #h3_stream{body_len = Len}} = Streams,
    roadrunner_conn:with_arrived_body_reader(Req, Body, Len, MaxLen);
with_body(Req, _Body, _StreamId, _State) ->
    Req.

%% Acquire the listener-wide in-flight slot, unless the request took it
%% before its body (`slot_before_body/4`), and spawn the stream worker, or
%% refuse with retry-safe H3_REQUEST_REJECTED at the ceiling (a `503` with
%% `Retry-After` on a shed listener).
-spec dispatch_with_slot(#h3{}, non_neg_integer(), roadrunner_req:request()) ->
    handle_result().
dispatch_with_slot(#h3{streams = Streams, arriving = Arriving} = State0, StreamId, Req) ->
    State1 = State0#h3{arriving = maps:remove(StreamId, Arriving)},
    Admission =
        case Arriving of
            #{StreamId := {_Since, true}} -> true;
            #{} -> acquire_slot(State1, StreamId)
        end,
    case Admission of
        true ->
            {WorkerPid, MonRef} = start_worker(State1, StreamId, Req),
            %% The worker owns the response now, tracked by its monitor
            %% ref; drop the (no-longer-needed) frame-accumulation entry
            %% so the streams map only ever holds in-progress requests.
            %% Record the pid too so a peer reset can reach the worker.
            State1#h3{
                streams = dispatched(Streams, StreamId),
                worker_refs = (State1#h3.worker_refs)#{MonRef => StreamId},
                worker_pids = (State1#h3.worker_pids)#{StreamId => WorkerPid}
            };
        queued ->
            %% Over the ceiling, but this listener parks rather than
            %% sheds. Keep the assembled request and return to the loop;
            %% the grant arrives as a message.
            State1#h3{
                streams = dispatched(Streams, StreamId),
                awaiting_slot = (State1#h3.awaiting_slot)#{StreamId => Req},
                parked = true
            };
        false ->
            %% Listener-wide in-flight ceiling reached — refuse the
            %% stream (retry-safe H3_REQUEST_REJECTED) without spawning
            %% a worker.
            ok = throttle_stream(State1),
            reset_and_drop(State1, StreamId, ?H3_REQUEST_REJECTED);
        {shed, RetryAfter} ->
            %% Over the ceiling on a shed listener: 503 + Retry-After, no
            %% worker spawned, so the client waits instead of retrying.
            ok = throttle_stream(State1),
            retry_later(State1, StreamId, 503, RetryAfter)
    end.

%% A dispatched request leaves the streams map, which only holds requests
%% still being received; a manual-mode one is still receiving its body for
%% the worker, so it stays.
-spec dispatched(streams(), non_neg_integer()) -> streams().
dispatched(Streams, StreamId) ->
    case Streams of
        #{StreamId := #h3_stream{manual = true}} -> Streams;
        _ -> maps:remove(StreamId, Streams)
    end.

%% A parked request's admission resolved. `granted` means the queue has
%% already taken the slot on our behalf, so a request that has gone away
%% in the meantime must hand it back rather than drop it.
-spec handle_slot(#h3{}, non_neg_integer(), granted | timeout | full) -> #h3{}.
handle_slot(#h3{awaiting_slot = Awaiting} = State, StreamId, granted) ->
    case Awaiting of
        #{StreamId := Req} ->
            State1 = State#h3{awaiting_slot = maps:remove(StreamId, Awaiting)},
            {WorkerPid, MonRef} = start_worker(State1, StreamId, Req),
            State1#h3{
                worker_refs = (State1#h3.worker_refs)#{MonRef => StreamId},
                worker_pids = (State1#h3.worker_pids)#{StreamId => WorkerPid}
            };
        _ ->
            give_back_slot(State)
    end;
handle_slot(#h3{awaiting_slot = Awaiting} = State, StreamId, _Refused) ->
    case Awaiting of
        #{StreamId := _} ->
            State1 = State#h3{awaiting_slot = maps:remove(StreamId, Awaiting)},
            ok = throttle_stream(State1),
            reset_and_drop(State1, StreamId, ?H3_REQUEST_REJECTED);
        _ ->
            State
    end.

-spec give_back_slot(#h3{}) -> #h3{}.
give_back_slot(State) ->
    ok = roadrunner_conn:release_request_slot(
        State#h3.cfg#h3_cfg.max_concurrent_requests,
        State#h3.cfg#h3_cfg.inflight_counter,
        State#h3.cfg#h3_cfg.slot_cell,
        State#h3.cfg#h3_cfg.overload
    ),
    State.

%% A worker exit: normal means it handed its response, FIN included, to the
%% QUIC connection (drop the stream; the connection sends what flow control
%% still holds); abnormal (QPACK decompression, malformed
%% pseudo-headers, response encoding) resets the stream, leaving the
%% connection's other streams untouched.
-spec handle_worker_down(#h3{}, reference(), term()) -> #h3{}.
handle_worker_down(#h3{worker_refs = WorkerRefs, worker_pids = WorkerPids} = State, MonRef, Reason) ->
    %% Every monitor the loop holds is a stream worker (the QUIC conn is
    %% linked, not monitored), so the ref is always present.
    {StreamId, WorkerRefs1} = maps:take(MonRef, WorkerRefs),
    %% Release the in-flight slot exactly once, tied to removing the worker
    %% ref so it is accounted for by this `DOWN` or by the conn's clean
    %% exit, never both.
    ok = roadrunner_conn:release_request_slot(
        State#h3.cfg#h3_cfg.max_concurrent_requests,
        State#h3.cfg#h3_cfg.inflight_counter,
        State#h3.cfg#h3_cfg.slot_cell,
        State#h3.cfg#h3_cfg.overload
    ),
    State1 = State#h3{worker_refs = WorkerRefs1, worker_pids = maps:remove(StreamId, WorkerPids)},
    case Reason of
        normal ->
            release_cancelled(drop_stream(State1, StreamId), StreamId);
        roadrunner_listener_gone ->
            %% It found the listener's routes gone before it ran anything
            %% (`roadrunner_stream_worker:run/7`).
            refuse_gone(State1, StreamId);
        _ ->
            %% A worker that died after dispatch is a genuine internal
            %% failure (e.g. a response-encoding crash) — H3_INTERNAL_ERROR.
            reset_and_drop(State1, StreamId, ?H3_INTERNAL_ERROR)
    end.

%% Reset a request stream we stop serving, with a QPACK Stream
%% Cancellation (RFC 9204 §4.4.2): it may hold sections never decoded. Both
%% directions end (RFC 9114 §4.1.1): a client whose request is still coming
%% is asked to stop, or it would go on with an upload nobody reads. The QUIC
%% connection knows whether it is, and sends no second STOP_SENDING for the
%% one `drop_stream/2` may ask for.
-spec reset_and_drop(#h3{}, non_neg_integer(), non_neg_integer()) -> #h3{}.
reset_and_drop(
    #h3{cfg = #h3_cfg{conn = Conn}, worker_pids = WorkerPids} = State, StreamId, ErrorCode
) ->
    ok = reset_stream(Conn, StreamId, ErrorCode),
    ok = stop_sending(Conn, StreamId, ErrorCode),
    ok = stream_cancellation(State, StreamId),
    Dropped = drop_stream(withdraw_parked(State, StreamId), StreamId),
    %% Released to the QUIC connection once no worker writes to it: now if
    %% none runs (none ran, or it is gone), else when it ends
    %% (`release_cancelled/2`), so its writes keep failing until then
    %% instead of finding the stream pruned.
    case WorkerPids of
        #{StreamId := _} ->
            Cancelled = Dropped#h3.cancelled,
            Dropped#h3{cancelled = Cancelled#{StreamId => []}};
        #{} ->
            release_stream(Dropped, StreamId)
    end.

%% Bump the cumulative throttled counter and emit the throttled telemetry
%% when a stream is refused at the `max_concurrent_requests` ceiling.
-spec throttle_stream(#h3{}) -> ok.
throttle_stream(#h3{
    cfg = #h3_cfg{
        proto_opts = #proto_opts{throttled_counter = Counter}, listener_name = ListenerName
    }
}) ->
    roadrunner_conn:throttled_telemetry(ListenerName, Counter, max_concurrent_requests).

%% Per-peer rate-limit gate before spawning a stream worker. `ok` to proceed;
%% `{refused, State1}` after sending `429` + `Retry-After` as a buffered
%% response and dropping the stream (the rate was exceeded). 429 (not
%% H3_REQUEST_REJECTED) so the client honors `Retry-After` instead of retrying
%% the request immediately. The guard being off (`undefined`) or a missing peer
%% IP proceeds. A bucket store gone with the listener rejects the request
%% retry-safe (`refuse_gone/2`).
-spec rate_limit_refused(#h3{}, non_neg_integer(), roadrunner_req:request()) ->
    ok | {refused, #h3{}}.
rate_limit_refused(
    #h3{cfg = #h3_cfg{listener_name = ListenerName}, rate_limit = RateLimit} = State, StreamId, Req
) ->
    case roadrunner_conn:rate_limit(RateLimit, Req, ListenerName) of
        allow ->
            ok;
        {deny, RetryAfter} ->
            {refused, retry_later(State, StreamId, 429, RetryAfter)};
        listener_gone ->
            {refused, refuse_gone(State, StreamId)}
    end.

%% A request that found its listener's routes or rate-limit store gone. An
%% HTTP/3 connection closes with its listener's QUIC sockets, so this is a
%% request caught while the listener stops. Nothing ran: the request is
%% rejected retry-safe (H3_REQUEST_REJECTED, RFC 9114 §4.1.1) and the
%% connection winds down as on a drain, since its next requests would find
%% the same.
-spec refuse_gone(#h3{}, non_neg_integer()) -> #h3{}.
refuse_gone(State, StreamId) ->
    start_drain(
        reset_and_drop(State, StreamId, ?H3_REQUEST_REJECTED), erlang:monotonic_time(millisecond)
    ).

%% A bodyless `429` (over the per-peer rate) or `503` (shed at the
%% in-flight ceiling) with `Retry-After` as a buffered response, then the
%% stream dropped.
-spec retry_later(#h3{}, non_neg_integer(), 429 | 503, pos_integer()) -> #h3{}.
retry_later(#h3{cfg = #h3_cfg{conn = Conn}} = State, StreamId, Status, RetryAfter) ->
    ok = roadrunner_http3_stream_worker:send_buffered(
        Conn, StreamId, Status, [{~"retry-after", integer_to_binary(RetryAfter)}], ~""
    ),
    drop_stream(State, StreamId).

%% A connection error (RFC 9114 §8): close the QUIC connection with the
%% h3 error code + reason, then run the normal teardown. The peer sees
%% CONNECTION_CLOSE; the linked conn process stopping ends this loop too,
%% but we tear down explicitly so the slot is released and telemetry
%% fires regardless.
-spec close_connection(
    #h3{}, non_neg_integer(), binary(), roadrunner_event_handler:close_reason()
) -> ok.
close_connection(#h3{cfg = #h3_cfg{conn = Conn}} = State, ErrorCode, Reason, CloseReason) ->
    _ = while_up(fun(C) -> roadrunner_quic:close(C, ErrorCode, Reason) end, Conn),
    terminate(State, CloseReason).

-spec conn_error(#h3{}, non_neg_integer(), binary()) -> ok.
conn_error(State, ErrorCode, Reason) ->
    close_connection(State, ErrorCode, Reason, {protocol_error, ErrorCode}).

%% The QUIC connection's own close: the graceful close of a drain once its
%% last response went out, the close its listener's shutdown made (a stop,
%% or the end of a drain), the peer's CONNECTION_CLOSE or stateless reset,
%% the idle timeout, a client that acknowledged nothing for all of
%% `send_timeout` (reported as a write that timed out on TCP is), or a local
%% transport failure.
-spec closed_reason({peer, non_neg_integer() | stateless_reset} | {local, atom()} | drained) ->
    roadrunner_event_handler:close_reason().
closed_reason(drained) -> drained;
closed_reason({local, shutdown}) -> drained;
closed_reason({peer, _ErrorCode}) -> peer_closed;
closed_reason({local, idle_timeout}) -> keep_alive_timeout;
closed_reason({local, send_timeout}) -> {transport, timeout};
closed_reason(Reason) -> {transport, Reason}.

%% Forget a request stream, unless its client is still sending on it. A
%% manual-mode stream whose client has not finished (no FIN yet) is
%% stopped instead: the client is asked to stop sending (STOP_SENDING
%% H3_NO_ERROR), and a `discarding` marker drops what is already in flight
%% rather than reading it as a new request. A marker stays until the
%% client's FIN or reset frees it (`handle_request_stream/4`,
%% `handle_stream_reset/2`), or the stream's release (`release_stream/2`),
%% even once the stream's worker is gone. As the
%% rest of its frames go unread, trailers among them, the encoder gets a
%% QPACK Stream Cancellation (RFC 9204 §4.4.2). So does a manual-mode
%% stream whose worker is done while its trailers are blocked; the FIN it
%% may have held decides whether its client is still sending.
-spec drop_stream(#h3{}, non_neg_integer()) -> #h3{}.
drop_stream(State, StreamId) ->
    drop_settled(settled(State, StreamId), StreamId).

-spec drop_settled(#h3{}, non_neg_integer()) -> #h3{}.
drop_settled(#h3{blocked = Blocked, streams = Streams} = State, StreamId) when
    is_map_key(StreamId, Blocked)
->
    #{StreamId := #h3_stream{blocked = {_Ric, Fin, _Held}}} = Streams,
    #h3{streams = Streams1} = State1 = forget_blocked(State, StreamId),
    case Fin of
        true ->
            ok = stream_cancellation(State1, StreamId),
            State1#h3{streams = maps:remove(StreamId, Streams1)};
        false ->
            discard_stream(State1, StreamId)
    end;
drop_settled(#h3{streams = Streams} = State, StreamId) ->
    case Streams of
        #{StreamId := discarding} ->
            State;
        #{StreamId := #h3_stream{manual = true, fin = false}} ->
            discard_stream(State, StreamId);
        _ ->
            State#h3{streams = maps:remove(StreamId, Streams)}
    end.

%% A request stream whose request side is still sending, though we serve it
%% no further: ask the peer to stop, and keep the stream's id to discard what
%% it still sends, which would otherwise be taken for a new request.
-spec discard_stream(#h3{}, non_neg_integer()) -> #h3{}.
discard_stream(State0, StreamId) ->
    #h3{cfg = #h3_cfg{conn = Conn}, streams = Streams} = State = settled(State0, StreamId),
    ok = stop_sending(Conn, StreamId, ?H3_NO_ERROR),
    ok = stream_cancellation(State, StreamId),
    State#h3{streams = Streams#{StreamId := discarding}}.

%% The in-flight slots the loop still holds as it ends, counted in its
%% cell: one per worker not yet seen ending (`worker_pids`), plus any grant
%% on its way. A worker still running keeps its slot after the connection
%% is gone: it is handed to the listener's slot keeper, which releases it
%% when the worker ends (`roadrunner_conn:hand_off_request_slots/7`).
%% Releasing it here instead would let a client that drops its connection
%% and opens another run handlers past `max_concurrent_requests`. A loop
%% killed outright never gets here: the slot keeper
%% (for a loop that parked a request) or the listener's reaper
%% (`slot_reconciliation`, with a last pass as the listener stops) empties
%% its cell instead, and its workers still running stop counting then.
-spec hand_off_slots(#h3{}) -> ok.
hand_off_slots(#h3{cfg = #h3_cfg{slot_cell = undefined}}) ->
    ok;
hand_off_slots(#h3{
    cfg = #h3_cfg{
        proto_opts = #proto_opts{slot_keeper = Keeper, slot_keeper_stopping = Stopping},
        max_concurrent_requests = Max,
        inflight_counter = Counter,
        slot_cell = Cell,
        overload = Overload
    },
    worker_pids = Pids,
    parked = Parked
}) ->
    roadrunner_conn:hand_off_request_slots(
        {Keeper, Stopping}, Cell, maps:values(Pids), Parked, Max, Counter, Overload
    ).

-spec terminate(#h3{}, roadrunner_event_handler:close_reason()) -> ok.
terminate(#h3{cfg = #h3_cfg{proto_opts = ProtoOpts, conn_span = ConnSpan}} = State, Reason) ->
    ok = hand_off_slots(State),
    ok = roadrunner_event:listener_conn_close(ConnSpan, 0, Reason),
    release_conn(ProtoOpts).

%% Leave the drain registry and give back the `max_clients` slot.
-spec release_conn(roadrunner_conn:proto_opts()) -> ok.
release_conn(ProtoOpts) ->
    roadrunner_conn:leave(roadrunner_conn:close_opts(ProtoOpts)).
