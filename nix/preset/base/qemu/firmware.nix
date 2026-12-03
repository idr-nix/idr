{
  lib,
  stdenv,
  OVMF,
  edk2,
  fetchFromGitHub,
}:
if stdenv.hostPlatform.isAarch64
then
  (OVMF.overrideAttrs (old: {
    # EDK's module parallelism leaves large libraries such as OpenSSL serial.
    # Build one module at a time and share the allocated cores within its make.
    buildPhase = assert lib.hasInfix "-n $NIX_BUILD_CORES" old.buildPhase;
      lib.replaceStrings ["-n $NIX_BUILD_CORES"] ["-n 1"] old.buildPhase;
    preBuild =
      (old.preBuild or "")
      + ''
        export MAKEFLAGS="''${MAKEFLAGS:+$MAKEFLAGS }-j$NIX_BUILD_CORES"
      '';

    # ArmVirt omits the ATA drivers needed to boot disks on our AHCI controller.
    postPatch =
      (old.postPatch or "")
      + ''
        substituteInPlace ArmVirtPkg/ArmVirtQemu.dsc --replace-fail \
          '  MdeModulePkg/Bus/Pci/NvmExpressDxe/NvmExpressDxe.inf' \
          '  MdeModulePkg/Bus/Pci/NvmExpressDxe/NvmExpressDxe.inf
          MdeModulePkg/Bus/Pci/SataControllerDxe/SataControllerDxe.inf
          MdeModulePkg/Bus/Ata/AtaAtapiPassThru/AtaAtapiPassThru.inf
          MdeModulePkg/Bus/Ata/AtaBusDxe/AtaBusDxe.inf'
        substituteInPlace ArmVirtPkg/ArmVirtQemuFvMain.fdf.inc --replace-fail \
          '  INF MdeModulePkg/Bus/Pci/NvmExpressDxe/NvmExpressDxe.inf' \
          '  INF MdeModulePkg/Bus/Pci/NvmExpressDxe/NvmExpressDxe.inf
          INF MdeModulePkg/Bus/Pci/SataControllerDxe/SataControllerDxe.inf
          INF MdeModulePkg/Bus/Ata/AtaAtapiPassThru/AtaAtapiPassThru.inf
          INF MdeModulePkg/Bus/Ata/AtaBusDxe/AtaBusDxe.inf'
      '';
  }))
  .fd
else if stdenv.hostPlatform.isx86_64
then
  (OVMF.override {
    # OVMF 202611 skips NVMe disks with a nonzero EUI-64 when QEMU
    # advertises zero in their boot paths. See the ovmf-nvme-boot reminder.
    edk2 = edk2.overrideAttrs (final: {
      version = "202602";
      __intentionallyOverridingVersion = true;
      srcWithVendoring = fetchFromGitHub {
        owner = "tianocore";
        repo = "edk2";
        tag = "edk2-stable${final.version}";
        fetchSubmodules = true;
        hash = "sha256-TeMGpqVpXYRaeLjjg/aWHjtvfJpEfauA7Xg7dfe3XNg=";
      };
    });
  })
  .fd
else OVMF.fd
