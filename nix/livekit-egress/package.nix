{
  lib,
  buildGoModule,
  fetchFromGitHub,
  fetchPnpmDeps,
  nodejs,
  pnpm_10,
  pnpmConfigHook,
  stdenvNoCC,
  pkg-config,
  makeWrapper,
  gst_all_1,
  faac,
  chromium,
  pulseaudio,
  xvfb,
  makeFontsConf,
  noto-fonts,
  noto-fonts-color-emoji,
}:
buildGoModule (final: let
  template = stdenvNoCC.mkDerivation (attrs: {
    pname = "livekit-egress-template";
    inherit (final) version src;
    sourceRoot = "source/template-default";
    pnpmDeps = fetchPnpmDeps {
      inherit (attrs) pname version src sourceRoot;
      pnpm = pnpm_10;
      fetcherVersion = 5;
      hash = "sha256-V8bguH39wBV17D4Wpsq8VpRnsMS62IgAUBCog8n0W74=";
    };
    nativeBuildInputs = [nodejs pnpm_10 pnpmConfigHook];
    buildPhase = "pnpm run build";
    installPhase = ''
      rm -f build/assets/*.map
      cp -r build "$out"
    '';
  });
  fonts = makeFontsConf {
    fontDirectories = [noto-fonts noto-fonts-color-emoji];
  };
  # The same videorate fix as the Egress image: closing a segment with
  # variable frame rate and no final buffer duration could abort the job.
  gstBase = gst_all_1.gst-plugins-base.overrideAttrs (old:
    lib.optionalAttrs (old.version == "1.28.9") {
      patches =
        (old.patches or [])
        ++ [
          "${final.src}/build/gstreamer/patches/1.28.9/gst-plugins-base/0001-videorate-fix-assertion-failure-when-closing-segment.patch"
        ];
      patchFlags = ["-p3"];
    });
  gstBad = gst_all_1.gst-plugins-bad.override {
    inherit faac;
    faacSupport = true;
  };
  # nixpkgs omits isobmff because qtdemux cannot read its raw Bayer camera
  # streams. Egress uses isofmp4mux for encoded media.
  gstRust = (gst_all_1.gst-plugins-rs.override {
    plugins = ["dav1d" "isobmff" "rtp"];
  }).overrideAttrs {doCheck = false;};
  plugins = with gst_all_1; [
    (lib.getLib gstreamer)
    gstBase
    gst-plugins-good
    gstBad
    gst-plugins-ugly
    gst-libav
    gstRust
  ];
  pluginPath = lib.makeSearchPath "lib/gstreamer-1.0" plugins;
in {
  pname = "livekit-egress";
  version = "1.16.0";
  src = fetchFromGitHub {
    owner = "livekit";
    repo = "egress";
    tag = "v${final.version}";
    hash = "sha256-p3lBcCKeeZGLiXs26KILeqZvzlwkydmd6GkkgNZwap4=";
  };
  vendorHash = "sha256-8XHT06U0J8qhBMBq3DhQGgPQSe7vboihfOyXJxsGX1Y=";
  inherit (template) pnpmDeps;
  postConfigure = ''
    cp -r ${template} cmd/server/templates
    mkdir cmd/idr-livekit-egress-check
    cp ${../livekit/check.go} cmd/idr-livekit-egress-check/main.go
    cp ${./check.go} cmd/idr-livekit-egress-check/validate.go
  '';
  subPackages = ["cmd/server" "cmd/idr-livekit-egress-check"];
  ldflags = ["-s" "-w"];
  nativeBuildInputs = [pkg-config makeWrapper];
  buildInputs = [
    gst_all_1.gstreamer
    gstBase
    gstBad
  ];
  postInstall = ''
    mv "$out/bin/server" "$out/bin/egress"
    # The server starts each handler by name with its request and
    # credentials in the environment. Chromium needs neither.
    makeWrapper ${lib.getExe chromium} "$out/libexec/chromium" \
      --unset EGRESS_HANDLER_CONFIG_BODY --unset EGRESS_HANDLER_REQUEST
    wrapProgram "$out/bin/egress" \
      --prefix PATH : "$out/bin:$out/libexec:${lib.makeBinPath [pulseaudio xvfb]}" \
      --set GST_PLUGIN_SYSTEM_PATH_1_0 ${pluginPath} \
      --set FONTCONFIG_FILE ${fonts}
  '';
  doInstallCheck = true;
  nativeInstallCheckInputs = [gst_all_1.gstreamer];
  installCheckPhase = ''
    runHook preInstallCheck
    unset GST_PLUGIN_PATH GST_PLUGIN_PATH_1_0
    export GST_PLUGIN_SYSTEM_PATH_1_0=${pluginPath}
    export GST_REGISTRY="$TMPDIR/registry.bin"
    grep -v -e '^#' -e '^$' build/egress/egress-rs-elements | xargs -n1 gst-inspect-1.0 >/dev/null
    gst-inspect-1.0 faac >/dev/null
    "$out/bin/egress" --version | grep -F ${final.version}
    runHook postInstallCheck
  '';
  meta = {
    description = "Record and stream media from LiveKit rooms";
    homepage = "https://github.com/livekit/egress";
    license = lib.licenses.asl20;
    platforms = lib.platforms.linux;
    mainProgram = "egress";
  };
})
