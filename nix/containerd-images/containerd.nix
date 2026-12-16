{containerd}:
containerd.overrideAttrs (old: {
  # fsview treats the final mount as the whole image. A Nix package may
  # be a single file, and even a directory is the wrong root for /etc/group.
  # Use containerd's normal read-only mount fallback for submounts.
  postPatch =
    (old.postPatch or "")
    + ''
      substituteInPlace internal/fsview/mount.go \
        --replace-fail 'return resolveMount(m[len(m)-1], m[:len(m)-1])' \
          'if m[len(m)-1].Target != "" {
            return nil, errdefs.ErrNotImplemented
          }
          return resolveMount(m[len(m)-1], m[:len(m)-1])'
    '';
})
