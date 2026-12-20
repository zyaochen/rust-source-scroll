# RS-09｜语言机制｜闭包、迭代器与零开销抽象

> **一句话**：Rust 的「零开销抽象」源自编译期与标准库的四层协同——编译器将闭包展开为匿名窄结构、将 `for` 循环与适配器管道单态化内联，Rust 1.91.1 标准库再借 `try_fold` 内部迭代、`TrustedLen` 精确预分配与 `InPlaceIterable` 原地收集消去多余分支与堆分配。
>
> 🎯 **这篇文档解决什么问题**：
> - 同一段访问结构体单字段的 `move` 闭包，从 Edition 2018 升至 Edition 2021 后栈体积缩减 10.0×，但包裹裸指针的 `Send` 包装器却在升级后编译失败，或锁守卫提前析构；
> - 遍历 4 段拼接切片或 `BufReader::bytes()` 时，`for x in iter` 比 `.for_each()` 或块读取慢数倍乃至 20×；
> - `Vec<u64>` 经 `.into_iter().map(...).collect::<Vec<i64>>()` 在 Release 下零分配就地复写，换一个适配器或改成 `Box<dyn Fn>` 后吞吐退化 14.0× 并多出 19 次扩容；
> - 零 `unsafe` 业务代码在 Rust 1.53 及之前仅凭 `peek().clone().collect()` 即可触发堆越界写，或借 `Fuse` 协变强转命中 `intrinsics::unreachable()` 未定义行为。
>
> 使用方式：第 1 章剖析闭包三特征与 `upvar.rs` 捕获分析；第 2 章拆解 `for` 脱糖、适配器布局与 `try_fold` 内部迭代；第 3 章验证单态化、`TrustedLen` 与 `InPlaceIterable` 边界；第 4 章追踪模式匹配、`let-else`（Rust 1.65）与 `AsyncFn*`（Rust 1.85）演进；第 5 章复盘 `rust#85322`、`rust#85863/#85873`、`PR #72139/#116651` 公开案例与迁移推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **闭包展开为唯一匿名结构，捕获强度沿四级单调格推导**：`library/core/src/ops/function.rs`（Rust 1.91.1）以 `#[lang = "fn"]`/`fn_mut`/`fn_once` 定义 `Fn: FnMut: FnOnce` 继承链，经 `extern "rust-call"` 调用 [[15]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ops/function.rs)。`compiler/rustc_hir_typeck/src/upvar.rs` 沿 `ImmBorrow < UniqueImmBorrow < MutBorrow < ByValue` 格推导捕获；无捕获闭包占 0 B（ZST），可强转为 8 B 函数指针 [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_typeck/src/upvar.rs)。
- **Edition 2021 落地 RFC 2229 分离捕获，缩减体积同时可能改写析构序与 `Send`**：Rust 1.56 起，`enable_precise_capture(span)` 按路径粒度捕获字段，使 80 B 结构体单读 8 B 字段的 `move` 闭包从 80 B 压至 8 B（10.0×，-90.0%） [[6]](https://rust-lang.github.io/rfcs/2229-capture-disjoint-fields.html)[[11]](https://blog.rust-lang.org/2021/10/21/Rust-1.56.0/)。若影响析构顺序或 `Send`/`Sync` 派生，`cargo fix --edition` 会插入 `let _ = &a;` 哑绑定兜底 [[2]](https://doc.rust-lang.org/edition-guide/rust-2021/disjoint-capture-in-closures.html)。
- **`for` 脱糖为外部 `next()`，内部迭代 `try_fold()` 消去组合子逐项分支**：`lower_expr_for` 将 `for` 展开为 `IntoIterator::into_iter` 与 `loop { match Iterator::next(&mut iter) }` [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ast_lowering/src/expr.rs)。Rust 1.27 稳定 `try_fold` 后，4 段 `Chain` 遍历 1,000,000 元素可将状态检查从 4,000,000 次压至 1,000,004 次（-75.0%）；`Filter::count` 特化为无分支 `map(p as usize).sum()` [[9]](https://blog.rust-lang.org/2018/06/21/Rust-1.27/)[[19]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/adapters/filter.rs)。仅走 `next()` 的 `Read::bytes()` 在 `perf-book#69` 慢于手动块读 20×，PR `#116651` 将耗时从 320 ms 压至 140 ms（-56.2%，2.29×） [[26]](https://github.com/rust-lang/rust/pull/116651)。
- **零开销 `collect` 依托三级特化，动态擦除与特化漏洞划出双边界**：Rust Book 13.4 文本检索基准中迭代器链（19.23 ms）与手写 `for`（19.62 ms）仅差 -2.0% [[1]](https://doc.rust-lang.org/book/ch13-04-performance.html)。收集 1,000,000 个 `u64`（7.63 MiB）时，`TrustedLen` 将泛用回退的 19 次扩容与 8.00 MiB 重分配拷贝压至 1 次分配，`InPlaceIterable` 进一步实现 0 新分配与 7.63 MiB 峰值内存 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/traits/marker.rs)[[21]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/in_place_collect.rs)。反之，`Box<dyn Fn>` 阻断内联与 SIMD（10M 算例 35.0 ms vs 2.5 ms，慢 14.0×）；2021 年 `rust#85322` 与 `rust#85863/#85873` 也暴露出标准库特化在纯安全代码下被击穿的风险 [[22]](https://github.com/rust-lang/rust/issues/85322)[[23]](https://github.com/rust-lang/rust/issues/85863)。
- **`let-else`（Rust 1.65）以 MIR 先降级 `else(!)` 扁平化控制流并提早析构临时值**：RFC 3137 引入可反驳模式 `let` 绑定并要求 `else` 发散 [[7]](https://rust-lang.github.io/rfcs/3137-let-else.html)[[12]](https://blog.rust-lang.org/2022/11/03/Rust-1.65.0/)。`rustc_mir_build` 将 `else` 置于外层作用域且先释放初始化临时值，避免 `if let` 将临时 `MutexGuard` 延长至 `else` 分支。

沿着「结构、时序、成本、演进」四维，本篇落在语言机制层：剖析匿名闭包与 `Map`/`Filter`/`Fuse`/`FlattenCompat` 内存布局（结构），追踪 `for` 脱糖与 `next()`/`try_fold()` 推进路径（时序），以 `calc/09.py` 复算捕获字节、适配器体积、19 次扩容与 10M 调用模型（成本），串起 Rust 1.0 至 1.91.1 的演进脉络（阅读地图对照《Rust 语言圣经》[[3]](https://github.com/sunface/rust-course) 与 Rust Performance Book [[4]](https://nnethercote.github.io/perf-book/iterators.html)，细节均以 Rust 1.91.1 源码核实）。边界：NLL 归 [RS-01](./01-ownership-borrow-nll.md)，协变与 HRTB 归 [RS-02](./02-lifetimes-variance.md)，`Drop` 与 `CVE-2021-31162` 归 [RS-03](./03-drop-raii-destructors.md)，单态化与 vtable 归 [RS-08](./08-generics-monomorphization.md)，异步闭包与 `Pin` 归 [RS-10](./10-async-pin-await.md)，常量泛型归 [RS-20](./20-mir-borrow-checker.md)，Go 对照见 [GS-09](https://zyaochen.github.io/go-source-scroll/09-for-range-select/) 与 [GS-10](https://zyaochen.github.io/go-source-scroll/10-function-closure/)。

![Rust 闭包与迭代器十年演进：从全捕获到零开销](assets/09-closure-iterator-zero-cost/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何 `move` 闭包仍可实现 `Fn`；升 Edition 2021 为何让 `Send` 包装器报错 | `Fn`/`FnMut`/`FnOnce`、借用格、`upvar.rs` 分离捕获 | `rustc`、`-Zprint-type-sizes` |
| 第 2 章 | 为何 `for` 循环在 `Chain`/`Read::bytes` 慢于 `for_each`；`Fuse` 为何常零开销 | `lower_expr_for`、Niche 布局、`try_fold`、`Filter::count` | `cargo asm`、`cargo bench` |
| 第 3 章 | `collect::<Vec<_>>()` 如何零分配；换成 `Box<dyn Fn>` 为何慢一个量级 | 单态化内联、`TrustedLen`、`InPlaceIterable`、vtable 屏障 | `cargo-llvm-lines`、`perf` |
| 第 4 章 | `let-else` 为何比 `if let` 更早释锁；`impl Trait` 与 `AsyncFn*` 解决什么 | 不可反驳/可反驳模式、RFC 3137 MIR 降级、Rust 1.26/1.85/1.91 | `cargo clippy`、`--emit=mir` |
| 第 5 章 | 零 `unsafe` 业务如何触发标准库迭代器 UB；`try_fold` 嵌套为何拖慢编译 | `rust#85322`、`rust#85863/#85873`、`PR #72139/#116651` | `miri`、`cargo-llvm-lines` |
| 第 6 章 | 值班排查热循环退化、多余 `collect` 或迁移风险如何设门禁 | 12 项量化核查、静态检查与微基准基线 | `clippy`、`criterion`、`perf` |

---

## 第 1 章 · 闭包底层机制：`Fn` / `FnMut` / `FnOnce`、借用格与 Edition 2021 分离捕获

编译器在类型检查阶段为每个闭包字面量生成独立的匿名结构体：捕获的自由变量（upvar）直接成为结构体字段，调用语法糖由三个标准库语言项特征承载，全程无需堆分配与垃圾回收环境。

### 1.1 `Fn`、`FnMut`、`FnOnce` 继承链与匿名结构生成

在 Rust 1.91.1 的 `library/core/src/ops/function.rs` 中，三个特征以 `#[lang]` 挂接至编译器，`#[rustc_paren_sugar]` 提供 `Fn(A, B) -> R` 语法糖，底层统一经 `extern "rust-call"` 约定以实现 `Tuple` 的元组传参 [[15]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ops/function.rs)：

```rust
// library/core/src/ops/function.rs (Rust 1.91.1 节选)
#[lang = "fn_once"]
#[fundamental]
pub const trait FnOnce<Args: Tuple> {
    #[lang = "fn_once_output"]
    type Output;
    extern "rust-call" fn call_once(self, args: Args) -> Self::Output;
}

#[lang = "fn_mut"]
#[fundamental]
pub const trait FnMut<Args: Tuple>: FnOnce<Args> {
    extern "rust-call" fn call_mut(&mut self, args: Args) -> Self::Output;
}

#[lang = "fn"]
#[fundamental]
pub const trait Fn<Args: Tuple>: FnMut<Args> {
    extern "rust-call" fn call(&self, args: Args) -> Self::Output;
}
```

三者按接收者 `self` 分层：`FnOnce::call_once(self, ...)` 消费闭包所有权，全部闭包均实现；`FnMut::call_mut(&mut self, ...)` 允许调用期可变借用捕获字段；`Fn::call(&self, ...)` 仅允许不可变访问。由于 `Fn: FnMut: FnOnce` 形成超特征阶梯，同时标准库为 `&F`（`F: Fn`）提供三特征覆盖实现、为 `&mut F`（`F: FnMut`）提供 `FnMut`/`FnOnce` 实现，`Iterator::filter` 等适配器可将 `&mut self.predicate` 透传给 `self.iter.find(...)` 而无需转移闭包所有权。`#[fundamental]` 标注允许下游 crate（如 `regex`）依赖 `&str: !FnMut` 维系孤儿规则（见 [RS-07](./07-trait-coherence-orphan.md)）。

`move` 关键字只决定环境变量「如何进入」闭包结构体（按值移入 `ByValue`），而闭包实现哪个 `Fn*` 特征取决于闭包体「如何使用」字段。`let s = String::from("ok"); let f = move || s.len();` 虽持有 `String` 所有权，却仅读 `s.len()`，故仍自动实现 `Fn`、`FnMut` 与 `FnOnce`；只有闭包体移出或 `drop(s)` 时才退化为仅 `FnOnce`。无捕获闭包不含字段，大小为 0 B（ZST），需要时可静默强转为 8 B 函数指针 `fn(...) -> ...`。

### 1.2 `upvar.rs` 借用格与 `UniqueImmBorrow` 推导

`rustc` 在类型检查末尾经 `FnCtxt::closure_analyze`（`compiler/rustc_hir_typeck/src/upvar.rs`）分析每个闭包体 [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_typeck/src/upvar.rs)。模块按单调偏序格逐级抬升捕获强度：

```text
ty::ImmBorrow < ty::UniqueImmBorrow < ty::MutBorrow < ty::ByValue
```

所有访问到的外部路径 `Place` 初始均设为 `ImmBorrow`（`&T`），再按体中操作晋升：

1. **只读访问**：保持 `ImmBorrow`，闭包维持 `Fn`。
2. **经不可变绑定写入目标（`UniqueImmBorrow`）**：若外层为 `let r = &mut val;`（`r` 自身未标 `mut`），闭包体执行 `*r = 10;`。闭包未修改绑定 `r` 本身，但写 `*r` 需排除共享别名，编译器赋予 `r` 内部独占不可变借用 `UniqueImmBorrow`，闭包推导为 `FnMut`（同机制亦用于 `match` 守卫防止篡改待匹配枚举）。
3. **直接可变访问**：如 `x.push(1)` 或 `&mut x`，抬升为 `MutBorrow`，对应 `FnMut`。
4. **消费所有权**：如 `drop(x)` 或移出非 `Copy` 局部，抬升为 `ByValue`，`process_collected_capture_information` 将 `closure_kind` 设为 `FnOnce`。

在生成最小捕获集前，`upvar.rs` 执行三道截断：`restrict_capture_precision` 在遇到数组 `Index`/`Subslice` 投影或 `unsafe` 裸指针/联合体解引用时截断回安全上层路径；`truncate_capture_for_optimization` 在共享引用 `&T` 之后截断回 `&T` 本身，防止把单个指针拆成多份字段指针撑大闭包；`restrict_precision_for_drop_types` 结合 `move` 语义处理带 `Drop` 字段的截断。

![upvar 借用格跃迁与 Fn / FnMut / FnOnce 推导](assets/09-closure-iterator-zero-cost/fig-03.svg)

### 1.3 RFC 2229 与 Edition 2021 分离字段捕获：体积与借用域对照

Rust 2015 与 2018 按根变量粒度捕获：闭包内写 `self.filter.allowed(i)` 会捕获整个 `&self`，导致 `self.list.retain(|i| self.filter.allowed(i))` 触发借用冲突。2017 年提出的 RFC 2229（`#53488`）不改 borrow checker，仅在 `upvar` 与 MIR 降级层将捕获收窄为最小路径 `CapturedPlace`（`compiler/rustc_middle/src/ty/closure.rs`） [[6]](https://rust-lang.github.io/rfcs/2229-capture-disjoint-fields.html)，随 Rust 1.56（2021 年 10 月）进入 Edition 2021 [[11]](https://blog.rust-lang.org/2021/10/21/Rust-1.56.0/)。Rust 1.91.1 `upvar.rs` 第 2590 行以 `fn enable_precise_capture(span: Span) -> bool { span.at_least_rust_2021() }` 按闭包 Span 所在 Edition 开关此特性，保证跨 Edition 宏展开行为不变。

按 `calc/09.py` 复算 80 B 结构体 `struct Record { id: u64, payload: [u8; 64], tag: u32, flags: u8 }`（64 位 `#[repr(Rust)]` 对齐 8 B）在各类闭包中的栈/堆占用：

| 闭包形态 | 栈占用 | 堆占用 | 总占用 | 捕获字段与借用影响 |
|---|---:|---:|---:|---|
| 无捕获闭包 `\|x: u64\| x + 1` | 0 B | 0 B | 0 B | ZST，可强转为 8 B 函数指针 |
| 函数指针 `fn(u64) -> u64` | 8 B | 0 B | 8 B | 1 个代码指针，间接调用 |
| Edition 2018 `\|\| r.id + 1` | 8 B | 0 B | 8 B | 捕获 `&Record`，锁死全部 80 B（阻塞 `&mut r.payload`） |
| Edition 2021 `\|\| r.id + 1` | 8 B | 0 B | 8 B | 仅捕获 `&r.id`，`payload`（64 B）与 `tag`（4 B）保持可 `&mut` |
| Edition 2018 `move \|\| r.id + 1` | 80 B | 0 B | 80 B | 整结构体 80 B 移入闭包 |
| Edition 2021 `move \|\| r.id + 1` | 8 B | 0 B | 8 B | 仅移入 `r.id`（8 B），缩减 10.0×（-90.0%） |
| `Box<dyn Fn(u64) -> u64>`（单字段 move） | 16 B | 8 B | 24 B | 16 B 胖指针（数据 + vtable）+ 8 B 堆环境 |
| `Box<dyn Fn(u64) -> u64>`（2018 整 move） | 16 B | 80 B | 96 B | 16 B 胖指针 + 80 B 堆环境 |

![闭包捕获布局：Edition 2018 整捕获 vs 2021 分离捕获](assets/09-closure-iterator-zero-cost/fig-02.svg)

因闭包的 `Clone`/`Send`/`Sync` 自动派生及析构顺序取决于实际捕获集合，Edition 2021 配套了 `rust_2021_incompatible_closure_captures` 迁移 lint：`cargo fix --edition` 检出析构序或特征实现变化时，会在闭包首部自动插入 `let _ = &a;` 哑绑定强行维持整变量捕获 [[2]](https://doc.rust-lang.org/edition-guide/rust-2021/disjoint-capture-in-closures.html)（完整推演见第 5.4 节）。

---

## 第 2 章 · 迭代器内部形态：`for` 脱糖、适配器布局与 `try_fold` 内部迭代

`Iterator` 特征只需实现 `type Item` 与 `fn next(&mut self) -> Option<Self::Item>`，其余七十余个组合子与消费方法全部基于默认实现展开。要看透同类遍历在微基准里相差数倍的原因，需拆开 `for` 循环脱糖与标准库双轨推进机制。

### 2.1 `for` 循环脱糖：从语法糖到 `IntoIterator` + `loop/match`

`for pat in expr { body }` 在 AST → HIR 阶段由 `compiler/rustc_ast_lowering/src/expr.rs` 的 `lower_expr_for` 展开 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ast_lowering/src/expr.rs)：

```rust
// compiler/rustc_ast_lowering/src/expr.rs::lower_expr_for (Rust 1.91.1 语义等价)
match ::core::iter::IntoIterator::into_iter(expr) {
    mut iter => loop {
        match ::core::iter::Iterator::next(&mut iter) {
            ::core::option::Option::None => break,
            ::core::option::Option::Some(pat) => { body }
        }
    },
}
```

脱糖暴露出两项关键约束：
- **审视表达式临时值贯穿整个循环**：`into_iter(expr)` 中的临时 `MutexGuard` 位于外层 `match` 审视表达式内，析构点推迟至整个 `for` 退出之后。
- **固定走外部迭代（external iteration）**：`for` 循环每处理一个元素都交还控制权，通过 `Iterator::next(&mut iter)` 拉取单个 `Option<Item>`。对 `slice::Iter` 而言 `next()` 仅是一次指针比较与自增，易被内联展平；但面对 `Chain`、`Flatten`、`BTreeMap::Iter` 或 `BufReader::bytes()` 这类多态状态机，每次 `next()` 都要重进外层分支判断当前阶段。

Rust 1.91.1 的 `lower_expr_for` 已内置 Nightly `ForLoopKind::ForAwait` 分支，生成 `unsafe { Pin::new_unchecked(&mut iter) }` 并下发 `poll_next`（异步流归 [RS-10](./10-async-pin-await.md) 与 [RS-12](./12-pin-project-self-referential.md)）。

### 2.2 外部迭代 `next()` vs 内部迭代 `try_fold()`：控制流反转与分支消除

Rust 1.27（2018 年 6 月）稳定 `Iterator::try_fold` 与 `Iterator::try_for_each` [[9]](https://blog.rust-lang.org/2018/06/21/Rust-1.27/)，在拉取式 `next()` 之外补齐了推送式内部迭代（internal iteration）。对照 Rust 1.91.1 `library/core/src/iter/adapters/chain.rs` 的双轨实现：

```rust
// library/core/src/iter/adapters/chain.rs (Rust 1.91.1 节选)
fn next(&mut self) -> Option<A::Item> {
    and_then_or_clear(&mut self.a, Iterator::next).or_else(|| self.b.as_mut()?.next())
}

fn try_fold<Acc, F, R>(&mut self, mut acc: Acc, mut f: F) -> R
where Self: Sized, F: FnMut(Acc, Self::Item) -> R, R: Try<Output = Acc> {
    if let Some(ref mut a) = self.a {
        acc = a.try_fold(acc, &mut f)?;
        self.a = None;
    }
    if let Some(ref mut b) = self.b {
        acc = b.try_fold(acc, f)?;
    }
    try { acc }
}
```

`Chain::next()` 对每个元素都反复检验 `self.a` 是否为空；`Chain::try_fold()` 则把累加闭包 `f` 直接推入底层子迭代器，每段切片只在段首查 1 次 `Option`，随后在紧凑指针循环内直调 `f(acc, x)`，仅在返回 `ControlFlow::Break`/`Err`/`None` 时短路退出。`for_each`、`try_for_each`、`all`、`any`、`find`、`position` 与 `Vec::extend` 均由 `try_fold`/`fold` 驱动。

按 `calc/09.py` 复算 4 段拼接切片 `s1.iter().chain(s2).chain(s3).chain(s4)`（共 $`N = 1{,}000{,}000`$ 项、$`K = 4`$ 段）的状态检查量：
- **外部迭代 `for x in chain`**：每项穿过 $`K - 1 = 3`$ 层 `Chain::next` 判空与 1 次切片边界比较，合计 4,000,000 次检查；
- **内部迭代 `for_each` / `try_fold`**：仅段首检查 $`K = 4`$ 次 `Option`，底层切片内每项 1 次尾指针比较，合计 1,000,004 次检查，削减 75.0%。

![外部迭代 next() 逐项判空 vs 内部迭代 try_fold()](assets/09-closure-iterator-zero-cost/fig-04.svg)

`library/core/src/iter/adapters/filter.rs`（Rust 1.91.1）还单独覆写了 `Filter::count()` [[19]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/adapters/filter.rs)：

```rust
// library/core/src/iter/adapters/filter.rs (Rust 1.91.1 第 135–142 行)
#[inline]
fn count(self) -> usize {
    #[inline]
    fn to_usize<T>(mut predicate: impl FnMut(&T) -> bool) -> impl FnMut(T) -> usize {
        move |x| predicate(&x) as usize
    }
    self.iter.map(to_usize(self.predicate)).sum()
}
```

当谓词真假难以预测时，常规条件分支易触发处理器分支误预测惩罚；改写为 `predicate(&x) as usize` 累加后，LLVM 直接生成无分支 `cmp` + `setcc` + `add` 或 SIMD 掩码计数并精简 IR。与此同时，2020 年 5 月 `PR #72139` 表明内部迭代亦非毫无编译成本：此前默认 `Iterator::fold` 借包装 `Ok(...)` 转发给 `try_fold`，制造了大量冗余 `Result` IR，改回独立 `while let Some(x) = self.next()` 循环后多个 `rustc` 编译基准提速最高 2.0% [[25]](https://github.com/rust-lang/rust/pull/72139)（现仍保留于 Rust 1.91.1 `iterator.rs` 第 2595 行）。

### 2.3 适配器状态机布局：`Map`、`Filter`、`Fuse`、`Chain` 与 `FlattenCompat`

适配器链在运行时是层层嵌套的值类型结构体，其栈体积取决于闭包是否为 ZST 以及底层类型是否具备 `NonNull` 空位（niche）：
- `Map<I, F>` 与 `Filter<I, P>` 仅持 `{ iter, f/predicate }`；
- `Fuse<I>` 持 `{ iter: Option<I> }`，首次 `None` 后置空以锁死耗尽态 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/adapters/fuse.rs)；Rust 1.26 引入 `FusedIterator` 后由私有 `FuseImpl` 对已知熔断类型做特化；
- `Chain<A, B>` 直接内嵌 `{ a: Option<A>, b: Option<B> }` 而避开 `Fuse`，防止嵌套链反复降入已耗尽前段并减轻编译负担；
- `Flatten<I>`（Rust 1.29 稳定 [[10]](https://blog.rust-lang.org/2018/09/13/Rust-1.29/)）与 `FlatMap` 共用 `FlattenCompat<I, U>`：`{ iter: Fuse<I>, frontiter: Option<U>, backiter: Option<U> }`，前后双槽支撑 `DoubleEndedIterator`。

由 `calc/09.py` 复算 64 位 Rust 1.91.1 下各迭代器的精确 `#[repr(Rust)]` 字节布局：

| 迭代器类型（64 位 Rust 1.91.1） | 结构体大小 | Niche 空位优化 | 布局说明 |
|---|---:|---|---|
| `slice::Iter<'_, u64>` | 16 B | 是（`NonNull`） | `ptr: NonNull<u64>`（8 B）+ `end_or_len`（8 B） |
| `Map<slice::Iter<'_, u64>, ZST>` | 16 B | 是 | 无捕获闭包 0 B，零增量 |
| `Map<slice::Iter<'_, u64>, fn(u64) -> u64>` | 24 B | 是 | 函数指针增加 8 B，且阻断内联 |
| `Filter<Map<slice::Iter<'_, u64>, ZST>, ZST>` | 16 B | 是 | 多层 ZST 管道仍维持 16 B（两寄存器） |
| `Fuse<slice::Iter<'_, u64>>` | 16 B | 是（0 B tag） | `Option` 借 `NonNull == 0` 编码 `None` |
| `Fuse<Range<usize>>` | 24 B | 否（+8 B tag） | `Range<usize>` 无空位，判别字加填充占 +8 B |
| `Chain<slice::Iter, slice::Iter>` | 32 B | 是 | 两份 16 B `Option<slice::Iter>` |
| `FlattenCompat<slice::Iter<&[u64]>, slice::Iter<u64>>` | 48 B | 是 | `Fuse<outer>` + `frontiter` + `backiter` 各 16 B |
| `vec::IntoIter<u64>` | 32 B | 是（`NonNull`） | `buf` + `cap` + `ptr` + `end` 四指针字 |

![迭代器适配器状态机剖面：Niche 优化与 16–48 B 布局](assets/09-closure-iterator-zero-cost/fig-05.svg)

多层 ZST 切片管道仍只占 16 B，可整块驻留两个 64 位寄存器；但只要将闭包强转为 `fn` 函数指针或对无空位的 `Range<usize>` 套 `Fuse`，体积便增加 8 B，叠入 `FlattenCompat` 更会扩至 48 B 抬高寄存器溢写概率。

---

## 第 3 章 · 零开销抽象的证明与边界：单态化、`TrustedLen` 与原地收集

Bjarne Stroustrup 在 2012 年阐述零开销原则：未用的特性零代价，已用的特性手写底层代码也难以更快 [[1]](https://doc.rust-lang.org/book/ch13-04-performance.html)。Rust 在闭包与迭代器上兑现这一承诺，依赖编译期单态化与标准库特化四道环节的咬合。

### 3.1 单态化、边界检查消除与基准证据

泛型消费者接收具体嵌套类型 `Filter<Map<slice::Iter<'_, u64>, C1>, C2>` 后，`rustc` 为该类型单态化出专属代码（见 [RS-08](./08-generics-monomorphization.md)）。因适配器方法普遍标注 `#[inline]`，LLVM 优化管线连续完成四步消解：
1. **标量替换（SROA）**：将 16 B 适配器拆为 `ptr`/`end` 两寄存器，抹除匿名闭包结构。
2. **跨层内联**：将 `Filter::try_fold`、`Map::try_fold` 与闭包体融合进单一循环块。
3. **越界检查消除（BCE）**：手写 `for i in 0..s.len() { acc += s[i]; }` 在复杂索引下易残留 panic 边界分支，而 `slice::Iter` 以首尾指针不变量推进，天然零越界检查。
4. **循环展开与 SIMD 向量化**：无函数调用与 panic 边的紧凑循环可直接打包为 SSE2/AVX2/NEON 向量指令，`(1..=100).sum()` 等纯计算甚至常量折叠为立即数。

《The Rust Programming Language》第 13.4 节在 *The Adventures of Sherlock Holmes* 全文搜索 `"the"` 的公开微基准（`calc/09.py` 折算）给出直接对照 [[1]](https://doc.rust-lang.org/book/ch13-04-performance.html)：
- `bench_search_for`：19,620,300 ns/iter（±915,700 ns），即 19.62 ms/iter；
- `bench_search_iter`：19,234,900 ns/iter（±657,200 ns），即 19.23 ms/iter；
- 差值 -385,400 ns（-2.0%）位于测量方差内，证实静态单态化迭代器链不引入额外运行开销。

### 3.2 `Vec::from_iter` 三级特化：`TrustedLen` 与 `InPlaceIterable` 零分配收集

若 `.collect::<Vec<_>>()` 反复触发堆扩容与拷贝，内联红利会被立刻抵消。Rust 1.91.1 `library/alloc/src/vec/` 以 `SpecFromIter` 与 `SpecFromIterNested` 两张私有特化网划分四条收集路径 [[21]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/in_place_collect.rs)：

1. **泛用回退**：面对 `size_hint() = (0, Some(upper))` 这类无下界保证的迭代器（如 `Filter`），首元素按 `RawVec::MIN_NON_ZERO_CAP`（`raw_vec/mod.rs` 对 8 B `u64` 取 4）分配，随后在 `spec_extend` 中倍增扩容。
2. **`TrustedLen` 精确预分配**：`library/core/src/iter/traits/marker.rs` 定义 `pub unsafe trait TrustedLen: Iterator {}` [[18]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/traits/marker.rs)，以 `unsafe` 契约担保产出数量严格匹配 `size_hint()`（超 `usize::MAX` 时上界为 `None`）。`SpecFromIterNested` 对 `I: TrustedLen` 直接 `Vec::with_capacity(upper)` 一次分配并省去逐项容量判定。`Skip<I>` 因饱和减法无法精确还原上界而不实现 `TrustedLen`。
3. **`vec::IntoIter` 直接复原**：输入为 `vec::IntoIter<T>` 且未推进或 `len >= cap / 2` 时，直接 `ptr::copy` 移至槽首并 `Vec::from_parts` 原样返回，$`O(1)`$ 零分配。
4. **`InPlaceIterable` 原地管道收集**：位于 `library/alloc/src/vec/in_place_collect.rs` [[21]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/in_place_collect.rs)。当管道源头为 `Vec`/`Box<[T]>`/`BinaryHeap`（`SourceIter`）、中间适配器实现 `InPlaceIterable`（每产出一项至少消费足额源字节），且对齐满足 `align_of::<T>() >= align_of::<U>()` 时，标准库以裸指针在同一堆块上边读 `T` 边回写 `U`。若叠加 `TrustedRandomAccessNoCoerce` 且无 `Drop`（如 `Vec<usize>` 经 `.into_iter().map(|u| u as isize).collect::<Vec<isize>>()`），LLVM 在 `opt-level >= 2` 下可把循环整体消解为 $`O(1)`$ 指针转换。

按 `calc/09.py` 复算收集 $`N = 1{,}000{,}000`$ 个 `u64`（纯载荷 7.63 MiB）在三条路径上的分配与内存峰值：

| `collect::<Vec<_>>()` 路径 | 堆分配次数 | 最终容量 | 重分配拷贝量 | 尾部富余率 | `Vec<u64> -> Vec<i64>` 峰值内存 |
|---|---:|---:|---:|---:|---:|
| 泛用回退（`size_hint=(0, _)`） | 19 次 | 1,048,576（8.00 MiB） | 1,048,572 项（8.00 MiB） | +4.9% | 15.63 MiB |
| `TrustedLen` 特化 | 1 次 | 1,000,000（7.63 MiB） | 0 项（0.00 MiB） | 0.0% | 15.26 MiB |
| `InPlaceIterable` 原地收集 | 0 次 | 1,000,000（7.63 MiB） | 0 项（0.00 MiB） | 0.0% | 7.63 MiB |

![Vec::from_iter 特化派发：从 19 次扩容压到 0 分配](assets/09-closure-iterator-zero-cost/fig-06.svg)

原地收集在 panic 展开时依赖 `InPlaceDrop` 守卫析构已写入的 `U`、`forget_allocation_drop_remaining()` 析构未读完的 `T`，并用 `InPlaceDstDataSrcBufDrop` 防二次 panic 双释放（早年 Rust 1.48–1.51 `Vec::from_iter` 析构序缺陷 `CVE-2021-31162` 见 [RS-03](./03-drop-raii-destructors.md) 第 5.1 节）。

### 3.3 零开销失效的四道悬崖：`dyn Fn`、跨 Crate 内联、多余 `collect` 与 `chunks`

四类常见工程写法会直接打破零开销假设：
1. **动态擦除 `Box<dyn Fn>` / `&mut dyn Iterator`**：Trait Object 的 16 B 胖指针与 vtable 间接跳转阻断内联与向量化。按 `calc/09.py` 对 10,000,000 次两步算术闭包 `|x| x.wrapping_mul(3).wrapping_add(1)` 的示意模型：单态化 + 4 路 SIMD（0.25 ns/op）耗时 2.5 ms，标量内联（0.80 ns/op）耗时 8.0 ms，`Box<dyn Fn>`（3.50 ns/op）则升至 35.0 ms，分别慢 14.0× 与 4.4×。
2. **跨 Crate 缺失 `#[inline]`**：非泛型函数在未开 Fat LTO 时不向调用方 crate 导出 MIR [[5]](https://nnethercote.github.io/perf-book/inlining.html)，热循环将跨 crate 函数直接传入 `.map()` 会打断内联链。
3. **多余中间 `.collect::<Vec<_>>()` 与 `chunks()`**：The Rust Performance Book 指出，若集合仅用于下一轮迭代，优先返回 `impl Iterator` 或使用 `.extend()` 复写既有缓冲；热路径中 `filter_map` 常快于 `filter().map()`；固定步长切片遍历选用 `chunks_exact()` + `remainder()` 可消去每块余长检查；遍历整型小 `Copy` 类型用 `.iter().copied()` 按值传递更利寄存器分配 [[4]](https://nnethercote.github.io/perf-book/iterators.html)。
4. **单态化编译与 I-Cache 膨胀**：复杂组合子链的过度泛型化会拉长编译时间（第 5.3 节 `PR #72139`），冷路径主动用 `&dyn Fn` 收拢代码体积更划算。

![循环、迭代器链、dyn Fn 与 let-else 横向对照](assets/09-closure-iterator-zero-cost/fig-07.svg)

---

## 第 4 章 · 模式匹配与控制流演进：不可反驳模式、`let-else` 与异步闭包边界

`impl Trait`（Rust 1.26）、`let-else`（Rust 1.65）与 `AsyncFn*`（Rust 1.85）三次语言演进，分别补齐了匿名返回类型、早退模式解包与异步环境借用三块短板。

### 4.1 不可反驳模式、可反驳模式与 `let-else`（RFC 3137 / Rust 1.65）

Rust 将模式分为两类：不可反驳模式（irrefutable pattern）静态保证匹配成功，用于 `let (a, b) = pair;`、`for (idx, val) in ...` 与闭包参数；可反驳模式（refutable pattern）允许匹配失败，如 `Some(x)` 或 `Ok(v)`，在 Rust 1.64 前仅限 `if let`、`while let` 与 `match`。

迭代器循环与解析代码因此常陷入深层嵌套或冗长 `match`。2021 年 5 月提出的 RFC 3137（`#87335`，重塑自 2015 年 `#1303`）于 Rust 1.65（2022 年 11 月）稳定 `let-else` 语句 [[7]](https://rust-lang.github.io/rfcs/3137-let-else.html)[[12]](https://blog.rust-lang.org/2022/11/03/Rust-1.65.0/)：

```rust
let Some(record) = iter.next() else {
    break; // else 块发散，类型为 `!`
};
```

RFC 3137 设下三条边界：`else` 块类型须为发散类型 `!`（`return`/`break`/`continue`/`panic!`/`loop {}`）；误用不可反驳模式触发 `irrefutable_let_patterns` 警告；初始化表达式宏展开前不得以 `}` 结尾（需加括号）且顶层禁放裸 `&&`/`||`，彻底消除语法歧义。

### 4.2 `let-else` 在 MIR 里的真实降级：为何比 `if let` 更早释放临时锁

核对 Rust 1.91.1 `compiler/rustc_mir_build/src/builder/block.rs` 第 161–218 行，可见 `let-else` 在 MIR 构建期拥有独立作用域排布：

```rust
// compiler/rustc_mir_build/src/builder/block.rs (Rust 1.91.1 精简注释)
// 先在外层作用域降级 `else` 块，分配类型为 `!` 的 dummy_place 并以 Unreachable 结尾
let dummy_place = this.temp(this.tcx.types.never, else_block_span);
let failure_entry = this.cfg.start_new_block();
let failure_block = this.ast_block(dummy_place, failure_entry, *else_block, ...).into_block();
this.cfg.terminate(failure_block, ..., TerminatorKind::Unreachable);
// 随后在独立 init_scope 中求值 initializer 并匹配 pattern；
// 失败路径离开 init_scope 释放全部临时值后才跳转至 failure_entry
```

这一排布带来直接的并发安全收益——临时值提前析构：

```rust
// 危险：if let 将临时 MutexGuard 延长至 else 块结束，二次加锁即死锁
if let Some(v) = map.lock().unwrap().get(&k).cloned() {
    process(v);
} else {
    map.lock().unwrap().insert(k, default_val());
}

// 安全：let-else 跳入 else 前已退出 init_scope，MutexGuard 提前释放
let Some(v) = map.lock().unwrap().get(&k).cloned() else {
    map.lock().unwrap().insert(k, default_val());
    return;
};
```

`let-else` 在运行期与 `match` 等价、零额外分支，同时把隐蔽的临时锁延长隐患在编译期清除。

### 4.3 `impl Trait`、`AsyncFn*` 与 Rust 1.91 迭代接口演进

三次版本迭代陆续打通了匿名闭包与迭代器在函数边界上的表达力：
1. **Rust 1.26（2018 年 5 月）稳定 `impl Trait`** [[8]](https://blog.rust-lang.org/2018/05/10/Rust-1.26/)：函数可直接返回 `impl Iterator<Item = U>` 或 `impl Fn(u64) -> u64` 存在类型，免去为隐藏匿名闭包类型而被迫包裹 `Box<dyn>` 的堆与虚表税。
2. **Rust 1.85（2025 年 2 月，Edition 2024）稳定异步闭包 `async || {}` 与 `AsyncFn` / `AsyncFnMut` / `AsyncFnOnce`** [[13]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)：此前 `|| async {}` 返回的 `Future` 无法借用闭包自身捕获字段；`AsyncFn*` 沿用 RFC 2229 分离捕获规则，允许异步回调安全借用捕获环境（协程状态机与 `Pin` 细节见 [RS-10](./10-async-pin-await.md)）。
3. **Rust 1.91（2025 年 10 月）稳定 `core::iter::chain`** [[14]](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/)：顶层自由函数 `core::iter::chain(a, b)` 与 `iter::zip`/`iter::once` 对齐，保持全部 `try_fold` 与 `TrustedLen` 特化畅通。

---

## 第 5 章 · 典型故障与公开事故：从迭代器特化越界到闭包迁移陷阱

当标准库依赖 `unsafe` 特化换取零分配与零分支，或外部迭代被误用在高频 I/O 边界时，纯安全代码也会触及健全性缺陷或数量级性能断层。

### 5.1 【公开事故】`Peekable` 实现 `InPlaceIterable` 引发纯安全堆越界写（2021-05，`rust#85322`）

- **时间与症状**：2021 年 5 月 15 日，`rust-lang/rust#85322` 上报 `P-critical` 级健全性缺陷（`I-unsound`、`regression-from-stable-to-stable`） [[22]](https://github.com/rust-lang/rust/issues/85322)。四行纯安全代码即触发堆越界写并击穿 `assert!(v.len() <= v.capacity())`（Miri 立即报 UB）：

```rust
let mut i = vec![1, 2, 3].into_iter().peekable();
i.peek();                              // 消费底层 IntoIter 首项并缓存在 Peekable 内
let v = i.clone().collect::<Vec<_>>(); // 原地收集多写 1 项越界
assert!(v.len() <= v.capacity());      // 失败：len == 3 > cap == 2
```

- **根因**：`InPlaceIterable` 契约要求每产出 1 项时底层 `vec::IntoIter` 至少已腾出 1 槽以供就地回写。`Peekable` 单独迭代满足该不变量，但它同时有状态且实现 `Clone`：`i.clone()` 调用底层 `vec::IntoIter::clone()` 时只为剩余未读元素分配容量为 2 的新缓冲，而克隆体仍携带着 1 个已缓存的 `peeked` 元素。随后 `.collect::<Vec<_>>()` 误信 `InPlaceIterable`，将 3 项写进容量 2 的堆块造成缓冲区溢出。
- **处置**：维护者 `@the8472` 提交 PR `#85340`（2021 年 5 月 19–20 日合入 `master` commit `df70463`，标定 Rust 1.54 里程碑并回溯稳定轨），移除 `Peekable` 的 `InPlaceIterable` 实现。Rust 1.91.1 `in_place_collect.rs` 第 103–108 行仍保留 `#85322` 警示说明 [[21]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/in_place_collect.rs)。
- **遗留与教训**：依赖跨结构体全局不变量的 `unsafe` 性能优化易被正交特征（如 `Clone`）从非局部路径击穿；自定义原地收集或状态迭代器需在 Miri 下覆盖「半途推进 + `clone()` + 收集」组合用例。

### 5.2 【公开事故】`Fuse` 与 `Zip` 协变强转击穿特化触发 `unreachable` UB（2021-05～07，`rust#85863` & `#85873`）

- **时间与症状**：2021 年 5 月 31 日，`@steffahn` 连续上报两起纯安全 Rust 健全性缺陷 `rust#85863`（`iter::Fuse`）与 `rust#85873`（`iter::Zip`） [[23]](https://github.com/rust-lang/rust/issues/85863)[[24]](https://github.com/rust-lang/rust/issues/85873)。利用携带高阶函数指针（HRTB `fn(&())` 与 `fn(&'static ())`）的泛型迭代器执行合法子类型强转后，无需任何 `unsafe` 即可落入 `core::intrinsics::unreachable()` 引发未定义行为。
- **根因**：`Fuse<T>` 与 `Zip<T, U>` 对泛型参数协变（见 [RS-02](./02-lifetimes-variance.md)），内部却凭 `min_specialization` 按 `FusedIterator` 与 `TrustedRandomAccess` 切换不兼容的状态机假定。用户可仅对子类型 `U = MyIter<fn(&'static ())>` 实现安全特征 `FusedIterator`，而不对超类型 `T = MyIter<fn(&())>` 实现：先以 `Fuse<T>` 调用 `.next()` 将内部 `self.iter` 置 `None`，再协变强转为 `Fuse<U>` 并再次调用 `.next()`，旧版特化分支假定 `FusedIterator` 下 `self.iter` 永非 `None`，直接调 `intrinsics::unreachable()` 触发 UB。`Zip<T, U>` 同理因 `vec::IntoIter` 的 `TrustedRandomAccess` 曾依赖用户可实现的 `Copy` 而被击穿。
- **处置**：针对 `#85863`，`@cuviper` 提交 PR `#86765`（2021 年 7 月 14 日合入），令 `Fuse` 的 `FusedIterator` 特化仍安全检查 `Option`；Rust 1.91.1 `fuse.rs` 第 18–21 行至今保留 `#85863` 注释 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/adapters/fuse.rs)。针对 `#85873`，`@steffahn` 提交 PR `#85874`（2021 年 7 月 29 日合入），移除依赖 `Copy` 的 `TrustedRandomAccess` 实现并引入不跨子类型强转的内部超特征 `TrustedRandomAccessNoCoerce`。
- **遗留与教训**：在特化机制完全稳定前，凡依赖特征实现切换底层不变量的协变容器，都面临 HRTB 子类型强转中途「换轨」风险。

![Peekable 克隆越界与 Fuse 协变强转双健全性事故时序](assets/09-closure-iterator-zero-cost/fig-08.svg)

### 5.3 【公开事故】`Iterator::fold` LLVM IR 膨胀与 `BufReader::bytes()` 外部迭代悬崖（2020-05 / 2023-10，`PR #72139` & `PR #116651`）

- **时间与症状**：Nicholas Nethercote 的两次公开剖析从编译与运行两面标出了迭代器边界。2020 年 5 月（`PR #72139`），`cargo-llvm-lines` 显示标准库 `Iterator::fold` 借转发 `try_fold` 制造了大量重复 LLVM IR，拖慢多组 `rustc` 编译基准 [[25]](https://github.com/rust-lang/rust/pull/72139)。2023 年 10 月（`perf-book#69` 与 `PR #116651`），对大文件逐字节求和实测显示 `BufReader::new(file).bytes()` 比 `fs::read()` 慢 10×、比手写小缓冲 `Read::read()` 循环慢 20×，甚至慢于带 UTF-8 校验的逐行读取 [[26]](https://github.com/rust-lang/rust/pull/116651)。
- **根因**：`PR #72139` 源于不必要的多层转发——`fold` 无需错误短路，却强包 `Result::Ok` 走 `try_fold` 把泛型闭包与 `Try` IR 放大至全生态。`PR #116651` 则是典型外部迭代陷阱：`std::io::Bytes<R>` 仅实现 `next()` 而缺 `try_fold()`，每读 1 字节都经 `Read::read(&mut [0u8; 1])` 走完 `BufReader` 边界检查与 `io::Result` 包装，调度税远超求和本身。
- **处置**：`PR #72139`（2020 年 5 月 20 日合入）将 `Iterator::fold` 改回独立 `while let Some(x) = self.next()`，在不损运行性能的前提下为多个 `rustc` 编译基准提速最高 2.0%。`PR #116651`（2023 年 10 月）重写 `Bytes::next` 内部读取路径，两轮提交将测试耗时从 320 ms 降至 215 ms（-32.8%），再压至 140 ms（-56.2%，2.29× 提速）；同时讨论明确指出，高频 I/O 解析仍宜按 `BufRead::fill_buf` + `consume` 以切片块推进而非逐字节迭代。
- **遗留与教训**：I/O 流处理以切片块为单位迭代；大型仓库定期运行 `cargo-llvm-lines` 监控泛型组合子单态化 IR 膨胀。

### 5.4 【示意】Edition 2018 升至 Edition 2021 闭包分离捕获双重迁移回归推演

以下为按机制构造的示意场景，数字与行为严格依据 RFC 2229、Rust Edition Guide 与 `calc/09.py` 推演 [[2]](https://doc.rust-lang.org/edition-guide/rust-2021/disjoint-capture-in-closures.html)[[6]](https://rust-lang.github.io/rfcs/2229-capture-disjoint-fields.html)。

某调度模块在未跑 `cargo fix --edition` 的情况下直接将 `Cargo.toml` 从 Edition 2018 改为 Edition 2021，随即暴露两类回归：

1. **`Send` 包装器丢失跨线程能力**：模块用 `struct SendHandle { raw: *mut Ctx, id: u64 }` 配 `unsafe impl Send for SendHandle {}` 封装 FFI 句柄，线程派生写为 `std::thread::spawn(move || unsafe { invoke_ffi(handle.raw) })`。Edition 2018 整捕获 `handle: SendHandle`（`Send`）；切到 Edition 2021 后分离捕获仅移走裸指针 `handle.raw: *mut Ctx`（`!Send`），直接触发编译错误。
2. **`Drop` 守卫提前析构导致无锁裸奔**：统计任务将 `MutexGuard` 与 80 B `Record` 打包为 `struct Guarded { _lock: MutexGuard<'a, ()>, rec: Record }`，回调为 `let task = move || read_id(guarded.rec.id);`。Edition 2018 将整个 `guarded` 移入 `task`，直到任务析构才解锁；Edition 2021 仅移走 8 B `guarded.rec.id`（体积缩至 1/10），而 `guarded._lock` 在当前函数块末尾便提前释放，若 `task` 入队延后执行即失去锁保护。

处置路径：升级前先执行 `cargo fix --edition`，依据 `rust_2021_incompatible_closure_captures` 在两处闭包首部显式补写 `let _ = &handle;` 或 `let _ = &guarded._lock;`，把隐式整捕获变为显式契约。

![闭包与迭代器选型三问：先定单态，再定推进与分配](assets/09-closure-iterator-zero-cost/fig-09.svg)

---

## 第 6 章 · Runbook：闭包与迭代器热路径排查、编译期门禁与性能核查清单

- [ ] **升级 Edition 2021/2024 前拦截闭包捕获回归**：存量 Rust 2018 仓升级前运行迁移检查，核验 `rust_2021_incompatible_closure_captures` 告警数为 0，并逐条复核自动补入的 `let _ = &x;` 是否涉及 `Drop` 守卫或 `Send` 包装器。命令：`cargo fix --edition --allow-dirty && rg -n "let _ = &" src/`。机制：第 1.3 / 5.4 节 [[2]](https://doc.rust-lang.org/edition-guide/rust-2021/disjoint-capture-in-closures.html)。
- [ ] **审计热循环中的 `Box<dyn Fn>` 与 `&mut dyn Iterator` 擦除点**：在 > 100k ops/s 路径上采样火焰图，若间接调用或 vtable 派发占比 > 5.0%，改为 `impl Fn` / `impl Iterator` 恢复内联与 SIMD。命令：`rg -n "dyn (Fn|FnMut|FnOnce|Iterator)" src/ && perf record -F 99 -g -- <bench_bin> && perf report --stdio | head -n 50`。机制：第 3.3 节 [[5]](https://nnethercote.github.io/perf-book/inlining.html)。
- [ ] **清理无意义的中间 `.collect::<Vec<_>>()` 与 `Read::bytes()` 逐字节迭代**：稳态流式管道中中间 `collect::<Vec<_>>()` 后立即 `.into_iter()` 数量阈值 = 0；大文件扫描避免 `BufReader::bytes()`，改用 `fill_buf()` + `consume()` 块推进。命令：`rg -n "\.collect::<Vec|\.bytes\(\)" src/`。事故：`PR #116651` [[26]](https://github.com/rust-lang/rust/pull/116651)、Rust Performance Book [[4]](https://nnethercote.github.io/perf-book/iterators.html)。
- [ ] **对重组合子管道优先使用内部迭代替代 `for` 循环**：在多层 `Chain`/`Flatten`/`Filter` 管道上，单轮元素量 > 100,000 且 `cargo bench` 显示外部 `for` 比 `for_each`/`fold` 慢 > 10.0% 时，改用 `.for_each()` / `.try_for_each()` / `.filter(p).count()`。命令：`rg -n "\.chain\(|\.flatten\(|\.flat_map\(" src/ && cargo bench`。机制：第 2.2 节 [[9]](https://blog.rust-lang.org/2018/06/21/Rust-1.27/)[[19]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/adapters/filter.rs)。
- [ ] **为自定义 `Iterator` 实现精确 `size_hint()` 或 `ExactSizeIterator`**：审计手写 `impl Iterator` 类型，若下游会 `.collect::<Vec<_>>()` 且缺少 `size_hint` 覆盖（默认 `(0, None)` 触发 19 次扩容），补齐估值并加单测核验 `lower <= actual <= upper`。命令：`rg -n "impl.*Iterator for" src/`。机制：第 3.2 节 [[4]](https://nnethercote.github.io/perf-book/iterators.html)。
- [ ] **核查 `Vec<T> -> Vec<U>` 变换是否命中原地收集特化**：百万级向量转换优先消费所有权 `vec.into_iter().map(...).collect()` 并确认 `size_of::<T>()` 与 `align_of::<T>()` 兼容目标 `U`，用 `cargo asm` 核实已消除 `alloc::alloc::alloc`。命令：`cargo asm --release <crate>::<fn_name> | rg "alloc|realloc"`。机制：第 3.2 节 [[21]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/in_place_collect.rs)。
- [ ] **排查深层迭代器单态化引起的 LLVM IR 与编译时长膨胀**：CI 构建时长较基线增长 > 15.0% 时扫描前 20 名泛型实例化大户，若单条 `try_fold`/`Map` 链占总 IR 行数 > 5.0%，在冷路径拆分边界函数或适度擦除类型。命令：`cargo llvm-lines --release | head -n 30`。事故：`PR #72139` [[25]](https://github.com/rust-lang/rust/pull/72139)。
- [ ] **检查适配器结构体与闭包捕获体积膨胀**：高频状态机迭代器若 `-Zprint-type-sizes` 显示因函数指针替代 ZST 闭包或无空位 `Fuse<Range>` 致单实例 > 64 B，改回泛型闭包或拆分状态。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release | rg "Map|Filter|Fuse|Flatten|closure"`。机制：第 1.3 / 2.3 节。
- [ ] **用 `let-else` 消除 `if let` 临时锁延长与深层嵌套**：CI 启用 Clippy 检查，审查全部 `if let ... = *.lock()`（阈值 = 0 处临时锁跨入 `else` 分支再加同锁），统一换为 `let-else` 或先绑定局部变量释锁。命令：`cargo clippy --all-targets -- -W clippy::manual_let_else && rg -n "if let.*lock\(" src/`。机制：第 4.1 / 4.2 节 [[7]](https://rust-lang.github.io/rfcs/3137-let-else.html)。
- [ ] **核查跨 Crate 热点回调与切片分块写法**：高频小函数跨 crate 传入 `.map()`/`.filter()` 且未开 Fat LTO 时确认标注 `#[inline]`；固定长度分块优先用 `chunks_exact()` + `remainder()` 替代 `chunks()`。命令：`rg -n "\.chunks\(" src/`。机制：第 3.3 节 [[4]](https://nnethercote.github.io/perf-book/iterators.html)[[5]](https://nnethercote.github.io/perf-book/inlining.html)。
- [ ] **在 Miri 下验证自定义迭代器与 `unsafe` 特化组合用例**：凡手写 `Iterator`、`Clone` 或 Nightly `TrustedLen`/指针迭代逻辑，测试集覆盖「推进部分元素 → `clone()` → 双向 `next_back()` → `collect()`」与 panic 展开，Miri 检出 UB 阈值 = 0。命令：`cargo +nightly miri test`。事故：`rust#85322` [[22]](https://github.com/rust-lang/rust/issues/85322)、`rust#85863` [[23]](https://github.com/rust-lang/rust/issues/85863)。
- [ ] **锁定工具链基线并复算热路径微基准**：确保编译工具链已越过 `rust#85322`/`#85863`/`#85873` 修复基线（Rust >= 1.55，推荐 1.91.1 稳定版），改动热点循环前后以 Criterion 核对纳秒耗时，本地算例复算跑 `python3 calc/09.py`。命令：`rustc --version && cargo bench`。

---

## 延伸阅读

本书相邻篇目：

- [RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md) 与 [RS-02｜所有权与借用｜生命周期、亚型与 variance 的编译期推理](./02-lifetimes-variance.md)：协变子类型强转与 HRTB 规则（`rust#85863` 的类型论根源）。
- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md) 与 [RS-04｜所有权与借用｜Edition：2015 / 2018 / 2021 / 2024 的兼容与跃迁](./04-edition-2015-2018-2021-2024.md)：`Vec::from_iter` 双释放（`CVE-2021-31162`）与跨 Edition 迁移机制。
- [RS-07｜类型与容器｜trait、coherence 与孤儿规则](./07-trait-coherence-orphan.md) 与 [RS-08｜类型与容器｜泛型、单态化与动态分派的代价](./08-generics-monomorphization.md)：`#[fundamental]`、单态化代码膨胀与 `dyn Trait` 虚表开销。
- [RS-10｜语言机制｜async/await、Future 与 Pin](./10-async-pin-await.md)：`AsyncFn*` 异步闭包与状态机自引用借用。

兄弟书相关篇目：

- [Go 源码长卷 · GS-09 for-range 与 select](https://zyaochen.github.io/go-source-scroll/09-for-range-select/) 与 [GS-10 函数与闭包](https://zyaochen.github.io/go-source-scroll/10-function-closure/)：对照 Go 1.23+ range-over-func 推送式迭代器与逃逸堆分配闭包环境的取舍。

---

## 参考文献

[1] Steve Klabnik, Carol Nichols, Chris Krycho. The Rust Programming Language, Chapter 13.4: Performance in Loops vs. Iterators (2025) [https://doc.rust-lang.org/book/ch13-04-performance.html](https://doc.rust-lang.org/book/ch13-04-performance.html)

[2] The Rust Project Developers. The Rust Edition Guide (Rust 2021): Disjoint capture in closures (2021) [https://doc.rust-lang.org/edition-guide/rust-2021/disjoint-capture-in-closures.html](https://doc.rust-lang.org/edition-guide/rust-2021/disjoint-capture-in-closures.html)

[3] sunface. 《Rust 语言圣经》（rust-course）函数式编程：闭包与迭代器 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[4] Nicholas Nethercote. The Rust Performance Book: Iterators (2025) [https://nnethercote.github.io/perf-book/iterators.html](https://nnethercote.github.io/perf-book/iterators.html)

[5] Nicholas Nethercote. The Rust Performance Book: Inlining (2025) [https://nnethercote.github.io/perf-book/inlining.html](https://nnethercote.github.io/perf-book/inlining.html)

[6] Troy Hinckley et al. Rust RFC 2229: Closures capture disjoint fields (2017) [https://rust-lang.github.io/rfcs/2229-capture-disjoint-fields.html](https://rust-lang.github.io/rfcs/2229-capture-disjoint-fields.html)

[7] Simon Sapin, Mara Bos et al. Rust RFC 3137: let-else statements (2021) [https://rust-lang.github.io/rfcs/3137-let-else.html](https://rust-lang.github.io/rfcs/3137-let-else.html)

[8] The Rust Core Team. Announcing Rust 1.26: impl Trait (2018) [https://blog.rust-lang.org/2018/05/10/Rust-1.26/](https://blog.rust-lang.org/2018/05/10/Rust-1.26/)

[9] The Rust Core Team. Announcing Rust 1.27: Iterator::try_fold and try_for_each (2018) [https://blog.rust-lang.org/2018/06/21/Rust-1.27/](https://blog.rust-lang.org/2018/06/21/Rust-1.27/)

[10] The Rust Core Team. Announcing Rust 1.29: Iterator::flatten (2018) [https://blog.rust-lang.org/2018/09/13/Rust-1.29/](https://blog.rust-lang.org/2018/09/13/Rust-1.29/)

[11] The Rust Release Team. Announcing Rust 1.56.0 and Rust 2021: Disjoint capture in closures (2021) [https://blog.rust-lang.org/2021/10/21/Rust-1.56.0/](https://blog.rust-lang.org/2021/10/21/Rust-1.56.0/)

[12] The Rust Release Team. Announcing Rust 1.65.0: let-else statements (2022) [https://blog.rust-lang.org/2022/11/03/Rust-1.65.0/](https://blog.rust-lang.org/2022/11/03/Rust-1.65.0/)

[13] The Rust Release Team. Announcing Rust 1.85.0 and Rust 2024: Async closures (2025) [https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)

[14] The Rust Release Team. Announcing Rust 1.91.0: core::iter::chain (2025) [https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/)

[15] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/ops/function.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ops/function.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ops/function.rs)

[16] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_hir_typeck/src/upvar.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_typeck/src/upvar.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_typeck/src/upvar.rs)

[17] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_ast_lowering/src/expr.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ast_lowering/src/expr.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ast_lowering/src/expr.rs)

[18] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/iter/traits/marker.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/traits/marker.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/traits/marker.rs)

[19] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/iter/adapters/filter.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/adapters/filter.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/adapters/filter.rs)

[20] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/iter/adapters/fuse.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/adapters/fuse.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/adapters/fuse.rs)

[21] The Rust Project Developers. Rust 1.91.1 Source: library/alloc/src/vec/in_place_collect.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/in_place_collect.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/in_place_collect.rs)

[22] rust-lang/rust. Issue #85322: The implementation of InPlaceIterable for Peekable is unsound (2021) [https://github.com/rust-lang/rust/issues/85322](https://github.com/rust-lang/rust/issues/85322)

[23] rust-lang/rust. Issue #85863: iter::Fuse is unsound with how specialization currently behaves around HRTB fn pointers (2021) [https://github.com/rust-lang/rust/issues/85863](https://github.com/rust-lang/rust/issues/85863)

[24] rust-lang/rust. Issue #85873: TrustedRandomAccess optimization for Zip containing vec::IntoIter is unsound with HRTB fn pointers (2021) [https://github.com/rust-lang/rust/issues/85873](https://github.com/rust-lang/rust/issues/85873)

[25] Nicholas Nethercote. rust-lang/rust Pull Request #72139: Make fold standalone (2020) [https://github.com/rust-lang/rust/pull/72139](https://github.com/rust-lang/rust/pull/72139)

[26] Nicholas Nethercote. rust-lang/rust Pull Request #116651: Speed up Read::bytes (2023) [https://github.com/rust-lang/rust/pull/116651](https://github.com/rust-lang/rust/pull/116651)

---

上一篇：[RS-08｜类型与容器｜泛型、单态化与动态分派的代价](./08-generics-monomorphization.md) · [目录](./README.md) · 下一篇：[RS-10｜语言机制｜async/await、Future 与 Pin](./10-async-pin-await.md)
