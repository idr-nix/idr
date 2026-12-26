{
  lib,
  buildGoModule,
  fetchFromGitHub,
  pkg-config,
  makeWrapper,
  gst_all_1,
  glib-networking,
}:
buildGoModule (final: let
  plugins = with gst_all_1; [
    (lib.getLib gstreamer)
    gst-plugins-base
    gst-plugins-good
    gst-plugins-bad
    gst-plugins-ugly
    gst-libav
  ];
  pluginPath = lib.makeSearchPath "lib/gstreamer-1.0" plugins;
in {
  pname = "livekit-ingress";
  version = "1.7.0";
  src = fetchFromGitHub {
    owner = "livekit";
    repo = "ingress";
    tag = "v${final.version}";
    hash = "sha256-6dmGI8WMCzpbmfIWUHjWal+GsfQq+5hhOB2fkFSm0Sg=";
  };
  vendorHash = "sha256-M1yS/gBxg1/P2YF4qgCARiRC9p7abdHQmz7r3X7fzJ4=";
  nativeBuildInputs = [pkg-config makeWrapper];
  buildInputs = with gst_all_1; [gstreamer gst-plugins-base gst-plugins-bad];
  subPackages = ["cmd/server" "cmd/idr-livekit-ingress-check"];
  ldflags = ["-s" "-w"];
  postConfigure = ''
    mkdir cmd/idr-livekit-ingress-check
    cp ${../livekit/check.go} cmd/idr-livekit-ingress-check/main.go
    cp ${./check.go} cmd/idr-livekit-ingress-check/validate.go

    # Ingress logs credentials in plain fields, and the RTMP library
    # prints the entire publish command at info level.
    substituteInPlace pkg/rtmp/server.go \
      --replace-fail 'l := log.StandardLogger()' 'l := log.New()
        l.SetLevel(log.WarnLevel)' \
      --replace-fail '"streamKey", streamKey, ' ""
    substituteInPlace pkg/whip/server.go \
      --replace-fail ', "streamKey", streamKey' "" \
      --replace-fail ', "sdpOffer", sdpOffer.String()' ""
    substituteInPlace pkg/service/service.go \
      --replace-fail '"streamKey", rp.streamKey, ' "" \
      --replace-fail '"streamKey", rp.info.StreamKey, ' "" \
      --replace-fail ', "ingressInfo", params.CopyRedactedIngressInfo(rp.info)' ""

    # Both the GStreamer debug message and an HTTP error's reason phrase
    # can contain a signed URL. The handler also sends the error to LiveKit.
    substituteInPlace pkg/media/pipeline.go \
      --replace-fail '_, gerr := msg.ParseError()' '_, gerr := msg.ParseError()
        if p.InputType == livekit.IngressInput_URL_INPUT {
          gerr = errors.New("input failure in " + gstutil.SourceName(msg))
        }' \
      --replace-fail '"pipeline failure", "error", msg' '"pipeline failure", "element", gstutil.SourceName(msg)' \
      --replace-fail 'logger.Debugw(msg.String())' 'logger.Debugw(msg.Type().String())'
  '';
  postInstall = ''
    mv "$out/bin/server" "$out/bin/ingress"
    # Ingress starts each handler by name. GStreamer uses GIO for HTTPS
    # and the proxy resolver needed for HLS segment requests.
    wrapProgram "$out/bin/ingress" \
      --prefix PATH : "$out/bin" \
      --set GST_PLUGIN_SYSTEM_PATH_1_0 ${pluginPath} \
      --prefix GIO_EXTRA_MODULES : ${glib-networking}/lib/gio/modules
  '';
  # Neither command has Go tests. Check that the media elements the
  # handlers look up by name are present in the installed plugin set.
  doCheck = false;
  doInstallCheck = true;
  nativeInstallCheckInputs = [gst_all_1.gstreamer];
  installCheckPhase = ''
    "$out/bin/ingress" --version | grep -F '${final.version}'
    unset GST_PLUGIN_PATH GST_PLUGIN_PATH_1_0
    export GST_PLUGIN_SYSTEM_PATH_1_0=${pluginPath}
    export GST_REGISTRY="$TMPDIR/registry.bin"
    for element in souphttpsrc srtclientsrc hlsdemux2 flvdemux avdec_aac opusenc x264enc vp8enc; do
      gst-inspect-1.0 "$element" >/dev/null
    done
  '';
  meta = {
    description = "Publish RTMP, WHIP and URL inputs into LiveKit rooms";
    homepage = "https://github.com/livekit/ingress";
    license = lib.licenses.asl20;
    platforms = lib.platforms.linux;
    mainProgram = "ingress";
  };
})
