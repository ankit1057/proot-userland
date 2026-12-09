#!/bin/sh
# Print per-distro facts as key=value lines. Runs inside the tree (chroot), so symlinks resolve
# against the tree and not the build host. Lines starting with # are informational.
first() { for p in "$@"; do if [ -e "$p" ]; then echo "$p"; return 0; fi; done; echo MISSING; }
echo "shell=$(first /bin/bash /usr/bin/bash)"
echo "loginShell=$(first /bin/bash /usr/bin/bash)"
# musl first: Alpine's gcompat also installs a glibc-named shim at /lib/ld-linux-aarch64.so.1.
echo "loader=$(first /lib/ld-musl-aarch64.so.1 /lib/ld-linux-aarch64.so.1)"
echo "envPath=$(first /usr/bin/env /bin/env)"
echo "bashrc=$(first /etc/bash.bashrc /etc/bash/bashrc /etc/bashrc)"
echo "profileDir=$(first /etc/profile.d)"
echo "node=$(first /usr/local/lib/nodejs/bin/node /usr/bin/node)"
echo "python=$(first /usr/bin/python3)"
echo "# zsh=$(first /usr/bin/zsh /bin/zsh)"
for c in "bash --version" "zsh --version" "git --version" "python3 --version" "node --version" \
         "npm --version" "gcc --version" "curl --version" "ssh -V" "nix --version" "ldd --version"; do
  set -- $c
  command -v "$1" >/dev/null 2>&1 || continue
  printf '# %s: %s\n' "$1" "$($c 2>&1 | head -n 1)"
done
