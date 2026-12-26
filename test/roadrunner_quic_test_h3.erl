-module(roadrunner_quic_test_h3).
-moduledoc false.

%% In-test native HTTP/3 client over roadrunner_quic_test_conn: opens the
%% client control stream and sends SETTINGS (RFC 9114 §6.2.1), then issues
%% requests on client-initiated bidirectional streams (QPACK-encoded HEADERS
%% plus optional DATA) and collects the response. The h3 framing is the
%% production roadrunner_quic_h3_frame + roadrunner_qpack (static table only,
%% both directions). The connection delivers received stream data to this
%% module's caller (the connection owner), so connect/2 and the request calls
%% run in the same process.
%%
%% Both a synchronous surface (get/post/request, which return the whole
%% response) and the dep-shaped split surface (open_request -> stream id,
%% send_data, collect) are offered, so a test can interleave work between the
%% request and the response.

-export([connect/2, connect/3, close/1]).
-export([get/2, post/3, request/3]).
-export([
    open_request/2, open_request/3,
    send_data/4,
    collect/2,
    collect_all/2,
    cancel/2,
    get_peer_settings/1,
    decode_frame/1
]).
-export([grant_stream_credit/3]).

-define(COLLECT_TIMEOUT, 5000).
%% RFC 9114 §8.1 H3_REQUEST_CANCELLED.
-define(H3_REQUEST_CANCELLED, 16#010C).

%% =============================================================================
%% Connection
%% =============================================================================

-doc """
Connect to the native HTTP/3 server and set up the client control stream
with a SETTINGS frame. Returns the underlying connection handle.
""".
-spec connect(inet:ip_address() | inet:hostname(), inet:port_number()) ->
    {ok, pid()} | {error, term()}.
connect(Host, Port) ->
    connect(Host, Port, #{}).

-doc """
As `connect/2` but with `Opts` passed to the underlying QUIC connection
(e.g. `stream_window => N` to advertise a small per-stream window).
`h3_settings => Map` adds to the SETTINGS the client sends (e.g.
`#{max_field_section_size => N}` to limit the server's response headers).
""".
-spec connect(inet:ip_address() | inet:hostname(), inet:port_number(), map()) ->
    {ok, pid()} | {error, term()}.
connect(Host, Port, Opts) ->
    case roadrunner_quic_test_conn:connect(Host, Port, Opts) of
        {ok, Conn} ->
            Control = roadrunner_quic_test_conn:open_uni(Conn),
            ok = roadrunner_quic_test_conn:send(
                Conn, Control, control_with_settings(h3_settings(Opts)), false
            ),
            {ok, Conn};
        {error, _} = Error ->
            Error
    end.

-doc "Grant `StreamId` more send credit (MAX_STREAM_DATA) so a stalled server resumes.".
-spec grant_stream_credit(pid(), non_neg_integer(), non_neg_integer()) -> ok.
grant_stream_credit(Conn, StreamId, MaxStreamData) ->
    roadrunner_quic_test_conn:grant_stream_credit(Conn, StreamId, MaxStreamData).

-doc "Close the connection.".
-spec close(pid()) -> ok.
close(Conn) ->
    roadrunner_quic_test_conn:close(Conn).

%% =============================================================================
%% Requests
%% =============================================================================

-doc "Issue a GET and collect the response as `{Status, Headers, Body}`.".
-spec get(pid(), binary()) -> response() | timeout | {error, term()}.
get(Conn, Path) ->
    request(Conn, headers(~"GET", Path), <<>>).

-doc "Issue a POST with `Body` and collect the response as `{Status, Headers, Body}`.".
-spec post(pid(), binary(), binary()) -> response() | timeout | {error, term()}.
post(Conn, Path, Body) ->
    request(Conn, headers(~"POST", Path), Body).

-doc """
Issue a request with the given full header list (pseudo-headers included)
and body, collecting the response. An empty body finishes the stream on the
HEADERS frame; a non-empty body finishes on the trailing DATA. A server that
closes the connection, even while the body is still going out, ends it as
it ends `collect/2`. A body that waits for credit when the connection
closes, or would wait after it, ends it at once: with what `collect/2`
would return, or with `{error, closed}` when no `quic_test_closed` is left
for it (the client's own close while the body waits, or one the test
took). A body still waiting for credit after 5 s ends it with
`{error, timeout}`.
""".
-spec request(pid(), headers(), binary()) -> response() | timeout | {error, term()}.
request(Conn, Headers, <<>>) ->
    {ok, StreamId} = open_request(Conn, Headers),
    collect(Conn, StreamId);
request(Conn, Headers, Body) ->
    {ok, StreamId} = open_request(Conn, Headers, false),
    case send_data(Conn, StreamId, Body, true) of
        ok -> collect(Conn, StreamId);
        {error, closed} -> collect_closed(Conn, StreamId);
        {error, timeout} = Error -> Error
    end.

%% The body's send failed for a closed connection. The client process hands
%% the owner the stream's data and the server's close before it answers the
%% send, so whatever came of the request is already in the mailbox: the
%% response, the close, or neither (the client closed it, or the test took
%% the close).
-spec collect_closed(pid(), non_neg_integer()) -> response() | {error, term()}.
collect_closed(Conn, StreamId) ->
    case collect(Conn, StreamId, <<>>, 0) of
        timeout -> {error, closed};
        Result -> Result
    end.

-doc "Open a request stream and send its HEADERS, finishing the stream.".
-spec open_request(pid(), headers()) -> {ok, non_neg_integer()}.
open_request(Conn, Headers) ->
    open_request(Conn, Headers, true).

-doc "Open a request stream and send its HEADERS, finishing the stream when `EndStream`.".
-spec open_request(pid(), headers(), boolean()) -> {ok, non_neg_integer()}.
open_request(Conn, Headers, EndStream) ->
    StreamId = roadrunner_quic_test_conn:open_bidi(Conn),
    Frame = roadrunner_quic_h3_frame:encode_headers(roadrunner_qpack:encode(Headers)),
    ok = roadrunner_quic_test_conn:send(Conn, StreamId, iolist_to_binary(Frame), EndStream),
    {ok, StreamId}.

-doc """
Send a DATA frame on a request stream, with the FIN bit when `Fin`. Past the
server's flow-control credit the rest of the frame waits for more, so this
returns once all of it is sent, as `roadrunner_quic_test_conn:send/4` does.
""".
-spec send_data(pid(), non_neg_integer(), binary(), boolean()) ->
    ok | {error, timeout | closed}.
send_data(Conn, StreamId, Data, Fin) ->
    Frame = roadrunner_quic_h3_frame:encode_data(Data),
    roadrunner_quic_test_conn:send(Conn, StreamId, iolist_to_binary(Frame), Fin).

-doc "Cancel a request: RESET_STREAM + STOP_SENDING with H3_REQUEST_CANCELLED.".
-spec cancel(pid(), non_neg_integer()) -> ok.
cancel(Conn, StreamId) ->
    ok = roadrunner_quic_test_conn:reset_stream(Conn, StreamId, ?H3_REQUEST_CANCELLED),
    ok = roadrunner_quic_test_conn:stop_sending(Conn, StreamId, ?H3_REQUEST_CANCELLED).

-doc """
Collect the response on `StreamId`: accumulate its bytes until FIN, then
decode the h3 response. Returns `{error, {stream_reset, Code}}` if the server
resets the stream, `{error, {closed, Code}}` if it closes the connection
first, and `timeout` once 5 s pass with nothing new on the stream. The
close goes back to the end of the mailbox, so every later wait on the
connection ends with it too, and a test can still receive it. Stream data
for other streams stays in the mailbox.
""".
-spec collect(pid(), non_neg_integer()) -> response() | timeout | {error, term()}.
collect(Conn, StreamId) ->
    collect(Conn, StreamId, <<>>, ?COLLECT_TIMEOUT).

-doc """
Collect the response on `StreamId` as `{HeaderBlocks, Body}`: every
HEADERS frame decoded, in order (the response headers, then any trailers),
and the DATA bytes. A reset stream, a closed connection and a timeout end
it as they end `collect/2`.
""".
-spec collect_all(pid(), non_neg_integer()) -> {[headers()], binary()} | timeout | {error, term()}.
collect_all(Conn, StreamId) ->
    case collect_bytes(Conn, StreamId, <<>>) of
        {ok, Bytes} ->
            Frames = decode_frames(Bytes),
            Blocks = [
                begin
                    {ok, Headers} = roadrunner_qpack:decode(Block),
                    Headers
                end
             || {headers, Block} <- Frames
            ],
            {Blocks, response_body(Frames)};
        Other ->
            Other
    end.

collect_bytes(Conn, StreamId, Acc) ->
    receive
        {quic_test_stream, Conn, StreamId, Data, true} ->
            {ok, <<Acc/binary, Data/binary>>};
        {quic_test_stream, Conn, StreamId, Data, false} ->
            collect_bytes(Conn, StreamId, <<Acc/binary, Data/binary>>);
        {quic_test_stream_reset, Conn, StreamId, ErrorCode} ->
            {error, {stream_reset, ErrorCode}};
        {quic_test_closed, Conn, ErrorCode} ->
            closed(Conn, ErrorCode)
    after ?COLLECT_TIMEOUT ->
        timeout
    end.

%% =============================================================================
%% Peer settings
%% =============================================================================

-doc """
Read the server's SETTINGS off its control stream (the server unidirectional
stream whose type prefix is `control`) and return the decoded settings map,
`{error, {closed, Code}}` if the server closes the connection first (the
close goes back to the end of the mailbox, as for `collect/2`), or `#{}`
once 5 s pass with nothing new on the server's unidirectional streams.
""".
-spec get_peer_settings(pid()) -> map() | {error, {closed, non_neg_integer()}}.
get_peer_settings(Conn) ->
    receive
        {quic_test_stream, Conn, StreamId, Data, _Fin} when StreamId rem 4 =:= 3 ->
            case control_settings(Data) of
                {ok, Settings} -> Settings;
                more -> get_peer_settings(Conn)
            end;
        {quic_test_closed, Conn, ErrorCode} ->
            closed(Conn, ErrorCode)
    after ?COLLECT_TIMEOUT ->
        #{}
    end.

%% =============================================================================
%% Internal
%% =============================================================================

-type headers() :: [{binary(), binary()}].
-type response() :: {non_neg_integer(), headers(), binary()}.

-spec collect(pid(), non_neg_integer(), binary(), timeout()) ->
    response() | timeout | {error, term()}.
collect(Conn, StreamId, Acc, Timeout) ->
    receive
        {quic_test_stream, Conn, StreamId, Data, true} ->
            decode_response(<<Acc/binary, Data/binary>>);
        {quic_test_stream, Conn, StreamId, Data, false} ->
            collect(Conn, StreamId, <<Acc/binary, Data/binary>>, Timeout);
        {quic_test_stream_reset, Conn, StreamId, ErrorCode} ->
            {error, {stream_reset, ErrorCode}};
        {quic_test_closed, Conn, ErrorCode} ->
            closed(Conn, ErrorCode)
    after Timeout ->
        timeout
    end.

%% The server closed the connection with `ErrorCode`: the close goes back to
%% the end of the mailbox, so every later wait on the connection ends with
%% it too.
-spec closed(pid(), non_neg_integer()) -> {error, {closed, non_neg_integer()}}.
closed(Conn, ErrorCode) ->
    _ = self() ! {quic_test_closed, Conn, ErrorCode},
    {error, {closed, ErrorCode}}.

-spec decode_response(binary()) -> response().
decode_response(Bytes) ->
    Frames = decode_frames(Bytes),
    {ok, Headers} = roadrunner_qpack:decode(first_headers_block(Frames)),
    {status(Headers), Headers, response_body(Frames)}.

-spec decode_frames(binary()) -> [tuple()].
decode_frames(<<>>) ->
    [];
decode_frames(Bytes) ->
    {ok, Frame, Rest} = decode_frame(Bytes),
    [Frame | decode_frames(Rest)].

-spec first_headers_block([tuple()]) -> binary().
first_headers_block([{headers, Block} | _]) -> Block;
first_headers_block([_ | Rest]) -> first_headers_block(Rest).

-spec response_body([tuple()]) -> binary().
response_body(Frames) ->
    iolist_to_binary([Data || {data, Data} <- Frames]).

-spec status(headers()) -> non_neg_integer().
status(Headers) ->
    {~":status", Value} = lists:keyfind(~":status", 1, Headers),
    binary_to_integer(Value).

%% The first frame of the bytes a test has collected, whole: `more` until all
%% of it is there.
-spec decode_frame(binary()) ->
    {ok, roadrunner_quic_h3_frame:frame(), Rest :: binary()}
    | {more, roadrunner_quic_h3_frame:partial()}
    | {error, term()}.
decode_frame(Bytes) ->
    case roadrunner_quic_h3_frame:read(Bytes, <<>>, infinity) of
        {ok, Frame, Rest, <<>>} -> {ok, Frame, Rest};
        {ok, _Cut, _Rest, Partial} -> {more, Partial};
        MoreOrError -> MoreOrError
    end.

%% The SETTINGS map from a control stream's bytes (its `control` type prefix
%% then a SETTINGS frame), or `more` when the bytes are not the control stream.
-spec control_settings(binary()) -> {ok, map()} | more.
control_settings(Data) ->
    case roadrunner_quic_h3_frame:decode_stream_type(Data) of
        {ok, control, Rest} ->
            case decode_frame(Rest) of
                {ok, {settings, Settings}, _} -> {ok, Settings};
                _ -> more
            end;
        _ ->
            more
    end.

%% The extra SETTINGS a test asked the client to send.
-spec h3_settings(map()) -> map().
h3_settings(#{h3_settings := Settings}) -> Settings;
h3_settings(_Opts) -> #{}.

%% The control stream-type prefix followed by a SETTINGS frame (RFC 9114
%% §6.2.1 / §7.2.4); static-table-only QPACK advertises a zero table capacity.
-spec control_with_settings(map()) -> binary().
control_with_settings(Settings) ->
    iolist_to_binary([
        roadrunner_quic_h3_frame:encode_stream_type(control),
        roadrunner_quic_h3_frame:encode_settings(Settings#{qpack_max_table_capacity => 0})
    ]).

-spec headers(binary(), binary()) -> headers().
headers(Method, Path) ->
    [
        {~":method", Method},
        {~":scheme", ~"https"},
        {~":authority", ~"localhost"},
        {~":path", Path}
    ].
