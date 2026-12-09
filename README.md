# proot-userland

Reproducible arm64 (aarch64) Linux root filesystems for [PRoot](https://github.com/termux/proot),
built natively on GitHub Actions `ubuntu-24.04-arm` runners and published as GitHub releases.

## Packs

| id | Contents |
|----|----------|
| `ubuntu-24.04-base` | Ubuntu 24.04 LTS (from Ubuntu Base 24.04.5) + base set + Node.js 26 at `/usr/local/lib/nodejs` |
| `debian-13-base` | Debian 13 "trixie" minbase (mmdebstrap) + base set + Node.js 26 at `/usr/local/lib/nodejs` |
| `alpine-3.25-base` | Alpine 3.25 minirootfs + base set + Node.js and npm from Alpine (nodejs.org ships no musl build) |
| `nix-2.36-base` | Debian 13 minbase + base set + Node.js 26 + single-user Nix 2.36 (nixpkgs pinned by revision) |
| `<distro>-desktop` | Overlay for the matching base pack: XFCE, TigerVNC `Xvnc` (GLX off; no Mesa on apt distros), websockify 0.13.0, `desktop-start` / `desktop-stop`. The Nix overlay uses the Debian 13 package set. |

**Base set:** bash, zsh, coreutils, git, curl, ca-certificates, openssh-client, python3 (with venv and pip),
unzip, xz, zstd, procps, less, a C/C++ toolchain (`build-essential` / `build-base`) and Node.js.

## Release assets

- `<id>-aarch64.tar.zst`: the pack. zstd level 19 with the default window, so decoding needs little memory.
  The tar is deterministic: sorted names, clamped mtimes, owner 0:0, and hard links stored as copies.
- `manifest.json`: schema 1. Lists every pack with its URL, sha256, compressed and uncompressed size,
  `requires`, and, for base packs, per-distro `facts` (shell, loader, bashrc, package manager, node, python,
  default PATH, coding-agent support). At most 16 packs and at most 64 KiB.
- `SHA256SUMS`: the sha256 of each pack.
- `<id>-aarch64.packages.txt`: the exact package versions in each pack, for audit and licence review.

Releases are tagged `YYYY.MM.DD-N` and are not modified after publishing. Pin a pack by its sha256 and verify
it before extracting.

## Desktop overlays

A desktop pack is extracted over its base pack from the **same release**. It holds every path that was added or
changed by installing the desktop set. That includes the package database (dpkg status or apk installed db) and
`/etc/passwd` / `/etc/group`. An overlay cannot delete files.

`/usr/local/bin/desktop-start` stays in the foreground. It starts the following and stops all of them on
TERM/INT:
- `Xvnc` on a Unix socket only (`-rfbport -1 -rfbunixpath`, MIT-SHM off);
- websockify on `127.0.0.1`, routing by token;
- a D-Bus session bus;
- `xfce4-session`.

| Variable | Default | Meaning |
|----------|---------|---------|
| `DESKTOP_TOKEN_FILE` | (required) | websockify TokenFile: `<token>: unix_socket:<DESKTOP_RUN_DIR>/vnc.sock` |
| `DESKTOP_PORT` | `6080` | WebSocket port on 127.0.0.1 |
| `DESKTOP_DISPLAY` | `:1` | X display |
| `DESKTOP_GEOMETRY` | `1280x720` | Initial desktop size |
| `DESKTOP_RUN_DIR` | `/tmp/.desktop` | Sockets, X cookie, pid file |
| `DESKTOP_FRAMERATE` | `30` | Xvnc frame-rate cap |
| `DESKTOP_ORIGIN` | (unset) | If set, websockify also requires this Origin |

A client connects to `ws://127.0.0.1:<port>/websockify?token=<token>`. `desktop-stop` ends the session.

## Building

- **Actions:** run the `build` workflow. `targets` picks the distros (append `+desktop` for the overlay), and
  `tag` creates a release. Pushing a `YYYY.MM.DD-N` tag builds every target and releases it.
- **Locally,** on an arm64 Linux host with root, zstd and mmdebstrap:

```sh
sudo ./build.sh base ubuntu-24.04
sudo ./build.sh desktop ubuntu-24.04
sudo ./build.sh finalize ubuntu-24.04      # -> out/
```

Every downloaded archive is pinned by sha256 in `pins.env`. Distro packages are verified by each distro's
signed repository indexes, and the resulting package lists are published with every release.

## Licence

The build scripts are MIT (see `LICENSE`). Each pack contains third-party software under its own licence.
See the `packages.txt` asset and the licence files inside the pack.
