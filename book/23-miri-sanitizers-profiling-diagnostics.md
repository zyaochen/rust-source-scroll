# RS-23｜安全、Sanitizer 与排障工具链｜Miri、Sanitizer 与线上剖析：从未定义行为检测到崩溃现场

> **一句话**：Rust 的编译期借用检查无法穿透 `unsafe` 块与 FFI 边界——工程闭环需要按「开发期 Miri 语义检测 → CI 阶段 LLVM Sanitizer 插桩 → 生产期 PMU 采样与 `dhat`/`tokio-console` 剖析 → 崩溃期 `panicking`/`backtrace` 现场留证」四层防线分工守门。
>
> 🎯 **这篇文档解决什么问题**：
> - 封装了 `unsafe` 指针或手写无锁结构的 crate 在 `cargo test` 全绿，升级编译器或切换 `--release` 后却在线上偶发段错误或数据损坏，不知该先跑 Miri 还是上 ASan/TSan；
> - 跑 Miri 时面对 Stacked Borrows 与 Tree Borrows 报错分不清是代码真实 UB 还是模型过严，也不清楚 `-Zsanitizer=address`/`thread`/`memory` 何时需要配合 `-Zbuild-std` 重编标准库；
> - 线上 Rust 服务出现 CPU 飙高、RSS 持续爬升或 Tokio 尾延迟抖动，直接抓 `perf` 却得到满屏 `[unknown]` 折断火焰图，不知 `debuginfo`、帧指针、`dhat-rs` 与 `tokio-console` 该怎么组合；
> - 生产服务配置 `panic = "unwind"` 还是 `panic = "abort"` 拿不准：展开表与落地垫增加多少二进制体积、Drop 中二次 panic 如何触发强制中止、`RUST_BACKTRACE` 与自定义 `set_hook` 在崩溃现场分别捕获什么。
>
> 使用方式：第 1 章剖析 Miri 的 MIR 解释器、Stacked Borrows 与 Tree Borrows 权限机及数据竞争检测；第 2 章拆解 LLVM ASan/TSan/MSan/HWASan/CFI 的影子内存与 `-Zbuild-std` 约束；第 3 章讲清 CPU 采样（`perf`/`cargo-flamegraph`）、堆剖析（`dhat-rs`）与异步观测（`tokio-console`）；第 4 章追踪 `std::panicking`、`std::backtrace` 与 `panic_unwind`/`panic_abort` 源码，并给出内联成本算式；第 5 章复盘 `lru`、`tokio` 与 `crossbeam-utils` 三起真实 RustSec 记录。值班排障可直接翻到第 6 章 Runbook。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **Miri 在 MIR 层做逐字节语义真值检验，Tree Borrows 以六态延迟激活收窄误报**：Rust 1.91.1 的 Miri 为每条指针携带 `BorTag(NonZero<u64>)`，在 `FrameState` 中用 `SmallVec<[(AllocId, BorTag); 2]>` 维护函数入参保护标签以对齐 LLVM `noalias` 契约 [[1]](https://github.com/rust-lang/miri)[[2]](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/borrow_tracker/mod.rs)。Stacked Borrows 在每次重借用时立即弹栈，而 Tree Borrows（`tree_borrows/perms.rs`）以 `Cell` / `ReservedFrz { conflicted }` / `ReservedIM` / `Active` / `Frozen` / `Disabled` 六态仅在子写入时激活唯一写权限，兼容两阶段借用与更多合法裸指针模式 [[3]](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/borrow_tracker/stacked_borrows/mod.rs)[[4]](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/borrow_tracker/tree_borrows/perms.rs)[[20]](https://perso.crans.org/vanille/treebor/)。
- **Miri 无法覆盖 C/C++ FFI，原生机器码与并发压测必须交给 LLVM Sanitizer + `-Zbuild-std`**：Rust 1.91.1 Unstable Book 将 Sanitizer 分为测试/模糊用（`address` / `hwaddress` / `leak` / `memory` / `thread`）与可进生产加固用（`cfi` / `kcfi` / `memtag` / `safestack` / `shadow-call-stack`）两类 [[7]](https://github.com/rust-lang/rust/blob/1.91.1/src/doc/unstable-book/src/compiler-flags/sanitizer.md)[[8]](https://github.com/rust-lang/rust/issues/39699)。ASan 凭 1/8 影子内存与红区以约 2× CPU、2×–3× 内存捕获越界与 UAF；TSan 与 MSan 要求标准库同步插桩，否则会产生漏报或假阳性 [[25]](https://clang.llvm.org/docs/AddressSanitizer.html)[[26]](https://clang.llvm.org/docs/ThreadSanitizer.html)[[27]](https://clang.llvm.org/docs/MemorySanitizer.html)。
- **线上性能定界按「CPU 采样 → 堆分配画像 → 异步任务调度」三层分离，符号与帧指针决定火焰图成败**：Release 默认剥离或省略帧指针会让 `perf` 栈回溯折断；配置 `debug = "line-tables-only"`（或 `1`）叠加 `-C force-frame-pointers=yes` 可在不明显拖慢热路径的前提下输出完整 `cargo-flamegraph` 火焰图 [[15]](https://doc.rust-lang.org/rustc/codegen-options/index.html)[[16]](https://doc.rust-lang.org/cargo/reference/profiles.html)[[21]](https://github.com/flamegraph-rs/flamegraph)[[24]](https://nnethercote.github.io/perf-book/profiling.html)。堆峰值与高频短命分配用 `dhat-rs`（`GlobalAlloc` 拦截）定位 `t-gmax`，异步阻塞与唤醒风暴交由 `tokio-console` 的 `tracing` 订阅流定位 [[22]](https://github.com/nnethercote/dhat-rs)[[23]](https://github.com/tokio-rs/console)。
- **`std::panicking` 以全局快路径原子计数与双 panic 熔断守住崩溃现场，`unwind` 与 `abort` 是体积与隔离的明确权衡**：`library/std/src/panicking.rs` 用 `GLOBAL_PANIC_COUNT`（最高位为 `ALWAYS_ABORT_FLAG`）加线程局部 `LOCAL_PANIC_COUNT` 避免正常路径触碰 TLS 分配且兼容 `fork` 子进程 [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/panicking.rs)。`panic_unwind/src/gcc.rs` 执行两阶段 DWARF 展开（Search + Cleanup）以支持 `catch_unwind` 与析构，`panic_abort` 直接中止并省去展开表与落地垫体积 [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/panic_unwind/src/gcc.rs)[[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/panic_abort/src/lib.rs)。
- **三起真实 RustSec 记录印证静态类型无法替代动态验证**：`lru < 0.7.1` 的裸指针迭代 UAF（`RUSTSEC-2021-0130`）、`tokio::sync::oneshot` 关闭与发送并发竞态（`RUSTSEC-2021-0124`）、`crossbeam-utils < 0.8.7` 在 32 位目标上的 `AtomicCell<*64>` 非对齐原子 UB（`RUSTSEC-2022-0041`）均经安全 API 暴露，须靠 Miri（含多目标架构）与 TSan/ASan 在 CI 提前拦截 [[28]](https://rustsec.org/advisories/RUSTSEC-2021-0130.html)[[29]](https://rustsec.org/advisories/RUSTSEC-2021-0124.html)[[30]](https://rustsec.org/advisories/RUSTSEC-2022-0041.html)。

沿着「结构、时序、成本、演进」四维，本篇落在全卷最末端的验证、安全与排障闭环：解剖 Miri 与 LLVM Sanitizer 内部状态机、线上三类剖析工具的数据链路以及 `std::panicking` 崩溃源码，并给出可直接手算核对的开销模型；单命令实操探针收录在仓库 `probes/`（细节以 Rust 1.91.1 源码与官方文档核实）。边界：所有权与 MIR 借用检查归 [RS-01](./01-ownership-borrow-nll.md) 与 [RS-20](./20-mir-borrow-checker.md)，Drop 析构顺序归 [RS-03](./03-drop-raii-destructors.md)，Tokio 调度器内部归 [RS-11](./11-executor-waker-reactor.md)，原子内存序归 [RS-14](./14-atomics-memory-ordering.md)，全局分配器替换归 [RS-17](./17-allocator-global-alloc.md)，裸指针与 Strict Provenance 归 [RS-19](./19-unsafe-pointer-layout.md)。

![Rust 验证与诊断工具链演进：从 MIR 解释器到生产剖析闭环](assets/23-miri-sanitizers-profiling-diagnostics/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `unsafe` 单测全绿为何线上 UB；Stacked 与 Tree Borrows 差在哪 | `BorTag`、`FrameState` 保护区、Tree Borrows 六态机、向量时钟竞争检测 | `cargo +nightly miri test` |
| 第 2 章 | 含 C/C++ FFI 或多线程服务怎么查越界、UAF、竞态与未初始化 | ASan 1/8 影子内存与 Quarantine、TSan/MSan 插桩、`-Zbuild-std`、CFI 加固 | `-Zsanitizer=address/thread/memory/cfi` |
| 第 3 章 | 火焰图为何折断；RSS 增长与 Tokio 卡顿怎么分头定界 | PMU 采样 + 帧指针/DWARF、`GlobalAlloc` 拦截 `t-gmax`、`tokio_unstable` tracing | `cargo-flamegraph`、`dhat-rs`、`tokio-console` |
| 第 4 章 | `panic=unwind` 与 `abort` 怎么选；`Backtrace` 与 `set_hook` 在崩溃时怎么工作 | `GLOBAL_PANIC_COUNT`、两阶段 DWARF 展开、`RUST_LIB_BACKTRACE` 优先级 | `RUST_BACKTRACE`、`cargo-bloat`、`llvm-size` |
| 第 5 章 | 真实生态中哪些看似安全的封装曾发生内存破坏或竞态 | `lru` 裸指针 UAF、`tokio oneshot` 竞态、`crossbeam-utils` 32 位对齐 UB | `cargo audit`、多 target Miri、TSan |
| 第 6 章 | 值班排查 UB、CPU、内存、异步卡顿与崩溃留证的动作顺序 | 12 项可量化核查清单、CI 分层门禁与线上应急开关 | `miri`、`perf`、`dhat`、`tokio-console` |

---

## 第 1 章 · Miri 内部机制：MIR 解释器、借用追踪器与数据竞争检测

Rust 的未定义行为清单由 Reference 明确列举：悬垂或未对齐解引用、违背可变引用唯一性（aliasing）、读取未初始化内存、非同步并发数据竞争、构造非法判别值（如 `bool` 非 0/1）等 [[19]](https://doc.rust-lang.org/reference/behavior-considered-undefined.html)。静态 borrow checker 仅验证安全 Rust，一旦进入 `unsafe` 块，编译器把不变量责任转交给作者，却仍会向 LLVM 发出 `noalias`、`dereferenceable` 与 `noundef` 等强优化假设。Miri 的职责是在编译期之后的 MIR 层搭建一台严格执行抽象机语义的解释器，把静默潜伏的 UB 在单测阶段立刻变成确定性报错 [[1]](https://github.com/rust-lang/miri)。

### 1.1 逐字节元数据、`BorTag` 与 `FrameState` 保护区

在原生 CPU 上，指针只是一串 64 位整数，内存只是一排无标签字节；而在 Miri 解释器里，每一次虚拟分配（`Allocation`）和每一条指针都携带额外语义元数据：

1. **字节值与初始化掩码**：每个字节同时记录值与是否已初始化；结构体对齐填充字节（padding）与 `MaybeUninit::uninit()` 区域保持 `init = 0`。只要代码以非字节拷贝的语义读取了未初始化位，Miri 立刻中止并定位到具体字段偏移。
2. **指针来源（Provenance）与 `BorTag`**：在 Rust 1.91.1 的 `src/tools/miri/src/borrow_tracker/mod.rs` 中，每条指针的借用身份由 `BorTag(NonZero<u64>)` 表达 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/borrow_tracker/mod.rs)。每次执行 MIR `Retag` 指令（函数入口、引用强转、两阶段借用等）都会分配单调递增的新标签，记录该指针究竟从哪次借用衍生而来。
3. **函数调用栈保护（Protector）**：LLVM 会给函数参数中的 `&T` 与 `&mut T` 标上 `noalias`，要求在函数返回前不能有外部指针违背其别名约定。Miri 在 `FrameState` 里维护 `protected_tags: SmallVec<[(AllocId, BorTag); 2]>`：绝大多数函数入参引用不超过 2 个，内联 2 项避免热路径堆分配；当函数退出时按表撤销保护，若函数执行期间有外部访问试图使受保护标签失效，立刻判定 UB [[2]](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/borrow_tracker/mod.rs)。

```rust
// src/tools/miri/src/borrow_tracker/mod.rs (Rust 1.91.1 节选)
#[derive(Copy, Clone, Hash, PartialEq, Eq, PartialOrd, Ord)]
pub struct BorTag(NonZero<u64>);

#[derive(Debug)]
pub struct FrameState {
    // 大多数函数入参引用不超过 2 个，SmallVec 内联 2 项避免堆分配
    protected_tags: SmallVec<[(AllocId, BorTag); 2]>,
}
```

![Miri 按字节追踪指针来源、BorTag 与初始化位图](assets/23-miri-sanitizers-profiling-diagnostics/fig-03.svg)

### 1.2 Stacked Borrows 与 Tree Borrows 六态权限机

Miri 默认启用 Ralf Jung 提出的 Stacked Borrows 模型 [[18]](https://plv.mpi-sws.org/rustbelt/stacked-borrows/)：在 `src/tools/miri/src/borrow_tracker/stacked_borrows/mod.rs` 中，每份分配的每个字节范围通过 `DedupRangeMap<Stack>` 维护一条借用栈 [[3]](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/borrow_tracker/stacked_borrows/mod.rs)。新建 `&mut T` 推入 `Unique` 项，读访问必须位于栈内、写访问则会把目标标签之上所有项全部弹出；若之后再用已被弹出的旧指针读写，立即报 Stacked Borrows 违例。

这套栈模型简单高效，但在实战中有两类知名摩擦：
- **两阶段借用（Two-Phase Borrows）与延迟写入**：例如 `vec.push(vec.len())` 语义上先保留可变借用、再读长度、最后写入。在 `stacked_borrows/mod.rs` 中，源码注释直言对 `RetagKind::TwoPhase` 只能退化为 `SharedReadWrite` 近似处理 [[3]](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/borrow_tracker/stacked_borrows/mod.rs)。
- **裸指针与兄弟引用共存**：一旦从一个结构体字段取 `&mut` 时按严格栈模型过早重标，会立刻弹出同属该分配的兄弟裸指针，即便后续根本没有写入。

为此，Miri 集成了第二代别名模型 Tree Borrows（通过 `MIRIFLAGS="-Zmiri-tree-borrows"` 启用）[[20]](https://perso.crans.org/vanille/treebor/)。在 Rust 1.91.1 的 `src/tools/miri/src/borrow_tracker/tree_borrows/perms.rs` 中，每个字节上的借用关系改为一棵父子权限树，每个节点状态由 `PermissionPriv` 枚举严格限定为六态 [[4]](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/borrow_tracker/tree_borrows/perms.rs)：

| 状态 | 含义 | 子读 / 子写 | 外部读 / 外部写 |
|---|---|---|---|
| `Cell` | 含 `UnsafeCell` 的共享引用 | 允许 / 允许 | 允许 / 允许 |
| `ReservedFrz { conflicted }` | 尚未写入的可变引用（无内部可变性） | 允许 / 激活为 `Active`（若 `conflicted` 且受保护则 UB） | 受保护时置 `conflicted=true` / 变 `Disabled` |
| `ReservedIM` | 含内部可变性的未写入可变引用 | 允许 / 激活为 `Active` | 允许 / 允许 |
| `Active` | 已写入的唯一可变指针 | 允许 / 允许 | 无保护降为 `Frozen`（受保护即 `Disabled` UB） / 变 `Disabled` |
| `Frozen` | 共享只读指针 | 允许 / UB | 允许 / 变 `Disabled` |
| `Disabled` | 已失效指针 | UB / UB | 允许 / 允许 |

`perms.rs` 显式用 `PartialOrd` 固化了单调不可逆的偏序阶梯：`Reserved(conflicted=false) < Reserved(conflicted=true) < Active < Frozen < Disabled` [[4]](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/borrow_tracker/tree_borrows/perms.rs)。核心突破在于延迟激活：创建 `&mut T` 时先处于 `ReservedFrz`，尚未写入前允许外部只读访问（仅标 `conflicted = true`）；直到真正发生子写入才升格 `Active`。若存在函数入口 Protector，外部读后再子写会因 `conflicted = true` 报错，先子写再外部读则会因试图冻结受保护的 `Active` 报错，两种顺序都严格维持了 LLVM `noalias` 的前置假设，同时大幅减少对合法底层容器的误伤。

![Tree Borrows 六态权限机：从 Reserved 延迟激活到 Disabled 失效](assets/23-miri-sanitizers-profiling-diagnostics/fig-02.svg)

### 1.3 数据竞争、弱内存模拟与隔离边界

除别名之外，Rust 1.91.1 的 `src/tools/miri/src/concurrency/` 提供了四项并发与确定性验证能力 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/concurrency/data_race.rs)[[6]](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/concurrency/vector_clock.rs)：

- **基于向量时钟（Vector Clock）的数据竞争检测**：`vector_clock.rs` 为每个线程与同步原语维护逻辑时钟，`data_race.rs` 对每份非原子内存记录最近写时钟与多线程读时钟。任意两次访问至少其一为写、且彼此不存在 happens-before 偏序时，直接判定数据竞争 UB——即使在当前调度交错下碰巧没把值写乱。
- **弱内存模拟（`weak_memory.rs`）**：在 x86-64（TSO）机器上跑测试很难暴露缺失 `Acquire`/`Release` 的 `Relaxed` 原子 Bug；Miri 通过维护 store buffer 在解释器里合法返回过期读值，提前复现 ARM64 生产机上的弱序故障（呼应 [RS-14](./14-atomics-memory-ordering.md)）。
- **并发交错探索（`genmc/`）**：Rust 1.91.1 源码树已集成 `src/tools/miri/src/concurrency/genmc` 模块，将无状态模型检测（Stateless Model Checking）思路接入 Miri，以减少纯随机调度漏掉罕见交错的概率。
- **默认沙箱隔离与 FFI 盲区**：Miri 默认开启隔离（`-Zmiri-isolation-error=abort`，可选 `hide`/`warn`/`warn-nobacktrace`），禁止测试访问宿主机时钟、环境变量、文件与网络，确保结果可复现；但它无法解释执行 C/C++ 动态库或内联汇编，且解释执行速度通常比原生慢数十至数百倍（约 50×–500× 量级）。一旦 crate 穿过 `extern "C"` 或依赖系统调用，就必须把接力棒交给第 2 章的 LLVM Sanitizer。

---

## 第 2 章 · LLVM Sanitizer 家族：影子内存、插桩代价与 `-Zbuild-std`

Sanitizer 的工作位置比 Miri 更靠下：它不是解释 MIR，而是在 `rustc_codegen_llvm` 生成 LLVM IR 后由 LLVM Sanitizer Pass 向目标机器码插入检查指令，并链接 `compiler-rt` 运行时库。因此它能以接近原生的速度跑过真实系统调用、网络压测、模糊测试（`cargo-fuzz`）以及 C/C++ FFI 边界。

### 2.1 Rust 1.91.1 的两类 Sanitizer 与跟踪状态

Rust 1.91.1 的 Unstable Book（`src/doc/unstable-book/src/compiler-flags/sanitizer.md`，跟踪 issue `#39699` 与 `#89653`）明确将 `-Zsanitizer=...` 划为两大阵营 [[7]](https://github.com/rust-lang/rust/blob/1.91.1/src/doc/unstable-book/src/compiler-flags/sanitizer.md)[[8]](https://github.com/rust-lang/rust/issues/39699)[[9]](https://github.com/rust-lang/rust/issues/89653)：

1. **测试与模糊专用（严禁直接推全量生产）**：`address`（ASan）、`hwaddress`（HWASan）、`leak`（LSan）、`memory`（MSan）、`thread`（TSan）。它们以显著 CPU/内存放大换取高覆盖率，且 `compiler-rt` 诊断运行时并非面向不可信输入的安全隔离边界。
2. **面向生产加固**：`cfi`（前向控制流完整性）、`kcfi`（内核前向 CFI）、`memtag`（Armv8.5-A MTE 硬件标签）、`safestack` 与 `shadow-call-stack`（后向返回地址保护，AArch64）。这类检查开销可压到个位数百分点，用于阻断内存破坏后的控制流劫持。

### 2.2 ASan 1/8 影子内存、红区与 Quarantine

AddressSanitizer（ASan）的核心数据结构是一块按 8:1 比例映射的影子内存（Shadow Memory）[[25]](https://clang.llvm.org/docs/AddressSanitizer.html)。在 64 位平台上，任意应用地址 `Addr` 对应的影子字节位置仅需一次移位加常量偏移即可算出：

$`\text{ShadowAddr} = (\text{Addr} \gg 3) + \text{Offset}`$

单个影子字节编码该 8 B 对齐应用块的可访问状态：
- `0x00`：全部 8 B 合法可读写；
- `0x01`–`0x07`：仅前 $`k`$ 字节合法，其余为填充或尾红区；
- 负值（高位为 1）：整块毒化，分别区分堆左/右红区（`0xFA`）、已释放堆块（`0xFD`）、栈左/中/右红区（`0xF1`/`0xF2`/`0xF3`）与作用域外栈变量（`0xF8`）。

堆分配器被 `compiler-rt` 接管后，会在每个块前后夹入 Redzone，并在 `free` 后不立刻归还复用，而是投入 Quarantine 队列并把影子字节刷为 `0xFD`。因此无论是 `slice::get_unchecked` 越界 1 字节，还是 FFI 侧释放后 Rust 侧再次解引用（Use-After-Free），都会在访问瞬间命中毒化影子字节并打印分配栈、释放栈与非法访问栈三段完整回溯。Linux 下 ASan 默认连带开启 LeakSanitizer（LSan），macOS 则需额外传 `ASAN_OPTIONS=detect_leaks=1` [[7]](https://github.com/rust-lang/rust/blob/1.91.1/src/doc/unstable-book/src/compiler-flags/sanitizer.md)。

![AddressSanitizer 1/8 影子内存映射与红区越界拦截](assets/23-miri-sanitizers-profiling-diagnostics/fig-04.svg)

### 2.3 TSan、MSan、HWASan 与何时需要配合 `-Zbuild-std`

不同 Sanitizer 对「未插桩代码」的容忍度截然不同，这也是 Rust 工程落地最容易踩坑的地方（ASan 允许与未插桩标准库混跑，只是会丢失标准库内部访问的覆盖；TSan 与 MSan 则对标准库插桩高度敏感）：

- **TSan（ThreadSanitizer）**：为每 8 B 应用内存维护多个 64 位影子槽位记录线程 ID、逻辑时钟、访问大小与读写位，典型开销 5×–15× CPU、5×–10× 内存 [[26]](https://clang.llvm.org/docs/ThreadSanitizer.html)。如果只插桩业务 crate 而不重编 `std`，标准库里的 `Mutex`、`Arc::drop` 原子递减与线程创建同步事件将对 TSan 隐身，轻则漏掉真竞态，重则把合法的 `Arc` 释放误报成数据竞争。
- **MSan（MemorySanitizer）**：按 1:1 位图逐位追踪每个比特是否经过初始化写入，典型开销约 3× CPU、2× 内存 [[27]](https://clang.llvm.org/docs/MemorySanitizer.html)。任何未插桩的 `std` 或 C 库函数写入缓冲区时都不会清除对应影子毒化位，导致随后 Rust 读取该缓冲区时立刻假阳性报错。因此 MSan 严格要求连同标准库与依赖库全量插桩。
- **HWASan / MemTag**：在 AArch64 平台上借用 Top-Byte Ignore（TBI）或 Armv8.5-A MTE，将随机标签塞进 64 位指针的顶字节，内存放大远低于 ASan 的 2×–3×（经验量级约 1.1×–1.35×），适合长期灰度探测。

在 Rust Nightly 下，需要连同标准库一并插桩时，通常组合 `--target` 与 `-Zbuild-std`（见仓库 `probes/` 中的 ASan/TSan 探针）[[7]](https://github.com/rust-lang/rust/blob/1.91.1/src/doc/unstable-book/src/compiler-flags/sanitizer.md)：

```bash
# Linux x86_64 下连同标准库一并开启 ASan / TSan
RUSTFLAGS="-Zsanitizer=address" \
  cargo +nightly test -Zbuild-std --target x86_64-unknown-linux-gnu

RUSTFLAGS="-Zsanitizer=thread" \
  cargo +nightly test -Zbuild-std --target x86_64-unknown-linux-gnu
```

当 Rust 与 C/C++ 代码混编（如经 `cc` crate 或 `bindgen` 静态链接）时，C/C++ 侧须传入匹配的 `-fsanitize=address`（或 `thread`），且需按 Unstable Book 说明在链接期对齐 `compiler-rt` 运行时，避免出现双份运行库符号冲突。

![Miri 与五类 LLVM Sanitizer 能力、开销与适用边界对照](assets/23-miri-sanitizers-profiling-diagnostics/fig-05.svg)

---

## 第 3 章 · 线上剖析三件套：CPU 采样、堆分配追踪与异步任务观测

动态 UB 检查守的是正确性，线上故障排障更多面对的是 CPU 跑满、RSS 爬升与 P99 延迟突刺。Rust 没有内置 GC 日志和 JVM JFR 那样的统一托管运行时代理，但编译出的原生 ELF/Mach-O 二进制可直接接入操作系统级硬件采样器，再以极薄的库层钩子补齐堆分配与异步任务视角 [[24]](https://nnethercote.github.io/perf-book/profiling.html)。

### 3.1 CPU 火焰图：PMU 采样、帧指针与 `line-tables-only`

最常见的误区是在 Debug 构建（`opt-level = 0`）下测性能：未内联的迭代器、边界检查和泛型胶水代码会完全掩盖真实热点。正确做法是在 `Cargo.toml` 中独立定义一条 `profiling` profile，继承 `release` 的全部优化等级，仅补回最小符号信息 [[16]](https://doc.rust-lang.org/cargo/reference/profiles.html)：

```toml
# Cargo.toml — 面向生产火焰图的专用配置
[profile.profiling]
inherits = "release"
debug = "line-tables-only"  # 仅保留函数名与行号表，体积远小于完整 DWARF
strip = "none"
```

仅有符号仍不足以还原深调用栈。x86-64 / AArch64 Release 构建默认允许 LLVM 省略帧指针（`rbp` / `x29`）以多腾出一个通用寄存器。若 `perf record` 用 `--call-graph fp` 采样，遇到省略帧指针的函数栈链当场折断；若改用 `--call-graph dwarf`，每次采样需拷贝约 8 KiB 原始用户栈并在事后按 `.eh_frame` 慢速展开，高采样率下容易丢样。工程上的稳妥折中是编译时加 `RUSTFLAGS="-C force-frame-pointers=yes"`（实测通常 <1%–2% CPU 差异）[[15]](https://doc.rust-lang.org/rustc/codegen-options/index.html)，再配合 `cargo-flamegraph`（v0.6.15，底层在 Linux 调 `perf`、macOS 调 `xctrace`）以 99–999 Hz 硬件 PMU 中断生成交互式 SVG 火焰图 [[21]](https://github.com/flamegraph-rs/flamegraph)。需特别留意：开启 `lto = "thin"` 或内联激进时，多个小函数会折叠进调用方帧内；开启 `debug = "line-tables-only"` 能让符号化工具还原内联帧（inline frames），看清真正耗时的底层泛型单态化实例。

### 3.2 堆分配与峰值定位：`dhat-rs` 与分配器剖析

线上 RSS 缓慢上涨或突发 OOM 时，CPU 火焰图往往只能看到零星 `malloc`/`free`，看不到「谁占着峰值内存不放」与「谁在热路径每秒制造百万次短命 `String`/`Vec` 分配」。在测试/回放环境接入 `dhat-rs`（0.3.3）是最直接的定位方式 [[22]](https://github.com/nnethercote/dhat-rs)：

- 它通过 `#[global_allocator] static ALLOC: dhat::Alloc = dhat::Alloc;` 包装默认分配器，记录每次 `alloc`/`realloc`/`dealloc` 的调用栈、字节数与存活时长。
- 进程正常退出时写出 `dhat-heap.json`，交由 DHAT viewer 展示三组关键指标：Total（全周期累计分配字节，抓热路径短命分配风暴）、At t-gmax（全局堆峰值瞬间各调用栈持有的存活字节，抓大对象/缓存膨胀）与 At t-end（退出时仍未释放的字节，抓泄漏或 `Arc` 循环引用）。
- `dhat-rs` 因逐次分配抓栈，运行开销可达数倍，不适合全量长驻线上；生产常驻堆采样则可切到 `jemalloc` 的 `prof:true,lg_prof_sample:19`（每 512 KiB 按概率采样一次，开销 <1%–2%，搭配 [RS-17](./17-allocator-global-alloc.md) 的 `GlobalAlloc` 替换），动态触发 dump 即可画内存火焰图。

### 3.3 异步运行时观测：`tokio-console` 定位阻塞与 Futurelock

异步 Rust 服务有一种 CPU 火焰图和堆剖析都很难直接指认的故障：CPU 利用率不高、内存平稳，但接口 P99 突然飙到秒级。根因常见有三类：在 Tokio worker 线程里调用了同步文件/锁/重计算阻塞整个调度线程、某些任务被虚假唤醒陷入高频空轮询（poll 次数暴涨）、或 `select!` 持锁跨分支造成 Futurelock（见 [RS-11](./11-executor-waker-reactor.md)）。

`tokio-console`（`console-subscriber` v0.5.0）通过在编译时开启 `RUSTFLAGS="--cfg tokio_unstable"` 并启用 `tokio` 的 `tracing` 特性，让运行时把每个 task、resource（锁、通道、定时器）的创建、每次 `poll` 耗时（`busy` vs `idle`）与 `waker` 唤醒计数通过本地 gRPC 流推送给终端 TUI [[23]](https://github.com/tokio-rs/console)。排障时先按 Busy 降序抓出单次 `poll` 超过 1 ms–10 ms 的阻塞任务，再按 Polls/s 降序抓出唤醒风暴，最后检查长久处于 `Idle` 却持有锁资源的挂起任务。因为 `console-subscriber` 会在内存保留任务事件历史并产生持续序列化开销，建议通过独立 feature flag 开关，在预发复现或单台灰度实例上按需开启。

![线上剖析三件套数据流：CPU 采样、堆分配追踪与 Tokio 任务观测](assets/23-miri-sanitizers-profiling-diagnostics/fig-06.svg)

---

## 第 4 章 · 崩溃现场：`std::panicking`、`Backtrace` 与 `unwind` vs `abort` 成本模型

当不可恢复错误（数组越界、`unwrap` 失败、显式 `panic!`）在线上发生时，Rust 进程如何在极短时间内留住可用诊断信息、同时不破坏内存安全，完全取决于 `std::panicking`、`std::backtrace` 与所选 panic 策略的配合。

### 4.1 `std::panicking` 源码路径：计数快路径、Hook 与 Double Panic 熔断

打开 Rust 1.91.1 的 `library/std/src/panicking.rs`，可以看到一次 panic 被精心拆成四步 [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/panicking.rs)：

1. **原子全局计数 + 线程局部计数**：`panicking.rs` 同时维护全局 `GLOBAL_PANIC_COUNT: Atomic<usize>`（最高位复用为 `ALWAYS_ABORT_FLAG`）与线程局部 `LOCAL_PANIC_COUNT: Cell<(usize, bool)>`（第二项记录是否正处于 panic hook 执行期）。正常无 panic 执行路径只需一次 `Relaxed` 读全局计数为 0，即可在 `count_is_zero()` 快路径直接返回 `true`（从而 `thread::panicking() == false`），完全不触碰 TLS 初始化——这同时规避了 `libc::fork()` 子进程里访问 TLS 触发内存分配（在多数 OS 上属 UB）的风险 [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/panicking.rs)。
2. **清理期二次 Panic 强制中止**：当展开调用某个 `Drop::drop` 期间再次发生 panic，编译器在代码生成阶段已将清理路径标为不可展开（`UnwindTerminateReason::InCleanup`），经 `panic_in_cleanup` 语言项转入 `panic_nounwind_nobacktrace`（`force_no_backtrace = true`），最终由 `panic_with_hook` 的 `!can_unwind` 分支打印简短提示并直接中止进程（不嵌套展开也不重复抓栈）；而在单层嵌套且允许展开的 hook 场景下，`default_hook` 才会检查 `panic_count::get_count() >= 2` 强制输出完整回溯 [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/panicking.rs)。
3. **执行 Panic Hook**：调用经 `std::panic::set_hook` 注册的全局钩子（默认 `default_hook`）[[14]](https://doc.rust-lang.org/std/panic/fn.set_hook.html)。默认钩子按环境变量决定是否抓栈；线上服务通常用 `set_hook` 接管输出，将 panic 位置（`PanicHookInfo::location()`）、载荷消息与结构化 `Backtrace` 写入 JSON 日志或监控告警管道，再按需转发默认钩子。
4. **分流至 `panic_unwind` 或 `panic_abort`**：Hook 返回后进入 `__rust_start_panic`，按编译期 `-C panic=...` 链接的运行库决定走向。

```rust
// library/std/src/panicking.rs (Rust 1.91.1 关键结构与 count_is_zero 快路径节选)
static GLOBAL_PANIC_COUNT: Atomic<usize> = AtomicUsize::new(0);
// 线程局部：(当前线程 panic 计数, 是否正处于 panic hook 内部)
// static LOCAL_PANIC_COUNT: Cell<(usize, bool)> = const { Cell::new((0, false)) };

// panic_count::count_is_zero()：全局无 panic 时直接返回 true，不触碰 TLS
if GLOBAL_PANIC_COUNT.load(Ordering::Relaxed) & !ALWAYS_ABORT_FLAG == 0 {
    return true;
}
```

### 4.2 `std::backtrace` 捕获机制与环境变量优先级

Rust 1.65 起稳定了 `std::backtrace::Backtrace` [[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/backtrace.rs)[[17]](https://doc.rust-lang.org/std/backtrace/index.html)。查看 Rust 1.91.1 `library/std/src/backtrace.rs` 可见两条实战中极易混淆的细节：

- **双环境变量优先级**：`Backtrace::capture()` 先检查 `RUST_LIB_BACKTRACE`；若未设置再回退检查 `RUST_BACKTRACE`。两者均未设置或为 `0` 时，`capture()` 是几乎零成本的空操作，返回 `BacktraceStatus::Disabled`；因此线上可在保留 panic 回溯（`RUST_BACKTRACE=1`）的同时设 `RUST_LIB_BACKTRACE=0`，防止错误类型（如 `anyhow`）在高频业务报错路径反复抓栈拖垮 CPU。
- **`force_capture()` 的两段代价**：无论环境变量如何，`Backtrace::force_capture()` 都会立刻执行栈遍历（`backtrace_rs::trace_unsynchronized`）保存指令地址，而符号与 DWARF 行号解析通过 `LazyLock` 延迟到真正格式化打印时执行 [[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/backtrace.rs)。即便符号解析惰性推迟，捕获阶段的栈展开与帧分配仍只适合低频崩溃或致命错误路径，绝不能放在每秒上万次的常规错误分支。

### 4.3 `panic = "unwind"` vs `panic = "abort"`：源码差异与内联成本算式

`library/panic_unwind/src/gcc.rs` 基于 Itanium C++ ABI（`libgcc`/`libunwind`）实现两阶段 DWARF 异常展开 [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/panic_unwind/src/gcc.rs)：第一阶段（Search）沿 `.eh_frame` 自顶向下查 personality routine 找到 `catch_unwind` 边界；第二阶段（Cleanup）重新遍历每一帧跳转到编译器生成的 landing pad 执行局部变量 `Drop`。结构体 `Exception` 首部两个字段 `_Unwind_Exception` 与静态 `CANARY` 地址受 ABI 稳定约束，用于区分本 `std` 副本与跨 `dylib` 的外部异常。

而 `library/panic_abort/src/lib.rs` 在 `__rust_start_panic` 中直接触发进程中止信号，不再生成 landing pad，也无需维护大规模 `.eh_frame` 清理表（除非显式保留栈展开表给外部采样器使用）[[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/panic_abort/src/lib.rs)。

![一次 panic 从业务代码到展开或中止的完整控制流](assets/23-miri-sanitizers-profiling-diagnostics/fig-07.svg)

下面用一组可直接手算核对的【示意】算式，衡量中型异步微服务（200 个核心函数、Release 裸代码段 24.0 MiB、16 核机器、单次请求 500 µs）在四套诊断配置下的开销权衡：

| 配置档位 | 体积增量 / 内存放大 | 吞吐影响 | 适用环境 |
|---|---|---|---|
| 基准 Release（`panic=unwind`, `strip`） | 24.0 MiB（含约 2.4–3.6 MiB `.eh_frame` + landing pad，约 10%–15%） | 1.00× | 常规多任务服务（需 `catch_unwind` 隔离单请求 panic） |
| 生产剖析版（`unwind` + `line-tables-only` + `fp`） | 二进制约 36–48 MiB（磁盘符号增 50%–100%，不常驻热指令缓存） | ~0.98×–0.99×（<2% 帧指针税） | 线上灰度/全量可随时 `perf` 采样的推荐基线 |
| 极致精简版（`panic=abort` + `lto=thin`） | 约 20.4–21.6 MiB（省去约 10%–15% 展开表与落地垫） | ~1.00×–1.02×（更少冷块污染 I-Cache） | CLI、Wasm、嵌入式、由外层 Supervisor 重启的单职责进程 |
| CI 门禁版（ASan / TSan + `-Zbuild-std`） | RSS 放大 2×–3×（ASan）或 5×–10×（TSan） | 0.50×（ASan）或 0.07×–0.20×（TSan） | 仅限 CI 集成测试、模糊测试与并发压测 |

按采样成本手算一次线上 `perf` 采集：在 16 核机器上以 $`f = 99\ \text{Hz}`$ 对每核采样，每秒仅产生 $`16 \times 99 = 1{,}584`$ 次 PMU 中断；按每次帧指针回溯耗时 $`3\ \mu\text{s}`$ 估算，全机总采样 CPU 占用仅 $`1{,}584 \times 3\ \mu\text{s} \approx 4.75\ \text{ms/s}`$，折合 16 核总算力的 $`4.75 / 16{,}000 \approx 0.03\%`$。这正是线上优先使用 99 Hz 硬件采样 + 帧指针而非全量插桩的量化依据。

---

## 第 5 章 · 三起真实 RustSec 复盘：安全外衣下的动态盲区

Rust 的「安全抽象」允许库作者在内部写 `unsafe` 并将对外接口标记为安全函数。一旦内部假设在某个边缘调用序列、并发交错或非 x86-64 目标平台上失效，调用方完全不写一行 `unsafe` 也会中招。以下三起真实公开记录恰好分别对应 Miri 与三类 Sanitizer 的主战场。

### 5.1 【公开事故】`lru < 0.7.1` 迭代器悬垂指针 UAF（`RUSTSEC-2021-0130` / `CVE-2021-45720`）

`lru` crate 提供了 `LruCache::iter` 与 `LruCache::iter_mut` 两个安全迭代接口，底层维护双向链表与指向节点键值裸指针的哈希表 [[28]](https://rustsec.org/advisories/RUSTSEC-2021-0130.html)。在 `0.7.1` 之前，迭代器在内部经由裸指针构造引用返回给调用方，同时破坏了内部节点的独占/共享别名边界；在特定操作组合下会出现悬垂访问（Use-After-Free）。

- **为何逃过 `rustc`**：`unsafe` 块内的裸指针强转切断了静态借用检查的生命周期传播。
- **动态如何捕获**：在 Miri（Stacked Borrows）下，一旦某处可变访问使仍在迭代的节点标签失效，下一次解引用立即触发别名 UB 报错；在 ASan 下，节点释放进入 Quarantine 后再次读取立刻命中 `0xFD` 毒化影子字节。
- **修复教训**：`lru 0.7.1` 直接收紧了 `iter` / `iter_mut` 的生命周期签名（把原本解耦的 `iter<'a>(&'_ self) -> Iter<'a, K, V>` 绑定回 `iter(&self) -> Iter<'_, K, V>`），防止迭代期间再可变修改缓存；后续大版本（0.10.0）才进一步改用 `NonNull` 管理内部节点指针。

### 5.2 【公开事故】`tokio::sync::oneshot` 关闭与发送数据竞争（`RUSTSEC-2021-0124` / `CVE-2021-45710`）

`tokio::sync::oneshot` 是异步生态中最核心的一次性通道之一。在 `tokio >= 0.1.14, <= 1.13.0`（及 1.8.4 之前分支）中，当接收端先调用 `Receiver::close()` 关闭通道，发送端随后调用 `Sender::send()` 且接收端同时轮询或 `try_recv` 时，两端对内部值槽位的状态迁移缺少完备的原子同步，可能发生非原子读写数据竞争与内存破坏 [[29]](https://rustsec.org/advisories/RUSTSEC-2021-0124.html)。

- **为何逃过 `rustc`**：通道依赖 `UnsafeCell` 与手写 `unsafe impl Send/Sync`，编译器信任作者的并发不变量声明。
- **动态如何捕获**：Miri 的向量时钟数据竞争检测器与 LLVM TSan 均可捕捉无 happens-before 偏序的并发读写；配合 Loom 做有界状态空间枚举，能在极小测试集内稳定复现 `close` 与 `send` 的危险交错。
- **修复教训**：`tokio 1.8.4` / `1.13.1` 在状态机中补齐原子关闭标志与 `Acquire`/`Release` 同步边，明确只有拿到独占状态转移权的一端才能触碰槽位或执行 `Drop`。

### 5.3 【公开事故】`crossbeam-utils < 0.8.7` 32 位目标非对齐原子 UB（`RUSTSEC-2022-0041` / `CVE-2022-23639`）

`crossbeam-utils` 的 `AtomicCell<T>` 试图在类型大小与目标原子宽度匹配时自动走无锁原子指令。在 `0.8.7` 之前，算术辅助方法 `fetch_*` 路径遗漏了对齐校验，隐含假设 `u64`/`i64` 的对齐要求总与 `AtomicU64`/`AtomicI64` 一致 [[30]](https://rustsec.org/advisories/RUSTSEC-2022-0041.html)。然而在部分 32 位目标（如 `i686-unknown-linux-gnu`）上，`u64` 对齐可仅为 4 B 而 `AtomicU64` 要求 8 B 对齐，导致通过裸指针强转发起非对齐 64 位原子操作，构成未定义行为。

- **为何逃过 `rustc` 与常规 CI**：开发机与主流 CI 几乎清一色是 64 位 x86-64/AArch64，在该平台上两者对齐均为 8 B，单测永远不会暴露问题。
- **动态如何捕获**：使用 `cargo +nightly miri test --target i686-unknown-linux-gnu` 跨目标解释执行（无需真实 32 位硬件），Miri 按目标数据布局校验每次原子访问对齐，直接拦下非对齐指针解引用。
- **修复教训**：`0.8.7` 在 `fetch_*` 内部补齐 `can_transmute`（显式校验尺寸相等且 `align_of::<T>() >= align_of::<Atomic*>()`），不满足时回退到 97 分片的 `SeqLock` 同步路径。

![三起真实 RustSec 漏洞对应的静态盲区与动态捕获工具](assets/23-miri-sanitizers-profiling-diagnostics/fig-08.svg)

---

## 第 6 章 · Runbook：Rust 验证门禁与线上故障排障清单

遇到异常或审查含 `unsafe` 的 crate 时，按下方决策树先分流再执行清单，避免在错误工具上空耗时间。单命令可复现探针见仓库 `probes/`（含 `size_of`/niche、Miri Stacked vs Tree Borrows、ASan/TSan、`--emit=llvm-ir` 与 `panic=unwind/abort` 对比）。

![Rust 线上故障与 unsafe 审计排障选型决策树](assets/23-miri-sanitizers-profiling-diagnostics/fig-09.svg)

### 6.1 CI 安全与 UB 门禁清单

- [ ] **凡含 `unsafe` 的纯 Rust crate 必接 Miri**：在 CI 跑 `cargo +nightly miri test`，确认零未初始化读、零对齐违例、零数据竞争；若存在复杂裸指针重借用，追加 `MIRIFLAGS="-Zmiri-tree-borrows"` 交叉核对。
- [ ] **跨平台底层库补跑 32 位与大端目标 Miri**：针对手写内存布局或原子封装的 crate，增加 `--target i686-unknown-linux-gnu`（及按需大端 target）防 `RUSTSEC-2022-0041` 类 ABI 盲区。
- [ ] **含 C/C++ FFI 或系统调用的集成测试跑 ASan + `-Zbuild-std`**：统一插桩 Rust 业务代码、标准库与 C 依赖，在 Linux 上开启默认 LSan 兼查内存泄漏。
- [ ] **自定义同步原语与无锁数据结构跑 TSan + `-Zbuild-std`**：确保同步边界全量插桩，消除 `Arc`/`Mutex` 漏同步导致的误报与漏报。
- [ ] **定期执行 `cargo audit` 与 `cargo deny`**：把 RustSec 漏洞库接入 PR 门禁，第一时间拦截传递依赖中的 `unsafe` 缺陷。

### 6.2 线上性能剖析与崩溃排障清单

- [ ] **建立独立 `[profile.profiling]` 构建基线**：继承 `release`，配置 `debug = "line-tables-only"`、`strip = "none"` 与 `-C force-frame-pointers=yes`，确保上线二进制随时可抓完整火焰图而不折断。
- [ ] **CPU 热点先采 99 Hz 硬件火焰图**：使用 `perf record -F 99 -g --call-graph fp` 或 `cargo flamegraph`，严禁在 Debug 构建下做任何性能结论。
- [ ] **RSS 增长先分「峰值留存」与「高频短命分配」**：预发/回放环境用 `dhat-rs` 对照 `At t-gmax` 与 `Total`，线上常驻环境用 `jemalloc` 概率堆采样（`lg_prof_sample:19`）拉堆火焰图。
- [ ] **高尾延迟低 CPU 时切入 `tokio-console`**：通过独立 feature 在单台灰度实例开启 `tokio_unstable` + `console-subscriber`，按 `Busy` 耗时抓同步阻塞任务、按 `Polls/s` 抓唤醒风暴。
- [ ] **明确 `panic` 策略并与运维模型对齐**：多线程多租户服务需单任务隔离选 `panic = "unwind"` 并统一 `set_hook` 结构化落盘；由外层进程守护重启的 CLI/边缘节点选 `panic = "abort"` 节省 10%–15% 体积。
- [ ] **生产默认拆分 `RUST_BACKTRACE` 与 `RUST_LIB_BACKTRACE`**：崩溃时开启 `RUST_BACKTRACE=1` 保留现场，常规路径若错误库调用 `Backtrace::capture()` 则设 `RUST_LIB_BACKTRACE=0`，避免高频错误路径抓栈打满 CPU。
- [ ] **严禁在 `Drop::drop` 中无保护 `unwrap()`**：先判断 `std::thread::panicking()`，避免展开链路中触发 double panic 绕过 `catch_unwind` 直接杀掉整个进程。

## 已知局限与修订记录

- **版本基线**：本文源码路径与枚举定义（`BorTag`、`FrameState`、`PermissionPriv`、`GLOBAL_PANIC_COUNT`、`sanitizer.md`）均核对于 Rust `1.91.1`（commit `ed61e7d7e`）。Miri 的 Tree Borrows 与 GenMC 模块仍在快速演进，标志名与默认策略可能随后续 Nightly 变动。
- **Sanitizer 稳定度**：截至 Rust 1.91.1，`-Zsanitizer=...` 与 `-Zbuild-std` 仍属 Nightly 不稳定特性（跟踪 issue `#39699`、`#89653`），稳定版工具链不可直接启用；生产环境仅评估 CFI/KCFI/MTE 等前向/硬件加固类，勿将 ASan/TSan 直接推向公网全量流量。
- **开销算式**：第 4.3 节对比表中的体积比例与 99 Hz 采样耗时为按机制构造的【示意】量级，实际二进制膨胀与采样开销取决于单态化密度、LTO 级别、内核版本与 CPU 架构，上线前应在目标硬件实测。

## 延伸阅读

- [Rust Performance Book: Profiling](https://nnethercote.github.io/perf-book/profiling.html) — Nicholas Nethercote 维护的 Rust 性能剖析工具全景指南。
- [Tree Borrows 详解](https://perso.crans.org/vanille/treebor/) — Neven Villani 对 Tree Borrows 六态权限机与 Protector 规则的完整说明。
- [The Rust Unstable Book: sanitizer](https://github.com/rust-lang/rust/blob/1.91.1/src/doc/unstable-book/src/compiler-flags/sanitizer.md) — Rust 1.91.1 全部 Sanitizer 支持目标矩阵与跨语言链接指南。

## 参考文献

[1] The Rust Project Developers. Miri: An Interpreter for Rust's Mid-Level Intermediate Representation (2025) [https://github.com/rust-lang/miri](https://github.com/rust-lang/miri)

[2] The Rust Project Developers. Rust 1.91.1 Source: src/tools/miri/src/borrow_tracker/mod.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/borrow_tracker/mod.rs](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/borrow_tracker/mod.rs)

[3] The Rust Project Developers. Rust 1.91.1 Source: src/tools/miri/src/borrow_tracker/stacked_borrows/mod.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/borrow_tracker/stacked_borrows/mod.rs](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/borrow_tracker/stacked_borrows/mod.rs)

[4] The Rust Project Developers. Rust 1.91.1 Source: src/tools/miri/src/borrow_tracker/tree_borrows/perms.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/borrow_tracker/tree_borrows/perms.rs](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/borrow_tracker/tree_borrows/perms.rs)

[5] The Rust Project Developers. Rust 1.91.1 Source: src/tools/miri/src/concurrency/data_race.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/concurrency/data_race.rs](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/concurrency/data_race.rs)

[6] The Rust Project Developers. Rust 1.91.1 Source: src/tools/miri/src/concurrency/vector_clock.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/concurrency/vector_clock.rs](https://github.com/rust-lang/rust/blob/1.91.1/src/tools/miri/src/concurrency/vector_clock.rs)

[7] The Rust Project Developers. Rust 1.91.1 Unstable Book: compiler-flags/sanitizer.md (2025) [https://github.com/rust-lang/rust/blob/1.91.1/src/doc/unstable-book/src/compiler-flags/sanitizer.md](https://github.com/rust-lang/rust/blob/1.91.1/src/doc/unstable-book/src/compiler-flags/sanitizer.md)

[8] The Rust Project Developers. Tracking Issue for Sanitizer Support (#39699) (2017) [https://github.com/rust-lang/rust/issues/39699](https://github.com/rust-lang/rust/issues/39699)

[9] The Rust Project Developers. Tracking Issue for LLVM CFI Support (#89653) (2021) [https://github.com/rust-lang/rust/issues/89653](https://github.com/rust-lang/rust/issues/89653)

[10] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/panicking.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/panicking.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/panicking.rs)

[11] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/backtrace.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/backtrace.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/backtrace.rs)

[12] The Rust Project Developers. Rust 1.91.1 Source: library/panic_unwind/src/gcc.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/panic_unwind/src/gcc.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/panic_unwind/src/gcc.rs)

[13] The Rust Project Developers. Rust 1.91.1 Source: library/panic_abort/src/lib.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/panic_abort/src/lib.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/panic_abort/src/lib.rs)

[14] The Rust Project Developers. Rust Standard Library: std::panic::set_hook (2025) [https://doc.rust-lang.org/std/panic/fn.set_hook.html](https://doc.rust-lang.org/std/panic/fn.set_hook.html)

[15] The Rust Project Developers. The rustc Book: Codegen Options (2025) [https://doc.rust-lang.org/rustc/codegen-options/index.html](https://doc.rust-lang.org/rustc/codegen-options/index.html)

[16] The Rust Project Developers. The Cargo Book: Profiles (2025) [https://doc.rust-lang.org/cargo/reference/profiles.html](https://doc.rust-lang.org/cargo/reference/profiles.html)

[17] The Rust Project Developers. Rust Standard Library: std::backtrace (2025) [https://doc.rust-lang.org/std/backtrace/index.html](https://doc.rust-lang.org/std/backtrace/index.html)

[18] Ralf Jung, Hoang-Hai Dang, Jeehoon Kang, and Derek Dreyer. Stacked Borrows: An Aliasing Model for Rust (POPL 2020) [https://plv.mpi-sws.org/rustbelt/stacked-borrows/](https://plv.mpi-sws.org/rustbelt/stacked-borrows/)

[19] The Rust Project Developers. The Rust Reference: Behavior Considered Undefined (2025) [https://doc.rust-lang.org/reference/behavior-considered-undefined.html](https://doc.rust-lang.org/reference/behavior-considered-undefined.html)

[20] Neven Villani, Johannes Hostert, Derek Dreyer, and Ralf Jung. Tree Borrows: A New Aliasing Model for Rust (PLDI 2025) [https://perso.crans.org/vanille/treebor/](https://perso.crans.org/vanille/treebor/)

[21] flamegraph-rs. cargo-flamegraph: Easy Flamegraphs for Rust Projects (v0.6.15) [https://github.com/flamegraph-rs/flamegraph](https://github.com/flamegraph-rs/flamegraph)

[22] Nicholas Nethercote. dhat-rs: Heap Profiling and Ad Hoc Profiling for Rust (0.3.3) [https://github.com/nnethercote/dhat-rs](https://github.com/nnethercote/dhat-rs)

[23] Tokio Contributors. tokio-console: A Debugger for Async Rust (console-subscriber v0.5.0) [https://github.com/tokio-rs/console](https://github.com/tokio-rs/console)

[24] Nicholas Nethercote. The Rust Performance Book: Profiling (2025) [https://nnethercote.github.io/perf-book/profiling.html](https://nnethercote.github.io/perf-book/profiling.html)

[25] LLVM Project. Clang Documentation: AddressSanitizer (2025) [https://clang.llvm.org/docs/AddressSanitizer.html](https://clang.llvm.org/docs/AddressSanitizer.html)

[26] LLVM Project. Clang Documentation: ThreadSanitizer (2025) [https://clang.llvm.org/docs/ThreadSanitizer.html](https://clang.llvm.org/docs/ThreadSanitizer.html)

[27] LLVM Project. Clang Documentation: MemorySanitizer (2025) [https://clang.llvm.org/docs/MemorySanitizer.html](https://clang.llvm.org/docs/MemorySanitizer.html)

[28] RustSec Advisory Database. RUSTSEC-2021-0130: Use After Free in lru Crate (CVE-2021-45720) (2021) [https://rustsec.org/advisories/RUSTSEC-2021-0130.html](https://rustsec.org/advisories/RUSTSEC-2021-0130.html)

[29] RustSec Advisory Database. RUSTSEC-2021-0124: Data Race When Sending and Receiving After Closing a tokio oneshot Channel (CVE-2021-45710) (2021) [https://rustsec.org/advisories/RUSTSEC-2021-0124.html](https://rustsec.org/advisories/RUSTSEC-2021-0124.html)

[30] RustSec Advisory Database. RUSTSEC-2022-0041: Unsoundness of crossbeam-utils AtomicCell<*64> Arithmetics on 32-bit Targets (CVE-2022-23639) (2022) [https://rustsec.org/advisories/RUSTSEC-2022-0041.html](https://rustsec.org/advisories/RUSTSEC-2022-0041.html)

---

上一篇：[RS-22｜编译器与规格｜声明宏、过程宏与 proc-macro2/quote/syn](./22-macros-decl-proc.md) · [目录](./README.md) · 下一篇：[RS-00｜索引｜Rust 源码长卷：地图、篇目与阅读路径](./README.md)
