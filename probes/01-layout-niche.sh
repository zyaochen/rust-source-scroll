#!/usr/bin/env bash
set -Eeuo pipefail
command -v rustc >/dev/null 2>&1 || { echo "SKIP: rustc not found"; exit 0; }
rustc --version
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/main.rs" <<'EOF'
use std::mem::{align_of, size_of};
use std::num::NonZeroU64;

fn main() {
    println!("Vec<u8>          = {} B (align {})", size_of::<Vec<u8>>(), align_of::<Vec<u8>>());
    println!("String           = {} B (align {})", size_of::<String>(), align_of::<String>());
    println!("&str             = {} B (align {})", size_of::<&str>(), align_of::<&str>());
    println!("&u64             = {} B", size_of::<&u64>());
    println!("Option<&u64>     = {} B (niche)", size_of::<Option<&u64>>());
    println!("Option<NonZero>  = {} B (niche)", size_of::<Option<NonZeroU64>>());
    println!("Option<u64>      = {} B (no niche)", size_of::<Option<u64>>());
}
EOF
rustc -O "$d/main.rs" -o "$d/bin"
"$d/bin"
