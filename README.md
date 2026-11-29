# xvnc

[Xvnc](https://tigervnc.org/doc/Xvnc.html) — the [TigerVNC](https://tigervnc.org)
X server: a full X11 server that renders to memory and exports the display over
the [VNC/RFB](https://en.wikipedia.org/wiki/RFB_protocol) protocol, so remote VNC
viewers can attach to a headless desktop. With `vncpasswd`, which writes its
password files, and on Linux `x0vncserver`, which shares an existing X display
over VNC. A single self-contained binary, built natively for Linux, macOS, and
Windows.

[![CI](https://github.com/unpins/xvnc/actions/workflows/xvnc.yml/badge.svg)](https://github.com/unpins/xvnc/actions)
![Linux](https://img.shields.io/badge/Linux-✓-success?logo=linux&logoColor=white)
![macOS](https://img.shields.io/badge/macOS-✓-success?logo=apple&logoColor=white)
![Windows](https://img.shields.io/badge/Windows-✓-success?logo=windows&logoColor=white)

Part of the [unpins](https://unpins.org) catalog; install it with [`unpin`](https://github.com/unpins/unpin): `unpin install xvnc`.

## Usage

Run the server with [unpin](https://github.com/unpins/unpin):

```bash
unpin xvnc :1 -geometry 1280x1024 -depth 24 -SecurityTypes None -localhost &  # display :1 → VNC port 5901
DISPLAY=:1 your-gui-program                                                    # point clients at it
# then attach any VNC viewer to localhost:5901
```

With a password instead:

```bash
unpin xvnc --unpin-program=vncpasswd passwd         # asks for the password, writes ./passwd
unpin xvnc :1 -SecurityTypes VncAuth -PasswordFile passwd -localhost &
```

`vncpasswd -f` reads the password from stdin and writes the file to stdout,
for scripts. To share the X display you are already running instead (Linux):

```bash
unpin xvnc --unpin-program=x0vncserver -display :0 -PasswordFile passwd
```

To install the programs onto your PATH:

```bash
unpin install xvnc
```

`unpin install xvnc` creates the `xvnc` and `vncpasswd` commands, plus `Xvnc`
and `x0vncserver` on Linux. On macOS and Windows `Xvnc` reaches `xvnc` already,
since their file names ignore case.

`-SecurityTypes None` lets anyone who can reach the VNC port use the desktop;
`-localhost` accepts connections from this machine only. Password login
(`VncAuth`, and `TLSVnc`/`X509Vnc` over TLS) reads a password file
(`-PasswordFile`) made with `vncpasswd`. Login with a system account (`Plain`,
`TLSPlain`, `X509Plain`) is not available: this build has no PAM, and those
types reject every client.

On Windows the server listens on TCP instead of a local socket, so display `:N`
is port `6000+N` and X clients connect with `DISPLAY=127.0.0.1:1`.

`unpin man xvnc xvnc` covers the VNC options (`-SecurityTypes`, `-rfbport`,
`-PasswordFile`, …). The options every X server shares (`-listen`, `-fp`, `-ac`,
…) are in upstream's
[Xserver(1)](https://www.x.org/releases/current/doc/man/man1/Xserver.1.xhtml).

Everything an X server normally reads from disk is **embedded in the binary** —
no `XKB`/keymap directory, no font path, no companion files to ship:

- **Keyboard layouts (XKB).** The full
  [`xkeyboard-config`](https://www.freedesktop.org/wiki/Software/XKeyboardConfig/)
  tree is embedded, and any layout compiles from inside the binary, with no
  external `xkbcomp`.
- **Core fonts.** `fixed`, `cursor`, and the `misc` bitmap fonts are embedded at
  the default font path, so clients that ask for the built-in fonts work with no
  font server or font directory. TrueType and OpenType fonts are served too,
  from any directory added with `-fp` (it needs a `fonts.dir`, as
  `mkfontdir` writes; on Windows, write the path as `/C/fonts`).
- **Encryption built in.** The TLS security types (`TLSNone`, `TLSVnc`,
  `X509None`, `X509Vnc`) and RSA-AES (`RA2`, `RA2ne`, …) are linked in
  statically, so encrypted sessions need no shared library — bring your own
  x509 cert/key (`-X509Cert`, `-X509Key`) for the `X509*` types.

## Build locally

```bash
nix build github:unpins/xvnc
./result/bin/xvnc -version
```

Or run directly:

```bash
nix run github:unpins/xvnc -- :1 -geometry 1024x768 -SecurityTypes None -localhost
```

The first invocation will offer to add the [unpins.cachix.org](https://unpins.cachix.org) substituter so most pulls come pre-built.

## Manual download

The [Releases](https://github.com/unpins/xvnc/releases) page has standalone binaries for manual download.

## Build notes

- **Keymaps without xkbcomp.** Any keyboard layout compiles from inside the
  binary; no external `xkbcomp` is run. On macOS and Windows the switch to a
  new layout passes through short-lived temporary files.

- **Embedded data.** The XKB rules and symbols (the `xkeyboard-config` tree)
  and the core bitmap fonts are packed into the binary. A live X server reads
  them from there only — no `/nix/store`, no system XKB/font directory.

- **Platforms, one binary each.**
  - **Linux** (every arch): TigerVNC trimmed to the shipped programs, XKB +
    fonts embedded.
  - **macOS**: every library, GnuTLS and `libc++` included, is built in.
  - **Windows** via [Cosmopolitan](https://github.com/jart/cosmopolitan): the
    same X server, with TLS. It listens on TCP by default and has no
    `MIT-SHM` (Windows has no System V shared memory).

- **Headless.** The server renders to memory and needs no root, KMS, or DRM.
  GL/GLX/DRI3 are disabled: GLX needs Mesa's drivers, which an X server loads
  as shared libraries at run time.

- **Not included:** `vncviewer` and `vncconfig` (FLTK/X GUI programs);
  `vncserver` and `vncsession` (a wrapper script and a session starter that
  logs in through PAM, which this build has not got); `x0vncserver` on macOS
  and Windows (it shares an X display, and those systems have none);
  `w0vncserver` (Wayland, through PipeWire and the desktop portal over D-Bus);
  H.264 (TigerVNC only decodes it, in the viewer).
