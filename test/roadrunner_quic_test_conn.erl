-module(roadrunner_quic_test_conn).
-moduledoc false.

%% In-test native QUIC CLIENT connection: a proc_lib process that connects to
%% the native server over UDP, completes the QUIC + TLS 1.3 handshake, and
%% then carries 1-RTT application streams. The client counterpart to
%% roadrunner_quic_connection. It owns its own UDP socket and reads it
%% directly (unlike the server shell, which the listener feeds). The
%% packet/frame/key pipeline is the production roadrunner_quic_* modules
%% (role-agnostic); the TLS handshake is driven by
%% roadrunner_quic_test_handshake over the client primitives in
%% roadrunner_quic_test_client.
%%
%% Once connected, the owner opens streams (open_bidi/open_uni) and writes
%% with send/4; the loop sends each as a STREAM frame in a 1-RTT packet and
%% delivers received stream data back to the owner as
%% {quic_test_stream, Conn, StreamId, Data, Fin}. The h3 framing on top is
%% roadrunner_quic_test_h3.
%%
%% It keeps to the server's flow control (RFC 9000 §4.1): stream data goes
%% out only within the stream's and the connection's send limits, which start
%% at the server's transport parameters and grow with its MAX_STREAM_DATA and
%% MAX_DATA. A send that reaches a limit waits for more credit, with the later
%% sends on its stream, and is answered once all its data is out, or once its
%% stream or the connection ends first; once the server has closed the
%% connection, no credit comes, so such a send fails at once. The
%% `ignore_credit` option turns this off, so a test can make the server see a
%% client send past its limits.
%%
%% It sends each packet once, and never again if it gets lost. So it has no more
%% than ?MAX_IN_FLIGHT packets of stream data on their way: the server's socket can
%% hold these, and the kernel drops nothing. Data past that waits for the server's
%% acknowledgments, as it waits for credit.
%%
%% The client keeps the server's stateless reset tokens (the handshake id's
%% from its transport parameters, the rest from NEW_CONNECTION_ID) and tells
%% the owner of a datagram that does not decrypt and ends in one, as
%% {quic_test_stateless_reset, Conn} (RFC 9000 §10.3.1). It keeps the
%% address validation tokens the server sends with NEW_TOKEN too (§19.7),
%% which a later connection presents in its Initial with the `token` option
%% (§8.1.3).
%%
%% The CID flow (RFC 9000 §17.2/§7.2): the client picks a random Initial DCID
%% (the server's Initial-key + original_destination_connection_id anchor) and
%% a random source CID; the server replies addressed to the client's source
%% CID and carries its own SCID, which the client then uses as the
%% destination CID for its Handshake and 1-RTT packets.
%%
%% Decryption is two-phase: the client decrypts the server Initial with the
%% Initial keys to recover the ServerHello, derives the handshake keys from
%% it, then decrypts the Handshake-level packets (carrying EE/Cert/CertVerify/
%% Finished). recv drops packets whose level has no key yet, so re-running it
%% over the buffered datagrams as keys unlock reassembles the full flight.

-include_lib("public_key/include/public_key.hrl").
-include("../include/roadrunner_quic.hrl").

-export([
    connect/2,
    connect/3,
    close/1,
    open_bidi/1,
    open_uni/1,
    send/4,
    reset_stream/3,
    stop_sending/3,
    send_frames/2,
    grant_stream_credit/3,
    drop_fin/2,
    server_cids/1,
    reset_tokens/1,
    max_idle_timeout/1,
    new_tokens/1,
    retried/1,
    use_server_cid/2,
    retire_connection_id/2,
    new_connection_id/1,
    rebind/1,
    sockname/1,
    server_keys/1,
    status/1
]).

%% v1 connection-id length and the offered signature schemes: RSA and RSA-PSS
%% keys with SHA-256, then the curves P-256, P-384, P-521, Ed25519 and Ed448.
%% The server picks the one matching its key.
-define(CID_LEN, 8).
-define(SIG_SCHEME, 16#0804).
-define(SIG_SCHEMES, [16#0804, 16#0809, 16#0403, 16#0503, 16#0603, 16#0807, 16#0808]).
%% Max stream bytes per 1-RTT packet, leaving room for the short header,
%% STREAM frame header, and AEAD tag within the MTU.
-define(MAX_STREAM_CHUNK, 1000).
%% The packets of stream data that may be on their way at once. A real client keeps
%% to a congestion window (RFC 9002 §7) and sends again what got lost. Without
%% either, a server that is late for a moment is enough: the credit it gave lets
%% some 2000 small packets go out, and a socket's buffer holds some 300 of them where
%% Linux keeps to its default (`net.core.rmem_max`, 208 KB). It drops the rest.
-define(MAX_IN_FLIGHT, 64).
-define(RECV_TIMEOUT, 3000).
%% Until the server's first datagram arrives, the client resends its Initial
%% after each wait this long (RFC 9002 §6.2.4: a client with no reply probes
%% again), so a lost datagram or a slow first reply on a loaded host does not
%% fail the connect. Four resends and the last wait stay within
%% ?CONNECT_TIMEOUT.
-define(INITIAL_RESEND_TIMEOUT, 1000).
-define(INITIAL_RESENDS, 4).
-define(CONNECT_TIMEOUT, 8000).
%% The connection-level receive window this client advertises and replenishes.
%% Must match the `initial_max_data` in roadrunner_quic_test_client's transport
%% params: the flow accounting starts from the value the handshake advertised.
-define(CONN_MAX_DATA, 800000).
%% Delayed-ACK bound (RFC 9000 §13.2.1): acknowledge every second ack-eliciting
%% packet, and otherwise within this many ms so a lone tail packet is still acked.
-define(MAX_ACK_DELAY, 25).

%% Handshake message types (RFC 8446 §4).
-define(CERTIFICATE, 11).
-define(FINISHED, 20).

-record(conn, {
    socket :: roadrunner_quic_socket:socket(),
    host :: inet:ip_address() | inet:hostname(),
    port :: inet:port_number(),
    scid :: binary(),
    server_scid :: binary() | undefined,
    %% The Destination Connection ID of the first Initial, and the Source
    %% Connection ID of the Retry that answered it, if one did (RFC 9000
    %% §7.3: the server's transport parameters must name both).
    original_dcid :: binary(),
    retry_scid = undefined :: binary() | undefined,
    eph_priv :: binary(),
    ch_framed :: binary(),
    server_initial_keys :: roadrunner_quic_keys:keys(),
    hs_keys ::
        #{server := roadrunner_quic_keys:keys(), client := roadrunner_quic_keys:keys()}
        | undefined,
    app_server_keys :: roadrunner_quic_keys:keys() | undefined,
    app_client_keys :: roadrunner_quic_keys:keys() | undefined,
    owner :: pid() | undefined,
    finished_sent = false :: boolean(),
    %% Client Handshake-level packet number space (RFC 9000 §12.3): the
    %% address-validation PING takes pn 0, the client Finished pn 1.
    hs_pn = 0 :: non_neg_integer(),
    datagrams = [] :: [binary()],
    %% The sealed Initial and the resends left before the server's first
    %% datagram (see ?INITIAL_RESEND_TIMEOUT).
    initial :: binary(),
    initial_resends = ?INITIAL_RESENDS :: non_neg_integer(),
    %% 1-RTT stream state (RFC 9000 §2.1 client-initiated stream ids).
    next_bidi = 0 :: non_neg_integer(),
    next_uni = 2 :: non_neg_integer(),
    send_pn = 0 :: non_neg_integer(),
    send_offsets = #{} :: #{non_neg_integer() => non_neg_integer()},
    %% The packets of stream data that the server has not acknowledged, by their
    %% numbers, oldest first (?MAX_IN_FLIGHT).
    in_flight = queue:new() :: queue:queue(non_neg_integer()),
    %% Those it has passed over: it acknowledged a later one, and these not.
    missing = [] :: [non_neg_integer()],
    recv_streams = #{} :: #{non_neg_integer() => roadrunner_quic_stream:t()},
    %% Connection-level receive flow control (RFC 9000 §4.1): tracks received
    %% bytes and replenishes the limit with MAX_DATA so the server's send window
    %% never stalls on a long-lived connection.
    conn_flow :: roadrunner_quic_flow:t() | undefined,
    %% 1-RTT received-packet tracking (RFC 9000 §13.1): the client acknowledges
    %% the server's ack-eliciting packets so the server samples RTT, detects loss,
    %% and frees its in-flight window for congestion control.
    ack = undefined :: roadrunner_quic_ack:t() | undefined,
    %% Ack-eliciting packets received since the last ACK; an ACK goes out on the
    %% second one, or after ?MAX_ACK_DELAY if a lone packet is left (RFC 9000
    %% §13.2.1), halving the client's per-packet crypto versus acking every one.
    unacked = 0 :: non_neg_integer(),
    %% The server's connection ids by sequence number (RFC 9000 §5.1.1): its
    %% handshake SCID is 0, the rest arrive in NEW_CONNECTION_ID frames.
    %% `server_scid` is the one the client addresses.
    server_cids = #{} :: #{non_neg_integer() => binary()},
    %% Whether the owner is told of each new server connection id, as
    %% `{quic_test_new_cid, Conn, Seq, CID}` (the `cid_events` connect option).
    cid_events = false :: boolean(),
    %% Whether the owner is told of each MAX_STREAMS the server sends, as
    %% `{quic_test_max_streams, Conn, bidi | uni, Max}` (the
    %% `max_streams_events` connect option).
    max_streams_events = false :: boolean(),
    %% The sequence number of the next connection id the client issues to the
    %% server (its handshake SCID is 0, RFC 9000 §5.1.1).
    next_cid_seq = 1 :: pos_integer(),
    %% The server's stateless reset tokens (RFC 9000 §10.3).
    reset_tokens = [] :: [binary()],
    %% The server's max_idle_timeout transport parameter, 0 when absent.
    max_idle_timeout = 0 :: non_neg_integer(),
    %% The address validation tokens the server sent, newest first (RFC 9000
    %% §19.7).
    new_tokens = [] :: [binary()],
    %% The stream whose FIN-carrying datagram to discard unread, as a lossy
    %% network would (`drop_fin/2`), or `undefined`.
    drop_fin = undefined :: non_neg_integer() | undefined,
    %% Send-side flow control (RFC 9000 §4.1). The server's connection limit
    %% (initial_max_data, then its MAX_DATA) and the stream bytes sent so far.
    max_data = 0 :: non_neg_integer(),
    data_sent = 0 :: non_neg_integer(),
    %% Each stream's limit once a MAX_STREAM_DATA raised it, and the one it
    %% starts at by stream type (`StreamId rem 4`), from the server's
    %% initial_max_stream_data_*; the client may not send on the server's
    %% unidirectional streams, so that type has none.
    max_stream_data = #{} :: #{non_neg_integer() => non_neg_integer()},
    initial_stream_data = #{} :: #{0..2 => non_neg_integer()},
    %% The sends waiting for credit, oldest first, each answered once its
    %% data is all out; a stream's sends go out in order.
    sends = queue:new() :: queue:queue(pending_send()),
    %% Whether sends ignore the server's limits (the `ignore_credit` connect
    %% option), and whether the owner is told of each send that has to wait
    %% for credit, as `{quic_test_blocked, Conn, StreamId}` (the
    %% `blocked_events` connect option).
    ignore_credit = false :: boolean(),
    blocked_events = false :: boolean(),
    %% Whether the server's 1-RTT packets are acknowledged (the `acks`
    %% connect option).
    acks = true :: boolean(),
    %% Whether the server closed the connection (its CONNECTION_CLOSE came):
    %% no credit comes after that (RFC 9000 §10.2), so a send that would
    %% wait for it fails at once.
    server_closed = false :: boolean()
}).

%% A send waiting for credit: the stream, the data still to send, whether a
%% FIN ends it, and the caller to answer.
-type pending_send() :: {non_neg_integer(), binary(), boolean(), pid(), reference()}.

%% =============================================================================
%% API
%% =============================================================================

-doc """
Connect to the native QUIC server at `Host`/`Port` and complete the
handshake. Blocks until the connection is established (the server's
HANDSHAKE_DONE arrives) or the handshake fails. Returns the connection pid.
""".
-spec connect(inet:ip_address() | inet:hostname(), inet:port_number()) ->
    {ok, pid()} | {error, term()}.
connect(Host, Port) ->
    connect(Host, Port, #{}).

-doc """
As `connect/2` but with `Opts`. `stream_window => N` advertises a small
per-stream flow-control window so a test can exercise stream-level
backpressure on the server (default 800000). `max_streams_uni => N`
advertises how many unidirectional streams the server may open (default 3,
the RFC 9114 §6.2 minimum). `cipher_suites => [Codepoint]` sets the offered
TLS cipher suites (default TLS_AES_128_GCM_SHA256 only), so a test can
drive the server onto another suite's packet protection. `group => x25519 |
secp256r1` is the one key exchange group offered, with its key share
(default x25519). `cid_events => true` tells the owner of each connection
id the server issues, as `{quic_test_new_cid, Conn, Seq, CID}`.
`max_streams_events => true` tells the owner of each MAX_STREAMS the server
sends, as `{quic_test_max_streams, Conn, bidi | uni, Max}`.
`blocked_events => true` tells the owner when a send has to wait for the
server's flow-control credit, as `{quic_test_blocked, Conn, StreamId}`.
`ignore_credit => true` sends stream data past the server's flow-control
limits, as a client breaking RFC 9000 §4.1 would. `acks => false`
acknowledges none of the server's 1-RTT packets. `token =>
Token` puts an address validation token in the Initial (RFC 9000 §8.1.3).
`initial_sends => N` sends the first Initial `N` times (default 1): 0 as if
it was lost, so the client's resend carries the handshake, 2 as a duplicate.
""".
-spec connect(inet:ip_address() | inet:hostname(), inet:port_number(), map()) ->
    {ok, pid()} | {error, term()}.
connect(Host, Port, Opts) ->
    Ref = make_ref(),
    Parent = self(),
    {Pid, Mon} = spawn_monitor(fun() -> init(Parent, Ref, Host, Port, Opts) end),
    receive
        {Ref, connected} ->
            erlang:demonitor(Mon, [flush]),
            {ok, Pid};
        {Ref, {error, Reason}} ->
            erlang:demonitor(Mon, [flush]),
            {error, Reason};
        {'DOWN', Mon, process, Pid, Reason} ->
            {error, {client_crashed, Reason}}
    after ?CONNECT_TIMEOUT ->
        erlang:demonitor(Mon, [flush]),
        exit(Pid, kill),
        {error, handshake_timeout}
    end.

-doc "Close the connection and its socket.".
-spec close(pid()) -> ok.
close(Pid) ->
    Pid ! stop,
    ok.

-doc "Allocate a client-initiated bidirectional stream id (RFC 9000 §2.1).".
-spec open_bidi(pid()) -> non_neg_integer().
open_bidi(Pid) ->
    call(Pid, open_bidi).

-doc "Allocate a client-initiated unidirectional stream id (RFC 9000 §2.1).".
-spec open_uni(pid()) -> non_neg_integer().
open_uni(Pid) ->
    call(Pid, open_uni).

-doc """
Send `Data` on `StreamId` in 1-RTT packets, with the FIN bit when `Fin`.
Data past the server's flow-control limits waits for its credit (RFC 9000
§4.1), and data past ?MAX_IN_FLIGHT packets on their way waits for its
acknowledgments. So this returns `ok` once all of it is sent, or once the
stream ends first: `reset_stream/3` or the server's STOP_SENDING drops what is
left. It returns `{error, closed}` when the connection closes first, at once
when the server had already closed it, and `{error, timeout}` after 5 s still
waiting, the rest still going out as credit comes. What a STOP_SENDING
drops leaves the stream open, with no FIN or RESET_STREAM sent for it, and
a send made after it still waits for credit. Received stream data is
delivered to the connection owner as
`{quic_test_stream, Conn, StreamId, Data, Fin}`.
""".
-spec send(pid(), non_neg_integer(), iodata(), boolean()) -> ok | {error, timeout | closed}.
send(Pid, StreamId, Data, Fin) ->
    Ref = make_ref(),
    Pid ! {send, self(), Ref, StreamId, Data, Fin},
    receive
        {Ref, Result} -> Result
    after 5000 ->
        {error, timeout}
    end.

-doc """
Send a RESET_STREAM for `StreamId` with `ErrorCode` (RFC 9000 §19.4). The
final size is the number of bytes already sent on the stream; declaring a
smaller one than the peer received is a FINAL_SIZE_ERROR (§4.5), so the loop
fills it in from its per-stream send offset. Data still waiting for credit on
the stream is dropped.
""".
-spec reset_stream(pid(), non_neg_integer(), non_neg_integer()) -> ok.
reset_stream(Pid, StreamId, ErrorCode) ->
    cast_frame(Pid, {reset_stream, StreamId, ErrorCode}).

-doc "Send a STOP_SENDING for `StreamId` with `ErrorCode` (RFC 9000 §19.5).".
-spec stop_sending(pid(), non_neg_integer(), non_neg_integer()) -> ok.
stop_sending(Pid, StreamId, ErrorCode) ->
    cast_frame(Pid, {stop_sending, StreamId, ErrorCode}).

-doc """
Send `Frames` together in one 1-RTT packet, as written: a STREAM frame
carries its own offset, and moves the stream's send offset past its data.
""".
-spec send_frames(pid(), [roadrunner_quic_frame:frame()]) -> ok.
send_frames(Pid, Frames) ->
    Ref = make_ref(),
    Pid ! {frames, self(), Ref, Frames},
    receive
        {Ref, ok} -> ok
    after 5000 ->
        {error, timeout}
    end.

-doc """
Grant `StreamId` more send credit by sending a MAX_STREAM_DATA raising its
limit to `MaxStreamData` (RFC 9000 §19.10), so a server stalled on a small
per-stream window resumes sending.
""".
-spec grant_stream_credit(pid(), non_neg_integer(), non_neg_integer()) -> ok.
grant_stream_credit(Pid, StreamId, MaxStreamData) ->
    cast_frame(Pid, {max_stream_data, StreamId, MaxStreamData}).

-doc """
Discard, unread and unacknowledged, the first datagram from the server
carrying the FIN of `StreamId`, as if the network lost it, so a test can
make the server detect the loss of a response's last packet and resend.
""".
-spec drop_fin(pid(), non_neg_integer()) -> ok.
drop_fin(Pid, StreamId) ->
    call(Pid, {drop_fin, StreamId}).

-doc """
The server's connection ids the client knows, by sequence number (RFC 9000
§5.1.1): the handshake SCID as 0 and every id a NEW_CONNECTION_ID carried.
""".
-spec server_cids(pid()) -> #{non_neg_integer() => binary()}.
server_cids(Pid) ->
    call(Pid, server_cids).

-doc """
Address the client's packets from now on to the server connection id `CID`
(RFC 9000 §5.1.2: an endpoint may switch to another of its peer's ids at any
time).
""".
-spec use_server_cid(pid(), binary()) -> ok.
use_server_cid(Pid, CID) ->
    call(Pid, {use_server_cid, CID}).

-doc """
The server's stateless reset tokens the client holds (RFC 9000 §10.3): the
handshake id's, from the server's transport parameters, then those of the
ids NEW_CONNECTION_ID carried, newest first.
""".
-spec reset_tokens(pid()) -> [binary()].
reset_tokens(Pid) ->
    call(Pid, reset_tokens).

-doc "Whether the server answered the first Initial with a Retry (RFC 9000 §8.1.2).".
-spec retried(pid()) -> boolean().
retried(Pid) ->
    call(Pid, retried).

-doc "The max_idle_timeout the server advertised (RFC 9000 §18.2), 0 when absent.".
-spec max_idle_timeout(pid()) -> non_neg_integer().
max_idle_timeout(Pid) ->
    call(Pid, max_idle_timeout).

-doc """
The address validation tokens the server sent with NEW_TOKEN (RFC 9000
§19.7), newest first.
""".
-spec new_tokens(pid()) -> [binary()].
new_tokens(Pid) ->
    call(Pid, new_tokens).

-doc "Retire the server connection id numbered `Seq` (RFC 9000 §19.16).".
-spec retire_connection_id(pid(), non_neg_integer()) -> ok.
retire_connection_id(Pid, Seq) ->
    cast_frame(Pid, {retire_connection_id, Seq}).

-doc """
Give the server a spare client connection id with NEW_CONNECTION_ID (RFC 9000
§5.1.1), so it has a fresh one to address the client with on a new path
(§9.5). The client accepts packets addressed to any of its ids.
""".
-spec new_connection_id(pid()) -> ok.
new_connection_id(Pid) ->
    call(Pid, new_connection_id).

-doc """
Move the client to a new local port, as a NAT rebinding does (RFC 9000 §9):
the old socket closes, and every later packet goes out from, and is read on,
a fresh one. The client answers the server's PATH_CHALLENGE on it.
""".
-spec rebind(pid()) -> ok.
rebind(Pid) ->
    call(Pid, rebind).

-doc "The client's local address, the one the server sees it at.".
-spec sockname(pid()) -> {ok, {inet:ip_address(), inet:port_number()}}.
sockname(Pid) ->
    call(Pid, sockname).

-doc """
What the server's 1-RTT packets are sealed with and addressed to, so that a
test can send some as another server would.
""".
-spec server_keys(pid()) -> {roadrunner_quic_recv:keys(), binary()}.
server_keys(Pid) ->
    call(Pid, server_keys).

-doc """
What the client knows of the connection, for a test that waits in vain: for each
stream the bytes `sent`, how far the server lets it go (`limit`) and the bytes
`received`; the same `sent` and `limit` for all streams together; the sends that
wait, the packets on their way, and those that never reached the server, by its
acknowledgments (`missing`).
""".
-spec status(pid()) -> map().
status(Pid) ->
    call(Pid, status).

cast_frame(Pid, Frame) ->
    Ref = make_ref(),
    Pid ! {frame, self(), Ref, Frame},
    receive
        {Ref, ok} -> ok
    after 5000 ->
        {error, timeout}
    end.

call(Pid, Request) ->
    Ref = make_ref(),
    Pid ! {Request, self(), Ref},
    receive
        {Ref, Result} -> Result
    after 5000 ->
        {error, timeout}
    end.

%% =============================================================================
%% Handshake
%% =============================================================================

-spec init(pid(), reference(), inet:ip_address() | inet:hostname(), inet:port_number(), map()) ->
    ok.
init(Parent, Ref, Host, Port, Opts) ->
    {ok, Socket} = roadrunner_quic_socket:open(0),
    Dcid0 = crypto:strong_rand_bytes(?CID_LEN),
    Scid = crypto:strong_rand_bytes(?CID_LEN),
    Curve = maps:get(group, Opts, x25519),
    {EphPub, EphPriv} = crypto:generate_key(ecdh, Curve),
    StreamWindow = maps:get(stream_window, Opts, 800000),
    ChFramed = roadrunner_quic_test_client:client_hello_framed(
        maps:merge(
            #{
                scheme => ?SIG_SCHEME,
                signature_algorithms => ?SIG_SCHEMES,
                key_shares => [{group_codepoint(Curve), EphPub}],
                client_scid => Scid,
                transport_params => [
                    {initial_max_stream_data_bidi_local, StreamWindow},
                    {initial_max_stream_data_uni, StreamWindow},
                    {initial_max_streams_uni, maps:get(max_streams_uni, Opts, 3)}
                ]
            },
            maps:with([cipher_suites], Opts)
        )
    ),
    %% Send the Initial carrying the ClientHello (padded to 1200), with the
    %% `token` option's address validation token in its Token field.
    ClientInitialKeys = roadrunner_quic_keys:initial_client(Dcid0),
    Initial =
        case Opts of
            #{token := Token} ->
                roadrunner_quic_test_client:seal_initial(
                    0, ClientInitialKeys, [{crypto, 0, ChFramed}], Dcid0, Scid, Token
                );
            #{} ->
                roadrunner_quic_test_client:seal(
                    initial, 0, ClientInitialKeys, [{crypto, 0, ChFramed}], Dcid0, Scid
                )
        end,
    %% `initial_sends` sends it that many times at first: 0 as if the first was
    %% lost, 2 as a duplicate, to test the resend and the server's handling.
    ok = send_initial(Socket, Host, Port, Initial, maps:get(initial_sends, Opts, 1)),
    Conn = #conn{
        socket = Socket,
        host = Host,
        port = Port,
        scid = Scid,
        original_dcid = Dcid0,
        eph_priv = EphPriv,
        ch_framed = ChFramed,
        initial = Initial,
        owner = Parent,
        server_initial_keys = roadrunner_quic_keys:initial_server(Dcid0),
        conn_flow = roadrunner_quic_flow:new(?CONN_MAX_DATA, 786432),
        ack = roadrunner_quic_ack:new(),
        cid_events = maps:get(cid_events, Opts, false),
        max_streams_events = maps:get(max_streams_events, Opts, false),
        ignore_credit = maps:get(ignore_credit, Opts, false),
        acks = maps:get(acks, Opts, true),
        blocked_events = maps:get(blocked_events, Opts, false)
    },
    case handshake(Conn) of
        {ok, Conn1} ->
            %% Switch to active-once so the loop's single receive wakes on
            %% both owner control calls and inbound datagrams; a blocking
            %% socket recv would starve owner calls while the peer is idle.
            ok = roadrunner_quic_socket:activate(Socket),
            Parent ! {Ref, connected},
            connected_loop(handshake_cids(Conn1));
        {error, Reason} ->
            _ = roadrunner_quic_socket:close(Socket),
            Parent ! {Ref, {error, Reason}},
            ok
    end.

%% The NamedGroup codepoint of a `crypto` curve (RFC 8446 §4.2.7).
-spec group_codepoint(x25519 | secp256r1) -> non_neg_integer().
group_codepoint(x25519) -> 16#001D;
group_codepoint(secp256r1) -> 16#0017.

%% Read one datagram, buffer it, and drive the handshake as far as the
%% buffered datagrams allow, until connected or a timeout.
-spec handshake(#conn{}) -> {ok, #conn{}} | {error, term()}.
handshake(#conn{server_scid = undefined, initial_resends = Left} = Conn) when Left > 0 ->
    case roadrunner_quic_socket:recv(Conn#conn.socket, ?INITIAL_RESEND_TIMEOUT) of
        {ok, _Peer, Datagram} ->
            received(Conn, Datagram);
        {error, timeout} ->
            ok = send_initial(
                Conn#conn.socket, Conn#conn.host, Conn#conn.port, Conn#conn.initial, 1
            ),
            handshake(Conn#conn{initial_resends = Left - 1})
    end;
handshake(Conn) ->
    case roadrunner_quic_socket:recv(Conn#conn.socket, ?RECV_TIMEOUT) of
        {ok, _Peer, Datagram} -> received(Conn, Datagram);
        {error, timeout} -> {error, handshake_timeout}
    end.

%% A Retry (RFC 9000 §17.2.5.2) is taken once, before any other packet from
%% the server, and only with a valid integrity tag; the client then sends its
%% ClientHello again with the token, to the id the Retry came from, whose
%% Initial keys it now uses (RFC 9001 §5.2).
-spec received(#conn{}, binary()) -> {ok, #conn{}} | {error, term()}.
received(#conn{retry_scid = RetryScid} = Conn, <<2#1111:4, _:4, _/binary>>) when
    is_binary(RetryScid)
->
    handshake(Conn);
received(#conn{server_scid = undefined} = Conn, <<2#1111:4, _:4, _/binary>> = Datagram) ->
    #conn{original_dcid = Dcid, scid = Scid, socket = Socket, host = Host, port = Port} = Conn,
    RetryLen = byte_size(Datagram) - 16,
    <<Retry:RetryLen/binary, Tag:16/binary>> = Datagram,
    Tag = roadrunner_quic_packet:retry_tag(Dcid, Retry),
    {ok, 1, Scid, RetryScid} = roadrunner_quic_packet:long_header_info(Retry),
    HeaderLen = 7 + byte_size(Scid) + byte_size(RetryScid),
    <<_:HeaderLen/binary, Token/binary>> = Retry,
    Initial = roadrunner_quic_test_client:seal_initial(
        1,
        roadrunner_quic_keys:initial_client(RetryScid),
        [{crypto, 0, Conn#conn.ch_framed}],
        RetryScid,
        Scid,
        Token
    ),
    ok = send_initial(Socket, Host, Port, Initial, 1),
    handshake(Conn#conn{
        retry_scid = RetryScid,
        initial = Initial,
        server_initial_keys = roadrunner_quic_keys:initial_server(RetryScid)
    });
received(Conn, Datagram) ->
    Buffered = Conn#conn{datagrams = Conn#conn.datagrams ++ [Datagram]},
    case advance(learn_server_scid(Buffered)) of
        {connected, Conn1} -> {ok, Conn1};
        {continue, Conn1} -> handshake(Conn1);
        {error, Reason} -> {error, Reason}
    end.

-spec send_initial(
    roadrunner_quic_socket:socket(),
    inet:ip_address() | inet:hostname(),
    inet:port_number(),
    binary(),
    non_neg_integer()
) -> ok.
send_initial(_Socket, _Host, _Port, _Initial, 0) ->
    ok;
send_initial(Socket, Host, Port, Initial, Copies) ->
    ok = roadrunner_quic_socket:send(Socket, Host, Port, Initial),
    send_initial(Socket, Host, Port, Initial, Copies - 1).

%% The server addresses its reply to the client's source CID and carries its
%% own SCID in its first long header; capture it for the client's later
%% Handshake and 1-RTT destination CID.
-spec learn_server_scid(#conn{}) -> #conn{}.
learn_server_scid(#conn{server_scid = undefined, datagrams = [First | _]} = Conn) ->
    case roadrunner_quic_packet:long_header_info(First) of
        {ok, _Version, _DCID, ServerScid} -> Conn#conn{server_scid = ServerScid};
        _ -> Conn
    end;
learn_server_scid(Conn) ->
    Conn.

-spec advance(#conn{}) -> {continue | connected, #conn{}} | {error, term()}.
advance(#conn{finished_sent = false, hs_keys = undefined} = Conn) ->
    %% Need the ServerHello to derive the handshake keys.
    case server_hello(Conn) of
        incomplete ->
            {continue, Conn};
        {ok, ServerHelloFramed} ->
            HsKeys = roadrunner_quic_test_handshake:handshake_keys(
                #{eph_priv => Conn#conn.eph_priv, client_hello_framed => Conn#conn.ch_framed},
                ServerHelloFramed
            ),
            %% A Handshake-level packet from the client validates its address and
            %% lifts the server's 3x anti-amplification limit (RFC 9000 §8.1), so
            %% the server flushes the rest of its flight. Send a PING now, before
            %% the whole flight is in hand: a larger flight (e.g. a cert chain)
            %% exceeds the 3x budget, and the server stalls without it.
            #{client := ClientHsKeys} = HsKeys,
            Conn1 = send_handshake_ping(Conn#conn{hs_keys = HsKeys}, ClientHsKeys),
            advance(Conn1)
    end;
advance(#conn{finished_sent = false} = Conn) ->
    %% Have the handshake keys; try to complete the server flight.
    case server_flight(Conn) of
        incomplete -> {continue, Conn};
        {ok, ServerHelloFramed, HandshakeBytes} -> complete(Conn, ServerHelloFramed, HandshakeBytes)
    end;
advance(#conn{finished_sent = true} = Conn) ->
    %% Finished sent; the server's HANDSHAKE_DONE confirms the handshake.
    case handshake_done_received(Conn) of
        true -> {connected, Conn};
        false -> {continue, Conn}
    end.

%% The contiguous Initial CRYPTO bytes, once they hold a complete ServerHello.
-spec server_hello(#conn{}) -> {ok, binary()} | incomplete.
server_hello(#conn{datagrams = Datagrams, server_initial_keys = Keys}) ->
    Bytes = roadrunner_quic_test_client:crypto_bytes(
        Datagrams, initial, #{initial => Keys}, ?CID_LEN
    ),
    case deframe_complete(Bytes) of
        {complete, [{2, _} | _]} -> {ok, Bytes};
        _ -> incomplete
    end.

%% The Initial ServerHello and the Handshake-level flight, once both reassemble
%% completely (the flight ends with the server Finished).
-spec server_flight(#conn{}) -> {ok, binary(), binary()} | incomplete.
server_flight(#conn{datagrams = Datagrams, server_initial_keys = SIK, hs_keys = #{server := SHK}}) ->
    ShBytes = roadrunner_quic_test_client:crypto_bytes(
        Datagrams, initial, #{initial => SIK}, ?CID_LEN
    ),
    HsBytes = roadrunner_quic_test_client:crypto_bytes(
        Datagrams, handshake, #{handshake => SHK}, ?CID_LEN
    ),
    case {deframe_complete(ShBytes), deframe_complete(HsBytes)} of
        {{complete, [{2, _} | _]}, {complete, Messages}} ->
            case lists:keymember(?FINISHED, 1, Messages) of
                true -> {ok, ShBytes, HsBytes};
                false -> incomplete
            end;
        _ ->
            incomplete
    end.

%% Drive the handshake to its end: verify the flight, send the client
%% Finished, and arm the application keys for HANDSHAKE_DONE.
-spec complete(#conn{}, binary(), binary()) -> {continue, #conn{}} | {error, term()}.
complete(Conn, ServerHelloFramed, HandshakeBytes) ->
    Config = #{
        eph_priv => Conn#conn.eph_priv,
        client_hello_framed => Conn#conn.ch_framed,
        server_pubkey => server_public_key(HandshakeBytes)
    },
    Flight = #{initial => ServerHelloFramed, handshake => HandshakeBytes},
    case roadrunner_quic_test_handshake:process_server_flight(Config, Flight) of
        {ok, #{
            installs := Installs,
            client_finished := ClientFinished,
            peer_transport_params := ServerParams
        }} ->
            %% RFC 9000 §7.3: the ids the server's parameters name must be the
            %% ones used, a Retry's among them only if there was one.
            [_] = [
                Id
             || Id <- transport_param(16#00, ServerParams), Id =:= Conn#conn.original_dcid
            ],
            RetryIds = [Id || Id <- [Conn#conn.retry_scid], Id =/= undefined],
            RetryIds = transport_param(16#10, ServerParams),
            Conn1 = send_client_finished(
                Conn, keys_for(handshake, client, Installs), ClientFinished
            ),
            {continue, Conn1#conn{
                finished_sent = true,
                reset_tokens = transport_param(16#02, ServerParams),
                max_idle_timeout = varint_param(16#01, ServerParams),
                %% The server's limits on what the client sends (RFC 9000
                %% §18.2): initial_max_data (0x04), and per stream type the
                %% server's initial_max_stream_data_bidi_remote (0x06) for
                %% the client's bidirectional streams, _bidi_local (0x05)
                %% for its own and _uni (0x07) for the client's
                %% unidirectional ones.
                max_data = varint_param(16#04, ServerParams),
                initial_stream_data = #{
                    0 => varint_param(16#06, ServerParams),
                    1 => varint_param(16#05, ServerParams),
                    2 => varint_param(16#07, ServerParams)
                },
                app_server_keys = keys_for(application, server, Installs),
                app_client_keys = keys_for(application, client, Installs)
            }};
        {error, Reason} ->
            {error, Reason}
    end.

%% The value of transport parameter `Id` (RFC 9000 §18) among the server's,
%% as a list of zero or one value: 0x02 is stateless_reset_token.
-spec transport_param(non_neg_integer(), binary()) -> [binary()].
transport_param(_Id, <<>>) ->
    [];
transport_param(Id, Params) ->
    {ok, ParamId, AfterId} = roadrunner_quic_varint:decode(Params),
    {ok, Len, AfterLen} = roadrunner_quic_varint:decode(AfterId),
    <<Value:Len/binary, Rest/binary>> = AfterLen,
    case ParamId of
        Id -> [Value];
        _ -> transport_param(Id, Rest)
    end.

%% The value of the varint transport parameter `Id` among the server's, 0 when
%% absent (RFC 9000 §18.2: no idle timeout, no flow-control credit).
-spec varint_param(non_neg_integer(), binary()) -> non_neg_integer().
varint_param(Id, Params) ->
    case transport_param(Id, Params) of
        [] ->
            0;
        [Value] ->
            {ok, Int, <<>>} = roadrunner_quic_varint:decode(Value),
            Int
    end.

%% Send a bare Handshake-level PING to validate the client's address, lifting
%% the server's 3x anti-amplification limit (RFC 9000 §8.1) so it flushes the
%% rest of its flight.
-spec send_handshake_ping(#conn{}, roadrunner_quic_keys:keys()) -> #conn{}.
send_handshake_ping(Conn, ClientHsKeys) ->
    send_handshake(Conn, ClientHsKeys, [ping]).

%% Send the client Finished as a Handshake-level CRYPTO frame, addressed to
%% the server's SCID.
-spec send_client_finished(#conn{}, roadrunner_quic_keys:keys(), iolist()) -> #conn{}.
send_client_finished(Conn, ClientHsKeys, ClientFinished) ->
    send_handshake(Conn, ClientHsKeys, [{crypto, 0, iolist_to_binary(ClientFinished)}]).

%% Send a Handshake-level datagram carrying `Frames`, addressed to the server's
%% SCID, taking the next handshake packet number so each packet is distinct.
-spec send_handshake(#conn{}, roadrunner_quic_keys:keys(), [roadrunner_quic_frame:frame()]) ->
    #conn{}.
send_handshake(
    #conn{
        socket = Socket,
        host = Host,
        port = Port,
        scid = Scid,
        server_scid = ServerScid,
        hs_pn = Pn
    } = Conn,
    ClientHsKeys,
    Frames
) ->
    {Datagram, _Sent} = roadrunner_quic_send:datagram(
        #{handshake => #quic_entry{frames = Frames, keys = ClientHsKeys, pn = Pn}}, ServerScid, Scid
    ),
    ok = roadrunner_quic_socket:send(Socket, Host, Port, Datagram),
    Conn#conn{hs_pn = Pn + 1}.

%% The server's connection ids once connected: its handshake SCID (sequence
%% number 0) and the spare ids its 1-RTT packets of the handshake flight
%% carried in NEW_CONNECTION_ID frames, which ride with HANDSHAKE_DONE.
-spec handshake_cids(#conn{}) -> #conn{}.
handshake_cids(
    #conn{datagrams = Datagrams, app_server_keys = AppKeys, scid = Scid, server_scid = ServerScid} =
        Conn
) ->
    Frames = roadrunner_quic_test_client:frames(
        Datagrams, application, #{application => AppKeys}, byte_size(Scid)
    ),
    lists:foldl(
        fun handle_app_frame/2,
        Conn#conn{server_cids = #{0 => ServerScid}},
        [F || F <- Frames, element(1, F) =:= new_connection_id orelse element(1, F) =:= new_token]
    ).

%% Whether the server's 1-RTT packets carry HANDSHAKE_DONE (RFC 9001 §4.1.2).
%% Short-header packets are addressed to the client's source CID.
-spec handshake_done_received(#conn{}) -> boolean().
handshake_done_received(#conn{datagrams = Datagrams, app_server_keys = AppKeys, scid = Scid}) ->
    Frames = roadrunner_quic_test_client:frames(
        Datagrams, application, #{application => AppKeys}, byte_size(Scid)
    ),
    lists:member(handshake_done, Frames).

%% The server's public key, from the leaf certificate in the flight, to verify
%% CertificateVerify. An EC key (ECDSA P-256) carries its curve in the algorithm
%% parameters, so it is paired with them into the `{ECPoint, Params}` form.
-spec server_public_key(binary()) -> public_key:public_key().
server_public_key(HandshakeBytes) ->
    {complete, Messages} = deframe_complete(HandshakeBytes),
    {?CERTIFICATE, CertBody} = lists:keyfind(?CERTIFICATE, 1, Messages),
    [LeafDer | _] = roadrunner_quic_test_client:parse_certificate(CertBody),
    OtpCert = public_key:pkix_decode_cert(LeafDer, otp),
    Tbs = OtpCert#'OTPCertificate'.tbsCertificate,
    #'OTPSubjectPublicKeyInfo'{
        algorithm = #'PublicKeyAlgorithm'{parameters = Params},
        subjectPublicKey = Key
    } = Tbs#'OTPTBSCertificate'.subjectPublicKeyInfo,
    public_key_term(Key, Params).

-spec public_key_term(term(), term()) -> public_key:public_key().
public_key_term(#'ECPoint'{} = Point, Params) -> {Point, Params};
public_key_term(Key, _Params) -> Key.

%% =============================================================================
%% Connected
%% =============================================================================

%% The 1-RTT loop: serve the owner's stream control calls and process the
%% server's 1-RTT datagrams, delivering received stream data to the owner.
%% The socket is active-once, so both owner calls and inbound datagrams
%% arrive as mailbox messages and a single receive handles both without a
%% blocking socket read that would delay owner calls while the peer is idle.
-spec connected_loop(#conn{}) -> ok.
connected_loop(#conn{socket = Socket, unacked = Unacked} = Conn) ->
    %% Wait indefinitely with nothing to acknowledge; with a lone unacked packet,
    %% flush it after ?MAX_ACK_DELAY (RFC 9000 §13.2.1) if no second arrives.
    AckDeadline =
        case Unacked of
            0 -> infinity;
            _ -> ?MAX_ACK_DELAY
        end,
    receive
        {open_bidi, From, Ref} ->
            Id = Conn#conn.next_bidi,
            From ! {Ref, Id},
            connected_loop(Conn#conn{next_bidi = Id + 4});
        {open_uni, From, Ref} ->
            Id = Conn#conn.next_uni,
            From ! {Ref, Id},
            connected_loop(Conn#conn{next_uni = Id + 4});
        {server_cids, From, Ref} ->
            From ! {Ref, Conn#conn.server_cids},
            connected_loop(Conn);
        {reset_tokens, From, Ref} ->
            From ! {Ref, Conn#conn.reset_tokens},
            connected_loop(Conn);
        {retried, From, Ref} ->
            From ! {Ref, Conn#conn.retry_scid =/= undefined},
            connected_loop(Conn);
        {max_idle_timeout, From, Ref} ->
            From ! {Ref, Conn#conn.max_idle_timeout},
            connected_loop(Conn);
        {new_tokens, From, Ref} ->
            From ! {Ref, Conn#conn.new_tokens},
            connected_loop(Conn);
        {{use_server_cid, CID}, From, Ref} ->
            From ! {Ref, ok},
            connected_loop(Conn#conn{server_scid = CID});
        {new_connection_id, From, Ref} ->
            Seq = Conn#conn.next_cid_seq,
            New =
                {new_connection_id, Seq, 0, crypto:strong_rand_bytes(?CID_LEN),
                    crypto:strong_rand_bytes(16)},
            Conn1 = send_wire_frame(Conn, New),
            From ! {Ref, ok},
            connected_loop(Conn1#conn{next_cid_seq = Seq + 1});
        {rebind, From, Ref} ->
            {ok, NewSocket} = roadrunner_quic_socket:open(0),
            ok = roadrunner_quic_socket:activate(NewSocket),
            ok = roadrunner_quic_socket:close(Socket),
            From ! {Ref, ok},
            connected_loop(Conn#conn{socket = NewSocket});
        {sockname, From, Ref} ->
            From ! {Ref, roadrunner_quic_socket:sockname(Socket)},
            connected_loop(Conn);
        {server_keys, From, Ref} ->
            From ! {Ref, {Conn#conn.app_server_keys, Conn#conn.scid}},
            connected_loop(Conn);
        {status, From, Ref} ->
            From ! {Ref, status_of(Conn)},
            connected_loop(Conn);
        {{drop_fin, StreamId}, From, Ref} ->
            From ! {Ref, ok},
            connected_loop(Conn#conn{drop_fin = StreamId});
        {send, From, Ref, StreamId, Data, Fin} ->
            Send = {StreamId, iolist_to_binary(Data), Fin, From, Ref},
            Conn1 = fail_sends_if_closed(
                send_queued(Conn#conn{sends = queue:in(Send, Conn#conn.sends)})
            ),
            ok = blocked_event(Conn1, StreamId, Ref),
            connected_loop(Conn1);
        {frame, From, Ref, Frame} ->
            Conn1 = send_frame(Conn, Frame),
            From ! {Ref, ok},
            connected_loop(Conn1);
        {frames, From, Ref, Frames} ->
            Conn1 = send_packet(lists:foldl(fun written_stream_frame/2, Conn, Frames), Frames, 0),
            From ! {Ref, ok},
            connected_loop(Conn1);
        stop ->
            %% RFC 9000 §10.2: send an application CONNECTION_CLOSE so the
            %% server tears the connection down promptly (its owner loop
            %% observes the close) instead of waiting out the idle timeout.
            _ = close_sends(Conn),
            _ = send_wire_frame(Conn, {connection_close, application, 0, 0, <<>>}),
            _ = roadrunner_quic_socket:close(Socket),
            ok;
        Message ->
            case roadrunner_quic_socket:from_message(Socket, Message) of
                {ok, _Peer, Datagram} ->
                    %% Re-arm before processing so the next datagram is already
                    %% queued while we work (1-RTT packets keep arriving).
                    ok = roadrunner_quic_socket:activate(Socket),
                    case carries_dropped_fin(Conn, Datagram) of
                        true -> connected_loop(Conn#conn{drop_fin = undefined});
                        false -> connected_loop(handle_app_datagram(Conn, Datagram))
                    end;
                ignore ->
                    connected_loop(Conn)
            end
    after AckDeadline ->
        connected_loop(flush_ack(Conn))
    end.

%% Send the waiting stream data, oldest first, as far as the server's credit
%% allows (RFC 9000 §4.1), answering each send once all its data is out. A
%% send that runs out of credit keeps the rest of its data and the later
%% sends on its stream wait behind it, so a stream's data goes out in order,
%% while the other streams go on with the credit they have.
-spec send_queued(#conn{}) -> #conn{}.
send_queued(#conn{sends = Sends} = Conn) ->
    {Kept, Conn1} = send_queued(queue:to_list(Sends), #{}, Conn),
    Conn1#conn{sends = queue:from_list(Kept)}.

-spec send_queued([pending_send()], #{non_neg_integer() => []}, #conn{}) ->
    {[pending_send()], #conn{}}.
send_queued([], _Stalled, Conn) ->
    {[], Conn};
send_queued([{StreamId, _Bin, _Fin, _From, _Ref} = Send | Rest], Stalled, Conn) when
    is_map_key(StreamId, Stalled)
->
    {Kept, Conn1} = send_queued(Rest, Stalled, Conn),
    {[Send | Kept], Conn1};
send_queued([{StreamId, Bin, Fin, From, Ref} | Rest], Stalled, Conn) ->
    Size = byte_size(Bin),
    case sendable(Conn, StreamId, Size) of
        Size ->
            Conn1 = send_stream_bin(Conn, StreamId, Bin, Fin),
            _ = From ! {Ref, ok},
            send_queued(Rest, Stalled, Conn1);
        Credit ->
            <<Now:Credit/binary, Later/binary>> = Bin,
            {Kept, Conn1} = send_queued(
                Rest, Stalled#{StreamId => []}, send_part(Conn, StreamId, Now)
            ),
            {[{StreamId, Later, Fin, From, Ref} | Kept], Conn1}
    end.

%% The part of a waiting send its credit lets out now, if any.
-spec send_part(#conn{}, non_neg_integer(), binary()) -> #conn{}.
send_part(Conn, _StreamId, <<>>) ->
    Conn;
send_part(Conn, StreamId, Part) ->
    send_stream_bin(Conn, StreamId, Part, false).

%% How many of the next `Size` bytes of `StreamId` the client may send now:
%% those within both the stream's and the connection's credit that may join what
%% is on its way, or all of them with `ignore_credit`.
-spec sendable(#conn{}, non_neg_integer(), non_neg_integer()) -> non_neg_integer().
sendable(#conn{ignore_credit = true}, _StreamId, Size) ->
    Size;
sendable(
    #conn{max_data = MaxData, data_sent = DataSent, send_offsets = Offsets} = Conn,
    StreamId,
    Size
) ->
    StreamCredit = stream_limit(StreamId, Conn) - maps:get(StreamId, Offsets, 0),
    max(0, lists:min([Size, MaxData - DataSent, StreamCredit, in_flight_room(Conn)])).

%% How many bytes may join what is on its way. With `blocked_events` there is no
%% limit, as the owner then wants to hear of a lack of credit and of nothing else.
-spec in_flight_room(#conn{}) -> integer() | infinity.
in_flight_room(#conn{blocked_events = true}) ->
    infinity;
in_flight_room(#conn{in_flight = InFlight}) ->
    (?MAX_IN_FLIGHT - queue:len(InFlight)) * ?MAX_STREAM_CHUNK.

%% The server's limit on the data the client may send on `StreamId`: the one
%% its last MAX_STREAM_DATA for it set, else the initial one for the stream's
%% type.
-spec stream_limit(non_neg_integer(), #conn{}) -> non_neg_integer().
stream_limit(StreamId, #conn{max_stream_data = Limits, initial_stream_data = Initial}) ->
    case Limits of
        #{StreamId := Limit} -> Limit;
        #{} -> maps:get(StreamId rem 4, Initial, 0)
    end.

%% Tell the owner, with `blocked_events`, when the send just made on
%% `StreamId` (the one `Ref` answers) has to wait for credit.
-spec blocked_event(#conn{}, non_neg_integer(), reference()) -> ok.
blocked_event(#conn{blocked_events = true, sends = Sends, owner = Owner}, StreamId, Ref) ->
    case queue:any(fun({_Sid, _Bin, _Fin, _From, R}) -> R =:= Ref end, Sends) of
        true ->
            _ = Owner ! {quic_test_blocked, self(), StreamId},
            ok;
        false ->
            ok
    end;
blocked_event(_Conn, _StreamId, _Ref) ->
    ok.

%% A reset stream carries no more data (RFC 9000 §3.1), and one the server
%% stopped reading should carry no more either (§3.5): drop what the sends
%% on `StreamId` still wait to send, answering them. A later send is not
%% stopped.
-spec drop_sends(non_neg_integer(), #conn{}) -> #conn{}.
drop_sends(StreamId, #conn{sends = Sends} = Conn) ->
    {Dropped, Kept} = lists:partition(
        fun({Sid, _Bin, _Fin, _From, _Ref}) -> Sid =:= StreamId end, queue:to_list(Sends)
    ),
    _ = [From ! {Ref, ok} || {_Sid, _Bin, _Fin, From, Ref} <- Dropped],
    Conn#conn{sends = queue:from_list(Kept)}.

%% A send made after the server closed the connection and left waiting for
%% credit fails at once: none comes after a close (RFC 9000 §10.2).
-spec fail_sends_if_closed(#conn{}) -> #conn{}.
fail_sends_if_closed(#conn{server_closed = true} = Conn) ->
    close_sends(Conn);
fail_sends_if_closed(Conn) ->
    Conn.

%% The connection is closed: every send still waiting fails.
-spec close_sends(#conn{}) -> #conn{}.
close_sends(#conn{sends = Sends} = Conn) ->
    _ = [From ! {Ref, {error, closed}} || {_Sid, _Bin, _Fin, From, Ref} <- queue:to_list(Sends)],
    Conn#conn{sends = queue:new()}.

%% A STREAM frame written as is (`send_frames/2`) moves its stream's send
%% offset past its data, and its new bytes count against the connection's
%% credit.
-spec written_stream_frame(roadrunner_quic_frame:frame(), #conn{}) -> #conn{}.
written_stream_frame(
    {stream, StreamId, Offset, Data, _Fin},
    #conn{send_offsets = Offsets, data_sent = DataSent} = Conn
) ->
    Sent = maps:get(StreamId, Offsets, 0),
    End = max(Sent, Offset + byte_size(Data)),
    Conn#conn{send_offsets = Offsets#{StreamId => End}, data_sent = DataSent + End - Sent};
written_stream_frame(_Frame, Conn) ->
    Conn.

%% Send stream data, splitting it across 1-RTT packets so each datagram stays
%% within the MTU; the FIN rides the last chunk.
-spec send_stream_bin(#conn{}, non_neg_integer(), binary(), boolean()) -> #conn{}.
send_stream_bin(Conn, StreamId, Bin, Fin) when byte_size(Bin) =< ?MAX_STREAM_CHUNK ->
    send_stream_packet(Conn, StreamId, Bin, Fin);
send_stream_bin(Conn, StreamId, Bin, Fin) ->
    <<Chunk:(?MAX_STREAM_CHUNK)/binary, Rest/binary>> = Bin,
    send_stream_bin(send_stream_packet(Conn, StreamId, Chunk, false), StreamId, Rest, Fin).

%% One STREAM frame on a 1-RTT (short-header) packet addressed to the server's
%% CID, tracking the per-stream offset, the stream bytes sent and the 1-RTT
%% packet number.
-spec send_stream_packet(#conn{}, non_neg_integer(), binary(), boolean()) -> #conn{}.
send_stream_packet(
    #conn{
        socket = Socket,
        host = Host,
        port = Port,
        scid = Scid,
        server_scid = ServerScid,
        app_client_keys = Keys,
        send_pn = Pn,
        send_offsets = Offsets,
        data_sent = DataSent,
        in_flight = InFlight
    } = Conn,
    StreamId,
    Chunk,
    Fin
) ->
    Offset = maps:get(StreamId, Offsets, 0),
    Frame = {stream, StreamId, Offset, Chunk, Fin},
    {Datagram, _Sent} = roadrunner_quic_send:datagram(
        #{application => #quic_entry{frames = [Frame], keys = Keys, pn = Pn}}, ServerScid, Scid
    ),
    _ = roadrunner_quic_socket:send(Socket, Host, Port, Datagram),
    Conn#conn{
        send_pn = Pn + 1,
        send_offsets = Offsets#{StreamId => Offset + byte_size(Chunk)},
        data_sent = DataSent + byte_size(Chunk),
        in_flight = queue:in(Pn, InFlight)
    }.

%% Send a single non-STREAM frame (RESET_STREAM, STOP_SENDING) on a 1-RTT
%% packet. A RESET_STREAM marker (no final size) is resolved here against the
%% bytes already sent on the stream, since a final size below the largest sent
%% offset is a FINAL_SIZE_ERROR (RFC 9000 §4.5); the data still waiting for
%% credit on the stream is never sent.
-spec send_frame(
    #conn{}, {reset_stream, non_neg_integer(), non_neg_integer()} | roadrunner_quic_frame:frame()
) -> #conn{}.
send_frame(#conn{send_offsets = Offsets} = Conn, {reset_stream, StreamId, ErrorCode}) ->
    FinalSize = maps:get(StreamId, Offsets, 0),
    send_wire_frame(drop_sends(StreamId, Conn), {reset_stream, StreamId, ErrorCode, FinalSize});
send_frame(Conn, Frame) ->
    send_wire_frame(Conn, Frame).

-spec send_wire_frame(#conn{}, roadrunner_quic_frame:frame()) -> #conn{}.
send_wire_frame(Conn, Frame) ->
    send_packet(Conn, [Frame], 0).

%% Send one 1-RTT packet of `Frames`, expanded to `PadTo` bytes (none at 0),
%% addressed to the server's CID, taking the next 1-RTT packet number.
-spec send_packet(#conn{}, [roadrunner_quic_frame:frame()], non_neg_integer()) -> #conn{}.
send_packet(
    #conn{
        socket = Socket,
        host = Host,
        port = Port,
        scid = Scid,
        server_scid = ServerScid,
        app_client_keys = Keys,
        send_pn = Pn
    } = Conn,
    Frames,
    PadTo
) ->
    {Datagram, _Sent} = roadrunner_quic_send:datagram(
        #{application => #quic_entry{frames = Frames, keys = Keys, pn = Pn, pad_to = PadTo}},
        ServerScid,
        Scid
    ),
    _ = roadrunner_quic_socket:send(Socket, Host, Port, Datagram),
    Conn#conn{send_pn = Pn + 1}.

%% Decrypt a 1-RTT datagram and route its STREAM frames through per-stream
%% reassembly, delivering deliverable bytes to the owner; the credit its
%% MAX_DATA and MAX_STREAM_DATA grant goes to the sends waiting for it.
-spec handle_app_datagram(#conn{}, binary()) -> #conn{}.
handle_app_datagram(Conn, Datagram) ->
    Outcomes = open_app_datagram(Conn, Datagram),
    ok = maybe_stateless_reset(Outcomes, Datagram, Conn),
    send_queued(maybe_send_ack(lists:foldl(fun handle_app_packet/2, Conn, Outcomes))).

%% A server may send as few bytes of a packet number as its unacknowledged
%% packets need (RFC 9000 §17.1), so the largest number received so far goes
%% along to restore the rest (§A.3). Roadrunner sends the whole number.
-spec open_app_datagram(#conn{}, binary()) -> [roadrunner_quic_recv:outcome()].
open_app_datagram(#conn{app_server_keys = Keys, scid = Scid, ack = Ack}, Datagram) ->
    Largest =
        case roadrunner_quic_ack:largest(Ack) of
            undefined -> #{};
            PN -> #{application => PN}
        end,
    roadrunner_quic_recv:datagram(Datagram, byte_size(Scid), #{application => Keys}, Largest).

%% Whether `Datagram` carries the FIN of the stream `drop_fin/2` named.
-spec carries_dropped_fin(#conn{}, binary()) -> boolean().
carries_dropped_fin(#conn{drop_fin = undefined}, _Datagram) ->
    false;
carries_dropped_fin(#conn{drop_fin = StreamId} = Conn, Datagram) ->
    Outcomes = open_app_datagram(Conn, Datagram),
    lists:any(
        fun
            ({ok, #quic_decoded{frames = Frames}}) ->
                lists:any(
                    fun
                        ({stream, Id, _Offset, _Data, true}) -> Id =:= StreamId;
                        (_Frame) -> false
                    end,
                    Frames
                );
            (_Outcome) ->
                false
        end,
        Outcomes
    ).

%% RFC 9000 §10.3.1: a datagram none of whose packets decrypted, ending in
%% one of the server's stateless reset tokens, is a stateless reset.
-spec maybe_stateless_reset([roadrunner_quic_recv:outcome()], binary(), #conn{}) -> ok.
maybe_stateless_reset(Outcomes, Datagram, #conn{reset_tokens = Tokens, owner = Owner}) when
    byte_size(Datagram) >= 21
->
    Skip = byte_size(Datagram) - 16,
    <<_:Skip/binary, Tail/binary>> = Datagram,
    Decrypted = [O || {ok, _} = O <- Outcomes],
    case Decrypted =:= [] andalso lists:member(Tail, Tokens) of
        true ->
            _ = Owner ! {quic_test_stateless_reset, self()},
            ok;
        false ->
            ok
    end;
maybe_stateless_reset(_Outcomes, _Datagram, _Conn) ->
    ok.

%% Record one decrypted 1-RTT packet against the ack tracker (so its ack-eliciting
%% packets get acknowledged) and fold its frames.
-spec handle_app_packet(roadrunner_quic_recv:outcome(), #conn{}) -> #conn{}.
handle_app_packet({ok, #quic_decoded{level = application, pn = PN, frames = Frames}}, Conn) ->
    Elicit = roadrunner_quic_send:ack_eliciting(Frames),
    Ack = roadrunner_quic_ack:record(PN, Elicit, 0, Conn#conn.ack),
    Unacked = Conn#conn.unacked + ack_eliciting_count(Elicit),
    lists:foldl(fun handle_app_frame/2, Conn#conn{ack = Ack, unacked = Unacked}, Frames);
handle_app_packet(_Outcome, Conn) ->
    Conn.

-spec ack_eliciting_count(boolean()) -> 0 | 1.
ack_eliciting_count(true) -> 1;
ack_eliciting_count(false) -> 0.

%% Acknowledge the server's 1-RTT packets once a second ack-eliciting one has
%% arrived (RFC 9000 §13.2.1); a lone one is flushed later by the loop's
%% ?MAX_ACK_DELAY timeout. The ACK is not itself ack-eliciting, so the server
%% never acknowledges it back.
-spec maybe_send_ack(#conn{}) -> #conn{}.
maybe_send_ack(#conn{unacked = Unacked} = Conn) when Unacked >= 2 ->
    flush_ack(Conn);
maybe_send_ack(Conn) ->
    Conn.

%% Send one ACK frame covering everything received so far, or nothing if there is
%% no ack-eliciting packet outstanding.
-spec flush_ack(#conn{}) -> #conn{}.
flush_ack(#conn{acks = false} = Conn) ->
    Conn#conn{unacked = 0};
flush_ack(#conn{ack = Ack} = Conn) ->
    case roadrunner_quic_ack:needs_ack(Ack) of
        false ->
            Conn#conn{unacked = 0};
        true ->
            {Largest, FirstRange, Ranges} = roadrunner_quic_ack:to_ack(Ack),
            Conn1 = send_wire_frame(Conn, {ack, Largest, 0, FirstRange, Ranges, undefined}),
            Conn1#conn{ack = roadrunner_quic_ack:mark_ack_sent(Ack), unacked = 0}
    end.

-spec handle_app_frame(roadrunner_quic_frame:frame(), #conn{}) -> #conn{}.
handle_app_frame({stream, StreamId, Offset, Data, Fin}, Conn) ->
    deliver_stream(grant_conn_credit(byte_size(Data), Conn), StreamId, Offset, Data, Fin);
handle_app_frame({reset_stream, StreamId, ErrorCode, _FinalSize}, #conn{owner = Owner} = Conn) ->
    _ = Owner ! {quic_test_stream_reset, self(), StreamId, ErrorCode},
    Conn;
handle_app_frame({stop_sending, StreamId, ErrorCode}, #conn{owner = Owner} = Conn) ->
    _ = Owner ! {quic_test_stop_sending, self(), StreamId, ErrorCode},
    drop_sends(StreamId, Conn);
handle_app_frame({connection_close, _Domain, ErrorCode, _FrameType, _Reason}, Conn) ->
    _ = Conn#conn.owner ! {quic_test_closed, self(), ErrorCode},
    close_sends(Conn#conn{server_closed = true});
%% What the server acknowledges is on its way no more. A packet below the largest one
%% that it leaves out is late or lost, and this client does not send it again.
handle_app_frame({ack, Largest, _Delay, First, Gaps, _Ecn}, Conn) ->
    #conn{in_flight = Sent, missing = Missing} = Conn,
    Acked = acked(Largest, First, Gaps),
    Passed = [Pn || Pn <- queue:to_list(Sent), Pn =< Largest],
    Conn#conn{
        in_flight = queue:filter(fun(Pn) -> Pn > Largest end, Sent),
        missing = [Pn || Pn <- Missing ++ Passed, not is_acked(Pn, Acked)]
    };
%% The server's credit for the client's sends only grows: a MAX_DATA or
%% MAX_STREAM_DATA that would lower a limit is ignored (RFC 9000 §4.1).
handle_app_frame({max_data, Max}, #conn{max_data = MaxData} = Conn) ->
    Conn#conn{max_data = max(MaxData, Max)};
handle_app_frame({max_stream_data, StreamId, Max}, #conn{max_stream_data = Limits} = Conn) ->
    Conn#conn{max_stream_data = Limits#{StreamId => max(stream_limit(StreamId, Conn), Max)}};
handle_app_frame({max_streams, Type, Max}, #conn{max_streams_events = true} = Conn) ->
    _ = Conn#conn.owner ! {quic_test_max_streams, self(), Type, Max},
    Conn;
handle_app_frame({path_challenge, Data}, Conn) ->
    %% RFC 9000 §8.2.2: answer on the path the challenge came on (the
    %% client has one socket) in a datagram expanded to 1200 bytes.
    send_packet(Conn, [{path_response, Data}], 1200);
handle_app_frame(
    {new_connection_id, Seq, _Prior, CID, Token},
    #conn{server_cids = Cids, cid_events = Events, owner = Owner, reset_tokens = Tokens} = Conn
) ->
    _ =
        case Events of
            true -> Owner ! {quic_test_new_cid, self(), Seq, CID};
            false -> ok
        end,
    Conn#conn{server_cids = Cids#{Seq => CID}, reset_tokens = [Token | Tokens]};
handle_app_frame({new_token, Token}, #conn{new_tokens = Tokens} = Conn) ->
    Conn#conn{new_tokens = [Token | Tokens]};
handle_app_frame(_Other, Conn) ->
    Conn.

%% The ranges of an ACK frame, as the first and last packet of each (RFC 9000 §19.3.1).
-spec acked(non_neg_integer(), non_neg_integer(), [{non_neg_integer(), non_neg_integer()}]) ->
    [{non_neg_integer(), non_neg_integer()}].
acked(Last, Length, Gaps) ->
    First = Last - Length,
    case Gaps of
        [] -> [{First, Last}];
        [{Gap, Next} | Rest] -> [{First, Last} | acked(First - Gap - 2, Next, Rest)]
    end.

-spec is_acked(non_neg_integer(), [{non_neg_integer(), non_neg_integer()}]) -> boolean().
is_acked(Pn, Ranges) ->
    lists:any(fun({First, Last}) -> Pn >= First andalso Pn =< Last end, Ranges).

-spec status_of(#conn{}) -> map().
status_of(#conn{send_offsets = Offsets, recv_streams = Streams} = Conn) ->
    #{
        streams =>
            #{
                Id => #{
                    sent => Sent,
                    limit => stream_limit(Id, Conn),
                    received =>
                        case Streams of
                            #{Id := Stream} -> roadrunner_quic_stream:recv_offset(Stream);
                            #{} -> 0
                        end
                }
             || Id := Sent <- Offsets
            },
        sent => Conn#conn.data_sent,
        limit => Conn#conn.max_data,
        sends_waiting => queue:len(Conn#conn.sends),
        in_flight => queue:len(Conn#conn.in_flight),
        missing => Conn#conn.missing
    }.

-spec deliver_stream(#conn{}, non_neg_integer(), non_neg_integer(), binary(), boolean()) -> #conn{}.
deliver_stream(#conn{recv_streams = Streams, owner = Owner} = Conn, StreamId, Offset, Data, Fin) ->
    Stream0 = maps:get(StreamId, Streams, roadrunner_quic_stream:new()),
    case roadrunner_quic_stream:receive_data(Offset, Data, Fin, Stream0) of
        {ok, Deliverable, FinReached, Stream1} ->
            maybe_deliver(Owner, StreamId, Deliverable, FinReached),
            Conn#conn{recv_streams = Streams#{StreamId => Stream1}};
        {error, Reason} ->
            %% Data past the stream's end: not delivered, but told, so a
            %% test can catch a server writing after its FIN.
            _ = Owner ! {quic_test_stream_error, self(), StreamId, Reason},
            Conn
    end.

%% Deliver new contiguous bytes (or a bare FIN) to the owner; a gap that
%% produced nothing new and no FIN is silent.
-spec maybe_deliver(pid(), non_neg_integer(), binary(), boolean()) -> ok.
maybe_deliver(_Owner, _StreamId, <<>>, false) ->
    ok;
maybe_deliver(Owner, StreamId, Deliverable, FinReached) ->
    _ = Owner ! {quic_test_stream, self(), StreamId, Deliverable, FinReached},
    ok.

%% Account received stream bytes against the connection-level receive window and,
%% as it fills, send MAX_DATA so the server's send window is replenished (RFC 9000
%% §4.1). Mirrors the server's own receive-credit granting: without it the server
%% correctly stops after the advertised initial_max_data, so a connection serving
%% more than that many bytes (many responses, or a large download) stalls.
-spec grant_conn_credit(non_neg_integer(), #conn{}) -> #conn{}.
grant_conn_credit(Size, #conn{conn_flow = Flow0} = Conn) ->
    {ok, Received} = roadrunner_quic_flow:on_data_received(Size, Flow0),
    Flow1 = roadrunner_quic_flow:on_data_consumed(Size, Received),
    case roadrunner_quic_flow:refill(Flow1) of
        {grant, NewMax, Flow2} ->
            send_wire_frame(Conn#conn{conn_flow = Flow2}, {max_data, NewMax});
        none ->
            Conn#conn{conn_flow = Flow1}
    end.

%% =============================================================================
%% Internal
%% =============================================================================

%% Deframe as many complete handshake messages as the bytes hold; report
%% whether the buffer ends on a message boundary (`complete`) or needs more.
-spec deframe_complete(binary()) -> {complete | incomplete, [{byte(), binary()}]}.
deframe_complete(Bytes) ->
    deframe_complete(Bytes, []).

deframe_complete(<<>>, Acc) ->
    {complete, lists:reverse(Acc)};
deframe_complete(Bytes, Acc) ->
    case roadrunner_quic_tls_handshake:decode(Bytes) of
        {ok, {Type, Body}, Rest} -> deframe_complete(Rest, [{Type, Body} | Acc]);
        {more, _} -> {incomplete, lists:reverse(Acc)}
    end.

-spec keys_for(
    handshake | application,
    server | client,
    [roadrunner_quic_test_handshake:install()]
) -> roadrunner_quic_keys:keys().
keys_for(Level, Role, Installs) ->
    [{Aead, Secret}] = [{A, S} || {L, R, A, S} <- Installs, L =:= Level, R =:= Role],
    roadrunner_quic_keys:traffic_keys(Aead, Secret).
