-module(roadrunner_http).
-moduledoc """
Protocol-version-agnostic HTTP semantics shared by HTTP/1.1
(`roadrunner_http1`) and HTTP/2 (`roadrunner_http2_*`) modules.

What lives here is RFC 9110 semantics — types and helpers whose
meaning doesn't depend on wire framing — not RFC 9112 syntax.
The HTTP/1.1 wire codec (request-line / header / chunked
parsers, status-line + CRLF response encoder) stays in
`roadrunner_http1`. HTTP/2 frame codec + HPACK live in their
own modules.

Items here:

- Header list shape: `[{binary(), binary()}]`.
- HTTP status codes: `100..599` and the redirect subset.
- Protocol version tuple: `{Major, Minor}`.
- IMF-fixdate formatter (`http_date_now/0` for the current
  time, `format_http_date/1` for an arbitrary posix timestamp)
  for the `Date` response header per RFC 9110 §5.6.7 and the
  `Last-Modified` response header used by the static handler.
- Header field-value safety (RFC 9110 §5.5): reject CR/LF/NUL in a
  header name or value before it reaches the wire
  (`check_header_safe/2`), shared by every version's response path.
- Connection-specific field stripping (RFC 9113 §8.2.2 / RFC 9114
  §4.2): drop the hop-by-hop fields HTTP/2 and HTTP/3 MUST NOT
  generate from a response field section
  (`strip_connection_specific_fields/1`), or do it fused with the
  field-value check in a single pass
  (`strip_connection_specific_fields_safe/1`); HTTP/1.1 honours these
  fields, so it does not strip.

`roadrunner_http1` and `roadrunner_req` re-export the primitive
types as aliases so existing callers keep compiling unchanged.
The request map shape lives in `roadrunner_req` alongside the
accessors that operate on it.
""".

-export([http_date_now/0, format_http_date/1, with_date/1, auto_headers/2]).
-export([with_defaults/2, drop_unset/1]).
-export([header_list_size/1, fits_header_list_size/2]).
-export([check_header_safe/2, is_header_safe/1, unsafe_header/1]).
-export([strip_connection_specific_fields/1, strip_connection_specific_fields_safe/1]).
-export([framing_field/1, without_framing/1]).
-export([
    request_pseudo_headers/1,
    has_pseudo_header/1,
    check_request_authority/3,
    request_context/6,
    request_context_scheme/1,
    valid_host/1,
    valid_target_bytes/1,
    valid_method/1,
    check_fields/1,
    valid_field_name/1,
    valid_field_value/1,
    request_content_length/1,
    expectation/1,
    body_length_fits/3,
    append_body/2,
    append_body/3,
    hold_body/2,
    own_body/3,
    build_request/7
]).

-export_type([headers/0, status/0, redirect_status/0, version/0, request_context/0]).

%% An internal type that `-doc false` exported functions take: hidden from
%% the docs like those functions.
%% The compiler warns of a hidden type even when only hidden functions use it, on
%% OTP 27 to 29, though its own comment in `beam_doc` says otherwise.
-compile({nowarn_hidden_doc, [{request_context, 0}]}).

-include("roadrunner_swar.hrl").

%% Lanes holding a byte of at least `N` (`N` =< 0x80), exactly: each
%% lane's high bit is set before the subtraction, so no borrow crosses
%% into the next lane and no lane is flagged by its neighbour. Only
%% meaningful for lanes below 0x80; the caller rules the others out.
-define(SWAR_AT_LEAST(X, N),
    ((((X) bor ?SWAR_BYTES(128)) - ?SWAR_BYTES(N)) band ?SWAR_BYTES(128))
).

%% Body payloads shorter than this are gathered (`append_body/2`): a list
%% cell and a binary of its own take about 100 bytes, which is little next
%% to a payload this long and many times a short one.
-define(GATHER_BELOW, 512).

%% A byte of a token (RFC 9110 §5.6.2).
-define(IS_TCHAR(C),
    (C >= $a andalso C =< $z orelse C =:= $- orelse C >= $A andalso C =< $Z orelse
        C >= $0 andalso C =< $9 orelse C =:= $_ orelse C =:= $. orelse C =:= $! orelse
        C >= $# andalso C =< $' orelse C =:= $* orelse C =:= $+ orelse C =:= $^ orelse
        C =:= $` orelse C =:= $| orelse C =:= $~)
).

%% The gathered payloads are the tail of the list, which iodata allows.
-dialyzer({no_improper_lists, [append_body/2, gather_body/2, own_body/3]}).

-doc "Header fields as `{Name, Value}` pairs, in order. Request names are lowercase.".
-type headers() :: [{Name :: binary(), Value :: binary()}].
-doc "An HTTP status code.".
-type status() :: 100..599.
-doc "A redirect status code, such as `301` or `302`.".
-type redirect_status() :: 300..399.
-doc "An HTTP version as `{Major, Minor}`: HTTP/1.0, HTTP/1.1, HTTP/2 or HTTP/3.".
-type version() :: {1, 0} | {1, 1} | {2, 0} | {3, 0}.

%% The per-connection fields an HTTP/2 or HTTP/3 connection passes to
%% build a request.
-record(request_context, {
    peer :: roadrunner_event_handler:peer(),
    conn_info :: roadrunner_req:conn_info(),
    scheme :: http | https,
    request_id :: binary(),
    listener_name :: atom(),
    %% When the request's header block was decoded, in
    %% `erlang:monotonic_time(millisecond)`.
    headers_at :: integer()
}).

%% A `#request_context{}`, opaque to the connection loops.
-doc false.
-opaque request_context() :: #request_context{}.

%% Why `request_pseudo_headers/1` rejects an HTTP/2 or HTTP/3 request's
%% pseudo-header section.
-type pseudo_error() ::
    missing_pseudo_header
    | duplicate_pseudo_header
    | unknown_pseudo_header
    | pseudo_after_regular
    | empty_path
    | bad_path
    | bad_method
    | bad_connect
    | not_implemented.

-doc """
Format the current UTC time as an IMF-fixdate per RFC 9110 §5.6.7
— the canonical HTTP `Date` header format, e.g.
`Sun, 06 Nov 1994 08:49:37 GMT`. Used by the dispatch layer to
auto-inject the `Date` response header per RFC 9110 §6.6.1.

Built from a date stamp the application refreshes once a second, so
a read is one `persistent_term` lookup and one 29-byte binary on the
caller's heap, the same in a long-lived HTTP/1 connection and in a
per-request HTTP/2 or HTTP/3 stream worker.
Without a running clock (code run outside the application) it formats
the system time instead, which is correct but slower.
""".
-spec http_date_now() -> binary().
http_date_now() ->
    roadrunner_clock:date().

-doc """
Inject a `Date` response header (RFC 9110 §6.6.1) unless the handler
already set one. Shared by the HTTP/1, HTTP/2, and HTTP/3 response
paths so every response carries `Date` from the one cached clock
(`http_date_now/0`). RFC 9110 makes `Date` a MUST on 2xx/3xx/4xx and
a MAY on 1xx/5xx, so injecting it unconditionally is conformant.
""".
-spec with_date(headers()) -> headers().
with_date(Headers) ->
    case lists:keymember(~"date", 1, Headers) of
        true -> Headers;
        false -> [{~"date", http_date_now()} | Headers]
    end.

-doc """
Inject the framework's automatic response headers for an HTTP/1 or
HTTP/2 (TCP) response: `Date` always (RFC 9110 §6.6.1) plus `Alt-Svc`
advertising the listener's HTTP/3 endpoint (RFC 7838) when it co-serves
h3 on a fixed port. The caller passes the precomputed `Alt-Svc` value
(cached on the connection loop record), or `undefined` when no h3 is
co-served. HTTP/3 responses use `with_date/1` directly — a client
already on h3 needs no Alt-Svc.
""".
-spec auto_headers(headers(), binary() | undefined) -> headers().
auto_headers(Headers, AltSvc) ->
    with_alt_svc(with_date(Headers), AltSvc).

%% Prepend the precomputed `Alt-Svc` value when the listener co-serves
%% h3 — `undefined` otherwise. `Alt-Svc` is list-valued (RFC 7838 §3 /
%% RFC 9110 §5.3), so it composes with any handler-set value; no de-dup
%% needed (unlike the singular `Date`).
-spec with_alt_svc(headers(), binary() | undefined) -> headers().
with_alt_svc(Headers, undefined) ->
    Headers;
with_alt_svc(Headers, AltSvc) ->
    [{~"alt-svc", AltSvc} | Headers].

%% Prepend each default the headers don't already carry, so a handler-set
%% value always wins. Body recursion preserves the default order. Used by
%% middlewares (`roadrunner_cors`, `roadrunner_security_headers`) to merge
%% their pre-built header set onto the handler's response. Headers-first,
%% matching `with_date/1` / `with_alt_svc/2`.
-doc false.
-spec with_defaults(headers(), Defaults :: headers()) -> headers().
with_defaults(Headers, []) ->
    Headers;
with_defaults(Headers, [{Name, _} = Default | Rest]) ->
    case lists:keymember(Name, 1, Headers) of
        true -> with_defaults(Headers, Rest);
        false -> [Default | with_defaults(Headers, Rest)]
    end.

%% Drop the candidates whose value resolved to `false` (the header doesn't
%% apply), leaving a plain header list. Middlewares call this once, at compile
%% time, so the per-request `with_defaults/2` only ever prepends real headers.
-doc false.
-spec drop_unset([{binary(), binary() | false}]) -> headers().
drop_unset(Candidates) ->
    [Header || {_Name, Value} = Header <- Candidates, Value =/= false].

%% RFC 7541 §4.1: the uncompressed size of a header list is the sum over
%% its fields of `byte_size(Name) + byte_size(Value) + 32`. This is the
%% unit bounded by SETTINGS_MAX_HEADER_LIST_SIZE (h2, RFC 9113 §6.5.2)
%% and SETTINGS_MAX_FIELD_SECTION_SIZE (h3, RFC 9114 §7.2.4.1), distinct
%% from the compressed on-wire block the `max_header_block` cap bounds.
-doc false.
-spec header_list_size(headers()) -> non_neg_integer().
header_list_size([{Name, Value} | Rest]) ->
    byte_size(Name) + byte_size(Value) + 32 + header_list_size(Rest);
header_list_size([]) ->
    0.

%% Whether a response field section fits the peer's own limit on it, its
%% SETTINGS_MAX_HEADER_LIST_SIZE (h2, RFC 9113 §6.5.2) or
%% SETTINGS_MAX_FIELD_SECTION_SIZE (h3, RFC 9114 §4.2.2), counted as
%% `header_list_size/1`. Callers check for no limit first, so this sizes
%% the section only when the peer set one.
-doc false.
-spec fits_header_list_size(headers(), non_neg_integer()) -> boolean().
fits_header_list_size(Fields, Limit) ->
    header_list_size(Fields) =< Limit.

-doc """
Format a posix timestamp (seconds since epoch) as an IMF-fixdate
per RFC 9110 §5.6.7. Same shape as `http_date_now/0` but for an
explicit timestamp — used by the static file handler to emit the
`Last-Modified` header for a file's mtime.
""".
-spec format_http_date(integer()) -> binary().
format_http_date(Posix) ->
    roadrunner_clock:format(Posix).

-doc """
Validate a header name or value before it goes on the wire. A name has to
be a token (RFC 9110 §5.6.2), so it has no space and no colon. A value
contains no CR, LF, or NUL — the bytes that would let an attacker who
controls the value inject new headers (or terminate the header block
early). Crashes with `{header_injection, Kind, Bin}` on one that is not
like that.

Public so any response path emitting a single header (e.g.
`roadrunner_stream_response` for chunked-response trailers) can run
the check before writing to the wire.
""".
-spec check_header_safe(binary(), name | value) -> ok.
check_header_safe(Bin, Kind) ->
    case is_safe(Kind, Bin) of
        true -> ok;
        false -> error({header_injection, Kind, Bin})
    end.

-spec is_safe(name | value, binary()) -> boolean().
is_safe(name, Name) -> is_token(Name);
is_safe(value, Value) -> is_header_safe(Value).

%% The kind of the first field that must not go on the wire (`check_header_safe/2`),
%% or `none`: the check a response path that answers 500 for one, instead
%% of crashing on it, runs before anything is sent.
-doc false.
-spec unsafe_header(headers()) -> none | name | value.
unsafe_header([]) ->
    none;
unsafe_header([{Name, Value} | Rest]) ->
    case is_token(Name) of
        true ->
            case is_header_safe(Value) of
                true -> unsafe_header(Rest);
                false -> value
            end;
        false ->
            name
    end.

%% Whether `Name` can be the name of a header, in any case of letters. The names that many
%% responses have stand here as they are: it takes less to find one of them than to go over
%% its bytes.
-spec is_token(binary()) -> boolean().
is_token(~"content-type") -> true;
is_token(~"content-length") -> true;
is_token(~"date") -> true;
is_token(~"server") -> true;
is_token(~"connection") -> true;
is_token(~"cache-control") -> true;
is_token(~"etag") -> true;
is_token(~"last-modified") -> true;
is_token(~"vary") -> true;
is_token(~"location") -> true;
is_token(~"set-cookie") -> true;
is_token(~"content-encoding") -> true;
is_token(~"accept-ranges") -> true;
is_token(~"content-range") -> true;
is_token(~"transfer-encoding") -> true;
is_token(~"allow") -> true;
is_token(~"retry-after") -> true;
is_token(~"expires") -> true;
is_token(~"content-disposition") -> true;
is_token(~"x-request-id") -> true;
is_token(~"access-control-allow-origin") -> true;
is_token(~"content-security-policy") -> true;
is_token(~"referrer-policy") -> true;
is_token(~"strict-transport-security") -> true;
is_token(~"x-content-type-options") -> true;
is_token(~"x-frame-options") -> true;
is_token(~"grpc-status") -> true;
is_token(~"grpc-message") -> true;
is_token(<<C, Rest/binary>>) when ?IS_TCHAR(C) -> is_token_rest(Rest);
is_token(_Name) -> false.

-spec is_token_rest(binary()) -> boolean().
is_token_rest(<<C, Rest/binary>>) when ?IS_TCHAR(C) -> is_token_rest(Rest);
is_token_rest(Rest) -> Rest =:= ~"".

%% `true` when `Bin` holds no CR, LF or NUL. SWAR, 7 bytes per step (see
%% `roadrunner_swar.hrl`): a word with no byte below 0x0E is safe; a word
%% that flags, a tab or another low control byte, gets the exact byte
%% check. 30-65% faster than `binary:match/2` with a
%% compiled CR/LF/NUL pattern from 3 bytes up. Exported for the callers
%% that want a boolean (the HTTP/2 and HTTP/3 response gate answers 500
%% instead of crashing); most want `check_header_safe/2`.
-doc false.
%% Two 7-byte words per step, then at most one more word, then the last 0
%% to 6 bytes as a single integer (`header_safe_tail/1`), so no clean byte
%% is walked one at a time (a 97-byte User-Agent 67 -> 47 ns, a 4-byte
%% value 26 -> 17 ns). A flagged word or tail is checked byte by byte.
-spec is_header_safe(binary()) -> boolean().
is_header_safe(<<X:56, Y:56, Rest/binary>> = Bin) ->
    case ?SWAR_HIGH(?SWAR_BELOW(X, 16#0E) bor ?SWAR_BELOW(Y, 16#0E)) of
        0 ->
            is_header_safe(Rest);
        _ ->
            <<Words:14/binary, _/binary>> = Bin,
            is_header_safe_bytes(Words) andalso is_header_safe(Rest)
    end;
is_header_safe(<<X:56, Rest/binary>> = Bin) ->
    case ?SWAR_HIGH(?SWAR_BELOW(X, 16#0E)) of
        0 -> header_safe_tail(Rest);
        _ -> is_header_safe_bytes(Bin)
    end;
is_header_safe(Tail) ->
    header_safe_tail(Tail).

%% The last 0 to 6 bytes as one integer, tested like a word with the lane
%% constants cut to its size (`?SWAR_BELOW(X, 16#0E)` and `?SWAR_HIGH/1`
%% over N lanes): one clause per size keeps the constants literal.
-spec header_safe_tail(binary()) -> boolean().
header_safe_tail(<<X:48>> = Tail) ->
    header_safe_lanes(X, 16#0E0E0E0E0E0E, 16#FFFFFFFFFFFF, 16#808080808080, Tail);
header_safe_tail(<<X:40>> = Tail) ->
    header_safe_lanes(X, 16#0E0E0E0E0E, 16#FFFFFFFFFF, 16#8080808080, Tail);
header_safe_tail(<<X:32>> = Tail) ->
    header_safe_lanes(X, 16#0E0E0E0E, 16#FFFFFFFF, 16#80808080, Tail);
header_safe_tail(<<X:24>> = Tail) ->
    header_safe_lanes(X, 16#0E0E0E, 16#FFFFFF, 16#808080, Tail);
header_safe_tail(<<X:16>> = Tail) ->
    header_safe_lanes(X, 16#0E0E, 16#FFFF, 16#8080, Tail);
header_safe_tail(<<X:8>> = Tail) ->
    header_safe_lanes(X, 16#0E, 16#FF, 16#80, Tail);
header_safe_tail(<<>>) ->
    true.

-spec header_safe_lanes(
    non_neg_integer(), pos_integer(), pos_integer(), pos_integer(), binary()
) -> boolean().
header_safe_lanes(X, Below, All, High, Tail) ->
    case ((X - Below) band (X bxor All)) band High of
        0 -> true;
        _ -> is_header_safe_bytes(Tail)
    end.

-spec is_header_safe_bytes(binary()) -> boolean().
is_header_safe_bytes(<<0, _/binary>>) -> false;
is_header_safe_bytes(<<$\n, _/binary>>) -> false;
is_header_safe_bytes(<<$\r, _/binary>>) -> false;
is_header_safe_bytes(<<_, Rest/binary>>) -> is_header_safe_bytes(Rest);
is_header_safe_bytes(<<>>) -> true.

-doc """
Drop connection-specific header fields from an HTTP/2 or HTTP/3
response field section. RFC 9113 §8.2.2 and RFC 9114 §4.2 forbid
*generating* `connection`, `keep-alive`, `proxy-connection`,
`transfer-encoding`, or `upgrade` over those protocols — they are
hop-by-hop fields (RFC 9110 §7.6.1) meaningful only on an HTTP/1.1
connection. A handler shared across protocols may set one (e.g.
`connection: close`, idiomatic on h1); stripping it on h2/h3 keeps that
handler working while staying conformant, since the framework never
puts the field on the wire. HTTP/1.1 honours these fields, so its
response path does not strip.
""".
-spec strip_connection_specific_fields(headers()) -> headers().
strip_connection_specific_fields(Headers) ->
    [Field || {Name, _} = Field <- Headers, not connection_specific_field(Name)].

-doc """
Single-pass combination of `check_header_safe/2` and
`strip_connection_specific_fields/1` for the HTTP/2 and HTTP/3 trailer
paths, which crash on injection because the status is already sent: in
one traversal it rejects CR/LF/NUL in any name or value (crashing with
`{header_injection, Kind, Bin}`, like `check_header_safe/2`) and drops
the connection-specific fields h2/h3 MUST NOT generate. HTTP/2 and
HTTP/3 response headers answer 500 on injection instead of crashing, so
they run the non-crashing check and `strip_connection_specific_fields/1`
separately.
""".
-spec strip_connection_specific_fields_safe(headers()) -> headers().
%% One pass: check CR/LF/NUL on every field (including ones about to be
%% dropped, matching the prior two-pass behaviour) and cons the field
%% only when it is not connection-specific. Mirrors h1's fused
%% `encode_headers/1`.
strip_connection_specific_fields_safe([]) ->
    [];
strip_connection_specific_fields_safe([{Name, Value} = Field | Rest]) ->
    ok = check_header_safe(Name, name),
    ok = check_header_safe(Value, value),
    case connection_specific_field(Name) of
        true -> strip_connection_specific_fields_safe(Rest);
        false -> [Field | strip_connection_specific_fields_safe(Rest)]
    end.

%% The RFC 9110 §7.6.1 connection-specific (hop-by-hop) field names that
%% RFC 9113 §8.2.2 / RFC 9114 §4.2 forbid an h2/h3 endpoint from
%% generating. Function-clause dispatch mirrors the request-side
%% `check_banned/1` in `roadrunner_http2_request` / `roadrunner_http3_request`.
-spec connection_specific_field(binary()) -> boolean().
connection_specific_field(~"connection") -> true;
connection_specific_field(~"keep-alive") -> true;
connection_specific_field(~"proxy-connection") -> true;
connection_specific_field(~"transfer-encoding") -> true;
connection_specific_field(~"upgrade") -> true;
connection_specific_field(_) -> false.

%% Whether a field of this name says where the content of an HTTP/1.1 message ends (RFC
%% 9112 §6.3): `coding` for a `transfer-encoding`, `length` for a `content-length`, both in
%% any case of letters.
-doc false.
-spec framing_field(binary()) -> none | coding | length.
framing_field(~"content-length") ->
    length;
framing_field(~"transfer-encoding") ->
    coding;
framing_field(Name) when byte_size(Name) =:= 14; byte_size(Name) =:= 17 ->
    case roadrunner_bin:ascii_lowercase(Name) of
        ~"content-length" -> length;
        ~"transfer-encoding" -> coding;
        _ -> none
    end;
framing_field(_Name) ->
    none.

%% `Headers` without the fields that say where the content ends.
-doc false.
-spec without_framing(headers()) -> headers().
without_framing(Headers) ->
    [Header || {Name, _} = Header <- Headers, framing_field(Name) =:= none].

%% `Regular` without its `host` field. HTTP/2 and HTTP/3 clients usually
%% send `:authority` alone, and `lists:keydelete/3` rebuilds the whole list
%% when the key is absent, so look first: `lists:keymember/3` scans without
%% allocating (8 headers: 92 -> 58 ns).
-spec without_host(headers()) -> headers().
without_host(Regular) ->
    case lists:keymember(~"host", 1, Regular) of
        true -> lists:keydelete(~"host", 1, Regular);
        false -> Regular
    end.

%% The request pseudo-header section shared by HTTP/2 and HTTP/3 (RFC
%% 9113 §8.3.1, RFC 9114 §4.3.1): the same four pseudo-headers under the
%% same rules. Returns them with the regular headers after them; each
%% protocol's own checks on those regular headers run in its request
%% module.
-doc false.
-spec request_pseudo_headers(headers()) ->
    {ok, Method :: binary(), Path :: binary(), Authority :: binary() | undefined, headers()}
    | {error, pseudo_error()}.
request_pseudo_headers(Headers) ->
    pseudo(Headers, undefined, undefined, undefined, undefined).

%% Collect the leading pseudo-headers (names starting with `:`) into
%% arguments, `undefined` until seen, then check that none follows the
%% first regular header and hand back that tail of the list as is. No
%% map and no rebuilt header list (a 6-header HTTP/2 request: 283 ns ->
%% 108 ns, against partitioning into a map plus a reversed accumulator).
%% Errors keep their order: a bad, duplicate or misplaced pseudo-header
%% first, then a missing one or an empty `:path`.
-spec pseudo(
    headers(),
    binary() | undefined,
    binary() | undefined,
    binary() | undefined,
    binary() | undefined
) ->
    {ok, binary(), binary(), binary() | undefined, headers()}
    | {error, pseudo_error()}.
pseudo([{~":method", Value} | Rest], undefined, Scheme, Authority, Path) ->
    pseudo(Rest, Value, Scheme, Authority, Path);
pseudo([{~":scheme", Value} | Rest], Method, undefined, Authority, Path) ->
    pseudo(Rest, Method, Value, Authority, Path);
pseudo([{~":authority", Value} | Rest], Method, Scheme, undefined, Path) ->
    pseudo(Rest, Method, Scheme, Value, Path);
pseudo([{~":path", Value} | Rest], Method, Scheme, Authority, undefined) ->
    pseudo(Rest, Method, Scheme, Authority, Value);
pseudo([{Name, _} | _], _Method, _Scheme, _Authority, _Path) when
    Name =:= ~":method"; Name =:= ~":scheme"; Name =:= ~":authority"; Name =:= ~":path"
->
    {error, duplicate_pseudo_header};
pseudo([{<<":", _/binary>>, _} | _], _Method, _Scheme, _Authority, _Path) ->
    {error, unknown_pseudo_header};
pseudo(Regular, Method, Scheme, Authority, Path) ->
    case no_pseudo(Regular) of
        ok -> validate_pseudo(Method, Scheme, Authority, Path, Regular);
        {error, _} = E -> E
    end.

%% Whether trailers carry a pseudo-header, which makes the request
%% malformed (RFC 9113 §8.1, RFC 9114 §4.3).
-doc false.
-spec has_pseudo_header(headers()) -> boolean().
has_pseudo_header(Trailers) ->
    no_pseudo(Trailers) =/= ok.

%% A pseudo-header arriving after a regular header is malformed (RFC 9113
%% §8.1.2.1, RFC 9114 §4.3.1).
-spec no_pseudo(headers()) -> ok | {error, pseudo_after_regular}.
no_pseudo([{<<":", _/binary>>, _} | _]) -> {error, pseudo_after_regular};
no_pseudo([_ | Rest]) -> no_pseudo(Rest);
no_pseudo([]) -> ok.

-spec validate_pseudo(
    binary() | undefined,
    binary() | undefined,
    binary() | undefined,
    binary() | undefined,
    headers()
) ->
    {ok, binary(), binary(), binary() | undefined, headers()}
    | {error, pseudo_error()}.
%% CONNECT carries only `:method` and `:authority` (RFC 9113 §8.5, RFC 9114
%% §4.4); roadrunner doesn't open tunnels, so a well-formed one is not
%% implemented (a 501, as on HTTP/1.1) and one with a `:scheme` or a
%% `:path` is malformed (no extended CONNECT is advertised). Any other
%% request needs `:method`, `:scheme` and a `:path` holding an
%% origin-form (`/` then US-ASCII without CTL, SP or DEL), or `*` for a
%% server-wide OPTIONS (RFC 9113 §8.3.1, RFC 9114 §4.3.1): the same
%% target rules HTTP/1.1 applies.
validate_pseudo(~"CONNECT", undefined, Authority, undefined, _Regular) when
    Authority =/= undefined
->
    {error, not_implemented};
validate_pseudo(~"CONNECT", _Scheme, _Authority, _Path, _Regular) ->
    {error, bad_connect};
validate_pseudo(_Method, _Scheme, _Authority, ~"", _Regular) ->
    {error, empty_path};
validate_pseudo(Method, Scheme, Authority, Path, Regular) when
    Method =/= undefined, Scheme =/= undefined, Path =/= undefined
->
    case valid_method(Method) of
        true ->
            case valid_path(Method, Path) of
                true -> {ok, Method, Path, Authority, Regular};
                false -> {error, bad_path}
            end;
        false ->
            {error, bad_method}
    end;
validate_pseudo(_Method, _Scheme, _Authority, _Path, _Regular) ->
    {error, missing_pseudo_header}.

%% A request method on HTTP/2 and HTTP/3: any RFC 9110 token (§9.1), so an
%% extension method like UPnP's M-SEARCH, or a lowercase one, reaches the
%% handler, but nothing with a space or a control byte in it does. The
%% usual ones are matched whole. HTTP/1.1 takes uppercase letters only
%% (`roadrunner_http1:validate_method/1`).
-doc false.
-spec valid_method(binary()) -> boolean().
valid_method(~"GET") -> true;
valid_method(~"POST") -> true;
valid_method(~"HEAD") -> true;
valid_method(~"PUT") -> true;
valid_method(~"DELETE") -> true;
valid_method(~"PATCH") -> true;
valid_method(~"OPTIONS") -> true;
valid_method(<<>>) -> false;
valid_method(Method) -> method_token(Method).

%% A token byte is a field name's, which are lowercase on these protocols,
%% or an uppercase letter.
-spec method_token(binary()) -> boolean().
method_token(<<C, Rest/binary>>) when C >= $A, C =< $Z -> method_token(Rest);
method_token(<<>>) -> true;
method_token(<<C, Rest/binary>>) -> field_name(<<C>>) andalso method_token(Rest).

-spec valid_path(binary(), binary()) -> boolean().
valid_path(_Method, <<$/, _/binary>> = Path) -> valid_target_bytes(Path);
valid_path(~"OPTIONS", ~"*") -> true;
valid_path(_Method, _Path) -> false.

%% Request-target bytes, shared by the HTTP/1.1 request line and the
%% HTTP/2 and HTTP/3 `:path`: US-ASCII (RFC 3986 §2; raw UTF-8 or other
%% high bytes must be percent-encoded) without CTL, SP or DEL, and
%% without `#` or `\\`. A fragment is never part of a request-target (RFC
%% 9112 §3.2) and browsers don't send one; a backslash is no URI byte, and
%% browsers turn it into `/` for http(s), so a raw one only comes from a
%% client that another server could normalize differently. The other
%% bytes RFC 3986 leaves out (`{` `}` `|` `^` `` ` `` and `"` `<` `>`)
%% stay accepted: browsers send several of them unencoded, per the WHATWG
%% URL standard's percent-encode sets.
-doc false.
-spec valid_target_bytes(binary()) -> boolean().
valid_target_bytes(<<C, Rest/binary>>) when C > 16#20, C < 16#7F, C =/= $#, C =/= $\\ ->
    valid_target_bytes(Rest);
valid_target_bytes(<<>>) ->
    true;
valid_target_bytes(_) ->
    false.

%% Field validity shared by HTTP/2 and HTTP/3 (RFC 9113 §8.2.1, RFC 9114
%% §4.2). HTTP/2 applies the two predicates as HPACK decodes each literal
%% field, so a field the dynamic table repeats is checked once per
%% connection; HTTP/3 (whose QPACK decoder takes dynamic-table entries
%% as inserted) runs `check_fields/1` over each request's fields. A request breaking them
%% is malformed, so a CR or LF never reaches a handler that copies a
%% value into something line-based.
-doc false.
-spec check_fields(headers()) -> ok | {error, bad_field_name | bad_field_value}.
check_fields([{Name, Value} | Rest]) ->
    case valid_field_name(Name) of
        true ->
            case valid_field_value(Value) of
                true -> check_fields(Rest);
                false -> {error, bad_field_value}
            end;
        false ->
            {error, bad_field_name}
    end;
check_fields([]) ->
    ok.

%% A field name is an RFC 9110 token without uppercase letters, after a
%% pseudo-header's leading colon (which pseudo-headers are known is
%% `request_pseudo_headers/1`'s call), so HTTP/2 and HTTP/3 take the same
%% names HTTP/1.1 does. Both clauses match the binary and hand the rest
%% to functions that only match it, so the compiler passes one match
%% context down the chain instead of building sub-binaries: this runs for
%% every decoded HTTP/2 and HTTP/3 field, on the long-lived connection
%% process.
-doc false.
-spec valid_field_name(binary()) -> boolean().
valid_field_name(<<$:, Name/binary>>) -> field_name(Name);
valid_field_name(<<Name/binary>>) -> field_name(Name).

%% The first byte of a name: an empty name is invalid.
-spec field_name(binary()) -> boolean().
field_name(<<C, Rest/binary>>) when C >= $a, C =< $z; C =:= $-; C >= $0, C =< $9 ->
    field_name_bytes(Rest);
field_name(<<C, Rest/binary>>) when
    C =:= $!;
    C =:= $#;
    C =:= $$;
    C =:= $%;
    C =:= $&;
    C =:= $';
    C =:= $*;
    C =:= $+;
    C =:= $.;
    C =:= $^;
    C =:= $_;
    C =:= $`;
    C =:= $|;
    C =:= $~
->
    field_name_bytes(Rest);
field_name(_) ->
    false.

-spec field_name_bytes(binary()) -> boolean().
field_name_bytes(<<C, Rest/binary>>) when C >= $a, C =< $z; C =:= $-; C >= $0, C =< $9 ->
    field_name_bytes(Rest);
field_name_bytes(<<C, Rest/binary>>) when
    C =:= $!;
    C =:= $#;
    C =:= $$;
    C =:= $%;
    C =:= $&;
    C =:= $';
    C =:= $*;
    C =:= $+;
    C =:= $.;
    C =:= $^;
    C =:= $_;
    C =:= $`;
    C =:= $|;
    C =:= $~
->
    field_name_bytes(Rest);
field_name_bytes(<<>>) ->
    true;
field_name_bytes(_) ->
    false.

%% A field value holds no NUL, CR or LF, and neither starts nor ends with
%% SP or HTAB.
-doc false.
-spec valid_field_value(binary()) -> boolean().
valid_field_value(<<>>) ->
    true;
valid_field_value(<<C, _/binary>>) when C =:= $\s; C =:= $\t ->
    false;
valid_field_value(Value) ->
    case binary:last(Value) of
        C when C =:= $\s; C =:= $\t -> false;
        _ -> is_header_safe(Value)
    end.

%% The request authority rule shared by HTTP/2 and HTTP/3 (RFC 9113 §8.3.1,
%% RFC 9114 §4.3.1). Roadrunner only serves `http` and `https`, both with a
%% mandatory authority component (QUIC is always `https`, and an HTTP/2
%% request's scheme is the connection's), so the request MUST carry an
%% `:authority` pseudo-header or a `host` header; if present neither is
%% empty, each is a `uri-host [":" port]` (`valid_host/1`, which also
%% refuses the userinfo RFC 9113 §8.3.1 forbids), and if both appear they
%% MUST name the same entity. The empty-value clauses come first so an
%% empty value keeps its own reason. Byte-equal values, what every real
%% client sends, match without normalizing.
-doc false.
-spec check_request_authority(binary() | undefined, headers(), http | https) ->
    ok
    | {error,
        missing_authority
        | empty_authority
        | bad_authority
        | authority_mismatch
        | duplicate_host}.
check_request_authority(Authority, Regular, Scheme) ->
    case {Authority, find_host(Regular)} of
        {_, multiple} ->
            {error, duplicate_host};
        {undefined, undefined} ->
            {error, missing_authority};
        {~"", _} ->
            {error, empty_authority};
        {_, ~""} ->
            {error, empty_authority};
        {_, Host} ->
            case valid_present_host(Authority) andalso valid_present_host(Host) of
                true -> same_authority(Authority, Host, Scheme);
                false -> {error, bad_authority}
            end
    end.

-spec valid_present_host(binary() | undefined) -> boolean().
valid_present_host(undefined) -> true;
valid_present_host(Value) -> valid_host(Value).

-spec same_authority(binary() | undefined, binary() | undefined, http | https) ->
    ok | {error, authority_mismatch}.
same_authority(Same, Same, _Scheme) ->
    ok;
same_authority(_Authority, undefined, _Scheme) ->
    ok;
same_authority(undefined, _Host, _Scheme) ->
    ok;
same_authority(Authority, Host, Scheme) ->
    case normalize_authority(Authority, Scheme) =:= normalize_authority(Host, Scheme) of
        true -> ok;
        false -> {error, authority_mismatch}
    end.

%% Whether a Host field value (or an HTTP/2 or HTTP/3 `:authority`) is a
%% `uri-host [":" port]` with a non-empty host (RFC 9110 §7.2 and §4.2.1,
%% RFC 3986 §3.2.2): a bracketed IP literal or a reg-name (which also
%% covers IPv4), then an optional `:` and digits. A userinfo `@`, a path,
%% whitespace or a second host after a comma all fall outside it, and RFC
%% 9112 §3.2 answers such a Host with 400. The host stays as sent; this
%% only decides whether it is well formed.
-doc false.
-spec valid_host(binary()) -> boolean().
valid_host(<<$[, Rest/binary>>) -> ip_literal(Rest, false);
valid_host(Value) -> reg_name_words(Value, false).

%% A host name is mostly letters, digits, `.` and `-`: take it 7 bytes at
%% a time while every byte is one of those, then let `reg_name/2` walk the
%% rest (the port, any other reg-name byte, or what makes it invalid)
%% byte by byte, which stays the authority on the grammar. Folding with
%% 0x20 lowercases letters; a control byte that the fold would turn into
%% `-`, `.` or a digit is still refused by the `>= 0x2D` test on the
%% unfolded byte, and a byte >= 0x80 by its own high bit.
-spec reg_name_words(binary(), boolean()) -> boolean().
reg_name_words(<<X:56, Rest/binary>> = Bin, Any) ->
    L = X bor ?SWAR_BYTES(16#20),
    High = ?SWAR_BYTES(128),
    Plain =
        ?SWAR_AT_LEAST(X, 16#2D) band (High bxor (X band High)) band
            ((?SWAR_AT_LEAST(L, 16#2D) band (?SWAR_AT_LEAST(L, 16#2F) bxor High)) bor
                (?SWAR_AT_LEAST(L, 16#30) band (?SWAR_AT_LEAST(L, 16#3A) bxor High)) bor
                (?SWAR_AT_LEAST(L, 16#61) band (?SWAR_AT_LEAST(L, 16#7B) bxor High))),
    case Plain of
        High -> reg_name_words(Rest, true);
        _ -> reg_name(Bin, Any)
    end;
reg_name_words(Bin, Any) ->
    reg_name(Bin, Any).

-spec reg_name(binary(), boolean()) -> boolean().
reg_name(<<C, Rest/binary>>, _Any) when
    C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9
->
    reg_name(Rest, true);
reg_name(<<$%, H1, H2, Rest/binary>>, _Any) ->
    is_hex_digit(H1) andalso is_hex_digit(H2) andalso reg_name(Rest, true);
reg_name(<<$:, Port/binary>>, true) ->
    port_digits(Port);
reg_name(<<C, Rest/binary>>, _Any) ->
    is_host_mark(C) andalso reg_name(Rest, true);
reg_name(<<>>, Any) ->
    Any.

%% RFC 3986 §3.2.2: `"[" ( IPv6address / IPvFuture ) "]"`. The bracket
%% content is held to the bytes those two forms use (hex digits, `:`,
%% `.`, and IPvFuture's unreserved and sub-delims), not parsed as an
%% address: what matters here is that nothing outside the authority
%% grammar gets in.
-spec ip_literal(binary(), boolean()) -> boolean().
ip_literal(<<$], Rest/binary>>, true) ->
    case Rest of
        <<>> -> true;
        <<$:, Port/binary>> -> port_digits(Port);
        _ -> false
    end;
ip_literal(<<C, Rest/binary>>, _Any) when
    C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9; C =:= $:
->
    ip_literal(Rest, true);
ip_literal(<<C, Rest/binary>>, _Any) ->
    is_host_mark(C) andalso ip_literal(Rest, true);
ip_literal(<<>>, _Any) ->
    false.

%% `port = *DIGIT` (RFC 3986 §3.2.3); an empty port is allowed.
-spec port_digits(binary()) -> boolean().
port_digits(<<C, Rest/binary>>) when C >= $0, C =< $9 -> port_digits(Rest);
port_digits(<<>>) -> true;
port_digits(_) -> false.

%% The non-alphanumeric unreserved and sub-delims bytes (RFC 3986 §2.2,
%% §2.3), which a reg-name and an IPvFuture literal may hold.
-spec is_host_mark(byte()) -> boolean().
is_host_mark(C) when
    C =:= $-;
    C =:= $.;
    C =:= $_;
    C =:= $~;
    C =:= $!;
    C =:= $$;
    C =:= $&;
    C =:= $';
    C =:= $(;
    C =:= $);
    C =:= $*;
    C =:= $+;
    C =:= $,;
    C =:= $;;
    C =:= $=
->
    true;
is_host_mark(_) ->
    false.

-spec is_hex_digit(byte()) -> boolean().
is_hex_digit(C) when C >= $0, C =< $9; C >= $a, C =< $f; C >= $A, C =< $F -> true;
is_hex_digit(_) -> false.

%% RFC 3986 §6.2 normalization of an `http`/`https` authority, which RFC
%% 9113 §8.3.1 asks for before comparing `:authority` with `host`: the
%% host is case-insensitive (§6.2.2.1; an http authority carries no
%% userinfo and the port is digits, so the whole value is lowercased),
%% and the scheme's default port or an empty port is the same as no port
%% (§6.2.3). Percent-encoded reg-names are left as sent.
-spec normalize_authority(binary(), http | https) -> binary().
normalize_authority(Authority, Scheme) ->
    drop_default_port(roadrunner_bin:ascii_lowercase(Authority), default_port(Scheme)).

-spec default_port(http | https) -> binary().
default_port(http) -> ~":80";
default_port(https) -> ~":443".

-spec drop_default_port(binary(), binary()) -> binary().
drop_default_port(Authority, Port) ->
    HostSize = byte_size(Authority) - byte_size(Port),
    case Authority of
        <<Host:HostSize/binary, Port/binary>> -> Host;
        <<Host:(byte_size(Authority) - 1)/binary, ":">> -> Host;
        _ -> Authority
    end.

%% The `host` header value, `undefined` without one, or `multiple` when
%% it appears more than once: a second `host` could otherwise name a
%% different entity than the one checked and still reach the handler.
-spec find_host(headers()) -> binary() | undefined | multiple.
find_host([]) ->
    undefined;
find_host([{~"host", Value} | Rest]) ->
    case lists:keymember(~"host", 1, Rest) of
        true -> multiple;
        false -> Value
    end;
find_host([_ | Rest]) ->
    find_host(Rest).

%% Whether `Len` request body bytes agree with the request's declared
%% `content-length` (`request_content_length/1`): never past it, and exactly
%% it once the body has `Ended`. No header always agrees; a malformed one
%% never does (RFC 9113 §8.1.1, RFC 9114 §4.1.2).
-doc false.
-spec body_length_fits(none | {ok, non_neg_integer()} | error, non_neg_integer(), boolean()) ->
    boolean().
body_length_fits(none, _Len, _Ended) -> true;
body_length_fits({ok, Declared}, Len, false) -> Len =< Declared;
body_length_fits({ok, Declared}, Len, true) -> Len =:= Declared;
body_length_fits(error, _Len, _Ended) -> false.

%% Add a DATA payload to the request body held so far, starting from `[]`.
%% Small payloads in a row are gathered into one binary, so a body sent in
%% small frames takes about the memory of its bytes. That binary is the
%% tail of the list (`[Before | Gathered]`), which tells it from a payload
%% held as it came (`[Before, Payload]`): only the tail is appended to, so
%% a small payload after a large one never copies the large one.
-doc false.
-spec append_body(iolist(), binary()) -> iolist().
append_body(Body, Payload) when byte_size(Payload) >= ?GATHER_BELOW -> [Body, Payload];
append_body([Before | Gathered], Payload) when is_binary(Gathered) ->
    [Before | <<Gathered/binary, Payload/binary>>];
append_body(Body, Payload) ->
    [Body | Payload].

%% `append_body/2` for a payload that is a view of the read it came in, and
%% keeps all of it alive: one that is less than an eighth of it is gathered,
%% however long, which copies it. The read may hold little else of this body,
%% but DATA of other streams or frames that serve nothing, so a body kept as
%% views could hold many times its size. This way it holds at most about 8
%% times.
-doc false.
-spec hold_body(iolist(), binary()) -> iolist().
hold_body(Body, Payload) ->
    case binary:referenced_byte_size(Payload) > 8 * byte_size(Payload) of
        true -> gather_body(Body, Payload);
        false -> append_body(Body, Payload)
    end.

-spec gather_body(iolist(), binary()) -> iolist().
gather_body([Before | Gathered], Payload) when is_binary(Gathered) ->
    [Before | <<Gathered/binary, Payload/binary>>];
gather_body(Body, Payload) ->
    [Body | binary:copy(Payload)].

%% A body whose last `Size` bytes are copied out of what they came in, each
%% payload of them less than one in `Times` of it (`roadrunner_bin:own/2`).
%% Payloads gathered in one binary are out already.
-doc false.
-spec own_body(iolist(), integer(), pos_integer()) -> iolist().
own_body(Body, Size, _Times) when Size =< 0 ->
    Body;
own_body([Body, Payload], Size, Times) ->
    [own_body(Body, Size - byte_size(Payload), Times), roadrunner_bin:own(Payload, Times)];
own_body([Body | Gathered], Size, Times) ->
    [own_body(Body, Size - byte_size(Gathered), Times) | roadrunner_bin:own(Gathered, Times)].

%% The same for a payload of `Size` bytes that may be an iolist.
-doc false.
-spec append_body(iolist(), iodata(), non_neg_integer()) -> iolist().
append_body(Body, Payload, Size) when Size >= ?GATHER_BELOW -> [Body, Payload];
append_body(Body, Payload, _Size) -> append_body(Body, iolist_to_binary(Payload)).

%% What a request's `Expect` field value asks of the server (RFC 9110
%% §10.1.1): `continue` for `100-continue`, the only expectation HTTP
%% defines, `unsupported` when any member is something else (the server
%% then answers 417), and `none` for an empty list. Members are
%% comma-separated and compared case-insensitively.
-doc false.
-spec expectation(binary()) -> none | continue | unsupported.
expectation(~"100-continue") -> continue;
expectation(Value) -> expectation_members(Value, <<>>, none).

-spec expectation_members(binary(), binary(), none | continue | unsupported) ->
    none | continue | unsupported.
expectation_members(<<$,, Rest/binary>>, Member, Acc) ->
    case expectation_member(Member, Acc) of
        unsupported -> unsupported;
        Acc1 -> expectation_members(Rest, <<>>, Acc1)
    end;
expectation_members(<<C, Rest/binary>>, Member, Acc) ->
    expectation_members(Rest, <<Member/binary, C>>, Acc);
expectation_members(<<>>, Member, Acc) ->
    expectation_member(Member, Acc).

%% An empty member is allowed and ignored (RFC 9110 §5.6.1).
-spec expectation_member(binary(), none | continue) -> none | continue | unsupported.
expectation_member(Member, Acc) ->
    case roadrunner_bin:ascii_lowercase(roadrunner_bin:trim_ows(Member)) of
        <<>> -> Acc;
        ~"100-continue" -> continue;
        _ -> unsupported
    end.

%% The `content-length` of an HTTP/2 or HTTP/3 request, which the caller
%% compares with the bytes its DATA frames carried (RFC 9113 §8.1.1, RFC
%% 9114 §4.1.2): `none` without the header, `error` for a repeated or
%% non-integer one. Single-pass walk: find the first value and check
%% there isn't a second.
-doc false.
-spec request_content_length(headers()) -> none | {ok, non_neg_integer()} | error.
request_content_length(Headers) ->
    case find_content_length(Headers, undefined) of
        none ->
            none;
        multiple ->
            error;
        Value ->
            roadrunner_bin:digits_to_integer(Value)
    end.

-spec find_content_length(headers(), binary() | undefined) -> binary() | none | multiple.
find_content_length([], undefined) ->
    none;
find_content_length([], Value) ->
    Value;
find_content_length([{~"content-length", _} | _], Value) when Value =/= undefined ->
    multiple;
find_content_length([{~"content-length", Value} | Rest], undefined) ->
    find_content_length(Rest, Value);
find_content_length([_ | Rest], Value) ->
    find_content_length(Rest, Value).

%% The per-connection fields an HTTP/2 or HTTP/3 request is built with
%% (`build_request/7`): its peer, the connection queries, the scheme of
%% the connection, the listener, the request id, and when its header block
%% was decoded.
-doc false.
-spec request_context(
    roadrunner_event_handler:peer(),
    roadrunner_req:conn_info(),
    http | https,
    atom(),
    binary(),
    integer()
) -> request_context().
request_context(Peer, ConnInfo, Scheme, ListenerName, RequestId, HeadersAt) ->
    #request_context{
        peer = Peer,
        conn_info = ConnInfo,
        scheme = Scheme,
        listener_name = ListenerName,
        request_id = RequestId,
        headers_at = HeadersAt
    }.

%% The connection's scheme, the authoritative one for a request (its
%% `:scheme` pseudo-header is not trusted).
-doc false.
-spec request_context_scheme(request_context()) -> http | https.
request_context_scheme(#request_context{scheme = Scheme}) ->
    Scheme.

%% Build the request map for a validated HTTP/2 or HTTP/3 request. The
%% `:authority` pseudo-header is forwarded as a `host` header so handler
%% code that reads `Host` still works (RFC 9113 §8.3.1 and RFC 9114
%% §4.3.1 treat `:authority` like `Host`); a client-sent `host`, already
%% checked equal by `check_request_authority/2`, is dropped first so a
%% single canonical entry survives instead of a duplicate. Split `cookie`
%% fields are joined (`join_cookies/1`). The connection
%% context is read in one match.
-doc false.
-spec build_request(
    version(),
    binary(),
    binary(),
    binary() | undefined,
    headers(),
    iodata(),
    request_context()
) -> roadrunner_req:request().
build_request(Version, Method, Path, Authority, Regular0, Body, RequestContext) ->
    Regular = join_cookies(Regular0),
    HeadersWithHost =
        case Authority of
            undefined -> Regular;
            _ -> [{~"host", Authority} | without_host(Regular)]
        end,
    #request_context{
        peer = Peer,
        conn_info = ConnInfo,
        scheme = Scheme,
        request_id = RequestId,
        listener_name = ListenerName,
        headers_at = HeadersAt
    } = RequestContext,
    #{
        method => Method,
        target => Path,
        path => roadrunner_req:target_path(Path),
        version => Version,
        headers => HeadersWithHost,
        body => Body,
        bindings => #{},
        peer => Peer,
        conn_info => ConnInfo,
        scheme => Scheme,
        request_id => RequestId,
        listener_name => ListenerName,
        headers_at => HeadersAt
    }.

%% A client may send its cookies as several `cookie` fields, which
%% compress better, and the server must join them with `"; "` before the
%% request reaches the application (RFC 9113 §8.2.3, RFC 9114 §4.2.1). The
%% joined field takes the first one's place.
-spec join_cookies(headers()) -> headers().
join_cookies(Headers) ->
    case lists:keymember(~"cookie", 1, Headers) of
        false ->
            Headers;
        true ->
            case [Value || {~"cookie", Value} <- Headers] of
                [_] -> Headers;
                Values -> join_at_first(Headers, iolist_to_binary(lists:join(~"; ", Values)))
            end
    end.

-spec join_at_first(headers(), binary()) -> headers().
join_at_first([{~"cookie", _} | Rest], Joined) ->
    [{~"cookie", Joined} | [Field || {Name, _} = Field <- Rest, Name =/= ~"cookie"]];
join_at_first([Field | Rest], Joined) ->
    [Field | join_at_first(Rest, Joined)].
