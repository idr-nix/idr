{
  lib,
  stdenvNoCC,
  fetchurl,
  linkFarm,
  runCommand,
  writeText,
}: let
  lock = lib.importJSON ./release.json;
  inherit (lock) version;
  arch = stdenvNoCC.hostPlatform.go.GOARCH;
  operator = fetchurl {
    url = "https://github.com/kubevirt/kubevirt/releases/download/v${version}/kubevirt-operator.yaml";
    sha256 = lock.operator;
  };
  image = name: info: let
    inherit (info.${arch}) digest size blobs;
    registry = "https://quay.io/v2/kubevirt/${name}";
    blob = kind: key: let
      sha256 = lib.removePrefix "sha256:" key;
    in {
      name = "blobs/sha256/${sha256}";
      path = fetchurl {
        inherit sha256;
        name = "kubevirt-blob";
        url = "${registry}/${kind}/${key}";
      };
    };
    layout = linkFarm "${name}-oci" ([
        (blob "manifests" digest)
        {
          name = "oci-layout";
          path = writeText "oci-layout" (builtins.toJSON {imageLayoutVersion = "1.0.0";});
        }
        {
          name = "index.json";
          path = writeText "index.json" (builtins.toJSON {
            schemaVersion = 2;
            manifests = [
              {
                inherit digest size;
                mediaType = "application/vnd.oci.image.manifest.v1+json";
              }
            ];
          });
        }
      ]
      ++ map (blob "blobs") blobs);
  in
    lib.nameValuePair "quay.io/kubevirt/${name}:${info.tag}" (runCommand "${name}-${info.tag}.tar" {} ''
      tar --mode=u+w --dereference --sort=name --owner=0 --group=0 --mtime=@1 -cf "$out" -C ${layout} oci-layout index.json blobs
    '');
  images = lib.mapAttrs' image lock.images;
in
  (linkFarm "kubevirt-images-${version}" ([
      {
        name = "kubevirt-operator.yaml";
        path = operator;
      }
    ]
    ++ lib.mapAttrsToList (ref: path: {
      name = "${baseNameOf ref}.tar";
      inherit path;
    })
    images)).overrideAttrs {
    passthru = {inherit images operator version;};
    meta.platforms = ["x86_64-linux" "aarch64-linux"];
  }
