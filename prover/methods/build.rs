// Build the guest and embed its ELF + image id.
//
// The `rerun-if-changed` lines below are not boilerplate — they are the difference between a stale
// METHOD_ID and a correct one.
//
// Cargo's DEFAULT for a build script is "re-run if anything in this package changed", and that default
// is silently DISABLED the moment a build script emits any `rerun-if-changed` of its own. So this list
// has to be complete: `guest` and `build.rs` are here to restore what the default covered, not as
// decoration. Deleting either re-introduces the bug in the other direction.
//
// What the default never covered is the reason this exists. Since #88 the guest `#[path]`-includes
// source from OUTSIDE this package (`coinbase-smt/src/roots.rs`, `bip30.rs`). Cargo does not watch
// those, so editing the SMT would leave the previously-built guest ELF in place and the build would
// report success while the id silently described the OLD source. A wrong id that looks like a clean
// build is worse than a build failure.
//
// The includes are PARSED from the guest rather than listed here, because a hand-maintained copy of
// that list is exactly what goes stale — and it would go stale in the direction that fails silently.
// `scripts/check-guest-inputs.sh` independently asserts that every `#[path]` include is covered here.

use std::path::{Path, PathBuf};

/// Every file the guest pulls in via `#[path]`, resolved the way rustc resolves them: relative to the
/// directory of the file carrying the attribute.
fn path_includes(main_rs: &Path) -> Vec<PathBuf> {
    let src = match std::fs::read_to_string(main_rs) {
        Ok(s) => s,
        // Not this build script's job to diagnose a missing guest — the guest build will say so, far
        // more clearly than a panic in here would.
        Err(_) => return Vec::new(),
    };
    let base = main_rs.parent().unwrap_or(Path::new("."));
    let mut out = Vec::new();
    for line in src.lines() {
        let line = line.trim();
        // `#[path = "…"]`. Deliberately not a general Rust parser: this is the only form the guest
        // uses, and check-guest-inputs.sh fails the build if that stops being true.
        let Some(rest) = line.strip_prefix("#[path") else { continue };
        let Some(open) = rest.find('"') else { continue };
        let Some(len) = rest[open + 1..].find('"') else { continue };
        let rel = &rest[open + 1..open + 1 + len];
        out.push(base.join(rel));
    }
    out
}

/// Embed a guest ELF that was built somewhere else, instead of building one here.
///
/// This exists for exactly one reason: **a Mac cannot build the canonical guest.** The image id
/// absorbs absolute build paths ($HOME/.cargo, $HAZYNC_BASE) — that is why `reproduce/Dockerfile`
/// fixes every one of them at HOME=/root — so a native macOS build produces a different, perfectly
/// valid, and completely useless id: useless because a proof only verifies against the guest it was
/// made with, and the party is verifying against `b62d2a60`.
///
/// So on macOS the guest is built in the reproducible container (which is Linux, and which the Mac
/// runs under Docker) and the *native* host embeds those exact bytes.
/// `scripts/macos-canonical-guest.sh` does the extraction; this reads the result.
///
/// The id is recomputed here from the ELF rather than passed in alongside it. Passing it in would
/// make "the id" and "the bytes" two independent inputs that could disagree, and the failure mode of
/// that disagreement is a host that prints the right id and proves the wrong guest.
///
/// Emits the same three constants `risc0_build::embed_methods()` does, so `methods/src/lib.rs` and
/// every consumer are unchanged.
fn embed_prebuilt_guest(elf_path: &str) {
    let elf = Path::new(elf_path);
    let elf = if elf.is_absolute() {
        elf.to_path_buf()
    } else {
        // Relative to the invoking directory, not to methods/ — a build script's cwd is its own
        // package dir, which is never what someone typing a relative path means.
        std::env::current_dir().unwrap().join(elf)
    };

    println!("cargo:rerun-if-changed={}", elf.display());

    let bytes = std::fs::read(&elf)
        .unwrap_or_else(|e| panic!("HAZYNC_GUEST_ELF={}: {e}", elf.display()));
    let image_id = risc0_binfmt::compute_image_id(&bytes)
        .unwrap_or_else(|e| panic!("HAZYNC_GUEST_ELF={} is not a valid guest ELF: {e}", elf.display()));

    let out_dir = std::env::var("OUT_DIR").unwrap();
    let generated = format!(
        "pub const METHOD_ELF: &[u8] = include_bytes!({:?});\n\
         pub const METHOD_PATH: &str = {:?};\n\
         pub const METHOD_ID: [u32; 8] = {:?};\n",
        elf,
        elf.to_string_lossy(),
        image_id.as_words(),
    );
    std::fs::write(Path::new(&out_dir).join("methods.rs"), generated).unwrap();

    // Loud, because silently embedding someone else's guest is the one outcome nobody wants to
    // discover later. cargo shows warnings from build scripts by default.
    println!(
        "cargo:warning=methods: embedding PREBUILT guest from {} (image id {}) — the guest was NOT built here",
        elf.display(),
        image_id
    );
}

fn main() {
    // Restores the default this script's own emissions would otherwise switch off.
    println!("cargo:rerun-if-changed=guest");
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=HAZYNC_GUEST_ELF");

    let main_rs = Path::new("guest/src/main.rs");
    for inc in path_includes(main_rs) {
        // Emitted even if the file is missing: a deleted include must trigger a re-run, and a path
        // that never resolves is a guest build failure, which is the outcome we want anyway.
        println!("cargo:rerun-if-changed={}", inc.display());
    }

    // Opt-in only. Unset — which is every Linux CPU build, every CUDA build, and the reproducible
    // container itself — behaves exactly as before.
    match std::env::var("HAZYNC_GUEST_ELF") {
        Ok(p) if !p.is_empty() => embed_prebuilt_guest(&p),
        _ => {
            risc0_build::embed_methods();
        }
    }
}
