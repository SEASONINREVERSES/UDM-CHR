#!/data/data/com.termux/files/usr/bin/bash
# udm.sh - single-file Arch Linux ARM chroot desktop installer (Termux + KernelSU, S23)
# Stages: host prep -> image -> extract -> base/DE -> session script -> AUR -> GPU (Turnip) -> LLVM check
# Creates launchers: udm-start, udm-root.   Flags: --de NAME  --no-gpu  --no-aur
# Revision v4+: fixed upstream URLs, fakeroot-tcp stage-2 cleanbuild, Turnip release query/sha256, X11 mount order, GPU probe,
#               apt_refresh retry, apex-domain ALARM download, http chroot mirrorlist.
set -u
set +x
TERMUX_PREFIX=/data/data/com.termux/files/usr
UDM_DIR="${UDM_DIR:-$HOME/.udm}"
# Launchers use this fixed state directory. Reject rather than silently misroute.
[ "$(id -u)" -eq 0 ] || [ "$UDM_DIR" = "$HOME/.udm" ] || {
  printf '%s\n' '[!] Custom UDM_DIR is not supported by these launchers.' >&2; exit 1;
}

die()  { echo -e "\e[1;41m[!] $*\e[0m" >&2; exit 1; }
warn() { echo -e "\e[1;33m[~] $*\e[0m" >&2; }
info() { echo -e "\e[1;36m[*] $*\e[0m"; }

de_table() {
  case "$1" in
    plasma)        DE_PKGS="plasma-meta plasma-x11-session konsole dolphin openbox"; DE_START=startplasma-x11;;
    xfce)          DE_PKGS="xfce4 xfce4-goodies";                DE_START=startxfce4;;
    mate)          DE_PKGS="mate mate-extra";                    DE_START=mate-session;;
    lxqt)          DE_PKGS="lxqt openbox breeze-icons";          DE_START=startlxqt;;
    enlightenment) DE_PKGS="enlightenment terminology";          DE_START=enlightenment_start;;
    openbox)       DE_PKGS="openbox tint2 obconf xterm pcmanfm"; DE_START=openbox-session;;
    *) return 1;;
  esac
}

###############################################################################
# Shared library (sourced by installer + launchers). Single source of truth.
###############################################################################
write_lib() {
cat > "$UDM_DIR/lib.sh" <<'LIB_EOF'
UDM_BASE=/data/local/mld-native
CHROOT_MNT=$UDM_BASE/arch-fs
IMAGE_FILE=$UDM_BASE/arch-s23.img
TERMUX_PREFIX=/data/data/com.termux/files/usr
TX_TMP=$TERMUX_PREFIX/tmp
CH_EXTRA="${CH_EXTRA:-}"

udm_env() { unset LD_PRELOAD; export PATH=$TERMUX_PREFIX/bin:/system/bin:/system/xbin:/sbin:$PATH; }
is_mounted() { grep -qF " ${1%/} " /proc/mounts; }

# Match Termux's SELinux label so the loop device can read the image (non-fatal).
udm_label() {
  local ctx
  chcon --reference="$TERMUX_PREFIX/var" "$IMAGE_FILE" 2>/dev/null && return 0
  ctx=$(ls -dZ "$TERMUX_PREFIX/var" 2>/dev/null | awk '{print $1}')
  if [ -n "$ctx" ] && chcon "$ctx" "$IMAGE_FILE" 2>/dev/null; then return 0; fi
  echo "[~] could not relabel image (continuing)"; return 0
}

udm_mount_root() {
  is_mounted "$CHROOT_MNT" && return 0
  [ -f "$IMAGE_FILE" ] || { echo "[!] Image missing - run udm.sh"; return 1; }
  mkdir -p "$CHROOT_MNT"; udm_label
  local L MP LOOP_DEV N STRIDE i fsck_rc=0
  for L in $(losetup -j "$IMAGE_FILE" 2>/dev/null | cut -d: -f1); do
    MP=$(grep "^$L " /proc/mounts | head -1 | cut -d' ' -f2)
    if [ -n "$MP" ]; then echo "[!] image already attached via $L, mounted at $MP - refusing double mount"; return 1; fi
    losetup -d "$L" 2>/dev/null || true
  done
  # Never mount after an uncorrected filesystem error. 0=clean, 1=corrected.
  command -v e2fsck >/dev/null 2>&1 || { echo '[!] e2fsck missing'; return 1; }
  e2fsck -p "$IMAGE_FILE" || fsck_rc=$?
  case "$fsck_rc" in 0|1) ;; *) echo "[!] e2fsck returned $fsck_rc; image left unmounted"; return 1;; esac
  LOOP_DEV=$(losetup -f) || { echo "[!] no free loop device"; return 1; }
  N=${LOOP_DEV##*loop}
  if [ ! -b "$LOOP_DEV" ] && [ -b "/dev/block/loop$N" ]; then
    ln -sf "/dev/block/loop$N" "$LOOP_DEV" 2>/dev/null || LOOP_DEV="/dev/block/loop$N"
  fi
  for i in 1 2 3 4 5; do [ -b "$LOOP_DEV" ] && break; sleep 1; done
  if [ ! -b "$LOOP_DEV" ]; then
    STRIDE=$((0x$(stat -c %T /dev/block/loop1 2>/dev/null || echo 1))); [ "$STRIDE" -gt 0 ] || STRIDE=1
    mknod "$LOOP_DEV" b 7 $((N * STRIDE)) || { echo "[!] mknod failed"; return 1; }
  fi
  losetup "$LOOP_DEV" "$IMAGE_FILE" || { echo "[!] losetup failed"; return 1; }
  mount -t ext4 -o rw,suid,dev,exec,noatime "$LOOP_DEV" "$CHROOT_MNT" || { losetup -d "$LOOP_DEV"; echo "[!] mount failed"; return 1; }
}

udm_mount_pseudo() {
  local M=$CHROOT_MNT tx_owner
  mkdir -p "$M"/{dev,proc,sys,tmp} || return 1
  chmod 1777 "$M/tmp" || return 1
  is_mounted "$M/proc" || mount -t proc proc "$M/proc" || return 1
  if ! is_mounted "$M/sys"; then
    mount -t sysfs -o ro sysfs "$M/sys" 2>/dev/null || mount --bind /sys "$M/sys" || return 1
  fi
  if ! is_mounted "$M/dev"; then
    mount --bind /dev "$M/dev" || return 1
    mount --make-rprivate "$M/dev" || { echo '[!] Cannot privatize /dev bind; stopping'; return 1; }
  fi
  # This bind still exposes host devices; chroot is not a security boundary.
  mkdir -p "$M/dev/pts" "$M/dev/shm" || return 1
  is_mounted "$M/dev/pts" || mount --bind /dev/pts "$M/dev/pts" || return 1
  is_mounted "$M/dev/shm" || mount -t tmpfs -o size=256M,mode=1777 tmpfs "$M/dev/shm" || return 1
  mkdir -p "$TX_TMP/.X11-unix" "$M/tmp/.X11-unix" || return 1
  tx_owner=$(stat -c '%u:%g' "$TX_TMP" 2>/dev/null || true)
  [ -n "$tx_owner" ] && chown "$tx_owner" "$TX_TMP/.X11-unix" 2>/dev/null || true
  chmod 1777 "$TX_TMP/.X11-unix" "$M/tmp/.X11-unix" || return 1
  is_mounted "$M/tmp/.X11-unix" || mount --bind "$TX_TMP/.X11-unix" "$M/tmp/.X11-unix" || return 1
  chmod 666 /dev/kgsl-3d0 2>/dev/null || true
}

udm_mount_all() { udm_mount_root && udm_mount_pseudo; }

# Stop processes whose root or cwd is inside the chroot, never this shell or its ancestors.
udm_kill_chroot() {
  local sig p r c pid skip=" $$ " q=$$
  while [ "${q:-0}" -gt 1 ]; do
    q=$(awk '/^PPid:/{print $2}' "/proc/$q/status" 2>/dev/null) || break
    [ -n "$q" ] && skip="$skip$q "
  done
  for sig in TERM KILL; do
    for p in /proc/[0-9]*; do
      pid=${p#/proc/}
      case "$skip" in *" $pid "*) continue;; esac
      r=$(readlink "$p/root" 2>/dev/null || true)
      c=$(readlink "$p/cwd" 2>/dev/null || true)
      case "$r" in "$CHROOT_MNT"|"$CHROOT_MNT"/*) kill -"$sig" "$pid" 2>/dev/null; continue;; esac
      case "$c" in "$CHROOT_MNT"|"$CHROOT_MNT"/*) kill -"$sig" "$pid" 2>/dev/null;; esac
    done
    sleep 1
  done
  return 0
}

udm_umount_all() {
  local m L
  udm_kill_chroot
  sync
  for m in tmp/.X11-unix dev/shm dev/pts dev sys proc; do
    if is_mounted "$CHROOT_MNT/$m"; then
      umount "$CHROOT_MNT/$m" || { echo "[!] Busy mount: $CHROOT_MNT/$m; loop retained"; return 1; }
    fi
  done
  if is_mounted "$CHROOT_MNT"; then
    umount "$CHROOT_MNT" || { echo '[!] Root mount busy; loop retained'; return 1; }
  fi
  for L in $(losetup -j "$IMAGE_FILE" 2>/dev/null | cut -d: -f1); do
    losetup -d "$L" || return 1
  done
  return 0
}

# Run a command string inside the chroot as root (clean env).
udm_ch() {
  env -i HOME=/root TERM="${TERM:-xterm}" LANG=C.UTF-8 \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/bin:/usr/sbin $CH_EXTRA \
    "$(command -v chroot)" "$CHROOT_MNT" /bin/bash -c "$1"
}
LIB_EOF
}

###############################################################################
# Launchers (post-install scripts - generated, not nested installers)
###############################################################################
write_launchers() {
local BIN="$TERMUX_PREFIX/bin"

cat > "$BIN/udm-start" <<'START_EOF'
#!/data/data/com.termux/files/usr/bin/bash
# udm-start: mount chroot, start PulseAudio + Termux:X11, enter desktop.  --stop = tear down.
[ "$(id -u)" -eq 0 ] && { echo "[!] Run as normal Termux user, not root."; exit 1; }
UDM_DIR="$HOME/.udm"; LIB="$UDM_DIR/lib.sh"
[ -f "$LIB" ] || { echo "[!] $LIB missing - run udm.sh"; exit 1; }
. "$LIB"
command -v sudo >/dev/null 2>&1 || { echo "[!] sudo missing: pkg install tsu"; exit 1; }
exec > >(tee -a "$HOME/arch_ignition.log") 2>&1
ROOTRUN() { sudo env -u LD_PRELOAD UDM_LIB="$LIB" bash -c ". \"\$UDM_LIB\"; udm_env; $1"; }

if [ "${1:-}" = "--stop" ]; then
  pkill -f termux.x11.CmdEntryPoint 2>/dev/null; pulseaudio --kill 2>/dev/null
  ROOTRUN udm_umount_all || { echo '[!] Shutdown incomplete; mounts or loop retained.'; exit 1; }
  command -v termux-wake-unlock >/dev/null 2>&1 && termux-wake-unlock
  echo "[*] Stopped and unmounted."; exit 0
fi

echo -e "\e[1;32m UDM: IGNITION \e[0m"
command -v termux-wake-lock >/dev/null 2>&1 && termux-wake-lock
echo "[*] Disarming Phantom Process Killer."
sudo /system/bin/device_config set_sync_disabled_for_tests persistent 2>/dev/null || true
sudo /system/bin/device_config put activity_manager max_phantom_processes 2147483647 2>/dev/null || true
sudo /system/bin/settings put global settings_enable_monitor_phantom_procs false 2>/dev/null || true

echo "[*] Purging stale X11/Pulse state."
pkill -f termux.x11.CmdEntryPoint 2>/dev/null; killall -9 termux-x11 2>/dev/null
pulseaudio --kill 2>/dev/null; sleep 1
ROOTRUN 'rm -f "$TX_TMP"/.X*-lock "$TX_TMP"/.X11-unix/* 2>/dev/null || true'

pulseaudio --start --load="module-native-protocol-tcp auth-ip-acl=127.0.0.1 auth-anonymous=1" --exit-idle-time=-1
sleep 1
pactl list short sinks 2>/dev/null | grep -vq auto_null || pactl load-module module-sles-sink >/dev/null 2>&1 || true

echo "[*] Igniting Termux:X11."
am start -n com.termux.x11/com.termux.x11.MainActivity >/dev/null 2>&1
sleep 2
env TMPDIR="$TX_TMP" XDG_RUNTIME_DIR="$TX_TMP" termux-x11 :0 -ac &
OK=0
for i in $(seq 1 15); do
  if [ -e "$TX_TMP/.X11-unix/X0" ]; then chmod 1777 "$TX_TMP/.X11-unix" 2>/dev/null; chmod 777 "$TX_TMP/.X11-unix/X0" 2>/dev/null; OK=1; break; fi
  sleep 1
done
[ "$OK" -eq 1 ] || { echo -e "\e[1;41m[!] X0 socket never appeared (is the Termux:X11 app installed?)\e[0m"; exit 1; }

ROOTRUN udm_mount_all || { echo "[!] mount failed"; exit 1; }
ROOTRUN '[ -e "$CHROOT_MNT/tmp/.X11-unix/X0" ] || { umount "$CHROOT_MNT/tmp/.X11-unix" 2>/dev/null || true; mount --bind "$TX_TMP/.X11-unix" "$CHROOT_MNT/tmp/.X11-unix"; }'
ROOTRUN '[ -x "$CHROOT_MNT/usr/bin/dbus-run-session" ] && [ -x "$CHROOT_MNT/usr/bin/su" ] && [ -x "$CHROOT_MNT/usr/local/bin/udm-session" ]' \
  || { echo "[!] Chroot not fully installed - re-run udm.sh"; exit 1; }

echo -e "\e[1;32m[*] Entering desktop session.\e[0m"
sudo env -i HOME=/root TERM="${TERM:-xterm}" PATH=/usr/local/sbin:/usr/local/bin:/usr/bin:/usr/sbin \
  "$(command -v chroot)" "$CHROOT_MNT" /usr/bin/su - linuxuser -c /usr/local/bin/udm-session
echo "[*] Session ended. Mounts left active; 'udm-start --stop' to unmount."
START_EOF

cat > "$BIN/udm-root" <<'ROOTSH_EOF'
#!/data/data/com.termux/files/usr/bin/bash
# udm-root: root shell in the Arch chroot (or one-shot: udm-root "pacman -Syu")
if [ "$(id -u)" -ne 0 ]; then
  exec sudo env -u LD_PRELOAD HOME_TX="$HOME" bash "$(realpath "$0")" "$@"
fi
LIB="${HOME_TX:-$HOME}/.udm/lib.sh"
[ -f "$LIB" ] || { echo "[!] $LIB missing - run udm.sh"; exit 1; }
. "$LIB"; udm_env
udm_mount_all || exit 1
grep -q nameserver "$CHROOT_MNT/etc/resolv.conf" 2>/dev/null || \
  printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$CHROOT_MNT/etc/resolv.conf"
echo -e "\e[1;41m[ROOT] Entering Arch chroot. Type 'exit' to leave.\e[0m"
CMD=(/bin/bash -l); [ $# -gt 0 ] && CMD=(/bin/bash -lc "$*")
exec env -i HOME=/root TERM="${TERM:-xterm}" LANG=C.UTF-8 \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/bin:/usr/sbin \
  "$(command -v chroot)" "$CHROOT_MNT" "${CMD[@]}"
ROOTSH_EOF

chmod 755 "$BIN/udm-start" "$BIN/udm-root"
bash -n "$BIN/udm-start" && bash -n "$BIN/udm-root" && bash -n "$UDM_DIR/lib.sh"
}

###############################################################################
# USER PHASE
###############################################################################
user_phase() {
  [ "$(id -u)" -ne 0 ] || die "Run as normal Termux user, not tsu/root."
  if [ -z "$DE" ]; then
    echo -e "\e[1;36mSelect a desktop environment:\e[0m"
    echo "  1) plasma  2) xfce (recommended)  3) mate  4) lxqt  5) enlightenment  6) openbox"
    if [ -t 0 ]; then read -rp "Choice [2]: " n; else n=2; fi
    case "${n:-2}" in 1) DE=plasma;; 2) DE=xfce;; 3) DE=mate;; 4) DE=lxqt;; 5) DE=enlightenment;; 6) DE=openbox;; *) die "Invalid choice";; esac
  fi
  de_table "$DE" || die "Unknown DE: $DE"
  info "Desktop: $DE"

  export DEBIAN_FRONTEND=noninteractive
  local APT="apt-get -y -o Dpkg::Options::=--force-confold"
  # Third-party repos (e.g. TUR) can briefly serve mismatched indexes: retry, then continue non-fatally.
  apt_refresh() {
    local i
    for i in 1 2 3; do
      $APT update && return 0
      sleep 3
    done
    warn "apt update reported errors (a third-party repo index?); continuing with available indexes"
    return 0
  }
  apt_refresh
  $APT install x11-repo root-repo || die "Termux repo setup failed"
  apt_refresh
  $APT upgrade || warn "apt upgrade incomplete; continuing"
  $APT install tsu curl wget libarchive e2fsprogs util-linux coreutils psmisc procps gzip pulseaudio termux-x11-nightly termux-am \
    || die "Termux package install failed"
  for c in sudo curl bsdtar mke2fs e2fsck losetup truncate gzip md5sum sha256sum; do command -v "$c" >/dev/null || die "missing $c"; done

  info "Checking root (approve the KernelSU prompt for Termux if shown)..."
  [ "$(sudo id -u 2>/dev/null)" = "0" ] || die "Root unavailable. Grant Termux superuser in KernelSU."
  sudo /system/bin/pm path com.termux.x11 >/dev/null 2>&1 || warn "Termux:X11 Android app not detected - install it before running udm-start."

  local SELF; SELF=$(realpath "$0" 2>/dev/null || true)
  { [ -n "$SELF" ] && [ -f "$SELF" ]; } || die "Save the script to a file and run it (not piped)."
  bash -n "$SELF" || die "installer failed bash -n syntax check"
  mkdir -p "$UDM_DIR" || die 'cannot create state directory'
  chmod 700 "$UDM_DIR" || die 'cannot secure state directory'
  # Save the override before sudo: never pass it as an env command argument.
  if [ -n "${UDM_PASS:-}" ]; then
    case "$UDM_PASS" in *:*|*$'\n'*|*$'\r'*) die 'UDM_PASS must not contain colon or line breaks';; esac
    ( umask 077; printf '%s' "$UDM_PASS" > "$UDM_DIR/linuxuser.pass" ) || die 'cannot save password'
    chmod 600 "$UDM_DIR/linuxuser.pass" || die 'cannot secure password file'
  fi
  unset UDM_PASS
  [ "$SELF" -ef "$UDM_DIR/install.sh" ] || cp "$SELF" "$UDM_DIR/install.sh" || die "cannot copy installer to $UDM_DIR"
  write_lib && write_launchers || die 'cannot generate library or launchers (or generated script failed bash -n)'
  info "Launchers created: udm-start, udm-root"

  exec sudo env -u LD_PRELOAD UDM_DIR="$UDM_DIR" UDM_DE="$DE" UDM_GPU="$GPU" UDM_AUR="$AUR" \
    TERMUX_GID="$(id -g)" TERM="${TERM:-xterm}" \
    TURNIP_URL="${TURNIP_URL:-}" bash "$UDM_DIR/install.sh" --root
}

###############################################################################
# ROOT PHASE
###############################################################################
udm_pass() {   # Override already saved by the Termux phase; otherwise reuse/generate.
  local f="$UDM_DIR/linuxuser.pass"
  if [ ! -s "$f" ]; then
    ( umask 077; LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 16 > "$f" ) || return 1
  fi
  chmod 600 "$f" || return 1
  chown "$(stat -c %u "$UDM_DIR"):$(stat -c %g "$UDM_DIR")" "$f" || return 1
  [ -s "$f" ] || return 1
  cat "$f"
}

stage_image() {
  mkdir -p "$UDM_BASE" "$CHROOT_MNT"
  if [ ! -f "$IMAGE_FILE" ]; then
    local FREE_KB; FREE_KB=$(df -Pk /data | awk 'NR==2 {print $4}')
    [ "${FREE_KB:-0}" -ge 18874368 ] || die "Need ~18GB free on /data (have ${FREE_KB:-?} KB)"
    rm -f "$IMAGE_FILE.tmp"
    truncate -s 16G "$IMAGE_FILE.tmp" \
      && { mke2fs -t ext4 -F -m 0 -O ^orphan_file -E lazy_itable_init=1,lazy_journal_init=1,nodiscard -L udm-arch "$IMAGE_FILE.tmp" >/dev/null 2>&1 \
           || mke2fs -t ext4 -F -m 0 -L udm-arch "$IMAGE_FILE.tmp"; } \
      && mv "$IMAGE_FILE.tmp" "$IMAGE_FILE" || { rm -f "$IMAGE_FILE.tmp"; die "image creation failed"; }
  fi
  udm_mount_root || die "could not mount image"
}

stage_extract() {
  local M=$CHROOT_MNT TARBALL=$UDM_BASE/ArchLinuxARM-aarch64-latest.tar.gz
  # Apex domain: os.* and mirror.* subdomains present certificates without matching names.
  local URL_PRIMARY=https://archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz
  local URL_FALLBACK=http://os.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz
  local URL="$URL_PRIMARY" MD5="" rc=0 f
  [ -f "$M/root/.udm-extracted" ] && { rm -f "$TARBALL"; return 0; }

  MD5=$(curl -fsSL --retry 3 "$URL_PRIMARY.md5" 2>/dev/null | awk '{print $1}')
  if [ -z "$MD5" ]; then
    MD5=$(curl -fsSL --retry 3 "$URL_FALLBACK.md5" 2>/dev/null | awk '{print $1}')
    [ -n "$MD5" ] && URL="$URL_FALLBACK"
  fi

  # Skip download if an existing tarball already matches the remote MD5.
  if [ -f "$TARBALL" ] && [ -n "$MD5" ] && [ "$(md5sum "$TARBALL" | awk '{print $1}')" = "$MD5" ]; then
    info "Existing tarball matches remote md5 ($MD5)"
  else
    curl -fL -# -C - --retry 5 --retry-delay 3 -o "$TARBALL" "$URL" || rc=$?
    # HTTP 416 (curl exit 22/33 on a completed or rolled-over file) or mirror failure: retry clean.
    if [ "$rc" -ne 0 ] || { [ -n "$MD5" ] && [ "$(md5sum "$TARBALL" 2>/dev/null | awk '{print $1}')" != "$MD5" ]; }; then
      warn "Resume incomplete or archive rolled over (rc=$rc); retrying clean download..."
      rm -f "$TARBALL"
      curl -fL -# --retry 5 --retry-delay 3 -o "$TARBALL" "$URL" \
        || curl -fL -# --retry 5 --retry-delay 3 -o "$TARBALL" "$URL_FALLBACK" \
        || die "Download failed."
    fi
  fi

  if [ -n "$MD5" ]; then
    [ "$(md5sum "$TARBALL" | awk '{print $1}')" = "$MD5" ] || { rm -f "$TARBALL"; die "md5 mismatch; archive deleted. Re-run."; }
    info "Tarball md5 OK ($MD5)"
  else
    [ "${UDM_SKIP_MD5:-0}" = 1 ] || die "could not fetch .md5. Re-run, or set UDM_SKIP_MD5=1 to accept the risk."
    warn "checksum verification skipped by UDM_SKIP_MD5=1"
  fi
  gzip -t "$TARBALL" || { rm -f "$TARBALL"; die "Tarball corrupt; deleted. Re-run."; }
  # Fail closed: any tar error aborts and no marker is written (re-run re-extracts over the tree).
  bsdtar -xpf "$TARBALL" --numeric-owner --no-xattrs -C "$M" \
    || die "extraction failed (tar error). Image contents are incomplete; re-run."
  for f in usr/bin/bash usr/bin/pacman usr/bin/su etc/pacman.conf; do [ -e "$M/$f" ] || die "extraction incomplete: $f missing"; done
  mkdir -p "$M/root" && touch "$M/root/.udm-extracted" || die "cannot write extraction marker"
  rm -f "$TARBALL"
}

stage_prep() {
  local M=$CHROOT_MNT HN TZN
  udm_mount_pseudo || die "pseudo-filesystem mounts failed"
  rm -f "$M/etc/resolv.conf"
  printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$M/etc/resolv.conf" || die "cannot write resolv.conf"
  # ALARM mirror certs lack matching names: force http (pacman still verifies package signatures). Idempotent.
  if [ -f "$M/etc/pacman.d/mirrorlist" ]; then
    sed -i 's|https://\([A-Za-z0-9.-]*archlinuxarm\.org\)|http://\1|g' "$M/etc/pacman.d/mirrorlist" \
      || warn "could not rewrite mirrorlist to http"
  fi
  TZN=$(getprop persist.sys.timezone 2>/dev/null)
  [ -n "$TZN" ] && [ -e "$M/usr/share/zoneinfo/$TZN" ] || TZN=America/Los_Angeles
  ln -sf "/usr/share/zoneinfo/$TZN" "$M/etc/localtime"
  printf 'DE=%s\nDE_PKGS="%s"\nDE_START=%s\n' "$DE" "$DE_PKGS" "$DE_START" > "$M/etc/mld-desktop" || die "cannot write /etc/mld-desktop"
  HN=$(cat /proc/sys/kernel/hostname 2>/dev/null); HN=${HN:-localhost}
  grep -q "$HN" "$M/etc/hosts" 2>/dev/null || printf '127.0.0.1 localhost %s\n::1 localhost\n' "$HN" >> "$M/etc/hosts"
}

stage_base() {
  if [ "$(cat "$CHROOT_MNT/root/.udm-base-done" 2>/dev/null)" = "$DE" ]; then
    info "Base already installed for $DE; skipping package upgrades/password reset"
    return 0
  fi
  if grep -qE '^[[:space:]]*IgnorePkg[[:space:]]*=' "$CHROOT_MNT/etc/pacman.conf"; then
    die "Mesa pins (IgnorePkg) are active but no base marker for '$DE' exists. If this is an existing working install, run: udm-root 'echo $DE > /root/.udm-base-done' and re-run. Otherwise review pins before upgrading."
  fi
  info "Base system + $DE"
  ( umask 077; udm_pass > "$CHROOT_MNT/root/.udm-pass" ) || die 'cannot prepare password'
  chmod 600 "$CHROOT_MNT/root/.udm-pass" || die 'cannot secure temporary password'
cat > "$CHROOT_MNT/root/udm-base.sh" <<'BASE_EOF'
#!/bin/bash
set -ex
. /etc/mld-desktop
export LANG=C.UTF-8
trap 'rm -f /root/.udm-pass' EXIT
PV=$(pacman -V | grep -o 'v[0-9]\+' | head -1 | tr -d v)
sed -i 's/^DownloadUser/#DownloadUser/; s/^CheckSpace/#CheckSpace/' /etc/pacman.conf
if [ "${PV:-0}" -ge 7 ] && ! grep -q '^DisableSandbox' /etc/pacman.conf; then   # no Landlock on this kernel
  sed -i '/^\[options\]/a DisableSandbox' /etc/pacman.conf
fi
pacman-key --init
pacman-key --populate archlinuxarm || true
# A chroot never boots its own kernel: drop kernel + firmware BEFORE pacman -Syu to avoid 500MB+ downloads.
for p in linux-aarch64 linux-aarch64-headers linux-firmware linux-firmware-whence; do
  if pacman -Q "$p" >/dev/null 2>&1; then pacman -Rns --noconfirm "$p" || echo "[~] kept $p (still required)"; fi
done
pacman -Syu --noconfirm --ignore linux-aarch64 --ignore linux-aarch64-headers
pacman -S --noconfirm --needed sudo nano git wget curl dbus xorg-server xorg-xinit xorg-xset xorg-xrdb \
  vulkan-icd-loader vulkan-tools mesa-utils jq pulseaudio pulseaudio-alsa ttf-dejavu
# Point all chroot libpulse clients at Termux PulseAudio and disable in-chroot daemon autospawn.
if [ -f /etc/pulse/client.conf ]; then
  sed -i 's/^[;[:space:]]*autospawn[[:space:]]*=.*/autospawn = no/; s/^[;[:space:]]*default-server[[:space:]]*=.*/default-server = tcp:127.0.0.1/' /etc/pulse/client.conf
  grep -q '^autospawn = no' /etc/pulse/client.conf || printf '\nautospawn = no\ndefault-server = tcp:127.0.0.1\n' >> /etc/pulse/client.conf
fi
rm -f /etc/xdg/autostart/pulseaudio.desktop 2>/dev/null || true
# DE packages: verify availability (package or group) first; skip unavailable extras with a warning.
OKPKGS=""
for p in $DE_PKGS; do
  if pacman -Si "$p" >/dev/null 2>&1 || pacman -Sg "$p" 2>/dev/null | grep -q .; then OKPKGS="$OKPKGS $p"
  else echo "[~] UNAVAILABLE in repos, skipped: $p"; fi
done
[ -n "$OKPKGS" ] || { echo "[!] no desktop packages available"; exit 1; }
pacman -S --noconfirm --needed $OKPKGS
command -v "$DE_START" >/dev/null || { echo "[!] $DE_START missing after install"; exit 1; }
pacman -S --noconfirm --needed glmark2 || true
gpgconf --homedir /etc/pacman.d/gnupg --kill all 2>/dev/null || true

for g in video audio input render wheel; do getent group $g >/dev/null || groupadd $g; done
getent group inet >/dev/null      || groupadd -g 3003 inet      || groupadd inet
getent group everybody >/dev/null || groupadd -g 9997 everybody || groupadd everybody
if [ -n "${TERMUX_GID:-}" ] && ! getent group "$TERMUX_GID" >/dev/null; then groupadd -g "$TERMUX_GID" termuxgroup || true; fi
id -u alpm >/dev/null 2>&1 && usermod -aG inet alpm 2>/dev/null || true
id -u linuxuser >/dev/null 2>&1 || useradd -m -s /bin/bash linuxuser
usermod -aG wheel,video,audio,input,render,inet,everybody linuxuser
set +x
PASS=$(cat /root/.udm-pass) || exit 1
[ -n "$PASS" ] || { echo '[!] Empty password file'; exit 1; }
case "$PASS" in *:*|*$'\n'*|*$'\r'*) echo '[!] Invalid password format'; exit 1;; esac
printf 'linuxuser:%s\n' "$PASS" | chpasswd
unset PASS
rm -f /root/.udm-pass
set -x
echo "linuxuser ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/linuxuser
chmod 440 /etc/sudoers.d/linuxuser
visudo -cf /etc/sudoers.d/linuxuser
chown -R linuxuser:linuxuser /home/linuxuser; chmod 755 /home /home/linuxuser
BASE_EOF
  udm_ch "bash -n /root/udm-base.sh" || die 'generated udm-base.sh failed syntax check'
  if ! udm_ch "bash /root/udm-base.sh"; then
    rm -f "$CHROOT_MNT/root/.udm-pass"
    die 'Base install failed; no completion marker written. Review install.log, then re-run.'
  fi
  printf '%s\n' "$DE" > "$CHROOT_MNT/root/.udm-base-done" || die 'cannot save base marker'
}

stage_session() {
cat > "$CHROOT_MNT/usr/local/bin/udm-session" <<'SESS_EOF'
#!/bin/bash
# Runs as linuxuser inside chroot (via su -). GPU auto-detect: Turnip+Zink, else llvmpipe.
export DISPLAY=:0 PULSE_SERVER=tcp:127.0.0.1 LANG=C.UTF-8 LC_ALL=C.UTF-8 XDG_SESSION_TYPE=x11
export XDG_RUNTIME_DIR=/tmp/runtime-linuxuser; mkdir -p "$XDG_RUNTIME_DIR"; chmod 700 "$XDG_RUNTIME_DIR"
GLX_LOG="$XDG_RUNTIME_DIR/glx.log"
. /etc/mld-desktop
soft() { export LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=llvmpipe QT_QUICK_BACKEND=software; }
if ls /usr/share/vulkan/icd.d/freedreno_icd*.json >/dev/null 2>&1 && [ -r /dev/kgsl-3d0 ]; then
  export MESA_LOADER_DRIVER_OVERRIDE=zink GALLIUM_DRIVER=zink TU_DEBUG=noconform ZINK_DESCRIPTORS=lazy \
         MESA_GL_VERSION_OVERRIDE=4.6 MESA_VK_WSI_DEBUG=sw
  if glxinfo -B >"$GLX_LOG" 2>&1 && grep -q "Accelerated: yes" "$GLX_LOG" && ! grep -qiE "OpenGL renderer string:.*(llvmpipe|softpipe)" "$GLX_LOG"; then
    echo "[GPU] Turnip + Zink"
  else
    echo "[GPU] Zink probe FAILED (see $GLX_LOG) - llvmpipe"
    unset MESA_LOADER_DRIVER_OVERRIDE MESA_GL_VERSION_OVERRIDE; soft
  fi
else
  echo "[GPU] No Turnip ICD - llvmpipe"; soft
fi
export __GLX_VENDOR_LIBRARY_NAME=mesa
[ "$DE" = plasma ] && export KDEWM=openbox
cd ~; xset s off -dpms 2>/dev/null || true
command -v "$DE_START" >/dev/null || { echo "[!] $DE_START not installed in chroot"; exit 1; }
exec dbus-run-session -- "$DE_START"
SESS_EOF
  chmod 755 "$CHROOT_MNT/usr/local/bin/udm-session" || die "cannot chmod udm-session"
  bash -n "$CHROOT_MNT/usr/local/bin/udm-session" || die "udm-session failed syntax check"
}

stage_aur() {   # fakeroot-tcp + yay + pamac. Non-fatal. Runs BEFORE the pinned Turnip Mesa.
  [ "${UDM_AUR:-1}" = 1 ] || { info "AUR stage skipped"; return 0; }
  [ ! -f "$CHROOT_MNT/root/.udm-aur-done" ] || { info 'AUR stage already completed'; return 0; }
  if grep -qE '^[[:space:]]*IgnorePkg[[:space:]]*=' "$CHROOT_MNT/etc/pacman.conf"; then
    warn 'AUR retry skipped: package pins active. Review Mesa/LLVM before upgrading.'
    return 1
  fi
  info "AUR bootstrap (fakeroot-tcp, yay, pamac) - slow, builds from source"
  warn "fakeroot-tcp bootstrap uses --skipchecksums/--skippgpcheck (version is rewritten to a Debian tarball); AUR builds run PKGBUILDs unreviewed."
cat > "$CHROOT_MNT/root/udm-aur.sh" <<'AUR_EOF'
#!/bin/bash
set -e
echo -900 > /proc/self/oom_score_adj || true
U="su - linuxuser -c"
pacman -Syu --noconfirm --needed --ignore linux-aarch64 --ignore linux-aarch64-headers base-devel git po4a

deps_for() {   # install repo deps of /tmp/$1 as root (excluding checkdepends since --nocheck is used)
  local d miss pkgs src
  src=$($U "cd /tmp/$1 && makepkg --printsrcinfo") || return 1
  d=$(printf '%s\n' "$src" | awk -F' = ' '/^\t(make)?depends(_aarch64)? = /{print $2}')
  [ -n "$d" ] || return 0
  miss=$(pacman -T $d || true)
  if [ -n "$miss" ]; then
    pkgs=$(printf '%s\n' "$miss" | sed 's/[<>=].*//' | tr '\n' ' ')
    pacman -S --noconfirm --needed --asdeps $pkgs || return 1
  fi
}
pkgfiles() {   # echo built package files for $1, excluding signatures and debug split packages
  local f
  for f in /tmp/"$1"/*.pkg.tar.*; do
    [ -f "$f" ] && [[ "$f" != *.sig ]] && [[ "$f" != *-debug-*.pkg.tar.* ]] && echo "$f"
  done
}
build_aur() {  # build_aur <pkg>
  local p=$1
  local -a packages
  $U "rm -rf /tmp/$p && git clone https://aur.archlinux.org/$p.git /tmp/$p" || return 1
  deps_for "$p" || return 1
  $U "cd /tmp/$p && MAKEFLAGS=-j2 makepkg -Cf --nocheck --noconfirm" || return 1
  mapfile -t packages < <(pkgfiles "$p")
  [ "${#packages[@]}" -gt 0 ] || return 1
  pacman -U --noconfirm "${packages[@]}" || return 1
}

echo "[*] fakeroot-tcp (Android kernel has no SysV IPC)"
if ! pacman -Q fakeroot-tcp >/dev/null 2>&1; then
  $U "rm -rf /tmp/fakeroot-tcp && git clone https://aur.archlinux.org/fakeroot-tcp.git /tmp/fakeroot-tcp"
  $U 'cd /tmp/fakeroot-tcp
      v=$(curl -fsSL https://deb.debian.org/debian/pool/main/f/fakeroot/ 2>/dev/null | grep -oE "fakeroot_1\.[0-9.]+\.orig\.tar\.gz" | sed "s/fakeroot_//;s/\.orig\.tar\.gz//" | sort -V | tail -1 || true)
      if [ -n "$v" ]; then
        echo "[*] Using Debian pool fakeroot $v"
        sed -i "s/^pkgver=.*/pkgver=$v/;s/^pkgrel=.*/pkgrel=1/;s|http://ftp.debian.org/debian/pool/main/f/fakeroot/|https://deb.debian.org/debian/pool/main/f/fakeroot/|g" PKGBUILD
      else
        echo "[*] Using Debian snapshot fallback for fakeroot 1.38.1"
        sed -i "s/^pkgver=.*/pkgver=1.38.1/;s/^pkgrel=.*/pkgrel=1/;s|http://ftp.debian.org/debian/pool/main/f/fakeroot/|https://snapshot.debian.org/archive/debian/20260523T070025Z/pool/main/f/fakeroot/|g" PKGBUILD
      fi'
  deps_for fakeroot-tcp
  $U 'set -e; cd /tmp/fakeroot-tcp && makepkg -o --noconfirm --skipchecksums --skippgpcheck
      cd src/fakeroot*/ && { [ -x ./bootstrap ] && ./bootstrap || autoreconf -fi; }
      ./configure --prefix=/opt/fakeroot-tcp --libdir=/opt/fakeroot-tcp/lib --with-ipc=tcp --disable-static
      make -j2'
  make -C /tmp/fakeroot-tcp/src/fakeroot*/ install
  chown -R linuxuser:linuxuser /tmp/fakeroot-tcp
  # Stage 2 MUST use -Cf (cleanbuild) so scripts/fakeroot is regenerated with --prefix=/usr instead of /opt/fakeroot-tcp.
  $U 'set -e; export PATH=/opt/fakeroot-tcp/bin:$PATH
      fakeroot -- id -u | grep -qx 0 || { echo "[!] stage-1 fakeroot broken"; exit 1; }
      cd /tmp/fakeroot-tcp && makepkg -Cf --nocheck --noconfirm --skipchecksums --skippgpcheck'
  mapfile -t FK < <(pkgfiles fakeroot-tcp)
  [ "${#FK[@]}" -gt 0 ] || { echo "[!] no fakeroot-tcp package built"; exit 1; }
  if pacman -Q fakeroot >/dev/null 2>&1; then pacman -Rdd --noconfirm fakeroot; fi
  pacman -U --noconfirm "${FK[@]}"
  rm -rf /opt/fakeroot-tcp
fi
$U 'fakeroot -- id -u' | grep -qx 0 || { echo "[!] fakeroot-tcp not working"; exit 1; }
echo "[OK] fakeroot-tcp works"

echo "[*] yay"
if ! command -v yay >/dev/null 2>&1 || ! $U 'yay --version >/dev/null 2>&1'; then
  if ! build_aur yay-bin || ! $U 'yay --version >/dev/null 2>&1'; then
    echo "[~] yay-bin unavailable or libalpm mismatch; building yay from source..."
    pacman -Rns --noconfirm yay-bin 2>/dev/null || true
    build_aur yay || exit 1
  fi
fi

echo "[*] libpamac-aur & pamac-aur (optional GUI package manager)"
if ! pacman -Q pamac-aur >/dev/null 2>&1; then
  if pacman -Q libpamac-aur >/dev/null 2>&1 || build_aur libpamac-aur; then
    build_aur pamac-aur || echo "[~] pamac-aur build failed (continuing with yay)"
  else
    echo "[~] libpamac-aur build failed due to upstream libalpm lag (continuing with yay)"
  fi
fi

pacman -Q fakeroot-tcp && $U 'yay --version >/dev/null 2>&1' || exit 1
$U 'sudo -n true' || exit 1
echo '[OK] AUR bootstrap and sudo checks passed'
AUR_EOF
  udm_ch "bash -n /root/udm-aur.sh" || { warn 'generated udm-aur.sh failed syntax check'; return 1; }
  udm_ch "bash /root/udm-aur.sh" || { warn 'AUR stage failed; review install.log, then re-run udm.sh to retry.'; return 1; }
  touch "$CHROOT_MNT/root/.udm-aur-done" || return 1
  rm -rf "$CHROOT_MNT"/tmp/{fakeroot-tcp,yay-bin,yay,libpamac-aur,pamac-aur} 2>/dev/null
  return 0
}

stage_gpu() {   # Turnip (KGSL) Mesa for Adreno 740. Non-fatal. Pacman packages only.
  [ "${UDM_GPU:-1}" = 1 ] || { info "GPU stage skipped"; return 0; }
  [ -e /dev/kgsl-3d0 ] || { warn "/dev/kgsl-3d0 not found; skipping Turnip"; return 0; }
  [ ! -f "$CHROOT_MNT/root/.udm-gpu-done" ] || { info "Turnip already installed"; return 0; }
  info "Turnip (KGSL) installer"
  local R=$CHROOT_MNT/root URL DIGEST="" PKGS P REPO="lfdevs/mesa-for-android-container"
  rm -rf "$R/mesa.tar" "$R/mesa-x" "$R/rel.json"
  URL="${TURNIP_URL:-}"
  if [ -z "$URL" ]; then
    # Query recent releases (not just /latest) because standalone turnip-* releases do not contain *_archlinux_arm64.tar.
    curl -fsSL --retry 3 "https://api.github.com/repos/$REPO/releases?per_page=10" -o "$R/rel.json" || { warn "GitHub API failed"; return 1; }
    URL=$(udm_ch "jq -r '[.[].assets[] | select(.name | test(\"_archlinux_arm64\\\\.tar(\\\\.[a-z0-9]+)?$\"))][0].browser_download_url // empty' /root/rel.json")
    DIGEST=$(udm_ch "jq -r '[.[].assets[] | select(.name | test(\"_archlinux_arm64\\\\.tar(\\\\.[a-z0-9]+)?$\"))][0].digest // empty' /root/rel.json" | sed 's/^sha256://')
    [ -n "$URL" ] || { warn "No *_archlinux_arm64.tar asset in recent releases:"; udm_ch "jq -r '.[].assets[].name' /root/rel.json"; return 1; }
  fi
  curl -fL --retry 5 -o "$R/mesa.tar" "$URL" || { warn "Turnip download failed"; return 1; }
  if [ -n "$DIGEST" ] && [ "$DIGEST" != "null" ]; then
    [ "$(sha256sum "$R/mesa.tar" | awk '{print $1}')" = "$DIGEST" ] || { rm -f "$R/mesa.tar"; warn "Turnip sha256 mismatch"; return 1; }
    info "Turnip archive sha256 OK ($DIGEST)"
  else
    warn "Turnip archive integrity relies on HTTPS only (no digest in API/override): $URL"
  fi
  mkdir -p "$R/mesa-x"
  udm_ch "bsdtar -xf /root/mesa.tar --numeric-owner -C /root/mesa-x" || { warn "Turnip extract failed"; return 1; }
  PKGS=$(udm_ch "find /root/mesa-x -name '*.pkg.tar.*' ! -name '*.sig' ! -name '*-debug-*' | sort | tr '\n' ' '")
  if [ -z "$PKGS" ]; then
    warn "No pacman packages in archive; raw-tree installs are not supported. Skipping."
    rm -rf "$R/mesa.tar" "$R/mesa-x" "$R/rel.json"; return 1
  fi
  info "Pacman packages: $PKGS"
  # No --overwrite '*'. A file or package conflict fails here and is left for manual review.
  udm_ch "pacman -U --noconfirm $PKGS && ldconfig" || { warn "pacman -U failed (conflict?). Nothing pinned. Review install.log."; return 1; }
  for P in $(udm_ch "pacman -Qqp $PKGS"); do
    grep -q "^IgnorePkg = $P\$" "$CHROOT_MNT/etc/pacman.conf" || sed -i "/^\[options\]/a IgnorePkg = $P" "$CHROOT_MNT/etc/pacman.conf"
  done
  rm -rf "$R/mesa.tar" "$R/mesa-x" "$R/rel.json"
  chmod 666 /dev/kgsl-3d0
  touch "$CHROOT_MNT/root/.udm-gpu-done"
  udm_ch "ls /usr/share/vulkan/icd.d/; vulkaninfo --summary 2>&1 | grep -iE 'deviceName|driverName|apiVersion'" || true
}

stage_llvm() {  # Diagnostics only: report unresolved libraries. No library injection.
  local OUT
  OUT=$(udm_ch 'for f in /usr/lib/libgallium-*.so; do [ -e "$f" ] && ldd "$f" 2>&1 | grep "not found"; done; true')
  if [ -z "$OUT" ]; then info "[OK] gallium libraries resolve"; return 0; fi
  warn "gallium has unresolved libraries (Zink may fail; session falls back to llvmpipe):"
  printf '%s\n' "$OUT" >&2
  warn "Do not hand-copy LLVM libs. Fix by matching Mesa and llvm-libs versions (pin, or wait for ALARM rebuild)."
}

root_phase() {
  [ "$(id -u)" -eq 0 ] || die "not root"
  umask 022      # files created inside the chroot (resolv.conf, mld-desktop) must be world-readable
  [ -f "$UDM_DIR/lib.sh" ] || die "$UDM_DIR/lib.sh missing - run udm.sh as the normal Termux user first"
  . "$UDM_DIR/lib.sh"; udm_env
  exec > >(tee -a "$UDM_DIR/install.log") 2>&1
  DE="${UDM_DE:-xfce}"; de_table "$DE" || die "bad DE $DE"
  export CH_EXTRA="TERMUX_GID=${TERMUX_GID:-}"
  stage_image
  stage_extract
  stage_prep
  stage_base
  stage_session
  stage_aur  || true
  stage_gpu  || warn "GPU stage incomplete - llvmpipe will be used"
  stage_llvm
  udm_ch 'gpgconf --homedir /etc/pacman.d/gnupg --kill all 2>/dev/null; true'
  echo -e "\e[1;42m[OK] Install finished (see warnings above). Start: udm-start   |   root shell: udm-root\e[0m"
  echo '[*] Password is not printed or logged. In Termux: cat ~/.udm/linuxuser.pass'
  echo '[~] linuxuser has passwordless sudo; this chroot is not an isolation boundary.'
}

###############################################################################
# MAIN
###############################################################################
DE=""; GPU=1; AUR=1; ROOT_PHASE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --de) [ $# -ge 2 ] || die "--de requires a value"; DE="$2"; shift 2;;
    --de=*) DE="${1#*=}"; shift;;
    --no-gpu) GPU=0; shift;;
    --no-aur) AUR=0; shift;;
    --root) ROOT_PHASE=1; shift;;
    -h|--help) sed -n '2,5p' "$0"; exit 0;;
    *) die "unknown option: $1";;
  esac
done
[ -z "$DE" ] || de_table "$DE" || die "Unknown DE: $DE (plasma|xfce|mate|lxqt|enlightenment|openbox)"
if [ "$ROOT_PHASE" = 1 ]; then root_phase; else user_phase; fi
