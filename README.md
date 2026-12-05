# LoongArch Wine 10 branch (native wineserver + i386 client)

This branch is based on **Wine 10.0** and targets the following setup:

```text
i386 Windows application
  -> i386 Wine 10 client (built with zig, translated by LATX)
  -> native LoongArch wineserver64
  -> Loongnix 25 / loong64
```

Both parts are built on loong64:

- **server**: native 64-bit LoongArch `wineserver`, removing the LATX
  translation overhead of the i386 `wineserver32`;
- **client**: i386 unix modules (`.so`) and optionally PE modules
  (`.dll/.exe`) cross-compiled with zig.

## Changes

Server:

- recognize `loongarch64` in `configure` / `configure.ac`;
- report `IMAGE_FILE_MACHINE_I386` from the native server;
- add LoongArch 64-bit Windows type definitions for the server build;
- apply Debian's `server_tmpdir` patch so the server uses
  `/run/user/<uid>/wine` like the Debian client;
- match Debian's `SERVER_PROTOCOL_VERSION` (1);
- separate 4K protocol/image page size from the host page size, so the
  server works on 16K-page LoongArch kernels.

Client:

- backport Debian's module entry point relocation fix (needed on 16K
  pages and with image relocation);
- apply Debian's `fstype` fix for built-in fonts;
- register `wine/server_tmpdir.h` so `makedep` finds it;
- optimize `NtYieldExecution` by dropping two `getrusage` calls from
  every timed wait;
- apply selected wine-staging performance patches:
  - `ntdll`: reuse async file I/O structures instead of reallocating;
  - `server`: do not wake waiters before a terminated thread is gone;
  - `server`: fix `GetMessage` after a previous `PeekMessage`;
  - `gdiplus`: remove `ceilf`/`floorf` from bilinear scaling and use
    pre-multiplied ARGB data.

## Build

Requirements:

- Loongnix 25 / loong64;
- `zig` 0.17 or newer;
- LLVM 19 tools (`llvm-windres-19`, `llvm-dlltool-19`);
- `python3`, `curl`, `pkg-config`, `dpkg-deb`;
- a Debian i386 Wine runtime, by default `/opt/lat-i386-trixie`
  (used for `nls` data and deployment).

Run the full build:

```sh
tools/loong64/build-loong64.sh all
```

The script creates a work directory (`~/wine-loong64-build` by default)
containing the generated cross compiler wrappers, the i386 sysroot, the
native host tools, the server build and the client build.

Useful commands:

```sh
tools/loong64/build-loong64.sh check
tools/loong64/build-loong64.sh sysroot
tools/loong64/build-loong64.sh host-tools
tools/loong64/build-loong64.sh server
tools/loong64/build-loong64.sh client-ntdll
tools/loong64/build-loong64.sh client
```

`build-loong64.sh` only builds; installation is handled by the separate
installer described below.

Paths can be overridden:

```sh
tools/loong64/build-loong64.sh all \
  --workdir /home/wgq/wine-build \
  --runtime /opt/lat-i386-trixie \
  --jobs 8
```

## Install

After building, install a complete Wine runtime with:

```sh
sudo tools/loong64/install-wine-loong64.sh --workdir ~/wine-loong64-build
```

The script performs two steps:

1. downloads Debian trixie `wine 10.0~repack` and its i386 dependencies
   into an isolated apt root, unpacks them into `/opt/lat-i386-trixie`
   (the host dpkg database is not modified);
2. overlays the native `wineserver64`, the i386 `ntdll.so` and the
   `gdiplus.dll` PE module built by `build-loong64.sh`, then creates the
   host symlinks and the LATX bind mount. The other unix modules and PE
   modules stay from Debian: replacing the whole unix set triggers
   CEF/Flutter GPU crashes, and the full PE set still fails during
   `msacm32` initialization.

Useful options:

```sh
--runtime DIR        runtime path (default /opt/lat-i386-trixie)
--force-runtime      reinstall the Debian i386 runtime from scratch
--skip-runtime       keep the runtime, only apply the overlay
--skip-overlay       install only the Debian i386 runtime
--wine-version VER   pin wine/wine32 version
--all-unix           overlay all unix modules (experimental)
```

LATX (the `lat` package) is a host prerequisite. The per-user Wine prefix
is not installed. Only `gdiplus.dll` is overlaid from the PE set; the rest
stays from Debian because the full PE set still fails during `msacm32`
initialization.

## Status

- native `wineserver64`: validated with the Debian i386 client;
- `ntdll.so` + native server: validated (`wineboot`, `wine cmd`, WeCom);
- full PE module replacement: builds, but `wineboot` still fails during
  `msacm32`/activation context initialization, so the runtime keeps the
  Debian PE modules and only overlays `gdiplus.dll`;
- unix modules: only `ntdll.so` is overlaid; replacing the whole unix set
  triggers CEF/Flutter GPU page faults;
- `gdiplus` scaling benchmark under LATX: about 76 s for 3000 high-quality
  bilinear scalings with the Debian DLL vs about 53 s with this build
  (about 30% faster);
- esync (`WINEESYNC=1`) was evaluated but makes WeCom exit after startup,
  so it is not included.

Notes:

- The server must be started by the Wine client, not manually.
- Clean `AppData/Local/Temp/temp_profile_*` in the Wine prefix before
  starting WeCom if a previous instance was killed.
- Do **not** enable `LATX_AOT_WINE_PEFILES_CACHE`; generating AOT for large
  PE files can freeze the UI on first run.
- This is an experimental compatibility branch, not upstream Wine.

## Verification

A clean clone was built with `tools/loong64/build-loong64.sh all` using an
empty `HOME` and an empty work directory:

- `wineboot -u` completed and populated 842 files in `system32`;
- `wine cmd /c echo` works;
- `NtYieldExecution` contains no `getrusage` calls; a timed-wait
  microbenchmark measured about 26.8 us vs 29.9 us for the Debian
  ntdll (about -10%);
- a 20000-iteration SuspendThread/ResumeThread stress test passes;
- WeCom starts with the expected window; settled idle CPU is about 4%
  for `UIThread` and 4% for the native `wineserver64`, with no page
  fault, GPU crash or error dialog;
- the patched `gdiplus.dll` is loaded by WeCom and makes the bilinear
  scaling benchmark about 30% faster;
- all PE modules build, but only `gdiplus.dll` is installed because the
  full PE set still fails during `msacm32` initialization.

The clean build used only the documented prerequisites (zig, LLVM 19,
python3/curl/pkg-config/dpkg-deb and the Debian i386 Wine runtime); it
did not depend on the maintainer's wrappers, previous build trees or
installed sysroot.

---

## INTRODUCTION

Wine is a program which allows running Microsoft Windows programs
(including DOS, Windows 3.x, Win32, and Win64 executables) on Unix.
It consists of a program loader which loads and executes a Microsoft
Windows binary, and a library (called Winelib) that implements Windows
API calls using their Unix, X11 or Mac equivalents.  The library may also
be used for porting Windows code into native Unix executables.

Wine is free software, released under the GNU LGPL; see the file
LICENSE for the details.


## QUICK START

From the top-level directory of the Wine source (which contains this file),
run:

```
./configure
make
```

Then either install Wine:

```
make install
```

Or run Wine directly from the build directory:

```
./wine notepad
```

Run programs as `wine program`. For more information and problem
resolution, read the rest of this file, the Wine man page, and
especially the wealth of information found at https://www.winehq.org.


## REQUIREMENTS

To compile and run Wine, you must have one of the following:

- Linux version 2.6.22 or later
- FreeBSD 12.4 or later
- Solaris x86 9 or later
- NetBSD-current
- Mac OS X 10.12 or later

As Wine requires kernel-level thread support to run, only the operating
systems mentioned above are supported.  Other operating systems which
support kernel threads may be supported in the future.

**FreeBSD info**:
  See https://wiki.freebsd.org/Wine for more information.

**Solaris info**:
  You will most likely need to build Wine with the GNU toolchain
  (gcc, gas, etc.). Warning : installing gas does *not* ensure that it
  will be used by gcc. Recompiling gcc after installing gas or
  symlinking cc, as and ld to the gnu tools is said to be necessary.

**NetBSD info**:
  Make sure you have the USER_LDT, SYSVSHM, SYSVSEM, and SYSVMSG options
  turned on in your kernel.

**Mac OS X info**:
  You need Xcode/Xcode Command Line Tools or Apple cctools.  The
  minimum requirements for compiling Wine are clang 3.8 with the
  MacOSX10.10.sdk and mingw-w64 v8.  The MacOSX10.14.sdk and later can
  only build wine64.

**Supported file systems**:
  Wine should run on most file systems. A few compatibility problems
  have also been reported using files accessed through Samba. Also,
  NTFS does not provide all the file system features needed by some
  applications.  Using a native Unix file system is recommended.

**Basic requirements**:
  You need to have the X11 development include files installed
  (called xorg-dev in Debian and libX11-devel in Red Hat).
  Of course you also need make (most likely GNU make).
  You also need flex version 2.5.33 or later and bison.

**Optional support libraries**:
  Configure will display notices when optional libraries are not found
  on your system. See https://gitlab.winehq.org/wine/wine/-/wikis/Building-Wine
  for hints about the packages you should install. On 64-bit
  platforms, you have to make sure to install the 32-bit versions of
  these libraries.


## COMPILATION

To build Wine, do:

```
./configure
make
```

This will build the program "wine" and numerous support libraries/binaries.
The program "wine" will load and run Windows executables.
The library "libwine" ("Winelib") can be used to compile and link
Windows source code under Unix.

To see compile configuration options, do `./configure --help`.

For more information, see https://gitlab.winehq.org/wine/wine/-/wikis/Building-Wine


## SETUP

Once Wine has been built correctly, you can do `make install`; this
will install the wine executable and libraries, the Wine man page, and
other needed files.

Don't forget to uninstall any conflicting previous Wine installation
first.  Try either `dpkg -r wine` or `rpm -e wine` or `make uninstall`
before installing.

Once installed, you can run the `winecfg` configuration tool. See the
Support area at https://www.winehq.org/ for configuration hints.


## RUNNING PROGRAMS

When invoking Wine, you may specify the entire path to the executable,
or a filename only.

For example, to run Notepad:

```
wine notepad            (using the search Path as specified in
wine notepad.exe         the registry to locate the file)

wine c:\\windows\\notepad.exe      (using DOS filename syntax)

wine ~/.wine/drive_c/windows/notepad.exe  (using Unix filename syntax)

wine notepad.exe readme.txt          (calling program with parameters)
```

Wine is not perfect, so some programs may crash. If that happens you
will get a crash log that you should attach to your report when filing
a bug.


## GETTING MORE INFORMATION

- **WWW**: A great deal of information about Wine is available from WineHQ at
	https://www.winehq.org/ : various Wine Guides, application database,
	bug tracking. This is probably the best starting point.

- **FAQ**: The Wine FAQ is located at https://gitlab.winehq.org/wine/wine/-/wikis/FAQ

- **Wiki**: The Wine Wiki is located at https://gitlab.winehq.org/wine/wine/-/wikis/

- **Gitlab**: Wine development is hosted at https://gitlab.winehq.org

- **Mailing lists**:
	There are several mailing lists for Wine users and developers; see
	https://gitlab.winehq.org/wine/wine/-/wikis/Forums for more
	information.

- **Bugs**: Report bugs to Wine Bugzilla at https://bugs.winehq.org
	Please search the bugzilla database to check whether your
	problem is already known or fixed before posting a bug report.

- **IRC**: Online help is available at channel `#WineHQ` on irc.libera.chat.
