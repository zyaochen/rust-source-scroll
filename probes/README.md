# Rust 源码长卷 · 单命令探针集（`probes/`）

本目录提供 6 条单命令探针，帮助在本机用 `rustc` / `cargo` 直接观察《Rust 源码长卷》中的内存布局、Miri 借用模型、Sanitizer 插桩、LLVM IR 与 panic 策略行为。所有脚本均在临时目录（`mktemp -d`）内编译运行并自动清理，不污染仓库。

> 说明：`probes/` 用于机制层面的可复现观察，不是正文示意算例的基准复算脚本；不同编译器版本与 CPU 架构输出细节可能略有差异。

## 探针清单

| 脚本 | 观察机制 | 所需工具链 | 对应篇目 |
|---|---|---|---|
| `bash probes/01-layout-niche.sh` | `size_of` / `align_of` 与 `Option<&T>` / `Option<NonZeroU64>` 生态位优化 | `rustc`（stable） | RS-05, RS-19 |
| `bash probes/02-llvm-ir-noalias.sh` | `--emit=llvm-ir` 观察 `&mut T` 的 `noalias` / `noundef` 与边界检查 | `rustc`（stable） | RS-01, RS-08, RS-23 |
| `bash probes/03-panic-unwind-vs-abort.sh` | `panic=unwind` 与 `panic=abort` 二进制体积差异及 `RUST_BACKTRACE=1` 输出 | `rustc`（stable） | RS-03, RS-23 |
| `bash probes/04-miri-aliasing.sh` | Miri 下触发 Stacked Borrows 与 Tree Borrows（`-Zmiri-tree-borrows`）别名检测 | `cargo +nightly miri` | RS-19, RS-23 |
| `bash probes/05-asan-uaf.sh` | `-Zsanitizer=address` 捕获堆释放后使用（Use-After-Free） | `rustc +nightly`（Linux/macOS） | RS-23 |
| `bash probes/06-tsan-race.sh` | `-Zsanitizer=thread` 捕获跨线程非同步数据竞争 | `rustc +nightly`（Linux/macOS） | RS-14, RS-23 |

## 快速准备（可选）

```bash
rustup toolchain install 1.91.1
rustup toolchain install nightly
rustup +nightly component add miri rust-src
```
