#!/usr/bin/env bash
# Verify a built Image against the kernels that are known to boot on the phone.
#
# This runs BEFORE anything is flashed. It answers one question:
#   "is this the same kernel, apart from the things we intentionally changed?"
#
# Checks:
#   1. the embedded .config (IKCONFIG) diffs clean against
#      configs/marble-working.config, except for lines listed in
#      configs/verify-allow.txt (only honoured for IDENTITY=own)
#   2. vermagic matches the expectation for this identity
#   3. the root/susfs/LTO/CFI options we asked for are actually on
#   4. the CONFIG_KSU block matches a reference that is known to boot
#
# Exit 0 = comparable, go ahead. Exit 1 = do not flash.
#
# Two references, both extracted from Images that boot on marble:
#   marble-working.config   Arkael  5.10.272  KernelSU-Next + SUSFS  thin LTO
#   templar-working.config  Templar 5.10.271  KernelSU-Next + SUSFS  full LTO
#
# marble is the phone's own kernel, so it is the primary reference: matching it
# means matching what the device is running.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$ROOT/configs/pins.env"
# shellcheck source=/dev/null
source "$ROOT/configs/identity.env"

IMAGE="${1:-$ROOT/work/out/arch/arm64/boot/Image}"
REF="$ROOT/configs/$REF_CONFIG"
ALLOW="$ROOT/configs/verify-allow.txt"
OUT="${OUT:-$ROOT/work/verify}"

die() { echo "FAIL: $*" >&2; exit 1; }
warn() { echo "WARN: $*" >&2; }
say() { echo "[verify] $*"; }

[ -f "$IMAGE" ] || die "no image at $IMAGE"

# A new base has no booting reference of its own yet. Recording is opt-in
# (VERIFY_RECORD=1) and only possible when the reference file does not exist, so
# it can never quietly replace a reference that we already trust: with the file
# present, the normal diff runs and this branch is not reached.
RECORD=0
if [ ! -f "$REF" ] && [ "${VERIFY_RECORD:-0}" = "1" ]; then
  RECORD=1
  warn "VERIFY_RECORD=1 and no $REF: this build's own config becomes the reference."
  warn "That proves nothing about booting - the boot test is the gate for this one."
else
  [ -f "$REF" ] || die "no reference config at $REF"
fi
mkdir -p "$OUT"

say "identity $IDENTITY   ksu $KSU   reference $(basename "$REF")"
say "image  $IMAGE"
say "$(stat -c '%s bytes' "$IMAGE" 2>/dev/null || stat -f '%z bytes' "$IMAGE")"
say "sha256 $( (sha256sum "$IMAGE" 2>/dev/null || shasum -a 256 "$IMAGE") | cut -d' ' -f1)"

# --- 1. embedded config ----------------------------------------------------
say "extracting embedded config"
python3 - "$IMAGE" "$OUT/built.config" <<'PY'
import gzip, io, sys

img, dst = sys.argv[1], sys.argv[2]
blob = open(img, "rb").read()
start = blob.find(b"IKCFG_ST")
end = blob.find(b"IKCFG_ED")
if start < 0 or end < 0 or end < start:
    sys.exit("no IKCONFIG in this image (CONFIG_IKCONFIG off?)")
data = gzip.GzipFile(fileobj=io.BytesIO(blob[start + 8:end])).read()
open(dst, "wb").write(data)
print("  %d bytes, %d lines -> %s" % (len(data), data.count(b"\n"), dst))
PY

if [ "$RECORD" = "1" ]; then
  cp "$OUT/built.config" "$REF"
  say "recorded $REF from this build"
  say "this diff is therefore empty BY CONSTRUCTION, not because it was verified"
fi

diff -u "$REF" "$OUT/built.config" > "$OUT/config.diff" || true

# Only config statements matter; the diff also carries context and hunk headers.
grep -E '^[-+](CONFIG_|# CONFIG_)' "$OUT/config.diff" > "$OUT/config.changed" || true

# What this build is allowed to change, and nothing else:
#
#   configs/verify-allow.txt   hand-written exceptions (the rename, the driver)
#   configs/tuning.fragment    every symbol the tuning actually sets
#
# The second one is derived rather than remembered, so adding a knob to the
# fragment cannot silently widen what verification tolerates: a symbol that
# changes without being in that file still fails the build. `repro` reads
# neither, because a reproduction has to diff clean.
ALLOW_RE='^$'
ALLOWED_COUNT=0
TUNED_COUNT=0

if [ "$IDENTITY" = "own" ]; then
  ALLOW_RE="$(grep -vE '^[[:space:]]*(#|$)' "$ALLOW" 2>/dev/null | paste -sd'|' - || true)"

  TUNING="$ROOT/work/tuning.fragment"
  # TUNING=diag assembles this file from two sources, so the assembled copy is
  # what defines "the symbols we asked for". Reading configs/tuning.fragment
  # alone failed the first diagnostic build for the two symbols that only the
  # addendum sets - a verifier that is right about the wrong file.
  [ -f "$TUNING" ] || TUNING="$ROOT/configs/tuning.fragment"
  if [ -f "$TUNING" ]; then
    # Only real settings count: CONFIG_X=... or "# CONFIG_X is not set". The file
    # is full of prose that names symbols (the reverted KASAN entry, for one) and
    # mentioning a symbol must never widen what verification forgives.
    TUNE_SYMS="$(grep -E '^(CONFIG_[A-Z0-9_]+=|# CONFIG_[A-Z0-9_]+ is not set)' "$TUNING" | grep -oE 'CONFIG_[A-Z0-9_]+' | sort -u || true)"
    TUNE_RE="$(printf '%s\n' "$TUNE_SYMS" | sed '/^$/d; s/^/^(# )?/' | paste -sd'|' - || true)"
    TUNED_COUNT=$(printf '%s\n' "$TUNE_SYMS" | sed '/^$/d' | wc -l | tr -d ' ')
    if [ -n "$TUNE_RE" ]; then
      if [ -n "$ALLOW_RE" ]; then
        ALLOW_RE="$ALLOW_RE|$TUNE_RE"
      else
        ALLOW_RE="$TUNE_RE"
      fi
    fi
  fi
fi

[ -n "$ALLOW_RE" ] || ALLOW_RE='^$'

if [ "$TUNED_COUNT" -gt 0 ]; then
  say "tuning may differ on $TUNED_COUNT symbol(s), from configs/tuning.fragment"
fi

awk -v re="$ALLOW_RE" '
  { body = substr($0, 2) }
  body ~ re { print > allowed;  next }
            { print > significant }
' allowed="$OUT/config.allowed.diff" significant="$OUT/config.significant.diff" \
  "$OUT/config.changed"

: >> "$OUT/config.allowed.diff"
: >> "$OUT/config.significant.diff"
ALLOWED_COUNT=$(grep -cE '^[-+](# )?CONFIG_' "$OUT/config.allowed.diff" || true)

if [ "$ALLOWED_COUNT" -gt 0 ]; then
  say "accepted differences ($ALLOWED_COUNT lines, see $OUT/config.allowed.diff):"
  sed -n '1,40p' "$OUT/config.allowed.diff" | sed 's/^/    /'
fi

if [ -s "$OUT/config.significant.diff" ]; then
  echo
  echo "Config differs from $(basename "$REF") in a way we did not ask for:"
  echo "  (full diff:   $OUT/config.diff)"
  echo "  (accepted:    $OUT/config.allowed.diff)"
  echo
  sed -n '1,60p' "$OUT/config.significant.diff"
  echo
  if grep -qE '^[-+](# )?CONFIG_(KSU|KPM)' "$OUT/config.significant.diff"; then
    warn "the differences above are in the root stack."
    warn "that block is produced by the pins in configs/pins.env: BAKASU_SETUP_SHA,"
    warn "BAKASU_DRIVER_SHA, SUSFS_SHA. A wrong pin looks exactly like this."
  fi
  die "$(grep -cE '^[-+](# )?CONFIG_' "$OUT/config.significant.diff") unexpected config differences"
fi
say "config: clean"

# --- 2. vermagic -----------------------------------------------------------
# -oE instead of a whole line: the vermagic is the only
# "<version>-<localversion> SMP preempt mod_unload ... aarch64" string in the
# image, but what precedes it in the binary is a layout detail of the linker,
# not something to fail a build over. What matters is the string itself, and
# that is still compared exactly.
BUILT_VERMAGIC=$(strings -n 10 "$IMAGE" \
  | grep -m1 -oE '[0-9]+\.[0-9]+\.[0-9]+-[^ ]+ SMP preempt mod_unload [a-zA-Z0-9_ ]*aarch64' \
  || true)
[ -n "$BUILT_VERMAGIC" ] || die "cannot find a vermagic string in the image"
say "vermagic: $BUILT_VERMAGIC"

case "$IDENTITY" in
  repro)
    [ "$BUILT_VERMAGIC" = "$EXPECTED_VERMAGIC" ] \
      || die "vermagic mismatch, this is NOT a reproduction of the working kernel"
    say "vermagic matches the phone's kernel exactly"
    ;;
  own)
    case "$BUILT_VERMAGIC" in
      "$EXPECTED_LINUX_VERSION-$KERNEL_NAME/"*" SMP preempt mod_unload"*)
        say "vermagic carries our own name, as intended" ;;
      *)
        die "vermagic is not '$EXPECTED_LINUX_VERSION-$KERNEL_NAME/<hash> ...'" ;;
    esac
    ;;
esac

# --- 2b. the tree really is the version it claims --------------------------
# A relabelled tree - Makefile SUBLEVEL bumped and nothing else - yields an Image
# whose version string and vermagic are perfectly correct while all of its code
# is the previous release. That shipped once as "5.10.273" and cost a night of
# chasing a phantom, so it must not be possible to ship again.
#
# One check, and it is precise: a per-release marker that only exists in that
# release's code. A "changed more than the Makefile" heuristic was tried first
# and misfired on honest label commits, so it is gone: a heuristic that cries
# wolf on a correct tree is worse than no heuristic.
#
# When no marker is recorded for a version the check says so out loud, and takes
# the string on trust - never a silent pass.
KSRC="${KSRC:-$ROOT/work/ksrc}"
if [ -f "$KSRC/Makefile" ]; then
  CLAIMED="$(awk -F' = ' '/^VERSION =/{v=$2} /^PATCHLEVEL =/{p=$2} /^SUBLEVEL =/{s=$2} END{print v"."p"."s}' "$KSRC/Makefile" 2>/dev/null || true)"
  if [ -n "${CLAIMED:-}" ]; then
    say "tree claims Linux $CLAIMED"
    MARKER_FILE=""
    MARKER=""
    case "$CLAIMED" in
      5.10.273)
        MARKER_FILE=arch/arm64/include/asm/cpucaps.h
        MARKER=ARM64_WORKAROUND_BROKEN_AMU_CONSTCNT
        ;;
    esac
    if [ -n "$MARKER" ]; then
      if grep -q "$MARKER" "$KSRC/$MARKER_FILE" 2>/dev/null; then
        say "version integrity: $CLAIMED code is really there ($MARKER)"
      else
        die "the tree claims $CLAIMED but does not contain $CLAIMED's code ($MARKER missing from $MARKER_FILE). That is a version-string bump, not that release."
      fi
    else
      warn "no version marker recorded for $CLAIMED, the string is taken on trust"
    fi
  fi
fi

# --- 3. the options we actually asked for ---------------------------------
for opt in CONFIG_LTO_CLANG_THIN=y CONFIG_CFI_CLANG=y; do
  grep -qx "$opt" "$OUT/built.config" || die "expected $opt in the built config"
done
if [ "$KSU" = "no" ]; then
  # Absent is a third state, and it is the correct one for a build with no root
  # driver: without drivers/kernelsu there is no CONFIG_KSU symbol at all, so
  # kconfig writes neither "=y" nor "is not set". This check used to demand the
  # latter and failed a good kernel - the first no-root build ever produced.
  if grep -qx 'CONFIG_KSU=y' "$OUT/built.config"; then
    die "KSU=no, but CONFIG_KSU is enabled in the built config"
  fi
  if grep -q 'CONFIG_KSU' "$OUT/built.config"; then
    warn "KSU=no, but the config still mentions CONFIG_KSU:"
    grep -n 'CONFIG_KSU' "$OUT/built.config" | head -5 | sed 's/^/    /'
  else
    say "root: none (CONFIG_KSU absent from the config, as expected with no driver)"
  fi
  say "lto/cfi: present, root: none (as asked)"
else
  for opt in CONFIG_KSU=y CONFIG_KSU_SUSFS=y; do
    grep -qx "$opt" "$OUT/built.config" || die "expected $opt in the built config"
  done
  say "root/susfs/lto/cfi: present"
fi

# --- 4. is our root block one we know boots? ------------------------------
# Both references are KernelSU-Next, and the phone's own config is the primary
# one: matching it means matching the kernel this device is running right now.
# Templar is the second booting sample, there to catch a block that matches
# neither.
ksu_block() { grep -E '^CONFIG_(KSU|KPM)' "$1" | sort; }

same_ksu_block() {
  diff -q <(ksu_block "$1") <(ksu_block "$2") >/dev/null
}

case "$IDENTITY:$KSU" in
  repro:*)
    same_ksu_block "$OUT/built.config" "$REF" \
      || die "CONFIG_KSU block differs from $(basename "$REF"); repro must match the phone exactly"
    say "root block matches the phone's kernel (KernelSU-Next) exactly"
    ;;
  own:yes)
    for refname in "$KSU_REF_CONFIG" "$KSU_REF_CONFIG_2"; do
      [ -n "$refname" ] || continue
      KREF="$ROOT/configs/$refname"
      [ -f "$KREF" ] || continue
      diff -u <(ksu_block "$KREF") <(ksu_block "$OUT/built.config") \
        > "$OUT/ksu-$refname.diff" || true
      if [ -s "$OUT/ksu-$refname.diff" ]; then
        warn "root block differs from $refname:"
        sed -n '1,40p' "$OUT/ksu-$refname.diff" | sed 's/^/    /'
      else
        say "root block matches $refname exactly"
      fi
    done
    # Informational, not fatal: own tracks the KernelSU-Next tip on purpose, so a
    # new upstream symbol shows up here first. What would be a red flag is
    # CONFIG_KSU_SUSFS going missing, and step 3 already fails on that.
    ;;
esac

# --- 5. KMI: exported symbol CRCs must not drift -----------------------------
# A vendor module carries the CRCs it was built against in its __versions
# section; the kernel refuses to load it if any of them differ. Our tuning and
# our extra drivers are compiled into the Image, so the way to know a release
# can still load /vendor_dlkm's modules is to prove the exported symbol table
# did not change. Module.symvers is exactly that table, with CRCs.
#
# The reference is recorded from a build that booted, then enforced on every
# build after it. New symbols are fine (nothing was built against them);
# changed or missing ones are not.
KMI_REF="$ROOT/configs/kmi-reference.txt"
SYMVERS="$ROOT/work/out/Module.symvers"
if [ -f "$SYMVERS" ]; then
  KMI_CUR="$OUT/kmi-current.txt"
  awk 'NF >= 2 { print $2, $1 }' "$SYMVERS" | sort -u > "$KMI_CUR"
  if [ ! -f "$KMI_REF" ]; then
    warn "KMI: no configs/kmi-reference.txt yet; recorded $(wc -l < "$KMI_CUR") exported CRCs"
    warn "KMI: review $KMI_CUR and commit it as configs/kmi-reference.txt to start enforcing"
  else
    cut -d' ' -f1 "$KMI_REF" | sort -u > "$OUT/kmi-ref.names"
    cut -d' ' -f1 "$KMI_CUR" | sort -u > "$OUT/kmi-cur.names"
    ADDED=$(comm -13 "$OUT/kmi-ref.names" "$OUT/kmi-cur.names" | wc -l)
    REMOVED=$(comm -23 "$OUT/kmi-ref.names" "$OUT/kmi-cur.names" | wc -l)
    join -j1 "$KMI_REF" "$KMI_CUR" | awk '$2 != $3 { print $1, $2, $3 }' \
      > "$OUT/kmi-changed.txt"
    CHANGED=$(wc -l < "$OUT/kmi-changed.txt")
    say "KMI: $(wc -l < "$OUT/kmi-ref.names") reference symbols, $ADDED new, $CHANGED changed, $REMOVED gone"
    if [ "$CHANGED" -ne 0 ]; then
      sed -n '1,20p' "$OUT/kmi-changed.txt" | sed 's/^/    /'
      die "KMI: $CHANGED exported symbol CRC(s) changed; vendor modules built for this KMI would refuse to load"
    fi
    [ "$REMOVED" -eq 0 ] || die "KMI: $REMOVED exported symbol(s) are no longer exported"
  fi
fi

# --- summary ---------------------------------------------------------------
echo
echo "PASS - comparable to configs/$(basename "$REF")"
echo "  config diff : $OUT/config.diff"
echo "  accepted    : $OUT/config.allowed.diff"
echo "  vermagic    : $BUILT_VERMAGIC"
echo "  identity    : $IDENTITY   ksu: $KSU"
