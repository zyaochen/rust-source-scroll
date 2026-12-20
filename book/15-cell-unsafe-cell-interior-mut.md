# RS-15｜并发与同步｜Cell、RefCell、UnsafeCell 与内部可变性

> **一句话**：Rust 把「经共享引用改写内存」的全部合法性收口到唯一语言项 `UnsafeCell<T>`（`#[repr(transparent)]` + `!Freeze` + `!Sync`），在其上分层演化出零开销值替换的 `Cell<T>`、以 `isize` 做运行期借用检查的 `RefCell<T>`，以及 Rust 1.70–1.91 补齐的一次性与惰性原语 `OnceCell`/`OnceLock` 与 `LazyCell`/`LazyLock`。
>
> 🎯 **这篇文档解决什么问题**：
> - 在 `unsafe` 里把 `&T` 强转 `*mut T` 原地改写字段，Debug 测试全绿，Release 优化后却静默读旧值或直接删掉写入；
> - 单线程异步服务或事件循环使用 `Rc<RefCell<State>>`，常规测试全过，线上触发调试钩子或同步回调重入立刻抛出 `BorrowMutError` 崩溃；
> - 全局静态对象迁移到 `std::sync::LazyLock` 后，两个静态量初始化闭包间接互调，进程不报 panic、0.0% CPU 静默挂死全部工作线程；
> - 64 KiB SRAM 无 MMU 微控制器套用 `RefCell` 包裹驱动状态，RAM 额外增加 75.0% 且拉入 panic 格式化体积。
>
> 使用方式：第 1 章剖析 `UnsafeCell<T>` 与 `!Freeze`/`noalias` 边界；第 2 章拆解 `Cell<T>` 与 `RefCell<T>` 状态机及 `NonNull<T>` 改造；第 3 章剖析 `OnceCell`/`OnceLock` 与 `LazyCell`/`LazyLock` 四态 futex 机与重入分叉；第 4 章比较 Tock `TakeCell`、`GhostCell` 与线程边界；第 5 章复盘 Tock OS、`actix-service`、`once_cell`、Deno、Winit 案例与重入推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **`UnsafeCell<T>` 是撤销 `&T` 不可变约束的唯一入口，且 0 B 布局税**：Rust 1.91.1 的 `library/core/src/cell.rs` 与 `marker.rs` 借 `#[lang = "unsafe_cell"]`、`#[repr(transparent)]` 与 `!Freeze` 撤销 `&T` 上的 LLVM `noalias readonly` 假设并禁止置入 `.rodata` [[1]](https://doc.rust-lang.org/reference/interior-mutability.html)[[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell.rs)[[7]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/marker.rs)。它不解除 `&mut T` 独占性、显式 `!Sync` 且对 `T` 保持不变性 [[2]](https://doc.rust-lang.org/nomicon/aliasing.html)[[3]](https://doc.rust-lang.org/nomicon/subtyping.html)。
- **`Cell<T>` 不交出内部引用换取 0 B 开销，`RefCell<T>` 以 8 B `isize` 将借用检查延至运行期**：`Cell<T>` 在 Rust 1.37 补齐 `from_mut`/`as_slice_of_cells`，Rust 1.88 稳定 `Cell::update` 与 `const Cell`，Rust 1.91 稳定 `as_array_of_cells` [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell.rs)[[13]](https://blog.rust-lang.org/2019/08/15/Rust-1.37.0/)[[17]](https://blog.rust-lang.org/2025/06/26/Rust-1.88.0/)[[18]](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/)。`RefCell<T>` 对 1 B `u8` 放大至 16 B（+1,500.0%），守卫 `Ref`/`RefMut` 因 `rust#63787` 改存 `NonNull<T>` 规避参数级 `noalias` 误编译 [[20]](https://github.com/rust-lang/rust/issues/63787)。
- **`OnceCell`/`LazyCell` 与 `OnceLock`/`LazyLock` 在毒化与重入上完全分叉**：Rust 1.70 稳定 `OnceCell`/`OnceLock`（Rust 1.86 补 `wait`），Rust 1.80 稳定 `LazyCell`/`LazyLock`（Rust 1.89 补 `DerefMut`） [[14]](https://blog.rust-lang.org/2023/06/01/Rust-1.70.0/)[[15]](https://blog.rust-lang.org/2024/07/25/Rust-1.80.0/)[[16]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)[[30]](https://github.com/rust-lang/rust/blob/1.91.1/RELEASES.md)。Linux 下两者共用 4 B 四态 futex `Once`（`COMPLETE = 0`、`RUNNING = 1`、`POISONED = 2`、`INCOMPLETE = 3`、`QUEUED = 4`） [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/sync/once/futex.rs)；闭包 panic 时 `OnceLock` 永不毒化、`LazyLock` 永久毒化，而两者重入自身初始化均会直接自死锁 [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/once_lock.rs)[[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/lazy_lock.rs)[[19]](https://rust-lang.github.io/rfcs/2788-standard-lazy-types.html)。
- **嵌入式与百万级图可用 `TakeCell` 或 `GhostCell` 摆脱 `RefCell` 开销**：Tock OS（PLOS 2015 → APSys 2017 → SOSP 2017）在 64 KiB SRAM 无 MMU Cortex-M4 上改用零 `unsafe` `TakeCell<'a, T>`（0 B 标签、重入返 `None`），64 组驱动胶囊状态仅占 1.0 KiB（1.6% SRAM），较全量 `RefCell`（1.8 KiB）省去 75.0% 增幅 [[23]](https://tockos.org/papers/)[[24]](https://docs.tockos.org/tock_cells/)。`GhostCell`（ICFP 2021）用品牌令牌把每节点开销压至 0 B，100 万 `u64` 节点相对 `RefCell` 节省 7.6 MiB [[25]](https://plv.mpi-sws.org/rustbelt/ghostcell/)。
- **手写替代 `Cell` 与回调重入构成最高发线上故障**：不计数的定制 `Cell` 造出双重 `&mut`（`actix-service` `RUSTSEC-2020-0046`） [[26]](https://rustsec.org/advisories/RUSTSEC-2020-0046.html)；惰性 panic 路径误用 `unreachable_unchecked` 触发 UB（`once_cell` `RUSTSEC-2019-0017`） [[27]](https://rustsec.org/advisories/RUSTSEC-2019-0017.html)；持 `RefMut` 调外部回调反复引发崩溃（Deno `#25515`、Winit `#1476`） [[28]](https://github.com/denoland/deno/issues/25515)[[29]](https://github.com/rust-windowing/winit/issues/1476)。

沿着「结构、时序、成本、演进」四维，本篇落在单线程与一次写内部可变性层：剖析七大原语的结构布局与状态机时序，以 `calc/15.py` 复算 64/32 位体积放大、niche 与死锁耗时，并串起 Rust 1.0 至 1.91.1 演进（阅读地图对照《Rust 语言圣经》[[4]](https://github.com/sunface/rust-course) 与 Rustonomicon [[2]](https://doc.rust-lang.org/nomicon/aliasing.html)，细节以 Rust 1.91.1 源码与 Mara Bos 著述 [[5]](https://marabos.nl/atomics/basics.html) 核实）。边界：锁与通道归 [RS-13](./13-send-sync-mutex-channel.md)，原子序归 [RS-14](./14-atomics-memory-ordering.md)，`thread_local!` 归 [RS-16](./16-thread-tls-localkey.md)，`Rc`/`Arc` 归 [RS-18](./18-box-rc-arc-weak.md)，`MaybeUninit`/`union` 归 [RS-19](./19-unsafe-pointer-layout.md)，`variance` 归 [RS-02](./02-lifetimes-variance.md)，Go 对照见 [GS-14](https://zyaochen.github.io/go-source-scroll/14-sync-primitives/)。

![内部可变性十年演进：从基础单元走到标准惰性原语](assets/15-cell-unsafe-cell-interior-mut/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 裸转 `&T` 为 `*mut T` 写入为何在 Release 误编译 | `UnsafeCell` 语言项、`!Freeze`、`noalias readonly`、不变性 | `miri`、`rustc --emit=llvm-ir` |
| 第 2 章 | `Cell` 为何 0 B 税、`RefCell` 为何改存 `NonNull` | `#[repr(transparent)]`、`isize` 溢出单分支、`rust#63787` | `-Zprint-type-sizes`、`clippy` |
| 第 3 章 | `OnceLock`/`LazyLock` 毒化为何相反、重入为何死锁 | `Option` niche、Linux 4 B 四态 futex `Once`、`union Data` | `gdb`/`lldb` |
| 第 4 章 | 64 KiB 嵌入式或百万节点图不用 `RefCell` 怎么写 | Tock `TakeCell`/`MapCell`、`GhostCell` 品牌令牌 | `cargo bloat`、`cargo bench` |
| 第 5 章 | 真实项目踩过哪些 UB、崩溃与重入死锁 | Tock OS、`actix-service`、`once_cell`、Deno/Winit、推演 | `cargo audit`、`miri`、`gdb` |
| 第 6 章 | 值班碰到 `BorrowMutError` 或冷启动挂死怎么查 | 12 项静态门禁、体积核查与现场取证命令 | `clippy`、`rg`、`miri` |

---

## 第 1 章 · `UnsafeCell<T>` 底层契约：`#[repr(transparent)]`、`!Freeze` 与 LLVM `noalias` 边界

Rust 默认假定共享引用 `&T` 指向的字节在有效期内绝不改写——即便在 `unsafe` 中强转 `*mut T` 写入也构成未定义行为（UB） [[1]](https://doc.rust-lang.org/reference/interior-mutability.html)。让图缓存、引用计数、互斥锁、原子变量与惰性初始化在安全 Rust 里成立的唯一底层入口，是 `core::cell::UnsafeCell<T>`。

### 1.1 唯一合法的内部可变性原语：`#[lang = "unsafe_cell"]` 与 `!Freeze` 阻断

Rust 1.91.1 的 `library/core/src/cell.rs` 与 `library/core/src/marker.rs` 把 `UnsafeCell<T>` 声明为编译器直接识别的语言项，用两条负面 auto trait 划出边界 [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell.rs)[[7]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/marker.rs)：

```rust
// library/core/src/cell.rs & library/core/src/marker.rs (Rust 1.91.1 节选)
#[lang = "unsafe_cell"]
#[repr(transparent)]
#[rustc_pub_transparent]
pub struct UnsafeCell<T: ?Sized> { value: T }
impl<T: ?Sized> !Sync for UnsafeCell<T> {}

#[lang = "freeze"]
#[unstable(feature = "freeze", issue = "121675")]
pub unsafe auto trait Freeze {}
impl<T: PointeeSized> !Freeze for UnsafeCell<T> {}
```

编译器与 LLVM 代码生成的协作由三条规则锁死：

1. **`!Freeze` 撤销 `&T` 的只读与 `.rodata` 假设**：当类型 `T` 直接字段不含 `UnsafeCell` 时满足 `Freeze`，`rustc` 会给 `&T` 参数贴上 LLVM `noalias readonly`（允许寄存器缓存与死加载消除）并将 `const`/`static` 置入只读 `.rodata`。一旦任意深层字段含 `UnsafeCell`，外层类型即失去 `Freeze`，编译器撤除 `&T` 的 `readonly`/`noalias` 并将 `static` 放进可写 `.data`/`.bss`。
2. **仅撤销 `&T` 不可变，不撤销 `&mut T` 独占**：手握 `&UnsafeCell<T>` 拿到 `*mut T` 后，若同时造出两个活跃 `&mut T` 或同时存在 `&T` 与 `&mut T`，依然立刻构成 UB [[1]](https://doc.rust-lang.org/reference/interior-mutability.html)[[2]](https://doc.rust-lang.org/nomicon/aliasing.html)。
3. **对 `T` 强制不变性（invariant）与 `!Sync`**：`&UnsafeCell<T>` 可读可写，亚型规则等价于 `&mut T`，若协变会令短命引用写入长命槽位引发 UAF [[3]](https://doc.rust-lang.org/nomicon/subtyping.html)。它本身零同步故为 `!Sync`（保留 `Send`），强制所有跨线程容器先加原子或锁再 `unsafe impl Sync`（详见 [RS-13](./13-send-sync-mutex-channel.md) 第 1 章） [[5]](https://marabos.nl/atomics/basics.html)。

![UnsafeCell 是全部内部可变类型的唯一权限根](assets/15-cell-unsafe-cell-interior-mut/fig-02.svg)

因此，跳过 `UnsafeCell` 直接执行 `*(&x as *const i32 as *mut i32) = 2` 在 Debug 下看似能跑，开启 `--release` 后 LLVM 依据 `readonly` 常量折叠旧值，甚至在 `.rodata` 写入处触发 `SIGSEGV`。

### 1.2 `UnsafeCell` 零开销布局、演进里程碑与 `SyncUnsafeCell`

`#[repr(transparent)]` 保证 `UnsafeCell<T>` 与 `T` 拥有完全相同的大小与对齐，0 B 额外开销 [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell.rs)。`get(&self) -> *mut T` 仅做零指令强转 `self as *const UnsafeCell<T> as *const T as *mut T`。十年间其 API 持续消减构造非法临时引用的隐患：

| Rust 版本 | 稳定 API / 特性 | 解决的工程痛点 |
|---|---|---|
| Rust 1.0 | `new`、`get`、`into_inner` | 确立唯一内部可变语言项与 `*mut T` 出口 |
| Rust 1.32 | `const fn new`、`const fn get` | 支持在 `static`/`const` 内构造静态锁与原子 |
| Rust 1.50 | `get_mut(&mut self) -> &mut T` | 持有独占 `&mut` 时零 `unsafe` 免费解包 |
| Rust 1.56 | `raw_get(*const Self) -> *mut T` | 避免对 `MaybeUninit<UnsafeCell<T>>` 先造非法 `&UnsafeCell<T>` |
| Rust 1.83 | `const fn into_inner`、`const fn get_mut` | 补齐编译期常量消费与独占可变借用 |
| Rust 1.84 | `UnsafeCell::from_mut(&mut T)` | 原地将 `&mut T` 转为 `&mut UnsafeCell<T>` |
| Nightly (`#95439`) | `SyncUnsafeCell<T>`（`sync_unsafe_cell`） | 免样板 `Sync` 封装，替代 `static mut` [[22]](https://github.com/rust-lang/rust/issues/95439) |
| Nightly (`#136327`) | `as_ref_unchecked` / `as_mut_unchecked` / `replace` | 简化高频指针解引用并显式标注安全前提 |

初始化 `MaybeUninit<UnsafeCell<T>>` 时，写 `UnsafeCell::get(&*m.as_ptr())` 会因创建指向未初始化内存的引用而触发 UB，Rust 1.56 的 `UnsafeCell::raw_get(m.as_ptr())` 让操作全程停留在裸指针域。Rust 1.91.1 第 2476 行的 `SyncUnsafeCell<T>`（Nightly `#95439`）则在 `#[repr(transparent)]` 上叠加 `unsafe impl<T: ?Sized + Sync> Sync`，面向自管同步的无锁全局槽位 [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell.rs)[[22]](https://github.com/rust-lang/rust/issues/95439)。

---

## 第 2 章 · `Cell<T>` 与 `RefCell<T>`：零开销值替换 vs 运行期动态借用检查

在 `UnsafeCell<T>` 之上，Rust 1.0 给出两种单线程封装：`Cell<T>` 永不交出内部引用换取 0 B 税与零运行期分支；`RefCell<T>` 交出守卫引用，代价是每实例 1 机器字计数与运行期 panic 风险。

### 2.1 `Cell<T>`：无引用泄漏的零开销替换与切片投影

`library/core/src/cell.rs` 中 `Cell<T>` 仅用 `#[repr(transparent)]` 包裹 `UnsafeCell<T>`，显式 `!Sync` 且保留 `Send` [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell.rs)。常见误解是 `Cell` 只能包 `Copy` 类型；实际上只有 `get`、`update` 与比较 trait 要求 `T: Copy`，而 `set`、`replace`、`swap`、`into_inner` 面向任意非 `Copy` 类型（如 `String`/`Vec`），`take` 仅要求 `T: Default`。对 `Cell<Option<Vec<u8>>>`，用 `take()` 移出句柄修改再 `set(Some(buf))` 全程零堆分配且永不 panic。

`Cell<T>` 零检查仍安全的理由简洁明了：`!Sync` 锁死单线程，且任何 `&self` 方法都不产出 `&T`/`&mut T`，函数内短暂构造的 `&mut *self.value.get()` 绝不与外部引用别名冲突。唯一的运行期 panic 边界在 `Cell::swap(&self, other: &Self)`：`rust-lang/rust#80778` 指出 `unsafe` 可造出部分重叠的 `&Cell<[i32; 2]>`，直接 `ptr::swap` 会导致非 `Copy` 元素双析构；Rust 1.91.1 第 459–484 行在 `ptr::eq` 之后用 `abs_diff >= size_of::<T>()` 判非重叠，部分重叠即 panic [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell.rs)[[21]](https://github.com/rust-lang/rust/issues/80778)。

依托 `#[repr(transparent)]`，`Cell` 在后续版本补齐了投影与原地更新能力：

- **Rust 1.37**：稳定 `Cell::from_mut(&mut T) -> &Cell<T>` 与 `Cell<[T]>::as_slice_of_cells(&self) -> &[Cell<T>]` [[13]](https://blog.rust-lang.org/2019/08/15/Rust-1.37.0/)，支持把 `&mut [T]` 零拷贝投影为可交叉索引读写的单元切片；
- **Rust 1.88**：稳定 `Cell::update(&self, f)` 并将 `get`/`replace`/`get_mut`/`from_mut`/`as_slice_of_cells` 稳定为 `const fn` [[17]](https://blog.rust-lang.org/2025/06/26/Rust-1.88.0/)；
- **Rust 1.91**：稳定 `const fn Cell<[T; N]>::as_array_of_cells(&self) -> &[Cell<T>; N]` [[18]](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/)。

### 2.2 `RefCell<T>` 的 `isize` 借用状态机与 `BorrowRef` 溢防技巧

需要原地借出 `&mut HashMap` 等大结构时，`RefCell<T>` 把借用规则移到运行期。Rust 1.91.1 `library/core/src/cell.rs` 的核心字段与状态定义如下 [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell.rs)：

```rust
// library/core/src/cell.rs (Rust 1.91.1 节选)
pub struct RefCell<T: ?Sized> {
    borrow: Cell<BorrowCounter>,
    #[cfg(feature = "debug_refcell")]
    borrowed_at: Cell<Option<&'static crate::panic::Location<'static>>>,
    value: UnsafeCell<T>,
}
type BorrowCounter = isize;
const UNUSED: BorrowCounter = 0;
const fn is_writing(x: BorrowCounter) -> bool { x < UNUSED }
const fn is_reading(x: BorrowCounter) -> bool { x > UNUSED }
```

单个有符号 `isize` 编码三态：`0`（`UNUSED`）空闲；正数记录活跃 `Ref` 数量（64 位上限 $`2^{63} - 1 = 9{,}223{,}372{,}036{,}854{,}775{,}807`$，32 位上限 $`2^{31} - 1 = 2{,}147{,}483{,}647`$，`calc/15.py` 复算）；负数记录活跃 `RefMut` 数量——首次 `borrow_mut()` 置 `-1`，经 `RefMut::map_split` 拆成互不重叠的子可变借用时递减至 `-2, -3, ...`（下限 `isize::MIN`），全部守卫 `Drop` 归零后方恢复空闲。

源码第 1423 行 `BorrowRef::new` 用一行单分支同时拦截「正在写」与「`mem::forget` 恶意泄漏触发的计数器回绕」 [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell.rs)：

```rust
const fn new(borrow: &'b Cell<BorrowCounter>) -> Option<BorrowRef<'b>> {
    let b = borrow.get().wrapping_add(1);
    if !is_reading(b) { None } else { borrow.replace(b); Some(BorrowRef { borrow }) }
}
```

因为 RFC 1066 允许安全代码反复 `mem::forget(cell.borrow())`，若不拦截 `isize::MAX + 1`，回绕成负值会破坏别名不变量。执行 `wrapping_add(1)` 后判 `!is_reading(b)` 时，写态（`< 0`）加 1 仍 $`\le 0`$，而 `isize::MAX` 二补码回绕到 `isize::MIN < 0` 同样落入 `!is_reading(b)`，两条路径均不修改计数器直接返回 `None`。`Ref::clone` 与 `BorrowRefMut::clone` 则分别以 `assert!(borrow != MAX/MIN)` 守门。

此外，Rust 1.13 稳定 `try_borrow`/`try_borrow_mut`，Rust 1.24 稳定 `replace`/`swap`，Rust 1.35 稳定 `replace_with`；`get_mut(&mut self)` 跳过动态检查但不会清理泄漏计数（清零需 Nightly `undo_leak`）。开启 `debug_refcell` 特性后，`borrowed_at` 借 `#[track_caller]` 把最早未释放借用点行号打印进错误信息，大幅加速线上排查。

![RefCell 的 isize 借用状态机：读增写减与溢出拦截](assets/15-cell-unsafe-cell-interior-mut/fig-03.svg)

### 2.3 `Ref`/`RefMut` 守卫的 `NonNull<T>` 改造（`#63787`）与单线程体积算术

Rust 1.91.1 中 `Ref<'b, T>` 与 `RefMut<'b, T>` 内部均不存 `&'b T`/`&'b mut T`，而改存 `NonNull<T>`（`RefMut` 另加 `PhantomData<&'b mut T>` 恢复不变性），并标注 `#[must_not_suspend]` 提醒异步代码不要跨 `.await` 持守卫 [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell.rs)：

```rust
// library/core/src/cell.rs (Rust 1.91.1 节选)
#[must_not_suspend = "holding a RefMut across suspend points can cause BorrowErrors"]
pub struct RefMut<'b, T: ?Sized + 'b> {
    value: NonNull<T>,
    borrow: BorrowRefMut<'b>,
    marker: PhantomData<&'b mut T>,
}
```

这次改造源自 2019 年 8 月 Ralf Jung 报告的 `rust-lang/rust#63787` [[20]](https://github.com/rust-lang/rust/issues/63787)。当守卫旧实现持有 `&'b T` 并作为值参数传给 `fn break_it(rc: &RefCell<i32>, r: Ref<'_, i32>)` 时，`rustc` 为展平后的引用参数贴上 LLVM `noalias readonly`，其语义覆盖整个函数体直至返回；若函数内提前 `drop(r); *rc.borrow_mut() = 2;`，逻辑借用虽已归零，LLVM 仍按全函数只读优化，导致安全 Rust 误编译。2022 年 7 月改为 `NonNull<T>` 后，守卫参数不再携带 `noalias`，仅在 `Deref`/`DerefMut` 时按需铸出短生命周期引用 [[20]](https://github.com/rust-lang/rust/issues/63787)。

按 `calc/15.py` 复算 64 位平台 Rust 1.91.1 布局：

| 类型（64 位平台，Rust 1.91.1） | 净载荷 | 总大小 | 元数据+填充开销 | 布局组成 |
|---|---:|---:|---:|---|
| `UnsafeCell<u8>` / `Cell<u8>` | 1 B | 1 B | +0 B (+0.0%) | `#[repr(transparent)]` |
| `UnsafeCell<u64>` / `Cell<u64>` | 8 B | 8 B | +0 B (+0.0%) | `#[repr(transparent)]` |
| `Cell<String>` | 24 B | 24 B | +0 B (+0.0%) | `#[repr(transparent)]`，3 机器字 |
| `RefCell<u8>` | 1 B | 16 B | +15 B (+1,500.0%) | 8 B `isize` + 1 B `u8` + 7 B 填充 |
| `RefCell<u64>` | 8 B | 16 B | +8 B (+100.0%) | 8 B `isize` + 8 B `u64` |
| `RefCell<String>` | 24 B | 32 B | +8 B (+33.3%) | 8 B `isize` + 24 B `String` |
| `RefCell<u64>`（`debug_refcell`） | 8 B | 24 B | +16 B (+200.0%) | 8 B `isize` + 8 B `Location` + 8 B `u64` |
| `Ref<'_, u64>` / `RefMut<'_, u64>` | 8 B | 16 B | +8 B (+100.0%) | 8 B `NonNull<u64>` + 8 B `&Cell<isize>` |
| `Ref<'_, [u8]>` / `RefMut<'_, [u8]>` | 16 B | 24 B | +8 B (+50.0%) | 16 B 胖 `NonNull<[u8]>` + 8 B `&Cell<isize>` |

64 位上 8 B `isize` 会把对齐拉到 8 B：`RefCell<u8>` 放大至 16 B（16.0×，+1,500.0%），100 万个 `RefCell<u8>` 占用 15.3 MiB，而 `Cell<u8>` 仅 1.0 MiB。

![64 位平台 Cell、RefCell 与守卫内存布局剖面](assets/15-cell-unsafe-cell-interior-mut/fig-04.svg)

---

## 第 3 章 · 一次性与惰性初始化：`OnceCell`、`OnceLock`、`LazyCell` 与 `LazyLock`

许多对象仅需「运行期首次写一次，此后终身只读共享 `&T`」。Rust 1.70 与 Rust 1.80 经 RFC 2788 将 `OnceCell`/`OnceLock` 与 `LazyCell`/`LazyLock` 纳入标准库，终结了对 `lazy_static` 与 `once_cell` 外部依赖的刚性需求 [[14]](https://blog.rust-lang.org/2023/06/01/Rust-1.70.0/)[[15]](https://blog.rust-lang.org/2024/07/25/Rust-1.80.0/)[[19]](https://rust-lang.github.io/rfcs/2788-standard-lazy-types.html)。

### 3.1 单线程 `OnceCell` 与 `LazyCell`：零锁 niche 优化与重入即 Panic

`core::cell::OnceCell<T>`（Rust 1.70 稳定，位于 `library/core/src/cell/once.rs`）仅含单个字段 `inner: UnsafeCell<Option<T>>` 与 `!Sync` [[8]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell/once.rs)。复用 `Option<T>` 让 `OnceCell<Box<u64>>`（8 B）与 `OnceCell<String>`（24 B）凭借空指针 niche 实现 0 B 标签开销。`set(val)` 接受现成值并返回 `Result<(), T>`，`get_or_init(f)` 按需调用标为 `#[cold]` 的 `try_init`；若闭包 `f` 重入并提前写入了同一槽位，`try_insert` 失败随即触发 `panic!("reentrant init")` [[8]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell/once.rs)。

`core::cell::LazyCell<T, F = fn() -> T>`（Rust 1.80 稳定，Rust 1.89 经 PR `#129334` 稳定 `DerefMut`，位于 `library/core/src/cell/lazy.rs`）把初始化函数内嵌为 `UnsafeCell<State<T, F>>`（`enum State { Uninit(F), Init(T), Poisoned }`） [[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell/lazy.rs)[[30]](https://github.com/rust-lang/rust/blob/1.91.1/RELEASES.md)。其冷路径 `really_init` 在调用 `f()` 前先执行 `mem::replace(state, State::Poisoned)`，成功后改用裸指针 `this.state.get().write(State::Init(data))` 覆写：一招同时达成「`f()` panic 即永久毒化」与「`f()` 重入立刻命中 `Poisoned` 并 panic」 [[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell/lazy.rs)。

### 3.2 多线程 `OnceLock` 与 `LazyLock`：`Once` 四态 futex、毒化分叉与重入死锁

多线程版本 `std::sync::OnceLock<T>`（Rust 1.70，Rust 1.86 补 `wait()`）与 `std::sync::LazyLock<T, F = fn() -> T>`（Rust 1.80，Rust 1.89 补 `DerefMut`）放弃 `Option`/`enum` 判别符，改用 `std::sync::Once` 同步 [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/once_lock.rs)[[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/lazy_lock.rs)[[16]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)：

```rust
// library/std/src/sync/once_lock.rs & lazy_lock.rs (Rust 1.91.1 节选)
pub struct OnceLock<T> {
    once: Once,
    value: UnsafeCell<MaybeUninit<T>>,
    _marker: PhantomData<T>, // 让 dropck 感知 Drop 路径会析构 T
}
union Data<T, F> { value: ManuallyDrop<T>, f: ManuallyDrop<F> }
pub struct LazyLock<T, F = fn() -> T> {
    once: Once,
    data: UnsafeCell<Data<T, F>>,
}
```

Linux 下 `library/std/src/sys/sync/once/futex.rs` 仅占 4 B `Futex`（macOS 为 `queue.rs` 的 8 B `AtomicPtr` 栈链表），低 3 位编码全量协议 [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/sync/once/futex.rs)：`COMPLETE = 0`（全零加速热路径 `load(Acquire) == 0` 单指令判零）、`RUNNING = 1`、`POISONED = 2`、`INCOMPLETE = 3` 与 `QUEUED = 4`。初始化结束由 `CompletionGuard::drop` 原子 `swap(..., Release)`，仅在 `QUEUED` 置位时调 `futex_wake_all`，无竞争零系统调用。

![Linux Once 四态 futex 机：OnceLock 重试与 LazyLock 毒化](assets/15-cell-unsafe-cell-interior-mut/fig-05.svg)

共用 `Once` 底座之下，两原语存在两条高危语义分叉：

1. **Panic 毒化语义完全相反**：`OnceLock::initialize` 调 `call_once_force` 忽略毒化，闭包 panic 后细胞保持未初始化，后续线程可换新闭包重试（Nightly `get_or_try_init` 返回 `Err` 亦调 `p.poison()` 回退可重试态） [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/once_lock.rs)。`LazyLock::force` 在执行前已通过 `ManuallyDrop::take(&mut data.f)` 移出唯一闭包 `f`，一旦 panic 无闭包可重跑，遂进入永久不可恢复毒化，后续解引用一律 panic [[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/lazy_lock.rs)。
2. **重入初始化静默自死锁**：线程 1 在闭包内直接或间接再次访问同一 `OnceLock`/`LazyLock` 时，`sys/sync/once/futex.rs` 见到 `RUNNING (1)` 无法识别调用者即自身，遂置 `QUEUED (4)`（变为 `5`）并进入 `futex_wait` 永久阻塞等待自己唤醒自己 [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/sync/once/futex.rs)[[19]](https://rust-lang.github.io/rfcs/2788-standard-lazy-types.html)。

### 3.3 四原语的体积几何与 `Send`/`Sync` 泛型约束

按 `calc/15.py` 复算 64 位布局（默认 `F = fn() -> T` 占 8 B）：

| 类型（64 位平台，Rust 1.91.1） | 净载荷 | 总大小 | 额外开销 | 布局来源 |
|---|---:|---:|---:|---|
| `OnceCell<u64>` | 8 B | 16 B | +8 B | `Option<u64>`：1 B 标签 + 7 B 填充 + 8 B |
| `OnceCell<Box<u64>>` / `<String>` | 8 B / 24 B | 8 B / 24 B | +0 B | `Option` 空指针 niche，零标签 |
| `OnceLock<u8>`（Linux / macOS） | 1 B | 8 B / 16 B | +7 B / +15 B | 4 B futex 或 8 B 队列 + 1 B `u8` + 填充 |
| `OnceLock<Box<u64>>`（Linux） | 8 B | 16 B | +8 B | 4 B `Once` + 4 B 填充 + 8 B `MaybeUninit`（无 niche） |
| `OnceLock<String>`（Linux） | 24 B | 32 B | +8 B | 4 B `Once` + 4 B 填充 + 24 B `String` |
| `LazyCell<String>` | 24 B | 32 B | +8 B | `enum State`：1 B 标签 + 7 B 填充 + 24 B |
| `LazyLock<String>`（Linux） | 24 B | 32 B | +8 B | 4 B `Once` + 4 B 填充 + 24 B `union`（`Once` 作判别符） |
| `LazyLock<u64>`（Linux / macOS） | 8 B | 16 B / 16 B | +8 B | 4 B+4 B 填充或 8 B 队列 + 8 B `union` |

约束上，`OnceLock<T>: Sync` 要求 `T: Send + Sync`（线程 B 可写入而线程 A 析构），`LazyLock<T, F>: Sync` 要求 `T: Send + Sync` 且仅需 `F: Send`（源码不产出 `&F`） [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/once_lock.rs)[[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/lazy_lock.rs)。另需防范把 `LazyLock` 错写成 `const`——`const` 每次使用均内联新实例导致闭包反复重跑。

![七大内部可变原语横向对照：布局、检查时机与重入后果](assets/15-cell-unsafe-cell-interior-mut/fig-06.svg)

---

## 第 4 章 · 静态权限分离与设计取舍：Tock `TakeCell`、`GhostCell` 与线程边界

在 64 KiB 无 MMU 嵌入式内核与百万级节点图两类场景下，`RefCell` 的每实例 1 机器字计数与运行期 panic 均会触碰硬天花板。

### 4.1 单线程零 panic 替代方案：Tock `TakeCell`/`MapCell` 与 `GhostCell` 品牌令牌

嵌入式内核 Tock 在 `tock_cells` 中验证了零 `unsafe` 方案：`TakeCell<'a, T>` 仅包裹 `Cell<Option<&'a mut T>>` [[24]](https://docs.tockos.org/tock_cells/)：

```rust
// tock_cells/src/take_cell.rs 精简原型
pub struct TakeCell<'a, T: 'a + ?Sized> { val: Cell<Option<&'a mut T>> }
impl<'a, T: ?Sized> TakeCell<'a, T> {
    pub fn take(&self) -> Option<&'a mut T> { self.val.replace(None) }
    pub fn map<F, R>(&self, f: F) -> Option<R> where F: FnOnce(&mut T) -> R {
        self.take().map(|v| { let r = f(v); self.val.replace(Some(v)); r })
    }
}
```

它移交可变引用而非拷贝整个 DMA 缓冲，利用空指针 niche 保持 0 B 额外标签；中断或回调重入 `map()` 时槽位已空，稳定返回 `None` 而绝不 panic。对拥有所有权的值，Tock 提供 `MapCell<T>`（`UnsafeCell<MaybeUninit<T>>` + 1 B `MapCellState`，32 位下 `MapCell<u8>` 占 2 B、`MapCell<u32>` 占 8 B），同样重入返 `None` [[24]](https://docs.tockos.org/tock_cells/)。

面向超大规模图，ICFP 2021 论文《GhostCell: Separating Permissions from Data in Rust》（Yanovski、Dang、Jung、Dreyer，DOI `10.1145/3473597`，Coq / RustBelt 机械化证明）彻底拆离数据与权限 [[25]](https://plv.mpi-sws.org/rustbelt/ghostcell/)：`GhostCell<'id, T>` 仅 `#[repr(transparent)]` 包裹 `UnsafeCell<T>` 与零大小不变品牌，每节点净增 0 B；整张图共享一枚经二阶生命周期 `GhostToken::new(|token| ...)` 铸造的唯一令牌 `GhostToken<'id>`，调用 `cell.borrow(&token)` / `borrow_mut(&mut token)` 全部在编译期静态检查，实现 0 B 内存税与 0 ns 运行期分支。

按 `calc/15.py` 复算 64 位下 1,000,000 个节点内存占用：

| 100 万节点方案（64 位） | 载荷 `u8` (1 B) | 载荷 `u64` (8 B) | 载荷 `[u8; 64]` (64 B) | 运行期借用分支 |
|---|---:|---:|---:|---|
| `Cell<T>` / `GhostCell<'id, T>` | 1.0 MiB (+0.0%) | 7.6 MiB (+0.0%) | 61.0 MiB (+0.0%) | 无（0 次） |
| `RefCell<T>`（默认构建） | 15.3 MiB (+1,500.0%) | 15.3 MiB (+100.0%) | 68.7 MiB (+12.5%) | 每次读/写 2 次计数改写 |
| `RefCell<T>`（`debug_refcell`） | — | 22.9 MiB (+200.0%) | — | 另加首次借用 `Location` 写入 |

![百万节点图与 64 KiB MCU 场景下的容器体积开销对比](assets/15-cell-unsafe-cell-interior-mut/fig-07.svg)

### 4.2 内部可变性的选型边界：何时停在单线程，何时升级 `Atomic` / `Mutex`

按「线程域 → 写入次数 → 载荷特征 → 重入风险」切清边界即可拦截绝大部分误用：

1. **跨线程共享一律离开 `core::cell`**：标量计数选 `Atomic*`（[RS-14](./14-atomics-memory-ordering.md)），全局一次写选 `OnceLock`（需传参或失败重试）或 `LazyLock`（无参 `static`），复合临界区选 `Mutex`/`RwLock`（[RS-13](./13-send-sync-mutex-channel.md)）。
2. **每线程隔离可变状态走 `thread_local!` + `Cell`/`RefCell`**：脱离跨线程缓存行乒乓（[RS-16](./16-thread-tls-localkey.md)）。
3. **单线程内优先 `Cell`/`OnceCell`，最后才用 `RefCell`**：标量或可 `take()` 的缓冲首选 `Cell`/`TakeCell`；仅在原地借出 `&mut` 且守卫不跨越任何回调或 `.await` 时用 `RefCell`；百万节点单根图评估 `GhostCell`。

![内部可变性选型决策树：先定线程域再定 Copy 与重入](assets/15-cell-unsafe-cell-interior-mut/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：嵌入式选型、手写 `Cell` 越界与重入崩溃/死锁

内部可变性把编译器静态检查让渡给运行期或人工契约，现实工程由此反复遭遇嵌入式体积超标、手写 `unsafe` 越界、回调重入崩溃与循环初始化死锁四类故障。

### 5.1 【公开事故】Tock OS 在 64 KiB Cortex-M 微控制器上放弃 `RefCell` 改建 `TakeCell`（2015–2017）

- **背景与症状**：2015 年 10 月，斯坦福、UC Berkeley 与密歇根大学团队在 PLOS 2015《Ownership is Theft: Experiences Building an Embedded OS in Rust》报告，于 64 KiB SRAM、无 MMU、单栈无内核堆的 Cortex-M 上开发嵌入式 OS Tock 时，外设驱动异步回调环与 Rust 仿射所有权剧烈冲突，团队一度提议修改语言增加「execution contexts」 [[23]](https://tockos.org/papers/)。
- **根因**：驱动胶囊共享内核栈并经 `&'a Driver` 互相注册回调。若全量使用 `RefCell<T>`，32 位 ARM 上每个字段都要叠加 4 B `isize` 与对齐填充——按 `calc/15.py` 对 SOSP 2017 图 7 的 `Isl29035` 驱动（`State` 1 B、`Option<&Client>` 4 B、`&'static mut [u8]` 8 B）复算，`Cell` + `TakeCell` 仅占 16 B/胶囊，64 组共 1.0 KiB（1.6% SRAM）；全换 `RefCell` 升至 28 B/胶囊、共 1.8 KiB（2.7% SRAM，+75.0%），且中断重入直接 panic 并拖入大块格式化代码。
- **处置**：团队在 APSys 2017《The Case for Writing a Kernel in Rust》与 SOSP 2017《Multiprogramming a 64 kB Computer Safely and Efficiently》发表自我修正，撤回改语言主张，在标准 Rust 下组合 `Cell` 与零 `unsafe` `TakeCell<'a, T>`（后补 `MapCell`/`OptionalCell`），如 `Isl29035` 用 `Cell<State>`、`Cell<Option<&'a AmbientLightClient>>` 与 `TakeCell<'static, [u8]>` 做到零拷贝且重入返 `None` [[23]](https://tockos.org/papers/)[[24]](https://docs.tockos.org/tock_cells/)。
- **遗留与教训**：面对回调环与严苛内存预算，在库层定制「取出即空」的窄语义 Cell 远优于堆砌 `RefCell`。

### 5.2 【公开事故】`actix-service` 手写 `Cell` 多重 `&mut` 越界（`RUSTSEC-2020-0046`）与 `once_cell` 毒化 UB（`RUSTSEC-2019-0017`）

- **时间与症状**：2020 年 1 月 8 日 `actix-service < 1.0.6` 被报告 `RUSTSEC-2020-0046`（`CVE-2020-35899`，CVSS 5.5 Medium） [[26]](https://rustsec.org/advisories/RUSTSEC-2020-0046.html)：其定制 `Cell<T>` 允许安全代码重复拿到指向同地址的多个 `&mut T`，触发 UAF 与内存破坏。更早的 2019 年 9 月 1 日，`once_cell 0.2.5..1.0.0` 被报告 `RUSTSEC-2019-0017`（`CVE-2019-16141`，CVSS 7.5 High） [[27]](https://rustsec.org/advisories/RUSTSEC-2019-0017.html)：`Lazy` 首次初始化 panic 被 `catch_unwind` 截获后，第二次解引用执行 `unreachable_unchecked()` 引发 UB。
- **根因**：`actix-service` 在 `Rc<UnsafeCell<T>>` 上手写不跟踪活跃借用的 `get_mut(&self) -> &mut T`，直接击穿「`UnsafeCell` 不解除 `&mut T` 独占性」红线。`once_cell` 则在首次 `force()` 用 `.take()` 移走闭包后误以为空分支不可达而写 `unreachable_unchecked()`，忽略了 `panic = "unwind"` 下二次解引用的合法路径。
- **处置**：2020 年 7 月 19 日 `actix-net` 合并 PR `#158` 删除自研 `Cell` 改用 `Rc<RefCell<T>>`（`1.0.6` 修复） [[26]](https://rustsec.org/advisories/RUSTSEC-2020-0046.html)；`once_cell` 当日关闭 `#46` 并于 `1.0.1` 改为显式毒化 panic [[27]](https://rustsec.org/advisories/RUSTSEC-2019-0017.html)，该设计随后直接沉淀为 Rust 1.80 `LazyCell`/`LazyLock` 的不可恢复毒化态。
- **遗留与教训**：勿为省 8 B 计数手写无追踪 `UnsafeCell` 封装；涉及用户闭包且支持展开时不得在状态机冷分支使用 `unreachable_unchecked()`。同类借用拆分与 variance 越界（`cell-project`/`qcell`/`self_cell`/`rand`）详见 [RS-01](./01-ownership-borrow-nll.md) 与 [RS-02](./02-lifetimes-variance.md)。

### 5.3 【公开事故】Deno 2.0 调试器重入 `RefCell` 崩溃（2024-09）与 Winit Web 事件环重入崩溃（2020-02）

- **时间与症状**：2024 年 9 月 8 日 Deno `2.0.0-rc.1` 曝出 `denoland/deno#25515`：`--inspect-brk --strace-ops` 挂接调试器时在 `runtime/ops/os/mod.rs` 抛出 `already borrowed: BorrowMutError` 崩溃 [[28]](https://github.com/denoland/deno/issues/25515)。2020 年 2 月 19 日窗口库 Winit `0.21.0`（`rust-windowing/winit#1476`）在 Web (`web-sys`) 后端的 `handle_event` 抛出同名 panic 终止浏览器 WASM 应用 [[29]](https://github.com/rust-windowing/winit/issues/1476)。
- **根因**：两起事故均将 `RefMut` 守卫跨过了外部回调边界。Deno 持有 `Rc<RefCell<OpState>>` 可变借用期间，调试器断点钩子（`op_require_break_on_next_statement`）同步重入运行时 op 再度 `borrow_mut()` 撞上 `-1`；Winit 则在持有状态 `RefMut` 时调用户回调 `(runner.event_handler)(event, control)`，浏览器 DOM 同步触发新事件重入 `handle_event`。
- **处置**：Deno 于 2024 年 9 月 10 日合并 PR `#25537` 标记 op 可重入并在交权给调试器前释放 `OpState` 借用 [[28]](https://github.com/denoland/deno/issues/25515)；Winit 于 2020 年 4 月 11 日合并 PR `#1512`（`0.22.1`），先队列化或显式 `drop` 守卫再派发用户回调 [[29]](https://github.com/rust-windowing/winit/issues/1476)。
- **遗留与教训**：`RefMut` 绝不跨越任意外部回调、trait 分派或事件钩子，读写完毕即用词法块或 `drop(guard)` 归零计数。

### 5.4 【示意】`LazyLock` 循环初始化死锁与 `RefCell` 重入崩溃四原语对照推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/15.py` 复算得出）。

设某 8 线程 HTTP 服务（稳态 200 req/s，平均到达间隔 5.0 ms）定义两个全局惰性对象：`static CONFIG: LazyLock<Config>` 在初始化闭包里调用 `*METRICS` 记录启动打点，而 `static METRICS: LazyLock<Metrics>` 在初始化闭包里读取 `*CONFIG` 采样率。代码零 `unsafe`、编译零警告，但冷启动收到首批流量时将按以下时序锁死：

1. `t = 0.0 ms`：Worker 1 解引用 `*CONFIG`，对 Linux 4 B `Once` 执行 CAS（`3 -> 1`）进入 `RUNNING`；
2. 闭包内访问 `*METRICS`，Worker 1 再将 `METRICS` 置为 `RUNNING (1)`；
3. `METRICS` 闭包回读 `*CONFIG`，见状态 `1`，`sys/sync/once/futex.rs` 置 `QUEUED (4)`（变为 `5`）并调 `futex_wait` 永久阻塞自身；
4. 其余 7 个 Worker 在 $`7 / 200 = 35.0\ \text{ms}`$ 内相继触碰 `*CONFIG`/`*METRICS` 并全部挂死在 `futex_wait`，线程池 100.0% 冻结；
5. 进程维持 0.0% CPU 且无任何 panic 堆栈，直至存活探针（3 次 × 10 s = 30.0 s）触发重启，单轮丢弃 $`200 \times 30.0 = 6{,}000`$ 个请求。

同一重入路径在四种原语下的表现截然不同：

| 内部可变原语 | 重入发生时的精确机制 | 失败形态 | 排障可见性 |
|---|---|---|---|
| `RefCell::borrow_mut` | `BorrowCounter == -1`，`BorrowRefMut::new` 返 `None` | 立即 `panic!("already borrowed: BorrowMutError")` | 极高（带栈回溯） |
| `OnceCell::get_or_init` | `try_insert` 发现槽位已占 | 立即 `panic!("reentrant init")` | 极高（带栈回溯） |
| `LazyCell::force` | `really_init` 已预先置 `State::Poisoned` | 立即 `panic!("LazyCell instance has previously been poisoned")` | 极高（带栈回溯） |
| `OnceLock` / `LazyLock` | `Once::call` 见 `RUNNING (1)`，置 `QUEUED (4)` 后 `futex_wait` | 永久挂死（无 panic、0.0% CPU） | 极低（需抓线程栈） |

![同一重入路径下 RefCell 崩溃与 LazyLock 永久死锁对照](assets/15-cell-unsafe-cell-interior-mut/fig-09.svg)

---

## 第 6 章 · Runbook：内部可变性排障、静态门禁与压测核查清单

- [ ] **CI 静态拦阻跨 `.await` 持有 `RefCell` 守卫**：异步工程将 `clippy::await_holding_refcell_ref` 设为 `deny`（阈值 = 0），防任务切换引发 `BorrowMutError`。命令：`cargo clippy --all-targets -- -D clippy::await_holding_refcell_ref`。机制：第 2.3 节 [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell.rs)。
- [ ] **拦截依赖树中的 `UnsafeCell` / `once_cell` 历史内存漏洞**：发版门禁拦截 `actix-service < 1.0.6`、`once_cell < 1.0.1` 与任意 `#unsound` 通告（阈值 = 0）。命令：`cargo audit --deny warnings && cargo tree -p once_cell -p actix-service`。事故：`RUSTSEC-2020-0046` [[26]](https://rustsec.org/advisories/RUSTSEC-2020-0046.html)、`RUSTSEC-2019-0017` [[27]](https://rustsec.org/advisories/RUSTSEC-2019-0017.html)。
- [ ] **清零误写成 `const` 的 `LazyLock` / `OnceLock`**：扫描 `const ... : (LazyLock|OnceLock)`（阈值 = 0），统一改 `static` 防闭包反复重跑。命令：`rg -n "const\s+[A-Z0-9_]+\s*:\s*(std::sync::)?(LazyLock|OnceLock)" src/`。机制：第 3.3 节 [[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/lazy_lock.rs)。
- [ ] **取证冷启动 0.0% CPU 挂死的 `LazyLock` / `OnceLock` 重入死锁**：启动 > 10 s 无响应且 CPU < 1.0% 时先采全线程栈再重启；单线程栈同时出现两个 `lazy_lock`/`once_lock` 帧且停在 `futex_wait` 即确诊循环初始化。命令：`gdb -batch -ex "thread apply all bt" -p <PID> | rg -n -C 6 "lazy_lock|once_lock|once::futex"`。推演：第 5.4 节 [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/sync/once/futex.rs)。
- [ ] **用 `debug_refcell` 定位 `BorrowMutError` 的最早未释放借用点**：偶发 `RefCell already borrowed` 难以定位外层借用者时，在预发/单测对 `core` 开 `debug_refcell` 重编，直接打印首次借用文件行号。命令：`RUSTFLAGS="--cfg debug_refcell" cargo +nightly test -Z build-std=core,alloc,std`。事故：Deno `#25515` [[28]](https://github.com/denoland/deno/issues/25515)、Winit `#1476` [[29]](https://github.com/rust-windowing/winit/issues/1476)。
- [ ] **审计 `borrow_mut()` 作用域绝不跨越外部回调**：审查 `.borrow_mut()` 调用点，守卫作用域建议 ≤ 10 行且在调回调或 trait 分派前显式 `drop(guard)`，入口不确定时换 `try_borrow_mut()`。命令：`rg -n "\.borrow_mut\(\)" src/`。事故：Deno `#25515` [[28]](https://github.com/denoland/deno/issues/25515)、Winit `#1476` [[29]](https://github.com/rust-windowing/winit/issues/1476)。
- [ ] **审计全部 `UnsafeCell::get()` 与 `&T -> *mut T` 强转**：核查是否包裹 `UnsafeCell`、是否存在双重 `&mut` 别名，缺 `// SAFETY:` 证明阈值 = 0。命令：`rg -n "UnsafeCell|as \*mut" src/`。事故：`RUSTSEC-2020-0046` [[26]](https://rustsec.org/advisories/RUSTSEC-2020-0046.html)。
- [ ] **CI 运行 Miri + Tree Borrows 校验自定义内部可变结构**：涉及手写 `UnsafeCell`/`MaybeUninit` 封装时跑 Miri，检出任意 aliasing / uninit UB（阈值 = 0）即阻断合入。命令：`MIRIFLAGS="-Zmiri-tree-borrows" cargo +nightly miri test`。机制：第 1.1/2.3 节 [[20]](https://github.com/rust-lang/rust/issues/63787)。
- [ ] **核查大规模图与热点结构是否误包 `RefCell<小标量>`**：跑 `-Zprint-type-sizes`，单类型因 `RefCell` 带来额外体积 > 50.0%（如 `RefCell<u8>` +1,500.0%）时换为 `Cell`、`TakeCell` 或 `GhostCell`。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release 2>&1 | rg -n "RefCell|OnceLock|LazyLock"`。算例：`calc/15.py`。
- [ ] **治理 `LazyLock` 初始化闭包的不可恢复毒化风险**：初始化涉及网络、磁盘或可失败解析时，将 `LazyLock` 换为 `OnceLock`（支持重试）避免瞬时失败永久毒化全局静态量。命令：`rg -n "LazyLock::new" src/`。机制：第 3.2 节 [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/once_lock.rs)[[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/lazy_lock.rs)。
- [ ] **以 `Cell::from_mut` / `as_slice_of_cells` 替代切片级 `Vec<RefCell<T>>`**：单线程内交叉修改切片元素时采用 Rust 1.37+ `as_slice_of_cells` 或 Rust 1.91+ `as_array_of_cells` 消除每元素 8 B 计数。命令：`rg -n "Vec<RefCell<|\[RefCell<" src/`。机制：第 2.1 节 [[13]](https://blog.rust-lang.org/2019/08/15/Rust-1.37.0/)[[18]](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/)。
- [ ] **监控无 MMU 嵌入式构建的 SRAM 与 panic 代码体积**：对 Cortex-M 等 `no_std` 目标跑 `cargo bloat` 与 `calc/15.py`，状态单元占 SRAM > 5.0% 或拉入 `core::fmt::write` 时将 `RefCell` 迁至 `Cell`/`TakeCell`/`MapCell`。命令：`cargo bloat --release --crates -n 30 && python3 calc/15.py`。案例：Tock OS [[23]](https://tockos.org/papers/)[[24]](https://docs.tockos.org/tock_cells/)。

---

## 延伸阅读

本书相邻篇目：

- [RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md) 与 [RS-02｜所有权与借用｜生命周期、亚型与 variance 的编译期推理](./02-lifetimes-variance.md)：LLVM `noalias`、单线程重入与 `UnsafeCell` 不变性漏洞案例。
- [RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md) 与 [RS-14｜并发与同步｜atomic、内存序与 happens-before](./14-atomics-memory-ordering.md)：跨线程容器借 `UnsafeCell` + 同步原语重建 `Sync`。
- [RS-16｜并发与同步｜线程局部存储与 thread_local](./16-thread-tls-localkey.md)：`thread_local!` 与 `Cell`/`RefCell`/`LazyCell` 单线程组合。
- [RS-18｜内存与不安全｜Box、Rc、Arc、Weak 与 COW](./18-box-rc-arc-weak.md) 与 [RS-19｜内存与不安全｜裸指针、内存布局、MaybeUninit 与 Union](./19-unsafe-pointer-layout.md)：`Rc<RefCell<T>>` 与 `MaybeUninit`/`union` 布局。

兄弟书相关篇目：

- [Go 源码长卷 · GS-14 Mutex、WaitGroup、atomic、Pool](https://zyaochen.github.io/go-source-scroll/14-sync-primitives/)：对照 Go `sync.Once` 与 Rust 4 B futex `Once`。
- [SRE-Runtime · 07 锁争用与伪共享](https://zyaochen.github.io/sre-runtime/07-lock-contention-false-sharing/)、[19 线上泄漏与死锁 Profiling](https://zyaochen.github.io/sre-runtime/19-online-leak-deadlock-profiling/) 与 [23 C++/Rust 原生服务 SRE](https://zyaochen.github.io/sre-runtime/23-cpp-rust-native-service-sre/)。

---

## 参考文献

[1] The Rust Project Developers. The Rust Reference: Interior mutability (2025) [https://doc.rust-lang.org/reference/interior-mutability.html](https://doc.rust-lang.org/reference/interior-mutability.html)

[2] The Rust Project Developers. The Rustonomicon: Aliasing (2025) [https://doc.rust-lang.org/nomicon/aliasing.html](https://doc.rust-lang.org/nomicon/aliasing.html)

[3] The Rust Project Developers. The Rustonomicon: Subtyping and Variance (2025) [https://doc.rust-lang.org/nomicon/subtyping.html](https://doc.rust-lang.org/nomicon/subtyping.html)

[4] sunface. 《Rust 语言圣经》（rust-course）Cell 与 RefCell 内部可变性 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[5] Mara Bos. Rust Atomics and Locks, Chapter 1: Basics of Rust Concurrency (2023) [https://marabos.nl/atomics/basics.html](https://marabos.nl/atomics/basics.html)

[6] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/cell.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell.rs)

[7] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/marker.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/marker.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/marker.rs)

[8] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/cell/once.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell/once.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell/once.rs)

[9] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/cell/lazy.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell/lazy.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/cell/lazy.rs)

[10] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/sync/once_lock.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/once_lock.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/once_lock.rs)

[11] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/sync/lazy_lock.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/lazy_lock.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/lazy_lock.rs)

[12] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/sys/sync/once/futex.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/sync/once/futex.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/sync/once/futex.rs)

[13] The Rust Release Team. Announcing Rust 1.37.0: Cell::from_mut and Cell::as_slice_of_cells (2019) [https://blog.rust-lang.org/2019/08/15/Rust-1.37.0/](https://blog.rust-lang.org/2019/08/15/Rust-1.37.0/)

[14] The Rust Release Team. Announcing Rust 1.70.0: OnceCell and OnceLock (2023) [https://blog.rust-lang.org/2023/06/01/Rust-1.70.0/](https://blog.rust-lang.org/2023/06/01/Rust-1.70.0/)

[15] The Rust Release Team. Announcing Rust 1.80.0: LazyCell and LazyLock (2024) [https://blog.rust-lang.org/2024/07/25/Rust-1.80.0/](https://blog.rust-lang.org/2024/07/25/Rust-1.80.0/)

[16] The Rust Release Team. Announcing Rust 1.86.0: sync::OnceLock::wait (2025) [https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)

[17] The Rust Release Team. Announcing Rust 1.88.0: Cell::update and const Cell APIs (2025) [https://blog.rust-lang.org/2025/06/26/Rust-1.88.0/](https://blog.rust-lang.org/2025/06/26/Rust-1.88.0/)

[18] The Rust Release Team. Announcing Rust 1.91.0: Cell::as_array_of_cells (2025) [https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/](https://blog.rust-lang.org/2025/10/30/Rust-1.91.0/)

[19] Aleksey Kladov (matklad). Rust RFC 2788: Standard lazy types (2020) [https://rust-lang.github.io/rfcs/2788-standard-lazy-types.html](https://rust-lang.github.io/rfcs/2788-standard-lazy-types.html)

[20] rust-lang/rust. Issue #63787: Ref parameter incorrectly decorated with noalias attribute (2019) [https://github.com/rust-lang/rust/issues/63787](https://github.com/rust-lang/rust/issues/63787)

[21] rust-lang/rust. Issue #80778: Cell::swap assumes Cells never overlap (2021) [https://github.com/rust-lang/rust/issues/80778](https://github.com/rust-lang/rust/issues/80778)

[22] rust-lang/rust. Issue #95439: Tracking Issue for SyncUnsafeCell (2022) [https://github.com/rust-lang/rust/issues/95439](https://github.com/rust-lang/rust/issues/95439)

[23] Amit Levy, Bradford Campbell, Branden Ghena, Daniel B. Giffin, Pat Pannuto, Prabal Dutta, Philip Levis. Tock Embedded OS Papers: Ownership is Theft (PLOS 2015), The Case for Writing a Kernel in Rust (APSys 2017), Multiprogramming a 64 kB Computer Safely and Efficiently (SOSP 2017) [https://tockos.org/papers/](https://tockos.org/papers/)

[24] Tock Contributors. Crate tock_cells Documentation: TakeCell, MapCell, OptionalCell (2025) [https://docs.tockos.org/tock_cells/](https://docs.tockos.org/tock_cells/)

[25] Joshua Yanovski, Hoang-Hai Dang, Ralf Jung, Derek Dreyer. GhostCell: Separating Permissions from Data in Rust, ICFP 2021 (DOI: 10.1145/3473597) [https://plv.mpi-sws.org/rustbelt/ghostcell/](https://plv.mpi-sws.org/rustbelt/ghostcell/)

[26] RustSec Advisory Database. RUSTSEC-2020-0046: actix-service bespoke Cell allows obtaining several mutable references (CVE-2020-35899) (2020) [https://rustsec.org/advisories/RUSTSEC-2020-0046.html](https://rustsec.org/advisories/RUSTSEC-2020-0046.html)

[27] RustSec Advisory Database. RUSTSEC-2019-0017: once_cell panic during initialization of Lazy triggers UB (CVE-2019-16141) (2019) [https://rustsec.org/advisories/RUSTSEC-2019-0017.html](https://rustsec.org/advisories/RUSTSEC-2019-0017.html)

[28] denoland/deno. Issue #25515: Panic when attaching debugger (already borrowed: BorrowMutError) (2024) [https://github.com/denoland/deno/issues/25515](https://github.com/denoland/deno/issues/25515)

[29] rust-windowing/winit. Issue #1476: panic: already borrowed: BorrowMutError on web backend (2020) [https://github.com/rust-windowing/winit/issues/1476](https://github.com/rust-windowing/winit/issues/1476)

[30] The Rust Project Developers. Rust 1.91.1 RELEASES.md: Version 1.89.0 DerefMut for LazyCell and LazyLock (2025) [https://github.com/rust-lang/rust/blob/1.91.1/RELEASES.md](https://github.com/rust-lang/rust/blob/1.91.1/RELEASES.md)

---

上一篇：[RS-14｜并发与同步｜atomic、内存序与 happens-before](./14-atomics-memory-ordering.md) · [目录](./README.md) · 下一篇：[RS-16｜并发与同步｜线程局部存储与 thread_local](./16-thread-tls-localkey.md)
