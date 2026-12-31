#!/usr/bin/env bash
set -Eeuo pipefail
command -v rustc >/dev/null 2>&1 || { echo "SKIP: rustc not found"; exit 0; }
rustc --version
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/main.rs" <<'EOF'
struct Guard(&'static str);
impl Drop for Guard {
    fn drop(&mut self) { eprintln!("dropping {}", self.0); }
}
fn main() {
    let _g = Guard("resource");
    if std::env::args().any(|a| a == "--panic") {
        panic!("probe panic");
    }
    println!("ok");
}
EOF
rustc -O -C panic=unwind "$d/main.rs" -o "$d/bin_unwind"
rustc -O -C panic=abort  "$d/main.rs" -o "$d/bin_abort"
wc -c "$d/bin_unwind" "$d/bin_abort"
echo "--- unwind with RUST_BACKTRACE=1 (expect Drop runs) ---"
RUST_BACKTRACE=1 "$d/bin_unwind" --panic 2>&1 | head -n 12 || true
