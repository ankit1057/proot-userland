#!/bin/bash
# Build arm64 rootfs packs for PRoot on a native arm64 Linux host. Needs root (chroot, mounts).
#
#   sudo ./build.sh base          <distro>  rootfs + base package set          -> <distro>-base pack
#   sudo ./build.sh desktop       <distro>  offline desktop package repository -> <distro>-desktop pack
#   sudo ./build.sh smoke-desktop <distro>  fresh tree from both packs: offline desktop-install, then run it
#   sudo ./build.sh smoke-agents  <distro>  fresh tree from the base pack: install and run coding agents
#   sudo ./build.sh finalize      <distro>  check pack hashes; packs and manifest fragments -> ./out
#
# distro: ubuntu-24.04 | debian-13 | alpine-3.25 | nix-2.36
#
# Inputs: every downloaded archive is checked against its sha256 in pins.env. Debian packages come
# from a fixed snapshot.debian.org timestamp; Ubuntu and Alpine packages are installed at the exact
# versions in locks/ (the build fails when the archive no longer has them).
# Smoke tests never touch a packed tree: they extract the finished archives into throwaway
# directories. finalize refuses a pack whose sha256 differs from the one recorded when it was built.
set -euo pipefail
shopt -s inherit_errexit

CMD=${1:?usage: build.sh base|desktop|smoke-desktop|smoke-agents|finalize <distro>}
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

case $DISTRO in
  ubuntu-24.04) FAMILY=apt; DNAME=ubuntu; LIBC=glibc; PKG=apt; PKG_INSTALL="apt-get install -y"; NODE_FROM=tarball ;;
  debian-13)    FAMILY=apt; DNAME=debian; LIBC=glibc; PKG=apt; PKG_INSTALL="apt-get install -y"; NODE_FROM=tarball ;;
  nix-2.36)     FAMILY=apt; DNAME=nix;    LIBC=glibc; PKG=nix; PKG_INSTALL="nix profile install"; NODE_FROM=tarball ;;
  alpine-3.25)  FAMILY=apk; DNAME=alpine; LIBC=musl;  PKG=apk; PKG_INSTALL="apk add"; NODE_FROM=apk ;;
  *) echo "unknown distro: $DISTRO" >&2; exit 2 ;;
esac
if [ "$NODE_FROM" = tarball ]; then
  PATHV=/usr/local/sbin:/usr/local/bin:/usr/local/lib/nodejs/bin:/usr/sbin:/usr/bin:/sbin:/bin
else
  PATHV=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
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
MOUNTED=()

log() { printf '\n== %s\n' "$*" >&2; }
die() { echo "build: $*" >&2; exit 1; }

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
  local r=$1
  mkdir -p "$r/proc" "$r/sys" "$r/dev" "$r/tmp"
  mountpoint -q "$r/proc" || mount -t proc proc "$r/proc"
  mountpoint -q "$r/sys" || mount -t sysfs sysfs "$r/sys"
  if ! mountpoint -q "$r/dev"; then
    mount --bind /dev "$r/dev"
    mount --bind /dev/pts "$r/dev/pts"
  fi
  rm -f "$r/etc/resolv.conf"
  cat /etc/resolv.conf > "$r/etc/resolv.conf"
  chmod 1777 "$r/tmp"
  MOUNTED+=("$r")
}

umount_all() {
  local r m
  for r in "${MOUNTED[@]}"; do
    for m in dev/pts dev sys proc; do
      if mountpoint -q "$r/$m" 2>/dev/null; then umount -l "$r/$m"; fi
    done
  done
  MOUNTED=()
}

# run ROOT 'shell command' inside a tree with a clean environment; run_offline also cuts the network.
run() {
  local r=$1
  chroot "$r" /usr/bin/env -i HOME=/root TERM=dumb LANG=C.UTF-8 DEBIAN_FRONTEND=noninteractive \
    PATH="$PATHV" /bin/sh -c "$2"
}
run_offline() {
  local r=$1
  unshare -n chroot "$r" /usr/bin/env -i HOME=/root TERM=dumb LANG=C.UTF-8 DEBIAN_FRONTEND=noninteractive \
    PATH="$PATHV" /bin/sh -c "$2"
}

no_services() {
  printf '#!/bin/sh\nexit 101\n' > "$1/usr/sbin/policy-rc.d"
  chmod 755 "$1/usr/sbin/policy-rc.d"
}

lock_args() { grep -v '^#' "$1" | tr '\n' ' '; }

# Fail unless the installed package set is exactly the lock.
check_lock() {
  local r=$1 lock=$2 have
  if [ "$FAMILY" = apt ]; then
    have=$(run "$r" "dpkg-query -W -f='\${db:Status-Abbrev} \${Package}=\${Version}\n'" | awk '$1=="ii"{print $2}' | sort)
  else
    have=$(run "$r" "apk info -v 2>/dev/null" | sed -E 's/^(.+)-([0-9][^-]*-r[0-9]+)$/\1=\2/' | sort)
  fi
  if ! diff <(grep -v '^#' "$lock" | sort) <(printf '%s\n' "$have") >&2; then
    die "installed packages differ from $lock (lines: < lock, > installed)"
  fi
}

debian_sources() { # snapshot|live ROOT
  if [ "$1" = snapshot ]; then
    printf '%s\n' "deb $DEBIAN_SNAPSHOT_MIRROR $DEBIAN_SUITE main" \
      "deb $DEBIAN_SNAPSHOT_MIRROR $DEBIAN_SUITE-updates main" \
      "deb $DEBIAN_SNAPSHOT_SECURITY_MIRROR $DEBIAN_SUITE-security main" > "$2/etc/apt/sources.list"
  else
    printf '%s\n' "deb $DEBIAN_MIRROR $DEBIAN_SUITE main" "deb $DEBIAN_MIRROR $DEBIAN_SUITE-updates main" \
      "deb $DEBIAN_SECURITY_MIRROR $DEBIAN_SUITE-security main" > "$2/etc/apt/sources.list"
  fi
}

# Drop caches, logs, host identity and build-time leftovers. Debian trees get live mirrors back.
normalise() {
  local r=$1
  rm -rf "$r"/var/lib/apt/lists/* "$r"/var/cache/apt/* "$r"/var/cache/apk/* \
    "$r"/tmp/* "$r"/var/tmp/* "$r"/root/.cache "$r"/root/.npm "$r"/root/.config/pip
  find "$r/tmp" -mindepth 1 -delete 2>/dev/null || true
  find "$r/var/log" -type f -delete 2>/dev/null || true
  rm -f "$r"/etc/machine-id "$r"/var/lib/dbus/machine-id "$r"/etc/ssh/ssh_host_* \
    "$r"/root/.bash_history "$r"/root/.python_history "$r"/root/.wget-hsts "$r"/root/.lesshst \
    "$r"/usr/sbin/policy-rc.d "$r"/var/cache/debconf/*-old "$r"/var/lib/dpkg/*-old \
    "$r"/etc/apt/apt.conf.d/99mmdebstrap
  if [ "$DNAME" = debian ] || [ "$DNAME" = nix ]; then debian_sources live "$r"; fi
  rm -f "$r/etc/resolv.conf"
  : > "$r/etc/resolv.conf"
}

# Pack a directory as <id>-aarch64.tar.zst in $STATE and record its sizes and sha256. The tar size is
# the uncompressed size; hard links are stored as copies, so it matches what an extractor writes.
pack_dir() {
  local dir=$1 id=$2 tarf=$WORK/$2.tar z=$STATE/$2-aarch64.tar.zst
  tar -C "$dir" "${TAR_OPTS[@]}" --one-file-system --exclude='./dev/*' --exclude='./proc/*' \
    --exclude='./sys/*' -cf "$tarf" .
  stat -c %s "$tarf" > "$STATE/$id.ubytes"
  zstd -19 -T0 -q -f -o "$z" "$tarf"
  rm -f "$tarf"
  sha256sum "$z" | cut -c1-64 > "$STATE/$id.sha256"
  log "$id: $(cat "$STATE/$id.ubytes") bytes uncompressed, $(stat -c %s "$z") bytes .tar.zst, sha256 $(cat "$STATE/$id.sha256")"
}

extract() { zstd -dc "$1" | tar -x --numeric-owner -C "$2"; }

record_packages() {
  local r=$1
  if [ "$FAMILY" = apt ]; then
    run "$r" "dpkg-query -W -f='\${Package}\t\${Version}\t\${Architecture}\n'"
  else
    run "$r" "apk info -v 2>/dev/null | sort"
  fi
  if [ "$DNAME" = nix ]; then
    echo "# nix store, default profile closure"
    run "$r" "nix-store -q --requisites /nix/var/nix/profiles/default"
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
    --aptopt='Acquire::Retries "3"' --aptopt='Acquire::Check-Valid-Until "false"' \
    "$DEBIAN_SUITE" "$R" \
    "deb $DEBIAN_SNAPSHOT_MIRROR $DEBIAN_SUITE main" \
    "deb $DEBIAN_SNAPSHOT_MIRROR $DEBIAN_SUITE-updates main" \
    "deb $DEBIAN_SNAPSHOT_SECURITY_MIRROR $DEBIAN_SUITE-security main"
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
  run "$R" "$nixp/bin/nix-store --load-db < /tmp/nix.reginfo"
  run "$R" "$nixp/bin/nix-env -p /nix/var/nix/profiles/default -i $nixp $cacert"
  cat > "$R/etc/profile.d/nix.sh" <<'EOF'
case ":$PATH:" in *:/nix/var/nix/profiles/default/bin:*) ;; *) PATH="/nix/var/nix/profiles/default/bin:$PATH" ;; esac
export PATH
EOF
  run "$R" 'nix --version && nix-instantiate --eval -E "1 + 1"'
}

install_websockify() {
  local s=$1 f src=$WORK/websockify l
  f=$(fetch "$WEBSOCKIFY_URL" "$WEBSOCKIFY_SHA256")
  rm -rf "$src"
  mkdir -p "$src" "$s/usr/local/lib/websockify" "$s/usr/local/share/doc/websockify"
  tar -xzf "$f" -C "$src" --strip-components=1 --no-same-owner
  cp -r "$src/websockify" "$s/usr/local/lib/websockify/"
  for l in "$src"/COPYING* "$src"/LICENSE* "$src"/docs/LICENSE*; do
    if [ -f "$l" ]; then cp "$l" "$s/usr/local/share/doc/websockify/"; fi
  done
  install -m 755 "$HERE/files/websockify" "$s/usr/local/bin/websockify"
}

# Xvnc runs with GLX disabled (desktop-start passes -extension GLX), so the Mesa drivers are dead
# weight. Empty stand-ins satisfy the GL vendor dependencies of libglx0/libegl1; their epoch keeps apt
# from replacing them. Install the real packages explicitly to get OpenGL.
make_stubs() {
  local out=$1 p d
  for p in libglx-mesa0 libegl-mesa0; do
    d=$WORK/stub-$p
    rm -rf "$d"
    mkdir -p "$d/DEBIAN"
    printf '%s\n' "Package: $p" "Version: 999:0" "Architecture: arm64" "Multi-Arch: same" \
      "Maintainer: rootfs builder <root@localhost>" "Section: oldlibs" "Priority: optional" \
      "Description: empty stand-in, this rootfs ships no OpenGL drivers" > "$d/DEBIAN/control"
    dpkg-deb --root-owner-group --build "$d" "$out/${p}_999.0_arm64.deb" >/dev/null
  done
}

# Flat apt repository index with an unsigned Release; the pack's sha256 is the integrity check.
index_apt_repo() {
  local repo=$1
  (cd "$repo" && dpkg-scanpackages --multiversion . /dev/null > Packages 2>/dev/null)
  {
    echo "Origin: desktop-pack"
    echo "Label: desktop-pack"
    echo "Architectures: arm64 all"
    echo "Date: $(date -u -d "@$SOURCE_DATE_EPOCH" '+%a, %d %b %Y %H:%M:%S UTC')"
    echo "SHA256:"
    echo " $(sha256sum "$repo/Packages" | cut -c1-64) $(stat -c %s "$repo/Packages") Packages"
  } > "$repo/Release"
}

cmd_base() {
  local world
  rm -rf "$WORK"
  mkdir -p "$R" "$STATE"
  trap umount_all EXIT
  log "bootstrap $DISTRO"
  case $DNAME in
    ubuntu) boot_ubuntu ;;
    debian|nix) boot_debian ;;
    alpine) boot_alpine ;;
  esac
  mount_chroot "$R"
  log "base package set"
  case $DNAME in
    ubuntu)
      no_services "$R"
      run "$R" "apt-get update && apt-get install -y --no-install-recommends --allow-downgrades $(lock_args "$HERE/locks/$BASE_ID.lock")"
      check_lock "$R" "$HERE/locks/$BASE_ID.lock" ;;
    debian|nix)
      no_services "$R"
      run "$R" "apt-get update && apt-get -y upgrade && apt-get install -y --no-install-recommends $(echo $APT_BASE)" ;;
    alpine)
      world=$(cat "$R/etc/apk/world")
      run "$R" "apk update && apk add $(lock_args "$HERE/locks/$BASE_ID.lock")"
      printf '%s\n' $world $APK_BASE | sort -u > "$R/etc/apk/world"
      check_lock "$R" "$HERE/locks/$BASE_ID.lock" ;;
  esac
  if [ "$NODE_FROM" = tarball ]; then install_node; fi
  if [ "$DNAME" = nix ]; then install_nix; fi
  log "facts"
  install -m 755 "$HERE/tests/probe-facts.sh" "$R/tmp/probe-facts.sh"
  run "$R" /tmp/probe-facts.sh > "$STATE/$BASE_ID.facts"
  cat "$STATE/$BASE_ID.facts" >&2
  if grep -q '^[A-Za-z]*=MISSING$' "$STATE/$BASE_ID.facts"; then die "a required path is missing from the tree"; fi
  { grep '^#' "$STATE/$BASE_ID.facts" || true; record_packages "$R"; } > "$STATE/$BASE_ID.packages.txt"
  umount_all
  normalise "$R"
  distro_version > "$STATE/version"
  log "pack $BASE_ID (version $(cat "$STATE/version"))"
  pack_dir "$R" "$BASE_ID"
  du -sh "$R" >&2
}

# The desktop pack is an offline package repository plus desktop-install, which installs it with the
# distro's own package manager. Packages are resolved on a throwaway copy of the base tree.
cmd_desktop() {
  local D=$WORK/desk-build S=$WORK/desk-stage repo want before after names f
  [ -f "$STATE/$BASE_ID.sha256" ] || die "run base first"
  rm -rf "$D" "$S"
  cp -a "$R" "$D"
  repo=$S/usr/local/share/desktop/repo
  mkdir -p "$repo" "$S/usr/local/bin"
  trap umount_all EXIT
  mount_chroot "$D"
  if [ "$FAMILY" = apt ]; then
    no_services "$D"
    make_stubs "$repo"
    cp "$repo"/*_999.0_arm64.deb "$D/tmp/"
    run "$D" "dpkg -i /tmp/*_999.0_arm64.deb"
    if [ -f "$HERE/locks/$DESK_ID.lock" ]; then want=$(lock_args "$HERE/locks/$DESK_ID.lock"); else want=$(echo $APT_DESKTOP); fi
    if [ "$DNAME" = debian ] || [ "$DNAME" = nix ]; then debian_sources snapshot "$D"; fi
    run "$D" "apt-get -o Acquire::Check-Valid-Until=false update && apt-get install -y --download-only --no-install-recommends $want"
    cp "$D"/var/cache/apt/archives/*.deb "$repo/"
    index_apt_repo "$repo"
    awk '/^Package:/{p=$2} /^Version:/{print p"\t"$2}' "$repo/Packages" | sort > "$STATE/$DESK_ID.packages.txt"
    echo $APT_DESKTOP | tr ' ' '\n' > "$S/usr/local/share/desktop/packages"
  else
    before=$(run "$D" "apk info -v 2>/dev/null | sort")
    run "$D" "apk update && apk add $(lock_args "$HERE/locks/$DESK_ID.lock")"
    after=$(run "$D" "apk info -v 2>/dev/null | sort")
    comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") > "$STATE/$DESK_ID.packages.txt"
    names=$(sed -E 's/^(.+)-([0-9][^-]*-r[0-9]+)$/\1/' "$STATE/$DESK_ID.packages.txt" | tr '\n' ' ')
    run "$D" "mkdir -p /tmp/desktop-repo && cd /tmp/desktop-repo && apk fetch $names"
    while read -r f; do
      [ -f "$D/tmp/desktop-repo/$f.apk" ] || die "fetched packages do not match the lock: $f.apk missing"
    done < "$STATE/$DESK_ID.packages.txt"
    run "$D" "cd /tmp/desktop-repo && apk index --allow-untrusted -o APKINDEX.tar.gz *.apk"
    # apk reads <repository>/<arch>/APKINDEX.tar.gz
    mkdir -p "$repo/aarch64"
    cp "$D"/tmp/desktop-repo/* "$repo/aarch64/"
    # architecture-independent packages are looked up under noarch/
    ln -s aarch64 "$repo/noarch"
    echo $APK_DESKTOP | tr ' ' '\n' > "$S/usr/local/share/desktop/packages"
  fi
  umount_all
  install_websockify "$S"
  install -m 755 "$HERE/files/desktop-install" "$S/usr/local/bin/desktop-install"
  install -m 755 "$HERE/files/desktop-start" "$S/usr/local/bin/desktop-start"
  install -m 755 "$HERE/files/desktop-stop" "$S/usr/local/bin/desktop-stop"
  log "pack $DESK_ID ($(ls "$repo" | wc -l) repository files)"
  pack_dir "$S" "$DESK_ID"
}

# Fresh tree from the finished packs: base, then the desktop pack, then desktop-install with the
# network cut, then start the desktop and connect to it.
cmd_smoke_desktop() {
  local T=$WORK/smoke-desktop du0 du1
  rm -rf "$T"
  mkdir -p "$T"
  extract "$STATE/$BASE_ID-aarch64.tar.zst" "$T"
  du0=$(du -sxb "$T" | cut -f1)
  extract "$STATE/$DESK_ID-aarch64.tar.zst" "$T"
  trap umount_all EXIT
  mount_chroot "$T"
  log "desktop-install, offline"
  run_offline "$T" /usr/local/bin/desktop-install
  install -m 755 "$HERE/tests/desktop-smoke.sh" "$T/tmp/desktop-smoke.sh"
  install -m 644 "$HERE/tests/ws-rfb-check.py" "$T/tmp/ws-rfb-check.py"
  run "$T" /tmp/desktop-smoke.sh
  umount_all
  rm -f "$T"/tmp/desktop-smoke.sh "$T"/tmp/ws-rfb-check.py
  du1=$(du -sxb "$T" | cut -f1)
  echo $((du1 - du0)) > "$STATE/$DESK_ID.installed"
  log "desktop installed: $((du1 - du0)) bytes over the base tree"
}

agent_result() { # check-function tree; prints supported only when the check passed
  if "$@" >&2; then echo supported; else echo untested; fi
}

claude_smoke() {
  run "$1" "npm install -g --no-fund --no-audit --allow-scripts=@anthropic-ai/claude-code @anthropic-ai/claude-code@$CLAUDE_CODE_VERSION > /tmp/claude.log 2>&1 && claude --version" \
    || { tail -n 20 "$1/tmp/claude.log" >&2; return 1; }
}

agy_smoke() {
  local f
  f=$(fetch "$AGY_INSTALL_URL" "$AGY_INSTALL_SHA256")
  cp "$f" "$1/tmp/agy-install.sh"
  run "$1" "AGY_CLI_DISABLE_AUTO_UPDATE=true bash /tmp/agy-install.sh > /tmp/agy.log 2>&1 && AGY_CLI_DISABLE_AUTO_UPDATE=true /root/.local/bin/agy --version" \
    || { tail -n 20 "$1/tmp/agy.log" >&2; return 1; }
}

omp_smoke() {
  local f o=$1/opt/omp-smoke out
  f=$(fetch "$BUN_URL" "$BUN_SHA256")
  mkdir -p "$o"
  unzip -q -o "$f" -d "$o/bun"
  printf '{"name":"omp-smoke","private":true,"dependencies":{"@oh-my-pi/pi-coding-agent":"%s","@oh-my-pi/pi-natives-linux-arm64":"%s"}}\n' \
    "$OMP_VERSION" "$OMP_VERSION" > "$o/package.json"
  out=$(run "$1" "cd /opt/omp-smoke && npm install --no-fund --no-audit > /tmp/omp.log 2>&1 && HOME=/tmp OMP_SKIP_SETUP=1 /opt/omp-smoke/bun/bun-linux-aarch64/bun node_modules/@oh-my-pi/pi-coding-agent/dist/cli.js --version") \
    || { tail -n 20 "$1/tmp/omp.log" >&2; return 1; }
  echo "$out"
  case $out in *"$OMP_VERSION"*) return 0 ;; *) return 1 ;; esac
}

# Fresh tree from the base pack; the results become the manifest's agents facts.
cmd_smoke_agents() {
  local T=$WORK/smoke-agents
  rm -rf "$T"
  mkdir -p "$T"
  extract "$STATE/$BASE_ID-aarch64.tar.zst" "$T"
  trap umount_all EXIT
  mount_chroot "$T"
  agent_result claude_smoke "$T" > "$STATE/agent.claude"
  agent_result agy_smoke "$T" > "$STATE/agent.agy"
  agent_result omp_smoke "$T" > "$STATE/agent.omp"
  log "agents: claude $(cat "$STATE/agent.claude"), agy $(cat "$STATE/agent.agy"), omp $(cat "$STATE/agent.omp")"
}

verify_sha() { # id expected
  local got
  got=$(sha256sum "$STATE/$1-aarch64.tar.zst" | cut -c1-64)
  if [ -z "$2" ] || [ "$got" != "$2" ]; then die "$1 changed after it was built: now $got, recorded '${2}'"; fi
  log "$1 sha256 unchanged since build: $got"
}

fragment() {
  local id=$1 kind=$2 req=$3
  shift 3
  mv "$STATE/$id-aarch64.tar.zst" "$OUT/"
  cp "$STATE/$id.packages.txt" "$OUT/$id-aarch64.packages.txt"
  python3 "$HERE/tools/manifest.py" fragment --id "$id" --distro "$DNAME" --version "$(cat "$STATE/version")" \
    --kind "$kind" --libc "$LIBC" --file "$OUT/$id-aarch64.tar.zst" \
    --uncompressed "$(cat "$STATE/$id.ubytes")" --requires "$req" "$@" > "$OUT/$id.pack.json"
}

agent() { local v; v=$(cat "$STATE/agent.$1" 2>/dev/null || true); echo "${v:-untested}"; }

# BASE_SHA / DESK_SHA come from the build steps' outputs; DESK_OK=1 only when the desktop smoke passed.
cmd_finalize() {
  mkdir -p "$OUT"
  verify_sha "$BASE_ID" "${BASE_SHA:-}"
  if [ "${DESK_OK:-0}" = 1 ]; then verify_sha "$DESK_ID" "${DESK_SHA:-}"; fi
  fragment "$BASE_ID" base "" --facts "$STATE/$BASE_ID.facts" --pkg "$PKG" --pkg-install "$PKG_INSTALL" \
    --default-path "$PATHV" --agents "claude=$(agent claude),agy=$(agent agy),omp=$(agent omp)"
  if [ "${DESK_OK:-0}" = 1 ]; then
    fragment "$DESK_ID" desktop "$BASE_ID:$BASE_SHA" --installed "$(cat "$STATE/$DESK_ID.installed")"
  fi
  chown -R "${SUDO_UID:-0}:${SUDO_GID:-0}" "$OUT"
  ls -l "$OUT" >&2
}

case $CMD in
  base) cmd_base ;;
  desktop) cmd_desktop ;;
  smoke-desktop) cmd_smoke_desktop ;;
  smoke-agents) cmd_smoke_agents ;;
  finalize) cmd_finalize ;;
  *) echo "unknown command: $CMD" >&2; exit 2 ;;
esac
