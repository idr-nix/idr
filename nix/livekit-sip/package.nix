{
  lib,
  buildGoModule,
  fetchFromGitHub,
  pkg-config,
  libopus,
  opusfile,
  soxr,
  libogg,
}:
buildGoModule (finalAttrs: {
  pname = "livekit-sip";
  version = "1.30.0";
  src = fetchFromGitHub {
    owner = "livekit";
    repo = "sip";
    tag = "v${finalAttrs.version}";
    hash = "sha256-o8yFRczALbX6X4a41pq9HCC1ris/XuAx9SJuWAy7oAQ=";
  };
  vendorHash = "sha256-lQe+YYYRQE7lnGlEitgE9Wkn4mQ/2R2E3CEBt8XG5gg=";
  postPatch = ''
    mkdir cmd/idr-livekit-sip-check
    cp ${../livekit/check.go} cmd/idr-livekit-sip-check/main.go
    cp ${./check.go} cmd/idr-livekit-sip-check/validate.go
  '';
  subPackages = ["cmd/livekit-sip" "cmd/idr-livekit-sip-check"];
  ldflags = ["-s" "-w" "-X=github.com/livekit/sip/version.Version=${finalAttrs.version}"];
  nativeBuildInputs = [pkg-config];
  buildInputs = [libopus opusfile soxr libogg];
  meta = {
    description = "Bridge SIP calls into LiveKit rooms";
    homepage = "https://github.com/livekit/sip";
    license = lib.licenses.asl20;
    platforms = lib.platforms.linux;
    mainProgram = "livekit-sip";
  };
})
