# Valkey's configuration directives as Nix values, rendered as its parser
# reads them, and ACL rules as ACL SETUSER takes them.
{
  lib,
  top,
}: let
  inherit (lib) types;
  inherit (top.idr-lib) isSecret;
  text =
    types.addCheck types.str (value: builtins.match "[^\r\n]*" value != null)
    // {description = "string without line breaks";};
  argument = types.oneOf [text types.int types.bool top.idr-lib.types.settingsSecret];
  # One line's arguments, told from a list of lines by its elements.
  line =
    types.addCheck (types.listOf argument) (lib.all (value: !(lib.isList value)))
    // {description = "list of arguments";};
in rec {
  setting = types.nullOr (types.oneOf [argument line (types.listOf line)]);

  # A directive's lines, each a list of arguments.
  linesOf = value:
    if value == null || value == []
    then []
    else if !(lib.isList value)
    then [[value]]
    else if lib.isList (lib.head value)
    then value
    else [value];

  textOf = value:
    if lib.isBool value
    then
      (
        if value
        then "yes"
        else "no"
      )
    else toString value;

  takesPath = name: lib.hasSuffix "-file" name || lib.hasSuffix "-dir" name || name == "include";

  # An argument as the program renders it: literal text, a secret's path for
  # a directive that takes a file, or a secret's content otherwise, which the
  # program reads at run time.
  argumentOf = name: value:
    if !(isSecret value)
    then {text = textOf value;}
    else if takesPath name
    then {path = toString value.path;}
    else {content = toString value.path;};

  # Directives as the program takes them, with a prefix before the name's
  # arguments, as Sentinel's `sentinel <directive> <primary>`.
  directivesWith = render: settings:
    lib.concatLists (lib.mapAttrsToList (name: value:
      map (arguments: {
        name = render name;
        arguments = map (argumentOf name) arguments;
      }) (linesOf value))
    settings);
  directives = directivesWith lib.id;

  secretsIn = settings: lib.filter isSecret (lib.concatMap lib.flatten (lib.mapAttrsToList (_: linesOf) settings));

  # Names of the directives given.
  given = settings: lib.attrNames (lib.filterAttrs (_: value: linesOf value != []) settings);
  among = names: settings: lib.filter (name: lib.elem name names) (given settings);

  # A directive's single value, when it is one, or the default.
  scalar = settings: name: default: let
    lines = linesOf (settings.${name} or null);
  in
    if lines == []
    then default
    else lib.head (lib.last lines);
  isLiteral = settings: name: let
    value = settings.${name} or null;
  in
    value == null || !(lib.isList value || isSecret value);
  truthy = value: value == true || (lib.isString value && lib.toLower value == "yes");

  # Directive names in lower case, as Valkey documents them, so that the
  # module finds those that it reads: one word, or a module's
  # `<module>.<word>`; for Sentinel's settings also `sentinel <word>`.
  validName = name: builtins.match "[a-z][a-z0-9_.-]*" name != null;
  validSentinelName = name: validName name || builtins.match "sentinel [a-z][a-z0-9_-]*" name != null;

  # Directives that the module reads, which take a single literal value.
  literal = ["port" "tls-port" "cluster-port" "appendonly" "dbfilename" "appendfilename" "appenddirname"];
  # Directives that Valkey reads only at its start: those of the
  # configuration file alone, those that 9.1's src/config.c ignores as
  # deprecated there, the configurations that it marks IMMUTABLE_CONFIG or
  # PROTECTED_CONFIG, with their older names, and modules' configurations,
  # which may be either. Keep the list with each Valkey series.
  atStart = [
    "include"
    "loadmodule"
    "rename-command"
    "list-max-ziplist-entries"
    "list-max-ziplist-value"
    "lua-replicate-commands"
    "io-threads-do-reads"
    "dynamic-hz"
    "events-per-io-thread"
    "sanitize-dump-payload"
    "always-show-logo"
    "aof-rewrite-cpulist"
    "aof_rewrite_cpulist"
    "bgsave-cpulist"
    "bgsave_cpulist"
    "bio-cpulist"
    "bio_cpulist"
    "client-default-resp"
    "cluster-config-file"
    "cluster-databases"
    "cluster-enabled"
    "cluster-port"
    "databases"
    "disable-thp"
    "enable-debug-assert"
    "enable-debug-command"
    "enable-module-command"
    "enable-protected-configs"
    "hash-seed"
    "logfile"
    "lua-enable-deprecated-api"
    "lua-enable-insecure-api"
    "mptcp"
    "pidfile"
    "rdbchecksum"
    "rdma-completion-vector"
    "rdma-rx-size"
    "repl-mptcp"
    "replicaof"
    "req-res-logfile"
    "server-cpulist"
    "server_cpulist"
    "set-proc-title"
    "slaveof"
    "socket-mark-id"
    "syslog-enabled"
    "syslog-facility"
    "syslog-ident"
    "tcp-backlog"
    "unixsocketgroup"
    "unixsocketperm"
  ];
  # A directive that the server takes while it runs, with CONFIG SET. The
  # module's literals need a restart: the mesh, the Sentinels and the start
  # of the server depend on them.
  live = name: !(lib.elem name (atStart ++ literal)) && !(lib.hasInfix "." name);

  # Directives that the module sets in valkey.conf, by every name that
  # Valkey reads them by.
  owned = ["daemonize" "supervised" "dir" "unixsocket" "aclfile" "user" "requirepass" "cluster-enabled" "cluster-config-file" "cluster-announce-ip" "cluster-announce-human-nodename"];
  replication = ["replicaof" "slaveof" "primaryuser" "masteruser" "primaryauth" "masterauth"];
  # With Sentinel, the module compares members' mesh addresses and connects
  # them on the plaintext port; these would change either. A cluster's
  # members too connect on the plaintext port and the cluster bus.
  apartFromSentinel = ["tls-replication" "replica-announce-ip" "slave-announce-ip" "replica-announce-port" "slave-announce-port"];
  apartFromCluster = ["tls-replication" "tls-cluster"];
  # Commands that the program runs, and with Sentinel or a cluster, those
  # that Sentinel, replicas and the cluster run at the members.
  # `rename-command` must leave them: keep the lists with what the program
  # and Valkey run.
  commands = ["acl" "auth" "config" "hello" "info" "ping"];
  sentinelCommands = ["client" "exec" "failover" "multi" "psync" "publish" "replconf" "replicaof" "script" "slaveof" "subscribe" "sync"];
  clusterCommands = ["cluster" "psync" "replconf" "sync"];
  renamed = settings: map (args: lib.toLower (textOf (lib.head args))) (lib.filter (args: args != []) (linesOf (settings.rename-command or null)));

  sentinelOwned = owned ++ ["sentinel sentinel-user" "sentinel sentinel-pass" "sentinel myid" "sentinel current-epoch" "sentinel monitor"];
  sentinelApart = ["sentinel announce-ip" "sentinel announce-port" "sentinel resolve-hostnames" "sentinel announce-hostnames"];
  # Sentinel's state, and the login that the module gives it.
  monitorOwned = ["auth-user" "auth-pass" "monitor" "config-epoch" "leader-epoch" "known-replica" "known-slave" "known-sentinel"];

  # An ACL rule without a password in clear, which would be in the store.
  aclRule =
    types.addCheck (types.strMatching "[^\r\n]+") (rule: lib.all (token: builtins.match "[(]*[<>].*" token == null) (lib.filter lib.isString (builtins.split "[ \t]+" rule)))
    // {description = "ACL rule without a password in clear";};
}
