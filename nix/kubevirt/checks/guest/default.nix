{pkgs}: let
  inherit (pkgs.linuxPackages) kernel;
  modules = [
    "drivers/virtio/virtio_ring"
    "drivers/virtio/virtio"
    "drivers/virtio/virtio_pci_legacy_dev"
    "drivers/virtio/virtio_pci_modern_dev"
    "drivers/virtio/virtio_pci"
    "drivers/block/virtio_blk"
    "net/core/failover"
    "drivers/net/net_failover"
    "drivers/net/virtio_net"
  ];
  mod = path: let
    name = baseNameOf path;
    src = "${kernel.modules}/lib/modules/${kernel.modDirVersion}/kernel/${path}.ko.xz";
  in {
    object = pkgs.runCommand "${name}.ko" {} ''${pkgs.xz}/bin/xz -dc ${src} > "$out"'';
    symlink = "/drivers/${name}.ko";
  };
  ramdisk = pkgs.makeInitrd {
    name = "kv-virtio-initrd";
    contents =
      map mod modules
      ++ [
        {
          object = pkgs.busybox;
          suffix = "/bin/busybox";
          symlink = "/init";
        }
        {
          object = pkgs.busybox;
          suffix = "/bin";
          symlink = "/bin";
        }
        {
          object = pkgs.writeText "inittab" ''
            ::sysinit:/bin/busybox mount -t devtmpfs devtmpfs /dev
            ::sysinit:/bin/busybox mount -t proc proc /proc
            ::sysinit:/bin/busybox mount -t sysfs sysfs /sys
            ::sysinit:/bin/busybox cat /proc/cmdline
            ::sysinit:/bin/busybox lspci
            ${pkgs.lib.concatMapStringsSep "\n" (n: "::sysinit:/bin/busybox insmod /drivers/${baseNameOf n}.ko") modules}
            ::sysinit:/bin/busybox sleep 1
            ::sysinit:/bin/busybox echo DISK-BEFORE
            ::sysinit:/bin/busybox dd if=/dev/vda bs=37 count=1
            ::sysinit:/bin/busybox echo BOOT-ID
            ::sysinit:/bin/busybox cat /proc/sys/kernel/random/boot_id
            ::sysinit:/bin/busybox dd if=/proc/sys/kernel/random/boot_id of=/dev/vda bs=512 count=1 conv=fsync
            ::sysinit:/bin/busybox sh -c "ip link set lo up; ip link set eth0 up; ip addr add 10.0.2.2/24 dev eth0; ip route add default via 10.0.2.1"
            ::sysinit:/bin/busybox sh -c "mkdir -p /www; cp /proc/sys/kernel/random/boot_id /www/index.html"
            ::respawn:/bin/busybox httpd -f -p 80 -h /www
            ::respawn:/bin/busybox nc -lk -p 7 -e /bin/busybox cat
            ::sysinit:/bin/busybox echo GUEST-USERSPACE-READY
            ::respawn:/bin/busybox sh -c "sleep 5; echo ALIVE; cat /proc/sys/kernel/random/boot_id; dd if=/dev/vda bs=36 count=1 2>/dev/null; echo; test -b /dev/vdb && echo VDB && dd if=/dev/vdb bs=36 count=1 2>/dev/null; echo"
          '';
          symlink = "/etc/inittab";
        }
      ];
  };
in
  pkgs.dockerTools.buildImage {
    name = "local.test/guest";
    tag = "v1";
    compressor = "none";
    copyToRoot = [
      (pkgs.runCommand "kv-guest-boot" {} ''
        mkdir -p "$out/boot"
        cp ${kernel}/bzImage ${ramdisk}/initrd "$out/boot/"
      '')
      pkgs.busybox
    ];
    # For the Pods that reach a guest as its clients.
    config.Entrypoint = ["/bin/sleep" "86400"];
  }
