#!/usr/bin/env bash
set -ex

# Keep the recovery display awake while the unattended install runs.
pmset -a displaysleep 0 sleep 0 >/dev/null 2>&1 || true
caffeinate -dimsu -t 86400 >/dev/null 2>&1 &

diskToErase=""
maxSize=0
for disk in $(diskutil list | sed -n 's@^/dev/\(disk[0-9][0-9]*\) (.*physical.*):@\1@p'); do
  size=$(diskutil info -plist "/dev/$disk" | awk '/<key>TotalSize<\/key>/{getline; gsub(/[^0-9]/,""); print; exit}')
  [ -n "$size" ] || continue
  if [ "$size" -gt "$maxSize" ]; then
    maxSize="$size"
    diskToErase="$disk"
  fi
done
echo "diskToErase=$diskToErase (size $maxSize)"
if [ -z "$diskToErase" ] || [ "$maxSize" -lt $((__DISK_SIZE_BYTES__ - 1048576)) ]; then
  echo "Failed to find target disk of size __DISK_SIZE_BYTES__ bytes"
  exit 1
fi

# Make osinstallersetupd's online verification calls fail fast instead of hanging.
for d in swscan.apple.com swcdn.apple.com swdist.apple.com swquery.apple.com \
  gs.apple.com gsa.apple.com gdmf.apple.com mesu.apple.com xp.apple.com \
  albert.apple.com captive.apple.com deviceservices-external.apple.com \
  identity.apple.com ppq.apple.com crl.apple.com ocsp.apple.com \
  ocsp2.apple.com valid.apple.com; do
  echo "127.0.0.1 $d" >> /etc/hosts
done

free_kb() {
  df -k /Volumes/macOS 2>/dev/null | awk 'NR==2 {print $4}'
}

stop_installer() {
  cd /
  [ -n "${SOI_PID:-}" ] && kill -9 "$SOI_PID" 2>/dev/null || true
  pkill -9 -f startosinstall 2>/dev/null || true
  pkill -9 -f osinstallersetupd 2>/dev/null || true
  pkill -9 -f osishelperd 2>/dev/null || true
  diskutil unmount force /Volumes/macOS 2>/dev/null || true
  sleep 3
}

rebuild_and_start() {
  cd /
  diskutil unmount force /Volumes/macOS 2>/dev/null || true
  diskutil eraseDisk APFS "macOS" GPT "/dev/$diskToErase"
  for _ in $(seq 1 30); do
    [ -d /Volumes/macOS ] && break
    sleep 1
  done
  cd /Volumes/macOS
  rm -rf "private/tmp/__APP_NAME__"
  mkdir -p private/tmp
  tar -xf /Volumes/run_offline/installer-app.tar -C private/tmp
  cd "private/tmp/__APP_NAME__"
  mkdir -p Contents/SharedSupport
  sharedSupportFile="Contents/SharedSupport/SharedSupport.dmg"
  rm -f "$sharedSupportFile"
  if ls /Volumes/InstallAssistant/SharedSupport.dmg.part-* >/dev/null 2>&1; then
    for part in /Volumes/InstallAssistant/SharedSupport.dmg.part-*; do
      cat "$part" >> "$sharedSupportFile"
    done
  elif [ -f /Volumes/InstallAssistant/SharedSupport.dmg ]; then
    cp -R /Volumes/InstallAssistant/SharedSupport.dmg "$sharedSupportFile"
  else
    cp -R /Volumes/InstallAssistant/InstallAssistant.pkg "$sharedSupportFile"
  fi

  expectedSize=__SHARED_SUPPORT_SIZE__
  if [ "$expectedSize" -ne 0 ]; then
    actualSize=$(stat -f%z "$sharedSupportFile")
    if [ "$actualSize" -ne "$expectedSize" ]; then
      echo "Unexpected SharedSupport.dmg size: $actualSize (expected $expectedSize)"
      exit 1
    fi
  fi
  chmod 0644 "$sharedSupportFile"
  chown root:wheel "$sharedSupportFile" 2>/dev/null || true
  chflags -h norestricted "$sharedSupportFile" 2>/dev/null || true
  tail -c 512 "$sharedSupportFile" | grep -q koly || {
    echo "SharedSupport.dmg has no UDIF koly footer"
    exit 1
  }

  ./Contents/Resources/startosinstall \
    --agreetolicense --nointeraction --rebootdelay 5 --volume /Volumes/macOS &
  SOI_PID=$!
}

attempt=0
while [ "$attempt" -lt 10 ]; do
  attempt=$((attempt + 1))
  echo "startosinstall attempt $attempt"
  rebuild_and_start
  last=$(free_kb)
  stalled=0
  elapsed=0
  while kill -0 "$SOI_PID" 2>/dev/null; do
    sleep 30
    elapsed=$((elapsed + 30))
    now=$(free_kb)
    if [ "$now" = "$last" ]; then
      stalled=$((stalled + 30))
    else
      stalled=0
      last=$now
    fi
    stallLimit=240
    if tail -n 40 /var/log/install.log 2>/dev/null | grep -q "Validating integrity of extracted contents"; then
      # Hashing the extracted 18 GiB payload can be slow on virtual disks.
      stallLimit=600
    fi
    if [ "$stalled" -ge "$stallLimit" ] || [ "$elapsed" -ge 900 ]; then
      echo "prepare too slow (stalled=${stalled}s elapsed=${elapsed}s limit=${stallLimit}s), killing to retry"
      stop_installer
      break
    fi
  done
  wait "$SOI_PID" 2>/dev/null || true
  echo "startosinstall attempt $attempt ended without rebooting"
  sleep 3
done

echo "startosinstall did not complete after $attempt attempts"
exit 1
