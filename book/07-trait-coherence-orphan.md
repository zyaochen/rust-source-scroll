# RS-07｜类型与容器｜trait、coherence 与孤儿规则

> **一句话**：Rust 将类型多态与跨 Crate 全局唯一性编入同一套静态契约——64 位分段 vtable 与单态化承载动态和静态分派，coherence（一致性）配合孤儿规则、`#[fundamental]` 豁免与显式负向实现，为每个 `(Type, Trait)` 组合锁死全局唯一实现。
>
> 🎯 **这篇文档解决什么问题**：
> - 为外部类型实现外部 trait 时只调换了两个泛型参数顺序，`impl<T> ForeignTrait<T, Local<T>> for u32` 报 `E0210` 拒绝编译，写成 `impl<T> ForeignTrait<Local<T>, T> for u32` 却直接通过；
> - 上游基础库在补丁版本 `0.2.1` 仅新增一条泛化实现 `impl<T: Serialize> WireCodec for T`，下游 12 个业务服务在 `cargo update` 后同时爆出 `E0119` 编译失败；
> - `Rust 1.40` 拒绝的 `impl<T> From<BetterVec<T>> for Vec<T>` 在 `Rust 1.41` 顺利编译，而依赖关联类型投影绕过孤儿规则的旧代码在 `Rust 1.80` 突然弹出 `uncovered_param_in_projection` 未来不兼容警告；
> - 因 `&T`、`&mut T` 与 `Pin<Ptr>` 带 `#[fundamental]` 豁免，纯安全 Rust 曾合法写出 `impl DerefMut for &LocalType` 与 `impl Clone for &mut LocalType` 击穿 `Pin` 健全性。
>
> 使用方式：第 1 章剖析 trait 对象、分段 vtable 与 `Rust 1.86` 超特征向上转型；第 2 章解剖 `coherent_trait`、`overlapping_impls` 与 `SimplifiedType` 分桶；第 3 章拆解孤儿规则、`RFC 1023`/`RFC 2451`、`#[fundamental]` 与负向实现；第 4 章梳理演进、绕行模式与大型系统实践；第 5 章复盘三起公开事故与一起 SemVer 推演。值班排障可直翻第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **Trait 对象以 16 B 胖指针和分段 vtable 承载动态分派，首条超特征实现零成本前缀复用**：`Rust 1.91.1` 的 `compiler/rustc_middle/src/ty/vtable.rs` 固定 3 槽 24 B 通用头（`drop_in_place`、`size`、`align`），`prepare_vtable_segments` 将首条直接超特征铺在前缀、其余超特征插 8 B `TraitVPtr` [[19]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/ty/vtable.rs)[[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/vtable.rs)。`Rust 1.86` 稳定 Trait Upcasting 后，4 层单继承（各 2 方法）vtable 占 88 B 且转型零指令，菱形继承增 1 个 `C-vptr` 占 96 B [[15]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。
- **Coherence 借 `SimplifiedType` 分桶裁剪组合爆炸，`blanket impl` 会将比对拉回线性**：固有实现同类型内按同名项 $`O(N^2)`$ 排查，trait 实现则将具体类型分桶入 `non_blanket_impls`，跨桶具体实现 0 次比对；每增 1 条 `blanket impl` 需扫描全部 $`N`$ 桶 [[3]](https://rustc-dev-guide.rust-lang.org/coherence.html)[[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/coherence.rs)。在 $`N = 200`$ 时，分桶把无 blanket 的 19,900 对核验压至 0 对（-100.0%），加 5 条 blanket 后升至 1,010 对（-95.2%）。
- **孤儿规则以 `InCrate::Local`/`Remote` 对偶运行，界定跨 Crate 实现权与 SemVer 边界**：`RFC 1023`（`Rust 1.0`）确立堂兄弟 Crate 隔离、负向推理边界与 `#[fundamental]` [[6]](https://smallcultfollowing.com/babysteps/blog/2015/01/14/little-orphan-impls/)[[7]](https://rust-lang.github.io/rfcs/1023-rebalancing-coherence.html)；`RFC 2451`（`Rust 1.41`）仅禁止首个本地类型前出现未覆盖（uncovered）泛型参数，放行 `impl<T> From<BetterVec<T>> for Vec<T>` [[10]](https://rust-lang.github.io/rfcs/2451-re-rebalancing-coherence.html)[[11]](https://blog.rust-lang.org/2020/01/30/Rust-1.41.0/)。按 `RFC 1023` / `RFC 2451` 与 `RFC 1105`，新增 blanket impl 或为既有类型实现 fundamental trait 属主版本破坏性变更 [[7]](https://rust-lang.github.io/rfcs/1023-rebalancing-coherence.html)[[8]](https://rust-lang.github.io/rfcs/1105-api-evolution.html)。
- **`#[fundamental]` 与投影孤儿漏洞倒逼标准库落地负向实现与双轨兼容**：2019 年 `rust-lang/rust#66544` 借 `&T`/`&mut T` 的 `#[fundamental]` 豁免在纯安全代码中击穿 `Pin`，最终以 `core` 的 `!DerefMut for &T` 与 `!Clone for &mut T` 封堵 [[23]](https://github.com/rust-lang/rust/issues/66544)[[21]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ops/deref.rs)[[24]](https://doc.rust-lang.org/beta/unstable-book/language-features/negative-impls.html)。针对关联类型投影漏洞（`#99554`），`Rust 1.80` 落地 `Proper`/`Compat` 双模式并发出 `#124559` 警告以缓冲 `diesel` [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_next_trait_solver/src/coherence.rs)[[25]](https://github.com/rust-lang/rust/issues/124559)。
- **新 trait 求解器自 `Rust 1.84` 接管 coherence，但经历了循环挂起与增量回归治理**：2024 年 4 月 FCP 后团队先后解决递归 auto-trait 爆炸与 `nalgebra` 挂起，2025 年 1 月 9 日在 `Rust 1.84` 开启 `NextSolverConfig.coherence = true`，并于 21 天后发 `Rust 1.84.1` 修复增量重编译误报 overlapping impls 与编译变慢回归 [[12]](https://blog.rust-lang.org/inside-rust/2024/12/04/trait-system-refactor-initiative/)[[13]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)[[14]](https://blog.rust-lang.org/2025/01/30/Rust-1.84.1/)。

沿着「结构、时序、成本、演进」四维，本篇落在类型系统与跨 Crate 契约层：剖析 `VtblEntry`、`Children` 特化图与 `OrphanChecker` 结构，追踪 `overlapping_impls` 与 `orphan_check_trait_ref` 时序，以 `calc/07.py` 复算 vtable 字节、分桶比对对数与多态足迹，并串起 `Rust 1.0` 至 `Rust 1.91.1` 演进（阅读地图对照《Rust 语言圣经》[[4]](https://github.com/sunface/rust-course) 与 The Rustonomicon [[5]](https://doc.rust-lang.org/nomicon/)，细节以 `Rust 1.91.1` 源码核实）。边界：单态化基准、对象安全细则与 AFIT/RPITIT 归 [RS-08](./08-generics-monomorphization.md)，`Fn`/`Iterator` 归 [RS-09](./09-closure-iterator-zero-cost.md)，`Send`/`Sync` 归 [RS-13](./13-send-sync-mutex-channel.md)，全局新求解器归 [RS-20](./20-mir-borrow-checker.md)，Go 接口对照见 [GS-07](https://zyaochen.github.io/go-source-scroll/07-interface-reflect/)。

![Rust Coherence 十年演进：从 RFC 1023 到新求解器](assets/07-trait-coherence-orphan/fig-01.svg)

| 章节 | 回答的线上与工程问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `dyn Trait` 与 vtable 存什么，多继承 Upcast 如何不复制方法表 | `VtblEntry` 6 变体、24 B DSA、`prepare_vtable_segments`、`E0371` | `rustc -Zprint-type-sizes` |
| 第 2 章 | 为何增 1 条 blanket impl 会引发 `E0119` 与编译变慢 | `coherent_trait`、`DeepRejectCtxt`、`SimplifiedType` 分桶、负向推理 | `rustc -Ztime-passes` |
| 第 3 章 | `E0117` 与 `E0210` 差在哪，`Box<Local>` 为何能穿透而 `Vec<Local>` 不行 | 孤儿线性扫描、`InCrate::Local/Remote`、`#[fundamental]`、`!Trait` | `rustc --explain E0210` |
| 第 4 章 | 撞上孤儿规则该选哪种绕行模式，大型 Rust 系统怎么划 trait 边界 | Newtype、Extension Trait、参数反转、Sealed Trait、Stylo / Pingora | `cargo clippy`、`cargo expand` |
| 第 5 章 | Coherence 历史上真实踩过哪些健全性漏洞与编译器回归 | `Pin` `#66544`、`Rust 1.84.1` 回归、投影 `#124559`、SemVer 推演 | `cargo semver-checks` |
| 第 6 章 | 发版前与升级工具链时如何拦截 SemVer 破缺、投影警告与重叠回归 | 12 项量化核查清单、静态 lint 与双轨构建门禁 | `cargo report`、`rg` |

---

## 第 1 章 · Trait 模型、vtable 布局与对象分派边界

Rust 不提供类继承树，所有跨类型多态均由 trait 承担：编译期充当类型级接口（type-level interface）与泛型约束，运行期需要异构集合时退化为数据指针加虚函数表（vtable）组成的 trait 对象（`dyn Trait`）。

### 1.1 固有实现与 Trait 实现的分流及 `VtblEntry` 六变体布局

Rust 将 `impl` 块分为两类 [[1]](https://doc.rust-lang.org/reference/items/implementations.html)：固有实现（`impl Type { ... }`）仅能位于名义类型所在 Crate（标准库内部例外需 `#[rustc_has_incoherent_inherent_impls]`），允许多块并存，仅在重叠块定义同名项时报错 `E0592`；Trait 实现（`impl Trait for Type { ... }`）受全局唯一性约束，非特化重叠即报 `E0119`，确保 `<T as Trait>::Item` 在整个链接产物内解析唯一。

满足动态兼容性（dyn-compatibility，细则见 [RS-08](./08-generics-monomorphization.md)）的 trait 可经内置 `Unsize<dyn Trait>` 强转为对象指针。64 位平台上，瘦指针 `&T` / `Box<T>` 占 8 B，胖指针 `&dyn Trait` / `Box<dyn Trait>` 占 16 B（8 B 数据指针 + 8 B 只读 vtable 指针，指针自身 +100.0%）。vtable 槽位定义在 `Rust 1.91.1` 的 `compiler/rustc_middle/src/ty/vtable.rs` [[19]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/ty/vtable.rs)：

```rust
// compiler/rustc_middle/src/ty/vtable.rs (Rust 1.91.1 节选)
pub enum VtblEntry<'tcx> {
    MetadataDropInPlace,      // 槽 0: drop_in_place::<T> 函数指针（无需 drop 时为空指针）
    MetadataSize,             // 槽 1: size_of::<T>() (usize)
    MetadataAlign,            // 槽 2: align_of::<T>() (usize)
    Vacant,                   // 不可动态分派的方法占位（如 where Self: Sized）
    Method(Instance<'tcx>),   // 可动态分派的方法函数指针
    TraitVPtr(TraitRef<'tcx>),// 指向非前缀超特征独立 vtable 的二级指针
}
```

每张 vtable 驻留 `.rodata`，按 8 B 对齐，总长为 `ptr_size * vtable_entries.len()`。前 3 槽固定为 24 B DSA 通用元数据头：`Box<dyn Trait>` 释放时先按槽 0 析构，再读槽 1/2 构造精确 `Layout` 归还分配器；对无需析构的类型（`!ty.needs_drop`），槽 0 直接存空指针省去空壳函数。

### 1.2 超特征切片算法与 `Rust 1.86` Trait Upcasting 的字节算术

在 `Rust 1.86`（2025 年 4 月 3 日）稳定 Trait Upcasting 前，即便声明了 `trait Sub: Super`，也无法把 `&dyn Sub` 或 `Arc<dyn Sub>` 直接强转为 `&dyn Super`，只能手写 `as_super(&self)` 样板 [[15]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。`Rust 1.91.1` 在 `compiler/rustc_trait_selection/src/traits/vtable.rs` 的 `prepare_vtable_segments_inner` 用图切片解决多继承与菱形继承布局 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/vtable.rs)：

1. **首条直接超特征前缀复用**：将首条直接超特征完整 vtable 铺在本表前缀，沿首超特征链向上转型（如 `dyn D -> dyn B -> dyn A`）直接复用原 16 B 胖指针，0 次内存读、0 条额外指令。
2. **非前缀超特征插 `TraitVPtr`**：对第二及后续超特征分支，排入其自有方法并附 1 个 8 B `TraitVPtr` 指向独立超特征 vtable；转型时按常量偏移一跳替换 vtable 指针。
3. **`PredicateSet` 去重**：遍历记录已访问节点，菱形顶端超特征 `A` 仅排放一次不重复。

![菱形超特征 vtable 切片：前缀复用与 TraitVPtr 跳转](assets/07-trait-coherence-orphan/fig-02.svg)

按 `calc/07.py` 复算 64 位平台各类继承拓扑的 vtable 体积（含 `vtable.rs` 注释中的 15 节点深图 `O -> G/N` 原例）：

| Trait 继承拓扑（64 位平台） | Trait 数 | 方法槽 | `TraitVPtr` 槽 | 总槽数 | vtable 字节 | 元数据+跳转占比 | 布局特性 |
|---|---:|---:|---:|---:|---:|---:|---|
| 单 Trait（1 方法） | 1 | 1 | 0 | 4 | 32 B | 75.0% | 24 B DSA + 1 方法 |
| 单 Trait（4 方法） | 1 | 4 | 0 | 7 | 56 B | 42.9% | 24 B DSA + 4 方法 |
| 单 Trait（8 方法） | 1 | 8 | 0 | 11 | 88 B | 27.3% | 24 B DSA + 8 方法 |
| 4 层单继承 `D->C->B->A`（各 2 方法） | 4 | 8 | 0 | 11 | 88 B | 27.3% | 沿链 Upcast 零指令 |
| 多继承 `D->C->(A,B)`（各 2 方法） | 4 | 8 | 1 | 12 | 96 B | 33.3% | 转 `B` 经 `B-vptr` 一跳 |
| 菱形继承 `D->(B,C)->A`（各 2 方法） | 4 | 8 | 1 | 12 | 96 B | 33.3% | `A` 仅排 1 份，转 `C` 读 `C-vptr` |
| 15 节点深图 `O->G/N`（各 1 方法） | 15 | 15 | 11 | 29 | 232 B | 48.3% | `DSA(3) + 15 方法 + 11 TraitVPtr` |

在静态单态化与 `Box<dyn Trait>` 的二进制足迹权衡上，由 `calc/07.py` 建立示意参数模型（真实代码膨胀实测归 [RS-08](./08-generics-monomorphization.md)）：设 $`S = 10`$ 个泛型调用点、每函数体 $`C = 512\ \text{B}`$、trait 含 $`M = 4`$ 个方法（单张 vtable 56 B），随具体类型数 $`T`$ 增长：

| 具体类型数 $`T`$ | 单态化调用点代码（$`S \cdot T \cdot C`$） | `dyn Trait` 调用点 + vtable | 相对单态化节省 |
|---:|---:|---:|---:|
| 4 个类型 | 20,480 B（20.0 KiB） | 5,344 B（5.2 KiB） | 73.9% |
| 16 个类型 | 81,920 B（80.0 KiB） | 6,016 B（5.9 KiB） | 92.7% |
| 64 个类型 | 327,680 B（320.0 KiB） | 8,704 B（8.5 KiB） | 97.3% |

`Rust 1.86` 公告同时强调了裸指针边界：指向 trait 对象的裸指针 `*const dyn Trait` 携带非平凡 vtable 有效性与对齐不变量，将无效 vtable 裸指针漏入安全代码可致未定义行为，Miri 会将其直接拦截 [[15]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。

### 1.3 `impl Trait for dyn Trait` 自动实现与 `E0371` 拦截

编译器为每个动态兼容 trait 自动生成 `impl Trait for dyn Trait`（及其带 `implement_via_object` 标记的超特征），使 `&dyn Trait` 可直接满足 `T: Trait + ?Sized` 约束。`compiler/rustc_hir_analysis/src/coherence/mod.rs` 的 `check_object_overlap` 专职拦截与之重叠的手写实现：若 `impl Trait1 for dyn Trait2` 中 `Trait1` 是 `Trait2` 或其对象可实现超特征，直接报 `E0371`；而 `Sized`、`MetaSized`、`PointeeSized` 靠 `#[rustc_do_not_implement_via_object]` 排除自动对象实现，防止 `dyn Trait` 误得 `Sized`。

---

## 第 2 章 · Coherence 与重叠检查：从两两统一到负向推理与特化图

Coherence 要求对任意 trait 与类型实参组合，全局至多存在唯一一条匹配 `impl` [[1]](https://doc.rust-lang.org/reference/items/implementations.html)。独立编译下编译器检查本地 Crate 时看不到未知堂兄弟或下游 Crate，因此 coherence 被拆成可见实现间的重叠检查（Overlap Check）与面向未知 Crate 的孤儿检查（Orphan Check）。

### 2.1 `coherent_trait` 流水线与 `SimplifiedType` 分桶裁剪

`Rust 1.91.1` 的 `compiler/rustc_hir_analysis/src/coherence/mod.rs` 在 `coherent_trait(tcx, def_id)` 中按序串联六步：构建 `specialization_graph_of(def_id)` 查重叠 → `check_impl` 拦截 `#[rustc_deny_explicit_impl]`（`E0322`/`E0328`）与含关联项的 `#[marker]` trait（`E0715`） → `check_object_overlap`（`E0371`） → `unsafety::check_item` → `orphan_check_impl`（`E0117`/`E0210`） → `builtin::check_trait`（校验 `Drop`/`Copy`/`CoerceUnsized`）。

固有实现在 `inherent_impls_overlap.rs` 中同类型小规模直接做 $`O(N^2)`$ 同名项比对 [[3]](https://rustc-dev-guide.rust-lang.org/coherence.html)；但 `Debug`/`From`/`Serialize` 等 trait 在大型工程中常挂数百上千条 impl。`compiler/rustc_middle/src/traits/specialization_graph.rs` 因此将特化图子节点 `Children` 分为两表：

```rust
// compiler/rustc_middle/src/traits/specialization_graph.rs (Rust 1.91.1)
pub struct Children {
    pub non_blanket_impls: FxIndexMap<SimplifiedType, Vec<DefId>>, // 按具体外层构造器分桶
    pub blanket_impls: Vec<DefId>,                                  // 无法简化的泛化 impl
}
```

插入新 impl 时，`fast_reject::simplify_type` 提取 `Self` 外层骨架：返回 `Some(st)` 时走 `PotentialSiblings::Filtered`，只核验同 `st` 桶与 `blanket_impls`；返回 `None`（即 blanket impl）时走 `PotentialSiblings::Unfiltered`，遍历全部 `non_blanket_impls` 桶与既有 blanket。

![SimplifiedType 分桶与 blanket impls 重叠比对成本剖面](assets/07-trait-coherence-orphan/fig-04.svg)

按 `calc/07.py` 计算 $`N`$ 个互异具体类型（每桶 1 条）加 $`B`$ 条 blanket impl 的配对次数——朴素全两两为 $`\frac{(N+B)(N+B-1)}{2}`$，分桶后跨桶具体实现为 0，仅剩 $`N \times B + \frac{B(B-1)}{2}`$：

| 具体类型数 $`N`$ | Blanket 数 $`B`$ | 朴素全两两比对 | `SimplifiedType` 分桶后 | 比对次数削减 |
|---:|---:|---:|---:|---:|
| 50 | 0 / 2 / 5 | 1,225 / 1,326 / 1,485 对 | 0 / 101 / 260 对 | 100.0% / 92.4% / 82.5% |
| 200 | 0 / 2 / 5 | 19,900 / 20,301 / 20,910 对 | 0 / 401 / 1,010 对 | 100.0% / 98.0% / 95.2% |
| 1,000 | 0 / 2 / 5 | 499,500 / 501,501 / 504,510 对 | 0 / 2,001 / 5,010 对 | 100.0% / 99.6% / 99.0% |

可见具体类型实现几乎零冲突扩展至上千条，而每增 1 条 blanket impl 都会在全 Crate 线性叠加 $`N`$ 次重叠求解成本。

### 2.2 `overlapping_impls` 四阶段状态机与隐式/显式负向推理

候选配对进入 `compiler/rustc_trait_selection/src/traits/coherence.rs` 的 `overlapping_impls` 后，自 `Rust 1.84` 起默认由新求解器（`NextSolverConfig.coherence = true`）按四阶段裁决 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/coherence.rs)[[13]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)：

```rust
// compiler/rustc_trait_selection/src/traits/coherence.rs (Rust 1.91.1 关键路径精简)
pub fn overlapping_impls(tcx, impl1, impl2, skip_leak_check, overlap_mode) -> Option<OverlapResult> {
    if !drcx.args_may_unify(a.args, b.args) { return None; } // 1. DeepRejectCtxt 快筛
    // 2. TypingMode::Coherence 下将泛参换为 fresh infer vars 并 equate_impl_headers 求交集
    // 3. 核验合并后的 where obligations：
    //    - 显式负向 (with_negative_coherence): 翻转极性证明 !Trait
    //    - 隐式负向 (Stable): 先用深度 8 快速剪枝，再判定是否必然无解
    // 4. infcx.leak_check 验证高阶生命周期未泄漏；仍可同时满足则判 Overlap (E0119)
}
```

![overlapping_impls 四阶段判定：快筛、统一、负向与泄漏](assets/07-trait-coherence-orphan/fig-03.svg)

阶段 3 的负向推理（negative reasoning）解释了多数反直觉的 `E0119` [[3]](https://rustc-dev-guide.rust-lang.org/coherence.html)：

- **隐式负向推理（Stable）**：本地写 `impl From<MyLocalType> for Box<dyn Error>` 与标准库 `impl<E: Error> From<E> for Box<dyn Error>` 统一得 `?E = MyLocalType`，待证 `MyLocalType: Error`。本地未实现且下游受孤儿规则所限永不可实现，`impl_intersection_has_impossible_obligation`（入口带深度 8 的 `root_goal_may_hold_with_depth(8, ...)` 剪枝）即判交集为空，无需手写 `!Error` 也可共存。
- **跨 Crate 未知保守拒绝（`IntercrateAmbiguityCause`）**：若换作上游依赖的 `UpstreamType`，尽管当前版本未实现 `Error`，上游未来可向后兼容地补写该实现。新求解器插入 `CandidateSource::CoherenceUnknowable` 使目标落入 `Certainty::Maybe`（Ambiguity），绝不草率判 Disjoint，而是报 `E0119` 并附 `upstream crates may add a new impl` 提示。
- **显式负向推理（Nightly `with_negative_coherence`）**：对于 `impl From<&str> for MyBox<dyn Error>` 与 `impl<E: Error> From<E> for MyBox<dyn Error>`，统一得 `?E = &str`；标准库同时拥有 `Error` 与 `&str`，隐式推理无从断言永不实现，需在 `OverlapMode::WithNegative` / `Strict` 下借 `impl_intersection_has_negative_obligation` 翻转极性证明 `&str: !Error`。

### 2.3 `#[rustc_reservation_impl]`、Marker Trait 与 `OverlapMode` 三态

编译器为标准库演进和特化保留了三类受控例外：其一，`library/core/src/convert/mod.rs` 第 798–806 行的 `impl<T> From<!> for T` 标有 `#[rustc_reservation_impl]`，暂不可调用但参与重叠检测，为 `!`（never type）稳定化预留槽位（`#64715`） [[22]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/convert/mod.rs)；其二，`#[marker]` trait 经 `enforce_empty_impls_for_marker_traits` 保证不含任何关联项，无分派歧义故允许重叠；其三，`RFC 1210` 提出的特化（specialization）以 `specialization_graph::Graph` 维护偏序覆写树 [[9]](https://rust-lang.github.io/rfcs/1210-impl-specialization.html)，因生命周期擦除健全性障碍在 `Rust 1.91.1` 仍处 Nightly（`specialization` / `min_specialization`），配合 `OverlapMode::{Stable, WithNegative, Strict}` 控制负向推理范围。

---

## 第 3 章 · 孤儿规则、`#[fundamental]` 与负向实现：跨 Crate 的零和博弈

重叠检查守住可见代码不撞车，孤儿规则（Orphan Rule）守住互不知晓的第三方 Crate 在最终链接时也不撞车。

### 3.1 「堂兄弟 Crate」冲突与 `InCrate::Local` / `Remote` 对偶设计

2015 年 1 月，Niko Matsakis 在《Little Orphan Impls》中用「堂兄弟 Crate（cousin crates）」点破孤儿规则根源 [[6]](https://smallcultfollowing.com/babysteps/blog/2015/01/14/little-orphan-impls/)：若无孤儿规则，互不依赖的 Crate A 与 Crate B 可各自写出 `impl Display for Vec<u8>`，单独编译全绿，一旦下游应用同时链接 A 与 B 即在链接期爆发无解冲突；同时上游也丧失了非破坏性添加新 impl 的演进空间。Coherence 本质是上游演进权与下游实现权的零和博弈 [[7]](https://rust-lang.github.io/rfcs/1023-rebalancing-coherence.html)。

![跨 Crate 孤儿规则边界：堂兄弟隔离与 fundamental 穿透](assets/07-trait-coherence-orphan/fig-05.svg)

`Rust 1.91.1` 的 `compiler/rustc_next_trait_solver/src/coherence.rs` 用同一函数 `orphan_check_trait_ref` 配 `InCrate` 枚举实现双面校验 [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_next_trait_solver/src/coherence.rs)：`InCrate::Local { mode }` 判定当前 Crate 是否确实合法（无假阳性），从数学上封死堂兄弟冲突；`InCrate::Remote` 则反推任意未知远端 Crate 是否有可能合法实现目标（无假阴性）——所有本地类型视作外部，推断变量 `ty::Infer(..)` 保守视为潜在远端本地类型。仅当 `InCrate::Remote` 失败（任何未知 Crate 写它都会违反孤儿规则）时，`trait_ref_is_knowable` 才批准第 2 章的负向推理。

![orphan_check 线性扫描时序：Local 合法性与 Remote 负向](assets/07-trait-coherence-orphan/fig-06.svg)

### 3.2 `RFC 1023` 到 `RFC 2451`：覆盖与未覆盖类型参数的精确判据

对外部 trait 实现 `impl<P1..=Pm> ForeignTrait<T1..=Tn> for T0`，编译器按 `T0, T1, ..., Tn`（`Self` 最先，其余从左到右）线性扫描类型树 [[1]](https://doc.rust-lang.org/reference/items/implementations.html)：本地类型指本 Crate 定义的名义类型或本地主 trait 对象 `dyn LocalTrait`（含外层仅包 `#[fundamental]` 壳的形态，如 `Box<Local>`；类型别名展开不改变本地性）；泛型参数 `T` 落在非 fundamental 构造器内（如 `Vec<T>`）称已覆盖（covered），裸露或仅包 fundamental 壳（`T`、`&T`、`Box<T>`）称未覆盖（uncovered） [[10]](https://rust-lang.github.io/rfcs/2451-re-rebalancing-coherence.html)。

`Rust 1.0` 的 `RFC 1023` 禁止首个本地类型前出现任何泛型参数，误伤了 `impl<T> From<BetterVec<T>> for Vec<T>`；`RFC 2451` 于 `Rust 1.41`（2020 年 1 月 30 日）稳定，将规则精准化为两条合取条件 [[11]](https://blog.rust-lang.org/2020/01/30/Rust-1.41.0/)：

1. `T0..=Tn` 中至少含一个本地类型，记最靠前者为 `Ti`（否则报 `E0117`）；
2. `T0..Ti`（不含 `Ti`）中不得出现任何未覆盖泛型参数 `P1..=Pm`（否则报 `E0210`）。

对照 8 组典型签名在 `Rust 1.0–1.40` 与 `Rust 1.41–1.91.1` 的判定：

| 外部 `ForeignTrait` 的 `impl` 签名 | `Rust 1.0–1.40` | `Rust 1.41–1.91.1` | 扫描轨迹与原因 |
|---|---|---|---|
| `impl ForeignTrait for Vec<i32>` | 拒（`E0117`） | 拒（`E0117`） | 全程无本地类型 |
| `impl ForeignTrait for Vec<Local>` | 拒（`E0117`） | 拒（`E0117`） | `Vec` 非 fundamental，阻断穿透 |
| `impl ForeignTrait for Box<Local>` | 通过 | 通过 | `Box` 为 fundamental，穿透命中 `Local` |
| `impl<T> ForeignTrait<Local> for T` | 拒（`E0210`） | 拒（`E0210`） | `T0 = T` 为未覆盖参数且先于 `Local` |
| `impl<T> ForeignTrait<Local> for Box<T>` | 拒（`E0210`） | 拒（`E0210`） | `Box` 为 fundamental，不能覆盖 `T` |
| `impl<T> From<Local<T>> for Vec<T>` | 拒（`E0210`） | 通过 | `Vec<T>` 覆盖 `T`，随后 `T1 = Local<T>` 命中本地 |
| `impl<T> ForeignTrait<T, Local<T>> for u32` | 拒（`E0210`） | 拒（`E0210`） | `T0 = u32` 非本地，`T1 = T` 先于 `Local<T>` 暴露 |
| `impl<T> ForeignTrait<Local<T>, T> for u32` | 通过 | 通过 | `T1 = Local<T>` 先命中本地并提前 `Break`，`T2 = T` 放行 |

表末两行直接解释了参数顺序敏感的根源：`orphan_check_trait_ref` 一旦命中首个本地类型即返回 `ControlFlow::Break(LocalTy)` 结束扫描，因此调换 `T` 与 `Local<T>` 足以逆转编译结果。

```rust
// 外部 crate `dep` 定义 `pub trait Convert<A, B> {}`
pub struct Local<T>(pub T);

// E0210: 未覆盖参数 `T` 先于首个本地类型 `Local<T>` 出现
// impl<T> dep::Convert<T, Local<T>> for u32 {}

// E0117: `Vec` 非 #[fundamental]，无法穿透识别 `Local<u8>`
// impl dep::Convert<u8, u8> for Vec<Local<u8>> {}

// Rust 1.41+ (RFC 2451) 合法: `Vec<T>` 覆盖 `T`，随后 `T1` 命中 `Local<T>`
impl<T> dep::Convert<Local<T>, T> for Vec<T> {}
```

### 3.3 `#[fundamental]` 全表、Auto Trait 围栏与显式负向实现

`#[fundamental]` 是 `RFC 1023` 引入的内部属性，核查 `Rust 1.91.1` 全标准库，具备该语义的项全部如下 [[2]](https://doc.rust-lang.org/reference/special-types-and-traits.html)[[7]](https://rust-lang.github.io/rfcs/1023-rebalancing-coherence.html)：

| 类别 | `Rust 1.91.1` 清单与源码位置 | 孤儿规则 / 负向推理效应 | SemVer 反向代价（`RFC 1105`） |
|---|---|---|---|
| `#[fundamental]` 类型 | `&T`、`&mut T`（`ty::Ref`）、`Box<T, A>`（`alloc/src/boxed.rs:225`）、`Pin<Ptr>`（`core/src/pin.rs:1090`） | 穿透壳识别本地类型（`Box<Local>`），但不能覆盖泛型参数（`Box<T>` 中 `T` 仍未覆盖） | 标准库无法向后兼容地新增冲突 blanket impl |
| `#[fundamental]` Trait | `Sized`/`MetaSized`/`PointeeSized`（`core/src/marker.rs:152–194`）、`Fn`/`FnMut`/`FnOnce`（`core/src/ops/function.rs`）、`Coroutine`（`core/src/ops/coroutine.rs:71`） | 允许下游假定「未见即永无」（如 `regex` 依赖 `&str: !FnMut`） | 上游为既有类型补实现属主版本破坏性变更 [[8]](https://rust-lang.github.io/rfcs/1105-api-evolution.html) |

在此之上，auto trait（`Send`/`Sync`/`Unpin` 等）还在 `compiler/rustc_hir_analysis/src/coherence/orphan.rs` 第 84–274 行叠加两道围栏 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_analysis/src/coherence/orphan.rs)：其一，外部 auto trait 只能为本地名义 `struct`/`enum`/`union`/`extern type` 实现，禁止为元组 `(LocalA, LocalB)` 等复合结构手写，防止推翻上游由 `A: Foo, B: Foo` 推出的 `(A, B): Foo`（`#22978`）；其二，即便本地 auto trait 也禁止 `impl Auto for dyn Trait` 与 `impl<T: ?Sized> Auto for T`（`#50781`），锁死「`dyn Trait` 满足 auto trait 当且仅当其列在对象边界中」。

负向实现（Negative Impl，`!Trait`）则兼具两重用途 [[24]](https://doc.rust-lang.org/beta/unstable-book/language-features/negative-impls.html)：对 auto trait 取消自动推导并作 SemVer 承诺；对普通 trait（Nightly `#![feature(negative_impls)]`，`#68318`）不含任何项、遵守相同孤儿规则、不可与正向 impl 重叠、移除即破坏 SemVer。`Rust 1.91.1` 标准库已将其用于 `core/src/ops/deref.rs:165`（`impl<T: ?Sized> !DerefMut for &T {}`）、`core/src/clone.rs:631`（`impl<T: PointeeSized> !Clone for &mut T {}`）、`core/src/slice/iter.rs:18`（`!Iterator for [T]`）与 `alloc/src/boxed/iter.rs:98–108`（`!Iterator for Box<[I]>` 及其引用）。

---

## 第 4 章 · Coherence 十年演进与工程绕行模式：从 1.0 到新求解器与生态实践

### 4.1 从 `Rust 1.0` 到 `Rust 1.91.1` 的关键转折点

- **`Rust 1.0`（2015-05）**：落地 `RFC 1023` 孤儿规则与 `#[fundamental]`，`RFC 1105` 明确 SemVer 破坏性判定表。
- **`Rust 1.41`（2020-01）**：稳定 `RFC 2451`，放行本地类型前出现已覆盖泛型参数（如 `impl<T> From<BetterVec<T>> for Vec<T>`）。
- **`Rust 1.80`（2024-07）**：PR `#117164`（源自 `#99554`）落地 `Proper`/`Compat` 双模式与 `uncovered_param_in_projection` 警告（`#124559`）。
- **`Rust 1.84` / `1.84.1`（2025-01）**：新 trait 求解器默认接管 coherence（`NextSolverConfig.coherence = true`），21 天后点版本修复增量重叠误报与慢编译回归。
- **`Rust 1.86`（2025-04）**：稳定 Trait Upcasting，依托分段 vtable 与 `TraitVPtr` 支持任意超特征与 `dyn Any` 向上转型。
- **`Rust 1.91.1`**：coherence 稳定运行在新求解器上；全局新求解器（见 [RS-20](./20-mir-borrow-checker.md)）、`with_negative_coherence` 与 `specialization` 仍在 Nightly 推进。

### 4.2 绕行孤儿规则的四种标准模式与 Go 隐式接口对照

面对外部 trait 与外部类型均非本地的场景，工程上依赖四种零运行期开销模式划分归属：

1. **透明 Newtype（`#[repr(transparent)]`）**：单字段元组结构体包裹外部类型，由 `calc/07.py` 核验 `Vec<u8>` 与 `MyVec(Vec<u8>)` 同占 24 B（+0.0% 额外开销）且 ABI 相同，配 `Deref`/`From` 最小化调用摩擦。
2. **本地 Extension Trait**：仅需补充方法而不要求满足外部 trait 约束时，把 trait 定义在本地（如 `pub trait SliceExt`），调用方 `use` 后零包裹调用。
3. **反转参数位（库设计期）**：把下游最常自定义的类型放进 `Self` 或前置参数，避免未覆盖参数排在本地类型前；`RFC 2451` 原文记录 Diesel ORM 即借此把 `T: NativeSqlType<DB>` 改为 `DB: HasSqlType<T>` [[10]](https://rust-lang.github.io/rfcs/2451-re-rebalancing-coherence.html)。
4. **Sealed Trait**：通过私有模块超特征 `private::Sealed` 封闭外部实现权，保留上游后续无痛增删方法与修改签名的 SemVer 自由。

与 Go 结构化隐式接口（见《Go 源码长卷》[GS-07](https://zyaochen.github.io/go-source-scroll/07-interface-reflect/)）对照：Go 无孤儿规则，类型只要方法集匹配即隐式实现接口，并在运行期用 `runtime.itab` 哈希表缓存 16 B `iface` 映射；相应地，Go 放弃了为外部类型追加 trait 方法、关联类型以及依托全局唯一实现支撑的零开销静态单态化（如 `BTreeMap` 的 `Ord` 唯一排序契约）。

![绕行孤儿规则与跨语言接口方案横向对照](assets/07-trait-coherence-orphan/fig-07.svg)

![遭遇 E0117/E0119/E0210 的工程选型决策树](assets/07-trait-coherence-orphan/fig-08.svg)

### 4.3 大型生产系统的 Trait 边界实践：Firefox Stylo 与 Cloudflare Pingora

- **Firefox Quantum Stylo（Mozilla，2017）**：Mozilla 用约 85,000 行纯 Rust 替换 Firefox 原有约 160,000 行 C++ CSS 引擎（按 `calc/07.py` 复算精简 75,000 行即 -46.9%），借 `rayon` 工作窃取并行化 DOM 样式级联，在 Amazon 首页等真实负载带来 30% 页面加载提速 [[26]](https://blog.rust-lang.org/2017/11/14/Fearless-Concurrency-In-Firefox-Quantum/)。Stylo 使用 `Arc<T>` 与 `Arc::make_mut()` 跨线程共享不可变样式结构体并按需写时复制，借 Rayon 作用域线程确保样式计算期间父节点只读、子节点并行无数据竞争。
- **Pingora（Cloudflare，2024 开源）**：Cloudflare 开源其多线程可编程 HTTP 代理框架 Pingora，核心抽象是 `ProxyHttp` trait——任何本地业务结构体实现该 trait（最少提供 `upstream_peer` 方法）即可接入完整代理管线，将连接池与请求钩子固化在编译期 trait 边界上，同时天然顺应孤儿规则让下游按本地类型自由扩展状态 [[27]](https://blog.cloudflare.com/pingora-open-source/)。

---

## 第 5 章 · 典型故障与公开事故：从 `#[fundamental]` 健全性漏洞到新求解器回归

### 5.1 【公开事故】`#[fundamental]` 豁免击穿 `Pin` 健全性与 `negative_impls` 补丁（2019-11～2020-01）

- **时间与症状**：2019 年 11 月，研究者 `comex` 在 Rust Internals（`#11311`）与 `rust-lang/rust#66544` 披露两套 100% 安全 Rust 漏洞利用代码，在稳定版编译器上即可伪造 `Pin<&mut T>` 违约并触发 UAF 与段错误 [[23]](https://github.com/rust-lang/rust/issues/66544)。
- **根因**：`Pin` 的安全 API 假定 `&T`、`&mut T` 与 `Box<T>` 的 `DerefMut` 和 `Clone` 行为受标准库控制。但 `RFC 1023` 把 `&T`、`&mut T`、`Box<T>` 与 `Pin<Ptr>` 全部设为 `#[fundamental]`，允许下游穿透孤儿规则实现标准库未覆盖的 trait：攻击者合法写出 `impl DerefMut for &LocalType`（经 `Pin::as_mut` 与内部可变性伪造 `Pin<&mut LocalType>`）或 `impl Clone for &mut LocalType`（借派生 `Pin::clone` 在重借用后绕过固定保证）。
- **处置**：核心团队引入 `#![feature(negative_impls)]`（`#68318`），在 `library/core/src/ops/deref.rs:165` 与 `library/core/src/clone.rs:631` 显式补写 `impl<T: ?Sized> !DerefMut for &T {}` 与 `impl<T: PointeeSized> !Clone for &mut T {}` 封堵下游实现 [[21]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ops/deref.rs)[[24]](https://doc.rust-lang.org/beta/unstable-book/language-features/negative-impls.html)，并将 `Pin` 的 `PartialEq` 等实现从 `#[derive]` 改为手写。
- **遗留与教训**：`#[fundamental]` 意味着把未实现 trait 的定义权让渡给不可信下游；`unsafe` 健全性若依赖某类型永不实现某 trait，需有显式负向实现或封闭作用域托底。

### 5.2 【公开事故】`Rust 1.84` 新 Trait 求解器上线挂起与 `Rust 1.84.1` 增量重编译回归（2024-04～2025-01）

- **时间与症状**：2024 年 4 月通过 `-Znext-solver=coherence` 稳定化 FCP 后，首次合并即在 CI 深度递归类型 auto-trait 检查上挂起；补丁合入 5 天后又因 `nalgebra` 触发另一处挂起而回退 [[12]](https://blog.rust-lang.org/inside-rust/2024/12/04/trait-system-refactor-initiative/)。2025 年 1 月 9 日随 `Rust 1.84` 正式稳定后，部分用户在增量重编译下又遭遇误报 overlapping impls 与编译变慢回归 [[13]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)[[14]](https://blog.rust-lang.org/2025/01/30/Rust-1.84.1/)。
- **根因**：旧求解器会不健全地复用本不适用的缓存项，碰巧绕过了递归环路爆炸；新求解器收紧缓存前提后，初版在递归 auto-trait 环路上出现指数级重复求解，而 `1.84.0` 增量编译查询边界与性能路径仍留有长尾回归。
- **处置**：团队先补入循环缓存优化与 `nalgebra` 修复促成 `1.84.0` 上线，并在 21 天后（2025 年 1 月 30 日）发布 `Rust 1.84.1` 集中修复增量重编译误报重叠 impl 与新求解器编译变慢回归 [[14]](https://blog.rust-lang.org/2025/01/30/Rust-1.84.1/)。
- **遗留与教训**：Crater 干净全量测试难以覆盖增量重编译状态，升级跨求解器大版本工具链时需在 CI 同时跑全量与增量双基线。

### 5.3 【公开事故】`orphan_check` 关联类型投影健全性缺陷与 `diesel` 生态兼容拉锯（2022–2024）

- **时间与症状**：2022 年 `rust-lang/rust#99554`（`I-unsound` / `P-high`）报告孤儿检查器错将关联类型投影当作覆盖构造器；2024 年 4 月 30 日 PR `#117164` 合入（进入 `Rust 1.80`）上线 `uncovered_param_in_projection` 默认警告并追踪于 `#124559` [[25]](https://github.com/rust-lang/rust/issues/124559)。2024 年 5 月 13 日，`diesel` 维护者反馈该收紧对 `diesel` 与 `diesel_cli` 造成重大特性级破坏且无无损替代。
- **根因**：`impl<T> dep::Trait<Local, T> for <T as Identity>::Output {}` 中投影可规范化回裸参数 `T`，放行后两个互不知晓的 Crate 理论上可写出冲突实现破坏 coherence 健全性。
- **处置**：`Rust 1.91.1` 在 `compiler/rustc_next_trait_solver/src/coherence.rs` 与 `orphan.rs` 中保留 `OrphanCheckMode::Proper` / `Compat` 双轨检查——严格模式失败后回落兼容模式，通过则仅发未来不兼容警告，为重度泛型库留出迁移窗口 [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_next_trait_solver/src/coherence.rs)[[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_analysis/src/coherence/orphan.rs)。
- **遗留与教训**：利用关联类型投影隐藏未覆盖参数属高风险写法，工程 CI 需尽早将其升格为 deny 清零存量。

![Coherence 四类经典故障根因与编译器防线对照](assets/07-trait-coherence-orphan/fig-09.svg)

### 5.4 【示意】补丁版本新增 Blanket Impl 引发多 Crate 工作区 `E0119` 编译雪崩推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/07.py` 复算得出）。

某微服务工作区由协议基础库 `wire-core 0.2.0`（含 `pub trait WireCodec` 与 4 条现有 blanket impl）和 12 个下游服务 Crate 组成（全工作区累计 200 个具体 DTO 实现 `WireCodec`，12 个服务各自为本地结构体手写了定制 `impl WireCodec for LocalDto` 并派生了 `serde::Serialize`）。上游在补丁版 `0.2.1` 中新增 `impl<T: Serialize> WireCodec for T`：

1. 按 `RFC 1023` 与 `RFC 2451`，为既有 trait 新增 blanket impl 属主版本破坏性变更，补丁发版直接违背 SemVer 契约；
2. 12 个下游服务执行 `cargo update` 拉入 `0.2.1` 后全部与本地定制 impl 统一冲突，爆发 `E0119`（编译中断率 100.0%）；
3. 按 `calc/07.py` 对 `SimplifiedType` 分桶模型复算，$`N = 200`$ 个具体类型下 blanket impl 从 4 条增至 5 条，重叠核验配对从 806 对升至 1,010 对（+204 对，+25.3%）。

合规做法为升主版本发布，或在 `0.2.x` 内改用零开销透明包装 `#[repr(transparent)] pub struct SerdeCodec<T>(pub T)`（0 B 额外开销）或 `#[derive(WireCodec)]` 过程宏按需接入。

---

## 第 6 章 · Runbook：Coherence 排障、SemVer 门禁与 Trait 架构核查清单

- [ ] **发布前拦截非主版本新增 Blanket Impl 与 Fundamental 实现**：公共库与工作区基础 Crate 发版前跑 SemVer 审计，检出次版本/补丁版本新增 blanket impl、移除负向实现或为既有类型实现 fundamental trait（阈值 = 0）即阻断发版，改为升主版本或改用 Newtype/derive。命令：`cargo semver-checks check-release`。机制：`RFC 1023` [[7]](https://rust-lang.github.io/rfcs/1023-rebalancing-coherence.html)、`RFC 1105` [[8]](https://rust-lang.github.io/rfcs/1105-api-evolution.html) 与第 5.4 节推演。
- [ ] **CI 清零 `uncovered_param_in_projection` 未来不兼容警告**：构建阶段将该 lint 升格为 deny（告警阈值 = 0），防未来撤掉 `OrphanCheckMode::Compat` 时突发全仓编译失败。命令：`RUSTFLAGS="-D uncovered_param_in_projection" cargo check --workspace --all-targets && cargo report future-incompatibilities`。事故：`rust#99554` / `#124559` [[25]](https://github.com/rust-lang/rust/issues/124559)。
- [ ] **升级 `rustc` 工具链双跑全量与增量重编译基线**：升级跨求解器版本（如 `Rust 1.84` 及以上）时在 CI 先跑干净全量构建，再改动热点文件跑增量构建；若增量误报 `E0119` 或增量耗时超干净构建 50.0%，锁已修点版本（如 `>= 1.84.1`）并清缓存。命令：`cargo clean && cargo check --workspace && touch src/lib.rs && cargo check --workspace`。事故：`Rust 1.84.1` 回归 [[14]](https://blog.rust-lang.org/2025/01/30/Rust-1.84.1/)。
- [ ] **审计 `unsafe` 不变量是否隐式假定外部类型未实现某 Trait**：检索含 `Pin`、智能指针与 `Deref`/`Clone` 的 `unsafe` 代码，确认不依赖「`#[fundamental]` 指针绝无下游实现」的未经证明前提（无显式负向或封闭边界证明阈值 = 0）。命令：`rg -n "Pin::new_unchecked|DerefMut|#[fundamental]" src/`。事故：`Pin` `#66544` [[23]](https://github.com/rust-lang/rust/issues/66544)。
- [ ] **按决策树定位并收敛 `E0117` / `E0210` 孤儿报错**：核查 `Trait` 与 `T0..=Tn` 归属及首个本地类型前是否存在未覆盖参数；对外满足外部 trait 统一套 `#[repr(transparent)]` Newtype（0 B 增幅），仅加便捷方法则建本地 Extension Trait，远离投影绕行。命令：`rustc --explain E0117 && rustc --explain E0210`。机制：第 3.2、4.2 节 [[10]](https://rust-lang.github.io/rfcs/2451-re-rebalancing-coherence.html)。
- [ ] **拆解 `E0119` 跨 Crate 未知冲突原因**：报错出现 `upstream crates may add a new impl` 时，用 `cargo tree` 查明相关类型与 trait 归属，确认跨 Crate 负向推理阻断点，改以收窄局部实现、反转参数位或封装本地类型消解交集。命令：`cargo tree -i <upstream-crate> && rustc --explain E0119`。机制：第 2.2 节 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/coherence.rs)。
- [ ] **监控单 Trait Blanket Impl 数量与 Coherence 编译耗时**：若 `-Ztime-passes` 显示 `coherence_checking` 耗时超前端总耗时 10.0% 或单 trait 挂载 blanket impl 超 5 条，评估 `PotentialSiblings::Unfiltered` 全桶扫描压力，拆分子 trait 或改用具体类型 derive。命令：`RUSTFLAGS="-Ztime-passes" cargo +nightly check 2>&1 | rg "coherence|specialization"`。机制：第 2.1 节与 `calc/07.py`。
- [ ] **核查 `#[repr(transparent)]` Newtype 与 `dyn Trait` 布局尺寸**：打印高频 Newtype 与核心 `dyn Trait` 尺寸，确认透明包装增幅为 0 B、胖指针不超过 16 B，且非必要不堆叠超 3 层多继承超特征控制 `TraitVPtr` 体积。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly check --release 2>&1 | rg "MyVec|dyn "`。机制：第 1.1、1.2 节与 `calc/07.py`。
- [ ] **对计划演进的公共 SDK Trait 实施 Sealed 封口**：审计对外暴露的 `pub trait`，凡不希望下游自行实现且未来需扩方法的接口统一加私有 `private::Sealed` 超特征（无封口且需演进的公共 trait 阈值 = 0）。命令：`rg -n "^pub\s+(unsafe\s+)?trait\s+" src/`。机制：第 4.2 节 [[8]](https://rust-lang.github.io/rfcs/1105-api-evolution.html)。
- [ ] **迁移 `Rust 1.86+` Trait Upcasting 并以 Miri 核查裸对象指针**：清理旧代码中手写的 `as_any()`/`as_super()` 样板方法，同时用 Miri 扫描所有 `*const dyn Trait`/`*mut dyn Trait` 构造路径，无效 vtable 报错阈值 = 0。命令：`rg -n "as_any|as_super|\*(const|mut)\s+dyn\s+" src/ && cargo +nightly miri test`。机制：第 1.2 节 [[15]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。
- [ ] **审计跨 Crate Auto Trait 手写实现与对象边界**：排查所有手写 `Send`/`Sync`/`Unpin` 实现，确保目标为本地名义类型且未试图为 `dyn Trait` 或 `?Sized` 泛参强写实现，自定义容器补齐泛型约束。命令：`rg -n "impl.*(Send|Sync|Unpin)\s+for\s+" src/`。机制：第 3.3 节 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_analysis/src/coherence/orphan.rs)。
- [ ] **复算工作区分桶比对成本与 vtable 布局指标**：重构核心 trait 层次或评估新增 blanket impl 影响前，运行本地复算脚本核对 vtable 字节、分桶核验对数与多态足迹。命令：`python3 calc/07.py`。

---

## 延伸阅读

本书相邻篇目：

- [RS-08｜类型与容器｜泛型、单态化与动态分派的代价](./08-generics-monomorphization.md)：对象安全细则、单态化代码膨胀实测、`#[inline]` 与 AFIT/RPITIT 实现。
- [RS-09｜语言机制｜闭包、迭代器与零开销抽象](./09-closure-iterator-zero-cost.md)：`Fn`/`FnMut`/`FnOnce`（`#[fundamental]` 特征）与 `Iterator` 零开销抽象。
- [RS-12｜语言机制｜Pin/Projection 与自引用结构](./12-pin-project-self-referential.md)：`Pin<Ptr>` 不可移动不变量与结构投影安全。
- [RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md)：`Send`/`Sync` auto trait 推导、负面实现与手写 `unsafe impl` 边界。
- [RS-20｜编译器与规格｜MIR、borrow checker 与 Polonius](./20-mir-borrow-checker.md)：新一代 trait 求解器全局化路线与借用检查器演进。

兄弟书相关篇目：

- [Go 源码长卷 · GS-07 interface 与 reflect 的运行时布局](https://zyaochen.github.io/go-source-scroll/07-interface-reflect/)：对照 Go 隐式结构接口、16 B `iface` 与运行期 `runtime.itab` 缓存表。
- [Go 源码长卷 · GS-01 编译前端与类型检查](https://zyaochen.github.io/go-source-scroll/01-compile-frontend/)：对照 Go 编译前端与 Rust `rustc_hir_analysis` 分工。

---

## 参考文献

[1] The Rust Project Developers. The Rust Reference: Implementations (2025) [https://doc.rust-lang.org/reference/items/implementations.html](https://doc.rust-lang.org/reference/items/implementations.html)

[2] The Rust Project Developers. The Rust Reference: Special types and traits (2025) [https://doc.rust-lang.org/reference/special-types-and-traits.html](https://doc.rust-lang.org/reference/special-types-and-traits.html)

[3] The Rust Compiler Team. Rust Compiler Development Guide: Coherence checking (2025) [https://rustc-dev-guide.rust-lang.org/coherence.html](https://rustc-dev-guide.rust-lang.org/coherence.html)

[4] sunface. 《Rust 语言圣经》（rust-course）特征与孤儿规则 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[5] The Rust Project Developers. The Rustonomicon (2025) [https://doc.rust-lang.org/nomicon/](https://doc.rust-lang.org/nomicon/)

[6] Niko Matsakis. Little Orphan Impls (2015) [https://smallcultfollowing.com/babysteps/blog/2015/01/14/little-orphan-impls/](https://smallcultfollowing.com/babysteps/blog/2015/01/14/little-orphan-impls/)

[7] Niko Matsakis. Rust RFC 1023: Rebalancing Coherence (2015) [https://rust-lang.github.io/rfcs/1023-rebalancing-coherence.html](https://rust-lang.github.io/rfcs/1023-rebalancing-coherence.html)

[8] Aaron Turon. Rust RFC 1105: API Evolution (2015) [https://rust-lang.github.io/rfcs/1105-api-evolution.html](https://rust-lang.github.io/rfcs/1105-api-evolution.html)

[9] Aaron Turon. Rust RFC 1210: Impl Specialization (2015) [https://rust-lang.github.io/rfcs/1210-impl-specialization.html](https://rust-lang.github.io/rfcs/1210-impl-specialization.html)

[10] Sean Griffin. Rust RFC 2451: Re-Rebalancing Coherence (2018) [https://rust-lang.github.io/rfcs/2451-re-rebalancing-coherence.html](https://rust-lang.github.io/rfcs/2451-re-rebalancing-coherence.html)

[11] The Rust Release Team. Announcing Rust 1.41.0: Relaxed restrictions when implementing traits (2020) [https://blog.rust-lang.org/2020/01/30/Rust-1.41.0/](https://blog.rust-lang.org/2020/01/30/Rust-1.41.0/)

[12] lcnr (Rust Types Team). Rustc Trait System Refactor Initiative Update: Stabilizing -Znext-solver=coherence (2024) [https://blog.rust-lang.org/inside-rust/2024/12/04/trait-system-refactor-initiative/](https://blog.rust-lang.org/inside-rust/2024/12/04/trait-system-refactor-initiative/)

[13] The Rust Release Team. Announcing Rust 1.84.0: Migration to the next-generation trait solver begins (2025) [https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)

[14] The Rust Release Team. Announcing Rust 1.84.1 (2025) [https://blog.rust-lang.org/2025/01/30/Rust-1.84.1/](https://blog.rust-lang.org/2025/01/30/Rust-1.84.1/)

[15] The Rust Release Team. Announcing Rust 1.86.0: Trait upcasting (2025) [https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)

[16] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_next_trait_solver/src/coherence.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_next_trait_solver/src/coherence.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_next_trait_solver/src/coherence.rs)

[17] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_trait_selection/src/traits/coherence.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/coherence.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/coherence.rs)

[18] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_hir_analysis/src/coherence/orphan.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_analysis/src/coherence/orphan.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_hir_analysis/src/coherence/orphan.rs)

[19] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_middle/src/ty/vtable.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/ty/vtable.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/ty/vtable.rs)

[20] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_trait_selection/src/traits/vtable.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/vtable.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/vtable.rs)

[21] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/ops/deref.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ops/deref.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ops/deref.rs)

[22] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/convert/mod.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/convert/mod.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/convert/mod.rs)

[23] rust-lang/rust. Issue #66544: Pin is unsound due to rogue Deref/DerefMut implementations (2019) [https://github.com/rust-lang/rust/issues/66544](https://github.com/rust-lang/rust/issues/66544)

[24] The Rust Project Developers. The Rust Unstable Book: negative_impls (2025) [https://doc.rust-lang.org/beta/unstable-book/language-features/negative-impls.html](https://doc.rust-lang.org/beta/unstable-book/language-features/negative-impls.html)

[25] rust-lang/rust. Issue #124559: Tracking issue for future-incompatibility lint uncovered_param_in_projection (2024) [https://github.com/rust-lang/rust/issues/124559](https://github.com/rust-lang/rust/issues/124559)

[26] Manish Goregaokar (Rust Blog). Fearless Concurrency in Firefox Quantum (2017) [https://blog.rust-lang.org/2017/11/14/Fearless-Concurrency-In-Firefox-Quantum/](https://blog.rust-lang.org/2017/11/14/Fearless-Concurrency-In-Firefox-Quantum/)

[27] Yuchen Wu, Edward Wang & Andrew Hauck (Cloudflare). Open sourcing Pingora: our Rust framework for building programmable network services (2024) [https://blog.cloudflare.com/pingora-open-source/](https://blog.cloudflare.com/pingora-open-source/)

---

上一篇：[RS-06｜类型与容器｜HashMap：SipHash、hashbrown 与 RawTable](./06-hash-sip-hashbrown.md) · [目录](./README.md) · 下一篇：[RS-08｜类型与容器｜泛型、单态化与动态分派的代价](./08-generics-monomorphization.md)
