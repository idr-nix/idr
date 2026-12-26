{livekit}:
livekit.overrideAttrs (final: previous: {
  version = "1.14.1";
  src = previous.src.override {
    rev = "v${final.version}";
    hash = "sha256-SyrFOr1cy+d5JTgPfxPlt2It/OqQuEtV40Qd+LUWwF8=";
  };
  vendorHash = "sha256-4GoEE1NUD7e7P1MpO4VPUXTsAhJ1TdmK+DVJiI/GgPU=";
})
