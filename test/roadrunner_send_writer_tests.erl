-module(roadrunner_send_writer_tests).
-include_lib("eunit/include/eunit.hrl").

%% `roadrunner_send_writer` driven with a stand-in protocol writer: the
%% edges the protocol suites do not reach.

no_tuple_headers_leaves_the_call_headers_test() ->
    Self = self(),
    Emit = fun({reply, Status, Headers, _Body} = Op, _Req) ->
        Self ! {emitted, Op},
        {ok, Status, Headers}
    end,
    Fun = fun(Req) ->
        ok = roadrunner_send:reply(200, [{~"x-call", ~"1"}], ~"b", Req),
        Req
    end,
    ?assertMatch(
        {done, {buffered, 200, [{~"x-call", ~"1"}]}, #{}},
        roadrunner_send_writer:run(?MODULE, Fun, [], request(), Emit)
    ),
    ?assertEqual(
        {reply, 200, [{~"x-call", ~"1"}], ~"b"},
        receive
            {emitted, Op} -> Op
        after 0 -> none
        end
    ).

interim_response_says_nothing_of_content_test() ->
    %% The headers of the final response may be sent ahead with it as they are.
    Self = self(),
    Emit = fun
        ({inform, 103, Headers}, _Req) ->
            Self ! {interim, Headers},
            ok;
        ({reply, Status, Headers, _Body}, _Req) ->
            {ok, Status, Headers}
    end,
    Link = {~"link", ~"</app.css>; rel=preload"},
    Headers = [{~"content-length", ~"1"}, Link, {~"Transfer-Encoding", ~"chunked"}],
    Fun = fun(Req) ->
        ok = roadrunner_send:inform(103, Headers, Req),
        ok = roadrunner_send:reply(200, Headers, ~"b", Req),
        Req
    end,
    ?assertMatch(
        {done, {buffered, 200, Headers}, #{}},
        roadrunner_send_writer:run(?MODULE, Fun, [], request(), Emit)
    ),
    ?assertEqual(
        [Link],
        receive
            {interim, Interim} -> Interim
        after 0 -> none
        end
    ).

vary_from_both_is_combined_test() ->
    Emit = fun({reply, Status, Headers, _Body}, _Req) -> {ok, Status, Headers} end,
    Fun = fun(Req) ->
        ok = roadrunner_send:reply(200, [{~"vary", ~"accept-encoding"}], ~"b", Req),
        Req
    end,
    {done, {buffered, 200, Headers}, _} = roadrunner_send_writer:run(
        ?MODULE, Fun, [{~"vary", ~"Origin"}, {~"x-mw", ~"1"}], request(), Emit
    ),
    ?assertEqual(~"accept-encoding, Origin", proplists:get_value(~"vary", Headers)),
    ?assertEqual(~"1", proplists:get_value(~"x-mw", Headers)),
    ?assertEqual(1, length(proplists:get_all_values(~"vary", Headers))).

failed_stream_head_returns_the_error_test() ->
    Send = fun(_Data, _Fin) -> ok end,
    ?assertEqual({error, closed}, roadrunner_send_writer:started({error, closed}, Send)),
    ?assertEqual({ok, Send}, roadrunner_send_writer:started(ok, Send)).

send_tuple_has_no_returned_kind_test() ->
    %% Its kind is the response its fun sent; a send tuple reaching the
    %% returned-shape helper is a dispatch bug, not a buffered response.
    ?assertError(
        function_clause,
        roadrunner_conn:response_kind({send, [], fun(Req) -> Req end})
    ),
    ?assertEqual(buffered, roadrunner_conn:response_kind({200, [], <<>>})).

crash_in_the_protocol_writer_cuts_the_response_test() ->
    %% Part of the response may be out when the writer crashes: no 500 is
    %% sent after it, and the response counts as open, to be cut.
    Emit = fun({stream, _, _}, _Req) -> error(wire_failed) end,
    Fun = fun(Req) ->
        {ok, _Send} = roadrunner_send:stream(200, [], Req),
        Req
    end,
    ?assertMatch(
        {crashed, error, wire_failed, _, open},
        roadrunner_send_writer:run(?MODULE, Fun, [], request(), Emit)
    ).

shutdown_inside_the_protocol_writer_is_a_crash_test() ->
    %% A `{shutdown, _}` exit is a quiet stop only from the fun: raised inside
    %% the protocol's writer, part of the response may be out, so it is cut.
    Emit = fun({stream, _, _}, _Req) -> exit({shutdown, wire_gone}) end,
    Fun = fun(Req) ->
        {ok, _Send} = roadrunner_send:stream(200, [], Req),
        Req
    end,
    ?assertMatch(
        {crashed, exit, {shutdown, wire_gone}, _, open},
        roadrunner_send_writer:run(?MODULE, Fun, [], request(), Emit)
    ).

reply_writer_crash_is_before_the_response_test() ->
    %% A whole response goes out in one write, after anything that raises (a body
    %% that is no iodata), so the crash is answered 500.
    Emit = fun({reply, _, _, Body}, _Req) -> iolist_size(Body) end,
    ?assertMatch(
        {crashed, error, badarg, _, none},
        roadrunner_send_writer:run(
            ?MODULE,
            fun(Req) -> roadrunner_send:reply(200, [], not_iodata, Req) end,
            [],
            request(),
            Emit
        )
    ).

websocket_writer_crash_is_before_the_response_test() ->
    %% An upgrade is answered in one write, after anything that raises (an
    %% option HTTP/1.1 cannot run a session with): its crash comes before
    %% any response, so the fun is answered 500, or can still answer.
    Emit = fun
        ({websocket, _Mod, _State, _Opts}, _Req) -> error(invalid_opts);
        ({reply, Status, Headers, _Body}, _Req) -> {ok, Status, Headers}
    end,
    Upgrade = fun(Req) ->
        ok = roadrunner_send:websocket(?MODULE, undefined, #{}, Req),
        Req
    end,
    ?assertMatch(
        {crashed, error, invalid_opts, _, none},
        roadrunner_send_writer:run(?MODULE, Upgrade, [], request(), Emit)
    ),
    Recover = fun(Req) ->
        ?assertError(invalid_opts, roadrunner_send:websocket(?MODULE, undefined, #{}, Req)),
        ?assertEqual(none, roadrunner_send:status(Req)),
        ok = roadrunner_send:reply(400, [], ~"no upgrade", Req),
        Req
    end,
    ?assertMatch(
        {done, {buffered, 400, []}, _},
        roadrunner_send_writer:run(?MODULE, Recover, [], request(), Emit)
    ).

caught_writer_crash_is_a_handler_bug_test() ->
    %% A fun that swallows the writer's crash and returns leaves a response
    %% in an unknown state: that is a crash as well, which cuts it.
    Emit = fun({stream, _, _}, _Req) -> error(wire_failed) end,
    Fun = fun(Req) ->
        try
            roadrunner_send:stream(200, [], Req)
        catch
            error:wire_failed -> ok
        end,
        Req
    end,
    ?assertEqual(
        {crashed, error, unfinished_response, [], open},
        roadrunner_send_writer:run(?MODULE, Fun, [], request(), Emit)
    ).

%% A request no `{send, ...}` fun holds, such as the one a middleware
%% sees, raises `not_in_send_fun` too.
calls_outside_a_send_fun_raise_test() ->
    Req = #{method => ~"GET"},
    ?assertError(not_in_send_fun, roadrunner_send:status(Req)),
    ?assertError(not_in_send_fun, roadrunner_send:inform(103, [], Req)),
    ?assertError(not_in_send_fun, roadrunner_send:reply(200, [], ~"", Req)),
    ?assertError(not_in_send_fun, roadrunner_send:stream(200, [], Req)),
    ?assertError(not_in_send_fun, roadrunner_send_writer:monitor_connection(Req)).

request() ->
    #{method => ~"GET", version => {1, 1}, headers => []}.
