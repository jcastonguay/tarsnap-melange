#!/bin/bash
# Verify an apko-built tarsnap container end to end.
#
# Usage: ./verify.sh [image-reference]
#   default image reference: docker.io/library/tarsnap:local-amd64
# Works for any architecture; the platform is read back off the image.
set -uo pipefail

IMG="${1:-docker.io/library/tarsnap:local-amd64}"
fails=0

pass() { printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; fails=$((fails + 1)); }

# Read the image's own platform back, and pin it on every podman call. Without
# this podman prints "image platform does not match the expected platform" to
# stdout for cross-arch images, which corrupts exact-match assertions below.
PLATFORM="$(podman image inspect --format '{{.Os}}/{{.Architecture}}' "$IMG" 2>/dev/null)"
if [ -z "$PLATFORM" ]; then
  echo "cannot determine platform of $IMG"; exit 1
fi
# Passing --platform explicitly is what keeps podman from printing
# "image platform does not match the expected platform", so no output filtering
# is needed. Do not pipe this through grep: grep exits 1 when it selects no
# lines, which would corrupt the exit-status checks below.
run() { timeout 300 podman run --rm --platform "$PLATFORM" "$@" 2>&1; }

# ELF machine string `file` reports for this platform, used to prove the image
# really carries binaries of the architecture it claims.
case "$PLATFORM" in
  linux/amd64) WANT_ELF="x86-64" ;;
  linux/arm64) WANT_ELF="ARM aarch64" ;;
  linux/ppc64le) WANT_ELF="PPC64" ;;
  linux/s390x)  WANT_ELF="IBM S/390" ;;
  *) WANT_ELF="" ;;
esac
case "$PLATFORM" in
  linux/amd64) WANT_INTERP="x86_64" ;;
  linux/arm64) WANT_INTERP="aarch64" ;;
  *) WANT_INTERP="" ;;
esac

echo "=== container: $IMG  ($PLATFORM) ==="

# The image is deliberately shell-free (check 4), so there is no sh/test/cat to
# run inside it. Export the rootfs once up front and read files out of it on the
# host; only the checks that need tarsnap itself to run go through `run`.
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cid="$(podman create --platform "$PLATFORM" "$IMG")" || { echo "cannot create container"; exit 1; }
podman export "$cid" > "$tmp/rootfs.tar" && tar -xf "$tmp/rootfs.tar" -C "$tmp"
podman rm "$cid" >/dev/null
[ -d "$tmp/usr/bin" ] || { echo "rootfs export failed"; exit 1; }

# 0. The binaries are really for this architecture, and their musl interpreter
#    matches it too.
if [ -n "$WANT_ELF" ]; then
  machine="$(file "$tmp/usr/bin/tarsnap" 2>/dev/null)"
  echo "$machine" | grep -q "$WANT_ELF" \
    && pass "ELF machine is $WANT_ELF" \
    || fail "ELF machine is not $WANT_ELF: $machine"
  if [ -n "$WANT_INTERP" ]; then
    interp="$(readelf -l "$tmp/usr/bin/tarsnap" 2>/dev/null | grep -oE '/lib/ld-musl[^]]*' | head -1)"
    echo "$interp" | grep -q "$WANT_INTERP" \
      && pass "interpreter is $interp" \
      || fail "interpreter is not a $WANT_INTERP musl loader: ${interp:-<none>}"
  fi
fi

# 1. The binary runs at all: proves the musl interpreter and every NEEDED
#    library resolved inside the image.
out="$(run "$IMG" --version)"
[ "$out" = "tarsnap 1.0.41" ] && pass "--version reports 'tarsnap 1.0.41'" \
  || fail "--version gave: $out"

# 2. All five shipped binaries run.
for b in tarsnap tarsnap-keygen tarsnap-keymgmt tarsnap-keyregen tarsnap-recrypt; do
  if run --entrypoint "/usr/bin/$b" "$IMG" --version >/dev/null 2>&1; then
    pass "$b --version executes"
  else
    fail "$b --version failed"
  fi
done

# 3. The image is a real Alpine rootfs, not a bare APK dump.
# /etc/os-release is intentionally absent (nothing reads it), so it is not
# checked. alpine-release is pulled in by the package's runtime deps.
for f in /etc/passwd /etc/group /etc/nsswitch.conf /etc/tarsnap.conf.sample; do
  if [ -s "$tmp$f" ]; then
    pass "$f present and non-empty"
  else
    fail "$f missing or empty"
  fi
done

# 4. The image is shell-free on purpose. Nothing in tarsnap -- or in the
#    libarchive it vendors -- ever execs anything (no popen/system/exec, and
#    read.c registers only compression_none + format_tar), so a shell would be
#    822 KB of attack surface bought for nothing. alpine-baselayout is not a
#    dependency precisely because it demands the /bin/sh pseudo-package.
#    To debug, use `podman export`/`podman cp`, or run busybox alongside.
unwanted=""
for f in /bin/sh /bin/busybox /usr/bin/busybox /bin/ash; do
  [ -e "$tmp$f" ] && unwanted="$unwanted $f"
done
[ -z "$unwanted" ] \
  && pass "no shell or busybox in the image (intended)" \
  || fail "unexpected shell in the image:$unwanted"

# 5. Regression test for the alpine-baselayout-data dependency: tarsnap is built
#    from bsdtar and only reads $HOME/.config/tarsnap/tarsnap.conf when
#    getpwuid(geteuid()) resolves. If /etc/passwd ever goes missing or empty,
#    this config is silently ignored and the bogus directive goes unreported.
#    The config is bind-mounted in rather than written inside the container,
#    since there is no shell to write it with. `:z` relabels the source for
#    SELinux hosts; without it the read fails with a misleading
#    "Permission denied", and on non-SELinux hosts the option is a no-op.
mkdir -p "$tmp/home-cfg"
echo bogus-home-directive > "$tmp/home-cfg/tarsnap.conf"
out="$(run -v "$tmp/home-cfg:/root/.config/tarsnap:ro,z" "$IMG" \
  -t --keyfile /nonexistent)"
echo "$out" | grep -q 'Unrecognized configuration file option' \
  && pass "tarsnap reads \$HOME/.config/tarsnap/tarsnap.conf (needs /etc/passwd)" \
  || fail "home config was ignored -- getpwuid is not resolving (got: $out)"

# 6. Every shared object the binaries need exists in the image. Checked
#    against the exported rootfs, and it fails loudly if readelf finds no
#    libraries at all (a vacuous pass would otherwise look like success).
echo "--- shared library resolution ---"
for b in tarsnap tarsnap-keygen tarsnap-keymgmt tarsnap-keyregen tarsnap-recrypt; do
  libs="$(readelf -d "$tmp/usr/bin/$b" 2>/dev/null | grep NEEDED | sed 's/.*\[//;s/\]//')"
  if [ -z "$libs" ]; then fail "$b: readelf found no NEEDED entries (check invalid)"; continue; fi
  missing=""
  for lib in $libs; do
    find "$tmp/lib" "$tmp/usr/lib" -name "$lib" 2>/dev/null | grep -q . || missing="$missing $lib"
  done
  if [ -z "$missing" ]; then
    pass "$b: all $(echo "$libs" | wc -w) libs resolve"
  else
    fail "$b: missing$missing"
  fi
done

# 7. ACL support is compiled in. The POSIX.1e ACL code in the bundled
#    libarchive is only built when configure finds libacl, so the imported
#    acl_* symbols are the proof. Without them tarsnap stores and restores
#    mode bits only, even though -p advertises ACLs.
echo "--- ACL support ---"
aclsyms="$(readelf --dyn-syms -W "$tmp/usr/bin/tarsnap" 2>/dev/null \
  | grep -oE '\bacl_[a-z_]+' | sort -u)"
if [ -z "$aclsyms" ]; then
  fail "no acl_* symbols in tarsnap: ACL support is compiled out"
else
  missing=""
  for sym in acl_init acl_create_entry acl_set_file acl_get_file acl_get_perm; do
    echo "$aclsyms" | grep -qx "$sym" || missing="$missing $sym"
  done
  if [ -z "$missing" ]; then
    pass "tarsnap imports $(echo "$aclsyms" | wc -w) acl_* symbols (ACL support compiled in)"
  else
    fail "tarsnap is missing acl_* symbol(s):$missing"
  fi
fi

# 8. tarsnap reads its system config from the path --sysconfdir=/etc selected.
echo bogus-system-directive > "$tmp/tarsnap.conf"
out="$(run -v "$tmp/tarsnap.conf:/etc/tarsnap.conf:ro,z" "$IMG" \
  -t --keyfile /nonexistent)"
echo "$out" | grep -q 'Unrecognized configuration file option' \
  && pass "tarsnap parses /etc/tarsnap.conf" \
  || fail "tarsnap did not read /etc/tarsnap.conf (got: $out)"

echo
if [ "$fails" -eq 0 ]; then
  echo "All checks passed."
else
  echo "$fails check(s) failed."
fi
exit "$fails"