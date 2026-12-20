# RS-14｜并发与同步｜atomic、内存序与 happens-before

> **一句话**：Rust 的无锁并发直接承袭 C++20 内存模型（省略 `consume`），在 Rust 1.91.1 的 `library/core/src/sync/atomic.rs` 中借五档 `Ordering`、访问级（access-based）竞争定义与底层内在函数，将跨线程因果可见性编码进编译期与硬件指令边界。
>
> 🎯 **这篇文档解决什么问题**：
> - 用 `Ordering::Relaxed` 拼出的自旋计数或状态热切，在 x86-64 CI 跑百万轮全绿，迁到 ARM64（Apple M1 / AWS Graviton）后每 400 万次稳定丢失 11,745–17,847 次更新（0.29%–0.45%）；
> - 紧凑排布的 `AtomicU64` 计数器数组虽由不同核心读写不同元素，10 亿次 `load(Relaxed)` 却从 0.25–0.35 ns/op 恶化至 0.50–3.00 ns/op（最高慢 10.0×）；
> - 手写 `AtomicBool` 自旋锁替代 Linux `std::sync::Mutex`，无竞争未显著提速（Linux futex 锁已压至 8.0–12.0 ns/op），超核抢占时一次 4 ms 时间片反白烧 16.0 ms 核时；
> - 误信 `compiler_fence(SeqCst)` 可阻止 CPU 乱序，或拿 `fence(Acquire)` 同步非原子 `read_volatile`，亦或混用 `SeqCst` 与非 `SeqCst` 读写却以为共享全局全序。
>
> 使用方式：第 1 章剖析 C++20 继承关系、access-based 语义与五档 `Ordering`；第 2 章拆解强弱 CAS、`fetch_add`/`fetch_update` 与 ABA 版本算术；第 3 章对照 x86-64 TSO 与 ARM64 汇编、伪共享与栅栏；第 4 章实现最小 `SpinLock` 并标定与 futex `Mutex` 的边界；第 5 章复盘 `spin`、`heapless`、`crossbeam` 与 LLVM AArch64 LSE 真实事故及迁移推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **Rust 原子遵循 C++20 的 access-based 变体，五档 `Ordering` 自 1.0 稳定至今**：`library/core/src/sync/atomic.rs`（Rust 1.91.1）继承 C++20 `intro.races` 并省略 `memory_order_consume`，借 `Relaxed`、`Release`、`Acquire`、`AcqRel`、`SeqCst` 定义跨线程 happens-before [[2]](https://doc.rust-lang.org/std/sync/atomic/index.html)[[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/sync/atomic.rs)。按单次访问判竞争使 Rust 允许并发原子读与非原子读，但禁止未同步混合宽度写与只读页非常规原子访问 [[1]](https://doc.rust-lang.org/nomicon/atomics.html)。
- **十年演进补齐了定宽整数、CAS 闭包与严格指针 provenance**：Rust 1.10 引入双序 `compare_exchange`/`compare_exchange_weak`，Rust 1.34 稳定 8–64 位全部定宽整数原子 [[11]](https://blog.rust-lang.org/2019/04/11/Rust-1.34.0/)，Rust 1.45 稳定 `fetch_update`/`fetch_min`/`fetch_max` [[12]](https://releases.rs/docs/1.45.0/)，Rust 1.50 弃用 `compare_and_swap` [[13]](https://releases.rs/docs/1.50.0/)，Rust 1.75 稳定 `from_ptr` [[14]](https://blog.rust-lang.org/2023/12/28/Rust-1.75.0/)，Rust 1.91 稳定 `AtomicPtr::fetch_ptr_add`/`fetch_byte_add`/`fetch_or` 等保 provenance 方法 [[15]](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/)；泛型 `Atomic<T>`（`#130539`）与 `AtomicU128`（`#99069`）仍在 Nightly [[16]](https://github.com/rust-lang/rust/issues/130539)。
- **x86-64 与 ARM64 对内存序的硬件收费位置恰好相反**：x86-64 TSO 下普通 `MOV` 免费自带 `Acquire`/`Release`，RMW 的 `AcqRel` 与 `SeqCst` 同为 `LOCK ADD`/`LOCK CMPXCHG`，仅 `store(SeqCst)` 升为 `XCHG` [[7]](https://mara.nl/atomics/hardware.html)[[18]](https://preshing.com/20120930/weak-vs-strong-memory-models/)。ARM64 上 `Relaxed` 走廉价 `LDR`/`STR`，而 `Acquire`/`Release`/`AcqRel` 发射的 `LDAR`/`STLR`/`LDAXR`+`STLXR`（或 LSE `CASAL`/`LDADDAL`）已满足 `SeqCst`，因此 ARM64 上 `Acquire`/`Release` 与 `SeqCst` 同价 [[7]](https://mara.nl/atomics/hardware.html)。
- **缓存行伪共享与盲目自旋比内存序档位更常拖垮多核吞吐**：Mara Bos 10 亿次 `AtomicU64::load(Relaxed)` 实测（`calc/14.py` 折算）中，同 64 B 缓存行后台写入使读延迟在旧 x86-64 从 0.30 升至 3.00 ns/op（10.0×），新 AMD 从 0.25 升至 0.65 ns/op（2.6×，剩余吞吐 38.5%），Apple M1 从 0.35 升至 0.50 ns/op（+42.9%） [[7]](https://mara.nl/atomics/hardware.html)。4 核 8 线程下自旋锁遇单次 4 ms 抢占白烧 16.0 ms 核时，等价于 200 万次 Linux futex `Mutex` 加锁 [[8]](https://mara.nl/atomics/building-locks.html)。
- **x86-64 强序持续掩盖弱序缺陷，事故覆盖用户库直至 LLVM 后端**：`spin::RwLock` `Drop` 写 `Relaxed`（`RUSTSEC-2019-0013` / `CVE-2019-16137`） [[20]](https://rustsec.org/advisories/RUSTSEC-2019-0013.html)、`crossbeam` `MsQueue` 与 `SeqLock` 失同步（`RUSTSEC-2022-0029`、`#859`） [[22]](https://rustsec.org/advisories/RUSTSEC-2022-0029.html)[[23]](https://github.com/crossbeam-rs/crossbeam/issues/859)、`heapless::spsc::Spsc::peek` 漏 `Acquire`（`RUSTSEC-2026-0575`） [[21]](https://rustsec.org/advisories/RUSTSEC-2026-0575.html) 与 LLVM AArch64 LSE `SWP` 改写零寄存器破坏 `DMB LD`（`llvm#102139`） [[24]](https://github.com/llvm/llvm-project/pull/102139) 共同说明：弱序验证需结合 Miri、Loom 与 ARM64 实机 [[25]](https://github.com/tokio-rs/loom)[[26]](https://github.com/rust-lang/miri)。

沿着「结构、时序、成本、演进」四维，本篇落在无锁原子与内存模型层：拆解 `core::sync::atomic` 布局、happens-before 与 LL/SC 状态机，以 `calc/14.py` 复算伪共享倍率、M1 乱序丢数、ABA 回绕与自旋抢占代价，并串起 Rust 1.0 至 1.91.1 演进（阅读地图对照《Rust 语言圣经》[[3]](https://github.com/sunface/rust-course) 与 Rustonomicon [[1]](https://doc.rust-lang.org/nomicon/atomics.html)，细节以 Rust 1.91.1 源码核实）。边界：`Send`/`Sync` 与 `Mutex`/`channel` 见 [RS-13](./13-send-sync-mutex-channel.md)，`UnsafeCell` 见 [RS-15](./15-cell-unsafe-cell-interior-mut.md)，`Arc` 释序见 [RS-18](./18-box-rc-arc-weak.md)，指针与 `repr` 见 [RS-19](./19-unsafe-pointer-layout.md)，Go 对照见 [GS-14](https://zyaochen.github.io/go-source-scroll/14-sync-primitives/) 与 [GS-22](https://zyaochen.github.io/go-source-scroll/22-race-perf-testing/)。

![Rust 原子四代演进：从基础原语到 provenance 指针](assets/14-atomics-memory-ordering/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 五档 `Ordering` 边界在哪、为何无 `consume`、混合宽度为何 UB | C++20 access-based 模型、happens-before、`UnsafeCell` | `rustc`、`miri` |
| 第 2 章 | `compare_exchange_weak` 为何伪失败、`fetch_update` 为何重跑闭包 | LL/SC 独占监视器、强弱 CAS、ABA 版本打包 | `loom`、`cargo-asm` |
| 第 3 章 | `AcqRel` 与 `SeqCst` 在 x86/ARM64 上差哪条指令、伪共享有多贵 | TSO vs 弱序、`LDAR`/`STLR`/`CASAL`、MESI、栅栏 | `cargo-asm`、`perf c2c` |
| 第 4 章 | 手写 `AtomicBool` 自旋锁比 `std::sync::Mutex` 快多少、何时会雪崩 | TTAS 轮询、`hint::spin_loop`、抢占核时损耗 | `cargo bench`、`perf` |
| 第 5 章 | 真实 Rust 生态在内存序与后端代码生成上踩过哪些坑 | `spin`、`heapless`、`crossbeam` 与 LLVM `SWP` 事故 | `cargo audit`、`miri` |
| 第 6 章 | 值班与合入前怎样审计原子代码与定位缓存行冲突 | 12 项量化门禁、弱序验证与汇编核对清单 | `cargo audit`、`perf c2c` |

---

## 第 1 章 · Rust 原子内存模型：C++20 继承、access-based 语义与五档 `Ordering`

原子类型的职责不止「单次读写不可撕裂」，更核心的作用是在编译器重排与多核乱序执行之间钉死因果契约，界定一处普通内存写入何时对另一线程必然可见。

### 1.1 access-based 内存模型、`UnsafeCell` 布局与混合粒度/只读页红线

`library/core/src/sync/atomic.rs`（Rust 1.91.1）在模块头注明：Rust 原子沿用 C++20 `intro.races` 规则并省略 `memory_order_consume` [[2]](https://doc.rust-lang.org/std/sync/atomic/index.html)[[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/sync/atomic.rs)。与 C++ 按对象划分原子/非原子区域不同，Rust 是基于访问（access-based）的模型——持有 `&AtomicUsize` 近似 C++20 的临时 `atomic_ref`，但在只读场景更宽松：Rust 允许不同线程对同一地址并发执行原子读与非原子读，因为纯读之间无写冲突。

所有原子类型底层均是对 `UnsafeCell<T>` 的精确对齐封装，并强制对齐等于尺寸（即使 32 位 x86 上普通 `u64` 仅 4 B 对齐，`AtomicU64` 仍强制 8 B 对齐）：

```rust
// library/core/src/sync/atomic.rs (Rust 1.91.1 节选)
#[repr(C, align(1))]
pub struct AtomicBool { v: UnsafeCell<u8> }
unsafe impl Sync for AtomicBool {}

#[cfg_attr(target_pointer_width = "64", repr(C, align(8)))]
pub struct AtomicPtr<T> { p: UnsafeCell<*mut T> }
unsafe impl<T> Send for AtomicPtr<T> {}
unsafe impl<T> Sync for AtomicPtr<T> {}

#[unstable(feature = "generic_atomic", issue = "130539")]
pub type Atomic<T> = <T as AtomicPrimitive>::AtomicInner;
```

该模型划出三条直接触发未定义行为（UB）的红线：

1. **未同步的数据竞争**：两线程访问重叠字节区间、至少一方为写且至少一方为非原子访问，且无 happens-before（失败的 `compare_exchange` 不计为写）。
2. **未同步的混合宽度原子访问**：例如将 `&AtomicU16` 强转为 `&AtomicU8` 后并发写，即便两侧皆为原子操作仍属 UB；只有先借 `thread::join` 或 `Release`/`Acquire` 建立 happens-before 才允许切换宽度。
3. **只读内存页上的原子访问**：因部分架构以 CAS 模拟宽原子读，对只读映射页或常量区做原子操作原则上全为 UB；唯一豁免是「足够小」的 `Relaxed` 读（`x86`/`arm`/`riscv32` 等 32 位目标 ≤ 4 B，`x86_64`/`aarch64`/`riscv64` 等 64 位目标 ≤ 8 B）。若需对只读页做获取读，可改用小宽度 `load(Relaxed)` 配 `fence(Acquire)`。

所有标准库原子类型只要在当前目标存在，即保证 lock-free（不偷挂全局锁），但不保证 wait-free（如部分平台的 `fetch_or` 以 CAS 循环展开）。跨平台代码可用 `#[cfg(target_has_atomic = "64")]` 检测宽度（32 位 PowerPC/MIPS 无 `AtomicU64`，`thumbv6m` 仅有 `load`/`store` 无 CAS）。由 `calc/14.py` 汇总 Rust 1.91.1 布局与版次：

| 原子类型 | 尺寸 | 对齐 | 稳定版本与演进备注 |
|---|---:|---:|---|
| `AtomicBool` | 1 B | 1 B | Rust 1.0；RISC-V/LoongArch 借 `EMULATE_ATOMIC_BOOL` 避字节 LL/SC |
| `AtomicU8` / `AtomicI8` | 1 B | 1 B | Rust 1.34（`integer_atomics_stable`） [[11]](https://blog.rust-lang.org/2019/04/11/Rust-1.34.0/) |
| `AtomicU16` / `AtomicI16` | 2 B | 2 B | Rust 1.34 |
| `AtomicU32` / `AtomicI32` | 4 B | 4 B | Rust 1.34 |
| `AtomicU64` / `AtomicI64` | 8 B | 8 B | Rust 1.34（需 `target_has_atomic = "64"`） |
| `AtomicUsize` / `AtomicPtr<T>` | 8 B（64 位） | 8 B | Rust 1.0；1.75 `from_ptr` [[14]](https://blog.rust-lang.org/2023/12/28/Rust-1.75.0/)；1.91 `AtomicPtr::fetch_*` [[15]](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/) |
| `AtomicU128` / `AtomicI128` | 16 B | 16 B | Nightly `#99069`；对应 x86 `CMPXCHG16B` 与 ARM64 `CASP` |

Rust 1.91.1 同时在 Nightly 推进泛型 `Atomic<T>`（`#130539`）以收拢 13 个分散类型并适配 FFI 别名 [[16]](https://github.com/rust-lang/rust/issues/130539)，`from_mut`（`#76314`）探索对独占可变引用零成本借出原子视图。

### 1.2 happens-before、synchronizes-with 与五档 `Ordering` 边界

抽象内存模型不直接描述写缓冲或缓存失效队列，而以偏序关系 happens-before 定义可见性 [[5]](https://mara.nl/atomics/memory-ordering.html)。单线程按程序顺序成立 happens-before；跨线程除 `spawn`/`join` 与互斥锁解加锁外，只有配对的原子操作能构造 synchronizes-with 边，并经传递性连接起写前与读后的普通内存读写 [[17]](https://preshing.com/20120913/acquire-and-release-semantics/)。

`Ordering` 是 `#[non_exhaustive]` 枚举，五档语义如下：

- **`Ordering::Relaxed`**：仅保证原子操作不可撕裂，且所有线程对单个变量的修改序列达成全局一致（modification order），绝不建立任何跨线程 happens-before [[5]](https://mara.nl/atomics/memory-ordering.html)。适用于纯统计计数、单调 ID 分配与无伴随数据的停止位。
- **`Ordering::Release`（写与 RMW）**：单向可渗透半屏障——程序序中排在其之前的全部读写不可下移越过它（写不出过去），但排在其后的读写允许上移 [[17]](https://preshing.com/20120913/acquire-and-release-semantics/)[[19]](https://www.kernel.org/doc/Documentation/memory-barriers.txt)。用于 RMW 时，读半部退化为 `Relaxed`。
- **`Ordering::Acquire`（读与 RMW）**：反方向单向半屏障——程序序中排在其之后的全部读写不可上移越过它（读不到未来） [[19]](https://www.kernel.org/doc/Documentation/memory-barriers.txt)。当一次 `Acquire` 读观测到某次 `Release` 写（或从该写延续出的连续 RMW 链，即 release sequence）写入的值时，确立 synchronizes-with，令写前全部普通数据对读后可见。用于 RMW 时，写半部退化为 `Relaxed`。
- **`Ordering::AcqRel`（仅 RMW 与 `fence`）**：对 RMW 的读半部施 `Acquire`、写半部施 `Release`，常见于锁交接与引用计数归零。
- **`Ordering::SeqCst`**：在拥有对应 `Acquire`/`Release`/`AcqRel` 语义之上，额外保证全部 `SeqCst` 操作存在全线程一致的单一全局全序 [[5]](https://mara.nl/atomics/memory-ordering.html)。

![Release-Acquire 铸成跨线程因果边，Relaxed 放任乱序](assets/14-atomics-memory-ordering/fig-02.svg)

两类常见 `SeqCst` 误区需厘清：其一，若线程 1 用 `store(Release)` 而线程 2 用 `load(SeqCst)`，非 `SeqCst` 写并不进入全局全序，经典的 Store-Buffering（两线程分别先写 X 读 Y、先写 Y 读 X 以排除双 0）需四处操作全标 `SeqCst` 才成立；其二，`SeqCst` 不会给读赋予 Release、也不会给写赋予 Acquire，仍需成对设计协议 [[5]](https://mara.nl/atomics/memory-ordering.html)。至于 Rust 省略 C++ `memory_order_consume`，是因为数据依赖链极易被常规优化抹平，主流编译器早已将其提升为 `Acquire`，标准库索性不暴露虚幻优化 [[1]](https://doc.rust-lang.org/nomicon/atomics.html)。

![原子类型与缓存行对齐：8 个裸计数器挤进同一 64 B 行](assets/14-atomics-memory-ordering/fig-03.svg)

### 1.3 非法内存序组合的运行期 panic 与单调性放宽

因 `Ordering` 是单一枚举，语义非法的参数组合在 `library/core/src/sync/atomic.rs` 的 `#[inline]` 分派函数中直接 `panic!` [[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/sync/atomic.rs)：

```rust
// library/core/src/sync/atomic.rs (Rust 1.91.1 节选)
unsafe fn atomic_store<T: Copy>(dst: *mut T, val: T, order: Ordering) {
    unsafe {
        match order {
            Relaxed => intrinsics::atomic_store::<T, { AO::Relaxed }>(dst, val),
            Release => intrinsics::atomic_store::<T, { AO::Release }>(dst, val),
            SeqCst  => intrinsics::atomic_store::<T, { AO::SeqCst }>(dst, val),
            Acquire => panic!("there is no such thing as an acquire store"),
            AcqRel  => panic!("there is no such thing as an acquire-release store"),
        }
    }
}
unsafe fn atomic_load<T: Copy>(dst: *const T, order: Ordering) -> T {
    unsafe {
        match order {
            Relaxed => intrinsics::atomic_load::<T, { AO::Relaxed }>(dst),
            Acquire => intrinsics::atomic_load::<T, { AO::Acquire }>(dst),
            SeqCst  => intrinsics::atomic_load::<T, { AO::SeqCst }>(dst),
            Release => panic!("there is no such thing as a release load"),
            AcqRel  => panic!("there is no such thing as an acquire-release load"),
        }
    }
}
```

同样，`fence(Relaxed)` 与 `compiler_fence(Relaxed)` 直接 panic，`compare_exchange` 的失败序拒绝 `Release` 与 `AcqRel`（失败无写入，只接受 `Relaxed`/`Acquire`/`SeqCst`）。相比 C++11 曾要求 CAS 失败序不强于成功序，Rust 1.91.1 对齐 C++17 放开了 15 种合法组合（如 `(Relaxed, Acquire)`、`(Release, Acquire)`）；因内在函数按常量泛型 `AO` 单态化，常量传播即可删净死分支，配合 `clippy::invalid_atomic_ordering` 可在编译期拦截非法传参。

---

## 第 2 章 · RMW 原语拆解：CAS、Weak CAS、`fetch_add` 与 `fetch_update`

仅靠分离的 `load` 与 `store` 无法实现并发安全的「读-判-写」。Read-Modify-Write（RMW）将读、算、写压成原子步，是无锁结构与互斥原语的底座。

### 2.1 `compare_exchange` 与 `compare_exchange_weak`：x86 CAS vs ARM64 LL/SC

Rust 1.0 仅有单序 `compare_and_swap(current, new, order)`，靠 `strongest_failure_ordering` 隐式推演失败序，无法表达「成功 `Release`、失败 `Relaxed`」且返回值不便判成败。Rust 1.10 引入返回 `Result<T, T>` 的双序 `compare_exchange` 与 `compare_exchange_weak`，Rust 1.50 正式弃用 `compare_and_swap` [[13]](https://releases.rs/docs/1.50.0/)。

强弱 CAS 的分叉源自两派 CPU 原子实现 [[4]](https://mara.nl/atomics/atomics.html)[[7]](https://mara.nl/atomics/hardware.html)：

- **CAS 架构（x86-64 与 ARMv8.1+ LSE）**：硬件提供单指令比较交换（x86 `LOCK CMPXCHG`、ARMv8.1 LSE `CAS`/`CASAL`），值匹配即写入，无伪失败。
- **LL/SC 架构（ARMv8.0、ARMv7、RISC-V、PowerPC）**：以 Load-Linked / Store-Conditional 双指令加本地独占监视器实现——如 ARM64 v8.0 先用 `LDAXR` 读旧值并标记缓存行地址，比较相等后用 `STLXR` 条件写回。若期间发生中断、同缓存行被别核写入或上下文切换，独占标记失效，`STLXR` 哪怕值未变也返回失败码 1，即伪失败（spurious failure） [[7]](https://mara.nl/atomics/hardware.html)。

![ARM64 LL/SC 独占监视器状态机与 Weak CAS 伪失败环](assets/14-atomics-memory-ordering/fig-04.svg)

因此，单次分支判定选 `compare_exchange`（LLVM 在 LL/SC 上内嵌伪失败重试循环）；若业务本就在 `loop` 中重试（如自旋、计数更新），选 `compare_exchange_weak` 可省去多余内层循环分支，且在 x86-64 与 ARMv8.1+ `+lse` 上自动退化为与强 CAS 相同的单指令。此外，Rust 1.91.1 源码 `atomic.rs` 通过 `EMULATE_ATOMIC_BOOL` 为无字节原子指令的 RISC-V/LoongArch 做特化：将 `AtomicBool::compare_exchange` 按 `current == new` 分别转为 `fetch_or(false)` 或 `swap(new)`，避开字节移位 LL/SC 循环 [[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/sync/atomic.rs)。

按 `calc/14.py` 计算几何分布期望尝试次数 $`E[\text{tries}] = 1 / (1 - p)`$：综合冲突与伪失败率 $`p`$ 为 5.0%、20.0%、50.0%、80.0% 时，平均 CAS 次数依次为 1.05、1.25、2.00 与 5.00 次。高争用下需配合退避或改用专用无循环硬件 RMW。

### 2.2 无条件 RMW、`fetch_update` 闭包循环与 Rust 1.91 provenance 指针操作

对于加减、位运算、交换或极值更新，专用 RMW（`fetch_add`/`fetch_sub`/`swap`/`fetch_and`/`or`/`xor`/`nand`、Rust 1.45 稳定的 `fetch_min`/`fetch_max` [[12]](https://releases.rs/docs/1.45.0/)、Rust 1.81 的 `AtomicBool::fetch_not`）在 x86-64 上编译为单条 `LOCK XADD`/`XCHG`，在 ARMv8.1+ LSE 上编译为单条 `LDADDAL`/`SWPAL`，杜绝 CAS 活锁饥饿 [[7]](https://mara.nl/atomics/hardware.html)。

需要条件更新时，Rust 1.45 稳定的 `fetch_update`（Rust 1.53 补齐 `AtomicBool` 与 `AtomicPtr`）在 `atomic.rs` 第 3379–3392 行就是一层标准弱 CAS 循环 [[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/sync/atomic.rs)[[12]](https://releases.rs/docs/1.45.0/)：

```rust
// library/core/src/sync/atomic.rs (Rust 1.91.1 节选)
#[stable(feature = "no_more_cas", since = "1.45.0")]
pub fn fetch_update<F>(
    &self, set_order: Ordering, fetch_order: Ordering, mut f: F,
) -> Result<$int_type, $int_type>
where F: FnMut($int_type) -> Option<$int_type> {
    let mut prev = self.load(fetch_order);
    while let Some(next) = f(prev) {
        match self.compare_exchange_weak(prev, next, set_order, fetch_order) {
            x @ Ok(_) => return x,
            Err(next_prev) => prev = next_prev,
        }
    }
    Err(prev)
}
```

因为冲突或伪失败会反复调用闭包 `f`，`f` 只能是无 I/O、无日志副作用的纯值变换 [[4]](https://mara.nl/atomics/atomics.html)；Rust 1.91.1 也在 Nightly 引入 `try_update`/`update`（`#135894`）简化永不返回 `None` 的场景。

指针原子在 Rust 1.91.0（2025 年 10 月）迎来里程碑：稳定 `AtomicPtr::fetch_ptr_add`/`fetch_ptr_sub`/`fetch_byte_add`/`fetch_byte_sub`/`fetch_or`/`fetch_and`/`fetch_xor` [[15]](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/)。过去在指针低位打标志位（tagged pointer）需把指针转 `usize` 塞进 `AtomicUsize` 做位运算再转回，既擦除指针来源（provenance）又触发 Rust 1.91 新增的默认告警 `integer_to_ptr_transmutes`；新 API 直接在 `AtomicPtr<T>` 上原子读写标签位并保住 provenance。

### 2.3 ABA 问题与高位版本号打包算术

CAS 只核对比特相等，不感知地址期间是否被改走又改回。Treiber 无锁栈出栈时，若 T1 读到栈顶 `A` 与后继 `B` 后被切走，T2 弹出 `A`/`B`、释放 `B` 并将同地址重用的 `A` 重新入栈（此时 `A.next = C`），T1 醒来执行 `CAS(head, A, B)` 仍会成功，把已释放的 `B` 写回栈顶。

缓解 ABA 除延迟回收（Epoch-Based Reclamation / Hazard Pointer）外，常在 64 位字内拼接单调递增版本号（tag）。由 `calc/14.py` 按高频无锁队列 1,000 万次 CAS/s（$`10^7\ \text{ops/s}`$）复算各 tag 位宽的回绕周期 $`T_{\text{wrap}} = 2^b / 10^7`$：

| 版本号位宽 $`b`$ | 状态空间 $`2^b`$ | 10M ops/s 回绕周期 | 工程评估 |
|---:|---:|---:|---|
| 16 bit（48 位地址 + 16 位 tag） | 65,536 | 6.55 ms | 单次 OS 抢占（4–10 ms）内即可回绕撞车 |
| 24 bit（压缩索引 + 24 位 tag） | 16,777,216 | 1.68 s | 短命池勉强可用，长停顿仍不安全 |
| 32 bit（32 位索引 + 32 位代数） | 4,294,967,296 | 429.50 s（7.16 min） | 可覆盖常规调度抖动，难防数十分钟挂起 |
| 40 bit（24 位索引 + 40 位代数） | 1,099,511,627,776 | 109,951.16 s（30.54 h） | 常规周期可忽略；完整指针需待 Nightly `AtomicU128` |

16 位 tag 在 10M ops/s 下仅 6.55 ms 即回绕一圈，恰落入单次 Linux 时间片窗口，不能当作无条件 ABA 防线。

---

## 第 3 章 · 硬件落地与代价：x86-64 TSO vs ARM64 弱序、缓存行伪共享与 Fence

内存序是语言抽象，但跨架构正确性与真实吞吐由目标 CPU 的指令发射与缓存一致性协议决定。

### 3.1 指令级对照：x86-64 TSO 与 ARM64（ARMv8.0 LL/SC vs ARMv8.1 LSE）

硬件内存模型分强序与弱序两类 [[18]](https://preshing.com/20120930/weak-vs-strong-memory-models/)：x86-64（TSO）仅允许 Store→Load 重排，普通 `MOV` 读天然带 `Acquire`、普通 `MOV` 写天然带 `Release`；ARM64（AArch64）允许全部四种重排，需借 `LDAR`/`STLR` 或 `DMB ISH` 约束硬件 [[7]](https://mara.nl/atomics/hardware.html)。对照 Mara Bos 第 7 章逐项编译验证的汇编 [[7]](https://mara.nl/atomics/hardware.html)：

| Rust 原子操作 | x86-64 (TSO) | ARM64 v8.0 (LL/SC) | ARM64 v8.1+ (LSE) |
|---|---|---|---|
| `load(Relaxed)` | `mov eax, [rdi]` | `ldr w0, [x0]` | `ldr w0, [x0]` |
| `load(Acquire)` / `load(SeqCst)` | `mov eax, [rdi]` | `ldar w0, [x0]` | `ldar w0, [x0]` |
| `store(Relaxed)` / `store(Release)` | `mov [rdi], 0` | `str` / `stlr wzr, [x0]` | `str` / `stlr wzr, [x0]` |
| `store(SeqCst)` | `xor eax, eax; xchg [rdi], eax` | `stlr wzr, [x0]` | `stlr wzr, [x0]` |
| `fetch_add(10, Relaxed)` | `lock add [rdi], 10` | `ldxr` + `add` + `stxr` 循环 | `ldadd` |
| `fetch_add(10, AcqRel)` / `SeqCst` | `lock add [rdi], 10` | `ldaxr` + `add` + `stlxr` 循环 | `ldaddal` |
| `compare_exchange(..., AcqRel/SeqCst)` | `lock cmpxchg [rdi], edx` | `ldaxr` + `cmp` + `stlxr` 循环 | `casal` |
| `fence(Acquire)` / `fence(Release)` | 无指令 | `dmb ishld` / `dmb ish` | `dmb ishld` / `dmb ish` |
| `fence(SeqCst)` | `mfence` | `dmb ish` | `dmb ish` |

两条关键反直觉事实由此浮出：

1. **x86-64 上 `AcqRel` 与 `SeqCst` 的 RMW 发射同一条指令**：`LOCK ADD` 与 `LOCK CMPXCHG` 本身自带全序栅栏；x86-64 真正涨价的是 `store(SeqCst)`，它把 `MOV` 换成隐含 `LOCK` 的 `XCHG` 排空本地写缓冲，以阻止 Store→Load 越界，从而让 `load(SeqCst)` 得以保留普通 `MOV`。
2. **ARM64 上 `Acquire`/`Release`/`AcqRel` 与 `SeqCst` 发射同一组指令**：ARM64 的 `LDAR`/`STLR` 与 `-al` 变体按 RCsc 规范彼此禁止重排，本身即满足 `SeqCst`；ARM64 上唯一省硬件屏障的档位是 `Relaxed`。面向 Graviton 2+ / Apple Silicon 等 ARMv8.1+ 目标开启 `-C target-feature=+lse`，可将 `LDAXR`/`STLXR` 循环换为单指令 `CASAL`/`LDADDAL`，显著压低多核重试延迟。

![x86-64 TSO 与 ARM64 汇编落地对照：哪档序才真花钱](assets/14-atomics-memory-ordering/fig-05.svg)

### 3.2 缓存一致性协议与伪共享算术

多核 CPU 以缓存行（常见 64 B，Apple Silicon 为 128 B，x86 空间预取器常成对拉取形成 128 B 事实冲突域）为最小粒度执行 MESI 一致性协议 [[7]](https://mara.nl/atomics/hardware.html)。只要一核执行写或 RMW，总线即发 RFO 将其他核持有的整条缓存行置为 `Invalid` 并夺取独占 `Modified` 态。当两个逻辑无关字段落进同一缓存行时，写核会持续打废读核缓存副本，构成伪共享（false sharing）。

由 `calc/14.py` 折算 Mara Bos 第 7 章 10 亿次（$`10^9`$）`AtomicU64::load(Relaxed)` 基准 [[7]](https://mara.nl/atomics/hardware.html)：

| 实测平台（Mara Bos Ch.7，$`10^9`$ 次读） | 单线程 / 只读背景 | 同缓存行后台写入 | 慢化倍率 | 剩余吞吐占比 |
|---|---:|---:|---:|---:|
| 旧一代 x86-64 | 300 ms（0.30 ns/op） | 3,000 ms（3.00 ns/op） | 10.0×（+900.0%） | 10.0% |
| 较新 AMD x86-64 | 250 ms（0.25 ns/op） | 650 ms（0.65 ns/op） | 2.6×（+160.0%） | 38.5% |
| Apple M1（ARM64） | 350 ms（0.35 ns/op） | 500 ms（0.50 ns/op） | 1.4×（+42.9%） | 70.0% |

把数组元素套上 `#[repr(align(64))]`（或 128 B 对齐，如标准库 `mpmc/array.rs` 的 `CachePadded`）后，旧 x86-64 耗时立即回落至 300 ms（0.30 ns/op）。体积代价由 `calc/14.py` 复算：64 个紧凑 `AtomicU64` 占 512 B（每 64 B 行挤 8 个），`align(64)` 扩至 4,096 B（8.0×），`align(128)` 扩至 8,192 B（16.0×）。仅应对高频跨核写热变量施填充，避免挤爆末级缓存。

![MESI 缓存行独占失效把相邻核拉进伪共享乒乓](assets/14-atomics-memory-ordering/fig-06.svg)

### 3.3 `fence` 与 `compiler_fence`：跨线程屏障 vs 单线程信号/中断屏障

`core::sync::atomic::fence` 与 `compiler_fence` 在源码中分别映射至 `intrinsics::atomic_fence` 与 `intrinsics::atomic_singlethreadfence` [[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/sync/atomic.rs)：

- **`fence(order)` 的配对规则**：独立 `fence` 不能替代原子变量直接同步普通内存，仍需两端围绕同一原子变量配对——如线程 1 执行 `DATA = 42` → `fence(Release)` → `FLAG.store(true, Relaxed)`，线程 2 读到 `FLAG.load(Relaxed) == true` → `fence(Acquire)` → 读 `DATA` [[5]](https://mara.nl/atomics/memory-ordering.html)。其优势是按需付费：如 `Arc::drop` 先以 `fetch_sub(1, Release)` 递减计数，仅在归零时补一次 `fence(Acquire)`，免去前 $`N-1`$ 次的获取屏障开销。
- **`compiler_fence(order)` 的狭小边界**：对应 C/C++ `atomic_signal_fence`（Rust 1.21 稳定），在所有 CPU 上零机器码，只限制编译器重排，仅适用于同核异步打断场景（Unix 信号处理器、嵌入式 ISR），绝不可用于多核同步。

Mara Bos 第 7 章的经典反证直击要害：4 线程各循环 1,000,000 次（总预期 4,000,000 次），用 `AtomicBool` 自旋锁保护非原子式自增，刻意把锁操作降为 `Relaxed` 并加 `compiler_fence(Acquire/Release)` 隔离编译器重排，纯粹暴露 CPU 硬件乱序 [[7]](https://mara.nl/atomics/hardware.html)。由 `calc/14.py` 复算实测损失：

| 运行环境（4 线程 × 1,000,000 次） | 观测终值 | 丢失次数 | 丢失率 | 说明 |
|---|---:|---:|---:|---|
| x86-64（3 轮） | 4,000,000 / 4,000,000 / 4,000,000 | 0 | 0.00% | TSO 硬件静默掩盖错误 |
| Apple M1（2021 iMac, ARM64）第 1 轮 | 3,988,255 | 11,745 | 0.29% | `compiler_fence` 零指令，硬件乱序穿锁 |
| Apple M1（2021 iMac, ARM64）第 2 轮 | 3,982,153 | 17,847 | 0.45% | 同上 |
| Apple M1（2021 iMac, ARM64）第 3 轮 | 3,984,205 | 15,795 | 0.39% | 3 轮均值丢失 15,129 次（0.38%） |

---

## 第 4 章 · 从零写最小 `SpinLock`：TTAS、退避与 `std::sync::Mutex` 的实测边界

手写一把最小 `SpinLock` 既能串联 `Acquire`/`Release`、缓存行协议与架构退让指令，也能定量标清它相对现代 futex `Mutex` 的狭小边界。

### 4.1 最小 `AtomicBool` `SpinLock`、TTAS 优化与 `hint::spin_loop`

参照 Mara Bos 第 4 章设计，安全最小 `SpinLock<T>` 由 1 B `AtomicBool`、`UnsafeCell<T>` 与 RAII 守卫组成 [[6]](https://mara.nl/atomics/building-spinlock.html)：

```rust
use core::cell::UnsafeCell;
use core::hint::spin_loop;
use core::ops::{Deref, DerefMut};
use core::sync::atomic::{AtomicBool, Ordering};

pub struct SpinLock<T> { locked: AtomicBool, value: UnsafeCell<T> }
unsafe impl<T: Send> Sync for SpinLock<T> {}

pub struct SpinGuard<'a, T> { lock: &'a SpinLock<T> }

impl<T> SpinLock<T> {
    pub const fn new(value: T) -> Self {
        Self { locked: AtomicBool::new(false), value: UnsafeCell::new(value) }
    }
    pub fn lock(&self) -> SpinGuard<'_, T> {
        loop {
            if self.locked
                .compare_exchange_weak(false, true, Ordering::Acquire, Ordering::Relaxed)
                .is_ok()
            {
                return SpinGuard { lock: self };
            }
            // TTAS：先只读轮询维持缓存行 S 态，见 false 再弱 CAS 抢锁
            while self.locked.load(Ordering::Relaxed) {
                spin_loop();
            }
        }
    }
}

impl<T> Deref for SpinGuard<'_, T> {
    type Target = T;
    fn deref(&self) -> &T { unsafe { &*self.lock.value.get() } }
}
impl<T> DerefMut for SpinGuard<'_, T> {
    fn deref_mut(&mut self) -> &mut T { unsafe { &mut *self.lock.value.get() } }
}
impl<T> Drop for SpinGuard<'_, T> {
    fn drop(&mut self) { self.lock.locked.store(false, Ordering::Release); }
}
```

两处微架构要点决定其多核表现：其一，TTAS（Test-and-Test-and-Set）先以 `load(Relaxed)` 只读自旋，让等待核共享 `Shared` 缓存行而非像裸 `swap(true, Acquire)` 那样持续发 RFO 写失效拖慢持锁核解锁；其二，Rust 1.49 稳定的 `core::hint::spin_loop()`（1.51 弃用 `atomic::spin_loop_hint`）在 `library/core/src/hint.rs`（Rust 1.91.1）中按架构精确发射指令：`x86`/`x86_64` 为 `_mm_pause()`（`PAUSE`），`aarch64`/`arm64ec` 为 `__isb(SY)`（`ISB SY`，弥补多数 ARM64 核 `YIELD` 退化为空操作的问题），`arm` v6+ 为 `__yield()`，`riscv` 为 `pause()`，`loongarch` 为 `ibar::<0>()` [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hint.rs)。

### 4.2 `SpinLock` vs Linux futex `std::sync::Mutex`：何时赢、何时雪崩

Linux 下 Rust 1.62+ 的 `std::sync::Mutex` 已是 4 B 内联三态 futex 状态机，无竞争快路径仅需一次 `compare_exchange` 与一次 `swap`，零系统调用，竞争初期还自带 100 次只读自旋再转入 `futex_wait`（详见 [RS-13](./13-send-sync-mutex-channel.md) 第 2.1 节）。由 `calc/14.py` 对照 Mara Bos 第 9 章 500 万次基准与超核抢占模型 [[8]](https://mara.nl/atomics/building-locks.html)：

- **无竞争快路径**：Linux 三态 futex `Mutex` 在 AMD 上耗时 40 ms（8.0 ns/op），旧 Intel 上耗时 60 ms（12.0 ns/op），与裸 `SpinLock` 的 5–12 ns 同处一个量级。
- **超核抢占雪崩（示意模型）**：当物理核数 $`C = 4`$、竞争线程数 $`T = 8`$ 且持锁线程被 OS 抢占 1 个典型时间片（$`q = 4\ \text{ms}`$）时，4 个物理核会全速空转整整 4 ms，白烧 16.0 ms 核时，等价于 2,000,000 次 AMD futex `Mutex`（或 1,333,333 次 Intel futex `Mutex`）加解锁开销；若叠加实时优先级反转，自旋锁还会永久活锁。

![裸 swap 自旋、TTAS 轮询与超核抢占空转雪崩对照](assets/14-atomics-memory-ordering/fig-07.svg)

因此用户态服务几乎无需手写无界 `SpinLock`：常规短临界区交给 `std::sync::Mutex`；仅在无 OS 阻塞原语的 `no_std` 内核/中断（配关中断）或严格绑核绝不超售且临界区 < 100 ns 的专用数据面才考虑自旋锁。

---

## 第 5 章 · 典型故障与公开事故：从弱序数据竞争到编译器 LSE 误编译

在 x86-64 主导 CI 的现实下，漏写 `Acquire`/`Release` 往往不会触发任何单测失败，直至落到 ARM64 实机、嵌入式核或形式化弱序检查器才集中暴露。

### 5.1 【公开事故】`spin::RwLock` `Drop` 误用 `Ordering::Relaxed` 破坏互斥（`RUSTSEC-2019-0013`，2019-06～08）

- **时间与症状**：2019 年 6 月 27 日，社区向 `no_std` 常用自旋锁库 `spin`（`< 0.5.2`）提交 Issue `#65`，揭露 `spin::RwLock` 存在可致双写者同时持锁的内存序缺陷，随后定级为 `RUSTSEC-2019-0013` / `CVE-2019-16137`（CVSS 7.5 High） [[20]](https://rustsec.org/advisories/RUSTSEC-2019-0013.html)。通告明确指出，该缺陷在 x86 强序下仅于罕见编译器重排时触发，但在 ARM 等弱序硬件上极易直接引发内存破坏。
- **根因**：`RwLockWriteGuard::drop` 解锁时误写成 `self.lock.store(0, Ordering::Relaxed)`，而锁内其他分支反而过度使用了 `SeqCst`。缺失 `Ordering::Release` 使临界区内的可变写入与后续锁获取失去 happens-before，ARM 处理器或编译器均可把数据写回重排到锁释放之后，违背互斥不变量。同期 `#65` 还查出 `RwLock::try_read` 先 `load(Relaxed)` 再单次 `compare_and_swap` 无重试，并发读者递增即误报失败。
- **处置**：PR `#66` 将 `RwLockWriteGuard::drop` 修正为 `Ordering::Release` 并补齐锁获取逻辑，于 2019 年 8 月发布 `spin 0.5.2`（`spin::Once` 及 `lazy_static` 的 `spin_no_std` 不受影响） [[20]](https://rustsec.org/advisories/RUSTSEC-2019-0013.html)。
- **遗留与教训**：锁实现里其余路径全写 `SeqCst` 却在 `Drop` 漏写一处 `Relaxed` 极具欺骗性，x86 单测对此完全失明。

### 5.2 【公开事故】`heapless::spsc::Spsc::peek` 漏 `Acquire`（`RUSTSEC-2026-0575`）与 `crossbeam` 弱序缺陷（`RUSTSEC-2022-0029` / `#859`）

- **时间与症状**：2026 年 11 月，嵌入式无堆容器库 `heapless`（`< 0.9.4`）由 Jacob Finkelman 报告并在 PR `#703`（11 月 11 日合并）修复 `Spsc::peek` 弱序数据竞争，11 月 19 日发布 `RUSTSEC-2026-0575` [[21]](https://rustsec.org/advisories/RUSTSEC-2026-0575.html)。另一组来自并发基础库 `crossbeam`：早期 `< 0.3.0` 的 `MsQueue` 因 `push`/`pop` 内存序过弱发布 `RUSTSEC-2022-0029`（通告指出很可能已在生产引发内存破坏） [[22]](https://rustsec.org/advisories/RUSTSEC-2022-0029.html)；2022 年 7 月 5 日研究者又在 `crossbeam#859` 借修改版 Miri 复现 `AtomicCell::load()` 底层 `SeqLock::validate_read()` 漏检并发写者而吐出脏数据 [[23]](https://github.com/crossbeam-rs/crossbeam/issues/859)。
- **根因**：三起故障精准对应三类无锁设计盲区：
  1. **`heapless` `Spsc::peek` 漏配对**：生产者写完环形槽位以 `Release` 更新 `tail`，`peek()` 却用 `Relaxed` 读 `tail`，缺失 `Acquire` 令消费端在弱序核上读到未同步槽位 [[21]](https://rustsec.org/advisories/RUSTSEC-2026-0575.html)。
  2. **`crossbeam` `MsQueue` 误信阻塞原语**：将守卫数据槽的 `Signal.ready` 标为 `Relaxed`，误以为 `thread::park()`/`unpark()` 必然提供同步，忽略了 `park()` 允许伪唤醒（spurious wakeup）直接跳过 `unpark()` 的释放边 [[22]](https://rustsec.org/advisories/RUSTSEC-2022-0029.html)。
  3. **`crossbeam` `SeqLock` 栅栏配非原子读**：`write()` 用 `fence(Release)` + 非原子 `ptr::write`，`validate_read()` 用 `ptr::read_volatile` + `fence(Acquire)` + `state.load(Relaxed)`。因 `volatile` 非原子，不参与 C++20 fence-fence 同步，读端可在读到半成品的同时由 `load(Relaxed)` 读到旧戳误判校验通过 [[23]](https://github.com/crossbeam-rs/crossbeam/issues/859)。
- **处置**：`heapless 0.9.4` 将 `Spsc::peek` 读 `tail` 升为 `Acquire`；`crossbeam 0.3.0`（PR `#98`）将 `Signal.ready` 改为 `Acquire`/`Release`；`crossbeam#859` 涉及 C++20 模型下 SeqLock 字节原子化（P1478）与 LLVM 将 `fetch_add(0, Acquire)` 降级为普通读等底层权衡，截至核对日仍保持开放追踪 [[23]](https://github.com/crossbeam-rs/crossbeam/issues/859)。
- **遗留与教训**：每条 `Release` 写需沿所有读入口（含 `peek`、`len` 等冷门方法）核查 `Acquire` 配对；切勿靠 `park()` 唤醒或非原子 `volatile` 承载同步契约。

### 5.3 【公开事故】LLVM AArch64 LSE `SWP` 死寄存器优化破坏 `DMB LD` 内存序（`llvm#102139`，2023-10～2024-08）

- **时间与症状**：2023 年 10 月上报的 `llvm/llvm-project#68428`（2024 年 8 月 7 日由 PR `#102139` 合并修复进 LLVM 19）揭示了一起影响 Rust 与 C/C++ 的 AArch64 后端误编译：面向 ARMv8.1/v8.2-a LSE 编译 `atomic_exchange`（`swap`）且丢弃返回值时，`-O1` 及以上优化会悄然击穿原有内存屏障序 [[24]](https://github.com/llvm/llvm-project/pull/102139)。
- **根因**：LLVM 的 `AArch64DeadRegisterDefinition` 遍看到 `SWP`/`SWPL` 目标寄存器未被使用，将其改写为零寄存器 `WZR`/`XZR`。然而 ARMARM DDI 0487K.a §B2.3.7 形式化规定：一条读效应要满足相对后续 `DMB LD`/`DSB LD` 的 `Barrier-ordered-before`，其指令目标寄存器不可为 `WZR` 或 `XZR`——改写为零寄存器后，硬件不再视 `SWP` 参与屏障定序，允许后续存储越障重排 [[24]](https://github.com/llvm/llvm-project/pull/102139)。
- **处置**：PR `#102139` 将 `SWP[L](B|H|W|X)` 加入 `atomicReadDroppedOnZero` 保护清单，禁止改写为零寄存器，随 LLVM 19 修复并进入后续 `rustc` 工具链 [[24]](https://github.com/llvm/llvm-project/pull/102139)。
- **遗留与教训**：即便上层 Rust 源码内存序无懈可击，启用 `+lse` 等后端特性时仍需保持工具链更新，并对无锁热路径抽查真实机器码。

![四起真实内存序撞墙：从用户库漏 Acquire 到编译器破屏障](assets/14-atomics-memory-ordering/fig-08.svg)

### 5.4 【示意】x86-64 CI 全绿、灰度切 ARM64 后每分钟丢 0.38% 更新的无锁热切推演

以下为按机制构造的示意场景，数字为算例（由 `calc/14.py` 结合 Mara Bos 第 7 章 Apple M1 实测丢失率复算 [[7]](https://mara.nl/atomics/hardware.html)）。

某网关在 x86-64 稳定运行两年，内部以自研 `AtomicBool` 状态门（为降延迟把 `swap`/`store` 设为 `Relaxed` 并补了 `compiler_fence(Acquire/Release)`）与紧凑数组 `[AtomicU64; 64]` 记录分桶统计。按 100,000 req/s 灰度迁往 ARM64 后暴露两项异动：

1. **状态计数静默丢失**：每分钟 6,000,000 次并发更新套用 Apple M1 实测乱序丢失区间（0.29%–0.45%，均值 0.38%），每分钟静默丢失 17,618–26,770 次（均值 22,693 次）状态提交，对账持续少记且无任何 panic。
2. **伪共享吞吐折损**：64 个紧凑 `AtomicU64` 仅占 512 B（每 64 B 缓存行挤 8 个），多核 MESI 失效令读吞吐跌至独享行的 38.5%–70.0%（较新 AMD 38.5%、Apple M1 70.0%）。

将状态门换回 `std::sync::Mutex` 或成对 `Acquire`/`Release`（删去误用的 `compiler_fence`），并把热分桶包装为 `#[repr(align(128))]`（64 个占 8,192 B），同时在 CI 引入 Miri 弱序模拟与 ARM64 压测，即可根除两类隐患。

![Rust 原子与内存序选型三问：先问同步边界，再问硬件代价](assets/14-atomics-memory-ordering/fig-09.svg)

---

## 第 6 章 · Runbook：原子内存序审计、弱序验证与伪共享排障清单

- [ ] **阻断依赖树中的已知内存序安全通告**：发版前校验 `spin >= 0.5.2`、`heapless >= 0.9.4`、`crossbeam >= 0.3.0`，存在任意弱序/竞态 `RUSTSEC` 通告（阈值 = 0）即阻断合入。命令：`cargo audit --deny warnings && cargo tree -p spin -p heapless -p crossbeam-utils`。事故：`RUSTSEC-2019-0013` [[20]](https://rustsec.org/advisories/RUSTSEC-2019-0013.html)、`RUSTSEC-2026-0575` [[21]](https://rustsec.org/advisories/RUSTSEC-2026-0575.html)、`RUSTSEC-2022-0029` [[22]](https://rustsec.org/advisories/RUSTSEC-2022-0029.html)。
- [ ] **静态拦截非法内存序传参与 provenance 告警**：CI 启用 Clippy 原子检查与 Rust 1.91 指针告警，非法 `Ordering`、`compare_and_swap` 与 `integer_to_ptr_transmutes` 阈值 = 0。命令：`cargo clippy --all-targets -- -D clippy::invalid_atomic_ordering -D deprecated -D integer_to_ptr_transmutes`。机制：第 1.3/2.2 节 [[13]](https://releases.rs/docs/1.50.0/)[[15]](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/)。
- [ ] **审计全部 `Ordering::Relaxed` 与 `compiler_fence` 调用点**：核查每处 `Relaxed` 是否无伴随数据同步、每处 `compiler_fence` 是否仅用于信号或中断；缺不变量注释阈值 = 0。命令：`rg -n "Ordering::Relaxed|compiler_fence" src/`。事故：`spin#65` [[20]](https://rustsec.org/advisories/RUSTSEC-2019-0013.html)、`heapless#703` [[21]](https://rustsec.org/advisories/RUSTSEC-2026-0575.html)。
- [ ] **核对每条 `Release` 写对应的全部消费读入口**：凡有 `Release`/`AcqRel` 写入的原子变量，检查含 `peek`/`is_empty`/`snapshot` 在内的所有读入口是否均配 `Acquire`，漏配对阈值 = 0。命令：`rg -n "Ordering::(Release|AcqRel)" src/`。事故：`RUSTSEC-2026-0575` [[21]](https://rustsec.org/advisories/RUSTSEC-2026-0575.html)。
- [ ] **以 Miri 弱内存模拟跑通自定义无锁单测**：含 `unsafe` + 原子的改动每次 PR 跑 Miri 弱序与随机抢占测试，检出任意 data race 或 mixed-size UB（阈值 = 0）即拦截。命令：`MIRIFLAGS="-Zmiri-preemption-rate=0.5" cargo +nightly miri test`。工具：Miri [[26]](https://github.com/rust-lang/miri)、`crossbeam#859` [[23]](https://github.com/crossbeam-rs/crossbeam/issues/859)。
- [ ] **用 Loom 穷举小状态空间并发交错**：对自研无锁队列、自旋锁或状态机接入 `loom` 排列检查（2–3 线程），覆盖全部合法 C11 交错；失败阈值 = 0。命令：`RUSTFLAGS="--cfg loom" cargo test --release --test loom_tests`。工具：Tokio Loom [[25]](https://github.com/tokio-rs/loom)。
- [ ] **跨架构发布前强制跑 ARM64 实机并发压测**：向 Graviton / Apple Silicon 发布含自定义原子逻辑的服务前，ARM64 实机跑 ≥ 10 min 高并发校验，丢失更新率 > 0.0% 即阻断。命令：`cargo test --release -- --ignored stress_arm64`。机制：第 3.3 节 Mara Bos M1 实验 [[7]](https://mara.nl/atomics/hardware.html)。
- [ ] **用 `perf c2c` 定位多核缓存行伪共享**：多核扩展受阻时采 30 s `perf c2c`，若单条缓存行 `HITM` 占比 > 5%，为热写字段加 `#[repr(align(64))]` 或 `#[repr(align(128))]`。命令：`perf c2c record -F 1000 -p <PID> -- sleep 30 && perf c2c report --stdio`。机制：第 3.2 节 [[7]](https://mara.nl/atomics/hardware.html)。
- [ ] **抽查关键无锁热路径的 x86-64 与 ARM64 机器码**：升 `rustc`/LLVM 或开 `+lse` 后反汇编核验：`x86_64` 非 `SeqCst` 路径无多余 `XCHG`/`MFENCE`，`aarch64` 无 `SWP ..., xzr` 破屏障且循环 CAS 用弱版。命令：`cargo asm --release --target aarch64-unknown-linux-gnu <crate::fn_name>`。事故：`llvm#102139` [[24]](https://github.com/llvm/llvm-project/pull/102139)。
- [ ] **核查 `fetch_update` 闭包幂等与循环内强弱 CAS**：确认所有 `fetch_update` 闭包无外部副作用、无阻塞，且 `loop`/`while` 内的 `compare_exchange` 均改为 `compare_exchange_weak`；不合规项阈值 = 0。命令：`rg -n "fetch_update|compare_exchange\(" src/`。机制：第 2.1/2.2 节 [[4]](https://mara.nl/atomics/atomics.html)。
- [ ] **清查用户态服务中的无界 `SpinLock` 忙等循环**：超核运行的服务代码无界自旋锁数量阈值 = 0，统一换回 `std::sync::Mutex` 或补 `spin_loop()` 限次退避。命令：`rg -n "while\s+.*\.(swap|compare_exchange)" src/`。机制：第 4.1/4.2 节 [[6]](https://mara.nl/atomics/building-spinlock.html)[[8]](https://mara.nl/atomics/building-locks.html)。
- [ ] **复核打包版本号的 ABA 回绕余量**：对 64 位拼接 tag 的无锁池，以峰值 QPS 跑 `python3 calc/14.py` 校验回绕周期；若周期 < 1 h（如 10M ops/s 下 16 bit tag 仅 6.55 ms），改用 Epoch 回收或扩宽代数位。机制：第 2.3 节。

---

## 延伸阅读

本书相邻篇目：

- [RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md)：Linux 4 B futex 三态机、`RwLock` 位段与 `mpmc` 通道中的内存序落地。
- [RS-15｜并发与同步｜Cell、RefCell、UnsafeCell 与内部可变性](./15-cell-unsafe-cell-interior-mut.md)：原子底层 `UnsafeCell<T>` 的别名规则与单线程内部可变性。
- [RS-18｜内存与不安全｜Box、Rc、Arc、Weak 与 COW](./18-box-rc-arc-weak.md)：`Arc::drop` 以 `fetch_sub(1, Release)` 配末次 `fence(Acquire)` 析构的完整源码分析。
- [RS-19｜内存与不安全｜裸指针、内存布局、MaybeUninit 与 Union](./19-unsafe-pointer-layout.md)：指针 provenance、`repr(C)`/`repr(align(N))` 对齐契约与未初始化内存安全。

兄弟书相关篇目：

- [Go 源码长卷 · GS-14 Mutex、WaitGroup、atomic、Pool](https://zyaochen.github.io/go-source-scroll/14-sync-primitives/) 与 [GS-22 竞态检测、性能剖析与基准测试](https://zyaochen.github.io/go-source-scroll/22-race-perf-testing/)：对照 Go 默认顺序一致的 `sync/atomic` 设计取舍。
- [SRE-System · 01 CPU 缓存硬件](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/) 与 [05 系统调用、锁与 eBPF](https://zyaochen.github.io/sre-system/05-syscall-lock-ebpf/)：深入 MESI 协议、NUMA 互联延迟与硬件计数采样。
- [SRE-Runtime · 07 锁争用与伪共享](https://zyaochen.github.io/sre-runtime/07-lock-contention-false-sharing/)：线上多核服务伪共享定位与跨语言缓解手法。

---

## 参考文献

[1] The Rust Project Developers. The Rustonomicon: Atomics (2025) [https://doc.rust-lang.org/nomicon/atomics.html](https://doc.rust-lang.org/nomicon/atomics.html)

[2] The Rust Project Developers. std::sync::atomic Module Documentation (2025) [https://doc.rust-lang.org/std/sync/atomic/index.html](https://doc.rust-lang.org/std/sync/atomic/index.html)

[3] sunface. 《Rust 语言圣经》（rust-course）原子类型与内存顺序 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[4] Mara Bos. Rust Atomics and Locks, Chapter 2: Atomics (2023) [https://mara.nl/atomics/atomics.html](https://mara.nl/atomics/atomics.html)

[5] Mara Bos. Rust Atomics and Locks, Chapter 3: Memory Ordering (2023) [https://mara.nl/atomics/memory-ordering.html](https://mara.nl/atomics/memory-ordering.html)

[6] Mara Bos. Rust Atomics and Locks, Chapter 4: Building Our Own Spin Lock (2023) [https://mara.nl/atomics/building-spinlock.html](https://mara.nl/atomics/building-spinlock.html)

[7] Mara Bos. Rust Atomics and Locks, Chapter 7: Understanding the Processor (2023) [https://mara.nl/atomics/hardware.html](https://mara.nl/atomics/hardware.html)

[8] Mara Bos. Rust Atomics and Locks, Chapter 9: Building Our Own Locks (2023) [https://mara.nl/atomics/building-locks.html](https://mara.nl/atomics/building-locks.html)

[9] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/sync/atomic.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/sync/atomic.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/sync/atomic.rs)

[10] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/hint.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hint.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hint.rs)

[11] The Rust Release Team. Announcing Rust 1.34.0: Alternative cargo registries & integer atomics (2019) [https://blog.rust-lang.org/2019/04/11/Rust-1.34.0/](https://blog.rust-lang.org/2019/04/11/Rust-1.34.0/)

[12] The Rust Release Team. Rust 1.45.0 Release Notes: fetch_update, fetch_min, fetch_max (2020) [https://releases.rs/docs/1.45.0/](https://releases.rs/docs/1.45.0/)

[13] The Rust Release Team. Rust 1.50.0 Release Notes: compare_and_swap deprecated (2021) [https://releases.rs/docs/1.50.0/](https://releases.rs/docs/1.50.0/)

[14] The Rust Release Team. Announcing Rust 1.75.0: Atomic*::from_ptr (2023) [https://blog.rust-lang.org/2023/12/28/Rust-1.75.0/](https://blog.rust-lang.org/2023/12/28/Rust-1.75.0/)

[15] The Rust Release Team. Announcing Rust 1.91.0: AtomicPtr::fetch_* and strict provenance lints (2025) [https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/)

[16] rust-lang/rust. Issue #130539: Tracking Issue for generic_atomic (2024) [https://github.com/rust-lang/rust/issues/130539](https://github.com/rust-lang/rust/issues/130539)

[17] Jeff Preshing. Acquire and Release Semantics (2012) [https://preshing.com/20120913/acquire-and-release-semantics/](https://preshing.com/20120913/acquire-and-release-semantics/)

[18] Jeff Preshing. Weak vs. Strong Memory Models (2012) [https://preshing.com/20120930/weak-vs-strong-memory-models/](https://preshing.com/20120930/weak-vs-strong-memory-models/)

[19] David Howells, Paul E. McKenney, Will Deacon, Peter Zijlstra. Linux Kernel Memory Barriers (2025) [https://www.kernel.org/doc/Documentation/memory-barriers.txt](https://www.kernel.org/doc/Documentation/memory-barriers.txt)

[20] RustSec Advisory Database. RUSTSEC-2019-0013: spin: Wrong memory orderings in RwLock potentially violates mutual exclusion (CVE-2019-16137) (2020) [https://rustsec.org/advisories/RUSTSEC-2019-0013.html](https://rustsec.org/advisories/RUSTSEC-2019-0013.html)

[21] RustSec Advisory Database. RUSTSEC-2026-0575: heapless: Spsc::peek used Relaxed ordering where it should have used Acquire (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0575.html](https://rustsec.org/advisories/RUSTSEC-2026-0575.html)

[22] RustSec Advisory Database. RUSTSEC-2022-0029: crossbeam: MsQueue push/pop use the wrong orderings (2022) [https://rustsec.org/advisories/RUSTSEC-2022-0029.html](https://rustsec.org/advisories/RUSTSEC-2022-0029.html)

[23] crossbeam-rs/crossbeam. Issue #859: AtomicCell::load() can return a value modified by a concurrent racing store() (2022) [https://github.com/crossbeam-rs/crossbeam/issues/859](https://github.com/crossbeam-rs/crossbeam/issues/859)

[24] LLVM Project. Pull Request #102139: [AArch64] Don't replace dst of SWP instructions with (X|W)ZR (2024) [https://github.com/llvm/llvm-project/pull/102139](https://github.com/llvm/llvm-project/pull/102139)

[25] Tokio Project. Loom: Concurrency permutation testing tool for Rust (2025) [https://github.com/tokio-rs/loom](https://github.com/tokio-rs/loom)

[26] The Rust Project Developers. Miri: An interpreter for Rust's mid-level intermediate representation (2025) [https://github.com/rust-lang/miri](https://github.com/rust-lang/miri)

---

上一篇：[RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md) · [目录](./README.md) · 下一篇：[RS-15｜并发与同步｜Cell、RefCell、UnsafeCell 与内部可变性](./15-cell-unsafe-cell-interior-mut.md)
