%% A returning member finishes booting only once the metadata store has a
%% leader. Its own replica runs before that and knows the other members.
case rabbit_boot_state:get() of
    ready -> ready;
    _ ->
        {ok, Members, _} = ra:members({local, {rabbitmq_metadata, node()}}, 5000),
        %% Ping in parallel, as each unreachable member takes seconds.
        Pings = [element(2, spawn_monitor(fun() -> exit(net_adm:ping(Member)) end)) || {_, Member} <- Members],
        Online = [Ping || Ping <- Pings, receive {'DOWN', Ping, _, _, Answer} -> Answer =:= pong end],
        case 2 * length(Online) =< length(Members) of
            true -> waiting;
            false -> starting
        end
end.
