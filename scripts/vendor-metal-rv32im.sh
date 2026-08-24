#!/usr/bin/env bash
# Vendor risc0-circuit-rv32im 4.0.5 + the Metal hybrid patch, for Apple Silicon proving.
#
#   ./scripts/vendor-metal-rv32im.sh              # fetch, verify, patch, wire up
#   ./scripts/vendor-metal-rv32im.sh --check      # verify an existing vendor tree, change nothing
#   ./scripts/vendor-metal-rv32im.sh --revert     # remove the vendor tree and the cargo override
#
# WHY A SCRIPT AND NOT A COMMITTED VENDOR TREE. The crate is 15 MB, almost all of it zirgen-generated
# source and a riscv-tests tarball. Committing that would dwarf the 688-line change it exists to
# carry, and would make the patch impossible to review against upstream. So we ship the patch — the
# house pattern already used for Bitcoin Core (patches/0001, patches/0002, applied by
# provision-vps.sh) — and fetch the pristine crate on demand.
#
# WHY .cargo/config.toml AND NOT prover/Cargo.toml. Cargo accepts [patch.crates-io] in both, but
# putting it in the manifest would change the build for EVERY platform, including the Linux CPU and
# CUDA provers that are currently producing the board's proofs. `prover/.cargo/config.toml` is
# generated, gitignored, and read only on the machine that ran this script — so a Mac contributor
# opts in without touching a single tracked file that a Linux prover reads.
#
# NOTE ON prover/Cargo.lock. Cargo records the patched source in the lockfile, so a Mac build WILL
# show prover/Cargo.lock as modified. That is expected and must not be committed:
#   git checkout prover/Cargo.lock
# `--revert` does this for you. scripts/check-versions.sh would otherwise flag it.
set -euo pipefail

CRATE=risc0-circuit-rv32im
VER=4.0.5
# The same sha256 prover/Cargo.lock already pins for this crate. If these ever disagree, the lockfile
# wins and this constant is stale — that is a bug in this script, not a reason to override.
CRATE_SHA256=cb11231aa4b74bcc0c8d16597893fbd7ea6f6a9ebbc35e16bfd06b467c7ee104

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PATCH="$ROOT/patches/0003-risc0-circuit-rv32im-4.0.5-metal-hybrid.patch"
VENDOR="$ROOT/prover/vendor"
DEST="$VENDOR/$CRATE"
CARGO_CFG="$ROOT/prover/.cargo/config.toml"

MODE="${1:-vendor}"

die() { echo "error: $*" >&2; exit 1; }
note() { echo "  $*"; }

# ── revert ────────────────────────────────────────────────────────────────────────────────────────
if [ "$MODE" = --revert ]; then
    rm -rf "$VENDOR" "$ROOT/prover/.cargo"
    if git -C "$ROOT" ls-files --error-unmatch prover/Cargo.lock >/dev/null 2>&1; then
        git -C "$ROOT" checkout -- prover/Cargo.lock 2>/dev/null || true
    fi
    echo "reverted: vendor tree, prover/.cargo/config.toml, prover/Cargo.lock"
    exit 0
fi

[ -f "$PATCH" ] || die "missing $PATCH"

# ── the lockfile cross-check ──────────────────────────────────────────────────────────────────────
# The constant above is a convenience; prover/Cargo.lock is the authority. Disagreement means someone
# bumped the dependency without regenerating the patch, which is exactly the silent-drift case.
#
# Two lockfile states are legitimate:
#   1. pristine — the entry carries a crates.io checksum, which must equal CRATE_SHA256;
#   2. already vendored — after any `cargo build`, cargo records the [patch] (path source), which
#      DROPS the checksum line. The version pin is still asserted; the bytes were verified when the
#      vendor tree was created, and --check verifies the tree itself below.
# Without case 2, --check could never pass after the first build.
LOCK_STATE=$(python3 - "$ROOT/prover/Cargo.lock" <<'PY'
import re, sys
txt = open(sys.argv[1]).read()
for pkg in txt.split('[[package]]'):
    if 'name = "risc0-circuit-rv32im"' in pkg and 'version = "4.0.5"' in pkg:
        m = re.search(r'checksum = "([0-9a-f]{64})"', pkg)
        print(m.group(1) if m else "patched"); break
PY
)
[ -n "$LOCK_STATE" ] || die "prover/Cargo.lock does not pin risc0-circuit-rv32im 4.0.5 — this patch is for that exact version"
if [ "$LOCK_STATE" = patched ]; then
    note "lockfile pins $CRATE $VER via the vendored patch (no checksum — expected after a build)"
else
    [ "$LOCK_STATE" = "$CRATE_SHA256" ] || die "checksum drift: Cargo.lock says $LOCK_STATE, this script expects $CRATE_SHA256
       The dependency moved. Re-derive the patch (see patches/0003 header) before vendoring."
    note "lockfile pins $CRATE $VER @ $LOCK_STATE — matches"
fi

# ── check mode ────────────────────────────────────────────────────────────────────────────────────
if [ "$MODE" = --check ]; then
    [ -d "$DEST" ] || die "no vendor tree at $DEST — run without --check first"
    [ -f "$DEST/src/prove/hal/metal.rs" ] || die "vendor tree has no Metal HAL — it is not patched"
    grep -q 'version = "=3.0.5"' "$DEST/Cargo.toml" || die "vendor tree Cargo.toml is not the patched one"
    echo "OK: vendor tree present and patched"
    exit 0
fi

command -v curl >/dev/null || die "curl not found"
command -v patch >/dev/null || die "patch not found (macOS: it ships with the Command Line Tools)"
command -v shasum >/dev/null || command -v sha256sum >/dev/null || die "no sha256 tool"
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# ── fetch + verify the pristine crate ─────────────────────────────────────────────────────────────
note "fetching $CRATE $VER from static.crates.io"
curl -sfL "https://static.crates.io/crates/$CRATE/$CRATE-$VER.crate" -o "$WORK/c.crate" \
    || die "download failed"
GOT=$(sha256 "$WORK/c.crate")
[ "$GOT" = "$CRATE_SHA256" ] || die "checksum mismatch: got $GOT, want $CRATE_SHA256"
note "sha256 verified"

tar xzf "$WORK/c.crate" -C "$WORK"
PRISTINE="$WORK/$CRATE-$VER"
[ -d "$PRISTINE" ] || die "unexpected crate layout"

# ── the two "the rebase is inert" facts, re-derived rather than trusted ───────────────────────────
# patches/0003 claims (a) rv32im 4.0.4 -> 4.0.5 left src/prove/ byte-identical and (b) risc0-zkp
# 3.0.4 -> 3.0.5 left src/hal/ byte-identical. Both are the entire safety argument for rebasing
# someone else's exactly-pinned patch onto versions they did not audit. Checking them costs two
# downloads, so we check them every time rather than trusting a comment.
verify_inert() {
    local name=$1 old=$2 new=$3 subdir=$4
    curl -sfL "https://static.crates.io/crates/$name/$name-$old.crate" -o "$WORK/$name-$old.crate" || return 1
    curl -sfL "https://static.crates.io/crates/$name/$name-$new.crate" -o "$WORK/$name-$new.crate" || return 1
    tar xzf "$WORK/$name-$old.crate" -C "$WORK"
    tar xzf "$WORK/$name-$new.crate" -C "$WORK"
    diff -r "$WORK/$name-$old/$subdir" "$WORK/$name-$new/$subdir" >/dev/null
}

if verify_inert "$CRATE" 4.0.4 4.0.5 src/prove; then
    note "rebase fact 1 OK: $CRATE 4.0.4 -> 4.0.5 leaves src/prove/ byte-identical"
else
    die "rebase fact 1 FAILED: $CRATE src/prove/ changed between 4.0.4 and 4.0.5.
       patches/0003 was rebased on the assumption that it did not. Re-audit before proceeding."
fi

if verify_inert risc0-zkp 3.0.4 3.0.5 src/hal; then
    note "rebase fact 2 OK: risc0-zkp 3.0.4 -> 3.0.5 leaves src/hal/ byte-identical"
else
    die "rebase fact 2 FAILED: risc0-zkp src/hal/ changed between 3.0.4 and 3.0.5.
       The hybrid HAL's pointer and synchronous-dispatch invariants were audited against 3.0.4.
       Re-audit them against 3.0.5 (see risc0-metal-hybrid REAUDIT.md) before proceeding."
fi

# ── regenerate-patch mode (maintenance) ───────────────────────────────────────────────────────────
if [ "$MODE" = --regenerate-patch ]; then
    die "--regenerate-patch is a maintenance path and is deliberately not automated.
       Apply the upstream risc0-metal-hybrid patch to a pristine tree by hand, resolve the
       Cargo.toml zkp pin, then 'diff -ruN' pristine against patched. See the patches/0003 header."
fi

# ── apply ─────────────────────────────────────────────────────────────────────────────────────────
note "applying patches/0003"
( cd "$WORK" && patch -p1 --no-backup-if-mismatch --forward < "$PATCH" ) >/dev/null \
    || die "patch did not apply cleanly to a pristine $CRATE $VER"
[ -f "$PRISTINE/src/prove/hal/metal.rs" ] || die "patch applied but the Metal HAL is missing"

mkdir -p "$VENDOR"
rm -rf "$DEST"
mv "$PRISTINE" "$DEST"
# Cargo refuses a [patch] source that still carries registry checksum metadata.
rm -f "$DEST/.cargo-checksum.json"
note "vendored to prover/vendor/$CRATE"

# ── wire it up, without touching a tracked file ───────────────────────────────────────────────────
mkdir -p "$(dirname "$CARGO_CFG")"
cat > "$CARGO_CFG" <<'CFG'
# GENERATED by scripts/vendor-metal-rv32im.sh — do not commit (see prover/.gitignore).
#
# Redirects risc0-circuit-rv32im to the vendored tree carrying patches/0003, which adds the Metal
# hybrid proving lane on Apple Silicon. Deliberately here and not in prover/Cargo.toml: this file is
# machine-local, so Linux CPU and CUDA builds are bit-identical to what they build today.
#
# Remove with: ./scripts/vendor-metal-rv32im.sh --revert
[patch.crates-io]
risc0-circuit-rv32im = { path = "vendor/risc0-circuit-rv32im" }
CFG
note "wrote prover/.cargo/config.toml"

cat <<'DONE'

Vendored. Next:

  cd prover && cargo build --release

The Metal lane selects itself at runtime on Apple Silicon — no feature flag. Force the CPU lane
with R0_DISABLE_METAL=1. Verify which lane actually ran with `prover/macos-validate.sh`.

Reminder: `git checkout prover/Cargo.lock` before committing anything — cargo will have recorded
the patched source there.
DONE
