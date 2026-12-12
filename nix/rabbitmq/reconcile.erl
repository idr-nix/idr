%% rabbitmqctl eval runs this expression on the broker. Hold one lock across
%% the import and its ownership record, including when different generations
%% of the service start together. A failed import can already have made users.
ok = global:trans({idr_definitions, self()}, fun() ->
    Actor = <<"idr">>,
    Key = 'idr-declared',
    Fields = json:decode(_2),
    {ok, Raw} = file:read_file(_1),
    Ids = fun(Defs) ->
        maps:map(fun(Kind, Names) ->
            [[rabbit_data_coercion:to_binary(maps:get(N, Entry)) || N <- Names]
             || Entry <- maps:get(Kind, Defs, [])]
        end, Fields)
    end,
    Declared = Ids(json:decode(Raw)),
    false = lists:member([<<"idr-declared">>], maps:get(<<"global_parameters">>, Declared)),
    Previous = case rabbit_runtime_parameters:value_global(Key) of
        not_found -> #{};
        Text -> #{<<"version">> := 1} = Record = json:decode(Text), Record
    end,
    Save = fun(Objects) ->
        Value = iolist_to_binary(json:encode(Objects#{<<"version">> => 1})),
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
    Save(Declared)
end).
