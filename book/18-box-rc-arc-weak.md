# RS-18｜内存与不安全｜Box、Rc、Arc、Weak 与 COW

> **一句话**：Rust 将动态堆所有权拆分为五种零 GC 原语——`Box<T>` 借 `#[lang = "owned_box"]` 与 `Unique<T>` 承载独占堆分配与胖指针，`Rc<T>`/`Arc<T>` 以单块 `#[repr(C)]` 16 B 控制头和隐式弱引用管理共享计数，`Weak<T>` 用 `usize::MAX` 哨兵锁与无锁升级切开强环，`Cow<'a, B>` 凭 Rust 1.65 多变体 niche 优化压至 24 B，消解读多改少路径上的冗余分配。
>
> 🎯 **这篇文档解决什么问题**：
> - 服务在 16 核热循环中频繁克隆同一只读 `Arc<T>`，业务并无显式锁，CPU 却因单一计数缓存行乒乓被拖慢 200 倍；
> - 缓存已用 `Weak<T>` 破除强引用环，强引用归零后析构函数如期执行，10,000 个僵尸 `Weak` 却仍扣留 625.2 MiB 堆内存；
> - 结构体字段改为 `Cow<'a, str>` 期望零拷贝反序列化，上线观测堆分配次数毫无下降，每秒仍多出 784,000 次 `String` 分配；
> - 自定义共享指针或反序列化器漏掉胖指针元数据、OOM 空指针或 `Acquire` 内存序，在安全 API 下触发越界读与数据竞争。
>
> 使用方式：第 1 章剖析 `Box<T>` 特权、胖指针与 `Box::leak`/`mem::forget`；第 2 章解剖 `Rc`/`Arc` 布局、内存序与溢出防线；第 3 章追踪 `Weak` 升级、`usize::MAX` 锁协议与僵尸堆块；第 4 章拆解 `Cow<'a, B>` 24 B 演进与分配算术；第 5 章复盘 `CVE-2018-25008`、`rkyv`、`hipstr`、`beef` 事故及 Helix/Ropey 架构。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **`Box<T>` 享有编译器特权，DST 胖指针占 16 B，`Box::leak` 与 `mem::forget` 语义分叉**：`library/alloc/src/boxed.rs`（Rust 1.91.1）凭 `#[lang = "owned_box"]`、`#[fundamental]` 与 `Unique<T>` 提供解引用移出、分字段借用与 `Option<Box<T>>` 零膨胀（8 B），而 `Box<[T]>`/`Box<dyn Trait>` 占 16 B 栈宽，Nightly `ThinBox`（`#92791`）通过将元数据入堆压回 8 B [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)[[16]](https://github.com/rust-lang/rust/issues/92791)。Rust 1.26 的 `Box::leak` 跳过析构并铸出 `&'a mut T`，不同于 `mem::forget` 永久丢弃句柄，底层保留 `Box::from_raw` 回收路径 [[5]](https://doc.rust-lang.org/std/boxed/struct.Box.html)[[1]](https://doc.rust-lang.org/nomicon/leaking.html)。
- **`Rc`/`Arc` 以单块 `#[repr(C)]` 16 B 头合并载荷，隐式弱引用主导两段销毁**：`RcInner`/`ArcInner` 固定排列 `strong`、`weak` 与载荷，新建时同置为 1（共享 1 份隐式弱引用） [[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/rc.rs)[[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/sync.rs)。`Arc::clone` 用 `Relaxed` 递增并以 `MAX_REFCOUNT`（`isize::MAX`）中止防 `mem::forget` 溢出；`Arc::drop` 以 `Release` 递减，仅末次归零触发 `Acquire` 屏障 [[4]](https://mara.nl/atomics/building-arc.html)[[2]](https://doc.rust-lang.org/nomicon/arc-mutex/arc.html)。按 `calc/18.py` 算例，1,000 万对克隆/析构在单核 `Rc` 下约 12.0 ms，16 核热点 `Arc` 争用达 2,400.0 ms（200.0×）。
- **`Weak` 切环却扣留大内联堆块，`is_unique` 借 `weak = usize::MAX` 封锁并发降级**：`Weak::new()` 用 `usize::MAX` 地址实现零堆分配；`Weak::upgrade()` 用 `strong.fetch_update(Acquire, Relaxed, ...)` 阻止 0→1 复活；`Arc::is_unique`/`get_mut` 用 `weak` CAS 置 `usize::MAX` 暂停并发 `downgrade` [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/sync.rs)。Rust 1.29 修复的 `rust#51780`（`CVE-2018-25008`）即源于该处读 `strong` 误用 `Relaxed` [[17]](https://github.com/rust-lang/rust/issues/51780)[[18]](https://www.ralfj.de/blog/2018/07/13/arc-synchronization.html)。内联 64 KiB 载荷下，10,000 个僵尸 `Weak` 滞留 625.2 MiB，拆箱为 `Arc<Box<[u8]>>` 后压至 0.31 MiB（2,048.5×）。
- **`Cow<'a, str>` 自 Rust 1.65 与 1.76 起已压至 24 B，但 `serde` 漏标 `#[serde(borrow)]` 会退化全量分配**：早期 `Cow<'_, str>` 占 32 B；经 Rust 1.65 PR `#94075` 多变体 niche 优化与 Rust 1.76 `RawVec` 容量 niche（Rust 1.86 起复用 `UsizeNoHighBit`），Rust 1.91.1 下已与 `String` 等宽（24 B） [[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/borrow.rs)[[14]](https://github.com/rust-lang/rust/pull/94075)[[15]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)。100 万条 96 B 路径在 1.0% 修改率下，堆分配从 91.6 MiB 压至 0.9 MiB（节省 99.0%）；而 `serde` 漏标 `#[serde(borrow)]` 会令 10 万 req/s 网关每秒多分配 784,000 次 [[25]](https://serde.rs/lifetimes.html)。
- **共享指针生态漏洞集中在胖指针元数据、OOM 空指针与误标 `Send`/`Sync`**：`rkyv` 因漏校 `Rc`/`Arc` 切片长度元数据引发越界读（`RUSTSEC-2026-0235`）且 OOM 空指针流入 `Box::from_raw` 触发 UB（`RUSTSEC-2026-0001`） [[19]](https://rustsec.org/advisories/RUSTSEC-2026-0235.html)[[20]](https://rustsec.org/advisories/RUSTSEC-2026-0001.html)；`hipstr` 误把 `Cell<usize>` 计数标 `Send`（`RUSTSEC-2026-0619`）与 `beef::Cow` 漏 `T: Sync`（`RUSTSEC-2020-0122`）均造出数据竞争 [[21]](https://rustsec.org/advisories/RUSTSEC-2026-0619.html)[[22]](https://rustsec.org/advisories/RUSTSEC-2020-0122.html)。正面工程范式见 Helix 复用的 Ropey B-Tree，凭 `Arc<Node>` + `Arc::make_mut` 实现 8 B 快照与 99.96% 结构共享 [[23]](https://github.com/cessen/ropey/blob/master/design/design.md)[[24]](https://github.com/helix-editor/helix/blob/master/docs/architecture.md)。

沿着「结构、时序、成本、演进」四维，本篇落在堆所有权与共享引用层：剖析 `Box`、`Rc`、`Arc`、`Weak`、`Cow` 布局与并发协议时序，以 `calc/18.py` 复算字节、原子延迟、僵尸滞留与分配曲线，并串起 Rust 1.0 至 1.91.1 演进（阅读地图对照《Rust 语言圣经》[[3]](https://github.com/sunface/rust-course) 与 Rustonomicon [[1]](https://doc.rust-lang.org/nomicon/leaking.html)[[2]](https://doc.rust-lang.org/nomicon/arc-mutex/arc.html)，实现以 Rust 1.91.1 源码核实）。边界：`GlobalAlloc` 归 [RS-17](./17-allocator-global-alloc.md)，裸指针与布局归 [RS-19](./19-unsafe-pointer-layout.md)，内部可变性归 [RS-15](./15-cell-unsafe-cell-interior-mut.md)，内存序底层归 [RS-14](./14-atomics-memory-ordering.md)，`Drop` 归 [RS-03](./03-drop-raii-destructors.md)，Go 对照见 [GS-16](https://zyaochen.github.io/go-source-scroll/16-memory-allocator/) 与 [GS-17](https://zyaochen.github.io/go-source-scroll/17-gc-mark-barrier/)。

![Rust 智能指针演进：从 1.0 计数基石到零拷贝压实](assets/18-box-rc-arc-weak/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `Box` 凭何享编译器特权、`Box<[T]>` 为何 16 B、`Box::leak` 与 `mem::forget` 差在哪 | `owned_box`、`Unique<T>`、胖指针、`ThinBox`、`into_raw_with_allocator` | `-Zprint-type-sizes`、`miri` |
| 第 2 章 | `Rc`/`Arc` 堆块长什么样、`Arc::drop` 为何用 `Release`+`Acquire` fence、溢出怎么防 | `#[repr(C)]` 16 B 头、隐式弱引用、`MAX_REFCOUNT`、`into_inner`、`STATIC_INNER_SLICE` | `perf c2c`、`cargo bench` |
| 第 3 章 | `Weak::upgrade` 如何防复活、`is_unique` 为何锁 `weak`、僵尸 `Weak` 为何撑爆 RSS | `usize::MAX` 哨兵锁、`fetch_update`、`Arc::make_mut`、`Arc::new_cyclic` | `jeprof`、`dhat-rs` |
| 第 4 章 | `Cow<str>` 现占 24 B 还是 32 B、什么修改率值得用、为何 `serde` 常静默分配 | `ToOwned`/`Borrow`、PR `#94075`、`UsizeNoHighBit`、`#[serde(borrow)]` | `dhat-rs`、`cargo expand` |
| 第 5 章 | 标准库与生态踩过哪些智能指针漏洞、持久化树怎么用 `Arc::make_mut` | `CVE-2018-25008`、`rkyv`、`hipstr`/`beef`、Helix/Ropey、僵尸与分配推演 | `cargo audit`、`miri`、TSan |
| 第 6 章 | 值班遇 RSS 慢涨、热点 `Arc` 乒乓或零拷贝失效如何排查与设门禁 | 12 项量化核查、静态扫描与堆剖析基线 | `cargo audit`、`clippy`、`jeprof` |

---

## 第 1 章 · `Box<T>` 的编译器特权、胖指针与 `Box::leak` / `mem::forget` 边界

`Box<T>` 是标准库里唯一绑定 `rustc` lang item 的智能指针；离开编译器特殊支持，普通用户库无法复刻其解引用移出（deref move）与分字段可变借用语义。

### 1.1 `#[lang = "owned_box"]`、`Unique<T>` 与零大小类型（ZST）特化

在 Rust 1.91.1 的 `library/alloc/src/boxed.rs` 中，`Box` 的核心定义叠加了四项编译器属性 [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)：

```rust
// library/alloc/src/boxed.rs (Rust 1.91.1 节选)
#[lang = "owned_box"]
#[fundamental]
#[rustc_insignificant_dtor]
pub struct Box<T: ?Sized, A: Allocator = Global>(Unique<T>, A);

unsafe impl<#[may_dangle] T: ?Sized, A: Allocator> Drop for Box<T, A> {
    fn drop(&mut self) {
        // 编译器先析构内部 T，此处仅按 Layout 归还堆块
        let ptr = self.0;
        unsafe {
            let layout = Layout::for_value_raw(ptr.as_ptr());
            if layout.size() != 0 {
                self.1.deallocate(From::from(ptr.cast()), layout);
            }
        }
    }
}
```

四层设计分别落到编译与运行两段：

1. **`#[lang = "owned_box"]`**：允许 `let v = *b;` 把非 `Copy` 值直接移出堆外，也允许同时借出 `(&mut b.a, &mut b.b)`；MIR 层解引用移出后会跳过 `T::drop` 仅释放堆壳。`Box::new(x)` 经 `box_new` intrinsic 尝试原地构造。
2. **`#[fundamental]`**：放宽孤儿规则（见 [RS-07](./07-trait-coherence-orphan.md)），使下游 crate 可为 `Box<Local>` 实现外部 trait。
3. **`Unique<T>`**：在 `core/src/ptr/unique.rs` 中以 `#[repr(transparent)]` 包裹 `NonNull<T>` 与 `PhantomData<T>`，带来 `Option<Box<T>>` 零膨胀（64 位 8 B）、dropck 所有权标注与 LLVM `noalias` 优化语义（演进见 [RS-01](./01-ownership-borrow-nll.md)）。
4. **ZST 零堆分配**：`size_of::<T>() == 0` 时 `Box::new(())` 返回 `Unique::dangling()`，不调 `alloc`；析构遇 `layout.size() == 0` 直接跳过 `deallocate`（`calc/18.py`：`Box<()>` 栈 8 B、堆 0 B）。

在 Debug 模式下构造大对象（如 `Box::new([0u8; 1_048_576])`）仍可能先在栈上拼装触发栈溢出。Rust 1.82（2024 年 10 月）稳定了 `Box::<T>::new_uninit()`、`Box::<[T]>::new_uninit_slice(len)` 与 `assume_init()` [[9]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)，直接申请未初始化堆块就地填充（`new_zeroed` 在 Rust 1.91.1 仍处 Nightly `#129396`）。

### 1.2 胖指针（`Box<[T]>` / `Box<dyn Trait>`）布局与 Nightly `ThinBox`（`#92791`）

`Box<T: ?Sized>` 允许容纳切片 `[T]`、`str` 与特征对象 `dyn Trait` 等动态大小类型（DST）。64 位平台上，定长 `Box<u64>` 栈宽 8 B，而 DST 指针展开为 16 B 胖指针：

- **`Box<[T]>` / `Box<str>`**：栈占 16 B = `8 B data_ptr + 8 B len`。较 24 B 的 `Vec<T>`/`String` 少 1 个 `cap` 字，适合定型后不再增长的只读缓冲（注意 `into_boxed_slice()` 在 `len < cap` 时会触发一次 `realloc` 缩容）。
- **`Box<dyn Trait>`**：栈占 16 B = `8 B data_ptr + 8 B vtable_ptr`。析构借 `Layout::for_value_raw(ptr)` 从虚表读出具体 `size` 与 `align`。

16 B 胖指针会让 `Result<u64, Box<dyn Error>>` 膨胀到 24 B。Rust 1.91.1 的 `library/alloc/src/boxed/thin.rs` 提供 Nightly `ThinBox<T: ?Sized>`（`#92791`） [[16]](https://github.com/rust-lang/rust/issues/92791)：它把 `<T as Pointee>::Metadata`（8 B `vtable`/`len`）搬进堆块头部，将栈宽重新压回 8 B（`ThinBox<dyn Trait>` 装 `u64` 时栈 8 B、堆 16 B）。代价是动态派发需多一次堆头解引用，适合冷路径错误类型而非热循环虚调用。

![Box 瘦胖指针与 ThinBox 剖面：元数据上栈还是入堆](assets/18-box-rc-arc-weak/fig-02.svg)

### 1.3 `Box::leak`（Rust 1.26）与 `mem::forget` 的语义分界

Rustonomicon 的 Leaking 章节明确指出，RFC 1066 将 `std::mem::forget` 确立为安全函数：跳过析构不违背内存安全 [[1]](https://doc.rust-lang.org/nomicon/leaking.html)。`mem::forget(b)` 等价于包进 `ManuallyDrop` 后丢弃，返回 `()`，调用方永久失去指向该堆块的引用。

Rust 1.26（2018 年 5 月）稳定的 `Box::leak` 则在跳过析构的同时显式铸出可变引用 [[5]](https://doc.rust-lang.org/std/boxed/struct.Box.html)[[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)：

```rust
// library/alloc/src/boxed.rs (Rust 1.91.1)
#[stable(feature = "box_leak", since = "1.26.0")]
pub fn leak<'a>(b: Self) -> &'a mut T where A: 'a {
    let (ptr, alloc) = Box::into_raw_with_allocator(b);
    mem::forget(alloc);
    unsafe { &mut *ptr }
}
```

两者的工程边界非常清楚：`Box::leak` 可在启动期把动态加载的配置零计数地铸成 `&'static T`，避免全局 `Arc` 或 `OnceLock` 判空税；若返回的 `&'static mut T` 未曾冻结分发给他人，后续甚至仍可用 `unsafe { drop(Box::from_raw(ptr)) }` 回收（源码里 Miri 测试即如此回收）。相反，若把 `Box::leak` 放进请求级热路径会制造线性 RSS 泄漏；而向 `Box::from_raw` 传入空指针或异源分配器指针会立刻触发 UB（第 5.2 节 `RUSTSEC-2026-0001`）。

---

## 第 2 章 · `Rc<T>` 与 `Arc<T>` 的控制头布局、内存序与计数溢出防线

当堆数据需要跨越多个编译期无法嵌套的生命周期时，Rust 以单线程非原子的 `Rc<T>` 与多线程原子的 `Arc<T>` 取代追踪式 GC。

### 2.1 `RcInner` / `ArcInner` 的 `#[repr(C)]` 单块布局与隐式弱引用

与 C++ `std::shared_ptr<T>(new T)` 的两次独立分配不同，Rust 的 `Rc` 与 `Arc` 始终把计数头与载荷合并进单块 `#[repr(C)]` 堆分配中 [[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/rc.rs)[[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/sync.rs)：

```rust
// library/alloc/src/rc.rs & sync.rs (Rust 1.91.1 节选)
#[repr(C)]
struct RcInner<T: ?Sized> { strong: Cell<usize>, weak: Cell<usize>, value: T }

#[repr(C)]
struct ArcInner<T: ?Sized> { strong: Atomic<usize>, weak: Atomic<usize>, data: T }
```

`#[repr(C)]` 锁死「`strong` → `weak` → `T`」排布，令 `into_raw`/`from_raw` 只需回退固定偏移即可找回控制块首址，且 `Layout::new::<ArcInner<()>>().extend(layout)` 可对 `?Sized` 载荷算出准确对齐。

新建 `Rc::new`/`Arc::new` 时计数初始化为 `strong = 1, weak = 1`：所有存活强引用共同持有一份「隐式弱引用」。因此只要 `strong > 0`，显式 `Weak` 析构绝不会令 `weak` 归零误释堆块；当最后一份强引用归零进入 `drop_slow` 时，代码先构造局部守卫 `let _weak = Weak { ptr: self.ptr, alloc: &self.alloc };`，再调用 `ptr::drop_in_place(&mut (*ptr).data)`。即便 `T::drop` 中途 panic 或 `T` 内部持有指向自身的 `Weak`，底层堆块也会等 `drop_in_place` 完整退出、局部 `_weak` 析构把 `weak` 减至 0 时才释放。

![RcInner 与 ArcInner 控制头：隐式弱引用锁死堆块](assets/18-box-rc-arc-weak/fig-03.svg)

64 位下 16 B 控制头使 `Rc<u64>`/`Arc<u64>` 堆占 24 B（头部占 66.7%）。源自 Servo 的 `triomphe::Arc<T>` 彻底去掉 `Weak` 支持，仅保留 8 B 单计数头（`triomphe::Arc<u64>` 堆占 16 B），同时免去弱引用锁协议并提供栈宽 8 B 的 `ThinArc` [[26]](https://github.com/Manishearth/triomphe)。

### 2.2 `Arc::clone`、`Arc::drop` 与 `acquire!` 宏的内存序契约

`Rc<T>` 显式标注 `!Send` 与 `!Sync`，计数修改为普通 `Cell<usize>` 读写；`Arc<T>` 要求 `T: Send + Sync` 才穿透 `Send + Sync`，其克隆与析构依赖精准的原子内存序 [[4]](https://mara.nl/atomics/building-arc.html)[[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/sync.rs)：

```rust
// library/alloc/src/sync.rs (Rust 1.91.1 节选)
fn clone(&self) -> Arc<T, A> {
    let old_size = self.inner().strong.fetch_add(1, Relaxed);
    if old_size > MAX_REFCOUNT { abort(); }
    unsafe { Self::from_inner_in(self.ptr, self.alloc.clone()) }
}

fn drop(&mut self) {
    if self.inner().strong.fetch_sub(1, Release) != 1 { return; }
    acquire!(self.inner().strong); // 非 TSan 下展开为 atomic::fence(Acquire)
    unsafe { self.drop_slow(); }
}
```

这套配对把同步开销压缩到最低：`clone` 用 `Relaxed` 足够，因为新句柄只能源自已合法跨线程传来的旧句柄；`drop` 用 `Release` 发布当前线程对内部可变数据（如 `Arc<Mutex<T>>`）的全部读写，仅当返回值等于 1（最后一个离开者）才执行 `acquire!` 屏障建立 happens-before，使此前所有线程的读写先于 `drop_in_place`。其中 `acquire!` 在开启 `sanitize = "thread"` 时切换为 `strong.load(Acquire)`，规避 TSan 不支持独立 memory fence 的误报。

![Arc 两段销毁时序：强计数析构数据，弱计数才还堆](assets/18-box-rc-arc-weak/fig-04.svg)

跨核共享同一热点 `Arc` 时，每次 `clone`/`drop` 都争抢 `strong` 所在 64 B 缓存行的 MESI 独占权（RFO）。按 `calc/18.py` 对 $`N = 10{,}000{,}000`$ 对 clone+drop 构建的延迟模型复算：

| 场景（$`N = 10{,}000{,}000`$ 对 clone + drop） | 单对耗时 | 1,000 万对总耗时 | 相对 `Rc` 倍数 | 主要瓶颈 |
|---|---:|---:|---:|---|
| `Rc<T>`（1 线程，非原子） | 1.2 ns/pair | 12.0 ms | 1.0× | L1 读写与溢出检查 |
| `Arc<T>`（1 线程，L1 独占） | 10.0 ns/pair | 100.0 ms | 8.3× | 两次无争用原子 RMW |
| `Arc<T>`（4 线程，共享热点） | 65.0 ns/pair | 650.0 ms | 54.2× | 跨核 L1/L2 缓存行转移 |
| `Arc<T>`（16 线程，跨核争用） | 240.0 ns/pair | 2,400.0 ms | 200.0× | 多核一致性互联排队 |

热路径只读传递宜优先传 `&T` 或 `&Arc<T>`，仅在所有权确实跨作用域逃逸的边界克隆一次。

### 2.3 `mem::forget` 计数溢出防线与 `into_inner` / 静态空切片演进

Rustonomicon 指出：循环执行 `mem::forget(rc.clone())` 可在零新堆分配下令计数回绕归零，继而提前释放堆块制造 UAF [[1]](https://doc.rust-lang.org/nomicon/leaking.html)。Rust 1.91.1 为此设立两套进程中止（`abort()`，避免 panic 展开雪上加霜）防线 [[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/rc.rs)[[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/sync.rs)：

- **`Rc`**：单线程无竞态，`inc_strong` 先 `hint::assert_unchecked(strong != 0)`，再 `wrapping_add(1)` 写回，命中 `unlikely(strong == 0)` 立即 `abort()`。
- **`Arc`**：多线程下触发 `abort()` 到进程停机之间仍有并发递增量，故将红线设在半量程 `MAX_REFCOUNT = isize::MAX as usize`，留出 $`2^{31}`$（32 位）或 $`2^{63}`$（64 位）的缓冲余量 [[4]](https://mara.nl/atomics/building-arc.html)。

在所有权解包与零分配接口上，Rust 1.70–1.91.1 连续补齐四块拼图：

1. **`Arc::into_inner` / `Rc::into_inner`（Rust 1.70）** [[7]](https://blog.rust-lang.org/2023/06/01/Rust-1.70.0/)：早期 `Arc::try_unwrap` 在两线程并发调用时可能双双见 `strong == 2` 而全员失败；`into_inner` 改为消费式 `fetch_sub(1, Release)`，严格保证唯一末位线程凭 `acquire!` + `ptr::read` 拿走 `Some(T)`。
2. **`Arc::unwrap_or_clone` / `Rc::unwrap_or_clone`（Rust 1.76）** [[8]](https://blog.rust-lang.org/2024/02/08/Rust-1.76.0/)：独占时零拷贝解包，共享时按需深拷贝。
3. **`Rc/Arc::new_uninit` 与 `new_uninit_slice`（Rust 1.82）** [[9]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)：省掉先建 `Vec` 再拷入 `Arc<[T]>` 的二次分配。
4. **`STATIC_INNER_SLICE`（Rust 1.80 引入，1.91.1 延续）**：`sync.rs` 让 `Arc::<[T]>::default()` 与 `Arc::<str>::default()`（`align_of::<T>() <= 16`）共享全局静态控制块（克隆/析构时仍原子增减其可写计数，因初始强计数为 1 而永不归零释放），空切片零堆分配。

---

## 第 3 章 · `Weak<T>` 的升级协议、`usize::MAX` 哨兵锁与循环引用陷阱

`Weak<T>` 在多线程并发析构、升级与原地可变借用之间维系着一套精巧的无锁协议，同时隐藏着僵尸堆块滞留风险。

### 3.1 `Weak::new()` 零分配哨兵与 `Weak::upgrade()` 无锁升级

`Weak<T>` 内含 `NonNull<ArcInner<T>>`（`Option<Weak<T>>` 仍为 8 B）。`Weak::new()` 将指针设为无来源奇数地址 `NonNull::without_provenance(NonZeroUsize::MAX)` 实现零堆分配，`is_dangling` 检查 `ptr.addr() == usize::MAX` 即可识别空弱引用 [[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/rc.rs)。

多线程 `sync::Weak::upgrade` 不能先读后 `fetch_add(1)`，否则可能把已归零开始析构的对象从 0 拉回 1。`sync.rs` 用 CAS 循环 `fetch_update` 拒绝 0→1 复活，并以成功路径的 `Acquire` 与 `Arc::new_cyclic` 初始化完成时的 `Release` 同步 [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/sync.rs)：

```rust
// library/alloc/src/sync.rs (Rust 1.91.1 节选)
pub fn upgrade(&self) -> Option<Arc<T, A>> where A: Clone {
    fn checked_increment(n: usize) -> Option<usize> {
        if n == 0 { return None; }
        assert!(n <= MAX_REFCOUNT, "{}", INTERNAL_OVERFLOW_ERROR);
        Some(n + 1)
    }
    if self.inner()?.strong.fetch_update(Acquire, Relaxed, checked_increment).is_ok() {
        unsafe { Some(Arc::from_inner_in(self.ptr, self.alloc.clone())) }
    } else { None }
}
```

### 3.2 `Arc::is_unique` / `get_mut` 的 `weak = usize::MAX` 锁与 `Arc::make_mut` 三路 COW

`Arc::get_mut` 需同时确认 `strong == 1 && weak == 1`。因两字无法单指令原子连读，若先读 `weak == 1` 再读 `strong == 1`，期间其他线程可能先 `downgrade` 出 `Weak` 再 `drop` 强引用，导致在外部存在可升级 `Weak` 时误发 `&mut T`。`Arc::is_unique`（Nightly `#138938`，`get_mut` 内部调用）将 `weak = usize::MAX` 用作互斥锁哨兵 [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/sync.rs)：

```rust
// library/alloc/src/sync.rs (Rust 1.91.1 节选)
pub fn is_unique(this: &Self) -> bool {
    if this.inner().weak.compare_exchange(1, usize::MAX, Acquire, Relaxed).is_ok() {
        let unique = this.inner().strong.load(Acquire) == 1;
        this.inner().weak.store(1, Release);
        unique
    } else { false }
}
```

当 `weak` 被置为 `usize::MAX`，并发的 `Arc::downgrade` 见此值即进入 `spin_loop()` 等待，直到 `weak.store(1, Release)` 解锁；而 `strong.load(Acquire)` 正是第 5.1 节 `CVE-2018-25008` 修复后的关键同步读。

![ArcInner 状态机：weak 置 MAX 锁死并发降级](assets/18-box-rc-arc-weak/fig-05.svg)

`Arc::make_mut`（Rust 1.91.1 经 `CloneToUninit` 已支持 `?Sized`）进一步拆出三路写时复制：

1. **存在其他强引用（`strong.compare_exchange(1, 0, Acquire, Relaxed)` 失败）**：在 `UniqueArcUninit` 上调用 `clone_to_uninit` 克隆新副本替换 `*this`，兼顾克隆中途 panic 防泄漏。
2. **唯一强引用但存在外部 `Weak`（CAS 成功置 `strong = 0`，随后读 `weak != 1`）**：外部 `Weak` 见 `strong == 0` 全部 `upgrade` 失败，标准库直接用 `ptr::copy_nonoverlapping` 将原始字节窃取到新 `ArcInner` 而不调用 `T::clone()`，同时把隐式弱引用交给局部 `_weak` 析构，合法解绑所有旧 `Weak`。
3. **绝对独占（CAS 成功且 `weak == 1`）**：`strong.store(1, Release)` 恢复计数并原地返回 `&mut T`，零分配零拷贝。

### 3.3 `Arc::new_cyclic`（Rust 1.60）与僵尸 `Weak` 扣留大内联堆块

Rust 1.60（2022 年 4 月）稳定了 `Rc::new_cyclic` 与 `Arc::new_cyclic` [[6]](https://blog.rust-lang.org/2022/04/07/Rust-1.60.0/)，替代旧式 `RefCell<Option<Weak<T>>>` 两步构造：`new_cyclic_in` 先分配 `strong = 0, weak = 1` 且载荷为 `MaybeUninit<T>` 的控制块，把 `&Weak<T>` 交给初始化闭包（闭包内 `upgrade()` 恒返 `None` 杜绝读未初始化内存），闭包返回后执行 `ptr::write` 与 `strong.fetch_add(1, Release)` 点亮强引用，再经 `weak.into_raw_with_allocator()` 将初始弱引用转为强引用共有的隐式弱引用。

![强引用成环与僵尸 Weak：new_cyclic 切开死结](assets/18-box-rc-arc-weak/fig-06.svg)

然而，单块布局也带来一处高发隐患：僵尸 `Weak` 会扣留整块内联堆内存。当 `strong` 归零调用 `drop_in_place(&mut inner.data)` 时，`Box<[u8]>`/`Vec<u8>` 会立刻释放外部堆缓冲，仅留 32 B 或 40 B 壳；但若 `T` 内联了 `[u8; 65536]` 等大数组，整块 65,552 B（16 B 头 + 65,536 B）要等到最后一个僵尸 `Weak::drop` 才会归还分配器。由 `calc/18.py` 复算：

| 僵尸 `Weak` 数量 | 内联 `Arc<[u8; 65536]>` 单块 | 内联滞留堆内存 | 拆箱 `Arc<Box<[u8]>>` 单块 | 拆箱滞留堆内存 | 占用倍数 |
|---:|---:|---:|---:|---:|---:|
| 1,000 个 | 65,552 B | 62.5 MiB | 32 B | 0.03 MiB | 2,048.5× |
| 10,000 个 | 65,552 B | 625.2 MiB | 32 B | 0.31 MiB | 2,048.5× |
| 50,000 个 | 65,552 B | 3,125.8 MiB | 32 B | 1.53 MiB | 2,048.5× |

弱引用缓存索引大对象时，既要定期 `retain(|_, w| w.strong_count() > 0)` 清理僵尸项，也宜将大内联缓冲拆进 `Box`。

---

## 第 4 章 · `Cow<'a, B>` 与写时复制生态：从 32 B 到 24 B 的布局演化与分配算术

不同于依赖堆计数头的 `Arc::make_mut`，`std::borrow::Cow<'a, B>` 以编译期枚举把只读借用与堆上独占折叠为同一类型，专治读多改少路径的防御性分配。

### 4.1 `ToOwned`、`Borrow` 与 `Cow<'a, B>` 机制

`library/alloc/src/borrow.rs`（Rust 1.91.1）定义了 `ToOwned`（将 `Clone` 泛化到 `str`/`[T]`/`Path` 等 DST）与 `Cow<'a, B>` [[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/borrow.rs)：

```rust
// library/alloc/src/borrow.rs (Rust 1.91.1 节选)
pub enum Cow<'a, B: ?Sized + 'a> where B: ToOwned {
    Borrowed(&'a B),
    Owned(<B as ToOwned>::Owned),
}
```

只读侧经 `Deref<Target = B>` 无感访问；写侧 `to_mut(&mut self)` 仅在首次修改 `Borrowed` 时触发 `to_owned()` 切换为 `Owned`；`into_owned(self)` 在已是 `Owned` 时零拷贝移出；`Clone::clone_from` 则借 Rust 1.63 稳定的 `ToOwned::clone_into` 在双方同为 `Owned` 时直接复用目标堆容量。`is_borrowed`/`is_owned` 在 Rust 1.91.1 仍处 Nightly（`#65143`），stable 可用 `matches!(c, Cow::Borrowed(_))`。

### 4.2 Rust 1.65 PR `#94075` 与 `UsizeNoHighBit`：`Cow<str>` 从 32 B 压至 24 B

旧资料常称 64 位 `Cow<'_, str>` 占 32 B（24 B `String` + 8 B 判别式与填充），因此推荐换 `beef::Cow` 压成 24 B。这一布局已被两步编译器与标准库改动刷新：

1. **Rust 1.65（PR `#94075`）启用多数据变体 niche 填充** [[14]](https://github.com/rust-lang/rust/pull/94075)：允许把枚举判别式塞进较大变体的非法位模式中，只要较小变体（16 B `&str`）能落入其余字节。
2. **Rust 1.76 起 `RawVec` 引入容量 niche（Rust 1.86 起复用 `UsizeNoHighBit`）** [[15]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)：Rust 1.76 先以 `rustc_layout_scalar_valid_range_end` 定义 `struct Cap(usize)`，至 Rust 1.86 起统一为 `type Cap = core::num::niche_types::UsizeNoHighBit;`（见 1.91.1 `raw_vec/mod.rs` 第 40 行，值域 `0..=isize::MAX`），使 `Cow<'_, str>`、`Cow<'_, [u8]>` 乃至 `Option<Cow<'_, str>>` 在 Rust 1.91.1 下均稳落 24 B（与 `String` 等宽）。

若对 24 B 布局有硬约束，可加编译期断言 `const _: () = assert!(size_of::<Cow<'_, str>>() == 24);`。由此，常规 24 B `beef::Cow` 较标准库已无体积优势，仅 16 B 的 `beef::lean::Cow`（以 32 位长度上限换 2 字宽）保留特定紧凑场景价值。

### 4.3 路径规范化与 `serde` 反序列化中的 `Cow<str>` 分配算术

考察遍历 $`N = 1{,}000{,}000`$ 条 96 B 目录路径的清洗流水线（按 `calc/18.py` 以只读透传约 2 ns、堆分配约 33 ns、写分支约 35 ns 构建算例模型）：

| 修改比例 $`p`$ | `Cow<str>` 堆分配 | 基线 `String` 分配 | `Cow` / 基线流量 | 节省分配比例 | 估算耗时（`Cow` / 基线） | 估算加速比 |
|---:|---:|---:|---|---:|---|---:|
| 1.0% | 10,000 次 | 1,000,000 次 | 0.9 / 91.6 MiB | 99.0% | 2.3 / 33.0 ms | 14.2× |
| 5.0% | 50,000 次 | 1,000,000 次 | 4.6 / 91.6 MiB | 95.0% | 3.6 / 33.0 ms | 9.0× |
| 20.0% | 200,000 次 | 1,000,000 次 | 18.3 / 91.6 MiB | 80.0% | 8.6 / 33.0 ms | 3.8× |
| 50.0% | 500,000 次 | 1,000,000 次 | 45.8 / 91.6 MiB | 50.0% | 18.5 / 33.0 ms | 1.8× |
| 90.0% | 900,000 次 | 1,000,000 次 | 82.4 / 91.6 MiB | 10.0% | 31.7 / 33.0 ms | 1.0× |

当 $`p \le 20.0\%`$ 时 `Cow<str>` 可砍掉 80.0%–99.0% 堆分配；若 $`p \ge 90.0\%`$ 则收益归零且传染生命周期参数，直接用 `String` 更划算。

生产高发坑在 `serde` 反序列化：按《Deserializer Lifetimes》文档 [[25]](https://serde.rs/lifetimes.html)，`#[derive(Deserialize)]` 仅对裸 `&'a str`/`&'a [u8]` 隐式借用，因缺特化，默认 `Deserialize for Cow<'a, str>` 始终分配 `Cow::Owned(String)`。不显式标注 `#[serde(borrow)]` 时，反序列化阶段完全不会借用：

```rust
#[derive(serde::Deserialize)]
struct Event<'a> {
    #[serde(borrow)]
    user_id: Cow<'a, str>, // 漏掉 #[serde(borrow)] 则 100% 退化为 String 分配
}
```

### 4.4 智能指针选型横向对照

![六种所有权与写时复制原语横向对照：布局与原子税](assets/18-box-rc-arc-weak/fig-07.svg)

对照 Go 生态：Go 将逃逸对象交由运行时分配器与三色标记清除 GC 兜底（见《Go 源码长卷》[GS-16](https://zyaochen.github.io/go-source-scroll/16-memory-allocator/)、[GS-17](https://zyaochen.github.io/go-source-scroll/17-gc-mark-barrier/)），省去手选指针却付出全堆周期扫描与写屏障税（Discord Read States 迁 Rust 消除每 2 分钟 GC 尖刺的复盘见 [RS-17](./17-allocator-global-alloc.md) [[27]](https://discord.com/blog/why-discord-is-switching-from-go-to-rust)）。Rust 将成本显式化：独占选 `Box`、单线程共享选 `Rc`、多线程选 `Arc`/`triomphe::Arc`、只读优先选 `Cow`。

---

## 第 5 章 · 典型故障、公开事故与工程架构：从内存序缺陷到持久化 Rope

类型系统能拦截大部分悬垂引用，却挡不住底层 `unsafe` 智能指针里的内存序缺失、胖指针元数据疏漏、误标 `Send`/`Sync` 以及安全代码组合出的僵尸堆块与静默分配。

### 5.1 【公开事故】RustBelt 发现标准库 `Arc::get_mut` 内存序同步不足（`rust#51780` / `CVE-2018-25008`，2018-06～09）

- **时间与症状**：2018 年 6 月 25 日，RustBelt 形式化验证研究者 Jacques-Henri Jourdan 与 Hai Dang 提交 `rust-lang/rust#51780`（`CVE-2018-25008`，CVSS 5.9），报告 Rust 1.29 之前标准库 `Arc::get_mut` 存在同步不足数据竞争 [[17]](https://github.com/rust-lang/rust/issues/51780)；Ralf Jung 于 7 月 13 日发表《The Tale of a Bug in Arc》复盘全过程 [[18]](https://www.ralfj.de/blog/2018/07/13/arc-synchronization.html)。
- **根因**：线程 A 读取 `*arc` 并 `drop(arc)` 时对 `strong` 执行 `fetch_sub(1, Release)`；线程 B 调用 `Arc::get_mut` 进入 `is_unique` 时仅用 `Acquire` CAS 锁了 `weak`，随后读取 `strong` 却误写了 `Ordering::Relaxed`。由于线程 A 写的是 `strong` 而非 `weak`，线程 B 的 `Relaxed` 读与 `Release` 写间无 happens-before 边，弱内存序架构（如 ARM64）或编译器重排下线程 B 经 `&mut T` 的写入会与线程 A 未完成的读取竞态。
- **处置**：2018 年 7 月 6 日 PR `#52031` 将 `is_unique` 内读取强计数改为 `strong.load(Ordering::Acquire) == 1`，随 Rust 1.29.0 发布，因前方已有 `weak` CAS 锁故几乎零性能回退。
- **遗留与教训**：x86-64 压测极难暴露弱内存序漏洞，自定义无锁引用计数改动需借 Miri 弱内存模拟或形式化证明逐边核对 `Release`–`Acquire` 配对。

![Arc::get_mut 历史竞态：缺 Acquire 引发数据竞争](assets/18-box-rc-arc-weak/fig-08.svg)

### 5.2 【公开事故】`rkyv` 共享指针胖指针元数据漏校（`RUSTSEC-2026-0235`）与 OOM `Box::from_raw(null)`（`RUSTSEC-2026-0001`）（2026-01 / 2026-08）

- **时间与症状**：零拷贝框架 `rkyv` 于 2026 年 1 月 5 日发布 `RUSTSEC-2026-0001`（OOM 时 `Arc`/`Rc` 路径触发空指针 UB） [[20]](https://rustsec.org/advisories/RUSTSEC-2026-0001.html)，又于 5 月 13 日上报、8 月 4 日发布 `RUSTSEC-2026-0235`（含 `Rc`/`Arc` 归档触发越界读，影响 `>=0.7.0-pre.2, <0.8.17`） [[19]](https://rustsec.org/advisories/RUSTSEC-2026-0235.html)，均经安全公开 API（`rkyv::from_bytes`/`access`）即可触发。
- **根因**：`RUSTSEC-2026-0235` 中，共享指针去重校验仅用「数据地址 + 类型」作键，遗漏 DST 胖指针 metadata（如切片长度），恶意归档让两个 `Rc`/`Arc` 指向同一地址却给第二个伪造超长长度，命中已验缓存跳过边界检查导致越界读。`RUSTSEC-2026-0001` 中，`SharedPointer::alloc` 未检查 OOM 空指针便流入 `SharedPointer::from_value` 调用 `Box::from_raw(ptr)`，违背 `Unique`/`NonNull` 非空契约触发 UB。
- **处置**：`rkyv` 在 `0.7.46`/`0.8.13` 补齐 OOM 空指针校验，并在 `0.8.17`（commit `3c9d07fb`）将胖指针元数据纳入共享指针校验键。
- **遗留与教训**：缓存、去重或反序列化 `?Sized` 指针时需将地址与 `ptr::metadata` 整体成键；所有手写 `alloc → from_raw` 路径需显式拦截空指针。

### 5.3 【公开事故】`hipstr` `Rc`/`Cell` 计数误标 `Send`（`RUSTSEC-2026-0619`）与 `beef::Cow` 漏 `T: Sync`（`RUSTSEC-2020-0122`）（2021-01 / 2026-11）

- **时间与症状**：`beef` 于 2021 年 1 月 26 日发布 `RUSTSEC-2020-0122`（`CVE-2020-36442`，CVSS 8.1，影响 `<0.5.0`） [[22]](https://rustsec.org/advisories/RUSTSEC-2020-0122.html)；字符串库 `hipstr` 于 2026 年 11 月 29 日发布 `RUSTSEC-2026-0619`（影响 `0.5.0`–`0.8.0`） [[21]](https://rustsec.org/advisories/RUSTSEC-2026-0619.html)。
- **根因**：`hipstr` 的单线程 `Local` 后端用 `Cell<usize>` 存引用计数，因 `Cell<usize>` 自身满足 `Send`，作者误按 `B: Send` 放行共享指针的 `Send` 实现，导致克隆体移交他线程后两线程并发非原子改写同一 `Cell<usize>` 触发数据竞争。`beef::Cow<'_, T, U>` 在手写 `unsafe impl Send` 时漏写 `T: Sync`（`Borrowed(&T)` 要 `Send` 要求 `T: Sync`），令安全代码可跨线程发送 `beef::Cow<'_, Cell<u64>>`。
- **处置**：`beef` 在 `>=0.5.0`（commit `d1c7658`）补齐 `T: Sync` 与 `T::Owned: Send`；`hipstr` 在 `0.6.1`/`0.7.1`/`0.8.1` 移除 `Local` 后端的非法 `Send` 实现。
- **遗留与教训**：`Cell` 为 `Send` 对共享容器极具迷惑性——共享控制块跨线程传递等价于共享 `&Cell`，手写 `unsafe impl Send` 需同时核验控制块与载荷双方的 `Sync` 性。

### 5.4 【公开工程案例】Helix Editor 与 Ropey 的 `Arc<Node>` + `Arc::make_mut` 持久化 B-Tree

终端编辑器 Helix 的函数式核心 `helix-core` 直接复用 `ropey::Rope` 表示文本缓冲区，配合 OT 风格 `Transaction` 承载多光标编辑、撤销与选区映射 [[24]](https://github.com/helix-editor/helix/blob/master/docs/architecture.md)。`ropey` 内部将文本存为定长节点 B-Tree（叶节点 `NodeText` + 内部节点 `NodeChildren`），所有节点均包进 `Arc<Node>` 且修改一律经 `Arc::make_mut()` [[23]](https://github.com/cessen/ropey/blob/master/design/design.md)：

- **8 B 线程安全快照**：后台存盘或语法高亮只需 `rope.clone()`（复制 1 个 8 B 根 `Arc` + 1 次原子加 1，拷贝 0 B 文本）；
- **路径级写时复制与无锁原地写切换**：快照存活期间键入字符时，`Arc::make_mut` 沿根到叶仅复制受影响祖先路径节点；快照释放后 `strong` 回落 1，自动切回零分配原地修改。按 `calc/18.py` 算例，16 MiB 文档（16,384 个约 1 KiB 叶块、分支因子 $`B = 8`$）根到叶仅 6 层，拍出快照后单次编辑仅复制 6 个节点约 6.0 KiB，与旧快照共享 99.96% 内存。
- **跨篇注记**：Discord Read States 迁 Rust 博客记录了 `HashMap` 换 `BTreeMap`、换指标库及「减少内存拷贝次数」三项优化 [[27]](https://discord.com/blog/why-discord-is-switching-from-go-to-rust)（未具名写 `Cow<str>`，完整迁移复盘归 [RS-17](./17-allocator-global-alloc.md)）。

### 5.5 【示意】僵尸 `Weak` 扣留 64 KiB 载荷与 `serde` 漏标 `#[serde(borrow)]` 推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/18.py` 复算得出）。

- **场景 A（僵尸 `Weak` 慢性 OOM）**：媒体网关用 `HashMap<u64, Weak<FrameBuf>>` 索引内联 `[u8; 65536]` 帧缓冲的会话，仅查询命中失效时惰性清理。6 小时后未再回查的冷会话堆积 50,000 个僵尸 `Weak`：每项 `ArcInner<FrameBuf>` 锁死 65,552 B，滞留 3,125.8 MiB 击穿 2 GiB 容器限额触发 OOM。改 `Box<[u8]>` 拆箱后同等僵尸仅留 1.53 MiB（降 2,048.5×），配定时 `retain` 收口。
- **场景 B（`serde` 漏写 `#[serde(borrow)]`）**：100,000 req/s JSON 网关每请求含 8 个 48 B 字符串字段（800,000 字段/s），仅 2.0% 含转义。结构体写 `Cow<'a, str>` 漏标 `#[serde(borrow)]` 致每秒分配 800,000 次（36.6 MiB/s）；补标注后跌至 16,000 次/s（0.73 MiB/s），净降 50.0×。

![智能指针与 COW 选型四问：先定独占再定并发与写频](assets/18-box-rc-arc-weak/fig-09.svg)

---

## 第 6 章 · Runbook：智能指针内存排查、安全门禁与零拷贝核查清单

- [ ] **拦截依赖树中的共享指针与 `Cow` 内存漏洞**：检出 `rkyv < 0.8.17`、`hipstr < 0.8.1`、`beef < 0.5.0` 或任意引用计数 `RUSTSEC` 通告（阈值 = 0）即阻断发版并升级。命令：`cargo audit --deny warnings && cargo tree -p rkyv -p hipstr -p beef`。事故：`rkyv` [[19]](https://rustsec.org/advisories/RUSTSEC-2026-0235.html)[[20]](https://rustsec.org/advisories/RUSTSEC-2026-0001.html)、`hipstr` [[21]](https://rustsec.org/advisories/RUSTSEC-2026-0619.html)、`beef` [[22]](https://rustsec.org/advisories/RUSTSEC-2020-0122.html)。
- [ ] **扫描 `serde` 结构体漏标 `#[serde(borrow)]` 的 `Cow` 字段**：全仓排查派生 `Deserialize` 的 `Cow<'a, str>`/`Cow<'a, [u8]>` 字段，漏标数量阈值 = 0（明确需 `DeserializeOwned` 除外）。命令：`rg -n -B2 "Cow<['a-z_]+,\s*(str|\[u8\])>" src/`。机制：第 4.3 节与第 5.5 节 [[25]](https://serde.rs/lifetimes.html)。
- [ ] **清理弱引用表僵尸 `Weak` 并拆箱大内联载荷**：弱引用表条目 > 10,000 或 `strong_count() == 0` 僵尸占比 > 10.0% 时触发定时 `retain`；单对象 `size_of::<T>() > 1,024 B` 的内联缓冲拆进 `Box`。命令：`rg -n "Weak<" src/` 与 `RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release | rg "ArcInner|RcInner"`。机制：第 3.3 节与第 5.5 节。
- [ ] **排查 `Box::leak` 与 `mem::forget` 误入请求热路径**：除启动一次性配置或 FFI 移交外，请求路径出现次数阈值 = 0；RSS 线性慢涨时用 `jeprof` 对比 10 分钟差分堆快照定位。命令：`rg -n "Box::leak|mem::forget" src/` 与 `jeprof --show_bytes --pdf --base=h1.heap bin h2.heap > diff.pdf`。机制：第 1.3 节 [[5]](https://doc.rust-lang.org/std/boxed/struct.Box.html)[[1]](https://doc.rust-lang.org/nomicon/leaking.html)。
- [ ] **定位多核热点 `Arc` 缓存行乒乓与过量克隆**：火焰图中 `Arc::clone`/`Arc::drop` 合计占比 > 5.0% 时跑 `perf c2c` 查 HITM 热点，只读签名改 `&T`，无 `Weak` 高频小对象评估 `triomphe::Arc`。命令：`perf c2c record -F 60000 -p <PID> -- sleep 15 && perf c2c report --stdio`。机制：第 2.2 节 [[26]](https://github.com/Manishearth/triomphe)。
- [ ] **用 `dhat-rs` 验证 `Cow<str>` 实际零拷贝命中率**：对核心解析器跑堆剖析，若 `Cow::Owned` 分配比例 > 50.0% 且无借用复用价值则退回 `String`；若接近 100.0% 则查漏标 `#[serde(borrow)]` 或中间 `.to_string()`。命令：`cargo test --features dhat-heap -- --nocapture`。机制：第 4.3 节。
- [ ] **审计 `into_raw`/`from_raw` 的非空与胖指针元数据契约**：逐一核对全仓 `Box/Rc/Arc/Weak::from_raw` 的 OOM 空指针拦截、同源分配器配对与 `?Sized` 元数据完整性，缺 `// SAFETY:` 证明阈值 = 0。命令：`rg -n "(Box|Rc|Arc|Weak)::(into_raw|from_raw)" src/`。事故：`rkyv` [[19]](https://rustsec.org/advisories/RUSTSEC-2026-0235.html)[[20]](https://rustsec.org/advisories/RUSTSEC-2026-0001.html)。
- [ ] **审计自定义共享计数与 `Cow` 类型的 `Send`/`Sync` 约束**：核查含 `Cell`/裸指针的自定义共享类型未误标 `Send`、紧凑 `Cow` 补齐 `T: Sync`，违规阈值 = 0。命令：`rg -n "unsafe\s+impl.*(Send|Sync)" src/`。事故：`hipstr` [[21]](https://rustsec.org/advisories/RUSTSEC-2026-0619.html)、`beef` [[22]](https://rustsec.org/advisories/RUSTSEC-2020-0122.html)。
- [ ] **收口单线程冗余 `Arc` 与旧式两步循环构造**：`!Send` 单线程域内无跨线程需求的 `Arc` 改 `Rc`；`RefCell<Option<Weak<T>>>` 手动破环重构为 Rust 1.60+ 的 `Rc/Arc::new_cyclic`。命令：`rg -n "RefCell<Option<Weak|Mutex<Option<Weak" src/`。机制：第 2.2 节与第 3.3 节 [[6]](https://blog.rust-lang.org/2022/04/07/Rust-1.60.0/)。
- [ ] **用 `into_inner` 与 `unwrap_or_clone` 替换竞态 `try_unwrap`**：多线程唯一解包统一换 Rust 1.70+ `Arc::into_inner`，独占移出/共享克隆统一换 Rust 1.76+ `Arc::unwrap_or_clone`。命令：`rg -n "(Arc|Rc)::try_unwrap" src/`。机制：第 2.3 节 [[7]](https://blog.rust-lang.org/2023/06/01/Rust-1.70.0/)[[8]](https://blog.rust-lang.org/2024/02/08/Rust-1.76.0/)。
- [ ] **大对象上堆防栈溢出并启用 `new_uninit`（Rust 1.82+）**：载荷 > 64 KiB 的 `Box::new`/`Arc::new` 改用 `new_uninit`/`new_uninit_slice` 原地写入，配合 Clippy 拦截大栈数组。命令：`cargo clippy --all-targets -- -W clippy::large_stack_arrays -W clippy::box_default`。机制：第 1.1 节与第 2.3 节 [[9]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)。
- [ ] **自定义原子引用计数跑 Miri 与 TSan 并发门禁**：涉及手写 `Rc`/`Arc`/`Cow` 的 crate 在 CI 跑 Miri 严格来源检查与 Linux TSan，检出任意数据竞争或泄漏（阈值 = 0）即拦截；本地复算跑 `python3 calc/18.py`。命令：`MIRIFLAGS="-Zmiri-strict-provenance" cargo +nightly miri test && RUSTFLAGS="-Zsanitizer=thread" cargo +nightly test --target x86_64-unknown-linux-gnu`。事故：`CVE-2018-25008` [[17]](https://github.com/rust-lang/rust/issues/51780)[[18]](https://www.ralfj.de/blog/2018/07/13/arc-synchronization.html)。

---

## 延伸阅读

本书相邻篇目：

- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：`ManuallyDrop`、`drop_in_place` 与 panic 展开析构安全。
- [RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md)：`Send`/`Sync` 阻断点与 RFC 1066 Leakpocalypse。
- [RS-14｜并发与同步｜atomic、内存序与 happens-before](./14-atomics-memory-ordering.md)：`Relaxed`/`Release`/`Acquire` 与 `fence` 硬件语义。
- [RS-15｜并发与同步｜Cell、RefCell、UnsafeCell 与内部可变性](./15-cell-unsafe-cell-interior-mut.md)：`Rc<RefCell<T>>` 与 `Cell<usize>` 边界。
- [RS-17｜内存与不安全｜GlobalAlloc、Box 与 jemalloc/mimalloc 替换](./17-allocator-global-alloc.md) 与 [RS-19｜内存与不安全｜裸指针、内存布局、MaybeUninit 与 Union](./19-unsafe-pointer-layout.md)：底层分配器与裸指针布局契约。

兄弟书相关篇目：

- [Go 源码长卷 · GS-16 内存分配器](https://zyaochen.github.io/go-source-scroll/16-memory-allocator/) 与 [GS-17 GC 标记与写屏障](https://zyaochen.github.io/go-source-scroll/17-gc-mark-barrier/)：对照运行时追踪式 GC 与显式引用计数。
- [SRE-Runtime · 04 原生分配器与堆外内存](https://zyaochen.github.io/sre-runtime/04-native-allocators-offheap/)、[19 线上泄漏与死锁 Profiling](https://zyaochen.github.io/sre-runtime/19-online-leak-deadlock-profiling/) 与 [23 C++/Rust 原生服务 SRE](https://zyaochen.github.io/sre-runtime/23-cpp-rust-native-service-sre/)。
- [SRE-System · 01 CPU 缓存硬件](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/) 与 [03 虚拟内存与 OOM](https://zyaochen.github.io/sre-system/03-virtual-memory-oom/)。

---

## 参考文献

[1] The Rust Project Developers. The Rustonomicon: Leaking (2025) [https://doc.rust-lang.org/nomicon/leaking.html](https://doc.rust-lang.org/nomicon/leaking.html)

[2] The Rust Project Developers. The Rustonomicon: Implementing Arc (2025) [https://doc.rust-lang.org/nomicon/arc-mutex/arc.html](https://doc.rust-lang.org/nomicon/arc-mutex/arc.html)

[3] sunface. 《Rust 语言圣经》（rust-course）智能指针：Box、Rc、Arc 与 Weak (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[4] Mara Bos. Rust Atomics and Locks, Chapter 6: Building Our Own "Arc" (2023) [https://mara.nl/atomics/building-arc.html](https://mara.nl/atomics/building-arc.html)

[5] The Rust Project Developers. Rust Standard Library Documentation: std::boxed::Box (Box::leak since 1.26.0) (2026) [https://doc.rust-lang.org/std/boxed/struct.Box.html](https://doc.rust-lang.org/std/boxed/struct.Box.html)

[6] The Rust Release Team. Announcing Rust 1.60.0: Arc::new_cyclic and Rc::new_cyclic (2022) [https://blog.rust-lang.org/2022/04/07/Rust-1.60.0/](https://blog.rust-lang.org/2022/04/07/Rust-1.60.0/)

[7] The Rust Release Team. Announcing Rust 1.70.0: Rc::into_inner and Arc::into_inner (2023) [https://blog.rust-lang.org/2023/06/01/Rust-1.70.0/](https://blog.rust-lang.org/2023/06/01/Rust-1.70.0/)

[8] The Rust Release Team. Announcing Rust 1.76.0: Arc::unwrap_or_clone and Rc::unwrap_or_clone (2024) [https://blog.rust-lang.org/2024/02/08/Rust-1.76.0/](https://blog.rust-lang.org/2024/02/08/Rust-1.76.0/)

[9] The Rust Release Team. Announcing Rust 1.82.0: Box/Rc/Arc new_uninit APIs (2024) [https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)

[10] The Rust Project Developers. Rust 1.91.1 Source: library/alloc/src/boxed.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/boxed.rs)

[11] The Rust Project Developers. Rust 1.91.1 Source: library/alloc/src/rc.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/rc.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/rc.rs)

[12] The Rust Project Developers. Rust 1.91.1 Source: library/alloc/src/sync.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/sync.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/sync.rs)

[13] The Rust Project Developers. Rust 1.91.1 Source: library/alloc/src/borrow.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/borrow.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/borrow.rs)

[14] rust-lang/rust. Pull Request #94075: Use niche-filling optimization even when multiple variants have data (2022) [https://github.com/rust-lang/rust/pull/94075](https://github.com/rust-lang/rust/pull/94075)

[15] The Rust Project Developers. Rust 1.91.1 Source: library/alloc/src/raw_vec/mod.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/raw_vec/mod.rs)

[16] rust-lang/rust. Issue #92791: Tracking Issue for thin_box (2022) [https://github.com/rust-lang/rust/issues/92791](https://github.com/rust-lang/rust/issues/92791)

[17] Jacques-Henri Jourdan (RustBelt). rust-lang/rust Issue #51780: Insufficient synchronization in Arc::get_mut (CVE-2018-25008) (2018) [https://github.com/rust-lang/rust/issues/51780](https://github.com/rust-lang/rust/issues/51780)

[18] Ralf Jung. The Tale of a Bug in Arc: Synchronization and Data Races (2018) [https://www.ralfj.de/blog/2018/07/13/arc-synchronization.html](https://www.ralfj.de/blog/2018/07/13/arc-synchronization.html)

[19] RustSec Advisory Database. RUSTSEC-2026-0235: rkyv insufficient archive validation can cause out-of-bounds reads in archives containing Rc/Arc (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0235.html](https://rustsec.org/advisories/RUSTSEC-2026-0235.html)

[20] RustSec Advisory Database. RUSTSEC-2026-0001: rkyv potential Undefined Behaviors in Arc<T>/Rc<T> impls of from_value on OOM (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0001.html](https://rustsec.org/advisories/RUSTSEC-2026-0001.html)

[21] RustSec Advisory Database. RUSTSEC-2026-0619: hipstr Local (Rc) backed strings and byte strings are Send, allowing data races (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0619.html](https://rustsec.org/advisories/RUSTSEC-2026-0619.html)

[22] RustSec Advisory Database. RUSTSEC-2020-0122: beef::Cow lacks a Sync bound on its Send trait allowing for data races (CVE-2020-36442) (2021) [https://rustsec.org/advisories/RUSTSEC-2020-0122.html](https://rustsec.org/advisories/RUSTSEC-2020-0122.html)

[23] Nathan Vegdahl (cessen). Ropey Technical Design: B-Tree Nodes and Arc::make_mut (2024) [https://github.com/cessen/ropey/blob/master/design/design.md](https://github.com/cessen/ropey/blob/master/design/design.md)

[24] Helix Editor Contributors. Helix Architecture Documentation: Rope and Transactions (2024) [https://github.com/helix-editor/helix/blob/master/docs/architecture.md](https://github.com/helix-editor/helix/blob/master/docs/architecture.md)

[25] David Tolnay. Serde Documentation: Deserializer Lifetimes and #[serde(borrow)] (2024) [https://serde.rs/lifetimes.html](https://serde.rs/lifetimes.html)

[26] Manish Goregaokar (Manishearth). triomphe: A fork of std::sync::Arc without weak references and with ThinArc (2024) [https://github.com/Manishearth/triomphe](https://github.com/Manishearth/triomphe)

[27] Jesse Howarth (Discord Engineering). Why Discord is switching from Go to Rust (2020) [https://discord.com/blog/why-discord-is-switching-from-go-to-rust](https://discord.com/blog/why-discord-is-switching-from-go-to-rust)

---

上一篇：[RS-17｜内存与不安全｜GlobalAlloc、Box 与 jemalloc/mimalloc 替换](./17-allocator-global-alloc.md) · [目录](./README.md) · 下一篇：[RS-19｜内存与不安全｜裸指针、内存布局、MaybeUninit 与 Union](./19-unsafe-pointer-layout.md)
