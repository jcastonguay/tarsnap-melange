# tarsnap — melange package + apko container (Alpine)

Builds [tarsnap](https://www.tarsnap.com/) as an Alpine APK package with
[melange](https://github.com/chainguard-dev/melange), then as a minimal OCI
container image with [apko](https://github.com/chainguard-dev/apko).

Everything is based on **Alpine Linux v3.25** (stable). No Wolfi packages are
used anywhere: the build environment, the resulting APK, and the container image
all come from `https://dl-cdn.alpinelinux.org/alpine/v3.25/main`.

## Files

| File | Purpose |
| --- | --- |
| `tarsnap.yaml` | melange build recipe (builds `tarsnap-1.0.41-r0.apk`) |
| `apko.yaml` | apko image config (base OS + the local APK repo) |
| `Makefile` | `make` / `make test` / `make verify` / `make manifest` / `make clean` |
| `verify.sh` | end-to-end checks against the built image |
| `signing-key.rsa{,.pub}` | local package-signing keypair, generated on demand |

## Quick start

```sh
make                 # build the APK package and the x86_64 container image
make verify          # ...and load it into podman, then run the checks
make ARCH=aarch64 verify   # the same for arm64
```

Or by hand:

```sh
melange keygen signing-key.rsa
melange build --arch x86_64 --signing-key signing-key.rsa tarsnap.yaml
melange test  --arch x86_64 -r packages -k signing-key.rsa.pub tarsnap.yaml
apko build apko.yaml tarsnap:local tarsnap-container-x86_64.tar --arch x86_64
podman load -i tarsnap-container-x86_64.tar   # -> tarsnap:local-amd64
```

Outputs, per architecture: `packages/<arch>/tarsnap-1.0.41-r0.apk` (plus a
signed `APKINDEX.tar.gz`) and `tarsnap-container-<arch>.tar` (3.5 MB on x86_64,
3.8 MB on aarch64). The image contains ten packages — `musl`,
`alpine-baselayout-data`, `acl-libs`, `libcrypto3`, `libbz2`, `xz-libs`, `zlib`,
`alpine-release`, `alpine-keys`, `tarsnap` — 76 files in 56 directories, and
nothing else: no shell, no package manager, no init.

## Using the image

The entrypoint is `tarsnap`, so arguments pass straight through:

```sh
podman run --rm tarsnap:local-amd64 --version
podman run --rm tarsnap:local-amd64 --list-archives
```

There is no shell in the image (see *Design decisions*), so there is nothing to
`--entrypoint /bin/sh` into. To inspect a built image, export its rootfs and
work on the host instead:

```sh
podman create --name ts docker.io/library/tarsnap:local-amd64
podman export ts | tar -x -C /tmp/tarsnap-rootfs
podman rm ts
```

If you need a shell next to the data tarsnap is working on, run a `busybox`
container with the same volumes mounted — it shares the mounts, not the image.

A real backup needs a machine key file and a config. Both are mounted in rather
than baked into the image, since the key is a secret:

```sh
# One-off key generation (needs your Tarsnap account email).
podman run --rm -it \
  -v tarsnap-keys:/root/.tarsnap \
  --entrypoint /usr/bin/tarsnap-keygen tarsnap:local-amd64 \
  --keyfile /root/.tarsnap/key --user you@example.com --machine myhost

# Back something up.
podman run --rm \
  -v tarsnap-keys:/root/.tarsnap:ro \
  -v tarsnap-cache:/var/lib/tarsnap-cache \
  -v /home/you/documents:/data:ro \
  tarsnap:local-amd64 \
  -c my-backup-$(date +%F) -f /root/.tarsnap/key --cachedir /var/lib/tarsnap-cache -C /data .
```

`/etc/tarsnap.conf.sample` ships in the image; copy it to `/etc/tarsnap.conf`
(or mount one over that path) for site-wide options. Tarsnap also reads
`$XDG_CONFIG_HOME/tarsnap/tarsnap.conf` and `~/.tarsnaprc`.

## Design decisions

**Alpine v3.25, pinned.** The recipe started out on `edge/main`. Edge is a
rolling development branch, so a package built against it can silently pick up a
newer musl/OpenSSL than the image it lands in. v3.25 is the current stable
release, and the recipe and the image both pin it, so the APK's dependencies
always resolve against exactly the libraries in the image. (v3.25 and edge
currently ship identical versions of every package this needs — musl 1.2.6-r7,
OpenSSL 3.5.10-r0 — so nothing is lost by pinning.)

**Build deps are named the way tarsnap's `BUILDING` file names them.** It asks
for `gcc libc6-dev make libssl-dev zlib1g-dev e2fslibs-dev`; the recipe lists
the Alpine equivalents — `gcc`, `libc-dev`, `make`, `openssl-dev`, `zlib-dev`,
`e2fsprogs-dev` — plus `acl-dev`/`attr-dev`/`bzip2-dev`/`xz-dev`/`pkgconf` for
the optional features it lists next. Alpine has no package called `libc`, but
`musl-dev` and `musl-utils` *provide* the virtual names `libc-dev` and
`libc-utils`, so those spellings resolve to exactly the same APKs. `build-base`
(= binutils, file, gcc, g++, make, libc-dev, fortify-headers, patch) was
replaced by the explicit list: gcc drags in binutils, and the rest were either
unneeded (`g++`, `patch`, `file`) or already named.

**`musl` is still the runtime C library.** Nothing about the build environment
changes that — `libc-dev` *is* `musl-dev`, and the shipped binaries keep their
`/lib/ld-musl-*.so.1` interpreter.

**Runtime deps name the library APK, not the tool APK.** `libcrypto3` provides
`so:libcrypto.so.3`; `openssl` provides that *plus* an 820 KB CLI and pulls in
`libssl3`, which tarsnap never touches. Same for `libbz2` (the library) vs
`bzip2` (the CLI). This is worth ~1.1 MB and a smaller attack surface.

**No `ca-certificates-bundle`.** Tarsnap uses only OpenSSL's *crypto* primitives
(`aes.h`, `rsa.h`, `evp.h`, `bn.h`, `rand.h`) — it contains no `SSL_CTX`/`X509`
code at all. It speaks its own encrypted protocol to
`<account>-server.tarsnap.com:9279` over a plain socket and authenticates with
the machine key file, so it never reads a CA bundle. `ca-certificates-bundle`
stays in the *build* environment, where the fetch pipeline's `wget` needs it.

**`libc-utils` is required.** tarsnap's `configure` calls `getconf` to discover
the default `PATH` and aborts with `cannot get the default PATH` without it. On
Alpine `getconf` lives in `musl-utils` (a.k.a. `libc-utils`), not in `busybox`.

**`e2fsprogs-dev` only, not `e2fsprogs`.** tarsnap needs the `<ext2fs/ext2_fs.h>`
header at build time but does not link `libext2fs`, so the runtime library would
be dead weight.

**Source checksum pinned to the upstream-signed value.** The recipe pins
`expected-sha256` to the hash Tarsnap publishes inside its GPG-signed hash file
(`tarsnap-sigs-1.0.41.asc`, signed with key `43FE83427863740F`). That value was
independently confirmed here:

```
$ gpg --decrypt tarsnap-sigs-1.0.41.asc
SHA256 (tarsnap-autoconf-1.0.41.tgz) = bebdbe1e6e91233755beb42ef0b4adbefd9573455258f009fb331556c799b3d0
$ sha256sum tarsnap-autoconf-1.0.41.tgz
bebdbe1e6e91233755beb42ef0b4adbefd9573455258f009fb331556c799b3d0
```

Pinning the hash gives every build the same guarantee as verifying the detached
signature at build time, without fetching an unpinned key into the build (which
is what the original draft's `tarsnap-signing-key-2026.asc` step would have
done — melange has no way to act on it, and `fetch` refuses to run without a
checksum anyway).

**The image has no shell, and the one dependency that would bring one is
deliberately left out.** Nothing in tarsnap needs one. It never execs anything:
`popen`, `system` and `exec*` appear nowhere in it or in the libarchive it
vendors, and `tar/read.c` registers only `compression_none` and `format_tar`, so
it never shells out to gzip/bzip2/xz either. The entrypoint is `/usr/bin/tarsnap`
directly, and tarsnap creates its own cache-directory tree (`lib/util/dirutil.c`
walks and mkdirs every parent) rather than assuming `/var/lib` exists.

busybox used to arrive transitively: `alpine-baselayout` depends on the `/bin/sh`
pseudo-package, which `busybox-binsh` satisfies by depending on `busybox` — 822 KB
installed, plus ~90 applets, for a shell nothing here uses. The image now depends
on `alpine-baselayout-data` instead, which is the package that actually ships
`/etc/passwd`, `/etc/group` and `/etc/nsswitch.conf` and has no dependencies of
its own. That is 822 KB, 51 directories and 16 files fewer — `/bin` and `/sbin`
end up completely empty — and tarsnap becomes PID 1 instead of being hidden
behind `sh -c` (which also means signals reach it directly). What is lost is
`alpine-baselayout`'s directory skeleton —
`/etc/periodic`, `/etc/crontabs`, `/etc/profile.d`, `/etc/modprobe.d`,
`/dev/pts`, `/mnt`, `/srv`, `/usr/local` — none of which anything reads. `/root`,
`/tmp`, `/opt`, `/var/*`, `/dev`, `/proc` and `/sys` are still there; apko
creates those itself.

`verify.sh` asserts the image stays shell-free, so re-adding `alpine-baselayout`
(or any other shell provider) fails the build rather than quietly inflating it.
Debugging is done with `podman export`/`podman cp`, or with a `busybox` container
sharing the volumes.

`alpine-baselayout-data` *is* load bearing, for a reason that is easy to miss:
tarsnap is built from bsdtar and calls `getpwuid(geteuid())` to locate `$HOME`,
reading `~/.tarsnaprc` and `$HOME/.config/tarsnap/tarsnap.conf` only when that
lookup succeeds. Without `/etc/passwd` those paths are skipped **silently** — no
error, no warning — and apko otherwise installs an *empty* (0-byte)
`/etc/passwd`. `$XDG_CONFIG_HOME/tarsnap/tarsnap.conf` and `/etc/tarsnap.conf`
are unaffected, since neither needs the passwd database. This is verified at
build time by `verify.sh`, so the dependency cannot regress unnoticed.

**`alpine-release` is cosmetic, and kept anyway.** Nothing reads
`/etc/os-release`; it gives the image a distro identity and stops apko warning
about a config that declares no OS. Its only dependency is `alpine-keys`
(Alpine's repository signing keys, a few dozen small public-key files), which
comes along with it.

**`--sysconfdir=/etc`.** tarsnap defaults `sysconfdir` to `${prefix}/etc`, which
with `--prefix=/usr` would put its config at the non-standard `/usr/etc`. It
reads its system config from `${sysconfdir}/tarsnap.conf`, so `/etc` is correct.

**ACL support is compiled in, and it takes a nudge.** `acl-dev` and `attr-dev`
are in the build environment (tarsnap's `BUILDING` calls them `libacl1-dev` and
`libattr1-dev`), but that alone is not enough. tarsnap's `configure` detects
libacl and prepends `-lacl` to `LIBS` in its ACL section — which runs at line
~8642, *after* the `AC_CHECK_FUNCS` probes for `acl_init`, `acl_create_entry`
and `acl_set_file` have already run at line ~6284. Those three probes therefore
fail to link even with libacl installed, `HAVE_ACL_INIT`/`HAVE_ACL_CREATE_ENTRY`
/`HAVE_ACL_SET_FILE` stay undefined, and libarchive's ACL code — gated on all
three in `archive_platform.h` — is compiled out. The recipe passes `LIBS=-lacl`
as a configure command-line variable assignment so the probes link against the
real library and the flag reaches the final link line too. (This is not a
gcc-15 implicit-declaration problem: autoconf's probes declare the functions
themselves. Alpine's `<sys/acl.h>` does *not* declare `acl_get_perm()`, but
`acl-dev` also ships `<acl/libacl.h>`, which does, and libarchive includes it
when `HAVE_ACL_LIBACL_H` is set.)

The result: `tarsnap` imports 16 `acl_*` functions, carries
`NEEDED libacl.so.1`, and depends on `acl-libs` — the library APK, not `acl`,
which would add the `setfacl`/`getfacl`/`chacl` CLIs on top. Alpine's libacl
exports the POSIX `acl_get_perm()`, not FreeBSD's `acl_get_perm_np()`, so that
is the spelling that gets linked. A pipeline step fails the build if any of the
`HAVE_ACL_*` macros or the `acl_*` imports ever disappear again, and
`verify.sh` re-checks the shipped binary.

What this buys: backups now record POSIX.1e ACLs as `SCHILY.acl.access` /
`SCHILY.acl.default` pax extension records, and `-p` restores them. Two
consequences worth knowing about:

- libarchive counts the three base ACEs (`user_obj`, `group_obj`, `other`) as
  ACL entries, so on an ACL-capable filesystem *every* file and directory now
  also gets a pax extended header. That is a small per-entry increase inside
  the (compressed, deduplicated) archive.
- Restoring with `-p` onto a filesystem without ACL support makes
  `acl_set_file` fail; libarchive reports it as an error and tarsnap turns that
  into a non-zero exit status. The files are still extracted, with their mode
  bits — but there is no "restore everything except ACLs" flag, so on a
  destination that cannot hold ACLs, drop `-p` and accept that owner and mode
  are not restored either.

`-lattr` shows up on the link line but is dropped by `--as-needed` — nothing
imports `libattr`, since musl provides `getxattr`/`setxattr`/`listxattr`
directly — so there is no `libattr` runtime dependency either.

**License.** Tarsnap's COPYING is BSD-2-Clause-shaped but restricts
redistribution to "the sole purpose of using the tarsnap backup service", so it
is not an SPDX-recognised licence. It is declared as
`LicenseRef-Tarsnap-BSD2Clause-like`.

## Known limitations

**The ACL round trip is untested.** ACL support is linked in and the import
symbols are asserted at build and verify time, but exercising it for real needs
a Tarsnap account (see below), so no backup has actually been made with ACLs in
it. Everything short of that is checked: the `HAVE_ACL_*` macros, the `acl_*`
imports, and `libacl.so.1` resolving inside the image.

**No end-to-end backup test.** A real backup needs a funded Tarsnap account, and
generating a machine key would register one against a third-party service, so
`verify.sh` stops short of it. It does confirm the binary runs, all shared
objects resolve inside the image, and tarsnap parses `/etc/tarsnap.conf`.

**Local signing key.** `signing-key.rsa` is generated per checkout for local
use only. If you publish the APKs, generate a stable key and add its public half
to `apko.yaml`'s keyring (and to whoever consumes the repo).

## Architectures

`x86_64` and `aarch64` are both built and verified. `make all-arches` builds
and loads both, then `make manifest` merges them into a single multi-arch tag:

```sh
make all-arches        # build + load x86_64 and aarch64, then merge
podman run --rm tarsnap:local-multi --version            # picks amd64 here
podman run --rm --platform linux/arm64 tarsnap:local-multi --version
podman manifest inspect tarsnap:local-multi | grep architecture
```

`verify.sh` reads the image's own platform back and pins `--platform` on every
`podman` call, so it works unchanged against either image or the merged tag.
It also asserts the ELF machine and musl interpreter match the platform, so an
image that claims to be arm64 but carries x86-64 binaries fails. Because the
image has no shell, the file and library checks read a `podman export`ed
rootfs on the host rather than running commands inside the container; only the
checks that need tarsnap itself to run use `podman run`, and the two
config-parsing checks bind-mount a bogus config in (`:z`, so SELinux hosts work
too).

**How cross-architecture compilation works.** `apko build --arch` only *fetches*
packages, so any architecture is instant. melange is different: it has to run
the toolchain, so a non-native arch needs QEMU user-mode emulation. On this host
`/proc/sys/fs/binfmt_misc/qemu-aarch64` is already registered, which makes the
kernel dispatch aarch64 binaries to `qemu-aarch64-static` automatically — so
`melange build --arch aarch64` needs no `--runner` flag at all. It does take
about six minutes, since the whole compile runs under emulation. On a host
without binfmt_misc, install `qemu-user-static` or pass `--runner qemu`.

Other architectures (`ppc64le`, `s390x`, `riscv64`, `armv7`) are not verified.
They should work the same way provided Alpine publishes the needed packages for
them and a matching binfmt_misc handler exists; add the arch to `ALL_ARCHES` and
an ELF/interpreter case to `verify.sh` first.