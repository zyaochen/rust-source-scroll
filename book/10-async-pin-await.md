# RS-10｜语言机制｜async/await、Future 与 Pin

> **一句话**：Rust 将异步并发拆成编译期无栈状态机（`async`/`await` 脱糖为 MIR 协程枚举）与库级不可移动契约（`Pin<Ptr>` + `Unpin`）两层零堆分配原语——在 Rust 1.91.1 中，每次 `.await` 对应 `rustc_mir_transform` 的一个挂起变体，`rustc_abi` 按存储冲突矩阵复用互斥局部内存，并以禁用协程 niche 与推进 `UnsafePinned` 封堵自引用与 LLVM `noalias` 别名冲突。
>
> 🎯 **这篇文档解决什么问题**：
> - Tokio 服务在 `cargo test`（Debug 模式）全绿，切到 `cargo run --release` 或 Windows 1 MiB 线程栈环境后无 panic 栈即触发 `stack overflow`；
> - `async fn` 里仅声明了一个 4 KiB 临时缓冲区，未收进独立作用域，导致 10 万条并发任务内存从 51.1 MiB 增至 441.7 MiB；
> - 在 `tokio::select!` 中借 `&mut` 轮询等待公平锁的 `Future`，另一分支胜出后再 `.await` 同一把锁，导致全服务请求级联挂死且线程死锁检测器零告警；
> - 零 `unsafe` 业务代码在把 `async fn` 的 `Future` 传给 `Unpin` 组合子或手动 `.poll()` 时遭拒，却难以界定 `Pin<&mut F>`、`pin!(fut)`、`Pin<Box<F>>` 与 `Pin<Box<dyn Future>>` 的真实代价。
>
> 使用方式：第 1 章剖析 `Future::poll` 与 AST→HIR `.await` 脱糖；第 2 章拆解 MIR `StateTransform` 状态机与 `rustc_abi` 双区布局；第 3 章解剖 `Pin<Ptr>`、`Unpin`、`pin!` 与 `UnsafePinned`；第 4 章量化体积膨胀、参数复制与类型擦除成本；第 5 章复盘 Sentry `symbolicator`、Tokio `#6057`/`#6826`、Oxide RFD 397/400/609 与 `rustc#63818` 公开事故及网关推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **`Future` 是惰性拉动状态机，`.await` 在 HIR 脱糖为 `IntoFuture` + `Pin::new_unchecked` + `yield ()` 循环**：`library/core/src/future/future.rs`（Rust 1.91.1）以单方法 `poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output>` 承载拉动协议，自 Rust 1.36 稳定 [[7]](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)[[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/future/future.rs)。Rust 1.39 稳定 `async`/`.await` [[8]](https://blog.rust-lang.org/2019/11/07/Rust-1.39.0/)，Rust 1.64 引入 `IntoFuture` [[9]](https://blog.rust-lang.org/2022/09/22/Rust-1.64.0/)；`rustc_ast_lowering/src/expr.rs` 将 `.await` 降级为固定符号 `__awaitee` 与 `ResumeTy` 上下文穿透循环 [[15]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ast_lowering/src/expr.rs)。
- **MIR 协程预留 3 个固定态，冲突矩阵复用变体可省 41.7% 空间，但跨点局部会晋升进 `prefix` 永久占位**：`compiler/rustc_mir_transform/src/coroutine.rs` 固定编码 `UNRESUMED (0)`、`RETURNED (1)`、`POISONED (2)`，使判别式在 ≤ 253 个 `.await` 点时占 1 B（`u8`），第 254 个点起升为 2 B（`u16`） [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/coroutine.rs)。`compiler/rustc_abi/src/layout/coroutine.rs` 按存储活跃冲突拆分可重叠变体与 `prefix` 晋升区 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_abi/src/layout/coroutine.rs)[[19]](https://tmandry.gitlab.io/blog/posts/optimizing-await-2/)：顺序 3 个互斥子 `Future`（256 / 512 / 128 B）由 920 B 压至 536 B（-41.7%），但 4,096 B 缓冲跨 `.await` 则晋升进 `prefix` 推至 4,632 B（8.6×）。
- **`Pin<Ptr>` 是零开销库契约，`Unpin` 默认放行，自引用协程靠禁用 niche 与 `UnsafePinned` 守住别名安全**：Rust 1.33 经 RFC 2349 稳定 `#[repr(transparent)]` 的 `Pin<Ptr>` 与 `Unpin` [[3]](https://rust-lang.github.io/rfcs/2349-pin.html)[[6]](https://blog.rust-lang.org/2019/02/28/Rust-1.33.0/)；Rust 1.68 稳定基于 `super let` 的 `core::pin::pin!` 实现无堆栈固定 [[10]](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)[[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。为缓解自引用与 LLVM `noalias` 冲突（`rust#63818`），Rust 1.91.1 置 `largest_niche: None`（PR `#129313`）并推进 RFC 3467 `UnsafePinned` [[5]](https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html)[[28]](https://github.com/rust-lang/rust/issues/63818)[[29]](https://github.com/rust-lang/rust/pull/129313)。
- **深层 `async fn` 嵌套与参数重复捕获可引发线性乃至指数级膨胀**：`rust#62958` 揭示 `async fn` 参数跨 `.await` 时同时占用入参与挂起变体，10 层包装器将 8,192 B 载荷放大至 8,396,796 B（8.01 MiB，预期 8,236 B 的 1,019.5×） [[22]](https://github.com/rust-lang/rust/issues/62958)。Sentry `symbolicator`（2023）与 `mitmproxy` Windows CI（`tokio#6057`）先后栈溢出，促成 Tokio 1.41.0（PR `#6826`）新增 Release 16,384 B 自动装箱阈值（Debug 维持 2,048 B） [[21]](https://swatinem.de/blog/future-size/)[[23]](https://github.com/tokio-rs/tokio/issues/6057)[[24]](https://github.com/tokio-rs/tokio/pull/6826)。
- **惰性拉动带来「取消安全」与「Futurelock」两面代价，七年演进仍缺稳定 `AsyncDrop`**：Rust 1.75 稳定 trait 内 `async fn`（AFIT） [[11]](https://blog.rust-lang.org/2023/12/28/Rust-1.75.0/)，Rust 1.85 稳定异步闭包 `AsyncFn*` [[12]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)，而 `AsyncDrop`（`#126482`）在 Rust 1.91.1 仍处 Nightly [[30]](https://github.com/rust-lang/rust/issues/126482)。Oxide Omicron 在 RFD 397/400/609 中记录了 `.await` 处丢弃 `Future` 致状态损坏，以及 `select!` 停轮询 `&mut Future` 却不析构引发的 Futurelock 级联死锁 [[25]](https://rfd.shared.oxide.computer/rfd/397)[[26]](https://rfd.shared.oxide.computer/rfd/400)[[27]](https://rfd.shared.oxide.computer/rfd/609)。

沿着「结构、时序、成本、演进」四维，本篇落在异步语言机制层：剖析 `Future`/`Pin` 结构与 MIR 协程时序，以 `calc/10.py` 复算判别式、双区布局、参数倍增与 10 万任务内存成本，并串起 Rust 1.33 至 1.91.1 演进（阅读地图对照《Rust 异步编程书》 [[1]](https://rust-lang.github.io/async-book/) 与《Rust 语言圣经》 [[2]](https://github.com/sunface/rust-course)，源码细节核对于 Rust 1.91.1）。边界：执行器、`RawWaker` 与 reactor 归 [RS-11](./11-executor-waker-reactor.md)，结构体 `Pin` 投影与手写自引用归 [RS-12](./12-pin-project-self-referential.md)，AFIT 静态/动态分派归 [RS-08](./08-generics-monomorphization.md)，同步闭包归 [RS-09](./09-closure-iterator-zero-cost.md)，同步锁阻塞 Tokio 归 [RS-13](./13-send-sync-mutex-channel.md)，Go 有栈协程对照见 [GS-11](https://zyaochen.github.io/go-source-scroll/11-gmp-scheduler/) 与 [GS-19](https://zyaochen.github.io/go-source-scroll/19-stack-management/)。

![Rust 异步七年演进：Pin 奠基、await 成型与闭包补齐](assets/10-async-pin-await/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何 `async fn` 调用后不执行，`.await` 编译后长什么样 | `Future::poll`、`IntoFuture`、AST→HIR `__awaitee` 与 `ResumeTy` | `rustc -Zunpretty=hir` |
| 第 2 章 | `async` 块里存了什么，为何一个临时数组让体积涨至 8.6 倍 | MIR `StateTransform` 五态、`storage_conflicts`、`prefix` 晋升 | `-Zprint-type-sizes` |
| 第 3 章 | 为何需要 `Pin`/`Unpin`/`pin!`，`Pin<Box<F>>` 固定了谁 | `#[repr(transparent)]` 契约、`super let`、`PhantomPinned`、`UnsafePinned` | `rustc` 诊断、`miri` |
| 第 4 章 | 嵌套 `async fn` 为何爆栈，何时内联何时 `Box::pin` 与 `dyn` | `#62958` 参数复制、Tokio 2 KiB / 16 KiB 装箱、AFIT 与 `AsyncFn*` | `clippy::large_futures` |
| 第 5 章 | 真实生产踩过哪些体积、取消安全、Futurelock 与别名故障 | Sentry `symbolicator`、Tokio `#6057`/`#6826`、Oxide RFD 397/609、`#63818` | `tokio-console`、DTrace、`miri` |
| 第 6 章 | 值班排查异步爆栈、内存膨胀或任务卡死怎么查与设门禁 | 12 项量化核查、Clippy/CI 门禁与单测体积断言 | `clippy`、`size_of_val` |

---

## 第 1 章 · `Future` 契约与 `.await` 脱糖：从惰性拉动到 HIR 协程循环

与调用瞬间即注册回调或分配堆栈的推送模型不同，Rust 在 RFC 2394 中确立了零运行时依赖的拉动（poll-based）模型 [[4]](https://rust-lang.github.io/rfcs/2394-async_await.html)：调用 `async fn` 只返回一个未启动的值，无人持续调用 `poll`，函数体一行都不会执行。

### 1.1 `Future::poll`、`Poll<T>` 与惰性拉动契约

`Future` 定义于 `library/core/src/future/future.rs`（Rust 1.91.1），于 Rust 1.36 稳定进入 `core`（无需分配器，兼容 `#![no_std]`） [[7]](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)[[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/future/future.rs)：

```rust
// library/core/src/future/future.rs & library/core/src/task/poll.rs (Rust 1.91.1 节选)
#[must_use = "futures do nothing unless you `.await` or poll them"]
#[lang = "future_trait"]
pub trait Future {
    #[lang = "future_output"]
    type Output;
    #[lang = "poll"]
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output>;
}
pub enum Poll<T> { Ready(T), Pending }
```

这套单方法接口锁死了三条连锁契约：

1. **接收者为 `Pin<&mut Self>`**：一旦开始首次轮询，调用方承诺该 `Future` 析构前内存地址不变，允许状态机内部持有指向自身字段的引用（第 3 章）。
2. **`Poll::Pending` 与 `Waker` 协作**：`poll` 不阻塞 OS 线程。叶节点未就绪时从 `cx` 克隆 `Waker` 登记到 reactor 或锁队列并返回 `Pending`；就绪时调 `waker.wake()` 重新入队（详述于 [RS-11](./11-executor-waker-reactor.md)）。返回 `Pending` 却未登记最新 `Waker` 会使任务永久沉睡。
3. **惰性与免费取消**：`Future` 带 `#[must_use]` 警示；调用方可在两次 `poll` 间直接 `Drop` 它来取消操作，零额外注销开销，也构成第 5.2 节 Oxide 取消安全事故的根源 [[25]](https://rfd.shared.oxide.computer/rfd/397)。

`future.rs` 末尾还提供两条常用实现：`impl<F: ?Sized + Future + Unpin> Future for &mut F`（使 `select!` 可借 `&mut` 反复轮询而不消耗所有权）与 `impl<P: DerefMut<Target: Future>> Future for Pin<P>`（允许直接对 `Pin<Box<F>>` 执行 `.await`） [[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/future/future.rs)。

### 1.2 `IntoFuture` 与 AST→HIR `.await` 脱糖源码剖析

Rust 1.39 最初只允许对 `Future` 执行 `.await` [[8]](https://blog.rust-lang.org/2019/11/07/Rust-1.39.0/)；Rust 1.64 稳定 `core::future::IntoFuture`（并为全部 `F: Future` 恒等实现），令异步构建器可直接 `.await` [[9]](https://blog.rust-lang.org/2022/09/22/Rust-1.64.0/)。在 Rust 1.91.1 的 `compiler/rustc_ast_lowering/src/expr.rs`（第 843–1048 行）中，`make_lowered_await` 将每处 `expr.await` 降级为如下等价循环 [[15]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ast_lowering/src/expr.rs)：

```rust
// compiler/rustc_ast_lowering/src/expr.rs (Rust 1.91.1 make_lowered_await 脱糖等价形式)
match ::core::future::IntoFuture::into_future(expr) {
    mut __awaitee => loop {
        match unsafe {
            ::core::future::Future::poll(
                ::core::pin::Pin::new_unchecked(&mut __awaitee),
                ::core::future::get_context(_task_context),
            )
        } {
            ::core::task::Poll::Ready(result) => break result,
            ::core::task::Poll::Pending => {}
        }
        _task_context = yield ();
    }
}
```

三处编译器细节决定其行为：

- **固定绑定名 `__awaitee`**：源码第 900–903 行注明该符号不可更名，调试器与 `-Zprint-type-sizes` 均凭 `sym::__awaitee` 定位当前挂起子 Future [[15]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ast_lowering/src/expr.rs)。
- **编译器代证 `Pin::new_unchecked`**：外层状态机被固定后，`__awaitee` 作为其结构性固定字段绝不会被用户代码移走，因此 `Pin::new_unchecked(&mut __awaitee)` 恒成立。
- **`ResumeTy` 绕过高阶生命周期与 `!Send` 污染**：`library/core/src/future/mod.rs` 第 39–68 行解释，内部协程 trait 无法表达 `for<'a, 'b> Coroutine<&'a mut Context<'b>>`（`rust#68923`），而直接存 `NonNull<Context<'static>>` 会因裸指针 `!Send`/`!Sync` 把所有 `async fn` 污染成 `!Send`。故标准库以 `pub struct ResumeTy(NonNull<Context<'static>>)` 配 `unsafe impl Send/Sync` 穿透 `yield ()`，仅在 `poll` 瞬间借 `get_context` 还原为临时 `&mut Context<'_>`（见 Rust 1.91.1 `library/core/src/future/mod.rs`）。

![单次 await 脱糖：从 poll 返回 Pending 到 Waker 唤醒](assets/10-async-pin-await/fig-02.svg)

### 1.3 `async fn` 捕获与 `Send` 自动推导边界

`async fn` 将形参与函数体打包进匿名无栈协程（`CoroutineDesugaring::Async`）并返回 `impl Future`（Rust 2024 Edition 的生命周期捕获规则见 [RS-04](./04-edition-2015-2018-2021-2024.md)）。其是否满足 `Send` 完全按 [RS-13](./13-send-sync-mutex-channel.md) 的 auto trait 规则推导：只要任意一个在 `.await` 挂起点仍未销毁的局部或临时值为 `!Send`（如 `Rc<T>`、`RefCell` 借用守卫、`std::sync::MutexGuard`），它进入对应 `SuspendN` 变体即令外层 `Future: !Send`，在 `tokio::spawn` 处报编译错误；将其收拢至 `.await` 前的 `{ ... }` 块即可剔除出挂起变体并恢复 `Send`。

---

## 第 2 章 · MIR 协程状态机与双区内存布局：编译器怎样把 `async` 压成枚举

HIR 把 `.await` 改写为 `yield ()` 后，决定运行期跳转与精确字节数的是 MIR 的 `StateTransform` 与 `rustc_abi` 协程布局器。

### 2.1 `StateTransform` 五态迁移、异常毒化与按态析构

`compiler/rustc_mir_transform/src/coroutine.rs`（Rust 1.91.1）的 `StateTransform` 将协程 MIR 编译为 `Future::poll` 与协程专属 `drop_in_place` 两份函数 [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/coroutine.rs)。状态判别式固定预留前三个系统态，$`K`$ 个 `.await` 点依次占编号 $`3 \dots 2+K`$：

```rust
// compiler/rustc_mir_transform/src/coroutine.rs (Rust 1.91.1 语义摘要)
//   0 => UNRESUMED  (仅存 upvars，未进入函数体)
//   1 => RETURNED   (已返回 Ready，再 poll 命中 ResumedAfterReturn panic)
//   2 => POISONED   (poll 期 unwind 置位，再 poll 命中 ResumedAfterPanic panic)
//   3..3+K => Suspend0 .. Suspend{K-1} (存该挂起点活跃局部与 __awaitee)
```

源码落实两条运行期守卫 [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/coroutine.rs)：其一，第 1194–1295 行在 `panic = "unwind"` 下将所有清理路径重定向到 `poison_block` 先写入 `POISONED (2)` 再继续展开，`poll` 入口的 `SwitchInt` 遇到态 1 或态 2 直接 panic，阻断已完成/已展开状态机重入；其二，第 1641 行调用的 `create_coroutine_drop_shim`（定义于同目录 `coroutine/drop.rs`）按判别式精准析构——态 0 仅析构 upvars，态 `SuspendN` 仅析构该点存活局部与 `__awaitee`，态 1/2 为空操作。

判别式宽度由 `compiler/rustc_abi/src/layout/coroutine.rs` 第 164–169 行按 `Integer::fit_unsigned(variant_fields.len() - 1)` 确定 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_abi/src/layout/coroutine.rs)。经 `calc/10.py` 复算：

| `.await` 挂起点数 $`K`$ | 总变体数（含 3 预留态） | `max_discr` | 判别式类型与字节 |
|---:|---:|---:|---|
| 1 | 4 | 3 | `u8`（1 B） |
| 10 | 13 | 12 | `u8`（1 B） |
| 253 | 256 | 255 | `u8`（1 B，单字节上限） |
| 254 | 257 | 256 | `u16`（2 B，跳档边界） |
| 65,533 | 65,536 | 65,535 | `u16`（2 B） |
| 65,534 | 65,537 | 65,536 | `u32`（4 B） |

业务 `async fn` 的判别式几乎恒占 1 B，真正拉大体积的是字段对齐填充与跨挂起点局部。

![MIR 协程五态迁移：未启动、挂起态、完成态与毒化态](assets/10-async-pin-await/fig-03.svg)

### 2.2 `storage_conflicts` 矩阵、变体内存重叠与 `prefix` 晋升陷阱

Rust 1.39 稳定前，协程曾平铺保存全部跨点局部，导致顺序 `.await` 体积呈线性求和 [[18]](https://tmandry.gitlab.io/blog/posts/optimizing-await-1/)。Tyler Mandry（PR `#60187`）引入基于 `MaybeRequiresStorage` 存储冲突矩阵的变体重叠算法，现位于 `rustc_mir_transform/src/coroutine.rs`（`compute_storage_conflicts`）与 `rustc_abi/src/layout/coroutine.rs`（`coroutine_saved_local_eligibility`） [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/coroutine.rs)[[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_abi/src/layout/coroutine.rs)[[19]](https://tmandry.gitlab.io/blog/posts/optimizing-await-2/)。

算法把跨点保存的局部变量分为两类：可重叠局部（`Assigned(VariantIdx)`）仅活于单一 `SuspendN` 变体且与其他变体局部无 `StorageLive` 冲突，因此顺序 `.await` 的 `__awaitee` 直接共享同一字节区间；不可重叠局部（`Ineligible`）凡跨越 ≥ 2 个挂起点或与他变体存在存储冲突（或整体活跃变体数 < 2），便被晋升至结构体头部的 `prefix` 区域（与 upvars、tag 同排），永远无法与任何变体重叠。

设某 `async fn` 含 16 B upvars（对齐 8）与 3 个顺序 `.await`（互斥子 Future 分别为 256 B、512 B、128 B，对齐 8），由 `calc/10.py` 复算：

| 布局形态 | `prefix` 大小 | 变体区大小 | 总大小 | 相对基准差异 |
|---|---:|---:|---:|---:|
| 重叠变体（Rust 1.39+ / 1.91.1） | 24 B（16 B upvar + 1 B tag + 7 B pad） | `max(256, 512, 128)` = 512 B | 536 B | 1.0×（基准） |
| 无重叠平铺（早期结构模型） | 24 B | `256 + 512 + 128` = 896 B | 920 B | +384 B（重叠省 41.7%） |
| 4,096 B 缓冲跨 `.await`（晋升 `prefix`） | 4,120 B（upvar + tag + 4,096 B buf） | 512 B | 4,632 B | 8.6×（拆作用域降 88.4%） |

即使某大缓冲或带非平凡 `Drop` 的局部在 `.await` 之后不再被读取，只要其 `StorageDead` 落在作用域末尾（晚于 `.await`），`MaybeRequiresStorage` 就会将其判为活跃并晋升进 `prefix`。把它包进 `.await` 前的 `{ ... }` 块或显式 `drop(buf)`，10 万条并发任务内存即可从 441.7 MiB 回落至 51.1 MiB（`calc/10.py`）。

![协程双区布局：重用变体省 41.7%，跨点缓冲胀至 8.6 倍](assets/10-async-pin-await/fig-04.svg)

### 2.3 为何 Rust 1.91.1 主动禁用协程 Niche 优化（`largest_niche: None`）

`compiler/rustc_abi/src/layout/coroutine.rs` 第 306–312 行显式屏蔽了协程向外部暴露 niche [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_abi/src/layout/coroutine.rs)：

```rust
// compiler/rustc_abi/src/layout/coroutine.rs (Rust 1.91.1 第 306–312 行)
// Suppress niches inside coroutines. If the niche is inside a field that is aliased (due to
// self-referentiality), getting the discriminant can cause aliasing violations.
// See <https://github.com/rust-lang/rust/issues/63818>, <https://github.com/rust-lang/miri/issues/3780>.
largest_niche: None,
```

若外层 `Option<MyFuture>` 借用了自引用协程内部某被引用字段的空位存放判别式，外部读取判别式就会与活跃内部指针发生别名冲突并在 Miri 下报 UB（`miri#3780`）。PR `#129313`（2024 年 8 月提交、9 月合并，Rust 1.83 落地）将其一刀切关闭（待 RFC 3467 `UnsafePinned` 落地后精细放开），故 Rust 1.91.1 中 `Option<impl Future>` 必定额外占判别式与对齐字节 [[29]](https://github.com/rust-lang/rust/pull/129313)。

---

## 第 3 章 · `Pin<Ptr>` 与 `Unpin`：用类型系统锁死自引用地址的零成本契约

`async fn` 允许局部变量跨 `.await` 被自引用（如 `let buf = [0u8; 64]; read(&mut buf).await;` 中 `__awaitee` 保存指向同结构体 `buf` 的指针）。若状态机在首次 `poll` 后被按字节 `memcpy` 移动，内部指针立刻悬垂。

### 3.1 库级契约 `Pin<Ptr>`、`Unpin` 退出阀与 Drop 保证

Rust 语义下移动恒等于按字节拷贝加逻辑失效，不支持 C++ 式移动构造回调；而为每层 `async fn` 强制加 `Box` 又会引入多余堆分配 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)[[20]](https://without.boats/blog/pin/)。Rust 1.33 经 RFC 2349 稳定 `core::pin::Pin<Ptr>` 与 `Unpin` [[3]](https://rust-lang.github.io/rfcs/2349-pin.html)[[6]](https://blog.rust-lang.org/2019/02/28/Rust-1.33.0/)：

```rust
// library/core/src/pin.rs & library/core/src/marker.rs (Rust 1.91.1 节选)
#[lang = "pin"]
#[fundamental]
#[repr(transparent)]
pub struct Pin<Ptr> { pointer: Ptr }

#[lang = "unpin"]
pub auto trait Unpin {}

pub struct PhantomPinned;
impl !Unpin for PhantomPinned {}
impl !UnsafeUnpin for PhantomPinned {}
```

把握四条规则即可看穿 `Pin`：

1. **固定目标值而非指针本身**：`Pin<Box<F>>` 指针变量可自由在栈上移动、返回，被锁死地址的是堆上的 `F`；`#[repr(transparent)]` 保证其与裸 `Ptr` 运行期 ABI 完全等价。
2. **封死 `&mut T` 出口即阻断安全搬移**：安全代码把值移出内存（`mem::swap`/`mem::replace`）的唯一入口是 `&mut T`。`Pin<Ptr>` 隐藏 `pointer` 字段，对 `!Unpin` 类型仅经 `Deref` 暴露 `&T`，将 `&mut T` 锁死在 `unsafe fn get_unchecked_mut` 后 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。
3. **`Unpin` 是默认自动穿透的退出阀**：`i32`、`String`、`&mut T`、`Box<T>` 等绝大多数类型均自动实现 `Unpin`，`Pin::new`/`Pin::get_mut`/`Pin::into_inner` 安全放行；唯有 `async` 状态机、含 `PhantomPinned` 或 `UnsafePinned` 的类型为 `!Unpin`。
4. **Drop 保证（Drop Guarantee）**：`!Unpin` 值一旦固定，在释放或复用其所占内存前须先调用 `Drop::drop`（`mem::forget` 永久不复用仍合法）。这正是 [RS-07](./07-trait-coherence-orphan.md) 第 5.1 节中 `#[fundamental]` 击穿 `Pin`（`rust#66544`）靠负实现 `!Clone`/`!DerefMut` 紧急封堵的原因。

![Pin 零成本契约：靠指针包装封死 &mut 移动，而非改值布局](assets/10-async-pin-await/fig-05.svg)

### 3.2 四种 `Pin` 构造与指针形态：从 `pin!` 宏的 `super let` 到 `BoxFuture`

Rust 1.91.1 安全代码中固定 `!Unpin` `Future` 分为栈固定与堆固定两条路，衍生四种指针形态（数字源自 `calc/10.py`）：

1. **`Pin<&mut F>`（8 B 瘦指针，0 堆分配）**：`Future::poll` 原生句柄，在循环里调用 `pinned.as_mut()` 重借用短命句柄而不消耗所有权。
2. **`core::pin::pin!(fut)`（8 B 句柄 + `F` 留当前帧，0 堆分配，Rust 1.68+）**：Rust 1.68 稳定标准库栈固定宏，替代早期 `tokio::pin!` / `pin_mut!` [[10]](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)；Rust 1.91.1 的 `library/core/src/pin.rs` 第 1955–1959 行借助 `super let` 将匿名局部提升至外层语句作用域 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)：

```rust
// library/core/src/pin.rs (Rust 1.91.1 第 1955–1960 行)
pub macro pin($value:expr $(,)?) {
    {
        super let mut pinned = $value;
        // SAFETY: The value is pinned: it is the local above which cannot be named outside this macro.
        unsafe { $crate::pin::Pin::new_unchecked(&mut pinned) }
    }
}
```

   外部无法按名触碰 `pinned`，免去 `unsafe` 且兼容 `#![no_std]`，仅受限于不能跨栈帧返回。
3. **`Pin<Box<F>>`（`Box::pin(fut)`，8 B 瘦指针 + 1 次堆分配）**：`library/alloc/src/boxed.rs` 第 321 行实现为 `Box::new(x).into()`。因其自身恒 `Unpin`，可自由跨帧返回或切断嵌套状态机膨胀；但 `Box::pin(x)` 按值接收 `x`，未内联或 Debug 下仍会先在调用栈构造 `x` 再入堆。
4. **`Pin<Box<dyn Future<Output = T> + Send>>`（16 B 胖指针 + 1 次堆分配 + vtable）**：叠加类型擦除，将任意嵌套泛型统一为 8 B 数据指针 + 8 B vtable 指针，支持异构集合、动态 trait 方法与单态化隔离（字段级安全投影详见 [RS-12](./12-pin-project-self-referential.md)）。

![四种 Pin 指针形态对照：栈宽、堆分配、动态分派与适用域](assets/10-async-pin-await/fig-06.svg)

### 3.3 `PhantomPinned` 历史遗留与 RFC 3467 `UnsafePinned`

`library/core/src/marker.rs` 第 1030–1034 行中 `PhantomPinned` 额外带有 `impl !UnsafeUnpin`。原因在于普通 `&mut T` 会附带 LLVM `noalias` 唯一性假设，而自引用协程的 `&mut Self` 与内部自引用指针重叠（`rust#63818`） [[28]](https://github.com/rust-lang/rust/issues/63818)。Rust 1.54 重开 mutable-`noalias` 时（[RS-01](./01-ownership-borrow-nll.md) 第 5.1 节）临时豁免全部 `!Unpin` 类型，将「不可移动」与「可能内部别名」绑定在了一起。RFC 3467 由此在 Rust 1.91.1 的 `library/core/src/pin/unsafe_pinned.rs` 落地 Nightly `UnsafePinned<T>`（`#125735`），以独立原语向编译器显式声明 `&mut UnsafePinned<T>` 存在别名、阻断 `noalias` 与 niche，待接入协程降级后即可根治 `#63818` [[5]](https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html)。

---

## 第 4 章 · `Future` 体积成本、编译期演进与类型擦除权衡

把运行时栈换为编译期枚举，隐蔽的成本转移体现在内存形态上：顺序 `.await` 取变体 `max`，而嵌套调用链将各层状态机拼进同一个扁平值，呈严格加法叠加——撞上参数复制缺陷时更会转为指数放大。

### 4.1 嵌套调用链加法叠加与 `rust#62958` 参数倍增机制

外层 `async fn` 的 `Suspend0` 直接按值内嵌内层 `__awaitee`。设每层含 256 B 活跃局部与 8 B 判别式/对齐（264 B/层），由 `calc/10.py` 计算嵌套深度 $`D`$ 的内联体积：$`D = 1`$ 为 264 B，$`D = 4`$ 为 1,056 B，$`D = 8`$ 达 2,112 B（越过 Tokio Debug 2,048 B 自动装箱线），$`D = 16`$ 达 4,224 B（越过 4,096 B 单页探测线），$`D = 64`$ 达 16,896 B（越过 Tokio Release 16,384 B 装箱线与 Clippy `large_futures` 默认阈值）。

更严重的放大来自 `rust-lang/rust#62958`（2019 年上报、截至 Rust 1.91.1 仍未根治） [[22]](https://github.com/rust-lang/rust/issues/62958)：`async fn` 形参在 MIR 中同时占据 upvar 槽与函数体内部移动目标，跨 `.await` 时未能与下游 `__awaitee` 合并。

1. **线性参数复制（Swatinem 2023 实测）**：将 `[u8; 1024]` 沿 `test() -> a(t) -> b(t) -> c(t)` 转发，Nightly `-Zprint-type-sizes` 显示 `c` 占 1,025 B、`b` 占 2,050 B、`a` 占 3,075 B、`test` 占 3,076 B；轮询函数 `poll_test` 栈帧达 4,128 B 并触发 `__rust_probestack`，给 `test()` 套上 `Box::pin` 后栈帧降至 2,080 B（-49.6%）且消除栈探测 [[21]](https://swatinem.de/blog/future-size/)。
2. **包装器指数放大（`rust#62958`）**：泛型包装 `async fn use_future(fut: impl Future<Output = ()>) { fut.await }` 嵌套 $`k`$ 层包裹 `test([0u8; 8192])` 时，每层同时留存参数 `fut` 与局部 `__awaitee`，体积服从精确递推：

$$S_0 = 8{,}196\ \text{B}, \qquad S_{k+1} = 2 S_k + 4$$

由 `calc/10.py` 复算并与 `#62958` 实测核对：

| 包装层数 $`k`$ | 状态机精确字节数 | 换算容量 | 与线性预期（8,236 B）及栈上限对照 |
|---:|---:|---:|---|
| $`k = 0`$ | 8,196 B | 8.0 KiB | 基准单层 Future |
| $`k = 1`$ | 16,396 B | 16.0 KiB | 1 层翻倍，越过 Tokio Release 16,384 B 阈值 |
| $`k = 3`$ | 65,596 B | 64.1 KiB | 接近 `mitmproxy` Windows 爆栈规模（~65 KiB） |
| $`k = 5`$ | 262,396 B | 256.2 KiB | 4 次拷贝即耗尽 Windows 1 MiB 线程栈 |
| $`k = 8`$ | 2,099,196 B | 2.00 MiB | 单值即击穿 Rust 默认 2 MiB 子线程栈 |
| $`k = 10`$ | 8,396,796 B | 8.01 MiB | 与 `#62958` 实测 8,396,796 B 一致，为预期 1,019.5× |

因此基础库的透明包装组合子（如 `Timeout`、`Instrumented`）一律手写 `struct` 实现 `Future` 与 `Pin` 投影，绝不写成 `async fn wrap(fut: impl Future)`。

![嵌套异步膨胀剖面：3076 B 链条与 8.01 MiB 指数放大](assets/10-async-pin-await/fig-07.svg)

### 4.2 单态化类型名膨胀与 `Pin<Box<dyn Future>>` 擦除收益

全链路 `impl Future` 还会拉长编译期符号名。由 `calc/10.py` 模拟 `tokio::time::Timeout<futures_util::future::Map<..., layer_i::{{closure}}>>` 嵌套包裹 `gateway::handler::fetch::{{closure}}`：

| 组合子深度 $`D`$ | 具名 `impl Future` 类型名长度 | `Pin<Box<dyn Future<Output = ()> + Send>>` 长度 | 压缩比 |
|---:|---:|---:|---:|
| $`D = 1`$ | 105 字符 | 40 字符 | 2.6× |
| $`D = 2`$ | 174 字符 | 40 字符 | 4.4× |
| $`D = 4`$ | 312 字符 | 40 字符 | 7.8× |
| $`D = 8`$ | 588 字符 | 40 字符 | 14.7× |

在路由边界、插件接口或低频错误分支插入一次 `Box::pin`，既可把冷分支在父枚举里的占位压至 8–16 B，也能充当单态化防火墙压低增量编译耗时（详述于 [RS-08](./08-generics-monomorphization.md)）。

### 4.3 Rust 1.75 AFIT、Rust 1.85 `AsyncFn*` 闭包与 Go 有栈协程对照

Rust 1.75 稳定 trait 内 `async fn`（AFIT）与 RPITIT，告别了 `#[async_trait]` 的强制堆装箱，但在 Rust 1.91.1 中仍默认不支持 `dyn` 对象安全且多线程场景需显式标注 `+ Send` [[11]](https://blog.rust-lang.org/2023/12/28/Rust-1.75.0/)。Rust 1.85 稳定异步闭包 `async || {}` 与 `AsyncFn`/`AsyncFnMut`/`AsyncFnOnce`（借关联类型 `CallRefFuture<'a>` 允许返回的 Future 借用闭包环境），补齐了高阶异步回调缺口 [[12]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)。

对照 Go 有栈协程（[GS-11](https://zyaochen.github.io/go-source-scroll/11-gmp-scheduler/)、[GS-19](https://zyaochen.github.io/go-source-scroll/19-stack-management/)）：goroutine 初始 2 KiB 栈按需动态翻倍搬移并重写栈指针，无需 `Pin` 与函数染色，代价是绑定运行时调度器与 GC；Rust 以无运行时、无 GC 与 `#![no_std]` 换取对内存字节的极致掌控，相应地把布局预算与取消安全交还给工程师。

---

## 第 5 章 · 典型故障与公开事故：从 Release 栈溢出到 Futurelock 级联死锁

类型系统封堵了跨线程数据竞争与自引用悬垂，但围绕 `Future` 体积、惰性轮询语义与 LLVM 别名假设，生产与编译器侧仍爆发了多起标志性公开事故。

### 5.1 【公开事故】Sentry `symbolicator` 深层嵌套栈溢出与 Tokio Release 栈爆炸（2023-01～2024-09）

- **时间与症状**：2023 年 1 月，Sentry 工程师 Arpad Borsos（Swatinem）在 `symbolicator` PR 中遭遇运行期栈溢出，排查发现嵌套 `async fn`（叠加 `moka` 缓存库深层异步调用）产出庞大状态机 [[21]](https://swatinem.de/blog/future-size/)。2023 年 10 月上报 `tokio-rs/tokio#6057`，2024 年 9 月 `mitmproxy` 团队在 Windows CI 复现同类症状：Debug 测试全绿，切到 Release 编译却触发 `Windows fatal exception: stack overflow` 无 panic 栈中止 [[23]](https://github.com/tokio-rs/tokio/issues/6057)。
- **根因**：其一，Swatinem 用 `-Zprint-type-sizes` 验证携带 1,024 B 数组的 3 层 `async fn` 形成 3,076 B Future 与 4,128 B 栈帧（越过 4,096 B 触发 `__rust_probestack`），叠加 `rust#62958` 参数重复占位 [[21]](https://swatinem.de/blog/future-size/)[[22]](https://github.com/rust-lang/rust/issues/62958)。其二，Tokio 早在 2021 年（`#4009`）仅对 Debug 模式启用 2,048 B 自动装箱，Release 模式直接按栈传递；当 `mitmproxy` 的某 Future 膨至约 65 KiB 且落于 Windows 1 MiB 默认栈上时，十余帧拷贝即爆栈（`calc/10.py`：1 MiB 仅容 16 个 64 KiB 帧） [[23]](https://github.com/tokio-rs/tokio/issues/6057)[[24]](https://github.com/tokio-rs/tokio/pull/6826)。
- **处置**：`symbolicator` 在关键边界加 `Box::pin` 将 4,128 B 栈帧压至 2,080 B [[21]](https://swatinem.de/blog/future-size/)；Tokio 于 2024 年 9 月 16 日合并 PR `#6826`（随 Tokio 1.41.0 发布），将 `BOX_FUTURE_THRESHOLD` 扩至 Release 模式（Debug 2,048 B / Release 16,384 B） [[24]](https://github.com/tokio-rs/tokio/pull/6826)；同版本合并的 PR `#6881` 则在 `runtime.spawn` span 暴露 `size.bytes` 与 `original_size.bytes`。
- **遗留与教训**：自动装箱仅覆盖 `tokio::spawn`、`block_on` 等运行时入口，按值传参入栈阶段与内层 `.await` 仍可能爆栈；CI 开启 `clippy::large_futures`（默认 16,384 B）配 `size_of_val` 单测才是治本防线。

### 5.2 【公开事故】Oxide 控制面 Omicron 异步取消状态损坏与 Futurelock 死锁（2025-08～2026-01）

- **时间与症状**：Oxide Computer Company 在 RFD 397（2025-08，David Pacheco）与 RFD 400（2025-09，Rain Paharia）复盘了控制面 Omicron 三年内多起由异步取消引发的状态损坏（`omicron#3098`、`#3351`、`#1714`、`#3356`） [[25]](https://rfd.shared.oxide.computer/rfd/397)[[26]](https://rfd.shared.oxide.computer/rfd/400)。2025 年 10 月末（2026-01 更新），RFD 609 复盘了机柜更新期间的 `oxidecomputer/omicron#9259` 级联挂死：所有访问数据库及鉴权的请求全部阻塞，CPU 闲置，无 OS 锁死锁亦无 panic [[27]](https://rfd.shared.oxide.computer/rfd/609)。
- **根因**：两类故障互为拉动模型镜像。一是取消安全破缺：任意 `.await` 都可能被外层 `select!`/`timeout`/`abort()` 静默 `Drop`，跨多个 `.await` 维护的不变量中途停止执行且编译器无法检查 [[25]](https://rfd.shared.oxide.computer/rfd/397)[[26]](https://rfd.shared.oxide.computer/rfd/400)。二是 Futurelock 死锁：`omicron#9259` 中单一任务借 `&mut` 在 `tokio::select!` 里同时轮询等待公平同步原语（容量为 1 的有界通道或公平 `tokio::sync::Mutex`）的 `Future A` 与另一分支 `Future B`；`B` 获胜后在分支体内再次 `.await` 同一锁/通道。此时 `A` 未被 `Drop`（仍稳占 FIFO 队头），又因宿主任务卡在 `B` 分支体内永不再被 `poll`，锁释放唤醒队头 `A` 后无人驱动，导致队尾 `B` 与后续全部请求永久锁死 [[27]](https://rfd.shared.oxide.computer/rfd/609)。
- **处置**：Oxide 用 DTrace 追踪定位卡点，在 RFD 400/609 确立规范：不在 `select!` 中混用 `&mut` 外部 Future 与获胜分支内的 `.await`；将独立并发工作拆至独立 `tokio::spawn`；高危操作改为准备-提交两段式并标注 cancel safety [[26]](https://rfd.shared.oxide.computer/rfd/400)[[27]](https://rfd.shared.oxide.computer/rfd/609)。
- **遗留与教训**：线程死锁检测器与 Tokio 调度器均无法察觉单任务内 Futurelock，且 `AsyncDrop`（`#126482`）仍未稳定 [[30]](https://github.com/rust-lang/rust/issues/126482)，工程侧需靠 `select!` 静态审查与超时兜底。

![Oxide Futurelock 时序：select 停轮询却不析构致锁死](assets/10-async-pin-await/fig-08.svg)

### 5.3 【公开事故】自引用协程与 LLVM `noalias` / Niche 别名健全性冲突（2019-08～2024-09）

- **时间与症状**：2019 年 8 月 `rust-lang/rust#63818` 指出，自引用 `async fn` 状态机的 `&mut Self` 与内部自引用指针重叠，违背 LLVM `noalias` 独占假设 [[28]](https://github.com/rust-lang/rust/issues/63818)。2024 年 8 月 Miri 在真实测试（`miri#3780`）捕获协程 niche 导致的别名违规：外层 `Option<Coroutine>` 借用被引用字段空位读判别式，直接触发 UB [[29]](https://github.com/rust-lang/rust/pull/129313)。
- **根因**：`Pin<&mut Self>` 作为库层包装未取消 `&mut Self` 的唯一性标注，也未在布局阶段阻断 `rustc_abi` 从自引用字段提取 niche（正如 [RS-07](./07-trait-coherence-orphan.md) 第 5.1 节 `#[fundamental]` 击穿 `Pin` 所示，纯库契约在触及编译器优化假设时存在缝隙）。
- **处置**：`rustc` 先对 `!Unpin` 豁免 mutable-`noalias`（PR `#82834`），再于 2024 年 9 月合并 PR `#129313` 在 `rustc_abi/src/layout/coroutine.rs` 置 `largest_niche: None` 彻底禁用协程 niche [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_abi/src/layout/coroutine.rs)[[29]](https://github.com/rust-lang/rust/pull/129313)；长期根治方案 RFC 3467 `UnsafePinned`（`#125735`）已进入 Rust 1.91.1 源码树待稳定 [[5]](https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html)。
- **遗留与教训**：在 `UnsafePinned` 稳定前，手写自引用异步原语不可绕过 `PhantomPinned`，且需在 CI 常态化跑 Miri 树借用回归。

### 5.4 【示意】高并发网关中 N 层 `async fn` 链的内存与栈成本推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/10.py` 复算得出）。

某七层网关单机承载 100,000 条并发连接，每条连接驱动 3 段顺序 `.await` 处理链（upvars 16 B，三段互斥子 Future 为 256 B / 512 B / 128 B）。

1. **大缓冲未拆作用域**：鉴权前声明的 4,096 B 解析缓冲区 `hdr_buf` 未放进 `.await` 前的 `{ ... }` 块，被 `rustc_abi` 标为 `Ineligible` 晋升进 `prefix`，单任务体积从 536 B 升至 4,632 B（8.6×），100,000 任务净载荷内存由 51.1 MiB 增至 441.7 MiB（多占 390.6 MiB）。
2. **深层嵌套与冷分支撑大**：若叠加 64 层 264 B 中间件（16,896 B）或罕见错误分支内联 64 KiB 审计 Future，状态机即越过 Tokio Release 16,384 B 装箱线与 `clippy::large_futures` 阈值；在 Windows 1 MiB 默认栈上连续 16 帧即耗尽栈空间。
3. **三步瘦身**：将 `hdr_buf` 收进内层作用域立降 88.4% 回落至 536 B；冷错误分支套 `Box::pin(...)` 压为 8 B 瘦指针；插件边界改用 `Pin<Box<dyn Future<Output = ()> + Send>>`（16 B 胖指针），将 8 层组合子类型名从 588 字符压成 40 字符，兼顾热路径零分配与编译速度。

![异步 Future 与 Pin 工程选型：何时内联、何时 Box::pin](assets/10-async-pin-await/fig-09.svg)

---

## 第 6 章 · Runbook：异步状态机体积、取消安全与 Futurelock 核查清单

- [ ] **CI 强制开启 `clippy::large_futures` 静态门禁**：转为 `deny`（默认阈值 16,384 B，核心高并发路径在 `clippy.toml` 下调至 `future-size-threshold = 2048`），超限阈值 = 0。命令：`cargo clippy --all-targets -- -D clippy::large_futures`。事故：Sentry `symbolicator` [[21]](https://swatinem.de/blog/future-size/)、Tokio `#6057` [[23]](https://github.com/tokio-rs/tokio/issues/6057)。
- [ ] **为核心异步入口编写 `size_of_val` 单测回归**：热点连接态建议 ≤ 1,024 B、常规业务入口 ≤ 4,096 B，超限阻断合入。命令：`cargo test future_size_budget`（断言 `std::mem::size_of_val(&fut) <= 2048`），容量复算跑 `python3 calc/10.py`。事故：Swatinem [[21]](https://swatinem.de/blog/future-size/)、第 5.4 节推演。
- [ ] **用 Nightly `-Zprint-type-sizes` 定位状态机膨胀字段**：遇体积超标或爆栈时导出完整变体偏移表，排查晋升进 `prefix` 的大局部与深层 `__awaitee`。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release | rg -A 35 "async fn"`。机制：第 2.2 节 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_abi/src/layout/coroutine.rs)。
- [ ] **核查 Tokio ≥ 1.41.0 与自动装箱观测指标**：确认依赖已含 Release 16,384 B 自动装箱（PR `#6826`），观测 `runtime.spawn` 的 `original_size.bytes`（PR `#6881`）；若自动装箱触发率 > 0%，优先源头瘦身。命令：`cargo tree -p tokio` 与 `RUSTFLAGS="--cfg tokio_unstable" cargo run` 配 `tokio-console`。事故：Tokio `#6057`/`#6826` [[23]](https://github.com/tokio-rs/tokio/issues/6057)[[24]](https://github.com/tokio-rs/tokio/pull/6826)。
- [ ] **排查 `tokio::select!` 借 `&mut Future` 引发的 Futurelock**：扫描全仓 `select!` 是否存在「条件轮询外部 `&mut` 锁/通道 Future 且获胜分支体存在 `.await`」（高危模式阈值 = 0），有则拆为独立 `tokio::spawn`。命令：`rg -n -A 25 "select!\s*\{" src/`。事故：Oxide RFD 609 [[27]](https://rfd.shared.oxide.computer/rfd/609)。
- [ ] **审计 `.await` 边界取消安全与文档标注**：核查 `select!`/`timeout`/`abort()` 下调用的取消安全性（优先 `read_buf`/`mpsc::Sender::reserve`），非取消安全接口缺 `// Cancel safety:` 说明且进入 `select!` 阈值 = 0。命令：`rg -n "(timeout|select!|abort\()" src/`。事故：Oxide RFD 397/400 [[25]](https://rfd.shared.oxide.computer/rfd/397)[[26]](https://rfd.shared.oxide.computer/rfd/400)。
- [ ] **拦截透明泛型包装触发 `#62958` 指数放大**：评审接受 `impl Future` 参数并直接 `.await` 的组合子，超过 2 层复用或处于基础库时改写为手写 `struct` 实现 `Future`。命令：`rg -n "async\s+fn\s+\w+.*impl\s+.*Future" src/`。事故：`rust#62958` [[22]](https://github.com/rust-lang/rust/issues/62958)。
- [ ] **收拢大缓冲与 `!Send` 守卫作用域防跨 `.await`**：体积 ≥ 512 B 栈数组、临时 `Vec` 与锁守卫在 `.await` 前用 `{ ... }` 或 `drop()` 释放，CI 开启 `await_holding_lock` 为 `deny`（阈值 = 0）。命令：`cargo clippy --all-targets -- -D clippy::await_holding_lock -D clippy::await_holding_refcell_ref`。机制：第 1.3/2.2 节。
- [ ] **用 `Box::pin` 隔离冷错误分支与递归 `async fn`**：当 `match`/`if` 罕见分支 Future 体积大于主分支 4 倍时，在冷分支入口套 `Box::pin(...)` 防止撑大热路径枚举。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release | rg "variant "`。机制：第 2.2/4.2 节。
- [ ] **用 `std::pin::pin!` 替代业务侧手工 `Pin::new_unchecked`**：Rust ≥ 1.68 代码库栈固定统一改用 `pin!(fut)`，业务代码裸 `Pin::new_unchecked` / `get_unchecked_mut` 阈值 = 0。命令：`rg -n "Pin::(new_unchecked|get_unchecked_mut)" src/`。机制：第 3.2 节 [[10]](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)[[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。
- [ ] **用 Miri 树借用持续回归手写 `Future` 与自引用 `Pin`**：涉及手写 `poll`、自定义 `Pin` 投影或 `PhantomPinned` 的模块，CI 常态化跑 Miri，别名报错阈值 = 0。命令：`MIRIFLAGS="-Zmiri-tree-borrows" cargo +nightly miri test`。事故：`rust#63818` / `#129313` [[28]](https://github.com/rust-lang/rust/issues/63818)[[29]](https://github.com/rust-lang/rust/pull/129313)。
- [ ] **在 `--release` 与小栈平台（含 Windows 1 MiB 栈）压测栈裕量**：集成测试覆盖 `--release` 构建防 Debug/Release 自动装箱分叉，必要时通过 `tokio::runtime::Builder::thread_stack_size` 显式校准基线。命令：`cargo test --release --all-targets`。事故：Tokio `#6057` [[23]](https://github.com/tokio-rs/tokio/issues/6057)。

---

## 延伸阅读

本书相邻篇目：

- [RS-08｜类型与容器｜泛型、单态化与动态分派的代价](./08-generics-monomorphization.md)：AFIT/RPITIT 静态单态化膨胀与 `dyn Trait` 虚表权衡。
- [RS-09｜语言机制｜闭包、迭代器与零开销抽象](./09-closure-iterator-zero-cost.md)：同步 `Fn`/`FnMut`/`FnOnce` 捕获规则与 Rust 2021 拆分捕获。
- [RS-11｜语言机制｜executor、Waker 与 reactor 的内部](./11-executor-waker-reactor.md)：`RawWakerVTable` 布局、任务队列与 epoll/kqueue 唤醒链路。
- [RS-12｜语言机制｜Pin/Projection 与自引用结构](./12-pin-project-self-referential.md)：结构体字段级安全投影、`pin-project-lite` 与 `Stream`。
- [RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md)：`!Send` 守卫阻断跨 `.await` 与同步锁卡死 Tokio 工作池的复盘。

兄弟书相关篇目：

- [Go 源码长卷 · GS-11 GMP 调度器](https://zyaochen.github.io/go-source-scroll/11-gmp-scheduler/) 与 [GS-19 栈管理与动态扩缩容](https://zyaochen.github.io/go-source-scroll/19-stack-management/)：对照 Go 有栈协程自动扩容与 Rust 无栈状态机。
- [SRE-Runtime · 06 事件循环、异步运行时与 GIL](https://zyaochen.github.io/sre-runtime/06-event-loop-async-gil/) 与 [23 C++/Rust 原生服务 SRE](https://zyaochen.github.io/sre-runtime/23-cpp-rust-native-service-sre/)：异步服务线上过载、长 poll 与资源治理。
- [SRE-System · 03 虚拟内存、栈保护页与 OOM](https://zyaochen.github.io/sre-system/03-virtual-memory-oom/)：栈保护页与 `__rust_probestack` 底层机制。

---

## 参考文献

[1] The Rust Async Working Group. Asynchronous Programming in Rust (Async Book) (2025) [https://rust-lang.github.io/async-book/](https://rust-lang.github.io/async-book/)

[2] sunface. 《Rust 语言圣经》（rust-course）async 编程与 Future 底层探秘 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[3] withoutboats. Rust RFC 2349: Pin (2018) [https://rust-lang.github.io/rfcs/2349-pin.html](https://rust-lang.github.io/rfcs/2349-pin.html)

[4] withoutboats. Rust RFC 2394: async & await syntax (2018) [https://rust-lang.github.io/rfcs/2394-async_await.html](https://rust-lang.github.io/rfcs/2394-async_await.html)

[5] Ralf Jung. Rust RFC 3467: UnsafePinned (2023) [https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html](https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html)

[6] The Rust Release Team. Announcing Rust 1.33.0: Pinning (2019) [https://blog.rust-lang.org/2019/02/28/Rust-1.33.0/](https://blog.rust-lang.org/2019/02/28/Rust-1.33.0/)

[7] The Rust Release Team. Announcing Rust 1.36.0: The Future is Here (2019) [https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)

[8] The Rust Release Team. Announcing Rust 1.39.0: async/.await (2019) [https://blog.rust-lang.org/2019/11/07/Rust-1.39.0/](https://blog.rust-lang.org/2019/11/07/Rust-1.39.0/)

[9] The Rust Release Team. Announcing Rust 1.64.0: Enhancing .await with IntoFuture (2022) [https://blog.rust-lang.org/2022/09/22/Rust-1.64.0/](https://blog.rust-lang.org/2022/09/22/Rust-1.64.0/)

[10] The Rust Release Team. Announcing Rust 1.68.0: Local Pin construction (pin!) (2023) [https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)

[11] The Rust Release Team. Announcing Rust 1.75.0: async fn and return-position impl Trait in traits (2023) [https://blog.rust-lang.org/2023/12/28/Rust-1.75.0/](https://blog.rust-lang.org/2023/12/28/Rust-1.75.0/)

[12] The Rust Release Team. Announcing Rust 1.85.0 and Rust 2024: async closures (2025) [https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)

[13] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/future/future.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/future/future.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/future/future.rs)

[14] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/pin.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)

[15] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_ast_lowering/src/expr.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ast_lowering/src/expr.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ast_lowering/src/expr.rs)

[16] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_mir_transform/src/coroutine.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/coroutine.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/coroutine.rs)

[17] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_abi/src/layout/coroutine.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_abi/src/layout/coroutine.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_abi/src/layout/coroutine.rs)

[18] Tyler Mandry. How Rust optimizes async/await I (2019) [https://tmandry.gitlab.io/blog/posts/optimizing-await-1/](https://tmandry.gitlab.io/blog/posts/optimizing-await-1/)

[19] Tyler Mandry. How Rust optimizes async/await II: Program analysis (2019) [https://tmandry.gitlab.io/blog/posts/optimizing-await-2/](https://tmandry.gitlab.io/blog/posts/optimizing-await-2/)

[20] withoutboats. Pin (2024) [https://without.boats/blog/pin/](https://without.boats/blog/pin/)

[21] Arpad Borsos (Swatinem). The size of Rust Futures (2023) [https://swatinem.de/blog/future-size/](https://swatinem.de/blog/future-size/)

[22] rust-lang/rust. Issue #62958: Async fn doubles argument size (2019) [https://github.com/rust-lang/rust/issues/62958](https://github.com/rust-lang/rust/issues/62958)

[23] tokio-rs/tokio. Issue #6057: Stack overflow in release builds with large futures (2023) [https://github.com/tokio-rs/tokio/issues/6057](https://github.com/tokio-rs/tokio/issues/6057)

[24] tokio-rs/tokio. Pull Request #6826: Always send large futures to heap (2024) [https://github.com/tokio-rs/tokio/pull/6826](https://github.com/tokio-rs/tokio/pull/6826)

[25] David Pacheco (Oxide Computer Company). RFD 397: Challenges with async/await in the control plane (2025) [https://rfd.shared.oxide.computer/rfd/397](https://rfd.shared.oxide.computer/rfd/397)

[26] Rain Paharia (Oxide Computer Company). RFD 400: Dealing with cancel safety in async Rust (2025) [https://rfd.shared.oxide.computer/rfd/400](https://rfd.shared.oxide.computer/rfd/400)

[27] David Pacheco (Oxide Computer Company). RFD 609: Futurelock (2025) [https://rfd.shared.oxide.computer/rfd/609](https://rfd.shared.oxide.computer/rfd/609)

[28] rust-lang/rust. Issue #63818: Resolve unsound interaction between noalias and self-referential data (2019) [https://github.com/rust-lang/rust/issues/63818](https://github.com/rust-lang/rust/issues/63818)

[29] rust-lang/rust. Pull Request #129313: Suppress niches in coroutines to avoid aliasing violations (2024) [https://github.com/rust-lang/rust/pull/129313](https://github.com/rust-lang/rust/pull/129313)

[30] rust-lang/rust. Issue #126482: Tracking Issue for async drop codegen (2024) [https://github.com/rust-lang/rust/issues/126482](https://github.com/rust-lang/rust/issues/126482)

---

上一篇：[RS-09｜语言机制｜闭包、迭代器与零开销抽象](./09-closure-iterator-zero-cost.md) · [目录](./README.md) · 下一篇：[RS-11｜语言机制｜executor、Waker 与 reactor 的内部](./11-executor-waker-reactor.md)
