-module(roadrunner_send_SUITE).
-moduledoc """
`{send, Headers, Fun}` responses over HTTP/1.1, HTTP/2 (h2c) and HTTP/3:
the fun sends interim, complete, streamed and file responses itself with
`roadrunner_send`, and the framework finishes what it leaves open. The
handler is `roadrunner_send_handler`; each route's state picks what its
fun does.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0]).
-export([init_per_suite/1, end_per_suite/1, init_per_group/2, end_per_group/2]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    reply_sends_the_response/1,
    inform_sends_interims_first/1,
    reads_the_body_in_the_fun/1,
    stream_sends_the_body/1,
    open_stream_is_ended/1,
    stream_sends_trailers/1,
    unsafe_trailers_cut_the_stream/1,
    sendfile_sends_the_range/1,
    head_reply_has_no_body/1,
    head_sendfile_has_no_body/1,
    head_has_no_body_whatever_the_handler_sees/1,
    a_name_that_is_no_token_is_500/1,
    own_answers_have_no_text/1,
    refused_answers_have_no_text/1,
    no_response_is_500/1,
    no_request_is_500/1,
    no_request_after_the_response_keeps_it/1,
    no_request_ends_an_open_stream/1,
    shutdown_after_the_reply_is_quiet/1,
    shutdown_before_a_response_is_500/1,
    shutdown_in_a_stream_ends_it/1,
    shutdown_closes_the_connection/1,
    crash_before_the_response_is_500/1,
    a_body_that_is_no_iodata_is_500/1,
    crash_after_the_response_keeps_it/1,
    crash_in_an_open_stream_cuts_it/1,
    second_final_response_raises/1,
    status_follows_the_response/1,
    unsafe_inform_is_not_sent/1,
    unsafe_reply_is_500/1,
    missing_file_is_500/1,
    calls_from_another_process_raise/1,
    monitor_connection_by_protocol/1,
    reply_before_reading_sends_no_continue/1,
    continue_goes_before_a_reply_after_reading/1,
    short_file_is_500/1,
    file_failing_after_the_head_is_cut/1,
    file_that_cannot_be_opened_is_500/1,
    returned_file_that_cannot_be_read_is_500/1,
    keeps_the_connection_alive/1,
    signals_close_at_the_keep_alive_ceiling/1,
    skips_interims_for_http10/1,
    upgrades_from_the_fun/1,
    refused_upgrade_answers/1,
    invalid_upgrade_options_are_500/1,
    caught_invalid_upgrade_keeps_the_connection/1,
    upgrade_is_not_supported/1,
    within_the_client_limit_is_sent/1,
    inform_over_the_client_limit_is_not_sent/1,
    stream_over_the_client_limit_is_500/1,
    reply_over_the_client_limit_is_500/1,
    file_over_the_client_limit_is_500/1,
    client_reset_ends_the_fun/1,
    cancel_after_resets_the_stream/1,
    cancel_after_is_not_supported/1
]).

-define(H, roadrunner_send_handler).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [{group, http1}, {group, http2}, {group, http3}].

groups() ->
    [
        {http1, [], common() ++ http1() ++ [cancel_after_is_not_supported]},
        {http2, [],
            common() ++ multiplexed() ++
                [client_reset_ends_the_fun, cancel_after_resets_the_stream]},
        {http3, [], common() ++ multiplexed() ++ [cancel_after_resets_the_stream]}
    ].

common() ->
    [
        reply_sends_the_response,
        inform_sends_interims_first,
        reads_the_body_in_the_fun,
        stream_sends_the_body,
        open_stream_is_ended,
        stream_sends_trailers,
        unsafe_trailers_cut_the_stream,
        sendfile_sends_the_range,
        head_reply_has_no_body,
        head_sendfile_has_no_body,
        head_has_no_body_whatever_the_handler_sees,
        a_name_that_is_no_token_is_500,
        own_answers_have_no_text,
        no_response_is_500,
        no_request_is_500,
        no_request_after_the_response_keeps_it,
        no_request_ends_an_open_stream,
        shutdown_after_the_reply_is_quiet,
        shutdown_before_a_response_is_500,
        shutdown_in_a_stream_ends_it,
        crash_before_the_response_is_500,
        a_body_that_is_no_iodata_is_500,
        crash_after_the_response_keeps_it,
        crash_in_an_open_stream_cuts_it,
        second_final_response_raises,
        unsafe_inform_is_not_sent,
        unsafe_reply_is_500,
        missing_file_is_500,
        short_file_is_500,
        file_that_cannot_be_opened_is_500,
        returned_file_that_cannot_be_read_is_500,
        calls_from_another_process_raise,
        monitor_connection_by_protocol,
        status_follows_the_response,
        reply_before_reading_sends_no_continue,
        continue_goes_before_a_reply_after_reading
    ].

http1() ->
    [
        keeps_the_connection_alive,
        shutdown_closes_the_connection,
        signals_close_at_the_keep_alive_ceiling,
        skips_interims_for_http10,
        upgrades_from_the_fun,
        refused_upgrade_answers,
        invalid_upgrade_options_are_500,
        caught_invalid_upgrade_keeps_the_connection
    ].

multiplexed() ->
    [
        upgrade_is_not_supported,
        within_the_client_limit_is_sent,
        inform_over_the_client_limit_is_not_sent,
        stream_over_the_client_limit_is_500,
        reply_over_the_client_limit_is_500,
        file_over_the_client_limit_is_500,
        file_failing_after_the_head_is_cut,
        refused_answers_have_no_text
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(crypto),
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = roadrunner_test_event_handler:start(),
    File = filename:join(?config(priv_dir, Config), "send.txt"),
    ok = file:write_file(File, ~"abcdefgh"),
    [{file, File} | Config].

end_per_suite(_Config) ->
    ok.

init_per_group(Protocol, Config) ->
    [{protocol, Protocol} | Config].

end_per_group(_Protocol, _Config) ->
    ok.

init_per_testcase(Case, Config) ->
    {ok, _} = roadrunner_listener:start_link(
        ?MODULE,
        maps:merge(
            #{port => 0, routes => routes(self(), ?config(file, Config))},
            maps:merge(listener_opts(?config(protocol, Config)), extra(Case))
        )
    ),
    Events = [[roadrunner, request, stop], [roadrunner, request, exception]],
    Self = self(),
    ok = telemetry:attach_many(
        Case,
        Events,
        fun
            (Event, _Measurements, #{listener_name := ?MODULE} = Metadata, _) ->
                Self ! {telemetry_event, Event, Metadata};
            (_Event, _Measurements, _OtherListener, _) ->
                ok
        end,
        []
    ),
    [{port, roadrunner_listener:port(?MODULE)} | Config].

end_per_testcase(Case, _Config) ->
    ok = telemetry:detach(Case),
    ok = roadrunner_listener:stop(?MODULE).

listener_opts(http1) ->
    #{};
listener_opts(http2) ->
    #{protocols => [http2]};
listener_opts(http3) ->
    #{protocols => [http3], tls => roadrunner_test_certs:server_opts()}.

extra(signals_close_at_the_keep_alive_ceiling) ->
    #{max_keep_alive_requests => 1};
extra(reply_before_reading_sends_no_continue) ->
    #{body_buffering => manual};
extra(continue_goes_before_a_reply_after_reading) ->
    #{body_buffering => manual};
extra(caught_invalid_upgrade_keeps_the_connection) ->
    #{protocols => [{http1, #{active => 4}}]};
extra(head_has_no_body_whatever_the_handler_sees) ->
    AsGet = fun(Req, Next, _State) -> Next(Req#{method := ~"GET"}) end,
    #{middlewares => [{AsGet, undefined}]};
extra(_Case) ->
    #{}.

routes(TestPid, File) ->
    [
        {~"/reply", ?H, reply},
        {~"/inform", ?H, inform},
        {~"/echo", ?H, echo},
        {~"/stream", ?H, stream},
        {~"/open", ?H, stream_left_open},
        {~"/trailers", ?H, stream_trailers},
        {~"/bad-trailers", ?H, stream_bad_trailers},
        {~"/file", ?H, {sendfile, File}},
        {~"/nothing", ?H, nothing},
        {~"/shutdown-after-reply", ?H, shutdown_after_reply},
        {~"/shutdown-before", ?H, shutdown_before},
        {~"/shutdown-stream", ?H, shutdown_open_stream},
        {~"/no-request", ?H, {returns, wat}},
        {~"/empty-map", ?H, {returns, #{}}},
        {~"/part-of-a-request", ?H, replies_and_returns_a_part},
        {~"/no-request-open", ?H, leaves_a_stream_open_and_returns_no_request},
        {~"/bad-body", ?H, bad_body},
        {~"/bad-body-caught", ?H, bad_body_caught},
        {~"/crash-before", ?H, crash_before},
        {~"/crash-after", ?H, crash_after},
        {~"/crash-open", ?H, crash_open},
        {~"/twice", ?H, {report, TestPid, twice}},
        {~"/status", ?H, {report, TestPid, status}},
        {~"/status-after-reply", ?H, {report, TestPid, status_after_reply}},
        {~"/unsafe-inform", ?H, {report, TestPid, unsafe_inform}},
        {~"/unsafe-reply", ?H, {report, TestPid, unsafe_reply}},
        {~"/big-inform", ?H, {report, TestPid, big_inform}},
        {~"/big-stream", ?H, {report, TestPid, big_stream}},
        {~"/big-reply", ?H, {report, TestPid, big_reply}},
        {~"/reply-then-read", ?H, {report, TestPid, reply_then_read}},
        {~"/other-process", ?H, {report, TestPid, other_process}},
        {~"/read-then-reply", ?H, {report, TestPid, read_then_reply}},
        {~"/big-file", ?H, {report, TestPid, {big_file, File}}},
        {~"/until-reset", ?H, {report, TestPid, until_reset}},
        {~"/cancel-after", ?H, {report, TestPid, cancel_after}},
        {~"/monitor-connection", ?H, {report, TestPid, monitor_connection}},
        {~"/upgrade", ?H, {report, TestPid, upgrade}},
        {~"/bad-upgrade", ?H, bad_upgrade},
        {~"/bad-upgrade-caught", ?H, bad_upgrade_caught},
        {~"/missing-file", ?H, {report, TestPid, {file, {missing_file(File), 0, 4}}}},
        {~"/short-file", ?H, {report, TestPid, {file, {File, 6, 4}}}},
        {~"/empty-device", ?H, {report, TestPid, {file, {"/dev/null", 0, 16385}}}},
        {~"/small-empty-device", ?H, {report, TestPid, {file, {"/dev/null", 0, 4}}}},
        {~"/empty-device-caught", ?H, {catches, {file, {"/dev/null", 0, 16385}}}},
        {~"/directory", ?H, {report, TestPid, {file, {filename:dirname(File), 0, 16385}}}},
        {~"/stated/:shape/:status/:statement", roadrunner_unframed_handler, undefined},
        #{path => ~"/post", handler => ?H, state => reply, methods => [~"POST"]},
        {~"/returned/missing", ?H, returned({missing_file(File), 0, 4})},
        {~"/returned/large-missing", ?H, returned({missing_file(File), 0, 16385})},
        {~"/returned/short", ?H, returned({File, 6, 4})},
        {~"/returned/directory", ?H, returned({filename:dirname(File), 0, 16385})}
    ].

returned({_File, _Offset, Length} = Spec) ->
    Headers = [{~"content-length", integer_to_binary(Length)}],
    {respond, {sendfile, 200, Headers, Spec}}.

missing_file(File) ->
    filename:join(filename:dirname(File), "missing.txt").

%% =============================================================================
%% Every protocol
%% =============================================================================

reply_sends_the_response(Config) ->
    %% The tuple's headers are added; a header the call sets wins.
    {[200], Headers, ~"replied", complete} = get(Config, ~"/reply"),
    ?assertEqual(~"tuple", proplists:get_value(~"x-tuple", Headers)),
    ?assertEqual(~"call", proplists:get_value(~"x-both", Headers)),
    ?assertEqual({200, buffered}, stopped()).

inform_sends_interims_first(Config) ->
    ?assertMatch({[103, 103, 200], _, ~"after hints", complete}, get(Config, ~"/inform")).

reads_the_body_in_the_fun(Config) ->
    ?assertMatch({[200], _, ~"hello", complete}, request(Config, ~"POST", ~"/echo", ~"hello")).

stream_sends_the_body(Config) ->
    ?assertMatch({[200], _, ~"chunk1-chunk2", complete}, get(Config, ~"/stream")),
    ?assertEqual({200, stream}, stopped()).

open_stream_is_ended(Config) ->
    ?assertMatch({[200], _, ~"open", complete}, get(Config, ~"/open")).

stream_sends_trailers(Config) ->
    ?assertMatch({[200], _, ~"body", complete}, get(Config, ~"/trailers")).

unsafe_trailers_cut_the_stream(Config) ->
    %% Trailers with a CR or LF crash the send: the body is not ended as if
    %% complete. HTTP/1.1 closes without the last chunk; HTTP/2 and HTTP/3
    %% reset the stream.
    {[200], _, ~"body", End} = get(Config, ~"/bad-trailers"),
    ?assertNotEqual(complete, End),
    ?assertMatch({header_injection, value, _}, crashed()).

sendfile_sends_the_range(Config) ->
    ?assertMatch({[200], _, ~"cdef", complete}, get(Config, ~"/file")),
    ?assertEqual({200, sendfile}, stopped()).

head_reply_has_no_body(Config) ->
    ?assertMatch({[200], _, <<>>, complete}, request(Config, ~"HEAD", ~"/reply", <<>>)).

head_sendfile_has_no_body(Config) ->
    ?assertMatch({[200], _, <<>>, complete}, request(Config, ~"HEAD", ~"/file", <<>>)).

head_has_no_body_whatever_the_handler_sees(Config) ->
    %% A middleware gives it another method.
    ok = head_reply_has_no_body(Config),
    ok = head_sendfile_has_no_body(Config).

a_name_that_is_no_token_is_500(Config) ->
    %% RFC 9110 §5.1. Nothing of the response goes out, whatever its shape.
    _ = [
        begin
            Path = <<"/stated/", Shape/binary, "/200/", Name/binary>>,
            {[500], Headers, _, complete} = get(Config, Path),
            ?assertEqual(undefined, proplists:get_value(~"content-language", Headers), Path)
        end
     || Shape <- [~"binary", ~"file", ~"stream", ~"loop", ~"send_binary", ~"send_file"],
        Name <- maps:keys(roadrunner_unframed_handler:no_tokens())
    ],
    ok.

own_answers_have_no_text(Config) ->
    %% The same over every protocol, to a GET as to a HEAD.
    _ = [
        begin
            At = {Method, Path},
            {Statuses, Headers, Body, End} = request(Config, Method, Path, <<>>),
            ?assertEqual({[Status], <<>>, complete}, {Statuses, Body, End}, At),
            ?assertEqual(undefined, proplists:get_value(~"content-type", Headers), At)
        end
     || Method <- [~"GET", ~"HEAD"],
        {Status, Path} <- [
            {404, ~"/missing"}, {405, ~"/post"}, {500, ~"/crash-before"}, {500, ~"/nothing"}
        ]
    ],
    ok.

refused_answers_have_no_text(Config) ->
    %% A shape that the protocol does not have, and headers over the client's limit.
    _ = [
        ?assertMatch(
            {[Status], _, <<>>, complete},
            request(?config(protocol, Config), Config, Method, Path, <<>>, 500),
            {Method, Path}
        )
     || Method <- [~"GET", ~"HEAD"],
        {Status, Path} <- [{501, ~"/upgrade"}, {500, ~"/big-reply"}, {500, ~"/big-stream"}]
    ],
    ok.

no_response_is_500(Config) ->
    ?assertMatch({[500], _, _, complete}, get(Config, ~"/nothing")),
    ?assertEqual({500, buffered}, stopped()).

shutdown_after_the_reply_is_quiet(Config) ->
    %% A `{shutdown, _}` exit stops on purpose: the reply stands, the request
    %% reports a stop with its status, and no exception.
    ?assertMatch({[403], _, ~"nope", complete}, get(Config, ~"/shutdown-after-reply")),
    ?assertEqual({403, buffered}, stopped()),
    ok = no_exception().

shutdown_before_a_response_is_500(Config) ->
    ?assertMatch({[500], _, _, complete}, get(Config, ~"/shutdown-before")),
    ?assertEqual({500, buffered}, stopped()),
    ok = no_exception().

shutdown_in_a_stream_ends_it(Config) ->
    ?assertMatch({[200], _, ~"part", complete}, get(Config, ~"/shutdown-stream")),
    ?assertEqual({200, stream}, stopped()),
    ok = no_exception().

%% What the fun returns is the request. Another map is a wrong return as any
%% other term is.
no_request_is_500(Config) ->
    [
        begin
            ?assertMatch({[500], _, _, complete}, get(Config, Path)),
            ?assertEqual({bad_return, Returned}, crashed())
        end
     || {Path, Returned} <- [{~"/no-request", wat}, {~"/empty-map", #{}}]
    ].

no_request_after_the_response_keeps_it(Config) ->
    ?assertMatch({[200], _, ~"sent", complete}, get(Config, ~"/part-of-a-request")),
    ?assertMatch({bad_return, #{method := ~"GET"}}, crashed()).

%% The fun came to its end, so its body is whole.
no_request_ends_an_open_stream(Config) ->
    ?assertMatch({[200], _, ~"all of it", complete}, get(Config, ~"/no-request-open")),
    ?assertEqual({bad_return, #{}}, crashed()).

crash_before_the_response_is_500(Config) ->
    ?assertMatch({[500], _, _, complete}, get(Config, ~"/crash-before")),
    ?assertEqual(boom, crashed()).

a_body_that_is_no_iodata_is_500(Config) ->
    %% Nothing of the response is out then, so a fun that catches it can send another one.
    ?assertMatch({[500], _, _, complete}, get(Config, ~"/bad-body")),
    ?assertEqual(badarg, crashed()),
    ?assertMatch({[200], _, ~"whole", complete}, get(Config, ~"/bad-body-caught")),
    ?assertEqual({200, buffered}, stopped()).

crash_after_the_response_keeps_it(Config) ->
    ?assertMatch({[200], _, ~"sent", complete}, get(Config, ~"/crash-after")),
    ?assertEqual(boom, crashed()).

crash_in_an_open_stream_cuts_it(Config) ->
    %% HTTP/1.1 closes without the last chunk; HTTP/2 and HTTP/3 reset the
    %% stream.
    {[200], _, _Body, End} = get(Config, ~"/crash-open"),
    ?assertNotEqual(complete, End),
    ?assertEqual(boom, crashed()).

second_final_response_raises(Config) ->
    ?assertMatch({[200], _, ~"first", complete}, get(Config, ~"/twice")),
    ?assertEqual({raised, already_sent}, result()),
    ?assertEqual({raised, already_sent}, result()).

unsafe_inform_is_not_sent(Config) ->
    ?assertMatch({[200], _, ~"ok", complete}, get(Config, ~"/unsafe-inform")),
    ?assertEqual({error, unsafe_header}, result()).

unsafe_reply_is_500(Config) ->
    ?assertMatch({[500], _, _, complete}, get(Config, ~"/unsafe-reply")),
    ?assertEqual({error, unsafe_header}, result()).

missing_file_is_500(Config) ->
    %% Checked before anything is sent: no head goes out ahead of the 500.
    ?assertMatch({[500], _, _, complete}, get(Config, ~"/missing-file")),
    ?assertEqual({error, enoent}, result()),
    ?assertEqual({500, buffered}, stopped()).

short_file_is_500(Config) ->
    %% The range ends past the file's 8 bytes.
    ?assertMatch({[500], _, _, complete}, get(Config, ~"/short-file")),
    ?assertEqual({error, file_too_short}, result()),
    ?assertEqual({500, buffered}, stopped()).

file_that_cannot_be_opened_is_500(Config) ->
    %% Neither has a size to check it by: the device ends before the range
    %% does, and a directory cannot be opened.
    [
        begin
            ?assertMatch({[500], _, _, complete}, get(Config, Path)),
            ?assertEqual({error, Reason}, result()),
            ?assertEqual({500, buffered}, stopped())
        end
     || {Path, Reason} <- [{~"/small-empty-device", short_read}, {~"/directory", eisdir}]
    ].

%% As a `{sendfile, ...}` response of the handler. Up to 16 KB are read before
%% the head goes out, and a larger file is opened before.
returned_file_that_cannot_be_read_is_500(Config) ->
    [
        begin
            ?assertMatch({[500], _, _, complete}, get(Config, Path)),
            ?assertEqual({unreadable_file, Reason}, crashed())
        end
     || {Path, Reason} <- [
            {~"/returned/missing", enoent},
            {~"/returned/large-missing", enoent},
            {~"/returned/short", short_read},
            {~"/returned/directory", eisdir}
        ]
    ].

%% Over HTTP/2 and HTTP/3 a fun can monitor its connection's process; over
%% HTTP/1.1 it runs in it.
monitor_connection_by_protocol(Config) ->
    ?assertMatch({[200], _, ~"ok", complete}, get(Config, ~"/monitor-connection")),
    case ?config(protocol, Config) of
        http1 -> ?assertEqual({error, not_supported}, result());
        _ -> ?assertMatch({ok, Ref} when is_reference(Ref), result())
    end.

calls_from_another_process_raise(Config) ->
    ?assertMatch({[200], _, ~"own", complete}, get(Config, ~"/other-process")),
    ?assertEqual({raised, not_in_send_fun}, result()),
    ?assertEqual({raised, not_in_send_fun}, result()),
    ?assertEqual({raised, not_in_send_fun}, result()),
    ?assertEqual({raised, not_in_send_fun}, result()),
    ?assertEqual({raised, not_in_send_fun}, result()).

status_follows_the_response(Config) ->
    %% Before anything, after an interim, while a stream is open, once it
    %% is ended; and right after a complete reply.
    ?assertMatch({[103, 200], _, ~"part-end", complete}, get(Config, ~"/status")),
    ?assertEqual([none, none, streaming, streaming, sent], [result() || _ <- lists:seq(1, 5)]),
    ?assertMatch({[200], _, ~"done", complete}, get(Config, ~"/status-after-reply")),
    ?assertEqual(sent, result()).

reply_before_reading_sends_no_continue(Config) ->
    %% The client is answered before the fun reads the body it holds back
    %% for a 100 Continue: no 100 goes out after the final response.
    ?assertMatch({[200], _, ~"early", complete}, continue_request(Config, ~"/reply-then-read")),
    ?assertEqual(~"hello", iolist_to_binary(result())),
    ok = nothing_more(Config).

continue_goes_before_a_reply_after_reading(Config) ->
    ?assertMatch({[100, 200], _, ~"late", complete}, continue_request(Config, ~"/read-then-reply")),
    ?assertEqual(~"hello", iolist_to_binary(result())).

%% =============================================================================
%% HTTP/1.1
%% =============================================================================

keeps_the_connection_alive(Config) ->
    %% A complete response leaves the connection open for the next request.
    Sock = h1_connect(Config),
    ok = gen_tcp:send(Sock, h1_request(~"GET", ~"/reply", [], <<>>)),
    {ok, First} = gen_tcp:recv(Sock, 0, 5000),
    ?assertMatch({[200], _, ~"replied", complete}, h1_parse(First, ~"GET")),
    ok = gen_tcp:send(Sock, h1_request(~"GET", ~"/reply", [{~"connection", ~"close"}], <<>>)),
    ?assertMatch({[200], _, ~"replied", complete}, h1_parse(h1_recv_all(Sock), ~"GET")).

shutdown_closes_the_connection(Config) ->
    %% A keep-alive request: the connection still closes after the stop.
    Sock = h1_connect(Config),
    ok = gen_tcp:send(Sock, h1_request(~"GET", ~"/shutdown-after-reply", [], <<>>)),
    ?assertMatch({[403], _, ~"nope", complete}, h1_parse(h1_recv_all(Sock), ~"GET")).

signals_close_at_the_keep_alive_ceiling(Config) ->
    %% The server closes after the connection's last request, and says so.
    Sock = h1_connect(Config),
    ok = gen_tcp:send(Sock, h1_request(~"GET", ~"/reply", [], <<>>)),
    {[200], Headers, ~"replied", complete} = h1_parse(h1_recv_all(Sock), ~"GET"),
    ?assertEqual(~"close", proplists:get_value(~"connection", Headers)).

skips_interims_for_http10(Config) ->
    %% RFC 9110 §15.2: no 1xx to an HTTP/1.0 client.
    Sock = h1_connect(Config),
    ok = gen_tcp:send(Sock, ~"GET /inform HTTP/1.0\r\nhost: x\r\n\r\n"),
    ?assertMatch({[200], _, ~"after hints", complete}, h1_parse(h1_recv_all(Sock), ~"GET")).

upgrades_from_the_fun(Config) ->
    %% `websocket/4` from the fun: the 101, then the session echoes.
    Sock = h1_connect(Config),
    ok = gen_tcp:send(Sock, [
        ~"GET /upgrade HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
        ~"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    ]),
    {ok, <<"HTTP/1.1 101", _/binary>>} = gen_tcp:recv(Sock, 0, 5000),
    ?assertEqual(ok, result()),
    Key = <<1, 2, 3, 4>>,
    ok = gen_tcp:send(Sock, <<16#81, 16#82, Key/binary, (crypto:exor(~"hi", <<1, 2>>))/binary>>),
    ?assertEqual({ok, <<16#81, 2, "hi">>}, gen_tcp:recv(Sock, 4, 5000)).

refused_upgrade_answers(Config) ->
    %% Without the handshake headers the upgrade is refused with a 400.
    ?assertMatch({[400], _, _, complete}, get(Config, ~"/upgrade")),
    ?assertEqual({error, rejected}, result()).

invalid_upgrade_options_are_500(Config) ->
    %% Options the session cannot run with raise in the call, before
    %% anything is sent: the fun crashes before a final response, so it is
    %% answered 500, and the connection closes.
    Sock = h1_connect(Config),
    ok = gen_tcp:send(Sock, [
        ~"GET /bad-upgrade HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
        ~"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    ]),
    {[500], Headers, _, complete} = h1_parse(h1_recv_all(Sock), ~"GET"),
    ?assertEqual(~"close", proplists:get_value(~"connection", Headers)),
    ?assertEqual({invalid_ws_upgrade_opt, max_frame_size, infinity}, crashed()).

caught_invalid_upgrade_keeps_the_connection(Config) ->
    %% A header the 101 cannot carry raises in the call, before anything is
    %% sent and with the socket as it was: a fun that catches it and answers
    %% itself keeps the connection for the next request, here one reading
    %% with `{active, N}`.
    Sock = h1_connect(Config),
    ok = gen_tcp:send(Sock, [
        ~"GET /bad-upgrade-caught HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n",
        ~"Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n",
        ~"Sec-WebSocket-Version: 13\r\n\r\n"
    ]),
    ?assertMatch({[400], _, ~"caught", complete}, h1_parse(h1_recv_one(Sock, <<>>), ~"GET")),
    ok = gen_tcp:send(Sock, h1_request(~"GET", ~"/reply", [{~"connection", ~"close"}], <<>>)),
    ?assertMatch({[200], _, ~"replied", complete}, h1_parse(h1_recv_all(Sock), ~"GET")).

%% =============================================================================
%% HTTP/2 and HTTP/3
%% =============================================================================

upgrade_is_not_supported(Config) ->
    ?assertMatch({[501], _, _, complete}, get(Config, ~"/upgrade")),
    ?assertEqual({error, not_supported}, result()).

within_the_client_limit_is_sent(Config) ->
    ?assertMatch({[103, 103, 200], _, ~"after hints", complete}, limited_get(Config, ~"/inform")),
    ?assertMatch({[200], _, ~"chunk1-chunk2", complete}, limited_get(Config, ~"/stream")).

inform_over_the_client_limit_is_not_sent(Config) ->
    ?assertMatch({[200], _, ~"ok", complete}, limited_get(Config, ~"/big-inform")),
    ?assertEqual({error, limit_error(Config)}, result()).

stream_over_the_client_limit_is_500(Config) ->
    ?assertMatch({[500], _, _, complete}, limited_get(Config, ~"/big-stream")),
    ?assertEqual({error, limit_error(Config)}, result()).

reply_over_the_client_limit_is_500(Config) ->
    ?assertMatch({[500], _, _, complete}, limited_get(Config, ~"/big-reply")),
    ?assertEqual({error, limit_error(Config)}, result()).

file_over_the_client_limit_is_500(Config) ->
    ?assertMatch({[500], _, _, complete}, limited_get(Config, ~"/big-file")),
    ?assertEqual({error, limit_error(Config)}, result()).

file_failing_after_the_head_is_cut(Config) ->
    %% `/dev/null` passes the check (a device has no size to hold the range
    %% to) and ends before the range does, so the read fails after the
    %% HEADERS: the stream is reset, no 500 follows the 200.
    {[200], _, <<>>, End} = get(Config, ~"/empty-device"),
    ?assertMatch({reset, _}, End),
    ?assertMatch({badmatch, eof}, crashed()),
    %% The same for a fun that catches that, as nobody knows what went out.
    {[200], _, <<>>, Caught} = get(Config, ~"/empty-device-caught"),
    ?assertMatch({reset, _}, Caught),
    ?assertEqual(unfinished_response, crashed()).

client_reset_ends_the_fun(Config) ->
    %% The stream reset under a write ends the worker as for the `stream`
    %% shape: no crash is reported.
    C0 = h2_open(Config, []),
    C1 = h2_send_headers(C0, 1, ~"GET", ~"/until-reset", true),
    ?assertEqual(streaming, result()),
    ok = gen_tcp:send(
        maps:get(sock, C1), roadrunner_http2_frame:encode({rst_stream, 1, cancel})
    ),
    receive
        {telemetry_event, [roadrunner, request, exception], _} -> ct:fail(reset_reported)
    after 500 -> ok
    end.

cancel_after_resets_the_stream(Config) ->
    %% At the deadline the connection resets the stream, cutting the
    %% response the fun was still sending: with CANCEL over HTTP/2, with
    %% H3_REQUEST_CANCELLED over HTTP/3 (RFC 9114 §4.1.1).
    Code =
        case ?config(protocol, Config) of
            http2 -> cancel;
            http3 -> 16#010C
        end,
    ?assertMatch({[200], _, <<"first", _/binary>>, {reset, Code}}, get(Config, ~"/cancel-after")),
    ?assertEqual(armed, result()).

cancel_after_is_not_supported(Config) ->
    ?assertMatch({[200], _, ~"ok", complete}, get(Config, ~"/cancel-after")),
    ?assertEqual({error, not_supported}, result()).

%% =============================================================================
%% Helpers
%% =============================================================================

get(Config, Path) ->
    request(Config, ~"GET", Path, <<>>).

request(Config, Method, Path, Body) ->
    request(?config(protocol, Config), Config, Method, Path, Body, unlimited).

limited_get(Config, Path) ->
    request(?config(protocol, Config), Config, ~"GET", Path, <<>>, 500).

request(http1, Config, Method, Path, Body, _Limit) ->
    Sock = h1_connect(Config),
    ok = gen_tcp:send(Sock, h1_request(Method, Path, [{~"connection", ~"close"}], Body)),
    h1_parse(h1_recv_all(Sock), Method);
request(http2, Config, Method, Path, Body, Limit) ->
    C0 = h2_open(Config, h2_settings(Limit)),
    C1 = h2_send_headers(C0, 1, Method, Path, Body =:= <<>>),
    C2 =
        case Body of
            <<>> -> C1;
            _ -> h2_send_data(C1, 1, Body)
        end,
    h2_response(C2, 1);
request(http3, Config, Method, Path, Body, Limit) ->
    {ok, Conn} = roadrunner_quic_test_h3:connect(
        {127, 0, 0, 1}, ?config(port, Config), h3_opts(Limit)
    ),
    try
        Fields = [
            {~":method", Method},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", Path}
        ],
        {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, Fields, Body =:= <<>>),
        ok =
            case Body of
                <<>> -> ok;
                _ -> roadrunner_quic_test_h3:send_data(Conn, StreamId, Body, true)
            end,
        h3_response(Conn, StreamId)
    after
        _ = roadrunner_quic_test_h3:close(Conn)
    end.

%% A POST of `hello` whose client holds the body back for a 100 Continue,
%% sending it once the first response bytes arrive. The connection is kept
%% for `nothing_more/1`.
continue_request(Config, Path) ->
    continue_request(?config(protocol, Config), Config, Path).

continue_request(http1, Config, Path) ->
    Sock = h1_connect(Config),
    ok = gen_tcp:send(Sock, [
        ~"POST ",
        Path,
        ~" HTTP/1.1\r\nhost: x\r\ncontent-length: 5\r\nexpect: 100-continue\r\n",
        ~"connection: close\r\n\r\n"
    ]),
    {ok, First} = gen_tcp:recv(Sock, 0, 5000),
    ok = gen_tcp:send(Sock, ~"hello"),
    h1_parse(<<First/binary, (h1_recv_all(Sock))/binary>>, ~"POST");
continue_request(http2, Config, Path) ->
    %% A 2-byte stream window holds the response body back, so the stream
    %% is still open when the fun reads; it opens once the final HEADERS
    %% are in.
    C0 = h2_open(Config, [{4, 2}]),
    C1 = h2_send_headers(C0, 1, ~"POST", Path, false, [{~"expect", ~"100-continue"}]),
    C2 = h2_send_data(C1, 1, ~"hello"),
    h2_windowed_response(C2, [], <<>>);
continue_request(http3, Config, Path) ->
    %% As on HTTP/2, an 8-byte stream window holds the response back until
    %% the first bytes are in.
    {ok, Conn} = roadrunner_quic_test_h3:connect(
        {127, 0, 0, 1}, ?config(port, Config), #{stream_window => 8}
    ),
    Fields = [
        {~":method", ~"POST"},
        {~":scheme", ~"https"},
        {~":authority", ~"localhost"},
        {~":path", Path},
        {~"expect", ~"100-continue"}
    ],
    {ok, StreamId} = roadrunner_quic_test_h3:open_request(Conn, Fields, false),
    put(h3_stream, {Conn, StreamId}),
    receive
        {quic_test_stream, Conn, StreamId, First, Fin} ->
            ok = roadrunner_quic_test_h3:send_data(Conn, StreamId, ~"hello", true),
            ok = roadrunner_quic_test_conn:grant_stream_credit(Conn, StreamId, 100000),
            case Fin of
                true -> h3_frames(First, [], [], <<>>, complete);
                false -> h3_response(Conn, StreamId, First)
            end
    after 5000 -> ct:fail(no_response)
    end.

%% No bytes follow the response, once the fun has read the body.
nothing_more(Config) ->
    case ?config(protocol, Config) of
        http3 ->
            {Conn, StreamId} = erase(h3_stream),
            receive
                {quic_test_stream, Conn, StreamId, Bytes, _} -> ct:fail({after_response, Bytes});
                {quic_test_stream_error, Conn, StreamId, Reason} -> ct:fail({after_fin, Reason})
            after 500 -> ok
            end,
            _ = roadrunner_quic_test_h3:close(Conn),
            ok;
        _ ->
            %% HTTP/1.1 read to the close and HTTP/2 to the stream's end.
            ok
    end.

%% The response on stream 1, its window opened once the final HEADERS are
%% in.
h2_windowed_response(C, Statuses, Body) ->
    case h2_next_frame(C) of
        {{headers, 1, Flags, Fields}, C1} ->
            {_, Code} = lists:keyfind(~":status", 1, Fields),
            Status = binary_to_integer(Code),
            C2 =
                case Status >= 200 of
                    true -> h2_window_update(C1, 1, 1000);
                    false -> C1
                end,
            h2_windowed_ended(C2, Flags, [Status | Statuses], Body);
        {{data, 1, Flags, Data, _}, C1} ->
            h2_windowed_ended(C1, Flags, Statuses, <<Body/binary, Data/binary>>);
        {_Other, C1} ->
            h2_windowed_response(C1, Statuses, Body)
    end.

h2_windowed_ended(_C, Flags, Statuses, Body) when Flags band 16#01 =/= 0 ->
    {lists:reverse(Statuses), [], Body, complete};
h2_windowed_ended(C, _Flags, Statuses, Body) ->
    h2_windowed_response(C, Statuses, Body).

%% What a call over the client's header limit returns.
limit_error(Config) ->
    case ?config(protocol, Config) of
        http2 -> header_list_too_large;
        http3 -> field_section_too_large
    end.

%% The status and kind of the next request stop event.
stopped() ->
    receive
        {telemetry_event, [roadrunner, request, stop], #{status := Status, response_kind := Kind}} ->
            {Status, Kind}
    after 5000 -> ct:fail(no_request_stop)
    end.

%% No request exception event came (they fire before the stop that was
%% just received, on the same process).
no_exception() ->
    receive
        {telemetry_event, [roadrunner, request, exception], _} -> ct:fail(exception_reported)
    after 0 -> ok
    end.

%% The reason of the next request exception event.
crashed() ->
    receive
        {telemetry_event, [roadrunner, request, exception], #{reason := Reason}} -> Reason
    after 5000 -> ct:fail(no_request_exception)
    end.

result() ->
    receive
        {send_result, Result} -> Result
    after 5000 -> ct:fail(no_send_result)
    end.

%% --- HTTP/1.1 ---

h1_connect(Config) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}], 5000
    ),
    Sock.

h1_request(Method, Path, Extra, Body) ->
    Headers = [
        {~"host", ~"x"},
        {~"content-length", integer_to_binary(byte_size(Body))}
        | Extra
    ],
    [
        Method,
        ~" ",
        Path,
        ~" HTTP/1.1\r\n",
        [[N, ~": ", V, ~"\r\n"] || {N, V} <- Headers],
        ~"\r\n",
        Body
    ].

h1_recv_all(Sock) ->
    h1_recv_all(Sock, <<>>).

%% One response with a `content-length` body, off a connection that stays
%% open.
h1_recv_one(Sock, Acc) ->
    maybe
        [Head, Body] ?= binary:split(Acc, ~"\r\n\r\n"),
        {match, [Length]} ?=
            re:run(Head, ~"content-length: ([0-9]+)", [{capture, all_but_first, binary}]),
        true ?= byte_size(Body) >= binary_to_integer(Length),
        Acc
    else
        _ ->
            {ok, Data} = gen_tcp:recv(Sock, 0, 5000),
            h1_recv_one(Sock, <<Acc/binary, Data/binary>>)
    end.

h1_recv_all(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} -> h1_recv_all(Sock, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc
    end.

%% The statuses (interims first), the final response's headers, its body and
%% `complete` or `truncated` (a chunked body without its last chunk).
h1_parse(Bytes, Method) ->
    [Head, Rest] = binary:split(Bytes, ~"\r\n\r\n"),
    [StatusLine | Lines] = binary:split(Head, ~"\r\n", [global]),
    [_Version, Code | _] = binary:split(StatusLine, ~" ", [global]),
    Headers = [list_to_tuple(binary:split(Line, ~": ")) || Line <- Lines],
    case binary_to_integer(Code) of
        Status when Status < 200 ->
            {Statuses, Final, Body, End} = h1_parse(Rest, Method),
            {[Status | Statuses], Final, Body, End};
        Status ->
            {Body, End} = h1_body(Method, Headers, Rest),
            {[Status], Headers, Body, End}
    end.

h1_body(~"HEAD", _Headers, Rest) ->
    {Rest, complete};
h1_body(_Method, Headers, Rest) ->
    case proplists:get_value(~"transfer-encoding", Headers) of
        ~"chunked" -> dechunk(Rest, <<>>);
        undefined -> {Rest, complete}
    end.

dechunk(Bytes, Acc) ->
    case binary:split(Bytes, ~"\r\n") of
        [~"0", _Trailers] ->
            {Acc, complete};
        [SizeHex, Rest] ->
            Size = binary_to_integer(SizeHex, 16),
            case Rest of
                <<Chunk:Size/binary, "\r\n", Rest1/binary>> ->
                    dechunk(Rest1, <<Acc/binary, Chunk/binary>>);
                _ ->
                    {Acc, truncated}
            end;
        [_] ->
            {Acc, truncated}
    end.

%% --- HTTP/2 ---

h2_settings(unlimited) -> [];
h2_settings(Limit) -> [{6, Limit}].

h2_open(Config, Settings) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}], 5000
    ),
    ok = gen_tcp:send(Sock, [
        ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", roadrunner_http2_frame:encode({settings, 0, Settings})
    ]),
    #{
        sock => Sock,
        buf => <<>>,
        enc => roadrunner_http2_hpack:new_encoder(4096),
        dec => roadrunner_http2_hpack:new_decoder(4096)
    }.

h2_send_headers(C, StreamId, Method, Path, EndStream) ->
    h2_send_headers(C, StreamId, Method, Path, EndStream, []).

h2_send_headers(#{sock := Sock, enc := Enc} = C, StreamId, Method, Path, EndStream, Extra) ->
    Fields = [
        {~":method", Method},
        {~":scheme", ~"http"},
        {~":authority", ~"x"},
        {~":path", Path}
        | Extra
    ],
    {Block, Enc1} = roadrunner_http2_hpack:encode(Fields, Enc),
    Flags =
        case EndStream of
            true -> 16#04 bor 16#01;
            false -> 16#04
        end,
    ok = gen_tcp:send(
        Sock, roadrunner_http2_frame:encode({headers, StreamId, Flags, undefined, Block})
    ),
    C#{enc := Enc1}.

h2_send_data(#{sock := Sock} = C, StreamId, Body) ->
    ok = gen_tcp:send(Sock, roadrunner_http2_frame:encode({data, StreamId, 16#01, Body})),
    C.

h2_window_update(#{sock := Sock} = C, StreamId, Increment) ->
    ok = gen_tcp:send(
        Sock, roadrunner_http2_frame:encode({window_update, StreamId, Increment})
    ),
    C.

h2_response(C, StreamId) ->
    h2_response(C, StreamId, [], [], <<>>).

h2_response(C, StreamId, Statuses, Final, Body) ->
    case h2_next_frame(C) of
        {{headers, StreamId, Flags, Fields}, C1} ->
            case lists:keyfind(~":status", 1, Fields) of
                {_, Code} ->
                    Status = binary_to_integer(Code),
                    Final1 =
                        case Status < 200 of
                            true -> Final;
                            false -> Fields
                        end,
                    h2_ended(C1, StreamId, Flags, [Status | Statuses], Final1, Body);
                false ->
                    h2_ended(C1, StreamId, Flags, Statuses, Final, Body)
            end;
        {{data, StreamId, Flags, Data, _}, C1} ->
            h2_ended(C1, StreamId, Flags, Statuses, Final, <<Body/binary, Data/binary>>);
        {{rst_stream, StreamId, Code}, _C1} ->
            {lists:reverse(Statuses), Final, Body, {reset, Code}};
        {_Other, C1} ->
            h2_response(C1, StreamId, Statuses, Final, Body)
    end.

h2_ended(_C, _StreamId, Flags, Statuses, Final, Body) when Flags band 16#01 =/= 0 ->
    {lists:reverse(Statuses), Final, Body, complete};
h2_ended(C, StreamId, _Flags, Statuses, Final, Body) ->
    h2_response(C, StreamId, Statuses, Final, Body).

h2_next_frame(#{sock := Sock, buf := Buf, dec := Dec} = C) ->
    case roadrunner_http2_frame:parse(Buf, 16384) of
        {ok, {headers, StreamId, Flags, _Priority, Block}, Rest} ->
            {ok, Fields, Dec1} = roadrunner_http2_hpack:decode(Block, Dec),
            {{headers, StreamId, Flags, Fields}, C#{buf := Rest, dec := Dec1}};
        {ok, Frame, Rest} ->
            {Frame, C#{buf := Rest}};
        _More ->
            {ok, Data} = gen_tcp:recv(Sock, 0, 5000),
            h2_next_frame(C#{buf := <<Buf/binary, Data/binary>>})
    end.

%% --- HTTP/3 ---

h3_opts(unlimited) -> #{};
h3_opts(Limit) -> #{h3_settings => #{max_field_section_size => Limit}}.

h3_response(Conn, StreamId) ->
    h3_response(Conn, StreamId, <<>>).

h3_response(Conn, StreamId, Acc) ->
    receive
        {quic_test_stream, Conn, StreamId, Bytes, false} ->
            h3_response(Conn, StreamId, <<Acc/binary, Bytes/binary>>);
        {quic_test_stream, Conn, StreamId, Bytes, true} ->
            h3_frames(<<Acc/binary, Bytes/binary>>, [], [], <<>>, complete);
        {quic_test_stream_reset, Conn, StreamId, Code} ->
            h3_frames(Acc, [], [], <<>>, {reset, Code})
    after 5000 -> ct:fail(stream_not_ended)
    end.

h3_frames(<<>>, Statuses, Final, Body, End) ->
    {lists:reverse(Statuses), Final, Body, End};
h3_frames(Bytes, Statuses, Final, Body, End) ->
    case roadrunner_quic_test_h3:decode_frame(Bytes) of
        {ok, {headers, Block}, Rest} ->
            {ok, Fields} = roadrunner_qpack:decode(Block),
            case lists:keyfind(~":status", 1, Fields) of
                {_, Code} when Code < ~"200" ->
                    h3_frames(Rest, [binary_to_integer(Code) | Statuses], Final, Body, End);
                {_, Code} ->
                    h3_frames(Rest, [binary_to_integer(Code) | Statuses], Fields, Body, End);
                false ->
                    h3_frames(Rest, Statuses, Final, Body, End)
            end;
        {ok, {data, Data}, Rest} ->
            h3_frames(Rest, Statuses, Final, <<Body/binary, Data/binary>>, End);
        _Partial ->
            {lists:reverse(Statuses), Final, Body, End}
    end.
