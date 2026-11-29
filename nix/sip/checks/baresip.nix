# A softphone that answers every call, plays a tone and takes commands on a
# local UDP port: baresip's configuration directory.
{pkgs}: {
  listen,
  account,
  control,
  extra ? "",
  tone ? 440,
  package ? pkgs.baresip,
}: let
  config = pkgs.writeText "config" ''
    sip_listen ${listen}
    ${extra}
    audio_player aufile,/dev/null
    audio_source ausine,${toString tone}
    module_path ${package}/lib/baresip/modules
    module g711.so
    module ausine.so
    module aufile.so
    module cons.so
    module_app account.so
    module_app menu.so
    cons_listen 127.0.0.1:${toString control}
    # Clear of the media ports that a gateway publishes.
    rtp_ports 40000-40999
  '';
in
  pkgs.runCommand "baresip-${toString control}" {} ''
    mkdir $out
    cp ${config} $out/config
    printf '%b\n' '${account}' > $out/accounts
  ''
