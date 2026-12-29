-module(roadrunner_test_node_stop).
-moduledoc """
A node that stops while a listener with `tls` serves, for
`roadrunner_drain_registry_SUITE`. `stop_node/2` runs on that node.

A node stops its applications in the reverse order of their start. This one is
started after Roadrunner and before the listener, which starts `ssl`. So its
`prep_stop/1` runs when `ssl` has stopped and Roadrunner has not. There a client
connects, and what becomes of the listener goes into a file.
""".

-behaviour(application).

-export([stop_node/2]).
-export([start/2, prep_stop/1, stop/1]).

-define(NAME, node_stop).

-spec stop_node(file:filename(), roadrunner_listener:opts()) -> ok.
stop_node(Dir, Opts) ->
    {ok, _} = application:ensure_all_started(roadrunner),
    ok = application:load(
        {application, ?MODULE, [
            {vsn, "1"},
            {registered, []},
            {applications, [kernel, stdlib, roadrunner]},
            {mod, {?MODULE, Dir}}
        ]}
    ),
    ok = application:start(?MODULE),
    ok = logger:add_handler(?MODULE, logger_std_h, #{
        level => error, config => #{file => filename:join(Dir, "errors.log")}
    }),
    {ok, _} = roadrunner:start_listener(?NAME, Opts#{
        port => 0, num_acceptors => 1, routes => roadrunner_hello_handler
    }),
    init:stop().

start(_Type, Dir) ->
    {ok, proc_lib:spawn_link(fun() -> receive
        after infinity -> ok
        end end), Dir}.

prep_stop(Dir) ->
    undefined = whereis(ssl_sup),
    Listener = whereis(?NAME),
    Port = roadrunner_listener:port(?NAME),
    Monitor = monitor(process, Listener),
    {ok, _} = gen_tcp:connect({127, 0, 0, 1}, Port, []),
    Reason =
        receive
            {'DOWN', Monitor, process, Listener, Ended} -> Ended
        end,
    Child = child_after(Listener),
    ok = logger_std_h:filesync(?MODULE),
    ok = file:write_file(
        filename:join(Dir, "ended.term"), io_lib:format("~tp.~n", [{Reason, Child}])
    ),
    Dir.

stop(_Dir) ->
    ok.

%% What the supervisor has in place of the listener that ended.
child_after(Listener) ->
    case lists:keyfind(?NAME, 1, supervisor:which_children(roadrunner_sup)) of
        {?NAME, Listener, _, _} -> child_after(Listener);
        {?NAME, Child, _, _} -> Child
    end.
