-module(roadrunner_quic_loss).
-moduledoc false.

%% Loss detection and RTT estimation for one packet-number space
%% (RFC 9002 §5-§6). A connection keeps one of these per space.
%%
%% The module is pure: the monotonic clock is passed in as `Now`
%% (milliseconds) on every state transition, so all timing decisions are
%% deterministic and unit-testable. Sent packets are tracked in a queue,
%% oldest at the front (an O(1) enqueue on send); on an ACK only the
%% packets at or below the largest acknowledged are resolved off the front
%% (acknowledged, lost, or a still-in-flight gap), while the higher-numbered
%% packets sent ahead stay in the queue untouched. This keeps ACK processing
%% O(packets-this-ack-resolves) rather than O(in flight), which matters for a
%% large response burst with no congestion window to bound the in-flight set.
%% The RTT is updated from the largest acknowledged ack-eliciting packet (RFC
%% 9002 §5) and loss is judged by the packet and time thresholds (§6.1). The
%% caller retransmits the data carried by the returned lost packets and feeds
%% the acknowledged/lost byte counts to congestion control, along with whether
%% the ACK established persistent congestion (§7.6).

-export([
    new/1,
    new/3,
    new/4,
    on_packet_sent/6,
    on_ack_received/3,
    cc_signal/1,
    detect_lost/2,
    loss_time/1,
    update_rtt/3,
    share_rtt/2,
    reset_rtt/2,
    set_ack_delay/3,
    get_pto/1,
    pto_period/1,
    pto_deadline/1,
    last_asked_at/1,
    on_pto_expired/1,
    oldest_ack_eliciting/1,
    unacked_since/1,
    in_flight_data/1,
    unacked_ack_eliciting/1,
    map_data/2,
    smoothed_rtt/1,
    rtt_var/1,
    latest_rtt/1,
    min_rtt/1,
    has_rtt_sample/1,
    largest_acked/1,
    bytes_in_flight/1,
    pto_count/1
]).

-include("roadrunner_quic.hrl").

-export_type([t/0, cc_signal/0]).

%% RFC 9002 §6.1.1: a packet is lost if one numbered at least three higher
%% has been acknowledged.
-define(PACKET_THRESHOLD, 3).
%% RFC 9002 §6.1.2: the time threshold is 9/8 of the larger of the latest
%% and smoothed RTT (kept as integer arithmetic, matching trunc(1.125*x)).
-define(TIME_THRESHOLD_NUM, 9).
-define(TIME_THRESHOLD_DEN, 8).
%% RFC 9002 §6.1.2 kGranularity (1ms) and §6.2.2 kInitialRtt (333ms).
-define(GRANULARITY, 1).
-define(DEFAULT_INITIAL_RTT, 333).
%% RFC 9000 default max_ack_delay (§18.2), in milliseconds.
-define(DEFAULT_MAX_ACK_DELAY, 25).
%% RFC 9000 §18.2 default ack_delay_exponent: a peer's ACK Delay field is
%% carried in units of 2^exponent microseconds.
-define(DEFAULT_ACK_DELAY_EXPONENT, 3).
%% RFC 9002 §7.6.1 kPersistentCongestionThreshold.
-define(PERSISTENT_CONGESTION_THRESHOLD, 3).
%% The packets that ask for no ACK (ACK-only ones, mostly) tracked at once. A
%% peer acknowledges them along with later packets of ours that do ask, so an
%% honest one keeps the number low; one that never does would have every ACK
%% it draws remembered.
-define(MAX_UNSOLICITED, 128).
%% A congestion-control signal with nothing acknowledged or lost.
-define(NO_CC_SIGNAL, #quic_cc_signal{}).

-record(sent, {
    pn :: non_neg_integer(),
    time_sent :: non_neg_integer(),
    ack_eliciting :: boolean(),
    size :: non_neg_integer(),
    data :: term()
}).

-record(loss, {
    %% Sent-but-not-resolved packets, a queue with the oldest (lowest packet
    %% number) at the front, so an ACK resolves them from the front and the
    %% higher-numbered in-flight packets stay as the shared remaining queue.
    sent = queue:new() :: queue:queue(#sent{}),
    %% How many of them are not ack-eliciting (see ?MAX_UNSOLICITED).
    unsolicited = 0 :: non_neg_integer(),
    %% RTT estimation (RFC 9002 §5).
    initial_rtt :: non_neg_integer(),
    latest_rtt = 0 :: non_neg_integer(),
    smoothed_rtt :: non_neg_integer(),
    rtt_var :: non_neg_integer(),
    min_rtt = infinity :: non_neg_integer() | infinity,
    has_sample = false :: boolean(),
    %% When the first RTT sample was taken (RFC 9002 Appendix A.7
    %% first_rtt_sample): only packets sent after it count toward persistent
    %% congestion (§7.6.2).
    first_rtt_sample_at = undefined :: non_neg_integer() | undefined,
    %% When the estimate last restarted for a new path (RFC 9000 §9.4): a
    %% packet sent at or before it was sent on the old path and gives no RTT
    %% sample. `undefined` while the path never changed.
    rtt_reset_at = undefined :: non_neg_integer() | undefined,
    %% Loss detection.
    largest_acked = undefined :: non_neg_integer() | undefined,
    %% Probe timeout (RFC 9002 §6.2).
    pto_count = 0 :: non_neg_integer(),
    %% When the last ack-eliciting packet was sent, the PTO's start (§6.2.1).
    last_ack_eliciting_at = undefined :: non_neg_integer() | undefined,
    %% When the peer last acknowledged an ack-eliciting packet
    %% (`unacked_since/1`).
    acked_at = undefined :: non_neg_integer() | undefined,
    %% Congestion-controlled bytes outstanding.
    bytes_in_flight = 0 :: non_neg_integer(),
    %% The congestion-control signal from the most recent on_ack_received or
    %% detect_lost: the acknowledged bytes and the send times of the largest
    %% acked / latest lost ack-eliciting packets, for the connection's
    %% congestion controller to read via cc_signal/1 immediately after.
    cc_signal = ?NO_CC_SIGNAL :: cc_signal(),
    max_ack_delay :: non_neg_integer(),
    ack_delay_exponent :: non_neg_integer(),
    %% An Initial or Handshake space: its packets are acknowledged at once
    %% (RFC 9000 §13.2.1), so its probe timeout leaves max_ack_delay out (RFC
    %% 9002 §6.2.1) and its RTT samples ignore the ACK delay, as §5.3 allows
    %% for Initial and as is safe for Handshake, whose delay is near zero.
    handshake :: boolean()
}).

-opaque t() :: #loss{}.

-type cc_signal() :: #quic_cc_signal{}.

%% =============================================================================
%% State
%% =============================================================================

-doc """
A fresh loss-detection state before the peer's transport parameters are
known: its `max_ack_delay` and `ack_delay_exponent` take their RFC 9000
§18.2 defaults (25ms and 3) until `set_ack_delay/3`. `Handshake` marks an
Initial or Handshake space.
""".
-spec new(boolean()) -> t().
new(Handshake) ->
    new(Handshake, ?DEFAULT_MAX_ACK_DELAY, ?DEFAULT_ACK_DELAY_EXPONENT).

-doc """
A fresh loss-detection state for the peer's advertised `MaxAckDelay` (ms)
and `AckDelayExponent`, the latter used to decode the ACK Delay field, with
the initial RTT of RFC 9002 §6.2.2 (333ms). `Handshake` marks an Initial or
Handshake space.
""".
-spec new(boolean(), non_neg_integer(), non_neg_integer()) -> t().
new(Handshake, MaxAckDelay, AckDelayExponent) ->
    new(Handshake, MaxAckDelay, AckDelayExponent, ?DEFAULT_INITIAL_RTT).

-doc """
As `new/3`, with `InitialRtt` (ms) seeding the smoothed RTT until the first
sample.
""".
-spec new(boolean(), non_neg_integer(), non_neg_integer(), non_neg_integer()) -> t().
new(Handshake, MaxAckDelay, AckDelayExponent, InitialRtt) ->
    #loss{
        initial_rtt = InitialRtt,
        smoothed_rtt = InitialRtt,
        rtt_var = InitialRtt div 2,
        max_ack_delay = MaxAckDelay,
        ack_delay_exponent = AckDelayExponent,
        handshake = Handshake
    }.

%% =============================================================================
%% Packet tracking
%% =============================================================================

-doc """
Record a sent packet. `Data` is an opaque term the caller can retrieve
from the returned lost packets to retransmit. Ack-eliciting packets add
to the bytes in flight (RFC 9002 §2); the PTO count is deliberately not
reset here. A packet that is not ack-eliciting is not tracked while
?MAX_UNSOLICITED such packets are: nothing is resent for one, and all its
acknowledgment would tell is that the client got the ACK in it.
""".
-spec on_packet_sent(
    non_neg_integer(), non_neg_integer(), boolean(), term(), non_neg_integer(), t()
) ->
    t().
on_packet_sent(_PN, _Size, false, _Data, _Now, #loss{unsolicited = Count} = Loss) when
    Count >= ?MAX_UNSOLICITED
->
    Loss;
on_packet_sent(
    PN,
    Size,
    AckEliciting,
    Data,
    Now,
    #loss{sent = Sent, unsolicited = Count, bytes_in_flight = InFlight} = Loss
) ->
    Packet = #sent{
        pn = PN, time_sent = Now, ack_eliciting = AckEliciting, size = Size, data = Data
    },
    Loss#loss{
        sent = queue:in(Packet, Sent),
        unsolicited = Count + unsolicited(Packet),
        bytes_in_flight = InFlight + ack_eliciting_bytes(AckEliciting, Size),
        last_ack_eliciting_at = last_ack_eliciting_at(AckEliciting, Now, Loss)
    }.

-spec last_ack_eliciting_at(boolean(), non_neg_integer(), t()) -> non_neg_integer() | undefined.
last_ack_eliciting_at(true, Now, _Loss) -> Now;
last_ack_eliciting_at(false, _Now, #loss{last_ack_eliciting_at = At}) -> At.

%% =============================================================================
%% ACK processing
%% =============================================================================

-doc """
Process a received ACK frame (RFC 9002 §5-§6). Classifies the tracked
packets, updates the RTT from the largest acknowledged one, detects losses
among the rest, and returns the new state with the acknowledged and lost
packets' caller data (the lost data is what to retransmit).
`{error, negative_ack_range}` rejects an ACK whose ranges reach below packet
number 0 (RFC 9000 §19.3.1).
""".
-spec on_ack_received(tuple(), non_neg_integer(), t()) ->
    {t(), Acked :: [term()], Lost :: [term()]} | {error, negative_ack_range}.
on_ack_received(Ack, Now, Loss) ->
    {LargestAcked, AckDelay, FirstRange, AckRanges} = ack_fields(Ack),
    case ack_to_ranges(LargestAcked, FirstRange, AckRanges) of
        {error, _} = Error ->
            Error;
        Ranges ->
            NewLargest = max_largest_acked(Loss#loss.largest_acked, LargestAcked),
            %% Only packets at or below the largest acknowledged can be
            %% acknowledged or declared lost by this ACK; the higher-numbered
            %% packets sent ahead stay in flight. Resolving just that prefix off
            %% the front keeps the work O(packets-this-ack-resolves).
            {Resolvable, Ahead} = pop_resolvable(Loss#loss.sent, NewLargest, []),
            {Acked, Unacked} = classify(Resolvable, Ranges),
            AckedInFlight = in_flight(Acked),
            Loss1 =
                case AckedInFlight of
                    [] -> Loss;
                    _ -> maybe_update_rtt(Loss, LargestAcked, Acked, AckDelay, Now)
                end,
            {Lost, Survivors} = split_lost(Unacked, NewLargest, Now, loss_delay(Loss1)),
            AckedBytes = lists:sum([Bytes || {_SentAt, Bytes} <- AckedInFlight]),
            LostBytes = in_flight_bytes(Lost),
            Loss2 = Loss1#loss{
                sent = requeue(Survivors, Ahead),
                unsolicited =
                    Loss1#loss.unsolicited - count_unsolicited(Acked) - count_unsolicited(Lost),
                largest_acked = NewLargest,
                pto_count = pto_count_after(Acked, Loss1),
                acked_at = acked_at(AckedBytes, Now, Loss1),
                bytes_in_flight = max(0, Loss1#loss.bytes_in_flight - AckedBytes - LostBytes),
                cc_signal = #quic_cc_signal{
                    acked = AckedInFlight,
                    largest_lost_time = largest_lost_time(Lost),
                    persistent_congestion = persistent_congestion(Lost, Loss1)
                }
            },
            {Loss2, datas(Acked), datas(Lost)}
    end.

-spec acked_at(non_neg_integer(), non_neg_integer(), t()) -> non_neg_integer() | undefined.
acked_at(0, _Now, #loss{acked_at = AckedAt}) -> AckedAt;
acked_at(_AckedBytes, Now, _Loss) -> Now.

-doc """
The congestion-control signal from the most recent `on_ack_received/3` or
`detect_lost/2`: a `#quic_cc_signal{}` with the acknowledged ack-eliciting
packets, newest first, the send time of the latest lost one (`undefined` when
none), and whether the losses establish persistent congestion (RFC 9002
§7.6.2), for the connection's congestion controller. A `detect_lost/2` pass
acknowledges nothing, so its signal carries only the lost time. Read it
immediately after the call that set it.
""".
-spec cc_signal(t()) -> cc_signal().
cc_signal(#loss{cc_signal = Signal}) ->
    Signal.

%% The backoff of the probe timeout is over once the ACK acknowledges anything
%% new, not when the peer repeats an old one (RFC 9002 Appendix A.7).
-spec pto_count_after([#sent{}], t()) -> non_neg_integer().
pto_count_after([], #loss{pto_count = Count}) -> Count;
pto_count_after(_NewlyAcked, _Loss) -> 0.

%% The acknowledged packets that count toward bytes in flight, in order: those
%% that asked for an ACK. The largest one is often not among them, as it may
%% have held no more than an ACK of ours.
-spec in_flight([#sent{}]) -> [roadrunner_quic_cc_newreno:acked()].
in_flight(Packets) ->
    [
        {SentAt, Bytes}
     || #sent{ack_eliciting = true, time_sent = SentAt, size = Bytes} <- Packets
    ].

%% The send time of the latest (largest) lost ack-eliciting packet, the
%% congestion event's trigger time, or `undefined` when nothing was lost.
-spec largest_lost_time([#sent{}]) -> non_neg_integer() | undefined.
largest_lost_time(Lost) ->
    case [Sent || #sent{ack_eliciting = true, time_sent = Sent} <- Lost] of
        [] -> undefined;
        Times -> lists:max(Times)
    end.

%% =============================================================================
%% Loss detection
%% =============================================================================

-doc """
Re-run loss detection when the loss timer fires (RFC 9002 §6.1), without a
new ACK. Returns the new state and any packets now past the time
threshold; `{State, []}` when nothing is lost or nothing has been
acknowledged yet. The returned list is the lost packets' caller data, to
retransmit. The `cc_signal/1` it leaves carries the latest lost packet's send
time, so these losses reach congestion control like ACK-detected ones (RFC
9002 Appendix B.8).
""".
-spec detect_lost(non_neg_integer(), t()) -> {t(), Lost :: [term()]}.
detect_lost(_Now, #loss{largest_acked = undefined} = Loss) ->
    {Loss#loss{cc_signal = ?NO_CC_SIGNAL}, []};
detect_lost(Now, #loss{sent = Sent, largest_acked = LargestAcked} = Loss) ->
    %% The loss condition is monotonic from the oldest end (lowest number,
    %% earliest sent), so the lost packets are a front prefix: take them off
    %% and stop at the first survivor (the rest of the queue stays).
    {Lost, Survivors} = take_lost_front(Sent, LargestAcked, Now, loss_delay(Loss), []),
    Loss1 = Loss#loss{
        sent = Survivors,
        unsolicited = Loss#loss.unsolicited - count_unsolicited(Lost),
        bytes_in_flight = max(0, Loss#loss.bytes_in_flight - in_flight_bytes(Lost)),
        %% Persistent congestion is established only on receipt of an ACK
        %% (RFC 9002 §7.6.2), so a timer pass never declares it.
        cc_signal = #quic_cc_signal{largest_lost_time = largest_lost_time(Lost)}
    },
    {Loss1, datas(Lost)}.

-doc """
When the loss timer should next fire: the oldest sent packet's send time
plus the loss delay, or `undefined` if nothing is outstanding.
""".
-spec loss_time(t()) -> non_neg_integer() | undefined.
loss_time(#loss{sent = Sent} = Loss) ->
    case queue:peek(Sent) of
        empty -> undefined;
        {value, #sent{time_sent = Oldest}} -> Oldest + loss_delay(Loss)
    end.

%% =============================================================================
%% RTT estimation (RFC 9002 §5)
%% =============================================================================

-doc """
Fold a new RTT sample into the estimates (RFC 9002 §5.3). The first sample
seeds every estimate; later samples adjust for the peer's ACK delay
(capped at `max_ack_delay`) and update the smoothed RTT and its variance.
""".
-spec update_rtt(non_neg_integer(), non_neg_integer(), t()) -> t().
update_rtt(LatestRtt, _AckDelay, #loss{has_sample = false} = Loss) ->
    Loss#loss{
        latest_rtt = LatestRtt,
        smoothed_rtt = LatestRtt,
        rtt_var = LatestRtt div 2,
        min_rtt = LatestRtt,
        has_sample = true
    };
update_rtt(
    LatestRtt,
    AckDelay,
    #loss{smoothed_rtt = SRtt, rtt_var = RttVar, min_rtt = MinRtt} = Loss
) ->
    NewMinRtt = min(MinRtt, LatestRtt),
    Delay = sample_ack_delay(AckDelay, Loss),
    %% The delay, capped, comes off the sample unless that would take it
    %% under the minimum RTT (RFC 9002 §5.3, Appendix A.7).
    Adjusted =
        case LatestRtt >= NewMinRtt + Delay of
            true -> LatestRtt - Delay;
            false -> LatestRtt
        end,
    Loss#loss{
        latest_rtt = LatestRtt,
        min_rtt = NewMinRtt,
        rtt_var = (3 * RttVar + abs(SRtt - Adjusted)) div 4,
        smoothed_rtt = (7 * SRtt + Adjusted) div 8
    }.

-doc """
Take the RTT estimate of `From`, the loss state of another packet number
space of the same connection: the round trip is the path's, not a space's
(RFC 9002 §3), so what one space learned of it holds for all.
""".
-spec share_rtt(From :: t(), t()) -> t().
share_rtt(
    #loss{
        latest_rtt = LatestRtt,
        smoothed_rtt = SRtt,
        rtt_var = RttVar,
        min_rtt = MinRtt,
        has_sample = HasSample,
        first_rtt_sample_at = FirstAt
    },
    Loss
) ->
    Loss#loss{
        latest_rtt = LatestRtt,
        smoothed_rtt = SRtt,
        rtt_var = RttVar,
        min_rtt = MinRtt,
        has_sample = HasSample,
        first_rtt_sample_at = FirstAt
    }.

%% The ACK delay an RTT sample takes off: none in a handshake space, whose
%% ACKs are immediate (RFC 9000 §13.2.1, RFC 9002 §5.3), else at most
%% max_ack_delay.
-spec sample_ack_delay(non_neg_integer(), t()) -> non_neg_integer().
sample_ack_delay(_AckDelay, #loss{handshake = true}) -> 0;
sample_ack_delay(AckDelay, #loss{max_ack_delay = MaxAckDelay}) -> min(AckDelay, MaxAckDelay).

-doc """
Take the peer's `max_ack_delay` (ms) and `ack_delay_exponent` once its
transport parameters are known (RFC 9000 §18.2): the exponent decodes the
ACK Delay field of every ACK it sends (§19.3), and `max_ack_delay` caps
that delay in RTT samples, pads the probe timeout (RFC 9002 §5.3, §6.2.1)
and lengthens the persistent congestion duration (§7.6.1).
""".
-spec set_ack_delay(non_neg_integer(), non_neg_integer(), t()) -> t().
set_ack_delay(MaxAckDelay, AckDelayExponent, Loss) ->
    Loss#loss{max_ack_delay = MaxAckDelay, ack_delay_exponent = AckDelayExponent}.

-doc """
Restart the RTT estimate for a new network path (RFC 9000 §9.4): every
estimate returns to its initial value (RFC 9002 §6.2.2, Appendix A.3), and
the packets sent until `Now`, on the old path, give the new path no sample
(nor its first-sample time, so persistent congestion waits for one, §7.6.2).
""".
-spec reset_rtt(non_neg_integer(), t()) -> t().
reset_rtt(Now, #loss{initial_rtt = InitialRtt} = Loss) ->
    Loss#loss{
        latest_rtt = 0,
        smoothed_rtt = InitialRtt,
        rtt_var = InitialRtt div 2,
        min_rtt = infinity,
        has_sample = false,
        first_rtt_sample_at = undefined,
        rtt_reset_at = Now
    }.

%% =============================================================================
%% Probe timeout (RFC 9002 §6.2)
%% =============================================================================

-doc """
The probe timeout: `smoothed_rtt + max(4 * rtt_var, granularity) +
max_ack_delay` (no `max_ack_delay` in a handshake space), doubled per
consecutive PTO (RFC 9002 §6.2.1).
""".
-spec get_pto(t()) -> non_neg_integer().
get_pto(#loss{pto_count = Count} = Loss) ->
    pto_period(Loss) bsl Count.

-doc """
The probe timeout before backoff (RFC 9002 §6.2.1), with no `max_ack_delay`
in a handshake space; also the base of the idle timeout's floor (RFC 9000
§10.1).
""".
-spec pto_period(t()) -> non_neg_integer().
pto_period(#loss{handshake = true} = Loss) ->
    rtt_period(Loss);
pto_period(#loss{max_ack_delay = MaxAckDelay} = Loss) ->
    rtt_period(Loss) + MaxAckDelay.

%% The probe timeout's RTT part, before any max_ack_delay.
-spec rtt_period(t()) -> non_neg_integer().
rtt_period(#loss{smoothed_rtt = SRtt, rtt_var = RttVar}) ->
    SRtt + max(4 * RttVar, ?GRANULARITY).

-doc """
When the probe timeout fires (RFC 9002 §6.2.1): the probe timeout after the
last ack-eliciting packet was sent, or `undefined` with no ack-eliciting
bytes in flight.
""".
-spec pto_deadline(t()) -> non_neg_integer() | undefined.
pto_deadline(#loss{bytes_in_flight = 0}) ->
    undefined;
pto_deadline(#loss{last_ack_eliciting_at = At} = Loss) ->
    At + get_pto(Loss).

-doc """
When the last packet that asks for an ACK was sent, or `undefined` when none
of them is in flight.
""".
-spec last_asked_at(t()) -> non_neg_integer() | undefined.
last_asked_at(#loss{bytes_in_flight = 0}) -> undefined;
last_asked_at(#loss{last_ack_eliciting_at = At}) -> At.

-doc """
The caller data of the oldest unacknowledged ack-eliciting packet, which a
probe can carry again (RFC 9002 §6.2.4): a one-element list, or `[]` if no
such packet is in flight (the same shape as the lost data `detect_lost/2`
returns).
""".
-spec oldest_ack_eliciting(t()) -> [term()].
oldest_ack_eliciting(Loss) ->
    case oldest_sent(Loss) of
        {value, #sent{data = Data}} -> [Data];
        false -> []
    end.

-spec oldest_sent(t()) -> {value, #sent{}} | false.
oldest_sent(#loss{sent = Sent}) ->
    lists:search(fun(#sent{ack_eliciting = Eliciting}) -> Eliciting end, queue:to_list(Sent)).

-doc "What `on_packet_sent/6` was given of each ack-eliciting packet in flight.".
-spec in_flight_data(t()) -> [term()].
in_flight_data(#loss{sent = Sent}) ->
    [Data || #sent{ack_eliciting = true, data = Data} <- queue:to_list(Sent)].

-doc """
Since when the peer has acknowledged nothing of what is in flight, or
`undefined` with no ack-eliciting packet there: since the oldest of them was
sent, or since the peer last acknowledged one, whichever came later. An ACK
of nothing new does not count.
""".
-spec unacked_since(t()) -> non_neg_integer() | undefined.
unacked_since(#loss{acked_at = AckedAt} = Loss) ->
    case oldest_sent(Loss) of
        {value, #sent{time_sent = SentAt}} when AckedAt =:= undefined -> SentAt;
        {value, #sent{time_sent = SentAt}} -> max(SentAt, AckedAt);
        false -> undefined
    end.

-doc """
The caller data of every unacknowledged ack-eliciting packet, oldest first,
which a probe can carry again (RFC 9002 §6.2.4): `[]` if none is in flight.
""".
-spec unacked_ack_eliciting(t()) -> [term()].
unacked_ack_eliciting(#loss{sent = Sent}) ->
    [Data || #sent{ack_eliciting = true, data = Data} <- queue:to_list(Sent)].

-doc """
Change the caller data of every packet that is not yet acknowledged or lost,
as to leave out what is not to be sent again.
""".
-spec map_data(fun((term()) -> term()), t()) -> t().
map_data(Fun, #loss{sent = Sent} = Loss) ->
    Loss#loss{
        sent = queue:filtermap(
            fun(#sent{data = Data} = Packet) ->
                case Fun(Data) of
                    Data -> true;
                    Changed -> {true, Packet#sent{data = Changed}}
                end
            end,
            Sent
        )
    }.

-doc "Record a PTO expiry, which doubles the next probe timeout.".
-spec on_pto_expired(t()) -> t().
on_pto_expired(#loss{pto_count = Count} = Loss) ->
    Loss#loss{pto_count = Count + 1}.

%% =============================================================================
%% Queries
%% =============================================================================

-doc "The smoothed RTT estimate (milliseconds).".
-spec smoothed_rtt(t()) -> non_neg_integer().
smoothed_rtt(#loss{smoothed_rtt = SRtt}) -> SRtt.

-doc "The RTT variance estimate (milliseconds).".
-spec rtt_var(t()) -> non_neg_integer().
rtt_var(#loss{rtt_var = RttVar}) -> RttVar.

-doc "The most recent RTT sample (milliseconds), `0` before the first sample.".
-spec latest_rtt(t()) -> non_neg_integer().
latest_rtt(#loss{latest_rtt = Latest}) -> Latest.

-doc "The minimum RTT observed, or `infinity` before the first sample.".
-spec min_rtt(t()) -> non_neg_integer() | infinity.
min_rtt(#loss{min_rtt = Min}) -> Min.

-doc "Whether at least one RTT sample has been taken.".
-spec has_rtt_sample(t()) -> boolean().
has_rtt_sample(#loss{has_sample = Has}) -> Has.

-doc "The largest packet number the peer has acknowledged, or `undefined`.".
-spec largest_acked(t()) -> non_neg_integer() | undefined.
largest_acked(#loss{largest_acked = Largest}) -> Largest.

-doc "The congestion-controlled bytes currently outstanding.".
-spec bytes_in_flight(t()) -> non_neg_integer().
bytes_in_flight(#loss{bytes_in_flight = InFlight}) -> InFlight.

-doc "The consecutive PTO count (RFC 9002 §6.2.1).".
-spec pto_count(t()) -> non_neg_integer().
pto_count(#loss{pto_count = Count}) -> Count.

%% =============================================================================
%% Internal
%% =============================================================================

%% The B2 ACK frame carries the same fields with or without ECN counts.
ack_fields({ack, LargestAcked, AckDelay, FirstRange, AckRanges, _Ecn}) ->
    {LargestAcked, AckDelay, FirstRange, AckRanges};
ack_fields({ack, LargestAcked, AckDelay, FirstRange, AckRanges}) ->
    {LargestAcked, AckDelay, FirstRange, AckRanges}.

ack_eliciting_bytes(true, Size) -> Size;
ack_eliciting_bytes(false, _Size) -> 0.

max_largest_acked(undefined, Largest) -> Largest;
max_largest_acked(Current, Largest) -> max(Current, Largest).

%% Tail-recursive partition; both output lists are reversed once at the end
%% to preserve the newest-first order the caller relies on, rather than
%% rebuilding the `{Acked, Unacked}` tuple on every frame.
-spec classify([#sent{}], [{non_neg_integer(), non_neg_integer()}]) -> {[#sent{}], [#sent{}]}.
classify(Packets, Ranges) ->
    classify(Packets, Ranges, [], []).

-spec classify(
    [#sent{}], [{non_neg_integer(), non_neg_integer()}], [#sent{}], [#sent{}]
) -> {[#sent{}], [#sent{}]}.
classify([], _Ranges, Acked, Unacked) ->
    {lists:reverse(Acked), lists:reverse(Unacked)};
classify([#sent{pn = PN} = Packet | Rest], Ranges, Acked, Unacked) ->
    case pn_in_ranges(PN, Ranges) of
        true -> classify(Rest, Ranges, [Packet | Acked], Unacked);
        false -> classify(Rest, Ranges, Acked, [Packet | Unacked])
    end.

%% Split the unacknowledged packets into newly lost and still-in-flight by
%% the packet threshold (a packet at least 3 below the largest acked) and
%% the time threshold (RFC 9002 §6.1). Tail-recursive; both lists are
%% reversed once at the end so survivors keep their newest-first order for
%% the next prepend, rather than rebuilding the result tuple per frame.
-spec split_lost([#sent{}], non_neg_integer(), non_neg_integer(), non_neg_integer()) ->
    {[#sent{}], [#sent{}]}.
split_lost(Packets, LargestAcked, Now, LossDelay) ->
    split_lost(Packets, LargestAcked, Now, LossDelay, [], []).

-spec split_lost(
    [#sent{}], non_neg_integer(), non_neg_integer(), non_neg_integer(), [#sent{}], [#sent{}]
) -> {[#sent{}], [#sent{}]}.
split_lost([], _LargestAcked, _Now, _LossDelay, Lost, Survivors) ->
    {lists:reverse(Lost), lists:reverse(Survivors)};
split_lost([Packet | Rest], LargestAcked, Now, LossDelay, Lost, Survivors) ->
    case lost_packet(Packet, LargestAcked, Now, LossDelay) of
        true -> split_lost(Rest, LargestAcked, Now, LossDelay, [Packet | Lost], Survivors);
        false -> split_lost(Rest, LargestAcked, Now, LossDelay, Lost, [Packet | Survivors])
    end.

%% Whether a still-unacknowledged packet is lost (RFC 9002 §6.1): only packets
%% below the largest acknowledged are candidates (declaring loss requires a
%% later packet to have been acknowledged), then by the packet threshold (at
%% least three below the largest acked) or the time threshold.
-spec lost_packet(#sent{}, non_neg_integer(), non_neg_integer(), non_neg_integer()) -> boolean().
lost_packet(#sent{pn = PN, time_sent = Sent}, LargestAcked, Now, LossDelay) ->
    PN < LargestAcked andalso
        (PN =< LargestAcked - ?PACKET_THRESHOLD orelse Now - Sent > LossDelay).

%% Take the packets at or below `NewLargest` off the front (oldest first) into a
%% newest-first list, the candidates this ACK can resolve; the higher-numbered
%% in-flight packets stay in the returned queue. The queue is ordered by packet
%% number, so the candidates are exactly a front prefix.
-spec pop_resolvable(queue:queue(#sent{}), non_neg_integer(), [#sent{}]) ->
    {[#sent{}], queue:queue(#sent{})}.
pop_resolvable(Queue, NewLargest, Acc) ->
    case queue:peek(Queue) of
        {value, #sent{pn = PN} = Packet} when PN =< NewLargest ->
            {{value, Packet}, Rest} = queue:out(Queue),
            pop_resolvable(Rest, NewLargest, [Packet | Acc]);
        _ ->
            {Acc, Queue}
    end.

%% Take the lost packets off the front (oldest first), stopping at the first
%% survivor; `lost_packet/4` is monotonic from the front, so the lost packets
%% are a prefix and the rest of the queue stays in flight.
-spec take_lost_front(
    queue:queue(#sent{}), non_neg_integer(), non_neg_integer(), non_neg_integer(), [#sent{}]
) -> {[#sent{}], queue:queue(#sent{})}.
take_lost_front(Queue, LargestAcked, Now, LossDelay, Acc) ->
    case queue:peek(Queue) of
        {value, #sent{} = Packet} ->
            case lost_packet(Packet, LargestAcked, Now, LossDelay) of
                true ->
                    {{value, Packet}, Rest} = queue:out(Queue),
                    take_lost_front(Rest, LargestAcked, Now, LossDelay, [Packet | Acc]);
                false ->
                    {Acc, Queue}
            end;
        empty ->
            {Acc, Queue}
    end.

%% Put the still-in-flight gap survivors (newest-first, all numbered below the
%% queue's front) back onto the front, restoring the by-packet-number order.
-spec requeue([#sent{}], queue:queue(#sent{})) -> queue:queue(#sent{}).
requeue(Survivors, Queue) ->
    lists:foldl(fun queue:in_r/2, Queue, Survivors).

%% RFC 9002 §6.1.2: max(time_threshold * max(latest, smoothed), granularity).
loss_delay(#loss{latest_rtt = Latest, smoothed_rtt = SRtt}) ->
    Rtt = max(Latest, SRtt),
    max(?TIME_THRESHOLD_NUM * Rtt div ?TIME_THRESHOLD_DEN, ?GRANULARITY).

%% Update the RTT from the largest acknowledged packet, for an ACK of any
%% packet that asked for one (RFC 9002 §5.1), when it is newly acknowledged and
%% was sent on the current path (RFC 9000 §9.4); ignore the ACK otherwise.
%% The ACK Delay field is decoded from its 2^exponent-microsecond units to
%% milliseconds (RFC 9000 §19.3) before it reaches the millisecond RTT
%% estimator.
maybe_update_rtt(
    #loss{ack_delay_exponent = Exp, rtt_reset_at = ResetAt} = Loss,
    LargestAcked,
    Acked,
    AckDelay,
    Now
) ->
    case lists:keyfind(LargestAcked, #sent.pn, Acked) of
        #sent{time_sent = Sent} when ResetAt =:= undefined; Sent > ResetAt ->
            Sampled = update_rtt(Now - Sent, (AckDelay bsl Exp) div 1000, Loss),
            Sampled#loss{first_rtt_sample_at = first_rtt_sample_at(Now, Loss)};
        _ ->
            Loss
    end.

%% RFC 9002 Appendix A.7: the first RTT sample's time, kept once set.
-spec first_rtt_sample_at(non_neg_integer(), t()) -> non_neg_integer().
first_rtt_sample_at(Now, #loss{first_rtt_sample_at = undefined}) -> Now;
first_rtt_sample_at(_Now, #loss{first_rtt_sample_at = At}) -> At.

%% Whether the packets an ACK declared lost establish persistent congestion
%% (RFC 9002 §7.6.2): two lost ack-eliciting packets, both sent after the first
%% RTT sample (Appendix B.8), sent more than the persistent congestion duration
%% apart (§7.6.1), with no packet sent between them acknowledged. Only this
%% space's packets are considered, which §7.6.2 allows. `Lost` is newest-first.
-spec persistent_congestion([#sent{}], t()) -> boolean().
persistent_congestion(_Lost, #loss{first_rtt_sample_at = undefined}) ->
    false;
persistent_congestion(
    Lost, #loss{first_rtt_sample_at = FirstSampleAt, max_ack_delay = MaxAckDelay} = Loss
) ->
    %% With max_ack_delay in every space, unlike the probe timeout (§7.6.1).
    Duration = (rtt_period(Loss) + MaxAckDelay) * ?PERSISTENT_CONGESTION_THRESHOLD,
    congested_run(Lost, FirstSampleAt, Duration, none).

%% Walk the lost packets newest-first, tracking the current run of
%% consecutive packet numbers as `{PrevPN, NewestSent}`: the run's lowest
%% packet number so far and the send time of its newest eligible packet. A gap
%% in the numbers means a packet between was acknowledged, lost earlier, or
%% never tracked (?MAX_UNSOLICITED), of which the last two only make this
%% stricter, and the run restarts. Packets that cannot
%% be an endpoint (not ack-eliciting, or sent before the first RTT sample)
%% still continue a run, since they were not acknowledged.
-spec congested_run(
    [#sent{}],
    non_neg_integer(),
    non_neg_integer(),
    none | {non_neg_integer(), non_neg_integer()}
) -> boolean().
congested_run([], _FirstSampleAt, _Duration, _Run) ->
    false;
congested_run([#sent{pn = PN} | _] = Lost, FirstSampleAt, Duration, {PrevPN, _Newest}) when
    PN + 1 =/= PrevPN
->
    congested_run(Lost, FirstSampleAt, Duration, none);
congested_run(
    [#sent{pn = PN, ack_eliciting = true, time_sent = Sent} | Rest], FirstSampleAt, Duration, Run
) when Sent > FirstSampleAt ->
    case Run of
        none -> congested_run(Rest, FirstSampleAt, Duration, {PN, Sent});
        {_PrevPN, Newest} when Newest - Sent > Duration -> true;
        {_PrevPN, Newest} -> congested_run(Rest, FirstSampleAt, Duration, {PN, Newest})
    end;
congested_run([#sent{} | Rest], FirstSampleAt, Duration, none) ->
    congested_run(Rest, FirstSampleAt, Duration, none);
congested_run([#sent{pn = PN} | Rest], FirstSampleAt, Duration, {_PrevPN, Newest}) ->
    congested_run(Rest, FirstSampleAt, Duration, {PN, Newest}).

-spec in_flight_bytes([#sent{}]) -> non_neg_integer().
in_flight_bytes(Packets) ->
    lists:sum([Size || #sent{ack_eliciting = true, size = Size} <- Packets]).

-spec count_unsolicited([#sent{}]) -> non_neg_integer().
count_unsolicited(Packets) ->
    lists:sum([unsolicited(Packet) || Packet <- Packets]).

-spec unsolicited(#sent{}) -> 0 | 1.
unsolicited(#sent{ack_eliciting = true}) -> 0;
unsolicited(#sent{ack_eliciting = false}) -> 1.

%% The caller-supplied data of each packet, in order.
-spec datas([#sent{}]) -> [term()].
datas(Packets) ->
    [Data || #sent{data = Data} <- Packets].

%% Expand an ACK frame's largest/first-range/gap-range fields into the
%% acknowledged {Start, End} ranges (RFC 9000 §19.3), rejecting a range
%% that reaches below packet number 0 (§19.3.1). A range stays a pair of
%% bounds, never a list of packet numbers, so its size costs nothing.
-spec ack_to_ranges(non_neg_integer(), non_neg_integer(), [{non_neg_integer(), non_neg_integer()}]) ->
    [{non_neg_integer(), non_neg_integer()}] | {error, negative_ack_range}.
ack_to_ranges(LargestAcked, FirstRange, _AckRanges) when FirstRange > LargestAcked ->
    {error, negative_ack_range};
ack_to_ranges(LargestAcked, FirstRange, AckRanges) ->
    Start = LargestAcked - FirstRange,
    case gap_ranges(Start, AckRanges) of
        {error, _} = Error -> Error;
        Rest -> [{Start, LargestAcked} | Rest]
    end.

gap_ranges(_PrevStart, []) ->
    [];
gap_ranges(PrevStart, [{Gap, Range} | _Rest]) when Gap + Range + 2 > PrevStart ->
    {error, negative_ack_range};
gap_ranges(PrevStart, [{Gap, Range} | Rest]) ->
    End = PrevStart - Gap - 2,
    Start = End - Range,
    case gap_ranges(Start, Rest) of
        {error, _} = Error -> Error;
        Tail -> [{Start, End} | Tail]
    end.

pn_in_ranges(_PN, []) ->
    false;
pn_in_ranges(PN, [{Start, End} | _]) when PN >= Start, PN =< End ->
    true;
pn_in_ranges(PN, [_ | Rest]) ->
    pn_in_ranges(PN, Rest).
