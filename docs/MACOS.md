# Proving on a Mac (Apple Silicon)

This is the operator's guide for proving on an Apple Silicon Mac, and the honest account of what it
buys and what it does not.

**Short version.** Two things stand between a Mac and a usable proof, and they are unrelated to each
other. One is the **guest image id** — a native build produces a non-canonical one, and its proofs
are worthless to the party. The other is **speed** — stock risc0 3.0.5 proves entirely on the CPU on
every Mac. This page fixes the first and improves the second.

> **Status: measured** (2026-08-24, Apple M4 base, 10 cores, 32 GB —
> `prover/evidence/macos_Apple-M4_20260824T102523Z.txt`). On hazync's succinct `prove-range` path
> the Metal hybrid lane is worth **1.42x end-to-end** (CPU lane 1075.3 s → Metal lane 756.6 s),
> against a measured rv32im share *f* = **0.759** whose Amdahl ceiling at upstream's 1.72x is
> 1.47x — the measurement and the model agree. Upstream's
> [risc0-metal-hybrid](https://github.com/AnubisQuantumCipher/risc0-metal-hybrid) 1.64–1.75x was
> measured on **composite** proofs (no lift/join) on an M4 Max; do not quote it for hazync (see
> [What this is worth here](#what-this-is-worth-here)). Numbers from other chips: run
> `prover/macos-validate.sh` and quote its output.

---

## Quick start

```bash
# 0. Full Xcode is required — Command Line Tools are not enough (see "Why full Xcode" below) —
#    AND, on Xcode 26+, the Metal Toolchain is a separate download: `xcrun --find metal` succeeds
#    while compilation still fails with "missing Metal Toolchain" until this has run once:
xcodebuild -downloadComponent MetalToolchain
echo 'kernel void k(){}' | xcrun --sdk macosx metal -x metal -c -o /dev/null -   # must exit 0

# 1. The canonical guest, built in the reproducible container (Docker Desktop).
./scripts/macos-canonical-guest.sh
export HAZYNC_GUEST_ELF="$PWD/dist/guest-canonical.elf"

# 2. The Metal hybrid proving lane.
./scripts/vendor-metal-rv32im.sh

# 3. Build, and check the id is canonical before anything else.
cd prover && cargo build --release
./target/release/host method-id        # must be b62d2a60…

# 4. Validate and measure.
./prover/macos-validate.sh
```

Keep `HAZYNC_GUEST_ELF` exported for **every** subsequent `cargo build` in this checkout. Unset, the
build silently reverts to compiling a guest natively — and that guest is not the canonical one.

Two more traps, both observed on a real setup: build **from inside `prover/`** — the Metal-lane
`[patch]` lives in `prover/.cargo/config.toml` and cargo reads config from the current directory,
so a root-level `cargo build --manifest-path prover/Cargo.toml` silently misses it. And if Homebrew
rust is installed, it shadows rustup in PATH and ignores `rust-toolchain.toml`; prefix
`PATH="$HOME/.cargo/bin:$PATH"` if `cargo --version` says `(Homebrew)`.

---

## Prove blocks on the live board

Building a prover and joining the party are different things.
[`CONTRIBUTING.md`](../CONTRIBUTING.md) Steps 1–3 assume a prebuilt Linux binary, which does not
exist for macOS. Once the quick start above passes:

```bash
./scripts/macos-join-party.sh yourname
source ~/.hazync-env
./coordinator/hazync run          # claim a block, prove it, sign it, submit it
```

`macos-join-party.sh` covers the rest of Steps 1–3: it re-checks that your `METHOD_ID` is canonical
(a mismatch means **every** submission is rejected, so it refuses to continue), reports which lane
you are on, installs the `cryptography` signing library the portable way, writes `~/.hazync-env`,
sets your identity, and runs `hazync selftest`.

**The contributor CLI needs no Mac-specific changes.** `coordinator/hazync` is portable Python and
`coordinator/run-workers.sh` is portable bash; its GPU lock uses `fcntl.flock`, which works here and
is the right behaviour for a single Metal GPU. The only thing that does not transfer is host
discovery — the CLI looks for the release asset names (`hazync-host-x86_64-linux-gnu…`), so a
from-source Mac build at `prover/target/release/host` must be named explicitly. `~/.hazync-env` sets
`HAZYNC_HOST` for you.

`selftest` is a real pre-flight, not a static check: it compares your guest id against the
coordinator's, verifies a live board proof, and **proves block 1 end to end**. Expect a few minutes.

### Back up `~/.hazync` immediately

It holds your ed25519 signing key. Lose it and the blocks you proved stay under a name you can no
longer sign for. This has already happened once on the public board — 29,669 blocks sit under a
dead identity. If you rebuild the machine, `hazync rotate /path/to/old/key.hex` merges the totals.

### Keeping it going

`run` proves one block and exits. To keep working:

```bash
source ~/.hazync-env
caffeinate -is ./coordinator/run-workers.sh 2
```

**`caffeinate` is not optional on a laptop.** A sleeping Mac does not pause a prove, it starves it.
Measured on this project: the same Metal prove took **613 s awake and 4190 s asleep** — a 6.8x
stretch. The CLI kills a prove at `HAZYNC_PROVE_TIMEOUT` (5400 s by default), so idle sleep turns a
perfectly good block into a reported failure that reads like a prover bug. `~/.hazync-env` raises
that ceiling to 10800 s because a Mac is genuinely slower than the GPU boxes the default was chosen
for — but raising a timeout is not a substitute for staying awake. `pmset -g log` shows sleep events
if you need to confirm a suspicious run.

**Two workers, not more.** The GPU lock serialises GPU work per box, so extra workers only overlap
*host-side* work with GPU work. That overlap is worth something — the H100 run in
[`docs/ACCELERATION.md`](ACCELERATION.md) measured 25% GPU-idle waiting on the host — but a third
worker on one Metal GPU just queues.

### Which blocks to take

`run` with no argument takes the coordinator's suggestion, which is the earliest unproven block.
That is the right default and it is where a Mac is most useful: early blocks are small.

Be realistic about the ceiling. The measurements above are block 170, a 2.3M-cycle toy block, at
5.85 GiB peak. Big modern blocks carry thousands of inputs, and `CONTRIBUTING.md` puts them at
64 GB+ with a serious GPU. A 32 GB Mac will not prove those. Nothing breaks if you try — the CLI
walks `HAZYNC_SEG_PO2` down on failure — but you will spend hours to fail.

### Folding is the better use of a Mac

```bash
source ~/.hazync-env
caffeinate -is ./coordinator/hazync fold
```

A fold measured **157.8 s at 5.01 GiB** on the M4 — cheap, bounded, and independent of how big the
underlying blocks were, because it consumes receipts rather than witnesses. It needs no witness
download. Folding is what turns a pile of proven blocks into the single genesis-anchored receipt the
board serves, and it is usually the scarcer contribution.

The irony is worth naming: folding is pure recursion-circuit work, which is exactly the part
`patches/0003` does **not** accelerate. So a Mac is relatively good at the job the Metal lane does
nothing for. That is an argument for Phase 2, not against folding.

Leave `HAZYNC_FOLD_CONCURRENCY` at its default of 1. The "two workers" advice above is about
overlapping host work with GPU work; fold concurrency is different — it stacks GPU *peaks*, and on
unified memory those peaks come out of the same RAM the rest of the system is using. On a 46 GB L40S,
K=4 OOM'd at 40 GB. A 32 GB Mac has less headroom than that, not more.

---

## Problem 1: the guest image id

A proof only verifies against the guest it was made with. The image id absorbs **absolute build
paths** — `$HOME/.cargo` and `$HAZYNC_BASE` end up inside the ELF — which is the entire reason
[`reproduce/Dockerfile`](../reproduce/Dockerfile) fixes `HOME=/root` and `WORK=/root/hazync-build`.
[`docs/PROVING.md`](PROVING.md) puts it plainly: *"two people who build the host from source can get
different `METHOD_ID`s"*.

On a Mac those paths are `/Users/<you>/…`, so a native build produces a **different** id. Nothing is
broken — it is a valid guest — but it is a guest nobody else is verifying against, and every proof
made with it is unusable by the party.

The fix separates the two builds, which is sound because they are genuinely independent: the guest
is a `riscv32im` ELF, and the Metal lane is a *host-side proving backend* that has no bearing on what
gets proved.

- `scripts/macos-canonical-guest.sh` builds the guest in the reproducible container (Linux, under
  Docker Desktop), asserts the container reproduced `b62d2a60…`, and extracts the ELF via a new
  `host guest-elf` command.
- `HAZYNC_GUEST_ELF=<path>` makes `prover/methods/build.rs` embed those exact bytes instead of
  building a guest. It recomputes the id **from the ELF** rather than accepting one alongside it, so
  the bytes and the id cannot disagree, and it prints a `cargo:warning` every build so nobody
  forgets the guest came from elsewhere.

`host guest-elf` dumps `METHOD_ELF` — the bytes the container's own binary was verified to carry —
rather than copying a file out of `target/`. There is no path by which the extracted ELF and the
`method-id` output describe different guests.

Unset, `HAZYNC_GUEST_ELF` changes nothing: Linux CPU builds, CUDA builds and the reproducible
container itself all behave exactly as before.

### Cost

The container build is slow the first time (RISC0 toolchain + Bitcoin Core clone), then cached. It
runs `--platform linux/amd64` by default — emulated on Apple Silicon, so slower again. This is a
one-time cost per guest re-baseline, not per proof.

The guest is a cross-compiled `riscv32im` ELF, so in principle the build host's architecture should
not matter and `PLATFORM=linux/arm64` should be bit-identical. "In principle" is not good enough for
the one value every published proof is checked against, so the default is the architecture the
canonical id was established on. The script asserts the id either way — if arm64 turns out to match,
you will find out by trying it.

---

## Problem 2: proving on the GPU

### What stock risc0 3.0.5 does on a Mac

Nothing GPU-shaped. `risc0-zkp` 3.0.5 ships a **complete and working** Metal HAL — `hal/metal.rs`,
1032 lines, 19 kernels covering NTT, Poseidon2, SHA, FRI, `zk_shift`, `mix_poly_coeffs` — compiled
unconditionally on `macos+aarch64` with no feature gate. But no circuit is wired to it:
`risc0-circuit-rv32im`'s `segment_prover()` has its Metal branch **commented out**, and the crate has
no `prove/hal/metal.rs` at all. The `metal` cargo feature is documented as *"Deprecated — Metal GPU
acceleration for the prover is now enabled by default on Apple Silicon"*, which is true of upstream
`main` and not of 3.0.5.

Upstream turned Metal off years ago because of `eval_check`, not the core HAL: risc0
[#1310](https://github.com/risc0/risc0/issues/1310) measured Metal `eval_check` at **307 s against
~20 s on CPU** on an M2 Ultra; [#937](https://github.com/risc0/risc0/issues/937) is register
exhaustion on M1 Max. They re-enabled it in `da5eab7` (#3688, 2026-01-29) — but that is in
v5.0.0-rc.1, and taking it would rebuild the guest and reset the board.

### What we do instead

Vendor [risc0-metal-hybrid](https://github.com/AnubisQuantumCipher/risc0-metal-hybrid) v0.3.0
(Apache-2.0), rebased onto our pinned versions as
[`patches/0003`](../patches/0003-risc0-circuit-rv32im-4.0.5-metal-hybrid.patch).

It puts the generic STARK operations on the GPU through risc0's own Metal HAL, and keeps the
circuit-specific kernels (witgen / accumulate / `eval_check`) on the CPU. Given #1310, keeping
`eval_check` on the CPU is the *point*, not a compromise.

This is nearly free because Apple Silicon is unified memory: risc0-zkp allocates its Metal buffers
`StorageModeShared` and `view`/`as_slice` are raw casts of `buffer.contents()`, so a Metal buffer
already *is* a CPU-addressable pointer. The hand-off is a pointer, not a copy.

The lane selects itself at runtime behind a GPU capability probe — no feature flag. A host without a
Tier-2 Metal GPU falls back to CPU with a warning instead of panicking. `R0_DISABLE_METAL=1` forces
CPU.

### Why the rebase is safe

Upstream pins `risc0-circuit-rv32im =4.0.4` / `risc0-zkp 3.0.4`. We pin 4.0.5 / 3.0.5. Both deltas
are inert, and `scripts/vendor-metal-rv32im.sh` **re-derives both on every run** and refuses to
vendor if either stops holding:

| | delta | verdict |
|---|---|---|
| `risc0-circuit-rv32im` | 4.0.4 → 4.0.5 | `src/prove/` **byte-identical**; only `src/execute/{bigint,r0vm,rv32im}.rs` changed. The patch touches nothing outside `src/prove/` and `Cargo.toml`, so all four source hunks applied unmodified. |
| `risc0-zkp` | 3.0.4 → 3.0.5 | `src/hal/` **byte-identical**; only `core/digest.rs` and `core/hash/sha/mod.rs` changed. The hybrid's whole dependency surface is untouched. |

The one invariant that is **not** machine-checkable is upstream's own caveat: per-op synchronous
dispatch is *"a property of the pinned risc0-zkp, not its API contract"*. If a future risc0-zkp moves
to async command buffers, the CPU could read a buffer the GPU is still writing — silently. It is
byte-identical in 3.0.5. Any bump must re-check it against risc0-metal-hybrid's `REAUDIT.md`.

### Why full Xcode

`risc0-sys` 1.5.0's `build.rs` calls `build_metal_kernels()` **unconditionally on macOS**, and
`risc0-build-kernel` panics with `Could not build metal kernels` if `xcrun metal` / `xcrun metallib`
are missing. Command Line Tools do not ship them.

This is not new and not caused by this PR: it means a Mac could never build even the **CPU** host
without full Xcode. Upstream fixed it in `e459039` (#3776) with a graceful skip; that is not in
3.0.5. Backporting it is tracked as follow-up work — it would let Mac users build the CPU host with
Command Line Tools alone.

---

## What this is worth here

**Do not quote 1.72x.** risc0-metal-hybrid measured 1.638–1.748x across seven workloads on one M4
Max — but with `ProverOpts::default()`, which is **composite: no lift, no join, no recursion at
all**.

hazync uses `ProverOpts::succinct()` **everywhere** — `prove-range`, `fold-range`, `prove-ibd`,
`prove-chunk`, `agg-chunks`, `prove-chain`. Every one of those adds a lift per segment and a join per
merge on the **recursion circuit, which this patch does not touch**. Upstream is explicit about it:

> **Do NOT use this if** … You need **recursion / lift / join** acceleration. The patch touches the
> rv32im circuit only; those paths are not patched, accelerated, or measured.

So Amdahl applies. If the rv32im segment work is fraction *f* of a succinct proof:

| *f* | realized at 1.72x on that share |
|---|---|
| 0.9 | 1.60x |
| 0.8 | 1.50x |
| **0.759 (measured)** | **1.47x ceiling — 1.42x realized** |
| 0.7 | 1.41x |
| 0.6 | 1.34x |
| 0.5 | 1.27x |

*f* is now **measured**: `prover/macos-validate.sh` step 4 proves the same range with composite and
succinct opts and takes the difference (`HAZYNC_PROVE_COMPOSITE=1`; risc0 3.0.5 has no tracing spans
on lift/join to read it off instead). On an Apple M4 (base, 10 cores, 32 GB), block-170 range:
composite 574.0 s vs succinct 755.8 s → ***f* = 0.759**, recursion share 0.241. The realized A/B on
the full succinct path is **1.42x** (CPU lane 1075.3 s, Metal lane 756.6 s), just under the 1.47x
ceiling — i.e. the Metal lane delivers essentially all of what Amdahl leaves it. The implied
segment-only speedup is ~1.56x, at the low end of upstream's 1.64–1.75x M4 Max range, consistent
with upstream's own warning that the gain *"falls toward 1x as a guest gets more circuit-heavy"* —
hazync's guest is far more circuit-heavy than any of their seven workloads.

One genuine upside, confirmed here: peak RSS is consistently **lower** on the Metal lane
(measured: 5.85 GiB vs 9.24 GiB on the same succinct `prove-range`; upstream saw 8.2 GB vs 13.6 GB
on `hash`). Unified-memory buffers displace CPU allocations rather than adding to them. That
matters, because on a Mac the GPU working set comes out of system RAM — there is no separate 42 GB
of VRAM like the H100 run had.

One operational trap for anyone re-measuring: an unattended Mac idle-sleeps in ~15-minute cycles
and wall-clock timings then measure the nap schedule (observed: the same Metal prove 613 s awake,
4190 s overnight). `macos-validate.sh` now re-execs itself under `caffeinate -ims`; do the same for
any manual timing run.

### Where the real win would be

Folds. `prover/evidence/extend_spine_1_3.txt` puts a CPU fold at 100–190 s against ~2 s on an L40S,
and the M4 measurement lands in the same band: **157.8 s** for `fold-range [170..171]` (peak RSS
5.01 GiB), pure recursion-circuit work the hybrid lane does not touch.

**Is Phase 2 (recursion on Metal) required?** Measured verdict: **worthwhile, not mandatory.** The
fold does not dominate — 157.8 s per merge against 756.6 s per block prove — and the in-prove
recursion share is 0.241, so the un-accelerated recursion work is roughly a third of a Mac
prover's total wall-clock, not most of it. Phase 2 is the single biggest remaining lever on this
platform (it bounds any further gain: perfect recursion acceleration would take the 1.42x toward
~1.9x end-to-end including folds), but the lane as shipped is already a usable improvement without
it. risc0 3.0.5 already ships
`risc0-circuit-recursion/src/prove/hal/metal.rs` (208 lines) and two working `.metal` kernels; the
only hole is `eval_check.metal`, a **43-line stub with an empty `poly_fp` body** (1,358 bytes, against
412,418 upstream). Applying the same hybrid trick there — CPU `poly_fp` over the shared buffer — is
the obvious next step, and it is work risc0-metal-hybrid explicitly does not do. See the plan doc for
the staging.

Do **not** copy upstream `main`'s `eval_check.metal` into a 3.0.5 tree. It is generated against a
different circuit revision; it would either fail to verify or silently change the constraint system.

---

## Fidelity: this costs nothing

In [`docs/ACCELERATION.md`](ACCELERATION.md)'s terms, **Core code no longer proven: None.**

`patches/0003` touches only `src/prove/` in a host-side crate. It cannot change the guest, cannot
change `METHOD_ID`, and cannot change what is proven — only how the proof is computed. The guest
image id is independent of the host proving backend, exactly as it is for the CPU and CUDA binaries.

The soundness bound is the stock verifier: a Metal-lane receipt is checked by unmodified upstream
code, and `macos-validate.sh` step 6 additionally verifies it under the **released x86_64 verifier**.
The realistic exposure is **availability**, not soundness — a race would make the prover fail, and
the verifier reject, rather than admit a bad proof. `R0_DISABLE_METAL=1` is the fallback.

---

## Groth16 / SNARK wrap

No work needed. `risc0-groth16` without `cuda` uses arkworks (pure Rust), and
`risc0-groth16-sys/build.rs` is a no-op unless `CARGO_FEATURE_CUDA` is set — so `prove-snark` builds
and runs natively. The x86 CPU reference is 825 s / 9.7 GB peak RSS
([`prover/evidence/groth16_snark_wrap.txt`](../prover/evidence/groth16_snark_wrap.txt)).

The Mac path never links `sppark`, so it structurally cannot hit hazync issue #20 (Groth16 illegal
memory access on CUDA builds).

---

## Troubleshooting

| Symptom | Cause |
|---|---|
| `Could not build metal kernels` | Full Xcode not installed. See [Why full Xcode](#why-full-xcode). |
| `method-id` prints something other than `b62d2a60…` | `HAZYNC_GUEST_ELF` not exported for this build. Re-export and rebuild. |
| `prover/Cargo.lock` shows as modified | Expected — cargo records the patched source. Do not commit it: `git checkout prover/Cargo.lock`, or `./scripts/vendor-metal-rv32im.sh --revert`. |
| Proving is no faster than CPU | The lane probably fell back. `macos-validate.sh` step 3 says which lane ran; also check `R0_DISABLE_METAL`. |
| Prove panics near a segment boundary | The known risc0 4.0.5 preflight bug, not Metal-specific. Retry with a lower `HAZYNC_SEG_PO2` — see [`docs/PROVING.md`](PROVING.md). |
| Swapping / out of memory | Unified memory: the GPU shares system RAM. Lower `HAZYNC_SEG_PO2` (default 20 here, not CUDA's 21) and use more, smaller chunks. |

---

## Credit

The rv32im hybrid lane is
[AnubisQuantumCipher/risc0-metal-hybrid](https://github.com/AnubisQuantumCipher/risc0-metal-hybrid)
v0.3.0 (Apache-2.0), with
[r0-metal-doctor](https://github.com/AnubisQuantumCipher/r0-metal-doctor) as the companion
diagnostic. Their `ADOPTER_RISK.md`, `WORKLOAD_MATRIX.md` and `REAUDIT.md` are unusually candid about
scope and are worth reading before adopting rather than after. They note that **no third-party
reproduction exists yet** — running `macos-validate.sh` on a non-M4-Max chip would be one, and is
worth reporting back to them.
