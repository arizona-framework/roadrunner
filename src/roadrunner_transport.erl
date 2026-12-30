-module(roadrunner_transport).
-moduledoc false.

%% Tagged-socket transport abstraction over `gen_tcp`, `ssl`, and a
%% `fake` test backend.
%%
%% A socket is `{Module, RawSocket}` so callers don't have to know whether
%% they're talking to plain TCP, TLS, or a test fixture.
%%
%% The `{fake, Pid}` variant is a per-connection test helper: every
%% `send/2`, `recv/3`, `setopts/2`, and `close/1` call dispatches to
%% `Pid` as an Erlang message, letting tests drive a `roadrunner_conn`
%% byte-by-byte without spinning up a listener. See
%% `roadrunner_transport_tests` for the message protocol.
%%
%% ## Active-mode reads
%%
%% `setopts/2` + `messages/1` switch the underlying socket to active
%% mode (`[{active, once}]` / `[{active, N}]`) so the controlling
%% process receives data as `info` events instead of blocking in
%% `recv/3`. This is what lets `erlang:hibernate/3` fire from a
%% `receive ... after` clause — passive recv holds the process inside
%% a NIF indefinitely, so hibernation has no window to run.
%% `roadrunner_conn_loop`'s `recv_active/3` and
%% `roadrunner_ws_session` (gen_statem with `{hibernate_after, _}`)
%% both rely on active mode for this reason. See `messages/1` for the
%% per-transport tag triples.
%%
%% ## TLS defaults
%%
%% `default_tls_opts/0` returns a hardened option list that
%% `roadrunner_listener` merges underneath user-supplied `tls` opts (user
%% values win for any key they specify). The defaults are aligned with
%% the upstream OTP `ssl_hardening.md` guide: TLS 1.2/1.3 only,
%% `honor_cipher_order`, `client_renegotiation` off, AEAD-only
%% ECDHE-or-1.3 cipher list filtered through `ssl:filter_cipher_suites/2`,
%% and the OTP-default signature algorithms / supported groups
%% re-asserted so we don't drift if upstream lowers standards.
%% `max_handshake_size` is lower than `ssl`'s own: a server reads little
%% before a handshake is done, and `ssl` holds what a client sent of a
%% message until all of it is there. OCSP
%% stapling is intentionally absent — `ssl` does not support
%% server-side stapling at the time of writing.

%% The largest part of a file that is read and sent with the response's head
%% (`send_file/5`, `small_part/3`). It is held in memory until the client has
%% taken it.
-define(SMALL_FILE, 16384).

%% The `max_handshake_size` of a TLS listener whose options set none: the most
%% bytes a client may announce for a handshake message that takes several TLS
%% records. A ClientHello has 0.5 to 2 KB, a few more with post-quantum keys
%% and session tickets; one record holds 16 KB. `ssl`'s own default is 256 KB,
%% 128 KB before OTP 29.
-define(MAX_HANDSHAKE_SIZE, 16_384).
%% The same where a client may be asked for its certificate: a chain usually
%% has 2 to 8 KB, one with post-quantum signatures up to about 30 KB. Not
%% more, as an unfinished message costs a multiple of its length: `ssl` puts
%% it together record by record, and each step leaves a copy until the next
%% collection.
-define(MAX_HANDSHAKE_SIZE_WITH_CERTS, 65_536).

%% A client that sent more bytes than this when its handshake fails is closed
%% at once (`await_closed/2`). All that a client sends of a handshake fits,
%% unless its certificates are very long.
-define(MOST_SENT, 16_384).
%% When `await_closed/2` looks again at how much that is.
-define(LOOK_AGAIN_MS, 100).

%% The most one send hands the socket when sends are sliced (`send/2`).
-define(SEND_SLICE, 262144).
%% Linux's `TCP_INFO` (11) at the TCP level (6), as far as `listen_queue/2`
%% reads it.
-define(LISTEN_QUEUE_OPT, {raw, 6, 11, 32}).
%% Linux's `SO_MEMINFO` (55) at the socket level (1): nine 32-bit counts, the
%% last is what the kernel dropped (`listen_drops/2`).
-define(LISTEN_DROPS_OPT, {raw, 1, 55, 36}).
%% Set once a listener puts the emulator's own `send_timeout` on its
%% sockets (`slice_sends/1`).
-define(SLICE_KEY, {?MODULE, slice_sends}).
%% The longest `close_sent/1` waits before it looks again at what the
%% client has left to take. The first looks come sooner, so the wait past
%% the client's last read is never longer than the time it took.
-define(MAX_UNSENT_CHECK_MS, 250).
%% How often `take_arrived/1` reads at most, as many times as a socket that is armed gives.
-define(ARRIVED_READS, 16).

-export([
    listen/2,
    listen_tls/2,
    connect_tls/3,
    accept/1,
    handshake/2,
    handshake/3,
    controlling_process/2,
    give_away/2,
    recv/3,
    catch_up/1,
    send/2,
    send/3,
    slice_sends/1,
    close/1,
    refuse/1,
    close_sent/2,
    await_closed/2,
    tcp_socket/1,
    shutdown/2,
    peername/1,
    sockname/1,
    peercert/1,
    tls_info/1,
    recv_count/1,
    port/1,
    listen_queue/2,
    listen_drops/2,
    sendfile/5,
    send_file/5,
    small_part/3,
    open_at/2,
    filename/1,
    setopts/2,
    arm_once/2,
    messages/1,
    message_socket/1,
    passive_message/1,
    default_tls_opts/0,
    apply_tls_defaults/1,
    build_tls_opts/2,
    negotiated_alpn/1
]).
-export([take_arrived/1]).
-export([sendfile_result/2, emulator_send_timeout/1, ssl_call/1]).

-export_type([socket/0, source/0]).

-type socket() :: net_socket() | {fake, pid()}.

%% A file to send: its name, `{fresh, Name}` for one whose size was looked up
%% just now, or `{cached, Name, Bytes}` with all of the file
%% (`t:roadrunner_handler:sendfile_spec/0`).
-type source() ::
    file:filename_all()
    | {fresh, file:filename_all()}
    | {cached, file:filename_all(), binary()}.

%% A socket on the network, not the test backend.
-type net_socket() :: {gen_tcp, gen_tcp:socket()} | {ssl, ssl:sslsocket()}.

-doc "Open a plain TCP listening socket. Options pass verbatim to gen_tcp:listen/2.".
-spec listen(inet:port_number(), [gen_tcp:listen_option()]) ->
    {ok, socket()} | {error, term()}.
listen(Port, Opts) ->
    case gen_tcp:listen(Port, Opts) of
        {ok, S} -> {ok, {gen_tcp, S}};
        {error, _} = Err -> Err
    end.

-doc """
Open a TLS listening socket. The caller is responsible for ensuring
the `ssl` application is started (typically `application:ensure_all_started(ssl)`).

`Opts` is the list passed to `ssl:listen/2` — `cert`, `key`/`keyfile`,
`cacerts`, etc. Performs the TCP listen + TLS context bind in one call;
each socket `accept/1` hands out then completes its handshake in its
connection process via `handshake/2`.
""".
-spec listen_tls(inet:port_number(), [ssl:tls_server_option() | gen_tcp:listen_option()]) ->
    {ok, socket()} | {error, term()}.
listen_tls(Port, Opts) ->
    ssl_call(fun() -> ssl:listen(Port, Opts) end).

-doc """
Connect to a TLS server, handshake included. `Opts` is the list passed to
`ssl:connect/4`.
""".
-spec connect_tls(inet:hostname() | inet:ip_address(), inet:port_number(), [
    ssl:tls_client_option() | gen_tcp:connect_option()
]) -> {ok, socket()} | {error, term()}.
connect_tls(Host, Port, Opts) ->
    case ssl_call(fun() -> ssl:connect(Host, Port, Opts, infinity) end) of
        {error, {badarg, _Text}} ->
            %% The port, or an option that is none or has a wrong value. Which one
            %% it is stands in a text with the values of all, so here is the call
            %% with the names of the options.
            Names = [option_name(Opt) || Opt <- Opts],
            {error, {badarg, {ssl, connect, [Host, Port, Names]}}};
        Result ->
            Result
    end.

-spec option_name(term()) -> term().
option_name({Name, _Value}) -> roadrunner_redact:term(Name);
option_name(Option) -> roadrunner_redact:term(Option).

-doc """
Accept the next pending connection. For TLS the socket comes back
**before** its handshake: the acceptor hands it to the connection
process, which completes it with `handshake/2`. That keeps the
acceptor pool free of handshake time — a slow or silent peer costs
only its own connection process instead of parking an acceptor, and
the number of handshakes in flight is bounded by `max_clients`
rather than by `num_acceptors`.

Errors here are about the LISTEN socket: `closed` means the listener
is going away, as does `einval` once the socket is closed (Erlang's
`socket` backend says that to a call made after the close). Anything
else is a transient accept failure the acceptor reports and retries.
""".
-spec accept(socket()) -> {ok, socket()} | {error, term()}.
accept({gen_tcp, LSock}) ->
    case gen_tcp:accept(LSock) of
        {ok, S} -> {ok, {gen_tcp, S}};
        {error, _} = Err -> Err
    end;
accept({ssl, LSock}) ->
    ssl_call(fun() -> accept_tls(LSock) end).

-spec accept_tls(ssl:sslsocket()) -> {ok, ssl:sslsocket()} | {error, term()}.
accept_tls(LSock) ->
    try
        ssl:transport_accept(LSock)
    catch
        %% `ssl` asks a process of its own for the listen socket's options
        %% once it has the connection (`get_emulated_opts` in older patch
        %% releases of OTP 27 to 29). That process ends as the socket is
        %% closed, so a client accepted right before finds it gone.
        exit:{_Reason, {gen_server, call, [_Pid, Asked | _]}} when
            Asked =:= accept_options; Asked =:= get_emulated_opts
        ->
            {error, closed}
    end.

-doc """
Complete the TLS handshake on a socket from `accept/1`, bounded by
`HandshakeTimeout` ms. Plain TCP (and the `{fake, _}` test transport)
has no handshake and passes straight through.

A failed handshake is about this one connection — a garbage
ClientHello, a TLS alert, the peer disconnecting mid-handshake (which
`ssl` also reports as `closed`), or the handshake outrunning the bound
(`timeout` — a client that connects and never speaks). It comes back
as `{error, {handshake, Reason}}`. On `timeout` the connection process
is still parked waiting on the client, so it is closed here (measured
instant on this path) rather than left holding the descriptor until
the client deigns to disconnect. On any other failure `ssl` is already
closing the connection, for up to its internal close timeout (5 s) while
the client keeps its side open: the socket is left to it, and
`await_closed/2` waits for the end.
""".
-spec handshake(socket(), timeout()) -> {ok, socket()} | {error, {handshake, term()}}.
handshake({ssl, Pre}, HandshakeTimeout) ->
    case ssl_handshake({ssl, Pre}, fun() -> ssl:handshake(Pre, HandshakeTimeout) end) of
        {ok, _} = Ok ->
            Ok;
        {error, timeout} ->
            ok = close({ssl, Pre}),
            {error, {handshake, timeout}};
        {error, HsReason} ->
            {error, {handshake, HsReason}}
    end;
handshake(Socket, _HandshakeTimeout) ->
    {ok, Socket}.

-doc """
Upgrade a plain TCP socket from `accept/1` to TLS with a server-side
handshake, bounded by `HandshakeTimeout` ms. This is the path a TLS
listener with `proxy_protocol => true` takes: it listens on plain TCP so
the connection process can read the PROXY header off the raw stream
first, then upgrades with the listener's TLS options (`TlsOpts`, as
`build_tls_opts/2` produces them).

Failures come back as `{error, {handshake, Reason}}` like `handshake/2`.
Unlike the pre-accepted form, the TCP socket is closed on every failure
here, `timeout` included, so nothing is left to close.
""".
-spec handshake(socket(), [ssl:tls_server_option()], timeout()) ->
    {ok, socket()} | {error, {handshake, term()}}.
handshake({gen_tcp, S}, TlsOpts, HandshakeTimeout) ->
    Upgrade = fun() -> ssl:handshake(S, TlsOpts, HandshakeTimeout) end,
    case ssl_handshake({gen_tcp, S}, Upgrade) of
        {ok, _} = Ok ->
            Ok;
        {error, HsReason} ->
            ok = close_unless_ssl_does(S, HsReason),
            {error, {handshake, HsReason}}
    end.

%% `ssl` closes the socket once it has begun with the handshake, after an alert
%% only when that is out. An option that it refuses comes before: then the
%% socket is still open and ours.
-spec close_unless_ssl_does(gen_tcp:socket(), term()) -> ok.
close_unless_ssl_does(_S, {tls_alert, _}) -> ok;
close_unless_ssl_does(_S, timeout) -> ok;
close_unless_ssl_does(S, _HsReason) -> close({gen_tcp, S}).

-doc "Hand the controlling process for the underlying socket.".
-spec controlling_process(socket(), pid()) -> ok | {error, term()}.
controlling_process({gen_tcp, S}, Pid) ->
    gen_tcp:controlling_process(S, Pid);
controlling_process({ssl, S}, Pid) ->
    ask_ssl(fun() -> ssl:controlling_process(S, Pid) end);
controlling_process({fake, _Pid}, _NewPid) ->
    ok.

%% `controlling_process/2` for the caller that takes what the socket has sent it out of its
%% mailbox itself. `gen_tcp` does that too, and for it asks how the socket is read, sets it
%% passive and arms it again. Changing the owner of a port is all that is left without it,
%% and `gen_tcp` does it with the same two calls.
-doc false.
-spec give_away(socket(), pid()) -> ok | {error, term()}.
give_away({gen_tcp, S}, Pid) when is_port(S) ->
    try erlang:port_connect(S, Pid) of
        true ->
            true = unlink(S),
            ok
    catch
        error:badarg -> {error, closed}
    end;
give_away(Socket, Pid) ->
    controlling_process(Socket, Pid).

-doc """
Receive bytes from the socket.

For `{fake, Pid}`: sends `{roadrunner_fake_recv, ConnPid, Length, Timeout}`
to `Pid` and blocks waiting for a `{roadrunner_fake_recv_reply, Result}`
message back. The test driver is expected to reply with `{ok, Bytes}`
or `{error, Reason}` to drive the conn byte-by-byte.
""".
-spec recv(socket(), non_neg_integer(), timeout()) ->
    {ok, binary()} | {error, term()}.
recv({gen_tcp, S}, Len, Timeout) ->
    gen_tcp:recv(S, Len, Timeout);
recv({ssl, S}, Len, Timeout) ->
    ask_ssl(fun() -> ssl:recv(S, Len, Timeout) end);
recv({fake, Pid}, Len, Timeout) ->
    Pid ! {roadrunner_fake_recv, self(), Len, Timeout},
    %% Mirror real-transport behavior — honor the caller's timeout
    %% so passive-recv test sinks don't have to track deadlines
    %% themselves. A sink that just stays silent (e.g.,
    %% `silent_sink_loop` for slowloris/timeout coverage) lets the
    %% recv return `{error, timeout}` naturally.
    receive
        {roadrunner_fake_recv_reply, Result} -> Result
    after Timeout ->
        {error, timeout}
    end.

%% A wait for the messages of an armed socket has run out. Over TLS they come from the
%% process that `ssl` runs the connection in, and that one may be as late for its turn as
%% the caller. Once it has answered, all that had come for it by then is in the caller's
%% mailbox.
-doc false.
-spec catch_up(socket()) -> ok.
catch_up({ssl, S}) ->
    _ = ask_ssl(S, fun() -> ssl:getopts(S, [active]) end),
    ok;
catch_up(_Socket) ->
    ok.

%% For a process that is behind: all that the peer has sent by now and that it has not read,
%% be it in its mailbox, with the emulator or with the kernel, and whether the peer has
%% closed. After so many messages a socket gives no more until it is armed again. It is
%% passive from here on. A peer that sends without a pause is read ?ARRIVED_READS times.
-doc false.
-spec take_arrived(socket()) -> {binary(), open | closed}.
take_arrived(Socket) ->
    _ = setopts(Socket, [{active, false}]),
    {MData, _MClosed, _MError} = messages(Socket),
    Told = told(MData, message_socket(Socket)),
    {Read, End} = read_arrived(Socket, ?ARRIVED_READS),
    {iolist_to_binary([Told | Read]), End}.

-spec told(atom(), term()) -> [binary()].
told(MData, MSock) ->
    receive
        {MData, MSock, Bytes} -> [Bytes | told(MData, MSock)]
    after 0 -> []
    end.

-spec read_arrived(socket(), non_neg_integer()) -> {[binary()], open | closed}.
read_arrived({fake, _Pid}, _Left) ->
    {[], open};
read_arrived(_Socket, 0) ->
    {[], open};
read_arrived(Socket, Left) ->
    case recv(Socket, 0, arrived_timeout(Socket)) of
        {ok, Bytes} ->
            {More, End} = read_arrived(Socket, Left - 1),
            {[Bytes | More], End};
        {error, timeout} ->
            {[], open};
        {error, _Reason} ->
            {[], closed}
    end.

%% Over TLS another process reads from the kernel, and needs its turn for that.
-spec arrived_timeout(socket()) -> non_neg_integer().
arrived_timeout({ssl, _}) -> 10;
arrived_timeout(_Socket) -> 0.

-doc """
Send bytes on the socket.

Where a listener uses the emulator's own `send_timeout` (`slice_sends/1`),
data larger than 256 KB goes out in 256 KB slices, one send each, so the
timeout measures a client that takes nothing, not one that reads a large
write slowly (see `send_slices/2`). Only then is `Data` measured; a
caller that already knows its size passes it to `send/3` instead.

For `{fake, Pid}`: forwards `{roadrunner_fake_send, ConnPid, IoData}` to
`Pid` and returns `ok`. `IoData` is left unflattened so tests can see
what the caller actually constructed.
""".
-spec send(socket(), iodata()) -> ok | {error, term()}.
send(Socket, Data) when is_binary(Data) ->
    send(Socket, Data, byte_size(Data));
send({fake, Pid}, Data) ->
    Pid ! {roadrunner_fake_send, self(), Data},
    ok;
send(Socket, Data) ->
    case persistent_term:get(?SLICE_KEY, false) of
        true -> send(Socket, Data, iolist_size(Data));
        false -> send_whole(Socket, Data)
    end.

-doc """
`send/2` for data whose size the caller already knows, so it is not
measured again. `Size` only decides whether the data is sliced, so a
size that leaves out a few bytes (a response head before a measured
body) is fine, and a response head or control frame alone, far under a
slice, goes with 0.
""".
-spec send(socket(), iodata(), non_neg_integer()) -> ok | {error, term()}.
send({gen_tcp, S}, Data, Size) when Size =< ?SEND_SLICE ->
    tell_closed(gen_tcp:send(S, Data), tcp_closed, S);
send({ssl, S}, Data, Size) when Size =< ?SEND_SLICE ->
    tell_closed(send_tls(S, Data), ssl_closed, S);
send({fake, Pid}, Data, _Size) ->
    Pid ! {roadrunner_fake_send, self(), Data},
    ok;
send(Socket, Data, _Size) ->
    case persistent_term:get(?SLICE_KEY, false) of
        true -> send_slices(Socket, Data);
        false -> send_whole(Socket, Data)
    end.

-doc """
Turn on sliced sends (`send/2`) when `ListenOpts`, the options a
listener opens its listen socket with (the user's `tls` ones among them),
carry the emulator's own `send_timeout`. The listener sets it off Linux,
on a Linux kernel whose `TCP_USER_TIMEOUT` does not close a client that
stops reading, and for a Unix domain socket, which has no such option
(`roadrunner_listener:send_opts/3`). Only that timeout
needs slices: the kernel's `TCP_USER_TIMEOUT` starts its wait over
whenever the client takes more, however large the write. Once on, it
stays on for every connection of the node. A `persistent_term` update is
a global GC, so it is written once.
""".
-spec slice_sends([term()]) -> ok.
slice_sends(ListenOpts) ->
    case {lists:keymember(send_timeout, 1, ListenOpts), persistent_term:get(?SLICE_KEY, false)} of
        {true, false} -> persistent_term:put(?SLICE_KEY, true);
        {_Emulator, _Slice} -> ok
    end.

-spec send_whole(net_socket(), iodata()) -> ok | {error, term()}.
send_whole({gen_tcp, S}, Data) ->
    tell_closed(gen_tcp:send(S, Data), tcp_closed, S);
send_whole({ssl, S}, Data) ->
    tell_closed(send_tls(S, Data), ssl_closed, S).

-spec send_tls(ssl:sslsocket(), iodata()) -> ok | {error, term()}.
send_tls(S, Data) ->
    ask_ssl(S, fun() -> ssl:send(S, Data) end).

%% A send that waited `send_timeout` for its client has closed the socket.
%% Callers that ignore the result of a send wait for the message a closed
%% socket in active mode sends, but only Erlang 29 sends it here, and not on
%% the `socket` backend. So the process that sends gets it from here: the
%% connection itself, or another process a handler gave its send function to.
-spec tell_closed(ok | {error, term()}, tcp_closed | ssl_closed, term()) ->
    ok | {error, term()}.
tell_closed({error, timeout} = Timeout, Tag, Socket) ->
    ok = say_closed(Tag, Socket),
    Timeout;
tell_closed(Result, _Tag, _Socket) ->
    Result.

%% The message that this process waits for, unless it is there already.
-spec say_closed(tcp_closed | ssl_closed, term()) -> ok.
say_closed(Tag, Socket) ->
    receive
        {Tag, Socket} -> ok
    after 0 -> ok
    end,
    self() ! {Tag, Socket},
    ok.

%% Send `Data` a slice at a time. The emulator queues a whole write and
%% arms `send_timeout` when a later send finds that queue full, disarming
%% it only once the queue has nearly drained, whatever the client read
%% meanwhile. A slow client still reading one large write would be closed
%% as if it read nothing; with slices, each wait lasts until one slice is
%% read. The slices are sub-binaries and list cells, so nothing is copied.
-spec send_slices(net_socket(), iodata()) -> ok | {error, term()}.
send_slices(Socket, Data) ->
    {Slice, Rest, Left} = take(Data, ?SEND_SLICE),
    case {send_whole(Socket, Slice), Left} of
        {ok, 0} -> send_slices(Socket, Rest);
        {Result, _Left} -> Result
    end.

%% Split `Data` after `N` bytes: the bytes taken, the rest, and how many
%% of the `N` were left over (0 when `Data` had `N` or more).
-spec take(iodata() | byte(), pos_integer()) -> {iodata() | byte(), iodata(), non_neg_integer()}.
take(Bin, N) when is_binary(Bin) ->
    case Bin of
        <<Taken:N/binary, Rest/binary>> -> {Taken, Rest, 0};
        _ -> {Bin, [], N - byte_size(Bin)}
    end;
take(Byte, N) when is_integer(Byte) ->
    {Byte, [], N - 1};
take([], N) ->
    {[], [], N};
take([Head | Tail], N) ->
    case take(Head, N) of
        {Taken, Rest, 0} ->
            %% Wrapped, so a byte taken here never ends up as the tail of
            %% the list cell above.
            {[Taken], [Rest | Tail], 0};
        {Taken, _Rest, Left} ->
            {TakenTail, RestTail, LeftTail} = take(Tail, Left),
            {[Taken | TakenTail], RestTail, LeftTail}
    end.

-doc """
Close the socket.

For `{fake, Pid}`: forwards `{roadrunner_fake_close, ConnPid}` to `Pid`.
""".
-spec close(socket()) -> ok.
close({gen_tcp, S}) ->
    _ = gen_tcp:close(S),
    ok;
close({ssl, S}) ->
    _ = ask_ssl(fun() -> ssl:close(S) end),
    ok;
close({fake, Pid}) ->
    Pid ! {roadrunner_fake_close, self()},
    ok.

-doc """
Close a socket from `accept/1` that no connection process gets, because
the listener is at `max_clients`. `ssl` does not close a TLS connection
whose handshake has not begun: `close/1` would leave it, with its socket
and processes, for as long as its owner lives, and the acceptor lives as
long as the listener. `ssl` does end one whose owner is gone, so it goes
to a process that ends at once.
""".
-spec refuse(socket()) -> ok.
refuse({ssl, _} = Socket) ->
    _ = controlling_process(Socket, spawn(fun() -> ok end)),
    ok;
refuse(Socket) ->
    close(Socket).

-doc """
Close the socket once its client has taken what was sent, so the socket
is gone, its unsent bytes included, when this returns.

A send returns with its bytes still queued in the emulator, and `close/1`
alone gives up on a client that takes none of them for 5 s: it returns
while the emulator goes on holding the bytes and the descriptor. This
waits for as long as the client keeps taking them, and for one that takes
nothing until `send_timeout` closes the connection. Where the emulator
enforces that timeout (`slice_sends/1`), which it does on a send only,
the wait ends here instead, and what is left is dropped.

The kernel's own send buffer is not waited for. On TLS, `ssl` then waits
for the client to close its side, for at most 5 s, and as long again when
its close alert finds no room. `Answer` is whether to give the client that
time: `no_wait` sends the alert and closes, as plain TCP does, for a drain,
which must not wait for clients that have nothing left to take.
""".
-spec close_sent(socket(), Answer :: wait | no_wait) -> ok.
close_sent({fake, _Pid} = Socket, _Answer) ->
    close(Socket);
close_sent(Socket, Answer) ->
    case unsent(Socket) of
        0 ->
            close_answered(Socket, Answer);
        Unsent ->
            ok = finish_writing(Socket),
            ok = await_sent(Socket, Unsent, 1, 0, emulator_send_timeout(Socket)),
            close_answered(Socket, Answer)
    end.

%% `ssl:close/1,2` waits its 5 s whatever timeout it is given, but not on a
%% connection that is shut both ways, which `ssl:shutdown/2` does at once,
%% after the alert.
-spec close_answered(net_socket(), wait | no_wait) -> ok.
close_answered({ssl, _} = Socket, no_wait) ->
    _ = shutdown(Socket, read_write),
    close(Socket);
close_answered(Socket, _Answer) ->
    close(Socket).

%% Plain TCP tells the client the response is over as soon as the last
%% byte leaves the queue, not at the next look at it. TLS must send its
%% close alert first, which only closing it does.
-spec finish_writing(net_socket()) -> ok.
finish_writing({gen_tcp, S}) ->
    _ = gen_tcp:shutdown(S, write),
    ok;
finish_writing({ssl, _S}) ->
    ok.

%% `Quiet` is how long the client has taken nothing, `Limit` how long it
%% may. A closed socket has nothing unsent, which ends the wait too.
-spec await_sent(
    net_socket(), non_neg_integer(), pos_integer(), non_neg_integer(), timeout()
) -> ok.
await_sent(_Socket, 0, _Wait, _Quiet, _Limit) ->
    ok;
await_sent(Socket, _Unsent, _Wait, Quiet, Limit) when Quiet >= Limit ->
    %% Without this the emulator would keep the bytes past the close.
    _ = setopts(Socket, [{linger, {true, 0}}]),
    ok;
await_sent(Socket, Unsent, Wait, Quiet, Limit) ->
    receive
    after Wait -> ok
    end,
    Next = min(2 * Wait, ?MAX_UNSENT_CHECK_MS),
    case unsent(Socket) of
        Unsent -> await_sent(Socket, Unsent, Next, Quiet + Wait, Limit);
        Left -> await_sent(Socket, Left, Next, 0, Limit)
    end.

%% The bytes the emulator still queues for the client. The `socket`
%% backend queues none: its sends return once the kernel took everything.
-spec unsent(net_socket()) -> non_neg_integer().
unsent(Socket) ->
    case send_pend(Socket) of
        {ok, [{send_pend, Unsent}]} -> Unsent;
        _NoneOrClosed -> 0
    end.

-spec send_pend(net_socket()) -> {ok, [{inet:stat_option(), integer()}]} | {error, term()}.
send_pend({gen_tcp, S}) -> inet:getstat(S, [send_pend]);
send_pend({ssl, S}) -> ssl:getstat(S, [send_pend]).

%% The socket's own `send_timeout`, `infinity` where the kernel enforces
%% the listener's, and for a socket closed meanwhile. Exported for unit
%% coverage of the closed one; not part of any public API.
-doc false.
-spec emulator_send_timeout(net_socket()) -> timeout().
emulator_send_timeout(Socket) ->
    case getopts(Socket, [send_timeout]) of
        {ok, [{send_timeout, Timeout}]} -> Timeout;
        _Closed -> infinity
    end.

-spec getopts(net_socket(), [gen_tcp:option_name()]) ->
    {ok, [gen_tcp:option()]} | {error, term()}.
getopts({gen_tcp, S}, Opts) -> inet:getopts(S, Opts);
getopts({ssl, S}, Opts) -> ask_ssl(fun() -> ssl:getopts(S, Opts) end).

-doc """
Wait until a socket whose handshake failed (`handshake/2`, `handshake/3`)
is closed. `ssl` sends its alert, then holds the socket until the client
closes its side, for at most 5 s, so that the client gets to read it. A
client that sent more than 16 KB is not given that time: its socket is closed
here at once, as is one that is still open after `Timeout` ms.
""".
-spec await_closed(net_socket(), timeout()) -> ok.
await_closed(Socket, Timeout) ->
    ok = end_tcp(tcp_socket(Socket), Timeout),
    %% On TLS this is answered as `ssl`'s process for the connection ends.
    close(Socket).

-spec end_tcp(gen_tcp:socket() | undefined, timeout()) -> ok.
end_tcp(undefined, _Timeout) ->
    ok;
end_tcp(Tcp, Timeout) ->
    Mon = inet:monitor(Tcp),
    ok = await_end(Tcp, Mon, [?LOOK_AGAIN_MS, Timeout]),
    _ = inet:cancel_monitor(Mon),
    close({gen_tcp, Tcp}).

%% Two looks at how much the client sent, as the last of it may still be read
%% after the first.
-spec await_end(gen_tcp:socket(), reference(), [timeout()]) -> ok.
await_end(_Tcp, _Mon, []) ->
    ok;
await_end(Tcp, Mon, [Wait | Waits]) ->
    case recv_count({gen_tcp, Tcp}) of
        {ok, Sent} when Sent > ?MOST_SENT ->
            ok;
        _LittleOrClosed ->
            receive
                {'DOWN', Mon, _Type, _Tcp, _Reason} -> ok
            after Wait -> await_end(Tcp, Mon, Waits)
            end
    end.

%% The TCP socket under a TLS one. `ssl` has no call that tells it: it is the
%% second element of its record, before OTP 28 in a tuple there. `undefined`
%% should a later release keep it elsewhere. Exported for unit coverage of
%% every shape; not part of any public API.
-doc false.
-spec tcp_socket(net_socket()) -> gen_tcp:socket() | undefined.
tcp_socket({gen_tcp, S}) ->
    S;
tcp_socket({ssl, {sslsocket, {gen_tcp, Tcp, _ConnectionCb, _Trackers}, _Pids}}) ->
    Tcp;
tcp_socket({ssl, S}) when is_port(element(2, S)); element(1, element(2, S)) =:= '$inet' ->
    element(2, S);
tcp_socket({ssl, _S}) ->
    undefined.

-doc """
Shut the socket down for writing, reading, or both, as `gen_tcp:shutdown/2`
and `ssl:shutdown/2` do; a socket shut for writing can still be read.

For `{fake, Pid}`: forwards `{roadrunner_fake_shutdown, ConnPid, How}` to
`Pid`.
""".
-spec shutdown(socket(), read | write | read_write) -> ok | {error, term()}.
shutdown({gen_tcp, S}, How) ->
    gen_tcp:shutdown(S, How);
shutdown({ssl, S}, How) ->
    ask_ssl(fun() -> ssl:shutdown(S, How) end);
shutdown({fake, Pid}, How) ->
    Pid ! {roadrunner_fake_shutdown, self(), How},
    ok.

-doc """
Return the peer of an accepted connection: `{IpAddress, Port}`, or
`{local, Path}` on a Unix domain socket.

For `{fake, _}`: returns a stub `{127, 0, 0, 1}, 0` so handlers that
read `roadrunner_req:peer/1` get a sensible value.
""".
-spec peername(socket()) ->
    {ok, roadrunner_req:sock_address()} | {error, term()}.
peername({gen_tcp, S}) ->
    inet:peername(S);
peername({ssl, S}) ->
    ssl:peername(S);
peername({fake, _Pid}) ->
    {ok, {{127, 0, 0, 1}, 0}}.

-doc """
Return the local address of a connected socket: `{local, Path}` on a Unix
domain socket.
""".
-spec sockname(socket()) ->
    {ok, roadrunner_req:sock_address()} | {error, term()}.
sockname({gen_tcp, S}) ->
    inet:sockname(S);
sockname({ssl, S}) ->
    ssl:sockname(S).

-doc """
Return the client's TLS certificate (DER), `{error, no_peercert}` when it
sent none, or `{error, not_tls}` on a plain TCP socket.
""".
-spec peercert(socket()) -> {ok, binary()} | {error, term()}.
peercert({gen_tcp, _S}) ->
    {error, not_tls};
peercert({ssl, S}) ->
    ask_ssl(fun() -> ssl:peercert(S) end).

-doc "Return the TLS session information, or `{error, not_tls}` on plain TCP.".
-spec tls_info(socket()) -> {ok, ssl:connection_info()} | {error, term()}.
tls_info({gen_tcp, _S}) ->
    {error, not_tls};
tls_info({ssl, S}) ->
    %% By name, so that it is what the docs of `roadrunner_req:tls_info/1` list.
    Items = [
        protocol,
        selected_cipher_suite,
        selected_group,
        ecc,
        sni_hostname,
        session_id,
        session_resumption,
        srp_username
    ],
    ask_ssl(fun() -> ssl:connection_information(S, Items) end).

-doc """
Return the bytes received on the socket so far (the `recv_oct`
statistic). On TLS it counts the encrypted bytes, which is enough to
tell whether the peer sent anything.
""".
-spec recv_count(socket()) -> {ok, non_neg_integer()} | {error, term()}.
recv_count({gen_tcp, S}) ->
    recv_oct(inet:getstat(S, [recv_oct]));
recv_count({ssl, S}) ->
    recv_oct(ssl:getstat(S, [recv_oct]));
recv_count({fake, Pid}) ->
    %% A fixed count while the sink lives (the fake peer never sends
    %% between checks), the dead-socket error once it is gone, as the
    %% fake `setopts/2` does.
    recv_oct(
        case is_process_alive(Pid) of
            true -> {ok, [{recv_oct, 0}]};
            false -> {error, einval}
        end
    ).

-spec recv_oct({ok, [{recv_oct, non_neg_integer()}]} | {error, term()}) ->
    {ok, non_neg_integer()} | {error, term()}.
recv_oct({ok, [{recv_oct, N}]}) -> {ok, N};
recv_oct({error, _} = Error) -> Error.

-doc "Return the locally-bound port of a listening or connected socket.".
-spec port(socket()) -> {ok, inet:port_number()} | {error, term()}.
port({gen_tcp, S}) ->
    inet:port(S);
port({ssl, S}) ->
    case ssl:sockname(S) of
        {ok, {_Addr, Port}} -> {ok, Port};
        {error, _} = Err -> Err
    end.

-doc """
How many connections wait to be accepted on a listen socket, and how many
fit in its queue: the `backlog` it was opened with, or the kernel's own
limit where that is lower (the kernel lets one more in). `undefined` where
the system does not tell: only Linux does, and only for TCP. `OsType` is
`os:type()`.
""".
-spec listen_queue(socket(), {atom(), atom()}) ->
    {Waiting :: non_neg_integer(), Most :: non_neg_integer()} | undefined.
listen_queue({gen_tcp, S}, {unix, linux}) ->
    listen_queue_told(inet:getopts(S, [?LISTEN_QUEUE_OPT]));
listen_queue({ssl, S}, {unix, linux}) ->
    listen_queue_told(ssl:getopts(S, [?LISTEN_QUEUE_OPT]));
listen_queue(_Socket, _OsType) ->
    undefined.

%% On a listen socket, `tcpi_unacked` (bytes 24 to 27) is the number of
%% connections waiting and `tcpi_sacked` (28 to 31) the most that may.
-spec listen_queue_told(
    {ok, [gen_tcp:option() | gen_tcp:pktoptions_value()]} | {error, term()}
) ->
    {non_neg_integer(), non_neg_integer()} | undefined.
listen_queue_told({ok, [{raw, _, _, <<_:24/binary, Waiting:32/native, Most:32/native>>}]}) ->
    {Waiting, Most};
listen_queue_told(_NotTold) ->
    undefined.

-doc """
How many connection attempts the kernel dropped at a listen socket since it
was opened, most of all because its queue was full. `undefined` where the
system does not tell: only Linux does. `OsType` is `os:type()`.
""".
-spec listen_drops(socket(), {atom(), atom()}) -> non_neg_integer() | undefined.
listen_drops({gen_tcp, S}, {unix, linux}) ->
    listen_drops_told(inet:getopts(S, [?LISTEN_DROPS_OPT]));
listen_drops({ssl, S}, {unix, linux}) ->
    listen_drops_told(ssl:getopts(S, [?LISTEN_DROPS_OPT]));
listen_drops(_Socket, _OsType) ->
    undefined.

-spec listen_drops_told(
    {ok, [gen_tcp:option() | gen_tcp:pktoptions_value()]} | {error, term()}
) ->
    non_neg_integer() | undefined.
listen_drops_told({ok, [{raw, _, _, <<_:32/binary, Drops:32/native>>}]}) ->
    Drops;
listen_drops_told(_NotTold) ->
    undefined.

-doc """
Send `Head` and, behind it, `Length` bytes of `Filename` starting at `Offset`
over the socket. The file is opened first: `{unread, Reason}` when that fails,
with nothing sent.

For `{gen_tcp, _}`: dispatches `file:sendfile/5` for kernel-space
zero-copy on Linux/BSD/macOS. For `{ssl, _}`: TLS hides the
plaintext from the kernel sendfile path, so we fall back to a
chunked read+send loop (64 KiB per chunk). For `{fake, _}`:
reads the slice and forwards it as a single `roadrunner_fake_send`
message so unit tests see one bytes payload.
""".
-spec sendfile(socket(), Head :: iodata(), source(), non_neg_integer(), non_neg_integer()) ->
    ok | {error, term()} | {unread, term()}.
sendfile(Sock, Head, Source, Offset, Length) ->
    case file:open(filename(Source), [read, raw, binary]) of
        {ok, File} ->
            try
                maybe
                    ok ?= send(Sock, Head, 0),
                    do_sendfile(Sock, File, Offset, Length)
                end
            after
                ok = file:close(File)
            end;
        {error, Reason} ->
            {unread, Reason}
    end.

-spec do_sendfile(
    socket(), file:io_device(), non_neg_integer(), non_neg_integer()
) -> ok | {error, term()}.
do_sendfile({gen_tcp, _S}, _File, _Offset, 0) ->
    %% To `file:sendfile/5` 0 bytes means the rest of the file, which is
    %% more than none when it grew since it was measured.
    ok;
do_sendfile({gen_tcp, S}, File, Offset, Length) ->
    sendfile_result(Length, file:sendfile(File, S, Offset, Length, []));
do_sendfile({ssl, S}, File, Offset, Length) ->
    sendfile_chunked(fun(Data) -> send_tls(S, Data) end, File, Offset, Length);
do_sendfile({fake, Pid}, File, Offset, Length) ->
    {ok, Bytes} = file:pread(File, Offset, Length),
    Pid ! {roadrunner_fake_send, self(), Bytes},
    ok.

-doc """
Send a response's `Head` and, behind it, `Length` bytes of a file from
`Offset` on.

A small part, or one of a file held in memory, goes out with the head in one
write, so the client has both at once and the server makes fewer calls. A
larger one follows the head through `sendfile/5`.

`{unread, Reason}` when the file cannot be read, or when a small part ends too
early: nothing is sent then, so the client can still be told. A larger one that
ends too early is an error, with the head and whatever the file held sent.
""".
-spec send_file(
    socket(), Head :: iodata(), source(), non_neg_integer(), non_neg_integer()
) -> ok | {error, term()} | {unread, term()}.
send_file(Sock, Head, _Filename, _Offset, 0) ->
    send(Sock, Head, 0);
send_file(Sock, Head, Filename, Offset, Length) ->
    case small_part(Filename, Offset, Length) of
        {ok, Part} -> send(Sock, [Head, Part], Length);
        large -> sendfile(Sock, Head, Filename, Offset, Length);
        {error, Reason} -> {unread, Reason}
    end.

-doc """
`Length` bytes of a file from `Offset` on, if they are few enough to go out
with the response's head as `send_file/5` has it, for a protocol that writes
its own frames. `large` when they are not, and an error when the file cannot
be read or ends too early.
""".
-spec small_part(source(), non_neg_integer(), non_neg_integer()) ->
    {ok, binary()} | large | {error, term()}.
small_part(_Filename, _Offset, 0) ->
    {ok, ~""};
small_part({cached, _Filename, Bytes}, Offset, Length) ->
    {ok, binary:part(Bytes, Offset, Length)};
small_part(Filename, Offset, Length) when Length =< ?SMALL_FILE ->
    case read_part(Filename, Offset, Length) of
        {ok, Part} when byte_size(Part) < Length -> {error, short_read};
        Result -> Result
    end;
small_part(_Filename, _Offset, _Length) ->
    large.

-doc false.
-spec filename(source()) -> file:filename_all().
filename({fresh, Filename}) -> Filename;
filename({cached, Filename, _Bytes}) -> Filename;
filename(Filename) -> Filename.

-doc """
A file opened to be read from `Offset` on. It stays open until it is closed
or the calling process ends.
""".
-spec open_at(source(), non_neg_integer()) ->
    {ok, file:io_device()} | {error, term()}.
open_at(Source, Offset) ->
    maybe
        {ok, File} ?= file:open(filename(Source), [read, raw, binary]),
        ok = position(File, Offset),
        {ok, File}
    end.

%% Each step on a file is a trip to one of the emulator's few file threads and
%% back, so a part that begins where a file just opened is, at its start, as a
%% whole file does, takes none here.
-spec position(file:io_device(), non_neg_integer()) -> ok.
position(_File, 0) ->
    ok;
position(File, Offset) ->
    {ok, Offset} = file:position(File, Offset),
    ok.

%% `Length` bytes of a file from `Offset` on, or as many as it has. All of a
%% file whose size was looked up just now is read in one step, one trip to the
%% emulator's file threads instead of three (`position/2`). That step has no
%% limit, so it is not for a size that may be old: a file replaced by a huge one
%% would be read whole by each request. One that grew since is cut to `Length`,
%% as a copy, so the rest is not held.
-spec read_part(source(), non_neg_integer(), pos_integer()) ->
    {ok, binary()} | {error, term()}.
read_part({fresh, Filename}, 0, Length) ->
    case file:read_file(Filename, [raw]) of
        {ok, <<Part:Length/binary, _, _/binary>>} -> {ok, binary:copy(Part)};
        Result -> Result
    end;
read_part(Source, Offset, Length) ->
    maybe
        {ok, File} ?= file:open(filename(Source), [read, raw, binary]),
        Read = file:pread(File, Offset, Length),
        ok = file:close(File),
        case Read of
            eof -> {ok, ~""};
            _ -> Read
        end
    end.

%% Classify a `file:sendfile/5` result against the requested `Length`.
%% A short write (`{ok, N}` with `N < Length`) means the wire is mid-framing:
%% the client has the header's `Content-Length` but only part of the body,
%% so it will hang waiting for the rest. The caller should treat
%% `{error, short_write}` like any other write error and close the conn.
%% Exported only so the eunit suite can drive the classification directly
%% (the `file:sendfile/5` BIF doesn't naturally short-write on a healthy
%% loopback socket).
-doc false.
-spec sendfile_result(
    non_neg_integer(), {ok, non_neg_integer()} | {error, term()}
) -> ok | {error, term()}.
sendfile_result(Length, {ok, Length}) -> ok;
sendfile_result(_Length, {ok, _Less}) -> {error, short_write};
sendfile_result(_Length, {error, _} = Err) -> Err.

%% TLS fallback: positioned read + ssl:send in 64 KiB chunks. The file
%% is freshly opened with `[read, raw, binary]` so positioning and
%% reading are infallible — read errors and position errors here would
%% be programmer error, not a runtime case.
-spec sendfile_chunked(
    fun((iodata()) -> ok | {error, term()}),
    file:io_device(),
    non_neg_integer(),
    non_neg_integer()
) -> ok | {error, term()}.
sendfile_chunked(SendFun, File, Offset, Length) ->
    ok = position(File, Offset),
    sendfile_chunked_loop(SendFun, File, Length).

-spec sendfile_chunked_loop(
    fun((iodata()) -> ok | {error, term()}),
    file:io_device(),
    non_neg_integer()
) -> ok | {error, term()}.
sendfile_chunked_loop(_SendFun, _File, 0) ->
    ok;
sendfile_chunked_loop(SendFun, File, Remaining) ->
    Chunk = min(Remaining, 65536),
    maybe
        {ok, Data} ?= file:read(File, Chunk),
        ok ?= SendFun(Data),
        sendfile_chunked_loop(SendFun, File, Remaining - byte_size(Data))
    else
        %% The file ends before `Length`: the client was told of more than
        %% it gets, as on a short kernel sendfile (`sendfile_result/2`).
        eof -> {error, short_write};
        {error, _} = Err -> Err
    end.

-doc """
Set socket options on the underlying transport.

Used primarily to switch a socket to active mode
(`[{active, once}]` / `[{active, N}]`) so the controlling process
receives data as `info` events instead of blocking in `recv/3`. With
active mode the conn process returns to its `receive` between events,
which lets `erlang:hibernate/3` actually fire from the `after` clause
— passive recv holds the process inside a NIF indefinitely, so
hibernation has no window to run. `roadrunner_ws_session` (gen_statem)
relies on the same property for its `{hibernate_after, _}` start
option.

For `{fake, Pid}`: forwards `{roadrunner_fake_setopts, ConnPid, Opts}`
to the sink so test scripts can react to the conn arming itself for
the next read (e.g. by delivering `{roadrunner_fake_data, _, Bytes}`).
""".
-spec setopts(socket(), [gen_tcp:option()]) -> ok | {error, term()}.
setopts({gen_tcp, S}, Opts) ->
    inet:setopts(S, Opts);
setopts({ssl, S}, Opts) ->
    ask_ssl(S, fun() -> ssl:setopts(S, Opts) end);
setopts({fake, Pid}, Opts) ->
    %% Simulate "kernel reports socket closed" via a dead sink so
    %% tests can drive the `{error, _}` branch of active-mode arming
    %% without a real TCP RST. Real sockets return `{error, einval}`
    %% in this scenario; we mirror that.
    case is_process_alive(Pid) of
        true ->
            Pid ! {roadrunner_fake_setopts, self(), Opts},
            ok;
        false ->
            {error, einval}
    end.

%% `setopts/2` with `{active, once}` among the options, for a process that
%% receives the message of that read right after. On a busy server the bytes
%% are often there already, and their message lies beside the heap when the
%% heap is nearly full: received with less room than it needs, it costs the
%% process its time slice, so its work waits a whole turn longer. `held/14`
%% has twelve values on the stack while it arms, and the words that come
%% free as it returns are that room.
%% No test fails without them: `./scripts/cost.escript turns` is what shows
%% whether they still work.
-doc false.
-spec arm_once(socket(), [gen_tcp:option()]) -> ok | {error, term()}.
arm_once(S, Opts) ->
    case held(Opts, S, S, S, S, S, S, S, S, S, S, S, S, S) of
        ok -> ok;
        {error, Reason, _Held} -> {error, Reason}
    end.

%% The values are part of the error only so that the compiler keeps them.
-spec held([gen_tcp:option()], S, S, S, S, S, S, S, S, S, S, S, S, S) ->
    ok | {error, term(), [S]}
when
    S :: socket().
held(Opts, Socket, A, B, C, D, E, F, G, H, I, J, K, L) ->
    case setopts(Socket, Opts) of
        ok -> ok;
        {error, Reason} -> {error, Reason, [A, B, C, D, E, F, G, H, I, J, K, L]}
    end.

-doc """
Return the `{Data, Closed, Error}` atom triple identifying the
active-mode message tags for this transport. Use this to
pattern-match incoming events in a state callback after switching
the socket to `[{active, once}]`:

```erlang
{Data, Closed, Error} = roadrunner_transport:messages(Socket),
Sock = roadrunner_transport:message_socket(Socket),
receive
    {Data, Sock, Bytes} -> ... ;   %% bytes arrived
    {Closed, Sock} -> ... ;        %% peer closed
    {Error, Sock, Reason} -> ...   %% transport error
end.
```

Tag conventions:

- `{gen_tcp, _}` → `{tcp, tcp_closed, tcp_error}` (per `inet:tcp_messages/1`)
- `{ssl, _}`    → `{ssl, ssl_closed, ssl_error}` (per `ssl:tcp_messages/1`)
- `{fake, _}`   → `{roadrunner_fake_data, roadrunner_fake_closed, roadrunner_fake_error}`
""".
-spec messages(socket()) -> {atom(), atom(), atom()}.
messages({gen_tcp, _}) -> {tcp, tcp_closed, tcp_error};
messages({ssl, _}) -> {ssl, ssl_closed, ssl_error};
messages({fake, _}) -> {roadrunner_fake_data, roadrunner_fake_closed, roadrunner_fake_error}.

-doc """
Return the socket as this transport's messages carry it, their second
element. Match it when receiving them (`messages/1`, `passive_message/1`):
handler code runs in the connection's process and may have sockets of its
own there, whose messages have the same tags.
""".
-spec message_socket(socket()) -> term().
message_socket({gen_tcp, Socket}) -> Socket;
message_socket({ssl, Socket}) -> Socket;
message_socket({fake, _}) -> fake.

-doc """
Return the tag of the message this transport sends when an
`{active, N}` socket has delivered its N messages and gone passive.
The message is `{Tag, Socket}`; set `{active, N}` again to keep
reading.

- `{gen_tcp, _}` → `tcp_passive`
- `{ssl, _}`    → `ssl_passive`
- `{fake, _}`   → `roadrunner_fake_passive`
""".
-spec passive_message(socket()) -> atom().
passive_message({gen_tcp, _}) -> tcp_passive;
passive_message({ssl, _}) -> ssl_passive;
passive_message({fake, _}) -> roadrunner_fake_passive.

-doc """
Hardened TLS server defaults — see the moduledoc.

The list is computed at call time so it tracks the OTP version
the listener is started under (`ssl:cipher_suites/2`,
`ssl:signature_algs/2`, `ssl:groups/1`).
""".
-spec default_tls_opts() -> [ssl:tls_server_option()].
default_tls_opts() ->
    [
        {versions, ['tlsv1.3', 'tlsv1.2']},
        {honor_cipher_order, true},
        {client_renegotiation, false},
        {secure_renegotiate, true},
        {early_data, disabled},
        {reuse_sessions, true},
        {ciphers, default_ciphers()},
        {signature_algs, default_signature_algs()},
        {supported_groups, ssl:groups(default)},
        {max_handshake_size, ?MAX_HANDSHAKE_SIZE},
        {alpn_preferred_protocols, [~"http/1.1"]}
    ].

-doc """
Merge user-supplied `tls` opts with `default_tls_opts/0`.

User values win: any 2-tuple option the caller already specified is
kept verbatim and the corresponding default is dropped. So are the
defaults that none of the caller's `versions` has, as `ssl` refuses a
listener with such an option. Options that may
ask a client for its certificate get a larger `max_handshake_size`, as a
certificate chain can be longer than any other message a client sends.
""".
-spec apply_tls_defaults([ssl:tls_server_option()]) -> [ssl:tls_server_option()].
apply_tls_defaults(UserOpts) ->
    UserKeys = [element(1, Opt) || Opt <- UserOpts, is_tuple(Opt), tuple_size(Opt) =:= 2],
    Defaults = [
        Opt
     || {Key, _} = Opt <- tls_defaults(UserOpts),
        not lists:member(Key, UserKeys)
    ],
    Defaults ++ UserOpts.

-spec tls_defaults([ssl:tls_server_option()]) -> [ssl:tls_server_option()].
tls_defaults(UserOpts) ->
    Defaults = known_to_versions(default_tls_opts(), UserOpts),
    case may_ask_client_cert(UserOpts) of
        true ->
            Size = {max_handshake_size, ?MAX_HANDSHAKE_SIZE_WITH_CERTS},
            lists:keyreplace(max_handshake_size, 1, Defaults, Size);
        false ->
            Defaults
    end.

%% The defaults that a version among the user's `versions` has. The groups
%% and early data came with TLS 1.3, which in turn has neither renegotiation
%% nor the sessions `reuse_sessions` is about. Our own `versions` have both.
-spec known_to_versions([ssl:tls_server_option()], [ssl:tls_server_option()]) ->
    [ssl:tls_server_option()].
known_to_versions(Defaults, UserOpts) ->
    case [Versions || {versions, Versions} <- UserOpts] of
        [] ->
            Defaults;
        Given ->
            %% `ssl` takes the last of an option given twice.
            Versions = lists:last(Given),
            Unknown =
                case {lists:member('tlsv1.3', Versions), Versions -- ['tlsv1.3']} of
                    {false, _Older} -> [supported_groups, early_data];
                    {true, []} -> [client_renegotiation, secure_renegotiate, reuse_sessions];
                    {true, _Older} -> []
                end,
            [Opt || {Key, _} = Opt <- Defaults, not lists:member(Key, Unknown)]
    end.

%% Whether a client may be asked for its certificate: `verify_peer` asks for
%% it, for every server name or for one in `sni_hosts`, and
%% `fail_if_no_peer_cert` only says what becomes of a client without one. What
%% a `sni_fun` returns is not known before a client names a server, so it
%% counts. One host is enough: the size has to hold before the name is known.
-spec may_ask_client_cert([ssl:tls_server_option()]) -> boolean().
may_ask_client_cert(TlsOpts) ->
    lists:any(
        fun
            ({verify, verify_peer}) ->
                true;
            ({sni_fun, _Fun}) ->
                true;
            ({sni_hosts, Hosts}) when is_list(Hosts) ->
                lists:any(
                    fun
                        ({_Host, HostOpts}) when is_list(HostOpts) -> may_ask_client_cert(HostOpts);
                        (_) -> false
                    end,
                    Hosts
                );
            (_) ->
                false
        end,
        TlsOpts
    ).

-doc """
Build the final `tls` opts list from the listener's `protocols` atom
list and the user-supplied TLS options.

Derives `alpn_preferred_protocols` from `Protocols` (`http2` →
`~"h2"`, `http1` → `~"http/1.1"`), `h2` first whatever their order,
and prepends it to `UserOpts`, unless the user already supplied
`alpn_preferred_protocols` explicitly — in which case the explicit
value wins and derivation is skipped. Then layers hardened defaults
underneath via `apply_tls_defaults/1`.

Final precedence: explicit user value > derived ALPN > hardened
defaults.
""".
-spec build_tls_opts([http1 | http2, ...], [ssl:tls_server_option()]) ->
    [ssl:tls_server_option()].
build_tls_opts(Protocols, UserOpts) ->
    WithAlpn =
        case lists:keymember(alpn_preferred_protocols, 1, UserOpts) of
            true -> UserOpts;
            false -> [{alpn_preferred_protocols, alpn_from_protocols(Protocols)} | UserOpts]
        end,
    apply_tls_defaults(WithAlpn).

%% The server picks the first protocol in its own list that the client
%% offers, so `h2` leads: a client that speaks HTTP/2 gets it, as servers
%% conventionally prefer, however `protocols` lists the two.
-spec alpn_from_protocols([http1 | http2, ...]) -> [binary(), ...].
alpn_from_protocols(Protocols) ->
    [~"h2" || lists:member(http2, Protocols)] ++
        [~"http/1.1" || lists:member(http1, Protocols)].

-doc """
Return the ALPN protocol selected during the TLS handshake, or
`undefined` if the transport is not TLS or no ALPN was negotiated.

Used by the connection dispatch to fork between HTTP/1.1 and HTTP/2
based on what the client picked from the listener's
`alpn_preferred_protocols`.
""".
-spec negotiated_alpn(socket()) -> {ok, binary()} | undefined.
negotiated_alpn({ssl, S}) ->
    case ask_ssl(fun() -> ssl:negotiated_protocol(S) end) of
        {ok, Proto} -> {ok, Proto};
        %% `{error, protocol_not_negotiated}` and any other error
        %% (closed socket, etc.) collapse to `undefined` so callers
        %% just default to HTTP/1.1.
        {error, _} -> undefined
    end;
negotiated_alpn(_) ->
    undefined.

%% --- internal ---

%% Every call to `ssl` that has the TLS options at hand goes through here, and
%% what comes back is cleaned: it ends in the user's event handler, in a log or
%% in what a start returns.
-doc false.
-spec ssl_call(fun(() -> term())) -> {ok, socket()} | {error, term()}.
ssl_call(Call) ->
    try Call() of
        {ok, S} ->
            {ok, {ssl, S}};
        {ok, S, _Hello} ->
            %% With this option `ssl` stops at the client's first message and
            %% waits for more options, which there are none of.
            _ = ask_ssl(fun() -> ssl:handshake_cancel(S) end),
            {error, {options, {handshake, hello}}};
        {error, Reason} ->
            {error, tls_error(Reason)};
        Undocumented ->
            {error, tls_error(Undocumented)}
    catch
        Class:Reason:Stack ->
            erlang:raise(Class, tls_error(Reason), roadrunner_event:without_args(Stack))
    end.

%% A handshake that ends in any other way than with an answer has failed all the
%% same: an option that `ssl` looks at only then, or the end of the process that
%% it runs the handshake in. After an answer `ssl` closes the socket, but here it
%% may not have taken it over yet.
-spec ssl_handshake(socket(), fun(() -> term())) -> {ok, socket()} | {error, term()}.
ssl_handshake(Socket, Call) ->
    try
        ssl_call(Call)
    catch
        _:Reason ->
            ok = close(Socket),
            {error, Reason}
    end.

%% Every call about a connection after its handshake goes through here. It asks
%% the process that `ssl` runs the connection in. If that one ends meanwhile, for
%% whatever reason, the connection is closed, which is what `ssl` says itself of
%% one that has ended before. So ours goes its usual way from there, and gives
%% the client's place back.
-spec ask_ssl(fun(() -> Answer)) -> Answer | {error, closed}.
ask_ssl(Call) ->
    try
        Call()
    catch
        exit:_ -> {error, closed}
    end.

%% For the calls whose answer many callers ignore, as they wait for the message
%% that a closed socket sends. `ssl` sends none when one of its processes ends
%% this way.
-spec ask_ssl(ssl:sslsocket(), fun(() -> Answer)) -> Answer | {error, closed}.
ask_ssl(S, Call) ->
    try
        Call()
    catch
        exit:_ ->
            ok = say_closed(ssl_closed, S),
            {error, closed}
    end.

%% An alert is about the peer, and says what is wrong in words of its own.
-spec tls_error(term()) -> term().
tls_error({tls_alert, _} = Alert) -> Alert;
tls_error(Reason) -> roadrunner_redact:term(roadrunner_redact:reason(Reason)).

%% AEAD-only and (for TLS 1.2) ECDHE-only — modern + forward secrecy.
%% `key_exchange => any` is the TLS 1.3 marker (no separate key exchange).
-spec default_ciphers() -> [ssl:erl_cipher_suite()].
default_ciphers() ->
    Suites = ssl:cipher_suites(default, 'tlsv1.3') ++ ssl:cipher_suites(default, 'tlsv1.2'),
    Filters = [
        {key_exchange, fun
            (any) -> true;
            (ecdhe_ecdsa) -> true;
            (ecdhe_rsa) -> true;
            (_) -> false
        end},
        {mac, fun(M) -> M =:= aead end}
    ],
    ssl:filter_cipher_suites(Suites, Filters).

%% TLS 1.3 algs first (preferred), TLS 1.2 algs appended uniquely.
%% OTP's `default` set already excludes SHA-1.
-spec default_signature_algs() -> ssl:signature_algs().
default_signature_algs() ->
    Algs13 = ssl:signature_algs(default, 'tlsv1.3'),
    Algs12 = ssl:signature_algs(default, 'tlsv1.2'),
    Algs13 ++ [A || A <- Algs12, not lists:member(A, Algs13)].
