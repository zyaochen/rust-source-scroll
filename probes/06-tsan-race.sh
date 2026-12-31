#!/usr/bin/env bash
set -Eeuo pipefail
command -v rustc >/dev/null 2>&1 || { echo "SKIP: rustc not found"; exit 0; }
rustc +nightly --version >/dev/null 2>&1 || { echo "SKIP: rustc +nightly not installed"; exit 0; }
rustc +nightly --version
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/main.rs" <<'EOF'
use std::thread;
static mut COUNTER: u64 = 0;

fn main() {
    let t1 = thread::spawn(|| unsafe { for _ in 0..10_000 { COUNTER += 1; } });
    let t2 = thread::spawn(|| unsafe { for _ in 0..10_000 { COUNTER += 1; } });
    t1.join().unwrap();
    t2.join().unwrap();
}
EOF
rustc +nightly -Zsanitizer=thread -g "$d/main.rs" -o "$d/tsan_bin"
echo "--- Expect ThreadSanitizer data race report ---"
"$d/tsan_bin" 2>&1 | head -n 25 || true
