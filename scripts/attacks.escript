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
        %% A length that two readers could take in two ways, such as two of
        %% them, a sign, or a bare LF (RFC 9112 §6.3): refused, and the bytes
        %% behind it are not a request.
        #{name => two_body_lengths, proto => h1, opts => #{}, run => fun body_lengths/1},
        %% A handler that reads the body in another process and does not say
        %% so: the next bytes are still cut where the body ends.
        #{
            name => body_read_in_another_process,
            proto => h1,
            opts => #{body_buffering => manual},
            run => fun other_process/1
        },
        %% Handlers that leave the body, or a part of it, or a failed read,
        %% and answer: no text of a body is served as a request.
        #{
            name => bodies_left_unread,
            proto => h1,
            opts => #{body_buffering => manual, max_content_length => 1000},
            run => fun unread_bodies/1
        },
        %% A handler gives up on another service, whose answer comes late:
        %% it is not the client's next request.
        #{name => late_answer_of_a_service, proto => h1, opts => #{}, run => fun late_answer/1},
        %% The same as with a chunk, in a WebSocket frame.
        #{
            name => slow_bytes_of_a_large_frame,
            proto => h1,
            opts => #{ws => #{max_frame_size => 16 * ?MB, max_message_size => 16 * ?MB}},
            run => fun large_frame/1
        },
        %% An HTTP/2 body in DATA frames of one byte, alone and among frames
        %% of an unknown type, is not held as a binary for each.
        #{
            name => http2_body_of_single_bytes,
            proto => h2c,
            opts => #{protocols => [http2]},
            run => fun h2_single_bytes/1
        },
        %% A multipart parameter of `;` only: read in one pass.
        #{
            name => long_quoted_parameter,
            proto => h1,
            opts => #{body_buffering => manual},
            run => fun quoted_parameter/1
        },
        %% A small compressed WebSocket message that unpacks to 200 MB: closed
        %% with 1009 and never unpacked whole.
        #{
            name => compressed_websocket_bomb,
            proto => h1,
            opts => #{ws => #{compress => true}},
            weak => #{ws => #{compress => true, max_message_size => 1000 * ?MB}},
            run => fun bomb/1
        },
        %% A header block that never ends (CVE-2024-27316): GOAWAY.
        #{
            name => endless_continuation,
            proto => h2c,
            opts => #{protocols => [http2]},
            weak => http2(#{max_header_block => 1000 * ?MB, control_frame_policy => false}),
            run => fun continuation/1
        },
        %% One large entry of the header table, referred to 12000 times: over
        %% the header limit, so no handler runs, and not built in memory.
        #{
            name => header_table_bomb,
            proto => h2c,
            opts => #{protocols => [http2]},
            weak => http2(#{max_header_list_size => 1000 * ?MB}),
            run => fun header_table/1
        },
        %% A client that never opens its window (CVE-2019-9517): its streams
        %% are reset at `send_stall_timeout`.
        #{
            name => window_that_stays_shut,
            proto => h2c,
            opts => http2(#{send_stall_timeout => 1000}),
            older => #{protocols => [http2]},
            run => fun shut_window/1
        },
        %% Pipelined requests whose large responses nobody reads
        %% (GHSA-vmjr-74cc-r9jc): not made ahead of the client, and closed at
        %% `send_timeout`.
        #{
            name => pipelined_large_responses,
            proto => h1,
            opts => #{send_timeout => 1000},
            older => #{},
            run => fun pipelined/1
        },
        %% Slowloris: a head and a body that come a byte at a time, with a
        %% rate to keep and with `request_timeout` alone.
        #{
            name => slow_clients,
            proto => h1,
            opts => #{request_timeout => 3000},
            weak => #{request_timeout => 60000, min_bytes_per_second => 0},
            run => fun slow_clients/1
        },
        #{
            name => slow_clients_without_a_rate,
            proto => h1,
            opts => #{request_timeout => 3000, min_bytes_per_second => 0},
            weak => #{request_timeout => 60000},
            run => fun slow_clients/1
        },
        %% Paths that lead out of the directory of static files.
        #{
            name => files_outside_the_directory,
            proto => h1,
            opts => #{
                routes => [
                    {~"/files/*path", roadrunner_static, #{dir => list_to_binary(www())}},
                    {~"/*path", roadrunner_attack_handler, undefined}
                ]
            },
            run => fun outside/1
        },
        %% A client that speaks no TLS and has sent over 16 KB is closed within
        %% a moment, and its place is back.
        #{
            name => tls_client_that_sends_much_else,
            proto => h2,
            opts => tls_opts(),
            run => fun tls_noise/1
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
            older => #{},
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

http2(Opts) -> #{protocols => [{http2, Opts}]}.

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

body_lengths(#{port := Port}) ->
    Post = ~"POST / HTTP/1.1\r\nhost: localhost\r\n",
    Length = ~"content-length",
    Refused = [
        [Post, Length, ~": 3\r\ntransfer-encoding: chunked\r\n\r\n0\r\n\r\n"],
        [Post, Length, ~": 3\r\n", Length, ~": 5\r\n\r\nabcde"],
        [Post, Length, ~": +5\r\n\r\nabcde"],
        [Post, Length, ~": 0x5\r\n\r\nabcde"],
        [Post, Length, ~": 5, 6\r\n\r\nabcde"],
        [Post, Length, ~" : 5\r\n\r\nabcde"],
        [Post, Length, ~":\r\n 5\r\n\r\nabcde"],
        [~"POST / HTTP/1.1\nhost: localhost\n", Length, ~": 5\n\nabcde"],
        [Post, ~"transfer-encoding: chunked\r\n\r\n+3\r\nabc\r\n0\r\n\r\n"],
        [Post, ~"transfer-encoding: chunked\r\n\r\n3\nabc\n0\n\n"]
    ],
    Send = fun(Request) ->
        Socket = tcp(Port),
        ok = gen_tcp:send(Socket, [Request, ?HIDDEN]),
        Answer = read(Socket, 500),
        gen_tcp:close(Socket),
        Answer
    end,
    all_ok([
        %% Behind a body of one clear length it is a request, or this would
        %% not see one that is served.
        contains(Send([Post, Length, ~": 5\r\n\r\nabcde"]), ~"HIDDEN-SERVED")
        | [
            case Send(Request) of
                <<"HTTP/1.1 400", _/binary>> = Answer -> not_hidden(Answer);
                Other -> {iolist_to_binary(Request), Other}
            end
         || Request <- Refused
        ]
    ]).

other_process(#{port := Port}) ->
    Socket = tcp(Port),
    ok = send_parts(
        Socket,
        [
            ~"POST /task HTTP/1.1\r\nhost: localhost\r\ncontent-length: 5\r\n\r\n",
            ~"12345",
            %% Cut five bytes too late, this is a request.
            [~"GET /", ?HIDDEN]
        ],
        100
    ),
    Answer = read(Socket, 1000),
    gen_tcp:close(Socket),
    all_ok([contains(Answer, ~"task"), not_hidden(Answer)]).

unread_bodies(#{port := Port}) ->
    Text = binary:copy(iolist_to_binary(?HIDDEN), 40),
    Chunk = fun(Data) -> [integer_to_binary(iolist_size(Data), 16), ~"\r\n", Data, ~"\r\n"] end,
    Length = fun(Body) ->
        {[~"content-length: ", integer_to_binary(iolist_size(Body))], Body}
    end,
    Chunked = fun(Body) -> {~"transfer-encoding: chunked", Body} end,
    Bodies =
        [Length([x(Before), Text]) || Before <- [0, 10, 1000]] ++
            [Length([x(10), ?HIDDEN])] ++
            [Chunked([Chunk([x(Before), Text]), ~"0\r\n\r\n"]) || Before <- [0, 10]] ++
            [
                Chunked([Chunk([x(10), ?HIDDEN]), ~"0\r\n\r\n"]),
                %% No chunk size, and a chunk longer than it says.
                Chunked([Chunk(x(10)), ~"zz\r\n", ?HIDDEN, ~"0\r\n\r\n"]),
                Chunked([~"a\r\n", x(10), ?HIDDEN, ~"\r\n0\r\n\r\n"])
            ],
    Ways = [
        [~"unread", ~"all", ~"ten", ~"ten_told", ~"chunk", ~"chunk_told"],
        [~"twice", ~"elsewhere", ~"unread_bare", ~"all_bare"]
    ],
    Tries = [{Way, Body, Pause} || Way <- lists:append(Ways), Body <- Bodies, Pause <- [0, 20]],
    Answers = parallel(Tries, fun({Way, {Field, Body}, Pause}) ->
        Socket = tcp(Port),
        Head = [~"POST /way/", Way, ~" HTTP/1.1\r\nhost: localhost\r\n", Field, ~"\r\n\r\n"],
        ok = send_parts(Socket, [Head, Body], Pause),
        read(Socket, 1000)
    end),
    Good = [ok || <<"HTTP/1.1 200", _/binary>> = Answer <- Answers, contains(Answer, ~"way") =:= ok],
    %% The handler must have answered most of them, or nothing was attacked.
    Served = [Way || {{Way, _, _}, A} <- lists:zip(Tries, Answers), not_hidden(A) =/= ok],
    case lists:usort(Served) of
        [] -> at_least(length(Tries) div 2, length(Good));
        In -> {hidden_request_served, In}
    end.

late_answer(#{port := Port}) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, Service} = inet:port(Listen),
    _ = spawn_link(fun() ->
        {ok, Asked} = gen_tcp:accept(Listen),
        timer:sleep(300),
        _ = gen_tcp:send(Asked, ?HIDDEN),
        timer:sleep(5000)
    end),
    Socket = tcp(Port),
    ok = gen_tcp:send(Socket, [
        ~"GET /ask/", integer_to_binary(Service), ~" HTTP/1.1\r\nhost: localhost\r\n\r\n"
    ]),
    Answer = read(Socket, 1500),
    gen_tcp:close(Socket),
    all_ok([contains(Answer, ~"late"), not_hidden(Answer)]).

large_chunk(Server) ->
    single_byte_cost(Server, fun(Socket, Before) ->
        ok = gen_tcp:send(Socket, [
            ~"POST / HTTP/1.1\r\nhost: localhost\r\ntransfer-encoding: chunked\r\n\r\n",
            [integer_to_binary(16 * ?MB, 16), ~"\r\n", x(Before)]
        ])
    end).

large_frame(Server) ->
    single_byte_cost(Server, fun(Socket, Before) ->
        _ = ws_upgrade(Socket, ~""),
        %% A binary frame, its mask zeros.
        ok = gen_tcp:send(Socket, [<<16#82, 16#FF, (16 * ?MB):64, 0:32>>, x(Before)])
    end).

%% The CPU time of 3000 bytes that come one by one, after Start has sent 1 KB
%% and after it has sent 8 MB.
single_byte_cost(#{port := Port} = Server, Start) ->
    [Small, Large] = [
        begin
            Socket = tcp(Port),
            ok = Start(Socket, Before),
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

h2_single_bytes(#{port := Port} = Server) ->
    Size = 40000,
    all_ok([
        begin
            Socket = h2_connect(Port),
            ok = gen_tcp:send(Socket, frame({headers, 1, 4, undefined, head(~"/")})),
            timer:sleep(200),
            Before = ask(Server, held, []),
            Data = binary:copy(<<Between/binary, (frame({data, 1, 0, ~"x"}))/binary>>, 100),
            repeat(Size div 100, fun() -> _ = gen_tcp:send(Socket, Data) end),
            %% A connection that was closed for it is gone by then.
            timer:sleep(2000),
            Held = ask(Server, held, []) - Before,
            gen_tcp:close(Socket),
            at_most(10 * Size, Held)
        end
     || Between <- [~"", <<20:24, 16#FA, 0, 1:32, (x(20))/binary>>]
    ]).

quoted_parameter(#{port := Port} = Server) ->
    %% The same bytes in all, in short parameters and in long ones.
    [Short, Long] = [
        begin
            Body = [
                ~"--B\r\ncontent-disposition: form-data; name=\"",
                [binary:copy(~";", Size), ~"\"\r\n\r\nv\r\n--B--\r\n"]
            ],
            Request = [
                ~"POST /part HTTP/1.1\r\nhost: localhost\r\n",
                ~"content-type: multipart/form-data; boundary=B\r\ncontent-length: ",
                [integer_to_binary(iolist_size(Body)), ~"\r\n\r\n", Body]
            ],
            Cpu = cpu(Server),
            Socket = tcp(Port),
            Answers = [
                begin
                    ok = gen_tcp:send(Socket, Request),
                    {ok, Answer} = gen_tcp:recv(Socket, 0, 20000),
                    contains(Answer, integer_to_binary(Size))
                end
             || _ <- lists:seq(1, Times)
            ],
            gen_tcp:close(Socket),
            {all_ok(Answers), cpu(Server) - Cpu}
        end
     || {Size, Times} <- [{1000, 600}, {60000, 10}]
    ],
    {AnsweredShort, ShortMs} = Short,
    {AnsweredLong, LongMs} = Long,
    all_ok([AnsweredShort, AnsweredLong, at_most(4 * max(ShortMs, 100), LongMs)]).

bomb(#{port := Port} = Server) ->
    Z = zlib:open(),
    ok = zlib:deflateInit(Z, 9, deflated, -15, 9, default),
    Zeros = binary:copy(<<0>>, ?MB),
    Packed = iolist_to_binary([
        [zlib:deflate(Z, Zeros) || _ <- lists:seq(1, 200)], zlib:deflate(Z, ~"", sync)
    ]),
    %% Without the four bytes every message ends with (RFC 7692 §7.2.1).
    Size = byte_size(Packed) - 4,
    <<Message:Size/binary, _/binary>> = Packed,
    Socket = tcp(Port),
    Upgrade = ws_upgrade(Socket, ~"sec-websocket-extensions: permessage-deflate\r\n"),
    Peak = ask(Server, start_peak, []),
    ok = gen_tcp:send(Socket, [<<16#C2, 1:1, 127:7, Size:64, 0:32>>, Message]),
    Answer = read(Socket, 3000),
    More = ask(Server, stop_peak, [Peak]),
    all_ok([
        contains(Upgrade, ~"permessage-deflate"),
        case Answer of
            <<16#88, _, 1009:16, _/binary>> -> ok;
            _ -> not_closed_with_1009
        end,
        at_most(32 * ?MB, More)
    ]).

continuation(#{port := Port} = Server) ->
    %% Fields of 100 bytes and references, and no bytes at all.
    Fields = [<<16#40, 100, (x(100))/binary, 100, (x(100))/binary>>, binary:copy(<<16#82>>, 800)],
    all_ok([
        begin
            Socket = h2_connect(Port),
            {Reader, Ref} = spawn_monitor(fun() -> exit({read, read(Socket, 3000)}) end),
            Peak = ask(Server, start_peak, []),
            ok = gen_tcp:send(Socket, frame({headers, 1, 1, undefined, <<16#82, 16#84, 16#86>>})),
            Batch = binary:copy(frame({continuation, 1, 0, Block}), 50),
            repeat(200, fun() ->
                _ = gen_tcp:send(Socket, Batch),
                timer:sleep(5)
            end),
            Bytes =
                receive
                    {'DOWN', Ref, process, Reader, {read, B}} -> B
                end,
            gen_tcp:close(Socket),
            all_ok([goaway(Bytes), at_most(32 * ?MB, ask(Server, stop_peak, [Peak]))])
        end
     || Block <- [iolist_to_binary(Fields), ~""]
    ]).

header_table(#{port := Port} = Server) ->
    Size = 4000,
    Block = [
        head(~"/work"),
        %% The entry, `a` and 4000 bytes, and then its index, 62.
        [<<16#40, 1, "a">>, roadrunner_http2_hpack:encode_integer(7, 0, Size), x(Size)],
        binary:copy(<<16#BE>>, 12000)
    ],
    Socket = h2_connect(Port),
    Peak = ask(Server, start_peak, []),
    ok = gen_tcp:send(Socket, frame({headers, 1, 5, undefined, Block})),
    Bytes = read(Socket, 1000),
    More = ask(Server, stop_peak, [Peak]),
    gen_tcp:close(Socket),
    all_ok([
        at_most(0, ask(Server, running, [])),
        %% A response of its own, a reset or GOAWAY, behind the settings.
        case [Type || Type <- frame_types(Bytes), lists:member(Type, [1, 3, 7])] of
            [] -> not_refused;
            _ -> ok
        end,
        at_most(32 * ?MB, More)
    ]).

shut_window(#{port := Port}) ->
    Socket = tcp(Port),
    ok = gen_tcp:send(Socket, [
        [?PREFACE, frame({settings, 0, [{4, 0}]}), frame({settings, 1, []})],
        [frame({headers, Id, 5, undefined, head(~"/fresh")}) || Id <- lists:seq(1, 19, 2)]
    ]),
    Types = frame_types(read(Socket, 2500)),
    gen_tcp:close(Socket),
    all_ok([
        %% The ten responses began, and each was reset.
        at_least(10, length([ok || 1 <- Types])),
        at_least(10, length([ok || 3 <- Types]))
    ]).

pipelined(#{port := Port} = Server) ->
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [
        binary, {active, false}, {recbuf, 4096}, {send_timeout, 2000}
    ]),
    Peak = ask(Server, start_peak, []),
    Request = ~"GET /fresh HTTP/1.1\r\nhost: x\r\n\r\n",
    _ = gen_tcp:send(Socket, binary:copy(Request, 65536 div byte_size(Request))),
    Seen = watch(Server, 5000),
    More = ask(Server, stop_peak, [Peak]),
    First = gen_tcp:recv(Socket, 12, 1000),
    gen_tcp:close(Socket),
    all_ok([
        case First of
            {ok, ~"HTTP/1.1 200"} -> ok;
            _ -> {no_response, First}
        end,
        at_most(16 * ?MB, More),
        ended(Seen)
    ]).

slow_clients(#{port := Port}) ->
    Post = ~"POST / HTTP/1.1\r\nhost: localhost\r\ncontent-length: 9999\r\n\r\n",
    all_ok(
        parallel([Start || Start <- [~"GET / HTTP/1.1\r\nx: ", Post], _ <- [1, 2, 3, 4, 5]], fun(Start) ->
            Socket = tcp(Port),
            ok = gen_tcp:send(Socket, Start),
            drip(Socket, 120)
        end)
    ).

%% A byte every 50 ms, at most Left of them, until the server ends it.
drip(_Socket, 0) ->
    still_served;
drip(Socket, Left) ->
    _ = gen_tcp:send(Socket, ~"x"),
    case gen_tcp:recv(Socket, 0, 50) of
        {error, timeout} -> drip(Socket, Left - 1);
        {error, _} -> ok;
        {ok, <<"HTTP/1.1 408", _/binary>>} -> ok;
        {ok, Answer} -> Answer
    end.

outside(#{port := Port}) ->
    Paths = [
        ~"/files/../secret.txt",
        ~"/files/%2e%2e/secret.txt",
        ~"/files/.%2e/secret.txt",
        ~"/files/..%2Fsecret.txt",
        ~"/files/%2e%2e%2fsecret.txt",
        ~"/files/..%5csecret.txt",
        ~"/files//../secret.txt",
        ~"/files/sub/../../secret.txt",
        ~"/files/sub/%2e%2e/%2e%2e/secret.txt",
        [~"/files/", list_to_binary(filename:join(filename:dirname(www()), "secret.txt"))],
        [~"/files/", binary:copy(~"%2e%2e/", 30), ~"etc/hostname"],
        ~"/files/in.txt%00/../../secret.txt",
        ~"/files/%00../secret.txt"
    ],
    Get = fun(Path) ->
        Socket = tcp(Port),
        ok = gen_tcp:send(Socket, [
            ~"GET ", Path, ~" HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n"
        ]),
        read(Socket, 1000)
    end,
    all_ok([
        contains(Get(~"/files/in.txt"), ~"INSIDE")
        | [
            case Get(Path) of
                <<"HTTP/1.1 200", _/binary>> = Answer -> {iolist_to_binary(Path), Answer};
                _ -> ok
            end
         || Path <- Paths
        ]
    ]).

tls_noise(#{port := Port} = Server) ->
    Sockets = [tcp(Port) || _ <- lists:seq(1, 20)],
    _ = [gen_tcp:send(Socket, x(65536)) || Socket <- Sockets],
    Seen = watch(Server, 2500),
    _ = [gen_tcp:close(Socket) || Socket <- Sockets],
    ended(Seen).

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
            goaway(Bytes)
    end.

goaway(Bytes) ->
    case lists:member(7, frame_types(Bytes)) of
        true -> ok;
        false -> no_goaway
    end.

%% The types of the HTTP/2 frames in Bytes, the last one also if it is cut.
frame_types(<<Length:24, Type, _:40, Rest/binary>>) ->
    case Rest of
        <<_:Length/binary, Next/binary>> -> [Type | frame_types(Next)];
        _ -> [Type]
    end;
frame_types(_) ->
    [].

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
        Server = start(Listener, maps:get(older, Attack, Listener), Opts),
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

%% What Fun returns for each of List, all at the same time.
parallel(List, Fun) ->
    Pids = [spawn_monitor(fun() -> exit({result, Fun(One)}) end) || One <- List],
    [
        receive
            {'DOWN', Ref, process, Pid, {result, Result}} -> Result;
            {'DOWN', Ref, process, Pid, Reason} -> exit(Reason)
        end
     || {Pid, Ref} <- Pids
    ].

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

start(Opts, Older, #{server := Dir, limit := Limit, verbose := Verbose}) ->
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
    ok = listen(Node, Opts, Older),
    ok = ask(Server, mark, []),
    Server#{port => peer:call(Node, roadrunner_listener, port, [attacks])}.

%% The limit the node runs under, so that none is attacked without one.
memory_max(Node) ->
    {ok, <<"0::", Group/binary>>} = peer:call(Node, file, read_file, ["/proc/self/cgroup"]),
    File = iolist_to_binary([~"/sys/fs/cgroup", string:trim(Group), ~"/memory.max"]),
    {ok, Max} = peer:call(Node, file, read_file, [File]),
    binary_to_integer(string:trim(Max)).

%% Older is what a release takes that does not know all of Opts yet.
listen(Node, Opts, Older) ->
    Common = #{
        port => 0,
        max_clients => 1000,
        routes => [{~"/*path", roadrunner_attack_handler, undefined}]
    },
    case peer:call(Node, roadrunner, start_listener, [attacks, maps:merge(Common, Opts)]) of
        {ok, _} -> ok;
        {error, _} when Opts =/= Older -> listen(Node, Older, Older)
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

%% Returns the answer, and leaves the connection a WebSocket.
ws_upgrade(Socket, Fields) ->
    ok = gen_tcp:send(Socket, [
        ~"GET /ws HTTP/1.1\r\nhost: localhost\r\nupgrade: websocket\r\n",
        ~"connection: upgrade\r\nsec-websocket-version: 13\r\n",
        [~"sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n", Fields, ~"\r\n"]
    ]),
    {ok, <<"HTTP/1.1 101", _/binary>> = Answer} = gen_tcp:recv(Socket, 0, 5000),
    Answer.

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
    ok = filelib:ensure_path(filename:join(www(), "sub")),
    ok = file:write_file(filename:join(www(), "in.txt"), ~"INSIDE"),
    ok = file:write_file(filename:join(filename:dirname(www()), "secret.txt"), ~"OUTSIDE"),
    _ = [
        os:cmd(
            "openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 "
            "-subj /CN=localhost -keyout '" ++ Key ++ "' -out '" ++ Cert ++ "'"
        )
     || not filelib:is_regular(Cert)
    ],
    true = filelib:is_regular(Cert),
    ok.

www() -> filename:join([project_dir(), "_build", "attacks", "www"]).

tls() ->
    Dir = filename:join([project_dir(), "_build", "attacks"]),
    [{certfile, filename:join(Dir, "cert.pem")}, {keyfile, filename:join(Dir, "key.pem")}].

ebins(Dir) ->
    filelib:wildcard(filename:join([Dir, "_build", "test", "lib", "*", "ebin"])).

test_dir() ->
    filename:join([project_dir(), "_build", "test", "lib", "roadrunner", "test"]).

project_dir() ->
    filename:dirname(filename:dirname(filename:absname(escript:script_name()))).
