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
| `<distro>-desktop` | Offline package repository + `desktop-install` for the matching base pack: XFCE, TigerVNC `Xvnc`, websockify 0.13.0, `desktop-start` / `desktop-stop` |

**Base set:** bash, zsh, coreutils, git, curl, ca-certificates, openssh-client, python3 (with venv and pip),
unzip, xz, zstd, procps, less, a C/C++ toolchain (`build-essential` / `build-base`) and Node.js.

## Release assets

- `<id>-aarch64.tar.zst`: the pack. zstd level 19 with the default window, so decoding needs little memory.
  The tar is deterministic: sorted names, clamped mtimes, owner 0:0, and hard links stored as copies.
- `manifest.json`: schema 2. Lists every pack with its URL, sha256, compressed and uncompressed size,
  `requires`, and, for base packs, per-distro `facts` (shell, loader, bashrc, package manager, node, python,
  zsh, default PATH, coding-agent support); desktop packs name their base by id and sha256. At most 16 packs and at most 64 KiB.
- `SHA256SUMS`: the sha256 of each pack.
- `<id>-aarch64.packages.txt`: the exact package versions in each pack, for audit and licence review.

Releases are tagged `YYYY.MM.DD-N` and are not modified after publishing. Pin a pack by its sha256 and verify
it before extracting.

## Desktop packs

A desktop pack is an offline package repository, not a file overlay. It holds the distro's own `.deb` or
`.apk` files plus their index under `/usr/local/share/desktop/repo`, and `/usr/local/bin/desktop-install`.
Extract it over the base pack named in its `requires` (by id and sha256), then run `desktop-install` as root.
It installs XFCE, TigerVNC `Xvnc`, D-Bus and fonts with apt or apk and no network, so the package database,
`/etc/passwd` and `/etc/group` are merged as for any other install. It then deletes the package files
(`DESKTOP_KEEP_REPO=1` keeps them). Apt distros ship no OpenGL drivers: empty `libglx-mesa0`/`libegl-mesa0`
stand-ins replace Mesa, and Xvnc runs with GLX off. The Nix pack's desktop uses its Debian 13 userland.

`/usr/local/bin/desktop-start` stays in the foreground. It starts the following and stops all of them on
TERM/INT:
- `Xvnc` on a Unix socket only (`-rfbport -1 -rfbunixpath`, MIT-SHM and GLX off);
- websockify 0.13.0 (vendored, no numpy) on `127.0.0.1`, routing by token;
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

## Reproducibility and checks

- Every downloaded archive is pinned by sha256 in `pins.env`.
- Debian, and the Debian userland of the Nix pack, build from a fixed `snapshot.debian.org` timestamp.
- Ubuntu and Alpine install the exact versions in `locks/`, and the build fails if the archive no longer has
  them. Refresh a lock in a reviewed commit.
- Each pack's sha256 is recorded when it is built. Smoke tests then run on throwaway trees extracted from the
  finished archives. `finalize` refuses any pack whose hash changed.
- The smoke tests cover:
  - an offline `desktop-install`;
  - a WebSocket client reaching the VNC server;
  - pinned versions of three coding agents (Claude Code, the Antigravity CLI and oh-my-pi), recorded as
    `supported` only when they install and run.

## Building

- **Actions:** run the `build` workflow. `targets` picks the distros (append `+desktop` for the overlay), and
  `tag` creates a release. Pushing a `YYYY.MM.DD-N` tag builds every target and releases it.
- **Locally,** on an arm64 Linux host with root, zstd and mmdebstrap:

```sh
sudo ./build.sh base ubuntu-24.04
sudo ./build.sh desktop ubuntu-24.04
sudo ./build.sh finalize ubuntu-24.04      # -> out/
```


## Licence

The build scripts are MIT (see `LICENSE`). Each pack contains third-party software under its own licence.
See the `packages.txt` asset and the licence files inside the pack.
