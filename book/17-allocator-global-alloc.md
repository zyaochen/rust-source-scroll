# RS-17｜内存与不安全｜GlobalAlloc、Box 与 jemalloc/mimalloc 替换

> **一句话**：Rust 不自带垃圾回收器，而是将堆内存契约切为两层——进程级用 `#[global_allocator]` 与 `GlobalAlloc` 把 `__rust_alloc` 符号静态绑定到系统堆、`jemalloc` 或 `mimalloc`，容器级在 Rust 1.91.1 的 Nightly `allocator_api`（并在 Rust 1.100 稳定核心 MVP）中经 `Box<T, A>` 与 `Vec<T, A>` 实现有状态分配器注入。
>
> 🎯 **这篇文档解决什么问题**：
> - 为静态分发把 Rust 多线程服务编译为 `x86_64-unknown-linux-musl` 目标，功能全绿、CPU 核数增加后吞吐反而倒退，6 核实测慢至 6.94×、48 核退化近 691.7×；
> - 生产环境的 Axum/Tokio 服务经排查并无真正内存泄漏，容器 RSS 却呈「阶梯状」只升不降，最终逼近 cgroup 限额触发 OOMKill；
> - 手写 `GlobalAlloc` 封装或在 Windows / 跨 FFI 边界使用超对齐 `Layout` 时，踩中零字节 UB、对齐违约或跨分配器释放导致的静默堆破坏；
> - 团队争论「要不要把全局分配器换成 `jemalloc` 或 `mimalloc`」，缺少对 Arena 数量、页归还曲线、二进制体积与微虚机内存上限的定量边界。
>
> 使用方式：第 1 章剖析 `Layout`、`GlobalAlloc` 与 `#[global_allocator]` 符号链接；第 2 章解剖 `Box<T, A>` 编译器特权、ZST 零分配与 OOM 路径；第 3 章梳理 RFC 1398 到 Rust 1.100 的 `Allocator` 演进与容器开销；第 4 章横向对比 `glibc`、`musl`、`jemalloc` 与 `mimalloc`；第 5 章复盘 Discord、musl 锁争用、Svix、RustSec 公开事故及 Arena 碎片推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **Rust 1.28 稳定全局挂钩、1.32 回归系统堆，将约 300 KB 分配器税交还给用户决策**：Rust 1.0 在 Unix 平台默认捆绑 `jemalloc`，每份二进制产物多出约 300 KB 体积且与 Windows MSVC 默认系统堆割裂 [[4]](https://blog.rust-lang.org/2019/01/17/Rust-1.32.0/)。经 RFC 1974 推进，Rust 1.28 稳定 `GlobalAlloc` 与 `#[global_allocator]` [[3]](https://blog.rust-lang.org/2018/08/02/Rust-1.28/)[[7]](https://rust-lang.github.io/rfcs/1974-global-allocators.html)，Rust 1.32 随即将默认分配器切回 `std::alloc::System`，Rust 1.91.1 的宏展开器直接导出 `__rust_alloc` 等四个内部符号消除额外跳转 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_builtin_macros/src/global_allocator.rs)。
- **`GlobalAlloc` 禁传零字节且禁展开，`System` 在 Unix 与 Windows 各自藏有对齐补丁**：`library/core/src/alloc/global.rs`（Rust 1.91.1）明文规定向 `GlobalAlloc::alloc` 传入 `size == 0` 或在分配器内 panic 展开均属 UB [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/alloc/global.rs)。为堵住 `#45955` 中小块对齐不足漏洞，Unix `System` 仅在 `align <= MIN_ALIGN`（64 位 16 B）且 `align <= size` 时调用 `libc::malloc`，其余走 `posix_memalign` [[11]](https://github.com/rust-lang/rust/issues/45955)[[15]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/alloc/unix.rs)；Windows 超对齐路径则多分配 `align` 字节并前置 8 B `Header(*mut u8)`，64 B 结构体按 64 B 对齐实占 128 B（+100.0%） [[16]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/alloc/windows.rs)。
- **`Box<T, A>` 是受编译器直接识别的独占堆指针，OOM 默认直调 `abort` 防重入**：`Box<T, A>(Unique<T>, A)` 挂载 `#[lang = "owned_box"]` 与 `#[fundamental]`，64 位下默认零大小 `Global` 使 `Box<u64>` 与 `Option<Box<u64>>` 均为 8 B；ZST 返回 `NonNull::dangling()` 跳过堆调用 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)[[1]](https://doc.rust-lang.org/nomicon/vec/vec-alloc.html)。Rust 1.82 稳定 `Box::new_uninit` [[5]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)；分配失败经 `handle_alloc_error` 进入 `rust_oom` 打印 stderr 后直接 `process::abort()`，避免展开期二次分配死锁 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs)。
- **`Allocator` Trait 历经 RFC 1398 十年打磨，在 Rust 1.91.1 仍处 Nightly 并于 Rust 1.100 稳定核心 MVP**：本书源码基线 Rust 1.91.1 中 `allocator_api`（`#32838`）仍带 `#[unstable]` 标记 [[9]](https://github.com/rust-lang/rust/issues/32838)；2026 年 9 月 PR `#156882` 合入并在 Rust 1.100（2026 年 11 月）稳定 `Allocator`、`Global`、`System` 及 `Vec<T, A>` / `Box<T, A>` 核心子集 [[6]](https://blog.rust-lang.org/2026/11/12/Rust-1.100.0/)[[10]](https://github.com/rust-lang/rust/pull/156882)。为 100 万个 `Box<u64>` 附带 8 B `&Bump` 引用会使指针自身从 7.6 MiB 增至 15.3 MiB（+100.0%）。
- **替换分配器取决于目标 C 库、并发度与内存红线，不存在全场景最优解**：多线程静态 `musl` 受全局锁 `futex` 争用拖累（6 核实测 6.94× 退化、48 核 691.7×） [[25]](https://nickb.dev/blog/default-musl-allocator-considered-harmful-to-performance/)，以 `mimalloc`（锁定 `>= 0.1.39` 避开 `RUSTSEC-2022-0094`）或 `tikv-jemallocator` 替换收益立竿见影 [[28]](https://rustsec.org/advisories/RUSTSEC-2022-0094.html)；长周期多核 `glibc` 服务若现阶梯式 RSS，切换 `jemalloc` 并开 `background_thread:true` 稳住水位 [[26]](https://www.svix.com/blog/heap-fragmentation-in-rust-applications/)[[20]](https://github.com/jemalloc/jemalloc/blob/dev/TUNING.md)；但微虚机等要求单进程 `<= 5 MiB` 极小足迹的场景仍保留系统 `musl` 分配器 [[27]](https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md)。

沿着「结构、时序、成本、演进」四维，本篇落在内存与分配器层：拆解 `Layout`、`GlobalAlloc`、`Box<T, A>` 与 `Allocator` 内部结构与编译链接时序，以 `calc/17.py` 复算对齐税、扩容复制、Arena 缩放与碎片留存成本，并串起 Rust 1.0 至 1.91.1 乃至 1.100 的十年演进（阅读地图对照 Rustonomicon [[1]](https://doc.rust-lang.org/nomicon/vec/vec-alloc.html) 与《Rust 语言圣经》[[2]](https://github.com/sunface/rust-course)，所有实现细节以 Rust 1.91.1 源码及一手文档核实）。边界：`Drop` 展开机制归 [RS-03](./03-drop-raii-destructors.md)，`Vec` 详细增长策略归 [RS-05](./05-vec-string-slice-memory.md)，`Rc`/`Arc`/`Weak`/`Cow` 归 [RS-18](./18-box-rc-arc-weak.md)，裸指针与 `MaybeUninit` 归 [RS-19](./19-unsafe-pointer-layout.md)，Go 运行时内存分配对照见 [GS-16](https://zyaochen.github.io/go-source-scroll/16-memory-allocator/)，线上原生分配器与内核虚拟内存排查见 [SRE-Runtime 04](https://zyaochen.github.io/sre-runtime/04-native-allocators-offheap/) 与 [SRE-System 03](https://zyaochen.github.io/sre-system/03-virtual-memory-oom/)。

![Rust 分配器十年演进：从默认 jemalloc 到 Allocator 稳定](assets/17-allocator-global-alloc/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `#[global_allocator]` 如何拦截堆分配，跨平台对齐有哪些暗坑 | `Layout`、`GlobalAlloc`、`__rust_alloc` 符号分流、Unix `posix_memalign` 与 Windows `Header` | `nm`、`objdump`、`miri` |
| 第 2 章 | `Box<T>` 凭什么零额外内存，ZST 与 OOM 各自走哪条路径 | `owned_box`、`Unique<T>`、niche 优化、`exchange_malloc`、`rust_oom` | `rustc -Zprint-type-sizes` |
| 第 3 章 | 为何 `allocator_api` 等了十年，带状态分配器带来多少体积税 | `Allocator` 六方法、`NonNull<[u8]>`、Rust 1.91.1 Nightly → 1.100 MVP、`RawVec` 扩容 | `cargo bench`、`calc/17.py` |
| 第 4 章 | `glibc`、`musl`、`jemalloc` 与 `mimalloc` 底层差在哪，如何量化选型 | Arena 并发分片、`M_ARENA_MAX`、`dirty_decay_ms`、页级三空闲链表 | `strace -c`、`jeprof`、`/proc/PID/smaps_rollup` |
| 第 5 章 | 生产与开源生态踩过哪些分配器事故，哪些场景反而不换更好 | Discord GC 停顿、`musl` 锁崩塌、Firecracker 反例、Svix 碎片、RustSec 契约漏洞 | `cargo audit`、`dhat`、ASan |
| 第 6 章 | 值班碰到 RSS 阶梯攀升、musl 慢或 OOM 怎么定界与设门禁 | 12 项量化核查、静态与运行期门禁 | `tikv-jemalloc-ctl`、`MALLOC_CONF`、`perf` |

---

## 第 1 章 · `GlobalAlloc` 契约与 `#[global_allocator]` 链接机制

在 C/C++ 世界里，替换分配器通常依赖动态链接器 `LD_PRELOAD` 劫持 `malloc`/`free` 符号，容易与第三方动态库及运行时初始化顺序纠缠。Rust 将分配契约收拢进类型系统与编译器内部符号协议：所有标准库堆容器均通过 `Layout` 描述精确的尺寸与对齐，经 `GlobalAlloc` 在链接期一次性绑定唯一实现。

### 1.1 `Layout` 合法性不变量与 `GlobalAlloc` 四方法契约

每次堆请求的第一道门禁是 `core::alloc::Layout`（`library/core/src/alloc/layout.rs`，Rust 1.91.1），内部只存 `size: usize` 与非零 2 的幂对齐 `align: Alignment` 两个字段。`Layout::from_size_align(size, align)` 强制三条硬不变量：对齐非零、对齐为 2 的整数次幂、以及 `size` 向上取整至 `align` 倍数后不超过 `isize::MAX`——即 `max_size_for_align(align) = (isize::MAX as usize + 1) - align`。之所以卡在 `isize::MAX`（64 位下 $`2^{63} - 1`$）而非 `usize::MAX`，是因为底层指针算术 `ptr::offset` 映射为 LLVM 有符号 `GEP inbounds`，单块对象跨过有符号整数上限会令偏移计算溢出失效 [[1]](https://doc.rust-lang.org/nomicon/vec/vec-alloc.html)。由 `calc/17.py` 复算 64 位常见对齐下的合法 `size` 上界：

| 对齐 `align` | 最大合法 `size`（十进制） | 十六进制表示 | 说明 |
|---:|---:|---|---|
| 1 B | 9,223,372,036,854,775,807 B | `0x7fffffffffffffff` | 等价于 `isize::MAX` |
| 8 B | 9,223,372,036,854,775,800 B | `0x7ffffffffffffff8` | 64 位字长对齐 |
| 16 B | 9,223,372,036,854,775,792 B | `0x7ffffffffffffff0` | x86_64 / aarch64 `MIN_ALIGN` |
| 64 B | 9,223,372,036,854,775,744 B | `0x7fffffffffffffc0` | 常见缓存行对齐 |
| 4,096 B | 9,223,372,036,854,771,712 B | `0x7ffffffffffff000` | 4 KiB 页对齐（$`2^{63} - 4{,}096`$ B） |

迈过 `Layout` 后，分配器实现的是自 Rust 1.28 稳定的 `unsafe trait GlobalAlloc`（`library/core/src/alloc/global.rs`） [[3]](https://blog.rust-lang.org/2018/08/02/Rust-1.28/)[[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/alloc/global.rs)：

```rust
// library/core/src/alloc/global.rs (Rust 1.91.1 精简)
pub unsafe trait GlobalAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8;
    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout);
    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 { /* 默认 alloc + write_bytes(0) */ }
    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        /* 默认 alloc(new) + copy_nonoverlapping(min(old, new)) + dealloc(old) */
    }
}
```

四个方法中仅 `alloc` 与 `dealloc` 为必填项，但整个 trait 挂着四条容易踩穿的未定义行为红线 [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/alloc/global.rs)：

1. **禁止零字节调用**：`alloc` 与 `alloc_zeroed` 要求 `layout.size() > 0`，`realloc` 要求 `new_size > 0`。传入 0 B 会直接触发 UB，原因在于不同底层 C 分配器对 `malloc(0)` 语义分叉（`jemalloc` 禁止 0 字节请求，部分 libc 返回 `null` 会被误判为 OOM）。安全容器在调用 `GlobalAlloc` 前先拦截 `size == 0`（如 `alloc::Global::alloc_impl` 直接返回 `layout.dangling()`）。第 5.4 节中的 `RUSTSEC-2026-0598`（`hugepage-rs`）正是因为把 `GlobalAlloc::alloc` 暴露成安全函数却未过滤 0 B 而构成健全性漏洞 [[29]](https://rustsec.org/advisories/RUSTSEC-2026-0598.html)。
2. **禁止在分配器内栈展开（unwind）**：`alloc/src/alloc.rs` 对 `__rust_alloc`、`__rust_dealloc`、`__rust_realloc`、`__rust_alloc_zeroed` 四个外部符号全部标注 `#[rustc_nounwind]` [[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/alloc.rs)。一旦自定义 `GlobalAlloc` 在内部触发 `panic!` 并向外展开，行为直接落入 UB；自定义分配器内记录日志或加锁时也不可递归触发堆分配（例如调用 `println!` 触发缓冲扩容会导致死锁或栈溢出）。
3. **释放布局精确一致与旧指针失效**：传给 `dealloc` 与 `realloc` 的 `layout` 需与分配时完全一致；`realloc` 返回非空指针后，即便底层原地扩容未搬运地址，旧 `ptr` 的所有权与来源（provenance）即告失效，继续解引用旧指针构成 UB。
4. **优化器有权消除或栈提升堆分配**：`GlobalAlloc` 文档明确警告，LLVM 优化器可以将无外部逃逸的堆分配完全删除或改写为栈分配，甚至假定分配不会失败。任何把「自定义分配器的计数增长」当作 `unsafe` 不变量前提的代码（例如用 `assert_unchecked(alloc_count > 0)`）都是不健全的。

![Layout 不变量与 GlobalAlloc 四方法契约剖面](assets/17-allocator-global-alloc/fig-02.svg)

### 1.2 `#[global_allocator]` 宏展开与 `__rust_alloc` / `__rdl_alloc` 符号分流

当工程在二进制入口声明 `#[global_allocator] static GLOBAL: MyAlloc = MyAlloc;` 时，并非把静态变量指针塞进运行时函数表做动态分派，而是在编译期与链接期直接重写内部符号。翻开 Rust 1.91.1 的 `compiler/rustc_builtin_macros/src/global_allocator.rs` [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_builtin_macros/src/global_allocator.rs) 与 `compiler/rustc_codegen_llvm/src/allocator.rs`，整条分流路径清晰分成两条分支：

- **分支 A：存在 `#[global_allocator]`**。内置属性宏保留原 `static` 声明，同时生成一个匿名常量 `const _: () = { ... };`，在其内部按 `ALLOCATOR_METHODS` 生成四个带有 `#[rustc_std_internal_symbol]` 的函数——`__rust_alloc`、`__rust_dealloc`、`__rust_realloc`、`__rust_alloc_zeroed`，函数体内直接把 `(size, align)` 经 `Layout::from_size_align_unchecked` 还原后直调 `GlobalAlloc::<method>(&GLOBAL, ...)`。注意在 Rust 1.91.1 中，编译器已不再绕经旧版 `__rg_alloc` 转发层（仅 OOM 处理器仍保留 `__rg_oom` 命名）。
- **分支 B：未声明 `#[global_allocator]`**。`rustc_codegen_llvm/src/allocator.rs` 检测到 `AllocatorKind::Default`，在最终链接单元自动合成四个尾调用（`LLVMSetTailCall`）包装函数，把 `__rust_alloc` 等符号直接跳转至 `library/std/src/alloc.rs` 内 `__default_lib_allocator` 模块导出的 `__rdl_alloc`、`__rdl_dealloc`、`__rdl_realloc` 与 `__rdl_alloc_zeroed`，再转发给 `std::alloc::System` [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs)。

```rust
// library/alloc/src/alloc.rs (Rust 1.91.1 节选)
unsafe extern "Rust" {
    #[rustc_allocator] #[rustc_nounwind] #[rustc_std_internal_symbol]
    fn __rust_alloc(size: usize, align: usize) -> *mut u8;
    #[rustc_deallocator] #[rustc_nounwind] #[rustc_std_internal_symbol]
    fn __rust_dealloc(ptr: *mut u8, size: usize, align: usize);
    // 以及 __rust_realloc、__rust_alloc_zeroed 与防绕过垫片检查的哨兵符号：
    #[rustc_nounwind] #[rustc_std_internal_symbol]
    fn __rust_no_alloc_shim_is_unstable_v2();
}
```

这套机制解释了两条常见编译期规则：第一，整个依赖树内至多允许出现一个 `#[global_allocator]`，否则两个 crate 导出同名内部符号会被链接器直接拒绝（库 crate 因而绝不应擅自声明全局分配器，应仅由最终二进制或 `cdylib` 决定）；第二，上述符号附带 `#[rustc_allocator]` 等编译器专用属性，告诉 LLVM 后端它们具备类 `malloc` 的 `noalias` 返回语义与消除资格，这是手写普通 `extern "C"` 包装无法自动获得的优化通道。

![#[global_allocator] 符号链接路径：从 Box::new 到 OS 堆](assets/17-allocator-global-alloc/fig-03.svg)

### 1.3 `std::alloc::System` 的跨平台对齐暗礁：Unix `posix_memalign` 与 Windows `Header`

即便使用标准库自带的 `std::alloc::System`，底层也不等价于直接透传 `libc::malloc` 或 `HeapAlloc`。`library/std/src/sys/alloc/mod.rs` 按目标架构定义常量 `MIN_ALIGN`：64 位主流架构（`x86_64`、`aarch64`、`riscv64` 等）为 16 B，32 位架构（`x86`、`arm`、`wasm32` 等）为 8 B，部分嵌入式目标（如 `esp-idf`）为 4 B。

在 Unix 平台（`library/std/src/sys/alloc/unix.rs`），`System::alloc` 的快速路径条件并非直觉上的 `layout.align() <= MIN_ALIGN`，而是额外附加了 `&& layout.align() <= layout.size()` [[15]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/alloc/unix.rs)：

```rust
// library/std/src/sys/alloc/unix.rs (Rust 1.91.1 节选)
if layout.align() <= MIN_ALIGN && layout.align() <= layout.size() {
    unsafe { libc::malloc(layout.size()) as *mut u8 }
} else {
    #[cfg(target_vendor = "apple")]
    { if layout.align() > (1 << 31) { return ptr::null_mut(); } }
    unsafe { aligned_malloc(&layout) } // 内部调 libc::posix_memalign
}
```

这条额外条件来自真实历史缺陷 `rust-lang/rust#45955` [[11]](https://github.com/rust-lang/rust/issues/45955)：当进程经 `LD_PRELOAD` 或系统默认链接到 `jemalloc`（或遵循 C11 宽松条款的 malloc）时，请求 8 B 内存但要求 16 B 对齐（`Layout::from_size_align(8, 16)`），`malloc(8)` 会落入 8 B 尺寸槽并返回仅 8 字节对齐的地址（`(ptr as usize) % 16 == 8`）。只有同时满足 `align <= MIN_ALIGN` 且 `align <= size` 时，`libc::malloc`/`calloc`/`realloc` 才安全；否则一律回退至 `libc::posix_memalign(&mut out, layout.align().max(size_of::<usize>()), layout.size())`（以及 Apple 平台针对旧版 macOS 10.14 / iOS 13.3 超大对齐返回未对齐地址的 `align > (1 << 31)` 拦截）。

Windows 平台（`library/std/src/sys/alloc/windows.rs`）面临的约束更棘手：Win32 `HeapAlloc` / `HeapReAlloc` API 本身不接受对齐参数，仅保证返回地址对齐到 `MIN_ALIGN`（64 位 16 B） [[16]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/alloc/windows.rs)。一旦 `layout.align() > MIN_ALIGN`，`System` 采取手工前移并藏头的做法：

1. 向 `HeapAlloc` 申请 `total = layout.align() + layout.size()` 字节；
2. 计算前移偏移 `offset = align - (ptr.addr() & (align - 1))`（必然落在 `[MIN_ALIGN, align]` 区间），得到对齐地址 `aligned = ptr.add(offset)`；
3. 在 `aligned` 紧前方写入一个 8 B 结构体 `Header(*mut u8)` 记录原始 `ptr`，释放时回读该头再交 `HeapFree`。

这种实现意味着在 Windows 上使用 `System` 分配超对齐结构存在隐蔽的空间放大。由 `calc/17.py` 复算常见超对齐请求在 Windows `System` 下的实际堆占用：

| 请求场景（`size`, `align`） | 请求字节 | Windows `System` 实占 | 额外偏移税 | 空间放大率 |
|---|---:|---:|---:|---:|
| 缓存行对齐结构（64 B, 64 B） | 64 B | 128 B | +64 B | +100.0% |
| SIMD 缓冲（256 B, 64 B） | 256 B | 320 B | +64 B | +25.0% |
| 页对齐轻量头（64 B, 4,096 B） | 64 B | 4,160 B | +4,096 B | +6,400.0% |
| 页对齐 Slab 元块（1,024 B, 4,096 B） | 1,024 B | 5,120 B | +4,096 B | +400.0% |
| 整页对齐块（4,096 B, 4,096 B） | 4,096 B | 8,192 B | +4,096 B | +100.0% |

这也解释了为何 `std::alloc::System` 文档明确提示：即便底层同样调用操作系统堆，也绝不可把 `System::alloc` 拿到的指针直接交给原生 `HeapFree` 或 `free`（尤其在超对齐路径下，返回地址并非 `HeapAlloc` 原始首址，直接传给 `HeapFree` 会立刻破坏堆链表） [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs)。

---

## 第 2 章 · `Box<T, A>` 实现解剖：唯一所有权、ZST 零分配与 OOM 路径

`Box<T>` 表面上是最简单的堆指针包装，在编译器与标准库内部却是享有最多特权的类型：它是唯一能按值移出堆内容（`let val = *boxed;`）、直接参与 `#[fundamental]` 孤儿规则豁免、且拥有独立 `exchange_malloc` 语言项的智能指针。

### 2.1 `Box<T, A>(Unique<T>, A)` 的编译器特权与析构顺序

在 Rust 1.91.1 的 `library/alloc/src/boxed.rs` 中，`Box` 的完整定义仅有两字段 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)：

```rust
// library/alloc/src/boxed.rs (Rust 1.91.1 节选)
#[lang = "owned_box"]
#[fundamental]
#[rustc_insignificant_dtor]
pub struct Box<
    T: ?Sized,
    #[unstable(feature = "allocator_api", issue = "32838")] A: Allocator = Global,
>(Unique<T>, A);
```

这四行声明叠加了四层关键机制：

- **`Unique<T>` 的独占与空位优化**：`Unique<T>`（`library/core/src/ptr/unique.rs`）是 `#[repr(transparent)]` 包装的 `NonNull<T>` 加 `PhantomData<T>`。因为非空不变量，编译器可将空指针 `0` 留给外层枚举作判别位（niche optimization），使 64 位下 `Box<u64>` 与 `Option<Box<u64>>` 同为 8 B（`Global` 是零大小类型占 0 B），`Box<[u8]>` 与 `Box<dyn Any>` 为 16 B 胖指针（`data*` 8 B + 元数据 8 B）；更深一层，`Unique<T>` 携带 `noalias` 别名契约（与 `&mut T` 相同），故 `Box<T>` 虽与 C 指针 `T*` 在 `T: Sized` 时 ABI 布局一致，文档仍警示切勿把纯 C 侧拥有的 `T*` 声明为 `Box<T>` 传入 Rust，避免别名冲突或误触发全局分配器释放 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)。
- **`#[lang = "owned_box"]` 赋予的解引用移出与两阶段析构**：普通类型实现 `Deref` 后只能拿到 `&T`，无法把堆里的值按值搬回栈上；`rustc` 识别 `owned_box` 后专门在 MIR 层允许 `*boxed` 部分移出内部值，同时在离开作用域时先由编译器自动插入对堆内 `T` 的析构调用，再运行 `Box::drop` 释放裸堆块。
- **`#[may_dangle]` 避免误杀自引用生命周期**：`unsafe impl<#[may_dangle] T: ?Sized, A: Allocator> Drop for Box<T, A>` 告诉 drop checker，`Box::drop` 本身只读取指针布局并调用 `self.1.deallocate`，不会去解引用 `T` 的内容（因为 `T` 已被前一步析构），从而允许 `Box<&'a str>` 在与 `'a` 同作用域析构而不被过度拦截。

![Box<T, A> 栈布局与 Windows 超对齐 Header 内存剖面](assets/17-allocator-global-alloc/fig-04.svg)

`Box` 的唯一所有权边界在这里收口：当多个所有者需要共享同一块堆内存时，底层改为头部内联计数块与原子引用计数，详见 [RS-18](./18-box-rc-arc-weak.md)。

### 2.2 `exchange_malloc`、`Box::new_uninit` 与 ZST 零分配

`Box::new(x)` 的实现（`library/alloc/src/boxed.rs` 第 260 行）只有一句 `return box_new(x);`，调向编译器内置 intrinsic `box_new`；MIR 降级时将其展开为对 `#[lang = "exchange_malloc"]` 的调用（位于 `library/alloc/src/alloc.rs`） [[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/alloc.rs)[[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)：

```rust
// library/alloc/src/alloc.rs (Rust 1.91.1)
#[lang = "exchange_malloc"]
#[inline]
unsafe fn exchange_malloc(size: usize, align: usize) -> *mut u8 {
    let layout = unsafe { Layout::from_size_align_unchecked(size, align) };
    match Global.allocate(layout) {
        Ok(ptr) => ptr.as_mut_ptr(),
        Err(_) => handle_alloc_error(layout),
    }
}
```

这里暗藏两个高频工程细节：

1. **ZST（零大小类型）完全零堆分配**：当 `size == 0`（如 `Box::new(())` 或空标记结构体）时，`Global.allocate` 命中 `0 => Ok(NonNull::slice_from_raw_parts(layout.dangling(), 0))`，返回按 `align` 对齐的悬垂非空哨兵地址（数值等于 `align`），全程不触碰 `GlobalAlloc::alloc`；析构时 `Box::drop` 同样检查 `if layout.size() != 0`，先析构 `T` 再直接跳过 `deallocate` [[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/alloc.rs)[[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)。
2. **大对象栈溢出的隐患与 `Box::new_uninit` 破局**：`Box::new([0u8; 4_194_304])` 在 Debug 构建下常先在调用栈上构造 4 MiB 数组，再经 `box_new` 拷进堆里，极易当场击穿默认 2–8 MiB 线程栈。Rust 1.82 稳定的 `Box::new_uninit()` 与 `Box::<[T]>::new_uninit_slice(len)` 允许先在堆上拿到 `Box<MaybeUninit<T>>`，原地写入后再 `unsafe { assume_init() }`，彻底绕开中间栈副本 [[5]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)；Rust 1.91.1 的 `Box::default()` 源码也已改用 `Box::new_uninit()` + `ptr::write` 来规避 Debug 栈拷贝（`Box::new_zeroed()` 在 1.91.1 仍处 Nightly `#129396`） [[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)。

### 2.3 `handle_alloc_error`、`rust_oom` 与 OOM 策略

当底层分配器返回空指针（物理内存枯竭、触达 cgroup 硬限或地址空间不足）且调用方使用的是不可失败 API（如 `Box::new`、`Vec::push`）时，执行流进入 `alloc::alloc::handle_alloc_error(layout) -> !`，经 `__rust_alloc_error_handler` 路由至 `std` 内置的 `#[alloc_error_handler] pub fn rust_oom(layout: Layout) -> !`（`library/std/src/alloc.rs` 第 372 行） [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs)：

```rust
// library/std/src/alloc.rs (Rust 1.91.1 精简)
fn default_alloc_error_hook(layout: Layout) {
    if unsafe { __rust_alloc_error_handler_should_panic_v2() != 0 } {
        panic!("memory allocation of {} bytes failed", layout.size());
    } else {
        rtprintpanic!("memory allocation of {} bytes failed\n", layout.size());
    }
}
#[alloc_error_handler]
pub fn rust_oom(layout: Layout) -> ! {
    let hook = HOOK.load(Ordering::Acquire);
    let hook: fn(Layout) = if hook.is_null() { default_alloc_error_hook } else { unsafe { mem::transmute(hook) } };
    hook(layout);
    crate::process::abort()
}
```

为何标准库在 OOM 时默认直接 `abort()` 而不像数组越界那样 `panic!` 栈展开？`default_alloc_error_hook` 注释道出关键原因：标准 `panic!` 会调用用户自定义的 `panic_hook`、构建 `Box<dyn Any>` 载荷、格式化回溯符号——几乎每一步都可能触发新的堆分配；在堆已枯竭的状态下再次分配会引发重入死锁或无限递归 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs)[[1]](https://doc.rust-lang.org/nomicon/vec/vec-alloc.html)。因此 `std` 默认仅用无堆分配的 `rtprintpanic!` 向 stderr 写出一行字节数后立刻 `SIGABRT` 终止进程（`#![no_std]` 无 `std` 链接时则走 `__rdl_oom`）。只有在明确可控的场景（如解析外部不可信长度前缀）才应使用 `Vec::try_reserve` / `Box::try_new`（或 Nightly `-Zoom=panic`），把可预期的超大请求转成 `Result` 优雅拒载。

![Box 生命周期、ZST 零分配与 OOM 处理状态机](assets/17-allocator-global-alloc/fig-05.svg)

---

## 第 3 章 · 从 `GlobalAlloc` 到 `Allocator` Trait：RFC 1398 十年演进与按容器分配

`GlobalAlloc` 解决了「整进程换分配器」的问题，但对系统编程中的第二大需求束手无策：让单个 HTTP 请求的解析树全部落在线程局部 Bump Arena 里、请求结束一行归零，或者让特定网络队列独占预留的大页固定内存池。

### 3.1 `GlobalAlloc` 的结构局限与 `Allocator` 六方法设计

把 `library/core/src/alloc/global.rs` 与 `library/core/src/alloc/mod.rs`（Rust 1.91.1）并排对照，即可看出 `Allocator` 针对 `GlobalAlloc` 做的四处结构升级 [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/alloc/global.rs)[[8]](https://rust-lang.github.io/rfcs/1398-kinds-of-allocators.html)：

1. **有状态实例替代全局静态单例**：`GlobalAlloc` 靠 `#[global_allocator]` 绑死单个 `static`，而 `Allocator` 是附着在容器实例里的泛型参数 `A: Allocator`（典型为 ZST、`&Bump` 或 `Arc<Pool>`），允许同一进程内按模块、按请求、按硬件 NUMA 节点混用多种分配策略。
2. **返回 `Result<NonNull<[u8]>, AllocError>` 胖指针**：`GlobalAlloc::alloc` 只返裸指针 `*mut u8`，调用方既要手判 `null`，也拿不到分配器实际向上取整多给的可用字节（例如请求 24 B 而 jemalloc 给了 32 B 槽位）。`Allocator::allocate` 返回包含真实可用长度的切片胖指针，允许 `Vec` 直接把多出的尾字节吸收进容量，减少一次无谓扩容。
3. **原生合法化零字节请求**：`Allocator` 允许 `layout.size() == 0` 并约定返回对齐悬垂非空指针，把 ZST 特殊分支收拢进分配器契约，减少上层容器漏判风险。
4. **拆分 `grow` / `grow_zeroed` / `shrink` 并允许改变对齐**：`GlobalAlloc::realloc` 只接收 `new_size: usize` 而锁死旧对齐；`Allocator::grow` 与 `shrink` 同时接收 `old_layout` 与 `new_layout`，支持扩容或缩容时同步提升/放宽对齐要求（同时需警惕实现缺陷——例如 `static-alloc` 曾因 `shrink` 增大对齐后返回旧首址而曝出内存破坏）。

| 对比维度 | `GlobalAlloc`（Rust 1.28 稳定） | `Allocator`（Rust 1.91.1 Nightly / 1.100 稳定核心） |
|---|---|---|
| 作用域与状态 | 整进程唯一 `static`，无容器级状态 | 随容器携带泛型 `A`，支持 ZST / `&Arena` / 句柄 |
| 返回类型 | `*mut u8`（失败返 `null`） | `Result<NonNull<[u8]>, AllocError>`（含实际可用长度） |
| 零字节请求 | 直接构成 UB，调用方前置拦截 | 合法，返回对齐悬垂非空切片 |
| 变长接口 | 单个 `realloc(ptr, old_layout, new_size)`（对齐不可变） | `grow` / `grow_zeroed` / `shrink`（支持新旧 `Layout` 改对齐） |
| 指针归属与借用 | 隐式绑定全局单例 | 显式绑定分配器实例寿命，跨分配器 `deallocate` 属 UB |

### 3.2 Rust 1.91.1 Nightly `#32838` 到 Rust 1.100 稳定化演进与留白

从 2015 年 12 月 RFC 1398 立项、2016 年 4 月开启追踪单 `rust-lang/rust#32838`，到工作组 `rust-lang/wg-allocators` 反复打磨安全性与 `Clone`/`Pin` 语义，这条特性走过了整整十年 [[8]](https://rust-lang.github.io/rfcs/1398-kinds-of-allocators.html)[[9]](https://github.com/rust-lang/rust/issues/32838)。

- **本书源码基线（Rust 1.91.1，2025-11）**：`library/core/src/alloc/mod.rs` 中的 `pub unsafe trait Allocator`、`AllocError`、`Global` 与 `Box<T, A>` / `Vec<T, A>` 的第二泛型参数均标记 `#[unstable(feature = "allocator_api", issue = "32838")]`。在 Rust 1.91.1 生产环境中，使用稳定版工具链的团队通常借 `allocator-api2` 兼容 crate 或 `bumpalo::collections::Vec` 曲线落地按容器分配。
- **最新演进里程碑（Rust 1.100，2026-11）**：2026 年 9 月 23 日 PR `#156882`（`alloc: stabilise Allocator`）合并并关闭 `#32838` [[10]](https://github.com/rust-lang/rust/pull/156882)，随 Rust 1.100.0（2026 年 11 月 12 日）正式稳定核心 MVP：包括 `std::alloc::Allocator` trait、`Global`、`System` 及 `Vec<T, A>`、`Box<T, A>` 的 `new_in` / `with_capacity_in` / `from_raw_parts_in` 等核心构造与拆分接口 [[6]](https://blog.rust-lang.org/2026/11/12/Rust-1.100.0/)。
- **仍留白的扩展面**：Rust 1.100 发布说明明确指出，本次仅是 Allocators 1.0 目标的基石——`HashMap`、`BTreeMap`、`VecDeque`、`String` 等标准容器尚未稳定自定义分配器支持；涉及分配器移动/克隆安全边界的 `Box::pin_in`、`Box::into_pin`（自定义分配器版）与 `Arc` 泛化 `Clone` 亦留待后续细化 [[6]](https://blog.rust-lang.org/2026/11/12/Rust-1.100.0/)。

![Allocator 注入把堆归属从全局单例拆分为显式域边界](assets/17-allocator-global-alloc/fig-06.svg)

### 3.3 分配器注入的体积与吞吐算术

携带状态化分配器并非零开销。在 64 位平台上，`Global` 是零大小类型（0 B），但一旦把 `A` 换成指向请求级 Bump Arena 的共享引用 `&'a Bump`（8 B），每一个容器头部都会多出一个机器字。按 `calc/17.py` 复算 64 位栈布局与百万级节点的内存差异：

| 类型 | 64 位栈占用 | 相对 `Global` 增量 | 100 万个实例指针总占用 |
|---|---:|---:|---:|
| `Box<u64, Global>` | 8 B | 基线 | 7.6 MiB |
| `Option<Box<u64, Global>>` | 8 B | 0.0%（空位优化） | 7.6 MiB |
| `Box<[u8], Global>` / `Box<dyn Any>` | 16 B | +100.0%（胖指针） | 15.3 MiB |
| `Box<u64, &Bump>` | 16 B | +100.0% | 15.3 MiB |
| `Vec<u64, Global>` | 24 B | 基线 | 22.9 MiB |
| `Vec<u64, &Bump>` | 32 B | +33.3% | 30.5 MiB |

数据揭示了一条实用工程规律：对于数百万个细粒度小节点（如 AST 节点、图边），逐个用 `Box<Node, &Bump>` 会平白多烧掉 +7.6 MiB 重复保存同一份 `&Bump` 指针；更优解是只在顶层聚合容器（如少量 `Vec<Node, &Bump>`）或 Arena 自身返回的 `&'a mut Node` 引用层保存分配器句柄，把 8 B 句柄开销摊薄到整批对象上。

再看 `Vec::push` 面对 $`N = 10{,}000{,}000`$ 次连续写入时，触发全局分配器的精确次数与搬运代价。在 Rust 1.91.1 的 `library/alloc/src/raw_vec/mod.rs` 中，`min_non_zero_cap(size)` 对 `size == 1` 取初容 8、对 `size <= 1024` 取初容 4、更大元素取 1，之后严格几何倍增（详见 [RS-05](./05-vec-string-slice-memory.md)）。由 `calc/17.py` 复算默认增长与 `Vec::with_capacity(10_000_000)` 对照：

| 场景（$`N = 10{,}000{,}000`$ 次 `push`） | 分配器调用次数 | 最终容量 | 最终堆占用 | 精确载荷 | 累计 `realloc` 搬运量 | 尾部闲置占比 |
|---|---:|---:|---:|---:|---:|---:|
| `Vec::<u64>::new()`（8 B 元素，初容 4） | 23 次（1 `alloc` + 22 `realloc`） | 16,777,216 | 128.0 MiB | 76.3 MiB | 128.0 MiB | 40.4% |
| `Vec::<u64>::with_capacity(10_000_000)` | 1 次（1 `alloc` + 0 `realloc`） | 10,000,000 | 76.3 MiB | 76.3 MiB | 0.0 MiB | 0.0% |
| `Vec::<u8>::new()`（1 B 元素，初容 8） | 22 次（1 `alloc` + 21 `realloc`） | 16,777,216 | 16.0 MiB | 9.5 MiB | 16.0 MiB | 40.4% |
| `Vec::<u8>::with_capacity(10_000_000)` | 1 次（1 `alloc` + 0 `realloc`） | 10,000,000 | 9.5 MiB | 9.5 MiB | 0.0 MiB | 0.0% |

无论底层是 `System`、`jemalloc` 还是 `mimalloc`，单次 `Vec<u64>` 未预估容量都会付出 22 次 `realloc`、128.0 MiB 额外内存搬运与 51.7 MiB（40.4%）尾部未用容量。优化内存性能的第一优先级永远是「少分配与预估容量」，随后才是「换更快的分配器」。

---

## 第 4 章 · `glibc`、`musl`、`jemalloc` 与 `mimalloc`：底层架构与替换权衡

当业务层已经消除了明显冗余拷贝，高并发下的真实瓶颈便会落在用户态分配器内部的三组物理矛盾上：线程间锁争用、跨线程释放带来的碎片留存、以及释放后空闲页归还操作系统的时机。

### 4.1 为什么 Rust 1.32 放弃默认 `jemalloc`

Rust 1.0 发布时，Unix 平台二进制默认链接 `jemalloc`。这一决定源于更早期带有类 Erlang 重运行时的历史：当时多核 `malloc` 实现参差不齐，自带 `jemalloc` 能直接换来更稳定的吞吐。随着重运行时逐步剥离，捆绑 `jemalloc` 暴露出三项与系统编程语言定位背道而驰的代价 [[4]](https://blog.rust-lang.org/2019/01/17/Rust-1.32.0/)[[7]](https://rust-lang.github.io/rfcs/1974-global-allocators.html)：

1. **固定体积税**：每份 Rust 二进制产物平白增加约 300 KB，在嵌入式、CLI 小工具、容器极简镜像与 WebAssembly 场景里显得沉重；
2. **跨平台行为分裂**：Windows MSVC 目标很早就改用系统 `HeapAlloc`，所谓「默认 jemalloc」实际上只覆盖部分 Unix 目标；
3. **跨语言与工具链互操作摩擦**：被 C/C++ 主程序加载的 Rust 动态库自带第二套堆管理器，令外部内存分析器与进程级配额难以统一观测。

因此 Rust 团队按 RFC 1974 分两步拆弹：Rust 1.28（2018 年 8 月）先稳定 `#[global_allocator]` 给需要 `jemalloc` 的团队铺好退路 [[3]](https://blog.rust-lang.org/2018/08/02/Rust-1.28/)，五个半月后在 Rust 1.32（2019 年 1 月）正式将默认分配器切换为 `System` [[4]](https://blog.rust-lang.org/2019/01/17/Rust-1.32.0/)。此后是否引入 `tikv-jemallocator` 或 `mimalloc`，成为工程团队依据负载特征主动做出的显式架构选型。

### 4.2 `glibc ptmalloc2` 与 `musl mallocng`：通用系统堆的两极取舍

Linux 生产容器里最常见的两套默认 `System` 底座，在并发扩展性与内存足迹上几乎站在光谱两端：

- **`glibc ptmalloc2`（Linux GNU 目标默认）**：为缓解多线程抢占主堆（main arena，由 `brk`/`sbrk` 扩展），`ptmalloc2` 在争用时按线程创建独立的非主 Arena（每个动态 Arena 在 64 位下默认预留 64 MiB 虚拟地址段，上限受 `mallopt(3)` 的 `M_ARENA_MAX` 与 `M_ARENA_TEST` 管控，64 位默认上限为 $`8 \times \text{CPU}`$） [[23]](https://man7.org/linux/man-pages/man3/mallopt.3.html)。每个线程前方配有 `tcache`（per-thread cache）处理小块高频申请。这套架构的短板在于外部碎片与回收被动：主堆仅当最高地址尾部块被释放时才能收缩 `brk`，非主 Arena 内只要有一个长生命周期小对象钉在高位，其下方大量已释放空洞就会持续留在空闲链表里，表现为监控曲线里的「阶梯式 RSS」，除非主动调用 `malloc_trim(0)` 或用 `MALLOC_ARENA_MAX` 压缩 Arena 数量。
- **`musl mallocng`（Alpine 与静态链接目标默认）**：`musl` 1.2.1 起用 `mallocng` 取代 `oldmalloc`，设计重心偏向极小二进制体积、强内存硬化（元数据隔离与越界检测）与低最坏碎片率，但并发锁粒度远粗于多 Arena 方案。在高核心数、高分配速率的 Rust 多线程服务中，工作线程频繁在共享锁上陷入内核 `futex` 休眠，出现「加核反降速」的负扩展现象（第 5.2 节） [[25]](https://nickb.dev/blog/default-musl-allocator-considered-harmful-to-performance/)。然而这一取舍在另一类场景恰是优势：例如 AWS Firecracker 微虚机 VMM 默认静态构建在 `*-unknown-linux-musl` 上并保留系统分配器，正是借其极小常驻足迹满足 CI 强门禁——1 vCPU / 128 MiB 客户机规格下 VMM 线程自身内存开销 `<= 5 MiB` [[27]](https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md)。

### 4.3 `jemalloc` 与 `mimalloc`：分片、衰减与无锁远端回收

当 `glibc` 碎片或 `musl` 锁争用成为瓶颈，Rust 生态最成熟的两套替换方案分别是 `tikv-jemallocator`（接替原 `jemallocator`，配套 `tikv-jemalloc-ctl` 暴露 `mallctl` 指标） [[21]](https://github.com/tikv/jemallocator) 与微软开源的 `mimalloc` [[22]](https://github.com/microsoft/mimalloc)：

- **`jemalloc`（5.3 系列）**：以严格尺寸类（size class）与页级 Extent 管理抑制作业碎片。官方手册 `jemalloc(3)` 载明其关键默认值：自动复用的 Arena 数量 `opt.narenas` 默认为 $`4 \times \text{CPU}`$（单核为 1）；线程本地缓存上限 `opt.tcache_max` 为 32 KiB（$`2^{15}`$ B）；超过 `opt.oversize_threshold`（默认 8 MiB）的超大请求隔离进独立 Arena 避免污染小块页；空闲脏页经 S 形衰减曲线按 `opt.dirty_decay_ms`（默认 10 s，即 10,000 ms）经 `madvise(..., MADV_FREE)` 转为 muzzy 页并逐步归还 OS [[19]](https://jemalloc.net/jemalloc.3.html)。官方调优指南 `TUNING.md` 特别建议在允许后台线程的服务端开启 `background_thread:true`：默认情况下页归还搭便车挂在应用线程的分配路径上，不仅拉高尾延迟，还会导致突发流量过后若服务完全空闲、迟迟无人触发 purge；开启后台线程后由专职线程异步归还，同时可将 `prof:true` 接入线上低开销堆火焰图采样（`jeprof`） [[20]](https://github.com/jemalloc/jemalloc/blob/dev/TUNING.md)。
- **`mimalloc`（v2 / v3 系列）**：最初由 Daan Leijen 为 Koka 与 Lean 语言的引用计数运行时设计，核心仅约 10k–12k 行 C 代码，只需基础 C 编译器即可跨 Linux、macOS、Windows 快速编译（不像 `jemalloc` 依赖 `autoconf`/`make` 且在 Windows MSVC 上支持受限） [[22]](https://github.com/microsoft/mimalloc)。其标志性结构是「页级三空闲链表（free list sharding）」：每个 64 KiB 页归属唯一线程堆，本地分配走无锁 `free` 链表；同线程释放进 `local_free` 链表；跨线程释放则通过单条原子 CAS 压入目标页专属的 `thread_free` 链表，完全不锁主分配快路径，待本地链表耗尽时一次原子交换整批回收。这种设计在高频跨线程传递小对象（如 Tokio/mpsc 消息流）与 `musl` 替换场景下延迟极低；唯一需留意的边界是，若某个 Tokio Worker 分配了大块对象交由他线程释放后自身长期彻底空闲，未及时触发本地页采集前 `thread_free` 上的页可能短暂延迟归还。

![四大主流分配器五维对照：锁模型、页归还与代价取舍](assets/17-allocator-global-alloc/fig-07.svg)

### 4.4 多核 Arena 缩放与实测退化算术

不同核心数下，默认 Arena 数量直接决定了地址空间预留与碎片分散面。按 `calc/17.py` 复算 64 位 Linux 下 `glibc ptmalloc2`（默认上限 $`8 \times \text{CPU}`$，每个非主 Arena 预留 64 MiB 虚拟段）与 `jemalloc`（单核 1，多核 $`4 \times \text{CPU}`$）的缩放曲线：

| 宿主机/容器可见 CPU 核数 | `glibc` 默认最大 Arena 数 | `glibc` 非主 Arena 虚拟段上限 | `jemalloc` 默认 Arena 数 | 典型治理手段 |
|---:|---:|---:|---:|---|
| 1 核 | 8 个 | 448 MiB | 1 个 | 单核无需多 Arena |
| 4 核 | 32 个 | 1,984 MiB | 16 个 | 容器内需核对 cgroup CPU 配额 |
| 8 核 | 64 个 | 4,032 MiB | 32 个 | `glibc` 可试 `MALLOC_ARENA_MAX=2` 或换 `jemalloc` |
| 16 核 | 128 个 | 8,128 MiB | 64 个 | `jemalloc` 设 `background_thread:true` 控衰减 |
| 64 核 | 512 个 | 32,704 MiB | 256 个 | 建议显式限制 `narenas` 避免跨核碎片分散 |

需特别留意容器环境里的「宿主机核数放大」：若 64 核宿主机上的容器仅配 2 核 CPU limit，而旧版运行时或分配器按宿主机逻辑核数初始化 Arena，64 核口径下的 512 个 glibc Arena（32,704 MiB 虚拟段）或 256 个 jemalloc Arena 会被塞进几百 MiB 内存配额的容器里，显著加剧碎片分散。

替换全局分配器的最小惯用写法如下（按目标环境条件编译，避免影响非目标平台构建）：

```rust
// Cargo.toml:
// [target.'cfg(target_env = "musl")'.dependencies]
// mimalloc = "0.1.43" # 锁定 >= 0.1.39 以避开 RUSTSEC-2022-0094
// [target.'cfg(all(target_os = "linux", target_env = "gnu"))'.dependencies]
// tikv-jemallocator = "0.6"

#[cfg(target_env = "musl")]
#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

#[cfg(all(target_os = "linux", target_env = "gnu"))]
#[global_allocator]
static GLOBAL: tikv_jemallocator::Jemalloc = tikv_jemallocator::Jemalloc;
```

---

## 第 5 章 · 典型故障与公开事故：GC 停顿、`musl` 锁崩塌、阶梯式 RSS 与契约失守

不依赖 GC 让 Rust 拿到了确定性释放的入场券，却也把用户态分配器的每一点锁争用、碎片留存与底层契约漏洞直接暴露在生产曲线上。以下四组公开记录与一组定量推演，分别对应内存模型迁徙、静态链接锁崩塌、长服务碎片与 `unsafe` 分配器违约四类典型风险。

### 5.1 【公开事故】Discord Read States 从 Go 迁 Rust：2 分钟强制 GC 扫描与即时释放（2020-02）

- **时间与症状**：2020 年 2 月 4 日，Discord 工程师 Jesse Howarth 公开复盘核心热路径服务 Read States 的迁移历程 [[24]](https://discord.com/blog/why-discord-is-switching-from-go-to-rust)。该服务记录全球数十亿条「用户×频道」已读位置与 `@mention` 原子计数器，单台服务器在内存中维护包含数百万用户、数千万条 Read States 的大型 LRU 缓存，每秒承受数十万次缓存更新并由 Cassandra 持久化（淘汰立即落盘，更新后排期 30 s 异步落盘）。Go 版本在绝大多数时间响应迅速，却每隔约 2 分钟稳定爆发一次高延迟与 CPU 尖刺。
- **根因**：团队最初怀疑是对象分配过多，但该服务本就极少产生垃圾，动态调小或调大 `GOGC` 百分比完全无效。翻查 Go 运行时源码后定位到根因：无论堆增长多少，Go 都会每隔至少 2 分钟强制触发一次垃圾回收；而在该架构中，每次强制 GC 都不得不扫描整座常驻数千万活跃对象的 LRU 缓存以确认引用可达性。缩小并分片 LRU 缓存虽压低了 GC 尖刺，却因缓存命中率下降、穿透 Cassandra 读库反而抬高了第 99 百分位（P99）尾延迟。
- **处置**：团队用 Rust 重写 Read States（早期借助 Nightly async 并在稳定后合流，升级至 Tokio 0.2），并将 LRU 底层从 `HashMap` 换为更省内存的 `BTreeMap`、削减多余拷贝。在 Rust 所有权模型下，某条 Read State 一旦从 LRU 缓存淘汰即在 `Drop` 路径直接交给分配器释放，不再存在周期性全堆扫描。上线后毛刺完全消失，CPU、内存与延迟三项指标全面优于深度调优的 Go 版本；团队随后直接将单机缓存容量提升至 800 万条 Read States，平均响应压入微秒级，最大 `@mention` 延迟稳在毫秒级 [[24]](https://discord.com/blog/why-discord-is-switching-from-go-to-rust)（其后续借 `Cow<'a, str>` 进一步削减读路径分配的细节归 [RS-18](./18-box-rc-arc-weak.md)）。
- **遗留与教训**：对于超大常驻活跃堆（千万级长生命周期对象 + 严苛尾延迟），确定性析构叠加用户态分配器比追踪式 GC 具备结构性优势；但失去 GC 的「整理/压缩」能力后，长生命周期服务的碎片控制责任随即转移到了分配器与数据结构选型上。

### 5.2 【公开事故】`musl` 默认分配器多核 `futex` 锁崩塌与 Firecracker 极小足迹反例（2025-02）

- **时间与症状**：2025 年 2 月 2 日，开发者 Nick Babcock（`nickb.dev`）公开排查一起 `x86_64-unknown-linux-musl` 静态二进制性能悬崖：同一份 Rust 数据处理程序在 6 核宿主机上跑 `glibc` 构建仅需 0.17 s，静态链接 `musl` 构建却耗时 1.18 s，变慢 6.94×（约 7×），且在 48 核机器上的高并发 `Vec` 分配压测中，耗时从 `glibc` 的 0.169 s 恶化至 `musl` 的 1 分 56.890 秒（116.890 s，退化 691.7×） [[25]](https://nickb.dev/blog/default-musl-allocator-considered-harmful-to-performance/)。同类退化在 Ripgrep、Apache DataFusion、Chainguard（2–4×）、Binaryen `wasm-opt`（10×）与 Tweag（20×）的公开报告中反复出现。
- **根因**：使用 `/usr/bin/time -v` 与 `strace -c` 逐项比对后，真相指向 `musl` 分配器多线程共享锁的 `futex` 剧烈争用。由 `calc/17.py` 复算实测数据：

| 指标（`nickb.dev` 2025-02 实测） | `glibc` 构建 | `musl` 默认构建 | 退化倍率 |
|---|---:|---:|---:|
| 6 核应用耗时（Elapsed） | 0.17 s | 1.18 s | 6.94× |
| 6 核内核态 CPU（Sys） | 0.37 s | 6.13 s | 16.6× |
| 6 核自愿上下文切换 | 1,196 次 | 199,786 次 | 167.0×（169,310 次/s） |
| 6 核 `strace` 累计 `futex` 等待 | 0.5 s | 6.7 s | 13.4× |
| 48 核并发压测总耗时（Real） | 0.169 s | 116.890 s | 691.7× |
| 48 核并发压测内核态（Sys） | 0.025 s | 423.542 s | 16,941.7× |

即便 Rust 在 2023 年将 `musl` 目标升级至采用 `mallocng` 的 1.2.x 版本，多线程共享锁争用瓶颈仍未根本消除 [[25]](https://nickb.dev/blog/default-musl-allocator-considered-harmful-to-performance/)。
- **处置与反例边界**：对面向多核高吞吐的 `musl` 静态服务，按 `#[cfg(target_env = "musl")]` 切换 `mimalloc` 或 `tikv-jemallocator` 即可立竿见影抹平退化。但换分配器并非无条件教条：AWS Firecracker 微虚机 VMM 默认构建为静态 `musl` 二进制并保留系统 `musl` 分配器，因 VMM 自身热路径极少做多线程高频小对象分配，却在 CI 中用 `memory cop` 严格卡死单微虚机（1 vCPU / 128 MiB RAM）VMM 线程内存开销 `<= 5 MiB` [[27]](https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md)。若盲目在每实例预算仅几 MiB 的极简进程中塞入多 Arena 分配器，起步缓存与二进制税反而可能击穿红线。

![突发并发后四种分配器时序差异：锁阻塞与页归还分道扬镳](assets/17-allocator-global-alloc/fig-08.svg)

### 5.3 【公开事故】Svix Axum/Tokio 服务阶梯式 RSS 增长与 `tikv-jemallocator` 止血（2023-04）

- **时间与症状**：2023 年 4 月 4 日，企业级 Webhook 平台 Svix 工程师 Owen Nelson 公开复盘其线上 Rust `axum` 服务的诡异内存曲线 [[26]](https://www.svix.com/blog/heap-fragmentation-in-rust-applications/)。与持续斜向上爬升的经典内存泄漏不同，该服务 RSS 会长时间保持水平，随后在某次负载后突然跃上一级新平台且几乎不再回落；数小时累积的「阶梯式（stair-step）」增长最终逼近容器上限，威胁服务可用性。
- **根因**：团队在本地用 `drill` 压测工具控制 POST 请求体大小、RPS 与并发连接数三个变量，发现触发阶梯跃升的关键组合是「较大请求体 + 较高并发连接 + 变长载荷」（在含 `serde_json` 反序列化与异步等待的最小复现程序里即可稳定重现）。由于工作窃取的 Tokio 异步任务在不同线程间交错分配和释放大小悬殊的 JSON 缓冲，默认系统 `glibc` 分配器在堆中留下大量零散空洞；一旦高地址处仍有未释放的小块占坑，操作系统便无法回收下方整段空闲页，导致进程长期保留历史峰值 RSS。
- **处置**：团队未去拆改庞大的业务与框架依赖树，而是通过 `tikv-jemallocator` 替换全局分配器（仅加数行 `#[global_allocator]` 声明）。在相同压测与生产灰度中，内存监控从只升不降的阶梯彻底转变为随实时流量自然升降的锯齿波，低峰期 RSS 稳定回落至基线 [[26]](https://www.svix.com/blog/heap-fragmentation-in-rust-applications/)。
- **遗留与教训**：在排查 Rust 服务「疑似内存泄漏」时，第一步需把「活跃对象持续增长（真泄漏）」与「活跃堆稳定但 RSS 不回落（分配器碎片/留存）」切开。

### 5.4 【公开事故】`mimalloc` 对齐违约与 `hugepage-rs` / `bumpalo` 契约漏洞（2020–2026）

替换自定义分配器意味着把整进程的内存安全地基交给了 `unsafe impl GlobalAlloc` 包装层，任何一条契约松动都会绕过 borrow checker 酿成内存破坏：

- **`mimalloc` crate 对齐违约（`RUSTSEC-2022-0094`，2022-11 上报 / 2024-11 公告）**：Rust `mimalloc` crate（`0.1.26`–`0.1.38`）为榨取小幅性能，轻信上游作者关于普通分配函数天然满足特定对齐的旧承诺，跳过了显式对齐分配入口 [[28]](https://rustsec.org/advisories/RUSTSEC-2022-0094.html)。上游逻辑调整后承诺失效，导致 Rust 侧对大对齐 `Layout` 拿到未对齐指针并触发 UB；维护者在 `0.1.39` 改为统一调用对齐分配接口才彻底根除。
- **`hugepage-rs` 暴露零字节 UB（`RUSTSEC-2026-0598`，2026-10 上报 / 2026-11 公告）**：`hugepage-rs <= 0.1.1` 把 `hugepage_rs::alloc(layout)` 暴露为安全函数并直接转发给 `GlobalAlloc::alloc`，未拦截 `layout.size() == 0`，令纯安全 Rust 代码即可违背非零契约触发 UB（`0.1.2` 修复） [[29]](https://rustsec.org/advisories/RUSTSEC-2026-0598.html)。
- **`bumpalo` `realloc` 越界读取（`RUSTSEC-2020-0006` / `CVE-2020-35861`，CVSS 7.5 High）**：Arena 分配器 `bumpalo` `3.0.0`–`3.2.0` 在 `realloc` 扩容搬运时，误把复制字节数写成 `new_size` 而非 `old_size`，导致把旧块之后邻近未知内存一同拷进新缓冲区，造成信息泄露与越界读（`3.2.1` 修复） [[30]](https://rustsec.org/advisories/RUSTSEC-2020-0006.html)。

三起通告指向同一条审计红线：任何分配器包装 crate 都属于最高信任级 `unsafe` 边界，CI 需以 `cargo audit` 强拦截并固定补丁版本下限。

### 5.5 【示意】高并发短命请求下的 Arena 碎片留存与容器 OOM 推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/17.py` 复算得出）。

设某异步网关服务运行于 16 核 Pod、cgroup 内存硬限 2 GiB（2,048 MiB），使用默认 `glibc ptmalloc2`。稳态下常驻业务索引与连接池活跃堆为 180 MiB。业务每隔 15 分钟迎来一次突发 JSON 批处理：

1. 第一波突发带来 2,000 个并发请求，单请求解析缓冲 128 KiB，瞬时新增活跃堆 $`2{,}000 \times 128\ \text{KiB} = 250.0\ \text{MiB}`$；
2. 异步任务与阻塞池跨线程工作窃取，激活了 64 个 `glibc` Arena（16 核上限 128 个）；突发回落后，短命 128 KiB 缓冲全部 `Drop`，但各 Arena 高址被少量长生命周期会话元数据钉住，平均每个 Arena 残留 24 MiB 无法收缩的碎片空洞，合计保留 $`64 \times 24 = 1{,}536\ \text{MiB}`$；
3. 此时服务实际活跃堆已回落至 180 MiB，但容器观测到的常驻 RSS 停留在 $`180 + 1{,}536 = 1{,}716\ \text{MiB}`$（为活跃堆的 9.53×）；
4. 下一波同规模突发到来时峰值冲至 $`1{,}716 + 250.0 = 1{,}966.0\ \text{MiB}`$（占 cgroup 限额 96.0%）；一旦流量再放大 1.4×（2,800 并发，瞬时堆 350.0 MiB），总需求达 2,066.0 MiB 直接撞穿 2,048 MiB 触发内核 OOMKill，且日志里毫无 Rust panic 栈。

若切换 `tikv-jemallocator` 并启用 `background_thread:true` 与默认 10 s 衰减，突发结束后空闲脏页被后台线程归还 OS，按稳态 15.0% 分配器元数据与缓存开销估算，低峰 RSS 回到 $`180 \times 1.15 = 207.0\ \text{MiB}`$，面对 2,800 并发的 350.0 MiB 突发峰值也仅占 557.0 MiB（限额的 27.2%），彻底消除虚假泄漏 OOM。

![Rust 生产分配器选型决策树：先看目标库与足迹红线](assets/17-allocator-global-alloc/fig-09.svg)

---

## 第 6 章 · Runbook：分配器排障、碎片定界、切换与压测门禁

- [ ] **阻断含已知分配器契约漏洞的依赖版本**：CI 检测到 `mimalloc < 0.1.39`、`bumpalo` 位于 `3.0.0–3.2.0`、`hugepage-rs <= 0.1.1` 或任意分配器类 `RUSTSEC` 通告（阈值 = 0），拦截发布并升级。命令：`cargo audit --deny warnings && cargo tree -i mimalloc -i tikv-jemallocator -i bumpalo`。事故：`RUSTSEC-2022-0094` [[28]](https://rustsec.org/advisories/RUSTSEC-2022-0094.html)、`RUSTSEC-2026-0598` [[29]](https://rustsec.org/advisories/RUSTSEC-2026-0598.html)、`RUSTSEC-2020-0006` [[30]](https://rustsec.org/advisories/RUSTSEC-2020-0006.html)。
- [ ] **核查 `musl` 多线程静态构建是否替换默认分配器**：构建目标含 `*-unknown-linux-musl` 且线程数 > 1 时，审计入口 crate 是否声明 `#[global_allocator]`（遗漏阈值 = 0，除非属单线程 CLI 或 `<= 5 MiB` 极简微虚机）。命令：`rg -n "global_allocator" src/ && cargo metadata --format-version 1 | grep -E "mimalloc|jemallocator"`。事故：`nickb.dev` [[25]](https://nickb.dev/blog/default-musl-allocator-considered-harmful-to-performance/)、Firecracker 边界 [[27]](https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md)。
- [ ] **确认库 crate 未擅自导出 `#[global_allocator]`**：审查所有 workspace 内的 `lib` 目标，库内声明 `#[global_allocator]` 数量阈值 = 0，防止多依赖冲突导致下游链接失败。命令：`rg -n "#\[global_allocator\]" crates/ src/`。机制：第 1.2 节 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_builtin_macros/src/global_allocator.rs)。
- [ ] **诊断 `musl` 或高并发进程 `futex` 锁争用退化**：多核服务 CPU `sys` 态占比 > 20% 或自愿上下文切换 > 50,000 次/s 时，采 10 s 系统调用统计；若 `futex` 耗时占比 > 30% 且火焰图热点指向 `malloc`/`free`，立即评估切换 `mimalloc` 或 `jemalloc`。命令：`strace -f -c -p <PID> -- sleep 10` 与 `perf record -F 99 -g -p <PID> -- sleep 15 && perf report --stdio | head -n 50`。事故：`nickb.dev` [[25]](https://nickb.dev/blog/default-musl-allocator-considered-harmful-to-performance/)。
- [ ] **区分「真内存泄漏」与「分配器碎片留存」**：容器 RSS 持续高于基线 2.0× 且不随流量回落时，先用 `tikv-jemalloc-ctl`（或 `dhat` 预发压测）对照 `stats.allocated` 与 `stats.resident`；若 `resident / allocated > 1.5` 而 `allocated` 稳定，属分配器碎片/衰减留存而非业务泄漏。命令：`cat /proc/<PID>/smaps_rollup` 结合服务暴露的 `jemalloc` `allocated`/`active`/`resident` 指标。事故：Svix [[26]](https://www.svix.com/blog/heap-fragmentation-in-rust-applications/)。
- [ ] **为 `jemalloc` 服务端开启后台回收线程并收敛衰减周期**：线上使用 `tikv-jemallocator` 且服务呈突发波峰特征时，通过环境变量开启后台回收并将脏页衰减从默认 10 s 视内存余量收紧至 2,000–5,000 ms（若 `resident / allocated` 持续 > 1.4 触发调整）。命令：`MALLOC_CONF="background_thread:true,dirty_decay_ms:3000,muzzy_decay_ms:3000" ./target/release/app`。机制：第 4.3 节 [[19]](https://jemalloc.net/jemalloc.3.html)[[20]](https://github.com/jemalloc/jemalloc/blob/dev/TUNING.md)。
- [ ] **为容器内 `glibc` 服务限制 Arena 上限（无法换分配器时）**：宿主机核数 >= 16 而容器内存限额 <= 4 GiB 且出现阶梯式 RSS 时，设置 `MALLOC_ARENA_MAX=2` 或 `4` 并压测 P99 延迟（延迟增幅 < 5.0% 且 RSS 降幅 > 25.0% 即保留）。命令：`MALLOC_ARENA_MAX=2 ./target/release/app`。机制：第 4.2/4.4 节 [[23]](https://man7.org/linux/man-pages/man3/mallopt.3.html)。
- [ ] **线上按需采集 `jemalloc` 堆火焰图定位真泄漏**：确认 `stats.allocated` 随时间单调增长（每小时净增 > 5.0%）时，构建启用 `profiling` 特性并以环境变量开启低频采样（`lg_prof_sample:19` 约每 512 KiB 采样 1 次），导出前后两份 dump 做差值火焰图。命令：`MALLOC_CONF="prof:true,lg_prof_sample:19" ./app` 配合 `jeprof --show_bytes --pdf ./app --base=heap.1.heap heap.2.heap > diff.pdf`。机制：第 4.3 节 [[21]](https://github.com/tikv/jemallocator)。
- [ ] **排查大对象栈溢出与改用 `Box::new_uninit`**：Debug 测试或异步任务频繁出现 `stack overflow` 且结构体体积 > 64 KiB 时，审查 `Box::new(...)` 构造点，替换为 Rust 1.82+ 稳定的 `Box::new_uninit()` 原地初始化。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release | sort -k3 -nr | head -n 40`。机制：第 2.2 节 [[5]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)。
- [ ] **审计跨 FFI 指针释放归属防止混堆破坏**：审查所有 `Box::from_raw`、`Box::into_raw`、`libc::free` 与 `libc::malloc` 调用点，凡 C 侧分配由 Rust 释放或反之的跨分配器混用数量阈值 = 0；统一遵循「谁分配、谁提供 `extern "C" fn free_*` 释放」。命令：`rg -n "(Box::from_raw|Box::into_raw|libc::free|libc::malloc)" src/`。机制：第 1.3/2.1 节 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs)[[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)。
- [ ] **校验自定义 `GlobalAlloc` 与 `Allocator` 实现的无 UB 契约**：凡仓库内手写 `unsafe impl GlobalAlloc` 或 `unsafe impl Allocator`，核查四项必过项（零字节拦截、无 unwind 路径、对齐为 2 的幂校验、`realloc` 按 `min(old, new)` 复制），并通过 Miri 跑通边界单测（错误阈值 = 0）。命令：`cargo +nightly miri test` 与 `rg -n "unsafe\s+impl\s+(GlobalAlloc|Allocator)" src/`。事故：`RUSTSEC-2026-0598` [[29]](https://rustsec.org/advisories/RUSTSEC-2026-0598.html)、`RUSTSEC-2020-0006` [[30]](https://rustsec.org/advisories/RUSTSEC-2020-0006.html)。
- [ ] **复核热路径容器预分配与 `Vec::try_reserve` 不可信输入防 OOM**：解析外部请求体或长度前缀时，直接 `Vec::with_capacity(untrusted_len)` 导致 `rust_oom` 进程 `abort` 的风险点阈值 = 0，统一加业务上限并换 `try_reserve`；百万级批量写入检查是否漏预分配，本地定量复算跑 `python3 calc/17.py`。机制：第 2.3/3.3 节 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs)。

---

## 延伸阅读

本书相邻篇目：

- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：`Drop` 展开顺序、`ManuallyDrop` 与析构期 panic 处理。
- [RS-05｜类型与容器｜Vec、String、slice、str 的内存长相与增长策略](./05-vec-string-slice-memory.md)：`RawVec` 几何倍增、零容量哨兵与 `shrink_to_fit` 行为。
- [RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md)：多线程同步原语与并发争用定位。
- [RS-18｜内存与不安全｜Box、Rc、Arc、Weak 与 COW](./18-box-rc-arc-weak.md)：引用计数堆块布局、原子降计数与 `Cow` 零分配读路径。
- [RS-19｜内存与不安全｜裸指针、内存布局、MaybeUninit 与 Union](./19-unsafe-pointer-layout.md)：`NonNull`、对齐布局与 `MaybeUninit` 未初始化契约。

兄弟书相关篇目：

- [Go 源码长卷 · GS-16 内存分配器](https://zyaochen.github.io/go-source-scroll/16-memory-allocator/)：对照 Go 运行时集成的 `mcache`/`mcentral`/`mheap` 分级分配与扫描式 GC 协同。
- [SRE-Runtime · 04 原生分配器与堆外内存](https://zyaochen.github.io/sre-runtime/04-native-allocators-offheap/)、[19 线上泄漏与死锁 Profiling](https://zyaochen.github.io/sre-runtime/19-online-leak-deadlock-profiling/) 与 [23 C++/Rust 原生服务 SRE](https://zyaochen.github.io/sre-runtime/23-cpp-rust-native-service-sre/)。
- [SRE-System · 03 虚拟内存与 OOM](https://zyaochen.github.io/sre-system/03-virtual-memory-oom/) 与 [13 沙箱与微虚机](https://zyaochen.github.io/sre-system/13-sandbox-microvm/)。

---

## 参考文献

[1] The Rust Project Developers. The Rustonomicon: Allocating Memory (2025) [https://doc.rust-lang.org/nomicon/vec/vec-alloc.html](https://doc.rust-lang.org/nomicon/vec/vec-alloc.html)

[2] sunface. 《Rust 语言圣经》（rust-course）智能指针与内存管理 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[3] The Rust Core Team. Announcing Rust 1.28: Global Allocators (2018) [https://blog.rust-lang.org/2018/08/02/Rust-1.28/](https://blog.rust-lang.org/2018/08/02/Rust-1.28/)

[4] The Rust Release Team. Announcing Rust 1.32.0: jemalloc is removed by default (2019) [https://blog.rust-lang.org/2019/01/17/Rust-1.32.0/](https://blog.rust-lang.org/2019/01/17/Rust-1.32.0/)

[5] The Rust Release Team. Announcing Rust 1.82.0: Box::new_uninit stabilized (2024) [https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)

[6] The Rust Release Team. Announcing Rust 1.100.0: Allocator API (2026) [https://blog.rust-lang.org/2026/11/12/Rust-1.100.0/](https://blog.rust-lang.org/2026/11/12/Rust-1.100.0/)

[7] Alex Crichton. Rust RFC 1974: Global Allocators (2017) [https://rust-lang.github.io/rfcs/1974-global-allocators.html](https://rust-lang.github.io/rfcs/1974-global-allocators.html)

[8] Felix S. Klock II. Rust RFC 1398: Kinds of Allocators (2015) [https://rust-lang.github.io/rfcs/1398-kinds-of-allocators.html](https://rust-lang.github.io/rfcs/1398-kinds-of-allocators.html)

[9] rust-lang/rust. Issue #32838: Tracking issue for allocator_api (2016–2026) [https://github.com/rust-lang/rust/issues/32838](https://github.com/rust-lang/rust/issues/32838)

[10] rust-lang/rust. Pull Request #156882: alloc: stabilise Allocator (2026) [https://github.com/rust-lang/rust/pull/156882](https://github.com/rust-lang/rust/pull/156882)

[11] rust-lang/rust. Issue #45955: System.alloc returns unaligned pointer if align > size (2017) [https://github.com/rust-lang/rust/issues/45955](https://github.com/rust-lang/rust/issues/45955)

[12] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/alloc/global.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/alloc/global.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/alloc/global.rs)

[13] The Rust Project Developers. Rust 1.91.1 Source: library/alloc/src/alloc.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/alloc.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/alloc.rs)

[14] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/alloc.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs)

[15] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/sys/alloc/unix.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/alloc/unix.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/alloc/unix.rs)

[16] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/sys/alloc/windows.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/alloc/windows.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/alloc/windows.rs)

[17] The Rust Project Developers. Rust 1.91.1 Source: library/alloc/src/boxed.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)

[18] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_builtin_macros/src/global_allocator.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_builtin_macros/src/global_allocator.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_builtin_macros/src/global_allocator.rs)

[19] Jason Evans & jemalloc Developers. jemalloc(3) Manual Page: Configuration and Tuning (2024) [https://jemalloc.net/jemalloc.3.html](https://jemalloc.net/jemalloc.3.html)

[20] jemalloc Developers. jemalloc TUNING.md: Performance Fine Tuning (2024) [https://github.com/jemalloc/jemalloc/blob/dev/TUNING.md](https://github.com/jemalloc/jemalloc/blob/dev/TUNING.md)

[21] TiKV Project. tikv-jemallocator: Rust GlobalAlloc Bindings and mallctl Introspection (2025) [https://github.com/tikv/jemallocator](https://github.com/tikv/jemallocator)

[22] Daan Leijen & Microsoft Research. mimalloc: A Compact General Purpose Allocator with Free List Sharding (2026) [https://github.com/microsoft/mimalloc](https://github.com/microsoft/mimalloc)

[23] Michael Kerrisk. Linux Programmer's Manual: mallopt(3) — M_ARENA_MAX and M_ARENA_TEST (2024) [https://man7.org/linux/man-pages/man3/mallopt.3.html](https://man7.org/linux/man-pages/man3/mallopt.3.html)

[24] Jesse Howarth (Discord Engineering). Why Discord is switching from Go to Rust (2020) [https://discord.com/blog/why-discord-is-switching-from-go-to-rust](https://discord.com/blog/why-discord-is-switching-from-go-to-rust)

[25] Nick Babcock. Default musl allocator considered harmful (to performance) (2025) [https://nickb.dev/blog/default-musl-allocator-considered-harmful-to-performance/](https://nickb.dev/blog/default-musl-allocator-considered-harmful-to-performance/)

[26] Owen Nelson (Svix). Spotting and Avoiding Heap Fragmentation in Rust Applications (2023) [https://www.svix.com/blog/heap-fragmentation-in-rust-applications/](https://www.svix.com/blog/heap-fragmentation-in-rust-applications/)

[27] AWS Firecracker Team. Firecracker Specification: Memory and Boot Overhead Guarantees (2025) [https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md](https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md)

[28] RustSec Advisory Database. RUSTSEC-2022-0094: mimalloc Can Allocate Memory with Bad Alignment (2024) [https://rustsec.org/advisories/RUSTSEC-2022-0094.html](https://rustsec.org/advisories/RUSTSEC-2022-0094.html)

[29] RustSec Advisory Database. RUSTSEC-2026-0598: hugepage_rs::alloc zero-sized layout UB (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0598.html](https://rustsec.org/advisories/RUSTSEC-2026-0598.html)

[30] RustSec Advisory Database. RUSTSEC-2020-0006: bumpalo Flaw in realloc allows reading unknown memory (CVE-2020-35861) (2020) [https://rustsec.org/advisories/RUSTSEC-2020-0006.html](https://rustsec.org/advisories/RUSTSEC-2020-0006.html)

---

上一篇：[RS-16｜并发与同步｜线程局部存储与 thread_local](./16-thread-tls-localkey.md) · [目录](./README.md) · 下一篇：[RS-18｜内存与不安全｜Box、Rc、Arc、Weak 与 COW](./18-box-rc-arc-weak.md)
