#!/usr/bin/env bash
# Join the proof party from an Apple Silicon Mac — the last mile after docs/MACOS.md.
#
#   ./scripts/macos-join-party.sh <yourname>
#
# CONTRIBUTING.md Step 1 is "download the prebuilt prover". There is no prebuilt Mac prover, so a Mac
# contributor has already built one from source by the time they get here (docs/MACOS.md). This script
# does the rest of Steps 1-3: the signing library, the identity, the environment, and the pre-flight.
# It changes nothing about how proving works — the contributor CLI is portable Python and needs no
# Mac-specific patch. What it does is stop you from finding out about a missing piece an hour into a
# prove.
#
# It is safe to re-run. It writes ~/.hazync-env, which you source in each new shell.
#
# After it passes:
#     source ~/.hazync-env
#     ./coordinator/hazync run          # claim a block, prove it, submit it
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOST="$ROOT/prover/target/release/host"
CLI="$ROOT/coordinator/hazync"
ENVFILE="$HOME/.hazync-env"
COORD="${COORD_URL:-https://bitcoinghost.org/hazync}"
HANDLE="${1:-}"

die()  { echo "✗ $*" >&2; exit 1; }
ok()   { echo "✓ $*"; }
warn() { echo "! $*"; }

echo "hazync — join the party from macOS"
echo

# ── 1. the machine ────────────────────────────────────────────────────────────────────────────────
# The likeliest way to see this is not "wrong computer" — it is a shell that only LOOKS local. An
# agent sandbox, a Linux container with the repo bind-mounted, `docker run -v $PWD`, or ssh to a
# build box all put a Linux kernel under a checkout whose path is /Users/you/... . The path proves
# nothing about the kernel, so say so rather than just reporting the uname.
[ "$(uname -s)" = Darwin ] || die "this is not macOS — \`uname -s\` says $(uname -s).
   Proving on the GPU needs the real machine. A checkout under /Users/... is not enough: a Linux
   container with this directory mounted, an agent sandbox, or an ssh session to a build box all
   look like this. Open a Terminal ON the Mac and run it there:
       cd $ROOT && ./scripts/macos-join-party.sh <yourname>"
[ "$(uname -m)" = arm64 ]  || die "not Apple Silicon — \`uname -m\` says $(uname -m).
   If this is an Intel Mac, there is no Metal hybrid lane for it (patches/0003 is gated on
   macos+aarch64) and no prebuilt prover. If it is an arm64 Mac reporting x86_64, you are under
   Rosetta — start a native shell: arch -arm64 zsh"
ok "macOS on arm64"

# ── 2. the prover ─────────────────────────────────────────────────────────────────────────────────
# Built, canonical, and on the Metal lane. All three are checked because all three fail differently
# and only the first one fails loudly.
[ -x "$HOST" ] || die "no prover at $HOST
   Build it first — see docs/MACOS.md:
       ./scripts/macos-canonical-guest.sh
       export HAZYNC_GUEST_ELF=\"\$PWD/dist/guest-canonical.elf\"
       ./scripts/vendor-metal-rv32im.sh
       cd prover && cargo build --release"
ok "prover binary: $HOST"

# One invocation answers both questions. The lane banner goes to stderr at startup — before command
# dispatch — so `method-id` reports the lane too, without paying for a real consensus run.
LANEFILE=$(mktemp)
trap 'rm -f "$LANEFILE"' EXIT
CANON=$(grep -vE '^[[:space:]]*#' "$ROOT/reproduce/METHOD_ID" | grep -oE '[0-9a-f]{64}' | head -1)
MINE=$("$HOST" method-id 2>"$LANEFILE" | grep -oE '[0-9a-f]{64}' | head -1)
[ -n "$MINE" ] || die "\`host method-id\` printed no image id"
if [ "$MINE" = "$CANON" ]; then
    ok "guest METHOD_ID is canonical (${MINE:0:8}…)"
else
    die "METHOD_ID MISMATCH
   yours:     $MINE
   canonical: $CANON
   Every proof you submit would be rejected. You almost certainly built without HAZYNC_GUEST_ELF.
   Rebuild from inside prover/ with it exported — see docs/MACOS.md."
fi

# The Metal lane is not required to prove, only to prove quickly. Report it; do not block on it.
LANE=$(grep -m1 '^hazync lane:' "$LANEFILE")
case "$LANE" in
    *METAL-HYBRID*) ok "${LANE#hazync lane: }" ;;
    *)              warn "${LANE:-lane banner not found} — proving will work but stays on the CPU lane" ;;
esac

# ── 3. the signing library ────────────────────────────────────────────────────────────────────────
# The CLI signs submissions with ed25519 via `cryptography`. macOS python3 is often
# externally-managed (PEP 668), so a bare `pip install` fails with a wall of text about virtual
# environments. Try the two things that actually work, in order, then say what to do by hand.
PY=python3
command -v "$PY" >/dev/null || die "python3 not found (it ships with the Xcode Command Line Tools)"
if "$PY" -c "import cryptography" 2>/dev/null; then
    ok "python cryptography present"
else
    echo "… installing the signing library (cryptography)"
    if "$PY" -m pip install --quiet --user cryptography 2>/dev/null \
       || "$PY" -m pip install --quiet --break-system-packages cryptography 2>/dev/null; then
        "$PY" -c "import cryptography" 2>/dev/null \
            && ok "python cryptography installed" \
            || die "installed, but python3 still cannot import it — check which python3 is on PATH"
    else
        die "could not install \`cryptography\`. Do it by hand, then re-run:
       python3 -m pip install --user cryptography
   or, if that is refused as externally-managed:
       python3 -m venv ~/.hazync-venv && ~/.hazync-venv/bin/pip install cryptography
       # then run the CLI as ~/.hazync-venv/bin/python3 ./coordinator/hazync ..."
    fi
fi

[ -x "$CLI" ] || die "contributor CLI not found at $CLI"
ok "contributor CLI: $CLI"

# ── 4. the environment ────────────────────────────────────────────────────────────────────────────
# HAZYNC_HOST is the load-bearing one. The CLI's auto-discovery looks for the RELEASE asset names
# (hazync-host-x86_64-linux-gnu…) beside itself; a from-source Mac build is at
# prover/target/release/host and would not be found. Explicit always wins.
#
# HAZYNC_SEG_PO2 is left UNSET on purpose. The binary reports 20 for a non-CUDA build and the CLI
# reads that with `host seg-po2`, then walks down 19, 18 on a failure. Pinning it here would only
# override a correct answer.
cat > "$ENVFILE" <<EOF
# hazync — macOS contributor environment. Written by scripts/macos-join-party.sh.
#   source ~/.hazync-env
export COORD_URL="$COORD"
export HAZYNC_HOST="$HOST"
export WITNESS_DIR="\$HOME/witnesses"
# Keep this exported for any rebuild in $ROOT, or the build makes a non-canonical guest.
export HAZYNC_GUEST_ELF="$ROOT/dist/guest-canonical.elf"
# The CLI kills a prove after this many seconds (default 5400 = 90 min). A Mac is slower than the
# GPU boxes that default was chosen for, so a legitimate prove can reach it. Raised, not removed —
# a finite timeout is what turns "stuck forever, silently" into a reported failure.
export HAZYNC_PROVE_TIMEOUT=10800
EOF
ok "wrote $ENVFILE"
# shellcheck disable=SC1090
. "$ENVFILE"

# ── 5. identity ───────────────────────────────────────────────────────────────────────────────────
if [ -n "$HANDLE" ]; then
    "$CLI" id "$HANDLE" || die "could not set your handle"
else
    "$CLI" id || true
    warn "no name given. Set one:  ./scripts/macos-join-party.sh <yourname>"
fi
echo
warn "BACK UP ~/.hazync NOW. It holds your signing key. Lose it and the blocks you proved stay"
warn "under a name you can no longer sign for — this has already happened once on the public board."

# ── 6. pre-flight ─────────────────────────────────────────────────────────────────────────────────
# selftest is the real thing: it compares your guest id against the coordinator's, verifies a live
# board proof, and PROVES BLOCK 1 end to end. That last step is the one that catches a prover which
# passes every static check and then dies the moment it is asked to work.
echo
echo "… running selftest (it proves block 1 for real — expect a few minutes on an M-series Mac)"
echo
if "$CLI" selftest; then
    cat <<EOF

Ready. Start proving:

    source ~/.hazync-env
    caffeinate -is ./coordinator/hazync run     # claim a block, prove it, submit it

Then watch for your name at $COORD.html

USE caffeinate. This is not optional on a laptop. A sleeping Mac does not stop a prove, it
starves it: measured on this project, the same Metal prove took 613 s awake and 4190 s asleep.
With the CLI's prove timeout that turns a good block into a reported failure, and it looks like
a prover bug rather than a power setting.

Keep it going — one 'run' proves one block and exits:

    caffeinate -is ./coordinator/run-workers.sh 2

Two workers, not more. The GPU lock serialises GPU work per box, so extra workers only overlap
host-side work with GPU work. That overlap is worth something (an H100 run measured 25% GPU-idle
waiting on the host), but a third worker on one Metal GPU just queues.

Pick small blocks first. A Mac proves early blocks comfortably; big modern blocks with thousands
of inputs want far more RAM than 32 GB. 'run' with no argument takes the coordinator's suggestion,
which is the earliest unproven block.

Folding is the cheaper way to help, and this machine is good at it: a fold measured 157.8 s at
5.01 GiB. It needs no witness download and it is what turns proven blocks into one receipt.

    caffeinate -is ./coordinator/hazync fold
EOF
else
    die "selftest failed — fix what it reported before proving. Nothing was submitted."
fi
