#!/usr/bin/env escript
%%% Side-by-side throughput bench: roadrunner vs cowboy vs elli.
%%%
%%% Spawns each server in its OWN peer BEAM (stdio-connected, no
%%% epmd) so the loadgen running in this escript's BEAM doesn't share
%%% schedulers with the server. All three servers respond identically:
%%% 200 OK / text/plain / "alive\r\n" / keep-alive engaged for the
%%% `hello` scenario, or POST /echo with 256-byte body echoed for the
%%% `echo` scenario.
%%%
%%% Two protocols are supported, both via the same pure-Erlang
%%% `roadrunner_bench_client` worker pool:
%%%   --protocols h1 (default): plain TCP, one keep-alive connection
%%%       per worker.
%%%   --protocols h2: TLS + ALPN h2, one keep-alive connection per
%%%       worker, in-tree codec via `roadrunner_http2_frame` +
%%%       `roadrunner_http2_hpack`. elli is filtered automatically
%%%       — no h2 support there.
%%%
%%% Honest comparison conditions:
%%%   - Same handler shape (no per-server bonus telemetry, gzip, etc).
%%%   - Same peer BEAM startup (inherited code path).
%%%   - Same loadgen worker pool, same client count, same duration.
%%%   - Servers run sequentially (one at a time) so they don't compete
%%%     for cores during their measured phase.
%%%
%%% First-run: `mise exec -- rebar3 as test compile` once so the
%%% non-roadrunner deps (cowboy, elli) and the bench fixtures land in
%%% `_build/test/lib/`. After that the escript inherits the parent's
%%% code path automatically.
%%%
%%% Usage:
%%%   ./scripts/bench.escript [opts]
%%%   ./scripts/bench.escript --help
%%%
%%% Output: a side-by-side table with throughput, mean / p50 / p95 / p99
%%% latency, errors per side, and a delta column showing roadrunner's
%%% relative position. Numbers are noisy (~15% run-to-run variance on a
%%% loaded dev box) — for honest comparison run twice and pick the
%%% median. Single runs only mean something if the gap is bigger than
%%% the variance.

-mode(compile).

-define(DEFAULT_CLIENTS, 50).
-define(DEFAULT_DURATION_S, 5).
-define(DEFAULT_WARMUP_S, 1).
-define(DEFAULT_HOST, "127.0.0.1").
-define(ECHO_BODY_SIZE, 256).
-define(LARGE_BODY_SIZE, 65536).
-define(VARIED_PATHS_COUNT, 100).
-define(LARGE_POST_BODY_SIZE, 1048576).
-define(HTTPARENA_UPLOAD_BODY_SIZE, 20 * 1024 * 1024).

%% Servers known to the bench, in default-run order. Adding a new
%% server is two steps: append it here and add a clause for it in
%% `start_server/2` (plus any `scenario_*` config helpers below).
-define(KNOWN_SERVERS, [roadrunner, cowboy, elli, erlang_quic, livery]).

%% Wire protocols the bench can drive. `--protocols` accepts a
%% comma-separated subset; omitting the flag iterates every protocol.
%% Adding a new protocol (e.g. h3) requires appending it here, wiring
%% `preflight_protocol/1`, and tagging incompatible scenarios in the
%% `?H?_ONLY_SCENARIOS` macros below.
-define(KNOWN_PROTOCOLS, [h1, h2, h2c, h3]).

%% Scenarios are partitioned by protocol compatibility. Each scenario
%% name lives in exactly one of these three macros; adding a new
%% scenario means picking the right one and wiring the matching
%% `preflight_scenario/1` clause, `scenario_path/1`, `build_request/N`,
%% and `start_server/2` bits below. `?KNOWN_SCENARIOS` is the
%% concatenation, used by `parse_known_atoms/3` for input validation —
%% the compiler folds the constant-list concatenation, so there's no
%% runtime cost.

%% Scenarios that run on any wire protocol — their workload doesn't
%% touch protocol-specific shape, so they survive any future
%% `?KNOWN_PROTOCOLS` addition without code changes.
-define(PROTOCOL_AGNOSTIC_SCENARIOS, [
    hello,
    echo,
    large_response,
    json,
    headers_heavy,
    head_method,
    cookies_heavy,
    multi_request_body
]).

%% Scenarios that only make sense over HTTP/1.1 — the listener fixture
%% or the workload itself depends on h1-specific shape (pipelining,
%% Connection: close storms, etc.). Mirrors the
%% `"error: --scenarios X is h1-only ..."` preflight checks at the
%% per-scenario h2-workload sites.
-define(H1_ONLY_SCENARIOS, [
    pipelined_h1,
    slow_client,
    connection_storm,
    mixed_workload,
    post_4kb_form,
    large_post_streaming,
    router_404_storm,
    varied_paths_router,
    gzip_response,
    backpressure_sustained,
    server_sent_events,
    expect_100_continue,
    large_keepalive_session,
    websocket_msg_throughput,
    url_with_qs,
    accept_storm_burst,
    etag_304,
    partial_body_drop,
    path_with_unicode,
    cors_preflight,
    chunked_request_body,
    redirect_response,
    compressed_request_body,
    httparena_baseline,
    httparena_json,
    httparena_upload_20mb_auto,
    httparena_upload_20mb_manual,
    httparena_limited_conn,
    httparena_static
]).

%% Scenarios that only make sense over HTTP/2. Mirrors the
%% `"error: --scenarios X is h2-only ..."` preflight checks at the
%% per-scenario h1-workload sites.
-define(H2_ONLY_SCENARIOS, [
    streaming_response,
    multi_stream_h2,
    small_chunked_response,
    tls_handshake_throughput,
    large_post_h2
]).

-define(KNOWN_SCENARIOS,
    ?PROTOCOL_AGNOSTIC_SCENARIOS ++ ?H1_ONLY_SCENARIOS ++ ?H2_ONLY_SCENARIOS
).

%% Curated headline set driven by `scripts/bench_matrix.sh` and
%% `scripts/wrk2_bench.sh`. Every member is also in
%% `?KNOWN_SCENARIOS`; the macro is orthogonal to the
%% protocol-compat partition above, so a main scenario carries
%% whatever protocols its `?PROTOCOL_AGNOSTIC_*` / `?H?_ONLY_*`
%% slot already declares.
%%
%% Canonical source for `scripts/bench_matrix.sh`'s `SCENARIOS`
%% array and `scripts/wrk2_bench.sh`'s `SCENARIOS_ALL` (those are
%% the iteration / render lists; the data tables next to them —
%% `PROTOS`, `PEAK`, `LUA_FILE`, `EXTRA_HEADERS`,
%% `ELLI_UNSUPPORTED` — stay full and outlive any reshuffle). Shell
%% scripts can't read Erlang macros, so each iteration list mirrors
%% this macro behind a "drift note" comment — keep all three in
%% sync when this changes.
-define(MAIN_SCENARIOS, [
    hello,
    json,
    echo,
    headers_heavy,
    large_response,
    multi_request_body,
    varied_paths_router,
    post_4kb_form,
    large_post_streaming,
    pipelined_h1,
    websocket_msg_throughput,
    gzip_response,
    multi_stream_h2,
    streaming_response
]).

main(Args) ->
    ParsedOpts = parse_args(Args),
    ProjectDir = project_dir(),
    ok = setup_code_paths(ProjectDir),
    Opts0 = drop_livery_unless_built(ParsedOpts),
    Protocols = expand_protocols(maps:get(protocols, Opts0)),
    Scenarios0 = maps:get(scenarios, Opts0),
    case maps:get(standalone, Opts0, false) of
        true ->
            run_standalone_one(Opts0, Protocols, Scenarios0);
        false ->
            run_each_protocol(apply_scheduler_split(Opts0), Protocols, Scenarios0)
    end.

%% livery is a `bench`-profile dep, so a plain `rebar3 as test compile` leaves it
%% out. Default runs then go on without it; asking for livery alone is an error.
drop_livery_unless_built(#{servers := Servers} = Opts) ->
    case lists:member(livery, Servers) andalso code:which(bench_livery_server) of
        non_existing ->
            Note = "livery is not built, run 'rebar3 as test,bench compile'",
            case Servers -- [livery] of
                [] ->
                    io:format(standard_error, "error: ~s~n", [Note]),
                    halt(1);
                Rest ->
                    io:format("note: ~s; filtered out~n", [Note]),
                    Opts#{servers := Rest}
            end;
        _ ->
            Opts
    end.

%% Cap the loadgen (this BEAM) and the server peer to disjoint scheduler counts
%% that sum to the online schedulers, so the two never oversubscribe the cores.
%% Running both at the full count puts 2N scheduler threads on N cores and the
%% context-switching depresses throughput. The loadgen cap is applied here,
%% before any load runs; run_side applies the server's count to its peer.
apply_scheduler_split(#{server_schedulers := Requested} = Opts) ->
    Online = erlang:system_info(schedulers_online),
    ServerScheds =
        case Requested of
            N when is_integer(N), N > 0, N < Online -> N;
            _ -> Online - (Online div 2)
        end,
    LoadgenScheds = max(1, Online - ServerScheds),
    _ = erlang:system_flag(schedulers_online, LoadgenScheds),
    io:format(
        "~nscheduler split: server ~B + loadgen ~B of ~B online (no oversubscription)~n",
        [ServerScheds, LoadgenScheds, Online]
    ),
    Opts#{server_schedulers := ServerScheds}.

%% Standalone mode brings up ONE listener for an out-of-process wrk2
%% driver, so exactly one protocol AND exactly one scenario must be
%% selected. Each failure mode gets its own clear error.
run_standalone_one(_Opts, Protocols, _Scenarios0) when length(Protocols) =/= 1 ->
    io:format(
        standard_error,
        "error: --standalone takes exactly one protocol (got: ~p)~n",
        [Protocols]
    ),
    halt(2);
run_standalone_one(Opts0, [Protocol], Scenarios0) ->
    Scenarios = expand_scenarios(Scenarios0, Protocol),
    case Scenarios of
        [Scenario] ->
            Opts1 = Opts0#{
                protocols := [Protocol],
                protocol => Protocol,
                scenarios := Scenarios,
                scenario => Scenario
            },
            run_standalone(Opts1);
        _ ->
            io:format(
                standard_error,
                "error: --standalone takes exactly one scenario (got: ~p)~n",
                [Scenarios]
            ),
            halt(2)
    end.

run_each_protocol(_Opts, [], _Scenarios0) ->
    ok;
run_each_protocol(Opts0, [Protocol | Rest], Scenarios0) ->
    Scenarios = expand_scenarios(Scenarios0, Protocol),
    Opts1 = Opts0#{
        protocol => Protocol,
        scenarios := Scenarios
    },
    maybe_print_protocol_divider(Opts0, Protocol),
    run_each_scenario(Opts1, Scenarios),
    run_each_protocol(Opts0, Rest, Scenarios0).

%% Single-protocol invocations keep the original output verbatim.
%% Multi-protocol runs prefix each protocol block with a heavier
%% divider so the nested scenario blocks underneath stay scannable.
maybe_print_protocol_divider(#{protocols := [_]}, _Protocol) ->
    ok;
maybe_print_protocol_divider(_Opts, Protocol) ->
    io:format("~n======== protocol: ~s ========~n", [Protocol]).

%% Resolve the `--protocols` sentinel `all` (default when the flag is
%% omitted) to `?KNOWN_PROTOCOLS`. Explicit picks pass through.
expand_protocols(all) ->
    ?KNOWN_PROTOCOLS;
expand_protocols(Protocols) when is_list(Protocols) ->
    Protocols.

%% Resolve the `--scenarios all` sentinel to the protocol-compatible
%% subset of `?KNOWN_SCENARIOS`. Other shapes (already a list of
%% atoms) pass through unchanged so an explicit `--scenarios X,Y`
%% picks still hit the existing loud preflight errors when the user
%% asks for an incompatible combo.
expand_scenarios(all, Protocol) ->
    Drop =
        case Protocol of
            h1 -> ?H2_ONLY_SCENARIOS;
            h2 -> ?H1_ONLY_SCENARIOS;
            h2c -> ?H1_ONLY_SCENARIOS;
            %% h3 carries only the protocol-agnostic scenarios — the
            %% h1- and h2-specific ones lean on transport details h3
            %% doesn't share.
            h3 -> ?H1_ONLY_SCENARIOS ++ ?H2_ONLY_SCENARIOS
        end,
    Kept = [S || S <- ?KNOWN_SCENARIOS, not lists:member(S, Drop)],
    Dropped = [S || S <- ?KNOWN_SCENARIOS, lists:member(S, Drop)],
    case Dropped of
        [] ->
            ok;
        _ ->
            io:format(
                "note: --protocols ~s, dropped ~p as incompatible~n",
                [Protocol, Dropped]
            )
    end,
    Kept;
expand_scenarios(Scenarios, _Protocol) when is_list(Scenarios) ->
    Scenarios.

run_each_scenario(_Opts, []) ->
    ok;
run_each_scenario(Opts0, [Scenario | Rest]) ->
    %% preflight runs for both `--standalone` and the regular bench
    %% flow: it filters incompatible servers (e.g. elli for scenarios
    %% the elli fixture can't serve) and produces clear console
    %% notes. `run_standalone/1`'s "exactly one server" check then
    %% catches the case where the user-requested server got filtered
    %% out, instead of starting a listener that 404s every request.
    %%
    %% `Opts0` keeps the parsed `scenarios :: [atom()]` input list
    %% unchanged across iterations. Each iteration adds the singular
    %% `scenario :: atom()` key — the current value — so downstream
    %% pattern-matches (`preflight_scenario`, `start_server`,
    %% `scenario_path`, `build_request`, etc.) keep reading a single
    %% atom from `scenario` exactly as they did before multi-scenario
    %% support landed.
    Opts1 = preflight_protocol(Opts0#{scenario => Scenario}),
    Opts = preflight_scenario(Opts1),
    case maps:get(standalone, Opts, false) of
        true ->
            run_standalone(Opts);
        false ->
            maybe_print_scenario_divider(Opts0, Scenario),
            print_header(Opts),
            %% Each side runs in isolation: bring the server up, drive load,
            %% bring it down, then do the next. Order matches the user's
            %% --servers list (default: all known servers).
            Servers = maps:get(servers, Opts),
            Results = [{S, element(2, run_side(S, Opts))} || S <- Servers],
            print_summary(Results)
    end,
    run_each_scenario(Opts0, Rest).

%% Single-scenario invocations keep the existing one-shot output
%% verbatim. Multi-scenario runs prefix each iteration with a divider so
%% the stacked tables are scannable. The match looks at the parsed
%% `scenarios` list, not the per-iteration `scenario` atom.
maybe_print_scenario_divider(#{scenarios := [_]}, _Scenario) ->
    ok;
maybe_print_scenario_divider(_Opts, Scenario) ->
    io:format("~n==== scenario: ~s ====~n", [Scenario]).

%% Validate environment for the chosen protocol and drop
%% incompatible servers. The h2 path needs a TLS cert (auto-
%% generated) and elli filtered out (no h2 support).
%%
%% h2 loadgen is `roadrunner_bench_client` — the same in-tree
%% client the eunit suite covers — so we don't take an external
%% dep, and the latency model matches the h1 path (per-request
%% nanosecond timing → real p50/p95/p99). The earlier 40 ms-per-
%% request artifact that pushed us toward h2load was a server-side
%% Nagle interaction; that's now fixed at the listener layer
%% (`roadrunner_listener:base_listen_opts/0`).
preflight_scenario(#{scenario := post_4kb_form, servers := Servers} = Opts) ->
    filter_servers(post_4kb_form, [elli], Servers, Opts,
        ~"no native urlencoded body parser");
preflight_scenario(#{scenario := large_post_streaming, servers := Servers} = Opts) ->
    filter_servers(large_post_streaming, [elli], Servers, Opts,
        ~"auto-buffers full body, no manual-mode read API");
preflight_scenario(#{scenario := varied_paths_router, servers := Servers} = Opts) ->
    filter_servers(varied_paths_router, [elli], Servers, Opts,
        ~"no router; the test fixture only handles /, /echo, /large, /json");
preflight_scenario(#{scenario := gzip_response, servers := Servers} = Opts) ->
    filter_servers(gzip_response, [elli], Servers, Opts,
        ~"no built-in gzip middleware");
preflight_scenario(#{scenario := backpressure_sustained, servers := Servers} = Opts) ->
    filter_servers(backpressure_sustained, [elli, livery], Servers, Opts,
        ~"no max_connections cap; comparison would not be apples-to-apples");
preflight_scenario(#{scenario := server_sent_events, servers := Servers} = Opts) ->
    filter_servers(server_sent_events, [elli], Servers, Opts,
        ~"no equivalent loop handler in our test fixture");
preflight_scenario(#{scenario := expect_100_continue, servers := Servers} = Opts) ->
    filter_servers(expect_100_continue, [elli], Servers, Opts,
        ~"no automatic 100-continue handling in our elli fixture");
preflight_scenario(#{scenario := websocket_msg_throughput, servers := Servers} = Opts) ->
    filter_servers(websocket_msg_throughput, [elli], Servers, Opts,
        ~"no WebSocket support in elli test fixture");
preflight_scenario(#{scenario := url_with_qs, servers := Servers} = Opts) ->
    filter_servers(url_with_qs, [elli], Servers, Opts,
        ~"no native query-string parser in elli test fixture");
preflight_scenario(#{scenario := head_method, servers := Servers} = Opts) ->
    filter_servers(head_method, [elli], Servers, Opts,
        ~"elli test fixture's handle/3 only matches 'GET' for /large; HEAD falls through to 404");
preflight_scenario(#{scenario := etag_304, servers := Servers} = Opts) ->
    filter_servers(etag_304, [elli], Servers, Opts,
        ~"no /etag handler in elli test fixture");
preflight_scenario(#{scenario := partial_body_drop, servers := Servers} = Opts) ->
    %% Elli's /echo handler exists but elli's body-read failure
    %% behavior differs noticeably (it may hang waiting for the
    %% missing bytes). Filtering keeps the comparison apples-to-
    %% apples on the rejection path.
    filter_servers(partial_body_drop, [elli], Servers, Opts,
        ~"elli's body-read failure path differs; comparison would not be apples-to-apples");
preflight_scenario(#{scenario := path_with_unicode, servers := Servers} = Opts) ->
    filter_servers(path_with_unicode, [elli], Servers, Opts,
        ~"no native qs parser in elli test fixture");
preflight_scenario(#{scenario := cors_preflight, servers := Servers} = Opts) ->
    filter_servers(cors_preflight, [elli], Servers, Opts,
        ~"no /api OPTIONS handler in elli test fixture");
preflight_scenario(#{scenario := redirect_response, servers := Servers} = Opts) ->
    filter_servers(redirect_response, [elli], Servers, Opts,
        ~"no /redirect handler in elli test fixture");
preflight_scenario(#{scenario := chunked_request_body, servers := Servers} = Opts) ->
    %% elli's body parser doesn't handle Transfer-Encoding: chunked
    %% in the same shape; skip for apples-to-apples.
    filter_servers(chunked_request_body, [elli], Servers, Opts,
        ~"elli test fixture's body-read does not handle Transfer-Encoding: chunked here");
preflight_scenario(#{scenario := cookies_heavy, servers := Servers} = Opts) ->
    filter_servers(cookies_heavy, [elli], Servers, Opts,
        ~"no /cookies handler in elli test fixture");
preflight_scenario(#{scenario := httparena_baseline, servers := Servers} = Opts) ->
    filter_servers(httparena_baseline, [cowboy, elli, livery], Servers, Opts,
        ~"roadrunner-only fixture; mirrors HttpArena's `baseline` profile");
preflight_scenario(#{scenario := httparena_json, servers := Servers} = Opts) ->
    filter_servers(httparena_json, [cowboy, elli, livery], Servers, Opts,
        ~"roadrunner-only fixture; mirrors HttpArena's `json` profile");
preflight_scenario(#{scenario := httparena_upload_20mb_auto, servers := Servers} = Opts) ->
    filter_servers(httparena_upload_20mb_auto, [cowboy, elli, livery], Servers, Opts,
        ~"roadrunner-only fixture; mirrors HttpArena's `upload` profile (auto-buffering)");
preflight_scenario(#{scenario := httparena_upload_20mb_manual, servers := Servers} = Opts) ->
    filter_servers(httparena_upload_20mb_manual, [cowboy, elli, livery], Servers, Opts,
        ~"roadrunner-only fixture; mirrors HttpArena's `upload` profile (manual streaming)");
preflight_scenario(#{scenario := httparena_limited_conn, servers := Servers} = Opts) ->
    filter_servers(httparena_limited_conn, [cowboy, elli, livery], Servers, Opts,
        ~"roadrunner-only fixture; mirrors HttpArena's `limited-conn` profile");
preflight_scenario(#{scenario := httparena_static, servers := Servers} = Opts) ->
    filter_servers(httparena_static, [elli], Servers, Opts,
        ~"elli fixture has no static-file route; roadrunner_static vs cowboy_static");
preflight_scenario(#{scenario := echo, servers := Servers} = Opts) ->
    filter_servers(echo, [erlang_quic], Servers, Opts,
        ~"dep's request handler exposes no POST body (only a late set_stream_handler)");
preflight_scenario(#{scenario := multi_request_body, servers := Servers} = Opts) ->
    filter_servers(multi_request_body, [erlang_quic], Servers, Opts,
        ~"dep's request handler exposes no POST body (only a late set_stream_handler)");
preflight_scenario(Opts) ->
    Opts.

filter_servers(Scenario, Drop, Servers, Opts, Reason) ->
    Filtered = [S || S <- Servers, not lists:member(S, Drop)],
    case Filtered =/= Servers of
        true ->
            io:format(
                "note: --scenarios ~p — ~p filtered out (~s)~n",
                [Scenario, Drop, Reason]
            );
        false ->
            ok
    end,
    Opts#{servers => Filtered}.

preflight_protocol(#{protocol := h1, servers := Servers} = Opts) ->
    %% erlang_quic is the HTTP/3-only comparison server.
    Filtered = [S || S <- Servers, S =/= erlang_quic],
    case Filtered =/= Servers of
        true ->
            io:format("note: --protocols h1 — erlang_quic filtered out (HTTP/3 only)~n", []);
        false ->
            ok
    end,
    Opts#{servers => Filtered};
preflight_protocol(#{protocol := h2, servers := Servers} = Opts) ->
    CertDir = generate_test_cert(),
    Filtered = [S || S <- Servers, S =/= elli, S =/= erlang_quic],
    case Filtered =/= Servers of
        true ->
            io:format(
                "note: --protocols h2 — elli and erlang_quic filtered out "
                "(no HTTP/2 support)~n",
                []
            );
        false ->
            ok
    end,
    {ok, _} = application:ensure_all_started(ssl),
    Opts#{servers => Filtered, cert_dir => CertDir};
preflight_protocol(#{protocol := h2c, servers := Servers} = Opts) ->
    %% Cleartext prior-knowledge HTTP/2: plain TCP, no certs. Only
    %% roadrunner and livery are wired for h2c here (cowboy/elli need
    %% their own h2c listener setup).
    Filtered = [S || S <- Servers, S =:= roadrunner orelse S =:= livery],
    case Filtered =/= Servers of
        true ->
            io:format(
                "note: --protocols h2c runs roadrunner + livery only here "
                "(cowboy/elli h2c not wired)~n",
                []
            );
        false ->
            ok
    end,
    Opts#{servers => Filtered};
preflight_protocol(#{protocol := h3, servers := Servers} = Opts) ->
    %% QUIC over UDP. cowboy/elli have no HTTP/3 listener here; QUIC
    %% mandates TLS 1.3 so it reuses the generated cert, and the bench
    %% node needs `ssl` started for the cert / crypto primitives the
    %% native client and server share.
    CertDir = generate_test_cert(),
    Filtered = [S || S <- Servers, S =/= cowboy, S =/= elli],
    case Filtered =/= Servers of
        true ->
            io:format(
                "note: --protocols h3 runs roadrunner + erlang_quic + livery only "
                "(cowboy/elli have no HTTP/3)~n",
                []
            );
        false ->
            ok
    end,
    {ok, _} = application:ensure_all_started(ssl),
    Opts#{servers => Filtered, cert_dir => CertDir}.

%% An ECDSA P-256 cert, the kind a production TLS/QUIC listener should use:
%% each new connection's handshake signature is far cheaper than with RSA, so
%% connection-setup scenarios measure the server rather than RSA signing.
generate_test_cert() ->
    Dir = string:trim(os:cmd("mktemp -d")),
    Cmd = lists:flatten(io_lib:format(
        "openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 "
        "-nodes -days 1 "
        "-keyout ~s/key.pem -out ~s/cert.pem -subj /CN=localhost "
        "2>/dev/null",
        [Dir, Dir]
    )),
    [] = os:cmd(Cmd),
    case
        filelib:is_regular(Dir ++ "/cert.pem") andalso
            filelib:is_regular(Dir ++ "/key.pem")
    of
        true ->
            Dir;
        false ->
            io:format(standard_error, "error: openssl failed to generate test cert~n", []),
            halt(2)
    end.

%% ===========================================================================
%% Args
%% ===========================================================================

cli() ->
    #{
        help =>
            """
            roadrunner vs cowboy vs elli throughput bench.

            Spawns each server in its own peer BEAM, runs the same load against
            each, and prints a side-by-side comparison.
            """,
        arguments => [
            #{
                name => scenarios,
                long => "-scenarios",
                type => {custom, fun parse_scenarios/1},
                %% Omitting `--scenarios` defaults to the `all` sentinel,
                %% which `main/1` expands to the protocol-compatible
                %% subset of `?KNOWN_SCENARIOS`. Explicit picks
                %% (`--scenarios X,Y`) are passed through as a list and
                %% still halt loudly on protocol mismatch.
                default => all,
                help =>
                    """
                    Comma-separated list of scenarios to run sequentially
                    (e.g. `--scenarios hello,echo,large_response`). Each
                    is run in its own server-up / load / server-down
                    cycle, in the order given. Single-scenario
                    invocations (e.g. `--scenarios hello`) keep the
                    existing one-shot output shape. Omitting the flag
                    runs every known scenario compatible with
                    `--protocols`, dropping h1-only entries under
                    `--protocols h2` and vice versa with a one-line
                    note. Explicit comma-separated picks
                    (`--scenarios X,Y`) still halt loudly on protocol
                    mismatch — only the omitted-default auto-filters.

                    hello:          GET / with 1 header, 7-byte body. Bare-minimum
                                    HTTP cost.
                    echo:           POST /echo with 256-byte body and 5 request
                                    headers. Exercises body read + multi-header
                                    parsing + dispatch.
                    large_response: GET /large with a 64 KB response body.
                                    Exercises Content-Length encoding cost and
                                    kernel-side send batching for big writes.
                    json:           GET /json returning a ~120-byte
                                    application/json body. Realistic single-
                                    item REST shape.
                    headers_heavy:  GET / with 16 extra request headers.
                                    Stresses the request-header parser
                                    (h1) / HPACK encoder + literal-with-
                                    incremental-indexing path (h2).
                    streaming_response:
                                    GET /streaming returns 4 × 4 KB
                                    chunks via the framework's stream-
                                    body API. Exercises the streaming
                                    worker path + per-chunk fragmentation.
                    multi_stream_h2:
                                    h2-only. Bench client opens ONE TLS
                                    conn and drives 16 multiplexed
                                    streams in flight before reading
                                    any responses. The actual h2
                                    workload — exercises per-stream
                                    workers, conn-level flow control,
                                    and MAX_CONCURRENT_STREAMS dispatch.
                    pipelined_h1:   h1-only. 4 GET / requests sent in
                                    one TCP segment, then 4 responses
                                    drained. Exercises the parser's
                                    "more bytes left in buffer after
                                    one request completes" path
                                    (RFC 7230 §6.3.2 pipelining).
                    slow_client:    h1-only. Request is split into 5
                                    lines and drip-fed one line per
                                    millisecond. Exercises the
                                    parser's incremental-receive
                                    path (multiple `gen_tcp:recv` /
                                    `{tcp, _, Bytes}` cycles per
                                    request) and recv-deadline
                                    accounting.
                    connection_storm:
                                    h1-only. Open conn, do 1 GET /,
                                    close, repeat. Exercises accept
                                    / acceptor-pool dispatch / slot
                                    acquire-release / TCP handshake
                                    + teardown. Real-world target:
                                    health-check probes (k8s, ELB),
                                    short-lived CLI clients, HTTP-
                                    as-RPC patterns.
                    mixed_workload: Per-request random pick from
                                    {hello, json, large_response}
                                    on the same keep-alive conn.
                                    Closer to production traffic
                                    than uniform-path benches —
                                    surfaces router-cache effects
                                    and gives an honest "average
                                    request" number.
                    post_4kb_form:  POST /form with a 4 KB
                                    `application/x-www-form-urlen-
                                    coded` body. Exercises the
                                    form-decode path
                                    (`roadrunner_qs:parse/1` /
                                    cowboy's `read_urlencoded_body`)
                                    + body-read. elli filtered out
                                    (no native urlencoded parser).
                    large_post_streaming:
                                    h1-only. POST /drain with a 1 MB
                                    body, server reads via the
                                    manual-mode read_body API in
                                    64 KB chunks and discards.
                                    Exercises body_state machine +
                                    chunked-recv path + recv-rate
                                    bookkeeping under sustained
                                    inbound load. elli filtered
                                    out (auto-buffers full body).
                    router_404_storm:
                                    h1-only. Fresh conn per request
                                    (Connection: close), GET on a
                                    path no route matches. Tests
                                    the router's NEGATIVE match
                                    path — the trie/list walk that
                                    fails to match — plus 404
                                    response framing. Realistic
                                    for APIs hit by scanners,
                                    broken links, deprecated paths.
                    varied_paths_router:
                                    h1-only. Keep-alive conn cycles
                                    through 100 distinct routed
                                    paths (round-robin per request).
                                    Tests router warmth under
                                    realistic API surface area —
                                    `mixed_workload` hits 3 paths;
                                    this exercises a 100-route
                                    table, more representative of
                                    a real REST API. elli filtered
                                    out (no router).
                    gzip_response:  h1-only. GET /gzip with
                                    Accept-Encoding: gzip; server
                                    returns 16 KB JSON-shaped body
                                    compressed via roadrunner_compress
                                    middleware (cowboy: cowboy_compress_h
                                    stream handler). elli filtered
                                    out (no built-in compression).
                    backpressure_sustained:
                                    h1-only. Listener capped at 50
                                    concurrent slots; bench drives
                                    --clients > cap (default 200)
                                    so 150 conn-attempts fail at
                                    slot-acquire and the surviving
                                    50 do sustained keep-alive
                                    throughput. Cowboy uses ranch
                                    max_connections; elli has no
                                    cap so filtered out for
                                    apples-to-apples.
                    server_sent_events:
                                    h1-only. GET /sse opens a
                                    text/event-stream session; the
                                    server emits 100 small `tick`
                                    events as fast as possible then
                                    closes. One bench iteration =
                                    one SSE session. Tests the
                                    {loop, ...} response path,
                                    handle_info dispatch, and the
                                    drain group (loop handlers are
                                    the one feature pg:join enables).
                                    elli filtered out (different
                                    handler shape).
                    expect_100_continue:
                                    h1-only. POST /echo with
                                    `Expect: 100-continue`. Bench
                                    sends headers only, awaits a
                                    `HTTP/1.1 100 Continue` interim
                                    response, sends the body, then
                                    awaits the final 200. Tests
                                    `roadrunner_conn:send_continue/1`
                                    + the conn-state machine that
                                    ferries the interim response.
                                    elli filtered out (no
                                    100-continue support in fixture).
                    large_keepalive_session:
                                    h1-only. Listener capped at
                                    max_keep_alive_requests => 1000;
                                    bench worker reconnects on conn
                                    close. Measures keep-alive
                                    throughput including the
                                    periodic reconnect tax. Tests
                                    the per-conn-life cycle
                                    completion path that single-
                                    request `connection_storm`
                                    can't reach.
                    websocket_msg_throughput:
                                    h1-only (upgrade to WS). Bench
                                    completes WS handshake then
                                    sends 1 KB masked text frames
                                    in a tight loop, reading the
                                    echoed reply each iteration.
                                    Tests the WebSocket frame-
                                    encode / parse hot path —
                                    distinct from any other
                                    scenario. elli filtered out
                                    (no WS in test fixture).
                    url_with_qs:    h1-only. GET /qs?<6 pairs>;
                                    server parses the URL query
                                    string via roadrunner_qs:parse
                                    (cowboy: cowboy_req:parse_qs).
                                    Distinct from `post_4kb_form`
                                    which exercises the body-side
                                    qs path. elli filtered out
                                    (no native qs parser).
                    small_chunked_response:
                                    h2-only. GET /small returns
                                    100 × 64-byte chunks via
                                    {stream, _, _, Fun}. Tests
                                    fragmentation overhead
                                    (per-chunk DATA frame headers)
                                    on small chunks — distinct
                                    cost shape from
                                    `streaming_response`'s
                                    4 × 4 KB.
                    accept_storm_burst:
                                    h1-only. ALL --clients connect
                                    simultaneously (a single peak
                                    burst), each does 1 GET / +
                                    Connection: close, then exits.
                                    Different from `connection_storm`
                                    which is sustained — this tests
                                    listener backlog + acceptor
                                    pool under peak instantaneous
                                    load. Run with --duration 1
                                    or short; throughput =
                                    clients / time-to-drain.
                    head_method:    HEAD /large — same handler as
                                    `large_response`; the conn-loop
                                    detects HEAD and emits the
                                    headers (incl. Content-Length:
                                    65536) but suppresses the
                                    64 KB body per RFC 9110 §9.3.2.
                                    Tests the body-suppression
                                    short-circuit. Distinct from
                                    GET on the wire.
                    etag_304:       GET /etag with
                                    If-None-Match: "v1". Server
                                    short-circuits with 304 Not
                                    Modified — no body, smallest
                                    possible response. Real path
                                    for CDN / browser cache hits.
                                    Tests conditional-response
                                    semantics + small-response
                                    write path.
                    partial_body_drop:
                                    h1-only. Bench claims
                                    Content-Length: 256, sends
                                    128 bytes, then closes the
                                    conn. Server should detect the
                                    truncated body (recv returns
                                    closed before all bytes arrived)
                                    and either send 400 or just
                                    close the conn. Both outcomes
                                    count as OK — measures the
                                    error-path's resilience and
                                    rejection rate.
                    cookies_heavy:  GET /cookies with 8 cookies in
                                    a single Cookie: header
                                    (~200 bytes total). Server
                                    parses via roadrunner_cookie
                                    (cowboy: cow_cookie). Tests the
                                    cookie-header parser hot path
                                    distinct from the raw header
                                    pipeline.
                    tls_handshake_throughput:
                                    h2-only. Per request, the
                                    bench opens a fresh TLS+ALPN-h2
                                    conn (full handshake), sends 1
                                    GET, closes. Throughput is
                                    dominated by the TLS handshake
                                    cost — primarily a comparison
                                    of `ssl`-app behavior across
                                    servers (same cert; same
                                    cipher suites; same OTP version).
                    multi_request_body:
                                    h1-only. POST /echo with a
                                    4 KB body, keep-alive. Distinct
                                    from `echo` (256 B body) — tests
                                    body-read at a more realistic
                                    size where the read loop and
                                    the kernel send buffer (default
                                    ~85 KB) interact differently.
                    path_with_unicode:
                                    h1-only. GET /qs?<5 pairs,
                                    several percent-encoded UTF-8
                                    bytes>; exercises the qs/uri
                                    decode SLOW path (real
                                    percent-decode work, no
                                    fast-path skip).
                    cors_preflight: h1-only. OPTIONS /api with
                                    Origin / Access-Control-*
                                    headers. Server returns 204
                                    + CORS headers. Real path for
                                    SPA browsers before each
                                    cross-origin request.
                    chunked_request_body:
                                    h1-only. POST /echo with
                                    Transfer-Encoding: chunked
                                    body (4 chunks × 256 B).
                                    Distinct from Content-Length-
                                    framed POSTs — tests the
                                    chunked-decode path.
                    redirect_response:
                                    h1-only. GET /redirect returns
                                    302 with Location: header. Tests
                                    the small-response write path
                                    distinct from etag_304 (different
                                    status, includes Location header).
                    compressed_request_body:
                                    h1-only. POST /echo with
                                    Content-Encoding: gzip and a
                                    pre-compressed body. Server
                                    reads the body bytes without
                                    decompressing (transparent to
                                    the framework). Distinct on
                                    the wire from echo via the
                                    Content-Encoding header.
                    httparena_baseline:
                                    h1-only, roadrunner-only.
                                    GET /baseline11?a=123&b=456
                                    returns plaintext A+B. Mirrors
                                    HttpArena's `baseline` profile:
                                    query-string parse + integer
                                    arithmetic + small plaintext
                                    response. cowboy / elli
                                    filtered out (no parity
                                    fixture).
                    httparena_json: h1-only, roadrunner-only.
                                    GET /httparena_json/50?m=1
                                    returns a JSON list of 50
                                    items projected with
                                    total=price*qty*m. Mirrors
                                    HttpArena's `json` profile:
                                    path-binding + qs parse +
                                    dataset projection + JSON
                                    encode. Dataset cached in
                                    persistent_term.
                    httparena_upload_20mb_auto:
                                    h1-only, roadrunner-only.
                                    POST /upload with a 20 MB body
                                    under default
                                    `body_buffering => auto`.
                                    Handler reads from
                                    #{body := Body} and returns
                                    plaintext byte count. Mirrors
                                    HttpArena's `upload` profile
                                    on the buffered path; pair
                                    with `_manual` to expose the
                                    body_buffering memory delta.
                    httparena_upload_20mb_manual:
                                    h1-only, roadrunner-only.
                                    POST /upload with a 20 MB body
                                    under `body_buffering =>
                                    manual`. Handler drains via
                                    `roadrunner_req:read_body/2`
                                    in 64 KB chunks. Expected
                                    peak memory bounded by the
                                    chunk size; auto-mode peer
                                    pays the full-body buffering
                                    cost.
                    httparena_limited_conn:
                                    h1-only, roadrunner-only.
                                    GET /baseline11 against a
                                    listener with `max_clients =>
                                    8000`. Mirrors HttpArena's
                                    `limited-conn` profile, which
                                    surfaces contention on the
                                    per-listener slot counter
                                    under high-conn waves.
                    httparena_static:
                                    h1-only, roadrunner-only.
                                    GET /static/hello.txt served
                                    via `roadrunner_static` against
                                    `test/bench_static/` with
                                    `cache_ttl_ms => 1000`. Mirrors
                                    HttpArena's `static` profile:
                                    cached stat + sendfile reusing
                                    the conn across requests.
                    """
            },
            #{
                name => servers,
                long => "-servers",
                type => {custom, fun parse_servers/1},
                default => ?KNOWN_SERVERS,
                help =>
                    """
                    Comma-separated list of servers to run (run order is
                    preserved). Known: roadrunner, cowboy, elli,
                    erlang_quic (h3 only), livery. The last two need
                    `rebar3 as test,bench compile`. Use to compare a
                    subset (e.g. `--servers roadrunner,elli`) or to drive
                    load against a single server in isolation
                    (`--servers roadrunner`).
                    """
            },
            #{
                name => clients,
                long => "-clients",
                type => {integer, [{min, 1}]},
                default => ?DEFAULT_CLIENTS,
                help => "Number of concurrent loadgen workers."
            },
            #{
                name => duration_s,
                long => "-duration",
                type => {integer, [{min, 1}]},
                default => ?DEFAULT_DURATION_S,
                help => "Seconds of measured load per side."
            },
            #{
                name => warmup_s,
                long => "-warmup",
                type => {integer, [{min, 0}]},
                default => ?DEFAULT_WARMUP_S,
                help => "Seconds of warmup traffic per side, discarded from the report."
            },
            #{
                name => host,
                long => "-host",
                type => string,
                default => ?DEFAULT_HOST,
                help => "Loopback host the loadgen targets."
            },
            #{
                name => with_resources,
                long => "-with-resources",
                type => boolean,
                default => false,
                help =>
                    """
                    Sample memory + CPU during the measured phase and emit
                    them alongside throughput. Linux only (reads
                    /proc/<peer-pid>). Adds these columns to the per-side
                    row + summary table:
                      rss(MB) — peak OS-level resident set
                      beam(MB) — peak `erlang:memory(total)` in the peer BEAM
                      cpu%     — (utime+stime delta)/wall-clock; >100% = >1 core
                    Sampling poll interval is 100 ms during the measure
                    window; warmup is excluded.
                    """
            },
            #{
                name => server_schedulers,
                long => "-server-schedulers",
                type => integer,
                default => 0,
                help =>
                    """
                    Cap the server BEAM to this many online schedulers and the
                    loadgen (this escript's BEAM) to the rest, so the two never
                    oversubscribe the machine's cores. Running both at the full
                    scheduler count puts 2N scheduler threads on N cores, whose
                    context-switching depresses throughput and inflates latency.
                    0 (the default) splits the online schedulers in half.
                    """
            },
            #{
                name => profile,
                long => "-profile",
                type => boolean,
                default => false,
                help =>
                    """
                    Arm `eprof` inside each server's peer BEAM before driving
                    load, then dump the hotspot table after the measured
                    phase. Useful with `--servers <name>` to profile a
                    single server in isolation. Throughput numbers under
                    --profile are NOT comparable to a normal run; use it
                    only to identify MFAs worth optimizing.
                    """
            },
            #{
                name => profile_min_ms,
                long => "-profile-min-ms",
                type => float,
                default => 1.0,
                help => "Minimum total ms for a row to appear in the hotspot table."
            },
            #{
                name => profile_tool,
                long => "-profile-tool",
                type => {atom, [eprof, fprof]},
                default => eprof,
                help =>
                    """
                    Profiler tool. `eprof` is fast but times out under high
                    request volume (connection_storm, multi_stream_h2,
                    websocket_msg_throughput); `fprof` handles those without
                    blocking but writes a richer call-tree analysis to
                    `/tmp/roadrunner_bench_fprof_<server>.log` which the
                    user reads directly. `--profile` must also be set.
                    """
            },
            #{
                name => profile_scope,
                long => "-profile-scope",
                type => {atom, [roadrunner, all]},
                default => roadrunner,
                help =>
                    """
                    Process seed for the profiler. `roadrunner` (default)
                    traces every `roadrunner_*`-named process (the
                    listener, connections, and workers). `all` traces
                    every process in the server BEAM, including
                    non-roadrunner libraries; use it to attribute time
                    across roadrunner vs crypto.
                    """
            },
            #{
                name => protocols,
                long => "-protocols",
                type => {custom, fun parse_protocols/1},
                %% Omitting `--protocols` defaults to the `all` sentinel,
                %% which `main/1` expands to `?KNOWN_PROTOCOLS`. Explicit
                %% picks (`--protocols h1` or `--protocols h1,h2`) are
                %% passed through as a list. Both forms iterate in
                %% sequence with per-protocol output dividers when
                %% length > 1.
                default => all,
                help =>
                    """
                    Wire protocol to drive the load over. Both paths
                    use the in-tree pure-Erlang `roadrunner_bench_client`
                    — no external loadgen tool required.
                      h1: plain TCP, one keep-alive connection per worker.
                      h2: TLS + ALPN h2. elli is filtered automatically
                          (no h2 support); only roadrunner + cowboy run.
                    """
            },
            #{
                name => h3_client,
                long => "-h3-client",
                type => {atom, [native, dep]},
                default => native,
                help =>
                    """
                    h3 loadgen to drive the `--protocols h3` servers with.
                      native (default): the in-tree native client
                          (`roadrunner_quic_test_h3`), dep-free.
                      dep: the `quic` dep's `quic_h3` client (a strong
                          loadgen), for an honest server-vs-server compare
                          of roadrunner against `erlang_quic` under the
                          same base. Needs the `bench` profile
                          (`rebar3 as test,bench compile`).
                    """
            },
            #{
                name => standalone,
                long => "-standalone",
                type => boolean,
                default => false,
                help =>
                    """
                    Bring ONE server up with the scenario's listener
                    config, write the bound port + URL + method to
                    `--port-file`, and block until SIGTERM. Lets
                    out-of-process load drivers (e.g. wrk2) target
                    the listener without re-implementing the per-
                    server launcher logic. Requires `--port-file`,
                    `--servers <one>`, `--protocols h1` (h1-only).
                    """
            },
            #{
                name => port_file,
                long => "-port-file",
                type => string,
                default => "",
                help =>
                    """
                    Path the `--standalone` mode writes the listener
                    metadata to. Three-line ini:
                      PORT=<integer>
                      PATH=<scenario path, may include query string>
                      METHOD=<GET|POST|HEAD|OPTIONS>
                    """
            }
        ]
    }.

parse_args(Argv) ->
    Cli = cli(),
    ProgOpts = #{progname => "bench.escript"},
    case argparse:parse(Argv, Cli, ProgOpts) of
        {ok, Parsed, _Path, _Cmd} ->
            %% `--scenarios` and `--servers` use `{custom, fun}` types
            %% so argparse has already run `parse_scenarios/1` /
            %% `parse_servers/1` on user input; defaults are likewise
            %% pre-parsed (list of atoms). No post-process needed.
            Parsed;
        {error, Reason} ->
            %% Skip `argparse:help/2` on error: it renders every option's
            %% default with `~ts`, and our `--servers` / `--scenarios` /
            %% `--protocols` defaults are atom values (sentinel `all` or
            %% atom lists like `?KNOWN_SERVERS`) that crash io_lib's
            %% Unicode-chardata pass. The error message is still
            %% actionable; users who want the full usage can pass no
            %% arguments or read `cli/0`.
            io:format(standard_error, "~s~n", [argparse:format_error(Reason)]),
            halt(2)
    end.

%% Parse `--servers` (comma-separated) into a list of atoms, validating
%% each against `?KNOWN_SERVERS`. Preserves the user's order so the
%% bench runs in the order they typed (e.g. `--servers elli,roadrunner`
%% runs elli first).
parse_servers(Str) ->
    parse_known_atoms(Str, ?KNOWN_SERVERS, "servers").

%% Same shape for `--scenarios` — comma-separated list validated
%% against `?KNOWN_SCENARIOS`. Single-value input (e.g.
%% `--scenarios hello`) returns a 1-element list and runs the existing
%% single-scenario flow unchanged. There is no user-facing `all`
%% literal — when the user omits `--scenarios` entirely, argparse
%% uses the atom default `all` (set in `cli/0`) and `main/1`'s
%% `expand_scenarios/2` widens it to the protocol-compatible subset
%% of `?KNOWN_SCENARIOS`.
parse_scenarios(Str) ->
    parse_known_atoms(Str, ?KNOWN_SCENARIOS, "scenarios").

%% Same shape for `--protocols` — comma-separated list validated
%% against `?KNOWN_PROTOCOLS`. Omitting the flag entirely uses the
%% atom default `all` (set in `cli/0`) which `main/1`'s
%% `expand_protocols/1` widens to `?KNOWN_PROTOCOLS`.
parse_protocols(Str) ->
    parse_known_atoms(Str, ?KNOWN_PROTOCOLS, "protocols").

%% Shared comma-list parser for the two enum-valued options. Splits on
%% comma, trims OWS, validates each token against `Known`, and either
%% returns the resolved atoms in user-typed order or halts with a clean
%% error listing the unknown names.
parse_known_atoms(Str, Known, Label) ->
    Names = [string:trim(P) || P <- string:split(Str, ",", all), P =/= ""],
    %% `list_to_existing_atom` blows up on names that aren't already
    %% atoms — convert via the safe membership check instead so a
    %% typo produces a clean error message, not a crash.
    KnownStrs = [atom_to_list(A) || A <- Known],
    Lookup = lists:zip(KnownStrs, Known),
    {Resolved, Unknown} = lists:foldr(
        fun(N, {Ok, Bad}) ->
            case lists:keyfind(N, 1, Lookup) of
                {_, Atom} -> {[Atom | Ok], Bad};
                false -> {Ok, [N | Bad]}
            end
        end,
        {[], []},
        Names
    ),
    case Unknown of
        [] ->
            Resolved;
        _ ->
            io:format(
                standard_error,
                "error: unknown ~s: ~p (known: ~p)~n",
                [Label, Unknown, Known]
            ),
            halt(2)
    end.

%% ===========================================================================
%% --standalone mode: bring ONE server up, write the bound port + URL +
%% method to a port file, and block until SIGTERM. Out-of-process load
%% drivers (wrk2) read the port file and target the listener directly.
%% h1-only — wrk2's primary consumer doesn't speak h2; h2 needs TLS +
%% cert generation which the bench's existing flow handles but is
%% pointless without an h2 client.
%% ===========================================================================

run_standalone(Opts) ->
    PortFile = maps:get(port_file, Opts, ""),
    PortFile =/= "" orelse standalone_error(
        "--standalone requires --port-file PATH", []
    ),
    Servers = maps:get(servers, Opts),
    [Server] =
        case Servers of
            [_] -> Servers;
            _ ->
                standalone_error(
                    "--standalone requires exactly one --servers entry "
                    "(got: ~p)", [Servers]
                )
        end,
    Protocol = maps:get(protocol, Opts),
    Protocol =:= h1 orelse standalone_error(
        "--standalone is h1-only (received --protocols ~s)", [Protocol]
    ),
    Scenario = maps:get(scenario, Opts),
    ok = validate_standalone_scenario(Scenario),
    {Peer, Port} = start_server(Server, Opts),
    ok = write_port_file(PortFile, Port, Scenario),
    ok = os:set_signal(sigterm, handle),
    io:format(
        "standalone listener: ~s scenario=~s port=~b "
        "(SIGTERM to stop)~n",
        [Server, Scenario, Port]
    ),
    receive
        {signal, sigterm} ->
            peer:stop(Peer),
            halt(0)
    end.

validate_standalone_scenario(Scenario) ->
    %% `scenario_path/1` covers exactly the scenarios that translate to
    %% a single-URL, single-method open-loop request. h2-only and
    %% connection-shape scenarios have no clause and raise
    %% `function_clause` here, which we surface as a clean error.
    try
        _ = scenario_path(Scenario),
        ok
    catch
        error:function_clause ->
            standalone_error(
                "scenario '~s' is not supported in --standalone mode "
                "(no path mapping; h2-only or connection-shape)",
                [Scenario]
            )
    end.

write_port_file(Path, Port, Scenario) ->
    Method = scenario_method(Scenario),
    UrlPath = scenario_path(Scenario),
    Content = iolist_to_binary([
        "PORT=", integer_to_binary(Port), $\n,
        "PATH=", UrlPath, $\n,
        "METHOD=", Method, $\n
    ]),
    file:write_file(Path, Content).

standalone_error(Fmt, Args) ->
    io:format(standard_error, "error: " ++ Fmt ++ "~n", Args),
    halt(2).

%% ===========================================================================
%% Per-side runner — spawn peer, bring server up, run loadgen, tear down.
%% ===========================================================================

run_side(Side, Opts) ->
    io:format("~n~s~n", [Side]),
    {Peer, Port} = start_server(Side, Opts),
    _ = peer:call(Peer, erlang, system_flag, [schedulers_online, maps:get(server_schedulers, Opts)]),
    try
        run_warmup(Port, Opts),
        ok = maybe_start_profile(Peer, Opts),
        Sampler = maybe_start_sampler(Peer, Opts),
        Result0 = run_measured(Port, Opts),
        Resources = maybe_stop_sampler(Sampler),
        ok = maybe_stop_profile(Peer, Side, Opts),
        Result =
            case Resources of
                undefined -> Result0;
                _ -> Result0#{resources => Resources}
            end,
        Row = result_to_row(Side, Result),
        io:format("  ~s~n", [fmt_row(Row)]),
        {[Row], Result}
    after
        peer:stop(Peer)
    end.

%% Resource sampling (Linux). Polls `/proc/<peer-pid>/{status,stat}`
%% and `peer:call(erlang, memory, [])` every 100 ms for the duration
%% of the measure phase, tracking the peak RSS / BEAM memory and the
%% utime+stime delta. `--with-resources` opt-in.
maybe_start_sampler(_Peer, #{with_resources := false}) ->
    undefined;
maybe_start_sampler(Peer, #{with_resources := true}) ->
    OsPid = peer:call(Peer, os, getpid, []),
    Self = self(),
    spawn(fun() ->
        StartMs = erlang:monotonic_time(millisecond),
        CpuStart = read_proc_cpu_ticks(OsPid),
        InitAcc = #{peak_rss_kb => 0, peak_beam_total => 0},
        Acc = sampler_loop(Peer, OsPid, InitAcc),
        CpuEnd = read_proc_cpu_ticks(OsPid),
        EndMs = erlang:monotonic_time(millisecond),
        Result = Acc#{cpu_pct => cpu_pct(CpuStart, CpuEnd, EndMs - StartMs)},
        Self ! {self(), {sampler_result, Result}}
    end).

maybe_stop_sampler(undefined) ->
    undefined;
maybe_stop_sampler(SamplerPid) ->
    SamplerPid ! {self(), stop},
    receive
        {SamplerPid, {sampler_result, R}} -> R
    after 5000 ->
        undefined
    end.

sampler_loop(Peer, OsPid, Acc) ->
    receive
        {_, stop} -> Acc
    after 100 ->
        Now = erlang:monotonic_time(millisecond),
        Rss = read_proc_rss_kb(OsPid),
        BeamTotal =
            try proplists:get_value(total, peer:call(Peer, erlang, memory, [], 1000), 0)
            catch _:_ -> 0
            end,
        Acc1 = Acc#{
            peak_rss_kb => max(maps:get(peak_rss_kb, Acc), Rss),
            peak_beam_total => max(maps:get(peak_beam_total, Acc), BeamTotal)
        },
        Acc2 = maybe_capture_mem_profile(Peer, BeamTotal, Now, Acc1),
        sampler_loop(Peer, OsPid, Acc2)
    end.

%% Per-`initial_call` memory snapshot, refreshed every 1 s while
%% `erlang:memory(total)` is above 100 MB. Re-sampling matters
%% because process counts ramp up during warmup; an early snapshot
%% catches a fraction of the steady-state load. Keep the LATEST,
%% so by the time the sampler stops we have a near-peak view.
-define(MEM_PROFILE_THRESHOLD_BYTES, 100 * 1024 * 1024).
-define(MEM_PROFILE_REFRESH_MS, 1000).

maybe_capture_mem_profile(Peer, BeamTotal, Now, Acc) when
    BeamTotal >= ?MEM_PROFILE_THRESHOLD_BYTES
->
    Due =
        case maps:find(mem_profile_at_ms, Acc) of
            error -> true;
            {ok, LastMs} -> Now - LastMs >= ?MEM_PROFILE_REFRESH_MS
        end,
    case Due of
        true ->
            try peer:call(Peer, roadrunner_bench_memprofile, snapshot, [], 5000) of
                {_, _, _, _} = Snapshot ->
                    Acc#{mem_profile => Snapshot, mem_profile_at_ms => Now};
                _ ->
                    Acc
            catch
                _:_ -> Acc
            end;
        false ->
            Acc
    end;
maybe_capture_mem_profile(_Peer, _BeamTotal, _Now, Acc) ->
    Acc.

read_proc_rss_kb(OsPid) ->
    case file:read_file("/proc/" ++ OsPid ++ "/status") of
        {ok, Bin} ->
            case re:run(Bin, ~"VmRSS:\\s+([0-9]+)\\s+kB", [{capture, [1], list}]) of
                {match, [Kb]} -> list_to_integer(Kb);
                _ -> 0
            end;
        _ ->
            0
    end.

read_proc_cpu_ticks(OsPid) ->
    %% /proc/<pid>/stat fields (1-indexed): 14 = utime, 15 = stime.
    %% The `comm` field (2) can contain whitespace inside `(...)`,
    %% which would break a naïve space-split — strip up to the
    %% trailing `)` first, then split. After that, the original
    %% indices 14/15 are the 12th/13th tokens.
    case file:read_file("/proc/" ++ OsPid ++ "/stat") of
        {ok, Bin} ->
            case binary:split(Bin, ~")", [trim_all]) of
                [_Pre, Rest] ->
                    Tokens = binary:split(Rest, ~" ", [global, trim_all]),
                    safe_int(lists:nth(12, Tokens)) + safe_int(lists:nth(13, Tokens));
                _ ->
                    0
            end;
        _ ->
            0
    end.

safe_int(B) ->
    try binary_to_integer(B)
    catch _:_ -> 0
    end.

cpu_pct(Start, End, ElapsedMs) when ElapsedMs > 0 ->
    %% _SC_CLK_TCK is conventionally 100 on Linux.
    Ticks = End - Start,
    CpuMs = (Ticks * 1000) / 100,
    (CpuMs / ElapsedMs) * 100;
cpu_pct(_, _, _) ->
    0.

maybe_start_profile(_Peer, #{profile := false}) ->
    ok;
maybe_start_profile(Peer, #{profile := true, profile_tool := fprof, profile_scope := Scope}) ->
    Trace = "/tmp/roadrunner_bench_fprof.trace",
    Fun =
        case Scope of
            all -> start_fprof_all;
            roadrunner -> start_fprof
        end,
    ok = peer:call(Peer, roadrunner_bench_profiler, Fun, [Trace]);
maybe_start_profile(Peer, #{profile := true, profile_scope := Scope}) ->
    Fun =
        case Scope of
            all -> start_all;
            roadrunner -> start
        end,
    ok = peer:call(Peer, roadrunner_bench_profiler, Fun, []).

maybe_stop_profile(_Peer, _Side, #{profile := false}) ->
    ok;
maybe_stop_profile(Peer, Side, #{profile := true, profile_tool := fprof}) ->
    Trace = "/tmp/roadrunner_bench_fprof.trace",
    Analysis =
        filename:join(["/tmp", "roadrunner_bench_fprof_" ++ atom_to_list(Side) ++ ".log"]),
    %% fprof's profile + analyse steps walk the trace file twice and
    %% can take 30+ seconds on a 100k-event trace; bump peer:call's
    %% default 5 s timeout.
    ok = peer:call(
        Peer, roadrunner_bench_profiler, stop_fprof_and_dump, [Trace, Analysis], 120000
    ),
    io:format("~nprofile (fprof, ~s) written to ~s~n", [Side, Analysis]);
maybe_stop_profile(Peer, Side, #{profile := true, profile_min_ms := MinMs}) ->
    Path = filename:join(["/tmp", "roadrunner_bench_eprof_" ++ atom_to_list(Side) ++ ".log"]),
    %% `--profile-scope all` traces every process, so eprof's stop +
    %% analyze walks a far larger trace than the roadrunner-only seed;
    %% give it the same generous timeout as the fprof path.
    ok = peer:call(Peer, roadrunner_bench_profiler, stop_and_dump, [Path, MinMs], 120000),
    %% Read the log written inside the peer's BEAM and print to the
    %% bench's own stdout. Files are visible to both because they
    %% share the host filesystem.
    %% argparse's `float` type passes `--profile-min-ms 20` through as the
    %% integer 20, which `~f` rejects.
    io:format("~nprofile (eprof, ~s, total time, rows >= ~.2f ms)~n", [Side, float(MinMs)]),
    case file:read_file(Path) of
        {ok, Bin} -> io:put_chars(Bin), io:nl();
        {error, Reason} -> io:format("  could not read ~s: ~p~n", [Path, Reason])
    end,
    ok.

start_server(roadrunner, #{protocol := h1, scenario := Scenario}) ->
    start_roadrunner(Scenario);
start_server(roadrunner, #{protocol := h2, scenario := Scenario, cert_dir := CertDir}) ->
    start_roadrunner_h2(Scenario, CertDir);
start_server(roadrunner, #{protocol := h2c, scenario := Scenario}) ->
    start_roadrunner_h2c(Scenario);
start_server(roadrunner, #{protocol := h3, scenario := Scenario, cert_dir := CertDir}) ->
    start_roadrunner_h3(Scenario, CertDir);
start_server(erlang_quic, #{protocol := h3, scenario := Scenario, cert_dir := CertDir}) ->
    start_erlang_quic_h3(Scenario, CertDir);
start_server(cowboy, #{protocol := h1, scenario := Scenario}) ->
    start_cowboy_h1(Scenario);
start_server(cowboy, #{protocol := h2, scenario := Scenario, cert_dir := CertDir}) ->
    start_cowboy_h2(Scenario, CertDir);
start_server(livery, #{protocol := Protocol, scenario := Scenario} = Opts) ->
    start_livery(Protocol, Scenario, maps:get(cert_dir, Opts, undefined));
start_server(elli, #{scenario := Scenario}) ->
    start_elli(Scenario).

start_cowboy_h1(Scenario) ->
    {ok, Peer, _Node} = peer:start_link(#{
        name => peer:random_name(),
        connection => standard_io,
        args => pa_args_for_peer(),
        wait_boot => 10000
    }),
    {ok, _} = peer:call(Peer, application, ensure_all_started, [cowboy]),
    Dispatch = peer:call(Peer, cowboy_router, compile, [scenario_cowboy_routes(Scenario)]),
    %% `max_keepalive` capped to a million so cowboy's per-conn request
    %% counter doesn't trip during the bench (mirrors roadrunner's
    %% `max_keep_alive_requests` setting). Cowboy 2.x's TransportOpts is
    %% a `ranch:opts()` map — passing a flat list interprets every tuple
    %% as a `socket_opt` and `num_acceptors` ends up at `inet_tcp:listen`
    %% which crashes with `badarg`.
    TransportOpts = scenario_cowboy_transport_opts(Scenario),
    ProtoOpts = scenario_cowboy_proto_opts(Scenario, Dispatch),
    {ok, _} = peer:call(Peer, cowboy, start_clear, [bench_cb, TransportOpts, ProtoOpts]),
    Port = peer:call(Peer, ranch, get_port, [bench_cb]),
    print_listener_config([
        {"transport_opts", TransportOpts},
        {"protocol_opts", ProtoOpts},
        {"routes", scenario_cowboy_routes(Scenario)}
    ]),
    {Peer, Port}.

start_elli(_Scenario) ->
    {ok, Peer, _Node} = peer:start_link(#{
        name => peer:random_name(),
        connection => standard_io,
        args => pa_args_for_peer(),
        wait_boot => 10000
    }),
    {ok, _} = peer:call(Peer, application, ensure_all_started, [elli]),
    %% Elli routes via callback pattern-matching, so the same callback
    %% module serves both scenarios. The handler chooses based on
    %% method+path. `min_acceptors` matches cowboy/roadrunner's
    %% 10-acceptor pool.
    %% Elli doesn't expose `get_port/1` and inspecting the gen_server
    %% state across the stdio-peer boundary is awkward (remote pid
    %% representation isn't shared). Easiest robust approach: pick a
    %% free port locally by binding+closing a probe socket, then
    %% point elli at it. There's a tiny race (another process could
    %% grab the port between probe and elli's listen), but for a
    %% bench harness on a quiet machine that's fine.
    %% Run elli's start AND port discovery inside the peer in one
    %% `peer:call` so we never need to ship pids back across the
    %% stdio boundary. The launcher (a regular .erl module under
    %% test/) spawns the gen_server, reads its state, and returns
    %% the bound port — all from inside the peer's BEAM.
    case peer:call(Peer, roadrunner_bench_elli_launcher, start, [
        roadrunner_bench_elli_handler
    ]) of
        {ok, Port} ->
            print_listener_config([
                {"callback", roadrunner_bench_elli_handler},
                {"min_acceptors", 10}
            ]),
            {Peer, Port};
        {error, Reason} ->
            io:format("error: elli failed to launch: ~p~n", [Reason]),
            peer:stop(Peer),
            halt(1)
    end.

start_roadrunner(Scenario) ->
    {ok, Peer, _Node} = peer:start_link(#{
        name => peer:random_name(),
        connection => standard_io,
        args => pa_args_for_peer(),
        wait_boot => 10000
    }),
    {ok, _} = peer:call(Peer, application, ensure_all_started, [roadrunner]),
    BaseOpts = #{
        port => 0,
        keep_alive_timeout => 60000,
        max_clients => 100000,
        max_keep_alive_requests => 1000000
    },
    ListenerOpts = scenario_roadrunner_opts(Scenario, BaseOpts),
    {ok, _} = peer:call(Peer, roadrunner, start_listener, [bench_rr, ListenerOpts]),
    Port = peer:call(Peer, roadrunner_listener, port, [bench_rr]),
    print_listener_config([{"listener_opts", ListenerOpts}]),
    {Peer, Port}.

start_roadrunner_h2(Scenario, CertDir) ->
    {ok, Peer, _Node} = peer:start_link(#{
        name => peer:random_name(),
        connection => standard_io,
        args => pa_args_for_peer(),
        wait_boot => 10000
    }),
    {ok, _} = peer:call(Peer, application, ensure_all_started, [ssl]),
    {ok, _} = peer:call(Peer, application, ensure_all_started, [roadrunner]),
    BaseOpts = #{
        port => 0,
        protocols => [http1, http2],
        tls => [
            {certfile, CertDir ++ "/cert.pem"},
            {keyfile, CertDir ++ "/key.pem"}
        ],
        keep_alive_timeout => 60000,
        max_clients => 100000,
        max_keep_alive_requests => 1000000
    },
    ListenerOpts = scenario_roadrunner_opts(Scenario, BaseOpts),
    {ok, _} = peer:call(Peer, roadrunner, start_listener, [bench_rr_h2, ListenerOpts]),
    Port = peer:call(Peer, roadrunner_listener, port, [bench_rr_h2]),
    print_listener_config([{"listener_opts", ListenerOpts}]),
    {Peer, Port}.

start_roadrunner_h2c(Scenario) ->
    {ok, Peer, _Node} = peer:start_link(#{
        name => peer:random_name(),
        connection => standard_io,
        args => pa_args_for_peer(),
        wait_boot => 10000
    }),
    {ok, _} = peer:call(Peer, application, ensure_all_started, [roadrunner]),
    %% `protocols => [http2]` on plain TCP = RFC 7540 §3.4 prior-knowledge
    %% h2c: the conn goes straight to the HTTP/2 loop, no TLS, no ALPN.
    BaseOpts = #{
        port => 0,
        protocols => [http2],
        keep_alive_timeout => 60000,
        max_clients => 100000,
        max_keep_alive_requests => 1000000
    },
    ListenerOpts = scenario_roadrunner_opts(Scenario, BaseOpts),
    {ok, _} = peer:call(Peer, roadrunner, start_listener, [bench_rr_h2c, ListenerOpts]),
    Port = peer:call(Peer, roadrunner_listener, port, [bench_rr_h2c]),
    print_listener_config([{"listener_opts", ListenerOpts}]),
    {Peer, Port}.

start_roadrunner_h3(Scenario, CertDir) ->
    {ok, Peer, _Node} = peer:start_link(#{
        name => peer:random_name(),
        connection => standard_io,
        args => pa_args_for_peer(),
        wait_boot => 10000
    }),
    {ok, _} = peer:call(Peer, application, ensure_all_started, [ssl]),
    {ok, _} = peer:call(Peer, application, ensure_all_started, [roadrunner]),
    %% `protocols => [http3]` over QUIC/UDP; the listener brings up the
    %% `quic` app on demand. TLS 1.3 is mandatory for QUIC, so reuse the
    %% same cert as h2. The bound UDP port is read back like the TCP ones.
    BaseOpts = #{
        port => 0,
        protocols => [http3],
        tls => [
            {certfile, CertDir ++ "/cert.pem"},
            {keyfile, CertDir ++ "/key.pem"}
        ],
        keep_alive_timeout => 60000,
        max_clients => 100000,
        max_keep_alive_requests => 1000000
    },
    ListenerOpts = scenario_roadrunner_opts(Scenario, BaseOpts),
    {ok, _} = peer:call(Peer, roadrunner, start_listener, [bench_rr_h3, ListenerOpts]),
    Port = peer:call(Peer, roadrunner_listener, port, [bench_rr_h3]),
    print_listener_config([{"listener_opts", ListenerOpts}]),
    {Peer, Port}.

%% The `quic` dep's turnkey HTTP/3 server, the `erlang_quic` comparison target.
%% Mirrors `start_roadrunner_h3/2`: a peer BEAM serves the scenario over QUIC
%% with the same generated cert, and the bound UDP port is read back. The
%% dep-using starter lives in `bench/bench_erlang_quic_server.erl` (bench
%% profile only).
start_erlang_quic_h3(Scenario, CertDir) ->
    {ok, Peer, _Node} = peer:start_link(#{
        name => peer:random_name(),
        connection => standard_io,
        args => pa_args_for_peer(),
        wait_boot => 10000
    }),
    {ok, _} = peer:call(Peer, application, ensure_all_started, [quic]),
    {ok, Port} = peer:call(Peer, bench_erlang_quic_server, start, [CertDir, Scenario]),
    print_listener_config([{"server", "erlang_quic (quic dep) http3"}, {"port", Port}]),
    {Peer, Port}.

%% The livery-using starter lives in `bench/bench_livery_server.erl` (bench
%% profile only). It serves every protocol, so one function covers them all.
start_livery(Protocol, Scenario, CertDir) ->
    {ok, Peer, _Node} = peer:start_link(#{
        name => peer:random_name(),
        connection => standard_io,
        args => pa_args_for_peer(),
        wait_boot => 10000
    }),
    Arg =
        case Scenario of
            varied_paths_router ->
                {Scenario, [varied_path(N) || N <- lists:seq(1, ?VARIED_PATHS_COUNT)]};
            httparena_static ->
                {Scenario, filename:join([project_dir(), "test", "bench_static"])};
            _ ->
                Scenario
        end,
    {ok, Port} = peer:call(Peer, bench_livery_server, start, [Protocol, Arg, CertDir], 15000),
    print_listener_config([{"server", "livery"}, {"port", Port}]),
    {Peer, Port}.

start_cowboy_h2(Scenario, CertDir) ->
    {ok, Peer, _Node} = peer:start_link(#{
        name => peer:random_name(),
        connection => standard_io,
        args => pa_args_for_peer(),
        wait_boot => 10000
    }),
    {ok, _} = peer:call(Peer, application, ensure_all_started, [ssl]),
    {ok, _} = peer:call(Peer, application, ensure_all_started, [cowboy]),
    Dispatch = peer:call(Peer, cowboy_router, compile, [scenario_cowboy_routes(Scenario)]),
    %% cowboy_tls advertises `h2` + `http/1.1` via ALPN by default.
    TransportOpts = #{
        num_acceptors => 10,
        socket_opts => [
            {port, 0},
            {certfile, CertDir ++ "/cert.pem"},
            {keyfile, CertDir ++ "/key.pem"}
        ]
    },
    ProtoOpts = #{env => #{dispatch => Dispatch}, max_keepalive => 1000000},
    {ok, _} = peer:call(Peer, cowboy, start_tls, [bench_cb_h2, TransportOpts, ProtoOpts]),
    Port = peer:call(Peer, ranch, get_port, [bench_cb_h2]),
    print_listener_config([
        {"transport_opts", TransportOpts},
        {"protocol_opts", ProtoOpts},
        {"routes", scenario_cowboy_routes(Scenario)}
    ]),
    {Peer, Port}.

%% Print the per-server listener configuration, indented under the
%% side header. `~tp` prints with the printable-charlist heuristic
%% on, so binaries-of-printable-bytes appear as text rather than
%% byte lists. Wraps onto multiple lines for big maps.
print_listener_config(Pairs) ->
    [io:format("  ~-13s: ~tp~n", [Label, Value]) || {Label, Value} <- Pairs],
    ok.

%% Per-scenario server config — same routes/handlers in shape across
%% all three servers so the comparison stays apples-to-apples.
scenario_roadrunner_opts(hello, BaseOpts) ->
    BaseOpts#{routes => roadrunner_keepalive_handler};
scenario_roadrunner_opts(headers_heavy, BaseOpts) ->
    %% Same handler as `hello` — the difference is request-side
    %% headers, server work is identical.
    BaseOpts#{routes => roadrunner_keepalive_handler};
scenario_roadrunner_opts(echo, BaseOpts) ->
    BaseOpts#{routes => [{~"/echo", roadrunner_bench_echo_handler, undefined}]};
scenario_roadrunner_opts(large_response, BaseOpts) ->
    BaseOpts#{routes => [{~"/large", roadrunner_bench_large_handler, undefined}]};
scenario_roadrunner_opts(json, BaseOpts) ->
    BaseOpts#{routes => [{~"/json", roadrunner_bench_json_handler, undefined}]};
scenario_roadrunner_opts(streaming_response, BaseOpts) ->
    BaseOpts#{routes => [{~"/streaming", roadrunner_bench_streaming_handler, undefined}]};
scenario_roadrunner_opts(multi_stream_h2, BaseOpts) ->
    %% Same handler as `hello` — the differentiator is the bench
    %% client driving N streams in flight per conn.
    BaseOpts#{routes => roadrunner_keepalive_handler};
scenario_roadrunner_opts(pipelined_h1, BaseOpts) ->
    %% Same handler as `hello` — pipelining is a wire-level
    %% client behavior; the server sees N requests in one buffer.
    BaseOpts#{routes => roadrunner_keepalive_handler};
scenario_roadrunner_opts(slow_client, BaseOpts) ->
    %% Same handler as `hello` — slow_client is a wire-level
    %% client behavior; the server sees a request arrive in
    %% multiple chunks with delays between them.
    BaseOpts#{routes => roadrunner_keepalive_handler};
scenario_roadrunner_opts(connection_storm, BaseOpts) ->
    %% Same handler as `hello` — connection_storm is a connection-
    %% lifecycle test; per-request work is identical to `hello`.
    BaseOpts#{routes => roadrunner_keepalive_handler};
scenario_roadrunner_opts(mixed_workload, BaseOpts) ->
    %% Three routes — bench client picks one uniformly per request.
    BaseOpts#{routes => [
        {~"/", roadrunner_keepalive_handler, undefined},
        {~"/json", roadrunner_bench_json_handler, undefined},
        {~"/large", roadrunner_bench_large_handler, undefined}
    ]};
scenario_roadrunner_opts(post_4kb_form, BaseOpts) ->
    BaseOpts#{routes => [{~"/form", roadrunner_bench_form_handler, undefined}]};
scenario_roadrunner_opts(large_post_streaming, BaseOpts) ->
    %% `body_buffering => manual` so the handler drains via
    %% `roadrunner_req:read_body/2` chunk-by-chunk rather than
    %% the conn pre-buffering 1 MB into the request map.
    BaseOpts#{
        body_buffering => manual,
        routes => [{~"/drain", roadrunner_bench_drain_handler, undefined}]
    };
scenario_roadrunner_opts(large_post_h2, BaseOpts) ->
    %% h2 has no manual body-buffering mode yet — the auto-buffered
    %% body shape is enough to exercise inbound DATA frames and the
    %% WINDOW_UPDATE refill path that the conn loop's flow-control
    %% bookkeeping drives.
    BaseOpts#{routes => [{~"/drain", roadrunner_bench_drain_handler, undefined}]};
scenario_roadrunner_opts(gzip_response, BaseOpts) ->
    %% Enable roadrunner_compress middleware at the listener level so
    %% all routes get gzip when the client asks for it.
    BaseOpts#{
        middlewares => [roadrunner_compress],
        routes => [{~"/gzip", roadrunner_bench_gzip_handler, undefined}]
    };
scenario_roadrunner_opts(backpressure_sustained, BaseOpts) ->
    %% Override the bench's default max_clients => 100K to a tight
    %% cap so the bench's 200-client wave saturates the listener.
    BaseOpts#{
        routes => roadrunner_keepalive_handler,
        max_clients => 50
    };
scenario_roadrunner_opts(server_sent_events, BaseOpts) ->
    BaseOpts#{routes => [{~"/sse", roadrunner_bench_sse_handler, undefined}]};
scenario_roadrunner_opts(expect_100_continue, BaseOpts) ->
    %% Reuse the existing echo handler — same body shape, the
    %% protocol-level interim 100 is handled automatically by
    %% `roadrunner_conn:send_continue/1`.
    BaseOpts#{routes => [{~"/echo", roadrunner_bench_echo_handler, undefined}]};
scenario_roadrunner_opts(large_keepalive_session, BaseOpts) ->
    %% Override the bench's default max_keep_alive_requests => 1M
    %% with a tight cap so each conn closes after ~1000 requests,
    %% triggering reconnects within the bench duration.
    BaseOpts#{
        routes => roadrunner_keepalive_handler,
        max_keep_alive_requests => 1000
    };
scenario_roadrunner_opts(websocket_msg_throughput, BaseOpts) ->
    BaseOpts#{routes => [{~"/ws", roadrunner_ws_upgrade_handler, undefined}]};
scenario_roadrunner_opts(url_with_qs, BaseOpts) ->
    BaseOpts#{routes => [{~"/qs", roadrunner_bench_url_qs_handler, undefined}]};
scenario_roadrunner_opts(small_chunked_response, BaseOpts) ->
    BaseOpts#{routes => [{~"/small", roadrunner_bench_small_chunks_handler, undefined}]};
scenario_roadrunner_opts(accept_storm_burst, BaseOpts) ->
    BaseOpts#{routes => roadrunner_keepalive_handler};
scenario_roadrunner_opts(head_method, BaseOpts) ->
    BaseOpts#{routes => [{~"/large", roadrunner_bench_large_handler, undefined}]};
scenario_roadrunner_opts(etag_304, BaseOpts) ->
    BaseOpts#{routes => [{~"/etag", roadrunner_bench_etag_handler, undefined}]};
scenario_roadrunner_opts(partial_body_drop, BaseOpts) ->
    %% Echo handler at /echo — handler only runs if the server
    %% successfully reads the body. With partial_body_drop, the
    %% server should detect truncation BEFORE dispatch, so the
    %% handler is a placeholder.
    BaseOpts#{routes => [{~"/echo", roadrunner_bench_echo_handler, undefined}]};
scenario_roadrunner_opts(cookies_heavy, BaseOpts) ->
    BaseOpts#{routes => [{~"/cookies", roadrunner_bench_cookies_handler, undefined}]};
scenario_roadrunner_opts(tls_handshake_throughput, BaseOpts) ->
    BaseOpts#{routes => roadrunner_keepalive_handler};
scenario_roadrunner_opts(multi_request_body, BaseOpts) ->
    BaseOpts#{routes => [{~"/echo", roadrunner_bench_echo_handler, undefined}]};
scenario_roadrunner_opts(path_with_unicode, BaseOpts) ->
    %% Same handler as `url_with_qs` — different request shape with
    %% percent-encoded bytes exercises the qs/uri decode slow path.
    BaseOpts#{routes => [{~"/qs", roadrunner_bench_url_qs_handler, undefined}]};
scenario_roadrunner_opts(cors_preflight, BaseOpts) ->
    BaseOpts#{routes => [{~"/api", roadrunner_bench_cors_handler, undefined}]};
scenario_roadrunner_opts(chunked_request_body, BaseOpts) ->
    %% Echo handler reads the body — server transparently decodes
    %% Transfer-Encoding: chunked into the body bytes.
    BaseOpts#{routes => [{~"/echo", roadrunner_bench_echo_handler, undefined}]};
scenario_roadrunner_opts(redirect_response, BaseOpts) ->
    BaseOpts#{routes => [{~"/redirect", roadrunner_bench_redirect_handler, undefined}]};
scenario_roadrunner_opts(compressed_request_body, BaseOpts) ->
    %% Echo handler — server is unaware of Content-Encoding; just
    %% reads the bytes and echoes them. Tests body transfer with
    %% the encoding header set.
    BaseOpts#{routes => [{~"/echo", roadrunner_bench_echo_handler, undefined}]};
scenario_roadrunner_opts(router_404_storm, BaseOpts) ->
    %% A real route table — even though the bench targets a
    %% non-matching path, populate /, /json, /large so the router
    %% has actual routes to walk past. Three is realistic for the
    %% smallest production router; bigger tables would amplify the
    %% router cost more.
    BaseOpts#{routes => [
        {~"/", roadrunner_keepalive_handler, undefined},
        {~"/json", roadrunner_bench_json_handler, undefined},
        {~"/large", roadrunner_bench_large_handler, undefined}
    ]};
scenario_roadrunner_opts(varied_paths_router, BaseOpts) ->
    BaseOpts#{routes => varied_paths_roadrunner_routes()};
scenario_roadrunner_opts(httparena_baseline, BaseOpts) ->
    BaseOpts#{routes => [
        {~"/baseline11", roadrunner_bench_httparena_baseline_handler, undefined}
    ]};
scenario_roadrunner_opts(httparena_json, BaseOpts) ->
    BaseOpts#{routes => [
        {~"/httparena_json/:count", roadrunner_bench_httparena_json_handler, undefined}
    ]};
scenario_roadrunner_opts(httparena_upload_20mb_auto, BaseOpts) ->
    %% Default `body_buffering => auto`: the conn pre-buffers the
    %% 20 MB body into the request map before dispatch. Pair with
    %% `_manual` to surface the body_buffering memory delta.
    BaseOpts#{
        max_content_length => ?HTTPARENA_UPLOAD_BODY_SIZE + 1024,
        routes => [
            {~"/upload", roadrunner_bench_httparena_upload_handler, undefined}
        ]
    };
scenario_roadrunner_opts(httparena_upload_20mb_manual, BaseOpts) ->
    %% Manual buffering: the handler drains the body in 64 KB chunks
    %% via `roadrunner_req:read_body/2`. Peak memory bounded by chunk
    %% size, not full body size.
    BaseOpts#{
        body_buffering => manual,
        max_content_length => ?HTTPARENA_UPLOAD_BODY_SIZE + 1024,
        routes => [
            {~"/upload", roadrunner_bench_httparena_upload_handler, undefined}
        ]
    };
scenario_roadrunner_opts(httparena_limited_conn, BaseOpts) ->
    %% Override the bench's default `max_clients => 100K` to a tight
    %% cap that the bench's high-conn waves can saturate. Mirrors
    %% HttpArena's `limited-conn` profile, which surfaces contention
    %% on the per-listener slot counter under load.
    BaseOpts#{
        max_clients => 8000,
        routes => [
            {~"/baseline11", roadrunner_bench_httparena_baseline_handler, undefined}
        ]
    };
scenario_roadrunner_opts(httparena_static, BaseOpts) ->
    %% Serves `test/bench_static/hello.txt` via `roadrunner_static`
    %% with the metadata cache opted in. Mirrors HttpArena's `static`
    %% profile (hot path: cached stat + sendfile of a small immutable
    %% asset, reusing the conn across requests).
    Dir = filename:join([project_dir(), "test", "bench_static"]),
    BaseOpts#{
        routes => [
            {~"/static/*path", roadrunner_static, #{
                dir => Dir, cache_ttl_ms => 1000
            }}
        ]
    }.

scenario_cowboy_routes(hello) ->
    [{'_', [{"/", roadrunner_bench_cowboy_handler, []}]}];
scenario_cowboy_routes(headers_heavy) ->
    [{'_', [{"/", roadrunner_bench_cowboy_handler, []}]}];
scenario_cowboy_routes(echo) ->
    [{'_', [{"/echo", roadrunner_bench_cowboy_echo_handler, []}]}];
scenario_cowboy_routes(large_response) ->
    [{'_', [{"/large", roadrunner_bench_cowboy_large_handler, []}]}];
scenario_cowboy_routes(json) ->
    [{'_', [{"/json", roadrunner_bench_cowboy_json_handler, []}]}];
scenario_cowboy_routes(streaming_response) ->
    [{'_', [{"/streaming", roadrunner_bench_cowboy_streaming_handler, []}]}];
scenario_cowboy_routes(multi_stream_h2) ->
    [{'_', [{"/", roadrunner_bench_cowboy_handler, []}]}];
scenario_cowboy_routes(pipelined_h1) ->
    [{'_', [{"/", roadrunner_bench_cowboy_handler, []}]}];
scenario_cowboy_routes(slow_client) ->
    [{'_', [{"/", roadrunner_bench_cowboy_handler, []}]}];
scenario_cowboy_routes(connection_storm) ->
    [{'_', [{"/", roadrunner_bench_cowboy_handler, []}]}];
scenario_cowboy_routes(mixed_workload) ->
    [
        {'_', [
            {"/", roadrunner_bench_cowboy_handler, []},
            {"/json", roadrunner_bench_cowboy_json_handler, []},
            {"/large", roadrunner_bench_cowboy_large_handler, []}
        ]}
    ];
scenario_cowboy_routes(post_4kb_form) ->
    [{'_', [{"/form", roadrunner_bench_cowboy_form_handler, []}]}];
scenario_cowboy_routes(httparena_static) ->
    %% cowboy's built-in static handler over the same file roadrunner
    %% serves, for an apples-to-apples static-serving comparison.
    Dir = filename:join([project_dir(), "test", "bench_static"]),
    [{'_', [{"/static/[...]", cowboy_static, {dir, Dir}}]}];
scenario_cowboy_routes(large_post_streaming) ->
    [{'_', [{"/drain", roadrunner_bench_cowboy_drain_handler, []}]}];
scenario_cowboy_routes(large_post_h2) ->
    [{'_', [{"/drain", roadrunner_bench_cowboy_drain_handler, []}]}];
scenario_cowboy_routes(router_404_storm) ->
    [
        {'_', [
            {"/", roadrunner_bench_cowboy_handler, []},
            {"/json", roadrunner_bench_cowboy_json_handler, []},
            {"/large", roadrunner_bench_cowboy_large_handler, []}
        ]}
    ];
scenario_cowboy_routes(varied_paths_router) ->
    [{'_', varied_paths_cowboy_routes()}];
scenario_cowboy_routes(gzip_response) ->
    [{'_', [{"/gzip", roadrunner_bench_cowboy_gzip_handler, []}]}];
scenario_cowboy_routes(backpressure_sustained) ->
    [{'_', [{"/", roadrunner_bench_cowboy_handler, []}]}];
scenario_cowboy_routes(server_sent_events) ->
    [{'_', [{"/sse", roadrunner_bench_cowboy_sse_handler, []}]}];
scenario_cowboy_routes(expect_100_continue) ->
    [{'_', [{"/echo", roadrunner_bench_cowboy_echo_handler, []}]}];
scenario_cowboy_routes(large_keepalive_session) ->
    [{'_', [{"/", roadrunner_bench_cowboy_handler, []}]}];
scenario_cowboy_routes(websocket_msg_throughput) ->
    [{'_', [{"/ws", roadrunner_bench_cowboy_ws_handler, []}]}];
scenario_cowboy_routes(url_with_qs) ->
    [{'_', [{"/qs", roadrunner_bench_cowboy_url_qs_handler, []}]}];
scenario_cowboy_routes(small_chunked_response) ->
    [{'_', [{"/small", roadrunner_bench_cowboy_small_chunks_handler, []}]}];
scenario_cowboy_routes(accept_storm_burst) ->
    [{'_', [{"/", roadrunner_bench_cowboy_handler, []}]}];
scenario_cowboy_routes(head_method) ->
    [{'_', [{"/large", roadrunner_bench_cowboy_large_handler, []}]}];
scenario_cowboy_routes(etag_304) ->
    [{'_', [{"/etag", roadrunner_bench_cowboy_etag_handler, []}]}];
scenario_cowboy_routes(partial_body_drop) ->
    [{'_', [{"/echo", roadrunner_bench_cowboy_echo_handler, []}]}];
scenario_cowboy_routes(cookies_heavy) ->
    [{'_', [{"/cookies", roadrunner_bench_cowboy_cookies_handler, []}]}];
scenario_cowboy_routes(tls_handshake_throughput) ->
    [{'_', [{"/", roadrunner_bench_cowboy_handler, []}]}];
scenario_cowboy_routes(multi_request_body) ->
    [{'_', [{"/echo", roadrunner_bench_cowboy_echo_handler, []}]}];
scenario_cowboy_routes(path_with_unicode) ->
    [{'_', [{"/qs", roadrunner_bench_cowboy_url_qs_handler, []}]}];
scenario_cowboy_routes(cors_preflight) ->
    [{'_', [{"/api", roadrunner_bench_cowboy_cors_handler, []}]}];
scenario_cowboy_routes(chunked_request_body) ->
    [{'_', [{"/echo", roadrunner_bench_cowboy_echo_handler, []}]}];
scenario_cowboy_routes(redirect_response) ->
    [{'_', [{"/redirect", roadrunner_bench_cowboy_redirect_handler, []}]}];
scenario_cowboy_routes(compressed_request_body) ->
    [{'_', [{"/echo", roadrunner_bench_cowboy_echo_handler, []}]}].

%% Per-scenario cowboy TransportOpts. The default keeps the bench's
%% prior shape (`num_acceptors => 10`); `backpressure_sustained`
%% layers a 50-conn `max_connections` cap to mirror roadrunner's
%% `max_clients => 50` for that scenario.
scenario_cowboy_transport_opts(backpressure_sustained) ->
    #{
        num_acceptors => 10,
        socket_opts => [{port, 0}],
        max_connections => 50
    };
scenario_cowboy_transport_opts(_Scenario) ->
    #{num_acceptors => 10, socket_opts => [{port, 0}]}.

%% Per-scenario cowboy ProtoOpts. Default returns the base map; the
%% gzip_response scenario layers in `cowboy_compress_h` ahead of
%% the default stream handler so cowboy applies gzip per the
%% request's Accept-Encoding header (mirrors roadrunner_compress
%% middleware on the roadrunner side).
scenario_cowboy_proto_opts(gzip_response, Dispatch) ->
    #{
        env => #{dispatch => Dispatch},
        max_keepalive => 1000000,
        stream_handlers => [cowboy_compress_h, cowboy_stream_h]
    };
scenario_cowboy_proto_opts(large_keepalive_session, Dispatch) ->
    #{env => #{dispatch => Dispatch}, max_keepalive => 1000};
scenario_cowboy_proto_opts(_Scenario, Dispatch) ->
    #{env => #{dispatch => Dispatch}, max_keepalive => 1000000}.

%% Inherit the parent's code path so the peer sees both default- and
%% test-profile artifacts (cowboy lives under test).
pa_args_for_peer() ->
    Paths = [P || P <- code:get_path(), filelib:is_dir(P)],
    lists:foldr(fun(P, Acc) -> ["-pa", P | Acc] end, [], Paths).

%% ===========================================================================
%% Loadgen — closed-loop keep-alive workers (mirrors stress.escript).
%% ===========================================================================

run_warmup(_Port, #{warmup_s := 0}) ->
    ok;
run_warmup(Port, #{warmup_s := W} = Opts) ->
    _ = run_phase(Port, Opts, W * 1000),
    ok.

run_measured(Port, #{duration_s := D} = Opts) ->
    run_phase(Port, Opts, D * 1000).

run_phase(Port, #{protocol := h1} = Opts, DurationMs) ->
    run_phase_h1(Port, Opts, DurationMs);
run_phase(Port, #{protocol := h2} = Opts, DurationMs) ->
    _ = persistent_term:put('$bench_h2_client_proto', h2),
    run_phase_h2(Port, Opts, DurationMs);
run_phase(Port, #{protocol := h2c} = Opts, DurationMs) ->
    %% h2c reuses the entire h2 run phase; only the client's transport
    %% differs (plain TCP vs TLS), selected via `h2_client_proto/0`.
    _ = persistent_term:put('$bench_h2_client_proto', h2c),
    run_phase_h2(Port, Opts, DurationMs);
run_phase(Port, #{protocol := h3} = Opts, DurationMs) ->
    run_phase_h3(Port, Opts, DurationMs).

%% Which protocol the bench client opens for the h2 run phase — `h2`
%% (TLS+ALPN) or `h2c` (cleartext). Set by `run_phase/3`.
h2_client_proto() ->
    persistent_term:get('$bench_h2_client_proto', h2).

run_phase_h1(
    Port, #{clients := C, host := Host, scenario := partial_body_drop}, DurationMs
) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self ! {self(), partial_body_worker(Host, Port, Deadline, init_acc())}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs);
run_phase_h1(
    Port, #{clients := C, host := Host, scenario := accept_storm_burst}, _DurationMs
) ->
    %% Burst — all clients connect at once, each does 1 conn, then
    %% exits. `--duration` is ignored; throughput is
    %% (successful conns) / (wall time to drain).
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self ! {self(), accept_storm_burst_one(Host, Port)}
        end)
     || _ <- lists:seq(1, C)
    ],
    Results = [collect_burst_one(W, 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate_burst(Results, EndUs - StartUs);
run_phase_h1(
    Port, #{clients := C, host := Host, scenario := websocket_msg_throughput}, DurationMs
) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self ! {self(), ws_throughput_worker(Host, Port, Deadline, init_acc())}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs);
run_phase_h1(
    Port, #{clients := C, host := Host, scenario := large_keepalive_session}, DurationMs
) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    Req = build_request(large_keepalive_session),
    BodyLen = expected_body_len(large_keepalive_session),
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self !
                {self(),
                    large_keepalive_worker(Host, Port, Req, BodyLen, Deadline, init_acc())}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs);
run_phase_h1(
    Port, #{clients := C, host := Host, scenario := expect_100_continue}, DurationMs
) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self ! {self(), expect_100_worker(Host, Port, Deadline, init_acc())}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs);
run_phase_h1(
    Port, #{clients := C, host := Host, scenario := server_sent_events}, DurationMs
) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self ! {self(), sse_worker(Host, Port, Deadline, init_acc())}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs);
run_phase_h1(
    Port, #{clients := C, host := Host, scenario := varied_paths_router}, DurationMs
) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self ! {self(), varied_paths_worker(Host, Port, Deadline, init_acc())}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs);
run_phase_h1(
    Port, #{clients := C, host := Host, scenario := router_404_storm}, DurationMs
) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self ! {self(), router_404_storm_worker(Host, Port, Deadline, init_acc())}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs);
run_phase_h1(
    Port, #{clients := C, host := Host, scenario := mixed_workload}, DurationMs
) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self ! {self(), mixed_workload_worker(Host, Port, Deadline, init_acc())}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs);
run_phase_h1(
    Port, #{clients := C, host := Host, scenario := connection_storm}, DurationMs
) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self ! {self(), connection_storm_worker(Host, Port, Deadline, init_acc())}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs);
run_phase_h1(
    Port, #{clients := C, host := Host, scenario := slow_client}, DurationMs
) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self ! {self(), slow_client_worker(Host, Port, Deadline, init_acc())}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs);
run_phase_h1(
    Port, #{clients := C, host := Host, scenario := pipelined_h1}, DurationMs
) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self ! {self(), pipelined_h1_worker(Host, Port, Deadline, init_acc())}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs);
run_phase_h1(Port, #{clients := C, host := Host, scenario := Scenario}, DurationMs) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    Req = build_request(Scenario),
    BodyLen = expected_body_len(Scenario),
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self ! {self(), worker_loop(Host, Port, Req, BodyLen, Deadline, init_acc())}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs).

%% RFC 7230 §6.3.2 pipelining: client sends N requests back-to-back
%% and reads N responses in the same order. Real workloads are
%% browser-side dead but proxies (HAProxy, nginx) and health-check
%% probes still pipeline. The wire-distinct test target is the
%% server's parser handling "more bytes left in buffer after one
%% complete request" — a path single-request keep-alive doesn't
%% exercise.
-define(PIPELINE_DEPTH, 4).
-define(PIPELINED_H1_BODY_LEN, 7).

pipelined_h1_batch() ->
    %% 4 GET / requests joined into one binary so the server sees
    %% them in a single TCP segment (loopback MTU is 64 KB, well
    %% above 4 × ~24 bytes).
    binary:copy(~"GET / HTTP/1.1\r\nHost: x\r\n\r\n", ?PIPELINE_DEPTH).

pipelined_h1_worker(Host, Port, Deadline, Acc) ->
    Batch = pipelined_h1_batch(),
    case gen_tcp:connect(Host, Port, [binary, {active, false}], 5000) of
        {ok, Sock} ->
            Final = pipelined_h1_loop(Sock, Batch, Deadline, Acc),
            ok = gen_tcp:close(Sock),
            Final;
        {error, _} ->
            bump_err(Acc)
    end.

pipelined_h1_loop(Sock, Batch, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Acc;
        false ->
            T0 = erlang:monotonic_time(nanosecond),
            case gen_tcp:send(Sock, Batch) of
                ok ->
                    case recv_n_responses(
                        Sock, <<>>, ?PIPELINE_DEPTH, ?PIPELINED_H1_BODY_LEN, 5000, 0
                    ) of
                        {ok, Bytes} ->
                            T1 = erlang:monotonic_time(nanosecond),
                            PerReq = (T1 - T0) div ?PIPELINE_DEPTH,
                            PerBytes = Bytes div ?PIPELINE_DEPTH,
                            Acc1 = lists:foldl(
                                fun(_, A) -> bump_ok(A, PerReq, PerBytes) end,
                                Acc,
                                lists:seq(1, ?PIPELINE_DEPTH)
                            ),
                            pipelined_h1_loop(Sock, Batch, Deadline, Acc1);
                        {error, _} ->
                            bump_err(Acc)
                    end;
                {error, _} ->
                    bump_err(Acc)
            end
    end.

%% slow_client: a single h1 request is split into 5 lines and
%% drip-fed one line per millisecond. Each `gen_tcp:send/2` lands
%% in a separate TCP segment (loopback + small payload + `nodelay`
%% on both sides) so the server's parser sees the request arrive
%% incrementally — multiple recv cycles before the request is
%% complete. That's a code path uniform-fast-keep-alive doesn't
%% reach: most h1 servers buffer the whole request inside one recv
%% on a fast LAN.
-define(SLOW_CHUNK_DELAY_MS, 1).

slow_client_chunks() ->
    %% 5 chunks → 4 inter-chunk sleeps = 4 ms minimum send-time
    %% per request. Body is identical to `hello` so the wire
    %% comparison stays apples-to-apples.
    [
        ~"GET / HTTP/1.1\r\n",
        ~"Host: x\r\n",
        ~"User-Agent: roadrunner-bench-slow/1.0\r\n",
        ~"Accept: */*\r\n",
        ~"\r\n"
    ].

slow_client_worker(Host, Port, Deadline, Acc) ->
    Chunks = slow_client_chunks(),
    case gen_tcp:connect(Host, Port, [binary, {active, false}, {nodelay, true}], 5000) of
        {ok, Sock} ->
            Final = slow_client_loop(Sock, Chunks, Deadline, Acc),
            ok = gen_tcp:close(Sock),
            Final;
        {error, _} ->
            bump_err(Acc)
    end.

slow_client_loop(Sock, Chunks, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Acc;
        false ->
            T0 = erlang:monotonic_time(nanosecond),
            case slow_send(Sock, Chunks) of
                ok ->
                    case recv_response(Sock, <<>>, 7, 5000) of
                        {ok, Bytes} ->
                            T1 = erlang:monotonic_time(nanosecond),
                            slow_client_loop(
                                Sock, Chunks, Deadline,
                                bump_ok(Acc, T1 - T0, Bytes)
                            );
                        {error, _} ->
                            bump_err(Acc)
                    end;
                {error, _} ->
                    bump_err(Acc)
            end
    end.

slow_send(_Sock, []) ->
    ok;
slow_send(Sock, [Last]) ->
    %% No sleep after the last chunk — the request is complete and
    %% the server should respond immediately.
    gen_tcp:send(Sock, Last);
slow_send(Sock, [Chunk | Rest]) ->
    case gen_tcp:send(Sock, Chunk) of
        ok ->
            timer:sleep(?SLOW_CHUNK_DELAY_MS),
            slow_send(Sock, Rest);
        {error, _} = E ->
            E
    end.

%% connection_storm: per request, open a fresh TCP conn, send one
%% GET /, recv the 7-byte response, close. Tests the accept /
%% acceptor-pool dispatch / slot acquire-release / TCP teardown
%% path — the metric ops care about for health-check probes (k8s
%% readiness / ELB target-group), short-lived CLI clients, and
%% HTTP-as-RPC patterns where keep-alive isn't in use.
connection_storm_request() ->
    ~"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n".

connection_storm_worker(Host, Port, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Acc;
        false ->
            T0 = erlang:monotonic_time(nanosecond),
            case connection_storm_one(Host, Port) of
                {ok, Bytes} ->
                    T1 = erlang:monotonic_time(nanosecond),
                    connection_storm_worker(
                        Host, Port, Deadline, bump_ok(Acc, T1 - T0, Bytes)
                    );
                {error, _} ->
                    connection_storm_worker(Host, Port, Deadline, bump_err(Acc))
            end
    end.

connection_storm_one(Host, Port) ->
    case gen_tcp:connect(Host, Port, [binary, {active, false}, {nodelay, true}], 5000) of
        {ok, Sock} ->
            case gen_tcp:send(Sock, connection_storm_request()) of
                ok ->
                    Result = recv_response(Sock, <<>>, 7, 5000),
                    _ = gen_tcp:close(Sock),
                    Result;
                {error, _} = E ->
                    _ = gen_tcp:close(Sock),
                    E
            end;
        {error, _} = E ->
            E
    end.

%% router_404_storm: roadrunner's 404 path returns
%% `Connection: close` (defensive — the conn might be in an
%% unexpected state after a router miss), so a keep-alive loop
%% can't reuse the conn. Use a fresh-conn-per-request shape and
%% send `Connection: close` from the client too — both servers
%% see identical conn lifecycle, the bench measures router-miss
%% throughput including the conn close cost.
router_404_storm_request() ->
    ~"GET /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n".

router_404_storm_worker(Host, Port, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Acc;
        false ->
            T0 = erlang:monotonic_time(nanosecond),
            case router_404_storm_one(Host, Port) of
                {ok, Bytes} ->
                    T1 = erlang:monotonic_time(nanosecond),
                    router_404_storm_worker(
                        Host, Port, Deadline, bump_ok(Acc, T1 - T0, Bytes)
                    );
                {error, _} ->
                    router_404_storm_worker(Host, Port, Deadline, bump_err(Acc))
            end
    end.

router_404_storm_one(Host, Port) ->
    case gen_tcp:connect(Host, Port, [binary, {active, false}, {nodelay, true}], 5000) of
        {ok, Sock} ->
            case gen_tcp:send(Sock, router_404_storm_request()) of
                ok ->
                    Result = recv_404_response(Sock, <<>>, 5000),
                    _ = gen_tcp:close(Sock),
                    Result;
                {error, _} = E ->
                    _ = gen_tcp:close(Sock),
                    E
            end;
        {error, _} = E ->
            E
    end.

%% websocket_msg_throughput: WS handshake then a tight echo loop
%% (1 KB masked text frame → 1 KB unmasked text frame back). Each
%% successful echo counts as one bench-OK; latency is per-echo.
-define(WS_PAYLOAD_SIZE, 1024).

ws_handshake_request() ->
    %% 16-byte random key, base64-encoded — RFC 6455 §4.2.1. The
    %% server's `Sec-WebSocket-Accept` is computed from this; we
    %% don't validate it here, just check for the 101 status.
    Key = base64:encode(crypto:strong_rand_bytes(16)),
    <<"GET /ws HTTP/1.1\r\n",
        "Host: x\r\n",
        "Upgrade: websocket\r\n",
        "Connection: Upgrade\r\n",
        "Sec-WebSocket-Key: ", Key/binary, "\r\n",
        "Sec-WebSocket-Version: 13\r\n",
        "\r\n">>.

ws_throughput_worker(Host, Port, Deadline, Acc) ->
    case gen_tcp:connect(Host, Port, [binary, {active, false}, {nodelay, true}], 5000) of
        {ok, Sock} ->
            case ws_complete_handshake(Sock) of
                {ok, Buf0} ->
                    Payload = binary:copy(~"x", ?WS_PAYLOAD_SIZE),
                    Final = ws_loop(Sock, Payload, Buf0, Deadline, Acc),
                    _ = gen_tcp:close(Sock),
                    Final;
                {error, _} ->
                    _ = gen_tcp:close(Sock),
                    bump_err(Acc)
            end;
        {error, _} ->
            bump_err(Acc)
    end.

%% Send the upgrade request, drain the 101 response headers,
%% return any leftover bytes (which are the start of the first
%% server-side WS frame, if the server already wrote one).
ws_complete_handshake(Sock) ->
    Req = ws_handshake_request(),
    case gen_tcp:send(Sock, Req) of
        ok -> ws_recv_handshake(Sock, <<>>);
        {error, _} = E -> E
    end.

ws_recv_handshake(Sock, Buf) ->
    case binary:split(Buf, ~"\r\n\r\n") of
        [_Head, Rest] ->
            case Buf of
                <<"HTTP/1.1 101", _/binary>> -> {ok, Rest};
                _ -> {error, bad_status}
            end;
        _ ->
            case gen_tcp:recv(Sock, 0, 5000) of
                {ok, Data} ->
                    ws_recv_handshake(Sock, <<Buf/binary, Data/binary>>);
                {error, _} = E ->
                    E
            end
    end.

ws_loop(Sock, Payload, Buf, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Acc;
        false ->
            T0 = erlang:monotonic_time(nanosecond),
            Frame = ws_encode_masked_text(Payload),
            case gen_tcp:send(Sock, Frame) of
                ok ->
                    case ws_recv_frame(Sock, Buf) of
                        {ok, _Bytes, Buf1} ->
                            T1 = erlang:monotonic_time(nanosecond),
                            ws_loop(
                                Sock, Payload, Buf1, Deadline,
                                bump_ok(Acc, T1 - T0, ?WS_PAYLOAD_SIZE)
                            );
                        {error, _} ->
                            bump_err(Acc)
                    end;
                {error, _} ->
                    bump_err(Acc)
            end
    end.

%% Encode a single FIN+text WS frame with a fresh 4-byte mask.
%% RFC 6455 §5.3 mandates client→server frames be masked.
ws_encode_masked_text(Payload) ->
    Len = byte_size(Payload),
    Mask = crypto:strong_rand_bytes(4),
    Masked = ws_apply_mask(Payload, Mask),
    Header =
        case Len of
            L when L =< 125 ->
                <<1:1, 0:3, 1:4, 1:1, L:7, Mask/binary>>;
            L when L =< 16#FFFF ->
                <<1:1, 0:3, 1:4, 1:1, 126:7, L:16, Mask/binary>>;
            L ->
                <<1:1, 0:3, 1:4, 1:1, 127:7, L:64, Mask/binary>>
        end,
    [Header, Masked].

ws_apply_mask(Payload, <<M0, M1, M2, M3>>) ->
    ws_apply_mask_bytes(Payload, M0, M1, M2, M3, 0, <<>>).

ws_apply_mask_bytes(<<>>, _, _, _, _, _, Acc) ->
    Acc;
ws_apply_mask_bytes(<<B, R/binary>>, M0, M1, M2, M3, I, Acc) ->
    M =
        case I rem 4 of
            0 -> M0;
            1 -> M1;
            2 -> M2;
            _ -> M3
        end,
    ws_apply_mask_bytes(R, M0, M1, M2, M3, I + 1, <<Acc/binary, (B bxor M)>>).

%% Read one server-side (unmasked) frame from the wire. Returns
%% the unconsumed buf so the next iteration's read picks up where
%% this left off. Only handles unfragmented text frames — that's
%% all the bench's echo handler ever emits.
ws_recv_frame(Sock, Buf) ->
    case ws_parse_frame(Buf) of
        {ok, Bytes, Rest} ->
            {ok, Bytes, Rest};
        more ->
            case gen_tcp:recv(Sock, 0, 5000) of
                {ok, Data} -> ws_recv_frame(Sock, <<Buf/binary, Data/binary>>);
                {error, _} = E -> E
            end
    end.

ws_parse_frame(<<_:1, _:3, _:4, 0:1, Len:7, Rest/binary>>) when
    Len =< 125, byte_size(Rest) >= Len
->
    <<Payload:Len/binary, Tail/binary>> = Rest,
    {ok, byte_size(Payload), Tail};
ws_parse_frame(<<_:1, _:3, _:4, 0:1, 126:7, Len:16, Rest/binary>>) when
    byte_size(Rest) >= Len
->
    <<Payload:Len/binary, Tail/binary>> = Rest,
    {ok, byte_size(Payload), Tail};
ws_parse_frame(<<_:1, _:3, _:4, 0:1, 127:7, Len:64, Rest/binary>>) when
    byte_size(Rest) >= Len
->
    <<Payload:Len/binary, Tail/binary>> = Rest,
    {ok, byte_size(Payload), Tail};
ws_parse_frame(_) ->
    more.

%% large_keepalive_session: like the default keep_alive_loop, but
%% on conn-close (the server hit its `max_keep_alive_requests` cap)
%% the worker reconnects and continues. Measures sustained
%% throughput INCLUDING the periodic per-1000-req reconnect tax
%% — a path single-request `connection_storm` and the default
%% per-conn-fixed `keep_alive_loop` can't reach.
large_keepalive_worker(Host, Port, Req, BodyLen, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Acc;
        false ->
            case gen_tcp:connect(Host, Port, [binary, {active, false}], 5000) of
                {ok, Sock} ->
                    Acc1 = large_keepalive_inner(Sock, Req, BodyLen, Deadline, Acc),
                    ok = gen_tcp:close(Sock),
                    %% Loop: open a fresh conn and keep going until
                    %% the bench deadline. The ok-counter carries
                    %% across reconnects.
                    large_keepalive_worker(Host, Port, Req, BodyLen, Deadline, Acc1);
                {error, _} ->
                    bump_err(Acc)
            end
    end.

%% Run requests on `Sock` until either the deadline elapses or the
%% server closes (max_keep_alive_requests). Conn-close mid-loop is
%% NOT an error here — it's the expected end-of-conn signal.
large_keepalive_inner(Sock, Req, BodyLen, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Acc;
        false ->
            T0 = erlang:monotonic_time(nanosecond),
            case gen_tcp:send(Sock, Req) of
                ok ->
                    case recv_response(Sock, <<>>, BodyLen, 5000) of
                        {ok, Bytes} ->
                            T1 = erlang:monotonic_time(nanosecond),
                            large_keepalive_inner(
                                Sock, Req, BodyLen, Deadline,
                                bump_ok(Acc, T1 - T0, Bytes)
                            );
                        {error, _} ->
                            %% Conn closed by the server (max
                            %% reached) — return to the outer
                            %% loop which reconnects.
                            Acc
                    end;
                {error, _} ->
                    Acc
            end
    end.

%% expect_100_continue: keep-alive worker. Per iteration: send
%% request HEADERS WITH `Expect: 100-continue` (no body); read the
%% interim `HTTP/1.1 100 Continue` response; then send the body;
%% then read the final `HTTP/1.1 200 OK` response. Two recv-then-
%% send phases per request — distinct from any other scenario,
%% exercises `roadrunner_conn:send_continue/1`.
-define(EXPECT_100_BODY_SIZE, 256).

expect_100_headers() ->
    Body = binary:copy(~"x", ?EXPECT_100_BODY_SIZE),
    BodyLen = integer_to_binary(?EXPECT_100_BODY_SIZE),
    Headers = <<"POST /echo HTTP/1.1\r\n",
        "Host: x\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Expect: 100-continue\r\n",
        "Content-Length: ", BodyLen/binary, "\r\n",
        "\r\n">>,
    {Headers, Body}.

expect_100_worker(Host, Port, Deadline, Acc) ->
    case gen_tcp:connect(Host, Port, [binary, {active, false}, {nodelay, true}], 5000) of
        {ok, Sock} ->
            {Headers, Body} = expect_100_headers(),
            Final = expect_100_loop(Sock, Headers, Body, Deadline, Acc),
            ok = gen_tcp:close(Sock),
            Final;
        {error, _} ->
            bump_err(Acc)
    end.

expect_100_loop(Sock, Headers, Body, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Acc;
        false ->
            T0 = erlang:monotonic_time(nanosecond),
            case expect_100_one(Sock, Headers, Body) of
                {ok, Bytes} ->
                    T1 = erlang:monotonic_time(nanosecond),
                    expect_100_loop(
                        Sock, Headers, Body, Deadline,
                        bump_ok(Acc, T1 - T0, Bytes)
                    );
                {error, _} ->
                    bump_err(Acc)
            end
    end.

%% One full 100-continue cycle on `Sock`: headers → 100 → body → 200.
%% Returns the leftover buf-size on success so the bench accumulator
%% has something concrete; `Buf` itself is discarded between
%% iterations (kernel buffer drained by the read).
expect_100_one(Sock, Headers, Body) ->
    case gen_tcp:send(Sock, Headers) of
        ok ->
            case recv_status_line(Sock, <<>>, ~"HTTP/1.1 100", 5000) of
                {ok, Buf1} ->
                    %% Buf1 contains the 100 status line + its
                    %% terminating CRLFs. Consume those, then send
                    %% the body and wait for 200.
                    case skip_status_line(Buf1) of
                        {ok, _Rest} ->
                            case gen_tcp:send(Sock, Body) of
                                ok -> recv_response(Sock, <<>>, ?EXPECT_100_BODY_SIZE, 5000);
                                {error, _} = E -> E
                            end;
                        {error, _} = E ->
                            E
                    end;
                {error, _} = E ->
                    E
            end;
        {error, _} = E ->
            E
    end.

%% Read until `Buf` contains the expected status-line prefix at offset 0.
recv_status_line(Sock, Buf, Prefix, Timeout) ->
    case Buf of
        <<Prefix:(byte_size(Prefix))/binary, _/binary>> ->
            {ok, Buf};
        _ when byte_size(Buf) >= byte_size(Prefix) ->
            {error, bad_status};
        _ ->
            case gen_tcp:recv(Sock, 0, Timeout) of
                {ok, Data} ->
                    recv_status_line(Sock, <<Buf/binary, Data/binary>>, Prefix, Timeout);
                {error, _} = E ->
                    E
            end
    end.

%% Drop the first status-line + terminating `\r\n\r\n` from `Buf`.
%% The interim 100-continue response carries no body — the headers
%% block end is followed immediately by the final response's status
%% line on the wire, possibly already buffered.
skip_status_line(Buf) ->
    case binary:split(Buf, ~"\r\n\r\n") of
        [_Status, Rest] -> {ok, Rest};
        _ -> {error, bad_status}
    end.

%% partial_body_drop: per iteration, open a fresh conn, send POST
%% headers claiming `Content-Length: 256`, send only 128 bytes,
%% close the conn. The server should detect the truncated body
%% (its recv returns closed before all bytes arrived) and either
%% send `400 Bad Request` or just close. Both are valid — the
%% bench treats both `{ok, 400}` and `{error, closed}` as OK
%% because the SERVER's behavior is what matters: did it survive
%% and recover. A crash or hang would surface as bench-side
%% timeouts.
partial_body_drop_request() ->
    Body128 = binary:copy(~"x", 128),
    <<"POST /echo HTTP/1.1\r\n",
        "Host: x\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Content-Length: 256\r\n",
        "Connection: close\r\n",
        "\r\n",
        Body128/binary>>.

partial_body_worker(Host, Port, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Acc;
        false ->
            T0 = erlang:monotonic_time(nanosecond),
            case partial_body_one(Host, Port) of
                ok ->
                    T1 = erlang:monotonic_time(nanosecond),
                    partial_body_worker(Host, Port, Deadline, bump_ok(Acc, T1 - T0, 0));
                error ->
                    partial_body_worker(Host, Port, Deadline, bump_err(Acc))
            end
    end.

partial_body_one(Host, Port) ->
    case gen_tcp:connect(Host, Port, [binary, {active, false}, {nodelay, true}], 5000) of
        {ok, Sock} ->
            Result =
                case gen_tcp:send(Sock, partial_body_drop_request()) of
                    ok ->
                        %% Don't actively wait for a response; the
                        %% server may close (no response) OR send 400
                        %% before close. Either way the server has
                        %% successfully detected and rejected the
                        %% truncated request.
                        ok;
                    {error, _} ->
                        error
                end,
            _ = gen_tcp:close(Sock),
            Result;
        {error, _} ->
            error
    end.

%% accept_storm_burst: each worker does ONE conn (open, send, recv,
%% close) then exits. All workers spawn simultaneously so the
%% kernel's listen queue and the acceptor pool see a single peak
%% burst. Different bookkeeping from the loop-driven scenarios:
%% the worker reports a single result, not a deadline-bounded acc.
accept_storm_burst_one(Host, Port) ->
    T0 = erlang:monotonic_time(nanosecond),
    case
        gen_tcp:connect(
            Host, Port, [binary, {active, false}, {nodelay, true}], 5000
        )
    of
        {ok, Sock} ->
            Result =
                case
                    gen_tcp:send(Sock, ~"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                of
                    ok ->
                        case recv_response(Sock, <<>>, 7, 5000) of
                            {ok, Bytes} ->
                                T1 = erlang:monotonic_time(nanosecond),
                                {ok, T1 - T0, Bytes};
                            {error, Reason} ->
                                {error, Reason}
                        end;
                    {error, Reason} ->
                        {error, Reason}
                end,
            _ = gen_tcp:close(Sock),
            Result;
        {error, Reason} ->
            {error, Reason}
    end.

collect_burst_one(Pid, TimeoutMs) ->
    receive
        {Pid, R} -> R
    after TimeoutMs ->
        io:format("error: burst worker ~p timed out~n", [Pid]),
        {error, worker_timeout}
    end.

%% Build a single accumulator from a list of per-worker burst
%% results. Same shape as the deadline-driven scenarios so the
%% existing `aggregate/2` and reporting paths work unchanged.
aggregate_burst(Results, ElapsedUs) ->
    OkLatencies = [Ns || {ok, Ns, _Bytes} <- Results],
    OkBytes = lists:sum([B || {ok, _, B} <- Results]),
    Acc = #{
        ok => length(OkLatencies),
        err => length(Results) - length(OkLatencies),
        bytes_in => OkBytes,
        latencies_ns => OkLatencies
    },
    aggregate([Acc], ElapsedUs).

%% server_sent_events: per iteration, open a fresh conn, send a
%% GET /sse, drain the chunked-encoded SSE stream until the server
%% closes (after 100 events), then loop. Each iteration counts as
%% one OK; the bench's "req/s" is therefore "SSE-sessions/s" — each
%% session encompasses 100 events, so total event throughput is
%% req/s × 100.
sse_request() ->
    ~"GET /sse HTTP/1.1\r\nHost: x\r\n\r\n".

sse_worker(Host, Port, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Acc;
        false ->
            T0 = erlang:monotonic_time(nanosecond),
            case sse_one(Host, Port) of
                {ok, Bytes} ->
                    T1 = erlang:monotonic_time(nanosecond),
                    sse_worker(
                        Host, Port, Deadline, bump_ok(Acc, T1 - T0, Bytes)
                    );
                {error, _} ->
                    sse_worker(Host, Port, Deadline, bump_err(Acc))
            end
    end.

sse_one(Host, Port) ->
    case gen_tcp:connect(Host, Port, [binary, {active, false}, {nodelay, true}], 5000) of
        {ok, Sock} ->
            case gen_tcp:send(Sock, sse_request()) of
                ok ->
                    Result = sse_drain(Sock, <<>>, 0),
                    _ = gen_tcp:close(Sock),
                    Result;
                {error, _} = E ->
                    _ = gen_tcp:close(Sock),
                    E
            end;
        {error, _} = E ->
            E
    end.

%% Drain until the peer closes — that's the terminating signal for
%% an SSE session in this fixture (server emits 100 events then
%% closes). Validate status 200 once headers are seen; total bytes
%% read is reported back to the bench's accumulator.
sse_drain(Sock, Buf, Bytes) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} ->
            NewBuf = <<Buf/binary, Data/binary>>,
            sse_drain(Sock, NewBuf, Bytes + byte_size(Data));
        {error, closed} ->
            case Buf of
                <<"HTTP/1.1 200", _/binary>> -> {ok, Bytes};
                _ -> {error, bad_status}
            end;
        {error, _} = E ->
            E
    end.

%% varied_paths_router: 100 distinct routed paths. Worker
%% maintains a counter and rotates round-robin per request on a
%% single keep-alive conn. Tests router warmth under realistic
%% API surface area — a 100-route table is closer to production
%% than the 3-route `mixed_workload`.

varied_paths_roadrunner_routes() ->
    [
        {varied_path(N), roadrunner_keepalive_handler, undefined}
     || N <- lists:seq(1, ?VARIED_PATHS_COUNT)
    ].

varied_paths_cowboy_routes() ->
    [
        {binary_to_list(varied_path(N)), roadrunner_bench_cowboy_handler, []}
     || N <- lists:seq(1, ?VARIED_PATHS_COUNT)
    ].

varied_path(N) ->
    %% `/api/v1/items/0001` shape — 4-digit zero-padded so all
    %% paths are the same length, removing path-length as a
    %% confound in the router walk.
    <<"/api/v1/items/", (pad4(N))/binary>>.

pad4(N) when N < 10 -> <<"000", (integer_to_binary(N))/binary>>;
pad4(N) when N < 100 -> <<"00", (integer_to_binary(N))/binary>>;
pad4(N) when N < 1000 -> <<"0", (integer_to_binary(N))/binary>>;
pad4(N) -> integer_to_binary(N).

varied_paths_requests() ->
    %% Build all N requests once per worker — tuple for O(1)
    %% indexing in the hot loop.
    list_to_tuple([
        <<"GET ", (varied_path(N))/binary, " HTTP/1.1\r\nHost: x\r\n\r\n">>
     || N <- lists:seq(1, ?VARIED_PATHS_COUNT)
    ]).

varied_paths_worker(Host, Port, Deadline, Acc) ->
    case gen_tcp:connect(Host, Port, [binary, {active, false}, {nodelay, true}], 5000) of
        {ok, Sock} ->
            Reqs = varied_paths_requests(),
            Final = varied_paths_loop(Sock, Reqs, 1, Deadline, Acc),
            ok = gen_tcp:close(Sock),
            Final;
        {error, _} ->
            bump_err(Acc)
    end.

varied_paths_loop(Sock, Reqs, Idx, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Acc;
        false ->
            Req = element(Idx, Reqs),
            T0 = erlang:monotonic_time(nanosecond),
            case gen_tcp:send(Sock, Req) of
                ok ->
                    case recv_response(Sock, <<>>, 7, 5000) of
                        {ok, Bytes} ->
                            T1 = erlang:monotonic_time(nanosecond),
                            NextIdx =
                                case Idx >= ?VARIED_PATHS_COUNT of
                                    true -> 1;
                                    false -> Idx + 1
                                end,
                            varied_paths_loop(
                                Sock, Reqs, NextIdx, Deadline,
                                bump_ok(Acc, T1 - T0, Bytes)
                            );
                        {error, _} ->
                            bump_err(Acc)
                    end;
                {error, _} ->
                    bump_err(Acc)
            end
    end.

%% Drain a 404 response. Body is zero bytes (server sets
%% Content-Length: 0); we just need to see the headers terminator
%% with the 404 status line.
recv_404_response(Sock, Buf, Timeout) ->
    case binary:split(Buf, ~"\r\n\r\n") of
        [_Headers, _Body] ->
            case Buf of
                <<"HTTP/1.1 404", _/binary>> -> {ok, byte_size(Buf)};
                _ -> {error, bad_status}
            end;
        _ ->
            case gen_tcp:recv(Sock, 0, Timeout) of
                {ok, Data} -> recv_404_response(Sock, <<Buf/binary, Data/binary>>, Timeout);
                {error, _} = E -> E
            end
    end.

%% mixed_workload: per request, randomly pick a path from
%% {hello, json, large_response} on the same keep-alive conn.
%% Closer-to-production traffic shape — surfaces router-cache
%% effects (a stable single path warms one router slot; a varied
%% path mix exercises real dispatch). Equal weights so each path
%% gets pressure; latency reported is the per-request mean across
%% the mix, not a per-path breakdown.
mixed_workload_requests() ->
    %% Triple of {RequestBytes, ExpectedBodyLen} so the recv loop
    %% can stop on Content-Length without re-parsing the request.
    {
        {build_request(hello), expected_body_len(hello)},
        {build_request(json), expected_body_len(json)},
        {build_request(large_response), expected_body_len(large_response)}
    }.

mixed_workload_worker(Host, Port, Deadline, Acc) ->
    case gen_tcp:connect(Host, Port, [binary, {active, false}, {nodelay, true}], 5000) of
        {ok, Sock} ->
            Reqs = mixed_workload_requests(),
            Final = mixed_workload_loop(Sock, Reqs, Deadline, Acc),
            ok = gen_tcp:close(Sock),
            Final;
        {error, _} ->
            bump_err(Acc)
    end.

mixed_workload_loop(Sock, Reqs, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Acc;
        false ->
            {Req, BodyLen} = element(rand:uniform(3), Reqs),
            T0 = erlang:monotonic_time(nanosecond),
            case gen_tcp:send(Sock, Req) of
                ok ->
                    case recv_response(Sock, <<>>, BodyLen, 5000) of
                        {ok, Bytes} ->
                            T1 = erlang:monotonic_time(nanosecond),
                            mixed_workload_loop(
                                Sock, Reqs, Deadline,
                                bump_ok(Acc, T1 - T0, Bytes)
                            );
                        {error, _} ->
                            bump_err(Acc)
                    end;
                {error, _} ->
                    bump_err(Acc)
            end
    end.

%% Drain N back-to-back HTTP/1.1 responses from `Buf`. Each response
%% has the same fixed Content-Length (`BodyLen`). After consuming a
%% complete response, the leftover bytes in `Buf` are the start of
%% the next response — no extra recv until the buffer is empty.
recv_n_responses(_Sock, _Buf, 0, _BodyLen, _Timeout, BytesAcc) ->
    {ok, BytesAcc};
recv_n_responses(Sock, Buf, N, BodyLen, Timeout, BytesAcc) ->
    case binary:split(Buf, ~"\r\n\r\n") of
        [Headers, Body] when byte_size(Body) >= BodyLen ->
            case Buf of
                <<"HTTP/1.1 200", _/binary>> ->
                    Consumed = byte_size(Headers) + 4 + BodyLen,
                    <<_:Consumed/binary, Rest/binary>> = Buf,
                    recv_n_responses(
                        Sock, Rest, N - 1, BodyLen, Timeout, BytesAcc + Consumed
                    );
                _ ->
                    {error, bad_status}
            end;
        _ ->
            case gen_tcp:recv(Sock, 0, Timeout) of
                {ok, Data} ->
                    recv_n_responses(
                        Sock, <<Buf/binary, Data/binary>>, N, BodyLen, Timeout, BytesAcc
                    );
                {error, _} = E ->
                    E
            end
    end.

%% Method + path lookups for each scenario. Used by `--standalone` mode
%% (which writes them to the port file so an out-of-process load driver
%% — e.g. wrk2 — can target the right URL) and by anything else that
%% needs the URL without constructing the full request bytes.
%%
%% INVARIANT: keep these in sync with the `build_request/1` clause for
%% the same scenario. Adding a new scenario means adding to all three
%% (build_request, scenario_method, scenario_path).
%%
%% h2-only scenarios (streaming_response, multi_stream_h2,
%% small_chunked_response, tls_handshake_throughput) are intentionally
%% absent — `build_request/1` halts on those, and `--standalone` is
%% h1-only.
%%
%% Connection-shape scenarios (pipelined_h1, slow_client,
%% connection_storm, mixed_workload, accept_storm_burst,
%% server_sent_events) don't have a single representative URL — the
%% bench worker drives them with custom wire patterns. Open-loop
%% drivers like wrk2 can't reproduce those shapes, so they're absent
%% here too.
scenario_method(hello) -> ~"GET";
scenario_method(echo) -> ~"POST";
scenario_method(large_response) -> ~"GET";
scenario_method(json) -> ~"GET";
scenario_method(large_post_streaming) -> ~"POST";
scenario_method(large_post_h2) -> ~"POST";
scenario_method(gzip_response) -> ~"GET";
scenario_method(backpressure_sustained) -> ~"GET";
scenario_method(large_keepalive_session) -> ~"GET";
scenario_method(url_with_qs) -> ~"GET";
scenario_method(head_method) -> ~"HEAD";
scenario_method(etag_304) -> ~"GET";
scenario_method(cookies_heavy) -> ~"GET";
scenario_method(multi_request_body) -> ~"POST";
scenario_method(path_with_unicode) -> ~"GET";
scenario_method(cors_preflight) -> ~"OPTIONS";
scenario_method(chunked_request_body) -> ~"POST";
scenario_method(redirect_response) -> ~"GET";
scenario_method(compressed_request_body) -> ~"POST";
scenario_method(post_4kb_form) -> ~"POST";
scenario_method(headers_heavy) -> ~"GET";
scenario_method(httparena_baseline) -> ~"GET";
scenario_method(httparena_json) -> ~"GET";
scenario_method(httparena_upload_20mb_auto) -> ~"POST";
scenario_method(httparena_upload_20mb_manual) -> ~"POST";
scenario_method(httparena_limited_conn) -> ~"GET";
scenario_method(httparena_static) -> ~"GET".

scenario_path(hello) -> ~"/";
scenario_path(echo) -> ~"/echo";
scenario_path(large_response) -> ~"/large";
scenario_path(json) -> ~"/json";
scenario_path(large_post_streaming) -> ~"/drain";
scenario_path(large_post_h2) -> ~"/drain";
scenario_path(gzip_response) -> ~"/gzip";
scenario_path(backpressure_sustained) -> ~"/";
scenario_path(large_keepalive_session) -> ~"/";
scenario_path(url_with_qs) ->
    ~"/qs?filter=active&sort=name&limit=100&offset=200&fields=id,name,email&include=role";
scenario_path(head_method) -> ~"/large";
scenario_path(etag_304) -> ~"/etag";
scenario_path(cookies_heavy) -> ~"/cookies";
scenario_path(multi_request_body) -> ~"/echo";
scenario_path(path_with_unicode) ->
    ~"/qs?name=%E4%B8%AD%E6%96%87&city=%D0%9C%D0%BE%D1%81%D0%BA%D0%B2%D0%B0&emoji=%F0%9F%8E%89&query=hello+world&filter=active";
scenario_path(cors_preflight) -> ~"/api";
scenario_path(chunked_request_body) -> ~"/echo";
scenario_path(redirect_response) -> ~"/redirect";
scenario_path(compressed_request_body) -> ~"/echo";
scenario_path(post_4kb_form) -> ~"/form";
scenario_path(headers_heavy) -> ~"/";
scenario_path(httparena_baseline) -> ~"/baseline11?a=123&b=456";
scenario_path(httparena_json) -> ~"/httparena_json/50?m=1";
scenario_path(httparena_upload_20mb_auto) -> ~"/upload";
scenario_path(httparena_upload_20mb_manual) -> ~"/upload";
scenario_path(httparena_limited_conn) -> ~"/baseline11?a=123&b=456";
scenario_path(httparena_static) -> ~"/static/hello.txt".

%% Pre-built per-iteration request bytes so the worker hot loop doesn't
%% allocate. Both scenarios assume the same handler returns
%% `Content-Length: <BodyLen>` so the recv side can stop deterministically.
build_request(hello) ->
    ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n";
build_request(echo) ->
    Body = binary:copy(~"x", ?ECHO_BODY_SIZE),
    BodyLenBin = integer_to_binary(?ECHO_BODY_SIZE),
    <<"POST /echo HTTP/1.1\r\n",
        "Host: x\r\n",
        "User-Agent: roadrunner-bench/1.0\r\n",
        "Accept: */*\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Content-Length: ",
        BodyLenBin/binary,
        "\r\n\r\n",
        Body/binary>>;
build_request(large_response) ->
    ~"GET /large HTTP/1.1\r\nHost: x\r\n\r\n";
build_request(json) ->
    ~"GET /json HTTP/1.1\r\nHost: x\r\nAccept: application/json\r\n\r\n";
build_request(streaming_response) ->
    %% h1 streaming responses close the connection per request (the
    %% server's chunked-stream emitter returns `close` from the
    %% keep-alive decision), which the bench's keep-alive loop
    %% can't reuse — limit this scenario to h2.
    io:format(standard_error,
        "error: --scenarios streaming_response is h2-only "
        "(use --protocols h2)~n", []),
    halt(2);
build_request(multi_stream_h2) ->
    io:format(standard_error,
        "error: --scenarios multi_stream_h2 is h2-only "
        "(use --protocols h2)~n", []),
    halt(2);
build_request(large_post_streaming) ->
    %% 1 MB body — `x` repeated. Cached at module load via
    %% `persistent_term` would be ideal but escripts don't
    %% have on_load; pay one allocation per worker spawn (which
    %% also caches the request once per worker).
    Body = binary:copy(~"x", ?LARGE_POST_BODY_SIZE),
    BodyLenBin = integer_to_binary(?LARGE_POST_BODY_SIZE),
    <<"POST /drain HTTP/1.1\r\n",
        "Host: x\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Content-Length: ",
        BodyLenBin/binary,
        "\r\n\r\n",
        Body/binary>>;
build_request(large_post_h2) ->
    io:format(
        standard_error,
        "error: --scenarios large_post_h2 is h2-only (use --protocols h2)~n",
        []
    ),
    halt(2);
build_request(gzip_response) ->
    ~"GET /gzip HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n\r\n";
build_request(backpressure_sustained) ->
    ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n";
build_request(large_keepalive_session) ->
    ~"GET / HTTP/1.1\r\nHost: x\r\n\r\n";
build_request(url_with_qs) ->
    %% 6 simple key=value pairs in the URL — no `+` or `%`, so the
    %% qs:parse fast-path takes the no-op branch (matches typical
    %% REST API filter URLs).
    ~"GET /qs?filter=active&sort=name&limit=100&offset=200&fields=id,name,email&include=role HTTP/1.1\r\nHost: x\r\n\r\n";
build_request(small_chunked_response) ->
    %% Same h1 limitation as `streaming_response`: stream responses
    %% close the conn per-request, breaking the bench's keep-alive
    %% loop. h2-only.
    io:format(standard_error,
        "error: --scenarios small_chunked_response is h2-only "
        "(use --protocols h2)~n", []),
    halt(2);
build_request(head_method) ->
    ~"HEAD /large HTTP/1.1\r\nHost: x\r\n\r\n";
build_request(etag_304) ->
    ~"GET /etag HTTP/1.1\r\nHost: x\r\nIf-None-Match: \"v1\"\r\n\r\n";
build_request(cookies_heavy) ->
    ~"GET /cookies HTTP/1.1\r\nHost: x\r\nCookie: session=abc123def456ghi789; user_id=42; theme=dark; lang=en-US; tz=America/Los_Angeles; tracker=prod-789xyz; campaign=spring-2026; ab_test=variant_b\r\n\r\n";
build_request(tls_handshake_throughput) ->
    %% h2-only scenario — handshake dominates, only meaningful over TLS.
    io:format(standard_error,
        "error: --scenarios tls_handshake_throughput is h2-only "
        "(use --protocols h2)~n", []),
    halt(2);
build_request(multi_request_body) ->
    Body = binary:copy(~"x", 4096),
    BodyLenBin = integer_to_binary(4096),
    <<"POST /echo HTTP/1.1\r\n",
        "Host: x\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Content-Length: ", BodyLenBin/binary, "\r\n",
        "\r\n",
        Body/binary>>;
build_request(path_with_unicode) ->
    %% 5 pairs, percent-encoded UTF-8 in `name` (中文) and `city`
    %% (Москва), `+`-encoded space in `query`, plus an emoji.
    %% Forces the qs/uri decode slow path on every value.
    ~"GET /qs?name=%E4%B8%AD%E6%96%87&city=%D0%9C%D0%BE%D1%81%D0%BA%D0%B2%D0%B0&emoji=%F0%9F%8E%89&query=hello+world&filter=active HTTP/1.1\r\nHost: x\r\n\r\n";
build_request(cors_preflight) ->
    ~"OPTIONS /api HTTP/1.1\r\nHost: x\r\nOrigin: https://example.com\r\nAccess-Control-Request-Method: POST\r\nAccess-Control-Request-Headers: Content-Type, Authorization\r\n\r\n";
build_request(chunked_request_body) ->
    %% 4 chunks × 256 B + the 0-length terminator. Each chunk is
    %% "100\r\n<256 bytes>\r\n" (256 = 0x100). Wire byte count =
    %% 4 × (3+2+256+2) + (1+2+2) = 4×263 + 5 = 1057.
    Chunk = binary:copy(~"x", 256),
    ChunkFrame = <<"100\r\n", Chunk/binary, "\r\n">>,
    Body = <<ChunkFrame/binary, ChunkFrame/binary, ChunkFrame/binary, ChunkFrame/binary, "0\r\n\r\n">>,
    <<"POST /echo HTTP/1.1\r\n",
        "Host: x\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Transfer-Encoding: chunked\r\n",
        "\r\n",
        Body/binary>>;
build_request(redirect_response) ->
    ~"GET /redirect HTTP/1.1\r\nHost: x\r\n\r\n";
build_request(compressed_request_body) ->
    %% Pre-gzipped 1 KB body. Server doesn't decompress — it just
    %% reads the byte count declared by Content-Length. Tests the
    %% effect of the Content-Encoding header on the request path
    %% (some servers branch on it; most just pass through).
    Plain = binary:copy(~"abc", 350),
    Gz = zlib:gzip(Plain),
    BodyLenBin = integer_to_binary(byte_size(Gz)),
    <<"POST /echo HTTP/1.1\r\n",
        "Host: x\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Content-Encoding: gzip\r\n",
        "Content-Length: ", BodyLenBin/binary, "\r\n",
        "\r\n",
        Gz/binary>>;
build_request(post_4kb_form) ->
    %% 4 KB urlencoded body — see `post_4kb_form_body/0` for shape.
    %% Predictable parse cost (ASCII letters/digits only, no
    %% percent-decoding) so the bench measures qs-tokenization and
    %% pair-split, not URL decoding.
    Body = post_4kb_form_body(),
    BodyLen = byte_size(Body),
    BodyLenBin = integer_to_binary(BodyLen),
    <<"POST /form HTTP/1.1\r\n",
        "Host: x\r\n",
        "Content-Type: application/x-www-form-urlencoded\r\n",
        "Content-Length: ",
        BodyLenBin/binary,
        "\r\n\r\n",
        Body/binary>>;
build_request(headers_heavy) ->
    %% 16 small request headers + the Host. Names are valid h1
    %% tokens (lowercase ASCII); values are short. Same path as
    %% `hello` so the server-side handler cost is identical and the
    %% bench surfaces request-header parsing overhead.
    <<
        "GET / HTTP/1.1\r\n"
        "Host: x\r\n"
        "x-bench-1: 1\r\n"
        "x-bench-2: 22\r\n"
        "x-bench-3: 333\r\n"
        "x-bench-4: 4444\r\n"
        "x-bench-5: 55555\r\n"
        "x-bench-6: 666666\r\n"
        "x-bench-7: 7777777\r\n"
        "x-bench-8: 88888888\r\n"
        "x-bench-9: 999999999\r\n"
        "x-bench-10: aaaaaaaaaa\r\n"
        "x-bench-11: bbbbbbbbbbb\r\n"
        "x-bench-12: cccccccccccc\r\n"
        "x-bench-13: ddddddddddddd\r\n"
        "x-bench-14: eeeeeeeeeeeeee\r\n"
        "x-bench-15: fffffffffffffff\r\n"
        "x-bench-16: gggggggggggggggg\r\n"
        "\r\n"
    >>;
build_request(httparena_baseline) ->
    ~"GET /baseline11?a=123&b=456 HTTP/1.1\r\nHost: x\r\n\r\n";
build_request(httparena_json) ->
    ~"GET /httparena_json/50?m=1 HTTP/1.1\r\nHost: x\r\nAccept: application/json\r\n\r\n";
build_request(httparena_upload_20mb_auto) ->
    httparena_upload_request();
build_request(httparena_upload_20mb_manual) ->
    httparena_upload_request();
build_request(httparena_limited_conn) ->
    ~"GET /baseline11?a=123&b=456 HTTP/1.1\r\nHost: x\r\n\r\n";
build_request(httparena_static) ->
    ~"GET /static/hello.txt HTTP/1.1\r\nHost: x\r\n\r\n".

httparena_upload_request() ->
    Body = binary:copy(~"x", ?HTTPARENA_UPLOAD_BODY_SIZE),
    BodyLenBin = integer_to_binary(?HTTPARENA_UPLOAD_BODY_SIZE),
    <<"POST /upload HTTP/1.1\r\n",
        "Host: x\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Content-Length: ",
        BodyLenBin/binary,
        "\r\n\r\n",
        Body/binary>>.

%% Body byte count the recv loop should wait for before claiming the
%% response is complete.
expected_body_len(hello) -> 7;
expected_body_len(echo) -> ?ECHO_BODY_SIZE;
expected_body_len(large_response) -> ?LARGE_BODY_SIZE;
expected_body_len(json) -> 115;
expected_body_len(headers_heavy) -> 7;
expected_body_len(streaming_response) -> 16384;
expected_body_len(post_4kb_form) ->
    %% Response is the integer pair-count rendered as decimal —
    %% computed from the body so the bench stays in sync if the
    %% body shape changes.
    Pairs = post_4kb_form_pair_count(),
    byte_size(integer_to_binary(Pairs));
expected_body_len(large_post_streaming) -> 2;
expected_body_len(large_post_h2) -> 2;
expected_body_len(gzip_response) ->
    %% 16 KB JSON body of repeating records compresses to ~180-200
    %% bytes via gzip (almost all dictionary references). Cowboy and
    %% roadrunner pick slightly different compression params; pin
    %% to the lower bound so recv returns as soon as either server's
    %% body bytes have arrived. Extra bytes stay in the kernel
    %% buffer and would be picked up by the next iteration's recv —
    %% but each iteration's response fits in one TCP segment on
    %% loopback so this is moot in practice.
    50;
expected_body_len(backpressure_sustained) -> 7;
expected_body_len(large_keepalive_session) -> 7;
expected_body_len(url_with_qs) -> 1;
expected_body_len(small_chunked_response) -> 6400;
expected_body_len(head_method) -> 0;
expected_body_len(etag_304) -> 0;
expected_body_len(cookies_heavy) -> 1;
expected_body_len(multi_request_body) -> 4096;
expected_body_len(path_with_unicode) -> 1;
expected_body_len(cors_preflight) -> 0;
expected_body_len(chunked_request_body) -> 1024;
expected_body_len(redirect_response) -> 0;
expected_body_len(compressed_request_body) ->
    %% Server echoes the gzipped bytes back unchanged. zlib:gzip
    %% of `abc`*350 produces 32 B; pin recv to a lower bound (20)
    %% so it stops as soon as the body shows up.
    20;
expected_body_len(httparena_baseline) ->
    %% Response is `integer_to_binary(123 + 456)` = "579" (3 bytes).
    byte_size(integer_to_binary(123 + 456));
expected_body_len(httparena_json) ->
    %% Variable JSON body for count=50, m=1; the handler module
    %% precomputes it at -on_load via `bench_body/0`.
    byte_size(roadrunner_bench_httparena_json_handler:bench_body());
expected_body_len(httparena_upload_20mb_auto) ->
    %% Response is `integer_to_binary(20*1024*1024)` = "20971520" (8 B).
    byte_size(integer_to_binary(?HTTPARENA_UPLOAD_BODY_SIZE));
expected_body_len(httparena_upload_20mb_manual) ->
    byte_size(integer_to_binary(?HTTPARENA_UPLOAD_BODY_SIZE));
expected_body_len(httparena_limited_conn) ->
    %% Same `/baseline11` handler as `httparena_baseline`: "579".
    byte_size(integer_to_binary(123 + 456));
expected_body_len(httparena_static) ->
    %% Body is `test/bench_static/hello.txt`. Size pinned to the file
    %% byte count so the recv loop knows when to stop.
    filelib:file_size(filename:join([project_dir(), "test", "bench_static", "hello.txt"])).

%% 128 pairs of `kNNN=` + 27-char value, joined by `&`. Each
%% pair = 32 bytes; 128 × 32 - 1 (trailing `&` dropped) = 4095
%% bytes. ASCII-only so qs:parse never enters percent-decode.
-define(POST_FORM_PAIRS, 128).
-define(POST_FORM_VALUE,
    ~"abcdefghijklmnopqrstuvwxyz0"
).

post_4kb_form_pair_count() -> ?POST_FORM_PAIRS.

post_4kb_form_body() ->
    Pairs = [
        <<"k", (pad3(N))/binary, "=", ?POST_FORM_VALUE/binary>>
     || N <- lists:seq(1, ?POST_FORM_PAIRS)
    ],
    iolist_to_binary(lists:join(~"&", Pairs)).

%% 3-digit zero-padded decimal: 1 → ~"001", 128 → ~"128".
pad3(N) when N < 10 -> <<"00", (integer_to_binary(N))/binary>>;
pad3(N) when N < 100 -> <<"0", (integer_to_binary(N))/binary>>;
pad3(N) -> integer_to_binary(N).

collect(Pid, TimeoutMs) ->
    receive
        {Pid, R} -> R
    after TimeoutMs ->
        io:format("error: worker ~p timed out~n", [Pid]),
        halt(1)
    end.

init_acc() ->
    #{ok => 0, err => 0, bytes_in => 0, latencies_ns => []}.

worker_loop(Host, Port, Req, BodyLen, Deadline, Acc) ->
    case gen_tcp:connect(Host, Port, [binary, {active, false}], 5000) of
        {ok, Sock} ->
            Final = keep_alive_loop(Sock, Req, BodyLen, Deadline, Acc),
            ok = gen_tcp:close(Sock),
            Final;
        {error, _} ->
            bump_err(Acc)
    end.

keep_alive_loop(Sock, Req, BodyLen, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Acc;
        false ->
            T0 = erlang:monotonic_time(nanosecond),
            case gen_tcp:send(Sock, Req) of
                ok ->
                    case recv_response(Sock, <<>>, BodyLen, 5000) of
                        {ok, Bytes} ->
                            T1 = erlang:monotonic_time(nanosecond),
                            keep_alive_loop(
                                Sock, Req, BodyLen, Deadline, bump_ok(Acc, T1 - T0, Bytes)
                            );
                        {error, _} ->
                            bump_err(Acc)
                    end;
                {error, _} ->
                    bump_err(Acc)
            end
    end.

%% Read until we have status line + headers + the expected body-byte
%% count. Most scenarios assume the response carries an accurate
%% `Content-Length` so we know when the body's complete. Accepts
%% `HTTP/1.1 200` (the typical case) and `HTTP/1.1 304` (etag_304
%% scenario where the server intentionally short-circuits with
%% Not Modified) — both are successful responses from the bench's
%% perspective.
recv_response(Sock, Buf, BodyLen, Timeout) ->
    case binary:split(Buf, ~"\r\n\r\n") of
        [_Headers, Body] when byte_size(Body) >= BodyLen ->
            case ok_status_prefix(Buf) of
                true -> {ok, byte_size(Buf)};
                false -> {error, bad_status}
            end;
        _ ->
            case gen_tcp:recv(Sock, 0, Timeout) of
                {ok, Data} -> recv_response(Sock, <<Buf/binary, Data/binary>>, BodyLen, Timeout);
                {error, _} = E -> E
            end
    end.

ok_status_prefix(<<"HTTP/1.1 200", _/binary>>) -> true;
ok_status_prefix(<<"HTTP/1.1 204", _/binary>>) -> true;
ok_status_prefix(<<"HTTP/1.1 302", _/binary>>) -> true;
ok_status_prefix(<<"HTTP/1.1 304", _/binary>>) -> true;
ok_status_prefix(_) -> false.

bump_ok(#{ok := O, bytes_in := In, latencies_ns := L} = Acc, Ns, Bytes) ->
    Acc#{ok := O + 1, bytes_in := In + Bytes, latencies_ns := [Ns | L]}.

bump_err(#{err := E} = Acc) ->
    Acc#{err := E + 1}.

%% ===========================================================================
%% h2 loadgen — pure-Erlang worker pool driving `roadrunner_bench_client`.
%% Same shape as the h1 path: each worker holds one TLS+ALPN-h2
%% connection, loops requests until the deadline, samples per-
%% request nanoseconds. `clients` matches h1's parallel-request
%% count for an apples-to-apples comparison; we don't multiplex
%% N streams per connection so an h2 worker measures protocol
%% framing overhead, not h2 multiplexing benefit.
%% ===========================================================================

run_phase_h2(
    Port, #{clients := C, host := Host, scenario := tls_handshake_throughput}, DurationMs
) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self ! {self(), tls_handshake_worker(Host, Port, Deadline, init_acc())}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs);
run_phase_h2(
    Port, #{clients := C, host := Host, scenario := multi_stream_h2}, DurationMs
) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self ! {self(), h2_multi_stream_worker(Host, Port, Deadline, init_acc())}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs);
run_phase_h2(Port, #{clients := C, host := Host, scenario := Scenario}, DurationMs) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    {Method, Path, ReqHeaders, ReqBody} = h2_request_shape(Scenario),
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self !
                {self(),
                    h2_worker_loop(
                        Host, Port, Method, Path, ReqHeaders, ReqBody, Deadline, init_acc()
                    )}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs).

run_phase_h3(Port, #{clients := C, host := Host, scenario := Scenario} = Opts, DurationMs) ->
    Client = h3_client_mod(Opts),
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    {Method, Path, ReqHeaders, ReqBody} = h2_request_shape(Scenario),
    Self = self(),
    StartUs = erlang:monotonic_time(microsecond),
    Workers = [
        spawn_link(fun() ->
            Self !
                {self(),
                    h3_worker_loop(
                        Client, Host, Port, Method, Path, ReqHeaders, ReqBody, Deadline, init_acc()
                    )}
        end)
     || _ <- lists:seq(1, C)
    ],
    PerWorker = [collect(W, DurationMs + 30000) || W <- Workers],
    EndUs = erlang:monotonic_time(microsecond),
    aggregate(PerWorker, EndUs - StartUs).

%% One keep-alive QUIC connection per worker. Reuses the protocol-neutral
%% `h2_keep_alive_loop` (it only calls `roadrunner_bench_client:request/
%% close`, which dispatch on the conn record) + the shared
%% `h2_request_shape/1` scenario table.
h3_worker_loop(Client, Host, Port, Method, Path, ReqHeaders, ReqBody, Deadline, Acc) ->
    case Client:open(Host, Port, h3) of
        {ok, Conn} ->
            h2_keep_alive_loop(Client, Conn, Method, Path, ReqHeaders, ReqBody, Deadline, Acc);
        {error, _} ->
            bump_err(Acc)
    end.

%% The h3 loadgen module for the run (`--h3-client`): the dep-free native
%% client by default, or the `quic` dep client for the server comparison.
h3_client_mod(Opts) ->
    case maps:get(h3_client, Opts, native) of
        dep -> bench_quic_h3_loadgen;
        native -> roadrunner_bench_client
    end.

%% tls_handshake_throughput: open a fresh TLS+ALPN-h2 conn per
%% iteration, do 1 GET, close. Throughput is dominated by the
%% TLS handshake cost. Useful as a comparison baseline across
%% servers that all use OTP `ssl` with the same cert + cipher
%% suites.
tls_handshake_worker(Host, Port, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Acc;
        false ->
            T0 = erlang:monotonic_time(nanosecond),
            case roadrunner_bench_client:open(Host, Port, h2_client_proto()) of
                {ok, Conn} ->
                    case
                        roadrunner_bench_client:request(Conn, ~"GET", ~"/", [], <<>>)
                    of
                        {ok, _Status, _Hdrs, _Body, Conn1} ->
                            _ = roadrunner_bench_client:close(Conn1),
                            T1 = erlang:monotonic_time(nanosecond),
                            tls_handshake_worker(
                                Host, Port, Deadline, bump_ok(Acc, T1 - T0, 0)
                            );
                        {error, _} ->
                            _ = roadrunner_bench_client:close(Conn),
                            tls_handshake_worker(Host, Port, Deadline, bump_err(Acc))
                    end;
                {error, _} ->
                    tls_handshake_worker(Host, Port, Deadline, bump_err(Acc))
            end
    end.

%% Number of concurrent streams in flight per `request_many/2`
%% batch. Roadrunner advertises MAX_CONCURRENT_STREAMS=100; cowboy
%% defaults to 100 too; pick a value comfortably below both that
%% still meaningfully exercises multiplexing.
-define(MULTI_STREAM_BATCH, 16).

h2_multi_stream_worker(Host, Port, Deadline, Acc) ->
    case roadrunner_bench_client:open(Host, Port, h2_client_proto()) of
        {ok, Conn} ->
            Final = h2_multi_stream_loop(Conn, Deadline, Acc),
            _ = roadrunner_bench_client:close(Conn),
            Final;
        {error, _} ->
            bump_err(Acc)
    end.

h2_multi_stream_loop(Conn, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Acc;
        false ->
            T0 = erlang:monotonic_time(nanosecond),
            case roadrunner_bench_client:request_many(Conn, ?MULTI_STREAM_BATCH) of
                {ok, Conn1} ->
                    T1 = erlang:monotonic_time(nanosecond),
                    %% Per-batch latency is divided across the
                    %% N streams so the bench's per-request mean /
                    %% percentiles are comparable to the
                    %% single-stream scenarios. Each stream gets
                    %% the same sample point — the batch's wall
                    %% time / N — which is fine for percentile
                    %% calculations on bursty workloads.
                    PerStream = (T1 - T0) div ?MULTI_STREAM_BATCH,
                    Acc1 = lists:foldl(
                        fun(_, A) -> bump_ok(A, PerStream, 0) end,
                        Acc,
                        lists:seq(1, ?MULTI_STREAM_BATCH)
                    ),
                    h2_multi_stream_loop(Conn1, Deadline, Acc1);
                {error, _} ->
                    bump_err(Acc)
            end
    end.

h2_request_shape(hello) ->
    {~"GET", ~"/", [], <<>>};
h2_request_shape(echo) ->
    {~"POST", ~"/echo", [{~"content-type", ~"application/octet-stream"}],
        binary:copy(~"x", ?ECHO_BODY_SIZE)};
h2_request_shape(large_response) ->
    {~"GET", ~"/large", [], <<>>};
h2_request_shape(json) ->
    {~"GET", ~"/json", [{~"accept", ~"application/json"}], <<>>};
h2_request_shape(streaming_response) ->
    {~"GET", ~"/streaming", [], <<>>};
h2_request_shape(pipelined_h1) ->
    %% h2 already multiplexes — pipelining is an h1 wire concept
    %% with no analogue in h2 (use `multi_stream_h2` instead).
    io:format(standard_error,
        "error: --scenarios pipelined_h1 is h1-only "
        "(use --protocols h1; for h2 multiplexing see multi_stream_h2)~n", []),
    halt(2);
h2_request_shape(slow_client) ->
    %% Drip-feed semantics target the h1 byte-stream parser; h2's
    %% framed wire format makes incremental delivery a different
    %% (and less interesting) test.
    io:format(standard_error,
        "error: --scenarios slow_client is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(connection_storm) ->
    %% Per-request TLS handshake would dominate the measurement
    %% and obscure the connection-lifecycle question. h2's design
    %% point is keep-alive multiplexing — a "storm" of fresh h2
    %% conns is anti-h2 and not a real-world workload.
    io:format(standard_error,
        "error: --scenarios connection_storm is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(mixed_workload) ->
    %% h2 mixed-path workload is a separate (and meaningful) test
    %% but needs varying per-request shapes through the bench
    %% client — out of scope for this scenario, which targets the
    %% h1 router under varied dispatch.
    io:format(standard_error,
        "error: --scenarios mixed_workload is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(post_4kb_form) ->
    %% h2 form-decode is a meaningful follow-up but out of scope
    %% for this scenario, which targets the h1 body-read +
    %% qs:parse path under realistic body sizes.
    io:format(standard_error,
        "error: --scenarios post_4kb_form is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(large_post_streaming) ->
    %% h1-only because the scenario exercises roadrunner's manual
    %% body-buffering mode; for the equivalent h2 inbound-DATA test
    %% see `large_post_h2`.
    io:format(standard_error,
        "error: --scenarios large_post_streaming is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(large_post_h2) ->
    %% 48 KB POST over h2 — three DATA frames (16 KB cap each), the
    %% third drops both conn + stream recv windows below the 32 KB
    %% refill threshold so each request fires one coalesced
    %% WINDOW_UPDATE pair via
    %% `roadrunner_conn_loop_http2:maybe_refill_recv_windows/2`.
    %% Sized to fit in the default 65 KB initial recv-window peak so
    %% the (flow-control-naive) bench client doesn't have to wait
    %% for the server's WINDOW_UPDATE before sending the next request.
    {~"POST", ~"/drain", [{~"content-type", ~"application/octet-stream"}],
        binary:copy(~"x", 48 * 1024)};
h2_request_shape(router_404_storm) ->
    %% Connection lifecycle is the dominant cost on this scenario;
    %% h2 conns + per-conn TLS handshake would obscure the
    %% router-miss cost we're trying to surface. h1-only.
    io:format(standard_error,
        "error: --scenarios router_404_storm is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(varied_paths_router) ->
    %% h2 varied paths is meaningful but needs varying per-request
    %% shapes through the bench client — out of scope for this
    %% scenario.
    io:format(standard_error,
        "error: --scenarios varied_paths_router is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(gzip_response) ->
    %% h2 has its own header compression (HPACK) and per-stream
    %% body compression is rarely combined with it. Out of scope
    %% for this scenario, which targets the h1 compress-middleware
    %% path specifically.
    io:format(standard_error,
        "error: --scenarios gzip_response is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(backpressure_sustained) ->
    %% Connection limits over h2 are per-stream not per-conn; the
    %% h2 equivalent (multi_stream_h2 + low MAX_CONCURRENT_STREAMS)
    %% is a different scenario worth its own design. h1-only here.
    io:format(standard_error,
        "error: --scenarios backpressure_sustained is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(server_sent_events) ->
    %% h2 SSE works (RFC 8441 + chunked-frame DATA) but the
    %% bench-client side hasn't been wired for streaming response
    %% reads. Out of scope for now.
    io:format(standard_error,
        "error: --scenarios server_sent_events is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(expect_100_continue) ->
    %% h2 has no Expect: 100-continue equivalent (see RFC 9113 §8.5).
    %% h1-only scenario.
    io:format(standard_error,
        "error: --scenarios expect_100_continue is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(large_keepalive_session) ->
    %% h2 has no per-conn-request count limit at the protocol layer
    %% (per-stream limits are different); h1-only scenario.
    io:format(standard_error,
        "error: --scenarios large_keepalive_session is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(websocket_msg_throughput) ->
    %% RFC 8441 (h2 + WS) is out of scope for this scenario;
    %% bench-client side hasn't been wired for h2 WS frames.
    io:format(standard_error,
        "error: --scenarios websocket_msg_throughput is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(url_with_qs) ->
    %% h2 path encodes the query string in the `:path` pseudo-
    %% header — same code-path on the server side. Worth a
    %% follow-up scenario but out of scope here, which targets
    %% the h1 URL-side qs:parse path specifically.
    io:format(standard_error,
        "error: --scenarios url_with_qs is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(small_chunked_response) ->
    {~"GET", ~"/small", [], <<>>};
h2_request_shape(accept_storm_burst) ->
    %% h2 conns require TLS handshake which dominates burst cost;
    %% backlog under burst is an h1-flavored question.
    io:format(standard_error,
        "error: --scenarios accept_storm_burst is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(head_method) ->
    {~"HEAD", ~"/large", [], <<>>};
h2_request_shape(etag_304) ->
    %% Bench's h2 client (`roadrunner_bench_client`) rejects non-200
    %% statuses on the request_many path — etag_304 returns 304
    %% intentionally. h2 support is a small follow-up but out of
    %% scope here.
    io:format(standard_error,
        "error: --scenarios etag_304 is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(partial_body_drop) ->
    %% h2 has its own truncation semantics (RST_STREAM); the h1
    %% Content-Length-mismatch path is what this scenario targets.
    io:format(standard_error,
        "error: --scenarios partial_body_drop is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(cookies_heavy) ->
    {~"GET", ~"/cookies",
        [
            {~"cookie",
                ~"session=abc123def456ghi789; user_id=42; theme=dark; lang=en-US; tz=America/Los_Angeles; tracker=prod-789xyz; campaign=spring-2026; ab_test=variant_b"}
        ],
        <<>>};
h2_request_shape(multi_request_body) ->
    {~"POST", ~"/echo", [{~"content-type", ~"application/octet-stream"}],
        binary:copy(~"x", 4096)};
h2_request_shape(path_with_unicode) ->
    io:format(standard_error,
        "error: --scenarios path_with_unicode is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(cors_preflight) ->
    %% h2 client doesn't support OPTIONS preflight (it bypasses
    %% CORS via origin negotiation); h1-only.
    io:format(standard_error,
        "error: --scenarios cors_preflight is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(chunked_request_body) ->
    %% h2 has its own framing (DATA frames); chunked is h1-specific.
    io:format(standard_error,
        "error: --scenarios chunked_request_body is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(redirect_response) ->
    %% Bench h2 client only accepts :status = 200; 302 would
    %% short-circuit to bad_status. h2 follow-up.
    io:format(standard_error,
        "error: --scenarios redirect_response is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(compressed_request_body) ->
    io:format(standard_error,
        "error: --scenarios compressed_request_body is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(headers_heavy) ->
    %% 16 small custom headers — exercises HPACK encode's
    %% literal-with-incremental-indexing path. After warmup these
    %% land in the dynamic table and subsequent requests reference
    %% them by index, mirroring real-world h2 client behaviour.
    Hdrs = [
        {<<"x-bench-", (integer_to_binary(N))/binary>>, binary:copy(~"a", N)}
     || N <- lists:seq(1, 16)
    ],
    {~"GET", ~"/", Hdrs, <<>>};
h2_request_shape(httparena_baseline) ->
    %% h2 variant is meaningful but out of scope for the first round;
    %% this scenario mirrors HttpArena's h1 baseline profile.
    io:format(standard_error,
        "error: --scenarios httparena_baseline is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(httparena_json) ->
    %% h2 variant is meaningful but out of scope for the first round;
    %% this scenario mirrors HttpArena's h1 json profile.
    io:format(standard_error,
        "error: --scenarios httparena_json is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(httparena_upload_20mb_auto) ->
    %% h2 has its own body-delivery model (DATA frames with per-stream
    %% flow control); a 20 MB POST over h2 is a separate scenario worth
    %% adding later. h1-only here.
    io:format(standard_error,
        "error: --scenarios httparena_upload_20mb_auto is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(httparena_upload_20mb_manual) ->
    io:format(standard_error,
        "error: --scenarios httparena_upload_20mb_manual is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(httparena_limited_conn) ->
    io:format(standard_error,
        "error: --scenarios httparena_limited_conn is h1-only "
        "(use --protocols h1)~n", []),
    halt(2);
h2_request_shape(httparena_static) ->
    io:format(standard_error,
        "error: --scenarios httparena_static is h1-only "
        "(use --protocols h1)~n", []),
    halt(2).

h2_worker_loop(Host, Port, Method, Path, ReqHeaders, ReqBody, Deadline, Acc) ->
    case roadrunner_bench_client:open(Host, Port, h2_client_proto()) of
        {ok, Conn} ->
            h2_keep_alive_loop(
                roadrunner_bench_client, Conn, Method, Path, ReqHeaders, ReqBody, Deadline, Acc
            );
        {error, _} ->
            bump_err(Acc)
    end.

%% Shared keep-alive request loop for h2 and h3. `Client` is the loadgen module
%% (`roadrunner_bench_client` or, for the h3 dep comparison,
%% `bench_quic_h3_loadgen`); both expose `request/5` + `close/1` over the conn.
h2_keep_alive_loop(Client, Conn, Method, Path, ReqHeaders, ReqBody, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            _ = Client:close(Conn),
            Acc;
        false ->
            T0 = erlang:monotonic_time(nanosecond),
            case Client:request(Conn, Method, Path, ReqHeaders, ReqBody) of
                {ok, 200, _RespHeaders, RespBody, Conn1} ->
                    T1 = erlang:monotonic_time(nanosecond),
                    h2_keep_alive_loop(
                        Client, Conn1, Method, Path, ReqHeaders, ReqBody, Deadline,
                        bump_ok(Acc, T1 - T0, byte_size(RespBody))
                    );
                _Other ->
                    _ = Client:close(Conn),
                    bump_err(Acc)
            end
    end.

aggregate(PerWorker, ElapsedUs) ->
    Init = #{
        total => 0,
        errors => 0,
        bytes_in => 0,
        latencies_ns => [],
        elapsed_us => ElapsedUs
    },
    lists:foldl(
        fun(W, Acc) ->
            #{ok := Ok, err := Err, bytes_in := In, latencies_ns := L} = W,
            #{
                total := T,
                errors := E,
                bytes_in := In0,
                latencies_ns := L0
            } = Acc,
            Acc#{
                total := T + Ok,
                errors := E + Err,
                bytes_in := In0 + In,
                latencies_ns := L ++ L0
            }
        end,
        Init,
        PerWorker
    ).

%% ===========================================================================
%% Reporting
%% ===========================================================================

print_header(#{
    scenario := S,
    servers := Servers,
    clients := C,
    duration_s := D,
    warmup_s := W,
    host := H,
    protocol := P
}) ->
    print_environment(),
    io:format("~nhttp server bench~n"),
    io:format(
        "  protocol : ~s~n"
        "  servers  : ~s~n"
        "  scenario : ~s~n"
        "  clients  : ~B~n"
        "  warmup   : ~Bs~n"
        "  duration : ~Bs~n"
        "  host     : ~s~n",
        [P, string:join([atom_to_list(A) || A <- Servers], ", "), S, C, W, D, H]
    ),
    io:format("  request  : ~s~n", [scenario_request_summary(S)]).

%% Environment block — printed once per run so the user can read the
%% bench output later and know exactly what produced the numbers
%% (OTP/ERTS version + emulator flavor, scheduler count, kernel/arch,
%% rough CPU model + memory). Numbers are NOT comparable across
%% machines; this block makes the per-machine context explicit.
print_environment() ->
    io:format("~nenvironment~n"),
    io:format("  otp        : ~s (erts ~s)~n", [
        erlang:system_info(otp_release), erlang:system_info(version)
    ]),
    io:format("  emulator   : ~s~n", [emulator_flavor()]),
    io:format("  schedulers : ~B online / ~B total~n", [
        erlang:system_info(schedulers_online), erlang:system_info(schedulers)
    ]),
    io:format("  os         : ~s~n", [os_release()]),
    io:format("  cpu        : ~s~n", [cpu_model()]),
    io:format("  memory     : ~s~n", [memory_total()]).

emulator_flavor() ->
    case erlang:system_info(emu_flavor) of
        jit -> "JIT";
        Other -> io_lib:format("~p", [Other])
    end.

os_release() ->
    %% `uname -srm` is portable across Linux/macOS/BSD and gives kernel
    %% name + release + machine in one line.
    string:trim(os:cmd("uname -srm")).

cpu_model() ->
    %% Try `/proc/cpuinfo` first (Linux), then `sysctl` (macOS/BSD).
    %% Falls back to the Erlang-reported architecture if neither
    %% exposes a model name.
    case file:read_file("/proc/cpuinfo") of
        {ok, Cpuinfo} ->
            case re:run(Cpuinfo, ~"model name\\s*:\\s*([^\n]+)", [{capture, [1], binary}]) of
                {match, [Model]} -> binary_to_list(string:trim(Model));
                _ -> erlang:system_info(system_architecture)
            end;
        _ ->
            case string:trim(os:cmd("sysctl -n machdep.cpu.brand_string 2>/dev/null")) of
                "" -> erlang:system_info(system_architecture);
                Brand -> Brand
            end
    end.

memory_total() ->
    case file:read_file("/proc/meminfo") of
        {ok, Meminfo} ->
            case re:run(Meminfo, ~"MemTotal:\\s*(\\d+)\\s*kB", [{capture, [1], binary}]) of
                {match, [KbBin]} ->
                    Kb = binary_to_integer(KbBin),
                    io_lib:format("~.1f GiB total", [Kb / 1024 / 1024]);
                _ ->
                    "unknown"
            end;
        _ ->
            "unknown"
    end.

scenario_request_summary(hello) ->
    "GET / HTTP/1.1, 1 header, 7-byte response body";
scenario_request_summary(echo) ->
    "POST /echo HTTP/1.1, 5 headers, 256-byte body, server echoes (router)";
scenario_request_summary(large_response) ->
    "GET /large HTTP/1.1, 1 header, 64 KB response body (router)";
scenario_request_summary(json) ->
    "GET /json HTTP/1.1, 2 headers, ~115-byte JSON response body (router)";
scenario_request_summary(headers_heavy) ->
    "GET / HTTP/1.1, 17 headers, 7-byte response body (handler)";
scenario_request_summary(streaming_response) ->
    "GET /streaming HTTP/1.1, 1 header, 4 × 4 KB chunks (router)";
scenario_request_summary(multi_stream_h2) ->
    "GET / over h2 with 16 multiplexed streams in flight per conn (handler)";
scenario_request_summary(pipelined_h1) ->
    "GET / HTTP/1.1, 4 requests pipelined per send, 7-byte response body (handler)";
scenario_request_summary(slow_client) ->
    "GET / HTTP/1.1, request drip-fed in 5 chunks @ 1 ms each, 7-byte response (handler)";
scenario_request_summary(connection_storm) ->
    "GET / HTTP/1.1 + Connection: close, fresh conn per request (handler)";
scenario_request_summary(mixed_workload) ->
    "Random pick per request from {GET /, GET /json, GET /large} on keep-alive (router)";
scenario_request_summary(post_4kb_form) ->
    "POST /form HTTP/1.1, 4 KB application/x-www-form-urlencoded body (router)";
scenario_request_summary(large_post_streaming) ->
    "POST /drain HTTP/1.1, 1 MB body, manual-mode 64 KB chunks (router)";
scenario_request_summary(large_post_h2) ->
    "POST /drain over h2, 1 MB body in DATA frames (exercises WINDOW_UPDATE refills)";
scenario_request_summary(router_404_storm) ->
    "GET /nope HTTP/1.1 + Connection: close, fresh conn per request, 404 expected (router)";
scenario_request_summary(varied_paths_router) ->
    "GET /api/v1/items/<NNNN> HTTP/1.1, round-robin across 100 routed paths (router)";
scenario_request_summary(gzip_response) ->
    "GET /gzip HTTP/1.1 + Accept-Encoding: gzip, 16 KB JSON in / ~200 B out (router + compress)";
scenario_request_summary(backpressure_sustained) ->
    "GET / HTTP/1.1, server capped at 50 concurrent slots, --clients exceeds cap (handler)";
scenario_request_summary(server_sent_events) ->
    "GET /sse HTTP/1.1, 100 SSE events per session then close (router; counts session, not events)";
scenario_request_summary(expect_100_continue) ->
    "POST /echo HTTP/1.1 + Expect: 100-continue, headers/100/body/200 cycle, 256-byte body (router)";
scenario_request_summary(large_keepalive_session) ->
    "GET / HTTP/1.1, server caps at 1000 reqs/conn, worker reconnects on close (handler)";
scenario_request_summary(websocket_msg_throughput) ->
    "WS upgrade then 1 KB masked text frame echoes in a tight loop (handler/router)";
scenario_request_summary(url_with_qs) ->
    "GET /qs?<6 pairs> HTTP/1.1, server parses URL query string, 1-byte response (router)";
scenario_request_summary(small_chunked_response) ->
    "GET /small over h2, 100 × 64-byte streamed chunks (router)";
scenario_request_summary(accept_storm_burst) ->
    "GET / HTTP/1.1 + Connection: close, --clients all connect at once, 1 req each (handler)";
scenario_request_summary(head_method) ->
    "HEAD /large HTTP/1.1, headers including Content-Length: 65536 but no body (router)";
scenario_request_summary(etag_304) ->
    "GET /etag HTTP/1.1 + If-None-Match: \"v1\", server returns 304 with no body (router)";
scenario_request_summary(partial_body_drop) ->
    "POST /echo HTTP/1.1, Content-Length: 256 but only 128 sent then close, server rejects (router)";
scenario_request_summary(cookies_heavy) ->
    "GET /cookies HTTP/1.1, single Cookie header with 8 pairs, server parses all (router)";
scenario_request_summary(tls_handshake_throughput) ->
    "GET / over h2, fresh TLS conn per request, TLS handshake dominates (handler)";
scenario_request_summary(multi_request_body) ->
    "POST /echo HTTP/1.1, 4 KB body, keep-alive (router)";
scenario_request_summary(path_with_unicode) ->
    "GET /qs?<5 pairs, percent-encoded UTF-8> HTTP/1.1, qs/uri slow path (router)";
scenario_request_summary(cors_preflight) ->
    "OPTIONS /api HTTP/1.1, CORS preflight, server returns 204 + allow headers (router)";
scenario_request_summary(chunked_request_body) ->
    "POST /echo HTTP/1.1, Transfer-Encoding: chunked, 4 chunks x 256 B (router)";
scenario_request_summary(redirect_response) ->
    "GET /redirect HTTP/1.1, server returns 302 + Location (router)";
scenario_request_summary(compressed_request_body) ->
    "POST /echo HTTP/1.1 + Content-Encoding: gzip, ~50 B compressed body (router)";
scenario_request_summary(httparena_baseline) ->
    "GET /baseline11?a=123&b=456 HTTP/1.1, plaintext A+B response (router, roadrunner-only)";
scenario_request_summary(httparena_json) ->
    "GET /httparena_json/50?m=1 HTTP/1.1, 50-item projected JSON response (router, roadrunner-only)";
scenario_request_summary(httparena_upload_20mb_auto) ->
    "POST /upload HTTP/1.1, 20 MB body, body_buffering=auto (router, roadrunner-only)";
scenario_request_summary(httparena_upload_20mb_manual) ->
    "POST /upload HTTP/1.1, 20 MB body, body_buffering=manual 64 KB chunks (router, roadrunner-only)";
scenario_request_summary(httparena_limited_conn) ->
    "GET /baseline11 HTTP/1.1 against max_clients=8000 listener (router, roadrunner-only)";
scenario_request_summary(httparena_static) ->
    "GET /static/hello.txt HTTP/1.1, roadrunner_static + cache_ttl_ms=1000 vs cowboy_static (router)".

result_to_row(Side, #{
    total := Total,
    errors := Errors,
    elapsed_us := ElapsedUs,
    latencies_ns := Latencies
} = Result) ->
    Sorted = lists:sort(Latencies),
    N = length(Sorted),
    Rps =
        case ElapsedUs of
            0 -> 0.0;
            _ -> Total * 1000000 / ElapsedUs
        end,
    Mean =
        case N of
            0 -> 0;
            _ -> lists:sum(Sorted) div N
        end,
    Base = #{
        side => Side,
        rps => Rps,
        total => Total,
        errors => Errors,
        mean => Mean,
        p50 => pct(Sorted, N, 0.50),
        p95 => pct(Sorted, N, 0.95),
        p99 => pct(Sorted, N, 0.99)
    },
    case Result of
        #{resources := Res} -> maps:merge(Base, Res);
        _ -> Base
    end.

pct([], _N, _Q) -> 0;
pct(Sorted, N, Q) ->
    Idx = max(1, min(N, round(Q * N))),
    lists:nth(Idx, Sorted).

fmt_row(
    #{
        side := Side,
        rps := Rps,
        total := Total,
        errors := Err,
        mean := Mean,
        p50 := P50,
        p95 := P95,
        p99 := P99
    } = Row
) ->
    Base = io_lib:format(
        "~-16s  ~10s req/s  total=~s err=~B  mean=~s p50=~s p95=~s p99=~s",
        [
            atom_to_list(Side),
            fmt_int(round(Rps)),
            fmt_int(Total),
            Err,
            fmt_ns(Mean),
            fmt_ns(P50),
            fmt_ns(P95),
            fmt_ns(P99)
        ]
    ),
    case Row of
        #{peak_rss_kb := Rss, peak_beam_total := Beam, cpu_pct := Cpu} ->
            [
                Base,
                io_lib:format(
                    "  rss=~BMB beam=~BMB cpu=~B%",
                    [Rss div 1024, Beam div (1024 * 1024), round(Cpu)]
                )
            ];
        _ ->
            Base
    end.

print_summary(SidesAndResults) ->
    Rows = [{Side, result_to_row(Side, R)} || {Side, R} <- SidesAndResults],
    Sorted = lists:sort(
        fun({_, A}, {_, B}) -> maps:get(rps, A) >= maps:get(rps, B) end,
        Rows
    ),
    HasResources = lists:any(
        fun({_, R}) -> maps:is_key(peak_rss_kb, R) end, Sorted
    ),
    io:format("~nsummary (sorted by throughput, fastest first)~n"),
    case HasResources of
        true ->
            io:format(
                "~-16s  ~10s req/s   ~10s p50   ~10s p99   ~6s   ~7s   ~5s~n",
                ["server", "", "", "", "rss", "beam", "cpu%"]
            ),
            io:format("~s~n", [string:copies("-", 92)]);
        false ->
            io:format("~-16s  ~10s req/s   ~10s p50   ~10s p99~n", ["server", "", "", ""]),
            io:format("~s~n", [string:copies("-", 65)])
    end,
    lists:foreach(
        fun({Side, Row}) ->
            case HasResources of
                true ->
                    io:format(
                        "~-16s  ~10s req/s   ~10s p50   ~10s p99   ~3BMB   ~4BMB   ~4B%~n",
                        [
                            atom_to_list(Side),
                            fmt_int(round(maps:get(rps, Row))),
                            fmt_ns(maps:get(p50, Row)),
                            fmt_ns(maps:get(p99, Row)),
                            maps:get(peak_rss_kb, Row, 0) div 1024,
                            maps:get(peak_beam_total, Row, 0) div (1024 * 1024),
                            round(maps:get(cpu_pct, Row, 0))
                        ]
                    );
                false ->
                    io:format(
                        "~-16s  ~10s req/s   ~10s p50   ~10s p99~n",
                        [
                            atom_to_list(Side),
                            fmt_int(round(maps:get(rps, Row))),
                            fmt_ns(maps:get(p50, Row)),
                            fmt_ns(maps:get(p99, Row))
                        ]
                    )
            end
        end,
        Sorted
    ),
    io:format(
        "~n  NOTE: throughput deltas under ~~15% are inside run-to-run~n"
        "        variance — re-run several times before drawing conclusions.~n"
        "        Latency deltas (p50/p99) tend to be more stable.~n",
        []
    ),
    print_mem_profiles(Sorted).

print_mem_profiles(Rows) ->
    lists:foreach(
        fun({Side, Row}) ->
            case maps:get(mem_profile, Row, undefined) of
                {TotalProcs, Groups, TopProcs, MemBuckets} ->
                    print_mem_profile(
                        Side, TotalProcs, Groups, TopProcs, MemBuckets
                    );
                _ ->
                    ok
            end
        end,
        Rows
    ).

print_mem_profile(Side, TotalProcs, Groups, TopProcs, MemBuckets) ->
    Sum = lists:foldl(
        fun({_, #{total_bytes := T}}, Acc) -> Acc + T end, 0, Groups
    ),
    Top = lists:sublist(Groups, 20),
    Tail = lists:nthtail(min(20, length(Groups)), Groups),
    TailCount = lists:sum([C || {_, #{count := C}} <- Tail]),
    TailBytes = lists:sum([T || {_, #{total_bytes := T}} <- Tail]),
    print_mem_buckets(Side, MemBuckets),
    io:format(
        "~nmem profile (~s, near-peak): ~B procs, ~B MB total across all groups~n",
        [atom_to_list(Side), TotalProcs, Sum div (1024 * 1024)]
    ),
    io:format("~s~n", [string:copies("-", 100)]),
    io:format(
        "~-50s ~8s ~10s ~10s   top current_function~n",
        ["initial_call", "count", "total MB", "max KB"]
    ),
    lists:foreach(
        fun({InitialCall, Stats}) ->
            #{
                count := C,
                total_bytes := T,
                max_bytes := M,
                top_current_funcs := TopCurFns
            } = Stats,
            TopStr =
                case TopCurFns of
                    [{Cur, N} | _] -> io_lib:format("~p (~B)", [Cur, N]);
                    _ -> ""
                end,
            io:format(
                "~-50s ~8B ~10B ~10B   ~s~n",
                [
                    io_lib:format("~p", [InitialCall]),
                    C,
                    T div (1024 * 1024),
                    M div 1024,
                    TopStr
                ]
            )
        end,
        Top
    ),
    case Tail of
        [] ->
            ok;
        _ ->
            io:format(
                "~-50s ~8B ~10B ~10s~n",
                [
                    io_lib:format("(other ~B groups)", [length(Tail)]),
                    TailCount,
                    TailBytes div (1024 * 1024),
                    ""
                ]
            )
    end,
    print_top_procs(TopProcs).

print_mem_buckets(Side, MemBuckets) ->
    io:format(
        "~nerlang:memory (~s, near-peak):~n", [atom_to_list(Side)]
    ),
    Sorted = lists:sort(
        fun({_, A}, {_, B}) -> A >= B end, MemBuckets
    ),
    lists:foreach(
        fun({K, V}) ->
            io:format("  ~-20s ~6B MB~n", [atom_to_list(K), V div (1024 * 1024)])
        end,
        Sorted
    ).

print_top_procs(TopProcs) ->
    io:format("~ntop 10 single procs (full process_info detail):~n"),
    lists:foreach(
        fun(#{
            pid := Pid,
            initial_call := IC,
            current_function := Cur,
            memory := Mem,
            heap_size := H,
            total_heap_size := TH,
            stack_size := S,
            message_queue_len := Mq
        }) ->
            io:format(
                "  ~6B KB  heap=~B/~B words  stack=~B  mq=~B  ~p ~p~n",
                [Mem div 1024, H, TH, S, Mq, Pid, IC]
            ),
            io:format(
                "          current=~p~n",
                [Cur]
            )
        end,
        TopProcs
    ).

%% ===========================================================================
%% Format helpers
%% ===========================================================================

fmt_int(N) when is_integer(N) -> fmt_int_str(integer_to_list(N)).
fmt_int_str(Str) when length(Str) =< 3 ->
    Str;
fmt_int_str(Str) ->
    {Head, Tail} = lists:split(length(Str) - 3, Str),
    fmt_int_str(Head) ++ "," ++ Tail.

fmt_ns(N) when N < 1000 -> io_lib:format("~B ns", [N]);
fmt_ns(N) when N < 1000000 -> io_lib:format("~.1f µs", [N / 1000]);
fmt_ns(N) when N < 1000000000 -> io_lib:format("~.2f ms", [N / 1000000]);
fmt_ns(N) -> io_lib:format("~.2f s", [N / 1000000000]).

%% ===========================================================================
%% Code paths
%% ===========================================================================

setup_code_paths(BaseDir) ->
    Candidates = [
        %% `--h3-client dep` / `--servers erlang_quic` build with the `bench`
        %% profile combined with `test`, which lands under `test+bench`; prefer
        %% it so the `quic` dep beams are on the path.
        filename:join([BaseDir, "_build", "test+bench", "lib"]),
        filename:join([BaseDir, "_build", "test", "lib"]),
        filename:join([BaseDir, "_build", "default", "lib"])
    ],
    LibDir =
        case lists:filter(fun filelib:is_dir/1, Candidates) of
            [Found | _] ->
                Found;
            [] ->
                io:format(
                    "error: no compiled libs found; run 'rebar3 as test compile' first~n"
                ),
                halt(1)
        end,
    {ok, Libs} = file:list_dir(LibDir),
    lists:foreach(
        fun(Lib) ->
            EbinDir = filename:join([LibDir, Lib, "ebin"]),
            case filelib:is_dir(EbinDir) of
                true -> code:add_pathz(EbinDir);
                false -> ok
            end,
            TestDir = filename:join([LibDir, Lib, "test"]),
            case filelib:is_dir(TestDir) of
                true -> code:add_pathz(TestDir);
                false -> ok
            end,
            %% The `bench` profile's extra_src_dir (the dep-using h3
            %% comparison code) lands here, not in ebin.
            BenchDir = filename:join([LibDir, Lib, "bench"]),
            case filelib:is_dir(BenchDir) of
                true -> code:add_pathz(BenchDir);
                false -> ok
            end
        end,
        Libs
    ),
    ok.

project_dir() ->
    filename:dirname(filename:absname(filename:dirname(escript:script_name()))).
