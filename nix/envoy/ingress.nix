# What one workload contributes to an ingress that imports its gateway module.
{
  top,
  lib,
  sopsFileOf,
}: ingress: {config, ...}: {
  # The certificate and its key in one file, so that a renewal is one update.
  idr.secrets-source =
    lib.mapAttrs (name: certificate: {
      sopsFile = sopsFileOf certificate;
      key = "${name}_cert_pem";
      format = "json";
    })
    ingress.certificates;
  # A function, as an attribute set would only define configuration.
  idr.envoy = _: {
    imports = [
      ingress.envoy
      {
        # An ingress redirects plain HTTP to HTTPS unless it chooses otherwise.
        httpRedirect.enable = lib.mkDefault true;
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
