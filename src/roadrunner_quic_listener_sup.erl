-module(roadrunner_quic_listener_sup).
-moduledoc false.

%% A SO_REUSEPORT pool of `roadrunner_quic_listener`s sharing one connection-id
%% registry. This is the drop-in for the dep's `quic_listener_sup`: the seam in
%% `roadrunner_listener` starts it with `start_link/2`, reads a listener back
%% with `get_listeners/1`, and tears it down with `stop/1`.
%%
%% `pool_size + 1` listeners (the `+1` is the primary, matching the dep) all
%% bind the SAME concrete port with `SO_REUSEPORT`, so the kernel fans inbound
%% datagrams across them and demux parallelizes across cores. The caller hands
%% in a concrete port (`roadrunner_listener` claims one before calling, because
%% binding port 0 on each listener would hand out a different ephemeral port);
%% reuseport is enabled only when there is more than one listener, or when the
%% caller wants the port shared (`reuseport` in pool_opts).
%%
%% The shared registry is created here, so it is owned by this supervisor
%% process and OUTLIVES any single listener: a crashed listener is restarted
%% (one_for_one) with the same child spec, i.e. the same table, and a datagram
%% that fans out to a different listener still routes to the owning connection.
%% Each listener registers + monitors only the connections it spawns, so the
%% per-listener cleanup stays correct over the shared table.
%%
%% Each listener links the connections it spawns, so `stop/1` takes them down
%% with the pool. A graceful drain therefore closes the pool's accept gate
%% first (`accept_gate` in pool_opts) so no new connection starts, lets the
%% open ones finish through the h3 owner, and only then stops the pool. The Version
%% Negotiation trigger, anti-amplification, and the handshake all live in the
%% listener and connection; this module is only the pool wiring.

-behaviour(supervisor).

-export([start_link/2, get_listeners/1, stop/1]).
-export([init/1]).
%% Exported for eunit coverage of the pure pool-options translation.
-export([listener_opts/5]).

-export_type([pool_opts/0]).

%% Default transport parameters advertised to clients. Only initial_max_streams_
%% bidi is carried in pool_opts today (from the listener's http3 opts); the rest
%% are fixed defaults pending the flow-control opt wiring. They mirror the conn
%% layer's own limits (the 30s idle matches the connection idle timeout).
%% disable_active_migration is deliberately absent: the connection follows a
%% client to a new address (RFC 9000 §9), so clients may migrate.
-define(DEFAULT_INITIAL_MAX_DATA, 1048576).
-define(DEFAULT_INITIAL_MAX_STREAM_DATA, 262144).
-define(DEFAULT_INITIAL_MAX_STREAMS_UNI, 100).
-define(DEFAULT_MAX_IDLE_TIMEOUT, 30000).

-type pool_opts() :: #{
    cert := binary(),
    signer := roadrunner_quic_tls_auth:signer(),
    cert_chain := [binary()],
    %% See `t:roadrunner_quic_listener:opts/0`.
    cert_store => roadrunner_quic_cert:store(),
    alpn := [binary(), ...],
    max_streams_bidi := non_neg_integer(),
    connection_handler := fun((pid()) -> {ok, pid()} | {error, term()}),
    pool_size := non_neg_integer(),
    %% The max_idle_timeout transport parameter, in ms (RFC 9000 §10.1).
    max_idle_timeout => pos_integer(),
    ip => inet:ip_address(),
    ipv6_v6only => boolean(),
    %% Share the port with other servers, even with a single listener.
    reuseport => boolean(),
    %% When a request stream's receive credit is granted back
    %% (`roadrunner_quic:consumed/3`): as its owner takes each chunk in (the
    %% default), or as a reader that pulls the body reads it.
    stream_credit => on_receipt | on_read,
    %% How long what waits for the client's flow-control credit may, and the
    %% error code its stream is reset with then; `infinity` by default
    %% (`roadrunner_quic_conn_state:settings/9`).
    send_stall => roadrunner_quic_conn_state:send_stall(),
    %% How long a client may acknowledge nothing of what is in flight before
    %% its connection closes; `infinity` by default.
    send_timeout => pos_integer() | infinity,
    %% Shared by every listener in the pool (see
    %% `roadrunner_quic_listener:accept_gate()`).
    accept_gate => roadrunner_quic_listener:accept_gate(),
    %% How many handshakes the listeners may start together in a period for clients
    %% whose address is not validated (`t:roadrunner_quic_listener:opts/0`).
    max_unvalidated => {non_neg_integer(), Period :: pos_integer()},
    dropped_datagrams => atomics:atomics_ref(),
    %% See `t:roadrunner_quic_listener:opts/0`.
    conn_opts => roadrunner_quic_connection:opts(),
    %% The secret the pool's stateless reset and address validation token
    %% keys derive from (at least 32 bytes, `roadrunner_quic_cid_registry:new/1`).
    %% Unset, a random one is drawn per pool, so a restarted pool can neither
    %% reset the connections of the one before it nor accept its tokens.
    secret => roadrunner_secret:t(binary())
}.

%% =============================================================================
%% API
%% =============================================================================

-doc """
Start a pool of reuseport listeners on `Port` (a concrete port; the caller
resolves an ephemeral one first). Returns once every listener has bound, so a
bind failure surfaces synchronously as `{error, _}`.
""".
-spec start_link(inet:port_number(), pool_opts()) -> {ok, pid()} | {error, term()}.
start_link(Port, PoolOpts) ->
    supervisor:start_link(?MODULE, {Port, PoolOpts}).

-doc "The pool's listener pids (non-empty for a running pool, any answers get_port/1).".
-spec get_listeners(pid()) -> [pid()].
get_listeners(Sup) ->
    [
        Pid
     || {{listener, _N}, Pid, _Type, _Modules} <- supervisor:which_children(Sup), is_pid(Pid)
    ].

-doc """
Stop the pool, bringing the supervisor down (which terminates every listener,
freeing the shared port). Called by the pool's owner, the process that
`start_link`ed it: this unlinks first so the supervisor's shutdown exit does
not fell the owner, and returns once the supervisor is gone. First every
listener tells its clients their connections are going away, all at once
and within one deadline (`roadrunner_quic_listener:close_connections/1`),
rather than one listener after another as the supervisor stops them. A
pool already gone (killed, or past its restart intensity) took its
listeners and their connections with it: there is no one left to tell.
""".
-spec stop(pid()) -> ok.
stop(Sup) ->
    ok = roadrunner_quic_listener:close_connections(live_listeners(Sup)),
    Mon = monitor(process, Sup),
    true = unlink(Sup),
    _ = exit(Sup, shutdown),
    receive
        {'DOWN', Mon, process, Sup, _Reason} -> ok
    end.

%% The pool's listeners, or none once the pool is gone, before or during
%% the call.
-spec live_listeners(pid()) -> [pid()].
live_listeners(Sup) ->
    try
        get_listeners(Sup)
    catch
        exit:{_Reason, {gen_server, call, [Sup, which_children, _Timeout]}} -> []
    end.

%% =============================================================================
%% Supervisor
%% =============================================================================

-doc false.
-spec init({inet:port_number(), pool_opts()}) ->
    {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init({Port, #{pool_size := PoolSize} = PoolOpts}) ->
    %% The shared registry is created (and owned) here so it survives a listener
    %% crash. A restarted listener gets the same child spec, hence the same
    %% table and keys.
    Registry =
        case PoolOpts of
            #{secret := Secret} ->
                roadrunner_redact:with_secret(Secret, fun roadrunner_quic_cid_registry:new/1);
            #{} ->
                roadrunner_quic_cid_registry:new()
        end,
    Count = PoolSize + 1,
    ReusePort = Count > 1 orelse maps:get(reuseport, PoolOpts, false),
    Specs = [listener_spec(N, Port, PoolOpts, Registry, ReusePort) || N <- lists:seq(1, Count)],
    SupFlags = #{strategy => one_for_one, intensity => 10, period => 5},
    {ok, {SupFlags, Specs}}.

%% =============================================================================
%% Internal
%% =============================================================================

-spec listener_spec(
    pos_integer(),
    inet:port_number(),
    pool_opts(),
    roadrunner_quic_cid_registry:t(),
    boolean()
) -> supervisor:child_spec().
listener_spec(N, Port, PoolOpts, Registry, ReusePort) ->
    #{
        id => {listener, N},
        start =>
            {roadrunner_quic_listener, start_link, [
                listener_opts(N, Port, PoolOpts, Registry, ReusePort)
            ]},
        type => worker,
        restart => permanent,
        shutdown => 5000,
        modules => [roadrunner_quic_listener]
    }.

-doc false.
-spec listener_opts(
    pos_integer(), inet:port_number(), pool_opts(), roadrunner_quic_cid_registry:t(), boolean()
) -> roadrunner_quic_listener:opts().
listener_opts(N, Port, PoolOpts, Registry, ReusePort) ->
    #{
        cert := Cert,
        signer := Signer,
        cert_chain := CertChain,
        alpn := [Alpn | _],
        max_streams_bidi := MaxStreamsBidi,
        connection_handler := Handler,
        pool_size := PoolSize
    } = PoolOpts,
    MaxIdleTimeout = maps:get(max_idle_timeout, PoolOpts, ?DEFAULT_MAX_IDLE_TIMEOUT),
    Base = #{
        port => Port,
        %% The native listener takes the full chain leaf-first; pool_opts keeps
        %% the leaf and intermediates separate (the dep's split).
        cert_chain => [Cert | CertChain],
        signer => Signer,
        %% QUIC v1 negotiates a single ALPN; the listener carries the chosen one.
        alpn => Alpn,
        transport_params => transport_params(MaxStreamsBidi, MaxIdleTimeout),
        connection_handler => Handler,
        reuseport => ReusePort,
        registry => Registry,
        listeners => PoolSize + 1
    },
    %% Carry these through only when the pool was started with them, so a
    %% default pool is unchanged.
    Optional = [
        cert_store,
        ip,
        ipv6_v6only,
        stream_credit,
        send_stall,
        send_timeout,
        accept_gate,
        dropped_datagrams,
        conn_opts
    ],
    Opts = maps:merge(Base, maps:with(Optional, PoolOpts)),
    case PoolOpts of
        #{max_unvalidated := {Max, Period}} ->
            Opts#{max_unvalidated => {share(N, PoolSize + 1, Max), Period}};
        #{} ->
            Opts
    end.

%% Listener `N`'s part of what `Count` of them may have together: the parts add up
%% to `Max`, and none is more than one larger than another.
-spec share(pos_integer(), pos_integer(), non_neg_integer()) -> non_neg_integer().
share(N, Count, Max) ->
    (Max + Count - N) div Count.

-spec transport_params(non_neg_integer(), pos_integer()) ->
    roadrunner_quic_transport_params:params().
transport_params(MaxStreamsBidi, MaxIdleTimeout) ->
    roadrunner_quic_transport_params:new([
        {initial_max_data, ?DEFAULT_INITIAL_MAX_DATA},
        {initial_max_stream_data_bidi_local, ?DEFAULT_INITIAL_MAX_STREAM_DATA},
        {initial_max_stream_data_bidi_remote, ?DEFAULT_INITIAL_MAX_STREAM_DATA},
        {initial_max_stream_data_uni, ?DEFAULT_INITIAL_MAX_STREAM_DATA},
        {initial_max_streams_bidi, MaxStreamsBidi},
        {initial_max_streams_uni, ?DEFAULT_INITIAL_MAX_STREAMS_UNI},
        {max_idle_timeout, MaxIdleTimeout}
    ]).
