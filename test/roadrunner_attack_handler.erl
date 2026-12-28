-module(roadrunner_attack_handler).
-moduledoc false.
%% What `scripts/attacks.escript` runs on the server's node: handlers to
%% attack, and what the script asks the node about itself.

-behaviour(roadrunner_handler).
-behaviour(roadrunner_ws_handler).

-export([handle/1, handle_frame/2]).
-export([setup/0, running/0, errors/0, settled/0, mark/0, held/0, sockets_and_places/1, log/2]).
-export([start_peak/0, stop_peak/1, start_queue_peak/0]).

%% A request that must never be served: an attack hides it in another one.
handle(#{path := ~"/hidden"} = Req) ->
    {answer(~"HIDDEN-SERVED"), Req};
%% Reads the body, and answers whether or not that worked.
handle(#{path := ~"/read"} = Req) ->
    case roadrunner_req:read_body(Req) of
        {ok, _Body, Req1} -> {answer(~"read"), Req1};
        {error, _} -> {answer(~"failed"), Req}
    end;
%% Reads the body as `Way` says, and answers with a request that says so or not.
handle(#{path := <<"/way/", Way/binary>>} = Req) ->
    {answer(~"way"), way(Way, Req)};
%% Reads the body in another process and keeps from the server that it did.
handle(#{path := ~"/task"} = Req) ->
    {_, Ref} = spawn_monitor(fun() -> exit(element(1, roadrunner_req:read_body(Req))) end),
    receive
        {'DOWN', Ref, process, _, _} -> {answer(~"task"), Req}
    end;
%% Asks a service on this machine, and gives up after 50 ms.
handle(#{path := <<"/ask/", Port/binary>>} = Req) ->
    {ok, Service} = gen_tcp:connect({127, 0, 0, 1}, binary_to_integer(Port), [
        binary, {active, true}
    ]),
    ok = gen_tcp:send(Service, ~"question"),
    receive
        {tcp, Service, Answer} -> {answer(Answer), Req}
    after 50 -> {answer(~"late"), Req}
    end;
%% Reads the first part's headers and the parameters in them.
handle(#{path := ~"/part"} = Req) ->
    {ok, Headers, Req1} = roadrunner_multipart:read_part(Req),
    {_, Value} = lists:keyfind(~"content-disposition", 1, Headers),
    #{~"name" := Name} = roadrunner_multipart:params(Value),
    {answer(integer_to_binary(byte_size(Name))), Req1};
handle(#{path := ~"/ws"} = Req) ->
    {{websocket, ?MODULE, undefined}, Req};
%% A large body, made anew for each response.
handle(#{path := ~"/fresh"} = Req) ->
    {answer(rand:bytes(100000)), Req};
%% Never to be read: a rule in front of the files says no.
handle(#{path := <<"/private/", _/binary>>} = Req) ->
    {{403, [{~"content-type", ~"text/plain"}], ~"no"}, Req};
handle(#{path := ~"/ip"} = Req) ->
    {answer(iolist_to_binary(io_lib:format("~0p", [roadrunner_req:client_ip(Req)]))), Req};
handle(#{path := ~"/form"} = Req) ->
    case roadrunner_req:read_form(Req) of
        {error, _} -> {answer(~"form refused"), Req};
        _ -> {answer(~"form taken"), Req}
    end;
handle(#{path := ~"/brief"} = Req) ->
    timer:sleep(2),
    {answer(~"brief"), Req};
%% Work that takes a while and does not notice that nobody waits for it, and
%% the same for longer.
handle(#{path := ~"/long_work"} = Req) ->
    work(3000, Req);
handle(#{path := ~"/work"} = Req) ->
    work(300, Req);
handle(#{path := ~"/large"} = Req) ->
    {answer(binary:copy(~"x", 32 * 1048576)), Req};
handle(Req) ->
    {answer(~"hello"), Req}.

work(Ms, Req) ->
    Counters = persistent_term:get(?MODULE),
    ok = counters:add(Counters, 1, 1),
    Running = counters:get(Counters, 1),
    Running > counters:get(Counters, 2) andalso counters:put(Counters, 2, Running),
    timer:sleep(Ms),
    ok = counters:sub(Counters, 1, 1),
    {answer(~"done"), Req}.

way(~"unread", Req) ->
    Req;
way(~"all", Req) ->
    _ = roadrunner_req:read_body(Req),
    Req;
way(~"ten", Req) ->
    _ = roadrunner_req:read_body(Req, #{length => 10}),
    Req;
way(~"ten_told", Req) ->
    told(roadrunner_req:read_body(Req, #{length => 10}), Req);
way(~"chunk", Req) ->
    _ = roadrunner_req:read_body_chunked(Req),
    Req;
way(~"chunk_told", Req) ->
    told(roadrunner_req:read_body_chunked(Req), Req);
way(~"twice", Req) ->
    _ = roadrunner_req:read_body(Req),
    way(~"all", Req);
way(~"elsewhere", Req) ->
    {_, Ref} = spawn_monitor(fun() -> roadrunner_req:read_body(Req) end),
    receive
        {'DOWN', Ref, process, _, _} -> Req
    end;
%% Requests that lost what they knew of their body.
way(~"unread_bare", Req) ->
    maps:remove(body_reader, Req);
way(~"all_bare", Req) ->
    maps:remove(body_reader, way(~"all", Req)).

told({error, _}, Req) -> Req;
told({_, _, Req}, _) -> Req.

handle_frame(#{payload := Payload}, State) ->
    {reply, [{text, integer_to_binary(byte_size(Payload))}], State}.

answer(Body) ->
    {200, [{~"content-type", ~"text/plain"}], Body}.

%% Counts the running `/work` requests, the most at once, and logged errors.
setup() ->
    ok = persistent_term:put(?MODULE, counters:new(3, [])),
    ok = logger:add_handler(?MODULE, ?MODULE, #{level => error}),
    _ = logger:remove_handler(default),
    ok.

log(_Event, _Config) ->
    counters:add(persistent_term:get(?MODULE), 3, 1).

running() ->
    counters:get(persistent_term:get(?MODULE), 2).

errors() ->
    counters:get(persistent_term:get(?MODULE), 3).

%% The node's memory in bytes once every process has collected its garbage.
settled() ->
    _ = [erlang:garbage_collect(Pid) || Pid <- processes()],
    %% The rest is code that a request may have loaded.
    erlang:memory(total) - erlang:memory(code) - erlang:memory(atom).

%% The most memory the node uses until `stop_peak/1`, which returns how many
%% bytes that is over what it was at the start.
start_peak() ->
    Start = erlang:memory(total),
    spawn(fun() -> peak(Start, Start) end).

stop_peak(Pid) ->
    Pid ! {stop, self()},
    receive
        {Pid, More} -> More
    end.

peak(Start, Most) ->
    receive
        {stop, From} -> From ! {self(), Most - Start}
    after 2 -> peak(Start, max(Most, erlang:memory(total)))
    end.

%% The longest mailbox of any process until `stop_peak/1`.
start_queue_peak() ->
    spawn_opt(fun() -> queue_peak(0) end, [{priority, high}]).

queue_peak(Most) ->
    receive
        {stop, From} -> From ! {self(), Most}
    after 5 ->
        Lengths = [N || Pid <- processes(), {_, N} <- [process_info(Pid, message_queue_len)]],
        queue_peak(lists:max([Most | Lengths]))
    end.

%% The processes that run before an attack.
mark() ->
    persistent_term:put({?MODULE, mark}, processes()).

%% What the processes started since hold in bytes, once they have collected
%% their garbage: the connections, and nothing of the node's own.
held() ->
    Pids = processes() -- [self() | persistent_term:get({?MODULE, mark})],
    _ = [erlang:garbage_collect(Pid) || Pid <- Pids],
    Infos = [Info || Pid <- Pids, Info <- [process_info(Pid, [memory, binary])], is_list(Info)],
    Binaries = lists:usort([
        {Id, Size}
     || [_, {binary, Held}] <- Infos, {Id, Size, _} <- Held
    ]),
    lists:sum([Memory || [{memory, Memory}, _] <- Infos]) +
        lists:sum([Size || {_, Size} <- Binaries]).

%% The TCP connections open on the server's side, and those it counts.
sockets_and_places(Listener) ->
    Open = [Port || Port <- erlang:ports(), {ok, _} <- [peer(Port)]],
    #{active_clients := Places} = roadrunner_listener:info(Listener),
    {length(Open), Places}.

peer(Port) ->
    case erlang:port_info(Port, name) of
        {name, "tcp_inet"} -> inet:peername(Port);
        _ -> none
    end.
