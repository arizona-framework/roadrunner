-module(roadrunner_multipart).
-moduledoc """
Parser for `multipart/form-data` request bodies (RFC 7578).

Two ways to read one:

- `parse/2` splits a buffered body into a list of `t:part/0` maps, each
  with its own `headers` and `body`. The whole body is in memory first.
- `read_part/1,2` and `read_part_body/1,2` stream it: one part's headers,
  then its body in bounded pieces, reading the request body only as far
  as needed. Use them for uploads too large to hold in memory, with the
  listener's `body_buffering => manual`.

And three helpers:

- `boundary/1` pulls the `boundary=…` parameter out of a `Content-Type`
  header value, handling unquoted, quoted, and parameter-mixed forms.
- `disposition/1` splits a part's `Content-Disposition` value into its
  type and parameters (`name`, `filename`).
- `params/1` parses the `key=value` parameters of any structured header
  value into a lowercase-keyed map.

Buffered:

```erlang
handle(Req) ->
    {ok, Body, Req2} = roadrunner_req:read_body(Req),
    {ok, Boundary} = roadrunner_multipart:boundary(
        roadrunner_req:header(~"content-type", Req2)
    ),
    {ok, Parts} = roadrunner_multipart:parse(iolist_to_binary(Body), Boundary),
    %% Parts is a list of #{headers := [...], body := <<...>>}.
    ...
```

Streamed, writing each uploaded file to disk as it arrives. The upload
directory comes from the route's state, as in
`{~"/upload", upload_handler, #{dir => UploadDir}}`, and each file gets a
name of our own (never build a path from the client's `name` or
`filename`):

```erlang
handle(Req) ->
    {{send, [], fun save_parts/1}, Req}.

save_parts(Req0) ->
    #{dir := Dir} = roadrunner_req:state(Req0),
    case roadrunner_multipart:read_part(Req0) of
        {ok, Headers, Req1} ->
            {_, Disposition} = lists:keyfind(~"content-disposition", 1, Headers),
            case roadrunner_multipart:disposition(Disposition) of
                {~"form-data", #{~"filename" := _}} ->
                    Name = integer_to_list(erlang:unique_integer([positive])),
                    {ok, Fd} = file:open(filename:join(Dir, Name), [write, raw, binary]),
                    Req2 = save_body(Fd, Req1),
                    ok = file:close(Fd),
                    save_parts(Req2);
                _Field ->
                    %% Not a file: the next read_part/1 skips its body.
                    save_parts(Req1)
            end;
        {done, Req1} ->
            ok = roadrunner_send:reply(204, [], <<>>, Req1),
            Req1
    end.

save_body(Fd, Req0) ->
    case roadrunner_multipart:read_part_body(Req0, #{length => 1048576}) of
        {ok, Data, Req} -> ok = file:write(Fd, Data), Req;
        {more, Data, Req} -> ok = file:write(Fd, Data), save_body(Fd, Req)
    end.
```

## What gets parsed

- The preamble (bytes before the first boundary) is discarded per
  RFC 7578 §4.1.
- Each part's headers are returned as a list of `{Name, Value}`
  binaries, with the name lowercased (matching the convention in
  `roadrunner_req:headers/1`). Values are LWS-trimmed.
- Each part's body is the bytes between `\r\n\r\n` (end-of-headers)
  and the next `\r\n--<boundary>` (start of next boundary or
  terminator).
- The terminating boundary is `--<boundary>--`. Anything after it
  (the epilogue) is ignored.

## What does NOT get parsed

- Per-part transfer encodings (`Content-Transfer-Encoding`) — bodies
  are returned as-is. Modern browsers send raw bytes for
  `multipart/form-data`, so this is rarely needed.

## Limits

A body of many tiny parts, or a part with many headers, costs far more
memory parsed than it took on the wire. Both readers cap them:

- `max_parts`, 1000 by default: the most parts a body may have. Past
  it, `{error, too_many_parts}`. A form with more fields or files than
  that is rare; raise it for one that has them
- `max_header_count`, 100 by default (the listener's default for a
  request): the most headers one part may have. Past it,
  `{error, too_many_headers}`. A browser sends one or two

`parse/3` takes them in its options, and `read_part/2` in its options
next to `length`. `roadrunner_req:read_form/1` parses with the defaults.
""".

-on_load(init_patterns/0).

-define(EQ_CP_KEY, {?MODULE, eq_cp}).
-define(SEMI_CP_KEY, {?MODULE, semi_cp}).
-define(QUOTE_CP_KEY, {?MODULE, quote_cp}).
-define(CRLF_CP_KEY, {?MODULE, crlf_cp}).
-define(DBL_CRLF_CP_KEY, {?MODULE, dbl_crlf_cp}).
-define(COLON_CP_KEY, {?MODULE, colon_cp}).

-export([parse/2, parse/3, boundary/1, params/1, disposition/1]).
-export([read_part/1, read_part/2, read_part_body/1, read_part_body/2]).
-export_type([part/0, part_headers/0, parse_opts/0, read_part_opts/0]).

%% The longest header block `read_part/1` takes, and the most bytes
%% `read_part_body/1` returns at once, as Cowboy's defaults.
-define(DEFAULT_HEADERS_LENGTH, 64000).
-define(DEFAULT_BODY_LENGTH, 8000000).
%% The most parts a body may have, and headers a part may have.
-define(DEFAULT_MAX_PARTS, 1000).
-define(DEFAULT_MAX_HEADER_COUNT, 100).

%% The streaming reader's state, kept on the request between calls. `buf`
%% holds what was read from the request body and not handed out yet;
%% `stage` is what the bytes at its start are; `eof` is set once the
%% request body is read to its end; `parts` counts the parts handed out.
-record(reader, {
    delim :: binary(),
    delim_cp :: binary:cp(),
    buf :: binary(),
    stage :: start | preamble | seek | delimited | padded | closing | headers | body | done,
    eof :: boolean(),
    parts = 0 :: non_neg_integer()
}).

-doc """
Options for `parse/3`:

- `max_parts`: the most parts the body may have, 1000 by default
- `max_header_count`: the most headers one part may have, 100 by default
""".
-type parse_opts() :: #{
    max_parts => pos_integer(),
    max_header_count => pos_integer()
}.

-doc """
Options for `read_part/2`: `length`, the longest header block a part may
have and how much each read of the request body asks for, 64000 bytes by
default, and the limits of `t:parse_opts/0`.
""".
-type read_part_opts() :: #{
    length => pos_integer(),
    max_parts => pos_integer(),
    max_header_count => pos_integer()
}.

-doc """
One section of a parsed `multipart/form-data` body. `headers` is
the part's headers (names lowercased, values OWS-trimmed) as a list
of `{Name, Value}` binaries; `body` is the raw bytes between
end-of-headers and the next boundary.
""".
-type part() :: #{
    headers := part_headers(),
    body := binary()
}.

-doc """
A part's headers: `{Name, Value}` binaries, the name lowercased and the
value OWS-trimmed.
""".
-type part_headers() :: [{binary(), binary()}].

-doc """
Extract the `boundary=…` parameter from a `Content-Type` header value.
Handles unquoted (`boundary=abc`), quoted (`boundary="a b c"`), and
mixed-with-other-parameters forms.

Returns `{error, no_boundary}` when the parameter isn't present.
""".
-spec boundary(binary()) -> {ok, binary()} | {error, no_boundary}.
boundary(ContentType) when is_binary(ContentType) ->
    case params(ContentType) of
        #{~"boundary" := Boundary} -> {ok, Boundary};
        #{} -> {error, no_boundary}
    end.

-doc """
Split a part's `Content-Disposition` header value into its type,
lowercased, and its parameters, as `params/1` returns them.

```erlang
{~"form-data", #{~"name" := ~"avatar", ~"filename" := ~"me.png"}} =
    roadrunner_multipart:disposition(~"form-data; name=\"avatar\"; filename=\"me.png\"").
```
""".
-spec disposition(binary()) -> {binary(), #{binary() => binary()}}.
disposition(Value) when is_binary(Value) ->
    case binary:split(Value, persistent_term:get(?SEMI_CP_KEY)) of
        [Type] -> {disposition_type(Type), #{}};
        [Type, Params] -> {disposition_type(Type), parse_params(Params)}
    end.

-spec disposition_type(binary()) -> binary().
disposition_type(Type) ->
    roadrunner_bin:ascii_lowercase(roadrunner_bin:trim_ows(Type)).

-doc """
Parse the parameters of a structured header value (e.g. `Content-Type`,
`Content-Disposition`) into a map. The "type" prefix before the first
`;` is discarded — only the `key=value` pairs after it are returned.

Param names are lowercased per RFC 9110 §8.3.1 (media-type parameter
names are case-insensitive); values are returned as-is, with
surrounding quotes stripped. A `;` inside a quoted value, as in
`filename="a;b.txt"`, is part of the value, and so is an escaped quote:
`filename="a\"b.txt"` is `a"b.txt`. Any other backslash stays as it is, as
browsers write one in a file name without escaping it.

Examples:
- `~"text/html; charset=utf-8"` → `#{~"charset" => ~"utf-8"}`
- `~"form-data; name=\"a\"; filename=\"f.txt\""` →
  `#{~"name" => ~"a", ~"filename" => ~"f.txt"}`
- `~"text/html"` → `#{}`

Malformed pairs (no `=`) are silently skipped.
""".
-spec params(binary()) -> #{binary() => binary()}.
params(Value) when is_binary(Value) ->
    case binary:split(Value, persistent_term:get(?SEMI_CP_KEY)) of
        [_Type] -> #{};
        [_Type, Params] -> parse_params(Params)
    end.

%% The `key=value` pairs after a header value's type.
-spec parse_params(binary()) -> #{binary() => binary()}.
parse_params(Params) ->
    parse_pairs(
        Params,
        persistent_term:get(?SEMI_CP_KEY),
        persistent_term:get(?EQ_CP_KEY),
        persistent_term:get(?QUOTE_CP_KEY),
        #{}
    ).

%% One pair up to the next `;`, then the ones after it. Each byte is
%% scanned a fixed number of times, however many `;` a quoted value holds
%% and whether it is closed or not.
-spec parse_pairs(binary(), binary:cp(), binary:cp(), binary:cp(), #{binary() => binary()}) ->
    #{binary() => binary()}.
parse_pairs(Params, SemiCp, EqCp, QuoteCp, Acc) ->
    case binary:split(Params, SemiCp) of
        [Pair] ->
            parse_pair(Pair, <<>>, Params, SemiCp, EqCp, QuoteCp, Acc);
        [Pair, Rest] ->
            parse_pair(Pair, Rest, Params, SemiCp, EqCp, QuoteCp, Acc)
    end.

%% `Params` starts with `Pair`, and `Rest` is what follows the `;` after it.
-spec parse_pair(
    binary(),
    binary(),
    binary(),
    binary:cp(),
    binary:cp(),
    binary:cp(),
    #{binary() => binary()}
) -> #{binary() => binary()}.
parse_pair(Pair, Rest, Params, SemiCp, EqCp, QuoteCp, Acc) ->
    case binary:split(roadrunner_bin:trim_ows(Pair), EqCp) of
        [Key, <<$", _/binary>>] ->
            %% The value may go on past the `;`: up to its closing quote, or
            %% to the end when it has none.
            [_, <<$", Open/binary>>] = binary:split(Params, EqCp),
            {Val, After} = quoted(Open, QuoteCp, 0),
            next_pair(
                after_semicolon(After, SemiCp), SemiCp, EqCp, QuoteCp, add_pair(Key, Val, Acc)
            );
        [Key, Val] ->
            next_pair(Rest, SemiCp, EqCp, QuoteCp, add_pair(Key, Val, Acc));
        _ ->
            next_pair(Rest, SemiCp, EqCp, QuoteCp, Acc)
    end.

%% A quoted value, whose opening quote is gone already, and what follows its
%% closing quote. `From` is where to look for the next quote.
-spec quoted(binary(), binary:cp(), non_neg_integer()) -> {binary(), binary()}.
quoted(Open, QuoteCp, From) ->
    case binary:match(Open, QuoteCp, [{scope, {From, byte_size(Open) - From}}]) of
        nomatch ->
            {unescape(Open, From), <<>>};
        {End, _} ->
            <<Val:End/binary, $", After/binary>> = Open,
            case is_escaped(Val) andalso goes_on(After) of
                true -> quoted(Open, QuoteCp, End + 1);
                false -> {unescape(Val, From), After}
            end
    end.

%% Whether the quote behind `Val` is escaped: an even number of backslashes
%% escapes only itself.
-spec is_escaped(binary()) -> boolean().
is_escaped(Val) ->
    is_escaped(Val, byte_size(Val) - 1, false).

-spec is_escaped(binary(), integer(), boolean()) -> boolean().
is_escaped(Val, At, Odd) when At >= 0 ->
    case binary:at(Val, At) of
        $\\ -> is_escaped(Val, At - 1, not Odd);
        _ -> Odd
    end;
is_escaped(_Val, _At, Odd) ->
    Odd.

%% Whether a value goes on after a `\"`. Browsers write a backslash in a file
%% name as it is, so one that ends in it has a `\"` too: its closing quote,
%% with the next parameter or nothing behind it.
-spec goes_on(binary()) -> boolean().
goes_on(<<C, Rest/binary>>) when C =:= $\s; C =:= $\t -> goes_on(Rest);
goes_on(<<$;, _/binary>>) -> false;
goes_on(<<>>) -> false;
goes_on(_) -> true.

%% No quote was passed over when the search never moved on.
-spec unescape(binary(), non_neg_integer()) -> binary().
unescape(Val, 0) -> Val;
unescape(Val, _From) -> binary:replace(Val, ~"\\\"", ~"\"", [global]).

-spec next_pair(binary(), binary:cp(), binary:cp(), binary:cp(), #{binary() => binary()}) ->
    #{binary() => binary()}.
next_pair(<<>>, _SemiCp, _EqCp, _QuoteCp, Acc) -> Acc;
next_pair(Params, SemiCp, EqCp, QuoteCp, Acc) -> parse_pairs(Params, SemiCp, EqCp, QuoteCp, Acc).

%% What follows the next `;`: the bytes between a closing quote and it
%% belong to no pair.
-spec after_semicolon(binary(), binary:cp()) -> binary().
after_semicolon(Bytes, SemiCp) ->
    case binary:split(Bytes, SemiCp) of
        [_, Rest] -> Rest;
        [_] -> <<>>
    end.

%% The trim comes after the unquote, so whitespace inside quotes is kept
%% and trailing whitespace on a bare value goes.
-spec add_pair(binary(), binary(), #{binary() => binary()}) -> #{binary() => binary()}.
add_pair(Key, Val, Acc) ->
    Acc#{roadrunner_bin:ascii_lowercase(Key) => roadrunner_bin:trim_ows(Val)}.

-doc """
Split `Body` into a list of multipart parts using `Boundary` as the
delimiter. The same as `parse/3` with the default options.
""".
-spec parse(binary(), binary()) -> {ok, [part()]} | {error, term()}.
parse(Body, Boundary) ->
    parse(Body, Boundary, #{}).

-doc """
Split `Body` into a list of multipart parts using `Boundary` as the
delimiter. The boundary must NOT include the leading `--` — that is
the multipart wire prefix and is added internally.

`Opts` sets the limits of `t:parse_opts/0`.

Returns `{error, no_initial_boundary}` if the body doesn't start
with (or contain) the opening boundary, `{error, bad_header}` on
a malformed part header, `{error, too_many_parts}` or
`{error, too_many_headers}` past a limit, or other `{error, _}` shapes
when the multipart structure is otherwise broken.
""".
-spec parse(binary(), binary(), parse_opts()) -> {ok, [part()]} | {error, term()}.
parse(Body, Boundary, Opts) when is_binary(Body), is_binary(Boundary), is_map(Opts) ->
    Sep = <<"--", Boundary/binary>>,
    case first_boundary(Body, Sep) of
        {ok, Rest} ->
            %% Fetch the compiled patterns ONCE on the success branch
            %% and thread them through `parse_parts/7` → `parse_one_part/6`
            %% → header-line parsing. Avoids three
            %% `persistent_term:get/1` calls per part on a multi-part
            %% body, and avoids fetching them at all when the body
            %% lacks the opening boundary. `BodyEnd` is dynamic (depends
            %% on the multipart boundary string) so it can't live in
            %% persistent_term, but compiling it once here amortizes
            %% across every part's `extract_body/3` split.
            DblCrlfCp = persistent_term:get(?DBL_CRLF_CP_KEY),
            CrlfCp = persistent_term:get(?CRLF_CP_KEY),
            ColonCp = persistent_term:get(?COLON_CP_KEY),
            BodyEndCp = binary:compile_pattern(<<"\r\n", Sep/binary>>),
            case
                parse_parts(
                    Rest,
                    maps:get(max_parts, Opts, ?DEFAULT_MAX_PARTS),
                    maps:get(max_header_count, Opts, ?DEFAULT_MAX_HEADER_COUNT),
                    BodyEndCp,
                    DblCrlfCp,
                    CrlfCp,
                    ColonCp
                )
            of
                Parts when is_list(Parts) -> {ok, Parts};
                {error, _} = Error -> Error
            end;
        error ->
            {error, no_initial_boundary}
    end.

%% The bytes after the first boundary: one that opens the body, or else
%% the first that starts a line (RFC 2046 §5.1.1), as `read_part/1,2`
%% finds it.
-spec first_boundary(binary(), binary()) -> {ok, binary()} | error.
first_boundary(Body, Sep) ->
    SepLen = byte_size(Sep),
    case Body of
        <<Sep:SepLen/binary, Rest/binary>> ->
            {ok, Rest};
        _ ->
            case binary:split(Body, <<"\r\n", Sep/binary>>) of
                [_Preamble, Rest] -> {ok, Rest};
                [_] -> error
            end
    end.

%% After a boundary marker, what follows is either (RFC 2046 §5.1.1):
%% - "--", then transport padding (spaces and tabs), then a line break or
%%   the end of the body → the close, the end of multipart; what follows
%%   the line break (the epilogue) is ignored.
%% - transport padding, then "\r\n" + part bytes → another part to
%%   parse, while `PartsLeft` allows.
%% The line break with no padding, the common case, matches in the clause
%% head, so the part bytes are no new sub-binary; only padding goes through
%% `skip_padding/1`. The parts come back as a bare list, so no `{ok, _}` is
%% built per part.
-spec parse_parts(
    binary(),
    non_neg_integer(),
    pos_integer(),
    binary:cp(),
    binary:cp(),
    binary:cp(),
    binary:cp()
) ->
    [part()] | {error, term()}.
parse_parts(<<"--", Rest/binary>>, _PartsLeft, _MaxHeaders, _, _, _, _) ->
    case skip_padding(Rest) of
        <<>> -> [];
        <<"\r\n", _Epilogue/binary>> -> [];
        _ -> {error, malformed}
    end;
parse_parts(<<"\r\n", _/binary>>, 0, _MaxHeaders, _, _, _, _) ->
    {error, too_many_parts};
parse_parts(
    <<"\r\n", PartAndRest/binary>>, PartsLeft, MaxHeaders, BodyEndCp, DblCrlfCp, CrlfCp, ColonCp
) ->
    parse_part(PartAndRest, PartsLeft, MaxHeaders, BodyEndCp, DblCrlfCp, CrlfCp, ColonCp);
parse_parts(<<C, Rest/binary>>, PartsLeft, MaxHeaders, BodyEndCp, DblCrlfCp, CrlfCp, ColonCp) when
    C =:= $\s; C =:= $\t
->
    parse_next(skip_padding(Rest), PartsLeft, MaxHeaders, BodyEndCp, DblCrlfCp, CrlfCp, ColonCp);
parse_parts(_, _, _, _, _, _, _) ->
    {error, malformed}.

%% Transport padding: the spaces and tabs a boundary may carry.
-spec skip_padding(binary()) -> binary().
skip_padding(<<C, Rest/binary>>) when C =:= $\s; C =:= $\t -> skip_padding(Rest);
skip_padding(Bytes) -> Bytes.

%% A part after a boundary and its padding.
-spec parse_next(
    binary(),
    non_neg_integer(),
    pos_integer(),
    binary:cp(),
    binary:cp(),
    binary:cp(),
    binary:cp()
) ->
    [part()] | {error, term()}.
parse_next(<<"\r\n", _/binary>>, 0, _MaxHeaders, _, _, _, _) ->
    {error, too_many_parts};
parse_next(
    <<"\r\n", PartAndRest/binary>>, PartsLeft, MaxHeaders, BodyEndCp, DblCrlfCp, CrlfCp, ColonCp
) ->
    parse_part(PartAndRest, PartsLeft, MaxHeaders, BodyEndCp, DblCrlfCp, CrlfCp, ColonCp);
parse_next(_, _, _, _, _, _, _) ->
    {error, malformed}.

%% One part, after its boundary's line break, then the parts after it.
-spec parse_part(
    binary(),
    pos_integer(),
    pos_integer(),
    binary:cp(),
    binary:cp(),
    binary:cp(),
    binary:cp()
) ->
    [part()] | {error, term()}.
parse_part(PartAndRest, PartsLeft, MaxHeaders, BodyEndCp, DblCrlfCp, CrlfCp, ColonCp) ->
    case parse_one_part(PartAndRest, MaxHeaders, BodyEndCp, DblCrlfCp, CrlfCp, ColonCp) of
        {ok, Part, Rest} ->
            case
                parse_parts(
                    Rest, PartsLeft - 1, MaxHeaders, BodyEndCp, DblCrlfCp, CrlfCp, ColonCp
                )
            of
                More when is_list(More) -> [Part | More];
                {error, _} = Error -> Error
            end;
        {error, _} = Error ->
            Error
    end.

-spec parse_one_part(
    binary(), pos_integer(), binary:cp(), binary:cp(), binary:cp(), binary:cp()
) ->
    {ok, part(), binary()} | {error, term()}.
%% Empty header block — the part starts with the empty-line terminator
%% immediately. RFC 5322 §2.2.3 (referenced by RFC 7578) allows this:
%% headers are followed by a blank line, and the header list itself
%% may be empty. Without this clause we'd reject a perfectly valid
%% file-upload that omits Content-Disposition / Content-Type.
parse_one_part(<<"\r\n", BodyAndRest/binary>>, _MaxHeaders, BodyEndCp, _, _, _) ->
    extract_body(BodyAndRest, [], BodyEndCp);
parse_one_part(Bytes, MaxHeaders, BodyEndCp, DblCrlfCp, CrlfCp, ColonCp) ->
    maybe
        [HeaderBlock, BodyAndRest] ?= binary:split(Bytes, DblCrlfCp),
        {ok, Headers} ?= header_block(HeaderBlock, MaxHeaders, CrlfCp, ColonCp),
        extract_body(BodyAndRest, Headers, BodyEndCp)
    else
        [_] -> {error, no_header_terminator};
        Other -> Other
    end.

-spec extract_body(binary(), [{binary(), binary()}], binary:cp()) ->
    {ok, part(), binary()} | {error, no_part_terminator}.
extract_body(BodyAndRest, Headers, BodyEndCp) ->
    case binary:split(BodyAndRest, BodyEndCp) of
        [Body, Rest] -> {ok, #{headers => Headers, body => Body}, Rest};
        _ -> {error, no_part_terminator}
    end.

%% A part's header block (without its closing blank line), one line at a
%% time: no list of all its lines is built first, and a block with more
%% than `MaxHeaders` lines stops at the first one past it.
-spec header_block(binary(), pos_integer(), binary:cp(), binary:cp()) ->
    {ok, part_headers()} | {error, bad_header | too_many_headers}.
header_block(<<>>, _MaxHeaders, _CrlfCp, _ColonCp) ->
    {ok, []};
header_block(Block, MaxHeaders, CrlfCp, ColonCp) ->
    case header_lines(Block, MaxHeaders, CrlfCp, ColonCp) of
        Headers when is_list(Headers) -> {ok, Headers};
        {error, _} = Error -> Error
    end.

-spec header_lines(binary(), non_neg_integer(), binary:cp(), binary:cp()) ->
    part_headers() | {error, bad_header | too_many_headers}.
header_lines(_Block, 0, _CrlfCp, _ColonCp) ->
    {error, too_many_headers};
header_lines(Block, Left, CrlfCp, ColonCp) ->
    case binary:split(Block, CrlfCp) of
        [Line] -> header_line(Line, ColonCp, []);
        [Line, Rest] -> header_line(Line, ColonCp, header_lines(Rest, Left - 1, CrlfCp, ColonCp))
    end.

-spec header_line(binary(), binary:cp(), part_headers() | {error, term()}) ->
    part_headers() | {error, bad_header | too_many_headers}.
header_line(_Line, _ColonCp, {error, _} = Error) ->
    Error;
header_line(Line, ColonCp, More) ->
    case binary:split(Line, ColonCp) of
        [Name, Value] ->
            [{roadrunner_bin:ascii_lowercase(Name), roadrunner_bin:trim_ows(Value)} | More];
        [_] ->
            {error, bad_header}
    end.

-doc """
Read the next part's headers from a multipart request, streaming the
request body. The same as `read_part/2` with the default options.
""".
-spec read_part(roadrunner_req:request()) ->
    {ok, part_headers(), roadrunner_req:request()}
    | {done, roadrunner_req:request()}
    | {error, term()}.
read_part(Req) ->
    read_part(Req, #{}).

-doc """
Read the next part's headers from a multipart request, streaming the
request body.

Returns `{ok, Headers, Req2}` for the next part, then read its body with
`read_part_body/1,2`; or `{done, Req2}` after the last part. A part whose
body was not read, or not to its end, is skipped. Pass the request each
call returns to the next one: it carries the reader's state, including
body bytes it read ahead, so once you start reading parts, read the rest
of the body with these functions and not `roadrunner_req:read_body/1,2`.

The boundary comes from the request's `Content-Type`. `Opts` may set
`length`, the longest header block a part may have, 64000 bytes by
default. It is also how much each read of the request body asks for: a
read waits until that many bytes arrive or the body ends, as
`roadrunner_req:read_body/2` does. `Opts` may also set the limits of
`t:parse_opts/0`: `max_parts` counts the parts this request's reader has
returned so far, so pass the same value on every call.

Returns `{error, Reason}` when the body is not a well-formed multipart
body or can't be read:

- `not_multipart` or `no_boundary`: the `Content-Type` is not a
  `multipart/*` type with a `boundary` parameter of 1 to 70 characters
- `no_initial_boundary`: the body ended before its first boundary
- `no_header_terminator`: the body ended in a part's headers
- `no_part_terminator`: the body ended in a part or right after a
  boundary, before the closing boundary
- `headers_too_large`: a part's header block is over `length`
- `too_many_parts`: the body has more than `max_parts` parts
- `too_many_headers`: a part has more than `max_header_count` headers
- `bad_header`: a part's header line has no `:`
- `malformed`: a boundary is followed by something other than a line
  break or the closing `--`
- an error from `roadrunner_req:read_body/2`, such as `request_timeout`
""".
-spec read_part(roadrunner_req:request(), read_part_opts()) ->
    {ok, part_headers(), roadrunner_req:request()}
    | {done, roadrunner_req:request()}
    | {error, term()}.
read_part(Req0, Opts) ->
    maybe
        {ok, Reader0} ?= reader(Req0),
        {ok, Block, #{multipart := #reader{parts = Parts} = Reader} = Req} ?=
            next_part(Reader0, Req0, maps:get(length, Opts, ?DEFAULT_HEADERS_LENGTH), 0),
        ok ?= part_allowed(Parts, maps:get(max_parts, Opts, ?DEFAULT_MAX_PARTS)),
        {ok, Headers} ?=
            header_block(
                Block,
                maps:get(max_header_count, Opts, ?DEFAULT_MAX_HEADER_COUNT),
                persistent_term:get(?CRLF_CP_KEY),
                persistent_term:get(?COLON_CP_KEY)
            ),
        {ok, Headers, Req#{multipart := Reader#reader{parts = Parts + 1}}}
    end.

-spec part_allowed(non_neg_integer(), pos_integer()) -> ok | {error, too_many_parts}.
part_allowed(Parts, MaxParts) when Parts < MaxParts -> ok;
part_allowed(_Parts, _MaxParts) -> {error, too_many_parts}.

-doc """
Read the body of the part `read_part/1,2` just returned. The same as
`read_part_body/2` with the default options.
""".
-spec read_part_body(roadrunner_req:request()) ->
    {ok, binary(), roadrunner_req:request()}
    | {more, binary(), roadrunner_req:request()}
    | {error, term()}.
read_part_body(Req) ->
    read_part_body(Req, #{}).

-doc """
Read the body of the part `read_part/1,2` just returned, in pieces of at
most `length` bytes (`Opts`, 8000000 by default). Calling it on a request
that is not inside a part (before `read_part/1,2`, after the part's last
piece, or after `{done, _}`) raises `function_clause`.

Returns `{more, Data, Req2}` while the part goes on, so call it again
with `Req2`, and `{ok, Data, Req2}` with its last bytes. A call waits
until it has `length` bytes or the part's end (each read of the request
body asks for `length` bytes, as `roadrunner_req:read_body/2` does), so
`length` bounds both what one call returns and what the reader holds in
memory.

Returns `{error, no_part_terminator}` when the request body ends inside
the part, or an error from `roadrunner_req:read_body/2`.
""".
-spec read_part_body(roadrunner_req:request(), #{length => pos_integer()}) ->
    {ok, binary(), roadrunner_req:request()}
    | {more, binary(), roadrunner_req:request()}
    | {error, term()}.
read_part_body(#{multipart := #reader{stage = body} = Reader} = Req, Opts) ->
    part_body(Reader, Req, maps:get(length, Opts, ?DEFAULT_BODY_LENGTH), 0).

%% The request's reader, or a new one from its `Content-Type`. It starts
%% by looking for the `--Boundary` that opens the body without a line
%% break before it (RFC 2046 §5.1.1), so the body is never copied behind
%% one.
-spec reader(roadrunner_req:request()) -> {ok, #reader{}} | {error, not_multipart | no_boundary}.
reader(#{multipart := #reader{} = Reader}) ->
    {ok, Reader};
reader(Req) ->
    ContentType = roadrunner_req:header_normalized(~"content-type", Req),
    maybe
        ok ?= multipart_type(ContentType),
        {ok, Boundary} ?= boundary(ContentType),
        ok ?= boundary_length(Boundary),
        Delim = <<"\r\n--", Boundary/binary>>,
        {ok, #reader{
            delim = Delim,
            delim_cp = binary:compile_pattern(Delim),
            buf = <<>>,
            stage = start,
            eof = false
        }}
    end.

%% RFC 2046 §5.1.1: a boundary is 1 to 70 characters. An empty one would
%% make every line that starts with `--` a delimiter.
-spec boundary_length(binary()) -> ok | {error, no_boundary}.
boundary_length(Boundary) when byte_size(Boundary) >= 1, byte_size(Boundary) =< 70 -> ok;
boundary_length(_Boundary) -> {error, no_boundary}.

-spec multipart_type(binary() | undefined) -> ok | {error, not_multipart}.
multipart_type(<<M, U, L, T, I, P, A, R, T2, $/, _/binary>>) when
    M bor 16#20 =:= $m,
    U bor 16#20 =:= $u,
    L bor 16#20 =:= $l,
    T bor 16#20 =:= $t,
    I bor 16#20 =:= $i,
    P bor 16#20 =:= $p,
    A bor 16#20 =:= $a,
    R bor 16#20 =:= $r,
    T2 bor 16#20 =:= $t
->
    ok;
multipart_type(_ContentType) ->
    {error, not_multipart}.

%% Walk the buffer to the next part's header block, returned unparsed
%% (empty for a part without headers). `Scanned` is how far the
%% buffer was already searched for what the stage looks for, so a refill
%% searches only the new bytes (and the few before them a match could
%% start in).
-spec next_part(#reader{}, roadrunner_req:request(), pos_integer(), non_neg_integer()) ->
    {ok, binary(), roadrunner_req:request()}
    | {done, roadrunner_req:request()}
    | {error, term()}.
next_part(#reader{stage = done} = Reader, Req, _Length, _Scanned) ->
    {done, Req#{multipart => Reader}};
next_part(#reader{stage = body} = Reader, Req, Length, _Scanned) ->
    %% The part's body was left unread: skip it.
    next_part(Reader#reader{stage = seek}, Req, Length, 0);
next_part(
    #reader{stage = start, buf = Buf, delim = <<"\r\n", Dash/binary>>} = Reader, Req, Length, _
) ->
    %% The first boundary may open the body with no line break before it
    %% (RFC 2046 §5.1.1); past that, the preamble ends at a whole delimiter.
    DashLen = byte_size(Dash),
    case Buf of
        <<Dash:DashLen/binary, Rest/binary>> ->
            next_part(Reader#reader{stage = delimited, buf = Rest}, Req, Length, 0);
        _ when byte_size(Buf) < DashLen, not Reader#reader.eof ->
            refill_part(Reader, Req, Length, 0, no_initial_boundary);
        _ ->
            next_part(Reader#reader{stage = preamble}, Req, Length, 0)
    end;
next_part(#reader{stage = Stage, buf = Buf, delim = Delim} = Reader, Req, Length, Scanned) when
    Stage =:= preamble; Stage =:= seek
->
    case
        binary:match(Buf, Reader#reader.delim_cp, [{scope, {Scanned, byte_size(Buf) - Scanned}}])
    of
        {Pos, Len} ->
            <<_:(Pos + Len)/binary, Rest/binary>> = Buf,
            next_part(Reader#reader{stage = delimited, buf = Rest}, Req, Length, 0);
        nomatch ->
            %% Only the bytes a delimiter could still start in are kept.
            Keep = min(byte_size(Buf), byte_size(Delim) - 1),
            Skip = byte_size(Buf) - Keep,
            <<_:Skip/binary, Tail/binary>> = Buf,
            refill_part(Reader#reader{buf = Tail}, Req, Length, 0, unterminated(Stage))
    end;
next_part(#reader{stage = delimited, buf = Buf} = Reader, Req, Length, _Scanned) ->
    %% RFC 2046 §5.1.1: a boundary is the close when "--" follows it
    %% straight away; otherwise transport padding and a line break do.
    case Buf of
        <<"\r\n", Rest/binary>> ->
            next_part(Reader#reader{stage = headers, buf = Rest}, Req, Length, 0);
        <<"--", Rest/binary>> ->
            next_part(Reader#reader{stage = closing, buf = Rest}, Req, Length, 0);
        _ when Buf =:= <<>>; Buf =:= <<"-">> ->
            refill_part(Reader, Req, Length, 0, no_part_terminator);
        _ ->
            next_part(Reader#reader{stage = padded}, Req, Length, 0)
    end;
next_part(#reader{stage = padded, buf = Buf} = Reader, Req, Length, _Scanned) ->
    case Buf of
        <<"\r\n", Rest/binary>> ->
            next_part(Reader#reader{stage = headers, buf = Rest}, Req, Length, 0);
        <<C, Rest/binary>> when C =:= $\s; C =:= $\t ->
            next_part(Reader#reader{buf = Rest}, Req, Length, 0);
        _ when Buf =:= <<>>; Buf =:= <<"\r">> ->
            refill_part(Reader, Req, Length, 0, no_part_terminator);
        _ ->
            {error, malformed}
    end;
next_part(#reader{stage = closing, buf = Buf, eof = Eof} = Reader, Req, Length, _Scanned) ->
    %% The close's padding, then a line break (the epilogue after it is
    %% not read) or the end of the body.
    case Buf of
        <<C, Rest/binary>> when C =:= $\s; C =:= $\t ->
            next_part(Reader#reader{buf = Rest}, Req, Length, 0);
        <<"\r\n", _Epilogue/binary>> ->
            {done, Req#{multipart => Reader#reader{stage = done, buf = <<>>}}};
        <<>> when Eof ->
            {done, Req#{multipart => Reader#reader{stage = done, buf = <<>>}}};
        _ when Buf =:= <<>>; Buf =:= <<"\r">> ->
            refill_part(Reader, Req, Length, 0, malformed);
        _ ->
            {error, malformed}
    end;
next_part(#reader{stage = headers, buf = Buf} = Reader, Req, Length, Scanned) ->
    case Buf of
        <<"\r\n", Rest/binary>> ->
            %% No headers: the blank line comes first (RFC 5322 §2.2.3).
            {ok, <<>>, Req#{multipart => Reader#reader{stage = body, buf = Rest}}};
        _ ->
            DblCrlfCp = persistent_term:get(?DBL_CRLF_CP_KEY),
            case binary:match(Buf, DblCrlfCp, [{scope, {Scanned, byte_size(Buf) - Scanned}}]) of
                {Pos, _} when Pos =< Length ->
                    <<Block:Pos/binary, _:4/binary, Rest/binary>> = Buf,
                    {ok, Block, Req#{multipart => Reader#reader{stage = body, buf = Rest}}};
                {_Pos, _} ->
                    {error, headers_too_large};
                nomatch when byte_size(Buf) > Length ->
                    {error, headers_too_large};
                nomatch ->
                    refill_part(
                        Reader, Req, Length, max(0, byte_size(Buf) - 3), no_header_terminator
                    )
            end
    end.

-spec unterminated(preamble | seek) -> no_initial_boundary | no_part_terminator.
unterminated(preamble) -> no_initial_boundary;
unterminated(seek) -> no_part_terminator.

%% Read more of the request body into the buffer and go on, or fail with
%% `Eof` when the body has ended.
-spec refill_part(#reader{}, roadrunner_req:request(), pos_integer(), non_neg_integer(), atom()) ->
    {ok, binary(), roadrunner_req:request()}
    | {done, roadrunner_req:request()}
    | {error, term()}.
refill_part(#reader{eof = true}, _Req, _Length, _Scanned, Eof) ->
    {error, Eof};
refill_part(Reader, Req0, Length, Scanned, _Eof) ->
    case refill(Reader, Req0, Length) of
        {ok, Reader1, Req} -> next_part(Reader1, Req, Length, Scanned);
        {error, _} = Error -> Error
    end.

%% The part's body up to the delimiter, at most `Length` bytes a call. A
%% delimiter is looked for only where it ends a piece this call can return:
%% one that starts past `Length` is a later call's to find, and in auto mode
%% the buffer holds the whole body, which small pieces would else have
%% searched again each time.
-spec part_body(#reader{}, roadrunner_req:request(), pos_integer(), non_neg_integer()) ->
    {ok, binary(), roadrunner_req:request()}
    | {more, binary(), roadrunner_req:request()}
    | {error, term()}.
part_body(#reader{buf = Buf, delim = Delim} = Reader, Req0, Length, Scanned) ->
    End = min(byte_size(Buf), Length + byte_size(Delim)),
    case binary:match(Buf, Reader#reader.delim_cp, [{scope, {Scanned, End - Scanned}}]) of
        {Pos, _} ->
            %% The rest starts with the delimiter, which `read_part/1,2`
            %% finds right away.
            <<Data:Pos/binary, Rest/binary>> = Buf,
            {ok, Data, Req0#{multipart => Reader#reader{stage = seek, buf = Rest}}};
        nomatch ->
            %% The last bytes may be the start of the delimiter.
            Safe = max(0, byte_size(Buf) - (byte_size(Delim) - 1)),
            case Safe >= Length of
                true ->
                    more(Reader, Req0, Length);
                false when Reader#reader.eof ->
                    {error, no_part_terminator};
                false ->
                    case refill(Reader, Req0, Length) of
                        {ok, Reader1, Req} -> part_body(Reader1, Req, Length, Safe);
                        {error, _} = Error -> Error
                    end
            end
    end.

-spec more(#reader{}, roadrunner_req:request(), pos_integer()) ->
    {more, binary(), roadrunner_req:request()}.
more(#reader{buf = Buf} = Reader, Req, Length) ->
    <<Data:Length/binary, Rest/binary>> = Buf,
    {more, Data, Req#{multipart => Reader#reader{buf = Rest}}}.

%% Up to `Length` more bytes of the request body onto the buffer. In auto
%% mode the first read returns the whole buffered body, so the reader
%% marks the end and never reads again.
-spec refill(#reader{}, roadrunner_req:request(), pos_integer()) ->
    {ok, #reader{}, roadrunner_req:request()} | {error, term()}.
refill(#reader{buf = Buf} = Reader, Req0, Length) ->
    case roadrunner_req:read_body(Req0, #{length => Length}) of
        {ok, Bytes, Req} ->
            {ok, Reader#reader{buf = append(Buf, Bytes), eof = true}, Req};
        {more, Bytes, Req} ->
            {ok, Reader#reader{buf = append(Buf, Bytes)}, Req};
        {error, _} = Error ->
            Error
    end.

-spec append(binary(), iodata()) -> binary().
append(<<>>, Bytes) when is_binary(Bytes) ->
    Bytes;
append(Buf, Bytes) when is_binary(Bytes) ->
    <<Buf/binary, Bytes/binary>>;
append(Buf, Bytes) ->
    iolist_to_binary([Buf | Bytes]).

%% `-on_load` callback. Compiles the binary patterns once into
%% `persistent_term` so the hot path reads a constant, not a recompile.
-spec init_patterns() -> ok.
init_patterns() ->
    persistent_term:put(?EQ_CP_KEY, binary:compile_pattern(~"=")),
    persistent_term:put(?SEMI_CP_KEY, binary:compile_pattern(~";")),
    persistent_term:put(?QUOTE_CP_KEY, binary:compile_pattern(~"\"")),
    persistent_term:put(?CRLF_CP_KEY, binary:compile_pattern(~"\r\n")),
    persistent_term:put(?DBL_CRLF_CP_KEY, binary:compile_pattern(~"\r\n\r\n")),
    persistent_term:put(?COLON_CP_KEY, binary:compile_pattern(~":")),
    ok.
