-module(roadrunner_quic_flow).
-moduledoc false.

%% QUIC flow control for one window (RFC 9000 §4), connection-level or
%% per-stream. The two are structurally identical (MAX_DATA vs
%% MAX_STREAM_DATA), so a connection keeps one of these for the connection
%% and one per stream.
%%
%% Send side: bytes sent are tracked against the peer's advertised limit;
%% sending past it is refused and surfaced as blocked (the connection then
%% sends DATA_BLOCKED), and a received MAX_DATA frame raises the limit.
%% Receive side: bytes received are tracked against our advertised limit,
%% an overrun is rejected as a flow-control error (§4.1), and once enough
%% of the window has been consumed a fresh limit is granted so the peer is
%% not stalled. The connection says which bytes are, and when: bytes held
%% past a gap never are, so what is held stays within the window. Bytes it
%% hands to a process that has yet to deal with them count only once that
%% process is past them. It is asked with a mark, sent behind them when
%% they would earn a new limit and sent back when it gets there, so it
%% reports once per limit granted and not once per chunk. Pure: the
%% connection sends the frames and marks, and feeds the byte counts back in.

-export([
    new/2,
    can_send/2,
    on_data_sent/3,
    on_wait/2,
    sent_at/1,
    on_max_data_received/2,
    send_blocked/1,
    on_data_received/2,
    on_data_consumed/2,
    on_data_handed/2,
    on_mark/2,
    refill/1,
    send_window/1,
    recv_window/1,
    bytes_sent/1,
    bytes_received/1
]).

-export_type([t/0]).

%% Grant a new limit once more than a quarter of the window has been
%% consumed since the last grant (RFC 9000 §4.1 leaves the fraction to the
%% implementation), keeping the peer in credit under sustained transfer.
-define(REFILL_NUM, 3).
-define(REFILL_DEN, 4).

-record(flow, {
    %% Send side: limited by the peer's MAX_DATA.
    bytes_sent = 0 :: non_neg_integer(),
    send_max :: non_neg_integer(),
    send_blocked = false :: boolean(),
    %% Since when nothing was sent on it with something to send (`sent_at/1`),
    %% in `erlang:monotonic_time(millisecond)`.
    sent_at = undefined :: integer() | undefined,
    %% Receive side: our advertised limit on the peer.
    bytes_received = 0 :: non_neg_integer(),
    recv_max :: non_neg_integer(),
    %% The bytes consumed, which the window's credit is counted from: the
    %% peer is held to one window past them.
    bytes_credited = 0 :: non_neg_integer(),
    %% The bytes handed over and not known to be dealt with yet, and
    %% whether a mark is out behind some of them.
    bytes_handed = 0 :: non_neg_integer(),
    marked = false :: boolean(),
    %% The window size granted each refill.
    initial_max :: non_neg_integer()
}).

-opaque t() :: #flow{}.

%% =============================================================================
%% State
%% =============================================================================

-doc """
A fresh flow-control window. `Initial` is the limit we advertise to the
peer (our receive window); `Peer` is the peer's advertised limit on us (our
send window).
""".
-spec new(non_neg_integer(), non_neg_integer()) -> t().
new(Initial, Peer) ->
    #flow{send_max = Peer, recv_max = Initial, initial_max = Initial}.

%% =============================================================================
%% Send side
%% =============================================================================

-doc "Whether `Size` more bytes fit within the peer's current send limit.".
-spec can_send(non_neg_integer(), t()) -> boolean().
can_send(Size, #flow{bytes_sent = Sent, send_max = Max}) ->
    Sent + Size =< Max.

-doc """
Record `Size` bytes sent at `Now`. Returns `blocked` once the send limit is
reached (the connection then sends DATA_BLOCKED), otherwise `ok`.
""".
-spec on_data_sent(non_neg_integer(), integer(), t()) -> {ok | blocked, t()}.
on_data_sent(Size, Now, #flow{bytes_sent = Sent, send_max = Max} = Flow) ->
    NewSent = Sent + Size,
    case NewSent >= Max of
        true -> {blocked, Flow#flow{bytes_sent = NewSent, sent_at = Now, send_blocked = true}};
        false -> {ok, Flow#flow{bytes_sent = NewSent, sent_at = Now, send_blocked = false}}
    end.

-doc "There is something to send from `Now` on, where there was nothing: its wait starts.".
-spec on_wait(integer(), t()) -> t().
on_wait(Now, Flow) ->
    Flow#flow{sent_at = Now}.

-doc """
Since when nothing was sent on this window while there was something to send:
when data last went out, or when it began to wait. `undefined` before either.
""".
-spec sent_at(t()) -> integer() | undefined.
sent_at(#flow{sent_at = SentAt}) ->
    SentAt.

-doc "Raise the send limit from a received MAX_DATA frame (limits only increase).".
-spec on_max_data_received(non_neg_integer(), t()) -> t().
on_max_data_received(NewMax, #flow{send_max = OldMax} = Flow) ->
    Flow#flow{send_max = max(OldMax, NewMax), send_blocked = false}.

-doc "Whether sending is currently blocked by the peer's limit.".
-spec send_blocked(t()) -> boolean().
send_blocked(#flow{send_blocked = Blocked}) ->
    Blocked.

%% =============================================================================
%% Receive side
%% =============================================================================

-doc """
Record `Size` bytes received, or reject them as `flow_control_error`
(RFC 9000 §4.1) if they exceed the limit we advertised.
""".
-spec on_data_received(non_neg_integer(), t()) -> {ok, t()} | {error, flow_control_error}.
on_data_received(Size, #flow{bytes_received = Received, recv_max = Max} = Flow) ->
    NewReceived = Received + Size,
    case NewReceived > Max of
        true -> {error, flow_control_error};
        false -> {ok, Flow#flow{bytes_received = NewReceived}}
    end.

-doc "Record `Size` of the bytes received as consumed: they earn the peer credit again.".
-spec on_data_consumed(non_neg_integer(), t()) -> t().
on_data_consumed(Size, #flow{bytes_credited = Credited} = Flow) ->
    Flow#flow{bytes_credited = Credited + Size}.

-doc """
Record `Size` of the bytes received as handed to a process that has yet to
deal with them: they earn the peer credit once it is past a mark behind them
(`on_mark/2`).
""".
-spec on_data_handed(non_neg_integer(), t()) -> t().
on_data_handed(Size, #flow{bytes_handed = Handed} = Flow) ->
    Flow#flow{bytes_handed = Handed + Size}.

-doc "The mark `refill/1` gave with `Bytes` is back: they are consumed.".
-spec on_mark(non_neg_integer(), t()) -> t().
on_mark(Bytes, #flow{bytes_credited = Credited, bytes_handed = Handed} = Flow) ->
    Flow#flow{bytes_credited = Credited + Bytes, bytes_handed = Handed - Bytes, marked = false}.

-doc """
What the receive side is due (RFC 9000 §4.1), to be asked after every change to
it until the answer is `none`:

- `{grant, NewMax, Flow}`: enough of the window is consumed. `NewMax` is the
  bytes consumed plus a full window, to send in a MAX_DATA frame.
- `{mark, Bytes, Flow}`: enough would be with the `Bytes` handed over, and no
  mark is out. One is to follow them, and `on_mark/2` to be told `Bytes`
  when it is back.
""".
-spec refill(t()) -> {grant | mark, non_neg_integer(), t()} | none.
refill(
    #flow{
        recv_max = Max,
        initial_max = Initial,
        bytes_credited = Credited,
        bytes_handed = Handed,
        marked = Marked
    } = Flow
) ->
    case Max - Initial * ?REFILL_NUM div ?REFILL_DEN of
        Due when Credited > Due ->
            NewMax = Credited + Initial,
            {grant, NewMax, Flow#flow{recv_max = NewMax}};
        Due when not Marked, Credited + Handed > Due ->
            {mark, Handed, Flow#flow{marked = true}};
        _Due ->
            none
    end.

%% =============================================================================
%% Queries
%% =============================================================================

-doc "Bytes that may still be sent before hitting the peer's limit.".
-spec send_window(t()) -> non_neg_integer().
send_window(#flow{bytes_sent = Sent, send_max = Max}) ->
    max(0, Max - Sent).

-doc "Bytes the peer may still send before hitting our advertised limit.".
-spec recv_window(t()) -> non_neg_integer().
recv_window(#flow{bytes_received = Received, recv_max = Max}) ->
    max(0, Max - Received).

-doc "Total bytes sent on this window.".
-spec bytes_sent(t()) -> non_neg_integer().
bytes_sent(#flow{bytes_sent = Sent}) ->
    Sent.

-doc "Total bytes received on this window.".
-spec bytes_received(t()) -> non_neg_integer().
bytes_received(#flow{bytes_received = Received}) ->
    Received.
