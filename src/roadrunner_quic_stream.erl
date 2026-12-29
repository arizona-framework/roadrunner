-module(roadrunner_quic_stream).
-moduledoc false.

%% QUIC stream state (RFC 9000 §2/§3), pure: both directions of one stream.
%%
%% RECEIVE side: turns out-of-order, overlapping, and retransmitted STREAM
%% frame pieces into the in-order byte stream the application reads. The
%% connection loop feeds each received STREAM frame in with
%% `receive_data/4` and turns the result into a `{stream_data, StreamId,
%% Bytes, Fin}` event, including the FIN-only `{<<>>, true}` case the
%% HTTP/3 layer dispatches a request on. A RESET_STREAM aborts the receive
%% side via `reset/2`. Data held out of order is a list of runs, one per
%% stretch of touching bytes (`t:run/0`), so its length is the number of
%% gaps the peer left, not the number of pieces it sent. `gaps/1` tells it:
%% the connection loop bounds it, as each piece walks the runs above it.
%%
%% SEND side: holds only the not-yet-sent bytes plus the send offset. The
%% loop `enqueue/2`s outbound bytes, `finish/1`es the stream, and pulls the
%% next STREAM-frame slice with `next_frame/2` within a byte budget it
%% computed from flow credit; the FIN rides the slice that drains the
%% buffer (or a lone empty frame when there is no data left), once.
%% Retransmission is the loop's loss layer replaying the frames it recorded,
%% so this buffer keeps no sent-but-unacknowledged copy. A received
%% STOP_SENDING clears the buffer via `stop_sending/1`.
%%
%% Pure and stateless about windows: flow control (both the receive-window
%% limit / MAX_STREAM_DATA grants and the send credit) stays in the loop's
%% `roadrunner_quic_flow`. This module owns ordering, the RFC 9000 §4.5
%% final-size rules (returning `final_size_error`), and the send-offset /
%% FIN bookkeeping. The loop holds one of these per stream id, alongside
%% the per-stream flow window.

-export([new/0, receive_data/4, reset/2, was_reset/1, gaps/1]).
-export([
    enqueue/2,
    unsent/1,
    finish/1,
    next_frame/2,
    stop_sending/1,
    peer_stopped/1,
    ask_stop/1,
    release/1,
    released/1,
    send_pending/1,
    send_abandoned/1,
    send_owed/1,
    send_offset/1,
    send_ended/1,
    takes_data/1,
    answered/1,
    recv_offset/1,
    is_terminal/1
]).

-export_type([t/0]).

%% The largest binary joining two pieces copies into, so a run of tiny ones
%% is held in few binaries and a join never copies a run whole.
-define(MAX_JOINED, 1024).

%% Touching bytes held above the read cursor: their start and end offsets
%% (end excluded) and the bytes, one binary up to ?MAX_JOINED. A longer run
%% keeps its first and last binaries apart, where the next piece joins it.
-type run() :: {non_neg_integer(), non_neg_integer(), run_data()}.
-type run_data() :: binary() | {binary(), iodata(), binary()}.

-record(stream, {
    %% Next byte to deliver: the length of the contiguous prefix already
    %% handed to the application, or the final size once reset.
    offset = 0 :: non_neg_integer(),
    %% Data held above a gap: highest run first, as most out-of-order data
    %% arrives at the end, no two touching, every one strictly above `offset`.
    runs = [] :: [run()],
    %% `length(runs)`.
    gaps = 0 :: non_neg_integer(),
    %% The stream's final size once a FIN (or RESET_STREAM) sets it.
    final_size = undefined :: non_neg_integer() | undefined,
    %% Whether the FIN has already been delivered (so a retransmit does
    %% not deliver it twice).
    fin_delivered = false :: boolean(),
    %% Set by a RESET_STREAM: the receive side is aborted, so later STREAM
    %% frames deliver nothing (RFC 9000 §3.2).
    aborted = false :: boolean(),
    %% Send side: the offset of the next byte to put on the wire.
    send_offset = 0 :: non_neg_integer(),
    %% Send side: the bytes enqueued but not yet sliced into a frame.
    send_buf = <<>> :: binary(),
    %% Send side: whether finish/1 has marked the stream's FIN.
    send_fin = false :: boolean(),
    %% Send side: whether a slice carrying the FIN has been produced, so it
    %% is not emitted twice (a retransmit replays the recorded frame).
    fin_sent = false :: boolean(),
    %% Send side: set by stop_sending/1 (a received STOP_SENDING or a local
    %% reset abandoned the send side). Distinguishes an aborted send from a
    %% naturally drained one, so a deferred backpressure reply releases with
    %% an error rather than ok. See `send_abandoned/1`.
    send_stopped = false :: boolean(),
    %% Set by release/1: the owner will write no more on a stream whose send
    %% side was reset, so it may be pruned once its receive side ends.
    released = false :: boolean(),
    %% Whether the peer sent a STOP_SENDING for the stream (`peer_stopped/1`).
    peer_stopped = false :: boolean(),
    %% Whether the peer was asked to stop sending (`ask_stop/1`).
    stop_asked = false :: boolean()
}).

-opaque t() :: #stream{}.

-doc "A fresh receive stream, read cursor at offset 0.".
-spec new() -> t().
new() ->
    #stream{}.

-doc """
Take a received STREAM frame piece (`Offset`, `Data`, end-of-stream `Fin`)
and return the bytes that are now contiguous from the read cursor and
whether the stream's end has been reached.

`Deliverable` is the newly contiguous bytes (empty when the frame only
filled a gap above the cursor, or was a pure duplicate). `FinReached` is
true exactly once, when the contiguous data first reaches the final size;
combined with an empty `Deliverable` that is the FIN-only end-of-stream.
Returns `{error, final_size_error}` on an RFC 9000 §4.5 violation (data
past the final size, a conflicting final size, or a final size below
already-received data).
""".
-spec receive_data(non_neg_integer(), binary(), boolean(), t()) ->
    {ok, binary(), boolean(), t()} | {error, final_size_error}.
receive_data(Offset, Data, Fin, #stream{aborted = true} = Stream) ->
    %% RESET_STREAM aborted the receive side: late data is ignored, but it is
    %% held to the final size the reset gave, as after a FIN (RFC 9000 §4.5).
    case final_size(Offset + byte_size(Data), Fin, Stream) of
        {error, _} = Error -> Error;
        {ok, _FinalSize} -> {ok, <<>>, false, Stream}
    end;
receive_data(Offset, Data, Fin, #stream{offset = Cursor} = Stream) ->
    End = Offset + byte_size(Data),
    case final_size(End, Fin, Stream) of
        {error, _} = Error ->
            Error;
        {ok, FinalSize} ->
            {KeepOffset, KeepData} = trim(Offset, Data, Cursor),
            {Deliverable, NewCursor, Stream1} = hold_or_deliver(KeepOffset, KeepData, Stream),
            FinReached = FinalSize =/= undefined andalso NewCursor >= FinalSize,
            DeliverFin = FinReached andalso not Stream#stream.fin_delivered,
            {ok, Deliverable, DeliverFin, Stream1#stream{
                offset = NewCursor,
                final_size = FinalSize,
                fin_delivered = FinReached
            }}
    end.

-doc """
Abort the receive side on a RESET_STREAM, validating its final size
against what was already received (RFC 9000 §4.5). On success the receive
side is terminal: buffered data is discarded, later STREAM frames deliver
nothing (RFC 9000 §3.2), and `recv_offset/1` is the final size, all of it
accounted for. Returns `{error, final_size_error}` on a
conflicting or too-small final size.
""".
-spec reset(non_neg_integer(), t()) -> {ok, t()} | {error, final_size_error}.
reset(FinalSize, #stream{final_size = Existing} = Stream) ->
    case
        (Existing =/= undefined andalso FinalSize =/= Existing) orelse
            FinalSize < highest_received(Stream)
    of
        true ->
            {error, final_size_error};
        false ->
            {ok, Stream#stream{
                offset = FinalSize, final_size = FinalSize, runs = [], gaps = 0, aborted = true
            }}
    end.

-doc """
How many gaps the peer has left in what it sent: the runs of bytes held out
of order, each waiting on the bytes before it.
""".
-spec gaps(t()) -> non_neg_integer().
gaps(#stream{gaps = Gaps}) ->
    Gaps.

%% =============================================================================
%% Send side
%% =============================================================================

-doc "How many bytes enqueued on the stream have not been sent yet.".
-spec unsent(t()) -> non_neg_integer().
unsent(#stream{send_buf = Buf}) ->
    byte_size(Buf).

-doc "Append outbound bytes to the stream's send buffer.".
-spec enqueue(iodata(), t()) -> t().
enqueue(Data, #stream{send_buf = <<>>} = Stream) ->
    %% First write into an empty buffer (the common single-response case): store
    %% the bytes directly, with no copy when Data is already a binary, instead of
    %% concatenating onto the empty buffer (which copies the whole body).
    Stream#stream{send_buf = iolist_to_binary(Data)};
enqueue(Data, #stream{send_buf = Buf} = Stream) ->
    Stream#stream{send_buf = <<Buf/binary, (iolist_to_binary(Data))/binary>>}.

-doc """
Mark the stream's FIN; the next slice that drains the send buffer carries
it (or a lone empty frame when there is no data left). Idempotent.
""".
-spec finish(t()) -> t().
finish(#stream{} = Stream) ->
    Stream#stream{send_fin = true}.

-doc """
Produce the next STREAM-frame slice, at most `MaxBytes` data bytes (the
loop's flow/packet budget). Returns `{Offset, Data, Fin, State}` where
`Offset` is the slice's first byte and `Fin` is set only when the slice
drains the buffer on a finished stream, or `nothing` when there is no data
and no pending FIN (or the FIN was already produced). A FIN with no data
left is a single empty frame, emitted once.
""".
-spec next_frame(non_neg_integer(), t()) ->
    {non_neg_integer(), binary(), boolean(), t()} | nothing.
next_frame(_MaxBytes, #stream{fin_sent = true}) ->
    nothing;
next_frame(_MaxBytes, #stream{send_buf = <<>>, send_fin = false}) ->
    nothing;
next_frame(_MaxBytes, #stream{send_buf = <<>>, send_fin = true, send_offset = Offset} = Stream) ->
    {Offset, <<>>, true, Stream#stream{fin_sent = true}};
next_frame(MaxBytes, #stream{send_buf = Buf, send_offset = Offset, send_fin = SendFin} = Stream) ->
    case min(MaxBytes, byte_size(Buf)) of
        0 ->
            nothing;
        Take ->
            <<Slice:Take/binary, Rest/binary>> = Buf,
            Fin = SendFin andalso Rest =:= <<>>,
            {Offset, Slice, Fin, Stream#stream{
                send_offset = Offset + Take, send_buf = Rest, fin_sent = Fin
            }}
    end.

-doc "Whether the peer reset the stream (`reset/2`).".
-spec was_reset(t()) -> boolean().
was_reset(#stream{aborted = Aborted}) ->
    Aborted.

-doc """
Stop sending on a received STOP_SENDING (RFC 9000 §3.5): discard the
unsent buffer and cancel any pending FIN, so `next_frame/2` produces
nothing more. The loop sends a RESET_STREAM separately.
""".
-spec stop_sending(t()) -> t().
stop_sending(#stream{} = Stream) ->
    Stream#stream{send_buf = <<>>, send_fin = false, send_stopped = true}.

-doc """
Note a STOP_SENDING from the peer (RFC 9000 §19.5): `{first, Stream}`, or
`repeated` when one came before, which asks for nothing new.
""".
-spec peer_stopped(t()) -> {first, t()} | repeated.
peer_stopped(#stream{peer_stopped = true}) -> repeated;
peer_stopped(#stream{} = Stream) -> {first, Stream#stream{peer_stopped = true}}.

-doc """
Ask the peer to stop sending on the stream: `{send, Stream}` when a
STOP_SENDING is to go out, or `no_need` when one did already, or the peer's
side is over, all of it received or reset (RFC 9000 §3.5).
""".
-spec ask_stop(t()) -> {send, t()} | no_need.
ask_stop(#stream{stop_asked = Asked, fin_delivered = Ended, aborted = Aborted}) when
    Asked; Ended; Aborted
->
    no_need;
ask_stop(#stream{} = Stream) ->
    {send, Stream#stream{stop_asked = true}}.

-doc "Whether the stream has unsent data or an unsent FIN to send.".
-spec send_pending(t()) -> boolean().
send_pending(#stream{fin_sent = true}) -> false;
send_pending(#stream{send_buf = <<>>, send_fin = false}) -> false;
send_pending(#stream{}) -> true.

-doc """
Whether the send side was abandoned rather than drained: the receive side
was reset by the peer (`aborted`), or the send side was stopped via
`stop_sending/1` (a received STOP_SENDING or a local reset). A deferred
backpressure reply on such a stream releases with an error, not `ok`, so a
streaming worker does not treat the data as delivered and re-send.
""".
-spec send_abandoned(t()) -> boolean().
send_abandoned(#stream{aborted = Aborted, send_stopped = Stopped}) ->
    Aborted orelse Stopped.

-doc """
Whether the peer started this stream and still waits on our send side:
something arrived on it (bytes, buffered or delivered, or a final size), and
our send side has neither put its FIN on the wire nor been abandoned. On a
request stream that is a response still owed, or still in flight.
""".
-spec send_owed(t()) -> boolean().
send_owed(#stream{fin_sent = true}) -> false;
send_owed(#stream{aborted = true}) -> false;
send_owed(#stream{send_stopped = true}) -> false;
send_owed(#stream{offset = 0, runs = [], final_size = undefined}) -> false;
send_owed(#stream{}) -> true.

-doc """
Whether the send side is over: its FIN is on the wire, or it was abandoned
with a RESET_STREAM (`stop_sending/1`, after a peer STOP_SENDING or a local
reset). Nothing more may be sent on it, a RESET_STREAM included (RFC 9000
§3.1).
""".
-spec send_ended(t()) -> boolean().
send_ended(#stream{fin_sent = FinSent, send_stopped = Stopped}) ->
    FinSent orelse Stopped.

-doc """
Whether more may be written: the last write (`finish/1`) has not come, though
its FIN may still wait behind bytes that flow control holds back, and the send
side was not abandoned. What follows a FIN would go out before it, behind the
trailers of the response.
""".
-spec takes_data(t()) -> boolean().
takes_data(#stream{send_fin = Fin, send_stopped = Stopped}) ->
    not (Fin orelse Stopped).

-doc """
Whether the owner has given the whole response, its FIN queued if not yet on
the wire (flow control can hold the end back), or the send side is over
(`send_ended/1`). A complete response is not one to cancel: the peer keeps it
(RFC 9114 §4.1.1). One the peer reset its side of no longer goes out
(`send_abandoned/1`), so a queued FIN then does not count: the send side must
still be ended.
""".
-spec answered(t()) -> boolean().
answered(#stream{send_fin = Fin, aborted = Aborted} = Stream) ->
    (Fin andalso not Aborted) orelse send_ended(Stream).

-doc """
The owner is done writing to the stream: one whose send side was reset may
now be pruned once its receive side ends (`is_terminal/1`). Until then a
reset stream is kept, so a late write finds it stopped instead of opening it
again from offset 0.
""".
-spec release(t()) -> t().
release(#stream{} = Stream) ->
    Stream#stream{released = true}.

-doc "Whether the owner released the stream (`release/1`).".
-spec released(t()) -> boolean().
released(#stream{released = Released}) ->
    Released.

-doc """
Whether both directions are finished, so the stream can be pruned: the send
FIN is on the wire, or the send side was reset and the owner released it
(`release/1`), and the receive side has reached its final size and either
delivered its FIN or been reset (RFC 9000 §3).
""".
-spec is_terminal(t()) -> boolean().
is_terminal(#stream{
    fin_sent = FinSent,
    send_stopped = Stopped,
    released = Released,
    final_size = FinalSize,
    fin_delivered = FinDelivered,
    aborted = Aborted
}) when
    FinalSize =/= undefined
->
    (FinSent orelse (Stopped andalso Released)) andalso (FinDelivered orelse Aborted);
is_terminal(#stream{}) ->
    false.

-doc """
The send offset: the number of stream bytes already put on the wire, which is
the Final Size to carry in a RESET_STREAM (RFC 9000 §19.4) once the send side
is abandoned.
""".
-spec send_offset(t()) -> non_neg_integer().
send_offset(#stream{send_offset = Offset}) -> Offset.

-doc """
The receive offset: the length of the contiguous prefix already delivered, so
every buffered out-of-order byte lies above it; the final size once reset.
""".
-spec recv_offset(t()) -> non_neg_integer().
recv_offset(#stream{offset = Offset}) -> Offset.

%% =============================================================================
%% Internal
%% =============================================================================

%% Validate the frame's end offset against the final size and, on a FIN,
%% establish it (RFC 9000 §4.5).
-spec final_size(non_neg_integer(), boolean(), t()) ->
    {ok, non_neg_integer() | undefined} | {error, final_size_error}.
final_size(End, Fin, #stream{final_size = Final} = Stream) ->
    case Final of
        %% A FIN sets the final size, but it cannot fall below data already
        %% received.
        undefined when Fin ->
            case End < highest_received(Stream) of
                true -> {error, final_size_error};
                false -> {ok, End}
            end;
        undefined ->
            {ok, undefined};
        %% Data may not extend past an established final size.
        _ when End > Final ->
            {error, final_size_error};
        %% A FIN may not contradict an established final size.
        _ when Fin andalso End =/= Final ->
            {error, final_size_error};
        _ ->
            {ok, Final}
    end.

%% The offset one past the highest byte received so far (delivered or
%% buffered).
-spec highest_received(t()) -> non_neg_integer().
highest_received(#stream{offset = Cursor, runs = []}) ->
    Cursor;
highest_received(#stream{runs = [{_Start, End, _Data} | _]}) ->
    End.

%% Drop the part of a piece that the read cursor has already delivered.
-spec trim(non_neg_integer(), binary(), non_neg_integer()) -> {non_neg_integer(), binary()}.
trim(Offset, Data, Cursor) when Offset >= Cursor ->
    {Offset, Data};
trim(Offset, Data, Cursor) ->
    Drop = Cursor - Offset,
    case Data of
        <<_:Drop/binary, Tail/binary>> -> {Cursor, Tail};
        _ -> {Cursor, <<>>}
    end.

%% Take a piece at or above the read cursor: hold it when it leaves a gap,
%% deliver it at the cursor, with the run it reaches if any. What is
%% delivered is a copy, so what the owner keeps of a tiny piece does not hold
%% the packet it came in; what is held is copied by `own/1`.
-spec hold_or_deliver(non_neg_integer(), binary(), t()) -> {binary(), non_neg_integer(), t()}.
hold_or_deliver(_Offset, <<>>, #stream{offset = Cursor} = Stream) ->
    {<<>>, Cursor, Stream};
hold_or_deliver(Cursor, Data, #stream{offset = Cursor, runs = []} = Stream) ->
    {binary:copy(Data), Cursor + byte_size(Data), Stream};
hold_or_deliver(Offset, Data, #stream{offset = Cursor, runs = Runs, gaps = Gaps} = Stream) ->
    case insert(Offset, Offset + byte_size(Data), Data, Runs, Gaps, []) of
        held ->
            {<<>>, Cursor, Stream};
        {Runs1, Gaps1} when Offset =:= Cursor ->
            {{Cursor, End, RunData}, Rest} = take_lowest(Runs1),
            {flatten(RunData), End, Stream#stream{runs = Rest, gaps = Gaps1 - 1}};
        {Runs1, Gaps1} ->
            {<<>>, Cursor, Stream#stream{runs = Runs1, gaps = Gaps1}}
    end.

%% Insert a piece into the runs, `held` when one has all its bytes already.
%% `Above` holds the runs wholly above it that were passed, lowest first, and
%% `Gaps` the number of runs.
-spec insert(
    non_neg_integer(), non_neg_integer(), binary(), [run()], non_neg_integer(), [run()]
) -> {[run(), ...], pos_integer()} | held.
insert(Start, End, Data, [{RunStart, _, _} = Run | Runs], Gaps, Above) when End < RunStart ->
    insert(Start, End, Data, Runs, Gaps, [Run | Above]);
insert(Start, End, _Data, [{RunStart, RunEnd, _} | _], _Gaps, _Above) when
    RunStart =< Start, End =< RunEnd
->
    held;
insert(Start, End, Data, Runs, Gaps, Above) ->
    {Runs1, Gaps1} = place(Start, End, Data, Runs, Gaps),
    {lists:reverse(Above, Runs1), Gaps1}.

%% Place a piece above or against the highest of these runs, keeping the
%% bytes already held where they overlap (the wire guarantees the bytes at an
%% offset are identical, RFC 9000 §2.2). A piece that touches a run joins it:
%% its bytes past the run go on the run's end, and those before it join the
%% runs below first.
-spec place(non_neg_integer(), non_neg_integer(), binary(), [run()], non_neg_integer()) ->
    {[run(), ...], pos_integer()}.
place(Start, End, Data, [{RunStart, RunEnd, _} = Run | Runs], Gaps) when Start =< RunEnd ->
    Extended = extend(Run, Start, End, Data),
    case Start < RunStart of
        true ->
            Before = binary:part(Data, 0, RunStart - Start),
            {[Below | Lower], Gaps1} = place(Start, RunStart, Before, Runs, Gaps),
            {[join(Below, Extended) | Lower], Gaps1 - 1};
        false ->
            {[Extended | Runs], Gaps}
    end;
place(Start, End, Data, Runs, Gaps) ->
    {[{Start, End, held(Data)} | Runs], Gaps + 1}.

%% Add to a run the bytes a piece has past its end, if any.
-spec extend(run(), non_neg_integer(), non_neg_integer(), binary()) -> run().
extend({_RunStart, RunEnd, _RunData} = Run, Start, End, Data) when End > RunEnd ->
    join(Run, {RunEnd, End, held(binary:part(Data, RunEnd - Start, End - RunEnd))});
extend(Run, _Start, _End, _Data) ->
    Run.

%% A piece is a view into the packet it came in and keeps all of it, up to
%% 64 KB, while it is held. One that is less than half of what it keeps is
%% copied out, so a stream holds at most about twice the bytes flow control
%% counts.
-spec held(binary()) -> binary().
held(Data) ->
    roadrunner_bin:own(Data, 2).

%% Join two runs, the second starting where the first ends.
-spec join(run(), run()) -> run().
join({Start, Mid, Low}, {Mid, End, High}) ->
    {Start, End, join_data(Low, High)}.

%% Only the binaries on each side of the seam are copied together, while they
%% fit in ?MAX_JOINED.
-spec join_data(run_data(), run_data()) -> run_data().
join_data({First, Inner, Last}, {First1, Inner1, Last1}) ->
    {First, [Inner, Last, First1 | Inner1], Last1};
join_data({First, Inner, Last}, High) when byte_size(Last) + byte_size(High) =< ?MAX_JOINED ->
    {First, Inner, <<Last/binary, High/binary>>};
join_data({First, Inner, Last}, High) ->
    {First, [Inner, Last], High};
join_data(Low, {First, Inner, Last}) when byte_size(Low) + byte_size(First) =< ?MAX_JOINED ->
    {<<Low/binary, First/binary>>, Inner, Last};
join_data(Low, {First, Inner, Last}) ->
    {Low, [First | Inner], Last};
join_data(Low, High) when byte_size(Low) + byte_size(High) =< ?MAX_JOINED ->
    <<Low/binary, High/binary>>;
join_data(Low, High) ->
    {Low, [], High}.

%% Split off the lowest run, the last of the list.
-spec take_lowest([run(), ...]) -> {run(), [run()]}.
take_lowest([Run]) ->
    {Run, []};
take_lowest([Run | Runs]) ->
    {Lowest, Rest} = take_lowest(Runs),
    {Lowest, [Run | Rest]}.

-spec flatten(run_data()) -> binary().
flatten({First, Inner, Last}) -> iolist_to_binary([First, Inner, Last]);
flatten(Data) -> Data.
