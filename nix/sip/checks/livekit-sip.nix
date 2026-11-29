# LiveKit's SIP service, which nixpkgs does not have, as the application in
# sip-gateway.
{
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
  version = "1.24.0";
  src = fetchFromGitHub {
    owner = "livekit";
    repo = "sip";
    tag = "v${finalAttrs.version}";
    hash = "sha256-h2YyjMVGuMSqWGV15YelNXzxDUIFGVSsB2muZ3LFIa8=";
  };
  vendorHash = "sha256-sXafK+yGB6gUwfSC7vvnAOy5+MaL88+MoW+13DWV1T4=";
  subPackages = ["cmd/livekit-sip"];
  nativeBuildInputs = [pkg-config];
  buildInputs = [libopus opusfile soxr libogg];
  doCheck = false;
  meta.mainProgram = "livekit-sip";
})
