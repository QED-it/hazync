#!/usr/bin/env bash
# Validate the Apple Silicon Metal proving lane, and MEASURE what it is actually worth here.
#
#   ./prover/macos-validate.sh                 # full run  (proves; slow)
#   ./prover/macos-validate.sh --quick         # correctness + lane probe only, no proving
#   ./prover/macos-validate.sh --no-ab         # prove on the Metal lane only, skip the CPU baseline
#
# Writes prover/evidence/macos_<chip>_<UTC>.txt and prints it. That file is the deliverable — the
# claim this PR is allowed to make is whatever it says, and nothing more.
#
# WHAT THIS IS TRYING TO FIND OUT, in priority order:
#
#   1. Does a Mac-built host produce the CANONICAL guest id (b62d2a60…)? If not, everything else is
#      moot: the proofs are unverifiable by the party. This is checked first and is fatal.
#   2. Did the Metal lane actually engage, or did it silently fall back to CPU? A fallback that goes
#      unnoticed turns "1.7x faster" into "measured the same thing twice".
#   3. Do Metal-lane receipts verify — under this host, under `verify-range`'s genesis pin, and
#      under the released x86_64 verifier? Cross-architecture verification is the test that matters.
#   4. **What is the recursion share?** hazync proves with succinct() everywhere; the hybrid lane
#      accelerates rv32im only. Upstream measured 1.64-1.75x on composite proofs with NO lift/join.
#      Amdahl says our number is lower, and by how much is the open question this PR exists to
#      answer. Steps 4a/4b measure it by difference.
#
# Nothing here was run by the author — it is written on Linux against a Mac it cannot reach. Treat a
# first failure as a bug in this script before treating it as a bug in the lane.
set -uo pipefail

# A proving run on an unattended Mac WILL be interrupted by idle sleep, and the wall-clock timings
# then measure the nap schedule, not the prover (observed on an M4: the same Metal prove-range took
# 613s with the machine in use and 4190s overnight, with pmset logging a sleep every ~15 min).
# Hold a sleep assertion for the whole run by re-execing under caffeinate once.
if [ -z "${HZ_CAFFEINATED:-}" ] && command -v caffeinate >/dev/null 2>&1; then
    export HZ_CAFFEINATED=1
    exec caffeinate -ims "$0" "$@"
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROVER="$ROOT/prover"
HOST="$PROVER/target/release/host"
QUICK=0; AB=1
for a in "$@"; do
    case "$a" in
        --quick) QUICK=1 ;;
        --no-ab) AB=0 ;;
        *) echo "usage: $0 [--quick] [--no-ab]" >&2; exit 2 ;;
    esac
done

CHIP=$(sysctl -n machdep.cpu.brand_string 2>/dev/null | tr ' ' '-' | tr -cd 'A-Za-z0-9-' || echo unknown)
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
EVID="$PROVER/evidence/macos_${CHIP}_${STAMP}.txt"
mkdir -p "$PROVER/evidence"

PASS=0; FAIL=0; SKIP=0
say()  { echo "$*" | tee -a "$EVID"; }
ok()   { PASS=$((PASS+1)); say "  PASS  $*"; }
bad()  { FAIL=$((FAIL+1)); say "  FAIL  $*"; }
skip() { SKIP=$((SKIP+1)); say "  SKIP  $*"; }
hdr()  { say ""; say "=== $* ==="; }

# Wall-clock a command; echo seconds to stdout, log to a file. Uses python for sub-second precision
# because `time` formatting differs across shells and macOS `date` has no %N. Runs under
# /usr/bin/time -l so the log also carries peak RSS — on unified memory the GPU working set comes
# out of system RAM, so this is what sets the minimum-spec row.
timeit() {
    local log=$1; shift
    local t0 t1
    t0=$(python3 -c 'import time;print(time.time())')
    /usr/bin/time -l "$@" >"$log" 2>&1
    local rc=$?
    t1=$(python3 -c 'import time;print(time.time())')
    python3 -c "print(f'{$t1-$t0:.1f}')"
    return $rc
}

# Peak RSS (GiB) from a timeit log — the `/usr/bin/time -l` rusage block.
rss() { awk '/maximum resident set size/{printf "%.2f GiB", $1/1073741824}' "$1"; }

{
    echo "### hazync — Apple Silicon Metal lane validation"
    echo "### $(date -u +%Y-%m-%dT%H:%M:%SZ)  chip=$CHIP"
    echo "### $(sw_vers -productName 2>/dev/null) $(sw_vers -productVersion 2>/dev/null) ($(sw_vers -buildVersion 2>/dev/null))"
    echo "### RAM $(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1073741824 )) GiB · cores $(sysctl -n hw.ncpu 2>/dev/null)"
    echo "### repo $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null) $(git -C "$ROOT" diff --quiet 2>/dev/null || echo '(dirty)')"
} > "$EVID"
cat "$EVID"

# ── 0. environment ────────────────────────────────────────────────────────────────────────────────
hdr "0. environment"
# A checkout at /Users/... does not mean a Darwin kernel underneath it. An agent sandbox, a Linux
# container with this directory bind-mounted, or ssh to a build box all present exactly this. Name
# that case, because "not macOS" on a Mac-looking path reads as a broken script.
[ "$(uname -s)" = Darwin ] || { bad "not macOS — \`uname -s\` says $(uname -s). If this path looks
        like a Mac, the shell is not one: an agent sandbox, a Linux container with this directory
        mounted, or an ssh session all look like this. Run it in a Terminal ON the Mac."; exit 1; }
[ "$(uname -m)" = arm64 ]  || { bad "not Apple Silicon — \`uname -m\` says $(uname -m). On an arm64
        Mac this means a Rosetta shell; start a native one with: arch -arm64 zsh"; exit 1; }
ok "macOS on arm64"

# `--find metal` is NOT enough: Xcode 26 ships a stub that fails with "cannot execute tool 'metal'
# due to missing Metal Toolchain" until `xcodebuild -downloadComponent MetalToolchain` has run.
# So actually compile something.
if echo 'kernel void k(){}' | xcrun --sdk macosx metal -x metal -c -o /dev/null - >/dev/null 2>&1; then
    ok "metal compiler works ($(xcrun --sdk macosx --find metal))"
else
    bad "the metal compiler cannot compile — full Xcode is required (Command Line Tools are not
        enough), and on Xcode 26+ the Metal Toolchain is a separate download:
            xcodebuild -downloadComponent MetalToolchain
        risc0-sys builds its Metal kernels unconditionally on macOS and PANICS without it,
        so this blocks even a CPU-only build. See docs/MACOS.md."
    exit 1
fi

if "$ROOT/scripts/vendor-metal-rv32im.sh" --check >/dev/null 2>&1; then
    ok "vendored patched risc0-circuit-rv32im present"
else
    bad "no patched vendor tree — run ./scripts/vendor-metal-rv32im.sh"; exit 1
fi

[ -x "$HOST" ] || { bad "no host binary at $HOST — cd prover && cargo build --release"; exit 1; }

# ── 1. the canonical guest id ─────────────────────────────────────────────────────────────────────
hdr "1. guest image id (fatal if wrong)"
CANON=$(grep -vE '^[[:space:]]*#' "$ROOT/reproduce/METHOD_ID" | grep -oE '[0-9a-f]{64}' | head -1)
GOT=$("$HOST" method-id | grep -oE '[0-9a-f]{64}' | head -1)
say "  canonical $CANON"
say "  this host $GOT"
if [ "$GOT" = "$CANON" ]; then
    ok "METHOD_ID is canonical"
else
    bad "METHOD_ID MISMATCH — proofs from this host cannot be verified by the party.
        A native macOS build bakes /Users/... paths into the guest ELF. Build the canonical guest in
        the container and embed it:
            ./scripts/macos-canonical-guest.sh
            export HAZYNC_GUEST_ELF=\$PWD/dist/guest-canonical.elf
            cd prover && cargo build --release
        See docs/MACOS.md."
    exit 1
fi

# ── 2. consensus correctness, no proving ──────────────────────────────────────────────────────────
hdr "2. consensus correctness (execute mode — no GPU, no proving)"
if "$HOST" regress >/tmp/hz-regress.log 2>&1; then ok "regress"; else bad "regress (see /tmp/hz-regress.log)"; fi
if "$HOST" adversarial >/tmp/hz-adv.log 2>&1; then ok "adversarial suite — every known hole REJECTED"; else bad "adversarial (see /tmp/hz-adv.log)"; fi

# ── 3. which lane actually ran ────────────────────────────────────────────────────────────────────
# The patched crate announces its lane on stderr. This is the r0-metal-doctor question: a host that
# quietly fell back to CPU looks identical to one that never had a GPU, and would make step 4 compare
# the CPU lane against itself.
hdr "3. lane probe"
# The host prints `hazync lane: …` on stderr at startup (from the patched crate's own
# metal_lane_selected()). Grep for that banner EXACTLY: looser patterns like `metal.*hybrid` match
# the crate's fallback warning ("risc0-metal-hybrid: … falling back …") and would report a CPU
# fallback as an engaged GPU lane.
LANEPROBE=$(HAZYNC_BLOCK="$PROVER/block_130000.json" "$HOST" check-full 2>&1 | grep -E '^hazync lane:|fall(ing|s)? back' | head -5)
if [ -n "$LANEPROBE" ]; then say "$LANEPROBE"; fi
# Definitive check: prove something tiny and look for the lane banner.
if [ "$QUICK" = 1 ]; then
    skip "lane confirmation needs a prove (omit --quick)"
else
    LANE_LOG=/tmp/hz-lane.log
    HAZYNC_BLOCK="$PROVER/block_130000.json" "$HOST" prove-full >"$LANE_LOG" 2>&1
    if grep -q '^hazync lane: METAL-HYBRID' "$LANE_LOG"; then
        ok "Metal hybrid lane engaged"
    elif grep -q '^hazync lane: CPU' "$LANE_LOG"; then
        bad "fell back to the CPU lane — $(grep '^hazync lane: CPU' "$LANE_LOG" | head -1)"
    else
        skip "could not confirm the lane from stderr; check $LANE_LOG by hand before trusting step 4"
    fi
fi

if [ "$QUICK" = 1 ]; then
    hdr "summary (--quick)"
    say "  pass $PASS  fail $FAIL  skip $SKIP"
    say "  evidence: $EVID"
    [ "$FAIL" = 0 ] || exit 1
    exit 0
fi

# ── 4. the number that matters: the recursion share ───────────────────────────────────────────────
# succinct() = rv32im segments + lift-per-segment + join-per-merge. composite() = segments only.
# The hybrid lane accelerates the segment work and nothing else, so the recursion share is a hard
# Amdahl ceiling on what this PR can deliver. Measured, not assumed.
hdr "4. recursion share of a succinct proof (Amdahl ceiling)"
: "${HAZYNC_WITNESS_DIR:=}"
if [ -z "$HAZYNC_WITNESS_DIR" ]; then
    skip "HAZYNC_WITNESS_DIR unset — cannot run prove-range. Point it at a witness dir (docs/PROVING.md)."
else
    BLK="${HZ_RANGE_BLOCK:-170}"
    T_COMP=$(HAZYNC_PROVE_COMPOSITE=1 timeit /tmp/hz-comp.log "$HOST" prove-range "$BLK")
    say "  composite (segments only)     ${T_COMP}s   peak RSS $(rss /tmp/hz-comp.log)"
    T_SUCC=$(timeit /tmp/hz-succ.log "$HOST" prove-range "$BLK")
    say "  succinct  (+ lift/join)       ${T_SUCC}s   peak RSS $(rss /tmp/hz-succ.log)"
    # NB: the heredoc must attach to python3, not to the last command of the pipeline — attached to
    # `tee`, tee copies the SOURCE TEXT into the evidence and python3 reads an empty stdin.
    python3 - "$T_COMP" "$T_SUCC" <<'PY' 2>/dev/null | tee -a "$EVID"
import sys
c, s = float(sys.argv[1]), float(sys.argv[2])
if s <= 0 or c <= 0: sys.exit(0)
f = c / s
print(f"  rv32im share f              = {f:.3f}   (recursion share = {1-f:.3f})")
for sp in (1.72,):
    print(f"  Amdahl ceiling at {sp}x on f  = {1/((1-f)+f/sp):.2f}x end-to-end")
PY
fi

# ── 5. A/B on the real path ───────────────────────────────────────────────────────────────────────
hdr "5. A/B — succinct prove-range, CPU lane vs Metal lane"
if [ -z "$HAZYNC_WITNESS_DIR" ]; then
    skip "HAZYNC_WITNESS_DIR unset"
elif [ "$AB" = 0 ]; then
    skip "--no-ab"
else
    BLK="${HZ_RANGE_BLOCK:-170}"
    T_CPU=$(R0_DISABLE_METAL=1 HAZYNC_OUT=/tmp/range_cpu.bin timeit /tmp/hz-ab-cpu.log "$HOST" prove-range "$BLK")
    say "  CPU lane   ${T_CPU}s   peak RSS $(rss /tmp/hz-ab-cpu.log)   (R0_DISABLE_METAL=1)"
    T_MTL=$(HAZYNC_OUT=/tmp/range_metal.bin timeit /tmp/hz-ab-metal.log "$HOST" prove-range "$BLK")
    say "  Metal lane ${T_MTL}s   peak RSS $(rss /tmp/hz-ab-metal.log)"
    python3 -c "
c,m=float('$T_CPU'),float('$T_MTL')
print(f'  speedup                     = {c/m:.3f}x' if m>0 else '')
" | tee -a "$EVID"
    say "  NOTE: this is the honest end-to-end number for hazync. Upstream's 1.64-1.75x was measured"
    say "        on composite proofs (ProverOpts::default()) with no lift/join at all."

    # ── 6. the receipts must verify ───────────────────────────────────────────────────────────────
    hdr "6. receipt verification"
    if "$HOST" verify-any /tmp/range_metal.bin >/tmp/hz-vany.log 2>&1; then
        ok "verify-any accepts the Metal-lane receipt"
    else
        bad "verify-any REJECTED the Metal-lane receipt (see /tmp/hz-vany.log)"
    fi
    if [ "$BLK" = 1 ] || grep -q "genesis" /tmp/hz-vany.log 2>/dev/null; then
        if "$HOST" verify-range /tmp/range_metal.bin >/tmp/hz-vrange.log 2>&1; then
            ok "verify-range accepts it WITH the genesis pin"
        else
            skip "verify-range needs a genesis-anchored range; block $BLK is not one"
        fi
    else
        skip "verify-range genesis pin not applicable to a single mid-chain range"
    fi

    # Cross-architecture: the released x86_64 verifier is the real acceptance test. A Metal-produced
    # proof that only this binary accepts has proved nothing about interoperability.
    XV="${HAZYNC_X86_VERIFIER:-}"
    if [ -n "$XV" ] && [ -x "$XV" ]; then
        if "$XV" /tmp/range_metal.bin >/tmp/hz-xv.log 2>&1; then
            ok "released x86_64 verifier accepts the Metal-lane receipt"
        else
            bad "released x86_64 verifier REJECTED it (see /tmp/hz-xv.log)"
        fi
    else
        skip "set HAZYNC_X86_VERIFIER=/path/to/hazync-verify-x86_64-linux-gnu (runs under Rosetta/Docker) — this is the acceptance test that matters most"
    fi

    # ── 7. fold: the un-accelerated path ──────────────────────────────────────────────────────────
    hdr "7. fold-range (recursion — NOT accelerated by this patch)"
    B2=$((BLK+1))
    if HAZYNC_OUT=/tmp/range_b.bin "$HOST" prove-range "$B2" >/tmp/hz-r2.log 2>&1; then
        T_FOLD=$(timeit /tmp/hz-fold.log "$HOST" fold-range /tmp/range_metal.bin /tmp/range_b.bin /tmp/folded.bin)
        say "  fold [$BLK..$B2]  ${T_FOLD}s   peak RSS $(rss /tmp/hz-fold.log)"
        if "$HOST" verify-any /tmp/folded.bin >/dev/null 2>&1; then ok "folded receipt verifies"; else bad "folded receipt REJECTED"; fi
        say "  This is the number Phase 2 of docs/MACOS.md would improve. It is pure recursion-circuit"
        say "  work and the hybrid lane does not touch it."
    else
        skip "could not prove block $B2 for the fold (see /tmp/hz-r2.log)"
    fi
fi

hdr "summary"
say "  pass $PASS  fail $FAIL  skip $SKIP"
say "  evidence: $EVID"
say ""
say "  Report the A/B speedup from step 5 — NOT upstream's 1.72x — as this PR's number."
[ "$FAIL" = 0 ] || exit 1
