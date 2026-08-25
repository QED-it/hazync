#!/usr/bin/env bash
# Extract the CANONICAL guest ELF (METHOD_ID b62d2a60…) for a native macOS host build.
#
#   ./scripts/macos-canonical-guest.sh              # -> dist/guest-canonical.elf
#   OUT=/tmp/g.elf ./scripts/macos-canonical-guest.sh
#
# THE PROBLEM THIS SOLVES. A proof only verifies against the guest it was made with. The guest image
# id absorbs absolute build paths — $HOME/.cargo and $HAZYNC_BASE end up in the ELF — which is the
# entire reason reproduce/Dockerfile pins HOME=/root and WORK=/root/hazync-build. On a Mac those
# paths are /Users/<you>/…, so a native build produces a DIFFERENT id. It is not a wrong build; it
# is a guest nobody else is verifying against, and every proof made with it is worthless to the
# party. docs/PROVING.md §"The guest image id" is blunt about this: "two people who build the host
# from source can get different METHOD_IDs".
#
# So: build the guest where the paths are canonical (the container, which is Linux and which Docker
# Desktop runs fine on Apple Silicon), and let the *native* aarch64 host embed those exact bytes via
# HAZYNC_GUEST_ELF. The Metal lane is a host-side proving backend and has no bearing on the guest —
# which is precisely why this split is sound.
#
# COST. The container build is slow the first time (the RISC0 toolchain + Bitcoin Core clone), then
# cached. Under emulation on Apple Silicon it is slower still. It is a one-time cost per guest
# re-baseline, not per proof.
#
# WHY --platform linux/amd64. The guest is a riscv32im ELF produced by a cross-compiler, so in
# principle the build host's architecture should not matter. "In principle" is not good enough for
# the one value every published proof is checked against, and amd64 is the architecture the
# canonical id was established on. The script asserts the resulting id anyway, so if an arm64
# container turns out to be bit-identical you will find out by trying it — set PLATFORM=linux/arm64.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${OUT:-$ROOT/dist/guest-canonical.elf}"
IMAGE="${IMAGE:-hazync-repro}"
PLATFORM="${PLATFORM:-linux/amd64}"

die() { echo "error: $*" >&2; exit 1; }

command -v docker >/dev/null || die "docker not found. Docker Desktop is required to build the canonical guest on macOS."
docker info >/dev/null 2>&1 || die "docker daemon not responding — is Docker Desktop running?"

CANON=$(grep -vE '^[[:space:]]*#' "$ROOT/reproduce/METHOD_ID" | grep -oE '[0-9a-f]{64}' | head -1)
[ -n "$CANON" ] || die "could not read the canonical id from reproduce/METHOD_ID"
echo "canonical METHOD_ID (reproduce/METHOD_ID): $CANON"

# GITHUB_TOKEN is optional; it only avoids rzup's anonymous GitHub rate limit. Passed the same way
# the reproducible-image-id CI job passes it. Never lands in a layer.
secret_args=()
if [ -n "${GITHUB_TOKEN:-}" ]; then
    secret_args=(--secret id=gh_token,env=GITHUB_TOKEN)
elif command -v gh >/dev/null && gh auth token >/dev/null 2>&1; then
    GITHUB_TOKEN="$(gh auth token)"; export GITHUB_TOKEN
    secret_args=(--secret id=gh_token,env=GITHUB_TOKEN)
fi

echo "building $IMAGE for $PLATFORM (first run is slow; later runs hit the layer cache)"
# Build from `git archive HEAD` — the COMMITTED tree — never from the working directory. docker's
# COPY ignores .gitignore, so a directory context sweeps in machine-local files; concretely,
# ./scripts/vendor-metal-rv32im.sh leaves prover/.cargo/config.toml + prover/vendor/ behind, cargo
# config applies to every workspace UNDER prover/ including the guest's, and the guest lock contains
# risc0-circuit-rv32im — so the Metal patch silently redirected a guest dependency inside the
# container and the "canonical" build produced a WRONG id (observed: 16d3785a… instead of the real
# one). The tar context has exactly the tracked files, which is also the only tree an id claim can
# honestly be about.
git -C "$ROOT" diff --quiet || echo "note: working tree is dirty; the container builds committed HEAD, not your edits"
git -C "$ROOT" archive --format=tar HEAD | \
    docker build --platform "$PLATFORM" "${secret_args[@]}" -t "$IMAGE" -f reproduce/Dockerfile -

# The container's own host binary prints the id it embeds. Assert BEFORE extracting: an id mismatch
# here means the container did not reproduce the canonical guest, and extracting its ELF would just
# move the problem downstream into a Mac binary that looks healthy.
BUILT=$(docker run --rm --platform "$PLATFORM" "$IMAGE" | grep -oE 'METHOD_ID [0-9a-f]{64}' | awk '{print $2}')
echo "container built METHOD_ID:            $BUILT"
[ "$BUILT" = "$CANON" ] || die "container produced $BUILT, canonical is $CANON.
       Do NOT use this ELF. Either the checkout is not at the re-baselined guest, or the
       reproducible build has drifted. reproduce/METHOD_ID records the history."

mkdir -p "$(dirname "$OUT")"
cid=$(docker create --platform "$PLATFORM" "$IMAGE" /hazync-zkvm/prover/target/release/host guest-elf /tmp/guest.elf)
trap 'docker rm -f "$cid" >/dev/null 2>&1 || true' EXIT
docker start -a "$cid" >/dev/null
docker cp "$cid:/tmp/guest.elf" "$OUT"

echo
echo "wrote $OUT ($(wc -c < "$OUT" | tr -d ' ') bytes)"
cat <<EOF

Build the native macOS host against it:

    export HAZYNC_GUEST_ELF="$OUT"
    cd prover && cargo build --release
    ./target/release/host method-id      # must print $CANON

Keep HAZYNC_GUEST_ELF exported for every subsequent cargo build in this checkout — unset, the build
silently reverts to compiling a guest natively, and that guest will NOT be the canonical one.
prover/macos-validate.sh re-checks the id before it proves anything.
EOF
