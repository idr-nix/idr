%% rabbitmqctl eval runs this expression on the broker. Hold one lock across
%% the import and its ownership record, including when different generations
%% of the service start together. A failed import can already have made users.
global:trans({idr_definitions, self()}, fun() ->
    Actor = <<"idr">>,
    Key = 'idr-declared',
    #{<<"fields">> := Fields, <<"fence">> := Fence} = json:decode(_2),
    {ok, Source} = file:read_file(_1),
    Input = json:decode(Source),
    Logins = maps:get(<<"_idr_login_rotation">>, Input, #{}),
    Ids = fun(Defs) ->
        maps:map(fun(Kind, Names) ->
            [[rabbit_data_coercion:to_binary(maps:get(N, Entry)) || N <- Names]
             || Entry <- maps:get(Kind, Defs, [])]
        end, Fields)
    end,
    Previous = case rabbit_runtime_parameters:value_global(Key) of
        not_found -> #{};
        Text -> #{<<"version">> := 1} = Record = json:decode(Text), Record
    end,
    %% Serialize additions with imports on the other members. RabbitMQ skips
    %% replicas already added if a previous attempt only partly succeeded.
    Growth = filename:join(os:getenv("RABBITMQ_MNESIA_BASE"), "idr-grow.json"),
    case file:read_file(Growth) of
        {error, enoent} -> ok;
        {ok, Intent} ->
            This = atom_to_binary(node(), utf8),
            #{<<"version">> := 1, <<"node">> := This} = json:decode(Intent),
            case os:getenv("IDR_RABBITMQ_GROW_STREAMS") of
                "1" ->
                    true = lists:member(node(), rabbit_nodes:list_running()),
                    Results = rabbit_stream_queue:grow(node(), ".*", ".*", all),
                    lists:foreach(fun({_, {ok, _}}) -> ok end, Results);
                _ -> ok
            end,
            ok = file:delete(Growth)
    end,
    %% A member can wait for the lock across another import. The mesh
    %% orders changes to the client set. The password generation also
    %% fences stale installers after a restart or an empty mesh store.
    Seen = maps:get(<<"logins">>, Previous, #{}),
    Stamp = maps:get(<<"stamp">>, Previous, 0),
    At = case Fence of
        null -> 0;
        #{<<"file">> := Path, <<"generation">> := Time} ->
            {ok, Spec} = file:read_file(Path),
            true = maps:get(<<"rotations">>, json:decode(Spec)) =:= Logins,
            Time
    end,
    Stale = maps:fold(fun(Client, Login, Acc) ->
        G = maps:get(<<"generation">>, Login),
        Acc orelse case maps:get(Client, Seen, none) of
            [Old, _] when Old > G -> true;
            _ -> false
        end
    end, false, Logins),
    Apply = fun() ->
        true = Fence =:= null orelse At > 0 orelse (map_size(Logins) =:= 0 andalso map_size(Seen) =:= 0),
        %% previousOf becomes the current bytes at expiry. Never give a
        %% retired username the current password, even across clock skew.
        Now = erlang:system_time(second),
        Passwords = maps:from_list([{U,P} || #{<<"name">> := U, <<"password">> := P} <- maps:get(<<"users">>, Input, [])]),
        %% A newer declaration can include a retired credential, for
        %% example after restoring a checkout. Reconcile the rest without
        %% restoring that login. Only a new credential can enroll it again.
        Retired = maps:filter(fun(Client, Login) ->
            case maps:get(Client, Seen, none) of
                [G, <<"removed">>] ->
                    G =:= maps:get(<<"generation">>, Login) orelse maps:get(<<"expires">>, Login) > 0;
                _ -> false
            end
        end, Logins),
        Suppressed = maps:from_keys(lists:append([[maps:get(K, Login) || K <- [<<"user">>, <<"nextUser">>, <<"previousUser">>]]
                                                || Login <- maps:values(Retired)]), true),
        Active = maps:without(maps:keys(Retired), Logins),
        Empty = maps:map(fun(_, [G,_]) -> [G, <<"removed">>] end, Seen),
        {Next, Expired} = maps:fold(fun(Client, Login, {History, Drop}) ->
            #{<<"generation">> := G, <<"expires">> := E, <<"previousUser">> := Last, <<"user">> := Current} = Login,
            case Now >= E orelse maps:get(Last, Passwords) =:= maps:get(Current, Passwords)
                 orelse maps:get(Client, Seen, none) =:= [G, <<"expired">>] of
                true -> {History#{Client => [G, <<"expired">>]}, Drop#{Last => true}};
                false -> {History#{Client => [G, <<"active">>]}, Drop}
            end
        end, {Empty, Suppressed}, Active),
        Filter = fun(Kind, Field) ->
            [Row || Row <- maps:get(Kind, Input, []), not maps:is_key(maps:get(Field, Row), Expired)]
        end,
        Definitions = case map_size(Logins) of
            0 -> Input;
            _ -> (maps:remove(<<"_idr_login_rotation">>, Input))#{
                <<"users">> => Filter(<<"users">>, <<"name">>),
                <<"permissions">> => Filter(<<"permissions">>, <<"user">>)}
        end,
        Raw = case map_size(Logins) of
            0 -> Source;
            _ -> iolist_to_binary(json:encode(Definitions))
        end,
        Declared = Ids(Definitions),
        false = lists:member([<<"idr-declared">>], maps:get(<<"global_parameters">>, Declared)),
        Save = fun(Objects) ->
            Value = iolist_to_binary(json:encode(Objects#{<<"version">> => 1, <<"logins">> => Next, <<"stamp">> => At})),
            ok = rabbit_runtime_parameters:set_global(Key, Value, Actor)
        end,
        Live = fun() ->
            Ids(#{<<"users">> => rabbit_definitions:list_users(),
                  <<"permissions">> => rabbit_definitions:list_permissions(),
                  <<"topic_permissions">> => rabbit_definitions:list_topic_permissions(),
                  <<"policies">> => rabbit_definitions:list_policies(),
                  <<"parameters">> => rabbit_definitions:list_runtime_parameters(),
                  <<"global_parameters">> => rabbit_definitions:list_global_runtime_parameters()})
        end,
        %% Until success, only claim new objects that were absent before import.
        Before = Live(),
        Pending = maps:map(fun(K, Wanted) ->
            lists:usort(maps:get(K, Previous, []) ++ (Wanted -- maps:get(K, Before)))
        end, Declared),
        Save(Pending),
        ok = rabbit_definitions:import_raw(Raw),
        Obsolete = fun(Present) ->
            [{K, Id} || {K, Owned} <- maps:to_list(Pending),
                        Id <- Owned -- maps:get(K, Declared),
                        lists:member(Id, maps:get(K, Present))]
        end,
        Remove = fun
            ({<<"users">>, [U]}) -> rabbit_auth_backend_internal:delete_user(U, Actor);
            ({<<"permissions">>, [U,V]}) -> rabbit_auth_backend_internal:clear_permissions(U,V,Actor);
            ({<<"topic_permissions">>, [U,V,X]}) -> rabbit_auth_backend_internal:clear_topic_permissions(U,V,X,Actor);
            ({<<"policies">>, [V,N]}) -> rabbit_policy:delete(V,N,Actor);
            ({<<"parameters">>, [V,C,N]}) -> rabbit_runtime_parameters:clear(V,C,N,Actor);
            ({<<"global_parameters">>, [N]}) -> rabbit_runtime_parameters:clear_global(N,Actor)
        end,
        case Obsolete(Before) of
            [] -> ok;
            Removed ->
                lists:foreach(Remove, Removed),
                [] = Obsolete(Live())
        end,
        %% A successful import alone does not establish that the next
        %% login works. Test its password inside the broker, never in argv.
        maps:foreach(fun(_, Login) ->
            lists:foreach(fun(Field) ->
                U = maps:get(Field, Login),
                case rabbit_auth_backend_internal:user_login_authentication(U, [{password, maps:get(U, Passwords)}]) of
                    {ok, _} -> ok;
                    _ -> error({login_rejected, U})
                end
            end, [<<"user">>, <<"nextUser">>])
        end, Active),
        ok = Save(Declared),
        case map_size(Retired) of
            0 -> ok;
            _ -> retired
        end
    end,
    case Stale orelse (At > 0 andalso At < Stamp) of
        true -> stale;
        false -> Apply()
    end
end).
