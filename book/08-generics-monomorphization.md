# RS-08｜类型与容器｜泛型、单态化与动态分派的代价

> **一句话**：Rust 将泛型多态拆成编译期单态化（monomorphization）与运行期虚表（vtable）两条轨道——单态化在 `rustc_monomorphize` 按具体类型展开并经 `LocalCopy` 复制进最多 16 个发布代码生成单元以换取零虚表跳与内联，而 `dyn Trait` 用 16 B 胖指针与固定三字头虚表斩断笛卡尔组合爆炸，并在 Rust 1.75 至 1.86 间补齐静态异步特征与首超类零开销上转。
>
> 🎯 **这篇文档解决什么问题**：
> - 仅给反序列化器加了泛型 `Read` 与 `#[inline(always)]`，微基准延迟仅增 10%，集成后 Wasm 编译耗时却扩至 4 倍、产物体积扩至 3 倍；
> - 给泛型函数随手加 `#[inline]` 试图跨 crate 提速，运行时吞吐未涨反降，200 万行代码库的发布全量构建却拖到 30 分钟；
> - 将 Rust 1.75 原生 `async fn` 写进核心网关 trait 后，`Box<dyn HttpModule>` 立刻触发 `E0038` 编译报错，团队被迫退回 `#[async_trait]`；
> - 用 `transmute` 或 `ptr::eq` 拆解 `&dyn Trait` 胖指针做向下转型或判等，换编译器版本或跨代码生成单元即触发未定义行为或误判。
>
> 使用方式：第 1 章剖析 `rustc_monomorphize` 收集、分区与非泛型内核瘦身；第 2 章解剖 16 B 胖指针、vtable 几何与 `dyn` 兼容性；第 3 章对照四档 `#[inline]`、1 亿次调用模型与 32 KiB L1i 阈值；第 4 章串起 Rust 1.51 至 1.91.1 演进；第 5 章复盘 TiKV、`pdx.tools`、`mopa`/`traitobject`、Pingora `#509` 公开案例与 100 类处理器推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **单态化用编译耗时与体积换零虚表跳，优化构建中会跨 CGU 与跨 crate 重复放大**：`rustc_monomorphize` 按「HIR 根收集 → MIR 遍历 → CGU 分区合并」展开可达类型 [[3]](https://rustc-dev-guide.rust-lang.org/backend/monomorph.html)[[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/collector.rs)。Rust 1.91.1 在 `-O2`/`-O3` 默认关闭 `share_generics` 并启 16 个 CGU（增量默认 256 个），泛型与 `#[inline]` 走 `LocalCopy`，同一 1,200 行 LLVM IR 在 8 个兄弟 crate 间最多放大 128 倍至 153,600 行 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs)[[24]](https://tikv.org/blog/generics-compile-time-rust/)。
- **「薄泛型壳 + 非泛型内核」或边界 `&mut dyn` 可压降 97% 以上膨胀体积**：100 类处理器各占 4.0 KiB 在 12 组外层包装下全量单态化达 4,800.0 KiB（4.69 MiB）；拆出 64 B 薄壳 + 3.0 KiB 非泛型内核（标准库 `RawVec<T, A>` 委托 `RawVecInner<A>` 范式）在单包装下从 400.0 KiB 压至 9.2 KiB（-97.7%），32 KiB L1i 工作集从 150.0% 溢出压回 11.7% [[22]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)[[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。
- **`dyn Trait` 胖指针 64 位占 16 B，Rust 1.86 稳定首超类零跳上转**：`ty/vtable.rs`（Rust 1.91.1）规定虚表前 3 字（24 B）存放 `drop_in_place`（`!needs_drop` 填 `null`）、`size` 与 `align` [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/ty/vtable.rs)。单继承 `D -> C -> B -> A` 嵌入首直接超类前缀实现零开销上转；菱形继承为次超类嵌 8 B `TraitVPtr` 实现单跳上转 [[19]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/vtable.rs)[[11]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。
- **虚表单次开销约 2.0–6.5 ns，在微秒级缓冲 I/O 边界被稀释至 0.7% 以下**：1 亿次 1.0 ns 小调用下，内联泛型耗时 50.0–100.0 ms，`dyn` 单态热命中 300.0 ms、多态误预测 750.0 ms（7.50×）；而 1,000 ns（1 µs）调用体上虚表税仅占 0.20%–0.65% [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。
- **`#[inline(always)]` 在百行函数上是膨胀源，AFIT 暂不满足 `dyn` 兼容**：Rust 1.91.1 MIR 内联器仍守阈值，但 `mono.rs` 连 `-O0` 都强走 `LocalCopy` 且 LLVM 侧强展开，`pdx.tools` 300 行词法器加此标注把 `Country::deserialize` 扩至 135,861 B（3.7×） [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs)[[21]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/inline.rs)[[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)；Rust 1.75 AFIT/RPITIT 走匿名 GAT 静态降糖不兼容 `dyn`，Pingora `#509` 仍需保留 `async-trait` [[10]](https://blog.rust-lang.org/2023/12/21/async-fn-rpit-in-traits/)[[29]](https://github.com/cloudflare/pingora/issues/509)。

沿着「结构、时序、成本、演进」四维，本篇落在类型与容器层：解剖 `rustc_monomorphize`、`VtblEntry`、`dyn_compatibility` 与 MIR 内联器结构与时序，以 `calc/08.py` 复算 100 类处理器体积、1 亿次调用延迟、64 位虚表几何与 32 KiB L1i 占比，并串联 Rust 1.0 至 1.91.1 演进（阅读地图对照《Rust 语言圣经》[[2]](https://github.com/sunface/rust-course) 与 Rust Reference [[1]](https://doc.rust-lang.org/reference/types/trait-object.html)，细节以 Rust 1.91.1 一手源码与 RFC 核实）。边界：trait 一致性与孤儿规则归 [RS-07](./07-trait-coherence-orphan.md)，闭包与迭代器归 [RS-09](./09-closure-iterator-zero-cost.md)，`async`/`Pin` 归 [RS-10](./10-async-pin-await.md)，MIR 与求解器归 [RS-20](./20-mir-borrow-checker.md)，Go 接口与字典对照见 [GS-07](https://zyaochen.github.io/go-source-scroll/07-interface-reflect/)。

![Rust 泛型与分派十年演进：从单态化到上转](assets/08-generics-monomorphization/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 泛型为何拖慢编译、胀大产物，`RawVecInner` 怎么瘦身 | `collector.rs`、`partitioning.rs`、`LocalCopy`、非泛型内核 | `cargo llvm-lines`、`twiggy` |
| 第 2 章 | `dyn Trait` 占多大、为何 `E0038` 拦泛型方法、为何禁比虚表 | 16 B 胖指针、DSA 24 B 头、`TraitVPtr`、`dyn_compatibility.rs` | `rustc --explain E0038`、`miri` |
| 第 3 章 | `#[inline]` 四档差在哪，何时静态泛型反不如 `dyn` | MIR 阈值 50/100/30、1 亿次模型、32 KiB L1i 缓存 | `cargo-show-asm`、`perf stat` |
| 第 4 章 | 常量泛型、AFIT/RPITIT、Trait 上转与 `polymorphize` 现状 | RFC 3185/3425、1.84 正名、1.86 零跳上转、PR `#112448` | `cargo build --timings` |
| 第 5 章 | 真实项目踩过哪些单态化、内联与胖指针坑 | TiKV、`pdx.tools`、`mopa`/`traitobject`、Pingora `#509` | `cargo bloat`、`cargo audit` |
| 第 6 章 | 编译变慢、二进制超限或内联退化怎么查与设门禁 | 12 项量化核查与 CI 体积基线 | `cargo llvm-lines`、`twiggy` |

---

## 第 1 章 · 单态化实现与代码膨胀机制：从 `collector.rs` 到 `RawVecInner`

汇编指令集不认识类型参数 `T` [[3]](https://rustc-dev-guide.rust-lang.org/backend/monomorph.html)。Russ Cox 在 2009 年将其归结为「泛型三难抉择」（The Generic Dilemma）：不提供泛型让程序员慢（C），编译期特化展开让编译器慢且二进制膨胀（C++、Rust 单态化），或运行期隐式装箱擦除类型让执行慢（Java、动态接口） [[4]](https://research.swtch.com/generic)。Rust 默认押注第二条，并把第三条留作显式可选的 `dyn Trait`。

### 1.1 两阶段单态化收集：从 HIR 根发现到 MIR 可达图

单态化（monomorphization，编译期按每组具体类型实参生成独立机器码副本的过程）位于 `rustc` 后端入口 `compiler/rustc_monomorphize/src/collector.rs`（Rust 1.91.1） [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/collector.rs)。它构建一张有向「单态项图」：节点是具体化的 `MonoItem`（函数、方法、闭包、静态量或 `DropGlue`），边表示 LLVM 制品间的引用依赖。

```rust
// compiler/rustc_monomorphize/src/collector.rs (Rust 1.91.1 精简)
pub(crate) fn collect_crate_mono_items<'tcx>(
    tcx: TyCtxt<'tcx>,
    strategy: MonoItemCollectionStrategy,
) -> (Vec<MonoItem<'tcx>>, UsageMap<'tcx>) {
    let roots = collect_roots(tcx, strategy); // 阶段 1：遍历 HIR 找公开非泛型根
    let state = SharedState { visited: MTLock::new(..), mentioned: MTLock::new(..), usage_map: .. };
    par_for_each_in(roots, |root| {
        collect_items_root(tcx, dummy_spanned(*root), &state, tcx.recursion_limit());
    }); // 阶段 2：并行遍历 MIR，顺具体化调用与引用边递归收集并稳定排序
    (state.visited.into_inner().into_sorted(hcx, true), state.usage_map.into_inner())
}
```

源码揭示了四处极易被忽略的收集行为：

1. **四类引用边均触发实例化**：除 `CALL` 终结符外，取函数指针（`let f = print_val::<i32>;`）、`DropGlue` 递归析构与 `Unsizing` 强转（`&val as &dyn Trait`）都会引入依赖边。其中 `Unsizing` 强转最隐蔽——为了填满虚表，收集器会为具体类型实例化 trait 下的全部 `dyn` 兼容方法，即使程序从未调用其中某些方法 [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/collector.rs)。
2. **惰性（Lazy）与急切（Eager）双策略**：非增量发布构建走 Lazy，仅实例化可达项压小体积；增量编译或 `-Clink-dead-code` 走 Eager，提前拉入全部非泛型函数、`DropGlue` 与默认 trait 方法以稳定增量缓存边界。
3. **「提及项」（Mentioned Items）保常量求值一致**：优化前先在 `mentioned_items` 记录语法出现过的项；收集器对被死代码消除裁掉的提及项照样执行常量求值检查但不出码，防「debug 报错、release 编过」。
4. **单态化在调用方 crate 落地**：库 crate X 的 `.rlib` 仅存泛型 MIR 元数据；下游 crate Y 调用 `foo::<MyType>()` 时才在 Y 本地出码 [[3]](https://rustc-dev-guide.rust-lang.org/backend/monomorph.html)[[8]](https://matklad.github.io/2021/09/04/fast-rust-builds.html)。兄弟 crate Y 与 Z 各自调用 `foo::<String>()` 时会独立重复编译。另注：`collector.rs` 当前对编译期已求值完毕的 `const fn` 仍会生成一个单态项。

### 1.2 代码生成单元（CGU）分区、`LocalCopy` 复制与 `share_generics` 开关

`compiler/rustc_monomorphize/src/partitioning.rs` 将单态项图划进若干代码生成单元（CGU），每个 CGU 对应一个独立 LLVM Module 以支持多核并行出码 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/partitioning.rs)。由于 LLVM 过程间优化默认止步于 Module 边界，分区算法按三步平衡并行度与体积：

1. **双 CGU 起步**：每源码模块拆出稳定非泛型 CGU 与易变泛型 CGU（`is_volatile`），防单条泛型引用变动波及整模块非泛型代码。
2. **按内联重叠度与最小尺寸合并**：据 `rustc_session/src/session.rs`（Rust 1.91.1），增量默认上限 256 个 CGU，非增量默认 16 个 CGU。`merge_codegen_units` 优先挑选内联项重叠度最高（`compute_inlined_overlap`）的 CGU 合并以压低重复；非增量且未手动设 `-C codegen-units` 时，`partitioning.rs` 第 387 行执行 `const NON_INCR_MIN_CGU_SIZE: usize = 1800`，把低于 1,800 的小 CGU 继续合并 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/partitioning.rs)[[26]](https://nnethercote.github.io/2023/08/25/how-to-speed-up-the-rust-compiler-in-august-2023.html)。
3. **符号内部化**：仅在本 CGU 内引用的项标为 `Linkage::Internal`，方便 LLVM 内联后彻底删除原体。

真正决定复制倍数的是 `compiler/rustc_middle/src/mir/mono.rs` 的 `InstantiationMode` 与 `rustc_session/src/config.rs` 的 `share_generics()` [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs)：

```rust
// compiler/rustc_middle/src/mir/mono.rs & rustc_session/src/config.rs (Rust 1.91.1 节选)
pub enum InstantiationMode {
    GloballyShared { may_conflict: bool }, // 全 crate 仅 1 份，外部链接共享
    LocalCopy,                             // 每个引用该项的 CGU 各持 1 份 Internal 私有副本
}
pub fn share_generics(&self) -> bool {
    match self.unstable_opts.share_generics {
        Some(setting) => setting,
        None => match self.optimize {
            OptLevel::No | OptLevel::Less | OptLevel::Size | OptLevel::SizeMin => true,
            OptLevel::More | OptLevel::Aggressive => false, // -O2/-O3 默认关闭跨 crate 共享
        },
    }
}
```

在 `cargo build`（`-O0`）下，`share_generics()` 为 `true` 且泛型默认 `GloballyShared`；切到 `cargo build --release`（`-O3`）后，`share_generics()` 关闭，且所有泛型与 `#[inline]` 切为 `LocalCopy`。

![单态化流水线：收集、分区与跨 CGU 复制](assets/08-generics-monomorphization/fig-02.svg)

按 `calc/08.py` 复算单份 1,200 行 LLVM IR 的泛型函数：`GloballyShared` 仅编 1,200 行；发布构建单 crate 跨 16 个 CGU 复制后达 19,200 行（16×）；若 8 个兄弟 crate 各自实例化并触及全部 16 个 CGU，链接去重前总 IR 工作量上限放大至 153,600 行（128×）。开启 `lto = "thin"` 能在链接期跨边界内联去重，但无法消除前期多 crate 的重复单态化。

### 1.3 笛卡尔组合爆炸算术与非泛型内核瘦身（`RawVecInner` 范式）

多层泛型嵌套会制造笛卡尔积爆炸：外层 $`R`$ 种数据源 × 中层 $`D`$ 种编解码 × $`E`$ 种调试/校验包装，会把内层每个类型展开 $`R \times D \times E`$ 份。标准库自身在 `library/alloc/src/raw_vec/mod.rs`（Rust 1.91.1）给出了教科书解法——把类型无关的扩容逻辑从 `RawVec<T, A>` 沉入只对分配器泛型的 `RawVecInner<A>` [[22]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)：

```rust
// library/alloc/src/raw_vec/mod.rs (Rust 1.91.1 节选)
#[cfg_attr(not(feature = "panic_immediate_abort"), inline(never))]
#[track_caller]
fn capacity_overflow() -> ! { panic!("capacity overflow"); }

pub(crate) struct RawVec<T, A: Allocator = Global> {
    inner: RawVecInner<A>,
    _marker: PhantomData<T>,
}
struct RawVecInner<A: Allocator = Global> { ptr: Unique<u8>, cap: Cap, alloc: A }
```

`RawVec<T, A>` 只在薄泛型壳把编译期常量 `T::LAYOUT` 传给 `RawVecInner<A>`，无论程序实例化多少种 `Vec<T>`，扩容与溢出逻辑全程序只编 1 份，且 `capacity_overflow()` 显式标 `#[inline(never)]`。2020 年 Nicholas Nethercote 凭 `cargo-llvm-lines` 将 `RawVec::grow` 非泛型主体拆出（PR `#72013`），直接为 `rustc` 带来最高 5% 编译提速 [[6]](https://nnethercote.github.io/perf-book/compile-times.html)[[30]](https://github.com/dtolnay/cargo-llvm-lines)。业务代码对 `impl AsRef<Path>` 或大型泛型管道同样适用「外层薄壳 + 唯一非泛型内核」（`momo` 模式）：

```rust
pub fn load_config<P: AsRef<Path>>(path: P) -> io::Result<Config> { load_config_inner(path.as_ref()) }
fn load_config_inner(path: &Path) -> io::Result<Config> { /* 全程序只编译 1 份 */ }
```

由 `calc/08.py` 复算 100 类处理器模型（单管道 4.0 KiB，含 1.0 KiB 类型特化 + 3.0 KiB 通用内核；`dyn` 为 1 体 4.0 KiB + 100 张 32 B 虚表；薄壳 64 B）：

| 组合倍率 $`M`$ | 单态实例数 | 全量单态化体积 | `dyn`（1 体 + 100 虚表） | 全量 / `dyn` 倍率 | 薄壳 64 B + 3.0 KiB 内核 | 较全量节省 |
|---:|---:|---:|---:|---:|---:|---:|
| $`M = 1`$ | 100 | 400.0 KiB（0.39 MiB） | 7.1 KiB | 56.1× | 9.2 KiB | -97.7% |
| $`M = 4`$ | 400 | 1,600.0 KiB（1.56 MiB） | 7.1 KiB | 224.6× | 28.0 KiB | -98.2% |
| $`M = 12`$ | 1,200 | 4,800.0 KiB（4.69 MiB） | 7.1 KiB | 673.7× | 78.0 KiB | -98.4% |

![泛型组合爆炸与非泛型内核瘦身剖面](assets/08-generics-monomorphization/fig-03.svg)

仅把 75% 类型无关逻辑沉入非泛型内核即可压降 97.7%–98.4% 代码体积，同时零破坏性保留调用侧泛型体验。

---

## 第 2 章 · `dyn Trait` 底层解剖：胖指针、vtable 布局与 `dyn` 兼容性

需存放异构类型集合（如 `Vec<Box<dyn HttpModule>>`）、开放下游插件或切断泛型组合爆炸时，Rust 以 `dyn Trait`（trait object）承载运行期动态分派 [[1]](https://doc.rust-lang.org/reference/types/trait-object.html)。不同于 C++ 把 `vptr` 嵌进对象头，Rust 采用外置胖指针：值 `T` 零额外字节，仅在强转为特征对象时附挂虚表指针。

### 2.1 16 B 胖指针、三字 DSA 虚表头与 `DynMetadata` 比较陷阱

64 位平台上，普通引用 `&T`/`Box<T>` 占 8 B，而 `&dyn Trait`、`Box<dyn Trait>`、`*const dyn Trait` 均占 16 B，含 `data_ptr` 与 `vtable_ptr` 两字。Rust 语言规格不承诺两字排布先后顺序，也不稳定虚表 ABI，任何用 `#[repr(C)]` 结构体 `transmute` 胖指针取字段的库均属未定义行为隐患（第 5.3 节 `mopa` 与 `traitobject`）。

Rust 1.91.1 的 `compiler/rustc_middle/src/ty/vtable.rs` 定义了虚表完整条目 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/ty/vtable.rs)：

```rust
// compiler/rustc_middle/src/ty/vtable.rs (Rust 1.91.1 节选)
pub enum VtblEntry<'tcx> {
    MetadataDropInPlace,       // 槽 0 (+0 B)：drop_in_place::<T>；!ty.needs_drop() 时写 null
    MetadataSize,              // 槽 1 (+8 B)：layout.size.bytes()
    MetadataAlign,             // 槽 2 (+16 B)：layout.align.abi.bytes()
    Vacant,                    // 非可分派槽占位（跳过写入）
    Method(Instance<'tcx>),    // 可分派方法函数指针
    TraitVPtr(TraitRef<'tcx>), // 指向独立超类虚表的指针（Trait 上转读取）
}
pub const COMMON_VTABLE_ENTRIES: &'tcx [VtblEntry<'tcx>] =
    &[VtblEntry::MetadataDropInPlace, VtblEntry::MetadataSize, VtblEntry::MetadataAlign];
```

两处细节直接影响正确性与开销：第一，前 3 字固定为 24 B DSA 头供析构与 `size_of_val`/`align_of_val` 读取，当 `!ty.needs_drop()` 时槽 0 直接填 `Pointer::null()` 省去空析构函数；第二，`library/core/src/ptr/metadata.rs` 明确警告 `DynMetadata` 比较跨 CGU 不可靠——同类型同 trait 的虚表会在多 CGU 重复生成导致 `std::ptr::eq` 对同对象返回 `false`，而 CGU 内合并或链接器 ICF 又可能令不同类型虚表地址重合返回 `true`，仅比较对象地址应改用 `std::ptr::addr_eq`。

### 2.2 多继承与菱形继承的 `prepare_vtable_segments` 布局算术

为支持 Rust 1.86 稳定的 trait upcasting（特征上转），`compiler/rustc_trait_selection/src/traits/vtable.rs` 的 `prepare_vtable_segments_inner` 采用分段前缀嵌入 [[19]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/vtable.rs)：

1. **首直接超类前缀共享（零成本上转）**：每个 trait 将首个直接超类的完整虚表嵌为前缀。单继承链 `D -> C -> B -> A` 产出 `[DSA, A, B, C, D]`，沿首超类链上转无需改写 `vtable_ptr`（0 条指令）。
2. **次超类嵌入 `TraitVPtr`（单跳上转）**：菱形继承 `D -> (B, C) -> A` 产出 `[DSA, A, B, C, C-vptr, D]`，其中 `C-vptr` 为 8 B `TraitVPtr` 指向独立 `VTable<T, C>`；`&dyn D` 上转 `&dyn C` 仅执行 1 次内存加载换指针。无方法的纯空超类通过 `has_entries` 跳过 `TraitVPtr` 写入。

由 `calc/08.py` 复算 64 位各类虚表字节几何（按 `(具体类型, 特征)` 静态存储于只读段，100 类型 × 5 方法仅 6.25 KiB）：

| 特征继承形态 | 公共头槽（DSA） | 方法槽数 | `TraitVPtr` 槽数 | 总字数 | 64 位体积 | 上转行为说明 |
|---|---:|---:|---:|---:|---:|---|
| `dyn Send`（0 方法） | 3 | 0 | 0 | 3 | 24 B | 仅含 `drop_in_place`/`size`/`align` |
| `dyn Any`（1 方法 `type_id`） | 3 | 1 | 0 | 4 | 32 B | 1.86 起任意 `: Any` 子特征可直接上转 |
| 单特征（5 方法） | 3 | 5 | 0 | 8 | 64 B | 刚好占满 1 条 64 B 缓存行 |
| 单继承链 `D -> C -> B -> A`（每层 2 方法） | 3 | 8 | 0 | 11 | 88 B | `D` 上转 `C`/`B`/`A` 全为 0 指令开销 |
| 菱形继承 `D -> (B, C) -> A`（每层 2 方法） | 3 | 8 | 1 | 12 | 96 B | `D -> B`/`A` 0 跳；`D -> C` 读 `C-vptr` 1 跳 |
| 三父多继承 `D -> (A, B, C)`（每层 2 方法） | 3 | 8 | 2 | 13 | 104 B | `D -> A` 0 跳；`D -> B`/`C` 各 1 跳 |

![胖指针与 vtable 布局：零成本首超类与多继承](assets/08-generics-monomorphization/fig-04.svg)

多超类定义时将最高频上转的超类排在第一位，即可令该方向享受零指令前缀复用。

### 2.3 `dyn` 兼容性（原对象安全）的五类编译期拦截与 `Self: Sized` 逃生门

2024 年 8 月 `rust-lang/lang-team#286` 将易混内存安全的「object safety」正式更名为「`dyn` compatibility」，并于 Rust 1.84 同步更新 `E0038` 诊断与文档 [[14]](https://github.com/rust-lang/lang-team/issues/286)[[1]](https://doc.rust-lang.org/reference/types/trait-object.html)。据 Rust 1.91.1 的 `rustc_trait_selection/src/traits/dyn_compatibility.rs`，凡在擦除 `Self` 后无法填入固定长度虚表的五类定义一律拦截：

1. **Trait 要求 `Self: Sized`**（`SizedSelf`）：`dyn Trait` 为 `!Sized`，无法满足自身约束。
2. **方法含类型或常量泛型参数**（`MethodViolationCode::Generic`，检查 `own_counts.types > 0 || own_counts.consts > 0`）：有限虚表无法枚举无限实参组合。
3. **无合法接收者或在非接收者位出现 `Self`**（`StaticMethod` / `ReferencesSelfInput` / `ReferencesSelfOutput` / `UndispatchableReceiver`）：无 `self` 无胖指针可查；按值收发 `Self` 无法定栈帧尺寸。合法接收者限于 `&self`、`&mut self`、`Box<Self>`、`Rc<Self>`、`Arc<Self>`、`Pin<P>` 等满足 `DispatchFromDyn` 的指针壳。
4. **关联常量与 GAT**（`AssocConst` / `GAT`）：关联常量无对象绑定语法，GAT 带泛型无法定型；普通关联类型可在 `dyn Trait<Item = u8>` 中显式绑定。
5. **RPITIT 与 AFIT**（`ReferencesImplTraitInTrait`）：各实现体返回的不透明类型或 `Future` 尺寸各异 [[10]](https://blog.rust-lang.org/2023/12/21/async-fn-rpit-in-traits/)。

同时 `hir_ty_lowering/dyn_compatibility.rs` 第 68 行限定仅允许 1 个主特征 + 任意个无方法 auto trait（如 `dyn Read + Send + Sync`）。若仅少数便利方法不兼容（如 `Iterator::map`），加上 `where Self: Sized` 即可经 `is_vtable_safe_method` 豁免入表，在静态泛型上下文照常使用。

![dyn 兼容性边界：编译期拦截的五类违规项](assets/08-generics-monomorphization/fig-05.svg)

---

## 第 3 章 · 内联标注与分派代价：`#[inline]` 四态、1 亿次调用与 L1i 缓存阈值

内联是「一切优化之母」：它不仅省下 `call`/`ret`，更将函数体拆入调用方 CFG 解锁常量折叠、死分支消除与自动向量化 [[7]](https://matklad.github.io/2021/07/09/inline-in-rust.html)。静态泛型与 `dyn` 在微基准中的性能鸿沟几乎全源于此，但滥用内联会成倍引爆 `LocalCopy` 与体积膨胀。

### 3.1 `#[inline]` 四档属性在 MIR 阈值与跨 crate 实例化中的真实行为

Rust 1.91.1 中 `#[inline]` 同时作用于 `.rlib` MIR 导出、`mono.rs` 实例化模式与 `rustc_mir_transform/src/inline.rs` 成本门限 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs)[[21]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/inline.rs)：

```rust
// compiler/rustc_mir_transform/src/inline.rs (Rust 1.91.1 节选)
const HISTORY_DEPTH_LIMIT: usize = 20;
const TOP_DOWN_DEPTH_LIMIT: usize = 5;
let mut threshold = if self.caller_is_inline_forwarder || self.past_depth_limit() {
    tcx.sess.opts.unstable_opts.inline_mir_forwarder_threshold.unwrap_or(30)
} else if tcx.cross_crate_inlinable(callsite.callee.def_id()) {
    tcx.sess.opts.unstable_opts.inline_mir_hint_threshold.unwrap_or(100)
} else {
    tcx.sess.opts.unstable_opts.inline_mir_threshold.unwrap_or(50)
};
if callee_body.basic_blocks.len() <= 3 { threshold += threshold / 4; } // 30->37, 50->62, 100->125
```

四档标注的精确机制对照如下：

1. **无标注（`InlineAttr::None`）**：同 crate 内按 MIR 阈值 50（≤ 3 块加至 62）与 LLVM 自由决策；跨 crate 时非泛型走 `GloballyShared` 不内联（除非 LTO），泛型自带 MIR 天然可跨 crate 内联 [[7]](https://matklad.github.io/2021/07/09/inline-in-rust.html)。
2. **`#[inline]`（`InlineAttr::Hint`）**：核心职责是「跨 crate 可内联开关」，将非泛型 MIR 写入 `.rlib`、阈值放宽至 100（≤ 3 块 125）并在优化构建走 `LocalCopy`。适合库的公开小非泛型函数；写在私有或大型泛型函数上通常冗余且拖慢编译 [[5]](https://nnethercote.github.io/perf-book/inlining.html)[[7]](https://matklad.github.io/2021/07/09/inline-in-rust.html)。
3. **`#[inline(always)]`（`InlineAttr::Always`）**：`inline.rs` 第 454 行对它仍守 MIR 阈值（防拖垮编译器），但 LLVM 侧附带 `alwaysinline` 强力展开；且 `mono.rs` 第 206 行连 `-O0` 调试构建都强制走 `LocalCopy` [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs)[[21]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/inline.rs)。在百行函数上使用曾令单个反序列化函数扩至 3.7×（135,861 B） [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。
4. **`#[inline(never)]`（`InlineAttr::Never`）**：禁止内联外，`mono.rs` 第 218 行专门将标此属性的泛型函数豁免 `LocalCopy` 切回 `GloballyShared`，把 16 份 CGU 副本压回 1 份，最适合 panic 路径与冷分支。

![四种内联标注在单态化与跨 crate 中的行为差异](assets/08-generics-monomorphization/fig-06.svg)

面对 1 个热调用点 + 多个冷调用点的大函数，Rust Performance Book 推荐热冷拆分：核心放私有 `#[inline(always)]` 供热路径直调，冷路径经 `#[inline(never)]` 外壳转发 [[5]](https://nnethercote.github.io/perf-book/inlining.html)。同时注意内联非传递性，且密码学 SIMD（如 `curve25519-dalek` 配 `#[target_feature]`）虽依赖整条算子链内联，但普通业务加注一律以 `cargo bench` 与 `cargo bloat` 实测裁决。

### 3.2 静态分派、虚表分派与封闭 `enum`：1 亿次调用耗时与开销稀释

按 `calc/08.py` 建立 3 GHz 级 x86_64 核心的 1 亿次 1.0 ns 小函数体分派示意模型：

| 分派与内联模式 | 单次耗时 | 1 亿次总耗时 | 较标量内联增量 | 相对倍率 | 硬件瓶颈来源 |
|---|---:|---:|---:|---:|---|
| 静态泛型（内联 + 折叠/向量化） | 0.5 ns/op | 50.0 ms | -50.0 ms | 0.50× | 消除调用帧并触发跨边界常量折叠 |
| 静态泛型（内联标量执行） | 1.0 ns/op | 100.0 ms | +0.0 ms | 1.00× | 纯载荷 ALU 执行 |
| 静态泛型（`#[inline(never)]`） | 2.5 ns/op | 250.0 ms | +150.0 ms | 2.50× | 直接 `call`/`ret` 与调用约定开销 |
| `dyn Trait`（单态目标，BTB 命中） | 3.0 ns/op | 300.0 ms | +200.0 ms | 3.00× | 加载 `vtable[slot]` + 间接 `call`（+2.0 ns） |
| `dyn Trait`（多态乱序，BTB 误预测） | 7.5 ns/op | 750.0 ms | +650.0 ms | 7.50× | ~15 周期分支目标误预测 + 虚表加载（+6.5 ns） |

1.0 ns 极限尺度下，静态内联领先多态 `dyn` 7.50×–15.0×；变体封闭且数量少（≤ 10）时，封闭 `enum` + `match` 既免虚表与堆分配又可内联（仅需留意对巨型变体套 `Box` 防整 `enum` 膨胀）。可一旦函数体耗时上升，同一笔 `+2.0 ns`/`+6.5 ns` 固定税会迅速稀释（`calc/08.py` 输出）：

| 单次函数体真实耗时 | BTB 命中开销（+2.0 ns）占比 | BTB 误预测开销（+6.5 ns）占比 | 工程判断 |
|---:|---:|---:|---|
| 1.0 ns（单条算术/字段访问） | 200.00% | 650.00% | 留在泛型内联域，不可字段级用 `dyn` |
| 10.0 ns（小哈希/短切片校验） | 20.00% | 65.00% | 热循环优先静态泛型或封闭 `enum` |
| 100.0 ns（中小对象序列化/锁操作） | 2.00% | 6.50% | 视组合爆炸程度抽非泛型内核 |
| 1,000.0 ns（1 µs，缓冲解析/加密块） | 0.20% | 0.65% | 开销落入噪声，优先 `&mut dyn` 降膨胀 |
| 10,000.0 ns（10 µs，I/O / RPC / 解压） | 0.02% | 0.07% | 优先 `dyn Trait` 斩断泛型传染 |

![静态泛型、dyn 虚表与 enum 分派横向对照](assets/08-generics-monomorphization/fig-07.svg)

`pdx.tools` 实测印证了稀释规律：`erased-serde` 在字段级触发 1,000,000 次虚调用致延迟增 35%，而把 `dyn` 移至 32 KiB 缓冲的 `&mut dyn Read` 边界，100 MiB 仅 3,200 次虚调用（减少 312.5×），零延迟损失且体积与编译时间减半 [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。

### 3.3 32 KiB L1i 缓存工作集与单态化反杀运行时吞吐的临界线

微基准常只测单一类型，而线上网关在十余种类型间交替跳转。主流 x86_64 核心 L1i 缓存仅 32 KiB（512 条 64 B 缓存行）。由 `calc/08.py` 复算 12 种活跃类型（4.0 KiB 全量体、64 B 虚表、64 B 薄壳、3.0 KiB 内核）的热工作集：

| 热循环代码组织方式 | 指令工作集体积 | 占用 64 B 缓存行数 | 占 32 KiB L1i 比例 | 硬件取指表现 |
|---|---:|---:|---:|---|
| 12 份全量单态化副本（4.0 KiB/份） | 48.00 KiB | 768 行 | 150.0% | 持续 L1i 驱逐与 L2 取指停顿（~12–14 周期） |
| 1 份 `dyn` 共享体 + 12 张 64 B 虚表 | 4.75 KiB | 76 行 | 14.8% | 常驻 L1i，几乎零指令缓存未命中 |
| 12 份 64 B 薄壳 + 1 份 3.0 KiB 非泛型内核 | 3.75 KiB | 60 行 | 11.7% | 常驻 L1i 且免虚表间接跳转 |

冲破 32 KiB L1i 上限后，L2 取指惩罚（约 4 ns）直接反噬省下的 2.0 ns 虚表跳，令单态化净吞吐反不如共享内核或 `dyn`。

---

## 第 4 章 · 跨版本演进：常量泛型、AFIT/RPITIT、Trait 上转与 `polymorphize` 退场

### 4.1 从 Rust 1.51 `min_const_generics` 到 1.75 AFIT / RPITIT 的静态异步降糖

2021 年 3 月 Rust 1.51 稳定 `min_const_generics`（RFC 2000 MVP），允许整数、`bool` 与 `char` 作编译期常量泛型，终结标准库为 `[T; 0..=32]` 手写 33 份宏 `impl` 的历史 [[9]](https://blog.rust-lang.org/2021/03/25/Rust-1.51.0/)。常量泛型同样按每个不同 `N` 单独单态化，与长度无关的循环仍宜下沉至 `&[u8]` 非泛型内核。

2023 年 12 月 Rust 1.75 同步稳定 RFC 3185（静态 `async fn` in trait，AFIT）与 RFC 3425（返回位 `impl Trait` in trait，RPITIT） [[10]](https://blog.rust-lang.org/2023/12/21/async-fn-rpit-in-traits/)[[12]](https://rust-lang.github.io/rfcs/3185-static-async-fn-in-trait.html)[[13]](https://rust-lang.github.io/rfcs/3425-return-position-impl-trait-in-traits.html)。`async fn fetch(&self) -> Vec<u8>` 在编译器内部降糖为匿名 GAT 承载的 `-> impl Future<Output = Vec<u8>>`，彻底免去 `#[async_trait]` 的 `Pin<Box<dyn Future>>` 堆分配。但截至 Rust 1.91.1 仍存两道边界：公开 trait 裸写 `async fn` 会触发 `async_fn_in_trait` 告警（调用方无法追加 `+ Send`，官方建议配 `trait-variant` 宏） [[10]](https://blog.rust-lang.org/2023/12/21/async-fn-rpit-in-traits/)；且 AFIT/RPITIT 不满足 `dyn` 兼容，构造 `Box<dyn Trait>` 仍报 `E0038`（第 5.3 节 Pingora `#509`）。

### 4.2 Rust 1.84 `dyn compatibility` 正名与 1.86 Trait 上转的零跳/单跳协议

Rust 1.84（2025 年 1 月）落实 `lang-team#286` 正名 `dyn compatibility` [[14]](https://github.com/rust-lang/lang-team/issues/286)；Rust 1.86（2025 年 4 月）稳定 Trait Upcasting，允许 `&dyn Sub`、`Box<dyn Sub>`、`Arc<dyn Sub>`、`*const dyn Sub` 直接上转超类或 `&dyn Any` [[11]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)，用 4 行零 `unsafe` 淘汰 `mopa`：

```rust
use std::any::Any;
trait MyAny: Any {}
impl dyn MyAny {
    fn downcast_ref<T: 'static>(&self) -> Option<&T> { (self as &dyn Any).downcast_ref() }
}
```

![AFIT 降糖与 Trait 上转的编译期路径分叉](assets/08-generics-monomorphization/fig-08.svg)

Rust 1.86 同步收紧了裸胖指针不变量：因为 `*const dyn Sub -> *const dyn Super` 是安全强转且次超类上转会读 `TraitVPtr`，向安全代码泄漏携带无效虚表指针的裸胖指针将导致未定义行为（Miri 已拦截） [[11]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。

### 4.3 为何 `rustc` 在 2025 年删除 `-Zpolymorphize` 转而深耕 CGU 最小尺寸

实验四年的 `-Zpolymorphize` 曾试图自动合并未使用类型参数的泛型副本，但 2024 年 11 月 `rust-lang/compiler-team#810` 获批彻底删除该实现（Rust 1.91.1 源码树已移除） [[15]](https://github.com/rust-lang/compiler-team/issues/810)：它破坏「后端 MIR 完全单态化且不再二次单态化」不变量，频频阻拦新 MIR 优化且近乎零生产用户。编译器团队转而深耕确定性收益——除标准库显式拆 `RawVecInner` 外，Nicholas Nethercote 的 PR `#112448`（`NON_INCR_MIN_CGU_SIZE = 1800`）使基准峰值内存降 2%–9%（最高 19%）、极端基准二进制缩 48%、常规基准缩最高 8%，后续 PR `#113777` 再按内联重叠度优化合并 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/partitioning.rs)[[26]](https://nnethercote.github.io/2023/08/25/how-to-speed-up-the-rust-compiler-in-august-2023.html)。控制单态化膨胀在可预见的将来仍是显式架构职责。

---

## 第 5 章 · 典型故障与公开事故：从百万行编译雪崩到胖指针布局未定义行为

### 5.1 【公开事故】TiKV 200 万行代码库的单态化编译雪崩与跨 crate 重复实例化（PingCAP，2020）

- **时间与症状**：2020 年 1 月与 9 月，PingCAP 工程师 Brian Anderson 在 TiKV 官方博客连载复盘分布式存储引擎 TiKV（约 200 万行 Rust；同期 `rustc` 超 300 万行、Servo 约 270 万行）的编译危机：全量开发构建达 15 分钟，发布构建高达 30 分钟，拖慢了与 Go 编写的 TiDB 组件协同迭代 [[23]](https://tikv.org/blog/rust-compilation-calamity/)[[24]](https://tikv.org/blog/generics-compile-time-rust/)。
- **根因**：Rust 优先运行时性能，单态化泛型是首要编译放大器。因 Rust 以 crate 为编译单元，泛型在每个调用方 crate 独立出码；多层泛型贯穿兄弟 crate 时，相同具体类型会在各 crate 反复类型替换与 LLVM 出码，发布档关闭 `share_generics` 更令重复工作倍增 [[24]](https://tikv.org/blog/generics-compile-time-rust/)。
- **处置**：团队拆解「开发/发布 × 全量/增量」四象限聚焦发布增量构建，借助 `cargo llvm-lines` 治理高膨胀泛型、收敛大 crate 依赖并引入 LLD（对照 `rust-analyzer` 以 20 万行自有代码 + 100 万行依赖把 GitHub Actions CI 压在 8 分钟 [[8]](https://matklad.github.io/2021/09/04/fast-rust-builds.html)）。
- **遗留与教训**：超 10 万行多 crate 工作区中，非纳秒热循环的跨 crate 公共边界优先用 `dyn Trait` 或具体类型封口。

### 5.2 【公开事故】`pdx.tools`（`nickb.dev`）泛型 `Read` 与 `#[inline(always)]` 致 Wasm 编译 4×、体积 3× 膨胀（2023-12）

- **时间与症状**：2023 年 12 月 22 日，`pdx.tools` 作者 Nick Babcock 公开复盘：为将百 MB 存档反序列化内存压降至少 50%，他引入泛型 `Read` 增量词法器，本地微基准延迟仅增 10%，但集成进 Wasm 应用后编译时间扩至 4 倍（6 分钟）、Wasm 体积扩至 3 倍（12 MB） [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。
- **根因**：`twiggy top` 与 `cargo-show-asm` 查出双重叠加：一是 3 `Read`（字节切片/`deflate`/`zstd`）× 2 编解码（文本/二进制）× 2 调试包装（`serde_path_to_error`）= 理论 12 份实例化（实测 10 份；若叠加 `HighwayHash` 达 24 份），单结构体 `Country::deserialize` 出现 10 次独吞超 1 MB（约占 Wasm 10%）；二是 300 行 `TokenReader<R>::read` 标注 `#[inline(always)]`，把单个 `Country::deserialize` 扩成约 30,000 行汇编、体积 135,861 B（另一份 132,112 B） [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。
- **处置**：测试 `erased-serde` 虽让体积与编译减半却因字段级百万次虚调用令延迟增 35%；改把 `dyn` 放在 32 KiB 缓冲的 `&mut dyn Read` 边界（100 MiB 仅 3,200 次虚调用），编译与体积同样减半且零延迟损失；摘除 `TokenReader::read` 的 `#[inline(always)]` 后，`Country::deserialize` 从 135,861 B 降至 36,886 B（-72.9%，3.7×），全面回基线。
- **遗留与教训**：`dyn` 放在大块缓冲 I/O 边界双赢、放在字段内层受损；CI 需接产物大小回归检查。

### 5.3 【公开事故】`mopa` / `traitobject` 胖指针布局假设漏洞与 Cloudflare Pingora `#509` AFIT 阻断（2020–2025）

- **时间与症状**：`traitobject`（`RUSTSEC-2020-0027` / `CVE-2020-35881`，2020-10，CVSS 9.8）与 `mopa`（`RUSTSEC-2021-0095` / `CVE-2021-45695`，2021-08）因假设胖指针布局均无发布补丁 [[27]](https://rustsec.org/advisories/RUSTSEC-2021-0095.html)[[28]](https://rustsec.org/advisories/RUSTSEC-2020-0027.html)；另一起为 2025 年 1 月 10 日 Cloudflare 代理框架 Pingora 的 `cloudflare/pingora#509`，提议以 Rust 1.75 原生 AFIT 取代 `#[async_trait]` 却因 `dyn` 兼容性搁置 [[29]](https://github.com/cloudflare/pingora/issues/509)。
- **根因**：`mopa` 重定义废弃的 `#[repr(C)] TraitObject { data, vtable }` 并 `transmute` `&dyn Trait`，`traitobject::data` 同样假设首字为数据指针；一旦 `rustc` 调换两字顺序，即泄露 `vtable` 击穿 ASLR 或引发内存破坏 [[27]](https://rustsec.org/advisories/RUSTSEC-2021-0095.html)[[28]](https://rustsec.org/advisories/RUSTSEC-2020-0027.html)。Pingora `#509` 则因运行时需 `Box<dyn HttpModule>` 异构模块容器，而原生 AFIT 降糖为匿名 GAT 不兼容 `dyn` [[29]](https://github.com/cloudflare/pingora/issues/509)。
- **处置**：向下转型自 Rust 1.86 起以 `Any` trait upcasting 零 `unsafe` 彻底取代 `mopa`/`traitobject` [[11]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)；Pingora 维护者明确记录在标准库补齐动态异步特征前继续保留 `async-trait` [[29]](https://github.com/cloudflare/pingora/issues/509)。
- **遗留与教训**：清退所有依赖胖指针排布的旧 crate；迁移原生 AFIT 前先核查是否存在 `dyn` 容器。

### 5.4 【示意】100 类处理器 × 12 组泛型包装与 1 亿次热路径分派选型推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/08.py` 复算得出）。

某网关承载 100 类消息处理器（每类含 1.0 KiB 类型特化解析 + 3.0 KiB 通用限流/鉴权/日志内核 = 4.0 KiB），外层叠加 3 种输入流 × 2 种格式 × 2 种追踪包装（$`M = 12`$）：

1. **全量单态化**：`fn handle<H, R, C, T>(...)` 生成 $`100 \times 12 = 1{,}200`$ 份副本，单模块 `.text` 膨胀至 4,800.0 KiB（4.69 MiB）；12 类高频处理器交替运行即占 48.00 KiB（32 KiB L1i 的 150.0%），持续触发指令缓存驱逐。
2. **字段级多态 `dyn`**：若将最内层 1.0 ns 校验也改多态 `dyn`，1 亿次调用从 100.0 ms 涨至 750.0 ms（+650.0 ms，7.50×）。
3. **分层边界正解**：32 KiB 缓冲输入流与追踪器外层改用 `&mut dyn Read` 与 `&dyn Tracer`（$`M`$ 砍回 1），3.0 KiB 通用管道沉入非泛型内核（留 64 B 薄壳），1.0 ns 紧循环留静态特化。代码体积压回 9.2 KiB（较单倍 400.0 KiB 省 97.7%），12 活跃类型热工作集缩至 3.75 KiB（L1i 的 11.7%），1 µs 边界虚表开销仅 0.20%。

![静态分派与动态分派选型三问决策树](assets/08-generics-monomorphization/fig-09.svg)

---

## 第 6 章 · Runbook：泛型膨胀排障、内联审计与 CI 体积门禁清单

- [ ] **排查前 20 大单态化 LLVM IR 制造者**：编译变慢或新增泛型模块后运行 `cargo llvm-lines`，若单个泛型函数族占总 LLVM IR 行数 > 5.0% 或实例化副本数 > 50，拆出非泛型内核（`RawVecInner` 模式）或在冷边界改用 `&dyn`。命令：`cargo llvm-lines --release | head -n 30`。机制：第 1.3 节 [[6]](https://nnethercote.github.io/perf-book/compile-times.html)[[30]](https://github.com/dtolnay/cargo-llvm-lines)。
- [ ] **定位发布产物与 Wasm 二进制膨胀元凶**：发布二进制或 Wasm 体积环比增长 > 10.0% 时按符号体积排序，若同一泛型函数反复出现 ≥ 4 次或单符号 > 64 KiB，核查外层泛型笛卡尔积与内联展开。命令：`cargo bloat --release -n 30`（Wasm 用 `twiggy top -n 30 pkg/app_bg.wasm`）。事故：`pdx.tools` [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。
- [ ] **审计全仓 `#[inline(always)]` 标注**：评审全部 `#[inline(always)]`，凡函数体超过 30 行、含循环或位于泛型 `impl` 内（非 SIMD `#[target_feature]` 热核），移除 `always` 并复测体积与基准（违规百行函数阈值 = 0）。命令：`rg -n "inline\(always\)" src/` 配合 `cargo asm --release <symbol>`。事故：`pdx.tools` [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。
- [ ] **核查大型工作区跨 crate 泛型穿透与编译关键路径**：全量构建 > 5 min 或增量重建 > 30 s 时生成甘特图，定位串行瓶颈 crate 的高扇出泛型接口，在 crate 边界改 `dyn Trait` 或具体类型。命令：`cargo build --release --timings`。事故：TiKV [[23]](https://tikv.org/blog/rust-compilation-calamity/)[[24]](https://tikv.org/blog/generics-compile-time-rust/)。
- [ ] **拦截胖指针布局假设依赖与 `transmute`**：发版前审计依赖树与源码，检出 `mopa`/`traitobject` 漏洞或 `TraitObject` `transmute`（阈值 = 0），统一改用 Rust 1.86+ `Any` trait upcasting。命令：`cargo audit --deny warnings && rg -n "TraitObject|transmute.*dyn " src/`。事故：`RUSTSEC-2021-0095` [[27]](https://rustsec.org/advisories/RUSTSEC-2021-0095.html)、`RUSTSEC-2020-0027` [[28]](https://rustsec.org/advisories/RUSTSEC-2020-0027.html)。
- [ ] **检查 `&dyn Trait` 指针判等陷阱**：审计胖指针调用 `ptr::eq` 或 `DynMetadata` 判等（阈值 = 0），仅比数据地址统一改 `std::ptr::addr_eq`，避开跨 CGU 虚表副本地址差异。命令：`rg -n "ptr::eq\(" src/`。机制：第 2.1 节 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/ty/vtable.rs)。
- [ ] **观测线上 L1i 缓存未命中与间接分支惩罚**：CPU 偏高且热点分散时采硬件计数，`L1-icache-load-misses` 异常抬升则收缩单态化与强内联；`branch-misses` > 3.0% 且聚于 `dyn` 热循环则改封闭 `enum` 或静态泛型。命令：`perf stat -e instructions,L1-icache-load-misses,branch-instructions,branch-misses -p <PID> -- sleep 15`。机制：第 3.2/3.3 节。
- [ ] **评估公开 trait 的 `async fn` 与 `dyn` 兼容性**：从 `#[async_trait]` 迁原生 AFIT 前先检索全仓是否存在 `dyn <Trait>` 容器；有则保留 `async-trait`，仅静态且需跨线程则接入 `trait-variant` 补 `Send`。命令：`rg -n "dyn\s+\w+" src/` 与 `cargo clippy -- -D async_fn_in_trait`。事故：Pingora `#509` [[29]](https://github.com/cloudflare/pingora/issues/509)。
- [ ] **给冷路径与 panic 辅助函数显式加 `#[inline(never)]`**：热循环中的错误格式化、溢出 panic 标 `#[inline(never)]` 与 `#[cold]`，使其在泛型场景切回 `GloballyShared` 并迁出热指令流。命令：`rg -n "panic!|format!" src/` 配合 `cargo asm --release`。机制：第 3.1 节 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs)[[22]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)。
- [ ] **合理配置发布档 `codegen-units` 与 ThinLTO**：默认 16 CGU 下若跨 crate 小函数未内联拖慢吞吐，优先在 `[profile.release]` 启 `lto = "thin"`（兼顾跨 CGU 去重与编译速度），跑 `cargo bench` 与 `python3 calc/08.py` 对照基线。机制：第 1.2 节 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/partitioning.rs)。
- [ ] **用 Miri 验证所有裸胖指针 `unsafe` 代码**：凡构造 `*const dyn Trait`、`ptr::from_raw_parts` 或涉及 Rust 1.86 上转的底层库，CI 必跑 Miri，非法虚表告警阈值 = 0。命令：`cargo +nightly miri test`。机制：第 4.2 节 [[11]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。
- [ ] **建立 CI 二进制体积与 `llvm-lines` 回归卡点**：PR 流水线记录发布产物体积与 `cargo llvm-lines` 总行数，单 PR 产物增幅 > 5.0% 或 IR 行数增幅 > 10.0% 自动预警并附 `cargo bloat` 差异。命令：`stat -c%s target/release/<bin>` 与 `cargo llvm-lines --release | head -n 5`。事故：`pdx.tools` [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。

---

## 延伸阅读

本书相邻篇目：

- [RS-07｜类型与容器｜trait、coherence 与孤儿规则](./07-trait-coherence-orphan.md)：trait 一致性、孤儿规则与基础类型边界。
- [RS-09｜语言机制｜闭包、迭代器与零开销抽象](./09-closure-iterator-zero-cost.md)：单态化如何将迭代器适配器链与闭包捕获内联折叠。
- [RS-10｜语言机制｜async/await、Future 与 Pin](./10-async-pin-await.md)：`async fn` 状态机体积膨胀与 `Pin<Box<dyn Future>>` 装箱代价。
- [RS-20｜编译器与规格｜MIR、borrow checker 与 Polonius](./20-mir-borrow-checker.md)：MIR 流水线与新 trait 求解器。

兄弟书相关篇目：

- [Go 源码长卷 · GS-07 interface 与 reflect](https://zyaochen.github.io/go-source-scroll/07-interface-reflect/) 与 [GS-04 编译指令与代码生成](https://zyaochen.github.io/go-source-scroll/04-directives-codegen/)：对照 Go 的 `itab` 接口表与 GCShape 字典泛型路线。
- [SRE-Runtime · 18 运行时配置加载与 SDK 膨胀](https://zyaochen.github.io/sre-runtime/18-runtime-config-reload-sdk-bloat/) 与 [23 C++/Rust 原生服务 SRE](https://zyaochen.github.io/sre-runtime/23-cpp-rust-native-service-sre/)：原生二进制体积、LTO 与线上指令缓存调优。
- [SRE-System · 01 CPU 缓存硬件](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/)：L1i/L1d 缓存行几何、分支目标缓冲（BTB）与取指微架构成本。

---

## 参考文献

[1] The Rust Project Developers. The Rust Reference: Trait object types (2025) [https://doc.rust-lang.org/reference/types/trait-object.html](https://doc.rust-lang.org/reference/types/trait-object.html)

[2] sunface. 《Rust 语言圣经》（rust-course）泛型与特征对象 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[3] The Rust Project Developers. Rust Compiler Development Guide: Monomorphization (2025) [https://rustc-dev-guide.rust-lang.org/backend/monomorph.html](https://rustc-dev-guide.rust-lang.org/backend/monomorph.html)

[4] Russ Cox. The Generic Dilemma (2009) [https://research.swtch.com/generic](https://research.swtch.com/generic)

[5] Nicholas Nethercote. The Rust Performance Book: Inlining (2025) [https://nnethercote.github.io/perf-book/inlining.html](https://nnethercote.github.io/perf-book/inlining.html)

[6] Nicholas Nethercote. The Rust Performance Book: Compile Times (2025) [https://nnethercote.github.io/perf-book/compile-times.html](https://nnethercote.github.io/perf-book/compile-times.html)

[7] Alex Kladov (matklad). Inline In Rust (2021) [https://matklad.github.io/2021/07/09/inline-in-rust.html](https://matklad.github.io/2021/07/09/inline-in-rust.html)

[8] Alex Kladov (matklad). Fast Rust Builds (2021) [https://matklad.github.io/2021/09/04/fast-rust-builds.html](https://matklad.github.io/2021/09/04/fast-rust-builds.html)

[9] The Rust Release Team. Announcing Rust 1.51.0: Const Generics MVP (2021) [https://blog.rust-lang.org/2021/03/25/Rust-1.51.0/](https://blog.rust-lang.org/2021/03/25/Rust-1.51.0/)

[10] Tyler Mandry (Rust Async Working Group). Announcing `async fn` and return-position `impl Trait` in traits (2023) [https://blog.rust-lang.org/2023/12/21/async-fn-rpit-in-traits/](https://blog.rust-lang.org/2023/12/21/async-fn-rpit-in-traits/)

[11] The Rust Release Team. Announcing Rust 1.86.0: Trait upcasting (2025) [https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)

[12] Niko Matsakis and Tyler Mandry. Rust RFC 3185: Static async fn in traits (2021) [https://rust-lang.github.io/rfcs/3185-static-async-fn-in-trait.html](https://rust-lang.github.io/rfcs/3185-static-async-fn-in-trait.html)

[13] Tyler Mandry and Eric Holk. Rust RFC 3425: Return position impl Trait in traits (2023) [https://rust-lang.github.io/rfcs/3425-return-position-impl-trait-in-traits.html](https://rust-lang.github.io/rfcs/3425-return-position-impl-trait-in-traits.html)

[14] rust-lang/lang-team. Issue #286: Meeting proposal: rename "object safety" to "dyn compatibility" (2024) [https://github.com/rust-lang/lang-team/issues/286](https://github.com/rust-lang/lang-team/issues/286)

[15] rust-lang/compiler-team. Issue #810: Delete current polymorphization implementation (2024) [https://github.com/rust-lang/compiler-team/issues/810](https://github.com/rust-lang/compiler-team/issues/810)

[16] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_monomorphize/src/collector.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/collector.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/collector.rs)

[17] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_monomorphize/src/partitioning.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/partitioning.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/partitioning.rs)

[18] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_middle/src/ty/vtable.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/ty/vtable.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/ty/vtable.rs)

[19] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_trait_selection/src/traits/vtable.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/vtable.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/vtable.rs)

[20] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_middle/src/mir/mono.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs)

[21] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_mir_transform/src/inline.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/inline.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/inline.rs)

[22] The Rust Project Developers. Rust 1.91.1 Source: library/alloc/src/raw_vec/mod.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)

[23] Brian Anderson (PingCAP / TiKV). The Rust Compilation Calamity: Rust Compile-time Adventures with TiKV Episode 1 (2020) [https://tikv.org/blog/rust-compilation-calamity/](https://tikv.org/blog/rust-compilation-calamity/)

[24] Brian Anderson (PingCAP / TiKV). Generics and Compile-Time in Rust: Rust Compile-time Adventures with TiKV Episode 2 (2020) [https://tikv.org/blog/generics-compile-time-rust/](https://tikv.org/blog/generics-compile-time-rust/)

[25] Nick Babcock (nickb.dev). The dark side of inlining and monomorphization (2023) [https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)

[26] Nicholas Nethercote. How to speed up the Rust compiler in August 2023 (2023) [https://nnethercote.github.io/2023/08/25/how-to-speed-up-the-rust-compiler-in-august-2023.html](https://nnethercote.github.io/2023/08/25/how-to-speed-up-the-rust-compiler-in-august-2023.html)

[27] RustSec Advisory Database. RUSTSEC-2021-0095: mopa is technically unsound (CVE-2021-45695) (2021) [https://rustsec.org/advisories/RUSTSEC-2021-0095.html](https://rustsec.org/advisories/RUSTSEC-2021-0095.html)

[28] RustSec Advisory Database. RUSTSEC-2020-0027: traitobject assumes the layout of fat pointers (CVE-2020-35881) (2020) [https://rustsec.org/advisories/RUSTSEC-2020-0027.html](https://rustsec.org/advisories/RUSTSEC-2020-0027.html)

[29] cloudflare/pingora. Issue #509: Performance: remove async-trait (2025) [https://github.com/cloudflare/pingora/issues/509](https://github.com/cloudflare/pingora/issues/509)

[30] David Tolnay. cargo-llvm-lines: Count lines of LLVM IR per generic function (2024) [https://github.com/dtolnay/cargo-llvm-lines](https://github.com/dtolnay/cargo-llvm-lines)

---

上一篇：[RS-07｜类型与容器｜trait、coherence 与孤儿规则](./07-trait-coherence-orphan.md) · [目录](./README.md) · 下一篇：[RS-09｜语言机制｜闭包、迭代器与零开销抽象](./09-closure-iterator-zero-cost.md)
