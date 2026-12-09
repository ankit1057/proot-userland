#!/usr/bin/env python3
"""Manifest tooling for the rootfs packs.

  fragment  describe one built pack (sha256, sizes, facts) as JSON on stdout
  merge     combine fragments into manifest.json (schema 1) and SHA256SUMS
  verify    cross-check manifest.json against a release's asset list from the GitHub API
"""
import argparse
import hashlib
import json
import os
import re
import sys

SCHEMA = 2
MAX_PACKS = 16                 # consumers refuse a manifest with more packs
MAX_MANIFEST_BYTES = 64 * 1024  # consumers refuse a larger manifest
PROBED = ["shell", "loginShell", "zsh", "loader", "envPath", "bashrc", "profileDir", "node", "python"]
FACT_ORDER = ["shell", "loginShell", "zsh", "loader", "envPath", "bashrc", "profileDir",
              "pkg", "pkgInstall", "node", "python", "defaultPath", "agents"]
AGENTS = ["claude", "agy", "omp"]
AGENT_VALUES = {"supported", "unsupported", "untested"}
PACK_ORDER = ["id", "distro", "version", "kind", "arch", "libc", "file", "url", "sha256",
              "compressedBytes", "uncompressedBytes", "requires", "facts", "desktop"]
DISTRO_ORDER = {"ubuntu": 0, "debian": 1, "alpine": 2, "nix": 3}
HEX64 = re.compile(r"^[0-9a-f]{64}$")
DESKTOP = {"install": "/usr/local/bin/desktop-install", "start": "/usr/local/bin/desktop-start",
           "stop": "/usr/local/bin/desktop-stop", "websocketPort": 6080, "display": ":1"}


def die(msg):
    sys.exit("manifest: " + msg)


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def read_facts(path):
    facts = {}
    with open(path) as f:
        for line in f:
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            key, _, value = line.partition("=")
            facts[key] = value
    return facts


def check_pack(p):
    pid = p.get("id", "?")
    if p.get("kind") not in ("base", "desktop"):
        die(f"{pid}: bad kind")
    if not HEX64.match(p.get("sha256", "")):
        die(f"{pid}: bad sha256")
    if p.get("compressedBytes", 0) <= 0 or p.get("uncompressedBytes", 0) <= 0:
        die(f"{pid}: bad sizes")
    if p["file"] != f"{pid}-aarch64.tar.zst":
        die(f"{pid}: file name must be <id>-aarch64.tar.zst")
    if p["kind"] == "base":
        facts = p.get("facts") or {}
        for key in FACT_ORDER:
            if key not in facts or facts[key] in ("", "MISSING"):
                die(f"{pid}: fact {key} missing")
        want = {"glibc": "/ld-linux-", "musl": "/ld-musl-"}.get(p.get("libc"))
        if not want or want not in facts["loader"]:
            die(f"{pid}: loader {facts['loader']} does not match libc {p.get('libc')}")
        for name in AGENTS:
            if facts["agents"].get(name) not in AGENT_VALUES:
                die(f"{pid}: agents.{name} must be one of {sorted(AGENT_VALUES)}")
    else:
        reqs = p.get("requires", [])
        if len(reqs) != 1 or not HEX64.match(reqs[0].get("sha256", "")) or not reqs[0].get("id"):
            die(f"{pid}: a desktop pack requires exactly one base pack, by id and sha256")
        block = dict(p.get("desktop") or {})
        installed = block.pop("installedBytes", 0)
        if block != DESKTOP or not isinstance(installed, int) or installed <= 0:
            die(f"{pid}: desktop block differs from the scripts' defaults or lacks installedBytes")


def cmd_fragment(a):
    pack = {
        "id": a.id, "distro": a.distro, "version": a.version, "kind": a.kind,
        "arch": "aarch64", "libc": a.libc, "file": os.path.basename(a.file),
        "sha256": sha256_of(a.file), "compressedBytes": os.path.getsize(a.file),
        "uncompressedBytes": int(a.uncompressed),
        "requires": [dict(zip(("id", "sha256"), r.split(":", 1))) for r in a.requires.split(",") if r],
    }
    if a.kind == "base":
        probed = read_facts(a.facts)
        agents = dict(kv.split("=", 1) for kv in a.agents.split(","))
        facts = {k: probed.get(k, "MISSING") for k in PROBED}
        facts.update({"pkg": a.pkg, "pkgInstall": a.pkg_install, "defaultPath": a.default_path,
                      "agents": {n: agents.get(n, "untested") for n in AGENTS}})
        pack["facts"] = {k: facts[k] for k in FACT_ORDER}
    else:
        pack["desktop"] = dict(DESKTOP, installedBytes=int(a.installed))
    check_pack(pack)
    json.dump(pack, sys.stdout, indent=2)
    sys.stdout.write("\n")


def cmd_merge(a):
    packs = []
    for path in a.fragments:
        with open(path) as f:
            packs.append(json.load(f))
    if not packs:
        die("no packs")
    if len(packs) > MAX_PACKS:
        die(f"{len(packs)} packs, the limit is {MAX_PACKS}")
    packs.sort(key=lambda p: (DISTRO_ORDER.get(p["distro"], 9), p["kind"] != "base", p["id"]))
    ids = [p["id"] for p in packs]
    if len(set(ids)) != len(ids):
        die("duplicate pack ids")
    for p in packs:
        check_pack(p)
        by_id = {q["id"]: q for q in packs}
        for req in p["requires"]:
            if req["id"] not in by_id or by_id[req["id"]]["sha256"] != req["sha256"]:
                die(f"{p['id']} requires {req['id']} {req['sha256']}, which is not in this release")
        p["url"] = f"https://github.com/{a.repo}/releases/download/{a.release}/{p['file']}"
    ordered = [{k: p[k] for k in PACK_ORDER if k in p} for p in packs]
    data = json.dumps({"schema": SCHEMA, "release": a.release, "packs": ordered}, indent=2) + "\n"
    if len(data.encode()) > MAX_MANIFEST_BYTES:
        die(f"manifest is {len(data.encode())} bytes, the limit is {MAX_MANIFEST_BYTES}")
    with open(os.path.join(a.out, "manifest.json"), "w") as f:
        f.write(data)
    with open(os.path.join(a.out, "SHA256SUMS"), "w") as f:
        for p in ordered:
            f.write(f"{p['sha256']}  {p['file']}\n")
    print(f"manifest.json: {len(ordered)} packs, {len(data.encode())} bytes")


def cmd_verify(a):
    with open(a.assets) as f:
        assets = {x["name"]: x for x in json.load(f)}
    with open(a.manifest) as f:
        manifest = json.load(f)
    bad = 0
    for p in manifest["packs"]:
        x = assets.get(p["file"])
        if x is None:
            print(f"MISSING asset {p['file']}")
            bad += 1
            continue
        if x["size"] != p["compressedBytes"]:
            print(f"SIZE mismatch {p['file']}: asset {x['size']}, manifest {p['compressedBytes']}")
            bad += 1
        digest = x.get("digest")
        if digest and digest != "sha256:" + p["sha256"]:
            print(f"DIGEST mismatch {p['file']}: asset {digest}, manifest {p['sha256']}")
            bad += 1
        print(f"ok {p['file']} size={x['size']} digest={digest or 'not reported'}")
    if bad:
        die(f"{bad} problem(s)")


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    f = sub.add_parser("fragment")
    for opt in ("--id", "--distro", "--version", "--kind", "--libc", "--file", "--uncompressed"):
        f.add_argument(opt, required=True)
    f.add_argument("--requires", default="")
    f.add_argument("--facts")
    f.add_argument("--pkg")
    f.add_argument("--pkg-install")
    f.add_argument("--default-path")
    f.add_argument("--agents", default="")
    f.add_argument("--installed", default="0")
    m = sub.add_parser("merge")
    m.add_argument("--repo", required=True)
    m.add_argument("--release", required=True)
    m.add_argument("--out", default=".")
    m.add_argument("fragments", nargs="*")
    v = sub.add_parser("verify")
    v.add_argument("--assets", required=True)
    v.add_argument("manifest")
    a = ap.parse_args()
    {"fragment": cmd_fragment, "merge": cmd_merge, "verify": cmd_verify}[a.cmd](a)


if __name__ == "__main__":
    main()
