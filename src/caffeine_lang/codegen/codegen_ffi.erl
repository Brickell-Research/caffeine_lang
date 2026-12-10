-module(codegen_ffi).
-export([drop_end_codeunits/2, sanitize_ascii_identifier/1]).

drop_end_codeunits(S, N) when is_binary(S), is_integer(N), N > 0 ->
    Total = byte_size(S),
    case N >= Total of
        true -> <<>>;
        false -> binary:part(S, 0, Total - N)
    end;
drop_end_codeunits(S, _) -> S.

%% See codegen_ffi.mjs.
sanitize_ascii_identifier(S) ->
    case is_ascii_without_cr(S) of
        true ->
            R = << <<(sanitize_char(C))>> || <<C>> <= S >>,
            case R of
                <<D, _/binary>> when D >= $0, D =< $9 -> {ok, <<"_", R/binary>>};
                _ -> {ok, R}
            end;
        false -> {error, nil}
    end.

is_ascii_without_cr(<<>>) -> true;
is_ascii_without_cr(<<C, Rest/binary>>) when C < 128, C =/= $\r ->
    is_ascii_without_cr(Rest);
is_ascii_without_cr(_) -> false.

sanitize_char(C) when C >= $a, C =< $z -> C;
sanitize_char(C) when C >= $A, C =< $Z -> C;
sanitize_char(C) when C >= $0, C =< $9 -> C;
sanitize_char($_) -> $_;
sanitize_char($-) -> $-;
sanitize_char(_) -> $_.
