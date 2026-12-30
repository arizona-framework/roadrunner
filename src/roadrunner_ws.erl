-module(roadrunner_ws).
-moduledoc """
WebSocket protocol primitives (RFC 6455 + RFC 7692).

Owns the protocol-level types (`opcode/0`, `frame/0`, `close_code/0`)
referenced by `roadrunner_ws_handler` callback signatures, plus the
permessage-deflate extension shape negotiated during the handshake.

The exported wire-level functions (frame parse/encode, handshake
response builder, extension negotiation) are framework plumbing
called from `roadrunner_ws_session`. They're not part of the
documented public API — implement `roadrunner_ws_handler` to write
WebSocket endpoints and let the framework deliver already-parsed
frames.
""".

-on_load(init_patterns/0).

-export([accept_key/1, handshake_response/3]).
-export([parse_frame/1, parse_frame/2]).
-export([parse_frame_known/3, match_data_frame/2]).
-export([peek_frame_header/2]).
-export([encode_frame/3, encode_frame/4, encode_frame_sized/3]).
-export([parse_extensions/1, negotiate_extensions/1, negotiate_extensions/2]).
-export([compress_config/1]).
-export([unmask_words/2]).

%% Internal types that `-doc false` exported functions take: hidden from
%% the docs like those functions.
%% The compiler warns of a hidden type even when only hidden functions use it, on
%% OTP 27 to 29, though its own comment in `beam_doc` says otherwise.
-compile({nowarn_hidden_doc, [{compress_config, 0}, {frame_error, 0}]}).

-export_type([
    opcode/0,
    frame/0,
    parse_opts/0,
    encode_opts/0,
    permessage_deflate_params/0,
    negotiated/0,
    compress/0,
    compress_opts/0,
    compress_config/0,
    window_bits/0,
    close_code/0
]).

-define(EXT_OFFER_CP_KEY, {?MODULE, ext_offer_cp}).
-define(EXT_PARAM_CP_KEY, {?MODULE, ext_param_cp}).
-define(EXT_KV_CP_KEY, {?MODULE, ext_kv_cp}).
-define(EXT_QUOTE_CP_KEY, {?MODULE, ext_quote_cp}).

-doc """
WebSocket frame opcodes (RFC 6455 §11.8). `continuation` only
appears on the wire — the session reassembles fragmented messages
before dispatching to `c:roadrunner_ws_handler:handle_frame/2`, so
handlers see `text` or `binary` for data and `ping`/`pong`/`close`
for control. Outbound replies use `text`, `binary`, `ping`, `pong`,
or `close`.
""".
-type opcode() :: continuation | text | binary | close | ping | pong.

-doc """
A parsed WebSocket frame. `payload` is the post-unmask (and
post-reassembly + post-inflate, when delivered to a handler) bytes
the application should treat as the message body. `rsv1` carries
the RFC 7692 compression flag when permessage-deflate was
negotiated; otherwise always `false`.
""".
-type frame() :: #{
    fin := boolean(),
    rsv1 := boolean(),
    opcode := opcode(),
    payload := binary()
}.

%% A single offer in the `Sec-WebSocket-Extensions` header. Parameter
%% values are `binary()` for `key=value` pairs or `true` for bare flag
%% parameters (e.g. `client_no_context_takeover`).
-type extension() :: {binary(), [{binary(), binary() | true}]}.

-doc """
Parse-side options for `parse_frame/2`.

- `allow_rsv1` — surface the RSV1 bit in the returned frame map.
  Set once permessage-deflate (RFC 7692) is negotiated. RSV2 and
  RSV3 are always rejected; no IETF extension uses them.
- `pre_unmasked` — caller-supplied already-unmasked payload. When
  this matches the frame's length, `parse_frame/2` skips its own
  unmask pass and uses the supplied bytes directly.
""".
-type parse_opts() :: #{
    allow_rsv1 => boolean(),
    pre_unmasked => binary()
}.

-doc """
Encode-side options for `encode_frame/4`.

- `rsv1` — set the RSV1 bit on the emitted frame. The caller is
  responsible for ensuring an extension that uses the bit is in
  effect (RFC 7692 permessage-deflate).
""".
-type encode_opts() :: #{rsv1 => boolean()}.

-doc """
A permessage-deflate window size (RFC 7692 §7.1.2), as zlib's `windowBits`:
a window of `2^N` bytes, 8..15.
""".
-type window_bits() :: 8..15.

-doc """
Negotiated permessage-deflate parameters per RFC 7692 §7.1.
Window-bits values are zlib's (`t:window_bits/0`). The `*_no_context_takeover`
flags mirror the request; when `true`, the corresponding zlib
context is reset after every message. `mem_level` is the server's
zlib `memLevel` for its deflate stream.
""".
-type permessage_deflate_params() :: #{
    server_max_window_bits := window_bits(),
    client_max_window_bits := window_bits(),
    server_no_context_takeover := boolean(),
    client_no_context_takeover := boolean(),
    mem_level := 1..9
}.

-doc """
The `compress` WebSocket option: whether to accept a client's
permessage-deflate offer (RFC 7692), and with which zlib settings.

- `false` declines every offer
- `true` accepts with the largest windows and zlib's default memory
  level: `#{server_window_bits => 15, client_window_bits => 15, mem_level => 8}`
- a map accepts with the settings given, each missing one as for `true`

A compressed connection holds a zlib deflate stream of
`2^(server_window_bits + 2) + 2^(mem_level + 9)` bytes and an inflate
stream of `2^client_window_bits` bytes for its lifetime, about 290 KB
with `true`. Smaller values save memory: `server_window_bits => 12` and
`mem_level => 4` hold about 24 KB for deflate, at a lower ratio on
traffic that repeats content more than 4 KB back.
""".
-type compress() :: boolean() | compress_opts().

%% `compress_opts()` with every setting present (`compress_config/1`).
-doc false.
-type compress_config() :: #{
    server_window_bits := 9..15,
    client_window_bits := window_bits(),
    mem_level := 1..9
}.

-doc """
zlib settings for an accepted permessage-deflate offer (`t:compress/0`):

- `server_window_bits` — the window the server compresses with, 9..15.
  The server uses this or the client's `server_max_window_bits`,
  whichever is smaller, and announces it
- `client_window_bits` — the window the server asks the client to
  compress with, 8..15. RFC 7692 lets the server ask only when the
  client's offer carries `client_max_window_bits` (browsers' offers do);
  otherwise the client keeps 15
- `mem_level` — zlib's `memLevel` for the server's deflate stream, 1..9
""".
-type compress_opts() :: #{
    server_window_bits => 9..15,
    client_window_bits => window_bits(),
    mem_level => 1..9
}.

-doc """
The outcome of extension negotiation during the upgrade handshake.
`none` means no extension was offered or accepted;
`{permessage_deflate, Params, ResponseHeaderValue}` means RFC 7692
was negotiated with the given parameters, and `ResponseHeaderValue`
is the value placed in the response's `Sec-WebSocket-Extensions`
header.
""".
-type negotiated() ::
    none
    | {permessage_deflate, permessage_deflate_params(), ResponseHeaderValue :: binary()}.

-doc """
Close status codes a server is permitted to send per RFC 6455 §7.4 and
the IANA WebSocket Close Code Number Registry. 1004/1005/1006 are
reserved (MUST NOT appear on the wire); 1012 (service restart), 1013
(try again later) and 1014 (bad gateway) are registered after RFC 6455.
3000-3999 is the IANA-registered range, 4000-4999 is for
application-private use.
""".
-type close_code() ::
    1000..1003 | 1007..1014 | 3000..4999.

%% RFC 6455 §1.3 magic GUID concatenated with the client key before
%% hashing — fixed by spec.
-define(WS_GUID, ~"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").

-define(OP_CONTINUATION, 0).
-define(OP_TEXT, 1).
-define(OP_BINARY, 2).
-define(OP_CLOSE, 8).
-define(OP_PING, 9).
-define(OP_PONG, 10).

%% RFC 7692 §6.1: RSV1 marks a compressed message only on its first data
%% frame; a control frame or a continuation carrying it fails the
%% connection.
-define(RSV1_FORBIDDEN(Op),
    (Op =:= ?OP_CONTINUATION orelse Op =:= ?OP_CLOSE orelse Op =:= ?OP_PING orelse Op =:= ?OP_PONG)
).

%% Compute the `Sec-WebSocket-Accept` value from a client-provided
%% `Sec-WebSocket-Key` per RFC 6455 §4.2.2 step 5: SHA-1 of the key
%% concatenated with the WebSocket GUID, base64-encoded.
-doc false.
-spec accept_key(Key :: binary()) -> binary().
accept_key(Key) when is_binary(Key) ->
    base64:encode(crypto:hash(sha, <<Key/binary, ?WS_GUID/binary>>)).

%% Validate the request headers for a WebSocket upgrade and build the
%% `101 Switching Protocols` response.
%%
%% Returns `{ok, 101, Headers, <<>>, Negotiated}` on success, or
%% `{error, Reason}` when the request is missing or has wrong values
%% for any of the required handshake headers (`Upgrade: websocket`, a
%% `Connection` header containing the `upgrade` token, and a non-empty
%% `Sec-WebSocket-Key`).
%%
%% `Negotiated` is `none` if no extension was offered or accepted, or
%% `{permessage_deflate, Params, _}` when RFC 7692 was negotiated.
%% The session uses this to set up zlib state. The agreed extension's
%% response header is already in `Headers`.
%%
%% `Compress` is the session's `compress` setting (`compress_config/1`):
%% `false` declines any extension offer (`Negotiated` is `none`) without
%% parsing it.
%%
%% `Extra` are the handler's own 101 headers (the upgrade options'
%% `headers`). They become the tail of
%% the response list, so the common no-extra case allocates nothing more.
%% Handshake names are dropped from them: the server computes those, and
%% only the server can negotiate an extension, so a handler-set
%% `sec-websocket-extensions` would desync the frame stream. So are
%% `content-length` and `transfer-encoding`, which a server MUST NOT send
%% in a 1xx response (RFC 9110 §8.6, RFC 9112 §6.1).
-doc false.
-spec handshake_response(
    roadrunner_http:headers(), roadrunner_http:headers(), false | compress_config()
) ->
    {ok, roadrunner_http:status(), roadrunner_http:headers(), iodata(), negotiated()}
    | {error,
        missing_websocket_upgrade
        | missing_connection_upgrade
        | missing_websocket_key
        | missing_websocket_version
        | unsupported_websocket_version}.
handshake_response(Headers, Extra, Compress) when is_list(Headers) ->
    case validate_upgrade(Headers) of
        {ok, Key} ->
            Accept = accept_key(Key),
            Negotiated = negotiated(Compress, Headers),
            RespHeaders = build_handshake_headers(Accept, Negotiated, handler_headers(Extra)),
            {ok, 101, RespHeaders, ~"", Negotiated};
        {error, _} = Err ->
            Err
    end.

-spec negotiated(false | compress_config(), roadrunner_http:headers()) -> negotiated().
negotiated(false, _Headers) ->
    none;
negotiated(Config, Headers) ->
    negotiate_extensions(
        parse_extensions(header_lookup(~"sec-websocket-extensions", Headers)), Config
    ).

-doc false.
-spec compress_config(compress()) -> false | compress_config().
compress_config(false) -> false;
compress_config(true) -> default_compress_config();
compress_config(Opts) when is_map(Opts) -> maps:merge(default_compress_config(), Opts).

-spec default_compress_config() -> compress_config().
default_compress_config() ->
    #{server_window_bits => 15, client_window_bits => 15, mem_level => 8}.

-spec build_handshake_headers(binary(), negotiated(), roadrunner_http:headers()) ->
    roadrunner_http:headers().
build_handshake_headers(Accept, none, Tail) ->
    [
        {~"upgrade", ~"websocket"},
        {~"connection", ~"upgrade"},
        {~"sec-websocket-accept", Accept}
        | Tail
    ];
build_handshake_headers(Accept, {permessage_deflate, _, ResponseValue}, Tail) ->
    [
        {~"upgrade", ~"websocket"},
        {~"connection", ~"upgrade"},
        {~"sec-websocket-accept", Accept},
        {~"sec-websocket-extensions", ResponseValue}
        | Tail
    ].

%% The handler's 101 headers minus the handshake's own names (see
%% `handshake_response/3`) and the framing fields a 1xx response must not
%% carry (RFC 9110 §8.6, RFC 9112 §6.1). Literal clause heads, so the compiler matches
%% each name in one decision tree instead of a list scan per header.
-spec handler_headers(roadrunner_http:headers()) -> roadrunner_http:headers().
handler_headers([]) -> [];
handler_headers([{~"upgrade", _} | T]) -> handler_headers(T);
handler_headers([{~"connection", _} | T]) -> handler_headers(T);
handler_headers([{~"sec-websocket-accept", _} | T]) -> handler_headers(T);
handler_headers([{~"sec-websocket-extensions", _} | T]) -> handler_headers(T);
handler_headers([{~"content-length", _} | T]) -> handler_headers(T);
handler_headers([{~"transfer-encoding", _} | T]) -> handler_headers(T);
handler_headers([H | T]) -> [H | handler_headers(T)].

-spec validate_upgrade(roadrunner_http:headers()) ->
    {ok, binary()}
    | {error,
        missing_websocket_upgrade
        | missing_connection_upgrade
        | missing_websocket_key
        | missing_websocket_version
        | unsupported_websocket_version}.
validate_upgrade(Headers) ->
    %% RFC 9110 §7.8 — upgrade tokens are case-insensitive. Browsers
    %% send `websocket` (lowercase) but other clients may send
    %% `WebSocket` or `WEBSOCKET`; accept any case. One pass over
    %% Headers extracts all four handshake-relevant values; the
    %% dispatch below is map lookups, not list walks.
    {Upgrade, Connection, Version, Key} = collect_upgrade_headers(Headers),
    case is_websocket_upgrade(Upgrade) of
        true ->
            case has_upgrade_token(Connection) of
                true ->
                    case validate_version(Version) of
                        ok when Key =:= undefined ->
                            {error, missing_websocket_key};
                        ok ->
                            {ok, Key};
                        {error, _} = VErr ->
                            VErr
                    end;
                false ->
                    {error, missing_connection_upgrade}
            end;
        false ->
            {error, missing_websocket_upgrade}
    end.

%% Single-pass extraction. Missing headers come back as `undefined`,
%% matching `header_lookup/2`'s contract so the validators above stay
%% untouched.
-spec collect_upgrade_headers(roadrunner_http:headers()) ->
    {binary() | undefined, binary() | undefined, binary() | undefined, binary() | undefined}.
collect_upgrade_headers([]) ->
    {undefined, undefined, undefined, undefined};
collect_upgrade_headers([{~"upgrade", V} | Rest]) ->
    {_, C, Ver, K} = collect_upgrade_headers(Rest),
    {V, C, Ver, K};
collect_upgrade_headers([{~"connection", V} | Rest]) ->
    %% Several `Connection` lines are one list (RFC 9110 §5.3).
    case collect_upgrade_headers(Rest) of
        {U, undefined, Ver, K} -> {U, V, Ver, K};
        {U, More, Ver, K} -> {U, <<V/binary, ",", More/binary>>, Ver, K}
    end;
collect_upgrade_headers([{~"sec-websocket-version", V} | Rest]) ->
    {U, C, _, K} = collect_upgrade_headers(Rest),
    {U, C, V, K};
collect_upgrade_headers([{~"sec-websocket-key", V} | Rest]) ->
    {U, C, Ver, _} = collect_upgrade_headers(Rest),
    {U, C, Ver, V};
collect_upgrade_headers([_ | Rest]) ->
    collect_upgrade_headers(Rest).

%% RFC 6455 §4.1 / §4.2.2: version 13 is the only one RFC 6455 defines;
%% older drafts (e.g. version 8 / hybi-08) need a different handshake,
%% which we don't implement. A missing header is a malformed handshake
%% (400, §4.2.1); any other version gets the §4.4 version-mismatch answer.
-spec validate_version(binary() | undefined) ->
    ok | {error, missing_websocket_version | unsupported_websocket_version}.
validate_version(~"13") -> ok;
validate_version(undefined) -> {error, missing_websocket_version};
validate_version(_) -> {error, unsupported_websocket_version}.

-spec is_websocket_upgrade(binary() | undefined) -> boolean().
is_websocket_upgrade(undefined) -> false;
is_websocket_upgrade(Value) -> roadrunner_bin:ascii_lowercase(Value) =:= ~"websocket".

-spec has_upgrade_token(binary() | undefined) -> boolean().
has_upgrade_token(undefined) ->
    false;
has_upgrade_token(Value) ->
    %% A comma-separated list of case-insensitive tokens (RFC 9110
    %% §7.6.1), most often just the one.
    case roadrunner_bin:ascii_lowercase(Value) of
        ~"upgrade" ->
            true;
        Lower ->
            Tokens = binary:split(Lower, persistent_term:get(?EXT_OFFER_CP_KEY), [global]),
            lists:any(fun(Token) -> roadrunner_bin:trim_ows(Token) =:= ~"upgrade" end, Tokens)
    end.

-spec header_lookup(binary(), roadrunner_http:headers()) -> binary() | undefined.
header_lookup(Name, Headers) ->
    case lists:keyfind(Name, 1, Headers) of
        {_, V} -> V;
        false -> undefined
    end.

%% Parse a `Sec-WebSocket-Extensions` header value into a list of
%% `{ExtensionName, Params}` tuples per RFC 6455 §9.1 grammar.
%%
%% Each offer in the header is comma-separated. Within an offer, the
%% extension name comes first followed by optional `;`-separated
%% parameters. Parameters may be bare (`client_no_context_takeover`,
%% returned as `{<<"client_no_context_takeover">>, true}`) or
%% key=value (`server_max_window_bits=10`, returned as
%% `{<<"server_max_window_bits">>, <<"10">>}`).
%%
%% Names and parameter keys are lowercased; parameter values are
%% returned verbatim (with surrounding quotes stripped). The order of
%% offers AND of parameters within an offer is preserved — RFC 7692
%% relies on offer order for negotiation precedence.
%%
%% Returns `[]` for an absent / empty header value.
-doc false.
-spec parse_extensions(binary() | undefined) -> [extension()].
parse_extensions(undefined) ->
    [];
parse_extensions(<<>>) ->
    [];
parse_extensions(Value) when is_binary(Value) ->
    Lower = roadrunner_bin:ascii_lowercase(Value),
    OfferCp = persistent_term:get(?EXT_OFFER_CP_KEY),
    ParamCp = persistent_term:get(?EXT_PARAM_CP_KEY),
    KvCp = persistent_term:get(?EXT_KV_CP_KEY),
    [parse_extension_offer(Offer, ParamCp, KvCp) || Offer <- split_offers(Lower, OfferCp)].

%% Comma is the offer separator and is not allowed inside parameter
%% values (RFC 6455 §9.1 grammar uses token / quoted-string for
%% values, both of which forbid `,`). Split-on-comma is safe.
-spec split_offers(binary(), binary:cp()) -> [binary()].
split_offers(Bin, OfferCp) ->
    %% Compute the trim once via a 1-element nested generator so it
    %% can be both filtered and used as the result, instead of calling
    %% `trim_ows` twice per offer.
    [X || O <- binary:split(Bin, OfferCp, [global]), X <- [roadrunner_bin:trim_ows(O)], X =/= <<>>].

-spec parse_extension_offer(binary(), binary:cp(), binary:cp()) -> extension().
parse_extension_offer(Offer, ParamCp, KvCp) ->
    case binary:split(Offer, ParamCp, [global]) of
        [Name] ->
            {roadrunner_bin:trim_ows(Name), []};
        [Name | Params] ->
            {roadrunner_bin:trim_ows(Name), [parse_extension_param(P, KvCp) || P <- Params]}
    end.

-spec parse_extension_param(binary(), binary:cp()) -> {binary(), binary() | true}.
parse_extension_param(Param, KvCp) ->
    case binary:split(roadrunner_bin:trim_ows(Param), KvCp) of
        [Key] ->
            {Key, true};
        [Key, Value] ->
            {roadrunner_bin:trim_ows(Key), unquote(roadrunner_bin:trim_ows(Value))}
    end.

-spec unquote(binary()) -> binary().
unquote(<<$", Rest/binary>>) ->
    case binary:match(Rest, persistent_term:get(?EXT_QUOTE_CP_KEY)) of
        {End, _} -> binary:part(Rest, 0, End);
        nomatch -> Rest
    end;
unquote(V) ->
    V.

%% Pick the first acceptable offer from a parsed
%% `Sec-WebSocket-Extensions` list. Today only `permessage-deflate`
%% (RFC 7692) is supported; all other extension names are skipped.
%%
%% Returns `none` if no acceptable offer is found, or
%% `{permessage_deflate, NegotiatedParams, ResponseHeaderValue}` where:
%%
%% - `NegotiatedParams` is a map suitable for setting up the inflate /
%%   deflate zlib contexts and for honoring the `*_no_context_takeover`
%%   reset semantics.
%% - `ResponseHeaderValue` is the value to put in the response's
%%   `Sec-WebSocket-Extensions` header per RFC 7692 §5.1 (echoes the
%%   negotiated parameters with their agreed values).
%%
%% Per RFC 6455 §9.1, when multiple extensions are offered the server
%% processes them in order and picks the first one it can accept;
%% unrecognised offers are silently skipped.
-doc false.
-spec negotiate_extensions([extension()]) -> negotiated().
negotiate_extensions(Offers) ->
    negotiate_extensions(Offers, default_compress_config()).

-doc false.
-spec negotiate_extensions([extension()], compress_config()) -> negotiated().
negotiate_extensions([], _Config) ->
    none;
negotiate_extensions([{~"permessage-deflate", Params} | _Rest], Config) ->
    case negotiate_permessage_deflate(Params, Config) of
        {ok, Negotiated, ResponseValue} ->
            {permessage_deflate, Negotiated, ResponseValue};
        invalid ->
            %% Malformed offer (e.g. out-of-range window bits) — skip
            %% per RFC 7692 §7. Don't try a second permessage-deflate
            %% offer; clients aren't supposed to send more than one.
            none
    end;
negotiate_extensions([_Other | Rest], Config) ->
    negotiate_extensions(Rest, Config).

%% Walk the offer's parameter list and either return a fully-resolved
%% set of negotiated values + the response header echo, or `invalid`
%% if any parameter is out of spec. Defaults: window bits 15
%% (max history), context takeover ON (most efficient). The server's
%% `Config` then caps the windows: the server window always (RFC 7692
%% §7.1.2.1 lets the server pick any smaller one), the client window
%% only when the offer carried `client_max_window_bits` (§7.1.2.2).
-spec negotiate_permessage_deflate([{binary(), binary() | true}], compress_config()) ->
    {ok, permessage_deflate_params(), binary()} | invalid.
negotiate_permessage_deflate(Params, Config) ->
    case parse_pmd_params(Params, default_pmd()) of
        {ok, Offer} ->
            Negotiated = apply_compress_config(Offer, Config),
            {ok, Negotiated, format_pmd_response(Negotiated)};
        invalid ->
            invalid
    end.

-spec apply_compress_config(map(), compress_config()) -> permessage_deflate_params().
apply_compress_config(
    #{
        server_max_window_bits := ServerWB,
        client_max_window_bits := ClientWB,
        client_window_offered := ClientOffered
    } = Offer,
    #{server_window_bits := ServerCap, client_window_bits := ClientCap, mem_level := MemLevel}
) ->
    Client =
        case ClientOffered of
            true -> min(ClientWB, ClientCap);
            false -> ClientWB
        end,
    (maps:remove(client_window_offered, Offer))#{
        server_max_window_bits := min(ServerWB, ServerCap),
        client_max_window_bits := Client,
        mem_level => MemLevel
    }.

-spec default_pmd() -> map().
default_pmd() ->
    #{
        server_max_window_bits => 15,
        client_max_window_bits => 15,
        client_window_offered => false,
        server_no_context_takeover => false,
        client_no_context_takeover => false
    }.

-spec parse_pmd_params([{binary(), binary() | true}], map()) -> {ok, map()} | invalid.
parse_pmd_params([], Acc) ->
    {ok, Acc};
parse_pmd_params([{~"server_no_context_takeover", true} | Rest], Acc) ->
    parse_pmd_params(Rest, Acc#{server_no_context_takeover => true});
parse_pmd_params([{~"client_no_context_takeover", true} | Rest], Acc) ->
    parse_pmd_params(Rest, Acc#{client_no_context_takeover => true});
parse_pmd_params([{~"server_max_window_bits", Value} | Rest], Acc) ->
    case window_bits(Value) of
        {ok, 8} ->
            %% zlib's raw deflate takes no 8-bit window (`deflateInit`
            %% raises), and the server may not use a larger one than the
            %% client asked for (RFC 7692 §7.1.2.1): decline the offer.
            invalid;
        {ok, N} ->
            parse_pmd_params(Rest, Acc#{server_max_window_bits => N});
        invalid ->
            invalid
    end;
parse_pmd_params([{~"client_max_window_bits", true} | Rest], Acc) ->
    %% Bare `client_max_window_bits` (no value) means the client
    %% accepts any value the server picks. Default to 15 (max).
    parse_pmd_params(Rest, Acc#{client_window_offered => true});
parse_pmd_params([{~"client_max_window_bits", Value} | Rest], Acc) ->
    case window_bits(Value) of
        {ok, N} ->
            parse_pmd_params(Rest, Acc#{client_max_window_bits => N, client_window_offered => true});
        invalid ->
            invalid
    end;
parse_pmd_params([{_Other, _} | Rest], Acc) ->
    %% Unknown parameter — skip. RFC 7692 §7 allows future extension
    %% parameters; ignoring keeps us compatible.
    parse_pmd_params(Rest, Acc).

%% Erlang's zlib accepts windowBits 8..15 for inflate (`-N` for raw
%% inflate, same range). Spec-allowed range is also 8..15.
-spec window_bits(binary() | true) -> {ok, window_bits()} | invalid.
window_bits(true) ->
    invalid;
window_bits(Bin) when is_binary(Bin) ->
    %% RFC 7692 §7.1.2: the value is a decimal integer, so no sign.
    case roadrunner_bin:digits_to_integer(Bin) of
        {ok, N} when N >= 8, N =< 15 -> {ok, N};
        _ -> invalid
    end.

%% Build the response header value echoing the agreed parameters.
%% Defaults that the client did NOT request can be omitted from the
%% response — the format below echoes only the non-default settings
%% so clients with strict parsers see a clean response.
-spec format_pmd_response(permessage_deflate_params()) -> binary().
format_pmd_response(#{
    server_max_window_bits := SMW,
    client_max_window_bits := CMW,
    server_no_context_takeover := SNCT,
    client_no_context_takeover := CNCT
}) ->
    %% A client window below 15 is only ever the client's own value or
    %% one asked for because it offered `client_max_window_bits`.
    Tail = [
        format_pmd_flag(~"server_no_context_takeover", SNCT),
        format_pmd_flag(~"client_no_context_takeover", CNCT),
        format_pmd_kv(~"server_max_window_bits", SMW, 15),
        format_pmd_kv(~"client_max_window_bits", CMW, 15)
    ],
    iolist_to_binary([~"permessage-deflate" | [P || P <- Tail, P =/= []]]).

-spec format_pmd_flag(binary(), boolean()) -> iodata().
format_pmd_flag(_Name, false) -> [];
format_pmd_flag(Name, true) -> [~"; ", Name].

-spec format_pmd_kv(binary(), window_bits(), window_bits()) -> iodata().
format_pmd_kv(_Name, Default, Default) -> [];
format_pmd_kv(Name, Value, _Default) -> [~"; ", Name, ~"=", integer_to_binary(Value)].

%% Protocol-violation reasons the frame parse/peek entry points reject
%% (documented per-atom on `parse_frame/1` below). The inner helpers
%% return narrower subsets of these.
-doc false.
-type frame_error() ::
    bad_opcode
    | bad_rsv
    | not_masked
    | fragmented_control
    | control_frame_too_large
    | bad_length.

%% Return shape of the frame parse entry points (`parse_frame/1,2`,
%% `do_parse_frame/3`): a decoded frame plus the unconsumed tail,
%% `{more, undefined}` when the buffer is short of a full frame, or a
%% protocol error.
-type parse_result() ::
    {ok, frame(), Rest :: binary()}
    | {more, undefined}
    | {error, frame_error()}.

%% Return shape of the header-peek entry points (`peek_frame_header/2`,
%% `do_peek/2`): the header fields plus the count of payload bytes
%% already buffered, `{more, undefined}`, or a protocol error.
-type peek_result() ::
    {ok, map(), non_neg_integer()}
    | {more, undefined}
    | {error, frame_error()}.

%% Decode a single WebSocket frame from the buffer.
%%
%% Returns `{ok, Frame, Rest}` on success — `Frame` is a map with
%% `fin`, `rsv1`, `opcode`, and (already-unmasked) `payload`. Returns
%% `{more, undefined}` when more bytes are needed to complete the
%% frame, or `{error, _}` for protocol violations:
%% - `bad_rsv` — RSV2 or RSV3 set, RSV1 set without an extension
%%   permitting it (default: not permitted), or RSV1 on a control frame
%%   or a continuation (RFC 7692 §6.1).
%% - `bad_opcode` — opcode is reserved (3-7, 0xB-0xF).
%% - `not_masked` — server-side requires the MASK bit on every client frame.
%% - `fragmented_control` — control frame (close/ping/pong) with FIN=0,
%%   forbidden by RFC 6455 §5.5.
%% - `control_frame_too_large` — control frame with payload >125 bytes,
%%   forbidden by RFC 6455 §5.5.
%%
%% Use `parse_frame/2` with `#{allow_rsv1 => true}` once a permessage
%% extension (RFC 7692) has been negotiated.
-doc false.
-spec parse_frame(binary()) -> parse_result().
parse_frame(Bin) ->
    parse_frame(Bin, #{}).

%% Decode a single WebSocket frame, with extension awareness.
%%
%% `Opts` may include `allow_rsv1 => true` to permit the RSV1 bit
%% (needed once `permessage-deflate` is negotiated per RFC 7692).
%% RSV2 and RSV3 remain unconditionally rejected.
-doc false.
-spec parse_frame(binary(), parse_opts()) -> parse_result().
parse_frame(Bin, Opts) ->
    do_parse_frame(
        Bin,
        maps:get(allow_rsv1, Opts, false),
        maps:get(pre_unmasked, Opts, undefined)
    ).

%% Parse a frame whose header `roadrunner_ws_session` already decoded via
%% `peek_frame_header/2`, skipping the redundant second header decode and
%% re-validation. `Header` is the peek map; `Pre` is the caller's
%% already-unmasked payload (when the whole payload was unmasked during
%% incremental UTF-8 validation) or `undefined`. Returns `{more,
%% undefined}` when the body isn't fully buffered yet. Header-level
%% protocol errors (bad opcode/RSV/length, unmasked, oversized or
%% fragmented control) were already surfaced by the peek, so this never
%% returns `{error, _}`. `parse_frame/2` stays the standalone (test
%% oracle) entry that decodes from scratch.
-doc false.
-spec parse_frame_known(binary(), map(), binary() | undefined) ->
    {ok, frame(), Rest :: binary()} | {more, undefined}.
parse_frame_known(
    Buf,
    #{
        payload_offset := Off,
        total_payload_len := Len,
        mask_key := MaskKey,
        fin := Fin,
        rsv1 := Rsv1,
        opcode := Op
    },
    Pre
) ->
    case Buf of
        <<_Header:Off/binary, Payload:Len/binary, Rest/binary>> ->
            {ok,
                #{
                    fin => Fin,
                    rsv1 => Rsv1,
                    opcode => Op,
                    payload => known_payload(Pre, Payload, MaskKey)
                },
                Rest};
        _ ->
            {more, undefined}
    end.

%% Use the caller's already-unmasked payload when supplied, else unmask
%% the masked bytes now. The session supplies `Pre` only when it unmasked
%% the full payload during `early_validate_text/3`, so it always matches
%% the frame length.
-spec known_payload(binary() | undefined, binary(), binary()) -> binary().
known_payload(undefined, Payload, MaskKey) -> unmask(Payload, MaskKey);
known_payload(Pre, _Payload, _MaskKey) -> Pre.

%% Match a complete, final, masked text or binary frame of up to 64 KB
%% (7- or 16-bit length) at the head of `Buf`, for
%% `roadrunner_ws_session`'s one-step dispatch. RSV1 (a permessage-deflate
%% compressed message, RFC 7692) is accepted only with `AllowRsv1` and
%% reported as `Compressed`. Returns the payload still masked, with the
%% mask key as an integer for `unmask_words/2`. Anything else, including
%% every frame `parse_frame/2` would reject, is `partial`: the caller
%% takes the general peek-and-parse path, which reports it.
-doc false.
-spec match_data_frame(binary(), boolean()) ->
    {text | binary, Compressed :: boolean(), 0..16#FFFFFFFF, Masked :: binary(), Rest :: binary()}
    | partial.
match_data_frame(
    <<1:1, Rsv1:1, 0:2, Op:4, 1:1, Len:7, MaskKey:32, Masked:Len/binary, Rest/binary>>, AllowRsv1
) when
    Len < 126, (Op =:= ?OP_TEXT orelse Op =:= ?OP_BINARY), (Rsv1 =:= 0 orelse AllowRsv1)
->
    {ok, Opcode} = decode_opcode(Op),
    {Opcode, rsv_flag(Rsv1), MaskKey, Masked, Rest};
match_data_frame(
    <<1:1, Rsv1:1, 0:2, Op:4, 1:1, 126:7, Len:16, MaskKey:32, Masked:Len/binary, Rest/binary>>,
    AllowRsv1
) when
    (Op =:= ?OP_TEXT orelse Op =:= ?OP_BINARY), (Rsv1 =:= 0 orelse AllowRsv1)
->
    {ok, Opcode} = decode_opcode(Op),
    {Opcode, rsv_flag(Rsv1), MaskKey, Masked, Rest};
match_data_frame(_Buf, _AllowRsv1) ->
    partial.

-spec do_parse_frame(binary(), boolean(), binary() | undefined) -> parse_result().
do_parse_frame(<<_Fin:1, _Rsv1:1, Rsv23:2, _:4, _/bitstring>>, _AllowRsv1, _Pre) when
    Rsv23 =/= 0
->
    {error, bad_rsv};
do_parse_frame(<<_Fin:1, 1:1, 0:2, _:4, _/bitstring>>, false, _Pre) ->
    {error, bad_rsv};
do_parse_frame(<<_Fin:1, 1:1, 0:2, Op:4, _/bitstring>>, true, _Pre) when ?RSV1_FORBIDDEN(Op) ->
    {error, bad_rsv};
do_parse_frame(<<Fin:1, Rsv1:1, 0:2, Op:4, Mask:1, Len7:7, Rest/binary>>, _AllowRsv1, Pre) ->
    case decode_opcode(Op) of
        {ok, Opcode} ->
            case validate_control(Opcode, Fin, Len7) of
                ok ->
                    parse_length(Len7, Mask, Rest, fin_flag(Fin), rsv_flag(Rsv1), Opcode, Pre);
                {error, _} = E ->
                    E
            end;
        error ->
            {error, bad_opcode}
    end;
do_parse_frame(_, _AllowRsv1, _Pre) ->
    {more, undefined}.

%% Sneak-peek a partially-buffered frame: parse just enough of the
%% header to expose the payload region. Returns:
%%
%% - `{ok, #{opcode => _, fin => _, rsv1 => _, total_payload_len => _,
%%          mask_key => _, payload_offset => _}, BytesAvailable}` when
%%   the header is fully buffered; `BytesAvailable` is the number of
%%   payload bytes already in `Buf` (may be 0..total_payload_len).
%% - `{more, undefined}` if even the header isn't complete.
%% - `{error, _}` for the same protocol violations `parse_frame/2`
%%   rejects.
%%
%% Used by `roadrunner_ws_session` to validate text-frame UTF-8
%% payload bytes incrementally as TCP chunks arrive — well before
%% the frame as a whole completes. Honors `allow_rsv1` the same way
%% `parse_frame/2` does.
-doc false.
-spec peek_frame_header(binary(), parse_opts()) -> peek_result().
peek_frame_header(Bin, Opts) ->
    do_peek(Bin, maps:get(allow_rsv1, Opts, false)).

-spec do_peek(binary(), boolean()) -> peek_result().
do_peek(<<_Fin:1, _Rsv1:1, Rsv23:2, _:4, _/bitstring>>, _AllowRsv1) when Rsv23 =/= 0 ->
    {error, bad_rsv};
do_peek(<<_Fin:1, 1:1, 0:2, _:4, _/bitstring>>, false) ->
    {error, bad_rsv};
do_peek(<<_Fin:1, 1:1, 0:2, Op:4, _/bitstring>>, true) when ?RSV1_FORBIDDEN(Op) ->
    {error, bad_rsv};
do_peek(<<Fin:1, Rsv1:1, 0:2, Op:4, Mask:1, Len7:7, Rest/binary>>, _AllowRsv1) ->
    case decode_opcode(Op) of
        {ok, Opcode} ->
            case validate_control(Opcode, Fin, Len7) of
                ok -> peek_extract(Opcode, Fin, Rsv1, Mask, Len7, Rest);
                {error, _} = E -> E
            end;
        error ->
            {error, bad_opcode}
    end;
do_peek(_, _AllowRsv1) ->
    {more, undefined}.

-spec peek_extract(opcode(), 0 | 1, 0 | 1, 0 | 1, 0..127, binary()) ->
    {ok, map(), non_neg_integer()} | {more, undefined} | {error, not_masked | bad_length}.
peek_extract(_Opcode, _Fin, _Rsv1, 0, _Len7, _Rest) ->
    {error, not_masked};
peek_extract(Opcode, Fin, Rsv1, 1, 126, <<Len:16, MaskKey:4/binary, Body/binary>>) ->
    {ok, peek_header(Opcode, Fin, Rsv1, Len, MaskKey, 8), byte_size(Body)};
peek_extract(_Opcode, _Fin, _Rsv1, 1, 127, <<Len:64, _/binary>>) when Len >= (1 bsl 63) ->
    %% RFC 6455 §5.2: the 64-bit extended length's most significant bit
    %% MUST be 0. A protocol error (closed 1002), not an oversize (1009).
    {error, bad_length};
peek_extract(Opcode, Fin, Rsv1, 1, 127, <<Len:64, MaskKey:4/binary, Body/binary>>) ->
    {ok, peek_header(Opcode, Fin, Rsv1, Len, MaskKey, 14), byte_size(Body)};
peek_extract(Opcode, Fin, Rsv1, 1, Len7, <<MaskKey:4/binary, Body/binary>>) when Len7 < 126 ->
    {ok, peek_header(Opcode, Fin, Rsv1, Len7, MaskKey, 6), byte_size(Body)};
peek_extract(_Opcode, _Fin, _Rsv1, 1, _Len7, _Rest) ->
    {more, undefined}.

-spec peek_header(opcode(), 0 | 1, 0 | 1, non_neg_integer(), binary(), non_neg_integer()) -> map().
peek_header(Opcode, Fin, Rsv1, Len, MaskKey, PayloadOffset) ->
    #{
        opcode => Opcode,
        fin => fin_flag(Fin),
        rsv1 => rsv_flag(Rsv1),
        total_payload_len => Len,
        mask_key => MaskKey,
        payload_offset => PayloadOffset
    }.

%% RFC 6455 §5.5: control frames (close, ping, pong) MUST NOT be
%% fragmented and MUST have payload ≤125 bytes (i.e. encoded with the
%% 7-bit length, not the 16-bit or 64-bit extended forms).
-spec validate_control(opcode(), 0 | 1, 0..127) ->
    ok | {error, fragmented_control | control_frame_too_large}.
validate_control(Op, _Fin, _Len7) when Op =/= close, Op =/= ping, Op =/= pong ->
    ok;
validate_control(_Op, 0, _Len7) ->
    {error, fragmented_control};
validate_control(_Op, 1, Len7) when Len7 > 125 ->
    {error, control_frame_too_large};
validate_control(_Op, 1, _Len7) ->
    ok.

-spec fin_flag(0 | 1) -> boolean().
fin_flag(1) -> true;
fin_flag(0) -> false.

-spec rsv_flag(0 | 1) -> boolean().
rsv_flag(1) -> true;
rsv_flag(0) -> false.

-spec decode_opcode(0..15) -> {ok, opcode()} | error.
decode_opcode(?OP_CONTINUATION) -> {ok, continuation};
decode_opcode(?OP_TEXT) -> {ok, text};
decode_opcode(?OP_BINARY) -> {ok, binary};
decode_opcode(?OP_CLOSE) -> {ok, close};
decode_opcode(?OP_PING) -> {ok, ping};
decode_opcode(?OP_PONG) -> {ok, pong};
decode_opcode(_) -> error.

-spec parse_length(
    0..127, 0 | 1, binary(), boolean(), boolean(), opcode(), binary() | undefined
) ->
    {ok, frame(), binary()}
    | {more, undefined}
    | {error, not_masked | bad_length}.
parse_length(126, Mask, <<Len:16, Rest/binary>>, Fin, Rsv1, Op, Pre) ->
    parse_payload(Len, Mask, Rest, Fin, Rsv1, Op, Pre);
parse_length(127, _Mask, <<Len:64, _Rest/binary>>, _Fin, _Rsv1, _Op, _Pre) when Len >= (1 bsl 63) ->
    %% RFC 6455 §5.2: the 64-bit extended length's most significant bit
    %% MUST be 0.
    {error, bad_length};
parse_length(127, Mask, <<Len:64, Rest/binary>>, Fin, Rsv1, Op, Pre) ->
    parse_payload(Len, Mask, Rest, Fin, Rsv1, Op, Pre);
parse_length(Len7, Mask, Rest, Fin, Rsv1, Op, Pre) when Len7 < 126 ->
    parse_payload(Len7, Mask, Rest, Fin, Rsv1, Op, Pre);
parse_length(_, _, _, _, _, _, _) ->
    {more, undefined}.

-spec parse_payload(
    non_neg_integer(), 0 | 1, binary(), boolean(), boolean(), opcode(), binary() | undefined
) ->
    {ok, frame(), binary()}
    | {more, undefined}
    | {error, not_masked}.
parse_payload(_Len, 0, _Bin, _Fin, _Rsv1, _Op, _Pre) ->
    %% Server-side: per RFC 6455 §5.1 every client frame must be masked.
    {error, not_masked};
parse_payload(Len, 1, Bin, Fin, Rsv1, Op, Pre) ->
    case Bin of
        <<_MaskKey:4/binary, _Payload:Len/binary, Rest/binary>> when
            is_binary(Pre), byte_size(Pre) =:= Len
        ->
            %% Caller already unmasked these bytes (typically via
            %% `roadrunner_ws_session:early_validate_text/3`'s
            %% incremental UTF-8 pass) — skip the redundant unmask.
            {ok,
                #{
                    fin => Fin,
                    rsv1 => Rsv1,
                    opcode => Op,
                    payload => Pre
                },
                Rest};
        <<MaskKey:4/binary, Payload:Len/binary, Rest/binary>> ->
            {ok,
                #{
                    fin => Fin,
                    rsv1 => Rsv1,
                    opcode => Op,
                    payload => unmask(Payload, MaskKey)
                },
                Rest};
        _ ->
            {more, undefined}
    end.

%% Unmask a client→server payload (RFC 6455 §5.3) by XOR'ing
%% against the 32-bit `MaskKey`. Processes 64 bytes per recursion
%% (16 × 32-bit words) so the per-pass cost (match-context setup,
%% the call, append bookkeeping) is amortised over more bytes —
%% measured ~15-27% faster than a 16-byte (4-word) pass across
%% 64 B–1 KB payloads. 32-bit words stay inside a 60-bit fixnum;
%% 64-bit words would spill to heap bignums and lose.
-spec unmask(binary(), binary()) -> binary().
unmask(Payload, <<MaskKey:32>>) ->
    unmask_words(Payload, MaskKey).

%% XOR `Payload` against the 32-bit mask repeated from its first byte.
%% Shared with `roadrunner_ws_session:unmask_slice/3`, which rotates the
%% mask to the slice's offset first. A payload of up to 64 bytes, the
%% usual message, is built directly (`unmask_small/2`): growing an
%% accumulator from `<<>>` allocates a writable binary on the first
%% append, and that alone cost 2-6x on 1-64 byte payloads. Longer ones
%% take the accumulator loop, 64 bytes per step.
-doc false.
-spec unmask_words(binary(), 0..16#FFFFFFFF) -> binary().
unmask_words(Payload, MK) when byte_size(Payload) =< 64 ->
    unmask_small(Payload, MK);
unmask_words(Payload, MK) ->
    unmask_chunks(Payload, MK, <<>>).

%% Body-recursive, stepping down 16/8/4/2/1 words so at most five
%% binaries are built, then the 1-3 byte tail.
-spec unmask_small(binary(), 0..16#FFFFFFFF) -> binary().
unmask_small(
    <<O1:32, O2:32, O3:32, O4:32, O5:32, O6:32, O7:32, O8:32, O9:32, O10:32, O11:32, O12:32, O13:32,
        O14:32, O15:32, O16:32>>,
    MK
) ->
    <<
        (O1 bxor MK):32,
        (O2 bxor MK):32,
        (O3 bxor MK):32,
        (O4 bxor MK):32,
        (O5 bxor MK):32,
        (O6 bxor MK):32,
        (O7 bxor MK):32,
        (O8 bxor MK):32,
        (O9 bxor MK):32,
        (O10 bxor MK):32,
        (O11 bxor MK):32,
        (O12 bxor MK):32,
        (O13 bxor MK):32,
        (O14 bxor MK):32,
        (O15 bxor MK):32,
        (O16 bxor MK):32
    >>;
unmask_small(<<O1:32, O2:32, O3:32, O4:32, O5:32, O6:32, O7:32, O8:32, Rest/binary>>, MK) ->
    <<
        (O1 bxor MK):32,
        (O2 bxor MK):32,
        (O3 bxor MK):32,
        (O4 bxor MK):32,
        (O5 bxor MK):32,
        (O6 bxor MK):32,
        (O7 bxor MK):32,
        (O8 bxor MK):32,
        (unmask_small(Rest, MK))/binary
    >>;
unmask_small(<<O1:32, O2:32, O3:32, O4:32, Rest/binary>>, MK) ->
    <<
        (O1 bxor MK):32,
        (O2 bxor MK):32,
        (O3 bxor MK):32,
        (O4 bxor MK):32,
        (unmask_small(Rest, MK))/binary
    >>;
unmask_small(<<O1:32, O2:32, Rest/binary>>, MK) ->
    <<(O1 bxor MK):32, (O2 bxor MK):32, (unmask_small(Rest, MK))/binary>>;
unmask_small(<<O:32, Rest/binary>>, MK) ->
    <<(O bxor MK):32, (unmask_small(Rest, MK))/binary>>;
unmask_small(<<O:24>>, MK) ->
    <<(O bxor (MK bsr 8)):24>>;
unmask_small(<<O:16>>, MK) ->
    <<(O bxor (MK bsr 16)):16>>;
unmask_small(<<O:8>>, MK) ->
    <<(O bxor (MK bsr 24)):8>>;
unmask_small(<<>>, _MK) ->
    <<>>.

-spec unmask_chunks(binary(), non_neg_integer(), binary()) -> binary().
unmask_chunks(
    <<O1:32, O2:32, O3:32, O4:32, O5:32, O6:32, O7:32, O8:32, O9:32, O10:32, O11:32, O12:32, O13:32,
        O14:32, O15:32, O16:32, Rest/binary>>,
    MK,
    Acc
) ->
    unmask_chunks(
        Rest,
        MK,
        <<Acc/binary, (O1 bxor MK):32, (O2 bxor MK):32, (O3 bxor MK):32, (O4 bxor MK):32,
            (O5 bxor MK):32, (O6 bxor MK):32, (O7 bxor MK):32, (O8 bxor MK):32, (O9 bxor MK):32,
            (O10 bxor MK):32, (O11 bxor MK):32, (O12 bxor MK):32, (O13 bxor MK):32,
            (O14 bxor MK):32, (O15 bxor MK):32, (O16 bxor MK):32>>
    );
unmask_chunks(<<O:32, Rest/binary>>, MK, Acc) ->
    T = O bxor MK,
    unmask_chunks(Rest, MK, <<Acc/binary, T:32>>);
unmask_chunks(<<O:24>>, MK, Acc) ->
    %% Tail of 1-3 bytes: XOR against the high bytes of the 32-bit mask
    %% (the bytes the cycle lands on next). Shifting the mask down beats
    %% repacking it into a binary and re-matching the leading bytes.
    T = O bxor (MK bsr 8),
    <<Acc/binary, T:24>>;
unmask_chunks(<<O:16>>, MK, Acc) ->
    T = O bxor (MK bsr 16),
    <<Acc/binary, T:16>>;
unmask_chunks(<<O:8>>, MK, Acc) ->
    T = O bxor (MK bsr 24),
    <<Acc/binary, T:8>>;
unmask_chunks(<<>>, _MK, Acc) ->
    Acc.

%% Encode a single WebSocket frame for the server→client direction.
%%
%% Server frames are sent unmasked per RFC 6455 §5.1. Picks the
%% shortest valid length encoding: 7-bit literal for ≤125 bytes,
%% 16-bit extended (126) for ≤65535, 64-bit extended (127) for larger.
%%
%% `Fin` controls the FIN bit — pass `true` for the only or last frame
%% of a message and `false` for non-final fragments of a continuation
%% sequence.
%%
%% Use `encode_frame/4` with `#{rsv1 => true}` once `permessage-deflate`
%% is negotiated and you're emitting a compressed first-fragment.
-doc false.
-spec encode_frame(opcode(), iodata(), boolean()) -> iodata().
encode_frame(Opcode, Payload, Fin) ->
    encode_frame(Opcode, Payload, Fin, #{}).

-doc false.
-spec encode_frame(opcode(), iodata(), boolean(), encode_opts()) -> iodata().
encode_frame(Opcode, Payload, Fin, Opts) ->
    Op = encode_opcode(Opcode),
    FinBit = fin_bit(Fin),
    Rsv1Bit = rsv_bit(maps:get(rsv1, Opts, false)),
    Len = iolist_size(Payload),
    Header = encode_header(FinBit, Rsv1Bit, Op, Len),
    [Header, Payload].

%% A final, uncompressed frame whose payload size the caller already
%% measured: the session sizes each outbound payload once for its
%% `ws_frame_out` event, and a deep iolist (a JSON encoder's output) is
%% not cheap to walk twice.
-doc false.
-spec encode_frame_sized(opcode(), iodata(), non_neg_integer()) -> iodata().
encode_frame_sized(Opcode, Payload, Len) ->
    [encode_header(1, 0, encode_opcode(Opcode), Len), Payload].

-spec encode_header(0 | 1, 0 | 1, 0..15, non_neg_integer()) -> binary().
encode_header(FinBit, Rsv1Bit, Op, Len) when Len =< 125 ->
    <<FinBit:1, Rsv1Bit:1, 0:2, Op:4, 0:1, Len:7>>;
encode_header(FinBit, Rsv1Bit, Op, Len) when Len =< 16#FFFF ->
    <<FinBit:1, Rsv1Bit:1, 0:2, Op:4, 0:1, 126:7, Len:16>>;
encode_header(FinBit, Rsv1Bit, Op, Len) ->
    <<FinBit:1, Rsv1Bit:1, 0:2, Op:4, 0:1, 127:7, Len:64>>.

-spec encode_opcode(opcode()) -> 0..15.
encode_opcode(continuation) -> ?OP_CONTINUATION;
encode_opcode(text) -> ?OP_TEXT;
encode_opcode(binary) -> ?OP_BINARY;
encode_opcode(close) -> ?OP_CLOSE;
encode_opcode(ping) -> ?OP_PING;
encode_opcode(pong) -> ?OP_PONG.

-spec fin_bit(boolean()) -> 0 | 1.
fin_bit(true) -> 1;
fin_bit(false) -> 0.

-spec rsv_bit(boolean()) -> 0 | 1.
rsv_bit(true) -> 1;
rsv_bit(false) -> 0.

%% `-on_load` callback. Compiles the Sec-WebSocket-Extensions
%% splitter patterns once and stashes them in `persistent_term` so
%% the per-handshake parse has no setup cost.
-spec init_patterns() -> ok.
init_patterns() ->
    persistent_term:put(?EXT_OFFER_CP_KEY, binary:compile_pattern(~",")),
    persistent_term:put(?EXT_PARAM_CP_KEY, binary:compile_pattern(~";")),
    persistent_term:put(?EXT_KV_CP_KEY, binary:compile_pattern(~"=")),
    persistent_term:put(?EXT_QUOTE_CP_KEY, binary:compile_pattern(~"\"")),
    ok.
