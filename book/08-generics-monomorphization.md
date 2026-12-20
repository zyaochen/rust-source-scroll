# RS-08｜类型与容器｜泛型、单态化与动态分派的代价

> **一句话**：Rust 将泛型多态拆成编译期单态化（monomorphization）与运行期虚表（vtable）两条轨道——单态化在 `rustc_monomorphize` 按具体类型展开并经 `LocalCopy` 复制进最多 16 个发布代码生成单元以换取零虚表跳和内联，而 `dyn Trait` 用 16 B 胖指针与固定三字头虚表斩断笛卡尔组合爆炸，并在 Rust 1.75 至 1.86 间补齐了静态异步特征与首超类零开销上转。
>
> 🎯 **这篇文档解决什么问题**：
> - 仅给反序列化器加了一个泛型 `Read` 参数与 `#[inline(always)]`，本地微基准延迟仅增 10%，集成后 Wasm 编译耗时却扩大到 4 倍、产物体积扩大到 3 倍；
> - 给泛型函数随手加 `#[inline]` 试图跨 crate 提速，运行时吞吐未涨反降，200 万行代码库的发布全量构建却拖到 30 分钟；
> - 把 Rust 1.75 稳定的原生 `async fn` 写进核心网关 trait 后，`Box<dyn HttpModule>` 立刻触发 `E0038` 编译报错，团队被迫退回 `#[async_trait]`；
> - 用 `transmute` 或 `ptr::eq` 拆解 `&dyn Trait` 胖指针做向下转型或类型判等，换个编译器版本或跨代码生成单元即出现未定义行为或误判。
>
> 使用方式：第 1 章拆解 `rustc_monomorphize` 的收集、分区与非泛型内核瘦身；第 2 章解剖 16 B 胖指针、vtable 内存几何与 `dyn` 兼容性规则；第 3 章对照四档 `#[inline]` 标注、1 亿次分派延迟模型与 32 KiB L1i 缓存临界线；第 4 章串起 Rust 1.51 至 1.91.1 的常量泛型、AFIT/RPITIT、Trait 上转与 `polymorphize` 退场史；第 5 章复盘 TiKV、`pdx.tools`（`nickb.dev`）、`mopa`/`traitobject` 与 Pingora `#509` 公开案例及 100 类处理器推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **单态化用编译耗时与指令体积换取运行时零虚表开销，且会在优化构建中跨 CGU 与跨 crate 重复放大**：`rustc_monomorphize` 按「HIR 根收集 → MIR 图遍历 → CGU 分区合并」展开全部可达具体类型 [[3]](https://rustc-dev-guide.rust-lang.org/backend/monomorph.html)[[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/collector.rs)。Rust 1.91.1 在 `-O2`/`-O3` 发布模式下默认关闭 `share_generics` 并启用 16 个 CGU（增量默认 256 个），泛型与 `#[inline]` 走 `InstantiationMode::LocalCopy`，同一 1,200 行 LLVM IR 在 8 个兄弟 crate 间最多可放大 128 倍至 153,600 行 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs)[[24]](https://tikv.org/blog/generics-compile-time-rust/)。
- **泛型组合爆炸可用「薄泛型壳 + 非泛型内核」或边界 `&mut dyn` 压缩超过 97% 体积**：100 类处理器各占 4.0 KiB 代码体在 12 组外层泛型包装下全量单态化达 4,800.0 KiB（4.69 MiB），而拆出 64 B 薄壳 + 3.0 KiB 非泛型内核（标准库 `RawVec<T, A>` 委托 `RawVecInner<A>` 的同源范式）在单包装下从 400.0 KiB 压至 9.2 KiB（-97.7%），在 32 KiB L1i 缓存内也从 150.0% 溢出压回 11.7% [[22]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)[[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。
- **`dyn Trait` 胖指针在 64 位平台占 16 B，Rust 1.86 稳定首超类零开销上转**：`compiler/rustc_middle/src/ty/vtable.rs`（Rust 1.91.1）规定虚表前 3 字（24 B）固定存放 `drop_in_place`（类型无需析构时填 `null`）、`size` 与 `align` [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/ty/vtable.rs)。单继承链 `D -> C -> B -> A` 把首直接超类虚表整段嵌入前缀，上转零指令开销；菱形继承 `D -> (B, C) -> A` 为次超类额外嵌入 8 B `TraitVPtr`，上转仅需 1 次指针加载 [[19]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/vtable.rs)[[11]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。
- **动态分派的单次成本约为 2.0–6.5 ns，在微秒级 I/O 边界被稀释至不足 0.7%**：1 亿次 1.0 ns 极小函数体调用下，内联泛型耗时 50.0–100.0 ms，`dyn` 单态热命中 300.0 ms、多态分支目标误预测达 750.0 ms（7.50×）；但当单次调用体耗时升至 1,000 ns（1 µs）或包在 32 KiB 缓冲 `Read` 边界时，虚表间接跳占比降至 0.20%–0.65% [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。
- **`#[inline(always)]` 在百行函数上是编译与体积灾难，AFIT 仍不满足 `dyn` 兼容**：Rust 1.91.1 的 MIR 内联器对 `#[inline(always)]` 仍守阈值，但 `mono.rs` 会连 `-O0` 都强制走 `LocalCopy` 且 LLVM 侧强行展开，`pdx.tools` 给 300 行词法器加该标注曾把单个反序列化函数扩至 135,861 B（3.7×） [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs)[[21]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/inline.rs)[[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)；Rust 1.75 稳定的 AFIT/RPITIT 走匿名 GAT 静态降糖，不兼容 `dyn`，Cloudflare Pingora `#509` 因此暂无法移除 `async-trait` [[10]](https://blog.rust-lang.org/2023/12/21/async-fn-rpit-in-traits/)[[29]](https://github.com/cloudflare/pingora/issues/509)。

沿着「结构、时序、成本、演进」四维，本篇落在类型与容器层：剖析 `rustc_monomorphize`、`VtblEntry`、`dyn_compatibility` 与 MIR 内联器的结构与编译时序，以 `calc/08.py` 复算 100 类处理器代码体积、1 亿次调用延迟、64 位虚表几何与 32 KiB L1i 缓存占比，并串联 Rust 1.0 至 1.91.1 泛型与分派演进（阅读地图对照《Rust 语言圣经》[[2]](https://github.com/sunface/rust-course) 与 Rust Reference [[1]](https://doc.rust-lang.org/reference/types/trait-object.html)，机制细节全部以 Rust 1.91.1 一手源码与官方 RFC 核实）。边界：trait 一致性与孤儿规则归 [RS-07](./07-trait-coherence-orphan.md)，闭包捕获与迭代器零开销归 [RS-09](./09-closure-iterator-zero-cost.md)，`async` 状态机与 `Pin` 归 [RS-10](./10-async-pin-await.md) 与 [RS-12](./12-pin-project-self-referential.md)，MIR 与新 trait 求解器归 [RS-20](./20-mir-borrow-checker.md)，Go 接口与字典单态化对照见 [GS-07](https://zyaochen.github.io/go-source-scroll/07-interface-reflect/)。

![Rust 泛型与分派十年演进：从单态化到上转](assets/08-generics-monomorphization/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何泛型会拖慢编译、胀大产物，`RawVecInner` 怎么瘦身 | `collector.rs` 图遍历、`partitioning.rs` CGU 分区、`LocalCopy`、非泛型内核 | `cargo llvm-lines`、`twiggy` |
| 第 2 章 | `dyn Trait` 占多大、为何 `E0038` 拦住泛型方法、为何禁比虚表指针 | 16 B 胖指针、DSA 24 B 虚表头、`TraitVPtr`、`dyn_compatibility.rs` | `rustc --explain E0038`、`miri` |
| 第 3 章 | `#[inline]` 四档到底差在哪，何时静态泛型反不如 `dyn` | MIR 阈值 50/100/30、1 亿次调用模型、32 KiB L1i 缓存工作集 | `cargo-show-asm`、`perf stat` |
| 第 4 章 | 常量泛型、AFIT/RPITIT、Trait 上转与 `polymorphize` 演进到了哪 | RFC 3185/3425、Rust 1.84 正名、Rust 1.86 首超类零跳上转、PR `#112448` | `cargo build --timings` |
| 第 5 章 | 生产与开源项目踩过哪些单态化、内联与胖指针坑 | TiKV 30 min 构建、`pdx.tools` 4×/3×、`mopa`/`traitobject` CVE、Pingora `#509` | `cargo bloat`、`cargo audit` |
| 第 6 章 | 值班或发版遇到编译变慢、二进制超限或内联退化怎么查 | 12 项量化核查、静态门禁与 CI 体积基线 | `cargo llvm-lines`、`twiggy`、`perf` |

---

## 第 1 章 · 单态化实现与代码膨胀机制：从 `collector.rs` 到 `RawVecInner`

汇编指令集不认识类型参数 `T`：同一句 `x + y` 对 `u64` 是 `add rax, rbx`，对 `f64` 是 `addsd xmm0, xmm1`，对自定义结构体则是完整函数调用 [[3]](https://rustc-dev-guide.rust-lang.org/backend/monomorph.html)。编译器在把泛型降为机器码时，绕不开 Russ Cox 在 2009 年提出的「泛型三难抉择」（The Generic Dilemma）：舍弃泛型让程序员慢（早期 C/Go），编译期特化展开让编译器慢且二进制膨胀（C++ 模板、Rust 单态化），或运行期隐式装箱擦除类型让执行变慢（Java、动态接口） [[4]](https://research.swtch.com/generic)。Rust 默认押注第二条路径，并把第三条留作显式可选的 `dyn Trait`。

### 1.1 两阶段单态化收集：从 HIR 根发现到 MIR 可达图

单态化（monomorphization，编译期为每组具体类型实参生成独立机器码副本的过程）是 `rustc` 后端的第一道关卡，源码位于 `compiler/rustc_monomorphize/src/collector.rs`（Rust 1.91.1） [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/collector.rs)。在 MIR 借用检查与优化完成之后，后端还不能直接把函数交给 LLVM，因为泛型函数里的参数、局部变量与内部调用都仍带着未替换的类型变量 `T`。收集器的任务是构建一张有向「单态项图」（mono item graph）：节点是 `MonoItem`（具体化后的函数、方法、闭包、静态量或析构粘合代码 `DropGlue`），有向边表示「A 生成的 LLVM 制品引用了 B 的 LLVM 制品」。

```rust
// compiler/rustc_monomorphize/src/collector.rs (Rust 1.91.1 精简)
pub(crate) fn collect_crate_mono_items<'tcx>(
    tcx: TyCtxt<'tcx>,
    strategy: MonoItemCollectionStrategy,
) -> (Vec<MonoItem<'tcx>>, UsageMap<'tcx>) {
    let roots = collect_roots(tcx, strategy); // 阶段 1：遍历 HIR 找公开非泛型根
    let state = SharedState {
        visited: MTLock::new(UnordSet::default()),
        mentioned: MTLock::new(UnordSet::default()),
        usage_map: MTLock::new(UsageMap::new()),
    };
    let recursion_limit = tcx.recursion_limit();
    par_for_each_in(roots, |root| {
        collect_items_root(tcx, dummy_spanned(*root), &state, recursion_limit);
    }); // 阶段 2：并行遍历 MIR，顺着具体化后的调用与引用边递归收集
    let mono_items = tcx.with_stable_hashing_context(|ref hcx| {
        state.visited.into_inner().into_sorted(hcx, true)
    }); // 排序消除并行遍历的非确定性
    (mono_items, state.usage_map.into_inner())
}
```

阅读 `collector.rs` 的实现与头部注释，可以提炼出四个在日常排障中极易被忽略的底层机制：

1. **四类引用边都会触发实例化**：最显眼的是 MIR `CALL` 终结符，但以下三类隐蔽路径同样会把泛型拖进出码清单：其一是「取函数或方法引用」（只要 `print_val::<i32>` 出现在操作数位置，即便它被当作函数指针传给未执行的分支，也生成完整实例）；其二是 `DropGlue`（MIR 的 `Drop` 语句按字段递归展开嵌套类型的析构粘合代码）；其三是向 trait object 的 `Unsizing` 强转（例如 `&val as &dyn Trait`）。`Unsizing` 强转最容易引发意外膨胀——为了填满虚表里的所有方法槽，收集器会为该具体类型实例化 trait 下的全部 `dyn` 兼容方法，哪怕程序从头到尾从未调用过其中大多数方法 [[16]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/collector.rs)。
2. **惰性（Lazy）与急切（Eager）双策略**：非增量发布构建默认走 Lazy 策略，仅从公开非泛型根（以及 `#[no_mangle]` 和被可内联函数调用的项）出发按可达性收集，力求生成最小机器码；开启增量编译或 `-Clink-dead-code` 时切换为 Eager 策略，把 crate 内全部非泛型函数、全部可析构类型的 `DropGlue` 以及默认 trait 方法一次性纳入根集合，换取微小源码改动下集合边界的稳定。
3. **「提及项」（Mentioned Items）保障常量求值一致性**：收集器同时承担「求值所有可达常量」的职责。如果一段死代码包含编译期失败的常量表达式，开启优化把死代码裁掉后编译通过、关闭优化反而失败会破坏语言语义一致性。因此 Rust 1.91.1 在优化前先于 `rustc_mir_transform::mentioned_items` 收集语法上出现过的全部项；收集器在 `CollectionMode` 中区分 `Used` 与 `Mentioned`，对被优化删除的提及项照样走常量求值检查，但不为其生成 LLVM IR。
4. **单态化按调用方 crate 落地**：泛型函数定义在库 crate X 时，只要 X 自身没有调用它，X 的 `.rlib` 里只存它的 MIR 元数据而不含任何机器码；下游 crate Y 调用 `foo::<MyType>()` 时，才由 Y 的 `collector.rs` 检查外部 `DefId` 的 MIR 是否可读并在 Y 的编译过程中本地出码 [[3]](https://rustc-dev-guide.rust-lang.org/backend/monomorph.html)[[8]](https://matklad.github.io/2021/09/04/fast-rust-builds.html)。同一工作区里若兄弟 crate Y 和 Z 都调用了 `foo::<String>()`，两者在无上游共享副本时会各自独立完成一遍 MIR 替换与 LLVM 优化。

此外，`collector.rs` 注释坦承了一个尚未根治的遗留问题：`const fn` 理想情况下在全部调用点均已在编译期求值完毕时无需出码，但当前实现只要被收集到仍会生成一个单态项。

### 1.2 代码生成单元（CGU）分区、`LocalCopy` 复制与 `share_generics` 开关

收集器把整张单态项图交到 `compiler/rustc_monomorphize/src/partitioning.rs` 手中。分区器的职责是把成千上万个 `MonoItem` 切分进若干代码生成单元（Codegen Unit，简称 CGU），每个 CGU 最终翻译为一个独立的 LLVM Module 并交由线程池并行优化与出码 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/partitioning.rs)。由于 LLVM 的过程间优化（跨函数内联、死参数消除、常量传播）默认无法跨越 Module 边界，CGU 的粒度直接决定了「编译并行度/增量复用率」与「运行性能/产物大小」之间的张力。

在 Rust 1.91.1 中，分区与合并按三步推进：

1. **双 CGU 起步**：`place_mono_items` 最初为每个源码模块建立两个 CGU——稳定的非泛型项与易变的单态化泛型项（`is_volatile = is_incremental_build && mono_item.is_generic_fn()`）。这样当别处新增一条泛型调用时，仅令易变 CGU 失效，而不波及同模块里未改动的非泛型代码 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/partitioning.rs)。
2. **按内联重叠度与最小尺寸合并**：随后 `merge_codegen_units` 将 CGU 数量压低至目标上限以下。据 `compiler/rustc_session/src/session.rs` 第 787–800 行，增量构建默认上限为 256 个 CGU，非增量构建（含默认 `cargo build --release`）默认上限为 16 个 CGU。每次合并时，算法把最大的 `N` 个 CGU 排在前面，专门从剩余小 CGU 里挑选与第 `N` 个 CGU「内联项重叠度最高」（`compute_inlined_overlap`）的那个并入，以压低重复内联副本。合并到上限后，非增量且未手动指定 `-C codegen-units` 的构建还会执行第二轮下限合并：`partitioning.rs` 第 387 行定义 `const NON_INCR_MIN_CGU_SIZE: usize = 1800`，凡估算体量低于 1,800 的零碎 CGU 会两两继续合并，消除小 CGU 带来的线程与副本浪费 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/partitioning.rs)[[26]](https://nnethercote.github.io/2023/08/25/how-to-speed-up-the-rust-compiler-in-august-2023.html)。
3. **符号内部化（Internalize）**：合并完毕后，凡只在本 CGU 内被引用且无需导出的项被标为 `Linkage::Internal`，让 LLVM 放手内联并在全部调用点展开完毕后直接删除原函数体。

决定代码膨胀倍数的核心开关藏在 `compiler/rustc_middle/src/mir/mono.rs` 的 `InstantiationMode` 枚举与 `compiler/rustc_session/src/config.rs` 的 `share_generics()` 函数里 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs)：

```rust
// compiler/rustc_middle/src/mir/mono.rs & rustc_session/src/config.rs (Rust 1.91.1 节选)
pub enum InstantiationMode {
    GloballyShared { may_conflict: bool }, // 全 crate 仅生成 1 份，外部链接共享
    LocalCopy,                             // 每个引用该项的 CGU 各持 1 份 Internal 私有副本
}

pub fn share_generics(&self) -> bool {
    match self.unstable_opts.share_generics {
        Some(setting) => setting,
        None => match self.optimize {
            OptLevel::No | OptLevel::Less | OptLevel::Size | OptLevel::SizeMin => true,
            OptLevel::More | OptLevel::Aggressive => false, // -O2 / -O3 默认关闭跨 crate 共享
        },
    }
}
```

这两段不足二十行的代码解释了 Rust 发布构建中最反直觉的编译放大现象：在 `cargo build`（`-O0`）时，`share_generics()` 为 `true` 且泛型默认走 `GloballyShared`，上游 crate 已经编译过的 `Vec<String>::push` 可以被下游直接链接复用；可一旦切到 `cargo build --release`（`-O3`，即 `OptLevel::Aggressive`），`share_generics()` 自动变为 `false`，同时 `mono.rs` 第 228 行把所有跨 crate 可内联项与泛型全数切为 `LocalCopy`。

![单态化流水线：收集、分区与跨 CGU 复制](assets/08-generics-monomorphization/fig-02.svg)

按 `calc/08.py` 量化这一叠加效应：假设某泛型函数生成 1,200 行 LLVM IR，走 `GloballyShared` 时 LLVM 仅优化 1,200 行；在发布构建的单 crate 内若被全部 16 个 CGU 引用，通过 `LocalCopy` 复制后 LLVM 需处理 19,200 行 IR（16×）；若大型工作区有 8 个兄弟 crate 各自实例化并触及全部 16 个 CGU，因为 `-O3` 关闭了 `share_generics`，链接器去重前整个工作区送进 LLVM 的 IR 总量上限会放大至 153,600 行（128×）。开启 ThinLTO（`lto = "thin"`）虽能在链接阶段做跨 CGU 与跨 crate 内联并合并重复函数，却无法省去前期每个 crate 各自生成单态 MIR 与前置 IR 的开销。

### 1.3 笛卡尔组合爆炸算术与非泛型内核瘦身（`RawVecInner` 范式）

单个泛型参数引起的线性膨胀在小型项目里常被掩盖，真正把编译时间和产物体积推向悬崖的是多层泛型嵌套形成的笛卡尔积：若外层存在 $`R`$ 种数据源（字节切片、`deflate`、`zstd`）、中层存在 $`D`$ 种解析格式（文本、二进制）、再叠一层 $`E`$ 种调试或校验包装，内层每一种业务模型 `T` 的代码体都会被展开 $`R \times D \times E`$ 份。

标准库本身长期面对最严酷的单态化压力——几乎每个 Rust 程序都会实例化几十上百种 `Vec<T>`。打开 Rust 1.91.1 的 `library/alloc/src/raw_vec/mod.rs` 第 22–95 行，能看到标准库采用的解法：把类型无关的内存管理从 `RawVec<T, A>` 中剥离，下沉到只对分配器 `A` 泛型、不再对元素类型 `T` 泛型的 `RawVecInner<A>` [[22]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)：

```rust
// library/alloc/src/raw_vec/mod.rs (Rust 1.91.1 节选)
#[cfg(not(no_global_oom_handling))]
#[cfg_attr(not(feature = "panic_immediate_abort"), inline(never))]
#[track_caller]
fn capacity_overflow() -> ! {
    panic!("capacity overflow");
}

pub(crate) struct RawVec<T, A: Allocator = Global> {
    inner: RawVecInner<A>,
    _marker: PhantomData<T>,
}

/// Like a `RawVec`, but only generic over the allocator, not the type.
/// Having this separation reduces the amount of code we need to monomorphize,
/// as most operations don't need the actual type, just its layout.
struct RawVecInner<A: Allocator = Global> {
    ptr: Unique<u8>,
    cap: Cap,
    alloc: A,
}
```

这套拆分精妙在三处：其一，`RawVec<T, A>` 仅在薄泛型壳里把 `T::LAYOUT`（元素尺寸与对齐，编译期已知常量）作为普通整数传给 `RawVecInner<A>::grow_one(elem_layout)`，于是无论程序里实例化了 50 种还是 500 种 `Vec<T>`，复杂的容量倍增、溢出检测、重分配与错误构造逻辑全程序只编译 1 份；其二，`capacity_overflow()` 显式标上 `#[inline(never)]`，避免每份扩容副本都内联一套格式化与 panic 展开表；其三，对调用者完全零破坏性，`Vec<T>` 的公开 API 丝毫未变。早在 2020 年，Nicholas Nethercote 借助 `cargo-llvm-lines` 发现 `RawVec::grow` 是编译器 LLVM IR 榜首，在 PR `#72013` 中将非泛型主体抽离后，直接带来最高 5% 的 `rustc` 基准编译提速 [[6]](https://nnethercote.github.io/perf-book/compile-times.html)[[30]](https://github.com/dtolnay/cargo-llvm-lines)。

在业务工程里，同样可将这套「外层薄泛型壳 + 唯一非泛型内核」手法（社区常用 `momo` 宏或手写私有 `_inner` 函数实现）应用到所有带 `AsRef`、`Into`、`Borrow` 或大型管道的公开接口上：

```rust
// 薄泛型壳（约 64 B，调用点直接内联折叠）：仅完成引用转换
pub fn load_config<P: AsRef<Path>>(path: P) -> io::Result<Config> {
    load_config_inner(path.as_ref())
}

// 非泛型内核（如 3.0 KiB）：全程序只单态化与优化 1 份
fn load_config_inner(path: &Path) -> io::Result<Config> {
    /* 路径校验、文件打开、解析与错误映射 */
}
```

借助 `calc/08.py` 对齐一个 100 类处理器的典型模型（每类完整管道体占 4.0 KiB，其中 1.0 KiB 依赖具体类型，3.0 KiB 为通用逻辑；外层组合倍率 $`M \in \{1, 4, 12\}`$，对应 `dyn` 基线为 1 份 4.0 KiB 共享体加 100 张 32 B 虚表，薄壳按 64 B 计）：

| 组合倍率 $`M`$ | 单态实例数 | 全量单态化体积 | `dyn`（1 体 + 100 虚表） | 全量 / `dyn` 倍率 | 薄壳 64 B + 3.0 KiB 内核 | 较全量节省 |
|---:|---:|---:|---:|---:|---:|---:|
| $`M = 1`$ | 100 | 400.0 KiB（0.39 MiB） | 7.1 KiB | 56.1× | 9.2 KiB | -97.7% |
| $`M = 4`$ | 400 | 1,600.0 KiB（1.56 MiB） | 7.1 KiB | 224.6× | 28.0 KiB | -98.2% |
| $`M = 12`$ | 1,200 | 4,800.0 KiB（4.69 MiB） | 7.1 KiB | 673.7× | 78.0 KiB | -98.4% |

![泛型组合爆炸与非泛型内核瘦身剖面](assets/08-generics-monomorphization/fig-03.svg)

表格揭示了极具实操价值的阶梯：即使暂时不想改成 `dyn`，仅把 75% 的类型无关逻辑沉入非泛型内核，代码体积就能下降 97.7%–98.4%；而若把外层 $`M = 12`$ 的数据源和装饰器改为 `&mut dyn`，更能把 1,200 个实例直接砍回 100 个甚至 1 个。

---

## 第 2 章 · `dyn Trait` 底层解剖：胖指针、vtable 布局与 `dyn` 兼容性

当容器需要同时存放多种不同具体类型（如 `Vec<Box<dyn HttpModule>>`），或需要为下游插件预留开放扩展点，又或者想一刀斩断多层泛型的组合爆炸时，Rust 提供 `dyn Trait`（trait object，特征对象）承担运行期动态分派 [[1]](https://doc.rust-lang.org/reference/types/trait-object.html)。与 C++ 在每个对象实例内存头部嵌入 `vptr` 的设计截然不同，Rust 选择「外置胖指针」：具体类型 `T` 自身的内存布局零额外字节，只有在把 `&T`、`Box<T>`、`Arc<T>` 强转为特征对象时，才把虚表地址附加在指针一侧。这样同一个 `struct Foo` 既可以零开销放进 `Vec<Foo>`，也可以按需借出 `&dyn Display` 或 `&dyn Debug` 而无需为每个 trait 提前多存一份表指针。

### 2.1 16 B 胖指针、三字 DSA 虚表头与 `DynMetadata` 比较陷阱

在 64 位平台上，普通窄指针（`&T`、`Box<T>`、`*const T`）占 8 B，而 `&dyn Trait`、`&mut dyn Trait`、`Box<dyn Trait>` 与 `*const dyn Trait` 均是 16 B 胖指针（wide pointer），由指向具体数据的 `data_ptr`（8 B）与指向只读静态区虚表的 `vtable_ptr`（8 B）组成。有一条安全红线常被误踩：Rust 语言规格刻意不承诺 `data_ptr` 与 `vtable_ptr` 在 16 B 中的排列先后顺序，也不把虚表二进制格式定为稳定 ABI。凡通过手写 `#[repr(C)] struct TraitObject { data: *mut (), vtable: *mut () }` 并 `transmute` 胖指针来取数据地址的库，都把安全性建立在未承诺的编译器实现细节上（第 5.3 节 `mopa` 与 `traitobject` 两则 RustSec 安全漏洞）。

查看 Rust 1.91.1 的 `compiler/rustc_middle/src/ty/vtable.rs` 第 12–155 行，能够看到编译器内部构建虚表的完整结构 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/ty/vtable.rs)：

```rust
// compiler/rustc_middle/src/ty/vtable.rs (Rust 1.91.1 节选)
pub enum VtblEntry<'tcx> {
    MetadataDropInPlace,       // 槽 0 (+0 B)：drop_in_place::<T>；若 !ty.needs_drop() 则写 null
    MetadataSize,              // 槽 1 (+8 B)：layout.size.bytes()
    MetadataAlign,             // 槽 2 (+16 B)：layout.align.abi.bytes()
    Vacant,                    // 非可分派槽占位（跳过写入）
    Method(Instance<'tcx>),    // 可分派 trait 方法函数指针
    TraitVPtr(TraitRef<'tcx>), // 指向独立超类虚表的指针（供 Trait 上转强转读取）
}

pub const COMMON_VTABLE_ENTRIES: &'tcx [VtblEntry<'tcx>] =
    &[VtblEntry::MetadataDropInPlace, VtblEntry::MetadataSize, VtblEntry::MetadataAlign];
```

`vtable_allocation_provider` 为每个 `(具体类型 Ty, 存在特征 ExistentialTraitRef)` 对算出完整条目切片，按 `vtable_size = ptr_size * vtable_entries.len()` 在只读常量内存区生成不可变 `Allocation`：

1. **三字公共头（DSA）占固定 24 B**：无论 trait 有没有方法，虚表最前面永远是 `DropInPlace`、`Size`、`Align` 三个机器字（在 64 位下共 24 B）。这使得 `Box<dyn Trait>` 在析构时能通过槽 0 调起正确的 `drop_in_place::<T>`，并通过槽 1 和槽 2 拿到释放堆内存所需的精确 `Layout`（`size` 与 `align`），连 `std::mem::size_of_val` 与 `align_of_val` 也是直接借编译器内建函数 `vtable_size`/`vtable_align` 读取这两个槽位。
2. **无需析构类型的槽 0 直接为 `null`**：当 `ty.needs_drop(tcx, fully_monomorphized)` 为 `false`（例如 `u64`、`&'static str` 或纯 `Copy` 结构体）时，`vtable.rs` 第 129 行直接往槽 0 填入 `Pointer::null()`，避免为根本无需析构的类型多造一个空 `drop_in_place` 函数符号 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/ty/vtable.rs)。
3. **胖指针与 `DynMetadata` 比较的跨 CGU 陷阱**：翻开 `library/core/src/ptr/metadata.rs` 第 153–156 行，`DynMetadata<Dyn>`（`&dyn Trait` 的元数据指针包装）顶部写着一段发人深省的警示——虽然 `DynMetadata` 实现了 `PartialEq`，但比较虚表指针在跨 CGU 场景下不可靠。一方面，虚表不是由 `collector.rs` 全局唯一收集，而是按需在各 CGU 本地生成，同一类型、同一 trait 在不同 CGU 中可能拥有两份地址不同的虚表，导致对同一对象转换出的两个 `&dyn Trait` 调用 `std::ptr::eq(a, b)` 返回 `false`；另一方面，同一 CGU 内或启用链接器 ICF 时，两个不同类型/trait 若虚表内容恰好完全相同，其虚表指针又可能被去重合并成同一地址返回 `true`。若业务代码仅想判断两个特征对象引用是否指向同一块内存，改用只比数据地址的 `std::ptr::addr_eq(a, b)` 才能彻底避坑。

### 2.2 多继承与菱形继承的 `prepare_vtable_segments` 布局算术

Rust 1.86 之前，子特征对象 `&dyn Sub` 即使声明了 `trait Sub: Super`，也无法直接强转为 `&dyn Super`，因为如果虚表布局不协调，拿到 `&dyn Super` 的调用方按 `Super` 的槽位下标去读 `Sub` 的虚表就会跳错函数。为使任意超类上转既安全又紧凑，Rust 1.91.1 的 `compiler/rustc_trait_selection/src/traits/vtable.rs` 在 `prepare_vtable_segments_inner` 中采用了一套分段前缀嵌入算法 [[19]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/vtable.rs)：

1. **首直接超类前缀共享（零成本上转）**：遍历超类有向图时，每个 trait 把它声明的第一个直接超类的完整虚表直接作为自己虚表的前缀（若无超类，前缀就是 24 B DSA 头）。对于单继承链 `D -> C -> B -> A`，生成的虚表段顺次为 `[DSA, A, B, C, D]`。此时指向 `VTable<T, D>` 的 `vtable_ptr` 前半截与 `VTable<T, C>`、`VTable<T, B>`、`VTable<T, A>` 逐字节对齐——把 `&dyn D` 上转为 `&dyn A` 不需要改动 `vtable_ptr`，编译成 0 条额外指令。
2. **次超类嵌入 `TraitVPtr`（一跳加载上转）**：当出现多继承（如 `D -> C -> A` 同时 `C -> B`）或菱形继承（`D -> B -> A` 且 `D -> C -> A`）时，排在第二位及之后的超类无法再和首超类同时占据前缀。算法按后序深度优先将图切成互不重叠的段，对于菱形继承产出 `[DSA, A, B, C, C-vptr, D]`：其中 `C-vptr` 是一个 8 B 的 `VtblEntry::TraitVPtr`，指向为 `(T, C)` 单独生成的完整 `VTable<T, C>`。把 `&dyn D` 上转为 `&dyn B` 或 `&dyn A` 仍是 0 指令；上转为 `&dyn C` 时，编译器只需按固定偏移读出 `C-vptr` 替换胖指针里的 `vtable_ptr`（1 条内存加载指令）。对于没有任何可分派方法的空超类（如标记特征），算法用 `has_entries` 检查跳过 `TraitVPtr` 写入，零额外空间浪费 [[19]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_trait_selection/src/traits/vtable.rs)。

由 `calc/08.py` 按 `vtable_size = 8 * entries.len()` 复算 64 位平台六类典型继承结构的精确虚表体积：

| 特征继承形态 | 公共头槽（DSA） | 方法槽数 | `TraitVPtr` 槽数 | 总字数 | 64 位体积 | 上转行为说明 |
|---|---:|---:|---:|---:|---:|---|
| `dyn Send`（0 方法） | 3 | 0 | 0 | 3 | 24 B | 仅含 `drop_in_place`/`size`/`align` |
| `dyn Any`（1 方法 `type_id`） | 3 | 1 | 0 | 4 | 32 B | 1.86 起任意 `: Any` 子特征可直接上转 |
| 单特征（5 方法） | 3 | 5 | 0 | 8 | 64 B | 刚好占满 1 条 64 B 缓存行 |
| 单继承链 `D -> C -> B -> A`（每层 2 方法） | 3 | 8 | 0 | 11 | 88 B | `D` 上转 `C`/`B`/`A` 全为 0 指令开销 |
| 菱形继承 `D -> (B, C) -> A`（每层 2 方法） | 3 | 8 | 1 | 12 | 96 B | `D -> B`/`A` 0 跳；`D -> C` 读 `C-vptr` 1 跳 |
| 三父多继承 `D -> (A, B, C)`（每层 2 方法） | 3 | 8 | 2 | 13 | 104 B | `D -> A` 0 跳；`D -> B`/`C` 各 1 跳 |

![胖指针与 vtable 布局：零成本首超类与多继承](assets/08-generics-monomorphization/fig-04.svg)

这也给出一条鲜为人知的性能小技巧：设计多超类 trait（例如 `trait Handler: HotSuper + ColdSuper`）时，把最高频执行上转的超类写在第一个直接超类位置，即可让该方向的上转享受零指令前缀复用。同时请区分虚表的静态归属：虚表按 `(具体类型 T, 特征 Trait)` 组合静态存储于只读段，而非每个对象副本一份——100 个具体类型实现同一个 5 方法 trait，静态虚表总占用不过 $`100 \times 64\ \text{B} = 6.25\ \text{KiB}`$，与单态化动辄数百 KiB 的重复指令流完全不在一个量级。

### 2.3 `dyn` 兼容性（原对象安全）的五类编译期拦截与 `Self: Sized` 逃生门

很多初学者第一次写 `Box<dyn Clone>` 或 `Box<dyn Iterator>` 时会被编译器 `E0038` 迎头拦下。这套规则早年叫「object safety」（对象安全），但这个名字长期制造双重误导：「object」让人联想到面向对象类继承，「safety」则容易与 Rust 内存安全（`safe`/`unsafe`）混淆。2024 年 8 月 `rust-lang/lang-team#286` 正式通过提案将其更名为「`dyn` compatibility」（`dyn` 兼容性），随后经 PR `#130826`/`#130827`/`#131594` 在 Rust 1.84 中同步改写了编译器诊断、标准库文档与 rustdoc [[14]](https://github.com/rust-lang/lang-team/issues/286)[[1]](https://doc.rust-lang.org/reference/types/trait-object.html)。

阅读 Rust 1.91.1 的 `compiler/rustc_trait_selection/src/traits/dyn_compatibility.rs` 与 `compiler/rustc_hir_analysis/src/hir_ty_lowering/dyn_compatibility.rs`，整套规则背后只有一条统一的物理约束：在擦除具体类型 `Self` 后，编译器能否在编译期生成一张长度有限、每个方法调用约定（参数与返回值寄存器/栈帧布局）完全确定的静态函数指针表？凡违背这条物理约束的五类定义均会被拦截：

1. **Trait 自身要求 `Self: Sized`**（`DynCompatibilityViolation::SizedSelf`）：`dyn Trait` 是动态尺寸类型（`!Sized`），若 trait 继承自 `Sized`（例如 `Clone` 或 `Eq` 的常见组合），连 `dyn Trait` 自身都无法满足 trait 的约束。
2. **方法带类型参数或常量泛型参数**（`MethodViolationCode::Generic`）：源码第 431–434 行直接校验 `own_counts.types > 0 || own_counts.consts > 0`。对于 `fn decode<R: Read>(&self, r: R)`，调用方可以传入无限种具体 `R`，静态虚表无法预填无限个槽位。
3. **缺少可分派接收者或在非接收者位出现 `Self`**（`StaticMethod` / `ReferencesSelfInput` / `ReferencesSelfOutput` / `UndispatchableReceiver`）：无 `self` 的关联函数没有胖指针去查虚表；方法入参或返回值按值出现 `Self`（例如 `fn merge(&self, other: Self) -> Self`）则在调用点不知道要往栈上压多少字节，且无法校验 `other` 与 `self` 在运行期是否为同一具体类型。合法接收者仅限于 `&self`、`&mut self`、`self: Box<Self>`、`Rc<Self>`、`Arc<Self>`、`Pin<P>` 等满足 `DispatchFromDyn` 的指针包装。
4. **关联常量与泛型关联类型（GAT）**（`AssocConst` / `GAT`）：关联常量无法放进虚表也尚无 trait object 指定语法；GAT 因带泛型参数无法在构造 `dyn` 时唯一定死输出类型。普通关联类型允许存在，但构造 trait object 时需要显式绑定（如 `dyn Iterator<Item = u8>`）。
5. **返回位置 `impl Trait` 与 `async fn`（RPITIT / AFIT）**（`ReferencesImplTraitInTrait`）：不同实现体返回的不透明结构体或异步 `Future` 状态机尺寸各异，无法用统一的固定栈槽承接返回值 [[10]](https://blog.rust-lang.org/2023/12/21/async-fn-rpit-in-traits/)。

此外，`hir_ty_lowering/dyn_compatibility.rs` 第 68 行显式拒绝超过 1 个主特征（principal trait）的组合（如 `&dyn Read + Write` 报错，需先定义一个合并子特征 `trait ReadWrite: Read + Write {}`），但允许叠加任意数量无方法的 auto trait（如 `dyn Read + Send + Sync`），因为 auto trait 不增加任何虚表槽。

当一个 trait 主体可动态分派、仅少量便利方法带泛型或返回 `Self` 时（如 `Iterator::map<B, F>` 与 `Iterator::collect<B>`），`dyn_compatibility.rs` 第 68–76 行的 `is_vtable_safe_method` 提供了 `where Self: Sized` 逃生门：凡在方法上加 `where Self: Sized`，该方法直接被排除在虚表之外（在 `dyn Trait` 上不可调用），却不破坏整个 trait 的 `dyn` 兼容性，使得具体类型与泛型上下文仍能照常调用全部便利方法。

```rust
pub trait Codec {
    fn encode_to(&self, out: &mut dyn std::io::Write) -> std::io::Result<()>; // 入虚表
    fn encode_vec(&self) -> Vec<u8> where Self: Sized { // 豁免入表，仅静态上下文可用
        let mut buf = Vec::new();
        let _ = self.encode_to(&mut buf);
        buf
    }
}
```

![dyn 兼容性边界：编译期拦截的五类违规项](assets/08-generics-monomorphization/fig-05.svg)

---

## 第 3 章 · 内联标注与分派代价：`#[inline]` 四态、1 亿次调用与 L1i 缓存阈值

Alex Kladov（`matklad`）把内联称作「一切优化之母」：直接省下 `call`/`ret` 不过一两纳秒，真正让代码提速数倍的是内联把被调函数体拆进调用方控制流图（CFG），从而解锁常量折叠、死分支消除、越界检查合并与 SIMD 自动向量化 [[7]](https://matklad.github.io/2021/07/09/inline-in-rust.html)。静态单态化与动态虚表分派在微基准中的性能差距，绝大部分来自「静态调用可跨边界内联，而虚表间接跳转在去虚化失败时天然阻断内联」。然而内联与分离编译天生冲突，误用 `#[inline]` 与 `#[inline(always)]` 会直接放大第 1 章拆解的 `LocalCopy` 与体积膨胀。

### 3.1 `#[inline]` 四档属性在 MIR 阈值与跨 crate 实例化中的真实行为

很多开发者以为 `#[inline]` 只是给 LLVM 的建议；在 Rust 1.91.1 中，它同时介入三个独立编译阶段：`.rlib` 的 MIR 元数据导出、`mono.rs` 的 CGU 实例化模式（`GloballyShared` vs `LocalCopy`），以及 `compiler/rustc_mir_transform/src/inline.rs` 的 MIR 层内联门限 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs)[[21]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/inline.rs)。

翻看 `compiler/rustc_mir_transform/src/inline.rs` 第 30–394 行，`NormalInliner` 设有递归历史深度上限 `HISTORY_DEPTH_LIMIT = 20` 与自顶向下分叉上限 `TOP_DOWN_DEPTH_LIMIT = 5`，并按调用关系分三档基础成本阈值：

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
if callee_body.basic_blocks.len() <= 3 {
    threshold += threshold / 4; // 基本块 <= 3 时加成 +25%：30->37, 50->62, 100->125
}
```

结合 `compiler/rustc_middle/src/mir/mono.rs` 第 187–229 行，四档属性的精确行为差异清晰可见：

1. **无标注（`InlineAttr::None`）**：同一 crate 内，编译器按 MIR 阈值 50（≤ 3 个基本块加至 62）与 LLVM 启发式自动决策内联。跨 crate 边界时，非泛型函数不向 `.rlib` 导出 MIR 且走 `GloballyShared`，除非开启 LTO 否则调用方完全无法内联；而泛型函数因为需要在下游单态化，本身就自带 MIR 元数据并已具备跨 crate 内联资格 [[7]](https://matklad.github.io/2021/07/09/inline-in-rust.html)。
2. **`#[inline]`（`InlineAttr::Hint`）**：真正的核心功能是「跨 crate 可内联开关」——它把非泛型函数的 MIR 写入 `.rlib` 元数据，使 MIR 内联阈值从 50 放宽到 100（≤ 3 块加至 125），并在优化构建下令分区器走 `LocalCopy` 将该函数复制到每个引用它的 CGU [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/partitioning.rs)[[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs)。因此，给库的公开小非泛型函数标 `#[inline]` 收益显著，给私有函数或大型泛型函数标 `#[inline]` 却往往冗余且徒增编译与体积负担 [[5]](https://nnethercote.github.io/perf-book/inlining.html)[[7]](https://matklad.github.io/2021/07/09/inline-in-rust.html)。
3. **`#[inline(always)]`（`InlineAttr::Always`）**：有两处极易误判的源码行为。其一，`inline.rs` 第 454–457 行注释特意解释，MIR 内联器对 `#[inline(always)]` 依然施加上述成本阈值（因为在 MIR 阶段无条件展开巨型函数在净效果上只会拖慢编译器），但生成 LLVM IR 时仍附带 LLVM `alwaysinline` 属性，由 LLVM 强行在调用点展开；其二，`mono.rs` 第 206 行规定 `#[inline(always)]` 哪怕在 `-O0` 无优化调试构建中也强制走 `LocalCopy`，在增量默认 256 个 CGU 或发布 16 个 CGU 中大量复制 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs)[[21]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_mir_transform/src/inline.rs)。给百行泛型大函数加此标注，曾把单个反序列化符号扩至 3.7×（135,861 B，第 5.2 节） [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。
4. **`#[inline(never)]`（`InlineAttr::Never`）**：除禁止 MIR 与 LLVM 内联、保留清晰火焰图调用帧外，`mono.rs` 第 218–222 行还为其埋了一项专治泛型膨胀的彩蛋——标注 `#[inline(never)]` 的泛型函数会被豁免 `LocalCopy` 并切回 `GloballyShared { may_conflict: true }`，直接把 16 份 CGU 副本压回 1 份 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs)。

![四种内联标注在单态化与跨 crate 中的行为差异](assets/08-generics-monomorphization/fig-06.svg)

Rust Performance Book 还总结了一套经典的「热冷拆分模式」（hot/cold splitting）应对大型函数既有 1 个热调用点又有若干冷调用点的矛盾：把真正逻辑写在一个 `#[inline(always)]` 的私有内层函数 `foo_inline()`，热路径直接调它，其余冷路径全部经由一层 `#[inline(never)]` 薄壳 `foo()` 转调，从而只展开热路径一次而避免冷路径处处拷贝 [[5]](https://nnethercote.github.io/perf-book/inlining.html)。另外需牢记内联的非传递性（non-transitive）：若 `f` 调 `g`，只给 `f` 加 `#[inline]` 不会令跨 crate 的 `g` 自动展开；在密码学/SIMD 领域（如 `curve25519-dalek` 配合 `#[target_feature]` 运行时检测 AVX2/AVX-512），整个 SIMD 算子链的内联仍是避免向量寄存器落栈的硬条件，但凡涉及一般业务逻辑，任何 `#[inline]` 改动都以 `cargo bench` 与 `cargo bloat` 实测为准。

### 3.2 静态分派、虚表分派与封闭 `enum`：1 亿次调用耗时与开销稀释

讨论「泛型比 `dyn` 快多少」时，脱离单次调用体耗时去背倍数毫无意义。以 `calc/08.py` 建立 3 GHz 级 x86_64 服务器核心的 1 亿次（100,000,000 次）极小函数体（纯计算基础工作量 1.0 ns）分派示意模型，对照五种编译与硬件路径：

| 分派与内联模式 | 单次耗时 | 1 亿次总耗时 | 较标量内联增量 | 相对倍率 | 硬件瓶颈来源 |
|---|---:|---:|---:|---:|---|
| 静态泛型（内联 + 折叠/向量化） | 0.5 ns/op | 50.0 ms | -50.0 ms | 0.50× | 消除调用帧并触发跨边界常量折叠 |
| 静态泛型（内联标量执行） | 1.0 ns/op | 100.0 ms | +0.0 ms | 1.00× | 纯载荷 ALU 执行 |
| 静态泛型（`#[inline(never)]`） | 2.5 ns/op | 250.0 ms | +150.0 ms | 2.50× | 直接 `call`/`ret` 与调用约定保寄存器 |
| `dyn Trait`（单态目标，BTB 命中） | 3.0 ns/op | 300.0 ms | +200.0 ms | 3.00× | 加载 `vtable[slot]` + 间接 `call [reg]`（+2.0 ns） |
| `dyn Trait`（多态乱序，BTB 误预测） | 7.5 ns/op | 750.0 ms | +650.0 ms | 7.50× | 约 15 周期分支目标预测惩罚 + 虚表加载（+6.5 ns） |

在 1.0 ns 的微观算子尺度下，静态内联与多态虚表拉开 7.50× 乃至 15.0× 的悬殊差距；这也是迭代器组合链、哈希函数、字节级编解码紧循环坚持使用泛型或封闭 `enum` 分派的根本依据。封闭 `enum` 分派（如 `enum Source { Slice(..), Zstd(..), Flate(..) }` 配合 `match`）把已知的有限变体收拢进单个栈值，免去了堆分配与虚表加载，且每个分支可被 LLVM 内联，但缺点在于变体集合封闭（下游无法扩展），且整个 `enum` 的体积受最大变体支配（单个巨型变体易令所有小变体一起胀大，此时需对大变体单独套 `Box`）。

然而一旦把同一笔 `+2.0 ns`（单态热目标，BTB 命中）与 `+6.5 ns`（乱序多态，BTB 误预测）固定分派税放到真实业务调用体上，开销占比会按反比例迅速坍缩（`calc/08.py` 稀释表）：

| 单次函数体真实耗时 | BTB 命中开销（+2.0 ns）占比 | BTB 误预测开销（+6.5 ns）占比 | 工程判断 |
|---:|---:|---:|---|
| 1.0 ns（单条算术/字段访问） | 200.00% | 650.00% | 留在泛型内联域，不可按字段级做 `dyn` |
| 10.0 ns（小哈希/短切片校验） | 20.00% | 65.00% | 热循环优先静态泛型或封闭 `enum` |
| 100.0 ns（中小对象序列化/锁操作） | 2.00% | 6.50% | 视组合爆炸程度权衡，可抽非泛型内核 |
| 1,000.0 ns（1 µs，缓冲解析/加密块） | 0.20% | 0.65% | 虚表开销落入测量噪声，优先 `&mut dyn` 降膨胀 |
| 10,000.0 ns（10 µs，I/O / RPC / 解压） | 0.02% | 0.07% | 优先选 `dyn Trait` 斩断泛型传染 |

![静态泛型、dyn 虚表与 enum 分派横向对照](assets/08-generics-monomorphization/fig-07.svg)

`pdx.tools` 的公开实测为这条稀释曲线提供了最锋利的现实注脚 [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)：当作者用 `erased-serde` 把字段级的 `Deserializer` 变成 `dyn` 时，反序列化 100 MiB 文件要执行约 1,000,000 次虚调用，端到端延迟立刻恶化 35%；但把 `dyn` 挪到外层 32 KiB 缓冲的 `&mut dyn std::io::Read` 后，同样 100 MiB 文件仅触发 $`100\ \text{MiB} / 32\ \text{KiB} = 3{,}200`$ 次虚调用（减少 312.5×），编译时间和 Wasm 体积同样减半，而运行时延迟几乎零回退。

### 3.3 32 KiB L1i 缓存工作集与单态化反杀运行时吞吐的临界线

把微基准当金科玉律还有一处致命盲区：微基准通常在紧循环里反复只调 1 种具体类型，整段指令稳稳待在 CPU 一级指令缓存（L1i）里；而在真实线上网关或数据库引擎中，相邻请求往往在十几种协议处理器或表算子之间交替跳转。

主流 x86_64 服务器核心的 L1i 容量为 32 KiB（512 条 64 B 缓存行）。按 `calc/08.py` 计算 12 种活跃类型（每份完整特化体 4.0 KiB、虚表 64 B、薄壳 64 B、共享非泛型内核 3.0 KiB）在交替请求下的热指令工作集：

| 热循环代码组织方式 | 指令工作集体积 | 占用 64 B 缓存行数 | 占 32 KiB L1i 比例 | 硬件取指表现 |
|---|---:|---:|---:|---|
| 12 份全量单态化副本（4.0 KiB/份） | 48.00 KiB | 768 行 | 150.0% | 必然持续发生 L1i 驱逐与 L2 取指停顿 |
| 1 份 `dyn` 共享体 + 12 张 64 B 虚表 | 4.75 KiB | 76 行 | 14.8% | 完整常驻 L1i，几乎零指令缓存未命中 |
| 12 份 64 B 薄壳 + 1 份 3.0 KiB 非泛型内核 | 3.75 KiB | 60 行 | 11.7% | 常驻 L1i 且免去虚表间接跳转 |

一旦热路径单态化指令体冲破 32 KiB L1i 天花板，单次 L1i 未命中落到 L2 取指需额外付出约 12–14 个时钟周期（约 4 ns），连带拖慢解码器前端与分支目标缓冲（BTB）容量——此时单态化省下的 2.0 ns 虚表跳不仅全部吐回，还会造成净吞吐倒退。用 `perf stat -e L1-icache-load-misses` 观测线上真实进程，往往比盲目加 `#[inline(always)]` 更快找到真瓶颈。

---

## 第 4 章 · 跨版本演进：常量泛型、AFIT/RPITIT、Trait 上转与 `polymorphize` 退场

Rust 1.0 奠定的「默认单态化 + 显式 `dyn`」体系在十年间经历过四次关键语言补齐与一次编译器内部重构。沿着版本时间线拆解 Rust 1.51 到 1.91.1 的真实取舍，能准确判断哪些抽象今天已在 stable 成熟、哪些仍在演进边界之外。

### 4.1 从 Rust 1.51 `min_const_generics` 到 1.75 AFIT / RPITIT 的静态异步降糖

Rust 1.0 至 1.50 的五年间，泛型系统只认生命周期与类型参数，不认值常量。标准库因此不得不靠宏为 `[T; 0]` 到 `[T; 32]` 手工生成 33 份重复的 `Debug`、`Default`、`PartialEq` 实现，超过 32 个元素的数组就突然丧失基础 trait。2021 年 3 月 Rust 1.51 稳定 `min_const_generics`（RFC 2000 的精简子集），允许整数、`bool` 与 `char` 常量作为泛型参数，彻底结束了定长数组宏重复时代 [[9]](https://blog.rust-lang.org/2021/03/25/Rust-1.51.0/)。但在代码生成层面，常量泛型与类型泛型遵循完全一致的单态化规则：`fn compress<const N: usize>(buf: &[u8; N])` 每遇到一个新的 `N` 就会独立出码一份，因此在数值、网络帧或密码学库里，若核心循环本就按运行时切片长度运行，仍宜把主体沉入 `&[u8]` 非泛型内核，只把 `const N` 留在栈缓冲区尺寸声明上。

另一块耗时更久的拼图是特征方法里的不透明返回类型。Rust 1.26 稳定了自由函数上的返回位 `impl Trait`（RPIT），但长达五年半，trait 方法内既不能写 `-> impl Iterator` 也不能写 `async fn`。异步生态只得普遍依赖 `#[async_trait]` 过程宏，把 `async fn handle(&self) -> Resp` 改写成返回 `Pin<Box<dyn Future<Output = Resp> + Send + '_>>`——每次调用多付一次堆分配与一次虚表分派。

2023 年 12 月，Rust 1.75 同步稳定 RFC 3185（静态 `async fn` in trait，AFIT）与 RFC 3425（特征中的返回位 `impl Trait`，RPITIT） [[10]](https://blog.rust-lang.org/2023/12/21/async-fn-rpit-in-traits/)[[12]](https://rust-lang.github.io/rfcs/3185-static-async-fn-in-trait.html)[[13]](https://rust-lang.github.io/rfcs/3425-return-position-impl-trait-in-traits.html)。二者在编译器内部统一降糖为一个匿名泛型关联类型（GAT）承载的不透明 `Future`：

```rust
// Rust 1.75+ 原生 AFIT 语法（零堆分配，静态单态化）
trait HttpService {
    async fn fetch(&self, url: &str) -> Vec<u8>;
    // 概念上等价于 RPITIT：
    // fn fetch(&self, url: &str) -> impl Future<Output = Vec<u8>> + '_;
}
```

这套静态降糖把高频内部 trait 的异步调用彻底拉回零堆分配与可内联轨道，但在 Rust 1.91.1 中仍有两道清晰的使用边界：

1. **公共 trait 缺乏调用方 `Send` 约束**：多线程工作窃取执行器（如 Tokio `tokio::spawn`）要求返回的 `Future: Send`，而使用裸 `async fn` 的公开 trait 无法让调用方在泛型边界里追加 `+ Send`（除非等更通用的 Return Type Notation 稳定）。因此 `rustc` 默认对 `pub trait` 里的 `async fn` 发出 `async_fn_in_trait` 告警，官方建议使用 `trait-variant` 宏同步派生单线程与 `+ Send` 两个版本，或直接手写 `fn fetch(&self, url: &str) -> impl Future<Output = Vec<u8>> + Send` [[10]](https://blog.rust-lang.org/2023/12/21/async-fn-rpit-in-traits/)。
2. **原生 AFIT / RPITIT 不满足 `dyn` 兼容**：不同具体实现体编译出的异步状态机结构体尺寸互不相同，无法放进统一签名的虚表槽，因此任何试图构造 `Box<dyn HttpService>` 的代码都会直接触发 `E0038`（第 5.3 节 Cloudflare Pingora `#509` 案例） [[29]](https://github.com/cloudflare/pingora/issues/509)。

### 4.2 Rust 1.84 `dyn compatibility` 正名与 1.86 Trait 上转的零跳/单跳协议

2025 年上半年，Rust 在动态分派一侧连续落地了两项里程碑改动：

- **Rust 1.84（2025 年 1 月）正名 `dyn compatibility`**：落实 `lang-team#286`，编译器错误码 `E0038` 与官方文档全面以「dyn compatible」取代存在十年的「object safe」，消除与内存安全术语的混淆 [[14]](https://github.com/rust-lang/lang-team/issues/286)。
- **Rust 1.86（2025 年 4 月）稳定 Trait Upcasting**：任何指向子特征对象的指针（`&dyn Trait`、`&mut dyn Trait`、`Box<dyn Trait>`、`Arc<dyn Trait>`、`*const dyn Trait`）都可直接强转为其任意超类的特征对象 [[11]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。最直接的工程红利是与 `std::any::Any` 的结合——过去为了给自定义 trait 对象提供 `downcast_ref`，团队要么为 `&self`/`&mut self`/`Box<Self>`/`Arc<Self>` 各手写一套 `as_any` 样板，要么引入依赖未定义 `transmute` 的 `mopa`；自 Rust 1.86 起只需 4 行零 `unsafe` 代码即可收工：

```rust
use std::any::Any;

trait MyAny: Any {}

impl dyn MyAny {
    fn downcast_ref<T: 'static>(&self) -> Option<&T> {
        (self as &dyn Any).downcast_ref() // Rust 1.86+ 原生 Trait 上转，零 unsafe
    }
}
```

![AFIT 降糖与 Trait 上转的编译期路径分叉](assets/08-generics-monomorphization/fig-08.svg)

Rust 1.86 发布公告同时点出了一项因上转而收紧的 `unsafe` 不变量：因为 `*const dyn Sub` 到 `*const dyn Super` 的指针强转属于安全代码，而次超类上转在运行期会读取 `vtable_ptr` 指向内存中的 `TraitVPtr` 槽，**只要 `unsafe` 代码构造并向安全世界泄漏了一个携带无效虚表指针的裸胖指针，后续一次纯安全指针强转就会解引用非法地址引发未定义行为** [[11]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。Miri 已严格校验此类裸胖指针的虚表合法性，底层库不可再像过去那样随手伪造假 metadata 塞进 `*const dyn Trait`。

### 4.3 为何 `rustc` 在 2025 年删除 `-Zpolymorphize` 转而深耕 CGU 最小尺寸

既然单态化常为压根没用到类型参数 `T` 的代码重复出码（例如 `fn log_empty<T>(_v: T) { println!("empty"); }`），社区曾长期寄望于编译器自动实现「多态化」（polymorphization）——在编译期静态分析哪些类型参数未参与语义，从而把多份实例合并为 1 份。`rustc` 从 2020 年起在 Nightly 维护了一套实验性的 `-Zpolymorphize` 开关。

但到了 2024 年 11 月，编译器开发者在 `rust-lang/compiler-team#810` 正式提议并获批删除现有 `polymorphize` 实现，于 2025 年初从主干彻底清除（Rust 1.91.1 源码树中已无该模块） [[15]](https://github.com/rust-lang/compiler-team/issues/810)。背后原因直白且务实：

1. **破坏后端 MIR 单态化不变量**：现代 `rustc` 的后单态化 MIR 优化建立在一个核心前提上——一旦进入后端，整份 MIR 函数体均已完全单态化且不再回退。而旧 `polymorphize` 产出的半多态项禁止被再次单态化，频频与新 MIR 优化 pass 冲突，长期残留正确性缺陷；
2. **收益面窄且无真实用户**：实测仅对极窄模式有微弱收益，全 GitHub 代码检索几乎没有任何生产项目开启 `-Zpolymorphize`。

放弃自动魔法后，编译器团队把优化重心聚焦在两块确定性收益更高的底座上：其一是标准库以 `RawVecInner` 为代表的显式去泛型重构 [[22]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)；其二是持续改进 `partitioning.rs` 的 CGU 分区与合并算法——Nicholas Nethercote 在 PR `#112448` 引入非增量最小 CGU 阈值 `NON_INCR_MIN_CGU_SIZE = 1800` 后，多个编译器基准的峰值内存下降 2%–9%（最高 19%），极端基准二进制体积直接缩小 48%，常规基准缩小最高 8%；紧接着 PR `#113777` 又把 CGU 合并策略改为优先合并内联项重叠最多的单元，在指令数、峰值内存与二进制体积上再度收割数个百分点 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/partitioning.rs)[[26]](https://nnethercote.github.io/2023/08/25/how-to-speed-up-the-rust-compiler-in-august-2023.html)。这传递了一个明确信号：控制单态化膨胀无法等编译器自动兜底，而是架构设计与代码评审的日常功课。

---

## 第 5 章 · 典型故障与公开事故：从百万行编译雪崩到胖指针布局未定义行为

泛型与 `dyn` 决策失衡很少在写下第一行代码时报错，却会以三种代价高昂的形态在工程中后期爆发：大型工作区编译失控拖垮研发节奏、Wasm 或边缘二进制体积越线、以及底层 `unsafe` 胖指针假设在编译器演进中触发未定义行为。

### 5.1 【公开事故】TiKV 200 万行代码库的单态化编译雪崩与跨 crate 重复实例化（PingCAP，2020）

- **时间与症状**：2020 年 1 月 31 日与 9 月 17 日，PingCAP 工程师 Brian Anderson（`@brson`）在 TiKV 官方博客连载复盘分布式键值存储引擎 TiKV 的编译耗时瓶颈 [[23]](https://tikv.org/blog/rust-compilation-calamity/)[[24]](https://tikv.org/blog/generics-compile-time-rust/)。TiKV 代码规模约 200 万行 Rust（同期参照：`rustc` 自身超过 300 万行，Servo 约 270 万行），在团队日常开发中，一次全量构建在开发模式下耗时可达 15 分钟，在发布模式下高达 30 分钟，显著拖慢了迭代节奏，也让同公司习惯 Go 秒级构建循环的 TiDB 工程师望而却步。
- **根因**：复盘直指 Rust 在「运行性能 vs 编译速度」权衡中几乎一边倒押注运行性能，其中单态化泛型是最突出的编译放大器 [[24]](https://tikv.org/blog/generics-compile-time-rust/)。在多 crate 工作区里，Rust 以 crate 为编译单元，泛型函数不在定义处出码，而在每一个调用它的下游 crate 中独立展开。当存储引擎、事务状态机、Raft 传输与编码器以多层泛型贯穿多个兄弟 crate 时，每个下游 crate 对相同具体类型（如 `&str` 或同一 RocksDB 引擎实例）的调用都会各自重新执行一遍单态化与 LLVM 代码生成；加上发布构建默认关闭 `share_generics`，重复工作在全量与发布增量重建中被成倍放大。
- **处置**：团队先将构建体验精确拆解为「开发/发布 × 全量/增量」四象限（把发布增量重建列为关键优化目标），通过收缩跨 crate 泛型穿透、拆分巨型单 crate 依赖扇出、配合 `cargo llvm-lines` 治理高膨胀泛型并引入更快链接器（LLD）逐步压降耗时（作为对照，Alex Kladov 公开的 `rust-analyzer` 以 20 万行自有代码 + 100 万行依赖控制在 GitHub Actions 8 分钟完成全量 CI 构建，证明刻意收敛跨 crate 泛型与扁平化工作区可守住编译底线 [[8]](https://matklad.github.io/2021/09/04/fast-rust-builds.html)）。
- **遗留与教训**：工程规模迈过 10 万行 Rust 后，跨 crate 公开 trait 与结构体的每一层泛型参数都是编译时间乘数；凡不处于纳秒热循环的跨 crate 模块边界（存储抽象、网络传输、配置与指标注入），在边界处优先以 `dyn Trait` 或具体类型封口。

### 5.2 【公开事故】`pdx.tools`（`nickb.dev`）泛型 `Read` 与 `#[inline(always)]` 致 Wasm 编译 4×、体积 3× 膨胀（2023-12）

- **时间与症状**：2023 年 12 月 22 日，开源大型游戏存档解析服务 `pdx.tools` 作者 Nick Babcock 公开复盘一次由泛型与强内联叠加引爆的回归事件 [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。为将百 MB 存档的反序列化峰值内存降低至少 50%，他花一周重写了基于泛型 `R: Read` 的增量借用词法器；本地微基准显示延迟仅增加 10%，但集成进 Wasm 生产构建后，Wasm 编译时间扩大到 4 倍（升至 6 分钟），Wasm 输出产物体积扩大到 3 倍（升至 12 MB），直接恶化用户端带宽下载与浏览器编译延迟。
- **根因**：用 `twiggy top` 与 `cargo-show-asm` 逐层追查，定位出两股独立的放大力量：
  1. **三轴泛型笛卡尔积**：此前所有存档统一走字节切片反序列化，引入泛型 `Read` 后，3 种 `Read` 实现（字节切片、`deflate`、`zstd`）× 2 种编解码器（文本、二进制）× 2 种错误追踪模式（普通 vs `serde_path_to_error` 调试包装）产生理论 12 份实例化（实际触发 10 份；若再包一层 `HighwayHash` 校验将直接翻倍至 24 份）。含约千个字段的单个结构体 `Country::deserialize` 在 `twiggy` 榜单上连续出现 10 次，仅这一个结构体就吃掉超过 1 MB（约占整个 12 MB Wasm 载荷的 10%）。
  2. **300 行词法器上的 `#[inline(always)]`**：文本词法器的 `TokenReader<R>::read` 约 300 行，因微基准测得约 10% 延迟收益而被标上 `#[inline(always)]`，导致每个 `Deserialize` 字段分支都强行拷贝一份完整词法器，`Country::deserialize` 单函数被撑到约 30,000 行汇编、单实例体积高达 135,861 B（另一份 132,112 B） [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。
- **处置**：作者先后验证了三步改造。第一步用 `erased-serde` 将 `Deserializer` 擦除为 `Box<dyn erased_serde::Deserializer>`，编译时间与 Wasm 体积立刻减半，但字段级百万次虚调用令解析延迟上升 35%；第二步放弃 `erased-serde`，改把 `dyn` 放在外层 32 KiB 缓冲的 `&mut dyn std::io::Read` 边界（100 MiB 仅触发 3,200 次虚调用），编译与体积同样减半且运行时零延迟损失；第三步摘掉 300 行 `TokenReader::read` 的 `#[inline(always)]`，`Country::deserialize` 从 135,861 B 缩回 36,886 B（减少 72.9%，缩小 3.7×），整体体积与编译耗时彻底回归基线。
- **遗留与教训**：动态分派放在哪一层决定成败——放在大块缓冲 I/O 边界享受编译与体积双赢且零速度损耗，放在百万次字段访问内层则延迟受损；同时在 CI 加入产物大小门禁，才能在合并前拦下无意识的内联膨胀。

### 5.3 【公开事故】`mopa` / `traitobject` 胖指针布局假设漏洞与 Cloudflare Pingora `#509` AFIT 阻断（2020–2025）

- **时间与症状**：第一组是两起由硬编码 `&dyn Trait` 胖指针内存布局引发的 RustSec 安全漏洞：`traitobject`（`RUSTSEC-2020-0027` / `CVE-2020-35881`，2020 年 10 月 1 日发布，CVSS 9.8 Critical）与 `mopa`（`RUSTSEC-2021-0095` / `CVE-2021-45695`，2021 年 8 月 21 日发布，均无已发布补丁版本） [[27]](https://rustsec.org/advisories/RUSTSEC-2021-0095.html)[[28]](https://rustsec.org/advisories/RUSTSEC-2020-0027.html)。第二组是 2025 年 1 月 10 日 Cloudflare 开源代理框架 Pingora 的公开议题 `cloudflare/pingora#509`（*Performance: remove async-trait*）：开发者提议将 `#[async_trait]` 替换为 Rust 1.75 稳定的原生 `async fn` in trait 以消除 `Box<dyn Future>` 堆分配开销，但很快因 `dyn` 兼容性受阻而被维护者暂缓执行 [[29]](https://github.com/cloudflare/pingora/issues/509)。
- **根因**：`mopa` 为了在 Rust 1.86 之前实现特征对象向具体类型向下转型，自行重定义了早已废弃的 `#[repr(C)] struct TraitObject { pub data: *mut (), pub vtable: *mut () }` 并直接 `transmute` `&dyn Trait` 读出 `data` 字段；`traitobject::data` 与 `data_mut` 同样硬编码假设胖指针首字一定是数据指针。然而 `rustc` 明确保留随时重排 `&dyn Trait` 字段顺序的权利，一旦未来编译器版本调换 `data` 与 `vtable`，从 `data` 读出的将是只读段虚表地址，轻则泄露代码段地址击穿 ASLR、重则引发内存破坏乃至任意代码执行 [[27]](https://rustsec.org/advisories/RUSTSEC-2021-0095.html)[[28]](https://rustsec.org/advisories/RUSTSEC-2020-0027.html)。Pingora `#509` 则精准撞上了原生 AFIT 的语言硬边界：Pingora 依赖 `Box<dyn HttpModule>` 在运行时装配异构 HTTP 插件栈，而原生 AFIT 降糖为匿名 GAT 不满足 `dyn` 兼容，除非把整棵插件树改写成编译期嵌套泛型，否则无法替代 `async-trait` [[29]](https://github.com/cloudflare/pingora/issues/509)。
- **处置**：针对向下转型，Rust 1.86 稳定 trait upcasting 后，只要让子特征继承 `Any` 即可通过 `(self as &dyn Any).downcast_ref::<T>()` 零 `unsafe` 彻底淘汰 `mopa` 与 `traitobject` [[11]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)；Pingora 维护者在 `#509` 中定调，在标准库原生异步特征具备 1:1 动态分派替代能力前，保持现状不移除 `async-trait` [[29]](https://github.com/cloudflare/pingora/issues/509)。
- **遗留与教训**：不依赖任何未承诺的胖指针二进制排布，及时用 `cargo audit` 清出 `mopa`/`traitobject` 历史依赖；评估异步 trait 去宏化前，先确认是否存在 `Box<dyn ...>` 或 `&dyn ...` 异构容器需求。

### 5.4 【示意】100 类处理器 × 12 组泛型包装与 1 亿次热路径分派选型推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/08.py` 复算得出）。

某高性能协议网关需要承载 100 类业务消息处理器，每类处理管道含 1.0 KiB 类型特化解码与 3.0 KiB 通用限流/鉴权/埋点逻辑（合计 4.0 KiB），外层还需适配 3 种输入流 × 2 种编解码格式 × 2 种调试追踪开关（$`M = 12`$）：

1. **全量单态化反例**：若直接写成 `fn process<H: Handler, R: Read, C: Codec, T: Tracer>(...)`，编译器展开 $`100 \times 12 = 1{,}200`$ 份独立副本，仅此模块 `.text` 就膨胀至 4,800.0 KiB（4.69 MiB）；线上即使仅有 12 类高频消息交替抵达，热指令工作集也达 48.00 KiB（超过 32 KiB L1i 容量达 150.0%），持续触发指令缓存驱逐。
2. **全量字段级 `dyn` 反例**：若把最内层每字段 1.0 ns 的轻量解码也塞进多态 `dyn`，1 亿次调用将从标量内联的 100.0 ms 涨至 750.0 ms（+650.0 ms，7.50×），直接击穿 CPU 预算。
3. **分层边界正解**：在 32 KiB 缓冲的输入流与追踪器外层改用 `&mut dyn Read` 与 `&dyn Tracer`（直接把 $`M = 12`$ 削回 1），把 3.0 KiB 通用管道沉入唯一非泛型内核（每类处理器只留 64 B 薄泛型壳），同时把 1.0 ns 紧循环解码保留在静态特化快路径。结果代码体积从 4,800.0 KiB 压回 9.2 KiB（较单倍 400.0 KiB 也节省 97.7%），12 活跃类型的热指令工作集缩至 3.75 KiB（仅占 32 KiB L1i 的 11.7%），且 1 µs 级边界上的虚表分派开销仅占 0.20%。

![静态分派与动态分派选型三问决策树](assets/08-generics-monomorphization/fig-09.svg)

---

## 第 6 章 · Runbook：泛型膨胀排障、内联审计与 CI 体积门禁清单

- [ ] **排查前 20 大单态化 LLVM IR 制造者**：编译变慢或新增泛型模块后运行 `cargo llvm-lines`，若单个泛型函数族占总 LLVM IR 行数 > 5.0% 或实例化副本数 > 50，拆出非泛型内核（`RawVecInner` 模式）或在冷边界改用 `&dyn`。命令：`cargo llvm-lines --release | head -n 30`。机制：第 1.3 节 [[6]](https://nnethercote.github.io/perf-book/compile-times.html)[[30]](https://github.com/dtolnay/cargo-llvm-lines)。
- [ ] **定位发布产物与 Wasm 二进制膨胀元凶**：发布二进制或 Wasm 体积环比增长 > 10.0% 时按符号体积排序，若同一泛型函数（如 `Deserialize::visit_map`）反复出现 ≥ 4 次或单符号 > 64 KiB，核查外层泛型笛卡尔积与内联展开。命令：`cargo bloat --release -n 30`（Wasm 用 `twiggy top -n 30 pkg/app_bg.wasm`）。事故：`pdx.tools` [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。
- [ ] **审计全仓 `#[inline(always)]` 标注**：评审全部 `#[inline(always)]`，凡所在函数体超过 30 行、含循环或位于泛型结构体 `impl` 块内（且非 SIMD `#[target_feature]` 热核），移除 `always` 改为无标注或 `#[inline]` 并复测体积与基准（违规百行函数阈值 = 0）。命令：`rg -n "inline\(always\)" src/` 配合 `cargo asm --release <symbol>`。事故：`pdx.tools` [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。
- [ ] **核查大型工作区跨 crate 泛型穿透与编译关键路径**：全量构建耗时 > 5 min 或增量重建 > 30 s 时生成编译甘特图，定位串行瓶颈 crate 中对外暴露的高扇出泛型接口，在 crate 边界改用 `dyn Trait` 或具体类型切断重编译传染。命令：`cargo build --release --timings` 并审阅 `target/cargo-timings/cargo-timing.html`。事故：TiKV [[23]](https://tikv.org/blog/rust-compilation-calamity/)[[24]](https://tikv.org/blog/generics-compile-time-rust/)。
- [ ] **拦截不安全的胖指针布局假设依赖与 `transmute`**：升级或发版前检查依赖树与源码，检出 `mopa`、`traitobject` 等 `RUSTSEC` 未修复漏洞或手写 `TraitObject` 结构体 `transmute`（阈值 = 0），统一改用 Rust 1.86+ 的 `Any` trait upcasting。命令：`cargo audit --deny warnings && rg -n "TraitObject|transmute.*dyn " src/`。事故：`RUSTSEC-2021-0095` [[27]](https://rustsec.org/advisories/RUSTSEC-2021-0095.html)、`RUSTSEC-2020-0027` [[28]](https://rustsec.org/advisories/RUSTSEC-2020-0027.html)。
- [ ] **检查 `&dyn Trait` 指针判等陷阱**：审计全仓对胖指针调用 `ptr::eq` 或 `DynMetadata` 判等的代码（阈值 = 0），若本意仅比较数据地址，改用 `std::ptr::addr_eq`，规避跨 CGU 虚表副本地址不一致导致的逻辑误判。命令：`rg -n "ptr::eq\(" src/`。机制：第 2.1 节 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/ty/vtable.rs)。
- [ ] **观测线上 L1i 缓存未命中与间接分支预测惩罚**：服务 CPU 偏高但业务热点分散时采集硬件计数器，若 `L1-icache-load-misses` 占指令数异常抬升，优先收缩单态化与强内联；若 `branch-misses` > 3.0% 且集中在 `dyn` 热循环，改用封闭 `enum` 或静态泛型。命令：`perf stat -e instructions,L1-icache-load-misses,branch-instructions,branch-misses -p <PID> -- sleep 15`。机制：第 3.2/3.3 节。
- [ ] **评估公开 trait 的 `async fn` 与 `dyn` 兼容性**：将 `#[async_trait]` 迁移至 Rust 1.75+ 原生 AFIT 前，先全仓检索该 trait 是否用于 `dyn` 特征对象；若存在 `dyn <Trait>` 需求则保留 `async-trait` 或隔离静态子特征，若仅静态使用且需跨线程则接入 `trait-variant` 补齐 `Send`。命令：`rg -n "dyn\s+\w+" src/` 与 `cargo clippy -- -D async_fn_in_trait`。事故：Pingora `#509` [[29]](https://github.com/cloudflare/pingora/issues/509)。
- [ ] **给冷路径与 panic 辅助函数显式加 `#[inline(never)]`**：审计热循环中调用的错误格式化、溢出 panic 与冷配置加载路径，标 `#[inline(never)]`（与 `#[cold]`）使其在泛型场景切回 `GloballyShared` 并迁出热循环指令流。命令：`rg -n "panic!|format!" src/` 配合 `cargo asm --release`。机制：第 3.1 节 [[20]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_middle/src/mir/mono.rs)[[22]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)。
- [ ] **合理配置发布档 `codegen-units` 与 ThinLTO**：默认 16 CGU 下若跨 crate 小函数未内联导致吞吐不达标，优先在 `[profile.release]` 开启 `lto = "thin"`（比 `lto = "fat"` 与 `codegen-units = 1` 编译快且允许跨 CGU/跨 crate 内联去重），并对比吞吐与构建耗时。命令：在 `Cargo.toml` 启用 `lto = "thin"` 后跑 `cargo bench` 与 `python3 calc/08.py` 对照基线。机制：第 1.2 节 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_monomorphize/src/partitioning.rs)。
- [ ] **在 Miri 下验证所有涉及裸胖指针的 `unsafe` 代码**：凡手动构造 `*const dyn Trait`、使用 `ptr::from_raw_parts` 或涉及 Rust 1.86 trait upcasting 的底层库，CI 必跑 Miri，非法虚表指针告警阈值 = 0。命令：`cargo +nightly miri test`。机制：第 4.2 节 [[11]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。
- [ ] **建立 CI 二进制体积与 `llvm-lines` 回归卡点**：在 PR 流水线记录发布二进制（或 Wasm）字节数与 `cargo llvm-lines` 总行数，单次 PR 导致产物增幅 > 5.0% 或 LLVM IR 行数增幅 > 10.0% 时自动预警并要求附 `cargo bloat` 差异说明。命令：`stat -c%s target/release/<bin>` 与 `cargo llvm-lines --release | head -n 5`。事故：`pdx.tools` [[25]](https://nickb.dev/blog/the-dark-side-of-inlining-and-monomorphization/)。

---

## 延伸阅读

本书相邻篇目：

- [RS-07｜类型与容器｜trait、coherence 与孤儿规则](./07-trait-coherence-orphan.md)：trait 一致性、孤儿规则与基础类型边界。
- [RS-09｜语言机制｜闭包、迭代器与零开销抽象](./09-closure-iterator-zero-cost.md)：单态化如何将迭代器适配器链与闭包捕获完全内联折叠。
- [RS-10｜语言机制｜async/await、Future 与 Pin](./10-async-pin-await.md)：`async fn` 状态机体积膨胀与 `Pin<Box<dyn Future>>` 装箱代价。
- [RS-20｜编译器与规格｜MIR、borrow checker 与 Polonius](./20-mir-borrow-checker.md)：AST 到 MIR 到 LLVM IR 流水线与新 trait 求解器。

兄弟书相关篇目：

- [Go 源码长卷 · GS-07 interface 与 reflect](https://zyaochen.github.io/go-source-scroll/07-interface-reflect/) 与 [GS-04 编译指令与代码生成](https://zyaochen.github.io/go-source-scroll/04-directives-codegen/)：对照 Go 的 `itab` 接口表与基于 GCShape 字典的半单态化泛型路线。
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
