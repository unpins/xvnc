# Linux (static-musl) derivation: TigerVNC trimmed to Xvnc, vncpasswd and
# x0vncserver (no fltk viewer, PAM, wayland, h264, nls), built static, with the
# in-process xkbcomp blob + the VFS reader (vfs.c/miniz) linked into Xvnc. It
# does NOT fold, embed or strip — the engine folds the three programs into one
# binary from their link sidecars and embeds the data and man pages.
#
# TigerVNC is a two-stage build: CMake builds common/ (rfb/rdr/core/network/
# unixcommon C++ libs) plus vncpasswd and x0vncserver, then nixpkgs' postBuild
# overlays the xorg-server source, patches it (unix/xserver21.patch),
# autoreconf + ./configure + make → the hw/vnc/Xvnc DDX. We fully replace that
# postBuild to repoint paths at /zip, patch RunXkbComp to compile in-process,
# and bind the server's file I/O to the VFS.
#
# `static` is a target static-musl pkg set (native or cross) with staticFixes;
# `pkgs` is the build-host-aware nixpkgs (build-host tools via pkgs.buildPackages);
# `xkbcompObj` is the matching linux-xkbcomp.nix blob; `man` the curated pages.
{ ulib, static, pkgs, xkbcompObj, man }:
let
  bpkgs = pkgs.buildPackages;

  # The file ops the VFS fronts, renamed in the IR (ulib.vfsBindFns). An
  # `ld --wrap` would bind the whole link, which the fold does not replay.
  vfsSyms = [ "open" "stat" "lstat" "access" "fopen" "opendir" "readdir" "closedir" ];

  drop = names: inputs: builtins.filter
    (x: !(builtins.elem (x.pname or x.name or "") names)) inputs;
  # Xvnc is headless: drop the GL stack (also kills the pkgsStatic SDL3-broken
  # eval pulled via ffmpeg/mesa), dbus/systemd/udev, PAM, the fltk viewer, h264.
  junk = [ "fltk" "libGLU" "glu" "libepoxy" "libglvnd" "mesa" "mesa-gl-headers"
           "mesa-libgbm" "SDL2" "SDL3" "ffmpeg" "ffmpeg-full"
           "pam" "linux-pam" "pipewire" "wayland" "libpciaccess" "libxshmfence"
           "dbus" "systemd" "systemd-minimal-libs" "libunwind"
           # Runtime tooling for the dropped vncserver/vncviewer wrappers — Xvnc
           # itself never uses them. They build on native/i686 but fail cross on
           # some arches (perl/openssh ld errors), so drop them everywhere.
           "perl" "openssh" "xterm" "xauth" "tab-window-manager" "xsetroot"
           # Secure RPC (SUN-DES-1) is a build-only ghost here: the xserver's
           # --enable-secure-rpc probe is `auto` and has never succeeded on
           # static-musl, so the shipped binary carries none of it — measured on
           # the gcc-era artifact, which has 0 occurrences of SUN-DES-1, authdes,
           # netname or rpcauth. libtirpc arrives via propagatedBuildInputs and
           # drags the whole krb5 build in for nothing, and under the engine krb5
           # does not even link: its krb5kdc LTO link dies on `undefined symbol:
           # malloc`, with lld noting that the near-miss `calloc` IS defined in
           # the same .lto.o. Cutting the dep is the fix; `--disable-secure-rpc`
           # below pins the probe so the result is stated, not stumbled into.
           "libtirpc" ];
in
(static.tigervnc.override {
  # Cut the wayland/pipewire/SDL3 chain at the arg level.
  waylandSupport = false;
  # openssh is interpolated into vncviewer.cxx by the nixpkgs postPatch
  # (${openssh}/bin/ssh), forcing a cross build even though we drop the viewer.
  # Use the build-host one (cached, never ends up in Xvnc).
  openssh = bpkgs.openssh;
}).overrideAttrs (o: {
  pname = "xvnc";
  # autoreconf needs xtrans's aclocal macros (XTRANS_CONNECTION_FLAGS); xtrans is
  # header+m4 only (arch-independent) so the build-host pkg serves cross too.
  nativeBuildInputs = (o.nativeBuildInputs or []) ++ [ bpkgs.xtrans ];
  cmakeFlags = (o.cmakeFlags or []) ++ [
    "-DBUILD_VIEWER=0" "-DENABLE_NLS=0" "-DENABLE_H264=0"
  ];
  patches = (o.patches or [ ]) ++ [
    ./patches/tigervnc-xvnc-only.patch ./patches/tigervnc-x0vncserver.patch
  ];
  postPatch = (o.postPatch or "") + ''
    cp ${./UnixPasswordValidator-stub.cxx} common/rfb/UnixPasswordValidator.cxx
  '';
  # Full replacement of the nixpkgs postBuild (autotools xserver hw/vnc → Xvnc):
  #   - paths repointed to the embedded /zip VFS
  #   - RunXkbComp patched to compile in-process
  #   - --disable-glx (GL stack dropped)
  #   - the server's file I/O renamed to the VFS shims in the IR, then relinked
  postBuild = ''
    # -DNDEBUG: miniz's MZ_ASSERT is plain assert(), and clang keeps its __FILE__
    # cstring — the vfsCore store path — in .rodata, where it survives strip as a
    # live runtime reference. gcc -O2 elided it, so this build was ref-clean
    # without NDEBUG until the engine put Linux on clang; darwin has carried the
    # flag from the start for exactly this reason.
    vfsdir=$NIX_BUILD_TOP/vfsobj; mkdir -p $vfsdir
    $CC -O2 -DNDEBUG -DMINIZ_USE_ZSTD -DUNPIN_VFS_SELF -DUNPIN_VFS_DIRS -DUNPIN_VFS_NOWRAP \
      -I${ulib.vfsCore} -c ${ulib.vfsCore}/vfs.c -o $vfsdir/vfs.o
    $CC -O2 -DNDEBUG -DMINIZ_USE_ZSTD -I${ulib.vfsCore} -c ${ulib.vfsCore}/miniz.c -o $vfsdir/miniz.o
    $CC -O2 -DNDEBUG -DMINIZ_USE_ZSTD -DUNPIN_ZSTD_VENDORED -I${ulib.vfsCore} \
      -c ${ulib.vfsCore}/unpin_zstd.c -o $vfsdir/unpin_zstd.o

    MT=${ulib.unpinToolchain pkgs.stdenv.buildPlatform.system}/bin/llvm
    ${ulib.vfsBindFns { syms = vfsSyms; }}
    ${ulib.vfsBindArchiveFns}
    # Not a warning: an input that is not bitcode renames nothing, and the
    # server then reads the real filesystem for /zip and finds no keymaps.
    bcrewriteAll() { # $1 = archive
      local n; n=$($MT ar t "$1" | wc -l)
      [ "$n" -gt 0 ] || { echo "FATAL: $1 is empty" >&2; exit 1; }
      local d; d=$(mktemp -d); ( cd "$d" && $MT ar x "$(readlink -f "$1")" )
      for m in "$d"/*; do isbc "$m" || { echo "FATAL: $1: $(basename "$m") is not bitcode" >&2; exit 1; }; done
      rm -rf "$d"; bcrewriteArchive "$1"
    }
    # The fonts and the keymap compiler read /zip from their own code: a private
    # renamed copy of libXfont2, and of the xkbcomp blob.
    cp ${static.libxfont_2}/lib/libXfont2.a $vfsdir/libXfont2_vfs.a
    chmod +w $vfsdir/libXfont2_vfs.a
    bcrewriteAll $vfsdir/libXfont2_vfs.a
    cp ${xkbcompObj}/xkbcomp_localized.o $vfsdir/xkbcomp_vfs.o
    chmod +w $vfsdir/xkbcomp_vfs.o
    isbc $vfsdir/xkbcomp_vfs.o || { echo "FATAL: xkbcomp blob is not bitcode" >&2; exit 1; }
    bcrewrite $vfsdir/xkbcomp_vfs.o

    export NIX_CFLAGS_COMPILE="$NIX_CFLAGS_COMPILE -Wno-error=int-to-pointer-cast -Wno-error=pointer-to-int-cast"
    export CXXFLAGS="$CXXFLAGS -fpermissive"
    tar xf ${bpkgs.xorg-server.src}
    cp -R xorg*/* unix/xserver
    pushd unix/xserver
    patch -p1 < "$source_top/unix/xserver21.patch"

    patch -p1 < ${./patches/xserver-ddxload-memfd.patch}

    autoreconf -vfi
    # XORG_PROG_RAWCPP feeds the raw preprocessor a conftest on STDIN with no
    # filename; the engine cc-wrapper's `cpp` answers "no input files" and the
    # probe aborts ("defines unix with or without -undef"). RAWCPP only
    # preprocesses the xserver's host-independent .man text, so the build-host
    # cpp is the right tool. (xvfb is meson and never runs this probe.)
    export RAWCPP=${bpkgs.stdenv.cc}/bin/cpp
    ./configure $configureFlags --disable-devel-docs --disable-docs \
        --disable-xorg --disable-xnest --disable-xvfb --disable-dmx \
        --disable-xwin --disable-xephyr --disable-kdrive --with-pic \
        --disable-xorgcfg --disable-xprint --disable-static \
        --enable-composite --disable-xtrap --enable-xcsecurity \
        --disable-afb --disable-cfb --disable-mfb \
        --disable-xwayland \
        --disable-config-dbus --disable-config-udev --disable-config-hal \
        --disable-xevie \
        --disable-secure-rpc \
        --disable-dri --disable-dri2 --disable-dri3 --disable-glx \
        --enable-install-libxf86config \
        --prefix="$out" --disable-unit-tests \
        --with-xkb-path=/zip/xkb \
        --with-xkb-bin-directory=/usr/bin \
        --with-xkb-output=/tmp \
        --with-default-font-path=/zip/fonts/misc

    # On Xvnc's own link line, not NIX_LDFLAGS: the fold reads each program's
    # inputs from the line its link was given, and nothing else links these.
    # The renamed libXfont2 comes first, so it wins over the store -lXfont2.
    xvncld="\$(LD_EXPORT_SYMBOLS_FLAG) $vfsdir/libXfont2_vfs.a $vfsdir/vfs.o \
      $vfsdir/miniz.o $vfsdir/unpin_zstd.o $vfsdir/xkbcomp_vfs.o"
    make TIGERVNC_SRC=$src TIGERVNC_BUILDDIR=`pwd`/../.. -j$NIX_BUILD_CORES \
      Xvnc_LDFLAGS="$xvncld"

    echo "=== renaming the server's file I/O (IR), relinking Xvnc ==="
    find . -name '*.a' -print | while read -r a; do bcrewriteArchive "$a"; done
    for ob in $(find hw/vnc -name '*.o'); do isbc "$ob" && bcrewrite "$ob"; done
    rm -f hw/vnc/Xvnc
    make TIGERVNC_SRC=$src TIGERVNC_BUILDDIR=`pwd`/../.. -C hw/vnc Xvnc_LDFLAGS="$xvncld"

    nmout="$($MT nm hw/vnc/Xvnc)"
    for sym in unpinvfs_open unpin_xkbcomp_main; do
      grep -qw "$sym" <<<"$nmout" || { echo "FATAL: $sym not in Xvnc" >&2; exit 1; }
    done
    popd
  '';

  buildInputs = drop junk (o.buildInputs or [])
    ++ [ static.libtasn1 static.libidn2 static.libunistring static.gmp ];
  propagatedBuildInputs = drop junk (o.propagatedBuildInputs or []);
  # Static gnutls's full transitive tail after -lgnutls, and libX11's (xcb) and
  # libXrandr's for x0vncserver — appended, not force-linked, so the bare CMake
  # compiler probe ignores them.
  env = (o.env or {}) // {
    NIX_LDFLAGS = (o.env.NIX_LDFLAGS or "")
      + " -ltasn1 -lidn2 -lunistring -lhogweed -lnettle -lgmp"
      + " -lXrender -lxcb -lXau -lXdmcp";
  };

  # The programs under their build-tree names (the fold reads their link
  # sidecars, not these files) and one man page per announced name.
  installPhase = ''
    runHook preInstall
    install -Dm755 unix/xserver/hw/vnc/Xvnc $out/bin/Xvnc
    install -Dm755 unix/vncpasswd/vncpasswd $out/bin/vncpasswd
    install -Dm755 unix/x0vncserver/x0vncserver $out/bin/x0vncserver
    mkdir -p $out/share
    cp -r ${man}/share/man $out/share/
    chmod -R u+w $out/share
    runHook postInstall
  '';
  postInstall = "";

  meta = (o.meta or {}) // { platforms = pkgs.lib.platforms.all; };

  postFixup = (o.postFixup or "") + ''
    rm -rf $out/nix-support
  '';
})
