%% Erlang counterparts to tokenizer_ffi.mjs. Erlang strings are UTF-8 binaries,
%% so the UTF-8 pattern match cleanly extracts one codepoint at a time.
-module(tokenizer_ffi).
-export([pop_codepoint/1, code_unit_at/2, code_unit_length/1, split_identifier/1,
         split_at_newline/1, split_string_body/1, drop_code_units/2]).

pop_codepoint(<<>>) -> {<<>>, <<>>};
pop_codepoint(<<Cp/utf8, Rest/binary>>) -> {<<Cp/utf8>>, Rest};
pop_codepoint(_) -> {<<>>, <<>>}.

code_unit_at(S, I) when is_binary(S), is_integer(I), I >= 0 ->
    case byte_size(S) > I of
        true -> binary:at(S, I);
        false -> -1
    end;
code_unit_at(_, _) -> -1.

code_unit_length(S) when is_binary(S) -> byte_size(S);
code_unit_length(_) -> 0.

split_identifier(S) -> split_identifier(S, 0).

split_identifier(S, I) ->
    case S of
        <<_:I/binary, C, _/binary>>
          when (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z)
               orelse (C >= $0 andalso C =< $9) orelse C =:= $_ ->
            split_identifier(S, I + 1);
        _ -> split_at(S, I)
    end.

split_at_newline(S) -> split_at_match(S, binary:match(S, <<"\n">>)).

split_string_body(S) -> split_at_match(S, binary:match(S, [<<"\"">>, <<"\n">>])).

split_at_match(S, nomatch) -> {S, <<>>};
split_at_match(S, {I, _}) -> split_at(S, I).

split_at(S, I) ->
    <<Before:I/binary, After/binary>> = S,
    {Before, After}.

drop_code_units(S, N) ->
    <<_:N/binary, Rest/binary>> = S,
    Rest.
