%% Run on reload and after startup. A member reads only its own secret.
%% Compare digests before switching, so a new connection during a staggered
%% deployment still authenticates with the same cookie at both ends.
ok = global:trans({idr_cookie, self()}, fun() ->
    Members = rabbit_nodes:list_members(),
    Read = fun() ->
        {ok, File} = file:read_file(os:getenv("IDR_COOKIES")),
        [Cookie | _] = string:lexemes(File, " \t\r\n"),
        {Cookie, binary:encode_hex(crypto:hash(sha256, Cookie), lowercase)}
    end,
    {_, Target} = Read(),
    Ready = fun() -> element(2, Read()) =:= Target end,
    Switch = fun() ->
        {Value, Digest} = Read(),
        true = Digest =:= Target,
        Cookie = binary_to_atom(Value, latin1),
        case erlang:get_cookie() of
            Cookie -> ok;
            _ ->
                Replace = fun(Path, Data) ->
                    ok = file:write_file(Path ++ ".new", Data, [sync]),
                    ok = file:rename(Path ++ ".new", Path)
                end,
                State = filename:join(os:getenv("RABBITMQ_MNESIA_BASE"), "idr-cookie.json"),
                Replace(State, json:encode(#{version => 1, sha256 => Target})),
                Replace(filename:join(os:getenv("HOME"), ".erlang.cookie"), Value),
                true = erlang:set_cookie(Cookie),
                ok
        end
    end,
    case lists:sort(Members) =:= lists:sort(rabbit_nodes:list_running()) of
        false -> ok;
        true ->
            Replies = erpc:multicall(Members, Ready, 10000),
            Votes = lists:map(fun({ok, B}) -> B; (_) -> error(cookie_read_failed) end, Replies),
            case lists:member(false, Votes) of
                true -> ok;
                false ->
                    Results = erpc:multicall(Members, Switch, 10000),
                    true = lists:usort(Results) =:= [{ok,ok}],
                    ok
            end
    end
end).
