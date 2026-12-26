-module(roadrunner_port_claim).
-moduledoc false.

%% A port for the sockets of one listener, and for nobody else's.
%%
%% Sockets that share a port (`SO_REUSEPORT`) do without the kernel's guard:
%% a second server of the same OS user joins them and takes a share of the
%% clients, where a single socket makes it fail with `eaddrinuse`.
%% `claim/4` puts the guard back before a listener binds several:
%%
%% 1. bind a socket that does not share its port, and close it: the kernel
%%    refuses it when another socket is in the way
%% 2. bind the claim, a socket that shares the port (a TCP one also listens:
%%    only then does the kernel list it)
%% 3. list the sockets on that port number (`/proc/self/net`). If the claim
%%    is the only one, the port is the caller's. Another one may have come
%%    after step 1, so close the claim and start over. The ones listed are
%%    known from then on: step 1 has a word on them, and only an unknown one
%%    makes the next round fail
%%
%% Two servers in each other's way cannot both pass. Say A passed while B's
%% claim was there. A's step 3 listed it, so A knew it from the round before,
%% so it was there at A's last step 1, which failed. So B's claim came after
%% A's. If B passed as well, A's came after B's, and both cannot be. Both can
%% step back at once, so each waits a random time.
%%
%% That takes a complete list. The kernel can leave an entry out while the
%% list changes (see `?READS`), but then only the one server misses the
%% other, which still steps back: both pass only if each misses the other.
%%
%% The caller keeps the claim open until its other sockets are bound, so the
%% next server's step 1 always meets one.

-export([claim/4, free_port/3]).

-export_type([bind_opt/0, open/0]).

%% A port in use is tried this often, with a random wait (ms) in between: a
%% server that stepped back like this one, or one that is stopping, lets go
%% of it meanwhile.
-define(ROUNDS, 5).
-define(MIN_WAIT, 10).
-define(MAX_WAIT, 200).

%% The kernel hands out its list in pieces while it changes, so an entry can
%% be left out. The list is read this often until it shows the claim.
-define(READS, 5).

%% A socket's state in the kernel's list.
-define(LISTENING, ~"0A").
-define(HANDSHAKE, ~"03").

-type bind_opt() :: {ip, inet:socket_address()} | {ipv6_v6only, boolean()}.
%% Binds the socket that claims the port, one of the inet backend: the other
%% one does not tell its file descriptor.
-type open() :: fun((inet:port_number()) -> {ok, inet:socket()} | {error, term()}).
%% The number the kernel lists a socket under.
-type inode() :: non_neg_integer().

-doc """
Take `Port` (0 picks a free one) for the sockets of one listener, `Open`
binding the first of them.

Returns the port and that socket. `{error, eaddrinuse}` means that another
server has the port, `{error, unproven}` that this system does not show which
sockets there are, so nobody can tell whether another one shares it.
""".
-spec claim(tcp | udp, inet:port_number(), [bind_opt()], open()) ->
    {ok, inet:port_number(), inet:socket()} | {error, unproven | term()}.
claim(Proto, Port, BindOpts, Open) ->
    claim(Proto, Port, BindOpts, Open, [], ?ROUNDS).

-spec claim(tcp | udp, inet:port_number(), [bind_opt()], open(), [inode()], pos_integer()) ->
    {ok, inet:port_number(), inet:socket()} | {error, unproven | term()}.
claim(Proto, Port, BindOpts, Open, Known, Rounds) ->
    case try_claim(Proto, Port, BindOpts, Open, Known) of
        {others, Others} when Rounds > 1, Known =:= [] ->
            %% Most often a server that has been there for long, at an address
            %% that is not in the way: no reason to wait.
            claim(Proto, Port, BindOpts, Open, Others, Rounds - 1);
        {others, Others} when Rounds > 1 ->
            ok = wait(),
            claim(Proto, Port, BindOpts, Open, Others, Rounds - 1);
        {error, eaddrinuse} when Rounds > 1 ->
            ok = wait(),
            claim(Proto, Port, BindOpts, Open, Known, Rounds - 1);
        {others, _Others} ->
            {error, eaddrinuse};
        Result ->
            Result
    end.

-spec wait() -> ok.
wait() ->
    timer:sleep(?MIN_WAIT + rand:uniform(?MAX_WAIT - ?MIN_WAIT)).

%% One round. `{others, _}` are the other sockets on the port, at least one of
%% them not `Known`.
-spec try_claim(tcp | udp, inet:port_number(), [bind_opt()], open(), [inode()]) ->
    {ok, inet:port_number(), inet:socket()}
    | {others, [inode(), ...]}
    | {error, unproven | term()}.
try_claim(Proto, Port, BindOpts, Open, Known) ->
    maybe
        {ok, Free} ?= free_port(Proto, Port, BindOpts),
        {ok, Claim} ?= Open(Free),
        {others, Others} ?= others(Proto, Free, Claim),
        case [Inode || Inode <- Others, not lists:member(Inode, Known)] of
            [] ->
                {ok, Free, Claim};
            [_ | _] ->
                ok = inet:close(Claim),
                {others, Others}
        end
    end.

-doc """
`Port`, or a free one for 0, when a socket that does not share its port can
bind it: `{error, eaddrinuse}` when a socket holds it, one that shares it
included.

The TCP socket sets `SO_REUSEADDR`, as the listener's own do, so connections
of an earlier run waiting out TIME_WAIT do not count. It does not listen, so
a client connecting meanwhile is refused, as it is by a free port. The UDP
socket must not set it: two UDP sockets that do can hold one port on Linux.
""".
-spec free_port(tcp | udp, inet:port_number(), [bind_opt()]) ->
    {ok, inet:port_number()} | {error, term()}.
free_port(udp, Port, BindOpts) ->
    maybe
        {ok, Probe} ?= gen_udp:open(Port, [{active, false} | BindOpts]),
        Bound = inet:port(Probe),
        ok = gen_udp:close(Probe),
        Bound
    end;
free_port(tcp, Port, BindOpts) ->
    Ip = proplists:get_value(ip, BindOpts, any),
    Family =
        case Ip of
            {_, _, _, _, _, _, _, _} -> inet6;
            _ -> inet
        end,
    maybe
        {ok, Probe} ?= socket:open(Family, stream, tcp),
        try
            maybe
                ok ?= socket:setopt(Probe, {socket, reuseaddr}, true),
                ok ?= v6only(Probe, proplists:get_value(ipv6_v6only, BindOpts)),
                ok ?= socket:bind(Probe, #{family => Family, addr => Ip, port => Port}),
                {ok, #{port := Bound}} ?= socket:sockname(Probe),
                {ok, Bound}
            end
        after
            socket:close(Probe)
        end
    end.

-spec v6only(socket:socket(), boolean() | undefined) -> ok | {error, term()}.
v6only(_Probe, undefined) -> ok;
v6only(Probe, V6Only) -> socket:setopt(Probe, {ipv6, v6only}, V6Only).

%% The sockets on the claim's port besides the claim, which closes when the
%% list does not show it.
-spec others(tcp | udp, inet:port_number(), inet:socket()) ->
    {others, [inode()]} | {error, unproven}.
others(Proto, Port, Claim) ->
    maybe
        {ok, Own} ?= inode(Claim),
        {ok, Inodes} ?= listed(Proto, Port, Own, ?READS),
        {others, lists:delete(Own, lists:usort(Inodes))}
    else
        unproven ->
            ok = inet:close(Claim),
            {error, unproven}
    end.

%% The sockets on a port, `Own` among them.
-spec listed(tcp | udp, inet:port_number(), inode(), non_neg_integer()) ->
    {ok, [inode()]} | unproven.
listed(_Proto, _Port, _Own, 0) ->
    unproven;
listed(Proto, Port, Own, Reads) ->
    maybe
        {ok, Inodes} ?= inodes(Proto, Port),
        case lists:member(Own, Inodes) of
            true -> {ok, Inodes};
            false -> listed(Proto, Port, Own, Reads - 1)
        end
    end.

-spec inode(inet:socket()) -> {ok, inode()} | unproven.
inode(Socket) ->
    maybe
        {ok, Fd} ?= inet:getfd(Socket),
        {ok, "socket:[" ++ Inode} ?=
            file:read_link(filename:join([proc(), "fd", integer_to_list(Fd)])),
        {ok, list_to_integer(lists:droplast(Inode))}
    else
        _ -> unproven
    end.

%% Every socket that holds `Port`, at whatever address: for TCP the listening
%% ones. A system without IPv6 has no table for it.
-spec inodes(tcp | udp, inet:port_number()) -> {ok, [inode()]} | unproven.
inodes(Proto, Port) ->
    Table = filename:join([proc(), "net", Proto]),
    Ipv6 =
        case table(Proto, Port, Table ++ "6", []) of
            {ok, Inodes} -> Inodes;
            {error, _} -> []
        end,
    case table(Proto, Port, Table, Ipv6) of
        {ok, _} = Listed -> Listed;
        {error, _} -> unproven
    end.

%% The sockets of one table, in front of `Rest`.
-spec table(tcp | udp, inet:port_number(), file:filename(), [inode()]) ->
    {ok, [inode()]} | {error, file:posix() | badarg | system_limit}.
table(Proto, Port, Name, Rest) ->
    maybe
        {ok, File} ?= file:open(Name, [read, raw, binary | read_ahead(Proto)]),
        _Header = file:read_line(File),
        Inodes = entries(Proto, Port, File, Rest),
        ok = file:close(File),
        {ok, Inodes}
    end.

%% A UDP table is read to its end, in few large reads: the kernel looks for
%% the place to go on from the start each time. Of a TCP one only the front is
%% wanted, and to fill a large read the kernel goes through all connections.
-spec read_ahead(tcp | udp) -> [read_ahead].
read_ahead(udp) -> [read_ahead];
read_ahead(tcp) -> [].

%% A TCP table begins with the listening sockets (and, on kernels before 4.4,
%% the handshakes under way on each). Every connection of the machine follows,
%% the ones in TIME_WAIT included, and is not read.
-spec entries(tcp | udp, inet:port_number(), file:io_device(), [inode()]) -> [inode()].
entries(Proto, Port, File, Rest) ->
    case file:read_line(File) of
        {ok, Line} ->
            case entry(Line) of
                {State, Port, Inode} when Proto =:= udp; State =:= ?LISTENING ->
                    [Inode | entries(Proto, Port, File, Rest)];
                {State, _Port, _Inode} when
                    Proto =:= udp; State =:= ?LISTENING; State =:= ?HANDSHAKE
                ->
                    entries(Proto, Port, File, Rest);
                {_State, _Port, _Inode} ->
                    Rest
            end;
        eof ->
            Rest
    end.

%% `0: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 52671 ...`
-spec entry(binary()) -> {State :: binary(), inet:port_number(), inode()}.
entry(Line) ->
    [_Slot, Local, _Remote, State, _Queues, _Timer, _Retransmits, _User, _Timeout, Inode | _] =
        binary:split(Line, ~" ", [global, trim_all]),
    [_Address, Port] = binary:split(Local, ~":"),
    {State, binary_to_integer(Port, 16), binary_to_integer(Inode)}.

%% Where the kernel shows this program its sockets. Common Test builds let a
%% test set another directory, to cover a system that shows none.
-spec proc() -> file:filename().
-ifdef(COMMON_TEST).
proc() -> persistent_term:get({?MODULE, proc}, "/proc/self").
-else.
proc() -> "/proc/self".
-endif.
