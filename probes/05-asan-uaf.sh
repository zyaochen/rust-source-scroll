#!/usr/bin/env bash
set -Eeuo pipefail
command -v rustc >/dev/null 2>&1 || { echo "SKIP: rustc not found"; exit 0; }
rustc +nightly --version >/dev/null 2>&1 || { echo "SKIP: rustc +nightly not installed"; exit 0; }
rustc +nightly --version
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/main.rs" <<'EOF'
fn main() {
    let b = Box::new(42u64);
    let raw = Box::into_raw(b);
    unsafe {
        drop(Box::from_raw(raw));
        let v = std::ptr::read_volatile(raw); // intentional UAF for ASan probe
        println!("{v}");
    }
}
EOF
rustc +nightly -Zsanitizer=address -g "$d/main.rs" -o "$d/asan_bin"
echo "--- Expect AddressSanitizer heap-use-after-free report ---"
"$d/asan_bin" 2>&1 | head -n 25 || true
