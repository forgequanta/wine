#!/bin/bash
# Build native LoongArch wineserver and the i386 Wine client for Wine 10.
#
# Usage:
#   tools/loong64/build-loong64.sh [command] [options]
#
# Commands:
#   check          check required tools and paths
#   sysroot        fetch the i386 development sysroot
#   host-tools     build native host tools (winebuild/widl/wrc/wmc/winegcc)
#   server         build the native LoongArch wineserver
#   client-ntdll   build only the i386 unix ntdll.so (quick check)
#   client         build the complete i386 client (unix + PE)
#   install        install wineserver and unix modules into the runtime
#   all            sysroot + host-tools + server + client
#   clean          remove the build directory
#
# Options:
#   --workdir DIR       build directory (default: $HOME/wine-loong64-build)
#   --runtime DIR       Debian i386 Wine runtime (default: /opt/lat-i386-trixie)
#   --jobs N            parallel jobs (default: nproc)
#   --install-server    install wineserver after build
#   --install-client    install unix .so modules into the runtime
#   --install-pe        also install PE modules (experimental)
#   --no-strip          keep debug symbols in wineserver
#
# Environment:
#   CLIENT_CFLAGS   override client CFLAGS
#   SERVER_CFLAGS   override server CFLAGS
#   ZIG             zig executable (default: zig)
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
WINE_SRC=$(cd "$SCRIPT_DIR/../.." && pwd)

WORKDIR=${WORKDIR:-$HOME/wine-loong64-build}
RUNTIME=${WINE_RUNTIME:-/opt/lat-i386-trixie}
JOBS=${JOBS:-$(nproc)}
ZIG=${ZIG:-zig}
STRIP_SERVER=1
INSTALL_SERVER=0
INSTALL_CLIENT=0
INSTALL_PE=0
ALL_UNIX=0

COMMAND=${1:-all}
shift || true
while [ $# -gt 0 ]; do
    case "$1" in
        --workdir) WORKDIR=$2; shift 2 ;;
        --runtime) RUNTIME=$2; shift 2 ;;
        --jobs) JOBS=$2; shift 2 ;;
        --install-server) INSTALL_SERVER=1; shift ;;
        --install-client) INSTALL_CLIENT=1; shift ;;
        --install-pe) INSTALL_CLIENT=1; INSTALL_PE=1; shift ;;
        --all-unix) ALL_UNIX=1; shift ;;
        --no-strip) STRIP_SERVER=0; shift ;;
        -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

SYSROOT=${SYSROOT:-$WORKDIR/i386-sysroot}
TOOLCHAIN=$WORKDIR/toolchain
HOST_BUILD=$WORKDIR/host-build
SERVER_BUILD=$WORKDIR/server-build
CLIENT_BUILD=$WORKDIR/client-build
RUNTIME_WINE=$RUNTIME/usr/lib/i386-linux-gnu/wine
NLS_SOURCE=$RUNTIME/usr/share/wine

SERVER_CFLAGS=${SERVER_CFLAGS:-"-O3 -march=la664 -mtune=la664 -flto=auto -fno-plt -fno-semantic-interposition -DNDEBUG -pipe"}
SERVER_LDFLAGS=${SERVER_LDFLAGS:-"-Wl,-O1 -Wl,--as-needed -flto=auto"}
CLIENT_CFLAGS=${CLIENT_CFLAGS:-"-O2 -g -fno-delete-null-pointer-checks"}

log()  { printf '\n=== %s ===\n' "$*"; }
die()  { echo "error: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }

common_configure_flags() {
    echo --disable-tests \
        --without-x --without-freetype --without-fontconfig \
        --without-alsa --without-pulse --without-oss --without-cups \
        --without-dbus --without-gnutls --without-gstreamer --without-krb5 \
        --without-netapi --without-opencl --without-opengl --without-pcap \
        --without-pcsclite --without-sane --without-udev --without-usb \
        --without-v4l2 --without-vulkan --without-wayland --without-coreaudio
}

check_tools() {
    need "$ZIG"
    need make
    need gcc
    need python3
    need curl
    need pkg-config
    need dpkg-deb

    LLVM_WINDRES=$(command -v llvm-windres-19 || command -v llvm-windres-18 || command -v llvm-windres || true)
    LLVM_DLLTOOL=$(command -v llvm-dlltool-19 || command -v llvm-dlltool-18 || command -v llvm-dlltool || true)
    [ -n "$LLVM_WINDRES" ] || die "llvm-windres not found (install llvm-19)"
    [ -n "$LLVM_DLLTOOL" ] || die "llvm-dlltool not found (install llvm-19)"
    export LLVM_WINDRES LLVM_DLLTOOL

    echo "wine source : $WINE_SRC"
    echo "work dir    : $WORKDIR"
    echo "runtime     : $RUNTIME"
    echo "zig         : $($ZIG version)"
    echo "windres     : $LLVM_WINDRES"
    echo "dlltool     : $LLVM_DLLTOOL"
}

gen_toolchain() {
    log "generate cross compiler wrappers"
    mkdir -p "$TOOLCHAIN/linux" "$TOOLCHAIN/mingw" "$TOOLCHAIN/lib"

    cat > "$TOOLCHAIN/linux/i686-linux-gnu-gcc" <<'EOF'
#!/bin/sh
exec zig cc -target x86-linux-gnu "$@"
EOF
    cat > "$TOOLCHAIN/linux/i686-linux-gnu-g++" <<'EOF'
#!/bin/sh
exec zig c++ -target x86-linux-gnu "$@"
EOF
    for t in ar ranlib; do
        cat > "$TOOLCHAIN/linux/i686-linux-gnu-$t" <<EOF
#!/bin/sh
exec zig $t "\$@"
EOF
    done
    cat > "$TOOLCHAIN/linux/i686-linux-gnu-strip" <<'EOF'
#!/bin/sh
exec zig objcopy --strip-all "$@"
EOF

    cat > "$TOOLCHAIN/mingw/i686-w64-mingw32-gcc" <<'EOF'
#!/bin/bash
case " $* " in
  *" -print-libgcc-file-name "*) echo "$(dirname "$0")/../lib/libgcc.a"; exit 0 ;;
esac
args=(); nostdlib=0; compile=0; has_o=0; src=""
while (($#)); do
  case "$1" in
    -target) shift 2 ;;
    --no-default-config) shift ;;
    -nostdlib) nostdlib=1; args+=("$1"); shift ;;
    -c) compile=1; args+=("$1"); shift ;;
    -o) has_o=1; args+=("$1"); shift; args+=("$1"); shift ;;
    -Wl,--entry,*) v="${1#-Wl,--entry,}"; v="${v#_}"
                   args+=("-Wl,--entry,$v"); shift ;;
    -Wl,-delayload,*) shift ;;
    -Wl,--large-address-aware|-Wl,--wine-builtin|-Wl,--kill-at|-Wl,--enable-stdcall-fixup|-Wl,--exclude-all-symbols|-Wl,--enable-auto-import|-Wl,--disable-auto-import|-Wl,--enable-runtime-pseudo-reloc) shift ;;
    *.c|*.cc|*.cpp) src="$1"; args+=("$1"); shift ;;
    *) args+=("$1"); shift ;;
  esac
done
if [ "$nostdlib" = 1 ]; then args+=("-Wl,-e,mainCRTStartup"); fi
if [ "$compile" = 1 ] && [ "$has_o" = 0 ] && [ -n "$src" ]; then
  args+=("-o" "${src%.*}.o")
fi
exec zig cc -L"$(dirname "$0")/../lib" -target x86-windows-gnu "${args[@]}"
EOF
    sed 's/zig cc/zig c++/' "$TOOLCHAIN/mingw/i686-w64-mingw32-gcc" > "$TOOLCHAIN/mingw/i686-w64-mingw32-g++"
    cat > "$TOOLCHAIN/mingw/i686-w64-mingw32-ar" <<'EOF'
#!/bin/sh
exec zig ar "$@"
EOF
    cat > "$TOOLCHAIN/mingw/i686-w64-mingw32-ranlib" <<'EOF'
#!/bin/sh
exec zig ranlib "$@"
EOF
    cat > "$TOOLCHAIN/mingw/i686-w64-mingw32-dlltool" <<'EOF'
#!/bin/sh
exec "${LLVM_DLLTOOL:-llvm-dlltool-19}" "$@"
EOF
    cat > "$TOOLCHAIN/mingw/i686-w64-mingw32-windres" <<'EOF'
#!/bin/sh
exec "${LLVM_WINDRES:-llvm-windres-19}" --target=i686-w64-mingw32 "$@"
EOF
    cat > "$TOOLCHAIN/mingw/i686-w64-mingw32-strip" <<'EOF'
#!/bin/sh
exec zig objcopy --strip-all "$@"
EOF
    chmod +x "$TOOLCHAIN"/linux/* "$TOOLCHAIN"/mingw/*

    if [ ! -s "$TOOLCHAIN/lib/libgcc.a" ]; then
        cat > "$TOOLCHAIN/lib/dummy.zig" <<'EOF'
export fn __dummy_gcc() void {}
EOF
        "$ZIG" build-lib -target x86-windows-gnu -fcompiler-rt -O ReleaseFast \
            -femit-bin="$TOOLCHAIN/lib/libgcc.a" "$TOOLCHAIN/lib/dummy.zig" >/dev/null
    fi
}

fetch_sysroot() {
    if [ -f "$SYSROOT/usr/include/X11/Xlib.h" ]; then
        log "sysroot already present: $SYSROOT"
        return
    fi
    log "fetch i386 sysroot -> $SYSROOT"
    SYSROOT="$SYSROOT" SYSROOT_CACHE="$SYSROOT-debs" \
        python3 "$SCRIPT_DIR/fetch-i386-sysroot.py"
}

build_host_tools() {
    log "build native host tools"
    check_tools
    gen_toolchain
    [ -f "$NLS_SOURCE/nls/locale.nls" ] || \
        die "Wine runtime data not found: $NLS_SOURCE/nls/locale.nls (use --runtime)"
    mkdir -p "$WORKDIR/share"
    ln -sfn "$NLS_SOURCE" "$WORKDIR/share/wine"

    if [ ! -f "$HOST_BUILD/Makefile" ]; then
        mkdir -p "$HOST_BUILD"
        ( cd "$HOST_BUILD" && \
          CFLAGS="-O2 -g" "$WINE_SRC/configure" \
            --prefix=/usr --bindir=/usr/lib/wine \
            --libdir=/usr/lib/i386-linux-gnu/wine \
            --datarootdir="$WORKDIR/share" \
            --enable-win64 --without-mingw \
            $(common_configure_flags) )
    fi
    ( cd "$HOST_BUILD" && make -C tools/winebuild -j"$JOBS" )
    ( cd "$HOST_BUILD" && make -C tools/widl      -j"$JOBS" )
    ( cd "$HOST_BUILD" && make -C tools/wrc       -j"$JOBS" )
    ( cd "$HOST_BUILD" && make -C tools/wmc       -j"$JOBS" )
    ( cd "$HOST_BUILD" && make -C tools/winegcc   -j"$JOBS" )
    [ -x "$HOST_BUILD/tools/winebuild/winebuild" ] || die "winebuild was not built"
}

build_server() {
    log "build native LoongArch wineserver"
    if [ ! -f "$SERVER_BUILD/Makefile" ]; then
        mkdir -p "$SERVER_BUILD"
        ( cd "$SERVER_BUILD" && \
          CFLAGS="$SERVER_CFLAGS" LDFLAGS="$SERVER_LDFLAGS" \
          "$WINE_SRC/configure" \
            --enable-win64 --without-mingw \
            $(common_configure_flags) )
    fi
    ( cd "$SERVER_BUILD" && make -C server -j"$JOBS" )
    [ -x "$SERVER_BUILD/server/wineserver" ] || die "server/wineserver was not built"
    if [ "$STRIP_SERVER" = 1 ]; then
        strip --strip-all "$SERVER_BUILD/server/wineserver"
    fi
    echo "wineserver: $SERVER_BUILD/server/wineserver"
}

client_env() {
    export PATH="$TOOLCHAIN/mingw:$TOOLCHAIN/linux:$PATH"
    export CC=i686-linux-gnu-gcc CXX=i686-linux-gnu-g++
    export CFLAGS="$CLIENT_CFLAGS"
    export CPPFLAGS="-I$SYSROOT/usr/include -I$SYSROOT/usr/include/freetype2 -I$SYSROOT/usr/include/fontconfig"
    export LDFLAGS="-L$SYSROOT/usr/lib/i386-linux-gnu"
    export PKG_CONFIG_LIBDIR="$SYSROOT/usr/lib/i386-linux-gnu/pkgconfig:$SYSROOT/usr/share/pkgconfig"
    export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"
    export LLVM_WINDRES LLVM_DLLTOOL
}

configure_client() {
    [ -d "$SYSROOT" ] || die "sysroot missing: $SYSROOT"
    [ -x "$HOST_BUILD/tools/winebuild/winebuild" ] || die "host tools missing; run host-tools first"
    gen_toolchain
    client_env
    if [ ! -f "$CLIENT_BUILD/Makefile" ]; then
        mkdir -p "$CLIENT_BUILD"
        ( cd "$CLIENT_BUILD" && "$WINE_SRC/configure" \
            --host=i686-linux-gnu --build=loongarch64-linux-gnu \
            --prefix=/usr --bindir=/usr/lib/wine \
            --libdir=/usr/lib/i386-linux-gnu/wine --datarootdir=/usr/share \
            --with-wine-tools="$HOST_BUILD" --with-mingw --disable-tests \
            --without-alsa --without-pulse --without-oss --without-cups \
            --without-dbus --without-gstreamer --without-krb5 --without-netapi \
            --without-opencl --without-pcap --without-pcsclite --without-sane \
            --without-udev --without-usb --without-v4l2 --without-vulkan \
            --without-wayland --without-coreaudio )
    fi
}

build_client_ntdll() {
    log "build i386 ntdll.so"
    configure_client
    ( cd "$CLIENT_BUILD" && rm -f dlls/ntdll/ntdll.so && \
      make -j"$JOBS" dlls/ntdll/ntdll.so )
    [ -f "$CLIENT_BUILD/dlls/ntdll/ntdll.so" ] || die "ntdll.so was not built"
    echo "ntdll.so: $CLIENT_BUILD/dlls/ntdll/ntdll.so"
}

build_client() {
    log "build complete i386 client (unix + PE)"
    configure_client
    # loader/wine-preloader cannot be linked by zig (-Ttext is rejected);
    # the Debian preloader is used instead, so tolerate that failure.
    ( cd "$CLIENT_BUILD" && make -k -j"$JOBS" ) || true
    for f in \
        dlls/ntdll/ntdll.so \
        dlls/win32u/win32u.so \
        dlls/winex11.drv/winex11.so \
        dlls/ntdll/i386-windows/ntdll.dll \
        dlls/kernel32/i386-windows/kernel32.dll \
        programs/wineboot/i386-windows/wineboot.exe
    do
        [ -f "$CLIENT_BUILD/$f" ] || die "missing client artifact: $f"
    done
    echo "client build: $CLIENT_BUILD"
}

install_server() {
    [ -x "$SERVER_BUILD/server/wineserver" ] || die "server not built"
    [ -d "$RUNTIME_WINE" ] || die "runtime not found: $RUNTIME_WINE"
    log "install wineserver -> $RUNTIME/usr/lib/wine/wineserver64"
    install -Dm755 "$SERVER_BUILD/server/wineserver" "$RUNTIME/usr/lib/wine/wineserver64"
}

install_client() {
    [ -d "$CLIENT_BUILD" ] || die "client not built"
    [ -d "$RUNTIME_WINE" ] || die "runtime not found: $RUNTIME_WINE"
    log "install ntdll.so -> $RUNTIME_WINE/i386-unix"
    if [ "$ALL_UNIX" = 1 ]; then
        find "$CLIENT_BUILD/dlls" -name '*.so' -type f \
            -exec cp -f {} "$RUNTIME_WINE/i386-unix/" \;
    else
        install -Dm644 "$CLIENT_BUILD/dlls/ntdll/ntdll.so" \
            "$RUNTIME_WINE/i386-unix/ntdll.so"
    fi
    if [ "$INSTALL_PE" = 1 ]; then
        log "install PE modules (experimental) -> $RUNTIME_WINE/i386-windows"
        find "$CLIENT_BUILD/dlls" "$CLIENT_BUILD/programs" \
            -path '*/i386-windows/*' -type f \
            \( -name '*.dll' -o -name '*.exe' -o -name '*.drv' -o -name '*.sys' \) \
            -exec cp -f {} "$RUNTIME_WINE/i386-windows/" \;
        echo "warning: the full PE set is not yet able to boot wineboot" >&2
    fi
}

case "$COMMAND" in
    check)       check_tools; gen_toolchain ;;
    sysroot)     fetch_sysroot ;;
    host-tools)  build_host_tools ;;
    server)      build_server ;;
    client-ntdll) build_client_ntdll ;;
    client)      build_client ;;
    install)     install_server; install_client ;;
    all)
        check_tools
        fetch_sysroot
        build_host_tools
        build_server
        build_client
        ;;
    clean)
        log "remove $WORKDIR"
        rm -rf "$WORKDIR"
        ;;
    *)
        echo "unknown command: $COMMAND" >&2
        exit 2
        ;;
esac

if [ "$INSTALL_SERVER" = 1 ]; then install_server; fi
if [ "$INSTALL_CLIENT" = 1 ]; then install_client; fi

log "done: $COMMAND"
