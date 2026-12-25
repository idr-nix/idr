# Observes the physical network for services in other network namespaces: the
# host's addresses and routing, and which UDP targets answer. It is a plain
# module, so that several modules can import it.
{
  config,
  lib,
  options,
  pkgs,
  utils,
  ...
}: let
  hardening = import ../../lib/hardening.nix {inherit lib;};
  physical = config.idr.network.physical.units;
  metrics = "/run/idr-underlay/underlay.prom";
  source = ''source="idr-underlay"'';
in {
  options.idr.network.underlay.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    internal = true;
    description = "Whether to observe the physical network for services in other network namespaces. Members of the group `idr-underlay` follow it on `/run/idr-underlay.sock`.";
  };

  config = lib.mkIf config.idr.network.underlay.enable (lib.mkMerge [
    {
      idr.privateGroups = [
        {
          name = "idr-underlay";
          owner = "underlay observer";
        }
      ];

      systemd.sockets.idr-underlay = physical.socket {
        description = "Physical network notifications and clients";
        wantedBy = ["sockets.target"];
        socketConfig = {
          # Link, IPv4/IPv6 address, route and rule groups, plus RTNLGRP_NEXTHOP.
          ListenNetlink = "route 2147747281";
          ListenStream = "/run/idr-underlay.sock";
          SocketGroup = "idr-underlay";
          SocketMode = "0660";
          TriggerLimitIntervalSec = 0;
        };
      };

      systemd.services.idr-underlay = physical.service {
        description = "Physical network observer";
        wantedBy = ["multi-user.target"];
        requires = ["idr-underlay.socket"];
        after = ["idr-underlay.socket"];
        # Clients keep what they know while it restarts.
        stopIfChanged = false;
        unitConfig.StartLimitIntervalSec = 0;
        serviceConfig = hardening.network {
          Type = "exec";
          # A dynamic user has a group of its own name, and the unit's name is
          # the clients' group.
          User = "idr-underlay-observer";
          ExecStart = utils.escapeSystemdExecArgs [(lib.getExe (pkgs.callPackage ./. {})) metrics];
          Restart = "always";
          RestartSec = "1s";
          PrivateUsers = true;
          RuntimeDirectory = "idr-underlay";
          RuntimeDirectoryMode = "0755";
        };
      };
    }
    (lib.optionalAttrs (options ? idr.telemetry) {
      idr.telemetry.sources.idr-underlay = {
        units = ["idr-underlay.service" "idr-underlay.socket"];
        metrics.underlay = {
          format = "prometheus";
          file = metrics;
        };
        alerts.idr-underlay.rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
          IdrUnderlayFailing = {
            expr = "increase(idr_underlay_collection_failures_total{${source}}[5m]) > 0";
            for = "5m";
            annotations.summary = "Reading the addresses and routes of {{ $labels.machine }} keeps failing.";
          };
          IdrUnderlaySlow = {
            expr = "rate(idr_underlay_collection_seconds_total{${source}}[5m]) > 2 * rate(idr_underlay_collections_total{${source}}[5m])";
            for = "5m";
            annotations.summary = "Reading the addresses and routes of {{ $labels.machine }} takes over two seconds on average.";
          };
          IdrUnderlayBusy = {
            expr = "rate(idr_underlay_cpu_seconds_total{${source}}[5m]) > 0.25";
            for = "10m";
            annotations.summary = "Observing the physical network takes over a quarter of a CPU core on {{ $labels.machine }}. Look for frequent address or route changes.";
          };
        };
      };
    })
  ]);
}
