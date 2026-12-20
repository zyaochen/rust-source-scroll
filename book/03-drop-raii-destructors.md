# RS-03｜所有权与借用｜Drop、RAII 与析构顺序

> **一句话**：Rust 把确定性资源回收（RAII）拆成编译期与运行期两道机制——编译期借 `Drop` 特征、RFC 1857 稳定析构序、Dropck 存活约束与 MIR `ElaborateDrops` 双数据流把绝大多数清理静态展开为零开销直接调用，运行期仅对条件初始化路径在函数栈帧注入 1 B 布尔标记，并在 Edition 2024 收窄临时值寿命。
>
> 🎯 **这篇文档解决什么问题**：
> - 结构体同时持有 C FFI 句柄与底层上下文对象，仅将两行字段声明对调，程序退出时便在析构阶段触发 use-after-free；
> - `if let Some(v) = *lock.read().unwrap() { ... } else { let mut w = lock.write().unwrap(); ... }` 在 Rust 2021 下进入 `else` 分支立刻同线程死锁，切到 Edition 2024 后自然消失，而部分旧尾表达式又触发 `tail_expr_drop_order` 告警；
> - 容器在自定义清理中调用 `ptr::drop_in_place` 或使用 `ManuallyDrop<T>` 接管所有权，一旦某个元素的 `Drop::drop` 触发 panic，栈展开二次析构立刻引发 double-free（如标准库 `CVE-2021-31162`）；
> - 服务依靠 `BufWriter` 或 `File` 离开作用域自动 `Drop` 刷盘，磁盘写满（`ENOSPC`）时进程仍以退出码 0 结束，尾部数千字节审计记录静默丢失。
>
> 使用方式：第 1 章拆解 `Drop`、RFC 1857 析构序与 Edition 2024 临时作用域；第 2 章解剖 MIR `ElaborateDrops` 与栈上 Drop Flag；第 3 章剖析 `ManuallyDrop`、`DropGuard`、泄漏放大与 Dropck；第 4 章分析 panic 展开、Rust 1.71 递归 panic 及 IO/异步边界；第 5 章复盘标准库 `CVE-2021-31162`、`crossbeam`/`smallvec`/`lru` 公开事故与示意算例。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **析构顺序由 RFC 1857 锁定为「局部逆序、字段正序」，Edition 2024 收窄两类临时域**：`library/core/src/ops/drop.rs`（Rust 1.91.1）先调用 `Drop::drop(&mut self)` 再按声明正序递归释放字段，局部变量按声明逆序（LIFO）释放 [[19]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ops/drop.rs)[[10]](https://rust-lang.github.io/rfcs/1857-stabilize-drop-order.html)[[5]](https://doc.rust-lang.org/reference/destructors.html)。Rust 1.85（2025 年 2 月）发布的 Rust 2024 让 `if let` 判别式临时值在进 `else` 前析构，并让块尾表达式临时值先于块内局部变量析构 [[16]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)[[17]](https://doc.rust-lang.org/edition-guide/rust-2024/temporary-if-let-scope.html)[[18]](https://doc.rust-lang.org/edition-guide/rust-2024/temporary-tail-expr-scope.html)。
- **Drop Flag 自 Rust 1.13 起迁出结构体本体，静态路径零字节开销**：Rust 1.0 在实现 `Drop` 的类型内隐式注入 1 B 标记，使 8 B 句柄膨胀至 16 B（百万对象多占 7.63 MiB / +100.0%） [[2]](https://doc.rust-lang.org/nomicon/drop-flags.html)[[8]](https://rust-lang.github.io/rfcs/0320-nonzeroing-dynamic-drop.html)。Rust 1.12 默认启用 MIR、Rust 1.13 删除内联标记 [[12]](https://blog.rust-lang.org/2016/09/29/Rust-1.12/)[[13]](https://blog.rust-lang.org/2016/11/10/Rust-1.13/)；Rust 1.91.1 `elaborate_drops.rs` 借双数据流区分 `Dead`/`Static`/`Conditional`/`Open`，仅 `Conditional` 才向栈帧加 1 B `bool` [[22]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/elaborate_drops.rs)[[7]](https://rustc-dev-guide.rust-lang.org/mir/drop-elaboration.html)。
- **`ManuallyDrop<T>` 零成本保 niche，但析构含 `Box` 后移动仍为 UB**：Rust 1.20 稳定的 `ManuallyDrop<T>` 为 `#[repr(transparent)]`，较无 niche 类型的 `Option<T>` 可为 100 万个 8 B 句柄省 7.63 MiB（50.0%），且 `mem::forget(t)` 即 `let _ = ManuallyDrop::new(t);` [[14]](https://blog.rust-lang.org/2017/08/31/Rust-1.20/)[[20]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/manually_drop.rs)。但其不放宽 `Box` 的 `dereferenceable`/`noalias` 假设，需待 RFC 3336 `MaybeDangling` 落地 [[11]](https://rust-lang.github.io/rfcs/3336-maybe-dangling.html)。
- **泄漏安全公理与 Dropck 划定 `unsafe` 容器边界**：`Vec::drain` 先 `set_len(start)` 实施泄漏放大——`len=1000` 漏忘 `drain(100..200)` 消费 10 项后安全泄漏 890 项（89.0%）而不暴露空洞 [[4]](https://doc.rust-lang.org/nomicon/leaking.html)[[23]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/drain.rs)。泛型实现 `Drop` 时 Dropck 要求参数严格 outlive，`Vec`/`IntoIter` 需以 `#[may_dangle]` 配 `PhantomData<T>` [[3]](https://doc.rust-lang.org/nomicon/dropck.html)[[9]](https://rust-lang.github.io/rfcs/1327-dropck-param-eyepatch.html)。
- **析构期 Panic 是容器双释放与进程中止的头号诱因**：Rust 1.71 允许 `Drop` 内用 `catch_unwind` 截获二次 panic，但逃出析构边界或 panic hook 内再崩即 `process::abort()` [[15]](https://github.com/rust-lang/rust/releases/tag/1.71.0)[[24]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/panicking.rs)。`drop_in_place` 先于收缩/摘链执行已引发 `std`（`CVE-2021-31162`）、`smallvec`（`RUSTSEC-2018-0003`）、`crossbeam`（`RUSTSEC-2018-0009`）与 `lru`（`RUSTSEC-2026-0253`）等高危缺陷 [[26]](https://rustsec.org/advisories/CVE-2021-31162.html)[[27]](https://rustsec.org/advisories/RUSTSEC-2018-0003.html)[[28]](https://rustsec.org/advisories/RUSTSEC-2018-0009.html)[[29]](https://rustsec.org/advisories/RUSTSEC-2026-0253.html)。

沿着「结构、时序、成本、演进」四维，本篇落在所有权收尾层：剖析 `Drop`/`ManuallyDrop`/`DropGuard`/`ElaborateDrops` 结构，追踪 RFC 1857、Edition 2024 与栈展开时序，以 `calc/03.py` 复算字节、遍历折叠、泄漏放大与缓冲丢数成本，并串起 Rust 1.0 至 1.91.1 演进（阅读地图对照《Rust 语言圣经》[[6]](https://github.com/sunface/rust-course) 与 Rustonomicon [[1]](https://doc.rust-lang.org/nomicon/destructors.html)，细节以 Rust 1.91.1 源码核实）。边界：NLL 归 [RS-01](./01-ownership-borrow-nll.md)，variance 归 [RS-02](./02-lifetimes-variance.md)，Edition 全景归 [RS-04](./04-edition-2015-2018-2021-2024.md)，async 取消归 [RS-10](./10-async-pin-await.md)，`Mutex` 毒化与 `thread::scope` 归 [RS-13](./13-send-sync-mutex-channel.md)，`MaybeUninit`/`union` 归 [RS-19](./19-unsafe-pointer-layout.md)，Go `defer` 对照见 [GS-08](https://zyaochen.github.io/go-source-scroll/08-defer-panic-recover/)。

![Rust 析构四代演进：从内联标记到 2024 收窄](assets/03-drop-raii-destructors/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何调换结构体字段导致 FFI UAF，Edition 2024 改了哪些临时值寿命 | `Drop` + drop glue、RFC 1857、`if let`/尾表达式临时域收窄 | `rustc`、`cargo fix --edition` |
| 第 2 章 | 为何实现 `Drop` 不再撑大结构体，条件移动到底花多少字节 | RFC 320、MIR `ElaborateDrops` 四种 `DropStyle`、栈上 `bool` | `rustc --emit=mir`、`-Zprint-type-sizes` |
| 第 3 章 | `ManuallyDrop` 为何比 `Option` 省内存，含 `Box` 移动为何触发 UB | `#[repr(transparent)]`、`DropGuard`、泄漏放大、Dropck、`#[may_dangle]` | `miri`、`clippy` |
| 第 4 章 | `Drop` 里 panic 会怎样，为何 `BufWriter` 离开作用域会静默丢数 | `panic_count`、Rust 1.71 递归 panic、`InCleanup`、`BufWriter::drop` | `RUST_BACKTRACE=1`、`strace` |
| 第 5 章 | 标准库与主流 crate 踩过哪些析构双释放与死锁坑 | `CVE-2021-31162`、`crossbeam`/`smallvec`/`lru`、`if let` 与 `ENOSPC` | `cargo audit`、ASan、`miri` |
| 第 6 章 | 值班或评审遇到析构双释放、双重 panic 或静默丢数怎么查 | 12 项量化核查、静态门禁与 `DropBomb` 测试基线 | `cargo audit`、`clippy`、`miri` |

---

## 第 1 章 · `Drop` 特征、RAII 契约与稳定析构顺序（RFC 1857 与 Edition 2024）

Rust 把「资源获取即初始化（RAII，将资源生命周期绑定至值所有权的范式）」编入编译期类型系统，由编译器自动插桩析构调用，消除手工配对 `free`/`close` 遗漏。

### 1.1 `Drop::drop`、Drop Glue 与 `needs_drop` 编译期折叠

析构由用户可实现的 `Drop` 特征与编译器生成的析构胶水（drop glue）两层构成。在 Rust 1.91.1 的 `library/core/src/ops/drop.rs` 中，`Drop` 标记为 `#[lang = "drop"]`，并已为 Nightly `const_destruct`（`#133214`）挂上 `const trait` 声明 [[19]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ops/drop.rs)：

```rust
// library/core/src/ops/drop.rs & library/core/src/mem/mod.rs (Rust 1.91.1 节选)
#[lang = "drop"]
#[stable(feature = "rust1", since = "1.0.0")]
#[rustc_const_unstable(feature = "const_destruct", issue = "133214")]
pub const trait Drop { fn drop(&mut self); }

pub fn drop<T>(_x: T) {} // 移交所有权至空函数末尾触发正常析构

#[rustc_const_stable(feature = "const_mem_needs_drop", since = "1.36.0")]
pub const fn needs_drop<T: ?Sized>() -> bool { const { intrinsics::needs_drop::<T>() } }
```

四条底层规则锁死这套接口的边界 [[1]](https://doc.rust-lang.org/nomicon/destructors.html)[[5]](https://doc.rust-lang.org/reference/destructors.html)：

1. **禁止显式调 `x.drop()`（`E0040`）**：`Drop::drop` 仅借 `&mut self`，若允许直接调用，离开作用域时编译器还会二次析构。提前释放经由 `core::mem::drop(x)` 按值移交；对 `Copy` 类型调 `mem::drop` 只丢弃副本（`dropping_copy_types` lint 告警）。
2. **`Copy` 与 `Drop` 互斥**：浅拷贝副本各自析构必致双释放，编译器在 trait 检查期直接拒绝共存。
3. **两步析构协议**：销毁 `x: T` 时，编译器调用 `compiler/rustc_mir_transform/src/shim.rs` 中 `build_drop_shim` 生成的 `InstanceKind::DropGlue`（对应 `core::ptr::drop_in_place<T>`），先执行 `T::drop(&mut x)`，再无条件递归清理 `x` 的全部字段。
4. **`needs_drop::<T>()` 折叠无析构循环**：Rust 1.21 稳定（1.36 成 `const fn`）的 `needs_drop` 在 `compiler/rustc_ty_utils/src/needs_drop.rs` 中递归检查字段并跳过 `PhantomData`、`ManuallyDrop` 与 `[T; 0]`。稀疏容器用 `if mem::needs_drop::<T>()` 保护清理循环，使 `Copy` 值类型在编译期将 $`O(N)`$ 遍历折为 $`O(1)`$。

按 `calc/03.py` 以示意 2.0 ns/元素的遍历访问成本复算折叠收益：

| 元素规模 $`N`$ | `needs_drop() == false` 访问次数 | `needs_drop() == true` 访问次数 | 示意遍历耗时（2.0 ns/元素） |
|---|---:|---:|---:|
| 1,000 | 0 次 | 1,000 次 | 0.00 ms |
| 100,000 | 0 次 | 100,000 次 | 0.20 ms |
| 10,000,000 | 0 次 | 10,000,000 次 | 20.00 ms |

### 1.2 RFC 1857 稳定析构顺序与嵌套结构体追踪算例

Rust 1.0 曾把结构体字段析构顺序留作未指定细节。2017 年 7 月合并的 RFC 1857（`stable_drop_order`）指出：`rust-openssl` 等既有 FFI 封装已依赖 `rustc` 的声明正序，贸然反转为逆序会在升级编译器时静默制造悬垂释放，因此将现行实现正式写入规格 [[10]](https://rust-lang.github.io/rfcs/1857-stabilize-drop-order.html)[[5]](https://doc.rust-lang.org/reference/destructors.html)：

- **局部变量与参数**：同块内局部变量按声明逆序（LIFO）析构；多作用域退出由内向外；函数参数在函数体局部变量之后按参数列表逆序释放。
- **复合类型内部**：结构体字段、元组元素、枚举活跃变体字段按声明正序（FIFO）析构；数组/切片按索引 `0..N-1` 正序析构；类型自身 `Drop::drop` 先于全部字段执行。
- **构造中途退出与未指定角落**：结构体/元组构造表达式中途遇到 `break`/`return`/panic 时，已求值操作数尚未组装成结构体，按局部变量规则逆序（LIFO）释放；闭包按值捕获字段的析构顺序仍未纳入规格承诺；`union` 从不自动调用析构。

以一段含嵌套结构体与部分移动的程序对照 `calc/03.py` 验证 6 步确定性轨迹：

```rust
struct Leaf(&'static str);
impl Drop for Leaf { fn drop(&mut self) { println!("drop Leaf({})", self.0); } }
struct Pair { first: Leaf, second: Leaf } // 无自定义 Drop，允许部分移动
struct Wrapper { inner: Pair, tail: Leaf }
impl Drop for Wrapper { fn drop(&mut self) { println!("drop Wrapper"); } }

fn demo() {
    let a = Wrapper { inner: Pair { first: Leaf("a.1"), second: Leaf("a.2") }, tail: Leaf("a.tail") };
    let b = Pair { first: Leaf("b.1"), second: Leaf("b.2") };
    let c = b.first; // 部分移出 b.first，仅 b.second 存活
    let _ = (&a, &b.second, &c);
}
```

| 步序 | 析构目标 | MIR `DropStyle` | 触发规则（RFC 1857） |
|---:|---|---|---|
| 1 | `c`（`Leaf("b.1")`） | `Static` | 局部变量 LIFO：`c` 最后声明最先析构 |
| 2 | `b.second`（`Leaf("b.2")`） | `Open` | `b.first` 已移出（`Dead`），拆解仅析构 `b.second` |
| 3 | `a`（`Wrapper::drop`） | `Static` | 类型自身 `Drop::drop` 先于其字段运行 |
| 4 | `a.inner.first`（`Leaf("a.1")`） | `Static` | 结构体字段声明正序（FIFO，首字段） |
| 5 | `a.inner.second`（`Leaf("a.2")`） | `Static` | 结构体字段声明正序（FIFO，次字段） |
| 6 | `a.tail`（`Leaf("a.tail")`） | `Static` | 外层结构体字段声明正序（FIFO，尾字段） |

![RFC 1857 析构顺序：局部变量逆序而字段正序](assets/03-drop-raii-destructors/fig-02.svg)

因此封装 FFI 资源时，高层 `StreamHandle` 应声明在底层 `EngineCtx` 之前（与局部变量的建构逆序恰好相反）：调换两行即导致 `EngineCtx` 先释放底层内存，随后的 `StreamHandle::drop` 踩踏悬垂指针。

### 1.3 临时作用域与 Rust 2024 的两项收窄（`if let` 与尾表达式）

未绑定到具名变量的临时值（如 `lock.read().unwrap()`、`cell.borrow()` 产生的守卫）除在 `let` 语句触发临时生命周期延长外，活至最小包围临时作用域末尾 [[5]](https://doc.rust-lang.org/reference/destructors.html)。Rust 2021 下两类语法存在明显陷阱：其一，`if let Some(x) = *value.read().unwrap() { ... } else { let mut w = value.write().unwrap(); ... }` 的临时读锁延活至整个 `if let ... else` 结束，进入 `else` 申请写锁即同线程自锁 [[17]](https://doc.rust-lang.org/edition-guide/rust-2024/temporary-if-let-scope.html)；其二，`fn f() -> usize { let c = RefCell::new(".."); c.borrow().len() }` 的尾表达式临时 `Ref` 晚于局部 `c` 析构，直接触发 `E0597` 编译失败 [[18]](https://doc.rust-lang.org/edition-guide/rust-2024/temporary-tail-expr-scope.html)。

Rust 1.85（2025 年 2 月 20 日）稳定的 Rust 2024 Edition 同步收窄这两类作用域 [[16]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)：

- **`if let` 临时域收窄**：判别式临时值在进入 `else` 块前立即析构（`match` 判别式维持旧语义）。迁移工具 `cargo fix --edition` 借 `if_let_rescope` 保守改写为 `match` 以维持旧行为，开发者复核后再切回 `if let` 即可彻底消除跨 `else` 持锁死锁 [[17]](https://doc.rust-lang.org/edition-guide/rust-2024/temporary-if-let-scope.html)。
- **尾表达式临时域收窄**：块、函数与闭包尾表达式临时值在求值完毕后立即析构，早于块内局部变量，使 `c.borrow().len()` 直接通过编译。Rust 1.91.1 的 `compiler/rustc_mir_transform/src/lint_tail_expr_drop_order.rs` 提供 `tail_expr_drop_order` 诊断，结合 `MaybeInitializedPlaces` 与 `has_significant_drop_raw` 精准定位存在自定义析构副作用的尾表达式供迁移复核 [[18]](https://doc.rust-lang.org/edition-guide/rust-2024/temporary-tail-expr-scope.html)。

![Edition 2024 收窄 if let 与尾表达式临时域](assets/03-drop-raii-destructors/fig-03.svg)

---

## 第 2 章 · MIR Drop Elaboration 与栈上 Drop Flag 实现（RFC 320）

Rust 允许在分支中条件性地初始化、移出或覆盖具名变量。编译器借助 MIR 阶段的 Drop Elaboration（析构细化）在不改动类型布局的前提下保证每个已初始化值恰被析构一次。

### 2.1 从 Rust 1.0 内联隐藏字段到 RFC 320 栈上 Drop Flag

Rust 1.0 时代编译器从 AST 直接生成 LLVM IR，缺乏控制流数据流分析，只能给每个实现 `Drop` 的类型隐式塞入 1 B 内联标记（inline drop flag），并在移动/析构时向内存写入哨兵字节 [[2]](https://doc.rust-lang.org/nomicon/drop-flags.html)[[8]](https://rust-lang.github.io/rfcs/0320-nonzeroing-dynamic-drop.html)。受对齐约束，8 B 指针句柄膨胀至 16 B、4 B 文件描述符膨胀至 8 B、连零大小类型（ZST）也膨胀成 1 B，同时破坏 `#[repr(C)]` FFI 布局并干扰 LLVM 优化。

RFC 320（2014 年 9 月）提出非置零动态析构，将标记迁出值本体并取消移动置零 [[8]](https://rust-lang.github.io/rfcs/0320-nonzeroing-dynamic-drop.html)。Rust 1.12（2016 年 9 月）默认启用 MIR 后端 [[12]](https://blog.rust-lang.org/2016/09/29/Rust-1.12/)；Rust 1.13（2016 年 11 月）移除旧 AST 后端并彻底删除全部内联 drop flag，改为仅在需要动态判定的函数栈帧分配局部标记 [[13]](https://blog.rust-lang.org/2016/11/10/Rust-1.13/)。由 `calc/03.py` 精确复算典型类型在 Rust 1.0、Rust 1.13–1.91 及封装下的布局：

| 类型示例 | Rust 1.0（内联 flag） | Rust 1.13–1.91（栈标记） | Rust 1.0 膨胀 | `Option<T>` | `ManuallyDrop<T>` |
|---|---:|---:|---:|---:|---:|
| `ZstGuard`（`impl Drop`） | 1 B | 0 B | 0 B → 1 B | 1 B | 0 B |
| `TinyDrop(u8)` | 2 B | 1 B | +100.0% | 2 B | 1 B |
| `FdHandle(i32)` | 8 B | 4 B | +100.0% | 8 B | 4 B |
| `PtrHandle(usize)` | 16 B | 8 B | +100.0% | 16 B | 8 B |
| `NonNullHandle(NonNull<u8>)` | 16 B | 8 B | +100.0% | 8 B（niche） | 8 B（保 niche） |
| `Vec<u8>`（ptr, cap, len） | 32 B | 24 B | +33.3% | 24 B（niche） | 24 B（保 niche） |

放大至 100 万元素数组（`calc/03.py` 复算）：`PtrHandle(usize)` 从 15.26 MiB 压至 7.63 MiB（省 7.63 MiB / 50.0%）；`FdHandle(i32)` 从 7.63 MiB 压至 3.81 MiB（省 50.0%）；`Vec<u8>` 头部数组从 30.52 MiB 压至 22.89 MiB（省 7.63 MiB / 25.0%）。

对于实现 `Drop` 的零大小类型（如 `ZstGuard`），Rust 1.13+ 保持 `size_of == 0 B`：直线代码零栈槽直接调用析构；仅在条件分支无法静态判定时才在函数栈帧分配 1 B `bool`，绝不撑大类型本体。在集合层面，`library/alloc/src/vec/drain.rs` 第 203–213 行用 `if T::IS_ZST` 分支跳过字节搬移，直接借长度调整与 `truncate` 精确触发对应次数的 ZST 析构 [[23]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/drain.rs)。

![内联 Drop Flag、栈上标记与 ManuallyDrop 字节剖面](assets/03-drop-raii-destructors/fig-05.svg)

### 2.2 `ElaborateDrops` Pass：双数据流分析与四种 `DropStyle`

初始 MIR 会在所有作用域出口保守插入 `TerminatorKind::Drop`。Rust 1.91.1 的 `compiler/rustc_mir_transform/src/elaborate_drops.rs` 负责将其细化为精确控制流 [[7]](https://rustc-dev-guide.rust-lang.org/mir/drop-elaboration.html)[[22]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/elaborate_drops.rs)：

```rust
// compiler/rustc_mir_transform/src/elaborate_drops.rs (Rust 1.91.1 精简)
let move_data = MoveData::gather_moves(body, tcx, |ty| ty.needs_drop(tcx, typing_env));
let mut inits = MaybeInitializedPlaces::new(tcx, body, &env.move_data)
    .exclude_inactive_in_otherwise().skipping_unreachable_unwind()
    .iterate_to_fixpoint(tcx, body, Some("elaborate_drops")).into_results_cursor(body);
let dead_unwinds = compute_dead_unwinds(body, &mut inits);
let uninits = MaybeUninitializedPlaces::new(tcx, body, &env.move_data)
    .include_inactive_in_otherwise().mark_inactive_variants_as_uninit()
    .skipping_unreachable_unwind(dead_unwinds)
    .iterate_to_fixpoint(tcx, body, Some("elaborate_drops")).into_results_cursor(body);

match (maybe_init, maybe_uninit, multipart) {
    (false, _, _)       => DropStyle::Dead,        // 必未初始化：改为 Goto
    (true, false, _)    => DropStyle::Static,      // 必已初始化：直接调 drop glue
    (true, true, false) => DropStyle::Conditional, // 整值分支依赖：栈帧注入 1 B bool
    (true, true, true)  => DropStyle::Open,        // 部分移动：拆解到子字段递归判定
}
```

流水线分四步收敛：先用 `needs_drop()` 过滤无析构类型跳过追踪；再跑 `MaybeInitializedPlaces` 与 `MaybeUninitializedPlaces` 双不动点数据流，并经 `compute_dead_unwinds` 剪除不可达展开边；随后按四态落盘——`Dead` 与 `Static` 均为零栈标记，`Conditional` 由 `patch.new_temp(self.tcx.types.bool, span)` 注入 1 B 局部栈槽并在初始化/移出点翻转，`Open` 对无自定义 `Drop` 的结构体/枚举逐字段递归拆解；最后交由 `post_drop_elaboration` 检查 `const fn` 中存活 `Drop` 的常量合法性，避免对已移出 `Dead` 路径误报 [[7]](https://rustc-dev-guide.rust-lang.org/mir/drop-elaboration.html)。把条件初始化收拢进分支内部块即可把 `Conditional` 降回 `Static`，彻底省去 1 B 栈槽与分支判断。

![MIR Drop Elaboration 四种 DropStyle 状态机](assets/03-drop-raii-destructors/fig-04.svg)

---

## 第 3 章 · `ManuallyDrop`、`mem::forget`、`DropGuard` 与 Dropck 边界

底层容器、FFI 包装与 `union` 往往需要显式介入析构时机；标准库用 `ManuallyDrop`、`DropGuard`、泄漏放大与 Dropck 划定了安全与 `unsafe` 的交界线。

### 3.1 `ManuallyDrop<T>`、`Option<T>` 与 `core::mem::DropGuard` 的零成本接管

早期要在 `Drop::drop(&mut self)` 中按值移出字段只能套 `Option<T>` 调 `take()` [[1]](https://doc.rust-lang.org/nomicon/destructors.html)。无 niche 类型（如 `PtrHandle(usize)`）套 `Option` 会从 8 B 膨胀至 16 B（百万实例多占 7.63 MiB / +100.0%，`calc/03.py` 复算）。Rust 1.20（2017 年 8 月）稳定了 `core::mem::ManuallyDrop<T>`（1.32 `new`/`into_inner` 成 `const fn`，1.42 稳定 `take`） [[14]](https://blog.rust-lang.org/2017/08/31/Rust-1.20/)[[20]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/manually_drop.rs)：

```rust
// library/core/src/mem/manually_drop.rs & drop_guard.rs (Rust 1.91.1 节选)
#[lang = "manually_drop"] #[repr(transparent)]
pub struct ManuallyDrop<T: ?Sized> { value: T }
pub const fn forget<T>(t: T) { let _ = ManuallyDrop::new(t); }

#[unstable(feature = "drop_guard", issue = "144426")]
pub struct DropGuard<T, F: FnOnce(T)> { inner: ManuallyDrop<T>, f: ManuallyDrop<F> }
```

`ManuallyDrop<T>` 兼具三项优势与两道红线：其一，`#[repr(transparent)]` 零空间开销且保留 niche（`Option<ManuallyDrop<NonNull<u8>>>` 仍为 8 B），也是 `union` 容纳非 `Copy` 字段的唯一通道；其二，相比先拆裸指针后调 `mem::forget` 留出中间 panic 双释放窗，前置 `ManuallyDrop::new(v)` 提前关闭析构，宁可泄漏也绝不双释放 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/manually_drop.rs)；其三，Rust 1.91.1 在 `library/core/src/mem/drop_guard.rs` 推进 Nightly `DropGuard<T, F>`（`#144426`），其 `into_inner` 先以 `ManuallyDrop::new(guard)` 屏蔽外层回调，再 `take(&mut guard.inner)` 置入局部槽，最后 `drop(&mut guard.f)`，确保即便释放闭包时 panic 也能正常析构返回值 [[21]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/drop_guard.rs)。

两道红线尤为关键：第一，`ManuallyDrop<T>` 不放松位有效性假设——对 `ManuallyDrop<Box<i32>>` 执行 `ManuallyDrop::drop` 后再按值移动会违背 `Box` 的 `dereferenceable`/`noalias` 断言而触发 UB（`unsafe-code-guidelines#245`），在 RFC 3336 `MaybeDangling` 稳定前，在 `Drop` 之外手动释放泛型成员的结构体应改用 `MaybeUninit<T>` [[11]](https://rust-lang.github.io/rfcs/3336-maybe-dangling.html)（详见 [RS-19](./19-unsafe-pointer-layout.md)）；第二，含已手动析构 `ManuallyDrop` 字段的公开类型不可盲目 `#[derive(Debug, Clone, PartialEq)]`，否则安全 API 将直接读取僵尸内存。

### 3.2 泄漏安全公理与 `Vec::drain` 的泄漏放大（Leak Amplification）

[RS-13](./13-send-sync-mutex-channel.md) 第 1.3 节已复盘 `thread::scoped` 事故与 RFC 1066：`mem::forget` 是安全函数，`Rc` 环同样能永久跳过析构，因此 `unsafe` 代码不可依赖 `Drop` 必运行维系内存安全 [[4]](https://doc.rust-lang.org/nomicon/leaking.html)。

面对 `Vec::drain` 这类暂时掏空容器一段区间的代理，Rust 1.91.1 在 `library/alloc/src/vec/mod.rs`（第 2840 行）与 `drain.rs`（第 174–239 行）采用「泄漏放大 + 局部 `DropGuard`」双保险 [[23]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/drain.rs)：创建 `Drain` 时先执行 `self.set_len(start)` 立刻截断可见长度；析构 `Drain::drop` 时先 `mem::take(&mut self.iter)` 并挂载局部 `DropGuard(self)`，随后对未消费区间调用 `ptr::drop_in_place(to_drop)`，最后由 `DropGuard::drop` 用 `ptr::copy` 把尾部元素搬回并恢复 `set_len(start + tail_len)`。按 `calc/03.py` 复算 `len = 1,000`、`drain(100..200)` 消费 10 项后调用 `mem::forget(drain)`：原 `Vec` 安全保留前 100 项，10 项已消费释放，区间剩余 90 项与尾部 800 项共 890 项（89.0%）被安全泄漏，零未初始化内存暴露；正常或 `drop_in_place` 触发 panic 时，`DropGuard` 仍能完整搬回尾部 800 项。

### 3.3 Drop Check（Dropck）、`PhantomData<T>` 与 `#[may_dangle]`

普通借用只要求包容性 `'a: 'b`，但自定义 `Drop::drop(&mut self)` 可在销毁时刻访问字段。Rustonomicon 与 `core/src/ops/drop.rs` 经典反例显示：`World<'a> { inspector: Option<Inspector<'a>>, days: Box<u8> }` 一旦为 `Inspector<'a>` 实现 `Drop`（哪怕函数体为空），编译器立刻以 `E0597` 拒绝 `Inspector(&world.days)`——Dropck 强制实现 `Drop` 的泛型类型，其全部类型与生命周期参数严格活得比自己长 [[3]](https://doc.rust-lang.org/nomicon/dropck.html)[[19]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ops/drop.rs)。

在 Rust 1.91.1 `compiler/rustc_traits/src/dropck_outlives.rs` 中，`adt_dtorck_constraint` 跳过 `ManuallyDrop`、收集 `PhantomData<T>` 内的 `T`，并为含自定义 `Drop` 的 ADT 附加全部泛型参数存活约束。为免误伤 `Vec<&'a str>` 等不读取 `T` 内容的容器，RFC 1327 引入 Nightly `#[may_dangle]`（`dropck_eyepatch`，`#34761`） [[9]](https://rust-lang.github.io/rfcs/1327-dropck-param-eyepatch.html)。Rust 1.91.1 `library/alloc/src/vec/into_iter.rs` 第 486 行即写为：

```rust
// library/alloc/src/vec/into_iter.rs (Rust 1.91.1 精简)
unsafe impl<#[may_dangle] T, A: Allocator> Drop for IntoIter<T, A> {
    fn drop(&mut self) {
        struct DropGuard<'a, T, A: Allocator>(&'a mut IntoIter<T, A>);
        impl<T, A: Allocator> Drop for DropGuard<'_, T, A> {
            fn drop(&mut self) {
                unsafe {
                    let alloc = ManuallyDrop::take(&mut self.0.alloc);
                    let _ = RawVec::from_nonnull_in(self.0.buf, self.0.cap, alloc);
                }
            }
        }
        let guard = DropGuard(self);
        unsafe { ptr::drop_in_place(guard.0.as_raw_mut_slice()); }
    }
}
```

这里暗含强制配对：`#[may_dangle]` 豁免了外层容器对无 `Drop` 引用的限制，但容器通过裸指针 `NonNull<T>` 调用 `drop_in_place` 会真正运行 `T` 自身析构，因此结构体里还要保留 `PhantomData<T>` 向 dropck 声明逻辑拥有 `T`——否则当 `T` 为带 `Drop` 的短命引用类型时将漏检并酿成 UAF。

![Dropck 严格存活边界与 PhantomData/may_dangle](assets/03-drop-raii-destructors/fig-06.svg)

---

## 第 4 章 · Panic 展开、双重 Panic 与异步/IO RAII 的边界

析构函数不仅运行在正常退出点，也承担栈展开清理；当清理本身 panic、需要上报 I/O 错误或跨越 `.await` 时，纯 RAII 会触及明确边界。

### 4.1 栈展开、Rust 1.71 递归 Panic 重构与 `panic = "abort"`

默认 `panic = "unwind"` 模式下，MIR 为可展开调用与 `Drop` 生成 `UnwindAction::Cleanup(bb)` 链，经 DWARF `.eh_frame`/SEH 索引实现无 panic 路径零指令开销；清理块内部的 `Drop` 则在 `elaborate_drop.rs` 中标记为 `Unwind::InCleanup`，落为 `UnwindAction::Terminate(UnwindTerminateReason::InCleanup)` [[22]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/elaborate_drops.rs)。Rust 1.91.1 的 `library/std/src/panicking.rs` 第 796–860 行在 `panic_with_hook` 中借 `panic_count::increase(true)` 裁决中止时机 [[24]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/panicking.rs)：

```rust
// library/std/src/panicking.rs (Rust 1.91.1 精简)
let must_abort = panic_count::increase(true);
if let Some(must_abort) = must_abort {
    /* PanicInHook 或 AlwaysAbort -> 直接打印并 process::abort() */
    crate::process::abort();
}
/* 运行默认或自定义 panic hook */
panic_count::finished_panic_hook();
if !can_unwind { // 逃出 Drop 清理块或穿越 extern "C" 等 nounwind 边界
    rtprintpanic!("thread caused non-unwinding panic. aborting.\n");
    crate::process::abort();
}
```

这里需校正一处常见版本误传：重构递归 panic 语义的是 Rust 1.71（2023 年 7 月 13 日），并非 Rust 1.77 [[15]](https://github.com/rust-lang/rust/releases/tag/1.71.0)。自 Rust 1.71 起，展开期间 `Drop` 内部触发的二次 panic 只要在逃出该 `Drop::drop` 之前被 `std::panic::catch_unwind` 截获，外层展开便可安全继续；一旦逃出析构边界（`!can_unwind`）或在 panic hook 内部发生递归 panic（`MustAbort::PanicInHook`），进程立刻收到 `SIGABRT` 中止。若编译选项开启 `panic = "abort"`（或调用 `process::exit`），编译器彻底剥离 landing pad 与 `Cleanup` 表以缩减体积，代价是 panic 时栈上所有 `Drop` 均不运行，跨进程文件锁、共享内存与远端租约失去自动释放机会。

![六种 Rust 析构控制机制在布局与展开安全上的对照](assets/03-drop-raii-destructors/fig-07.svg)

### 4.2 RAII 在 I/O 刷新、错误传播与异步取消中的失效边界

`Drop::drop(&mut self)` 返回 `()` 且为同步函数，带来三类工程边界：

1. **有状态 I/O 错误被静默吞掉**：Rust 1.91.1 `library/std/src/io/buffered/bufwriter.rs` 第 673–680 行在 `BufWriter::drop` 中写的是 `if !self.panicked { let _r = self.flush_buf(); }` [[25]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/io/buffered/bufwriter.rs)。因为析构既不能返回 `io::Result` 也不宜 panic，磁盘满（`ENOSPC`）或 NFS 写回失败会被静默忽略；`File::drop` 忽略 `close(2)` 返回值同理。持久化写路径需在退出作用域前显式执行 `flush()?` / `into_inner()?.sync_all()?`。
2. **异步取消与实验中的 `AsyncDrop`**：`tokio::select!` 或 `timeout` 取消任务时，`Future` 在挂起点被同步 `Drop`。Rust 1.91.1 源码树虽已出现实验性的 `AsyncDropInPlace` 脚手架，稳定版尚无异步析构；异步连接或事务只能把 `Drop` 用作同步标脏/投递后台清理通道（详见 [RS-10](./10-async-pin-await.md)）。
3. **与 Go `defer` 对照**：Go `defer` 绑定函数作用域，支持改写命名返回值与 `recover()`（见《Go 源码长卷》[GS-08](https://zyaochen.github.io/go-source-scroll/08-defer-panic-recover/)）；Rust `Drop` 绑定值所有权与词法块，随值 move 迁移并在编译期静态展开，零链表分配但无法直接向调用方返回错误。

---

## 第 5 章 · 典型故障与公开事故：析构 Panic 双释放与作用域死锁

RustSec 历年内存破坏通告反复指向同一根因：容器手动管理内存时若把可能 panic 的 `ptr::drop_in_place` 排在长度收缩或指针摘链之前，单次元素析构 panic 便会在栈展开阶段制造 double-free 与 UAF。

### 5.1 【公开事故】Rust 标准库 `Vec::from_iter` 析构 Panic 双释放（`CVE-2021-31162`，2021-03～05）

- **时间与症状**：2021 年 3 月 28 日上报 `rust-lang/rust#83618`（分配 `CVE-2021-31162`，CVSS 9.8 Critical，RustSec 2021 年 7 月 6 日收录），仅用 `#![forbid(unsafe_code)]` 纯安全代码即在 `rustc 1.51.0` 上触发 `Vec::from_iter` 双重释放崩溃，影响 Rust 1.48.0–1.51.0 [[26]](https://rustsec.org/advisories/CVE-2021-31162.html)。
- **根因**：Rust 1.48 引入的 `Vec::from_iter` 原地收集特化在丢弃源 `IntoIter` 剩余元素时，于更新边界指针前直接调用 `ptr::drop_in_place`。一旦某元素 `Drop` 触发 panic，栈展开沿 `IntoIter::drop` 再次进入同一内存区间重复析构，引发堆分配器 double-free。
- **处置**：PR `#83629` 修正状态失效与析构顺序并随 Rust 1.52.0 发布 [[26]](https://rustsec.org/advisories/CVE-2021-31162.html)。Rust 1.91.1 在 `library/alloc/src/vec/in_place_drop.rs` 中改用 `InPlaceDrop` 与 `InPlaceDstDataSrcBufDrop` 两个专用守卫明确切分源/目标区间归属。
- **遗留与教训**：任何触碰 `ptr::drop_in_place` 的原地复用优化都应先收缩可见边界再运行泛型析构，不可假定 `T::drop` 不 panic。

### 5.2 【公开事故】`crossbeam` 漏用 `ManuallyDrop`（`RUSTSEC-2018-0009`）与 `smallvec` 展开双释放（`RUSTSEC-2018-0003`）

- **时间与症状**：2018 年 7 月 19 日上报 `smallvec` `RUSTSEC-2018-0003`（`CVE-2018-20991`，CVSS 9.8，影响 `>= 0.3.2, < 0.6.3`） [[27]](https://rustsec.org/advisories/RUSTSEC-2018-0003.html)；2018 年 12 月 9 日上报 `crossbeam` `RUSTSEC-2018-0009`（`CVE-2018-20996`，CVSS 9.8，影响 `0.4.0`） [[28]](https://rustsec.org/advisories/RUSTSEC-2018-0009.html)。
- **根因**：`crossbeam` 的 `MsQueue`/`SegQueue` 弹出元素后未将节点槽位包进 `ManuallyDrop<T>`，导致 epoch 回收器释放节点时自动 drop glue 二次调用元素析构；`smallvec` 的 `SmallVec::insert_many` 在迭代搬移期间向量长度处于不一致状态，`Iterator::next` 触发 panic 时栈展开对同值两份副本各跑一次 `Drop`。
- **处置**：`crossbeam >= 0.4.1` 将队列槽位统一包入 `ManuallyDrop<T>` 切断自动析构；`smallvec >= 0.6.3`（并反向移植至 `^0.3.4`/`^0.4.5`/`^0.5.1`）延迟更新长度，采用泄漏放大原则——迭代器 panic 时宁泄漏部分元素也绝不双释放。
- **遗留与教训**：逻辑移出但物理槽位尚存的结构一律用 `ManuallyDrop`/`MaybeUninit` 剥离自动 drop glue；搬移过程中容器长度只能覆盖无重复副本的安全子集。

### 5.3 【公开事故】`lru` 缓存 `LruCache::pop()` 键析构 Panic 致 UAF/双释放（`RUSTSEC-2026-0253`，2026-05～08）

- **时间与症状**：2026 年 5 月 12 日上报 `jeromefroe/lru-rs#238`，2026 年 8 月 11 日发布 `RUSTSEC-2026-0253`，`LruCache::pop()` 在存储键 `Drop` 触发 panic 时制造堆 UAF（CWE-416）与潜在 double-free（CWE-415） [[29]](https://rustsec.org/advisories/RUSTSEC-2026-0253.html)。
- **根因**：`LruCache` 同时维护哈希表与侵入式双向链表。修复前的 `pop()` 先销毁并释放哈希表节点，再调 `self.detach()` 从双向链表摘除；当键析构 panic 跳过 `detach()` 后，已释放节点的裸指针残留在链表中，后续缓存插入触发淘汰即向已释放内存执行写入。
- **处置**：`lru >= 0.18.2` 合并 PR `#238`，将 `detach()` 摘链前移至任何用户类型 `Drop` 执行之前，维持双索引结构在异常展开下的不变量。
- **遗留与教训**：多索引侵入式容器需在触发任意泛型 `K`/`V` 析构前先完成全部指针摘链，否则经 `catch_unwind` 恢复后的后续操作将踩踏悬垂节点。

![Drop Panic 触发容器双释放与先改不变量修复](assets/03-drop-raii-destructors/fig-08.svg)

### 5.4 【示意】`if let` 临时读锁跨 `else` 死锁与 `BufWriter` 静默丢数据推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/03.py` 复算得出）。

- **场景 A（Rust 2021 `if let` 读锁自锁）**：热加载模块在 Rust 2021 下写出：

```rust
fn get_or_reload(cache: &std::sync::RwLock<Option<String>>) -> String {
    if let Some(val) = cache.read().unwrap().as_ref() {
        val.clone()
    } else {
        // Rust 2021 下判别式临时 RwLockReadGuard 仍存活至此行，write() 立即自锁
        let mut guard = cache.write().unwrap();
        *guard = Some(String::from("reloaded"));
        guard.as_ref().unwrap().clone()
    }
}
```

  预热命中时始终走 `then` 分支，首次缓存未命中进入 `else` 即同线程自锁。切至 Rust 1.85+ 的 Edition 2024 后临时读锁在进入 `else` 前析构，死锁根除；停留在 Rust 2021 时则需在 `if` 前提取 `let hit = cache.read().unwrap().clone();` 显式缩窄作用域。

- **场景 B（`BufWriter::drop` 吞掉 `ENOSPC` 尾部丢数）**：离线审计任务用默认 `BufWriter::new(file)`（Rust 1.91.1 `DEFAULT_BUF_SIZE = 8,192 B`）经 `write_all` 写入 250,000 条 100 B 记录（总计 25,000,000 B / 23.84 MiB），未显式 `flush()` 直接靠 `Drop` 退出。按 `bufwriter.rs` `write_all_cold` 逻辑（`buf.len() > spare_capacity()` 才刷盘），每 81 条填满 8,100 B 刷盘一次，共完成 3,086 次刷盘（24,996,600 B），缓冲区尾部残留最后 34 条（3,400 B，占 0.014%）。若此时挂载盘满返回 `ENOSPC`，`BufWriter::drop` 内 `let _r = self.flush_buf();` 吞掉错误使进程返回退出码 0，3,400 B 尾部审计记录无声丢失。在循环末尾补上 `writer.flush()?;`（或 `into_inner()?.sync_all()?;`）即可将错误拉回主控流。

![Rust 析构与资源释放选型三问：先看错误与异步](assets/03-drop-raii-destructors/fig-09.svg)

---

## 第 6 章 · Runbook：析构顺序、Panic 安全与 RAII 排障核查清单

- [ ] **拦截依赖树中已知 Drop-panic 与 `ManuallyDrop` 漏洞**：检测 `rustc` 处于 `1.48.0–1.51.0`、`smallvec < 0.6.3`、`crossbeam < 0.4.1`、`lru < 0.18.2` 或任意 `RUSTSEC` 内存破坏通告（阈值 = 0），阻断发版并升级。命令：`cargo audit --deny warnings && cargo tree -p smallvec -p crossbeam -p lru`。事故：`CVE-2021-31162` [[26]](https://rustsec.org/advisories/CVE-2021-31162.html)、`RUSTSEC-2018-0003` [[27]](https://rustsec.org/advisories/RUSTSEC-2018-0003.html)、`RUSTSEC-2018-0009` [[28]](https://rustsec.org/advisories/RUSTSEC-2018-0009.html)、`RUSTSEC-2026-0253` [[29]](https://rustsec.org/advisories/RUSTSEC-2026-0253.html)。
- [ ] **启用 Edition 2024 临时作用域迁移检查**：升 Rust 1.85+ / Edition 2024 前审阅全部 `if_let_rescope` 与 `tail_expr_drop_order` 告警（未复核阈值 = 0），重点核对锁释放与日志时序。命令：`cargo clippy --all-targets -- -W rust-2024-compatibility -W tail-expr-drop-order`。机制：第 1.3 节 [[17]](https://doc.rust-lang.org/edition-guide/rust-2024/temporary-if-let-scope.html)[[18]](https://doc.rust-lang.org/edition-guide/rust-2024/temporary-tail-expr-scope.html)。
- [ ] **排查 Rust 2021 下 `if let` / `while let` 跨分支持锁**：扫描判别式含 `.lock()`/`.read()`/`.write()`/`.borrow()` 的条件块，若 `else` 分支再取同锁（允许数 = 0），提炼临时变量或升 Edition 2024。命令：`rg -n "(if|while)\s+let.*\.(lock|read|write|borrow)" src/`。事故：第 5.4 节场景 A。
- [ ] **审计全部 `ptr::drop_in_place` 的不变量更新次序**：逐处核查 `drop_in_place` 前是否已完成 `set_len` / 摘链 / 挂载 `DropGuard`（倒序违规阈值 = 0）。命令：`rg -n "drop_in_place\(" src/`。事故：`CVE-2021-31162` [[26]](https://rustsec.org/advisories/CVE-2021-31162.html)、`RUSTSEC-2026-0253` [[29]](https://rustsec.org/advisories/RUSTSEC-2026-0253.html)。
- [ ] **审计 `ManuallyDrop` 裸释放与 `Box`/派生 trait 组合**：核查 `ManuallyDrop::drop`/`take` 调用点，确认无含 `Box` 释放后再移动或盲目 `#[derive(Debug, Clone)]`（缺 `// SAFETY:` 证明阈值 = 0）。命令：`rg -n "ManuallyDrop::(drop|take)" src/`。机制：第 3.1 节 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/manually_drop.rs)[[11]](https://rust-lang.github.io/rfcs/3336-maybe-dangling.html)。
- [ ] **为自定义容器补齐 `DropBomb` 单测并跑 Miri**：构造第 $`k`$ 个元素 `Drop` 触发 `panic!()` 的 `catch_unwind` 压测，夜间 CI 跑 Miri 检出 UB（报错阈值 = 0）。命令：`cargo +nightly miri test -- drop_panic`。事故：`smallvec` [[27]](https://rustsec.org/advisories/RUSTSEC-2018-0003.html)、`lru` [[29]](https://rustsec.org/advisories/RUSTSEC-2026-0253.html)。
- [ ] **清查 `impl Drop` 内部硬 panic 点防双重 panic 中止**：扫描 `impl.*Drop` 内未被 `catch_unwind` 保护的 `.unwrap()`/`.expect()`/`panic!()`（阈值 = 0）；日志现 `non-unwinding panic. aborting.` 即定位该析构帧。命令：`rg -n -A 25 "impl.*Drop for" src/ | rg "unwrap\(|expect\(|panic!\("`。机制：第 4.1 节 [[15]](https://github.com/rust-lang/rust/releases/tag/1.71.0)[[24]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/panicking.rs)。
- [ ] **核查关键 `BufWriter` / `File` 路径是否显式 `flush` 与 `sync_all`**：审计持久化写路径，确保退出前显式 `flush()?` / `into_inner()?.sync_all()?`（靠 `Drop` 兜底核心写路径阈值 = 0）。命令：`rg -n "BufWriter::new|BufWriter::with_capacity" src/`。机制：第 4.2 节 [[25]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/io/buffered/bufwriter.rs) 与第 5.4 节场景 B。
- [ ] **评审 FFI 与依赖结构体字段声明正序**：含句柄与底层上下文的结构体确认依赖者在前、被依赖者在后（逆序依赖阈值 = 0）并配退出顺序单测。命令：`rg -n -A 15 "struct .*(Handle|Session|Guard|Context)" src/`。机制：第 1.2 节 [[10]](https://rust-lang.github.io/rfcs/1857-stabilize-drop-order.html)。
- [ ] **检查热点类型无 niche 填充与条件栈标记**：百万级结构体导出尺寸与 MIR，单实例因 `Option` 膨胀 > 8 B 评审改 `ManuallyDrop`，分支条件初始化收拢入内层块消 `Conditional` 栈标记。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release && cargo rustc -- --emit=mir`。机制：第 2.1/2.2 节 [[22]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/elaborate_drops.rs)。
- [ ] **以 `ManuallyDrop` 前置替代后置 `mem::forget`**：扫描 `mem::forget(`，凡用于先拆裸指针后免析构者一律改前置 `ManuallyDrop::new` 闭合中间 panic 窗（遗留数阈值 = 0）。命令：`rg -n "mem::forget\(" src/`。机制：第 3.1/3.2 节 [[4]](https://doc.rust-lang.org/nomicon/leaking.html)[[20]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/manually_drop.rs)。
- [ ] **核对 `panic = "abort"` 与外部资源清理契约**：启用 `panic = "abort"` 的进程不可依赖 `Drop` 释放跨进程文件锁、临时目录或远端租约，改用启动幂等清理 + TTL；本地复算跑 `python3 calc/03.py`。机制：第 4.1 节。

---

## 延伸阅读

本书相邻篇目：

- [RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md) 与 [RS-02｜所有权与借用｜生命周期、亚型与 variance 的编译期推理](./02-lifetimes-variance.md)：NLL 借用缩短与 `'a: 'b` 型变基础。
- [RS-04｜所有权与借用｜Edition：2015 / 2018 / 2021 / 2024 的兼容与跃迁](./04-edition-2015-2018-2021-2024.md)：Rust 2024 迁移工具链与语法演进全景。
- [RS-10｜语言机制｜async/await、Future 与 Pin](./10-async-pin-await.md) 与 [RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md)：异步任务取消 `Drop`、`Mutex` 毒化与 Leakpocalypse。
- [RS-19｜内存与不安全｜裸指针、内存布局、MaybeUninit 与 Union](./19-unsafe-pointer-layout.md)：`MaybeUninit<T>`、`union` 与位有效性不变量。

兄弟书相关篇目：

- [Go 源码长卷 · GS-08 defer、panic 与 recover](https://zyaochen.github.io/go-source-scroll/08-defer-panic-recover/)：对照 Go 函数级 `defer` 与 `recover` 捕获模型。
- [SRE-Runtime · 19 线上泄漏与死锁 Profiling](https://zyaochen.github.io/sre-runtime/19-online-leak-deadlock-profiling/)：线上资源泄漏、fd 耗尽与死锁诊断。

---

## 参考文献

[1] The Rust Project Developers. The Rustonomicon: Destructors (2025) [https://doc.rust-lang.org/nomicon/destructors.html](https://doc.rust-lang.org/nomicon/destructors.html)

[2] The Rust Project Developers. The Rustonomicon: Drop Flags (2025) [https://doc.rust-lang.org/nomicon/drop-flags.html](https://doc.rust-lang.org/nomicon/drop-flags.html)

[3] The Rust Project Developers. The Rustonomicon: Drop Check (2025) [https://doc.rust-lang.org/nomicon/dropck.html](https://doc.rust-lang.org/nomicon/dropck.html)

[4] The Rust Project Developers. The Rustonomicon: Leaking (2025) [https://doc.rust-lang.org/nomicon/leaking.html](https://doc.rust-lang.org/nomicon/leaking.html)

[5] The Rust Project Developers. The Rust Reference: Destructors (2025) [https://doc.rust-lang.org/reference/destructors.html](https://doc.rust-lang.org/reference/destructors.html)

[6] sunface. 《Rust 语言圣经》（rust-course）Drop 释放资源 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[7] The Rust Project Developers. Guide to Rustc Development: Drop elaboration (2025) [https://rustc-dev-guide.rust-lang.org/mir/drop-elaboration.html](https://rustc-dev-guide.rust-lang.org/mir/drop-elaboration.html)

[8] Felix S. Klock II. Rust RFC 0320: Non-zeroing dynamic drop (2014) [https://rust-lang.github.io/rfcs/0320-nonzeroing-dynamic-drop.html](https://rust-lang.github.io/rfcs/0320-nonzeroing-dynamic-drop.html)

[9] Felix S. Klock II. Rust RFC 1327: Dropck param eyepatch (2015) [https://rust-lang.github.io/rfcs/1327-dropck-param-eyepatch.html](https://rust-lang.github.io/rfcs/1327-dropck-param-eyepatch.html)

[10] Aria Beingessner. Rust RFC 1857: Stabilize drop order (2017) [https://rust-lang.github.io/rfcs/1857-stabilize-drop-order.html](https://rust-lang.github.io/rfcs/1857-stabilize-drop-order.html)

[11] Ralf Jung. Rust RFC 3336: MaybeDangling (2022) [https://rust-lang.github.io/rfcs/3336-maybe-dangling.html](https://rust-lang.github.io/rfcs/3336-maybe-dangling.html)

[12] The Rust Release Team. Announcing Rust 1.12: MIR code generation (2016) [https://blog.rust-lang.org/2016/09/29/Rust-1.12/](https://blog.rust-lang.org/2016/09/29/Rust-1.12/)

[13] The Rust Release Team. Announcing Rust 1.13: Inline drop flags have been removed (2016) [https://blog.rust-lang.org/2016/11/10/Rust-1.13/](https://blog.rust-lang.org/2016/11/10/Rust-1.13/)

[14] The Rust Release Team. Announcing Rust 1.20: mem::ManuallyDrop stabilized (2017) [https://blog.rust-lang.org/2017/08/31/Rust-1.20/](https://blog.rust-lang.org/2017/08/31/Rust-1.20/)

[15] The Rust Release Team. Rust 1.71.0 Release Notes: Rework handling of recursive panics (2023) [https://github.com/rust-lang/rust/releases/tag/1.71.0](https://github.com/rust-lang/rust/releases/tag/1.71.0)

[16] The Rust Release Team. Announcing Rust 1.85.0 and Rust 2024 (2025) [https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)

[17] The Rust Project Developers. The Rust Edition Guide (Rust 2024): if let temporary scope (2025) [https://doc.rust-lang.org/edition-guide/rust-2024/temporary-if-let-scope.html](https://doc.rust-lang.org/edition-guide/rust-2024/temporary-if-let-scope.html)

[18] The Rust Project Developers. The Rust Edition Guide (Rust 2024): Tail expression temporary scope (2025) [https://doc.rust-lang.org/edition-guide/rust-2024/temporary-tail-expr-scope.html](https://doc.rust-lang.org/edition-guide/rust-2024/temporary-tail-expr-scope.html)

[19] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/ops/drop.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ops/drop.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ops/drop.rs)

[20] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/mem/manually_drop.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/manually_drop.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/manually_drop.rs)

[21] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/mem/drop_guard.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/drop_guard.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/drop_guard.rs)

[22] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_mir_transform/src/elaborate_drops.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/elaborate_drops.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/elaborate_drops.rs)

[23] The Rust Project Developers. Rust 1.91.1 Source: library/alloc/src/vec/drain.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/drain.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/drain.rs)

[24] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/panicking.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/panicking.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/panicking.rs)

[25] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/io/buffered/bufwriter.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/io/buffered/bufwriter.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/io/buffered/bufwriter.rs)

[26] RustSec Advisory Database. CVE-2021-31162: std: Double free in Vec::from_iter specialization when drop panics (2021) [https://rustsec.org/advisories/CVE-2021-31162.html](https://rustsec.org/advisories/CVE-2021-31162.html)

[27] RustSec Advisory Database. RUSTSEC-2018-0003: smallvec: Possible double free during unwinding in SmallVec::insert_many (CVE-2018-20991) (2020) [https://rustsec.org/advisories/RUSTSEC-2018-0003.html](https://rustsec.org/advisories/RUSTSEC-2018-0003.html)

[28] RustSec Advisory Database. RUSTSEC-2018-0009: crossbeam: MsQueue and SegQueue suffer from double-free (CVE-2018-20996) (2020) [https://rustsec.org/advisories/RUSTSEC-2018-0009.html](https://rustsec.org/advisories/RUSTSEC-2018-0009.html)

[29] RustSec Advisory Database. RUSTSEC-2026-0253: lru: Potential use-after-free due to lack of panic safety in LruCache::pop() (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0253.html](https://rustsec.org/advisories/RUSTSEC-2026-0253.html)

---

上一篇：[RS-02｜所有权与借用｜生命周期、亚型与 variance 的编译期推理](./02-lifetimes-variance.md) · [目录](./README.md) · 下一篇：[RS-04｜所有权与借用｜Edition：2015 / 2018 / 2021 / 2024 的兼容与跃迁](./04-edition-2015-2018-2021-2024.md)
