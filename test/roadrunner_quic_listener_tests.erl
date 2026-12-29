-module(roadrunner_quic_listener_tests).

-include_lib("eunit/include/eunit.hrl").

-define(M, roadrunner_quic_listener).
-define(REG, roadrunner_quic_cid_registry).
-define(QUIC_V1, 16#00000001).
%% A version this server does not support (not v1, not the version-0 marker).
-define(UNSUPPORTED, 16#FF000001).
-define(DCID, <<1, 2, 3, 4, 5, 6, 7, 8>>).
-define(SCID, <<5, 5, 5, 5>>).

%% The routing decision is pure given the registry, so its branches are
%% covered here with crafted headers; the side-effecting spawn, the Version
%% Negotiation send, and the process loop live in roadrunner_quic_listener_SUITE.

%% The options of a listener, which its start does not take: they are an
%% argument of what fails.
failed_start_does_not_show_the_options_test() ->
    _ = process_flag(trap_exit, true),
    ?assertMatch(
        {error, {function_clause, [{?M, start, 1, _} | _]}},
        ?M:start_link(#{port => 0, signer => ~"a key"})
    ).

classify_forwards_to_registered_connection_test() ->
    Registry = ?REG:new(),
    ok = ?REG:register_pair(Registry, ?DCID, <<9, 9, 9, 9, 9, 9, 9, 9>>, self(), backlog),
    ?assertEqual({forward, self(), backlog}, ?M:classify(v1_initial(?DCID), Registry)).

%% A short-header (1-RTT) packet routes to its connection by the fixed-length
%% destination id, the demux the established-connection hot path relies on.
classify_forwards_short_header_to_registered_connection_test() ->
    Registry = ?REG:new(),
    ok = ?REG:register_pair(Registry, ?DCID, <<9, 9, 9, 9, 9, 9, 9, 9>>, self(), backlog),
    ?assertEqual({forward, self(), backlog}, ?M:classify(short_header(?DCID), Registry)).

%% A v1 Initial to an unknown id spawns, capturing both the routing destination
%% id and the client's source id (the latter is what the server's replies are
%% addressed to, RFC 9000 §7.2): the two are distinct.
classify_spawns_for_v1_initial_to_unknown_cid_test() ->
    ?assertEqual({spawn, ?DCID, ?SCID}, ?M:classify(v1_initial_min(?DCID), ?REG:new())).

classify_drops_malformed_datagram_test() ->
    ?assertEqual(drop, ?M:classify(<<>>, ?REG:new())).

%% A short header to an unknown id too small to hold a Stateless Reset (21
%% bytes, RFC 9000 §10.3) is no valid packet: dropped, unanswered. So is one
%% of exactly 21 bytes, since a reset answering it would have to be smaller
%% (§10.3.3).
classify_drops_short_header_to_unknown_cid_test() ->
    ?assertEqual(drop, ?M:classify(short_header(?DCID), ?REG:new())),
    ?assertEqual(drop, ?M:classify(short_header_of(21), ?REG:new())).

%% RFC 9000 §10.3: a larger short header to an unknown id draws a Stateless
%% Reset for its destination id, at any size up to the 1200-byte floor.
classify_resets_short_header_to_unknown_cid_test() ->
    ?assertEqual({stateless_reset, ?DCID}, ?M:classify(short_header_of(22), ?REG:new())),
    ?assertEqual({stateless_reset, ?DCID}, ?M:classify(pad(short_header(?DCID)), ?REG:new())).

%% RFC 9000 §10.3.1: a short header to an unknown id ending in a client's
%% stateless reset token goes to the connection holding the token, which
%% decides whether it is a reset, rather than drawing one of ours.
classify_forwards_client_reset_token_to_its_connection_test() ->
    Registry = ?REG:new(),
    Token = <<16#77:128>>,
    ok = ?REG:add_reset(Registry, Token, self(), backlog),
    Reset = <<16#40, (crypto:strong_rand_bytes(20))/binary, Token/binary>>,
    ?assertEqual({forward, self(), backlog}, ?M:classify(Reset, Registry)),
    ?assertMatch({stateless_reset, _}, ?M:classify(Reset, ?REG:new())).

%% RFC 9000 §10.3, §10.3.3: a reset answering a packet of up to 43 bytes is
%% one byte shorter; one answering a larger packet is 43 to 64 bytes, never
%% as large as the packet.
reset_size_test() ->
    ?assertEqual(21, ?M:reset_size(22)),
    ?assertEqual(42, ?M:reset_size(43)),
    ?assertEqual(43, ?M:reset_size(44)),
    Sizes = [?M:reset_size(Trigger) || Trigger <- lists:seq(44, 1500), _ <- [1, 2]],
    ?assert(lists:all(fun(Size) -> Size >= 43 andalso Size =< 64 end, Sizes)),
    ?assert(lists:member(64, Sizes)).

%% RFC 9000 §10.3.3: at most 100 resets go out in one second; the count
%% starts over in the next.
reset_budget_test() ->
    {ok, First} = ?M:reset_budget(7, undefined),
    ?assertEqual({7, 1}, First),
    Full = lists:foldl(
        fun(_, Acc) ->
            {ok, Next} = ?M:reset_budget(7, Acc),
            Next
        end,
        First,
        lists:seq(2, 100)
    ),
    ?assertEqual({7, 100}, Full),
    ?assertEqual(exhausted, ?M:reset_budget(7, Full)),
    ?assertEqual({ok, {8, 1}}, ?M:reset_budget(8, Full)).

%% The budget of connections for clients not validated yet, however many
%% listeners share it: no handshake timeout sees more than its count start,
%% one at least, and a listener left alone never runs out.
unvalidated_budget_holds_its_count_test() ->
    lists:foreach(
        fun({MaxClients, Period}) ->
            Count = max(1, MaxClients div 4),
            Budget = ?M:new_unvalidated_budget(Count, Period),
            Start = erlang:monotonic_time(microsecond) + 1000000,
            Step = max(1, Period * 1000 div (3 * Count)),
            Taken = [
                Now
             || Now <- lists:seq(Start, Start + 3 * Period * 1000, Step),
                ?M:take_unvalidated(Budget, Now, seen(Budget))
            ],
            ?assertEqual(Start, hd(Taken)),
            ?assert(most_within(Period * 1000, Taken) =< Count)
        end,
        [{1, 5000}, {16, 5000}, {40, 5000}, {160, 5000}, {1000, 100}, {2000, 5000}]
    ).

%% Another listener took from the budget since this one looked: it looks again.
unvalidated_budget_race_test() ->
    Budget = ?M:new_unvalidated_budget(4, 5000),
    Seen = seen(Budget),
    Now = Seen + 1000000,
    ?assert(?M:take_unvalidated(Budget, Now, Seen)),
    ?assertNot(?M:take_unvalidated(Budget, Now, Seen)),
    ?assertNot(?M:take_unvalidated(Budget, Now, seen(Budget))).

seen({Ref, _Interval, _Burst}) ->
    atomics:get(Ref, 1).

%% The most of these ascending times any window of `Width` holds.
most_within(Width, Times) ->
    lists:max([
        length(lists:takewhile(fun(T) -> T < From + Width end, lists:nthtail(N, Times)))
     || {N, From} <- lists:enumerate(0, Times)
    ]).

%% RFC 9000 §5.2.2: a server MUST drop an unsupported-version packet below the
%% 1200-byte floor rather than answer it with Version Negotiation.
classify_drops_small_unsupported_version_test() ->
    ?assertEqual(drop, ?M:classify(unsupported_version(?DCID, ?SCID), ?REG:new())).

%% RFC 9000 §14.1: a v1 Initial below the 1200-byte datagram floor is discarded,
%% so it never spawns even though its header is a well-formed v1 Initial.
classify_drops_small_v1_initial_to_unknown_cid_test() ->
    ?assertEqual(drop, ?M:classify(v1_initial(?DCID), ?REG:new())).

%% Only a long-header *Initial* (type 00) spawns; a v1 long header of another
%% type (here Handshake, type 10) to an unknown id is dropped even at the floor
%% (a supported version is never answered with Version Negotiation).
classify_drops_v1_handshake_to_unknown_cid_test() ->
    ?assertEqual(drop, ?M:classify(pad(v1_handshake(?DCID)), ?REG:new())).

%% RFC 9000 §5.2.2/§17.2.1: an unsupported-version long header at the floor is
%% answered with Version Negotiation, reporting the client's ids (the caller
%% swaps them onto the wire).
classify_triggers_version_negotiation_for_unsupported_version_test() ->
    SCID = <<7, 7, 7>>,
    ?assertEqual(
        {version_negotiation, ?DCID, SCID},
        ?M:classify(pad(unsupported_version(?DCID, SCID)), ?REG:new())
    ).

%% RFC 9000 §6.1: a received Version Negotiation packet (version 0) MUST NOT be
%% answered with another Version Negotiation packet.
classify_does_not_answer_a_version_negotiation_test() ->
    ?assertEqual(drop, ?M:classify(pad(long_header(16#C0, 0, ?DCID, ?SCID)), ?REG:new())).

%% RFC 9000 §17.2.1: connection-id length MUST NOT gate the Version Negotiation
%% decision, so an unsupported version carried with an id longer than v1 allows
%% (which dcid/2 cannot read) is still answered.
classify_version_negotiation_ignores_connection_id_length_test() ->
    BigDCID = binary:copy(<<3>>, 30),
    SCID = <<7, 7, 7>>,
    ?assertEqual(
        {version_negotiation, BigDCID, SCID},
        ?M:classify(pad(unsupported_version(BigDCID, SCID)), ?REG:new())
    ).

%% A well-formed long header (first byte, version, DCID, SCID); body-less, so
%% below the §14.1 floor until padded.
long_header(FirstByte, Version, DCID, SCID) ->
    <<FirstByte, Version:32, (byte_size(DCID)), DCID/binary, (byte_size(SCID)), SCID/binary>>.

%% A v1 Initial (first byte 0xC0 = long+fixed+type 00), below the floor.
v1_initial(DCID) ->
    long_header(16#C0, ?QUIC_V1, DCID, ?SCID).

%% The same Initial padded to the §14.1 floor, so it is spawn-eligible.
v1_initial_min(DCID) ->
    pad(v1_initial(DCID)).

%% A v1 long header of type 10 (Handshake): first byte 0xE0 = long+fixed+type 10.
v1_handshake(DCID) ->
    long_header(16#E0, ?QUIC_V1, DCID, ?SCID).

%% An unsupported-version long header, below the floor until padded.
unsupported_version(DCID, SCID) ->
    long_header(16#C0, ?UNSUPPORTED, DCID, SCID).

%% A short-header (1-RTT) packet (first byte 0x40 = short+fixed); its DCID is
%% the fixed server SCID length (8 bytes).
short_header(DCID) ->
    <<16#40, DCID/binary, 0>>.

%% A short-header packet to ?DCID of exactly `Size` bytes.
short_header_of(Size) ->
    <<16#40, ?DCID/binary, 0:((Size - 9) * 8)>>.

%% Pad a datagram up to the RFC 9000 §14.1 1200-byte floor.
pad(Datagram) ->
    <<Datagram/binary, 0:((1200 - byte_size(Datagram)) * 8)>>.
