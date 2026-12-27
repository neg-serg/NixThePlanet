{ writeScript, writeShellScript, runCommand, vncdotool, dmg2img, qemu_kvm, python311, tesseract, expect, socat, ruby, xorriso, callPackage, sshpass, openssh, lib, osx-kvm, fetchurl, xar, mtools, cpio }:
{ diskSizeBytes ? null
, macosRelease ? "ventura"
, repeatabilityTest ? false
}:
let
  releases = import ./releases.nix;
  release = releases.${macosRelease} or (throw "Unsupported macOS release '${macosRelease}'. Supported releases: ${lib.concatStringsSep ", " (builtins.attrNames releases)}");

  diskSize =
    let
      size = if diskSizeBytes == null then release.defaultDiskSizeBytes else diskSizeBytes;
    in
    if size < release.minimumDiskSizeBytes then
      throw "diskSizeBytes ${toString size} too small for macOS ${release.displayName} (minimum: ${toString release.minimumDiskSizeBytes})"
    else
      size;

  installAssistant-fetched = fetchurl {
    name = "InstallAssistant-${macosRelease}.pkg";
    url = release.installAssistantUrl;
    hash = release.installAssistantHash;
  };

  # The whole InstallAssistant.pkg is a "pkgdmg" (xar payload plus a UDIF footer);
  # startosinstall validates that footer, so the package must be copied byte-exact.
  # ISO9660 cannot store files larger than 4 GiB in a way macOS mounts reliably,
  # so split the package into chunks below 4 GiB and reassemble it in the guest.
  installAssistant-iso = runCommand "InstallAssistant-${macosRelease}.iso" {
    nativeBuildInputs = [ xorriso ];
  } ''
    mkdir -p parts
    split -b 3500000000 -d -a 2 ${installAssistant-fetched} parts/SharedSupport.dmg.part-
    cd parts
    xorriso -as mkisofs -iso-level 3 -l -J -r -V InstallAssistant -o "$out" ./*
  '';

  installAssistant-app = runCommand "InstallAssistant-${macosRelease}.app" {
    nativeBuildInputs = [ xar python311 cpio ];
  } ''
    mkdir -p extract unpacked
    (cd extract && xar -xf ${installAssistant-fetched} Payload)
    python3 ${./unpack-payload.py} extract/Payload > payload.cpio
    (cd unpacked && cpio -id --no-absolute-filenames < ../payload.cpio)
    appPath=$(find unpacked -maxdepth 2 -type d -name '*.app' | head -n 1)
    test -n "$appPath"
    mkdir -p "$out"
    cp -a "$appPath"/. "$out"/
  '';

  quickemuOpenCore = fetchurl {
    name = "quickemu-opencore-0.5.1.qcow2";
    url = "https://github.com/quickemu-project/quickemu-opencore/releases/download/v0.5.1/OpenCore.qcow2";
    hash = "sha256-czldoep2SfapsKGkTyD/bLMnTgQOPcIkjJ2dxS/wcBQ=";
  };

  openCoreImage = runCommand "OpenCore-${macosRelease}.qcow2" {
    nativeBuildInputs = [ python311 qemu_kvm mtools ];
  } ''
    cp --no-preserve=mode ${quickemuOpenCore} ./OpenCore.qcow2
    qemu-img convert -O raw ./OpenCore.qcow2 ./OpenCore.raw
    mcopy -i ./OpenCore.raw@@1M ::/EFI/OC/config.plist ./config.plist
    python3 ${./patch-opencore-config.py} ./config.plist ${lib.escapeShellArg release.productName} 5
    mcopy -o -i ./OpenCore.raw@@1M ./config.plist ::/EFI/OC/config.plist
    qemu-img convert -O qcow2 ./OpenCore.raw $out
  '';

  baseSystem-img = runCommand "BaseSystem.img" {
    nativeBuildInputs = [ python311 dmg2img qemu_kvm ];
    outputHashAlgo = "sha256";
    outputHash = release.baseSystemHash;
    outputHashMode = "recursive";
    impureEnvVars = [ "http_proxy" "https_proxy" "HTTP_PROXY" "HTTPS_PROXY" "no_proxy" "NO_PROXY" "all_proxy" "ALL_PROXY" ];
  } ''
    cp --no-preserve=mode ${osx-kvm}/fetch-macOS-v2.py .
    chmod +x ./fetch-macOS-v2.py
    patchShebangs ./fetch-macOS-v2.py
    substituteInPlace fetch-macOS-v2.py --replace 'os.get_terminal_size().columns' '80'
    ./fetch-macOS-v2.py --shortname ${release.shortName}
    dmg2img -i BaseSystem.dmg $out
  '';

  tesseractScript = writeShellScript "tesseractScript" ''
    export OMP_THREAD_LIMIT=1
    cd $(mktemp -d)
    chmod -R 0755 $(pwd)
    TEXT=""
    while true
    do
      sleep 10
      ${vncdotool}/bin/vncdo -s 127.0.0.1::5901 rcapture cap.png 0 0 1920 1080
      NEW_TEXT="$(${tesseract}/bin/tesseract cap.png stdout 2>/dev/null)"
      if [ "$TEXT" != "$NEW_TEXT" ]; then
        echo "$NEW_TEXT"
        TEXT="$NEW_TEXT"
      fi
      cp cap.png cap-$(date +%Y-%m-%dT%H:%M:%S).png
    done
  '';

  # Utilities for running against the VM
  qemuSendMouse = writeScript "qemuSendMouse" ''
    echo Sending VNC mouse click at $1,$2
    sleep 10
    ${vncdotool}/bin/vncdo --force-caps -s 127.0.0.1::5901 move "$1" "$2" pause 1 click 1
  '';
  qemuSystemReset = writeScript "qemuSystemReset" ''
    echo system_reset | ${socat}/bin/socat - unix-connect:qemu-monitor-socket
  '';
  qemuSendReturn = writeScript "qemuSendReturn" ''
    echo "sendkey ret" | ${socat}/bin/socat - unix-connect:qemu-monitor-socket
  '';
  qemuSendKeys = writeScript "qemuSendKeys" ''
    input="$1"
    cleaned_input=$(echo "$input" | sed 's/\\//g')
    echo Sending QEMU inputs for "$cleaned_input" >> qemuSendKeysLog
    sleep 10
    ${ruby}/bin/ruby ${./sendkeys} "$cleaned_input" | ${socat}/bin/socat - unix-connect:qemu-monitor-socket
  '';
  vncdoWrapper = writeScript "vncdoWrapper" ''
    echo Sending VNC inputs for $1
    sleep 10
    ${vncdotool}/bin/vncdo --force-caps -s 127.0.0.1::5901 "''${@:2}"
  '';
  powerOffWrapper = writeScript "powerOffWrapper" ''
    attempts=0
    while ! ${openssh}/bin/ssh-keyscan -p 2222 127.0.0.1 >/dev/null 2>&1
    do
      attempts=$((attempts + 1))
      if [ "$attempts" -ge 100 ]; then
        echo "SSH did not become ready in the guest"
        exit 1
      fi
      sleep 3
      echo SSH Not Ready
    done
    ${sshpass}/bin/sshpass -p admin ${openssh}/bin/ssh -T -o StrictHostKeyChecking=no -p 2222 admin@127.0.0.1 'set -e; killall -9 Terminal KeyboardSetupAssistant; while pgrep Terminal KeyboardSetupAssistant; do echo "Waiting for Terminal/KeyboardAssistant to die"; done; sleep 10; echo "admin" | sudo -S shutdown -h now'
    ssh_exit_code=$?
    if [ "$ssh_exit_code" == 255 ]; then
      echo "macOS terminated the SSH connection uncleanly on shutdown, ignoring..."
      echo "What a terrible operating system..."
      exit 0
    fi
  '';
  mouseJiggler = writeScript "mouseJiggler" ''
    while true
    do
      sleep $((RANDOM % (240 - 120 + 1) + 120))
      randomX=$((RANDOM % (1920 - 1910 + 1) + 1910))
      randomY=$((RANDOM % (1080 - 1070 + 1) + 1070))
      echo -e mouse_move $randomX $randomY | ${socat}/bin/socat - unix-connect:qemu-monitor-socket
    done
  '';

  # Expect scripts treat the first < as a special char, so need escapes like \\<
  expectScript = let
    sendUser = text: ''send_user "\n### NixThePlanet: ${text} ###\n"'';
    venturaSetupSteps = ''
      ${sendUser "Select Your Country or Region"}
      expect "Select Your Country or Region"
      exec ${qemuSendKeys} "united states<delay><shift-tab><delay><spc>"

      ${sendUser "Written and Spoken Languages"}
      expect "Written and Spoken Languages"
      exec ${qemuSendKeys} "\\<shift-tab><delay><spc>"

      ${sendUser "Accessibility"}
      expect "Accessibility"
      exec ${qemuSendKeys} "\\<shift-tab><delay><spc>"

      ${sendUser "How Do You Connect?"}
      expect "How Do You Connect?"
      exec ${qemuSendMouse} 815 480
      exec sleep 10
      exec ${qemuSendMouse} 1330 820

      ${sendUser "Your Mac isn't connected to the internet"}
      expect "Your Mac isn't connected to"
      exec ${qemuSendMouse} 1020 640

      ${sendUser "Data & Privacy"}
      expect "Data & Privacy"
      exec ${qemuSendKeys} "\\<shift-tab><delay><spc>"

      ${sendUser "Migration Assistant"}
      expect "Migration Assistant"
      exec ${qemuSendKeys} "\\<tab><delay><tab><delay><tab><delay><spc>"

      ${sendUser "Terms and Conditions"}
      expect "Terms and Conditions"
      exec ${qemuSendKeys} "\\<shift-tab><delay><spc>"

      ${sendUser "I have read and agree to the macOS Software License Agreement."}
      expect "Software License"
      exec ${qemuSendKeys} "\\<tab><delay><spc>"

      ${sendUser "Create a Computer Account"}
      expect "Create a Computer Account"
      exec ${qemuSendKeys} "\\<delay>admin<delay><tab><delay>admin<delay><tab><delay>admin<delay><tab><delay>admin<delay><tab><delay><tab><delay><tab><delay><spc>"

      ${sendUser "Enable Location Services"}
      expect {
        "Enable Location Services" {}
        "account creation failed" {
          puts "###############################################################"
          puts "            ACCOUNT CREATION FAILED IN macOS VM"
          puts "            Perhaps the VM is too slow? Try again."
          puts "###############################################################"
          exit 1
        }
      }
      exec ${qemuSendKeys} "\\<shift-tab><delay><spc>"

      ${sendUser "Are you sure you don't want to use Location Services?"}
      expect "Are you sure you don't want to"
      exec ${qemuSendKeys} "\\<tab><delay><spc>"

      ${sendUser "Select Your Time Zone"}
      expect "Select Your Time Zone"
      exec ${qemuSendKeys} "\\<tab><delay>UTC<delay><kp_enter><delay><shift-tab><delay><spc>"

      ${sendUser "Analytics"}
      expect "Analytics"
      exec ${qemuSendKeys} "\\<tab><delay><spc><delay><shift-tab><delay><spc>"

      ${sendUser "Screen Time"}
      ${sendUser "Waiting for iCloud status check to appear"}
      expect -timeout 10 "iCloud Status"
      expect "Screen Time"
      ${sendUser "Waiting for iCloud status check to disappear"}
      expect -re "^(?!.*Checking iCloud status).*$"
      exec ${qemuSendKeys} "\\<tab><delay><spc>"

      ${sendUser "Choose Your Look"}
      expect "Choose Your Look"
      exec ${qemuSendKeys} "\\<shift-tab><delay><spc>"

      ${sendUser "Setting up SSH"}
      expect "Keyboard Setup Assistant"
      expect "Finder"
      exec ${qemuSendMouse} 400 1035
      expect "App Store"
      exec ${qemuSendKeys} "terminal"
      expect "Terminal"
      exec ${qemuSendKeys} "\\<kp_enter>"
      expect "80x24"
      exec ${qemuSendKeys} "sudo sh -ec 'launchctl load -w /System/Library/LaunchDaemons/ssh.plist; while ! ssh-keyscan 127.0.0.1; do echo SSH Not Ready; done'<kp_enter>"
      expect "Password"
      exec ${qemuSendKeys} "admin<kp_enter>"
    '';
    tahoeSetupSteps = ''
      ${sendUser "Select Your Country or Region"}
      expect "Select Your Country or Region"
      exec sleep 5
      exec ${qemuSendReturn}
      exec ${qemuSendKeys} "united states<delay><shift-tab><delay><spc>"

      ${sendUser "Transfer Your Data"}
      expect "Transfer Your Data"
      exec ${qemuSendMouse} 742 713
      exec ${qemuSendMouse} 1279 800

      ${sendUser "Written and Spoken Languages"}
      expect "Written and Spoken Languages"
      exec ${qemuSendMouse} 1279 800

      ${sendUser "Accessibility"}
      expect "Accessibility"
      exec ${qemuSendMouse} 1279 800

      ${sendUser "How Do You Connect?"}
      expect "How Do You Connect?"
      exec ${qemuSendMouse} 815 480
      exec ${qemuSendMouse} 1279 800
      exec ${qemuSendMouse} 1017 610

      ${sendUser "Data & Privacy"}
      expect "Data & Privacy"
      exec ${qemuSendMouse} 1279 800

      ${sendUser "Create a Mac Account"}
      expect "Create a Mac Account"
      exec ${qemuSendMouse} 956 501
      exec ${qemuSendKeys} "admin<tab><delay><tab>admin<tab>admin"
      exec ${qemuSendMouse} 1279 800

      ${sendUser "Terms and Conditions"}
      expect "Terms and Conditions"
      exec ${qemuSendMouse} 1278 800
      exec ${qemuSendMouse} 1017 610

      ${sendUser "Enable Location Services"}
      expect "Enable Location Services"
      exec ${qemuSendMouse} 1279 800
      exec ${qemuSendMouse} 958 579

      ${sendUser "Select Your Time Zone"}
      expect "Select Your Time Zone"
      exec ${qemuSendMouse} 1279 800

      ${sendUser "Analytics"}
      expect "Analytics"
      exec ${qemuSendMouse} 1279 800

      ${sendUser "Screen Time"}
      expect "Screen Time"
      exec ${qemuSendMouse} 1133 800

      ${sendUser "FileVault"}
      expect "Your Mac is Ready for FileVault"
      exec ${qemuSendMouse} 1133 800
      exec ${qemuSendMouse} 1017 610

      ${sendUser "Choose Your Look"}
      expect "Choose Your Look"
      exec ${qemuSendMouse} 1279 800

      ${sendUser "Update Mac Automatically"}
      expect "Update Mac Automatically"
      exec ${qemuSendMouse} 1278 800
      exec sleep 15
      exec ${qemuSystemReset}

      ${sendUser "Login screen"}
      exec sleep 90
      exec ${qemuSendKeys} "admin<kp_enter>"

      ${sendUser "Keyboard Setup Assistant"}
      exec sleep 20
      exec ${qemuSendMouse} 1133 818

      ${sendUser "Desktop ready, opening Spotlight"}
      exec sleep 5
      exec ${qemuSendKeys} "\\<meta_l-spc>"
      exec ${qemuSendKeys} "terminal<delay><kp_enter>"
      exec sleep 12
      exec ${qemuSendKeys} "sudo sh -ec 'launchctl load -w /System/Library/LaunchDaemons/ssh.plist; while ! ssh-keyscan 127.0.0.1; do echo SSH Not Ready; done'<kp_enter>"
      exec sleep 8
      exec ${qemuSendKeys} "admin<kp_enter>"
    '';
  in writeScript "expect.sh" ''
    #!${expect}/bin/expect -f
    set debug 2
    set log_user 1
    set timeout -1
    exp_internal 0

    spawn ${tesseractScript}
    expect "Continue"
    exec ${qemuSendKeys} "\\<shift-meta_l-t>"
    exec sleep 5
    exec ${qemuSendKeys} "sh /Volumes/run_offline/run_offline.sh<kp_enter>"

    ${if macosRelease == "tahoe" then tahoeSetupSteps else venturaSetupSteps}

    ${sendUser "OMG DID IT WORK???!!!!"}
    exit 0
  '';

  runInVm = runCommand "mac_hdd_ng.qcow2" {
    passthru = rec {
      makeRunScript = args: callPackage ./run.nix ({ inherit macosRelease openCoreImage; } // args);
      runScript = makeRunScript {};
    };
    buildInputs = [ qemu_kvm xorriso ];
    # __impure = true; # set __impure = true; if debugging and want to connect via VNC during the build
  } ''
    set -x
    cp -r --no-preserve=mode ${osx-kvm} ./osx-kvm
    cp -r --no-preserve=mode ${./osx-kvm-additions}/* ./osx-kvm
    cd ./osx-kvm

    rm -f OpenCore/OpenCore.qcow2
    cp --no-preserve=mode ${openCoreImage} OpenCore/OpenCore.qcow2
    chmod u+w OpenCore/OpenCore.qcow2 OVMF_VARS-1920x1080.fd

    substituteInPlace scripts/run_offline.sh \
      --replace '__DISK_SIZE_BYTES__' '${toString diskSize}' \
      --replace '__APP_NAME__' '${release.appName}' \
      --replace '__SHARED_SUPPORT_SIZE__' '${toString release.sharedSupportSize}'
    substituteInPlace OpenCore-Boot.sh OpenCore-Boot2.sh \
      --replace '__RTC_BASE__' '${release.rtcBase}'

    mkdir -p offline-iso appstage
    cp scripts/run_offline.sh offline-iso/run_offline.sh
    mkdir -p "appstage/${release.appName}"
    cp -a ${installAssistant-app}/. "appstage/${release.appName}/"
    tar -cf offline-iso/installer-app.tar -C appstage "${release.appName}"
    chmod -R u+w appstage
    rm -rf appstage
    xorriso -as mkisofs -iso-level 3 -l -J -R -V run_offline -o run_offline.iso offline-iso

    qemu-img create -f qcow2 -b ${baseSystem-img} -F raw ./BaseSystem.qcow2
    ln -s ${installAssistant-iso} ./InstallAssistant.iso
    qemu-img create -f qcow2 ./mac_hdd_ng.qcow2 ${toString diskSize}

    cleanup() {
      kill ${openCoreBootPID:-} ${expectPID:-} ${mouseJigglerPID:-} 2>/dev/null || true
    }
    trap cleanup EXIT

    # Stage 1 installs macOS to the hard drive from the InstallAssistant media
    rm -f qemu-monitor-socket
    sh ./OpenCore-Boot.sh &
    openCoreBootPID=$!
    timeout 5400 ${expectScript} &
    expectPID=$!
    ${mouseJiggler} &
    mouseJigglerPID=$!
    while kill -0 $openCoreBootPID 2>/dev/null; do
      if ! kill -0 $expectPID 2>/dev/null; then
        echo "The expect script exited during stage 1"
        wait $expectPID || true
        exit 1
      fi
      sleep 5
    done
    wait $openCoreBootPID || true

    # Stage 2 continues the installation without the installer media attached,
    # necessary because OpenCore boot ordering is wrong when using Virtio
    rm -f qemu-monitor-socket
    sh ./OpenCore-Boot2.sh &
    openCoreBootPID=$!
    if ! wait $expectPID; then
      echo "The expect script failed"
      exit 1
    fi
    ${powerOffWrapper}
    wait $openCoreBootPID || true
    kill $mouseJigglerPID 2>/dev/null || true

    ${lib.optionalString repeatabilityTest "echo makeDarwinImage succeeded > $out; exit 0"}
    mv mac_hdd_ng.qcow2 $out
  '';
in runInVm
