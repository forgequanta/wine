#!/usr/bin/env python3
"""Fetch a Debian trixie i386 development sysroot for the Wine client build.

Only external development files are extracted; glibc, libgcc and libstdc++
are provided by zig and are intentionally skipped.
"""
import gzip
import os
import re
import subprocess
import sys
import urllib.request

BASE = os.environ.get("DEBIAN_MIRROR", "https://deb.debian.org/debian")
SUITE = os.environ.get("DEBIAN_SUITE", "trixie")
SYSROOT = os.environ.get("SYSROOT", os.path.expanduser("~/wine-loong64-build/i386-sysroot"))
CACHE = os.environ.get("SYSROOT_CACHE", SYSROOT + "-debs")

ROOTS = [
    "libx11-dev", "libxext-dev", "libxrender-dev", "libxfixes-dev",
    "libxi-dev", "libxrandr-dev", "libxinerama-dev", "libxcursor-dev",
    "libxcomposite-dev", "libxkbcommon-dev", "libxkbcommon-x11-dev",
    "libfreetype-dev", "libfontconfig-dev", "libgnutls28-dev",
    "libgl-dev", "libegl-dev",
]

BLOCK = {
    "libc6", "libc6-dev", "libc-dev", "linux-libc-dev",
    "libgcc-s1", "libgcc-14-dev", "gcc-14-base",
    "libstdc++6", "libstdc++-14-dev",
    "dpkg", "debconf", "install-info", "sensible-utils",
}


def fetch(url, path):
    if os.path.exists(path) and os.path.getsize(path) > 0:
        return
    print("fetch", url, flush=True)
    urllib.request.urlretrieve(url, path)


def main():
    os.makedirs(SYSROOT, exist_ok=True)
    os.makedirs(CACHE, exist_ok=True)

    index = os.path.join(CACHE, "Packages.gz")
    fetch(f"{BASE}/dists/{SUITE}/main/binary-i386/Packages.gz", index)

    stanzas = {}
    with gzip.open(index, "rt", errors="replace") as f:
        cur = {}
        for line in f:
            if not line.strip():
                if "Package" in cur:
                    stanzas.setdefault(cur["Package"], cur)
                cur = {}
            elif line[0] not in " \t":
                k, _, v = line.partition(":")
                cur[k] = v.strip()

    def deps(st):
        out = []
        for field in ("Pre-Depends", "Depends"):
            for part in st.get(field, "").split(","):
                first = part.split("|")[0].strip()
                name = re.split(r"[\s(:]", first)[0]
                if name:
                    out.append(name)
        return out

    seen, order, stack = set(), [], list(ROOTS)
    while stack:
        name = stack.pop()
        if name in seen or name in BLOCK or name not in stanzas:
            continue
        seen.add(name)
        order.append(name)
        stack.extend(deps(stanzas[name]))

    print(f"packages: {len(order)}", flush=True)
    for name in order:
        fn = stanzas[name].get("Filename")
        if not fn:
            continue
        deb = os.path.join(CACHE, os.path.basename(fn))
        fetch(f"{BASE}/{fn}", deb)
        subprocess.run(["dpkg-deb", "-x", deb, SYSROOT], check=True)

    print("sysroot ready:", SYSROOT, flush=True)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(1)
