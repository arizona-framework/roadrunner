-module(roadrunner_send_writer).
-moduledoc false.

%% Runs a `{send, Headers, Fun}` response's fun and backs the
%% `roadrunner_send` calls it makes. Each protocol passes its writer
%% (`t:emit/0`) to `run/5`, which hands it to the fun on the request, so
%% the calls write the wire from the process running the handler: the
%% connection on HTTP/1.1, the stream worker on HTTP/2 and HTTP/3. What
%% went out is kept in that process's dictionary, so a second final
%% response is refused and `run/5` can finish what the fun left open. A
%% call from any other process raises `not_in_send_fun`: it would write
%% the wire behind that dictionary's back.

-include_lib("kernel/include/file.hrl").
-include("roadrunner_request.hrl").

-export([inform/3, final/3, status/1, cancel_after/2, monitor_connection/1, run/5, started/2]).

-export_type([writer/0, op/0, emit/0, sent/0, outcome/0]).

-record(writer, {
    emit :: emit(),
    headers :: roadrunner_http:headers(),
    owner :: pid()
}).

%% The response so far: `undefined` before a final response, `emitting`
%% while the protocol writes one (not an upgrade, see `final/3`),
%% `{open, ...}` while a stream is not ended, `{sent, ...}` once the final
%% response is complete. One response runs at a time per process, and
%% `run/5` clears it.
-define(KEY, '$roadrunner_send').

-opaque writer() :: #writer{}.

%% A `reply` with trailers, whose body is not empty, is for HTTP/2 and HTTP/3
%% alone: `roadrunner_grpc` sends a small unary reply with it.
-type op() ::
    {inform, roadrunner_http:status(), roadrunner_http:headers()}
    | {reply, roadrunner_http:status(), roadrunner_http:headers(), iodata()}
    | {reply, roadrunner_http:status(), roadrunner_http:headers(), iodata(),
        Trailers :: roadrunner_http:headers()}
    | {stream, roadrunner_http:status(), roadrunner_http:headers()}
    | {sendfile, roadrunner_http:status(), roadrunner_http:headers(),
        roadrunner_handler:sendfile_spec()}
    | {websocket, module(), term(), roadrunner_ws_handler:upgrade_opts()}
    | {cancel_after, non_neg_integer()}
    | monitor_connection.

%% A protocol's writer for each call, given the request the fun holds then.
%% `inform` returns the call's result; a final response returns it with the
%% status and headers that went out (a 500 in place of a response the
%% protocol could not send, the headers the HTTP/1.1 keep-alive decision
%% reads). A WebSocket upgrade returns what its protocol needs to finish
%% the request in place of the headers.
-type emit() :: fun((op(), roadrunner_req:request()) -> term()).

-type kind() :: buffered | stream | sendfile | websocket.

-type sent() ::
    {buffered | stream | sendfile, roadrunner_http:status(), roadrunner_http:headers()}
    | {websocket, roadrunner_http:status(), term()}.

-type outcome() ::
    {done, sent(), roadrunner_req:request()}
    | {closed, sent()}
    | {crashed, error | exit | throw, term(), erlang:stacktrace(), none | complete | open}.

-type result() :: ok | {ok, roadrunner_handler:send_fun()} | {error, term()}.

-spec inform(roadrunner_http:status(), roadrunner_http:headers(), roadrunner_req:request()) ->
    ok | {error, term()}.
inform(Status, Headers, #{send := #writer{emit = Emit, owner = Owner}} = Req) when
    Owner =:= self()
->
    ok = unsent(),
    case roadrunner_http:unsafe_header(Headers) of
        none ->
            %% It has no content, and says nothing of any (RFC 9110 §8.6, RFC 9112 §6.1).
            Emit({inform, Status, roadrunner_http:without_framing(Headers)}, Req);
        Kind ->
            ok = log_unsafe(Kind),
            {error, unsafe_header}
    end;
inform(_Status, _Headers, #{}) ->
    error(not_in_send_fun).

%% Where the final response stands, read from what went out so far. One
%% the protocol's writer is still emitting (only seen by a fun that caught
%% that writer's crash) counts as sent: another final response would be
%% refused.
-spec status(roadrunner_req:request()) -> none | streaming | sent.
status(#{send := #writer{owner = Owner}}) when Owner =:= self() ->
    case get(?KEY) of
        undefined -> none;
        {open, _Status, _Headers, _Send} -> streaming;
        _ -> sent
    end;
status(#{}) ->
    %% Another process's, or a request outside any `{send, ...}` fun (a
    %% middleware's, say).
    error(not_in_send_fun).

%% Cancel the request's stream after `Ms` milliseconds, unless the timer
%% is cancelled first (`erlang:cancel_timer/1` on the reference): the
%% connection resets the stream and tells the process serving it, as for
%% a client's reset (its next write or read fails). For a deadline on the
%% request, such as gRPC's `grpc-timeout`. A deadline past the longest
%% timer (about 49 days) waits that long. HTTP/2 and HTTP/3 streams can be
%% cancelled; HTTP/1.1 returns `{error, not_supported}`.
-spec cancel_after(non_neg_integer(), roadrunner_req:request()) ->
    {ok, reference()} | {error, not_supported}.
cancel_after(Ms, #{send := #writer{emit = Emit, owner = Owner}} = Req) when
    is_integer(Ms), Ms >= 0, Owner =:= self()
->
    Emit({cancel_after, Ms}, Req);
cancel_after(_Ms, #{send := #writer{owner = Owner}}) when Owner =/= self() ->
    error(not_in_send_fun).

%% Monitor the process the request's connection lives in, so a fun that
%% waits on its own messages learns, with the `'DOWN'`, that the connection
%% went away. Over HTTP/1.1 the fun runs in that process itself, so it ends
%% with it: `{error, not_supported}`.
-spec monitor_connection(roadrunner_req:request()) -> {ok, reference()} | {error, not_supported}.
monitor_connection(#{send := #writer{emit = Emit, owner = Owner}} = Req) when Owner =:= self() ->
    Emit(monitor_connection, Req);
monitor_connection(#{}) ->
    error(not_in_send_fun).

%% The final response, with the tuple's headers added: sent, or answered
%% 500 when it cannot be (`check/1`). A protocol's writer can crash once
%% part of the response is on the wire (a file read failing after its
%% head), so a stream or a file counts as started while the writer runs: a
%% crash then cuts it, as one in an open stream does, and no 500 follows a
%% head. A whole response goes out in one write, after all that can raise, such
%% as measuring a body that is no iodata. Its crash is answered 500.
-spec final(kind(), op(), roadrunner_req:request()) -> result().
final(websocket, Op, #{send := #writer{emit = Emit, owner = Owner}} = Req) when
    Owner =:= self()
->
    %% A 101 carries the upgrade options' headers, never the tuple's: the
    %% middlewares leave a returned `{websocket, ...}` alone too. An upgrade
    %% is answered in one write (the 101, a refusal, or the 501 of HTTP/2
    %% and HTTP/3) after anything that raises, such as an option HTTP/1.1
    %% cannot run a session with. So it is not marked `emitting`: its crash
    %% comes before any response, and is answered 500.
    ok = unsent(),
    {Result, Status, Session} = Emit(Op, Req),
    record(websocket, Result, Status, Session);
final(Kind, Op0, #{send := #writer{emit = Emit, headers = Extra, owner = Owner}} = Req) when
    Owner =:= self()
->
    ok = unsent(),
    Op = with_headers(Op0, Extra),
    case check(Op) of
        ok ->
            _ = Kind =:= buffered orelse put(?KEY, emitting),
            case Emit(Op, Req) of
                {{unread, Reason}, _Status, _Headers} ->
                    %% The file was there when it was checked, and cannot be
                    %% opened: nothing is sent.
                    _ = erase(?KEY),
                    ok = internal_error(Emit, Req),
                    log_file(Reason);
                {Result, Status, Headers} ->
                    record(Kind, Result, Status, Headers)
            end;
        {error, _} = Error ->
            ok = internal_error(Emit, Req),
            Error
    end;
final(_Kind, _Op, #{}) ->
    error(not_in_send_fun).

%% What keeps a final response from going out, found before any of it
%% does: a header that must not, or a file that is not there or shorter
%% than its range. A file can still change before it is read; a read
%% failing after the head cuts the response.
-spec check(op()) -> ok | {error, term()}.
check(Op) ->
    case roadrunner_http:unsafe_header(element(3, Op)) of
        none ->
            check_file(Op);
        Kind ->
            ok = log_unsafe(Kind),
            {error, unsafe_header}
    end.

-spec check_file(op()) -> ok | {error, term()}.
check_file({sendfile, _Status, _Headers, {{cached, _File, _Bytes}, _Offset, _Length}}) ->
    ok;
check_file({sendfile, _Status, _Headers, {Source, Offset, Length}}) ->
    case file:read_file_info(roadrunner_transport:filename(Source), [raw]) of
        {ok, #file_info{type = regular, size = Size}} when Size < Offset + Length ->
            log_file(file_too_short);
        {ok, #file_info{}} ->
            ok;
        {error, Reason} ->
            log_file(Reason)
    end;
check_file(_Op) ->
    ok.

-spec log_file(term()) -> {error, term()}.
log_file(Reason) ->
    logger:error(#{msg => "roadrunner send file could not be read", reason => Reason}),
    {error, Reason}.

-spec with_headers(op(), roadrunner_http:headers()) -> op().
with_headers(Op, []) ->
    Op;
with_headers(Op, Extra) ->
    setelement(3, Op, merge_headers(element(3, Op), Extra)).

%% The call's headers win a name both set, except `vary`, a list (RFC 9110
%% §12.5.5) a middleware adds its own entry to: both values are kept, so a
%% call's `vary` does not drop the `Origin` `roadrunner_cors` varies on.
-spec merge_headers(roadrunner_http:headers(), roadrunner_http:headers()) ->
    roadrunner_http:headers().
merge_headers(Headers, Extra) ->
    case {lists:keyfind(~"vary", 1, Headers), lists:keyfind(~"vary", 1, Extra)} of
        {{_, Call}, {_, Tuple}} ->
            Vary = {~"vary", <<Call/binary, ", ", Tuple/binary>>},
            roadrunner_http:with_defaults(lists:keystore(~"vary", 1, Headers, Vary), Extra);
        _ ->
            roadrunner_http:with_defaults(Headers, Extra)
    end.

-spec record(kind(), result(), roadrunner_http:status(), roadrunner_http:headers()) -> result().
record(stream, {ok, Send}, Status, Headers) ->
    _ = put(?KEY, {open, Status, Headers, Send}),
    {ok, ended_on_fin(Send, Status, Headers)};
record(Kind, Result, Status, Headers) ->
    _ = put(?KEY, {sent, Kind, Status, Headers}),
    Result.

%% The stream's `Send`, which marks the stream complete once a `fin` call
%% returns, so `run/5` does not end it again. A call that crashes (unsafe
%% trailers) leaves it open, so the crash cuts the stream.
-spec ended_on_fin(
    roadrunner_handler:send_fun(), roadrunner_http:status(), roadrunner_http:headers()
) -> roadrunner_handler:send_fun().
ended_on_fin(Send, Status, Headers) ->
    fun
        (Data, nofin) ->
            Send(Data, nofin);
        (Data, Fin) ->
            Result = Send(Data, Fin),
            _ = put(?KEY, {sent, stream, Status, Headers}),
            Result
    end.

-spec unsent() -> ok.
unsent() ->
    case get(?KEY) of
        undefined -> ok;
        _ -> error(already_sent)
    end.

-spec internal_error(emit(), roadrunner_req:request()) -> ok.
internal_error(Emit, Req) ->
    {_, Status, Headers} = Emit({reply, 500, [], ~""}, Req),
    _ = put(?KEY, {sent, buffered, Status, Headers}),
    ok.

-spec log_unsafe(name | value) -> ok.
log_unsafe(Kind) ->
    logger:error(#{msg => "roadrunner send call had a header that must not be sent", kind => Kind}).

%% Run the fun under its own `try`, so a crash is reported with what had
%% gone out by then. Its return is the request; anything else is a crash of
%% the handler, as a bad `handle/1` return is: a 500 when nothing has gone out.
%% The fun came to its end, so a stream that it left open is ended as after a
%% right return.
-spec run(
    module(),
    roadrunner_send:sender(),
    roadrunner_http:headers(),
    roadrunner_req:request(),
    emit()
) -> outcome().
run(Handler, Fun, Headers, Req, Emit) ->
    _ = erase(?KEY),
    try
        case Fun(Req#{send => #writer{emit = Emit, headers = Headers, owner = self()}}) of
            Returned when ?IS_REQUEST(Returned) -> Returned;
            Other -> {wrong, Other}
        end
    of
        {wrong, Returned2} ->
            {crashed, error, {bad_return, Returned2}, [], wrong_return_state(erase(?KEY))};
        Req2 ->
            finish(Handler, Emit, maps:remove(send, Req2))
    catch
        exit:{shutdown, _} = Reason:Stack ->
            %% The OTP way to stop on purpose: the response is finished as
            %% far as it went, nothing is logged, and the request reports a
            %% stop. Inside the protocol's writer, which may have sent part
            %% of the response, it stays a crash.
            case erase(?KEY) of
                emitting -> {crashed, exit, Reason, Stack, open};
                Sent -> {closed, closed(Sent, Emit, Req)}
            end;
        Class:Reason:Stack ->
            {crashed, Class, Reason, Stack, crashed_state(erase(?KEY))}
    end.

-spec wrong_return_state(term()) -> none | complete | open.
wrong_return_state({open, _Status, _Headers, Send}) ->
    _ = Send(<<>>, fin),
    complete;
wrong_return_state(Sent) ->
    crashed_state(Sent).

%% The response a `{shutdown, _}` exit leaves: as sent, an open stream
%% ended, a 500 for none.
-spec closed(term(), emit(), roadrunner_req:request()) -> sent().
closed({sent, Kind, Status, Headers}, _Emit, _Req) ->
    {Kind, Status, Headers};
closed({open, Status, Headers, Send}, _Emit, _Req) ->
    _ = Send(<<>>, fin),
    {stream, Status, Headers};
closed(undefined, Emit, Req) ->
    ok = internal_error(Emit, Req),
    {sent, buffered, Status, Headers} = erase(?KEY),
    {buffered, Status, Headers}.

%% What the fun left: an open stream is ended, no response answered 500.
-spec finish(module(), emit(), roadrunner_req:request()) -> outcome().
finish(Handler, Emit, Req) ->
    case erase(?KEY) of
        {sent, Kind, Status, Headers} ->
            {done, {Kind, Status, Headers}, Req};
        {open, Status, Headers, Send} ->
            _ = Send(<<>>, fin),
            {done, {stream, Status, Headers}, Req};
        emitting ->
            %% The fun caught a crash of the protocol's writer, which is one of
            %% the handler too. What went out is unknown, so the response is cut.
            {crashed, error, unfinished_response, [], open};
        undefined ->
            logger:error(#{
                msg => "roadrunner send fun returned without a response",
                handler => Handler
            }),
            ok = internal_error(Emit, Req),
            {sent, buffered, Status, Headers} = erase(?KEY),
            {done, {buffered, Status, Headers}, Req}
    end.

%% A streamed response's head write turned into `stream/3`'s return.
-spec started(ok | {error, term()}, roadrunner_handler:send_fun()) ->
    {ok, roadrunner_handler:send_fun()} | {error, term()}.
started(ok, Send) -> {ok, Send};
started({error, _} = Error, _Send) -> Error.

-spec crashed_state(term()) -> none | complete | open.
crashed_state(undefined) -> none;
crashed_state(emitting) -> open;
crashed_state({sent, _, _, _}) -> complete;
crashed_state({open, _, _, _}) -> open.
