# RS-20｜编译器与规格｜MIR、borrow checker 与 Polonius

> **一句话**：`rustc` 把百余种表面语法糖压进由 14 种语句、15 种终结符构成的 MIR 控制流图，在 `MirPhase` 六阶段单次移交流水线上以 MIR typeck、SCC 区域传播与三路数据流执行借用检查；而 Polonius（`-Zpolonius=next` / Polonius Alpha）将分析视角从「生命周期 = CFG 点集」翻转为「起源 = 贷款集合」，以树内稀疏局部约束图取代外置 Datalog，并与新一代 trait solver（`rustc_next_trait_solver`）汇流于 2026 年 Nightly 默认启用。
>
> 🎯 **这篇文档解决什么问题**：
> - `HashMap::get_mut` 在 `Some` 分支返回引用、`None` 分支插入默认值时，两条路径物理上永不同时执行，NLL 却坚持报 `E0499`；
> - 同一份区间浮点计算代码在 `cargo test` 下全部通过，切到 `cargo build --release` 后却把 `-0.0 == 0.0` 翻成 `false` 并落入 `else` 分支；
> - 为何 `const`/`static` 常量项也要经过 `mir_borrowck`，而 `mir_for_ctfe` 却绕开全部 43 槽 MIR 优化管线；
> - Nightly 开启 Polonius Alpha 后，常规 crate 几乎无感知，少数宏生成大函数却出现 2–3× 编译耗时回归，根因与拆分手段在哪。
>
> 使用方式：第 1 章剖析 AST/HIR/THIR/MIR/LLVM 五层管线与 `MirPhase` 六阶段；第 2 章拆解 `rustc_borrowck` 四步求解器、const-eval 双路径与 NLL 流不敏感根源；第 3 章对照 Polonius Legacy（18 张 Datalog 事实表）与树内 Polonius Next/Alpha；第 4 章解析 Chalk 到 `rustc_next_trait_solver` 与 borrowck 耦合；第 5 章复盘 Rust 1.41.1、1.80.1、1.96.1 公开事故与 `#47680`/Polonius 尾损推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **MIR 是前端语义与代码生成之间的极简 CFG 枢纽**：2015 年经 RFC 1211 引入、2016 年落地 `rustc` [[1]](https://rust-lang.github.io/rfcs/1211-mir.html)[[2]](https://blog.rust-lang.org/2016/04/19/MIR/)。Rust 1.91.1 将 MIR 核心语法收敛为 56 个构造子——14 种 `StatementKind`、15 种 `TerminatorKind`、15 种 `Rvalue`、9 种 `ProjectionElem` 与 3 类 `BorrowKind`——经 `Built`、`Analysis`（2 阶段）与 `Runtime`（3 阶段）共 6 个 `MirPhase` 借 `Steal<Body>` 单次移交，在 `optimized_mir` 编排 43 槽 pass（debug 默认 `mir-opt-level=1`，release 默认 `mir-opt-level=2`） [[4]](https://rustc-dev-guide.rust-lang.org/mir/index.html)[[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/lib.rs)。
- **`rustc_borrowck` 以四步求解并同时守护常规函数与 `const`/`static`**：`mir_borrowck` 在 `MirPhase::Analysis(Initial)` 将区域重编号为 `RegionVid`，经 SCC 缩点与拓扑单遍传播求解 NLL，再复合 `Borrows`、`MaybeUninitializedPlaces`、`EverInitializedPlaces` 三路不动点数据流报错 [[6]](https://rustc-dev-guide.rust-lang.org/borrow-check.html)[[7]](https://rustc-dev-guide.rust-lang.org/borrow-check/region-inference.html)。`const`/`static` 经 `mir_const_qualif` 与 `mir_borrowck` 双重核验后分叉入 `mir_for_ctfe`，跳过全部 MIR 优化 [[8]](https://rustc-dev-guide.rust-lang.org/const-eval.html)。
- **NLL 天花板在流不敏感，在 Problem Case #3 中把活跃面放大 37.5%**：RFC 2094 的 `OutlivesConstraint` 在 SCC 传播阶段丢失 CFG 位置 [[3]](https://rust-lang.github.io/rfcs/2094-nll.html)。在 8 节点 `get_default` 控制流图中，`Some` 分支的 `'1: 'r` 污染全部 8 点（100.0%），使 `None` 分支 3 点误判活跃触发 `E0499`；Polonius 仅令贷款活于 `Some` 路径 5/8 点（62.5%），`None` 分支 0 点 [[13]](https://blog.rust-lang.org/inside-rust/2023/10/06/polonius-update/)。
- **Polonius 经两代重构，于 2026 年 8 月在 Nightly 默认开启 Alpha**：2018 年原型（Rust 1.91.1 `-Zpolonius=legacy`）向 Datafrog 导出 18 张 `.facts` 表，逐点子集闭包上界 $`O(|P| \cdot |O|^2)`$，1,200 点函数可达 308.99 MiB（约 309.0 MiB） [[10]](https://smallcultfollowing.com/babysteps/blog/2018/04/27/an-alias-based-formulation-of-the-borrow-checker/)[[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)。2023 年改道树内实现（`-Zpolonius=next`），以 `LocalizedNode` 与 `logical_edges` 虚拟化全点约束，将物理边数压缩 23.5×–1,562.5×，2026 年 8 月 4 日以 Polonius Alpha 默认登 Nightly（借用密集 crate 仍见 2–3× 尾损） [[11]](https://smallcultfollowing.com/babysteps/blog/2023/09/22/polonius-part-1/)[[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/polonius/mod.rs)[[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)。
- **新 trait solver 与 MIR 优化器共守编译器正确性底线**：`rustc_next_trait_solver` 自 Rust 1.84 接管 coherence，2026 年 8 月 21 日默认登陆 Nightly 全局路径（修逾 200 issue、`datafusion` 快超 8×）并与 Polonius 联跑阻塞 CI [[9]](https://rustc-dev-guide.rust-lang.org/solve/trait-solving.html)[[14]](https://blog.rust-lang.org/inside-rust/2024/12/04/trait-system-refactor-initiative/)[[16]](https://blog.rust-lang.org/2026/08/21/enabling-next-solver-on-nightly/)；Rust 1.41.1、1.80.1 与 1.96.1 三次紧急点版本则印证 MIR typeck 与优化 pass 的前提失守会直接制造健全性漏洞或误编译 [[20]](https://blog.rust-lang.org/2020/02/27/Rust-1.41.1/)[[21]](https://blog.rust-lang.org/2024/08/08/Rust-1.80.1/)[[23]](https://blog.rust-lang.org/2026/06/30/Rust-1.96.1/)。

沿着「结构、时序、成本、演进」四维，本篇落在「编译器与规格」层：拆解 MIR CFG 与 `LocalizedOutlivesConstraint` 结构，追踪 `MirPhase` 与 `mir_borrowck` 时序，以 `calc/20.py` 复算 Problem Case #3 覆盖率、三代求解器规模、IEEE 754 位模式与 2–3× 尾损下的 CI 成本，并串联 Rust 1.0 至 1.91.1 源码与 2026 年 Nightly 演进。边界：Move/借用冲突/两阶段借用归 [RS-01](./01-ownership-borrow-nll.md)，variance 归 [RS-02](./02-lifetimes-variance.md)，`ElaborateDrops` 归 [RS-03](./03-drop-raii-destructors.md)，coherence 与 Rust 1.84 新 solver 挂起归 [RS-07](./07-trait-coherence-orphan.md)，单态化归 [RS-08](./08-generics-monomorphization.md)，宏展开归 [RS-22](./22-macros-decl-proc.md)，Go 对照见 [GS-01](https://zyaochen.github.io/go-source-scroll/01-compile-frontend/) 与 [GS-03](https://zyaochen.github.io/go-source-scroll/03-escape-analysis/)。

![借用检查四代演进：从 AST 词法走向图可达 Polonius](assets/20-mir-borrow-checker/fig-01.svg)

| 章节 | 回答的工程与编译问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何在 HIR 与 LLVM 间插入 THIR 与 MIR | 五层管线、56 个 MIR 构造子、`MirPhase` 6 阶段、`Steal<Body>`、43 槽优化 | `--emit=mir`、`-Zdump-mir=all` |
| 第 2 章 | `mir_borrowck` 如何求解 NLL，为何 `const` 也跑借用检查 | `replace_regions_in_mir`、SCC 拓扑传播、三路数据流、`mir_for_ctfe` 隔离 | `-Zdump-mir=nll`、`regioncx.scc.dot` |
| 第 3 章 | Polonius 为何放弃 Datalog 改树内图可达，为何仍有尾损 | 18 张 `.facts`、`LocalizedNode`、`logical_edges`、方差定向边、单贷 DFS | `-Zpolonius=next`、`-Znll-facts` |
| 第 4 章 | 新 trait solver 为何称 1.0 以来最大改写，如何接驳 Polonius | `rustc_next_trait_solver`、`NextSolverConfig`、高阶约束下沉、双轨 CI | `-Znext-solver`、`-Zself-profile` |
| 第 5 章 | MIR 校验与优化 pass 出过哪些真实健全性与误编译故障 | Rust 1.41.1 `static` 漏洞、1.80.1 浮点误折叠、1.96.1 误删赋值、`#47680` 与 MSRV | `-Zmir-opt-level=0`、`cargo-bisect-rustc` |
| 第 6 章 | 遇到疑似误编译、NLL 假阳性或 Polonius 回归怎么排查 | 12 项量化核查、MIR diff 二分与 Nightly 预检门禁 | `-Zdump-mir`、`cargo build --timings` |

---

## 第 1 章 · MIR 的地位与结构：从 AST/HIR/THIR 到六阶段 CFG

Rust 1.0 没有 MIR，编译器直接从高阶语法树降级至 LLVM IR；当 NLL、增量编译与 `const fn` 提上日程，高阶树上百种嵌套控制流与隐式析构令数据流分析难以为继 [[1]](https://rust-lang.github.io/rfcs/1211-mir.html)[[2]](https://blog.rust-lang.org/2016/04/19/MIR/)。2015 年 RFC 1211 引入 MIR 后，此后十年 `rustc` 的核心演进几乎全部围绕它展开。

### 1.1 五层编译管线（AST → HIR → THIR → MIR → LLVM IR）与各层分工

在 Rust 1.91.1 中，源码穿越五层 IR 抵达机器码，每层只保留下一阶段必需的抽象粒度 [[4]](https://rustc-dev-guide.rust-lang.org/mir/index.html)[[5]](https://rustc-dev-guide.rust-lang.org/thir.html)：

| 层级 | 对应 crate（Rust 1.91.1） | 数据形态 | 承担的核心职责 |
|---|---|---|---|
| AST | `rustc_ast` / `rustc_expand` | 源码忠实语法树 | 词法语法解析、属性与宏展开（[RS-22](./22-macros-decl-proc.md)） |
| HIR | `rustc_hir` / `rustc_hir_typeck` | 去糖树（`HirId`） | 名称解析、`for`/`?` 去糖、函数体类型推断与 trait 解析 |
| THIR | `rustc_mir_build::thir` | 全类型化树（原 HAIR） | 自动解引用与强转显式化、模式穷尽检查、`check_unsafety` 与 `check_tail_calls` |
| MIR | `rustc_middle::mir` / `rustc_borrowck` / `rustc_mir_transform` | 显式类型 CFG | 借用检查（NLL/Polonius）、CTFE、Drop 展开、协程状态机、中层优化 |
| LLVM IR | `rustc_codegen_llvm` | SSA 机器级 IR | 单态化代码生成（[RS-08](./08-generics-monomorphization.md)）、目标优化与机器码发射 |

THIR 紧接 HIR typeck 按需生成，把隐式 `Deref`、自动引用与方法接收者形态全部显式化，并在降级 MIR 前独立跑完穷尽性检查、`check_unsafety.rs` 与 `check_tail_calls.rs` [[5]](https://rustc-dev-guide.rust-lang.org/thir.html)。由此 `build_mir` 只需把全类型化树摊平为基本块与控制流边，借用检查器不再面对表面语法糖。对照 Go 在前端树直接跑逃逸分析并交 GC 兜底（[GS-01](https://zyaochen.github.io/go-source-scroll/01-compile-frontend/)、[GS-03](https://zyaochen.github.io/go-source-scroll/03-escape-analysis/)），Rust 的零 GC 借用互斥要求独立 CFG 中层来承接路径敏感分析。

### 1.2 MIR 的极简 CFG 物理剖面：`Body`、`Place`、14 语句与 15 终结符

每个函数、闭包、协程、ADT 构造器或常量项都对应一份 `Body<'tcx>`（`compiler/rustc_middle/src/mir/mod.rs`） [[4]](https://rustc-dev-guide.rust-lang.org/mir/index.html)：

```rust
// compiler/rustc_middle/src/mir/mod.rs & syntax.rs (Rust 1.91.1 精简)
pub struct Body<'tcx> {
    pub basic_blocks: BasicBlocks<'tcx>,    // 有向 CFG：每块含线性 statements + 1 个 terminator
    pub phase: MirPhase,                    // 3 大方言共 6 个阶段
    pub local_decls: IndexVec<Local, LocalDecl<'tcx>>, // _0 返回值，_1..=arg_count 参数，其余局部/临时
    pub arg_count: usize,
    pub tainted_by_errors: Option<ErrorGuaranteed>,
}
pub struct Place<'tcx> {
    pub local: Local,                       // 紧凑整数索引 (_0, _1, ...)
    pub projection: &'tcx List<PlaceElem<'tcx>>, // 9 种 ProjectionElem 构成的访问路径
}
```

MIR 将复合表达式彻底拆成临时槽上的原子赋值。对照 Rust 1.91.1 `compiler/rustc_middle/src/mir/syntax.rs` 逐一计数，整套核心语法共 56 个构造子：

| 语法维度 | 变体数 | 核心代表变体 | 设计用意 |
|---|---:|---|---|
| `StatementKind` | 14 | `Assign`、`StorageLive`/`StorageDead`、`FakeRead`、`AscribeUserType`、`Retag`、`SetDiscriminant`、`Deinit`、`BackwardIncompatibleDropHint` | 基本块内顺序执行，绝不改变控制流 |
| `TerminatorKind` | 15 | `Goto`、`SwitchInt`、`Call`、`Drop`、`Return`、`UnwindResume`、`UnwindTerminate`、`Unreachable`、`TailCall`、`Assert`、`Yield`、`CoroutineDrop`、`FalseEdge`、`FalseUnwind`、`InlineAsm` | 基本块唯一出口，显式刻画正常边、panic 清理边、断言、协程挂起与内联汇编 |
| `Rvalue` | 15 | `Use`、`Ref`、`RawPtr`、`BinaryOp`、`UnaryOp`、`Cast`、`Aggregate`、`Discriminant`、`Len`、`ShallowInitBox` | 仅作 `Assign` 右值，原子化读写与借用点 |
| `ProjectionElem` | 9 | `Deref`、`Field`、`Index`、`ConstantIndex`、`Subslice`、`Downcast`、`OpaqueCast`、`UnwrapUnsafeBinder`、`Subtype` | 统一表达字段、下标与变体投影，供 `places_conflict` 与 `MovePath` 消费 |
| `BorrowKind` | 3 | `Shared`、`Fake(Deep\|Shallow)`、`Mut { Default\|TwoPhaseBorrow\|ClosureCapture }` | 把匹配守卫、两阶段借用与闭包唯一借用直接编码进 MIR |

`StatementKind` 中有三类零运行时代价的分析语句：`FakeRead` 与 `AscribeUserType` 保留 `match` 守卫读取和用户类型标注供 borrowck 核验，过检后由 `CleanupPostBorrowck` 清除；`StorageLive`/`StorageDead` 标定栈槽存活区间，兼供 borrowck 与 LLVM 栈复用；`Retag` 专供 Miri 跟踪指针别名来源。`TerminatorKind` 的 `Call` 与 `Drop` 同时显式连出正常 `target` 与展开 `unwind` 清理边，使借用检查器无需特判即可校验 panic 展开路径。

![MIR Body 物理剖面：基本块、局部槽与显式清理边](assets/20-mir-borrow-checker/fig-02.svg)

### 1.3 六阶段 `MirPhase` 流水线与 `Steal<Body>` 单次移交、MIR 优化级别

MIR 随查询链演进跨越 3 大方言、6 个子阶段（`compiler/rustc_middle/src/mir/mod.rs:96` 与 `compiler/rustc_mir_transform/src/lib.rs`） [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/lib.rs)：

| `MirPhase` 阶段 | 索引 | 所属 query | 关键 pass 与语义状态变化 |
|---|---:|---|---|
| `Built` | (1, 1) | `mir_built` | `build_mir` 产出原始 CFG；运行 MIR lint、`SimplifyCfg::Initial`、`SanityCheck` |
| `Analysis(Initial)` | (2, 1) | `mir_promoted` | 先确保 `mir_const_qualif` 完成；`steal()` 后运行 `PromoteTemps`；**`mir_borrowck` 在此执行** |
| `Analysis(PostCleanup)` | (2, 2) | `mir_drops_elaborated_and_const_checked` | 强制先完成 `tcx.mir_borrowck`，再 `steal()` 运行 `CleanupPostBorrowck` 删假边 |
| `Runtime(Initial)` | (3, 1) | `mir_drops_elaborated_and_const_checked` | 运行 `ElaborateDrops`、`AddRetag`、`ElaborateBoxDerefs`、`StateTransform`；**`mir_for_ctfe` 在此分叉** |
| `Runtime(PostCleanup)` | (3, 2) | `optimized_mir` | 运行 `LowerIntrinsics`、`RemovePlaceMention`、`SimplifyCfg::PreOptimizations` 并清空 `local_info` |
| `Runtime(Optimized)` | (3, 3) | `optimized_mir` | 跑完 `run_optimization_passes` 43 槽管线（42 步 pass + `Marker("PreCodegen")`），移交后端 |

整条管线用 `Steal<Body<'_>>` 避免跨阶段深拷贝 CFG：前置分析查询可只读 `borrow()`，下一阶段通过 `steal()` 一次性夺走所有权原地变换；任何乱序访问直接触发 ICE，架构上锁死 `mir_borrowck` 先于 `ElaborateDrops` 执行。

`run_optimization_passes`（`lib.rs:653`）编排 43 槽：前 3 槽前置插入 `CheckAlignment`/`CheckNull`/`CheckEnums` 防止 UB 被优化抹除；4–13 槽执行 `Inline` 及 ZST/无用 Drop 清理；14–38 槽集中执行 `ReferencePropagation`、SROA、`DeadStoreElimination`、`GVN`、`DataflowConstProp`、`JumpThreading`、`SimplifyComparisonIntegral`、`DestinationPropagation`、`CopyProp` 与 NRVO；39–43 槽经 `EnumSizeOpt { discrepancy: 128 }`、`CriticalCallEdges` 抵达 `PreCodegen` [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/lib.rs)。

开启强度由 `compiler/rustc_session/src/session.rs:594` 的 `mir_opt_level()` 控制：

```rust
// compiler/rustc_session/src/session.rs:594 (Rust 1.91.1)
pub fn mir_opt_level(&self) -> usize {
    self.opts.unstable_opts.mir_opt_level
        .unwrap_or_else(|| if self.opts.optimize != OptLevel::No { 2 } else { 1 })
}
```

即 debug（`opt-level=0`）默认 `mir_opt_level = 1`，`--release` 默认 `mir_opt_level = 2`。`JumpThreading` 与 `GVN` 等高激进度 pass 要求 `mir_opt_level >= 2`，导致日常 `cargo test` 完全不会触发该层变换，成为第 5.2 节 release 专属误编译的直接诱因。

![MirPhase 六阶段状态迁徙与 CTFE/代码生成分叉](assets/20-mir-borrow-checker/fig-03.svg)

---

## 第 2 章 · `rustc_borrowck` 内部求解器：MIR Typeck、SCC 区域推断与双路径校验

HIR 类型检查只校验类型形状，并不知道变量在哪一行最后一次读取。进入 `rustc_borrowck` 后，编译器会剥离全部旧生命周期，在 MIR CFG 上从零重建并求解区域约束。

### 2.1 `mir_borrowck` 的四步执行时序与三路数据流复合域

在 Rust 1.91.1 的 `compiler/rustc_borrowck/src/lib.rs` 中，每个类型检查根（函数、`const`/`static` 及内嵌闭包、协程、`promoted`）经 `do_mir_borrowck` 走完四步闭环 [[6]](https://rustc-dev-guide.rust-lang.org/borrow-check.html)[[7]](https://rustc-dev-guide.rust-lang.org/borrow-check/region-inference.html)：

```rust
// compiler/rustc_borrowck/src/lib.rs & nll.rs (Rust 1.91.1 精简)
let universal_regions = nll::replace_regions_in_mir(&infcx, &mut body_owned, &mut promoted);
let move_data = MoveData::gather_moves(body, tcx, |_| true);
let borrow_set = BorrowSet::build(tcx, body, locals_are_invalidated_at_exit, &move_data);

let MirTypeckResults { constraints, universal_region_relations, polonius_context, .. } =
    type_check::type_check(root_cx, &infcx, body, &promoted, universal_regions, ...);

let nll::NllOutput { regioncx, polonius_output, nll_errors, polonius_diagnostics, .. } =
    nll::compute_regions(root_cx, &infcx, body, ..., constraints, polonius_facts, polonius_context);

let (mut flow_analysis, flow_entry_states) =
    get_flow_results(tcx, body, &move_data, &borrow_set, &regioncx);
visit_results(body, traversal::reverse_postorder(body).map(|(bb, _)| bb),
    &mut flow_analysis, &flow_entry_states, &mut mbcx);
```

1. **区域重编号（`replace_regions_in_mir`）**：克隆 `mir_promoted` 的 `Body`，抽取函数签名自由区域（`UniversalRegions`，0 号固定为 `'static`），其余生命周期全部替换为新推演变量 `RegionVid`，并构造 `BorrowSet`（为每条 `Rvalue::Ref` 分配 `BorrowIndex`）与 `MoveData` 树 [[7]](https://rustc-dev-guide.rust-lang.org/borrow-check/region-inference.html)。
2. **MIR Typeck 与活跃度采集（`type_check::type_check`）**：逐句复核 MIR 类型、用户标注与 trait 约束，输出三类数据：`OutlivesConstraint`（`sup: sub`）、`TypeTest`（`T: 'x`）及 `LivenessValues`（`SparseIntervalMatrix<RegionVid, PointIndex>` 记录各区域处于存活态的 CFG 点区间）。
3. **SCC 拓扑区域求解（`RegionInferenceContext::solve`）**：`region_infer/mod.rs:551` 将 `OutlivesConstraint` 缩点为强连通分量 DAG（`Sccs<RegionVid, ConstraintSccIndex>`），因为互相 `outlives` 的区域值必相等。`propagate_constraints` 无需迭代，仅按 SCC 拓扑序单遍并入后继值 `scc_values.add_region(scc_a, scc_b)`，再核查 `TypeTest` 与自由区域越界（闭包则经 `ClosureRegionRequirements` 回传给外层创建者校验）。按 SCC 存储点集使 500 点大函数仅需约 1,764 B（28 SCC，`calc/20.py`）。
4. **三路数据流与 RPO 报错（`dataflow.rs`）**：`OutOfScopePrecomputer` 沿每笔借用保留点搜索其首次出界位置 `borrows_out_of_scope_at_location`，随后对 `Borrows`、`MaybeUninitializedPlaces`、`EverInitializedPlaces` 各自执行 `iterate_to_fixpoint`，最终沿逆后序（RPO）逐句调 `check_access_for_conflict` 报错。

![mir_borrowck 四阶段时序：重编号、约束求解与三路数据流](assets/20-mir-borrow-checker/fig-04.svg)

### 2.2 两种 borrowck 路径：常规函数体与 `const`/`static`/`promoted` 校验的分工

编译期常量与静态项同样可能借用临时值或破坏内部可变性，因此 `rustc` 将检查拆成常规函数与 const-eval 两条协同路径 [[8]](https://rustc-dev-guide.rust-lang.org/const-eval.html)[[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/lib.rs)：

| 维度 | 常规函数 / 闭包（type-check borrowck） | `const` / `static` / `const fn` / `promoted`（const-eval 协同路径） |
|---|---|---|
| 前置校验 | 无 `mir_const_qualif` | `mir_built` 后先跑 `mir_const_qualif`（`check_consts::check::Checker`），判 `HasMutInterior`、`NeedsDrop` 与递归 const 稳定性 |
| 活跃度粒度 | `LivenessValues::with_specific_points` 精确按点记录 | 主 `const`/`static` 走常规 `mir_borrowck`；`promoted` 用 `without_specific_points` 仅追踪存活区域集 |
| 移动校验 | 完整三路数据流 + `ElaborateDrops` | `lib.rs:462` 对每个 `promoted` 额外跑 `MoveVisitor` 拦 `&([S][0])` 移出；可选 `const_precise_live_drops` |
| 下游执行 | 经 43 槽 `optimized_mir` 进 LLVM | 从 `mir_drops_elaborated_and_const_checked` 分叉入 `mir_for_ctfe`（仅加 `CtfeLimit`），由 `InterpCx` 解释执行 |

const generics（如 `[u8; N + 1]` 的匿名常量 `AnonConst`）与 `const fn` 共用 `mir_for_ctfe`。`inner_mir_for_ctfe`（`lib.rs:466`）对 `const`/`static` 直接 `steal()`、对兼供运行时的 `const fn` 则 `clone()` 副本，刻意跳过全部 43 槽优化 pass，确保编译期求值不随 debug/release 优化档漂移。反过来，若 `static` 项在 MIR typeck 出现漏检（见第 5.1 节 Rust 1.41.0 事故），局部栈引用便会直接逃进全局静态变量。

### 2.3 区域图压缩与 NLL 流不敏感的数学根源

NLL 消除了大量词法花括号限制（[RS-01](./01-ownership-borrow-nll.md)），却在 RFC 2094 附录遗留了著名的 **Problem Case #3（跨函数条件控制流返回引用）** [[3]](https://rust-lang.github.io/rfcs/2094-nll.html)[[13]](https://blog.rust-lang.org/inside-rust/2023/10/06/polonius-update/)：

```rust
// RFC 2094 Problem Case #3 / Inside Rust Polonius update (2023-10-06)
fn get_default<'r, K: Hash + Eq + Copy, V: Default>(
    map: &'r mut HashMap<K, V>,
    key: K,
) -> &'r mut V {
    match map.get_mut(&key) {          // P0–P1: 发起贷款 L0，关联区域 '1
        Some(value) => value,          // P2–P4: 返回值 _0: &'r mut V，施加约束 '1: 'r
        None => {                      // P5–P7: value 已死，NLL 却仍判 L0 存活
            map.insert(key, V::default()); // P6: 发起 L1 -> NLL 报 E0499
            map.get_mut(&key).unwrap()
        }
    }
}
```

症结在于 NLL 的 `OutlivesConstraint` 求解是流不敏感（flow-insensitive）的：`Some` 分支 `P3` 处的 `_0 = move _5` 产生约束 `'1: 'r`，但进入 `propagate_constraints` 后约束图丢失了「仅在 `P3` 生效」的位置标签。因为 `'r` 是全函数 universal region，默认覆盖 CFG 全部 8 点（`P0..=P7`）与 `end('r)`；SCC 传播令 `'1` 吞下全部 8 点，下游 `OutOfScopePrecomputer` 由此判定 `L0` 在 `None` 分支的 `P5–P7` 仍未出界，在 `P6` 撞出 `E0499`。由 `calc/20.py` 精确追踪该 4 基本块、8 语句点 CFG：

| 求解器模型 | 贷款 `L0` 覆盖点数 | 占总 CFG 点比例 | `None` 分支（`P5–P7`）存活点数 | `P6`（`map.insert`）判定 |
|---|---:|---:|---:|---|
| NLL（流不敏感 SCC 点集） | 8 / 8 | 100.0% | 3 / 3 | 冲突报错 `E0499` |
| Polonius（流敏感贷款传播） | 5 / 8 | 62.5% | 0 / 3 | 合法放行（活跃面缩减 37.5%） |

2026 年 8 月 Rust 博客给出的 4 行最小复现更直白：`fn reborrow(a: &mut u8) -> &mut u8 { let b = &mut *a; if true { b } else { a } }` [[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)。只要在一个分支返回派生引用并在另一分支复用借用源，NLL 便无差别污染死分支。

---

## 第 3 章 · Polonius 两代架构：从 Datafrog Datalog 到树内图可达性（`-Zpolonius=next` / Polonius Alpha）

为了根治流不敏感盲区，Rust 团队八年间走过两代架构：第一代以外置 Datalog 验证数学模型却撞上性能墙，第二代在 `rustc_borrowck` 树内重构为稀疏局部图可达性，于 2026 年登陆 Nightly 默认开启。

### 3.1 心智模型翻转：从「生命周期 = CFG 点集」到「起源 = 贷款集合」

2018 年 4 月，Niko Matsakis 提出基于别名的借用检查新表述 [[10]](https://smallcultfollowing.com/babysteps/blog/2018/04/27/an-alias-based-formulation-of-the-borrow-checker/)：

- **NLL 视角**：生命周期 `'a` 是 CFG 点集，求解满足 `'a: 'b` 的最小点集；区域含点 `P` 即判定借用在 `P` 活跃。
- **Polonius 视角**：`'a` 改称起源（Origin），含义是「引用在当前点可能指向的借用贷款（Loan）集合」；`'a: 'b` 代表数据流子集关系 `'a ⊆ 'b`。

视角翻转后，`get_default` 豁然开朗：`P0` 处 `L0` 进入 `'1`；沿 `bb0 → bb1 (Some)` 路径，`L0` 经局部边 `'1@P3 → 'r@P3` 流入返回起源 `'r`；沿 `bb0 → bb2 (None)` 路径，进入 `P5` 时没有任何活跃变量携带 `'1`，`L0` 在 `P1 → P5` 边上立刻死亡，`P6` 的 `map.insert` 合法通过。

![get_default 在 NLL 与 Polonius 下的贷款传播时序对比](assets/20-mir-borrow-checker/fig-05.svg)

### 3.2 第一代 `-Zpolonius=legacy`：18 张 Datalog 事实表与性能撞墙

第一代原型（Rust 1.91.1 保留为 `-Zpolonius=legacy`，位于 `compiler/rustc_borrowck/src/polonius/legacy/`）将检查委托给外部 crate `polonius-engine`（基于 Datafrog）。核查 `polonius/legacy/facts.rs`，`RustcFacts` 定义 5 类整型 `Atom`（`Origin`、`Loan`、`Point`、`Variable`、`Path`），导出 18 张输入 `.facts` 关系表：

- **借用与子集核心（6 张）**：`loan_issued_at`、`universal_region`、`cfg_edge`、`loan_killed_at`、`subset_base`、`loan_invalidated_at`；
- **变量活跃度与析构（5 张）**：`var_used_at`、`var_defined_at`、`var_dropped_at`、`use_of_var_derefs_origin`、`drop_of_var_derefs_origin`；
- **移动路径与占位符（7 张）**：`child_path`、`path_is_var`、`path_assigned_at_base`、`path_moved_at_base`、`path_accessed_at_base`、`known_placeholder_subset`、`placeholder`。

`nll.rs:171` 默认以 `POLONIUS_ALGORITHM=Hybrid` 调用 `Output::compute` 求解。第一代虽在 2018 年就跑通全部 NLL 测试并接受 `#47680` [[10]](https://smallcultfollowing.com/babysteps/blog/2018/04/27/an-alias-based-formulation-of-the-borrow-checker/)[[25]](https://github.com/rust-lang/rust/issues/47680)，但因在每个 CFG 点 $`P`$ 显式展开子集传递闭包 `subset(O1, O2, P)`，最坏元组数达 $`|P| \cdot |O|^2`$——1,200 点、150 起源函数上界高达 2,700 万元组（308.99 MiB，约 309.0 MiB），2026 年 8 月官方博客将其定性为工程上无法上线的路线（non-starter） [[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)。

### 3.3 第二代 `-Zpolonius=next`（Polonius Alpha）：局部约束图、方差定向与单贷 DFS

2023 年 9–10 月，Niko Matsakis 与 Rémy Rakic（`@lqd`）通过《Polonius revisited》与《Polonius update》转入树内重构 [[11]](https://smallcultfollowing.com/babysteps/blog/2023/09/22/polonius-part-1/)[[12]](https://smallcultfollowing.com/babysteps/blog/2023/09/29/polonius-part-2/)[[13]](https://blog.rust-lang.org/inside-rust/2023/10/06/polonius-update/)。该架构已落地 Rust 1.91.1 `compiler/rustc_borrowck/src/polonius/`（`-Zpolonius=next`） [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/polonius/mod.rs)[[19]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/polonius/loan_liveness.rs)：

```rust
// compiler/rustc_borrowck/src/polonius/constraints.rs & loan_liveness.rs (Rust 1.91.1 节选)
pub(crate) struct LocalizedOutlivesConstraint {
    pub source: RegionVid, pub from: PointIndex,
    pub target: RegionVid, pub to: PointIndex,
}
struct LocalizedConstraintGraph {
    edges: FxHashMap<LocalizedNode, FxIndexSet<LocalizedNode>>, // 物理边：单点 typeck + 跨点活跃边
    logical_edges: FxHashMap<RegionVid, FxIndexSet<RegionVid>>, // 逻辑边：Locations::All 不按点物化
}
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

四项关键优化压缩了图规模并复用了全部 NLL 下游：

1. **虚拟化全点逻辑边并取消语句中点**：`convert_typeck_constraints` 只将 `Locations::Single` 局部化为物理边 `source@p → target@p`；`Locations::All` 全点约束存入 `logical_edges`，在 `outgoing_edges` 遍历时即时合成，直接省去 $`|P|`$ 倍物理边（1,200 点巨型函数省去 143,880 条边）。同时借 MIR 临时变量保证赋值左右值自由区域不相交，免去第一代语句中点（midpoint）拆分，顶点数减半。
2. **方差定向跨点活跃边**：`create_liveness_constraints` 按 `VarianceExtractor` 记录的 `ConstraintDirection` 在相邻 CFG 点 `p → q` 建边——协变（`Forward`）加 `O@p → O@q`，逆变（`Backward`）加 `O@q → O@p`，不变（`Bidirectional`，如 `&'a mut &'b T` 内部区域）加双向边 `O@p ↔ O@q`，允许贷款沿反向边「时间倒流」回溯早先约束以维护不变性健全。
3. **逐笔贷款单次 DFS 回接 NLL**：`compute_loan_liveness` 不求两两起源完整闭包，只对每笔贷款从 `(loan.region, reserve_location)` 跑一次 DFS，将活跃结果写入 `LiveLoans`（`SparseBitMatrix<PointIndex, BorrowIndex>`），经 `regioncx.record_live_loans` 喂给 `PoloniusOutOfScopePrecomputer`（`dataflow.rs:294`），下游三路数据流与错误诊断与 NLL 完全共享。
4. **2026 年 8 月 Polonius Alpha 的诚实边界**：`loan_liveness.rs:51-89` 注释明确指出，单图可达性对「时间倒流 + 借用覆盖（kill）」采用了保守近似（计划结合 `a-mir-formality` 形式化校验）。2026 年 8 月 4 日默认登 Nightly 的 Polonius Alpha（`#160456`，`-Zpolonius=off` 可回退）已放行 `reborrow`、`get_default` 与 `#47680` 主形态，但仍暂未接受部分条件循环重赋值（如 `while let Some(now) = p { if true { p = &mut now.next; } }`）；在 crates.io 前 10,000 个 crate 上多数几乎无显著回归（> 30 s 显著阈值 1%），高借用密度极端 crate 最坏观测到 2–3× 编译回归 [[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)。

![NLL、Polonius Legacy 与 Polonius Alpha 三代求解器对照](assets/20-mir-borrow-checker/fig-06.svg)

---

## 第 4 章 · Trait Solver 与 Borrowck 的耦合：从 Chalk 到 `rustc_next_trait_solver`

在 `rustc` 源码里，trait 求解与借用检查深度咬合：MIR typeck 每次规范化关联类型、解析闭包签名或推断不透明返回类型（`impl Trait`）都会回调 trait solver，而 trait solver 吐出的区域与高阶约束（HRTB `for<'a>`）正是 `rustc_borrowck` 的直接输入。

### 4.1 为什么 Trait Solver 决定 Borrowck 的上限

旧 trait solver（`compiler/rustc_trait_selection/src/traits/`）存在三处长期牵制 borrowck 的瓶颈：其一，含 `for<'a>` 占位符（`ty::PlaceholderRegion`）的高阶 `outlives` 约束被原样甩给 `rustc_borrowck/src/handle_placeholders.rs`，拖累 NLL 并阻断 Polonius 一阶局部图扩展 [[9]](https://rustc-dev-guide.rust-lang.org/solve/trait-solving.html)；其二，对方法签名 RPIT 存在大量特判，递归函数、TAIT 与 RTN 频现健全性缺口（[RS-02](./02-lifetimes-variance.md) 剖析的 `#25860` 高阶形式至今待新 solver 收尾）；其三，递归 auto trait 的共归纳缓存难以证明单调性。

### 4.2 从 Chalk 逻辑编程实验到共享 crate `rustc_next_trait_solver`

独立项目 Chalk 率先验证了用 SLG 逻辑编程、规范查询（canonical queries）与共归纳不动点重塑 Rust trait 系统的可行性 [[9]](https://rustc-dev-guide.rust-lang.org/solve/trait-solving.html)，但因独立维护一套类型数据结构导致与 `rustc` 双份同步成本过高。Types 团队遂在树内发起重构，基于 `rustc_type_ir` 与 `trait Interner` 抽出无 `TyCtxt` 硬绑定的共享 crate `rustc_next_trait_solver`（Rust 1.91.1 含 `canonicalizer.rs`、`coherence.rs`、`placeholder.rs`、`resolve.rs` 与 `solve/`），由 `rustc` 与 `rust-analyzer` 共用同一推理内核。

Rust 1.91.1 `compiler/rustc_session/src/config.rs:1053` 以双字段锁死分阶段切换策略：

```rust
// compiler/rustc_session/src/config.rs:1053 (Rust 1.91.1)
pub struct NextSolverConfig {
    pub coherence: bool = true,  // Rust 1.84 起在 coherence 阶段默认启用
    pub globally: bool = false,  // 全局启用（2026-08 起于 Nightly 默认开启）
}
```

其在 Rust 1.84 coherence 阶段上线前暴露的递归 auto-trait 挂起、`nalgebra` 回滚与 1.84.1 增量重编译修复已在 [RS-07](./07-trait-coherence-orphan.md) 第 5.2 节详述，此处不重复展开 [[14]](https://blog.rust-lang.org/inside-rust/2024/12/04/trait-system-refactor-initiative/)。

### 4.3 2026 双轨汇流：高阶约束下沉、编译提速与阻塞门禁 CI

2026 年 8 月 21 日，新一代 trait solver 默认在 Nightly 全局启用（`#160895`，`-Znext-solver=coherence` 可回退），被称为 Rust 初始发布以来最大的单次编译器内部变更 [[16]](https://blog.rust-lang.org/2026/08/21/enabling-next-solver-on-nightly/)：

1. **正确性与特性解封**：已修复逾 200 个 GitHub issue，统一 RPIT/TAIT/RTN 处理，为未来引入默认 trait bound（如 `Move`、`Forget`）铺路。
2. **大规模编译提速**：crates.io 前 20,000 个 crate 整体性能持平，而重度泛型仓库获数量级收益——`datafusion` 编译快超 8×，一套类型级国际象棋程序由旧求解器挂死缩短至约 1 分钟编译完成 [[16]](https://blog.rust-lang.org/2026/08/21/enabling-next-solver-on-nightly/)。
3. **与 Polonius 联合守门**：`rustc` 主干增设阻塞 CI 任务 `test-x86_64-gnu-next-trait-solver-polonius`（MCP 996），以新 solver 构建 stage 2 标准库并在 Polonius 对比模式下运行 UI 测试集；同时规划由新 solver 内部消解高阶 `outlives` 约束，只向 Polonius 交付简洁的一阶子集边界。

![HIR、MIR Typeck、新 Trait Solver 与 Polonius 的边界耦合](assets/20-mir-borrow-checker/fig-07.svg)

---

## 第 5 章 · 典型故障与公开事故：从 MIR 误编译到借用检查健全性缺口

借用检查器与 MIR 优化器本身也是数十万行复杂代码。历史上 MIR typeck 漏检、MIR 优化 pass 违背语义前提，以及 NLL 流不敏感的八年拉锯，都曾导致点版本紧急发版或大规模工程妥协。

### 5.1 【公开事故】Rust 1.41.0 MIR Typeck 跳过 `static` 项与 `Copy` `'static` 健全性漏洞（2020-02）

- **时间与症状**：2020 年 2 月 12 日，`rust-lang/rust#69114` 上报刚发布的 Rust 1.41.0 允许把局部栈引用 `&n` 赋给 `static mut BAR: &'static u8`，函数返回后解引用即触发栈 UAF [[20]](https://blog.rust-lang.org/2020/02/27/Rust-1.41.1/)。
- **根因**：1.41.0 改动 `static` 内部表示后，`rustc_borrowck` 的 MIR typeck 路径意外跳过对 `static` 项类型的校验，不再强制右端满足 `'static`；排查同一代码路径时，还一并揪出自 Rust 1.0 潜伏近五年的缺陷——`impl Copy for Foo<'static>` 经元组/数组字段投影（`foo.0`）两次 `drop` 时未检查 `'a: 'static`，将短命引用误作可按位复制值放行 [[20]](https://blog.rust-lang.org/2020/02/27/Rust-1.41.1/)。
- **处置**：2 月 20 日合并 PR `#69145`（*Fix MIR typeck soundness holes*）补齐两处校验，2 月 27 日紧急发布 Rust 1.41.1（同步修复 LLVM 9 误删分配越界检查的 `#69225`） [[20]](https://blog.rust-lang.org/2020/02/27/Rust-1.41.1/)。
- **遗留与教训**：`static`/const 路径与常规 `fn` 一旦分叉，重构极易造成校验盲区，编译器回归集从此固化对 `static mut` 生命周期逃逸与条件 `Copy` 投影的门禁。

### 5.2 【公开事故】Rust 1.80.1 `JumpThreading` 浮点误编译与 1.96.1 `SimplifyComparisonIntegral` 误删赋值（2024-08 / 2026-06）

- **时间与症状**：2024 年 7 月 26 日，`rust-lang/rust#128243` 报告区间库 `inari` 在 `u.inf() == 0.` 判断中，`cargo run`（debug）输出正确的 `1`，`--release` 却打印互相矛盾的 `-0 true` 与 `-0` [[21]](https://blog.rust-lang.org/2024/08/08/Rust-1.80.1/)[[22]](https://github.com/rust-lang/rust/pull/128271)。2026 年 6 月 21 日，`rust-lang/rust#158206` 再曝一例 release 专属 MIR 误编译：环形缓冲区中把 `if x { 1 } else { 0 }` 改写成 `x as u32` 后返回值静默错乱 [[23]](https://blog.rust-lang.org/2026/06/30/Rust-1.96.1/)[[24]](https://github.com/rust-lang/rust/pull/158214)。
- **根因**：两起事故均源于 `rustc_mir_transform` 纯 MIR 优化 pass，与 LLVM 无关：
  1. **Rust 1.78–1.80.0 `JumpThreading`**：该 pass 要求 `mir_opt_level >= 2`（仅 `--release` 默认开启；硬常量 `MAX_BACKTRACK = 5`、`MAX_COST = 100`、`MAX_PLACES = 100`），将值存为 `ScalarInt`（`u128`）按整型位模式比对等值 [[22]](https://github.com/rust-lang/rust/pull/128271)。由 `calc/20.py` 核对 IEEE 754 `f64`：`+0.0`（`0x0000_0000_0000_0000`）与 `-0.0`（`0x8000_0000_0000_0000`）位模式不等但 IEEE 相等（`true`）；`qNaN`（`0x7ff8_0000_0000_0000`）位模式相等但 IEEE 不等（`false`）。面对 `-0.0 == 0.0`，`JumpThreading` 判位模式不等并将分支直接折进 `else`。
  2. **Rust 1.96.0 `SimplifyComparisonIntegral`**：把整型/`char` 比较折入 `SwitchInt(move _N)` 时试图删除原赋值语句，未扫描同一基本块内位于 `SwitchInt` 之前的其他读取（如 `self.0 += x as u32`），且错把 `Operand::Move` 当作全块无后续使用的证明 [[24]](https://github.com/rust-lang/rust/pull/158214)。
- **处置**：PR `#128271` 在 `jump_threading.rs:524` 遇 `is_floating_point()` 直接 `return` 放弃浮点折叠（Rust 1.91.1 源码仍保留该护栏），随 Rust 1.80.1（2024-08-08）发布 [[21]](https://blog.rust-lang.org/2024/08/08/Rust-1.80.1/)；PR `#158214` 删除不安全清理逻辑，随 Rust 1.96.1（2026-06-30）发布 [[23]](https://blog.rust-lang.org/2026/06/30/Rust-1.96.1/)。

```rust
// compiler/rustc_mir_transform/src/jump_threading.rs:524 (Rust 1.91.1)
if value.const_.ty().is_floating_point() {
    // Floating point equality does not follow bit-patterns (-0.0 and NaN).
    return;
}
```

- **遗留与教训**：排查「debug 正常、release 算错」时，首选 `-Zmir-opt-level=0` 把 MIR 优化与 LLVM 后端一刀切开，避免在 LLVM IR 里盲目排错。

![JumpThreading 把浮点 -0.0 当整型位模式折叠致分支翻转](assets/20-mir-borrow-checker/fig-08.svg)

### 5.3 【公开事故】`rust#47680` 八年长跑、Polonius Alpha 性能尾损与 Rust for Linux MSRV 约束（2018–2026）

- **时间与症状**：2018 年 1 月提交的 `rust-lang/rust#47680` 暴露 NLL 循环游标失灵：对 `Option<&mut Self>` 做 `match` 迭代时，抽成函数可编译，内联进循环后即便 `Some` 分支覆写了游标，NLL 仍判原借用在 `None` 分支存活并拒收 [[13]](https://blog.rust-lang.org/inside-rust/2023/10/06/polonius-update/)[[25]](https://github.com/rust-lang/rust/issues/47680)。该缺陷悬置八年，迫使解析器、游标与缓存库在 stable 下退回二次查找或借助 `unsafe` 绕过。
- **根因与 2026 现实约束**：Polonius Alpha 于 2026 年 8 月 4 日默认登 Nightly，但同时显露两道现实约束：其一，crates.io 前 10,000 个 crate 多数回归极微，借用密集极端 crate 仍见最坏 2–3× 尾损 [[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)；其二，2026 年 10 月 Kangrejos 2026 会议（LWN 报道）上，Rust for Linux 维护者 Miguel Ojeda 指出内核虽随 stable/nightly CI 持续测试 Polonius 且兼容良好，但因旧编译器曾含已修复的 Polonius 缺陷，在内核抬升 MSRV 前无法无条件依赖 Polonius [[26]](https://lwn.net/Articles/1099606/)。
- **处置与演进**：上游团队聚焦压低尾损并在 Nightly 保留 `-Zpolonius=off`；锁定保守 MSRV 的大型系统则先将 Polonius 用作 Nightly 提前校验，待稳定且跨过 MSRV 窗口后再清理变通写法。

### 5.4 【示意】高借用密度函数在 NLL、Polonius Legacy 与 Polonius Alpha 下的图规模与编译耗时推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/20.py` 复算得出）。

按 CFG 点数 $`P`$、起源数 $`O`$、贷款数 $`L`$ 与每点平均活跃起源数 $`k_{\text{live}}`$ 建模四档函数，对照 NLL（0.35 SCC 缩点比与位矩阵）、Legacy Datalog（逐点子集闭包上界 $`|P| \cdot |O|^2`$ × 12 B）与 Polonius Next（16 B 物理边 + `logical_edges` 虚拟化全点约束）：

| 函数规模档位 | 参数（$`P, O, L, k_{\text{live}}`$） | NLL SCC 位矩阵 | Legacy 最坏元组（内存上界） | Polonius Next 物理边（内存） | 虚拟逻辑边省去 | 较 Legacy 压缩比 |
|---|---|---:|---:|---:|---:|---:|
| 小型业务函数 | 40, 12, 6, 4 | 5 SCC / 25 B | 5,760（0.07 MiB） | 245 边（3.9 KiB） | 390 边 | 23.5× |
| 中型状态机 | 200, 40, 20, 6 | 14 SCC / 350 B | 320,000（3.66 MiB） | 1,776 边（28.0 KiB） | 6,368 边 | 180.2× |
| 大型解析器函数 | 500, 80, 40, 8 | 28 SCC / 1,764 B | 3,200,000（36.62 MiB） | 5,820 边（91.4 KiB） | 31,936 边 | 549.8× |
| 宏生成巨型函数 | 1,200, 150, 80, 10 | 53 SCC / 7,950 B | 27,000,000（308.99 MiB） | 17,280 边（270.9 KiB） | 143,880 边 | 1,562.5× |

数据定量揭示两条规律：第一，在 1,200 点巨型函数中，Legacy 上界达 2,700 万元组（308.99 MiB，约 309.0 MiB），Polonius Next 借稀疏边与逻辑边虚拟化压至 17,280 物理边（270.9 KiB，压缩 1,562.5×）；第二，Polonius Next 仍需对 $`L = 80`$ 笔贷款逐一 DFS，最坏工作量与 $`L \cdot P`$ 成正比。设某 120.0 s CI 构建中 `rustc_borrowck` 占 8.0%，遭遇 2.5× 尾损仅增至 134.4 s（+12.0%）；若巨型宏函数把占比推到 25.0%，2.5× / 3.0× 尾损会把总构建拖至 165.0 s（+37.5%）与 180.0 s（+50.0%）。将 $`(P=1{,}200, L=80)`$ 均匀拆为 4 个 $`(P=300, L=20)`$ 子函数，总 $`L \cdot P`$ 立刻从 96,000 降至 24,000（-75.0%）。

![借用报错与疑似 MIR 误编译四步排查决策树](assets/20-mir-borrow-checker/fig-09.svg)

---

## 第 6 章 · Runbook：MIR 检视、Borrowck 排障、Polonius 试跑与误编译二分清单

- [ ] **用 `-Zmir-opt-level=0` 切开 MIR 误编译与 LLVM 问题**：debug 正常而 `--release` 输出异常时关闭 MIR 优化复测，若恢复一致即定界为 MIR pass 缺陷。命令：`RUSTFLAGS="-Zmir-opt-level=0" cargo +nightly test --release`。事故：Rust 1.80.1 [[21]](https://blog.rust-lang.org/2024/08/08/Rust-1.80.1/)、1.96.1 [[23]](https://blog.rust-lang.org/2026/06/30/Rust-1.96.1/)。
- [ ] **导出可疑 pass 变换前后 MIR diff**：对目标函数过滤导出 `JumpThreading`/`SimplifyComparisonIntegral`/`GVN` 的 `before`/`after` 文本核对终结符与赋值删改。命令：`RUSTFLAGS="-Zdump-mir=JumpThreading -Zdump-mir-filter=my_fn" cargo +nightly build --release && diff -u mir_dump/*before.mir mir_dump/*after.mir`。事故：PR `#128271` [[22]](https://github.com/rust-lang/rust/pull/128271)、`#158214` [[24]](https://github.com/rust-lang/rust/pull/158214)。
- [ ] **导出 NLL 与 SCC 图诊断复杂 `E0499`/`E0502`/`E0597`**：报错跨多分支或涉及闭包约束时，渲染 `regioncx.scc.dot` 追踪污染源。命令：`RUSTFLAGS="-Zdump-mir=nll -Zdump-mir-filter=get_default" cargo +nightly check && dot -Tsvg mir_dump/*regioncx.scc.dot -o scc.svg`。机制：第 2.1 节 [[7]](https://rustc-dev-guide.rust-lang.org/borrow-check/region-inference.html)。
- [ ] **用 Nightly `-Zpolonius=next` 甄别 NLL 假阳性，stable 零无证 `unsafe` 绕过**：若 Polonius 通过，stable 侧改用 `HashMap::entry`、索引句柄或拆读写阶段，无 Miri 证明的裸指针强转阈值 = 0。命令：`RUSTFLAGS="-Zpolonius=next" cargo +nightly check`。事故：`rust#47680` [[25]](https://github.com/rust-lang/rust/issues/47680)。
- [ ] **夜间 CI 预检 Polonius Alpha 与新 Trait Solver 回归**：对比 Nightly 默认与回退标志耗时，单 crate 增量超 15% 或新增报错即归档 `-Zself-profile` 上报上游。命令：`cargo +nightly build --timings && RUSTFLAGS="-Zpolonius=off -Znext-solver=coherence" cargo +nightly build --timings`。来源：2026-08 公告 [[15]](https://blog.rust-lang.org/2026/08/04/enabling-polonius-alpha-on-nightly/)[[16]](https://blog.rust-lang.org/2026/08/21/enabling-next-solver-on-nightly/)。
- [ ] **拆分巨型状态机或宏展开函数压制 Polonius 尾损**：单函数基本块超 150 个或 `mir_borrowck` 占总编译时间 > 20% 时按阶段拆为 3–4 个子函数（4 等分可减 75.0% 遍历量，本地复算跑 `python3 calc/20.py`）。命令：`RUSTFLAGS="-Zself-profile=prof" cargo +nightly build && summarize summarize prof/*.mm_profdata | head -n 30`。机制：第 5.4 节。
- [ ] **审计 `static mut` 生命周期赋值与条件 `'static` `Copy` 实现**：高危 `static mut` 新增阈值 = 0（改用 `OnceLock`/`LazyLock`/`AtomicPtr`），核查 `impl Copy for T<'static>`，工具链避开 1.41.0。命令：`rg -n "static mut|impl\s+Copy\s+for.*'static" src/`。事故：Rust 1.41.1 [[20]](https://blog.rust-lang.org/2020/02/27/Rust-1.41.1/)。
- [ ] **核对 `const fn` 在 CTFE 与运行时 `optimized_mir` 行为一致**：同时单测 `const X = f(...)`（`mir_for_ctfe`）与 `black_box` 运行时调用（`optimized_mir`），差异数阈值 = 0。命令：`cargo test --release && cargo +nightly miri test`。机制：第 1.3 / 2.2 节 [[8]](https://rustc-dev-guide.rust-lang.org/const-eval.html)。
- [ ] **用 `cargo-bisect-rustc` 自动化二分定位编译器回归**：升级 `rustc` 触发新增报错、ICE 或 release 偏差时，10 分钟内二分锁定精确提交。命令：`cargo bisect-rustc --start=2025-11-01 --end=2026-08-30 -- test --release`。机制：第 5.2 节。
- [ ] **CI 测试矩阵并行跑通 Debug（`mir-opt-level=1`）与 Release（`mir-opt-level=2`）**：核心数值与解析 crate 同步纳入 `cargo test --release`，浮点边界覆盖 `+0.0`、`-0.0`、`NaN`（覆盖率 = 100.0%）。命令：`cargo test && cargo test --release`。事故：Rust 1.80.1 [[21]](https://blog.rust-lang.org/2024/08/08/Rust-1.80.1/)。
- [ ] **用 `-Znll-facts` 导出约束事实支撑上游故障单**：发现疑似 Polonius 健全性缺陷或极端耗时样本时，连同最小复现代码一并落盘提交。命令：`RUSTFLAGS="-Znll-facts -Znll-facts-dir=facts_out" cargo +nightly check`。机制：第 3.2 节 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_borrowck/src/polonius/mod.rs)。
- [ ] **MSRV 锁定项目分轨验证前沿借用检查**：CI 并行跑 MSRV stable 与最新 nightly，未抬升 MSRV 前不在主源码引入新借用接受规则依赖。命令：`cargo +<MSRV> check --all-targets && cargo +nightly check --all-targets`。案例：Rust for Linux [[26]](https://lwn.net/Articles/1099606/)。

---

## 延伸阅读

本书相邻篇目：

- [RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md)：Move、`MovePath`、`places_conflict` 与 RFC 2025 两阶段借用细节。
- [RS-02｜所有权与借用｜生命周期、亚型与 variance 的编译期推理](./02-lifetimes-variance.md)：协变、逆变与不变规则（Polonius 跨点边定向基础）及 `#25860` 复盘。
- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：`MirPhase::Runtime(Initial)` 中 `ElaborateDrops` 的展开规则与 drop flag。
- [RS-07｜类型与容器｜trait、coherence 与孤儿规则](./07-trait-coherence-orphan.md)：Rust 1.84 新 trait solver 在 coherence 阶段上线挂起与 1.84.1 修复全过程。
- [RS-08｜类型与容器｜泛型、单态化与动态分派的代价](./08-generics-monomorphization.md)：`optimized_mir` 之后的单态化实例化与代码膨胀成本。
- [RS-21｜编译器与规格｜Cargo、crate 解算与 MVS 树](./21-cargo-crates-mvs.md) 与 [RS-22｜编译器与规格｜声明宏、过程宏与 proc-macro2/quote/syn](./22-macros-decl-proc.md)：包解算以及 AST 阶段宏展开位置。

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
