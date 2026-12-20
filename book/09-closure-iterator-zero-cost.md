# RS-09｜语言机制｜闭包、迭代器与零开销抽象

> **一句话**：Rust 的「零开销抽象」并非语法层面自动成立，而是编译器把闭包降级为匿名窄结构、将 `for` 循环与适配器管道单态化内联，并在 Rust 1.91.1 标准库里以 `try_fold` 内部迭代、`TrustedLen` 精确预分配与 `InPlaceIterable` 原地收集四层协同换来的确定性结果。
>
> 🎯 **这篇文档解决什么问题**：
> - 同一段访问结构体单字段的 `move` 闭包，从 Edition 2018 升到 Edition 2021 后栈体积缩减 10.0×，但某个包裹裸指针的 `Send` 结构体却在升级后直接编译失败，或锁的析构时机提前；
> - 同样是遍历 4 段拼接切片或 `BufReader::bytes()`，看似简洁的 `for x in iter` 比 `.for_each()` / 块读取慢数倍甚至 20×，把零开销预期砸穿；
> - 对 `Vec<u64>` 做 `.into_iter().map(...).collect::<Vec<i64>>()` 在 Release 下零分配且就地复写，换一个中间适配器或改成 `Box<dyn Fn>` 后吞吐立刻退化 14.0× 并多出 19 次堆扩容；
> - 零 `unsafe` 业务代码在 Rust 1.53 及之前仅凭 `peek().clone().collect()` 即可触发 `Vec` 堆越界写，或借 `Fuse` 协变强转直接命中 `intrinsics::unreachable()` 未定义行为。
>
> 使用方式：第 1 章剖析闭包三特征与 `upvar.rs` 捕获分析；第 2 章拆解 `for` 脱糖、适配器布局与 `try_fold` 内部迭代；第 3 章验证单态化、`TrustedLen` 与 `InPlaceIterable` 边界；第 4 章追踪模式匹配、`let-else`（Rust 1.65）与 `AsyncFn*`（Rust 1.85）演进；第 5 章复盘 `rust#85322`、`rust#85863/#85873`、`PR #72139/#116651` 公开案例与 Edition 2021 迁移推演。值班排查热点与编译门禁可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **闭包在编译期展开为唯一匿名结构，捕获强度沿四级单调格推导**：`library/core/src/ops/function.rs`（Rust 1.91.1）以 `#[lang = "fn"]` / `fn_mut` / `fn_once` 定义 `Fn: FnMut: FnOnce` 继承链，统一经 `extern "rust-call"` 调起 [[15]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ops/function.rs)。`compiler/rustc_hir_typeck/src/upvar.rs` 沿 `ImmBorrow < UniqueImmBorrow < MutBorrow < ByValue` 格推演捕获方式；无捕获闭包为 0 B 零大小类型（ZST），可强转为 8 B 函数指针 [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_typeck/src/upvar.rs)。
- **Edition 2021 落地 RFC 2229 分离字段捕获，缩小体积与借用域的同时改写析构序**：自 Rust 1.56（Edition 2021）起，`enable_precise_capture(span)` 按宏卫生跨度开启路径级捕获，对 80 B 结构体单读 8 B 字段的 `move` 闭包从 80 B 压至 8 B（10.0× 缩减，-90.0%）并放开其余字段可变借用 [[6]](https://rust-lang.github.io/rfcs/2229-capture-disjoint-fields.html)[[11]](https://blog.rust-lang.org/2021/10/21/Rust-1.56.0/)。代价是可能改变析构时机或令包裹裸指针的 `Send` 包装器在直接捕获内部字段后丢失 `Send`，迁移工具 `cargo fix --edition` 通过插入 `let _ = &a;` 哑绑定兜底 [[2]](https://doc.rust-lang.org/edition-guide/rust-2021/disjoint-capture-in-closures.html)。
- **外部迭代 `for` 循环脱糖为 `next()`，内部迭代 `try_fold()` 消除组合子逐元素分支**：`compiler/rustc_ast_lowering/src/expr.rs` 的 `lower_expr_for` 将 `for` 循环展开为 `IntoIterator::into_iter` 加 `loop { match Iterator::next(&mut iter) }` [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ast_lowering/src/expr.rs)。Rust 1.27 稳定 `Iterator::try_fold` 后，4 段 `Chain` 遍历 1,000,000 元素时内部迭代将外层状态检查从 4,000,000 次压至 1,000,004 次（-75.0%）；`Filter::count` 更在 Rust 1.91.1 中特化为无分支 `map(p as usize).sum()` [[9]](https://blog.rust-lang.org/2018/06/21/Rust-1.27/)[[19]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/adapters/filter.rs)。但 `Read::bytes()` 仅走外部 `next()` 在 `perf-book#69` 中仍比手动块读慢 20×，PR `#116651` 经两轮改写才把耗时从 320 ms 压至 140 ms（-56.2%，2.29×） [[26]](https://github.com/rust-lang/rust/pull/116651)。
- **零开销 `collect::<Vec<_>>()` 依赖三层内部特化，动态擦除与特化漏洞构成双边界**：单态化下 Rust Book 13.4 的 *Sherlock Holmes* 搜索基准中，迭代器链（19.23 ms）与手写 `for`（19.62 ms）相差仅 -2.0% [[1]](https://doc.rust-lang.org/book/ch13-04-performance.html)。收集 1,000,000 个 `u64`（7.63 MiB）时，`TrustedLen` 将泛用回退的 19 次扩容与 8.00 MiB 重分配拷贝压至 1 次分配，`InPlaceIterable` 进一步实现 0 新分配与 1.0× 峰值内存 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/traits/marker.rs)[[21]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/in_place_collect.rs)。反之，引入 `Box<dyn Fn>` 会阻断内联与 SIMD（10M 算例下 35.0 ms vs 2.5 ms，慢 14.0×）；而 2021 年 `rust#85322`（`Peekable`）与 `rust#85863/#85873`（`Fuse`/`Zip`）暴露出标准库特化在纯安全代码下被击穿的真实风险 [[22]](https://github.com/rust-lang/rust/issues/85322)[[23]](https://github.com/rust-lang/rust/issues/85863)。
- **`let-else`（Rust 1.65）以 MIR 先降级 `else(!)` 扁平化控制流并提早析构临时值**：RFC 3137 将可反驳模式引入 `let` 绑定，要求 `else` 分支返回发散类型 `!` [[7]](https://rust-lang.github.io/rfcs/3137-let-else.html)[[12]](https://blog.rust-lang.org/2022/11/03/Rust-1.65.0/)。`rustc_mir_build` 将 `else` 块置于外层作用域且先释放初始化表达式临时值，既消除右移嵌套，也规避 `if let` 将 `MutexGuard` 临时延长至 `else` 块的死锁隐患。

沿着「结构、时序、成本、演进」四维，本篇落在语言机制与编译期抽象层：解剖匿名闭包结构、`Map`/`Filter`/`Fuse`/`FlattenCompat` 内存布局与 `upvar` 推导格（结构），追踪 `for` 脱糖、外部 `next()` 与内部 `try_fold()` 推进路径（时序），用 `calc/09.py` 复算捕获体积、适配器字节、19 次扩容与 10M 调用模型（成本），并贯通 Rust 1.0 至 1.91.1 的 RFC 2229、RFC 3137、`impl Trait` 与 `AsyncFn*` 替换史（演进；阅读地图对照《Rust 语言圣经》[[3]](https://github.com/sunface/rust-course) 与 Rust Performance Book [[4]](https://nnethercote.github.io/perf-book/iterators.html)，细节均以 Rust 1.91.1 源码核实）。边界：借用检查与 NLL 归 [RS-01](./01-ownership-borrow-nll.md)，协变与 HRTB 归 [RS-02](./02-lifetimes-variance.md)，`Drop` 析构顺序与 `CVE-2021-31162` 归 [RS-03](./03-drop-raii-destructors.md)，单态化膨胀与 vtable 布局归 [RS-08](./08-generics-monomorphization.md)，异步闭包协程与 `Pin` 归 [RS-10](./10-async-pin-await.md)，常量泛型归 [RS-20](./20-mir-borrow-checker.md)，Go 闭包与 `for-range` 对照见《Go 源码长卷》[GS-09](https://zyaochen.github.io/go-source-scroll/09-for-range-select/) 与 [GS-10](https://zyaochen.github.io/go-source-scroll/10-function-closure/)。

![Rust 闭包与迭代器十年演进：从全捕获到零开销](assets/09-closure-iterator-zero-cost/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何 `move` 闭包仍可实现 `Fn`；升 Edition 2021 为何让 `Send` 包装器报错 | `Fn`/`FnMut`/`FnOnce`、借用格、`upvar.rs` 分离捕获与截断 | `rustc`、`-Zprint-type-sizes` |
| 第 2 章 | 为何 `for` 循环在 `Chain`/`Read::bytes` 上慢于 `for_each`；`Fuse` 为何常是 0 字节开销 | `lower_expr_for`、Niche 布局、`try_fold` 内部迭代、`Filter::count` | `cargo asm`、`cargo bench` |
| 第 3 章 | `collect::<Vec<_>>()` 如何做到零分配；为何换成 `Box<dyn Fn>` 性能掉一个量级 | 单态化内联、`TrustedLen`、`InPlaceIterable`、vtable 屏障 | `cargo-llvm-lines`、`perf` |
| 第 4 章 | `let-else` 为何比 `if let` 更不易延长锁临时值；`impl Trait` 与 `AsyncFn*` 解决什么 | 不可反驳/可反驳模式、RFC 3137 MIR 降级、Rust 1.26/1.85/1.91 | `cargo clippy`、`rustc --emit=mir` |
| 第 5 章 | 零 `unsafe` 业务如何踩到标准库迭代器 UB；`try_fold` 过度嵌套为何拖慢编译 | `rust#85322`、`rust#85863/#85873`、`PR #72139/#116651`、迁移推演 | `miri`、`cargo-llvm-lines` |
| 第 6 章 | 值班排查热循环退化、多余 `collect` 或 Edition 迁移风险怎么设门禁 | 12 项量化核查、静态检查与微基准基线 | `clippy`、`criterion`、`perf` |

---

## 第 1 章 · 闭包底层机制：`Fn` / `FnMut` / `FnOnce`、借用格与 Edition 2021 分离捕获

Rust 闭包不是带垃圾回收堆环境的统一函数对象，而是编译器在类型检查阶段为每个闭包字面量单独生成的唯一匿名结构体：捕获的自由变量（upvar）直接成为结构体字段，调用语法糖则由三个标准库语言项特征承载。

### 1.1 `Fn`、`FnMut`、`FnOnce` 继承链与匿名结构生成

在 Rust 1.91.1 的 `library/core/src/ops/function.rs` 中，三个调用特征通过 `#[lang]` 属性直接挂接至编译器，`#[rustc_paren_sugar]` 赋予其 `Fn(A, B) -> R` 圆括号语法糖，底层统一使用 `extern "rust-call"` 调用约定（参数打包为实现 `Tuple` 标记特征的元组） [[15]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ops/function.rs)：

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

三者的差异纯粹落在接收者 `self` 形态：`FnOnce::call_once(self, ...)` 消费闭包所有权，所有闭包均自动实现；`FnMut::call_mut(&mut self, ...)` 允许在调用期间可变借用捕获字段；`Fn::call(&self, ...)` 只允许不可变访问。由于 `Fn: FnMut: FnOnce` 构成严格超特征阶梯，任何满足 `Fn` 的闭包天然可用于要求 `FnMut` 或 `FnOnce` 的泛型约束；同时标准库为 `&F`（当 `F: Fn`）提供 `Fn`/`FnMut`/`FnOnce` 覆盖实现、为 `&mut F`（当 `F: FnMut`）提供 `FnMut`/`FnOnce` 实现，使 `Iterator::filter` 等适配器可把 `&mut self.predicate` 透传给 `self.iter.find(&mut self.predicate)` 而无需转移闭包所有权。源码中的 `#[fundamental]` 标注则允许下游 crate（如 `regex`）依赖 `&str: !FnMut` 维持孤儿规则一致性（参见 [RS-07](./07-trait-coherence-orphan.md)）。

一个高频误解是将 `move` 关键字等同于 `FnOnce`。`move` 只决定环境变量「如何进入」闭包匿名结构体（全部按值移入 `ByValue` 而非存引用），而闭包实现哪个 `Fn*` 特征取决于闭包体「如何使用」这些字段。若 `let s = String::from("ok"); let f = move || s.len();` 在调用体中仅读取 `s.len()` 而不消耗 `s`，编译器生成的结构体持有 `String` 所有权，却仍自动实现 `Fn`、`FnMut` 与 `FnOnce`——只有闭包体把 `s` 移出或显式 `drop(s)`，才退化为仅 `FnOnce`。

另一个重要细节是无捕获闭包的零成本强转：当闭包体未引用任何外层局部变量时，其匿名结构体不含字段，大小为 0 B（ZST）；在上下文需要函数指针 `fn(u64) -> u64` 时，编译器允许将其静默强转为 8 B 代码地址，而带捕获环境的闭包因需要额外传递环境指针无法强转为裸 `fn` 指针。

### 1.2 `upvar.rs` 借用格与 `UniqueImmBorrow` 推导

`rustc` 并非在词法扫描时草率决定捕获方式，而是在类型检查末尾调用 `FnCtxt::closure_analyze`（位于 `compiler/rustc_hir_typeck/src/upvar.rs`）遍历每个闭包体 [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_typeck/src/upvar.rs)。模块首部注释给出了捕获强度的偏序格：

```text
ty::ImmBorrow < ty::UniqueImmBorrow < ty::MutBorrow < ty::ByValue
```

初始假设每个被访问的外部路径（`Place`）都以最轻的 `ImmBorrow`（不可变借用 `&T`）捕获，随后按闭包体内的实际操作单调抬升：

1. **只读访问**：保持 `ImmBorrow`，闭包维持 `Fn`。
2. **经不可变绑定写入其指向目标（`UniqueImmBorrow`）**：若外层有 `let r = &mut val;`（注意 `r` 本身未标 `mut`，但类型是 `&mut T`），闭包体执行 `*r = 10;`。闭包并不修改绑定 `r` 本身，却要保证写入 `*r` 时不存在第二个共享别名。此时 `rustc` 赋予 `r` 一种只存在于编译器内部的 `UniqueImmBorrow`（独占不可变借用），对外表现为闭包需实现 `FnMut`——同一规则也作用于 `match` 守卫表达式，防止守卫期间通过可变引用篡改正在匹配的枚举变体。
3. **直接可变访问**：如 `x.push(1)` 或 `&mut x`，抬升至 `MutBorrow`，对应 `FnMut`。
4. **消费所有权**：如 `drop(x)` 或按值返回非 `Copy` 局部，抬升至 `ByValue`，在 `process_collected_capture_information` 中将 `closure_kind` 推升至 `FnOnce`。

在完成最小捕获集合计算前，`upvar.rs` 还会执行三道安全与优化截断（`restrict_capture_precision`、`truncate_capture_for_optimization` 与 `restrict_precision_for_drop_types`）：遇到数组索引（`ProjectionKind::Index`）或子切片（`Subslice`）时截断回整个数组（因为索引下标运行时才确定）；遇到需要 `unsafe` 才能解引用的裸指针或 `union` 字段访问时截断在安全边界之前；遇到共享引用 `&T` 之后的字段投影时截断回 `&T` 本身，避免把原本 1 个指针拆成多个指向同一只读结构的字段指针反而撑大闭包体积。

![upvar 借用格跃迁与 Fn / FnMut / FnOnce 推导](assets/09-closure-iterator-zero-cost/fig-03.svg)

### 1.3 RFC 2229 与 Edition 2021 分离字段捕获：体积与借用域定量对照

Rust 2015 与 2018 时代，闭包捕获按根变量（root identifier）粒度执行：只要闭包体写了 `r.id + 1`，编译器就把整个 `r` 塞进捕获集。典型痛点出现在结构体方法内部，如 `self.list.retain(|i| self.filter.allowed(i))`——外层已对 `self.list` 持有 `&mut`，内层闭包只读 `self.filter`，但在 Edition 2018 下因捕获整个 `&self` 而触发借用冲突，迫使开发者在闭包外手写 `let filter = &self.filter;` 临时重绑。

2017 年 11 月提出的 RFC 2229（Tracking Issue `#53488`）主张将 Rust 对结构体分离字段（disjoint fields）的借用规则延展到闭包捕获，且不改动 borrow checker，仅在 MIR 降级与 `upvar` 分析阶段将捕获对象从根变量细化到最小投影路径 `Place`（`compiler/rustc_middle/src/ty/closure.rs` 中的 `CapturedPlace`） [[6]](https://rust-lang.github.io/rfcs/2229-capture-disjoint-fields.html)。该机制随 Rust 1.56（2021 年 10 月）作为 Edition 2021 核心改动正式发布 [[11]](https://blog.rust-lang.org/2021/10/21/Rust-1.56.0/)。值得注意的是，Rust 1.91.1 的 `upvar.rs` 第 2590 行以 `fn enable_precise_capture(span: Span) -> bool { span.at_least_rust_2021() }` 判定是否开启分离捕获——依据的是闭包字面量所在 Span 的 Edition 而非当前 crate 的全局 Edition，从而确保 Edition 2018 宏展开进 Edition 2021 代码时仍保持原语义。

为量化两代捕获策略的内存与借用差异，按 `calc/09.py` 考察一个 80 B 的业务结构体 `struct Record { id: u64, payload: [u8; 64], tag: u32, flags: u8 }`（64 位 `#[repr(Rust)]` 对齐至 8 B 后占 80 B）在不同闭包写法下的栈/堆布局：

| 闭包形态 | 栈占用 | 堆占用 | 总占用 | 捕获字段与借用影响 |
|---|---:|---:|---:|---|
| 无捕获闭包 `\|x: u64\| x + 1` | 0 B | 0 B | 0 B | ZST，可静默强转为 8 B 函数指针 |
| 函数指针 `fn(u64) -> u64` | 8 B | 0 B | 8 B | 1 个代码指针，间接调用 |
| Edition 2018 `\|\| r.id + 1` | 8 B | 0 B | 8 B | 捕获 `&Record`，锁死全部 80 B（阻塞 `&mut r.payload`） |
| Edition 2021 `\|\| r.id + 1` | 8 B | 0 B | 8 B | 仅捕获 `&r.id`，`payload`（64 B）与 `tag`（4 B）保持可 `&mut` |
| Edition 2018 `move \|\| r.id + 1` | 80 B | 0 B | 80 B | 整结构体 80 B 移入闭包并随闭包析构 |
| Edition 2021 `move \|\| r.id + 1` | 8 B | 0 B | 8 B | 仅移入 `r.id`（8 B），体积缩减 10.0×（-90.0%） |
| `Box<dyn Fn(u64) -> u64>`（单字段 move） | 16 B | 8 B | 24 B | 16 B 胖指针（数据 + vtable）+ 8 B 堆环境 |
| `Box<dyn Fn(u64) -> u64>`（2018 整 move） | 16 B | 80 B | 96 B | 16 B 胖指针 + 80 B 堆环境 |

![闭包捕获布局：Edition 2018 整捕获 vs 2021 分离捕获](assets/09-closure-iterator-zero-cost/fig-02.svg)

精准捕获并非毫无副作用。由于闭包自动派生的特征（`Clone`、`Send`、`Sync`、`UnwindSafe`）以及被 `move` 字段的析构时机严格取决于实际捕获的字段集合，Edition 2021 引入了迁移 lint `rust_2021_incompatible_closure_captures`：当 `cargo fix --edition` 发现某闭包在精确捕获后会改变带 `Drop` 字段的析构顺序，或导致原闭包失去 `Send`/`Sync` 实现时，会自动在闭包体顶部插入 `let _ = &a;` 哑绑定，强行回退至整变量捕获 [[2]](https://doc.rust-lang.org/edition-guide/rust-2021/disjoint-capture-in-closures.html)。第 5.4 节将用完整推演展示这两类回归如何触发。

---

## 第 2 章 · 迭代器内部形态：`for` 脱糖、适配器布局与 `try_fold` 内部迭代

Rust 的 `Iterator` 特征只有 `type Item` 与 `fn next(&mut self) -> Option<Self::Item>` 两处必填项，其余超过七十个组合子与消费方法全部构建于默认实现之上。要看懂「为何同样遍历一遍数据，写法不同能差出数倍耗时」，得先拆开 `for` 循环的编译器脱糖与标准库的双轨迭代协议。

### 2.1 `for` 循环脱糖：从语法糖到 `IntoIterator` + `loop/match`

`for pat in expr { body }` 并非运行时特殊指令，而是在 AST 降级至 HIR 阶段由 `compiler/rustc_ast_lowering/src/expr.rs` 的 `lower_expr_for` 直接展开 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_ast_lowering/src/expr.rs)。其精确等价形式如下：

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

这里有两处细节直接影响借用与生命周期：
- **外层 `match` 的临时作用域**：`into_iter(expr)` 产生的临时值（例如 `mutex.lock().unwrap().iter()` 中的 `MutexGuard`）被包裹在 `match` 审视表达式（scrutinee）里，其析构点推迟到整个 `for` 循环退出之后。因此 `for x in map.lock().unwrap().values()` 会把锁一直持到循环结束，而非只锁一次调用。
- **永远走外部迭代（external iteration）**：`for` 循环每一拍都必须把控制权交还给外层循环，通过 `Iterator::next(&mut iter)` 拉取单个 `Option<Item>` 再分支匹配。对简单切片迭代器 `slice::Iter` 而言，`next()` 只是一次指针比较与自增，LLVM 能轻易内联并展平；但一旦迭代器本身带有多层状态机（如 `Chain`、`Flatten`、`BTreeMap::Iter` 或带缓冲区的 `BufReader::bytes()`），每次 `next()` 都必须从头恢复状态机并重判分支。

Rust 1.91.1 源码中的 `lower_expr_for` 同时还支持 Nightly 的 `ForLoopKind::ForAwait`，在异步迭代路径中生成 `unsafe { Pin::new_unchecked(&mut iter) }` 并下发 `poll_next`（异步流细节归 [RS-10](./10-async-pin-await.md) 与 [RS-12](./12-pin-project-self-referential.md)）。

### 2.2 外部迭代 `next()` vs 内部迭代 `try_fold()`：控制流反转与分支消除

早在 2016 年，社区基准就指出拉取式 `next()` 在组合子链上落后于手写循环，因为像 `Chain<A, B>` 这样拥有两个子迭代器的结构在每次 `next()` 时都要检查「第一段是否耗尽」；随着 Rust 1.27（2018 年 6 月）稳定 `Iterator::try_fold` 与 `Iterator::try_for_each` [[9]](https://blog.rust-lang.org/2018/06/21/Rust-1.27/)，Rust 标准库补齐了推送式**内部迭代（internal iteration）**通道。

观察 Rust 1.91.1 `library/core/src/iter/adapters/chain.rs` 的对比实现：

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

差异一目了然：`Chain::next()` 对每个元素都要检验 `self.a` 是否为 `Some`，再落入 `self.b`；而 `Chain::try_fold()` 把累加闭包 `f` 一竿子捅进底层子迭代器，每段切片只在段首检查 1 次 `Option`，随后完全在紧凑的切片指针循环内连续直调 `f(acc, x)`，仅在闭包返回 `ControlFlow::Break` / `Err` / `None` 时短路返回。标准库的 `for_each`、`try_for_each`、`all`、`any`、`find`、`position`、`nth` 与 `Vec::extend` 均直接委托 `try_fold` 或 `fold` 驱动。

按 `calc/09.py` 复算 4 段拼接切片 `s1.iter().chain(s2).chain(s3).chain(s4)`（共 $`N = 1{,}000{,}000`$ 个元素、$`K = 4`$ 段）的状态检查次数：
- **外部迭代 `for x in chain`**：每个元素穿透 $`K - 1 = 3`$ 层 `Chain::next` 判空外加 1 次底层切片边界比较，共执行 **4,000,000** 次控制流检查；
- **内部迭代 `chain.for_each(...)` / `try_fold(...)`**：仅在进入每段时检验 $`K = 4`$ 次 `Option`，底层切片内每元素仅做 1 次尾指针比较，共执行 **1,000,004** 次检查，直接削减 **75.0%** 的状态分支。

![外部迭代 next() 逐项判空 vs 内部迭代 try_fold()](assets/09-closure-iterator-zero-cost/fig-04.svg)

`Filter` 适配器在 Rust 1.91.1 的 `library/core/src/iter/adapters/filter.rs` 中走得更远：除了将 `fold` 与 `try_fold` 转发给内层迭代器（以 `filter_fold` 把谓词与折叠闭包合成单一内层循环）外，它还单独覆写了 `Filter::count()` [[19]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/adapters/filter.rs)：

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

源码注释明确指出：当谓词分支难以被硬件分支预测器命中时，常规 `if predicate(&x) { c += 1; }` 每次误预测损失约 15–20 个时钟周期；将其改写为 `predicate(&x) as usize` 求和后，LLVM 可直接生成无分支 `cmp` + `setcc` + `add` 甚至 SIMD 掩码累加指令，并大幅缩减 LLVM 字节码体积。

不过内部迭代也存在编译期代价：2020 年 5 月 Nicholas Nethercote 在 `rust-lang/rust#72139` 中发现，标准库默认的 `Iterator::fold` 早先通过把闭包再包一层 `Ok(...)` 转发给 `try_fold` 实现，导致泛型单态化生成了大量额外的 `Result` 包装与拆包 LLVM IR [[25]](https://github.com/rust-lang/rust/pull/72139)。将默认 `Iterator::fold` 改为独立 `while let Some(x) = self.next()` 循环后，多个 `rustc` 编译基准提速最高达 2.0%，该独立实现一直沿用至 Rust 1.91.1 的 `library/core/src/iter/traits/iterator.rs` 第 2595 行。

### 2.3 适配器状态机布局：`Map`、`Filter`、`Fuse`、`Chain` 与 `FlattenCompat`

组合子在运行时并不分配堆对象，而是层层嵌套成单一值类型结构体。一个常见担忧是「叠五层适配器会不会让栈结构体暴涨，导致寄存器装不下而溢写到栈内存」。答案取决于两项底层机制：闭包是否为 ZST，以及底层迭代器是否携带 `NonNull` 空位（niche）。

核查 Rust 1.91.1 `library/core/src/iter/adapters/` 下各结构体定义：
- `Map<I, F>` 与 `Filter<I, P>` 分别仅存储 `{ iter: I, f: F }` 与 `{ iter: I, predicate: P }`；
- `Fuse<I>` 存储 `{ iter: Option<I> }`，在底层首次返回 `None` 后把 `iter` 置空以保证此后永返 `None` [[20]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/adapters/fuse.rs)。自 Rust 1.26 引入 `FusedIterator` 标记特征后，标准库用私有 `FuseImpl` 对已知熔断的迭代器做特化，跳过耗尽后置 `None` 的写操作；
- `Chain<A, B>` 直接内嵌 `{ a: Option<A>, b: Option<B> }` 而刻意不包 `Fuse`，源码注释说明：嵌套 `Chain` 若套 `Fuse`，`FusedIterator` 特化会反复递归检查已耗尽的前段，同时加重编译器类型展开负担；
- `Flatten<I>`（Rust 1.29 稳定 [[10]](https://blog.rust-lang.org/2018/09/13/Rust-1.29/)）与 `FlatMap<I, U, F>` 底层共用 `FlattenCompat<I, U>`，包含三个字段：`{ iter: Fuse<I>, frontiter: Option<U>, backiter: Option<U> }`，同时缓存前后两端展开中的子迭代器以支持 `DoubleEndedIterator` 双向遍历。

按 `calc/09.py` 复算 64 位平台 Rust 1.91.1 下各迭代器的精确 `#[repr(Rust)]` 字节占用：

| 迭代器类型（64 位 Rust 1.91.1） | 结构体大小 | Niche 空位优化 | 布局说明 |
|---|---:|---|---|
| `slice::Iter<'_, u64>` | 16 B | 是（`NonNull`） | `ptr: NonNull<u64>`（8 B）+ `end_or_len`（8 B） |
| `Map<slice::Iter<'_, u64>, ZST>` | 16 B | 是 | 无捕获闭包 0 B，零体积增加 |
| `Map<slice::Iter<'_, u64>, fn(u64) -> u64>` | 24 B | 是 | 函数指针增加 8 B，且阻断跨指针内联 |
| `Filter<Map<slice::Iter<'_, u64>, ZST>, ZST>` | 16 B | 是 | 多层 ZST 管道仍维持 16 B（2 个寄存器） |
| `Fuse<slice::Iter<'_, u64>>` | 16 B | 是（0 B tag） | `Option` 借 `NonNull == 0` 编码 `None` |
| `Fuse<Range<usize>>` | 24 B | 否（+8 B tag） | `Range<usize>` 无空位，判别字加填充占 +8 B |
| `Chain<slice::Iter, slice::Iter>` | 32 B | 是 | 两份 16 B `Option<slice::Iter>` |
| `FlattenCompat<slice::Iter<&[u64]>, slice::Iter<u64>>` | 48 B | 是 | `Fuse<outer>` + `frontiter` + `backiter` 各 16 B |
| `vec::IntoIter<u64>` | 32 B | 是（`NonNull`） | `buf` + `cap` + `ptr` + `end` 四指针字 |

![迭代器适配器状态机剖面：Niche 优化与 16–48 B 布局](assets/09-closure-iterator-zero-cost/fig-05.svg)

这张表直接说明了一个工程细节：把 `slice.iter().map(|x| x + 1).filter(|x| x % 2 == 0)` 叠两层 ZST 闭包，整个状态机仍只有 16 B，在 x86_64/AArch64 下恰好装入两个 64 位通用寄存器；而一旦把闭包替换为函数指针 `fn(u64) -> u64`（例如为统一类型强转）或对无空位的 `Range<usize>` 套 `Fuse`，结构体立刻多出 8 B，若继续嵌套 `Flatten` 会把寄存器压力成倍放大。

---

## 第 3 章 · 零开销抽象的证明与边界：单态化、`TrustedLen` 与原地收集

Bjarne Stroustrup 在 2012 年提出零开销原则（zero-overhead principle）：不使用的特性不付代价，使用的特性手写底层代码也无法写得更快 [[1]](https://doc.rust-lang.org/book/ch13-04-performance.html)。在 Rust 里，这一原则对闭包与迭代器成立的前提不是「语言魔法」，而是编译期单态化内联与标准库内部特化共同构成的四道齿轮。

### 3.1 单态化、边界检查消除与基准证据

当泛型函数 `fn sum_squares<I: Iterator<Item = u64>>(iter: I) -> u64` 接受具体管道 `slice.iter().copied().filter(...).map(...)` 时，`rustc` 为该具体嵌套类型生成一份专属机器码（monomorphization，详见 [RS-08](./08-generics-monomorphization.md)）。由于所有适配器方法与闭包调用体都标有 `#[inline]` 或位于同一代码生成单元（CGU），LLVM 在 MIR → LLVM IR → 机器码优化阶段依次完成四步消解：

1. **结构体标量替换（SROA）**：将 16 B `Filter<Map<slice::Iter, _>, _>` 拆散为两个独立寄存器 `ptr` 与 `end`，匿名闭包结构体彻底消失。
2. **跨层内联**：将 `Filter::try_fold`、`Map::try_fold`、闭包体与 `slice::Iter` 指针循环融合为单一基本块。
3. **越界检查消除（BCE）**：手写 `for i in 0..slice.len() { acc += slice[i]; }` 在复杂索引或非连续步长下常残留 `bounds_check` panic 分支；`slice::Iter` 直接用首尾指针比较 `ptr != end` 推进，内部已通过不变量保证解引用合法，天然零越界检查。
4. **循环展开与 SIMD 向量化**：融合后的紧凑循环不再含函数调用或 panic 边，LLVM 循环向量化器可把标量算术打包为 SSE2/AVX2 或 NEON 向量指令，对简单等差求和如 `(1..=100).sum()` 甚至在编译期直接常量折叠为立即数。

官方《The Rust Programming Language》第 13.4 节对比了在整本 *The Adventures of Sherlock Holmes* 文本中检索单词 `"the"` 的手写 `for` 循环与迭代器链微基准（经 `calc/09.py` 统一换算为 ms） [[1]](https://doc.rust-lang.org/book/ch13-04-performance.html)：
- `bench_search_for`：19,620,300 ns/iter（±915,700 ns），合 **19.62 ms/iter**；
- `bench_search_iter`：19,234,900 ns/iter（±657,200 ns），合 **19.23 ms/iter**；
- 两者差值仅 -385,400 ns（**-2.0%**），完全落在噪声误差带内，证实静态单态化迭代器链在真实文本扫描场景中不引入额外运行时开销。

### 3.2 `Vec::from_iter` 三级特化：`TrustedLen` 与 `InPlaceIterable` 零分配收集

仅靠循环融合还不够——如果 `.collect::<Vec<_>>()` 面对未知长度的迭代器反复 `realloc` 倍增扩容，堆分配与内存拷贝会吞没全部内联收益。Rust 1.91.1 标准库在 `library/alloc/src/vec/` 下用两张私有特化分发网（`SpecFromIter` 与 `SpecFromIterNested`）把 `collect` 切成四条路径 [[21]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/in_place_collect.rs)：

1. **泛用回退（`SpecFromIterNested` 默认分支）**：面对无长度承诺的迭代器（如 `Filter` 返回 `size_hint() = (0, Some(upper))`，下界为 0），`from_iter` 先拉出首元素，按 `max(RawVec::MIN_NON_ZERO_CAP, lower + 1)` 申请初始缓冲（`library/alloc/src/raw_vec/mod.rs` 对 8 B `u64` 设定 `MIN_NON_ZERO_CAP = 4`），随后在 `spec_extend` 中倍增扩容。
2. **`TrustedLen` 精确预分配**：`library/core/src/iter/traits/marker.rs` 定义了 `pub unsafe trait TrustedLen: Iterator {}` [[18]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/traits/marker.rs)。与安全但无强制约束的 `size_hint()` 不同，`TrustedLen` 是 `unsafe` 契约，保证迭代器产出的元素数严格等于 `size_hint()` 报告的上下界（或超过 `usize::MAX` 时上界为 `None`）。`SpecFromIterNested` 对 `I: TrustedLen` 直接 `Vec::with_capacity(upper)` 一次分配到位，并在内层跳过每次写入前的容量检查。注意 `Skip<I>` 即使底层是 `TrustedLen` 也不实现 `TrustedLen`（因底层饱和上界减去跳过量无法精确还原）。
3. **`vec::IntoIter` 直接复原**：若输入本身就是 `vec::IntoIter<T>` 且尚未推进或剩余长度 `len >= cap / 2`，`SpecFromIter` 直接 `ptr::copy` 挪到缓冲头部并原样交出 `Vec::from_parts`，零分配 $`O(1)`$ 回收。
4. **`InPlaceIterable` 原地管道收集**：位于 `library/alloc/src/vec/in_place_collect.rs` [[21]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/in_place_collect.rs)。对于 `src_vec.into_iter().map(...).filter(...).collect::<Vec<U>>()` 这类「所有权源头（`Vec`/`Box<[T]>`/`BinaryHeap`）+ 每步至少消费足够字节腾出空间的适配器（`SourceIter + InPlaceIterable`）+ 满足对齐与尺寸整除约束（`align_of::<T>() >= align_of::<U>()`）」的管道，标准库用裸指针在同一块堆内存上边读 `T` 边回写 `U`！当管道再叠加 `TrustedRandomAccessNoCoerce` 且无析构函数时（例如 `Vec<usize>` 经 `.into_iter().map(|u| u as isize).collect::<Vec<isize>>()`），LLVM 在 `opt-level >= 2` 下甚至能将整条收集循环彻底消除为 $`O(1)`$ 指针类型转换，不分配、不释放、不循环。

按 `calc/09.py` 复算收集 $`N = 1{,}000{,}000`$ 个 `u64`（纯载荷 7.63 MiB）在三条路径上的分配、拷贝与变换峰值内存：

| `collect::<Vec<_>>()` 路径 | 堆分配次数 | 最终容量 | 重分配拷贝量 | 尾部富余率 | `Vec<u64> -> Vec<i64>` 峰值内存 |
|---|---:|---:|---:|---:|---:|
| 泛用回退（`size_hint=(0, _)`） | 19 次 | 1,048,576（8.00 MiB） | 1,048,572 项（8.00 MiB） | +4.9% | 15.63 MiB |
| `TrustedLen` 特化 | 1 次 | 1,000,000（7.63 MiB） | 0 项（0.00 MiB） | 0.0% | 15.26 MiB |
| `InPlaceIterable` 原地收集 | 0 次 | 1,000,000（7.63 MiB） | 0 项（0.00 MiB） | 0.0% | 7.63 MiB |

![Vec::from_iter 特化派发：从 19 次扩容压到 0 分配](assets/09-closure-iterator-zero-cost/fig-06.svg)

原地收集在 panic 展开时极其精巧：源码用 `InPlaceDrop` 守卫追踪已写入的输出端 `U`，用 `forget_allocation_drop_remaining()` 析构未消费的源端 `T`，并用 `InPlaceDstDataSrcBufDrop` 防备源端析构二次 panic 时发生双释放（早年 `Vec::from_iter` 在 Rust 1.48–1.51 因析构顺序失误曾曝出 `CVE-2021-31162` 双释放，完整复盘见 [RS-03](./03-drop-raii-destructors.md) 第 5.1 节）。

### 3.3 零开销失效的四道悬崖：`dyn Fn`、跨 Crate 内联、多余 `collect` 与 `chunks`

在真实工程中，「写了迭代器就一定零开销」同样是危险错觉。以下四道边界会让零开销抽象立刻显露成本：

1. **动态擦除 `Box<dyn Fn>` / `&mut dyn Iterator`**：每当接口为了存放异构闭包或隐藏复杂类型而引入 Trait Object，调用方只看到 16 B 胖指针（数据指针 + vtable 指针）。LLVM 无法穿透间接跳转内联闭包体，更无法做循环向量化。按 `calc/09.py` 对 10,000,000 次两步算术闭包 `|x| x.wrapping_mul(3).wrapping_add(1)` 的示意成本模型：单态化内联 + 4 路 SIMD（0.25 ns/op）仅需 **2.5 ms**；标量内联无 SIMD（0.80 ns/op）需 **8.0 ms**；退化为 `Box<dyn Fn>` 虚表间调（3.50 ns/op）则膨胀至 **35.0 ms**，比 SIMD 路径慢 **14.0×**、比标量内联慢 **4.4×**。
2. **跨 Crate 边界缺失 `#[inline]`**：非泛型普通函数默认不向调用方 crate 导出 MIR 供跨 crate 内联，除非开启 Fat LTO 或显式加 `#[inline]` [[5]](https://nnethercote.github.io/perf-book/inlining.html)。若在热循环里把外部 crate 的非泛型函数指针直接传给 `.map(other_crate::transform)`，内联链会当场断裂。
3. **中间 `.collect::<Vec<_>>()` 与高频 `chain()`**：The Rust Performance Book 明确提示：若中间结果随后仅被再次遍历，应直接返回 `impl Iterator<Item = T>` 或用 `.extend()` 追加到既有容器，而非多次 `collect()` 制造短命堆分配 [[4]](https://nnethercote.github.io/perf-book/iterators.html)。在极热循环中，`filter_map` 常快于 `filter().map()`；对固定步长切片分块，优先选用 `slice::chunks_exact` 搭配 `remainder()` 以省去每块长度分支；遍历整数等小 `Copy` 类型时用 `.iter().copied()` 传值而非传引用，更便于 LLVM 寄存器分配。
4. **单态化编译时间与代码膨胀**：每增加一条带复杂闭包的泛型适配器链，都会倍增 LLVM IR 行数与 I-Cache 压力（详见第 5.3 节 `PR #72139` 与 [RS-08](./08-generics-monomorphization.md)）。冷路径（如 CLI 参数解析、启动期插件注册）主动用 `&dyn Fn` 收拢代码体积反而更划算。

![循环、迭代器链、dyn Fn 与 let-else 横向对照](assets/09-closure-iterator-zero-cost/fig-07.svg)

---

## 第 4 章 · 模式匹配与控制流演进：不可反驳模式、`let-else` 与异步闭包边界

闭包与迭代器塑造了 Rust 的数据流组合方式，而控制流与类型签名侧的三次关键演进——`impl Trait`（Rust 1.26）、`let-else`（Rust 1.65）与 `AsyncFn*`（Rust 1.85）——则补齐了它们在接口返回、早退解包与异步借用上的最后短板。

### 4.1 不可反驳模式、可反驳模式与 `let-else`（RFC 3137 / Rust 1.65）

Rust 将模式严格划分为两类：**不可反驳模式（irrefutable pattern）**在编译期必然匹配所有可能值（如 `let (a, b) = pair;`、`for (idx, val) in slice.iter().enumerate()` 与闭包参数 `|(k, v)| ...`）；**可反驳模式（refutable pattern）**可能匹配失败（如 `Some(x)`、`Ok(v)` 或特定枚举变体），在 Rust 1.64 之前只能出现在 `if let`、`while let` 与 `match` 中。

这导致业务代码在迭代器循环或解析器中频繁陷入「右移漂移（rightward drift）」：想解包一个 `Option`/`Result` 并把绑定留在当前作用域，要么写四层 `if let Some(x) = ... { ... }` 嵌套，要么先写冗长的 `let x = match expr { Some(x) => x, None => return };`。早在 2015 年社区便提出 RFC `#1303`，但因语法歧义（`else` 与 `expr` 尾部大括号界定、宏卫生与临时值生命周期）搁置多年，直至 2021 年 5 月 RFC 3137 重新收口设计（Tracking Issue `#87335`），最终于 Rust 1.65（2022 年 11 月）稳定 [[7]](https://rust-lang.github.io/rfcs/3137-let-else.html)[[12]](https://blog.rust-lang.org/2022/11/03/Rust-1.65.0/)：

```rust
let Some(record) = iter.next() else {
    break; // 必须发散，类型为 `!`
};
// record 直接绑定在当前作用域，无额外缩进
```

语法层面 RFC 3137 设下三条清晰约束：`else` 块类型必须为发散类型 `!`（`return`、`break`、`continue`、`panic!` 或 `loop {}`）；若误用不可反驳模式，编译器触发 `irrefutable_let_patterns` 告警；初始化表达式在宏展开前不得以 `}` 结尾（需加括号）且顶层不得直接放懒惰布尔表达式 `&&`/`||`，彻底杜绝 `let x = if cond { ... } else { ... } else { ... }` 的解析歧义。

### 4.2 `let-else` 在 MIR 里的真实降级：为何比 `if let` 更早释放临时锁

从 Rust 1.91.1 的 `compiler/rustc_mir_build/src/builder/block.rs` 第 161–218 行可以看到，`let-else` 并非简单的表面 `match` 宏替换，它在 MIR 构建期拥有独立的作用域排布：

```rust
// compiler/rustc_mir_build/src/builder/block.rs (Rust 1.91.1 精简注释)
// 先在外层作用域降级 `else` 块，并为其分配类型为 `!` 的 dummy_place
let dummy_place = this.temp(this.tcx.types.never, else_block_span);
let failure_entry = this.cfg.start_new_block();
let failure_block = this.ast_block(dummy_place, failure_entry, *else_block, ...).into_block();
this.cfg.terminate(failure_block, ..., TerminatorKind::Unreachable);
// 随后在独立的 init_scope 中求值 initializer 并匹配 pattern；
// 失败路径离开 init_scope（析构临时值）后才 goto(failure_entry)！
```

这一排布带来一项极有工程价值的差异：**临时值提前析构**。设想代码：

```rust
// 危险写法：if let 会把 MutexGuard 临时值延长至整个 if-else 结束
if let Some(v) = map.lock().unwrap().get(&k).cloned() {
    process(v);
} else {
    map.lock().unwrap().insert(k, default_val()); // 同线程二次加锁死锁！
}

// 安全写法：let-else 在进入 else 块前已离开 init_scope，MutexGuard 提前释放
let Some(v) = map.lock().unwrap().get(&k).cloned() else {
    map.lock().unwrap().insert(k, default_val());
    return;
};
```

在 `if let` 语句中，审视表达式里的临时 `MutexGuard` 生命周期覆盖整个 `else` 分支，分支内再次对同一 `Mutex` 加锁会立刻触发自死锁；而在 `let-else` 中，因 `else` 块被挂在 `init_scope` 之外，匹配失败跳转至 `failure_entry` 之前 MIR 便已插入 `Drop` 释放临时守卫，既零额外分支开销，又根除了一整类隐蔽的临时锁延长故障。

### 4.3 `impl Trait`、`AsyncFn*` 与 Rust 1.91 迭代接口演进

把匿名闭包与多层迭代器作为函数返回值，曾是 Rust 1.0 时代最痛的缺口：每个闭包都有无法手写的匿名类型，`Filter<Map<slice::Iter<'_, T>, [closure]>, [closure]>` 既写不出来，也无法放进签名，迫使开发者套上 `Box<dyn Iterator<Item = U>>` 牺牲零开销。

三次版本跃迁依次打通了这一瓶颈：
1. **Rust 1.26（2018 年 5 月）稳定 `impl Trait`** [[8]](https://blog.rust-lang.org/2018/05/10/Rust-1.26/)：允许函数直接返回 `impl Iterator<Item = U>` 或 `impl Fn(u64) -> u64` 存在类型（existential type）。调用方无需知道匿名闭包的具体名，编译器在后台仍保留完整静态类型以执行单态化内联，彻底省去 `Box<dyn>` 堆分配与虚表。
2. **Rust 1.85（2025 年 2 月，Edition 2024）稳定异步闭包 `async || {}` 与 `AsyncFn` / `AsyncFnMut` / `AsyncFnOnce`** [[13]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)：过去用 `|| async {}` 近似异步闭包时，内层 `async` 块生成的 `Future` 无法安全借用闭包自身捕获的环境（因为标准 `FnMut::call_mut` 返回类型无法与 `&mut self` 绑定高阶生命周期）。`AsyncFn*` 借助关联 `CallRefFuture<'_>` 与 RFC 2229 相同的分离捕获规则，使可借用环境的异步回调成为一等公民（与 `Future`/`Pin` 的状态机交互详见 [RS-10](./10-async-pin-await.md)）。
3. **Rust 1.91（2025 年 10 月）稳定 `core::iter::chain`** [[14]](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/)：提供顶层自由函数 `core::iter::chain(a, b)`，与 `iter::zip`、`iter::once`、`iter::empty` 对称，直接接受两个 `IntoIterator` 并保持全部 `try_fold` 与 `TrustedLen` 特化路径畅通。

---

## 第 5 章 · 典型故障与公开事故：从迭代器特化越界到闭包迁移陷阱

前四章展示了 Rust 如何靠类型系统、单态化与标准库特化压榨零开销性能；而真实历史中的公开缺陷恰恰集中在这套机制最锋利的边缘：当标准库用 `unsafe` 特化换取零分配与零判空时，只要与克隆或子类型协变产生一条未曾设想的交错路径，纯安全业务代码就会击穿内存安全；而当内部迭代与外部迭代边界错配时，性能或编译时间同样会出现数量级退化。

### 5.1 【公开事故】`Peekable` 实现 `InPlaceIterable` 引发纯安全 Rust 堆越界写（2021-05，`rust#85322`）

- **时间与症状**：2021 年 5 月 15 日，社区向 `rust-lang/rust` 提交 `P-critical` 级健全性缺陷 `#85322`（标注 `I-unsound`、`regression-from-stable-to-stable`） [[22]](https://github.com/rust-lang/rust/issues/85322)。仅需四行不含任何 `unsafe` 的标准安全代码即可触发堆越界写并击穿 `assert!(v.len() <= v.capacity())`（在 Miri 下立即报未定义行为）：

```rust
let mut i = vec![1, 2, 3].into_iter().peekable();
i.peek();                          // 消费底层 IntoIter 首元素并缓存在 Peekable 内部
let v = i.clone().collect::<Vec<_>>(); // 触发原地收集，越界写入 1 个元素！
assert!(v.len() <= v.capacity());  // 断言失败：len == 3 > cap == 2
```

- **根因**：`InPlaceIterable` 特化要求「每向前产出一个元素，底层源迭代器 `vec::IntoIter` 必须已经至少腾出一个元素槽位」，以便 `SpecInPlaceCollect` 安全覆写源 `Vec` 的同一块堆缓冲。`Peekable` 单独使用时满足该条件——因为 `peek()` 已提前推进底层 `IntoIter` 腾出 1 槽；但 `Peekable` 同时是有状态且实现 `Clone` 的！当调用 `i.clone()` 时，底层 `vec::IntoIter::clone()` 只为**剩余未读元素**分配新缓冲（容量缩为 2），而克隆后的 `Peekable` 依然携带着那 1 个已缓存的 `peeked` 元素。随后 `.collect::<Vec<_>>()` 误信 `InPlaceIterable` 契约，把 3 个元素原地写进容量只有 2 的堆块，造成纯安全代码下的缓冲区溢出。
- **处置**：维护者 `@the8472` 于同日提交 PR `#85340`，于 2021 年 5 月 19–20 日合入 `master`（commit `df70463`）并回溯合入稳定版发布轨道（标定 Rust 1.54 里程碑），彻底移除 `Peekable` 的 `InPlaceIterable` 实现。Rust 1.91.1 的 `library/alloc/src/vec/in_place_collect.rs` 第 103–108 行仍专门留有 `#85322` 的警示注释 [[21]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/in_place_collect.rs)。
- **遗留与教训**：依赖跨结构体全局不变量的 `unsafe` 性能优化（如 `InPlaceIterable`）极易被正交特征（`Clone`）在非局部位置破坏；为自定义容器或适配器做原地复用优化时，需在 Miri 下覆盖「半途推进 + `clone()` + 收集」的组合用例。

### 5.2 【公开事故】`Fuse` 与 `Zip` 协变强转击穿特化触发 `unreachable` UB（2021-05～07，`rust#85863` & `#85873`）

- **时间与症状**：2021 年 5 月 31 日，社区成员 `@steffahn` 接连上报两起关联的纯安全 Rust 健全性缺陷 `rust-lang/rust#85863`（`iter::Fuse`）与 `rust-lang/rust#85873`（`iter::Zip`） [[23]](https://github.com/rust-lang/rust/issues/85863)[[24]](https://github.com/rust-lang/rust/issues/85873)。攻击代码无需任何 `unsafe` 或外部依赖，仅构造一个携带高阶函数指针（HRTB `fn(&())` vs `fn(&'static ())`）的泛型迭代器，调用 `.fuse()` 或 `.zip()` 后执行合法子类型强转，即可令程序直接落入 `core::intrinsics::unreachable()`，在 Release 优化下产生任意未定义行为。
- **根因**：`Fuse<T>` 与 `Zip<T, U>` 对类型参数均为**协变（covariant，详见 [RS-02](./02-lifetimes-variance.md)）**，同时在内部利用 `min_specialization` 针对 `FusedIterator`（`Fuse`）与 `TrustedRandomAccess`（`Zip`）做了行为截然不同的特化优化。由于 `FusedIterator` 是公开安全特征，用户可只为子类型 `U = MyIter<fn(&'static ())>` 实现 `FusedIterator` 而不为超类型 `T = MyIter<fn(&())>` 实现。流程如下：
  1. 先以 `Fuse<T>`（非 `FusedIterator`）调用 `.next()` 返回 `None`，通用实现按约定将内部字段 `self.iter` 置为 `None`；
  2. 通过合法的协变子类型强转，将同一对象转为 `Fuse<U>`（满足 `FusedIterator`）；
  3. 再次调用 `.next()` 时，编译器派发至 `FusedIterator` 特化分支；旧版特化分支假定「`FusedIterator` 绝不会把 `self.iter` 置 `None`」，于是用 `intrinsics::unreachable()` 解包 `Option`，当场引爆 UB。
  `Zip<T, U>` 的机理如出一辙：`vec::IntoIter<T>` 的 `TrustedRandomAccess` 曾依赖用户可实现的 `Copy` 特征，导致同一 `Zip` 实例经强转前后在两种不兼容的底层状态机间切换。
- **处置**：针对 `Fuse`（`#85863`），`@cuviper` 提交 PR `#86765`（2021 年 7 月 14 日合入），撤除了「`FusedIterator` 分支里 `self.iter` 永不为 `None`」的假设，改由全部特化方法安全检查 `Option`；Rust 1.91.1 `library/core/src/iter/adapters/fuse.rs` 第 18–21 行至今保留了 `#85863` 注释 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/adapters/fuse.rs)。针对 `Zip`（`#85873`），`@steffahn` 提交 PR `#85874`（2021 年 7 月 29 日合入），移除了依赖 `Copy` 的 `TrustedRandomAccess` 实现，并拆出不跨越子类型强转的内部超特征 `TrustedRandomAccessNoCoerce`，既守住健全性又保住了原地收集性能。
- **遗留与教训**：在特化（specialization）尚未完全稳定之前，任何根据类型特征切换内部状态不变量的容器只要对泛型参数保持协变，就可能因 HRTB 子类型强转在运行中途「换轨」。

![Peekable 克隆越界与 Fuse 协变强转双健全性事故时序](assets/09-closure-iterator-zero-cost/fig-08.svg)

### 5.3 【公开事故】`Iterator::fold` LLVM IR 膨胀与 `BufReader::bytes()` 外部迭代悬崖（2020-05 / 2023-10，`PR #72139` & `PR #116651`）

- **时间与症状**：两起源自 `rustc` 与 Rust Performance Book 维护者 Nicholas Nethercote 的公开性能排查，从正反两面标出了迭代器抽象的真实边界。其一是 2020 年 5 月（`rust-lang/rust#72139`），用 `cargo-llvm-lines` 剖析 `rustc` 编译热点时发现，标准库 `Iterator::fold` 通过委托 `try_fold` 包装闭包在全生态产生了庞大的重复 LLVM IR，拖慢多组编译基准 [[25]](https://github.com/rust-lang/rust/pull/72139)。其二是 2023 年 10 月（`nnethercote/perf-book#69` 与 `rust-lang/rust#116651`），开发者实测对大文件逐字节求和时，`BufReader::new(file).bytes()` 迭代器竟比一次性 `fs::read()` 慢 **10×**、比手动复用小缓冲区的 `Read::read()` 循环慢 **20×**，甚至慢于带完整 UTF-8 校验的逐行读取 [[26]](https://github.com/rust-lang/rust/pull/116651)。
- **根因**：`PR #72139` 的根因在于过度统一的抽象转发：`fold` 本不需要错误短路，强行包一层 `Result::Ok` 走 `try_fold` 虽在 LLVM 优化后运行速度相近，却让前端多生成成倍的泛型闭包与 `Try` 落地 IR，把开销转嫁到了编译时长。`PR #116651` 的根因则是典型的外部迭代陷阱：`std::io::Bytes<R>` 仅实现了 `Iterator::next()` 而未实现 `try_fold()`，每次 `next()` 都必须调用一次 `Read::read(&mut [0u8; 1])` 经过 `BufReader` 的单字节检查、切片填充判断与 `io::Result` 错误分支，使每字节的固定调度税远超求和本身。
- **处置**：`PR #72139`（2020 年 5 月 20 日合入）将 `Iterator::fold` 恢复为独立 `while let Some(x) = self.next()` 默认实现，在不损失运行吞吐的前提下令多个 `rustc` 编译基准提速最高达 **2.0%**。`PR #116651`（2023 年 10 月）在 `Bytes::next` 中改用专用路径优化单字节读取，两轮提交将测试程序耗时从 **320 ms** 先降至 **215 ms**（-32.8%），再压至 **140 ms**（**-56.2%**，**2.29×** 提速）；但维护者在讨论中同样指出，只要 `Bytes` 仍按单字节外部迭代，就无法追平基于 `BufRead::fill_buf` + `consume` 的块级处理。
- **遗留与教训**：遇到 I/O 缓冲流或嵌套解析器时，优先以块（`&[u8]` 切片）为单位迭代而非单字节 `Bytes::next()`；同时在大型 Rust 工程中定期跑 `cargo-llvm-lines`，识别因深层组合子单态化引起的编译期 IR 膨胀。

### 5.4 【示意】Edition 2018 升至 Edition 2021 闭包分离捕获引发的双重迁移回归推演

以下为按机制构造的示意场景，数字与行为均严格依据 RFC 2229、Rust Edition Guide 与 `calc/09.py` 推演 [[2]](https://doc.rust-lang.org/edition-guide/rust-2021/disjoint-capture-in-closures.html)[[6]](https://rust-lang.github.io/rfcs/2229-capture-disjoint-fields.html)。

某跨线程调度模块在 Edition 2018 下包含两处依赖整变量捕获的写法，团队在未运行 `cargo fix --edition` 检查的情况下直接把 `Cargo.toml` 改为 `edition = "2021"`：

1. **回归一：`Send` 包装器丢失跨线程能力**。模块中有一封装 FFI 句柄的包装结构 `struct SendHandle { raw: *mut Ctx, id: u64 }`，外部为其写了合法的 `unsafe impl Send for SendHandle {}`。线程派生代码写成：
   ```rust
   let handle = SendHandle { raw, id: 42 };
   std::thread::spawn(move || unsafe { invoke_ffi(handle.raw) });
   ```
   在 Edition 2018 下，闭包捕获整个 `handle: SendHandle`（实现了 `Send`），编译通过；切到 Edition 2021 后，分离捕获发现闭包只读 `handle.raw`，于是直接把裸指针 `*mut Ctx`（`!Send`）移入闭包结构体，外层 `SendHandle` 被丢弃在主线程，导致 `thread::spawn` 直接报 `*mut Ctx cannot be sent between threads safely` 编译失败。
2. **回归二：`Drop` 守卫析构提前引发临界区失守**。另一处统计模块将 `MutexGuard` 与 80 B `Record` 打包在 `struct Guarded { _lock: MutexGuard<'a, ()>, rec: Record }` 中，回调写成 `let task = move || read_id(guarded.rec.id);`。在 Edition 2018 下，整个 `guarded` 被移入 `task`，直到 `task` 执行完毕并析构后才解锁；切到 Edition 2021 后，闭包仅移走 8 B `guarded.rec.id`（体积压至 1/10），而 `guarded._lock` 在当前函数块末尾便提前析构解锁！此时若 `task` 被投入后台队列稍后执行，原本以为受互斥锁保护的读取会在无锁状态下裸奔。

处置方式清晰明确：升级 Edition 前通过 `cargo fix --edition` 让编译器自动识别 `rust_2021_incompatible_closure_captures` 并在两处闭包首部补入 `let _ = &handle;` 或显式 `let _ = &guarded._lock;`，将隐式的整结构捕获契约改为代码里肉眼可见的显式约束。

![闭包与迭代器选型三问：先定单态，再定推进与分配](assets/09-closure-iterator-zero-cost/fig-09.svg)

---

## 第 6 章 · Runbook：闭包与迭代器热路径排查、编译期门禁与性能核查清单

- [ ] **升级 Edition 2021/2024 前拦截闭包捕获语义回归**：存量 Rust 2018 仓升级前运行迁移检查，确认 `rust_2021_incompatible_closure_captures` 告警数为 0（对每处自动插入的 `let _ = &x;` 逐条人工复核 `Drop` 守卫与 `Send` 包装器意图）。命令：`cargo fix --edition --allow-dirty && rg -n "let _ = &" src/`。机制：第 1.3 / 5.4 节 [[2]](https://doc.rust-lang.org/edition-guide/rust-2021/disjoint-capture-in-closures.html)。
- [ ] **审计热循环中的 `Box<dyn Fn>` 与 `&mut dyn Iterator` 擦除点**：采样 `perf` 火焰图，若间接调用或 `vtable` 派发在吞吐 > 100k ops/s 路径占比 > 5.0%，改为静态泛型 `impl Fn` / `impl Iterator` 恢复内联与 SIMD。命令：`rg -n "dyn (Fn|FnMut|FnOnce|Iterator)" src/ && perf record -F 99 -g -- <bench_bin> && perf report --stdio | head -n 50`。机制：第 3.3 节 [[5]](https://nnethercote.github.io/perf-book/inlining.html)。
- [ ] **清理无意义的中间 `.collect::<Vec<_>>()` 与 `Read::bytes()` 逐字节迭代**：稳态流式管道中除明确需随机索引或所有权落盘外，中间 `collect::<Vec<_>>()` 后立即 `.into_iter()` 数量阈值 = 0；大文件解析禁用 `BufReader::bytes()` 逐字节外部迭代，改用 `fill_buf()` + `consume()` 块扫描。命令：`rg -n "\.collect::<Vec|\.bytes\(\)" src/`。事故：`PR #116651` [[26]](https://github.com/rust-lang/rust/pull/116651)、Rust Performance Book [[4]](https://nnethercote.github.io/perf-book/iterators.html)。
- [ ] **对重组合子管道优先使用内部迭代替代 `for` 循环**：在多层 `Chain`、`Flatten` 或 `Filter` 管道上，若单轮元素量 > 100,000 且 `cargo bench` 显示外部迭代比 `for_each`/`fold` 慢 > 10.0%，改为 `.for_each()` / `.try_for_each()` / `.filter(p).count()` 触发内部迭代与无分支特化。命令：`rg -n "\.chain\(|\.flatten\(|\.flat_map\(" src/ && cargo bench`。机制：第 2.2 节 [[9]](https://blog.rust-lang.org/2018/06/21/Rust-1.27/)[[19]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/iter/adapters/filter.rs)。
- [ ] **为自定义 `Iterator` 实现精确 `size_hint()` 或 `ExactSizeIterator`**：评审手写 `impl Iterator` 类型，若调用方会执行 `.collect::<Vec<_>>()` 且缺少 `size_hint` 覆盖（默认 `(0, None)` 会引发 19 次扩容级联），补齐下界与上界估值并配单测校验 `lower <= actual <= upper`。命令：`rg -n "impl.*Iterator for" src/`。机制：第 3.2 节 [[4]](https://nnethercote.github.io/perf-book/iterators.html)。
- [ ] **核查 `Vec<T> -> Vec<U>` 变换是否命中原地收集特化**：转换百万级切片或向量时，优先消费所有权 `vec.into_iter().map(...).collect()` 并确认 `size_of::<T>()` 与 `align_of::<T>()` 兼容目标 `U`，配合 `cargo asm` 验证已消除 `alloc::alloc::alloc` 调用。命令：`cargo asm --release <crate>::<fn_name> | rg "alloc|realloc"`。机制：第 3.2 节 [[21]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/in_place_collect.rs)。
- [ ] **排查深层迭代器单态化引起的 LLVM IR 与编译时间膨胀**：CI 增量或全量构建耗时较基线增长 > 15.0% 时，扫描前 20 名泛型实例化大户，若单个 `Iterator::try_fold` / `Map` 链占据总 IR 行数 > 5.0%，在冷路径引入边界函数或适度类型擦除。命令：`cargo llvm-lines --release | head -n 30`。事故：`PR #72139` [[25]](https://github.com/rust-lang/rust/pull/72139)。
- [ ] **检查适配器结构体与闭包捕获体积是否发生意外膨胀**：热状态机或高频传参的迭代器类型，若 `-Zprint-type-sizes` 显示因函数指针替代 ZST 闭包或无空位 `Fuse<Range>` 导致单实例 > 64 B，改回泛型闭包或拆分状态。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release | rg "Map|Filter|Fuse|Flatten|closure"`。机制：第 1.3 / 2.3 节。
- [ ] **用 `let-else` 消除 `if let` 临时锁延长与深层嵌套**：CI 开启 Clippy 风格检查，并审查所有 `if let ... = *.lock()` 表达式（阈值 = 0 处锁临时值跨入 `else` 分支再加同锁），统一改为 `let-else` 或先绑局部变量释放守卫。命令：`cargo clippy --all-targets -- -W clippy::manual_let_else && rg -n "if let.*lock\(" src/`。机制：第 4.1 / 4.2 节 [[7]](https://rust-lang.github.io/rfcs/3137-let-else.html)。
- [ ] **核查跨 Crate 热点回调与切片分块写法**：高频小函数跨 crate 传入 `.map()` / `.filter()` 且未开 Fat LTO 时确认标注 `#[inline]`；固定长度分块统一排查 `chunks()` 并优先改用 `chunks_exact()` + `remainder()`。命令：`rg -n "\.chunks\(" src/`。机制：第 3.3 节 [[4]](https://nnethercote.github.io/perf-book/iterators.html)[[5]](https://nnethercote.github.io/perf-book/inlining.html)。
- [ ] **在 Miri 下验证自定义迭代器与 `unsafe` 特化组合用例**：凡手写 `Iterator`、`Clone` 或 Nightly `TrustedLen` / 指针迭代逻辑，测试集覆盖「推进部分元素 → `clone()` → 双向 `next_back()` → `collect()`」及 panic 展开，Miri 检出 UB 阈值 = 0。命令：`cargo +nightly miri test`。事故：`rust#85322` [[22]](https://github.com/rust-lang/rust/issues/85322)、`rust#85863` [[23]](https://github.com/rust-lang/rust/issues/85863)。
- [ ] **锁定工具链基线并复算热路径微基准**：确保生产编译工具链已越过 `rust#85322`/`#85863`/`#85873` 修复基线（Rust >= 1.55，推荐对齐 1.91.1 稳定版），每次改动热点循环前后用 Criterion 对比纳秒耗时与汇编，本地容量与模型复算跑 `python3 calc/09.py`。命令：`rustc --version && cargo bench`。

---

## 延伸阅读

本书相邻篇目：

- [RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md) 与 [RS-02｜所有权与借用｜生命周期、亚型与 variance 的编译期推理](./02-lifetimes-variance.md)：协变子类型强转与 HRTB 规则（`rust#85863` 的类型论根源）。
- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md) 与 [RS-04｜所有权与借用｜Edition：2015 / 2018 / 2021 / 2024 的兼容与跃迁](./04-edition-2015-2018-2021-2024.md)：`Vec::from_iter` 双释放（`CVE-2021-31162`）与跨 Edition 迁移机制。
- [RS-07｜类型与容器｜trait、coherence 与孤儿规则](./07-trait-coherence-orphan.md) 与 [RS-08｜类型与容器｜泛型、单态化与动态分派的代价](./08-generics-monomorphization.md)：`#[fundamental]`、单态化代码膨胀与 `dyn Trait` 虚表开销。
- [RS-10｜语言机制｜async/await、Future 与 Pin](./10-async-pin-await.md)：`AsyncFn*` 异步闭包与状态机自引用借用。

兄弟书相关篇目：

- [Go 源码长卷 · GS-09 for-range 与 select](https://zyaochen.github.io/go-source-scroll/09-for-range-select/) 与 [GS-10 函数与闭包](https://zyaochen.github.io/go-source-scroll/10-function-closure/)：对照 Go 1.23+ range-over-func 推送式迭代器与逃逸堆分配闭包环境的设计取舍。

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
