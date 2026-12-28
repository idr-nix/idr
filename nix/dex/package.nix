{
  dex-oidc,
  fetchpatch,
}: let
  upstream = commit: hash:
    fetchpatch {
      url = "https://github.com/dexidp/dex/commit/${commit}.patch";
      excludes = ["*_test.go"];
      inherit hash;
    };
in
  # Renewals of refresh tokens wait forever for a database connection: always
  # with SQLite, and with other databases when many arrive at once.
  dex-oidc.overrideAttrs (old: {
    patches =
      (old.patches or [])
      ++ [
        (upstream "29d9fa3c71579aaddca40b2ae5d32475d316f964" "sha256-WS0OPrYRJa/VJuoWkJV81GM1EIgDsW4g9XMeFnlTjh4=")
        (upstream "808328c3c033b79822794b1157adaef2bde9ec89" "sha256-/HnulIfSzCUYnWBkwTdG7q84ITOEtaCYuc435dIYAgo=")
        (upstream "6b0a2e0baa7ca1d20b72c3f461594d3cd4aad98f" "sha256-3xSoew6KVmAiao+Bnto754BGT5v4UZdPP+ds8mQkh84=")
        (upstream "33b197371c3acc51cffbfb34df1c14d801367d33" "sha256-m6eebDIdg7XYIK34dLGN6glsmocLtaBT6U3VfiHzDpA=")
      ];
  })
