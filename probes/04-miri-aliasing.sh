#!/usr/bin/env bash
set -Eeuo pipefail
command -v cargo >/dev/null 2>&1 || { echo "SKIP: cargo not found"; exit 0; }
cargo +nightly miri --version >/dev/null 2>&1 || { echo "SKIP: cargo +nightly miri not installed"; exit 0; }
cargo +nightly miri --version
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/Cargo.toml" <<'EOF'
[package]
name = "miri_probe"
version = "0.1.0"
edition = "2021"
EOF
mkdir -p "$d/src"
cat > "$d/src/main.rs" <<'EOF'
fn main() {
    let mut x = 10u32;
    let p1 = &mut x as *mut u32;
    let p2 = &mut x as *mut u32; // invalidates p1 under Stacked Borrows
    unsafe {
        *p2 = 20;
        let _ = *p1; // UB: reading through invalidated tag
    }
}
EOF
echo "--- Stacked Borrows (expect UB error) ---"
(cd "$d" && cargo +nightly miri run 2>&1 | head -n 25) || true
echo "--- Tree Borrows (expect UB error after *p2 write disabled p1) ---"
(cd "$d" && MIRIFLAGS="-Zmiri-tree-borrows" cargo +nightly miri run 2>&1 | head -n 25) || true
