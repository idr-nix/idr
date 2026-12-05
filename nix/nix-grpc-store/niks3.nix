# niks3 1.19.0, the first release whose cache keeps the logs of failed builds
# that nix-grpc-store 1.0 uploads, from nixpkgs' packaging of 1.18.0. Its
# uploads read the paths and logs of a chroot store under the store's root,
# as for a builder behind a daemon of modules.service.nix-daemon.
{
  niks3,
  fetchFromGitHub,
}:
niks3.overrideAttrs (finalAttrs: old: {
  version = "1.19.0";
  src = fetchFromGitHub {
    owner = "Mic92";
    repo = "niks3";
    tag = "v${finalAttrs.version}";
    hash = "sha256-shQ1apGK+oPUvQhTaMXkTlSKyFWSy34iyisqTqQPvaQ=";
  };
  vendorHash = "sha256-9o8GjSe18J5kMXMin4Nb5TfdGlzVptp0PNoWbMdVowg=";
  patches = (old.patches or []) ++ [./niks3-store-root.patch];
})
