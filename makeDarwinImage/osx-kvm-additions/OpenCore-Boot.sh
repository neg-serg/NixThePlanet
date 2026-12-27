#!/usr/bin/env bash
# Stage 1: boot the macOS Base System recovery with the offline installer media.

MY_OPTIONS="+ssse3,+sse4.2,+popcnt,+avx,+aes,+xsave,+xsaveopt,check"

ALLOCATED_RAM="8192" # MiB
CPU_SOCKETS="1"
CPU_CORES="4"
CPU_THREADS="8"

REPO_PATH="."
OVMF_DIR="."

args=(
  -enable-kvm -m "$ALLOCATED_RAM"
  -cpu Skylake-Client,-hle,-rtm,kvm=on,vendor=GenuineIntel,+invtsc,vmware-cpuid-freq=on,"$MY_OPTIONS"
  -machine q35
  -monitor unix:qemu-monitor-socket,server,nowait
  -device qemu-xhci,id=xhci
  -device usb-kbd,bus=xhci.0
  -device usb-tablet,bus=xhci.0
  -smp "$CPU_THREADS",cores="$CPU_CORES",sockets="$CPU_SOCKETS"
  -device isa-applesmc,osk="ourhardworkbythesewordsguardedpleasedontsteal(c)AppleComputerInc"
  -drive if=pflash,format=raw,readonly=on,file="$REPO_PATH/$OVMF_DIR/OVMF_CODE_4M.fd"
  -drive if=pflash,format=raw,file="$REPO_PATH/$OVMF_DIR/OVMF_VARS-1920x1080.fd"
  -smbios type=2
  -device ich9-intel-hda -device hda-duplex
  -device ich9-ahci,id=sata
  -drive id=OpenCoreBoot,if=none,format=qcow2,file="$REPO_PATH/OpenCore/OpenCore.qcow2"
  -device ide-hd,bus=sata.2,drive=OpenCoreBoot
  -drive id=InstallMedia,if=none,file="$REPO_PATH/BaseSystem.qcow2",format=qcow2
  -device ide-hd,bus=sata.3,drive=InstallMedia
  -drive id=MacHDD,if=none,file="$REPO_PATH/mac_hdd_ng.qcow2",format=qcow2
  -device ide-hd,bus=sata.4,drive=MacHDD
  -drive id=run_offline,if=none,media=cdrom,file="$REPO_PATH/run_offline.iso",format=raw,readonly=on
  -device ide-cd,bus=sata.0,drive=run_offline
  -drive id=InstallAssistant,if=none,media=cdrom,file="$REPO_PATH/InstallAssistant.iso",format=raw,readonly=on
  -device ide-cd,bus=sata.1,drive=InstallAssistant
  -nic none
  -device vmware-svga
  -vnc 127.0.0.1:1
  -rtc base=__RTC_BASE__
  -no-reboot
)

qemu-system-x86_64 "${args[@]}"
