#!/usr/bin/env escript
%% -*- erlang -*-
%%! -noshell +S 4 +P 100000
%%
%% Known attacks on HTTP servers, sent to a Roadrunner of its own each:
%%
%%   ./scripts/attacks.escript [--limit user|sudo|none] [--server DIR]
%%                             [--weak] [--jobs N] [--verbose] [attack...]
%%
%% The server runs on a node with little memory (a cgroup made by systemd,
%% `--limit` says whose, default user). An attack is survived when the
%% server did what the attack's comment says, answered an honest client all
%% the while, gave back all places of `max_clients` and nearly all memory,
%% and logged no crash. How long the honest client waits is not judged, as CI's
%% machines are uneven: a slow answer passes. One attack that is not survived
%% fails the run (exit 1).
%%
%% CI's logs are public, so the output is only each attack's name and whether
%% it was survived. If one was not, run it with `--verbose` on your machine,
%% and report it as SECURITY.md says rather than in an issue.
%%
%% An attack that never succeeds proves nothing: see each one succeed once.
%% `--server DIR` attacks another checkout, built the same way, such as a
%% release from before the fix; `--weak` turns the protection off where an
%% option can.
%%
%% Requirements: `rebar3 as test compile`.
-mode(compile).

-define(HIDDEN, "GET /hidden HTTP/1.1\r\nhost: localhost\r\n\r\n").
-define(MB, 1048576).
%% What a server gets: past it, the kernel kills the node.
-define(SERVER_MEMORY, 512 * ?MB).
%% What a server may hold more afterwards than before.
-define(MEMORY_LEFT, 16 * ?MB).
-define(PREFACE, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n").

main(Args) ->
    Opts = #{names := Names, jobs := Jobs} = opts(Args, #{
        names => [],
        jobs => 4,
        limit => "user",
        server => project_dir(),
        weak => false,
        verbose => false
    }),
    ok = setup(),
    Attacks = [
        Attack
     || #{name := Name} = Attack <- attacks(), Names =:= [] orelse lists:member(Name, Names)
    ],
    [] = Names -- [Name || #{name := Name} <- Attacks],
    case [Name || {Name, false} <- run(Attacks, Jobs, [], Opts)] of
        [] ->
            io:format("~nall ~b attacks survived~n", [length(Attacks)]);
        Failed ->
            io:format("~nnot survived or not run: ~s~n", [lists:join(", ", [atom_to_list(N) || N <- Failed])]),
            halt(1)
    end.

opts(["--limit", Limit | Rest], Opts) -> opts(Rest, Opts#{limit := Limit});
opts(["--server", Dir | Rest], Opts) -> opts(Rest, Opts#{server := filename:absname(Dir)});
opts(["--weak" | Rest], Opts) -> opts(Rest, Opts#{weak := true});
opts(["--jobs", N | Rest], Opts) -> opts(Rest, Opts#{jobs := list_to_integer(N)});
opts(["--verbose" | Rest], Opts) -> opts(Rest, Opts#{verbose := true});
opts(Names, Opts) -> Opts#{names := [list_to_atom(Name) || Name <- Names]}.

%% ===========================================================================
%% The attacks: `run` gets the server and returns ok, or anything else for
%% what went wrong. `proto` is what the honest client speaks.
%% ===========================================================================

attacks() ->
    Http2 = #{protocols => [{http2, #{max_concurrent_streams => 10}}]},
    [
        %% A second Transfer-Encoding line: the server and a proxy could
        %% disagree about where the body ends (RFC 9112 §6.1). Refused, and
        %% the bytes behind it are not a request.
        #{name => two_transfer_encodings, proto => h1, opts => #{}, run => fun two_encodings/1},
        %% A chunk over `max_content_length` whose text looks like the end of
        %% the body and a next request. The handler answers though its read
        %% failed; the text is never served.
        #{
            name => request_in_a_refused_chunk,
            proto => h1,
            opts => #{body_buffering => manual, max_content_length => 1000},
            run => fun request_in_a_chunk/1
        },
        %% A connection that hibernates, then gets a request in parts whose
        %% body holds another one. All are answered, the other one never.
        #{
            name => request_in_a_body_after_hibernation,
            proto => h1,
            opts => #{hibernate_after => 100},
            run => fun hibernated/1
        },
        %% A large chunk that comes in single bytes: a byte costs the same
        %% however much came before.
        #{
            name => slow_bytes_of_a_large_chunk,
            proto => h1,
            opts => #{max_content_length => 64 * ?MB, min_bytes_per_second => 0},
            run => fun large_chunk/1
        },
        %% A body in single bytes is held in about its size, not in a binary
        %% for each byte.
        #{
            name => body_of_single_bytes,
            proto => h1,
            opts => #{},
            run => fun(Server) -> single_bytes(Server, gen_tcp) end
        },
        #{
            name => body_of_single_bytes_over_tls,
            proto => h2,
            opts => #{protocols => [http1, http2], tls => tls()},
            run => fun(Server) -> single_bytes(Server, ssl) end
        },
        %% Rapid reset (CVE-2023-44487): streams opened and reset at once run
        %% no more handlers than `max_concurrent_streams`.
        #{name => rapid_reset, proto => h2c, opts => Http2, run => fun rapid_reset/1},
        %% Frames that ask for work and carry no request (CVE-2019-9512,
        %% 9513, 9515, 9518) end the connection with GOAWAY.
        #{
            name => ping_flood,
            proto => h2c,
            opts => Http2,
            weak => #{protocols => [{http2, #{ping_policy => false}}]},
            run => fun(Server) -> flood(Server, frame({ping, 0, <<0:64>>})) end
        },
        frame_flood(settings_flood, {settings, 0, []}),
        frame_flood(priority_flood,
            {priority, 1, #{exclusive => false, stream_dependency => 0, weight => 1}}),
        frame_flood(empty_data_flood, {data, 1, 0, ~""}),
        %% 2000 connections of valid, broken and cut frames.
        #{
            name => random_frames,
            proto => h2c,
            opts => Http2,
            run => fun random_frames/1
        },
        %% A client that asks for a large response and never reads it is
        %% closed after `send_timeout` and has its place until then.
        #{
            name => client_that_never_reads,
            proto => h1,
            opts => #{send_timeout => 1000, max_unsent_bytes => ?MB},
            run => fun never_reads/1
        },
        %% Clients that say nothing on a TLS port, and stay: ended at
        %% `tls_handshake_timeout`, and in `max_clients` until then.
        #{
            name => silent_tls_clients,
            proto => h2,
            opts => tls_opts(),
            weak => #{tls_handshake_timeout => 60000},
            run => fun(Server) -> tls_clients(Server, ~"", 4000) end
        },
        %% Clients that speak no TLS there, and stay: a failed handshake waits up
        %% to 5 s for the client to close its side, and the connection counts in
        %% `max_clients` until its socket is closed (docs/resource_limits.md).
        #{
            name => tls_clients_without_tls,
            proto => h2,
            opts => tls_opts(),
            run => fun(Server) ->
                tls_clients(Server, ~"GET / HTTP/1.1\r\nhost: x\r\n\r\n", 7000)
            end
        }
    ].

frame_flood(Name, Frame) ->
    #{
        name => Name,
        proto => h2c,
        opts => #{protocols => [http2]},
        weak => #{protocols => [{http2, #{control_frame_policy => false}}]},
        run => fun(Server) -> flood(Server, frame(Frame)) end
    }.

tls_opts() ->
    #{protocols => [http1, http2], tls => tls(), tls_handshake_timeout => 3000}.

two_encodings(#{port := Port}) ->
    all_ok([
        begin
            Socket = tcp(Port),
            ok = gen_tcp:send(Socket, [
                ~"POST / HTTP/1.1\r\nhost: localhost\r\ntransfer-encoding: chunked\r\n",
                [~"transfer-encoding: ", Second, ~"\r\n\r\n"],
                ~"5\r\nhello\r\n0\r\n\r\n",
                ?HIDDEN
            ]),
            case read(Socket, 1000) of
                <<"HTTP/1.1 ", Status:3/binary, _/binary>> = Answer when
                    Status =:= ~"400"; Status =:= ~"501"
                ->
                    not_hidden(Answer);
                Other ->
                    {Second, Other}
            end
        end
     || Second <- [~"gzip", ~"identity", ~"chunked"]
    ]).

request_in_a_chunk(#{port := Port}) ->
    all_ok([
        begin
            Socket = tcp(Port),
            %% The text comes on its own, behind what the failed read took.
            Text = [~"0\r\n\r\n", ?HIDDEN, x(2000)],
            ok = send_parts(
                Socket,
                [
                    ~"POST /read HTTP/1.1\r\nhost: localhost\r\ntransfer-encoding: chunked\r\n\r\n",
                    [integer_to_binary(Before + iolist_size(Text), 16), ~"\r\n", x(Before)],
                    Text,
                    ~"\r\n0\r\n\r\n"
                ],
                50
            ),
            %% The handler's own answer, or nothing was attacked.
            Answer = read(Socket, 500),
            case Answer of
                <<"HTTP/1.1 200", _/binary>> ->
                    all_ok([contains(Answer, ~"failed"), not_hidden(Answer)]);
                _ ->
                    {Before, Answer}
            end
        end
     || Before <- [0, 10, 1000, 1001, 5000]
    ]).

%% 60 connections, 10 times each: idle until it hibernates, then a request.
%% What counts is a moment between the head, which wakes it, and the body.
hibernated(#{port := Port}) ->
    Body = iolist_to_binary(?HIDDEN),
    Head = iolist_to_binary([
        ~"POST / HTTP/1.1\r\nhost: localhost\r\ncontent-length: ",
        [integer_to_binary(byte_size(Body)), ~"\r\n\r\n"]
    ]),
    <<First:20/binary, Second/binary>> = Head,
    Requests = [{[Head, Body], Pause} || Pause <- [0, 1, 5, 20, 150]] ++
        [{[First, Second, Body], Pause} || Pause <- [0, 1, 5, 20, 150]],
    each(60, fun(_) ->
        Socket = tcp(Port),
        ok = gen_tcp:send(Socket, ~"GET / HTTP/1.1\r\nhost: localhost\r\n\r\n"),
        <<"HTTP/1.1 200", _/binary>> = read(Socket, 200),
        Result = all_ok([
            begin
                timer:sleep(400),
                ok = send_parts(Socket, Parts, Pause),
                case read(Socket, 300) of
                    <<"HTTP/1.1 200", _/binary>> = Answer -> not_hidden(Answer);
                    Other -> {Pause, Other}
                end
            end
         || {Parts, Pause} <- Requests
        ]),
        gen_tcp:close(Socket),
        Result
    end).

%% A server that has closed is no reason to stop: the answer tells.
send_parts(Socket, Parts, Pause) ->
    lists:foreach(
        fun(Part) ->
            _ = gen_tcp:send(Socket, Part),
            Pause > 0 andalso timer:sleep(Pause)
        end,
        Parts
    ).

large_chunk(#{port := Port} = Server) ->
    [Small, Large] = [
        begin
            Socket = tcp(Port),
            ok = gen_tcp:send(Socket, [
                ~"POST / HTTP/1.1\r\nhost: localhost\r\ntransfer-encoding: chunked\r\n\r\n",
                [integer_to_binary(16 * ?MB, 16), ~"\r\n", x(Before)]
            ]),
            timer:sleep(500),
            Cpu = cpu(Server),
            slowly(Socket, 3000),
            Used = cpu(Server) - Cpu,
            gen_tcp:close(Socket),
            Used
        end
     || Before <- [1024, 8 * ?MB]
    ],
    %% A few milliseconds are too short to compare.
    at_most(4 * max(Small, 100), Large).

slowly(_Socket, 0) ->
    ok;
slowly(Socket, N) ->
    _ = gen_tcp:send(Socket, ~"x"),
    timer:sleep(1),
    slowly(Socket, N - 1).

single_bytes(#{port := Port} = Server, Transport) ->
    Size = 100000,
    Socket =
        case Transport of
            gen_tcp -> tcp(Port);
            ssl -> tls_connect(Port)
        end,
    ok = Transport:send(Socket, [
        ~"POST / HTTP/1.1\r\nhost: localhost\r\ncontent-length: ",
        [integer_to_binary(Size + 1), ~"\r\n\r\n"]
    ]),
    timer:sleep(200),
    Before = ask(Server, held, []),
    repeat(Size, fun() -> _ = Transport:send(Socket, ~"x") end),
    timer:sleep(1000),
    Held = ask(Server, held, []) - Before,
    ok = Transport:send(Socket, ~"x"),
    {ok, Answer} = Transport:recv(Socket, 0, 5000),
    _ = Transport:close(Socket),
    all_ok([
        at_most(4 * Size, Held),
        case iolist_to_binary(Answer) of
            <<"HTTP/1.1 200", _/binary>> -> ok;
            Other -> Other
        end
    ]).

rapid_reset(#{port := Port} = Server) ->
    Socket = h2_connect(Port),
    Block = head(~"/work"),
    _ = gen_tcp:send(Socket, [
        [frame({headers, Id, 5, undefined, Block}), frame({rst_stream, Id, cancel})]
     || Id <- lists:seq(1, 999, 2)
    ]),
    timer:sleep(1500),
    gen_tcp:close(Socket),
    case ask(Server, running, []) of
        0 -> no_request_ran;
        Most -> at_most(10, Most)
    end.

flood(#{port := Port}, Frame) ->
    Socket = h2_connect(Port),
    %% Read all along: once the server has closed, a write makes the kernel
    %% drop what was not read yet, the GOAWAY included.
    {Reader, Ref} = spawn_monitor(fun() -> exit({read, read(Socket, 3000)}) end),
    %% An open request, so that a stream's frames have one.
    ok = gen_tcp:send(Socket, frame({headers, 1, 4, undefined, head(~"/")})),
    Batch = binary:copy(Frame, 100),
    repeat(200, fun() ->
        _ = gen_tcp:send(Socket, Batch),
        timer:sleep(5)
    end),
    receive
        {'DOWN', Ref, process, Reader, {read, Bytes}} ->
            case has_goaway(Bytes) of
                true -> ok;
                false -> no_goaway
            end
    end.

has_goaway(<<Length:24, Type, _:40, Rest/binary>>) ->
    case {Type, Rest} of
        {7, _} -> true;
        {_, <<_:Length/binary, Next/binary>>} -> has_goaway(Next);
        _ -> false
    end;
has_goaway(_) ->
    false.

random_frames(#{port := Port}) ->
    each(20, fun(Worker) ->
        %% The same frames on every run.
        _ = rand:seed(exsss, {Worker, 20, 2000}),
        repeat(100, fun() ->
            Socket = h2_connect(Port),
            Frames = iolist_to_binary([random_frame() || _ <- lists:seq(1, rand:uniform(20))]),
            Sent =
                case rand:uniform(4) of
                    1 -> binary:part(Frames, 0, rand:uniform(byte_size(Frames)));
                    _ -> Frames
                end,
            _ = gen_tcp:send(Socket, Sent),
            _ = rand:uniform(2) =:= 1 andalso gen_tcp:recv(Socket, 0, 20),
            gen_tcp:close(Socket)
        end),
        ok
    end).

random_frame() ->
    Id = rand:uniform(8) - 1,
    Flags = rand:uniform(256) - 1,
    Junk = rand:bytes(rand:uniform(40) - 1),
    case rand:uniform(12) of
        1 -> frame({headers, Id bor 1, 5, undefined, head(~"/")});
        2 -> frame({headers, Id bor 1, 4, undefined, head(~"/work")});
        3 -> frame({headers, Id, Flags band 16#D7, undefined, Junk});
        4 -> frame({data, Id bor 1, Flags band 1, Junk});
        5 -> frame({rst_stream, Id bor 1, cancel});
        6 -> frame({window_update, Id, rand:uniform(16#7FFFFFFF)});
        7 -> frame({settings, 0, [{rand:uniform(8), rand:uniform(100000)}]});
        8 -> frame({continuation, Id bor 1, Flags, Junk});
        9 -> frame({ping, Flags, <<0:64>>});
        10 -> frame({goaway, Id, no_error, Junk});
        %% Any type, and any length whatever follows.
        11 -> <<(byte_size(Junk)):24, (rand:uniform(12)), Flags, Id:32, Junk/binary>>;
        12 -> <<(rand:uniform(20000)):24, (rand:uniform(12)), Flags, Id:32, Junk/binary>>
    end.

never_reads(#{port := Port} = Server) ->
    Sockets = [
        begin
            {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [
                binary, {active, false}, {recbuf, 4096}
            ]),
            ok = gen_tcp:send(Socket, ~"GET /large HTTP/1.1\r\nhost: localhost\r\n\r\n"),
            Socket
        end
     || _ <- lists:seq(1, 3)
    ],
    Seen = watch(Server, 10000),
    _ = [gen_tcp:close(Socket) || Socket <- Sockets],
    Most = lists:max([Places || {_, Places} <- Seen]),
    Uncounted = [Open - Places || {Open, Places} <- Seen],
    all_ok([at_least(3, Most), at_most(1, lasting(Uncounted)), ended(Seen)]).

%% What `sockets_and_places/1` says every 50 ms, newest first: until the
%% attackers, who hold on, are gone from the server for the first time after
%% they came, or for Ms. Gone are both the places and the connections.
watch(Server, Ms) ->
    watch(Server, erlang:monotonic_time(millisecond) + Ms, []).

watch(Server, End, Seen) ->
    timer:sleep(50),
    Now = ask(Server, sockets_and_places, [attacks]),
    Came = lists:any(fun(Before) -> not gone(Before) end, Seen),
    Over = erlang:monotonic_time(millisecond) >= End,
    case Over orelse (Came andalso gone(Now)) of
        true -> [Now | Seen];
        false -> watch(Server, End, [Now | Seen])
    end.

%% The honest client may have a place and a connection at that moment, and a
%% server without clients shows one connection too.
gone({Open, Places}) -> Places =< 1 andalso Open =< 2.

ended([Last | _]) ->
    case gone(Last) of
        true -> ok;
        false -> {still_held, Last}
    end.

tls_clients(#{port := Port} = Server, Bytes, Ms) ->
    Sockets = [
        begin
            Socket = tcp(Port),
            Bytes =:= ~"" orelse gen_tcp:send(Socket, Bytes),
            Socket
        end
     || _ <- lists:seq(1, 300)
    ],
    Seen = watch(Server, Ms),
    _ = [gen_tcp:close(Socket) || Socket <- Sockets],
    %% A connection is open for a moment before it is counted, and the
    %% other way round: only a difference that lasts is one.
    Uncounted = [Open - Places || {Open, Places} <- Seen],
    all_ok([at_most(5, lasting(Uncounted)), ended(Seen)]).

%% The most that three in a row reach.
lasting([A, B, C | Rest]) -> max(lists:min([A, B, C]), lasting([B, C | Rest]));
lasting(_) -> 0.

%% ===========================================================================
%% Running them
%% ===========================================================================

run([], _Jobs, [], _Opts) ->
    [];
run([Attack | Rest], Jobs, Running, Opts) when length(Running) < Jobs ->
    Parent = self(),
    {Pid, Ref} = spawn_monitor(fun() -> Parent ! {self(), attack(Attack, Opts)} end),
    run(Rest, Jobs, [{Pid, Ref, maps:get(name, Attack)} | Running], Opts);
run(Attacks, Jobs, Running, #{verbose := Verbose} = Opts) ->
    receive
        {'DOWN', Ref, process, Pid, Reason} ->
            {value, {Pid, Ref, Name}, Left} = lists:keytake(Ref, 2, Running),
            Result =
                receive
                    {Pid, R} -> R
                after 0 -> Reason
                end,
            io:format("~-40s ~s~n", [
                Name,
                case Result of
                    ok -> "survived";
                    {no_server, _} -> "NOT RUN, the server did not start";
                    _ -> "NOT SURVIVED"
                end
            ]),
            Result =/= ok andalso Verbose andalso io:format("    ~0P~n", [Result, 60]),
            [{Name, Result =:= ok} | run(Attacks, Jobs, Left, Opts)]
    end.

attack(#{proto := Proto, opts := AttackOpts, run := Run} = Attack, #{weak := Weak} = Opts) ->
    Listener =
        case Weak of
            true -> maps:merge(AttackOpts, maps:get(weak, Attack, #{}));
            false -> AttackOpts
        end,
    try
        Server = start(Listener, Opts),
        ok = honest_request(Proto, Server),
        Server
    of
        Started -> attack(Proto, Run, Started)
    catch
        Class:Reason -> {no_server, {Class, Reason}}
    end.

attack(Proto, Run, #{node := Node} = Server) ->
    Before = ask(Server, settled, []),
    Honest = spawn_link(fun() -> honest(Proto, Server, 0) end),
    Result = Run(Server),
    Answers = stop_honest(Honest),
    Left = given_back(Server, 50),
    After = ask(Server, settled, []),
    Errors = ask(Server, errors, []),
    ok = peer:stop(Node),
    all_ok([
        {attack, Result},
        {honest_client, Answers},
        {places, Left},
        {memory, at_most(Before + ?MEMORY_LEFT, After)},
        {errors_logged, at_most(0, Errors)}
    ]).

%% An honest client: a request on a new connection, again and again.
honest(Proto, Server, Failed) ->
    Now =
        try honest_request(Proto, Server) of
            ok -> Failed
        catch
            _:_ -> Failed + 1
        end,
    receive
        {stop, From} -> From ! {self(), at_most(0, Now)}
    after 100 -> honest(Proto, Server, Now)
    end.

honest_request(Proto, #{port := Port}) ->
    {ok, Conn} = roadrunner_bench_client:open("127.0.0.1", Port, Proto),
    {ok, 200, _, ~"hello", Conn1} = roadrunner_bench_client:request(Conn, ~"GET", ~"/", [], ~""),
    _ = roadrunner_bench_client:close(Conn1),
    ok.

stop_honest(Pid) ->
    Pid ! {stop, self()},
    receive
        {Pid, Result} -> Result
    after 10000 -> no_answer
    end.

%% All places back, within 5 seconds.
given_back(Server, Tries) ->
    case ask(Server, sockets_and_places, [attacks]) of
        {_, 0} ->
            ok;
        {_, Places} when Tries =:= 0 -> {still_taken, Places};
        _ ->
            timer:sleep(100),
            given_back(Server, Tries - 1)
    end.

%% ok, or the first that is not.
all_ok([]) -> ok;
all_ok([ok | Rest]) -> all_ok(Rest);
all_ok([{_, ok} | Rest]) -> all_ok(Rest);
all_ok([Other | _]) -> Other.

at_most(Limit, Value) when Value =< Limit -> ok;
at_most(Limit, Value) -> {Value, over, Limit}.

at_least(Limit, Value) when Value >= Limit -> ok;
at_least(Limit, Value) -> {Value, under, Limit}.

contains(Answer, Text) ->
    case binary:match(Answer, Text) of
        nomatch -> {no, Text, in, Answer};
        _ -> ok
    end.

not_hidden(Answer) ->
    case binary:match(Answer, ~"HIDDEN-SERVED") of
        nomatch -> ok;
        _ -> hidden_request_served
    end.

%% Runs Fun(1..N) in processes of their own.
each(N, Fun) ->
    Pids = [spawn_monitor(fun() -> exit({result, Fun(I)}) end) || I <- lists:seq(1, N)],
    all_ok([
        receive
            {'DOWN', Ref, process, Pid, {result, Result}} -> Result;
            {'DOWN', Ref, process, Pid, Reason} -> Reason
        end
     || {Pid, Ref} <- Pids
    ]).

repeat(0, _Fun) ->
    ok;
repeat(N, Fun) ->
    _ = Fun(),
    repeat(N - 1, Fun).

%% ===========================================================================
%% The server: a node of its own, on the code of the checkout in `server`.
%% ===========================================================================

start(Opts, #{server := Dir, limit := Limit, verbose := Verbose}) ->
    Erl = filename:join([code:root_dir(), "bin", "erl"]),
    Max = integer_to_list(?SERVER_MEMORY),
    Scope = ["--scope", "-q", "-p", "MemoryMax=" ++ Max, "-p", "MemorySwapMax=0"],
    Wrapper =
        case Limit of
            "none" -> [];
            "user" -> ["systemd-run", "--user" | Scope];
            %% As this user again, not as root.
            "sudo" -> ["sudo", "-n", "systemd-run", "--uid=" ++ string:trim(os:cmd("id -u")) | Scope]
        end,
    %% A node that runs out of memory by itself writes about it to stderr.
    Quiet =
        case Verbose of
            true -> "exec \"$@\"";
            false -> "exec \"$@\" 2>/dev/null"
        end,
    Env = ["env", "ERL_CRASH_DUMP_SECONDS=0", "HOME=" ++ os:getenv("HOME"), Erl],
    Exec = {"/bin/sh", ["-c", Quiet, "sh"] ++ Wrapper ++ Env},
    Paths = lists:append([["-pa", Path] || Path <- ebins(Dir)]) ++ ["-pz", test_dir()],
    %% Without a name: nodes with one share a cookie file, and several that
    %% start at once on a machine without that file get in each other's way.
    {ok, Node, _} = peer:start_link(#{
        connection => standard_io,
        wait_boot => 30000,
        exec => Exec,
        args => ["+S", "2", "+sbwt", "none", "+sbwtdcpu", "none", "+sbwtdio", "none" | Paths]
    }),
    Limit =:= "none" orelse (?SERVER_MEMORY = memory_max(Node)),
    {ok, _} = peer:call(Node, application, ensure_all_started, [ssl]),
    {ok, _} = peer:call(Node, application, ensure_all_started, [roadrunner]),
    Server = #{node => Node},
    ok = ask(Server, setup, []),
    Listener = maps:merge(
        #{port => 0, max_clients => 1000, routes => [{~"/*path", roadrunner_attack_handler, undefined}]},
        Opts
    ),
    ok = listen(Node, Listener),
    ok = ask(Server, mark, []),
    Server#{port => peer:call(Node, roadrunner_listener, port, [attacks])}.

%% The limit the node runs under, so that none is attacked without one.
memory_max(Node) ->
    {ok, <<"0::", Group/binary>>} = peer:call(Node, file, read_file, ["/proc/self/cgroup"]),
    File = iolist_to_binary([~"/sys/fs/cgroup", string:trim(Group), ~"/memory.max"]),
    {ok, Max} = peer:call(Node, file, read_file, [File]),
    binary_to_integer(string:trim(Max)).

listen(Node, Listener) ->
    case peer:call(Node, roadrunner, start_listener, [attacks, Listener]) of
        {ok, _} ->
            ok;
        {error, _} when is_map_key(send_timeout, Listener) ->
            %% A release from before these options.
            listen(Node, maps:without([send_timeout, max_unsent_bytes], Listener))
    end.

ask(#{node := Node}, Function, Args) ->
    peer:call(Node, roadrunner_attack_handler, Function, Args, 30000).

cpu(#{node := Node}) ->
    {Ms, _} = peer:call(Node, erlang, statistics, [runtime]),
    Ms.

%% ===========================================================================
%% Clients
%% ===========================================================================

tcp(Port) ->
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [
        binary, {active, false}, {nodelay, true}, {send_timeout, 5000}
    ]),
    Socket.

tls_connect(Port) ->
    {ok, Socket} = ssl:connect({127, 0, 0, 1}, Port, [
        binary,
        {active, false},
        {nodelay, true},
        {verify, verify_none},
        {alpn_advertised_protocols, [~"http/1.1"]}
    ]),
    Socket.

%% Everything the server sends until it closes or is silent for Ms.
read(Socket, Ms) ->
    case gen_tcp:recv(Socket, 0, Ms) of
        {ok, Bytes} -> <<Bytes/binary, (read(Socket, Ms))/binary>>;
        {error, _} -> ~""
    end.

%% A connection that has done the settings, as the limits apply from then on.
h2_connect(Port) ->
    Socket = tcp(Port),
    _ = gen_tcp:send(Socket, [?PREFACE, frame({settings, 0, []}), frame({settings, 1, []})]),
    Socket.

head(Path) ->
    {Block, _} = roadrunner_http2_hpack:encode(
        [
            {~":method", ~"POST"},
            {~":scheme", ~"http"},
            {~":authority", ~"localhost"},
            {~":path", Path}
        ],
        roadrunner_http2_hpack:new_encoder(0)
    ),
    Block.

frame(Frame) -> iolist_to_binary(roadrunner_http2_frame:encode(Frame)).

x(Size) -> binary:copy(~"x", Size).

%% ===========================================================================
%% Set-up
%% ===========================================================================

setup() ->
    case ebins(project_dir()) of
        [] ->
            io:format("no build found; run 'rebar3 as test compile' first~n"),
            halt(2);
        Ebins ->
            ok = code:add_pathsz([test_dir() | Ebins])
    end,
    {ok, _} = application:ensure_all_started(ssl),
    ok = logger:set_primary_config(level, none),
    [{certfile, Cert}, {keyfile, Key}] = tls(),
    ok = filelib:ensure_dir(Cert),
    _ = [
        os:cmd(
            "openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 "
            "-subj /CN=localhost -keyout '" ++ Key ++ "' -out '" ++ Cert ++ "'"
        )
     || not filelib:is_regular(Cert)
    ],
    true = filelib:is_regular(Cert),
    ok.

tls() ->
    Dir = filename:join([project_dir(), "_build", "attacks"]),
    [{certfile, filename:join(Dir, "cert.pem")}, {keyfile, filename:join(Dir, "key.pem")}].

ebins(Dir) ->
    filelib:wildcard(filename:join([Dir, "_build", "test", "lib", "*", "ebin"])).

test_dir() ->
    filename:join([project_dir(), "_build", "test", "lib", "roadrunner", "test"]).

project_dir() ->
    filename:dirname(filename:dirname(filename:absname(escript:script_name()))).
