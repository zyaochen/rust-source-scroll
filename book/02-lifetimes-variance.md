# RS-02｜所有权与借用｜生命周期、亚型与 variance 的编译期推理

> **一句话**：Rust 把引用有效性编码为零运行时字节的 region（区域）泛型参数，再借助四元格不动点 variance（型变）推理、`PhantomData` 零字节契约、高阶生命周期宇宙隔离（HRTB）与 Rust 1.82–1.87 的精确捕获 `use<..>`，在编译期一次性消解悬垂引用与别名写入。
>
> 🎯 **这篇文档解决什么问题**：
> - 函数签名把两层引用同标为 `'a`（`fn foo<'a, T>(x: &'a mut &'a T)`），逻辑上只改写一次指针，调用后却把局部槽位锁死至整个 `'a`，连后续只读打印都触发 `E0502`；
> - 同一个恒等闭包 `|x| x`，绑定到 `let f = |x: &str| x;` 时无法跨两个独立生命周期各调一次，放进 `Box<dyn Fn(&str) -> &str>` 后却顺利编译；
> - 函数多写一条看似无害的 `where 'a: 'a` 或 `where T: 'a`，函数项便丧失强转为 `for<'a> fn(&'a T)` 的能力；
> - 封装裸指针容器时误用 `*const T`（或用 `NonNull<T>` 漏加不变 `PhantomData`）触发安全代码 UAF，或升级 Rust 2024 后因返回 `impl Trait` 过捕获卡死调用方借用。
>
> 使用方式：第 1 章拆解 `RegionKind` 八变体、outlives 格与省略/默认边界；第 2 章解剖四元格 variance 不动点算法与 `&'a mut &'a T` 算例；第 3 章梳理 `PhantomData` 九种模式、`NonNull<T>` 与 dropck；第 4 章解析早晚绑定、闭包推导分叉、HRTB `leak_check` 与 Rust 2024 `use<..>`；第 5 章复盘 `rustc#25860`、`cell-project`/`qcell`/`self_cell`、`bumpalo`/`rusqlite` 公开事故与游标推演。值班排障直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **生命周期本质是编译期 region 参数，进 codegen 前全数擦除为零字节**：Rust 1.91.1 的 `compiler/rustc_type_ir/src/region_kind.rs` 用 8 个 `RegionKind` 变体承载 `'a` 在 HIR、类型推导、高阶检查与代码生成间的形态流转，最终在 codegen 前擦除为 `ReErased` [[21]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_type_ir/src/region_kind.rs)；MIR borrowck 把 `'a: 'b` 约束图压缩为强连通分量（SCC）DAG 单向传播。
- **Rust 亚型仅生于生命周期与高阶绑定，variance 由四元格不动点算法自动求解**：擦除生命周期后 Rust 只剩类型相等 [[5]](https://doc.rust-lang.org/reference/subtyping.html)。RFC 738 采用 Altidor 等人 PLDI 2011 的四元格（`*`/`+`/`-`/`o`）与 `xform`/`glb` 自动推导 variance [[13]](https://rust-lang.github.io/rfcs/0738-variance.html)[[10]](https://people.cs.umass.edu/~yannis/variance-extended2011.pdf)；`variance/solve.rs` 中单变量从 `Bivariant (*)` 至多下降 2 次（$`V`$ 个变量总更新 ≤ $`2V`$），全语言仅 `fn(T)` 参数位置存在逆变 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_analysis/src/variance/solve.rs)[[1]](https://doc.rust-lang.org/nomicon/subtyping.html)。
- **`PhantomData<T>` 与 `NonNull<T>` 用零额外字节接管三项静态分析**：`PhantomData<T>` 占 0 B（对齐 1 B），与 `UnsafeCell<T>` 构成编译器仅有的两处硬编码 variance lang item，组合参数可同时调控 variance、`Send`/`Sync` 与 dropck [[3]](https://doc.rust-lang.org/nomicon/phantom-data.html)。`NonNull<T>` 内嵌 `*const T`（协变）并靠非零 niche 让 `Option<NonNull<T>>` 保持 8 B，较 `Option<*const T>`（16 B）在 1,000,000 节点下省 7.6 MiB（50.0%） [[23]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ptr/non_null.rs)。
- **闭包高阶推导取决于预期签名，Rust 1.82–1.87 用 `use<..>` 重构 RPIT 捕获**：`closure.rs` 在 `expected_sig` 为 `Some` 时将 `for<'a>` 注入闭包并经 `leak_check` 核验，无预期签名则退化为单一 `'?0` [[22]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_typeck/src/closure.rs)[[2]](https://doc.rust-lang.org/nomicon/hrtb.html)。Rust 1.82/1.87 稳定 `+ use<..>`，配合 Rust 1.85（Edition 2024）RPIT 默认全捕获彻底淘汰 `Captures` 技巧 [[17]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)[[18]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)[[19]](https://blog.rust-lang.org/2025/05/15/Rust-1.87.0/)。
- **隐式边界与 variance 破缺屡次击穿安全 Rust 边界**：`rust-lang/rust#25860` 在 1.0 后 13 天曝光，经函数指针亚型绕过嵌套引用隐式边界实现纯安全 `transmute`（`cve-rs` / `RUSTSEC-2025-0028`），3,389 天（9.3 年）后由 Rust 1.83 PR `#129021` 封堵非高阶分支 [[24]](https://github.com/rust-lang/rust/issues/25860)[[25]](https://github.com/rust-lang/rust/pull/129021)[[26]](https://rustsec.org/advisories/RUSTSEC-2025-0028.html)；`cell-project`、`qcell`、`self_cell` 亦因协变误设先后爆出 UAF 或双 `&mut` 漏洞 [[27]](https://rustsec.org/advisories/RUSTSEC-2020-0164.html)[[28]](https://rustsec.org/advisories/RUSTSEC-2022-0007.html)[[29]](https://rustsec.org/advisories/RUSTSEC-2023-0070.html)。

沿着「结构、时序、成本、演进」四维，本篇剖析 `RegionKind`/`Variance`/`PhantomData` 结构、借用锁死与 `leak_check` 时序，以 `calc/02.py` 复算四元格代数、不动点轮次与 niche 布局，并串起 RFC 141 至 Rust 1.87 演进（阅读地图对照《Rust 语言圣经》[[7]](https://github.com/sunface/rust-course) 与 Rustonomicon [[1]](https://doc.rust-lang.org/nomicon/subtyping.html)，细节以 Rust 1.91.1 源码核实）。边界：NLL 与两阶段借用归 [RS-01](./01-ownership-borrow-nll.md)，析构顺序归 [RS-03](./03-drop-raii-destructors.md)，Edition 2024 全局变化归 [RS-04](./04-edition-2015-2018-2021-2024.md)，闭包捕获细分归 [RS-09](./09-closure-iterator-zero-cost.md)，`UnsafeCell` 归 [RS-15](./15-cell-unsafe-cell-interior-mut.md)，Polonius 归 [RS-20](./20-mir-borrow-checker.md)。

![Rust 生命周期体系十年演进：从手动标注到精准捕获](assets/02-lifetimes-variance/fig-01.svg)

| 章节 | 回答的编译/线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `'a` 在编译器里是什么，为何 `Box<dyn Trait>` 默带 `'static` | `RegionKind` 8 变体、SCC 传播、RFC 1214/2093、默认对象边界 | `rustc`、`-Zdump-mir` |
| 第 2 章 | 为何 `&'a mut &'a T` 锁死变量，`rustc` 怎么算互递归 variance | 四元格 `xform`/`glb`、`solve.rs` 2 次上限不动点、两级 query | `#[rustc_variance]`、`calc/02.py` |
| 第 3 章 | 封装 `NonNull<T>` 该配哪种 `PhantomData`，dropck 何时拦截 | 9 种 `PhantomData`、空指针 niche 优化、RFC 1238 / `#[may_dangle]` | `size_of`、`miri` |
| 第 4 章 | 裸闭包为何不满足 `for<'a>`，Edition 2024 RPIT 怎么防过捕获 | early/late-bound、`closure.rs` 分叉、`leak_check`、`+ use<..>` | `cargo check`、`clippy` |
| 第 5 章 | 真实编译器与 crate 因 variance / 生命周期出过哪些安全漏洞 | `#25860`/`cve-rs`、`cell-project`/`qcell`/`self_cell`、`bumpalo`/`rusqlite` | `cargo audit`、`miri` |
| 第 6 章 | 排查借用锁死、HRTB 报错与审计 `unsafe` 容器怎么查与设门禁 | 12 项量化核查与静态门禁 | `cargo audit`、`clippy`、`miri` |

---

## 第 1 章 · 生命周期作为 region 与 outlives 格推理

源码里的 `'a` 并非运行期生存计时器，而是与 `T` 平起平坐的泛型参数，在编译器内部被称为 region（区域）——它在控制流图上对应一组程序点集合，进入机器码生成前被彻底擦除。

### 1.1 `RegionKind` 八变体与 MIR borrowck 的 SCC 传播

Rust 1.91.1 的 `compiler/rustc_type_ir/src/region_kind.rs` 用 8 个 `RegionKind` 变体承载一个生命周期在各编译阶段的形态 [[21]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_type_ir/src/region_kind.rs)：

```rust
// compiler/rustc_type_ir/src/region_kind.rs (Rust 1.91.1 节选)
pub enum RegionKind<I: Interner> {
    ReEarlyParam(I::EarlyParamRegion),      // 结构体或早绑定参数，如 struct Foo<'a>
    ReBound(DebruijnIndex, I::BoundRegion), // for<'a> 绑定器内的高阶或晚绑定 region
    ReLateParam(I::LateParamRegion),        // 进入函数体后解放的晚绑定自由 region
    ReStatic,                               // 'static：region 格顶元素
    ReVar(RegionVid),                       // 类型推导与 NLL 求解期推理变量 '?0
    RePlaceholder(I::PlaceholderRegion),    // enter_forall 产生的 Skolem 占位符 '!1
    ReErased,                               // MIR 优化与 codegen 期擦除态（0 运行期成本）
    ReError(I::ErrorGuaranteed),            // 诊断错误占位
}
```

三条边界决定其运行方式：第一，带 `DebruijnIndex` 的 `ReBound` 不被擦除，直接参与 trait 选择与 `TypeId` 区分，因此 `for<'a> fn(&'a ())` 与 `fn(&'static ())` 是不同类型。第二，进入函数体时 `tcx.liberate_late_bound_regions` 把晚绑定 `ReBound` 转为 `ReLateParam`，遇到高阶义务 `for<'a>` 时则创建属于新 `UniverseIndex` 的 `RePlaceholder`。第三，MIR borrowck 的 `RegionInferenceContext`（`compiler/rustc_borrowck/src/region_infer/mod.rs`）将全部 region 统一编号为 `RegionVid`，按起源分为 `FreeRegion`、`Placeholder` 与 `Existential` 三类代表元。

求解时，借用检查器把每条 `A: B` 约束建成有向边 `A -> B` 并求强连通分量（`constraint_sccs`）；同一 SCC 内的 region 互为 outlives，共享相同点集。随后 `propagate_constraints()` 沿 SCC DAG 单向遍历，执行 `scc_values.add_region(scc_a, scc_b)` 将后继点集并入前驱；最后由 `check_type_tests()` 与区域校验核对 `FreeRegion` 是否越界扩张、以及 `Placeholder` 是否逃逸出所属宇宙。

![RegionKind 八变体与编译期生命周期流转槽位](assets/02-lifetimes-variance/fig-02.svg)

### 1.2 outlives 偏序格、RFC 1214 良构性与 RFC 2093 隐式推导

`'a: 'b`（outlives）表示 `'a` 覆盖的程序点集合包含 `'b`。在这个偏序格中，`'static` 位于最顶层，函数传入的自由 region 居于中层，高阶 `Placeholder(U_n)` 形成彼此不可比的独立分支，格底是各宇宙的空区域 `empty(U_n)` [[21]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_type_ir/src/region_kind.rs)。对混合约束 `T: 'a`，语义是 `T` 内部直接或间接包含的每个引用都至少活过 `'a`——因此 `String`、`Vec<u64>` 等无短借用所有权类型均满足 `T: 'static`，该约束意为「可安全持有至任意时刻」，而非「值永不释放」。

围绕 outlives 与类型良构性（Well-Formedness，WF），Rust 完成了两轮演进：

1. **RFC 1214（2015 年 7 月，Projections, Lifetimes, and Well-Formedness）**：针对 Rust 1.0 时期关联类型投影 `<T as Trait>::Item: 'a` 的 outlives 漏洞（`#24622`）与 WF 漏检，RFC 1214 将 outlives 规则确立为语法驱动，并统一要求在结构体、枚举、函数与 impl 上校验良构性（出现 `&'a T` 即验证 `T: 'a`） [[14]](https://rust-lang.github.io/rfcs/1214-projections-lifetimes-and-wf.html)。当年 crates.io 初测影响 43 个根 crate（40 个 FCW 警告与 3 个直接报错，见 `calc/02.py`），通过分阶段警告平稳过渡。
2. **RFC 2093（2017 年 8 月，Rust 1.30 稳定，Infer outlives requirements on structs）**：消除每写 `struct Ref<'a, T>(&'a T)` 都要手写 `where T: 'a` 的样板 [[15]](https://rust-lang.github.io/rfcs/2093-infer-outlives.html)。Rust 1.30 在 `compiler/rustc_hir_analysis/src/outlives/implicit_infer.rs` 用全 crate 不动点循环 `infer_predicates` 扫描结构体字段，自动把 `&'a T` 或嵌套 ADT 所需的 `T: 'a` 写入谓词集合，随后被函数签名作为隐式边界（implied bounds）吸收进 `ParamEnv`。

### 1.3 生命周期省略、trait object 默认边界与无界生命周期风险

- **函数与 `impl` 头省略规则（RFC 141 + Rust 1.31）**：RFC 141 调研标准库测得三条省略规则可省去约 87% 手写标注 [[11]](https://rust-lang.github.io/rfcs/0141-lifetime-elision.html)：每个省略输入得独立参数；输入仅 1 个生命周期时赋给全部省略输出；含 `&self`/`&mut self` 时将 `self` 生命周期赋给全部省略输出 [[6]](https://doc.rust-lang.org/reference/lifetime-elision.html)。Rust 1.31（Edition 2018）进而允许在 `impl` 头使用匿名 `'_`。
- **trait object 默认边界（RFC 599 / 1156）**：`dyn Trait` 省略 `+ 'lt` 时由最内层容器决定 [[6]](https://doc.rust-lang.org/reference/lifetime-elision.html)——`Box<dyn Trait>` 默认 `+ 'static`；`&'a dyn Trait` 因 `&'a T` 含唯一边界 `T: 'a` 默认 `+ 'a`；嵌套 `&'a Box<dyn Trait>` 仍由内层 `Box` 定界，依旧是 `+ 'static`；若容器含多条生命周期边界则报错要求显式指定。
- **无界生命周期（Unbounded Lifetimes）**：在 `unsafe` 中解引用裸指针（`unsafe { &*ptr }`）或 `transmute` 会凭空制造无输入约束的生命周期，它比 `'static` 更具迷惑性，可自适应迎合任意上下文 [[4]](https://doc.rust-lang.org/nomicon/unbounded-lifetimes.html)。最低成本的防线是在函数边界用省略规则把输出强制锚定到输入 `&self` 或具名借用上，杜绝 `fn get<'a>(p: *const T) -> &'a T` 这种输入无 `'a` 而输出带 `'a` 的签名。

![outlives 偏序格与对象默认生命周期边界作用域](assets/02-lifetimes-variance/fig-03.svg)

---

## 第 2 章 · 亚型与 variance：四元格、不动点算法与 `&'a mut &'a T` 陷阱

传入 `&'static str` 给期望 `&'short str` 的函数可零成本通过，换成 `&mut &'static str` 传给 `&mut &'short str` 却立刻被拒。裁决这种替代合法性的正是亚型（subtyping）与 variance（型变）。

### 2.1 亚型仅生于生命周期与高阶绑定，四元格代数由 `xform` 与 `glb` 封闭

Rust Reference 明确限定亚型仅存在于两处：生命周期 variance 与高阶生命周期向具体实例的替代（如 `for<'a> fn(&'a i32) -> &'a i32 <: fn(&'static i32) -> &'static i32`）；擦除生命周期后类型间只有相等 [[5]](https://doc.rust-lang.org/reference/subtyping.html)。记 `Sub <: Super` 表示 `Sub` 可安全替代 `Super`，生命周期上 `'long <: 'short` 当且仅当 `'long: 'short` [[1]](https://doc.rust-lang.org/nomicon/subtyping.html)。

`compiler/rustc_type_ir/src/lib.rs` 第 213–278 行沿用 Altidor 等人 PLDI 2011 论文的四元格符号定义 `Variance` 枚举 [[10]](https://people.cs.umass.edu/~yannis/variance-extended2011.pdf)：

- **协变（`Covariant`，`+`）**：`A <: B` 推导出 `F<A> <: F<B>`（`&'a T`、`Box<T>`、`Vec<T>`、`*const T`、`fn() -> T`）。
- **逆变（`Contravariant`，`-`）**：`A <: B` 推导出 `F<B> <: F<A>`；全语言**唯一**逆变源是函数入参 `fn(T)` [[1]](https://doc.rust-lang.org/nomicon/subtyping.html)——若把需要 `&'static str` 存入静态池的函数伪装成 `fn(&'a str)`，短命栈引用就会被偷渡进全局池引发 UAF。
- **不变（`Invariant`，`o`）**：`F<A>` 与 `F<B>` 无亚型关系，须精确相等（`&'a mut T` 的 `T`、`*mut T`、`UnsafeCell<T>`、`dyn Trait<T> + 'a` 的 `T`）。
- **双变（`Bivariant`，`*`）**：求解初始格顶态；ADT 求解后仍残留 `*` 即按 RFC 738 报 `E0392` 未使用泛型参数错误 [[13]](https://rust-lang.github.io/rfcs/0738-variance.html)。

嵌套构造器经 `a.xform(b)` 复合，多字段出现经最大下界 `glb(v1, v2)` 合并。由 `calc/02.py` 复算验证的 4×4 代数表如下：

| `a.xform(b)` / `glb(a, b)` | `b = *`（双变） | `b = +`（协变） | `b = -`（逆变） | `b = o`（不变） |
|---|---|---|---|---|
| `a = *`（双变） | `*` / `*` | `*` / `+` | `*` / `-` | `*` / `o` |
| `a = +`（协变） | `*` / `+` | `+` / `+` | `-` / `o` | `o` / `o` |
| `a = -`（逆变） | `*` / `-` | `-` / `o` | `+` / `-` | `o` / `o` |
| `a = o`（不变） | `o` / `o` | `o` / `o` | `o` / `o` | `o` / `o` |

`(-).xform(-) = +` 使高阶回调 `fn(fn(&'a str))` 对 `'a` 翻回协变；而 `o` 是吸收元，参数一旦落入 `&mut`/`UnsafeCell` 或同时出现于 `+` 与 `-`（如 `fn(T) -> T`）即永久坍缩为不变。

![Variance 四元格与 solve.rs 单调下降状态机](assets/02-lifetimes-variance/fig-04.svg)

### 2.2 `rustc_hir_analysis::variance` 三阶段推理与红绿增量缓存

RFC 738 把 variance 推理完全沉入编译器，省去 Java 通配符或 Scala 定义点标注 [[13]](https://rust-lang.github.io/rfcs/0738-variance.html)[[8]](https://rustc-dev-guide.rust-lang.org/variance.html)。Rust 1.91.1 的 `compiler/rustc_hir_analysis/src/variance/` 分三阶段执行：

1. **Pass 1 建表（`terms.rs`）**：为本 crate 全部 `Struct`/`Enum`/`Union`/构造器/`FnDef`/惰性类型别名的泛型参数分配 `InferredIndex`，仅硬编码两个种子 lang item：`PhantomData<T> -> [+]` 与 `UnsafeCell<T> -> [o]`。
2. **Pass 2 收集约束（`constraints.rs`）**：遍历字段类型（忽略结构体 `where` 约束，目标类型良构性会独立拦截非法升型），对 `&mut T`/`*mut T`/trait 泛型参数与关联投影切 `Invariant`，对 `fn` 入参切 `Contravariant`；跨 crate 类型直接查 `variances_of` 常量，本 crate 类型生成符号项 `TransformTerm`。
3. **Pass 3 不动点收敛（`solve.rs`）**：全部变量从 `Bivariant (*)` 起步，循环执行 `glb(evaluate(term), old_value)` [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_analysis/src/variance/solve.rs)。四元格高度为 2（`* -> +/- -> o`），每变量最多下降 2 次，$`V`$ 个变量总更新次数上限 $`2V`$。

```rust
// compiler/rustc_hir_analysis/src/variance/solve.rs (Rust 1.91.1 精简)
let mut solutions = vec![ty::Bivariant; terms_cx.inferred_terms.len()];
let mut changed = true;
while changed {
    changed = false;
    for constraint in &self.constraints {
        let new_value = glb(self.evaluate(constraint.variance), solutions[constraint.inferred.0]);
        if solutions[constraint.inferred.0] != new_value {
            solutions[constraint.inferred.0] = new_value;
            changed = true;
        }
    }
}
```

按 `calc/02.py` 模拟：5 变量 8 约束基准组（互递归 `Node<'a, T>`、`MutSlot<'a, T>`、`Pipe<U>`）2 轮、6 次更新（上限 10 次）即收敛；逆序三跳链 `Outer<T>(fn(Mid<T>), T)` → `Mid<T>(fn(Inner<T>))` → `Inner<T>(fn(T))` 需 4 轮、4 次更新（上限 6 次）：

| 求解轮次（逆序 3 跳链） | `Inner::T` | `Mid::T` | `Outer::T` | 格运算推进 |
|---|---|---|---|---|
| 初始态 | `*` | `*` | `*` | 全部置格顶 `Bivariant` |
| 第 1 轮 | `-` | `*` | `+` | `Outer` 字段 `T` 置 `+`；`Inner` 字段 `fn(T)` 置 `-` |
| 第 2 轮 | `-` | `+` | `+` | `Mid` 算得 `(-).xform(-) = +` |
| 第 3 轮 | `-` | `+` | `o` | `Outer` 算得 `glb((-).xform(+), +) = o` |
| 第 4 轮 | `-` | `+` | `o` | 零更新，达不动点 |

收尾 `create_map()` 还将所有 `const` 参数及 `FnDef` 未使用参数强制改为 `Invariant`。为保增量编译粒度，`variance/mod.rs` 拆出 `crate_variances`（全包计算）与 `variances_of(def_id)`（单条切片）两级 query，配合红绿增量算法复用未变项缓存 [[8]](https://rustc-dev-guide.rust-lang.org/variance.html)。

![核心内置类型与复合构造器的 variance 矩阵](assets/02-lifetimes-variance/fig-05.svg)

### 2.3 算例剖析：`&'a mut &'a T` 锁死与复合类型颗粒度差异

```rust
fn rewrite_bad<'a, T>(slot: &'a mut &'a T, replacement: &'a T) { *slot = replacement; }
fn rewrite_good<'b, 'a, T>(slot: &'b mut &'a T, replacement: &'a T) { *slot = replacement; }

fn demo() {
    let long = String::from("long");
    let mut r: &str = &long;      // 内部引用生命周期为 'long
    let backup = String::from("backup");
    // rewrite_bad(&mut r, &backup); // 外层 &mut 被迫与内层 'long 等长，下行打印报 E0502
    rewrite_good(&mut r, &backup);   // 外层 'b 协变可缩，分号处 NLL 立即释放独占借用
    println!("{r}");
}
```

根因在于 `&'x mut T` 对 `T` 不变：`T = &'long str` 无法缩短，把外层借用同标为 `'a` 便迫使独占借用拉长到整个 `'long`，使后续 `&r` 触发 `E0502`。拆出独立 `'b` 后，外层 `'b` 协变可缩，独占借用随调用结束回收。同类地，封装只读裸指针视图 `struct View<'a, T> { ptr: *const T, _m: PhantomData<&'a T> }` 可保留 `'a` 与 `T` 双协变，而 `struct MutRef<'a, T>(&'a mut &'a T)` 会让 `'a` 坍缩为不变。

此外，名义类型（`struct`/`enum`/`union`）按参数整体取 `glb`，内置复合类型（元组、函数指针）却按槽位独立检验 [[5]](https://doc.rust-lang.org/reference/subtyping.html)：`(&'long u32, UnsafeCell<&'long u32>)` 可单独把首分量缩成 `(&'short u32, UnsafeCell<&'long u32>)`；`fn(&'middle ()) -> &'middle ()` 也可独立化作 `fn(&'static ()) -> &'short ()`。

![&'a mut &'a T 不变性锁死与 &'b mut &'a T 解耦时序](assets/02-lifetimes-variance/fig-06.svg)

---

## 第 3 章 · `PhantomData`、`NonNull` 与 dropck：零字节操控编译器推理

下沉到裸指针 `*const T`、`*mut T` 或 `NonNull<T>` 后，编译器无法从字段推知所有权、并发属性与正确 variance。Rust 1.91.1 用 0 B 的 `PhantomData<T>` 将这三项契约交回静态分析。

### 3.1 `PhantomData<T>` 的真实实现与九种零字节模式矩阵

`library/core/src/marker.rs` 第 820–822 行将 `PhantomData` 定义为 `#[lang = "phantom_data"] pub struct PhantomData<T: PointeeSized>;`（0 B，对齐 1 B），`terms.rs` 将其硬编码为对 `T` 协变。因 `Covariant.xform(V) = V`，包裹不同内部类型即可精确同步控制 variance、`Send`/`Sync` 与 dropck [[3]](https://doc.rust-lang.org/nomicon/phantom-data.html)（由 `calc/02.py` 逐项复算）：

| `PhantomData` 模式 | `'a` variance | `T` variance | `Send` / `Sync` 效果 | dropck / `#[may_dangle]` |
|---|---|---|---|---|
| `PhantomData<T>` | — | `+` | 继承 `T` | 视为拥有 `T`（阻断 `#[may_dangle]`） |
| `PhantomData<&'a T>` | `+` | `+` | `Send + Sync` 需 `T: Sync` | 允许悬垂 |
| `PhantomData<&'a mut T>` | `+` | `o` | 继承 `T` | 允许悬垂 |
| `PhantomData<*const T>` | — | `+` | 强制 `!Send + !Sync` | 允许悬垂 |
| `PhantomData<*mut T>` | — | `o` | 强制 `!Send + !Sync` | 允许悬垂 |
| `PhantomData<fn(T)>` | — | `-` | 无条件 `Send + Sync` | 允许悬垂 |
| `PhantomData<fn() -> T>` | — | `+` | 无条件 `Send + Sync` | 允许悬垂 |
| `PhantomData<fn(T) -> T>` | — | `o` | 无条件 `Send + Sync` | 允许悬垂 |
| `PhantomData<Cell<&'a ()>>` | `o` | — | `Send + !Sync` | 允许悬垂 |

需要把类型锁为不变却既不想破坏 `Send + Sync`、又不想声明析构所有权时，选 `PhantomData<fn(T) -> T>`；锁品牌生命周期且允许 `Send` 时选 `PhantomData<Cell<&'a ()>>` 或 `PhantomData<&'a mut &'a ()>`（如 `std::thread::scope`，见 [RS-13](./13-send-sync-mutex-channel.md)）。

![PhantomData 零字节模式：variance、Send/Sync 与 dropck 对照](assets/02-lifetimes-variance/fig-07.svg)

### 3.2 `NonNull<T>` 为何内嵌 `*const T`（协变）与空指针优化算术

Rust 1.91.1 的 `library/core/src/ptr/non_null.rs` 将 `NonNull<T>` 内部字段刻意写为 `pointer: *const T` 并标 `#[repr(transparent)]` 与 `#[rustc_layout_scalar_valid_range_start(1)]`，同时否定 `!Send` 与 `!Sync` [[23]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ptr/non_null.rs)。

之所以不用 `*mut T`，是因为 `Vec`/`Box`/`LinkedList` 等独占容器在移动时销毁原句柄，协变完全安全；同时非零范围承诺令 `Option<NonNull<T>>` 把全零位复用为 `None`。按 `calc/02.py` 在 64 位平台复算：`PhantomData<T>` 占 0 B，只读切片迭代器 `Iter<'a, T>`（两指针 + `PhantomData<&'a T>`）占 16 B；`Option<*const T>` 因无 niche 占 16 B（1 B 判别位 + 7 B 填充 + 8 B 指针），`Option<NonNull<T>>` 仅占 8 B。1,000,000 个可选句柄节点下，`Option<*const T>` 耗 15.3 MiB，`Option<NonNull<T>>` 仅 7.6 MiB，净省 7.6 MiB（50.0%）。但 `non_null.rs` 注释同样明确警示：一旦经 `NonNull<T>` 暴露内部可变写路径，需叠加 `PhantomData<Cell<T>>` 或 `PhantomData<&'a mut T>` 压回不变。

### 3.3 dropck（析构检查）与 `#[may_dangle]` 的所有权边界

普通借用检查允许 `'a: 'b` 在作用域末尾同时结束，但实现自定义 `Drop` 的泛型类型可能在析构函数里解引用 `&'a T`。RFC 1238（Non-parametric Drop Check）规定：只要存在 `impl<T> Drop`，dropck 即要求 `T` 严格活过容器本身——因此在无 `#[may_dangle]` 的普通库里，已有 `Drop` impl 时额外加 `_owns_T: PhantomData<T>` 对 dropck 本身并无增量作用 [[3]](https://doc.rust-lang.org/nomicon/phantom-data.html)。

标准库 `Vec<T>` 则借 RFC 1327 的 Nightly `dropck_eyepatch` 写出 `unsafe impl<#[may_dangle] T> Drop for Vec<T>`，让 `Vec<&'s str>` 在 `s` 先被 `drop` 后仍能仅释放缓冲区；但若 `T` 自身带 drop glue（如 `PrintOnDrop<'s>`），`Vec::drop` 仍要调用 `ptr::drop_in_place`——此时全靠结构体内的 `_owns_T: PhantomData<T>` 通知 dropck 重新启用存活检查。

---

## 第 4 章 · 函数指针、闭包生命周期推导、HRTB 与 Rust 2024 `use<..>` 演进

高阶场景的三类高频报错——函数项强转失败、裸闭包不满足 `for<'a>`、以及 `impl Trait` 锁借用——分别根植于早晚绑定、`closure.rs` 预期签名分叉与不透明类型捕获规则。

### 4.1 Early-bound vs Late-bound：函数项的两阶段实例化

每个函数定义对应一个零大小的函数项类型（FnItem ZST），其泛型参数按实例化时机分为两类 [[9]](https://rustc-dev-guide.rust-lang.org/early-late-parameters.html)：

- **Early-bound（早绑定）**：挂在函数项 ZST 上，在「提及函数名」时绑定单个固定生命周期。所有类型/常量参数，以及任何出现在 `where` 子句（哪怕是 `'a: 'a` 或 `T: 'a`）或仅出现在返回类型的生命周期，均强制为早绑定。
- **Late-bound（晚绑定）**：挂在内置 `Fn` impl 上，推迟至「每次调用」分别实例化（`ReBound`）。仅当参数是生命周期、不出现在显式 `where` 子句且被入参约束时才成立（入参 `&'a T` 暗含的隐式边界不破坏晚绑定）。

```rust
fn early_fn<'a: 'a>(s: &'a str) -> &'a str { s } // 'a: 'a 强制早绑定，丧失 for<'a> 强转能力
fn late_fn<'a>(s: &'a str) -> &'a str { s }      // 保持晚绑定，可转为 for<'a> fn(&'a str) -> &'a str
```

因此对晚绑定参数写 turbofish（`late_fn::<'static>`）会报错或触发 `#42868` FCW；另需留意早绑定生命周期的 liveness 检查尚存未结 soundness 问题 `#84366`（`early_bound::<'b>` 在检验 `T: 'static` 时未计入 `'b`） [[9]](https://rustc-dev-guide.rust-lang.org/early-late-parameters.html)。

### 4.2 闭包签名推导的 `expected_sig` 分叉：`let f = |x| x` vs `Box<dyn Fn>`

```rust
fn closure_diff_demo() {
    let bare = |x: &str| x; // expected_sig = None -> 分配单一存在变量 '?0，非高阶 for<'a>
    let boxed: Box<dyn Fn(&str) -> &str> = Box::new(|x| x); // expected_sig = Some(for<'a> ...)
    let a = String::from("first");
    assert_eq!(boxed(&a), "first");
    {
        let b = String::from("second");
        assert_eq!(boxed(&b), "second"); // 每次调用独立实例化生命周期，顺利通过
    }
    let _ = bare(&a); // 若把 bare 传给 for<'a> Fn(&'a str) -> &'a str 接口则报 not general enough
}
```

原因在 Rust 1.91.1 的 `compiler/rustc_hir_typeck/src/closure.rs` 第 645–760 行 [[22]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_typeck/src/closure.rs)：无目标签名时走 `sig_of_closure_no_expectation`，只为 `&str` 分配单个存在变量 `'?0`；存在预期签名 `E`（如 `Box<dyn Fn(&str) -> &str>`，按省略规则展开为 `Box<dyn for<'a> Fn(&'a str) -> &'a str + 'static>`）时走 `sig_of_closure_with_expectation`，将 `E` 的高阶 region Skolem 化为占位符 `'!0` 得 `E'`，与闭包存在变量版签名 `S'` 统一 `E' = S'`，从而赋予闭包高阶多态能力。stable 下若需定义高阶局部闭包，套一层 `fn constrain<F: Fn(&str) -> &str>(f: F) -> F { f }` 注入 `expected_sig` 即可。

### 4.3 HRTB（`for<'a>`）推理：`UniverseIndex` 与 `leak_check` 算法

HRTB（RFC 387）用于表达「对任意 `'a` 均成立」 [[12]](https://rust-lang.github.io/rfcs/0387-higher-ranked-trait-bounds.html)[[2]](https://doc.rust-lang.org/nomicon/hrtb.html)。Rust 1.91.1 的 `compiler/rustc_infer/src/infer/region_constraints/leak_check.rs` 通过三步验证 `T: for<'a> Foo<&'a isize>`：开新子宇宙 `U1` 并将 `'a` 替换为 `RePlaceholder('!1)`；以存在变量 `'?0` 实例化候选 impl 并统一建图；在 SCC 上运行 `leak_check` 拦截两类非法模式——不同占位符互连（`P1: P2`）或占位符被迫活过更旧宇宙 region（`P1: R` 且 $`U_R < U_{P1}`$）。`calc/02.py` 模拟 4 组典型裁决如下：

| 校验场景 | 生成约束 | `leak_check` 裁决 | 根因说明 |
|---|---|---|---|
| `AnyInt: for<'a> Foo<&'a isize>` | `'!1 == '?0`（同在 `U1`） | `OK` | 污染集仅含自身与同宇宙变量，可回折为 `for<'a>` |
| `StaticInt: for<'a> Foo<&'a isize>` | `'!1 == 'static`（`U0`） | `LEAK_ERROR` | `'!1: 'static` 越界，`U0` 不可见 `U1` |
| 协变返回 `'static` 满足 `for<'a> -> &'a str` | 仅 `'static: '!1` | `OK` | 单向 `R: P1` 合法，`'static` 覆盖一切 `'a` |
| 双独立量词混同 | `'!1: '!2` | `LEAK_ERROR` | 两独立占位符被强建偏序，违背任意性 |

![闭包签名推导分叉与 HRTB 宇宙隔离检查时序](assets/02-lifetimes-variance/fig-08.svg)

### 4.4 从 `Captures` 技巧到 Rust 1.82–1.87 精确捕获 `use<..>` 与 Edition 2024

`compiler/rustc_hir_analysis/src/variance/mod.rs` 的 `variance_of_opaque` 将返回位置 `impl Trait`（RPIT）捕获到的所有 `ReEarlyParam` 一律置为 `Invariant`。Rust 2021 及更早 Edition 中，RPIT 自动捕获类型参数却不自动捕获独立生命周期参数，逼出空特征 `Captures` 绕路 [[16]](https://rust-lang.github.io/rfcs/3498-lifetime-capture-rules-2024.html)。2024–2025 年三版彻底收口：
1. **Rust 1.82（2024 年 10 月，RFC 3617）**：普通函数与固有方法 RPIT 稳定 `+ use<'a, T>` 精确捕获，淘汰 `Captures` 技巧 [[17]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)；
2. **Rust 1.85（2025 年 2 月，Edition 2024 / RFC 3498）**：Rust 2024 默认全捕获作用域内全部类型与生命周期参数，与 `async fn` 对齐；遇到仅作内部读取的入参引发「过捕获」时，写 `+ use<'a>` 精准剔除即可提前释放借用 [[18]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)；
3. **Rust 1.87（2025 年 5 月）**：将 `+ use<..>` 扩展至 `trait` 定义内的 `impl Trait` 返回类型 [[19]](https://blog.rust-lang.org/2025/05/15/Rust-1.87.0/)。

```rust
// Rust 1.85+ (Edition 2024)：config 仅用于读取上限，返回值只捕获 'a
fn build_stream<'a, 'cfg>(data: &'a [u8], cfg: &'cfg Config) -> impl Iterator<Item = u8> + use<'a> {
    let limit = cfg.max_bytes;
    data.iter().copied().take(limit)
}
```

---

## 第 5 章 · 典型故障与公开事故：从 `rustc#25860` 安全 `transmute` 到生态 variance 漏洞

生命周期与 variance 破缺穿透编译器或落在 `unsafe` 边界时，零 `unsafe` 业务代码即可直接触发 UAF 或双 `&mut` 别名破坏。

### 5.1 【公开事故】`rust-lang/rust#25860` 与 `cve-rs`（`RUSTSEC-2025-0028`）：隐式边界叠加函数指针亚型的九年漏洞（2015–2024）

- **时间与症状**：2015 年 5 月 28 日（Rust 1.0 发版后第 13 天），`rust-lang/rust#25860` 曝光 [[24]](https://github.com/rust-lang/rust/issues/25860)。2024 年 2 月，`Speykious/cve-rs` 借此在零 `unsafe` 代码中实现任意生命周期延长（`&'a T -> &'static T`）、安全 `transmute` 与段错误，RustSec 于 2025 年 5 月 5 日发 `RUSTSEC-2025-0028` [[26]](https://rustsec.org/advisories/RUSTSEC-2025-0028.html)。
- **根因**：函数 `fn helper<'a, 'b, T>(_: &'a &'b (), v: &'b T) -> &'a T { v }` 借助入参 `&'a &'b ()` 获得隐式边界 `'b: 'a`；将其强转为函数指针并借函数指针亚型把 `'a` 替换为 `'static` 时，函数指针无法携带源函数隐式边界，编译器漏检 `'b: 'static`，导致局部引用被洗白为 `'static`。
- **处置**：建单 3,389 天（9.3 年，`calc/02.py`）后的 2024 年 9 月 6 日，PR `#129021` 合入并随 Rust 1.83 发布，在函数指针强转点重验源签名良构性，封堵非高阶分支 [[25]](https://github.com/rust-lang/rust/pull/129021)。高阶 `for<'c>` 变体因强转处未实例化具体生命周期，仍待新一代 trait solver（`#107374`）根治。
- **遗留与教训**：核心库在安全关键泛型签名里显式标注 outlives 约束，并在 CI 跑 `cargo audit` 拦截已知漏洞利用包。

### 5.2 【公开事故】生态 variance 误设三连击：`cell-project`（`RUSTSEC-2020-0164`）、`qcell`（`RUSTSEC-2022-0007`）与 `self_cell`（`RUSTSEC-2023-0070`）

- **时间与症状**：`cell-project < 0.1.4`（2020 年 8 月报告，`GHSA-p75v-367r-2v23`）经 `&Cell<Struct>` 投影触发内存破坏 [[27]](https://rustsec.org/advisories/RUSTSEC-2020-0164.html)；`qcell < 0.4.3`（2022 年 1 月披露，`GHSA-9c9f-7x9p-4wqp`）允许协变标记类型绕过 `TCellOwner`/`TLCellOwner` 单例检查拿双 `&mut T` [[28]](https://rustsec.org/advisories/RUSTSEC-2022-0007.html)；`self_cell < 1.0.2`（2023 年 11 月披露，`GHSA-48m6-wm5p-rr6h`）允许把含 trait object 生命周期的不变依赖误标为 `covariant` 引发 UB [[29]](https://rustsec.org/advisories/RUSTSEC-2023-0070.html)。
- **根因**：`cell-project` 宏写错成 `field as *const _`（协变）而非 `*mut _`（不变），放松了 `&Cell<T>` 的不变性；`qcell` 未在库内将身份标记 `Q` 强制置不变，令含生命周期的协变标记可缩短配对；`self_cell` 的协变探测宏漏判 `RefCell<Box<dyn fmt::Display + 'a>>` 一类 trait object 不变结构。
- **处置**：`cell-project 0.1.4` 改回 `*mut _`；`qcell 0.4.3` 在内部锁定 `Q` 不变；`self_cell 1.0.2`（及 `0.10.3`）重写协变检查宏。
- **遗留与教训**：内部可变性投影一律用 `*mut` 或叠加 `PhantomData<Cell<T>>`，品牌令牌一律内嵌 `PhantomData<fn(Q) -> Q>` 或 `PhantomData<Cell<&'id ()>>` 强制不变，并配 `compile_fail` 负测试。

### 5.3 【公开事故】`bumpalo` 漏绑分配器生命周期（`RUSTSEC-2022-0078`）与 `rusqlite` 闭包边界过松（`RUSTSEC-2021-0128`）

- **时间与症状**：`bumpalo`（`>= 1.1.0, < 3.11.1`，2022 年 1 月报告、`GHSA-f85w-wvc7-crwc`）的 `Vec::into_iter()` 在原 `Bump` 分配器释放后仍可迭代，引发 UAF [[30]](https://rustsec.org/advisories/RUSTSEC-2022-0078.html)。`rusqlite` `0.25.0–0.25.3` 与 `0.26.0–0.26.1`（2021 年 12 月报告，涵盖 `CVE-2021-45713` 至 `CVE-2021-45719`）在 `create_scalar_function`、`commit_hook`、`update_hook` 等 7 组回调注册接口中放行捕获栈引用的闭包，导致 SQLite 延迟回调访问已销毁栈帧 [[31]](https://rustsec.org/advisories/RUSTSEC-2021-0128.html)。
- **根因**：`bumpalo::collections::vec::Vec<'bump, T>::into_iter` 返回的 `IntoIter<T>` 丢掉了 `'bump` 生命周期参数，在函数边界切断与 arena 的 outlives 链；`rusqlite` 未对跨 C 连接存活的回调闭包施加 `'static`（或连接绑定）约束。
- **处置**：`bumpalo 3.11.1` 为 `IntoIter<'bump, T>` 补齐 `'bump`；`rusqlite 0.25.4` 与 `0.26.2` 收紧全部 7 组接口的闭包生命周期边界。
- **遗留与教训**：凡派生自外部 arena 或 C 句柄的视图、迭代器与延迟回调，签名需用显式生命周期或 `PhantomData<&'a ()>` 锁死依赖链。

### 5.4 【示意】只读切片游标错选 `*mut T` 与漏做 niche 优化的退化推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/02.py` 复算得出）。

某零拷贝协议解析器封装只读切片游标 `FrameCursor<'a, T>` 时，误用 `Option<*mut T>` 存储指针并配 `PhantomData<&'a ()>`，引发两重退化：其一，`*mut T` 使 `T` 沦为不变，调用方无法把 `FrameCursor<'a, &'static str>` 协变传入期望 `FrameCursor<'a, &'b str>` 的校验函数，被迫拷贝 `Vec<String>`；其二，1,000,000 条连接状态机各存 1 个 `Option<*mut T>`（无 niche，16 B/个）消耗 15.3 MiB，换成 `Option<NonNull<T>>`（8 B/个，内嵌 `*const T`）配 0 B `PhantomData<&'a T>` 后降至 7.6 MiB（净省 7.6 MiB，-50.0%），并恢复 `'a` 与 `T` 双协变。

![生命周期与 variance 报错排障四步决策树](assets/02-lifetimes-variance/fig-09.svg)

---

## 第 6 章 · Runbook：生命周期、variance 与高阶边界排障及静态门禁

- [ ] **拦截依赖树中已知 variance 与生命周期漏洞**：发版检查若检出 `self_cell < 1.0.2`（或 `0.10.x < 0.10.3`）、`qcell < 0.4.3`、`cell-project < 0.1.4`、`bumpalo < 3.11.1`、`rusqlite` 处于 `0.25.0–0.25.3`/`0.26.0–0.26.1`、`cve-rs` 或任意 RustSec 生命周期通告（阈值 = 0），阻断发布并升级。命令：`cargo audit --deny warnings && cargo tree -i bumpalo -i rusqlite -i qcell -i self_cell`。事故：`RUSTSEC-2020-0164` [[27]](https://rustsec.org/advisories/RUSTSEC-2020-0164.html)、`RUSTSEC-2022-0007` [[28]](https://rustsec.org/advisories/RUSTSEC-2022-0007.html)、`RUSTSEC-2023-0070` [[29]](https://rustsec.org/advisories/RUSTSEC-2023-0070.html)、`RUSTSEC-2022-0078` [[30]](https://rustsec.org/advisories/RUSTSEC-2022-0078.html)、`RUSTSEC-2021-0128` [[31]](https://rustsec.org/advisories/RUSTSEC-2021-0128.html)。
- [ ] **核查工具链覆盖 `#25860` 非高阶修复与 `use<..>`**：生产工具链低于 Rust 1.83（缺 PR `#129021`）或迁移 Edition 2024 却低于 Rust 1.87（缺 trait 内 `+ use<..>`）时列入升级门禁。命令：`rustc --version`。事故：`#25860` [[24]](https://github.com/rust-lang/rust/issues/25860)、PR `#129021` [[25]](https://github.com/rust-lang/rust/pull/129021)。
- [ ] **扫描全仓 `&'a mut &'a` 复用同一生命周期反模式**：非刻意永久锁定的签名若检出同生命周期嵌套可变借用（阈值 = 0），拆分为 `&'b mut &'a T`。命令：`rg -n "&'([a-z0-9_]+)\s+mut\s+&\'\1\b" src/`。机制：第 2.3 节 [[1]](https://doc.rust-lang.org/nomicon/subtyping.html)。
- [ ] **审计自定义 `unsafe` 容器里 `NonNull<T>` / `*const T` 写入路径**：含上述字段且对外暴露写入口的结构体，核验是否叠加 `PhantomData<Cell<T>>` 或 `PhantomData<&'a mut T>`（缺失阈值 = 0）。命令：`rg -n "NonNull<|\*const\s+" src/`。事故：`cell-project` [[27]](https://rustsec.org/advisories/RUSTSEC-2020-0164.html)、`non_null.rs` [[23]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ptr/non_null.rs)。
- [ ] **拦截输出无界生命周期穿透安全函数边界**：审计返回 `&'a` 或派生视图的函数，输出 `'a` 未关联任何输入引用或 `&self`（阈值 = 0）即补齐来源绑定。命令：`rg -n "fn\s+\w+<'\w+[^>]*>\([^&]*\)\s*->\s*&'" src/`。机制：第 1.3 节 [[4]](https://doc.rust-lang.org/nomicon/unbounded-lifetimes.html)、`bumpalo` [[30]](https://rustsec.org/advisories/RUSTSEC-2022-0078.html)。
- [ ] **阻断无谓 `where` 句把晚绑定降级为早绑定**：开启 `late_bound_lifetime_arguments` 与 `clippy::needless_lifetimes`（告警阈值 = 0），清理多余 `'a: 'a` 与可隐式推导的 `T: 'a`。命令：`cargo clippy --all-targets -- -D late_bound_lifetime_arguments -D clippy::needless_lifetimes`。机制：第 4.1 节 [[9]](https://rustc-dev-guide.rust-lang.org/early-late-parameters.html)。
- [ ] **排查闭包 `FnOnce is not general enough` 高阶推导失败**：局部闭包无法满足 `for<'a>` 时，用零开销辅助漏斗函数 `fn hrtb<F: Fn(&T) -> &U>(f: F) -> F` 注入 `expected_sig`，勿盲加 `'static`。命令：`cargo check --all-targets` 对照 `closure.rs` [[22]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_typeck/src/closure.rs)。
- [ ] **Edition 2024 迁移排查 RPIT 过捕获并补 `+ use<..>`**：切至 `edition = "2024"` 后若新增 `E0502`/`E0597`，先跑自动迁移再对非持有入参补 `+ use<'a>`（过捕获回归阈值 = 0）。命令：`cargo fix --edition && rg -n "->\s*impl\s+" src/`。机制：第 4.4 节 [[16]](https://rust-lang.github.io/rfcs/3498-lifetime-capture-rules-2024.html)[[18]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)。
- [ ] **为品牌令牌与自引用结构配 `compile_fail` 负测试**：依赖 variance 维系安全性的公共抽象在 doctest 或 `trybuild` 中验证协变缩短与提前 drop 均报错（负测试覆盖率 = 100%）。命令：`cargo test --doc && cargo test`。事故：`qcell` [[28]](https://rustsec.org/advisories/RUSTSEC-2022-0007.html)、`self_cell` [[29]](https://rustsec.org/advisories/RUSTSEC-2023-0070.html)。
- [ ] **用 Nightly `#[rustc_variance]` 与 Miri 复核底层指针容器**：定期在 Nightly 下核对核心结构的实际推导 variance 并跑 Miri 检出借用堆叠 UB（错误阈值 = 0）。命令：`cargo +nightly miri test`。机制：第 2.2 / 3.1 节 [[8]](https://rustc-dev-guide.rust-lang.org/variance.html)。
- [ ] **审计 FFI 延迟回调注册接口的闭包生命周期边界**：所有经 `extern "C"` 注册给 C 引擎延迟调用的闭包接口，核对是否带 `F: 'static` 或连接作用域绑定（遗漏阈值 = 0）。命令：`rg -n "extern\s+\"C\"" -A 15 src/`。事故：`rusqlite` [[31]](https://rustsec.org/advisories/RUSTSEC-2021-0128.html)。
- [ ] **核验高密度可选句柄 niche 优化与本地复算基线**：超 100,000 实例的游标/节点结构检查 `Option<NonNull<T>>` 保持 8 B（不退化为 16 B），并跑本地复算脚本对齐数据。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly check` 与 `python3 calc/02.py`。机制：第 3.2 / 5.4 节 [[23]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ptr/non_null.rs)。

---

## 延伸阅读

本书相邻篇目：

- [RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md)：词法作用域到 NLL 与两阶段借用。
- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：drop elaboration、drop flag 与析构展开顺序。
- [RS-04｜所有权与借用｜Edition：2015 / 2018 / 2021 / 2024 的兼容与跃迁](./04-edition-2015-2018-2021-2024.md)：Edition 2024 临时量作用域与 RPIT 捕获变化。
- [RS-09｜语言机制｜闭包、迭代器与零开销抽象](./09-closure-iterator-zero-cost.md)：闭包字段级拆分捕获与 `Fn*` 脱糖。
- [RS-15｜并发与同步｜Cell、RefCell、UnsafeCell 与内部可变性](./15-cell-unsafe-cell-interior-mut.md) 与 [RS-19｜内存与不安全｜裸指针、内存布局、MaybeUninit 与 Union](./19-unsafe-pointer-layout.md)：`UnsafeCell` 不变性、裸指针 provenance 与 niche 布局。
- [RS-20｜编译器与规格｜MIR、borrow checker 与 Polonius](./20-mir-borrow-checker.md)：MIR 区域求解与下一代流敏感借用检查器 Polonius。

兄弟书相关篇目：

- [Go 源码长卷 · GS-03 逃逸分析与栈堆决策](https://zyaochen.github.io/go-source-scroll/03-escape-analysis/)：对照 Go 借逃逸分析把悬垂指针托底至 GC 堆，而 Rust 借 region 与 variance 留在零运行期成本编译期。
- [SRE-Runtime · 23 C++ / Rust 原生服务 SRE](https://zyaochen.github.io/sre-runtime/23-cpp-rust-native-service-sre/)：从线上内存安全与零 GC 延迟视角回看编译期借用契约。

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
