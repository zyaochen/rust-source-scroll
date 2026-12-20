# RS-20｜编译器与规格｜MIR、borrow checker 与 Polonius

> **一句话**：`rustc` 把百余种表面语法糖压进由 14 种语句、9 种终结符构成的 MIR 控制流图，在 `MirPhase` 六阶段单次移交流水线上以 MIR typeck、SCC 区域传播与三路数据流执行借用检查；而 Polonius（`-Zpolonius=next` / Polonius Alpha）将分析视角从「生命周期 = CFG 点集」翻转为「起源 = 贷款集合」，以树内稀疏局部约束图取代外置 Datalog，并与新一代 trait solver（`rustc_next_trait_solver`）汇流于 2026 年 Nightly 默认启用。
>
> 🎯 **这篇文档解决什么问题**：
> - `HashMap::get_mut` 在 `Some` 分支返回引用、`None` 分支插入默认值时，两条路径物理上永不同时执行，NLL 却坚持报 `E0499`；
> - 同一份区间浮点计算代码在 `cargo test` 下全部通过，切到 `cargo build --release` 后却凭空把 `-0.0 == 0.0` 翻成 `false` 并落入 `else` 分支；
> - 为何 `const` / `static` 常量项也要经过 `mir_borrowck`，而 `mir_for_ctfe` 却故意绕开全部 43 槽 MIR 优化管线；
> - Nightly 开启 Polonius Alpha 后，常规 crate 几乎无感知，少数宏生成大函数却出现 2–3× 编译耗时回归，根因与拆分手段在哪。
>
> 使用方式：第 1 章剖析 AST/HIR/THIR/MIR/LLVM 五层管线与 `MirPhase` 六阶段；第 2 章拆解 `rustc_borrowck` 四步求解器、const-eval 双路径与 NLL 流不敏感根源；第 3 章对照 Polonius Legacy（18 张 Datalog 事实表）与树内 Polonius Next/Alpha 局部约束图算法；第 4 章解析 Chalk 到 `rustc_next_trait_solver` 与 borrowck 的边界耦合；第 5 章复盘 Rust 1.41.1、1.80.1、1.96.1 公开事故及 `#47680`/Polonius 尾损推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **MIR 是连接前端语义与后端代码生成的极简 CFG 枢纽**：2015 年经 RFC 1211 引入、2016 年落地 `rustc` [[1]](https://rust-lang.github.io/rfcs/1211-mir.html)[[2]](https://blog.rust-lang.org/2016/04/19/MIR/)。在 Rust 1.91.1 中，整个 MIR 核心语法收敛为 50 个构造子——14 种 `StatementKind`、9 种 `TerminatorKind`、15 种 `Rvalue`、9 种 `ProjectionElem` 与 3 类 `BorrowKind`——经 `Built`、`Analysis`（2 阶段）与 `Runtime`（3 阶段）共 6 个 `MirPhase` 借 `Steal<Body>` 单次移交，并在 `optimized_mir` 编排 43 槽优化 pass（debug 默认 `mir-opt-level=1`，release 默认 `mir-opt-level=2`） [[4]](https://rustc-dev-guide.rust-lang.org/mir/index.html)[[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/lib.rs)。
- **`rustc_borrowck` 以「重编号 → MIR typeck → 区域求解 → 三路数据流」四步运行，并同时守护常规函数与 `const`/`static`**：`mir_borrowck` 在 `MirPhase::Analysis(Initial)` 上将区域重编号为 `RegionVid`，经 SCC 强连通分量缩点与拓扑单遍传播求解 NLL 区域，再复合 `Borrows`、`MaybeUninitializedPlaces`、`EverInitializedPlaces` 三路不动点数据流报错 [[6]](https://rustc-dev-guide.rust-lang.org/borrow-check.html)[[7]](https://rustc-dev-guide.rust-lang.org/borrow-check/region-inference.html)。`const`/`static` 除经 `mir_const_qualif` 检查外亦接受 `mir_borrowck` 区域核验，而 `mir_for_ctfe` 在 drop 展开后即分叉，跳过全部 MIR 优化 [[8]](https://rustc-dev-guide.rust-lang.org/const-eval.html)。
- **NLL 的根本天花板在于流不敏感，在 Problem Case #3 中把贷款活跃面放大了 37.5%**：RFC 2094 的 `OutlivesConstraint` 在 SCC 传播阶段丢失 CFG 位置信息 [[3]](https://rust-lang.github.io/rfcs/2094-nll.html)。在 8 节点 `get_default` 控制流图中，`Some` 分支的 `'1: 'r` 约束被迫污染整个函数（8/8 点，100.0%），使 `None` 分支 3 个点全部误判活跃并触发 `E0499`；流敏感 Polonius 仅令贷款存活于 `Some` 路径 5/8 点（62.5%），`None` 分支存活 0 点 [[13]](https://blog.rust-lang.org/inside-rust/2023/10/06/polonius-update/)。
- **Polonius 历经「外置 Datalog → 树内局部约束图」两代重构，于 2026 年 8 月在 Nightly 默认开启 Alpha**：2018 年原型（Rust 1.91.1 `-Zpolonius=legacy`）向 Datafrog 导出 18 张 `.facts` 关系表，逐点子集闭包上界达 $`O(|P| \cdot |O|^2)`$，1,200 点巨型函数最坏可达 308.99 MiB（约 309.0 MiB）而难以实用 [[10]](https://smallcultfollowing.com/babysteps/blog/2018/04/27/an-alias-based-formulation-of-the-borrow-checker/)[[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)。2023 年改道树内实现（Rust 1.91.1 `-Zpolonius=next`），以 `LocalizedNode(region, point)` 加 `logical_edges` 虚拟化全点约束，将物理边数较 Legacy 压缩 23.5×–1,562.5×，2026 年 8 月 4 日作为 Polonius Alpha 默认登陆 Nightly（极端高借用密度 crate 仍见 2–3× 尾损） [[11]](https://smallcultfollowing.com/babysteps/blog/2023/09/22/polonius-part-1/)[[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/polonius/mod.rs)[[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)。
- **新一代 trait solver 与 MIR 优化器共同决定编译器的健全性与正确性边界**：源于 Chalk 探路的共享 crate `rustc_next_trait_solver` 自 Rust 1.84 起接管 coherence，于 2026 年 8 月 21 日默认登陆 Nightly 全局路径（修逾 200 个 issue、`datafusion` 编译快超 8×）并与 Polonius 联跑阻塞 CI [[9]](https://rustc-dev-guide.rust-lang.org/solve/trait-solving.html)[[14]](https://blog.rust-lang.org/inside-rust/2024/12/04/trait-system-refactor-initiative/)[[16]](https://blog.rust-lang.org/2026/08/21/enabling-next-solver-on-nightly/)。与此同时，Rust 1.41.1（`static` borrowck 漏检）、1.80.1（`JumpThreading` 浮点位模式误折叠）与 1.96.1（`SimplifyComparisonIntegral` 误删赋值）三次点版本紧急修复证明：MIR 类型校验与优化 pass 的任一前提失守都会直接撕裂安全承诺 [[20]](https://blog.rust-lang.org/2020/02/27/Rust-1.41.1/)[[21]](https://blog.rust-lang.org/2024/08/08/Rust-1.80.1/)[[23]](https://blog.rust-lang.org/2026/06/30/Rust-1.96.1/)。

沿着「结构、时序、成本、演进」四维，本篇落在全书「编译器与规格」层：拆解 MIR CFG 与 `LocalizedOutlivesConstraint` 的编译期结构，追踪 `MirPhase` 与 `mir_borrowck` 四步时序，以 `calc/20.py` 复算 Problem Case #3 覆盖率、三代求解器图规模压缩倍率、IEEE 754 位模式与 2–3× 尾损下的 CI 增量成本，并串起 Rust 1.0 至 1.91.1 源码基线及 2026 年 8 月 Nightly 演进（核查以 Rust 1.91.1 源码、`rustc-dev-guide` 与 Rust 官方博客为准）。边界：用户侧 Move/借用冲突/两阶段借用规则归 [RS-01](./01-ownership-borrow-nll.md)，variance 数学推导归 [RS-02](./02-lifetimes-variance.md)，`ElaborateDrops` 析构顺序归 [RS-03](./03-drop-raii-destructors.md)，coherence 与 Rust 1.84 新 solver 挂起复盘归 [RS-07](./07-trait-coherence-orphan.md)，单态化代码膨胀归 [RS-08](./08-generics-monomorphization.md)，宏展开阶段归 [RS-22](./22-macros-decl-proc.md)，Go 编译前端与逃逸分析对照见 [GS-01](https://zyaochen.github.io/go-source-scroll/01-compile-frontend/) 与 [GS-03](https://zyaochen.github.io/go-source-scroll/03-escape-analysis/)。

![借用检查四代演进：从 AST 词法走向图可达 Polonius](assets/20-mir-borrow-checker/fig-01.svg)

| 章节 | 回答的工程与编译问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何 `rustc` 在 HIR 与 LLVM 之间插入 THIR 和 MIR | 五层管线、50 个 MIR 构造子、`MirPhase` 6 阶段、`Steal<Body>`、43 槽优化 | `--emit=mir`、`-Zdump-mir=all` |
| 第 2 章 | `mir_borrowck` 内部如何求解 NLL，为何 `const` 也要借用检查 | `replace_regions_in_mir`、SCC 拓扑传播、三路数据流、`mir_for_ctfe` 隔离 | `-Zdump-mir=nll`、`regioncx.scc.dot` |
| 第 3 章 | Polonius 为何放弃 Datalog 改写树内图可达，为何仍有尾损 | 18 张 `.facts`、`LocalizedNode`、`logical_edges` 虚拟化、方差定向边、单贷 DFS | `-Zpolonius=next`、`-Znll-facts` |
| 第 4 章 | 新 trait solver 为何被称为 1.0 以来最大改写，怎么和 Polonius 接驳 | `rustc_next_trait_solver`、`NextSolverConfig`、高阶约束下沉、双轨 CI | `-Znext-solver`、`-Zself-profile` |
| 第 5 章 | MIR 校验与优化 pass 在真实发布中出过哪些健全性与误编译故障 | Rust 1.41.1 `static` 漏洞、1.80.1 浮点误折叠、1.96.1 误删赋值、`#47680` 与 MSRV | `-Zmir-opt-level=0`、`cargo-bisect-rustc` |
| 第 6 章 | 遇到疑似误编译、NLL 假阳性或 Polonius 耗时回归怎么查 | 12 项量化核查、MIR diff 二分与 Nightly 预检门禁 | `-Zdump-mir`、`cargo build --timings` |

---

## 第 1 章 · MIR 的地位与结构：从 AST/HIR/THIR 到六阶段 CFG

Rust 1.0 发布时并没有 MIR，编译器直接把带宏展开后的高阶语法树降级为 LLVM IR；当非词法生命周期（NLL）、增量编译与 `const fn` 编译期求值陆续提上日程，高阶语法树上百种嵌套控制流与隐式析构规则让数据流分析难以为继 [[1]](https://rust-lang.github.io/rfcs/1211-mir.html)[[2]](https://blog.rust-lang.org/2016/04/19/MIR/)。2015 年 RFC 1211 确立了中层中间表示 MIR（Mid-level Intermediate Representation），此后十年的 Rust 编译器几乎所有核心演进都围绕它展开。

### 1.1 五层编译管线（AST → HIR → THIR → MIR → LLVM IR）与各层分工

在 Rust 1.91.1 中，一段源码从字符流走到机器码要穿越五层 IR，每一层只保留下一阶段必需的抽象粒度 [[4]](https://rustc-dev-guide.rust-lang.org/mir/index.html)[[5]](https://rustc-dev-guide.rust-lang.org/thir.html)：

| 层级 | 对应 crate（Rust 1.91.1） | 数据形态 | 承担的核心职责 |
|---|---|---|---|
| AST | `rustc_ast` / `rustc_expand` | 源码忠实语法树 | 词法/语法解析、属性与宏展开（详见 [RS-22](./22-macros-decl-proc.md)） |
| HIR | `rustc_hir` / `rustc_hir_typeck` | 去糖树（唯一 `HirId`） | 名称解析、`for`/`while`/`?` 初步去糖、函数体类型推断与 trait 解析 |
| THIR | `rustc_mir_build::thir` | 全类型化树（原 HAIR） | 方法解析完毕、显式自动解引用/强转、模式穷尽性检查、`check_unsafety` 与 `check_tail_calls` |
| MIR | `rustc_middle::mir` / `rustc_borrowck` / `rustc_mir_transform` | 显式类型 CFG | 借用检查（NLL/Polonius）、常量求值（CTFE）、Drop 展开、协程状态机变换、中层优化 |
| LLVM IR | `rustc_codegen_llvm`（或 Cranelift/GCC 后端） | SSA 机器级 IR | 单态化代码生成（[RS-08](./08-generics-monomorphization.md)）、目标相关优化与机器码发射 |

THIR（Typed High-level IR，早期称 HAIR）常被忽略，却在 `compiler/rustc_mir_build/src/` 里承担着关键的「防污染闸门」角色：它紧接 HIR typeck 之后按需生成，把所有隐式 `Deref` 强制转换、自动引用（auto-ref）、操作符重载与方法接收者形态全部显式化，同时在降级到 MIR 之前独立跑完模式匹配穷尽检查、`check_unsafety.rs` 不安全操作审计与 `check_tail_calls.rs` 显式尾调用核验 [[5]](https://rustc-dev-guide.rust-lang.org/thir.html)。

拆出 THIR 带来直接工程收益：`builder/build_mir` 无需在生成基本块时反查 HIR 类型推断表或处理复杂的自动解引用链，只需专心把全类型化树状表达式摊平为有向控制流图；与此同时，借用检查器拿到的 MIR 已经剥离了所有语法糖与模式穷尽性分支干扰。相比之下，Go 编译器在单遍 AST 降级至 SSA 过程中把逃逸分析放在前端树上做（详见《Go 源码长卷》[GS-01](https://zyaochen.github.io/go-source-scroll/01-compile-frontend/) 与 [GS-03](https://zyaochen.github.io/go-source-scroll/03-escape-analysis/)），因为 Go 有 GC 兜底而无需做路径精确的借用互斥；Rust 坚持零 GC 内存安全，就不得不引入独立的 CFG 中层来承接密集的流分析。

### 1.2 MIR 的极简 CFG 物理剖面：`Body`、`Place`、14 语句与 9 终结符

MIR 的顶层容器是定义在 `compiler/rustc_middle/src/mir/mod.rs` 的 `Body<'tcx>`，每个函数、闭包、协程、元组构造器（`adt_ctor`）或常量项都对应一份独立的 `Body` [[4]](https://rustc-dev-guide.rust-lang.org/mir/index.html)：

```rust
// compiler/rustc_middle/src/mir/mod.rs & syntax.rs (Rust 1.91.1 精简)
pub struct Body<'tcx> {
    pub basic_blocks: BasicBlocks<'tcx>,    // 有向 CFG，每块含线性 statements + 1 个 terminator
    pub phase: MirPhase,                    // 当前所处方言与阶段（3 大方言共 6 态）
    pub local_decls: IndexVec<Local, LocalDecl<'tcx>>, // _0 返回值，_1..=arg_count 参数，其余局部/临时
    pub arg_count: usize,
    pub coroutine: Option<Box<CoroutineInfo<'tcx>>>,   // 协程/async 状态机元信息
    pub tainted_by_errors: Option<ErrorGuaranteed>,    // 上游错误污染标记，阻断下游级联 ICE
    // ... var_debug_info / user_type_annotations / required_consts / mentioned_items
}

pub struct Place<'tcx> {
    pub local: Local,                       // 紧凑整数索引 (_0, _1, ...)
    pub projection: &'tcx List<PlaceElem<'tcx>>, // 9 种 ProjectionElem 构成的访问路径
}
```

MIR 之所以极易做数据流与借用分析，在于它砍掉了几乎全部嵌套表达式——任何复合运算都会被拆解为中间临时槽（`_3`, `_4`, ...）上的原子赋值。由 `calc/20.py` 对照 Rust 1.91.1 `compiler/rustc_middle/src/mir/syntax.rs` 逐一计数，整套 MIR 核心语法仅由 50 个构造子构成：

| 语法维度 | Rust 1.91.1 变体数 | 核心代表变体 | 设计用意 |
|---|---:|---|---|
| `StatementKind` | 14 | `Assign`、`StorageLive`/`StorageDead`、`FakeRead`、`AscribeUserType`、`Retag`、`SetDiscriminant`、`Deinit`、`BackwardIncompatibleDropHint` | 仅在基本块内部顺序执行，绝不改变控制流 |
| `TerminatorKind` | 9 | `Goto`、`SwitchInt`、`Call`、`Drop`、`Return`、`UnwindResume`、`UnwindTerminate`、`Unreachable`、`TailCall` | 每个基本块末尾唯一出口，显式刻画正常边与 panic 展开清理边 |
| `Rvalue` | 15 | `Use`、`Ref`、`RawPtr`、`BinaryOp`、`UnaryOp`、`Cast`、`Aggregate`、`Discriminant`、`Len`、`ShallowInitBox` | 仅作 `Assign` 右值，原子化所有读写与借用点 |
| `ProjectionElem` | 9 | `Deref`、`Field`、`Index`、`ConstantIndex`、`Subslice`、`Downcast`、`OpaqueCast`、`UnwrapUnsafeBinder`、`Subtype` | 统一表达结构体字段、数组下标与枚举变体投影，供 `places_conflict` 与 `MovePath` 消费 |
| `BorrowKind` | 3 | `Shared`、`Fake(Deep\|Shallow)`、`Mut { Default\|TwoPhaseBorrow\|ClosureCapture }` | 把匹配守卫防篡改、两阶段借用与闭包唯一借用直接编码进 MIR |

在 `StatementKind` 的 14 个变体中，有三类「只给分析器看、运行时不生成机器码」的特殊语句最容易在初次阅读 `--emit=mir` 输出时造成困惑：

- **`FakeRead` 与 `AscribeUserType`**：表面 Rust 的 `match` 守卫或 `let x: &'a T = ...;` 类型标注在去糖后原本可能失去局部约束线索，`build_mir` 刻意插入这两类伪语句，迫使 `mir_borrowck` 在对应 CFG 点强制校验借用活性与用户指定的生命周期关系；待 borrowck 结束，下游 `CleanupPostBorrowck` 会将它们彻底抹除。
- **`StorageLive` / `StorageDead`**：显式标记每个局部变量槽位何时在栈帧上进入和离开生命周期。借用检查器借此拦截超出作用域的悬垂引用，LLVM 代码生成后端则将其译为 `llvm.lifetime.start` / `llvm.lifetime.end` 内建指令以复用不相交局部变量的栈空间。
- **`Retag`**：由 `AddRetag` pass 注入，运行时零开销，专门供 Miri（Stacked Borrows / Tree Borrows 别名模型）在引用创建、函数入口与重借用边界刷新指针标签，用来捕捉手写 `unsafe` 里的静默别名 UB。

而在 `TerminatorKind` 的 9 个变体中，`Call` 与 `Drop` 都携带两条出边：正常返回的 `target` 基本块，以及发生 panic 栈展开时的 `unwind` 清理基本块（最终汇向 `UnwindResume` 或 `UnwindTerminate`）。正是这种「把异常路径显式画成 CFG 边」的表示方式，使借用检查器无需任何特殊分支逻辑，就能自动检查 panic 展开期间执行 `Drop` 时是否存在非法借用或二次释放。

![MIR Body 物理剖面：基本块、局部槽与显式清理边](assets/20-mir-borrow-checker/fig-02.svg)

### 1.3 六阶段 `MirPhase` 流水线与 `Steal<Body>` 单次移交、MIR 优化级别

MIR 在 `rustc` 内部并非静态不变的数据，而是随着查询系统（query system）推进经历 3 大方言、6 个子阶段。核查 Rust 1.91.1 `compiler/rustc_middle/src/mir/mod.rs:96` 与 `compiler/rustc_mir_transform/src/lib.rs` [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/lib.rs)：

| `MirPhase` 阶段 | 阶段索引 | 所属 query | 关键 pass 与语义状态变化 |
|---|---:|---|---|
| `Built` | (1, 1) | `mir_built` | `build_mir` 产出原始 CFG；运行 `CheckForceInline`/`CheckPackedRef` 等 MIR lint、`SimplifyCfg::Initial`、`SanityCheck` |
| `Analysis(Initial)` | (2, 1) | `mir_promoted` | 先确保 `mir_const_qualif` 完成；`steal()` 接管后运行 `PromoteTemps` 拆出 `Promoted` 体；**`mir_borrowck` 在此阶段执行** |
| `Analysis(PostCleanup)` | (2, 2) | `mir_drops_elaborated_and_const_checked` | 先强制执行 `tcx.mir_borrowck`，再 `steal()` 接管并运行 `CleanupPostBorrowck` 清除 `FakeRead` 与假边 |
| `Runtime(Initial)` | (3, 1) | `mir_drops_elaborated_and_const_checked` | 运行 `ElaborateDrops`、`AddRetag`、`ElaborateBoxDerefs`、`coroutine::StateTransform`；**`mir_for_ctfe` 在此分叉** |
| `Runtime(PostCleanup)` | (3, 2) | `optimized_mir` | 运行 `LowerIntrinsics`、`RemovePlaceMention`、`SimplifyCfg::PreOptimizations`，并清空 `local_info` 释放诊断内存 |
| `Runtime(Optimized)` | (3, 3) | `optimized_mir` | 跑完 `run_optimization_passes` 编排的 43 槽优化管线（42 步 pass + `Marker("PreCodegen")`），移交后端代码生成 |

整条查询链的核心内存控制原语是 `Steal<Body<'_>>`（`rustc_data_structures::steal::Steal`）：每个阶段把产出的 `Body` 包在 `Steal` 里缓存于查询表，允许多个只读分析查询并发 `borrow()`，但下一阶段变换查询通过 `steal()` 一次性夺走所有权并在原地修改，省去了跨阶段深拷贝大型 CFG 的堆开销。一旦某查询顺序写错、试图在被 `steal()` 之后再次读取旧阶段，编译器直接触发 ICE——例如 `mir_drops_elaborated_and_const_checked` 在调用 `mir_promoted(def).steal()` 前，先显式调用 `tcx.mir_borrowck(...)`（`lib.rs:501`），从类型与运行时双重锁死了「未通过借用检查绝不进入 Drop 展开与优化」的硬不变量 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/lib.rs)。

在 `Runtime(Optimized)` 阶段，`run_optimization_passes`（`lib.rs:653`）共编排了 43 个槽位（42 个变换/整理 pass 与末尾 `PreCodegen` 标记），其执行顺序有着严密的前后依赖：

1. **UB 检查前置（槽 1–3）**：在任何优化可能把未定义行为消除之前，先行插入 `CheckAlignment`、`CheckNull`、`CheckEnums` 运行时检查。
2. **内联与死代码剪枝（槽 4–13）**：先执行 `LowerSliceLenCalls`、`InstSimplify::BeforeInline` 瘦身，再跑 `ForceInline` 与 `Inline`，随后用 `RemoveStorageMarkers`、`RemoveZsts`、`RemoveUnneededDrops`、`UnreachableEnumBranching` 清理内联后暴露出的零大小操作与不可达枚举分支。
3. **数据流与控制流重度优化（槽 14–38）**：依次执行 `ReferencePropagation`、`ScalarReplacementOfAggregates`（SROA）、`DeadStoreElimination`、`GVN`（全局值编号）、`MatchBranchSimplification`、`DataflowConstProp`、`JumpThreading`、`SimplifyComparisonIntegral`、`DestinationPropagation`、`CopyProp` 与 `RenameReturnPlace`（NRVO）。
4. **代码生成前整理（槽 39–43）**：`EnumSizeOpt { discrepancy: 128 }` 压缩超大枚举拷贝、`CriticalCallEdges` 补齐关键调用边保护，最后经可选 `ReorderBasicBlocks`/`ReorderLocals` 抵达 `PreCodegen`。

控制这 43 槽开关密度的核心旋钮是 `compiler/rustc_session/src/session.rs:594` 的 `mir_opt_level()`：

```rust
// compiler/rustc_session/src/session.rs:594 (Rust 1.91.1)
pub fn mir_opt_level(&self) -> usize {
    self.opts
        .unstable_opts
        .mir_opt_level
        .unwrap_or_else(|| if self.opts.optimize != OptLevel::No { 2 } else { 1 })
}
```

当用户未手动覆盖 `-Zmir-opt-level` 时，`opt-level = 0`（debug）默认 `mir_opt_level = 1`，而任意非零优化档（`--release`、`-C opt-level=1/2/3/s/z`）默认 `mir_opt_level = 2`。诸如 `JumpThreading`（`jump_threading.rs:64`）与 `GVN` 等复杂优化 pass 均以 `sess.mir_opt_level() >= 2` 为开启门槛——这意味着日常 `cargo test` 根本没有触碰 `mir-opt-level=2` 里的那批激进变换，也为第 5.2 节的 release 专属误编译埋下了测试盲区。

![MirPhase 六阶段状态迁徙与 CTFE/代码生成分叉](assets/20-mir-borrow-checker/fig-03.svg)

---

## 第 2 章 · `rustc_borrowck` 内部求解器：MIR Typeck、SCC 区域推断与双路径校验

把表面语法降成 MIR 后，`rustc_borrowck` 并不直接信任 HIR 阶段推出来的生命周期——HIR 阶段只校验类型形状，根本不知道控制流里哪个变量在哪一行最后一次被读取。借用检查器会在 MIR 上以全新的区域变量从零重建约束体系。

### 2.1 `mir_borrowck` 的四步执行时序与三路数据流复合域

在 Rust 1.91.1 的 `compiler/rustc_borrowck/src/lib.rs` 中，每个类型检查根（函数、`const`/`static` 及其内嵌的所有闭包、协程与 `promoted` 常量体）都通过 `BorrowCheckRootCtxt::do_mir_borrowck` 走完四步闭环 [[6]](https://rustc-dev-guide.rust-lang.org/borrow-check.html)[[7]](https://rustc-dev-guide.rust-lang.org/borrow-check/region-inference.html)：

```rust
// compiler/rustc_borrowck/src/lib.rs & nll.rs (Rust 1.91.1 核心调用链精简)
// Step 1: 拷贝 mir_promoted 体，剥离旧区域，提取 UniversalRegions 并为其余区域分配 RegionVid
let universal_regions = nll::replace_regions_in_mir(&infcx, &mut body_owned, &mut promoted);
let move_data = MoveData::gather_moves(body, tcx, |_| true);
let borrow_set = BorrowSet::build(tcx, body, locals_are_invalidated_at_exit, &move_data);

// Step 2: MIR Typeck 收集 OutlivesConstraint、TypeTest、LivenessValues 与闭包外传约束
let MirTypeckResults { constraints, universal_region_relations, polonius_context, .. } =
    type_check::type_check(root_cx, &infcx, body, &promoted, universal_regions, ...);

// Step 3: 区域求解（NLL 走 SCC 拓扑单遍传播；Polonius 走局部图可达或 Legacy Datafrog）
let nll::NllOutput { regioncx, polonius_output, nll_errors, polonius_diagnostics, .. } =
    nll::compute_regions(root_cx, &infcx, body, ..., constraints, polonius_facts, polonius_context);

// Step 4: 三路不动点数据流 + 逆后序（RPO）遍历基本块报出冲突与未初始化错误
let (mut flow_analysis, flow_entry_states) =
    get_flow_results(tcx, body, &move_data, &borrow_set, &regioncx);
visit_results(body, traversal::reverse_postorder(body).map(|(bb, _)| bb),
    &mut flow_analysis, &flow_entry_states, &mut mbcx);
```

四步各有严密的分工：

1. **区域重编号（`replace_regions_in_mir`）**：借用检查器克隆 `mir_promoted` 产出的 `Body`（保证不污染下游 `mir_drops_elaborated_and_const_checked` 即将 `steal()` 的原件），先抽取函数签名与闭包捕获里的自由区域（universal regions，第 0 号固定为 `'static`），再把函数体里所有局部生命周期抹平并替换为全新的推演变量 `RegionVid`（如 `'?1`、`'?2`） [[7]](https://rustc-dev-guide.rust-lang.org/borrow-check/region-inference.html)。同时扫描全部 `Rvalue::Ref` 构建 `BorrowSet`（给每笔借用分配唯一 `BorrowIndex`，形如 `bw0`、`bw1`）以及 `MoveData` 移动路径树。
2. **MIR Typeck 与活跃度采集（`type_check::type_check`）**：重新遍历每条 MIR 语句与终结符，校验左右值类型匹配、用户标注（`AscribeUserType`）与 trait 约束，借此沉淀三类产物：一是点或全函数级别的 `OutlivesConstraint`（`sup: sub`）；二是类型生命周期测试 `TypeTest`（如 `T: 'x`）；三是由 `liveness::generate` 算出的 `LivenessValues`——用稀疏区间矩阵 `SparseIntervalMatrix<RegionVid, PointIndex>` 记录每个区域变量在哪些 CFG 点处于存活态。
3. **SCC 拓扑区域求解（`RegionInferenceContext::solve`）**：在 `compiler/rustc_borrowck/src/region_infer/mod.rs:551`，求解器将 `OutlivesConstraint` 构成的有向图缩点为强连通分量 DAG（`Sccs<RegionVid, ConstraintSccIndex>`），因为互相 `outlives`（`'a: 'b` 且 `'b: 'a`）的区域必然拥有完全相同的点集值。缩点后 `propagate_constraints` 无需迭代，仅按 SCC 拓扑序单遍并入后继值 `self.scc_values.add_region(scc_a, scc_b)`，再验证 `TypeTest` 与自由区域之间是否出现了签名未允许的额外 `outlives`（若为闭包，则打包为 `ClosureRegionRequirements` 回传给外层创建函数校验）。
4. **三路数据流分析（`dataflow.rs` 的 `Borrowck` 复合域）**：区域求解结束后，`OutOfScopePrecomputer` 沿每笔借用的保留点（`reserve_location`）做一次 CFG 搜索，找出其区域首次不包含的边界点 `borrows_out_of_scope_at_location`。随后分别对三条独立数据流跑 `iterate_to_fixpoint`：`Borrows`（活跃借用位集）、`MaybeUninitializedPlaces`（可能未初始化/已移动路径）与 `EverInitializedPlaces`（曾被赋值路径，用于拦截对不可变绑定的二次赋值），最后沿逆后序（RPO）逐句调用 `check_access_for_conflict` 输出精准诊断。

值得留意第 3 步的一个内存优化细节：`RegionInferenceContext` 并不为每一个 `RegionVid` 单独存一份点集位向量，而是通过 `scc_values: RegionValues<ConstraintSccIndex>` 按 SCC 粒度存储。对于拥有大量临时变量的 Rust 函数，缩点通常把区域变量压缩至原数量的约 35%，再用紧凑区间集合 `SparseIntervalMatrix` 编码连续基本块内的点下标，因此标准 NLL 在 500 点规模的大函数里仅需约 1,764 B 即可存完整个区域矩阵（`calc/20.py` 算例）。

![mir_borrowck 四阶段时序：重编号、约束求解与三路数据流](assets/20-mir-borrow-checker/fig-04.svg)

### 2.2 两种 borrowck 路径：常规函数体与 `const`/`static`/`promoted` 校验的分工

在 `rustc` 里，借用检查并非只服务于运行时 `fn`。编译期求值与全局静态项同样可能借用局部临时值、制造悬垂引用或违反内部可变性规则，因此编译器把检查拆成两条协同路径 [[8]](https://rustc-dev-guide.rust-lang.org/const-eval.html)[[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/lib.rs)：

| 维度 | 常规函数 / 闭包（type-check borrowck） | `const` / `static` / `const fn` / `promoted`（const-eval 协同路径） |
|---|---|---|
| 前置合法性校验 | 无 `mir_const_qualif` | `mir_built` 后、盗取前必跑 `mir_const_qualif`（`rustc_const_eval::check_consts::check::Checker`），判定 `HasMutInterior`、`NeedsDrop` 与递归 const 稳定性 |
| 区域活跃度粒度 | `LivenessValues::with_specific_points`，按 CFG 每个 `PointIndex` 精确记录区间 | 主 `const`/`static` 体走常规 `mir_borrowck`；`promoted` 提升体用 `LivenessValues::without_specific_points`，只追踪「哪些区域存活」不细分到点 |
| 移动与析构校验 | 完整三路数据流 + `ElaborateDrops` | `lib.rs:462` 对每个 `promoted` 额外跑 `MoveVisitor` 拦截数组元素移出（如 `&([S][0])`）；可选开启 `const_precise_live_drops` 提前做 drop 展开检查 |
| 下游执行载体 | 经 43 槽 `optimized_mir` 进 LLVM 代码生成 | 从 `mir_drops_elaborated_and_const_checked` 分叉入 `mir_for_ctfe`，仅加 `CtfeLimit`，由 Miri 血统解释器 `InterpCx` 执行 |

这条双路径划分背后有两层关键的工程设计：

- **常量提升体（`promoted`）的轻量豁免与防线**：当你写 `let r: &'static u32 = &(1 + 2);` 时，`PromoteTemps` 会把 `1 + 2` 抽成一份独立的 `Promoted` MIR 体放到只读段。`promoted` 的 CFG 极小且无复杂分支，因此 `region_infer/values.rs:74` 专设了 `LivenessValues::without_specific_points`，省去逐点活跃矩阵构造，只核验存活区域集合；但因为提升体里仍可能写出 `&([S][0])` 这类从定长数组按值移出非 `Copy` 元素的非法操作，`rustc_borrowck/src/lib.rs:462` 仍专门对每个 `promoted_body` 跑一遍 `MoveVisitor` 拦截。
- **const generics 与 CTFE 的优化隔离**：const generics（如 `[u8; N + 1]` 里的匿名常量 `AnonConst`）与 `const fn` 共享 `mir_for_ctfe` 解释器，而 `inner_mir_for_ctfe`（`rustc_mir_transform/src/lib.rs:466`）直接从 `mir_drops_elaborated_and_const_checked` 接管 `Body`（对 `const`/`static` 直接 `steal()`，对可兼用于运行时的 `const fn` 则 `clone()` 一份副本），再挂上 `CtfeLimit` 防死循环，刻意跳过全部 43 槽 `optimized_mir` 优化 pass [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/lib.rs)。这保证了编译期求值结果完全由未经优化的确定性语义决定，避免「同一段 `const` 表达式在 debug 与 release 下算出不同数组长度」的灾难。反过来，若 `static` 项在 `mir_borrowck` 的 typeck 环节出现遗漏（如第 5.1 节 Rust 1.41.0 事故），非 `'static` 栈引用便会直接穿透进全局静态变量。

### 2.3 区域图压缩与 NLL 流不敏感的数学根源

NLL 相比 Rust 1.0 词法借用检查是一次巨幅解放（详见 [RS-01](./01-ownership-borrow-nll.md) 第 3 章），却在设计之初就留下了一个结构性盲区——RFC 2094 附录称之为 **Problem Case #3（跨函数条件控制流返回引用）** [[3]](https://rust-lang.github.io/rfcs/2094-nll.html)[[13]](https://blog.rust-lang.org/inside-rust/2023/10/06/polonius-update/)：

```rust
// RFC 2094 Problem Case #3 / Inside Rust Polonius update (2023-10-06)
fn get_default<'r, K: Hash + Eq + Copy, V: Default>(
    map: &'r mut HashMap<K, V>,
    key: K,
) -> &'r mut V {
    match map.get_mut(&key) {          // L0 = &mut *map，返回 Option<&'1 mut V>
        Some(value) => value,          // 要求 '1: 'r（其中 'r 为全函数 universal region）
        None => {
            map.insert(key, V::default()); // NLL 报 E0499：认为 L0 在此仍存活
            map.get_mut(&key).unwrap()
        }
    }
}
```

把这段代码摊平为简化的 4 基本块、8 语句点 MIR 控制流图，就能一眼看穿 NLL 的失准机制：

```text
bb0:
  P0: _3 = &'1 mut (*_1);              // 发起贷款 L0，关联推演区域 '1
  P1: _4 = HashMap::get_mut(_3, &_2);  // 返回 Option<&'1 mut V>，随后 SwitchInt(discriminant(_4))
      ├── Some => bb1
      └── None => bb2

bb1 (Some):
  P2: _5 = ((_4 as Some).0: &'1 mut V);
  P3: _0 = move _5;                    // 赋值到返回值 _0: &'r mut V，生成约束 '1: 'r
  P4: return;

bb2 (None):
  P5: // 入口点：_4 / _5 在此均已死亡，无任何变量持有 '1
  P6: _6 = &'2 mut (*_1);              // map.insert 发起新贷款 L1，检查是否与 L0 冲突
  P7: _0 = HashMap::get_mut(...).unwrap(); return;
```

症结在于 NLL 的 `OutlivesConstraint` 求解是流不敏感（flow-insensitive）的：

1. 在 `bb1` 的 `P3` 处，`_0 = move _5` 产生约束 `'1: 'r`。
2. 在 `RegionInferenceContext::propagate_constraints` 求解阶段，约束图里只有节点 `'1` 与 `'r`，没有附加「这条约束仅在 `P3` 成立」的位置维度。因为 `'r` 是函数签名的 universal region，默认包含函数 CFG 全部 8 个点（`P0..=P7`）以及函数出口 `end('r)`；沿 `'1 → 'r` 传播后，`'1` 被迫吞下整个 CFG 的全部 8 个点。
3. 等到第 4 步 `OutOfScopePrecomputer` 计算 `L0` 何时出界时，它只查「`'1` 是否包含点 `P5`/`P6`」。答案是肯定的，于是 `Borrows` 数据流认定 `L0` 在 `None` 分支里一路活到 `P6`，与 `map.insert` 的新可变借用 `L1` 迎面相撞，抛出 `E0499`。

由 `calc/20.py` 对这个 4 基本块、8 语句点 CFG 的精确追踪对照如下：

| 求解器模型 | 贷款 `L0` 覆盖点数 | 占总 CFG 点比例 | `None` 分支（`P5–P7`）存活点数 | `P6`（`map.insert`）判定 |
|---|---:|---:|---:|---|
| NLL（流不敏感 SCC 点集） | 8 / 8 | 100.0% | 3 / 3 | 冲突报错 `E0499` |
| Polonius（流敏感贷款传播） | 5 / 8 | 62.5% | 0 / 3 | 合法放行（活跃面缩减 37.5%） |

更极简的触发样本甚至不需要 `HashMap`——2026 年 8 月 Rust 官方博客给出的最小复现仅 4 行：`fn reborrow(a: &mut u8) -> &mut u8 { let b = &mut *a; if true { b } else { a } }` [[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)。只要在一个分支返回派生引用、在另一分支重新使用原借用源，NLL 的全局 SCC 传播就会无差别地把借用污染到互斥的另一分支。

---

## 第 3 章 · Polonius 两代架构：从 Datafrog Datalog 到树内图可达性（`-Zpolonius=next` / Polonius Alpha）

为了彻底消除 NLL 的流不敏感盲区，Rust 团队花了八年时间走了两段截然不同的工程路线：第一代用 Datalog 验证了数学完备性却在性能上撞墙，第二代抛弃外置引擎、把流敏感模型压缩成树内稀疏图可达性问题，最终在 2026 年迎来 Nightly 默认启用。

### 3.1 心智模型翻转：从「生命周期 = CFG 点集」到「起源 = 贷款集合」

2018 年 4 月，Niko Matsakis 在《An alias-based formulation of the borrow checker》中提出了后来命名为 Polonius 的核心翻转 [[10]](https://smallcultfollowing.com/babysteps/blog/2018/04/27/an-alias-based-formulation-of-the-borrow-checker/)：

- **NLL 视角**：每个生命周期 `'a` 是一个 CFG 代码点集合，求解目标是找到满足全部 `'a: 'b` 的最小点集；只要某条借用的区域包含点 `P`，该借用在 `P` 点就活跃。
- **Polonius 视角**：把 `'a` 重命名为起源（Origin），其含义是一个借用贷款（Loan）集合——即「该引用在当前程序点可能源自哪几笔 `&`/`&mut` 借用」。约束 `'a: 'b` 不再代表点集包含，而是代表数据流子集关系 `'a ⊆ 'b`（起源 `'a` 所含的贷款会流进 `'b`）。

视角翻转后，`get_default` 的死结迎刃而解：`P0` 处 `L0` 进入起源 `'1`。沿着 `bb0 → bb1 (Some)` 路径，`'1` 在 `P2`、`P3` 存活，并在 `P3` 通过局部子集边 `'1@P3 → 'r@P3` 把 `L0` 传给返回起源 `'r`；而在 `bb0 → bb2 (None)` 这条边上，离开 `P1` 进入 `P5` 时，没有任何在 `P5` 仍活跃的变量携带着起源 `'1` 或包含 `L0` 的其他起源——贷款 `L0` 无法穿过 `P1 → P5` 边，在 `P5` 入口瞬间死亡，因此 `P6` 处的 `map.insert` 畅通无阻。

![get_default 在 NLL 与 Polonius 下的贷款传播时序对比](assets/20-mir-borrow-checker/fig-05.svg)

### 3.2 第一代 `-Zpolonius=legacy`：18 张 Datalog 事实表与性能撞墙

第一代实现（在 Rust 1.91.1 中仍以 `-Zpolonius=legacy` 保留，源码位于 `compiler/rustc_borrowck/src/polonius/legacy/`）将 `rustc` 变成事实发射器，把整个借用检查委托给外部 crate `polonius-engine`（底层使用基于增量半朴素求值的 Datafrog Datalog 引擎）。

核查 Rust 1.91.1 `compiler/rustc_borrowck/src/polonius/legacy/facts.rs`，`RustcFacts` 定义了 5 种整型 `Atom`（`Origin = PoloniusRegionVid`、`Loan = BorrowIndex`、`Point = LocationIndex`、`Variable = Local`、`Path = MovePathIndex`），在开启 `-Zpolonius=legacy` 或 `-Znll-facts` 时向引擎导出 18 张输入事实表：

- **借用与子集核心（6 张）**：`loan_issued_at`、`universal_region`、`cfg_edge`、`loan_killed_at`、`subset_base`、`loan_invalidated_at`；
- **变量活跃度与析构（5 张）**：`var_used_at`、`var_defined_at`、`var_dropped_at`、`use_of_var_derefs_origin`、`drop_of_var_derefs_origin`；
- **移动路径与占位符（7 张）**：`child_path`、`path_is_var`、`path_assigned_at_base`、`path_moved_at_base`、`path_accessed_at_base`、`known_placeholder_subset`、`placeholder`。

`nll.rs:171` 默认以 `POLONIUS_ALGORITHM=Hybrid` 调 `Output::compute(polonius_facts, algorithm, false)` 求解。Datalog 规则形式极为优雅，例如「如果起源 `O1` 在点 `P` 包含贷款 `L`，且在点 `P` 存在子集关系 `O1 ⊆ O2`，则 `O2` 在点 `P` 也包含 `L`」；「如果 `O1 ⊆ O2` 在点 `P` 成立且两点间存在 CFG 边 `P → Q` 且 `O1`、`O2` 在 `Q` 均活跃，则子集关系传递到点 `Q`」。

虽然第一代原型在 2018 年就通过了全套 NLL 测试并接受了 `#47680` [[10]](https://smallcultfollowing.com/babysteps/blog/2018/04/27/an-alias-based-formulation-of-the-borrow-checker/)[[25]](https://github.com/rust-lang/rust/issues/47680)，但 Datalog 在每个 CFG 点 $`P`$ 上显式展开起源子集传递闭包 `subset(O1, O2, P)`，最坏元组数随 $`|P| \cdot |O|^2`$ 暴增（若以 3 个 32 位 `Atom` 共 12 B/元组计，一个 1,200 点、150 起源的巨型函数仅单张传递闭包上界便可达 27,000,000 元组 / 308.99 MiB，详见第 5.4 节 `calc/20.py` 算例）。2026 年 8 月 Rust 官方博客回顾这段历史时直言：第一代 Datalog 表述在部分程序上的编译慢化程度使其成为「工程上无法启动的路线（non-starter）」 [[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)。

### 3.3 第二代 `-Zpolonius=next`（Polonius Alpha）：局部约束图、方差定向与单贷 DFS

2023 年 9–10 月，Niko Matsakis 与 Rémy Rakic（`@lqd`）通过《Polonius revisited》两篇设计与《Polonius update》路线图彻底转向：放弃外置 Datafrog，直接在 `rustc_borrowck` 树内改造 NLL 基础设施 [[11]](https://smallcultfollowing.com/babysteps/blog/2023/09/22/polonius-part-1/)[[12]](https://smallcultfollowing.com/babysteps/blog/2023/09/29/polonius-part-2/)[[13]](https://blog.rust-lang.org/inside-rust/2023/10/06/polonius-update/)。这套树内架构已完整存在于 Rust 1.91.1 的 `compiler/rustc_borrowck/src/polonius/`（CLI 标志 `-Zpolonius=next`）中 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/polonius/mod.rs)[[19]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/polonius/loan_liveness.rs)，核心由四块精巧设计拼成：

```rust
// compiler/rustc_borrowck/src/polonius/constraints.rs & loan_liveness.rs (Rust 1.91.1 节选)
pub(crate) struct LocalizedOutlivesConstraint {
    pub source: RegionVid,
    pub from: PointIndex,
    pub target: RegionVid,
    pub to: PointIndex,
}

struct LocalizedConstraintGraph {
    // 物理边：仅存储单点 typeck 边与跨点活跃度边
    edges: FxHashMap<LocalizedNode, FxIndexSet<LocalizedNode>>,
    // 逻辑边：对 Locations::All 全点成立约束绝不物化到每个 CFG 点，遍历时按需合成
    logical_edges: FxHashMap<RegionVid, FxIndexSet<RegionVid>>,
}

// loan_liveness.rs: 逐笔贷款从 (loan.region, reserve_location) 做一次轻量 DFS
for (loan_idx, loan) in borrow_set.iter_enumerated() {
    stack.push(LocalizedNode { region: loan.region, point: start_point });
    while let Some(node) = stack.pop() {
        if !visited.insert(node) { continue; }
        if liveness.is_live_at(node.region, liveness.location_from_point(node.point)) {
            live_loans.insert(node.point, loan_idx);
        }
        for succ in graph.outgoing_edges(node) { stack.push(succ); }
    }
}
```

1. **把 CFG 位置编进顶点，但虚拟化全点逻辑边**：`convert_typeck_constraints`（`typeck_constraints.rs`）只把单点约束 `Locations::Single(loc)` 局部化为物理边 `source@p → target@p`；对于 `Locations::All`（如来自函数签名或全函数成立的 `outlives` 约束），源码刻意不按 CFG 点数复制，而是存进仅按 `RegionVid` 索引的 `logical_edges` 邻接表，在图遍历 `outgoing_edges(node)` 时即时合成。仅这一步就把全点约束的内存占用砍掉 $`|P|`$ 倍（对 1,200 点、120 条全点约束的巨型函数省去 143,880 条冗余物理边）。此外，`localize_statement_constraint` 还利用 MIR 经临时变量构造出的性质（`debug_assert!` 校验赋值语句左值与右值自由区域不相交），彻底免除了第一代 Polonius 里的「语句中点（midpoint）」拆分，把 CFG 顶点数直接压半。
2. **用方差（Variance）决定跨点活跃度边的方向**：`create_liveness_constraints`（`liveness_constraints.rs`）在相邻 CFG 点 `p → q` 间为两端活跃区域建边，并按 MIR typeck 阶段 `VarianceExtractor` 记录的 `ConstraintDirection` 定向：
   - **协变（`Forward`）**：加正向边 `O@p → O@q`（常见 `&'a T`）；
   - **逆变（`Backward`）**：加反向边 `O@q → O@p`（常见 `fn(&'a T)`）；
   - **不变（`Bidirectional`）**：同时加正向与反向边 `O@p ↔ O@q`（如 `&'a mut &'b T` 里的 `'b`）。源码注释将沿反向边移动称为「时间倒流（time-traveling）」——它让经可变引用间接写入的贷款能逆向穿透早先的约束关系，维系不变性健全。
3. **逐笔贷款单次 DFS，产出 `LiveLoans` 无缝回接 NLL**：`compute_loan_liveness`（`loan_liveness.rs:33`）不再计算所有起源两两之间的完整传递闭包，而是直接对 `BorrowSet` 中的每笔贷款 `loan_idx` 从起点 `(loan.region, reserve_location)` 跑一次轻量 DFS；每触达一个满足 `liveness.is_live_at(node.region, loc)` 的节点，就在稀疏位矩阵 `LiveLoans`（`SparseBitMatrix<PointIndex, BorrowIndex>`）里置位。随后通过 `regioncx.record_live_loans(live_loans)` 交给 `PoloniusOutOfScopePrecomputer`（`dataflow.rs:294`），下游的三路数据流、报错文案与诊断高亮与 NLL 完全共享同一套代码，甚至用 `boring_nll_locals` 保证错误提示里的变量聚焦与 NLL 保持一致。
4. **2026 年 8 月 Polonius Alpha 的真实边界与性能画像**：需要如实交代，树内单图可达性对「时间倒流 + 借用覆盖（kill）」的交互采用了保守近似（`loan_liveness.rs:51-89` 源码对此留有长段技术说明，并点名计划结合 `a-mir-formality` 形式化模型做健全性验证）。因此 2026 年 8 月 4 日默认登陆 Nightly 的 Polonius Alpha（跟踪 issue `#160456`，可用 `-Zpolonius=off` 回退 NLL）虽已顺利放行 `reborrow`、`get_default`（Problem Case #3）与 `#47680` 的主要形态，仍故意暂未接受部分在条件分支里循环重赋值的写法（例如官方博客列出的 `while let Some(now) = p { if true { p = &mut now.next; } }`），以换取工程可控的编译耗时：在 crates.io 下载量前 10,000 个 crate 上，大多数包几乎无显著回归（> 30 s crate 的显著阈值设为 1%），仅在借用极其密集的少数 crate 上观测到最坏 2–3× 回归 [[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)。

![NLL、Polonius Legacy 与 Polonius Alpha 三代求解器对照](assets/20-mir-borrow-checker/fig-06.svg)

---

## 第 4 章 · Trait Solver 与 Borrowck 的耦合：从 Chalk 到 `rustc_next_trait_solver`

许多开发者把「类型检查/trait 解析」与「借用检查」想象成两个互不干扰的流水线格子，但在 `rustc` 源码里，两者深度咬合：MIR typeck 每次规范化关联类型、解析闭包签名或推断不透明返回类型（`impl Trait`）都会回调 trait solver，而 trait solver 吐出的区域边界与高阶生命周期约束（HRTB `for<'a>`）正是 `rustc_borrowck` 的直接输入。

### 4.1 为什么 Trait Solver 决定 Borrowck 的上限

旧 trait solver（位于 `compiler/rustc_trait_selection/src/traits/`）生长了十余年，在证明 `where` 子句、规范化关联类型（`<T as Trait>::Item`）与求解不透明类型（RPIT / TAIT）上存在三处结构性痛点：

- **高阶约束泄漏给 borrowck**：旧求解器常把含 `for<'a>` 占位符（`ty::PlaceholderRegion`）的高阶 `outlives` 约束原封不动地甩给 `rustc_borrowck` 的 `handle_placeholders.rs` 处理，既拖累 NLL，也卡死了 Polonius 的流敏感扩展——因为 Polonius 局部约束图最擅长处理简洁的一阶子集边，而非嵌套宇宙（`UniverseIndex`）里的全称量词 [[9]](https://rustc-dev-guide.rust-lang.org/solve/trait-solving.html)。
- **隐式与不透明类型特判过多**：旧求解器对方法签名里的 RPIT 做过大量特判，一旦涉及递归函数、TAIT（Type Alias Impl Trait）或 RTN（Return Type Notation）便频现推演循环或健全性缺口（例如 [RS-02](./02-lifetimes-variance.md) 剖析的 `#25860` 高阶形式至今仍需依托新 solver 收尾）。
- **循环共归纳（Coinduction）与缓存脆弱**：面对深度递归的 auto trait 推导，旧求解器的临时缓存修补极难证明单调性与完备性。

### 4.2 从 Chalk 逻辑编程实验到共享 crate `rustc_next_trait_solver`

社区曾用独立项目 Chalk 探索把 Rust trait 系统整体降级为类似 Prolog 的 SLG 逻辑求解器，并首创了规范化查询（canonical queries）与共归纳不动点语义 [[9]](https://rustc-dev-guide.rust-lang.org/solve/trait-solving.html)。但 Chalk 作为外部库与 `rustc` 拥有两套独立的类型数据结构，每新增一项 Rust 语言特性（如 GAT、AFIT、const generics）都需要双倍同步，最终导致 `rustc` 直接集成 Chalk 的维护成本过高。

于是 Types 团队在 2022–2023 年启动了 Rustc Trait System Refactor Initiative：保留 Chalk 的核心数学模型（规范查询、共归纳环路求解、证明树 proof tree 与清晰缓存），但在 `rustc` 树内构建基于 `rustc_type_ir` 与 `trait Interner` 抽象的共享 crate——`rustc_next_trait_solver` [[9]](https://rustc-dev-guide.rust-lang.org/solve/trait-solving.html)。核查 Rust 1.91.1 的 `compiler/rustc_next_trait_solver/src/`，它已完全剥离对 `rustc_middle::ty::TyCtxt` 的硬绑定，由 `canonicalizer.rs`、`coherence.rs`、`placeholder.rs`、`resolve.rs` 与 `solve/` 子模块组成，从而能够被 `rustc` 与 `rust-analyzer` 共享为同一套类型推理内核。

在 Rust 1.91.1 的 `compiler/rustc_session/src/config.rs:1053` 中，新求解器的切换开关清晰地记录了分阶段落地策略：

```rust
// compiler/rustc_session/src/config.rs:1053 (Rust 1.91.1)
pub struct NextSolverConfig {
    /// Whether the new trait solver should be enabled in coherence.
    pub coherence: bool = true,  // 自 Rust 1.84 起在 coherence 阶段默认启用
    /// Whether the new trait solver should be enabled everywhere.
    pub globally: bool = false,  // 全局启用待后续版本稳定（2026-08 已在 Nightly 默认开启）
}
```

新求解器于 Rust 1.84（2025 年 1 月）率先在孤儿与重叠 impl 检查（coherence）阶段稳定上线——其在上线前触发的递归 auto-trait 指数挂起、回滚以及 1.84.1 增量重编译修复已在 [RS-07](./07-trait-coherence-orphan.md) 第 5.2 节完整复盘，此处不重复展开 [[14]](https://blog.rust-lang.org/inside-rust/2024/12/04/trait-system-refactor-initiative/)。

### 4.3 2026 双轨汇流：高阶约束下沉、编译提速与阻塞门禁 CI

2026 年 8 月 21 日，Rust 官方正式宣布在 Nightly 上默认全局启用新一代 trait solver（跟踪 issue `#160895`，可用 `-Znext-solver=coherence` 回退），并称其为「Rust 初始发布以来编译器最大的单次变更」 [[16]](https://blog.rust-lang.org/2026/08/21/enabling-next-solver-on-nightly/)。这轮全量替换同时带来了三项直接改变后端与库工程体验的指标：

1. **正确性与特性解封**：截至 2026 年 8 月已确认修复超过 200 个已知 GitHub issue，彻底理顺 RPIT / TAIT / RTN 的不透明类型推导，并为未来引入默认隐式 trait bound（如 `Move`、`Forget`）扫清障碍 [[16]](https://blog.rust-lang.org/2026/08/21/enabling-next-solver-on-nightly/)。
2. **大规模 trait 密集型仓库编译提速**：团队用 crates.io 下载量前 20,000 个 crate 做了连续两个月的性能对比——绝大多数包耗时与旧求解器基本持平，而在复杂类型级计算与重度泛型生态中出现数量级提速，例如以复杂查询计划泛型著称的 `datafusion` crate 编译速度快了超过 8×，一套用 Rust 类型系统实现的国际象棋程序从旧求解器直接挂死缩短至约 1 分钟编译完成 [[16]](https://blog.rust-lang.org/2026/08/21/enabling-next-solver-on-nightly/)。
3. **与 Polonius 的联合守门**：根据 `rustc-dev-guide` 预稳定化 CI 规范（MCP 996），`rustc` 主干增设了阻塞式合并检查任务 `test-x86_64-gnu-next-trait-solver-polonius`，用新 trait solver 构建 stage 2 标准库并在 Polonius 对比模式下运行 UI 测试集；同时规划把高阶 `outlives` 证明尽量收敛在 trait solver 内部，让 Polonius 只消费干净的一阶子集约束，实现两代新引擎的彻底咬合。

![HIR、MIR Typeck、新 Trait Solver 与 Polonius 的边界耦合](assets/20-mir-borrow-checker/fig-07.svg)

---

## 第 5 章 · 典型故障与公开事故：从 MIR 误编译到借用检查健全性缺口

借用检查器保护业务代码免于内存破坏，MIR 优化器负责把零开销抽象压成紧凑机器码；但它们本身也是由几十万行 Rust 写成的复杂系统。真实历史上，MIR typeck 遗漏校验、MIR 优化 pass 误判语义，以及 NLL 自身流不敏感带来的长期生态痛点，都曾多次引发点版本紧急发布或多年工程拉锯。

### 5.1 【公开事故】Rust 1.41.0 MIR Typeck 跳过 `static` 项与 `Copy` `'static` 健全性漏洞（2020-02）

- **时间与症状**：2020 年 2 月 12 日，社区在 `rust-lang/rust#69114` 报告了一起严重回归：在 1 月 30 日刚发布的 Rust 1.41.0 中，一段把函数局部栈变量引用 `&n` 赋给 `static mut BAR: &'static u8` 的非法代码竟然通过了编译；函数返回、栈帧回收后，主函数继续解引用 `BAR` 即读到已释放栈内存 [[20]](https://blog.rust-lang.org/2020/02/27/Rust-1.41.1/)。
- **根因**：Rust 1.41.0 重构了 `static` 值在编译器内部的表示方式，结果导致 `rustc_borrowck` 的 MIR typeck 路径意外跳过了对 `static` 项类型的核验——借用检查器不再强制要求赋值右端满足 `'static` 生命周期边界 [[20]](https://blog.rust-lang.org/2020/02/27/Rust-1.41.1/)。在顺藤摸瓜排查同一处 MIR typeck 逻辑时，团队还顺带揪出了一个自 Rust 1.0 潜伏近五年的健全性漏洞：当结构体 `struct Foo<'a>(&'a u32)` 仅为 `'static` 实现 `Copy`（`impl Copy for Foo<'static> {}`）并放进元组或数组后，经字段投影 `foo.0` 两次 `drop(foo.0)` 时，编译器未验证 `'a: 'static` 便把短命引用当成可按位复制的 `Copy` 值放行。
- **处置**：2020 年 2 月 20 日合并修复 PR `#69145`（*Fix MIR typeck soundness holes*），恢复 `static` 项类型校验并强制核查所有 `Copy` impl 的生命周期边界；2 月 27 日官方紧急发布点版本 Rust 1.41.1，同时回迁修复了 LLVM 9 误删内存分配越界检查导致段错误的 `#69225` [[20]](https://blog.rust-lang.org/2020/02/27/Rust-1.41.1/)。
- **遗留与教训**：`static` 与 const-eval 相关 MIR 路径一旦与常规 `fn` 出现代码分叉，极易在重构时出现校验盲区；编译器自身的 MIR typeck 测试集从此强化了对 `static mut` 生命周期逃逸与条件 `Copy` 投影的回归覆盖。

### 5.2 【公开事故】Rust 1.80.1 `JumpThreading` 浮点误编译与 1.96.1 `SimplifyComparisonIntegral` 误删赋值（2024-08 / 2026-06）

- **时间与症状**：2024 年 7 月 26 日，用户在 `rust-lang/rust#128243` 上报：调用区间算术库 `inari` 执行 `let t = u.inf() == 0.; if t { 1. } else { println!("{} {}", u.inf(), u.inf() == 0.); u.inf() }` 时，`cargo run`（debug）输出正确的 `1`，切换到 `--release` 后程序竟然打印出互相矛盾的 `-0 true` 与 `-0` [[21]](https://blog.rust-lang.org/2024/08/08/Rust-1.80.1/)[[22]](https://github.com/rust-lang/rust/pull/128271)。无独有偶，2026 年 6 月 21 日社区在 `rust-lang/rust#158206` 再次曝出一例 release 专属 MIR 误编译：词法环形缓冲区里将 `if x { 1 } else { 0 }` 改写成等价的 `x as u32` 后，函数返回值发生静默错乱 [[23]](https://blog.rust-lang.org/2026/06/30/Rust-1.96.1/)[[24]](https://github.com/rust-lang/rust/pull/158214)。
- **根因**：两起事故都出在 `rustc_mir_transform` 的纯 MIR 优化 pass，与 LLVM 无关：
  1. **Rust 1.78–1.80.0 `JumpThreading`**：Rust 1.78.0 引入了 MIR `JumpThreading` pass（`is_enabled` 要求 `mir_opt_level >= 2`，因此只在 `--release` 默认启用，在 debug 默认 `mir_opt_level = 1` 下沉睡；`MAX_BACKTRACK = 5`、`MAX_COST = 100`、`MAX_PLACES = 100`）。该 pass 将被追踪的常量值存为无符号整数 `ScalarInt`（`u128`）并按整型位模式等值推导分支跳转 [[22]](https://github.com/rust-lang/rust/pull/128271)。由 `calc/20.py` 核对 IEEE 754 `f64` 位模式可知：`+0.0` 为 `0x0000_0000_0000_0000`，`-0.0` 为 `0x8000_0000_0000_0000`，两者位模式不等而 IEEE 相等（`true`）；`qNaN` 为 `0x7ff8_0000_0000_0000`，自身位模式相等而 IEEE 不等（`false`）。当 `u.inf()` 被推知为 `-0.0` 时，`JumpThreading` 用位模式比对 `+0.0` 判不等，直接把 `if t` 折叠成无条件跳进 `else`。
  2. **Rust 1.96.0 `SimplifyComparisonIntegral`**：该 pass 在把整型或 `char` 比较结果折叠进 `SwitchInt(move _N)` 时，试图顺手删除原赋值语句以精简 MIR；它误以为 `switchInt(move _N)` 保证 `_N` 后续不再被读，既没有扫描同一基本块内在 `SwitchInt` 之前的其他使用点（如 `self.0 += x as u32`），也高估了 `Operand::Move` 赋予优化器的语义前提 [[24]](https://github.com/rust-lang/rust/pull/158214)。
- **处置**：针对 `#128243`，7 月 27 日合并 PR `#128271`，在 `compiler/rustc_mir_transform/src/jump_threading.rs:524` 遇到 `value.const_.ty().is_floating_point()` 直接 `return` 放弃浮点折叠（Rust 1.91.1 源码仍完整保留此护栏，见下文摘录），并于 2024 年 8 月 8 日发布 Rust 1.80.1 [[21]](https://blog.rust-lang.org/2024/08/08/Rust-1.80.1/)[[22]](https://github.com/rust-lang/rust/pull/128271)。针对 `#158206`，2026 年 6 月 22 日合并 PR `#158214` 彻底移除该不安全的赋值删除逻辑，并于 6 月 30 日发布 Rust 1.96.1 [[23]](https://blog.rust-lang.org/2026/06/30/Rust-1.96.1/)[[24]](https://github.com/rust-lang/rust/pull/158214)。

```rust
// compiler/rustc_mir_transform/src/jump_threading.rs:524 (Rust 1.91.1)
if value.const_.ty().is_floating_point() {
    // Floating point equality does not follow bit-patterns.
    // -0.0 and NaN both have special rules for equality,
    // and therefore we cannot use integer comparisons for them.
    return;
}
```

- **遗留与教训**：自 Rust 1.78 起 `rustc` 自建 MIR 优化日益激进，线上排查「debug 正常、release 算错」时，首选隔离动作是用 `-Zmir-opt-level=0` 把 MIR 优化与 LLVM 优化一刀切开，避免在 LLVM IR 里大海捞针。

![JumpThreading 把浮点 -0.0 当整型位模式折叠致分支翻转](assets/20-mir-borrow-checker/fig-08.svg)

### 5.3 【公开事故】`rust#47680` 八年长跑、Polonius Alpha 性能尾损与 Rust for Linux MSRV 约束（2018–2026）

- **时间与症状**：2018 年 1 月 23 日提交的 `rust-lang/rust#47680` 暴露了 NLL 在循环游标上的经典失灵：对 `Option<&mut Self>` 做 `match` 迭代时，把查找抽成独立函数能过编译，一旦内联进 `loop` 后，`Some` 分支的 `cursor = next` 虽已覆写游标，NLL 仍认定原可变借用在 `None` 分支里未释放而拒绝编译 [[13]](https://blog.rust-lang.org/inside-rust/2023/10/06/polonius-update/)[[25]](https://github.com/rust-lang/rust/issues/47680)。该 issue 悬而未决长达八年，迫使大量 Rust 解析器、链表游标与缓存封装在 stable 下要么退回二次查找（双倍哈希开销），要么引入手写 `unsafe` 裸指针绕过借用检查（例如生态里的 `polonius-the-crab` 模式）。
- **根因与 2026 现实约束**：如第 3 章所述，根治 `#47680` 需要流敏感贷款传播；第一代 Datalog Polonius 因编译性能崩塌无法稳定，直至 2023 年改道树内局部约束图才于 2026 年 8 月 4 日将 Polonius Alpha 默认推上 Nightly [[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)。实测同时暴露了两道真实的工程护栏：
  1. **高借用密度尾损**：虽然 crates.io 下载量前 10,000 个 crate 绝大多数几乎无感知回归，但团队在借用密度极高的 crate 上仍测出最坏 2–3× 编译耗时回归 [[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)；
  2. **超长周期系统的 MSRV 锁止**：2026 年 10 月 Kangrejos 2026 会议上（LWN 报道），当 Josh Triplett 询问 Linux 内核是否已测试 Polonius 时，Rust for Linux 维护者 Miguel Ojeda 回应称内核日常已同时用 stable 与 nightly 编译器跑 CI、与 Polonius 兼容良好，但在内核的最低支持 Rust 版本（MSRV）抬升之前，无法无条件在内核代码里依赖 Polonius——因为旧版编译器里仍包含后来才修复的 Polonius 缺陷 [[26]](https://lwn.net/Articles/1099606/)。
- **处置与演进**：Rust 团队将 Polonius Alpha 的剩余稳定化工作聚焦于压低尾损与补全内部文档，并在 Nightly 提供 `-Zpolonius=off` 应急回退；而像 Linux 内核这类锁定保守 MSRV 的大型系统，只能先将 Polonius 当作 Nightly 提前校验工具，待其稳定且跨过 MSRV 窗口后再逐步删除变通代码。

### 5.4 【示意】高借用密度函数在 NLL、Polonius Legacy 与 Polonius Alpha 下的图规模与编译耗时推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/20.py` 复算得出）。

考虑一个工作区中的四类典型函数，分别按 CFG 语句点数 $`P`$、区域/起源数 $`O`$、借用贷款数 $`L`$ 与每点平均活跃起源数 $`k_{\text{live}}`$ 建模。对照三种求解器在数据结构层面的存储与边数伸缩（NLL 按 0.35 SCC 缩点比与位矩阵存储估算；Legacy 按逐点子集传递闭包最坏上界 $`|P| \cdot |O|^2`$ 与 12 B/元组计；Polonius Next/Alpha 按 `LocalizedOutlivesConstraint` 16 B 物理边并把全点约束 $`C_{\text{all}}`$ 虚拟化在 `logical_edges` 计）：

| 函数规模档位 | 参数（$`P, O, L, k_{\text{live}}`$） | NLL SCC 位矩阵 | Legacy 最坏元组（内存上界） | Polonius Next 物理边（内存） | 虚拟逻辑边省去边数 | 较 Legacy 压缩比 |
|---|---|---:|---:|---:|---:|---:|
| 小型业务函数 | 40, 12, 6, 4 | 5 SCC / 25 B | 5,760（0.07 MiB） | 245 边（3.9 KiB） | 390 边 | 23.5× |
| 中型状态机 | 200, 40, 20, 6 | 14 SCC / 350 B | 320,000（3.66 MiB） | 1,776 边（28.0 KiB） | 6,368 边 | 180.2× |
| 大型解析器函数 | 500, 80, 40, 8 | 28 SCC / 1,764 B | 3,200,000（36.62 MiB） | 5,820 边（91.4 KiB） | 31,936 边 | 549.8× |
| 宏生成巨型函数 | 1,200, 150, 80, 10 | 53 SCC / 7,950 B | 27,000,000（308.99 MiB） | 17,280 边（270.9 KiB） | 143,880 边 | 1,562.5× |

这组算例定量解释了两个工程现象：

1. **为何 Legacy Datalog 必然撞墙而 Next 具备上线资格**：在 1,200 点巨型函数里，Legacy 逐点闭包上界达到 2,700 万元组（308.99 MiB，约 309.0 MiB），而 Polonius Next 借稀疏局部边加 `logical_edges` 虚拟化将其压回 17,280 条物理边（270.9 KiB），压缩倍率高达 1,562.5×。
2. **为何 Polonius Alpha 仍会在超大函数上触发 2–3× 尾损及拆分收益**：与 NLL 仅占 7,950 B、单遍扫过 53 个 SCC 不同，Polonius Next 需要对 $`L = 80`$ 笔贷款逐一在局部图上跑 DFS，最坏工作量与 $`L \cdot P`$ 成正比。设某服务单次 CI 全量构建耗时 120.0 s：若 `rustc_borrowck` 仅占 8.0%，即使遭遇 2.5× 尾损，端到端耗时只从 120.0 s 增至 134.4 s（+12.0%）；但若某 proc-macro 生成的巨型路由/解析 crate 中 `rustc_borrowck` 占比达 25.0%，2.5× 或 3.0× 尾损会把构建拉长至 165.0 s（+37.5%）甚至 180.0 s（+50.0%）。一旦把一个 $`(P=1{,}200, L=80)`$ 的巨型函数均匀拆成 4 个 $`(P=300, L=20)`$ 的辅助子函数，总 $`L \cdot P`$ 乘积立刻从 96,000 降至 $`4 \times 6{,}000 = 24{,}000`$（-75.0%），从源头消解超线性尾损。

![借用报错与疑似 MIR 误编译四步排查决策树](assets/20-mir-borrow-checker/fig-09.svg)

---

## 第 6 章 · Runbook：MIR 检视、Borrowck 排障、Polonius 试跑与误编译二分清单

- [ ] **用 `-Zmir-opt-level=0` 一刀切开 MIR 误编译与 LLVM 后端问题**：遇到 debug 正常而 `--release` 输出异常（尤其涉及浮点 `0.0`/`-0.0`/`NaN` 或 `bool as u32` 紧凑分支）时，若关闭 MIR 优化后异常立刻消失（对比阈值 = 行为恢复一致），即定界为 MIR 优化 pass 缺陷并准备最小复现。命令：`RUSTFLAGS="-Zmir-opt-level=0" cargo +nightly test --release`。事故：Rust 1.80.1 [[21]](https://blog.rust-lang.org/2024/08/08/Rust-1.80.1/)、Rust 1.96.1 [[23]](https://blog.rust-lang.org/2026/06/30/Rust-1.96.1/)。
- [ ] **按 pass 名称导出变换前后 MIR diff 精准锁定位点**：确认属 MIR 优化异常后，针对目标函数单独导出可疑 pass（如 `JumpThreading`、`SimplifyComparisonIntegral`、`GVN`）的 `before`/`after` 文件逐块核对终结符与赋值删改。命令：`RUSTFLAGS="-Zdump-mir=JumpThreading -Zdump-mir-filter=my_fn" cargo +nightly build --release && diff -u mir_dump/*before.mir mir_dump/*after.mir`。事故：PR `#128271` [[22]](https://github.com/rust-lang/rust/pull/128271)、PR `#158214` [[24]](https://github.com/rust-lang/rust/pull/158214)。
- [ ] **导出 NLL 区域推断与 SCC 约束图诊断复杂 `E0499`/`E0502`/`E0597`**：报错跨多分支或涉及闭包外传约束难以肉眼追踪时，导出 `nll` MIR 及 `regioncx.scc.dot` 查看被合并的 SCC 与污染来源。命令：`RUSTFLAGS="-Zdump-mir=nll -Zdump-mir-filter=get_default" cargo +nightly check && dot -Tsvg mir_dump/*regioncx.scc.dot -o scc.svg`。机制：第 2.1 节 [[7]](https://rustc-dev-guide.rust-lang.org/borrow-check/region-inference.html)。
- [ ] **先用 Nightly `-Zpolonius=next` 辨别 NLL 假阳性，stable 下禁用草率 `unsafe` 绕过**：怀疑借用冲突属于 Problem Case #3 或 `#47680` 类流不敏感假阳性时，用 Nightly 试编验证；若 Polonius 通过，stable 侧优先改写为 `HashMap::entry`、索引句柄或拆分读取/写入阶段，严控无 Miri 证明的裸指针强转（无证 `unsafe` 阈值 = 0）。命令：`RUSTFLAGS="-Zpolonius=next" cargo +nightly check`。事故：`rust#47680` [[25]](https://github.com/rust-lang/rust/issues/47680)、Polonius Alpha [[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)。
- [ ] **在夜间 CI 预检 Polonius Alpha 与新 Trait Solver 兼容性及编译耗时回归**：为提前暴露 2026 稳定化前的行为变化与尾损，夜间任务对比基线与 Nightly 默认构建耗时；若单 crate 增量超 15% 或出现新增错误，收集 `-Zself-profile` 归档并临时核对回退标志（`-Zpolonius=off` / `-Znext-solver=coherence`）。命令：`cargo +nightly build --timings && RUSTFLAGS="-Zpolonius=off -Znext-solver=coherence" cargo +nightly build --timings`。来源：2026-08 双公告 [[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)[[16]](https://blog.rust-lang.org/2026/08/21/enabling-next-solver-on-nightly/)。
- [ ] **拆分宏展开或手写巨型状态机函数以压制 Polonius $`L \cdot P`$ 尾损**：监控 `-Zself-profile` 中 `mir_borrowck` 耗时占比；若单函数基本块超 150 个或 `mir_borrowck` 占总编译时间 > 20%，将函数按阶段拆为 3–4 个子函数（算例显示 4 等分可压低 75.0% 最坏遍历量，本地复算跑 `python3 calc/20.py`）。命令：`RUSTFLAGS="-Zself-profile=prof" cargo +nightly build && summarize summarize prof/*.mm_profdata | head -n 30`。机制：第 5.4 节。
- [ ] **审计 `static mut` 生命周期赋值与条件 `'static` `Copy` 实现**：代码评审与安全扫描中核查全局 `static mut` 引用写入点与带具体生命周期参数的 `impl Copy`（如 `impl Copy for T<'static>`），高危 `static mut` 新增阈值 = 0（优先改用 `OnceLock`/`LazyLock`/`AtomicPtr`），并确保工具链避开历史缺陷版本 `1.41.0`。命令：`rg -n "static mut|impl\s+Copy\s+for.*'static" src/`。事故：Rust 1.41.1 [[20]](https://blog.rust-lang.org/2020/02/27/Rust-1.41.1/)。
- [ ] **核对 `const fn` 在 CTFE 与运行时 `optimized_mir` 下的行为一致性**：对同时用于数组长度/常量初始化与运行时热路径的 `const fn`，单测同时覆盖 `const X: _ = f(...)`（走 `mir_for_ctfe`）与 `std::hint::black_box` 运行时调用（走 `optimized_mir`），差异数阈值 = 0。命令：`cargo test --release && cargo +nightly miri test`。机制：第 1.3 / 2.2 节 [[8]](https://rustc-dev-guide.rust-lang.org/const-eval.html)。
- [ ] **用 `cargo-bisect-rustc` 自动化二分定位编译器回归提交**：升级 `rustc` 后一旦出现新增 borrowck 报错、ICE 或 release 数值偏差，10 分钟内启动自动化二分锁定精确回归日期与 PR，勿靠人工猜测。命令：`cargo bisect-rustc --start=2025-11-01 --end=2026-08-30 -- test --release`。机制：第 5.2 节。
- [ ] **CI 测试矩阵并行覆盖 Debug（`mir-opt-level=1`）与 Release（`mir-opt-level=2`）**：核心数值计算、位运算与解析器 crate 不可只在 debug 跑单测；CI 纳入 `cargo test --release`，并针对浮点边界补齐 `+0.0`、`-0.0`、`NaN` 与次正规数用例（边界用例覆盖率 = 100.0%）。命令：`cargo test && cargo test --release`。事故：Rust 1.80.1 [[21]](https://blog.rust-lang.org/2024/08/08/Rust-1.80.1/)。
- [ ] **必要时用 `-Znll-facts` 落盘约束事实辅助上游故障单**：若发现疑似 Polonius 健全性缺陷或极端性能病态样本，导出 `nll-facts` 与缩减后的最小复现代码（MCVE）一并提交至 `rust-lang/rust` 跟踪 issue，方便编译器团队复现。命令：`RUSTFLAGS="-Znll-facts -Znll-facts-dir=facts_out" cargo +nightly check`。机制：第 3.2 节 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/polonius/mod.rs)。
- [ ] **大型 MSRV 锁定项目分轨管理编译器前沿能力**：若仓库存在保守 MSRV（如内核、基础中间件或 LTS 发行版），保持 CI 双轨跑通 MSRV stable 与最新 nightly，但避免在公共源码中依赖尚未越过 MSRV 门槛的新借用检查接受规则，待 MSRV 统一抬升后再清理变通写法。命令：`cargo +<MSRV> check --all-targets && cargo +nightly check --all-targets`。案例：Rust for Linux Kangrejos 2026 [[26]](https://lwn.net/Articles/1099606/)。

---

## 延伸阅读

本书相邻篇目：

- [RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md)：Move、`MovePath`、`places_conflict` 与 RFC 2025 两阶段借用细节。
- [RS-02｜所有权与借用｜生命周期、亚型与 variance 的编译期推理](./02-lifetimes-variance.md)：协变、逆变与不变规则（构成 Polonius 跨点边定向的数学基础）及 `#25860` 复盘。
- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：`MirPhase::Runtime(Initial)` 中 `ElaborateDrops` 的展开规则与 drop flag 实现。
- [RS-07｜类型与容器｜trait、coherence 与孤儿规则](./07-trait-coherence-orphan.md)：Rust 1.84 新 trait solver 在 coherence 阶段上线挂起与 1.84.1 修复全过程。
- [RS-08｜类型与容器｜泛型、单态化与动态分派的代价](./08-generics-monomorphization.md)：`optimized_mir` 之后的单态化实例化与代码膨胀成本。
- [RS-21｜编译器与规格｜Cargo、crate 解算与 MVS 树](./21-cargo-crates-mvs.md) 与 [RS-22｜编译器与规格｜声明宏、过程宏与 proc-macro2/quote/syn](./22-macros-decl-proc.md)：包解算以及 AST 阶段的宏展开位置。

兄弟书相关篇目：

- [Go 源码长卷 · GS-01 编译前端与 SSA](https://zyaochen.github.io/go-source-scroll/01-compile-frontend/)、[GS-03 逃逸分析](https://zyaochen.github.io/go-source-scroll/03-escape-analysis/) 与 [GS-04 编译指令与代码生成](https://zyaochen.github.io/go-source-scroll/04-directives-codegen/)：对照 Go 在无借用检查器下如何用逃逸分析与 SSA 配合 GC 保障内存安全。

---

## 参考文献

[1] Niko Matsakis. Rust RFC 1211: MIR (2015) [https://rust-lang.github.io/rfcs/1211-mir.html](https://rust-lang.github.io/rfcs/1211-mir.html)

[2] Niko Matsakis. Introducing MIR (2016) [https://blog.rust-lang.org/2016/04/19/MIR/](https://blog.rust-lang.org/2016/04/19/MIR/)

[3] Niko Matsakis. Rust RFC 2094: Non-lexical lifetimes (2017) [https://rust-lang.github.io/rfcs/2094-nll.html](https://rust-lang.github.io/rfcs/2094-nll.html)

[4] The Rust Project Developers. Rust Compiler Development Guide: The MIR (Mid-level IR) (2026) [https://rustc-dev-guide.rust-lang.org/mir/index.html](https://rustc-dev-guide.rust-lang.org/mir/index.html)

[5] The Rust Project Developers. Rust Compiler Development Guide: The THIR (Typed High-level IR) (2026) [https://rustc-dev-guide.rust-lang.org/thir.html](https://rustc-dev-guide.rust-lang.org/thir.html)

[6] The Rust Project Developers. Rust Compiler Development Guide: MIR borrow check (2026) [https://rustc-dev-guide.rust-lang.org/borrow-check.html](https://rustc-dev-guide.rust-lang.org/borrow-check.html)

[7] The Rust Project Developers. Rust Compiler Development Guide: Region inference (NLL) (2026) [https://rustc-dev-guide.rust-lang.org/borrow-check/region-inference.html](https://rustc-dev-guide.rust-lang.org/borrow-check/region-inference.html)

[8] The Rust Project Developers. Rust Compiler Development Guide: Constant Evaluation (2026) [https://rustc-dev-guide.rust-lang.org/const-eval.html](https://rustc-dev-guide.rust-lang.org/const-eval.html)

[9] The Rust Project Developers. Rust Compiler Development Guide: Next-gen trait solving (2026) [https://rustc-dev-guide.rust-lang.org/solve/trait-solving.html](https://rustc-dev-guide.rust-lang.org/solve/trait-solving.html)

[10] Niko Matsakis. An alias-based formulation of the borrow checker (2018) [https://smallcultfollowing.com/babysteps/blog/2018/04/27/an-alias-based-formulation-of-the-borrow-checker/](https://smallcultfollowing.com/babysteps/blog/2018/04/27/an-alias-based-formulation-of-the-borrow-checker/)

[11] Niko Matsakis. Polonius revisited, part 1 (2023) [https://smallcultfollowing.com/babysteps/blog/2023/09/22/polonius-part-1/](https://smallcultfollowing.com/babysteps/blog/2023/09/22/polonius-part-1/)

[12] Niko Matsakis. Polonius revisited, part 2 (2023) [https://smallcultfollowing.com/babysteps/blog/2023/09/29/polonius-part-2/](https://smallcultfollowing.com/babysteps/blog/2023/09/29/polonius-part-2/)

[13] Rémy Rakic & Niko Matsakis. Polonius update (Inside Rust Blog) (2023) [https://blog.rust-lang.org/inside-rust/2023/10/06/polonius-update/](https://blog.rust-lang.org/inside-rust/2023/10/06/polonius-update/)

[14] lcnr (Rustc Trait System Refactor Initiative). Stabilizing `-Znext-solver=coherence` (Inside Rust Blog) (2024) [https://blog.rust-lang.org/inside-rust/2024/12/04/trait-system-refactor-initiative/](https://blog.rust-lang.org/inside-rust/2024/12/04/trait-system-refactor-initiative/)

[15] Jack Huey (Polonius working area). Enabling the next iteration of the borrow checker on nightly (Rust Blog) (2026) [https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)

[16] lcnr (Rustc Trait System Refactor Initiative). Enabling the next-generation trait solver on nightly (Rust Blog) (2026) [https://blog.rust-lang.org/2026/08/21/enabling-next-solver-on-nightly/](https://blog.rust-lang.org/2026/08/21/enabling-next-solver-on-nightly/)

[17] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_mir_transform/src/lib.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/lib.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/lib.rs)

[18] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_borrowck/src/polonius/mod.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/polonius/mod.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/polonius/mod.rs)

[19] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_borrowck/src/polonius/loan_liveness.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/polonius/loan_liveness.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/polonius/loan_liveness.rs)

[20] The Rust Release Team. Announcing Rust 1.41.1 (2020) [https://blog.rust-lang.org/2020/02/27/Rust-1.41.1/](https://blog.rust-lang.org/2020/02/27/Rust-1.41.1/)

[21] The Rust Release Team. Announcing Rust 1.80.1 (2024) [https://blog.rust-lang.org/2024/08/08/Rust-1.80.1/](https://blog.rust-lang.org/2024/08/08/Rust-1.80.1/)

[22] rust-lang/rust. Pull Request #128271: Disable jump threading of float equality (2024) [https://github.com/rust-lang/rust/pull/128271](https://github.com/rust-lang/rust/pull/128271)

[23] The Rust Release Team. Announcing Rust 1.96.1 (2026) [https://blog.rust-lang.org/2026/06/30/Rust-1.96.1/](https://blog.rust-lang.org/2026/06/30/Rust-1.96.1/)

[24] rust-lang/rust. Pull Request #158214: Don't try to remove assignments in SimplifyComparisonIntegral (2026) [https://github.com/rust-lang/rust/pull/158214](https://github.com/rust-lang/rust/pull/158214)

[25] rust-lang/rust. Issue #47680: The mutable borrow is released when matching on a Option<&mut Self> in a function, but not when the function is inlined (2018) [https://github.com/rust-lang/rust/issues/47680](https://github.com/rust-lang/rust/issues/47680)

[26] Daroc Alden (LWN.net). Rust features in the future (Kangrejos 2026) (2026) [https://lwn.net/Articles/1099606/](https://lwn.net/Articles/1099606/)

---

上一篇：[RS-19｜内存与不安全｜裸指针、内存布局、MaybeUninit 与 Union](./19-unsafe-pointer-layout.md) · [目录](./README.md) · 下一篇：[RS-21｜编译器与规格｜Cargo、crate 解算与 MVS 树](./21-cargo-crates-mvs.md)
