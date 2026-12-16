{
  lib,
  buildGoModule,
  kubernetes,
}: let
  pname = "idr-kubelet-manifests";
in
  buildGoModule {
    inherit pname;
    inherit (kubernetes) version src;
    vendorHash = null;
    # Expose the same decoder, defaults, API-reference checks and Pod UID as
    # kubelet's file source. Its public watcher logs a bad file and drops the
    # Pod. The UID depends on the path that kubelet reads the file from.
    postPatch = ''
      install -Dm644 ${./main.go} cmd/${pname}/main.go
      cat >> pkg/kubelet/config/file.go <<'GO'

      func DecodeLocalPod(node, path string, data []byte) (*v1.Pod, error) {
        // extractFromFile reads with ReadAtMost, which rejects equality too.
        if len(data) >= maxConfigLength {
          return nil, fmt.Errorf("kubelet needs a manifest smaller than %d bytes", maxConfigLength)
        }
        _, pod, err := tryDecodeSinglePod(klog.Background(), data, func(logger klog.Logger, pod *api.Pod) error {
          return applyDefaults(logger, pod, path, true, types.NodeName(node))
        })
        return pod, err
      }
      GO
    '';
    subPackages = ["cmd/${pname}"];
    env.CGO_ENABLED = 0;
    ldflags = ["-s" "-w"];
    doCheck = false;
    meta = {
      description = "Validate local Pod manifests with the kubelet file source and list their UIDs";
      platforms = lib.platforms.linux;
      mainProgram = pname;
    };
  }
