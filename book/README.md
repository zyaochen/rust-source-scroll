# RS-00｜索引｜Rust 源码长卷：地图、篇目与阅读路径

> **一句话**：从 `.rs` 源文件一路讲到 MIR、借用检查、标准库源码、编译后机器码与动态验证排障，把 Rust 的 23 个核心机制域对齐到 Rust 1.91.1 一手源码与真实公开事故。
>
> 🎯 **这本书解决什么问题**：写过半年 Rust、被 NLL / variance / Pin / Send / Sync / dyn / `UnsafeCell` / `MaybeUninit` 边缘行为卡过的工程师；想知道每行 `.await`、`Mutex::lock`、`dyn Trait`、`Box<T>` 背后在 `rustc` 与 `library/` 里对应哪段源码、是哪个 RFC 或 Edition 改的、为什么改，以及线上怎么用 Miri、Sanitizer 与火焰图排障。
>
> 使用方式：先看本篇主旨与三种阅读路线，按需直达 7 大阶段 23 篇目，或从文末「按症状速查表」定位正在踩的坑。文中公开资料核对于 2026 年 12 月。

## 主旨与边界

Rust 在 1.0（2015-05）承诺了「内存安全 + 零开销抽象」——十一年过去，真正在演化的是它如何把 borrow checker、trait solver、Drop、Pin、async 状态机、同步原语、分配器与验证排障工具链一层层改写成经得起生产验证的编译器与标准库实现。全书按「机制 → 源码 → 演进」三步把 2015 到 2026 的 Rust 演进史串成一条长卷：

- **机制**：抽象在用户面前的精确行为与编译/运行期不变量；给出最小反例与可直接手算核对的字节/耗时算例。
- **源码**：落在 `compiler/`、`library/core`、`library/alloc`、`library/std` 的具体文件路径、结构体字段与实现路径（统一锚定 Rust 1.91.1，commit `ed61e7d7e`，2025-11-10 发布）。
- **演进**：跨版本（1.0 → 1.91.1）与跨 Edition（2015 → 2018 → 2021 → 2024）的替换史，以及真实公开事故（71 起 RustSec / CVE / 官方与工程团队复盘）留下的设计边界。

全书建立在三本公开读本的主线之上，重写并补齐 Rust 1.75–1.91.1 的源码演进：

- sunface《Rust 语言圣经》<https://course.rs/>
- The Rustonomicon <https://doc.rust-lang.org/nomicon/>
- Rust Async Book <https://rust-lang.github.io/async-book/>

全书规模：23 篇正文 + 1 篇总览索引、208 张手绘 SVG（每篇 9 张 + 本篇总览 1 张）、71 起公开事故、655 条一手引用，另在仓库 `probes/` 提供 6 条单命令机制探针。全书已按篇完成独立事实核查与源码回填。

## 阅读路线（三种入口）

1. **写过 Rust The Book，想知道为什么编译器接受或拒绝一段代码**：按顺序读 [RS-01](./01-ownership-borrow-nll.md) → [RS-02](./02-lifetimes-variance.md) → [RS-03](./03-drop-raii-destructors.md) → [RS-07](./07-trait-coherence-orphan.md) → [RS-20](./20-mir-borrow-checker.md)（所有权与 NLL → 生命周期与 variance → Drop 展开 → trait 一致性 → MIR 与 Polonius）。
2. **写高并发服务端，被 `Send`/`Sync`、死锁、内存序或 async `Pin` 卡住**：先读同步线 [RS-13](./13-send-sync-mutex-channel.md) → [RS-14](./14-atomics-memory-ordering.md) → [RS-15](./15-cell-unsafe-cell-interior-mut.md) → [RS-16](./16-thread-tls-localkey.md)，再进异步线 [RS-10](./10-async-pin-await.md) → [RS-11](./11-executor-waker-reactor.md) → [RS-12](./12-pin-project-self-referential.md)，排障接 [RS-23](./23-miri-sanitizers-profiling-diagnostics.md)。
3. **已有 C++ / Go / Java 经验，关心 ABI、内存布局、分配器、构建与排障**：读 [RS-05](./05-vec-string-slice-memory.md) → [RS-06](./06-hash-sip-hashbrown.md) → [RS-08](./08-generics-monomorphization.md) → [RS-17](./17-allocator-global-alloc.md) → [RS-18](./18-box-rc-arc-weak.md) → [RS-19](./19-unsafe-pointer-layout.md) → [RS-21](./21-cargo-crates-mvs.md) → [RS-22](./22-macros-decl-proc.md) → [RS-23](./23-miri-sanitizers-profiling-diagnostics.md)。

## 7 大阶段 23 篇目

| 阶段 | 篇目 |
|---|---|
| 所有权与借用 | [RS-01 所有权系统、借用与 NLL](./01-ownership-borrow-nll.md)；[RS-02 生命周期、亚型与 variance](./02-lifetimes-variance.md)；[RS-03 Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)；[RS-04 Edition：2015 / 2018 / 2021 / 2024 的兼容与跃迁](./04-edition-2015-2018-2021-2024.md) |
| 类型与容器 | [RS-05 Vec、String、slice、str 的内存长相与增长策略](./05-vec-string-slice-memory.md)；[RS-06 HashMap：SipHash、hashbrown 与 RawTable](./06-hash-sip-hashbrown.md)；[RS-07 trait、coherence 与孤儿规则](./07-trait-coherence-orphan.md)；[RS-08 泛型、单态化与动态分派的代价](./08-generics-monomorphization.md) |
| 语言机制 | [RS-09 闭包、迭代器与零开销抽象](./09-closure-iterator-zero-cost.md)；[RS-10 async/await、Future 与 Pin](./10-async-pin-await.md)；[RS-11 executor、Waker 与 reactor 的内部](./11-executor-waker-reactor.md)；[RS-12 Pin/Projection 与自引用结构](./12-pin-project-self-referential.md) |
| 并发与同步 | [RS-13 Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md)；[RS-14 atomic、内存序与 happens-before](./14-atomics-memory-ordering.md)；[RS-15 Cell、RefCell、UnsafeCell 与内部可变性](./15-cell-unsafe-cell-interior-mut.md)；[RS-16 线程局部存储与 thread_local](./16-thread-tls-localkey.md) |
| 内存与不安全 | [RS-17 GlobalAlloc、Box 与 jemalloc/mimalloc 替换](./17-allocator-global-alloc.md)；[RS-18 Box、Rc、Arc、Weak 与 COW](./18-box-rc-arc-weak.md)；[RS-19 裸指针、内存布局、MaybeUninit 与 Union](./19-unsafe-pointer-layout.md) |
| 编译器与规格 | [RS-20 MIR、borrow checker 与 Polonius](./20-mir-borrow-checker.md)；[RS-21 Cargo、crate 解算与 MVS 树](./21-cargo-crates-mvs.md)；[RS-22 声明宏、过程宏与 proc-macro2/quote/syn](./22-macros-decl-proc.md) |
| 安全、Sanitizer 与排障工具链 | [RS-23 Miri、Sanitizer 与线上剖析：从未定义行为检测到崩溃现场](./23-miri-sanitizers-profiling-diagnostics.md) |

## 4 个核心维度（全书统一用词）

- **结构**：抽象在 `rustc` / `std` 里的字节与类型布局——`struct` 字段、`enum` 判别位、生态位（niche）与源码路径。
- **时序**：一次调用、一次 `.await` 或一次 panic 展开经过哪些状态转换——状态机、drop flag、唤醒队列与内存序栅栏。
- **成本**：开销从哪儿来——ns/op、字节/对象、vtable 体积、单态化编译与二进制膨胀，参数与算式在正文给出。
- **演进**：哪个版本 / RFC / Edition 引入或替换——配演进时间线图与真实事故复盘。

![Rust 四个 Edition 把承诺从「安全」推到「异步与边界收敛」](assets/00-index/fig-01.svg)

## 按具体问题速查（我踩坑时该翻哪一篇）

| 你遇到的问题 | 直达篇目 |
|---|---|
| 为什么明明后面不再用了，借用检查还报 E0502 / E0499？条件返回为什么被 NLL 拒绝？ | [RS-01](./01-ownership-borrow-nll.md)、[RS-20](./20-mir-borrow-checker.md) |
| `&'a mut T` 为什么对 `T` 不变？手写 `PhantomData` 怎么防协变漏洞？ | [RS-02](./02-lifetimes-variance.md) |
| `if let` 尾表达式里的 `MutexGuard` 为什么没及时释放？升级 Edition 2024 怎么影响锁和 MSRV？ | [RS-03](./03-drop-raii-destructors.md)、[RS-04](./04-edition-2015-2018-2021-2024.md) |
| `Vec` 扩容、ZST 优化、SSO 字符串、`HashMap` Swiss Table 与 SipHash 怎么选？ | [RS-05](./05-vec-string-slice-memory.md)、[RS-06](./06-hash-sip-hashbrown.md) |
| 孤儿规则为什么拦我？单态化让编译变慢、二进制变大，该切 `dyn` 还是薄壳下沉？ | [RS-07](./07-trait-coherence-orphan.md)、[RS-08](./08-generics-monomorphization.md) |
| 异步 `Future` 体积为什么爆栈？`select!` 取消安全与 Futurelock 怎么排查？`Pin` 投影怎么写才不 UB？ | [RS-10](./10-async-pin-await.md)、[RS-11](./11-executor-waker-reactor.md)、[RS-12](./12-pin-project-self-referential.md) |
| `Mutex` 跨 `.await` 死锁、ARM 弱序原子 Bug、`RefCell` 重入崩溃、TLS 在 `cdylib`/`musl` 里踩坑？ | [RS-13](./13-send-sync-mutex-channel.md)、[RS-14](./14-atomics-memory-ordering.md)、[RS-15](./15-cell-unsafe-cell-interior-mut.md)、[RS-16](./16-thread-tls-localkey.md) |
| RSS 阶梯式增长该换 jemalloc 还是 mimalloc？`Arc` 弱引用、`#[repr(packed)]` 与 Strict Provenance 边界在哪？ | [RS-17](./17-allocator-global-alloc.md)、[RS-18](./18-box-rc-arc-weak.md)、[RS-19](./19-unsafe-pointer-layout.md) |
| Cargo 特性统一、依赖解算、`build.rs`/过程宏冷构建税与供应链风险怎么控？ | [RS-21](./21-cargo-crates-mvs.md)、[RS-22](./22-macros-decl-proc.md) |
| `unsafe` 代码怎么跑 Miri（Stacked/Tree Borrows）与 ASan/TSan？线上火焰图、`dhat`、`tokio-console` 与 `panic=unwind/abort` 怎么选？ | [RS-23](./23-miri-sanitizers-profiling-diagnostics.md) |

## 单位与口径

- 时间：`ns` / `µs` / `ms`，单表与算例口径统一。
- 容量：`B` / `KiB` / `MiB` / `GiB`，二进制单位用大写 `i`。
- Rust 版本写法 `Rust 1.85`（不带 `.0`），Nightly 特性明确标注「Nightly + 特性名」。
- 默认源码基线为 Rust 1.91.1（2025-11-10 发布，commit `ed61e7d7e`）；讨论历史版本行为时明确标出具体版本号或区间。
- 4 个 Edition：2015 / 2018 / 2021 / 2024，均引到具体 RFC 与 Edition Guide。

## 致谢与延伸阅读

- sunface《Rust 语言圣经》、The Rustonomicon、Rust Async Book 奠定了这套书的机制脉络；
- Mara Bos《Rust Atomics and Locks》、Niko Matsakis（smallcultfollowing）、without.boats、matklad、Amos Wenger（fasterthanli.me）以及 RustSec / Oxide / Cloudflare / Tokio 团队的公开复盘提供了大量一手工程证据。

---

上一篇：无（本篇为总览） · [目录](./README.md) · 下一篇：[RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md)
