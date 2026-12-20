# RS-12｜语言机制｜Pin/Projection 与自引用结构

> **一句话**：`Pin<Ptr>` 在运行期只是 `#[repr(transparent)]` 的零开销透明外壳，编译期借收回 `&mut T` 出口把「地址敏感值从固定起至析构完成永不移动」编码进类型契约；但仅有 `Pin` 无法安全拆分复合结构体的字段借用，工程落地仍需结构化投影宏（`pin-project-lite` / `pin-project`）、`PhantomPinned` 阻断与面向 LLVM `noalias` 的 `UnsafePinned` 演进共同兜底。
>
> 🎯 **这篇文档解决什么问题**：
> - 给自定义 `Future` 或 `Stream` 组合器实现 `poll(self: Pin<&mut Self>, ...)` 时，手握 `Pin<&mut Self>` 却无法直接同时拿到子 `Future` 的 `Pin<&mut F>` 与辅助计数器的 `&mut usize`，被迫写下高危 `unsafe` 指针映射；
> - 按直觉手写包含缓冲区与内部切片指针的自引用结构体，单测与 Debug 模式全绿，一旦发生 `mem::swap`、函数按值返回或 LLVM Release 内联优化，便立刻触发悬垂指针读与跨会话脏数据；
> - `tokio::net::UnixStream` 的 `AsyncRead::poll_read` 明明要求 `Pin<&mut Self>`，业务代码却能直接对普通 `&mut stream` 调用 `.read().await`，换到 `async_stream::stream!` 生成的流时编译器却报 `cannot be unpinned`；
> - 引入三方自引用或投影 crate（`owning_ref`、`ouroboros`、`pin-project-lite`、`pin-utils`）避开手写 `unsafe`，却在升级 Miri、LLVM 或组合 `project_replace` 与 `PinnedDrop` 时踩中隐蔽的健全性漏洞。
>
> 使用方式：第 1 章剖析地址敏感语义、`Pin<Ptr>` 源码、`Drop` 保证与结构化固定四条公理；第 2 章拆解 `pin-project-lite` 的四大编译期护栏与生态对照；第 3 章对比自引用建模路线、`rust#63818` 的 `noalias` 冲突与 `UnsafePinned`；第 4 章贯通 `UnixStream`、`Stream`（`AsyncIterator`）与 `async-stream` 的实战契约；第 5 章复盘 `ouroboros`、`owning_ref`、`pin-project-lite#100` 公开事故及悬垂交换推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **`Pin<Ptr>` 是零运行时开销的库级契约，核心在于收回 `&mut T` 出口与锁死 `Drop` 保证**：`library/core/src/pin.rs`（Rust 1.91.1）中 `Pin<Ptr>` 带 `#[repr(transparent)]`，与 `Ptr` 拥有完全相同的 8 B（瘦指针）或 16 B（胖指针）内存布局 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)[[6]](https://rust-lang.github.io/async-book/part-reference/pinning.html)。Rust 1.33 按 RFC 2349 稳定 `Pin`/`Unpin`/`PhantomPinned` [[9]](https://rust-lang.github.io/rfcs/2349-pin.html)[[12]](https://blog.rust-lang.org/2019/02/28/Rust-1.33.0/)，Rust 1.68 稳定基于 `super let` 的局部 `core::pin::pin!` 宏 [[13]](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)，Rust 1.84 稳定 `Pin::as_deref_mut` 与 8 项 `const` 上下文方法 [[14]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)；一旦固定 `!Unpin` 值，其内存直至 `Drop::drop` 执行完毕不可复写或回收 [[1]](https://doc.rust-lang.org/std/pin/index.html)。
- **仅有 `Pin` 无法安全拆分复合字段，投影正确性取决于四条结构化公理与编译期护栏**：Rust 未内置字段级固定投影语法 [[23]](https://without.boats/blog/pinned-places/)，手写 `Pin::map_unchecked_mut` 极易违反结构化 `Unpin`、`PinnedDrop`、析构通知与禁止 `#[repr(packed)]` 约束 [[1]](https://doc.rust-lang.org/std/pin/index.html)[[7]](https://doc.rust-lang.org/nomicon/other-reprs.html)。`pin-project-lite` 以零传递依赖声明式宏生成条件 `Unpin` 代理、`MustNotImplDrop` coherence 锁与 `unaligned_references` 断言 [[15]](https://github.com/taiki-e/pin-project-lite)；在 8 层异步组合器、100,000 req/s 负载下，结构化投影配合局部 `pin!` 可将每请求堆分配从 8 次（800,000 allocs/s、320 B）降至 0 次（256 B 连续帧）。
- **业务自引用优先用索引偏移消除 `unsafe`，LLVM `noalias` 暗礁正由 RFC 3467 `UnsafePinned` 接管**：对 64 B 滑动窗口，`IndexedWindow<u32>` 仅占 72 B 且天然 `Unpin`、零 `unsafe`，优于 80 B 裸指针 `Unmovable` 或 88 B `Box::pin`。自引用结构体的 `&mut Self` 与内部指针天然重叠，违背 LLVM `noalias` 独占假设（`rust#63818`） [[27]](https://github.com/rust-lang/rust/issues/63818)；Rust 1.91.1 在 `library/core/src/pin/unsafe_pinned.rs` 推进 RFC 3467 `UnsafePinned<T>` 与 `UnsafeUnpin`（Nightly `#125735`），吸收 `UnsafeCell<T>` 彻底隔离别名假设，代价是阻断 niche 优化（`Option<UnsafePinned<NonZeroU64>>` 从 8 B 涨至 16 B） [[4]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin/unsafe_pinned.rs)[[10]](https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html)[[28]](https://github.com/rust-lang/rust/issues/125735)。
- **`UnixStream` 因 `Unpin` 绕开固定摩擦，`Stream` 的 `poll_next` 用单状态机换零逐项分配**：`tokio::net::UnixStream` 实现 `AsyncRead`/`AsyncWrite` 且内部仅存句柄与 `Arc<ScheduledIo>`，天然满足 `Unpin`，故 `AsyncReadExt::read` 可在 `&mut self` 上零成本调用 `Pin::new` [[19]](https://docs.rs/tokio/latest/tokio/net/struct.UnixStream.html)。相对地，`futures_core::stream::Stream` 与 Rust 1.91.1 Nightly `core::async_iter::AsyncIterator`（RFC 2996、`#79024`）采用 `poll_next(self: Pin<&mut Self>, ...)` [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/async_iter/async_iter.rs)[[11]](https://rust-lang.github.io/rfcs/2996-async-iterator.html)[[20]](https://docs.rs/futures-core/latest/futures_core/stream/trait.Stream.html)，在 1,000 项流上保持 0 次逐项堆分配（对照盒装 `async fn next` 1,000 次分配 / 46.9 KiB），`async-stream` 则借线程局部槽指针在 stable Rust 上提供 `stream!` / `try_stream!` [[18]](https://github.com/tokio-rs/async-stream)。
- **三方自引用与投影生态存在真实健全性事故，依赖基线需硬拦截**：`ouroboros <= 0.15.0` 用 `'static` 替 `'this` 在析构时击穿 Miri 别名检查，初版转 `[u8; N]` 又令 7 B 填充字节触发未初始化 UB，至 `0.16.0` 改用 `MaybeUninit` 字节数组修复（`RUSTSEC-2023-0042`） [[24]](https://rustsec.org/advisories/RUSTSEC-2023-0042.html)；`owning_ref` 因多重 UAF 与违背 `noalias` 永久无补丁（`RUSTSEC-2022-0040`） [[25]](https://rustsec.org/advisories/RUSTSEC-2022-0040.html)；`pin-project-lite` 于 2026 年 12 月修复 `project_replace` 与 `PinnedDrop` 同时放行漏洞（`#100`，`0.2.19`）并撤回受影响版本 [[17]](https://github.com/taiki-e/pin-project-lite/issues/100)；`pin-utils` 已于 2026 年 10 月归档（`RUSTSEC-2026-0441`） [[26]](https://rustsec.org/advisories/RUSTSEC-2026-0441.html)。

沿着「结构、时序、成本、演进」四维，本篇落在异步与底层内存契约交界层：剖析 `Pin<Ptr>`、`PhantomPinned`、`UnsafePinned<T>`、`pin-project-lite` 与 `AsyncIterator` 的结构与时序，以 `calc/12.py` 复算透明壳体积、niche 退化、组合器分配次数与悬垂偏移成本，并串起 Rust 1.33 至 1.91.1 的演进脉络（阅读地图对照 Rust Async Book [[6]](https://rust-lang.github.io/async-book/part-reference/pinning.html)、Rustonomicon [[7]](https://doc.rust-lang.org/nomicon/other-reprs.html) 与《Rust 语言圣经》[[8]](https://github.com/sunface/rust-course)，源码细节以 Rust 1.91.1 核实）。边界：`async/await` 状态机生成细节归 [RS-10](./10-async-pin-await.md)，执行器与 `Waker` 归 [RS-11](./11-executor-waker-reactor.md)，同步迭代器零开销证明归 [RS-09](./09-closure-iterator-zero-cost.md)，`Drop` 展开归 [RS-03](./03-drop-raii-destructors.md)，裸指针与 `MaybeUninit` 归 [RS-19](./19-unsafe-pointer-layout.md)。

![Rust Pin 四代演进：从库契约走向语言别名隔离](assets/12-pin-project-self-referential/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `Pin` 为何零开销却挡不住字段借用难题，`ManuallyDrop` 为何危险 | `Pin<Ptr>` 透明壳、`Unpin`/`PhantomPinned`、`Drop` 保证、结构化四公理 | `rustc`、`miri` |
| 第 2 章 | `pin-project-lite` 如何在无过程宏下守住投影安全，何时换 `pin-project` | 条件 `Unpin` 代理、`MustNotImplDrop`、`not_repr_packed`、`project_replace` 互斥 | `cargo expand`、`cargo tree` |
| 第 3 章 | 自引用结构为何连 Release 优化都会击穿，`UnsafePinned` 改了什么 | 索引偏移 vs `NonNull`、`rust#63818` `noalias` 冲突、`UnsafePinned`/`UnsafeUnpin` | `miri`、`-Zprint-type-sizes` |
| 第 4 章 | 为何 `UnixStream` 不必 `pin!` 而 `stream!` 要，`poll_next` 赢在哪 | `AsyncRead` 统一签名 + 具体型 `Unpin`、`Stream::poll_next`、`async-stream` TLS 槽 | `tokio-console`、`cargo bench` |
| 第 5 章 | 真实自引用与投影库踩过哪些健全性漏洞，漏加 `PhantomPinned` 会怎样 | `ouroboros` 填充 UB、`owning_ref` UAF、`pin-project-lite#100`、悬垂交换推演 | `cargo audit`、`miri` |
| 第 6 章 | 值班审查异步组合器、自引用结构与依赖基线怎么查与设门禁 | 12 项量化核查、静态扫描、Miri 校验与依赖拦截 | `cargo audit`、`rg`、`miri` |

---

## 第 1 章 · 地址敏感、移动语义与 `Pin` 契约：为何普通指针与 `Pin` 仍不够

Rust 默认假设一切值均可平凡按位移动（trivially movable）：赋值、传参、函数返回与 `std::mem::swap` 只需执行字节拷贝（`memcpy`），编译器不会也不必调用任何类似 C++ 移动构造函数的钩子通知值「你的内存地址变了」。这一假设赋予 Rust 极简的所有权模型，却在对象内部出现指向自身字段的指针时直接失灵。

### 1.1 机械移动、地址敏感值与 `Pin<Ptr>` 的透明外壳

在 `library/core/src/pin.rs`（Rust 1.91.1）的模块规范中，「移动（*move*）」被精确定义为在机械层面把对象字节复制到新地址 [[1]](https://doc.rust-lang.org/std/pin/index.html)[[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。普通引用 `&x` 之所以安全，是因为借用检查器能看见来自对象外部的借用并在借用存活期间禁止移动 `x`；但若结构体内部字段 `slice` 指向同一结构体的字段 `data`，借用检查器无法表达这种自引用关系。一旦外部代码执行 `let b = a;` 或 `mem::swap(&mut a, &mut b)`，字节被原样搬走，`slice` 仍握着旧栈帧或旧槽位地址，瞬间沦为悬垂指针。

![自引用结构漏标 PhantomPinned 交换即悬垂](assets/12-pin-project-self-referential/fig-02.svg)

面临地址敏感状态（最典型的就是编译器为 `async fn` 生成的跨 `.await` 借用局部变量的状态机，以及侵入式双向链表节点），Rust 在 2018 年 RFC 2349 设计时曾权衡过两条路线 [[9]](https://rust-lang.github.io/rfcs/2349-pin.html)[[21]](https://without.boats/blog/pin/)：

1. **语言级 `?Move` 否定约束**：类似 `?Sized`，让不可移动类型放弃隐式 `Move` bound。但 Rust 1.0 已稳定的几乎全部泛型 trait（包含 `DerefMut::Target`、标准集合、闭包捕获等）均默认所有值可移动，事后追加 `?Move` 会把生态撕裂为两套互不兼容的接口，且违背「未开始轮询前 `async fn` 返回的 `Future` 仍可自由按值传递、放入 `Box` 或组合器」的构造需求 [[21]](https://without.boats/blog/pin/)。
2. **库级固定指针外壳 `Pin<Ptr>`**：对象出生时仍可自由移动；仅当进入地址敏感阶段时，将其放到某一指针 `Ptr` 背后并用 `Pin<Ptr>` 包装，通过隐藏裸 `&mut Ptr::Target` 访问口，借类型系统强制调用方无法执行 `mem::replace` 或 `mem::swap`。

Rust 最终选择了第二条路线，并于 Rust 1.33 稳定 `Pin<Ptr>` [[12]](https://blog.rust-lang.org/2019/02/28/Rust-1.33.0/)。在 Rust 1.91.1 的 `library/core/src/pin.rs` 中，其完整定义仅三行有效代码 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)：

```rust
// library/core/src/pin.rs (Rust 1.91.1 节选)
#[stable(feature = "pin", since = "1.33.0")]
#[lang = "pin"]
#[fundamental]
#[repr(transparent)]
#[rustc_pub_transparent]
#[derive(Copy, Clone)]
pub struct Pin<Ptr> {
    pointer: Ptr,
}

#[stable(feature = "pin", since = "1.33.0")]
impl<Ptr: Deref> Deref for Pin<Ptr> {
    type Target = Ptr::Target;
    fn deref(&self) -> &Ptr::Target { Pin::get_ref(Pin::as_ref(self)) }
}

#[stable(feature = "pin", since = "1.33.0")]
impl<Ptr: DerefMut<Target: Unpin>> DerefMut for Pin<Ptr> {
    fn deref_mut(&mut self) -> &mut Ptr::Target { Pin::get_mut(Pin::as_mut(self)) }
}
```

源码里有三处细节值得细看：
- **零运行时体积代价**：`#[repr(transparent)]` 保证 `Pin<Ptr>` 与 `Ptr` 的内存布局和调用约定完全一致。按 `calc/12.py` 核对 64 位平台，`Pin<&mut T>` 与 `&mut T` 同为 8 B，`Pin<Box<dyn Future>>` 与 `Box<dyn Future>` 同为 16 B（8 B 数据指针 + 8 B vtable 指针），增量均为 0 B。
- **固定的是 pointee，并非 `Ptr` 自身**：`Pin<Box<T>>` 可以被任意按值移动、作为函数返回值传出；移动的只是栈上 8 B 指针，堆上的 `T` 纹丝不动。正因如此，Rust 1.33 对 `Pin<Ptr>` 直接派生了 `Copy`/`Clone`（且在 Rust 1.41 手写而非派生 `PartialEq`/`Ord`/`Hash` 以防恶意 trait 实现窥探 `&self.pointer`；`#[fundamental]` 带来的孤儿规则交互与 `rust#66544` 补丁见 [RS-07](./07-trait-coherence-orphan.md) 第 5.1 节）。
- **核心封锁点在 `DerefMut` 与 `get_mut`**：`Pin<Ptr>` 对一切 `Ptr: Deref` 无条件实现只读 `Deref`（共享引用不能移走值），但 `DerefMut`、`Pin::new`、`Pin::into_inner` 与 `Pin::get_mut` 全部附加了 `Target: Unpin` 约束。面对 `!Unpin` 类型，安全 Rust 找不到任何拿到 `&mut T` 的出口，所有改写入口被迫收敛至标有 `unsafe` 的 `Pin::get_unchecked_mut` 与 `Pin::map_unchecked_mut`。

### 1.2 `Unpin`、`PhantomPinned`、`Drop` 保证与 `pin!` 宏的栈堆分界

全生态超过九成的类型并不存在地址敏感状态（整数、`String`、`Vec<T>`、普通指针、引用等）。若要求调用方在每次操作 `Pin<&mut T>` 时都写 `unsafe`，API 将寸步难行。为此 `library/core/src/marker.rs` 引入了自动特征 `Unpin` 与零大小阻断器 `PhantomPinned` [[3]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/marker.rs)：

```rust
// library/core/src/marker.rs (Rust 1.91.1 节选)
#[stable(feature = "pin", since = "1.33.0")]
#[lang = "unpin"]
pub auto trait Unpin {}

#[stable(feature = "pin", since = "1.33.0")]
#[derive(Debug, Default, Copy, Clone, Eq, PartialEq, Ord, PartialOrd, Hash)]
pub struct PhantomPinned;

#[stable(feature = "pin", since = "1.33.0")]
impl !Unpin for PhantomPinned {}
impl !UnsafeUnpin for PhantomPinned {}
```

作为 auto trait，只要结构体的全部字段均满足 `Unpin`，编译器就自动为其实现 `Unpin`；在 stable Rust 中，往结构体塞入一个 0 B、对齐为 1 B 的 `PhantomPinned` 字段（或持有 `async fn` 匿名 `Future` 这类编译器生成的 `!Unpin` 字段）即自动取消 `Unpin`。需要留意一个高频误解：`&T`、`&mut T`、`*const T`、`*mut T` 与 `Box<T>` 自身无论 `T` 是否 `Unpin`，都无条件实现 `Unpin`（指针在 Rust 1.38 经 `pin_raw` 补齐）——因为移动指针本身不移动所指对象。

比「不能移动」更隐蔽的是 `Pin` 的第二条公理——**`Drop` 保证（Drop guarantee）** [[1]](https://doc.rust-lang.org/std/pin/index.html)：从构造出 `Pin<Ptr>` 那一刻起，直到目标对象的 `Drop::drop` 被调用并结束（正常返回或 panic）之前，这块内存绝不可被释放、覆盖或复用作他用。对侵入式双向链表而言，节点在栈上固定并把裸指针挂入外部链表后，唯一通知邻居摘链的机会就在 `Drop::drop` 中；如果跳过 `Drop` 就回收内存，外部链表立刻持有一把指向已释放栈帧的悬垂指针。

`library/core/src/pin.rs` 第 566–578 行给出了最经典的违约反例：把 `T` 装进 `Pin<Box<ManuallyDrop<T>>>` 本身合法，但通过 `Pin::map_unchecked_mut(pin.as_mut(), |x| &mut **x)` 投射出 `Pin<&mut T>` 则是绝对不健全的，因为 `Box` 释放时 `ManuallyDrop` 会吞掉 `T` 的析构器，直接回收了处于固定态的 `T` 内存 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。反过来，对 `Pin<Box<T>>` 执行 `std::mem::forget` 却不违背 `Drop` 保证——被永久泄漏的堆块永不被回收复用，旧地址始终有效。

![局部 pin! 与 Box::pin 守住 Drop 保证边界](assets/12-pin-project-self-referential/fig-03.svg)

在不写 `unsafe` 的前提下，构造 `!Unpin` 类型的 `Pin` 有三条标准途径：

- **堆固定 `Box::pin(val)` / `Box::into_pin(boxed)`**（`Rc::pin`、`Arc::pin` 同理）：`Box` 拥有堆内存，一旦装入 `Pin<Box<T>>` 便剥离了拆出 `T` 的安全入口，且 `Pin<Box<T>>` 可跨函数返回。
- **静态固定 `Pin::static_ref` / `Pin::static_mut`**（Rust 1.61 稳定）：`'static` 借用永不结束，内存永不释放复写。
- **局部固定 `core::pin::pin!(expr)`**（Rust 1.68 稳定） [[13]](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)：在 Rust 1.91.1 的 `library/core/src/pin.rs` 第 1955–1961 行中，它借助编译器内部语法 `super let` 把 `$value` 绑定到外层语句作用域的匿名局部变量，再对其调用 `Pin::new_unchecked(&mut pinned)` [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。外部既无法点名触碰 `pinned`，又受借用检查器限制无法把 `Pin<&mut T>` 返回出作用域，因此在零堆分配的前提下完整守住了 `Drop` 保证。需注意在 `async fn` 内部使用 `pin!` 时，该局部变量实际存放在外层 `Future` 状态机中（可能最终位于堆上），故标准库文档称其为「局部固定（local pinning）」而非狭义栈固定。

### 1.3 为何仅有 `Pin` 仍不够：投影歧义与结构化固定四条公理

设想正在编写一个异步超时或计数组合器：

```rust
struct CountingFuture<F> {
    inner: F,       // 子 Future，可能为 !Unpin，poll 时需要 Pin<&mut F>
    polls: usize,   // 计数器，只需普通 &mut usize 即可自增
}
```

当 `Future::poll(self: Pin<&mut Self>, cx: &mut Context<'_>)` 被调用时，调用方只握着一把 `Pin<&mut CountingFuture<F>>`。此时标准库并未提供类似 `&mut self.polls` 或 `pin!(&mut self.inner)` 的内置语言语法 [[23]](https://without.boats/blog/pinned-places/)：如果试图对 `self` 解引用，因 `F` 未必 `Unpin`，`DerefMut` 根本不存在。

更根本的原因在于**字段固定语义存在二义性，编译器无法擅自代劳** [[1]](https://doc.rust-lang.org/std/pin/index.html)。给定 `Pin<&mut Struct>`，每个字段都有两种截然不同的投影选择：
- **非结构化固定（not structural）**：字段不跟随父结构体固定，允许把 `Pin<&mut Struct>` 投影为普通 `&mut Field`（如上例中的 `polls: usize`），外部可以随意 `mem::swap` 该字段，代价是任何 `unsafe` 代码都不得假设该字段地址稳定。
- **结构化固定（structural）**：一旦父结构体被固定，该字段同步进入固定态，允许把 `Pin<&mut Struct>` 投影为 `Pin<&mut Field>`（如上例中的 `inner: F`）。

一旦为任意字段选择了结构化固定，`library/core/src/pin.rs` 要求类型作者同时守住四条严格公理 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)：

1. **结构化 `Unpin`**：父结构体仅当全部结构化固定字段均满足 `Unpin` 时才可实现 `Unpin`。若错误写下无条件 `impl<F> Unpin for CountingFuture<F> {}`，调用方就能先经投影把 `!Unpin` 的 `inner` 拿去 `poll` 建立自引用，再对整个 `CountingFuture` 调 `Pin::get_mut` + `mem::swap` 移走 `inner`，当场制造 UAF。
2. **固定态析构（Pinned Destruction）**：`Drop::drop(&mut self)` 接收的是裸 `&mut self`，但结构体的生命周期终点恰恰可能处于固定态；因此 `Drop` 实现内部不可把任何结构化字段移出或交换，标准做法是在 `drop(&mut self)` 内立即包成 `unsafe { Pin::new_unchecked(self) }` 转交内部辅助函数处理。连带后果是**禁止在结构体上贴 `#[repr(packed)]`**——编译器为了析构未对齐字段会先把字段按位拷到栈上对齐临时槽再调用 `drop`，直接破坏结构化字段的地址稳定性 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)[[7]](https://doc.rust-lang.org/nomicon/other-reprs.html)。
3. **结构化析构通知（Structural Notice of Destruction）**：父容器销毁或复用内存前，所有结构化固定字段的析构器均须先运行。例如 `VecDeque<T>` 在析构某个元素时若发生 panic，标准库可能跳过剩余元素析构或直接释放缓冲，因此 `VecDeque<T>` 绝不能对外提供元素的结构化 `Pin` 投影。
4. **杜绝旁路移动操作**：任何方法都不可把结构化字段从固定父体中移走（例如对结构化 `Option<F>` 字段暴露 `take(self: Pin<&mut Self>) -> Option<F>`），也不可对含内部可变性的容器（如 `RefCell<T>`）同时允许 `Pin<&mut RefCell<T>> -> Pin<&mut T>` 与共享借用 `borrow_mut() -> &mut T`，否则两步联用就能把刚固定的 `T` 用普通 `&mut T` 搬走 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。

为什么标准库不脆脆地让所有组合器都在内部各自 `Box::pin` 子对象以省去结构化投影？`library/core/src/pin.rs` 第 178–194 行点明了性能根因：在深层异步调用链中，每叠加一层组合器（`Timeout` 包 `Map` 包 `Select` 包 `BufReader` 包底层 `Future`），若缺少共享的 `Pin` 投影契约，每层都将被迫多付一次堆分配与一次指针间接跳转。按 `calc/12.py` 建模（设每层新增状态 32 B、请求速率 100,000 req/s）：

| 组合器深度 $`D`$ | 逐层内部 `Box`（分配/req） | 逐层内部 `Box`（分配/s） | 逐层 `Box` 字节 | 结构投影 + 外层 `Box::pin` | 结构投影 + 局部 `pin!`（0 分配） | 较逐层节省字节 |
|---:|---:|---:|---:|---:|---:|---:|
| 1 层 | 1 次 | 100,000/s | 40 B | 1 次 / 40 B | 0 次 / 32 B | 8 B |
| 4 层 | 4 次 | 400,000/s | 160 B | 1 次 / 136 B | 0 次 / 128 B | 32 B |
| 8 层 | 8 次 | 800,000/s | 320 B | 1 次 / 264 B | 0 次 / 256 B | 64 B |
| 16 层 | 16 次 | 1,600,000/s | 640 B | 1 次 / 520 B | 0 次 / 512 B | 128 B |

在 $`D = 8`$ 层组合时，结构化投影把 800,000 allocs/s 压成 100,000 allocs/s（外层单次 `Box::pin`）乃至 0 allocs/s（局部 `pin!`），同时把分散在 8 处堆块的 320 B（尚不含分配器块头）折叠为单段 256 B 连续内存。这正是工程上离不开安全 Pin 投影宏的直接原因。

---

## 第 2 章 · Pin Projection 的实现机理：`pin-project-lite` 声明式宏与 `pin-project` 对照

手写 `Pin::map_unchecked_mut` 不仅样板冗长，更致命的是上述四条结构化固定公理全靠肉眼记忆维持——漏写一条编译器毫无提示。社区由此演化出两代投影宏：`pin-project`（过程宏）与 `pin-project-lite`（声明式宏）。

### 2.1 手写投影的借用冲突与一次性投影结构体设计

即便开发者牢记全部四条公理，尝试给 `CountingFuture<F>` 分别写两个独立的字段 getter 也会立刻撞上借用检查器：

```rust
// 错误尝试：两个独立方法各自消费 self: Pin<&mut Self>
impl<F> CountingFuture<F> {
    fn inner(self: Pin<&mut Self>) -> Pin<&mut F> {
        unsafe { self.map_unchecked_mut(|s| &mut s.inner) }
    }
    fn polls(self: Pin<&mut Self>) -> &mut usize {
        unsafe { &mut self.get_unchecked_mut().polls }
    }
}
```

在 `poll` 函数中，若想同时拿着 `Pin<&mut F>` 与 `&mut usize`，调用 `self.as_mut().inner()` 会独占整个 `self` 的可变借用，在返回的 `Pin<&mut F>` 释放前无法再调用 `self.as_mut().polls()`。普通结构体之所以支持字段级拆分借用（`let (a, b) = (&mut s.inner, &mut s.polls)`），是因为编译器直接看见字段路径；一旦隔着 `Pin<&mut Self>` 方法调用，字段不相交性信息就在函数边界丢失了。

解决该冲突的标准模式是**一次性投影结构体（projection struct）**：先通过单次 `unsafe { self.get_unchecked_mut() }` 拿到唯一的 `&mut Self`，在同一个函数体内同步拆出所有不相交字段借用，再分别按字段属性重新包回 `Pin<&mut F>` 或保留为普通 `&mut U`，装入临时结构体返回给调用方：

```rust
use std::pin::Pin;
use pin_project_lite::pin_project;

pin_project! {
    pub struct CountingFuture<F> {
        #[pin]
        inner: F,
        polls: usize,
    }
}

impl<F: std::future::Future> std::future::Future for CountingFuture<F> {
    type Output = (F::Output, usize);
    fn poll(self: Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<Self::Output> {
        let this = self.project(); // this.inner: Pin<&mut F>, this.polls: &mut usize
        *this.polls += 1;
        match this.inner.poll(cx) {
            std::task::Poll::Ready(v) => std::task::Poll::Ready((v, *this.polls)),
            std::task::Poll::Pending => std::task::Poll::Pending,
        }
    }
}
```

调用方全程不碰一行 `unsafe`，且 `this.inner` 与 `this.polls` 的生命周期同时绑定到传入的 `self: Pin<&mut Self>`，兼顾零分配与多字段并发可变借用。

### 2.2 深入 `pin-project-lite` 声明式宏的四大编译期护栏

`taiki-e/pin-project-lite` 之所以被 Tokio、Hyper、Tower、Tonic 等核心异步库广泛采用，关键在于它完全以 `macro_rules!` 声明式宏写成，零过程宏依赖（无需编译 `proc-macro2`、`quote`、`syn`），MSRV 低至 Rust 1.37，却在展开代码中通过四道精巧的类型系统护栏实现了与过程宏版 `pin-project` 同等级的编译期健全性保障 [[15]](https://github.com/taiki-e/pin-project-lite)。

![pin-project-lite 用四道编译期护栏锁死投影边界](assets/12-pin-project-self-referential/fig-04.svg)

翻阅 `pin-project-lite/src/lib.rs` 展开出的匿名 `const _: () = { ... };` 块，四道护栏各自锁死一条公理 [[15]](https://github.com/taiki-e/pin-project-lite)：

1. **条件 `Unpin` 私有代理与槽位霸占**：宏会生成仅包含被 `#[pin]` 标注字段的私有结构体（如 `struct __CountingFuture<'pin, F>(PhantomData<&'pin ()>, F)`），并直接为原结构体写出 `impl<F> Unpin for CountingFuture<F> where __CountingFuture<'_, F>: Unpin {}`（若标注 `#[project(!Unpin)]`，则注入 `PhantomPinned` 令条件恒不满足）。这一招一石二鸟：非 `#[pin]` 字段自动从 `Unpin` 约束中剔除；同时由于 `Unpin` 已被该 `impl` 占满，用户在其他位置再手写矛盾的 `impl<F> Unpin for CountingFuture<F> {}` 会立刻触发 Rust trait coherence 重复实现编译错误。
2. **`MustNotImplDrop` 冲突技巧封堵裸 `Drop`**：为防止用户绕开 `Pin` 直接写 `impl<F> Drop for CountingFuture<F>` 并意外在 `drop(&mut self)` 中移走 `#[pin]` 字段，宏在私有作用域内生成如下三行：

```rust
// pin-project-lite/src/lib.rs 展开核心片段（化简）
trait MustNotImplDrop {}
#[allow(clippy::drop_bounds, drop_bounds)]
impl<T: ?Sized + Drop> MustNotImplDrop for T {}
impl<F> MustNotImplDrop for CountingFuture<F> {}
```

当结构体未实现 `Drop` 时，泛型 blanket impl 不命中，`CountingFuture<F>` 仅有唯一实现，顺利过编；一旦用户私自添加普通 `impl Drop for CountingFuture<F>`，两条 `MustNotImplDrop` 实现立刻碰撞报错。需要自定义析构逻辑时，唯一合法入口是在 `pin_project!` 块内写 `impl PinnedDrop for CountingFuture<F> { fn drop(this: Pin<&mut Self>) { ... } }`，由宏统一生成外层 `Drop` 并在内部安全包装 `Pin::new_unchecked(self)`，同时阻止用户代码直接显式调用 `PinnedDrop::drop` 导致双重析构。
3. **`__assert_not_repr_packed` 拦截未对齐借用**：宏为结构体生成一段永不执行、仅参与编译检查的私有函数：

```rust
// pin-project-lite/src/lib.rs 展开核心片段（化简）
#[forbid(unaligned_references, safe_packed_borrows)]
fn __assert_not_repr_packed<F>(this: &CountingFuture<F>) {
    let _ = &this.inner;
    let _ = &this.polls;
}
```

只要原结构体贴了 `#[repr(packed)]` 或 `#[repr(packed(N))]`，对任意字段取共享引用 `&this.$field` 便会触发 `unaligned_references` 拒绝编译（自 Rust 1.69 起该检查已是编译器硬错误），杜绝打包结构体析构时隐式按位拷贝字段破坏 `Pin` 地址稳定性的漏洞 [[7]](https://doc.rust-lang.org/nomicon/other-reprs.html)[[15]](https://github.com/taiki-e/pin-project-lite)。
4. **`project_replace` 与 `PinnedDrop` 硬互斥（`0.2.19` 补丁）**：`#[project_replace = ProjReplace]` 允许在原位用新 `Self` 覆写 `Pin<&mut Self>`，先把非 `#[pin]` 字段按值移出打包为 `ProjReplace` 返回，同时对原有 `#[pin]` 字段就地调用 `drop_in_place`（在 `ProjReplace` 中以 `PhantomData` 占位）。该语义与 `PinnedDrop` 天然水火不容——自定义 `PinnedDrop::drop` 会假定所有字段都完好存在，若二者共存就会在字段移出后再度访问缺损对象。2026 年 12 月 1 日暴露的 `pin-project-lite#100` 正是宏规则漏掉了这对互斥检查，维护者于次日发布 `0.2.19`（commit `28b0bbd`）在 `__pin_project_constant` 宏分支强制校验空槽 `[]` 拦截，并撤回了受影响旧版（详见第 5.3 节） [[17]](https://github.com/taiki-e/pin-project-lite/issues/100)。

### 2.3 `pin-project-lite`、`pin-project`、`pin-utils` 与语言级提案对照

在 `pin-project-lite` 官方 README 中，作者 `taiki-e` 给出了极为坦诚的选型界线：生成的代码体量上 `pin-project-lite` 与 `pin-project` 几乎没有差别，选用 `pin-project-lite` 的唯一理由是避免引入过程宏依赖链；若项目的依赖树中本就存在 `serde_derive`、`tokio-macros` 等依赖 `syn`/`quote`/`proc-macro2` 的 crate，则使用 `pin-project` 能直接获得更清晰的编译报错、元组结构体/元组枚举变体支持以及基于 `UnsafeUnpin` 的自定义 `Unpin` 实现 [[15]](https://github.com/taiki-e/pin-project-lite)[[16]](https://github.com/taiki-e/pin-project)。

早年曾广泛用于 `futures-rs` 生态的 `pin-utils`（提供 `pin_mut!`、`unsafe_pinned!` 与 `unsafe_unpinned!`）则已正式退出历史舞台：上游仓库于 2026 年 10 月 1 日在 `0.1.1` 后归档，RustSec 于 2026 年 11 月 5 日发布 `RUSTSEC-2026-0441`，明确指引将局部固定迁移至 Rust 1.68 起内置的 `core::pin::pin!`，将字段投影迁移至 `pin-project` 或 `pin-project-lite` [[26]](https://rustsec.org/advisories/RUSTSEC-2026-0441.html)。

更长期的演进方向在于消除库级宏的必要性。2024 年 7 月，RFC 2349 作者 withoutboats 在《Pinned places》中提出把「固定」提升为类似可变性（`mut`）的语言级 place 修饰符（`&pin mut T`），从而原生支持隐式重借用（免去反复调用 `.as_mut()`）与编译器校验的结构化字段投影 [[23]](https://without.boats/blog/pinned-places/)；不过截至 Rust 1.91.1，这些提案仍处于设计与讨论阶段，生产代码仍以 `core::pin::pin!` + `pin-project-lite` / `pin-project` 为稳定基线。

![五种 Pin 投影与自引用路线对照：安全与代价取舍](assets/12-pin-project-self-referential/fig-05.svg)

---

## 第 3 章 · 自引用结构体的安全建模：`Unmovable` 裸指针、偏移索引与 `UnsafePinned` 演进

在工程实践里，「需要自引用」往往混杂着两类截然不同的需求：一类是业务数据想在一个对象内同时保存底层缓冲区与指向该缓冲区的子切片（如零拷贝协议帧解析器、配置缓存）；另一类是编译器生成的异步状态机或侵入式运行时节点，其内部确实持有跨状态挂起的裸指针。两者的正确解法与安全边界相去甚远。

### 3.1 自引用三代建模路线与字节布局算术

以一个包含 64 B 缓冲区与活动子切片窗口的解析器为例，对比四种典型设计的 64 位布局（全部数字由 `calc/12.py` 按 Rust 1.91.1 `#[repr(Rust)]` 对齐规则复算）：

| 实现方案 | 栈占用 | 堆占用 | 总占用 | 是否 `Unpin` | 是否需 `unsafe` | 核心特征 |
|---|---:|---:|---:|---|---|---|
| `IndexedWindow<u32>`（`data` + `start` + `len`） | 72 B | 0 B | 72 B | 是 | 否 | 移动后偏移恒有效，读取时仅做一次切片边界检查 |
| `IndexedWindow<usize>`（`data` + `start` + `len`） | 80 B | 0 B | 80 B | 是 | 否 | 与 `NonNull<[u8]>` 等宽，零 `unsafe`、零 Miri 风险 |
| `Unmovable`（`NonNull<[u8]>` + `PhantomPinned`） | 80 B | 0 B | 80 B | 否 | 是 | 须配合 `pin!` 局部固定，违约移动即 UAF |
| `Box::pin(Unmovable)`（堆固定） | 8 B | 80 B | 88 B | 句柄 `Unpin` | 是 | 可跨函数返回，多付 1 次堆分配与 8 B 指针 |

源码层面上，标准库 `library/core/src/pin.rs` 第 413–456 行给出了 `Unmovable` 堆固定裸指针的规范写法 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)：

```rust
// library/core/src/pin.rs (Rust 1.91.1 规范范例精简)
struct Unmovable {
    data: [u8; 64],
    slice: NonNull<[u8]>,   // 16 B 胖指针，禁止用普通生命周期引用
    _pin: PhantomPinned,    // 0 B ZST，同时取消 Unpin 与 UnsafeUnpin
}

impl Unmovable {
    fn new() -> Pin<Box<Self>> {
        let res = Unmovable { data: [0; 64], slice: NonNull::from(&[]), _pin: PhantomPinned };
        let mut boxed = Box::new(res);               // 1. 先落位堆地址
        boxed.slice = NonNull::from(&boxed.data);    // 2. 落位后再写自引用指针
        Box::into_pin(boxed)                         // 3. 原位转为 Pin<Box<Self>>，无二次移动
    }
}
```

这里有两步极易写反的顺序：第一，必须先 `Box::new(res)` 让对象到达最终堆地址，之后才能取 `&boxed.data` 写入 `boxed.slice`，最后调用 `Box::into_pin(boxed)` 原位锁死（若先写指针再 `Box::new`，`Box::new` 按值搬移就会把指针留在旧栈帧上）；第二，在 `Box::into_pin` 之后若需提供复制赋值（`assign(self: Pin<&mut Self>, src: Pin<&mut Self>)`），须用 `offset_from` 算出相对字节偏移再重算目标 `slice` 地址，绝不可直接按位拷贝整个结构体。

更进一步，若非底层侵入式链表或 FFI 回调强制要求稳定绝对地址，业务结构体采用索引偏移（`Range<usize>` 或 `(u32, u32)`）或者把所有者与视图拆成外层持缓冲、内层持 `&[u8]`，往往在布局体积（72–80 B）、零堆分配、零 `unsafe` 与可组合性上全面胜出；试图借助第三方自引用宏（`ouroboros`、`owning_ref`、`rental` 等）在单一结构体里硬塞 `&'this T`，不仅常多付 1 层 `Box` 堆分配，更反复在 Rust 别名模型升级中暴露出深层不健全性（见第 5.1 与 5.2 节）。

![地址敏感值五阶段状态机：一旦固定须至析构才释放](assets/12-pin-project-self-referential/fig-06.svg)

### 3.2 `&mut T` 与 LLVM `noalias` 的十年暗礁（`rust#63818`）

哪怕开发者完美遵守了 `Pin` 的移动规则与 `Drop` 保证，自引用结构体在编译器后端仍面临一个隐蔽威胁：**可变引用 `&mut T` 的独占别名语义与 LLVM `noalias` 优化属性的冲突** [[27]](https://github.com/rust-lang/rust/issues/63818)。

在 Rust 内存模型中，传入函数的 `&mut T` 向 LLVM 承诺「在本次函数调用期间，除了通过这个 `&mut T` 及其派生指针之外，不存在任何其他指针读写这块内存」，编译器借此在 LLVM IR 参数上标注 `noalias` 以开启激进的重排与缓存优化（`mutable-noalias` 十年开关史见 [RS-01](./01-ownership-borrow-nll.md) 第 5.1 节）。然而自引用结构体的本质恰恰打破了这条独占假设：

- 当外部调用 `Future::poll(self: Pin<&mut Self>, cx)` 时，底层传入的是 `Pin<&mut Self>`——其内存表示与 `&mut Self` 等价；
- 与此同时，结构体内部（或外部侵入式链表节点中）已经存在指向该结构体内部字段的活跃指针；
- 若编译器对 `&mut Self` 发射 `noalias`，LLVM 便可合法假设「不会有外部/内部别名指针碰过这些字节」，从而错误地把对自引用字段的读写重排或消除，造成极难排查的 Release 专有误编译。

为了临时止血，`rustc` 与 Miri 多年来采用了一条启发式豁免规则：**仅当 `T: Unpin` 时才对 `&mut T` 发射 LLVM `noalias`**；凡是 `!Unpin` 类型（包括 `async fn` 状态机和含 `PhantomPinned` 的结构体），编译器一律抑制 `&mut T` 的 `noalias`。

然而这条启发式存在两处结构性破绽 [[10]](https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html)[[27]](https://github.com/rust-lang/rust/issues/63818)：
1. **`Unpin` 是安全 trait，从未被设计用来控制别名语义**：任何安全代码都能给包含 `!Unpin` 内部逻辑的包装器手写 `impl Unpin`（历史上标准库 `PollFn` 就曾因类似交互暴露风险），一旦某个中间壳意外实现了 `Unpin`，编译器就会悄无声息地重新开启 `noalias`。
2. **`Pin::deref` 引发的共享引用冲突**：即便放宽了 `&mut T`，由于 `Pin<Ptr>` 对所有 `Ptr: Deref` 都安全实现了 `Deref`，安全代码随时可以从 `Pin<&mut Future>` 取得不可变共享引用 `&Future`。在 Stacked Borrows / Tree Borrows 与 LLVM `readonly` 语义下，构造 `&T` 意味着整块内存不可被别名指针修改，这与挂起的异步状态机或侵入式节点内部可能存在的活跃可变自指针正面相撞 [[28]](https://github.com/rust-lang/rust/issues/125735)。

### 3.3 RFC 3467 `UnsafePinned<T>` 与 `UnsafeUnpin`（Rust 1.91.1 源码解剖）

为彻底终结 `rust#63818`，Ralf Jung 提出 RFC 3467，引入与 `UnsafeCell<T>` 地位对等的编译器原语 `UnsafePinned<T>`（追踪 Issue `#125735`） [[10]](https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html)[[28]](https://github.com/rust-lang/rust/issues/125735)。在 Rust 1.91.1 的源码树中，这套机制已经落地到 `library/core/src/pin/unsafe_pinned.rs` 与 `library/core/src/marker.rs`（Nightly `unsafe_pinned` 特性门下） [[3]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/marker.rs)[[4]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin/unsafe_pinned.rs)：

```rust
// library/core/src/pin/unsafe_pinned.rs (Rust 1.91.1 节选)
#[lang = "unsafe_pinned"]
#[repr(transparent)]
#[unstable(feature = "unsafe_pinned", issue = "125735")]
pub struct UnsafePinned<T: ?Sized> {
    value: UnsafeCell<T>,
}

unsafe impl<T: ?Sized + Sync> Sync for UnsafePinned<T> {}
impl<T: ?Sized> !Unpin for UnsafePinned<T> {}

// library/core/src/marker.rs (Rust 1.91.1 节选)
#[lang = "unsafe_unpin"]
pub(crate) unsafe auto trait UnsafeUnpin {}
impl<T: ?Sized> !UnsafeUnpin for UnsafePinned<T> {}
impl !UnsafeUnpin for PhantomPinned {} // 兼容既有 PhantomPinned 代码
```

对比源码可以看出 2024–2025 年间最关键的一次演进：RFC 3467 原稿仅打算让 `UnsafePinned<T>` 放宽 `&mut` 别名限制，但后续结合 Miri 检验与 `Pin::deref` 冲突讨论（PR `#140638`），Rust 1.91.1 中的 `UnsafePinned<T>` 直接在内部包裹了 `UnsafeCell<T>`，同时覆盖了 `&mut` 与 `&` 两条路径的别名豁免，并显式补回 `unsafe impl<T: ?Sized + Sync> Sync for UnsafePinned<T> {}` 以免连带剥夺 `Sync` [[4]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin/unsafe_pinned.rs)[[28]](https://github.com/rust-lang/rust/issues/125735)。同时，`rustc` 后端不再依赖安全 trait `Unpin` 决定 `noalias`，而是改为检测仅编译器内部可见的 `unsafe auto trait UnsafeUnpin`（并对既有 `PhantomPinned` 加上 `impl !UnsafeUnpin` 向后兼容） [[3]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/marker.rs)。

这一设计带来一项可量化的布局代价：正如 `unsafe_pinned.rs` 第 23 行注释明示的，`UnsafePinned<T>` 与 `UnsafeCell<T>` 一样**阻断 niche（空位）优化** [[4]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin/unsafe_pinned.rs)。按 `calc/12.py` 复算 64 位平台：

| 类型对比 | 基础布局 | 包装后布局 | 体积增量 | 原因 |
|---|---:|---:|---:|---|
| `&mut T` vs `Pin<&mut T>` | 8 B | 8 B | +0 B | `Pin` 为 `#[repr(transparent)]`，不阻断 niche |
| `Box<dyn Future>` vs `Pin<Box<dyn Future>>` | 16 B | 16 B | +0 B | 胖指针透明封装，零额外开销 |
| `PhantomPinned` | 0 B | 0 B | +0 B | 零大小单元结构体（对齐 1 B） |
| `Option<NonZeroU64>` vs `Option<UnsafePinned<NonZeroU64>>` | 8 B | 16 B | +8 B | 内部 `UnsafeCell` 禁止利用 0 值空位折叠判别式 |
| `Option<&u64>` vs `Option<UnsafePinned<&u64>>` | 8 B | 16 B | +8 B | 禁止利用空指针空位，判别式额外占用 8 B（含对齐填充） |

同时，包裹 `UnsafeCell<T>` 还使 `UnsafePinned<T>` 对 `T` 变为不变（invariant），因此它定位为底层库实现细节（如未来 `async fn` 状态机降级与侵入式队列节点），而非公开 API 字段类型。

---

## 第 4 章 · `UnixStream`、`AsyncRead` 与 `Stream`（`AsyncIterator`）中的 Pin 实战

理解了 `Pin` 与投影机制后，异步业务开发中两类最令人困惑的编译报错便能迎刃而解：为什么 `tokio::net::UnixStream` 从来不需要手写 `pin!`，而 `async_stream::stream!` 却几乎步步离不开 `pin!`？

### 4.1 `UnixStream` 等 I/O 资源的 `Pin` 语义：为何 `poll_read` 要 `Pin` 却可直接 `&mut` 读写

翻看 Tokio 的异步 I/O 抽象，核心 trait `tokio::io::AsyncRead` 的核心方法签名带有 `Pin<&mut Self>`：

```rust
pub trait AsyncRead {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>>;
}
```

之所以要求 `Pin<&mut Self>`，并非因为底层的 Unix 域套接字或 TCP 套接字自身包含自引用指针，而是因为 **`AsyncRead` 是一套面向组合器与异步状态机的统一抽象**——一个实现 `AsyncRead` 的对象既可能是最底层的 `tokio::net::UnixStream`，也可能是包裹了内部 `Future` 的异步缓冲、压缩或 TLS 适配器（例如在 `poll_read` 内部轮询某个 `!Unpin` 的异步握手机或自定义流）。如果在 trait 签名里不要求 `Pin<&mut Self>`，所有含 `!Unpin` 成员的 I/O 适配器都将无法实现 `AsyncRead`。

而具体到 `tokio::net::UnixStream`，查看其官方类型文档可知它直接实现了 `AsyncRead`、`AsyncWrite` 与自动特征 `Unpin` [[19]](https://docs.rs/tokio/latest/tokio/net/struct.UnixStream.html)：其内部持有的不过是封装了操作系统文件描述符（`I32NotAllOnes`）的 `mio` 套接字以及指向 reactor 注册表的 `Arc<ScheduledIo>` 与 `Arc<Handle>`——即便把 `UnixStream` 结构体在栈上移动 100 次，内核里的 socket 对象与堆上的 `ScheduledIo` 地址毫发无损，完全不存在地址敏感性。

正因为 `UnixStream: Unpin`，扩展 trait `AsyncReadExt` 中的便捷方法（`read`、`read_exact`、`read_buf`）都附带 `where Self: Unpin` 约束，在内部安全调用零成本的 `Pin::new(&mut self)` 再转发给 `poll_read` [[19]](https://docs.rs/tokio/latest/tokio/net/struct.UnixStream.html)。调用方因此完全感知不到 `Pin` 的存在；只有当业务封装了一个持有 `impl Future` 字段的自定义 `AsyncRead` 适配器，或使用擦除具体类型的 `Pin<Box<dyn AsyncRead>>` 时，`Unpin` 才会失效，此时便须通过 `pin-project-lite` 或 `core::pin::pin!` 显式固定。

### 4.2 `Stream`（`AsyncIterator`）与 `Iterator` 的对偶：`poll_next` 与 RFC 2996 争议

同步世界里的 `Iterator` 只需 `fn next(&mut self) -> Option<Self::Item>`，每次调用同步推进直到吐出下一项或结束；一旦迈入异步世界，产出下一项的过程可能因为网络/磁盘未就绪而挂起，于是 `futures_core::stream::Stream` 在返回值外多套了一层 `Poll`，并将接收者升级为 `Pin<&mut Self>` [[20]](https://docs.rs/futures-core/latest/futures_core/stream/trait.Stream.html)：

```rust
// library/core/src/async_iter/async_iter.rs (Rust 1.91.1, Nightly #79024)
// 与 futures_core::stream::Stream 签名完全同构
#[unstable(feature = "async_iterator", issue = "79024")]
#[doc(alias = "Stream")]
pub trait AsyncIterator {
    type Item;
    fn poll_next(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>>;
    fn size_hint(&self) -> (usize, Option<usize>) { (0, None) }
}
```

三种返回值构成完整对偶：`Poll::Pending` 表示本轮尚无新元素且已向 `cx.waker()` 注册唤醒；`Poll::Ready(Some(item))` 吐出当前元素并保留流状态待下次轮询；`Poll::Ready(None)` 宣告流终结 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/async_iter/async_iter.rs)。值得留意 Rust 1.91.1 源码第 99–113 行对 `Pin<P>` 的 blanket impl：正是依赖 Rust 1.84 稳定的 `Pin::as_deref_mut`，`Pin<Box<S>>` 才得以干净地把 `Pin<&mut Pin<Box<S>>>` 转发成 `Pin<&mut S>` [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/async_iter/async_iter.rs)[[14]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)。

为何 RFC 2996（2020 年提交，把 `Stream` 更名为 `AsyncIterator` 收入 `core`）历经多年在 Rust 1.91.1 中仍停留在 Nightly `#79024` [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/async_iter/async_iter.rs)[[11]](https://rust-lang.github.io/rfcs/2996-async-iterator.html)？核心分歧集中在「底层 `poll_next(self: Pin<&mut Self>)`」与「高层 `async fn next(&mut self) -> Option<Self::Item>`」之争 [[22]](https://without.boats/blog/three-problems-of-pinning/)：

- **`poll_next` 单状态机优势**：整条流本身就是一个在首次轮询前固定好的单状态机，支持 `dyn AsyncIterator` 动态分派，具备天然取消安全（丢弃单次 `next().await` 的等待 `Future` 不会摧毁流内部正在等待的半截状态），且可在跨 `yield` 点保留自引用。
- **盒装 `async fn next` 的双状态机成本**：若改走 `async fn next(&mut self)`，流的本体保持未固定，每次调用 `.next()` 都要构造一个全新的临时 `Future`。在静态单态化下虽能内联，但一旦进入 `dyn` 动态分派接口，每次取项都将被迫堆分配一个 `Box<dyn Future>`。按 `calc/12.py` 复算一条产出 1,000 项的流（基础状态 80 B、单次临时 `Future` 48 B）：`poll_next` 在 1,000 项上产生 0 次逐项堆分配，而动态分派的盒装 `async fn next` 会触发 1,000 次堆分配，累计制造 48,000 B（46.9 KiB）瞬态分配流量。
- **摩擦代价**：`poll_next` 让 `StreamExt::next(&mut self)` 同样带有 `where Self: Unpin` 约束——这也是 withoutboats 总结的「Pin 泄漏至高层代码的三大问题」之一（另两项为循环内 `select!` 复用 `Future` 与 `Box<T: Future>` 无法直接 `.await`） [[22]](https://without.boats/blog/three-problems-of-pinning/)。在未来原生 `async gen` 与 `for await` 稳定之前，遍历任意 `!Unpin` 流前均需先执行一步 `let mut s = std::pin::pin!(stream);`。

### 4.3 `async-stream`（`stream!` / `try_stream!`）的稳定版实现机制

在 `async gen` 块尚未稳定的 Rust 1.91.1 环境下，手写复杂 `Stream::poll_next` 状态机与 `pin-project-lite` 样板依然繁琐。Tokio 维护的 `async-stream` crate 提供了 `stream!` 与 `try_stream!` 两个过程宏，允许在 stable Rust 上用 `async`/`await`、`yield` 乃至 `try_stream!` 中的 `?` 运算符编写异步流（后者自动把产出项包装为 `Result<T, E>`） [[18]](https://github.com/tokio-rs/async-stream)。

![Stream::poll_next 与 UnixStream 的 Pin 契约分流](assets/12-pin-project-self-referential/fig-07.svg)

其底层并未依赖任何编译器 Nightly 协程特性，而是用了一套巧妙的「栈槽 + 线程局部指针」协议 [[18]](https://github.com/tokio-rs/async-stream)：
1. 宏把用户的 `stream! { ... yield expr; ... }` 块改写为一个普通 `async` 块（生成标准 `!Unpin` 匿名 `Future`），并将每处 `yield expr` 替换为 `yielder.send(expr).await`；
2. 每次外层调用 `Stream::poll_next(self: Pin<&mut Self>, cx)` 时，`async-stream` 在当前线程调用栈上放置一个临时的 `Option<T>` 槽位，把指向该槽位的裸指针写入线程局部变量（TLS），再对内部 `async` 状态机发起一次 `poll`；
3. 当 `async` 块执行到 `yielder.send(val).await` 时，它从 TLS 读出栈槽指针、写入 `Some(val)` 后立刻返回 `Poll::Pending` 交出控制权；
4. 外层 `poll_next` 随后清理 TLS 指针并检查栈槽：若槽内有值，返回 `Poll::Ready(Some(val))`；若槽空且内部 `Future` 返回 `Pending`，则透传 `Poll::Pending`；若内部 `Future` 完成则返回 `Poll::Ready(None)`。

这一机制把每项产出的堆分配次数压成 0 次，同时完整继承了 `async` 块跨 `.await` 自引用的能力——因此 `stream!` / `try_stream!` 返回的匿名类型必然是 `!Unpin`。这也是调用方直接写 `while let Some(v) = s.next().await` 会编译失败、必须先 `let mut s = std::pin::pin!(s);`（或跨函数返回时 `Box::pin(s)`）的根源。注意 `async-stream` 虽无需逐项分配，但内部 `async` 块仍会因过程宏包装产生一次状态机嵌套，超高频微秒级流（如每项仅做一次数组索引或通道读取）仍宜用 `pin-project-lite` 手写精简 `poll_next`。

---

## 第 5 章 · 典型故障与公开事故：从自引用别名击穿到投影宏边界漏洞

`Pin` 虽把内存地址契约编进了安全接口，但一旦进入自引用宏的生命周期擦除、别名模型边界或投影宏的组合选项，只要有一处不变量漏检，安全 Rust 就会瞬间退化为 UAF 或未定义行为。

### 5.1 【公开事故】`ouroboros` 自引用 `'static` 替换违背 Miri 别名与填充字节 UB（2023-06，`RUSTSEC-2023-0042`）

- **时间与症状**：2023 年 6 月 11 日上报、6 月 12 日正式发布 `RUSTSEC-2023-0042`（`GHSA-87mf-9wg6-ppf8`，对应 `joshua-maros/ouroboros#88`） [[24]](https://rustsec.org/advisories/RUSTSEC-2023-0042.html)。安全使用 `ouroboros <= 0.15.0` 构造的自引用结构体在升级 Miri 后成批报出未定义行为错误，且波及大量依赖该宏在单结构内同存所有者与引用视图的下游库。
- **根因**：`ouroboros 0.15.0` 内部把所有指向自身所有者的 `'this` 生命周期擦除替换为 `'static` 并存入结构体；然而 Miri 新增的严格别名校验明确规定：凡随结构体传入函数的引用，必须在整个函数执行期保持有效。当自引用结构体进入析构路径销毁所有者时，内部引用在函数尚未返回前就已失效，直接违反了 Rust 引用有效性契约。更波折的是作者的第一版修复尝试——把结构体先转为原始字节数组 `[u8; N]` 存起来，仅在方法体内临时还原引用，却立刻撞上结构体对齐填充字节（padding）的未初始化陷阱：以 `calc/12.py` 复算的 `#[repr(C)] struct { tag: u8, val: u64 }` 为例，16 B 内存中 offset `1..8` 存在 7 B 未初始化填充，强行视作已初始化的 `[u8; 16]` 便会立刻触发未初始化字节 UB（即便程序从未读取这些字节），且原方案还无法处理带泛型或常量参数的结构体尺寸计算 [[24]](https://rustsec.org/advisories/RUSTSEC-2023-0042.html)。
- **处置**：维护者在 `ouroboros >= 0.16.0` 中将底层字节存储改写为包裹 `MaybeUninit` 的未初始化字节数组以合法容纳填充字节，并重构借用重建路径修复 Miri 报错 [[24]](https://rustsec.org/advisories/RUSTSEC-2023-0042.html)。
- **遗留与教训**：在 Rust 现有别名模型下，任何「把自引用伪装成 `'static` 普通引用」的宏都站在编译器与 Miri 规则演进的刀锋上；依赖树中若必须保留 `ouroboros`，需锁定 `>= 0.16.0` 并常态化过 Miri，业务侧优先改用索引偏移或所有者/借用分离（另一起因 trait object 协变检查疏漏引发的自引用漏洞 `self_cell` `RUSTSEC-2023-0070` 详见 [RS-02](./02-lifetimes-variance.md) 第 5.2 节）。

### 5.2 【公开事故】`owning_ref` 多重 UAF 与 LLVM `noalias` 违背（2022-01～08，`RUSTSEC-2022-0040`）

- **时间与症状**：2022 年 1 月 26 日上报、2022 年 8 月 2 日发布 `RUSTSEC-2022-0040`（`GHSA-9qxh-258v-666c`，memory-corruption 类漏洞，汇总 `Kimundi/owning-ref-rs#49/#61/#71/#77` 与 `noamtashma/owning-ref-unsoundness` 复现集） [[25]](https://rustsec.org/advisories/RUSTSEC-2022-0040.html)。纯安全 Rust 调用 `owning_ref` 公开方法即可稳定复现释放后使用（UAF）内存破坏。
- **根因**：`owning_ref` 试图通过 `OwningRef<O, T>` 在同一个结构体里同时持有堆所有者 `O`（如 `Box<T>` 或 `Vec<T>`）和指向其内部数据的裸指针视图，暴露出四处致命缺口：`OwningRef::map_with_owner`、`OwningRef::map`、`OwningRefMut::as_owner` 与 `OwningRefMut::as_owner_mut` 允许安全代码在仍握有派生引用期间重新获取所有者可变访问或经错误泛型特征（如恶意 `StableAddress` / `Deref` 变换）使底层缓冲区重分配/释放，造成 UAF；同时，当 `OwningRef` 被按值传入函数或取出所有者时，其内部 `Box<T>` 的独占 `noalias` 属性与同时存活的派生指针直接冲突，在新版发射 LLVM `noalias` 的 `rustc` 上存在静默误编译风险 [[25]](https://rustsec.org/advisories/RUSTSEC-2022-0040.html)。
- **处置**：原作者长期未响应，该 crate 至今无任何修复版本（`no patched versions`）。RustSec 通告建议全面移除 `owning_ref`，改迁 `safer_owning_ref`、索引偏移或拆分生命周期。
- **遗留与教训**：依赖「把 `Box` 与指向 `Box` 内部的引用打包进同一结构体」而不经过 `Pin` / `UnsafePinned` 隔离的设计，会直接与 Rust 对 `Box<T>` 发射 `noalias` 的底层假设迎头相撞；CI 门禁需无条件拦截 `owning_ref`。

### 5.3 【公开事故】`pin-project-lite#100` 选项组合越界（2026-12）与 `pin-utils` 归档（2026-10～11）

- **时间与症状**：2026 年 12 月 1 日，`taiki-e/pin-project-lite` 公开登记 issue `#100`（原由 `@skerkour` 报告）：声明式宏意外同时接受 `#[project_replace = ...]` 与 `impl PinnedDrop` 两项选项并编译通过，违背了 `pin-project` 文档明确声明的互斥安全边界 [[17]](https://github.com/taiki-e/pin-project-lite/issues/100)。同期 2026 年 10 月 1 日，早期投影与固定工具库 `pin-utils` 在 `0.1.1` 后正式归档，RustSec 于 11 月 5 日发布 `RUSTSEC-2026-0441` [[26]](https://rustsec.org/advisories/RUSTSEC-2026-0441.html)。
- **根因**：`project_replace(self: Pin<&mut Self>, replacement: Self) -> ProjReplace` 的语义是用新值覆盖原内存、将原有非 `#[pin]` 字段按值移出返回、仅原位析构原 `#[pin]` 字段；而自定义 `PinnedDrop::drop(this: Pin<&mut Self>)` 假定整个 `Self` 全部字段在析构时均完整可读且按正常顺序销毁。当 `pin-project-lite` 的 `__pin_project_constant` 宏分支漏掉对 `proj_replace_ident` 列表为空的约束时，同时启用二者会令非固定字段已被移出后仍可能进入不匹配的析构逻辑，破坏固定投影的健全性假设 [[17]](https://github.com/taiki-e/pin-project-lite/issues/100)。
- **处置**：作者在 2026 年 12 月 1 日合并 commit `28b0bbd`，在 `__pin_project_constant` 匹配 `PinnedDrop` 的分支中硬编码空槽 `[]` 强制拒编 `#[project_replace]` 并补齐 `tests/ui/pinned_drop/project_replace.rs` 编译失败回归测试；2026 年 12 月 2 日发布 `pin-project-lite 0.2.19` 并将受影响的旧版本（含 `0.2.18`、`0.2.17`、`0.2.16` 等）从 crates.io 批量撤回（yanked） [[17]](https://github.com/taiki-e/pin-project-lite/issues/100)。
- **遗留与教训**：即便是下载量数亿次的顶级零依赖声明式宏，在选项组合交叉点也可能遗漏编译期校验；锁死 `pin-project-lite >= 0.2.19`、淘汰 `pin-utils` 迁往 `core::pin::pin!` 与常规 `cargo update` + `cargo audit` 巡检缺一不可。

![ouroboros 填充未初始化与 project_replace 越界剖面](assets/12-pin-project-self-referential/fig-08.svg)

### 5.4 【示意】手写自引用滑动窗口解析器漏加 `PhantomPinned` 致 `mem::swap` 悬垂推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/12.py` 复算得出）。

某协议解码模块为省一次边界检查，手写了自引用结构体 `UnpinnedParser { data: [u8; 64], slice: NonNull<[u8]> }`（64 位布局总计 80 B、对齐 8 B），打算仅通过 `Pin<&mut UnpinnedParser>` 对外暴露接口，却遗漏了 `_pin: PhantomPinned` 字段。由于 `[u8; 64]` 与 `NonNull<[u8]>` 均满足 `Unpin`，编译器悄无声息地为 `UnpinnedParser` 自动实现了 `Unpin`：

1. 连接池在相邻栈槽或固定数组槽位上分配了两个实例：Slot A 位于 `0x7ffee0001000`，Slot B 位于 `0x7ffee0001080`（跨距 128 B）；
2. Slot A 解析首帧头后，把 `slice` 指向自身 `data[8..24]`（偏移 `+8..+24`，长度 16 B），即绝对地址 `0x7ffee0001008`；
3. 上层轮转复用代码拿到了 `pin_a: Pin<&mut UnpinnedParser>` 与 `pin_b: Pin<&mut UnpinnedParser>`，因类型满足 `Unpin`，安全 Rust 允许直接调用 `std::mem::swap(&mut *pin_a, &mut *pin_b)`；
4. 交换将原 A 的 80 B 整块搬至 `0x7ffee0001080`，其真实有效载荷 `data[8..24]` 随之迁往 `0x7ffee0001088`，但 `slice` 仍保留旧值 `0x7ffee0001008`——指针产生 128 B 漂移，直接指向现存 B 的载荷区间，造成跨会话明文串读；一旦 Slot A 对应栈帧回收，解引用 `pin_b.slice` 便立即触发 UAF。

补救极其简单且零成本：若只需 64 B 窗口，改为 `IndexedWindow<u32>`（72 B，0 `unsafe`，`Unpin`）彻底消灭绝对指针；若底层确需稳定地址，则必须加入 0 B 的 `_pin: PhantomPinned` 并通过 `miri` 验证交换语句被编译器直接拒绝。

![自引用与 Pin 投影选型三问：能用索引就别碰裸指针](assets/12-pin-project-self-referential/fig-09.svg)

---

## 第 6 章 · Runbook：Pin、Projection 与自引用结构排障与 CI 门禁清单

- [ ] **拦截依赖树中的不健全自引用与旧版投影 crate**：升级或发版检查 `Cargo.lock`，凡出现 `owning_ref`（任意版本）、`ouroboros < 0.16.0`、`self_cell < 1.0.2`、`pin-project-lite < 0.2.19` 或已归档 `pin-utils`（阈值 = 0），一律阻断合入并升级/替换。命令：`cargo audit --deny warnings && cargo tree -i owning_ref -i ouroboros -i pin-project-lite -i pin-utils`。事故：`RUSTSEC-2023-0042` [[24]](https://rustsec.org/advisories/RUSTSEC-2023-0042.html)、`RUSTSEC-2022-0040` [[25]](https://rustsec.org/advisories/RUSTSEC-2022-0040.html)、`pin-project-lite#100` [[17]](https://github.com/taiki-e/pin-project-lite/issues/100)、`RUSTSEC-2026-0441` [[26]](https://rustsec.org/advisories/RUSTSEC-2026-0441.html)。
- [ ] **审计全部手写 `Pin::new_unchecked`、`get_unchecked_mut` 与 `map_unchecked_mut` 调用点**：业务代码（非底层运行时原语）中手写 `Pin` 不安全投影计数阈值 = 0，统一改用 `core::pin::pin!`（Rust 1.68+）与 `pin-project-lite` / `pin-project`；保留项须逐条附齐四条结构化公理的 `// SAFETY:` 证明。命令：`rg -n "(new_unchecked|get_unchecked_mut|map_unchecked|into_inner_unchecked)\(" src/`。机制：第 1.3 / 2.2 节 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。
- [ ] **核查自引用结构体是否遗漏 `PhantomPinned` 与写反初始化顺序**：扫描含 `NonNull`/`*const`/`*mut` 且结合 `Pin` 的结构体，缺失 `PhantomPinned` 字段或存在手写无条件 `impl Unpin` 的数量阈值 = 0，并确认自指针在 `Box::new` 落位后、`Box::into_pin` 前写入。命令：`rg -n "impl.*Unpin\s+for|PhantomPinned" src/`。事故：第 5.4 节悬垂交换推演 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。
- [ ] **禁止对 `ManuallyDrop<T>` 或 `#[repr(packed)]` 类型构造结构化 `Pin` 投影**：代码扫描若发现同一类型同时出现 `repr(packed)` 与 `Pin` 投影，或对 `ManuallyDrop` 内部调用 `map_unchecked_mut`（阈值 = 0），立刻拒审并拆分存储。命令：`rg -n "repr\(packed|ManuallyDrop" src/`。机制：第 1.2 / 1.3 节 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)[[7]](https://doc.rust-lang.org/nomicon/other-reprs.html)。
- [ ] **严查闭包按值捕获变量后的 `Pin::new_unchecked(&mut var)` 逃逸**：按 `library/core/src/pin.rs` 第 1291–1341 行警示，闭包自身可被按值移动，严防在 `move ||` 内对捕获变量局部 `Pin::new_unchecked`（阈值 = 0），改为在外层先 `let mut x = std::pin::pin!(x);` 再捕获 `Pin<&mut _>`。命令：`rg -n "move\s*\|.*Pin::new_unchecked" src/`。机制：第 1.2 节 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。
- [ ] **检查 `pin-project-lite` 与 `pin-project` 选型冗余**：当依赖树中尚未引入 `syn`/`proc-macro2` 时优先使用 `pin-project-lite >= 0.2.19` 缩短全量编译时间；若已存在过程宏链且需元组结构体或自定义 `UnsafeUnpin` 则切 `pin-project`，避免同仓混用两套宏（混用数建议 ≤ 1）。命令：`cargo tree -p pin-project -p pin-project-lite -p syn`。机制：第 2.3 节 [[15]](https://github.com/taiki-e/pin-project-lite)[[16]](https://github.com/taiki-e/pin-project)。
- [ ] **排查循环内 `select!` 与 `!Unpin` 流触发的 `cannot be unpinned` 编译报错**：对 `async_stream::stream!`、`try_stream!` 或匿名 `async` 块，在循环外用 `let mut s = std::pin::pin!(s);`（局部驱动，0 堆分配）或 `Box::pin(s)`（跨函数/任务传递），避免每次迭代重新创建 `Future` 丢失进度。命令：`cargo check --all-targets` 并检索 `rg -n "pin_mut!|tokio::pin!|std::pin::pin!" src/`。机制：第 4.2 / 4.3 节 [[13]](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)[[22]](https://without.boats/blog/three-problems-of-pinning/)。
- [ ] **识别异步组合器链路中的冗余逐层 `Box::pin` 分配热点**：对热路径 `Future`/`Stream` 组合器做分配剖析，若单请求因逐层 `Box::pin` 触发 > 2 次组合器堆分配或分配速率超 100,000 allocs/s，改用 `pin-project-lite` 内联组合并将堆固定收敛至任务最外层单次 `Box::pin` 或局部 `pin!`。命令：`rg -n "Box::pin\(" src/` 配合 `heaptrack` / `dhat` 采样，容量复算跑 `python3 calc/12.py`。机制：第 1.3 节 [[1]](https://doc.rust-lang.org/std/pin/index.html)。
- [ ] **用 Miri + Stacked/Tree Borrows 常态化校验自引用与自定义 `Pin` 代码**：所有含自引用指针、`Pin::new_unchecked` 或依赖 `ouroboros` 的模块在夜间 CI 跑完 Miri，报出任意 Stacked Borrows / Tree Borrows 别名违例或未初始化填充字节读取（阈值 = 0）即阻断发布。命令：`MIRIFLAGS="-Zmiri-tree-borrows" cargo +nightly miri test && cargo +nightly miri test`。事故：`RUSTSEC-2023-0042` [[24]](https://rustsec.org/advisories/RUSTSEC-2023-0042.html)。
- [ ] **使用 `cargo expand` 复核投影宏展开后的 `Unpin` 与 `Drop` 边界**：修改含 `#[pin]`、`PinnedDrop` 或 `#[project(!Unpin)]` 的结构体后，展开检查生成的 `__AssertNotReprPacked`、`MustNotImplDrop` 与条件 `Unpin` 实现，确认无多余字段漏标 `#[pin]`（漏标数 = 0）。命令：`cargo expand --lib <module_path>`。机制：第 2.2 节 [[15]](https://github.com/taiki-e/pin-project-lite)。
- [ ] **观测热路径自引用与异步状态机体积膨胀**：启用 `-Zprint-type-sizes` 排查 `Future`/`Stream` 与包含 `UnsafePinned` 的结构体体积；若单个高频 `Future` 状态机 > 2 KiB 或 `Option<UnsafePinned<T>>` 因 niche 阻断引发数组体积翻倍，按需拆分冷分支或对大字段单独 `Box::pin`。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release 2>&1 | rg "print-type-size" | head -n 40`。机制：第 3.3 节 [[4]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin/unsafe_pinned.rs)。
- [ ] **核查 `UnixStream` 等 `AsyncRead` 封装层的 `Unpin` 传递性**：为 `tokio::net::UnixStream` / `TcpStream` 编写泛型包装器时，若包装器仅含 `Unpin` 辅助字段则让内部流自然传递 `Unpin`，保留调用方 `&mut` 直调 `.read().await` 的零摩擦体验；如包装了 `!Unpin` 内部状态机则显式用 `pin-project-lite` 暴露投影并在文档注明需 `pin!`。命令：`cargo doc --no-deps` 核对自动特征列表中的 `impl Unpin`。机制：第 4.1 节 [[19]](https://docs.rs/tokio/latest/tokio/net/struct.UnixStream.html)。

---

## 延伸阅读

本书相邻篇目：

- [RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md)：`&mut T` 独占语义与 LLVM `mutable-noalias` 十年开关演进。
- [RS-02｜所有权与借用｜生命周期、亚型与 variance 的编译期推理](./02-lifetimes-variance.md)：协变/不变推理及 `self_cell`（`RUSTSEC-2023-0070`）自引用方差漏洞。
- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：`ManuallyDrop`、`drop_in_place` 与 panic 展开期析构顺序。
- [RS-07｜类型与容器｜trait、coherence 与孤儿规则](./07-trait-coherence-orphan.md)：`#[fundamental]` 与 `Pin` 健全性补丁（`rust#66544`）。
- [RS-10｜语言机制｜async/await、Future 与 Pin](./10-async-pin-await.md) 与 [RS-11｜语言机制｜executor、Waker 与 reactor 的内部](./11-executor-waker-reactor.md)：`async fn` 状态机展开、`Waker` 注册与 reactor 唤醒。
- [RS-19｜内存与不安全｜裸指针、内存布局、MaybeUninit 与 Union](./19-unsafe-pointer-layout.md)：`MaybeUninit`、未初始化填充字节规则与 `#[repr(packed)]` 布局细节。

兄弟书相关篇目：

- [Go 源码长卷 · GS-03 逃逸分析与栈堆分配](https://zyaochen.github.io/go-source-scroll/03-escape-analysis/) 与 [GS-19 栈管理与连续栈扩容](https://zyaochen.github.io/go-source-scroll/19-stack-management/)：对照 Go 运行时通过栈复制指针重写解决栈移动问题，与 Rust 编译期 `Pin` 契约形成鲜明分岔。
- [SRE-Runtime · 07 锁争用与伪共享](https://zyaochen.github.io/sre-runtime/07-lock-contention-false-sharing/) 与 [08 进程内背压与内存队列](https://zyaochen.github.io/sre-runtime/08-inprocess-backpressure-memory-queues/)：异步流背压与高并发内存分配治理。
- [SRE-System · 01 CPU 缓存硬件](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/)：对齐填充与连续内存局部性对缓存命中的硬件影响。

---

## 参考文献

[1] The Rust Project Developers. Rust Standard Library Documentation: `std::pin` module (2025) [https://doc.rust-lang.org/std/pin/index.html](https://doc.rust-lang.org/std/pin/index.html)

[2] The Rust Project Developers. Rust 1.91.1 Source: `library/core/src/pin.rs` (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)

[3] The Rust Project Developers. Rust 1.91.1 Source: `library/core/src/marker.rs` (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/marker.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/marker.rs)

[4] The Rust Project Developers. Rust 1.91.1 Source: `library/core/src/pin/unsafe_pinned.rs` (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin/unsafe_pinned.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin/unsafe_pinned.rs)

[5] The Rust Project Developers. Rust 1.91.1 Source: `library/core/src/async_iter/async_iter.rs` (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/async_iter/async_iter.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/async_iter/async_iter.rs)

[6] The Rust Async Working Group. Asynchronous Programming in Rust: Pinning (2025) [https://rust-lang.github.io/async-book/part-reference/pinning.html](https://rust-lang.github.io/async-book/part-reference/pinning.html)

[7] The Rust Project Developers. The Rustonomicon: Other reprs (`repr(packed)`) (2025) [https://doc.rust-lang.org/nomicon/other-reprs.html](https://doc.rust-lang.org/nomicon/other-reprs.html)

[8] sunface. 《Rust 语言圣经》（rust-course）Pin/Unpin 与异步流 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[9] withoutboats. Rust RFC 2349: Pin API (2018) [https://rust-lang.github.io/rfcs/2349-pin.html](https://rust-lang.github.io/rfcs/2349-pin.html)

[10] Ralf Jung. Rust RFC 3467: `UnsafePinned` (2022) [https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html](https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html)

[11] Yoshua Wuyts & withoutboats. Rust RFC 2996: `AsyncIterator` (2020) [https://rust-lang.github.io/rfcs/2996-async-iterator.html](https://rust-lang.github.io/rfcs/2996-async-iterator.html)

[12] The Rust Release Team. Announcing Rust 1.33.0: Pinning (2019) [https://blog.rust-lang.org/2019/02/28/Rust-1.33.0/](https://blog.rust-lang.org/2019/02/28/Rust-1.33.0/)

[13] The Rust Release Team. Announcing Rust 1.68.0: Local `Pin` construction (`pin!`) (2023) [https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)

[14] The Rust Release Team. Announcing Rust 1.84.0: `Pin::as_deref_mut` and `const` Pin APIs (2025) [https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)

[15] Taiki Endo (taiki-e). `pin-project-lite`: A lightweight version of `pin-project` written with declarative macros (2026) [https://github.com/taiki-e/pin-project-lite](https://github.com/taiki-e/pin-project-lite)

[16] Taiki Endo (taiki-e). `pin-project`: A crate for safe and ergonomic pin-projection (2026) [https://github.com/taiki-e/pin-project](https://github.com/taiki-e/pin-project)

[17] Taiki Endo (taiki-e). `pin-project-lite` Issue #100: Unsoundness: `project_replace` and `PinnedDrop` are accepted at the same time (2026) [https://github.com/taiki-e/pin-project-lite/issues/100](https://github.com/taiki-e/pin-project-lite/issues/100)

[18] Tokio Contributors. `async-stream`: Asynchronous streams for Rust using `async` & `await` notation (2025) [https://github.com/tokio-rs/async-stream](https://github.com/tokio-rs/async-stream)

[19] Tokio Contributors. `tokio::net::UnixStream` API Documentation (`AsyncRead`, `AsyncWrite`, `Unpin`) (2026) [https://docs.rs/tokio/latest/tokio/net/struct.UnixStream.html](https://docs.rs/tokio/latest/tokio/net/struct.UnixStream.html)

[20] futures-rs Contributors. `futures_core::stream::Stream` Trait Documentation (2026) [https://docs.rs/futures-core/latest/futures_core/stream/trait.Stream.html](https://docs.rs/futures-core/latest/futures_core/stream/trait.Stream.html)

[21] withoutboats. Pin (2024) [https://without.boats/blog/pin/](https://without.boats/blog/pin/)

[22] withoutboats. Three problems of pinning (2023) [https://without.boats/blog/three-problems-of-pinning/](https://without.boats/blog/three-problems-of-pinning/)

[23] withoutboats. Pinned places (2024) [https://without.boats/blog/pinned-places/](https://without.boats/blog/pinned-places/)

[24] RustSec Advisory Database. RUSTSEC-2023-0042: `ouroboros` is Unsound (`GHSA-87mf-9wg6-ppf8`) (2023) [https://rustsec.org/advisories/RUSTSEC-2023-0042.html](https://rustsec.org/advisories/RUSTSEC-2023-0042.html)

[25] RustSec Advisory Database. RUSTSEC-2022-0040: Multiple soundness issues in `owning_ref` (`GHSA-9qxh-258v-666c`) (2022) [https://rustsec.org/advisories/RUSTSEC-2022-0040.html](https://rustsec.org/advisories/RUSTSEC-2022-0040.html)

[26] RustSec Advisory Database. RUSTSEC-2026-0441: `pin-utils` is unmaintained (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0441.html](https://rustsec.org/advisories/RUSTSEC-2026-0441.html)

[27] rust-lang/rust. Issue #63818: Resolve unsound interaction between `noalias` and self-referential data (incl. generators, `async fn`) (2019) [https://github.com/rust-lang/rust/issues/63818](https://github.com/rust-lang/rust/issues/63818)

[28] rust-lang/rust. Issue #125735: Tracking Issue for RFC 3467: `UnsafePinned` (2024) [https://github.com/rust-lang/rust/issues/125735](https://github.com/rust-lang/rust/issues/125735)

---

上一篇：[RS-11｜语言机制｜executor、Waker 与 reactor 的内部](./11-executor-waker-reactor.md) · [目录](./README.md) · 下一篇：[RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md)
