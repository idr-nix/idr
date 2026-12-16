lib: let
  parse = value: {
    major = lib.toIntBase10 (lib.versions.major value);
    minor = lib.toIntBase10 (lib.versions.minor value);
  };
  # Kubernetes takes component=version entries. The control plane binaries
  # register just kube, also the default when no component is named.
  emulation = cfg: let
    flag = lib.toList (cfg.flags.emulated-version or []);
  in
    if lib.length flag == 1 && builtins.isString (lib.head flag)
    then builtins.match "[[:space:]]*(kube[[:space:]]*=[[:space:]]*)?v?([0-9]+[.][0-9]+)([.]0)?[[:space:]]*" (lib.head flag)
    else null;
  effective = cfg: let
    acted = emulation cfg;
  in
    if acted == null
    then parse cfg.package.version
    else parse (lib.elemAt acted 1);
  valid = cfg: let
    binary = parse cfg.package.version;
    version = effective cfg;
  in
    !(cfg.flags ? emulated-version)
    || (emulation cfg != null && version.major == binary.major && version.minor <= binary.minor);
  # Kube's effective version floor is three minors back, down to 1.31.
  # An explicit flag pins the component even on a machine that boots first.
  oldest = cfg: let
    version = effective cfg;
  in
    if cfg.flags ? emulated-version || version.major != 1 || version.minor < 31
    then version
    else version // {minor = lib.max 31 (version.minor - 3);};
  adjacent = a: b: a.major == b.major && a.minor <= b.minor + 1 && b.minor <= a.minor + 1;
in {
  inherit parse effective valid adjacent oldest;
}
