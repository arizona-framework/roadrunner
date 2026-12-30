-module(roadrunner_http2_stream_worker_tests).
-include_lib("eunit/include/eunit.hrl").

%% h2 worker mirrors the h1 path's `set_request_logger_metadata/1`
%% call so any `?LOG_*` from inside a handler running under h2 has
%% `request_id` (and `method`/`path`/`peer`) attached. Without the
%% call, an h2 handler's logs are uncorrelated.
%%
%% Drives the worker directly: the test process plays the conn,
%% receives the worker's one-way `{h2_send_response, ...}`, and
%% decodes the probe handler's body to inspect the logger metadata
%% the worker installed.
logger_metadata_set_in_h2_worker_test_() ->
    {spawn, fun() ->
        StreamId = 1,
        ConnPid = self(),
        Req = #{
            method => ~"GET",
            target => ~"/",
            version => {2, 0},
            headers => [{~"host", ~"x"}],
            body => <<>>,
            bindings => #{},
            peer => {{127, 0, 0, 1}, 12345},
            scheme => https,
            request_id => ~"deadbeefdeadbeef",
            listener_name => http2_worker_md_test
        },
        ProtoOpts = roadrunner_test_proto_opts:new(#{
            dispatch =>
                {handler, roadrunner_logger_probe_handler,
                    fun roadrunner_logger_probe_handler:handle/1, undefined},
            middlewares => [],
            handler_spawn_opts => [{fullsweep_after, 0}],
            tls_handshake_timeout => 5000
        }),
        {WorkerPid, MonRef} = roadrunner_http2_stream_worker:start(
            ConnPid, StreamId, Req, ProtoOpts, infinity, undefined
        ),
        Body = recv_response_body(StreamId),
        ok = recv_worker_exit(MonRef, WorkerPid),
        Probe = binary_to_term(Body, [safe]),
        Md = maps:get(logger_metadata, Probe),
        ?assertEqual(~"deadbeefdeadbeef", maps:get(request_id, Md)),
        ?assertEqual(~"GET", maps:get(method, Md)),
        ?assertEqual(~"/", maps:get(path, Md)),
        ?assertEqual({{127, 0, 0, 1}, 12345}, maps:get(peer, Md))
    end}.

%% A buffered body reaches the conn as one binary when it is mostly small
%% pieces (each would be copied onto the conn's heap) or over one DATA
%% frame, and as the handler's iolist when it has at least 64 bytes for
%% each piece, list cells counted, so its large binaries go by reference
%% with no copy.
handover_test_() ->
    Kb = binary:copy(~"x", 1024),
    B128 = binary:copy(~"y", 128),
    B127 = binary:copy(~"z", 127),
    B200 = binary:copy(~"w", 200),
    B16000 = binary:copy(~"v", 16000),
    Empties = [lists:duplicate(100000, []), B16000],
    Deep = lists:foldl(fun(_, Acc) -> [Acc] end, B200, lists:seq(1, 100000)),
    Many = [~"ab" || _ <- lists:seq(1, 1000)],
    Over = [Kb || _ <- lists:seq(1, 17)],
    [
        ?_assertEqual({[Kb, [Kb, ~"1"]], 2049}, handed_over([Kb, [Kb, ~"1"]])),
        ?_assertEqual({[B128, B128], 256}, handed_over([B128, B128])),
        ?_assertEqual({<<B128/binary, B127/binary>>, 255}, handed_over([B128, B127])),
        ?_assertEqual({B16000, 16000}, handed_over(Empties)),
        ?_assertEqual({B200, 200}, handed_over(Deep)),
        ?_assertEqual({[], 0}, handed_over([])),
        ?_assertEqual({<<>>, 0}, handed_over(<<>>)),
        ?_assertEqual({Kb, 1024}, handed_over(Kb)),
        ?_assertEqual({~"ab", 2}, handed_over([$a, $b])),
        ?_assertEqual({iolist_to_binary(Many), 2000}, handed_over(Many)),
        ?_assertEqual({iolist_to_binary(Over), 17408}, handed_over(Over)),
        ?_assertEqual(
            {[binary:copy(Kb, 8), binary:copy(Kb, 8)], 16384},
            handed_over([binary:copy(Kb, 8), binary:copy(Kb, 8)])
        ),
        ?_assertError(badarg, handed_over([Kb, not_iodata])),
        ?_assertError(badarg, handed_over([not_iodata | Many]))
    ].

handed_over(Body) ->
    200 = roadrunner_http2_stream_worker:emit_handler_response(self(), 1, handler, {200, [], Body}),
    receive
        {h2_send_response, 1, 200, [], Data, Size, []} -> {Data, Size}
    after 1000 -> error(no_h2_send_response)
    end.

recv_response_body(StreamId) ->
    receive
        {h2_send_response, StreamId, _Status, _Headers, Bin, _BodyLen, []} ->
            Bin
    after 1000 ->
        error(no_h2_send_response)
    end.

recv_worker_exit(MonRef, WorkerPid) ->
    receive
        {'DOWN', MonRef, process, WorkerPid, normal} -> ok
    after 1000 ->
        error(no_worker_exit)
    end.
