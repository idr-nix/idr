{
  pkgs,
  runtime,
}: {
  config,
  lib,
  options,
  ...
}: let
  unit = config.systemd.unitName;
  mesh = config.idr.mesh.enable or false;
  inherit (config.idr.nginx) exporter settings;
  directory = "/run/${runtime}/status";
  socket = "${directory}/nginx.sock";
  listener = "unix:${socket}";
  own = ''source=${builtins.toJSON unit},endpoint="nginx"'';
  server = "Nginx {{ $labels.source }} on {{ $labels.machine }}";
in {
  options.idr.nginx.exporter = {
    enable = lib.mkEnableOption "Prometheus metrics from Nginx stub_status over a private Unix socket";
    port = lib.mkOption {
      type = lib.types.ints.between 1 65535;
      default = 9113;
      description = "Loopback port of the Prometheus exporter in the Nginx service's network namespace.";
    };
  };

  config = lib.mkIf exporter.enable (lib.mkMerge [
    (lib.optionalAttrs (options ? idr.mesh.units) {
      idr.mesh.units = lib.optional mesh "exporter";
    })
    (lib.optionalAttrs (options ? idr.network) {
      idr.network.units = lib.optional (!mesh) "exporter";
    })
    {
      assertions = [
        {
          assertion = (settings.http.server.idr-status.listen or {}) == {default.value = listener;};
          message = "Nginx ${unit} needs its own private listener for the exporter. Leave http.server.idr-status intact.";
        }
        {
          assertion = lib.stringLength socket < 108;
          message = "Shorten the Nginx service name ${unit}: its status socket exceeds the Unix socket path limit.";
        }
      ];

      idr.nginx.settings.http.server.idr-status = {
        listen = listener;
        access_log = false;
        location."= /stub_status" = {
          auth_basic = false;
          auth_request = false;
          allow = "unix:";
          stub_status = "";
        };
        location."/".return = 404;
      };

      # The prefix stays private to Nginx. Mount just the subdirectory so
      # the exporter sees the socket even if Nginx creates it after startup.
      systemd.service.serviceConfig.ExecStartPre = lib.mkBefore [
        (config.systemd.lib.escapeSystemdExecArgs ["${pkgs.coreutils}/bin/install" "-d" "-m" "0711" directory])
      ];
      systemd.services.exporter = {
        description = "Export Nginx metrics for ${unit}";
        wantedBy = lib.optional (!mesh) "${unit}.service";
        after = ["${unit}.service"];
        partOf = ["${unit}.service"];
        bindsTo = ["${unit}.service"];
        serviceConfig = {
          Type = "exec";
          DynamicUser = true;
          BindReadOnlyPaths = ["${directory}:/run/nginx-status"];
          AmbientCapabilities = lib.optional (exporter.port < 1024) "CAP_NET_BIND_SERVICE";
          RestrictAddressFamilies = ["AF_UNIX" "AF_INET"];
          IPAddressDeny = "any";
          IPAddressAllow = ["localhost"];
          ExecStart = config.systemd.lib.escapeSystemdExecArgs [
            (lib.getExe pkgs.prometheus-nginx-exporter)
            "--nginx.scrape-uri=unix:/run/nginx-status/nginx.sock:/stub_status"
            "--web.listen-address=127.0.0.1:${toString exporter.port}"
          ];
          Restart = "on-failure";
        };
      };
      idr.telemetry = {
        metrics.nginx = {
          format = "prometheus";
          tcp = {
            unit = "exporter";
            inherit (exporter) port;
          };
        };
        alerts.idr-nginx.rules = lib.mkIf config.idr.telemetry.collecting (lib.mapAttrsRecursive (_: lib.mkDefault) {
          IdrNginxStatusUnavailable = {
            expr = "nginx_up{${own}} == 0";
            for = "2m";
            annotations.summary = "The exporter cannot read the status of ${server}.";
          };
          IdrNginxDroppedConnections = {
            expr = "increase(nginx_connections_accepted{${own}}[5m]) - increase(nginx_connections_handled{${own}}[5m]) > 1";
            for = "2m";
            annotations.summary = "${server} accepts more connections than it handles. Check worker and file descriptor limits.";
          };
          IdrNginxExporterCost = {
            expr = "scrape_duration_seconds{${own}} > 5 or rate(process_cpu_seconds_total{${own}}[5m]) > 0.2";
            for = "5m";
            annotations.summary = "The exporter of ${server} takes over five seconds per scrape or uses over a fifth of a CPU.";
          };
        });
      };
    }
  ]);
}
