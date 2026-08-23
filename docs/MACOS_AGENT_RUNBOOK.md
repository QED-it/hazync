# Mac agent runbook — execute and report

You are running on an Apple Silicon Mac against branch `macos-metal-hybrid`. Everything in this
branch was written on Linux by an agent that could not reach a Mac, so **nothing here has ever been
executed**. Your job is to run it, fix what breaks, and produce the evidence file that decides what
this PR is allowed to claim.

Treat a first failure as a bug in this branch before treating it as a bug in the Metal lane.

## What this PR is trying to establish

Two independent things, in this order of importance:

1. **A Mac can produce proofs the party accepts.** That means the canonical guest id `b62d2a60…`.
   This is not about speed and it is fatal if wrong. A native macOS build bakes `/Users/...` paths
   into the guest ELF and produces a different id.
2. **How much the Metal hybrid lane is actually worth on hazync's proving path.** Upstream measured
   1.64–1.75x, but on `ProverOpts::default()` (composite — no lift/join). hazync uses
   `ProverOpts::succinct()` everywhere, so our number is lower by Amdahl and **nobody knows by how
   much**. Measuring it is the main deliverable.

## Prerequisites

- **Full Xcode**, not just Command Line Tools. `xcrun --sdk macosx --find metal` must succeed.
  Without it `risc0-sys` panics and even a CPU build fails. This is pre-existing, not caused by this
  branch.
- **Docker Desktop**, running. Needed once, to build the canonical guest.
- Disk: the container build is large. Budget ~25 GB.
- A witness directory for `prove-range` (see `docs/PROVING.md`). Without it, steps 4–7 of the
  validator skip and the main deliverable is not produced — so sort this out first.

## Sequence

```bash
git checkout macos-metal-hybrid

# 1. Canonical guest. Slow the first time (toolchain + Core clone, under amd64 emulation), then cached.
./scripts/macos-canonical-guest.sh
export HAZYNC_GUEST_ELF="$PWD/dist/guest-canonical.elf"

# 2. Metal lane. Verifies crate checksums and re-derives both "the rebase is inert" facts.
./scripts/vendor-metal-rv32im.sh

# 3. Build.
cd prover && cargo build --release && cd ..

# 4. Fast gate before committing to a long run.
./prover/macos-validate.sh --quick

# 5. The real run. Needs HAZYNC_WITNESS_DIR.
export HAZYNC_WITNESS_DIR=/path/to/witnesses
./prover/macos-validate.sh
```

Keep `HAZYNC_GUEST_ELF` exported for **every** `cargo build` in this checkout. Unset, the build
silently compiles a native guest with the wrong id.

## What to report

The validator writes `prover/evidence/macos_<chip>_<UTC>.txt`. Report that file, plus:

1. **`f`, the rv32im share** (validator step 4). This is the single most important number. It is the
   Amdahl ceiling on everything this PR can deliver, and it has never been measured.
2. **The A/B speedup** (step 5) — CPU lane vs Metal lane on `prove-range` with succinct opts. **This
   is the number that goes in the PR description.** Not upstream's 1.72x.
3. **Peak RSS on both lanes.** Unified memory means the GPU working set comes out of system RAM, so
   this determines the minimum-spec row in `CONTRIBUTING.md`. Use `/usr/bin/time -l` for peak RSS if
   the validator's numbers are not enough.
4. **Fold time** (step 7). Pure recursion-circuit work, un-accelerated. If this dominates, Phase 2 of
   `docs/MACOS.md` (recursion on Metal) is mandatory rather than optional, and that changes the plan.
5. **Which chip.** All published risc0-metal-hybrid numbers are one M4 Max. risc0 #937 is
   M1-specific and #3721 is M3-specific, so the generation matters.

## Things most likely to be wrong

Written blind, so these are guesses at where it breaks:

- **The lane-detection grep in step 3.** I do not know the exact wording the patched crate prints on
  stderr. If step 3 reports `SKIP  could not confirm the lane`, read `/tmp/hz-lane.log`, find the
  real banner, and fix the pattern. **Do not skip this** — if the lane silently fell back, step 5
  compares the CPU lane against itself and reports ~1.00x, which would look like a null result rather
  than a broken test.
- **`host guest-elf` extraction.** The `docker create` / `docker cp` dance in
  `scripts/macos-canonical-guest.sh` is unverified. If the container's entrypoint fights the command
  override, just `docker run` it writing to a bind-mounted directory instead.
- **`PLATFORM=linux/amd64`.** Emulated and slow. If the container fails or takes absurdly long, try
  `PLATFORM=linux/arm64 ./scripts/macos-canonical-guest.sh` — the script asserts the resulting
  `METHOD_ID` either way, so this is safe to try. If arm64 reproduces `b62d2a60…`, that is a genuinely
  useful finding: report it, because it makes the Mac path much cheaper.
- **`HAZYNC_PROVE_COMPOSITE=1`.** New code path. If a composite `prove-range` fails outright, step 4
  cannot measure `f` — say so rather than working around it, because `f` is the deliverable.
- **`prover/Cargo.lock` shows modified.** Expected: cargo records the patched source. Do not commit
  it. `git checkout prover/Cargo.lock` or `./scripts/vendor-metal-rv32im.sh --revert`.
- **Segment-boundary panics.** The known risc0 4.0.5 preflight bug, not Metal-specific. Retry with a
  lower `HAZYNC_SEG_PO2`.

## Things to check that the validator does not

- **`host adversarial` under the Metal lane specifically.** The validator runs it in execute mode
  (no proving), which does not exercise the GPU at all. Worth one adversarial run that actually
  proves, if time allows.
- **`prove-snark`.** Expected to work unmodified (arkworks, no CUDA, no sppark). ~825 s and ~9.7 GB
  on x86. Confirm it runs on aarch64 and record peak RSS — it likely sets the real RAM floor.
- **The x86_64 verifier cross-check.** Set `HAZYNC_X86_VERIFIER` to the released
  `hazync-verify-x86_64-linux-gnu` (via Docker or Rosetta). This is the acceptance test that matters
  most: a Metal-produced proof that only the local binary accepts has proved nothing about
  interoperability. The validator skips it if unset.

## If it all works

Then the PR needs, before it is mergeable:

- The evidence file committed under `prover/evidence/`.
- The real speedup substituted into `docs/MACOS.md` (which currently carries upstream's numbers with
  a "not yet measured" banner) and into `docs/ACCELERATION.md`'s shipped table.
- The `CONTRIBUTING.md` minimum-spec RAM figure filled in from the measured peak RSS.
- A decision on whether recursion-on-Metal (Phase 2) is required, based on `f` and the fold time.

## If the id check fails

Stop. Do not benchmark a host whose `METHOD_ID` is not `b62d2a60…` — the numbers would be real but
the proofs unusable, and it is an easy thing to forget between one session and the next.
