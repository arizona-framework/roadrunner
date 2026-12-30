-module(roadrunner_secrets_SUITE).
-moduledoc """
No private key, password or HTTP/3 `secret` of a listener shows in a log, in
what a start returns or in what a running listener tells about itself.

Each case starts listeners with made-up secrets, in every form the options
take, over every protocol, and makes them fail or die in every way it can:
starts that fail, each process killed, and crashes with a state or arguments.
Then it searches the log and Roadrunner's own events, printed in full, for the
secrets.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("public_key/include/public_key.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    finds_a_secret_that_is_there/1,
    normal_starts/1,
    failed_starts/1,
    refused_options/1,
    failed_handshakes/1,
    changed_key_files/1,
    ssl_is_gone/1,
    ssl_process_ends/1,
    ssl_sender_ends/1,
    deaths/1,
    crash_of_a_connection/1,
    kinds_of_keys/1,
    introspection/1,
    tls_info/1,
    grpc_client/1,
    opened_in_few_places/1,
    no_process_left/1
]).
-export([log/2, event/4, handle/1, handle_info/3, found_at_the_limit/1]).

-define(PASSWORD, "a password 7319 nobody has").
%% One of digits only, given as a number.
-define(NUMBER, 730194625).
-define(NAME, ?MODULE).

suite() ->
    [{timetrap, {seconds, 120}}].

all() ->
    [
        finds_a_secret_that_is_there,
        normal_starts,
        failed_starts,
        refused_options,
        failed_handshakes,
        changed_key_files,
        ssl_is_gone,
        ssl_process_ends,
        ssl_sender_ends,
        deaths,
        crash_of_a_connection,
        kinds_of_keys,
        introspection,
        tls_info,
        grpc_client,
        opened_in_few_places,
        no_process_left
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started([ssl, telemetry, roadrunner]),
    %% A key of a kind `ssl` does not take.
    X25519 = public_key:generate_key({namedCurve, x25519}),
    Keys = #{
        ec => files(Config, "ec", key(secp256r1)),
        rsa => files(Config, "rsa", key(rsa)),
        x25519 => #{
            raw => [{x25519, X25519#'ECPrivateKey'.privateKey}],
            file => pem(?config(priv_dir, Config), "x25519_key", [
                {'PrivateKeyInfo', public_key:der_encode('PrivateKeyInfo', X25519), not_encrypted}
            ])
        }
    },
    [{keys, Keys}, {derived, derived()} | Config].

end_per_suite(_Config) ->
    {ok, _} = application:ensure_all_started(roadrunner),
    ok.

init_per_testcase(_Case, Config) ->
    Events = ets:new(events, [public, ordered_set]),
    #{level := Level} = logger:get_primary_config(),
    ok = logger:set_primary_config(level, all),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => Events, level => all}),
    ok = telemetry:attach_many(?MODULE, events(), fun ?MODULE:event/4, Events),
    %% All events are for the search, not for the console.
    Console = [{Id, L} || #{id := Id, level := L} <- logger:get_handler_config(), Id =/= ?MODULE],
    _ = [logger:set_handler_config(Id, level, none) || {Id, _} <- Console],
    [{events, Events}, {level, Level}, {console, Console} | Config].

end_per_testcase(_Case, Config) ->
    ok = stop(),
    _ = [logger:set_handler_config(Id, level, L) || {Id, L} <- ?config(console, Config)],
    ok = logger:remove_handler(?MODULE),
    ok = telemetry:detach(?MODULE),
    ok = logger:set_primary_config(level, ?config(level, Config)).

%% =============================================================================
%% Cases
%% =============================================================================

%% The search itself: it has to find each secret that is printed, or the other
%% cases say nothing.
finds_a_secret_that_is_there(Config) ->
    [
        begin
            logger:error("~p", [{a_state, [Secret], #{key => Secret}}]),
            ?assert(lists:member(Name, logged(Config)))
        end
     || #{raw := Raw} <- maps:values(?config(keys, Config)), {Name, Secret} <- Raw
    ],
    logger:error("~p", [{password, ?PASSWORD}]),
    ?assert(lists:member(password, logged(Config))),
    logger:error(#{password => <<?PASSWORD>>}),
    ?assert(lists:member(password, logged(Config))),
    logger:error(#{password => ?NUMBER}),
    ?assert(lists:member(number, logged(Config))),
    logger:error("~p", [#{secret => http3_secret()}]),
    ?assert(lists:member(http3_secret, logged(Config))).

%% Nothing goes wrong: at log level `info` a supervisor reports each child that
%% it started, with the arguments. The search has to have seen these reports.
normal_starts(Config) ->
    [
        begin
            {ok, _} = start(Opts),
            Texts = texts(Config),
            Unreported = [
                Module
             || Module <- [roadrunner_listener | [roadrunner_quic_listener || with_http3(Opts)]],
                not lists:any(fun(Text) -> reports_start_of(Module, Text) end, Texts)
            ],
            ?assertEqual({Name, []}, {Name, Unreported}),
            ?assertEqual({Name, []}, {Name, find(secrets(Config), Texts)}),
            ok = stop()
        end
     || {Name, Opts} <- listeners(Config)
    ].

reports_start_of(Module, Text) ->
    Started = ["started:.*mfargs,\\s*{\\s*", atom_to_list(Module), ",\\s*start_link,"],
    re:run(Text, Started, [dotall]) =/= nomatch.

with_http3(#{protocols := Protocols}) -> lists:keymember(http3, 1, Protocols);
with_http3(#{}) -> false.

%% A port that is taken: the options were fine, and the start fails late.
failed_starts(Config) ->
    {ok, Tcp} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, TcpPort} = inet:port(Tcp),
    {ok, Udp} = gen_udp:open(0, [{ip, {127, 0, 0, 1}}]),
    {ok, UdpPort} = inet:port(Udp),
    [
        begin
            Result = start(Opts#{port := Port}),
            ?assertMatch({error, _}, Result),
            no_secret({failed_start, Name}, Result, Config)
        end
     || {Name, Opts} <- listeners(Config),
        Port <- [
            case maps:get(protocols, Opts, [http1]) of
                [{http3, _}] -> UdpPort;
                _ -> TcpPort
            end
        ]
    ],
    ok = gen_tcp:close(Tcp),
    ok = gen_udp:close(Udp),
    %% Without the application there is nobody to ask, and the caller's error
    %% holds the request.
    ok = stop(),
    [
        no_secret(
            {not_running, Name}, raised(fun() -> roadrunner:start_listener(?NAME, Opts) end), Config
        )
     || {Name, Opts} <- listeners(Config)
    ].

%% Options that a start refuses, by us or by `ssl`.
refused_options(Config) ->
    [
        begin
            Result = start(options(#{protocols => Protocols, tls => TlsOpts})),
            ok = stop(),
            no_secret({refused, Name, Protocols}, Result, Config)
        end
     || {Name, TlsOpts} <- wrong_tls(Config),
        Protocols <- [[http1], [http1, http2], [http1, http3], [http3]]
    ],
    %% Options, or a name, that no function of the start takes, so that all the
    %% options are arguments of the call that fails.
    [
        begin
            Result = start(Given),
            ?assertMatch({error, {{Reason, _Stack}, _Child}}, Result),
            no_secret({Reason, Name}, Result, Config)
        end
     || {Name, Opts} <- listeners(Config),
        {Reason, Given} <- [
            {{invalid_listener_opt, port, missing}, maps:remove(port, Opts)},
            {listener_opts_are_no_map, maps:to_list(Opts)}
        ]
    ],
    [
        begin
            Raised = raised(fun() -> Start("no atom", Opts) end),
            ?assertMatch({listener_name_is_no_atom, _}, Raised),
            no_secret({listener_name_is_no_atom, Name}, Raised, Config)
        end
     || {Name, Opts} <- listeners(Config),
        Start <- [fun roadrunner:start_listener/2, fun roadrunner_listener:start_link/2]
    ],
    %% The options where a reload takes routes, of a listener that has a table.
    [
        begin
            Table = [{~"/", roadrunner_h3_test_handler}],
            {ok, Listener} = start(Opts#{routes => Table}),
            Result = roadrunner_listener:reload_routes(?NAME, Opts),
            ?assertEqual({error, routes_are_no_list}, Result),
            ?assertEqual(Listener, whereis(?NAME)),
            %% And of one that is not there.
            Raised = raised(fun() -> roadrunner_listener:reload_routes(misspelled, Opts) end),
            ?assertMatch({{noproc, _}, _}, Raised),
            ok = stop(),
            no_secret({reload, Name}, {Result, Raised}, Config)
        end
     || {Name, Opts} <- listeners(Config)
    ],
    %% The options of `ssl` under the name of each other option, in any shape.
    #{ec := #{tls := Files, cert := Cert, der := Der}} = ?config(keys, Config),
    Misplaced = [
        Shape(Given)
     || Given <- [
            lists:reverse(Files),
            maps:from_list(Files),
            {password, ?PASSWORD},
            [{key, {'PrivateKeyInfo', Der}}, {cert, Cert}]
        ],
        Shape <- [
            fun(TlsOpts) -> TlsOpts end,
            fun(TlsOpts) -> [TlsOpts] end,
            fun(TlsOpts) -> [{"/a", roadrunner_h3_test_handler, TlsOpts}] end,
            fun(TlsOpts) -> [#{path => "/a", handler => TlsOpts}] end,
            fun(TlsOpts) -> #{tls => TlsOpts} end
        ]
    ],
    [
        begin
            Results = [
                begin
                    Result = start((options(#{}))#{Name => Value}),
                    ok = stop(),
                    Result
                end
             || Value <- Misplaced
            ],
            no_secret({misplaced, Name}, Results, Config)
        end
     || Name <- option_names()
    ],
    %% HTTP/3's own secret, in options that contradict each other or are wrong.
    [
        begin
            Result = start(options(Opts)),
            ?assertMatch({error, _}, Result),
            no_secret({refused, Opts}, Result, Config)
        end
     || Http3 <- [
            {http3, #{secret => http3_secret()}},
            {http3, #{secret => http3_secret(), listeners => none}},
            {http3, [{secret, http3_secret()}]},
            {http3, #{secret => binary_to_list(http3_secret())}},
            {http3, #{misspelled => http3_secret()}},
            {http3, #{misspelled => binary_to_list(http3_secret())}},
            {http3, #{~"secret" => http3_secret()}},
            {http3, #{"secret" => http3_secret()}},
            {http3, #{opts => #{secret => http3_secret()}}},
            {http3, secret, http3_secret()},
            {http2, #{secret => http3_secret()}},
            {misspelled, #{secret => http3_secret()}},
            #{http3 => #{secret => http3_secret()}},
            [{http3, #{secret => http3_secret()}}]
        ],
        Protocols <- [[http1, Http3], [Http3, no_protocol], Http3],
        Opts <- [#{protocols => Protocols, tls => []}, #{protocols => Protocols}]
    ].

%% The same options where `ssl` sees them with each connection: behind a
%% balancer that sends the PROXY header first. The error goes into an event.
failed_handshakes(Config) ->
    [
        begin
            Started = start(options(#{proxy_protocol => true, tls => TlsOpts})),
            Told =
                case Started of
                    {ok, _} -> refused_client(fun proxy_client/0);
                    {error, _} -> Started
                end,
            ok = stop(),
            no_secret({failed_handshake, Name}, Told, Config)
        end
     || {Name, TlsOpts} <- wrong_tls(Config)
    ].

%% A key file that changes while the listener runs, as with a new certificate:
%% `ssl` reads it again in a handshake, on every kind of TLS listener.
changed_key_files(Config) ->
    #{
        ec := #{der := Der, locked := Locked, cert_file := CertFile},
        x25519 := #{file := X25519File}
    } = ?config(keys, Config),
    Good = {'PrivateKeyInfo', Der, not_encrypted},
    Entries = fun(File) ->
        {ok, Pem} = file:read_file(File),
        public_key:pem_decode(Pem)
    end,
    Tls = [{certfile, CertFile}, {keyfile, pem(?config(priv_dir, Config), "changing", [Good])}],
    [
        begin
            _ = pem(?config(priv_dir, Config), "changing", [Good]),
            {ok, _} = start(options(Opts#{tls => Tls})),
            _ = pem(?config(priv_dir, Config), "changing", Now),
            ok = ssl:clear_pem_cache(),
            Told = refused_client(Client),
            ok = stop(),
            no_secret({changed, Name}, Told, Config)
        end
     || {Opts, Client} <- [
            {#{}, fun tls_client/0}, {#{proxy_protocol => true}, fun proxy_client/0}
        ],
        {Name, Now} <- [
            {two_keys, [Good, Good]},
            {truncated, [
                {'PrivateKeyInfo', binary:part(Der, 0, byte_size(Der) - 7), not_encrypted}
            ]},
            {encrypted, Entries(Locked)},
            {other_kind, Entries(X25519File)}
        ]
    ].

%% A process of `ssl` that is gone, as while a node stops.
ssl_is_gone(Config) ->
    [
        begin
            {ok, _} = start(Opts#{tls := [{versions, Versions} | Tls]}),
            Sup = whereis(tls_connection_sup),
            ok = sys:suspend(Sup),
            _ = spawn(fun() -> client(Opts) end),
            ok = until_asked(Sup, 200),
            true = exit(Sup, kill),
            ok = stop(),
            ok = application:stop(ssl),
            {ok, _} = application:ensure_all_started(ssl),
            no_secret({ssl_is_gone, Name, Versions}, ok, Config)
        end
     || {Name, #{tls := Tls} = Opts} <- listeners(Config),
        lists:member(Name, [files, inline, certs_keys, sni_hosts, proxy, proxy_files]),
        Versions <- [['tlsv1.3'], ['tlsv1.3', 'tlsv1.2']]
    ].

%% The process that `ssl` runs a connection in ends while ours waits for it. Ours
%% goes its usual way, which gives the client's place back.
ssl_process_ends(Config) ->
    #{ec := #{der := Der}} = ?config(keys, Config),
    Reason = {for_a_reason, #{key => Der, password => ?PASSWORD}},
    [
        begin
            {ok, _} = start(Opts#{protocols => lingers(maps:get(protocols, Opts, [http1]))}),
            {ok, Sock} = connect(Opts, [
                {verify, verify_none}, {active, false}, {exit_on_close, false}
            ]),
            %% Refused. The client leaves its side open, so ours waits for what
            %% may still come.
            ok = ssl:send(Sock, ~"BAD\r\n\r\n"),
            ok = until(#{lingering => 1}, 600),
            [Conn] = [Pid || Pid <- processes(), module_of(Pid) =:= roadrunner_conn_loop],
            ok = until_it_waits_for_ssl(Conn, 200),
            {monitored_by, Monitors} = process_info(Conn, monitored_by),
            [SslPid] = [Pid || Pid <- Monitors, is_pid(Pid), module_of(Pid) =:= ssl_gen_statem],
            ok = sys:terminate(SslPid, Reason),
            ok = until(#{active_clients => 0}, 600),
            ok = ssl:close(Sock),
            ok = stop(),
            no_secret({ssl_process_ends, Name}, ok, Config)
        end
     || {Name, Opts} <- listeners(Config), has_tcp(Opts)
    ].

%% For longer than a slow machine takes for all of this.
lingers(Protocols) ->
    [
        case Protocol of
            http1 -> {http1, #{linger_timeout => 60_000}};
            _ -> Protocol
        end
     || Protocol <- Protocols
    ].

%% The process that `ssl` sends with ends in the middle of a send. The one that
%% receives goes on and keeps the socket open, so it is for ours to end.
ssl_sender_ends(Config) ->
    #{ec := #{tls := Files, der := Der}} = ?config(keys, Config),
    Reason = {for_a_reason, #{key => Der, password => ?PASSWORD}},
    Upgrade =
        ~"upgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-version: 13\r\nsec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n",
    [
        begin
            {ok, _} = start(options(#{tls => Files, routes => {Handler, self()}})),
            {ok, Sock} = tls_client(),
            ok = ssl:send(Sock, [~"GET /feed HTTP/1.1\r\nhost: a.test\r\n", Headers, ~"\r\n"]),
            Conn =
                receive
                    {Handler, Pid} -> Pid
                after 5000 -> ct:fail({no_session, Handler})
                end,
            Sender = sender_for(Conn),
            ok = sys:suspend(Sender),
            Conn ! {push, ~"more"},
            ok = until_asked(Sender, 200),
            ok = sys:terminate(Sender, Reason),
            ok = until(#{active_clients => 0}, 600),
            ok = ssl:close(Sock),
            ok = stop(),
            no_secret({ssl_sender_ends, Handler}, ok, Config)
        end
     || {Handler, Headers} <- [{roadrunner_ws_push_handler, Upgrade}, {?MODULE, []}]
    ].

%% The one that is asked to send what `Conn` pushes.
sender_for(Conn) ->
    1 = erlang:trace(Conn, true, [send]),
    Conn ! {push, ~"some"},
    Sender = asked_sender(Conn),
    1 = erlang:trace(Conn, false, [send]),
    Sender.

asked_sender(Conn) ->
    receive
        {trace, Conn, send, {'$gen_call', _, _}, Pid} ->
            case module_of(Pid) of
                tls_sender -> Pid;
                _ -> asked_sender(Conn)
            end
    after 5000 -> ct:fail(nothing_sent)
    end.

until_it_waits_for_ssl(Conn, Tries) when Tries > 0 ->
    {current_stacktrace, Stack} = process_info(Conn, current_stacktrace),
    case lists:keymember(ssl_gen_statem, 1, Stack) of
        true ->
            ok;
        false ->
            timer:sleep(5),
            until_it_waits_for_ssl(Conn, Tries - 1)
    end.

%% Until the listener's `info/1` holds `Wanted`.
until(Wanted, Tries) when Tries > 0 ->
    case maps:with(maps:keys(Wanted), roadrunner_listener:info(?NAME)) of
        Wanted ->
            ok;
        _ ->
            timer:sleep(10),
            until(Wanted, Tries - 1)
    end.

until_asked(Pid, Tries) when Tries > 0 ->
    case process_info(Pid, message_queue_len) of
        {message_queue_len, 0} ->
            timer:sleep(20),
            until_asked(Pid, Tries - 1);
        {message_queue_len, _} ->
            ok
    end.

%% What becomes of a client that a listener turns away: the event about it, or
%% what the client saw when there was none.
refused_client(Connect) ->
    Seen = telemetry_test:attach_event_handlers(self(), [[roadrunner, listener, accept_error]]),
    Self = self(),
    _ = spawn(fun() -> Self ! {Seen, raised(Connect)} end),
    Told =
        receive
            {[roadrunner, listener, accept_error], Seen, _, Meta} -> {event, Meta};
            {Seen, Result} -> {client, Result}
        after 7000 -> ct:fail(nothing_heard)
        end,
    ok = telemetry:detach(Seen),
    ?assertNotMatch({client, {ok, _}}, Told),
    %% Whatever it was, the client's place is free again.
    ok = until(#{active_clients => 0}, 600),
    Told.

%% As in `t:roadrunner_listener:opts/0`, but for `tls`.
option_names() ->
    [
        port,
        routes,
        middlewares,
        max_content_length,
        log,
        ws,
        request_timeout,
        tls_handshake_timeout,
        keep_alive_timeout,
        num_acceptors,
        num_listen_sockets,
        reuseport,
        accept_priority,
        max_keep_alive_requests,
        max_clients,
        max_concurrent_requests,
        max_lingering,
        overload_mode,
        socket_backlog,
        send_timeout,
        max_unsent_bytes,
        ip,
        ipv6_v6only,
        recv_buffer,
        idle_recv_buffer,
        kernel_recv_buffer,
        min_bytes_per_second,
        body_buffering,
        slot_reconciliation,
        graceful_drain,
        proxy_protocol,
        real_ip,
        rate_limit,
        hibernate_after,
        handler_spawn,
        protocols
    ].

wrong_tls(Config) ->
    #{
        ec := #{cert := Cert, der := Der, locked := Locked, cert_file := CertFile},
        x25519 := #{file := X25519File}
    } = ?config(keys, Config),
    CertOpt = {certfile, CertFile},
    Pem = public_key:pem_encode([{'PrivateKeyInfo', Der, not_encrypted}]),
    {ok, CertPem} = file:read_file(CertFile),
    Truncated = pem(?config(priv_dir, Config), "truncated_key", [
        {'PrivateKeyInfo', binary:part(Der, 0, byte_size(Der) - 7), not_encrypted}
    ]),
    [
        {wrong_password, [CertOpt, {keyfile, Locked}, {password, ?PASSWORD ++ "!"}]},
        {no_password, [CertOpt, {keyfile, Locked}]},
        {password_no_string, [CertOpt, {keyfile, Locked}, {password, {?PASSWORD}}]},
        {password_fun_crashes, [
            CertOpt, {keyfile, Locked}, {password, fun() -> error({no, ?PASSWORD}) end}
        ]},
        {key_kind, [CertOpt, {keyfile, X25519File}]},
        {truncated, [CertOpt, {keyfile, Truncated}]},
        {swapped, [{certfile, Locked}, {keyfile, CertFile}, {password, ?PASSWORD}]},
        {missing, [{certfile, "/no/such.pem"}, {keyfile, Locked}, {password, ?PASSWORD}]},
        {key_no_tuple, [{cert, Cert}, {key, Der}]},
        {key_type, [{cert, Cert}, {key, {ec, Der}}]},
        {cert_is_the_key, [{cert, [Der, Der]}, {key, {'PrivateKeyInfo', Der}}, {versions, []}]},
        {beside_a_bad_option, [
            {depth, ?PASSWORD}, CertOpt, {keyfile, Locked}, {password, ?PASSWORD}
        ]},
        {no_ca, [{verify, verify_peer}, CertOpt, {keyfile, Locked}, {password, ?PASSWORD}]},
        {versions_with_a_gap, [
            {versions, ['tlsv1.3', 'tlsv1.1']}, CertOpt, {keyfile, Locked}, {password, ?PASSWORD}
        ]},
        {an_option_for_clients, [
            {server_name_indication, "a.test"}, CertOpt, {keyfile, Locked}, {password, ?PASSWORD}
        ]},
        {no_tls, [{protocol, dtls}, CertOpt, {keyfile, Locked}, {password, ?PASSWORD}]},
        {stops_at_the_hello, [
            {handshake, hello}, CertOpt, {keyfile, Locked}, {password, ?PASSWORD}
        ]},
        {password_a_number, [CertOpt, {keyfile, Locked}, {~"password", ?NUMBER}]},
        {certs_keys, [{certs_keys, [#{cert => Cert, key => Der, password => ?PASSWORD}]}]},
        {certs_keys_no_maps, [{certs_keys, [[{cert, Cert}, {key, {'PrivateKeyInfo', Der}}]]}]},
        {certs_keys_a_map, [{certs_keys, #{cert => Cert, key => {'PrivateKeyInfo', Der}}}]},
        {certs_keys_password, [
            {certs_keys, [#{certfile => CertFile, keyfile => Locked, password => {?PASSWORD}}]}
        ]},
        {no_pairs, [?PASSWORD]},
        {improper_list, [CertOpt, {keyfile, Locked} | {password, ?PASSWORD}]},
        {key_and_no_certificate, [
            {certfile, Locked}, {key, {'ECPrivateKey', Der}}, {password, ?PASSWORD}
        ]},
        {password_an_atom, [CertOpt, {keyfile, Locked}, {password, list_to_atom(?PASSWORD)}]},
        {pem_for_its_file, [CertOpt, {keyfile, Pem}]},
        {pem_as_text, [CertOpt, {keyfile, binary_to_list(Pem)}]},
        {pem_in_one_line, [CertOpt, {keyfile, binary:replace(Pem, ~"\n", ~"\\n", [global])}]},
        {pem_with_both, [{certfile, <<Pem/binary, CertPem/binary>>}]},
        {der_for_its_file, [CertOpt, {keyfile, Der}]},
        {base64_for_its_file, [CertOpt, {keyfile, base64:encode(Der)}]},
        {no_list, #{keyfile => Locked, password => ?PASSWORD, key => Der}},
        {names_as_text, #{~"keyfile" => Locked, ~"password" => ?NUMBER}}
    ].

%% Every process of a running listener, killed, and the listener itself.
deaths(Config) ->
    [
        [
            begin
                {ok, Listener} = start(Opts),
                Client = client(Opts),
                case [Pid || {Pid, M} <- processes_of(Listener), M =:= Module] of
                    [Pid | _] ->
                        ok = kill(Pid, How),
                        no_secret({death, Name, Module, How}, ok, Config);
                    [] ->
                        ok
                end,
                close(Client),
                ok = stop(),
                no_secret({after_death, Name, Module, How}, ok, Config)
            end
         || Module <- modules_of(Opts), How <- [kill, {crashed, for_a_reason}]
        ]
     || {Name, Opts} <- listeners(Config)
    ].

%% A crash whose report names the arguments of the call: a message with a
%% shape that its functions do not match, sent to each kind of process.
crash_of_a_connection(Config) ->
    [
        begin
            {ok, Listener} = start(Opts),
            Client = client(Opts),
            [
                begin
                    Pid ! Message,
                    no_secret({crash, Name, Module, Message}, ok, Config)
                end
             || {Pid, Module} <- processes_of(Listener),
                Message <- [
                    {quic_datagram, no_peer, no_binary},
                    {quic_datagram, {{127, 0, 0, 1}, 1}, <<255:8, 0:9600>>, no_time},
                    {quic_call, self(), make_ref(), no_call},
                    {timeout, make_ref(), no_timer},
                    {'EXIT', self(), {crashed, for_a_reason}},
                    {udp, no_socket, no_ip, 0, <<1>>}
                ]
            ],
            close(Client),
            ok = stop(),
            no_secret({after_crash, Name}, ok, Config)
        end
     || {Name, Opts} <- listeners(Config)
    ].

%% HTTP/3 works with the kinds of keys that it signs with. The others are
%% refused at the start.
kinds_of_keys(Config) ->
    [
        begin
            #{tls := Tls, raw := Raw} = files(Config, atom_to_list(Kind), key(Kind)),
            Started = start(options(#{protocols => [http3], tls => Tls})),
            case Works of
                true -> ?assertEqual({ok, <<"ok">>}, {element(1, Started), get_h3()});
                false -> ?assertEqual(error, element(1, Started))
            end,
            ok = stop(),
            ?assertEqual({Kind, []}, {Kind, find(Raw, [printed(Started) | texts(Config)])})
        end
     || {Kind, Works} <- [
            {rsa, true},
            {rsa_pss, true},
            {secp256r1, true},
            {secp384r1, true},
            {secp521r1, true},
            {ed25519, true},
            {ed448, true},
            {secp256k1, false},
            {brainpoolP256r1, false}
        ]
    ].

key(rsa) ->
    public_key:generate_key({rsa, 2048, 65537});
key(rsa_pss) ->
    {key(rsa), #'RSASSA-PSS-params'{
        hashAlgorithm = #'HashAlgorithm'{algorithm = ?'id-sha256', parameters = 'NULL'},
        maskGenAlgorithm = #'MaskGenAlgorithm'{
            algorithm = ?'id-mgf1',
            parameters = #'HashAlgorithm'{algorithm = ?'id-sha256', parameters = 'NULL'}
        },
        saltLength = 32,
        trailerField = 1
    }};
key(Curve) ->
    public_key:generate_key({namedCurve, Curve}).

%% What a running listener and each of its processes tell when asked.
introspection(Config) ->
    [
        begin
            {ok, Listener} = start(Opts),
            Client = client(Opts),
            {ok, Child} = supervisor:get_childspec(roadrunner_sup, ?NAME),
            %% A log of `sys` keeps what the listener gets and answers.
            ok = sys:log(Listener, true),
            #{max_waiting_clients := Most} = Info = roadrunner_listener:info(?NAME),
            %% It still reads the sockets, which reach it as a secret.
            ?assertEqual(has_tcp(Opts), Most > 0),
            Told = [
                Child,
                Info,
                roadrunner:listeners(),
                persistent_term:get()
                | [told_by(Pid, Module) || {Pid, Module} <- processes_of(Listener)]
            ],
            close(Client),
            ok = stop(),
            no_secret({introspection, Name}, Told, Config)
        end
     || {Name, Opts} <- listeners(Config)
    ].

%% What a handler gets about the connection of a request, which it may log.
tls_info(Config) ->
    [
        begin
            {ok, _} = start(Opts#{routes => {?MODULE, self()}}),
            {ok, Sock} = connect(Opts, [
                {verify, verify_none}, {versions, [Version]}, {active, false}
            ]),
            ok = ssl:send(Sock, ~"GET / HTTP/1.1\r\nhost: a.test\r\n\r\n"),
            #{tls_info := {ok, Items}} =
                Info =
                receive
                    {about_the_connection, About} -> About
                after 5000 -> ct:fail({no_request, Name, Version})
                end,
            ?assertMatch(
                #{protocol := Version, selected_cipher_suite := #{}}, maps:from_list(Items)
            ),
            _ = ssl:close(Sock),
            ok = stop(),
            %% The bytes as they are too, for a term that is there as a binary.
            Bytes = term_to_binary(Info),
            Bare = [
                Secret
             || {Secret, Value} <- secrets(Config),
                binary:match(Bytes, as_in_a_term(Value)) =/= nomatch
            ],
            ?assertEqual({Name, Version, []}, {Name, Version, Bare}),
            no_secret({tls_info, Name, Version}, Info, Config)
        end
     || {Name, Opts} <- listeners(Config),
        has_tcp(Opts),
        Version <- ['tlsv1.3', 'tlsv1.2']
    ].

as_in_a_term(Number) when is_integer(Number) -> binary:encode_unsigned(Number, little);
as_in_a_term(Bytes) -> Bytes.

handle(#{target := ~"/feed"} = Req) ->
    roadrunner_req:state(Req) ! {?MODULE, self()},
    {{loop, 200, [{~"content-type", ~"text/event-stream"}], no_state}, Req};
handle(Req) ->
    roadrunner_req:state(Req) !
        {about_the_connection, #{
            tls_info => roadrunner_req:tls_info(Req),
            peercert => roadrunner_req:peercert(Req),
            sockname => roadrunner_req:sockname(Req)
        }},
    {{200, [], ~"ok"}, Req}.

handle_info({push, Data}, Push, State) ->
    _ = Push(Data),
    {ok, State};
handle_info({roadrunner_disconnect, _}, _Push, State) ->
    {ok, State}.

connect(#{proxy_protocol := true}, TlsOpts) -> proxy_client(TlsOpts);
connect(#{}, TlsOpts) -> tls_client(TlsOpts).

%% A client of gRPC takes TLS options too, for its own certificate.
grpc_client(Config) ->
    {ok, Listen} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Listen),
    [
        no_secret(
            {grpc_client, Name},
            raised(fun() -> roadrunner_grpc_client:connect({127, 0, 0, 1}, Port, Opts) end),
            Config
        )
     || {Name, Wrong} <- wrong_tls(Config),
        %% Without this it stops at the missing CA certificates.
        TlsOpts <- [[{verify, verify_none} | Wrong] || is_list(Wrong)] ++ [Wrong],
        Opts <- [
            #{tls => TlsOpts, connect_timeout => 300},
            [{tls, TlsOpts}, {connect_timeout, 300}]
        ]
    ],
    ok = gen_tcp:close(Listen).

%% `roadrunner_redact:with_secret/2` keeps a secret out of an error of the call that
%% needs it. So nothing else opens one, but for two places that see to it themselves:
%% `roadrunner_listener:init/1` guards all it does, and a signer names only its scheme, or
%% nothing where it is tried on a certificate.
opened_in_few_places(_Config) ->
    {ok, Xref} = xref:start([]),
    ok = xref:set_default(Xref, [{verbose, false}, {warnings, false}]),
    Beam = code:where_is_file("roadrunner_secret.beam"),
    {ok, _} = xref:add_directory(Xref, filename:dirname(Beam)),
    {ok, Callers} = xref:q(Xref, "domain(E || roadrunner_secret:reveal/1)"),
    stopped = xref:stop(Xref),
    ?assertEqual(
        [
            {roadrunner_listener, reveal_opts, 1},
            {roadrunner_quic_tls_auth, is_key_in, 2},
            {roadrunner_quic_tls_auth, sign, 2},
            {roadrunner_quic_tls_auth, signs_for, 2},
            {roadrunner_redact, with_secret, 2}
        ],
        lists:sort(Callers)
    ).

%% With no process left, the start of one fails and shows its arguments to
%% whoever asked for it. On a node of its own, as the limit is the node's.
no_process_left(Config) ->
    PaArgs = lists:append([["-pa", Dir] || Dir <- code:get_path()]),
    {ok, Peer, _Node} = peer:start_link(#{
        connection => standard_io, args => ["+P", "1024" | PaArgs]
    }),
    try
        ?assertEqual([], peer:call(Peer, ?MODULE, found_at_the_limit, [Config], 60000))
    after
        peer:stop(Peer)
    end.

found_at_the_limit(Config0) ->
    {ok, _} = application:ensure_all_started([ssl, telemetry, roadrunner]),
    Config = init_per_testcase(no_process_left, Config0),
    [
        {Name, Secret}
     || {Name, Opts} <- listeners(Config),
        Secret <- find(secrets(Config), at_the_limit(Opts, Config))
    ].

%% A second listener, a client of gRPC, and a client of the first listener.
at_the_limit(#{tls := Tls} = Opts, Config) ->
    {ok, _} = start(Opts),
    Port = roadrunner_listener:port(?NAME),
    Others = until_the_limit([]),
    {error, _} = Refused = raised(fun() -> roadrunner:start_listener(another, Opts) end),
    Told = [
        Refused,
        raised(fun() -> roadrunner_grpc_client:connect({127, 0, 0, 1}, Port, #{tls => Tls}) end),
        raised(fun() ->
            {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [{active, false}]),
            gen_tcp:recv(Sock, 0, 1000)
        end)
    ],
    _ = [exit(Pid, kill) || {Pid, _Mon} <- Others],
    ok = lists:foreach(
        fun({_Pid, Mon}) ->
            receive
                {'DOWN', Mon, process, _, _} -> ok
            end
        end,
        Others
    ),
    ok = stop(),
    [printed(Told) | texts(Config)].

until_the_limit(Others) ->
    try spawn_monitor(fun() -> timer:sleep(infinity) end) of
        Other -> until_the_limit([Other | Others])
    catch
        error:system_limit -> Others
    end.

told_by(Pid, Module) ->
    %% The others take no `sys` messages.
    Answer = [
        roadrunner_listener,
        supervisor,
        roadrunner_quic_listener,
        roadrunner_quic_connection,
        roadrunner_conn_loop_http3
    ],
    Asked =
        case lists:member(Module, Answer) of
            true -> raised(fun() -> {sys:get_status(Pid, 1000), sys:get_state(Pid, 1000)} end);
            false -> not_asked
        end,
    {Asked, proc_lib:get_label(Pid), process_info(Pid, [dictionary, current_stacktrace, links])}.

%% =============================================================================
%% Listeners
%% =============================================================================

%% Each form of the options, over each protocol.
listeners(Config) ->
    #{ec := Ec, rsa := Rsa} = ?config(keys, Config),
    #{tls := Files, cert := Cert, der := Der, locked := Locked, cert_file := CertFile} = Ec,
    Inline = [{cert, Cert}, {key, {'PrivateKeyInfo', Der}}],
    CertsKeys = [
        {certs_keys, [
            #{certfile => CertFile, keyfile => Locked, password => fun() -> ?PASSWORD end},
            #{cert => Cert, key => {'PrivateKeyInfo', Der}, password => ?PASSWORD}
        ]}
    ],
    Sni = [{sni_hosts, [{"a.test", Files}, {"b.test", Inline}]} | Files],
    Http3 = with_secret(),
    [
        {Name, options(Opts)}
     || {Name, Opts} <- [
            {files, #{tls => Files}},
            {rsa_files, #{tls => maps:get(tls, Rsa), protocols => [http1, http2]}},
            {inline, #{tls => Inline, protocols => [http1, http2]}},
            {certs_keys, #{tls => CertsKeys}},
            {sni_hosts, #{tls => Sni}},
            {proxy, #{tls => Inline, proxy_protocol => true}},
            {proxy_files, #{tls => Files, proxy_protocol => true}},
            {http3_files, #{tls => Files, protocols => [Http3]}},
            {http3_rsa, #{tls => maps:get(tls, Rsa), protocols => [Http3]}},
            {http3_certs_keys, #{tls => CertsKeys, protocols => [Http3]}},
            {all_protocols, #{tls => Inline, protocols => [http1, http2, Http3]}}
        ]
    ].

options(Opts) ->
    maps:merge(
        #{
            port => 0,
            ip => {127, 0, 0, 1},
            num_acceptors => 2,
            routes => roadrunner_h3_test_handler
        },
        Opts
    ).

start(Opts) ->
    {ok, _} = application:ensure_all_started(roadrunner),
    {ok, _} = roadrunner_test_event_handler:start(),
    roadrunner:start_listener(?NAME, Opts).

%% What `Fun` returns or raises.
raised(Fun) ->
    try
        Fun()
    catch
        _:Reason:Stack -> {Reason, Stack}
    end.

%% The whole application, as its supervisor gives up when too many listeners
%% die within a few seconds. Its children first, through the supervisor: so it
%% restarts none of them while the application stops.
stop() ->
    _ = raised(fun() ->
        [
            supervisor:terminate_child(roadrunner_sup, Id)
         || {Id, _, _, _} <- supervisor:which_children(roadrunner_sup)
        ]
    end),
    _ = application:stop(roadrunner),
    ok.

has_tcp(Opts) ->
    maps:get(protocols, Opts, [http1]) =/= [with_secret()].

with_secret() ->
    {http3, #{secret => http3_secret()}}.

http3_secret() ->
    ~"the secret of HTTP/3's tokens, 41 bytes!!".

%% A client in the middle of something, so the connection's processes are there.
client(#{protocols := [{http3, _}]}) ->
    {h3, h3_client()};
client(#{proxy_protocol := true}) ->
    {ok, Sock} = proxy_client(),
    {tls, Sock};
client(#{}) ->
    {ok, Sock} = tls_client(),
    {tls, Sock}.

tls_client() ->
    tls_client([{verify, verify_none}]).

tls_client(TlsOpts) ->
    ssl:connect({127, 0, 0, 1}, roadrunner_listener:port(?NAME), TlsOpts, 5000).

proxy_client() ->
    proxy_client([{verify, verify_none}]).

proxy_client(TlsOpts) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, roadrunner_listener:port(?NAME), [
        binary, {active, false}, {exit_on_close, false}
    ]),
    ok = gen_tcp:send(Sock, ~"PROXY TCP4 192.0.2.1 192.0.2.2 1 2\r\n"),
    ssl:connect(Sock, TlsOpts, 5000).

close({tls, Sock}) ->
    ssl:close(Sock);
close({h3, Client}) ->
    Client ! close,
    ok.

%% In a process of its own: it dies with its connection.
h3_client() ->
    Self = self(),
    Port = roadrunner_listener:port(?NAME),
    Pid = spawn(fun() ->
        {ok, Conn} = roadrunner_bench_client:open("127.0.0.1", Port, h3),
        Self ! {self(), open},
        receive
            close -> roadrunner_bench_client:close(Conn)
        end
    end),
    receive
        {Pid, open} -> Pid
    after 10000 -> ct:fail(no_http3_connection)
    end.

get_h3() ->
    {ok, Conn} = roadrunner_bench_client:open("127.0.0.1", roadrunner_listener:port(?NAME), h3),
    {ok, 200, _Headers, Body, Conn1} = roadrunner_bench_client:request(Conn, ~"GET", ~"/", [], ~""),
    _ = roadrunner_bench_client:close(Conn1),
    iolist_to_binary(Body).

%% =============================================================================
%% Processes
%% =============================================================================

%% The listener and all processes that hang on it, with the module each runs.
processes_of(Listener) ->
    Stop = [whereis(roadrunner_sup), self()],
    [{Pid, module_of(Pid)} || Pid <- linked([Listener], Stop, [])] ++
        [
            {Pid, module_of(Pid)}
         || Pid <- processes(), lists:member(module_of(Pid), connection_modules())
        ].

linked([], _Stop, Seen) ->
    lists:reverse(Seen);
linked([Pid | Rest], Stop, Seen) ->
    case lists:member(Pid, Seen) orelse lists:member(Pid, Stop) orelse process_info(Pid, links) of
        true -> linked(Rest, Stop, Seen);
        undefined -> linked(Rest, Stop, Seen);
        {links, Links} -> linked([P || P <- Links, is_pid(P)] ++ Rest, Stop, [Pid | Seen])
    end.

connection_modules() ->
    [roadrunner_quic_connection, roadrunner_conn_loop, roadrunner_conn_loop_http3].

module_of(Pid) ->
    case proc_lib:initial_call(Pid) of
        {supervisor, _, _} -> supervisor;
        {Module, _, _} -> Module;
        false -> none
    end.

modules_of(#{protocols := [{http3, _}]}) ->
    [roadrunner_listener, supervisor, roadrunner_quic_listener, roadrunner_quic_connection] ++
        [roadrunner_conn_loop_http3];
modules_of(#{protocols := [http1, http2, {http3, _}]} = Opts) ->
    modules_of(maps:remove(protocols, Opts)) ++ [supervisor, roadrunner_quic_listener];
modules_of(#{}) ->
    [roadrunner_listener, roadrunner_acceptor, roadrunner_conn_loop].

kill(Pid, How) ->
    Mon = monitor(process, Pid),
    exit(Pid, How),
    receive
        {'DOWN', Mon, process, Pid, _} -> ok
    after 1000 -> ok
    end.

%% =============================================================================
%% The search
%% =============================================================================

%% As the default handler prints it, and with all that is in it: on a single
%% line a supervisor's report leaves out the arguments of its child.
log(#{msg := Message} = Event, #{config := Events}) ->
    case is_ssl() of
        true ->
            ok;
        false ->
            Text = logger_formatter:format(Event, #{
                depth => unlimited, chars_limit => unlimited, single_line => false
            }),
            ok = store(Events, unicode:characters_to_binary(Text)),
            store(Events, printed(Message))
    end.

%% Whether it is a process of `ssl` that logs, in which a handler runs. What it
%% says of its own is not Roadrunner's.
is_ssl() ->
    case get('$ancestors') of
        undefined -> false;
        Ancestors -> lists:member(ssl_sup, Ancestors)
    end.

%% The events that a user's handler gets, and may log.
event(Name, _Measurements, Meta, Events) ->
    store(Events, printed({Name, Meta})).

events() ->
    [
        [roadrunner, listener, Event]
     || Event <- [accept, accept_error, conn_close, conn_rejected, slots_reconciled]
    ] ++
        [[roadrunner, request, Event] || Event <- [start, stop, exception, rejected, throttled]].

store(Events, Text) ->
    true = ets:insert(Events, {erlang:unique_integer([monotonic]), Text}),
    ok.

%% All that was logged since the last look, a moment after the last event.
texts(Config) ->
    Events = ?config(events, Config),
    settle(Events, ets:info(Events, size)),
    Texts = [Text || {_, Text} <- ets:tab2list(Events)],
    true = ets:delete_all_objects(Events),
    Texts.

settle(Events, Size) ->
    timer:sleep(40),
    case ets:info(Events, size) of
        Size -> ok;
        More -> settle(Events, More)
    end.

no_secret(Where, Told, Config) ->
    ?assertEqual({Where, []}, {Where, find(secrets(Config), [printed(Told) | texts(Config)])}).

logged(Config) ->
    find(secrets(Config), texts(Config)).

printed(Term) ->
    unicode:characters_to_binary(io_lib:format("~0p ~w", [Term, Term])).

secrets(Config) ->
    [{password, <<?PASSWORD>>}, {number, ?NUMBER}, {http3_secret, http3_secret()}] ++
        ?config(derived, Config) ++
        lists:append([Raw || #{raw := Raw} <- maps:values(?config(keys, Config))]).

%% The keys that the QUIC listeners make from their `secret`.
derived() ->
    Registry = roadrunner_quic_cid_registry:new(http3_secret()),
    [
        {Name, roadrunner_secret:reveal(roadrunner_quic_cid_registry:Name(Registry))}
     || Name <- [reset_key, token_key]
    ].

%% The names of the secrets that the texts hold: as text, as a list of bytes
%% or as a number, whatever way they are printed. A part of each is enough.
find(Secrets, Texts) ->
    Clean = [re:replace(Text, "\\s", "", [global, {return, binary}]) || Text <- Texts],
    lists:usort([
        Name
     || {Name, Secret} <- Secrets,
        Way <- ways(Secret),
        Text <- Clean,
        binary:match(Text, Way) =/= nomatch
    ]).

ways(Secret) when is_integer(Secret) ->
    case integer_to_binary(Secret) of
        <<_:100/binary, Part:60/binary, _/binary>> -> [Part];
        Digits -> [Digits]
    end;
ways(Secret) ->
    Part = binary:part(Secret, byte_size(Secret) div 3, 10),
    Numbers = iolist_to_binary(lists:join($,, [integer_to_binary(B) || <<B>> <= Part])),
    [Numbers | [re:replace(Part, "\\s", "", [global, {return, binary}]) || is_text(Part)]].

is_text(Part) ->
    lists:all(fun(B) -> B >= 32 andalso B < 127 end, binary_to_list(Part)).

%% =============================================================================
%% Keys and files
%% =============================================================================

%% A certificate and its key as DER and as files, the key's encrypted.
files(Config, Name, Key) ->
    Dir = ?config(priv_dir, Config),
    #{cert := Cert} = public_key:pkix_test_root_cert(Name, [{key, Key}, {digest, sha256}]),
    Der = public_key:der_encode('PrivateKeyInfo', Key),
    {_, LockedDer, _} = Entry = roadrunner_test_certs:encrypted_key(Key, ?PASSWORD),
    CertFile = pem(Dir, Name ++ "_cert", [{'Certificate', Cert, not_encrypted}]),
    Locked = pem(Dir, Name ++ "_key", [Entry]),
    #{
        cert => Cert,
        cert_file => CertFile,
        der => Der,
        locked => Locked,
        tls => [{certfile, CertFile}, {keyfile, Locked}, {password, ?PASSWORD}],
        raw => [
            {{Name, private}, private(Key)},
            {{Name, encrypted}, LockedDer},
            {{Name, as_text}, pem_line(Der)}
            | rsa_numbers(Name, Key)
        ]
    }.

%% The numbers of an RSA key that nobody else may know, as bytes too: that is how
%% what signs keeps them.
rsa_numbers(Name, #'RSAPrivateKey'{privateExponent = Exponent, prime1 = P1, prime2 = P2}) ->
    [
        {{Name, private_bytes}, binary:encode_unsigned(Exponent)}
        | [
            {{Name, prime}, Prime}
         || Number <- [P1, P2], Prime <- [Number, binary:encode_unsigned(Number)]
        ]
    ];
rsa_numbers(Name, {#'RSAPrivateKey'{} = Key, _PssParams}) ->
    rsa_numbers(Name, Key);
rsa_numbers(_Name, #'ECPrivateKey'{}) ->
    [].

%% A line of the key as PEM has it.
pem_line(Der) ->
    case base64:encode(Der) of
        <<_:64/binary, Line:64/binary, _/binary>> -> Line;
        Short -> Short
    end.

%% The part of a key that nobody else may know.
private(#'ECPrivateKey'{privateKey = Bytes}) -> Bytes;
private(#'RSAPrivateKey'{privateExponent = Exponent}) -> Exponent;
private({#'RSAPrivateKey'{} = Key, _PssParams}) -> private(Key).

pem(Dir, Name, Entries) ->
    roadrunner_test_certs:pem_file(Dir, Name, Entries).
