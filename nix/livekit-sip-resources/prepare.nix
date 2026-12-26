{livekit}:
# Compile against the exact protocol revision vendored by this server.
livekit.overrideAttrs {
  pname = "idr-livekit-sip-prepare";
  inherit (livekit) goModules;
  subPackages = ["cmd/idr-livekit-sip-prepare"];
  preBuild = ''
    mkdir -p cmd/idr-livekit-sip-prepare
    cp ${./prepare.go} cmd/idr-livekit-sip-prepare/main.go
  '';
  postInstall = "";
  meta =
    livekit.meta
    // {
      description = "Validate and normalize declarative LiveKit SIP configuration";
      mainProgram = "idr-livekit-sip-prepare";
    };
}
