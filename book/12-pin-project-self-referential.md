# RS-12｜语言机制｜Pin/Projection 与自引用结构

> **一句话**：`Pin<Ptr>` 在运行期只是 `#[repr(transparent)]` 的零开销外壳，编译期借收回 `&mut T` 出口把「地址敏感值自固定起至析构完成永不移动」编进类型契约；但仅有 `Pin` 无法安全拆分复合字段借用，工程落地仍靠结构化投影宏（`pin-project-lite` / `pin-project`）、`PhantomPinned` 阻断与面向 LLVM `noalias` 的 `UnsafePinned` 演进共同兜底。
>
> 🎯 **这篇文档解决什么问题**：
> - 给自定义 `Future` 或 `Stream` 组合器写 `poll(self: Pin<&mut Self>, ...)` 时，手握 `Pin<&mut Self>` 却无法同时借出子 `Future` 的 `Pin<&mut F>` 与计数器的 `&mut usize`，被迫手写高危 `unsafe` 投影；
> - 手写包含缓冲区与内部切片指针的自引用结构体，单测全绿，遇到 `mem::swap`、按值返回或 Release 内联优化便触发悬垂指针读与跨会话脏数据；
> - `tokio::net::UnixStream` 的 `AsyncRead::poll_read` 要求 `Pin<&mut Self>`，调用方却能对 `&mut stream` 直接 `.read().await`，换到 `async_stream::stream!` 则报错 `cannot be unpinned`；
> - 依赖三方自引用或投影 crate（`owning_ref`、`ouroboros`、`pin-project-lite`、`pin-utils`）时，在 Miri 升级、LLVM `noalias` 或组合 `project_replace` 与 `PinnedDrop` 处踩中隐蔽健全性漏洞。
>
> 使用方式：第 1 章剖析 `Pin<Ptr>` 源码、`Drop` 保证与结构化固定四条公理；第 2 章拆解 `pin-project-lite` 的四大编译期护栏与生态对照；第 3 章对比自引用路线、`rust#63818` 与 `UnsafePinned`；第 4 章贯通 `UnixStream`、`Stream`（`AsyncIterator`）与 `async-stream`；第 5 章复盘 `ouroboros`、`owning_ref`、`pin-project-lite#100` 公开事故及悬垂交换推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **`Pin<Ptr>` 是零运行时开销的库级契约，核心在于收回 `&mut T` 与守住 `Drop` 保证**：Rust 1.91.1 `library/core/src/pin.rs` 中 `Pin<Ptr>` 带 `#[repr(transparent)]`，与 `Ptr` 同为 8 B（瘦指针）或 16 B（胖指针） [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)[[6]](https://rust-lang.github.io/async-book/part-reference/pinning.html)。Rust 1.33 按 RFC 2349 稳定 `Pin`/`Unpin`/`PhantomPinned` [[9]](https://rust-lang.github.io/rfcs/2349-pin.html)[[12]](https://blog.rust-lang.org/2019/02/28/Rust-1.33.0/)，Rust 1.68 稳定局部 `core::pin::pin!` [[13]](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)，Rust 1.84 稳定 `Pin::as_deref_mut` 与 8 项 `const` 方法 [[14]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)；一旦固定 `!Unpin` 值，其内存直至 `Drop::drop` 结束不可复写或回收 [[1]](https://doc.rust-lang.org/std/pin/index.html)。
- **仅有 `Pin` 无法安全投影字段，`pin-project-lite` 以零过程宏依赖锁死四条结构化公理**：Rust 未内置字段固定投影语法 [[23]](https://without.boats/blog/pinned-places/)，手写 `map_unchecked_mut` 易违反结构化 `Unpin`、`PinnedDrop`、析构通知与禁止 `#[repr(packed)]` 约束 [[1]](https://doc.rust-lang.org/std/pin/index.html)[[7]](https://doc.rust-lang.org/nomicon/other-reprs.html)。`pin-project-lite` 用声明式宏生成条件 `Unpin` 代理、`MustNotImplDrop` coherence 锁与 `unaligned_references` 断言 [[15]](https://github.com/taiki-e/pin-project-lite)；在 8 层组合器、100,000 req/s 负载下，结构化投影配局部 `pin!` 将堆分配从 800,000 allocs/s（320 B）压至 0 allocs/s（256 B）。
- **业务自引用优先选索引偏移，`noalias` 暗礁由 RFC 3467 `UnsafePinned` 接管**：对 64 B 窗口，`IndexedWindow<u32>` 占 72 B 且天然 `Unpin`、零 `unsafe`，优于 80 B 裸指针 `Unmovable` 或 88 B `Box::pin`。自引用 `&mut Self` 与内部指针重叠，违背 LLVM `noalias`（`rust#63818`） [[27]](https://github.com/rust-lang/rust/issues/63818)；Rust 1.91.1 在 Nightly `#125735` 推进 `UnsafePinned<T>` 与 `UnsafeUnpin`，吸收 `UnsafeCell<T>` 隔离别名，代价是阻断 niche（`Option<UnsafePinned<NonZeroU64>>` 从 8 B 涨至 16 B） [[4]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin/unsafe_pinned.rs)[[10]](https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html)[[28]](https://github.com/rust-lang/rust/issues/125735)。
- **`UnixStream` 借 `Unpin` 绕开固定摩擦，`Stream::poll_next` 以单状态机省去逐项分配**：`tokio::net::UnixStream` 实现 `AsyncRead`/`AsyncWrite` 且为 `Unpin`，故 `AsyncReadExt` 可零成本调 `Pin::new(&mut self)` [[19]](https://docs.rs/tokio/latest/tokio/net/struct.UnixStream.html)。`futures_core::stream::Stream` 与 Rust 1.91.1 Nightly `AsyncIterator`（RFC 2996、`#79024`）均采用 `poll_next(self: Pin<&mut Self>, ...)` [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/async_iter/async_iter.rs)[[11]](https://rust-lang.github.io/rfcs/2996-async-iterator.html)[[20]](https://docs.rs/futures-core/latest/futures_core/stream/trait.Stream.html)，1,000 项流下保持 0 次逐项堆分配（对照盒装 `async fn next` 1,000 次 / 46.9 KiB），`async-stream` 则靠 TLS 槽指针在 stable 上提供 `stream!`/`try_stream!` [[18]](https://github.com/tokio-rs/async-stream)。
- **三方自引用与投影生态存在真实健全性事故，依赖基线需硬门禁**：`ouroboros <= 0.15.0` 用 `'static` 替 `'this` 在析构违背 Miri 别名，初版 `[u8; N]` 又遇 7 B 填充字节未初始化 UB，至 `0.16.0` 改用 `MaybeUninit` 数组修复（`RUSTSEC-2023-0042`） [[24]](https://rustsec.org/advisories/RUSTSEC-2023-0042.html)；`owning_ref` 因多重 UAF 与违背 `noalias` 永久无补丁（`RUSTSEC-2022-0040`） [[25]](https://rustsec.org/advisories/RUSTSEC-2022-0040.html)；`pin-project-lite` 于 2026 年 12 月修复 `project_replace` + `PinnedDrop` 越界（`#100`，`0.2.19`）并撤回旧版 [[17]](https://github.com/taiki-e/pin-project-lite/issues/100)；`pin-utils` 已于 2026 年 10 月归档（`RUSTSEC-2026-0441`） [[26]](https://rustsec.org/advisories/RUSTSEC-2026-0441.html)。

沿着「结构、时序、成本、演进」四维，本篇落在异步与内存契约交界层：剖析 `Pin<Ptr>`、`PhantomPinned`、`UnsafePinned`、`pin-project-lite` 与 `AsyncIterator` 的布局和时序，用 `calc/12.py` 复算透明壳、niche、组合器分配与悬垂偏移，并串起 Rust 1.33 至 1.91.1 演进（阅读地图对照 Async Book [[6]](https://rust-lang.github.io/async-book/part-reference/pinning.html)、Rustonomicon [[7]](https://doc.rust-lang.org/nomicon/other-reprs.html) 与《Rust 语言圣经》[[8]](https://github.com/sunface/rust-course)，细节以 Rust 1.91.1 源码核实）。边界：`async/await` 状态机归 [RS-10](./10-async-pin-await.md)，执行器与 `Waker` 归 [RS-11](./11-executor-waker-reactor.md)，同步迭代器归 [RS-09](./09-closure-iterator-zero-cost.md)，`Drop` 归 [RS-03](./03-drop-raii-destructors.md)，`MaybeUninit` 与布局归 [RS-19](./19-unsafe-pointer-layout.md)。

![Rust Pin 四代演进：从库契约走向语言别名隔离](assets/12-pin-project-self-referential/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `Pin` 为何零开销却挡不住字段借用，`ManuallyDrop` 为何违约 | `Pin<Ptr>` 透明壳、`Unpin`/`PhantomPinned`、`Drop` 保证、结构化四公理 | `rustc`、`miri` |
| 第 2 章 | `pin-project-lite` 如何零过程宏守住投影安全，何时换 `pin-project` | 条件 `Unpin`、`MustNotImplDrop`、`not_repr_packed`、`project_replace` 互斥 | `cargo expand`、`cargo tree` |
| 第 3 章 | 自引用为何连 Release 优化都会击穿，`UnsafePinned` 改了什么 | 索引偏移 vs `NonNull`、`rust#63818` `noalias` 冲突、`UnsafePinned`/`UnsafeUnpin` | `miri`、`-Zprint-type-sizes` |
| 第 4 章 | 为何 `UnixStream` 不必 `pin!` 而 `stream!` 要，`poll_next` 赢在哪 | `AsyncRead` 统一签名 + `Unpin`、`Stream::poll_next`、`async-stream` TLS 槽 | `tokio-console`、`cargo bench` |
| 第 5 章 | 真实自引用与投影库踩过哪些漏洞，漏加 `PhantomPinned` 会怎样 | `ouroboros` 填充 UB、`owning_ref` UAF、`pin-project-lite#100`、悬垂交换 | `cargo audit`、`miri` |
| 第 6 章 | 值班审查异步组合器、自引用结构与依赖基线怎么查与设门禁 | 12 项量化核查、静态扫描、Miri 校验与依赖拦截 | `cargo audit`、`rg`、`miri` |

---

## 第 1 章 · 地址敏感、移动语义与 `Pin` 契约：为何普通指针与 `Pin` 仍不够

Rust 默认一切值均可平凡按位移动（trivially movable）：赋值、传参、返回与 `std::mem::swap` 仅执行字节拷贝，编译器不调用移动构造函数通知值地址已变。当对象内部存在指向自身字段的指针时，这一假设直接失效。

### 1.1 机械移动、地址敏感值与 `Pin<Ptr>` 透明外壳

`library/core/src/pin.rs`（Rust 1.91.1）把机械移动定义为按字节将对象迁至新地址 [[1]](https://doc.rust-lang.org/std/pin/index.html)[[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。外部引用 `&x` 受借用检查器保护，借用存活期间禁止移动 `x`；但结构体内部字段 `slice` 指向同一结构体字段 `data` 时，借用检查器看不见这段自引用。一旦调用方执行 `let b = a;` 或 `mem::swap(&mut a, &mut b)`，`slice` 仍握着旧地址，瞬间沦为悬垂指针。

![自引用结构漏标 PhantomPinned 交换即悬垂](assets/12-pin-project-self-referential/fig-02.svg)

面对地址敏感值（最典型的是 `async fn` 跨 `.await` 借用局部变量的状态机与侵入式链表节点），2018 年 RFC 2349 权衡过两条路 [[9]](https://rust-lang.github.io/rfcs/2349-pin.html)[[21]](https://without.boats/blog/pin/)：一是引入类似 `?Sized` 的语言级 `?Move` 约束，但这会割裂 Rust 1.0 已稳定的几乎全部泛型 trait（含 `DerefMut::Target`），且妨碍未轮询的 `Future` 在启动前自由按值传递；二是定义库级指针外壳 `Pin<Ptr>`，在对象进入地址敏感阶段后将其置于指针 `Ptr` 背后并隐藏裸 `&mut Ptr::Target` 出口。

Rust 1.33 稳定了第二条路线 [[12]](https://blog.rust-lang.org/2019/02/28/Rust-1.33.0/)。在 Rust 1.91.1 `library/core/src/pin.rs` 中，其定义极为克制 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)：

```rust
// library/core/src/pin.rs (Rust 1.91.1 节选)
#[stable(feature = "pin", since = "1.33.0")]
#[lang = "pin"]
#[fundamental]
#[repr(transparent)]
#[derive(Copy, Clone)]
pub struct Pin<Ptr> { pointer: Ptr }

impl<Ptr: Deref> Deref for Pin<Ptr> {
    type Target = Ptr::Target;
    fn deref(&self) -> &Ptr::Target { Pin::get_ref(Pin::as_ref(self)) }
}
impl<Ptr: DerefMut<Target: Unpin>> DerefMut for Pin<Ptr> {
    fn deref_mut(&mut self) -> &mut Ptr::Target { Pin::get_mut(Pin::as_mut(self)) }
}
```

三处结构细节决定其行为边界：其一，`#[repr(transparent)]` 保证零运行时开销，`calc/12.py` 核对 64 位下 `Pin<&mut T>` 与 `&mut T` 同占 8 B、`Pin<Box<dyn Future>>` 与 `Box<dyn Future>` 同占 16 B；其二，`Pin<Ptr>` 固定的是 pointee 而非指针本身，`Pin<Box<T>>` 可随意按值返回（Rust 1.41 起手写 `PartialEq`/`Ord`/`Hash` 防恶意实现触碰 `&self.pointer`，`#[fundamental]` 引发的 `rust#66544` 补丁见 [RS-07](./07-trait-coherence-orphan.md) 第 5.1 节）；其三，`Deref` 对一切 `Ptr` 放行，而 `DerefMut`、`Pin::new`、`Pin::into_inner`（Rust 1.39）与 `Pin::get_mut` 均加 `Target: Unpin` 约束，对 `!Unpin` 类型只留 `unsafe` 入口 `get_unchecked_mut` 与 `map_unchecked_mut`。

### 1.2 `Unpin`、`PhantomPinned`、`Drop` 保证与 `pin!` 宏

绝大多数类型（基本标量、`String`、`Vec<T>`、引用与裸指针）均无地址敏感态。`library/core/src/marker.rs` 通过 auto trait `Unpin` 与 0 B（对齐 1 B）的 `PhantomPinned` 让它们免受固定限制 [[3]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/marker.rs)：

```rust
// library/core/src/marker.rs (Rust 1.91.1 节选)
#[lang = "unpin"]
pub auto trait Unpin {}

pub struct PhantomPinned;
impl !Unpin for PhantomPinned {}
impl !UnsafeUnpin for PhantomPinned {}
```

复合类型全部字段满足 `Unpin` 时自动实现 `Unpin`；在 stable Rust 中塞入 `PhantomPinned`（或含 `!Unpin` 的匿名 `Future`）即可退出 `Unpin`。`&T`、`&mut T`、`*const T`、`*mut T`（Rust 1.38 `pin_raw`）与 `Box<T>` 自身无论 `T` 是否 `Unpin` 均恒为 `Unpin`，因为移动指针不移动所指内存。

除禁止移动外，`Pin` 还附带严格的 `Drop` 保证（Drop guarantee） [[1]](https://doc.rust-lang.org/std/pin/index.html)：从构造 `Pin<Ptr>` 起，直到目标对象的 `Drop::drop` 执行完毕（正常返回或 panic），其底层内存不可被释放、覆盖或复用。对于挂入侵入式双向链表的栈节点，析构器是通知邻居摘链的唯一时机。`library/core/src/pin.rs` 第 566–578 行给出典型违约反例：把 `T` 放入 `Pin<Box<ManuallyDrop<T>>>` 后，若经 `Pin::map_unchecked_mut(pin.as_mut(), |x| &mut **x)` 造出 `Pin<&mut T>` 便直接不健全——`Box` 释放时 `ManuallyDrop` 吞掉 `T::drop` 并回收内存，遗留悬垂节点指针 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。相反，对 `Pin<Box<T>>` 执行 `mem::forget` 却合规，因为被永久泄漏的堆块永不复用。

![局部 pin! 与 Box::pin 守住 Drop 保证边界](assets/12-pin-project-self-referential/fig-03.svg)

安全构造 `!Unpin` 值的 `Pin` 有三条标准途径：
- **堆固定 `Box::pin(val)` / `Box::into_pin(boxed)`**（`Rc::pin`、`Arc::pin` 同理）：堆块地址稳定，8 B 句柄可跨函数返回。
- **静态固定 `Pin::static_ref` / `Pin::static_mut`**（Rust 1.61 稳定）：`'static` 借用永不结束。
- **局部固定 `core::pin::pin!(expr)`**（Rust 1.68 稳定） [[13]](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)：`library/core/src/pin.rs` 第 1955–1961 行用编译器内部 `super let mut pinned = $value;` 将值绑在外层语句作用域的匿名局部槽，再调 `Pin::new_unchecked(&mut pinned)` [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。外部无法点名移走 `pinned`，借用检查器也禁止将其返回出块，在零堆分配下守住 `Drop` 保证（在 `async fn` 内该局部槽位于外层状态机中，故称局部固定）。

### 1.3 为何仅有 `Pin` 仍不够：投影歧义与结构化固定四条公理

编写持有子 `Future` 与普通计数器的组合器 `struct CountingFuture<F> { inner: F, polls: usize }` 时，进入 `poll(self: Pin<&mut Self>, cx)` 后却拿不到 `&mut self.polls` 或 `Pin<&mut self.inner>`。语言层面未内置字段级固定投影 [[23]](https://without.boats/blog/pinned-places/)，根源在于字段语义存在二义性，编译器无法替作者决策 [[1]](https://doc.rust-lang.org/std/pin/index.html)：非结构化字段允许把 `Pin<&mut Self>` 投影成普通 `&mut Field` 并随意交换；结构化字段则随父体同步固定，投影成 `Pin<&mut Field>`。

一旦为某字段选定结构化固定，`library/core/src/pin.rs` 要求同时满足四条公理 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)：

1. **结构化 `Unpin`**：父类型仅当全部结构化字段均 `Unpin` 时才可实现 `Unpin`；若误写无条件 `impl<F> Unpin`，外部即可在 `inner` 轮询建立自引用后通过 `Pin::get_mut` + `mem::swap` 搬走 `inner`。
2. **固定态析构（Pinned Destruction）**：`Drop::drop(&mut self)` 接收裸 `&mut self`，但结构化字段可能已处于固定态，析构实现不可移出任何结构化字段，惯用法是在 `drop` 内立刻包成 `unsafe { Pin::new_unchecked(self) }` 转交内部函数。连带约束是禁止贴 `#[repr(packed)]`——编译器析构未对齐字段会先按位拷至对齐临时槽再 `drop`，直接破坏地址稳定 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)[[7]](https://doc.rust-lang.org/nomicon/other-reprs.html)。
3. **结构化析构通知**：父容器释放或复写内存前，所有结构化字段的析构器均须先执行。例如 `VecDeque<T>` 在元素 `drop` panic 时可能跳过剩余元素析构，因此不可对外暴露元素的结构化 `Pin` 投影。
4. **杜绝旁路移动操作**：不可提供把结构化字段移出固定父体的方法（如对结构化 `Option<F>` 暴露 `take`），也不可让 `RefCell<T>` 同时支持 `Pin<&mut RefCell<T>> -> Pin<&mut T>` 与共享 `borrow_mut() -> &mut T`，否则两步联用就能搬走已固定对象 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。

之所以不在每层组合器内部各自 `Box::pin` 子对象，是因为 `pin.rs` 第 178–194 行指出的组合放大效应：按 `calc/12.py` 设每层新增 32 B 状态、请求速率 100,000 req/s，深度 $`D`$ 层组合器在三种策略下的开销如下：

| 组合器深度 $`D`$ | 逐层 `Box`（次/req） | 逐层 `Box`（次/s） | 逐层 `Box` 字节 | 结构投影 + 外层 `Box::pin` | 结构投影 + 局部 `pin!`（0 分配） | 较逐层省字节 |
|---:|---:|---:|---:|---:|---:|---:|
| 1 层 | 1 次 | 100,000/s | 40 B | 1 次 / 40 B | 0 次 / 32 B | 8 B |
| 4 层 | 4 次 | 400,000/s | 160 B | 1 次 / 136 B | 0 次 / 128 B | 32 B |
| 8 层 | 8 次 | 800,000/s | 320 B | 1 次 / 264 B | 0 次 / 256 B | 64 B |
| 16 层 | 16 次 | 1,600,000/s | 640 B | 1 次 / 520 B | 0 次 / 512 B | 128 B |

在 $`D = 8`$ 时，结构化投影把 800,000 allocs/s 压至 100,000 allocs/s（外层单次 `Box::pin`）或 0 allocs/s（局部 `pin!`），并将 8 块离散堆对象（320 B，不含分配器头）折叠为连续 256 B。

---

## 第 2 章 · Pin Projection 的实现机理：`pin-project-lite` 声明式宏与 `pin-project` 对照

手写 `Pin::map_unchecked_mut` 将四条结构化公理全押在人工肉眼审查上；社区由此沉淀出过程宏 `pin-project` 与声明式宏 `pin-project-lite` 两套投影工具。

### 2.1 借用冲突与一次性投影结构体设计

为 `CountingFuture<F>` 分别写两个独立方法 `inner(self: Pin<&mut Self>) -> Pin<&mut F>` 与 `polls(self: Pin<&mut Self>) -> &mut usize` 无法在 `poll` 里同时持有两份借用：调用 `self.as_mut().inner()` 会独占整个 `self`，跨方法边界后借用检查器丧失字段不相交信息。

标准解法是一次性投影结构体（projection struct）：在单个 `project(self: Pin<&mut Self>)` 内通过一次 `unsafe { self.get_unchecked_mut() }` 拿到唯一 `&mut Self`，同步拆出不相交字段借用，再把带 `#[pin]` 字段包回 `Pin<&mut F>`、其余保留为 `&mut U` 一并打包返回：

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
        this.inner.poll(cx).map(|v| (v, *this.polls))
    }
}
```

业务侧零 `unsafe`，且全部投影字段生命周期与入参 `Pin<&mut Self>` 对齐。

### 2.2 深入 `pin-project-lite` 声明式宏的四大编译期护栏

`taiki-e/pin-project-lite` 纯由 `macro_rules!` 写成，零传递依赖（免编译 `proc-macro2`/`quote`/`syn`）、MSRV 低至 Rust 1.37，却在展开后的匿名 `const _: () = { ... };` 内用四道类型系统护栏达到与 `pin-project` 同级的编译期安全保障 [[15]](https://github.com/taiki-e/pin-project-lite)。

![pin-project-lite 用四道编译期护栏锁死投影边界](assets/12-pin-project-self-referential/fig-04.svg)

对照 `pin-project-lite/src/lib.rs` 展开源码，四道护栏逐条锁死结构化公理 [[15]](https://github.com/taiki-e/pin-project-lite)：

1. **条件 `Unpin` 私有代理与槽位霸占**：宏构造仅含 `#[pin]` 字段的私有结构体 `struct __CountingFuture<'pin, F>(PhantomData<&'pin ()>, F)`，并生成 `impl<F> Unpin for CountingFuture<F> where __CountingFuture<'_, F>: Unpin {}`（贴 `#[project(!Unpin)]` 时注入 `PhantomPinned` 恒为 `!Unpin`）。该实现既把非 `#[pin]` 字段从 `Unpin` 条件中剔除，又占满 `Unpin` 槽位，使外部任何手写 `impl Unpin` 立刻触发 trait coherence 冲突报错。
2. **`MustNotImplDrop` 冲突技巧封堵裸 `Drop`**：宏在私有作用域展开如下三行，阻止用户绕开 `Pin` 实现普通 `Drop` 移出结构化字段：

```rust
trait MustNotImplDrop {}
#[allow(clippy::drop_bounds, drop_bounds)]
impl<T: ?Sized + Drop> MustNotImplDrop for T {}
impl<F> MustNotImplDrop for CountingFuture<F> {}
```

未手写 `Drop` 时仅第二条实现生效；一旦用户私自 `impl Drop`，两条实现碰撞直接拒编。自定义析构统一走 `pin_project!` 块内的 `impl PinnedDrop for CountingFuture<F> { fn drop(this: Pin<&mut Self>) { ... } }`，由宏代为生成外层 `Drop` 并禁止安全代码直接调用 `PinnedDrop::drop` 引发双析构。
3. **`__assert_not_repr_packed` 拦截未对齐借用**：宏在私有块生成带 `#[forbid(unaligned_references, safe_packed_borrows)]` 的检查函数并对每个字段取 `&this.$field`，只要原结构体贴了 `#[repr(packed)]` 立刻拒编（Rust 1.69 起 `unaligned_references` 已为硬错误） [[7]](https://doc.rust-lang.org/nomicon/other-reprs.html)[[15]](https://github.com/taiki-e/pin-project-lite)。
4. **`project_replace` 与 `PinnedDrop` 硬互斥（`0.2.19` 补丁）**：`#[project_replace = ProjReplace]` 原位覆写 `Pin<&mut Self>`，将非 `#[pin]` 字段按值移出打包返回并就地析构原 `#[pin]` 字段；若与假定 `Self` 完整的 `PinnedDrop` 共存就会访问缺损字段。2026 年 12 月 1 日披露的 `pin-project-lite#100` 正是漏检了这对互斥项，维护者于次日发 `0.2.19`（commit `28b0bbd`）在宏匹配分支硬拒二者同框并撤回受影响旧版（详见第 5.3 节） [[17]](https://github.com/taiki-e/pin-project-lite/issues/100)。

### 2.3 `pin-project-lite`、`pin-project`、`pin-utils` 与语言级演进对照

`pin-project-lite` 文档直言两版生成的代码体量几乎一致，选用 `pin-project-lite` 的唯一优势是免引过程宏依赖链；若依赖树本就含 `syn`/`quote`/`proc-macro2`，选用 `pin-project` 可直接获益于清晰报错、元组结构体/枚举支持与 `UnsafeUnpin` 自定义 `Unpin` [[15]](https://github.com/taiki-e/pin-project-lite)[[16]](https://github.com/taiki-e/pin-project)。

早期的 `pin-utils`（`pin_mut!`、`unsafe_pinned!`、`unsafe_unpinned!`）已于 2026 年 10 月 1 日在 `0.1.1` 后归档；RustSec 于 11 月 5 日发布 `RUSTSEC-2026-0441`，指引统一迁移至 Rust 1.68+ 的 `core::pin::pin!` 与 `pin-project` / `pin-project-lite` [[26]](https://rustsec.org/advisories/RUSTSEC-2026-0441.html)。更长期方向上，withoutboats 于 2024 年 7 月提出《Pinned places》，探索把固定升为类似 `mut` 的 place 修饰符（`&pin mut T`）以原生支持隐式重借用与安全字段投影 [[23]](https://without.boats/blog/pinned-places/)；截至 Rust 1.91.1 该方向仍在提案期，稳定版仍以 `core::pin::pin!` 配投影宏为主力。

![五种 Pin 投影与自引用路线对照：安全与代价取舍](assets/12-pin-project-self-referential/fig-05.svg)

---

## 第 3 章 · 自引用结构体的安全建模：`Unmovable` 裸指针、偏移索引与 `UnsafePinned` 演进

工程中「自引用」分为两类需求：一类是业务数据在同结构体内存缓冲区与子切片视图；另一类是异步状态机或侵入式运行时节点需持稳定绝对指针。前者优先彻底消除自引用，后者直面 Rust 别名模型与 LLVM `noalias` 的底层约束。

### 3.1 自引用三代路线与字节布局算术

考察包含 64 B 缓冲区与活动子切片窗口的 64 位布局（`calc/12.py` 按 Rust 1.91.1 对齐规则复算）：

| 实现方案 | 栈占用 | 堆占用 | 总占用 | 是否 `Unpin` | 是否需 `unsafe` | 核心特征 |
|---|---:|---:|---:|---|---|---|
| `IndexedWindow<u32>`（`data` + `start` + `len`） | 72 B | 0 B | 72 B | 是 | 否 | 移动后偏移恒有效，仅一次边界检查 |
| `IndexedWindow<usize>`（`data` + `start` + `len`） | 80 B | 0 B | 80 B | 是 | 否 | 与 `NonNull<[u8]>` 等宽，零 `unsafe` |
| `Unmovable`（`NonNull<[u8]>` + `PhantomPinned`） | 80 B | 0 B | 80 B | 否 | 是 | 需 `pin!` 局部固定，违约移动即 UAF |
| `Box::pin(Unmovable)`（堆固定） | 8 B | 80 B | 88 B | 句柄 `Unpin` | 是 | 可跨函数返回，多 1 次堆分配与 8 B 句柄 |

当底层确需绝对地址时，`library/core/src/pin.rs` 第 413–456 行给出 `Unmovable` 规范写法 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)：

```rust
// library/core/src/pin.rs (Rust 1.91.1 规范范例精简)
struct Unmovable {
    data: [u8; 64],
    slice: NonNull<[u8]>, // 16 B 胖指针，不可用普通生命周期引用
    _pin: PhantomPinned,  // 0 B ZST，同时退出 Unpin 与 UnsafeUnpin
}
impl Unmovable {
    fn new() -> Pin<Box<Self>> {
        let res = Unmovable { data: [0; 64], slice: NonNull::from(&[]), _pin: PhantomPinned };
        let mut boxed = Box::new(res);            // 1. 先落位堆地址
        boxed.slice = NonNull::from(&boxed.data); // 2. 落位后再建自引用指针
        Box::into_pin(boxed)                      // 3. 原位锁死，零二次移动
    }
}
```

构造顺序不可颠倒：需先经 `Box::new(res)` 让对象落位堆上，再写入 `boxed.slice`，最后调用 `Box::into_pin(boxed)` 原位固定；若需支持赋值复制，则需用 `offset_from` 算出相对偏移再重算新 `slice` 地址。反之，业务结构体若无侵入式节点或 FFI 稳定地址刚需，直接用 `IndexedWindow<u32>`（72 B）或拆分所有者与借用视图，在体积、零分配与安全性上全面胜过自引用宏 crate（`ouroboros`/`owning_ref` 等常多付 1 层 `Box` 且屡爆别名漏洞，见第 5 章）。

![地址敏感值五阶段状态机：一旦固定须至析构才释放](assets/12-pin-project-self-referential/fig-06.svg)

### 3.2 `&mut T` 与 LLVM `noalias` 的十年暗礁（`rust#63818`）

即便完整遵守移动与 `Drop` 保证，自引用结构体在编译器后端仍会撞上 `&mut T` 独占别名与 LLVM `noalias` 的冲突 [[27]](https://github.com/rust-lang/rust/issues/63818)。Rust 为普通 `&mut T` 参数发射 `noalias`，向 LLVM 承诺函数期内无其他指针读写该内存（开关演进见 [RS-01](./01-ownership-borrow-nll.md) 第 5.1 节）；但调用 `Future::poll(self: Pin<&mut Self>, cx)` 时，`Pin<&mut Self>` 底层正是 `&mut Self`，而结构体内部（或侵入式链表）已存在指向同一内存块的活跃指针。一旦发射 `noalias`，LLVM 可合法重排或消除对自引用字段的读写，酿成 Release 专有误编译。

`rustc` 与 Miri 长期采用一条权宜规则止血：仅当 `T: Unpin` 时为 `&mut T` 发射 `noalias`，凡 `!Unpin` 类型一律抑制。这条启发式存在两处漏洞 [[10]](https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html)[[27]](https://github.com/rust-lang/rust/issues/63818)：
1. **`Unpin` 是安全 trait**：任何安全代码都能给外层包装器写 `impl Unpin`（历史上标准库 `PollFn` 曾暴露类似交互），不慎把 `noalias` 重新打开。
2. **`Pin::deref` 引发共享引用冲突**：`Pin<Ptr>` 无条件实现 `Deref`，安全代码可随时从 `Pin<&mut Future>` 拿到 `&Future`。在 Stacked/Tree Borrows 与 LLVM `readonly` 语义下，构造 `&T` 声明整块内存只读，直接撞上内部挂起的可变自指针 [[28]](https://github.com/rust-lang/rust/issues/125735)。

### 3.3 RFC 3467 `UnsafePinned<T>` 与 `UnsafeUnpin`（Rust 1.91.1 源码解剖）

为根治 `rust#63818`，Ralf Jung 提出 RFC 3467 `UnsafePinned<T>`（追踪 `#125735`） [[10]](https://rust-lang.github.io/rfcs/3467-unsafe-pinned.html)[[28]](https://github.com/rust-lang/rust/issues/125735)。Rust 1.91.1 已在 `library/core/src/pin/unsafe_pinned.rs` 与 `marker.rs` 落地 Nightly 实现 [[3]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/marker.rs)[[4]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin/unsafe_pinned.rs)：

```rust
// library/core/src/pin/unsafe_pinned.rs & marker.rs (Rust 1.91.1 节选)
#[lang = "unsafe_pinned"]
#[repr(transparent)]
#[unstable(feature = "unsafe_pinned", issue = "125735")]
pub struct UnsafePinned<T: ?Sized> { value: UnsafeCell<T> }

unsafe impl<T: ?Sized + Sync> Sync for UnsafePinned<T> {}
impl<T: ?Sized> !Unpin for UnsafePinned<T> {}

#[lang = "unsafe_unpin"]
pub(crate) unsafe auto trait UnsafeUnpin {}
impl<T: ?Sized> !UnsafeUnpin for UnsafePinned<T> {}
impl !UnsafeUnpin for PhantomPinned {} // 向后兼容既有 PhantomPinned
```

相比 RFC 3467 初稿仅放宽 `&mut`，PR `#140638` 让 `UnsafePinned<T>` 直接包裹 `UnsafeCell<T>` 以同时解决 `Pin::deref` 只读别名冲突，并显式补回 `Sync` [[4]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin/unsafe_pinned.rs)[[28]](https://github.com/rust-lang/rust/issues/125735)；后端 `noalias` 判定改查编译器私有 `UnsafeUnpin` 而非用户可自由实现的 `Unpin`。代价是内部 `UnsafeCell` 会阻断 niche（空位）优化并令 `UnsafePinned<T>` 对 `T` 变为不变。按 `calc/12.py` 复算 64 位布局：

| 类型对比 | 基础布局 | 包装后布局 | 体积增量 | 原因 |
|---|---:|---:|---:|---|
| `&mut T` vs `Pin<&mut T>` | 8 B | 8 B | +0 B | `Pin` 透明封装，不阻断 niche |
| `Box<dyn Future>` vs `Pin<Box<dyn Future>>` | 16 B | 16 B | +0 B | 胖指针透明封装，零增量 |
| `PhantomPinned` | 0 B | 0 B | +0 B | 零大小单元结构体（对齐 1 B） |
| `Option<NonZeroU64>` vs `Option<UnsafePinned<NonZeroU64>>` | 8 B | 16 B | +8 B | `UnsafeCell` 禁止利用 0 值空位折叠判别式 |
| `Option<&u64>` vs `Option<UnsafePinned<&u64>>` | 8 B | 16 B | +8 B | 禁止利用空指针空位，判别式叠对齐占 8 B |

---

## 第 4 章 · `UnixStream`、`AsyncRead` 与 `Stream`（`AsyncIterator`）中的 Pin 实战

理清 `Unpin` 与状态机边界后，异步 I/O 与流编程中的编译差异即可一次打通。

### 4.1 `UnixStream` 的 `Pin` 语义：为何 `poll_read` 要 `Pin` 却可直接 `&mut` 读写

`tokio::io::AsyncRead` 定义 `fn poll_read(self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<io::Result<()>>`。该签名面向所有 I/O 组合器（缓冲、压缩、TLS 握手状态机），它们内部常含 `!Unpin` 字段，必须依赖 `Pin<&mut Self>` 保证轮询期间地址稳定。

但具体到底层的 `tokio::net::UnixStream`（以及 `TcpStream`、`File`），官方文档显示其直接满足 `AsyncRead`、`AsyncWrite` 与 `Unpin` [[19]](https://docs.rs/tokio/latest/tokio/net/struct.UnixStream.html)：内部只保存封装文件描述符的 `mio` 句柄与指向堆上 reactor 注册项的 `Arc<ScheduledIo>`、`Arc<Handle>`，移动结构体绝不会移动内核套接字或堆状态。正因 `UnixStream: Unpin`，`AsyncReadExt` 的 `.read()` / `.read_exact()` 方法在 `where Self: Unpin` 约束下内部零成本调用 `Pin::new(&mut self)` 转发给 `poll_read` [[19]](https://docs.rs/tokio/latest/tokio/net/struct.UnixStream.html)。仅当外层封装了含 `!Unpin` 状态机的适配器或擦除成 `Pin<Box<dyn AsyncRead>>` 时，才需要显式固定。

### 4.2 `Stream`（`AsyncIterator`）与 `Iterator` 的对偶：`poll_next` 与 RFC 2996 争议

同步 `Iterator::next(&mut self) -> Option<Self::Item>` 进入异步领域后，因产出下项可能挂起，在 `futures_core::stream::Stream` 与 Rust 1.91.1 Nightly `core::async_iter::AsyncIterator`（RFC 2996、`#79024`）中演化为统一签名 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/async_iter/async_iter.rs)[[11]](https://rust-lang.github.io/rfcs/2996-async-iterator.html)[[20]](https://docs.rs/futures-core/latest/futures_core/stream/trait.Stream.html)：

```rust
// library/core/src/async_iter/async_iter.rs (Rust 1.91.1, Nightly #79024)
#[unstable(feature = "async_iterator", issue = "79024")]
#[doc(alias = "Stream")]
pub trait AsyncIterator {
    type Item;
    fn poll_next(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>>;
    fn size_hint(&self) -> (usize, Option<usize>) { (0, None) }
}
```

三种返回值一一对应挂起（`Poll::Pending`）、产出（`Poll::Ready(Some(v))`）与终结（`Poll::Ready(None)`）；源码第 99–113 行为 `Pin<P>` 实现 `AsyncIterator` 时正是借 Rust 1.84 稳定的 `Pin::as_deref_mut` 完成嵌套解引用 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/async_iter/async_iter.rs)[[14]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)。

RFC 2996 长期停留在 Nightly `#79024`，核心分歧在于 `poll_next(self: Pin<&mut Self>)` 与 `async fn next(&mut self)` 的路线之争 [[22]](https://without.boats/blog/three-problems-of-pinning/)：`poll_next` 将整条流收进单个固定状态机，支持 `dyn AsyncIterator` 动态分派、取消安全与跨 `yield` 自引用；而 `async fn next` 每次取项构造一个临时 `Future`，一旦进入 `dyn` 抽象就会被迫逐项堆分配 `Box<dyn Future>`。按 `calc/12.py` 复算 1,000 项流（基础状态 80 B、单次临时 `Future` 48 B）：`poll_next` 逐项堆分配为 0 次，盒装 `async fn next` 触发 1,000 次分配、制造 48,000 B（46.9 KiB）瞬态流量。代价则是 `StreamExt::next(&mut self)` 带有 `where Self: Unpin` 约束——位列 withoutboats 总结的「Pin 泄漏至高层三大问题」之一（另两项为循环内 `select!` 与 `Box<T: Future>` 不能直接 `.await`） [[22]](https://without.boats/blog/three-problems-of-pinning/)。

### 4.3 `async-stream`（`stream!` / `try_stream!`）的稳定版实现机制

在 `async gen` 稳定前，Tokio 维护的 `async-stream` 借助 `stream!` 与 `try_stream!`（支持 `?` 并产出 `Result<T, E>`）在 stable Rust 上提供接近原生协程的写流体验 [[18]](https://github.com/tokio-rs/async-stream)。

![Stream::poll_next 与 UnixStream 的 Pin 契约分流](assets/12-pin-project-self-referential/fig-07.svg)

其底层走「栈槽 + 线程局部指针」协议 [[18]](https://github.com/tokio-rs/async-stream)：宏将块体改写为普通 `!Unpin` `async` 块并把 `yield expr` 翻成 `yielder.send(expr).await`；每次外层进入 `poll_next` 时在当前线程栈上放置 `Option<T>` 槽位、将其裸指针写入 TLS，再轮询内部 `async` 状态机；`send(val)` 从 TLS 取槽写入 `Some(val)` 后立刻返回 `Pending`，外层随后清理 TLS 并按槽内状态返回 `Poll::Ready(Some(val))`、`Pending` 或 `Ready(None)`。该机制保持 0 次逐项堆分配，同时因底层是匿名 `async` 块而天然 `!Unpin`——遍历前需先 `let mut s = std::pin::pin!(s);`（跨函数返回用 `Box::pin`）。

---

## 第 5 章 · 典型故障与公开事故：从自引用别名击穿到投影宏边界漏洞

即便在无显式 `unsafe` 的业务代码里，只要底层自引用宏擦除生命周期、违背 LLVM `noalias` 或投影宏漏检选项冲突，仍会触发真实的内存破坏。

### 5.1 【公开事故】`ouroboros` 自引用 `'static` 替换违背 Miri 别名与填充字节 UB（2023-06，`RUSTSEC-2023-0042`）

- **时间与症状**：2023 年 6 月 11 日上报、6 月 12 日发布 `RUSTSEC-2023-0042`（`GHSA-87mf-9wg6-ppf8`，`ouroboros#88`） [[24]](https://rustsec.org/advisories/RUSTSEC-2023-0042.html)。安全使用 `ouroboros <= 0.15.0` 构造的自引用结构在升级 Miri 后批量触发 UB 报错。
- **根因**：`0.15.0` 内部把自引用 `'this` 统一替换为 `'static` 存入结构体；Miri 新增校验要求随结构体传入函数的引用在整段函数执行期均保持有效，析构销毁所有者时内部引用提前失效直接违约。初版修复试图把结构体转存为 `[u8; N]` 字节数组并在方法内临时还原，又撞上对齐填充字节未初始化陷阱：按 `calc/12.py` 复算 `#[repr(C)] struct { tag: u8, val: u64 }`，16 B 中 offset `1..8` 含 7 B 未初始化填充，强转 `[u8; 16]` 立即构成未初始化 UB（且无法处理泛型尺寸） [[24]](https://rustsec.org/advisories/RUSTSEC-2023-0042.html)。
- **处置**：`ouroboros >= 0.16.0` 将底层存储改为包裹 `MaybeUninit` 的字节数组以合法承载未初始化填充，重构引用重建路径修复 [[24]](https://rustsec.org/advisories/RUSTSEC-2023-0042.html)。
- **遗留与教训**：把自引用伪装成 `'static` 引用的宏极易在别名模型收紧时崩塌；若确需使用需锁定 `ouroboros >= 0.16.0` 并常态过 Miri（另一起因 trait object 协变漏检引发的自引用漏洞 `self_cell` `RUSTSEC-2023-0070` 见 [RS-02](./02-lifetimes-variance.md) 第 5.2 节）。

### 5.2 【公开事故】`owning_ref` 多重 UAF 与 LLVM `noalias` 违背（2022-01～08，`RUSTSEC-2022-0040`）

- **时间与症状**：2022 年 1 月 26 日上报、8 月 2 日发布 `RUSTSEC-2022-0040`（`GHSA-9qxh-258v-666c`，`memory-corruption`，汇总 `owning-ref-rs#49/#61/#71/#77`） [[25]](https://rustsec.org/advisories/RUSTSEC-2022-0040.html)，纯安全代码调用公开 API 即可触发 UAF。
- **根因**：`OwningRef::map_with_owner`、`OwningRef::map`、`OwningRefMut::as_owner` 与 `OwningRefMut::as_owner_mut` 允许安全代码在派生引用存活期间重取所有者可变权限或借不严谨 `Deref` 引发重分配与释放导致 UAF；更深层地，将 `Box<T>` 与指向其内部的指针同置一结构并按值传递，直接违背新版 `rustc` 对 `Box` 发射 LLVM `noalias` 的独占假设 [[25]](https://rustsec.org/advisories/RUSTSEC-2022-0040.html)。
- **处置**：维护者失联，至今无修复版本（`no patched versions`）；RustSec 建议全面替换（`safer_owning_ref` 或重构为索引偏移）。
- **遗留与教训**：脱离 `Pin`/`UnsafePinned` 硬把 `Box` 与内部借用打包同存的设计会与 `noalias` 迎头相撞，CI 需硬拦截 `owning_ref`。

### 5.3 【公开事故】`pin-project-lite#100` 选项组合越界（2026-12）与 `pin-utils` 归档（2026-10～11）

- **时间与症状**：2026 年 12 月 1 日 `taiki-e/pin-project-lite#100`（原 `@skerkour` 报告）披露声明式宏错误允许 `#[project_replace = ...]` 与 `impl PinnedDrop` 同时编译通过 [[17]](https://github.com/taiki-e/pin-project-lite/issues/100)。此前 2026 年 10 月 1 日，`pin-utils` 在 `0.1.1` 后归档，RustSec 于 11 月 5 日发布 `RUSTSEC-2026-0441` [[26]](https://rustsec.org/advisories/RUSTSEC-2026-0441.html)。
- **根因**：`project_replace` 把非 `#[pin]` 字段按值移出并就地析构原 `#[pin]` 字段，与假定整个 `Self` 完整可读的 `PinnedDrop` 天然互斥；`__pin_project_constant` 宏分支漏检替换标识列表为空，放行了不健全组合 [[17]](https://github.com/taiki-e/pin-project-lite/issues/100)。
- **处置**：作者当日合并 commit `28b0bbd` 在 `PinnedDrop` 分支硬校验 `[]` 拒编并新增 UI 失败回归测试，次日（2026 年 12 月 2 日）发 `0.2.19` 并将受影响旧版（`0.2.18`/`0.2.17`/`0.2.16` 等）批量撤回 [[17]](https://github.com/taiki-e/pin-project-lite/issues/100)。
- **遗留与教训**：即便是零依赖高频基础设施宏，选项交叉处仍会漏防；需锁死 `pin-project-lite >= 0.2.19` 并清理归档 `pin-utils`。

![ouroboros 填充未初始化与 project_replace 越界剖面](assets/12-pin-project-self-referential/fig-08.svg)

### 5.4 【示意】手写自引用滑动窗口解析器漏加 `PhantomPinned` 致 `mem::swap` 悬垂推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/12.py` 复算得出）。

某解码器手写 `UnpinnedParser { data: [u8; 64], slice: NonNull<[u8]> }`（64 位布局 80 B、对齐 8 B），漏加 `_pin: PhantomPinned`，编译器自动推导为 `Unpin`：

1. 连接池在相邻槽位分配 Slot A（`0x7ffee0001000`）与 Slot B（`0x7ffee0001080`，跨距 128 B）；
2. Slot A 解析帧头后令 `slice` 指向自身 `data[8..24]`（偏移 `+8..+24`，长 16 B），绝对地址 `0x7ffee0001008`；
3. 上层轮转代码持有 `pin_a`/`pin_b: Pin<&mut UnpinnedParser>`，因 `Unpin` 成立，安全 Rust 直接放行 `std::mem::swap(&mut *pin_a, &mut *pin_b)`；
4. 交换把原 A 的 80 B 移到 `0x7ffee0001080`，其新载荷位于 `0x7ffee0001088`，而 `slice` 仍指向 `0x7ffee0001008`（漂移 128 B），跨会话读出 Slot B 字节，并在旧槽回收后触发 UAF。

补救极其直接：普通缓冲窗口换用 `IndexedWindow<u32>`（72 B，0 `unsafe`，`Unpin`）；底层刚需稳定地址则补齐 0 B `_pin: PhantomPinned` 并经 Miri 校验拒绝交换。

![自引用与 Pin 投影选型三问：能用索引就别碰裸指针](assets/12-pin-project-self-referential/fig-09.svg)

---

## 第 6 章 · Runbook：Pin、Projection 与自引用结构排障与 CI 门禁清单

- [ ] **拦截不健全自引用与旧版投影依赖**：发版核查 `Cargo.lock`，出现 `owning_ref`、`ouroboros < 0.16.0`、`self_cell < 1.0.2`、`pin-project-lite < 0.2.19` 或归档 `pin-utils`（阈值 = 0）即阻断合入。命令：`cargo audit --deny warnings && cargo tree -i owning_ref -i ouroboros -i pin-project-lite -i pin-utils`。事故：`RUSTSEC-2023-0042` [[24]](https://rustsec.org/advisories/RUSTSEC-2023-0042.html)、`RUSTSEC-2022-0040` [[25]](https://rustsec.org/advisories/RUSTSEC-2022-0040.html)、`pin-project-lite#100` [[17]](https://github.com/taiki-e/pin-project-lite/issues/100)、`RUSTSEC-2026-0441` [[26]](https://rustsec.org/advisories/RUSTSEC-2026-0441.html)。
- [ ] **清零业务侧手写 `Pin` 不安全投影**：非底层运行时代码出现手写 `Pin::new_unchecked`/`get_unchecked_mut`/`map_unchecked_mut` 计数阈值 = 0，统一换 `core::pin::pin!`（Rust 1.68+）与 `pin-project-lite`/`pin-project`；保留项逐条补齐四公理 `// SAFETY:` 证明。命令：`rg -n "(new_unchecked|get_unchecked_mut|map_unchecked|into_inner_unchecked)\(" src/`。机制：第 1.3 / 2.2 节 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。
- [ ] **核查自引用结构体 `PhantomPinned` 与初始化次序**：扫描含裸指针且配 `Pin` 的结构体，缺失 `PhantomPinned` 或含无条件 `impl Unpin` 阈值 = 0，确认自指针在 `Box::new` 后、`Box::into_pin` 前写入。命令：`rg -n "impl.*Unpin\s+for|PhantomPinned" src/`。事故：第 5.4 节 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。
- [ ] **阻断 `ManuallyDrop<T>` 与 `#[repr(packed)]` 结构化投影**：同类型同时出现 `repr(packed)` 与 `Pin` 投影、或对 `ManuallyDrop` 内部做 `map_unchecked_mut` 阈值 = 0，发现即拒审拆分。命令：`rg -n "repr\(packed|ManuallyDrop" src/`。机制：第 1.2 / 1.3 节 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)[[7]](https://doc.rust-lang.org/nomicon/other-reprs.html)。
- [ ] **严查闭包按值捕获后的 `Pin::new_unchecked` 逃逸**：`move ||` 内对捕获变量做 `Pin::new_unchecked(&mut var)` 计数阈值 = 0（闭包可移动导致违约），改为外层先 `let mut x = std::pin::pin!(x);` 再捕获 `Pin<&mut _>`。命令：`rg -n "move\s*\|.*Pin::new_unchecked" src/`。机制：第 1.2 节 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin.rs)。
- [ ] **收敛 `pin-project-lite` 与 `pin-project` 选型**：无 `syn`/`proc-macro2` 的库选 `pin-project-lite >= 0.2.19` 降编译耗时；已有过程宏链且需元组结构或 `UnsafeUnpin` 选 `pin-project`，同仓避免混用（混用数 ≤ 1）。命令：`cargo tree -p pin-project -p pin-project-lite -p syn`。机制：第 2.3 节 [[15]](https://github.com/taiki-e/pin-project-lite)[[16]](https://github.com/taiki-e/pin-project)。
- [ ] **治理循环内 `select!` 与 `!Unpin` 流编译报错**：`async_stream::stream!`/`try_stream!` 在循环外用 `std::pin::pin!(s)`（0 堆分配）或跨任务传 `Box::pin(s)`，防每次迭代重建状态机丢进度。命令：`cargo check --all-targets && rg -n "pin_mut!|tokio::pin!|std::pin::pin!" src/`。机制：第 4.2 / 4.3 节 [[13]](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)[[22]](https://without.boats/blog/three-problems-of-pinning/)。
- [ ] **消除热路径逐层 `Box::pin` 分配放大**：组合器单请求触发 > 2 次堆分配或分配速率 > 100,000 allocs/s 时，改用 `pin-project-lite` 内联组合并将堆固定收敛至最外层单次 `Box::pin` 或局部 `pin!`。命令：`rg -n "Box::pin\(" src/` 配 `dhat`/`heaptrack`，复算跑 `python3 calc/12.py`。机制：第 1.3 节 [[1]](https://doc.rust-lang.org/std/pin/index.html)。
- [ ] **夜间 CI 用 Miri 双别名模型验证自引用代码**：含自引用指针、`Pin::new_unchecked` 或 `ouroboros` 的模块在 CI 跑 Stacked 与 Tree Borrows，任意别名或未初始化填充告警（阈值 = 0）即阻断合入。命令：`MIRIFLAGS="-Zmiri-tree-borrows" cargo +nightly miri test && cargo +nightly miri test`。事故：`RUSTSEC-2023-0042` [[24]](https://rustsec.org/advisories/RUSTSEC-2023-0042.html)。
- [ ] **用 `cargo expand` 核查投影宏展开边界**：改动 `#[pin]`、`PinnedDrop` 或 `#[project(!Unpin)]` 后展开核对 `MustNotImplDrop`、`__assert_not_repr_packed` 与条件 `Unpin`（字段漏标 `#[pin]` 阈值 = 0）。命令：`cargo expand --lib <module_path>`。机制：第 2.2 节 [[15]](https://github.com/taiki-e/pin-project-lite)。
- [ ] **监控异步状态机与 `UnsafePinned` 布局膨胀**：高频 `Future`/`Stream` 体积 > 2 KiB 或 `Option<UnsafePinned<T>>` 因 niche 阻断致数组翻倍时拆分冷路径或单独装箱。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release 2>&1 | rg "print-type-size" | head -n 40`。机制：第 3.3 节 [[4]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/pin/unsafe_pinned.rs)。
- [ ] **核对 `UnixStream` 等 `AsyncRead` 包装层的 `Unpin` 传递**：仅含 `Unpin` 字段的封装保持自动 `impl Unpin` 以支持 `&mut` 直调 `.read().await`；含 `!Unpin` 状态机则经 `pin-project-lite` 暴露投影并注明需 `pin!`。命令：`cargo doc --no-deps` 检查自动特征表。机制：第 4.1 节 [[19]](https://docs.rs/tokio/latest/tokio/net/struct.UnixStream.html)。

---

## 延伸阅读

本书相邻篇目：

- [RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md)：`&mut T` 独占与 LLVM `mutable-noalias` 开关史。
- [RS-02｜所有权与借用｜生命周期、亚型与 variance 的编译期推理](./02-lifetimes-variance.md)：方差推理与 `self_cell`（`RUSTSEC-2023-0070`）自引用漏洞。
- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：`ManuallyDrop`、`drop_in_place` 与展开顺序。
- [RS-07｜类型与容器｜trait、coherence 与孤儿规则](./07-trait-coherence-orphan.md)：`#[fundamental]` 与 `Pin` 健全性补丁（`rust#66544`）。
- [RS-10｜语言机制｜async/await、Future 与 Pin](./10-async-pin-await.md) 与 [RS-11｜语言机制｜executor、Waker 与 reactor 的内部](./11-executor-waker-reactor.md)：`async fn` 状态机、`Waker` 与 reactor 唤醒。
- [RS-19｜内存与不安全｜裸指针、内存布局、MaybeUninit 与 Union](./19-unsafe-pointer-layout.md)：`MaybeUninit`、未初始化填充字节与 `#[repr(packed)]`。

兄弟书相关篇目：

- [Go 源码长卷 · GS-03 逃逸分析与栈堆分配](https://zyaochen.github.io/go-source-scroll/03-escape-analysis/) 与 [GS-19 栈管理与连续栈扩容](https://zyaochen.github.io/go-source-scroll/19-stack-management/)：对照 Go 运行时栈复制重写指针与 Rust 编译期 `Pin` 契约的分岔。
- [SRE-Runtime · 07 锁争用与伪共享](https://zyaochen.github.io/sre-runtime/07-lock-contention-false-sharing/) 与 [08 进程内背压与内存队列](https://zyaochen.github.io/sre-runtime/08-inprocess-backpressure-memory-queues/)：异步流背压与高并发内存治理。
- [SRE-System · 01 CPU 缓存硬件](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/)：对齐填充与连续内存局部性硬件代价。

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
