-module(roadrunner_quic_flow_props).
-moduledoc """
Property-based tests for `roadrunner_quic_flow`.

RFC 9000 §4 invariants over a random sequence of send / receive /
MAX_DATA / grant operations: both windows stay non-negative, a permitted
send stays within the advertised window, the blocked flag implies a zero
send window, a receive overrun of the advertised limit is rejected,
limit increases never shrink the send window, a grant restores a full
initial-sized receive window, and a new MAX_DATA is due exactly once the
remaining receive window falls below the §4.1 refill threshold.

`prop_marks/0` does the same for bytes handed to a process that deals with
them later: the peer is never more than a window ahead of what that process
is past, and never out of credit for good.
""".

-compile(export_all).
-compile(nowarn_export_all).

-include_lib("common_test/include/ct_property_test.hrl").

op() ->
    oneof([
        {send, integer(0, 2000)},
        {recv, integer(0, 2000)},
        {max_data, integer(0, 5000)},
        grant
    ]).

%% =============================================================================
%% RFC 9000 §4 invariants.
%% =============================================================================

prop_invariants() ->
    ?FORALL(
        {Initial, Peer, Ops},
        {integer(1, 2000), integer(1, 2000), list(op())},
        begin
            %% RFC 9000 §4.1 refill fraction, matching roadrunner_quic_flow (3/4).
            Refill = Initial * 3 div 4,
            check(Ops, roadrunner_quic_flow:new(Initial, Peer), Initial, Refill)
        end
    ).

check([], _Flow, _Initial, _Refill) ->
    true;
check([Op | Rest], Flow, Initial, Refill) ->
    case step(Op, Flow, Initial) of
        {ok, Flow1} -> global_invariants(Flow1, Refill) andalso check(Rest, Flow1, Initial, Refill);
        false -> false
    end.

%% §4.1: a new MAX_DATA is due exactly once the remaining receive window
%% falls below the refill threshold; both windows are always non-negative.
global_invariants(Flow, Refill) ->
    roadrunner_quic_flow:send_window(Flow) >= 0 andalso
        roadrunner_quic_flow:recv_window(Flow) >= 0 andalso
        (roadrunner_quic_flow:refill(Flow) =/= none) =:=
            (roadrunner_quic_flow:recv_window(Flow) < Refill).

step({send, Size}, Flow, _Initial) ->
    %% A permitted send stays within the advertised window (the converse
    %% can fail at the over-limit edge, so only this direction is asserted).
    WithinWindow =
        (not roadrunner_quic_flow:can_send(Size, Flow)) orelse
            Size =< roadrunner_quic_flow:send_window(Flow),
    {Tag, Flow1} = roadrunner_quic_flow:on_data_sent(Size, 0, Flow),
    ok_if(
        WithinWindow andalso
            roadrunner_quic_flow:bytes_sent(Flow1) =:=
                roadrunner_quic_flow:bytes_sent(Flow) + Size andalso
            (Tag =:= blocked) =:= roadrunner_quic_flow:send_blocked(Flow1) andalso
            blocked_implies_no_window(Flow1),
        Flow1
    );
step({recv, Size}, Flow, _Initial) ->
    %% §4.1: an overrun of the advertised limit is rejected, nothing else is.
    %% What arrives is consumed at once.
    Exceeds = Size > roadrunner_quic_flow:recv_window(Flow),
    case roadrunner_quic_flow:on_data_received(Size, Flow) of
        {error, flow_control_error} ->
            ok_if(Exceeds, Flow);
        {ok, Received} ->
            Flow1 = roadrunner_quic_flow:on_data_consumed(Size, Received),
            ok_if(
                (not Exceeds) andalso
                    roadrunner_quic_flow:bytes_received(Flow1) =:=
                        roadrunner_quic_flow:bytes_received(Flow) + Size,
                Flow1
            )
    end;
step({max_data, NewMax}, Flow, _Initial) ->
    %% Limits only increase, so the send window never shrinks.
    Flow1 = roadrunner_quic_flow:on_max_data_received(NewMax, Flow),
    ok_if(
        roadrunner_quic_flow:send_window(Flow1) >= roadrunner_quic_flow:send_window(Flow),
        Flow1
    );
step(grant, Flow, Initial) ->
    %% A grant, once one is due, restores a full initial-sized window above
    %% what is consumed.
    case roadrunner_quic_flow:refill(Flow) of
        none ->
            {ok, Flow};
        {grant, NewMax, Flow1} ->
            ok_if(
                roadrunner_quic_flow:recv_window(Flow1) =:= Initial andalso
                    NewMax >= roadrunner_quic_flow:bytes_received(Flow1),
                Flow1
            )
    end.

blocked_implies_no_window(Flow) ->
    case roadrunner_quic_flow:send_blocked(Flow) of
        true -> roadrunner_quic_flow:send_window(Flow) =:= 0;
        false -> true
    end.

ok_if(true, Flow) -> {ok, Flow};
ok_if(false, _Flow) -> false.

%% =============================================================================
%% Bytes handed over, and the marks behind them.
%% =============================================================================

prop_marks() ->
    ?FORALL(
        {Initial, Ops},
        {
            integer(4, 2000),
            list(frequency([{4, {hand, integer(0, 600)}}, {1, {consume, integer(0, 600)}}, {2, back}]))
        },
        marks(Ops, roadrunner_quic_flow:new(Initial, 0), Initial, #{sent => 0, past => 0, out => []})
    ).

%% `sent`: all the peer sent. `past`: what of it is dealt with. `out`: the marks
%% that are, oldest first. The peer sends only what it has credit for.
marks([], Flow, Initial, #{out := Out} = Seen) ->
    %% With every mark sent back, the peer has credit again.
    case Out of
        [] -> roadrunner_quic_flow:recv_window(Flow) > 0;
        _ -> marks([back], Flow, Initial, Seen)
    end;
marks([Op | Ops], Flow, Initial, Seen) ->
    {Flow1, Seen1} = mark_step(Op, Flow, Seen),
    {Flow2, #{sent := Sent, past := Past, out := Out} = Seen2} = refilled(Flow1, Seen1),
    Limit = Sent + roadrunner_quic_flow:recv_window(Flow2),
    Limit =< Past + Initial andalso
        length(Out) =< 1 andalso
        (Out =/= [] orelse roadrunner_quic_flow:recv_window(Flow2) > 0) andalso
        marks(Ops, Flow2, Initial, Seen2).

mark_step({hand, Size}, Flow, Seen) ->
    {Bytes, Flow1, Seen1} = arrived(Size, Flow, Seen),
    {roadrunner_quic_flow:on_data_handed(Bytes, Flow1), Seen1};
mark_step({consume, Size}, Flow, Seen) ->
    {Bytes, Flow1, #{past := Past} = Seen1} = arrived(Size, Flow, Seen),
    {roadrunner_quic_flow:on_data_consumed(Bytes, Flow1), Seen1#{past := Past + Bytes}};
mark_step(back, Flow, #{out := []} = Seen) ->
    {Flow, Seen};
mark_step(back, Flow, #{out := [Bytes | Out], past := Past} = Seen) ->
    {roadrunner_quic_flow:on_mark(Bytes, Flow), Seen#{out := Out, past := Past + Bytes}}.

arrived(Size, Flow, #{sent := Sent} = Seen) ->
    Bytes = min(Size, roadrunner_quic_flow:recv_window(Flow)),
    {ok, Flow1} = roadrunner_quic_flow:on_data_received(Bytes, Flow),
    {Bytes, Flow1, Seen#{sent := Sent + Bytes}}.

refilled(Flow, #{out := Out} = Seen) ->
    case roadrunner_quic_flow:refill(Flow) of
        {grant, _NewMax, Flow1} -> refilled(Flow1, Seen);
        {mark, Bytes, Flow1} -> refilled(Flow1, Seen#{out := Out ++ [Bytes]});
        none -> {Flow, Seen}
    end.
