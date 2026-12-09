#!/bin/bash
# Build arm64 rootfs packs for PRoot on a native arm64 Linux host. Needs root (chroot, mounts).
#
#   sudo ./build.sh base     <distro>   rootfs + base package set   -> <distro>-base pack
#   sudo ./build.sh desktop  <distro>   desktop overlay on that tree  -> <distro>-desktop pack
#   sudo ./build.sh smoke    <distro>   optional agent install check on the built tree
#   sudo ./build.sh finalize <distro>   move finished packs and manifest fragments to ./out
#
# distro: ubuntu-24.04 | debian-13 | alpine-3.25 | nix-2.36
#
# Every downloaded archive is checked against the sha256 in pins.env before use. Distro packages
# are verified by the distro's own signed indexes; the exact package list ships beside each pack.
set -euo pipefail
shopt -s inherit_errexit

CMD=${1:?usage: build.sh base|desktop|smoke|finalize <distro>}
DISTRO=${2:?distro}
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=pins.env
. "$HERE/pins.env"
export LC_ALL=C
WORK=${WORK:-/var/tmp/rootfs-build/$DISTRO}
DL=${DL:-/var/tmp/rootfs-build/dl}
R=$WORK/rootfs
STATE=$WORK/state
OUT=${OUT:-$HERE/out}
SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(date +%s)}

STD_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
NODE_PATH_DIR=/usr/local/lib/nodejs/bin
case $DISTRO in
  ubuntu-24.04) FAMILY=apt; DNAME=ubuntu; LIBC=glibc; PKG=apt; PKG_INSTALL="apt-get install -y"; NODE_FROM=tarball ;;
  debian-13)    FAMILY=apt; DNAME=debian; LIBC=glibc; PKG=apt; PKG_INSTALL="apt-get install -y"; NODE_FROM=tarball ;;
  nix-2.36)     FAMILY=apt; DNAME=nix;    LIBC=glibc; PKG=nix; PKG_INSTALL="nix profile install"; NODE_FROM=tarball ;;
  alpine-3.25)  FAMILY=apk; DNAME=alpine; LIBC=musl;  PKG=apk; PKG_INSTALL="apk add"; NODE_FROM=apk ;;
  *) echo "unknown distro: $DISTRO" >&2; exit 2 ;;
esac
# Agents that ship glibc-only native parts are not claimed on musl.
if [ "$LIBC" = glibc ]; then AGY=supported; OMP=supported; else AGY=untested; OMP=untested; fi
if [ "$NODE_FROM" = tarball ]; then
  PATHV=/usr/local/sbin:/usr/local/bin:$NODE_PATH_DIR:/usr/sbin:/usr/bin:/sbin:/bin
else
  PATHV=$STD_PATH
fi
if [ "$DNAME" = nix ]; then PATHV=/nix/var/nix/profiles/default/bin:$PATHV; fi
BASE_ID=$DISTRO-base
DESK_ID=$DISTRO-desktop

APT_BASE="bash zsh coreutils git curl ca-certificates openssh-client python3 python3-venv python3-pip
  unzip xz-utils zstd procps less locales build-essential"
APT_DESKTOP="tigervnc-standalone-server xfce4-session xfwm4 xfce4-panel xfdesktop4 xfce4-settings xfconf
  xfce4-terminal thunar dbus dbus-x11 xauth fontconfig fonts-dejavu-core adwaita-icon-theme x11-xserver-utils"
APK_BASE="bash zsh coreutils git curl ca-certificates openssh-client python3 py3-pip unzip xz zstd
  procps-ng less build-base nodejs npm gcompat shadow ripgrep libgcc libstdc++"
APK_DESKTOP="tigervnc xfce4-session xfwm4 xfce4-panel xfdesktop xfce4-settings xfconf xfce4-terminal thunar
  dbus dbus-x11 xauth fontconfig font-dejavu adwaita-icon-theme"

TAR_OPTS=(--sort=name "--mtime=@$SOURCE_DATE_EPOCH" --clamp-mtime --owner=0 --group=0 --numeric-owner
  --hard-dereference)

log() { printf '\n== %s\n' "$*" >&2; }

# fetch URL SHA256 -> prints the local path; fails on a checksum mismatch.
fetch() {
  local url=$1 sum=$2 dest
  dest=$DL/$(basename "$url")
  mkdir -p "$DL"
  if [ ! -f "$dest" ]; then
    curl -fsSL --retry 3 -o "$dest.part" "$url"
    mv "$dest.part" "$dest"
  fi
  if ! echo "$sum  $dest" | sha256sum -c - >&2; then
    echo "sha256 mismatch for $url" >&2
    return 1
  fi
  printf '%s\n' "$dest"
}

mount_chroot() {
  mkdir -p "$R/proc" "$R/sys" "$R/dev" "$R/tmp"
  mountpoint -q "$R/proc" || mount -t proc proc "$R/proc"
  mountpoint -q "$R/sys" || mount -t sysfs sysfs "$R/sys"
  if ! mountpoint -q "$R/dev"; then
    mount --bind /dev "$R/dev"
    mount --bind /dev/pts "$R/dev/pts"
  fi
  rm -f "$R/etc/resolv.conf"
  cat /etc/resolv.conf > "$R/etc/resolv.conf"
  chmod 1777 "$R/tmp"
}

umount_chroot() {
  local m
  for m in dev/pts dev sys proc; do
    if mountpoint -q "$R/$m" 2>/dev/null; then umount -l "$R/$m"; fi
  done
}

# run 'shell command' inside the tree with a clean environment.
run() {
  chroot "$R" /usr/bin/env -i HOME=/root TERM=dumb LANG=C.UTF-8 DEBIAN_FRONTEND=noninteractive \
    PATH="$PATHV" /bin/sh -c "$1"
}

no_services() {
  printf '#!/bin/sh\nexit 101\n' > "$R/usr/sbin/policy-rc.d"
  chmod 755 "$R/usr/sbin/policy-rc.d"
}

# Drop caches, logs, host identity and build-time leftovers.
normalise() {
  rm -rf "$R"/var/lib/apt/lists/* "$R"/var/cache/apt/* "$R"/var/cache/apk/* \
    "$R"/tmp/* "$R"/var/tmp/* "$R"/root/.cache "$R"/root/.npm "$R"/root/.config/pip
  find "$R/tmp" -mindepth 1 -delete 2>/dev/null || true
  find "$R/var/log" -type f -delete 2>/dev/null || true
  rm -f "$R"/etc/machine-id "$R"/var/lib/dbus/machine-id "$R"/etc/ssh/ssh_host_* \
    "$R"/root/.bash_history "$R"/root/.python_history "$R"/root/.wget-hsts "$R"/root/.lesshst \
    "$R"/usr/sbin/policy-rc.d "$R"/var/cache/debconf/*-old "$R"/var/lib/dpkg/*-old
  rm -f "$R/etc/resolv.conf"
  : > "$R/etc/resolv.conf"
}

# Compress a finished tar and record its sizes. The tar size is the uncompressed size; hard links
# are stored as copies (--hard-dereference), so it matches what an extractor writes to disk.
pack_tar() {
  local id=$1 tarf=$2 z=$STATE/$1-aarch64.tar.zst
  stat -c %s "$tarf" > "$STATE/$id.ubytes"
  zstd -19 -T0 -q -f -o "$z" "$tarf"
  rm -f "$tarf"
  log "$id: $(cat "$STATE/$id.ubytes") bytes uncompressed, $(stat -c %s "$z") bytes .tar.zst"
}

pack_full() {
  local id=$1 tarf=$WORK/$1.tar
  tar -C "$R" "${TAR_OPTS[@]}" --one-file-system --exclude='./dev/*' --exclude='./proc/*' \
    --exclude='./sys/*' -cf "$tarf" .
  pack_tar "$id" "$tarf"
}

snapshot() {
  (cd "$R" && find . \( -path ./proc -o -path ./sys -o -path ./dev \) -prune -o \
    -printf '%p\t%y\t%s\t%T@\t%m\t%l\n') | sort
}

# Overlay pack: every path that is new or changed since the base snapshot. Paths the overlay
# step removed cannot be expressed in a tar overlay; they are listed in the log.
pack_delta() {
  local id=$1 tarf=$WORK/$1.tar list=$WORK/$1.list
  comm -13 "$STATE/base.snap" "$STATE/desk.snap" | cut -f1 > "$list"
  comm -23 <(cut -f1 "$STATE/base.snap") <(cut -f1 "$STATE/desk.snap") > "$STATE/$id.removed"
  log "$id: $(wc -l < "$list") new or changed paths; $(wc -l < "$STATE/$id.removed") removed paths"
  head -n 50 "$STATE/$id.removed" >&2 || true
  tr '\n' '\0' < "$list" | tar -C "$R" "${TAR_OPTS[@]}" --no-recursion --null -T - -cf "$tarf"
  pack_tar "$id" "$tarf"
}

record_packages() {
  if [ "$FAMILY" = apt ]; then
    run "dpkg-query -W -f='\${Package}\t\${Version}\t\${Architecture}\n'"
  else
    run "apk info -v 2>/dev/null | sort"
  fi
  if [ "$DNAME" = nix ]; then
    echo "# nix store, default profile closure"
    run "nix-store -q --requisites /nix/var/nix/profiles/default"
  fi
}

distro_version() {
  case $DNAME in
    ubuntu) sed -n 's/^VERSION="\([0-9.]*\).*/\1/p' "$R/usr/lib/os-release" ;;
    debian) cat "$R/etc/debian_version" ;;
    alpine) cat "$R/etc/alpine-release" ;;
    nix) echo "$NIX_VERSION" ;;
  esac
}

boot_ubuntu() {
  local f
  f=$(fetch "$UBUNTU_BASE_URL" "$UBUNTU_BASE_SHA256")
  tar -xzf "$f" -C "$R"
}

boot_debian() {
  mmdebstrap --mode=root --variant=minbase --arch=arm64 \
    --keyring=/usr/share/keyrings/debian-archive-keyring.gpg \
    --dpkgopt='path-exclude=/usr/share/man/*' --dpkgopt='path-exclude=/usr/share/info/*' \
    --dpkgopt='path-exclude=/usr/share/doc/*' --dpkgopt='path-include=/usr/share/doc/*/copyright' \
    --aptopt='Acquire::Retries "3"' \
    "$DEBIAN_SUITE" "$R" \
    "deb $DEBIAN_MIRROR $DEBIAN_SUITE main" \
    "deb $DEBIAN_MIRROR $DEBIAN_SUITE-updates main" \
    "deb $DEBIAN_SECURITY_MIRROR $DEBIAN_SUITE-security main"
}

boot_alpine() {
  local f
  f=$(fetch "$ALPINE_URL" "$ALPINE_SHA256")
  tar -xzf "$f" -C "$R"
  printf '%s\n' "$ALPINE_MIRROR/v$ALPINE_BRANCH/main" "$ALPINE_MIRROR/v$ALPINE_BRANCH/community" \
    > "$R/etc/apk/repositories"
}

# Node.js from the nodejs.org tarball at /usr/local/lib/nodejs (npm's global prefix is that dir).
install_node() {
  local f
  f=$(fetch "$NODE_URL" "$NODE_SHA256")
  mkdir -p "$R/usr/local/lib/nodejs"
  tar -xJf "$f" -C "$R/usr/local/lib/nodejs" --strip-components=1 --no-same-owner
  cat > "$R/etc/profile.d/nodejs.sh" <<'EOF'
case ":$PATH:" in *:/usr/local/lib/nodejs/bin:*) ;; *) PATH="/usr/local/lib/nodejs/bin:$PATH" ;; esac
export PATH
EOF
}

# Single-user Nix from the release tarball. Packages come from the pinned nixpkgs revision.
install_nix() {
  local f src=$WORK/nix-src nixp cacert
  f=$(fetch "$NIX_URL" "$NIX_SHA256")
  rm -rf "$src"
  mkdir -p "$src" "$R/nix/store" "$R/nix/var/nix/profiles" "$R/etc/nix"
  tar -xJf "$f" -C "$src"
  cp -a "$src"/nix-*/store/. "$R/nix/store/"
  cp "$src"/nix-*/.reginfo "$R/tmp/nix.reginfo"
  nixp=$(cd "$R/nix/store" && ls -d ./*-nix-"$NIX_VERSION" | head -n1)
  cacert=$(cd "$R/nix/store" && ls -d ./*-nss-cacert-[0-9]* | grep -v '\.drv$' | head -n1)
  nixp=/nix/store/${nixp#./}
  cacert=/nix/store/${cacert#./}
  cat > "$R/etc/nix/nix.conf" <<'EOF'
build-users-group =
sandbox = false
filter-syscalls = false
auto-optimise-store = false
experimental-features = nix-command flakes
ssl-cert-file = /etc/ssl/certs/ca-certificates.crt
EOF
  cat > "$R/etc/nix/registry.json" <<EOF
{"version": 2, "flakes": [{"from": {"type": "indirect", "id": "nixpkgs"},
  "to": {"type": "github", "owner": "NixOS", "repo": "nixpkgs", "rev": "$NIXPKGS_REV"}}]}
EOF
  run "$nixp/bin/nix-store --load-db < /tmp/nix.reginfo"
  run "$nixp/bin/nix-env -p /nix/var/nix/profiles/default -i $nixp $cacert"
  cat > "$R/etc/profile.d/nix.sh" <<'EOF'
case ":$PATH:" in *:/nix/var/nix/profiles/default/bin:*) ;; *) PATH="/nix/var/nix/profiles/default/bin:$PATH" ;; esac
export PATH
EOF
  run 'nix --version && nix-instantiate --eval -E "1 + 1"'
}

install_websockify() {
  local f src=$WORK/websockify l
  f=$(fetch "$WEBSOCKIFY_URL" "$WEBSOCKIFY_SHA256")
  rm -rf "$src"
  mkdir -p "$src" "$R/usr/local/lib/websockify" "$R/usr/local/share/doc/websockify"
  tar -xzf "$f" -C "$src" --strip-components=1 --no-same-owner
  cp -r "$src/websockify" "$R/usr/local/lib/websockify/"
  for l in "$src"/COPYING* "$src"/LICENSE* "$src"/docs/LICENSE*; do
    if [ -f "$l" ]; then cp "$l" "$R/usr/local/share/doc/websockify/"; fi
  done
  install -m 755 "$HERE/files/websockify" "$R/usr/local/bin/websockify"
}

# Xvnc runs with GLX disabled (desktop-start passes -extension GLX), so the Mesa drivers and
# LLVM are dead weight. Empty stand-ins satisfy the GL vendor dependencies of libglx0/libegl1.
# Their epoch keeps apt from replacing them; install the real packages explicitly to get GL.
stub_mesa() {
  local p d
  for p in libglx-mesa0 libegl-mesa0; do
    d=$WORK/stub-$p
    mkdir -p "$d/DEBIAN"
    printf '%s\n' "Package: $p" "Version: 999:0" "Architecture: arm64" "Multi-Arch: same" \
      "Maintainer: rootfs builder <root@localhost>" "Section: oldlibs" "Priority: optional" \
      "Description: empty stand-in, this rootfs ships no OpenGL drivers" > "$d/DEBIAN/control"
    dpkg-deb --root-owner-group --build "$d" "$R/tmp/$p-stub.deb" >/dev/null
  done
  run "dpkg -i /tmp/libglx-mesa0-stub.deb /tmp/libegl-mesa0-stub.deb"
}

# Fewer processes: hide optional autostart entries (keep the settings daemon), no compositor.
tune_xfce() {
  local f
  for f in "$R"/etc/xdg/autostart/*.desktop; do
    [ -e "$f" ] || continue
    case ${f##*/} in xfsettingsd.desktop) continue ;; esac
    sed -i '/^\[Desktop Entry\]/a Hidden=true' "$f"
  done
  f=$R/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml
  if [ -f "$f" ]; then
    sed -i 's/\(name="use_compositing" type="bool" value="\)true"/\1false"/' "$f"
  fi
}

cmd_base() {
  rm -rf "$WORK"
  mkdir -p "$R" "$STATE"
  trap umount_chroot EXIT
  log "bootstrap $DISTRO"
  case $DNAME in
    ubuntu) boot_ubuntu ;;
    debian|nix) boot_debian ;;
    alpine) boot_alpine ;;
  esac
  mount_chroot
  log "base package set"
  if [ "$FAMILY" = apt ]; then
    no_services
    run "apt-get update && apt-get -y upgrade && apt-get install -y --no-install-recommends $(echo $APT_BASE)"
  else
    run "apk update && apk upgrade && apk add $(echo $APK_BASE)"
  fi
  if [ "$NODE_FROM" = tarball ]; then install_node; fi
  if [ "$DNAME" = nix ]; then install_nix; fi
  log "facts"
  install -m 755 "$HERE/tests/probe-facts.sh" "$R/tmp/probe-facts.sh"
  run /tmp/probe-facts.sh > "$STATE/$BASE_ID.facts"
  cat "$STATE/$BASE_ID.facts" >&2
  if grep -q '^[A-Za-z]*=MISSING$' "$STATE/$BASE_ID.facts"; then
    echo "a required path is missing from the tree" >&2
    exit 1
  fi
  { grep '^#' "$STATE/$BASE_ID.facts" || true; record_packages; } > "$STATE/$BASE_ID.packages.txt"
  umount_chroot
  normalise
  distro_version > "$STATE/version"
  log "pack $BASE_ID (version $(cat "$STATE/version"))"
  pack_full "$BASE_ID"
  snapshot > "$STATE/base.snap"
  du -sh "$R" >&2
}

cmd_desktop() {
  [ -f "$STATE/base.snap" ] || { echo "run base first" >&2; exit 1; }
  # The Nix pack is a Debian 13 userland plus Nix, so its overlay uses the Debian package set.
  trap umount_chroot EXIT
  mount_chroot
  log "desktop package set"
  if [ "$FAMILY" = apt ]; then
    no_services
    if [ "${DESKTOP_GL:-0}" = 0 ]; then stub_mesa; fi
    run "apt-get update && apt-get install -y --no-install-recommends $(echo $APT_DESKTOP)"
  else
    run "apk update && apk add $(echo $APK_DESKTOP)"
  fi
  install_websockify
  install -m 755 "$HERE/files/desktop-start" "$R/usr/local/bin/desktop-start"
  install -m 755 "$HERE/files/desktop-stop" "$R/usr/local/bin/desktop-stop"
  tune_xfce
  run "fc-cache -f >/dev/null 2>&1 || true"
  record_packages > "$STATE/$DESK_ID.packages.txt"
  umount_chroot
  normalise
  snapshot > "$STATE/desk.snap"
  log "pack $DESK_ID"
  pack_delta "$DESK_ID"
  log "desktop smoke test"
  mount_chroot
  install -m 755 "$HERE/tests/desktop-smoke.sh" "$R/tmp/desktop-smoke.sh"
  install -m 644 "$HERE/tests/ws-rfb-check.py" "$R/tmp/ws-rfb-check.py"
  run /tmp/desktop-smoke.sh
  umount_chroot
  touch "$STATE/$DESK_ID.ok"
}

# Does the coding agent install and start on this tree? Runs after packing, so it changes no pack.
cmd_smoke() {
  local res=untested
  trap umount_chroot EXIT
  mount_chroot
  if run "npm install -g --no-fund --no-audit --allow-scripts=@anthropic-ai/claude-code @anthropic-ai/claude-code > /tmp/agent-smoke.log 2>&1 && claude --version"; then
    res=supported
  else
    tail -n 40 "$R/tmp/agent-smoke.log" >&2 || true
  fi
  echo "$res" > "$STATE/agent.claude"
  log "claude: $res"
}

fragment() {
  local id=$1 kind=$2 req=$3 ver
  shift 3
  ver=$(cat "$STATE/version")
  mv "$STATE/$id-aarch64.tar.zst" "$OUT/"
  cp "$STATE/$id.packages.txt" "$OUT/$id-aarch64.packages.txt"
  python3 "$HERE/tools/manifest.py" fragment --id "$id" --distro "$DNAME" --version "$ver" \
    --kind "$kind" --libc "$LIBC" --file "$OUT/$id-aarch64.tar.zst" \
    --uncompressed "$(cat "$STATE/$id.ubytes")" --requires "$req" "$@" > "$OUT/$id.pack.json"
}

cmd_finalize() {
  local claude
  mkdir -p "$OUT"
  claude=$(cat "$STATE/agent.claude" 2>/dev/null || echo untested)
  fragment "$BASE_ID" base "" --facts "$STATE/$BASE_ID.facts" --pkg "$PKG" \
    --pkg-install "$PKG_INSTALL" --default-path "$PATHV" --agents "claude=$claude,agy=$AGY,omp=$OMP"
  if [ -f "$STATE/$DESK_ID.ok" ]; then fragment "$DESK_ID" desktop "$BASE_ID"; fi
  chown -R "${SUDO_UID:-0}:${SUDO_GID:-0}" "$OUT"
  ls -l "$OUT" >&2
}

case $CMD in
  base) cmd_base ;;
  desktop) cmd_desktop ;;
  smoke) cmd_smoke ;;
  finalize) cmd_finalize ;;
  *) echo "unknown command: $CMD" >&2; exit 2 ;;
esac
