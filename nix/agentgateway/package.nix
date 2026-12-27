# agentgateway's release, built from source for the patch, and otherwise as
# upstream builds its container image.
{
  lib,
  stdenv,
  stdenvNoCC,
  rustPlatform,
  fetchFromGitHub,
  fetchPnpmDeps,
  nodejs_24,
  pnpm_11,
  pnpmConfigHook,
  versionCheckHook,
}:
rustPlatform.buildRustPackage (final: {
  pname = "agentgateway";
  version = "1.7.0";

  src = fetchFromGitHub {
    owner = "agentgateway";
    repo = "agentgateway";
    tag = "v${final.version}";
    hash = "sha256-otrX0zLcDb/QPrErHmvW4eihsV1WEcnsE1jFlnp1pwI=";
  };
  cargoHash = "sha256-tcF+rj+WPUwil+kQA1dbkLK/ybLt0CJTGi7qmeMyo94=";
  patches = [./drain.patch];

  # The web UI, which the binary embeds.
  ui = stdenvNoCC.mkDerivation (ui: {
    pname = "agentgateway-ui";
    inherit (final) version src;
    sourceRoot = "${ui.src.name}/ui";
    pnpmDeps = fetchPnpmDeps {
      inherit (ui) pname version src sourceRoot;
      pnpm = pnpm_11;
      fetcherVersion = 4;
      hash = "sha256-dvs1zkJarSRGIP8KuKgB8EuRVN05J79EURFTE9MJ5lQ=";
    };
    nativeBuildInputs = [nodejs_24 pnpm_11 pnpmConfigHook];
    # The build writes types from ../schema into its own directory.
    buildPhase = ''
      runHook preBuild
      pnpm build
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      cp -r dist "$out"
      runHook postInstall
    '';
  });

  postPatch = ''
    patchShebangs tools/report_build_info.sh
    cp -r ${final.ui} ui/dist
  '';

  # The C libraries that the crates bring, as in the release.
  dontCargoUseSystemLibs = true;
  buildAndTestSubdir = "crates/agentgateway-app";
  buildFeatures = ["ui"];
  env =
    {
      VERSION = final.version;
      GIT_REVISION = final.src.tag;
    }
    // lib.optionalAttrs stdenv.hostPlatform.isAarch64 {
      # Page sizes up to 64 KiB, whatever the builder has.
      JEMALLOC_SYS_WITH_LG_PAGE = "16";
    };
  # The tests would build the whole workspace a second time.
  doCheck = false;

  # nix-update looks for merged patches before it updates the hashes of the
  # dependencies, which that build fetches.
  passthru.forUpdate = final.finalPackage // {patches = [];};

  nativeInstallCheckInputs = [versionCheckHook];
  versionCheckProgramArg = "-V";
  doInstallCheck = true;

  meta = {
    description = "Gateway for LLM providers, MCP servers and agents";
    homepage = "https://agentgateway.dev";
    changelog = "https://github.com/agentgateway/agentgateway/releases/tag/v${final.version}";
    license = lib.licenses.asl20;
    platforms = ["x86_64-linux" "aarch64-linux"];
    mainProgram = "agentgateway";
  };
})
