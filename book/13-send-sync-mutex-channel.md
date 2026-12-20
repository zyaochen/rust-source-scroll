# RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现

> **一句话**：Rust 将线程安全拆成编译期与运行期两层契约——编译期用 `Send`、`Sync` 两个 auto trait（自动特征）与闭包作用域屏障拦截数据竞争，运行期在 Rust 1.91.1 中以 Linux 4 B 内联 futex 互斥锁、32 位双 futex 写者优先读写锁与源自 `crossbeam-channel` 的三形态 `mpmc` 通道承载阻塞与唤醒。
>
> 🎯 **这篇文档解决什么问题**：
> - 服务代码里只有一把 `std::sync::Mutex`，既无锁序反转也无显式跨 `.await` 持锁，高并发下却把整个 Tokio 运行时彻底卡死；
> - 同线程先后两次调用 `RwLock::read()`，单测与低并发压测全绿，灰度引入后台写任务后立刻触发死锁；
> - 纯安全调用的 `std::sync::mpsc::channel()` 在 Rust 1.78–1.86 高并发 CI 下偶发 double-free 崩溃，或在下游停滞 30 s 时暴涨 1,476.7 MiB 堆内存；
> - 为裸指针手写 `unsafe impl Send`/`Sync` 时漏掉泛型约束，安全代码即可把 `Rc`/`Cell` 送往他线程并触发数据竞争。
>
> 使用方式：第 1 章剖析 `Send`/`Sync` 与 `std::thread::scope`；第 2 章解剖 futex `Mutex` 与毒化；第 3 章拆解 `RwLock` 32 位位段与跨平台分叉；第 4 章追踪 `mpmc` 三种通道与生态选型；第 5 章复盘 Materialize、Turso、Snoyman 与 `parking_lot#465` 公开事故及背压推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **`Send` 与 `Sync` 由编译器递归推导，裸指针与 `UnsafeCell` 构成最基础的两处阻断点**：`library/core/src/marker.rs`（Rust 1.91.1）借 auto trait 自动穿透复合类型，并显式否定 `*const T`、`*mut T` 与 `UnsafeCell<T>` [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/marker.rs)[[1]](https://doc.rust-lang.org/nomicon/send-and-sync.html)。`T: Sync` 等价于 `&T: Send`；`Mutex<T>` 仅需 `T: Send` 即 `Sync`，`RwLock<T>` 要求 `T: Send + Sync` [[4]](https://mara.nl/atomics/basics.html)；手写 `unsafe impl` 漏写约束会导致安全代码数据竞争（`RUSTSEC-2020-0142`） [[25]](https://rustsec.org/advisories/RUSTSEC-2020-0142.html)。
- **作用域线程以闭包屏障取代析构，消除多余 `Arc` 堆分配与原子计数**：Rust 1.0 前 `thread::scoped` 依赖 `JoinGuard::drop` 被 `Rc` 环击穿（`#24292`），促成 RFC 1066 泄漏安全公理 [[13]](https://github.com/rust-lang/rust/issues/24292)[[11]](https://rust-lang.github.io/rfcs/1066-safe-mem-forget.html)。Rust 1.63 经 RFC 3151 落地 `std::thread::scope`，以闭包退出前 `park` 屏障等待子线程归零，64 线程共享 4 份数据时将原子 RMW 从 512 次压至 128 次 [[7]](https://blog.rust-lang.org/2022/08/11/Rust-1.63.0/)[[12]](https://rust-lang.github.io/rfcs/3151-scoped-threads.html)。
- **Linux `std::sync::Mutex` 自 Rust 1.62 起压成 5 B 内联三态 futex**：Rust 1.62 替换 40 B `Box<pthread_mutex_t>`，`Mutex<()>` 总占用从 56 B 降至 8 B 零堆分配 [[6]](https://blog.rust-lang.org/2022/06/30/Rust-1.62.0/)[[15]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/sync/mutex/futex.rs)。三态机免去无竞争 `futex_wake`，Mara Bos 500 万次基准在 Linux AMD/Intel 上将耗时从 80.0 / 360.0 ns/op 压至 8.0 / 12.0 ns/op（10.0× 与 30.0×） [[5]](https://mara.nl/atomics/building-locks.html)。Rust 1.77 稳定 `clear_poison`，Rust 1.91.1 在 Nightly `#134645` 推进 `nonpoison` 锁 [[10]](https://blog.rust-lang.org/2024/03/21/Rust-1.77.0/)[[19]](https://github.com/rust-lang/rust/issues/134645)。
- **`RwLock` 在 Linux 与 macOS 底层分叉，写者优先与递归读锁天然冲突**：Linux 用双 4 B `Futex`（30 位读计数上限 1,073,741,822 与独立 `writer_notify`），macOS 用仿 `SRWLOCK` 的单指针栈队列 `queue.rs` [[16]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/sync/rwlock/futex.rs)。写者优先在写者排队时拦截新 `read()` 致同线程递归读死锁 [[23]](https://www.snoyman.com/blog/2024/01/best-worst-deadlock-rust/)；三方锁超时路径亦有状态位下溢记录（`parking_lot#465`） [[24]](https://github.com/Amanieu/parking_lot/issues/465)。
- **`std::sync::mpsc` 自 Rust 1.67 换装 `crossbeam-channel` 底座，无界队列兼具双释放历史与 OOM 隐患**：Rust 1.67 切换内部 `mpmc`（`Zero`/`Array`/`List`），Rust 1.72 补齐 `Sender: Sync` [[8]](https://blog.rust-lang.org/2023/01/26/Rust-1.67.0/)[[9]](https://blog.rust-lang.org/2023/08/24/Rust-1.72.0/)。2025 年 Materialize 定位到 Rust 1.78–1.86 与 `crossbeam-channel` 0.5.12–0.5.14 共有的 `list.rs` 双释放竞态（`RUSTSEC-2025-0024`），于 Rust 1.87 修复 [[20]](https://materialize.com/blog/rust-concurrency-bug-unbounded-channels/)。

沿着「结构、时序、成本、演进」四维，本篇落在同步并发层：剖析 `Send`/`Sync`、`Mutex`/`RwLock` 与 `mpmc` 结构布局与状态时序，以 `calc/13.py` 复算体积、ns/op、Amdahl 上限与无界堆积成本，并串起 Rust 1.0 至 1.91.1 演进（阅读地图对照《Rust 语言圣经》[[3]](https://github.com/sunface/rust-course) 与 Rustonomicon [[2]](https://doc.rust-lang.org/nomicon/poisoning.html)，细节以 Rust 1.91.1 源码核实）。边界：原子内存序归 [RS-14](./14-atomics-memory-ordering.md)，`UnsafeCell` 归 [RS-15](./15-cell-unsafe-cell-interior-mut.md)，`Arc`/`Rc` 归 [RS-18](./18-box-rc-arc-weak.md)，`Drop` 归 [RS-03](./03-drop-raii-destructors.md)，异步调度归 [RS-10](./10-async-pin-await.md) 与 [RS-11](./11-executor-waker-reactor.md)，Go 对照见 [GS-13](https://zyaochen.github.io/go-source-scroll/13-channel/) 与 [GS-14](https://zyaochen.github.io/go-source-scroll/14-sync-primitives/)。

![Rust 同步四代演进：从堆锁迁至 futex 与 mpmc](assets/13-send-sync-mutex-channel/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何 `Rc`/`RefCell` 不能跨线程，漏写 `unsafe impl` 约束会怎样 | `Send`/`Sync` auto trait、负面实现、`thread::scope` 闭包屏障 | `rustc` 诊断、`miri` |
| 第 2 章 | `Mutex` 到底多轻、毒化会漏报吗、单把同步锁为何卡死 Tokio | Linux 4 B `SmallFutex` 三态机、100 次自旋、`poison::Flag`、`!Send` Guard | `perf`、`tokio-console` |
| 第 3 章 | 为何 `RwLock` 过单测却在线上死锁，短临界区读锁为何不如互斥锁 | 30 位读计数 + 双 `Futex`、macOS `queue.rs`、写者优先与缓存行乒乓 | `deadlock_detection`、`perf c2c` |
| 第 4 章 | `mpsc` 底层为何已成 `mpmc`，`bounded=0/1` 与无界通道差在哪 | `Zero` 栈包、`Array` 128 B 填充环、`List` 31 槽块链表、三方对照 | `cargo audit`、`cargo bench` |
| 第 5 章 | 真实 Rust 生产与 CI 踩过哪些锁与通道故障 | Materialize 双释放、Turso 单锁死锁、Snoyman / `parking_lot#465`、无界 OOM | ASan、`gdb`/`lldb` 线程栈 |
| 第 6 章 | 值班碰到线程死锁、锁争用或通道积压怎么查与设门禁 | 12 项量化核查、静态门禁与压测基线 | `cargo audit`、`clippy`、`perf` |

---

## 第 1 章 · `Send`、`Sync` 与作用域线程：编译期并发契约与 Leakpocalypse 演进

Rust 不依赖运行时竞争检测器拦截数据竞争，而是在类型检查阶段把「能否跨线程转移所有权」与「能否跨线程共享只读引用」编码进两个零方法标记特征（marker trait）。

### 1.1 auto trait 的递归推导、负面实现与编译期边界

`Send` 与 `Sync` 定义在 `library/core/src/marker.rs`，属于编译器内置支持的 auto trait：只要复合类型的全部字段满足该特征，编译器便自动为其实现 [[14]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/marker.rs)[[1]](https://doc.rust-lang.org/nomicon/send-and-sync.html)。

- **`Send`**：允许把值 `T` 的所有权安全移交到另一 OS 线程并在对方线程析构。
- **`Sync`**：允许多个线程同时持有 `&T` 而无数据竞争。源码借 `unsafe impl<T: Sync + PointeeSized> Send for &T {}` 将二者等价关联：即 `T: Sync` 当且仅当 `&T: Send` [[4]](https://mara.nl/atomics/basics.html)。

```rust
// library/core/src/marker.rs & library/core/src/cell.rs (Rust 1.91.1 节选)
pub unsafe auto trait Send {}
impl<T: PointeeSized> !Send for *const T {}
impl<T: PointeeSized> !Send for *mut T {}
unsafe impl<T: Sync + PointeeSized> Send for &T {}

pub unsafe auto trait Sync {}
impl<T: PointeeSized> !Sync for *const T {}
impl<T: PointeeSized> !Sync for *mut T {}
impl<T: ?Sized> !Sync for UnsafeCell<T> {}
```

绝大多数非线程安全类型源自这两处基础阻断（此外 `MutexGuard`、`RwLock*Guard` 与 `mpsc::Receiver` 等不含裸指针的类型也通过自身显式负面实现主动阻断）：其一是裸指针 `*const T` 与 `*mut T`，标准库用负面实现剥夺其 `Send` 与 `Sync`，避免内含裸指针的底层结构未经同步便穿透为线程安全（`Rc<T>` 持有非原子引用计数指针，在 `library/alloc/src/rc.rs` 同样显式否定 `!Send` 与 `!Sync`）。其二是 `UnsafeCell<T>`，它是 Rust 唯一合法通过不可变引用修改内存的原语，故被标为 `!Sync` 但保留 `Send`——把整个 `Cell<u64>` 或 `RefCell<Vec<u8>>` 移交到单个新线程不会产生并发别名，仅共享 `&Cell<u64>` 才危险。

![Send 与 Sync 的编译期边界与自动穿透规则](assets/13-send-sync-mutex-channel/fig-02.svg)

跨线程同步容器的职责，是在内部引入原子或锁同步后，用 `unsafe impl` 配合精确泛型约束重新打通 `Send`/`Sync`：

| 类型 | `Send` 约束 | `Sync` 约束 | 原因 |
|---|---|---|---|
| `Arc<T>` | `T: Send + Sync` | `T: Send + Sync` | 多线程共享 `&T`，且最后一份 `Arc` 可在任意线程析构 `T` |
| `Mutex<T>` | `T: Send` | `T: Send` | 任意时刻仅一线程拿到 `&mut T`，能把 `Cell` 等 `Send + !Sync` 类型包装为 `Sync` |
| `RwLock<T>` | `T: Send` | `T: Send + Sync` | 允许多个读线程并发解引用 `&T`，故额外要求 `T: Sync` |
| `MutexGuard<'_, T>` | `!Send` | `T: Sync` | 禁止跨线程解锁以兼容 POSIX `pthread`；`&MutexGuard` 可经 `Deref` 产出 `&T` |
| `Exclusive<T>`（Nightly `#98407`） | 随 `T: Send` | 无条件 `Sync` | `#[repr(transparent)]` 仅暴露 `&mut self`，`&Exclusive<T>` 无可用方法 |

`core::sync::Exclusive<T>`（Rust 1.91.1 处于 Nightly `exclusive_wrapper`）直观体现了 `Sync` 的本质：只要类型在 `&self` 上完全不暴露读写入口，它就是零成本的编译期互斥壳，连非 `Sync` 的 `Future` 也能无条件满足 `Sync`。

### 1.2 手写 `unsafe impl Send` / `Sync` 的常见陷阱与审计不变量

仅在封装 FFI 句柄或含裸指针的自定义无锁结构时，才需要手写 `unsafe impl Send`/`Sync`。此时编译器放弃全部检查，漏写泛型约束便会直接制造安全 Rust 下的内存破坏。

典型案例是 `RUSTSEC-2020-0142`（`CVE-2020-36462`，CVSS 8.1 High）：`syncpool < 0.1.6` 对容器 `Bucket2<T>` 写出了无条件的 `unsafe impl<T> Send for Bucket2<T> {}`，遗漏 `T: Send` 限定 [[25]](https://rustsec.org/advisories/RUSTSEC-2020-0142.html)。调用方在零 `unsafe` 代码中即可把 `Rc<String>` 或 `Cell<usize>` 塞进 `Bucket2` 送往他线程，在两线程并发写非原子计数触发数据竞争与内存破坏，直至 commit `15b2828`（`0.1.6`）补上 `T: Send` 才修复。

另一类隐蔽退化源于结构体演进：最初为 `struct Handle(*mut Context)` 写了合法的 `unsafe impl Send`，日后新增 `Rc<Metrics>` 字段时，显式 `unsafe impl` 会压制 auto trait 推导，编译器不会报错。工程上可通过两条隔离规避：把裸指针单独包进极小私有新类型（`struct SendPtr(*mut Context)`）并仅在此层写 `unsafe impl`，外层结构体交由编译器自动推导；若需在 stable 下刻意移除 `Send`/`Sync`，塞入零大小字段 `PhantomData<*const ()>`（去掉 `Send + Sync`）或 `PhantomData<Cell<()>>`（仅去 `Sync`）。

### 1.3 从 `thread::scoped` 到 `std::thread::scope`：内存泄漏安全与闭包屏障

Rust 1.0（2015 年 5 月）发布前，标准库曾提供 `std::thread::scoped`，返回带生命周期的 `JoinGuard<'a, T>`，寄望于离开作用域时由 `Drop` 阻塞 `join()` 以保证借用的栈变量不悬垂。2015 年 4 月 `rust-lang/rust#24292` 用纯安全代码构造 `Rc` + `RefCell` 引用环包住 `JoinGuard`，直接跳过析构让父栈帧先销毁，运行中的子线程随即读到已释放栈内存引发 UAF [[13]](https://github.com/rust-lang/rust/issues/24292)。这场「Leakpocalypse」迫使社区在 1.0 前移除 `thread::scoped`，并通过 RFC 1066 将 `std::mem::forget` 改为安全函数，确立了核心公理：跳过析构属于安全行为，`unsafe` 代码不可依赖 `Drop` 必然执行维系内存安全 [[11]](https://rust-lang.github.io/rfcs/1066-safe-mem-forget.html)。

Rust 1.63（2022 年 8 月）经 RFC 3151 推出 `std::thread::scope`，改用闭包控制反转解决非 `'static` 栈借用 [[7]](https://blog.rust-lang.org/2022/08/11/Rust-1.63.0/)[[12]](https://rust-lang.github.io/rfcs/3151-scoped-threads.html)。在 Rust 1.91.1 的 `library/std/src/thread/scoped.rs` 中，其安全由两道机制锁死：

```rust
// library/std/src/thread/scoped.rs (Rust 1.91.1 精简)
pub struct Scope<'scope, 'env: 'scope> {
    data: Arc<ScopeData>,
    scope: PhantomData<&'scope mut &'scope ()>, // 对 'scope 保持不变性
    env: PhantomData<&'env mut &'env ()>,       // 对 'env 保持不变性
}
pub fn scope<'env, F, T>(f: F) -> T
where F: for<'scope> FnOnce(&'scope Scope<'scope, 'env>) -> T {
    let scope = Scope { data: Arc::new(ScopeData::new()), env: PhantomData, scope: PhantomData };
    let result = catch_unwind(AssertUnwindSafe(|| f(&scope)));
    while scope.data.num_running_threads.load(Ordering::Acquire) != 0 {
        unsafe { scope.data.main_thread.park() };
    }
    /* 若 f 或任一未 join 子线程 panic，则在此向上传播 */
}
```

第一道锁扣是 `for<'scope>` 高阶生命周期界与 `PhantomData<&'scope mut &'scope ()>` 不变性：`'env: 'scope` 确保被借用数据活得比整个 `scope` 长，且 `'scope` 不可缩短，阻断子线程把更短命的栈变量传入 `s.spawn()`。第二道锁扣是 `scope()` 尾部的无条件 `park` 循环：子线程派生时 `num_running_threads.fetch_add(1)`（超过 `usize::MAX / 2` 直接 panic 防回绕），退出时 `fetch_sub(1, Release)` 归零即 `unpark` 主线程。即便调用方故意 `mem::forget(handle)` 或闭包 `f` 触发 panic，`catch_unwind` 仍会强迫主线程等全部子线程退出后再继续展开。

![thread::scope 用闭包屏障取代析构防悬垂](assets/13-send-sync-mutex-channel/fig-03.svg)

按 `calc/13.py` 复算 $`N`$ 个工作线程共享 $`K = 4`$ 份局部只读结构的开销：传统 `thread::spawn` + `Arc` 需要 4 次堆分配与 $`2 \times N \times K`$ 次原子 RMW；`std::thread::scope` 仅在入口分配 1 个 `Arc<ScopeData>`，用户数据直接借用栈引用，只需 $`2 \times N`$ 次线程计数增减：

| 并发线程数 $`N`$ | `spawn` + `Arc` 堆分配 | `spawn` + `Arc` 原子 RMW | `thread::scope` 堆分配 | `thread::scope` 原子 RMW | 节省 RMW 次数 |
|---|---:|---:|---:|---:|---:|
| 8 线程 | 4 次 | 64 次 | 1 次 | 16 次 | 48 次 |
| 32 线程 | 4 次 | 256 次 | 1 次 | 64 次 | 192 次 |
| 64 线程 | 4 次 | 512 次 | 1 次 | 128 次 | 384 次 |

对于可变数据，配合 `slice.chunks_mut(...)` 还能让各作用域线程零拷贝并行写不相交切片，彻底省去互斥锁。

---

## 第 2 章 · `Mutex` 实现解剖：Linux futex 三态机、毒化传播与 Guard 边界

Rust 的 `Mutex<T>` 是直接拥有受保护数据 `T` 的泛型容器：不获取锁就无法在类型系统层面拿到 `&mut T`。从 Rust 1.62 到 1.91.1，标准库彻底重写了这层容器之下的操作系统原语。

### 2.1 从 40 B `pthread` 堆锁到 5 B 内联 futex 状态机

Rust 1.61 及之前，Linux `std::sync::Mutex` 底层封装了 POSIX `pthread_mutex_t`（x86_64 glibc 下占 40 B 且地址不可移动），标准库只得用 `Box<pthread_mutex_t>` 包装，使 `Mutex<()>` 总占 56 B（16 B 栈 + 40 B 堆）且无法做 `const fn` [[6]](https://blog.rust-lang.org/2022/06/30/Rust-1.62.0/)。

Rust 1.62 将 Linux 的 `Mutex`、`Condvar` 与 `RwLock` 换为原生 `futex`，消除堆分配；Rust 1.63 随即将 `Mutex::new` 稳定为 `const fn`。在 Rust 1.91.1 的 `library/std/src/sync/poison/mutex.rs` 中，`Mutex<T>` 仅含 `inner`、`poison` 与 `data` 三字段。由 `calc/13.py` 复算各平台体积：

| 锁类型与平台 | 栈占用 | 堆占用 | 总占用 | 内部布局说明 |
|---|---:|---:|---:|---|
| Rust 1.61 Linux `Mutex<()>` | 16 B | 40 B | 56 B | 8 B `Box` + 1 B 毒化 + 7 B 填充 + 40 B `pthread_mutex_t` |
| Rust 1.91 Linux `Mutex<()>` | 8 B | 0 B | 8 B | 4 B `SmallFutex` + 1 B 毒化（原始 5 B）+ 3 B 填充 |
| Rust 1.91 Linux `Mutex<()>`（`panic=abort`） | 4 B | 0 B | 4 B | 4 B `SmallFutex` + 0 B ZST `Flag` |
| Rust 1.91 Linux `Mutex<u64>` | 16 B | 0 B | 16 B | 8 B `u64` + 4 B `SmallFutex` + 1 B 毒化 + 3 B 填充 |
| Rust 1.91 Windows `Mutex<()>` | 2 B | 0 B | 2 B | 1 B `WaitOnAddress` `SmallFutex(u8)` + 1 B 毒化 |
| Rust 1.91 macOS `Mutex<()>` | 16 B | 64 B | 80 B | `OnceBox` 8 B + 惰性分配 64 B Darwin `pthread_mutex_t` |
| `parking_lot::Mutex<()>` | 1 B | 0 B | 1 B | 1 B `AtomicU8` + 全局哈希停泊表 |

需留意 macOS 仍是例外：`sys/sync/mutex/mod.rs` 对 Linux、Android、Windows（非 Win7）、BSD 系列与 WASM atomics 走 `futex.rs`，macOS 则落回 `pthread.rs` 的 `OnceBox<pal::Mutex>`，首次加锁会分配 64 B 堆块。

Linux 核心 `library/std/src/sys/sync/mutex/futex.rs`（Rust 1.91.1）仅用三个状态值构成状态机：

```rust
// library/std/src/sys/sync/mutex/futex.rs (Rust 1.91.1 节选)
const UNLOCKED: State = 0;
const LOCKED: State = 1;    // 已加锁，无等待者
const CONTENDED: State = 2; // 已加锁，且可能有线程在 futex_wait 休眠

pub fn lock(&self) {
    if self.futex.compare_exchange(UNLOCKED, LOCKED, Acquire, Relaxed).is_err() {
        self.lock_contended();
    }
}
fn spin(&self) -> State {
    let mut spin = 100;
    loop {
        let state = self.futex.load(Relaxed);
        if state != LOCKED || spin == 0 { return state; }
        crate::hint::spin_loop();
        spin -= 1;
    }
}
pub unsafe fn unlock(&self) {
    if self.futex.swap(UNLOCKED, Release) == CONTENDED { self.wake(); }
}
```

这套三态机解决两处瓶颈 [[5]](https://mara.nl/atomics/building-locks.html)：

1. **三态分离免去无竞争 `futex_wake`**：二态锁解锁无法判断是否有人休眠，被迫每次调 `FUTEX_WAKE`；引入 `CONTENDED (2)` 后，无竞争解锁只需 `swap(0, Release)` 见 `1` 即返。Mara Bos 单线程 500 万次基准（`calc/13.py` 折算）显示：Linux AMD 从 400 ms（80.0 ns/op）降至 40 ms（8.0 ns/op，10.0×）；老一代 Linux Intel 从 1,800 ms（360.0 ns/op）降至 60 ms（12.0 ns/op，30.0×）；macOS 因 `libc++` 内部已有用户态计数，两者均为 50 ms（10.0 ns/op）。
2. **只读自旋 100 次与状态 2 黏滞传播**：进入 `lock_contended()` 后先做最多 100 次 `load(Relaxed)` + `spin_loop()`，规避写指令引发多核 MESI 失效风暴；见 `CONTENDED` 立刻停旋进入 `futex_wait`。醒来时用 `swap(CONTENDED, Acquire) == UNLOCKED` 抢锁并保留状态 `2`，确保解锁继续唤醒后续等待者。

![Linux futex Mutex 三态机与 100 次自旋](assets/13-send-sync-mutex-channel/fig-04.svg)

自旋收益高度依赖微架构：Mara Bos 4 线程 2,000 万次竞争基准中，Linux Intel 开自旋将耗时从 900 ms（45.0 ns/op）压至 750 ms（37.5 ns/op，-16.7%），Linux AMD 反从 650 ms（32.5 ns/op）增至 800 ms（40.0 ns/op，+23.1%）。100 次是跨平台折中上限。

### 2.2 毒化机制（Poisoning）、`clear_poison` 与 `nonpoison` 分支

线程持锁修改结构中途触发 panic 时，栈展开会释放 `MutexGuard` 解锁，留下的对象虽内存安全却可能违背业务不变量。因此 `Mutex::lock()` 返回 `Result<MutexGuard<'_, T>, PoisonError<MutexGuard<'_, T>>>`，由调用方显式选择 `.unwrap()` 传播 panic 或 `into_inner()` 修复。

源码 `library/std/src/sync/poison.rs` 的 `Flag` 在 `panic = "unwind"` 下仅含 1 B `failed: Atomic<bool>`（全部 `Relaxed`，同步序由外层锁保证）；`panic = "abort"` 下退化为零大小类型，毒化分支被编译器删净。判断条件 `!guard.panicking && thread::panicking()` 存在两类盲区：在 `Drop` 或 panic hook 等已处于展开状态的上下文内加锁并发生被 `catch_unwind` 截获的二次 panic 时，`guard.panicking` 本为 `true`，不会触发毒化；跨 FFI 外部异常亦不毒化。因此 `unsafe` 代码不可把毒化当作内存安全前提。

Rust 1.77 稳定了 `Mutex::clear_poison()` 与 `RwLock::clear_poison()`，允许修复后清除毒化位；Rust 1.91.1 源码树进一步引入 `library/std/src/sync/nonpoison/`（Nightly `#134645`），探索无毒化锁族。

### 2.3 `MutexGuard` 的 `!Send` 约束、跨 `.await` 死锁与争用扩展曲线

`library/std/src/sync/poison/mutex.rs` 声明 `impl<T: ?Sized> !Send for MutexGuard<'_, T> {}` 并标注 `#[must_not_suspend]`，以兼容 POSIX `pthread` 同线程解锁契约。在 Tokio 多线程执行器下，跨 `.await` 持有 `MutexGuard` 会令 `Future` 失去 `Send` 而被编译拦截；但若在 `spawn_blocking` 内持锁调用 `Handle::current().block_on(...)`，守卫未跨线程移动，编译器静默放行，运行时却因同步阻塞占满 Worker 池而锁死（第 5.2 节 Turso 事故）。

![单把同步 Mutex 跨 block_on 锁死异步运行时](assets/13-send-sync-mutex-channel/fig-05.svg)

在无死锁场景下，单锁扩展天花板由 Amdahl 定律决定。按 `calc/13.py` 设定单次请求总耗时 $`T_{\text{total}} = 100\ \mu\text{s}`$（100,000 ns），考察串行临界区占比 $`s`$ 对理论加速比 $`S(P) = \frac{1}{s + (1 - s)/P}`$ 与单锁极限吞吐 $`1 / T_{\text{cs}}`$ 的制约：

| 串行临界区占比 $`s`$ | 临界区耗时 $`T_{\text{cs}}`$ | 单锁吞吐上限 | 4 核加速比 | 16 核加速比 | 64 核加速比 |
|---:|---:|---:|---:|---:|---:|
| 0.5% | 500 ns | 2.00M ops/s | 3.94× | 14.88× | 48.67× |
| 2.0% | 2,000 ns | 0.50M ops/s | 3.77× | 12.31× | 28.32× |
| 10.0% | 10,000 ns | 0.10M ops/s | 3.08× | 6.40× | 8.77× |

若 8 个 Tokio Worker 面对 100 req/s 请求且单次同步持锁阻塞 200 ms（`calc/13.py` 算例），单锁极限服务率仅 5.0 req/s，全部 Worker 在 80 ms 内即告耗尽。压缩临界区与分片永远优先于更换锁实现。

---

## 第 3 章 · `RwLock` 内部机制：32 位位段、写者优先与平台分叉

多读少写场景下将 `Mutex` 换为 `RwLock` 并不总是净收益：Rust 1.91.1 的跨平台底层分叉、写者优先拦截与多核缓存行乒乓，使 `RwLock` 的失效边界比 `Mutex` 更陡峭。

### 3.1 Linux futex `RwLock` 的 30 位读计数与双 futex 唤醒协议

Rust 1.91.1 的 `library/std/src/sys/sync/rwlock/futex.rs` 用两个 4 B `Futex` 构成 8 B 内核（加 1 B 毒化与 3 B 填充后 `RwLock<()>` 占 12 B，零堆分配） [[16]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/sync/rwlock/futex.rs)：

```rust
// library/std/src/sys/sync/rwlock/futex.rs (Rust 1.91.1)
pub struct RwLock {
    state: Futex,         // bits 0..30: 读计数/写锁; bit 30: READERS_WAITING; bit 31: WRITERS_WAITING
    writer_notify: Futex, // 专供写者休眠与递增唤醒的独立 futex
}
const MASK: Primitive            = (1 << 30) - 1; // 0x3FFF_FFFF = 1,073,741,823 (WRITE_LOCKED)
const MAX_READERS: Primitive     = MASK - 1;      // 0x3FFF_FFFE = 1,073,741,822
const READERS_WAITING: Primitive = 1 << 30;       // 0x4000_0000
const WRITERS_WAITING: Primitive = 1 << 31;       // 0x8000_0000
```

拆出 `writer_notify` 解决了单 futex 无法区分唤醒对象的惊群难题：读者统一在 `&self.state` 等待，写者读取 `seq = writer_notify.load(Acquire)` 后在 `&self.writer_notify` 等待；释放锁时 `wake_writer()` 先对 `writer_notify` 执行 `fetch_add(1, Release)` 再精准叫醒 1 名写者。与此同时，`is_read_lockable(state)` 要求 `state & MASK < MAX_READERS && !has_readers_waiting(state) && !has_writers_waiting(state)`——只要写者排队置位 bit 31，新读者一律阻塞，防止持续读流饿死写者。

底层已实现单条 `fetch_add` 完成写锁降读锁的 `downgrade()`，但在 Rust 1.91.1 中对外接口 `RwLockWriteGuard::downgrade` 仍位于 Nightly 特性 `rwlock_downgrade`（`#128203`）下，stable 环境需等待后续稳定或使用 `parking_lot`。

![futex RwLock 32 位位段与写者优先状态剖面](assets/13-send-sync-mutex-channel/fig-06.svg)

### 3.2 macOS/Unix 的栈队列 `queue.rs` 与跨平台语义差异

不同于 `Mutex`，Rust 1.91.1 在 macOS 等非 futex Unix 平台上已弃用缓慢且历史缺陷频发的 `pthread_rwlock_t`，转而在 `library/std/src/sys/sync/rwlock/queue.rs` 实现了仿 Windows `SRWLOCK` 的单指针栈队列锁：整个内核仅 1 个 8 B `AtomicPtr<Node>`（`RwLock<()>` 总占 16 B，零堆分配），最低 4 位编码 `LOCKED`、`QUEUED`、`QUEUE_LOCKED` 与 `DOWNGRADED`；发生争用时，高 60 位指向由各等待线程栈上 `Node` 串成的侵入式无锁链表，尾节点保存活跃读者数，首节点缓存尾指针并按需补齐反向指针实现 FIFO 唤醒。

由于底层在 Linux（`futex.rs`）与 macOS（`queue.rs`）间存在实现分叉，`std::sync::RwLock` 文档显式不保证跨平台优先级策略。任何依赖「同线程可重入读锁」的写法都属于跨平台死锁隐患（在 Rust 中死锁不属内存未定义行为，但具体行为随平台实现而异）。

### 3.3 写者优先引发的递归读死锁与短临界区缓存行乒乓

写者优先策略导致一条高发死锁链：同线程内嵌套获取两把读锁会死锁（见上图 (b)）。线程 T1 拿到第一把读锁 `r1` 后，线程 T2 发起 `write()` 置位 `WRITERS_WAITING` 并等待 T1 释放 `r1`；此时 T1 在调用链深处再次调用 `read()` 试图拿 `r2`，因 bit 31 已亮而被直接拦截阻塞，T1 与 T2 形成互等环路 [[23]](https://www.snoyman.com/blog/2024/01/best-worst-deadlock-rust/)。单线程测试缺少 T2 精准插入，因此该缺陷几乎必漏到高并发线上环境。

性能层面，每次 `read()` 与 `read_unlock()` 都要对共享 `state` 执行原子修改（CAS 加 1 与 `fetch_sub` 减 1）。若 16 核高频读取仅耗时 30–50 ns 的极短临界区，全部读者仍会在同一 64 B 缓存行上争夺 MESI 独占权，两次缓存行转移耗时（90–120 ns）反超临界区本身，吞吐常低于 `Mutex` 或无锁读快照（如 `arc-swap`）。仅当读占比极高（> 90%）且单次读临界区达微秒级以上时，`RwLock` 才具备稳定多核扩展优势。

---

## 第 4 章 · Channel 实现与生态选型：`mpmc` 三种通道与横向对照

自 Rust 1.67 起，标准库通道已彻底告别 Rust 1.0 时代缓慢的旧实现，与 `crossbeam-channel` 共享同一套无锁算法底座。

### 4.1 Rust 1.67 替换史与 `mpmc` 三种物理形态（Zero / Array / List）

Rust 1.67（2023 年 1 月）用 `crossbeam-channel` 算法替换了 `std::sync::mpsc` 内部实现，保持 API 完全兼容的同时消除了历史并发缺陷并抬升吞吐 [[8]](https://blog.rust-lang.org/2023/01/26/Rust-1.67.0/)；Rust 1.72（2023 年 8 月）随即将 `mpsc::Sender<T>` 稳定为 `Sync`（此前多线程共享 `&Sender<T>` 需要额外包一层 `Mutex`） [[9]](https://blog.rust-lang.org/2023/08/24/Rust-1.72.0/)。

在 Rust 1.91.1 中，`library/std/src/sync/mpsc.rs` 仅是薄壳，内部委托给 `library/std/src/sync/mpmc/`（其多消费者接口处于 Nightly `#126840`），仅借 `Receiver<T>` 保留 `!Sync` 与不可 `Clone` 维持单消费者语义。底层按容量切分三种物理通道：

1. **Zero 通道（`sync_channel(0)`，汇合）**：位于 `mpmc/zero.rs`。无堆缓冲区，由 `Mutex<Inner>` 配对收发双方；发送方在调用栈构造 `Packet<T> { on_stack: true, ready: AtomicBool, msg: UnsafeCell<Option<T>> }` 并挂入等待表，直到接收方直接拷走消息并置 `ready = true` 才返回，零堆分配且提供强同步交接点。
2. **Array 通道（`sync_channel(cap > 0)`，有界环）**：位于 `mpmc/array.rs`，源自 Dmitry Vyukov 无锁有界 MPMC 队列 [[18]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/mpmc/array.rs)。预分配连续 `Box<[Slot<T>]>`，每槽含 8 B `stamp: Atomic<usize>` 与 `MaybeUninit<T>`；`head` 与 `tail` 分别经 `CachePadded` 在 `x86_64`/`aarch64`/`powerpc64` 上对齐至 128 B（规避 Sandy Bridge+ 双行空间预取器与 ARM 大核 128 B 缓存行伪共享），合计固定 256 B 头部填充。单字戳记打包槽下标、断连位 `mark_bit = (cap + 1).next_power_of_two()` 与绕圈代数 `one_lap = mark_bit * 2`，单次 CAS 抢槽。
3. **List 通道（`channel()`，无界块链表）**：位于 `mpmc/list.rs`，以 `LAP = 32`、`BLOCK_CAP = 31`、`SHIFT = 1`、`MARK_BIT = 1` 按块聚合消息降分配频率 [[17]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/mpmc/list.rs)。每个 `Block<T>` 含 8 B `next` 指针与 31 个 `Slot<T>`（每槽 8 B `state` 编码 `WRITE=1`、`READ=2`、`DESTROY=4`）。写至第 31 槽边界时提前分配下一块，读空整块后由最后离开槽位的线程释放。

三者在 CAS 冲突或短等待时统一调用 `mpmc/utils.rs` 的二次退避器 `Backoff`（`SPIN_LIMIT = 6`，`step = 0..=6` 共 7 步累计调用 $`0+1+4+9+16+25+36 = 91`$ 次 `spin_loop()`，超出后在 `spin_heavy` 调 `yield_now()`，再登记 `SyncWaker` 并 `thread::park()`）；`mpmc/counter.rs` 用独立原子 `senders`/`receivers` 计数管理断连，最后归零的一端借 `destroy.swap(true, AcqRel)` 释放通道。

![std::sync::mpmc 三种通道物理内存布局剖面](assets/13-send-sync-mutex-channel/fig-07.svg)

### 4.2 `bounded=0` / `bounded=1` / `unbounded` 的背压语义与容量算术

由 `calc/13.py` 复算 `mpmc::array` 与 `mpmc::list` 的精确字节几何：

| 通道形态与参数 | 关键常量 / 块尺寸 | `u64`（8 B）布局 | `64 B` 载荷布局 | 元数据开销占比 |
|---|---|---|---|---:|
| `sync_channel(1)`（Array） | `mark_bit=2`, `one_lap=4` | 16 B 槽 + 256 B 填充头 | 72 B 槽 + 256 B 填充头 | 256 B 固定头 + 8 B/槽 |
| `sync_channel(64)`（Array） | `mark_bit=128`, `one_lap=256` | 1,024 B 槽数组 + 256 B 头 | 4,608 B 槽数组 + 256 B 头 | 随容量摊薄至 8 B/槽 |
| `sync_channel(1024)`（Array） | `mark_bit=2048`, `one_lap=4096` | 16,384 B 槽数组 + 256 B 头 | 73,728 B 槽数组 + 256 B 头 | 8 B/槽（12.5% @ 64 B） |
| `channel()`（List, 31 槽/块） | `LAP=32`, `BLOCK_CAP=31` | 16 B/槽，整块 504 B | 72 B/槽，整块 2,240 B | +103.2%（8 B） / +12.9%（64 B） |
| `channel()`（List, 1 KiB 载荷） | `LAP=32`, `BLOCK_CAP=31` | — | 1,032 B/槽，整块 32,000 B | +0.8%（1,024 B 载荷） |

三种容量对应截然不同的并发语义：`sync_channel(0)` 强制收发双方锁步汇合，吞吐受制于每次必经的线程同步切换；`sync_channel(1)` 允许生产者领先消费者 1 条消息，构成双缓冲流水线最小单元同时将内存锁死在 1 份载荷；`channel()` 永不阻塞发送方，实则把容量上限隐式交给了容器 cgroup 限额与内核 OOM Killer（第 5.4 节算例显示 50,000 msg/s × 1,024 B 下游停滞 30 s 即可吃掉 1,476.7 MiB）。

### 4.3 `std::sync::mpsc`、`crossbeam-channel`、`flume` 与 `parking_lot` 横向对照

- **`std::sync::Mutex` vs `parking_lot::Mutex`**：Linux 下 `std::sync::Mutex` 在 Rust 1.62 后已无堆分配，常规场景零依赖优先；百万级锁实例省体积（1 B vs 8 B）、macOS 避开 `OnceBox` 64 B 堆锁、需要 `deadlock_detection` 或 `RwLock::read_recursive` 时选 `parking_lot`（锁定 `>= 0.12.4`）。
- **`std::sync::mpsc` vs `crossbeam-channel` vs `flume`**：单消费者阻塞通道直接用 Rust 1.67+ 的 `std::sync::mpsc`；需多消费者或同步 `select!` 宏选 `crossbeam-channel`（锁定 `>= 0.5.15`）；需零 `unsafe` 或同步/异步双向混用通道选 `flume` [[26]](https://github.com/zesterer/flume)。
- **与 Go 的简短对照**：Go 的 `sync.Mutex` 与 `chan` 集成在用户态调度器内（详见《Go 源码长卷》[GS-13](https://zyaochen.github.io/go-source-scroll/13-channel/)、[GS-14](https://zyaochen.github.io/go-source-scroll/14-sync-primitives/)），不存在同步锁卡死异步执行器工作池的割裂；Rust 坚持零运行时税，OS 锁归 `std::sync`、协程锁归 `tokio::sync`，换取无 GC 停顿与 4–8 B 内存控制力，但要求开发者严守同步与异步原语边界。

![Rust 主流锁与通道横向对照：布局、公平与适用域](assets/13-send-sync-mutex-channel/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：从双释放竞态到单锁异步死锁

类型系统消灭了安全代码里的绝大部分数据竞争，却拦不住两类线上故障：底层 `unsafe` 并发库在极窄原子交错里的不变量破缺，以及合法安全代码组合出的死锁与无界内存堆积。

### 5.1 【公开事故】Materialize CI 崩溃与 `crossbeam-channel` / `std::sync::mpsc` 无界通道双释放（2025-02～05）

- **时间与症状**：2025 年 2 月 26 日起，Materialize 高并发 CI 任务偶发段错误与内存破坏 panic [[20]](https://materialize.com/blog/rust-concurrency-bug-unbounded-channels/)。3 月 17 日工程团队恢复 CI 的 AddressSanitizer（ASan）支持并并行跑 50 轮单次 1 小时压力任务，捕获到 `AddressSanitizer: attempting double-free`：线程 T56 在 `list::Channel::disconnect_receivers`（内联 `discard_all_messages`）首次释放链表块，线程 T55 随后在 `Channel::drop` 二次释放同一地址。将 `crossbeam-channel` 从 0.5.14 回退至 0.5.8 后崩溃剧降却未归零，因为 Rust 标准库 `std::sync::mpsc` 已移植了同源缺陷；耗时约 40 天于 4 月 9 日彻底定位。
- **根因**：2024 年 2 月 `crossbeam` 为修内存泄漏合并 PR `#1084`（进入 `crossbeam-channel 0.5.12` 并移植进 Rust 1.78.0），让 `disconnect_receivers` 在所有接收者先关闭时调用 `discard_all_messages` 立即释放块；其正确性依赖不变量「只要释放 `head.block` 指向的块，就将其原子置空，否则 `Channel::drop` 会重复释放」。但 `discard_all_messages` 的两处读取路径里，入口第一处用了 `head.block.swap(null_mut(), AcqRel)`，紧随其后的懒初始化自旋循环里却误写成普通 `head.block.load(Acquire)`。当发送方 1 懒初始化首块、发送方 2 推进 `tail` 且最后一名接收者恰好 drop 时，循环读到非空块释放后未清 `head.block`，最终由 `Channel::drop` 触发双释放。
- **处置**：Materialize 提交 `crossbeam#1187` 与 `rust-lang/rust#139553` 将两处读取统一改为 `swap(null_mut(), AcqRel)`。`crossbeam-channel` 发布 0.5.15 并撤回 0.5.12–0.5.14，发布 `RUSTSEC-2025-0024`（`CVE-2025-4574`） [[21]](https://rustsec.org/advisories/RUSTSEC-2025-0024.html)；Rust 团队将修复反向移植进 Rust 1.87.0（2025 年 5 月 15 日），受影响范围为 Rust 1.78.0–1.86.0。Rust 1.91.1 的 `library/std/src/sync/mpmc/list.rs` 第 572–580 行仍留存此修复与不变量说明。
- **遗留与教训**：即便业务零 `unsafe`，极窄原子竞态仍可在基础标准库中潜伏超一年，CI 常态化运行 ASan/Miri 并发压测与 `cargo audit` 拦截 yanked 版本不可省略。

### 5.2 【公开事故】Turso 单把 `std::sync::Mutex` 触发 Tokio 生产死锁（2024-09）

- **时间与症状**：2024 年 9 月 2 日，Turso 工程师 Piotr Jastrzebski 公开复盘一起仅含一把 `Arc<std::sync::Mutex<()>>` 的生产死锁（最小复现由 Nikita Sivukhin 构造）：代码中既无两锁序反转，也无 `async fn` 内显式跨 `.await` 持锁，高并发下整个 Tokio 服务仍彻底挂死 [[22]](https://turso.tech/blog/how-to-deadlock-tokio-application-in-rust-with-just-a-single-mutex)。
- **根因**：该同步锁同时被 `tokio::spawn` 异步任务与 `tokio::task::spawn_blocking` 阻塞任务共享；阻塞任务获取 `std::sync::Mutex` 后，在未释放守卫前调用 `tokio::runtime::Handle::current().block_on(sleepy_task())`（仅等待不碰该锁的 100 ms 定时器）。当异步工作池全部 Worker 均被异步任务的 `mutex.lock()` 同步阻塞在 OS `futex_wait` 时，无人驱动事件循环与定时器，`sleepy_task()` 永不唤醒，`block_on` 永不返回，形成隐式 `.await` 死锁（见第 2 章图 5）。因 `MutexGuard` 未跨线程移动，`!Send` 编译期检查完全放行。
- **处置**：将 `std::sync::Mutex` 换为 `tokio::sync::Mutex`（异步侧 `.lock().await` 让出 Worker，阻塞侧 `.blocking_lock()`），死锁根除。
- **遗留与教训**：Tokio 工程中跨模块共享锁默认选用 `tokio::sync::Mutex`，仅在肉眼可证绝无外部回调或 `block_on` 的纯计算短临界区内降级为 `std::sync::Mutex`。

### 5.3 【公开事故】Snoyman `RwLock` 递归读锁死锁与 `parking_lot#465` 超时状态位下溢（2024-01 / 2025-05）

- **时间与症状**：2024 年 1 月 18 日，Michael Snoyman 复盘其生产系统支撑库因 `parking_lot::RwLock` 偶发全量卡死的真实事故，并在博文中以简化访问控制示例（`Arc<parking_lot::RwLock<PersonInner>>`）还原复现 [[23]](https://www.snoyman.com/blog/2024/01/best-worst-deadlock-rust/)。另一起于 2025 年 5 月 23 日上报 `Amanieu/parking_lot#465`：生产服务调用 `RwLock::try_write_for()` 超时获取写锁后进程永久锁死，内存转储显示锁状态字被写坏为 `0xffffffffffffffff` [[24]](https://github.com/Amanieu/parking_lot/issues/465)。
- **根因**：Snoyman 事故源自任务公平策略下的同线程二次读锁——外层方法持读锁期间调用已有辅助方法（博文复现示例为 `can_access()`）再次 `read()`，恰逢写线程排队导致二次 `read()` 被拦截，两线程互锁。`parking_lot#465` 则源于 `src/raw_rwlock.rs` 的 `wait_for_readers` 超时分支执行 `prev_value.wrapping_sub(WRITER_BIT | WRITER_PARKED_BIT)`，当读者抢先唤醒并清掉了 `WRITER_PARKED_BIT`（仅剩 `0x9`）时，无符号回绕减法直接下溢为 `0xffffffffffffffff` 永久损坏锁状态。
- **处置**：Snoyman 团队开启 `parking_lot` 的 `deadlock_detection` 特性（生产 Release 构建因剥离符号定位到精确函数，博文 Debug 复现给出行号回溯），通过合并为单次读锁并在守卫上调用方法（而非拆成两次独立加锁，或权宜改用 `read_recursive`）修复；`parking_lot` 维护者于 2025 年 5 月 27 日合并 PR `#466`，并于 5 月 29 日发布 `0.12.4` 修复超时清位竞态。
- **遗留与教训**：避免在持有 `RwLockReadGuard` 时调用任何可能再次获取同锁的下游方法；三方同步库同样需跟踪超时/降级等冷门路径的上游补丁。

### 5.4 【示意】无界 `mpsc::channel()` 下游抖动 30 s 引发的延迟 OOM 推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/13.py` 复算得出）。

某日志采集进程以无界 `std::sync::mpsc::channel()` 连接网络线程（稳态 50,000 msg/s，载荷 1,024 B）与落盘线程（正常 80,000 msg/s）。日常压测通道全空；上线后某次刷盘毛刺使落盘线程阻塞 30 s：

1. 上游无阻塞写入 $`50{,}000 \times 30 = 1{,}500{,}000`$ 条事件；
2. 按 Rust 1.91.1 `mpmc/list.rs` 每块 `BLOCK_CAP = 31` 槽、单块 `32,000 B` 计算，堆上连续分配 $`\lceil 1{,}500{,}000 / 31 \rceil = 48{,}388`$ 个链表块；
3. 纯载荷 1,464.8 MiB 叠加 11.8 MiB（+0.8%）元数据，堆内存 30 s 内净增 1,476.7 MiB（若为 64 B 事件，同样 48,388 块消耗 103.4 MiB，元数据占比 +12.9%）；
4. 2 GiB 容器随即触顶被内核 `SIGKILL` 强杀，无 panic 栈残留。

换成有界 `sync_channel(4096)` 后，在途内存封顶压在 $`4{,}096 \times 1{,}032\ \text{B} \approx 4.0\ \text{MiB}`$，上游凭 `try_send` 的 `Full` 返回值执行采样丢弃或限流，把隐蔽 OOM 转为可观测背压。

![Rust 并发原语选型三问：先定域再定锁与背压](assets/13-send-sync-mutex-channel/fig-09.svg)

---

## 第 6 章 · Runbook：并发原语排障、静态门禁与压测核查清单

- [ ] **拦截依赖树中的已知通道与 `Send`/`Sync` 内存漏洞**：升级或发版检测到 `crossbeam-channel` 处于 `0.5.12–0.5.14`、`rustc` 处于 `1.78.0–1.86.0`、`parking_lot < 0.12.4` 或存在任意 `RUSTSEC` 内存破坏通告（阈值 = 0），阻断发布并升级。命令：`cargo audit --deny warnings && cargo tree -p crossbeam-channel -p parking_lot`。事故：Materialize [[21]](https://rustsec.org/advisories/RUSTSEC-2025-0024.html)、`parking_lot#465` [[24]](https://github.com/Amanieu/parking_lot/issues/465)。
- [ ] **编译期阻断跨 `.await` 持锁并排查隐式 `block_on`**：Tokio 项目 CI 开启 `await_holding_lock` 为 `deny`（告警阈值 = 0），并审查所有 `block_on(` 调用点是否位于同步锁守卫作用域内。命令：`cargo clippy --all-targets -- -D clippy::await_holding_lock -D clippy::await_holding_refcell_ref && rg -n "block_on\(" src/`。事故：Turso [[22]](https://turso.tech/blog/how-to-deadlock-tokio-application-in-rust-with-just-a-single-mutex)。
- [ ] **审计全部手写 `unsafe impl Send`/`Sync` 泛型约束**：新增或改动 `unsafe impl` 时核查泛型参数是否齐备 `T: Send`/`T: Sync`、裸指针是否隔离在私有新类型，缺失 `// SAFETY:` 证明阈值 = 0。命令：`rg -n "unsafe\s+impl.*(Send|Sync)" src/`。事故：`RUSTSEC-2020-0142` [[25]](https://rustsec.org/advisories/RUSTSEC-2020-0142.html)。
- [ ] **清理稳态流量路径上的无界通道**：除启动一次性控制通道外，稳态路径无界 `mpsc::channel()`/`unbounded()` 数量阈值 = 0，统一换为有界容量并配 `try_send` 限流。命令：`rg -n "(mpsc::channel|unbounded)\(" src/`。事故：第 5.4 节 OOM 推演与 Materialize [[20]](https://materialize.com/blog/rust-concurrency-bug-unbounded-channels/)。
- [ ] **排查同线程 `RwLock::read()` 递归重入**：评审 `.read()` 调用点，单次读临界区建议 ≤ 15 行且不调可重入方法；用 `parking_lot` 时预发每 10 s 跑一次死锁检测。命令：`rg -n "\.read\(\)" src/` 与 `cargo test --features parking_lot/deadlock_detection`。事故：Snoyman [[23]](https://www.snoyman.com/blog/2024/01/best-worst-deadlock-rust/)。
- [ ] **定位 CPU `sys` 态尖刺与 futex 锁争用热点**：`sys` CPU 占比 > 15% 或 P99 延迟异常放大时采样 30 s 火焰图；若 `lock_contended` / `futex_wait` 合计样本 > 10%，拆分锁分片或压临界区至 < 1 µs。命令：`perf record -F 99 -g -p <PID> -- sleep 30 && perf report --stdio | head -n 60`。机制：第 2.1/2.3 节 [[5]](https://mara.nl/atomics/building-locks.html)。
- [ ] **抓取疑似死锁进程全线程调用栈**：QPS 跌零、CPU < 5% 且超时堆积 > 30 s 时先采全线程栈再重启，核查是否多条 Worker 卡在 `futex_wait` 或读写线程分别卡在 `read_contended`/`write_contended`。命令：`gdb -batch -ex "thread apply all bt" -p <PID> > /tmp/rust-threads.bt`。事故：Turso [[22]](https://turso.tech/blog/how-to-deadlock-tokio-application-in-rust-with-just-a-single-mutex)、Snoyman [[23]](https://www.snoyman.com/blog/2024/01/best-worst-deadlock-rust/)。
- [ ] **监控 Tokio Worker 阻塞与长 poll 指标**：接入 `RuntimeMetrics` 或 `tokio-console`，若 `worker_mean_poll_time > 1 ms` 或长 poll（> 10 ms）超 5 次/s，剥离异步上下文内的同步锁与阻塞 I/O。命令：`RUSTFLAGS="--cfg tokio_unstable" cargo run` 配合 `tokio-console`。事故：第 5.2 节 Turso 单锁死锁。
- [ ] **高频短命扇出用 `std::thread::scope` 去 `Arc`**：每轮派生 ≥ 8 线程且共享 ≥ 2 份局部数据时，以 `thread::scope` 替代 `spawn` + `Arc::clone` 省堆分配与 RMW。命令：`rg -n "Arc::clone|thread::spawn" src/` 并配合 `cargo bench` 复核。机制：第 1.3 节 [[7]](https://blog.rust-lang.org/2022/08/11/Rust-1.63.0/)。
- [ ] **规范 `Mutex` 毒化恢复与 `clear_poison`**：审计 `.lock().unwrap()`，可重建状态在 `unwrap_or_else` 修复数据后调用 `clear_poison()`（Rust 1.77+），防单次可恢复 panic 扩散。命令：`rg -n "\.lock\(\)\.(unwrap|expect)" src/`。机制：第 2.2 节 [[10]](https://blog.rust-lang.org/2024/03/21/Rust-1.77.0/)。
- [ ] **夜间 CI 常态化执行 Miri 与 ASan 并发压测**：涉及自定义 `unsafe` 并发结构或升级锁/通道版本时，Linux 下跑 ≥ 30 min ASan 高并发用例，检出任意 double-free / data race（阈值 = 0）即阻断合入。命令：`cargo +nightly miri test && RUSTFLAGS="-Zsanitizer=address" cargo +nightly test --target x86_64-unknown-linux-gnu --release`。事故：Materialize [[20]](https://materialize.com/blog/rust-concurrency-bug-unbounded-channels/)。
- [ ] **监控有界通道水位与满载拒绝率**：暴露核心通道 `len / capacity` 与 `try_send` 拒绝率，水位持续 60 s > 80% 预警、拒绝率 > 0.5% 触发限流或消费者扩容，本地容量复算跑 `python3 calc/13.py`。事故：第 5.4 节背压推演。

---

## 延伸阅读

本书相邻篇目：

- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：panic 展开期 `Drop` 顺序与双重 panic 行为。
- [RS-10｜语言机制｜async/await、Future 与 Pin](./10-async-pin-await.md) 与 [RS-11｜语言机制｜executor、Waker 与 reactor 的内部](./11-executor-waker-reactor.md)：`Future` 状态机捕获 `!Send` 守卫与 Tokio 工作池调度。
- [RS-14｜并发与同步｜atomic、内存序与 happens-before](./14-atomics-memory-ordering.md)：`Acquire`/`Release`/`AcqRel`/`Relaxed` 硬件屏障语义。
- [RS-15｜并发与同步｜Cell、RefCell、UnsafeCell 与内部可变性](./15-cell-unsafe-cell-interior-mut.md) 与 [RS-18｜内存与不安全｜Box、Rc、Arc、Weak 与 COW](./18-box-rc-arc-weak.md)：内部可变性与引用计数实现。

兄弟书相关篇目：

- [Go 源码长卷 · GS-13 channel](https://zyaochen.github.io/go-source-scroll/13-channel/) 与 [GS-14 Mutex、WaitGroup、atomic、Pool](https://zyaochen.github.io/go-source-scroll/14-sync-primitives/)：对照 Go 运行时集成的通道与 1.0 ms 饥饿模式互斥锁。
- [SRE-Runtime · 07 锁争用与伪共享](https://zyaochen.github.io/sre-runtime/07-lock-contention-false-sharing/)、[08 进程内背压与内存队列](https://zyaochen.github.io/sre-runtime/08-inprocess-backpressure-memory-queues/) 与 [19 线上泄漏与死锁 Profiling](https://zyaochen.github.io/sre-runtime/19-online-leak-deadlock-profiling/)。
- [SRE-System · 01 CPU 缓存硬件](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/) 与 [05 系统调用、锁与 eBPF](https://zyaochen.github.io/sre-system/05-syscall-lock-ebpf/)。

---

## 参考文献

[1] The Rust Project Developers. The Rustonomicon: Send and Sync (2025) [https://doc.rust-lang.org/nomicon/send-and-sync.html](https://doc.rust-lang.org/nomicon/send-and-sync.html)

[2] The Rust Project Developers. The Rustonomicon: Poisoning (2025) [https://doc.rust-lang.org/nomicon/poisoning.html](https://doc.rust-lang.org/nomicon/poisoning.html)

[3] sunface. 《Rust 语言圣经》（rust-course）多线程并发编程 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[4] Mara Bos. Rust Atomics and Locks, Chapter 1: Basics of Rust Concurrency (2023) [https://mara.nl/atomics/basics.html](https://mara.nl/atomics/basics.html)

[5] Mara Bos. Rust Atomics and Locks, Chapter 9: Building Our Own Locks (2023) [https://mara.nl/atomics/building-locks.html](https://mara.nl/atomics/building-locks.html)

[6] The Rust Release Team. Announcing Rust 1.62.0: Thinner, faster mutexes on Linux (2022) [https://blog.rust-lang.org/2022/06/30/Rust-1.62.0/](https://blog.rust-lang.org/2022/06/30/Rust-1.62.0/)

[7] The Rust Release Team. Announcing Rust 1.63.0: Scoped threads (2022) [https://blog.rust-lang.org/2022/08/11/Rust-1.63.0/](https://blog.rust-lang.org/2022/08/11/Rust-1.63.0/)

[8] The Rust Release Team. Announcing Rust 1.67.0: std::sync::mpsc implementation updated (2023) [https://blog.rust-lang.org/2023/01/26/Rust-1.67.0/](https://blog.rust-lang.org/2023/01/26/Rust-1.67.0/)

[9] The Rust Release Team. Announcing Rust 1.72.0: impl<T: Send> Sync for mpsc::Sender<T> (2023) [https://blog.rust-lang.org/2023/08/24/Rust-1.72.0/](https://blog.rust-lang.org/2023/08/24/Rust-1.72.0/)

[10] The Rust Release Team. Announcing Rust 1.77.0: Mutex::clear_poison and RwLock::clear_poison (2024) [https://blog.rust-lang.org/2024/03/21/Rust-1.77.0/](https://blog.rust-lang.org/2024/03/21/Rust-1.77.0/)

[11] Alex Crichton. Rust RFC 1066: Safe mem::forget (2015) [https://rust-lang.github.io/rfcs/1066-safe-mem-forget.html](https://rust-lang.github.io/rfcs/1066-safe-mem-forget.html)

[12] Mara Bos. Rust RFC 3151: Scoped threads in the standard library (2021) [https://rust-lang.github.io/rfcs/3151-scoped-threads.html](https://rust-lang.github.io/rfcs/3151-scoped-threads.html)

[13] rust-lang/rust. Issue #24292: std::thread::JoinGuard (and scoped) are unsound because of reference cycles (2015) [https://github.com/rust-lang/rust/issues/24292](https://github.com/rust-lang/rust/issues/24292)

[14] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/marker.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/marker.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/marker.rs)

[15] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/sys/sync/mutex/futex.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/sync/mutex/futex.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/sync/mutex/futex.rs)

[16] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/sys/sync/rwlock/futex.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/sync/rwlock/futex.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/sync/rwlock/futex.rs)

[17] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/sync/mpmc/list.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/mpmc/list.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/mpmc/list.rs)

[18] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/sync/mpmc/array.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/mpmc/array.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sync/mpmc/array.rs)

[19] rust-lang/rust. Issue #134645: Tracking Issue for sync_nonpoison and nonpoison_{condvar,mutex,rwlock} (2024) [https://github.com/rust-lang/rust/issues/134645](https://github.com/rust-lang/rust/issues/134645)

[20] Petros Angelatos (Materialize). Diagnosing a Double-Free Concurrency Bug in Rust's Unbounded Channels (2025) [https://materialize.com/blog/rust-concurrency-bug-unbounded-channels/](https://materialize.com/blog/rust-concurrency-bug-unbounded-channels/)

[21] RustSec Advisory Database. RUSTSEC-2025-0024: crossbeam-channel double free on Drop (CVE-2025-4574) (2025) [https://rustsec.org/advisories/RUSTSEC-2025-0024.html](https://rustsec.org/advisories/RUSTSEC-2025-0024.html)

[22] Piotr Jastrzebski (Turso). How to deadlock Tokio application in Rust with just a single mutex (2024) [https://turso.tech/blog/how-to-deadlock-tokio-application-in-rust-with-just-a-single-mutex](https://turso.tech/blog/how-to-deadlock-tokio-application-in-rust-with-just-a-single-mutex)

[23] Michael Snoyman. My Best and Worst Deadlock in Rust (2024) [https://www.snoyman.com/blog/2024/01/best-worst-deadlock-rust/](https://www.snoyman.com/blog/2024/01/best-worst-deadlock-rust/)

[24] Amanieu/parking_lot. Issue #465: RwLock::try_write_for corrupts the lock's state to 0xffffffffffffffff sometimes (2025) [https://github.com/Amanieu/parking_lot/issues/465](https://github.com/Amanieu/parking_lot/issues/465)

[25] RustSec Advisory Database. RUSTSEC-2020-0142: syncpool Send bound needed on T (CVE-2020-36462) (2021) [https://rustsec.org/advisories/RUSTSEC-2020-0142.html](https://rustsec.org/advisories/RUSTSEC-2020-0142.html)

[26] Joshua Barretto (zesterer). flume: A safe and fast multi-producer, multi-consumer channel (2024) [https://github.com/zesterer/flume](https://github.com/zesterer/flume)

---

上一篇：[RS-12｜语言机制｜Pin/Projection 与自引用结构](./12-pin-project-self-referential.md) · [目录](./README.md) · 下一篇：[RS-14｜并发与同步｜atomic、内存序与 happens-before](./14-atomics-memory-ordering.md)
