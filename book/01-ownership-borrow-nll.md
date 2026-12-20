# RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现

> **一句话**：Rust 把内存安全前移到编译期控制流分析——在 Rust 1.91.1 中，值移动由 `MovePath` 树与按需分配的 1 B 栈 `bool` drop flag 跟踪，借用互斥由 `rustc_borrowck` 在 MIR 上经六步流水线、SCC 区域求解与两阶段支配树判定强制执行，并把 `&mut T` 独占契约译为 LLVM `noalias` 优化。
>
> 🎯 **这篇文档解决什么问题**：
> - 共享借用 `state[i]` 早早不再读取，Rust 2015 却卡到右花括号报错，现代 Rust 无需人工花括号即过检，而分支返回引用的 `get_default` 仍报 `E0502`；
> - `vec.push(vec.len())` 编译通过，拆成 `let r = &mut vec; r.push(vec.len());` 立刻失败，隐式两阶段借用与显式 `&mut` 的判定边界在哪里；
> - 结构体不同字段可并行 `&mut`，切片 `&mut x[i]` 与 `&mut x[j]` 一律报 `E0499`，手写 `unsafe` 拆分若漏判重合或信任用户 trait，会在安全侧制造双重 `&mut` UB；
> - 热路径为绕过 `E0502`/`E0499` 随手加 `.clone()`，静默吞噬 781.2 MiB/s 内存带宽与额外堆分配。
>
> 使用方式：第 1 章剖析 Move、`MovePath` 与 drop flag；第 2 章拆解借用冲突、投影拆分与 LLVM `noalias`；第 3 章追踪词法到 NLL 的六步 MIR 流水线与 2018–2022 替换史；第 4 章解剖 RFC 2025 两阶段借用；第 5 章复盘 LLVM `noalias`、`nano_arena`/`cgmath`/`rand`/`image` 公开事故与 `.clone()` 推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **Move 是浅拷贝加静态失效，动态 drop flag 仅在分支不确定时占 1 B 栈空间**：64 位上 `String` 移动仅拷贝 24 B 栈头且 0 次堆分配，对比 1,024 B 载荷的 `.clone()`（1,048 B、43.7×、1 次堆分配）差异显著；`elaborate_drops.rs`（Rust 1.91.1）只对 `maybe_init && maybe_uninit` 路径分配 1 B `bool` 栈临时变量，静态移动为 0 B [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/elaborate_drops.rs)。
- **借用互斥既拦内存破坏也供 LLVM `noalias` 优化，动态下标需运行时拆分**：`places_conflict.rs` 逐层比对投影，不同字段判 `Disjoint`，动态下标按 `PlaceConflictBias::Overlap` 拦截 [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/places_conflict.rs)[[2]](https://doc.rust-lang.org/nomicon/borrow-splitting.html)。Rust 1.86 稳定 `get_disjoint_mut` 以 $`N + N(N-1)/2`$ 次检查替代手写 `unsafe` [[11]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)；Rust 1.54 起在 LLVM 12+ 默认开启 `-Zmutable-noalias=yes` [[19]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ty_utils/src/abi.rs)[[20]](https://github.com/rust-lang/rust/blob/1.91.1/RELEASES.md)。
- **NLL 把生命周期从花括号改为 MIR 控制流点集，历经 Rust 1.31 至 1.63 完成退场**：RFC 2094 经 SCC 拓扑合并求解区域，三类常见模式活跃跨度缩减 54.5%–66.7%，大函数位集合内存降 79.7% [[5]](https://rust-lang.github.io/rfcs/2094-nll.html)。Rust 1.31 登陆 2018、1.36 进 2015 迁移模式、1.40 转硬错误并由 PR `#64790` 删旧 AST borrowck、1.63 彻底移除迁移模式 [[7]](https://blog.rust-lang.org/2018/12/06/Rust-1.31-and-rust-2018/)[[8]](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)[[9]](https://blog.rust-lang.org/2019/12/19/Rust-1.40.0/)[[25]](https://github.com/rust-lang/rust/pull/64790)[[10]](https://blog.rust-lang.org/2022/08/05/nll-by-default/)。
- **两阶段借用仅覆盖三类隐式可变借用，显式 `&mut` 永不启用**：RFC 2025 用 `TwoPhaseActivation` 与 `path_utils::is_active` 支配树划分预约与激活窗口，放行 `vec.push(vec.len())` [[6]](https://rust-lang.github.io/rfcs/2025-nested-method-calls.html)[[15]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/borrow_set.rs)[[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/path_utils.rs)；预约期与既有共享借用重叠（`#56254`）与 Stacked Borrows 的张力制约了泛化 [[24]](https://github.com/rust-lang/rust/issues/56254)。
- **别名契约是 Rust 最脆的边界**：`unsafe` 拆分漏判重合或重入会在安全侧造出双重 `&mut`（`nano_arena` `CVE-2021-28032`、`cgmath` `RUSTSEC-2026-0197`、`rand` `RUSTSEC-2026-0097`、`image` `CVE-2020-35916`） [[26]](https://rustsec.org/advisories/RUSTSEC-2021-0031.html)[[27]](https://rustsec.org/advisories/RUSTSEC-2026-0197.html)[[28]](https://rustsec.org/advisories/RUSTSEC-2026-0097.html)[[29]](https://rustsec.org/advisories/RUSTSEC-2020-0073.html)；后端 LLVM 历史上亦多次因 `noalias` 触发误编译（`#54878`/`#54462`/`#84958`） [[21]](https://github.com/rust-lang/rust/issues/54878)[[22]](https://github.com/rust-lang/rust/issues/54462)[[23]](https://github.com/rust-lang/rust/issues/84958)。

沿着「结构、时序、成本、演进」四维，本篇落在全书起点「所有权与借用」层：拆解 `MovePath`、`BorrowSet`、`RegionInferenceContext` 的编译期结构与 NLL/两阶段时序，以 `calc/01.py` 复算 Move/Clone 字节、drop flag、`get_disjoint_mut` 检查次数、SCC 存储与防御性 `.clone()` 带宽成本，并串起 Rust 1.0 至 1.91.1 演进（阅读地图对照《Rust 语言圣经》[[3]](https://github.com/sunface/rust-course) 与 Rustonomicon [[1]](https://doc.rust-lang.org/nomicon/aliasing.html)[[2]](https://doc.rust-lang.org/nomicon/borrow-splitting.html)，细节以 Rust 1.91.1 源码核实）。边界：variance 归 [RS-02](./02-lifetimes-variance.md)，`Drop` 析构顺序归 [RS-03](./03-drop-raii-destructors.md)，Edition 归 [RS-04](./04-edition-2015-2018-2021-2024.md)，`UnsafeCell`/`RefCell` 归 [RS-15](./15-cell-unsafe-cell-interior-mut.md)，Polonius 归 [RS-20](./20-mir-borrow-checker.md)，Go 逃逸分析对照见 [GS-03](https://zyaochen.github.io/go-source-scroll/03-escape-analysis/) 与 [GS-19](https://zyaochen.github.io/go-source-scroll/19-stack-management/)。

![Rust 借用检查四代演进：从词法作用域迁至 NLL](assets/01-ownership-borrow-nll/fig-01.svg)

| 章节 | 回答的线上与工程问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | Move 拷贝多少字节，条件移动如何避免重复释放 | `Operand::Move`、`MovePath` 树、`ElaborateDrops` 1 B `bool` | `-Zprint-type-sizes`、`-Zdump-mir=ElaborateDrops` |
| 第 2 章 | 结构体可并行可变借用而切片不行，`&mut` 带来什么优化 | `check_access_for_conflict`、`places_conflict`、`get_disjoint_mut`、`noalias` | `--emit=llvm-ir`、`miri` |
| 第 3 章 | 1.31 后循环借用为何去花括号，而 `get_default` 仍报错 | RFC 2094 NLL、MIR CFG 活跃度、SCC 传播、三路数据流 | `-Zdump-mir=nll`、`-Zdump-mir-graphviz=yes` |
| 第 4 章 | `vec.push(vec.len())` 合法而 `let r = &mut vec` 为何失败 | RFC 2025 两阶段借用、`TwoPhaseActivation`、`is_active` 支配树 | `-Zdump-mir=borrowck`、`E0502` |
| 第 5 章 | `noalias` 与借用拆分触发过哪些误编译和内存破坏 | `#54878`/`#54462`/`#84958`、`nano_arena`/`cgmath`/`rand`/`image`、`.clone()` | `cargo audit`、`miri`、`perf` |
| 第 6 章 | 排查借用冲突、审核 `unsafe` 拆分与定位优化回归怎么做 | 12 项量化核查、Miri 与 Clippy 门禁 | `cargo clippy`、`cargo +nightly miri test` |

---

## 第 1 章 · 所有权与 Move 语义：按位浅拷贝、`MovePath` 树与动态 drop flag

Rust 不依赖 GC 跟踪堆对象存活，核心是仿射类型规则：每个值仅归属唯一所有者，离开作用域即确定性析构。落到编译器层面，Move 由「浅位拷贝 + 编译期路径失效 + 按需 1 B 栈标志」三部分构成。

### 1.1 Move 与 `Copy` 的编译期分叉：浅拷贝字节与大栈值代价

`Copy`（`library/core/src/marker.rs`）是 `Clone` 的零方法子 trait。实现了 `Copy` 的类型在 MIR 中生成 `Operand::Copy(place)`，其余类型生成 `Operand::Move(place)`。两者在机器码层面执行相同的按位浅拷贝（常被 LLVM 寄存器分配或 NRVO 消除），差异仅在于 `Operand::Move` 会把源路径标为未初始化，后续使用即报 `E0382`。

对 `String`/`Vec<T>`，Move 只拷贝 64 位下 24 B 栈头（`ptr`/`cap`/`len` 各 8 B），不碰堆缓冲区且 0 次分配；但若把大数组留在栈上按值传参，浅拷贝本身会退化为整块 `memcpy`。由 `calc/01.py` 复算：

| 对象类型与载荷规模 | Move 栈拷贝 | Move 堆分配 | `.clone()` 总拷贝 | `.clone()` 堆分配 | 拷贝倍率 |
|---|---:|---:|---:|---:|---:|
| `String`（64 B 堆载荷） | 24 B | 0 次 | 88 B | 1 次 | 3.7× |
| `String`（1,024 B 堆载荷） | 24 B | 0 次 | 1,048 B | 1 次 | 43.7× |
| `String`（65,536 B 堆载荷） | 24 B | 0 次 | 65,560 B | 1 次 | 2,731.7× |
| 栈 `[u8; 4096]` 按值 vs `Box<[u8; 4096]>` | 4,096 B vs 8 B | 0 次 | — | — | 512.0× |

因此「Move 零成本」仅适用于小句柄或成功内联消除拷贝的场景；跨非内联边界高频传递 4,096 B 栈结构时，装箱为 `Box` 可把单次移动压回 8 B（512.0×）。容器与分配细节见 [RS-05](./05-vec-string-slice-memory.md) 与 [RS-17](./17-allocator-global-alloc.md)。

### 1.2 `MovePath` 树、部分移动与 `ElaborateDrops` 动态 drop flag

为支持移动结构体单个字段而不影响兄弟字段，Rust 1.91.1 在 `compiler/rustc_mir_dataflow/src/move_paths/mod.rs` 把可移动 `Place` 建为 `MovePath { next_sibling, first_child, parent, place }` 树。移出 `pair.m` 只置位该子节点，不干扰 `pair.n` 的读取与单独析构。`rustc_borrowck/src/lib.rs` 的 `check_movable_place` 同时划定三条禁止移出红线：穿透 `&`/`&mut`/裸指针（`BorrowedContent`，仅 `Box` 例外）、拆移实现自定义 `Drop` 的结构体字段（`InteriorOfTypeWithDestructor` / `E0509`）、以及按动态下标移出切片/数组元素（所有动态下标被折叠为同一抽象路径）。

当移动发生在条件分支（如 `if cond { drop(s1); }`）时，编译器在 borrowck 之后的 MIR pass `compiler/rustc_mir_transform/src/elaborate_drops.rs` 中同时求解 `MaybeInitializedPlaces` 与 `MaybeUninitializedPlaces` [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/elaborate_drops.rs)：

```rust
// compiler/rustc_mir_transform/src/elaborate_drops.rs (Rust 1.91.1 节选)
let (maybe_init, maybe_uninit) = self.init_data.maybe_init_uninit(child);
if maybe_init && maybe_uninit {
    self.create_drop_flag(child, terminator.source_info.span) // patch.new_temp(tcx.types.bool, span)
}
```

仅当同一路径同时可能已初始化与可能未初始化时，才在函数栈帧插入 1 B `bool` 临时变量；静态确定存活或已移出的路径占 0 B，且不改变 `size_of::<T>()`（析构顺序详见 [RS-03](./03-drop-raii-destructors.md)）。由 `calc/01.py` 复算：

| 控制流移动模式 | 跟踪路径数 | 动态标志数 | 原始 `bool` 占用 | 按 8 B 对齐增量 |
|---|---:|---:|---:|---:|
| 静态线性移动（无条件） | 4 | 0 | 0 B | 0 B |
| 单一 `if` 分支条件移动 1 字段 | 4 | 1 | 1 B | 8 B |
| 4 个字段分别条件移动 | 4 | 4 | 4 B | 8 B |
| `match` 中 8 个字段分别条件移动 | 8 | 8 | 8 B | 8 B |

![Move 浅拷贝 24 B 头，仅分支条件移动增 1 B 标记](assets/01-ownership-borrow-nll/fig-02.svg)

---

## 第 2 章 · 借用规则与别名契约：`places_conflict`、借用拆分与 LLVM `noalias`

借用规则的核心不变量是「共享不可变、可变不共享」：同一内存区域任一时刻要么只有共享引用 `&T`，要么仅有一个独占可变引用 `&mut T` [[1]](https://doc.rust-lang.org/nomicon/aliasing.html)[[4]](https://doc.rust-lang.org/reference/behavior-considered-undefined.html)。

### 2.1 借用种类与 MIR 冲突矩阵

Rust 1.91.1 的 MIR（`compiler/rustc_middle/src/mir/syntax.rs`）将 `BorrowKind` 分为三类五态：`Shared`、`Fake(Deep | Shallow)`（保护 `match` 守卫判别式）以及 `Mut { Default | TwoPhaseBorrow | ClosureCapture }`（其中 `ClosureCapture` 为闭包捕获已有 `&mut` 绑定使用的唯一不可变借用，免去用户把引用变量自身标为 `mut`）。

全部访问冲突汇聚于 `compiler/rustc_borrowck/src/lib.rs:1251` 的 `check_access_for_conflict` [[14]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/lib.rs)：

```rust
// compiler/rustc_borrowck/src/lib.rs:1270-1330 (Rust 1.91.1 核心分支精简)
match (rw, borrow.kind) {
    (Activation(_, activating), _) if activating == borrow_index => ControlFlow::Continue(()),
    (Read(_), BorrowKind::Shared | BorrowKind::Fake(_)) => ControlFlow::Continue(()),
    (Reservation(_), BorrowKind::Fake(_) | BorrowKind::Shared) => ControlFlow::Continue(()), // #56254
    (Read(kind), BorrowKind::Mut { .. }) => {
        if !is_active(this.dominators(), borrow, location) {
            assert!(borrow.kind.allows_two_phase_borrow());
            return ControlFlow::Continue(());
        }
        /* 报告 E0502 / E0503 */
    }
    (Reservation(kind) | Activation(kind, _) | Write(kind), _) => { /* 报告 E0499 / E0502 / E0505 / E0506 */ }
}
```

这套判定表直接映射全部高频报错：`E0499`（双可变）、`E0502`（共享与可变重叠）、`E0503`/`E0506`（向被借用路径读写）、`E0505`（移出被借用值）与 `E0510`（`match` 守卫内篡改）。

![借用冲突矩阵：读写、预约与激活在 MIR 中的精确判定](assets/01-ownership-borrow-nll/fig-03.svg)

### 2.2 `places_conflict.rs` 锁步投影与借用拆分边界

前置过滤器 `compiler/rustc_borrowck/src/places_conflict.rs` 把路径重叠视作幺半群，先比根局部变量 `local`，再从根向前 `iter::zip` 锁步比对每一级 `ProjectionElem` [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/places_conflict.rs)：

- 不同字段（如 `(*x1[2].y).z` 与 `(*x1[i].y).w`）立刻证出 `Disjoint` 退出；
- 访问路径为借用路径前缀时，`AccessDepth::Deep` 判冲突，`AccessDepth::Shallow` 遇 `Deref` 则放行；
- 动态下标（`x[i]` vs `x[j]`）甚至常量下标（`x[0]` vs `x[1]`）按 `PlaceConflictBias::Overlap` 保守判冲突报 `E0499` [[2]](https://doc.rust-lang.org/nomicon/borrow-splitting.html)。

面对容器内多点可变借用，工程上优先采用三条标准库零 UB 路径：

1. **字段拆分与 `mem::replace`/`take`**：把 `&mut self` 拆成独立字段引用入参；需暂取所有权修改时用 `core::mem::replace`（Rust 1.83 起 `const fn`），内部 `read_via_copy` + `write_via_move` 仅做 2 次 `memcpy`（少于 `swap` 的 3 次）。
2. **`slice::split_at_mut`**：Rust 1.0 稳定（1.83 起 `const fn`），断言 `mid <= len` 后经 `from_raw_parts_mut` 切出两段不相交切片 [[2]](https://doc.rust-lang.org/nomicon/borrow-splitting.html)。
3. **Rust 1.86 稳定的 `<[_]>::get_disjoint_mut` 与 `HashMap::get_disjoint_mut`**：2025 年 4 月稳定 [[11]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。在 Rust 1.91.1 `library/core/src/slice/mod.rs:5179` 中，`get_disjoint_check_valid` 对 `[I; N]` 执行 $`N`$ 次越界检查与 $`N(N-1)/2`$ 次两两重叠检查（返回 `GetDisjointMutError::IndexOutOfBounds` 或 `OverlappingIndices`），杜绝第 5.2 节类手写拆分漏判 `a == b`。由 `calc/01.py` 复算：

| 同时借用数 $`N`$ | 越界检查 $`N`$ | 重叠检查 $`N(N-1)/2`$ | 总检查次数 | 建议 |
|---:|---:|---:|---:|---|
| 2 | 2 | 1 | 3 | 替代手写 `ptr::swap` 与手工 `split_at_mut` |
| 3 | 3 | 3 | 6 | 常量展开为极少无分支比较 |
| 4 | 4 | 6 | 10 | 适合矩阵/图多点原地更新 |
| 8 | 8 | 28 | 36 | 小批量零 `unsafe` 首选 |
| 16 | 16 | 120 | 136 | 更大 $`N`$ 改用排序去重或迭代拆分 |

### 2.3 独占借用的后端红利：LLVM `noalias` 与 `readonly`

在 `fn compute(input: &u32, output: &mut u32)` 中，因 `&mut u32` 与 `&u32` 绝不重叠，LLVM 可将 `*input` 提升进寄存器并消除重复读写 [[1]](https://doc.rust-lang.org/nomicon/aliasing.html)。Rust 1.91.1 `compiler/rustc_ty_utils/src/abi.rs:333–360` 将其编码为 LLVM 参数属性 [[19]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ty_utils/src/abi.rs)：

```rust
// compiler/rustc_ty_utils/src/abi.rs:346-360 (Rust 1.91.1 节选)
let no_alias = match kind {
    PointerKind::SharedRef { frozen } => frozen,
    PointerKind::MutableRef { unpin } => unpin && noalias_mut_ref,
    PointerKind::Box { unpin, global } => unpin && global && noalias_for_box,
};
if no_alias && !is_return { attrs.set(ArgAttribute::NoAlias); }
if matches!(kind, PointerKind::SharedRef { frozen: true }) && !is_return {
    attrs.set(ArgAttribute::ReadOnly);
    attrs.set(ArgAttribute::CapturesReadOnly);
}
```

四条硬约束值得牢记：`&T` 仅在不含 `UnsafeCell`（`frozen == true`）时标 `NoAlias` + `ReadOnly`；`&mut T` 与 `Box<T>` 仅对 `T: Unpin` 发 `NoAlias` 以避开自引用 `Future`（[RS-10](./10-async-pin-await.md)）；`!is_return` 禁在返回值位发 `NoAlias`；任何 `unsafe` 代码一旦制造出重叠 `&mut`，即便未交替写入也已触发 UB 并可能遭 LLVM 静默误优化 [[4]](https://doc.rust-lang.org/reference/behavior-considered-undefined.html)。

![结构体字段可静态拆分，切片下标需运行时互斥与 noalias](assets/01-ownership-borrow-nll/fig-04.svg)

---

## 第 3 章 · 从词法作用域到 NLL：MIR CFG、区域推理与六步 `rustc_borrowck` 流水线

Rust 1.0–1.30 的 AST 借用检查器把引用生命期硬绑在词法花括号上。RFC 2094 引入的非词法生命周期（NLL）改在 MIR 控制流图（CFG）上按活跃点集（liveness）与 `outlives` 约束求解区域 [[5]](https://rust-lang.github.io/rfcs/2094-nll.html)。

### 3.1 词法作用域的失真、循环瘦身算例与 NLL 边界

如下 `for` 循环「先查后改」代码在两个时代的编译结果截然不同：

```rust
fn append_if_growing(state: &mut Vec<u32>, inputs: &[u32]) {
    for &v in inputs {
        let last = &state[state.len() - 1]; // loc 2: 共享借用开始
        let prev = *last;                   // loc 4: last 最后使用点 (last use)
        // Rust 2015 AST: `last` 活到 loc 10 的 `}`，下一行报 E0502，被迫套 `{ ... }`
        // Rust 1.31+ NLL: `last` 在 loc 4 后即结束，loc 6 合法通过
        if v > prev { state.push(v); }      // loc 6: 可变借用 &mut state
    }                                       // loc 10: 词法块结束
}
```

RFC 2094 归纳了四类词法痛点：Problem Case #1（局部变量引用提前不再读）、#2（条件分支仅一侧用引用）、#3（条件分支跨函数返回引用，如 `match map.get_mut(&k) { Some(v) => return v, None => { map.insert(...); } }`）以及 #4（可变引用变量重赋，如沿链表推进 `list = &mut l.next`；嵌套方法调用另由第 4 章 RFC 2025 解决） [[5]](https://rust-lang.github.io/rfcs/2094-nll.html)。按 `calc/01.py` 对比前两类与循环算例的 MIR 活跃点数：

| 典型代码模式 | 词法活跃点数 | NLL 活跃点数 | 缩减点数 | 缩减比例 |
|---|---:|---:|---:|---:|
| RFC 2094 Problem Case #1（局部变量早死引用） | 7 pts | 3 pts | 4 pts | -57.1% |
| `for` 循环内先查后改（`append_if_growing`） | 9 pts | 3 pts | 6 pts | -66.7% |
| RFC 2094 Problem Case #2（分支局部借用） | 11 pts | 5 pts | 6 pts | -54.5% |

NLL 彻底解决了 #1 与 #2，却仍拒 #3（`get_default`）：因为 NLL 的 `outlives` 约束是位置不敏感的，一旦 `Some(v)` 分支把借用连向外部生命周期 `'a`，该借用区域就会吞没整个函数体（含未返回引用的 `None` 分支），留待位置敏感求解器 Polonius（[RS-20](./20-mir-borrow-checker.md)）收尾。

![NLL 按最后使用点结束借用：循环内查后改缩短 66.7% 区间](assets/01-ownership-borrow-nll/fig-05.svg)

### 3.2 `rustc_borrowck` 六步 MIR 流水线与 SCC 区域求解

在 Rust 1.91.1 中，借用检查从 `mir_borrowck` 进入 `BorrowCheckRootCtxt::do_mir_borrowck`（先子闭包后父函数，统一汇合 opaque type 约束） [[12]](https://rustc-dev-guide.rust-lang.org/borrow-check.html)。单体检查按 `lib.rs:311–599`、`nll.rs`、`region_infer/mod.rs`、`dataflow.rs` 严密走完六步 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/lib.rs)：

1. **克隆 MIR 并重编号（`replace_regions_in_mir`）**：复制 `tcx.mir_promoted(def)`，识别签名自由区域 `UniversalRegions`，将其余区域全换为新推理变量 `RegionVid`。
2. **采集移动与借用（`MoveData` + `BorrowSet`）**：建 `MovePath` 树，并按 `Rvalue::Ref` 顺序分配 `BorrowIndex`（`bw0`…），填充 `location_map`/`activation_map`/`local_map` [[15]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/borrow_set.rs)。
3. **MIR 类型检查与活跃度（`type_check::type_check`）**：产出 `outlives_constraints`（`'r1: 'r2`）与 `liveness_constraints`（变量 `x` 在点 `P` 活跃则其区域需含 `P`），并经 `compute_relevant_live_locals` 跳过已知超出自由区域的 `boring_locals`。
4. **SCC 压缩与单趟传播（`RegionInferenceContext::solve`）**：将 `outlives` 图缩点为 DAG `ConstraintSccs`，同一强连通分量共享一份位集合 `scc_values`，`propagate_constraints` 沿拓扑序单趟合并后继即收敛，随后校验 `type_tests` 与 `universal_regions`。
5. **三路数据流定点合流（`get_flow_results`）**：先由 `OutOfScopePrecomputer` 预计算每笔 `BorrowIndex` 离开区域的精确 `Location`，再独立求解 `Borrows`、`MaybeUninitializedPlaces`、`EverInitializedPlaces` 合并成 `BorrowckDomain`。
6. **逆后序遍历诊断（`MirBorrowckCtxt`）**：沿 `reverse_postorder` 逐语句调 `check_access_for_conflict` 与 `check_movable_place`，产出借用/移动报错与 `unused_mut` lint。

以 64 位字（8 B/word）存位集合，由 `calc/01.py` 复算 SCC 压缩对区域存储的削减效果：

| 函数规模（`RegionVid` / SCC / CFG 点数） | 单集合尺寸 | 逐 `RegionVid` 存储 | 经 `ConstraintSccs` 压缩 | 节省比例 |
|---|---:|---:|---:|---:|
| 小函数（24 区域 / 8 SCC / 60 点） | 8 B | 192 B | 64 B | -66.7% |
| 中等函数（64 区域 / 18 SCC / 120 点） | 16 B | 1,024 B | 288 B | -71.9% |
| 大型解析函数（256 区域 / 52 SCC / 640 点） | 80 B | 20,480 B | 4,160 B | -79.7% |

![rustc_borrowck 六步 MIR 流水线与三路数据流合流](assets/01-ownership-borrow-nll/fig-06.svg)

### 3.3 NLL 跨版本替换史（2018–2022）：为何退场用了四年

旧 AST borrowck 存在多处健全性洞，部分 2015 生态 crate 恰好依赖旧洞过编。Rust 用四年 32 个次版本完成了零硬切换退场：

| 版本与日期 | 关键里程碑 | PR / 出处 |
|---|---|---|
| Rust 1.31（2018-12-06） | Edition 2018 启用 NLL（含迁移模式） | Rust 2018 同步发布 [[7]](https://blog.rust-lang.org/2018/12/06/Rust-1.31-and-rust-2018/) |
| Rust 1.36（2019-07-04） | Edition 2015 启用 NLL 迁移模式 | 旧 AST 放行而 NLL 拒绝的漏洞暂降级为警告 [[8]](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/) |
| Rust 1.39（2019-11-07） | Edition 2018 迁移警告升为硬错误 | PR `#63565` [[20]](https://github.com/rust-lang/rust/blob/1.91.1/RELEASES.md) |
| Rust 1.40（2019-12-19） | Edition 2015 迁移警告升为硬错误；删旧 AST borrowck | PR `#64221` + PR `#64790`（*Rest In Peace, AST borrowck (2012-2019)*） [[9]](https://blog.rust-lang.org/2019/12/19/Rust-1.40.0/)[[25]](https://github.com/rust-lang/rust/pull/64790) |
| Rust 1.63（2022-08-11） | 移除残留 `migrate` 模式，纯 NLL 全局默认 | PR `#95565`，为 Polonius 扫清路径 [[10]](https://blog.rust-lang.org/2022/08/05/nll-by-default/)[[20]](https://github.com/rust-lang/rust/blob/1.91.1/RELEASES.md) |

---

## 第 4 章 · 两阶段借用（Two-Phase Borrows）：RFC 2025 的预约/激活模型与支配树判定

即便启用 NLL，`vec.push(vec.len())` 的接收者可变借用与实参共享借用仍在时间上真重叠。RFC 2025 在 MIR 中加入两阶段借用，将选定 `&mut` 拆成「预约（reservation）」与「激活（activation）」两步 [[6]](https://rust-lang.github.io/rfcs/2025-nested-method-calls.html)。

### 4.1 为什么 `vec.push(vec.len())` 在 Rust 2015 报错而现代 Rust 通过

方法调用按从左到右顺序降级到 MIR，`vec.push(vec.len())` 对应 4 条有序语句（`calc/01.py` 建模）：

```rust
bb0[0]: _2 = &mut (two-phase) vec;   // R: 预约点 (reserve_location)
bb0[1]: _3 = &vec;                   // 预约窗口第 1 步：只读借用 &vec
bb0[2]: _4 = Vec::len(move _3);      // 预约窗口第 2 步：len() 消费 _3 并结束
bb0[3]: Vec::push(move _2, move _4); // A: 激活点 (activation_location)，独占写开始
```

- **Rust 2015**：`bb0[0]` 创建 `_2` 即独占 `vec`，`bb0[1]` 取 `&vec` 立刻报 `E0502`，被迫拆写 `let n = vec.len(); vec.push(n);`。
- **Rust 1.31+（RFC 2025）**：`bb0[0]` 记为 `TwoPhaseBorrow`，在 `bb0[1..=2]` 这 2 步预约窗口内视同共享借用，放行只读、仍拦截写入；到达 `bb0[3]` 才激活独占，此时 `_3` 已由 NLL 释放，校验通过 [[13]](https://rustc-dev-guide.rust-lang.org/borrow-check/two-phase-borrows.html)。

![两阶段借用：预约窗口放行只读，激活点切入独占写](assets/01-ownership-borrow-nll/fig-07.svg)

### 4.2 `BorrowSet` 追踪与 `path_utils::is_active` 支配树菱形算法

Rust 1.91.1 用三环锁死控制流分叉下的两阶段语义：

1. **唯一激活点采集（`borrow_set.rs`）**：`BorrowData` 存 `reserve_location` 与 `TwoPhaseActivation { NotTwoPhase, NotActivated, ActivatedAt(Location) }` [[15]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/borrow_set.rs)。两阶段借用仅赋给编译器一次性临时变量 `TMP`，首次读取 `TMP` 即记为唯一 `ActivatedAt(location)` 并登记 `activation_map`。
2. **支配树菱形判定（`path_utils.rs:60–120`）**：`check_access_for_conflict` 遇 `Read` 重叠 `Mut` 时调用 `is_active(dominators, borrow, location)` [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/path_utils.rs)：

```rust
// compiler/rustc_borrowck/src/path_utils.rs:102-119 (Rust 1.91.1 核心判定)
if activation_location.dominates(location, dominators) {
    return true;  // 已进入激活点 A 之后：独占禁读
}
let reserve_location = borrow_data.reserve_location.successor_within_block();
if reserve_location.dominates(location, dominators) {
    false         // 落在 R 与 A 之间的封闭菱形窗口：预约期放行只读
} else {
    true          // 落在菱形外（如借用绕循环回边）：视作已激活防漏洞
}
```

3. **激活点二次复验（`check_activations`，`lib.rs:1854`）**：若实参把 `&vec` 藏进调用后仍存活的变量，预约期虽放行，抵达 `bb0[3]` 时 `check_activations` 会对新激活借用发起 `Deep` + `Activation` 检查，当场捕获冲突报 `E0502` [[14]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/lib.rs)。

### 4.3 哪些借用启用两阶段与 `#56254` 语义张力

改写成 `let r = &mut vec; r.push(vec.len());` 之所以立即报 `E0502`，是因为源码里显式 `&mut` 或 `ref mut` 永不启用两阶段（一律生成 `MutBorrowKind::Default`） [[13]](https://rustc-dev-guide.rust-lang.org/borrow-check/two-phase-borrows.html)。Rust 1.91.1 的 `compiler/rustc_hir_typeck` 仅在三处隐式借用标了 `AllowTwoPhase::Yes`：方法自动引用（`method/confirm.rs:197`）、函数实参隐式可变重借（`fn_ctxt/checks.rs:355`）以及重载复合赋值 `+=` 等运算符（`op.rs:265/277`）。

泛化提案 `#49434` 长期停滞的核心阻力记录在 `lib.rs:1295` 注释引用的 `rust-lang/rust#56254` [[24]](https://github.com/rust-lang/rust/issues/56254)：

```rust
let mut x = vec![1, 2, 3];
let p = &x;      // 预约前已有共享借用 p
x.push(p.len()); // Reservation 与 Shared 重叠 -> lib.rs:1295 兼容放行
```

虽然到激活点时 `p` 已死，但在 Ralf Jung 的 Stacked Borrows 模型下，预约生成 `&mut` 指针瞬间与存活共享引用 `p` 重叠，迫使 Miri 需要对两阶段借用开特例。因此 Rust 1.91.1 保持显式 `&mut` 立即独占，只为三类隐式语法糖开放两阶段。

![Rust 1.91.1 四类可变借用的两阶段资格与语义边界](assets/01-ownership-borrow-nll/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：从 LLVM `noalias` 十年误编译到安全接口别名破坏

借用检查器挡住了纯安全代码里的大多数悬垂访问，但后端优化缺陷、`unsafe` 借用拆分漏判与热路径防御性 `.clone()` 仍是现实事故高发区。

### 5.1 【公开事故】`rustc` LLVM `mutable-noalias` 十年反复开关与 `nalgebra#54462` / `ring#84958` 误编译（2016–2021）

- **时间与症状**：Rust 1.0 起为 `&mut T` 发射 LLVM `noalias`，却在 1.0–1.53 间两度被迫关闭（1.8–1.27 关闭 `#31545`；1.28.0–1.29.1 重开；1.29.2–1.53 再次关闭 `#54639`、跟踪 `#54878`） [[21]](https://github.com/rust-lang/rust/issues/54878)。2018 年 9 月，`nalgebra` 报告 `Matrix::swap_rows()` 在优化构建下算出错误矩阵，加 `-Zmutable-noalias=no` 后立刻恢复正常（`#54462`） [[22]](https://github.com/rust-lang/rust/issues/54462)。2021 年 3 月 PR `#82834` 为 LLVM 12+ 重开后，5 月 `ring` 测试集在 Nightly 上再度曝出误编译回归，二分指向 `#82834`（`#84958`） [[23]](https://github.com/rust-lang/rust/issues/84958)。
- **根因**：C/C++ 鲜少大面积使用 `restrict`，LLVM 12 之前的循环展开与作用域 `noalias` 元数据缺乏高密度验证；Rust 给几乎所有 `&mut` 形参打上 `noalias`，集中击穿了 LLVM 后端漏洞；同时 `!Unpin` 自引用结构亦与 `noalias` 冲突。
- **处置**：协作修复 LLVM 12+ 别名元数据与 `#84958` 回归并对 `!Unpin` 跳过 `noalias` 后，Rust 1.54（2021-07-29）正式默认启用 `-Zmutable-noalias=yes` [[20]](https://github.com/rust-lang/rust/blob/1.91.1/RELEASES.md)。Rust 1.91.1 的 `abi.rs:335–338` 仍保留 `#54878` 注释与 `-Zmutable-noalias` 逃生开关 [[19]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ty_utils/src/abi.rs)。
- **遗留与教训**：仅在 `--release` 出现的静默算术异常，在 Miri 排除自身 `unsafe` UB 后，可用 `-Zmutable-noalias=no` 二分确认是否命中后端别名优化缺陷。

### 5.2 【公开事故】`nano_arena`（`CVE-2021-28032`）与 `cgmath`（`RUSTSEC-2026-0197`）：安全借用拆分接口里的重复可变别名 UB

- **时间与症状**：2021 年 1 月报告、3 月发布通告，`nano_arena < 0.5.2` 曝出 `RUSTSEC-2021-0031` / `CVE-2021-28032`（CVSS 9.8 Critical）：安全调用 `Arena::split_at` 或 `ArenaSplit::split_at` 可获得同一元素的两份 `&mut`，导致越界写与 UAF [[26]](https://rustsec.org/advisories/RUSTSEC-2021-0031.html)。2026 年，`cgmath 0.18.0` 登记 `RUSTSEC-2026-0197`：安全方法 `Matrix{2,3,4}::swap_columns(a, b)` 在 `a == b` 时向 `ptr::swap` 传入两份指向同一列的 `&mut`，直接触发别名 UB [[27]](https://rustsec.org/advisories/RUSTSEC-2026-0197.html)。
- **根因**：两库为绕开 `places_conflict` 的动态下标 `E0499` 手写 `unsafe` 拆分，却漏掉了同索引碰撞防护——`nano_arena` 轻信用户自定义的 `Borrow<Idx>` 两次 `.borrow()` 返回一致值（可借内部可变性篡改）；`cgmath` 直接写 `ptr::swap(&mut self[a], &mut self[b])` 未拦截 `a == b`。
- **处置**：`nano_arena 0.5.2` 改为先按值拷出索引再统一判重；`cgmath 0.18.0` 暂无上游补丁，调用方需拦截 `a == b` 或迁移维护活跃库；标准库则在 Rust 1.86 推出 `get_disjoint_mut` 收拢多点拆分校验 [[11]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。
- **遗留与教训**：`unsafe` 拆分绝不信任用户 trait 调用一致性，所有下标先定值再两两判重，切片/哈希表多点可变借用优先用 Rust 1.86+ `get_disjoint_mut`。

### 5.3 【公开事故】`rand::ThreadRng` 日志重入别名 `&mut`（`RUSTSEC-2026-0097`）与 `image` 来源重铸（`RUSTSEC-2020-0073`）

- **时间与症状**：2026 年，`rand` 披露 `RUSTSEC-2026-0097`（影响 `0.7.0–0.8.5`、`0.9.0–0.9.2`、`0.10.0`）：当自定义 logger 回调内调用 `rand::rng()`（或 `thread_rng()`），而 `ThreadRng` 每生成 64 kB 触发重播种并打印 `trace`/`warn` 日志时，安全代码会造出重叠的 `&mut BlockRng<ReseedingCore>`，被 Miri 判违 Stacked Borrows [[28]](https://rustsec.org/advisories/RUSTSEC-2026-0097.html)。另一起 `image < 0.23.12`（`RUSTSEC-2020-0073` / `CVE-2020-35916`）中，`Rgb::from_slice_mut` 等函数对 `&mut [T]` 误调 `slice::as_ptr()` 而非 `as_mut_ptr()` 后强转 `&mut` [[29]](https://rustsec.org/advisories/RUSTSEC-2020-0073.html)。
- **根因**：`rand` 在持有 TLS 铸出的 `&mut` 期间调用日志宏把控制流交给用户代码，引发单线程重入双重可变别名；`image` 调用 `as_ptr(&self)` 触发了隐式共享重借，剥夺了裸指针的写来源（provenance）。
- **处置**：`rand` 经 PR `#1763` 在 `0.8.6`、`0.9.3`、`0.10.1` 切断重播种持 `&mut` 期的重入窗口；`image 0.23.12` 全面改用 `as_mut_ptr()`。
- **遗留与教训**：`unsafe` 持有从裸指针或 TLS 铸出的 `&mut` 期间，避免调用任何日志、trait 回调或用户钩子；从 `&mut [T]` 取写指针一律走 `as_mut_ptr()` 并过 Miri。

### 5.4 【示意】高频服务用 `.clone()` 规避 `E0502`/`E0499` 引发的带宽与分配放大推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/01.py` 复算得出）。

某网关服务稳态 100,000 req/s，每请求含 4,096 B（4 KiB）堆上下文 `RequestCtx`。因 `self.rules` 与 `self.ctx` 借用冲突，热路径插入了 2 次防御性 `ctx.clone()`：

1. 每秒新增 $`100{,}000 \times 2 = 200{,}000`$ 次堆分配与成对释放；
2. 无效内存拷贝吞掉 $`200{,}000 \times 4{,}096\ \text{B} = 819{,}200{,}000\ \text{B/s} \approx 781.2\ \text{MiB/s}`$ 带宽；
3. 按每次 4 KiB 分配 + 拷贝 + 释放 350 ns 估算，单处防御性拷贝每秒消耗 70.0 ms CPU（1 核的 7.0%）。

改将 `handle(&mut self)` 拆为字段入参 `apply_rules(&self.rules, &mut self.ctx)`，并配合 NLL 提早取标量或 `mem::take`，2 次 `.clone()`、200,000 alloc/s 与 781.2 MiB/s 无效拷贝即告归零。

![破解借用报错 E0502/E0499 的四步工程拆解路径](assets/01-ownership-borrow-nll/fig-09.svg)

---

## 第 6 章 · Runbook：所有权、借用冲突与别名安全排障核查清单

- [ ] **拦截依赖树中的已知别名与健全性通告**：发版前扫描 `Cargo.lock`，检出 `nano_arena < 0.5.2`、`image < 0.23.12`、`rand` 受影响版本、`cgmath 0.18.0` 或任意 `#aliasing`/`#unsound` 通告（阈值 = 0），阻断发布并升级。命令：`cargo audit --deny warnings && cargo tree -p rand -p image -p cgmath`。事故：`RUSTSEC-2021-0031` [[26]](https://rustsec.org/advisories/RUSTSEC-2021-0031.html)、`RUSTSEC-2026-0097` [[28]](https://rustsec.org/advisories/RUSTSEC-2026-0097.html)。
- [ ] **对含 `unsafe` 借用拆分的模块常态化跑 Miri**：CI 下对所有裸指针转 `&mut` 与 TLS 借用单测执行 Stacked/Tree Borrows 检测（UB 阈值 = 0）。命令：`cargo +nightly miri test && MIRIFLAGS="-Zmiri-tree-borrows" cargo +nightly miri test`。事故：`rand` [[28]](https://rustsec.org/advisories/RUSTSEC-2026-0097.html)、`image` [[29]](https://rustsec.org/advisories/RUSTSEC-2020-0073.html)。
- [ ] **清查 `&mut` 切片误用 `as_ptr` 取写指针**：扫描 `as_ptr()` 强转 `*mut`/`&mut`（阈值 = 0），一律替换为 `as_mut_ptr()` 或 `addr_of_mut!`。命令：`rg -n "as_ptr\(\).*as \*mut|from_raw_parts_mut\(.*\.as_ptr\(" src/`。事故：`RUSTSEC-2020-0073` [[29]](https://rustsec.org/advisories/RUSTSEC-2020-0073.html)。
- [ ] **用 Rust 1.86+ `get_disjoint_mut` 替换手写多索引拆分**：扫描 `ptr::swap(&mut s[a], &mut s[b])` 与手写 `from_raw_parts_mut`（未判等阈值 = 0），$`N \le 8`$ 直接迁移 `get_disjoint_mut` 并补 `a == b` 单测。命令：`rg -n "ptr::swap\(&mut|from_raw_parts_mut\(" src/`。事故：`cgmath` [[27]](https://rustsec.org/advisories/RUSTSEC-2026-0197.html)、`nano_arena` [[26]](https://rustsec.org/advisories/RUSTSEC-2021-0031.html)。
- [ ] **审计 `unsafe` 持 `&mut` 期间的日志与 trait 回调重入**：审查裸指针/TLS 铸出 `&mut` 的作用域，确认其内无 `log::*`/`tracing::*` 或用户泛型 trait 重入点（阈值 = 0）。命令：`rg -n -A 12 "&mut \*" src/`。事故：`rand` [[28]](https://rustsec.org/advisories/RUSTSEC-2026-0097.html)。
- [ ] **导出 NLL MIR 与 SCC 约束图定位复杂 `E0502`/`E0499`**：源码难判借用为何延长时，导出 NLL 区域图直接看哪条 `outlives` 边拉长区域。命令：`RUSTFLAGS="-Zdump-mir=nll -Zdump-mir-graphviz=yes" cargo +nightly check`。机制：第 3.2 节 [[12]](https://rustc-dev-guide.rust-lang.org/borrow-check.html)。
- [ ] **用 `-Zpolonius=next` 验证 Problem Case #3 边界**：条件分支返回引用在兜底分支报错时，先以 Polonius 确认归属 NLL 边界，再改写为 `Entry` API 或二次查找，避免加 `.clone()`/`unsafe`。命令：`RUSTFLAGS="-Zpolonius=next" cargo +nightly check`。机制：第 3.1 节 [[5]](https://rust-lang.github.io/rfcs/2094-nll.html)。
- [ ] **用 `-Zmutable-noalias=no` 二分仅 `--release` 复现的算术异常**：先跑 Miri 排清自身 UB（阈值 = 0），再关闭 `mutable-noalias` 复测 `--release` 确认是否命中 LLVM 误编译。命令：`RUSTFLAGS="-Zmutable-noalias=no" cargo +nightly test --release`。事故：`#54878` [[21]](https://github.com/rust-lang/rust/issues/54878)、`#54462` [[22]](https://github.com/rust-lang/rust/issues/54462)、`#84958` [[23]](https://github.com/rust-lang/rust/issues/84958)。
- [ ] **用 Clippy 拦住热路径防御性 `.clone()`**：CI 启用冗余克隆报错，> 10,000 req/s 路径非必要 `.clone()` 阈值 = 0，优先字段拆分或 `mem::take`。命令：`cargo clippy --all-targets -- -D clippy::redundant_clone -D clippy::clone_on_copy`。机制：第 5.4 节与 `calc/01.py`。
- [ ] **用 `-Zprint-type-sizes` 审计大栈对象按值 Move**：扫出 > 512 B 且高频按值传递的结构/枚举（> 1,024 B 触发复核），评估改借用或 `Box`（4,096 B → 8 B）。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release | grep -E "type: .*: [0-9]{4,} bytes"`。机制：第 1.1 节。
- [ ] **核查 `ElaborateDrops` 栈帧 drop flag 膨胀**：深递归或热循环函数动态 drop flag > 8 个时复核控制流合并，并确认 `Drop` 类型不要求部分字段移出。命令：`RUSTFLAGS="-Zdump-mir=ElaborateDrops" cargo +nightly build`。机制：第 1.2 节 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/elaborate_drops.rs)。
- [ ] **验证数值内核 LLVM IR 的 `noalias`/`readonly` 发射**：向量化失效时检查 `&mut T`（`Unpin`）与 `&T`（无 `UnsafeCell`）形参是否带 `noalias`。命令：`cargo rustc --release -- --emit=llvm-ir && rg -n "define .*noalias" target/release/deps/*.ll`。机制：第 2.3 节 [[19]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ty_utils/src/abi.rs)。

---

## 延伸阅读

本书相邻篇目：

- [RS-02｜所有权与借用｜生命周期、亚型与 variance 的编译期推理](./02-lifetimes-variance.md)：`'a: 'b`、协变/逆变/不变、`PhantomData` 与 `for<'a>`。
- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：析构顺序、`ManuallyDrop` 与双重 panic。
- [RS-04｜所有权与借用｜Edition：2015 / 2018 / 2021 / 2024 的兼容与跃迁](./04-edition-2015-2018-2021-2024.md)：闭包字段拆分捕获与 `let` 链演进。
- [RS-05｜类型与容器｜Vec、String、slice、str 的内存长相与增长策略](./05-vec-string-slice-memory.md)：24 B 栈头、扩容倍增与切片布局。
- [RS-15｜并发与同步｜Cell、RefCell、UnsafeCell 与内部可变性](./15-cell-unsafe-cell-interior-mut.md)：突破编译期借用检查的 `UnsafeCell` 底座。
- [RS-20｜编译器与规格｜MIR、borrow checker 与 Polonius](./20-mir-borrow-checker.md)：Polonius 位置敏感 loan 求解与 Problem Case #3。

兄弟书相关篇目：

- [Go 源码长卷 · GS-03 逃逸分析](https://zyaochen.github.io/go-source-scroll/03-escape-analysis/) 与 [GS-19 栈管理](https://zyaochen.github.io/go-source-scroll/19-stack-management/)：Go 逃逸分析与 GC 路线对照。
- [SRE-Runtime · 04 原生分配器与堆外内存](https://zyaochen.github.io/sre-runtime/04-native-allocators-offheap/) 与 [23 C++/Rust 原生服务 SRE](https://zyaochen.github.io/sre-runtime/23-cpp-rust-native-service-sre/)。
- [SRE-System · 01 CPU 缓存硬件](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/)。

---

## 参考文献

[1] The Rust Project Developers. The Rustonomicon: Aliasing (2025) [https://doc.rust-lang.org/nomicon/aliasing.html](https://doc.rust-lang.org/nomicon/aliasing.html)

[2] The Rust Project Developers. The Rustonomicon: Splitting Borrows (2025) [https://doc.rust-lang.org/nomicon/borrow-splitting.html](https://doc.rust-lang.org/nomicon/borrow-splitting.html)

[3] sunface. 《Rust 语言圣经》（rust-course）所有权和借用 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[4] The Rust Project Developers. The Rust Reference: Behavior considered undefined (2025) [https://doc.rust-lang.org/reference/behavior-considered-undefined.html](https://doc.rust-lang.org/reference/behavior-considered-undefined.html)

[5] Niko Matsakis. Rust RFC 2094: Non-lexical lifetimes (NLL) (2017) [https://rust-lang.github.io/rfcs/2094-nll.html](https://rust-lang.github.io/rfcs/2094-nll.html)

[6] Niko Matsakis. Rust RFC 2025: Nested method calls (Two-Phase Borrows) (2017) [https://rust-lang.github.io/rfcs/2025-nested-method-calls.html](https://rust-lang.github.io/rfcs/2025-nested-method-calls.html)

[7] The Rust Release Team. Announcing Rust 1.31 and Rust 2018: Non-lexical lifetimes (2018) [https://blog.rust-lang.org/2018/12/06/Rust-1.31-and-rust-2018/](https://blog.rust-lang.org/2018/12/06/Rust-1.31-and-rust-2018/)

[8] The Rust Release Team. Announcing Rust 1.36.0: NLL for Rust 2015 (2019) [https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)

[9] The Rust Release Team. Announcing Rust 1.40.0: Borrow check migration warnings are hard errors in Rust 2015 (2019) [https://blog.rust-lang.org/2019/12/19/Rust-1.40.0/](https://blog.rust-lang.org/2019/12/19/Rust-1.40.0/)

[10] Niko Matsakis (NLL Working Group). Non-lexical lifetimes (NLL) fully stable (2022) [https://blog.rust-lang.org/2022/08/05/nll-by-default/](https://blog.rust-lang.org/2022/08/05/nll-by-default/)

[11] The Rust Release Team. Announcing Rust 1.86.0: get_disjoint_mut on slices and HashMap (2025) [https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)

[12] The Rust Compiler Team. Rust Compiler Development Guide: MIR borrow check (2025) [https://rustc-dev-guide.rust-lang.org/borrow-check.html](https://rustc-dev-guide.rust-lang.org/borrow-check.html)

[13] The Rust Compiler Team. Rust Compiler Development Guide: Two-phase borrows (2025) [https://rustc-dev-guide.rust-lang.org/borrow-check/two-phase-borrows.html](https://rustc-dev-guide.rust-lang.org/borrow-check/two-phase-borrows.html)

[14] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_borrowck/src/lib.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/lib.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/lib.rs)

[15] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_borrowck/src/borrow_set.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/borrow_set.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/borrow_set.rs)

[16] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_borrowck/src/places_conflict.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/places_conflict.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/places_conflict.rs)

[17] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_borrowck/src/path_utils.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/path_utils.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/path_utils.rs)

[18] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_mir_transform/src/elaborate_drops.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/elaborate_drops.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/elaborate_drops.rs)

[19] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_ty_utils/src/abi.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ty_utils/src/abi.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ty_utils/src/abi.rs)

[20] The Rust Project Developers. Rust 1.91.1 Source: RELEASES.md (2025) [https://github.com/rust-lang/rust/blob/1.91.1/RELEASES.md](https://github.com/rust-lang/rust/blob/1.91.1/RELEASES.md)

[21] rust-lang/rust. Issue #54878: Enable noalias annotations (2018) [https://github.com/rust-lang/rust/issues/54878](https://github.com/rust-lang/rust/issues/54878)

[22] rust-lang/rust. Issue #54462: Incorrect code generation for nalgebra's Matrix::swap_rows() (2018) [https://github.com/rust-lang/rust/issues/54462](https://github.com/rust-lang/rust/issues/54462)

[23] rust-lang/rust. Issue #84958: Regression: Miscompilation due to bug in "mutable noalias" logic (2021) [https://github.com/rust-lang/rust/issues/84958](https://github.com/rust-lang/rust/issues/84958)

[24] Niko Matsakis. rust-lang/rust Issue #56254: [NLL] prohibit "two-phase borrows" with existing borrows? (2018) [https://github.com/rust-lang/rust/issues/56254](https://github.com/rust-lang/rust/issues/56254)

[25] Mazdak Farrokhzad (Centril). rust-lang/rust PR #64790: Rest In Peace, AST borrowck (2012-2019) (2019) [https://github.com/rust-lang/rust/pull/64790](https://github.com/rust-lang/rust/pull/64790)

[26] RustSec Advisory Database. RUSTSEC-2021-0031: nano_arena split_at allows obtaining multiple mutable references (CVE-2021-28032) (2021) [https://rustsec.org/advisories/RUSTSEC-2021-0031.html](https://rustsec.org/advisories/RUSTSEC-2021-0031.html)

[27] RustSec Advisory Database. RUSTSEC-2026-0197: cgmath Matrix{2,3,4}::swap_columns undefined behavior for identical indices (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0197.html](https://rustsec.org/advisories/RUSTSEC-2026-0197.html)

[28] RustSec Advisory Database. RUSTSEC-2026-0097: rand ThreadRng unsound with custom logger using rand::rng() (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0097.html](https://rustsec.org/advisories/RUSTSEC-2026-0097.html)

[29] RustSec Advisory Database. RUSTSEC-2020-0073: image Mutable reference with immutable provenance (CVE-2020-35916) (2020) [https://rustsec.org/advisories/RUSTSEC-2020-0073.html](https://rustsec.org/advisories/RUSTSEC-2020-0073.html)

---

[目录](./README.md) · 下一篇：[RS-02｜所有权与借用｜生命周期、亚型与 variance 的编译期推理](./02-lifetimes-variance.md)
