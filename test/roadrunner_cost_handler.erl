-module(roadrunner_cost_handler).
-moduledoc false.
%% What `scripts/cost.escript` runs on the server's node: a handler with small
%% fixed answers, so what is measured is the server's own work on the request,
%% a sampler of the node's memory, and an event handler for the count of words.

-behaviour(roadrunner_event_handler).

-export([handle/1, handle_frame/2, unary/2, stream/2]).
-export([start_sampler/0, stop_sampler/1]).
%% How many bytes the answer to a path has.
-export([size/1]).
-export([handle_event/2]).
%% Called by its full name, so that the compiler does not see the term go to waste.
-export([garbage/2]).

handle(#{path := ~"/ws"} = Req) ->
    {{websocket, ?MODULE, undefined}, Req};
handle(#{path := ~"/large"} = Req) ->
    {answer(binary:copy(~"x", 262144)), Req};
handle(#{path := ~"/pieces"} = Req) ->
    {{stream, 200, [{~"content-type", ~"text/plain"}], fun pieces/1}, Req};
handle(#{path := ~"/json"} = Req) ->
    {answer(binary:copy(~"{\"id\":1,\"name\":\"abc\"},", 60)), Req};
handle(#{path := ~"/encode"} = Req) ->
    Items = [#{id => Id, name => ~"abc", tags => [~"a", ~"b"]} || Id <- lists:seq(1, 60)],
    {roadrunner_resp:json(200, Items), Req};
handle(#{path := <<"/page/", Rows/binary>>} = Req) ->
    {roadrunner_resp:json(200, page(Rows)), Req};
handle(#{path := ~"/upload", body := Body} = Req) ->
    {answer(integer_to_binary(iolist_size(Body))), Req};
handle(#{path := <<"/garbage/", Words/binary>>} = Req) ->
    _ = ?MODULE:garbage(binary_to_integer(Words), []),
    {answer(~"hello"), Req};
handle(Req) ->
    {answer(~"hello"), Req}.

size(~"/") -> 5;
size(~"/json") -> 60 * 22;
size(~"/large") -> 262144;
size(~"/pieces") -> 20 * 200;
size(~"/events") -> roadrunner_cost_loop_handler:size();
size(<<"/page/", Rows/binary>>) -> iolist_size(json:encode(page(Rows))).

%% About 39 bytes of JSON a row.
page(Rows) ->
    [
        #{id => Id, name => ~"abc", tags => [~"a", ~"b"]}
     || Id <- lists:seq(1, binary_to_integer(Rows))
    ].

%% 20 pieces of 200 bytes, each a write of its own.
pieces(Send) ->
    Piece = binary:copy(~"x", 200),
    lists:foreach(fun(_) -> ok = Send(Piece, nofin) end, lists:seq(1, 19)),
    Send(Piece, fin).

%% A term of exactly so many words, 0 or at least 2.
garbage(0, Term) -> Term;
garbage(Words, Term) when Words rem 2 =:= 1 -> garbage(Words - 3, {Term, Words});
garbage(Words, Term) -> garbage(Words - 2, [Words | Term]).

%% A WebSocket message is answered with its size, or as a request for garbage.
handle_frame(#{opcode := text, payload := <<"/garbage/", Words/binary>>}, State) ->
    _ = ?MODULE:garbage(binary_to_integer(Words), []),
    {reply, [{text, ~"hello"}], State};
handle_frame(#{opcode := Opcode, payload := Payload}, State) when
    Opcode =:= text; Opcode =:= binary
->
    {reply, [{text, integer_to_binary(byte_size(Payload))}], State}.

%% The gRPC method: the request back.
unary(Message, Stream) ->
    {reply, Message, Stream}.

%% The gRPC method that streams: the request back ten times.
stream(Message, Stream) ->
    {ok,
        lists:foldl(
            fun(_, Acc) -> roadrunner_grpc:send(Message, Acc) end, Stream, lists:seq(1, 10)
        )}.

answer(Body) ->
    {200, [{~"content-type", ~"text/plain"}], Body}.

%% Words are counted as a collection takes them. The process that served a request may
%% end without one, so it collects as the request ends.
handle_event(Event, _Args) when Event =:= request_stop; Event =:= request_exception ->
    true = erlang:garbage_collect(),
    ok;
handle_event(_Event, _Args) ->
    ok.

%% Sample the memory of binaries and of the whole node until `stop_sampler/1`,
%% which returns the highest of each, in bytes.
start_sampler() ->
    spawn(fun() -> sample({0, 0}) end).

stop_sampler(Sampler) ->
    Ref = make_ref(),
    Sampler ! {stop, self(), Ref},
    receive
        {Ref, Peak} -> Peak
    end.

sample({Binary, Total}) ->
    Peak = {max(Binary, erlang:memory(binary)), max(Total, erlang:memory(total))},
    receive
        {stop, From, Ref} -> From ! {Ref, Peak}
    after 5 -> sample(Peak)
    end.
