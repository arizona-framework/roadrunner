-module(bench_livery_server).
-moduledoc false.

-behaviour(ws_handler).

%% Bench-only: stands up Livery (https://github.com/benoitc/livery) as a
%% comparison server over h1, h2, h2c and h3. Compiled only under the `bench`
%% rebar3 profile (the dep is bench-profile-only), so it never touches the
%% `test` profile.
%%
%% Each scenario answers with the same status, headers and body as roadrunner's
%% fixture, and reads the prebuilt bodies those fixtures store in
%% `persistent_term`. Handlers use Livery's own API. The query and the
%% cookies are parsed with `uri_string:dissect_query/1` and
%% `roadrunner_cookie:parse/1`, as the fixtures count all pairs.

-export([start/3]).

%% `ws_handler` (livery's WebSocket lib), for `websocket_msg_throughput`.
-export([init/2, handle_in/2]).

-define(TEXT, {~"content-type", ~"text/plain"}).
-define(JSON, {~"content-type", ~"application/json"}).
-define(OCTETS, {~"content-type", ~"application/octet-stream"}).

-define(ETAG, ~"\"v1\"").

%% Scenarios that need data from the bench script pass it in the tuple forms.
-type scenario() ::
    atom()
    | {varied_paths_router, [binary()]}
    | {httparena_static, file:filename()}.

%% Start Livery for `Scenario` on an ephemeral port and return the bound port.
-spec start(h1 | h2 | h2c | h3, scenario(), file:filename() | undefined) ->
    {ok, inet:port_number()}.
start(Protocol, Scenario, CertDir) ->
    {ok, _} = application:ensure_all_started(livery),
    %% Their `-on_load` hooks store the shared response bodies.
    ok = code:ensure_modules_loaded([
        roadrunner_bench_json_handler,
        roadrunner_bench_large_handler,
        roadrunner_bench_gzip_handler,
        roadrunner_bench_streaming_handler,
        roadrunner_bench_small_chunks_handler
    ]),
    Listener = listener(Protocol, Scenario, CertDir),
    {ok, Service} = livery:start_service(maps:merge(Listener, app(Scenario))),
    #{} = Ports = livery:which_listeners(Service),
    %% The service is linked to its starter, a short-lived `peer:call/4` process.
    true = unlink(Service),
    [Port] = maps:get(wire(Protocol), Ports),
    {ok, Port}.

-spec wire(h1 | h2 | h2c | h3) -> h1 | h2 | h3.
wire(h2c) -> h2;
wire(Protocol) -> Protocol.

%% Limits as for the other servers: 10 acceptors over TCP, 60 s without traffic
%% over h1 and h3, and over h1 1M requests per connection, or 1000 for
%% `large_keepalive_session`.
-spec listener(h1 | h2 | h2c | h3, scenario(), file:filename() | undefined) -> map().
listener(h1, Scenario, _CertDir) ->
    MaxRequests =
        case Scenario of
            large_keepalive_session -> 1000;
            _ -> 1000000
        end,
    #{
        http => #{
            port => 0,
            acceptors => 10,
            idle_timeout => 60000,
            max_keepalive_requests => MaxRequests
        }
    };
listener(h2, _Scenario, CertDir) ->
    #{
        https => #{
            port => 0,
            acceptors => 10,
            cert => filename:join(CertDir, "cert.pem"),
            key => filename:join(CertDir, "key.pem")
        }
    };
listener(h2c, _Scenario, _CertDir) ->
    #{https => #{port => 0, acceptors => 10, transport => tcp}};
listener(h3, _Scenario, CertDir) ->
    {Cert, Key} = load_keypair(CertDir),
    #{http3 => #{port => 0, cert => Cert, key => Key, quic_opts => #{idle_timeout => 60000}}}.

%% The h3 listener takes the leaf cert as DER and the key as a decoded term.
-spec load_keypair(file:filename()) -> {binary(), term()}.
load_keypair(CertDir) ->
    {ok, CertPem} = file:read_file(filename:join(CertDir, "cert.pem")),
    [{_CertType, CertDer, _} | _] = public_key:pem_decode(CertPem),
    {ok, KeyPem} = file:read_file(filename:join(CertDir, "key.pem")),
    [{KeyType, KeyDer, _} | _] = public_key:pem_decode(KeyPem),
    {CertDer, public_key:der_decode(KeyType, KeyDer)}.

%% Scenarios where roadrunner runs a bare handler run one here too; the rest
%% go through each server's router.
-spec app(scenario()) -> map().
app(Scenario) when
    Scenario =:= hello;
    Scenario =:= headers_heavy;
    Scenario =:= multi_stream_h2;
    Scenario =:= pipelined_h1;
    Scenario =:= slow_client;
    Scenario =:= connection_storm;
    Scenario =:= large_keepalive_session;
    Scenario =:= accept_storm_burst;
    Scenario =:= tls_handshake_throughput
->
    #{handler => hello()};
app(Scenario) when
    Scenario =:= echo;
    Scenario =:= multi_request_body;
    Scenario =:= partial_body_drop;
    Scenario =:= chunked_request_body;
    Scenario =:= compressed_request_body
->
    routes([{~"/echo", fun echo/1}]);
app(Scenario) when Scenario =:= mixed_workload; Scenario =:= router_404_storm ->
    routes([{~"/", hello()}, {~"/json", json()}, {~"/large", large()}]);
app(Scenario) when Scenario =:= large_response; Scenario =:= head_method ->
    routes([{~"/large", large()}]);
app(Scenario) when Scenario =:= large_post_streaming; Scenario =:= large_post_h2 ->
    routes([{~"/drain", fun drain/1}]);
app(Scenario) when Scenario =:= url_with_qs; Scenario =:= path_with_unicode ->
    routes([{~"/qs", fun query/1}]);
app(json) ->
    routes([{~"/json", json()}]);
app(streaming_response) ->
    routes([{~"/streaming", chunks(roadrunner_bench_streaming_handler, 4)}]);
app(small_chunked_response) ->
    routes([{~"/small", chunks(roadrunner_bench_small_chunks_handler, 100)}]);
app(expect_100_continue) ->
    routes([{~"/echo", fun echo_after_continue/1}]);
app(post_4kb_form) ->
    routes([{~"/form", fun form/1}]);
app(gzip_response) ->
    (routes([{~"/gzip", stored(?JSON, roadrunner_bench_gzip_handler)}]))#{
        middleware => [{livery_compress, #{}}]
    };
app(server_sent_events) ->
    routes([{~"/sse", sse()}]);
app(websocket_msg_throughput) ->
    routes([{~"/ws", fun(Req) -> livery_ws:upgrade(Req, ?MODULE, #{}) end}]);
app(etag_304) ->
    routes([{~"/etag", fun etag/1}]);
app(cookies_heavy) ->
    routes([{~"/cookies", fun cookies/1}]);
app(cors_preflight) ->
    routes([{~"/api", cors()}]);
app(redirect_response) ->
    routes([{~"/redirect", redirect()}]);
app({httparena_static, Dir}) ->
    routes([{~"/static/*path", livery_static:handler(Dir)}]);
app({varied_paths_router, Paths}) ->
    routes([{Path, hello()} || Path <- Paths]).

%% Any method, like roadrunner's `{Path, Handler, State}` routes.
-spec routes([{binary(), livery_middleware:handler()}]) -> map().
routes(Routes) ->
    #{router => livery_router:compile([{'_', Path, Handler} || {Path, Handler} <- Routes])}.

-spec full([{binary(), binary()}], iodata()) -> livery_resp:resp().
full(Headers, Body) ->
    livery_resp:new(200, Headers, {full, Body}).

-spec count([term()]) -> livery_resp:resp().
count(Items) ->
    full([?TEXT], integer_to_binary(length(Items))).

-spec hello() -> livery_middleware:handler().
hello() ->
    fun(_Req) -> full([?TEXT], ~"alive\r\n") end.

%% The body `Fixture` stored in `persistent_term`, read on each request as the
%% fixture does.
-spec stored({binary(), binary()}, module()) -> livery_middleware:handler().
stored(ContentType, Fixture) ->
    fun(_Req) -> full([ContentType], persistent_term:get({Fixture, body})) end.

-spec json() -> livery_middleware:handler().
json() ->
    stored(?JSON, roadrunner_bench_json_handler).

-spec large() -> livery_middleware:handler().
large() ->
    stored(?OCTETS, roadrunner_bench_large_handler).

-spec echo(livery_req:req()) -> livery_resp:resp().
echo(Req) ->
    case livery_req:body(Req) of
        empty ->
            full([?OCTETS], ~"");
        {buffered, Body} ->
            full([?OCTETS], Body);
        {stream, Reader} ->
            case livery_body:read_all(Reader) of
                {ok, Body, _} -> full([?OCTETS], Body);
                {error, _, _} -> livery_resp:empty(400)
            end
    end.

%% The handler sends the interim 100.
-spec echo_after_continue(livery_req:req()) -> livery_resp:resp().
echo_after_continue(Req) ->
    ok = livery_req:inform(100, [], Req),
    echo(Req).

-spec form(livery_req:req()) -> livery_resp:resp().
form(Req) ->
    {ok, Pairs} = livery_ext:read_form(Req),
    count(Pairs).

-spec drain(livery_req:req()) -> livery_resp:resp().
drain(Req) ->
    {stream, Reader} = livery_req:body(Req),
    ok = drain_body(Reader),
    full([?TEXT], ~"ok").

-spec drain_body(livery_body:reader()) -> ok.
drain_body(Reader) ->
    case livery_body:read(Reader, 30000) of
        {ok, _Chunk, Reader2} -> drain_body(Reader2);
        {done, _} -> ok
    end.

-spec query(livery_req:req()) -> livery_resp:resp().
query(Req) ->
    count(uri_string:dissect_query(livery_req:query(Req))).

-spec cookies(livery_req:req()) -> livery_resp:resp().
cookies(Req) ->
    count(roadrunner_cookie:parse(livery_req:header(~"cookie", Req, ~""))).

-spec etag(livery_req:req()) -> livery_resp:resp().
etag(Req) ->
    case livery_req:header(~"if-none-match", Req) of
        ?ETAG -> livery_resp:new(304, [{~"etag", ?ETAG}], empty);
        _ -> full([?JSON, {~"etag", ?ETAG}], ~"{\"status\":\"ok\",\"data\":[1,2,3]}")
    end.

-spec cors() -> livery_middleware:handler().
cors() ->
    fun(_Req) ->
        livery_resp:new(
            204,
            [
                {~"access-control-allow-origin", ~"*"},
                {~"access-control-allow-methods", ~"GET, POST, PUT, DELETE, OPTIONS"},
                {~"access-control-allow-headers", ~"Content-Type, Authorization"},
                {~"access-control-max-age", ~"86400"}
            ],
            empty
        )
    end.

%% With `content-length: 0`, as roadrunner's fixture.
-spec redirect() -> livery_middleware:handler().
redirect() ->
    fun(_Req) ->
        livery_resp:redirect(302, ~"/target", [{~"content-length", ~"0"}])
    end.

%% `connection: close` because the loadgen reads the stream until EOF.
-spec sse() -> livery_middleware:handler().
sse() ->
    fun(_Req) ->
        livery_resp:sse(200, [{~"connection", ~"close"}], fun(Emit) ->
            lists:foreach(
                fun(N) -> ok = Emit(#{event => ~"tick", data => integer_to_binary(N)}) end,
                lists:seq(100, 1, -1)
            ),
            Emit({comment, ~"end"})
        end)
    end.

-spec chunks(module(), pos_integer()) -> livery_middleware:handler().
chunks(Fixture, Count) ->
    Chunk = persistent_term:get({Fixture, chunk}),
    fun(_Req) ->
        livery_resp:stream(200, [?OCTETS], fun(Send) ->
            lists:foreach(fun(_) -> ok = Send(Chunk) end, lists:seq(1, Count))
        end)
    end.

-spec init(map(), term()) -> {ok, no_state}.
init(_Req, _Opts) ->
    {ok, no_state}.

-spec handle_in(term(), no_state) ->
    {ok, no_state} | {reply, {text, iodata()}, no_state}.
handle_in({text, Payload}, State) ->
    {reply, {text, Payload}, State};
handle_in(_Frame, State) ->
    {ok, State}.
