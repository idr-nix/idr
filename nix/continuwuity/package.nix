{
  matrix-continuwuity,
  fetchFromGitea,
  runCommand,
  rustPlatform,
}: let
  repository = {
    domain = "forgejo.ellis.link";
    owner = "continuwuation";
    repo = "continuwuity";
  };
  snapshot = rev: hash: fetchFromGitea (repository // {inherit rev hash;});
  # A pull request's diff changes with each push. Pin its merge base and
  # head instead. The release uses ring and its Ruma needs unstable-msc4310
  # for RTC events. Keep both while applying the backports.
  backport = name: base: head:
    runCommand "continuwuity-${name}.patch" {} ''
      ln -s ${base} a
      ln -s ${head} b
      diff -U1 -rN -x docs -I unstable-msc4310 a b > "$out" || test $? = 1
    '';
  package = matrix-continuwuity.overrideAttrs (final: _: {
    version = "26.11.1";
    src = fetchFromGitea (repository
      // {
        tag = "v${final.version}";
        hash = "sha256-PLWzKJOYW1p9UcGWM8sxf2F7H7TIsIbz8ZKmB2f7yV8=";
      });
    patches = [
      (backport "2583-delayed-events"
        (snapshot "2f356eaa912bf3c3304463725174492cadfacf45" "sha256-dtZnU4xsFmQgFOrZW2xvQk/eSkDueUBI9FkkEG/3cMs=")
        (snapshot "3e598a6f71d2ffbdf35d8c88aaa9e4f6c00a2c61" "sha256-QkZFEODmXzNSYv87jLK3VRD0lijhvC06bbEij+7cdTw="))
      (backport "2671-livekit"
        (snapshot "e7894d67e187d0b6868f46220fa763d97f2c4a2f" "sha256-oeXGPjp0Jf696l5plo3Sh4NpSDEh5ak4XZXNzXJTFhE=")
        (snapshot "dfcb4a22dc067411a610f18a34ba62ea9f6ca4b0" "sha256-OI44+vfbgH96p5zpvmBGQWUdcAH1e4IvwkaVrNcYbik="))
      ./delayed-events.patch
      ./matrix-rtc.patch
      ./appservices.patch
      ./oidc.patch
      ./media.patch
      ./display.patch
    ];
    patchFlags = ["-p1" "-F0"];
    # The LiveKit backport changes Cargo.lock in the service crate.
    cargoHash = "sha256-bYhi2JtiYegmvxjFS6vvMIV0XgEalUCwgrGPBAQGXJ0=";
    cargoDeps = rustPlatform.fetchCargoVendor {
      inherit (final) pname version src patches patchFlags;
      hash = final.cargoHash;
    };
  });
in
  package
  // {
    # nix-update's reverse-patch probe fetches the new Cargo dependencies
    # with the previous hash, before updating it.
    forUpdate = package // {patches = [];};
  }
