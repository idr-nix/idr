{
  pgbackrest,
  python3,
  fetchFromGitHub,
}:
pgbackrest.overrideAttrs (final: old: {
  version = "2.60.1";
  # Upstream keeps the generator inputs in build/.
  nativeBuildInputs = [(python3.withPackages (ps: [ps.pyyaml]))] ++ old.nativeBuildInputs;
  postPatch = "patchShebangs build/build.py";
  mesonBuildDir = "builddir";
  mesonFlags = ["-Dlibsystemd=disabled"];
  src = fetchFromGitHub {
    owner = "pgbackrest";
    repo = "pgbackrest";
    tag = "release/${final.version}";
    hash = "sha256-F/BAvdmUhXavvj75IY7lN+WhK4o4WwSH5wrDOsYHQcw=";
  };
})
