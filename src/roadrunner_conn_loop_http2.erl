-module(roadrunner_conn_loop_http2).
-moduledoc false.

-include("roadrunner_proto_opts.hrl").
-include("roadrunner_crash.hrl").

%% HTTP/2 (RFC 9113) connection process.
%%
%% Driven by either TLS ALPN-negotiated `h2` or a plaintext connection
%% with prior knowledge (RFC 9113 §3.3): every connection on a
%% `protocols => [http2]` listener, and on an `[http1, http2]` one each
%% connection that opens with the preface (`preface/1`).
%% The dispatch decision lives in `roadrunner_conn_loop:serve/6`;
%% this module is transport-agnostic and reads frames via
%% `roadrunner_transport:recv/3` either way.
%%
%% Phase H8b — true multiplexing with per-stream workers. The conn
%% process owns:
%%
%% - the active-mode socket (sole reader / writer of bytes),
%% - the HPACK encoder / decoder (single context per direction
%%   shared across all streams),
%% - the connection-level flow-control windows and per-stream
%%   windows / pending-send queues,
%% - a `streams` map keyed by stream id, and `workers` mapping
%%   worker pids back to stream ids for `'DOWN'` correlation.
%%
%% Once a request stream finishes receiving (HEADERS + body +
%% END_STREAM), the conn spawns a `roadrunner_http2_stream_worker`
%% process. The worker resolves the route, runs middleware + handler,
%% and translates the response into messages back to the conn:
%%
%% ```
%% {h2_send_headers, Worker, Ref, StreamId, Status, Headers, EndStream}
%% {h2_send_data,    Worker, Ref, StreamId, Data, Size, EndStream}
%% {h2_send_trailers, Worker, Ref, StreamId, Trailers}
%% {h2_send_response, StreamId, Status, Headers, Body, BodyLen, Trailers}
%% ```
%%
%% The worker sizes `Data` / `Body` itself (`Size` / `BodyLen` are their
%% `iolist_size/1`), so a handler's non-iodata body crashes that worker
%% alone rather than this process, which every stream shares.
%%
%% The conn replies `{h2_send_ack, Ref}` once the corresponding
%% frame(s) are on the wire — so workers are synchronously
%% back-pressured against flow control without buffering. When the
%% stream is reset with the write unsent (or was already gone), it
%% answers `{h2_send_reset, Ref, StreamId, Why}` instead: every write
%% gets one answer, tagged with its `Ref`, while the conn lives, so no
%% worker waits on a write the conn dropped
%% (`roadrunner_http2_worker_sync:sync/2`). The
%% buffered `h2_send_response` is the exception: it is the worker's
%% final message, so it carries no ack and the conn owns whatever of
%% the body flow control still holds after the worker exits.
%%
%% Workers are spawn_monitored (NOT linked) so a handler crash
%% resets only the affected stream — `'DOWN'` triggers
%% `RST_STREAM(INTERNAL_ERROR)` and the other in-flight streams
%% keep running. `MAX_CONCURRENT_STREAMS` is advertised (default 100,
%% overridable via the `max_concurrent_streams` http2 listener opt);
%% HEADERS beyond that limit get `RST_STREAM(REFUSED_STREAM)`. A worker
%% whose stream is reset is told, not stopped, and counts toward the limit
%% until it exits (`reset_workers`), so resetting streams cannot run more
%% handlers at once than the limit (CVE-2023-44487, rapid reset).
%%
%% Until the client acknowledges our SETTINGS the limit is not yet in
%% force (RFC 9113 §6.5.2: SETTINGS_MAX_CONCURRENT_STREAMS is initially
%% unlimited; §6.5.3: only the ACK says our values apply), so a client
%% that sends a burst of requests along with its preface, before it has
%% read our SETTINGS, is not refused for it. The streams it opens then are
%% held to `?PRE_SETTINGS_STREAMS`, or the advertised limit when that is
%% higher, but no more handlers run at once than the advertised limit: a
%% stream over it waits, decoded but not dispatched, and is dispatched as
%% a running one is done, oldest first (`queued`). A stream whose handler
%% ended keeps its turn while flow control holds its response back, so the
%% conn holds no more of those responses than the limit either. Once the
%% ACK arrives, new streams over the advertised limit are refused, and the
%% ones already open run to their end.
%%
%% Client header limit (RFC 9113 §6.5.2): a client that sent
%% SETTINGS_MAX_HEADER_LIST_SIZE may treat a larger header section as
%% malformed. The conn records the value and hands it to each worker it
%% spawns, and the worker keeps its response within it (a 500 in place of
%% headers over it; for trailers over it a crash, which the `'DOWN'` turns
%% into a stream reset), so the status the worker reports is the one
%% sent. The conn itself does not check. The
%% setting is advisory (§10.5.1): a value lowered by a later SETTINGS
%% frame holds for the workers spawned after it, not those already
%% running.
%%
%% Response shapes supported:
%%
%% | shape | h2 |
%% |---|---|
%% | `{Status, Headers, Body}` (buffered) | yes |
%% | `{stream, _, _, Fun}` | yes |
%% | `{loop, _}` | yes (worker enters handle_info loop) |
%% | `{sendfile, _}` | yes (chunked DATA via the stream-response engine) |
%% | `{send, _, Fun}` | yes (each `roadrunner_send` call as its shape) |
%% | `{websocket, ...}`, `roadrunner_send:websocket/4` | 501 (RFC 8441, roadmap) |

-export([enter/6, enter/7, handshake_timeout/0, preface/1]).

%% Hibernate continuation — invoked via `erlang:hibernate/3` when an
%% idle conn parks past `hibernate_after`. Must stay exported so the
%% runtime can re-enter the loop on wake.
-export([recv_more_hib/2]).

%% RFC 9113 §3.4 client connection preface — fixed 24 bytes.
-define(PREFACE, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n").
-define(PREFACE_LEN, 24).

%% Read-deadline caps for the handshake and idle states. Tests
%% override via `persistent_term:put/2` on `{?MODULE, handshake_timeout}`
%% / `{?MODULE, idle_timeout}` so the timeout branches are exercisable
%% without forcing 10–60 s waits per case. The idle one is the listener's
%% `keep_alive_timeout`.
-define(HANDSHAKE_TIMEOUT_DEFAULT, 10_000).
%% The shortest idle wait an HTTP/2 conn takes from `keep_alive_timeout`:
%% shorter would close it before a client's first request, or before a
%% client could answer the liveness PING. A value of 0 means "no keep-alive
%% wait" on HTTP/1.1, which has no HTTP/2 counterpart.
-define(MIN_IDLE_TIMEOUT, 1_000).

%% Opaque data of the PING a conn still serving sends when its idle timeout
%% passes with nothing heard (`recv_idle_expired/1`).
-define(LIVENESS_PING, ~"rr-alive").
%% Opaque data of the PING that follows a graceful close's first GOAWAY
%% (`announce_goaway/2`): its ACK says the client has seen that GOAWAY.
-define(GOAWAY_PING, ~"rr-drain").
%% The longest a drain waits for that ACK, which takes a round trip. A client that has
%% vanished never sends it, and the drain waits for every connection.
-define(DRAIN_PING_MS, 1_000).
%% The largest stream id (RFC 9113 §5.1.1), which the first GOAWAY of a
%% graceful close names so that no stream the client opened is refused.
-define(MAX_STREAM_ID, 16#7FFFFFFF).
%% The least time between two client PINGs with no stream open when the
%% `ping_policy` does not permit PINGs without one: gRPC's (grpc-go's
%% `defaultPingTimeout`, gRPC core's no-call ping interval), 2 hours.
-define(PING_IDLE_MIN_TIME, 7_200_000).
%% Debug data of the GOAWAY that closes a conn for its PINGs: what gRPC
%% servers send, and gRPC clients look for to ping less.
-define(TOO_MANY_PINGS, ~"too_many_pings").
%% How many of the streams it reset a conn remembers, to ignore what the
%% peer still sends on them (`remember_reset/2`).
-define(RESET_MEMORY, 128).

%% What each HEADERS or DATA frame the conn sends takes off the count of
%% frames that serve nothing (`control_credit/2`): a client reading a
%% response sends a WINDOW_UPDATE or two (stream and connection) per DATA
%% frame it reads, so 4 leaves it room, while a client that buys a frame
%% from the server at a time (a WINDOW_UPDATE for one byte) gains few
%% frames of its own for each.
-define(CONTROL_CREDIT, 4).
%% How many looks at all streams a client gets at once for its SETTINGS, and
%% the time in ms that brings it one more of them (`flush_after_settings/1`).
-define(SETTINGS_LOOKS, 10).
-define(SETTINGS_WAIT, 100).

%% RFC 9113 §6.5.2 default `MAX_FRAME_SIZE`.
-define(MAX_FRAME_SIZE, 16_384).

%% DATA that waited for credit goes on once there is this much for it
%% (`worthwhile/1`), and the credit adds up until then. A client that gives
%% back what each frame took would else get frames that only ever get
%% smaller: two streams that meet at the end of a window split a frame, and
%% its two parts never come together again.
-define(WORTHWHILE, 4096).
%% The least that counts as much for a client with small windows. One whose
%% windows are smaller still gets each of them after `?CREDIT_WAIT`: without
%% this floor a window of one byte would bring a frame for each byte.
-define(LEAST_WORTHWHILE, 256).
%% RFC 9113 §6.9.2: the connection's window at the start. No SETTINGS change it.
-define(CONN_WINDOW, 65535).
%% How long DATA waits for more credit than there is, in ms. A client may
%% give none before it has all of its window's worth.
-define(CREDIT_WAIT, 100).

%% How much of what the workers sent that waits in the mailbox goes out in one
%% write (`gather/6`): no more is taken once it holds this many bytes, or
%% what this many of them sent. Both bound how long the first one
%% waits for the write, and how long the messages behind them wait for their
%% turn. The bytes are 4 frames' worth, with room for one more response under
%% the size a send is sliced at (`roadrunner_transport:send/3`).
-define(GATHER_BYTES, 65_536).
-define(GATHER_WRITES, 64).

%% The least and the most heap of this process while its connection is busy, in
%% words (`roadrunner_busy_heap`): 21 and 230 KB, steps of the emulator's
%% heap-size ladder. The least is the one of HTTP/1.1. With a larger one the
%% many connections that are hardly busy would hold more than that saves them.
-define(BUSY_HEAP, {2586, 28690}).

%% Default cap on a request's assembled HEADERS+CONTINUATION block. A
%% request over it is answered 431 on its own stream, its block still
%% decoded (HPACK state is per connection, RFC 9113 §4.3). Overridable per
%% listener via the `max_header_block` http2 opt. h1 and h3 have their own
%% header-block caps (each separately configurable; h1 defaults to 10240, h3
%% to 16384).
-define(MAX_HEADER_BLOCK, 16_384).

%% Default SETTINGS_MAX_HEADER_LIST_SIZE: 2x the encoded-block cap. The
%% decoded list is always larger than the compressed block (the +32/field
%% overhead alone pushes it up), so giving it headroom over `max_header_block`
%% means the decoded gate only fires on genuinely huge header sets. When the
%% encoded cap is overridden, the default tracks it (`2 * max_header_block`).
%%
%% The larger of the two is the most the conn assembles of one block (the
%% `header_block_ceiling`). Each frame is bounded to MAX_FRAME_SIZE, but the
%% number of CONTINUATION frames is not, so without a ceiling a peer could
%% grow a block without bound (the HTTP/2 CONTINUATION Flood); past it the
%% connection ends with GOAWAY(ENHANCE_YOUR_CALM). A client that keeps to
%% the advertised list size and sends its headers plain or Huffman-coded
%% as encoders usually do stays under it: a field then encodes in about
%% its name and value plus a few length bytes, under the 32 bytes the list
%% size counts for it. Huffman coding can make a string longer than it is
%% (RFC 7541 §5.2: a backslash takes 19 bits), so a block of such strings can
%% pass the ceiling while its list size does not; the setting is advisory
%% (RFC 9113 §6.5.2).
-define(DEFAULT_MAX_HEADER_LIST_SIZE, (2 * ?MAX_HEADER_BLOCK)).

%% RFC 7541 §4.2 default HPACK dynamic-table size: what we tell the peer
%% its encoder may use (our decoder), and the ceiling we hold our own
%% encoder to even when the peer advertises a larger table.
-define(HPACK_TABLE_SIZE, 4096).

%% RFC 9113 §6.9.2 initial window size for both the connection and
%% each stream.
-define(INITIAL_WINDOW, 65535).

%% Default recv-window peaks. RFC 9113 doesn't mandate them; they're
%% policy. A stream's upload rate is bounded by its window over the round
%% trip, so the RFC 9113 §6.9.2 baseline of 65535 caps one upload at about
%% 0.6 MB/s over a 100 ms RTT. Every stream still opens at that baseline
%% (we advertise no SETTINGS_INITIAL_WINDOW_SIZE), so a stream we refuse
%% or reject before reading its body can draw at most 65535 bytes; its
%% window grows to the peak with its first refill, once its DATA is taken
%% (on arrival in auto mode, as the worker reads in manual mode). 16 MB
%% per stream keeps a single upload at about 160 MB/s over a 100 ms RTT.
%% The connection window bounds no memory (its credit is returned as DATA
%% arrives, refused or not), so it is the largest a window may be (RFC
%% 9113 §6.9.1). Credit for a buffered (auto-mode) body is returned as it
%% arrives, so the stream peak bounds the rate, not the memory a body
%% takes, which `max_content_length` bounds; in manual mode a stream holds
%% at most its peak until its worker reads. Each window is refilled once
%% it drops below half its peak, unless `window_refill_threshold` sets one
%% threshold for both. `roadrunner_listener:opts()` carries the override
%% knobs as nested `http2` sub-opts (`conn_window`, `stream_window`,
%% `window_refill_threshold`). Defaults here mirror the listener's for
%% static record initialization; runtime values come from the `http2_*`
%% fields of the connection options (`#proto_opts{}`).
-define(DEFAULT_CONN_RECV_WINDOW, 16#7FFFFFFF).
-define(DEFAULT_STREAM_RECV_WINDOW, 16_777_216).

%% Hard upper bound on a flow-control window per RFC 9113 §6.9.1
%% (signed 31-bit). Increments that would push past this are a
%% FLOW_CONTROL_ERROR.
-define(MAX_WINDOW, 16#7FFFFFFF).

%% Default cap on concurrent client-initiated streams (Phase H8b lifted
%% it from 1 serial to 100). Overridable per listener via the
%% `max_concurrent_streams` http2 opt; clients exceeding the live cap get
%% RST_STREAM(REFUSED_STREAM) on the over-limit HEADERS.
-define(MAX_CONCURRENT_STREAMS, 100).

%% The most streams a client may have open before it acknowledges our
%% SETTINGS, when we advertise fewer (`stream_limit`). RFC 9113 §6.5.2
%% recommends SETTINGS_MAX_CONCURRENT_STREAMS be no smaller than 100, so a
%% client that starts sending before it has our SETTINGS typically allows
%% itself 100 streams. Those over `max_concurrent_streams` wait for a
%% running one to be done (`queued`). A client that never acknowledges stays
%% held to this many, and one that opens more is refused with the
%% retry-safe REFUSED_STREAM (§8.7), so it bounds what a connection can
%% hold.
-define(PRE_SETTINGS_STREAMS, 100).

-define(GOAWAY(LastStreamId, ErrorCode),
    roadrunner_http2_frame:encode({goaway, (LastStreamId), (ErrorCode), <<>>})
).

-type stream_id() :: pos_integer().

-type reset_why() :: roadrunner_stream_worker:reset_why().

-type stream_state() ::
    open | half_closed_remote | half_closed_local | closed.

%% Pending-send entry. Only DATA frames are ever queued —
%% HEADERS / trailer HEADERS write straight to the wire (HPACK
%% encoding is window-independent). Workers are synchronous so at
%% most one entry can be pending per stream at a time; we still
%% type it as a list to leave room for future enrichment without
%% reshaping callers. A buffered response's body has no worker
%% waiting on it, so its entry carries `undefined` for both the ack
%% ref and the worker. The data is held as one binary (`hold_back/4`).
-type pending_send() ::
    {data, reference() | undefined, pid() | undefined, binary(), data_end()}.

%% What follows the last of a write's DATA: more to come (`false`), nothing
%% (`true`, the DATA carries END_STREAM), or a buffered response's trailers,
%% which carry it.
-type data_end() :: boolean() | {trailers, roadrunner_http:headers()}.

%% What a worker sends (see the top of this module), and whom to answer for it.
-type write() ::
    {
        h2_send_headers,
        pid(),
        reference(),
        stream_id(),
        roadrunner_http:status(),
        roadrunner_http:headers(),
        EndStream :: boolean()
    }
    | {
        h2_send_data,
        pid(),
        reference(),
        stream_id(),
        iodata(),
        Size :: non_neg_integer(),
        EndStream :: boolean()
    }
    | {h2_send_trailers, pid(), reference(), stream_id(), roadrunner_http:headers()}
    | {
        h2_send_response,
        stream_id(),
        roadrunner_http:status(),
        roadrunner_http:headers(),
        iodata(),
        BodyLen :: non_neg_integer(),
        Trailers :: roadrunner_http:headers()
    }.
-type writer() :: {pid(), reference(), stream_id()}.

%% An HTTP/2 stream's state, held in the conn's `streams` map by stream id.
-record(stream, {
    state = open :: stream_state(),
    %% Whether this stream still counts toward the advertised
    %% `max_concurrent_streams` (RFC 9113 §5.1.2: open and half-closed
    %% streams count; a fully closed one does not). Cleared exactly once —
    %% either when both sides have ended or on teardown — while the map
    %% entry itself lives until the worker's DOWN for state cleanup (or,
    %% for a buffered body still queued behind flow control, until that
    %% body drains, see `finish_stream/2`).
    counted = true :: boolean(),
    %% Whether the stream holds an in-flight slot of its own, taken before
    %% its body was read (`slot_before_body/4`), until its worker takes it
    %% over or the stream is dropped (`uncount_stream/2`).
    slot = false :: boolean(),
    %% The request, built and charged to the client's rate at its headers
    %% (`await_body/3`), while the conn buffers its body.
    req = undefined :: undefined | roadrunner_req:request(),
    %% Field block fragments (the HEADERS frame plus any CONTINUATIONs):
    %% a bare binary for a single frame, an iolist once CONTINUATIONs
    %% append, flattened once at finalize.
    header_fragment :: iodata(),
    %% Running byte count of `header_fragment`, so the CONTINUATION-flood
    %% cap can compare against a counter instead of re-measuring the
    %% accumulated block on every frame.
    header_len :: non_neg_integer(),
    end_headers :: boolean(),
    end_stream_seen :: boolean(),
    %% Once decoded, all of them until the request is built, and then only what
    %% its body still to come needs (`roadrunner_conn:kept_headers/1`).
    headers :: undefined | roadrunner_http:headers(),
    %% The DATA payloads received, small ones gathered, as are those that
    %% are a small part of the read they came in
    %% (`roadrunner_http:hold_body/2`).
    body = [] :: iolist(),
    %% Cumulative byte count of received DATA payload, used to
    %% validate against the request's `content-length` header at
    %% END_STREAM (RFC 9113 §8.1.2.6).
    body_len = 0 :: non_neg_integer(),
    %% The body cap: the listener's `max_content_length` until a body
    %% outgrows it and its route raises it (`stream_body_cap/4`), to
    %% `infinity` for a route that sets no cap.
    body_cap :: roadrunner_router:body_limit(),
    send_window :: integer(),
    %% How far the client's updates have opened the send window beyond what
    %% its SETTINGS give each stream (`stream_update_count/5`).
    raised = 0 :: non_neg_integer(),
    recv_window :: non_neg_integer(),
    worker_pid :: undefined | pid(),
    worker_ref :: undefined | reference(),
    pending_sends :: queue:queue(pending_send()),
    %% What the DATA the stream holds back waits for (`hold_back/4`):
    %% `{stream, Since}` its own send window, closed since `Since`
    %% (`erlang:monotonic_time(millisecond)`) with nothing sent on the
    %% stream; `conn` the connection window, timed by the conn's
    %% `conn_stalled_at`; `undefined` once DATA goes out
    %% (`consume_send_window/4`). Past the `send_stall_timeout` the stream
    %% is reset (`reset_stalled/1`).
    stalled = undefined :: undefined | conn | {stream, integer()},
    %% Set on a stream we are resetting with this code until its field
    %% block, possibly still arriving in CONTINUATION frames, is complete
    %% and decoded for its HPACK side effects (`reset_refused/4`); `ignore`
    %% for a late block on a stream we already reset, which gets no reply.
    refused :: undefined | roadrunner_http2_frame:error_code() | ignore,
    %% Manual body mode (`body_buffering => manual`): the worker runs from
    %% the end of the headers and pulls the body (`handle_body_demand/3`),
    %% `body` holding the DATA it has not taken yet. `manual` marks such a
    %% stream. `reader` is the worker waiting for DATA, if it is;
    %% `continue_owed` a 100 Continue the client is holding its body back
    %% for, sent on the worker's first demand; `body_error` why the body
    %% cannot be read (over its cap), told to the worker instead; `declared`
    %% the request's `content-length`, checked as DATA arrives.
    manual = false :: boolean(),
    reader :: undefined | pid(),
    continue_owed = false :: boolean(),
    body_error :: undefined | content_length_too_large,
    declared :: undefined | none | {ok, non_neg_integer()},
    %% When the header block of a request whose body is still to come was
    %% decoded, in `erlang:monotonic_time(millisecond)`: the request's
    %% `headers_at` (`headers_at/1`). Unset for a request dispatched with
    %% its headers.
    headers_at :: undefined | integer()
}).

%% What the connection decides once, as it starts, and never changes:
%% the socket and its messages, the listener options it reads, and what
%% it resolved for its peer. Kept apart from the loop record so the many
%% updates of that record copy one field for all of them.
-record(h2_cfg, {
    socket :: roadrunner_transport:socket(),
    proto_opts :: roadrunner_conn:proto_opts(),
    listener_name :: atom(),
    peer :: roadrunner_event_handler:peer(),
    %% The connection queries each request carries, built once.
    conn_info :: roadrunner_req:conn_info(),
    %% The event handler's span from `listener_accept`, fired by the
    %% HTTP/1.1 fork before `enter/6`.
    conn_span :: roadrunner_event_handler:span(),
    scheme :: http | https,
    %% Active-mode message tags for this transport.
    msg_data :: atom(),
    msg_closed :: atom(),
    msg_error :: atom(),
    msg_passive :: atom(),
    %% Socket read mode: `once` re-arms after every read; `N` arms
    %% `{active, N}` and re-arms on the transport's passive message.
    active :: roadrunner_listener:active(),
    %% Configured peaks + refill thresholds. Read from proto_opts at
    %% `enter/6`. See the `?DEFAULT_*` macros above for the policy
    %% baseline + the listener moduledoc for the override knobs.
    recv_window_peak = ?DEFAULT_CONN_RECV_WINDOW :: pos_integer(),
    stream_recv_window_peak = ?DEFAULT_STREAM_RECV_WINDOW :: pos_integer(),
    recv_window_threshold = ?DEFAULT_CONN_RECV_WINDOW div 2 :: pos_integer(),
    stream_recv_window_threshold = ?DEFAULT_STREAM_RECV_WINDOW div 2 :: pos_integer(),
    %% Max concurrent client-initiated streams: advertised in our SETTINGS
    %% and enforced in `on_headers/5` (as `stream_limit`) once the client
    %% acknowledges them. Read from proto_opts at `enter/6`.
    max_concurrent_streams = ?MAX_CONCURRENT_STREAMS :: pos_integer(),
    %% A request's HEADERS+CONTINUATION block cap: a larger block is
    %% decoded, then answered 431 in `finalize_headers/2`. Read from
    %% proto_opts at `enter/6`.
    max_header_block = ?MAX_HEADER_BLOCK :: pos_integer(),
    %% The most bytes of one block the conn assembles (CONTINUATION-flood
    %% guard), the larger of `max_header_block` and `max_header_list_size`;
    %% past it, GOAWAY(ENHANCE_YOUR_CALM) in `on_continuation/4`.
    header_block_ceiling = ?DEFAULT_MAX_HEADER_LIST_SIZE :: pos_integer(),
    %% Request-body cap (`max_content_length` listener opt); an over-cap
    %% body answers 413 + RST_STREAM(NO_ERROR). Read from proto_opts at
    %% `enter/6`.
    max_content_length :: non_neg_integer(),
    %% `auto` buffers a request's body and starts its worker at END_STREAM;
    %% `manual` starts the worker at the end of the headers and hands it the
    %% body as it reads (`dispatch_reading/3`), within `request_timeout`
    %% from then. Read from proto_opts at `enter/6`.
    body_buffering = auto :: roadrunner_listener:body_buffering(),
    request_timeout :: non_neg_integer(),
    %% How long the client has to finish a header block, or a body the
    %% conn buffers, from when it began (`roadrunner_conn:arrival_timeout/1`).
    arrival_timeout :: non_neg_integer(),
    %% Decoded header-list cap (RFC 9113 §6.5.2 SETTINGS_MAX_HEADER_LIST_SIZE):
    %% advertised in our SETTINGS and enforced after HPACK decode in
    %% `finalize_headers/2`. Read from proto_opts at `enter/6`.
    max_header_list_size = ?DEFAULT_MAX_HEADER_LIST_SIZE :: pos_integer(),
    %% `proto_opts.hibernate_after`, or 0 when unset (the common case).
    %% When > 0 and no streams are in flight, the idle-wait path parks
    %% for this window and hibernates. Read from proto_opts at `enter/6`.
    hibernate_after = 0 :: non_neg_integer(),
    %% Read-deadline cap, cached once at `enter/6` so the per-iteration
    %% idle wait reads a record field instead of re-reading persistent_term
    %% every loop. The persistent_term override (a test hook) is captured
    %% at `enter/6`, so it must be set before connect.
    idle_timeout :: non_neg_integer(),
    %% The client PING policy (`http2_ping_*` proto_opts, `ping_policy/1`):
    %% `off`, or the least time between two PINGs with a stream open and
    %% with none, and the PINGs closer than that a client may send before
    %% the next one closes the conn.
    ping_policy = off :: ping_policy(),
    %% How long a stream may hold DATA back for its flow-control window
    %% with nothing sent before it is reset (the `send_stall_timeout`).
    %% Read from proto_opts at `enter/6`.
    send_stall_timeout = infinity :: roadrunner_listener:wait_ms(),
    %% Precomputed `Alt-Svc` value (h3 co-serving), or `undefined`.
    %% Prepended to every response by `roadrunner_http:auto_headers/2`.
    %% Read from proto_opts at `enter/6`.
    alt_svc = undefined :: binary() | undefined,
    %% In-flight-request slot accounting (cross-listener cap). `infinity`
    %% (default) disables it; `inflight_counter` is the shared gauge.
    %% Read from proto_opts at `enter/6` so the per-stream acquire/release
    %% passes them to `roadrunner_conn` directly. See `dispatch_stream/2`.
    max_concurrent_requests = infinity :: roadrunner_listener:request_cap(),
    inflight_counter :: roadrunner_conn:inflight_counter(),
    %% The conn's own count of the slots it holds
    %% (`roadrunner_conn:with_slot_cell/1`), `undefined` with no ceiling.
    slot_cell = undefined :: roadrunner_conn:slot_cell(),
    %% What happens to a stream that arrives over the ceiling: refuse it
    %% (the default) or park it until a slot frees. Read from proto_opts
    %% at `enter/6` so the per-stream path never re-reads the map.
    overload = refuse :: roadrunner_conn:overload(),
    %% Per-peer rate-limit guard resolved from proto_opts + peer at `enter/6`
    %% (`undefined` when off). Checked in `dispatch_stream/2`.
    rate_limit = undefined :: roadrunner_conn:rate_limit_state(),
    %% The `real_ip` trust config when the peer is a trusted proxy, decided
    %% once per connection (`roadrunner_real_ip:peer_trust/2`); `undefined`
    %% otherwise, the common case, so the request path resolves nothing.
    real_ip = undefined :: roadrunner_real_ip:trust(),
    %% The heap floor this connection starts its workers at
    %% (`roadrunner_stream_worker:conn_heap_floor/1`).
    heap_floor = undefined :: roadrunner_stream_worker:conn_heap_floor(),
    %% How busy the connection is, for the heap of this process.
    busy = undefined :: roadrunner_busy_heap:counter()
}).

-record(loop, {
    %% The connection's settings, fixed at `enter/6`.
    cfg :: #h2_cfg{},
    %% True while an `{active, N}` arm still has reads left, so the
    %% frame loop skips the setopts call. Always false under `once`.
    armed = false :: boolean(),
    %% `{Idle, Max}` while a prior-knowledge h2c socket still reads with
    %% its small `idle_recv_buffer`: the first DATA frame with a payload
    %% grows it to `Max` (`recv_buffer`) for good, so a request body is
    %% not read in small pieces. `undefined` once grown, and on TLS.
    grow_buffer :: {pos_integer(), pos_integer()} | undefined,
    %% Inbound bytes still to parse.
    buffer = <<>> :: binary(),
    %% HPACK contexts.
    hpack_dec :: roadrunner_http2_hpack:context(),
    hpack_enc :: roadrunner_http2_hpack:context(),
    %% Highest stream id we've processed — for the LAST_STREAM_ID
    %% in GOAWAY.
    last_stream_id = 0 :: non_neg_integer(),
    %% Highest stream id the peer has opened, refused streams included
    %% (RFC 9113 §5.1.1: using an id closes every lower idle one). The
    %% idle-stream checks read this one; `last_stream_id` only counts the
    %% streams we accepted, since a later GOAWAY must never raise it (§6.8).
    peer_stream_id = 0 :: non_neg_integer(),
    %% Pre-generated `request_id`s (hex), sliced 16 characters at a
    %% time. Refilled by `roadrunner_conn:generate_request_id/1`
    %% in 256-byte batches so h2 conns amortize the crypto cost
    %% across ~32 requests instead of paying it per dispatch.
    req_id_buffer = <<>> :: binary(),
    %% Connection-level flow-control windows (RFC 9113 §5.2). Send
    %% window is set by peer SETTINGS / WINDOW_UPDATE. Recv window
    %% starts at 65535 (RFC default) and is bumped to
    %% `recv_window_peak` via an early `WINDOW_UPDATE(0, _)` in
    %% `handshake/1` when the peak is greater. Refilled to the peak
    %% whenever it drops below `recv_window_threshold`; a stream's to
    %% its peak below `stream_recv_window_threshold`.
    conn_send_window = ?CONN_WINDOW :: integer(),
    %% The most `conn_send_window` has ever been: many clients open it far
    %% beyond its start at once. An update up to here gives back what our
    %% DATA took.
    conn_send_top = ?CONN_WINDOW :: integer(),
    %% The stream whose writer the last write answered, or how many writers it did, if they may
    %% write again before the conn has given way to them (`others_answered/2`).
    answered = nobody :: nobody | stream_id() | {several, pos_integer()},
    %% The streams that hold DATA back for the connection's send window alone,
    %% each of which could send with more of it (`hold_back/4`). An update of
    %% that window serves these, in turns until it is spent
    %% (`flush_conn_held/1`), so its cost does not grow with what is held.
    conn_held = roadrunner_turns:new() :: roadrunner_turns:turns(),
    conn_recv_window = 65535 :: non_neg_integer(),
    %% The stream limit in force: `max_concurrent_streams` once the client
    %% has acknowledged our SETTINGS, and until then at least
    %% `?PRE_SETTINGS_STREAMS` (RFC 9113 §6.5.2: the limit is initially
    %% unlimited), so streams a client opened before it could know our
    %% limit are not refused for it. Those over `max_concurrent_streams`
    %% wait their turn (`queued`).
    stream_limit = ?MAX_CONCURRENT_STREAMS :: pos_integer(),
    %% Streams currently counting toward `max_concurrent_streams` — the
    %% entries whose `counted` flag is still set. Tracked separately from
    %% `map_size(streams)` because an entry outlives its RFC stream: it is
    %% kept until the worker's DOWN for cleanup, and admission must not
    %% charge a stream whose response already ended on the wire (a compliant
    %% client that refills the moment it sees our END_STREAM would otherwise
    %% race that DOWN and eat a spurious REFUSED_STREAM).
    live_streams = 0 :: non_neg_integer(),
    %% The monitors of workers still running for streams reset while they
    %% counted toward `max_concurrent_streams` (`drop_reset_stream/3`): the
    %% stream is closed (RFC 9113 §5.1), but its handler is not done, so
    %% admission counts it with `live_streams` until its `DOWN`. Without this
    %% a client could open and reset streams in a loop, each reset freeing a
    %% slot while the handler it started ran on (the HTTP/2 rapid reset
    %% attack, CVE-2023-44487), and run any number of handlers at once.
    reset_workers = #{} :: #{reference() => []},
    %% Streams refused while `reset_workers` alone held the whole limit, since
    %% the last one of those workers ended. Past `max_concurrent_streams` the
    %% client is resetting far beyond the limit and gets
    %% GOAWAY(ENHANCE_YOUR_CALM) (`refuse_over_limit/5`).
    reset_refusals = 0 :: non_neg_integer(),
    %% When (`erlang:monotonic_time(millisecond)`) the conn closes for
    %% being idle: set once it has no stream and no worker left (from the
    %% start, and as its last stream goes, `idle_deadline/3`), cleared by
    %% the next stream it opens, and moved by nothing else, so no frame a
    %% client sends without a request (PING, SETTINGS, WINDOW_UPDATE...)
    %% keeps an unused conn open. `undefined` while it serves.
    idle_deadline = undefined :: integer() | undefined,
    %% When the client last pinged, in milliseconds, and its strikes
    %% since; `undefined` while its next PING is free: none came yet, or
    %% HEADERS or DATA went out since (`ping_strike/1`).
    ping_clock = undefined :: undefined | {integer(), non_neg_integer()},
    %% The count of frames that serve nothing (`control_frame/1`), less
    %% `?CONTROL_CREDIT` for each HEADERS or DATA frame the conn sent, or,
    %% once more than the `control_frame_policy` allows free came, that
    %% count since `Mark`, when (in milliseconds) the conn last read the
    %% clock for them.
    control_frames = 0 :: control_frames(),
    %% The one timer that checks `send_stall_timeout`, armed while a
    %% stream holds DATA back (`arm_stall_timer/1`).
    stall_timer = undefined :: reference() | undefined,
    %% The one timer for DATA that waits for more credit than there is
    %% (`arm_credit_timer/1`). `due` once it has fired and found no credit at
    %% all: whatever comes next is enough then.
    credit_timer = undefined :: reference() | due | undefined,
    %% The timer that brings back a look at all streams, the looks a client had
    %% for its SETTINGS and has not got back yet, and whether one is due to it
    %% (`flush_after_settings/1`).
    settings_timer = undefined :: {reference(), pos_integer(), boolean()} | undefined,
    %% The one timer that checks for requests the client leaves unfinished
    %% (`refuse_unfinished/1`), armed as one starts to wait for the rest of
    %% its header block or body unless it is already.
    arrival_timer = undefined :: reference() | undefined,
    %% Since when a stream has held DATA back for the connection window
    %% with no DATA sent on the connection at all, or `undefined` once
    %% some goes out: a client that reads one stream keeps the others
    %% waiting for the connection window from being reset.
    conn_stalled_at = undefined :: integer() | undefined,
    %% Streams parked waiting for an in-flight slot, holding the request
    %% already assembled for them. The loop must NOT block waiting: it
    %% releases slots by processing its own workers' `DOWN` messages, so
    %% a blocked loop would wait on something only it can deliver.
    awaiting_slot = #{} :: #{stream_id() => roadrunner_req:request()},
    %% Streams ready to dispatch that wait for a stream to be done, oldest
    %% first, with the body each is dispatched with: ones the client opened
    %% before it acknowledged our SETTINGS, over `max_concurrent_streams`
    %% (`dispatch_request/5`). They hold no worker and no in-flight slot;
    %% `run_queued/1` dispatches them as handlers end and held responses
    %% go out or are reset (`has_room/1`).
    queued = queue:new() :: queue:queue({stream_id(), {body, iodata()} | reader}),
    %% The monitor of the listener's queue process, set when a request
    %% first parks here, or `false`. A conn that parked exits through the
    %% slot keeper, which withdraws what it parked before emptying its
    %% cell, so a grant on its way is released rather than lost. The
    %% monitor tells it when that process is gone (`queue_gone/1`).
    parked = false :: false | reference(),
    %% Stream table, keyed by stream id.
    streams = #{} :: #{stream_id() => #stream{}},
    %% Worker pid → stream id, for DOWN correlation: the workers that hold
    %% an in-flight slot, until their `DOWN` is handled.
    workers = #{} :: #{pid() => stream_id()},
    %% Whether a liveness PING (`recv_idle_expired/1`) waits for its ACK.
    liveness_ping = false :: boolean(),
    %% Streams this conn reset, oldest first, so frames the peer sent
    %% before it saw the reset are ignored (`remember_reset/2`).
    %% Each with the receive window it had left: DATA within it is what the
    %% peer may have had in flight, DATA past it serves nothing.
    reset_ids = {queue:new(), #{}} ::
        {queue:queue(stream_id()), #{stream_id() => non_neg_integer()}},
    %% Set to a stream id while a HEADERS / PUSH_PROMISE block is
    %% still being assembled (no END_HEADERS yet). The next inbound
    %% frame MUST be a CONTINUATION on the same stream — anything
    %% else is a connection error per RFC 9113 §6.10.
    awaiting_continuation = undefined :: undefined | stream_id(),
    %% When (`erlang:monotonic_time(millisecond)`) the last such block began.
    block_since = 0 :: integer(),
    %% Peer-advertised SETTINGS_INITIAL_WINDOW_SIZE for stream send
    %% windows. Default per §6.9.2 is 65535. New streams use this
    %% value; existing stream send-windows shift by the delta when
    %% the peer changes the setting (§6.9.2).
    peer_initial_window = 65535 :: integer(),
    %% The client's SETTINGS_MAX_HEADER_LIST_SIZE (RFC 9113 §6.5.2), the
    %% largest response header section it says it will take; `infinity`
    %% (no limit, the §6.5.2 default) until a SETTINGS frame carries it.
    %% Not to be confused with `max_header_list_size`, our own limit on
    %% request headers. Handed to each worker as it is spawned
    %% (`roadrunner_http2_stream_worker:start/6`), which applies it.
    peer_max_header_list_size = infinity :: roadrunner_stream_worker:peer_limit(),
    %% The `Deadline` of the first `{roadrunner_drain, Deadline}`
    %% message, `undefined` until one arrives. In drain mode we've
    %% passed the message on to every stream worker and hand the same
    %% message to each worker started from then on.
    drain_deadline = undefined :: integer() | undefined,
    %% Where the connection is in a graceful close (RFC 9113 §6.8):
    %% `open` until one starts; `{announced, TRef, Reason}` once a
    %% GOAWAY naming the largest stream id and a PING are out, while new
    %% streams are still served, until the PING's ACK (or `TRef`, an
    %% idle timeout later) says the client has seen it; `{final, Reason}`
    %% once the GOAWAY naming the last stream served is out: new streams
    %% are refused with RST_STREAM(REFUSED_STREAM) and the conn exits
    %% with `Reason` as soon as the streams map empties.
    goaway = open :: open | {announced, reference(), close_reason()} | {final, close_reason()}
}).

-type close_reason() :: roadrunner_event_handler:close_reason().
-type control_frames() :: non_neg_integer() | {non_neg_integer(), integer()}.
%% The client PING policy: off, or the least time between two PINGs with a
%% stream open and with none, and the PINGs closer than that a client may send.
-type ping_policy() :: off | {pos_integer(), pos_integer(), non_neg_integer()}.

-doc """
Top-level entry from the HTTP/1.1 dispatch fork. Owns the socket
from this point on; takes responsibility for releasing the listener
slot and firing the `listener_conn_close` event for `ConnSpan`.

`Buffered` seeds the connection's initial read buffer: the bytes a
coalesced TCP segment carried after a stripped PROXY-protocol header
(which may be the start of the client preface). Empty for the normal
path.
""".
-spec enter(
    roadrunner_transport:socket(),
    roadrunner_conn:proto_opts(),
    atom(),
    roadrunner_event_handler:peer(),
    roadrunner_event_handler:span(),
    binary()
) -> no_return().
enter(Socket, ProtoOpts, ListenerName, Peer, ConnSpan, Buffered) ->
    enter(Socket, ProtoOpts, ListenerName, Peer, ConnSpan, Buffered, infinity).

-doc """
`enter/6` for a connection whose client already spent some of its time to
open HTTP/2: on a plain-TCP port shared with HTTP/1.1, `Buffered` holds the
bytes that matched the preface, and `SniffDeadline` (monotonic ms) is when
the wait for them would have ended. The rest of the opening ends by then
too, so a client gets no more time for being told apart first.
""".
-spec enter(
    roadrunner_transport:socket(),
    roadrunner_conn:proto_opts(),
    atom(),
    roadrunner_event_handler:peer(),
    roadrunner_event_handler:span(),
    binary(),
    integer() | infinity
) -> no_return().
enter(Socket, ProtoOpts, ListenerName, Peer, ConnSpan, Buffered, SniffDeadline) ->
    proc_lib:set_label({roadrunner_conn_loop_http2, ListenerName, Peer}),
    Scheme = roadrunner_conn:scheme(Socket),
    {Data, Closed, Error} = roadrunner_transport:messages(Socket),
    %% h2 knobs are flattened onto `http2_*` fields by
    %% `roadrunner_listener:normalize_protocols/1`, no nested map dives.
    #proto_opts{
        http2_conn_window = ConnPeak,
        http2_stream_window = StreamPeak,
        http2_window_refill_threshold = RefillThreshold,
        http2_max_concurrent_streams = MaxStreams,
        http2_max_header_block = MaxHeaderBlock,
        http2_max_header_list_size = MaxHeaderListSize,
        http2_active = Active,
        http2_send_stall_timeout = SendStallTimeout,
        max_content_length = MaxContentLength,
        hibernate_after = HibernateAfter,
        alt_svc = AltSvc,
        max_concurrent_requests = MaxConcReq,
        inflight_counter = InflightCounter,
        slot_cell = SlotCell,
        grow_recv_buffer = GrowBuffer,
        body_buffering = BodyBuffering,
        request_timeout = RequestTimeout,
        overload = Overload
    } = ProtoOpts,
    {ConnThreshold, StreamThreshold} = refill_thresholds(RefillThreshold, ConnPeak, StreamPeak),
    Now = erlang:monotonic_time(millisecond),
    IdleTimeout = idle_timeout(ProtoOpts),
    Cfg = #h2_cfg{
        socket = Socket,
        proto_opts = ProtoOpts,
        heap_floor = roadrunner_stream_worker:conn_heap_floor(ProtoOpts),
        busy = roadrunner_busy_heap:counter(
            roadrunner_busy_heap:new(ProtoOpts#proto_opts.heap_floor, ?BUSY_HEAP, keep)
        ),
        listener_name = ListenerName,
        peer = Peer,
        conn_info = roadrunner_conn:conn_info(Socket),
        conn_span = ConnSpan,
        scheme = Scheme,
        msg_data = Data,
        msg_closed = Closed,
        msg_error = Error,
        msg_passive = roadrunner_transport:passive_message(Socket),
        active = Active,
        recv_window_peak = ConnPeak,
        stream_recv_window_peak = StreamPeak,
        recv_window_threshold = ConnThreshold,
        stream_recv_window_threshold = StreamThreshold,
        max_concurrent_streams = MaxStreams,
        max_header_block = MaxHeaderBlock,
        header_block_ceiling = max(MaxHeaderBlock, MaxHeaderListSize),
        max_header_list_size = MaxHeaderListSize,
        max_content_length = MaxContentLength,
        body_buffering = BodyBuffering,
        request_timeout = RequestTimeout,
        arrival_timeout = roadrunner_conn:arrival_timeout(ProtoOpts),
        hibernate_after = HibernateAfter,
        alt_svc = AltSvc,
        max_concurrent_requests = MaxConcReq,
        inflight_counter = InflightCounter,
        slot_cell = SlotCell,
        overload = Overload,
        rate_limit = roadrunner_conn:resolve_rate_limit(ProtoOpts, Peer),
        real_ip = roadrunner_conn:resolve_real_ip(ProtoOpts, Peer),
        idle_timeout = IdleTimeout,
        ping_policy = ping_policy(ProtoOpts),
        send_stall_timeout = SendStallTimeout
    },
    State = #loop{
        cfg = Cfg,
        grow_buffer = GrowBuffer,
        hpack_dec = roadrunner_http2_hpack:new_decoder(?HPACK_TABLE_SIZE),
        hpack_enc = roadrunner_http2_hpack:new_encoder(?HPACK_TABLE_SIZE),
        buffer = Buffered,
        stream_limit = max(MaxStreams, ?PRE_SETTINGS_STREAMS),
        idle_deadline = Now + IdleTimeout
    },
    ok = start_connection_age(ProtoOpts),
    handshake(State, min(Now + handshake_timeout(), SniffDeadline)).

%% The listener's `connection_age`: one timer for the conn's whole life,
%% at its age, carrying the grace that follows (`handle_timer/3`).
-spec start_connection_age(roadrunner_conn:proto_opts()) -> ok.
start_connection_age(#proto_opts{http2_connection_age_max = undefined}) ->
    ok;
start_connection_age(#proto_opts{
    http2_connection_age_max = Max, http2_connection_age_grace = Grace
}) ->
    _ = erlang:start_timer(jittered(Max), self(), {?MODULE, {connection_age, Grace}}),
    ok.

%% `Max` give or take up to a tenth of it, as grpc-go jitters its
%% `MaxConnectionAge`: the conns a client opened together (or a restart
%% saw reconnect together) then close spread over time, not all at once.
-spec jittered(pos_integer()) -> pos_integer().
jittered(Max) ->
    Spread = Max div 10,
    Max - Spread + rand:uniform(2 * Spread + 1) - 1.

%% The listener's `ping_policy`, flattened onto `http2_ping_*` fields, all
%% `undefined` when it is off. Without stream, a PING must wait `MinTime`
%% when PINGs are permitted then, and at least 2 hours otherwise.
-spec ping_policy(roadrunner_conn:proto_opts()) -> ping_policy().
ping_policy(#proto_opts{http2_ping_min_time = undefined}) ->
    off;
ping_policy(#proto_opts{
    http2_ping_min_time = MinTime,
    http2_ping_permit_without_stream = Permit,
    http2_ping_max_strikes = MaxStrikes
}) ->
    IdleMinTime =
        case Permit of
            true -> MinTime;
            false -> max(MinTime, ?PING_IDLE_MIN_TIME)
        end,
    {MinTime, IdleMinTime, MaxStrikes}.

%% The connection and stream refill thresholds: the configured
%% `window_refill_threshold` for both, else half of each window's peak
%% (at least 1, so a window of 1 byte still refills once spent).
-spec refill_thresholds(pos_integer() | undefined, pos_integer(), pos_integer()) ->
    {pos_integer(), pos_integer()}.
refill_thresholds(undefined, ConnPeak, StreamPeak) ->
    {max(1, ConnPeak div 2), max(1, StreamPeak div 2)};
refill_thresholds(Threshold, _ConnPeak, _StreamPeak) ->
    {Threshold, Threshold}.

%% =============================================================================
%% Handshake — RFC 9113 §3.4
%% =============================================================================

%% The client's preface and first SETTINGS frame must both be in by
%% `Deadline`, however many reads they take: a client that sends a byte now
%% and then would otherwise hold its connection for hours.
-spec handshake(#loop{}, integer()) -> no_return().
handshake(
    #loop{
        cfg = #h2_cfg{
            recv_window_peak = ConnPeak,
            max_concurrent_streams = MaxStreams,
            max_header_list_size = MaxHeaderListSize
        }
    } = State,
    Deadline
) ->
    _ = send_frame(State, server_settings_frame(MaxStreams, MaxHeaderListSize)),
    %% RFC 9113 §6.9.2: SETTINGS_INITIAL_WINDOW_SIZE only affects
    %% stream-level recv windows. The conn-level recv window stays
    %% at the 65535 default until an explicit `WINDOW_UPDATE(0, _)`,
    %% so emit one now if the configured peak is bigger.
    State1 =
        case ConnPeak > ?INITIAL_WINDOW of
            true ->
                Inc = ConnPeak - ?INITIAL_WINDOW,
                _ = send_frame(State, roadrunner_http2_frame:encode({window_update, 0, Inc})),
                State#loop{conn_recv_window = ConnPeak};
            false ->
                State
        end,
    handshake_phase_preface(State1, Deadline).

-spec server_settings_frame(pos_integer(), pos_integer()) -> iodata().
server_settings_frame(MaxStreams, MaxHeaderListSize) ->
    %% Advertise MAX_CONCURRENT_STREAMS, MAX_FRAME_SIZE and
    %% MAX_HEADER_LIST_SIZE. IDs from RFC 9113 §6.5.2: 3 =
    %% MAX_CONCURRENT_STREAMS, 5 = MAX_FRAME_SIZE, 6 =
    %% MAX_HEADER_LIST_SIZE. No SETTINGS_INITIAL_WINDOW_SIZE: every
    %% stream opens at the RFC 65535 and grows to its peak through
    %% refills once its DATA is taken (see `?DEFAULT_STREAM_RECV_WINDOW`).
    roadrunner_http2_frame:encode(
        {settings, 0, [{3, MaxStreams}, {5, ?MAX_FRAME_SIZE}, {6, MaxHeaderListSize}]}
    ).

%% How long a client may take to open HTTP/2, from its first byte or none.
-doc false.
-spec handshake_timeout() -> non_neg_integer().
handshake_timeout() ->
    persistent_term:get({?MODULE, handshake_timeout}, ?HANDSHAKE_TIMEOUT_DEFAULT).

%% The listener's `keep_alive_timeout`: how long a connection may stay
%% quiet before it is closed, or, with a handler still at work, checked
%% with a liveness PING (`recv_idle_expired/1`). Tests shorten it through
%% `persistent_term`.
-spec idle_timeout(roadrunner_conn:proto_opts()) -> non_neg_integer().
idle_timeout(#proto_opts{keep_alive_timeout = KeepAliveTimeout}) ->
    case persistent_term:get({?MODULE, idle_timeout}, undefined) of
        undefined ->
            max(KeepAliveTimeout, ?MIN_IDLE_TIMEOUT);
        Override ->
            Override
    end.

%% What the first bytes of a plain-TCP connection on a port shared with
%% HTTP/1.1 say: `http2` once they hold the whole client preface, `more`
%% while they are a proper prefix of it (none yet included), and `http1`
%% as soon as they leave it. See `roadrunner_conn_loop:sniff_preface/2`.
-spec preface(binary()) -> http2 | http1 | more.
preface(<<?PREFACE, _/binary>>) ->
    http2;
preface(Buf) when byte_size(Buf) < ?PREFACE_LEN ->
    Size = byte_size(Buf),
    case binary:longest_common_prefix([Buf, <<?PREFACE>>]) of
        Size -> more;
        _ -> http1
    end;
preface(_Buf) ->
    http1.

-spec handshake_phase_preface(#loop{}, integer()) -> no_return().
handshake_phase_preface(#loop{buffer = <<?PREFACE, Rest/binary>>} = State, Deadline) ->
    handshake_phase_settings(State#loop{buffer = Rest}, Deadline);
handshake_phase_preface(#loop{buffer = <<_:?PREFACE_LEN/binary, _/binary>>} = State, _Deadline) ->
    exit_clean(State, {protocol_error, protocol_error});
handshake_phase_preface(State, Deadline) ->
    handshake_recv(State, Deadline, fun handshake_phase_preface/2).

-spec handshake_phase_settings(#loop{}, integer()) -> no_return().
handshake_phase_settings(#loop{buffer = Buf} = State, Deadline) ->
    case roadrunner_http2_frame:parse(Buf, ?MAX_FRAME_SIZE) of
        {ok, {settings, Flags, Params}, Rest} when (Flags band 1) =:= 0 ->
            %% RFC 9113 §3.4: the connection-preface SETTINGS is a normal
            %% SETTINGS frame, so apply its parameters through the shared
            %% handler (validate, apply INITIAL_WINDOW_SIZE, ACK, enter the
            %% loop). Previously the parameters were dropped, pinning every
            %% stream's send window to the 65535 default no matter what the
            %% client advertised — forcing extra WINDOW_UPDATE round-trips
            %% (or stalling clients that never send one) on large responses.
            ok = roadrunner_busy_heap:settle_later(State#loop.cfg#h2_cfg.busy),
            handle_frame({settings, 0, Params}, State#loop{buffer = Rest});
        {ok, _, _} ->
            goaway_exit(State, protocol_error);
        {more, _Need} ->
            handshake_recv(State, Deadline, fun handshake_phase_settings/2);
        {error, Reason} ->
            goaway_exit(State, parse_error_code(Reason))
    end.

%% One read toward `Cont`. A drain ends the connection: its client has sent
%% no request yet, and the GOAWAY, which says that none was taken, sends it
%% to another connection.
-spec handshake_recv(#loop{}, integer(), fun((#loop{}, integer()) -> no_return())) ->
    no_return().
handshake_recv(
    #loop{
        cfg = #h2_cfg{socket = Sock, msg_data = MData, msg_closed = MClosed, msg_error = MError},
        buffer = Buf
    } = State,
    Deadline,
    Cont
) ->
    _ = roadrunner_transport:setopts(Sock, [{active, once}]),
    MSock = roadrunner_transport:message_socket(Sock),
    receive
        {MData, MSock, Bytes} ->
            Cont(State#loop{buffer = roadrunner_bin:append(Buf, Bytes)}, Deadline);
        {MClosed, MSock} ->
            exit_clean(State, peer_closed);
        {MError, MSock, Reason} ->
            exit_clean(State, {transport, Reason});
        {roadrunner_drain, _DrainDeadline} ->
            _ = send_goaway(State, no_error),
            exit_lingering(State, drained)
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        exit_clean(State, request_timeout)
    end.

%% =============================================================================
%% Frame loop — active-mode socket receive + worker message dispatch
%% =============================================================================

-spec frame_loop(#loop{}) -> no_return().
frame_loop(#loop{goaway = {final, Reason}, streams = Streams} = State) when
    map_size(Streams) =:= 0
->
    %% Drain done — the last in-flight stream finished or peer
    %% RST'd it, nothing more to do.
    exit_lingering(State, Reason);
frame_loop(#loop{buffer = Buf} = State) ->
    case roadrunner_http2_frame:parse(Buf, ?MAX_FRAME_SIZE) of
        {ok, Frame, Rest} ->
            handle_frame(Frame, State#loop{buffer = Rest});
        {more, _Need} ->
            %% The frames just read may leave room for a queued stream: a
            %% request parked for an in-flight slot they dropped, or a held
            %% response that a window update let out or a reset ended.
            arm_and_recv(run_queued(State));
        {error, Reason} ->
            goaway_exit(State, parse_error_code(Reason))
    end.

%% Under `{active, N}` the socket stays armed across reads until the
%% transport's passive message, so an armed loop goes straight to the
%% mailbox. On TLS each setopts is a call into the ssl connection
%% process, which is what `N` saves.
-spec arm_and_recv(#loop{}) -> no_return().
arm_and_recv(#loop{armed = true} = State) ->
    recv_more(State);
arm_and_recv(#loop{cfg = #h2_cfg{socket = Sock, active = once}} = State) ->
    _ = roadrunner_transport:setopts(Sock, [{active, once}]),
    recv_more(State);
arm_and_recv(#loop{cfg = #h2_cfg{socket = Sock, active = N}} = State) ->
    _ = roadrunner_transport:setopts(Sock, [{active, N}]),
    recv_more(State#loop{armed = true}).

%% Unified mailbox dispatch: socket events, worker send requests,
%% worker DOWN signals, and the idle-timeout `after` clause.
-spec recv_more(#loop{}) -> no_return().
recv_more(
    #loop{
        cfg = #h2_cfg{
            socket = Socket,
            msg_data = MData,
            msg_closed = MClosed,
            msg_error = MError,
            msg_passive = MPassive,
            busy = Busy
        },
        buffer = Buf,
        parked = QueueMon
    } = State
) ->
    ok = roadrunner_busy_heap:count(Busy),
    MSock = roadrunner_transport:message_socket(Socket),
    receive
        {MData, MSock, Bytes} ->
            frame_loop(State#loop{buffer = roadrunner_bin:append(Buf, Bytes)});
        {MPassive, MSock} ->
            arm_and_recv(State#loop{armed = false});
        {MClosed, MSock} ->
            exit_clean(State, peer_closed);
        {MError, MSock, Reason} ->
            _ = send_goaway(State, protocol_error),
            exit_clean(State, {transport, Reason});
        {h2_send_headers, _, _, _, _, _, _} = Write ->
            recv_more(handle_write(Write, State));
        {h2_send_data, _, _, _, _, _, _} = Write ->
            recv_more(handle_write(Write, State));
        {h2_send_trailers, _, _, _, _} = Write ->
            recv_more(handle_write(Write, State));
        {h2_send_response, _, _, _, _, _, _} = Write ->
            recv_more(handle_write(Write, State));
        {roadrunner_body_demand, Worker, StreamId} ->
            recv_more(handle_body_demand(State, Worker, StreamId));
        {roadrunner_body_withdraw, Worker, StreamId} ->
            recv_more(withdraw_body_demand(State, Worker, StreamId));
        {roadrunner_continue, Worker, StreamId} ->
            recv_more(handle_continue(State, Worker, StreamId));
        {roadrunner_skip_continue, StreamId} ->
            recv_more(skip_continue(State, StreamId));
        {roadrunner_cancel_stream, StreamId} ->
            %% A stream holding back its response may be the one reset, which
            %% leaves room for a queued stream (`has_room/1`).
            recv_more(
                run_queued(maybe_exit_when_drained(cancel_stream(State, StreamId, deadline)))
            );
        {'DOWN', QueueMon, process, _Queue, _Reason} ->
            recv_more(run_queued(maybe_exit_when_drained(queue_gone(State))));
        {'DOWN', MonRef, process, Pid, Reason} ->
            ok = roadrunner_route_keeper:worker_down(Pid),
            recv_more(
                run_queued(maybe_exit_when_drained(handle_worker_down(State, MonRef, Pid, Reason)))
            );
        {roadrunner_route_slot, _Worker, _Ceiling, _K} = Note ->
            %% A stream worker took a slot of its route's ceiling owned by this
            %% process, without the route's keeper: it is freed on the worker's
            %% `'DOWN'`, which comes after this message. Every receive of this
            %% process that takes a worker's `'DOWN'` must take this message
            %% too, so the two are handled in the order they came
            %% (`roadrunner_route_keeper`).
            ok = roadrunner_route_keeper:noted(Note),
            recv_more(State);
        {roadrunner_slot, StreamId, Outcome} ->
            %% A refused park drops its stream, which may be the last one
            %% a draining conn was waiting on.
            recv_more(run_queued(maybe_exit_when_drained(handle_slot(State, StreamId, Outcome))));
        {roadrunner_drain, Deadline} ->
            recv_more(start_drain(State, Deadline));
        {timeout, _TRef, {?MODULE, Timer}} when
            Timer =:= send_stall; Timer =:= unfinished_request
        ->
            frame_loop(read_first(State, Timer));
        {?MODULE, judge, Timer} ->
            recv_more(judge(State, Timer));
        {timeout, TRef, {?MODULE, Timer}} ->
            recv_more(handle_timer(State, TRef, Timer));
        roadrunner_check_heap ->
            ok = roadrunner_busy_heap:check(Busy),
            recv_more(State);
        roadrunner_settle_heap ->
            ok = roadrunner_busy_heap:settle(Busy),
            recv_more(State)
    after recv_timeout(State) ->
        recv_idle_expired(State)
    end.

%% Idle-wait timeout selection. A conn still serving waits the idle
%% timeout from its last message: worker messages are imminent, and the
%% quiet wire only brings the liveness PING (`recv_idle_expired/1`). An
%% idle one waits what is left until its `idle_deadline`, or, when the
%% listener opted into a `hibernate_after` shorter than that, parks for
%% that window so `recv_idle_expired/1` can hibernate.
-spec recv_timeout(#loop{}) -> non_neg_integer().
recv_timeout(#loop{cfg = #h2_cfg{idle_timeout = T}, idle_deadline = undefined}) ->
    T;
recv_timeout(#loop{cfg = #h2_cfg{hibernate_after = Ms}, idle_deadline = Deadline}) ->
    case max(0, Deadline - erlang:monotonic_time(millisecond)) of
        Left when Ms > 0, Ms < Left -> Ms;
        Left -> Left
    end.

%% Fired when `recv_more/1` sees no traffic for `recv_timeout/1`. With
%% no stream and no worker and `hibernate_after` the shorter wait, collapse
%% the heap via hibernation; the socket is already armed
%% (we reached recv_more through `arm_and_recv/1`), so the next inbound
%% frame, or any worker / `'DOWN'` / drain message, wakes us and
%% `recv_more_hib/2` resumes the loop. A hibernated process only wakes
%% on a message, so a timer for the rest of the idle timeout goes with
%% it: without one, an idle conn would never send its idle GOAWAY.
%% A conn still serving is not idle, however quiet the wire: a handler
%% may take longer than the idle timeout to answer, or a `{loop, ...}`
%% stream wait that long for its next event. It sends a PING (RFC 9113
%% §6.7) and waits again: a live client ACKs it, and a client gone without
%% a word (a dropped network, a NAT that forgot the flow) lets another
%% idle timeout pass, which closes the conn. Otherwise emit the idle
%% GOAWAY now.
-spec recv_idle_expired(#loop{}) -> no_return().
recv_idle_expired(#loop{idle_deadline = Deadline} = State) when is_integer(Deadline) ->
    %% Idle: time left means the `hibernate_after` wait ran out first.
    case Deadline - erlang:monotonic_time(millisecond) of
        Left when Left > 0 ->
            TRef = erlang:start_timer(Left, self(), ?MODULE),
            erlang:hibernate(?MODULE, recv_more_hib, [State, TRef]);
        _Passed ->
            idle_goaway(State)
    end;
recv_idle_expired(#loop{liveness_ping = false} = State) ->
    case serving(State) of
        true ->
            _ = send_frame(State, roadrunner_http2_frame:encode({ping, 0, ?LIVENESS_PING})),
            recv_more(State#loop{liveness_ping = true});
        false ->
            idle_goaway(State)
    end;
recv_idle_expired(State) ->
    %% The liveness PING went unanswered for a whole idle timeout: the
    %% client is gone if the conn still serves, else simply idle.
    case serving(State) of
        true -> idle_goaway(State, liveness_timeout);
        false -> idle_goaway(State)
    end.

%% Whether the conn is still serving: a worker runs, or a request waits
%% for a slot of the listener's in-flight ceiling (`awaiting_slot`; a
%% stream waiting its turn in `queued` waits behind one of the two, or
%% behind a held response), and no stream holds sends that wait for the
%% client's flow-control window. A request waiting for its slot is the
%% server's to answer, not the client's: closing the conn under it with a
%% GOAWAY that names it would leave the client no answer and no safe
%% retry. A worker reading a
%% body waits on the client too, within its read's deadline, which the
%% handler may have moved to never (`roadrunner_req:set_body_timeout/2`):
%% the liveness PING is then all that ends a client gone quiet. A
%% client that stops granting window meets the idle timeout, and the conn
%% closes with every stream on it, a quiet one still at work included: a
%% client that holds a window shut that long has stopped reading.
-spec serving(#loop{}) -> boolean().
serving(#loop{workers = Workers, awaiting_slot = Awaiting}) when
    map_size(Workers) =:= 0, map_size(Awaiting) =:= 0
->
    false;
serving(#loop{streams = Streams}) ->
    no_blocked_sends(maps:iterator(Streams)).

-spec no_blocked_sends(maps:iterator(stream_id(), #stream{})) -> boolean().
no_blocked_sends(Iter) ->
    case maps:next(Iter) of
        none ->
            true;
        {_StreamId, #stream{pending_sends = Pending}, Next} ->
            queue:is_empty(Pending) andalso no_blocked_sends(Next)
    end.

-spec idle_goaway(#loop{}) -> no_return().
idle_goaway(State) ->
    idle_goaway(State, keep_alive_timeout).

-spec idle_goaway(#loop{}, keep_alive_timeout | liveness_timeout) -> no_return().
idle_goaway(State, Reason) ->
    %% Closing an idle conn is no error (RFC 9113 §6.8, §7).
    _ = send_goaway(State, no_error),
    exit_lingering(State, Reason).

%% The `idle_deadline` once `Streams` and `Workers` are what the conn holds:
%% the idle timeout from now when they leave it with no stream and no
%% worker, the deadline it already has otherwise. Set as the last stream
%% or worker goes, in the update that drops it: every path that drops a
%% stream (`remove_stream/3`, `drop_reset_stream/3`, `abort_stream/3`) or
%% a worker whose stream is gone (`handle_worker_down/4`) asks it.
-spec idle_deadline(#{stream_id() => #stream{}}, #{reference() => stream_id()}, #loop{}) ->
    integer() | undefined.
idle_deadline(Streams, Workers, #loop{cfg = #h2_cfg{idle_timeout = T}, idle_deadline = undefined}) when
    map_size(Streams) =:= 0, map_size(Workers) =:= 0
->
    erlang:monotonic_time(millisecond) + T;
idle_deadline(_Streams, _Refs, #loop{idle_deadline = Deadline}) ->
    Deadline.

%% Judge a client PING against the `ping_policy`, as gRPC servers do
%% (grpc-go's `handlePing`, gRPC core's ping policy): one that comes less
%% than the policy's least time after the client's last PING (with a
%% stream open, or with none) is a strike, and the strike past
%% `max_strikes` closes the conn (`too_many_pings/2`). Strikes do not wear
%% off; HEADERS or DATA the conn sends clears them and makes the next PING
%% free (`ping_clock`), so a client pinging as it reads a response (to
%% measure its bandwidth) is never struck.
-spec ping_strike(#loop{}) -> {ok, #loop{}} | too_many_pings.
ping_strike(#loop{cfg = #h2_cfg{ping_policy = off}} = State) ->
    {ok, State};
ping_strike(#loop{ping_clock = undefined} = State) ->
    {ok, State#loop{ping_clock = {erlang:monotonic_time(millisecond), 0}}};
ping_strike(
    #loop{
        cfg = #h2_cfg{ping_policy = {MinTime, IdleMinTime, MaxStrikes}},
        ping_clock = {Last, Strikes},
        live_streams = Live
    } = State
) ->
    Now = erlang:monotonic_time(millisecond),
    Least =
        case Live of
            0 -> IdleMinTime;
            _ -> MinTime
        end,
    case Now - Last >= Least of
        true -> {ok, State#loop{ping_clock = {Now, Strikes}}};
        false when Strikes >= MaxStrikes -> too_many_pings;
        false -> {ok, State#loop{ping_clock = {Now, Strikes + 1}}}
    end.

%% A client past its PING strikes: answer the PING (RFC 9113 §6.7), then
%% close with GOAWAY(ENHANCE_YOUR_CALM) and `too_many_pings` (gRPC's
%% keepalive enforcement), which tells a gRPC client to ping less.
-spec too_many_pings(#loop{}, iodata()) -> no_return().
too_many_pings(#loop{last_stream_id = LastId} = State, Ack) ->
    _ = send_frame(State, [
        Ack,
        roadrunner_http2_frame:encode({goaway, LastId, enhance_your_calm, ?TOO_MANY_PINGS})
    ]),
    exit_lingering(State, too_many_pings).

%% Count a frame that serves nothing against the listener's
%% `control_frame_policy` (RFC 9113 §10.5, `http2_control_frame_*`
%% proto_opts, read only here): SETTINGS, WINDOW_UPDATE, PRIORITY, a frame
%% of an unknown type, a DATA frame that carries nothing and does not end
%% its stream, a PING ACK the conn did not ask for, RST_STREAM or DATA on
%% a stream already closed (DATA within
%% the window a stream the conn reset had left excepted), RST_STREAM on a
%% stream no handler runs for, HEADERS the conn refuses, a malformed
%% request, and field blocks on a stream it reset; a
%% WINDOW_UPDATE that opens a window our DATA waited on, or gives back what
%% our DATA took, is not counted (`stream_update_count/5`).
%% Each
%% HEADERS or DATA frame the conn sends takes `?CONTROL_CREDIT` off the
%% count (`control_credit/2`), so a client opening its windows as it reads
%% is never closed. The first `Max`
%% are free; past them the clock is read once per `Max` frames, and when
%% the `Max` frames from the last reading on came within `Window`, the
%% next one closes the conn with GOAWAY(ENHANCE_YOUR_CALM). With the policy
%% off `Max` is `undefined`, which no integer reaches.
-spec control_frame(#loop{}) -> #loop{}.
control_frame(State) ->
    State#loop{control_frames = control_count(State)}.

%% The `control_frames` one more such frame makes, for a caller that puts
%% it in an update of its own (`control_frame/1`).
-spec control_count(#loop{}) -> control_frames().
control_count(#loop{
    cfg = #h2_cfg{proto_opts = #proto_opts{http2_control_frame_max = Max}}, control_frames = N
}) when is_integer(N), N < Max ->
    N + 1;
control_count(#loop{control_frames = N}) when is_integer(N) ->
    {1, erlang:monotonic_time(millisecond)};
control_count(
    #loop{
        cfg = #h2_cfg{
            proto_opts = #proto_opts{
                http2_control_frame_max = Max, http2_control_frame_window = Window
            }
        },
        control_frames = {N, Mark}
    } = State
) ->
    case N < Max of
        true ->
            {N + 1, Mark};
        false ->
            Now = erlang:monotonic_time(millisecond),
            case Now - Mark >= Window of
                true -> {1, Now};
                false -> goaway_exit(State, enhance_your_calm)
            end
    end.

%% The count after the conn sent `Frames` HEADERS or DATA frames.
-spec control_credit(control_frames(), pos_integer()) -> control_frames().
control_credit(0, _Frames) ->
    %% A client that sent nothing to count, the usual case, costs nothing.
    0;
control_credit(N, Frames) when is_integer(N) ->
    max(0, N - ?CONTROL_CREDIT * Frames);
control_credit({N, Mark}, Frames) ->
    {max(0, N - ?CONTROL_CREDIT * Frames), Mark}.

%% The count after the conn sent `Bytes` of DATA, in frames of up to
%% `?MAX_FRAME_SIZE`.
-spec data_credit(control_frames(), pos_integer()) -> control_frames().
data_credit(0, _Bytes) ->
    0;
data_credit(Count, Bytes) ->
    control_credit(Count, (Bytes + ?MAX_FRAME_SIZE - 1) div ?MAX_FRAME_SIZE).

%% The count after a WINDOW_UPDATE takes a stream's send window from `Old` to
%% `New`, `Top` being the most it has ever been. One that gives back what our
%% DATA took is not counted, however small and whether or not the stream holds
%% more: a client may give back each message of a stream as it reads it, or a
%% large response a few bytes at a time. What it gives back came from us, which
%% bounds them, though generously: each byte of DATA allows two, one for its
%% stream and one for the connection, and they may all come at once later.
%%
%% Nor is one that opens a window DATA waits on: a client cannot send another
%% such one before more of ours spent the window, or a SETTINGS frame shrank
%% it, which is charged for each stream it pushes to 0
%% (`apply_initial_window_size/2`).
-spec stream_update_count(integer(), integer(), integer(), #stream{}, #loop{}) ->
    control_frames().
stream_update_count(_Old, New, Top, _Stream, #loop{control_frames = Count}) when New =< Top ->
    Count;
stream_update_count(Old, _New, _Top, #stream{pending_sends = Pending}, State) ->
    case Old =< 0 andalso not queue:is_empty(Pending) of
        true -> State#loop.control_frames;
        false -> control_count(State)
    end.

%% Hibernate re-entry (see `recv_idle_expired/1`). Drops the idle
%% timer and resumes the unified mailbox loop after an idle conn wakes
%% from `erlang:hibernate/3`. If the timer already fired, the conn sat
%% out its whole idle timeout: consume the timer's message and send the
%% idle GOAWAY.
-doc false.
-spec recv_more_hib(#loop{}, reference()) -> no_return().
recv_more_hib(State, TRef) ->
    %% As in `roadrunner_conn_loop:init_loop/2`.
    try
        case erlang:cancel_timer(TRef) of
            false ->
                receive
                    {timeout, TRef, ?MODULE} -> idle_goaway(State)
                end;
            _Left ->
                recv_more(State)
        end
    catch
        Class:Reason:Stack when ?IS_CRASH(Class, Reason) ->
            roadrunner_redact:crash(Class, Reason, Stack)
    end.

%% Begin a graceful drain: start the graceful close (`announce_goaway/2`)
%% unless one is under way, and refuse new streams once it is done.
%% In-flight workers continue to completion, and
%% each gets the same `{roadrunner_drain, Deadline}` the conn did: the
%% handler runs in the worker, not here, so this is how a `{loop, ...}`
%% response (an SSE stream, say) learns of the drain and can wind down,
%% as it does on HTTP/1.1, where it runs in the conn process. Every
%% worker gets it, not only loop ones, again as on HTTP/1.1: a worker
%% still in `handle/1` may be about to answer with a loop, and one that
%% is not just leaves it unread. Idempotent: subsequent drain messages
%% are no-ops, so a worker hears of the drain once.
-spec start_drain(#loop{}, integer()) -> #loop{}.
start_drain(#loop{drain_deadline = Deadline} = State, _Deadline) when is_integer(Deadline) ->
    State;
start_drain(#loop{streams = Streams} = State, Deadline) ->
    ok = maps:foreach(
        fun
            (_StreamId, #stream{worker_pid = Pid, worker_ref = MonRef}) when is_reference(MonRef) ->
                _ = (Pid ! {roadrunner_drain, Deadline}),
                ok;
            (_StreamId, _Stream) ->
                ok
        end,
        Streams
    ),
    announce_goaway(State#loop{drain_deadline = Deadline}, drained).

%% The first step of a graceful close (RFC 9113 §6.8): a GOAWAY(NO_ERROR)
%% naming the largest stream id, so a request the client sends before it
%% sees the GOAWAY is still served rather than refused, then a PING. Its
%% ACK comes after the client has read the GOAWAY, so every stream it
%% opened before then has reached us by then: `final_goaway/2` names
%% the last of them. A client that never answers gets the final GOAWAY
%% an idle timeout later, on a drain after `?DRAIN_PING_MS` at most: its open
%% requests are served all the same, and one that it sends after that is refused,
%% so it can send it again elsewhere. A close already under way is left as it is, but
%% a drain does not wait longer for its ACK either.
-spec announce_goaway(#loop{}, close_reason()) -> #loop{}.
announce_goaway(#loop{goaway = open} = State, Reason) ->
    _ = send_frame(State, [
        ?GOAWAY(?MAX_STREAM_ID, no_error),
        roadrunner_http2_frame:encode({ping, 0, ?GOAWAY_PING})
    ]),
    State#loop{goaway = {announced, await_goaway_ping(State, Reason), Reason}};
announce_goaway(#loop{goaway = {announced, TRef, Reason}} = State, drained) ->
    _ = erlang:cancel_timer(TRef, [{async, true}, {info, false}]),
    State#loop{goaway = {announced, await_goaway_ping(State, drained), Reason}};
announce_goaway(State, _Reason) ->
    State.

-spec await_goaway_ping(#loop{}, close_reason()) -> reference().
await_goaway_ping(#loop{cfg = #h2_cfg{idle_timeout = Timeout}}, Reason) ->
    Wait =
        case Reason of
            drained -> min(Timeout, ?DRAIN_PING_MS);
            _ -> Timeout
        end,
    erlang:start_timer(Wait, self(), {?MODULE, goaway_ping}).

%% The second step of a graceful close: the GOAWAY(NO_ERROR) naming the
%% last stream this conn opened. Every stream up to it is served to its
%% end, and every later one refused.
-spec final_goaway(#loop{}, close_reason()) -> #loop{}.
final_goaway(State, Reason) ->
    _ = send_goaway(State, no_error),
    maybe_exit_when_drained(State#loop{goaway = {final, Reason}}).

%% The client sent GOAWAY(NO_ERROR). Every stream it opened before it
%% reached us, as frames on the connection come in order: close as a
%% graceful close ends, with the GOAWAY naming the last of them, so the
%% client knows a stream it opens after its own GOAWAY is not served, and
%% exit once they are done. A graceful close already under way takes this
%% step now rather than wait for its PING's ACK, the GOAWAY having told the
%% same; one already past it is left as it is.
-spec peer_goaway(#loop{}) -> #loop{}.
peer_goaway(#loop{goaway = open} = State) ->
    final_goaway(State, peer_closed);
peer_goaway(#loop{goaway = {announced, TRef, Reason}} = State) ->
    _ = erlang:cancel_timer(TRef, [{async, true}, {info, false}]),
    final_goaway(State, Reason);
peer_goaway(State) ->
    State.

%% A timer this conn started went off. One no longer wanted (its step
%% already happened another way) is ignored. The conn reaching its
%% `connection_age` starts the graceful close (which a drain may have
%% started already) and the grace it has to finish in.
-spec handle_timer(
    #loop{},
    reference(),
    goaway_ping
    | {connection_age, timeout()}
    | connection_age_grace
    | settings
    | credit
) -> #loop{}.
handle_timer(#loop{goaway = {announced, TRef, Reason}} = State, TRef, goaway_ping) ->
    final_goaway(State, Reason);
handle_timer(State, _TRef, {connection_age, Grace}) ->
    ok = start_grace(Grace),
    announce_goaway(State, connection_age);
handle_timer(State, _TRef, connection_age_grace) ->
    grace_expired(State);
handle_timer(#loop{settings_timer = {TRef, Looks, true}} = State, TRef, settings) ->
    run_queued(flush_moved(arm_settings_timer(State, Looks)));
handle_timer(#loop{settings_timer = {TRef, 1, false}} = State, TRef, settings) ->
    State#loop{settings_timer = undefined};
handle_timer(#loop{settings_timer = {TRef, Looks, false}} = State, TRef, settings) ->
    arm_settings_timer(State, Looks - 1);
handle_timer(State, _TRef, credit) ->
    run_queued(maybe_exit_when_drained(spend_credit(State)));
handle_timer(State, _TRef, goaway_ping) ->
    State.

%% A client's time is up, for a request that it has not sent whole or for credit that it has
%% not given. This process may be far behind by then, as it waited in a write or had much to
%% do, so what the client sent in time may not be read yet. All that has come by now is
%% dealt with first, once, and what the client has still not done then ends its stream
%% (`judge/2`).
-spec read_first(#loop{}, send_stall | unfinished_request) -> #loop{}.
read_first(
    #loop{cfg = #h2_cfg{socket = Socket, msg_closed = MClosed}, buffer = Buffer} = State, Timer
) ->
    {Bytes, End} = roadrunner_transport:take_arrived(Socket),
    _ =
        case End of
            open -> self() ! {?MODULE, judge, Timer};
            closed -> self() ! {MClosed, roadrunner_transport:message_socket(Socket)}
        end,
    State#loop{armed = false, buffer = roadrunner_bin:append(Buffer, Bytes)}.

-spec judge(#loop{}, send_stall | unfinished_request) -> #loop{}.
judge(State, send_stall) ->
    %% Credit that the client has just given goes out first, by a SETTINGS or
    %% too little to be worth a frame. The streams reset held their responses
    %% back, which leaves room for queued streams (`has_room/1`).
    State1 = send_held(flush_settled(State)),
    run_queued(maybe_exit_when_drained(reset_stalled(State1#loop{stall_timer = undefined})));
judge(State, unfinished_request) ->
    run_queued(maybe_exit_when_drained(refuse_unfinished(State#loop{arrival_timer = undefined}))).

%% One timer for the conn, armed as a request starts to wait for the rest
%% of its header block or body unless one is already: it checks them all
%% when it fires (`refuse_unfinished/1`), and is armed again for the next
%% to run out.
-spec arm_arrival_timer(#loop{}) -> #loop{}.
arm_arrival_timer(
    #loop{cfg = #h2_cfg{arrival_timeout = Timeout}, arrival_timer = undefined} = State
) ->
    State#loop{arrival_timer = start_arrival_timer(Timeout)};
arm_arrival_timer(State) ->
    State.

-spec start_arrival_timer(non_neg_integer()) -> reference().
start_arrival_timer(Timeout) ->
    erlang:start_timer(Timeout, self(), {?MODULE, unfinished_request}).

%% The arrival timer fired. A body the conn buffers that is still not
%% whole after `arrival_timeout` is answered 408, as on HTTP/1.1, and its
%% stream reset: whatever else the client sends (a PING, another stream's
%% frames) does not give it more time. A header block that old closes the
%% connection, as no other frame can come before it ends (RFC 9113 §6.10)
%% and the HPACK state needs all of it. A body a handler reads (`manual`
%% mode) has its read's deadline instead.
-spec refuse_unfinished(#loop{}) -> #loop{}.
refuse_unfinished(
    #loop{
        cfg = #h2_cfg{arrival_timeout = Timeout},
        streams = Streams,
        awaiting_continuation = Awaiting,
        block_since = BlockSince
    } = State
) ->
    Now = erlang:monotonic_time(millisecond),
    BlockLeft =
        case Awaiting of
            undefined -> infinity;
            _ -> BlockSince + Timeout - Now
        end,
    case BlockLeft =< 0 of
        true -> goaway_exit(State, enhance_your_calm);
        false -> ok
    end,
    {Expired, Next} = maps:fold(
        fun
            (
                StreamId,
                #stream{state = open, manual = false, end_stream_seen = false} = Stream,
                Acc
            ) when
                is_integer(Stream#stream.headers_at)
            ->
                time_left(StreamId, Stream#stream.headers_at + Timeout - Now, Acc);
            (_StreamId, _Stream, Acc) ->
                Acc
        end,
        {[], BlockLeft},
        Streams
    ),
    State1 = lists:foldl(
        fun(StreamId, Acc) ->
            Acc1 = refuse_request(Acc, StreamId, 408, ~"Request Timeout"),
            _ = send_rst_stream(Acc1, StreamId, no_error),
            remove_reset_stream(Acc1, StreamId)
        end,
        State,
        Expired
    ),
    case Next of
        infinity -> State1;
        Left -> State1#loop{arrival_timer = start_arrival_timer(Left)}
    end.

%% A header block whose CONTINUATION frames are still to come.
-spec await_continuation(#loop{}, stream_id()) -> #loop{}.
await_continuation(State, StreamId) ->
    arm_arrival_timer(State#loop{
        awaiting_continuation = StreamId, block_since = erlang:monotonic_time(millisecond)
    }).

-spec start_grace(timeout()) -> ok.
start_grace(infinity) ->
    ok;
start_grace(Grace) ->
    _ = erlang:start_timer(Grace, self(), {?MODULE, connection_age_grace}),
    ok.

%% The `connection_age` grace ran out with requests still open: reset each
%% stream not yet closed with CANCEL (RFC 9113 §8.4, the request is no
%% longer wanted) and close the conn. A client that has only seen the
%% first GOAWAY (a grace shorter than its answer to the PING) gets the
%% final one first, naming the last stream this conn took: any stream it
%% opened after that was not processed and is safe to retry (§6.8).
-spec grace_expired(#loop{}) -> no_return().
grace_expired(#loop{streams = Streams} = State) ->
    _ = send(State, [
        final_goaway_frame(State)
        | [
            roadrunner_http2_frame:encode({rst_stream, StreamId, cancel})
         || StreamId := #stream{state = StreamState} <- Streams, StreamState =/= closed
        ]
    ]),
    exit_lingering(State, connection_age_grace).

-spec final_goaway_frame(#loop{}) -> iodata().
final_goaway_frame(#loop{goaway = {final, _}}) ->
    [];
final_goaway_frame(#loop{last_stream_id = LastId}) ->
    ?GOAWAY(LastId, no_error).

%% Spawn the worker for `StreamId`. A worker started once the drain has
%% begun (a stream below the GOAWAY whose body was still arriving, or a
%% request parked for an in-flight slot) gets the drain message right
%% away, as the workers already running did in `start_drain/2`.
-spec start_worker(#loop{}, stream_id(), roadrunner_req:request()) -> {pid(), reference()}.
start_worker(
    #loop{
        cfg = #h2_cfg{proto_opts = ProtoOpts, heap_floor = HeapFloor},
        peer_max_header_list_size = PeerLimit,
        drain_deadline = Deadline
    },
    StreamId,
    Req
) ->
    {WorkerPid, _MonRef} =
        Worker = roadrunner_http2_stream_worker:start(
            self(),
            StreamId,
            Req,
            ProtoOpts,
            PeerLimit,
            roadrunner_stream_worker:heap_floor(HeapFloor, StreamId, h2)
        ),
    _ =
        case Deadline of
            undefined -> ok;
            _ -> WorkerPid ! {roadrunner_drain, Deadline}
        end,
    Worker.

%% Once we're draining and the streams map empties, exit cleanly.
%% Called after every event that could remove a stream. Note that
%% `exit_clean/1` is `no_return`, so on the drained branch this
%% function never returns and the caller's tail-call to
%% `recv_more/1` is dead — typed as `#loop{}` rather than
%% `no_return()` so the type-checker sees the live path.
-spec maybe_exit_when_drained(#loop{}) -> #loop{}.
maybe_exit_when_drained(#loop{goaway = {final, Reason}, streams = Streams} = State) when
    map_size(Streams) =:= 0
->
    exit_lingering(State, Reason);
maybe_exit_when_drained(State) ->
    State.

%% =============================================================================
%% Per-frame dispatch — peer → server frames
%% =============================================================================

-spec handle_frame(roadrunner_http2_frame:frame(), #loop{}) -> no_return().
%% RFC 9113 §6.10: while a HEADERS / PUSH_PROMISE block is in
%% mid-flight (no END_HEADERS yet), the next frame MUST be a
%% CONTINUATION on the same stream. Anything else is PROTOCOL_ERROR.
handle_frame(Frame, #loop{awaiting_continuation = Awaiting} = State) when
    Awaiting =/= undefined
->
    case Frame of
        {continuation, Awaiting, Flags, Fragment} ->
            on_continuation(Awaiting, Flags, Fragment, State);
        _ ->
            goaway_exit(State, protocol_error)
    end;
handle_frame({settings, 1, _}, #loop{cfg = #h2_cfg{max_concurrent_streams = MaxStreams}} = State) ->
    %% The client applied our SETTINGS (RFC 9113 §6.5.3): we send one
    %% SETTINGS frame, so this puts our stream limit in force. Streams
    %% already open stay; new ones over the limit are refused.
    frame_loop((control_frame(State))#loop{stream_limit = MaxStreams});
handle_frame({settings, 0, Params}, State0) ->
    State = control_frame(State0),
    case validate_settings(Params) of
        ok ->
            case apply_initial_window_size(Params, State) of
                {ok, State1} ->
                    %% Raising INITIAL_WINDOW_SIZE grows open streams' send
                    %% windows (RFC 9113 §6.9.2): ACK, then drain any sends
                    %% blocked at the old window, like the WINDOW_UPDATE path.
                    State2 = apply_peer_max_header_list_size(
                        Params, apply_header_table_size(Params, State1)
                    ),
                    _ = send_frame(State2, roadrunner_http2_frame:encode({settings, 1, []})),
                    case State of
                        %% No window moved: nothing can go out that could not before.
                        #loop{peer_initial_window = Window} when
                            Window =:= State2#loop.peer_initial_window
                        ->
                            frame_loop(State2);
                        #loop{} ->
                            frame_loop(flush_after_settings(State2))
                    end;
                {error, flow_control_error} ->
                    goaway_exit(State, flow_control_error)
            end;
        {error, {protocol_error, _}} ->
            goaway_exit(State, protocol_error);
        {error, {flow_control_error, _}} ->
            goaway_exit(State, flow_control_error)
    end;
handle_frame({ping, 1, ?LIVENESS_PING}, #loop{liveness_ping = true} = State) ->
    frame_loop(State#loop{liveness_ping = false});
handle_frame({ping, 1, ?GOAWAY_PING}, #loop{goaway = {announced, TRef, Reason}} = State) ->
    _ = erlang:cancel_timer(TRef, [{async, true}, {info, false}]),
    frame_loop(final_goaway(State, Reason));
handle_frame({ping, 1, _Data}, State) ->
    %% The ACK of a PING the server never sent or no longer waits on (its
    %% liveness or drain PING included): it serves nothing, and
    %% `ping_policy` judges only the PINGs it answers.
    frame_loop(control_frame(State));
handle_frame({ping, 0, Opaque}, State) ->
    Ack = roadrunner_http2_frame:encode({ping, 1, Opaque}),
    case ping_strike(State) of
        {ok, State1} ->
            _ = send_frame(State1, Ack),
            frame_loop(State1);
        too_many_pings ->
            too_many_pings(State, Ack)
    end;
handle_frame(
    {window_update, 0, Inc}, #loop{conn_send_window = Old, conn_send_top = Top} = State
) ->
    case Old + Inc of
        New when New > ?MAX_WINDOW ->
            goaway_exit(State, flow_control_error);
        New when New =< Top; Old =< 0 ->
            %% Only our DATA spends the window, so it is not counted: a
            %% client cannot send more such ones before more of ours went
            %% out.
            frame_loop(
                flush_conn_held(
                    State#loop{conn_send_window = New, conn_send_top = max(New, Top)}
                )
            );
        New ->
            frame_loop(
                flush_conn_held(State#loop{
                    conn_send_window = New,
                    conn_send_top = New,
                    control_frames = control_count(State)
                })
            )
    end;
handle_frame({window_update, StreamId, Inc}, #loop{streams = Streams} = State0) ->
    case Streams of
        #{StreamId := #stream{send_window = SW, raised = Raised} = Stream} ->
            case SW + Inc of
                New when New > ?MAX_WINDOW ->
                    %% RFC 9113 §6.9.1: stream-level overflow is a
                    %% stream error, not a connection error. The stream's
                    %% worker may still be running, so tear the stream
                    %% down the way a peer reset does: the worker is told,
                    %% and its slot is held until it ends.
                    State = control_frame(State0),
                    _ = send_rst_stream(State, StreamId, flow_control_error),
                    frame_loop(reset_stream(State, StreamId, peer));
                New ->
                    Start = State0#loop.peer_initial_window,
                    Stream1 = Stream#stream{send_window = New, raised = max(Raised, New - Start)},
                    State = State0#loop{
                        streams = Streams#{StreamId := Stream1},
                        control_frames = stream_update_count(
                            SW, New, Start + Raised, Stream, State0
                        )
                    },
                    frame_loop(flush_pending_data(State, StreamId))
            end;
        #{} ->
            %% RFC 9113 §5.1: WINDOW_UPDATE on an idle stream is
            %% PROTOCOL_ERROR. A closed-stream WU (id <=
            %% peer_stream_id) is silently ignored per §6.9.
            case StreamId > State0#loop.peer_stream_id of
                true ->
                    goaway_exit(State0, protocol_error);
                false ->
                    frame_loop(control_frame(State0))
            end
    end;
handle_frame(
    {priority, StreamId, #{stream_dependency := StreamId}}, #loop{streams = Streams} = State0
) ->
    State = control_frame(State0),
    %% RFC 9113 §5.3.1: a stream cannot depend on itself —
    %% stream-error PROTOCOL_ERROR. A stream we hold is torn down the way
    %% a peer reset does (its worker told; its slot held until the worker
    %% ends), so no frame of ours follows the RST_STREAM.
    _ = send_rst_stream(State, StreamId, protocol_error),
    case Streams of
        #{StreamId := _} -> frame_loop(reset_stream(State, StreamId, peer));
        #{} -> frame_loop(State)
    end;
handle_frame({priority, _, _}, State) ->
    frame_loop(control_frame(State));
handle_frame({rst_stream, StreamId, _}, #loop{streams = Streams} = State) ->
    case Streams of
        #{StreamId := #stream{worker_ref = undefined}} ->
            %% No handler runs for it (its body was still to come, it
            %% waited for a slot or its turn in `queued`, or its handler
            %% ended with DATA still queued), so the rapid reset guard does not see it: the
            %% reset serves nothing.
            frame_loop(drop_reset_stream(control_frame(State), StreamId, peer));
        #{StreamId := _} ->
            frame_loop(drop_reset_stream(State, StreamId, peer));
        #{} ->
            %% RFC 9113 §5.1: RST_STREAM on an idle stream is
            %% PROTOCOL_ERROR (we never opened it). On a closed
            %% stream (id <= peer_stream_id) the receipt is a no-op
            %% per §5.4 — it's the peer telling us about the
            %% already-closed lifecycle, and serves nothing.
            case StreamId > State#loop.peer_stream_id of
                true ->
                    goaway_exit(State, protocol_error);
                false ->
                    frame_loop(control_frame(State))
            end
    end;
handle_frame({goaway, _, no_error, _}, State) ->
    %% The client is shutting down gracefully (RFC 9113 §6.8). Its GOAWAY
    %% only bars streams the server would open, and the requests it already
    %% sent still wait for their answers: serve them to their end, then
    %% close (`peer_goaway/1`).
    frame_loop(peer_goaway(control_frame(State)));
handle_frame({goaway, _, _, _}, State) ->
    %% The client closes the connection for an error (RFC 9113 §5.4.1):
    %% nothing more on it is wanted.
    exit_clean(State, peer_closed);
handle_frame({headers, StreamId, Flags, Priority, Fragment}, State) ->
    on_headers(StreamId, Flags, Priority, Fragment, State);
handle_frame({continuation, StreamId, Flags, Fragment}, State) ->
    on_continuation(StreamId, Flags, Fragment, State);
handle_frame({data, StreamId, Flags, <<>>, FlowLen}, #loop{streams = Streams} = State) when
    Flags band 16#01 =:= 0
->
    %% A DATA frame that carries nothing and does not end its stream serves
    %% nothing (CVE-2019-9518, empty frames flood). Without padding there is
    %% nothing to take on a stream still open, not even window. On a stream
    %% the conn no longer holds, `on_data/5` counts it.
    case Streams of
        #{StreamId := #stream{end_stream_seen = false}} when FlowLen =:= 0 ->
            frame_loop(control_frame(State));
        #{StreamId := _} ->
            on_data(StreamId, Flags, <<>>, FlowLen, control_frame(State));
        #{} ->
            on_data(StreamId, Flags, <<>>, FlowLen, State)
    end;
handle_frame({data, StreamId, Flags, Payload, FlowLen}, State) ->
    on_data(StreamId, Flags, Payload, FlowLen, grow_buffer(Flags, Payload, State));
handle_frame({push_promise, _, _, _, _}, State) ->
    %% Servers MUST NOT receive PUSH_PROMISE — RFC 9113 §6.6.
    goaway_exit(State, protocol_error);
handle_frame({unknown, _Type, _StreamId}, State) ->
    %% RFC 9113 §4.1: unknown frame types MUST be ignored. The
    %% awaiting_continuation guard above already rejected the
    %% mid-header-block case (§6.10), so reaching here is benign, and
    %% serves nothing.
    frame_loop(control_frame(State)).

%% A prior-knowledge h2c socket starts with the small `idle_recv_buffer`,
%% which bounds what an idle connection holds, and every `{active, N}` read
%% is sized by it. A request body that may be larger, a DATA frame with a
%% payload that does not end its stream or does not fit in that buffer,
%% grows it to `recv_buffer` for the rest of the connection, so large
%% bodies are not read in small pieces. A small body sent whole in one
%% frame, as an API client's JSON usually is, leaves it small, like the
%% HTTP/1.1 threshold in `roadrunner_conn_loop:grow_buffer/3`. It stays
%% grown: the driver hands a freed buffer back to the next read that fits
%% in it, so shrinking would not release it.
-spec grow_buffer(non_neg_integer(), binary(), #loop{}) -> #loop{}.
grow_buffer(_Flags, _Payload, #loop{grow_buffer = undefined} = State) ->
    State;
grow_buffer(_Flags, <<>>, State) ->
    State;
grow_buffer(Flags, Payload, #loop{grow_buffer = {Idle, _Max}} = State) when
    Flags band 16#01 =/= 0, byte_size(Payload) =< Idle
->
    State;
grow_buffer(
    _Flags, _Payload, #loop{cfg = #h2_cfg{socket = Socket}, grow_buffer = {_Idle, Max}} = State
) ->
    _ = roadrunner_transport:setopts(Socket, [{buffer, Max}]),
    State#loop{grow_buffer = undefined}.

%% --- HEADERS / CONTINUATION ---

on_headers(StreamId, _Flags, _Priority, _Fragment, State) when StreamId rem 2 =:= 0 ->
    %% RFC 9113 §5.1.1: client-initiated stream IDs are odd.
    goaway_exit(State, protocol_error);
on_headers(StreamId, Flags, Priority, Fragment, #loop{streams = Streams} = State) when
    is_map_key(StreamId, Streams)
->
    %% HEADERS for an already-open stream — only valid as a
    %% trailer block per RFC 9113 §8.1: peer's first HEADERS
    %% must have been finalized (end_headers + decoded), the
    %% stream's body must be open (no END_STREAM yet), and the
    %% trailer HEADERS frame MUST set END_STREAM.
    #{StreamId := Stream} = Streams,
    case is_trailer_block(Stream, Flags) of
        true ->
            EndHeaders = (Flags band 16#04) =/= 0,
            Stream1 = Stream#stream{
                header_fragment = Fragment,
                header_len = byte_size(Fragment),
                end_headers = EndHeaders,
                end_stream_seen = true
            },
            case Priority of
                #{stream_dependency := StreamId} ->
                    %% RFC 9113 §5.3.1: a stream cannot depend on itself —
                    %% stream-error PROTOCOL_ERROR, its trailer block still
                    %% decoded (`refuse_block/5`).
                    State1 = update_stream(State, StreamId, Stream1#stream{refused = protocol_error}),
                    refuse_block(StreamId, EndHeaders, Fragment, protocol_error, State1);
                _ ->
                    State1 = update_stream(State, StreamId, Stream1),
                    case EndHeaders of
                        true -> finalize_trailers(StreamId, State1);
                        false -> frame_loop(await_continuation(State1, StreamId))
                    end
            end;
        false ->
            goaway_exit(State, protocol_error)
    end;
on_headers(StreamId, Flags, _Priority, Fragment, #loop{reset_ids = {_, Ids}} = State) when
    StreamId =< State#loop.peer_stream_id, is_map_key(StreamId, Ids)
->
    %% Trailers the peer sent before it saw our RST_STREAM (RFC 9113 §5.1:
    %% ignored on a stream we reset), decoded all the same so the HPACK
    %% state stays in step (§4.3). Only an id at or below the last opened
    %% one can be remembered, so a new stream's HEADERS skips the lookup.
    refuse_new_stream(StreamId, Flags, Fragment, ignore, State);
on_headers(StreamId, _Flags, _Priority, _Fragment, State) when
    StreamId =< State#loop.peer_stream_id
->
    %% RFC 9113 §5.1.1: stream IDs MUST monotonically increase.
    %% Receiving a HEADERS for a stream id we've already advanced
    %% past (without it being currently open) means the peer is
    %% trying to (re)open a closed stream — STREAM_CLOSED is the
    %% nominal stream error, but with an unknown stream we have
    %% no per-stream context to RST against, so treat as a
    %% connection error.
    goaway_exit(State, protocol_error);
on_headers(StreamId, Flags, #{stream_dependency := StreamId}, Fragment, State) ->
    %% RFC 9113 §5.3.1: a stream cannot depend on itself —
    %% stream-error PROTOCOL_ERROR.
    refuse_new_stream(StreamId, Flags, Fragment, protocol_error, State);
on_headers(StreamId, Flags, _Priority, Fragment, #loop{goaway = {final, _}} = State) ->
    %% Past the final GOAWAY(NO_ERROR) of a graceful close: refuse all
    %% new streams. The peer already saw it; it knows new requests on
    %% this conn won't be served, and may retry them elsewhere.
    refuse_new_stream(StreamId, Flags, Fragment, refused_stream, State);
on_headers(
    StreamId,
    Flags,
    _Priority,
    Fragment,
    #loop{
        cfg = #h2_cfg{max_concurrent_streams = Max},
        live_streams = Live,
        reset_workers = Reset,
        stream_limit = Limit
    } = State
) when
    Live + map_size(Reset) >= Limit; map_size(Reset) >= Max
->
    %% Before the client acknowledges our SETTINGS `Limit` may be above
    %% `Max`, but the handlers of reset streams alone filling `Max` leave a
    %% new stream nothing to run on: it would only wait behind work the
    %% client abandoned, so it is refused as it would be after the ACK.
    refuse_over_limit(StreamId, Flags, Fragment, map_size(Reset) >= Max, State);
on_headers(StreamId, Flags, _Priority, Fragment, State) ->
    EndHeaders = (Flags band 16#04) =/= 0,
    EndStream = (Flags band 16#01) =/= 0,
    Stream = new_stream(
        Fragment,
        EndHeaders,
        EndStream,
        State#loop.peer_initial_window,
        ?INITIAL_WINDOW,
        State#loop.cfg#h2_cfg.max_content_length
    ),
    State1 = State#loop{
        streams = (State#loop.streams)#{StreamId => Stream},
        live_streams = State#loop.live_streams + 1,
        idle_deadline = undefined,
        last_stream_id = StreamId,
        peer_stream_id = StreamId
    },
    if
        EndHeaders -> finalize_headers(StreamId, State1);
        true -> frame_loop(await_continuation(State1, StreamId))
    end.

%% A stream over the concurrency limit is refused with REFUSED_STREAM, which
%% the client may retry (RFC 9113 §8.7). When the handlers of reset streams
%% fill the whole limit on their own (the `true` clauses), the client has no stream
%% left that it waits on and nothing it opens can be admitted until one of
%% those handlers ends. `max_concurrent_streams` refusals in that state,
%% with none of the handlers ending in between, mean it keeps opening
%% streams far beyond the limit: the connection ends with
%% GOAWAY(ENHANCE_YOUR_CALM), the code for a peer exhausting resources
%% (§5.4.1, §7). A client that still has streams of its own open is only
%% refused, as it may have opened the new stream before it saw our limit
%% come into force, or while a stream it reset still had its handler
%% running.
-spec refuse_over_limit(stream_id(), non_neg_integer(), binary(), boolean(), #loop{}) ->
    no_return().
refuse_over_limit(_StreamId, _Flags, _Fragment, true, #loop{reset_refusals = Refusals} = State) when
    Refusals >= State#loop.cfg#h2_cfg.max_concurrent_streams
->
    goaway_exit(State, enhance_your_calm);
refuse_over_limit(StreamId, Flags, Fragment, true, #loop{reset_refusals = Refusals} = State) ->
    refuse_new_stream(
        StreamId, Flags, Fragment, refused_stream, State#loop{reset_refusals = Refusals + 1}
    );
refuse_over_limit(StreamId, Flags, Fragment, false, State) ->
    refuse_new_stream(StreamId, Flags, Fragment, refused_stream, State).

%% RFC 9113 §4.3, §6.8: a field block updates the connection's HPACK
%% state even when we refuse its stream, so the block is decoded (once its
%% CONTINUATION frames are in) before the stream is reset; skipping it
%% would desync our decoder from the peer's encoder for every later block.
%% The refused stream still uses its id (§5.1.1), so DATA the peer already
%% sent on it lands on a closed stream, not an idle one, and it never
%% counts toward `max_concurrent_streams`.
-spec refuse_new_stream(
    stream_id(), non_neg_integer(), binary(), roadrunner_http2_frame:error_code() | ignore, #loop{}
) -> no_return().
refuse_new_stream(StreamId, Flags, Fragment, Code, State0) ->
    %% A refused request serves nothing, and nor does a field block on a
    %% stream the conn reset (`control_frame/1`): decoding it is work all
    %% the same, and a peer could send any number on one stream.
    State = control_frame(State0),
    EndHeaders = (Flags band 16#04) =/= 0,
    Stream = new_stream(
        Fragment,
        EndHeaders,
        (Flags band 16#01) =/= 0,
        State#loop.peer_initial_window,
        ?INITIAL_WINDOW,
        State#loop.cfg#h2_cfg.max_content_length
    ),
    State1 = State#loop{
        streams = (State#loop.streams)#{
            StreamId => Stream#stream{state = closed, counted = false, refused = Code}
        },
        peer_stream_id = max(StreamId, State#loop.peer_stream_id)
    },
    refuse_block(StreamId, EndHeaders, Fragment, Code, State1).

%% A refused stream's field block: decode it now when complete, or wait
%% for its CONTINUATION frames (`on_continuation/4` finishes it).
-spec refuse_block(
    stream_id(), boolean(), binary(), roadrunner_http2_frame:error_code() | ignore, #loop{}
) -> no_return().
refuse_block(StreamId, true, Fragment, Code, State) ->
    reset_refused(StreamId, Fragment, Code, State);
refuse_block(StreamId, false, _Fragment, _Code, State) ->
    frame_loop(await_continuation(State, StreamId)).

%% Decode a refused stream's complete field block for its HPACK side
%% effects only, then reset the stream with `Code`, or drop it with
%% `ignore`.
-spec reset_refused(
    stream_id(), iodata(), roadrunner_http2_frame:error_code() | ignore, #loop{}
) -> no_return().
reset_refused(StreamId, Fragment, Code, #loop{hpack_dec = Dec} = State) ->
    case roadrunner_http2_hpack:decode(iolist_to_binary(Fragment), Dec) of
        {ok, _Headers, Dec1} ->
            State1 = State#loop{hpack_dec = Dec1},
            _ =
                case Code of
                    ignore -> ok;
                    _ -> send_rst_stream(State1, StreamId, Code)
                end,
            frame_loop(reset_stream(State1, StreamId, peer));
        {error, Reason} ->
            goaway_exit(State, decode_error_code(Reason))
    end.

%% The GOAWAY code for a field block that did not decode. RFC 9113 §4.3:
%% a decoding error is a connection error of type COMPRESSION_ERROR. An
%% invalid field name or value decodes but makes the message malformed
%% (§8.2.1), a PROTOCOL_ERROR; the decoder stops there, without the rest
%% of the block, so the connection cannot go on either (§5.4.1 lets a
%% stream error be treated as a connection error).
-spec decode_error_code(roadrunner_http2_hpack:decode_error()) ->
    roadrunner_http2_frame:error_code().
decode_error_code(bad_header_name) -> protocol_error;
decode_error_code(bad_header_value) -> protocol_error;
decode_error_code(_) -> compression_error.

new_stream(Fragment, EndHeaders, EndStream, SendWindow, RecvWindow, BodyCap) ->
    #stream{
        header_fragment = Fragment,
        header_len = byte_size(Fragment),
        end_headers = EndHeaders,
        end_stream_seen = EndStream,
        body_cap = BodyCap,
        send_window = SendWindow,
        recv_window = RecvWindow,
        pending_sends = queue:new()
    }.

on_continuation(
    StreamId,
    Flags,
    Fragment,
    #loop{cfg = #h2_cfg{header_block_ceiling = Ceiling}, streams = Streams} = State
) ->
    case Streams of
        #{
            StreamId :=
                #stream{
                    end_headers = false,
                    header_fragment = Frags,
                    header_len = Len,
                    headers = PriorHeaders,
                    refused = Refused
                } = Stream
        } ->
            FragLen = byte_size(Fragment),
            NewLen = Len + FragLen,
            EndHeaders = (Flags band 16#04) =/= 0,
            %% CONTINUATION-flood guard, both variants. The assembled
            %% block crossed the ceiling (memory exhaustion), or a non-final
            %% empty CONTINUATION made no forward progress (an endless
            %% stream of those pins the conn in header assembly without
            %% ever growing the byte total). Each frame is bounded by
            %% MAX_FRAME_SIZE but neither the cumulative size nor the
            %% frame count is otherwise limited. The per-connection HPACK
            %% context can't be resynced if we skip the block, so this is
            %% a connection error rather than a per-stream reject (a block
            %% only over `max_header_block` is, in `finalize_headers/2`).
            %% ENHANCE_YOUR_CALM is the RFC 9113 §6.5.2 resource-limit code.
            case NewLen > Ceiling orelse (FragLen =:= 0 andalso not EndHeaders) of
                true ->
                    goaway_exit(State, enhance_your_calm);
                false ->
                    Stream1 = Stream#stream{
                        header_fragment = [Frags, Fragment],
                        header_len = NewLen,
                        end_headers = EndHeaders
                    },
                    Streams1 = Streams#{StreamId := Stream1},
                    case EndHeaders of
                        false ->
                            frame_loop(State#loop{streams = Streams1});
                        true ->
                            %% Reset awaiting_continuation in the same record
                            %% update on the END_HEADERS path; two sequential
                            %% `#loop{}` updates would copy the record twice.
                            State1 = State#loop{
                                streams = Streams1, awaiting_continuation = undefined
                            },
                            case {Refused, PriorHeaders} of
                                {undefined, undefined} ->
                                    finalize_headers(StreamId, State1);
                                {undefined, _} ->
                                    finalize_trailers(StreamId, State1);
                                {Code, _} ->
                                    reset_refused(StreamId, [Frags, Fragment], Code, State1)
                            end
                    end
            end;
        _ ->
            goaway_exit(State, protocol_error)
    end.

%% Decode an inbound trailer HPACK block. We currently drop the
%% decoded fields (handlers don't see request trailers yet) but
%% MUST advance the HPACK decoder context so subsequent header
%% blocks decode correctly. After consuming, dispatch the
%% pending request (END_STREAM was already set by `on_headers/5`), or
%% reset its stream when a pseudo-header is among them (RFC 9113 §8.1).
finalize_trailers(StreamId, #loop{streams = Streams, hpack_dec = Dec} = State) ->
    #{StreamId := #stream{header_fragment = Fragment} = Stream} = Streams,
    case roadrunner_http2_hpack:decode(iolist_to_binary(Fragment), Dec) of
        {ok, Trailers, Dec1} ->
            Stream1 = Stream#stream{header_fragment = <<>>},
            State1 = State#loop{
                hpack_dec = Dec1,
                streams = Streams#{StreamId := Stream1}
            },
            case roadrunner_http:has_pseudo_header(Trailers) of
                true ->
                    _ = send_rst_stream(State1, StreamId, protocol_error),
                    frame_loop(reset_stream(State1, StreamId, peer));
                false ->
                    case Stream1#stream.manual of
                        false -> dispatch_stream(StreamId, State1);
                        true -> body_in(StreamId, Stream1, State1)
                    end
            end;
        {error, Reason} ->
            goaway_exit(State, decode_error_code(Reason))
    end.

%% Decode the accumulated HPACK fragment, store decoded headers on
%% the stream entry. If END_STREAM was set on the HEADERS frame,
%% dispatch the worker now (no body); otherwise wait for DATA.
finalize_headers(
    StreamId,
    #loop{
        cfg = #h2_cfg{max_header_block = MaxHeaderBlock, max_header_list_size = MaxHLS},
        streams = Streams,
        hpack_dec = Dec
    } = State
) ->
    #{
        StreamId := #stream{
            header_fragment = Fragment,
            header_len = Len,
            end_stream_seen = EndStreamSeen
        } = Stream
    } = Streams,
    case roadrunner_http2_hpack:decode(iolist_to_binary(Fragment), Dec) of
        {ok, Headers, Dec1} ->
            %% A request with a body still to come notes when its headers
            %% were decoded (`headers_at`); one dispatched now takes the time
            %% as it is built (`dispatch_request/5`).
            Stream1 =
                case EndStreamSeen of
                    true ->
                        Stream#stream{headers = Headers, header_fragment = <<>>};
                    false ->
                        Stream#stream{
                            headers = Headers,
                            header_fragment = <<>>,
                            headers_at = erlang:monotonic_time(millisecond)
                        }
                end,
            %% Commit the mutated HPACK context even if we reject below: the
            %% decode advanced the dynamic table, so dropping it would desync
            %% our decoder from the peer's encoder for every later block.
            State1 = State#loop{
                hpack_dec = Dec1,
                streams = Streams#{StreamId := Stream1}
            },
            case Len > MaxHeaderBlock orelse roadrunner_http:header_list_size(Headers) > MaxHLS of
                true ->
                    %% The block is over `max_header_block`, or the decoded
                    %% list over the MAX_HEADER_LIST_SIZE we advertised (RFC
                    %% 9113 §6.5.2). Either refuses this request alone
                    %% (§10.5.1): answer 431, then RST_STREAM(NO_ERROR)
                    %% (decode succeeded, so the connection is intact), and
                    %% drop the stream; no worker is dispatched until
                    %% END_STREAM.
                    State2 = refuse_request(
                        State1, StreamId, 431, ~"Request Header Fields Too Large"
                    ),
                    _ = send_rst_stream(State2, StreamId, no_error),
                    frame_loop(remove_reset_stream(State2, StreamId));
                false ->
                    case EndStreamSeen of
                        true -> dispatch_stream(StreamId, State1);
                        false -> await_body(StreamId, Headers, State1)
                    end
            end;
        {error, Reason} ->
            goaway_exit(State, decode_error_code(Reason))
    end.

%% A request whose body is still to come. In manual body mode its worker
%% starts now and reads it (`dispatch_reading/3`). In auto mode the conn
%% buffers the body, so all that can refuse the request does so first, as
%% on HTTP/1.1 (`roadrunner_conn_loop:read_body_phase/3`): it is built and
%% checked, charged to its client's rate (`admission/5`), and given its
%% in-flight slot (`slot_before_body/4`). A client over its rate so never
%% holds a slot, and one that leaves its bodies unfinished pays for each.
%% RFC 9110 §10.1.1: one that expects `100-continue` (HTTP/2 being
%% "HTTP/1.1 or later") gets an answer instead of leaving the client to time
%% out its wait: a 413 when its declared `content-length` is already over
%% its route's body cap, the status its body would earn anyway, else the
%% interim 100 that asks for the body, sent at once, or in manual mode on the
%% worker's first read, so a handler that answers from the headers alone
%% never has the client upload the body.
-spec await_body(stream_id(), roadrunner_http:headers(), #loop{}) -> no_return().
await_body(
    StreamId, Headers, #loop{cfg = #h2_cfg{body_buffering = manual}} = State
) ->
    Continue = expects_continue(StreamId, Headers, State),
    dispatch_reading(StreamId, Continue, State);
await_body(StreamId, Headers, #loop{streams = Streams} = State) ->
    #{StreamId := Stream} = Streams,
    case admission(StreamId, Stream, Headers, {body, <<>>}, State) of
        {ok, Req, NewBuf} ->
            Arriving = Stream#stream{req = Req, headers = roadrunner_conn:kept_headers(Headers)},
            State1 = State#loop{
                req_id_buffer = NewBuf, streams = Streams#{StreamId := Arriving}
            },
            Continue = expects_continue(StreamId, Headers, State1),
            slot_before_body(StreamId, Req, Continue, State1);
        {refused, State1} ->
            frame_loop(State1)
    end.

%% Whether the client waits for a 100 before it sends the body; a request
%% refused for what it expects does not come back.
-spec expects_continue(stream_id(), roadrunner_http:headers(), #loop{}) -> boolean().
expects_continue(
    StreamId,
    Headers,
    #loop{cfg = #h2_cfg{proto_opts = ProtoOpts, max_content_length = MaxCL}} = State
) ->
    case roadrunner_conn:expect_answer(ProtoOpts, Headers, MaxCL) of
        too_large ->
            reject_too_large(State, StreamId);
        malformed ->
            frame_loop(remove_reset_stream(reset_malformed(State, StreamId), StreamId));
        Answer ->
            Answer =:= continue
    end.

%% Take the in-flight slot of a request whose body the conn is about to
%% buffer, as HTTP/1.1 does on a shed listener and manual mode does by
%% starting its worker: `max_concurrent_requests` then bounds the bodies
%% held as well as the handlers, and a request over it is refused before
%% it sends its body. A request no route answers would hold a slot for a
%% body nobody reads: its 404 or 405 goes out now instead, from a worker
%% started as in manual mode, and the body is dropped. In queue mode a
%% request waits for its slot with its body in hand, so it asks for one
%% only then (`start_request/5`).
-spec slot_before_body(stream_id(), roadrunner_req:request(), boolean(), #loop{}) -> no_return().
slot_before_body(
    StreamId, _Req, Continue, #loop{cfg = #h2_cfg{max_concurrent_requests = infinity}} = State
) ->
    body_arriving(StreamId, Continue, State);
slot_before_body(StreamId, _Req, Continue, #loop{cfg = #h2_cfg{overload = Overload}} = State) when
    element(1, Overload) =:= queue
->
    body_arriving(StreamId, Continue, State);
slot_before_body(
    StreamId,
    Req,
    Continue,
    #loop{
        cfg = #h2_cfg{
            proto_opts = #proto_opts{dispatch = Dispatch},
            max_concurrent_requests = Max,
            inflight_counter = Counter,
            slot_cell = Cell,
            overload = Overload
        },
        streams = Streams
    } = State
) ->
    case roadrunner_conn:resolve_handler(Dispatch, Req) of
        {ok, _Handler, _Bindings, _Pipeline, _State, _Limits} ->
            case roadrunner_conn:acquire_request_slot(Max, Counter, Cell, Overload, StreamId) of
                true ->
                    #{StreamId := Stream} = Streams,
                    body_arriving(StreamId, Continue, State#loop{
                        streams = Streams#{StreamId := Stream#stream{slot = true}}
                    });
                Over ->
                    ok = count_request(State),
                    frame_loop(over_ceiling(State, StreamId, Over))
            end;
        _Unanswered ->
            dispatch_reading(StreamId, Continue, State)
    end.

%% Wait for the body of an admitted request, asked for with a 100 when the
%% client waits for one. It has `arrival_timeout` to arrive.
-spec body_arriving(stream_id(), boolean(), #loop{}) -> no_return().
body_arriving(StreamId, true, State) ->
    frame_loop(send_continue(arm_arrival_timer(State), StreamId));
body_arriving(_StreamId, false, State) ->
    frame_loop(arm_arrival_timer(State)).

%% Count a request the conn answers itself, as `start_request/5` does one
%% it dispatches.
-spec count_request(#loop{}) -> ok.
count_request(#loop{cfg = #h2_cfg{proto_opts = #proto_opts{requests_counter = Counter}}}) ->
    atomics:add(Counter, 1, 1).

%% Refuse a request over the in-flight ceiling, with no worker started:
%% retry-safe with REFUSED_STREAM, or, on a shed listener, with a 503 and
%% `Retry-After`, so the client waits instead of retrying the stream at
%% once.
-spec over_ceiling(#loop{}, stream_id(), false | {shed, pos_integer()}) -> #loop{}.
over_ceiling(#loop{cfg = #h2_cfg{listener_name = ListenerName}} = State, StreamId, Over) ->
    ok = throttle_stream(State, ListenerName),
    State1 =
        case Over of
            false ->
                _ = send_rst_stream(State, StreamId, refused_stream),
                State;
            {shed, RetryAfter} ->
                retry_later(State, StreamId, 503, RetryAfter)
        end,
    remove_reset_stream(State1, StreamId).

%% The interim `100 (Continue)`: a HEADERS frame with `:status` alone and
%% no END_STREAM, the final response following on the same stream.
-spec send_continue(#loop{}, stream_id()) -> #loop{}.
send_continue(#loop{hpack_enc = Enc} = State, StreamId) ->
    {Block, Enc1} = roadrunner_http2_hpack:encode([{~":status", ~"100"}], Enc),
    _ = send_frame(
        State, roadrunner_http2_frame:encode_field_block(StreamId, 16#04, Block)
    ),
    State#loop{
        hpack_enc = Enc1,
        ping_clock = undefined,
        control_frames = control_credit(State#loop.control_frames, 1)
    }.

%% RFC 9113 §8.1: the request body is over its cap. Answer 413
%% before the full request, then RST_STREAM(NO_ERROR) to ask the client to
%% stop sending the rest, and drop the stream (no worker was dispatched,
%% dispatch is at END_STREAM).
-spec reject_too_large(#loop{}, stream_id()) -> no_return().
reject_too_large(State, StreamId) ->
    State1 = refuse_request(State, StreamId, 413, ~"Payload Too Large"),
    _ = send_rst_stream(State1, StreamId, no_error),
    frame_loop(remove_reset_stream(State1, StreamId)).

%% The answer the conn gives a request it refuses itself, before any
%% handler runs (431, 413, 408): its status and a short text when the client's
%% flow-control windows take the text (RFC 9113 §6.9.1), else the status
%% alone. The stream is reset right after, so a text held back for a
%% window to open would never be sent.
-spec refuse_request(#loop{}, stream_id(), 408 | 413 | 431, binary()) -> #loop{}.
refuse_request(#loop{streams = Streams} = State, StreamId, Status, Text) ->
    #{StreamId := Stream} = Streams,
    Len = byte_size(Text),
    case window_budget(State, Stream) of
        Budget when Budget >= Len ->
            {Frames, Size, State1} = response_frames(
                State, Stream, StreamId, Status, [{~"content-type", ~"text/plain"}], Text, Len, []
            ),
            _ = send(State1, Frames, Size),
            State1;
        _Short ->
            encode_and_send_headers(State, StreamId, Status, [], true)
    end.

%% --- DATA ---

on_data(StreamId, _Flags, _Payload, _FlowLen, State) when StreamId > State#loop.peer_stream_id ->
    %% RFC 9113 §5.1: DATA on an idle stream is PROTOCOL_ERROR.
    goaway_exit(State, protocol_error);
on_data(StreamId, _Flags, Payload, FlowLen, #loop{streams = Streams} = State) when
    not is_map_key(StreamId, Streams)
->
    %% DATA on a stream we no longer hold. Its bytes still consumed the
    %% peer's connection-level send window (RFC 9113 §6.9.1); return the
    %% full on-wire `FlowLen` (padding included) since we're discarding
    %% them, so the conn window doesn't drift down across resets. On a
    %% stream we reset, the peer sent it before it saw our RST_STREAM:
    %% ignored (§5.1). On any other closed stream it is STREAM_CLOSED
    %% (§6.1). A stream we hold, the common case, never gets here. Each
    %% such frame serves nothing (`control_frame/1`), but the ones with a
    %% payload the peer sent before it saw our reset, within the window the
    %% stream had left, which no refill grows after the reset. Each of
    %% those is charged at least a full frame (`?MAX_FRAME_SIZE`), so a
    %% window's worth sent a byte at a time is not free.
    State1 =
        case State#loop.reset_ids of
            {Queue, #{StreamId := Left} = Ids} when Payload =/= <<>>, Left > 0 ->
                Ids1 = Ids#{StreamId := max(0, Left - max(FlowLen, ?MAX_FRAME_SIZE))},
                State#loop{reset_ids = {Queue, Ids1}};
            {_, #{StreamId := _}} ->
                control_frame(State);
            _ ->
                _ = send_rst_stream(State, StreamId, stream_closed),
                control_frame(State)
        end,
    frame_loop(replenish_conn_window(State1, FlowLen));
on_data(StreamId, Flags, Payload, FlowLen, #loop{streams = Streams} = State) ->
    case Streams of
        #{
            StreamId :=
                #stream{
                    end_stream_seen = false,
                    body = Body,
                    body_len = Len,
                    body_cap = Cap,
                    recv_window = RW
                } = Stream
        } ->
            %% Flow control charges the full on-wire `FlowLen` (RFC 9113
            %% §6.9.1: pad-length byte + padding count). Past the window
            %% gates, the body cap and buffering use the stripped `Payload`
            %% the handler will see, so its length is only needed there. A
            %% frame we reject instead of buffering still counted against the
            %% peer's connection window (§6.9), so its `FlowLen` goes straight
            %% back, as for DATA on a closed stream; left uncounted on our side
            %% it would never trigger a refill, and each rejection would shrink
            %% the window the peer can send in for the life of the connection.
            ConnWindow = State#loop.conn_recv_window,
            if
                FlowLen > ConnWindow ->
                    %% RFC 9113 §6.9.1: more DATA than the connection-level
                    %% receive window permits is a connection-level
                    %% FLOW_CONTROL_ERROR.
                    goaway_exit(State, flow_control_error);
                FlowLen > RW ->
                    %% More DATA than the stream-level window permits is a
                    %% stream-level FLOW_CONTROL_ERROR.
                    _ = send_rst_stream(State, StreamId, flow_control_error),
                    frame_loop(replenish_conn_window(reset_stream(State, StreamId, peer), FlowLen));
                true ->
                    NewLen = Len + byte_size(Payload),
                    EndStream = (Flags band 16#01) =/= 0,
                    case stream_body_cap(NewLen, Cap, Stream, State) of
                        BodyCap when NewLen > BodyCap ->
                            body_over_cap(StreamId, Stream, NewLen, EndStream, FlowLen, State);
                        BodyCap ->
                            Stream1 = Stream#stream{
                                body = roadrunner_http:hold_body(Body, Payload),
                                body_len = NewLen,
                                body_cap = BodyCap,
                                end_stream_seen = EndStream,
                                recv_window = RW - FlowLen
                            },
                            State1 = State#loop{
                                streams = Streams#{StreamId := Stream1},
                                conn_recv_window = ConnWindow - FlowLen
                            },
                            case Stream1#stream.manual of
                                false ->
                                    %% The DATA that ends the body leaves the
                                    %% stream no more to receive, so only the
                                    %% connection's window may need credit back.
                                    case EndStream of
                                        true ->
                                            dispatch_stream(StreamId, refill_conn_window(State1));
                                        false ->
                                            frame_loop(maybe_refill_recv_windows(State1, StreamId))
                                    end;
                                true ->
                                    %% Already dispatched to a worker that
                                    %% may read it.
                                    body_in(StreamId, Stream1, refill_conn_window(State1))
                            end
                    end
            end;
        #{StreamId := _} ->
            %% RFC 9113 §5.1: the peer already sent END_STREAM (the
            %% stream is half-closed remote, with a worker dispatched),
            %% so any further DATA is a STREAM_CLOSED stream error.
            %% Reset the peer and unwind the in-flight worker rather
            %% than appending to a request body that was already
            %% delivered (which would also re-dispatch on a second
            %% END_STREAM).
            _ = send_rst_stream(State, StreamId, stream_closed),
            frame_loop(replenish_conn_window(reset_stream(State, StreamId, peer), FlowLen))
    end.

%% A DATA frame taking the body to `NewLen` bytes, past its cap. Before
%% dispatch (auto mode) the 413 is the request's answer. In manual mode the
%% worker is already running, so the frame is dropped, as is the rest of the
%% body, and the worker's read fails with `content_length_too_large` (its
%% next one, or the one it is waiting on), as on HTTP/1.1: the handler
%% answers. The frame's window goes back to the connection; the stream's
%% stays spent, so the client soon stops sending.
-spec body_over_cap(
    stream_id(), #stream{}, non_neg_integer(), boolean(), non_neg_integer(), #loop{}
) -> no_return().
body_over_cap(
    StreamId,
    #stream{manual = true, reader = Reader, recv_window = RW} = Stream,
    NewLen,
    EndStream,
    FlowLen,
    State
) ->
    ok = roadrunner_conn:send_body_error(Reader, StreamId, content_length_too_large),
    Stream1 = Stream#stream{
        body = [],
        body_len = NewLen,
        end_stream_seen = EndStream,
        recv_window = RW - FlowLen,
        reader = undefined,
        body_error = content_length_too_large
    },
    State1 = replenish_conn_window(update_stream(State, StreamId, Stream1), FlowLen),
    frame_loop(ended_after_answer(State1, StreamId));
body_over_cap(StreamId, _Stream, _NewLen, _EndStream, FlowLen, State) ->
    reject_too_large(replenish_conn_window(State, FlowLen), StreamId).

%% DATA, or the trailers ending it, for a manual-mode stream, `Stream`
%% already holding it in `body`. A body that outruns its declared
%% `content-length`, or ends short of it, is malformed (RFC 9113 §8.1.1),
%% so the stream is reset. Otherwise the worker waiting for DATA gets it
%% now, or it waits for the worker's next demand; a stream whose response
%% already went out drops it instead, as nobody will read it (the worker's
%% exit resets the client's side, `finish_stream/2`).
-spec body_in(stream_id(), #stream{}, #loop{}) -> no_return().
body_in(
    StreamId, #stream{body_len = Len, end_stream_seen = Ended, declared = Declared} = Stream, State
) ->
    case roadrunner_http:body_length_fits(Declared, Len, Ended) of
        false ->
            _ = send_rst_stream(State, StreamId, protocol_error),
            frame_loop(reset_stream(State, StreamId, peer));
        true ->
            State1 =
                case Stream of
                    #stream{state = closed} ->
                        update_stream(State, StreamId, Stream#stream{body = []});
                    #stream{reader = Reader} when is_pid(Reader) ->
                        deliver(State, StreamId, Stream);
                    _ ->
                        State
                end,
            frame_loop(ended_after_answer(State1, StreamId))
    end.

%% Hand a manual-mode stream's received DATA to its waiting worker, `Fin`
%% marking the body's end, and give the stream its receive window back now
%% that the DATA has left the connection: what a stream holds for its
%% worker stays within one window, however slowly the worker reads.
-spec deliver(#loop{}, stream_id(), #stream{}) -> #loop{}.
deliver(
    State, StreamId, #stream{reader = Reader, body = Body, end_stream_seen = Ended} = Stream
) ->
    ok = roadrunner_conn:send_body(Reader, StreamId, Body, Ended),
    State1 = update_stream(State, StreamId, Stream#stream{body = [], reader = undefined}),
    case Ended of
        true -> State1;
        false -> refill_stream_window(State1, StreamId)
    end.

%% A worker asks with nothing to read yet and waits for the next DATA
%% (`body_in/3`). DATA carrying only padding (RFC 9113 §6.1) that came
%% before this read, or between two reads, took window and left nothing to
%% deliver, so no delivery gives it back (`deliver/3`): the read does, as a
%% delivery would once the window is below its refill threshold, or a
%% client whose padding took all of it could never send the DATA the worker
%% waits for. A window of 65535 or more, what every stream opens with,
%% still lets the client send that much, so a read before any DATA arrives
%% grants nothing, leaving any refill to the deliveries.
-spec reader_waits(#loop{}, stream_id(), #stream{}) -> #loop{}.
reader_waits(State, StreamId, #stream{recv_window = W} = Stream) when W < ?INITIAL_WINDOW ->
    refill_stream_window(update_stream(State, StreamId, Stream), StreamId);
reader_waits(State, StreamId, Stream) ->
    update_stream(State, StreamId, Stream).

%% A manual-mode stream whose response went out before its client finished
%% the body is closed both ways once it does, so it stops counting toward
%% `max_concurrent_streams` (`close_stream_send_side/2` does this when our
%% side ends last).
-spec ended_after_answer(#loop{}, stream_id()) -> #loop{}.
ended_after_answer(#loop{streams = Streams} = State, StreamId) ->
    case Streams of
        #{StreamId := #stream{end_stream_seen = true, state = closed}} ->
            uncount_stream(State, StreamId);
        _ ->
            State
    end.

%% A worker's body read timed out (`roadrunner_conn:stream_recv/2`) and
%% takes its demand back: DATA arriving later stays with the stream
%% instead of going to a worker no longer reading. The answer tells the
%% worker that whatever was handed to it before has arrived.
-spec withdraw_body_demand(#loop{}, pid(), stream_id()) -> #loop{}.
withdraw_body_demand(#loop{streams = Streams} = State, Worker, StreamId) ->
    _ = Worker ! {roadrunner_body_withdrawn, StreamId},
    case Streams of
        #{StreamId := #stream{reader = Worker} = Stream} ->
            State#loop{streams = Streams#{StreamId := Stream#stream{reader = undefined}}};
        #{} ->
            State
    end.

%% The worker of a manual-mode stream asks for the body's next DATA
%% (`roadrunner_conn:stream_body_reader/5`). The first ask sends a 100
%% Continue the client is holding its body back for. It gets what has
%% arrived, the body's end once it came, or, with nothing yet, the next
%% DATA as it arrives (`reader_waits/3`). A body over its cap fails the
%% read, and a stream that is gone, or whose response already went out,
%% ends it.
-spec handle_body_demand(#loop{}, pid(), stream_id()) -> #loop{}.
handle_body_demand(#loop{streams = Streams} = State, Worker, StreamId) ->
    case Streams of
        #{StreamId := #stream{manual = true, state = Side, body_error = undefined} = Stream} when
            Side =/= closed
        ->
            {Stream1, State1} =
                case Stream of
                    #stream{continue_owed = true} ->
                        {Stream#stream{continue_owed = false}, send_continue(State, StreamId)};
                    _ ->
                        {Stream, State}
                end,
            #stream{body = Body, end_stream_seen = Ended} = Stream1,
            case Ended orelse iolist_size(Body) > 0 of
                true -> deliver(State1, StreamId, Stream1#stream{reader = Worker});
                false -> reader_waits(State1, StreamId, Stream1#stream{reader = Worker})
            end;
        #{StreamId := #stream{manual = true, body_error = Reason}} when Reason =/= undefined ->
            ok = roadrunner_conn:send_body_error(Worker, StreamId, Reason),
            State;
        _ ->
            ok = roadrunner_conn:send_body_error(Worker, StreamId, closed),
            State
    end.

%% A worker about to stream its response while the 100 Continue is still
%% owed (`roadrunner_conn:continue_before_stream/1`): it goes out now, ahead
%% of the response HEADERS the worker sends next, and no later read sends
%% another. The worker waits for the answer either way.
-spec handle_continue(#loop{}, pid(), stream_id()) -> #loop{}.
handle_continue(#loop{streams = Streams} = State, Worker, StreamId) ->
    State1 =
        case Streams of
            #{
                StreamId := #stream{continue_owed = true, state = Side, body_error = undefined} =
                    Stream
            } when
                Side =/= closed
            ->
                update_stream(
                    send_continue(State, StreamId), StreamId, Stream#stream{continue_owed = false}
                );
            _ ->
                State
        end,
    _ = Worker ! {roadrunner_continued, StreamId},
    State1.

%% A worker about to send a complete response while the 100 Continue is
%% still owed (`roadrunner_conn:skip_continue/1`): a read after it sends
%% none, even while flow control still holds part of the response.
-spec skip_continue(#loop{}, stream_id()) -> #loop{}.
skip_continue(#loop{streams = Streams} = State, StreamId) ->
    case Streams of
        #{StreamId := #stream{continue_owed = true} = Stream} ->
            update_stream(State, StreamId, Stream#stream{continue_owed = false});
        _ ->
            State
    end.

-spec refill_conn_window(#loop{}) -> #loop{}.
refill_conn_window(State) ->
    case build_conn_refill(State) of
        {[], State1} ->
            State1;
        {Frame, State1} ->
            _ = send_frame(State1, Frame),
            State1
    end.

-spec refill_stream_window(#loop{}, stream_id()) -> #loop{}.
refill_stream_window(State, StreamId) ->
    case build_stream_refill(State, StreamId) of
        {[], State1} ->
            State1;
        {Frame, State1} ->
            _ = send_frame(State1, Frame),
            State1
    end.

%% The cap a DATA frame that takes the body to `NewLen` bytes is held to:
%% the stream's own `Cap` while the body fits in it, else its route's,
%% looked up only once a body outgrows the cap it has (the listener's, at
%% first) and kept on the stream from then on.
-spec stream_body_cap(non_neg_integer(), roadrunner_router:body_limit(), #stream{}, #loop{}) ->
    roadrunner_router:body_limit().
stream_body_cap(NewLen, Cap, _Stream, _State) when NewLen =< Cap ->
    Cap;
stream_body_cap(
    _NewLen,
    _Cap,
    #stream{headers = Headers},
    #loop{cfg = #h2_cfg{proto_opts = #proto_opts{dispatch = Dispatch}, max_content_length = MaxCL}}
) ->
    roadrunner_conn:route_body_cap(Dispatch, Headers, MaxCL).

%% Return `N` bytes of connection-level receive window to the peer after
%% discarding a DATA payload on a closed / reset stream (RFC 9113
%% §6.9.1: flow-controlled bytes count against the conn window
%% regardless of stream state). A zero-length payload consumed no
%% window, and a WINDOW_UPDATE with a 0 increment is itself a protocol
%% error, so skip it.
-spec replenish_conn_window(#loop{}, non_neg_integer()) -> #loop{}.
replenish_conn_window(State, 0) ->
    State;
replenish_conn_window(State, N) ->
    _ = send_frame(State, roadrunner_http2_frame:encode({window_update, 0, N})),
    State.

%% Refill the conn-level + stream-level recv windows whenever they
%% drop below the configured threshold. Both refills can fire on
%% the same `on_data` event (one DATA payload drains both windows
%% past the threshold simultaneously); when that happens, the two
%% WINDOW_UPDATE frames go out in a single `send/2` so they share
%% one trip through the ssl gen_statem (or `gen_tcp:send` for h2c)
%% instead of paying two.
-spec maybe_refill_recv_windows(#loop{}, stream_id()) -> #loop{}.
maybe_refill_recv_windows(State, StreamId) ->
    {ConnFrame, State1} = build_conn_refill(State),
    {StreamFrame, State2} = build_stream_refill(State1, StreamId),
    case {ConnFrame, StreamFrame} of
        {[], []} ->
            State2;
        {_, _} ->
            _ = send_frame(State2, [ConnFrame, StreamFrame]),
            State2
    end.

build_conn_refill(
    #loop{
        cfg = #h2_cfg{recv_window_peak = Peak, recv_window_threshold = Threshold},
        conn_recv_window = W
    } = State
) when W < Threshold, W < Peak ->
    %% Below the threshold and short of the peak: a peak under the RFC's
    %% opening 65535 (or a threshold set above the peak) leaves the window
    %% to drain down to the peak first, never shrinking it by a negative
    %% increment.
    Inc = Peak - W,
    {roadrunner_http2_frame:encode({window_update, 0, Inc}), State#loop{conn_recv_window = W + Inc}};
build_conn_refill(State) ->
    {[], State}.

build_stream_refill(
    #loop{
        cfg = #h2_cfg{stream_recv_window_peak = Peak, stream_recv_window_threshold = Threshold},
        streams = Streams
    } = State,
    StreamId
) ->
    #{StreamId := #stream{recv_window = W} = Stream} = Streams,
    if
        %% As for the connection window (`build_conn_refill/1`): a stream
        %% opens at the RFC's 65535, which may be above a small peak.
        W < Threshold, W < Peak ->
            Inc = Peak - W,
            {roadrunner_http2_frame:encode({window_update, StreamId, Inc}), State#loop{
                streams = Streams#{StreamId := Stream#stream{recv_window = W + Inc}}
            }};
        true ->
            {[], State}
    end.

%% =============================================================================
%% Stream dispatch — spawn a worker
%% =============================================================================

%% Dispatch a request whose body is complete (auto mode, or no body at
%% all): its worker gets the buffered body, once it agrees with any
%% declared `content-length`.
dispatch_stream(StreamId, #loop{streams = Streams} = State) ->
    #{
        StreamId := #stream{
            headers = Headers,
            body_len = BodyLen,
            body = BodyIolist
        } = Stream
    } = Streams,
    case
        roadrunner_http:body_length_fits(
            roadrunner_http:request_content_length(Headers), BodyLen, true
        )
    of
        true ->
            %% Pass the iolist body straight through to the worker's
            %% Req map. The body field is typed `iodata()`; handlers
            %% that need a flat binary call `iolist_to_binary/1`.
            Dispatched = Stream#stream{state = half_closed_remote, body = []},
            dispatch_request(StreamId, Dispatched, Headers, {body, BodyIolist}, State);
        false ->
            %% RFC 9113 §8.1.2.6: content-length / DATA-payload
            %% mismatch is a stream-error PROTOCOL_ERROR.
            frame_loop(remove_stream(reset_malformed(State, StreamId), StreamId))
    end.

%% Dispatch a manual-mode request whose body is still to come: its worker
%% starts now and reads the body through a reader
%% (`roadrunner_conn:stream_body_reader/5`), DATA reaching it as it asks
%% (`handle_body_demand/3`) within `request_timeout`. `ContinueOwed` is a
%% 100 Continue its first ask sends. A malformed `content-length` resets
%% the stream, as at END_STREAM in auto mode.
-spec dispatch_reading(stream_id(), boolean(), #loop{}) -> no_return().
dispatch_reading(StreamId, ContinueOwed, #loop{streams = Streams} = State) ->
    #{StreamId := #stream{headers = Headers} = Stream} = Streams,
    case roadrunner_http:request_content_length(Headers) of
        error ->
            frame_loop(remove_reset_stream(reset_malformed(State, StreamId), StreamId));
        Declared ->
            Reading = Stream#stream{
                manual = true,
                continue_owed = ContinueOwed,
                declared = Declared
            },
            dispatch_request(StreamId, Reading, Headers, reader, State)
    end.

%% Dispatch `Stream` (already in the state it is dispatched in), or queue
%% it while the streams already dispatched fill `max_concurrent_streams`
%% (`must_wait/1`): a stream the client opened before it acknowledged our
%% SETTINGS, over the limit, waits for its turn instead of running at once
%% (`run_queued/1`). Its body is `{body, _}` (buffered) or `reader`
%% (manual mode).
-spec dispatch_request(
    stream_id(), #stream{}, roadrunner_http:headers(), {body, iodata()} | reader, #loop{}
) ->
    no_return().
dispatch_request(StreamId, Stream, Headers, Body, State) ->
    case must_wait(State) of
        false ->
            frame_loop(start_request(StreamId, Stream, Headers, Body, State));
        true ->
            frame_loop(State#loop{
                streams = (State#loop.streams)#{
                    StreamId := Stream#stream{headers_at = headers_at(Stream)}
                },
                queued = queue:in({StreamId, Body}, State#loop.queued)
            })
    end.

%% Whether a stream ready to dispatch waits in `queued`: behind the ones
%% already there, or, before the client acknowledged our SETTINGS (the
%% only time it may have more streams open than `max_concurrent_streams`),
%% while the streams it has going fill the limit. Workers count until their
%% `DOWN`, reset ones included, as do requests parked for an in-flight
%% slot, which start a handler once granted, and responses whose handler
%% ended but whose DATA flow control still holds back (`has_room/1`).
-spec must_wait(#loop{}) -> boolean().
must_wait(#loop{cfg = #h2_cfg{max_concurrent_streams = Max}, stream_limit = Max, queued = Queued}) ->
    not queue:is_empty(Queued);
must_wait(#loop{queued = Queued} = State) ->
    not queue:is_empty(Queued) orelse not has_room(State).

%% Whether one more stream fits within `max_concurrent_streams`. A handler
%% that answers with a buffered body ends at once, and the conn keeps what
%% flow control holds back of that body for as long as the client grants
%% no window (`finish_stream/3`). Counting only running handlers would let
%% a client that never acknowledges our SETTINGS have its queued streams
%% answered one after another, the bodies of its whole pre-acknowledgement
%% allowance held at once instead of `max_concurrent_streams` of them.
-spec has_room(#loop{}) -> boolean().
has_room(#loop{
    cfg = #h2_cfg{max_concurrent_streams = Max},
    workers = Workers,
    awaiting_slot = Awaiting,
    streams = Streams
}) ->
    case Max - map_size(Workers) - map_size(Awaiting) of
        Room when Room > 0 -> held_below(maps:iterator(Streams), Room);
        _Full -> false
    end.

%% Whether fewer than `Room` streams hold back the body of a response whose
%% handler has ended: no worker, DATA still queued.
-spec held_below(maps:iterator(stream_id(), #stream{}), pos_integer()) -> boolean().
held_below(Iter, Room) ->
    case maps:next(Iter) of
        none ->
            true;
        {_StreamId, #stream{worker_ref = undefined, pending_sends = Pending}, Next} ->
            case queue:is_empty(Pending) of
                true -> held_below(Next, Room);
                false -> Room > 1 andalso held_below(Next, Room - 1)
            end;
        {_StreamId, _Stream, Next} ->
            held_below(Next, Room)
    end.

%% Dispatch the queued streams, oldest first, while they fit (`has_room/1`).
%% Called once a stream may be done: a worker's `DOWN`, a parked request
%% refused or withdrawn, a held response let out or reset (the frames read,
%% the stall timer, a handler's deadline). A stream dispatched here may be
%% refused (its rate, the in-flight ceiling), which may leave a draining
%% conn done.
-spec run_queued(#loop{}) -> #loop{}.
run_queued(#loop{queued = Queued} = State) ->
    case queue:is_empty(Queued) of
        true -> State;
        false -> maybe_exit_when_drained(dispatch_queued(State))
    end.

-spec dispatch_queued(#loop{}) -> #loop{}.
dispatch_queued(#loop{queued = Queued, streams = Streams} = State) ->
    %% Nothing more to dispatch with no room left, or none waiting.
    case has_room(State) andalso queue:out(Queued) of
        {{value, {StreamId, Body}}, Rest} ->
            #{StreamId := #stream{headers = Headers} = Stream} = Streams,
            dispatch_queued(
                start_request(StreamId, Stream, Headers, Body, State#loop{queued = Rest})
            );
        _ ->
            State
    end.

%% Admit the request of `Stream` (`admission/5`, unless its headers were
%% admitted before its body came): given a worker, parked for an in-flight
%% slot, or refused over the ceiling.
-spec start_request(
    stream_id(), #stream{}, roadrunner_http:headers(), {body, iodata()} | reader, #loop{}
) ->
    #loop{}.
start_request(
    StreamId,
    Stream,
    Headers,
    Body,
    #loop{
        cfg = #h2_cfg{
            max_concurrent_requests = MaxConcReq,
            inflight_counter = InflightCounter,
            slot_cell = SlotCell,
            overload = Overload
        },
        streams = Streams
    } = State
) ->
    case admission(StreamId, Stream, Headers, Body, State) of
        {ok, Req0, NewBuf} ->
            %% Counted once its request is built, as HTTP/1.1 counts one
            %% once its head parses: whatever answers it from here on.
            ok = count_request(State),
            Req = request_body(StreamId, Stream, Body, Req0, State),
            Kept =
                case Body of
                    {body, _} -> [];
                    reader -> roadrunner_conn:kept_headers(Headers)
                end,
            %% The new request-id buffer is stored by each branch's own final
            %% update (no separate copy of the ~50-word state first): the
            %% worker start does not read it. A request whose body was
            %% buffered may hold its slot already.
            case
                Stream#stream.slot orelse
                    roadrunner_conn:acquire_request_slot(
                        MaxConcReq, InflightCounter, SlotCell, Overload, StreamId
                    )
            of
                true ->
                    {WorkerPid, MonRef} = start_worker(State, StreamId, Req),
                    Stream1 = Stream#stream{
                        slot = false,
                        req = undefined,
                        headers = Kept,
                        worker_pid = WorkerPid,
                        worker_ref = MonRef
                    },
                    State#loop{
                        req_id_buffer = NewBuf,
                        streams = Streams#{StreamId := Stream1},
                        workers = (State#loop.workers)#{WorkerPid => StreamId}
                    };
                queued ->
                    %% Over the ceiling, but this listener parks rather than
                    %% sheds. Keep the assembled request and go back to the
                    %% frame loop; the grant arrives as a message.
                    Awaiting = State#loop.awaiting_slot,
                    Stream1 = Stream#stream{req = undefined, headers = Kept},
                    State#loop{
                        req_id_buffer = NewBuf,
                        streams = Streams#{StreamId := Stream1},
                        awaiting_slot = Awaiting#{StreamId => Req},
                        parked = watch_queue(State#loop.parked, Overload)
                    };
                Over ->
                    over_ceiling(State#loop{req_id_buffer = NewBuf}, StreamId, Over)
            end;
        {refused, State1} ->
            State1
    end.

%% Build the request of `Stream` and charge it to its client's rate, once:
%% at dispatch, or, for one whose body the conn buffers, at its headers
%% (`await_body/3`), its body then only put in place here. One that is
%% malformed, cannot be served, or is over its rate is answered and its
%% stream dropped. Comes with the request-id buffer left.
-spec admission(
    stream_id(), #stream{}, roadrunner_http:headers(), {body, iodata()} | reader, #loop{}
) ->
    {ok, roadrunner_req:request(), binary()} | {refused, #loop{}}.
admission(_StreamId, #stream{req = #{} = Req}, _Headers, Body, #loop{req_id_buffer = Buf}) ->
    {ok, Req#{body := buffered_body(Body)}, Buf};
admission(
    StreamId,
    Stream,
    Headers,
    Body,
    #loop{
        cfg = #h2_cfg{
            peer = Peer,
            conn_info = ConnInfo,
            scheme = Scheme,
            listener_name = ListenerName,
            real_ip = RealIp
        }
    } = State
) ->
    {RequestId, NewBuf} = roadrunner_conn:generate_request_id(State#loop.req_id_buffer),
    RequestContext = roadrunner_http:request_context(
        Peer, ConnInfo, Scheme, ListenerName, RequestId, headers_at(Stream)
    ),
    case roadrunner_http2_request:from_headers(Headers, buffered_body(Body), RequestContext) of
        {ok, Req0} ->
            Req1 = roadrunner_conn:with_client_ip(Req0, RealIp, Peer),
            Req = roadrunner_conn:with_logged_query(Req1, State#loop.cfg#h2_cfg.proto_opts),
            case rate_limit_refused(State, StreamId, Req) of
                ok ->
                    {ok, Req, NewBuf};
                {refused, State1} ->
                    %% Per-peer rate exceeded: 429 + RST(no_error) sent,
                    %% no worker spawned. 429 (not REFUSED_STREAM) so the
                    %% client backs off per Retry-After instead of
                    %% retrying the stream immediately. Or the listener's
                    %% bucket store is gone: REFUSED_STREAM sent.
                    ok = count_request(State),
                    {refused, remove_reset_stream(State1#loop{req_id_buffer = NewBuf}, StreamId)}
            end;
        {error, Reason} when Reason =:= not_implemented; Reason =:= unsupported_expectation ->
            %% A well-formed request roadrunner can't serve, answered as on
            %% HTTP/1.1, then the stream closed: 501 for a CONNECT (no
            %% tunnels), 417 for an expectation other than `100-continue`.
            Status = roadrunner_conn:parse_error_status(Reason),
            State1 = encode_and_send_headers(State, StreamId, Status, [], true),
            _ = send_rst_stream(State1, StreamId, no_error),
            {refused, remove_reset_stream(State1#loop{req_id_buffer = NewBuf}, StreamId)};
        {error, _Reason} ->
            State1 = reset_malformed(State, StreamId),
            {refused, remove_reset_stream(State1#loop{req_id_buffer = NewBuf}, StreamId)}
    end.

%% Reset the stream of a malformed request (RFC 9113 §8.1.1), which serves
%% nothing (`control_frame/1`): no handler runs for it, and its client's rate
%% limit does not see it. The caller drops the stream.
-spec reset_malformed(#loop{}, stream_id()) -> #loop{}.
reset_malformed(State0, StreamId) ->
    State = control_frame(State0),
    _ = send_rst_stream(State, StreamId, protocol_error),
    State.

%% When the request's header block was decoded: noted on a stream whose
%% body came after its headers, else now, as they were just decoded.
-spec headers_at(#stream{}) -> integer().
headers_at(#stream{headers_at = undefined}) -> erlang:monotonic_time(millisecond);
headers_at(#stream{headers_at = At}) -> At.

-spec buffered_body({body, iodata()} | reader) -> iodata().
buffered_body({body, Body}) -> Body;
buffered_body(reader) -> <<>>.

%% A manual-mode request reads its body through a reader instead of the
%% buffered `body`.
-spec request_body(
    stream_id(), #stream{}, {body, iodata()} | reader, roadrunner_req:request(), #loop{}
) ->
    roadrunner_req:request().
request_body(_StreamId, _Stream, {body, _Body}, Req, _State) ->
    Req;
request_body(
    StreamId,
    #stream{continue_owed = ContinueOwed},
    reader,
    Req,
    #loop{cfg = #h2_cfg{request_timeout = Timeout, max_content_length = MaxCL}}
) ->
    roadrunner_conn:with_body_reader(Req, StreamId, Timeout, MaxCL, ContinueOwed).

%% =============================================================================
%% Worker → conn message handlers
%% =============================================================================

%% What a worker sends is written together with what others sent that waits in the mailbox
%% behind it: a write costs a system call, and over TLS a call to `tls_sender` and a record,
%% however small it is. With one stream open nothing of another one can wait there.
%%
%% The frames gathered live in this call alone: they are written before anything else is
%% handled, waited for or sent, so no other frame passes them and no way out of the conn can
%% lose them. A client cannot stretch the wait either, as only writes are taken, up to
%% `?GATHER_BYTES` and `?GATHER_WRITES`.
%%
%% A write taken here passes the messages ahead of it, its own worker's too. The ones it
%% waited on were answered before it wrote, a body read still asked for finds the stream of a
%% whole response closed, and HEADERS whose client waits for a 100 Continue do not pass that
%% read (`write_apart/2`). Writes of one stream keep their order. More than one of them can
%% wait only if more than one process writes for it.
%%
%% `h2_send_response` is the worker's final message for its stream and it does not
%% wait for an ack, so nothing is sent back: a body that flow control
%% holds is queued with no one to wake (`finish_stream/2` keeps the
%% stream until it drains), and a response for a stream already reset
%% or closed is dropped, its worker being gone or about to be. The writer of anything else is
%% answered once it is written.
-spec handle_write(write(), #loop{}) -> #loop{}.
handle_write(Write, #loop{streams = Streams} = State) when map_size(Streams) < 2 ->
    case frames(Write, State) of
        {Frames, Size, Writer, State1} ->
            _ = send(State1, Frames, Size),
            ok = ack(Writer),
            State1;
        {nothing, State1} ->
            State1;
        apart ->
            write_apart(Write, State)
    end;
handle_write(Write, State) ->
    gather(Write, [], 0, 0, [], State).

%% `Writers` are those to answer once `Frames` are written, the last one first.
-spec gather(
    write(), iodata(), non_neg_integer(), non_neg_integer(), [writer()], #loop{}
) -> #loop{}.
gather(Write, Frames, Size, Count, Writers, State) ->
    case frames(Write, State) of
        {More, MoreSize, nobody, State1} ->
            gather_more([Frames | More], Size + MoreSize, Count + 1, Writers, State1);
        {More, MoreSize, Writer, State1} ->
            gather_more([Frames | More], Size + MoreSize, Count + 1, [Writer | Writers], State1);
        {nothing, State1} ->
            gather_more(Frames, Size, Count + 1, Writers, State1);
        apart ->
            write_apart(Write, write_gathered(Frames, Size, Writers, State))
    end.

%% A whole response over one DATA frame is left for its turn. A piece of that size is not, as
%% another process may have written behind it on the same stream.
-spec gather_more(iodata(), non_neg_integer(), pos_integer(), [writer()], #loop{}) -> #loop{}.
gather_more(Frames, Size, Count, Writers, State) when
    Size >= ?GATHER_BYTES; Count >= ?GATHER_WRITES
->
    write_gathered(Frames, Size, Writers, State);
gather_more(Frames, Size, Count, Writers, State) ->
    receive
        {h2_send_response, _, _, _, _, BodyLen, _} = Write when BodyLen =< ?MAX_FRAME_SIZE ->
            gather(Write, Frames, Size, Count, Writers, State);
        {h2_send_data, _, _, _, _, _, _} = Write ->
            gather(Write, Frames, Size, Count, Writers, State);
        {h2_send_headers, _, _, _, _, _, _} = Write ->
            gather(Write, Frames, Size, Count, Writers, State);
        {h2_send_trailers, _, _, _, _} = Write ->
            gather(Write, Frames, Size, Count, Writers, State)
    after 0 ->
        case others_answered(Writers, State#loop.answered) of
            true ->
                true = erlang:yield(),
                gather_more(Frames, Size, Count, Writers, State#loop{answered = nobody});
            false ->
                write_gathered(Frames, Size, Writers, State)
        end
    end.

%% Whether the last write answered others than `Writers`, who may be about to write again. The
%% conn lets them go first, once. Two workers that each send one piece after the other
%% would take turns without that: the one goes on while the conn writes for the other, and
%% every piece would have a write of its own.
-spec others_answered([writer()], nobody | stream_id() | {several, pos_integer()}) -> boolean().
others_answered([], _Answered) -> false;
others_answered(_Writers, nobody) -> false;
others_answered(Writers, {several, Count}) -> length(Writers) < Count;
others_answered(Writers, StreamId) -> not lists:keymember(StreamId, 3, Writers).

-spec write_gathered(iodata(), non_neg_integer(), [writer()], #loop{}) -> #loop{}.
write_gathered([], 0, [], State) ->
    State;
write_gathered(Frames, Size, Writers, State) ->
    _ = send(State, Frames, Size),
    answer(Writers, State).

%% In the order they wrote.
-spec answer([writer()], #loop{}) -> #loop{}.
answer([], State) ->
    State;
answer([{_From, _Ref, StreamId} = Writer], #loop{answered = Before} = State) ->
    ok = ack(Writer),
    case Before of
        StreamId -> State;
        _ -> State#loop{answered = StreamId}
    end;
answer(Writers, State) ->
    ok = lists:foreach(fun ack/1, lists:reverse(Writers)),
    State#loop{answered = {several, length(Writers)}}.

%% What a write becomes: its frames, their size and who is to be answered once they are
%% written; nothing, if it was answered or waits behind an earlier one of its stream; or
%% `apart`, if it is over one DATA frame or over the window, or its client waits for a 100
%% Continue.
-spec frames(write(), #loop{}) ->
    {iodata(), non_neg_integer(), writer() | nobody, #loop{}} | {nothing, #loop{}} | apart.
frames({h2_send_response, StreamId, Status, Headers, Body, BodyLen, Trailers}, State) ->
    case stream_open(State, StreamId) of
        not_open ->
            {nothing, State};
        Stream ->
            case fits(State, Stream, BodyLen) of
                true ->
                    {Frames, Size, State1} = response_frames(
                        State, Stream, StreamId, Status, Headers, Body, BodyLen, Trailers
                    ),
                    {Frames, Size, nobody, State1};
                false ->
                    apart
            end
    end;
frames({h2_send_data, From, Ref, StreamId, Data, Size, EndStream}, State) ->
    case stream_open(State, StreamId) of
        not_open ->
            _ = (From ! not_open_reset(Ref, StreamId)),
            {nothing, State};
        #stream{pending_sends = Pending} = Stream ->
            case queue:is_empty(Pending) of
                true ->
                    case fits(State, Stream, Size) of
                        true ->
                            {Frame, State1} = data_frame(
                                State, Stream, StreamId, Data, Size, EndStream
                            ),
                            {Frame, Size, {From, Ref, StreamId}, State1};
                        false ->
                            apart
                    end;
                false ->
                    {nothing, queue_behind(State, StreamId, Stream, From, Ref, Data, EndStream)}
            end
    end;
frames({h2_send_headers, From, Ref, StreamId, Status, Headers, EndStream}, State) ->
    case stream_open(State, StreamId) of
        not_open ->
            _ = (From ! not_open_reset(Ref, StreamId)),
            {nothing, State};
        #stream{continue_owed = true} ->
            apart;
        _ ->
            {Frame, State1} = headers_frame(State, StreamId, Status, Headers, EndStream),
            {Frame, iolist_size(Frame), {From, Ref, StreamId}, State1}
    end;
frames({h2_send_trailers, From, Ref, StreamId, Trailers}, State) ->
    case stream_open(State, StreamId) of
        not_open ->
            _ = (From ! not_open_reset(Ref, StreamId)),
            {nothing, State};
        #stream{pending_sends = Pending} = Stream ->
            case queue:is_empty(Pending) of
                true ->
                    {Frame, Enc} = trailers_frame(State#loop.hpack_enc, StreamId, Trailers),
                    State1 = close_stream_send_side(State#loop{hpack_enc = Enc}, StreamId),
                    {Frame, iolist_size(Frame), {From, Ref, StreamId}, State1};
                false ->
                    End = {trailers, Trailers},
                    {nothing, queue_behind(State, StreamId, Stream, From, Ref, <<>>, End)}
            end
    end.

%% DATA that fits one frame and the windows. It is empty only at the end of a response.
-spec data_frame(
    #loop{}, #stream{}, stream_id(), iodata(), non_neg_integer(), boolean()
) -> {iodata(), #loop{}}.
data_frame(State, _Stream, StreamId, _Data, 0, true) ->
    {
        roadrunner_http2_frame:encode({data, StreamId, 16#01, <<>>}),
        close_stream_send_side(State, StreamId)
    };
data_frame(State, Stream, StreamId, Data, Size, false) ->
    {
        roadrunner_http2_frame:encode({data, StreamId, 0, Data}),
        consume_send_window(State, StreamId, Stream, Size)
    };
data_frame(State, Stream, StreamId, Data, Size, true) ->
    {
        roadrunner_http2_frame:encode({data, StreamId, 16#01, Data}),
        close_stream_send_side(consume_send_window(State, StreamId, Stream, Size), StreamId)
    }.

%% A write that takes more than one DATA frame, or that the window holds back: a response in
%% parts (`send_response_parts/7`), or what fits of the data now and the rest later.
%%
%% Or HEADERS whose client waits for a 100 Continue. The worker may have asked for the body
%% without waiting for it, and that read may still wait here. It is handled first, which sends
%% the 100: an interim response goes before the final one, never after (RFC 9110 §15.2).
-spec write_apart(write(), #loop{}) -> #loop{}.
write_apart({h2_send_response, StreamId, Status, Headers, Body, BodyLen, Trailers}, State) ->
    send_response_parts(State, StreamId, Status, Headers, Body, BodyLen, Trailers);
write_apart({h2_send_data, From, Ref, StreamId, Data, Size, EndStream}, State) ->
    #loop{streams = #{StreamId := Stream}} = State,
    try_send_data(State, Stream, StreamId, From, Ref, Data, Size, EndStream);
write_apart({h2_send_headers, From, Ref, StreamId, Status, Headers, EndStream}, State) ->
    State1 =
        receive
            {roadrunner_body_demand, Worker, StreamId} ->
                handle_body_demand(State, Worker, StreamId)
        after 0 -> State
        end,
    State2 =
        case Status of
            _ when Status < 200 -> State1;
            _ -> skip_continue(State1, StreamId)
        end,
    State3 = encode_and_send_headers(State2, StreamId, Status, Headers, EndStream),
    ok = ack({From, Ref, StreamId}),
    State3.

%% Whether the body goes out whole in one DATA frame now; an empty one has
%% none. The window is only looked up for a body that fits a frame.
-spec fits(#loop{}, #stream{}, non_neg_integer()) -> boolean().
fits(_State, _Stream, 0) ->
    true;
fits(State, Stream, BodyLen) ->
    BodyLen =< ?MAX_FRAME_SIZE andalso window_budget(State, Stream) >= BodyLen.

%% Body too big for one frame OR window too narrow: emit HEADERS now, hand
%% the body to `try_send_data` which fragments / queues it, with the trailers
%% that go out behind the last of it. The stream may
%% stay open for as long as the client grants no window, so a 100 Continue
%% still owed ends here: a body read must not send one after these HEADERS.
-spec send_response_parts(
    #loop{},
    stream_id(),
    roadrunner_http:status(),
    roadrunner_http:headers(),
    iodata(),
    pos_integer(),
    roadrunner_http:headers()
) -> #loop{}.
send_response_parts(State, StreamId, Status, Headers, Body, BodyLen, Trailers) ->
    State1 = encode_and_send_headers(State, StreamId, Status, Headers, false),
    #{StreamId := Stream} = State1#loop.streams,
    End =
        case Trailers of
            [] -> true;
            _ -> {trailers, Trailers}
        end,
    try_send_data(
        State1,
        Stream#stream{continue_owed = false},
        StreamId,
        undefined,
        undefined,
        Body,
        BodyLen,
        End
    ).

%% Another process of the handler wrote before, and what it wrote still waits:
%% it goes first, though a SETTINGS may have made room meanwhile
%% (`flush_after_settings/1`). The stream waits for what it waited for.
-spec queue_behind(
    #loop{},
    stream_id(),
    #stream{},
    pid() | undefined,
    reference() | undefined,
    iodata(),
    data_end()
) -> #loop{}.
queue_behind(State, StreamId, #stream{pending_sends = Pending} = Stream, From, Ref, Data, End) ->
    Entry = {data, Ref, From, iolist_to_binary(Data), End},
    update_stream(State, StreamId, Stream#stream{pending_sends = queue:in(Entry, Pending)}).

handle_worker_down(#loop{workers = Workers} = State, MonRef, Pid, Reason) ->
    case Workers of
        #{Pid := StreamId} ->
            %% Release the in-flight slot exactly once, tied to removing the
            %% worker so it is accounted for by its `DOWN` here or by the
            %% conn's clean exit, never both.
            ok = roadrunner_conn:release_request_slot(
                State#loop.cfg#h2_cfg.max_concurrent_requests,
                State#loop.cfg#h2_cfg.inflight_counter,
                State#loop.cfg#h2_cfg.slot_cell,
                State#loop.cfg#h2_cfg.overload
            ),
            Workers1 = maps:remove(Pid, Workers),
            case State#loop.streams of
                #{StreamId := #stream{worker_ref = MonRef}} ->
                    worker_ended(State, StreamId, Workers1, Reason);
                #{} ->
                    %% Its stream was reset while it ran (`drop_reset_stream/3`),
                    %% gone or left as a placeholder for a header block
                    %% still arriving (`forget_stream/3`): nothing is left
                    %% to answer, and the stream it held toward
                    %% `max_concurrent_streams` is free.
                    reset_worker_ended(
                        State#loop{
                            workers = Workers1,
                            idle_deadline = idle_deadline(State#loop.streams, Workers1, State)
                        },
                        MonRef
                    )
            end;
        #{} ->
            State
    end.

%% A worker whose stream was reset ended. If the stream counted toward
%% `max_concurrent_streams` when it was reset, the worker held its place
%% until now (`reset_workers`): give it back.
-spec reset_worker_ended(#loop{}, reference()) -> #loop{}.
reset_worker_ended(#loop{reset_workers = Reset} = State, MonRef) ->
    case Reset of
        #{MonRef := _} ->
            State#loop{reset_workers = maps:remove(MonRef, Reset), reset_refusals = 0};
        #{} ->
            State
    end.

%% The stream of a worker that exited, by how it exited.
-spec worker_ended(#loop{}, stream_id(), #{reference() => stream_id()}, term()) -> #loop{}.
worker_ended(State, StreamId, Workers, normal) ->
    finish_stream(State, StreamId, Workers);
worker_ended(State, StreamId, Workers, roadrunner_listener_gone) ->
    %% The worker found the listener's routes gone before it ran anything
    %% (`roadrunner_stream_worker:run/7`).
    refuse_gone(abort_stream(State#loop{workers = Workers}, StreamId, refused_stream));
worker_ended(State, StreamId, Workers, stream_reset) ->
    %% The worker wrote to a stream whose response had already ended (a
    %% stream fun sending after its `fin`): `stream_open/2` told it the
    %% stream was reset, so it stopped. The response on the wire is
    %% complete, so the stream ends as for a normal exit, never with an
    %% RST_STREAM after its END_STREAM (RFC 9113 §5.1: no frames on a
    %% closed stream).
    finish_stream(State, StreamId, Workers);
worker_ended(#loop{streams = Streams} = State, StreamId, Workers, _Reason) ->
    case Streams of
        #{StreamId := #stream{state = closed}} ->
            %% It ended abnormally after its response was complete
            %% (killed, or taken down by a linked process): the stream
            %% ends as for a normal exit, with no RST_STREAM on a stream
            %% closed both ways (RFC 9113 §5.1).
            worker_ended(State, StreamId, Workers, normal);
        #{} ->
            abort_stream(State#loop{workers = Workers}, StreamId, internal_error)
    end.

%% A worker exited normally. Its response is complete once our END_STREAM
%% is on the wire (the send side is `closed`, see
%% `close_stream_send_side/2`), or when flow control still holds part of a
%% buffered body, which the worker hands over without waiting
%% (`handle_write/2`): then the stream stays, its worker fields
%% cleared, until a window update drains the queue and `retire_drained/2`
%% drops it. Anything else is a response the worker left unfinished
%% without crashing (a stream fun or loop handler calling `exit(normal)`,
%% a loop worker stopped by `sys:terminate/2`), so the stream is reset
%% with INTERNAL_ERROR, as for a crash, instead of left open with the
%% client waiting for an end that never comes. A stream reset while its
%% worker ran is gone by then, and `handle_worker_down/4` only gives the
%% slot back. In manual body mode the response
%% can end before the client's body does (a handler answering without
%% reading it all); RFC 9113 §8.1 lets the server then ask the client to
%% stop sending with RST_STREAM(NO_ERROR).
%%
%% `Workers` is the worker map without this worker's monitor; the common
%% end (closed both ways, nothing queued) stores it in the same update
%% that drops the stream.
-spec finish_stream(#loop{}, stream_id(), #{reference() => stream_id()}) -> #loop{}.
finish_stream(#loop{streams = Streams} = State, StreamId, Workers) ->
    #{StreamId := #stream{pending_sends = Pending} = Stream} = Streams,
    case {queue:is_empty(Pending), Stream} of
        {true, #stream{state = closed, end_stream_seen = true}} ->
            remove_stream(State, StreamId, Workers);
        {true, #stream{state = closed}} ->
            _ = send_rst_stream(State, StreamId, no_error),
            remove_stream(remember_reset(State, StreamId), StreamId, Workers);
        {true, _} ->
            abort_stream(State#loop{workers = Workers}, StreamId, internal_error);
        {false, _} ->
            update_stream(State#loop{workers = Workers}, StreamId, Stream#stream{
                worker_pid = undefined, worker_ref = undefined
            })
    end.

%% Look up a stream that has not yet been reset / closed. Returns
%% `not_open` for streams the conn has already torn down (peer
%% RST_STREAM, write of END_STREAM completed, etc.) — workers
%% asking to write to those should be told to abort.
%% Returns the `#stream{}` record directly on hit, or the atom
%% `not_open` if the stream is gone or its send side is already
%% closed. The two return shapes are disjoint (record vs. atom) so
%% callers can pattern-match without an `{ok, _}` wrapper.
stream_open(#loop{streams = Streams}, StreamId) ->
    case Streams of
        #{StreamId := #stream{state = closed}} -> not_open;
        #{StreamId := Stream} -> Stream;
        #{} -> not_open
    end.

%% The answer to a write on a stream no longer open. Its reset, if it was
%% one, was told to the worker as it happened (`drop_reset_stream/3`), with
%% why, ahead of this answer: the stream is forgotten now, so this one says
%% `peer`.
-spec not_open_reset(reference(), stream_id()) ->
    {h2_send_reset, reference(), stream_id(), peer}.
not_open_reset(Ref, StreamId) ->
    {h2_send_reset, Ref, StreamId, peer}.

%% The response field section as sent, built by the function the worker
%% sizes it with against the client's SETTINGS_MAX_HEADER_LIST_SIZE, so the
%% two agree (`roadrunner_http2_stream_worker:field_section/3`).
-spec response_fields(#loop{}, roadrunner_http:status(), roadrunner_http:headers()) ->
    roadrunner_http:headers().
response_fields(#loop{cfg = #h2_cfg{alt_svc = AltSvc}}, Status, Headers) ->
    roadrunner_http2_stream_worker:field_section(Status, Headers, AltSvc).

%% Encode + write a HEADERS frame (always fits without flow control;
%% the wire just takes it).
encode_and_send_headers(State, StreamId, Status, Headers, EndStream) ->
    {Frame, State1} = headers_frame(State, StreamId, Status, Headers, EndStream),
    _ = send_frame(State1, Frame),
    State1.

-spec headers_frame(
    #loop{}, stream_id(), roadrunner_http:status(), roadrunner_http:headers(), boolean()
) -> {iodata(), #loop{}}.
headers_frame(#loop{hpack_enc = Enc} = State, StreamId, Status, Headers, EndStream) ->
    %% Handler-supplied header names MUST already be lowercase per RFC 9113
    %% §8.1.2 (see `roadrunner_handler:response/0`), and the worker already
    %% answered 500 for any CR/LF/NUL (`roadrunner_stream_worker`), so a
    %% handler bug cannot crash this process, which every stream shares.
    {HpackBlock, Enc1} = roadrunner_http2_hpack:encode(
        response_fields(State, Status, Headers), Enc
    ),
    %% `frame:encode` accepts iodata for the header block — skip
    %% the upfront flatten; ssl:send walks the iolist anyway.
    Flags =
        if
            EndStream -> 16#04 bor 16#01;
            true -> 16#04
        end,
    Frame = roadrunner_http2_frame:encode_field_block(StreamId, Flags, HpackBlock),
    case EndStream of
        true ->
            #loop{streams = #{StreamId := Stream} = Streams, live_streams = Live0} = State,
            {Closed, Live} = close_send(Stream, Live0),
            {Frame, State#loop{
                hpack_enc = Enc1,
                streams = Streams#{StreamId := Closed},
                live_streams = Live,
                ping_clock = undefined,
                control_frames = control_credit(State#loop.control_frames, 1)
            }};
        false ->
            {Frame, State#loop{
                hpack_enc = Enc1,
                ping_clock = undefined,
                control_frames = control_credit(State#loop.control_frames, 1)
            }}
    end.

%% A whole response, its size and the state after it: HEADERS, DATA unless the
%% body is empty, and the trailers of one that has them, which comes with a
%% body; the last frame with END_STREAM. Body is iodata; the frame
%% encoder accepts it and the transport `writev()`s the assembled iolist so
%% no flatten happens here. Caller has already verified that the body fits
%% (`fits/3`), and writes the frames before it handles anything else. DATA
%% that carries bytes shows the client reading, so it starts the wait of
%% the streams held by the connection window over (`conn_stalled_at`).
%% Consumes the window by `BodyLen` and marks the stream's send side
%% closed.
-spec response_frames(
    #loop{},
    #stream{},
    stream_id(),
    roadrunner_http:status(),
    roadrunner_http:headers(),
    iodata(),
    non_neg_integer(),
    roadrunner_http:headers()
) -> {iodata(), pos_integer(), #loop{}}.
response_frames(State, Stream, StreamId, Status, Headers, _Body, 0, []) ->
    %% Empty body: a single HEADERS frame with END_STREAM, same wire shape
    %% as `headers_frame/5` gives for one without a body.
    {HpackBlock, Enc1} = roadrunner_http2_hpack:encode(
        response_fields(State, Status, Headers), State#loop.hpack_enc
    ),
    #loop{streams = Streams, live_streams = Live0} = State,
    {Closed, Live} = close_send(Stream, Live0),
    HFrame = roadrunner_http2_frame:encode_field_block(StreamId, 16#04 bor 16#01, HpackBlock),
    {HFrame, iolist_size(HFrame), State#loop{
        hpack_enc = Enc1,
        streams = Streams#{StreamId := Closed},
        live_streams = Live,
        ping_clock = undefined,
        control_frames = control_credit(State#loop.control_frames, 1)
    }};
response_frames(
    #loop{hpack_enc = Enc, streams = Streams} = State,
    Stream,
    StreamId,
    Status,
    Headers,
    Body,
    BodyLen,
    Trailers
) ->
    %% Names already lowercase per `roadrunner_handler:response/0` contract,
    %% CR/LF/NUL already answered with 500 by the worker.
    {HpackBlock, Enc1} = roadrunner_http2_hpack:encode(
        response_fields(State, Status, Headers), Enc
    ),
    HFrame = roadrunner_http2_frame:encode_field_block(StreamId, 16#04, HpackBlock),
    {Rest, RestSize, Count, Enc2} = body_frames(Enc1, StreamId, Body, BodyLen, Trailers),
    %% The encoder, both send windows and the closed send side land in one
    %% state update (and one stream update): this runs once per buffered
    %% response, and each `#loop{}` copy is ~50 words.
    #loop{conn_send_window = ConnW, live_streams = Live0} = State,
    #stream{send_window = SW} = Stream,
    {Closed, Live} = close_send(Stream, Live0, SW - BodyLen),
    {[HFrame | Rest], iolist_size(HFrame) + RestSize, State#loop{
        hpack_enc = Enc2,
        conn_send_window = ConnW - BodyLen,
        conn_stalled_at = undefined,
        streams = Streams#{StreamId := Closed},
        live_streams = Live,
        ping_clock = undefined,
        control_frames = control_credit(State#loop.control_frames, Count)
    }}.

%% The frames of a response's body and of the trailers behind it, if any:
%% their size, how many they are, and the encoder after them.
-spec body_frames(
    roadrunner_http2_hpack:context(),
    stream_id(),
    iodata(),
    pos_integer(),
    roadrunner_http:headers()
) -> {iodata(), pos_integer(), 2..3, roadrunner_http2_hpack:context()}.
body_frames(Enc, StreamId, Body, BodyLen, []) ->
    {roadrunner_http2_frame:encode({data, StreamId, 16#01, Body}), BodyLen, 2, Enc};
body_frames(Enc, StreamId, Body, BodyLen, Trailers) ->
    {TFrame, Enc1} = trailers_frame(Enc, StreamId, Trailers),
    DFrame = roadrunner_http2_frame:encode({data, StreamId, 0, Body}),
    {[DFrame, TFrame], BodyLen + iolist_size(TFrame), 3, Enc1}.

%% Trailer names already lowercase per `roadrunner_handler:response/0`; the
%% worker already checked them for CR/LF/NUL and stripped the
%% connection-specific fields.
-spec trailers_frame(roadrunner_http2_hpack:context(), stream_id(), roadrunner_http:headers()) ->
    {iodata(), roadrunner_http2_hpack:context()}.
trailers_frame(Enc, StreamId, Trailers) ->
    {HpackBlock, Enc1} = roadrunner_http2_hpack:encode(Trailers, Enc),
    {
        roadrunner_http2_frame:encode_field_block(StreamId, 16#04 bor 16#01, HpackBlock),
        Enc1
    }.

encode_and_send_trailers(#loop{hpack_enc = Enc} = State, StreamId, Trailers) ->
    {Frame, Enc1} = trailers_frame(Enc, StreamId, Trailers),
    _ = send_frame(State, Frame),
    State1 = State#loop{hpack_enc = Enc1},
    close_stream_send_side(State1, StreamId).

%% Mark the send side closed. Future worker writes on this stream
%% get `{h2_send_reset, Ref, _, _}` so they unwind cleanly. Every path that
%% puts the response's final END_STREAM on the wire funnels through
%% here, so this is also where the stream stops counting toward the
%% advertised concurrency limit: with the peer's END_STREAM already
%% seen, the stream is closed on both sides (RFC 9113 §5.1.2), and a
%% compliant client may open a replacement the instant it reads our
%% END_STREAM — before the worker's DOWN retires the map entry. If the
%% peer is still sending (no END_STREAM yet), the stream is
%% half-closed(local), keeps counting, and is uncounted on teardown.
close_stream_send_side(#loop{streams = Streams, live_streams = Live0} = State, StreamId) ->
    #{StreamId := Stream} = Streams,
    {Closed, Live} = close_send(Stream, Live0),
    %% The frame that ended the stream (trailers, or an empty DATA) went
    %% out: the client's next PING is free (`ping_strike/1`), and it takes
    %% `?CONTROL_CREDIT` off the count of frames that serve nothing.
    State#loop{
        streams = Streams#{StreamId := Closed},
        live_streams = Live,
        ping_clock = undefined,
        control_frames = control_credit(State#loop.control_frames, 1)
    }.

%% A stream entry with its send side closed, and the live-stream count
%% after it: a stream the peer already ended is closed both ways and
%% stops counting. `close_send/3` also sets the stream's send window, so
%% a response that spends it pays one stream update, not two.
-spec close_send(#stream{}, non_neg_integer()) -> {#stream{}, non_neg_integer()}.
close_send(#stream{end_stream_seen = true, counted = true} = Stream, Live) ->
    {Stream#stream{state = closed, counted = false}, Live - 1};
close_send(Stream, Live) ->
    {Stream#stream{state = closed}, Live}.

-spec close_send(#stream{}, non_neg_integer(), integer()) -> {#stream{}, non_neg_integer()}.
close_send(#stream{end_stream_seen = true, counted = true} = Stream, Live, SendWindow) ->
    {Stream#stream{state = closed, counted = false, send_window = SendWindow}, Live - 1};
close_send(Stream, Live, SendWindow) ->
    {Stream#stream{state = closed, send_window = SendWindow}, Live}.

%% =============================================================================
%% DATA send + flow control
%% =============================================================================

%% Try to send `Data` as DATA frame(s). If both windows allow, send
%% everything and ack. If a partial chunk fits, send what we can
%% and queue the rest. If nothing fits, queue the whole thing.
%%
%% `Size` is `iolist_size(Data)`: taken by the worker for a fresh send,
%% recomputed for a queued remainder (`drain_pending/3`).
%%
%% `Data` is iodata. The single-frame branch in `send_data_chunks`
%% passes it straight to the frame encoder (which accepts iodata)
%% and the transport `writev()`s it, so the common streaming case
%% never materialises to a flat binary.
%%
%% Empty `Data` always means `EndStream = true` because workers
%% short-circuit empty `nofin` sends — the empty-body case here
%% doesn't consume any window bytes, so it bypasses the window
%% check entirely.
try_send_data(State, Stream, StreamId, From, Ref, Data, Size, EndStream) ->
    case Size of
        0 when EndStream ->
            %% Final empty DATA frame closes the stream.
            Frame = roadrunner_http2_frame:encode({data, StreamId, 16#01, <<>>}),
            _ = send_frame(State, Frame),
            ok = ack(From, Ref),
            close_stream_send_side(State, StreamId);
        0 ->
            %% Trailers that waited behind another write.
            ok = ack(From, Ref),
            data_sent(State, StreamId, EndStream);
        Total ->
            %% `send_data_chunks/8` owns the window check: it queues the
            %% whole send when the window is closed (its `0 ->` clause).
            send_data_chunks(State, Stream, StreamId, From, Ref, Data, Total, EndStream)
    end.

send_data_chunks(State, Stream, StreamId, From, Ref, Data, Total, EndStream) ->
    Available = window_budget(State, Stream),
    case min(Total, Available) of
        0 ->
            %% Window closed mid-body — queue the remainder.
            hold_back(State, StreamId, Stream, {data, Ref, From, Data, EndStream});
        Total when Total =< ?MAX_FRAME_SIZE ->
            %% Whole body fits the window in a single DATA frame: ship
            %% iodata straight through. The frame encoder accepts iodata
            %% and the transport's writev() avoids the flatten.
            Flags =
                if
                    EndStream -> 16#01;
                    true -> 0
                end,
            Frame = roadrunner_http2_frame:encode({data, StreamId, Flags, Data}),
            _ = send(State, Frame, Total),
            State1 = consume_send_window(State, StreamId, Stream, Total),
            ok = ack(From, Ref),
            data_sent(State1, StreamId, EndStream);
        Sendable ->
            %% Multiple DATA frames: the body is larger than
            %% ?MAX_FRAME_SIZE and/or the window only covers `Sendable`
            %% of `Total`. Encode every frame that fits and emit them in
            %% ONE transport send (one writev) rather than one ssl:send
            %% per frame — the wire bytes are byte-for-byte identical,
            %% only the syscall + tls_sender round-trip count drops.
            %% Materialise once so the slices are sub-binaries.
            Bin = iolist_to_binary(Data),
            <<ToSend:Sendable/binary, Rest/binary>> = Bin,
            Full = Sendable =:= Total,
            Frames = data_frames(StreamId, ToSend, EndStream =:= true andalso Full),
            _ = send(State, Frames, Sendable),
            State1 = consume_send_window(State, StreamId, Stream, Sendable),
            case Full of
                true ->
                    ok = ack(From, Ref),
                    data_sent(State1, StreamId, EndStream);
                false ->
                    %% Window exhausted mid-body: queue the unsent
                    %% remainder and defer the ack until a WINDOW_UPDATE
                    %% drains it (unchanged back-pressure contract).
                    #{StreamId := Stream1} = State1#loop.streams,
                    hold_back(State1, StreamId, Stream1, {data, Ref, From, Rest, EndStream})
            end
    end.

%% The last of a write's DATA went out: end the stream, with trailers of its
%% own when the response has them, unless more of the body is to come.
-spec data_sent(#loop{}, stream_id(), data_end()) -> #loop{}.
data_sent(State, _StreamId, false) -> State;
data_sent(State, StreamId, true) -> close_stream_send_side(State, StreamId);
data_sent(State, StreamId, {trailers, T}) -> encode_and_send_trailers(State, StreamId, T).

%% Encode `Bin` into consecutive DATA frames, each at most
%% ?MAX_FRAME_SIZE. END_STREAM is set on the last frame only when
%% `Fin` is true; intermediate frames carry no flags. Cons on the way
%% out (no reverse). The caller emits the whole list in one send.
-spec data_frames(pos_integer(), binary(), boolean()) -> iodata().
data_frames(StreamId, Bin, Fin) when byte_size(Bin) =< ?MAX_FRAME_SIZE ->
    Flags =
        if
            Fin -> 16#01;
            true -> 0
        end,
    [roadrunner_http2_frame:encode({data, StreamId, Flags, Bin})];
data_frames(StreamId, Bin, Fin) ->
    <<Chunk:?MAX_FRAME_SIZE/binary, Rest/binary>> = Bin,
    [
        roadrunner_http2_frame:encode({data, StreamId, 0, Chunk})
        | data_frames(StreamId, Rest, Fin)
    ].

window_budget(#loop{conn_send_window = ConnW}, #stream{send_window = StreamW}) ->
    max(0, min(ConnW, StreamW)).

%% DATA went out, `N` bytes in frames of up to `?MAX_FRAME_SIZE`: spend the
%% windows, make the client's next PING free (`ping_strike/1`) and take
%% `?CONTROL_CREDIT` per frame off the count of frames that serve nothing
%% (`control_credit/2`), as HEADERS do.
consume_send_window(
    #loop{conn_send_window = ConnW, streams = Streams, control_frames = Count} = State,
    StreamId,
    Stream,
    N
) ->
    #stream{send_window = SW} = Stream,
    Stream1 = Stream#stream{send_window = SW - N, stalled = undefined},
    State#loop{
        conn_send_window = ConnW - N,
        conn_stalled_at = undefined,
        streams = Streams#{StreamId := Stream1},
        ping_clock = undefined,
        control_frames = data_credit(Count, N)
    }.

%% Queue the DATA flow control holds back, as one binary: a handler's
%% iolist (a JSON encoding, say) can take many times its byte size on the
%% heap, and it may wait here for as long as the client grants no window.
%% A stream whose own window is closed waits on its own clock, kept while
%% it sends nothing; one held by the connection window waits on the
%% connection's, kept while no DATA goes out on the connection. One that
%% goes from the second to the first keeps the connection's time, so a
%% client cannot start the wait over by moving the window it waits on.
%% Either way the stall timer is armed if it is not already.
-spec hold_back(
    #loop{},
    stream_id(),
    #stream{},
    {data, reference() | undefined, pid() | undefined, iodata(), data_end()}
) ->
    #loop{}.
hold_back(
    #loop{conn_stalled_at = ConnStalledAt, conn_held = ConnHeld} = State,
    StreamId,
    #stream{pending_sends = Pending, send_window = SW, stalled = Stalled} = Stream,
    {data, Ref, From, Data, EndStream}
) ->
    Entry = {data, Ref, From, iolist_to_binary(Data), EndStream},
    case SW > 0 of
        true ->
            Held = Stream#stream{pending_sends = queue:in(Entry, Pending), stalled = conn},
            arm_stall_timer(
                update_stream(
                    State#loop{
                        conn_stalled_at = stalled_since(ConnStalledAt),
                        conn_held = roadrunner_turns:add(StreamId, ConnHeld)
                    },
                    StreamId,
                    Held
                )
            );
        false ->
            Held = Stream#stream{
                pending_sends = queue:in(Entry, Pending),
                stalled = stream_stall(Stalled, ConnStalledAt)
            },
            arm_stall_timer(update_stream(State, StreamId, Held))
    end.

-spec stalled_since(integer() | undefined) -> integer().
stalled_since(undefined) -> erlang:monotonic_time(millisecond);
stalled_since(StalledAt) -> StalledAt.

%% A stream whose own window is closed keeps the time it started waiting
%% on it, and takes the connection's when that window held it before; else
%% it starts now.
-spec stream_stall(undefined | conn | {stream, integer()}, integer() | undefined) ->
    {stream, integer()}.
stream_stall({stream, _Since} = Stalled, _ConnStalledAt) -> Stalled;
stream_stall(conn, ConnStalledAt) -> {stream, stalled_since(ConnStalledAt)};
stream_stall(undefined, _ConnStalledAt) -> {stream, erlang:monotonic_time(millisecond)}.

%% One timer for the conn, armed as a stream starts to hold DATA back
%% unless one is already: it checks every stream when it fires
%% (`reset_stalled/1`), and is armed again for the next to run out.
-spec arm_stall_timer(#loop{}) -> #loop{}.
arm_stall_timer(
    #loop{cfg = #h2_cfg{send_stall_timeout = Timeout}, stall_timer = undefined} = State
) when
    is_integer(Timeout)
->
    State#loop{stall_timer = erlang:start_timer(Timeout, self(), {?MODULE, send_stall})};
arm_stall_timer(State) ->
    State.

%% The stall timer fired: reset with CANCEL (`cancel_stream/3`) every
%% stream that has held DATA back for the whole `send_stall_timeout`, so a
%% client that grants no window cannot keep responses waiting in the
%% server: one waiting on its own window with nothing sent on it, one
%% waiting on the connection window with no DATA sent on the connection.
%% Its worker, if one still waits to send, is told the stream was reset,
%% and keeps its in-flight slot until it exits. The timer is armed again
%% for the first of the other streams still waiting.
-spec reset_stalled(#loop{}) -> #loop{}.
reset_stalled(
    #loop{
        cfg = #h2_cfg{send_stall_timeout = Timeout},
        streams = Streams,
        conn_stalled_at = ConnStalledAt
    } =
        State
) ->
    Now = erlang:monotonic_time(millisecond),
    {Expired, Next} = maps:fold(
        fun
            (StreamId, #stream{stalled = {stream, Since}}, Acc) ->
                time_left(StreamId, Since + Timeout - Now, Acc);
            (StreamId, #stream{stalled = conn}, Acc) when is_integer(ConnStalledAt) ->
                time_left(StreamId, ConnStalledAt + Timeout - Now, Acc);
            (_StreamId, _Stream, Acc) ->
                Acc
        end,
        {[], infinity},
        Streams
    ),
    State1 = lists:foldl(
        fun(StreamId, Acc) -> cancel_stream(Acc, StreamId, send_stall) end, State, Expired
    ),
    case Next of
        infinity -> State1;
        Left -> State1#loop{stall_timer = erlang:start_timer(Left, self(), {?MODULE, send_stall})}
    end.

%% A stream with `Left` ms of its timeout to go: expired at 0.
-spec time_left(stream_id(), integer(), {[stream_id()], integer() | infinity}) ->
    {[stream_id()], integer() | infinity}.
time_left(StreamId, Left, {Ids, Min}) when Left =< 0 -> {[StreamId | Ids], Min};
time_left(_StreamId, Left, {Ids, Min}) -> {Ids, min(Left, Min)}.

%% Wake the worker blocked on a send once its data is on the wire. A
%% buffered response's body has no worker waiting (`handle_write/2`).
-spec ack(pid() | undefined, reference() | undefined) -> ok.
ack(undefined, _Ref) ->
    ok;
ack(From, Ref) ->
    _ = (From ! {h2_send_ack, Ref}),
    ok.

-spec ack(writer() | nobody) -> ok.
ack(nobody) -> ok;
ack({From, Ref, _StreamId}) -> ack(From, Ref).

%% After a stream's send window grew, or its turn came for that of the
%% connection, drain its pending DATA queue as far as windows allow, once that
%% is worth a frame: the rest of a piece, or `worthwhile/1`. Less stays in the
%% windows and adds up. Only DATA that had to wait is held to this; new DATA
%% takes what there is (`send_data_chunks/8`).
flush_pending_data(#loop{streams = Streams, credit_timer = Timer} = State, StreamId) ->
    #{StreamId := #stream{pending_sends = Pending} = Stream} = Streams,
    case queue:peek(Pending) of
        empty ->
            State;
        {value, {data, _Ref, _From, Bin, _EndStream}} ->
            Enough = min(byte_size(Bin), worthwhile(State)),
            case window_budget(State, Stream) of
                Budget when Budget =:= 0; Budget >= Enough ->
                    drain_and_retire(State, StreamId, Stream);
                _ when Timer =:= due ->
                    drain_and_retire(State#loop{credit_timer = undefined}, StreamId, Stream);
                _ ->
                    arm_credit_timer(wait_for_conn(State, StreamId, Enough))
            end
    end.

drain_and_retire(State, StreamId, Stream) ->
    retire_drained(drain_pending(State, StreamId, Stream), StreamId).

%% A stream that waits for more credit has its turn once the connection has
%% `Enough`, unless it has that already and the stream waits for its own.
-spec wait_for_conn(#loop{}, stream_id(), pos_integer()) -> #loop{}.
wait_for_conn(#loop{conn_send_window = Window, conn_held = Held} = State, StreamId, Enough) when
    Window < Enough
->
    State#loop{conn_held = roadrunner_turns:add(StreamId, Held)};
wait_for_conn(State, _StreamId, _Enough) ->
    State.

%% `?WORTHWHILE`, or half of the window the client gives its streams when that
%% is less: it may never give more. The connection's window starts at 65535
%% and cannot be made smaller.
-spec worthwhile(#loop{}) -> pos_integer().
worthwhile(#loop{peer_initial_window = Window}) ->
    min(?WORTHWHILE, max(?LEAST_WORTHWHILE, Window div 2)).

%% One timer for the conn, armed as DATA starts to wait for more credit unless
%% one is already. It is not put off by what goes out meanwhile, as small
%% responses may take the credit that a large one waits to add up.
-spec arm_credit_timer(#loop{}) -> #loop{}.
arm_credit_timer(#loop{credit_timer = undefined} = State) ->
    State#loop{credit_timer = erlang:start_timer(?CREDIT_WAIT, self(), {?MODULE, credit})};
arm_credit_timer(State) ->
    State.

%% DATA has waited for more credit for `?CREDIT_WAIT`: send what there is of
%% it, or take the next that comes when there is none.
-spec spend_credit(#loop{}) -> #loop{}.
spend_credit(#loop{conn_send_window = Before} = State) ->
    case send_held(State) of
        #loop{conn_send_window = Before} = State1 -> State1#loop{credit_timer = due};
        State1 -> State1#loop{credit_timer = undefined}
    end.

%% Send of the DATA that waits what the windows take, however little.
-spec send_held(#loop{}) -> #loop{}.
send_held(State) ->
    lists:foldl(
        fun(StreamId, #loop{streams = Streams, conn_send_window = Window} = Acc) ->
            #{StreamId := #stream{pending_sends = Pending} = Stream} = Streams,
            case
                queue:is_empty(Pending) orelse
                    Window =< 0 andalso
                        roadrunner_turns:is_member(StreamId, Acc#loop.conn_held)
            of
                true ->
                    Acc;
                false ->
                    in_its_turn(
                        fun(Acc1) -> drain_and_retire(Acc1, StreamId, Stream) end, StreamId, Acc
                    )
            end
        end,
        State,
        waiting_first(State)
    ).

%% All streams, those that wait for the connection in the order of their turns first.
-spec waiting_first(#loop{}) -> [stream_id()].
waiting_first(#loop{streams = Streams, conn_held = Held}) ->
    case roadrunner_turns:is_empty(Held) of
        true ->
            maps:keys(Streams);
        false ->
            roadrunner_turns:to_list(Held) ++
                [Id || Id := _ <- Streams, not roadrunner_turns:is_member(Id, Held)]
    end.

%% Let a stream send with `Fun`, which has it wait again if it holds more back. It waits
%% behind the others then, or where it stood if nothing went out.
-spec in_its_turn(fun((#loop{}) -> #loop{}), stream_id(), #loop{}) -> #loop{}.
in_its_turn(Fun, StreamId, #loop{conn_held = Held} = State) ->
    case roadrunner_turns:take(StreamId, Held) of
        none -> Fun(State);
        {Turn, Others} -> put_back(StreamId, Turn, State, Fun(State#loop{conn_held = Others}))
    end.

-spec put_back(stream_id(), roadrunner_turns:turn(), Before :: #loop{}, After :: #loop{}) ->
    #loop{}.
put_back(
    StreamId, Turn, #loop{conn_send_window = Window}, #loop{conn_send_window = Window} = State
) ->
    #loop{conn_held = Held} = State,
    case roadrunner_turns:is_member(StreamId, Held) of
        true -> State#loop{conn_held = roadrunner_turns:put_back(StreamId, Turn, Held)};
        false -> State
    end;
put_back(_StreamId, _Turn, _Before, State) ->
    State.

%% Drop a stream whose worker already exited (`finish_stream/2`) once its
%% queued body is fully sent: nothing else will retire it, since the
%% worker's `DOWN` has come and gone. A stream that still has a worker,
%% or still has bytes queued, stays. When the listener is draining, the
%% last stream to go lets the conn exit. A client still sending the body of
%% a request answered early (manual mode) is asked to stop with
%% RST_STREAM(NO_ERROR), as `finish_stream/3` does for a response nothing held
%% back, and what it sent before it sees that is ignored.
-spec retire_drained(#loop{}, stream_id()) -> #loop{}.
retire_drained(#loop{streams = Streams} = State, StreamId) ->
    case Streams of
        #{StreamId := #stream{worker_ref = undefined, pending_sends = Pending} = Stream} ->
            case {queue:is_empty(Pending), Stream} of
                {true, #stream{state = closed, end_stream_seen = true}} ->
                    maybe_exit_when_drained(remove_stream(State, StreamId));
                {true, #stream{state = closed}} ->
                    _ = send_rst_stream(State, StreamId, no_error),
                    maybe_exit_when_drained(remove_reset_stream(State, StreamId));
                {true, _} ->
                    %% The write of another process waited, and the worker ended
                    %% without the end of the response (`finish_stream/3`).
                    maybe_exit_when_drained(abort_stream(State, StreamId, internal_error));
                {false, _} ->
                    State
            end;
        #{} ->
            State
    end.

%% After the connection's send window grew, drain the streams that wait for it,
%% until it is spent or not worth a frame for the next of them. They take turns,
%% so a small response does not wait for the end of a large one. The one it is
%% not worth a frame for stays the next, and the credit adds up for it.
-spec flush_conn_held(#loop{}) -> #loop{}.
flush_conn_held(#loop{conn_held = Held, conn_send_window = Window} = State) ->
    case roadrunner_turns:is_empty(Held) of
        true ->
            State;
        false when Window =< 0 ->
            still_conn_held(State);
        false ->
            {StreamId, Turn, Others} = roadrunner_turns:take(Held),
            Share = turn_share(Window, Others),
            Before = State#loop{conn_held = Others, conn_send_window = Share},
            After = flush_pending_data(Before, StreamId),
            #loop{conn_send_window = Left} = State1 = put_back(StreamId, Turn, Before, After),
            State2 = State1#loop{conn_send_window = Left + Window - Share},
            case
                Left =:= Share andalso roadrunner_turns:is_member(StreamId, State1#loop.conn_held)
            of
                true -> still_conn_held(State2);
                false -> flush_conn_held(State2)
            end
    end.

%% What of the connection's window a stream may take in one turn: all of it if no
%% other waits, else an equal part, but a whole frame at least.
-spec turn_share(pos_integer(), roadrunner_turns:turns()) -> pos_integer().
turn_share(Window, Others) ->
    min(Window, max(?MAX_FRAME_SIZE, Window div (roadrunner_turns:size(Others) + 1))).

%% Streams go on waiting for the connection. The last to be served may have
%% ended without holding anything back again: those left wait anew from here
%% then (`reset_stalled/1`).
-spec still_conn_held(#loop{}) -> #loop{}.
still_conn_held(#loop{conn_stalled_at = undefined} = State) ->
    arm_stall_timer(State#loop{conn_stalled_at = stalled_since(undefined)});
still_conn_held(State) ->
    State.

%% After a SETTINGS moved the send window of every stream: drain them now. A
%% client has `?SETTINGS_LOOKS` of these at once and gets one back in
%% `?SETTINGS_WAIT`, so all of them after a second. Out of them it waits for the
%% next. grpc-go sends some 8 SETTINGS in the first round trips of a fast
%% connection, each with twice the window. Without a limit each SETTINGS that
%% gives one byte more would bring a small frame from every stream, for a few
%% bytes of the client's.
-spec flush_after_settings(#loop{}) -> #loop{}.
flush_after_settings(#loop{streams = Streams} = State) when map_size(Streams) =:= 0 ->
    State;
flush_after_settings(#loop{settings_timer = undefined} = State) ->
    flush_moved(arm_settings_timer(State, 1));
flush_after_settings(#loop{settings_timer = {TRef, Looks, false}} = State) when
    Looks < ?SETTINGS_LOOKS
->
    flush_moved(State#loop{settings_timer = {TRef, Looks + 1, false}});
flush_after_settings(#loop{settings_timer = {TRef, Looks, _}} = State) ->
    State#loop{settings_timer = {TRef, Looks, true}}.

%% Drain what a SETTINGS has moved since the last look, without the wait.
-spec flush_settled(#loop{}) -> #loop{}.
flush_settled(#loop{settings_timer = {TRef, Looks, true}} = State) ->
    flush_moved(State#loop{settings_timer = {TRef, Looks, false}});
flush_settled(State) ->
    State.

%% The DATA that this lets out takes nothing off the count of frames that serve
%% nothing: one byte more for each stream would pay for the next SETTINGS.
-spec flush_moved(#loop{}) -> #loop{}.
flush_moved(#loop{control_frames = Count} = State) ->
    (flush_all_pending_data(State))#loop{control_frames = Count}.

-spec arm_settings_timer(#loop{}, pos_integer()) -> #loop{}.
arm_settings_timer(State, Looks) ->
    TRef = erlang:start_timer(?SETTINGS_WAIT, self(), {?MODULE, settings}),
    State#loop{settings_timer = {TRef, Looks, false}}.

%% After SETTINGS moved the send window of every stream, drain them all. We
%% iterate keys (not values): `flush_pending_data` re-fetches the stream from
%% the state, which a prior drain may have changed.
flush_all_pending_data(State) ->
    lists:foldl(
        fun(StreamId, Acc) ->
            in_its_turn(fun(Acc1) -> flush_pending_data(Acc1, StreamId) end, StreamId, Acc)
        end,
        State,
        waiting_first(State)
    ).

%% Drain queued sends on a single stream until either the queue is
%% empty or the window forces us to stop again. More than one process of a
%% handler may write to a stream, so more than one write can wait: what is left
%% of the first goes before the others again.
drain_pending(State, StreamId, #stream{pending_sends = Pending} = Stream) ->
    case queue:out(Pending) of
        {empty, _} ->
            State;
        {{value, {data, Ref, From, Bin, EndStream}}, Rest} ->
            %% Alone in the queue, so that what comes back is what is left of it.
            Stream1 = Stream#stream{pending_sends = queue:new()},
            State1 = update_stream(State, StreamId, Stream1),
            State2 = try_send_data(
                State1, Stream1, StreamId, From, Ref, Bin, byte_size(Bin), EndStream
            ),
            #{StreamId := #stream{pending_sends = Left} = Stream2} = State2#loop.streams,
            case queue:is_empty(Left) of
                true when EndStream =:= false ->
                    drain_pending(State2, StreamId, Stream2#stream{pending_sends = Rest});
                true ->
                    %% The stream has ended, so nothing may follow.
                    ok = notify_pending_reset(StreamId, peer, Rest),
                    State2;
                false ->
                    update_stream(State2, StreamId, Stream2#stream{
                        pending_sends = queue:join(Left, Rest)
                    })
            end
    end.

%% =============================================================================
%% Stream lifecycle helpers
%% =============================================================================

update_stream(#loop{streams = Streams} = State, StreamId, Stream) ->
    State#loop{streams = Streams#{StreamId := Stream}}.

%% Release the stream's concurrency-limit slot if it still holds one.
%% Idempotent via the `counted` flag; called by every teardown path so
%% a stream that never reached `close_stream_send_side/2` with both
%% sides ended (peer RST, worker crash, early response) cannot leak a
%% slot when its map entry is dropped. A stream dropped with its body still
%% arriving gives back the in-flight slot it took for it, too.
uncount_stream(#loop{streams = Streams, live_streams = Live} = State, StreamId) ->
    case Streams of
        #{StreamId := #stream{slot = true} = Stream} ->
            uncount_stream(
                give_back_slot(State#loop{
                    streams = Streams#{StreamId := Stream#stream{slot = false}}
                }),
                StreamId
            );
        #{StreamId := #stream{counted = true} = Stream} ->
            State#loop{
                streams = Streams#{StreamId := Stream#stream{counted = false}},
                live_streams = Live - 1
            };
        #{} ->
            State
    end.

%% A stream the server gives up on, at a deadline its worker armed
%% (`roadrunner_send_writer:cancel_after/2`, `Why` `deadline`) or as the
%% client held its response back too long (`reset_stalled/1`, `send_stall`):
%% reset it, which tells the worker why. The frame depends on how far the
%% exchange got (RFC 9113 §5.1, §8.1): CANCEL while our response is
%% unfinished; NO_ERROR once it is complete and only the client's body is
%% left, so the client keeps the response; nothing once both sides ended,
%% as no frame may go on a closed stream, so it is not remembered as reset
%% either. Stream ids are never reused, so a stream already gone makes this
%% a no-op.
-spec cancel_stream(#loop{}, stream_id(), reset_why()) -> #loop{}.
cancel_stream(#loop{streams = Streams} = State, StreamId, Why) ->
    case Streams of
        #{StreamId := #stream{refused = Refused}} when Refused =/= undefined ->
            %% Already reset by us, its header block still arriving.
            State;
        #{StreamId := #stream{state = closed, end_stream_seen = true}} ->
            drop_reset_stream(State, StreamId, Why);
        #{StreamId := #stream{state = closed}} ->
            _ = send_rst_stream(State, StreamId, no_error),
            reset_stream(State, StreamId, Why);
        #{StreamId := _} ->
            _ = send_rst_stream(State, StreamId, cancel),
            reset_stream(State, StreamId, Why);
        #{} ->
            State
    end.

%% Reset a stream we have alive: the peer sent RST_STREAM, or we sent
%% one for a stream-level flow-control error. Tell the worker (if any)
%% to bail, with why (`reset_why()`), then drop our stream entry. Pending sends get reset
%% notifications so workers waiting on `h2_send_ack` unwind, as does a
%% worker waiting on a manual-mode body read. A worker still computing
%% learns of it at its next write or read; until it exits
%% (`handle_worker_down/4`) it keeps its in-flight slot and counts as a
%% stream toward `max_concurrent_streams` (`reset_workers`), so work a
%% client abandons still counts against both limits while it runs.
-spec reset_stream(#loop{}, stream_id(), reset_why()) -> #loop{}.
reset_stream(State, StreamId, Why) ->
    drop_reset_stream(remember_reset(State, StreamId), StreamId, Why).

%% `reset_stream/3` for the peer's own RST_STREAM: nothing it sent before
%% is in flight, so the stream is not remembered.
-spec drop_reset_stream(#loop{}, stream_id(), reset_why()) -> #loop{}.
drop_reset_stream(#loop{streams = Streams0} = State0, StreamId, Why) ->
    #{StreamId := #stream{counted = Counted}} = Streams0,
    #loop{streams = Streams} = State = uncount_stream(State0, StreamId),
    #{
        StreamId := #stream{
            pending_sends = Pending,
            worker_pid = WorkerPid,
            worker_ref = WorkerRef,
            reader = Reader
        }
    } = Streams,
    notify_pending_reset(StreamId, Why, Pending),
    ok = roadrunner_conn:send_body_error(Reader, StreamId, closed),
    Reset =
        case WorkerRef of
            %% RST landed before END_STREAM dispatched a worker.
            undefined ->
                State#loop.reset_workers;
            MonRef ->
                WorkerPid ! {h2_stream_reset, StreamId, Why},
                hold_reset_slot(State#loop.reset_workers, MonRef, Counted)
        end,
    Streams1 = forget_stream(State, StreamId, Streams),
    withdraw_parked(
        State#loop{
            streams = Streams1,
            conn_held = roadrunner_turns:remove(StreamId, State#loop.conn_held),
            reset_workers = Reset,
            idle_deadline = idle_deadline(Streams1, State#loop.workers, State)
        },
        StreamId
    ).

%% A worker whose stream is reset while it counts toward
%% `max_concurrent_streams` keeps counting until it ends. One whose stream
%% had already ended both ways (its response complete) was not counted, and
%% is not now.
-spec hold_reset_slot(#{reference() => []}, reference(), boolean()) -> #{reference() => []}.
hold_reset_slot(Reset, MonRef, true) -> Reset#{MonRef => []};
hold_reset_slot(Reset, _MonRef, false) -> Reset.

%% Called by `handle_worker_down/4` when a worker dies abnormally.
%% Send RST_STREAM(error_code) to the peer and drop our state.
abort_stream(State0, StreamId, ErrorCode) ->
    #loop{streams = Streams} = State = remember_reset(uncount_stream(State0, StreamId), StreamId),
    #{StreamId := #stream{pending_sends = Pending}} = Streams,
    %% Its pending sends are the dead worker's own.
    notify_pending_reset(StreamId, peer, Pending),
    _ = send_rst_stream(State, StreamId, ErrorCode),
    Streams1 = forget_stream(State, StreamId, Streams),
    withdraw_parked(
        State#loop{
            streams = Streams1,
            conn_held = roadrunner_turns:remove(StreamId, State#loop.conn_held),
            idle_deadline = idle_deadline(Streams1, State#loop.workers, State)
        },
        StreamId
    ).

%% Remember a stream this conn reset, or saw reset, so frames on it that
%% were in flight are ignored (RFC 9113 §5.1) instead of answered as on a
%% stream that never existed. The last `?RESET_MEMORY` are kept, which
%% §5.1 allows ("MAY choose to limit the period"): a peer still sending
%% on an older one is answered as before.
%% Each is kept with the receive window the stream had left, all the peer
%% may still send on it (`on_data/5`).
-spec remember_reset(#loop{}, stream_id()) -> #loop{}.
remember_reset(#loop{reset_ids = {_, Ids}} = State, StreamId) when is_map_key(StreamId, Ids) ->
    State;
remember_reset(#loop{reset_ids = {Queue, Ids}, streams = Streams} = State, StreamId) ->
    #{StreamId := #stream{recv_window = Window}} = Streams,
    Queue1 = queue:in(StreamId, Queue),
    Ids1 = Ids#{StreamId => Window},
    case map_size(Ids1) > ?RESET_MEMORY of
        true ->
            {{value, Oldest}, Queue2} = queue:out(Queue1),
            State#loop{reset_ids = {Queue2, maps:remove(Oldest, Ids1)}};
        false ->
            State#loop{reset_ids = {Queue1, Ids1}}
    end.

%% Drop a stream that needs no RST_STREAM: its response is complete
%% (`finish_stream/2`, `retire_drained/2`), or the caller already sent
%% one. Just drop state.
remove_stream(#loop{workers = Workers} = State, StreamId) ->
    remove_stream(State, StreamId, Workers).

%% Drop a stream we just reset, remembering it (`remember_reset/2`).
-spec remove_reset_stream(#loop{}, stream_id()) -> #loop{}.
remove_reset_stream(State, StreamId) ->
    remove_stream(remember_reset(State, StreamId), StreamId).

%% Drop a stream and store `Workers` as the worker map in the same update.
-spec remove_stream(#loop{}, stream_id(), #{reference() => stream_id()}) -> #loop{}.
remove_stream(State0, StreamId, Workers) ->
    #loop{streams = Streams} = State = withdraw_parked(uncount_stream(State0, StreamId), StreamId),
    Streams1 = forget_stream(State, StreamId, Streams),
    State#loop{
        streams = Streams1,
        conn_held = roadrunner_turns:remove(StreamId, State#loop.conn_held),
        workers = Workers,
        idle_deadline = idle_deadline(Streams1, Workers, State)
    }.

%% Drop a stream's entry, unless its header block (trailers) is still
%% arriving in CONTINUATION frames: then the entry stays, as a closed
%% `ignore` refusal with no worker (a write to it finds it not open,
%% `stream_open/2`), until the block is complete, so the block is
%% still decoded (RFC 9113 §4.3) and its CONTINUATION frames land on a
%% stream we hold instead of failing the connection. Its end drops it
%% (`reset_refused/4`).
-spec forget_stream(#loop{}, stream_id(), #{stream_id() => #stream{}}) ->
    #{stream_id() => #stream{}}.
forget_stream(#loop{awaiting_continuation = StreamId}, StreamId, Streams) ->
    #{StreamId := Stream} = Streams,
    Streams#{
        StreamId := Stream#stream{
            state = closed,
            refused = ignore,
            manual = false,
            reader = undefined,
            worker_pid = undefined,
            worker_ref = undefined,
            pending_sends = queue:new(),
            stalled = undefined
        }
    };
forget_stream(_State, StreamId, Streams) ->
    maps:remove(StreamId, Streams).

%% Withdraw a request parked for a slot, or a stream waiting in `queued`.
%% Every path that drops a stream goes through here, so neither
%% `awaiting_slot` nor `queued` outlives its stream entry
%% and a grant can always find the stream it was granted for. A grant
%% already in flight still arrives; `handle_slot/3` gives that slot back.
-spec withdraw_parked(#loop{}, stream_id()) -> #loop{}.
withdraw_parked(
    #loop{cfg = #h2_cfg{overload = Overload}, awaiting_slot = Awaiting} = State, StreamId
) ->
    case Awaiting of
        #{StreamId := _} ->
            ok = roadrunner_conn:cancel_slot_wait(Overload, StreamId),
            State#loop{awaiting_slot = maps:remove(StreamId, Awaiting)};
        _ ->
            unqueue(State, StreamId)
    end.

%% Take a stream out of `queued`, so the queue never outlives its stream
%% entry either. The queue is empty but for a connection whose client
%% opened streams before it acknowledged our SETTINGS, and bounded by the
%% streams it may hold then.
-spec unqueue(#loop{}, stream_id()) -> #loop{}.
unqueue(#loop{queued = Queued} = State, StreamId) ->
    case queue:is_empty(Queued) of
        true ->
            State;
        false ->
            State#loop{queued = queue:filter(fun({Id, _Body}) -> Id =/= StreamId end, Queued)}
    end.

%% The monitor of the listener's queue process, set at the first park: a
%% park is the only thing here that waits on that process.
-spec watch_queue(false | reference(), roadrunner_conn:overload()) -> false | reference().
watch_queue(false, {queue, Queue, _Waiters, _Timeout, _MaxQueued}) ->
    erlang:monitor(process, Queue);
watch_queue(QueueMon, _Overload) ->
    QueueMon.

%% The listener's queue process went down while this conn lives on: the
%% listener stopped without waiting for its connections
%% (`roadrunner_listener:stop/1`, which tells them to wind down, or a drain
%% that ran out with `graceful_drain => false`, which kills no conn at its
%% deadline).
%% Nothing will answer what is parked here, and the count of parked
%% requests it kept stays up, so every request here would park and hang
%% from now on. Each parked request takes a slot if one is free, as a
%% request arriving now would, and is refused otherwise; from now on a
%% request over the ceiling is refused instead of parked. A watch set
%% after the process is gone fires at once, so a conn that parks first
%% after it went comes here too.
-spec queue_gone(#loop{}) -> #loop{}.
queue_gone(#loop{cfg = Cfg, awaiting_slot = Awaiting} = State) ->
    Refusing = State#loop{cfg = Cfg#h2_cfg{overload = refuse}, parked = false},
    lists:foldl(
        fun({StreamId, Req}, Acc) -> readmit(Acc, StreamId, Req) end,
        Refusing,
        lists:sort(maps:to_list(Awaiting))
    ).

%% Admit a request parked here as one arriving now, oldest first (stream
%% ids grow): a free slot runs it, and without one it is refused.
-spec readmit(#loop{}, stream_id(), roadrunner_req:request()) -> #loop{}.
readmit(
    #loop{
        cfg = #h2_cfg{
            max_concurrent_requests = Max,
            inflight_counter = Counter,
            slot_cell = Cell,
            overload = Overload
        },
        awaiting_slot = Awaiting
    } = State,
    StreamId,
    Req
) ->
    case roadrunner_conn:acquire_request_slot(Max, Counter, Cell, Overload, StreamId) of
        true ->
            spawn_parked(
                State#loop{awaiting_slot = maps:remove(StreamId, Awaiting)}, StreamId, Req
            );
        false ->
            handle_slot(State, StreamId, full)
    end.

%% A parked stream's admission resolved. `granted` means the queue has
%% already taken the slot on our behalf, so a stream that has gone away
%% in the meantime must hand it back rather than drop it.
-spec handle_slot(#loop{}, stream_id(), granted | timeout | full) -> #loop{}.
handle_slot(#loop{awaiting_slot = Awaiting} = State, StreamId, granted) ->
    case Awaiting of
        #{StreamId := Req} ->
            spawn_parked(
                State#loop{awaiting_slot = maps:remove(StreamId, Awaiting)}, StreamId, Req
            );
        _ ->
            give_back_slot(State)
    end;
handle_slot(
    #loop{cfg = #h2_cfg{listener_name = ListenerName}, awaiting_slot = Awaiting} = State,
    StreamId,
    _
) ->
    case Awaiting of
        #{StreamId := _} ->
            State1 = State#loop{awaiting_slot = maps:remove(StreamId, Awaiting)},
            ok = throttle_stream(State1, ListenerName),
            _ = send_rst_stream(State1, StreamId, refused_stream),
            remove_reset_stream(State1, StreamId);
        _ ->
            State
    end.

%% `withdraw_parked/2` keeps `awaiting_slot` and `streams` in step, so a
%% grant that still has its parked request always has its stream too.
-spec spawn_parked(#loop{}, stream_id(), roadrunner_req:request()) -> #loop{}.
spawn_parked(#loop{streams = Streams} = State, StreamId, Req) ->
    #{StreamId := Stream} = Streams,
    {WorkerPid, MonRef} = start_worker(State, StreamId, Req),
    State#loop{
        streams = Streams#{StreamId := Stream#stream{worker_pid = WorkerPid, worker_ref = MonRef}},
        workers = (State#loop.workers)#{WorkerPid => StreamId}
    }.

-spec give_back_slot(#loop{}) -> #loop{}.
give_back_slot(State) ->
    ok = roadrunner_conn:release_request_slot(
        State#loop.cfg#h2_cfg.max_concurrent_requests,
        State#loop.cfg#h2_cfg.inflight_counter,
        State#loop.cfg#h2_cfg.slot_cell,
        State#loop.cfg#h2_cfg.overload
    ),
    State.

-spec notify_pending_reset(stream_id(), reset_why(), queue:queue(pending_send())) -> ok.
notify_pending_reset(StreamId, Why, Pending) ->
    case queue:out(Pending) of
        {empty, _} ->
            ok;
        {{value, {data, _Ref, undefined, _Bin, _Es}}, Rest} ->
            %% A buffered response's body: its worker is already gone.
            notify_pending_reset(StreamId, Why, Rest);
        {{value, {data, Ref, From, _Bin, _Es}}, Rest} ->
            _ = (From ! {h2_send_reset, Ref, StreamId, Why}),
            notify_pending_reset(StreamId, Why, Rest)
    end.

%% =============================================================================
%% Generic helpers
%% =============================================================================

%% A second HEADERS frame on an already-open stream is only valid
%% as a trailer block (RFC 9113 §8.1): the body must still be
%% open (no END_STREAM seen yet) and the trailer HEADERS frame
%% MUST set END_STREAM. We don't need to check `headers =/=
%% undefined` because the only path into here is a duplicate
%% HEADERS for a stream where the first HEADERS had END_HEADERS=true
%% (otherwise the awaiting_continuation guard fires upstream),
%% which guarantees `finalize_headers/2` has already run.
-spec is_trailer_block(#stream{}, non_neg_integer()) -> boolean().
is_trailer_block(#stream{end_stream_seen = true}, _Flags) ->
    false;
is_trailer_block(_Stream, Flags) ->
    (Flags band 16#01) =/= 0.

%% RFC 9113 §6.9.2: when peer changes INITIAL_WINDOW_SIZE we shift
%% every open stream's send window by the delta. Overflow on any
%% stream is FLOW_CONTROL_ERROR (connection error). New streams
%% use the latest value via `peer_initial_window`.
-spec apply_initial_window_size(
    [{non_neg_integer(), non_neg_integer()}], #loop{}
) -> {ok, #loop{}} | {error, flow_control_error}.
apply_initial_window_size(Params, #loop{peer_initial_window = Old} = State) ->
    %% RFC 9113 §6.5.3: when SETTINGS contains the same id more
    %% than once, the LAST value wins. Walk in order and keep the
    %% last `{4, V}` we see — single pass, no list-comp + reverse.
    case last_setting(Params, 4, undefined) of
        undefined ->
            {ok, State};
        Old ->
            {ok, State};
        New ->
            Delta = New - Old,
            case shift_stream_send_windows(State#loop.streams, Delta) of
                {ok, Streams1, Closed} ->
                    %% Each stream whose window it closes buys the client a
                    %% WINDOW_UPDATE that is not counted (`stream_update_count/5`),
                    %% so it is charged for each (`control_frame/1`). And the server
                    %% goes through all streams for it, which costs more than another
                    %% frame that serves nothing (`settings_charge/1`).
                    Charge = max(Closed, settings_charge(map_size(Streams1))),
                    {ok,
                        charge_control_frames(
                            State#loop{peer_initial_window = New, streams = Streams1}, Charge
                        )};
                {error, _} = E ->
                    E
            end
    end.

%% What a SETTINGS that moves the windows of `Streams` open streams is charged:
%% one for each of up to 100, and then 100 until a quarter of them is more, up
%% to 500. Clients move their window a few times in the life of a connection,
%% and however many streams the listener allows, that has to stay far from the
%% limit.
-spec settings_charge(non_neg_integer()) -> non_neg_integer().
settings_charge(Streams) ->
    max(min(Streams, 100), min(Streams div 4, 500)).

%% `N` more frames that serve nothing (`control_frame/1`).
-spec charge_control_frames(#loop{}, non_neg_integer()) -> #loop{}.
charge_control_frames(State, 0) ->
    State;
charge_control_frames(State, N) ->
    charge_control_frames(control_frame(State), N - 1).

%% RFC 9113 §6.5.2 / RFC 7541 §6.3: the peer's SETTINGS_HEADER_TABLE_SIZE
%% (id 1) caps OUR encoder's dynamic table. Apply the last value (§6.5.3),
%% clamped at our own ?HPACK_TABLE_SIZE ceiling so a generous peer can't
%% grow our table, and a smaller one shrinks it (evicting entries the
%% peer's decoder dropped, avoiding a desync). set_max_table_size flags
%% the encoder to emit the matching dynamic-table-size update on its next
%% encode.
-spec apply_header_table_size(
    [{non_neg_integer(), non_neg_integer()}], #loop{}
) -> #loop{}.
apply_header_table_size(Params, #loop{hpack_enc = Enc} = State) ->
    case last_setting(Params, 1, undefined) of
        undefined ->
            State;
        Limit ->
            Size = min(?HPACK_TABLE_SIZE, Limit),
            case roadrunner_http2_hpack:max_table_size(Enc) of
                Size ->
                    %% Already at this cap (e.g. the peer advertised our
                    %% default or larger): don't flag a redundant Size Update.
                    State;
                _ ->
                    State#loop{hpack_enc = roadrunner_http2_hpack:set_max_table_size(Size, Enc)}
            end
    end.

%% RFC 9113 §6.5.2: SETTINGS_MAX_HEADER_LIST_SIZE (id 6) is the most
%% header bytes the peer will take in one section. It is advisory
%% (§10.5.1), but a peer may treat a larger one as malformed, so we keep
%% the last value it sent (§6.5.3) for the workers spawned from now on.
-spec apply_peer_max_header_list_size(
    [{non_neg_integer(), non_neg_integer()}], #loop{}
) -> #loop{}.
apply_peer_max_header_list_size(Params, #loop{peer_max_header_list_size = Current} = State) ->
    State#loop{peer_max_header_list_size = last_setting(Params, 6, Current)}.

last_setting([], _Id, V) -> V;
last_setting([{Id, V} | Rest], Id, _) -> last_setting(Rest, Id, V);
last_setting([_ | Rest], Id, V) -> last_setting(Rest, Id, V).

%% Map-comprehension shift across the streams map (OTP 28+). A
%% single overflow short-circuits via `throw/1` — cleaner than
%% threading a Result tuple through the comprehension.
shift_stream_send_windows(Streams, Delta) when Delta < 0 ->
    %% A smaller window cannot overflow; count the streams it closes.
    {Streams1, Closed} = maps:fold(
        fun(Id, #stream{send_window = SW} = Stream, {Acc, N}) ->
            New = SW + Delta,
            {Acc#{Id => Stream#stream{send_window = New}}, N + closes(SW, New)}
        end,
        {#{}, 0},
        Streams
    ),
    {ok, Streams1, Closed};
shift_stream_send_windows(Streams, Delta) ->
    try
        Streams1 =
            #{
                Id => Stream#stream{send_window = check_window(SW + Delta)}
             || Id := #stream{send_window = SW} = Stream <- Streams
            },
        {ok, Streams1, 0}
    catch
        throw:flow_control_error ->
            {error, flow_control_error}
    end.

%% 1 when a window goes from open to closed, else 0.
-spec closes(integer(), integer()) -> 0 | 1.
closes(Old, New) when Old > 0, New =< 0 -> 1;
closes(_Old, _New) -> 0.

check_window(W) when W > ?MAX_WINDOW -> throw(flow_control_error);
check_window(W) -> W.

%% Validate the per-id constraints on incoming SETTINGS values per
%% RFC 9113 §6.5.2: ENABLE_PUSH ∈ {0,1}, INITIAL_WINDOW_SIZE
%% ≤ 2^31-1, MAX_FRAME_SIZE ∈ [2^14, 2^24-1]. Other ids carry no
%% range constraints (or are forward-compat unknowns we ignore).
-spec validate_settings([{non_neg_integer(), non_neg_integer()}]) ->
    ok | {error, {protocol_error | flow_control_error, atom()}}.
validate_settings([]) ->
    ok;
validate_settings([{2, V} | _]) when V =/= 0, V =/= 1 ->
    {error, {protocol_error, enable_push_value}};
validate_settings([{4, V} | _]) when V > 16#7FFFFFFF ->
    {error, {flow_control_error, initial_window_size}};
validate_settings([{5, V} | _]) when V < 16384; V > 16#FFFFFF ->
    {error, {protocol_error, max_frame_size}};
validate_settings([_ | Rest]) ->
    validate_settings(Rest).

-spec send(#loop{}, iodata()) -> ok | {error, term()}.
send(#loop{cfg = #h2_cfg{socket = Socket}}, Data) ->
    roadrunner_transport:send(Socket, Data).

%% `send/2` for control frames and a HEADERS frame, sent without measuring:
%% far under the size a send is sliced at (`roadrunner_transport:send/3`).
-spec send_frame(#loop{}, iodata()) -> ok | {error, term()}.
send_frame(#loop{cfg = #h2_cfg{socket = Socket}}, Frame) ->
    roadrunner_transport:send(Socket, Frame, 0).

%% `send/2` for DATA whose payload size is known, so the transport does not
%% measure it again.
-spec send(#loop{}, iodata(), non_neg_integer()) -> ok | {error, term()}.
send(#loop{cfg = #h2_cfg{socket = Socket}}, Data, Size) ->
    roadrunner_transport:send(Socket, Data, Size).

-spec send_goaway(#loop{}, roadrunner_http2_frame:error_code()) -> ok | {error, term()}.
send_goaway(#loop{last_stream_id = LastId} = State, ErrorCode) ->
    send_frame(State, ?GOAWAY(LastId, ErrorCode)).

-spec send_rst_stream(#loop{}, pos_integer(), roadrunner_http2_frame:error_code()) ->
    ok | {error, term()}.
send_rst_stream(State, StreamId, ErrorCode) ->
    send_frame(State, roadrunner_http2_frame:encode({rst_stream, StreamId, ErrorCode})).

%% Bump the cumulative throttled counter and emit the throttled telemetry
%% when a stream is refused at the `max_concurrent_requests` ceiling.
-spec throttle_stream(#loop{}, atom()) -> ok.
throttle_stream(
    #loop{cfg = #h2_cfg{proto_opts = #proto_opts{throttled_counter = Counter}}}, ListenerName
) ->
    roadrunner_conn:throttled_telemetry(ListenerName, Counter, max_concurrent_requests).

%% Per-peer rate-limit gate before spawning a stream worker. `ok` to proceed;
%% `{refused, State1}` after sending `429` + `Retry-After` and an
%% `RST_STREAM(NO_ERROR)` on the request stream (the rate was exceeded). 429
%% (not `REFUSED_STREAM`) so the client honors `Retry-After` instead of
%% retrying the stream immediately. The guard being off (`undefined`) or a
%% missing peer IP proceeds. A bucket store gone with the listener refuses
%% the stream retry-safe (`refuse_gone/2`).
-spec rate_limit_refused(#loop{}, stream_id(), roadrunner_req:request()) ->
    ok | {refused, #loop{}}.
rate_limit_refused(
    #loop{cfg = #h2_cfg{rate_limit = RateLimit, listener_name = ListenerName}} = State,
    StreamId,
    Req
) ->
    case roadrunner_conn:rate_limit(RateLimit, Req, ListenerName) of
        allow ->
            ok;
        {deny, RetryAfter} ->
            {refused, retry_later(State, StreamId, 429, RetryAfter)};
        listener_gone ->
            _ = send_rst_stream(State, StreamId, refused_stream),
            {refused, refuse_gone(State)}
    end.

%% A stream that found its listener's routes or rate-limit store gone: the
%% conn outlived the listener (`roadrunner_listener:stop/1` does not wait
%% for its connections) and read the stream before the stop's notice
%% reached it, or was never told, the listener keeping no registry
%% (`graceful_drain => false`). The stream was refused before any
%% processing, `REFUSED_STREAM`, which the client may retry on another
%% connection (RFC 9113 §8.7), and the conn winds down as on a drain: its
%% next streams would find the same.
-spec refuse_gone(#loop{}) -> #loop{}.
refuse_gone(State) ->
    start_drain(State, erlang:monotonic_time(millisecond)).

%% A bodyless `429` (over the per-peer rate) or `503` (shed at the
%% in-flight ceiling) with `Retry-After`, then `RST_STREAM(NO_ERROR)`: the
%% response is complete, so any request body still on its way is not
%% wanted (RFC 9113 §8.1).
-spec retry_later(#loop{}, stream_id(), 429 | 503, pos_integer()) -> #loop{}.
retry_later(State, StreamId, Status, RetryAfter) ->
    State1 = encode_and_send_headers(
        State, StreamId, Status, [{~"retry-after", integer_to_binary(RetryAfter)}], true
    ),
    _ = send_rst_stream(State1, StreamId, no_error),
    State1.

%% A connection error (RFC 9113 §5.4.1): tell the peer with a GOAWAY
%% carrying `ErrorCode`, then tear down with it as the close reason.
-spec goaway_exit(#loop{}, roadrunner_http2_frame:error_code()) -> no_return().
goaway_exit(State, ErrorCode) ->
    _ = send_goaway(State, ErrorCode),
    exit_lingering(State, {protocol_error, ErrorCode}).

%% The GOAWAY code for a frame that did not parse. RFC 9113 §4.2: a frame
%% over SETTINGS_MAX_FRAME_SIZE, or one of a fixed-size type with the wrong
%% length (§6.3, §6.4, §6.5, §6.7, §6.8, §6.9), is a FRAME_SIZE_ERROR.
-spec parse_error_code(roadrunner_http2_frame:parse_error()) ->
    frame_size_error | protocol_error.
parse_error_code(frame_size_error) -> frame_size_error;
parse_error_code(bad_priority_payload) -> frame_size_error;
parse_error_code(bad_rst_stream_payload) -> frame_size_error;
parse_error_code(bad_settings_payload) -> frame_size_error;
parse_error_code(bad_ping_payload) -> frame_size_error;
parse_error_code(bad_goaway_payload) -> frame_size_error;
parse_error_code(bad_window_update_payload) -> frame_size_error;
parse_error_code(_) -> protocol_error.

%% Close after a GOAWAY, lingering over what the client may still be
%% sending for the listener's `http2` `linger_timeout`: closing with input
%% unread makes the kernel reset the connection, which can wipe the GOAWAY
%% before the client reads it. A close for abuse (a flood, too many PINGs)
%% lingers too: the linger is bounded, drops what it reads, and holds the
%% connection's slot, so it costs the server little, while a client told
%% to calm down (gRPC's `too_many_pings`) must read why.
-spec exit_lingering(#loop{}, roadrunner_event_handler:close_reason()) -> no_return().
exit_lingering(
    #loop{cfg = #h2_cfg{proto_opts = #proto_opts{http2_linger_timeout = Linger}}} = State, Reason
) ->
    exit_clean(State, Reason, Linger).

-spec exit_clean(#loop{}, roadrunner_event_handler:close_reason()) -> no_return().
exit_clean(State, Reason) ->
    exit_clean(State, Reason, 0).

-spec exit_clean(#loop{}, roadrunner_event_handler:close_reason(), non_neg_integer()) ->
    no_return().
exit_clean(
    #loop{cfg = #h2_cfg{socket = Socket, proto_opts = ProtoOpts, conn_span = ConnSpan}} = State,
    Reason,
    Linger
) ->
    ok = hand_off_slots(State),
    ok = tell_reset(State, Reason, Linger),
    ok = linger(State, Linger),
    ok = roadrunner_event:listener_conn_close(ConnSpan, 0, Reason),
    ok = roadrunner_conn:close(Socket, roadrunner_conn:close_opts(ProtoOpts), Reason),
    exit(normal).

%% Tell each worker still running that its stream is reset, before the
%% conn goes, and answer every write it holds or has queued for it with
%% the reset. The conn answers none of its workers while it lingers, so
%% one waiting on the conn ends now rather than when the conn exits, as a
%% client reset ends it. The `connection_age` grace cut tells them with or
%% without a linger: the conn's exit alone would not say why their streams
%% went.
-spec tell_reset(#loop{}, close_reason(), non_neg_integer()) -> ok.
tell_reset(State, connection_age_grace, _Linger) ->
    tell_workers(State, connection_age_grace);
tell_reset(_State, _Reason, 0) ->
    ok;
tell_reset(State, _Reason, _Linger) ->
    tell_workers(State, peer).

-spec tell_workers(#loop{}, reset_why()) -> ok.
tell_workers(#loop{streams = Streams}, Why) ->
    ok = maps:foreach(
        fun
            (StreamId, #stream{worker_pid = Pid, worker_ref = MonRef, pending_sends = Pending}) when
                is_reference(MonRef)
            ->
                _ = (Pid ! {h2_stream_reset, StreamId, Why}),
                notify_pending_reset(StreamId, Why, Pending);
            (StreamId, #stream{pending_sends = Pending}) ->
                notify_pending_reset(StreamId, Why, Pending)
        end,
        Streams
    ),
    answer_queued_writes(Why).

%% Answer the writes still queued to the conn with the reset, as it goes
%% without reading them. One sent after this is answered by the conn's
%% exit (`'DOWN'`).
-spec answer_queued_writes(reset_why()) -> ok.
answer_queued_writes(Why) ->
    receive
        {h2_send_headers, From, Ref, StreamId, _Status, _Headers, _EndStream} ->
            _ = (From ! {h2_send_reset, Ref, StreamId, Why}),
            answer_queued_writes(Why);
        {h2_send_data, From, Ref, StreamId, _Data, _Size, _EndStream} ->
            _ = (From ! {h2_send_reset, Ref, StreamId, Why}),
            answer_queued_writes(Why);
        {h2_send_trailers, From, Ref, StreamId, _Trailers} ->
            _ = (From ! {h2_send_reset, Ref, StreamId, Why}),
            answer_queued_writes(Why)
    after 0 ->
        ok
    end.

%% Linger over the socket (`roadrunner_conn:linger/3`), its workers told
%% first (`tell_reset/3`). The route slots its workers took on their own,
%% which only the conn frees on their `'DOWN'`, go to the routes' keepers
%% first (`roadrunner_route_keeper:hand_over/1`): a slot is not held through
%% the linger after its handler ended. The reads are passive: a socket left
%% armed with `{active, N}` would fail them at once and close with input
%% unread.
-spec linger(#loop{}, non_neg_integer()) -> ok.
linger(_State, 0) ->
    ok;
linger(
    #loop{
        cfg = #h2_cfg{
            socket = Socket, proto_opts = #proto_opts{linger_budget = Budget, dispatch = Dispatch}
        }
    },
    Linger
) ->
    ok = roadrunner_route_keeper:hand_over(route_ceilings(Dispatch)),
    _ = roadrunner_transport:setopts(Socket, [{active, false}]),
    roadrunner_conn:linger(Socket, Linger, Budget).

%% The routes with a ceiling the conn's workers may have taken a slot of:
%% those of the listener's table, none for a single handler. A table gone
%% with its listener has none.
-spec route_ceilings(roadrunner_conn:dispatch()) -> [roadrunner_route_keeper:ceiling()].
route_ceilings({router, ListenerName}) ->
    roadrunner_router:compiled_ceilings(
        persistent_term:get({roadrunner_routes, ListenerName}, {none, {}})
    );
route_ceilings(_Handler) ->
    [].

%% The in-flight slots the conn still holds as it exits, counted in its
%% cell: one per worker not yet seen ending (`workers`), plus any grant on
%% its way. A worker still running keeps its slot after the conn is gone:
%% it is handed to the listener's slot keeper, which releases it when the
%% worker ends (`roadrunner_conn:hand_off_request_slots/7`). Releasing it
%% here instead would let a client that drops its connection and opens
%% another run handlers past `max_concurrent_requests`. A conn that crashes
%% or is killed never gets here: the slot keeper (for a conn that parked a
%% request) or the listener's reaper (`slot_reconciliation`) empties its
%% cell instead, and its workers still running stop counting then.
-spec hand_off_slots(#loop{}) -> ok.
hand_off_slots(#loop{cfg = #h2_cfg{slot_cell = undefined}}) ->
    ok;
hand_off_slots(#loop{
    cfg = #h2_cfg{
        proto_opts = #proto_opts{slot_keeper = Keeper, slot_keeper_stopping = Stopping},
        max_concurrent_requests = Max,
        inflight_counter = Counter,
        slot_cell = Cell,
        overload = Overload
    },
    workers = Workers,
    parked = Parked
}) ->
    roadrunner_conn:hand_off_request_slots(
        {Keeper, Stopping}, Cell, maps:keys(Workers), Parked =/= false, Max, Counter, Overload
    ).
