# RS-05｜类型与容器｜Vec、String、slice、str 的内存长相与增长策略

> **一句话**：Rust 将连续内存与文本安全收拢到 `RawVecInner` 与 UTF-8 类型契约两层——64 位下 `Vec<T>` 与 `String` 固定占 24 B 三元组且自带双生态位，`&[T]`/`&str` 退化为 16 B 胖指针；从 Rust 1.0 到 1.91.1 标准库守住 2× 倍增、零分配空容器与 ZST 虚拟无限容量，同时以 `RawVecInner` 去单态化、`try_reserve`、16 B SWAR 校验与 `floor_char_boundary` 补齐性能与安全边界。
>
> 🎯 **这篇文档解决什么问题**：
> - 服务用 `Vec<u8>` 按连接复用缓冲，稳态仅 2.0 MiB 工作集，跑过几轮大包后常驻内存却焊在 8.0 GiB，调用 `clear()` 毫无回落；
> - 循环里用 `reserve_exact(1)` 逐项追加 10,000 个 `u64` 试图省内存，累计拷贝却飙至 381.4 MiB、比默认 2× 倍增放大 3,052.2×；
> - 多字节中文或 Emoji 文本按固定字节下标截断，纯 ASCII 压测全绿，上线首日即因落入 UTF-8 续字节触发进程 panic；
> - 为避开拷贝而调用 `Vec::set_len` 或 `str::from_utf8_unchecked`，在边界异常或外部非 UTF-8 字节到达时演变为未初始化析构与越界漏洞。
>
> 使用方式：第 1 章解剖 `Vec`、`RawVecInner`、胖指针与 ZST 布局；第 2 章拆解 2× 倍增、Go 1.18 对照、可失败预留与收缩复用；第 3 章追踪 `String`/`&str` UTF-8 不变量、16 B SWAR 校验与 `Deref` 强转；第 4 章对比 `std::String` 与三大 SSO 生态库；第 5 章复盘 `smallvec`、`bytes`、`image`、`marc`、`std::String::retain`、`diesel`、`openssl` 公开事故及高水位推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **`Vec<T>` 与 `String` 栈上固定 24 B 且带双生态位，空容器与 ZST 零堆分配**：Rust 1.91.1 的 `library/alloc/src/raw_vec/mod.rs` 将缓冲拆成泛型薄壳 `RawVec<T, A>` 与按 `Layout` 工作的非泛型核心 `RawVecInner<A>` 以压缩单态化体积 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)。`ptr: Unique<u8>`（非空）与 `cap: UsizeNoHighBit`（值域 `0..=isize::MAX`）令 `Option<Vec<T>>` 与 `Option<String>` 保持 24 B [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/num/niche_types.rs)；`Vec::new()`（Rust 1.39 稳定为 `const fn`）仅存对齐悬垂指针不调 `malloc`，ZST 的 `capacity()` 恒返 `usize::MAX` [[12]](https://blog.rust-lang.org/2019/11/07/Rust-1.39.0/)[[3]](https://doc.rust-lang.org/nomicon/vec/vec-zsts.html)。
- **标准库十年守住 2× 倍增与三级起步容量，以低搬迁换可控冗余**：`RawVecInner::grow_amortized` 按元素尺寸设 `min_non_zero_cap`（1 B 起步 8、≤ 1,024 B 起步 4、> 1,024 B 起步 1）后严格 2× 倍增 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)。推入 1,000,000 个 `u64`（7,812.5 KiB 载荷），Rust 仅 19 次分配、搬迁 8.00 MiB；Go 1.18 `growslice`（阈值 256 渐近 1.25×）需 40 次分配、搬迁 31.33 MiB（3.9× 拷贝），换取更低尾空闲率 [[17]](https://go.dev/doc/go1.18)。
- **`shrink_to_fit` 属尽力而为，可失败分配与下界收缩补齐生产护栏**：Rust 1.56 稳定 `shrink_to` 保留工作水位 [[13]](https://blog.rust-lang.org/2021/10/21/Rust-1.56.0/)，Rust 1.57 经 RFC 2116 落地 `try_reserve` 拦截不可信长度引发的 OOM 中止 [[11]](https://rust-lang.github.io/rfcs/2116-alloc-me-maybe.html)[[14]](https://blog.rust-lang.org/2021/12/02/Rust-1.57.0/)。`shrink_to_fit` 仅在目标容量为 0 时直接 `deallocate`，非零收缩委托分配器 `realloc`，OS 未必立刻降 RSS [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)。
- **`String` 是守恒 UTF-8 不变量的 `Vec<u8>`，16 B SWAR 与 Rust 1.91 字符边界对齐兼顾速度与安全**：`library/core/src/str/validations.rs` 对对齐 ASCII 字节按每轮 2 个 `usize`（16 B）与 `0x80` 掩码并行扫描，将 4,096 B 检查从 4,096 轮压至 256 轮（16.0×） [[8]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/str/validations.rs)。`String` 经 `Deref` 零成本强转为 16 B `&str`；Rust 1.91 稳定 `str::floor_char_boundary` / `ceil_char_boundary`，最多回退 3 B 安全截断多字节文本 [[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/str/mod.rs)[[16]](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/)。
- **SSO 未进 `std` 以守住 `String` ↔ `Vec<u8>` 零拷贝互转，百万短串外部 crate 省 40.0%～60.0% 内存**：存 1,000,000 条 12 B 短串（16 B 分配块），`Vec<String>` 占 38.1 MiB 且分配 1,000,000 次；`Vec<Box<str>>` 省 20.0%（30.5 MiB）；`CompactString`（24 B 内联）与 `SmolStr`（23 B 内联）压至 22.9 MiB（-40.0%），`EcoString`（16 B 栈、15 B 内联）压至 15.3 MiB（-60.0%）且均零逐项堆分配 [[18]](https://github.com/ParkMyCar/compact_str)[[19]](https://github.com/rust-analyzer/smol_str)[[20]](https://github.com/typst/ecow)。

沿着「结构、时序、成本、演进」四维，本篇落在类型与容器层：剖析 `Vec`、`RawVecInner`、`String`、`&[T]`、`&str` 内存结构与堆操作时序，用 `calc/05.py` 复算扩容搬迁、Go 1.18 对照、SWAR 扫描、短串 SSO 与高水位滞留成本，并串联 Rust 1.0 至 1.91.1 演进（阅读地图对照《Rust 语言圣经》[[4]](https://github.com/sunface/rust-course) 与 Rustonomicon [[1]](https://doc.rust-lang.org/nomicon/vec/vec-layout.html)[[2]](https://doc.rust-lang.org/nomicon/vec/vec-alloc.html)，细节以 Rust 1.91.1 源码核实）。边界：哈希表归 [RS-06](./06-hash-sip-hashbrown.md)，单态化归 [RS-08](./08-generics-monomorphization.md)，分配器归 [RS-17](./17-allocator-global-alloc.md)，`Box`/`Cow` 归 [RS-18](./18-box-rc-arc-weak.md)，`MaybeUninit` 归 [RS-19](./19-unsafe-pointer-layout.md)，Go 对照见《Go 源码长卷》[GS-05](https://zyaochen.github.io/go-source-scroll/05-array-slice-string/)。

![Rust 连续容器演进：守住 2× 补齐安全边界](assets/05-vec-string-slice-memory/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `Vec`/`String`/`&str` 各占几字节，空容器和 ZST 为何零分配 | `RawVecInner` 去单态化、`UsizeNoHighBit`、`Unique`、胖指针、`usize::MAX` | `-Zprint-type-sizes` |
| 第 2 章 | `push` 搬迁多少字节，为何 `reserve_exact` 与 `clear()` 会踩坑 | `min_non_zero_cap`、2× 倍增、Go 1.18 对照、`try_reserve`、`shrink_to`、`clone_from` | `calc/05.py`、`dhat` |
| 第 3 章 | UTF-8 校验有多快，按字节切片为何 panic，参数收 `&str` 还是 `&String` | 16 B SWAR `NONASCII_MASK`、`floor_char_boundary`、`Deref` 强转 | `cargo clippy`、`miri` |
| 第 4 章 | `std::String` 为何不做 SSO，百万短串如何省 40%～60% 内存 | 零拷贝 `into_bytes`、UTF-8 非法尾字节 niche、`CompactString`/`SmolStr`/`EcoString` | `jemalloc` prof |
| 第 5 章 | Rust 生态踩过哪些连续容器与 UTF-8 内存漏洞 | `smallvec`/`bytes` 越界、`image`/`marc` `set_len`、`String::retain`/`diesel`/`openssl` | `cargo audit`、Miri |
| 第 6 章 | 值班碰到堆膨胀、频繁重分配或 `unsafe` 容器审计怎么查与设门禁 | 12 项量化核查、静态 Lint 门禁与容量水位压测 | `cargo audit`、`clippy` |

---

## 第 1 章 · `Vec` 与切片的内存长相：三元组句柄、RawVecInner 去单态化与 ZST 哨兵

业务程序的堆内存最终大多落在两类连续缓冲上：拥有堆块所有权的 `Vec<T>`（及包裹它的 `String`），与只借用连续区间的胖指针视图 `&[T]`/`&str`。看清栈句柄与堆缓冲的精确布局，才能准确判断后续扩容、生态位与 `unsafe` 契约的边界。

### 1.1 三元组句柄、`RawVecInner` 去单态化与双生态位布局

在 Rust 1.91.1 的 `library/alloc/src/vec/mod.rs` 与 `library/alloc/src/raw_vec/mod.rs` 中，`Vec<T, A>` 将裸指针与容量下沉到两层内部封装 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)[[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/mod.rs)：

```rust
// library/alloc/src/vec/mod.rs & library/alloc/src/raw_vec/mod.rs (Rust 1.91.1 节选)
pub struct Vec<T, A: Allocator = Global> {
    buf: RawVec<T, A>,
    len: usize,
}
pub(crate) struct RawVec<T, A: Allocator = Global> {
    inner: RawVecInner<A>,
    _marker: PhantomData<T>,
}
type Cap = core::num::niche_types::UsizeNoHighBit; // 64 位值域 0..=0x7fff_ffff_ffff_ffff
struct RawVecInner<A: Allocator = Global> {
    ptr: Unique<u8>,
    cap: Cap,
    alloc: A,
}
```

相比教材里简化的 `{ ptr: *mut T, cap: usize, len: usize }` 模型 [[1]](https://doc.rust-lang.org/nomicon/vec/vec-layout.html)，Rust 1.91.1 包含三处核心工程取舍：

1. **`RawVecInner<A>` 去单态化**：`RawVecInner` 只对分配器 `A` 泛型，不带元素类型 `T`；扩容、收缩与错误处理均通过传入 `elem_layout: Layout` 共享同一套机器码 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)，避免为程序中数百种 `Vec<T>` 重复生成 `grow_amortized` 与 `finish_grow`（单态化成本见 [RS-08](./08-generics-monomorphization.md)）。
2. **双生态位（niche）零开销包装**：`ptr` 为 `Unique<u8>`（非空指针，保留 `0x0` 生态位）；`cap` 在 Rust 1.91.1 中为 `UsizeNoHighBit`，最高位恒为 0（64 位合法区间 `0..=0x7fff_ffff_ffff_ffff`，即 `0..=isize::MAX`） [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/num/niche_types.rs)。这不仅令 `Option<Vec<T>>` 与 `Option<String>` 保持 24 B，还提供 $`2^{63}`$ 个可用生态位供多层嵌套枚举复用，免去额外 8 B 判别标签。
3. **无固定字段序契约**：`Vec<T>` 采用 `#[repr(Rust)]`，编译器可自由重排 `ptr`、`cap`、`len` 顺序；跨 FFI 拆装只能走 `as_ptr()`、`len()`、`capacity()` 或 `from_raw_parts()`（注意 `Vec::into_raw_parts` 在 Rust 1.91.1 仍处 Nightly `#65816`），不可直接 `transmute`。

与 24 B 拥有型句柄相对，借用视图 `&[T]`/`&str` 与定长堆切片 `Box<[T]>`/`Box<str>` 均为 16 B 胖指针（8 B 非空数据指针 + 8 B 长度），省去 8 B 容量字段。由 `calc/05.py` 汇总 64 位小端平台布局：

| 容器或视图类型 | 64 位栈大小 | `Option<Self>` 大小 | 生态位（niche）来源 |
|---|---:|---:|---|
| `Vec<T>` | 24 B | 24 B | `Unique<u8>` 非空 + `UsizeNoHighBit` 最高位为 0 |
| `String` | 24 B | 24 B | 包装 `Vec<u8>`，继承双生态位 |
| `&[T]` / `&mut [T]` | 16 B | 16 B | 非空数据指针（含 8 B 元素长度） |
| `&str` / `&mut str` | 16 B | 16 B | 非空数据指针（含 8 B 字节长度） |
| `Box<[T]>` / `Box<str>` | 16 B | 16 B | `Unique` 非空胖指针（无 `cap` 字段） |
| `CompactString`（`compact_str`） | 24 B | 24 B | 末字节 218..=255 非法 UTF-8 尾字节 |
| `SmolStr`（`smol_str`） | 24 B | 24 B | 内部 `InlineSize` 枚举判别位 |
| `EcoString`（`ecow`，64 位 LE） | 16 B | 24 B | 无（底层为 `#[repr(C)] union Repr`，无生态位） |

在堆侧，连续缓冲被 `len` 划成两段：`0..len` 存放已初始化的 `T`（`Drop` 负责逐个 `drop_in_place`）；`len..cap` 为未初始化原始字节，仅允许借 `spare_capacity_mut(&mut self) -> &mut [MaybeUninit<T>]` 安全访问。

![Vec、String 与胖指针切片的三层内存剖面](assets/05-vec-string-slice-memory/fig-02.svg)

### 1.2 零分配悬垂指针、`const fn new` 与 `isize::MAX` 字节上限

调用 `Vec::<T>::new()` 或 `String::new()` 不触发任何分配器调用。`RawVecInner::new_in` 直接用对齐值构造无来源悬垂非空指针，并将 `cap` 置为 `ZERO_CAP` [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)：

```rust
// library/alloc/src/raw_vec/mod.rs (Rust 1.91.1)
const fn new_in(alloc: A, align: Alignment) -> Self {
    let ptr = Unique::from_non_null(NonNull::without_provenance(align.as_nonzero()));
    // `cap: 0` means "unallocated". zero-sized types are ignored.
    Self { ptr, cap: ZERO_CAP, alloc }
}
```

空 `Vec<u64>` 的 `as_ptr()` 为 `0x8`（`align_of::<u64>()`）而非 `0x0`，以满足 `slice::from_raw_parts(ptr, 0)` 的非空对齐前置条件；也正因构造无需分配器，Rust 1.39 将 `Vec::new` 与 `String::new` 稳定为 `const fn` [[12]](https://blog.rust-lang.org/2019/11/07/Rust-1.39.0/)。`Drop` 时 `current_memory()` 见到 `elem_layout.size() == 0 || cap == 0` 直接返回 `None`，跳过 `deallocate`。

此外，`RawVec` 经 `layout_array(cap, elem_layout)` 将单次分配字节上限锁在 `isize::MAX`（32 位 2 GiB − 1 B，64 位 $`2^{63} - 1`$ B） [[2]](https://doc.rust-lang.org/nomicon/vec/vec-alloc.html)[[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)。该上限源于 LLVM GEP（`getelementptr inbounds`）与 `pointer::offset(isize)` 的带符号偏移契约：同一分配块内任意两指针相减的结果都落在 `isize` 范围内且不回绕，否则优化器别名分析会出错。

### 1.3 零大小类型（ZST）的虚拟无限容量与状态机

当 `size_of::<T>() == 0`（如 `Vec<()>`）时，`RawVecInner::capacity` 直接返回 `usize::MAX`，`cap` 字段恒为 `ZERO_CAP` [[3]](https://doc.rust-lang.org/nomicon/vec/vec-zsts.html)：

- `Vec::<()>::with_capacity(10_000)` 见 `layout.size() == 0` 直接退回零分配悬垂态，0 次 `malloc`，`capacity()` 恒返 `usize::MAX`。
- `push(())` 因 `len == usize::MAX` 几乎恒假而跳过 `grow_one()`，`ptr::write` 编译为零指令，整个操作退化为 `self.len += 1`。仅当 `len` 即将溢出 `usize::MAX` 时，`grow_amortized` 检测到 `elem_layout.size() == 0` 并抛出 `CapacityOverflow`。
- 迭代转换中（`library/alloc/src/vec/mod.rs::into_iter`）因 `ptr.add(1)` 对 ZST 地址不变，标准库以 `begin.wrapping_byte_add(me.len())` 编码结束哨兵，规避零步长死循环与悬垂指针越界 UB [[3]](https://doc.rust-lang.org/nomicon/vec/vec-zsts.html)。

![RawVec 四态流转：悬垂空态、ZST 与扩容收缩](assets/05-vec-string-slice-memory/fig-03.svg)

---

## 第 2 章 · 增长与收缩策略：2× 倍增、Go 1.18 对照、可失败预留与复用算术

线上 `Vec` 与 `String` 的性能抖动与内存膨胀几乎都集中在容量变更路径：扩容因子决定拷贝带宽与尾冗余，预留与收缩 API 决定 OOM 能否捕获以及峰值堆块能否回落。

### 2.1 三级起步 `min_non_zero_cap`、2× 倍增与 Go 1.18 软倍增对照

从 Rust 1.0 到 1.91.1，`RawVec` 始终守住 2× 几何倍增，并用 `min_non_zero_cap` 跳过极小堆分配 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)：

```rust
// library/alloc/src/raw_vec/mod.rs (Rust 1.91.1)
const fn min_non_zero_cap(size: usize) -> usize {
    if size == 1 { 8 } else if size <= 1024 { 4 } else { 1 }
}
// RawVecInner::grow_amortized 核心计算
let required_cap = len.checked_add(additional).ok_or(CapacityOverflow)?;
let cap = cmp::max(self.cap.as_inner() * 2, required_cap);
let cap = cmp::max(min_non_zero_cap(elem_layout.size()), cap);
```

通用分配器（ptmalloc2、jemalloc、mimalloc）会把 1～7 B 请求凑整到至少 8 B 或 16 B，因此 `Vec<u8>` / `String`（1 B）直接从 8 起步跳过 1 → 2 → 4 三轮无谓搬迁；中等对象（≤ 1,024 B）从 4 起步；> 1 KiB 大结构体从 1 起步以免短数组浪费数 KiB。由 `calc/05.py` 模拟向空 `Vec::new()` 连续 `push` 1,000 个元素：

- **`Vec<u8>` / `String`（1 B）**：8 → 16 → 32 → … → 1,024，共 8 次分配，累计搬迁 1,016 元素（1.0 KiB），空闲率 2.3%。
- **`Vec<u64>`（8 B）**：4 → 8 → 16 → … → 1,024，共 9 次分配，累计搬迁 1,020 元素（8.0 KiB），空闲率 2.3%。
- **`Vec<[u8; 2048]>`（2 KiB）**：1 → 2 → 4 → … → 1,024，共 11 次分配，累计搬迁 1,023 元素（2,046.0 KiB），空闲率 2.3%。

设起步容量为 $`c_0`$、终态容量 $`C = c_0 \cdot 2^{k-1} \ge N`$（分配次数 $`k = \max(1, \lceil \log_2(N / c_0) \rceil + 1)`$），历史累计搬迁元素总数满足：

$$
\text{Copied}(N) = \sum_{i=0}^{k-2} c_0 \cdot 2^i = C - c_0 < 2N
$$

平均每次 `push` 的历史搬迁分摊严格小于 2 次拷贝。对照 Go 1.18 `growslice`（`oldCap < 256` 翻倍，达到 256 后按 `newcap += (newcap + 3 * 256) / 4` 平滑收敛至 1.25× [[17]](https://go.dev/doc/go1.18)，详见《Go 源码长卷》[GS-05](https://zyaochen.github.io/go-source-scroll/05-array-slice-string/)），`calc/05.py` 复算推入 $`N`$ 个 `u64`（不含分配器 size-class 凑整）结果如下：

| 推入元素数 $`N`$ | 精确载荷 | Rust 2× 分配 | Rust 终态容量（空闲率） | Rust 累计搬迁 | Go 1.18 分配 | Go 终态容量（空闲率） | Go 累计搬迁 |
|---:|---:|---:|---|---:|---:|---|---:|
| 100 | 0.8 KiB | 6 次 | 128（21.9%） | 124 元素 | 8 次 | 128（21.9%） | 127 元素 |
| 1,000 | 7.8 KiB | 9 次 | 1,024（2.3%） | 1,020 元素 | 12 次 | 1,232（18.8%） | 1,855 元素 |
| 10,000 | 78.1 KiB | 13 次 | 16,384（39.0%） | 16,380 元素（0.12 MiB） | 20 次 | 11,148（10.3%） | 35,386 元素（0.27 MiB） |
| 100,000 | 781.2 KiB | 16 次 | 131,072（23.7%） | 131,068 元素（1.00 MiB） | 30 次 | 110,197（9.3%） | 423,916 元素（3.23 MiB） |
| 1,000,000 | 7,812.5 KiB | 19 次 | 1,048,576（4.6%） | 1,048,572 元素（8.00 MiB） | 40 次 | 1,032,660（3.2%） | 4,106,106 元素（31.33 MiB） |

推入 1,000,000 个 `u64` 时，Rust 仅分配 19 次、搬迁 8.00 MiB；Go 1.18 分配 40 次、搬迁 31.33 MiB（拷贝量 3.9×）。Go 为压低 GC 堆水位甘愿多付搬迁代价，把渐近冗余控在 ≤ 20.0%；Rust 无 GC 且 `realloc` 后旧块即时归还，优先守住最低搬迁次数，同时在现代分桶分配器（jemalloc/mimalloc）下 2× 天然对齐 2 的幂次桶边界，反倒避开了 1.5× 的跨桶碎片——唯独在载荷恰好跨过 $`2^k + 1`$（如 10,000 落入 16,384 槽，空闲 39.0%；最坏逼近 50.0%）时需主动预分配。

![Vec 2× 倍增与 Go 1.18 预分配对照](assets/05-vec-string-slice-memory/fig-04.svg)

### 2.2 `with_capacity`、`reserve`、`reserve_exact` 与 `try_reserve`（RFC 2116）

四组预留原语对应不同的分配语义：

- **`Vec::with_capacity(n)`**：直接申请精确容量 `n`（1 次分配、0 搬迁、0.0% 空闲）；再追加第 `n + 1` 个元素时才按 2× 跳至 `2n`。
- **`reserve(additional)` vs `reserve_exact(additional)`**：`reserve` 走 `grow_amortized` 保持均摊 $`O(1)`$；`reserve_exact` 走 `grow_exact` 只扩到 `len + additional`。若在循环内对每个元素调用 `v.reserve_exact(1); v.push(x);`，累计拷贝退化为 $`N(N - 1)/2`$。按 `calc/05.py` 计算 `Vec<u64>` 追加 10,000 次：2× 倍增仅 13 次分配、搬迁 16,380 元素（128.0 KiB），而循环 `reserve_exact(1)` 触发 10,000 次分配、搬迁 49,995,000 元素（381.4 MiB），拷贝量放大 3,052.2×。
- **`try_reserve` / `try_reserve_exact`（Rust 1.57，RFC 2116）**：常规 `reserve` 遇溢出 panic、遇 OOM 直接调 `handle_alloc_error` 中止进程 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)。Rust 1.57 稳定 `try_reserve` / `try_reserve_exact`，将失败转为 `Result<(), TryReserveError>` 返回 [[11]](https://rust-lang.github.io/rfcs/2116-alloc-me-maybe.html)[[14]](https://blog.rust-lang.org/2021/12/02/Rust-1.57.0/)。凡按外部网络报文长度预分配缓冲，先设业务上限再走 `try_reserve_exact`；同时需留意 Linux overcommit 下 `try_reserve` 成功仅代表虚存映射通过，物理页缺页时仍可能触发 cgroup OOM Killer（见《SRE-System》[03 虚拟内存与 OOM](https://zyaochen.github.io/sre-system/03-virtual-memory-oom/)）。

### 2.3 `shrink_to_fit` 的尽力而为与 `clone_from` / `clone_from_slice` 零分配复用

`Vec::clear()` 只析构元素并将 `len` 归零，不触碰 `cap`。回收峰值堆块依赖 `shrink_to_fit()` 或 Rust 1.56 稳定的 `shrink_to(min_capacity)` [[13]](https://blog.rust-lang.org/2021/10/21/Rust-1.56.0/)。Rust 1.91.1 `RawVecInner::shrink_unchecked` 揭示了「尽力而为」的真实分支 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)：

1. **目标容量为 0**：直接调用 `self.alloc.deallocate(ptr, layout)` 释放堆块，并复位为悬垂指针与 `ZERO_CAP`。
2. **目标容量 > 0**：调用 `self.alloc.shrink(ptr, old_layout, new_layout)`（对应 `realloc`）。分配器可能原地保留更大 size-class 块，或分配新块拷贝后释放旧块；且释放页常滞留在 jemalloc/ptmalloc 本地缓存，RSS 未必立即回落。

高频赋值场景则应区分 `dst = src.clone()` 与 `dst.clone_from(&src)`：前者总是新分配再释放，后者在 `library/alloc/src/slice.rs` 的 `SpecCloneIntoVec::clone_into` 中对 `T: Copy` 走 `clear() + extend_from_slice()`（容量够则单次 `memcpy`、0 次分配），对 `T: Clone`（如 `Vec<String>`）走 `truncate() + clone_from_slice(init) + extend_from_slice(tail)`，连同内层 `String` 堆块一并原地复用。切片原生的 `dst.clone_from_slice(src)` 要求两切片等长，底层对 `Copy` 退化为 `memcpy`。

![push 搬迁、clone_from 复用与收缩时序](assets/05-vec-string-slice-memory/fig-05.svg)

---

## 第 3 章 · `String` 与 `&str`：UTF-8 不变量、16 B SWAR 校验、字符边界与 Deref 强转

Rust 拒绝为字符串提供 `s[i]` 下标，根源在于 `String` 将「紧凑变长 UTF-8 字节流」编码进了类型级内存安全契约。

### 3.1 `String` 是守恒 UTF-8 不变量的 `Vec<u8>` 与 16 B SWAR 校验

`library/alloc/src/string.rs` 中 `pub struct String { vec: Vec<u8> }` 仅包装单个字段 [[7]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/string.rs)，继承了 `Vec<u8>` 全部 24 B 布局、双生态位与起步 8 B 的 2× 扩容。区别在于安全不变量：`0..len` 区间永远是合法 RFC 3629 UTF-8 字节序列。`library/core/src/str/validations.rs` 的 `next_code_point` 在见到多字节首字节后直接对后续字节执行 `unsafe { *bytes.next().unwrap_unchecked() }` [[8]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/str/validations.rs)——一旦通过 `from_utf8_unchecked` 或 `as_mut_vec` 注入非法截断字节，任何纯安全代码的 `.chars()` 迭代即刻触发越界读 UB。

为压低安全入口 `str::from_utf8` / `String::from_utf8` 的校验成本，Rust 1.91.1 在 `validations.rs` 内置全平台通用的 16 B SWAR 双字快路径 [[8]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/str/validations.rs)：

```rust
// library/core/src/str/validations.rs (Rust 1.91.1 节选)
const NONASCII_MASK: usize = usize::repeat_u8(0x80); // 64 位 0x8080_8080_8080_8080
let ascii_block_size = 2 * size_of::<usize>();       // 64 位每轮推进 16 B

while index < blocks_end {
    unsafe {
        let block = ptr.add(index) as *const usize;
        if ((*block & NONASCII_MASK) != 0) || ((*block.add(1) & NONASCII_MASK) != 0) {
            break;
        }
    }
    index += ascii_block_size;
}
```

因为 ASCII 字节最高位均为 0，两条按位与指令即可一次验证 16 B。由 `calc/05.py` 计算：64 B、4,096 B、65,536 B 纯 ASCII 报文分别仅需 4、256、4,096 轮循环，较逐字节分支减少 16.0× 检查；命中非 ASCII 字节才切入 RFC 3629 状态机。校验失败时 `String::from_utf8(vec)` 经 `FromUtf8Error::into_bytes()` 原样退还 `Vec<u8>`，零重分配。

### 3.2 字符边界判定与 Rust 1.91 稳定的 `floor_char_boundary` / `ceil_char_boundary`

UTF-8 编码下 ASCII 占 1 B、拉丁扩展等占 2 B、常用汉字占 3 B、Emoji 等占 4 B；全部续字节最高两位为 `10`，转成有符号 `i8` 后恰好全部落入 `-128..=-65`，因此标准库用单条指令 `(byte as i8) < -64` 判定续字节（反之为字符边界）。以 `"中A"`（4 B：`0xE4 0xB8 0xAD 0x41`）为例，合法边界仅在 0、3、4，直接切片 `&s[..2]` 落入续字节 `0xAD` 当场 panic。

Rust 1.91.0（2025 年 10 月）将 `str::floor_char_boundary` 与 `ceil_char_boundary`（支持 `const fn`）正式稳定 [[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/str/mod.rs)[[16]](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/)：因单个 UTF-8 字符最长 4 B，向左或向右最多扫描 3 B 即可 O(1) 命中最近合法边界（`"中A".floor_char_boundary(2)` 返 0，`ceil_char_boundary(2)` 返 3），彻底消除日志摘要截断 panic。需注意该边界属于标量值边界而非字素簇边界，带 ZWJ 的复合 Emoji 视觉排版仍需交给 `unicode-segmentation` [[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/str/mod.rs)。

![UTF-8 编码、16 B SWAR 校验与字符边界](assets/05-vec-string-slice-memory/fig-06.svg)

### 3.3 `Deref` 强制解引用与 `String` / `&String` / `&str` 传参代价

`Vec<T>` 实现 `Deref<Target = [T]>`、`String` 实现 `Deref<Target = str>`，内联拼出 16 B 胖指针零堆分配 [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/mod.rs)[[7]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/string.rs)。函数签名的选择直接决定访存跳数与克隆成本：

1. **只读参数收 `&str`（及 `&[T]`）**：按值用两寄存器传递 `(ptr, len)`，读字节仅 1 次解引用，同时兼容 `&String`、`&Box<str>`、字面量与子切片；反之收 `&String` 传的是指向 24 B 栈句柄的 8 B 指针，访问堆字节需二次解引用且拒绝直接传入 `&str`。
2. **仅夺取所有权时按值收 `String`**：移交 24 B 三元组不拷贝堆内存，并将 `Drop` 边界交给被调方；若调用方只是临时传参却被迫 `s.clone()`，则会额外付一次堆分配、一次 `O(N)` 拷贝与一次 `free`。
3. **复用外部写入缓冲收 `&mut String` / `&mut Vec<u8>`**：配合 `std::fmt::Write` 避免每次格式化都新建堆块。

此外，Rust 1.87 将 `String::as_bytes`、`capacity`、`Vec::as_slice` 推进 `const` 稳定集，并稳定了 `String::extend_from_within`，支持按字符边界零临时分配自拷贝子串 [[7]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/string.rs)[[15]](https://blog.rust-lang.org/2025/05/15/Rust-1.87.0/)。

![Deref 强转与五类字符串零拷贝边界拓扑](assets/05-vec-string-slice-memory/fig-07.svg)

---

## 第 4 章 · 小字符串优化为何未入 `std`：生态三强布局与百万级短串成本

C++ 主流 STL 的 `std::string` 普遍内置小字符串优化（SSO），而 Rust 1.91.1 的 `String` 存单字节 `"a"` 仍会走堆分配。这源自三项架构取舍，并催生了三套成熟的外部短串实现。

### 4.1 标准库拒绝 SSO 的三条架构硬约束

1. **`String` ↔ `Vec<u8>` 零拷贝 O(1) 互转**：`String::from_utf8` 校验后直接包装 `Vec<u8>`，`into_bytes` 直接拆出原堆块。若引入内联短串，12 B `String` 转 `Vec<u8>` 被迫额外堆分配并拷贝字节。
2. **纯位拷贝 move 与堆地址稳定性**：Rust 移动语义固定为 `memcpy` 且不可自定义移动构造函数。当前 `String` 移动只拷 24 B 且堆数据地址不变；内联短串存放在栈句柄内，每次移动都使内部指针失效，且每次 `as_str()` 都需分支或位运算判别内联与堆态。
3. **稳定 API `String::as_mut_vec(&mut self) -> &mut Vec<u8>` 锁死布局**：自 Rust 1.0 起该方法公开暴露内部 `&mut Vec<u8>` [[7]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/string.rs)，结构体内必然真实持有合法 `Vec<u8>`，从接口层面封死了无缝植入 SSO 的路径。

### 4.2 生态三强布局解剖：`compact_str`、`smol_str` 与 `ecow`

- **`compact_str::CompactString`（24 B 栈 / 24 B 内联 / 可变）**：64 位占 24 B（32 位 12 B），巧用 UTF-8 末字节绝不会落入 192..=255 的性质把第 24 字节变成无分支判别器 [[18]](https://github.com/ParkMyCar/compact_str)：0..=191 表示满 24 B 内联且末字节即字符数据；192..=215 表示 0..=23 B 内联长度；216 为堆态；217 为 `&'static str`；218..=255 留作生态位，使 `Option<CompactString>` 仍占 24 B。
- **`smol_str::SmolStr`（24 B 栈 / 23 B 内联 / 不可变 O(1) 克隆）**：源自 `rust-analyzer`，靠 `InlineSize` 枚举折叠判别位内联 23 B；超长溢堆走 `Arc<str>` 实现 O(1) 克隆，并对 32 换行 + 128 空格静态缓冲内的纯空白缩进零分配 [[19]](https://github.com/rust-analyzer/smol_str)。
- **`ecow::EcoString`（64 位小端 16 B 栈 / 15 B 内联 / 可变 CoW）**：源自 Typst，小端下与 `&str` 同宽仅 16 B（64 位大端 24 B），内联 15 B，超长转为原子引用计数 CoW 向量 `EcoVec<u8>`，兼具紧凑体积与 O(1) 克隆 [[20]](https://github.com/typst/ecow)。

![std String 与三大 SSO 布局对照](assets/05-vec-string-slice-memory/fig-08.svg)

### 4.3 百万级短字符串内存与分配次数复算

以 64 位 Linux 存储 1,000,000 条 12 B 监控标签或短 ID 为例（12 B 请求在现代分配器落入 16 B 块，与 `String::new()` 扩容 `8 -> 16` 一致），由 `calc/05.py` 精确复算：

| 存储容器 | 栈槽 | 堆块（16 B 桶） | 单项合计 | 100 万条总内存 | 逐项堆分配 | 相对节省 |
|---|---:|---:|---:|---:|---:|---:|
| `Vec<String>` | 24 B | 16 B | 40 B | 38.1 MiB | 1,000,000 次 | 0.0%（基线） |
| `Vec<Box<str>>` | 16 B | 16 B | 32 B | 30.5 MiB | 1,000,000 次 | 20.0% |
| `Vec<CompactString>` | 24 B | 0 B | 24 B | 22.9 MiB | 0 次 | 40.0% |
| `Vec<SmolStr>` | 24 B | 0 B | 24 B | 22.9 MiB | 0 次 | 40.0% |
| `Vec<EcoString>`（64 位 LE） | 16 B | 0 B | 16 B | 15.3 MiB | 0 次 | 60.0% |

内联方案除省下 40.0%～60.0% 内存外，还消灭了遍历时的 100 万次离散指针追逐与析构时的 100 万次 `free`。若文本普遍超过 24 B 且只读，直接用标准库 `into_boxed_str()` 转 `Box<str>` 即可省下 20.0% 句柄并去掉冗余容量。

---

## 第 5 章 · 典型故障与公开事故：越界扩容、未初始化 `set_len` 与 UTF-8 破坏

安全 Rust 消除了普通切片越界与悬垂引用，但围绕连续容器底层 `unsafe` 优化与容量滞留，公开生态仍反复暴露三类高危安全漏洞与一类典型线上 OOM。

### 5.1 【公开事故】`smallvec` 堆缓冲区溢出（`CVE-2021-25900`）与 `bytes::BytesMut::reserve` 整数回绕越界（`CVE-2026-25541`）

- **时间与症状**：2021 年 1 月 8 日，RustSec 披露 `smallvec` 堆缓冲区溢出漏洞 `RUSTSEC-2021-0003`（`CVE-2021-25900`，CVSS 9.8 Critical），影响 0.6.3–0.6.13 与 1.0.0–1.6.0 [[21]](https://rustsec.org/advisories/RUSTSEC-2021-0003.html)。2026 年 2 月 3 日，Tokio 字节缓冲库 `bytes` 披露 `RUSTSEC-2026-0007`（`CVE-2026-25541`），影响 1.2.1–1.11.0，Release 构建下调用 `BytesMut::reserve` 可令 `self.cap` 超出真实堆块并造出越界切片 [[22]](https://rustsec.org/advisories/RUSTSEC-2026-0007.html)。
- **根因**：`SmallVec::insert_many` 轻信了非 `unsafe` trait `Iterator::size_hint()` 返回的下界，按该值预分配后未在迭代器吐出更多元素时追加边界检查，导致堆写穿（标准库在 `vec/spec_extend.rs` 中严格只信任 `unsafe trait TrustedLen`）。`bytes` 则在 `BytesMut::reserve` 唯一回收路径写下未检查加法 `if v_capacity >= new_cap + offset`：Debug 模式触发 panic，Release 模式 `usize` 回绕成极小值导致判断误通过，把越界容量写进 `self.cap` 并污染后续 `spare_capacity_mut()`——对照 `RawVecInner::grow_amortized` 第 651 行强制 `len.checked_add(additional)` [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)，高下立判。
- **处置**：`smallvec` 发布 0.6.14 与 1.6.1 逐项保容并削减 `unsafe`；`bytes` 于 commit `d0293b0e` 修复算术溢出并发布 1.11.1（标准库 `Vec::from_iter` 曾在 Rust 1.48–1.51 触发析构双释放 `CVE-2021-31162`，详述见 [RS-03](./03-drop-raii-destructors.md) 第 5.1 节）。
- **遗留与教训**：`unsafe` 容器实现绝不可把安全 trait 返回值当安全前提，所有容量/偏移加法一律使用 `checked_add` 并在 Release 配置下做溢出回归测试。

### 5.2 【公开事故】`Vec::set_len` 暴露未初始化内存：`image`（`CVE-2019-16138`）与 `marc`（`CVE-2021-26308`）

- **时间与症状**：2019 年 8 月上报、2020 年 10 月披露的 `RUSTSEC-2019-0014`（`CVE-2019-16138`，CVSS 9.8 Critical）指出 `image < 0.21.3` 的 HDR 解码器在异常输入触发 panic 时会对未初始化泛型元素调用 `Drop`，等价于 UAF [[23]](https://rustsec.org/advisories/RUSTSEC-2019-0014.html)。2021 年 1 月披露的 `RUSTSEC-2021-0014`（`CVE-2021-26308`，CVSS 7.5 High）指出 `marc < 2.0.0` 在 `Record::read()` 中把未初始化 `&mut [u8]` 传给用户 `std::io::Read` 实现，造成堆残余内存泄漏与 UB [[24]](https://rustsec.org/advisories/RUSTSEC-2021-0014.html)。
- **根因**：两案共用同一反模式——为省去零初始化开销，在 `Vec::with_capacity(len)` 后立刻 `unsafe { vec.set_len(len) }`。`image` 在未写完泛型 `T` 时发生 panic 展开，`Vec::drop` 直接析构未初始化垃圾内存；`marc` 虽装的是无 `Drop` 的 `u8`，但任意 `Read` 实现合法读取入参 `buf`，在 Rust 内存模型下读取未初始化字节即直接 UB 且泄露前序堆数据。
- **处置**：`image` 于 0.21.3 修正初始化顺序并在 0.22 改为调用方传入已初始化切片；`marc` 于 commit `6299af0`（2.0.0）改为 `data.resize(len, 0)`。Rust 1.91.1 的 `Vec::set_len` 已内置 `ub_checks::assert_unsafe_precondition!` 校验 `new_len <= capacity()` [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/mod.rs)，安全零拷贝填充路径则是先写 `spare_capacity_mut() -> &mut [MaybeUninit<T>]`，全部写毕后再调 `set_len`。
- **遗留与教训**：`Vec::set_len` 只放在元素确已写入之后；绝不把未初始化字节强转为 `&mut [u8]` 递给泛型 `Read`。

### 5.3 【公开事故】打破 UTF-8 不变量：`std::String::retain`（`CVE-2020-36317`）与 `diesel` / `openssl` `from_utf8_unchecked`

- **时间与症状**：2020 年 10 月披露的标准库漏洞 `CVE-2020-36317`（影响 Rust 1.26–1.48，CVSS 7.5 High）允许纯安全代码在 `String::retain` 闭包内 panic 并经 `catch_unwind` 截获，制造出含非法字节的 `String` [[25]](https://rustsec.org/advisories/CVE-2020-36317.html)。2026 年 4–5 月，`diesel < 2.3.8`（`RUSTSEC-2026-0111`）在 SQLite 驱动读取列文本时 [[26]](https://rustsec.org/advisories/RUSTSEC-2026-0111.html)、`openssl < 0.10.79`（`RUSTSEC-2026-0474` / `CVE-2026-42327`）在 `X509Ref::ocsp_responders` 解析证书 AIA 扩展时 [[27]](https://rustsec.org/advisories/RUSTSEC-2026-0474.html)，先后向安全代码交出非法 UTF-8 `&str`。
- **根因**：其一，Rust 1.49 前 `String::retain` 原地压缩字节后将 `set_len` 放在循环末尾，闭包 panic 跳过截断令尾部半截字节暴露；其二，跨 FFI 盲信外部契约调用 `str::from_utf8_unchecked`——SQLite `sqlite3_value_text` 对 `BLOB` 列会返回任意原始字节，OpenSSL 不强制校验证书 ASN.1 `IA5String` 为 ASCII，未经校验直接强转即击穿 `str` 不变量。
- **处置**：Rust 1.49 在 `String::retain` 中引入 `SetLenOnDrop` 析构守卫（Rust 1.91.1 `library/alloc/src/string.rs` 第 1642–1654 行至今保留 [[7]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/string.rs)），无论正常结束还是 panic 展开均截断到合法前缀；`diesel`（PR `#5042`，2.3.8）与 `openssl`（PR `#2631`，0.10.79）均改用带校验的 `str::from_utf8`。
- **遗留与教训**：SWAR 校验极快，凡跨 FFI、网络、磁盘或数据库边界的字节一律走 `str::from_utf8`，绝不凭文档假设调用 `from_utf8_unchecked`。

### 5.4 【示意】复用 `Vec<u8>` 连接缓冲只 `clear()` 不 `shrink_to` 引发的 4,096× 内存膨胀推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/05.py` 复算得出）。

某网关维持 512 条长连接，每条连接持有一个复用缓冲 `rx_buf: Vec<u8>`，每帧处理完毕仅调 `rx_buf.clear()`：

1. **稳态基线**：99.9% 请求体 ≤ 4 KiB，512 条连接稳态工作集仅 $`512 \times 4\ \text{KiB} = 2.0\ \text{MiB}`$；
2. **偶发峰值焊死水位**：线上偶发 16 MiB 大报文轮转触达全部 512 条连接，`clear()` 保留 `cap`，每条连接堆块均永久焊在 16 MiB；
3. **常驻膨胀 4,096×**：总缓冲堆占用升至 $`512 \times 16\ \text{MiB} = 8{,}192.0\ \text{MiB}`$（8.0 GiB），8 GiB 容器直接触发 cgroup OOM Kill，且活跃引用全合法（`len == 0`）；
4. **低成本止血**：在 `clear()` 后补 `if rx_buf.capacity() > 64 * 1024 { rx_buf.shrink_to(64 * 1024); }`，既保留 99.9% 请求零重分配，又将最坏常驻水位封顶压在 $`512 \times 64\ \text{KiB} = 32.0\ \text{MiB}`$，节省 8,160.0 MiB（99.6%）。

![Rust 连续容器与字符串选型三问决策树](assets/05-vec-string-slice-memory/fig-09.svg)

---

## 第 6 章 · Runbook：连续容器容量门禁、unsafe 契约审计与内存排障清单

- [ ] **阻断依赖树中的连续容器与 UTF-8 已知漏洞版本**：检测到 `smallvec < 1.6.1`、`bytes < 1.11.1`、`image < 0.21.3`、`marc < 2.0.0`、`diesel < 2.3.8`、`openssl < 0.10.79` 或 `rustc < 1.49.0`（阈值 = 0），阻断发版并升级。命令：`cargo audit --deny warnings && cargo tree -p smallvec -p bytes -p diesel -p openssl`。事故：`CVE-2021-25900` [[21]](https://rustsec.org/advisories/RUSTSEC-2021-0003.html)、`CVE-2026-25541` [[22]](https://rustsec.org/advisories/RUSTSEC-2026-0007.html)、`CVE-2026-42327` [[27]](https://rustsec.org/advisories/RUSTSEC-2026-0474.html)。
- [ ] **全局审计 `Vec::set_len` 并在初始化完成后才推进长度**：扫描全部 `set_len(` 调用，先 `set_len` 再传给 `Read` 或写入未初始化泛型 `T` 的路径阈值 = 0，改用 `spare_capacity_mut()` 或 `resize(n, 0)`。命令：`rg -n "\.set_len\(" src/`。事故：`image` [[23]](https://rustsec.org/advisories/RUSTSEC-2019-0014.html)、`marc` [[24]](https://rustsec.org/advisories/RUSTSEC-2021-0014.html)。
- [ ] **全面排查跨 FFI 与网络边界的 `from_utf8_unchecked`**：输入跨越 C FFI、数据库驱动、网络或文件系统的 `from_utf8_unchecked`/`as_mut_vec` 阈值 = 0，统一换为 `str::from_utf8` / `String::from_utf8`。命令：`rg -n "from_utf8_unchecked|as_mut_vec" src/`。事故：`diesel` [[26]](https://rustsec.org/advisories/RUSTSEC-2026-0111.html)、`openssl` [[27]](https://rustsec.org/advisories/RUSTSEC-2026-0474.html)。
- [ ] **编译期清理 `&String`/`&Vec<T>` 参数与裸字节切片**：CI 开启对应 Clippy 规则为 deny（告警阈值 = 0），消除二次解引用与非边界截断风险。命令：`cargo clippy --all-targets -- -D clippy::ptr_arg -D clippy::unnecessary_to_owned -D clippy::string_slice`。机制：第 3.2/3.3 节。
- [ ] **拦截不可信长度直接传入 `Vec::with_capacity` / `reserve`**：协议解析按对端长度分配时，均设业务上限（如单帧 ≤ 16 MiB）并改用 `try_reserve_exact`（未设上限阈值 = 0）。命令：`rg -n "with_capacity\(|reserve\(" src/`。机制：第 2.2 节 [[14]](https://blog.rust-lang.org/2021/12/02/Rust-1.57.0/)。
- [ ] **清查热循环内 `reserve_exact` 与无预分配 `Vec::new()`**：循环内对 1,000+ 元素逐项 `reserve_exact`（阈值 = 0）立刻移出循环；`dhat` 剖析单热点 `Vec` 扩容重分配 > 10 次/请求时补 `with_capacity`。命令：`rg -n "reserve_exact\(" src/` 与 `cargo run --features dhat-heap`。机制：第 2.1/2.2 节（`N = 10,000` 放大 3,052.2×）。
- [ ] **为长连接与对象池复用缓冲配置高水位收缩闸门**：审计 `.clear()` 复用缓冲，若 `capacity()` 持续超过稳态包 16×（如 4 KiB 对应 64 KiB 阈值）且未调 `shrink_to`，补高水位收缩并暴露 `buf_capacity_bytes` 指标。命令：`rg -n "\.clear\(\)" src/`。事故：第 5.4 节 4,096× 膨胀推演。
- [ ] **替换按字节下标截断的多字节文本逻辑**：日志脱敏与摘要函数中的 `&s[..n]` / `truncate(n)` 在 Rust 1.91+ 统一替换为 `s.floor_char_boundary(n)`（裸字节截断阈值 = 0）。命令：`rg -n "\[\.\.|\.truncate\(" src/`。机制：第 3.2 节 [[16]](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/)。
- [ ] **核查大型容器结构体尺寸与百万级短串占比**：常驻内存 > 1 GiB 且堆剖析显示 `String` 占活跃分配次数 > 40% 且均长 ≤ 24 B 时，评估切换 `Box<str>` 或 `CompactString`/`SmolStr`/`EcoString`，并用 `-Zprint-type-sizes` 核对生态位。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release 2>&1 | rg "type:|String|Vec"`。机制：第 1.1/4.3 节。
- [ ] **用 Miri 与 Release 断言覆盖自定义连续容器 `unsafe` 路径**：涉及 `from_raw_parts` 或 `MaybeUninit` 缓冲时，CI 跑 Miri 与开调试断言的 Release 单测，未初始化读或越界检出阈值 = 0。命令：`cargo +nightly miri test && RUSTFLAGS="-C debug-assertions=on" cargo test --release`。事故：`bytes` [[22]](https://rustsec.org/advisories/RUSTSEC-2026-0007.html)、`image` [[23]](https://rustsec.org/advisories/RUSTSEC-2019-0014.html)。
- [ ] **排查 `shrink_to_fit` 后 RSS 不降的分配器滞留**：确认已释放大块但 RSS 超活跃堆 2.0× 时，对照 `jemalloc` `stats.active` 与 `stats.resident` 区分容器未缩与脏页未归还 OS，按需下调 `dirty_decay_ms`。命令：`MALLOC_CONF="stats_print:true" ./target/release/<bin>`。机制：第 2.3 节与 [RS-17](./17-allocator-global-alloc.md)。
- [ ] **容量增长与短串成本离线复算**：评审新缓冲结构或调整连接池水位上限前，跑本篇算例脚本复核分配次数、搬迁字节与短串内存后再定 `with_capacity` 与 `shrink_to` 阈值。命令：`python3 calc/05.py`。机制：第 2/4/5 章。

---

## 延伸阅读

本书相邻篇目：

- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：`Vec::from_iter` 析构 panic 双释放（`CVE-2021-31162`）与 `ManuallyDrop` 守卫。
- [RS-06｜类型与容器｜HashMap：SipHash、hashbrown 与 RawTable](./06-hash-sip-hashbrown.md)：对比连续数组与开放寻址 `RawTable` 控制字节布局。
- [RS-08｜类型与容器｜泛型、单态化与动态分派的代价](./08-generics-monomorphization.md)：`RawVecInner` 去单态化背后的二进制膨胀原理。
- [RS-17｜内存与不安全｜GlobalAlloc、Box 与 jemalloc/mimalloc 替换](./17-allocator-global-alloc.md)：`shrink_to_fit` 与底层 `realloc`/RSS 归还机制。
- [RS-18｜内存与不安全｜Box、Rc、Arc、Weak 与 COW](./18-box-rc-arc-weak.md) 与 [RS-19｜内存与不安全｜裸指针、内存布局、MaybeUninit 与 Union](./19-unsafe-pointer-layout.md)：`Cow<'_, str>`、`Box<[T]>` 与 `MaybeUninit` 完整规则。

兄弟书相关篇目：

- [Go 源码长卷 · GS-05 array、slice、string](https://zyaochen.github.io/go-source-scroll/05-array-slice-string/)：对照 Go 1.18 `growslice` 软倍增、三字切片头与无 UTF-8 强约束字符串。
- [SRE-Runtime · 04 原生分配器与堆外内存](https://zyaochen.github.io/sre-runtime/04-native-allocators-offheap/)、[11 序列化与载荷放大](https://zyaochen.github.io/sre-runtime/11-serialization-payload-amplification/) 与 [23 C++/Rust 原生服务 SRE](https://zyaochen.github.io/sre-runtime/23-cpp-rust-native-service-sre/)。
- [SRE-System · 01 CPU 缓存硬件](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/) 与 [03 虚拟内存与 OOM](https://zyaochen.github.io/sre-system/03-virtual-memory-oom/)。

---

## 参考文献

[1] The Rust Project Developers. The Rustonomicon: Implementing Vec — Layout (2025) [https://doc.rust-lang.org/nomicon/vec/vec-layout.html](https://doc.rust-lang.org/nomicon/vec/vec-layout.html)

[2] The Rust Project Developers. The Rustonomicon: Implementing Vec — Allocating Memory (2025) [https://doc.rust-lang.org/nomicon/vec/vec-alloc.html](https://doc.rust-lang.org/nomicon/vec/vec-alloc.html)

[3] The Rust Project Developers. The Rustonomicon: Implementing Vec — Handling Zero-Sized Types (2025) [https://doc.rust-lang.org/nomicon/vec/vec-zsts.html](https://doc.rust-lang.org/nomicon/vec/vec-zsts.html)

[4] sunface. 《Rust 语言圣经》（rust-course）复合类型与集合容器 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[5] The Rust Project Developers. Rust 1.91.1 Source: library/alloc/src/raw_vec/mod.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)

[6] The Rust Project Developers. Rust 1.91.1 Source: library/alloc/src/vec/mod.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/mod.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/vec/mod.rs)

[7] The Rust Project Developers. Rust 1.91.1 Source: library/alloc/src/string.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/string.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/string.rs)

[8] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/str/validations.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/str/validations.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/str/validations.rs)

[9] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/str/mod.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/str/mod.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/str/mod.rs)

[10] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/num/niche_types.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/num/niche_types.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/num/niche_types.rs)

[11] Alexis Beingessner. Rust RFC 2116: Fallible Collection Allocation (2017) [https://rust-lang.github.io/rfcs/2116-alloc-me-maybe.html](https://rust-lang.github.io/rfcs/2116-alloc-me-maybe.html)

[12] The Rust Release Team. Announcing Rust 1.39.0: const fn Vec::new and String::new (2019) [https://blog.rust-lang.org/2019/11/07/Rust-1.39.0/](https://blog.rust-lang.org/2019/11/07/Rust-1.39.0/)

[13] The Rust Release Team. Announcing Rust 1.56.0: Vec::shrink_to and String::shrink_to (2021) [https://blog.rust-lang.org/2021/10/21/Rust-1.56.0/](https://blog.rust-lang.org/2021/10/21/Rust-1.56.0/)

[14] The Rust Release Team. Announcing Rust 1.57.0: Fallible reservation with try_reserve (2021) [https://blog.rust-lang.org/2021/12/02/Rust-1.57.0/](https://blog.rust-lang.org/2021/12/02/Rust-1.57.0/)

[15] The Rust Release Team. Announcing Rust 1.87.0: String::extend_from_within and const slice APIs (2025) [https://blog.rust-lang.org/2025/05/15/Rust-1.87.0/](https://blog.rust-lang.org/2025/05/15/Rust-1.87.0/)

[16] The Rust Release Team. Announcing Rust 1.91.0: str::floor_char_boundary and ceil_char_boundary (2025) [https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/)

[17] The Go Authors. Go 1.18 Release Notes: Runtime slice growth formula (2022) [https://go.dev/doc/go1.18](https://go.dev/doc/go1.18)

[18] ParkMyCar. compact_str: A memory efficient string type that transparently stores strings on the stack (2025) [https://github.com/ParkMyCar/compact_str](https://github.com/ParkMyCar/compact_str)

[19] rust-analyzer. smol_str: Small-string optimized string type with O(1) clone (2025) [https://github.com/rust-analyzer/smol_str](https://github.com/rust-analyzer/smol_str)

[20] Typst. ecow: Compact, clone-on-write vector and string (2025) [https://github.com/typst/ecow](https://github.com/typst/ecow)

[21] RustSec Advisory Database. RUSTSEC-2021-0003: smallvec Buffer overflow in SmallVec::insert_many (CVE-2021-25900) (2021) [https://rustsec.org/advisories/RUSTSEC-2021-0003.html](https://rustsec.org/advisories/RUSTSEC-2021-0003.html)

[22] RustSec Advisory Database. RUSTSEC-2026-0007: bytes Integer overflow in BytesMut::reserve (CVE-2026-25541) (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0007.html](https://rustsec.org/advisories/RUSTSEC-2026-0007.html)

[23] RustSec Advisory Database. RUSTSEC-2019-0014: image Flaw in interface may drop uninitialized instance of arbitrary types (CVE-2019-16138) (2020) [https://rustsec.org/advisories/RUSTSEC-2019-0014.html](https://rustsec.org/advisories/RUSTSEC-2019-0014.html)

[24] RustSec Advisory Database. RUSTSEC-2021-0014: marc Record::read custom Read on uninitialized buffer may cause UB (CVE-2021-26308) (2021) [https://rustsec.org/advisories/RUSTSEC-2021-0014.html](https://rustsec.org/advisories/RUSTSEC-2021-0014.html)

[25] RustSec Advisory Database. CVE-2020-36317: std String::retain allows safely creating invalid strings when abusing panic (2021) [https://rustsec.org/advisories/CVE-2020-36317.html](https://rustsec.org/advisories/CVE-2020-36317.html)

[26] RustSec Advisory Database. RUSTSEC-2026-0111: diesel Possible UTF-8 corruption in Diesel's SQLite backend (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0111.html](https://rustsec.org/advisories/RUSTSEC-2026-0111.html)

[27] RustSec Advisory Database. RUSTSEC-2026-0474: openssl X509Ref::ocsp_responders can produce a &str that is not valid UTF-8 (CVE-2026-42327) (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0474.html](https://rustsec.org/advisories/RUSTSEC-2026-0474.html)

---

上一篇：[RS-04｜所有权与借用｜Edition：2015 / 2018 / 2021 / 2024 的兼容与跃迁](./04-edition-2015-2018-2021-2024.md) · [目录](./README.md) · 下一篇：[RS-06｜类型与容器｜HashMap：SipHash、hashbrown 与 RawTable](./06-hash-sip-hashbrown.md)
