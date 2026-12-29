-module(roadrunner_grpc).
-moduledoc """
gRPC services on roadrunner's HTTP/2 and HTTP/3 listeners.

`routes/1` turns `roadrunner_grpc_service` modules into routes, one per
service, under `/package.Service/:method`:

```erlang
roadrunner_listener:start_link(my_listener, #{
    port => 50051,
    protocols => [http2],
    body_buffering => manual,
    routes => roadrunner_grpc:routes(#{services => [greeter]})
}).
```

A call runs its method on the request's own process with a `t:stream/0`,
which `recv/1` reads the requests from and `send/2` writes the responses
to. The core moves bytes: the codec, picked by the request's
`content-type` from the route's `codecs`, turns them into messages
(`roadrunner_grpc_codec`). With no `codecs`, `roadrunner_grpc_codec_raw`
hands a method the bytes.

## Options

`routes/1` takes `services`, the service modules (or
`t:roadrunner_grpc_service:descriptor/0` maps, for a service built at
runtime), and passes the rest to every service's route; `init_route/1`
checks them when the routes compile, and a bad one stops the listener
from starting:

- `codecs`: the `roadrunner_grpc_codec` modules the services speak, by
  default `[roadrunner_grpc_codec_raw]`
- `max_message_size`: the largest request message, in bytes, by default
  4 MiB, compressed and decompressed alike; a larger one ends the call
  with `RESOURCE_EXHAUSTED`
- `send_compression`: how the response messages are compressed, `gzip`,
  `deflate` or by default `identity`, none (see Compression)
- `health`: `true` adds gRPC's health service (`roadrunner_grpc_health`)
  to the routes; by default `false`
- `reflection`: `true` adds gRPC's server reflection
  (`roadrunner_grpc_reflection`) to the routes; by default `false`
- `max_content_length`: the most a call's requests may add up to, in bytes,
  for `routes/1` to set on each route, past which the call ends with
  `RESOURCE_EXHAUSTED`; by default `infinity`: gRPC has no such total, a
  client or bidi stream may go on for as long as it lives, and
  `max_message_size` bounds what one message holds. With `auto`
  buffering, where the body is read whole before the call starts, a call
  is held to the listener's `max_content_length` instead of `infinity`,
  and one over the cap is answered `413`
- `middlewares`: route middlewares (`roadrunner_middleware`) for every
  route `routes/1` returns, the health and reflection ones among them;
  one answers a call with a gRPC status with `reject/3`
- `max_concurrent_requests` and `overload_mode`: a ceiling on the calls
  each service runs at once, for `routes/1` to set on each service's
  route (see `t:roadrunner_router:route/0`). Each service counts its own
  calls, whatever method they name. A call over it is answered `503`
  before its method runs, which a gRPC client reports as `UNAVAILABLE`,
  a status it may retry. With `body_buffering => manual` a call that waits
  in queue mode holds at most one stream window of its messages (64 KB on
  HTTP/2, 256 KB by default on HTTP/3); with `auto` its whole body is read
  first. By default no ceiling

The health and reflection routes keep the defaults: the other shared
options apply to the services' routes. A ceiling never applies to them,
so a health check is answered while the services are at theirs. Their
requests are a name or two, so a message is held to 4 KB for health and
16 KB for reflection, compressed and decompressed alike.

## Body buffering

With `body_buffering => manual` a call reads its requests as they come, so
client streams and bidi streams flow both ways; a dedicated gRPC listener
is the place for it. With `auto`, the default, the whole request body is
read before the method runs, which suits unary and server-streaming calls
and a client stream that fits the listener's `max_content_length`.

## What the client gets

A call answers `:status 200` and ends with the gRPC status in its
trailers: `OK` when the method returns normally, the status of an
`{error, Status, Message, Stream}` (or `{error, Status, Message, Details,
Stream}`, with gRPC's rich error details, `t:details/0`), `INTERNAL`
when the method crashes.
A call that fails before any response is answered Trailers-Only, the
status in the response headers. The rest is answered as HTTP: `505` over
HTTP/1.1, the router's `405` for a method other than `POST` (`routes/1`
sets `methods`; `handle/1` answers it the same way as a handler of its
own), `415` for a
`content-type` none of the codecs speak, the router's `404` for an
unknown service, and `500` for response headers over the client's
SETTINGS_MAX_HEADER_LIST_SIZE. An unknown method of a known service is `UNIMPLEMENTED`,
as is a `grpc-encoding` other than `identity`, `gzip` and `deflate`.

A `grpc-timeout` is the call's deadline. A read still waiting then ends
the call with `DEADLINE_EXCEEDED`; a call still running a second later is
cancelled, as grpc-go and grpc-java do at the deadline: its stream is reset
(`RST_STREAM` with `CANCEL` over HTTP/2, `H3_REQUEST_CANCELLED` over
HTTP/3) and the method stops at its next write or read. Without a timeout
a call may run for as long as the client stays connected. The deadline
counts from when the request's headers arrived, so time spent waiting for
the body (`auto` buffering), for an in-flight slot or in middlewares
counts too: a call whose deadline passed before the method would start
ends with `DEADLINE_EXCEEDED` without running it.

## The method's process

`recv/1` waits for the next request. A method that waits on messages of
its own at the same time (a bidi chat that also pushes what others say)
asks for it with `recv_async/1` instead and hands what it receives to
`info/2`, which makes the request message of it, and also tells the call
cancelled or the listener draining. The stream belongs to the call's
process, which is the one to `send/2`. A client that cancels the call (or
goes away) stops the method on its next write, quietly: there is no one
left to answer. A method that waits on messages of its own learns of it
from `info/2` (or `cancelled/2`). A request that ends the call (too large,
malformed, past its deadline) is thrown out of `recv/1` and `info/2` to
end the call with its status, so a method should not catch everything
around them.

## Compression

A request's messages may be compressed with `gzip` or `deflate` (the zlib
structure, gRPC's compression.md), as its `grpc-encoding` says; one that
does not decompress ends the call with `INTERNAL`. A response says it reads
all three in `grpc-accept-encoding`. Its own messages are compressed with
the route's `send_compression`, or what `set_send_compression/2` picks for
the call, when the client's `grpc-accept-encoding` lists it, and sent as
they are otherwise; `send/3` with `#{compress => false}` sends one as it
is, to keep a secret out of a compressed stream. `recv_compressed/1` says
whether the message `recv/1` or `info/2` returned last came compressed, a
unary or server-streaming method's request among them.

## Events

A call emits `grpc_call_start` as it starts, then exactly one
`grpc_call_stop` or `grpc_call_exception` as it ends, to the node's
`roadrunner_event_handler`, which has their arguments. A request answered
before the call starts (an HTTP refusal, a middleware's `reject/3`)
emits neither: its request events report it.

## Metadata

`metadata/1` is the request's custom metadata, without the HTTP/2 and gRPC
headers; `set_headers/2` and `set_trailers/2` add the response's, with
names of `0-9`, `a-z`, `_`, `-` and `.` other than the ones gRPC sets
(`grpc-status`, say) and values of printable ASCII with no space at either
end; others raise, so the call ends `INTERNAL`. A `grpc-retry-pushback-ms`
trailer tells a client that retries the call how long to wait first.
A metadata name ending in `-bin` carries bytes: its value is base64 on the
wire and plain bytes here, both ways; a request's comma-separated values
are each an entry, and one that is not base64 ends the call with
`INTERNAL` before the method runs. `request/1` is the call's HTTP request,
to read what the metadata leaves out: the client's certificate, the
`request_id`, what a middleware put on the request.
""".

-behaviour(roadrunner_handler).

-export([routes/1, init_route/1, handle/1]).
-export([recv/1, send/2, send/3, metadata/1, set_headers/2, set_trailers/2, deadline/1, peer/1]).
-export([request/1, reject/3, reject/4]).
-export([set_send_compression/2, cancelled/2, recv_compressed/1]).
-export([recv_async/1, info/2]).
-export([reflection_index/1]).
-export([reset_why/1]).

-export_type([opts/0, status/0, stream/0, encoding/0, info/0, details/0, reject_opts/0]).

-define(MAX_MESSAGE_SIZE, 4194304).
%% The largest reply message, with its 5-byte prefix, that goes out in one
%% write with the response's headers and status (`reply/2`): one HTTP/2 DATA
%% frame's worth. The call does not wait for that write; a larger message is
%% waited for, so its client's reading, or the call's deadline, ends the call.
-define(WHOLE_REPLY, 16384).
%% Where the call's process keeps the response's body writer once it
%% started, or `sent` for a reply that went out whole.
-define(SEND_KEY, {?MODULE, send}).
%% Where it keeps the timer that cancels the call at its deadline, with
%% when a reset counts as the deadline's (`gone/0`).
-define(TIMER_KEY, {?MODULE, deadline_timer}).
%% A stream gone this close to the call's deadline, or later, is the
%% deadline's (`gone/0`). The deadline counts from when the request's
%% headers arrived, to the millisecond: after the request's way here. A
%% client that cancels as its own deadline passes (grpc-go, grpc-java) has
%% its reset here that much before roadrunner's deadline, less the reset's
%% own way. The slack covers that gap.
-define(DEADLINE_SLACK, 50).
%% When `cancelled/2` told the method the call is over, which takes the
%% message that said so from the mailbox (`stream_gone/1`, `gone/0`), and
%% why its connection reset the stream, when the message said
%% (`roadrunner_stream_worker:reset_why()`).
-define(GONE_KEY, {?MODULE, gone}).
%% And the call's event span, the client's `grpc-encoding`, and the request
%% and response messages so far, counted and summed in bytes, until the call
%% ends (`call_ended/1`).
-define(CALL_KEY, {?MODULE, call}).
%% And its monitor of the connection (`cancelled/2`).
-define(CONN_KEY, {?MODULE, connection}).
%% How long after its deadline a call still running is cancelled. The
%% client stopped waiting at the deadline; the cancel ends the stream and
%% stops the method at its next write or read, after a read waiting at the
%% deadline had the time to answer.
-define(CANCEL_GRACE, 1000).
%% The largest request message of the health service, which names a service,
%% and of reflection, which names a host and a file or a symbol.
-define(HEALTH_MAX_MESSAGE_SIZE, 4096).
-define(REFLECTION_MAX_MESSAGE_SIZE, 16384).
-define(OPTS, [service, codecs, max_message_size, send_compression, reflection]).

-doc """
The options `routes/1` takes: `services`, and the route options shared by
every service (see the moduledoc).
""".
-type opts() :: #{
    services := [module() | roadrunner_grpc_service:descriptor()],
    codecs => [module()],
    max_message_size => pos_integer(),
    max_content_length => roadrunner_router:body_limit(),
    middlewares => roadrunner_middleware:middlewares(),
    max_concurrent_requests => roadrunner_listener:positive_limit(),
    overload_mode => roadrunner_router:overload_mode(),
    send_compression => encoding(),
    health => boolean(),
    reflection => boolean()
}.

-doc """
A gRPC status (gRPC's statuscodes.md), the codes 0 to 16 by name: `ok` is
0, `deadline_exceeded` 4, `unimplemented` 12, `internal` 13.
""".
-type status() ::
    ok
    | cancelled
    | unknown
    | invalid_argument
    | deadline_exceeded
    | not_found
    | already_exists
    | permission_denied
    | resource_exhausted
    | failed_precondition
    | aborted
    | out_of_range
    | unimplemented
    | internal
    | unavailable
    | data_loss
    | unauthenticated.

-record(route, {
    %% The service's full name, `package.Service`.
    name :: binary(),
    service :: module(),
    rpcs :: #{binary() => {atom(), roadrunner_grpc_service:kind(), term(), term()}},
    codecs :: #{binary() => module()},
    max_message_size :: pos_integer(),
    send_compression :: encoding(),
    %% What the reflection service answers from, on its own routes.
    reflection = undefined :: roadrunner_grpc_reflection:index() | undefined
}).

%% What a call decides when it starts and never changes after: the
%% codec, the method's types, the caps and deadline, the client's
%% metadata and encodings, and the monitor of its connection. Kept apart
%% from `#stream{}` so each update of that record, a few per message,
%% copies one field for all of them.
-record(grpc_cfg, {
    codec :: module(),
    content_type :: binary(),
    input :: term(),
    output :: term(),
    max_message_size :: pos_integer(),
    deadline :: integer() | infinity,
    %% The monitor of the client's connection (`cancelled/2`).
    connection = undefined :: reference() | undefined,
    %% The request's custom metadata, `-bin` values decoded.
    metadata = [] :: roadrunner_http:headers(),
    %% How the client compresses its messages (its `grpc-encoding`).
    recv_encoding = identity :: encoding(),
    accepted = [] :: [encoding()],
    %% Whether the call reports events: a handler other than the no-op one
    %% was set as it started. One that does not keeps no count, span or
    %% ending (`call/4`).
    events = false :: boolean()
}).

-record(stream, {
    %% The call's fixed settings, see `#grpc_cfg{}`.
    cfg :: #grpc_cfg{},
    req :: roadrunner_req:request(),
    %% Request bytes read and not yet a whole message.
    buffer = <<>> :: binary(),
    %% How long the buffer has to be before a look at it can tell more than
    %% the last one did (`next/1`).
    need = 0 :: non_neg_integer(),
    %% Whether the request body has ended.
    eof = false :: boolean(),
    %% Whether the message `recv/1` returned last came compressed.
    compressed = false :: boolean(),
    %% The read `recv_async/1` asked for and `info/2` has yet to take in:
    %% the next DATA the connection was asked for, with the timer of the
    %% call's deadline (`undefined` without one), or bytes to read at once,
    %% which a message sent to the call's own process stands for.
    pending = undefined ::
        undefined | {demand, reference() | undefined} | {ready, reference()},
    %% How the response's messages are compressed, and the encodings the
    %% client reads (its `grpc-accept-encoding`).
    send_encoding = identity :: encoding(),
    headers = [] :: roadrunner_http:headers(),
    trailers = [] :: roadrunner_http:headers(),
    %% The response's body writer once its headers went out.
    send = undefined :: roadrunner_handler:send_fun() | undefined
}).

-doc """
A gRPC call as a method sees it: what it reads the call's messages and
metadata from, and what it replies through. Treat as opaque.
""".
-opaque stream() :: #stream{}.

%% How a call ended with a status, or with none: for its events.
-type ending() :: {status(), binary(), roadrunner_event_handler:grpc_stop_reason()}.

-doc """
gRPC's rich error details (google.rpc.Status's `details`): each a
`google.protobuf.Any`, as `{TypeUrl, Value}`, `TypeUrl` naming the
detail's message type (`~"type.googleapis.com/google.rpc.BadRequest"`,
say) and `Value` that message's own encoded bytes. They go to the client
in `grpc-status-details-bin`, as a google.rpc.Status whose code and
message are the call's status and message.
""".
-type details() :: [{TypeUrl :: binary(), Value :: iodata()}].

-doc """
What `reject/4` adds to a rejection: `details`, gRPC's rich error details
(`t:details/0`), and `trailers`, metadata sent with the status as
`set_trailers/2` takes it (`grpc-retry-pushback-ms`, say).
""".
-type reject_opts() :: #{details => details(), trailers => roadrunner_http:headers()}.

-doc "How a message is compressed: `identity` (not), `gzip` or `deflate`.".
-type encoding() :: identity | gzip | deflate.

-doc """
What `info/2` makes of a message the method's process received: the
next request message, a part of one (with the rest asked for), the end of
the requests, the call cancelled, the listener draining, or a message
that is not the call's.
""".
-type info() ::
    {message, term(), stream()}
    | {more, stream()}
    | {eof, stream()}
    | cancelled
    | drain
    | ignore.

-doc """
The routes for `Opts`'s `services`, one per service, at
`/package.Service/:method`, answering `POST` only: `max_content_length`,
`max_concurrent_requests` and `overload_mode` set on each service's route,
`middlewares` on each route, the health and reflection ones among them,
the other options its state.
""".
-spec routes(opts()) -> roadrunner_router:routes().
routes(#{services := Services} = Opts) when is_list(Services) ->
    Shared = maps:without(
        [
            services,
            max_content_length,
            middlewares,
            max_concurrent_requests,
            overload_mode,
            health,
            reflection
        ],
        Opts
    ),
    Keys = route_keys(Opts),
    Health = health_route(Opts, Keys),
    Health ++
        reflection_routes(Opts, Services, Health, Keys) ++
        [
            Keys#{
                path => <<"/", (service_name(Service, Services))/binary, "/:method">>,
                handler => ?MODULE,
                methods => [~"POST"],
                state => Shared#{service => Service}
            }
         || Service <- Services
        ];
routes(Opts) ->
    error({invalid_grpc_opts, Opts}).

%% The route keys of the services' routes: `max_content_length`, by
%% default `infinity`, `middlewares`, `max_concurrent_requests` and
%% `overload_mode`, which the router checks as the routes compile. The
%% health and reflection routes take the `middlewares` only.
-spec route_keys(map()) -> map().
route_keys(#{middlewares := Middlewares}) when not is_list(Middlewares) ->
    error({invalid_grpc_opt, middlewares, Middlewares});
route_keys(Opts) ->
    maps:merge(
        #{max_content_length => infinity},
        maps:with(
            [max_content_length, middlewares, max_concurrent_requests, overload_mode], Opts
        )
    ).

%% The health service's route, with `health => true`: it speaks its own
%% protobuf messages, so it takes the raw codec whatever the services use.
-spec health_route(map(), map()) -> roadrunner_router:routes().
health_route(#{health := true}, Keys) ->
    [
        (maps:with([middlewares], Keys))#{
            path => <<"/", (roadrunner_grpc_health:name())/binary, "/:method">>,
            handler => ?MODULE,
            methods => [~"POST"],
            state => #{
                service => roadrunner_grpc_health,
                max_message_size => ?HEALTH_MAX_MESSAGE_SIZE
            }
        }
    ];
health_route(#{health := false}, _Keys) ->
    [];
health_route(#{health := Other}, _Keys) ->
    error({invalid_grpc_opt, health, Other});
health_route(#{}, _Keys) ->
    [].

%% Reflection's routes, with `reflection => true`: its own two versions,
%% answering from every service the routes serve, the health service and
%% reflection itself among them. Like the health service, it takes the raw
%% codec.
-spec reflection_routes(map(), [term()], roadrunner_router:routes(), map()) ->
    roadrunner_router:routes().
reflection_routes(#{reflection := true}, Services, Health, Keys) ->
    Reflection = roadrunner_grpc_reflection:services(),
    Described = Services ++ [Service || #{state := #{service := Service}} <- Health] ++ Reflection,
    [
        (maps:with([middlewares], Keys))#{
            path => <<"/", Name/binary, "/:method">>,
            handler => ?MODULE,
            methods => [~"POST"],
            state => #{
                service => Service,
                reflection => Described,
                max_message_size => ?REFLECTION_MAX_MESSAGE_SIZE
            }
        }
     || #{name := Name} = Service <- Reflection
    ];
reflection_routes(#{reflection := false}, _Services, _Health, _Keys) ->
    [];
reflection_routes(#{reflection := Other}, _Services, _Health, _Keys) ->
    error({invalid_grpc_opt, reflection, Other});
reflection_routes(#{}, _Services, _Health, _Keys) ->
    [].

-spec service_name(term(), [term()]) -> binary().
service_name(#{name := Name, rpcs := Rpcs} = Service, Services) when is_map(Rpcs) ->
    case descriptor(Service) of
        true -> Name;
        false -> error({invalid_grpc_opt, services, Services})
    end;
service_name(Service, Services) ->
    maybe
        true ?= is_atom(Service),
        {module, Service} ?= code:ensure_loaded(Service),
        true ?= erlang:function_exported(Service, name, 0),
        true ?= erlang:function_exported(Service, rpcs, 0),
        Name = Service:name(),
        true ?= is_binary(Name),
        Name
    else
        _ -> error({invalid_grpc_opt, services, Services})
    end.

-doc """
Check a route's options when the routes compile and build its state: the
service's methods by name and the codecs by subtype. A bad option raises
`{unknown_grpc_opt, Key}` or `{invalid_grpc_opt, Key, Value}`, which stops
the listener from starting.
""".
-spec init_route(map()) -> #route{}.
init_route(#{service := Service} = Opts) ->
    ok = check_known_opts(Opts),
    {Name, Module, Rpcs} = service(Service),
    #route{
        name = Name,
        service = Module,
        rpcs = rpcs(Module, Rpcs),
        codecs = codecs(maps:get(codecs, Opts, [roadrunner_grpc_codec_raw])),
        max_message_size = max_message_size(Opts),
        send_compression = send_compression(Opts),
        reflection = reflection(Opts)
    };
init_route(Opts) ->
    error({invalid_grpc_opts, Opts}).

-spec check_known_opts(map()) -> ok.
check_known_opts(Opts) ->
    case [Key || Key <- maps:keys(Opts), not lists:member(Key, ?OPTS)] of
        [] -> ok;
        [Key | _] -> error({unknown_grpc_opt, Key})
    end.

%% The service's name, the module that holds the methods, and the methods: a
%% service module's own, or a descriptor's.
-spec service(term()) -> {binary(), module(), term()}.
service(Service) when is_atom(Service) ->
    ok = loaded(Service, Service),
    {module_name(Service), Service, Service:rpcs()};
service(#{module := Module, rpcs := Rpcs} = Service) ->
    case descriptor(Service) of
        true ->
            ok = loaded(Module, Service),
            #{name := Name} = Service,
            {Name, Module, Rpcs};
        false ->
            error({invalid_grpc_opt, service, Service})
    end;
service(Service) ->
    error({invalid_grpc_opt, service, Service}).

%% A service given as data: its name, module and methods, and maybe its
%% files (`roadrunner_grpc_service:descriptor/0`), nothing else.
-spec descriptor(map()) -> boolean().
descriptor(#{name := Name, module := Module} = Service) when is_binary(Name), is_atom(Module) ->
    case Service of
        #{files := Files} ->
            map_size(Service) =:= 4 andalso is_list(Files) andalso
                lists:all(fun erlang:is_binary/1, Files);
        #{} ->
            map_size(Service) =:= 3
    end;
descriptor(#{}) ->
    false.

%% The reflection service's index, on its routes: each service's name and
%% files, a module's from its `files/0`, a descriptor's from its `files`.
-spec reflection(map()) -> roadrunner_grpc_reflection:index() | undefined.
reflection(#{reflection := Services}) when is_list(Services) ->
    roadrunner_grpc_reflection:index([
        {service_name(Service, Services), Service, service_files(Service)}
     || Service <- Services
    ]);
reflection(#{reflection := Other}) ->
    error({invalid_grpc_opt, reflection, Other});
reflection(#{}) ->
    undefined.

-spec service_files(module() | roadrunner_grpc_service:descriptor()) -> term().
service_files(#{files := Files}) ->
    Files;
service_files(#{}) ->
    [];
service_files(Module) ->
    case erlang:function_exported(Module, files, 0) of
        true -> Module:files();
        false -> []
    end.

-spec module_name(module()) -> binary().
module_name(Service) ->
    case erlang:function_exported(Service, name, 0) andalso Service:name() of
        Name when is_binary(Name) -> Name;
        _ -> error({invalid_grpc_opt, service, Service})
    end.

-spec loaded(module(), term()) -> ok.
loaded(Module, Service) ->
    case code:ensure_loaded(Module) of
        {module, Module} -> ok;
        {error, _} -> error({invalid_grpc_opt, service, Service})
    end.

-spec rpcs(module(), term()) ->
    #{binary() => {atom(), roadrunner_grpc_service:kind(), term(), term()}}.
rpcs(Service, Rpcs) ->
    maps:map(
        fun
            (Name, #{function := Function, kind := Kind, input := In, output := Out} = Rpc) when
                is_atom(Function),
                (Kind =:= unary orelse Kind =:= server_stream orelse
                    Kind =:= client_stream orelse Kind =:= bidi_stream)
            ->
                case erlang:function_exported(Service, Function, arity(Kind)) of
                    true -> {Function, Kind, In, Out};
                    false -> error({invalid_grpc_opt, service, {Service, Name, Rpc}})
                end;
            (Name, Rpc) ->
                error({invalid_grpc_opt, service, {Service, Name, Rpc}})
        end,
        case Rpcs of
            #{} -> Rpcs;
            Other -> error({invalid_grpc_opt, service, {Service, Other}})
        end
    ).

-spec arity(roadrunner_grpc_service:kind()) -> 1 | 2.
arity(Kind) when Kind =:= unary; Kind =:= server_stream -> 2;
arity(_Kind) -> 1.

-spec codecs(term()) -> #{binary() => module()}.
codecs([_ | _] = Codecs) ->
    BySubtype = maps:from_list([{codec_subtype(Codec, Codecs), Codec} || Codec <- Codecs]),
    case map_size(BySubtype) =:= length(Codecs) of
        true -> BySubtype;
        false -> error({invalid_grpc_opt, codecs, Codecs})
    end;
codecs(Codecs) ->
    error({invalid_grpc_opt, codecs, Codecs}).

-spec codec_subtype(term(), [term()]) -> binary().
codec_subtype(Codec, Codecs) when is_atom(Codec) ->
    case code:ensure_loaded(Codec) =:= {module, Codec} andalso Codec:subtype() of
        Subtype when is_binary(Subtype) -> roadrunner_bin:ascii_lowercase(Subtype);
        _Other -> error({invalid_grpc_opt, codecs, Codecs})
    end;
codec_subtype(_Codec, Codecs) ->
    error({invalid_grpc_opt, codecs, Codecs}).

-spec send_compression(map()) -> encoding().
send_compression(#{send_compression := Encoding}) when
    Encoding =:= identity; Encoding =:= gzip; Encoding =:= deflate
->
    Encoding;
send_compression(#{send_compression := Encoding}) ->
    error({invalid_grpc_opt, send_compression, Encoding});
send_compression(#{}) ->
    identity.

-spec max_message_size(map()) -> pos_integer().
max_message_size(#{max_message_size := Size}) when is_integer(Size), Size > 0 ->
    Size;
max_message_size(#{max_message_size := Size}) ->
    error({invalid_grpc_opt, max_message_size, Size});
max_message_size(#{}) ->
    ?MAX_MESSAGE_SIZE.

-doc false.
-spec handle(roadrunner_req:request()) -> roadrunner_handler:result().
handle(Req) ->
    maybe
        ok ?= http2_or_later(roadrunner_req:version(Req)),
        ok ?= post(roadrunner_req:method(Req)),
        #route{} = Route = roadrunner_req:state(Req),
        {ok, ContentType, Codec} ?= codec(roadrunner_req:header(~"content-type", Req), Route),
        {{send, [], fun(R) -> call(R, ContentType, Codec, Route) end}, Req}
    else
        {http, Status, Headers} -> {{Status, Headers, <<>>}, Req}
    end.

-spec http2_or_later(roadrunner_http:version()) -> ok | {http, 505, roadrunner_http:headers()}.
http2_or_later({Major, _Minor}) when Major >= 2 -> ok;
http2_or_later(_Version) -> {http, 505, []}.

-spec post(binary()) -> ok | {http, 405, roadrunner_http:headers()}.
post(~"POST") -> ok;
post(_Method) -> {http, 405, [{~"allow", ~"POST"}]}.

%% `application/grpc` is the `proto` subtype; `application/grpc+Sub` names
%% its own, before any `;` parameters.
-spec codec(binary() | undefined, #route{}) ->
    {ok, binary(), module()} | {http, 415, roadrunner_http:headers()}.
codec(ContentType, #route{codecs = Codecs}) when is_binary(ContentType) ->
    %% Media types are matched without regard to case (RFC 9110 §8.3.1).
    case roadrunner_bin:ascii_lowercase(ContentType) of
        <<"application/grpc", Rest/binary>> ->
            Subtype = subtype(Rest),
            case Codecs of
                #{Subtype := Codec} -> {ok, response_content_type(Subtype, Rest), Codec};
                #{} -> {http, 415, []}
            end;
        _Other ->
            {http, 415, []}
    end;
codec(undefined, _Route) ->
    {http, 415, []}.

%% The response's `content-type`: the request's media type in lowercase,
%% without its parameters.
-spec response_content_type(binary(), binary()) -> binary().
response_content_type(Subtype, <<"+", _/binary>>) -> <<"application/grpc+", Subtype/binary>>;
response_content_type(_Subtype, _Rest) -> ~"application/grpc".

-spec subtype(binary()) -> binary() | invalid.
subtype(<<" ", Rest/binary>>) -> subtype(Rest);
subtype(<<"\t", Rest/binary>>) -> subtype(Rest);
subtype(<<>>) -> ~"proto";
subtype(<<";", _/binary>>) -> ~"proto";
subtype(<<"+", Sub/binary>>) -> roadrunner_bin:trim_ows(hd(binary:split(Sub, ~";")));
subtype(_Rest) -> invalid.

%% The call, on the request's process, between its `grpc_call_start` event
%% and the one that ends it. A call that ends in an exit or a raise reports
%% how it ended and goes on ending as it would. The handler is read once, as
%% the call starts: with the no-op one, the default, the call reports
%% nothing and keeps nothing for it.
-spec call(roadrunner_req:request(), binary(), module(), #route{}) -> roadrunner_req:request().
call(Req, ContentType, Codec, #route{name = Name, rpcs = Rpcs} = Route) ->
    #{~"method" := Method} = roadrunner_req:bindings(Req),
    Rpc =
        case Rpcs of
            #{Method := Found} -> Found;
            #{} -> undefined
        end,
    RecvEncoding = request_encoding(roadrunner_req:header(~"grpc-encoding", Req)),
    case roadrunner_event:enabled() of
        true ->
            Span = roadrunner_event:grpc_call_start(Req, Name, Method, rpc_kind(Rpc)),
            _ = put(?CALL_KEY, {Span, RecvEncoding, 0, 0, 0, 0}),
            try
                run_call(Req, ContentType, Codec, Route, Method, Rpc, RecvEncoding, true)
            catch
                Class:Reason:Stacktrace ->
                    ok = call_raised(Class, Reason, Stacktrace),
                    erlang:raise(Class, Reason, Stacktrace)
            end;
        false ->
            run_call(Req, ContentType, Codec, Route, Method, Rpc, RecvEncoding, false)
    end.

-spec rpc_kind({atom(), roadrunner_grpc_service:kind(), term(), term()} | undefined) ->
    roadrunner_grpc_service:kind() | undefined.
rpc_kind({_Function, Kind, _In, _Out}) -> Kind;
rpc_kind(undefined) -> undefined.

%% The call's checks ahead of the method, then the method, then the status
%% that ends it.
-spec run_call(
    roadrunner_req:request(),
    binary(),
    module(),
    #route{},
    binary(),
    {atom(), roadrunner_grpc_service:kind(), term(), term()} | undefined,
    encoding() | binary(),
    boolean()
) -> roadrunner_req:request().
run_call(Req, ContentType, Codec, #route{service = Service} = Route, Method, Rpc, Encoding, Events) ->
    Stream0 = #stream{
        cfg = #grpc_cfg{
            codec = Codec,
            content_type = ContentType,
            input = undefined,
            output = undefined,
            max_message_size = Route#route.max_message_size,
            deadline = infinity,
            events = Events
        },
        req = Req
    },
    try
        {Function, Kind, In, Out} = rpc(Method, Rpc),
        RecvEncoding = recv_encoding(Encoding),
        Accepted = accepted(roadrunner_req:header(~"grpc-accept-encoding", Req)),
        Timeout = timeout(roadrunner_req:header(~"grpc-timeout", Req)),
        {Deadline, Left} = deadline_after(Timeout, Req),
        #stream{cfg = Cfg0} = Stream0,
        Stream = Stream0#stream{
            cfg = Cfg0#grpc_cfg{
                recv_encoding = RecvEncoding,
                accepted = Accepted,
                metadata = request_metadata(roadrunner_req:headers(Req)),
                input = In,
                output = Out,
                deadline = Deadline,
                connection = watch_connection(Req)
            },
            send_encoding = sendable(Route#route.send_compression, Accepted),
            %% A read (`manual` buffering) waits at most until the deadline.
            req = roadrunner_req:set_body_timeout(Left, Req)
        },
        finish(run(Kind, Service, Function, Stream))
    catch
        throw:{?MODULE, Status, Message, Headers, Thrown} ->
            finish({error, Status, Message, add_headers(Headers, Thrown)});
        throw:{?MODULE, Status, Message, Headers} ->
            finish({error, Status, Message, add_headers(Headers, Stream0)})
    end.

-spec rpc(binary(), {atom(), roadrunner_grpc_service:kind(), term(), term()} | undefined) ->
    {atom(), roadrunner_grpc_service:kind(), term(), term()}.
rpc(Method, undefined) ->
    throw({?MODULE, unimplemented, <<"unknown method ", Method/binary>>, []});
rpc(_Method, Rpc) ->
    Rpc.

%% The client's `grpc-encoding`, as the call's events report it: one
%% roadrunner reads, or the header's value.
-spec request_encoding(binary() | undefined) -> encoding() | binary().
request_encoding(undefined) ->
    identity;
request_encoding(Value) ->
    case encoding(Value) of
        unknown -> Value;
        Known -> Known
    end.

%% A `grpc-encoding` roadrunner reads, or the call ends `UNIMPLEMENTED`
%% naming the ones it does (gRPC's compression.md).
-spec recv_encoding(encoding() | binary()) -> encoding().
recv_encoding(Encoding) when is_atom(Encoding) ->
    Encoding;
recv_encoding(Encoding) ->
    Supported = roadrunner_grpc_compress:encodings(),
    throw(
        {?MODULE, unimplemented,
            <<"unsupported grpc-encoding ", Encoding/binary, "; supported: ", Supported/binary>>,
            []}
    ).

-spec encoding(binary()) -> encoding() | unknown.
encoding(~"identity") -> identity;
encoding(~"gzip") -> gzip;
encoding(~"deflate") -> deflate;
encoding(_Other) -> unknown.

%% The encodings the client reads, from its `grpc-accept-encoding`.
-spec accepted(binary() | undefined) -> [encoding()].
accepted(undefined) ->
    [];
accepted(Value) ->
    [
        Encoding
     || Part <- binary:split(Value, ~",", [global]),
        Encoding <- [encoding(roadrunner_bin:trim_ows(Part))],
        Encoding =/= unknown
    ].

%% A response is compressed only with an encoding the client reads, and
%% sent as it is otherwise (gRPC's compression.md).
-spec sendable(encoding(), [encoding()]) ->
    encoding().
sendable(identity, _Accepted) ->
    identity;
sendable(Encoding, Accepted) ->
    case lists:member(Encoding, Accepted) of
        true -> Encoding;
        false -> identity
    end.

-spec timeout(binary() | undefined) -> timeout().
timeout(undefined) ->
    infinity;
timeout(Value) ->
    case roadrunner_grpc_timeout:parse(Value) of
        {ok, Timeout} -> Timeout;
        error -> throw({?MODULE, internal, <<"malformed grpc-timeout ", Value/binary>>, []})
    end.

%% When the call's timeout runs out, counted from when the request's
%% headers arrived (`headers_at`). A call whose deadline has come by the
%% time its method would start (a body, an in-flight slot or middlewares
%% that took that long, or a timeout of 0) ends `DEADLINE_EXCEEDED`
%% without running it, as a stream gone from then on is the deadline's
%% (`gone/0`). A call still running a little after
%% (`?CANCEL_GRACE`, which leaves a read waiting at the deadline the time to
%% end the call with `DEADLINE_EXCEEDED`) is cancelled: the stream is reset
%% and the method stops at its next write or read. The timer is cancelled
%% when the call ends before (`ended/1`). Returns the deadline and the
%% time left until it.
-spec deadline_after(timeout(), roadrunner_req:request()) ->
    {integer(), pos_integer()} | {infinity, infinity}.
deadline_after(infinity, _Req) ->
    {infinity, infinity};
deadline_after(Ms, #{headers_at := HeadersAt} = Req) ->
    Deadline = HeadersAt + Ms,
    case Deadline - erlang:monotonic_time(millisecond) of
        Left when Left > 0 ->
            %% A call runs over HTTP/2 or HTTP/3 (`handle/1` answers
            %% HTTP/1.1 with 505), both of which can cancel a stream.
            {ok, Timer} = roadrunner_send_writer:cancel_after(Left + ?CANCEL_GRACE, Req),
            _ = put(?TIMER_KEY, {Timer, Deadline - ?DEADLINE_SLACK}),
            {Deadline, Left};
        _Passed ->
            %% No timer to cancel, but a stream gone now is still the
            %% deadline's (`gone/0`).
            _ = put(?TIMER_KEY, {none, Deadline - ?DEADLINE_SLACK}),
            throw({?MODULE, deadline_exceeded, ~"deadline exceeded", []})
    end.

-spec add_headers(roadrunner_http:headers(), stream()) -> stream().
add_headers(Headers, #stream{headers = Own} = Stream) ->
    Stream#stream{headers = Headers ++ Own}.

%% Run the method. A crash is logged and answered `INTERNAL`: the client
%% gets a status, not a reset, and the log has the stack.
-spec run(roadrunner_grpc_service:kind(), module(), atom(), stream()) ->
    {ok, stream()} | {reply, iodata(), stream()} | {error, status(), binary(), stream()}.
run(Kind, Service, Function, Stream) ->
    try
        result(Kind, invoke(Kind, Service, Function, Stream))
    catch
        throw:{?MODULE, _, _, _, _} = Abort ->
            throw(Abort);
        exit:{shutdown, _} = Exit ->
            exit(Exit);
        exit:Gone when
            Gone =:= stream_reset;
            Gone =:= conn_down;
            is_tuple(Gone), element(1, Gone) =:= quic_conn_down
        ->
            %% The client cancelled the call or its connection went away: no
            %% one to answer, nothing to log.
            exit(Gone);
        Class:Reason:Stacktrace ->
            {Shown, ShownStack} = roadrunner_crash_log:shown(
                roadrunner_req:listener_name(Stream#stream.req), Reason, Stacktrace
            ),
            logger:error(
                #{
                    msg => grpc_method_crashed,
                    service => Service,
                    function => Function,
                    class => Class,
                    reason => Shown,
                    stacktrace => ShownStack
                },
                #{domain => [roadrunner, grpc]}
            ),
            %% Reported as it is caught, ahead of the INTERNAL status, as a
            %% request's crash is ahead of its 500.
            ok = call_ended({exception, Class, Reason, Stacktrace}),
            {error, internal, ~"internal error", Stream}
    end.

%% What the method returned, checked against its kind; a unary or
%% client-streaming reply is encoded here, so a codec that fails on it is
%% caught like a crash.
-spec result(roadrunner_grpc_service:kind(), term()) ->
    {ok, stream()} | {reply, iodata(), stream()} | {error, status(), binary(), stream()}.
result(Kind, {reply, Response, #stream{} = Stream}) when Kind =:= unary; Kind =:= client_stream ->
    reply(Response, Stream);
result(Kind, {ok, #stream{} = Stream}) when Kind =:= server_stream; Kind =:= bidi_stream ->
    {ok, Stream};
result(_Kind, {error, Status, Message, #stream{} = Stream}) when is_binary(Message) ->
    _ = roadrunner_grpc_status:code(Status),
    {error, Status, Message, Stream};
result(_Kind, {error, Status, Message, Details, #stream{trailers = Trailers} = Stream}) when
    is_binary(Message), is_list(Details)
->
    {error, Status, Message, Stream#stream{
        trailers = details_fields(Status, Message, Details) ++ Trailers
    }};
result(_Kind, Other) ->
    error({bad_return, Other}).

%% The one message of a unary or client-streaming call. A small one is only
%% framed, to go out with the headers and the status as the call ends
%% (`whole/2`); a larger one, or one behind messages the method sent
%% itself, is sent as any other.
-spec reply(term(), stream()) -> {ok, stream()} | {reply, iodata(), stream()}.
reply(Message, Stream) ->
    case get(?SEND_KEY) of
        undefined ->
            case frame(encode(Message, Stream), Stream, #{}) of
                [<<_Flag, Bytes:32>>, _Message] = Frame when Bytes =< ?WHOLE_REPLY - 5 ->
                    {reply, Frame, Stream};
                Frame ->
                    {ok, send_frame(Frame, started(Stream))}
            end;
        _Started ->
            {ok, send(Message, Stream)}
    end.

-spec invoke(roadrunner_grpc_service:kind(), module(), atom(), stream()) -> term().
invoke(Kind, Service, Function, Stream) when Kind =:= unary; Kind =:= server_stream ->
    {Request, Stream1} = only_request(Stream),
    Service:Function(Request, Stream1);
invoke(_Kind, Service, Function, Stream) ->
    Service:Function(Stream).

%% A unary or server-streaming call carries exactly one request message.
-spec only_request(stream()) -> {term(), stream()}.
only_request(Stream) ->
    case recv(Stream) of
        {ok, Request, Stream1} ->
            case recv(Stream1) of
                {eof, Stream2} -> {Request, Stream2};
                {ok, _More, Stream2} -> abort(internal, ~"more than one request message", Stream2)
            end;
        {eof, Stream1} ->
            abort(internal, ~"no request message", Stream1)
    end.

%% End the call: with trailers after a response that started or a reply that
%% goes out whole, else Trailers-Only, the status in the response headers.
-spec finish(
    {ok, stream()} | {reply, iodata(), stream()} | {error, status(), binary(), stream()}
) -> roadrunner_req:request().
finish({ok, Stream}) ->
    ended(finish(ok, <<>>, Stream));
finish({reply, Frame, Stream}) ->
    ended(whole(Frame, Stream));
finish({error, Status, Message, Stream}) ->
    ended(finish(Status, Message, Stream)).

%% The call ended as its status went out, or as the stream went away first.
-spec ended({ending(), roadrunner_req:request()}) -> roadrunner_req:request().
ended({Ending, Req}) ->
    ok = call_ended(Ending),
    _ = erase(?SEND_KEY),
    _ =
        case erase(?TIMER_KEY) of
            undefined -> ok;
            {none, _Reached} -> ok;
            {Timer, _Reached} -> erlang:cancel_timer(Timer, [{async, true}, {info, false}])
        end,
    _ =
        case erase(?CONN_KEY) of
            undefined -> true;
            Ref -> demonitor(Ref, [flush])
        end,
    Req.

%% The call ending with `Status`, which the client gets.
-spec status_ending(status(), binary()) -> ending().
status_ending(ok, Message) -> {ok, Message, normal};
status_ending(Status, Message) -> {Status, Message, error}.

%% Whether the client cancelled the call, or its connection went away,
%% before a status that goes out one way (Trailers-Only), which no one
%% would then read: `cancelled/2` said so to the method, or the message
%% that says so waits in the mailbox.
-spec stream_gone(stream()) -> boolean().
stream_gone(#stream{cfg = #grpc_cfg{connection = Ref}} = Stream) ->
    get(?GONE_KEY) =/= undefined orelse
        receive
            {h2_stream_reset, _StreamId, Why} -> gone_now(Stream, Why);
            {roadrunner_stream_reset, _StreamId, Why} -> gone_now(Stream, Why);
            {'DOWN', Ref, process, _Pid, _Reason} -> gone_now(Stream, peer)
        after 0 -> false
        end.

%% A call stopped with no gRPC status: before a response, the client reads
%% the HTTP status (a 500) as `UNKNOWN`; after one, a stream that ends
%% without trailers as `INTERNAL`.
-spec stopped_ending() -> ending().
stopped_ending() ->
    case get(?SEND_KEY) of
        undefined -> {unknown, <<>>, stopped};
        {_Send, _Encoding} -> {internal, <<>>, stopped}
    end.

%% How a call that exits or raises ended. An exit of the call's own, the
%% client cancelling, its connection gone, a write or read that failed with
%% it, is no crash; nor is a stop on purpose (`{shutdown, _}`), the method's
%% or the call's when its response headers are too large for the client.
-spec call_raised(error | exit | throw, term(), erlang:stacktrace()) -> ok.
call_raised(exit, {shutdown, {grpc_send, TooLarge}}, _Stacktrace) when
    TooLarge =:= header_list_too_large; TooLarge =:= field_section_too_large
->
    call_ended(stopped_ending());
call_raised(exit, {shutdown, {Op, _Reason}}, _Stacktrace) when
    Op =:= grpc_send; Op =:= grpc_recv
->
    call_ended(gone());
call_raised(exit, {shutdown, _Reason}, _Stacktrace) ->
    call_ended(stopped_ending());
call_raised(exit, Gone, _Stacktrace) when
    Gone =:= stream_reset;
    Gone =:= conn_down;
    is_tuple(Gone), element(1, Gone) =:= quic_conn_down
->
    call_ended(gone());
call_raised(Class, Reason, Stacktrace) ->
    call_ended({exception, Class, Reason, Stacktrace}).

%% A call whose stream went away before its status. One its connection
%% reset on its own, the client holding its response back too long or the
%% `connection_age` grace running out, is reported so (`send_stall`,
%% `connection_age_grace`), its status `CANCELLED` as the client reads its
%% RST_STREAM(CANCEL). Any other: from `?DEADLINE_SLACK` ahead of its
%% deadline on, the deadline's (whether roadrunner or the client reset it
%% then); before, the client cancelled it or its connection went away.
%% When it went away is when `cancelled/2` told the method, or else when
%% the call finds out (a write or read that fails, a reset in the mailbox),
%% which may be later than the reset came in. Why is the most specific of
%% what the reset that told it said and the resets still in the mailbox (a
%% write that failed leaves its reset there,
%% `roadrunner_http2_worker_sync:sync/2`, and on HTTP/3 one that stalled
%% does, `roadrunner_http3_stream_worker`); a connection that crashed or was
%% killed says nothing, and is the client's.
%%
%% A manual-mode read the reset failed (`info/2`) is told before the reset
%% itself comes (`drop_reset_stream/3` in the HTTP/2 connection), so the
%% reset may not be in the mailbox yet when this looks. That loses no
%% reason that matters: a `deadline` reset is told by the time it comes,
%% not by why; one for `send_stall` resets a call waiting on a write, not
%% a read; and the `connection_age` grace fails no read before the reset,
%% which comes ahead of the connection's exit.
-spec gone() -> ending().
gone() ->
    {At, Why} =
        case erase(?GONE_KEY) of
            undefined -> {erlang:monotonic_time(millisecond), reset_why(peer)};
            {Told, Said} -> {Told, reset_why(Said)}
        end,
    gone(At, Why).

-spec gone(integer(), roadrunner_stream_worker:reset_why()) -> ending().
gone(_At, send_stall) ->
    {cancelled, <<>>, send_stall};
gone(_At, connection_age_grace) ->
    {cancelled, <<>>, connection_age_grace};
gone(At, _Why) ->
    case get(?TIMER_KEY) of
        {_Timer, Reached} when At >= Reached -> {deadline_exceeded, <<>>, deadline};
        _ -> {cancelled, <<>>, cancelled}
    end.

%% Why the call's stream was reset: the most specific of `Said` and the
%% resets in the mailbox, all taken from it. Any reason beats `peer`, which
%% the connection also answers a write with once it has forgotten the
%% stream (behind the reset that said why), and the first such reason is
%% kept.
-doc false.
-spec reset_why(roadrunner_stream_worker:reset_why()) -> roadrunner_stream_worker:reset_why().
reset_why(Said) ->
    receive
        {Reset, _StreamId, Why} when
            Reset =:= h2_stream_reset; Reset =:= roadrunner_stream_reset
        ->
            reset_why(specific(Said, Why))
    after 0 -> Said
    end.

-spec specific(roadrunner_stream_worker:reset_why(), roadrunner_stream_worker:reset_why()) ->
    roadrunner_stream_worker:reset_why().
specific(peer, Why) -> Why;
specific(Said, _Why) -> Said.

%% Emit the event that ends the call, once: the first to end it takes its
%% span, so a crash already reported is not reported again as the call
%% then ends.
-spec call_ended(ending() | {exception, error | exit | throw, term(), erlang:stacktrace()}) ->
    ok.
call_ended(Ending) ->
    case erase(?CALL_KEY) of
        {Span, RecvEncoding, Received, ReceivedBytes, Sent, SentBytes} ->
            Messages = {Received, ReceivedBytes, Sent, SentBytes},
            Encodings = {RecvEncoding, sent_encoding()},
            case Ending of
                {exception, Class, Reason, Stacktrace} ->
                    roadrunner_event:grpc_call_exception(
                        Span, Class, Reason, Stacktrace, Messages, Encodings
                    );
                {Status, Message, Reason} ->
                    roadrunner_event:grpc_call_stop(
                        Span, Status, Message, Reason, Messages, Encodings
                    )
            end;
        undefined ->
            ok
    end.

%% The response messages' encoding: the one their headers announced, or
%% `identity` when no response started.
-spec sent_encoding() -> encoding().
sent_encoding() ->
    case get(?SEND_KEY) of
        {_Send, Encoding} -> Encoding;
        undefined -> identity
    end.

-spec count_received(stream(), non_neg_integer()) -> ok.
count_received(#stream{cfg = #grpc_cfg{events = false}}, _Bytes) ->
    ok;
count_received(#stream{cfg = #grpc_cfg{events = true}}, Bytes) ->
    {Span, Encoding, Received, ReceivedBytes, Sent, SentBytes} = get(?CALL_KEY),
    _ = put(?CALL_KEY, {Span, Encoding, Received + 1, ReceivedBytes + Bytes, Sent, SentBytes}),
    ok.

%% A framed message's bytes, read off its prefix.
-spec count_sent(stream(), iodata()) -> ok.
count_sent(#stream{cfg = #grpc_cfg{events = false}}, _Frame) ->
    ok;
count_sent(#stream{cfg = #grpc_cfg{events = true}}, [<<_Flag, Bytes:32>>, _Message]) ->
    {Span, Encoding, Received, ReceivedBytes, Sent, SentBytes} = get(?CALL_KEY),
    _ = put(?CALL_KEY, {Span, Encoding, Received, ReceivedBytes, Sent + 1, SentBytes + Bytes}),
    ok.

%% Monitor the client's connection for the call (`cancelled/2`). A call
%% runs over HTTP/2 or HTTP/3 (`handle/1` answers HTTP/1.1 with 505), both of
%% which can be monitored.
-spec watch_connection(roadrunner_req:request()) -> reference().
watch_connection(Req) ->
    {ok, Ref} = roadrunner_send_writer:monitor_connection(Req),
    _ = put(?CONN_KEY, Ref),
    Ref.

-doc """
Whether `Message`, one the method's process received, says the call is
over: its stream was reset (by the client, or by roadrunner at the
call's deadline, for `send_stall_timeout` or as the `connection_age`
grace ran out) or its connection went away. A method that waits on
messages of its own, such as a server stream pushing events, checks each
one with it and returns when it is `true`, as there is no one left to
answer:

```erlang
events(Stream) ->
    receive
        {event, Data} ->
            events(roadrunner_grpc:send(Data, Stream));
        Other ->
            case roadrunner_grpc:cancelled(Other, Stream) of
                true -> {ok, Stream};
                false -> events(Stream)
            end
    end.
```

It says nothing of a listener draining, which `info/2` tells as well.
""".
-spec cancelled(term(), stream()) -> boolean().
cancelled({h2_stream_reset, _StreamId, Why}, Stream) ->
    gone_now(Stream, Why);
cancelled({roadrunner_stream_reset, _StreamId, Why}, Stream) ->
    gone_now(Stream, Why);
cancelled(
    {'DOWN', Ref, process, _Pid, _Reason}, #stream{cfg = #grpc_cfg{connection = Ref}} = Stream
) ->
    gone_now(Stream, peer);
cancelled(_Message, _Stream) ->
    false.

%% The call is over: its events say so whatever the method returns next,
%% with why its stream was reset (`peer` when the message that said the
%% call is over did not say, `gone/0`).
-spec gone_now(stream(), roadrunner_stream_worker:reset_why()) -> true.
gone_now(#stream{cfg = #grpc_cfg{events = false}}, _Why) ->
    true;
gone_now(#stream{cfg = #grpc_cfg{events = true}}, Why) ->
    _ = put(?GONE_KEY, {erlang:monotonic_time(millisecond), Why}),
    true.

-spec finish(status(), binary(), stream()) -> {ending(), roadrunner_req:request()}.
finish(Status, Message, #stream{send = undefined} = Stream) ->
    %% The method may have started the response on a stream it then lost,
    %% crashing or aborting: the writer is kept where the call can find it.
    case get(?SEND_KEY) of
        undefined -> trailers_only(Status, Message, Stream);
        {Send, _Encoding} -> finish(Status, Message, Stream#stream{send = Send})
    end;
finish(Status, Message, #stream{send = Send, req = Req} = Stream) ->
    %% A stream the client reset or lost fails this write, which waits on
    %% the connection.
    ok = written(Send(<<>>, {fin, status_headers(Status, Message, Stream)})),
    {status_ending(Status, Message), Req}.

%% A call that ends before any response: the status in the response
%% headers, a single HEADERS frame that ends the stream.
-spec trailers_only(status(), binary(), stream()) -> {ending(), roadrunner_req:request()}.
trailers_only(Status, Message, #stream{req = Req} = Stream) ->
    Ending = one_way_ending(Status, Message, Stream),
    Headers = response_headers(Stream) ++ status_headers(Status, Message, Stream),
    ok = written(roadrunner_send:reply(200, Headers, <<>>, Req)),
    {Ending, Req}.

%% A call that ends well with its one, small message: headers, message and
%% status in one write.
-spec whole(iodata(), stream()) -> {ending(), roadrunner_req:request()}.
whole(Frame, #stream{req = Req, send_encoding = Encoding} = Stream) ->
    Ending = one_way_ending(ok, <<>>, Stream),
    Reply = {reply, 200, response_headers(Stream), Frame, status_headers(ok, <<>>, Stream)},
    ok = written(roadrunner_send_writer:final(buffered, Reply, Req)),
    ok =
        case Ending of
            {ok, _, _} ->
                _ = put(?SEND_KEY, {sent, Encoding}),
                count_sent(Stream, Frame);
            _Gone ->
                ok
        end,
    {Ending, Req}.

%% How a call ends whose last write goes one way: a stream already reset or
%% lost does not fail that write, so what the call's events report is found
%% out ahead of it, by a call that reports them.
-spec one_way_ending(status(), binary(), stream()) -> ending().
one_way_ending(Status, Message, #stream{cfg = #grpc_cfg{events = Events}} = Stream) ->
    case Events andalso stream_gone(Stream) of
        true -> gone();
        false -> status_ending(Status, Message)
    end.

%% A write that could not go out (the client is gone, say) stops the call.
-spec written(ok | {error, term()}) -> ok.
written(ok) -> ok;
written({error, Reason}) -> stopped(Reason).

-spec stopped(term()) -> no_return().
stopped(Reason) ->
    exit({shutdown, {grpc_send, Reason}}).

-spec response_headers(stream()) -> roadrunner_http:headers().
response_headers(#stream{
    cfg = #grpc_cfg{content_type = ContentType}, headers = Headers, send_encoding = Encoding
}) ->
    [
        {~"content-type", ContentType},
        {~"grpc-accept-encoding", roadrunner_grpc_compress:encodings()}
        | encoding_header(Encoding, Headers)
    ].

-spec encoding_header(encoding(), roadrunner_http:headers()) ->
    roadrunner_http:headers().
encoding_header(identity, Headers) -> Headers;
encoding_header(Encoding, Headers) -> [{~"grpc-encoding", atom_to_binary(Encoding)} | Headers].

-spec status_headers(status(), binary(), stream()) -> roadrunner_http:headers().
status_headers(Status, Message, #stream{trailers = Trailers}) ->
    status_fields(Status, Message, Trailers).

%% The `grpc-status-details-bin` of a status with details: a
%% google.rpc.Status of the same code and message, which a client checks
%% against `grpc-status` (grpc-go answers a mismatch `INTERNAL`). None
%% without details.
-spec details_fields(status(), binary(), details()) -> roadrunner_http:headers().
details_fields(_Status, _Message, []) ->
    [];
details_fields(Status, Message, Details) ->
    Code = roadrunner_grpc_status:code(Status),
    Bytes = iolist_to_binary(roadrunner_grpc_status_proto:status(Code, Message, Details)),
    [{~"grpc-status-details-bin", base64:encode(Bytes, #{padding => false})}].

%% The status, its message when it has one, then `Trailers`.
-spec status_fields(status(), binary(), roadrunner_http:headers()) -> roadrunner_http:headers().
status_fields(Status, Message, Trailers) ->
    Code = integer_to_binary(roadrunner_grpc_status:code(Status)),
    case Message of
        <<>> ->
            [{~"grpc-status", Code} | Trailers];
        _ ->
            [
                {~"grpc-status", Code},
                {~"grpc-message", roadrunner_grpc_status:encode_message(Message)}
                | Trailers
            ]
    end.

-spec abort(status(), binary(), stream()) -> no_return().
abort(Status, Message, Stream) ->
    throw({?MODULE, Status, Message, [], Stream}).

-doc """
The next request message, or `eof` once the client's requests have ended.
A message too large, malformed or cut short ends the call (with
`RESOURCE_EXHAUSTED` or `INTERNAL`), and the call's `grpc-timeout`
running out while it waits with `DEADLINE_EXCEEDED`. After `recv_async/1`
it waits for the request that asked for; the message that would have
brought it to `info/2` is then one `info/2` ignores.
""".
-spec recv(stream()) -> {ok, term(), stream()} | {eof, stream()}.
recv(#stream{pending = undefined} = Stream) ->
    buffered(Stream);
recv(#stream{pending = {ready, _Ref}} = Stream) ->
    buffered(Stream#stream{pending = undefined});
recv(#stream{pending = {demand, Timer}, req = Req} = Stream) ->
    ok = cancel_read_timer(Timer),
    buffered(read(roadrunner_req:await_body(Req), Stream#stream{pending = undefined})).

%% The next message the buffer holds, reading more until it does.
-spec buffered(stream()) -> {ok, term(), stream()} | {eof, stream()}.
buffered(Stream) ->
    case next(Stream) of
        {more, Stream1} -> buffered(read_more(Stream1));
        Result -> Result
    end.

%% The next message the buffer holds, the end of the requests, or `{more, _}`
%% while it holds only a part of one and the body goes on. Until the bytes
%% that part lacks are in, the buffer is only appended to: matching on a
%% binary makes the next append copy it, which for a large message in small
%% DATA frames would be a copy per frame.
-spec next(stream()) -> {ok, term(), stream()} | {eof, stream()} | {more, stream()}.
next(#stream{eof = false, buffer = Buffer, need = Need} = Stream) when byte_size(Buffer) < Need ->
    {more, Stream};
next(#stream{cfg = #grpc_cfg{max_message_size = Max}, buffer = Buffer} = Stream) ->
    case roadrunner_grpc_frame:decode(Buffer, Max) of
        {ok, false, Bytes, Rest} ->
            Message = decode(Bytes, Stream),
            ok = count_received(Stream, byte_size(Bytes)),
            {ok, Message, Stream#stream{buffer = Rest, need = 0, compressed = false}};
        {ok, true, _Bytes, _Rest} when Stream#stream.cfg#grpc_cfg.recv_encoding =:= identity ->
            abort(internal, ~"compressed message without a grpc-encoding to read it", Stream);
        {ok, true, Compressed, Rest} ->
            Message = decode(decompressed(Compressed, Stream), Stream),
            ok = count_received(Stream, byte_size(Compressed)),
            {ok, Message, Stream#stream{buffer = Rest, need = 0, compressed = true}};
        {error, message_too_large} ->
            abort(resource_exhausted, ~"request message too large", Stream);
        {error, bad_compressed_flag} ->
            abort(internal, ~"malformed request message", Stream);
        more when Stream#stream.eof, Buffer =:= <<>> ->
            {eof, Stream};
        more when Stream#stream.eof ->
            abort(internal, ~"request message cut short", Stream);
        more ->
            {more, Stream#stream{need = needed(Buffer)}}
    end.

%% How long `Buffer`, which holds no whole message, has to be for the next
%% look at it: the whole message once its length is known, else its 5-byte
%% prefix, or a first byte, which may be a bad flag already.
-spec needed(binary()) -> pos_integer().
needed(<<_Flag, Len:32, _/binary>>) -> 5 + Len;
needed(<<>>) -> 1;
needed(_Partial) -> 5.

-spec decompressed(binary(), stream()) -> binary().
decompressed(
    Compressed, #stream{cfg = #grpc_cfg{recv_encoding = Encoding, max_message_size = Max}} = Stream
) ->
    case roadrunner_grpc_compress:decompress(Encoding, Compressed, Max) of
        {ok, Bytes} -> Bytes;
        {error, too_large} -> abort(resource_exhausted, ~"request message too large", Stream);
        {error, malformed} -> abort(internal, ~"request message does not decompress", Stream)
    end.

-spec decode(binary(), stream()) -> term().
decode(Bytes, #stream{cfg = #grpc_cfg{codec = Codec, input = In}} = Stream) ->
    try
        Codec:decode(In, Bytes)
    catch
        _:_ -> abort(internal, ~"request message does not decode", Stream)
    end.

%% Between messages, read what has arrived, which for a small call is the
%% whole message and the end of the requests at once; partway through one,
%% read what it still lacks, the rest of its 5-byte prefix or of the message
%% the prefix announced, so a large message is gathered in one read instead
%% of growing the buffer DATA by DATA.
-spec read_more(stream()) -> stream().
read_more(#stream{req = Req, buffer = Buffer, need = Need} = Stream) ->
    case byte_size(Buffer) of
        0 -> read(roadrunner_req:read_body_chunked(Req), Stream);
        Size -> read(roadrunner_req:read_body(Req, #{length => Need - Size}), Stream)
    end.

%% A read's bytes added to the buffer, or the call ended as the read
%% failed.
-spec read({ok | more, iodata(), roadrunner_req:request()} | {error, term()}, stream()) ->
    stream().
read({more, Bytes, Req}, #stream{buffer = Buffer} = Stream) ->
    Stream#stream{req = Req, buffer = append(Buffer, Bytes)};
read({ok, Bytes, Req}, #stream{buffer = Buffer} = Stream) ->
    Stream#stream{req = Req, buffer = append(Buffer, Bytes), eof = true};
read({error, request_timeout}, Stream) ->
    abort(deadline_exceeded, ~"deadline exceeded", Stream);
read({error, content_length_too_large}, Stream) ->
    abort(resource_exhausted, ~"request body over the route's max_content_length", Stream);
read({error, Reason}, _Stream) ->
    exit({shutdown, {grpc_recv, Reason}}).

%% The size and not a `<<>>` to match on, for what `next/1` says.
-spec append(binary(), iodata()) -> binary().
append(Buffer, Bytes) when byte_size(Buffer) =:= 0 -> iolist_to_binary(Bytes);
append(Buffer, Bytes) -> <<Buffer/binary, (iolist_to_binary(Bytes))/binary>>.

-doc """
Ask for the next request message without waiting for it, so the method
can wait on its own messages at the same time: the read lands in the
method's mailbox as a message that `info/2` makes into the request
message. One read is asked for at a time; asking again before `info/2`
took the last one in changes nothing. A message already read, or the end
of the requests, comes as a message too.

```erlang
chat(Stream) ->
    ok = room:join(self()),
    loop(roadrunner_grpc:recv_async(Stream)).

loop(Stream) ->
    receive
        {said, Text} ->
            loop(roadrunner_grpc:send(Text, Stream));
        Other ->
            case roadrunner_grpc:info(Other, Stream) of
                {message, Text, Stream1} ->
                    ok = room:say(Text),
                    loop(roadrunner_grpc:recv_async(Stream1));
                {more, Stream1} ->
                    loop(Stream1);
                {eof, Stream1} ->
                    {ok, Stream1};
                cancelled ->
                    {ok, Stream};
                drain ->
                    {error, unavailable, ~"server shutting down", Stream};
                ignore ->
                    loop(Stream)
            end
    end.
```
""".
-spec recv_async(stream()) -> stream().
recv_async(#stream{pending = undefined} = Stream) ->
    ask(Stream);
recv_async(Stream) ->
    Stream.

%% Ask the connection for more of the body, unless what the next message
%% needs can be read at once: a whole message in the buffer, a malformed
%% one, the end of the requests, or bytes the request's reader holds.
-spec ask(stream()) -> stream().
ask(#stream{eof = true} = Stream) ->
    ready(Stream);
ask(#stream{buffer = Buffer, need = Need} = Stream) when byte_size(Buffer) < Need ->
    demand(Stream);
ask(#stream{cfg = #grpc_cfg{max_message_size = Max}, buffer = Buffer} = Stream) ->
    case roadrunner_grpc_frame:decode(Buffer, Max) of
        more -> demand(Stream#stream{need = needed(Buffer)});
        _Whole -> ready(Stream)
    end.

-spec demand(stream()) -> stream().
demand(#stream{req = Req} = Stream) ->
    case roadrunner_req:demand_body(Req) of
        demanded -> Stream#stream{pending = {demand, read_timer(Stream)}};
        ready -> ready(Stream)
    end.

%% A read with nothing to wait for still comes as a message, so the method
%% takes every request message the same way.
-spec ready(stream()) -> stream().
ready(Stream) ->
    Ref = make_ref(),
    _ = self() ! {?MODULE, Ref},
    Stream#stream{pending = {ready, Ref}}.

%% The read asked for ends the call at its deadline (`info/2`), as `recv/1`
%% waiting then does.
-spec read_timer(stream()) -> reference() | undefined.
read_timer(#stream{cfg = #grpc_cfg{deadline = infinity}}) ->
    undefined;
read_timer(#stream{cfg = #grpc_cfg{deadline = Deadline}}) ->
    erlang:start_timer(Deadline, self(), ?MODULE, [{abs, true}]).

%% A timer that already fired leaves its message, which `info/2` ignores.
-spec cancel_read_timer(reference() | undefined) -> ok.
cancel_read_timer(undefined) ->
    ok;
cancel_read_timer(Timer) ->
    erlang:cancel_timer(Timer, [{async, true}, {info, false}]).

-doc """
What `Message`, one the method's process received, means for the call:

- `{message, Request, Stream}`: the next request message, which
  `recv_async/1` asked for
- `{more, Stream}`: a part of one, the rest asked for already
- `{eof, Stream}`: the client's requests have ended
- `cancelled`: the client cancelled the call or its connection went away,
  as `cancelled/2` tells; return, as there is no one left to answer
- `drain`: the listener is draining or stopping
  (`roadrunner_listener:drain/2`, `stop/1`); a
  call that would go on for long should end, with
  `{error, unavailable, ~"server shutting down", Stream}` for its client
  to call again elsewhere
- `ignore`: the message is not the call's

A request message too large, malformed or cut short ends the call (with
`RESOURCE_EXHAUSTED` or `INTERNAL`), as from `recv/1`, and the call's
`grpc-timeout` running out while a read waits with `DEADLINE_EXCEEDED`.
Go on with the stream it returns, and pass it every message the method
does not handle itself.
""".
-spec info(term(), stream()) -> info().
info({?MODULE, Ref}, #stream{pending = {ready, Ref}} = Stream0) ->
    Stream = Stream0#stream{pending = undefined},
    case next(Stream) of
        {more, Stream1} ->
            arrived(read(roadrunner_req:read_body_chunked(Stream1#stream.req), Stream1));
        Result ->
            classified(Result)
    end;
info({timeout, Timer, ?MODULE}, #stream{pending = {demand, Timer}, req = Req} = Stream) ->
    {error, request_timeout} = roadrunner_req:withdraw_body(Req),
    abort(deadline_exceeded, ~"deadline exceeded", Stream);
info({roadrunner_drain, _Deadline}, _Stream) ->
    drain;
info(Message, #stream{pending = {demand, Timer}, req = Req} = Stream) ->
    case roadrunner_req:body_message(Message, Req) of
        ignore ->
            other(Message, Stream);
        {error, closed} ->
            true = gone_now(Stream, peer),
            cancelled;
        Result ->
            ok = cancel_read_timer(Timer),
            arrived(read(Result, Stream#stream{pending = undefined}))
    end;
info(Message, Stream) ->
    other(Message, Stream).

%% A message that is not a read's: the call cancelled, or not the call's.
-spec other(term(), stream()) -> cancelled | ignore.
other(Message, Stream) ->
    case cancelled(Message, Stream) of
        true -> cancelled;
        false -> ignore
    end.

%% A read taken in: the message it completed, or more asked for.
-spec arrived(stream()) -> info().
arrived(Stream) ->
    case next(Stream) of
        {more, Stream1} -> {more, ask(Stream1)};
        Result -> classified(Result)
    end.

-spec classified({ok, term(), stream()} | {eof, stream()}) -> info().
classified({ok, Message, Stream}) -> {message, Message, Stream};
classified({eof, Stream}) -> {eof, Stream}.

-doc """
Send a response message, the response's headers going first with the
first one. A client that went away stops the call.
""".
-spec send(term(), stream()) -> stream().
send(Message, Stream) ->
    send(Message, Stream, #{}).

-doc """
`send/2`, with `#{compress => false}` sending this message uncompressed
whatever the call's compression (`set_send_compression/2`): gRPC's way to
keep a message with a secret out of a compressed stream (BEAST/CRIME).
""".
-spec send(term(), stream(), #{compress => boolean()}) -> stream().
send(Message, Stream0, Opts) ->
    Bytes = encode(Message, Stream0),
    Stream = started(Stream0),
    send_frame(frame(Bytes, Stream, Opts), Stream).

-spec encode(term(), stream()) -> iodata().
encode(Message, #stream{cfg = #grpc_cfg{codec = Codec, output = Out}}) ->
    Codec:encode(Out, Message).

-spec frame(iodata(), stream(), #{compress => boolean()}) -> iodata().
frame(Bytes, #stream{send_encoding = Encoding}, Opts) ->
    case {Encoding, Opts} of
        {identity, _} ->
            roadrunner_grpc_frame:encode(false, Bytes);
        {_, #{compress := false}} ->
            roadrunner_grpc_frame:encode(false, Bytes);
        {_, _} ->
            roadrunner_grpc_frame:encode(true, roadrunner_grpc_compress:compress(Encoding, Bytes))
    end.

-spec send_frame(iodata(), stream()) -> stream().
send_frame(Frame, #stream{send = Send} = Stream) ->
    ok = written(Send(Frame, nofin)),
    ok = count_sent(Stream, Frame),
    Stream.

%% The response's headers go out once: a stream copy from before the first
%% send still finds the writer the call keeps, and the encoding its headers
%% announced, which every message after follows.
-spec started(stream()) -> stream().
started(#stream{req = Req, send_encoding = Encoding} = Stream) ->
    case get(?SEND_KEY) of
        undefined ->
            case roadrunner_send:stream(200, response_headers(Stream), Req) of
                {ok, Send} ->
                    _ = put(?SEND_KEY, {Send, Encoding}),
                    Stream#stream{send = Send};
                {error, Reason} ->
                    stopped(Reason)
            end;
        {Send, Announced} ->
            Stream#stream{send = Send, send_encoding = Announced}
    end.

-doc """
The request's custom metadata: its headers less the ones HTTP/2 and gRPC
use themselves (`content-type`, `te`, `user-agent`, `host` and every
`grpc-*` name, which the protocol reserves). A `-bin` value is decoded from
base64, each of its comma-separated values one entry.
""".
-spec metadata(stream()) -> roadrunner_http:headers().
metadata(#stream{cfg = #grpc_cfg{metadata = Metadata}}) ->
    Metadata.

%% Read the custom metadata once, as the call starts: a `-bin` value that is
%% not base64 ends the call with `INTERNAL`, ahead of the method.
-spec request_metadata(roadrunner_http:headers()) -> roadrunner_http:headers().
request_metadata(Headers) ->
    lists:flatmap(
        fun({Name, Value}) ->
            case custom(Name) of
                true -> metadata_values(Name, Value);
                false -> []
            end
        end,
        Headers
    ).

-spec custom(binary()) -> boolean().
custom(<<"grpc-", _/binary>>) -> false;
custom(Name) -> not lists:member(Name, [~"content-type", ~"te", ~"user-agent", ~"host"]).

%% gRPC's PROTOCOL-HTTP2: binary headers are split on "," before decoding.
-spec metadata_values(binary(), binary()) -> roadrunner_http:headers().
metadata_values(Name, Value) ->
    case binary:longest_common_suffix([Name, ~"-bin"]) of
        4 -> [{Name, unbase64(Name, Part)} || Part <- binary:split(Value, ~",", [global])];
        _ -> [{Name, Value}]
    end.

-spec unbase64(binary(), binary()) -> binary().
unbase64(Name, Part) ->
    try
        base64:decode(roadrunner_bin:trim_ows(Part), #{padding => false})
    catch
        error:_ -> throw({?MODULE, internal, <<"malformed binary metadata ", Name/binary>>, []})
    end.

-doc """
Add response headers, before the first response message goes out; a
`-bin` name's value is given as bytes and sent as base64.
""".
-spec set_headers(roadrunner_http:headers(), stream()) -> stream().
set_headers(Headers, #stream{headers = Own} = Stream) ->
    case get(?SEND_KEY) of
        undefined -> Stream#stream{headers = Own ++ wire(Headers)};
        _Send -> error(headers_already_sent)
    end.

-doc """
Compress the call's response messages with `Encoding` (`gzip` or
`deflate`), or not (`identity`), in place of the route's
`send_compression`; before the first response message, as the response's
headers say it. An encoding the client did not list in its
`grpc-accept-encoding` is not used: the messages go out uncompressed.
""".
-spec set_send_compression(encoding(), stream()) -> stream().
set_send_compression(Encoding, #stream{cfg = #grpc_cfg{accepted = Accepted}} = Stream) when
    Encoding =:= identity; Encoding =:= gzip; Encoding =:= deflate
->
    case get(?SEND_KEY) of
        undefined -> Stream#stream{send_encoding = sendable(Encoding, Accepted)};
        _Send -> error(headers_already_sent)
    end.

-doc """
Whether the message `recv/1` or `info/2` returned last came compressed, for a
method that checks how its client sends (gRPC's interop tests ask a server
to); `false` before the first.
""".
-spec recv_compressed(stream()) -> boolean().
recv_compressed(#stream{compressed = Compressed}) ->
    Compressed.

-doc """
Add trailers, sent after the status when the call ends; a `-bin` name's
value is given as bytes and sent as base64.
""".
-spec set_trailers(roadrunner_http:headers(), stream()) -> stream().
set_trailers(Trailers, #stream{trailers = Own} = Stream) ->
    Stream#stream{trailers = Own ++ wire(Trailers)}.

-spec wire(roadrunner_http:headers()) -> roadrunner_http:headers().
wire(Headers) ->
    [{own_name(Name), wire_value(Name, Value)} || {Name, Value} <- Headers].

%% A metadata name of the call's own: gRPC's Header-Name (one or more of
%% `0-9`, `a-z`, `_`, `-` and `.`, so lowercase and no pseudo-header), and
%% not one gRPC or HTTP/2 sets themselves.
-spec own_name(binary()) -> binary().
own_name(Name) ->
    case
        Name =/= <<>> andalso is_metadata_name(Name) andalso
            not lists:member(Name, [
                ~"content-type",
                ~"content-length",
                ~"te",
                ~"grpc-status",
                ~"grpc-message",
                ~"grpc-encoding",
                ~"grpc-accept-encoding",
                ~"grpc-timeout",
                ~"grpc-message-type",
                ~"grpc-status-details-bin"
            ])
    of
        true -> Name;
        false -> error({invalid_metadata, Name})
    end.

-spec is_metadata_name(binary()) -> boolean().
is_metadata_name(<<C, Rest/binary>>) when
    (C >= $a andalso C =< $z) orelse (C >= $0 andalso C =< $9) orelse
        C =:= $_ orelse C =:= $- orelse C =:= $.
->
    is_metadata_name(Rest);
is_metadata_name(<<>>) ->
    true;
is_metadata_name(_) ->
    false.

%% A value as sent: a `-bin` one in base64, any other gRPC's ASCII-Value
%% (printable ASCII, space included) with no space at either end (RFC 9113
%% §8.2.1).
-spec wire_value(binary(), binary()) -> binary().
wire_value(Name, Value) ->
    case binary:longest_common_suffix([Name, ~"-bin"]) of
        4 -> base64:encode(Value, #{padding => false});
        _ -> ascii_value(Name, Value)
    end.

-spec ascii_value(binary(), binary()) -> binary().
ascii_value(Name, Value) ->
    case is_ascii_value(Value) of
        true -> Value;
        false -> error({invalid_metadata, Name})
    end.

-spec is_ascii_value(binary()) -> boolean().
is_ascii_value(<<$\s, _/binary>>) -> false;
is_ascii_value(Value) -> is_printable(Value).

-spec is_printable(binary()) -> boolean().
is_printable(<<$\s>>) -> false;
is_printable(<<C, Rest/binary>>) when C >= 16#20, C =< 16#7E -> is_printable(Rest);
is_printable(<<>>) -> true;
is_printable(_) -> false.

-doc """
When the call's `grpc-timeout` runs out, in `erlang:monotonic_time(millisecond)`,
or `infinity` without one.
""".
-spec deadline(stream()) -> integer() | infinity.
deadline(#stream{cfg = #grpc_cfg{deadline = Deadline}}) ->
    Deadline.

%% The reflection service's index, from its route.
-doc false.
-spec reflection_index(stream()) -> roadrunner_grpc_reflection:index().
reflection_index(#stream{req = Req}) ->
    #route{reflection = Index} = roadrunner_req:state(Req),
    Index.

-doc "The client's address.".
-spec peer(stream()) -> roadrunner_event_handler:peer().
peer(#stream{req = Req}) ->
    roadrunner_req:peer(Req).

-doc """
The call's HTTP request, for what the stream does not tell itself: the
client's certificate (`roadrunner_req:peercert/1`) and TLS session
(`roadrunner_req:tls_info/1`), what a middleware put on the request
(`roadrunner_req:private/2`), the `request_id`, and the headers
`metadata/1` leaves out (`roadrunner_req:header/2`). It is for reading:
the call reads the body through the stream, so read it with `recv/1` or
`recv_async/1`, never through the request.

```erlang
whoami(_Request, Stream) ->
    case roadrunner_req:peercert(roadrunner_grpc:request(Stream)) of
        {ok, Der} -> {reply, subject(Der), Stream};
        {error, _} -> {error, unauthenticated, ~"no client certificate", Stream}
    end.
```
""".
-spec request(stream()) -> roadrunner_req:request().
request(#stream{req = Req}) ->
    Req.

-doc """
Answer a call from a middleware, before its method runs: the response a
middleware returns in place of `Next(Req)` to end the call with a gRPC
`Status` other than `ok` and its `Message`, the status in the response
headers alone (gRPC's Trailers-Only), as a gRPC client expects. An HTTP
error status (a `401`, say) would reach the client as `UNKNOWN` or
`UNAVAILABLE` instead.

```erlang
call(Req, Next, Keys) ->
    case roadrunner_req:header(~"x-api-key", Req) of
        Key when is_binary(Key) andalso is_map_key(Key, Keys) ->
            Next(Req);
        _ ->
            roadrunner_grpc:reject(unauthenticated, ~"missing or unknown x-api-key", Req)
    end.
```

The method never runs, so the call emits no `grpc_call_start` or
`grpc_call_stop`: the request's own events report it.
""".
-spec reject(status(), binary(), roadrunner_req:request()) -> roadrunner_handler:result().
reject(Status, Message, Req) ->
    reject(Status, Message, #{}, Req).

-doc """
`reject/3`, with gRPC's rich error `details` (`t:details/0`) and
`trailers`, metadata sent with the status (`t:reject_opts/0`). Trailers
follow `set_trailers/2`'s rules, and raise as it does.

```erlang
roadrunner_grpc:reject(
    unavailable,
    ~"too many calls",
    #{trailers => [{~"grpc-retry-pushback-ms", ~"500"}]},
    Req
)
```
""".
-spec reject(status(), binary(), reject_opts(), roadrunner_req:request()) ->
    roadrunner_handler:result().
reject(Status, Message, Opts, Req) when Status =/= ok, is_binary(Message), is_map(Opts) ->
    Trailers = reject_details(Status, Message, Opts) ++ reject_trailers(Opts),
    ContentType = reject_content_type(roadrunner_req:header(~"content-type", Req)),
    {{200, [{~"content-type", ContentType} | status_fields(Status, Message, Trailers)], <<>>}, Req}.

-spec reject_details(status(), binary(), reject_opts()) -> roadrunner_http:headers().
reject_details(Status, Message, #{details := Details}) -> details_fields(Status, Message, Details);
reject_details(_Status, _Message, #{}) -> [].

-spec reject_trailers(reject_opts()) -> roadrunner_http:headers().
reject_trailers(#{trailers := Trailers}) -> wire(Trailers);
reject_trailers(#{}) -> [].

%% The response's `content-type`, the request's as a call would answer it
%% (`codec/2`), or gRPC's own for a request that names none of gRPC's.
-spec reject_content_type(binary() | undefined) -> binary().
reject_content_type(ContentType) when is_binary(ContentType) ->
    case roadrunner_bin:ascii_lowercase(ContentType) of
        <<"application/grpc", Rest/binary>> ->
            case subtype(Rest) of
                invalid ->
                    ~"application/grpc";
                Subtype ->
                    case Subtype =/= <<>> andalso token(Subtype) of
                        true -> response_content_type(Subtype, Rest);
                        false -> ~"application/grpc"
                    end
            end;
        _Other ->
            ~"application/grpc"
    end;
reject_content_type(undefined) ->
    ~"application/grpc".

%% Whether a lowercase subtype is an RFC 9110 token (§5.6.2 tchar), and
%% so safe to echo in the response's `content-type`.
-spec token(binary()) -> boolean().
token(<<C, Rest/binary>>) when
    (C >= $a andalso C =< $z) orelse (C >= $0 andalso C =< $9) orelse
        C =:= $! orelse C =:= $# orelse C =:= $$ orelse C =:= $% orelse C =:= $& orelse
        C =:= $' orelse C =:= $* orelse C =:= $+ orelse C =:= $- orelse C =:= $. orelse
        C =:= $^ orelse C =:= $_ orelse C =:= $` orelse C =:= $| orelse C =:= $~
->
    token(Rest);
token(<<>>) ->
    true;
token(_Subtype) ->
    false.
