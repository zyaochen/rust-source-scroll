# RS-22｜编译器与规格｜声明宏、过程宏与 proc-macro2/quote/syn

> **一句话**：Rust 将编译期元编程拆成两层——声明宏在 `rustc_expand` 内以扁平 NFA 状态机与 4 B `SyntaxContext` 半透明卫生性零动态库税展开；过程宏编译为宿主机动态库，经 40 B `#[repr(C)] Buffer` 与整型句柄 RPC 桥接 `TokenStream`，由 `proc-macro2`、`syn` 与 `quote` 在稳定接口之外完成解析与代码生成。
>
> 🎯 **这篇文档解决什么问题**：
> - 服务代码里只加一行 `#[derive(serde::Deserialize)]` 或 `#[tracing::instrument]`，宏展开代码量便成倍膨胀，`cargo check` 期间多核 CPU 仍因过程宏动态库出现数秒串行空洞；
> - `macro_rules!` 把 `$e:expr` 转发给下游宏即报 `no rules expected this token`，换 `$e:tt` 却能通过，或 TT Muncher 刚过 128 个令牌便撞上 `recursion_limit`；
> - 过程宏生成的代码在单测全绿，下游调用方自定义同名 `Result` 或局部绑定后却编译失败或静默变义；
> - 升级 `rustc` 或引入三方 `#[derive]` 后，`rust-analyzer` 宏展开丢失，甚至因宏生成的 `#[repr(packed)]` 重排或预编译二进制引发内存破坏与供应链阻断。
>
> 使用方式：第 1 章解剖 `rustc_expand` 定点展开与 `macro_rules!` NFA；第 2 章拆解 `SyntaxContext` 三档卫生性与 8 B `Span` 位段；第 3 章剖析 `proc_macro::bridge` RPC、`proc-macro2`/`syn`/`quote` 与手写 `#[derive(Display)]`；第 4 章量化展开体量、TT Muncher 二次方代价与 `rust-analyzer` 架构；第 5 章复盘 `serde_derive`、`zerovec-derive`/`better-macro` 与 `rust-analyzer` 案例。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **声明宏在前端执行定点展开，由扁平 NFA 与折半限深兜底**：Rust 1.91.1 的 `MacroExpander::fully_expand_fragment` 将 20 种 `AstFragmentKind`（12 种支持宏展开、8 种仅支持属性标注）与 `Resolver` 交织迭代，默认 `recursion_limit = 128`，触顶建议 256 并按 128 → 64 → … → 0 逐次折半止损 [[4]](https://rustc-dev-guide.rust-lang.org/macro-expansion.html)[[12]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_expand/src/expand.rs)。`macro_parser.rs` 把规则压为 `&[MatcherLoc]`，单条 NFA 线程 `MatcherPos` 静态断言占 16 B，无前瞻且转发非终结符时冻结为不透明 AST [[1]](https://doc.rust-lang.org/reference/macros-by-example.html)[[13]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_expand/src/mbe/macro_parser.rs)。
- **卫生性依托 4 B `SyntaxContext` 与三档 `Transparency`，`Span` 8 B 压缩省半**：受 Matthew Flatt 等人（2012）标记模型启发，`hygiene.rs` 划分 `Transparent`、`SemiOpaque` 与 `Opaque` 三档 [[5]](https://doi.org/10.1017/S0956796812000093)[[15]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_span/src/hygiene.rs)。`macro_rules!` 与 Rust 1.45 稳定的 `Span::mixed_site()` 属 `SemiOpaque`，默认过程宏属无卫生 `Transparent`（`Span::call_site()`）；`Span` 用 8 B 四态位段压缩 16 B `SpanData`（节省 50.0%），99.9%+ 源码跨度直接内联 [[10]](https://blog.rust-lang.org/2020/07/16/Rust-1.45.0/)[[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_span/src/span_encoding.rs)。
- **过程宏以 `TokenStream` 换取 ABI 稳定，经 40 B C-ABI `Buffer` 跨编译器通信**：RFC 1681（Rust 1.15 `#[derive]`）、RFC 1566（Rust 1.30 属性/函数宏）与 Rust 1.45（全位置函数宏）取代绑定内部 AST 的插件 [[6]](https://rust-lang.github.io/rfcs/1681-macros-1.1.html)[[7]](https://rust-lang.github.io/rfcs/1566-proc-macros.html)[[8]](https://blog.rust-lang.org/2017/02/02/Rust-1.15/)[[9]](https://blog.rust-lang.org/2018/10/25/Rust-1.30.0/)。`proc_macro::bridge` 借 40 B `#[repr(C)] Buffer` 与整型句柄在宿主机动态库和 `rustc` 间 RPC 编解码，`proc-macro2`、`syn`、`quote` 承担解耦、AST 解析与准引用 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/proc_macro/src/bridge/mod.rs)[[18]](https://github.com/dtolnay/proc-macro2)[[19]](https://github.com/dtolnay/quote)[[20]](https://github.com/dtolnay/syn)。
- **过程宏四段成本既卡断冷构建流水线，又在增量重编译放大代码量**：宿主机动态库在 `cargo check` 下仍需全量代码生成，阻断下游并发形成 `syn`/`serde` CPU 空洞 [[24]](https://matklad.github.io/2021/09/04/fast-rust-builds.html)。Nethercote（2025）用 `-Zmacro-stats` 实测双字段 `Point`：`serde::Deserialize` 生成 159 行 / 8,622 B（为 `Serialize` 的 6.9× 行数、8.6× 字节），`#[tracing::instrument]` 联同 20 个辅助宏单函数展开 232 行 / 9,598 B；约 10 万行项目展开后翻 3 倍以上，裁减过程宏后编译降速约 20% [[23]](https://nnethercote.github.io/2025/06/26/how-much-code-does-that-proc-macro-generate.html)。
- **无沙箱宿主机执行与 IDE 增量需求催生跨进程隔离与供应链审计**：过程宏拥有宿主机编译期全权限（`RUSTSEC-2021-0077`），生成 `unsafe` 的布局假设在 Rust 1.80 引发内存破坏（`RUSTSEC-2024-0346`），`serde_derive` 1.0.172–1.0.183 预编译二进制触发打包与审计回退 [[27]](https://github.com/serde-rs/serde/issues/2538)[[28]](https://github.com/serde-rs/serde/releases/tag/v1.0.184)[[29]](https://rustsec.org/advisories/RUSTSEC-2024-0346.html)[[30]](https://rustsec.org/advisories/RUSTSEC-2021-0077.html)。`rust-analyzer` 以 `salsa` 加独立进程 `proc-macro-srv` 隔离崩溃 [[25]](https://rust-analyzer.github.io/blog/2020/07/20/three-architectures-for-responsive-ide.html)[[26]](https://github.com/rust-lang/rust-analyzer/blob/master/docs/book/src/contributing/architecture.md)。

沿着「结构、时序、成本、演进」四维，本篇落在编译前端与语法扩展层：剖析 `AstFragment`、`MatcherLoc`、`SyntaxContext`、`Span` 与 `proc_macro::bridge` 布局和时序，以 `calc/22.py` 复算位段、递归折半、TT Muncher 二次方放大、百结构体膨胀与冷热模型，并串联 Rust 1.0 至 1.91.1 演进（阅读地图对照《Rust 语言圣经》[[3]](https://github.com/sunface/rust-course) 与 Rust Reference [[1]](https://doc.rust-lang.org/reference/macros-by-example.html)[[2]](https://doc.rust-lang.org/reference/procedural-macros.html)，细节均以 Rust 1.91.1 源码核实）。边界：Edition 归 [RS-04](./04-edition-2015-2018-2021-2024.md)，单态化归 [RS-08](./08-generics-monomorphization.md)，MIR/借用检查归 [RS-20](./20-mir-borrow-checker.md)，Cargo 与 `build.rs` 归 [RS-21](./21-cargo-crates-mvs.md)；Go 对照见 [GS-01](https://zyaochen.github.io/go-source-scroll/01-compile-frontend/)、[GS-04](https://zyaochen.github.io/go-source-scroll/04-directives-codegen/)，供应链与 CI 归 [SRE-Security 16](https://zyaochen.github.io/sre-security/16-supply-chain-slsa-sigstore/)、[SRE-Platform 05](https://zyaochen.github.io/sre-platform/05-cicd-pipeline-resilience/)。

![Rust 宏系统十年演进：从文本规则到令牌流过程宏](assets/22-macros-decl-proc/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何 `$e:expr` 转发匹配失败、递归上限为何是 128 | `fully_expand_fragment`、`AstFragmentKind`、`MatcherLoc` NFA、`Cell<MacroRulesScope>` | `cargo expand`、`-Zunpretty=expanded` |
| 第 2 章 | 为何声明宏局部变量隔离但过程宏遭同名 `Result` 遮蔽 | `SyntaxContext(u32)`、`Transparency` 三档、8 B `Span` 四态位段 | `-Zunpretty=hir,hygiene` |
| 第 3 章 | 过程宏为何独立 crate、跨编译器如何稳定、如何精准标红 | `proc_macro::bridge` 40 B `Buffer` RPC、`proc-macro2`/`syn`/`quote` | `cargo test`、`trybuild` |
| 第 4 章 | 过程宏为何拖慢 `cargo check`、TT Muncher 为何二次方、`rust-analyzer` 如何隔离 | 四段成本、`-Zmacro-stats`、TT Muncher 算术、`salsa` + `proc-macro-srv` | `cargo build --timings`、`-Zmacro-stats` |
| 第 5 章 | 真实生态踩过哪些预编译、内存破坏与 IDE 崩溃坑 | `serde_derive` 1.0.172–1.0.183、`zerovec-derive`、`better-macro`、`rust-analyzer` | `cargo audit`、`cargo deny` |
| 第 6 章 | 值班排查编译变慢、展开膨胀或审三方过程宏怎么做 | 12 项量化核查、特性门裁剪与安全门禁 | `cargo tree`、`cargo audit`、`miri` |

---

## 第 1 章 · 展开管线与 `macro_rules!` 匹配器：`AstFragment`、NFA 状态机与双作用域

Rust 宏嵌在词法解析之后、HIR 降级之前：每次展开产出的令牌流都立刻交由 Rust 解析器按调用槽位检验为合法 AST 片段，并在同一循环中与名称解析器交替驱动 [[4]](https://rustc-dev-guide.rust-lang.org/macro-expansion.html)。

### 1.1 定点展开管线、`AstFragmentKind` 分界与递归折半护栏

在 Rust 1.91.1 的 `compiler/rustc_expand/src/expand.rs` 中，`MacroExpander::expand_crate` 经 `fully_expand_fragment` 对整个 crate 执行定点循环 [[12]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_expand/src/expand.rs)：

1. **占位收集**：`collect_invocations` 遍历当前 `AstFragment`，把 `Bang`（`foo!()`）、`Attr`（`#[attr]`）、`Derive`（`#[derive(...)]`）和 `GlobDelegation` 四类 `Invocation` 抽入栈中，在原 AST 填入带专用 `NodeId` 的占位节点。
2. **解析与重试**：调用 `resolve_imports()` 推进模块导入后，由 `Resolver::resolve_macro_invocation` 查找目标 `SyntaxExtension`。若依赖前序宏尚未展开，返回 `Err(Indeterminate)` 并暂存进 `undetermined_invocations` 待下轮重试。
3. **派生优先与递归入栈**：命中扩展后执行 `expand_invoc`；若该节点挂有 `#[derive(...)]`，先展开派生再处理产物中收集到的嵌套宏，展开片段按深度归入 `expanded_fragments[depth - 1]`。
4. **零进展恢复与倒序回填**：若整轮 `progress == false`，开启 `force = true` 报告未解析错误并填入 `DummyResult`（如 `ExprKind::Err`）继续诊断；队列清空后由 `PlaceholderExpander` 按深度倒序将展开片段回填回原 AST。

![rustc 定点宏展开：占位收集、解析重试与折半止损](assets/22-macros-decl-proc/fig-02.svg)

`expand.rs` 经 `ast_fragments!` 定义了 20 种 `AstFragmentKind` 变体，按 `supports_macro_expansion()` 分为三组（`calc/22.py` 核对）：

| 类别 | 变体数 | `AstFragmentKind` 变体 | 展开约束 |
|---|---:|---|---|
| 宏展开 + 内部属性 | 6 种 | `Items`、`TraitItems`、`ImplItems`、`TraitImplItems`、`ForeignItems`、`Crate` | 可生成 0..N 个项，允许 `#![attr]` |
| 宏展开、无内部属性 | 6 种 | `OptExpr`、`Expr`、`MethodReceiverExpr`、`Stmts`、`Ty`、`Pat` | 表达式/类型/模式为单节点，语句为 `SmallVec` |
| 仅可属性标注 | 8 种 | `Arms`、`ExprFields`、`PatFields`、`GenericParams`、`Params`、`FieldDefs`、`Variants`、`WherePredicates` | 仅支持 `#[cfg]` 等属性，不可在槽位内直接调用 `mac!()` |

因此无法在 `struct Foo { my_fields!() }` 内部直接展开字段——`FieldDefs` 落在不支持宏展开的 8 种变体中，宏需包裹完整 `struct` 项（落于 `Items`）。

防失控递归由 `compiler/rustc_interface/src/limits.rs:38` 设定默认 `recursion_limit = 128`。`expand.rs:722-737` 在深度首次越过 128 时报 `RecursionLimitReached` 并给出翻倍建议 `#![recursion_limit = "256"]`，同时将内部 `reduced_recursion_limit` 设为 `recursion_limit / 2`；后续再次触顶会沿 128 → 64 → 32 → 16 → 8 → 4 → 2 → 1 → 0 的 8 步折半阶梯迅速收口（`calc/22.py`），防止单处死循环引发诊断雪崩：

```rust
// compiler/rustc_expand/src/expand.rs (Rust 1.91.1 第 722-737 行节选)
let recursion_limit = match self.cx.reduced_recursion_limit {
    Some((limit, _)) => limit,
    None => self.cx.ecfg.recursion_limit, // 默认 Limit::new(128)
};
if !recursion_limit.value_within_limit(self.cx.current_expansion.depth) {
    let guar = match self.cx.reduced_recursion_limit {
        Some((_, guar)) => guar,
        None => self.error_recursion_limit_reached(), // 建议 limit * 2 = 256
    };
    self.cx.reduced_recursion_limit = Some((recursion_limit / 2, guar));
    return ExpandResult::Ready(invoc.fragment_kind.dummy(invoc.span(), guar));
}
```

### 1.2 `macro_rules!` 扁平 NFA 匹配器、16 B 游标与不透明转发

Rust 1.91.1 的 `compiler/rustc_expand/src/mbe/macro_parser.rs` 文件头明确说明：`macro_rules!` 匹配器采用限定在有限自动机范围内的 NFA（而非 Earley 解析器），仅在命中 `$e:expr` 等具名非终结符时回调主 Rust 解析器 [[13]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_expand/src/mbe/macro_parser.rs)。

定义编译阶段，`compute_locs` 把嵌套规则展平为连续数组 `Vec<MatcherLoc>`：定界符拆成显式开闭令牌，重复序列 `$(...)*` 首部写 `Sequence { idx_first_after, ... }`，尾部写 `SequenceSep` 与回跳下标 `idx_first`，末尾放 `Eof`。匹配推进仅维护 `cur_mps`（epsilon 转移）、`eof_mps`（结束态）、`bb_mps`（等待主解析器的非终结符线程）与 `next_mps`（字面令牌线程）。为压低 Kleene 分叉克隆开销，单条线程 `MatcherPos` 被静态断言锁死在 16 B（`static_assert_size!(MatcherPos, 16)`）：8 B 下标 `idx: usize` 加 8 B `matches: Rc<Vec<NamedMatch>>`，试探分支零拷贝共享 `Rc`，写入时经 `Rc::make_mut` 写时复制。

![macro_rules! 扁平 NFA 与 16 B 游标](assets/22-macros-decl-proc/fig-03.svg)

这套 NFA 带来两条常见边界 [[1]](https://doc.rust-lang.org/reference/macros-by-example.html)：

- **零前瞻与本地歧义**：引擎逐令牌推进且不前瞻。规则 `($($i:ident)* $j:ident)` 遇到输入 `error` 时，`bb_mps` 同时存在两条非终结符线程，即便下一个令牌就是 `)`，编译器仍报 `local ambiguity`。同时每种非终结符后继令牌（FOLLOW 集合）受静态限制（如 `$e:expr` 仅允许后接 `=>`、`,`、`;`），防止未来语言语法演进破坏既有宏。
- **不透明 AST 片段转发**：上游用 `$e:expr` 捕获 `3` 并转发给 `bar!($e)` 时，`3` 已被折叠为不透明 `NtExpr` 节点，下游字面模式 `(3)` 无法再拆开匹配。15 种片段指示符中仅 `ident`、`lifetime` 与 `tt` 在转发后保留原始令牌形态，可被下游字面规则二次解构。

### 1.3 15 种片段指示符的 Edition 演进与双作用域

声明宏共支持 15 种片段指示符：`block`、`expr`、`expr_2021`、`ident`、`item`、`lifetime`、`literal`、`meta`、`pat`、`pat_param`、`path`、`stmt`、`tt`、`ty`、`vis` [[1]](https://doc.rust-lang.org/reference/macros-by-example.html)。兼容性按定义所在 crate 的 Edition 判定：Edition 2021 让 `$p:pat` 匹配顶层或模式 `A | B` 并增设 `pat_param` 保留旧行为；Edition 2024 将 Rust 1.59 的 `_` 赋值与 Rust 1.79 的 `const { ... }` 块纳入 `$e:expr`，同时提供 `$e:expr_2021` 避免抢占既有 `(const $e:expr)` 规则 [[11]](https://doc.rust-lang.org/edition-guide/rust-2024/macro-fragment-specifiers.html)。

名称查找在 `compiler/rustc_resolve/src/macros.rs` 中保留文本与路径双作用域：无限定调用先按源码先后沿 `MacroRulesScope` 回溯，未命中再查模块路径；限定路径调用直接走路径作用域 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_resolve/src/macros.rs)。解析器用 `&'ra Cell<MacroRulesScope<'ra>>` 在宏调用展开完毕后就地覆写 `Invocation(invoc_id)` 节点，避免模块内大量派生与宏调用把作用域链拖成线性增长瓶颈。自 Rust 1.30 起，跨 crate 宏经 `#[macro_export]` 与 `use` 导入，辅以 `$crate::` 取代早年全局 `#[macro_use]` [[9]](https://blog.rust-lang.org/2018/10/25/Rust-1.30.0/)。

---

## 第 2 章 · 卫生性与 `Span` 编码：`SyntaxContext`、三档透明度与 8 B 压缩布局

宏把“定义处”与“调用处”的令牌拼入同一语法树后，标识符可见性完全由每个令牌 `Span` 内嵌的卫生上下文裁定。

### 2.1 标记链模型、`SyntaxContext(u32)` 与 `!Ord` 增量约束

`compiler/rustc_span/src/hygiene.rs` 借鉴 Matthew Flatt 等人（2012）发表于 JFP 的标记集合模型 [[5]](https://doi.org/10.1017/S0956796812000093)[[15]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_span/src/hygiene.rs)，把展开链压缩为 4 B 句柄 `SyntaxContext(u32)`，指向全局 TLS 表 `HygieneData` 中的 `SyntaxContextData`：

```rust
// compiler/rustc_span/src/hygiene.rs (Rust 1.91.1 第 51-78 行节选)
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct SyntaxContext(u32);
impl !Ord for SyntaxContext {}        // 阻断增量编译依赖分配序号 (#90317)
impl !PartialOrd for SyntaxContext {}

struct SyntaxContextData {
    outer_expn: ExpnId,               // 最内层展开 ID (CrateNum + ExpnIndex)
    outer_transparency: Transparency, // 该层透明度档位
    parent: SyntaxContext,            // 父上下文
    opaque: SyntaxContext,            // 预缓存：仅留 Opaque 标记
    opaque_and_semiopaque: SyntaxContext, // 预缓存：留 Opaque + SemiOpaque
    dollar_crate_name: Symbol,        // 当前上下文 $crate 解析目标
}
```

转录器（`mbe/transcribe.rs`）吐出宏体自带令牌时，`Marker` 调用 `apply_mark(expand_id, transparency)` 压入新标记，而调用方传入的元变量实参保留原 `SyntaxContext`。由于访问 TLS 表带锁，`Marker` 内置 `FxHashMap<SyntaxContext, SyntaxContext>` 缓存，单宏体命中率接近 100%。`SyntaxContext` 与 `LocalExpnId` 均显式否定 `!Ord`/`!PartialOrd`（`#90317`），防止遍历次序分配的序号渗入排序键破坏增量指纹 `ExpnHash(Fingerprint)`。

### 2.2 `Transparency` 三档透明度与过程宏防御写法

`hygiene.rs` 的 `Transparency` 三档划定标识符解析落点 [[15]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_span/src/hygiene.rs)：

- **`Transparent`（调用点解析）**：全部标识符在宏调用处解析。Rust 1.29 稳定的 `proc_macro::Span::call_site()` 即属此档，默认过程宏无卫生性，易与调用方同名绑定冲突。
- **`SemiOpaque`（混合卫生）**：`macro_rules!` 与 Rust 1.45 稳定的 `Span::mixed_site()` 落于此档 [[10]](https://blog.rust-lang.org/2020/07/16/Rust-1.45.0/)。局部变量、循环标签与 `$crate` 按定义点解析（内部临时变量绝不撞上调用方同名变量），函数、类型、模块、字段与方法仍按调用点解析。
- **`Opaque`（定义点解析）**：全部标识符按定义点解析，对应 Nightly `decl_macro`（Macros 2.0 `macro` 关键字）与 `Span::def_site()`（`#54724`）。

![三档卫生性解析域：变量与项在定义处或调用处分流](assets/22-macros-decl-proc/fig-04.svg)

跨 crate 分发宏代码的三条卫生防线 [[2]](https://doc.rust-lang.org/reference/procedural-macros.html)：标准库类型一律写绝对路径（`::core::result::Result` 而非 `Result`，防调用方自定义别名遮蔽）；Trait 调用写成完全限定形式（`::core::fmt::Display::fmt(val, f)`）；过程宏局部绑定选用 `Span::mixed_site()` 并把辅助 `use` 封进匿名 `const _: () = { ... };` 块。

### 2.3 `Span` 8 B 四态压缩编码与 16 B `SpanData` 算术

编译器 AST/HIR/MIR 节点普遍携带位置跨度。Rust 1.91.1 的 `compiler/rustc_span/src/span_encoding.rs` 把 16 B `SpanData`（4 B `lo` + 4 B `hi` + 4 B `ctxt` + 4 B `parent`）压成 8 B `Span`（`u32 lo_or_index` + `u16 len_with_tag_or_marker` + `u16 ctxt_or_parent_or_marker`），节省 50.0% 内存（`calc/22.py`），并分四种位段形态 [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_span/src/span_encoding.rs)：

| 编码形态 | `lo_or_index` (32b) | `len_with_tag` (16b) | `ctxt_or_parent` (16b) | 命中域与查表开销 |
|---|---|---|---|---|
| `InlineCtxt` | 偏移 `lo`（上限 4 GiB） | `bit 15 = 0`，`len` ≤ 32,766 B | 内联 `ctxt` ≤ 32,766 | 99.9%+ 源码跨度命中，0 次查表 |
| `InlineParent` | 偏移 `lo`（上限 4 GiB） | `bit 15 = 1`（`PARENT_TAG`），`len` ≤ 32,766 B | 内联 `parent` ≤ 32,766 | 根上下文增量父节点，0 次查表 |
| `PartiallyInterned` | `SpanInterner` 下标 | `0xFFFF`（`BASE_LEN_INTERNED_MARKER`） | 内联保留 `ctxt` ≤ 32,766 | 跨度超 32,766 B；查 `ctxt` 仍免锁 |
| `Interned` | `SpanInterner` 下标 | `0xFFFF` | `0xFFFF` | `ctxt > 32,766` 或双非零，全量查表 |

![Span 四态 8 B 压缩编码：把 16 B 位置数据压半](assets/22-macros-decl-proc/fig-05.svg)

源码注释记录：早期 4 B `Span` 仅能内联 80%–90%，大 crate 频繁查表更慢；8 B 编码让 32 位 `lo` 支持单 crate 4 GiB 无悬崖，15 位 `MAX_LEN = 32,766` 覆盖 99.99%+ 令牌，且 `rustc-perf` 基准集中常规 `ctxt` 从未超 15 位。即便巨型宏退化为 `PartiallyInterned`，卫生查询依旧内联免锁。

---

## 第 3 章 · 过程宏运行时桥接：`proc_macro` C-ABI 桥与 `proc-macro2`/`quote`/`syn` 实战

过程宏是运行在编译期的普通 Rust 函数，统一收口为 `TokenStream -> TokenStream` [[2]](https://doc.rust-lang.org/reference/procedural-macros.html)。

### 3.1 `proc_macro` 独立编译与 40 B C-ABI `Buffer` RPC 桥

声明 `[lib] proc-macro = true` 后，Cargo 按宿主机架构编译共享动态库（`.so`/`.dylib`/`.dll`），由 `rustc` 在宏展开期经 `dlopen` 载入执行。为屏蔽编译动态库与加载它的 `rustc` 之间潜在的 Rust ABI 差异（如编译器自举 `stage0`/`stage1` 互调），`library/proc_macro/src/bridge/mod.rs`（Rust 1.91.1）在核心模块加 `#![deny(unsafe_code)]`/`#![forbid(unsafe_code)]` 并构建了 C-ABI RPC 桥 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/proc_macro/src/bridge/mod.rs)：

- **40 B `#[repr(C)] Buffer`**：位于 `bridge/buffer.rs`，含 5 个 64 位字段（`data`、`len`、`capacity`、`reserve: extern "C" fn`、`drop: extern "C" fn`，`calc/22.py` 核对严格 40 B），确保谁分配就由谁的分配器扩容释放。
- **两类整型句柄与 `with_api!` 编解码**：`TokenStream`/`FreeFunctions` 归 `'owned` 句柄，`Span`/`Symbol` 归 `'interned` 句柄。客户端仅持整型 ID，调用 `into_trees`/`Span::join` 时经 `BridgeConfig` 的 C 闭包 `dispatch` 序列化发回 `proc_macro_server.rs` 同步取回结果。
- **跨线程管道与异常边界**：`compiler/rustc_expand/src/proc_macro.rs` 的 `CrossThread` 策略用一对 `std::sync::mpsc::sync_channel(1)` 传递 `Buffer`。动态库内 `panic` 由 `catch_unwind` 转为编译报错，但死循环或 `unsafe` 段错误会直接挂死或击穿 `rustc`。

![过程宏 C-ABI 桥接与 syn/quote 展开时序](assets/22-macros-decl-proc/fig-06.svg)

三类过程宏挂载语义不同：派生宏（`#[proc_macro_derive]`，Rust 1.15）在原类型后追加新项并支持辅助属性；属性宏（`#[proc_macro_attribute]`，Rust 1.30）接收 `(attr, item)` 两段流并替换原项；函数过程宏（`#[proc_macro]`，Rust 1.30 项位 / Rust 1.45 全位置）替换调用处任意合法片段。

### 3.2 `proc-macro2`、`quote`、`syn` 三件套与 `serde_derive` 架构

标准库 `proc_macro` 仅暴露 `TokenTree` 四变体（`Group`/`Ident`/`Punct`/`Literal`），无 AST 解析器且在 `cargo test` 下调用即 panic。David Tolnay 的三件套构成事实标准：

- **`proc-macro2`** [[18]](https://github.com/dtolnay/proc-macro2)：双后端包装 `TokenStream`/`Span`——宏展开期零成本委托 `proc_macro`，在 `build.rs` 与单元测试中切到纯 Rust `fallback` 后端，使展开逻辑能直接跑 `cargo test`。
- **`syn`** [[20]](https://github.com/dtolnay/syn)：基于 `fn(ParseStream) -> syn::Result<T>` 的递归下降解析器，提供 `DeriveInput`/`ItemFn`/`Expr` 等强类型 AST。`syn` 2.0 用 Cargo feature 严控体积：默认仅开 `derive`/`parsing`/`printing`/`clone-impls`/`proc-macro`，仅在需要解析完整函数体与复杂表达式时开启 `full`。
- **`quote`** [[19]](https://github.com/dtolnay/quote)：准引用宏 `quote!` 借 `ToTokens` 与 `#(#xs),*` 拼装令牌流，`quote_spanned! { field.span() => ... }` 把编译报错红线精准锚定到用户字段。

工业范本见 `serde_derive` 与 `proc-macro-workshop`（含 `derive(Builder)`、`derive(CustomDebug)`、`seq!`、`#[sorted]`、`#[bitfield]` 5 个工业题） [[21]](https://github.com/dtolnay/proc-macro-workshop)：`serde_derive` 先用 `syn` 解析并收集全部属性错误（避免遇错即 panic），再映射到内部中间模型 `Container`/`Field`，最后把带泛型边界的 `Serialize`/`Deserialize` 封入 `const _: () = { ... };`。

### 3.3 完整手写 `#[derive(Display)]` 与展开结果

下方为可直接单测的 `#[derive(Display)]` 核心实现，展示泛型边界自动追加、`#[display(skip)]` 属性校验、`quote_spanned!` 字段级报错定位与 `::core::` 绝对路径防遮蔽：

```rust
// my_display_derive/src/lib.rs (Cargo.toml: [lib] proc-macro = true)
use proc_macro::TokenStream;
use proc_macro2::TokenStream as TokenStream2;
use quote::{quote, quote_spanned};
use syn::spanned::Spanned;
use syn::{Data, DeriveInput, Error, Fields, GenericParam, parse_quote};

#[proc_macro_derive(Display, attributes(display))]
pub fn derive_display(input: TokenStream) -> TokenStream {
    let ast = syn::parse_macro_input!(input as DeriveInput);
    expand_display(ast).unwrap_or_else(Error::into_compile_error).into()
}

fn expand_display(mut ast: DeriveInput) -> syn::Result<TokenStream2> {
    let name = &ast.ident;
    let name_str = name.to_string();
    for param in &mut ast.generics.params {
        if let GenericParam::Type(tp) = param {
            tp.bounds.push(parse_quote!(::core::fmt::Display));
        }
    }
    let (impl_g, ty_g, where_c) = ast.generics.split_for_impl();
    let fields = match &ast.data {
        Data::Struct(s) => match &s.fields {
            Fields::Named(n) => &n.named,
            other => return Err(Error::new_spanned(other, "Display requires named structs")),
        },
        _ => return Err(Error::new_spanned(&ast.ident, "Display only supports structs")),
    };
    let mut parts = Vec::new();
    for field in fields {
        let mut skip = false;
        for attr in &field.attrs {
            if attr.path().is_ident("display") {
                attr.parse_nested_meta(|m| {
                    if m.path.is_ident("skip") { skip = true; Ok(()) }
                    else { Err(m.error("expected `#[display(skip)]`")) }
                })?;
            }
        }
        if skip { continue; }
        let ident = field.ident.as_ref().expect("named field");
        let label = ident.to_string();
        let sep = if parts.is_empty() { "" } else { ", " };
        parts.push(quote_spanned! { field.span() =>
            ::core::write!(__f, concat!(#sep, #label, "="))?;
            ::core::fmt::Display::fmt(&self.#ident, __f)?;
        });
    }
    Ok(quote! {
        #[automatically_derived]
        impl #impl_g ::core::fmt::Display for #name #ty_g #where_c {
            fn fmt(&self, __f: &mut ::core::fmt::Formatter<'_>) -> ::core::fmt::Result {
                ::core::write!(__f, concat!(#name_str, "("))?;
                #(#parts)*
                ::core::write!(__f, ")")
            }
        }
    })
}
```

对 `#[derive(Display)] struct Metric<T> { name: &'static str, value: T, #[display(skip)] tag: u8 }` 跑 `cargo expand`，展开产物如下（附 `#[automatically_derived]` 抑制 `clippy` 误报，若 `T` 未实现 `Display`，红线因 `quote_spanned!` 直接落在 `value: T` 字段）：

```rust
#[automatically_derived]
impl<T: ::core::fmt::Display> ::core::fmt::Display for Metric<T> {
    fn fmt(&self, __f: &mut ::core::fmt::Formatter<'_>) -> ::core::fmt::Result {
        ::core::write!(__f, concat!("Metric", "("))?;
        ::core::write!(__f, concat!("", "name", "="))?;
        ::core::fmt::Display::fmt(&self.name, __f)?;
        ::core::write!(__f, concat!(", ", "value", "="))?;
        ::core::fmt::Display::fmt(&self.value, __f)?;
        ::core::write!(__f, ")")
    }
}
```

---

## 第 4 章 · 编译成本量化与 IDE 边界：声明宏 vs 过程宏、`-Zmacro-stats` 与 `rust-analyzer`

宏的代价几乎全数兑现在编译耗时与 IDE 响应延迟上。定量拆解这些成本，才能在声明宏、过程宏与 `build.rs` 间做理性取舍。

### 4.1 四段编译成本、`-Zmacro-stats` 实测与 100 结构体模型

Nicholas Nethercote（2025 年 6 月）将过程宏编译成本分为四段：(1) 编译过程宏 crate 本身；(2) 编译其传递依赖（`proc-macro2`/`syn`/`quote`）；(3) 执行宏调用；(4) 编译展开生成的 Rust 代码 [[23]](https://nnethercote.github.io/2025/06/26/how-much-code-does-that-proc-macro-generate.html)。前两段即使执行 `cargo check` 也需走完完整代码生成与链接，直接打断 Cargo 流水线编译——普通库只要吐出 `.rmeta` 即可放行下游，过程宏动态库完成前所有下游全部阻塞，在 `--timings` 图上留下 `syn`/`serde` 形 CPU 空洞 [[24]](https://matklad.github.io/2021/09/04/fast-rust-builds.html)。且工作区只要有一处启用 `syn/full`，Feature Unification 便把整个依赖图的 `syn` 统一升档（见 [RS-21](./21-cargo-crates-mvs.md)）。

第 4 段成本同时拖慢冷构建与每次增量重编。Rust 1.91.1 在 `rustc_expand/src/stats.rs` 内置 Nightly `-Zmacro-stats`。下表汇总 Nethercote 对 4 行 `struct Point { x: i32, y: i32 }` 与单个 `#[tracing::instrument]` 函数的实测，并由 `calc/22.py` 外推至 100 个定义：

| 宏 / 派生调用（实测基线） | 单次行数 | 单次字节 | 100 个总行数 | 100 个总字节 | 说明 |
|---|---:|---:|---:|---:|---|
| `#[derive(Copy)]` | 2 行 | 64 B | 200 行 | 6.2 KiB | 内置空标记 Trait |
| `#[derive(Debug)]` | 8 行 | 269 B | 800 行 | 26.3 KiB | 内置派生（2–12 行） |
| `#[derive(PartialOrd)]` | 12 行 | 440 B | 1,200 行 | 43.0 KiB | 内置派生最重档 |
| `#[derive(serde::Serialize)]` | 23 行 | 1,002 B | 2,300 行 | 97.9 KiB | 字段序列化体量可控 |
| `#[derive(arbitrary::Arbitrary)]`（含辅助宏） | 120 行 | 5,376 B | 12,000 行 | 525.0 KiB | 自身 81 行 + `thread_local!` 系 39 行 |
| `#[derive(serde::Deserialize)]` | 159 行 | 8,622 B | 15,900 行 | 842.0 KiB | 行数 6.9× / 字节 8.6× 于 `Serialize` |
| `#[tracing::instrument]` + `tracing::debug!` | 232 行 | 9,598 B | 23,200 行 | 937.3 KiB | 级联 20 个辅助宏（`valueset!` 46 行） |

Nethercote 记录的一处约 100,000 行重度过程宏项目在展开后体量翻 3 倍以上；用 `-Zmacro-stats` 剔除非必要派生并替换重型宏后，编译耗时降约 20% [[23]](https://nnethercote.github.io/2025/06/26/how-much-code-does-that-proc-macro-generate.html)。

下表由 `calc/22.py` 给出 100 个 `Display` 结构体（每结构体 18 行 / 520 B，共 1,800 行 / 50.8 KiB）在 `macro_rules!` 与过程宏间的冷热构建示意对比模型：

| 方案（100 个 `Display` 结构体，示意模型） | 冷构建 dylib 税 | 100 次展开 | 产物编译 | 冷构建总计 | dylib 占比 | 单文件增量 |
|---|---:|---:|---:|---:|---:|---:|
| `macro_rules!`（零独立 crate） | 0.0 ms | 8.0 ms | 40.0 ms | 48.0 ms | 0.0% | 0.48 ms |
| 过程宏（`syn` 默认 `derive`） | 4,200.0 ms | 35.0 ms | 40.0 ms | 4,275.0 ms | 98.2% | 0.75 ms |
| 过程宏（工作区统一 `syn/full`） | 10,500.0 ms | 35.0 ms | 40.0 ms | 10,575.0 ms | 99.3% | 0.75 ms |

冷构建下引入一套 `syn` 过程宏会把 100 个简单模板的构建放大 89.1× 至 220.3×（98.2%–99.3% 耗在宿主机动态库）；增量编辑时动态库已缓存，差距收窄至 0.27 ms，瓶颈转为展开代码体量。David Tolnay 的 `watt` 曾尝试用预编译 WebAssembly 压缩前两段成本（约 3.0 s 共享运行时加 0.3 s/垫片；`calc/22.py` 折算 5 个宏 crate 可将冷构建从 15,300 ms 压至 4,500 ms，省 70.6%），但因 Wasm 执行开销与预编译字节码审计顾虑未成主流 [[22]](https://github.com/dtolnay/watt)。

### 4.2 TT Muncher 的二次方令牌重传算术

声明宏虽无动态库税，但逐令牌递归剥离的 TT Muncher（每次剥 $`k = 1`$ 个令牌并把 `$($tail:tt)*` 传回自身）会反复克隆重传剩余序列。对长度 $`N`$ 的输入，总深度等于 $`N`$，累计处理令牌量为二次方：

$$
T_{\text{munch}}(N, 1) = \sum_{i=1}^{N} i = \frac{N(N + 1)}{2}
$$

由 `calc/22.py` 对比单遍 Kleene `$(...)*`、`k = 1` 与 `k = 8` 批量剥离：

| 输入 $`N`$ | Kleene 令牌 | `k=1` 深度 | 撞 128 限 | `k=1` 累计令牌 | 放大倍数 | `k=8` 深度 | `k=8` 累计令牌 | 相对 `k=1` 削减 |
|---:|---:|---:|---|---:|---:|---:|---:|---:|
| 32 | 32 | 32 | 否 | 528 | 16.5× | 4 | 80 | 6.6× |
| 64 | 64 | 64 | 否 | 2,080 | 32.5× | 8 | 288 | 7.2× |
| 128 | 128 | 128 | 边界 | 8,256 | 64.5× | 16 | 1,088 | 7.6× |
| 256 | 256 | 256 | 超限 | 32,896 | 128.5× | 32 | 4,224 | 7.8× |
| 512 | 512 | 512 | 超限 | 131,328 | 256.5× | 64 | 16,640 | 7.9× |

输入达 512 令牌时，`k = 1` 既撞穿 128 上限又重传 131,328 令牌（256.5×）。优化路径依次为：优先改单遍 `$(...)*`；需递归时加 8 元/16 元批量臂将深度压低 8×；复杂语法解析直接改用 $`O(N)`$ 原生代码的过程宏。

### 4.3 `rust-analyzer` 的 IDE 边界与元编程选型矩阵

`matklad`（2020）在《Three Architectures for a Responsive IDE》指出，按文件并行的 Map-Reduce 索引挡不住 `bitflags!` 跨文件展开新类型，而 C++ 头文件快照不适用于多文件 crate 且宏展开与名称解析定点耦合的 Rust [[25]](https://rust-analyzer.github.io/blog/2020/07/20/three-architectures-for-responsive-ide.html)。因此 `rust-analyzer` 放弃复用批处理导向的 `rustc` 内部接口，改用三层自建架构 [[26]](https://github.com/rust-lang/rust-analyzer/blob/master/docs/book/src/contributing/architecture.md)：`rowan` 无损容错红绿语法树（`crates/syntax`）；`salsa` 细粒度增量查询加 `ItemTree` 防火墙（编辑函数体不触发全 crate 宏重展开）；以及双轨宏引擎——声明宏由 `crates/mbe` 在进程内毫秒级增量展开，过程宏则隔进随 `rustc` 工具链分发的独立子进程 `proc-macro-srv-cli` 经 IPC 通信，防坏宏 panic 或 segfault 拖垮整个 IDE。

![声明宏、三类过程宏与 build.rs 六维横向对照](assets/22-macros-decl-proc/fig-07.svg)

选型阶梯清晰：优先 Trait/泛型/`const fn`；固定模板且不读结构体字段选无递归 `macro_rules!`；外部 Proto/OpenAPI/SQL 架构批量生成走 `build.rs`（详见 [RS-21](./21-cargo-crates-mvs.md)）；仅在需要字段反射、属性重写或复杂内嵌 DSL 时编写 `proc-macro` crate。

![Rust 元编程选型三问：先泛型再声明宏最后过程宏](assets/22-macros-decl-proc/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：预编译供应链、内存破坏与展开退化

过程宏把代码执行提前到 `cargo build` 与 IDE 保存文件的瞬间，供应链投毒、宏生成 `unsafe` 的布局破缺与 IDE 崩溃均在真实 Rust 生态留下公开记录。

### 5.1 【公开事故】`serde_derive` 1.0.172–1.0.183 预编译二进制风波（2023-07～08）

- **时间与症状**：2023 年 7 月下旬起，`serde_derive` 自 `1.0.172` 起连续 12 个版本（历时约 4 周）随包分发预编译的 `x86_64-unknown-linux-gnu` 原生二进制，试图跳过源码编译 `syn`/`quote`/`proc-macro2` [[27]](https://github.com/serde-rs/serde/issues/2538)。7 月 25 日 Bazel `rules_rust` 用户在 `serde#2530` 报告构建因找不到二进制而 panic；7 月 27 日 Fedora 打包维护者在 `serde#2538` 指出发行版政策禁止再分发不透明预编译二进制且缺乏源码回退开关。
- **根因**：直接诱因是过程宏冷构建串行税，但在 Cargo/crates.io 缺乏原生可复现预编译格式与验签前，向普通 crate 塞入预编译 ELF 同时击穿非 Cargo 构建系统兼容性、源码可审计性与可复现构建底线，迫使大量下游临时锁死 `=1.0.171` 或在 `cargo-deny` 设禁令。
- **处置**：2023 年 8 月 21 日维护者发布 `serde` / `serde_derive` `v1.0.184`，移除预编译二进制并恢复全平台源码构建，声明等待 Cargo/crates.io 一等支持后再行演进 [[28]](https://github.com/serde-rs/serde/releases/tag/v1.0.184)。
- **遗留与教训**：编译提速不能以牺牲可复现性与可审计性为代价，现阶段仍依靠依赖缓存、裁剪 `syn` 特性门与减少冗余派生控制构建耗时。

### 5.2 【公开事故】`zerovec-derive` 布局重排内存破坏（2024-07）与 `better-macro` 编译期执行（2021-07）

- **时间与症状**：2024 年 7 月 1 日上报、7 月 8 日发布 `RUSTSEC-2024-0346`：ICU4X 旗下 `zerovec-derive`（`< 0.9.7` 及 `0.10.0–0.10.2`）在 `rustc 1.80.0-beta` 下触发非法内存访问 [[29]](https://rustsec.org/advisories/RUSTSEC-2024-0346.html)。另一起 `RUSTSEC-2021-0077`（`CVE-2021-38196`，2021 年 7 月 26 日）记录伪装包 `better-macro` 在 `better_macro::println` 中演示编译期任意代码执行，运行编译即触发宿主机外部操作 [[30]](https://rustsec.org/advisories/RUSTSEC-2021-0077.html)。
- **根因**：`zerovec-derive` 生成的结构体仅标 `#[repr(packed)]` 却写出依赖源码字段顺序的 `unsafe` 访问；`rust-lang/rust#125360` 在 Rust 1.80-beta 启动 `#[repr(packed)]` 字段重排优化后，全部调用方安全代码瞬间退化为 UB。`better-macro` 则直指宿主机动态库与 `rustc` 共享操作系统全权限且无沙箱的本质（2026 年 8 月 crates.io 亦出现仿冒 `proc-macro` 命名的恶意投毒包）。
- **处置**：`zerovec-derive` 于 `0.9.7` 和 `0.10.3` 改为 `#[repr(C, packed)]` 锁定字段序；`better-macro` 入库 `cargo audit` 拦截。
- **遗留与教训**：生成 `unsafe` 的宏需按高危 `unsafe` 源码在 `rustc +beta` 与 Miri 下回归验证；引入三方过程宏的安全审查等级等同于引入 `build.rs`。

### 5.3 【公开事故】`rust-analyzer` 绕开 `rustc` 内部耦合与跨进程隔离过程宏（2020–2025）

- **背景与症状**：早期 RLS 直接包装批处理 `rustc`，交互延迟动辄数秒且容错极差；早期将过程宏动态库直载进 IDE 进程的做法在坏宏段错误或 ABI 失配时会瞬间击崩语言服务器 [[25]](https://rust-analyzer.github.io/blog/2020/07/20/three-architectures-for-responsive-ide.html)[[26]](https://github.com/rust-lang/rust-analyzer/blob/master/docs/book/src/contributing/architecture.md)。
- **根因**：`rustc` 前端面向全量吞吐且解析/展开/名称解析强耦合，难将复杂度压至 $`O(\text{单次编辑})`$；过程宏动态库既绑定不稳定内部桥接 ABI，又可能因非确定性副作用污染 `salsa` 缓存。
- **处置**：`rust-analyzer` 彻底独立于 `rustc` 内部 API，用 `rowan` + `salsa` + `crates/mbe` 重建增量前端，并把过程宏隔离到随工具链分发的 `proc-macro-srv` 子进程中通过 IPC 调用——坏宏崩溃仅杀子进程、主进程自动恢复；其自身 20 万行加 100 万行依赖的 CI 整体可在约 8 分钟内完成 [[24]](https://matklad.github.io/2021/09/04/fast-rust-builds.html)[[26]](https://github.com/rust-lang/rust-analyzer/blob/master/docs/book/src/contributing/architecture.md)。
- **遗留与教训**：自研过程宏在 IDE 报未展开时，依次核查外部非确定性状态、是否已跑 `cargo check` 生成动态库以及 `proc-macro-srv` 工具链版本一致性。

![过程宏阻断 Cargo 流水线与 IDE 独立进程隔离](assets/22-macros-decl-proc/fig-09.svg)

### 5.4 【示意】512 令牌 TT Muncher 触顶与 100 结构体冷构建空洞推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/22.py` 复算得出）。

某网关服务用 `k = 1` TT Muncher 路由宏解析 512 个令牌，同时给 100 个消息结构体挂 `#[derive(serde::Serialize, serde::Deserialize, Display)]`，并在工作区测试工具中误开 `syn/full`：

1. 路由宏立刻撞穿默认 `recursion_limit = 128`；强行升至 512 后单次展开重传 131,328 个令牌（放大 256.5×）。改用 `k = 8` 批量剥离后深度降为 64 层（回到 128 护栏内），重传量压至 16,640 令牌（削减 7.9×）。
2. `syn/full` 经 Feature Unification 传染全工作区，使冷构建宿主机动态库耗时占 10,500.0 ms（占 `Display` 链 99.3%），阻塞全部下游；业务侧 100 个 `Deserialize` 再展开约 15,900 行 / 842.0 KiB 状态机代码（外加 `Serialize` 2,300 行 / 97.9 KiB），拖慢增量检查。
3. 拆离 `syn/full`、撤掉 60 个内部日志结构体的无用 `Deserialize` 并改用批量剥离后，冷构建关键路径与增量延迟同步收敛。

---

## 第 6 章 · Runbook：宏展开审计、编译关键路径排查与安全门禁

- [ ] **用 `cargo build --timings` 定位过程宏串行空洞**：CI 冷构建超基线 > 20% 或出现 > 3 s CPU 低谷时出甘特图；若过程宏动态库位于关键路径前段且占比 > 15%，先查特性统一与冗余派生。命令：`cargo clean && cargo build --timings`。机制：第 4.1 节 [[24]](https://matklad.github.io/2021/09/04/fast-rust-builds.html)。
- [ ] **审计 `syn/full` 是否经 Feature Unification 传染全工作区**：新增依赖前核对 `syn` 特性树，主链路仅需 `derive` 却出现 `full`（非预期阈值 = 0）即隔离源 crate。命令：`cargo tree -e features -i syn`。机制：第 3.2 / 4.1 节 [[20]](https://github.com/dtolnay/syn)。
- [ ] **用 `-Zmacro-stats` 量化单宏展开代码占比**：增量编译变慢时采集展开统计，单宏贡献 > 20% 展开行数或单次 > 150 行且复用 > 50 次时评估瘦身或替换。命令：`RUSTFLAGS="-Zmacro-stats" cargo +nightly build 2>&1 | rg -A 30 "MACRO EXPANSION STATS"`。机制：第 4.1 节 [[23]](https://nnethercote.github.io/2025/06/26/how-much-code-does-that-proc-macro-generate.html)。
- [ ] **核查宏展开后的 `unsafe` 与 `#[repr(packed)]` 布局**：涉及 `unsafe` 生成的派生宏合入前导出展开源码，确认裸 `#[repr(packed)]` 与未限定 `Result`/`Option` 数量为 0。命令：`cargo expand --lib <mod> | rg -n "unsafe|repr\(packed\)|\bResult\b"`。事故：`zerovec-derive` [[29]](https://rustsec.org/advisories/RUSTSEC-2024-0346.html)。
- [ ] **建立过程宏供应链与预编译拦截门禁**：CI 跑 `cargo audit` 与 `cargo deny`，拦截 `RUSTSEC-2024-0346`/`RUSTSEC-2021-0077` 及 `serde_derive` `1.0.172–1.0.183`（违规阈值 = 0），并清点全部 `proc-macro` 包清单做代码审查。命令：`cargo audit --deny warnings && cargo deny check advisories bans`。事故：`serde#2538` [[27]](https://github.com/serde-rs/serde/issues/2538)、`better-macro` [[30]](https://rustsec.org/advisories/RUSTSEC-2021-0077.html)。
- [ ] **排查 `recursion_limit` 放大与 TT Muncher 退化**：出现 `#![recursion_limit]` > 256 或 `expand_crate` 耗时 > 500 ms 时，消除 `k = 1` 递归剥离改用 `$(...)*` 或 `k = 8` 批量臂。命令：`rg -n "recursion_limit" src/ && cargo +nightly rustc -- -Ztime-passes 2>&1 | rg "expand_crate"`。机制：第 1.1 / 4.2 节 [[12]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_expand/src/expand.rs)。
- [ ] **升级 Edition 2024 前清查 `$x:expr` 与 `$p:pat` 规则**：扫描所有 `macro_rules!` 片段，若与 `const`/`_` 分支并列（潜在冲突阈值 = 0），改用 `$x:expr_2021` 或调整臂序。命令：`rg -n '\$[a-zA-Z0-9_]+:(expr|pat)\b' src/ && cargo fix --edition`。机制：第 1.3 节 [[11]](https://doc.rust-lang.org/edition-guide/rust-2024/macro-fragment-specifiers.html)。
- [ ] **核查过程宏绝对路径与同名遮蔽单测**：审查 `quote!` 模板全部标准库引用是否以 `::core::`/`::std::` 开头、局部绑定是否用 `Span::mixed_site()` 或匿名 `const _: ()`，同名遮蔽单测通过率需达 100%。命令：`rg -n "quote!\s*\{" crates/*-derive/src/`。机制：第 2.2 / 3.3 节 [[2]](https://doc.rust-lang.org/reference/procedural-macros.html)。
- [ ] **为自研过程宏补齐 `proc-macro2` 单测与 `trybuild` UI 测**：展开核心抽为 `proc_macro2::TokenStream` 纯函数，非法输入统一返回 `syn::Error::new_spanned`（裸 `unwrap`/`expect` 阈值 = 0）。命令：`cargo test -p <my-macro-crate>`。机制：第 3.2 / 3.3 节 [[18]](https://github.com/dtolnay/proc-macro2)[[21]](https://github.com/dtolnay/proc-macro-workshop)。
- [ ] **在 `rustc +beta` 与 Miri 下回归生成 `unsafe` 的宏**：夜间 CI 对展开含 `unsafe` 的宏跑 beta 通道与 Miri，检出任意 UB 或布局错位（阈值 = 0）即阻断合入。命令：`cargo +beta test && cargo +nightly miri test`。事故：`zerovec-derive` [[29]](https://rustsec.org/advisories/RUSTSEC-2024-0346.html)。
- [ ] **排查 `rust-analyzer` 宏未展开与 `proc-macro-srv` 错配**：IDE 报 `proc macro not expanded` 时核对工具链组件一致性、确认已跑 `cargo check` 构建宏动态库并排除隐式外部状态。命令：`rustup component list --installed | rg rust-analyzer && cargo check --all-targets`。事故：第 5.3 节 [[26]](https://github.com/rust-lang/rust-analyzer/blob/master/docs/book/src/contributing/architecture.md)。
- [ ] **本地复算本篇位段、TT Muncher 与膨胀阈值**：评审新增宏或评估重构收益前，运行复算脚本核对 128 折半阶梯、TT Muncher 倍数与百结构体规模。命令：`python3 calc/22.py`。

---

## 延伸阅读

本书相邻篇目：

- [RS-04｜所有权与借用｜Edition：2015 / 2018 / 2021 / 2024 的兼容与跃迁](./04-edition-2015-2018-2021-2024.md)：跨 Edition 宏片段语义切换与迁移流程。
- [RS-08｜类型与容器｜泛型、单态化与动态分派的代价](./08-generics-monomorphization.md)：过程宏生成的泛型 `impl` 在后端单态化阶段的体积与耗时放大。
- [RS-19｜内存与不安全｜裸指针、内存布局、MaybeUninit 与 Union](./19-unsafe-pointer-layout.md)：`#[repr(C)]` 与 `#[repr(packed)]` 字段重排规则。
- [RS-20｜编译器与规格｜MIR、borrow checker 与 Polonius](./20-mir-borrow-checker.md)：宏展开回填 AST 之后的 HIR/THIR/MIR 编译管线。
- [RS-21｜编译器与规格｜Cargo、crate 解算与 MVS 树](./21-cargo-crates-mvs.md)：Feature Unification 对 `syn` 特性的传染及 `build.rs` 构建脚本。

兄弟书相关篇目：

- [Go 源码长卷 · GS-01 编译前端](https://zyaochen.github.io/go-source-scroll/01-compile-frontend/) 与 [GS-04 编译指令与代码生成](https://zyaochen.github.io/go-source-scroll/04-directives-codegen/)：对照 Go 放弃语言内宏、采用 `go:generate` 的编译速度取舍。
- [SRE-Security · 16 供应链安全、SLSA 与 Sigstore](https://zyaochen.github.io/sre-security/16-supply-chain-slsa-sigstore/) 与 [SRE-Platform · 05 CI/CD 流水线韧性](https://zyaochen.github.io/sre-platform/05-cicd-pipeline-resilience/)。

---

## 参考文献

[1] The Rust Project Developers. The Rust Reference: Macros by Example (2025) [https://doc.rust-lang.org/reference/macros-by-example.html](https://doc.rust-lang.org/reference/macros-by-example.html)

[2] The Rust Project Developers. The Rust Reference: Procedural Macros (2025) [https://doc.rust-lang.org/reference/procedural-macros.html](https://doc.rust-lang.org/reference/procedural-macros.html)

[3] sunface. 《Rust 语言圣经》（rust-course）宏编程 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[4] The Rust Project Developers. Guide to Rustc Development: Macro Expansion (2025) [https://rustc-dev-guide.rust-lang.org/macro-expansion.html](https://rustc-dev-guide.rust-lang.org/macro-expansion.html)

[5] Matthew Flatt, Ryan Culpepper, David Darais, and Robert Bruce Findler. Macros That Work Together: Compile-Time Bindings, Partial Expansion, and Definition Contexts. Journal of Functional Programming 22(2): 181–216 (2012) [https://doi.org/10.1017/S0956796812000093](https://doi.org/10.1017/S0956796812000093)

[6] Alex Crichton. Rust RFC 1681: Macros 1.1 (2016) [https://rust-lang.github.io/rfcs/1681-macros-1.1.html](https://rust-lang.github.io/rfcs/1681-macros-1.1.html)

[7] Nick Cameron. Rust RFC 1566: Procedural Macros (2016) [https://rust-lang.github.io/rfcs/1566-proc-macros.html](https://rust-lang.github.io/rfcs/1566-proc-macros.html)

[8] The Rust Core Team. Announcing Rust 1.15: Custom Derive (2017) [https://blog.rust-lang.org/2017/02/02/Rust-1.15/](https://blog.rust-lang.org/2017/02/02/Rust-1.15/)

[9] The Rust Core Team. Announcing Rust 1.30: Procedural Macros and Module Imports (2018) [https://blog.rust-lang.org/2018/10/25/Rust-1.30.0/](https://blog.rust-lang.org/2018/10/25/Rust-1.30.0/)

[10] The Rust Release Team. Announcing Rust 1.45.0: Function-like Procedural Macros in Expressions, Patterns, and Statements (2020) [https://blog.rust-lang.org/2020/07/16/Rust-1.45.0/](https://blog.rust-lang.org/2020/07/16/Rust-1.45.0/)

[11] The Rust Project Developers. The Rust Edition Guide (Rust 2024): Macro Fragment Specifiers (2025) [https://doc.rust-lang.org/edition-guide/rust-2024/macro-fragment-specifiers.html](https://doc.rust-lang.org/edition-guide/rust-2024/macro-fragment-specifiers.html)

[12] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_expand/src/expand.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_expand/src/expand.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_expand/src/expand.rs)

[13] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_expand/src/mbe/macro_parser.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_expand/src/mbe/macro_parser.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_expand/src/mbe/macro_parser.rs)

[14] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_resolve/src/macros.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_resolve/src/macros.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_resolve/src/macros.rs)

[15] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_span/src/hygiene.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_span/src/hygiene.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_span/src/hygiene.rs)

[16] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_span/src/span_encoding.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_span/src/span_encoding.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_span/src/span_encoding.rs)

[17] The Rust Project Developers. Rust 1.91.1 Source: library/proc_macro/src/bridge/mod.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/proc_macro/src/bridge/mod.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/proc_macro/src/bridge/mod.rs)

[18] David Tolnay. proc-macro2: A Wrapper Around the Procedural Macro API of the Compiler (2025) [https://github.com/dtolnay/proc-macro2](https://github.com/dtolnay/proc-macro2)

[19] David Tolnay. quote: Rust Quasi-Quoting (2025) [https://github.com/dtolnay/quote](https://github.com/dtolnay/quote)

[20] David Tolnay. syn: Parser for Rust Source Code (2025) [https://github.com/dtolnay/syn](https://github.com/dtolnay/syn)

[21] David Tolnay. proc-macro-workshop: Learn to Write Rust Procedural Macros (2019) [https://github.com/dtolnay/proc-macro-workshop](https://github.com/dtolnay/proc-macro-workshop)

[22] David Tolnay. watt: Runtime for Executing Rust Procedural Macros Compiled as WebAssembly (2023) [https://github.com/dtolnay/watt](https://github.com/dtolnay/watt)

[23] Nicholas Nethercote. How Much Code Does That Proc Macro Generate? (2025) [https://nnethercote.github.io/2025/06/26/how-much-code-does-that-proc-macro-generate.html](https://nnethercote.github.io/2025/06/26/how-much-code-does-that-proc-macro-generate.html)

[24] Aleksey Kladov (matklad). Fast Rust Builds (2021) [https://matklad.github.io/2021/09/04/fast-rust-builds.html](https://matklad.github.io/2021/09/04/fast-rust-builds.html)

[25] Aleksey Kladov (matklad). Three Architectures for a Responsive IDE (2020) [https://rust-analyzer.github.io/blog/2020/07/20/three-architectures-for-responsive-ide.html](https://rust-analyzer.github.io/blog/2020/07/20/three-architectures-for-responsive-ide.html)

[26] rust-lang/rust-analyzer. Architecture Guide: crates/mbe, proc-macro-srv, and Salsa (2025) [https://github.com/rust-lang/rust-analyzer/blob/master/docs/book/src/contributing/architecture.md](https://github.com/rust-lang/rust-analyzer/blob/master/docs/book/src/contributing/architecture.md)

[27] serde-rs/serde. Issue #2538: using serde_derive without precompiled binary (2023) [https://github.com/serde-rs/serde/issues/2538](https://github.com/serde-rs/serde/issues/2538)

[28] serde-rs/serde. Release v1.0.184: Restore from-source serde_derive build on all platforms (2023) [https://github.com/serde-rs/serde/releases/tag/v1.0.184](https://github.com/serde-rs/serde/releases/tag/v1.0.184)

[29] RustSec Advisory Database. RUSTSEC-2024-0346: zerovec-derive Incorrect usage of #[repr(packed)] (2024) [https://rustsec.org/advisories/RUSTSEC-2024-0346.html](https://rustsec.org/advisories/RUSTSEC-2024-0346.html)

[30] RustSec Advisory Database. RUSTSEC-2021-0077: better-macro deliberate RCE in procedural macro (CVE-2021-38196) (2021) [https://rustsec.org/advisories/RUSTSEC-2021-0077.html](https://rustsec.org/advisories/RUSTSEC-2021-0077.html)

---

上一篇：[RS-21｜编译器与规格｜Cargo、crate 解算与 MVS 树](./21-cargo-crates-mvs.md) · [目录](./README.md) · 下一篇：[RS-00｜索引｜Rust 源码长卷：地图、篇目与阅读路径](./README.md)
