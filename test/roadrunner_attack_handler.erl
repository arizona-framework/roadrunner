-module(roadrunner_attack_handler).
-moduledoc false.
%% What `scripts/attacks.escript` runs on the server's node: handlers to
%% attack, and what the script asks the node about itself.

-behaviour(roadrunner_handler).

-export([handle/1]).
-export([setup/0, running/0, errors/0, settled/0, mark/0, held/0, sockets_and_places/1, log/2]).

%% A request that must never be served: an attack hides it in another one.
handle(#{path := ~"/hidden"} = Req) ->
    {answer(~"HIDDEN-SERVED"), Req};
%% Reads the body, and answers whether or not that worked.
handle(#{path := ~"/read"} = Req) ->
    case roadrunner_req:read_body(Req) of
        {ok, _Body, Req1} -> {answer(~"read"), Req1};
        {error, _} -> {answer(~"failed"), Req}
    end;
%% Work that takes a while and does not notice that nobody waits for it.
handle(#{path := ~"/work"} = Req) ->
    Counters = persistent_term:get(?MODULE),
    ok = counters:add(Counters, 1, 1),
    Running = counters:get(Counters, 1),
    Running > counters:get(Counters, 2) andalso counters:put(Counters, 2, Running),
    timer:sleep(300),
    ok = counters:sub(Counters, 1, 1),
    {answer(~"done"), Req};
handle(#{path := ~"/large"} = Req) ->
    {answer(binary:copy(~"x", 32 * 1048576)), Req};
handle(Req) ->
    {answer(~"hello"), Req}.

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
