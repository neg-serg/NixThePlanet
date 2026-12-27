{ writeShellScriptBin
, makeDarwinImage
, qemu_kvm
, nix
, osx-kvm
, openCoreImage
, macosRelease ? "ventura"
, OVMF_CODE ? "${osx-kvm}/OVMF_CODE_4M.fd"
, OVMF_VARS ? "${osx-kvm}/OVMF_VARS-1920x1080.fd"
, OpenCoreBoot ? "${openCoreImage}"
, threads ? 8
, cores ? 4
, sockets ? 1
, sshListenAddr ? "127.0.0.1"
, sshPort ? 2222
, mem ? "8G"
, diskImage ? (makeDarwinImage { inherit macosRelease; })
, extraQemuFlags ? []
, createDiskImageIfNotExists ? true
, lib
}:
let
  baseImageName = "macos-${macosRelease}-base-image.qcow2";
  diskName = "macos-${macosRelease}.qcow2";
  threadsValue = if threads == null || threads == "" then 8 else threads;
in
writeShellScriptBin "run-macOS.sh" ''
  MY_OPTIONS="+ssse3,+sse4.2,+popcnt,+avx,+aes,+xsave,+xsaveopt,check"

  # In case Nix is not on the path, add it, but make it lower precedence than
  # the Nix on the path
  PATH=$PATH:${nix}/bin

  if [ ! -L ${baseImageName} ]; then
  ${if createDiskImageIfNotExists then ''
    echo 'The disk image ${baseImageName} was not found, creating it:'
    nix-store --realise ${diskImage} --add-root ${baseImageName}
  '' else ''
    echo 'The disk image ${baseImageName} was not found but we do not have the ability to create it. Please enable the services.macos-${macosRelease}.createDiskImageIfNotExists option and try again.'
    exit 1
  ''}
  fi

  if [ ! -f ${diskName} ]; then
    echo 'The disk image ${diskName} was not found, creating it:'
    ${qemu_kvm}/bin/qemu-img create -b ${baseImageName} -F qcow2 -f qcow2 ${diskName}
  fi

  if [ ! -f OVMF_VARS.fd ]; then
    cp --no-preserve=mode ${OVMF_VARS} OVMF_VARS.fd
    chmod u+w OVMF_VARS.fd
  fi

  if [ ! -f OpenCore.qcow2 ]; then
    cp --no-preserve=mode ${OpenCoreBoot} OpenCore.qcow2
    chmod u+w OpenCore.qcow2
  fi

  args=(
    -enable-kvm -m "${mem}"
    -cpu Skylake-Client,-hle,-rtm,kvm=on,vendor=GenuineIntel,+invtsc,vmware-cpuid-freq=on,"$MY_OPTIONS"
    -machine q35
    -device qemu-xhci,id=xhci
    -device usb-kbd,bus=xhci.0
    -device usb-tablet,bus=xhci.0
    -smp "${toString threadsValue}",cores="${toString cores}",sockets="${toString sockets}"
    -device isa-applesmc,osk="ourhardworkbythesewordsguardedpleasedontsteal(c)AppleComputerInc"
    -drive if=pflash,format=raw,readonly=on,file="${OVMF_CODE}"
    -drive if=pflash,format=raw,file="$PWD/OVMF_VARS.fd"
    -smbios type=2
    -device ich9-intel-hda
    -device hda-duplex
    -device ich9-ahci,id=sata
    -drive id=OpenCoreBoot,if=none,format=qcow2,file="$PWD/OpenCore.qcow2"
    -device ide-hd,bus=sata.2,drive=OpenCoreBoot
    -drive id=MacHDD,if=none,file="${diskName}",format=qcow2
    -device ide-hd,bus=sata.4,drive=MacHDD
    -netdev user,id=net0,hostfwd=tcp:${sshListenAddr}:${toString sshPort}-:22
    -device virtio-net-pci,netdev=net0,id=net0,mac=52:54:00:c9:18:27
    #-monitor stdio
    -device vmware-svga
    ${lib.concatStringsSep " " extraQemuFlags}
    "$@"
  )

  # Sometimes plugins like JACK will not be compatible with QEMU from this
  # flake, so unset LD_LIBRARY_PATH
  set -x
  unset LD_LIBRARY_PATH
  ${qemu_kvm}/bin/qemu-system-x86_64 "''${args[@]}"
''
