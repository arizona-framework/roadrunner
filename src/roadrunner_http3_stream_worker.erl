-module(roadrunner_http3_stream_worker).
-moduledoc false.

-include("roadrunner_proto_opts.hrl").

%% Per-stream worker process for HTTP/3 dispatch — the h3 analogue of
%% `roadrunner_http2_stream_worker`. Spawned by
%% `roadrunner_conn_loop_http3` once a request stream finishes
%% receiving (HEADERS + body + the stream's FIN). The worker:
%%
%% 1. Takes the request map the conn loop built: the conn QPACK-decodes
%%    the HEADERS field block, as it holds the connection's dynamic table
%%    and a decode failure is a connection error.
%% 2. Resolves the route + middleware stack and calls the handler,
%%    sharing the exact dispatch path h1/h2 use
%%    (`roadrunner_conn:resolve_handler/2` + the pre-composed pipeline).
%% 3. Writes the response straight onto the QUIC stream. A streamed write
%%    goes through `roadrunner_quic:send_data/4`, a synchronous round-trip
%%    to the connection (a request tagged with a monitor of it, and the
%%    reply) keyed by the `Conn` handle, so this non-owner worker gets
%%    flow-control back-pressure without a separate h2-style
%%    conn-mediated send module. A buffered response is
%%    the worker's last word on its stream, so it goes one way
%%    (`roadrunner_quic:send_final/3`), as on h2.
%%
%% The worker's exit tells the conn loop the request is done (its in-flight
%% slot is released on the `'DOWN'`), not that the bytes are on the wire:
%% the QUIC connection owns a buffered response from the send on, and a
%% graceful drain closes only once that connection has sent every response
%% (`roadrunner_quic:close_when_done/3`).
%%
%% Crash isolation: workers are spawn_monitored (NOT linked) by the
%% conn loop. A handler crash is caught here and turned into a 500; one
%% after the head of a response went out ends the worker, and the conn loop
%% resets the stream on the `'DOWN'`, leaving the connection's other
%% streams untouched.
%%
%% Client header limit (RFC 9114 §4.2.2): a client that sent
%% SETTINGS_MAX_FIELD_SECTION_SIZE will likely refuse a header section
%% over it, so the worker does not send one. The conn loop hands the
%% worker the limit it knows when the worker starts (none until the
%% client's SETTINGS arrive, §7.2.4.2), and the worker keeps it in its
%% process dictionary only when there is one, so a client that set no
%% limit costs one `get/1` per response. A handler response over the
%% limit is answered 500 instead, before anything is sent, as one with an
%% unsafe header is; trailers over it, or a 500 that is itself over it,
%% crash the worker, so the conn loop resets the stream (H3_INTERNAL_ERROR).

-export([start/6]).
-export([init/7, loop/0]).
%% Exported for `roadrunner_conn_loop_http3` to emit a buffered
%% response (e.g. 413) directly, without spawning a worker.
-export([send_own_answer/4]).
%% `roadrunner_stream_worker` callback.
-export([emit_handler_response/4, send_with_trailers/7, send_interim/4, start_stream/5]).

-behaviour(roadrunner_stream_worker).
%% Exported for eunit branch coverage of the stop-on-send-error path.
-export([sendfile_loop/3, send_sendfile/4]).

%% Worker process-dict flag: set once a `{stream, ...}` `Send` observed
%% a fin variant, so `send_stream/4` knows whether to auto-close. Lives
%% in this per-stream worker's dict, so stream isolation is automatic.
-define(FIN_KEY, '$roadrunner_http3_stream_fin').

%% Worker process-dict entry holding the client's
%% SETTINGS_MAX_FIELD_SECTION_SIZE, absent when it set none.
-define(PEER_LIMIT_KEY, '$roadrunner_http3_peer_max_field_section_size').

%% File-read granularity for the sendfile path. QUIC has no small frame
%% cap (unlike h2's 16 KB DATA frames), so this is just a bounded read
%% buffer that keeps the whole file off the heap.
-define(SENDFILE_CHUNK_SIZE, 65536).
%% The h3 loop holding the worker's stream.
-define(LOOP_KEY, '$roadrunner_http3_loop').

-doc """
Spawn a monitored worker for `StreamId`. Returns `{Pid, MonitorRef}`
so the conn loop can correlate the eventual `'DOWN'` back to the
stream id (normal exit → stream done; abnormal → reset the stream).

The conn loop has already QPACK-decoded the field block and built
`Req` (so QPACK-decompression and malformed-message errors are raised
at the connection / stream level, not by crashing this worker).
`MaxFieldSection` is the client's SETTINGS_MAX_FIELD_SECTION_SIZE, or
`infinity` when it set none (or its SETTINGS have not arrived yet).
""".
-spec start(
    pid(),
    non_neg_integer(),
    roadrunner_req:request(),
    roadrunner_conn:proto_opts(),
    roadrunner_stream_worker:peer_limit(),
    roadrunner_stream_worker:heap_floor()
) ->
    {pid(), reference()}.
start(
    Conn,
    StreamId,
    Req,
    #proto_opts{dispatch = Dispatch} = ProtoOpts,
    MaxFieldSection,
    HeapFloor
) ->
    %% Started from the h3 loop that holds the stream, which the worker
    %% asks to cancel it (`loop/0`).
    spawn_opt(
        ?MODULE,
        init,
        [self(), Conn, StreamId, Req, Dispatch, MaxFieldSection, HeapFloor],
        roadrunner_stream_worker:spawn_opts(ProtoOpts, HeapFloor)
    ).

-doc false.
-spec init(
    pid(),
    pid(),
    non_neg_integer(),
    roadrunner_req:request(),
    roadrunner_conn:dispatch(),
    roadrunner_stream_worker:peer_limit(),
    roadrunner_stream_worker:heap_floor()
) -> ok.
init(Loop, Conn, StreamId, Req, Dispatch, MaxFieldSection, HeapFloor) ->
    proc_lib:set_label({roadrunner_http3_stream_worker, StreamId}),
    _ = put(?LOOP_KEY, Loop),
    %% Attach request-scoped logger metadata so any `?LOG_*` from
    %% middleware/handlers is auto-correlated by `request_id` — the
    %% handler runs in this worker, not on the conn loop.
    ok = roadrunner_conn:set_request_logger_metadata(Req),
    ok = set_peer_limit(MaxFieldSection),
    roadrunner_stream_worker:run(?MODULE, h3, Conn, StreamId, Req, Dispatch, HeapFloor).

-doc false.
-spec loop() -> pid().
loop() ->
    get(?LOOP_KEY).

%% Keep the client's limit for the send paths; nothing when it set none,
%% so `get(?PEER_LIMIT_KEY)` is `undefined` and no size is computed.
-spec set_peer_limit(roadrunner_stream_worker:peer_limit()) -> ok.
set_peer_limit(infinity) ->
    ok;
set_peer_limit(MaxFieldSection) ->
    _ = put(?PEER_LIMIT_KEY, MaxFieldSection),
    ok.

-doc false.
-spec emit_handler_response(pid(), non_neg_integer(), module(), roadrunner_handler:response()) ->
    roadrunner_http:status() | {unread, term()}.
emit_handler_response(Conn, StreamId, _Handler, {websocket, _, _}) ->
    emit_501(Conn, StreamId);
emit_handler_response(Conn, StreamId, _Handler, {websocket, _, _, _}) ->
    emit_501(Conn, StreamId);
emit_handler_response(Conn, StreamId, Handler, Response) ->
    {Status, Headers} = status_headers(Response),
    Fields = field_section(Status, Headers),
    case fits_peer_limit(Fields, get(?PEER_LIMIT_KEY)) of
        true ->
            case emit(Conn, StreamId, Handler, Response, Fields) of
                ok -> Status;
                {unread, _} = Unread -> Unread
            end;
        false ->
            over_peer_limit(Conn, StreamId, Handler, Fields)
    end.

%% RFC 9114 §4.2.2: the client will likely refuse a header section over its
%% SETTINGS_MAX_FIELD_SECTION_SIZE. Nothing is sent yet, so answer 500, as
%% for an unsafe header; only the sizes are logged, never the fields, and
%% as an error only for a usual limit
%% (`roadrunner_stream_worker:log_over_limit/2`).
-spec over_peer_limit(pid(), non_neg_integer(), module(), roadrunner_http:headers()) -> 500.
over_peer_limit(Conn, StreamId, Handler, Fields) ->
    Answer = field_section(500, []),
    ok = check_own_answer(Answer),
    ok = roadrunner_stream_worker:log_over_limit(
        #{
            msg => "roadrunner h3 response headers exceed the client's limit",
            handler => Handler,
            size => roadrunner_http:header_list_size(Fields)
        },
        get(?PEER_LIMIT_KEY)
    ),
    ok = send_fields(Conn, StreamId, Answer, ~""),
    500.

%% An interim 1xx for `roadrunner_send:inform/3`: a HEADERS frame ahead of
%% the final response's (RFC 9114 §4.1). Not sent when over the client's
%% field section limit.
-doc false.
-spec send_interim(pid(), non_neg_integer(), roadrunner_http:status(), roadrunner_http:headers()) ->
    ok | {error, term()}.
send_interim(Conn, StreamId, Status, Headers) ->
    Fields = field_section(Status, Headers),
    case fits_peer_limit(Fields, get(?PEER_LIMIT_KEY)) of
        true ->
            roadrunner_crash_log:wrote(send_data(Conn, StreamId, header_frame(Fields), false));
        false ->
            {error, field_section_too_large}
    end.

%% The head of a `roadrunner_send:stream/3` response, with the status
%% sent: answered 500 instead when over the client's field section limit.
-doc false.
-spec start_stream(
    pid(), non_neg_integer(), module(), roadrunner_http:status(), roadrunner_http:headers()
) ->
    {{ok, roadrunner_handler:send_fun()} | {error, term()}, roadrunner_http:status()}.
start_stream(Conn, StreamId, Handler, Status, Headers) ->
    Fields = field_section(Status, Headers),
    case fits_peer_limit(Fields, get(?PEER_LIMIT_KEY)) of
        true ->
            Result = roadrunner_crash_log:wrote(
                send_data(Conn, StreamId, header_frame(Fields), false)
            ),
            Send = fun(Data, FinFlag) -> stream_send(Conn, StreamId, Data, FinFlag) end,
            {roadrunner_send_writer:started(Result, Send), Status};
        false ->
            {{error, field_section_too_large}, over_peer_limit(Conn, StreamId, Handler, Fields)}
    end.

%% A complete response with trailers, for a `{send, ...}` fun that has all of
%% it at once: one write with the stream's FIN, that nothing waits for, where
%% its headers, body and trailers each sent on their own take three calls to
%% the connection. Answered 500 instead when the headers are over the
%% client's limit; trailers over it end the worker with nothing sent
%% (`check_trailers/1`).
-doc false.
-spec send_with_trailers(
    pid(),
    non_neg_integer(),
    module(),
    roadrunner_http:status(),
    roadrunner_http:headers(),
    iodata(),
    roadrunner_http:headers()
) -> roadrunner_http:status().
send_with_trailers(Conn, StreamId, Handler, Status, Headers, Body, Trailers) ->
    WireTrailers = roadrunner_http:strip_connection_specific_fields_safe(Trailers),
    Fields = field_section(Status, Headers),
    case fits_peer_limit(Fields, get(?PEER_LIMIT_KEY)) of
        true ->
            ok = check_trailers(WireTrailers),
            ok = roadrunner_quic:send_final(Conn, StreamId, [
                header_frame(Fields),
                roadrunner_quic_h3_frame:encode_data(Body, iolist_size(Body)),
                header_frame(WireTrailers)
            ]),
            Status;
        false ->
            over_peer_limit(Conn, StreamId, Handler, Fields)
    end.

-spec status_headers(roadrunner_handler:response()) ->
    {roadrunner_http:status(), roadrunner_http:headers()}.
status_headers({stream, Status, Headers, _Fun}) -> {Status, Headers};
status_headers({sendfile, Status, Headers, _Spec}) -> {Status, Headers};
status_headers({loop, Status, Headers, _State}) -> {Status, Headers};
status_headers({Status, Headers, _Body}) -> {Status, Headers}.

%% Send a handler response whose field section is already built and
%% within the client's limit.
-spec emit(
    pid(), non_neg_integer(), module(), roadrunner_handler:response(), roadrunner_http:headers()
) -> ok | {unread, term()}.
emit(Conn, StreamId, _Handler, {stream, _Status, _Headers, Fun}, Fields) ->
    send_stream(Conn, StreamId, Fields, Fun);
emit(Conn, StreamId, _Handler, {sendfile, _Status, _Headers, Spec}, Fields) ->
    send_sendfile(Conn, StreamId, Fields, Spec);
emit(Conn, StreamId, Handler, {loop, _Status, _Headers, State}, Fields) ->
    send_loop(Conn, StreamId, Fields, Handler, State);
emit(Conn, StreamId, _Handler, {_Status, _Headers, Body}, Fields) ->
    send_fields(Conn, StreamId, Fields, Body).

%% Whether a field section fits the client's SETTINGS_MAX_FIELD_SECTION_SIZE
%% (RFC 9114 §4.2.2, sized by `roadrunner_http:fits_header_list_size/2`);
%% `undefined` is no limit, and is not even sized.
-spec fits_peer_limit(roadrunner_http:headers(), non_neg_integer() | undefined) -> boolean().
fits_peer_limit(_Fields, undefined) ->
    true;
fits_peer_limit(Fields, MaxFieldSection) ->
    roadrunner_http:fits_header_list_size(Fields, MaxFieldSection).

%% A client whose header limit is under even the server's own short answers
%% (404, 500, ...) can be told nothing: exit, so the conn loop resets the
%% stream. The client asked for that, so it is no crash to report, and
%% nothing is logged for it, or any client could fill the log.
-spec check_own_answer(roadrunner_http:headers()) -> ok.
check_own_answer(Fields) ->
    case fits_peer_limit(Fields, get(?PEER_LIMIT_KEY)) of
        true -> ok;
        false -> exit(field_section_too_large)
    end.

%% Trailers the client will likely refuse come after the handler's status:
%% exit, so the conn loop resets the stream. The client set the limit, so
%% this is no crash to report; it is logged as headers over it are.
-spec check_trailers(roadrunner_http:headers()) -> ok.
check_trailers(Trailers) ->
    Limit = get(?PEER_LIMIT_KEY),
    case fits_peer_limit(Trailers, Limit) of
        true ->
            ok;
        false ->
            ok = roadrunner_stream_worker:log_over_limit(
                #{
                    msg => "roadrunner h3 response trailers exceed the client's limit",
                    size => roadrunner_http:header_list_size(Trailers)
                },
                Limit
            ),
            exit(field_section_too_large)
    end.

%% The `websocket` response shape is not yet wired for HTTP/3 (it needs
%% Extended CONNECT, RFC 9220); until then it answers 501, mirroring how
%% h2 answers 501 for it, also from `roadrunner_send:websocket/4`. The
%% buffered / stream / sendfile / loop / send shapes are supported.
-spec emit_501(pid(), non_neg_integer()) -> 501.
emit_501(Conn, StreamId) ->
    ok = send_own_answer(Conn, StreamId, 501, []),
    501.

%% The server's own answers, whose head is all of them. Only a worker holds the
%% client's header limit, so it is checked here for the worker's (404, 413, 500,
%% ...) and not for the conn loop's (413, 431, 429, ...), whose few fixed fields
%% come to under 200 bytes. A handler's response is checked before it gets to
%% `send_fields/4`.
-spec send_own_answer(
    pid(), non_neg_integer(), roadrunner_http:status(), roadrunner_http:headers()
) -> ok.
send_own_answer(Conn, StreamId, Status, Headers) ->
    Fields = field_section(Status, Headers),
    ok = check_own_answer(Fields),
    send_fields(Conn, StreamId, Fields, ~"").

%% Encode the response as a HEADERS frame (QPACK-encoded `:status` +
%% the handler's headers) followed by a single DATA frame, and write
%% both in one `roadrunner_quic:send_final/3` with the stream's FIN. A
%% header-only response (empty body) sends just the HEADERS frame with FIN.
%%
%% Every caller sends this as the stream's final response and then exits
%% (or, in the conn loop, drops the stream), so there is nothing left to
%% back-pressure: the write goes one way and the worker does not wait for
%% the connection to take it. That saves the reply and the worker wake-up
%% per request. The frames are encoded here, so a handler's non-iodata body
%% crashes in this worker and ends just its stream, never the
%% connection.
-spec send_fields(pid(), non_neg_integer(), roadrunner_http:headers(), iodata()) -> ok.
send_fields(Conn, StreamId, Fields, Body) ->
    HeadersFrame = header_frame(Fields),
    Frames =
        case iolist_size(Body) of
            0 -> HeadersFrame;
            BodyLen -> [HeadersFrame, roadrunner_quic_h3_frame:encode_data(Body, BodyLen)]
        end,
    %% If the peer closed between its request and our response, the
    %% connection is draining and drops the write; the worker exits and the
    %% conn loop cleans up the stream either way.
    roadrunner_quic:send_final(Conn, StreamId, Frames).

%% `{stream, ...}` response: HEADERS (no FIN), then the handler's fun
%% emits DATA chunks through a `Send/2` callback, then the stream FIN.
%% `Send(Data, nofin | fin | {fin, Trailers})` is the protocol-agnostic
%% contract shared with h1/h2 (see `roadrunner_stream_response` /
%% `roadrunner_http2_stream_response`); if the fun returns without a
%% fin variant we close the stream so the peer never sees it half-open.
%% The worker writes straight to the QUIC stream — response headers are
%% QPACK-encoded static-only (no encoder state shared with the conn) and
%% QUIC streams are independent, so no conn round-trip (unlike h2).
-spec send_stream(
    pid(), non_neg_integer(), roadrunner_http:headers(), roadrunner_handler:stream_fun()
) -> ok.
send_stream(Conn, StreamId, Fields, Fun) ->
    _ = send_data(Conn, StreamId, header_frame(Fields), false),
    erase(?FIN_KEY),
    Send = fun(Data, FinFlag) -> stream_send(Conn, StreamId, Data, FinFlag) end,
    _ = handler_code(fun() -> Fun(Send) end),
    erase(?FIN_KEY) =:= true orelse stream_send(Conn, StreamId, <<>>, fin),
    ok.

%% Run handler code that writes to the stream after its HEADERS. A stream
%% fun or loop handler can end the worker with `exit(normal)` (a loop
%% worker stopped by `sys:terminate/2` does too) before the stream's FIN,
%% and the conn loop drops a stream whose worker exits normally without
%% resetting it, which would leave the client waiting on a stream that
%% never ends. Such an exit becomes an abnormal one, so the conn loop
%% resets the stream (H3_INTERNAL_ERROR); once the FIN is out the response
%% is complete and the exit stays normal.
-spec handler_code(fun(() -> T)) -> T.
handler_code(Fun) ->
    try
        Fun()
    catch
        exit:normal ->
            case get(?FIN_KEY) of
                true -> exit(normal);
                _ -> exit(unfinished_response)
            end
    end.

%% Write on the stream, waiting until the bytes are out. A write cut off as
%% the client granted no credit for all of `send_stall_timeout` leaves that
%% in the mailbox, as the connection loop's own word of it may come later: a
%% gRPC call says why it ended by it. As on HTTP/2
%% (`roadrunner_http2_worker_sync:sync/2`), the caller gets the error of any
%% reset.
-spec send_data(pid(), non_neg_integer(), iodata(), boolean()) -> ok | {error, term()}.
send_data(Conn, StreamId, IoData, Fin) ->
    case roadrunner_quic:send_data(Conn, StreamId, IoData, Fin) of
        {error, stalled} ->
            _ = self() ! {roadrunner_stream_reset, StreamId, send_stall},
            {error, closed};
        Result ->
            Result
    end.

%% One `Send/2` emission. Empty `nofin` data is a no-op (matches the
%% h1/h2 contract); `fin` / `{fin, Trailers}` carry the stream FIN, the
%% trailers riding a closing HEADERS frame after the DATA (RFC 9114 §4.1).
-spec stream_send(
    pid(), non_neg_integer(), iodata(), nofin | fin | {fin, roadrunner_http:headers()}
) -> ok | {error, term()}.
stream_send(Conn, StreamId, Data, nofin) ->
    case iolist_size(Data) of
        0 ->
            ok;
        Len ->
            Frame = roadrunner_quic_h3_frame:encode_data(Data, Len),
            wrote(get(?FIN_KEY), send_data(Conn, StreamId, Frame, false))
    end;
stream_send(Conn, StreamId, Data, fin) ->
    Ended = put(?FIN_KEY, true),
    Frame = roadrunner_quic_h3_frame:encode_data(Data, iolist_size(Data)),
    wrote(Ended, send_data(Conn, StreamId, Frame, true));
stream_send(Conn, StreamId, Data, {fin, Trailers}) ->
    %% Trailers go out after the status + body, so an injected one cannot
    %% become a 500. One pass crashes on the RFC 9110 §5.5 check (so the conn
    %% loop resets the stream and the malformed bytes never reach the client,
    %% the same cut-off h1 does for chunked trailers) and strips the
    %% connection-specific fields RFC 9114 §4.2 forbids, matching the header
    %% path. The crash must happen before `?FIN_KEY` is set, so run it first,
    %% and so must the one for trailers over the client's header limit
    %% (RFC 9114 §4.2.2), which cannot become a 500 either.
    Stripped = roadrunner_http:strip_connection_specific_fields_safe(Trailers),
    ok = check_trailers(Stripped),
    Ended = put(?FIN_KEY, true),
    Frames = [
        roadrunner_quic_h3_frame:encode_data(Data, iolist_size(Data)), header_frame(Stripped)
    ],
    wrote(Ended, send_data(Conn, StreamId, Frames, true)).

%% A write fails as well when the response has ended before (`?FIN_KEY`): then the
%% client is not what is wrong.
-spec wrote(Ended :: true | undefined, Result) -> Result when Result :: ok | {error, term()}.
wrote(true, Result) -> Result;
wrote(undefined, Result) -> roadrunner_crash_log:wrote(Result).

%% `{sendfile, ...}` response. A small part goes out as any whole response
%% does: one message for the headers and the data, and nothing to wait for. When
%% the file cannot be read, nothing is sent.
-doc false.
-spec send_sendfile(
    pid(), non_neg_integer(), roadrunner_http:headers(), roadrunner_handler:sendfile_spec()
) -> ok | {unread, term()}.
send_sendfile(Conn, StreamId, Fields, {File, Offset, Length} = Spec) ->
    case roadrunner_transport:small_part(File, Offset, Length) of
        {ok, Part} -> send_fields(Conn, StreamId, Fields, Part);
        large -> send_large_part(Conn, StreamId, Fields, Spec);
        {error, Reason} -> {unread, Reason}
    end.

%% There is no kernel sendfile over QUIC (the stream bytes are encrypted), so
%% read the file in chunks and feed the streaming machinery, mirroring the h2
%% sendfile path. The file is opened and positioned before the HEADERS, so
%% nothing is sent when that fails; a read failing after them crashes the
%% worker, mid-response.
-spec send_large_part(
    pid(), non_neg_integer(), roadrunner_http:headers(), roadrunner_handler:sendfile_spec()
) -> ok | {unread, term()}.
send_large_part(Conn, StreamId, Fields, {File, Offset, Length}) ->
    case roadrunner_transport:open_at(File, Offset) of
        {ok, IoDev} ->
            try
                send_stream(Conn, StreamId, Fields, fun(Send) ->
                    sendfile_loop(IoDev, Length, Send)
                end)
            after
                _ = file:close(IoDev)
            end;
        {error, Reason} ->
            {unread, Reason}
    end.

%% Stream `Length` bytes from the open file as DATA chunks, FIN on the
%% last.
-spec sendfile_loop(file:io_device(), pos_integer(), roadrunner_handler:send_fun()) -> ok.
sendfile_loop(IoDev, Remaining, Send) ->
    {ok, Bin} = file:read(IoDev, min(Remaining, ?SENDFILE_CHUNK_SIZE)),
    case Remaining - byte_size(Bin) of
        0 ->
            _ = Send(Bin, fin),
            ok;
        NextRemaining ->
            %% Stop if the chunk could not be sent (the stream was reset /
            %% the conn closed). Continuing would re-`Push` to a gone stream,
            %% which the conn would recreate — read the rest only while the
            %% wire is live.
            case Send(Bin, nofin) of
                ok -> sendfile_loop(IoDev, NextRemaining, Send);
                {error, _} -> ok
            end
    end.

%% `{loop, ...}` response: HEADERS (no FIN), then a message-receive loop
%% dispatching each non-OTP message through the handler's
%% `handle_info/3` with a `Push` callback that emits a DATA frame; FIN
%% on `{stop, _}`. Runs in the per-stream worker, so a handler's
%% `self() ! Msg` / `register/2` from `handle/1` works (the worker IS
%% the dispatch process). Mirrors `roadrunner_http2_loop_response`,
%% listener drain included: the conn loop passes `{roadrunner_drain, _}`
%% on to the worker and the catch-all hands it to `handle_info/3`.
-spec send_loop(pid(), non_neg_integer(), roadrunner_http:headers(), module(), term()) -> ok.
send_loop(Conn, StreamId, Fields, Handler, State) ->
    _ = send_data(Conn, StreamId, header_frame(Fields), false),
    %% Monitor the conn so an idle loop worker (blocked in `info_loop`)
    %% does not leak once the conn is gone: its `'DOWN'` becomes a
    %% `{roadrunner_disconnect, conn_down}` for the handler. The monitor
    %% fires when the QUIC connection process exits (promptly on a
    %% force-close / abort, or after its drain timeout on a graceful
    %% close).
    _ = monitor(process, Conn),
    Push = fun(Data) -> loop_push(Conn, StreamId, Data) end,
    handler_code(fun() -> info_loop(Conn, StreamId, Handler, Push, State) end).

%% The conn's `'DOWN'` and a `{roadrunner_stream_reset, _, _}` (routed
%% by the conn loop on RESET_STREAM or STOP_SENDING) each deliver one final
%% `{roadrunner_disconnect, _}` to the handler and end the loop. OTP
%% message shapes are answered via `roadrunner_loop_sys` rather than
%% surfacing in `handle_info/3`: `sys:get_state/1` & friends work and a
%% `gen_server:call/2,3` against the worker gets `{error, not_supported}`
%% instead of hanging (see `roadrunner_loop_response` for the full
%% contract); any other message is the handler's.
-spec info_loop(pid(), non_neg_integer(), module(), roadrunner_handler:push_fun(), term()) -> ok.
info_loop(Conn, StreamId, Handler, Push, State) ->
    receive
        {'DOWN', _MonRef, process, Conn, _Reason} ->
            %% Connection gone — give the handler its disconnect and stop.
            deliver_disconnect(Handler, Push, State, conn_down);
        {roadrunner_stream_reset, StreamId, _Why} ->
            %% The conn loop routed a peer RESET_STREAM for this stream
            %% (RFC 9114 §4.1). Hand the handler the disconnect and stop;
            %% no FIN frame — the stream is gone.
            deliver_disconnect(Handler, Push, State, reset);
        {system, From, Req} ->
            Resume = fun(S) -> info_loop(Conn, StreamId, Handler, Push, S) end,
            roadrunner_loop_sys:handle_system(Req, From, State, Resume);
        {'$gen_call', From, _} ->
            ok = roadrunner_loop_sys:gen_call_unsupported(From),
            info_loop(Conn, StreamId, Handler, Push, State);
        {'$gen_cast', _} ->
            info_loop(Conn, StreamId, Handler, Push, State);
        Info ->
            case Handler:handle_info(Info, Push, State) of
                {ok, NewState} ->
                    info_loop(Conn, StreamId, Handler, Push, NewState);
                {stop, _NewState} ->
                    %% Close the stream with an empty DATA frame + FIN. A
                    %% connection gone by now has nothing to finish: the loop
                    %% ends as it would have.
                    _ =
                        try
                            send_data(
                                Conn, StreamId, roadrunner_quic_h3_frame:encode_data(<<>>, 0), true
                            )
                        catch
                            exit:{quic_conn_down, _} -> ok
                        end,
                    ok
            end
    end.

%% Hand the handler one final `{roadrunner_disconnect, Reason}` so it can
%% drop subscriptions / stop work, then end the loop. The stream/conn is
%% gone: we neither emit the FIN frame nor honour the return.
-spec deliver_disconnect(module(), roadrunner_handler:push_fun(), term(), reset | conn_down) -> ok.
deliver_disconnect(Handler, Push, State, Reason) ->
    _ = Handler:handle_info({roadrunner_disconnect, Reason}, Push, State),
    ok.

%% Push handed to the loop handler: empty data is a no-op (matches the
%% h1/h2 contract), non-empty ships as one DATA frame (no FIN). A push once
%% the connection is gone (from the handler's
%% `{roadrunner_disconnect, conn_down}`, or one that races the close)
%% returns `{error, closed}`, as on a closed HTTP/1.1 socket, instead of
%% exiting the worker. The loop still learns of the close from its own
%% monitor of the connection.
-spec loop_push(pid(), non_neg_integer(), iodata()) -> ok | {error, term()}.
loop_push(Conn, StreamId, Data) ->
    case iolist_size(Data) of
        0 ->
            ok;
        Len ->
            Frame = roadrunner_quic_h3_frame:encode_data(Data, Len),
            Result =
                try
                    send_data(Conn, StreamId, Frame, false)
                catch
                    exit:{quic_conn_down, _} -> {error, closed}
                end,
            roadrunner_crash_log:wrote(Result)
    end.

%% The response field section as sent: `:status` + the handler's headers,
%% with connection-specific fields stripped (RFC 9114 §4.2 — h3 MUST NOT
%% generate them) and the auto-injected `Date` (RFC 9110 §6.6.1) added.
%% Its size is what the client's SETTINGS_MAX_FIELD_SECTION_SIZE bounds.
-spec field_section(roadrunner_http:status(), roadrunner_http:headers()) ->
    roadrunner_http:headers().
field_section(Status, Headers) ->
    Stripped = roadrunner_http:strip_connection_specific_fields(Headers),
    [{~":status", integer_to_binary(Status)} | roadrunner_http:with_date(Stripped)].

%% A HEADERS frame carrying a field section, QPACK-encoded.
-spec header_frame(roadrunner_http:headers()) -> iolist().
header_frame(Fields) ->
    roadrunner_quic_h3_frame:encode_headers(roadrunner_qpack:encode(Fields)).
