# RS-11｜语言机制｜executor、Waker 与 reactor 的内部

> **一句话**：Rust 标准库不内置异步运行时，而是在 `core::task` 中以 16 B 的 `Waker`（数据指针加 32 B 静态 `RawWakerVTable`）锁定统一唤醒协议，将单次分配任务内存、256 槽工作窃取调度、128 操作协作预算与基于 `mio` 边缘触发的事件驱动 reactor 交给 Tokio、`smol` 等用户态运行时实现。
>
> 🎯 **这篇文档解决什么问题**：
> - 业务逻辑一行未改，仅将 Tokio 从 1.50.x 升至 1.52.1，高 QPS 短耗时服务的聚合 CPU 却净增 +8.5%，`worker_park_count` 升至 2.6×、`worker_steal_count` 升至 18.4×；
> - 纯安全 Rust 调用 `tokio::time::Interval::tick().await`，在 Tokio 1.54.0 多线程运行时下偶发断言崩溃与任务引用计数损坏；
> - 自定义非阻塞 `Future` 单测全绿，上线后却出现 CPU 闲置、连接永久停在 `Poll::Pending` 且文件描述符一路涨至触顶；
> - 热连接持续可读或任务调用旧版 `yield_now()` 自唤醒时，同核兄弟任务与 I/O 驱动长期挨饿，P99 尾延迟剧烈抬升。
>
> 使用方式：第 1 章剖析 `Waker`/`RawWaker` 与任务状态机；第 2 章从手写最小执行器过渡到 Tokio 单次分配与工作窃取环；第 3 章拆解 `mio`、`ScheduledIo` 与 128 协作预算；第 4 章对比 Tokio、`smol`、`futures-rs`、`mio` 与 Go GMP；第 5 章复盘 Tokio `RUSTSEC-2026-0384`、`#8065`、`#5223`、Cloudflare Pingora 实践及 `EPOLLET` 泄漏推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **标准库把运行时契约压缩成 16 B 手工胖指针，`Option<Waker>` 零额外字节**：Rust 1.36 经 RFC 2592 稳定 `Waker`/`RawWaker` 取代 `futures 0.1` 的 TLS 句柄 [[3]](https://rust-lang.github.io/rfcs/2592-futures.html)[[4]](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)。Rust 1.91.1 `wake.rs` 以 8 B `data` 加 8 B `&'static RawWakerVTable`（32 B）承载唤醒，借非空空位将 `Option<Waker>` 压至 16 B；Rust 1.51 稳定 `Wake`，1.82–1.85 补齐 `const`、`data`/`vtable` 与 `Waker::noop`，Nightly `#118959` 推进免原子计数的 `LocalWaker` [[5]](https://blog.rust-lang.org/2021/03/25/Rust-1.51.0/)[[6]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)[[7]](https://blog.rust-lang.org/2024/11/28/Rust-1.83.0/)[[8]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)[[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/task/wake.rs)[[11]](https://github.com/rust-lang/rust/issues/118959)。
- **生产级 Executor 吞吐来自单次堆分配与 256 槽工作窃取环**：Tokio 2019 年重写最高提速 10×，将两次堆分配压成单块 128 B 对齐 `Cell<T, S>`（10 万任务省 10 万次分配），每 Worker 配 256 槽（2,048 B）本地环与 LIFO 槽 [[12]](https://tokio.rs/blog/2019-10-scheduler)[[19]](https://github.com/tokio-rs/tokio/blob/master/tokio/src/runtime/scheduler/multi_thread/queue.rs)。但静默快路径敏感：Tokio 1.51.0（`#7431`）为修不可窃取 LIFO 槽（`#4941`）删去 `should_notify` 短路，致高 QPS 服务 CPU +8.5%（`#8065`），1.52.2 回退 [[25]](https://github.com/tokio-rs/tokio/issues/4941)[[26]](https://github.com/tokio-rs/tokio/issues/8065)。
- **Reactor 借 32 位代际位段化解 `EPOLLET` 竞态，驱动同步疏漏仍会击穿安全 Rust**：`mio` 在 Linux 固定启用 `EPOLLET` [[15]](https://github.com/tokio-rs/mio)；Tokio 128 B 对齐的 `ScheduledIo` 将 16 位就绪掩码、15 位驱动 tick（周期 32,768）与 1 位 `SHUTDOWN` 压入单个 `AtomicUsize`，防旧 `WouldBlock` 错清刚到事件 [[22]](https://github.com/tokio-rs/tokio/blob/master/tokio/src/runtime/io/scheduled_io.rs)。一旦驱动侧跳过同步释放 `Waker`（如 Tokio 1.54.0 `Interval` 竞态 `RUSTSEC-2026-0384`），安全 Rust 仍会发生 UAF [[23]](https://rustsec.org/advisories/RUSTSEC-2026-0384.html)。
- **协作式运行时无法抢占计算循环，靠 128 预算与 `defer` 队列守住尾延迟**：Tokio 0.2.14 引入 128 操作预算，部分场景尾延迟降近 3× [[13]](https://tokio.rs/blog/2020-04-preemption)[[21]](https://github.com/tokio-rs/tokio/blob/master/tokio/src/task/coop/mod.rs)；1.23.0（`#5223`）将 `yield_now()` 延至驱动轮询后再唤醒，防自唤醒饿死 reactor [[24]](https://github.com/tokio-rs/tokio/pull/5223)。预算管不住同步阻塞，两次 `.await` 间耗时超 10–100 µs 即迁 `spawn_blocking` 或 `rayon` [[14]](https://ryhl.io/blog/async-what-is-blocking/)。
- **生态于 2025 年收拢至 Tokio 与 `smol` 双轨**：`async-std` 停更（`RUSTSEC-2025-0052`），官方建议迁往模块化 `smol`（`async-task` + `async-io`） [[28]](https://rustsec.org/advisories/RUSTSEC-2025-0052.html)[[16]](https://github.com/smol-rs/async-task)[[17]](https://github.com/smol-rs/async-io)；大规模代理以 Tokio 工作窃取为主力，Cloudflare Pingora 借此承载日均超 1 万亿次请求，较 NGINX 省 70% CPU 与 67% 内存 [[27]](https://blog.cloudflare.com/how-we-built-pingora-the-proxy-that-connects-cloudflare-to-the-internet/)。

沿着「结构、时序、成本、演进」四维，本篇落在异步运行时底层：剖析 `Waker`、`Cell`、`Local` 环与 `ScheduledIo` 布局，追踪 `poll -> Pending -> epoll_wait -> wake -> re-poll` 时序，以 `calc/11.py` 复算单次分配收益、128 预算减饿死倍数、`#8065` 唤醒指纹与 `EPOLLET` 泄漏速率，并串起 `futures 0.1` 至 Rust 1.91.1 与 Tokio 1.54 的演进（阅读地图对照《Rust 异步编程书》[[1]](https://rust-lang.github.io/async-book/02_execution/03_wakeups.html) 与《Rust 语言圣经》[[2]](https://github.com/sunface/rust-course)，源码细节核自 Rust 1.91.1 与 Tokio/mio 上游）。边界：`async/await` 状态机与 `Pin` 归 [RS-10](./10-async-pin-await.md)，`Pin` 投影与 `Stream` 归 [RS-12](./12-pin-project-self-referential.md)，AFIT/RPITIT 归 [RS-08](./08-generics-monomorphization.md)，同步锁死锁归 [RS-13](./13-send-sync-mutex-channel.md)，内核 `epoll` 细节引至 [SRE-System](https://zyaochen.github.io/sre-system/05-syscall-lock-ebpf/)，Go 调度对照见 [GS-11](https://zyaochen.github.io/go-source-scroll/11-gmp-scheduler/) 与 [GS-12](https://zyaochen.github.io/go-source-scroll/12-preemption-sysmon/)。

![Rust 异步运行时演进：从 TLS 到 Waker 与协作预算](assets/11-executor-waker-reactor/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `Waker` 为何用手工 vtable，并发 `wake()` 会重复入队吗 | 16 B `RawWaker`、32 B vtable、`Wake`、Tokio 6 位状态 + 58 位引用计数 | `rustc`、`tokio-console` |
| 第 2 章 | 最小 Executor 怎么跑，Tokio 靠什么提速 10 倍，LIFO 槽为何难窃取 | 最小 `block_on`/Executor、单次 `Cell` 分配、256 槽环、LIFO 槽与 `should_notify` | `RuntimeMetrics`、`cargo bench` |
| 第 3 章 | `epoll` 如何精准唤醒任务，热连接为何饿死兄弟任务与驱动 | `mio` `EPOLLET`、`ScheduledIo` 32 位位段、`event_interval=61`、`Budget(128)`、`defer` | `tokio-console`、`perf` |
| 第 4 章 | Tokio、`smol`、`futures-rs`、`mio` 如何选型，与 Go GMP 差在哪 | 工作窃取 vs `current_thread`/no-steal vs 模块化栈、协作让步 vs 信号抢占 | `cargo tree`、压测基线 |
| 第 5 章 | 生产运行时踩过哪些真实内存与调度故障 | Tokio `RUSTSEC-2026-0384` UAF、`#8065` CPU +8.5%、`#5223` / Pingora、`EPOLLET` 泄漏 | `cargo audit`、Prometheus、ASan |
| 第 6 章 | 线上异步挂死、唤醒暴涨或 P99 抬升如何排查设门禁 | 12 项量化核查清单、指标阈值与静态门禁 | `cargo audit`、`tokio-console`、`perf` |

---

## 第 1 章 · `Waker`、`RawWaker` 与任务状态机：标准库唯一的异步运行时协议

Rust 生态之所以能同时运行 Tokio、`smol` 与无堆嵌入式执行器，在于标准库仅定义「如何通知执行器重跑任务」，绝不限定任务的堆布局与队列形态。这份跨运行时协议的全部物理载体就是 `core::task` 里的几个极小类型。

### 1.1 `RawWaker`（16 B）与 `RawWakerVTable`（32 B）：手工胖指针与空位优化

2016 年的 `futures 0.1` 将任务句柄藏在 TLS 里经 `task::current()` 隐式获取。RFC 2592（2018-11，Rust 1.36 稳定）废弃 TLS 改为在 `Future::poll` 显式传入 `&mut Context<'_>`，让手写组合子、子调度器（如 `FuturesUnordered`）与 `no_std` 环境脱离全局线程状态 [[3]](https://rust-lang.github.io/rfcs/2592-futures.html)[[4]](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)。

标准库未选 `Arc<dyn Wake>`，是因为那会把内存管理焊死在标准 `Arc` 上，阻断单次分配任务与嵌入式静态表方案。`library/core/src/task/wake.rs`（Rust 1.91.1）改用手工虚表 [[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/task/wake.rs)：

```rust
// library/core/src/task/wake.rs (Rust 1.91.1 节选)
pub struct RawWaker { data: *const (), vtable: &'static RawWakerVTable }
pub struct RawWakerVTable {
    clone: unsafe fn(*const ()) -> RawWaker,
    wake: unsafe fn(*const ()),
    wake_by_ref: unsafe fn(*const ()),
    drop: unsafe fn(*const ()),
}
#[repr(transparent)]
pub struct Waker { waker: RawWaker } // unsafe impl Send + Sync
```

按 `calc/11.py` 复算 64 位架构下的字节布局：

| 类型 | 64 位体积 | 关键字段与布局说明 | 稳定版本 / 状态 |
|---|---:|---|---|
| `RawWaker` | 16 B | 8 B `data: *const ()` + 8 B `vtable: &'static RawWakerVTable` | Rust 1.36 |
| `RawWakerVTable` | 32 B | 4 × 8 B 函数指针，常驻只读段 | Rust 1.36 |
| `Waker` | 16 B | `#[repr(transparent)]` 透明包裹 `RawWaker`，`Send + Sync + Unpin` | Rust 1.36 |
| `Option<Waker>` | 16 B | 复用 `vtable: &'static` 非空引用空位，`None` 编码为 `vtable == 0` | Rust 1.36 |
| `Context<'a>`（1.36） | 8 B | 单字段 `waker: &'a Waker` | Rust 1.36 |
| `Context<'a>`（1.91.1） | 32 B | 8 B `waker` + 8 B `local_waker` + 16 B `ExtData<'a>`（`&mut dyn Any` 空位） | `local_waker` / `ext` 为 Nightly |
| `&mut Context<'_>` | 8 B | 传入 `Future::poll` 的实参，恒占单寄存器 | Rust 1.36 |

`Context<'a>` 另含两枚 ZST 标记：`PhantomData<fn(&'a ()) -> &'a ()>` 锁定 `'a` 不变性，`PhantomData<*mut ()>` 剥夺 `Send`/`Sync` 防止把上下文送往他线程。围绕这一 16 B 契约，Rust 1.51 稳定安全 `alloc::task::Wake` [[5]](https://blog.rust-lang.org/2021/03/25/Rust-1.51.0/)；Rust 1.82 将 `Waker::from_raw` 与 `Context::from_waker`/`waker` 放进 `const` [[6]](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)；Rust 1.83 稳定 `Waker::new`/`data`/`vtable` [[7]](https://blog.rust-lang.org/2024/11/28/Rust-1.83.0/)；Rust 1.85 稳定零分配只读静态 `Waker::noop()` [[8]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)；Rust 1.91.1 则在 Nightly `#118959` 推进由 `Rc` 驱动、免原子同步的 `LocalWaker` [[11]](https://github.com/rust-lang/rust/issues/118959)。

![Waker 与 RawWakerVTable 的 16 B 与 32 B 内存剖面](assets/11-executor-waker-reactor/fig-02.svg)

### 1.2 `wake` vs `wake_by_ref`、`will_wake` 常量去重与 `alloc::task::Wake`

高频唤醒路径的隐蔽开销往往源于冗余原子计数，四条虚表操作各司其职 [[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/task/wake.rs)：

- **`wake(self)` 消费所有权免额外加减**：源码先用 `ManuallyDrop::new(self)` 跳过 `Waker::drop`，将现成引用权直接转交虚表 `wake`；Reactor 从槽位 `Option::take()` 出 `Waker` 后调 `wake()` 可省去一次原子 `fetch_add`。
- **`wake_by_ref(&self)` 借用唤醒**：不消耗句柄，优于 `waker.clone().wake()` 带来的两次多余原子操作。
- **`clone_from(&mut self, source: &Self)` 借 `will_wake` 短路**：`Future` 每次返 `Pending` 前均需刷新保存的 `Waker`（防任务迁移），`clone_from` 先以 `a_data == b_data && ptr::eq(a_vtable, b_vtable)` 判同，命中则零原子操作。

为保证 `ptr::eq(a_vtable, b_vtable)` 不因跨代码生成单元（CGU）复制静态表而误判，`library/alloc/src/task.rs`（Rust 1.91.1）给 `raw_waker` 与内部 `clone_waker` 同时标注了 `#[inline(always)]`，迫使 LLVM IR 将两处常量提升的 `RawWakerVTable` 去重为同一静态地址 [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/task.rs)。在 Rust 1.51 之前，`futures-rs` 的 `ArcWake` 与零原子临时借用 `waker_ref` 承担了同类角色 [[18]](https://github.com/rust-lang/futures-rs)。

### 1.3 `Task` 实体与 Tokio 单字原子状态机

顶层 `Future` 被 `spawn` 后，执行器需为其维护堆内存、返回值/`JoinHandle` 唤醒槽及并发状态机。Tokio 在 `tokio/src/runtime/task/state.rs` 将 6 位状态标志与 58 位强引用计数合并进单个 `AtomicUsize` [[12]](https://tokio.rs/blog/2019-10-scheduler)：

```rust
// tokio/src/runtime/task/state.rs (上游 master 节选)
const RUNNING: usize       = 0b00_0001; // 正在执行 Future::poll
const COMPLETE: usize      = 0b00_0010; // 已产出 Ready 或终止
const NOTIFIED: usize      = 0b00_0100; // 已在运行队列，或 poll 期间收到新唤醒
const JOIN_INTEREST: usize = 0b00_1000; // 存在 JoinHandle
const JOIN_WAKER: usize    = 0b01_0000; // JoinHandle 已登记 Waker
const CANCELLED: usize     = 0b10_0000; // 已被 abort() 取消
const INITIAL_STATE: usize = (REF_ONE * 3) | JOIN_INTEREST | NOTIFIED; // REF_COUNT_SHIFT = 6
```

初始强引用为 3，分别对应入队的 `Notified`、外部 `JoinHandle` 与运行时 `OwnedTasks` 列表。当多线程并发调用 `waker.wake()` 时，CAS 仅在首次把 `NOTIFIED` 从 0 翻 1 且任务非 `RUNNING`/`COMPLETE` 时真正入队；若任务恰在另一核 `RUNNING`，CAS 仅置 `NOTIFIED = 1`，待该核结束本次 `poll` 后统一重排。多次唤醒由此自动合并，既防止侵入式链表重复入队，又保证每次 `wake()` 后至少触发一次 `poll`。

![Tokio Task 6 位状态机与 58 位引用计数流转](assets/11-executor-waker-reactor/fig-03.svg)

---

## 第 2 章 · Executor 内部解剖：从最小执行器到 Tokio 工作窃取调度器

剥离一切框架，仅凭标准库即可拼出一个可运行定时与异步网络任务的最小执行器；再对照它暴露出的四处瓶颈，便能看清 Tokio 调度器每一项优化的来历。

### 2.1 手写最小 `block_on`、`TimerFuture` 与多任务 Executor

对照《Rust 异步编程书》[[1]](https://rust-lang.github.io/async-book/02_execution/03_wakeups.html) 与 Rust 1.91.1 `alloc::task::Wake` [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/task.rs)，下面约 70 行零依赖 Rust 骨架完整串起了 `block_on`、多任务 `Executor`/`Spawner` 与叶子 `TimerFuture`：

```rust
use std::future::Future;
use std::pin::{Pin, pin};
use std::sync::{Arc, Mutex, mpsc};
use std::task::{Context, Poll, Wake, Waker};
use std::thread::{self, Thread};
use std::time::Duration;

struct ThreadWaker(Thread);
impl Wake for ThreadWaker {
    fn wake(self: Arc<Self>) { self.0.unpark(); }
    fn wake_by_ref(self: &Arc<Self>) { self.0.unpark(); }
}

pub fn block_on<T>(fut: impl Future<Output = T>) -> T {
    let mut fut = pin!(fut);
    let waker = Waker::from(Arc::new(ThreadWaker(thread::current())));
    let mut cx = Context::from_waker(&waker);
    loop {
        match fut.as_mut().poll(&mut cx) {
            Poll::Ready(v) => return v,
            Poll::Pending => thread::park(),
        }
    }
}

struct Task {
    future: Mutex<Option<Pin<Box<dyn Future<Output = ()> + Send>>>>,
    sender: mpsc::SyncSender<Arc<Task>>, // 换 crossbeam-channel 可扩多 Worker
}
impl Wake for Task {
    fn wake(self: Arc<Self>) { let _ = self.sender.send(self); }
    fn wake_by_ref(self: &Arc<Self>) { let _ = self.sender.send(Arc::clone(self)); }
}

pub struct Spawner { sender: mpsc::SyncSender<Arc<Task>> }
impl Spawner {
    pub fn spawn(&self, fut: impl Future<Output = ()> + Send + 'static) {
        let task = Arc::new(Task { future: Mutex::new(Some(Box::pin(fut))), sender: self.sender.clone() });
        let _ = self.sender.send(task);
    }
}
pub struct Executor { ready_queue: mpsc::Receiver<Arc<Task>> }
impl Executor {
    pub fn new(cap: usize) -> (Self, Spawner) {
        let (sender, ready_queue) = mpsc::sync_channel(cap);
        (Self { ready_queue }, Spawner { sender })
    }
    pub fn run(&self) {
        while let Ok(task) = self.ready_queue.recv() {
            let mut slot = task.future.lock().unwrap();
            if let Some(mut fut) = slot.take() {
                let waker = Waker::from(Arc::clone(&task));
                let mut cx = Context::from_waker(&waker);
                if fut.as_mut().poll(&mut cx).is_pending() { *slot = Some(fut); }
            }
        }
    }
}

struct SharedState { completed: bool, waker: Option<Waker> }
pub struct TimerFuture { state: Arc<Mutex<SharedState>> }
impl TimerFuture {
    pub fn new(dur: Duration) -> Self {
        let state = Arc::new(Mutex::new(SharedState { completed: false, waker: None }));
        let bg = Arc::clone(&state);
        thread::spawn(move || {
            thread::sleep(dur);
            let w = { let mut s = bg.lock().unwrap(); s.completed = true; s.waker.take() };
            if let Some(w) = w { w.wake(); } // 锁外唤醒防重入死锁
        });
        Self { state }
    }
}
impl Future for TimerFuture {
    type Output = ();
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        let mut s = self.state.lock().unwrap();
        if s.completed { return Poll::Ready(()); }
        match s.waker.as_mut() {
            Some(old) => old.clone_from(cx.waker()),
            None => s.waker = Some(cx.waker().clone()),
        }
        Poll::Pending
    }
}
```

将 `TimerFuture` 换为包裹非阻塞 `TcpStream` 与 `mio::Poll` 的读写状态机，并在 `ready_queue` 为空时阻塞 `mio::Poll::poll()` 按 `Token` 取出对应 `Waker` 调用 `wake()`，就构成最小异步 TCP echo 服务器。

![最小 Executor 与 TimerFuture 一次完整唤醒时序](assets/11-executor-waker-reactor/fig-04.svg)

这套最小执行器在高并发下存在四处瓶颈：每次 `spawn` 触发 2 次堆分配（`Arc<Task>` 加 `Box::pin`）；每轮 `poll` 抢占 `Mutex` 且未合并重复 `wake()`；单一通道在多核下剧烈缓存行乒乓；缺少协作预算防止热连接独占线程。

### 2.2 Tokio 单次分配 `Cell<T, S>` 与 256 槽工作窃取环

2019 年 10 月 Tokio 完成调度器重写，微基准最高提速 10× 并显著压低 Hyper 与 Tonic 全栈延迟 [[12]](https://tokio.rs/blog/2019-10-scheduler)，核心是单次分配与去中心化队列。

在 `tokio/src/runtime/task/core.rs` 中，任务将 `Header`（状态字、全局队列侵入式指针 `queue_next`、`vtable`、`owner_id`）、`Core<T, S>`（调度器句柄、任务 ID、就地复用 `Future` 或 `Output` 的 `Stage<T>`）与 `Trailer`（`JoinHandle` 唤醒槽）合并为单块 `#[repr(C)]` 内存，且 `Header` 固定居首，令 `Waker` 仅传 `*mut Header` 即可虚表分派。为规避 x86 空间预取器双行拉取及 ARM 大核 128 B 缓存行伪共享，`Cell<T, S>` 标注 `#[repr(align(128))]`。由 `calc/11.py` 估算 104 B 固定头尾（`Header` 48 B + `Core` 元数据 16 B + `Trailer` 40 B）叠加不同 `Future` 体积的开销：

| `Future` 体积 | 原始 `Cell` 大小 | 128 B 对齐后大小 | 对齐填充 | 10 万并发任务堆占用 | 单次分配总 alloc | 旧版 2-Alloc 总 alloc |
|---:|---:|---:|---:|---:|---:|---:|
| 64 B | 168 B | 256 B | 88 B | 24.4 MiB | 100,000 次 | 200,000 次 |
| 256 B | 360 B | 384 B | 24 B | 36.6 MiB | 100,000 次 | 200,000 次 |
| 1,024 B | 1,128 B | 1,152 B | 24 B | 109.9 MiB | 100,000 次 | 200,000 次 |

除减少 50.0% 堆分配往返，`Stage<T>` 在任务完成时原地覆盖并立即析构 `Future`，免去结果通道二次分配。

队列层面上，`tokio/src/runtime/scheduler/multi_thread/queue.rs` 为每条 Worker 分配定长 256 槽环（`LOCAL_QUEUE_CAPACITY = 256`，仅 2,048 B）与零分配全局侵入式注入链表 [[19]](https://github.com/tokio-rs/tokio/blob/master/tokio/src/runtime/scheduler/multi_thread/queue.rs)：
- **打包双头指针防 ABA**：`head: AtomicU64` 低 32 位存真实头 `real`、高 32 位存窃取中起始位 `steal`；单写者 `tail: AtomicU32` 使本地 push/pop 无锁完成。
- **半数批量窃取**：空闲 Worker 通过 CAS 预占受害者队列最多半数（≤ 128 个）任务指针，拷入本地环后再推进 `steal` 追平 `real`。
- **满载批量溢出**：本地环满 256 槽再写入时，一次性将半数（128 个）旧任务加新任务共 129 个批量推入全局队列，摊薄锁争用。

![Tokio 单次分配 Task Cell 与 256 槽工作窃取环](assets/11-executor-waker-reactor/fig-05.svg)

### 2.3 LIFO 槽、窃取节流与 `schedule_local` 的静默快路径

借鉴 Go 的 `runnext`，Tokio 每 Worker 在 256 槽环前设有单槽 `lifo_slot: Option<Notified>`（`worker.rs`），使消息发送方唤醒的接收任务立刻在同核热缓存上运行 [[20]](https://github.com/tokio-rs/tokio/blob/master/tokio/src/runtime/scheduler/multi_thread/worker.rs)。为避免副作用，调度器设下三道护栏：

1. **连跑上限 `MAX_LIFO_POLLS_PER_TICK = 3`**：每轮最多连续从 LIFO 槽调度 3 次，防两任务来回乒乓饿死 FIFO 环。
2. **窃取节流**：限制并发处于 searching 状态的空闲 Worker 数量约在核数一半以内，防全核扫描打穿 `head` 缓存行。
3. **不可窃取与 `should_notify` 静默路径的拉锯**：Tokio 1.50 及以前，LIFO 槽不可被他核窃取（`#4941`），当原本为空的 LIFO 槽写入任务时 `should_notify = false` 直接走静默路径不唤醒休眠核；一旦本核执行长阻塞，槽内任务会被困住。但 2026 年 4 月 Tokio 1.51.0（`#7431`）把 LIFO 槽改为可窃取并移除 `should_notify` 短路后，反在高 QPS 微秒级服务上诱发唤醒风暴与 +8.5% CPU 回归（第 5.2 节） [[25]](https://github.com/tokio-rs/tokio/issues/4941)[[26]](https://github.com/tokio-rs/tokio/issues/8065)。

---

## 第 3 章 · Reactor 与协作调度：`mio` 边缘触发、`ScheduledIo` 与 128 操作预算

Executor 只调度已就绪任务，把 OS 文件描述符与定时器跃迁翻译成 `Waker::wake()` 是 Reactor（Tokio 中的 I/O 与 Timer 驱动）的职责。

### 3.1 从 `epoll` / `kqueue` / IOCP 到 `mio` 与 `ScheduledIo`

跨平台非阻塞事件多路复用主要由 `mio`（Tokio 底座）与 `polling`（`smol`/`async-io` 底座）提供 [[15]](https://github.com/tokio-rs/mio)[[17]](https://github.com/smol-rs/async-io)。在 Linux 上，`mio/src/sys/unix/selector/epoll.rs` 注册事件固定附加边缘触发位 `EPOLLET`（可读对应 `EPOLLET | EPOLLIN | EPOLLRDHUP`，可写对应 `EPOLLET | EPOLLOUT`）。相比水平触发每次回调都要 `EPOLL_CTL_MOD` 防惊群，边缘触发只在状态跃迁瞬间回报一次，大幅削减 `epoll_ctl` 开销，但要求用户态读/写循环持续至内核返回 `ErrorKind::WouldBlock`，且清理就绪位时不能误擦并发刚到达的新事件。

Tokio 在 `tokio/src/runtime/io/scheduled_io.rs` 以 128 B 对齐的 `ScheduledIo` 精准封堵这一竞态 [[22]](https://github.com/tokio-rs/tokio/blob/master/tokio/src/runtime/io/scheduled_io.rs)：

```rust
// tokio/src/runtime/io/scheduled_io.rs (上游 master 节选)
// | shutdown (1 bit) | driver tick (15 bits) | readiness (16 bits) |
const READINESS: bit::Pack = bit::Pack::least_significant(16);
const TICK: bit::Pack      = READINESS.then(15);
const SHUTDOWN: bit::Pack  = TICK.then(1);

#[repr(align(128))]
pub(crate) struct ScheduledIo {
    linked_list_pointers: UnsafeCell<linked_list::Pointers<Self>>,
    readiness: AtomicUsize, // 单字打包 16b 就绪掩码 + 15b 驱动 tick + 1b 关闭位
    waiters: Mutex<Waiters>, // AsyncRead / AsyncWrite 专用 Waker 与等待链表
}
```

唤醒闭环由五步组成：注册 socket 时，`ScheduledIo::token()` 直接编码自身指针 provenance 作为 `mio::Token`，省去哈希表查找；每轮 `epoll_wait` 返回前驱动递增 15 位 `TICK`（周期 $`2^{15} = 32{,}768`$），原子按位或入新就绪位与新 `TICK`，并在锁外经 `WakeList` 批量唤醒匹配的 `reader`/`writer` `Waker`；被唤醒的任务记下观察到的 `ReadyEvent { tick, ready, .. }` 后调非阻塞 `read(2)`；若内核返 `WouldBlock`，`clear_readiness` 仅在当前 `TICK` 仍等于 `event.tick` 时才清就绪位——即便纳秒间新包抵达推高了 `TICK`，旧读也绝不会擦除新事件；最后用 `clone_from` 登记 `Waker` 返回 `Pending`。

![Reactor 三层接线：OS 事件队列、ScheduledIo 与 Waker](assets/11-executor-waker-reactor/fig-06.svg)

### 3.2 驱动线程归属与 I/O 轮询节拍

Tokio 与 `smol` 对「谁调用 `epoll_wait`」选了两条路线：
- **Tokio 内嵌抢锁驱动**：不常驻独立 I/O 线程。忙碌时每条 Worker 每隔 `event_interval = 61` tick（借自 Go 的素数）尝试非阻塞 `try_lock` 抢驱动捞事件；空闲准备休眠时，抢到驱动锁的 Worker 阻塞在带最近定时器超时的 `epoll_wait`（同步推进时间轮），其余空闲 Worker 睡在条件变量上，少一次跨核唤醒跳数。
- **`smol` / `async-io` 协作接管 + 兜底线程**：首次使用 `Async` 或 `Timer` 时派生 `"async-io"` 后台线程运行 `polling`，同时允许 `async_io::block_on()` 在空闲时亲自接管事件轮询；后台线程仅作兜底，使 `async-io` 的 `Future` 可无缝跑在任意极简执行器里 [[17]](https://github.com/smol-rs/async-io)。

### 3.3 协作式调度的硬边界：128 操作预算、`yield_now` 延迟队列与阻塞隔离

Rust 的 `async` 状态机无编译期抢占点也无信号打断，调度权仅在返回 `Poll::Pending` 时交还执行器，由此浮现三类典型饥饿边界：

1. **热连接持续就绪（128 操作预算化解）**：千兆灌流下 `socket.read().await` 每次直返 `Ready` 会独占 Worker。Tokio 0.2.14 引入协作预算，`tokio/src/task/coop/mod.rs` 为每轮调度初始化 `Budget(Some(128))` [[13]](https://tokio.rs/blog/2020-04-preemption)[[21]](https://github.com/tokio-rs/tokio/blob/master/tokio/src/task/coop/mod.rs)。叶子资源返回 `Ready` 前调用 `poll_proceed(cx)` 扣 1 点预算，归零即强制返 `Pending` 并交出线程，官方测试在部分场景将尾延迟压低近 3×。按 `calc/11.py` 算例：持续可读 1,000 轮（5.0 µs/轮）的热连接在无预算时让兄弟任务空等 5,000 µs（5.0 ms）；启用 128 预算后缩至 $`128 \times 5.0\ \mu\text{s} = 640\ \mu\text{s}`$（0.64 ms），单轮最坏等待降 7.8×。
2. **自唤醒饿死驱动（`context::defer` 化解）**：手写 `cx.waker().wake_by_ref(); Poll::Pending` 会立刻落回 LIFO 槽反复重跑。Tokio 1.23.0（`#5223`）改造 `tokio::task::yield_now().await`，把唤醒挂入 Worker 级 `context::defer` 队列，等本轮兄弟任务与一次 I/O 及 Timer 驱动轮询结束后再冲刷唤醒 [[24]](https://github.com/tokio-rs/tokio/pull/5223)。
3. **同步阻塞与密集计算（预算完全无效）**：无 `.await` 的压缩、加解密、同步 `std::fs` 或同步锁等待（见 [RS-13](./13-send-sync-mutex-channel.md) 第 5.2 节 Turso 事故）会锁死整条 OS 线程。Alice Ryhl 给出的经验标尺为两次 `.await` 间耗时压在 10–100 µs 内：同步 I/O 迁入 `spawn_blocking`（默认上限约 500 线程，借标准 `Waker` 回唤），重计算迁入贴合核数的 `rayon` 池 [[14]](https://ryhl.io/blog/async-what-is-blocking/)。

![Tokio 128 协作预算与 yield_now 延迟唤醒如何保活驱动](assets/11-executor-waker-reactor/fig-07.svg)

---

## 第 4 章 · 运行时生态选型与跨语言对照：Tokio、`smol`、`futures-rs`、`mio` 与 Go GMP

2025 年 8 月 `async-std` 正式停更并发布 `RUSTSEC-2025-0052`（建议迁往 `smol`）后，Rust 异步运行时格局已收敛为 Tokio 与 `smol` 两条主力，辅以定制底座 `futures-rs` 与 `mio` [[28]](https://rustsec.org/advisories/RUSTSEC-2025-0052.html)。

### 4.1 四套异步运行时架构拆分与适用边界

- **Tokio `multi_thread`**：生态最完备，单次 `Cell` 分配、256 槽工作窃取环、128 协作预算与 `RuntimeMetrics` 齐全，适合请求方差大、需要跨线程共享上游连接池与缓存的代理与 RPC 服务 [[27]](https://blog.cloudflare.com/how-we-built-pingora-the-proxy-that-connects-cloudflare-to-the-internet/)。
- **Tokio `current_thread`（单线程 / No-Steal 池）**：保留 128 预算与全套 Tokio I/O，剥离工作窃取与跨核唤醒开销，配 `LocalSet` 可跑 `!Send` 任务；对连接可经 `SO_REUSEPORT` 按核均匀分流的短请求网关，可仿 Pingora `no-steal` 模式每核独立启一个 `current_thread` 规避跨核迁移。
- **`smol`（`async-executor` + `async-task` + `async-io`）**：将单次分配任务 `(Runnable, Task)` 与 `polling` I/O 驱动解耦为轻量 crate，编译快、二进制紧凑，是 `async-std` 存量项目首选迁移路径；但无全局 128 操作预算，高吞吐循环需显式控制让步 [[16]](https://github.com/smol-rs/async-task)[[17]](https://github.com/smol-rs/async-io)。
- **`futures-rs` 与裸 `mio`**：`futures-rs` 适合编写运行时无关的库与最小单测；裸 `mio` 不含 `Future`/任务抽象，适合嵌入宿主事件循环或极限低延迟自研协议栈 [[15]](https://github.com/tokio-rs/mio)[[18]](https://github.com/rust-lang/futures-rs)。

![Rust 四套异步运行时架构与调度策略横向对照](assets/11-executor-waker-reactor/fig-08.svg)

### 4.2 与 Go GMP 调度器的简短对照

对照《Go 源码长卷》[GS-11](https://zyaochen.github.io/go-source-scroll/11-gmp-scheduler/) 与 [GS-12](https://zyaochen.github.io/go-source-scroll/12-preemption-sysmon/)，Rust/Tokio 与 Go 在四处形成镜像取舍：

| 维度 | Rust + Tokio（协作状态机） | Go Runtime（GMP 协程） | 工程后果 |
|---|---|---|---|
| 任务内存形态 | 编译器定长 `Future` 枚举，单块 `Cell`（典型 256–1,152 B） | 初始 2 KiB 可动态增长/复制的 goroutine 栈 | Rust 单任务常驻内存更省；跨 `.await` 大局部数组会撑大 `Future` |
| 调度与防饿死 | 纯协作 + 128 操作预算 + `yield_now` defer | 函数序言检查 + `sysmon` 10 ms 信号异步抢占 | Go 容忍偶发同步循环；Rust 需严守 10–100 µs 无阻塞边界 |
| I/O 驱动解耦 | 借 16 B `Waker` 解耦，`mio`/`polling`/`io_uring` 可换 | 内置 `netpoll` 绑定运行时 | Rust 一套 `Future` 通吃芯片到代理；Go 业务免运行时选型 |
| 运行时体积与 GC | 零 GC、无后台 `sysmon`，尾延迟确定性高 | 并发三色标记 GC + 监控线程 | Rust P99 抖动小，但库作者需承担 `Send`/`Pin` 契约成本 |

线上进程治理与多语言事件循环排障另见 [SRE-Runtime · 06 事件循环与异步调度](https://zyaochen.github.io/sre-runtime/06-event-loop-async-gil/) 与 [23 C++/Rust 原生服务 SRE](https://zyaochen.github.io/sre-runtime/23-cpp-rust-native-service-sre/)。

---

## 第 5 章 · 典型故障与公开事故：从定时器 Waker 竞态 UAF 到 LIFO 唤醒风暴

安全业务代码免于数据竞争，但执行器与驱动底层 `unsafe` 状态机、调度启发式回归及边缘触发契约违背仍会引发真实生产故障。

### 5.1 【公开事故】Tokio 1.54.0 `Interval` 与时间驱动 `Waker` 竞态 UAF（2026-10）

- **时间与症状**：2026 年 10 月 21 日上报、22 日发布的 `RUSTSEC-2026-0384`（`CVE-2026-115567` / `GHSA-5wjr-9356-4wc8`）仅影响 `tokio` v1.54.0（`< 1.54.0` 与 `>= 1.54.1` 免疫） [[23]](https://rustsec.org/advisories/RUSTSEC-2026-0384.html)：在多线程运行时中，纯安全代码调用 `tokio::time::Interval::poll_tick`（含 `.tick().await`）触发断言 panic、任务引用计数损坏乃至堆破坏，造成生产服务崩溃。
- **根因**：修复 PR `tokio-rs/tokio#8692` 说明，v1.54.0 合入的 `#8458`（commit `af4f3c2a`）为移除定时器持有的运行时句柄，删掉了 `TimerEntry` 与 `time_alt::Timer` 的 `Drop` 同步实现，使 `Sleep::reset_without_timer` 释放已到期条目时跳过与时间驱动线程的同步。由于时间驱动的 `StateCell::fire` 会先将定时器标记为已注销、再取出并触发其 `Waker`，多线程交错下并发执行的 `Interval::poll_tick` 看到已注销便立刻析构或覆写该条目，驱动线程随后解引用悬垂地址读取 `Waker` 与任务状态，在安全 Rust 中构成 data race 与 use-after-free（`Sleep`/`Timeout` 未走此路径故不受影响）。
- **处置**：维护者于 2026 年 10 月 21 日合并回退 PR `#8692`，发布 `tokio` v1.54.1 并在 crates.io 撤回 v1.54.0。
- **遗留与教训**：`Waker` 的安全不变量横跨任务侧析构与驱动侧异步触发两条线程；跳过驱动同步栅栏的清理优化极易在常规单测下逃逸，需靠 `cargo audit` 与高并发 Loom/ASan 压测兜底。

### 5.2 【公开事故】Tokio 1.51.0–1.52.1 可窃取 LIFO 槽唤醒风暴致生产 CPU +8.5% 回归（2026-04～05）

- **时间与症状**：2026 年 4 月 18 日，`tokio-rs/tokio#8065` 披露了一套 x86_64 Linux Docker、4 Worker 高 QPS 短耗时查询服务（微秒级无 I/O handler）的生产回归 [[26]](https://github.com/tokio-rs/tokio/issues/8065)：相同业务二进制把 `tokio` 从 1.50.x 升至 1.52.1 后聚合 CPU 净增约 +8.5%，显式调用 `Builder::disable_lifo_slot()` 仍无法恢复。
- **根因**：Tokio 1.51.0（2026-04-03）合入 `#7431` 将 LIFO 槽改为可窃取以修复 `#4941` [[25]](https://github.com/tokio-rs/tokio/issues/4941)，重构 `worker.rs::schedule_local` 时误删了原本用于空 LIFO 槽静默快路径的 `should_notify` 短路。结果无论是否开启 LIFO 槽，只要存在休眠 Worker，本地放入短任务便无条件调 `notify_parked_local()`。

按 `#8065` 同机房稳态 `RuntimeMetrics`（5 s 刷新、30 s 抓取）与 `calc/11.py` 复算对照：

| 观测指标（每 Worker 稳态均值） | Tokio 1.50.x（健康） | Tokio 1.52.1（回归） | 变化倍数（复算） | 诊断角色 |
|---|---:|---:|---:|---|
| `worker_park_count` 速率 | 547 /s | 1,430 /s | 2.6×（Δ +883.0 /s） | 核心唤醒风暴指纹 |
| `worker_noop_count / worker_park_count` | 0.12 | 0.47 | 3.9×（报告约 4.0×） | 近半数唤醒无活可干重睡 |
| 折算 `worker_noop_count` 速率 | 65.6 /s | 672.1 /s | Δ +606.5 /s | 多出 883/s 中 606.5/s 纯空转 |
| `worker_steal_count` 速率 | 17 /s | 312 /s | 18.4× | 被叫醒 Worker 频繁窃取 |
| `worker_total_busy_duration` 速率 | 0.034 | 0.047 | 1.38× | 对应约 +8.5% 聚合 CPU |
| `worker_local_schedule_count` 速率 | 1,041 /s | 1,087 /s | 1.04× | 对照组：业务流量等价 |
| `worker_overflow_count` 速率 | 0 /s | 0 /s | — | 排除 256 槽溢出干扰 |

差分火焰图确认新增 CPU 消耗落在非驱动 Worker 的 `Condvar::wait` 与驱动 Worker 的 `epoll_wait` 上：多出的 883.0 次/s 唤醒里 606.5 次/s 空跑，仅约 276.5 次/s 抢到工作。
- **处置**：2026 年 5 月 4 日合并回退 PR `#8100`，发布 Tokio 1.52.2（并回植 1.51.2）且重开 `#4941`。
- **遗留与教训**：升级运行时版本须对照 `worker_park_count`、`noop / park` 与 `steal_count` 调度指纹；空醒率超 30% 即说明唤醒策略过激。

### 5.3 【公开事故】Tokio `yield_now()` 自唤醒饿死驱动（2022-11）与 Cloudflare Pingora 工作窃取实践（2022-09）

- **时间与症状**：Tokio 1.23.0 之前，长循环插入 `tokio::task::yield_now().await` 仍会导致 I/O 与定时器大面积滞后（`#5223`） [[24]](https://github.com/tokio-rs/tokio/pull/5223)。同期 2022 年 9 月，Cloudflare 复盘自研 Rust 代理 Pingora 替换 NGINX 的生产实践：Pingora 日均承载超 1 万亿次请求，以 Tokio 多线程工作窃取取代多进程模型 [[27]](https://blog.cloudflare.com/how-we-built-pingora-the-proxy-that-connects-cloudflare-to-the-internet/)。
- **根因与架构对照**：旧版 `yield_now()` 在 `poll` 内直接立即唤醒自身，令调度器未轮询资源驱动便重跑同一任务；而 NGINX 多进程隔离使各进程连接池碎片化且无法跨核消化长尾重请求。
- **处置与实测**：Tokio 1.23.0（2022-12-05）经 `#5223` 改用 per-worker `defer` 队列，将让步任务延至驱动轮询后再重排；Cloudflare Pingora 借单进程 Tokio 工作窃取全局共享上游连接池，同等流量下 CPU 降约 70%、内存降约 67%，中位 TTFB 降 5 ms、P95 TTFB 降 80 ms，大客户上游连接复用率从 87.1% 升至 99.92%（新建源站连接少 160×）。
- **遗留与教训**：任务让步需把执行权让渡到 Reactor 驱动之后；而 Pingora 后续同时提供 `stealing` 与每核 `current_thread` 的 `no-steal` 风味，亦说明工作窃取是否开启应视连接池共享与负载均衡特征而定。

### 5.4 【示意】`EPOLLET` 边缘触发漏读至 `WouldBlock` 与 `Waker` 漏刷新引发的 FD 耗尽推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/11.py` 复算得出）。

某协议网关基于裸 `mio::net::TcpStream`（Linux 默认 `EPOLLET` 边缘触发）自研 `AsyncFrameReader`：socket 就绪后仅读一次 1,024 B 缓冲，帧未凑齐即返回 `Poll::Pending` 而未循环读至 `ErrorKind::WouldBlock`；或在任务经 `tokio::select!` 迁移后仅做 `if self.waker.is_none()` 写入而未调用 `clone_from(cx.waker())`。

当客户端一次发来 4,096 B 请求包时：
1. `epoll_wait` 仅在接收缓冲由 0 跃至 4,096 B 时发一次 `EPOLLIN`；
2. 网关读走 1,024 B 后内核仍滞留 $`4{,}096 - 1{,}024 = 3{,}072\ \text{B}`$，客户端等回包不再发送新数据，内核永不触发第二次边缘通知；
3. 若该半包挂死以 200 req/s 累积，每任务占 1,024 B 堆与 1 个 FD：300 s 内堆积 $`200 \times 300 = 60{,}000`$ 个僵尸任务、58.6 MiB 堆内存与 60,000 个 FD；
4. 容器默认 `ulimit -n = 65,536` 在 $`65{,}536 / 200 = 327.7\ \text{s}`$（5.5 分钟）后耗尽，`accept(2)` 全量返 `EMFILE`，宿主机 CPU 仍低于 5%。

修复只需守住两条契约：自定义 `mio` 读循环读到 `ErrorKind::WouldBlock` 再清就绪位；所有手写 `Future` 返回 `Pending` 前统一用 `waker.clone_from(cx.waker())` 刷新句柄并配顶层超时。

![Rust 异步任务卡死与尾延迟尖刺排障决策树](assets/11-executor-waker-reactor/fig-09.svg)

---

## 第 6 章 · Runbook：异步运行时排障、调度指标门禁与回归核查清单

- [ ] **拦截高危运行时与停更依赖**：检出 `tokio == 1.54.0`（`RUSTSEC-2026-0384`）、`tokio 1.51.0–1.52.1`（`#8065`）或 `async-std`（`RUSTSEC-2025-0052`）时（阈值 = 0）阻断发版，升级 `tokio >= 1.54.1` 或迁往 `smol`。命令：`cargo audit --deny warnings && cargo tree -p tokio -p async-std`。事故：[[23]](https://rustsec.org/advisories/RUSTSEC-2026-0384.html)[[26]](https://github.com/tokio-rs/tokio/issues/8065)[[28]](https://rustsec.org/advisories/RUSTSEC-2025-0052.html)。
- [ ] **监控 Worker 平均 poll 耗时与长 poll**：采集 `RuntimeMetrics` 的 `worker_mean_poll_time` 与 poll 直方图，均值 > 1 ms 或 > 10 ms 长 poll 超 5 次/s 告警。命令：`RUSTFLAGS="--cfg tokio_unstable" cargo run` 配合 `tokio-console`。机制：第 3.3 节 [[14]](https://ryhl.io/blog/async-what-is-blocking/)。
- [ ] **比对调度唤醒健康指纹**：升级 `tokio` 后对比 `worker_park_count`、`noop / park` 与 `steal_count`；空醒比 > 0.30 或同流量 `park` 速率跳涨 > 1.8× 即核查调度版本。命令：监控侧计算 `rate(tokio_worker_noop_count[1m]) / rate(tokio_worker_park_count[1m])`。事故：`tokio#8065` [[26]](https://github.com/tokio-rs/tokio/issues/8065)。
- [ ] **剥离异步路径内的同步阻塞与重计算**：Worker CPU > 85% 且尾延迟抬升时抓 30 s 火焰图，将 `std::fs`、`thread::sleep` 或 > 100 µs 无 `.await` 循环迁至 `spawn_blocking`（I/O）或 `rayon`（CPU）。命令：`perf record -F 99 -g -p <PID> -- sleep 30 && perf report --stdio | head -n 60`。机制：[[14]](https://ryhl.io/blog/async-what-is-blocking/)。
- [ ] **审计手写 `Future::poll` 的 `Waker` 刷新与自唤醒**：确认所有 `impl Future` 返 `Pending` 前均调 `clone_from(cx.waker())`，且无裸 `wake_by_ref(); Poll::Pending`（改用 `yield_now().await`），违例阈值 = 0。命令：`rg -n "impl.*Future\s+for|wake_by_ref\(\)" src/`。事故：`tokio#5223` [[24]](https://github.com/tokio-rs/tokio/pull/5223)。
- [ ] **排查永久休眠任务与 `EPOLLET` 漏读**：CPU < 10% 且存活任务或 FD 连续 5 min 净增 > 1,000 时，用 `tokio-console` 筛 `idle > 60 s` 且 `wakes == 0` 任务，查 `mio` 读循环是否读至 `WouldBlock`。命令：`ls /proc/<PID>/fd | wc -l && tokio-console http://127.0.0.1:6669`。事故：第 5.4 节（`python3 calc/11.py`）。
- [ ] **监控 `local_queue` 溢出与全局队列积压**：`worker_overflow_count > 0` 持续 60 s 或 `global_queue_depth > 256` 时，加 `tokio::sync::Semaphore` 限流防 129 任务批量溢出打满全局锁。命令：采集 `worker_overflow_count()` 与 `global_queue_depth()`。机制：第 2.2 节 [[19]](https://github.com/tokio-rs/tokio/blob/master/tokio/src/runtime/scheduler/multi_thread/queue.rs)。
- [ ] **监控 `spawn_blocking` 队列深度与线程水位**：`blocking_queue_depth > 64` 或活跃阻塞线程 > 400（默认上限 512）时，排查慢盘/慢 DNS 并隔离专用池。命令：采集 `blocking_queue_depth()` 与 `num_blocking_threads()`。机制：第 3.3 节 [[14]](https://ryhl.io/blog/async-what-is-blocking/)。
- [ ] **限制巨型 `Future` 体积防 `Cell` 内存放大**：CI 启用 `clippy::large_futures`（阈值 16 KiB，高频连接任务压至 ≤ 1 KiB），大状态机按需 `Box::pin`。命令：`cargo clippy --all-targets -- -D clippy::large_futures` 与 `RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release`。机制：第 2.2 节。
- [ ] **清理生产代码中的 `Waker::noop()` 误用**：确认非测试路径 `Waker::noop` 出现次数 = 0，防丢弃唤醒通知。命令：`rg -n "Waker::noop" src/`。机制：第 1.1 节 [[8]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)。
- [ ] **压测对比 `multi_thread` 与每核 `current_thread`（no-steal）**：对单请求 < 50 µs 且可经 `SO_REUSEPORT` 均匀分流的无共享代理，若 no-steal 令 CPU 与 P99 同时降 ≥ 10% 则切换。命令：`cargo bench` 配 `mpstat -P ALL 1`。案例：Pingora 后续在 `pingora-runtime` 中提供 `Steal` / `NoSteal` 双模式（2022 年初版工作窃取实践见 [[27]](https://blog.cloudflare.com/how-we-built-pingora-the-proxy-that-connects-cloudflare-to-the-internet/)）。
- [ ] **自定义 `RawWaker` 与执行器代码跑通 Miri 与 Loom**：凡改动 `RawWakerVTable` 或无锁调度状态机，CI 跑 Miri 与 Loom（失败阈值 = 0），拦截引用泄漏与 `Waker` UAF。命令：`cargo +nightly miri test && RUSTFLAGS="--cfg loom" cargo test --release`。事故：[[23]](https://rustsec.org/advisories/RUSTSEC-2026-0384.html)[[12]](https://tokio.rs/blog/2019-10-scheduler)。

---

## 延伸阅读

本书相邻篇目：

- [RS-08｜类型与容器｜泛型、单态化与动态分派的代价](./08-generics-monomorphization.md)：`dyn` 虚表代价与 `async fn in trait`（AFIT）/ RPITIT 演进。
- [RS-10｜语言机制｜async/await、Future 与 Pin](./10-async-pin-await.md)：`async fn` 状态机降级与 `Pin` 不可移动契约。
- [RS-12｜语言机制｜Pin/Projection 与自引用结构](./12-pin-project-self-referential.md)：安全结构投影、`PhantomPinned` 与异步 `Stream`。
- [RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md)：同步 `Mutex` 跨 `block_on` 锁死 Tokio（Turso 事故）与无锁 `mpmc`。
- [RS-14｜并发与同步｜atomic、内存序与 happens-before](./14-atomics-memory-ordering.md)：状态机与工作窃取环背后的 `Acquire`/`Release`/`AcqRel` 内存序。

兄弟书相关篇目：

- [Go 源码长卷 · GS-11 GMP 调度器](https://zyaochen.github.io/go-source-scroll/11-gmp-scheduler/) 与 [GS-12 抢占与 sysmon](https://zyaochen.github.io/go-source-scroll/12-preemption-sysmon/)：对照 Go 256 槽本地队列、`runnext`、信号异步抢占与 `netpoll`。
- [SRE-Runtime · 05 线程池与舱壁隔离](https://zyaochen.github.io/sre-runtime/05-thread-pools-bulkheads/)、[06 事件循环与异步调度](https://zyaochen.github.io/sre-runtime/06-event-loop-async-gil/) 与 [23 C++/Rust 原生服务 SRE](https://zyaochen.github.io/sre-runtime/23-cpp-rust-native-service-sre/)。
- [SRE-System · 05 系统调用、锁与 eBPF](https://zyaochen.github.io/sre-system/05-syscall-lock-ebpf/)：深入 Linux `epoll` 内核数据结构与系统调用开销。

---

## 参考文献

[1] The Rust Async Working Group. Asynchronous Programming in Rust: Task Wakeups with Waker (2024) [https://rust-lang.github.io/async-book/02_execution/03_wakeups.html](https://rust-lang.github.io/async-book/02_execution/03_wakeups.html)

[2] sunface. 《Rust 语言圣经》（rust-course）底层探秘：Future 执行与任务调度 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[3] Without Boats & Aaron Turon. Rust RFC 2592: Futures API (2018) [https://rust-lang.github.io/rfcs/2592-futures.html](https://rust-lang.github.io/rfcs/2592-futures.html)

[4] The Rust Release Team. Announcing Rust 1.36.0: The Future is here! (2019) [https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)

[5] The Rust Release Team. Announcing Rust 1.51.0: Stabilized task::Wake (2021) [https://blog.rust-lang.org/2021/03/25/Rust-1.51.0/](https://blog.rust-lang.org/2021/03/25/Rust-1.51.0/)

[6] The Rust Release Team. Announcing Rust 1.82.0: const Waker and Context APIs (2024) [https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/](https://blog.rust-lang.org/2024/10/17/Rust-1.82.0/)

[7] The Rust Release Team. Announcing Rust 1.83.0: Waker::new, Waker::data, and Waker::vtable (2024) [https://blog.rust-lang.org/2024/11/28/Rust-1.83.0/](https://blog.rust-lang.org/2024/11/28/Rust-1.83.0/)

[8] The Rust Release Team. Announcing Rust 1.85.0 and Rust 2024: std::task::Waker::noop (2025) [https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)

[9] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/task/wake.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/task/wake.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/task/wake.rs)

[10] The Rust Project Developers. Rust 1.91.1 Source: library/alloc/src/task.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/task.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/alloc/src/task.rs)

[11] rust-lang/rust. Issue #118959: Tracking Issue for LocalWaker (2023) [https://github.com/rust-lang/rust/issues/118959](https://github.com/rust-lang/rust/issues/118959)

[12] Carl Lerche (Tokio). Making the Tokio scheduler 10x faster (2019) [https://tokio.rs/blog/2019-10-scheduler](https://tokio.rs/blog/2019-10-scheduler)

[13] Carl Lerche (Tokio). Reducing tail latencies with automatic cooperative task yielding (2020) [https://tokio.rs/blog/2020-04-preemption](https://tokio.rs/blog/2020-04-preemption)

[14] Alice Ryhl. Async: What is blocking? (2020) [https://ryhl.io/blog/async-what-is-blocking/](https://ryhl.io/blog/async-what-is-blocking/)

[15] Tokio Contributors. Mio — Metal I/O library for Rust (2025) [https://github.com/tokio-rs/mio](https://github.com/tokio-rs/mio)

[16] smol-rs Contributors. async-task: Task abstraction for building executors (2025) [https://github.com/smol-rs/async-task](https://github.com/smol-rs/async-task)

[17] smol-rs Contributors. async-io: Async I/O and timers powered by polling (2025) [https://github.com/smol-rs/async-io](https://github.com/smol-rs/async-io)

[18] The Rust Project Developers. futures-rs: Zero-cost asynchronous programming in Rust (2025) [https://github.com/rust-lang/futures-rs](https://github.com/rust-lang/futures-rs)

[19] Tokio Contributors. Tokio Source: tokio/src/runtime/scheduler/multi_thread/queue.rs (2026) [https://github.com/tokio-rs/tokio/blob/master/tokio/src/runtime/scheduler/multi_thread/queue.rs](https://github.com/tokio-rs/tokio/blob/master/tokio/src/runtime/scheduler/multi_thread/queue.rs)

[20] Tokio Contributors. Tokio Source: tokio/src/runtime/scheduler/multi_thread/worker.rs (2026) [https://github.com/tokio-rs/tokio/blob/master/tokio/src/runtime/scheduler/multi_thread/worker.rs](https://github.com/tokio-rs/tokio/blob/master/tokio/src/runtime/scheduler/multi_thread/worker.rs)

[21] Tokio Contributors. Tokio Source: tokio/src/task/coop/mod.rs (2026) [https://github.com/tokio-rs/tokio/blob/master/tokio/src/task/coop/mod.rs](https://github.com/tokio-rs/tokio/blob/master/tokio/src/task/coop/mod.rs)

[22] Tokio Contributors. Tokio Source: tokio/src/runtime/io/scheduled_io.rs (2026) [https://github.com/tokio-rs/tokio/blob/master/tokio/src/runtime/io/scheduled_io.rs](https://github.com/tokio-rs/tokio/blob/master/tokio/src/runtime/io/scheduled_io.rs)

[23] RustSec Advisory Database. RUSTSEC-2026-0384: Race condition in tokio::time::Interval on Tokio v1.54.0 (CVE-2026-115567) (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0384.html](https://rustsec.org/advisories/RUSTSEC-2026-0384.html)

[24] Carl Lerche (tokio-rs/tokio). Pull Request #5223: rt: yield_now defers task until after driver poll (2022) [https://github.com/tokio-rs/tokio/pull/5223](https://github.com/tokio-rs/tokio/pull/5223)

[25] tokio-rs/tokio. Issue #4941: rt: make the LIFO slot in the multi-threaded scheduler stealable (2022) [https://github.com/tokio-rs/tokio/issues/4941](https://github.com/tokio-rs/tokio/issues/4941)

[26] tokio-rs/tokio. Issue #8065: Performance regression on high-QPS short-handler workloads since 1.51.0 (2026) [https://github.com/tokio-rs/tokio/issues/8065](https://github.com/tokio-rs/tokio/issues/8065)

[27] Yuchen Wu & Andrew Hauck (Cloudflare). How we built Pingora, the proxy that connects Cloudflare to the Internet (2022) [https://blog.cloudflare.com/how-we-built-pingora-the-proxy-that-connects-cloudflare-to-the-internet/](https://blog.cloudflare.com/how-we-built-pingora-the-proxy-that-connects-cloudflare-to-the-internet/)

[28] RustSec Advisory Database. RUSTSEC-2025-0052: async-std has been discontinued (2025) [https://rustsec.org/advisories/RUSTSEC-2025-0052.html](https://rustsec.org/advisories/RUSTSEC-2025-0052.html)

---

上一篇：[RS-10｜语言机制｜async/await、Future 与 Pin](./10-async-pin-await.md) · [目录](./README.md) · 下一篇：[RS-12｜语言机制｜Pin/Projection 与自引用结构](./12-pin-project-self-referential.md)
