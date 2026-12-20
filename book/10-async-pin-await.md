# RS-10｜语言机制｜async/await、Future 与 Pin

> **一句话**：Rust 将异步并发拆解为编译期无栈状态机（`async`/`await` 脱糖为 MIR 协程枚举）与库级不可移动契约（`Pin<Ptr>` + `Unpin`）两层零堆分配原语——在 Rust 1.91.1 中，每一次 `.await` 都对应 `rustc_mir_transform` 生成的一个挂起变体，`rustc_abi` 按存储冲突矩阵复用互斥局部内存，同时以禁用协程 niche 与推进 `UnsafePinned` 封堵自引用与 LLVM `noalias` 的别名冲突。
>
> 🎯 **这篇文档解决什么问题**：
> - 同一份 Tokio 异步服务在 `cargo test`（Debug 模式）全绿，切到 `cargo run --release` 或 Windows 1 MiB 线程栈环境后，无 panic 栈信息即触发 `stack overflow` 进程中止；
> - `async fn` 里仅声明了一个 4 KiB 临时缓冲区，未将其显式放入内层作用域，导致 10 万条并发任务的内存占用从 51.1 MiB 增至 441.7 MiB；
> - 在 `tokio::select!` 里用 `&mut` 轮询一个等待公平互斥锁的 `Future`，另一条 `sleep` 分支胜出并在分支体再次 `.await` 同一把锁后，全服务请求级联永久挂死，且线程死锁检测器毫无告警；
> - 明明没有写一行 `unsafe`，把 `async fn` 返回的 `Future` 传给需要 `Unpin` 的组合子或试图在 `Box::pin` 外手动调用 `.poll()` 时遭遇编译器拒绝，却说不清 `Pin<&mut F>`、`pin!(fut)`、`Pin<Box<F>>` 与 `Pin<Box<dyn Future>>` 的真实代价边界。
>
> 使用方式：第 1 章剖析 `Future::poll` 拉动契约与 AST→HIR `.await` 脱糖；第 2 章拆解 MIR `StateTransform` 状态机与 `rustc_abi` 双区变体布局；第 3 章解剖 `Pin<Ptr>`、`Unpin`、`pin!` 宏与 `UnsafePinned`；第 4 章量化 `Future` 体积膨胀、参数复制与类型擦除成本；第 5 章复盘 Sentry `symbolicator`、Tokio `#6057`/`#6826`、Oxide Omicron RFD 397/400/609 与 `rustc#63818` 公开事故及网关内存推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **`Future` 是惰性拉动状态机，`.await` 在 HIR 阶段脱糖为 `IntoFuture` + `Pin::new_unchecked` + `yield ()` 循环**：`library/core/src/future/future.rs`（Rust 1.91.1）规定单方法 `poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output>`，自 Rust 1.36 稳定 [[7]](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)[[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/future/future.rs)。Rust 1.39 稳定 `async`/`.await` [[8]](https://blog.rust-lang.org/2019/11/07/Rust-1.39.0/)，Rust 1.64 引入 `IntoFuture` [[9]](https://blog.rust-lang.org/2022/09/22/Rust-1.64.0/)；`rustc_ast_lowering/src/expr.rs` 将每个 `.await` 降级为固定命名 `__awaitee` 与 `ResumeTy` 上下文穿透循环 [[15]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ast_lowering/src/expr.rs)。
- **MIR 协程预留 3 个固定状态位，借冲突矩阵复用互斥变体可省 41.7% 空间，但跨点局部会晋升至 `prefix` 永久占位**：`compiler/rustc_mir_transform/src/coroutine.rs` 固定编码 `UNRESUMED (0)`、`RETURNED (1)` 与 `POISONED (2)`，使判别式在 $\le 253$ 个 `.await` 点时占 1 B（`u8`），第 254 个点起升为 2 B（`u16`） [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/coroutine.rs)。`compiler/rustc_abi/src/layout/coroutine.rs` 按存储活跃冲突划分可重叠变体与 `prefix` 晋升区 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_abi/src/layout/coroutine.rs)[[19]](https://tmandry.gitlab.io/blog/posts/optimizing-await-2/)；顺序 3 个互斥子 `Future`（256 / 512 / 128 B）借重叠由 920 B 压至 536 B（-41.7%），但一个 4,096 B 缓冲区若跨越 `.await` 则晋升进 `prefix` 将体积推高至 4,632 B（8.6×）。
- **`Pin<Ptr>` 是零运行时开销的库级契约，`Unpin` 默认放行，自引用协程依赖 `Pin` 与禁用 niche 守住内存安全**：Rust 1.33 经 RFC 2349 稳定 `#[repr(transparent)]` 的 `Pin<Ptr>` 与 `Unpin` auto trait [[3]](https://rust-lang.github.io/rfcs/2349-pin.html)[[6]](https://blog.rust-lang.org/2019/02/28/Rust-1.33.0/)；Rust 1.68 稳定基于 `super let` 的 `core::pin::pin!` 宏实现零堆分配栈固定 [[10]](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)[[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。为回避自引用内部指针与 LLVM `noalias` 的别名冲突（`rust#63818`），Rust 1.91.1 在协程布局里显式置 `largest_niche: None`（PR `#129313`），并推进 RFC 3467 `UnsafePinned` [[5]](https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html)[[28]](https://github.com/rust-lang/rust/issues/63818)[[29]](https://github.com/rust-lang/rust/pull/129313)。
- **深层 `async fn` 嵌套与参数重复捕获可引发线性乃至指数级膨胀，成为 Release 栈溢出的核心诱因**：`rust#62958` 揭示 `async fn` 参数跨 `.await` 时同时占用入参与挂起变体，10 层包装器将 8,192 B 载荷放大至 8,396,796 B（8.01 MiB，预期 8,236 B 的 1,019.5×） [[22]](https://github.com/rust-lang/rust/issues/62958)。Sentry `symbolicator`（2023）与 `mitmproxy` Windows CI（`tokio#6057`）先后在栈上崩溃，促成 Tokio 1.41.0（PR `#6826`）在 Release 模式引入 16,384 B 自动装箱阈值（Debug 维持 2,048 B） [[21]](https://swatinem.de/blog/future-size/)[[23]](https://github.com/tokio-rs/tokio/issues/6057)[[24]](https://github.com/tokio-rs/tokio/pull/6826)。
- **惰性拉动带来「取消安全」与「Futurelock」两面语义代价，七年演进仍未补齐 `AsyncDrop`**：Rust 1.75 稳定 trait 内 `async fn`（AFIT） [[11]](https://blog.rust-lang.org/2023/12/28/Rust-1.75.0/)，Rust 1.85 稳定异步闭包 `AsyncFn`/`AsyncFnMut`/`AsyncFnOnce` [[12]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)，而 `AsyncDrop`（`#126482`）在 Rust 1.91.1 仍处 Nightly [[30]](https://github.com/rust-lang/rust/issues/126482)。Oxide 控制面 Omicron 在 RFD 397/400/609 中记录了大量由 `.await` 处丢弃 `Future` 导致的状态损坏，以及 `select!` 停止轮询 `&mut Future` 却不析构引发的 Futurelock 级联死锁 [[25]](https://rfd.shared.oxide.computer/rfd/397)[[26]](https://rfd.shared.oxide.computer/rfd/400)[[27]](https://rfd.shared.oxide.computer/rfd/609)。

沿着「结构、时序、成本、演进」四维，本篇聚焦异步语言机制层：剖析 `Future`/`Pin` 结构定义与 MIR 协程状态机时序，以 `calc/10.py` 复算判别式字节、双区布局、参数倍增与 10 万任务内存成本，并串起 Rust 1.33 至 1.91.1 异步演进（阅读地图对照《Rust 异步编程书》 [[1]](https://rust-lang.github.io/async-book/) 与《Rust 语言圣经》 [[2]](https://github.com/sunface/rust-course)，源码细节逐行核对于 Rust 1.91.1）。边界：执行器调度、`RawWaker` 虚表与 reactor 细节归 [RS-11](./11-executor-waker-reactor.md)，结构体字段级 `Pin` 投影、`pin-project-lite` 与手写自引用归 [RS-12](./12-pin-project-self-referential.md)，AFIT/RPITIT 静态与动态分派权衡归 [RS-08](./08-generics-monomorphization.md)，同步闭包捕获归 [RS-09](./09-closure-iterator-zero-cost.md)，同步锁跨 `.await` 与 Tokio 阻塞归 [RS-13](./13-send-sync-mutex-channel.md)，Go 有栈协程对照见《Go 源码长卷》[GS-11](https://zyaochen.github.io/go-source-scroll/11-gmp-scheduler/) 与 [GS-19](https://zyaochen.github.io/go-source-scroll/19-stack-management/)。

![Rust 异步七年演进：Pin 奠基、await 成型与闭包补齐](assets/10-async-pin-await/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何 `async fn` 调用后什么都不执行，`.await` 编译后长什么样 | `Future::poll`、`Poll<T>`、`IntoFuture`、AST→HIR `__awaitee` 与 `ResumeTy` | `rustc -Zunpretty=hir` |
| 第 2 章 | `async` 块里到底存了什么，为何一个临时数组让状态机涨到 8.6 倍 | MIR `StateTransform` 五态、`storage_conflicts` 矩阵、`prefix` 晋升与变体重用 | `-Zprint-type-sizes` |
| 第 3 章 | 为何需要 `Pin`、`Unpin` 与 `pin!`，`Pin<Box<F>>` 到底固定了谁 | `#[repr(transparent)]` 库契约、`super let`、`PhantomPinned`、`UnsafePinned` | `rustc` 诊断、`miri` |
| 第 4 章 | 嵌套 `async fn` 为何栈溢出，何时内联何时 `Box::pin` 与 `dyn Future` | `#62958` 参数复制、Tokio 2 KiB / 16 KiB 自动装箱、类型名长度与 AFIT/`AsyncFn` | `clippy::large_futures` |
| 第 5 章 | 真实 Rust 生产踩过哪些 `Future` 体积、取消安全、Futurelock 与别名事故 | Sentry `symbolicator`、Tokio `#6057`/`#6826`、Oxide RFD 397/609、`rustc#63818` | `tokio-console`、DTrace、`miri` |
| 第 6 章 | 值班排查异步栈溢出、内存膨胀或任务卡死怎么查与设门禁 | 12 项量化核查、Clippy/CI 门禁与单测体积断言 | `clippy`、`size_of_val` |

---

## 第 1 章 · `Future` 契约与 `.await` 脱糖：从惰性拉动到 HIR 协程循环

与其他主流语言在调用异步函数瞬间便向运行时注册回调或分配协程堆栈不同，Rust 在 RFC 2394 中选择了「零运行时依赖 + 拉动（poll-based）」模型 [[4]](https://rust-lang.github.io/rfcs/2394-async_await.html)：调用一个 `async fn` 仅仅构造出一个未启动的值，若无人持续调用 `poll`，函数体第一行代码都不会运行。

### 1.1 `Future::poll`、`Poll<T>` 与惰性拉动契约

`Future` trait 定义在 `library/core/src/future/future.rs`（Rust 1.91.1），于 Rust 1.36 稳定进入 `core`（无需分配器，天然支持 `#![no_std]`） [[7]](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)[[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/future/future.rs)：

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

pub enum Poll<T> {
    Ready(T),
    Pending,
}
```

这套仅含 1 个关联类型与 1 个方法的接口，编码了三条对后续所有机制产生连锁反应的硬契约：

1. **接收者为 `Pin<&mut Self>` 而非 `&mut Self`**：意味着一旦首次开始轮询，调用方承诺该 `Future` 的内存地址在析构前不会再变动，为状态机内部保存指向自身字段的引用铺平道路（详见第 3 章）。
2. **`Poll::Pending` 与 `Waker` 的协作协议**：`poll` 绝不阻塞当前 OS 线程。当底层 I/O 或锁尚未就绪时，被轮询的叶节点 `Future` 从 `cx: &mut Context<'_>` 克隆 `Waker` 并登记到 reactor 或等待队列，随后返回 `Poll::Pending` 把线程交还给执行器；待事件就绪时再调用 `waker.wake()` 触发重新入队轮询（`Context` 与 `RawWaker` 虚表布局详述于 [RS-11](./11-executor-waker-reactor.md)）。若实现者返回 `Pending` 却忘记登记最新一次 `cx` 里的 `Waker`，该任务会永久沉睡。
3. **惰性与免费取消**：`Future` 只是普通的值，标准库在其上标注 `#[must_use]` 提醒「不轮询则什么都不做」。同时，调用方随时可以在两次 `poll` 之间直接丢弃该 `Future`（触发 `Drop`）来取消异步操作，无需额外的取消令牌或回调注销协议——这带来零开销取消，也埋下了第 5.2 节 Oxide 控制面遭遇的取消安全隐患 [[25]](https://rfd.shared.oxide.computer/rfd/397)。

标准库还在 `future.rs` 末尾提供了两条关键的泛型实现：其一，`impl<F: ?Sized + Future + Unpin> Future for &mut F` 允许在 `tokio::select!` 等循环中重复借用轮询一个已满足 `Unpin`（如被 `pin!` 或 `Box::pin` 包装过）的 `Future` 而不消耗其所有权；其二，`impl<P: DerefMut<Target: Future>> Future for Pin<P>` 允许直接对 `Pin<Box<F>>` 或 `Pin<&mut F>` 执行 `.await` [[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/future/future.rs)。

### 1.2 `IntoFuture` 与 AST→HIR `.await` 脱糖源码剖析

Rust 1.39 最初只允许对直接实现 `Future` 的类型使用 `.await` [[8]](https://blog.rust-lang.org/2019/11/07/Rust-1.39.0/)。Rust 1.64 稳定了 `core::future::IntoFuture`（与 `for` 循环背后的 `IntoIterator` 对称），并默认对所有 `F: Future` 做了恒等实现，使异步构建器（如 `client.get(url).timeout(t).await`）得以省略显式 `.send()` 调用 [[9]](https://blog.rust-lang.org/2022/09/22/Rust-1.64.0/)。

在 Rust 1.91.1 编译器前端 `compiler/rustc_ast_lowering/src/expr.rs`（第 843–1048 行）中，`make_lowered_await` 把每一处 `expr.await` 在 AST 降级到 HIR 阶段直接改写为如下等价代码 [[15]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ast_lowering/src/expr.rs)：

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

这段仅有十余行的 HIR 展开藏着三个编译器工程巧思：

- **固定符号名 `__awaitee`**：源码第 900–903 行注释明确指出，该局部绑定名不可改动，因为 GDB/LLDB 调试器与 `-Zprint-type-sizes` 诊断输出都依靠 `sym::__awaitee` 识别当前挂起状态机里嵌套的子 `Future` [[15]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ast_lowering/src/expr.rs)。
- **编译器代证 `Pin::new_unchecked`**：外层 `async fn` 自身只有在被固定为 `Pin<&mut Self>` 后才会被 `poll`；而 `__awaitee` 作为外层状态机的内部字段被结构性固定（structural pinning），用户代码在 `.await` 表达式内部绝无可能拿到 `&mut __awaitee` 并将其移走，因此编译器生成的 `Pin::new_unchecked(&mut __awaitee)` 恒成立。
- **`ResumeTy` 绕过协程高阶生命周期与 `!Send` 传播**：`yield ()` 返回下一次恢复时传入的 `_task_context`。按理说它应当是 `&'a mut Context<'b>`，但 `library/core/src/future/mod.rs` 第 39–68 行解释了为何编译器不能直接这么写——其一，内部 `Coroutine` trait 无法表达 `for<'a, 'b> Coroutine<&'a mut Context<'b>>`（`rust#68923`）；其二，若改用裸指针或 `NonNull<Context<'static>>`，裸指针默认的 `!Send` 与 `!Sync` 会沿着 auto trait 推导把全宇宙所有 `async fn` 都污染成 `!Send`！因此 `core::future` 引入隐藏 lang item `pub struct ResumeTy(NonNull<Context<'static>>)` 并为其手写 `unsafe impl Send/Sync`，仅在轮询瞬间经 `get_context` 还原为临时 `&mut Context<'_>`，从根源上保证 `_task_context` 不会跨挂起点拖累 `Future: Send` [[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/future/future.rs)。

![单次 await 脱糖：从 poll 返回 Pending 到 Waker 唤醒](assets/10-async-pin-await/fig-02.svg)

### 1.3 `async fn` 与 `async move {}` 的签名、捕获与 `Send` 推导

书写 `async fn fetch(id: u64) -> String` 时，编译器将其降级为返回匿名 `impl Future<Output = String>` 的普通同步函数：形参 `id` 与函数体被整体打包进一个无栈协程（`CoroutineDesugaring::Async`）的 upvars 中，并在函数签名上附加隐藏生命周期捕获规则（在 Rust 2024 Edition 中，返回位置 `impl Trait` 默认捕获全部作用域内类型与生命周期参数，详述于 [RS-04](./04-edition-2015-2018-2021-2024.md)）。

由于整个函数体最终编译成匿名结构体/枚举，该 `Future` 是否实现 `Send` 完全遵循 [RS-13](./13-send-sync-mutex-channel.md) 的 auto trait 递归规则：只要任意一个在 `.await` 点仍然存活的局部变量或临时值是 `!Send`（例如 `Rc<T>`、`RefCell::borrow()` 返回的 `Ref`、`std::sync::MutexGuard`），哪怕它在 `.await` 之后只剩下析构动作，编译器也会把它放进对应 `SuspendN` 变体字段，进而让外层 `Future` 整体变为 `!Send`，在 `tokio::spawn` 处触发编译错误。反之，若在 `.await` 前用显式块作用域 `{ let g = mtx.lock(); ... }` 结束其生命周期，该变量不进入任何 `SuspendN` 变体，`Future` 即恢复 `Send`。

---

## 第 2 章 · MIR 协程状态机与双区内存布局：编译器怎样把 `async` 压成枚举

理解 `.await` 在 HIR 变成 `yield ()` 之后，真正决定运行期行为与内存字节数的是 MIR（中级中间表示）的 `StateTransform` 与 `rustc_abi` 的协程布局算法。

### 2.1 `StateTransform` 五态迁移、异常毒化与按态析构

在 `compiler/rustc_mir_transform/src/coroutine.rs`（Rust 1.91.1）中，`StateTransform` 接收经过借用检查与 drop elaboration 的协程 MIR，一次性生成两份机器码函数：`Future::poll` 实现与协程专属的 `drop_in_place` glue [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/coroutine.rs)。

状态机的判别式（discriminant）固定预留前三个系统状态，用户代码中的第 $`0, 1, \dots, K-1`$ 个 `.await` 挂起点依次从编号 3 开始分配：

```rust
// compiler/rustc_mir_transform/src/coroutine.rs (Rust 1.91.1 语义摘要)
// 固定预留状态：
//   0 => UNRESUMED  (仅存 upvars，尚未执行函数体)
//   1 => RETURNED   (已返回 Poll::Ready，再 poll 触发 ResumedAfterReturn panic)
//   2 => POISONED   (poll 期间 unwind 置位，再 poll 触发 ResumedAfterPanic panic)
//   3..3+K => Suspend0 .. Suspend{K-1} (存该挂起点活跃局部与 __awaitee)
```

源码第 1194–1295 行清晰展示了两条运行期安全护栏 [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/coroutine.rs)：

1. **展开自动毒化（`generate_poison_block_and_redirect_unwinds_there`）**：在 `panic = "unwind"` 模式下，MIR 转换把所有可能 unwind 的清理路径重定向至专门的 `poison_block`，在继续向上栈展开前先把状态判别式写为 `POISONED (2)`。随后 `create_coroutine_resume_function` 在 `poll` 入口插入对判别式的 `SwitchInt` 跳转表：`UNRESUMED (0)` 跳向函数体入口 `START_BLOCK`，`SuspendN` 跳向对应 `yield` 之后的恢复基本块，而 `RETURNED (1)` 与 `POISONED (2)` 均直接跳入 panic 基本块（`async fn resumed after completion` / `async fn resumed after panicking`），杜绝对已销毁局部内存的二次访问。
2. **按态精准析构（`create_coroutine_drop_shim`）**：因为每个挂起点存活的局部变量集合各不相同，协程的 `drop` 同样是一个按判别式分派的状态机——在 `UNRESUMED (0)` 态仅析构尚未消费的 upvars；在 `SuspendN` 态按逆序析构该点仍存活的局部变量与当前挂起的 `__awaitee`；在 `RETURNED (1)` 与 `POISONED (2)` 态全部局部已在返回或展开时清理完毕，`drop` 为空操作。

判别式字段自身占几字节？由 `compiler/rustc_abi/src/layout/coroutine.rs` 第 164–169 行决定：`max_discr = variant_fields.len() - 1 = 2 + K`，随后调用 `Integer::fit_unsigned(max_discr)` [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_abi/src/layout/coroutine.rs)。经 `calc/10.py` 核验：

| `.await` 挂起点数量 $`K`$ | 总变体数（含 3 预留态） | 最大判别式 `max_discr` | 判别式类型与字节数 |
|---:|---:|---:|---|
| 1 | 4 | 3 | `u8`（1 B） |
| 10 | 13 | 12 | `u8`（1 B） |
| 253 | 256 | 255 | `u8`（1 B，单字节上限） |
| 254 | 257 | 256 | `u16`（2 B，跳档边界） |
| 65,533 | 65,536 | 65,535 | `u16`（2 B） |
| 65,534 | 65,537 | 65,536 | `u32`（4 B） |

绝大多数业务 `async fn` 的 `.await` 点远小于 253 个，因此状态机判别式本身仅需 1 B（而非文档草图中常被误画成的 `u32` 4 B）；真正放大体积的是字段对齐填充与跨挂起点存活的局部变量。

![MIR 协程五态迁移：未启动、挂起态、完成态与毒化态](assets/10-async-pin-await/fig-03.svg)

### 2.2 `storage_conflicts` 矩阵、变体内存重叠与 `prefix` 晋升陷阱

Rust 1.39 稳定 `async`/`.await` 之前，最早的协程实现曾像普通结构体一样把所有跨挂起点局部平铺排放，导致包含多个顺序 `.await` 的函数体积呈线性求和增长 [[18]](https://tmandry.gitlab.io/blog/posts/optimizing-await-1/)。Tyler Mandry 在 PR `#60187` 中实现了基于存储活跃分析的枚举重叠布局，这套算法在 Rust 1.91.1 中分别落于 `rustc_mir_transform/src/coroutine.rs`（`compute_storage_conflicts`，第 842–947 行）与 `rustc_abi/src/layout/coroutine.rs`（`coroutine_saved_local_eligibility`，第 42–136 行） [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/coroutine.rs)[[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_abi/src/layout/coroutine.rs)[[19]](https://tmandry.gitlab.io/blog/posts/optimizing-await-2/)。

算法将所有需要跨挂起点保存的局部变量（`saved_locals`）划分为截然不同的两类：

1. **可重叠局部（`Assigned(VariantIdx)`）**：仅出现在某一个 `SuspendN` 变体中，且通过 `MaybeRequiresStorage` 数据流分析构建的位矩阵 `storage_conflicts` 证明它与其他变体的局部不会同时处于 `StorageLive` 状态。典型代表是顺序执行的各个子 Future `__awaitee`——第 1 个 `.await` 返回并析构后，第 2 个 `.await` 的 `__awaitee` 直接复用同一片字节区间。
2. **不可重叠局部（`Ineligible`，晋升至 `prefix`）**：只要满足以下任一条件，就会被剥夺重叠资格并永久「晋升」到结构体头部的 `prefix` 区域（与 upvars、discriminant 同排）：
   - 跨越了 2 个及以上的挂起点（在多个 `SuspendN` 中同时活跃）；
   - 与另一变体中的某个可重叠局部在控制流上存在 `StorageLive` 冲突（算法采用贪心启发式，优先把冲突数更多的局部移出变体区晋升进 `prefix`）；
   - 整份协程仅有不到 2 个变体使用了可重叠局部（此时无法重叠，全部并入 `prefix` 反而省去对齐空洞）。

一旦理解了这套双区模型，异步内存体积的算术便完全透明。设一个 `async fn` 捕获 16 B upvars（对齐 8），内含 3 个顺序 `.await`，其子 Future 体积分别为 256 B、512 B、128 B（对齐 8）。由 `calc/10.py` 按 `rustc_abi/src/layout/coroutine.rs` 的 `univariant` + `StructKind::Prefixed` 规则复算：

| 布局形态 | `prefix` 大小 | 变体区大小 | 状态机总大小 | 相对精简态倍数 / 差异 |
|---|---:|---:|---:|---:|
| 重叠变体（Rust 1.39+ / 1.91.1） | 24 B（16 B upvar + 1 B tag + 7 B pad） | `max(256, 512, 128)` = 512 B | 536 B | 1.0×（基准） |
| 无重叠平铺（早期结构模型） | 24 B | `256 + 512 + 128` = 896 B | 920 B | +384 B（重叠省 41.7%） |
| 4,096 B 缓冲跨 `.await`（晋升 `prefix`） | 4,120 B（upvar + tag + 4,096 B buf） | 512 B | 4,632 B | 8.6×（拆作用域即降 88.4%） |

这段数字解释了一个线上高频反直觉现象：很多工程师以为「`buf` 在 `.await` 之后就再也没读过，NLL 会把它优化掉」。实际上，若该类型带有非平凡 `Drop`（例如 `String`、`Vec<u8>`、自定义守卫，或某些在作用域末尾才插入 `StorageDead` 的大数组绑定），只要它的 `StorageDead` 落在 `.await` 之后，MIR 的 `MaybeRequiresStorage` 就会判定它在挂起点依然需要存储槽，将其硬生生晋升进 `prefix`！把临时大缓冲或临时守卫放进 `.await` 之前的独立 `{ ... }` 块里，或是显式调用 `drop(buf)`，即可令其从 `saved_locals` 彻底消失，将 10 万条并发任务的内存占用从 441.7 MiB 直接压回 51.1 MiB（`calc/10.py`）。

![协程双区布局：重用变体省 41.7%，跨点缓冲胀至 8.6 倍](assets/10-async-pin-await/fig-04.svg)

### 2.3 为何 Rust 1.91.1 主动禁用协程 Niche 优化（`largest_niche: None`）

细读 `compiler/rustc_abi/src/layout/coroutine.rs` 第 306–312 行，会看到一段分量极重的源码注释 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_abi/src/layout/coroutine.rs)：

```rust
// compiler/rustc_abi/src/layout/coroutine.rs (Rust 1.91.1 第 306–312 行)
// Suppress niches inside coroutines. If the niche is inside a field that is aliased (due to
// self-referentiality), getting the discriminant can cause aliasing violations.
// See <https://github.com/rust-lang/rust/issues/63818>, <https://github.com/rust-lang/miri/issues/3780>.
largest_niche: None,
```

普通 Rust `enum` 会积极利用字段的空位（niche，例如 `bool` 的 `2..=255` 或 `NonNull` 的 `0`）来消除 `Option<T>` 外层判别式开销。但协程状态机可能是自引用的：如果外层 `Option<MyAsyncFnFuture>` 借用了协程内部某个正被另一字段借用的 `bool` 或引用作为 niche，在外部读取判别式时就会与内部活跃指针形成别名冲突并在 Miri 下触发 UB（`miri#3780`）。PR `#129313`（2024 年 8 月）因此一刀切关闭了协程向外部暴露 niche（直到 RFC 3467 `UnsafePinned` 落地后按字段精确屏蔽），这意味着 `Option<impl Future>` 在 Rust 1.91.1 中必定额外付出判别式与对齐字节 [[29]](https://github.com/rust-lang/rust/pull/129313)。

---

## 第 3 章 · `Pin<Ptr>` 与 `Unpin`：用类型系统锁死自引用地址的零成本契约

既然 `async fn` 状态机内部允许跨 `.await` 借用自身的局部变量（例如 `let buf = [0u8; 64]; read_into(&mut buf).await;` 中，`__awaitee` 内部保存了指向同结构体 `buf` 字段的指针），一旦该状态机在首次 `poll` 之后被 `mem::swap` 或按值搬移到新地址，指向旧地址的内部引用就会立刻悬垂并触发未定义行为（UB）。

### 3.1 为何不能靠编译器自动修补指针，而选择 `Pin<Ptr>` 库契约

C++ 借移动构造函数在搬移时修正内部指针，但 Rust 的移动（move）在语言语义上恒等于按字节 `memcpy` 加原槽位逻辑失效，编译器绝不在 move 时插入用户回调 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)[[20]](https://without.boats/blog/pin/)。若为每一层 `async fn` 强行套一层堆上 `Box` 隔离地址，又会彻底违背零开销抽象初衷——10 层嵌套 `async fn` 就会产生 10 次独立堆分配与指针跳转。

Rust 1.33 经 RFC 2349 给出的解法是 `core::pin::Pin<Ptr>` [[3]](https://rust-lang.github.io/rfcs/2349-pin.html)[[6]](https://blog.rust-lang.org/2019/02/28/Rust-1.33.0/)：

```rust
// library/core/src/pin.rs & library/core/src/marker.rs (Rust 1.91.1 节选)
#[lang = "pin"]
#[fundamental]
#[repr(transparent)]
pub struct Pin<Ptr> {
    pointer: Ptr,
}

#[lang = "unpin"]
pub auto trait Unpin {}

pub struct PhantomPinned;
impl !Unpin for PhantomPinned {}
impl !UnsafeUnpin for PhantomPinned {}
```

`Pin` 的核心设计常被初学者误解，抓准以下四点即可彻底看透：

1. **`Pin<Ptr>` 固定的是目标值（pointee），而非指针本身**：`Pin<Box<F>>` 指针变量自己可以随意在栈上移动、传参、放进 `Vec`；被锁死地址的是堆上那个 `F` 实体。并且因为 `#[repr(transparent)]`，`Pin<Ptr>` 与 `Ptr` 的运行期 ABI 布局完全一致，零额外字节。
2. **封锁 `&mut T` 出口即可阻断安全代码的一切搬移**：在安全 Rust 中，想要把已分配内存里的 `T` 搬走或覆写（`mem::replace`、`mem::swap`、`*r = new_val`），唯一通道是拿到裸 `&mut T`。`Pin<Ptr>` 只将内部 `pointer` 字段设为私有，并且对 `!Unpin` 类型仅暴露 `&T`（经 `Deref`），拒绝在安全代码里交出 `&mut T`（`get_mut()` 要求 `T: Unpin`，否则只能调用 `unsafe fn get_unchecked_mut(self)`） [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。
3. **`Unpin` 是默认自动穿透的退出阀**：绝大多数普通类型（`i32`、`String`、`Vec<T>`、甚至 `&mut T`、`Box<T>` 指针本身）对自身内存地址毫无依赖，编译器自动为其实现 `Unpin`（与 `Send`/`Sync` 同属 auto trait）。当 `T: Unpin` 时，`Pin::new(&mut val)`、`Pin::into_inner(p)` 与 `Pin::get_mut(p)` 全部安全放行，`Pin` 退化为透明包装；唯有编译器生成的 `async` 协程、含 `PhantomPinned` 或 Nightly `UnsafePinned` 的类型是 `!Unpin`。
4. **Drop 保证（Drop Guarantee）**：与 Rust 通用「内存泄漏安全」公理（[RS-13](./13-send-sync-mutex-channel.md) 第 1.3 节）配合时，`Pin` 强化了一条硬性契约——对于 `!Unpin` 值，一旦它进入固定态，在释放或复用它占据的那片内存之前，必须先运行其 `Drop::drop`（当然，`mem::forget` 永久泄漏这块内存永不复用依然合法）。这正是不能用 `Box::leak` 之外的方式回收未析构栈槽的原因，也是 [RS-07](./07-trait-coherence-orphan.md) 第 5.1 节中 `#[fundamental]` 击穿 `Pin`（`rust#66544`，通过给 `&mut Local` 写 `Clone` 逃逸固定）必须紧急靠负实现 `!Clone`/`!DerefMut` 封堵的根源。

![Pin 零成本契约：靠指针包装封死 &mut 移动，而非改值布局](assets/10-async-pin-await/fig-05.svg)

### 3.2 四种 `Pin` 构造与指针形态：从 `pin!` 宏的 `super let` 到 `BoxFuture`

要把一个 `!Unpin` 的 `Future` 固定起来才能调用 `poll`，在 Rust 1.91.1 的安全代码中只有两条正路——栈固定（锚定当前词法块）与堆固定（锚定堆分配）——衍生出四种常见指针形态：

1. **`Pin<&mut F>`（8 B 瘦指针，0 堆分配）**：最底层的轮询句柄，出现在 `Future::poll` 签名与组合子内部转发中。调用 `pinned.as_mut()` 可在每次循环里重借用出一份短命 `Pin<&mut F>` 而不消耗原句柄。
2. **`core::pin::pin!(fut)`（8 B 句柄 + 实体留当前帧，0 堆分配，Rust 1.68+）**：在 Rust 1.68 之前，栈固定只能依赖 `tokio::pin!` 或 `futures::pin_mut!` 靠变量遮蔽（shadowing）技巧实现，且要求显式语句绑定。Rust 1.68 稳定标准库 `pin!` 宏 [[10]](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)；在 Rust 1.91.1 的 `library/core/src/pin.rs` 第 1955–1959 行，它已升级为使用编译器内部临时生命周期延长语法 `super let` [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)：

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

   `super let` 将匿名局部变量 `pinned` 提升到外层 `let` 语句所在的作用域存活，且外部代码无法按名触碰 `pinned`，因此既不需要 `unsafe`、也不需要堆分配器（`#![no_std]` 友好），代价是产出的 `Pin<&mut F>` 绑定当前块生命周期，无法作为函数返回值逃逸。
3. **`Pin<Box<F>>`（`Box::pin(fut)`，8 B 瘦指针 + 1 次堆分配）**：在 `library/alloc/src/boxed.rs` 第 321 行，其实现朴素到只有一行：`pub fn pin(x: T) -> Pin<Box<T>> { Box::new(x).into() }`。因为 `Box<F>` 在堆上分配地址且 `Pin<Box<F>>` 自身恒实现 `Unpin`（`Box` 指针移动不会改变堆上 `F` 的地址），它可以跨栈帧自由返回、跨线程发送或放入结构体，同时把外层状态机的栈上占位压成 8 B 瘦指针；但需警惕第 4.1 节剖析的隐藏坑——`Box::pin(x)` 按值接收 `x: T`，在未内联或 Debug 模式下仍会先在调用栈上构造 `x` 再拷贝入堆！
4. **`Pin<Box<dyn Future<Output = T> + Send>>`（16 B 胖指针 + 1 次堆分配 + vtable）**：俗称 `BoxFuture`，在堆固定基础上叠加类型擦除，将任意复杂的嵌套泛型状态机统一抹平为 16 B 胖指针（8 B 数据指针 + 8 B vtable 指针），允许存入 `Vec<BoxFuture>`、实现 `dyn Trait` 异步方法或切断跨 crate 泛型单态化膨胀（关于结构体内部字段如何做安全投影，详见 [RS-12](./12-pin-project-self-referential.md)）。

![四种 Pin 指针形态对照：栈宽、堆分配、动态分派与适用域](assets/10-async-pin-await/fig-06.svg)

### 3.3 `PhantomPinned` 的历史遗留与 RFC 3467 `UnsafePinned`

细看第 3.1 节引用的 `library/core/src/marker.rs` 第 1030–1034 行，能发现 `PhantomPinned` 除了 `impl !Unpin` 外还多了一行神秘的 `impl !UnsafeUnpin for PhantomPinned {}`。这正是自引用与别名模型长期拉锯的印记：在 LLVM IR 中，Rust 为普通 `&mut T` 附加 `noalias` 属性（允许优化器假设无其他指针指向该区域），但一旦 `T` 是自引用状态机，`Pin<&mut Self>` 内部的 `&mut Self` 实际与状态机内部的自引用指针重叠（`rust#63818`） [[28]](https://github.com/rust-lang/rust/issues/63818)。

作为过渡方案，Rust 1.54 在重开 LLVM mutable-`noalias` 时（[RS-01](./01-ownership-borrow-nll.md) 第 5.1 节）临时将 `!Unpin` 类型豁免于 `noalias`——这却把「不能移动（`!Unpin`）」与「可能被内部别名（`!UnsafeUnpin`）」两个正交概念硬捆在了一起。为此，Ralf Jung 提出 RFC 3467，并在 Rust 1.91.1 的 `library/core/src/pin/unsafe_pinned.rs` 中落盘了 Nightly 原语 `UnsafePinned<T>`（`#125735`） [[5]](https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html)：它像 `UnsafeCell<T>` 通知编译器「`&T` 可能发生内部可变」一样，精确通知编译器「`&mut UnsafePinned<T>` 不具备唯一性保证、阻断 `noalias` 与 niche」。未来协程降级用 `UnsafePinned` 包裹被自引用的局部后，既能正式闭合 `#63818`，也能恢复非自引用协程字段的 niche 优化。

---

## 第 4 章 · `Future` 体积成本、编译期演进与类型擦除权衡

把运行时栈换成了编译期状态机，最隐蔽的账面转移体现在内存形态上：顺序 `.await` 靠变体重用取 `max`，但**嵌套调用链**把每一层外层与内层状态机拼进同一个扁平值，呈严格加法叠加——一旦撞上编译器参数重复拷贝缺陷，更会退化为指数增长。

### 4.1 嵌套调用链加法叠加与 `rust#62958` 参数倍增机制

当 `async fn a` 内部 `.await` 了 `async fn b`，后者又 `.await` 了 `async fn c`，外层 `a` 的 `Suspend0` 变体直接按值内嵌整个 `b` 的状态机，`b` 再内嵌 `c`。在理想零冗余模型下，若每层持有 $`L = 256\ \text{B}`$ 活跃局部外加 8 B 判别式与对齐（合计 264 B/层），按 `calc/10.py` 计算嵌套深度 $`D`$ 的内联体积：

- $`D = 1`$：264 B；
- $`D = 4`$：1,056 B；
- $`D = 8`$：2,112 B（已越过 Tokio Debug 模式 2,048 B 自动装箱线）；
- $`D = 16`$：4,224 B（单值即超 4,096 B 栈探测页大小）；
- $`D = 64`$：16,896 B（越过 Tokio Release 16,384 B 自动装箱线与 Clippy `large_futures` 默认阈值）。

比正常叠加更致命的是 `rust-lang/rust#62958`（2019 年上报、截至 Rust 1.91.1 仍未彻底根治的编译器缺陷） [[22]](https://github.com/rust-lang/rust/issues/62958)：`async fn foo(arg: T)` 的脱糖形式把形参 `arg` 同时作为协程 upvar 与函数体内部移动目标，在 MIR 阶段未能把入参槽位与下游 `__awaitee` 槽位合并。

1. **线性参数复制（Swatinem 2023 实测）**：将 1,024 B 的 `[u8; 1024]` 沿 `test() -> a(t) -> b(t) -> c(t)` 三层按值转发，`rustc -Zprint-type-sizes` 显示 `c` 占 1,025 B（1,024 + 1 B tag）、`b` 占 2,050 B（自身保留 `t` 的 1,024 B + 内嵌 `c` 1,025 B + 1 B tag）、`a` 占 3,075 B、`test` 占 3,076 B；轮询函数 `poll_test` 的栈帧更达到 4,128 B（1,024 B 局部副本 + 3,076 B 外层 Future + 对齐），越过 4,096 B 单页守卫线触发 `__rust_probestack`；而在 `test()` 外套一层 `Box::pin` 后，栈帧立即降至 2,080 B（-49.6%）且消除栈探测调用 [[21]](https://swatinem.de/blog/future-size/)。
2. **包装器指数放大（`rust#62958` 最小复现）**：当一个泛型包装函数 `async fn use_future(fut: impl Future<Output = ()>) { fut.await }` 嵌套调用 $`k`$ 层包裹一个 8,192 B 参数的 `test([0u8; 8192])` 时，每层同时留存参数 `fut` 与局部 `__awaitee`，体积遵循精确递推：

$$S_0 = 8{,}196\ \text{B}, \qquad S_{k+1} = 2 S_k + 4$$

由 `calc/10.py` 复算各层体积并与 `#62958` 实测比对：

| 包装层数 $`k`$ | 状态机精确字节数 | 换算容量 | 相对预期线性上限（8,236 B）与栈边界 |
|---:|---:|---:|---|
| $`k = 0`$ | 8,196 B | 8.0 KiB | 基准单层 Future |
| $`k = 1`$ | 16,396 B | 16.0 KiB | 1 层即翻倍，越过 Tokio Release 16,384 B 阈值 |
| $`k = 3`$ | 65,596 B | 64.1 KiB | 接近 `mitmproxy` Windows 栈溢出触发规模（~65 KiB） |
| $`k = 5`$ | 262,396 B | 256.2 KiB | 4 次递归/帧拷贝即耗尽 Windows 1 MiB 线程栈 |
| $`k = 8`$ | 2,099,196 B | 2.00 MiB | 单值即击穿 Rust 默认 2 MiB 子线程栈（`std::thread::Builder`） |
| $`k = 10`$ | 8,396,796 B | 8.01 MiB | 与 `#62958` 实测 8,396,796 B 字节一致，为预期 8,236 B 的 1,019.5× |

因此，编写透明转发型组合子（如 `Timeout`、`Instrument`、`Retry`）时，生态库（如 `tokio::time::Timeout`、`tracing::Instrumented`）均采用手写 `struct` 实现 `Future` 与 `Pin` 投影，绝不图省事写成 `async fn wrap(fut: impl Future)`——前者 0 倍放大，后者每套一层即乘 2。

![嵌套异步膨胀剖面：3076 B 链条与 8.01 MiB 指数放大](assets/10-async-pin-await/fig-07.svg)

### 4.2 静态单态化类型名膨胀与 `Pin<Box<dyn Future>>` 擦除收益

除了运行期栈与堆体积，全链路保持 `impl Future` 还会拉长编译期符号名与单态化代码量。因为每个 `async fn` 与异步块都生成独一无二的匿名闭包类型，层层包裹的泛型组合子会让类型名呈线性乃至乘性增长。

以 `calc/10.py` 模拟常见中间件组合链 `tokio::time::Timeout<futures_util::future::Map<..., layer_i::{{closure}}>>` 包裹基础句柄 `gateway::handler::fetch::{{closure}}`：

| 组合子嵌套深度 $`D`$ | 具名 `impl Future` 类型字符串长度 | `Pin<Box<dyn Future<Output = ()> + Send>>` 长度 | 擦除压缩比 |
|---:|---:|---:|---:|
| $`D = 1`$ | 105 字符 | 40 字符 | 2.6× |
| $`D = 2`$ | 174 字符 | 40 字符 | 4.4× |
| $`D = 4`$ | 312 字符 | 40 字符 | 7.8× |
| $`D = 8`$ | 588 字符 | 40 字符 | 14.7× |

若该组合链再叠加多个泛型状态机分叉（如 `Either<A, B>` 或 `Select`），符号名和 LLVM IR 体量会迅速抬升增量编译时间与二进制调试段体积。在请求路由边界、插件接口或冷错误处理分支（例如只在重试失败时进入的重型降级分支）放入一次 `Box::pin`，既能把父状态机内联体积从冷分支的数 KiB 压成 8–16 B，也能在编译期充当单态化防火墙（静态 vs 动态分派量化详见 [RS-08](./08-generics-monomorphization.md)）。

### 4.3 Rust 1.75 AFIT、Rust 1.85 `AsyncFn*` 闭包与 Go 有栈协程对照

Rust 1.39 稳定 `async fn` 后，有两块长期缺口直到 2023–2025 年才逐步补齐：

1. **Trait 内 `async fn`（AFIT，Rust 1.75）**：此前在 trait 中写异步方法只能依赖 `#[async_trait]` 过程宏，强制把每次调用都堆装箱为 `Pin<Box<dyn Future + Send>>`。Rust 1.75 稳定了 trait 中的 `async fn` 与返回位置 `impl Trait`（RPITIT），使静态泛型调用彻底零堆分配 [[11]](https://blog.rust-lang.org/2023/12/28/Rust-1.75.0/)；但在 Rust 1.91.1 中，含 `async fn` 的 trait 仍默认不满足 `dyn` 对象安全，且跨多线程执行器要求手动通过 `trait_variant::make` 或显式 `-> impl Future<Output = T> + Send` 补齐 `Send` 约束。
2. **异步闭包（`AsyncFn` / `AsyncFnMut` / `AsyncFnOnce`，Rust 1.85）**：传统 `FnMut() -> Fut` 无法表达「返回的 `Future` 借用了闭包自身捕获的可变状态」（受限于关联类型生命周期）。Rust 1.85 正式稳定 `async || {}` 语法与 `core::ops::async_function` 三大 trait（`CallRefFuture<'a>` 借用 `&self`/`&mut self`），并在 Rust 1.91.1 中与 `async fn` 无缝统一 [[12]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)。

与 Go 运行时对照（详见《Go 源码长卷》[GS-11](https://zyaochen.github.io/go-source-scroll/11-gmp-scheduler/) 与 [GS-19](https://zyaochen.github.io/go-source-scroll/19-stack-management/)）：Go 的 goroutine 采用可动态伸缩的有栈模型（初始 2 KiB 堆栈，遇溢出自动翻倍搬移并由运行时重写栈指针），因此天然没有 `Pin`、没有函数染色，也没有编译期大枚举栈爆炸；代价是强制自带运行时调度器、写屏障与 GC 停顿，且每次栈扩容伴随指针扫描。Rust 反其道而行之：无运行时、无 GC、允许在裸机 `#![no_std]` 上跑成千上万状态机，但把状态机布局控制、栈边界管理与取消安全如实交到了工程师手里。

---

## 第 5 章 · 典型故障与公开事故：从 Release 栈溢出到 Futurelock 级联死锁

`Pin` 与借用检查在编译期拦截了跨线程数据竞争与自引用悬垂，但围绕 `Future` 体积、惰性轮询语义与 LLVM 别名优化，过去几年依然爆发了多起极具代表性的生产与编译器公开事故。

### 5.1 【公开事故】Sentry `symbolicator` 深层嵌套栈溢出与 Tokio Release 模式栈爆炸（2023-01～2024-09）

- **时间与症状**：2023 年 1 月，Sentry 工程师 Arpad Borsos（Swatinem）在向符号化服务 `symbolicator` 提交 PR 时遭遇运行期栈溢出崩溃；用 `mem::size_of_val` 排查发现单个异步任务的状态机体积异常庞大，问题在引入深层嵌套 `async fn` 的缓存库 `moka` 后进一步放大 [[21]](https://swatinem.de/blog/future-size/)。同期及之后（2023 年 10 月上报 `tokio-rs/tokio#6057`，2024 年 9 月 `mitmproxy` 团队在 Windows CI 复现），多个 Tokio 服务出现「Debug 测试全部通过、切到 Release 编译后反而触发 `Windows fatal exception: stack overflow`（或在 macOS/Linux 上无 panic 栈直接中止）」的反常故障 [[23]](https://github.com/tokio-rs/tokio/issues/6057)。
- **根因**：两起故障同源于 `async fn` 内联嵌套叠加与 Tokio Debug/Release 行为分叉。其一，Swatinem 用 Nightly `-Zprint-type-sizes` 证明，携带 1,024 B 数组的 3 层 `async fn` 链在调用栈上形成 3,076 B Future 与 4,128 B 轮询栈帧（越过 4,096 B 触发 `__rust_probestack`），并与 `rust#62958` 参数跨层重复保留叠加 [[21]](https://swatinem.de/blog/future-size/)[[22]](https://github.com/rust-lang/rust/issues/62958)。其二，Tokio 早在 2021 年（`tokio#4009`）为缓解 Debug 模式频繁栈溢出，对 `tokio::spawn` 加入了仅在 `cfg!(debug_assertions)` 下生效的 2,048 B 自动堆装箱；进入 Release 后该保护静默关闭，当 `mitmproxy` 的某条异步调用链膨胀至约 65 KiB 且运行在默认仅 1 MiB 线程栈的 Windows 节点上时，十余帧拷贝或局部构造即击穿线程栈（`calc/10.py`：1 MiB 仅容 16 个 64 KiB 帧） [[23]](https://github.com/tokio-rs/tokio/issues/6057)[[24]](https://github.com/tokio-rs/tokio/pull/6826)。
- **处置**：Sentry `symbolicator` 在热点与 `moka` 边界显式插入 `Box::pin` 切分 Future 栈帧（实测将 4,128 B 栈预留压降至 2,080 B） [[21]](https://swatinem.de/blog/future-size/)。Tokio 团队于 2024 年 9 月 16 日合并 `mhils` 提交的 PR `#6826`（随 Tokio 1.41.0 发布），将 `BOX_FUTURE_THRESHOLD` 扩展至 Release 模式：Debug 保持 2,048 B（2 KiB），Release 新增 16,384 B（16 KiB）自动堆装箱，并在 `runtime::spawn` tracing span 中暴露 `size.bytes` 与 `original_size.bytes` 供 `tokio-console` 告警 [[24]](https://github.com/tokio-rs/tokio/pull/6826)。
- **遗留与教训**：Tokio 的自动装箱仅覆盖 `tokio::spawn` 顶层入口，且 `Box::pin(fut)` 本身仍按值接收 `fut`——在 `block_on` 顶层、嵌套 `.await` 内部或参数传递瞬间仍可能先爆栈。开启 `clippy::large_futures`（Rust 1.70+，默认阈值 16,384 B）并在 CI 对核心异步入口做 `size_of_val` 断言才是治本门禁。

### 5.2 【公开事故】Oxide 控制面 Omicron 异步取消状态损坏与 Futurelock 级联死锁（2025-08～2026-01）

- **时间与症状**：Oxide Computer Company 在使用异步 Rust 研发云控制面 Omicron 三年后，于 2025 年 8–9 月发布 RFD 397（David Pacheco）与 RFD 400（Rain Paharia），复盘了多起难以排查的线上状态损坏事故（`omicron#3098`、`#3351`、`#1714`、`#3356`），故障皆由 `Future` 在某个 `.await` 点被静默取消（`Drop`）引起 [[25]](https://rfd.shared.oxide.computer/rfd/397)[[26]](https://rfd.shared.oxide.computer/rfd/400)。2025 年 10 月末（2026 年 1 月更新），David Pacheco 又发布 RFD 609，复盘了内部测试机柜更新期间触发的一起全控制面挂死事故（`oxidecomputer/omicron#9259`）：所有访问数据库的入站请求全部阻塞，进而连鉴权也无法响应，但进程 CPU 闲置、既无 OS 锁死锁也无 panic [[27]](https://rfd.shared.oxide.computer/rfd/609)。
- **根因**：两类故障分别是 Rust 拉动模型「随时可丢弃」与「停轮询却不丢弃」的一体两面：
  1. **取消安全破缺（RFD 397/400）**：由于任何 `.await` 都是潜在的提前返回点（当外层 `select!`、`timeout` 或 `JoinHandle::abort()` 丢弃 `Future` 时，后续代码永不执行，仅触发当前 `SuspendN` 局部的同步 `Drop`），若一段异步操作跨越多个 `.await` 维护内存或外部状态机不变量（例如先修改内存状态、再 `.await` 写库、最后补发通知），中途被取消即永久遗留半成品脏状态，而 Rust 编译器无法在类型层面校验取消安全性 [[25]](https://rfd.shared.oxide.computer/rfd/397)[[26]](https://rfd.shared.oxide.computer/rfd/400)。
  2. **Futurelock 死锁（RFD 609）**：与「取消 = 析构」恰恰相反，`omicron#9259` 中单一任务通过 `&mut` 借用在 `tokio::select!` 里同时轮询等待公平同步原语（如容量为 1 的有界通道或公平 `tokio::sync::Mutex`）的 `Future A` 与另一分支 `Future B`。当 `Future B` 率先就绪，控制流进入 `B` 的分支体并再次 `.await` 同一把公平锁/通道；此时 `Future A` 既没有被 `Drop`（因此它仍稳坐 FIFO 等待队列的队头，占住了唤醒名额或通道槽位），又因为宿主任务已经卡在 `B` 分支体内而永远不会再被 `poll`！当锁释放并唤醒队头 `A` 时，无人驱动 `A` 前进并释放资源，排在队尾的 `B` 与后续所有等待者全部永久锁死 [[27]](https://rfd.shared.oxide.computer/rfd/609)。
- **处置**：Oxide 通过 DTrace 追踪单个函数调用定位了 `omicron#9259` 卡在发送者未完成的通道上，随后在 RFD 400 与 RFD 609 中确立了工程规范：避免在 `tokio::select!` 中混合借用 `&mut` 外部 `Future` 与在获胜分支体里执行 `.await`；将独立的并发操作拆分为独立的 `tokio::spawn` 任务让执行器各自驱动；对高危非取消安全操作使用「准备-提交」分离或 `Drop` 护卫保证状态可回滚，并在 API 文档显式标注 cancel safety [[26]](https://rfd.shared.oxide.computer/rfd/400)[[27]](https://rfd.shared.oxide.computer/rfd/609)。
- **遗留与教训**：传统线程死锁检测器与 Tokio 任务调度器都无法察觉单任务内部的 Futurelock，因为对调度器而言该任务「只是合法地在等一个未就绪的 Future」。此外，缺乏稳定 `AsyncDrop`（`#126482`）使异步资源清理无法挂靠在析构路径上 [[30]](https://github.com/rust-lang/rust/issues/126482)，工程侧需用 `select!` 静态审查与有界超时兜底。

![Oxide Futurelock 时序：select 停轮询却不析构致锁死](assets/10-async-pin-await/fig-08.svg)

### 5.3 【公开事故】自引用协程与 LLVM `noalias` / Niche 别名健全性冲突（2019-08～2024-08）

- **时间与症状**：2019 年 8 月（`async`/`.await` 稳定前夕），社区在 `rust-lang/rust#63818` 暴露出一条深层语言健全性缺陷：任何持有跨 `.await` 内部引用的 `async fn` 状态机，在被传入 `Future::poll(self: Pin<&mut Self>, ...)` 时，其 `&mut Self` 与状态机内部的自引用指针指向重叠内存区间，直接违背 Rust `&mut` 独占假设与 LLVM `noalias` 语义 [[28]](https://github.com/rust-lang/rust/issues/63818)。2024 年 8 月，Miri 在真实异步测试（`miri#3780`）中进一步捕获到由协程 niche 优化触发的别名违规：外层 `Option<Coroutine>` 借用协程内部被引用字段的空位存放判别式，读取判别式时直接踩坏活跃指针的别名树 [[29]](https://github.com/rust-lang/rust/pull/129313)。
- **根因**：`Pin<&mut Self>` 本身只是库层包装，既未在语义上取消 `&mut Self` 的唯一性标注，也未在类型布局引擎里阻止 `rustc_abi` 从自引用字段提取 niche（正如 [RS-07](./07-trait-coherence-orphan.md) 第 5.1 节曾因 `#[fundamental]` 允许外部为 `&mut Local` 实现 `Clone` 而击穿 `Pin` 契约一样，纯库级方案在触碰编译器底层优化假设时存在天然缝隙）。
- **处置**：编译器分两步止血——先在重开 LLVM mutable-`noalias` 时对 `!Unpin` 类型豁免 `noalias` 属性（`#54878` / PR `#82834`）；随后于 2024 年 8 月合并 PR `#129313`，在 `compiler/rustc_abi/src/layout/coroutine.rs` 强制置 `largest_niche: None` 禁止协程对外暴露 niche [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_abi/src/layout/coroutine.rs)[[29]](https://github.com/rust-lang/rust/pull/129313)。长期根治方案 RFC 3467（`UnsafePinned`，`#125735`）已在 Rust 1.91.1 源码树内完成核心原语落地，待稳定并接入协程降级 [[5]](https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html)。
- **遗留与教训**：自引用异步结构对 Miri 树借用与 LLVM 别名优化极为敏感；在 `UnsafePinned` 稳定前，手写含自引用或侵入式链表的 `unsafe` 异步原语绝不可绕过 `PhantomPinned`，且需在 CI 中用 Miri 持续回归校验。

### 5.4 【示意】高并发网关中 N 层 `async fn` 链的内存与栈成本推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/10.py` 复算得出）。

某高并发七层网关进程在单机承载 100,000 条并发连接任务，每个连接驱动一条包含「鉴权 → 路由 → 限流 → 上游代理」的 3 段顺序 `.await` 处理链（upvars 16 B，三段互斥子 Future 分别为 256 B、512 B、128 B）。

1. **未拆分缓冲区作用域的隐蔽膨胀**：工程师在鉴权前在栈上声明了一个 4,096 B 的请求头解析缓冲区 `let mut hdr_buf = [0u8; 4096];`，解析后将其中的字段拷成轻量索引，却未用 `{ ... }` 包裹 `hdr_buf` 或显式 `drop`。按 Rust 1.91.1 `rustc_abi/src/layout/coroutine.rs` 双区规则，`hdr_buf` 跨过后续 `.await` 被标为 `Ineligible` 并晋升至 `prefix`，使单任务状态机体积从 536 B 膨至 4,632 B（8.6×）。100,000 条并发连接仅状态机净载荷便从 51.1 MiB 增至 441.7 MiB（多吃 390.6 MiB RAM）。
2. **深层嵌套叠加与冷路径误内联**：若网关在路由层引入 64 层中间件 `async fn` 嵌套（每层 264 B，合计 16,896 B），或在错误处理分支直接 `.await` 一个 64 KiB 重型审计上报 `Future`，即便热路径 99.9% 不进入错误分支，该变体依然撑大整个状态机并越过 Tokio 1.41.0 Release 16,384 B 自动装箱线与 `clippy::large_futures` 阈值；若在无自动装箱保护的 `block_on` 入口或 Windows 1 MiB 线程栈中连续构造，仅 16 帧即可触发栈溢出。
3. **三步瘦身收益**：第一步将 `hdr_buf` 收进 `.await` 前的独立块作用域，单任务立降 88.4% 回落至 536 B（100,000 任务省 390.6 MiB）；第二步仅对冷错误处理分支使用 `Box::pin(report_audit(...)).await`，将其在父枚举中的占位压为 8 B 瘦指针；第三步在插件扩展点改用 `Pin<Box<dyn Future<Output = ()> + Send>>`（16 B 胖指针），将 8 层组合子类型名从 588 字符压平为 40 字符，同时兼顾热路径零堆分配与编译速度。

![异步 Future 与 Pin 工程选型：何时内联、何时 Box::pin](assets/10-async-pin-await/fig-09.svg)

---

## 第 6 章 · Runbook：异步状态机体积、取消安全与 Futurelock 核查清单

- [ ] **在 CI 强制开启 `clippy::large_futures` 静态门禁**：所有异步服务开启该 lint 并将告警转为错误（默认阈值 16,384 B，高并发核心链路建议在 `clippy.toml` 下调至 `future-size-threshold = 2048`），超限（阈值 = 0）即拆作用域或按边界 `Box::pin`。命令：`cargo clippy --all-targets -- -D clippy::large_futures`。事故：Sentry `symbolicator` [[21]](https://swatinem.de/blog/future-size/)、Tokio `#6057` [[23]](https://github.com/tokio-rs/tokio/issues/6057)。
- [ ] **为核心异步入口编写编译期/单测 `size_of_val` 体积回归测试**：对高并发连接任务与热点 RPC 处理器的顶层 Future 写单测断言（建议核心连接态 $\le 1{,}024\ \text{B}$，普通业务入口 $\le 4{,}096\ \text{B}$），超标立即阻断合入。命令：`cargo test future_size_budget`（单测内校验 `assert!(std::mem::size_of_val(&fut) <= 2048)`），配合 `python3 calc/10.py` 推演百万任务内存。事故：第 5.4 节推演与 Swatinem [[21]](https://swatinem.de/blog/future-size/)。
- [ ] **用 Nightly `-Zprint-type-sizes` 定位状态机膨胀元凶**：当某 `async fn` 体积异常增大或触发栈溢出时，导出完整变体与字段偏移表，逐项检查 `prefix` 晋升的大局部、未释放缓冲区及深层 `__awaitee`。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release | rg -A 35 "async fn"`。机制：第 2.2 节 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_abi/src/layout/coroutine.rs)、Swatinem [[21]](https://swatinem.de/blog/future-size/)。
- [ ] **核查 Tokio 版本与自动装箱监控指标**：确认依赖树中 Tokio 升级至 $\ge 1.41.0$ 以启用 Release 16,384 B 自动装箱保护，并经 `tokio-console` 或 tracing 观察 `runtime::spawn` 的 `original_size.bytes` 字段；若自动装箱触发率 > 0% 或单任务 > 16 KiB，优先源头瘦身而非依赖运行时兜底。命令：`cargo tree -p tokio` 与 `RUSTFLAGS="--cfg tokio_unstable" cargo run` 配合 `tokio-console`。事故：Tokio `#6057`/`#6826` [[23]](https://github.com/tokio-rs/tokio/issues/6057)[[24]](https://github.com/tokio-rs/tokio/pull/6826)。
- [ ] **排查在 `tokio::select!` 中借用 `&mut Future` 引发的 Futurelock**：扫描全部 `select!` 调用，检查是否存在「分支条件轮询外部 `&mut` 持有的锁/通道 Future，同时另一分支体内存在 `.await`」的模式（高危模式阈值 = 0）；有则将独立并发工作拆为独立 `tokio::spawn` 或改用拥有所有权的分支。命令：`rg -n -A 25 "select!\s*\{" src/`。事故：Oxide RFD 609（`omicron#9259`） [[27]](https://rfd.shared.oxide.computer/rfd/609)。
- [ ] **审计 `.await` 边界的取消安全与半成品状态风险**：对处于 `select!`、`tokio::time::timeout` 或 `JoinHandle::abort` 之下的异步调用逐一核对取消安全性（如 `AsyncReadExt::read_buf` 与 `mpsc::Sender::reserve` 优于直接 `read_exact` 或跨两步提交），非取消安全接口未写 `// Cancel safety:` 文档且被直接放进 `select!` 的数量阈值 = 0。命令：`rg -n "(timeout|select!|abort\()" src/`。事故：Oxide RFD 397/400 [[25]](https://rfd.shared.oxide.computer/rfd/397)[[26]](https://rfd.shared.oxide.computer/rfd/400)。
- [ ] **拦截递归或高阶泛型包装触发 `#62958` 指数放大**：评审接受 `impl Future` 参数并直接 `.await` 的公共组合子函数（`async fn wrap(fut: impl Future)`），超过 2 层复用或处于基础库中时改为手写结构体实现 `Future`（配 `pin-project-lite`），避免 $2^k$ 级联倍增。命令：`rg -n "async\s+fn\s+\w+.*impl\s+.*Future" src/`。事故：`rust#62958` [[22]](https://github.com/rust-lang/rust/issues/62958)。
- [ ] **检查大局部变量与 `!Send` 守卫是否意外跨越 `.await`**：评审热点 `async fn` 中体积 $\ge 512\ \text{B}$ 的栈数组、临时 `Vec`/缓冲区及 `RefCell`/`MutexGuard` 绑定，将其收拢至 `.await` 前的独立 `{ ... }` 块或显式 `drop()`；CI 开启 `clippy::await_holding_lock` 与 `clippy::await_holding_refcell_ref` 为 `deny`（阈值 = 0）。命令：`cargo clippy --all-targets -- -D clippy::await_holding_lock -D clippy::await_holding_refcell_ref`。机制：第 1.3/2.2 节。
- [ ] **为冷分支与递归 `async fn` 设置 `Box::pin` 边界隔离**：在 `match`/`if` 异步分支中，若某个罕见错误或重试分支的 Future 体积大于主分支的 4 倍以上，在冷分支入口包裹 `Box::pin(...)`，防冷路径撑大全部热路径状态机。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release | rg "variant "` 核对最大变体归属。机制：第 2.2/4.2 节。
- [ ] **优先用标准库 `core::pin::pin!` 替换手工 `unsafe { Pin::new_unchecked }`**：在 Rust $\ge 1.68$ 代码库中，栈上就地固定统一改用 `std::pin::pin!(fut)`，消除手写 `Pin::new_unchecked` 与 `get_unchecked_mut` 带来的悬垂与移动契约审计面（非底库业务代码 `Pin::new_unchecked` 阈值 = 0）。命令：`rg -n "Pin::(new_unchecked|get_unchecked_mut)" src/`。机制：第 3.2 节 [[10]](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)[[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。
- [ ] **用 Miri 持续回归手写 `Future` 与自引用 `Pin` 代码**：凡手动实现 `Future::poll`、自定义 `Pin` 投影或使用 `PhantomPinned` 的模块，在 CI 中运行 Miri 检测树借用与别名违规（报错阈值 = 0）。命令：`MIRIFLAGS="-Zmiri-tree-borrows" cargo +nightly miri test`。事故：`rust#63818` / PR `#129313` [[28]](https://github.com/rust-lang/rust/issues/63818)[[29]](https://github.com/rust-lang/rust/pull/129313)。
- [ ] **在跨平台 CI（含 Windows 1 MiB 栈与 Release 模式）压测异步栈裕量**：由于 Debug 自动装箱与 Release 行为历史上存在差异，且 Windows 默认线程栈仅 1 MiB（Linux 子线程 2 MiB），集成测试须覆盖 `--release` 模式，必要时通过 `tokio::runtime::Builder::thread_stack_size` 显式校验或调大工作线程栈并记录基线。命令：`cargo test --release --all-targets`。事故：Tokio `#6057` [[23]](https://github.com/tokio-rs/tokio/issues/6057)。

---

## 延伸阅读

本书相邻篇目：

- [RS-08｜类型与容器｜泛型、单态化与动态分派的代价](./08-generics-monomorphization.md)：AFIT/RPITIT 静态单态化膨胀与 `dyn Trait` 虚表权衡。
- [RS-09｜语言机制｜闭包、迭代器与零开销抽象](./09-closure-iterator-zero-cost.md)：同步 `Fn`/`FnMut`/`FnOnce` 捕获规则与 Rust 2021 拆分捕获。
- [RS-11｜语言机制｜executor、Waker 与 reactor 的内部](./11-executor-waker-reactor.md)：`RawWakerVTable` 内存布局、任务队列与 epoll/kqueue 唤醒链路。
- [RS-12｜语言机制｜Pin/Projection 与自引用结构](./12-pin-project-self-referential.md)：结构体字段级安全投影、`pin-project-lite` 与 `Stream`。
- [RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md)：`!Send` 守卫阻断跨 `.await` 与同步锁卡死 Tokio 工作池的实战复盘。

兄弟书相关篇目：

- [Go 源码长卷 · GS-11 GMP 调度器](https://zyaochen.github.io/go-source-scroll/11-gmp-scheduler/) 与 [GS-19 栈管理与动态扩缩容](https://zyaochen.github.io/go-source-scroll/19-stack-management/)：对照 Go 有栈协程自动扩容模型与 Rust 无栈状态机。
- [SRE-Runtime · 06 事件循环、异步运行时与 GIL](https://zyaochen.github.io/sre-runtime/06-event-loop-async-gil/) 与 [23 C++/Rust 原生服务 SRE](https://zyaochen.github.io/sre-runtime/23-cpp-rust-native-service-sre/)：异步服务的线上过载、长 poll 与资源治理。
- [SRE-System · 03 虚拟内存、栈保护页与 OOM](https://zyaochen.github.io/sre-system/03-virtual-memory-oom/)：操作系统栈保护页与 `__rust_probestack` 底层机制。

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
