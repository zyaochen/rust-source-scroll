# RS-19｜内存与不安全｜裸指针、内存布局、MaybeUninit 与 Union

> **一句话**：进入 `unsafe` 块并不关闭 Rust 抽象机规则——Rust 1.91.1 用 `NonNull<T>` 与 Strict Provenance 界定指针权限，用 `#[repr(...)]` 与 niche 约束字节布局，用基于 `union` 与 `ManuallyDrop<T>` 的 `MaybeUninit<T>` 隔离未初始化内存，并借 `ub_checks`、Miri 与安全零拷贝抽象守住四维 UB 边界。
>
> 🎯 **这篇文档解决什么问题**：
> - 协议与零拷贝结构体加了 `#[repr(packed)]`，升级 Rust 1.80 后既无编译报错也不改总字节数，线上却出现字段错位与内存损坏；
> - 先调用 `MaybeUninit::uninit().assume_init()` 或 `mem::uninitialized()` 占位再逐字段 `ptr::write`，Debug 测试全绿，Release 开启优化后随机崩溃；
> - 为把标签塞进对齐指针低位而写 `ptr as usize` 再转回 `*mut T`，或经 `&*ptr` 中转，在 LLVM 优化与 Miri 下触发指针来源失效；
> - 把全字段已赋值的 `#[repr(C)]` 结构体直接强转成 `&[u8]` 序列化发出，触发未定义行为并把未初始化填充字节泄露出进程边界。
>
> 使用方式：第 1 章剖析裸指针、`NonNull<T>`、Provenance 与 `&raw`；第 2 章拆解 `#[repr(...)]` 布局算术、枚举与 Niche；第 3 章解剖 `MaybeUninit<T>` 源码与安全初始化范式；第 4 章划清 `union`、`transmute` 与 UB 四维契约；第 5 章复盘 `zerovec`、`hyper`、`simd-json-derive`、`diesel`、`abomonation` 公开事故及高频网关推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **裸指针受抽象机 Provenance 与别名模型约束，同地址不等于同权限**：`library/core/src/ptr/non_null.rs`（Rust 1.91.1）借 `#[repr(transparent)]`、`#[rustc_layout_scalar_valid_range_start(1)]` 与内部 `*const T` 赋予 `NonNull<T>` 协变性与 8 B `Option<NonNull<T>>` 空指针优化，但显式否定 `!Send` 与 `!Sync` [[8]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ptr/non_null.rs)。Rust 1.84 稳定 Strict Provenance、Rust 1.89 补齐 `NonNull` 来源 API [[18]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)[[19]](https://releases.rs/docs/1.89.0/)；PLDI 2025 Tree Borrows 在 30,000 个主流 crate 测试中较 POPL 2020 Stacked Borrows 减少 54% 误拒 [[21]](https://plv.mpi-sws.org/rustbelt/stacked-borrows/)[[22]](https://plf.inf.ethz.ch/research/pldi25-tree-borrows.html)。
- **裸 `#[repr(packed)]` 归属 `#[repr(Rust)]` 而非 C 布局，重排与填充差异显著**：`#[repr(Rust)]` 允许编译器自由重排字段，对纯载荷 12 B 的 `PacketMeta` 可将单对象从 `#[repr(C)]` 的 24 B（填充 50.0%）压至 16 B（填充 25.0%），1,000,000 实例由 22.9 MiB 降至 15.3 MiB（-33.3%） [[1]](https://doc.rust-lang.org/nomicon/repr-rust.html)[[4]](https://doc.rust-lang.org/reference/type-layout.html)。Rust 1.69 将 packed 非对齐引用升格为硬错误 `E0793`，Rust 1.80 PR `#125360` 对裸 `#[repr(packed)]` 启用重排并击穿 `zerovec`（`RUSTSEC-2024-0347`） [[14]](https://releases.rs/docs/1.69.0/)[[23]](https://rustsec.org/advisories/RUSTSEC-2024-0347.html)[[24]](https://github.com/rust-lang/rust/pull/125360)。
- **`MaybeUninit<T>` 以 `union` 加 `ManuallyDrop<T>` 成为未初始化内存唯一正途**：抽象机中连未初始化 `u8`/`i32` 都是即刻 UB，`mem::uninitialized()` 自 Rust 1.39 废弃并在 Rust 1.91.1 附带 `assert_mem_uninitialized_valid` 与 `0x01` 缓解 [[3]](https://doc.rust-lang.org/nomicon/uninitialized.html)[[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/mod.rs)。`MaybeUninit<T>`（Rust 1.36 稳定）借 `uninit: ()` 令全位模式合法，配合 `&raw mut`（Rust 1.82）与 `ptr::write`，在 100,000 req/s × 64 KiB 读缓冲下省去 6.1 GiB/s 冗余清零流量（40 GiB/s 带宽的 15.3%） [[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/maybe_uninit.rs)[[12]](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)[[17]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)。
- **`union` 无「活跃字段」概念，结构体填充字节始终未初始化**：`union` 仅允许 `Copy`、引用与 `ManuallyDrop<T>` 字段，写安全、读与模式匹配 `unsafe`，且 `#[repr(Rust)]` 联合体不保证偏移为 0 [[5]](https://doc.rust-lang.org/reference/items/unions.html)。把含填充的 `#[repr(C)]` 结构体直转 `&[u8]` 会读入未初始化字节（`diesel` `RUSTSEC-2026-0134`），跨 `#[repr(Rust)]` 强转则叠加违背对齐与保密边界（`abomonation` `RUSTSEC-2021-0120`） [[27]](https://rustsec.org/advisories/RUSTSEC-2026-0134.html)[[28]](https://rustsec.org/advisories/RUSTSEC-2021-0120.html)。
- **Rust 1.77–1.82 工具链把隐蔽 UB 前移至编译期与 Debug 运行期**：Rust 1.77 稳定 `mem::offset_of!` [[15]](https://blog.rust-lang.org/2024/03/21/Rust-1.77.0/)；Rust 1.78 将 `assert_unsafe_precondition!` 延迟至用户 crate 代码生成期求值，使 Debug 测试默认拦截空指针、非对齐与越界切片前置违约 [[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ub_checks.rs)[[16]](https://blog.rust-lang.org/2024/05/02/Rust-1.78.0/)；叠加 Miri 与 `bytemuck`/`zerocopy` 方能形成闭环。

沿着「结构、时序、成本、演进」四维，本篇落在内存与不安全契约层：剖析裸指针、`NonNull`/`Unique`、`#[repr(...)]`、`MaybeUninit` 与 `union` 的内存结构，追踪 Provenance 与延迟初始化时序，以 `calc/19.py` 复算填充占比、缓存行密度、Niche 收益与清零带宽成本，并串起 Rust 1.0 至 1.91.1 护栏演进（地图对照《Rust 语言圣经》[[7]](https://github.com/sunface/rust-course) 与 Rustonomicon [[1]](https://doc.rust-lang.org/nomicon/repr-rust.html)[[2]](https://doc.rust-lang.org/nomicon/other-reprs.html)，细节按 Rust 1.91.1 源码核实）。边界：型变归 [RS-02](./02-lifetimes-variance.md)，`Drop` 归 [RS-03](./03-drop-raii-destructors.md)，`UnsafeCell` 归 [RS-15](./15-cell-unsafe-cell-interior-mut.md)，分配器归 [RS-17](./17-allocator-global-alloc.md)，`Box`/`Rc`/`Arc` 归 [RS-18](./18-box-rc-arc-weak.md)，GhostCell 与 Polonius 归 [RS-20](./20-mir-borrow-checker.md)，内联汇编与 FFI 类型映射不展开。

![Rust 裸指针与未初始化护栏十周年四代演进](assets/19-unsafe-pointer-layout/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 裸指针为何仍触发别名与来源 UB，`NonNull` 强在哪 | `*const`/`*mut`/`NonNull`/`Unique`、Provenance、Stacked/Tree Borrows、`&raw`、`ub_checks` | `miri`、Debug 断言 |
| 第 2 章 | `repr(C)`/`Rust`/`packed`/`transparent`/`u8` 差多少字节 | 字段重排、对齐填充、Niche 优化、Xous 5 字 ABI 与 Patina MMIO | `-Zprint-type-sizes`、`offset_of!` |
| 第 3 章 | `mem::uninitialized` 为何不可救药，`MaybeUninit` 怎么防 UB | `uninit: ()` + `ManuallyDrop<T>`、`&raw mut` + `ptr::write`、DropGuard | `miri`、`clippy` |
| 第 4 章 | `union` 与 `transmute` 红线在哪，如何零拷贝替代 | 无活跃字段、填充未初始化、bit validity、`bytemuck`/`zerocopy` | `miri`、`clippy` |
| 第 5 章 | 真实生态因布局、填充与未初始化踩过哪些坑 | `zerovec` 重排、`hyper`/`simd-json-derive` 未初始化、`diesel`/`abomonation` 填充强转 | `cargo audit`、`miri` |
| 第 6 章 | 值班或审计 `unsafe` 布局与指针代码怎么设门禁 | 12 项静态、动态与 Miri 核查清单 | `cargo audit`、`clippy`、`miri` |

---

## 第 1 章 · 裸指针、`NonNull` 与 Provenance：地址之外的权限模型

裸指针把检查责任从编译器移交给程序员，但编译器并未放弃对指针来源、对齐与别名的优化假设。

### 1.1 `*const T`、`*mut T`、`NonNull<T>` 与 `Unique<T>` 的语义分层

`library/core/src/ptr/` 在引用与纯整数间建立四级指针：底层为 `*const T` 与 `*mut T`，其上是稳定封装 `NonNull<T>`（Rust 1.25 稳定），最内层则是供 `Box`/`Vec`/`String` 使用的内部类型 `Unique<T>` [[8]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ptr/non_null.rs)。

```rust
// library/core/src/ptr/non_null.rs & unique.rs (Rust 1.91.1 节选)
#[stable(feature = "nonnull", since = "1.25.0")]
#[repr(transparent)]
#[rustc_layout_scalar_valid_range_start(1)]
#[rustc_nonnull_optimization_guaranteed]
pub struct NonNull<T: PointeeSized> { pointer: *const T } // 借 *const T 获得对 T 协变性
impl<T: PointeeSized> !Send for NonNull<T> {}
impl<T: PointeeSized> !Sync for NonNull<T> {}

#[unstable(feature = "ptr_internals", issue = "none")]
#[repr(transparent)]
pub struct Unique<T: PointeeSized> { pointer: NonNull<T>, _marker: PhantomData<T> }
unsafe impl<T: Send + PointeeSized> Send for Unique<T> {}
unsafe impl<T: Sync + PointeeSized> Sync for Unique<T> {}
```

四条核心差异决定容器选型：

1. **`NonNull<T>` 内包 `*const T` 换取协变**：`*mut T` 对 `T` 不变，会使 `Vec<&'static str>` 无法缩窄为 `Vec<&'a str>`（见 [RS-02](./02-lifetimes-variance.md)）。改包 `*const T` 让 `NonNull<T>` 对 `T` 协变，再经 `as_ptr(self) -> *mut T` 提供写入口；若自定义容器对外暴露经 `NonNull<T>` 修改 `T` 的接口，需补 `PhantomData<Cell<T>>` 锁回不变。
2. **非空 Niche 与 `dangling()` 哨兵**：`#[rustc_layout_scalar_valid_range_start(1)]` 令地址 0 成为 niche，`Option<NonNull<T>>` 在 64 位下从 16 B 压至 8 B（-50.0%）。`NonNull::dangling()` 返回值为 `align_of::<T>()` 且无来源的非空对齐地址，用于 `Vec::new()` 零分配初始化，仅可作零字节访问，绝不可解引用非零字节。
3. **裸指针构造宽松，转引用即刻触发全套契约**：构造空、悬垂或未对齐 `*const T` 本身无 UB；一旦求值 `&*ptr` 或 `&mut *ptr`（即便结果未使用），即刻要求非空、对齐、落入同一存活分配、指向合法 `T` 且遵守别名独占 [[6]](https://doc.rust-lang.org/reference/behavior-considered-undefined.html)。故 `unsafe { &*(0 as *const u8) }` 当场 UB。
4. **`Unique<T>` 的所有权标记**：`NonNull<T>` 显式 `!Send`/`!Sync` 且不承诺独占；`Unique<T>` 叠加 `PhantomData<T>` 驱动 dropck，向编译器声明独占所有权，支撑 `Box<T>` 的自动 `Send`/`Sync` 与近 `&'static mut T` 别名优化（见 [RS-18](./18-box-rc-arc-weak.md)）。

![六类指针与引用核心契约对比：安全越强约束越密](assets/19-unsafe-pointer-layout/fig-02.svg)

### 1.2 指针来源（Provenance）、Stacked Borrows 与 Tree Borrows

「指针就是 `usize` 地址」在优化编译器下并不成立。Ralf Jung 在《Pointers Are Complicated II》（2020）中证明：即便两条指针在运行期地址完全相同，抽象机仍为指针附带名为 Provenance（来源）的隐藏权限——包含空间边界（所属分配）、时间边界（存活期）与读写权限 [[20]](https://www.ralfj.de/blog/2020/12/14/provenance.html)。释放堆块后恰好在同一地址重新分配，旧指针访问依然是 UAF；经 `&i32` 铸出的 `*mut i32` 写入同地址依然是 UB [[18]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)。若允许指针与整数无损互转，LLVM 同时应用「指针带来源」与「相等整数可替换」两条优化便会引发误编译。

学术界与社区先后给出两代别名操作语义：

- **Stacked Borrows（POPL 2020）**：Ralf Jung 等按每字节维护借用标签栈，每次重借 `&mut` 压入新 `Unique` 标签，父指针访问则弹出其上子标签使其作废 [[21]](https://plv.mpi-sws.org/rustbelt/stacked-borrows/)。它构成 Miri 默认模型，但严格栈序容易误拒两阶段借用与先取裸指针再读兄弟字段。
- **Tree Borrows（PLDI 2025）**：Neven Villani、Johannes Hostert、Derek Dreyer 与 Ralf Jung 将线性栈推广为带 `Reserved`/`Active`/`Frozen`/`Disabled` 四态的借用树，延迟激活写权限 [[22]](https://plf.inf.ethz.ch/research/pldi25-tree-borrows.html)。在 30,000 个主流 crates.io 库的实测中，Tree Borrows 在保留核心优化并新增读-读重排的同时，比 Stacked Borrows 少拒绝 54% 的测试，可通过 `MIRIFLAGS="-Zmiri-tree-borrows"` 在 Miri 开启。

Rust 1.84（2025 年 1 月）稳定 Strict 与 Exposed Provenance API，Rust 1.89 补齐 `NonNull` 同名方法，Rust 1.91 使 `with_exposed_provenance` 进入 `const` [[18]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)[[19]](https://releases.rs/docs/1.89.0/)：

| 场景 | 旧写法（隐式暴露 / 断链） | Rust 1.84+ / 1.89+ 规范写法 | 语义差别 |
|---|---|---|---|
| 读取地址作哈希或日志 | `ptr as usize` | `ptr.addr()` | 不暴露来源，保留别名优化空间 |
| 指针低 3 位打标并还原 | `((p as usize) & !7) as *mut T` | `p.map_addr(\|a\| a & !7)` / `p.with_addr(...)` | 继承原分配来源，兼容 Miri 与 CHERI |
| 构造非空对齐哨兵 | `align as *mut T` | `ptr::without_provenance_mut(align)` / `NonNull::dangling()` | 明确无来源，仅用于零字节或哨兵 |
| MMIO 或 C 整数转指针 | `0x4000_0000 as *mut u32` | `ptr::with_exposed_provenance_mut(0x4000_0000)` | 显式声明拾取外部来源，便于审计 |

![指针 Provenance 时序：整转断链与 Strict Provenance 对比](assets/19-unsafe-pointer-layout/fig-03.svg)

Rust 1.91.1 `library/core/src/ptr/mod.rs` 明确允许对与栈/堆/静态区不相交的 MMIO 物理地址调用 `with_exposed_provenance_mut`，但读写时需走 `read_volatile`/`write_volatile`，禁止普通引用。

### 1.3 从 `addr_of!` 到 `&raw const` / `&raw mut` 与 `ub_checks` 运行期前置检查

为消除「取未初始化或 packed 字段裸指针被迫先造中间引用」的死结，标准库经三步演进：Rust 1.51（2021 年 3 月）稳定 `ptr::addr_of!` / `addr_of_mut!` [[13]](https://releases.rs/docs/1.51.0/)；Rust 1.69（2023 年 4 月）将对 packed 非对齐字段取引用（1.53 警告、1.62 默认拒绝）升为不可屏蔽的硬错误 `E0793` [[14]](https://releases.rs/docs/1.69.0/)；Rust 1.82（2024 年 10 月）稳定原生语法 `&raw const` / `&raw mut`（RFC 2582），并令对 `static mut` 和 `extern static` 取裸指针脱离 `unsafe` 块 [[17]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)：

```rust
// Rust 1.82+ 原生 &raw 语法处理 packed 字段与 static mut
#[repr(C, packed)]
struct WireFrame { tag: u8, seq: u32 } // seq 位于偏移 1 B（非对齐）

static mut COUNTER: u64 = 0;

fn read_wire_seq(frame: &WireFrame) -> u32 {
    let _counter_ptr: *mut u64 = &raw mut COUNTER;  // Rust 1.82 起安全
    let seq_ptr: *const u32 = &raw const frame.seq; // 不构中间 &u32，规避 E0793
    unsafe { seq_ptr.read_unaligned() }
}
```

运行期护栏于 Rust 1.78（2024 年 5 月）补齐：`library/core/src/ub_checks.rs` 的 `assert_unsafe_precondition!` 借助 `#[rustc_preserve_ub_checks]` 与 `#[rustc_no_mir_inline]` 将条件求值推迟到用户 crate 代码生成阶段 [[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ub_checks.rs)[[16]](https://blog.rust-lang.org/2024/05/02/Rust-1.78.0/)。在 Debug 与 `cargo test` 下，向 `ptr::copy`、`ptr::write_bytes`、`ptr::read` 或 `slice::from_raw_parts` 传入空指针、非对齐地址或超 `isize::MAX` 长度会立刻触发非展开 panic 中止；Release 构建则折叠为 `false` 零开销（压测期可用 Nightly `-Z ub-checks=yes` 开启）。

---

## 第 2 章 · 内存布局与 `#[repr(...)]`：字段重排、填充、Niche 与 ABI 契约

默认 `#[repr(Rust)]` 把布局权交给编译器换取密度；跨越单次编译边界（FFI、共享内存、磁盘、网络、MMIO）则需显式 `#[repr(...)]` 锁定契约。

### 2.1 `#[repr(Rust)]` 与 `#[repr(C)]` 的精确算术与字段重排

Rust Reference 规定两项不变量：对齐必为 2 的幂（1 至 $`2^{29}`$ B），大小必为对齐的整数倍（0 视作任意对齐倍数），确保 `[T; N]` 第 $`i`$ 项偏移恒为 $`i \times \text{size\_of}::<T>()`$ [[4]](https://doc.rust-lang.org/reference/type-layout.html)。

- **`#[repr(C)]`**：严格按声明顺序排布。从偏移 $`o = 0`$ 起，每字段先将 $`o`$ 向上取整至该字段对齐，再累加字段大小；总对齐取最大字段对齐 $`A_{\max}`$（空结构体为 1），总大小向上取整至 $`A_{\max}`$。
- **`#[repr(Rust)]`**：仅保证字段对齐、总对齐不小于最大字段对齐且字段不重叠，不保证声明顺序与跨版本一致 [[1]](https://doc.rust-lang.org/nomicon/repr-rust.html)[[4]](https://doc.rust-lang.org/reference/type-layout.html)；当前 `rustc` 按对齐降序、同对齐按尺寸降序重排压缩空洞。

以 64 位目标纯载荷 12 B 的 `PacketMeta { tag: u8, id: u64, flags: u16, active: bool }` 为例，`calc/19.py` 精确复算五种表示（1,000,000 实例与 64 B L1 缓存行密度）：

| 表示属性 | 大小 | 对齐 | 填充字节（占比） | 字段偏移分布（字节区间） | 1,000,000 实例 | 每 64 B 缓存行 |
|---|---:|---:|---:|---|---:|---:|
| `#[repr(C)]` | 24 B | 8 B | 12 B（50.0%） | `tag@0..1`, `id@8..16`, `flags@16..18`, `active@18..19` | 22.9 MiB | 2.67 个 |
| `#[repr(Rust)]` | 16 B | 8 B | 4 B（25.0%） | `id@0..8`, `flags@8..10`, `tag@10..11`, `active@11..12` | 15.3 MiB | 4.00 个 |
| `#[repr(C, packed)]` | 12 B | 1 B | 0 B（0.0%） | `tag@0..1`, `id@1..9`, `flags@9..11`, `active@11..12` | 11.4 MiB | 5.33 个 |
| `#[repr(C, packed(2))]` | 14 B | 2 B | 2 B（14.3%） | `tag@0..1`, `id@2..10`, `flags@10..12`, `active@12..13` | 13.4 MiB | 4.57 个 |
| `#[repr(C, align(64))]` | 64 B | 64 B | 52 B（81.2%） | `tag@0..1`, `id@8..16`, `flags@16..18`, `active@18..19` | 61.0 MiB | 1.00 个 |

把 `u8` 写在 `u64` 前的 `#[repr(C)]` 浪费 50.0% 内存，手动按对齐降序声明即可同时保留 C ABI 与 16 B 体积；`#[repr(C, align(64))]` 则以 52 B（81.2%）填充换取独立缓存行消除多核伪共享（对照 `mpmc/array.rs` `CachePadded`，见 [RS-13](./13-send-sync-mutex-channel.md)）。无实例求字段偏移自 Rust 1.77（2024 年 3 月）起统一走 `core::mem::offset_of!(PacketMeta, flags)` [[15]](https://blog.rust-lang.org/2024/03/21/Rust-1.77.0/)，彻底取代悬垂指针相减的旧宏。

![同一结构体四种 repr 字节剖面：填充占比从 0% 到 81.2%](assets/19-unsafe-pointer-layout/fig-04.svg)

### 2.2 `#[repr(transparent)]`、`#[repr(packed)]` 与 `#[repr(align(N))]` 的陷阱与边界

三个修饰符各有硬约束 [[2]](https://doc.rust-lang.org/nomicon/other-reprs.html)[[4]](https://doc.rust-lang.org/reference/type-layout.html)：

- **`#[repr(transparent)]` 透传调用 ABI**：仅允许最多 1 个非 ZST/非 1 对齐字段外加任意 ZST（如 `PhantomData<T>`），保证与内部字段布局及函数调用寄存器 ABI 完全一致。单字段 `#[repr(C)] struct Wrap(f32)` 在部分目标上会按结构体而非浮点寄存器传参，只有 `#[repr(transparent)]` 可无损替代原标量（`NonNull`、`MaybeUninit`、`UnsafeCell` 皆用它）。
- **裸 `#[repr(packed)]` 等价 `#[repr(Rust, packed(1))]`**：`packed(k)` 仅把字段有效对齐压到 `min(field.align, k)`，不开启 C 顺序。Rust 1.80 合并 PR `#125360` 对裸 `#[repr(packed)]` 放开随机重排 [[24]](https://github.com/rust-lang/rust/pull/125360)。按 `calc/19.py` 复算，线协议字节 `[0x7f, 0x04, 0x03, 0x02, 0x01]` 在 `#[repr(C, packed)]` 下对应 `tag = 0x7f` 与小端 `seq = 0x01020304`（16,909,060）；若裸 `#[repr(packed)]` 被重排成 `(seq, tag)`，总大小仍为 5 B，`seq` 却被错读为 `0x0203047f`（33,752,191），`tag` 变成 `0x01`（见第 5.1 节 `zerovec` 事故）。对接字节格式一律显式写 `#[repr(C, packed)]`。
- **`packed` 禁取引用且与 `align` 互斥**：`align(N)` 与 `packed(k)` 不可共存，`packed` 结构体也不得传递包含 `align(N)` 字段。对 `PacketMeta` 的 `#[repr(C, packed)]`，`id@1` 与 `flags@9` 违背自然对齐，取引用直接触发 Rust 1.69+ `E0793` [[14]](https://releases.rs/docs/1.69.0/)；仅能按值拷贝或经 `&raw const` 调 `read_unaligned()`。

### 2.3 枚举判别式布局、Niche 优化与 Xous / Patina 工程实践

含字段枚举在 `#[repr(C)]`、`#[repr(C, u8)]` 与 `#[repr(u8)]` 下排布迥异 [[4]](https://doc.rust-lang.org/reference/type-layout.html)：`#[repr(C)]` 为 `{ tag: c_int, payload: union }`；`#[repr(C, u8)]` 仅将外层 tag 改为 `u8`，payload 仍按最大变体对齐；`#[repr(u8)]` 则是 `union { Variant(u8, ...) }`，每个变体把 `u8` tag 放在各自偏移 0，从而复用变体头部的对齐空洞。`calc/19.py` 对 `enum Msg { Empty, Small(u8), Pair(u32, u64) }` 与 Rust Reference `EnumX { Variant0(u8), Variant1 }`（LP64，`c_int = 4 B`）复算如下：

| 枚举类型与表示 | 大小 | 对齐 | 布局拆解 |
|---|---:|---:|---|
| `Msg` `#[repr(C)]` | 24 B | 8 B | 4 B `c_int` tag + 4 B 填充 + 16 B payload union |
| `Msg` `#[repr(C, u8)]` | 24 B | 8 B | 1 B `u8` tag + 7 B 填充 + 16 B payload union |
| `Msg` `#[repr(u8)]` | 16 B | 8 B | `Pair` 为 `{ tag@0(1B), pad(3B), u32@4(4B), u64@8(8B) }`，省 8 B（-33.3%） |
| `EnumX` `#[repr(C)]` / `#[repr(C, u8)]` / `#[repr(C, u16)]` | 8 / 2 / 4 B | 4 / 1 / 2 B | 4 B + 1 B + 3 B 填充 / 1 B + 1 B / 2 B + 1 B + 1 B 填充 |

默认 `#[repr(Rust)]` 更借非法位模式（niche）消除独立 tag：`NonNull`/`&T`/`fn()`/`NonZero` 用 0 作 niche 使 `Option` 保持 8 B（`Option<Option<&T>>` 耗尽后涨至 16 B）；`bool` 有 254 个未用字节态（`0x02..=0xFF`）使 `Option<bool>` 仅 1 B；`char` 在 1,112,064 个合法 Unicode 标量外有 4,293,855,232 个 niche 模式使 `Option<char>` 仅 4 B。

两套公开系统级工程印证了布局与硬件边界的精确配合：

1. **Xous 微内核 5 字寄存器消息 ABI**：`betrusted-io/xous-core` 的 `xous-rs/src/definitions/messages/mod.rs` 将跨进程页借用消息 `MemoryMessage` 声明为 `#[repr(C)]`，包含 `id: usize`、`buf: { NonZeroUsize, NonZeroUsize }`、`offset: Option<NonZeroUsize>` 与 `valid: Option<NonZeroUsize>` [[29]](https://github.com/betrusted-io/xous-core/blob/main/xous-rs/src/definitions/messages/mod.rs)。凭借 `NonZeroUsize` 的 0 值 niche，两个 `Option` 各占 1 字，整条消息精确压成 5 个 `usize`（RV32 为 20 B，64 位为 40 B），直映 5 个 RISC-V 系统调用寄存器；若无 niche 退回 `Option<usize>` 将膨胀至 7 字（RV32 为 28 B，64 位为 56 B，多耗 28.6% 字宽）。
2. **Microsoft Project Mu 演进至 Patina（纯 Rust UEFI）的 MMIO 隔离**：`OpenDevicePartnership/patina` 用 `#[repr(C)]` 与 `BinaryGuid` 对齐 C DXE/PI 协议布局，同时在 `sdk/patina/src/lib.rs` 将全部硬件寄存器访问收口至重导出的 `patina::mmio`（`safe-mmio`） [[30]](https://github.com/OpenDevicePartnership/patina/blob/main/sdk/patina/src/lib.rs)。把 MMIO 强转为普通 `&mut` 会让编译器合并读写并假定无外设异步修改，统一经显式 volatile 封装方能守住硬件时序与 Rust 抽象机契约。

![枚举判别式与 Niche 压缩：repr(u8) 与 Xous 五字 ABI](assets/19-unsafe-pointer-layout/fig-05.svg)

---

## 第 3 章 · `MaybeUninit<T>` 与未初始化内存：从废弃的 `mem::uninitialized` 到逐字段初始化

新分配的栈帧与堆块初始均为未初始化态；不同于 C 对未初始化 `unsigned char` 的宽容，Rust 抽象机对未初始化字节实施零容忍规则。

### 3.1 为什么未初始化字节连 `u8` / `i32` 都是即刻 UB

在 Rust 与 LLVM IR 中，每个字节除 `0x00..=0xFF` 外还存在第 257 种状态 `uninit`（对应 `undef`/`poison`） [[3]](https://doc.rust-lang.org/nomicon/uninitialized.html)[[6]](https://doc.rust-lang.org/reference/behavior-considered-undefined.html)。`uninit` 没有固定取值：优化器合法地假设对同一未初始化整数的两次读取返回不同值，从而令依赖分支同时为真与假。故整数、浮点与裸指针都不可源自未初始化内存；对 `bool`、`&T` 或枚举，只要「产出」未初始化值即立刻 UB，即便从未读取。

Rust 1.0 遗留的 `mem::uninitialized::<T>()` 直接返回名义已初始化的 `T`，本质上不可安全使用。Rust 1.36（2019 年 7 月）稳定 `MaybeUninit<T>` [[12]](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)，Rust 1.39 废弃 `mem::uninitialized()`。在 Rust 1.91.1 `library/core/src/mem/mod.rs` 中，其实现仍留有两道遗留缓解 [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/mod.rs)：

```rust
// library/core/src/mem/mod.rs (Rust 1.91.1 节选)
#[deprecated(since = "1.39.0", note = "use `mem::MaybeUninit` instead")]
pub unsafe fn uninitialized<T>() -> T {
    unsafe {
        intrinsics::assert_mem_uninitialized_valid::<T>();
        let mut val = MaybeUninit::<T>::uninit();
        if !cfg!(any(miri, sanitize = "memory")) {
            val.as_mut_ptr().write_bytes(0x01, 1); // 缓解旧代码，Miri/MSan 下刻意关闭
        }
        val.assume_init()
    }
}
```

填充 `0x01`（而非 `0x00`）可临时避开 `bool` 与非空指针零值崩溃，却引入额外 `memset` 开销，且在 Miri/MSan 下关闭以暴露真实 UB；`assert_mem_uninitialized_valid` 与 `mem::zeroed`（Rust 1.75 起 `const`）调用的 `assert_zero_valid` 会在单态化后对确定非法的 `T`（如 `&T`、`bool`、`NonNull`）直接编译为运行期 panic。编译器内部另含不稳定开关 `-Z strict-init-checks` 用于扩大 panic 检查面，但面向工程代码的根治方案始终是彻底淘汰 `mem::uninitialized()`，并只在确认全零合法时用 `MaybeUninit::zeroed()`。

### 3.2 `MaybeUninit<T>` 源码解剖：`#[repr(transparent)]` 与 `union` + `ManuallyDrop`

`library/core/src/mem/maybe_uninit.rs`（Rust 1.91.1）中 `MaybeUninit<T>` 的定义仅四行 [[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/maybe_uninit.rs)：

```rust
// library/core/src/mem/maybe_uninit.rs (Rust 1.91.1)
#[stable(feature = "maybe_uninit", since = "1.36.0")]
#[lang = "maybe_uninit"]
#[derive(Copy)]
#[repr(transparent)]
#[rustc_pub_transparent]
pub union MaybeUninit<T> {
    uninit: (),
    value: ManuallyDrop<T>,
}
```

三处设计环环相扣：`uninit: ()` 使联合体包含零大小字段，按 Rust Reference 令全部字节态（含 `uninit`）都合法 [[6]](https://doc.rust-lang.org/reference/behavior-considered-undefined.html)；`ManuallyDrop<T>` 允许装入需析构的 `T` 且离开作用域绝不隐式 `Drop`；`#[repr(transparent)]` 保证与 `T` 布局、对齐、ABI 完全等价。方法演进上，`new`/`uninit`/`zeroed`/`assume_init` 于 Rust 1.36 稳定，`assume_init_ref`/`mut` 于 Rust 1.55 稳定，`assume_init_read`/`drop` 于 Rust 1.60 稳定，`zeroed` 与 `assume_init_mut` 分别在 Rust 1.75、1.84 进入 `const`；在 Rust 1.91.1 中 `array_assume_init`（`#96097`）与 `as_bytes`（`#93092`）仍属 Nightly。

![MaybeUninit 生命周期状态机与未初始化 UB 红线](assets/19-unsafe-pointer-layout/fig-06.svg)

### 3.3 数组、结构体与 I/O 缓冲区的安全初始化范式及 Panic 泄漏边界

落地 `MaybeUninit<T>` 需守住四条实操边界 [[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/maybe_uninit.rs)：

1. **逐字段初始化用 `&raw mut` + `.write()`**：切勿调用 `assume_init_mut()`（提前构造未初始化 `&mut T` 即 UB）或直接 `(*ptr).field = val`（会先析构未初始化旧值）。在 Rust 1.82+ 中用 `&raw mut (*ptr).field` 写入：

```rust
use core::mem::MaybeUninit;

struct Entry { name: String, scores: Vec<u32> }

fn build_entry() -> Entry {
    let mut slot = MaybeUninit::<Entry>::uninit();
    let ptr = slot.as_mut_ptr();
    unsafe {
        (&raw mut (*ptr).name).write(String::from("node-1"));
        (&raw mut (*ptr).scores).write(vec![10, 20]); // 若 panic，前字段不自动 Drop
        slot.assume_init()
    }
}
```

2. **大数组初始化配 Drop Guard**：Rust 1.79 起可用 `[const { MaybeUninit::uninit() }; 1024]` 为非 `Copy` 类型建未初始化数组。若循环中途可能 panic，栈上挂一个记录已初始化前缀长度 `init` 的 `DropGuard` 在析构时对 `0..init` 调 `assume_init_drop()`，全部写完后 `mem::forget(guard)` 即可避免泄漏。
3. **禁止将未初始化缓冲强转 `&mut [u8]` 传给 `io::Read`**：构造 `&mut [u8]` 指向未初始化字节本身即是 UB，且恶意 `Read` 可合法读取该切片（`marc` `RUSTSEC-2021-0014` 见 [RS-05](./05-vec-string-slice-memory.md)）。在标准库 `BorrowedBuf`（Nightly `#78485`）稳定前，网络框架（如 `tokio::io::ReadBuf`）通过包装 `&mut [MaybeUninit<u8>]` 与已初始化水位解决此问题。
4. **省去冗余清零的带宽收益**：按 `calc/19.py` 算例，100,000 req/s 下每次申请并清零 64 KiB（65,536 B）读缓冲，会制造 $`65{,}536 \times 100{,}000 = 6{,}553{,}600{,}000\ \text{B/s} \approx 6.1\ \text{GiB/s}`$ 的纯写内存流量——在 40 GiB/s DRAM 带宽下耗掉 15.3%，随即被 `read()`/`recv()` 覆盖；改用 `MaybeUninit<u8>` 池化缓冲可将预写降至 0 B/s。

---

## 第 4 章 · `union`、`transmute` 与 UB 规则体系：共享存储的红线与零拷贝替代

把同一段存储按多种类型解释时，开发者在 `union`、`mem::transmute` 与编译期安全零拷贝库之间取舍，成败全看是否触碰抽象机四维红线。

### 4.1 `union` 的内存语义、字段约束与借用检查特例

Rust `union` 与带标签 `enum` 存在五项关键差别 [[5]](https://doc.rust-lang.org/reference/items/unions.html)：

1. **字段白名单**：仅允许 `Copy` 类型、任意引用、`ManuallyDrop<T>` 及仅含它们的元组/数组，避免编译器猜测析构分支；自定义 `Drop` 需外置标签判断。
2. **无「活跃字段」概念**：写任意字段在安全代码下合法（纯字节覆写、不析构旧值），但所有读取与模式匹配皆为 `unsafe`，按目标字段类型直接解释存储位模式，非法位模式（如读 `3u8` 为 `bool`）即 UB。
3. **布局与尾填充**：`#[repr(C)]` `union` 保证全部字段偏移 0，大小为最大字段向上取整至最大对齐。按 `calc/19.py` 复算 Rust Reference 的 `#[repr(C)] union SizeRoundedUp { a: u32, b: [u16; 3] }`：最大字段 6 B、最大对齐 4 B，取整后总占 8 B（含 2 B 尾填充）。裸 `#[repr(Rust)]` 联合体不保证字段偏移为 0，不可用于位重解释。
4. **模式匹配子模式求值顺序未定义**：单条 `match` 分支同时匹配外层 `tag` 与 `union` 字段时，编译器可能先读未匹配的 `union` 字段触发 UB；应先 `match v.tag`，进分支后再在 `unsafe` 内读对应字段。
5. **整块借用锁定与 `ManuallyDrop<Box<T>>` 陷阱**：借用任一字段即借用整个 `union`。另据 Rust 1.91.1 `library/core/src/mem/manually_drop.rs`（`UCG#245` / RFC 3336 `MaybeDangling`），对 `ManuallyDrop<Box<T>>` 调用 `ManuallyDrop::drop` 释放堆块后再按值移动，会因继承 `Box` 非悬垂契约触发 UB，该场景需改用 `MaybeUninit<Box<T>>`。

### 4.2 `mem::transmute`、`transmute_copy` 与 Rust UB 四维有效性契约

`mem::transmute::<Src, Dst>` 编译期仅查 `size_of::<Src>() == size_of::<Dst>()`；`mem::transmute_copy::<Src, Dst>(&src)`（Rust 1.74 起 `const`）放宽至 `size_of::<Src>() >= size_of::<Dst>()`，在 `library/core/src/mem/mod.rs`（Rust 1.91.1）内按 `align_of::<Dst>() > align_of::<Src>()` 分流调用 `ptr::read_unaligned` 或 `ptr::read` [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/mod.rs)。

依 Rust Reference《Behavior considered undefined》（Rust 1.91.1） [[6]](https://doc.rust-lang.org/reference/behavior-considered-undefined.html)，全部指针与布局操作同受四维约束：

| 约束维度 | 核心不变量（Rust 1.91.1 Reference） | 典型越界写法 |
|---|---|---|
| 值有效性（Validity） | `bool` 仅 0/1；`char` 非代理且 ≤ `0x10FFFF`；`!` 不可存在；`NonNull`/`NonZero` 守值域；宽指针 vtable 与切片总大小 ≤ `isize::MAX` | `transmute::<u8, bool>(2)`；伪造 vtable 或将任意整数转 `enum` |
| 初始化与填充（Init & Padding） | 标量、整数与 `&[u8]` 字节均须初始化；复合类型填充字节恒为 `uninit` | `transmute::<&Struct, &[u8; N]>` 读入填充字节（`diesel` `RUSTSEC-2026-0134`） |
| 对齐与边界（Align & Bounds） | 引用与 `Box` 对齐且非悬垂；基于非对齐指针的 place 读写即 UB（哪怕读 `u8` 字段）；`ptr::offset` 不越分配 | `&[u8]` 强转 `&u64` 未校 8 B 对齐；解引用非对齐 `*const S` 读其 `u8` 字段 |
| 来源与别名（Provenance & Alias） | `&T` 存续期禁写（`UnsafeCell` 外）；`&mut`/`Box` 独占；`const` 求值中整数禁带指针来源、指针字节禁打乱 | 整转丢失来源后解引用；经 `&T` 转 `*mut T` 写入；双 `&mut` 重叠 |

结构体填充字节的特殊性最常被低估：即便全部字段都已赋值，间隙与尾部填充字节仍是 `uninit`（按值传递甚至不保留曾写过的零字节），将其视图化为 `&[u8]` 属于即刻 UB。

![Rust 抽象机 UB 四维约束圈与高频叠加故障区](assets/19-unsafe-pointer-layout/fig-07.svg)

### 4.3 工程替代矩阵：何时用 `bytemuck`/`zerocopy`，何处保留 `union`/`MaybeUninit`

- **纯值字节重解释（包头、磁盘页、GPU 缓冲）**：首选 `bytemuck`（`Pod`/`Zeroable`）或 `zerocopy`（`FromBytes`/`IntoBytes`），由 derive 宏在编译期强制校验 `#[repr(C)]`/`transparent`、零填充与全位合法；有填充时显式补 `_pad: [u8; K]` 或逐字段走 `to_le_bytes()`/`from_le_bytes()`。
- **跨进程零拷贝序列化**：首选 `rkyv`（Xous `xous-ipc` 模式），在校验层拦越界偏移与非法对齐。
- **硬件寄存器与 C 联合体**：MMIO 统一走 `safe-mmio`（Patina 模式）或 `volatile` 封装；C 联合体用 `#[repr(C)] union` 加外置显式标签。
- **延迟缓冲与指针打标**：大数组与 C 出参保留 `MaybeUninit<T>` + `&raw mut` + DropGuard；低位打标统一用 Rust 1.84+ `addr()`/`with_addr()`/`map_addr()`。

![底层布局重解释与未初始化缓冲选型三问](assets/19-unsafe-pointer-layout/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：从 `#[repr(packed)]` 重排到填充强转与未初始化崩溃

布局与未初始化缺陷往往在单测下静默潜伏，直到升级编译器或切换 Release 优化等级才骤然引爆。

### 5.1 【公开事故】`zerovec` 与 `zerovec-derive` 误用裸 `#[repr(packed)]` 遭 Rust 1.80 字段重排击穿（2024-07）

- **时间与症状**：2024 年 7 月 1 日上报、7 月 8 日发布 `RUSTSEC-2024-0347`（`GHSA-xrv3-jmcp-374j`，`zerovec`，`memory-corruption`）及伴生 `RUSTSEC-2024-0346`（`zerovec-derive`） [[23]](https://rustsec.org/advisories/RUSTSEC-2024-0347.html)。Unicode ICU4X 的 `zerovec`（`< 0.9.7`、`0.10.0–0.10.3`）在 Rust `1.80.0-beta` 下出现非法内存访问，编译全程无任何报错。
- **根因**：受影响版本为无对齐元素（`ULE`）结构体仅标注 `#[repr(packed)]`，`unsafe` 代码假设字段维持声明顺序。裸 `#[repr(packed)]` 实为 `#[repr(Rust, packed)]`，Rust 1.80 合入 PR `#125360` 放开字段重排后，字节布局与指针偏移随即错位 [[24]](https://github.com/rust-lang/rust/pull/125360)。
- **处置**：上游发布 `zerovec 0.9.7`、`0.10.4` 及 `zerovec-derive 0.9.7`、`0.10.3`，统一改用 `#[repr(C, packed)]`；Clippy 随后新增 `clippy::repr_packed_without_abi` 拦截裸 `#[repr(packed)]`。
- **遗留与教训**：`#[repr(Rust)]` 的当前排布绝非契约，含 `unsafe` 布局假设的 crate 需在 CI 跑 `-Z randomize-layout` 提前暴露隐式顺序依赖。

### 5.2 【公开事故】`hyper` HTTP/1 解析器与 `simd-json-derive` 的未初始化内存误用（2022-05 / 2023-10）

- **时间与症状**：2022 年 5 月 10 日发布 `RUSTSEC-2022-0022`（`GHSA-f67m-9j94-qv9j`），披露 `hyper < 0.14.12` HTTP/1 解析器构造非法未初始化值 [[25]](https://rustsec.org/advisories/RUSTSEC-2022-0022.html)。2023 年 10 月 14 日上报、2024 年 11 月 10 日发布 `RUSTSEC-2023-0087`（`GHSA-pqpw-89w5-82v5`），披露 `simd-json-derive < 0.12.0` 过程宏在 Release 二进制中引发非法内存访问与崩溃 panic [[26]](https://rustsec.org/advisories/RUSTSEC-2023-0087.html)。
- **根因**：`hyper` 曾调 `mem::uninitialized()` 构造含非空引用的 `httparse::Header`；`simd-json-derive` 虽换用 `MaybeUninit`，却在用 `ptr::write` 写字段前先调 `MaybeUninit::uninit().assume_init()`，等价退回 `mem::uninitialized()`，遭 Release 优化器击穿。
- **处置**：`hyper` 经 PR `#2545` 在 `0.14.12` 迁至正规 `MaybeUninit`；`simd-json-derive` 在 `0.12.0` 移除错误宏生成逻辑。
- **遗留与教训**：机械把 `mem::uninitialized()` 替换成 `MaybeUninit::uninit().assume_init()` 毫无安全收益；过程宏生成的 `unsafe` 代码同样需接受 Miri 验证。

### 5.3 【公开事故】`diesel` MySQL 序列化暴露填充字节与 `abomonation` 零拷贝强转缺陷（2021-10 / 2026-04）

- **时间与症状**：2026 年 4 月 24 日上报、5 月 13 日发布 `RUSTSEC-2026-0134`（伴随 `RUSTSEC-2026-0135`），披露 `diesel < 2.3.8` MySQL 后端序列化时间类型暴露填充字节，SQLite `debug_query` 另存 `#[repr(Rust)]` 非法 `transmute` [[27]](https://rustsec.org/advisories/RUSTSEC-2026-0134.html)。2021 年 10 月 17 日发布的 `RUSTSEC-2021-0120`（`CVE-2021-45708`）则将 `abomonation` 判定为整体不健全（无修复版），全套测试在 Miri 下零通过 [[28]](https://rustsec.org/advisories/RUSTSEC-2021-0120.html)。
- **根因**：`diesel` 用 `#[repr(C)]` 复刻 `MYSQL_TIME` 并赋值后直接强转为字节数组。按 `calc/19.py` 对典型 LP64 `CTimeReprC`（40 B）复算，偏移 `33..36` 存在 3 B（7.5%）未初始化内部填充，强转读入即 UB。`abomonation` 则把 `&T` 与 `&[u8]` 双向 `transmute`，同时破坏对齐、假设 `#[repr(Rust)]` 稳定、泄露填充字节并暴露指针地址削弱 ASLR。
- **处置**：`diesel` 经 PR `#5042` 发布 `2.3.8` 修复两项缺陷；生态弃用 `abomonation` 并迁至 `rkyv`/`zerocopy`。
- **遗留与教训**：`#[repr(C)]` 仅保证顺序稳定而不消除填充，含填充结构体直转 `&[u8]` 必然触发 UB 与信息泄露。

![四类底层布局与未初始化公开事故的检出矩阵](assets/19-unsafe-pointer-layout/fig-09.svg)

### 5.4 【示意】高频网关 200 万连接描述符误用 `#[repr(C)]` 与 `#[repr(align(64))]` 的内存放大推演

以下为按机制构造的示意场景，数字为算例（由 `calc/19.py` 复算）。

某四层代理常驻 2,000,000 个连接描述符 `ConnDesc { state: u8, conn_id: u64, port: u16, flags: u8, seq: u32 }`（纯载荷 16 B）：

1. **`#[repr(Rust)]` 零填充基线**：编译器重排为 `conn_id@0..8`、`seq@8..12`、`port@12..14`、`state@14..15`、`flags@15..16`，总大小 16 B（填充 0 B，0.0%），2,000,000 实例仅占 30.5 MiB。
2. **未手排的 `#[repr(C)]` 膨胀**：按原顺序加 `#[repr(C)]` 后，插入 7 B + 1 B 填充涨至 24 B（填充 8 B，33.3%），2,000,000 实例升至 45.8 MiB，平白多耗 15.3 MiB（占总体积 33.3%）。
3. **误给冷结构整表加 `#[repr(C, align(64))]`**：单对象填充达 48 B（75.0%），2,000,000 实例增至 122.1 MiB（基线 4.0×），L3 缓存密度大降。

收敛做法是仅在真正跨 FFI 边界使用按对齐降序手排的 16 B `#[repr(C)]` 结构，并将热写原子计数拆至独立对齐数组。

---

## 第 6 章 · Runbook：不安全指针、布局契约与未初始化内存排障清单

- [ ] **阻断依赖树中的布局、未初始化与强转漏洞**：CI 核查 `zerovec`（`>= 0.9.7` 或 `>= 0.10.4`）、`hyper`（`>= 0.14.12`）、`simd-json-derive`（`>= 0.12.0`）、`diesel`（`>= 2.3.8`）并禁止 `abomonation`，高危与不健全 `RUSTSEC` 阈值 = 0。命令：`cargo audit --deny warnings --deny unsound`。事故：`zerovec` [[23]](https://rustsec.org/advisories/RUSTSEC-2024-0347.html)、`diesel` [[27]](https://rustsec.org/advisories/RUSTSEC-2026-0134.html)、`abomonation` [[28]](https://rustsec.org/advisories/RUSTSEC-2021-0120.html)。
- [ ] **清零裸 `#[repr(packed)]` 并开启 Clippy ABI 门禁**：全仓 `repr(packed)` 按需改为 `#[repr(C, packed)]`，裸 `#[repr(packed)]` 告警阈值 = 0。命令：`cargo clippy --all-targets -- -D clippy::repr_packed_without_abi && rg -n "repr\(packed" src/`。事故：`zerovec` [[23]](https://rustsec.org/advisories/RUSTSEC-2024-0347.html)。
- [ ] **夜间 CI 开启 `-Z randomize-layout` 暴露隐式字段顺序假设**：含 `unsafe` 布局转换的 crate 跑随机布局全测，失败用例阈值 = 0。命令：`RUSTFLAGS="-Z randomize-layout" cargo +nightly test`。机制：第 2.1 / 5.1 节 [[24]](https://github.com/rust-lang/rust/pull/125360)。
- [ ] **用 Miri 双模型（Stacked & Tree Borrows）验证 `unsafe` 路径**：底层容器、裸指针与 `MaybeUninit` 常态化跑 Miri，检出任意 UB（阈值 = 0）即拦截。命令：`cargo +nightly miri test && MIRIFLAGS="-Zmiri-tree-borrows" cargo +nightly miri test`。机制：第 1.2 节 [[21]](https://plv.mpi-sws.org/rustbelt/stacked-borrows/)[[22]](https://plf.inf.ethz.ch/research/pldi25-tree-borrows.html)。
- [ ] **清退 `mem::uninitialized` 并审计 `assume_init` 前置写入**：全仓禁用 `mem::uninitialized()`（阈值 = 0），核查每处 `assume_init()` 前已完成全字段 `ptr::write`。命令：`rg -n "mem::uninitialized|assume_init" src/`。事故：`hyper` [[25]](https://rustsec.org/advisories/RUSTSEC-2022-0022.html)、`simd-json-derive` [[26]](https://rustsec.org/advisories/RUSTSEC-2023-0087.html)。
- [ ] **审计 `mem::transmute` 与 `&Struct` → `&[u8]` 强转**：纯值字节重解释换 `bytemuck`/`zerocopy`，含填充 `#[repr(C)]` 直转 `&[u8]` 阈值 = 0。命令：`rg -n "transmute|from_raw_parts" src/ && cargo clippy -- -D clippy::transmute_ptr_to_ref -D clippy::cast_ptr_alignment`。事故：`diesel` [[27]](https://rustsec.org/advisories/RUSTSEC-2026-0134.html)、`abomonation` [[28]](https://rustsec.org/advisories/RUSTSEC-2021-0120.html)。
- [ ] **迁离 `ptr as usize as *mut` 往返强转，采用 Strict Provenance**：Rust 1.84+ 开启 `fuzzy_provenance_casts` 与 `lossy_provenance_casts`（阈值 = 0），低位打标改用 `addr()`/`with_addr()`/`map_addr()`。命令：`rg -n "as usize|as \*const|as \*mut" src/`。机制：第 1.2 节 [[18]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)。
- [ ] **保留 Debug 与压测构建的 `ub_checks` 前置断言**：确认测试开启 `debug-assertions`，Release 压测加 `-Z ub-checks=yes` 捕获空指针、非对齐与越界违约（阈值 = 0）。命令：`cargo test && RUSTFLAGS="-Z ub-checks=yes" cargo +nightly test --release`。机制：第 1.3 节 [[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ub_checks.rs)[[16]](https://blog.rust-lang.org/2024/05/02/Rust-1.78.0/)。
- [ ] **导出热路径类型尺寸与填充率，设定体积静态断言**：百万级常驻结构填充占比 > 25.0% 或增长超 1 机器字即重构，并用 `const` 断言锁死尺寸。命令：`RUSTFLAGS="-Z print-type-sizes" cargo +nightly build --release | head -n 80`；本地复算：`python3 calc/19.py`。
- [ ] **用 `mem::offset_of!` 与 `&raw` 取代老旧手写偏移宏**：排查 `(0 as *const T)` 减法算偏移，统一迁至 Rust 1.77+ `offset_of!` 与 Rust 1.82+ `&raw`（残留阈值 = 0）。命令：`rg -n "addr_of!|addr_of_mut!|as \*const .* as usize" src/`。机制：第 1.3 / 2.1 节 [[15]](https://blog.rust-lang.org/2024/03/21/Rust-1.77.0/)[[17]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)。
- [ ] **审查 `union` 模式匹配与 `ManuallyDrop` 移动路径**：跨字段解释联合体须带 `#[repr(C)]`，`match` 先判 tag 再读字段，禁止移动已 `ManuallyDrop::drop` 的 `Box`（违规阈值 = 0）。命令：`rg -n "\bunion\b|ManuallyDrop::drop" src/`。机制：第 4.1 节 [[5]](https://doc.rust-lang.org/reference/items/unions.html)。
- [ ] **隔离 MMIO 硬件寄存器，杜绝普通 `&mut` 指向物理地址**：硬件地址读写统一经 `safe-mmio` 或 `read_volatile`/`write_volatile` 封装（裸 `&mut` 指向物理地址阈值 = 0）。命令：`rg -n "with_exposed_provenance|read_volatile|write_volatile" src/`。实践对照：Patina [[30]](https://github.com/OpenDevicePartnership/patina/blob/main/sdk/patina/src/lib.rs)。

---

## 延伸阅读

本书相邻篇目：

- [RS-02｜所有权与借用｜生命周期、亚型与 variance 的编译期推理](./02-lifetimes-variance.md)：`NonNull<T>` 协变性与 `PhantomData` 不变约束。
- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：`ManuallyDrop<T>`、`drop_in_place` 与展开期双释放防御。
- [RS-05｜类型与容器｜Vec、String、slice、str 的内存长相与增长策略](./05-vec-string-slice-memory.md)：`Vec::set_len` 暴露未初始化内存及 `NonNull::dangling()`。
- [RS-15｜并发与同步｜Cell、RefCell、UnsafeCell 与内部可变性](./15-cell-unsafe-cell-interior-mut.md) 与 [RS-18｜内存与不安全｜Box、Rc、Arc、Weak 与 COW](./18-box-rc-arc-weak.md)：`UnsafeCell` 与 `Unique<T>` 实现。
- [RS-20｜编译器与规格｜MIR、borrow checker 与 Polonius](./20-mir-borrow-checker.md)：MIR 别名分析与 GhostCell 静态权限模型。

兄弟书相关篇目：

- [Go 源码长卷 · GS-05 数组、切片、字符串](https://zyaochen.github.io/go-source-scroll/05-array-slice-string/) 与 [GS-07 interface 与 reflect](https://zyaochen.github.io/go-source-scroll/07-interface-reflect/)：对照 Go `unsafe.Pointer` 规则与接口双字布局。
- [SRE-System · 01 CPU 缓存硬件](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/) 与 [06 NUMA、PCIe 与 IOMMU](https://zyaochen.github.io/sre-system/06-numa-pcie-iommu/)：缓存行伪共享、非对齐惩罚与 MMIO 映射。
- [SRE-Runtime · 04 原生分配器与堆外内存](https://zyaochen.github.io/sre-runtime/04-native-allocators-offheap/) 与 [23 C++/Rust 原生服务 SRE](https://zyaochen.github.io/sre-runtime/23-cpp-rust-native-service-sre/)：原生服务内存布局与崩溃诊断。

---

## 参考文献

[1] The Rust Project Developers. The Rustonomicon: repr(Rust) (2025) [https://doc.rust-lang.org/nomicon/repr-rust.html](https://doc.rust-lang.org/nomicon/repr-rust.html)

[2] The Rust Project Developers. The Rustonomicon: Alternative representations (2025) [https://doc.rust-lang.org/nomicon/other-reprs.html](https://doc.rust-lang.org/nomicon/other-reprs.html)

[3] The Rust Project Developers. The Rustonomicon: Working With Uninitialized Memory (2025) [https://doc.rust-lang.org/nomicon/uninitialized.html](https://doc.rust-lang.org/nomicon/uninitialized.html)

[4] The Rust Project Developers. The Rust Reference: Type layout (2025) [https://doc.rust-lang.org/reference/type-layout.html](https://doc.rust-lang.org/reference/type-layout.html)

[5] The Rust Project Developers. The Rust Reference: Unions (2025) [https://doc.rust-lang.org/reference/items/unions.html](https://doc.rust-lang.org/reference/items/unions.html)

[6] The Rust Project Developers. The Rust Reference: Behavior considered undefined (2025) [https://doc.rust-lang.org/reference/behavior-considered-undefined.html](https://doc.rust-lang.org/reference/behavior-considered-undefined.html)

[7] sunface. 《Rust 语言圣经》（rust-course）Unsafe 与底层内存专题 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[8] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/ptr/non_null.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ptr/non_null.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ptr/non_null.rs)

[9] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/mem/maybe_uninit.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/maybe_uninit.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/maybe_uninit.rs)

[10] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/mem/mod.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/mod.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/mem/mod.rs)

[11] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/ub_checks.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ub_checks.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/ub_checks.rs)

[12] The Rust Release Team. Announcing Rust 1.36.0: MaybeUninit<T> instead of mem::uninitialized (2019) [https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)

[13] The Rust Project Developers. Rust 1.51.0 Release Notes: ptr::addr_of! and ptr::addr_of_mut! (2021) [https://releases.rs/docs/1.51.0/](https://releases.rs/docs/1.51.0/)

[14] The Rust Project Developers. Rust 1.69.0 Release Notes: Unaligned references to packed fields are now a hard error (2023) [https://releases.rs/docs/1.69.0/](https://releases.rs/docs/1.69.0/)

[15] The Rust Release Team. Announcing Rust 1.77.0: offset_of! (2024) [https://blog.rust-lang.org/2024/03/21/Rust-1.77.0/](https://blog.rust-lang.org/2024/03/21/Rust-1.77.0/)

[16] The Rust Release Team. Announcing Rust 1.78.0: Asserting unsafe preconditions (2024) [https://blog.rust-lang.org/2024/05/02/Rust-1.78.0/](https://blog.rust-lang.org/2024/05/02/Rust-1.78.0/)

[17] The Rust Release Team. Announcing Rust 1.82.0: Native syntax for creating a raw pointer (2024) [https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)

[18] The Rust Release Team. Announcing Rust 1.84.0: Strict provenance APIs (2025) [https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)

[19] The Rust Project Developers. Rust 1.89.0 Release Notes: NonNull provenance APIs (2025) [https://releases.rs/docs/1.89.0/](https://releases.rs/docs/1.89.0/)

[20] Ralf Jung. Pointers Are Complicated II, or: We need better language specs (2020) [https://www.ralfj.de/blog/2020/12/14/provenance.html](https://www.ralfj.de/blog/2020/12/14/provenance.html)

[21] Ralf Jung, Hoang-Hai Dang, Jeehoon Kang, and Derek Dreyer. Stacked Borrows: An Aliasing Model for Rust, POPL 2020 (2020) [https://plv.mpi-sws.org/rustbelt/stacked-borrows/](https://plv.mpi-sws.org/rustbelt/stacked-borrows/)

[22] Neven Villani, Johannes Hostert, Derek Dreyer, and Ralf Jung. Tree Borrows, PLDI 2025 (2025) [https://plf.inf.ethz.ch/research/pldi25-tree-borrows.html](https://plf.inf.ethz.ch/research/pldi25-tree-borrows.html)

[23] RustSec Advisory Database. RUSTSEC-2024-0347: zerovec: Incorrect usage of #[repr(packed)] (2024) [https://rustsec.org/advisories/RUSTSEC-2024-0347.html](https://rustsec.org/advisories/RUSTSEC-2024-0347.html)

[24] Ralf Jung (rust-lang/rust). PR #125360: don't inhibit random field reordering on repr(packed(1)) (2024) [https://github.com/rust-lang/rust/pull/125360](https://github.com/rust-lang/rust/pull/125360)

[25] RustSec Advisory Database. RUSTSEC-2022-0022: hyper: Parser creates invalid uninitialized value (2022) [https://rustsec.org/advisories/RUSTSEC-2022-0022.html](https://rustsec.org/advisories/RUSTSEC-2022-0022.html)

[26] RustSec Advisory Database. RUSTSEC-2023-0087: simd-json-derive: MaybeUninit misuse (2024) [https://rustsec.org/advisories/RUSTSEC-2023-0087.html](https://rustsec.org/advisories/RUSTSEC-2023-0087.html)

[27] RustSec Advisory Database. RUSTSEC-2026-0134: diesel: Unsound access to padding bytes while serializing date/time values using the Mysql backend (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0134.html](https://rustsec.org/advisories/RUSTSEC-2026-0134.html)

[28] RustSec Advisory Database. RUSTSEC-2021-0120: abomonation transmutes &T to and from &[u8] without sufficient constraints (CVE-2021-45708) (2021) [https://rustsec.org/advisories/RUSTSEC-2021-0120.html](https://rustsec.org/advisories/RUSTSEC-2021-0120.html)

[29] Betrusted / Xous Project. xous-core: xous-rs/src/definitions/messages/mod.rs (2025) [https://github.com/betrusted-io/xous-core/blob/main/xous-rs/src/definitions/messages/mod.rs](https://github.com/betrusted-io/xous-core/blob/main/xous-rs/src/definitions/messages/mod.rs)

[30] OpenDevicePartnership (Microsoft Core UEFI). patina: sdk/patina/src/lib.rs (2025) [https://github.com/OpenDevicePartnership/patina/blob/main/sdk/patina/src/lib.rs](https://github.com/OpenDevicePartnership/patina/blob/main/sdk/patina/src/lib.rs)

---

上一篇：[RS-18｜内存与不安全｜Box、Rc、Arc、Weak 与 COW](./18-box-rc-arc-weak.md) · [目录](./README.md) · 下一篇：[RS-20｜编译器与规格｜MIR、borrow checker 与 Polonius](./20-mir-borrow-checker.md)
