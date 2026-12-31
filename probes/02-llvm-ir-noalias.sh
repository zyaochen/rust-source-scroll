#!/usr/bin/env bash
set -Eeuo pipefail
command -v rustc >/dev/null 2>&1 || { echo "SKIP: rustc not found"; exit 0; }
rustc --version
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/lib.rs" <<'EOF'
#[no_mangle]
pub fn add_exclusive(a: &mut u64, b: &u64) -> u64 {
    *a += *b;
    *a + *b
}
EOF
rustc --crate-type=lib -O --emit=llvm-ir "$d/lib.rs" -o "$d/lib.ll"
grep -A 12 "define.*@add_exclusive" "$d/lib.ll" || head -n 40 "$d/lib.ll"
