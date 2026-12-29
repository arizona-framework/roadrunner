-module(roadrunner_leftovers_tests).

-include_lib("eunit/include/eunit.hrl").

%% A process that `proc_lib` did not start has none of its entries, so none is
%% put back.
a_plain_process_gets_no_entries_test_() ->
    {spawn, fun() ->
        Before = [erase(Key) || Key <- ['$ancestors', '$initial_call', '$process_label']],
        Kept = roadrunner_leftovers:kept(),
        ok = proc_lib:set_label(mine),
        _ = put('$ancestors', mine),
        _ = put('$initial_call', mine),
        ok = roadrunner_leftovers:forget(Kept),
        ?assertEqual([], [
            Key
         || Key <- get_keys(), lists:member(Key, ['$ancestors', '$initial_call', '$process_label'])
        ]),
        Before
    end}.

%% With a request here already, nothing else would take these out: the drain and
%% the socket's own messages are the connection's.
messages_of_the_connection_stay_test_() ->
    {spawn, fun() ->
        {ok, LSock} = gen_tcp:listen(0, []),
        Mine = [{roadrunner_drain, 1}, {tcp, LSock, ~"next"}, {tcp_closed, LSock}],
        _ = [self() ! Message || Message <- [late, hd(Mine), {late, alice} | tl(Mine)] ++ [{late}]],
        ok = roadrunner_leftovers:drop_messages({gen_tcp, LSock}),
        ?assertEqual({messages, Mine}, process_info(self(), messages)),
        ok = gen_tcp:close(LSock)
    end}.
