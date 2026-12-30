-module(roadrunner_stream_response).
-moduledoc false.

%% Per-connection `{stream, ...}` response — chunked Transfer-Encoding, but for an
%% HTTP/1.0 client.
%%
%% Called by `roadrunner_conn_loop:dispatch_response/4` after a handler returns
%% `{stream, Status, Headers, Fun}`. Writes the status line + chunked
%% headers, then calls the user's `Fun(Send)` with a `Send/2` callback
%% that frames each emission as one chunk on the wire.
%%
%% `Send(Data, FinFlag)` — `FinFlag` is one of:
%% - `nofin` — write `Data` as one chunk; expect more.
%% - `fin` — write `Data` as one chunk, then the size-0 terminator.
%% - `{fin, Trailers}` — same as `fin` but the terminator is followed
%%   by serialized trailer headers (RFC 9112 §7.1.2).
%%
%% Empty data is special-cased: `Send(<<>>, nofin)` is a no-op (a
%% zero-length chunk encodes as `0\r\n\r\n`, the chunked terminator,
%% which would prematurely end the response).
%%
%% A fun that returns without a `fin` gets the size-0 terminator written
%% for it, so the client sees a complete chunked body (as HTTP/2 and
%% HTTP/3 end such a stream) instead of one the close cuts short.
%%
%% An HTTP/1.0 client gets the data as it is, and the end of the connection ends
%% the body. There is no place for trailers then.
%%
%% No process spawn — runs in the conn process.

-export([framing/2, head/3, run/4, start/3]).
%% Shared with `roadrunner_loop_response`'s push.
-export([chunk_or_empty/1]).

-export_type([framing/0]).

%% Process-dict flag: set once `Send` writes a fin variant. The conn runs
%% one stream response at a time, and `start/3` clears it first.
-define(FIN_KEY, '$roadrunner_stream_fin').

%% How what the handler writes goes out: in chunks, or as it is until the connection
%% closes. `as_given` is a response that has no content (`roadrunner_conn:has_content/2`):
%% in chunks too, with the handler's own headers.
-type framing() :: chunked | raw | as_given.

%% An HTTP/1.0 client must not get chunks, which are a transfer coding (RFC 9112 §6.1).
-doc false.
-spec framing(roadrunner_req:request(), roadrunner_http:status()) -> framing().
framing(#{method := Method, version := Version}, Status) ->
    case roadrunner_conn:has_content(Method, Status) of
        true when Version =:= {1, 0} -> raw;
        true -> chunked;
        false -> as_given
    end.

-doc """
The head for `Status` and the handler's headers, for a stream or a loop
response. Raises, before anything is sent, on a header that cannot go on
the wire (`roadrunner_http1:response/3`).
""".
-spec head(roadrunner_http:status(), roadrunner_http:headers(), framing()) -> iodata().
head(Status, UserHeaders, Framing) ->
    %% A stream response always closes the connection (the conn loop force-
    %% closes once this returns), so advertise it on the wire per RFC 9112
    %% §9.6 — without it a fronting proxy treats the connection as reusable
    %% and can race a request onto a socket we are about to drop.
    Headers = [{~"connection", ~"close"} | unframed(UserHeaders, Framing)],
    roadrunner_http1:response(Status, coded(Headers, Framing), ~"").

%% The handler's headers without those that say how the body is framed, as the server
%% says that itself. A length must not stand beside chunks (RFC 9112 §6.2), and a coding, as
%% in headers passed on from another server, would stand there twice. A response
%% without content keeps its length, that of the content a GET or a 200 would have.
-spec unframed(roadrunner_http:headers(), framing()) -> roadrunner_http:headers().
unframed(Headers, as_given) ->
    Headers;
unframed(Headers, _Framing) ->
    roadrunner_http:without_framing(Headers).

-spec coded(roadrunner_http:headers(), framing()) -> roadrunner_http:headers().
coded(Headers, raw) -> Headers;
coded(Headers, _Chunks) -> [{~"transfer-encoding", ~"chunked"} | Headers].

-doc """
Send the head (`head/3`), then call the user's stream
fun with a `Send/2` callback. Returns once the stream fun returns;
the caller is responsible for closing the connection (stream
responses always return `close` from the conn's keep-alive
decision).
""".
-spec run(roadrunner_transport:socket(), iodata(), roadrunner_handler:stream_fun(), framing()) ->
    ok | {error, term()}.
run(Socket, Head, Fun, Framing) ->
    {_, Send} = start(Socket, Head, Framing),
    _ = Fun(Send),
    _ = erase(?FIN_KEY) =:= true orelse Send(~"", fin),
    ok.

%% Send the head and return the head write's result with
%% the `Send/2` that writes the body: `run/4`'s first half, for a
%% `roadrunner_send:stream/3` call, whose fun goes on after it.
-doc false.
-spec start(roadrunner_transport:socket(), iodata(), framing()) ->
    {ok | {error, term()}, roadrunner_handler:send_fun()}.
start(Socket, Head, Framing) ->
    Result = roadrunner_event:response_send(
        roadrunner_transport:send(Socket, Head, 0), stream_response_head
    ),
    _ = erase(?FIN_KEY),
    {Result, send_fun(Socket, Framing)}.

-spec send_fun(roadrunner_transport:socket(), framing()) -> roadrunner_handler:send_fun().
send_fun(Socket, raw) ->
    fun
        (Data, nofin) ->
            sent(roadrunner_transport:send(Socket, Data, iolist_size(Data)));
        (Data, _Fin) ->
            Ended = put(?FIN_KEY, true),
            wrote(Ended, roadrunner_transport:send(Socket, Data, iolist_size(Data)))
    end;
send_fun(Socket, _Chunks) ->
    fun
        (Data, nofin) ->
            {Frame, Size} = stream_frame(Data, nofin),
            sent(roadrunner_transport:send(Socket, Frame, Size));
        (Data, FinFlag) ->
            Ended = put(?FIN_KEY, true),
            {Frame, Size} = stream_frame(Data, FinFlag),
            wrote(Ended, roadrunner_transport:send(Socket, Frame, Size))
    end.

%% What a piece gave that does not end the response. Only one that failed asks whether
%% the response had ended before, so the others cost nothing more.
-spec sent(Result) -> Result when Result :: ok | {error, term()}.
sent(ok) -> ok;
sent(Failed) -> wrote(get(?FIN_KEY), Failed).

%% `Ended` says whether the response had ended before this write.
-spec wrote(Ended :: true | undefined, Result) -> Result when Result :: ok | {error, term()}.
wrote(true, Result) -> Result;
wrote(undefined, Result) -> roadrunner_crash_log:wrote(Result).

%% Build the wire frame for one chunked-stream emission.
%%
%% **Empty data is special-cased**: a zero-length chunk would encode
%% as `0\r\n\r\n`, which IS the chunked-body terminator — emitting it
%% mid-stream prematurely ends the response. So `Send(<<>>, nofin)`
%% emits nothing, `Send(<<>>, fin)` emits just the terminator (no
%% leading chunk), and `Send(<<>>, {fin, Trailers})` emits just the
%% terminator + trailers.
%%
%% Returns the frame with the size of `Data`, which the send uses to
%% decide whether to slice it (`roadrunner_transport:send/3`).
-spec stream_frame(iodata(), nofin | fin | {fin, roadrunner_http:headers()}) ->
    {iodata(), non_neg_integer()}.
stream_frame(Data, nofin) ->
    chunk_or_empty(Data);
stream_frame(Data, fin) ->
    {Chunk, Size} = chunk_or_empty(Data),
    {[Chunk, ~"0\r\n\r\n"], Size};
stream_frame(Data, {fin, Trailers}) ->
    {Chunk, Size} = chunk_or_empty(Data),
    {[Chunk, ~"0\r\n", encode_trailers(Trailers), ~"\r\n"], Size}.

%% One chunk of `Data` (RFC 9112 §7.1), or nothing for empty data: a
%% zero-length chunk would be the terminator and end the response. With
%% the size of `Data`, so the send does not measure it again.
-doc false.
-spec chunk_or_empty(iodata()) -> {iodata(), non_neg_integer()}.
chunk_or_empty(Data) ->
    case iolist_size(Data) of
        0 -> {[], 0};
        N -> {[integer_to_binary(N, 16), ~"\r\n", Data, ~"\r\n"], N}
    end.

-spec encode_trailers(roadrunner_http:headers()) -> iodata().
encode_trailers(Trailers) ->
    %% Trailers go on the wire after the size-0 chunk; the same
    %% header-injection defense the response-line headers get applies
    %% here — a CR/LF in a trailer value lets an attacker inject a
    %% phantom trailer header.
    [
        begin
            ok = roadrunner_http:check_header_safe(Name, name),
            ok = roadrunner_http:check_header_safe(Value, value),
            [Name, ~": ", Value, ~"\r\n"]
        end
     || {Name, Value} <- Trailers
    ].
