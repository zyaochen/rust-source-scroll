# RS-02｜所有权与借用｜生命周期、亚型与 variance 的编译期推理

> **一句话**：Rust 把「引用何时有效」编码为零运行时字节的 region（区域）泛型参数，再借助四元格不动点 variance（型变）推理、`PhantomData` 零字节契约、高阶生命周期宇宙隔离（HRTB）与 Rust 1.82–1.87 的精确捕获 `use<..>`，在编译期一次性消解悬垂引用与别名写入。
>
> 🎯 **这篇文档解决什么问题**：
> - 函数签名把两个引用都标成 `'a`（`fn foo<'a, T>(x: &'a mut &'a T)`），逻辑上只在函数内改写一次指针，调用后却把整个局部槽位永久锁死，连只读打印都触发 `E0502`；
> - 完全相同的恒等闭包 `|x| x`，写成 `let f = |x: &str| x;` 时无法在两个不同生命周期的作用域里各调一次，塞进 `Box<dyn Fn(&str) -> &str>` 后却顺利通过编译；
> - 在 `fn` 上顺手补了一条看似无害的 `where 'a: 'a` 或 `where T: 'a`，函数项便丧失向 `for<'a> fn(&'a T)` 强转的能力，连高阶回调接口都接不进去；
> - 封装裸指针容器时把 `*mut T` 错换成 `*const T`（或依赖 `NonNull<T>` 却漏加不变 `PhantomData`），零 `unsafe` 业务代码即可构造安全 UAF，或者在升级 Rust 2024 后因返回位置 `impl Trait` 过捕获意外卡死既有调用方。
>
> 使用方式：第 1 章拆解 `RegionKind` 八变体、outlives 偏序格与省略/默认边界规则；第 2 章解剖 `rustc_hir_analysis` 的四元格 variance 推理算法与 `&'a mut &'a T` 算例；第 3 章梳理 `PhantomData` 九种模式、`NonNull<T>` 与 dropck；第 4 章解析早晚绑定、闭包推导分叉、HRTB `leak_check` 与 Rust 2024 `use<..>`；第 5 章复盘 `rustc#25860`、`cell-project`、`qcell`、`self_cell`、`bumpalo`、`rusqlite` 公开事故及迭代器布局推演。排障与门禁可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **生命周期本质是编译期 region 参数，进入代码生成前全部擦除为零字节**：Rust 1.91.1 的 `compiler/rustc_type_ir/src/region_kind.rs` 用 8 个 `RegionKind` 变体承载同一源级 `'a` 在 HIR、类型推导、高阶检查与代码生成间的形态流转，最终在 MIR codegen 前统一擦除为 `ReErased` [[21]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_type_ir/src/region_kind.rs)；MIR borrowck 则把全部 `'a: 'b` outlives 约束压缩为强连通分量（SCC）有向无环图做单向并集传播。
- **Rust 的亚型只生于生命周期与高阶绑定，variance 由全 crate 四元格不动点算法自动求解**：移除生命周期后 Rust 不存在传统面向对象继承亚型 [[5]](https://doc.rust-lang.org/reference/subtyping.html)。自 RFC 738 起，编译器沿用 Altidor 等人 PLDI 2011 论文的四元格（`*`/`+`/`-`/`o`）与 `xform`/`glb` 运算自动推导全部结构体与枚举的 variance [[13]](https://rust-lang.github.io/rfcs/0738-variance.html)[[10]](https://people.cs.umass.edu/~yannis/variance-extended2011.pdf)；在 `compiler/rustc_hir_analysis/src/variance/solve.rs` 中每个泛型变量从 `Bivariant (*)` 单调下降至多 2 次（$V$ 个变量总更新次数上限 $`2V`$），且全语言仅在 `fn(T)` 参数位置存在逆变 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_analysis/src/variance/solve.rs)[[1]](https://doc.rust-lang.org/nomicon/subtyping.html)。
- **`PhantomData<T>` 与 `NonNull<T>` 用零额外字节接管三项静态分析**：`PhantomData<T>` 占 0 B（对齐 1 B），在 `variance/terms.rs` 中与 `UnsafeCell<T>` 构成全编译器仅有的两处硬编码 variance lang item，组合不同类型参数可精确调控 variance、`Send`/`Sync` 与 dropck [[3]](https://doc.rust-lang.org/nomicon/phantom-data.html)。`NonNull<T>` 在 `library/core/src/ptr/non_null.rs` 内嵌 `*const T`（协变）并靠非零位模式令 `Option<NonNull<T>>` 保持 8 B，较 `Option<*const T>`（16 B）在 1,000,000 个可选句柄下净省 7.6 MiB（50.0%），但对外暴露内部可变性时欠缺不变标记即成安全漏洞 [[23]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ptr/non_null.rs)。
- **闭包高阶推导与函数早晚绑定取决于预期签名与 `where` 子句，Rust 1.82–1.87 用 `use<..>` 重构 RPIT 捕获**：`compiler/rustc_hir_typeck/src/closure.rs` 在 `expected_sig` 为 `Some` 时将高阶 `for<'a>` 注入闭包并经 `UniverseIndex` 与 `leak_check` 隔离检查，无预期签名则退化为单一存在变量 `'?0` [[22]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_typeck/src/closure.rs)[[2]](https://doc.rust-lang.org/nomicon/hrtb.html)。Rust 1.82 与 1.87 分别在普通函数与 trait 定义中稳定 `+ use<..>` 精确捕获语法，配合 Rust 1.85（Edition 2024）默认全捕获规则彻底淘汰 `Captures` 技巧 [[17]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)[[18]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)[[19]](https://blog.rust-lang.org/2025/05/15/Rust-1.87.0/)。
- **隐式边界与 variance 破缺在历史上反复击穿安全 Rust 边界**：`rust-lang/rust#25860` 于 Rust 1.0 发版 13 天后曝光，利用嵌套引用隐式 outlives 边界在函数指针亚型强转中丢失，让零 `unsafe` 代码可构造安全 `transmute`（`cve-rs` / `RUSTSEC-2025-0028`），直至 3,389 天（9.3 年）后的 Rust 1.83 经 PR `#129021` 才封堵非高阶分支 [[24]](https://github.com/rust-lang/rust/issues/25860)[[25]](https://github.com/rust-lang/rust/pull/129021)[[26]](https://rustsec.org/advisories/RUSTSEC-2025-0028.html)；生态库 `cell-project`、`qcell`、`self_cell` 亦因协变误设先后披露 UAF 或可变别名漏洞 [[27]](https://rustsec.org/advisories/RUSTSEC-2020-0164.html)[[28]](https://rustsec.org/advisories/RUSTSEC-2022-0007.html)[[29]](https://rustsec.org/advisories/RUSTSEC-2023-0070.html)。

沿着「结构、时序、成本、演进」四维，本篇聚焦所有权系统的类型推理层：剖析 `RegionKind`、`Variance` 与 `PhantomData` 的编译器结构，追踪借用锁死、闭包推导与 `leak_check` 时序，以 `calc/02.py` 复算四元格代数、不动点轮次、9 种 `PhantomData` 组合与空指针优化字节成本，并串起从 RFC 141/387/738/1214 到 Rust 1.85/1.87 的十年演进（阅读地图对照《Rust 语言圣经》[[7]](https://github.com/sunface/rust-course) 与 Rustonomicon [[1]](https://doc.rust-lang.org/nomicon/subtyping.html)，实现细节以 Rust 1.91.1 源码核实）。边界：词法作用域到 NLL 与两阶段借用归 [RS-01](./01-ownership-borrow-nll.md)，析构顺序与 drop flag 归 [RS-03](./03-drop-raii-destructors.md)，Edition 2024 全局变化归 [RS-04](./04-edition-2015-2018-2021-2024.md)，闭包捕获字段细分归 [RS-09](./09-closure-iterator-zero-cost.md)，`UnsafeCell` 内部可变性归 [RS-15](./15-cell-unsafe-cell-interior-mut.md)，MIR borrowck 与 Polonius 归 [RS-20](./20-mir-borrow-checker.md)。

![Rust 生命周期体系十年演进：从手动标注到精准捕获](assets/02-lifetimes-variance/fig-01.svg)

| 章节 | 回答的线上/编译问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `'a` 在编译器里到底是什么，为何 `Box<dyn Trait>` 默带 `'static` | `RegionKind` 8 变体、SCC 传播、RFC 1214/2093、对象默认边界 | `rustc` 诊断、`-Zdump-mir` |
| 第 2 章 | 为何 `&'a mut &'a T` 会锁死变量，`rustc` 如何算互递归结构体 variance | 四元格 `xform`/`glb`、`solve.rs` 2 次上限不动点、两级增量查询 | `#[rustc_variance]`、`calc/02.py` |
| 第 3 章 | 封装裸指针或 `NonNull<T>` 时该配哪种 `PhantomData`，dropck 何时拦截 | 9 种 `PhantomData` 模式、空指针 niche 优化、RFC 1238 / `#[may_dangle]` | `std::mem::size_of`、`miri` |
| 第 4 章 | 裸闭包为何不满足 `for<'a>`，为何 `where 'a: 'a` 破坏高阶强转，Edition 2024 RPIT 怎么放行 | early/late-bound、`closure.rs` 预期签名分叉、`leak_check`、`+ use<..>` | `cargo check`、`clippy` |
| 第 5 章 | 真实 Rust 编译器与主流 crate 因 variance / 生命周期出过哪些内存安全事故 | `#25860` / `cve-rs`、`cell-project`/`qcell`/`self_cell`、`bumpalo`/`rusqlite` | `cargo audit`、`miri` |
| 第 6 章 | 排查生命周期锁死、闭包 HRTB 报错与审计 `unsafe` 容器怎么查与设门禁 | 12 项量化核查、静态检查命令与安全基线 | `cargo audit`、`clippy`、`miri` |

---

## 第 1 章 · 生命周期作为 region 与 outlives 格推理

源码里的 `'a` 并非附加在值上的运行时生存计时器，而是与其他类型参数 `T` 平起平坐的泛型参数，在编译器内部被称为 region（区域）——它在控制流图上对应一组程序点集合，在进入机器码生成前被彻底擦除。

### 1.1 `RegionKind` 八变体与 MIR borrowck 的 SCC 传播

在 Rust 1.91.1 的 `compiler/rustc_type_ir/src/region_kind.rs` 中，一个生命周期从语法树降级到最终机器码，最多以 8 种 `RegionKind` 变体存在 [[21]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_type_ir/src/region_kind.rs)：

```rust
// compiler/rustc_type_ir/src/region_kind.rs (Rust 1.91.1 节选)
pub enum RegionKind<I: Interner> {
    ReEarlyParam(I::EarlyParamRegion),           // 结构体或早绑定泛型参数，如 struct Foo<'a>
    ReBound(DebruijnIndex, I::BoundRegion),      // for<'a> 绑定器内的高阶或晚绑定 region
    ReLateParam(I::LateParamRegion),             // 进入函数体后解放的晚绑定自由 region
    ReStatic,                                    // 'static：region 格的顶元素
    ReVar(RegionVid),                            // 类型推导与 NLL 求解期的推理变量 '?0
    RePlaceholder(I::PlaceholderRegion),         // enter_forall 产生的 Skolem 占位符 '!1
    ReErased,                                    // MIR 优化与 codegen 期擦除态（0 运行期成本）
    ReError(I::ErrorGuaranteed),                 // 诊断错误传播占位
}
```

这 8 种变体划分出三条清晰边界：第一，带 `DebruijnIndex` 绑定深度的 `ReBound` 不会被擦除，直接参与 trait 选择与 `TypeId` 区分——因此 `for<'a> fn(&'a ())` 与 `fn(&'static ())` 在类型系统里是两个截然不同的类型。第二，类型检查进入函数体时调用 `tcx.liberate_late_bound_regions` 将函数签名里的晚绑定 `ReBound` 转为 `ReLateParam`，像常量一样对待；而遇到高阶义务 `for<'a>` 时改用 `RePlaceholder` 生成属于新宇宙（`UniverseIndex`）的占位符。第三，进入 MIR borrowck 后，`RegionInferenceContext`（`compiler/rustc_borrowck/src/region_infer/mod.rs`）把全部 region 统一映射为索引 `RegionVid`，并按起源分成 `FreeRegion`、`Placeholder`、`Existential` 三类代表元。

借用检查器并非逐条盲目枚举 outlives 关系，而是先以每条 `A: B` 约束建有向边 `A -> B`，求取图的强连通分量（SCC，存储于 `constraint_sccs`）；同一 SCC 内的 region 互为 outlives，必然拥有完全相同的最终点集。随后 `propagate_constraints()` 沿 SCC 压缩后的有向无环图（DAG）做一次线性遍历：对每个 SCC `A` 与其后继 `B` 执行 `scc_values.add_region(scc_a, scc_b)`，把 `B` 的活跃点集与自由 region 集合并入 `A`。传播结束后，`check_type_tests()` 与区域校验核对两件事：每个 `FreeRegion` 是否被迫包含了自己本无权覆盖的外部 region，以及每个 `Placeholder` 是否逃逸出所属宇宙。

![RegionKind 八变体与编译期生命周期流转槽位](assets/02-lifetimes-variance/fig-02.svg)

### 1.2 outlives 偏序格、RFC 1214 良构性与 RFC 2093 隐式推导

两个 region 之间的 `outlives` 关系写作 `'a: 'b`（读作 `'a` 至少活得和 `'b` 一样长，集合论上即 `'a` 所包含的程序点集合是 `'b` 的超集）。在这个偏序格中，`'static` 位于最顶层（包含整个程序与全部宇宙），函数签名传入的具名参数位于中层，各高阶绑定器开启的 `Placeholder(U_n)` 构成互不可比的独立分支，格底则是各宇宙对应的空区域 `empty(U_n)` [[21]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_type_ir/src/region_kind.rs)。

对于类型与生命周期的混合约束 `T: 'a`，语义是「类型 `T` 内部直接或间接包含的每一个引用生命周期都至少活过 `'a`」。一个容易踩坑的误解是把 `T: 'static` 读成「`T` 只能是静态引用」：实际上 `String`、`Vec<u64>`、`Arc<Config>` 不含任何非静态借用，全部满足 `T: 'static`——`T: 'static` 表达的是「不含任何短命借用，可安全持有至任意时刻」，而非「值必须永不释放」。

围绕 outlives 约束与类型良构性（Well-Formedness，简称 WF），Rust 经历了两轮关键架构重塑：

1. **RFC 1214（2015 年 7 月，Projections, Lifetimes, and Well-Formedness）**：Rust 1.0 刚发布时，关联类型投影 `<T as Trait>::Item: 'a` 的 outlives 规则与各语法项的 WF 检查均存在缺口，引发 `#24622` 等 unsound 缺陷与 `#23442` 易用性问题 [[14]](https://rust-lang.github.io/rfcs/1214-projections-lifetimes-and-wf.html)。RFC 1214 将 outlives 规则确立为语法结构驱动，系统性规定在结构体、枚举、函数项、trait 与 impl 上统一执行 WF 检查——只要出现 `&'a T`，编译器即要求 `T: 'a` 成立。当年对 crates.io 的初测影响 43 个根 crate（其中 40 个触发未来兼容性警告 FCW，3 个直接报错，见 `calc/02.py` 汇总），社区借分阶段警告平稳过渡。
2. **RFC 2093（2017 年 8 月，Rust 1.30 稳定，Infer outlives requirements on structs）**：RFC 1214 强制 WF 检查后，开发者每写一个 `struct Ref<'a, T>(&'a T)` 都被迫手写冗长的 `where T: 'a` [[15]](https://rust-lang.github.io/rfcs/2093-infer-outlives.html)。Rust 1.30 落地 RFC 2093，在 `compiler/rustc_hir_analysis/src/outlives/implicit_infer.rs` 中以全 crate 不动点循环 `infer_predicates` 遍历所有结构体、枚举与联合体的字段：一旦字段中出现 `&'a T` 或另一个已知带 `T: 'a` 约束的 ADT，便自动把 `T: 'a` 注入该类型的显式谓词集合（超过递归上限即报溢出致命错误）。这套由字段推导出的结构体约束，随后会被函数签名作为隐式边界（implied bounds）吸收进 `ParamEnv`，使函数体无需重复声明 `where T: 'a` 即可假定其成立。

### 1.3 生命周期省略、trait object 默认边界与无界生命周期风险

为降低日常编码负担，Rust 在两处提供了自动补全规则，同时在 `unsafe` 边界留有一处高危悬崖：

- **函数与 `impl` 头的三条省略规则（RFC 141 + Rust 1.31 / Edition 2018）**：RFC 141 调研标准库后测得三条省略规则可消除约 87% 的手写生命周期标注 [[11]](https://rust-lang.github.io/rfcs/0141-lifetime-elision.html)：（1）每个被省略的输入位置获得独立生命周期参数；（2）若输入中恰好只有 1 个生命周期位置，则赋给所有被省略的输出位置；（3）方法签名若含 `&self` 或 `&mut self`，则把 `self` 的生命周期赋给所有被省略的输出位置 [[6]](https://doc.rust-lang.org/reference/lifetime-elision.html)。Rust 1.31（Edition 2018）进一步允许在 `impl` 头与路径里写匿名占位 `'_`（如 `impl Reader for BufReader<'_>`）。
- **trait object 默认边界（RFC 599 与 RFC 1156）**：当 `dyn Trait` 省略末尾 `+ 'lt` 时，并不走上述函数省略规则，而是由最内层包裹类型决定 [[6]](https://doc.rust-lang.org/reference/lifetime-elision.html)——`Box<dyn Trait>` 的 `Box<T>` 无生命周期边界，因此默认等价于 `Box<dyn Trait + 'static>`；`&'a dyn Trait` 因 `&'a T` 含唯一边界 `T: 'a`，默认等价于 `&'a (dyn Trait + 'a)`；嵌套写法 `&'a Box<dyn Trait>` 仍由最内层 `Box` 定界，依旧是 `&'a Box<dyn Trait + 'static>`。若内层泛型同时存在两条边界（如 `TwoBounds<'a, 'b, T: ?Sized + 'a + 'b>`），省略便直接报错。
- **无界生命周期（Unbounded Lifetimes）**：在 `unsafe` 块中解引用裸指针（`unsafe { &*ptr }`）或调用 `std::mem::transmute`，会凭空创造出一个没有任何输入来源约束的无界生命周期 [[4]](https://doc.rust-lang.org/nomicon/unbounded-lifetimes.html)。这种生命周期比 `'static` 更危险：它能迎合上下文任意要求（甚至自动贴合成 `&'a &'a T` 躲过检查）。工程上防止泄漏的最低成本手段，是在函数签名边界利用省略规则把输出生命周期强行绑定到输入 `&self` 或某个具名借用上，绝不写出 `fn get<'a>(p: *const T) -> &'a T` 这种输入无 `'a` 而输出凭空冒出 `'a` 的签名。

![outlives 偏序格与对象默认生命周期边界作用域](assets/02-lifetimes-variance/fig-03.svg)

---

## 第 2 章 · 亚型与 variance：四元格、不动点算法与 `&'a mut &'a T` 陷阱

当函数期望接收 `&'short str`，传入 `&'static str` 却能零转换通过编译；但若换成 `&mut &'short str` 与 `&mut &'static str`，编译器立刻拒之门外。决定这种「能否安全替代」的正是亚型（subtyping）与 variance（型变）。

### 2.1 亚型仅生于生命周期与高阶绑定，四元格代数由 `xform` 与 `glb` 封闭

与 Java 或 C++ 的类继承亚型不同，Rust Reference 明确限定亚型仅存在于两处：生命周期的 variance 关系，以及高阶生命周期函数指针/trait 对象向具体生命周期实例的替代（例如 `for<'a> fn(&'a i32) -> &'a i32 <: fn(&'static i32) -> &'static i32`） [[5]](https://doc.rust-lang.org/reference/subtyping.html)。若把全部生命周期擦除，Rust 中两个类型之间仅剩相等关系。

记 `Sub <: Super` 表示「任何期望 `Super` 的位置都可安全提供 `Sub`」。对生命周期而言，`'long <: 'short` 当且仅当 `'long: 'short`（活得更长的引用能满足更短作用域的全部要求） [[1]](https://doc.rust-lang.org/nomicon/subtyping.html)。泛型构造器 `F<T>` 在参数 `T` 上的 variance 共有四种内部状态，定义于 `compiler/rustc_type_ir/src/lib.rs` 第 213–278 行（遵循 Altidor 等人 PLDI 2011 论文符号） [[10]](https://people.cs.umass.edu/~yannis/variance-extended2011.pdf)：

- **协变（`Covariant`，记为 `+`）**：`A <: B` 推出 `F<A> <: F<B>`，亚型方向同向传递（如 `&'a T`、`Box<T>`、`Vec<T>`、`*const T`、`fn() -> T`）。
- **逆变（`Contravariant`，记为 `-`）**：`A <: B` 推出 `F<B> <: F<A>`，亚型方向翻转；全 Rust 语言中**唯一**的逆变源是函数参数位置 `fn(T)` [[1]](https://doc.rust-lang.org/nomicon/subtyping.html)。若需要一个能处理 `&'static str` 的回调，能处理任意更短生命周期 `&'a str` 的函数自然胜任；反之，只接受 `&'static str` 并将其存入线程局部静态 `Vec<&'static str>` 的函数若伪装成 `fn(&'a str)`，就会把局部栈字符串偷渡进全局容器引发 UAF。
- **不变（`Invariant`，记为 `o`）**：无论 `A` 与 `B` 存在何种亚型关系，`F<A>` 与 `F<B>` 都不存在亚型关系，两者严格相等（如 `&'a mut T` 的 `T`、`*mut T`、`UnsafeCell<T>`、`dyn Trait<T> + 'a` 的 `T`）。
- **双变（`Bivariant`，记为 `*`）**：内部格顶元素，代表参数尚未受到任何约束（仅作求解初始态；若结构体/枚举在求解后仍残留 `*`，RFC 738 直接报 `E0392` 未使用泛型参数错误） [[13]](https://rust-lang.github.io/rfcs/0738-variance.html)。

当类型构造器层层嵌套时（例如 `fn(*const Vec<T>, *mut Vec<U>)`），外部环境 variance `a` 与内部位置 variance `b` 通过 `Variance::xform(a, b)` 复合；同一泛型参数在多个字段中出现时，通过四元格最大下界 `glb(v1, v2)` 合并。由 `calc/02.py` 完整复算并验证的 4×4 代数表如下：

| 运算 `a.xform(b)` / `glb(a, b)` | `b = *`（双变） | `b = +`（协变） | `b = -`（逆变） | `b = o`（不变） |
|---|---|---|---|---|
| `a = *`（双变） | `xform: *` / `glb: *` | `xform: *` / `glb: +` | `xform: *` / `glb: -` | `xform: *` / `glb: o` |
| `a = +`（协变） | `xform: *` / `glb: +` | `xform: +` / `glb: +` | `xform: -` / `glb: o` | `xform: o` / `glb: o` |
| `a = -`（逆变） | `xform: *` / `glb: -` | `xform: -` / `glb: o` | `xform: +` / `glb: -` | `xform: o` / `glb: o` |
| `a = o`（不变） | `xform: o` / `glb: o` | `xform: o` / `glb: o` | `xform: o` / `glb: o` | `xform: o` / `glb: o` |

表中两个性质直接主导日常报错：其一，负负得正（`(-).xform(-) = +`），因此接收回调的回调 `fn(fn(&'a str))` 对 `'a` 翻回协变；其二，`o`（不变）在 `xform` 左侧和 `glb` 两侧均是吸收元，只要参数落进一次 `&mut` / `UnsafeCell`，或同时在 `+` 与 `-` 位置出现（如 `fn(T) -> T`），就会不可逆地坍缩为不变。

![Variance 四元格与 solve.rs 单调下降状态机](assets/02-lifetimes-variance/fig-04.svg)

### 2.2 `rustc_hir_analysis::variance` 三阶段全 crate 推理与红绿增量缓存

RFC 738 选择在编译器内部自动推导 variance，而不像 Scala/Kotlin 那样要求开发者在定义点手写 `+T`/`-T` 或像 Java 那样在调用点写 `? extends T` [[13]](https://rust-lang.github.io/rfcs/0738-variance.html)[[8]](https://rustc-dev-guide.rust-lang.org/variance.html)。Rust 1.91.1 的实现位于 `compiler/rustc_hir_analysis/src/variance/`，拆成三个紧凑阶段：

1. **Pass 1 分配待推导变量（`terms.rs`）**：遍历当前 crate 全部 `Struct`、`Enum`、`Union`、变体构造器、`Fn`/`AssocFn` 与惰性类型别名，为每个泛型参数分配连续的 `InferredIndex`。此处仅硬编码两个 lang item 的种子 variance：`PhantomData<T> -> [Covariant]` 与 `UnsafeCell<T> -> [Invariant]`；其余所有标准库容器（`Box`、`Vec`、`Cell`、`RefCell`、`Mutex`、`NonNull`）皆从这两个种子与内置引用/裸指针自动推导而出。
2. **Pass 2 收集约束表达式（`constraints.rs`）**：对每个数据类型的所有字段（刻意忽略结构体上的 `where` 约束，因为目标类型自身的良构性检查会独立拦截非法升型）递归下降 `add_constraints_from_ty`，遇到 `&'a T` 沿用当前 ambient variance、遇到 `&'a mut T` 或 `*mut T` 对目标类型切换 `self.invariant(variance)`、遇到 `fn(A) -> R` 对入参切换 `self.contravariant(variance)`、遇到 `dyn Trait<T> + 'a` 或关联类型投影 `ty::Alias(Projection, ..)` 将所有 trait 泛型参数强制切为不变（仅 `'a` 保持协变）。对跨 crate 类型直接查 `tcx.variances_of(def_id)` 取常量，对本 crate 类型保留符号项 `TransformTerm(ambient, InferredTerm(idx))`。
3. **Pass 3 单调不动点求解（`solve.rs`）**：所有待推导变量初始化为格顶 `Bivariant (*)`，随后在 `while changed` 循环里对每条约束求值 `new_value = glb(evaluate(term), old_value)` [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_analysis/src/variance/solve.rs)。由于四元格高度仅为 2（`* -> +/- -> o`），每个变量至多发生 2 次状态下降，对含 $`V`$ 个变量的 crate，总更新次数严格封顶为 $`2V`$。

```rust
// compiler/rustc_hir_analysis/src/variance/solve.rs (Rust 1.91.1 精简)
let mut solutions = vec![ty::Bivariant; terms_cx.inferred_terms.len()];
let mut changed = true;
while changed {
    changed = false;
    for constraint in &self.constraints {
        let variance = self.evaluate(constraint.variance);
        let old_value = self.solutions[constraint.inferred.0];
        let new_value = glb(variance, old_value);
        if old_value != new_value {
            self.solutions[constraint.inferred.0] = new_value;
            changed = true;
        }
    }
}
```

用 `calc/02.py` 复现这套不动点求解器：对包含互递归 `Node<'a, T>`、`MutSlot<'a, T>`、`Pipe<U>` 的 5 变量 8 约束基准组，求解器在 2 轮扫描、6 次状态更新（上限 10 次）内即锁定最优解（`Node` 双协变、`MutSlot::T` 与 `Pipe::U` 不变）。对逆序排列的三跳跨类型链 `Outer<T>(fn(Mid<T>), T)` → `Mid<T>(fn(Inner<T>))` → `Inner<T>(fn(T))`，求解器需 4 轮传播、4 次更新（上限 6 次）才能把 `Inner::T = -` 经 `Mid::T = (- x -) = +` 传回 `Outer::T = (- x +) glb + = o`：

| 求解器轮次（逆序 3 跳链） | `Inner::T` | `Mid::T` | `Outer::T` | 触发变化的格运算 |
|---|---|---|---|---|
| 初始态 | `*` | `*` | `*` | 全部从格顶 `Bivariant` 起步 |
| 第 1 轮 | `-` | `*` | `+` | `Outer` 字段 `T` 置 `+`；`Inner` 字段 `fn(T)` 置 `-` |
| 第 2 轮 | `-` | `+` | `+` | `Mid` 读到 `Inner = -`，算得 `(-).xform(-) = +` |
| 第 3 轮 | `-` | `+` | `o` | `Outer` 读到 `Mid = +`，算得 `glb((-).xform(+), +) = o` |
| 第 4 轮 | `-` | `+` | `o` | 零更新，达到不动点退出 |

收尾阶段 `create_map()` 还执行两条硬性后处理：把所有 `const` 泛型参数强制改为 `Invariant`，并把 `FnDef` 函数项上未出现的 `Bivariant` 参数改为 `Invariant`（避免函数项参数双变）。为防全 crate 推理破坏增量编译粒度，`variance/mod.rs` 把它拆成两个 query：`crate_variances` 算全包映射，`variances_of(def_id)` 只提取单个条目的切片；配合红绿增量算法（red-green algorithm），只要某个结构体的最终 variance 切片未变，下游所有依赖 `variances_of` 的函数均直接标绿复用缓存 [[8]](https://rustc-dev-guide.rust-lang.org/variance.html)。

![核心内置类型与复合构造器的 variance 矩阵](assets/02-lifetimes-variance/fig-05.svg)

### 2.3 算例剖析：`&'a mut &'a T` 锁死与元组/函数指针位置独立校验

生产代码里最频发的 variance 陷阱，莫过于把可变引用和它指向的内部引用标成同一个生命周期 `'a`：

```rust
fn rewrite_bad<'a, T>(slot: &'a mut &'a T, replacement: &'a T) {
    *slot = replacement;
}

fn rewrite_good<'b, 'a, T>(slot: &'b mut &'a T, replacement: &'a T) {
    *slot = replacement;
}

fn demo() {
    let long = String::from("long");
    let mut r: &str = &long;      // 设 r 的内部引用生命周期为 'long
    let backup = String::from("backup");
    // rewrite_bad(&mut r, &backup); // 若调用此版：外层 &mut 被迫与内层 'long 等长
    // println!("{r}");              // E0502: r 仍被可变借用锁定，直到 'long 结束
    rewrite_good(&mut r, &backup);   // 外层 'b 协变可缩，调用语句末尾即释放独占借用
    println!("{r}");                 // 编译通过
}
```

拆解编译器在 `rewrite_bad(&mut r, &backup)` 处建立的约束即可看清全貌：`&'x mut T` 对外层 `'x` 协变，但对内部 `T` 不变。传入 `&mut r` 时，`T` 实例化为 `&'long str`，因不变性无法把 `'long` 缩短去迁就外层借用；而函数签名强行把外层借用生命周期与内层都写成同一个 `'a`，等价于把外层独占借用的生命周期也硬拉长到了整个 `'long`（一直持续到 `r` 最后一次使用甚至作用域末尾）。于是紧随其后的 `println!("{r}")` 试图读取 `&r` 时，恰恰撞上尚未结束的独占借用，触发 `E0502`。换成 `rewrite_good<'b, 'a, T>` 后，外层 `'b` 与内层 `'a` 解耦——`'b` 仅覆盖函数调用这一行，NLL 在分号处立即回收独占借用；内层 `'a` 继续由 `long` 与 `backup` 的交集决定。

同类变体也常出现在自封装结构体上：若写成 `struct MutRef<'a, T>(&'a mut &'a T)`，参数 `'a` 同时落入 `&'a mut` 的不变目标内，整个结构体对 `'a` 变为不变；而在封装裸指针只读视图 `struct View<'a, T> { ptr: *const T, _m: PhantomData<&'a T> }` 时，外层不经过 `&mut`，`'a` 与 `T` 均保持协变，局部短借用与长借用可自由统一。

此外，Rust Reference 特别区分了「名义复合类型（`struct`/`enum`/`union`）」与「内置复合类型（元组、数组、函数指针）」的 variance 颗粒度 [[5]](https://doc.rust-lang.org/reference/subtyping.html)：名义类型按参数聚合取 `glb`，一旦某个生命周期在结构体里既用于协变字段又用于 `UnsafeCell` 字段，整个结构体对该生命周期一刀切不变；但对元组 `(&'long u32, UnsafeCell<&'long u32>)`，编译器对每个槽位分别检验 variance，因此允许单独把第一分量缩短为 `(&'short u32, UnsafeCell<&'long u32>)` 而保持第二分量不动。同样地，`fn(&'middle ()) -> &'middle ()` 也能独立把入参逆变扩展为 `'static`、出参协变缩短为 `'short`，直接转为 `fn(&'static ()) -> &'short ()`。

![&'a mut &'a T 不变性锁死与 &'b mut &'a T 解耦时序](assets/02-lifetimes-variance/fig-06.svg)

---

## 第 3 章 · `PhantomData`、`NonNull` 与 dropck：零字节操控编译器推理

一旦代码越过安全引用下沉到裸指针 `*const T`、`*mut T` 或非空指针 `NonNull<T>`，编译器便失去从字段自动推导所有权、并发属性与正确 variance 的依据。Rust 1.91.1 用零字节的 `PhantomData<T>` 将这三项静态契约重新交回类型系统。

### 3.1 `PhantomData<T>` 的真实实现与九种零字节模式矩阵

在 `library/core/src/marker.rs` 第 820–822 行，`PhantomData` 是标准库中最短的 lang item 之一：

```rust
// library/core/src/marker.rs (Rust 1.91.1)
#[lang = "phantom_data"]
#[stable(feature = "rust1", since = "1.0.0")]
pub struct PhantomData<T: PointeeSized>;
```

它不占任何内存（`size_of::<PhantomData<T>>() == 0`，`align_of::<PhantomData<T>>() == 1`），在 `terms.rs` 中硬编码为对 `T` 协变。正是因为 `PhantomData<X>` 自身是协变的，把它包裹任意类型 `X` 后，外层结构体对泛型参数的 variance 就完全等于 `X` 的 variance（`Covariant.xform(V) = V`），同时一并继承 `X` 的 `Send`/`Sync` auto trait 与 dropck 所有权语义 [[3]](https://doc.rust-lang.org/nomicon/phantom-data.html)。由 `calc/02.py` 逐项复算的标准 9 种模式如下：

| `PhantomData` 模式 | 对 `'a` variance | 对 `T` variance | `Send` / `Sync` 效果 | dropck / `#[may_dangle]` |
|---|---|---|---|---|
| `PhantomData<T>` | — | `+`（协变） | 继承 `T` 的 `Send` 与 `Sync` | 视为拥有 `T`（阻断 `#[may_dangle]` 悬垂） |
| `PhantomData<&'a T>` | `+`（协变） | `+`（协变） | `Send + Sync` 要求 `T: Sync` | 允许悬垂（仅借用，不析构 `T`） |
| `PhantomData<&'a mut T>` | `+`（协变） | `o`（不变） | 继承 `T` 的 `Send` 与 `Sync` | 允许悬垂 |
| `PhantomData<*const T>` | — | `+`（协变） | 强制 `!Send + !Sync` | 允许悬垂 |
| `PhantomData<*mut T>` | — | `o`（不变） | 强制 `!Send + !Sync` | 允许悬垂 |
| `PhantomData<fn(T)>` | — | `-`（逆变） | 无条件 `Send + Sync` | 允许悬垂 |
| `PhantomData<fn() -> T>` | — | `+`（协变） | 无条件 `Send + Sync` | 允许悬垂 |
| `PhantomData<fn(T) -> T>` | — | `o`（不变） | 无条件 `Send + Sync` | 允许悬垂 |
| `PhantomData<Cell<&'a ()>>` | `o`（不变） | — | `Send + !Sync` | 允许悬垂 |

表里最容易被低估的是后四行：当你只想把某个标记类型 `T` 锁死为不变，却既不想剥夺结构体的 `Send + Sync`、也不想错误告诉 dropck「我拥有并会析构 `T`」时，`PhantomData<fn(T) -> T>`（或针对生命周期的 `PhantomData<fn(&'a ()) -> &'a ()>`）是最干净的方案；而 `std::thread::scope`（详见 [RS-13](./13-send-sync-mutex-channel.md)）正是靠 `PhantomData<&'scope mut &'scope ()>` 把 `'scope` 与 `'env` 双双锁为不变，彻底阻断作用域生命周期被偷偷缩短。

![PhantomData 零字节模式：variance、Send/Sync 与 dropck 对照](assets/02-lifetimes-variance/fig-07.svg)

### 3.2 `NonNull<T>` 为何内嵌 `*const T`（协变）与空指针优化算术

`library/core/src/ptr/non_null.rs`（Rust 1.91.1）揭晓了一个高频反直觉设计：`NonNull<T>` 明明常被拿来承载可读写堆指针（`Vec`、`Box`、`LinkedList`、`RawTable`），它内部字段却刻意写成 `*const T` 而非 `*mut T` [[23]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ptr/non_null.rs)：

```rust
// library/core/src/ptr/non_null.rs (Rust 1.91.1)
#[repr(transparent)]
#[rustc_layout_scalar_valid_range_start(1)]
#[rustc_nonnull_optimization_guaranteed]
pub struct NonNull<T: PointeeSized> {
    pointer: *const T, // 借 *const T 继承对 T 的协变性
}
impl<T: PointeeSized> !Send for NonNull<T> {}
impl<T: PointeeSized> !Sync for NonNull<T> {}
```

原因在于所有权容器（如 `Vec<T>`）在唯一拥有底层缓冲区时，允许协变是完全内存安全的——移动 `Vec<&'static str>` 到 `Vec<&'short str>` 会销毁唯一记得原生命周期为 `'static` 的句柄，没人能再通过旧句柄读出被覆写的短引用；若 `NonNull<T>` 用了 `*mut T`，整个标准库容器都会失去协变性。另一方面，`#[rustc_layout_scalar_valid_range_start(1)]` 向编译器承诺指针绝不为 0，让 `Option<NonNull<T>>` 把全零位模式直接复用为 `None`（空指针 niche 优化）。

按 `calc/02.py` 在 64 位平台复算具体字节成本：
- `PhantomData<T>` 占 0 B，只读切片迭代器 `Iter<'a, T>`（`NonNull<T>` + `*const T` + `PhantomData<&'a T>`）总占 16 B；
- `Option<*const T>` 因原始指针无 niche，需要 1 B 判别位 + 7 B 填充 + 8 B 指针 = 16 B；`Option<NonNull<T>>` 仅占 8 B；
- 在包含 1,000,000 个可选句柄节点的指针密集结构（如链表、树索引或侵入式池）中，`Option<*const T>` 消耗 15.3 MiB，`Option<NonNull<T>>` 仅消耗 7.6 MiB，净省 7.6 MiB（50.0%）。

但协变是一把双刃剑：`non_null.rs` 第 27–40 行的官方注释专门给出了警告——只要你的类型通过共享引用或内部可变性经 `NonNull<T>` 改写 `T`，就需要在结构体里额外放一个 `PhantomData<Cell<T>>` 或 `PhantomData<&'a mut T>` 把 `T` 压回不变，否则调用方可把内部引用先协变缩短、再写入短生命周期借用导致悬垂。

### 3.3 dropck（析构检查）与 `#[may_dangle]` 的所有权边界

普通借用检查只关心 inclusive outlives（`'a: 'b` 允许 `'a` 与 `'b` 在同一作用域末尾同时结束）；但当泛型类型实现了自定义 `Drop` 时，析构函数内部可以执行任意代码，包括解引用字段里的 `&'a T`。如果在同一个结构体或同一作用域里，被引用的数据先于持有它的 `Drop` 类型被销毁，析构函数就会读到已释放内存。

RFC 1238（Non-parametric Drop Check）确立了保守但健全的规则：只要类型实现了 `impl<T> Drop for BoxLike<T>`，dropck 就假定析构函数可能访问 `T` 内部的任何引用，强制要求 `T` 严格活过（strictly outlive）`BoxLike<T>`。这也是为何在没有 `#[may_dangle]` 的普通用户代码里，给 `struct Vec<T>` 写了 `impl<T> Drop` 后再额外加 `_owns_T: PhantomData<T>` 对 dropck 本身毫无增量作用 [[3]](https://doc.rust-lang.org/nomicon/phantom-data.html)。

唯独标准库是个特例：`Vec<&'s str>` 在 `let s = String::new(); v.push(&s); drop(s);` 末尾析构时，`&'s str` 自身没有析构胶水（drop glue），`Vec::drop` 只释放堆缓冲区而不碰元素内容，理应允许编译。于是标准库借助 RFC 1327 的 Nightly 特性 `dropck_eyepatch` 写出 `unsafe impl<#[may_dangle] T> Drop for Vec<T>`，向编译器担保 `drop` 不会直接读已过期的 `T`；但一旦 `T` 自身带有 `Drop` 实现（例如 `PrintOnDrop<'s>(&'s str)`），`Vec::drop` 仍需调用 `ptr::drop_in_place` 逐个析构元素，此时 `#[may_dangle]` 不能生效——标准库恰恰靠结构体里的 `_owns_T: PhantomData<T>` 通知 dropck「我逻辑上拥有 `T`，若 `T` 有 drop glue 仍要求其引用的生命周期严格存活」。

---

## 第 4 章 · 函数指针、闭包生命周期推导、HRTB 与 Rust 2024 `use<..>` 演进

理解了单个类型上的 variance 后，高阶场景里最让人困惑的三类报错会接踵而至：函数项强转失败、闭包生命周期不够通用、以及返回 `impl Trait` 意外锁死调用方借用。三者的根因分别藏在早晚绑定、`closure.rs` 预期签名分叉与不透明类型捕获规则里。

### 4.1 Early-bound vs Late-bound：两条看不见的实例化时机

每个 Rust 函数定义都对应一个零大小的函数项类型（Function Item Type，ZST）。依据 `rustc-dev-guide` 的早晚绑定机制，函数上的泛型参数并非全部挂在这个 ZST 上 [[9]](https://rustc-dev-guide.rust-lang.org/early-late-parameters.html)：

- **Early-bound（早绑定）**：挂在函数项 ZST 上，在「提及函数名」这一步（例如 `let f = foo::<'_>;`）就完成实例化，整个函数项此后只能接受这一个固定生命周期。所有类型参数 `T`、常量参数 `const N`，以及任何出现在 `where` 子句（哪怕是看似废话的 `'a: 'a` 或 `T: 'a`）或仅出现在返回类型中的生命周期参数，都强制为早绑定。
- **Late-bound（晚绑定）**：不挂在函数项 ZST 上，而是挂在其内置 `Fn` impl 上，推迟到「每一次实际调用」时分别实例化（表现为 `ReBound`）。只有满足三条条件——本身是生命周期参数、未出现在任何显式 `where` 约束中、且被入参类型约束——的 `'a` 才是晚绑定（隐式边界如 `&'a T` 暗含的 `T: 'a` 不破坏晚绑定）。

这一区分直接决定函数能否满足高阶特征边界或强转为高阶函数指针：

```rust
fn early_fn<'a: 'a>(s: &'a str) -> &'a str { s } // 因 'a: 'a 变为 early-bound
fn late_fn<'a>(s: &'a str) -> &'a str { s }      // 保持 late-bound

fn check_hrtb() {
    let ok: for<'a> fn(&'a str) -> &'a str = late_fn;   // 通过：每次调用独立选 'a
    // let err: for<'a> fn(&'a str) -> &'a str = early_fn; // 报错：early_fn 仅匹配单一具体生命周期
    let _ = ok("hi");
}
```

这也解释了为何不能对晚绑定参数使用 turbofish（`late_fn::<'static>` 会触发报错或 `#42868` 未来兼容性警告）：turbofish 语法绑定的是第一步（命名函数）的参数，而晚绑定参数在第一步尚未出生。需附带留意的是，Rust 编译器在早绑定生命周期的存活检查（liveness）上仍挂着一条未结 soundness 问题 `#84366`：`fn early_bound<'a: 'a>(_: &'a String)` 的函数项 `early_bound::<'b>` 在检查 `T: 'static` 时暂未计入早绑定生命周期 `'b`，属于待清理的历史缺陷 [[9]](https://rustc-dev-guide.rust-lang.org/early-late-parameters.html)。

### 4.2 闭包签名推导的 `expected_sig` 分叉：`let f = |x| x` 与 `Box<dyn Fn>` 算例 diff

写高阶回调时常见一种令人摸不着头脑的现象——同样一个恒等闭包 `|x| x`，拆出来绑定到局部变量就报错，放进 `Box<dyn Fn>` 或直接传给高阶函数就编译通过：

```rust
fn closure_diff_demo() {
    // 写法 A：无预期签名 -> expected_sig = None
    // rustc 为 x 分配单一存在生命周期变量 '?0，而非 for<'a>
    let bare = |x: &str| x;
    let s1 = String::from("a");
    let _r1 = bare(&s1);
    {
        let s2 = String::from("b");
        // 若取消下行注释，且在外部继续使用 _r1 所在生命周期约束，
        // 或尝试把 bare 传给需要 for<'a> Fn(&'a str) -> &'a str 的接口即报错：
        // error: implementation of `FnOnce` is not general enough
        let _ = &s2;
    }

    // 写法 B：放入 Box<dyn Fn(&str) -> &str> -> expected_sig = Some(for<'a> fn(&'a str) -> &'a str)
    let boxed: Box<dyn Fn(&str) -> &str> = Box::new(|x| x);
    let a = String::from("first");
    assert_eq!(boxed(&a), "first");
    {
        let b = String::from("second");
        assert_eq!(boxed(&b), "second"); // 每次调用独立实例化生命周期，顺利通过
    }
}
```

真相写在 Rust 1.91.1 的 `compiler/rustc_hir_typeck/src/closure.rs` 第 645–760 行 [[22]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_typeck/src/closure.rs)：类型检查器处理闭包表达式时，首先根据上下文目标类型提取 `expected_sig: Option<ExpectedSig<'tcx>>`，随后走向两条完全不同的路径：

1. **`expected_sig = None`（`sig_of_closure_no_expectation`）**：直接从用户手写注解生成签名 `S`。除非写成 Nightly 语法 `for<'a> |x: &'a str| -> &'a str`，普通闭包表达式不引入 `for<'a>` 绑定器，参数里的 `&str` 只会被赋予一个固定的存在推理变量 `'?0`。该闭包因此只实现某一个具体生命周期上的 `Fn(&'?0 str)`，无法满足 `for<'a> Fn(&'a str)`。
2. **`expected_sig = Some(E)`（`sig_of_closure_with_expectation`）**：当上下文明确期望 `Box<dyn Fn(&str) -> &str>`（按省略规则展开为 `Box<dyn for<'a> Fn(&'a str) -> &'a str + 'static>`）或泛型参数 `F: Fn(&str) -> &str` 时，编译器直接以 `E` 主导闭包的高阶签名：先把 `E` 里的晚绑定生命周期 Skolem 化为占位符 `'!0` 得到 `E'`，再把闭包自身推导出的签名 `S` 实例化为存在变量 `S'`，要求 `E' = S'` 统一（`'?0 = '!0`）。只要不发生占位符泄漏，这个闭包便获得了完整的高阶多态能力。

因此在 stable Rust 中，若需要把一个局部闭包变量声明为高阶多态，只需包一层零开销的签名漏斗函数 `fn constrain<F: Fn(&str) -> &str>(f: F) -> F { f }`，人为喂给 `closure.rs` 一个 `Some(expected_sig)` 即可。

### 4.3 HRTB（`for<'a>`）推理：`UniverseIndex` 宇宙树与 `leak_check` 算法

高阶特征边界（Higher-Rank Trait Bounds，简称 HRTB）由 RFC 387 引入，用于在泛型约束里表达「对任意生命周期 `'a` 都成立」，典型形式为 `where F: for<'a> Fn(&'a T) -> &'a U` [[12]](https://rust-lang.github.io/rfcs/0387-higher-ranked-trait-bounds.html)[[2]](https://doc.rust-lang.org/nomicon/hrtb.html)。它产生逻辑上无穷多个 trait 约束，编译器无法枚举所有具体生命周期，而是采用全称量词消去（Skolemization）加泄漏检测（`leak_check`）。

在 Rust 1.91.1 的 `compiler/rustc_infer/src/infer/region_constraints/leak_check.rs` 中，检查义务 `T: for<'a> Foo<&'a isize>` 分为三步：
1. 调用 `enter_forall` 开启一个比当前外层宇宙 `U0` 更新的子宇宙 `U1`（`UniverseIndex`），把 `'a` 替换为属于 `U1` 的陌生占位符 `RePlaceholder('!1)`；
2. 用常规存在变量 `'?0` 实例化候选 `impl`（如 `impl<'x> Foo<&'x isize> for AnyInt`），并与目标做类型统一生成 outlives 约束图；
3. 运行 `leak_check(outer_universe = U0, max_universe = U1)`：在约束图的 SCC 上检查是否存在两类非法模式——不同占位符互相关联（`P1: P2`），或高阶占位符被迫活过一个看不见它的旧宇宙 region（`P1: R` 且 $`U_R < U_{P1}`$）。

用 `calc/02.py` 模拟 `leak_check.rs` 对 4 组典型约束的裁决：

| 校验场景 | 生成的 outlives 约束 | `leak_check` 裁决 | 根因说明 |
|---|---|---|---|
| `AnyInt: for<'a> Foo<&'a isize>` | `'!1 == '?0`（`'?0` 在 `U1`） | `OK` | 污染集仅含自身与同宇宙存在变量，可回折为 `for<'a>` |
| `StaticInt: for<'a> Foo<&'a isize>` | `'!1 == 'static`（`'static` 在 `U0`） | `LEAK_ERROR` | 出现 `'!1: 'static`，`U0` 不可见 `U1`，特化实现无法对任意 `'a` 成立 |
| 协变返回 `'static` 满足 `for<'a> -> &'a str` | 仅 `'static: '!1` | `OK` | 单向 `R: P1` 合法，因为 `'static` 确可覆盖一切未知 `'a` |
| 两独立量词混淆 `for<'a, 'b>` 当 `for<'c>` 反向强转 | `'!1: '!2` | `LEAK_ERROR` | 两独立占位符被强行建立顺序，违背「任意选取」语义 |

`leak_check.rs` 顶部注释同时说明了一个演进细节：如今 region solver 本身已经原生支持 `UniverseIndex`，保留 `leak_check` 主要是为了在 trait 选择与 coherence 检查阶段尽早判定高阶义务失败，保持历史兼容性。

![闭包签名推导分叉与 HRTB 宇宙隔离检查时序](assets/02-lifetimes-variance/fig-08.svg)

### 4.4 从 `Captures` 技巧到 Rust 1.82–1.87 精确捕获 `use<..>` 与 Edition 2024

当函数返回不透明类型（return-position `impl Trait`，简称 RPIT）时，哪些输入生命周期被「捕获（captured）」进隐藏类型，直接决定调用方在持有返回值期间哪些借用会被锁定，以及不透明类型自身对这些参数的 variance。

查看 Rust 1.91.1 的 `compiler/rustc_hir_analysis/src/variance/mod.rs` 第 101–150 行的 `variance_of_opaque`：不透明类型对所有捕获到的早绑定生命周期 `ReEarlyParam` 一律置为 `Invariant`（不变）！这意味着只要 RPIT 捕获了某个 `'a`，调用方不仅借用被拉长至返回值存活期，还丧失对该生命周期的协变缩短能力。

然而在 Rust 2021 及更早 Edition 中，RPIT 的捕获规则存在明显割裂 [[16]](https://rust-lang.github.io/rfcs/3498-lifetime-capture-rules-2024.html)：
- 类型参数 `T`（及其内部的全部生命周期）会被自动捕获，但函数签名上直接声明的生命周期参数 `'a` 只有在 `impl Trait + 'a` 里被显式点名才被捕获；
- 写出 `fn iter<'a, T>(s: &'a [T]) -> impl Iterator<Item = &T>` 时，为了避免把 `&'a [T]` 强绑成 `impl Iterator + 'a` 带来不必要的 outlives 含义，开发者长期被迫定义一个空辅助特征 `trait Captures<U> {}` 并拼出 `+ Captures<&'a ()>` 绕路。

2024 至 2025 年间，Rust 经三连版本彻底理顺了这套机制：
1. **Rust 1.82（2024 年 10 月，RFC 3617）**：在自由函数与固有 `impl` 方法的 RPIT 中稳定精确捕获语法 `+ use<'a, T>`，允许显式列举隐藏类型到底捕获哪些泛型参数，`Captures` 技巧正式退场 [[17]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)；
2. **Rust 1.85（2025 年 2 月，Edition 2024 / RFC 3498）**：在 Rust 2024 Edition 中将未写 `use<..>` 的 RPIT 默认改为「自动捕获作用域内全部类型与生命周期参数」，与 `async fn` 及 RPITIT 对齐 [[18]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)；若某入参借用仅在函数内部用于查表、返回值并不持有它，Edition 2024 的默认全捕获会产生「过捕获（overcapturing）」，此时用 `+ use<>` 或 `+ use<'a>` 精准剔除无关生命周期即可立即释放借用；
3. **Rust 1.87（2025 年 5 月）**：把 `+ use<..>` 精确捕获补齐至 `trait` 定义内部的 `impl Trait` 返回类型，完成全语言覆盖 [[19]](https://blog.rust-lang.org/2025/05/15/Rust-1.87.0/)。

```rust
// Rust 1.85+ (Edition 2024)：config 仅用于初始化，返回值只借用 data
fn build_stream<'a, 'cfg>(
    data: &'a [u8],
    config: &'cfg Config,
) -> impl Iterator<Item = u8> + use<'a> {
    let limit = config.max_bytes; // 'cfg 借用在函数返回即结束，不被返回值锁死
    data.iter().copied().take(limit)
}
```

---

## 第 5 章 · 典型故障与公开事故：从 `rustc#25860` 安全 `transmute` 到生态 variance 漏洞

与并发死锁不同，生命周期与 variance 推理上的失误一旦穿透编译器或落在 `unsafe` 边界，直接后果往往是零 `unsafe` 业务代码即可触发的 UAF、悬垂读或双 `&mut` 别名破坏。以下三组公开事故均已被 Rust 官方仓库或 RustSec 数据库定案。

### 5.1 【公开事故】`rust-lang/rust#25860` 与 `cve-rs`（`RUSTSEC-2025-0028`）：隐式边界叠加函数指针亚型撕开的九年安全漏洞（2015–2024）

- **时间与症状**：2015 年 5 月 28 日——距离 Rust 1.0 正式发布（2015 年 5 月 15 日）仅 13 天——社区提交了著名 soundness 缺陷 `rust-lang/rust#25860`（*Implied bounds on nested references + variance = soundness hole*） [[24]](https://github.com/rust-lang/rust/issues/25860)。2024 年 2 月，概念验证仓库 `Speykious/cve-rs` 将该缺陷封装为纯安全 Rust 演示库，在整仓零 `unsafe` 关键字的前提下稳定复现任意生命周期延长（`&'a T -> &'static T`）、安全 `transmute`、空指针解引用段错误与缓冲区溢出，RustSec 于 2025 年 5 月 5 日发布通报 `RUSTSEC-2025-0028` [[26]](https://rustsec.org/advisories/RUSTSEC-2025-0028.html)。
- **根因**：缺陷源自「嵌套引用隐式边界」与「函数指针逆变/亚型」两套机制的交互破缺。定义辅助函数 `fn helper<'a, 'b, T>(_: &'a &'b (), v: &'b T) -> &'a T { v }` 时，编译器因为入参出现良构类型 `&'a &'b ()`，在函数体内自动假定隐式边界 `'b: 'a`（无须显式 `where 'b: 'a`），因而允许直接把 `v: &'b T` 协变返回为 `&'a T`。但当调用方把 `helper` 强转为函数指针 `fn(&'a &'b (), &'b T) -> &'a T` 并借助函数指针的亚型关系把 `'a` 替换成 `'static` 时，函数指针类型系统无法携带源函数的隐式 `where` 边界，导致编译器既未在强转点重验 `'b: 'static`，又放行了用 `&'static &'static ()` 伪造首参的调用，瞬间将任意局部引用洗白为 `'static`。
- **处置**：2024 年 9 月 6 日——距离缺陷建单已过去 3,389 天（9.3 年，`calc/02.py` 复算）——PR `#129021` 合入主干并随 Rust 1.83 发布，在函数指针强转时强制核验源函数签名的良构性，封堵了原始非高阶复现路径 [[25]](https://github.com/rust-lang/rust/pull/129021)。然而，当复现改为高阶函数指针（如 `for<'c> fn(&'c &'b (), ...)`）时，强转处尚未实例化具体生命周期，漏洞仍未彻底闭环；Rust Types Team 明确指出根治依赖新一代 trait solver（`#107374`）在 binder 内原生表达带条件的隐式边界。
- **遗留与教训**：编译器前端并非绝对不可击穿，CI 中接入 `cargo audit` 拦截类似 `cve-rs` 的已知漏洞利用包，并在高安全边界的泛型签名里显式写出关键 outlives 约束而非过度依赖隐式嵌套推导，仍是务实防线。

### 5.2 【公开事故】生态 variance 误设三连击：`cell-project`（`RUSTSEC-2020-0164`）、`qcell`（`RUSTSEC-2022-0007`）与 `self_cell`（`RUSTSEC-2023-0070`）

这三起分别横跨 2020 至 2023 年的公开 RustSec 漏洞，精准对应了 variance 体系里最容易失手的三个环节：

- **时间与症状**：
  1. `cell-project < 0.1.4`（2020 年 8 月 27 日报告，`RUSTSEC-2020-0164` / `GHSA-p75v-367r-2v23`）：允许安全 Rust 代码经 `&Cell<Struct>` 投影字段触发内存破坏 [[27]](https://rustsec.org/advisories/RUSTSEC-2020-0164.html)；
  2. `qcell < 0.4.3`（2022 年 1 月 24 日报告与披露，`RUSTSEC-2022-0007` / `GHSA-9c9f-7x9p-4wqp`）：精心构造的协变标记类型可绕过 `TCellOwner`/`TLCellOwner` 的单所有权校验，在同一时刻对同一块 `TCell` 内存拿到两个可变引用 `&mut T` 或同时拿到 `&mut T` 与 `&T` [[28]](https://rustsec.org/advisories/RUSTSEC-2022-0007.html)；
  3. `self_cell < 1.0.2`（2023 年 11 月 10 日报告，11 月 11 日披露，`RUSTSEC-2023-0070` / `GHSA-48m6-wm5p-rr6h`）：用户在自引用结构宏里可以把实际为不变的依赖类型误标为 `covariant`，触发安全代码 UB [[29]](https://rustsec.org/advisories/RUSTSEC-2023-0070.html)。
- **根因**：
  1. `cell-project` 宏内部把字段投影写成 `field as *const _` 而非 `field as *mut _`——`&Cell<T>` 对 `T` 不变，`*const T` 却对 `T` 协变，一次裸指针转换无声放松了 variance，允许外部把含 `&'static str` 的 `Cell` 缩成 `&'short str` 后写入局部引用；
  2. `qcell` 依赖用户传入的标记类型 `Q` 作为编译期单例身份令牌，但未在 `TCellOwner<Q>` 内部强制 `Q` 不变，攻击者利用含生命周期的协变标记 `Marker<'a>`，先用 `'static` 造出令牌、借协变缩成 `'short`，再在同域内匹配另一枚令牌绕开单例防线；
  3. `self_cell` 宏依靠编译期协变探测函数区分 `covariant` 与 `not_covariant`，但其探测逻辑漏判了含 trait object 生命周期的不变类型（典型如 `type Dependent<'a> = RefCell<Box<dyn fmt::Display + 'a>>`），误将其当成协变放行。
- **处置**：`cell-project 0.1.4` 将宏投影指针改为 `*mut _` 恢复不变性；`qcell 0.4.3` 在库内部显式嵌入不变标记锁死 `Q`；`self_cell 1.0.2`（及 `0.10.3` 反向移植）重写协变检查宏堵住 trait object 生命周期盲区。
- **遗留与教训**：任何涉及内部可变性投影、品牌令牌（branded token）或自引用借用的抽象，都无法靠肉眼或局部特例测试确认 variance；对内部写指针一律坚持 `*mut` 或叠加 `PhantomData<Cell<T>>`，对令牌类型一律强制不变（`PhantomData<fn(Q) -> Q>` 或 `PhantomData<Cell<&'id ()>>`）。

### 5.3 【公开事故】`bumpalo` 漏绑分配器生命周期（`RUSTSEC-2022-0078`）与 `rusqlite` 闭包边界过松（`RUSTSEC-2021-0128`）

- **时间与症状**：2022 年 1 月 14 日报告（2023 年 1 月 14 日正式通报）的 `RUSTSEC-2022-0078`（`GHSA-f85w-wvc7-crwc`）显示，竞技场分配器 `bumpalo`（`>= 1.1.0, < 3.11.1`）中 `bumpalo::collections::vec::Vec::into_iter()` 返回的迭代器在原 `Bump` 分配器被 `drop` 后依然能被安全代码继续迭代，直接引发 UAF 与堆内存泄漏/破坏 [[30]](https://rustsec.org/advisories/RUSTSEC-2022-0078.html)。另一起早先披露的 `RUSTSEC-2021-0128`（2021 年 12 月 7 日报告，涵盖 `CVE-2021-45713` 至 `CVE-2021-45719` 共 7 个 CVE）影响 `rusqlite` `0.25.0–0.25.3` 与 `0.26.0–0.26.1`：向 `Connection::create_scalar_function`、`commit_hook`、`update_hook`、`create_collation` 等 7 组回调注册接口传入捕获局部栈引用的闭包后，SQLite 在栈帧销毁后仍可触发回调引发 UAF [[31]](https://rustsec.org/advisories/RUSTSEC-2021-0128.html)。
- **根因**：两起漏洞本质都是生命周期边界与底层资源存活期脱节。`bumpalo` 的 `Vec<'bump, T>` 虽携带着分配器生命周期 `'bump`，但其消耗型转换 `into_iter(self)` 返回的 `IntoIter<T>` 忘记保留 `'bump` 泛型参数（也未在内部用 `PhantomData<&'bump ()>` 锚定），等价于在函数边界凭空切断了输出与分配器的 outlives 链，制造出隐式无界生命周期；`rusqlite` 则因 SQLite C 连接句柄可活过单次函数调用，却未对注册闭包施加 `'static`（或与 `Connection` 绑定的严格 outlives）约束，令短命栈借用逃逸进 C 侧回调表。
- **处置**：`bumpalo 3.11.1` 为 `IntoIter<'bump, T>` 补齐 `'bump` 生命周期参数并收紧 `Vec::into_iter` 签名；`rusqlite 0.25.4` 与 `0.26.2` 收紧上述 7 组回调注册方法的闭包生命周期边界至 `'static`（或受控作用域绑定）。
- **遗留与教训**：只要结构体或 FFI 句柄的底层内存依赖外部 arena 或 C 上下文存活，所有派生视图、迭代器与异步回调的签名都需用显式生命周期参数（或 `PhantomData<&'a ()>`）锁死依赖链；缺少输入来源约束的输出类型等同于无界生命周期。

### 5.4 【示意】只读切片迭代器错选 `*mut T` 与漏做 niche 优化的退化推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/02.py` 复算得出）。

某零拷贝协议解析器团队自行封装了只读切片游标 `FrameCursor<'a, T>`，最初为图省事用 `Option<*mut T>` 存储当前指针与尾指针，并加了 `PhantomData<&'a ()>`。上线重构阶段陆续撞出两类问题：
1. **API 协变退化**：因为字段使用了 `*mut T`，`solve.rs` 将 `FrameCursor<'a, T>` 对 `T` 推导为不变。当解析器需要把 `FrameCursor<'a, &'static str>` 传给通用校验函数 `fn validate<'a, 'b>(c: FrameCursor<'a, &'b str>, local: &'b str)` 时，编译器直接报 `E0597` 拒绝把 `'static` 缩为 `'b`，逼得业务层额外拷贝整个 `Vec<String>`。
2. **内存占用翻倍**：在 1,000,000 条并发连接状态机里各缓存 1 个可选游标句柄 `Option<*mut T>` 时，因裸指针无空指针 niche，每个句柄占 16 B，仅该字段便吃掉 15.3 MiB；换成 `Option<NonNull<T>>`（内嵌 `*const T`，8 B）并配合 0 B `PhantomData<&'a T>` 后，总占用压至 7.6 MiB（净省 7.6 MiB，-50.0%），且 `FrameCursor<'a, T>` 恢复对 `'a` 与 `T` 双协变，零拷贝路径一次性编译通过。

![生命周期与 variance 报错排障四步决策树](assets/02-lifetimes-variance/fig-09.svg)

---

## 第 6 章 · Runbook：生命周期、variance 与高阶边界排障及静态门禁

- [ ] **拦截依赖树中已知的 variance 与生命周期内存漏洞**：构建或发版前检查依赖树，若检出 `self_cell < 1.0.2`（或 `0.10.x < 0.10.3`）、`qcell < 0.4.3`、`cell-project < 0.1.4`、`bumpalo < 3.11.1`、`rusqlite` 处于 `0.25.0–0.25.3` / `0.26.0–0.26.1`、`cve-rs` 或任何 RustSec 生命周期/variance 漏洞（阈值 = 0），阻断发布并升级。命令：`cargo audit --deny warnings && cargo tree -i bumpalo -i rusqlite -i qcell -i self_cell`。事故：`RUSTSEC-2020-0164` [[27]](https://rustsec.org/advisories/RUSTSEC-2020-0164.html)、`RUSTSEC-2022-0007` [[28]](https://rustsec.org/advisories/RUSTSEC-2022-0007.html)、`RUSTSEC-2023-0070` [[29]](https://rustsec.org/advisories/RUSTSEC-2023-0070.html)、`RUSTSEC-2022-0078` [[30]](https://rustsec.org/advisories/RUSTSEC-2022-0078.html)、`RUSTSEC-2021-0128` [[31]](https://rustsec.org/advisories/RUSTSEC-2021-0128.html)。
- [ ] **核查工具链是否已覆盖 `#25860` 非高阶修复与 `use<..>` 精确捕获**：生产编译工具链低于 Rust 1.83（缺 PR `#129021` 函数指针强转 WF 校验）或迁移 Edition 2024 却低于 Rust 1.87（缺 trait 内 `+ use<..>`）时，在升级计划中标红推进。命令：`rustc --version`。事故：`rust-lang/rust#25860` [[24]](https://github.com/rust-lang/rust/issues/25860)、PR `#129021` [[25]](https://github.com/rust-lang/rust/pull/129021)。
- [ ] **扫描全仓 `&'a mut &'a` 复用同一生命周期的反模式**：排查触发 `E0502` 或长期借用锁定的函数与结构体签名，出现外层 `&'a mut` 与内层 `&'a` 复用同一生命周期（阈值 = 0 除非明确意图永久锁定）即拆分为 `&'b mut &'a T`。命令：`rg -n "&'([a-z0-9_]+)\s+mut\s+&\'\1\b" src/`。机制：第 2.3 节 [[1]](https://doc.rust-lang.org/nomicon/subtyping.html)。
- [ ] **审计自定义 `unsafe` 容器里的 `NonNull<T>` 与 `*const T` 可变写路径**：凡含 `NonNull<T>` 或 `*const T` 字段且在 `&self` 或公开方法内调用 `.as_ptr()` / `.as_mut()` 写入 `T` 的结构体，核对是否已叠加 `PhantomData<Cell<T>>` 或 `PhantomData<&'a mut T>`（缺失不变标记阈值 = 0）。命令：`rg -n "NonNull<|\*const\s+" src/` 并逐结构体核查字段列表。事故：`cell-project` [[27]](https://rustsec.org/advisories/RUSTSEC-2020-0164.html)、`non_null.rs` [[23]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ptr/non_null.rs)。
- [ ] **杜绝无界生命周期穿透安全函数边界**：审计所有返回引用 `&'a` 或裸封装视图的函数，若输出生命周期 `'a` 未出现在任何输入引用或 `&self` 中（无界返回阈值 = 0），补齐来源生命周期绑定或返回所有权类型。命令：`rg -n "fn\s+\w+<'\w+[^>]*>\([^&]*\)\s*->\s*&'" src/`。机制：第 1.3 节 [[4]](https://doc.rust-lang.org/nomicon/unbounded-lifetimes.html)、`bumpalo` [[30]](https://rustsec.org/advisories/RUSTSEC-2022-0078.html)。
- [ ] **排查 `where` 子句把晚绑定生命周期误降级为早绑定**：当函数项无法传入 `for<'a> Fn(&'a T)` 或强转为高阶 `fn` 指针时，检查签名是否存在冗余 `where 'a: 'a`、`T: 'a`（已由 `&'a T` 隐式蕴含），开启 `clippy` 与 `late_bound_lifetime_arguments` 门禁（告警阈值 = 0）。命令：`cargo clippy --all-targets -- -D late_bound_lifetime_arguments -D clippy::needless_lifetimes`。机制：第 4.1 节 [[9]](https://rustc-dev-guide.rust-lang.org/early-late-parameters.html)。
- [ ] **修复闭包高阶 `FnOnce is not general enough` 报错**：当局部闭包绑定 `let f = |x: &T| ...` 无法跨多生命周期调用或传入高阶边界时，通过辅助漏斗函数 `fn hrtb<F: Fn(&T) -> &U>(f: F) -> F` 或目标类型标注注入 `expected_sig`；切勿盲目加 `'static` 约束。命令：`cargo check --all-targets` 定位报错点并对照 `closure.rs` 分叉规则 [[22]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_typeck/src/closure.rs)。
- [ ] **迁移 Edition 2024 时排查 RPIT 过捕获并补齐 `+ use<..>`**：升级至 `edition = "2024"` 后若既有调用方出现新 `E0502`/`E0597` 借用冲突，先执行自动迁移 lint，再对仅用于内部计算的输入生命周期在返回 `impl Trait` 处加 `+ use<'a>` 剔除多余捕获（迁移后过捕获回归阈值 = 0）。命令：`cargo fix --edition && rg -n "->\s*impl\s+" src/`。机制：第 4.4 节 [[16]](https://rust-lang.github.io/rfcs/3498-lifetime-capture-rules-2024.html)[[18]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)。
- [ ] **为品牌令牌与自引用标记类型编写编译期负测试（compile-fail）**：凡依赖协变/不变性维系内存安全的公共抽象（如自定义 `Cell` 投影、arena 迭代器、品牌令牌），在 `tests/` 中补充 `trybuild` 或 doctest `compile_fail` 用例验证协变缩短与提前 drop 均被拒绝（关键抽象负测试覆盖率 = 100%）。命令：`cargo test --doc && cargo test`。事故：`qcell` [[28]](https://rustsec.org/advisories/RUSTSEC-2022-0007.html)、`self_cell` [[29]](https://rustsec.org/advisories/RUSTSEC-2023-0070.html)。
- [ ] **用 Nightly `#[rustc_variance]` 与 Miri 核验核心底层结构的实际 variance 与借用堆叠**：对自研底层指针/容器结构，定期在 Nightly 下导出编译器真实推导出的 variance 列表，并用 Miri 跑完整单测验证零 Stacked Borrows / Tree Borrows UB（错误阈值 = 0）。命令：`cargo +nightly miri test`。机制：第 2.2 / 3.1 节 [[8]](https://rustc-dev-guide.rust-lang.org/variance.html)。
- [ ] **核查 FFI 回调注册接口的闭包生命周期边界**：所有把 Rust 闭包跨 `extern "C"` 注册给 C 引擎（数据库、事件循环、GUI）延迟调用的函数，审查泛型边界是否具备 `F: 'static` 或与连接对象显式绑定的作用域生命周期（漏写边界阈值 = 0）。命令：`rg -n "extern\s+\"C\"" -A 15 src/` 并交叉审查回调封装签名。事故：`rusqlite` [[31]](https://rustsec.org/advisories/RUSTSEC-2021-0128.html)。
- [ ] **核验高密度可选句柄结构的空指针 niche 优化与复算脚本基线**：对超 100,000 实例的节点/游标结构，开启 `-Zprint-type-sizes` 核查 `Option<NonNull<T>>` 是否稳定保持 8 B（而非退化为 16 B 的 `Option<*const T>`），并在本地复算四元格与内存模型。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly check` 与 `python3 calc/02.py`。机制：第 3.2 / 5.4 节 [[23]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ptr/non_null.rs)。

---

## 延伸阅读

本书相邻篇目：

- [RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md)：从词法生命周期到非词法生命周期（NLL）与两阶段借用的借用图演进。
- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：drop elaboration、drop flag 与析构期展开顺序。
- [RS-04｜所有权与借用｜Edition：2015 / 2018 / 2021 / 2024 的兼容与跃迁](./04-edition-2015-2018-2021-2024.md)：Rust 2024 Edition 临时量作用域与 RPIT 生命周期捕获规则全景。
- [RS-09｜语言机制｜闭包、迭代器与零开销抽象](./09-closure-iterator-zero-cost.md)：闭包字段级拆分捕获与 `Fn`/`FnMut`/`FnOnce` 脱糖实现。
- [RS-15｜并发与同步｜Cell、RefCell、UnsafeCell 与内部可变性](./15-cell-unsafe-cell-interior-mut.md) 与 [RS-19｜内存与不安全｜裸指针、内存布局、MaybeUninit 与 Union](./19-unsafe-pointer-layout.md)：`UnsafeCell` 不变性根源、裸指针 provenance 与 niche 布局优化。
- [RS-20｜编译器与规格｜MIR、borrow checker 与 Polonius](./20-mir-borrow-checker.md)：MIR 区域求解与下一代流敏感借用检查器 Polonius。

兄弟书相关篇目：

- [Go 源码长卷 · GS-03 逃逸分析与栈堆决策](https://zyaochen.github.io/go-source-scroll/03-escape-analysis/)：对照 Go 借逃逸分析把悬垂指针托底到 GC 堆，而 Rust 借 region 与 variance 留在零运行期成本的编译期。
- [SRE-Runtime · 23 C++ / Rust 原生服务 SRE](https://zyaochen.github.io/sre-runtime/23-cpp-rust-native-service-sre/)：从线上内存安全与零 GC 延迟视角回看编译期借用契约的运维收益。

---

## 参考文献

[1] The Rust Project Developers. The Rustonomicon: Subtyping and Variance (2025) [https://doc.rust-lang.org/nomicon/subtyping.html](https://doc.rust-lang.org/nomicon/subtyping.html)

[2] The Rust Project Developers. The Rustonomicon: Higher-Rank Trait Bounds (2025) [https://doc.rust-lang.org/nomicon/hrtb.html](https://doc.rust-lang.org/nomicon/hrtb.html)

[3] The Rust Project Developers. The Rustonomicon: PhantomData (2025) [https://doc.rust-lang.org/nomicon/phantom-data.html](https://doc.rust-lang.org/nomicon/phantom-data.html)

[4] The Rust Project Developers. The Rustonomicon: Unbounded Lifetimes (2025) [https://doc.rust-lang.org/nomicon/unbounded-lifetimes.html](https://doc.rust-lang.org/nomicon/unbounded-lifetimes.html)

[5] The Rust Project Developers. The Rust Reference: Subtyping and variance (2025) [https://doc.rust-lang.org/reference/subtyping.html](https://doc.rust-lang.org/reference/subtyping.html)

[6] The Rust Project Developers. The Rust Reference: Lifetime elision (2025) [https://doc.rust-lang.org/reference/lifetime-elision.html](https://doc.rust-lang.org/reference/lifetime-elision.html)

[7] sunface. 《Rust 语言圣经》（rust-course）深入生命周期 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[8] Rust Compiler Development Guide Contributors. Variance of type and lifetime parameters (2025) [https://rustc-dev-guide.rust-lang.org/variance.html](https://rustc-dev-guide.rust-lang.org/variance.html)

[9] Rust Compiler Development Guide Contributors. Early vs Late bound parameters (2025) [https://rustc-dev-guide.rust-lang.org/early-late-parameters.html](https://rustc-dev-guide.rust-lang.org/early-late-parameters.html)

[10] John Altidor, Shan Shan Huang, Yannis Smaragdakis. Taming the Wildcards: Combining Definition- and Use-Site Variance (PLDI 2011 Extended) (2011) [https://people.cs.umass.edu/~yannis/variance-extended2011.pdf](https://people.cs.umass.edu/~yannis/variance-extended2011.pdf)

[11] Aaron Turon. Rust RFC 0141: Lifetime Elision (2014) [https://rust-lang.github.io/rfcs/0141-lifetime-elision.html](https://rust-lang.github.io/rfcs/0141-lifetime-elision.html)

[12] Niko Matsakis. Rust RFC 0387: Higher-Ranked Trait Bounds (2014) [https://rust-lang.github.io/rfcs/0387-higher-ranked-trait-bounds.html](https://rust-lang.github.io/rfcs/0387-higher-ranked-trait-bounds.html)

[13] Niko Matsakis. Rust RFC 0738: Support variance for type parameters (2014) [https://rust-lang.github.io/rfcs/0738-variance.html](https://rust-lang.github.io/rfcs/0738-variance.html)

[14] Niko Matsakis. Rust RFC 1214: Projections, Lifetimes, and Well-Formedness (2015) [https://rust-lang.github.io/rfcs/1214-projections-lifetimes-and-wf.html](https://rust-lang.github.io/rfcs/1214-projections-lifetimes-and-wf.html)

[15] Niko Matsakis. Rust RFC 2093: Infer outlives requirements on structs (2017) [https://rust-lang.github.io/rfcs/2093-infer-outlives.html](https://rust-lang.github.io/rfcs/2093-infer-outlives.html)

[16] Tyler Mandry. Rust RFC 3498: Lifetime Capture Rules 2024 (2023) [https://rust-lang.github.io/rfcs/3498-lifetime-capture-rules-2024.html](https://rust-lang.github.io/rfcs/3498-lifetime-capture-rules-2024.html)

[17] The Rust Release Team. Announcing Rust 1.82.0: Precise capturing use<..> syntax (2024) [https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)

[18] The Rust Release Team. Announcing Rust 1.85.0 and Rust 2024: RPIT lifetime capture rules (2025) [https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)

[19] The Rust Release Team. Announcing Rust 1.87.0: Precise capturing (+ use<...>) in trait definitions (2025) [https://blog.rust-lang.org/2025/05/15/Rust-1.87.0/](https://blog.rust-lang.org/2025/05/15/Rust-1.87.0/)

[20] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_hir_analysis/src/variance/solve.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_analysis/src/variance/solve.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_analysis/src/variance/solve.rs)

[21] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_type_ir/src/region_kind.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_type_ir/src/region_kind.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_type_ir/src/region_kind.rs)

[22] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_hir_typeck/src/closure.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_typeck/src/closure.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_typeck/src/closure.rs)

[23] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/ptr/non_null.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ptr/non_null.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ptr/non_null.rs)

[24] rust-lang/rust. Issue #25860: Implied bounds on nested references + variance = soundness hole (2015) [https://github.com/rust-lang/rust/issues/25860](https://github.com/rust-lang/rust/issues/25860)

[25] rust-lang/rust. PR #129021: Check WF of source type's signature on fn pointer cast (2024) [https://github.com/rust-lang/rust/pull/129021](https://github.com/rust-lang/rust/pull/129021)

[26] RustSec Advisory Database. RUSTSEC-2025-0028: cve-rs introduces memory vulnerabilities in safe Rust (2025) [https://rustsec.org/advisories/RUSTSEC-2025-0028.html](https://rustsec.org/advisories/RUSTSEC-2025-0028.html)

[27] RustSec Advisory Database. RUSTSEC-2020-0164: cell-project used incorrect variance when projecting through &Cell<T> (2022) [https://rustsec.org/advisories/RUSTSEC-2020-0164.html](https://rustsec.org/advisories/RUSTSEC-2020-0164.html)

[28] RustSec Advisory Database. RUSTSEC-2022-0007: A malicious coder can get unsound access to TCell or TLCell memory (2022) [https://rustsec.org/advisories/RUSTSEC-2022-0007.html](https://rustsec.org/advisories/RUSTSEC-2022-0007.html)

[29] RustSec Advisory Database. RUSTSEC-2023-0070: Insufficient covariance check makes self_cell unsound (2023) [https://rustsec.org/advisories/RUSTSEC-2023-0070.html](https://rustsec.org/advisories/RUSTSEC-2023-0070.html)

[30] RustSec Advisory Database. RUSTSEC-2022-0078: Use-after-free due to a lifetime error in bumpalo Vec::into_iter() (2023) [https://rustsec.org/advisories/RUSTSEC-2022-0078.html](https://rustsec.org/advisories/RUSTSEC-2022-0078.html)

[31] RustSec Advisory Database. RUSTSEC-2021-0128: Incorrect Lifetime Bounds on Closures in rusqlite (2021) [https://rustsec.org/advisories/RUSTSEC-2021-0128.html](https://rustsec.org/advisories/RUSTSEC-2021-0128.html)

---

上一篇：[RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md) · [目录](./README.md) · 下一篇：[RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)
