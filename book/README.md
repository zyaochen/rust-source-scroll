# RS-00｜索引｜Rust 源码长卷：地图、篇目与阅读路径

> **一句话**：从 `.rs` 文件一路讲到编译后二进制，把 Rust 的所有权系统、类型与容器、语言机制、并发原语、内存模型与编译器 22 个机制域对齐到 Rust 1.91.1 一手源码。
>
> 🎯 **这本书解决什么问题**：写过半年 Rust、被 NLL / Pin / Send / Sync / dyn / unsized 边缘行为卡过的工程师；想知道每行 `.await` / `Mutex::lock` / `dyn Trait` 调用背后发生了什么、是哪个 RFC / Edition 改的、为什么改。
>
> 使用方式：第 1 章先讲主旨与阅读路线；第 2–6 章按 5 大 stage 各选 3–4 篇代表性篇目读入门；第 7 章给出"我有一个具体问题时该翻哪一篇"的对照表。文中公开资料核对于 2026 年 12 月。

## 主旨与边界

Rust 在 1.0（2015-05）只承诺了「内存安全 + 零开销抽象」——十年过去真正在演化的是它如何把 borrow checker、trait solving、drop、Pin、async 这些抽象一层层改写成可用的编译器与运行时 API。本书按「机制 → 源码 → 演进」三步把 2015 到 2026 的 Rust 演进史串成一条长卷：

- **机制**：这个抽象在用户面前的行为；每个概念（所有权 / 借用 / NLL / coherence / auto trait / vtable / Future / wake / drop）给一句话定义与一个 10 行的代码反例。
- **源码**：在 rustc / library/alloc / library/core / library/std 哪个文件里、哪个 RFC / Edition 决定的；给出具体源码路径与相对修订（Rust 1.91.1）。
- **演进**：跨版本（1.0 → 1.91）与跨 Edition（2015 → 2018 → 2021 → 2024）的替换史，哪个 RFC 改的、为什么改。

底书是三本公开源码读本：

- sunface《Rust 语言圣经》<https://course.rs/>
- The Rustonomicon <https://doc.rust-lang.org/nomicon/>
- Rust Async Book <https://rust-lang.github.io/async-book/>

本书不逐段摘抄原书内容、不复制原图；只在 STYLE.md / CASES.md / 参考文献里以「[books]」方式整体引用。三本底书覆盖不到的新版本点（Rust 1.75–1.91 的新特性、Pin API 改进、Exclusive 稳定化、is_none_or、unsafe pin、超级 trait upcast、Polonius 等），从 Rust 官方 RFC repo / Edition Guide / rust-lang/rust Issue / 官方博客一手拿证据。

与兄弟书的分工（点击去那边，不在这里重复）：

- [SRE-System](https://zyaochen.github.io/sre-system/)：OS / 容器 / NUMA / 网络层面的性能与排障；本书钻到编译器与 std 一层，凡涉及 syscall / epoll / cgroup 只点到为止。
- [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：Go / JVM / Python / Node 线上工程化（GC 治理、限流、优雅关闭）；Rust 在线工程化（pprof / tracing）在那边，本书只在「为什么 Rust 不需要 GC」一节对比一下心智模型。
- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Go 的运行时视角；凡涉及 GMP / GC / channel 时只做对照表，不深入。

## 阅读路线（三种入口）

1. **学完一遍 Rust The Book、想知道为什么代码能编译**：先读 RS-01 / RS-02 / RS-03 / RS-07 / RS-20（所有权 → 生命周期 → drop → trait coherence → MIR / borrowck）。这五篇给出"为什么这段代码能/不能编"的完整原理链。
2. **写 Rust 服务器、被 Send / Sync / Arc / Mutex / Channel 卡住**：先读 RS-13 / RS-14（auto trait、IPC 消息传递、atomic ordering）。同步并发那条线读完再进 async：RS-10 / RS-11 / RS-12。
3. **已有 C++ / Go / Java 经验、想知道 Rust 的 ABI 与内存模型**：RS-08 / RS-17 / RS-18 / RS-19（泛型 / Box/Rc/Arc / 裸指针 / allocator）。

## 5 大 stage 22 篇目

| 阶段 | 篇目 |
|---|---|
| 所有权与借用 | RS-01 所有权系统、借用与 NLL；RS-02 生命周期、亚型与 variance；RS-03 Drop、RAII 与析构顺序；RS-04 Edition：2015 / 2018 / 2021 / 2024 的兼容与跃迁 |
| 类型与容器 | RS-05 Vec、String、slice、str 的内存长相与增长；RS-06 HashMap：SipHash、hashbrown 与 RawTable；RS-07 trait、coherence 与孤儿规则；RS-08 泛型、单态化与动态分派的代价 |
| 语言机制 | RS-09 闭包、迭代器与零开销抽象；RS-10 async/await、Future 与 Pin；RS-11 executor、Waker 与 reactor；RS-12 Pin/Projection 与自引用结构 |
| 并发与同步 | RS-13 Send、Sync、Mutex 与 channel 的实现；RS-14 atomic、内存序与 happens-before；RS-15 Cell、RefCell、UnsafeCell；RS-16 线程局部存储与 thread_local |
| 内存与不安全 | RS-17 GlobalAlloc、Box 与 jemalloc/mimalloc；RS-18 Box、Rc、Arc、Weak 与 COW；RS-19 裸指针、内存布局、MaybeUninit 与 Union |
| 编译器与规格 | RS-20 MIR、borrow checker 与 Polonius；RS-21 Cargo、crate 解算与 MVS 树；RS-22 声明宏、过程宏与 proc-macro2/quote/syn |

## 4 个核心维度（全书统一用词）

- **结构**：这个抽象在 rustc / std 里长什么样——struct 字段、enum 变体、源码路径，配 quorum_ring / log_tape 图。
- **时序**：一次调用 / 一次 await 经过哪些阶段——frame、state machine、drop flag，配 spacetime 图。
- **成本**：开销从哪儿来——ns/op、字节/对象、vtable 大小，配 matrix_diff 与算例。
- **演进**：哪个版本 / RFC / Edition 改的——配 evolution_chain 给版本年份卡。

![Rust 三个 Edition 把承诺从「安全」推到「异步」](assets/00-index/fig-01.svg)

## 单位与口径

- 时间：`ns` / `µs` / `ms`，正文选一档后不混用。
- 容量：`B` / `KiB` / `MiB` / `GiB`，二进制单位用大写 i。
- Rust 版本写法 `Rust 1.84`（不带 .0），Nightly 特性明确写「Nightly + 特性名」。
- 默认时间基线为 **Rust 1.91.1**（2025-11 最新 stable）；篇内讨论旧版本行为时要在标题或段首标注。
- 4 个 Edition：2015 / 2018 / 2021 / 2024，引用时给具体版本。

## 致谢

- sunface 的《Rust 语言圣经》是这套书的入门主线；
- The Rustonomicon（rust-lang 官方）是所有权 / lifetime / unsafe 的最深注解；
- Rust Async Book 是 async/await 的入门；
- 几乎每章都会引到 Mara Bos《Rust Atomics and Locks》、fasterthanli.me（Amos）、matklad、smallcultfollowing（Niko Matsakis）、without.boats（boats）等公开深读文章作为延伸。
- 感谢 [@zyaochen](https://github.com/zyaochen) 的 Go 源码长卷启发了本书的书写节奏与「机制 → 源码 → 演进」的三段式主线。

## 延伸阅读

本书相关兄弟书：

- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Go 的运行时视角；涉及 GMP / GC / channel 时只做对照表。
- [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：Go / JVM / Python / Node 线上工程化；任何「Rust 在线服务」的 SLO / tracing / GC-less 工程讨论去那边。
- [SRE-System](https://zyaochen.github.io/sre-system/)：OS / 容器 / NUMA / 网络层面性能与排障。

---

上一篇：无（本篇为总览） · [目录](./README.md) · 下一篇：[RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md)
