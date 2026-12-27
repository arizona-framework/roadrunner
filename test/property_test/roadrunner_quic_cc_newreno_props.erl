-module(roadrunner_quic_cc_newreno_props).
-moduledoc """
Property-based tests for `roadrunner_quic_cc_newreno`.

Over a random sequence of acknowledgements and congestion events, driven
by a monotonic clock so each event lands after the previous one (so a
congestion event is a genuine reduction, not a deduplicated no-op): the
congestion window never drops below the minimum (2 * max_datagram_size,
RFC 9002 §7.2), an acknowledgement never shrinks it, a congestion
event never grows it, and persistent congestion leaves it at exactly the
minimum (§7.6.2).
""".

-compile(export_all).
-compile(nowarn_export_all).

-include_lib("common_test/include/ct_property_test.hrl").

%% RFC 9002 §7.2 minimum window for a 1200-byte datagram.
-define(MINIMUM_WINDOW, 2400).

prop_cwnd_never_below_minimum() ->
    ?FORALL(
        Ops,
        list(op()),
        check(Ops, 0, roadrunner_quic_cc_newreno:new())
    ).

%% A monotonic clock (one tick per op) drives every event "now", so a
%% congestion event always sees SentTime past the prior recovery start and
%% genuinely halves the window, exercising the floor under repeated loss.
check([], _Clock, _Cc) ->
    true;
check([Op | Rest], Clock, Cc) ->
    Before = roadrunner_quic_cc_newreno:cwnd(Cc),
    Next = apply_op(Op, Clock, Cc),
    After = roadrunner_quic_cc_newreno:cwnd(Next),
    After >= ?MINIMUM_WINDOW andalso direction_ok(Op, Before, After) andalso
        check(Rest, Clock + 1, Next).

%% A window less than half in use is held (RFC 9002 §7.8).
direction_ok({acked, _, InFlight}, Before, After) when 2 * InFlight < Before -> After =:= Before;
direction_ok({acked, _, _}, Before, After) -> After >= Before;
direction_ok(congestion, Before, After) -> After =< Before;
direction_ok(persistent, _Before, After) -> After =:= ?MINIMUM_WINDOW.

op() ->
    oneof([{acked, list(packet()), integer(0, 40000)}, congestion, persistent]).

%% How many ticks before its ACK it was sent, and its bytes.
packet() ->
    {integer(0, 20), integer(0, 1500)}.

apply_op({acked, Packets, InFlight}, Clock, Cc) ->
    NewestFirst = [{max(0, Clock - Age), Bytes} || {Age, Bytes} <- lists:sort(Packets)],
    roadrunner_quic_cc_newreno:on_packets_acked(NewestFirst, InFlight, Cc);
apply_op(congestion, Clock, Cc) ->
    roadrunner_quic_cc_newreno:on_congestion_event(Clock, Clock, Cc);
apply_op(persistent, Clock, Cc) ->
    %% Persistent congestion always comes with the loss's congestion event
    %% (RFC 9002 Appendix B.8).
    roadrunner_quic_cc_newreno:on_persistent_congestion(
        roadrunner_quic_cc_newreno:on_congestion_event(Clock, Clock, Cc)
    ).
