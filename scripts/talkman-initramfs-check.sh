#!/usr/bin/env bash
# talkman-initramfs-check.sh - helpers for .github/workflows/build-initramfs-pmos-talkman.yml
#
#   modules <moddir> [modules-initfs]   which storage modules are loadable / built in / missing
#                                       (report on stderr, names to add on stdout)
#   collect <root> <outdir>             find what mkinitfs left in <root>/boot, copy it to <outdir>
#   verify  <outdir> [<moddir>]         read-only checks of <outdir>/initramfs (+ initramfs-extra)
#   sections <pe-file>                  list the sections of an EFI image (is linux.efi a UKI?)
#
# Nothing here writes to a phone. <moddir> is usr/lib/modules/<release> of the kernel package.
# Tags: "UNVERIFIED" marks what rests on memory of postmarketOS internals, not on a run.
set -euo pipefail

# What the boot path needs before the root filesystem can be mounted:
# microSD (SDHCI + MMC), ext4 for pmOS_root, vfat for pmOS_boot, crc32c for ext4 metadata.
WANT_MODULES="sdhci sdhci_pltfm sdhci_msm mmc_core mmc_block ext4 jbd2 mbcache crc16 crc32c_generic libcrc32c fat vfat nls_cp437 nls_iso8859_1"
# Those without which the phone cannot leave the initramfs
MUST_MODULES="sdhci_msm mmc_core mmc_block ext4"

say()  { printf '%s\n' "$*"; }
err()  { printf '%s\n' "$*" >&2; }

# classify <moddir> <name>  ->  "module <path>" | "builtin <path>" | "absent"
classify() {
  local n hit
  n="$(printf '%s' "$2" | tr '-' '_')"
  hit="$(awk -F: -v n="$n" '{ b=$1; sub(/.*\//,"",b); sub(/\.ko(\.[a-z0-9]+)?$/,"",b); gsub(/-/,"_",b); if (b==n) { print $1; exit } }' "$1/modules.dep" 2>/dev/null || true)"
  if [ -n "$hit" ]; then say "module $hit"; return; fi
  hit="$(awk -v n="$n" '{ b=$1; sub(/.*\//,"",b); sub(/\.ko(\.[a-z0-9]+)?$/,"",b); gsub(/-/,"_",b); if (b==n) { print $1; exit } }' "$1/modules.builtin" 2>/dev/null || true)"
  if [ -n "$hit" ]; then say "builtin $hit"; return; fi
  say "absent"
}

cmd_modules() {
  local moddir="${1:?usage: modules <moddir> [modules-initfs]}" devfile="${2:-}" n kind path rc=0
  [ -f "$moddir/modules.dep" ] || { err "ERROR: no $moddir/modules.dep (is this the kernel's module directory?)"; return 2; }
  err "== kernel $(basename "$moddir"): storage modules the boot path needs"
  for n in $WANT_MODULES; do
    read -r kind path <<<"$(classify "$moddir" "$n")"
    err "  $(printf '%-8s %-16s %s' "$kind" "$n" "${path:-}")"
    case "$kind" in
      module) say "$n" ;;
      absent) case " $MUST_MODULES " in *" $n "*) err "  ^^^ $n is neither a module nor built in: this kernel cannot mount a microSD root"; rc=1 ;; esac ;;
    esac
  done
  if [ -n "$devfile" ] && [ -f "$devfile" ]; then
    err "== names in $(basename "$devfile") (UNVERIFIED: whether mkinitfs stops on a name it cannot find)"
    while IFS= read -r n; do
      n="${n%%#*}"; n="$(printf '%s' "$n" | tr -d '[:space:]')"
      [ -n "$n" ] || continue
      read -r kind path <<<"$(classify "$moddir" "$n")"
      err "  $(printf '%-8s %s' "$kind" "$n")"
    done < "$devfile"
  fi
  return $rc
}

# unpack <archive> <dest>: cpio, plain or gzip/xz/zstd/lz4
# Decompress one initramfs file to stdout (the compression is read from `file`)
decomp() {
  case "$(file -b "$1")" in
    gzip*)   gzip -dc "$1" ;;
    XZ*)     xz -dc "$1" ;;
    Zstandard*) zstd -dc "$1" ;;
    LZ4*)    lz4 -dc "$1" ;;
    *)       cat "$1" ;;
  esac
}

# Every "newc" cpio archive of a stream, one after the other (an initramfs may be several archives
# glued together; bsdtar and cpio stop at the first TRAILER!!!). Regular files, dirs and symlinks only.
# With -l it lists the paths instead of writing them.
newc_all() {
  python3 -I -c '
import os, sys
dest, listing = sys.argv[1], sys.argv[2] == "1"
d = sys.stdin.buffer.read()
i, n, made = 0, len(d), 0
root = os.path.realpath(dest)
while i < n:
    j = d.find(b"070701", i)
    if j < 0:
        break
    i = j
    while i + 110 <= n and d[i:i+6] == b"070701":
        h = [int(d[i+6+8*k:i+14+8*k], 16) for k in range(13)]
        mode, filesize, namesize = h[1], h[6], h[11]
        nm = d[i+110:i+110+namesize-1].decode("utf-8", "replace")
        i = (i + 110 + namesize + 3) & ~3
        body = d[i:i+filesize]
        i = (i + filesize + 3) & ~3
        if nm == "TRAILER!!!":
            break
        rel = nm.lstrip("/")
        if rel in ("", ".") or ".." in rel.split("/"):
            continue
        if listing:
            print(("l " if (mode & 0o170000) == 0o120000 else "d " if (mode & 0o170000) == 0o040000 else "f ") + rel)
            continue
        path = os.path.join(root, rel)
        if os.path.realpath(os.path.dirname(path)) != root and not os.path.realpath(os.path.dirname(path)).startswith(root + os.sep):
            continue
        os.makedirs(os.path.dirname(path), exist_ok=True)
        t = mode & 0o170000
        if t == 0o040000:
            os.makedirs(path, exist_ok=True)
        elif t == 0o120000:
            if os.path.lexists(path): os.remove(path)
            os.symlink(body.decode("utf-8", "replace"), path)
        elif t == 0o100000:
            if os.path.lexists(path): os.remove(path)
            with open(path, "wb") as f: f.write(body)
            os.chmod(path, (mode & 0o777) | 0o600)
        made += 1
' "$1" "${2:-0}"
}

unpack() {
  mkdir -p "$2"
  decomp "$1" | newc_all "$2" 0
  if [ -z "$(ls -A "$2" 2>/dev/null)" ]; then
    # not newc (or python failed): the old way
    if command -v bsdtar >/dev/null 2>&1; then
      bsdtar -xf "$1" -C "$2" --no-same-owner --no-same-permissions 2>/dev/null || true
    fi
    if [ -z "$(ls -A "$2" 2>/dev/null)" ]; then
      command -v cpio >/dev/null 2>&1 || { err "ERROR: need bsdtar or cpio to read $1"; return 1; }
      decomp "$1" | (cd "$2" && cpio -id --quiet --no-absolute-filenames 2>/dev/null) || true
    fi
  fi
  chmod -R u+rwX "$2" 2>/dev/null || true
  [ -n "$(ls -A "$2" 2>/dev/null)" ]
}

# What is in an initramfs file: how many archives, the top-level names, the first paths (for the log)
describe() {
  local f="$1" tmp; tmp="$(mktemp)"
  decomp "$f" > "$tmp" 2>/dev/null || true
  err "   decompressed: $(stat -c%s "$tmp") bytes, $(grep -ac '070701' "$tmp") newc headers, $(grep -ac 'TRAILER!!!' "$tmp") trailer(s); $(file -b "$tmp" | cut -c1-70)"
  newc_all x 1 < "$tmp" 2>/dev/null | head -80 | sed 's/^/   /' >&2 || true
  rm -f "$tmp"
}

# PE sections of an EFI image; with a second argument, write that section's bytes to a file
pe() {
  python3 -I - "$@" <<'PY'
import struct, sys
path = sys.argv[1]
want = sys.argv[2] if len(sys.argv) > 2 else None
out = sys.argv[3] if len(sys.argv) > 3 else None
d = open(path, 'rb').read()
if d[:2] != b'MZ':
    sys.exit("not an EFI/PE image")
pe = struct.unpack_from('<I', d, 0x3c)[0]
if d[pe:pe+4] != b'PE\0\0':
    sys.exit("no PE header")
nsec, = struct.unpack_from('<H', d, pe + 6)
optsz, = struct.unpack_from('<H', d, pe + 20)
sec = pe + 24 + optsz
found = None
for i in range(nsec):
    name, vsize, va, rawsz, rawptr = struct.unpack_from('<8sIIII', d, sec + 40 * i)
    name = name.rstrip(b'\0').decode('ascii', 'replace')
    if want is None:
        print("  %-10s size=%d" % (name, rawsz))
    elif name == want:
        size = vsize if 0 < vsize <= rawsz else rawsz
        if size == 0 or rawptr + size > len(d):
            sys.exit("section %s is empty or runs past the end of the file" % want)
        found = d[rawptr:rawptr + size]
if want is not None:
    if found is None:
        sys.exit(3)
    open(out, 'wb').write(found)
PY
}

cmd_sections() { pe "${1:?usage: sections <pe-file>}"; }

cmd_collect() {
  local root="${1:?usage: collect <root> <outdir>}" out="${2:?}" boot main extra uki
  boot="$root/boot"
  mkdir -p "$out"
  err "== /boot of the build root after mkinitfs"
  ls -la "$boot" >&2 2>&1 || true
  main="$(find "$boot" -maxdepth 1 -type f \( -name 'initramfs*' -o -name 'initfs*' \) ! -name '*-extra' 2>/dev/null | sort -V | tail -n1 || true)"
  extra="$(find "$boot" -maxdepth 1 -type f \( -name 'initramfs*-extra' -o -name 'initfs*-extra' \) 2>/dev/null | sort -V | tail -n1 || true)"
  [ -z "$extra" ] || cp -f "$extra" "$out/initramfs-extra"
  if [ -n "$main" ]; then
    cp -f "$main" "$out/initramfs"
    err "initramfs: $main$( [ -n "$extra" ] && echo "  + extra: $extra" )"
    return 0
  fi
  err "WARNING: no initramfs/initfs file in $boot"
  err "== anything else that looks like one, in the whole build root"
  find "$root" \( -path "$root/proc" -o -path "$root/dev" -o -path "$root/sys" \) -prune -o \
       -type f \( -name 'initramfs*' -o -name 'initfs*' -o -name '*.cpio*' \) -print 2>/dev/null | head -20 >&2 || true
  # UNVERIFIED hypothesis: boot-deploy folded the initramfs into linux.efi (a UKI)
  uki="$boot/linux.efi"
  if [ -f "$uki" ]; then
    err "== sections of $uki (a UKI has .linux .initrd .cmdline .dtb)"
    pe "$uki" >&2 2>&1 || err "(not readable as a PE image)"
    if pe "$uki" .initrd "$out/initramfs" 2>/dev/null; then
      err "initramfs taken from the .initrd section of linux.efi (UNVERIFIED that this is the whole initramfs)"
      return 0
    fi
  fi
  return 3
}

cmd_verify() {
  local out="${1:?usage: verify <outdir> [<moddir>]}" moddir="${2:-}" fail=0 t s x n kind path
  ok()   { err "  ok    $*"; }
  bad()  { err "  FAIL  $*"; fail=1; }
  soft() { err "  warn  $*"; }
  t="$(mktemp -d)"; trap 'rm -rf "$t"' RETURN

  [ -s "$out/initramfs" ] || { err "  FAIL  $out/initramfs is missing or empty"; return 1; }
  err "== stage 1: $out/initramfs ($(file -b "$out/initramfs" | cut -c1-60))"
  unpack "$out/initramfs" "$t/s1" || bad "cannot unpack initramfs"
  if [ ! -e "$t/s1/init" ] && [ ! -L "$t/s1/init" ]; then err "   (no /init: what the file holds)"; describe "$out/initramfs"; fi
  [ -e "$t/s1/init" ] || [ -L "$t/s1/init" ] && ok "/init" || bad "no /init"
  x="$(find "$t/s1" \( -name busybox -o -name switch_root \) \( -type f -o -type l \) -print -quit 2>/dev/null || true)"
  if [ -n "$x" ]; then
    ok "busybox / switch_root: ${x#"$t/s1"}"
    if [ -f "$t/s1/bin/busybox" ]; then
      grep -qa switch_root "$t/s1/bin/busybox" && ok "switch_root is an applet of this busybox" || soft "no 'switch_root' string in busybox (a separate switch_root binary is needed)"
      x="$(file -b "$t/s1/bin/busybox")"
      case "$x" in *aarch64*) ok "busybox is aarch64" ;; *) bad "busybox is not aarch64: ${x:0:70}" ;; esac
    fi
  else
    bad "no busybox and no switch_root in stage 1"
  fi

  # stage 2. pmOS init.sh mentions initramfs-extra; newer mkinitfs may fold the extra files into the one
  # archive (UNVERIFIED which, for this build): look for the 2nd-stage scripts themselves.
  if grep -rqaI 'initramfs-extra' "$t/s1" 2>/dev/null; then
    err "   init script lines that mention initramfs-extra:"
    grep -rnaI 'initramfs-extra' "$t/s1" 2>/dev/null | head -12 | cut -c1-200 | sed 's/^/     /' >&2 || true
    if [ -s "$out/initramfs-extra" ]; then
      ok "initramfs-extra present ($(stat -c%s "$out/initramfs-extra") bytes): copy it to pmOS_boot next to initramfs"
      unpack "$out/initramfs-extra" "$t/s2" || soft "cannot unpack initramfs-extra"
    elif [ -e "$t/s1/init_2nd.sh" ] && [ -e "$t/s1/init_functions_2nd.sh" ]; then
      ok "no separate initramfs-extra, but init_2nd.sh and init_functions_2nd.sh are inside initramfs (one merged archive; UNVERIFIED that init.sh then skips loading initramfs-extra)"
    else
      bad "stage 1 refers to initramfs-extra, mkinitfs left none, and the 2nd-stage scripts are not inside initramfs: the boot stops before switch_root"
    fi
  else
    soft "stage 1 never mentions initramfs-extra (single-stage initramfs, or other naming)"
  fi
  n="$(find "$t/s1" -mindepth 1 -maxdepth 1 -printf '%f ' 2>/dev/null | cut -c1-300)"; err "   top level of initramfs: $n"
  if [ -f "$t/s1/init" ] && grep -qa 'extract_initramfs_extra' "$t/s1/init"; then
    err "   /init around extract_initramfs_extra (does it skip loading when init_2nd.sh is already inside?):"
    l="$(grep -an 'extract_initramfs_extra' "$t/s1/init" | tail -1 | cut -d: -f1)"
    sed -n "$((l>28 ? l-28 : 1)),$((l+6))p" "$t/s1/init" | cut -c1-160 | sed 's/^/     | /' >&2 || true
    if [ -f "$t/s1/init_functions.sh" ]; then
      err "   extract_initramfs_extra() in init_functions.sh:"
      grep -an -A14 '^extract_initramfs_extra()' "$t/s1/init_functions.sh" | cut -c1-160 | sed 's/^/     | /' >&2 || true
    fi
  fi

  stages=("$t/s1"); if [ -d "$t/s2" ]; then stages+=("$t/s2"); fi
  if grep -rqaI 'pmOS_root' "${stages[@]}" 2>/dev/null; then ok "the init scripts look for the label pmOS_root"
  else soft "no script mentions pmOS_root (UNVERIFIED: it may be built from a variable)"; fi
  if grep -rqaI 'switch_root' "${stages[@]}" 2>/dev/null; then ok "the init scripts call switch_root"
  else bad "no script calls switch_root"; fi

  if [ -n "$moddir" ]; then
    err "== storage modules: what the kernel says / what the initramfs holds"
    for n in $WANT_MODULES; do
      read -r kind path <<<"$(classify "$moddir" "$n")"
      case "$kind" in
        builtin) ok "$n: built into the kernel" ;;
        absent)  case " $MUST_MODULES " in *" $n "*) bad "$n is neither a module nor built in" ;; esac ;;
        module)
          s="$(printf '%s' "$n" | sed 's/_/[-_]/g')"
          x="$(find "${stages[@]}" -regextype posix-extended -regex ".*/${s}\.ko(\.[a-z0-9]+)?" -print -quit 2>/dev/null || true)"
          if [ -n "$x" ]; then ok "$n: module, inside the initramfs"
          else bad "$n is a module in the kernel but not inside the initramfs"; fi ;;
      esac
    done
  fi
  [ $fail -eq 0 ] && { err "RESULT: PASS"; return 0; } || { err "RESULT: FAIL"; return 1; }
}

case "${1:-}" in
  modules)  shift; cmd_modules "$@" ;;
  collect)  shift; cmd_collect "$@" ;;
  verify)   shift; cmd_verify "$@" ;;
  sections) shift; cmd_sections "$@" ;;
  *) err "usage: $0 modules|collect|verify|sections ..."; exit 64 ;;
esac
