# What one workload contributes to an ingress that imports its gateway module.
{
  top,
  lib,
  meshId,
  coraza,
  sopsFileOf,
}: ingress: gateway @ {config, ...}: let
  inherit (lib) mkOption types;
in {
  # The certificate and its key in one file, so that a renewal is one update.
  idr.secrets =
    lib.mapAttrs (name: certificate: {
      sopsFile = sopsFileOf certificate;
      key = "${name}_cert_pem";
      format = "json";
    })
    ingress.certificates;
  # A function, as an attribute set would only define configuration.
  idr.envoy = envoy @ {
    extendModules,
    specialArgs,
    ...
  }: {
    imports = [
      # The ownership check below omits precisely one contribution. Keep
      # its place in the import list, including anonymous module keys.
      (
        if specialArgs ? withoutCorazaIngress && specialArgs.withoutCorazaIngress == meshId
        then {}
        else ingress.envoy
      )
      {
        coraza.applications = {
          ${meshId} = let
            # Resolve this service's route definitions with the same
            # module arguments that they see on the gateway. They may
            # refer to options supplied by its role or other modules.
            context = {
              inherit (envoy) config options;
              name = "envoy";
            };
            # A function defining resources also sees the original
            # resource submodule's config, options and module arguments.
            original = envoy.options.resources.valueMeta.configuration;
            resourceContext.options.resources = mkOption {
              type = types.submoduleWith {
                modules = [];
                shorthandOnlyDefinesConfig = true;
                specialArgs = {
                  inherit (original) options;
                  config = original.config // {inherit (original) _module;};
                };
              };
            };
            native =
              (lib.evalModules {
                prefix = ["idr" "envoy"];
                specialArgs = context;
                modules = gateway.options.idr.envoy.type.getSubModules ++ [resourceContext ingress.envoy];
              }).config.resources;
            # An identical route can win from a different module at any
            # enclosing priority. Ask the same Envoy submodule what it
            # would serve without this app. Only retain its route keys.
            others =
              (extendModules {
                specialArgs = context // {withoutCorazaIngress = meshId;};
                modules = [resourceContext];
              }).config.resources;
            suppliedElsewhere = lib.genAttrs (map (entry: entry.key) (coraza.entries others)) (_: true);
            candidates = builtins.partition (key: suppliedElsewhere ? ${key}) (map (entry: entry.key) (coraza.entries native));
          in
            {
              policy = ingress.coraza;
              inherit (ingress) corazaRoutes;
            }
            // lib.optionalAttrs (ingress.coraza != null || ingress.corazaRoutes != {}) {
              local = coraza.localRoutes native;
              routes = candidates.wrong;
              ambiguous = candidates.right;
            };
        };
        # An ingress redirects plain HTTP to HTTPS unless it chooses otherwise.
        httpRedirect.enable = lib.mkDefault true;
        ownChains = lib.mkIf (ingress.chain != null) {
          ${meshId} = {
            inherit (ingress.chain) serverNames connectionManager;
            listeners = ingress.tlsListeners;
          };
        };
        resources = {
          secrets =
            lib.mapAttrsToList (name: _: {
              inherit name;
              tls_certificate = {
                certificate_chain = config.idr.secrets.${name};
                private_key = config.idr.secrets.${name};
              };
            })
            ingress.certificates;
          listeners = lib.optionals (ingress.certificates != {}) (map (listener: {
              name = listener;
              filter_chain_matcher.matcher_tree.custom_match.typed_config.domain_matchers =
                lib.mapAttrsToList (name: certificate: {
                  domains = top.idr-lib.certificateDomains name (sopsFileOf certificate);
                  on_match.action = {
                    inherit name;
                    typed_config = {
                      "@type" = "type.googleapis.com/google.protobuf.StringValue";
                      value = name;
                    };
                  };
                })
                ingress.certificates;
            })
            ingress.tlsListeners);
        };
      }
    ];
  };
}
