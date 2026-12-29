-module(roadrunner_h3_listener_pool_tests).
-include_lib("eunit/include/eunit.hrl").

%% Tests the listener-level HTTP/3 sub-opts, nested under
%% `protocols => [{http3, #{...}}]`: the reuseport-pool `listeners` knob
%% the `max_streams_bidi` cap, and the `secret` the QUIC keys derive from.
%% Covers the validator's reject path (a
%% bad value fails listener start fast), the accept path (a tuned value
%% boots a listener cleanly), and that a custom `max_streams_bidi`
%% threads through to proto_opts. The pooling behaviour itself (parallel
%% inbound demux) is a perf property measured by the bench, not asserted
%% here.

all_test_() ->
    Tests = [
        fun invalid_listeners_opt_fails_listener_start/0,
        fun valid_listeners_opt_lets_listener_boot/0,
        fun custom_max_streams_bidi_threads_into_proto_opts/0,
        fun secret_keys_the_quic_pool/0,
        fun info_counts_dropped_datagrams/0
    ],
    [{spawn, T} || T <- Tests].

invalid_listeners_opt_fails_listener_start() ->
    %% A non-positive / non-integer / over-cap `listeners`, or an unknown
    %% sub-opt, surfaces at listener init/1 as
    %% `{invalid_listener_opt, protocols, _}`. The validator runs before
    %% the TLS-required check, so these need no `tls`.
    process_flag(trap_exit, true),
    BadCases = [
        #{listeners => 0},
        #{listeners => -1},
        #{listeners => 16#80000000},
        #{listeners => not_an_integer},
        #{unknown_h3_opt => 1},
        %% A secret shorter than 32 bytes, or not a binary.
        #{secret => <<1:248>>},
        #{secret => not_a_binary}
    ],
    [
        ?assertMatch(
            {error, {{invalid_listener_opt, protocols, _}, _}},
            roadrunner_listener:start_link(
                list_to_atom(
                    "h3_pool_test_invalid_" ++
                        integer_to_list(erlang:unique_integer([positive]))
                ),
                #{port => 0, protocols => [{http3, H3}]}
            )
        )
     || H3 <- BadCases
    ],
    ok.

valid_listeners_opt_lets_listener_boot() ->
    %% The validator's success path (an in-range count) plus the
    %% non-default pool wiring: boot a listener with a tuned `{http3, _}`
    %% entry. It comes up clean and stops clean.
    {ok, _} = application:ensure_all_started(ssl),
    Name = list_to_atom(
        "h3_pool_test_valid_" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    {ok, _} = roadrunner_listener:start_link(Name, #{
        port => 0,
        protocols => [{http3, #{listeners => 2}}],
        tls => roadrunner_test_certs:server_opts(),
        routes => roadrunner_keepalive_handler
    }),
    ok = roadrunner_listener:stop(Name).

custom_max_streams_bidi_threads_into_proto_opts() ->
    %% A tuned `max_streams_bidi` flattens to the `http3_max_streams_bidi`
    %% proto_opts key the QUIC pool reads when advertising the peer's
    %% bidirectional-stream cap in the transport parameters.
    {ok, _} = application:ensure_all_started(ssl),
    Name = list_to_atom(
        "h3_max_streams_bidi_test_" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        protocols => [{http3, #{max_streams_bidi => 256}}],
        tls => roadrunner_test_certs:server_opts(),
        routes => roadrunner_keepalive_handler
    }),
    State = sys:get_state(ListenerPid),
    ProtoOpts = roadrunner_test_proto_opts:to_map(element(4, State)),
    ?assertEqual(256, maps:get(http3_max_streams_bidi, ProtoOpts)),
    ok = roadrunner_listener:stop(Name).

secret_keys_the_quic_pool() ->
    %% A `secret` reaches the QUIC pool, whose stateless reset key derives
    %% from it as a registry made from the same secret does (so a restarted
    %% listener issues the same tokens), and stays out of the proto opts
    %% every connection process holds.
    {ok, _} = application:ensure_all_started(ssl),
    Name = list_to_atom(
        "h3_secret_test_" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    Secret = crypto:strong_rand_bytes(48),
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        protocols => [{http3, #{secret => Secret, listeners => 2}}],
        tls => roadrunner_test_certs:server_opts(),
        routes => roadrunner_keepalive_handler
    }),
    State = sys:get_state(ListenerPid),
    ?assertNot(
        lists:member(Secret, maps:values(roadrunner_test_proto_opts:to_map(element(4, State))))
    ),
    [QuicListener | _] = roadrunner_quic_listener_sup:get_listeners(element(7, State)),
    Registry = element(5, sys:get_state(QuicListener)),
    [Derived, Held] = [
        roadrunner_secret:reveal(roadrunner_quic_cid_registry:reset_key(R))
     || R <- [roadrunner_quic_cid_registry:new(Secret), Registry]
    ],
    ?assertEqual(Derived, Held),
    ok = roadrunner_listener:stop(Name).

info_counts_dropped_datagrams() ->
    %% What the pool's listeners drop, as more waits for a connection than may,
    %% shows in `info/1` as `dropped_datagrams`.
    {ok, _} = application:ensure_all_started(ssl),
    Name = list_to_atom(
        "h3_dropped_test_" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    {ok, ListenerPid} = roadrunner_listener:start_link(Name, #{
        port => 0,
        protocols => [{http3, #{listeners => 1}}],
        tls => roadrunner_test_certs:server_opts(),
        routes => roadrunner_keepalive_handler
    }),
    ?assertMatch(#{dropped_datagrams := 0}, roadrunner_listener:info(Name)),
    [QuicListener] = roadrunner_quic_listener_sup:get_listeners(
        element(7, sys:get_state(ListenerPid))
    ),
    Registry = element(5, sys:get_state(QuicListener)),
    %% A connection with as much waiting as it may have, but for a few bytes.
    Backlog = roadrunner_quic_backlog:new(),
    ok = atomics:put(Backlog, 1, 2 * 1048576 - 10),
    ok = roadrunner_quic_cid_registry:register_pair(
        Registry, ~"behind01", ~"behind02", self(), Backlog
    ),
    {ok, Client} = roadrunner_quic_socket:open(0),
    ok = roadrunner_quic_socket:send(
        Client, {127, 0, 0, 1}, roadrunner_listener:port(Name), <<16#40, "behind01", 0:160>>
    ),
    ok = until_dropped(Name),
    ?assertMatch(#{dropped_datagrams := 1}, roadrunner_listener:info(Name)),
    ok = roadrunner_quic_socket:close(Client),
    ok = roadrunner_listener:stop(Name).

%% The time limit of the test ends this if the datagram is never counted.
until_dropped(Name) ->
    case roadrunner_listener:info(Name) of
        #{dropped_datagrams := 0} -> until_dropped(Name);
        #{} -> ok
    end.
