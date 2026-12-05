#!/bin/bash
# Install a complete Wine 10 i386 runtime for LATX, then overlay the
# LoongArch build (native wineserver64 + i386 ntdll.so + gdiplus.dll).
#
# Step 1: download Debian trixie wine32 and its i386 dependencies into an
#         isolated apt root and unpack them into $RUNTIME.
# Step 2: overlay the artifacts produced by tools/loong64/build-loong64.sh.
# Step 3: create host symlinks, the LATX bind mount and the fstab entry.
#
# Usage:
#   sudo tools/loong64/install-wine-loong64.sh [options]
#
# Options:
#   --workdir DIR       build directory (default: ~/wine-loong64-build)
#   --runtime DIR       i386 runtime (default: /opt/lat-i386-trixie)
#   --force-runtime     reinstall the Debian i386 runtime from scratch
#   --skip-runtime      keep the existing runtime, only apply the overlay
#   --skip-overlay      install only the Debian i386 runtime
#   --suite NAME        Debian suite (default: trixie)
#   --mirror URL        Debian mirror (default: https://deb.debian.org/debian)
#   --wine-version VER  pin wine/wine32 version (default: current trixie)
#
# LATX itself (the lat package providing latx-i386) is a host prerequisite.
set -euo pipefail

WORKDIR=${WORKDIR:-$HOME/wine-loong64-build}
RUNTIME=${WINE_RUNTIME:-/opt/lat-i386-trixie}
SUITE=${DEBIAN_SUITE:-trixie}
MIRROR=${DEBIAN_MIRROR:-https://deb.debian.org/debian}
SECURITY=${DEBIAN_SECURITY:-https://security.debian.org/debian-security}
WINE_VERSION=${WINE_VERSION:-}
FORCE_RUNTIME=0
SKIP_RUNTIME=0
SKIP_OVERLAY=0
ALL_UNIX=0

while [ $# -gt 0 ]; do
    case "$1" in
        --workdir) WORKDIR=$2; shift 2 ;;
        --runtime) RUNTIME=$2; shift 2 ;;
        --force-runtime) FORCE_RUNTIME=1; shift ;;
        --skip-runtime) SKIP_RUNTIME=1; shift ;;
        --skip-overlay) SKIP_OVERLAY=1; shift ;;
        --suite) SUITE=$2; shift 2 ;;
        --mirror) MIRROR=$2; shift 2 ;;
        --wine-version) WINE_VERSION=$2; shift 2 ;;
        --all-unix) ALL_UNIX=1; shift ;;
        -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

[ "$(id -u)" -eq 0 ] || { echo "请用 root 运行" >&2; exit 1; }
command -v latx-i386 >/dev/null || {
    echo "找不到 latx-i386，请先安装 Loongnix 的 lat 包" >&2
    exit 1
}

WINE_DIR=$RUNTIME/usr/lib/i386-linux-gnu/wine
MNT=/usr/gnemul/lat-i386

unmount_runtime() {
    if mountpoint -q "$MNT" 2>/dev/null; then
        umount "$MNT" 2>/dev/null || true
    fi
}

apply_overlay() {
    local server=$WORKDIR/server-build/server/wineserver
    local client=$WORKDIR/client-build

    [ -x "$server" ] || {
        echo "找不到 $server" >&2
        echo "请先运行: tools/loong64/build-loong64.sh all" >&2
        exit 1
    }
    [ -d "$client/dlls" ] || {
        echo "找不到 $client/dlls" >&2
        echo "请先运行: tools/loong64/build-loong64.sh all" >&2
        exit 1
    }
    [ -f "$client/dlls/gdiplus/i386-windows/gdiplus.dll" ] || {
        echo "找不到 $client/dlls/gdiplus/i386-windows/gdiplus.dll" >&2
        echo "请先运行: tools/loong64/build-loong64.sh all" >&2
        exit 1
    }

    echo "[overlay] 安装原生 wineserver64 ..."
    install -Dm755 "$server" "$RUNTIME/usr/lib/wine/wineserver64"

    if [ "$ALL_UNIX" = 1 ]; then
        echo "[overlay] 安装全部 i386 unix 模块（实验）..."
        echo "warning: replacing the whole unix set can trigger CEF/Flutter GPU crashes" >&2
        find "$client/dlls" -name '*.so' -type f \
            -exec cp -f {} "$WINE_DIR/i386-unix/" \;
    else
        echo "[overlay] 安装 ntdll.so ..."
        install -Dm644 "$client/dlls/ntdll/ntdll.so" \
            "$WINE_DIR/i386-unix/ntdll.so"
        echo "[overlay] 其余 unix 模块保留 Debian（全量替换会导致 CEF/Flutter GPU 崩溃）"
    fi

    echo "[overlay] 安装 gdiplus.dll（双线性缩放优化）..."
    install -Dm644 "$client/dlls/gdiplus/i386-windows/gdiplus.dll" \
        "$WINE_DIR/i386-windows/gdiplus.dll"

    # 其余 PE 模块保留 Debian：全量 PE 启动仍有 msacm32 初始化问题。
    echo "[overlay] 其余 PE 模块保留 Debian"
}

install_runtime() {
    local aptroot
    aptroot=$(mktemp -d /tmp/wine-i386-apt.XXXXXX)
    trap 'rm -rf "${aptroot:-}"' EXIT

    echo "[runtime] 准备独立 i386 apt 根: $aptroot"
    mkdir -p "$aptroot"/{etc/apt/sources.list.d,var/lib/apt/lists/partial,var/cache/apt/archives/partial,var/lib/dpkg}
    : > "$aptroot/var/lib/dpkg/status"
    {
        echo "deb [trusted=yes] $MIRROR $SUITE main"
        echo "deb [trusted=yes] $MIRROR $SUITE-updates main"
        echo "deb [trusted=yes] $SECURITY $SUITE-security main"
    } > "$aptroot/etc/apt/sources.list.d/trixie.list"

    local opts=(
        -o "Dir=$aptroot"
        -o "Dir::State::status=$aptroot/var/lib/dpkg/status"
        -o "APT::Architecture=i386"
        -o "APT::Architectures::=i386"
    )
    local pkgs=(wine32 wine fonts-wqy-microhei libgl1 libglx-mesa0 libvulkan1 bash coreutils)
    if [ -n "$WINE_VERSION" ]; then
        pkgs[0]="wine32=$WINE_VERSION"
        pkgs[1]="wine=$WINE_VERSION"
    fi

    echo "[runtime] 下载 Debian $SUITE i386 wine32 及依赖 ..."
    apt-get "${opts[@]}" update
    apt-get "${opts[@]}" -y -d --no-install-recommends install "${pkgs[@]}"

    echo "[runtime] 解包到 $RUNTIME ..."
    unmount_runtime
    rm -rf "$RUNTIME"
    mkdir -p "$RUNTIME"
    local f
    for f in "$aptroot"/var/cache/apt/archives/*.deb; do
        dpkg-deb -x "$f" "$RUNTIME"
    done
    rm -rf "$aptroot"
    trap - EXIT

    echo "[runtime] 修补 zlib1.dll ..."
    local mingw_arch wine_arch src out
    for mingw_arch in i686 x86_64; do
        wine_arch=$mingw_arch
        [ "$mingw_arch" = i686 ] && wine_arch=i386
        for src in "$RUNTIME"/usr/$mingw_arch-w64-mingw32/lib/zlib*.dll; do
            [ -e "$src" ] || continue
            out="$RUNTIME/usr/lib/i386-linux-gnu/wine/$wine_arch-windows/$(basename "$src")"
            head -c 64 "$src" > "$out"
            printf "%b" "Wine builtin DLL" >> "$out"
            printf "%b" "\0\0\0\0\0\0\0\0" >> "$out"
            printf "%b" "\0\0\0\0\0\0\0\0" >> "$out"
            tail -c +97 "$src" >> "$out"
        done
    done
}

setup_host() {
    echo "[host] 建立符号链接和 LATX bind mount ..."
    mkdir -p /usr/lib/i386-linux-gnu /usr/gnemul/lat-i386
    ln -sfn "$RUNTIME/usr/lib/wine" /usr/lib/wine
    ln -sfn "$RUNTIME/usr/lib/i386-linux-gnu/wine" /usr/lib/i386-linux-gnu/wine
    ln -sfn "$RUNTIME/usr/bin/wine-stable" /usr/bin/wine
    ln -sfn "$RUNTIME/usr/bin/wine-stable" /usr/bin/wine-stable
    ln -sfn "$RUNTIME/usr/bin/wineserver-stable" /usr/bin/wineserver

    unmount_runtime
    if ! mountpoint -q "$MNT"; then
        mount --bind "$RUNTIME" "$MNT"
    fi
    if ! grep -qE "^[[:space:]]*$RUNTIME[[:space:]]+$MNT[[:space:]]" /etc/fstab 2>/dev/null; then
        echo "$RUNTIME $MNT none bind,x-systemd.requires-mounts-for=/opt 0 0" >> /etc/fstab
    fi
}

if [ "$SKIP_RUNTIME" = 0 ]; then
    if [ "$FORCE_RUNTIME" = 1 ] || [ ! -d "$WINE_DIR/i386-unix" ]; then
        install_runtime
    else
        echo "[runtime] 已存在: $RUNTIME（--force-runtime 可重装）"
    fi
fi

if [ "$SKIP_OVERLAY" = 0 ]; then
    apply_overlay
fi

setup_host

echo
echo "完成。验证："
echo "  latx-i386 $MNT/usr/bin/wine-stable --version"
echo "  WINEPREFIX=\$HOME/.wine-test wine wineboot -u"
echo "  WINEPREFIX=\$HOME/.wine-test wine cmd /c echo OK"
