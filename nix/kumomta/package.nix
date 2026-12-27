{
  lib,
  rustPlatform,
  fetchFromGitHub,
  pkg-config,
  cmake,
  perl,
  python3,
  openssl,
  zlib,
  zstd,
  sqlite,
  aws-lc,
  libgit2,
  versionCheckHook,
}: let
  tag = "2026.09.29-b90d8bc1";
in
  rustPlatform.buildRustPackage {
    pname = "kumomta";
    version = lib.head (lib.splitString "-" tag);

    src = fetchFromGitHub {
      owner = "KumoCorp";
      repo = "kumomta";
      rev = tag;
      hash = "sha256-OAoDAmuvlZadTRQMwLqaSX7IoY105n8wq+Na0ZaO3wM=";
    };

    cargoHash = "sha256-xjW54150MpCx8LL57AN57e3aOvmXTQpLavVFp91XScs=";
    patches = [./mime-children.patch ./http-attempt.patch];

    # librdkafka's configure scripts, which its crate runs from a copy.
    postPatch = ''
      patchShebangs "$cargoDepsCopy"/*/rdkafka-sys-*/librdkafka
      # kumod --version reads the release from here without .git.
      echo ${tag} > .tag
    '';

    nativeBuildInputs = [pkg-config cmake perl python3 rustPlatform.bindgenHook];
    # nixpkgs' cargo hook links aws-lc, sqlite, zstd and libgit2 from these.
    buildInputs = [openssl zlib zstd sqlite aws-lc libgit2];
    # jemalloc builds from its crate's sources, with the features that
    # KumoMTA selects, as upstream builds it: a shared jemalloc of another
    # configuration crashes kcli when its threads end.
    preBuild = ''
      unset JEMALLOC_OVERRIDE
    '';
    # As the workspace's .cargo/config.toml, which RUSTFLAGS overrides.
    env = {
      RUSTFLAGS = "--cfg tokio_unstable";
      # The vendored RocksDB 8.10 predates GCC 13's header cleanup.
      CXXFLAGS = "-include cstdint";
    };
    # librdkafka and RocksDB build from their vendored sources with cmake,
    # from the crates' build scripts.
    dontUseCmakeConfigure = true;

    cargoBuildFlags = map (package: "--package=${package}") ["kumod" "kcli" "tsa-daemon"];
    # The workspace's tests need a network, Redis and SMTP sinks.
    doCheck = false;

    postInstall = ''
      install -Dm644 assets/policy-extras/*.lua assets/policy-extras/*.toml -t $out/share/kumomta/policy-extras
      install -Dm644 assets/bounce_classifier/* -t $out/share/kumomta/bounce_classifier
      install -Dm644 assets/community/*.toml -t $out/share/kumomta/community
    '';

    nativeInstallCheckInputs = [versionCheckHook];
    versionCheckProgram = "${placeholder "out"}/bin/kumod";
    versionCheckProgramArg = "--version";
    doInstallCheck = true;

    meta = {
      description = "Message transfer agent for high-volume mail delivery";
      homepage = "https://kumomta.com";
      changelog = "https://docs.kumomta.com/changelog/${tag}/";
      license = lib.licenses.asl20;
      platforms = ["x86_64-linux" "aarch64-linux"];
      mainProgram = "kumod";
    };
  }
