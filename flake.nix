{
  description = "Xvnc (the TigerVNC X server) as a single self-contained binary";

  nixConfig = {
    extra-substituters = [ "https://unpins.cachix.org" ];
    extra-trusted-public-keys = [ "unpins.cachix.org-1:DDaShjbZ8VvcqxeTcAU3kV9vxZQBlyb7V/uLBHfTynI=" ];
  };

  inputs.unpins-lib.url = "github:unpins/nix-lib";
  inputs.nixpkgs.follows = "unpins-lib/nixpkgs";

  # Xvnc (the TigerVNC X server) plus vncpasswd (and x0vncserver on Linux) as
  # one self-contained binary — TigerVNC trimmed to those programs, the whole
  # client-side xkbcomp compiled in-process (every RMLVO keymap), the
  # xkeyboard-config tree + core bitmap fonts embedded in the binary's EOF ZIP
  # and served by the unpin-vfs, no /nix/store closure.
  #
  # Three structurally different platform paths:
  #   - Linux (static-musl, every arch): see linux.nix.
  #   - macOS (Mach-O, libSystem-only): an autotools relink against a
  #     dynamic-base build with pkgsStatic libs; see darwin.nix.
  #   - Windows (Cosmopolitan APE → PE): cosmo's native zipos VFS; see cosmo/.
  # On Linux and macOS the VFS binds by IR rename and the engine folds the
  # programs into one binary named `xvnc`; Windows folds them in cosmo/ from
  # `winTable`. The upstream `Xvnc` name stays reachable: an alias on Linux,
  # and the case-insensitive filesystems of macOS and Windows resolve it to
  # `xvnc` on their own.
  outputs = { self, unpins-lib, nixpkgs }:
    let
      ulib = unpins-lib.lib;
      lib = nixpkgs.lib;

      # Arch-independent runtime data (XKB rules/symbols text + .pcf.gz bitmap
      # fonts). Pull the x86_64-linux copies so cross/darwin builders don't rebuild
      # pure data; identical bytes either way.
      dataPkgs = nixpkgs.legacyPackages."x86_64-linux";

      # Curated man tree: one page per announced name. The autotools xserver
      # build leaves no harvestable Xvnc.1 in share/man, so every page comes
      # from nixpkgs' tigervnc (arch-independent text, a substitutable
      # x86_64-linux download), minus the programs we do not ship.
      #
      # The server is announced as `xvnc` everywhere and also as `Xvnc` on
      # Linux, so it gets both pages there and only `xvnc.1` elsewhere. Two
      # names differing only in case cannot share a directory on the macOS
      # store volume, which folds case: writing `xvnc.1` next to `Xvnc.1`
      # overwrites it. That is also why the upstream spelling is a Linux-only
      # alias — on macOS and Windows `Xvnc` already resolves to `xvnc`.
      #
      # buildPackages.runCommand: the tree must build on the build host, or
      # the aarch64 CI runner (aarch64-linux native + armv7l cross) hits a
      # platform mismatch.
      manSrc = "${dataPkgs.tigervnc.man or dataPkgs.tigervnc}/share/man/man1";
      mkCuratedMan = { pkgs, isLinux ? pkgs.stdenv.hostPlatform.isLinux }:
        pkgs.buildPackages.runCommand "xvnc-man" { } (''
          d=$out/share/man/man1; mkdir -p $d
          gzip -dc ${manSrc}/Xvnc.1.gz > $d/xvnc.1
          gzip -dc ${manSrc}/vncpasswd.1.gz > $d/vncpasswd.1
        '' + lib.optionalString isLinux ''
          cp $d/xvnc.1 $d/Xvnc.1
          gzip -dc ${manSrc}/x0vncserver.1.gz > $d/x0vncserver.1
        '');
      # Windows always cross-builds on x86_64-linux.
      winMan = mkCuratedMan { pkgs = dataPkgs; isLinux = false; };

      # The programs of the one binary. x0vncserver shares an existing X
      # display, so it is an X client: Linux only, where the X client
      # libraries link static.
      programs = [
        { name = "xvnc"; linkName = "Xvnc";
          aliases = [ { name = "Xvnc"; supportedTarget = p: p.isLinux; } ]; }
        { name = "vncpasswd"; }
        { name = "x0vncserver"; supportedTarget = p: p.isLinux; }
      ];
      # What the Windows .exe dispatches (cosmo/default.nix renders its
      # dispatcher from this, and CI reads it as the windows declaration).
      winTable = ulib.multicallTable {
        name = "xvnc";
        applets = [ { name = "xvnc"; } { name = "vncpasswd"; } ];
      };

      # pkgsStatic leaf fixes: libxcvt hardcodes a shared object that can't link
      # the static-only crt; libfontenc bakes its encodingsdir as an embedded
      # /nix/store string → pin to /zip. riscv64 has no libjpeg-turbo SIMD impl but
      # simdcoverage.c still references the jsimd_can_* funcs → disable SIMD there.
      staticFixes = selfP: superP: {
        libxcvt = superP.libxcvt.overrideAttrs (o: {
          patches = (o.patches or [ ]) ++ [ ./patches/libxcvt-static-library.patch ];
          mesonFlags = (o.mesonFlags or [ ]) ++ [ "-Ddefault_library=static" ];
        });
        libfontenc = superP.libfontenc.overrideAttrs (o: {
          configureFlags = (o.configureFlags or [ ]) ++ [
            "--with-fontrootdir=/zip/fonts"
            "--with-encodingsdir=/zip/fonts/encodings"
          ];
        });
        # pixman's test/demo programs are not shipped, and `matrix-test` does its
        # reference math in `__float128` — whose soft-float builtins compiler-rt
        # cannot supply on i386 (they are gated on `__int128`, which 32-bit x86
        # lacks; libgcc had its own). Under the engine the i686 link therefore
        # fails on __divtf3/__floatditf/__trunctfxf2/…. The cosmo leaf fixes below
        # already drop them for the same reason.
        pixman = superP.pixman.overrideAttrs (o: {
          mesonFlags = (o.mesonFlags or [ ]) ++ [ "-Dtests=disabled" "-Ddemos=disabled" ];
        });
      } // lib.optionalAttrs (superP.stdenv.hostPlatform.parsed.cpu.name == "riscv64") {
        libjpeg_turbo = superP.libjpeg_turbo.overrideAttrs (o: {
          cmakeFlags = (o.cmakeFlags or [ ]) ++ [ "-DWITH_SIMD=0" ];
        });
      };

      # The X stack libs are marked `badPlatforms = static` (and pkgsStatic.python3
      # `broken`) in nixpkgs even though they build + link fine static (the spike
      # proved the whole Xvnc closure does). mkStandaloneFlake's pkgs doesn't set
      # the escape hatches, so re-derive the set from the SAME nixpkgs with them.
      allowUnsup = pkgs:
        let hp = pkgs.stdenv.hostPlatform; bp = pkgs.stdenv.buildPlatform; in
        import nixpkgs ({
          system = bp.system;
          # `allowBroken` used to sit here too. nixpkgs replaced it with
          # `problems.handlers`, so it went inert without a word and took the
          # whole darwin matrix with it (tigervnc is `broken = isDarwin`); the
          # fix is a per-derivation `meta.broken = false` in darwin.nix, where
          # it is a claim about this recipe rather than a blanket amnesty.
          config = {
            allowUnsupportedSystem = true;
            problems.handlers.python3.broken = "ignore";
          };
        } // lib.optionalAttrs (hp != bp) { crossSystem = { config = hp.config; }; });

      # Cosmo (Windows) leaf fixes — the X-stack chains that don't cross-build under
      # cosmocc, plus the gnutls slim. libxcvt static; pixman drops the
      # libpng/zlib-probing demos.
      xvncCosmoFixes = final: prev: {
        # freetype's postInstall wraps freetype-config around a pkg-config built
        # FOR cosmo, which does not build and which no shipped binary runs (the
        # engine overlay drops it the same way on Linux).
        #
        # Then nix-lib's fix: harfbuzz linked in, or the autohinter tries to
        # dlopen a libharfbuzz at run time. Without glib here: in harfbuzz it
        # only supplies an alternative set of Unicode functions (hb-glib) next
        # to harfbuzz's own tables, and glib does not build with cosmocc.
        freetype = ulib.nativeFixes.freetype (prev // {
          freetype = prev.freetype.overrideAttrs (o: {
            nativeBuildInputs = builtins.filter
              (x: (x.name or "") != "make-shell-wrapper-hook")
              (o.nativeBuildInputs or [ ]);
            postInstall = "";
          });
          harfbuzz = prev.harfbuzz.overrideAttrs (o: {
            buildInputs = builtins.filter (x: (x.pname or "") != "glib") (o.buildInputs or [ ]);
            nativeBuildInputs = builtins.filter (x: (x.pname or "") != "glib") (o.nativeBuildInputs or [ ]);
            mesonFlags = (o.mesonFlags or [ ])
              ++ [ "-Dglib=disabled" "-Dgobject=disabled" "-Dtests=disabled" ];
          });
        });
        harfbuzz = final.freetype.unpinHarfbuzz;
        # nixpkgs' graphite2 takes freetype for an example program: a cycle now.
        graphite2 = ulib.nativeFixes.graphite2 prev;
        # libXfont2 links its own lsfontdir against freetype2.pc without
        # --static, so libbrotlidec.a arrives without libbrotlicommon.a.
        libxfont_2 = prev.libxfont_2.overrideAttrs (o: {
          env = (o.env or { }) // {
            NIX_LDFLAGS = (o.env.NIX_LDFLAGS or "") + " -lbrotlicommon";
          };
        });
        libxcvt = prev.libxcvt.overrideAttrs (o: {
          patches = (o.patches or [ ]) ++ [ ./patches/libxcvt-static-library.patch ];
        });
        pixman = prev.pixman.overrideAttrs (o: {
          mesonFlags = (o.mesonFlags or []) ++ [ "-Dtests=disabled" "-Ddemos=disabled" ];
          buildInputs = builtins.filter
            (x: builtins.match ".*libpng.*" (x.name or "") == null) (o.buildInputs or []);
        });
        # libjpeg-turbo declares a `man` output but its CMake man install is skipped
        # under the cosmo cross → "failed to produce output path for output 'man'".
        libjpeg_turbo = prev.libjpeg_turbo.overrideAttrs (o: {
          postInstall = (o.postInstall or "") + "\nmkdir -p $man\n";
        });
        # gnutls slimmed for cosmo: drop the optional features whose deps don't (yet)
        # build under cosmocc — TigerVNC's x509 TLS needs none of them.
        #   gettext (--disable-nls), unbound (--disable-libdane), libidn2
        #   (--without-idn), libunistring (--with-included-unistring), p11-kit
        #   (withP11-kit=false). Core x509 keeps nettle+gmp+libtasn1+zlib.
        gnutls =
          let
            dropNames = [ "gettext" "unbound" "libidn2" "libunistring" "p11-kit" ];
            dropDep = builtins.filter (x:
              !(builtins.elem (x.pname or x.name or "") dropNames));
          in
          (prev.gnutls.override { withP11-kit = false; }).overrideAttrs (o: {
            configureFlags = (o.configureFlags or []) ++ [
              "--disable-nls" "--disable-libdane" "--without-idn"
              "--with-included-unistring"
            ];
            # TigerVNC links only libgnutls.a, but nix builds the CLI tools too,
            # and their gnulib #errors on cosmo (see the patch).
            patches = (o.patches or [ ]) ++ [ ./patches/gnutls-cosmo-locale-name.patch ];
            buildInputs = dropDep (o.buildInputs or []);
            propagatedBuildInputs = dropDep (o.propagatedBuildInputs or []);
          });
      };

      # The xkb tree + core fonts, at the root of the embedded ZIP the unpin-vfs
      # reads on Linux and macOS (Windows embeds the same trees via cosmo's
      # zipos in cosmo/). The fold merges it into the one binary it links.
      runtimeData = pkgs: pkgs.buildPackages.runCommand "xvnc-data" { } ''
        mkdir -p $out/xkb $out/fonts/misc
        # -aL: deref the rules/{xorg,xorg.lst,xorg.xml} -> base* symlinks so the ZIP
        # is symlink-free; the dupes are byte-identical → the shared zstd dict
        # erases them.
        cp -aL ${dataPkgs.xkeyboard_config}/share/X11/xkb/. $out/xkb/

        cp ${dataPkgs.xorg.fontmiscmisc}/share/fonts/X11/misc/*.pcf.gz $out/fonts/misc/
        cp ${dataPkgs.xorg.fontcursormisc}/share/fonts/X11/misc/*.pcf.gz $out/fonts/misc/
        { n1=$(sed -n 1p ${dataPkgs.xorg.fontmiscmisc}/share/fonts/X11/misc/fonts.dir)
          n2=$(sed -n 1p ${dataPkgs.xorg.fontcursormisc}/share/fonts/X11/misc/fonts.dir)
          echo $((n1 + n2))
          tail -n +2 ${dataPkgs.xorg.fontmiscmisc}/share/fonts/X11/misc/fonts.dir
          tail -n +2 ${dataPkgs.xorg.fontcursormisc}/share/fonts/X11/misc/fonts.dir
        } > $out/fonts/misc/fonts.dir
        cp ${dataPkgs.xorg.fontalias}/share/fonts/X11/misc/fonts.alias $out/fonts/misc/fonts.alias
      '';

      # The bare server derivation for a target pkg set: Linux static-musl or the
      # macOS dynamic-base build (branch on the platform). It builds the programs
      # and installs their man pages; the engine folds them into one binary and
      # embeds the data, the pages and the program list.
      buildServer = pkgs0:
        let pkgs = allowUnsup pkgs0; man = mkCuratedMan { inherit pkgs; }; in
        if pkgs.stdenv.hostPlatform.isDarwin then
          let xk = import ./darwin-xkbcomp.nix { inherit pkgs; };
          in import ./darwin.nix { inherit ulib pkgs man; xkbcompObj = xk; }
        else
          let
            static = (ulib.enginePkgsStaticFor {
              inherit pkgs;
              toolchain = ulib.unpinToolchain pkgs.stdenv.buildPlatform.system;
            }).extend staticFixes;
            xk = import ./linux-xkbcomp.nix { inherit ulib static pkgs; };
          in import ./linux.nix { inherit ulib static pkgs man; xkbcompObj = xk; };

      # Windows: the cosmo cross set with the xvnc leaf fixes layered on, feeding
      # the cosmo module (its own dispatcher from winTable, its own zipos embed
      # for xkb/fonts; the framework then carries that tail-ZIP and adds man and
      # the program list).
      windowsBuild = wpkgs:
        let
          c = wpkgs.pkgsCross.cosmo.extend xvncCosmoFixes;
          xk = import ./cosmo/xkbcomp.nix { cosmoPkgs = c; };
        in import ./cosmo/default.nix { cosmoPkgs = c; inherit nixpkgs winTable; xkbcompObj = xk; };
    in
    unpins-lib.lib.mkStandaloneFlake {
      inherit self;
      name = "xvnc";
      # nixpkgs attr for the man graft (windows winManGraft) / optimize overlay.
      # The build is bespoke, so GC is off.
      pkgsAttr = "tigervnc";
      license = "GPL-2.0-or-later";
      optimize = { gc = false; };
      engine = "unpin-llvm";
      multicall = {
        inherit programs;
        windowsTable = winTable;
        requires.cxx = true;
        # macOS: gnutls' trust store, and HarfBuzz's CoreText face loader.
        requires.frameworks = [ "CoreFoundation" "Security" "CoreText" "CoreGraphics" ];
        runtimeDataRoot = runtimeData;
        # Dead baked store paths: the xserver's `$out/lib/xorg/protocol.txt`
        # (this build installs no lib/), gnutls' system priority file and
        # locale dir (VNC TLS uses the user's x509 files; no NLS), and libX11's
        # locale/XErrorDB dirs, which x0vncserver does without.
        removeReferences = [ "xvnc" "gnutls" "libx11" ];
      };
      # The .exe dispatches winTable; say so in the payload too.
      runtimeEmbed.windows = _: _: { aliases = winTable.announced; };
      winManRoot = winMan;

      build = buildServer;
      inherit windowsBuild;

      # A bare `xvnc` is the server; `-version` prints its TigerVNC banner.
      smoke = [ "-version" ];
      smokePattern = "TigerVNC";
    };
}
