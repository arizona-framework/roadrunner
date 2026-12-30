-module(roadrunner_send_handler).
-moduledoc false.

%% Test handler for `roadrunner_send_SUITE`: answers with a
%% `{send, Headers, Fun}` response, the route's state picking what the
%% fun does. `{report, Pid, Case}` states send the test what the calls
%% returned.

-behaviour(roadrunner_handler).

-export([handle/1]).

handle(Req) ->
    case roadrunner_req:state(Req) of
        {respond, Response} ->
            {Response, Req};
        State ->
            {{send, [{~"x-tuple", ~"tuple"}, {~"x-both", ~"tuple"}], send_fun(State)}, Req}
    end.

send_fun(reply) ->
    fun(Req) ->
        ok = roadrunner_send:reply(
            200, [{~"content-type", ~"text/plain"}, {~"x-both", ~"call"}], ~"replied", Req
        ),
        Req
    end;
send_fun(inform) ->
    fun(Req) ->
        ok = roadrunner_send:inform(103, [{~"link", ~"</a.css>; rel=preload"}], Req),
        ok = roadrunner_send:inform(103, [{~"link", ~"</b.js>; rel=preload"}], Req),
        ok = roadrunner_send:reply(200, [], ~"after hints", Req),
        Req
    end;
send_fun(echo) ->
    fun(Req0) ->
        {ok, Body, Req} = roadrunner_req:read_body(Req0),
        ok = roadrunner_send:reply(roadrunner_resp:text(200, Body), Req),
        Req
    end;
send_fun(stream) ->
    fun(Req) ->
        {ok, Send} = roadrunner_send:stream(200, [{~"content-type", ~"text/plain"}], Req),
        ok = Send(~"chunk1-", nofin),
        ok = Send(~"chunk2", fin),
        Req
    end;
send_fun(stream_left_open) ->
    fun(Req) ->
        {ok, Send} = roadrunner_send:stream(200, [], Req),
        ok = Send(~"open", nofin),
        Req
    end;
send_fun(stream_trailers) ->
    fun(Req) ->
        {ok, Send} = roadrunner_send:stream(200, [{~"trailer", ~"x-sum"}], Req),
        ok = Send(~"body", {fin, [{~"x-sum", ~"1"}]}),
        Req
    end;
send_fun(stream_bad_trailers) ->
    fun(Req) ->
        {ok, Send} = roadrunner_send:stream(200, [{~"trailer", ~"x-bad"}], Req),
        ok = Send(~"body", nofin),
        ok = Send(<<>>, {fin, [{~"x-bad", ~"a\r\nb"}]}),
        Req
    end;
send_fun({sendfile, File}) ->
    fun(Req) ->
        Headers = [{~"content-type", ~"text/plain"}, {~"content-length", ~"4"}],
        ok = roadrunner_send:file(200, Headers, {File, 2, 4}, Req),
        Req
    end;
send_fun(shutdown_after_reply) ->
    fun(Req) ->
        ok = roadrunner_send:reply(403, [], ~"nope", Req),
        exit({shutdown, forbidden})
    end;
send_fun(shutdown_before) ->
    fun(_Req) -> exit({shutdown, nothing_sent}) end;
send_fun(shutdown_open_stream) ->
    fun(Req) ->
        {ok, Send} = roadrunner_send:stream(200, [], Req),
        ok = Send(~"part", nofin),
        exit({shutdown, done})
    end;
send_fun(nothing) ->
    fun(Req) -> Req end;
send_fun(bad_body) ->
    fun(Req) -> roadrunner_send:reply(200, [], [~"part", not_iodata], Req) end;
send_fun(bad_body_caught) ->
    fun(Req) ->
        try
            roadrunner_send:reply(200, [], [~"part", not_iodata], Req)
        catch
            error:badarg -> roadrunner_send:reply(200, [], ~"whole", Req)
        end,
        Req
    end;
send_fun(crash_before) ->
    fun(_Req) -> error(boom) end;
send_fun(crash_after) ->
    fun(Req) ->
        ok = roadrunner_send:reply(200, [], ~"sent", Req),
        error(boom)
    end;
send_fun({returns, Wrong}) ->
    fun(_Req) -> Wrong end;
send_fun(replies_and_returns_a_part) ->
    fun(Req) ->
        ok = roadrunner_send:reply(200, [], ~"sent", Req),
        maps:with([method, version], Req)
    end;
send_fun(leaves_a_stream_open_and_returns_no_request) ->
    fun(Req) ->
        {ok, Send} = roadrunner_send:stream(200, [], Req),
        ok = Send(~"all of it", nofin),
        #{}
    end;
send_fun(crash_open) ->
    fun(Req) ->
        {ok, Send} = roadrunner_send:stream(200, [], Req),
        ok = Send(~"partial", nofin),
        error(boom)
    end;
send_fun({report, Pid, status}) ->
    fun(Req) ->
        Pid ! {send_result, roadrunner_send:status(Req)},
        ok = roadrunner_send:inform(103, [], Req),
        Pid ! {send_result, roadrunner_send:status(Req)},
        {ok, Send} = roadrunner_send:stream(200, [], Req),
        Pid ! {send_result, roadrunner_send:status(Req)},
        ok = Send(~"part-", nofin),
        Pid ! {send_result, roadrunner_send:status(Req)},
        ok = Send(~"end", fin),
        Pid ! {send_result, roadrunner_send:status(Req)},
        Req
    end;
send_fun({report, Pid, status_after_reply}) ->
    fun(Req) ->
        ok = roadrunner_send:reply(200, [], ~"done", Req),
        Pid ! {send_result, roadrunner_send:status(Req)},
        Req
    end;
send_fun({report, Pid, twice}) ->
    fun(Req) ->
        ok = roadrunner_send:reply(200, [], ~"first", Req),
        Pid ! {send_result, raised(fun() -> roadrunner_send:reply(200, [], ~"x", Req) end)},
        Pid ! {send_result, raised(fun() -> roadrunner_send:inform(103, [], Req) end)},
        Req
    end;
send_fun({report, Pid, unsafe_inform}) ->
    fun(Req) ->
        Pid ! {send_result, roadrunner_send:inform(103, [{~"x-bad", ~"a\r\nb"}], Req)},
        ok = roadrunner_send:reply(200, [], ~"ok", Req),
        Req
    end;
send_fun({report, Pid, unsafe_reply}) ->
    fun(Req) ->
        Pid ! {send_result, roadrunner_send:reply(200, [{~"x-bad", ~"a\r\nb"}], ~"", Req)},
        Req
    end;
send_fun({report, Pid, big_inform}) ->
    fun(Req) ->
        Pid ! {send_result, roadrunner_send:inform(103, big_header(), Req)},
        ok = roadrunner_send:reply(200, [], ~"ok", Req),
        Req
    end;
send_fun({report, Pid, until_reset}) ->
    fun(Req) ->
        {ok, Send} = roadrunner_send:stream(200, [], Req),
        ok = Send(~"first", nofin),
        Pid ! {send_result, streaming},
        ok = send_until_error(Send),
        Req
    end;
send_fun(bad_upgrade) ->
    fun(Req) ->
        ok = roadrunner_send:websocket(
            roadrunner_ws_echo_handler, no_state, #{max_frame_size => infinity}, Req
        ),
        Req
    end;
send_fun(bad_upgrade_caught) ->
    fun(Req) ->
        ok =
            try
                roadrunner_send:websocket(
                    roadrunner_ws_echo_handler, no_state, #{headers => [{~"x-a", ~"a\r\nb"}]}, Req
                )
            catch
                error:{header_injection, value, _} ->
                    roadrunner_send:reply(400, [], ~"caught", Req)
            end,
        Req
    end;
send_fun({report, Pid, upgrade}) ->
    fun(Req) ->
        Pid !
            {send_result,
                roadrunner_send:websocket(roadrunner_ws_echo_handler, no_state, #{}, Req)},
        Req
    end;
send_fun({report, Pid, {file, Spec}}) ->
    fun(Req) ->
        Headers = [{~"content-type", ~"text/plain"}, {~"content-length", ~"4"}],
        Pid ! {send_result, roadrunner_send:file(200, Headers, Spec, Req)},
        Req
    end;
send_fun({catches, {file, Spec}}) ->
    fun(Req) ->
        try
            roadrunner_send:file(200, [], Spec, Req)
        catch
            error:_ -> caught
        end,
        Req
    end;
send_fun({report, Pid, reply_then_read}) ->
    fun(Req0) ->
        ok = roadrunner_send:reply(200, [], ~"early", Req0),
        {ok, Body, Req} = roadrunner_req:read_body(Req0),
        Pid ! {send_result, Body},
        Req
    end;
send_fun({report, Pid, read_then_reply}) ->
    %% The reply takes the request from before the read, whose continue is
    %% already sent.
    fun(Req0) ->
        {ok, Body, Req} = roadrunner_req:read_body(Req0),
        Pid ! {send_result, Body},
        ok = roadrunner_send:reply(200, [], ~"late", Req0),
        Req
    end;
send_fun({report, Pid, other_process}) ->
    %% Another process's calls raise; the fun's own reply goes out.
    fun(Req) ->
        Self = self(),
        _ = spawn(fun() ->
            Self ! {other, raised(fun() -> roadrunner_send:reply(200, [], ~"other", Req) end)},
            Self ! {other, raised(fun() -> roadrunner_send:inform(103, [], Req) end)},
            Self ! {other, raised(fun() -> roadrunner_send:status(Req) end)},
            Self ! {other, raised(fun() -> roadrunner_send_writer:cancel_after(10, Req) end)},
            Self ! {other, raised(fun() -> roadrunner_send_writer:monitor_connection(Req) end)}
        end),
        Pid !
            {send_result,
                receive
                    {other, R1} -> R1
                end},
        Pid !
            {send_result,
                receive
                    {other, R2} -> R2
                end},
        Pid !
            {send_result,
                receive
                    {other, R3} -> R3
                end},
        Pid !
            {send_result,
                receive
                    {other, R4} -> R4
                end},
        Pid !
            {send_result,
                receive
                    {other, R5} -> R5
                end},
        ok = roadrunner_send:reply(200, [], ~"own", Req),
        Req
    end;
send_fun({report, Pid, monitor_connection}) ->
    %% A monitor of the connection's process over HTTP/2 and HTTP/3; over
    %% HTTP/1.1 the fun runs in that process, so none.
    fun(Req) ->
        Pid ! {send_result, roadrunner_send_writer:monitor_connection(Req)},
        ok = roadrunner_send:reply(200, [], ~"ok", Req),
        Req
    end;
send_fun({report, Pid, cancel_after}) ->
    %% Over HTTP/2 and HTTP/3 the stream is cancelled at the deadline while
    %% the fun is still sending, and its next write ends it; over HTTP/1.1
    %% cancelling is not supported.
    fun(Req) ->
        case roadrunner_send_writer:cancel_after(50, Req) of
            {ok, TRef} when is_reference(TRef) ->
                Pid ! {send_result, armed},
                {ok, Send} = roadrunner_send:stream(200, [], Req),
                ok = Send(~"first", nofin),
                ok = send_until_error(Send),
                Req;
            {error, not_supported} = Error ->
                Pid ! {send_result, Error},
                ok = roadrunner_send:reply(200, [], ~"ok", Req),
                Req
        end
    end;
send_fun({report, Pid, big_reply}) ->
    fun(Req) ->
        Pid ! {send_result, roadrunner_send:reply(200, big_header(), ~"ok", Req)},
        Req
    end;
send_fun({report, Pid, {big_file, File}}) ->
    fun(Req) ->
        Headers = [{~"content-length", ~"4"} | big_header()],
        Pid ! {send_result, roadrunner_send:file(200, Headers, {File, 2, 4}, Req)},
        Req
    end;
send_fun({report, Pid, big_stream}) ->
    fun(Req) ->
        Pid ! {send_result, roadrunner_send:stream(200, big_header(), Req)},
        Req
    end.

raised(Fun) ->
    try Fun() of
        Result -> {returned, Result}
    catch
        error:Reason -> {raised, Reason}
    end.

send_until_error(Send) ->
    case Send(~"x", nofin) of
        ok -> send_until_error(Send);
        {error, _} -> ok
    end.

big_header() ->
    [{~"x-big", binary:copy(~"v", 1000)}].
