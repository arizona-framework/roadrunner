-module(roadrunner_leftovers).
-moduledoc false.

%% What one request leaves in its process for the next one.
%%
%% All requests of an HTTP/1.1 connection run in the connection's process, one
%% after the other, and behind a proxy they can come from different users. So
%% what a handler or a middleware put into the process dictionary is taken out
%% once its response is finished. HTTP/2 and HTTP/3 run each request in a
%% process of its own and have nothing to clear.
%%
%% Not covered are process flags, links, monitors, timers, and what else a
%% handler opened in its process. Before a handler that waits for messages the
%% connection goes on in a new process (`roadrunner_fresh_process`), which takes
%% over the dictionary (`handed_on/1`).

-export([kept/0, forget/1, drop_messages/1, handed_on/1, take_over/1]).

-export_type([kept/0, handed_on/0]).

%% What the process had before its first request, with the values: the entries
%% of `proc_lib`, and those that an event handler put there as the connection was
%% accepted.
-record(kept, {
    ancestors :: term(),
    initial_call :: term(),
    label :: term(),
    leader :: pid(),
    others :: #{term() => term()}
}).

-opaque kept() :: #kept{}.

%% What the next process of a connection takes over: the group leader the first one
%% had, and the dictionary.
-opaque handed_on() :: {pid(), [{term(), term()}]}.

%% Taken once for each connection, before it serves.
-spec kept() -> kept().
kept() ->
    Kept = #kept{
        ancestors = get('$ancestors'),
        initial_call = get('$initial_call'),
        label = get('$process_label'),
        leader = group_leader(),
        others = #{}
    },
    Others = [Entry || Entry <- get(), not known(Entry, Kept), stays(Entry)],
    Kept#kept{others = maps:from_list(Others)}.

%% Two entries go after each request also when an event handler left them at the
%% accept: the random seed, which would repeat the numbers, and the logger's
%% metadata, which tells of one request. A line that is logged before the next
%% request is read, or as it is refused, would name the client before.
-spec stays({term(), term()}) -> boolean().
stays({rand_seed, _}) -> false;
stays({'$logger_metadata$', _}) -> false;
stays(_Entry) -> true.

%% Take out all that was not there before the first request, and put back what
%% was changed. What an event handler left at the accept comes back also when it
%% was taken out; most connections have nothing of that kind.
%%
%% It runs after every request, so it is one pass over the few entries there are.
-spec forget(kept()) -> ok.
forget(Kept) ->
    forget(get(), Kept).

%% Drop the messages that came too late for the handler that waited for them. The
%% connection's own reads do so while they wait, but the next request can be here
%% already, pipelined: read with the last one, or as a message of the socket that
%% is ahead of the late one. A drain and what the socket sent stay for the
%% connection. A message can still come later, while the next handler runs.
-spec drop_messages(roadrunner_transport:socket()) -> ok.
drop_messages(Socket) ->
    drop_messages_but(roadrunner_transport:message_socket(Socket)).

-spec drop_messages_but(term()) -> ok.
drop_messages_but(MSock) ->
    receive
        Message when
            not is_tuple(Message);
            tuple_size(Message) < 2;
            element(1, Message) =/= roadrunner_drain, element(2, Message) =/= MSock
        ->
            drop_messages_but(MSock)
    after 0 -> ok
    end.

-spec forget([{term(), term()}], kept()) -> ok.
forget([], #kept{others = Others}) when map_size(Others) =:= 0 ->
    ok;
forget([], #kept{others = Others}) ->
    maps:foreach(fun put_back/2, Others);
forget([Entry | Entries], Kept) ->
    case known(Entry, Kept) of
        true -> ok;
        false -> restore(Entry, Kept)
    end,
    forget(Entries, Kept).

%% An entry that is as it should be. Those that Roadrunner puts into an
%% HTTP/1.1 connection's process are named by their module: a new one has to be
%% added here.
-spec known({term(), term()}, kept()) -> boolean().
known({{roadrunner_conn, _}, _}, _Kept) -> true;
known({{roadrunner_http1, _}, _}, _Kept) -> true;
known({{roadrunner_route_keeper, _}, _}, _Kept) -> true;
known({'$ancestors', Value}, #kept{ancestors = Value}) -> true;
known({'$initial_call', Value}, #kept{initial_call = Value}) -> true;
known({'$process_label', Value}, #kept{label = Value}) -> true;
known(_Entry, _Kept) -> false.

-spec restore({term(), term()}, kept()) -> ok.
restore({'$ancestors', _}, #kept{ancestors = Value}) ->
    put_back('$ancestors', Value);
restore({'$initial_call', _}, #kept{initial_call = Value}) ->
    put_back('$initial_call', Value);
restore({'$process_label', _}, #kept{label = Value}) ->
    put_back('$process_label', Value);
restore({Key, _}, #kept{others = Others}) when is_map_key(Key, Others) ->
    ok;
restore({Key, _}, _Kept) ->
    _ = erase(Key),
    ok.

%% `undefined` for an entry of `proc_lib` that was not there.
-spec put_back(term(), term()) -> ok.
put_back(Key, undefined) ->
    _ = erase(Key),
    ok;
put_back(Key, Value) ->
    _ = put(Key, Value),
    ok.

%% The dictionary of a connection that goes on in a new process: all that is in it
%% after `forget/1`, and what the request at hand has put there since. The keepers of
%% routes know the keys they gave to the connection by its process, so the new one asks
%% for keys of its own.
-spec handed_on(kept()) -> handed_on().
handed_on(#kept{leader = Leader}) ->
    {Leader, [Entry || Entry <- get(), not is_route_key(Entry)]}.

-spec is_route_key({term(), term()}) -> boolean().
is_route_key({{roadrunner_route_keeper, _}, _}) -> true;
is_route_key(_Entry) -> false.

%% In the new process, which starts with the group leader the last one had at its end.
-spec take_over(handed_on()) -> ok.
take_over({Leader, Entries}) ->
    true = group_leader(Leader, self()),
    lists:foreach(fun({Key, Value}) -> _ = put(Key, Value) end, Entries).
