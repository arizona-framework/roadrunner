-module(roadrunner_protocols_SUITE).
-moduledoc """
A listener serves the protocols it lists and no other, over TLS with every
kind of ALPN offer and over plain TCP. A client that is refused can read why.
""".

-behaviour(ct_suite).

-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1, end_per_testcase/2]).
-export([
    http1_client/1,
    http2_client/1,
    refusal_says_why/1,
    request_in_pieces/1,
    neither_protocol/1,
    silent_client_is_closed/1,
    settings_follow_the_preface_at_once/1,
    drain_says_goaway/1,
    alpn_of_the_operator_does_not_enable_http1/1
]).
%% Event handler callback.
-export([forward/4]).

-define(PREFACE, ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n").
-define(GET, ~"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n").

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [
        http1_client,
        http2_client,
        refusal_says_why,
        request_in_pieces,
        neither_protocol,
        silent_client_is_closed,
        settings_follow_the_preface_at_once,
        drain_says_goaway,
        alpn_of_the_operator_does_not_enable_http1
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = roadrunner_test_event_handler:start(),
    Config.

end_per_suite(_Config) ->
    ok.

end_per_testcase(_Case, _Config) ->
    _ = telemetry:detach(?MODULE),
    _ = whereis(?MODULE) =/= undefined andalso roadrunner_listener:stop(?MODULE),
    ok.

%% --- cases ---

http1_client(_Config) ->
    each_listener(fun(Port, Transport, Protocols) ->
        [
            ?assertEqual(
                {Transport, Protocols, Alpn, http1_expected(Protocols, Alpn)},
                {Transport, Protocols, Alpn, talk(Port, Transport, Alpn, ?GET)}
            )
         || Alpn <- offers(Transport), Alpn =/= [~"h2"], Alpn =/= [~"h2", ~"http/1.1"]
        ]
    end).

http2_client(_Config) ->
    each_listener(fun(Port, Transport, Protocols) ->
        [
            ?assertEqual(
                {Transport, Protocols, Alpn, http2_expected(Transport, Protocols, Alpn)},
                {Transport, Protocols, Alpn, talk(Port, Transport, Alpn, http2_get())}
            )
         || Alpn <- offers(Transport), Alpn =/= [~"http/1.1"], Alpn =/= [~"h2", ~"http/1.1"]
        ]
    end).

refusal_says_why(_Config) ->
    ok = telemetry:attach(
        ?MODULE, [roadrunner, request, rejected], fun ?MODULE:forward/4, self()
    ),
    [
        begin
            Port = start(Transport, [http2]),
            [
                begin
                    [Head, Got] = binary:split(
                        ask(Port, Transport, none, Request), ~"\r\n\r\n"
                    ),
                    ?assertMatch(<<"HTTP/1.1 505 ", _/binary>>, Head),
                    ?assertNotEqual(nomatch, binary:match(Head, ~"\r\nconnection: close")),
                    ?assertEqual(Said, binary:match(Got, ~"HTTP/1.1 is not enabled") =/= nomatch),
                    receive
                        {rejected, Meta} -> ?assertMatch(#{reason := http1_not_enabled}, Meta)
                    after 5000 -> error(no_event)
                    end
                end
             || {Request, Said} <- [
                    {?GET, true},
                    %% Shorter than HTTP/2's preface.
                    {~"GET / HTTP/1.0\r\n\r\n", true},
                    {~"PUT /a HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\nhi", true},
                    {~"CONNECT a:1 HTTP/1.1\r\nHost: a:1\r\n\r\n", true},
                    {~"HEAD / HTTP/1.1\r\nHost: x\r\n\r\n", false}
                ]
            ],
            ok = roadrunner_listener:stop(?MODULE)
        end
     || Transport <- [tcp, tls]
    ].

request_in_pieces(_Config) ->
    Port = start(tcp, [http2]),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}, {nodelay, true}]),
    [
        begin
            ok = gen_tcp:send(Sock, Piece),
            %% Its own read on the server.
            timer:sleep(20)
        end
     || Piece <- [~"P", ~"OST /a/long/path/of/a/request HT", ~"TP/1.1\r", ~"\n"]
    ],
    ?assertMatch(<<"HTTP/1.1 505 ", _/binary>>, recv_all({gen_tcp, Sock}, <<>>)).

%% Not a request either: HTTP/2 closes, as it does for a wrong preface.
neither_protocol(_Config) ->
    Port = start(tcp, [http2]),
    [
        ?assertMatch([{settings, 0, _}, {window_update, 0, _}], frames(ask(Port, tcp, none, Bytes)))
     || Bytes <- [~"INVALID CONNECTION PREFACE\r\n\r\n", ~"PRI * HTTP/2.0\r\n\r\nXX\r\n\r\n"]
    ].

%% By the time to open HTTP/2, whatever `request_timeout` is: a silent client
%% must not hold its place longer.
silent_client_is_closed(_Config) ->
    Key = {roadrunner_conn_loop_http2, handshake_timeout},
    ok = persistent_term:put(Key, 100),
    try
        [
            begin
                Port = start(Transport, Protocols, #{request_timeout => 60_000}),
                ?assertEqual(<<>>, ask(Port, Transport, none, <<>>)),
                ?assertEqual(<<>>, ask(Port, Transport, none, ~"PRI * ")),
                ?assertEqual(<<>>, ask(Port, Transport, none, ~"GET /unfinish")),
                %% The preface, and then nothing: all but our own SETTINGS.
                ?assertMatch(
                    [{settings, 0, _}, {window_update, 0, _}],
                    frames(ask(Port, Transport, none, ?PREFACE))
                ),
                ok = roadrunner_listener:stop(?MODULE)
            end
         || {Transport, Protocols} <- [{tcp, [http2]}, {tls, [http2]}, {tls, [http2, http3]}]
        ]
    after
        persistent_term:erase(Key)
    end.

%% A gRPC client sends the preface and waits for the server's SETTINGS.
settings_follow_the_preface_at_once(_Config) ->
    [
        begin
            Port = start(Transport, Protocols),
            {ok, Sock} = connect(Port, Transport, none),
            ok = send(Sock, ?PREFACE),
            {Mod, Raw} = Sock,
            %% Far below the 10 s a client has to open HTTP/2.
            {ok, Bytes} = Mod:recv(Raw, 9, 2000),
            ?assertMatch(<<_Length:24, 4, _Flags, 0:32>>, Bytes),
            ok = close(Sock),
            ok = roadrunner_listener:stop(?MODULE)
        end
     || {Transport, Protocols} <- [
            {tcp, [http2]}, {tcp, [http1, http2]}, {tls, [http2]}, {tls, [http2, http3]}
        ]
    ].

drain_says_goaway(_Config) ->
    ok = telemetry:attach(
        ?MODULE, [roadrunner, listener, accept], fun ?MODULE:forward/4, self()
    ),
    Port = start(tcp, [http2]),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    receive
        {accept, _} -> ok
    after 5000 -> error(not_accepted)
    end,
    _ = roadrunner_listener:drain(?MODULE, 2000),
    ?assertMatch(
        [{settings, 0, _}, {window_update, 0, _}, {goaway, _, no_error, _}],
        frames(recv_all({gen_tcp, Sock}, <<>>))
    ).

%% An ALPN list of the operator's own names a protocol, it does not enable it.
alpn_of_the_operator_does_not_enable_http1(_Config) ->
    Port = start(tls, [http2], #{
        tls => [
            {alpn_preferred_protocols, [~"h2", ~"http/1.1"]}
            | roadrunner_test_certs:server_opts()
        ]
    }),
    ?assertEqual(505, talk(Port, tls, [~"http/1.1"], ?GET)),
    ?assertEqual(http2, talk(Port, tls, [~"h2"], http2_get())).

%% --- what is expected ---

http1_expected(Protocols, Alpn) when Alpn =:= none; Alpn =:= [~"http/1.1"] ->
    case {lists:member(http1, Protocols), Alpn} of
        {true, _} -> 200;
        {false, none} -> 505;
        {false, _} -> no_application_protocol
    end;
http1_expected(_Protocols, _Unknown) ->
    no_application_protocol.

%% Without ALPN a TLS connection is HTTP/1.1 where that is served.
http2_expected(Transport, Protocols, none) ->
    case {lists:member(http2, Protocols), lists:member(http1, Protocols)} of
        {true, false} -> http2;
        {true, true} when Transport =:= tcp -> http2;
        _ -> 400
    end;
http2_expected(tls, Protocols, [~"h2"]) ->
    case lists:member(http2, Protocols) of
        true -> http2;
        false -> no_application_protocol
    end;
http2_expected(tls, _Protocols, _Unknown) ->
    no_application_protocol.

%% --- helpers ---

%% Every combination with a TCP protocol; HTTP/3 needs TLS.
each_listener(Fun) ->
    [
        begin
            _ = Fun(start(Transport, Protocols), Transport, Protocols),
            ok = roadrunner_listener:stop(?MODULE)
        end
     || {Transport, Protocols} <- [
            {tcp, [http1]},
            {tcp, [http2]},
            {tcp, [http1, http2]},
            {tcp, [http2, http1]},
            {tls, [http1]},
            {tls, [http2]},
            {tls, [http1, http2]},
            {tls, [http2, http1]},
            {tls, [http1, http3]},
            {tls, [http2, http3]},
            {tls, [http3, http2]},
            {tls, [http1, http2, http3]}
        ]
    ].

offers(tcp) -> [none];
offers(tls) -> [none, [~"http/1.1"], [~"h2"], [~"h2", ~"http/1.1"], [~"unknown"]].

start(Transport, Protocols) ->
    start(Transport, Protocols, #{}).

start(Transport, Protocols, Opts) ->
    Tls =
        case Transport of
            tls -> #{tls => roadrunner_test_certs:server_opts()};
            tcp -> #{}
        end,
    {ok, _} = roadrunner_listener:start_link(
        ?MODULE,
        maps:merge(
            Tls#{port => 0, protocols => Protocols, routes => roadrunner_hello_handler}, Opts
        )
    ),
    roadrunner_listener:port(?MODULE).

%% The preface, a SETTINGS frame and one GET.
http2_get() ->
    {Block, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", ~"/"}
        ],
        roadrunner_http2_hpack:new_encoder(4096)
    ),
    [
        ?PREFACE,
        roadrunner_http2_frame:encode({settings, 0, []}),
        roadrunner_http2_frame:encode({headers, 1, 5, undefined, iolist_to_binary(Block)})
    ].

%% The status of an HTTP/1.1 answer, `http2` when the request was answered in
%% HTTP/2, or the alert that ended the handshake.
talk(Port, Transport, Alpn, Bytes) ->
    case connect(Port, Transport, Alpn) of
        {error, {tls_alert, {Alert, _}}} ->
            Alert;
        {ok, Sock} ->
            ok = send(Sock, Bytes),
            answer(Sock, <<>>)
    end.

answer(_Sock, <<"HTTP/1.1 ", Status:3/binary, _/binary>>) ->
    binary_to_integer(Status);
answer(Sock, Acc) ->
    case http2_answered(Acc) of
        true ->
            close(Sock),
            http2;
        false ->
            {ok, Data} = recv(Sock),
            answer(Sock, <<Acc/binary, Data/binary>>)
    end.

http2_answered(Bytes) ->
    lists:keymember(headers, 1, frames(Bytes)).

%% The whole HTTP/2 frames in `Bytes`.
frames(Bytes) ->
    case roadrunner_http2_frame:parse(Bytes, 16384) of
        {ok, Frame, Rest} -> [Frame | frames(Rest)];
        {more, _} -> []
    end.

%% All that comes until the server closes.
ask(Port, Transport, Alpn, Bytes) ->
    {ok, Sock} = connect(Port, Transport, Alpn),
    ok = send(Sock, Bytes),
    recv_all(Sock, <<>>).

connect(Port, tcp, none) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    {ok, {gen_tcp, Sock}};
connect(Port, tls, Alpn) ->
    Offer = [{alpn_advertised_protocols, Alpn} || Alpn =/= none],
    Opts = [binary, {active, false}, {verify, verify_none}, {log_level, none} | Offer],
    case ssl:connect({127, 0, 0, 1}, Port, Opts, 5000) of
        {ok, Sock} -> {ok, {ssl, Sock}};
        {error, _} = Error -> Error
    end.

send({Mod, Sock}, Bytes) -> Mod:send(Sock, Bytes).

recv({Mod, Sock}) -> Mod:recv(Sock, 0, 5000).

close({Mod, Sock}) -> Mod:close(Sock).

recv_all(Sock, Acc) ->
    case recv(Sock) of
        {ok, Data} -> recv_all(Sock, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc
    end.

forward([roadrunner, _, Event], _Measurements, Metadata, Pid) ->
    Pid ! {Event, Metadata}.
