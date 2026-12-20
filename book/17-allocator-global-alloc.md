# RS-17｜内存与不安全｜GlobalAlloc、Box 与 jemalloc/mimalloc 替换

> **一句话**：Rust 不自带垃圾回收器，而是将堆内存契约切为两层——进程级以 `#[global_allocator]` 与 `GlobalAlloc` 把 `__rust_alloc` 静态绑定至系统堆、`jemalloc` 或 `mimalloc`，容器级在 Rust 1.91.1 的 Nightly `allocator_api`（并在 Rust 1.100 稳定核心 MVP）中经 `Box<T, A>` 与 `Vec<T, A>` 实现有状态分配器注入。
>
> 🎯 **这篇文档解决什么问题**：
> - 将多线程 Rust 服务静态编译为 `x86_64-unknown-linux-musl` 后吞吐倒退，6 核实测慢 6.94×、48 核退化 691.7×；
> - Axum/Tokio 服务并无真正内存泄漏，容器 RSS 却呈「阶梯状」只升不降直至触顶 OOMKill；
> - 封装 `GlobalAlloc` 或在 Windows / FFI 边界使用超对齐 `Layout` 时，踩中零字节 UB、对齐违约或混堆破坏；
> - 面对「要不要换 `jemalloc` 或 `mimalloc`」争论，缺少对 Arena 数量、页归还曲线与微虚机内存上限的定量边界。
>
> 使用方式：第 1 章剖析 `Layout`、`GlobalAlloc` 与符号链接；第 2 章解剖 `Box<T, A>` 与 OOM 路径；第 3 章梳理 RFC 1398 到 Rust 1.100 的 `Allocator` 演进；第 4 章横向对照四大分配器；第 5 章复盘公开事故与碎片推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **Rust 1.28 稳定全局挂钩、1.32 回归系统堆，将约 300 KB 分配器税交还用户**：Rust 1.0 在 Unix 默认捆绑 `jemalloc`，每份二进制多出约 300 KB 且与 Windows MSVC 割裂 [[4]](https://blog.rust-lang.org/2019/01/17/Rust-1.32.0/)。经 RFC 1974，Rust 1.28 稳定 `GlobalAlloc` 与 `#[global_allocator]` [[3]](https://blog.rust-lang.org/2018/08/02/Rust-1.28/)[[7]](https://rust-lang.github.io/rfcs/1974-global-allocators.html)，Rust 1.32 默认切回 `std::alloc::System`；Rust 1.91.1 的宏展开器直接导出 `__rust_alloc` 等四符号消除多余跳转 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_builtin_macros/src/global_allocator.rs)。
- **`GlobalAlloc` 禁零字节且禁展开，`System` 在 Unix/Windows 各藏对齐补丁**：`GlobalAlloc::alloc` 传入 0 B 或展开均属 UB [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/alloc/global.rs)。为堵住 `#45955` 小块对齐不足，Unix `System` 仅在 `align <= MIN_ALIGN`（64 位 16 B）且 `align <= size` 时调 `libc::malloc`，否则走 `posix_memalign` [[11]](https://github.com/rust-lang/rust/issues/45955)[[15]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/alloc/unix.rs)；Windows 超对齐多申请 `align` 字节前置 8 B `Header(*mut u8)`，64 B 结构按 64 B 对齐实占 128 B（+100.0%） [[16]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/alloc/windows.rs)。
- **`Box<T, A>` 享 `owned_box` 编译特权，ZST 零分配且 OOM 默认 `abort`**：64 位下默认零大小 `Global` 使 `Box<u64>` 与 `Option<Box<u64>>` 同为 8 B；ZST 返 `NonNull::dangling()` 跳过堆调用 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)[[1]](https://doc.rust-lang.org/nomicon/vec/vec-alloc.html)。Rust 1.82 稳定 `Box::new_uninit` [[5]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)；OOM 经 `handle_alloc_error` 进 `rust_oom` 打印 stderr 后直接 `process::abort()` 防重入死锁 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs)。
- **`Allocator` 历经十年于 Rust 1.100 稳定核心 MVP，带状态注入有显式字节税**：Rust 1.91.1 源码中 `allocator_api`（`#32838`）仍为 Nightly [[9]](https://github.com/rust-lang/rust/issues/32838)；2026 年 9 月 PR `#156882` 合入并在 Rust 1.100（2026-11）稳定 `Allocator`、`Global`、`System` 与 `Vec<T, A>` / `Box<T, A>` [[6]](https://blog.rust-lang.org/2026/11/12/Rust-1.100.0/)[[10]](https://github.com/rust-lang/rust/pull/156882)。100 万个 `Box<u64>` 附带 8 B `&Bump` 令指针本身从 7.6 MiB 增至 15.3 MiB（+100.0%）。
- **替换分配器取决于目标库、并发度与足迹红线**：静态多线程 `musl` 受全局锁 `futex` 争用拖累（6 核慢 6.94×、48 核 691.7×） [[25]](https://nickb.dev/blog/default-musl-allocator-considered-harmful-to-performance/)，换 `mimalloc`（`>= 0.1.39` 避开 `RUSTSEC-2022-0094`） [[28]](https://rustsec.org/advisories/RUSTSEC-2022-0094.html) 或 `tikv-jemallocator` 收效直接；长周期 `glibc` 服务现阶梯 RSS 时换 `jemalloc` 开 `background_thread:true` 稳水位 [[26]](https://www.svix.com/blog/heap-fragmentation-in-rust-applications/)[[20]](https://github.com/jemalloc/jemalloc/blob/dev/TUNING.md)；但要求单进程 `<= 5 MiB` 的微虚机（如 Firecracker）保留系统 `musl` [[27]](https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md)。

沿着「结构、时序、成本、演进」四维，本篇落在内存与分配器层：拆解 `Layout`、`GlobalAlloc`、`Box<T, A>` 与 `Allocator` 结构与链接时序，以 `calc/17.py` 复算对齐税、扩容复制、Arena 缩放与碎片留存成本，并串起 Rust 1.0 至 1.91.1 及 1.100 演进（阅读地图对照 Rustonomicon [[1]](https://doc.rust-lang.org/nomicon/vec/vec-alloc.html) 与《Rust 语言圣经》[[2]](https://github.com/sunface/rust-course)，细节均以 Rust 1.91.1 源码及一手文档核实）。边界：`Drop` 归 [RS-03](./03-drop-raii-destructors.md)，`Vec` 增长归 [RS-05](./05-vec-string-slice-memory.md)，`Rc`/`Arc`/`Cow` 归 [RS-18](./18-box-rc-arc-weak.md)，裸指针与 `MaybeUninit` 归 [RS-19](./19-unsafe-pointer-layout.md)，Go 分配器对照见 [GS-16](https://zyaochen.github.io/go-source-scroll/16-memory-allocator/)，线上原生分配器与虚拟内存见 [SRE-Runtime 04](https://zyaochen.github.io/sre-runtime/04-native-allocators-offheap/) 与 [SRE-System 03](https://zyaochen.github.io/sre-system/03-virtual-memory-oom/)。

![Rust 分配器十年演进：从默认 jemalloc 到 Allocator 稳定](assets/17-allocator-global-alloc/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `#[global_allocator]` 如何拦截堆分配，跨平台对齐有哪些暗坑 | `Layout`、`GlobalAlloc`、`__rust_alloc` 符号、Unix/Windows 对齐补丁 | `nm`、`miri` |
| 第 2 章 | `Box<T>` 凭什么零额外开销，ZST 与 OOM 各自走哪条路径 | `owned_box`、`Unique<T>`、niche、`exchange_malloc`、`rust_oom` | `-Zprint-type-sizes` |
| 第 3 章 | `allocator_api` 为何等了十年，带状态注入带来多少体积税 | `Allocator` 六方法、`NonNull<[u8]>`、1.91.1 Nightly → 1.100 MVP | `cargo bench`、`calc/17.py` |
| 第 4 章 | 四大分配器底层差在哪，如何按核心与足迹量化选型 | Arena 分片、`M_ARENA_MAX`、`dirty_decay_ms`、页级三空闲链表 | `strace -c`、`jeprof` |
| 第 5 章 | 开源与生产踩过哪些分配器事故，何时反而不换更好 | Discord GC、`musl` 锁崩塌、Firecracker 反例、Svix 碎片、RustSec | `cargo audit`、`dhat` |
| 第 6 章 | 值班碰到 RSS 阶梯攀升、musl 慢或 OOM 怎么定界与设门禁 | 12 项量化核查与运行期门禁 | `smaps_rollup`、`MALLOC_CONF` |

---

## 第 1 章 · `GlobalAlloc` 契约与 `#[global_allocator]` 链接机制

Rust 将堆分配契约收拢进类型系统与编译器内部符号协议：所有标准库堆容器通过 `Layout` 描述精确尺寸与对齐，经 `GlobalAlloc` 在链接期一次性静态绑定唯一实现，绕开 `LD_PRELOAD` 劫持顺序风险。

### 1.1 `Layout` 合法性不变量与 `GlobalAlloc` 四方法契约

`core::alloc::Layout`（`library/core/src/alloc/layout.rs`，Rust 1.91.1）只存 `size: usize` 与非零 2 的幂 `align: Alignment`。`Layout::from_size_align` 强制三条不变量：对齐非零、对齐为 2 的幂、且 `size` 向上取整至 `align` 倍数后不超过 `isize::MAX`——即 `max_size_for_align(align) = (isize::MAX as usize + 1) - align`。卡在 `isize::MAX` 源于指针算术 `ptr::offset` 对应 LLVM 有符号 `GEP inbounds`，跨过有符号上限会导致偏移溢出 [[1]](https://doc.rust-lang.org/nomicon/vec/vec-alloc.html)。由 `calc/17.py` 复算 64 位常见对齐上界：

| 对齐 `align` | 最大合法 `size`（十进制） | 十六进制表示 | 说明 |
|---:|---:|---|---|
| 1 B | 9,223,372,036,854,775,807 B | `0x7fffffffffffffff` | 等价于 `isize::MAX` |
| 8 B | 9,223,372,036,854,775,800 B | `0x7ffffffffffffff8` | 64 位字长对齐 |
| 16 B | 9,223,372,036,854,775,792 B | `0x7ffffffffffffff0` | x86_64 / aarch64 `MIN_ALIGN` |
| 64 B | 9,223,372,036,854,775,744 B | `0x7fffffffffffffc0` | 常见缓存行对齐 |
| 4,096 B | 9,223,372,036,854,771,712 B | `0x7ffffffffffff000` | 4 KiB 页对齐（$`2^{63} - 4{,}096`$ B） |

迈过 `Layout` 后，进程级接口为 Rust 1.28 稳定的 `unsafe trait GlobalAlloc` [[3]](https://blog.rust-lang.org/2018/08/02/Rust-1.28/)[[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/alloc/global.rs)：

```rust
// library/core/src/alloc/global.rs (Rust 1.91.1 精简)
pub unsafe trait GlobalAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8;
    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout);
    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 { /* alloc + write_bytes(0) */ }
    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        /* alloc(new) + copy_nonoverlapping(min(old, new)) + dealloc(old) */
    }
}
```

四个方法中 `alloc` 与 `dealloc` 为必填，但整个 trait 附带四条硬性 UB 边界 [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/alloc/global.rs)：

1. **禁止零字节调用**：`alloc`/`alloc_zeroed` 要求 `layout.size() > 0`，`realloc` 要求 `new_size > 0`。底层 C 分配器对 `malloc(0)` 语义分叉（`jemalloc` 禁 0 字节，部分 libc 返 `null` 会被误判 OOM），因此上层 `alloc::Global::alloc_impl` 前置拦截 0 B 并返回 `layout.dangling()` [[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/alloc.rs)。未拦 0 B 的安全包装直接构成 UB（第 5.4 节 `RUSTSEC-2026-0598`） [[29]](https://rustsec.org/advisories/RUSTSEC-2026-0598.html)。
2. **禁止分配器内展开（unwind）**：`__rust_alloc` 等四符号全标 `#[rustc_nounwind]` [[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/alloc.rs)，分配器内 panic 展开直接 UB；同时分配器内不可调用可能二次分配的函数（如 `println!` 扩容）以防递归死锁。
3. **释放布局一致与旧指针失效**：`dealloc`/`realloc` 需传与分配一致的 `layout`；`realloc` 返非空后即便原地扩容，旧 `ptr` 来源立即失效。
4. **优化器有权消除或栈提升分配**：文档明示 LLVM 可删除无逃逸堆分配或提升至栈上，不可把「自定义分配器计数增长」作为 `unsafe` 健全性前提。

![Layout 不变量与 GlobalAlloc 四方法契约剖面](assets/17-allocator-global-alloc/fig-02.svg)

### 1.2 `#[global_allocator]` 宏展开与 `__rust_alloc` / `__rdl_alloc` 符号分流

声明 `#[global_allocator] static GLOBAL: MyAlloc = MyAlloc;` 在编译与链接期静态改写符号，零运行时虚表开销。按 Rust 1.91.1 的 `compiler/rustc_builtin_macros/src/global_allocator.rs` [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_builtin_macros/src/global_allocator.rs) 与 `compiler/rustc_codegen_llvm/src/allocator.rs` 分叉为两条链路：

- **存在 `#[global_allocator]`**：属性宏保留原 `static`，生成匿名 `const _: () = { ... };`，内含四个 `#[rustc_std_internal_symbol]` 函数 `__rust_alloc`、`__rust_dealloc`、`__rust_realloc`、`__rust_alloc_zeroed`，还原 `Layout` 后直调 `GlobalAlloc::<method>(&GLOBAL, ...)`（Rust 1.91.1 已不再绕经旧 `__rg_alloc` 跳板，仅 OOM 保留 `__rg_oom`）。
- **未声明 `#[global_allocator]`**：`rustc_codegen_llvm/src/allocator.rs` 见 `AllocatorKind::Default`，合成四个带 `LLVMSetTailCall` 的尾调用包装，将 `__rust_*` 转发至 `library/std/src/alloc.rs::__default_lib_allocator` 的 `__rdl_alloc` 等符号并落入 `std::alloc::System` [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs)。

```rust
// library/alloc/src/alloc.rs (Rust 1.91.1 节选)
unsafe extern "Rust" {
    #[rustc_allocator] #[rustc_nounwind] #[rustc_std_internal_symbol]
    fn __rust_alloc(size: usize, align: usize) -> *mut u8;
    #[rustc_deallocator] #[rustc_nounwind] #[rustc_std_internal_symbol]
    fn __rust_dealloc(ptr: *mut u8, size: usize, align: usize);
    #[rustc_nounwind] #[rustc_std_internal_symbol]
    fn __rust_no_alloc_shim_is_unstable_v2(); // 防稳定代码绕过编译器垫片
}
```

整棵依赖树至多允许一个 `#[global_allocator]`，否则同名内部符号触发链接冲突（因此库 crate 不放全局分配器）；且 `#[rustc_allocator]` 属性赋予 LLVM 类 `malloc` 的 `noalias` 语义与死分配消除资格。

![global_allocator 符号链接路径：从 Box::new 到 OS 堆](assets/17-allocator-global-alloc/fig-03.svg)

### 1.3 `std::alloc::System` 的跨平台对齐暗礁：Unix `posix_memalign` 与 Windows `Header`

`library/std/src/sys/alloc/mod.rs` 按架构设定最小对齐 `MIN_ALIGN`：64 位主流架构（`x86_64`/`aarch64`/`riscv64`）为 16 B，32 位为 8 B，部分嵌入式目标为 4 B。

Unix 平台（`library/std/src/sys/alloc/unix.rs`）中，`System::alloc` 走 `libc::malloc` 快路径的条件同时检查 `layout.align() <= MIN_ALIGN && layout.align() <= layout.size()` [[15]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/alloc/unix.rs)。附加 `align <= size` 源于 `rust-lang/rust#45955` [[11]](https://github.com/rust-lang/rust/issues/45955)：当底层是 `jemalloc` 等遵循 C11 宽松条款的 malloc 时，请求 `Layout::from_size_align(8, 16)` 调 `malloc(8)` 会落入 8 B 槽而返回仅 8 B 对齐指针（`addr % 16 == 8`）。不满足快路径时一律改走 `libc::posix_memalign`（对齐取 `align.max(size_of::<usize>())`，Apple 目标额外拦截 `align > (1 << 31)` 防旧 macOS 10.14 / iOS 13.3 返未对齐地址）。

Windows 平台（`library/std/src/sys/alloc/windows.rs`）底层 `HeapAlloc` 不支持指定对齐，仅保证 `MIN_ALIGN`（16 B） [[16]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/alloc/windows.rs)。一旦 `layout.align() > MIN_ALIGN`，`System` 申请 `total = layout.align() + layout.size()` 字节，向前对齐偏移 `offset = align - (ptr.addr() & (align - 1))`，并在 `aligned` 紧前方写入 8 B `Header(*mut u8)` 保存原始 `ptr` 供 `HeapFree` 回读。由 `calc/17.py` 复算 Windows 超对齐空间税：

| 请求场景（`size`, `align`） | 请求字节 | Windows `System` 实占 | 额外偏移税 | 空间放大率 |
|---|---:|---:|---:|---:|
| 缓存行对齐结构（64 B, 64 B） | 64 B | 128 B | +64 B | +100.0% |
| SIMD 缓冲（256 B, 64 B） | 256 B | 320 B | +64 B | +25.0% |
| 页对齐轻量头（64 B, 4,096 B） | 64 B | 4,160 B | +4,096 B | +6,400.0% |
| 页对齐 Slab 元块（1,024 B, 4,096 B） | 1,024 B | 5,120 B | +4,096 B | +400.0% |
| 整页对齐块（4,096 B, 4,096 B） | 4,096 B | 8,192 B | +4,096 B | +100.0% |

正因超对齐路径返回的并非 `HeapAlloc` 原始首址，文档明确指出不可将 `System` 分配的指针直接交原生 `HeapFree`/`free` 释放 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs)。

---

## 第 2 章 · `Box<T, A>` 实现解剖：唯一所有权、ZST 零分配与 OOM 路径

`Box<T>` 看似极薄，却是标准库享有编译器特权最多的堆指针：支持解引用按值移出、`#[fundamental]` 孤儿豁免与独立 `exchange_malloc` 语言项。

### 2.1 `Box<T, A>(Unique<T>, A)` 的编译器特权与析构顺序

Rust 1.91.1 的 `library/alloc/src/boxed.rs` 定义如下 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)：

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

四层机制叠加决定其行为：

- **`Unique<T>` 独占与空位优化**：`Unique<T>` 透明包装 `NonNull<T>` + `PhantomData<T>`。非空不变量使 64 位下 `Box<u64>` 与 `Option<Box<u64>>` 同占 8 B（`Global` 为 0 B ZST），`Box<[u8]>` / `Box<dyn Any>` 为 16 B 胖指针；同时 `Unique<T>` 携带等同 `&mut T` 的 `noalias` 契约，故不可把纯 C 拥有的 `T*` 声明为 `Box<T>` 跨 FFI 传入以免触发别名 UB 或错误释放 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)。
- **`#[lang = "owned_box"]` 两阶段析构与按值移出**：编译器允许 `*boxed` 直接把值搬出堆，并在离开作用域时先插桩析构堆内 `T`，再运行 `Box::drop` 归还堆块。
- **`#[may_dangle]` 放行借用析构**：`unsafe impl<#[may_dangle] T: ?Sized, A: Allocator> Drop for Box<T, A>` 向 dropck 声明 `Box::drop` 仅读布局并 `deallocate`，不解引用已析构的 `T`。多所有权共享与引用计数堆块见 [RS-18](./18-box-rc-arc-weak.md)。

![Box<T, A> 栈布局与 Windows 超对齐 Header 内存剖面](assets/17-allocator-global-alloc/fig-04.svg)

### 2.2 `exchange_malloc`、`Box::new_uninit` 与 ZST 零分配

`Box::new(x)` 经内置 intrinsic `box_new` 降级到 `#[lang = "exchange_malloc"]`（`library/alloc/src/alloc.rs`），内部调用 `Global.allocate(layout)`，失败则进 `handle_alloc_error(layout)` [[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/alloc.rs)。两个高频细节值得留意：

1. **ZST 完全零堆分配**：`size == 0` 时 `Global.allocate` 返回 `layout.dangling()`（数值等于 `align` 的非空悬垂指针），全程不调 `GlobalAlloc::alloc`；`Box::drop` 检查 `layout.size() != 0` 后同样跳过 `deallocate` [[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/alloc.rs)[[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)。
2. **大对象栈溢出与 `Box::new_uninit`**：Debug 模式下 `Box::new([0u8; 4_194_304])` 常先在栈上构造 4 MiB 数组再拷入堆，易击穿默认线程栈。Rust 1.82 稳定的 `Box::new_uninit()` 与 `Box::<[T]>::new_uninit_slice(len)` 允许先分配堆块再原地写入并 `assume_init()` 消除栈副本 [[5]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)；Rust 1.91.1 的 `Box::default()` 源码已改用此写法（`Box::new_zeroed()` 仍处 Nightly `#129396`） [[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)。

### 2.3 `handle_alloc_error`、`rust_oom` 与 OOM 策略

不可失败 API 遭遇分配返回 `null` 时，经 `handle_alloc_error` 路由至 `std` 的 `#[alloc_error_handler] pub fn rust_oom(layout: Layout) -> !`（`library/std/src/alloc.rs`） [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs)：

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
pub fn rust_oom(layout: Layout) -> ! { /* 调 hook 后无条件 crate::process::abort() */ }
```

默认 `abort()` 而非 `panic!` 栈展开的原因在于避免重入：标准 panic 路径的回溯格式化、`Box<dyn Any>` 载荷与用户 `panic_hook` 均可能触发二次堆分配，在堆枯竭时诱发死锁 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs)[[1]](https://doc.rust-lang.org/nomicon/vec/vec-alloc.html)。因此 `std` 默认无分配打印 stderr 后直接 `SIGABRT`（`#![no_std]` 走 `__rdl_oom`）。解析外部不可信长度时应改用 `Vec::try_reserve` 转为可恢复错误。

![Box 生命周期、ZST 零分配与 OOM 处理状态机](assets/17-allocator-global-alloc/fig-05.svg)

---

## 第 3 章 · 从 `GlobalAlloc` 到 `Allocator` Trait：RFC 1398 十年演进与按容器分配

`GlobalAlloc` 只能整进程切换单例，无法支持「单 HTTP 请求全落局部 Bump Arena、请求结束整块归零」或「队列独占大页内存池」。为此 RFC 1398 启动了容器级 `Allocator` 抽象 [[8]](https://rust-lang.github.io/rfcs/1398-kinds-of-allocators.html)。

### 3.1 `GlobalAlloc` 的结构局限与 `Allocator` 六方法设计

对比 `library/core/src/alloc/global.rs` 与 `mod.rs`（Rust 1.91.1），`Allocator` 在四处做了结构重写 [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/alloc/global.rs)[[8]](https://rust-lang.github.io/rfcs/1398-kinds-of-allocators.html)：

| 对比维度 | `GlobalAlloc`（Rust 1.28 稳定） | `Allocator`（1.91.1 Nightly / 1.100 稳定核心） |
|---|---|---|
| 作用域与状态 | 整进程唯一 `static`，无容器级状态 | 泛型参数 `A` 随容器携带（ZST / `&Bump` / 句柄） |
| 返回值 | `*mut u8`（丢弃实际向上取整长度） | `Result<NonNull<[u8]>, AllocError>`（含真实可用字节） |
| 零字节请求 | 直接构成 UB，调用方前置拦截 | 合法，返回对齐悬垂非空切片 |
| 变长接口 | `realloc(ptr, old_layout, new_size)`（对齐锁死） | `grow` / `grow_zeroed` / `shrink`（支持改对齐） |
| 指针归属 | 隐式绑定全局单例 | 显式绑定分配器实例寿命，跨分配器释放即 UB |

返回 `NonNull<[u8]>` 切片胖指针让 `Vec` 可直接吸收底层尺寸类多出的尾字节；`grow`/`shrink` 允许变对齐的同时也提高了实现复杂度（如 `static-alloc` 曾因 `shrink` 增大对齐返回旧首址引发内存破坏）。

### 3.2 Rust 1.91.1 Nightly `#32838` 到 Rust 1.100 稳定化演进与留白

- **本书源码基线（Rust 1.91.1，2025-11）**：`library/core/src/alloc/mod.rs` 中 `Allocator`、`AllocError`、`Global` 与 `Box<T, A>` / `Vec<T, A>` 第二泛型参数仍标 `#[unstable(feature = "allocator_api", issue = "32838")]` [[9]](https://github.com/rust-lang/rust/issues/32838)。此前稳定版工程主要经 `allocator-api2` 或 `bumpalo::collections::Vec` 落地。
- **核心稳定里程碑（Rust 1.100，2026-11）**：经过 `rust-lang/wg-allocators` 十年打磨，2026 年 9 月 23 日 PR `#156882`（`alloc: stabilise Allocator`）合并并关闭 `#32838` [[10]](https://github.com/rust-lang/rust/pull/156882)，随 Rust 1.100.0（2026-11-12）稳定 `Allocator`、`Global`、`System` 以及 `Vec<T, A>`、`Box<T, A>` 的 `new_in`/`with_capacity_in`/`from_raw_parts_in` 等核心接口 [[6]](https://blog.rust-lang.org/2026/11/12/Rust-1.100.0/)。
- **留白**：`HashMap`、`BTreeMap`、`VecDeque`、`String` 尚未稳定自定义分配器支持；涉及分配器移动与克隆健全性的 `Box::pin_in`、`Box::into_pin`（自定义分配器）与 `Arc` 泛化 `Clone` 留待后续推进 [[6]](https://blog.rust-lang.org/2026/11/12/Rust-1.100.0/)。

![Allocator 注入把堆归属从全局单例拆分为显式域边界](assets/17-allocator-global-alloc/fig-06.svg)

### 3.3 分配器注入的体积与吞吐算术

在 64 位下，`Global` 为 0 B，但一旦 `A` 变为 8 B 的 `&Bump`，每个容器头部多出一个机器字。按 `calc/17.py` 复算：

| 类型 | 64 位栈占用 | 相对 `Global` 增量 | 100 万个实例指针总占用 |
|---|---:|---:|---:|
| `Box<u64, Global>` / `Option<Box<u64>>` | 8 B | 基线（含空位优化） | 7.6 MiB |
| `Box<[u8], Global>` / `Box<dyn Any>` | 16 B | +100.0%（胖指针） | 15.3 MiB |
| `Box<u64, &Bump>` | 16 B | +100.0% | 15.3 MiB |
| `Vec<u64, Global>` / `Vec<u64, &Bump>` | 24 B / 32 B | +33.3% | 22.9 MiB / 30.5 MiB |

百万级细粒度节点逐个用 `Box<Node, &Bump>` 会额外消耗 +7.6 MiB 重复存 `&Bump`；更合理的是把分配器句柄留在少量聚合 `Vec<Node, &Bump>` 或直接借用 Arena 产出的 `&'a mut Node`。

再看 $`N = 10{,}000{,}000`$ 次 `Vec::push` 对分配器的压力。Rust 1.91.1 `library/alloc/src/raw_vec/mod.rs` 的 `min_non_zero_cap(size)` 对 1 B 元素取初容 8、对 `<= 1024` B 取 4，随后几何倍增（详见 [RS-05](./05-vec-string-slice-memory.md)）。由 `calc/17.py` 复算：

| 场景（$`N = 10{,}000{,}000`$ 次 `push`） | 分配器调用次数 | 最终容量 | 最终堆占用 | 精确载荷 | 累计 `realloc` 搬运 | 尾部闲置 |
|---|---:|---:|---:|---:|---:|---:|
| `Vec::<u64>::new()`（初容 4） | 23 次（1 `alloc` + 22 `realloc`） | 16,777,216 | 128.0 MiB | 76.3 MiB | 128.0 MiB | 40.4% |
| `Vec::<u64>::with_capacity(10_000_000)` | 1 次（0 `realloc`） | 10,000,000 | 76.3 MiB | 76.3 MiB | 0.0 MiB | 0.0% |
| `Vec::<u8>::new()`（初容 8） | 22 次（1 `alloc` + 21 `realloc`） | 16,777,216 | 16.0 MiB | 9.5 MiB | 16.0 MiB | 40.4% |
| `Vec::<u8>::with_capacity(10_000_000)` | 1 次（0 `realloc`） | 10,000,000 | 9.5 MiB | 9.5 MiB | 0.0 MiB | 0.0% |

未预估容量使 `Vec<u64>` 多付出 22 次 `realloc`、128.0 MiB 搬运与 51.7 MiB（40.4%）尾部空置。减少分配与预估容量永远排在更换分配器之前。

---

## 第 4 章 · `glibc`、`musl`、`jemalloc` 与 `mimalloc`：底层架构与替换权衡

业务侧削减冗余分配后，高并发下的真实代价集中在用户态分配器的三组矛盾：锁争用、跨线程释放碎片留存与空闲页归还 OS 时机。

### 4.1 为什么 Rust 1.32 放弃默认 `jemalloc`

Rust 1.0 在 Unix 默认捆绑 `jemalloc` 是早期类 Erlang 重运行时的遗留。随着重运行时被剔除，捆绑策略暴露三项代价 [[4]](https://blog.rust-lang.org/2019/01/17/Rust-1.32.0/)[[7]](https://rust-lang.github.io/rfcs/1974-global-allocators.html)：每份二进制固定膨胀约 300 KB；Windows MSVC 早已使用系统 `HeapAlloc` 导致跨平台语义割裂；Rust 动态库嵌入 C/C++ 主进程时自带第二套堆干扰观测与配额。因而 Rust 1.28 先稳定 `#[global_allocator]`，Rust 1.32 随即切回 `System`，将替换权交还用户。

### 4.2 `glibc ptmalloc2` 与 `musl mallocng`：系统堆的两极取舍

- **`glibc ptmalloc2`（Linux GNU 默认）**：为降低主堆（`brk`）争用，多线程时创建非主 Arena（64 位每段默认预留 64 MiB 虚拟空间，上限受 `mallopt(3)` 的 `M_ARENA_MAX`/`M_ARENA_TEST` 控制，64 位默认达 $`8 \times \text{CPU}`$），线程前挂 `tcache` [[23]](https://man7.org/linux/man-pages/man3/mallopt.3.html)。缺陷在于被动归还：主堆仅最高址尾部释放后才能缩 `brk`，非主 Arena 高址一旦被少量长寿对象钉住，下方大量空洞就会留存为「阶梯式 RSS」，除非调 `malloc_trim(0)` 或压缩 `MALLOC_ARENA_MAX`。
- **`musl mallocng`（Alpine / 静态构建默认）**：`musl` 1.2.1 换装 `mallocng` 后依然优先极小体积、硬化与低碎片，但多线程共享锁粒度粗，高核高并发分配频繁陷于内核 `futex` 阻塞 [[25]](https://nickb.dev/blog/default-musl-allocator-considered-harmful-to-performance/)。反之在极简单进程微虚机（如 AWS Firecracker VMM，静态链接 `musl` 且 CI 门禁锁死 1 vCPU / 128 MiB 规格下 VMM 线程开销 `<= 5 MiB`）中，系统 `musl` 恰能守住极低内存红线 [[27]](https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md)。

### 4.3 `jemalloc` 与 `mimalloc`：分片、衰减与无锁远端回收

Rust 生态两套主力替换分别为 `tikv-jemallocator`（配套 `tikv-jemalloc-ctl` 查 `mallctl` 指标） [[21]](https://github.com/tikv/jemallocator) 与微软开源 `mimalloc` [[22]](https://github.com/microsoft/mimalloc)：

- **`jemalloc`（5.3 系列）**：严格尺寸类 + 页级 Extent 管理抑制作业碎片。官方 `jemalloc(3)` 手册默认：`opt.narenas` 为 $`4 \times \text{CPU}`$（单核为 1）；`opt.tcache_max` 为 32 KiB（$`2^{15}`$ B）；超过 `opt.oversize_threshold`（8 MiB）的超大分配走独立 Arena 防污染小页；空闲脏页按 `opt.dirty_decay_ms`（默认 10 s）经 S 形衰减曲线调 `madvise(..., MADV_FREE)` 转 muzzy 页并归还 OS [[19]](https://jemalloc.net/jemalloc.3.html)。官方 `TUNING.md` 推荐允许后台线程的服务端开启 `background_thread:true`，将 purge 从应用线程剥离以稳尾延迟并避免空闲期迟迟不还页，同时可开 `prof:true` 跑线上 `jeprof` 采样 [[20]](https://github.com/jemalloc/jemalloc/blob/dev/TUNING.md)。
- **`mimalloc`（v2 / v3 系列）**：核心约 10k–12k LOC，仅需基础 C 编译器即可跨 Linux/macOS/Windows 快速构建 [[22]](https://github.com/microsoft/mimalloc)。其「页级三空闲链表」将每页绑定到线程堆：本地分配读无锁 `free`、同线程释放进 `local_free`、跨线程释放经单条原子 CAS 挂进目标页专属 `thread_free` 并在本地链表耗尽时整批回收。高频跨线程小对象与 `musl` 替换延迟极低；仅在某 Worker 长期彻底空闲时远端链表采集略有延迟。

![四大主流分配器五维对照：锁模型、页归还与代价取舍](assets/17-allocator-global-alloc/fig-07.svg)

### 4.4 多核 Arena 缩放算术与条件替换惯例

由 `calc/17.py` 复算 64 位 Linux 下 `glibc`（$`8 \times \text{CPU}`$，非主段 64 MiB）与 `jemalloc`（单核 1、多核 $`4 \times \text{CPU}`$）的 Arena 缩放：

| 可见 CPU 核数 | `glibc` 默认 Arena 上限 | `glibc` 非主虚拟段上限 | `jemalloc` 默认 Arena 数 | 容器治理建议 |
|---:|---:|---:|---:|---|
| 1 核 | 8 个 | 448 MiB | 1 个 | 单核无需多 Arena |
| 4 核 | 32 个 | 1,984 MiB | 16 个 | 核对容器 cgroup CPU 配额 |
| 8 核 | 64 个 | 4,032 MiB | 32 个 | `glibc` 试 `MALLOC_ARENA_MAX=2` 或换 `jemalloc` |
| 16 核 | 128 个 | 8,128 MiB | 64 个 | `jemalloc` 开 `background_thread:true` |
| 64 核 | 512 个 | 32,704 MiB | 256 个 | 显式压低 `narenas` 防跨核碎片分散 |

高核宿主机运行小内存容器时，若分配器按宿主机 64 核创建 512 个 glibc Arena 或 256 个 jemalloc Arena，极易加剧跨 Arena 碎片分散。条件编译替换模板如下：

```rust
// Cargo.toml:
// [target.'cfg(target_env = "musl")'.dependencies]
// mimalloc = "0.1.43" # >= 0.1.39 避开 RUSTSEC-2022-0094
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

无 GC 赋予了 Rust 确定性释放，也把分配器的锁争用、碎片留存与底层 `unsafe` 违约直接暴露在生产曲线上。

### 5.1 【公开事故】Discord Read States 从 Go 迁 Rust：2 分钟强制 GC 扫描与即时释放（2020-02）

- **时间与症状**：2020 年 2 月 4 日，Discord 工程师 Jesse Howarth 复盘核心热路径 Read States 迁移过程 [[24]](https://discord.com/blog/why-discord-is-switching-from-go-to-rust)。该服务跟踪数十亿条「用户×频道」已读与 `@mention` 原子计数，单台内存 LRU 缓存常驻数百万用户、数千万 Read States，每秒数十万次更新并由 Cassandra 持久化（淘汰立即写库，更新排期 30 s 写库）。Go 版本多数时间很快，却每隔约 2 分钟爆发一次高延迟与 CPU 尖刺。
- **根因**：服务极少产生垃圾，动态调 `GOGC` 毫无效果。查源码确认 Go 无论堆增长多少，至少每 2 分钟强制 GC 一次，每次扫描整座数千万活跃对象的 LRU 缓存确认可达性。缩小并分片缓存虽压低 GC 尖刺，却因命中率下降穿透 Cassandra 抬高了 P99 尾延迟。
- **处置**：团队改用 Rust 重写（升级 Tokio 0.2），将 LRU 从 `HashMap` 换为更省内存的 `BTreeMap` 并削减拷贝。缓存淘汰即在 `Drop` 中即时交分配器释放，周期尖刺彻底消失，CPU、内存与延迟全面胜出；单机缓存上限随后提至 800 万条 Read States，平均延迟入微秒级、最大 `@mention` 稳在毫秒级 [[24]](https://discord.com/blog/why-discord-is-switching-from-go-to-rust)（其后续 `Cow<'a, str>` 优化见 [RS-18](./18-box-rc-arc-weak.md)）。
- **遗留与教训**：千万级常驻活跃对象且严控尾延迟时，确定性析构优于追踪式 GC；代价是碎片控制不再由 GC 兜底，转由分配器与容器布局承担。

### 5.2 【公开事故】`musl` 默认分配器多核 `futex` 锁崩塌与 Firecracker 极小足迹反例（2025-02）

- **时间与症状**：2025 年 2 月 2 日，Nick Babcock（`nickb.dev`）公开排查 `x86_64-unknown-linux-musl` 静态构建性能悬崖：同一 Rust 程序在 6 核机上 `glibc` 耗时 0.17 s，`musl` 耗时 1.18 s（慢 6.94×）；48 核高并发 `Vec` 压测中 `glibc` 耗时 0.169 s，`musl` 恶化至 116.890 s（退化 691.7×） [[25]](https://nickb.dev/blog/default-musl-allocator-considered-harmful-to-performance/)。同类退化亦见于 Ripgrep、Apache DataFusion、Chainguard（2–4×）、Binaryen `wasm-opt`（10×）与 Tweag（20×）。
- **根因**：`/usr/bin/time -v` 与 `strace -c` 将瓶颈锁定为 `musl` 分配器共享锁 `futex` 争用（含 2023 年 Rust 切入的 `musl 1.2.x` `mallocng` 仍未消除）。由 `calc/17.py` 复算实测倍率：

| 指标（`nickb.dev` 2025-02 实测） | `glibc` 构建 | `musl` 默认构建 | 退化倍率 |
|---|---:|---:|---:|
| 6 核应用耗时（Elapsed） | 0.17 s | 1.18 s | 6.94× |
| 6 核内核态 CPU（Sys） | 0.37 s | 6.13 s | 16.6× |
| 6 核自愿上下文切换 | 1,196 次 | 199,786 次 | 167.0×（169,310 次/s） |
| 6 核 `strace` 累计 `futex` 等待 | 0.5 s | 6.7 s | 13.4× |
| 48 核压测总耗时（Real） | 0.169 s | 116.890 s | 691.7× |
| 48 核压测内核态（Sys） | 0.025 s | 423.542 s | 16,941.7× |

- **处置与反例边界**：多核 `musl` 服务按 `#[cfg(target_env = "musl")]` 换 `mimalloc` 或 `tikv-jemallocator` 即可抹平退化。但反例同样鲜明：AWS Firecracker VMM 静态链接 `musl` 却保留系统分配器，因 VMM 热路径极少多线程高频小分配，且 CI 强约束单微虚机（1 vCPU / 128 MiB）VMM 线程内存开销 `<= 5 MiB` [[27]](https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md)，强塞多 Arena 分配器反易击穿足迹上限。

![突发并发后四种分配器时序差异：锁阻塞与页归还分道扬镳](assets/17-allocator-global-alloc/fig-08.svg)

### 5.3 【公开事故】Svix Axum/Tokio 服务阶梯式 RSS 增长与 `tikv-jemallocator` 止血（2023-04）

- **时间与症状**：2023 年 4 月 4 日，Svix 工程师 Owen Nelson 复盘其生产 Rust `axum` 服务的异常内存曲线：RSS 长时间保持平坦，负载后陡然跳上一级平台且不再回落，数小时形成「阶梯式（stair-step）」攀升威胁进程存活 [[26]](https://www.svix.com/blog/heap-fragmentation-in-rust-applications/)。
- **根因**：经 `drill` 压测锁定触发条件为「较大 POST 请求体 + 高并发 + 变长载荷」（含 `serde_json` 反序列化与异步等待即可本地复现）。Tokio 异步任务跨线程交错申请释放变长 JSON 缓冲，在 `glibc` 堆中切出零散空洞，高位长寿小块锁住低位空闲页，导致进程滞留峰值 RSS。
- **处置**：接入 `tikv-jemallocator` 替换全局分配器后，压测与生产曲线均由只升不降的阶梯转为随流量自然起伏回落的锯齿波 [[26]](https://www.svix.com/blog/heap-fragmentation-in-rust-applications/)。
- **遗留与教训**：排查「疑似泄漏」先切分活跃对象 `allocated` 与常驻物理页 `resident`，避免在无真泄漏时盲改业务逻辑。

### 5.4 【公开事故】`mimalloc` 对齐违约与 `hugepage-rs` / `bumpalo` 契约漏洞（2020–2026）

自定义分配器包装层居于整进程 `unsafe` 地基，任何契约松动都会绕过借用检查：

- **`mimalloc` 对齐违约（`RUSTSEC-2022-0094`，2022-11 上报 / 2024-11 公告）**：`mimalloc` crate（`0.1.26`–`0.1.38`）轻信上游关于普通分配满足特定对齐的旧承诺而跳过显式对齐函数；上游实现变更后对大对齐 `Layout` 返回未对齐地址引发 UB，`0.1.39` 统一改调对齐接口修复 [[28]](https://rustsec.org/advisories/RUSTSEC-2022-0094.html)。
- **`hugepage-rs` 零字节 UB（`RUSTSEC-2026-0598`，2026-10 上报 / 2026-11 公告）**：`hugepage-rs <= 0.1.1` 把 `hugepage_rs::alloc` 暴露为安全函数却直接透传给 `GlobalAlloc::alloc`，未拦截 `size == 0`，令纯安全代码触发 UB（`0.1.2` 修复） [[29]](https://rustsec.org/advisories/RUSTSEC-2026-0598.html)。
- **`bumpalo` `realloc` 越界复制（`RUSTSEC-2020-0006` / `CVE-2020-35861`，CVSS 7.5 High）**：`3.0.0`–`3.2.0` 在 `realloc` 搬运时误复制 `new_size` 而非 `old_size` 字节，越界读出块后未知内存（`3.2.1` 修复） [[30]](https://rustsec.org/advisories/RUSTSEC-2020-0006.html)。

### 5.5 【示意】高并发短命请求下的 Arena 碎片留存与容器 OOM 推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/17.py` 复算得出）。

设某异步网关跑在 16 核 Pod、cgroup 限额 2 GiB（2,048 MiB），采用默认 `glibc ptmalloc2`，稳态活跃堆 180 MiB：

1. 首波突发 2,000 并发请求，每请求 128 KiB JSON 缓冲，瞬时增堆 $`2{,}000 \times 128\ \text{KiB} = 250.0\ \text{MiB}`$；
2. 跨线程工作窃取激活 64 个 `glibc` Arena；突发回落后短命缓冲全数 `Drop`，高址会话对象钉住空洞，按每 Arena 残留 24 MiB 计，留存 $`64 \times 24 = 1{,}536\ \text{MiB}`$；
3. 稳态活跃堆虽回落至 180 MiB，容器 RSS 却停在 1,716 MiB（活跃堆的 9.53×）；
4. 下波同规模突发峰值达 1,966.0 MiB（限额 96.0%）；流量放大 1.4× 至 2,800 并发（350.0 MiB）时总需求 2,066.0 MiB 撞穿 2,048 MiB 触发内核 OOMKill。

换用 `tikv-jemallocator` 开 `background_thread:true` 与 10 s 衰减后，按稳态 15.0% 开销计，低峰 RSS 回到 207.0 MiB，承受 2,800 并发突发峰值仅 557.0 MiB（限额 27.2%）。

![Rust 生产分配器选型决策树：先看目标库与足迹红线](assets/17-allocator-global-alloc/fig-09.svg)

---

## 第 6 章 · Runbook：分配器排障、碎片定界、切换与压测门禁

- [ ] **阻断含已知分配器漏洞的依赖版本**：检测到 `mimalloc < 0.1.39`、`bumpalo` 位于 `3.0.0–3.2.0`、`hugepage-rs <= 0.1.1` 或任意分配器 `RUSTSEC`（阈值 = 0），拦截发布并升级。命令：`cargo audit --deny warnings && cargo tree -i mimalloc -i tikv-jemallocator -i bumpalo`。事故：`RUSTSEC-2022-0094` [[28]](https://rustsec.org/advisories/RUSTSEC-2022-0094.html)、`RUSTSEC-2026-0598` [[29]](https://rustsec.org/advisories/RUSTSEC-2026-0598.html)、`RUSTSEC-2020-0006` [[30]](https://rustsec.org/advisories/RUSTSEC-2020-0006.html)。
- [ ] **核查 `musl` 多线程静态构建是否替换分配器**：目标为 `*-unknown-linux-musl` 且线程数 > 1 时，审计入口是否声明 `#[global_allocator]`（遗漏阈值 = 0，单线程 CLI 或 `<= 5 MiB` 微虚机除外）。命令：`rg -n "global_allocator" src/ && cargo metadata --format-version 1 | grep -E "mimalloc|jemallocator"`。事故：`nickb.dev` [[25]](https://nickb.dev/blog/default-musl-allocator-considered-harmful-to-performance/)、Firecracker 边界 [[27]](https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md)。
- [ ] **禁止库 crate 导出 `#[global_allocator]`**：审查所有 `lib` 目标，库内声明数阈值 = 0，防下游链接符号冲突。命令：`rg -n "#\[global_allocator\]" crates/ src/`。机制：第 1.2 节 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_builtin_macros/src/global_allocator.rs)。
- [ ] **定位 `musl` 或多核进程 `futex` 分配锁争用**：`sys` CPU > 20% 或自愿上下文切换 > 50,000 次/s 时采 10 s 系统调用统计；`futex` 占比 > 30% 且火焰图落入 `malloc`/`free` 即切 `mimalloc`/`jemalloc`。命令：`strace -f -c -p <PID> -- sleep 10` 与 `perf record -F 99 -g -p <PID> -- sleep 15 && perf report --stdio | head -n 50`。事故：`nickb.dev` [[25]](https://nickb.dev/blog/default-musl-allocator-considered-harmful-to-performance/)。
- [ ] **切分「真泄漏」与「分配器碎片留存」**：RSS 持续高于基线 2.0× 且不回落时，对照 `stats.allocated` 与 `stats.resident`；`resident / allocated > 1.5` 而 `allocated` 平稳即属碎片留存。命令：`cat /proc/<PID>/smaps_rollup` 配合 `tikv-jemalloc-ctl` 指标或预发 `dhat`。事故：Svix [[26]](https://www.svix.com/blog/heap-fragmentation-in-rust-applications/)。
- [ ] **为 `jemalloc` 开启后台回收线程并收敛衰减**：突发负载服务启用 `background_thread:true`，若 `resident / allocated > 1.4` 将衰减从默认 10 s 收紧至 3,000 ms。命令：`MALLOC_CONF="background_thread:true,dirty_decay_ms:3000,muzzy_decay_ms:3000" ./target/release/app`。机制：第 4.3 节 [[19]](https://jemalloc.net/jemalloc.3.html)[[20]](https://github.com/jemalloc/jemalloc/blob/dev/TUNING.md)。
- [ ] **高核宿主机小容器限制 `glibc` Arena 上限**：宿主机 >= 16 核、容器限额 <= 4 GiB 且现阶梯 RSS（无法换分配器）时，试设 `MALLOC_ARENA_MAX=2` 并验 P99 增幅 < 5.0%、RSS 降幅 > 25.0%。命令：`MALLOC_ARENA_MAX=2 ./target/release/app`。机制：第 4.2/4.4 节 [[23]](https://man7.org/linux/man-pages/man3/mallopt.3.html)。
- [ ] **线上按需开 `jemalloc` 差值火焰图追真泄漏**：`stats.allocated` 每小时净增 > 5.0% 时，启用 `profiling` 特性并按 `lg_prof_sample:19`（约 512 KiB 采样）对比两份 heap dump。命令：`MALLOC_CONF="prof:true,lg_prof_sample:19" ./app` 与 `jeprof --show_bytes --pdf ./app --base=heap.1.heap heap.2.heap > diff.pdf`。机制：第 4.3 节 [[21]](https://github.com/tikv/jemallocator)。
- [ ] **排查大对象栈溢出并替换 `Box::new_uninit`**：结构体 > 64 KiB 或 Debug 报 `stack overflow` 时，排查 `Box::new` 并改用 Rust 1.82+ `Box::new_uninit()` 原地初始化。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release | sort -k3 -nr | head -n 40`。机制：第 2.2 节 [[5]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)。
- [ ] **审计跨 FFI 指针释放归属防混堆破坏**：审查 `Box::from_raw`/`into_raw` 与 `libc::malloc`/`free`，跨分配器释放阈值 = 0，统一「谁分配谁提供 `free_*`」。命令：`rg -n "(Box::from_raw|Box::into_raw|libc::free|libc::malloc)" src/`。机制：第 1.3/2.1 节 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs)[[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)。
- [ ] **以 Miri 校验手写 `GlobalAlloc` / `Allocator` 契约**：核查 0 B 拦截、无 unwind、2 的幂对齐、`realloc` 按 `min(old, new)` 复制，Miri 错误阈值 = 0。命令：`cargo +nightly miri test && rg -n "unsafe\s+impl\s+(GlobalAlloc|Allocator)" src/`。事故：`RUSTSEC-2026-0598` [[29]](https://rustsec.org/advisories/RUSTSEC-2026-0598.html)、`RUSTSEC-2020-0006` [[30]](https://rustsec.org/advisories/RUSTSEC-2020-0006.html)。
- [ ] **外部长度前缀换 `try_reserve` 并复核热路径预分配**：不可信长度直调 `Vec::with_capacity` 致 `rust_oom` `abort` 风险阈值 = 0，统一加业务上限改 `try_reserve`；扩容成本复算跑 `python3 calc/17.py`。机制：第 2.3/3.3 节 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/alloc.rs)。

---

## 延伸阅读

本书相邻篇目：

- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：`Drop` 展开顺序、`ManuallyDrop` 与析构期 panic。
- [RS-05｜类型与容器｜Vec、String、slice、str 的内存长相与增长策略](./05-vec-string-slice-memory.md)：`RawVec` 倍增、零容量哨兵与 `shrink_to_fit`。
- [RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md)：多线程同步原语与锁争用排查。
- [RS-18｜内存与不安全｜Box、Rc、Arc、Weak 与 COW](./18-box-rc-arc-weak.md)：引用计数堆块布局与 `Cow` 零分配读路径。
- [RS-19｜内存与不安全｜裸指针、内存布局、MaybeUninit 与 Union](./19-unsafe-pointer-layout.md)：`NonNull`、对齐与 `MaybeUninit` 契约。

兄弟书相关篇目：

- [Go 源码长卷 · GS-16 内存分配器](https://zyaochen.github.io/go-source-scroll/16-memory-allocator/)：对照 Go `mcache`/`mcentral`/`mheap` 与扫描式 GC。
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
