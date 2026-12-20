# RS-16｜并发与同步｜线程局部存储与 thread_local

> **一句话**：Rust 把线程局部存储（TLS）拆成编译期作用域屏障与运行期平台状态机——稳定接口 `thread_local!` 借 `LocalKey<T>` 函数指针 thunk 与闭包阻断跨线程逃逸及单线程重入别名，而在 Rust 1.91.1 的 `library/std/src/sys/thread_local/` 中，按平台分派为单线程直落、原生 `2×2` 存储矩阵与 `os.rs` 堆盒回退三条路径。
>
> 🎯 **这篇文档解决什么问题**：
> - 将 Rust 编成 Linux `cdylib` 或 Node.js 原生模块，加载即报 `cannot allocate memory in static TLS block`，或 `dlclose` 卸载后线程退出触发 `SIGSEGV`，抑或热重载插件永不卸载；
> - 跨平台服务在 Linux 上常年平稳，迁到 Windows 后因 `thread_local!` 析构调 JNI 分离或同步原语，在进程退出与线程回收期静默死锁；
> - 热循环内读 `thread_local!` 比 C `_Thread_local` 慢近一倍，加上 `const { ... }` 块后状态分支与差距一并消失；
> - 高并发线程池在 `thread_local!` 缓存百 KiB 缓冲，或在 Tokio 任务里跨 `.await` 读写 OS TLS，引发内存按线程线性放大或任务间串值。
>
> 使用方式：第 1 章剖析 `#[thread_local]`、`thread_local!` 与 `LocalKey<T>`；第 2 章解剖 Rust 1.91.1 `sys/thread_local` 三层分派与 `2×2` 矩阵；第 3 章拆解四大平台析构钩子、Windows Loader Lock 与 `dlclose` 雷区；第 4 章对比 `thread_local` crate、`tokio::task_local!` 与 Rust for Linux Per-CPU；第 5 章复盘四起公开事故与一起内存放大推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **`#[thread_local]` 长期未稳，稳定版靠 `LocalKey<T>` 闭包同时拦住悬垂引用与单线程重入别名**：底层 `#[thread_local]`（Nightly `#29594`）直连 LLVM TLS 与段寄存器（x86_64 `%fs` / aarch64 `TPIDR_EL0`），因跨平台兼容、`&'static T` 逃逸与协程挂起悬垂而未稳定 [[7]](https://github.com/rust-lang/rust/issues/29594)。`library/std/src/thread/local.rs`（Rust 1.91.1）借 `LocalKey<T>` thunk 与 `with`/`try_with`（Rust 1.26）把 `&T` 锁死在闭包帧内 [[1]](https://doc.rust-lang.org/std/thread/struct.LocalKey.html)[[3]](https://releases.rs/docs/1.26.0/)[[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/thread/local.rs)，Rust 1.73 经 RFC 3184 补齐 `LocalKey<Cell/RefCell>` 便捷方法并在 `set()` 中跳过多余默认初始化 [[5]](https://blog.rust-lang.org/2023/10/05/Rust-1.73.0/)[[6]](https://rust-lang.github.io/rfcs/3184-thread-local-cell-methods.html)。
- **`const { ... }` 与 `2×2` 原生矩阵把热路径压至零状态字节**：matklad 10 亿步基准测得懒初始化 `thread_local!` 耗时 487 ms（0.49 ns/步），比 C `_Thread_local` 的 239 ms（0.24 ns/步）慢 2.04× [[8]](https://matklad.github.io/2020/10/03/fast-thread-locals-in-rust.html)。Rust 1.59 稳定 `const {}`（Rust 1.71 补录文档） [[4]](https://blog.rust-lang.org/2023/07/13/Rust-1.71.0/)，叠加 PR `#126523` 重构的 `sys/thread_local/native` 四形态存储，使 `const` + `!Drop` 类型（如 `Cell<u64>`）直落裸 8 B 原值，较懒初始化省 8 B 状态填充、较 `os.rs` 省 16 B 堆盒 [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/native/mod.rs)[[14]](https://github.com/rust-lang/rust/pull/126523)。
- **析构钩子在 Linux、macOS 与 Windows 彻底分叉，`dlclose` 与 Loader Lock 是两道硬红线**：Linux glibc 2.18+ 弱链接 `__cxa_thread_atexit_impl` 会为动态库钉死卸载锁（`rust#59629`），回退 glibc 2.17 `pthread_key_create` 在 `dlclose` 后触发 `__nptl_deallocate_tsd()` 段错误（`rust#91979`），Android Bionic 反复加载约 127 轮即耗尽键槽崩溃（`rust#134820`） [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/destructors/linux_like.rs)[[20]](https://github.com/rust-lang/rust/issues/91979)[[21]](https://github.com/rust-lang/rust/issues/134820)[[22]](https://github.com/rust-lang/rust/issues/59629)。Windows `.CRT$XLB` 回调全程持有 Loader Lock，析构内调 `JoinHandle::join()`（`rust#74875`）或 `jni-rs` `DetachCurrentThread`（QuestDB 2026-02 复盘与 `jni-rs#701`）即锁死全进程 [[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/guard/windows.rs)[[15]](https://github.com/rust-lang/rust/issues/74875)[[18]](https://questdb.com/blog/windows-dll-loader-lock-rust-jni-deadlock/)[[19]](https://github.com/jni-rs/jni-rs/issues/701)。
- **Linux `cdylib` 静态 TLS 预留池仅 2,048 B（新默认 512 B），单条大槽即可拒载**：2020-07 fasterthanli.me 复盘 Electron 加载 Rust N-API 模块报错 `cannot allocate memory in static TLS block`，因 `rand 0.6.5` 引入 `rand_hc` 使 `THREAD_RNG_KEY` 占 4,248 B（`0x1098`），超额 2.07× 击穿 glibc 预留上限 [[17]](https://fasterthanli.me/articles/a-dynamic-linker-murder-mystery)。
- **按实例、异步任务与内核态各需专用原语**：每实例动态隔离与跨线程归约用 `thread_local::ThreadLocal<T>`（64 位固定 63 指数桶、512 B 栈头，锁 `>= 1.1.4` 避开 `RUSTSEC-2022-0006`） [[23]](https://github.com/Amanieu/thread_local-rs)[[24]](https://rustsec.org/advisories/RUSTSEC-2022-0006.html)；异步跨 `.await` 用 `tokio::task_local!`（每次 `poll` 经 `mem::swap` 借壳 `std::thread_local!` 换槽） [[25]](https://docs.rs/tokio/latest/tokio/macro.task_local.html)；Linux 内核绕开用户态 `%fs`，借 `.data..percpu` 与 Rust for Linux `CpuGuard` 禁抢占实现单核无锁访问 [[26]](https://docs.kernel.org/core-api/this_cpu_ops.html)[[27]](https://www.socallinuxexpo.org/scale/22x/presentations/bringing-cpu-variables-rust-linux)。

沿着「结构、时序、成本、演进」四维，本篇剖析 `LocalKey<T>`、`native` `2×2` 矩阵、`os.rs` 与 `ThreadLocal<T>` 结构，追踪初始化、重入与跨平台析构时序，以 `calc/16.py` 复算字节、ns/步与内存放大倍数，并串联 Rust 1.0 至 1.91.1 演进（阅读地图参照《Rust 语言圣经》[[2]](https://github.com/sunface/rust-course) 与标准库文档 [[1]](https://doc.rust-lang.org/std/thread/struct.LocalKey.html)，细节以 Rust 1.91.1 源码核实）。边界：重入别名归 [RS-01](./01-ownership-borrow-nll.md)，析构展开归 [RS-03](./03-drop-raii-destructors.md)，异步调度归 [RS-11](./11-executor-waker-reactor.md)，锁原语归 [RS-13](./13-send-sync-mutex-channel.md)，内存序归 [RS-14](./14-atomics-memory-ordering.md)，内部可变性归 [RS-15](./15-cell-unsafe-cell-interior-mut.md)，全局分配器归 [RS-17](./17-allocator-global-alloc.md)。

![Rust TLS 四代演进：从懒初始化走到 2×2 原生矩阵](assets/16-thread-tls-localkey/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何 `#[thread_local]` 未稳、不写 `const {}` 慢在哪 | `LocalKey<T>` thunk、闭包防逃逸、RFC 3184、`const {}` | `rustc --emit=asm`、`cargo bench` |
| 第 2 章 | Rust 1.91.1 的 `thread_local!` 占几字节、有无堆分配 | 三层分派、`2×2` 矩阵、`!` 折叠与 `LazyKey` | `-Zprint-type-sizes`、`readelf -l` |
| 第 3 章 | 为何 `dlclose` 崩溃或卸不掉、Windows 析构为何卡死 | `__cxa_thread_atexit_impl`、`_tlv_atexit`、`.CRT$XLB` 与 Loader Lock | `objdump`、WinDbg、`gdb` |
| 第 4 章 | 动态实例、Tokio `.await` 与内核为何不能直用 `thread_local!` | `ThreadLocal<T>` 63 桶、`TaskLocalFuture::poll`、`PerCpu<T>` | `cargo audit`、`tokio-console` |
| 第 5 章 | 真实生产与生态踩过哪些 TLS 故障 | fasterthanli 溢出、QuestDB Loader Lock、`dlclose` 三连击、`RUSTSEC-2022-0006` | `readelf -sW`、Miri、WinDbg |
| 第 6 章 | 值班排查静态 TLS 溢出、析构死锁或内存放大怎么检 | 12 项量化门禁、动态库体检与压测阈值 | `readelf`、`cargo audit`、`clippy` |

---

## 第 1 章 · `#[thread_local]`、`thread_local!` 宏与 `LocalKey<T>` 契约

把全局变量切为每线程私有副本，横跨硬件段寄存器寻址、生命周期逃逸、单线程重入别名与跨平台析构秩序四道难题。Rust 将裸属性留在 Nightly，而在稳定版用宏与闭包建立安全边界。

### 1.1 `#[thread_local]` 为何长期停留在 Nightly（`#29594`）

C11 `_Thread_local` 与 GCC `__thread` 把变量放进 ELF `.tdata`（已初始化）与 `.tbss`（零初始化）段；OS 为每个新线程分配线程控制块（TCB）与静态 TLS 区块，并将基址载入专用寄存器（Linux x86_64 为 `%fs`，aarch64 为 `TPIDR_EL0`），访问仅需单条访存指令（`mov rax, qword ptr fs:[offset]`）。

Rust 的 `#[thread_local]` 直通 LLVM `thread_local`，自 2015 年 11 月起追踪在 `rust-lang/rust#29594`，截至 Rust 1.91.1 仍未稳定 [[7]](https://github.com/rust-lang/rust/issues/29594)。四项障碍锁住了它的稳定化：

1. **跨平台原生支持不均**：部分嵌入式与老旧 Unix 缺乏链接器原生 TLS，只能退回 `pthread_key_create` / `TlsAlloc`，无法在语言层承诺全目标一致。
2. **与普通 `static` 的 `'static` 及 `Sync` 语义冲突**：普通静态变量允许取 `&'static T` 跨线程传递，若套用在 TLS 上，主线程把 `&'static Cell<u64>` 发给子线程后退出，子线程立即触发 UAF 与数据竞争；而强求 `T: Sync` 又会令 `Cell`/`RefCell`/`Rc` 失效。
3. **跨协程与生成器挂起点悬垂**：若允许跨 `.await` 或 `yield` 持有指向 `#[thread_local]` 的借用，工作窃取调度器把任务迁至另一线程恢复时，原引用要么串读他人槽位，要么在前线程退出后悬垂。
4. **缺少统一析构与运行期初始化**：裸 `#[thread_local]` 只管理静态段布局，不挂接线程退出 `Drop`，也仅接受常量初值。

因此，Rust 1.91.1 仅在标准库内部受控使用 `#[thread_local]`，面向业务代码的稳定入口始终是 `thread_local!` 宏与 `std::thread::LocalKey<T>`。

### 1.2 `LocalKey<T>` 的 thunk 抽象、闭包作用域与 RFC 3184 便捷方法

在 Rust 1.91.1 的 `library/std/src/thread/local.rs` 中，`LocalKey<T>` 仅含一个函数指针字段 [[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/thread/local.rs)：

```rust
// library/std/src/thread/local.rs (Rust 1.91.1 节选)
pub struct LocalKey<T: 'static> {
    inner: fn(Option<&mut Option<T>>) -> *const T,
}
impl<T: 'static> LocalKey<T> {
    #[inline]
    pub fn try_with<F, R>(&'static self, f: F) -> Result<R, AccessError>
    where F: FnOnce(&T) -> R {
        let thread_local = unsafe { (self.inner)(None).as_ref().ok_or(AccessError)? };
        Ok(f(thread_local))
    }
    pub fn with<F, R>(&'static self, f: F) -> R
    where F: FnOnce(&T) -> R {
        match self.try_with(f) { Ok(r) => r, Err(err) => panic_access_error(err) }
    }
}
```

这套极简接口一举化解四类安全问题：

- **函数指针 thunk 桥接普通常量与线程静态槽**：`thread_local!` 展开为可跨模块导出的普通 `const NAME: LocalKey<T>`，而 Rust 禁止普通常量直接持有 `#[thread_local]` 地址（各线程地址不同）。经由无捕获函数指针 `inner` 中转，同 crate 内联与 LTO 下 LLVM 可完全去虚化；仅跨 crate 导出 `LocalKey` 时才可能残留一次间接调用。
- **高阶闭包锁死借用寿命**：`for<'a> FnOnce(&'a T) -> R` 把 `&T` 关在闭包调用帧内，既不能返回外层、也不能跨 `.await` 或跨线程移动，确保只要闭包在跑，当前线程 TCB 必然存活。
- **仅给 `&T` 防单线程重入别名**：哪怕绝无多线程并发，同一线程调用栈仍可在 `KEY.with(|r1| helper())` 中经 `helper()` 再次进入 `KEY.with(|r2| ...)`。若交出 `&mut T`，单线程内瞬间造出双重可变别名构成 UB，因此可变写入交给 `Cell<T>` / `RefCell<T>` 承接（见 [RS-15](./15-cell-unsafe-cell-interior-mut.md)）。即便生态基础库手写 `unsafe` 绕开这一层也会中招：2026 年 4 月 `rand` 披露 `RUSTSEC-2026-0097`，`ThreadRng` 重播种触发自定义日志回调重入 `rand::rng()`，在单线程内造出双重 `&mut`（详析见 [RS-01](./01-ownership-borrow-nll.md) 第 5.3 节） [[28]](https://rustsec.org/advisories/RUSTSEC-2026-0097.html)。
- **`try_with`（Rust 1.26）与冷路径分离**：线程退出析构期访问已销毁的 `LocalKey` 时，thunk 返回空指针，`try_with` 将其转为 `Err(AccessError)`，`with` 则调 `#[cold]` + `#[inline(never)]` 的 `panic_access_error` 把慢路径踢出热指令缓存 [[3]](https://releases.rs/docs/1.26.0/)[[9]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/thread/local.rs)。

![LocalKey::with 闭包锁死借用寿命并拦截析构期重入](assets/16-thread-tls-localkey/fig-02.svg)

Rust 1.73 经 RFC 3184 为两类高频封装补齐便捷方法：`LocalKey<Cell<T>>` 增加 `get`/`set`/`take`/`replace`（Rust 1.91.1 在 Nightly `#143989` 推进 `update`）；`LocalKey<RefCell<T>>` 增加 `with_borrow`/`with_borrow_mut`/`set`/`take`/`replace` [[5]](https://blog.rust-lang.org/2023/10/05/Rust-1.73.0/)[[6]](https://rust-lang.github.io/rfcs/3184-thread-local-cell-methods.html)。其中 `set()` 内部走 `initialize_with`，把入参打包为 `Some(&mut init)` 直接传给 thunk——若当前线程尚未初始化该槽位，便用入参就地完成初始化并彻底跳过默认构造闭包（即使默认表达式写着 `panic!()` 也不触发）。代价是单段热代码里连续多次调用 `.get()`/`.set()` 在非原生或跨 crate 场景下会重复寻址，不如合并进单次 `.with()` [[6]](https://rust-lang.github.io/rfcs/3184-thread-local-cell-methods.html)。

### 1.3 `const { ... }` 语法（Rust 1.59 / 1.71）与 matklad 基准算术

Rust 1.59 之前，`thread_local!` 一律走运行期懒初始化，哪怕初值是 `Cell::new(0)`，每次访问都要检查初始化状态位。2020 年 10 月，matklad 用 10 亿步（`STEPS = 1_000_000_000`）线程局部累加基准对比了 Rust `thread_local!` 与 C17 `_Thread_local` [[8]](https://matklad.github.io/2020/10/03/fast-thread-locals-in-rust.html)。经 `calc/16.py` 折算每步耗时与倍数：

| 实现方式 | 10 亿步总耗时 | 单步耗时 | 相对 C 基准 | 瓶颈归因 |
|---|---:|---:|---:|---|
| C17 `_Thread_local`（`clang -O3`） | 239 ms | 0.24 ns/步 | 1.00× | `%fs` 寻址外提到循环外，零状态分支 |
| Rust 懒初始化 `thread_local!` | 487 ms | 0.49 ns/步 | 2.04× | 循环内反复检查初始化态，阻断外提与向量化 |
| Rust 经 FFI 调 C TLS（无 LTO） | 1,198 ms | 1.20 ns/步 | 5.01× | 跨语言函数调用无法内联 |
| Rust 经 FFI 调 C TLS（跨语言 LTO） | 241 ms | 0.24 ns/步 | 1.00× | LTO 内联后与同轮 C（240 ms）及局部变量齐平 |

这一 2.04× 差距促成了 Rust 1.59 在 `thread_local!` 宏内稳定 `const { ... }` 语法（因 1.59 公告漏写，官方在 Rust 1.71 公告中补录文档） [[4]](https://blog.rust-lang.org/2023/07/13/Rust-1.71.0/)：

```rust
thread_local! {
    static LAZY_CNT: Cell<u32> = Cell::new(0);          // 懒初始化：每回访问须检 State
    static FAST_CNT: Cell<u32> = const { Cell::new(0) }; // Rust 1.59+：直落 .tbss/.tdata
}
```

仅加 `const {}`，标准库就能在编译期将 `!Drop` 类型切换至零状态字节的直存形态。

---

## 第 2 章 · Rust 1.91.1 `sys/thread_local` 源码解剖：三层路由与 2×2 原生矩阵

Rust 1.82–1.91 通过 PR `#116123`、`#122494`、`#123724`、`#125525` 与 `#126523` 重构了整套 TLS 底层，将原先散落各处的胶水收束至 `library/std/src/sys/thread_local/` [[14]](https://github.com/rust-lang/rust/pull/126523)。

### 2.1 三层平台分派：`no_threads`、`native` 与 `os`

`library/std/src/sys/thread_local/mod.rs` 借 `cfg_select!` 按平台能力切出三条独立实现：

1. **`no_threads.rs`（无线程目标）**：覆盖无 `atomics` 的 `wasm`、`uefi`、`zkvm` 与 `trusty`。地址空间仅有一条执行流，TLS 直接退化为普通 `static`（`const` 直存 `EagerStorage<T>`，懒初始化存 `UnsafeCell<Option<T>>`），零同步、无析构钩子。
2. **`native/`（支持 `target_thread_local`）**：覆盖 Linux、macOS、Windows、Android、BSD 与带 `atomics` 的 Wasm。以 `#[thread_local]` 放进原生 TLS 段，并按「是否 `const` × 是否需要 `Drop`」编译为 `2×2` 存储矩阵 [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/native/mod.rs)。
3. **`os.rs`（键式回退）**：无原生 TLS 目标借助操作系统键表（`pthread_key_create` / `TlsAlloc` / SGX / Xous），每线程首次访问在堆上分配 `Box<Value<T>>` [[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/os.rs)。

### 2.2 `native` `2×2` 矩阵与 `!`（never type）利基折叠

`library/std/src/sys/thread_local/native/mod.rs` 用 `const { if core::mem::needs_drop::<$t>() { ... } }` 在编译期选型 [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/native/mod.rs)：

```rust
// library/std/src/sys/thread_local/native/mod.rs (Rust 1.91.1 精简)
// | 初始化 \ 析构 | Drop                 | !Drop               |
// |:-------------:|:--------------------:|:-------------------:|
// | const         | EagerStorage<T>      | T（直接裸放）       |
// | lazy          | LazyStorage<T, ()>   | LazyStorage<T, !>   |
unsafe {
    LocalKey::new(const {
        if core::mem::needs_drop::<$t>() {
            |_| { #[thread_local] static VAL: EagerStorage<$t> = EagerStorage::new(__INIT); VAL.get() }
        } else {
            |_| { #[thread_local] static VAL: $t = __INIT; &VAL } // 零状态字节、零分支、零析构
        }
    })
}
```

四形态分工如下：

- **`const` + `!Drop` → 直接裸存 `T`**：如 `Cell<u64>`、`RefCell<[u8; 4096]>`，无 `State` 字节、不注册析构，生成机器码与 C `_Thread_local` 等价。
- **`const` + `Drop` → `EagerStorage<T>`**：如 `const { RefCell::new(Vec::new()) }`。初值编译期写入 `.tbss`/`.tdata`（空 `Vec` 零堆分配），`state: Cell<State>`（`Initial`/`Alive`/`Destroyed`，1 B）仅用于在首次访问时登记线程退出析构，热路径 1 次字节比较。
- **lazy + `!Drop` → `LazyStorage<T, !>`**：`native/lazy.rs` 定义 `enum State<D> { Uninitialized, Alive, Destroyed(D) }` 与 `DestroyedState` trait。对 `!Drop` 传入永不类型 `!`，编译器直接抹除 `Destroyed(!)` 变体并将 `register_dtor` 编译为空操作，裁掉 `Destroyed` 分支并留出枚举判别利基。
- **lazy + `Drop` → `LazyStorage<T, ()>`**：用 `UnsafeCell<MaybeUninit<T>>` 承载值；首次进入 `get_or_init_slow` 构造后经 `value.get().replace(MaybeUninit::new(v))` 写入，再看 `state.replace(State::Alive)` 旧值：若为 `Uninitialized` 则登记析构；若初始化闭包递归访问同一 key 令旧值已为 `Alive`，则对被覆盖旧值调用 `assume_init_drop()` 且不重复注册。

![native 2×2 矩阵与 os.rs 内存剖面：const !Drop 省掉全部状态与堆块](assets/16-thread-tls-localkey/fig-03.svg)

按 `calc/16.py` 依照 64 位 Unix `#[repr(Rust)]` 对齐规则复算四种常见类型的每线程字节数：

| 类型 `T` | 裸 `T` | `needs_drop` | `const` 路径（形态 / 字节） | `lazy` 路径（形态 / 字节） | `lazy` 增量 | `os.rs` 总占（TSD 8 B + 堆盒） |
|---|---:|---:|---|---:|---:|---:|
| `Cell<u64>` | 8 B | 否 | `T` 直存 / 8 B | `LazyStorage<T, !>` / 16 B | +8 B | 24 B（堆 16 B） |
| `RefCell<Vec<u8>>` | 32 B | 是 | `EagerStorage<T>` / 40 B | `LazyStorage<T, ()>` / 40 B | +8 B | 48 B（堆 40 B） |
| `String` | 24 B | 是 | `EagerStorage<T>` / 32 B | `LazyStorage<T, ()>` / 32 B | +8 B | 40 B（堆 32 B） |
| `RefCell<[u8; 4096]>` | 4,104 B | 否 | `T` 直存 / 4,104 B | `LazyStorage<T, !>` / 4,112 B | +8 B | 4,120 B（堆 4,112 B） |

两条规律直白可见：其一，64 位 8 B 对齐下，1 B 的 `State` 会带出 7 B 填充变成实打实的 +8 B，唯有 `const` + `!Drop` 彻底消去；其二，4,104 B 大数组直接放进静态 TLS 模板后，进程内每条 OS 线程（哪怕从不访问它）都会在创建时拷贝一份，大对象应改为 `const { RefCell::new(None) }` 配合 `Box<T>` 延迟到真正访问的线程堆上分配。

![LazyStorage<T, ()> 三态机：先置 Destroyed 再析构防自重入 UB](assets/16-thread-tls-localkey/fig-04.svg)

`native/lazy.rs` 与 `native/eager.rs` 的 `destroy<T>` 均先将状态改为 `Destroyed`，再调 `assume_init_drop()` / `drop_in_place()`：因为 `Drop::drop(&mut self)` 要求独占 `&mut T`，若不在析构前切断状态机，`Drop` 内部重入同一 `LocalKey::with()` 会产出 `&T` 撕裂独占不变量。

### 2.3 `os.rs` 回退路径、`LazyKey` 竞态建键与哨兵指针 `1`

在 `os.rs` 路径上，标准库用全局 `LazyKey`（原子 `usize` + 析构指针）替代编译期静态槽 [[11]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/os.rs)：

1. **无锁竞态建键（`key/racy.rs`）**：为避免与 `OnceLock` 循环依赖，`LazyKey::force()` 用 `Acquire` 读见哨兵 `KEY_SENTVAL = 0`（QNX 为 `PTHREAD_KEYS_MAX + 1`）时调 `pthread_key_create`（若恰返 `0` 则再建一个并销毁 `0`），再用 `compare_exchange(0, key, Release, Acquire)` 竞争写入，落败线程立即 `pthread_key_delete` 回收多建的键；创建失败则 `rtabort!("out of TLS keys")`。
2. **每线程堆盒与哨兵 `1` 拦重入**：首次访问分配 `Box::new(Value { value, key })` 写入 OS 槽，热路径判 `ptr.addr() > 1` 直返 `&(*ptr).value`。POSIX 进入析构前会把槽位清零，`destroy_value<T>` 接管 `Box::from_raw(ptr)` 后立刻写回 `ptr::without_provenance_mut(1)` 使重入读返空指针（化作 `AccessError`），`drop(ptr)` 结束后再置回 `NULL` 防 OS 无限轮次析构，最后调 `guard::enable()`。

OS 键槽上限（`calc/16.py`）：POSIX 最小仅保 128 个，Linux glibc 为 1,024 个，Windows `TlsAlloc` 上限 1,088 个（记录于 `key/windows.rs` 注释）。原生 TLS 平台不为每条 `thread_local!` 耗 OS 键，但一旦退回 `os.rs` 或在 `dlopen`/`dlclose` 里泄漏键槽，128 上限会迅速见底。

---

## 第 3 章 · 析构秩序、跨平台钩子与 `dylib`/`dlclose` 雷区

原生 TLS 解决了读速度，却把「线程退出时由谁调 Rust `Drop`」交给了各家 OS 链接器与运行时，形成全篇故障最密集的地带。

### 3.1 四大平台析构注册路径与统一硬约束

Rust 1.91.1 的 `destructors/` 与 `guard/` 按平台铺设四条路线：

- **Linux / Android / Fuchsia / NetBSD（`destructors/linux_like.rs`）**：glibc 2.18+ 提供 `__cxa_thread_atexit_impl(dtor, obj, &__dso_handle)`；为兼容 glibc 2.17，标准库用 `#[linkage = "extern_weak"]` 弱链接 [[12]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/destructors/linux_like.rs)。运行期存在该符号时逐个登记给 glibc 按 LIFO 逆序销毁；缺失（glibc 2.17 / musl）则回退 `destructors/list.rs`——压入每线程 `DTORS: RefCell<Vec<(*mut u8, fn)>>`，再经 `guard/key.rs` 仅注册 1 个 `LazyKey`（`pthread_key_create`）在退出时弹出执行。
- **macOS / Apple（`guard/apple.rs`）**：Darwin 提供 `_tlv_atexit`，但析构期内再调 `_tlv_atexit` 属 UB。Rust 用 `#[thread_local] static REGISTERED: Cell<bool>` 保证每线程仅调一次 `_tlv_atexit(run_dtors, null)`，真正析构列表仍由 `DTORS` 托管，从而安全支持析构期新初始化的 TLS 在循环中排空。
- **Windows（`guard/windows.rs` / `key/windows.rs`）**：通过 `#[unsafe(link_section = ".CRT$XLB")] pub static CALLBACK` 注册 PE TLS 回调 [[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/guard/windows.rs)，并在 `guard::enable()` 中对 `_tls_used` 与 `CALLBACK` 做 `read_volatile()` 防链接器 GC。线程退出（`DLL_THREAD_DETACH`）或进程退出（`DLL_PROCESS_DETACH`）时执行 `destructors::run()` 或键式 `run_dtors()`（最多 5 轮固定点循环）。
- **单线程 Wasm 等**：无线程退出概念，`enable()` 为空实现。

![五大平台 TLS 后端与析构钩子对照：越贴近 OS 坑越隐蔽](assets/16-thread-tls-localkey/fig-05.svg)

跨平台文档与源码划出四条不可违背的运行期边界 [[1]](https://doc.rust-lang.org/std/thread/struct.LocalKey.html)：

1. **析构 panic 直接中止进程**：所有析构入口包在 `abort_on_dtor_unwind` 中，一旦 `Drop` 展开越过 `extern "C"` 边界，立即 `rtabort!("thread local panicked on drop")`，`catch_unwind` 无法接住。
2. **全局分配器不可用带析构 TLS**：`DTORS.push()` 扩容会调全局分配器；若自定义 `#[global_allocator]` 首次触碰带 `Drop` 的 `thread_local!`，二次 `DTORS.try_borrow_mut()` 立即失败并 `rtabort!("the global allocator may not use TLS with destructors")`（见 [RS-17](./17-allocator-global-alloc.md)）。
3. **主线程与进程退出的尽力而为语义**：Unix `pthread` 键路径在主线程退出时不跑 TLS 析构；Windows 进程退出可能强杀其余线程、仅在发起退出的线程上跑析构。落盘与分布式解锁不可寄托在 TLS `Drop`。
4. **Windows Loader Lock 死锁禁忌**：`.CRT$XLB` 回调全程持有进程级 Loader Lock（同 `DllMain` 规范） [[16]](https://learn.microsoft.com/en-us/windows/win32/dlls/dynamic-link-library-best-practices)。析构内执行 `JoinHandle::join()`（`rust#74875`）、起新线程、加载 DLL 或调阻塞跨运行时锁（如 JVM GC Safepoint），均会锁死全进程 [[15]](https://github.com/rust-lang/rust/issues/74875)[[18]](https://questdb.com/blog/windows-dll-loader-lock-rust-jni-deadlock/)。

### 3.2 `dylib`/`cdylib` 与 `dlclose` 三重失效及 ELF 静态 TLS 池

将 Rust 编成 `cdylib` 供 Python、Node.js、Java 或 C++ 动态加载时，ELF TLS 访问模型与 `dlclose` 构成双重雷区：

| ELF TLS 模型 | 寻址方式 | 允许 `dlopen` | 消耗静态 TLS 池 | 典型场景 |
|---|---|---|---|---|
| `local-exec`（LE） | 编译期固定 `%fs:offset` | 否 | 是（主程序独占） | 静态主可执行文件 |
| `initial-exec`（IE） | 读 GOT 偏移再 `%fs:offset` | 仅预留池未满时 | 是（侵占 surplus） | 启动期加载 `.so` 或激进优化库 |
| `local-dynamic`（LD） | 调 `__tls_get_addr` 取 DSO 基址 | 是 | 否（按需 DTV） | 动态库内多条 TLS 复用查找 |
| `global-dynamic`（GD） | 每符号调 `__tls_get_addr` | 是 | 否（按需 DTV） | 通用共享库默认 |

glibc 在历史 `csu/libc-tls.c` 中仅预留 `size_t _dl_tls_static_size = 2048` B（现代 `glibc.rtld.optional_static_tls` 默认缩至 512 B）供 `dlopen` 动态库的 `initial-exec` 槽位使用 [[17]](https://fasterthanli.me/articles/a-dynamic-linker-murder-mystery)，超限即报 `cannot allocate memory in static TLS block`。

而对含 `std` 的 Rust `cdylib` 调用 `dlclose` 会命中三重死局：

1. **glibc 2.18+ 卸载锁死（`rust#59629`）**：`__cxa_thread_atexit_impl` 传入 `&__dso_handle` 后，glibc 给共享库挂上类 `DF_1_NODELETE` 锚定防悬垂回调，热重载插件反复 `dlclose` 仍常驻内存 [[22]](https://github.com/rust-lang/rust/issues/59629)。
2. **glibc 2.17 卸载后段错误（`rust#91979`）**：退回 `pthread_key_create` 且不调用 `pthread_key_delete`，宿主先 `dlclose` 撤走代码页，待触碰过该库的线程退出时，glibc 在 `__nptl_deallocate_tsd()` 跳进已 unmap 地址直接 `SIGSEGV` [[20]](https://github.com/rust-lang/rust/issues/91979)。
3. **Android Bionic 键槽耗尽（`rust#134820`）**：每次 `dlopen`（哪怕只调一句 `println!`）经 `emutls`/`pthread_key_create` 吃掉槽位不归还，循环加载约 127 轮打穿 `BIONIC_PTHREAD_KEY_COUNT` 崩溃 [[21]](https://github.com/rust-lang/rust/issues/134820)。

![动态库卸载与 Windows Loader Lock 的两类致命环路](assets/16-thread-tls-localkey/fig-06.svg)

Rust 标准库维护者在 `#134820` 明确表态：`std` 的 TLS 不支持 `dlclose`。常驻 FFI 模块应保持不卸载，确需插件热插拔应改用子进程 IPC 或 Wasm 沙箱。

---

## 第 4 章 · 生态替代与内核对照：`thread_local` crate、`tokio::task_local!` 与 Linux Per-CPU

`std::thread_local!` 只覆盖「编译期静态 × OS 线程 × 用户态」一隅。跨出任一维度，都需要对应专用原语。

### 4.1 按对象隔离的 `thread_local::ThreadLocal<T>` 与指数桶算术

ECS 引擎、并行查询算子或正则执行器常需在运行期动态构造多个独立实例，每个实例按线程隔离私有缓冲并在结束时把各线程结果归约汇总——只支持 `static` 且无法跨线程读取的 `std::thread_local!` 难以胜任。

`Amanieu/thread_local-rs` 的 `ThreadLocal<T: Send>` 用固定指数桶阵列解决此问题 [[23]](https://github.com/Amanieu/thread_local-rs)：

```rust
// Amanieu/thread_local-rs src/lib.rs (节选)
const BUCKETS: usize = (usize::BITS - 1) as usize; // 64 位下 = 63
pub struct ThreadLocal<T: Send> {
    buckets: [AtomicPtr<Entry<T>>; BUCKETS], // 第 b 桶容量 2^b，惰性分配、永不搬迁
    values: AtomicUsize,
}
struct Entry<T> { present: AtomicBool, value: UnsafeCell<MaybeUninit<T>> }
```

三处核心设计：其一，64 位下 `BUCKETS = 63`，单实例栈头占 `63 × 8 + 8 = 512 B`，桶一经分配永不搬迁，确保无锁读拿到的 `&T` 稳定不悬垂；其二，全局 `ThreadIdManager` 用最小堆 `BinaryHeap<Reverse<usize>>` 激进复用退出线程归还的最小 ID（借助内部 `std::thread_local!` 守卫 `ThreadGuard` 归还），按 $`b = \lfloor \log_2(\text{id} + 1) \rfloor`$、$`\text{index} = \text{id} - (2^b - 1)`$ 映射进低号桶；其三，槽内对象不随线程退出销毁，而在 `&mut self` 调用 `clear()` 或容器 `Drop` 时销毁，从而允许 `iter_mut()` / `into_iter()` 零锁跨线程归约。

![thread_local::ThreadLocal 指数桶剖面：按对象隔离与 ID 最小堆复用](assets/16-thread-tls-localkey/fig-07.svg)

按 `calc/16.py` 复算 64 位下不同活跃线程峰值 $`N`$ 的槽位开销与 `Entry<64B>`（72 B）堆占用：

| 活跃线程峰值 $`N`$ | 最高桶号 $`b_{\max}`$ | 最高桶容量 | 累计槽数 $`2^{b_{\max}+1}-1`$ | 槽位放大倍数 | `Entry<64B>` 堆占用 |
|---:|---:|---:|---:|---:|---:|
| 8 线程 | 3 | 8 槽 | 15 槽 | 1.88× | 1.05 KiB |
| 32 线程 | 5 | 32 槽 | 63 槽 | 1.97× | 4.43 KiB |
| 64 线程 | 6 | 64 槽 | 127 槽 | 1.98× | 8.93 KiB |
| 128 线程 | 7 | 128 槽 | 255 槽 | 1.99× | 17.93 KiB |
| 256 线程 | 8 | 256 槽 | 511 槽 | 2.00× | 35.93 KiB |

槽位严格收敛在 2.00× 内，但需留意 512 B 栈头不适合百万级微小对象，且退出线程的槽值会滞留至复用或容器析构，不宜存放重型文件句柄。

### 4.2 异步执行器里的 `tokio::task_local!`：借壳 OS TLS 的 poll 换槽

Tokio 工作窃取调度器会在 `.await` 恢复时把任务迁到另一条 OS Worker 线程（见 [RS-11](./11-executor-waker-reactor.md)），直接用 `std::thread_local!` 存请求上下文会引发跨任务串值。`tokio::task_local!` 的实现非常巧妙——底层仍声明一条 `std::thread_local! { static __KEY: RefCell<Option<T>> = const { RefCell::new(None) }; }`，将 OS TLS 当作当前 Worker 的活跃槽 [[25]](https://docs.rs/tokio/latest/tokio/macro.task_local.html)：每次 `TaskLocalFuture::poll()` 进入 `scope_inner` 时用 `mem::swap` 把 Future 自身携带的 `this.slot` 换进 `__KEY`，离开时（含 panic）借 RAII `Guard::drop` 再次 `mem::swap` 换回 Future，并在任务完成时即刻析构 `T`。代价是每次 `poll` 支付两次 `RefCell::borrow_mut()` 换槽，且不可在 `KEY.with(...)` 闭包内嵌套 `poll` 同一个键的 `TaskLocalFuture`。

### 4.3 Rust for Linux Per-CPU 变量：从 OS 线程下潜到物理核

Linux 内核态既无用户态动态链接器，硬/软中断上下文也不存在专属线程 TLS；高核数服务器上若用全局原子计数，缓存行乒乓会打崩扩展性（见 [SRE-System · 01 CPU 缓存硬件](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/)）。内核改以物理 CPU 核为局部性边界：静态模板汇入 `.data..percpu` 段，启动时按核复制并将各核基址装入专用寄存器（x86_64 `%gs`、arm64 `TPIDR_EL1`），借 `this_cpu_ops` 把偏移编进单条无锁指令（如 `add qword ptr gs:[offset], 1`） [[26]](https://docs.kernel.org/core-api/this_cpu_ops.html)。

Mitchell Levy 与 Boqun Feng 自 2024 年 12 月起在内核邮件列表推进的 `rust: Add Per-CPU Variable API`（并在 SCALE 22x 2025 阐述设计）将此模型安全引入 Rust for Linux [[27]](https://www.socallinuxexpo.org/scale/22x/presentations/bringing-cpu-variables-rust-linux)：`define_per_cpu!` 构造 `StaticPerCpu<T>`，`DynamicPerCpu<T>` 封装 C 的 `alloc_percpu`/`free_percpu` 并带引用计数 `Drop`；访问前先构造 RAII 禁抢占守卫 `CpuGuard` 绑定引用生命周期，在编译期确保「持引用期间绝不跨核迁移」，同时为数值类型开放单指令快速路径。

![五种 Rust 局部存储方案横向对照：作用域与开销决定归宿](assets/16-thread-tls-localkey/fig-08.svg)

简短对照 Go：Go 刻意不暴露 goroutine 局部存储，仅在运行时 `m`/`p` 内部缓存状态（见《Go 源码长卷》[GS-11 GMP 调度器](https://zyaochen.github.io/go-source-scroll/11-gmp-scheduler/)），业务统一显式传 `context.Context`；Rust 保留零成本 OS 线程直觉，但需要开发者严守线程、异步任务与内核三层边界。

---

## 第 5 章 · 典型故障与公开事故：从静态 TLS 溢出到 Windows Loader Lock 死锁

`LocalKey` 挡住了安全 Rust 里的悬垂引用，却挡不住链接器配额击穿、OS 析构锁反转与底层内存序缺陷。

### 5.1 【公开事故】Linux Electron/Node 原生模块 `cannot allocate memory in static TLS block`（Amos Wenger，2020-07）

- **时间与症状**：2020 年 7 月 8 日，Amos Wenger（fasterthanli.me）复盘在 Linux Electron 宿主经 `dlopen` 加载 Rust N-API 原生 `.node` 模块（附带静态链接 Go 库）时瞬间失败，报 `cannot allocate memory in static TLS block` [[17]](https://fasterthanli.me/articles/a-dynamic-linker-murder-mystery)。
- **根因**：glibc `csu/libc-tls.c` 仅为运行期 `dlopen` 动态库预留 `size_t _dl_tls_static_size = 2048` B 静态 TLS 盈余（现代 `glibc.rtld.optional_static_tls` 默认缩至 512 B）。排查 `.node` 符号表定位到单个超大 TLS 符号 `rand::rngs::thread::THREAD_RNG_KEY` 占 `0x1098` = 4,248 B——超出 2,048 B 上限 2,200 B（2.07×），相对 512 B 默认更达 8.30×（见 `calc/16.py`）。溯源发现业务依赖的 `backoff` 拉入了 `rand 0.6.5`，无条件引入占用大块静态 TLS 的 `rand_hc`，且单靠 `-Z tls-model=global-dynamic` 未能消除该需求。
- **处置**：升级至默认切用 `rand_chacha` 的 `rand 0.7+` 后，`dlopen` 立即恢复。
- **遗留与教训**：面向 Node.js/Python/Ruby 宿主的 Rust `cdylib` 需在 CI 用 `readelf -lW` 严盯 `PT_TLS` 的 `MemSiz`，拦截传递依赖塞入的 KiB 级静态 TLS。

### 5.2 【公开事故】QuestDB Windows CI 静默挂死与 `jni-rs#701` Loader Lock 死锁（2025-12～2026-02）

- **时间与症状**：2025 年 12 月至 2026 年 2 月，QuestDB 在 Azure Pipelines Windows CI 反复遭遇无日志、无 `jstack` 输出的静默冻死。2026 年 2 月 26 日，核心工程师 Raphaël Dalmon 公开 WinDbg 转储复盘 [[18]](https://questdb.com/blog/windows-dll-loader-lock-rust-jni-deadlock/)，上游追踪于 `jni-rs/jni-rs#701`（2025-12-05）与 `apache/opendal#6869` [[19]](https://github.com/jni-rs/jni-rs/issues/701)。
- **根因**：三方跨语言锁反转死锁——OpenDAL 内部 Tokio blocking 线程空闲 10 s 退出，Windows 持进程级 Loader Lock 运行 `.CRT$XLB` TLS 析构 [[13]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/guard/windows.rs)；`jni-rs` 的 `InternalAttachGuard` 在析构内调 `DetachCurrentThread` 从 `Native` 切回 `VM` 状态，撞上正在进行的 JVM GC Safepoint 而带锁阻塞；与此同时，一条在 JVM 眼里已呈 `RUNNABLE` 的新 Java 线程正卡在 Windows 线程初始化阶段苦等 Loader Lock，三方首尾锁死（与 `rust#74875` 在 TLS `Drop` 调 `JoinHandle::join()` 卡死同源） [[15]](https://github.com/rust-lang/rust/issues/74875)。
- **处置**：QuestDB 在 Tokio `on_thread_stop` 钩子内（进入 Windows 退出态前）显式清理 TLS 并提前 detach；上游 `jni-rs 0.22.0` 改用 Windows Fiber Local Storage（`FlsAlloc`）并在进程关闭阶段跳过 `DetachCurrentThread`，彻底绕开 Loader Lock [[19]](https://github.com/jni-rs/jni-rs/issues/701)。
- **遗留与教训**：在 Linux 上绿灯的 TLS 同步析构在 Windows 上即为隐形死锁炸弹，涉及跨运行时或同步阻塞的清理动作应在线程主循环退出前显式完成。

### 5.3 【公开事故】Rust `cdylib` 经 `dlclose` 卸载触发段错误、键耗尽与热重载失效（`rust#59629` / `#91979` / `#134820`，2019–2025）

- **时间与症状**：三起官方议题横跨 2019–2025 年：`rust#59629`（2019-04，Ubuntu 18.04 `cr-sys` 热重载插件）调用 `dlclose` 无法卸出内存 [[22]](https://github.com/rust-lang/rust/issues/59629)；`rust#91979`（2021-12，CentOS 7 / glibc 2.17 宿主与 Node Worker）`dlclose` 后线程退出在 `__nptl_deallocate_tsd()` 触发 `SIGSEGV` [[20]](https://github.com/rust-lang/rust/issues/91979)；`rust#134820`（2024-12，Android `aarch64-linux-android` Bionic）循环 `dlopen`/`dlclose` 至第 127 轮直接段错误崩溃 [[21]](https://github.com/rust-lang/rust/issues/134820)。
- **根因**：`std` 假设代码页永不卸载——glibc 2.18+ 经 `__cxa_thread_atexit_impl` 锚定 DSO 阻断卸载；glibc 2.17 回退 `pthread_key_create` 且不删键，留出指向已卸载代码页的析构指针；Android Bionic 反复泄漏 `pthread_key_t` 耗尽 `BIONIC_PTHREAD_KEY_COUNT`。
- **处置**：宿主加载 Rust `.so` 时附带 `RTLD_NODELETE` 或永不 `dlclose`；需可卸载插件改用子进程 IPC 或 Wasm 沙箱。
- **遗留与教训**：即便用户未手写 `thread_local!`，`std` 的 `println!` 与线程元信息亦会隐式初始化 TLS，链接 `std` 即意味着不可依赖 `dlclose`。

### 5.4 【公开事故】`thread_local` crate 迭代器弱内存序数据竞争（`RUSTSEC-2022-0006`，2022-01）

- **时间与症状**：2022 年 1 月 23 日上报、1 月 24 日发布 `RUSTSEC-2022-0006`（`GHSA-9hpw-r23r-xgm5`，上游 `Amanieu/thread_local-rs#33`）：`thread_local < 1.1.4` 在并发 `get_or_default()` 后经 `Iter::next` / `IterMut::next` 遍历时，被 Miri 检出数据竞争 [[24]](https://rustsec.org/advisories/RUSTSEC-2022-0006.html)。
- **根因**：`RawIter::next` 读取 `Entry<T>` 的 `present: AtomicBool` 使用了过弱内存序，在弱序架构（如 ARM64）上未与写入侧 `Release` 建立 happens-before，可能观测到未完整可见的 `MaybeUninit<T>`（内存序详析见 [RS-14](./14-atomics-memory-ordering.md)）。
- **处置**：`1.1.4` 将读取改为 `Ordering::Acquire` 并固化在 `Entry::get_value_cell()` 中 [[23]](https://github.com/Amanieu/thread_local-rs)[[24]](https://rustsec.org/advisories/RUSTSEC-2022-0006.html)。
- **遗留与教训**：`cargo audit` 拦截 `< 1.1.4` 是底线（同时排查受 `RUSTSEC-2026-0097` 影响的 `rand` 版本，详见 [RS-01](./01-ownership-borrow-nll.md)） [[28]](https://rustsec.org/advisories/RUSTSEC-2026-0097.html)。

### 5.5 【示意】高并发线程池 `thread_local!` 大缓冲按线程放大推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/16.py` 复算得出）。

某网关服务的同步线程池为省堆分配，在 `thread_local!` 里为每线程缓存 128 KiB 序列化缓冲 + 64 KiB 压缩缓冲（每线程 192 KiB）。上线后因下游阻塞引发动态线程池扩容，按峰值线程数 $`N`$ 对比 32 槽有界对象池（6.0 MiB）：

| 线程池规模 $`N`$ | 单线程 TLS 常驻 | 进程 TLS 总滞留 | 32 槽有界对象池 | 放大倍数 |
|---:|---:|---:|---:|---:|
| 16 线程 | 192 KiB | 3.0 MiB | 6.0 MiB | 0.5× |
| 64 线程 | 192 KiB | 12.0 MiB | 6.0 MiB | 2.0× |
| 256 线程 | 192 KiB | 48.0 MiB | 6.0 MiB | 8.0× |
| 1,024 线程 | 192 KiB | 192.0 MiB | 6.0 MiB | 32.0× |
| 2,048 线程 | 192 KiB | 384.0 MiB | 6.0 MiB | 64.0× |

长驻池低谷期仅有 10 个并发请求时，384.0 MiB 仍锁死在各线程槽位中无法释放；若个别大报文撑大 `Vec` 容量且未在归还前 `shrink_to`，极易触发容器 OOM（见 [SRE-Runtime · 05 线程池与舱壁隔离](https://zyaochen.github.io/sre-runtime/05-thread-pools-bulkheads/)）。超过 64 KiB 的复用缓冲或线程数超过 128 的阻塞池，换用有界对象池可将内存从 $`O(\text{线程数})`$ 压回 $`O(\text{并发度})`$。

![Rust 局部存储选型四问：先定异步与动态边界，再配 const](assets/16-thread-tls-localkey/fig-09.svg)

---

## 第 6 章 · Runbook：TLS 性能调优、跨平台析构与动态库排障清单

- [ ] **给常量可构造的 `thread_local!` 补齐 `const { ... }`**：热路径存在未写 `const {}` 的字面量 / `Cell::new` / `RefCell::new(Vec::new())`（阈值 = 0），改写为 `const {}` 命中 Rust 1.59+ 零懒检路径并消去 `!Drop` 的 8 B 状态开销。命令：`rg -n -U "thread_local!\s*\{[^}]*=\s*(?!const\s*\{)" src/`。机制：第 1.3 / 2.2 节 [[4]](https://blog.rust-lang.org/2023/07/13/Rust-1.71.0/)[[8]](https://matklad.github.io/2020/10/03/fast-thread-locals-in-rust.html)。
- [ ] **用 Rust 1.73 便捷方法替代冗余 `.with()` 并跳过无效默认构造**：覆写 `LocalKey<Cell/RefCell>` 首值时改用 `.set()`；同段热代码连续读写多次时合并进单次 `.with()` 避免重复寻址。命令：`rg -n "\.with\(\|\w+\|\s*\w+\.(get|set|borrow|borrow_mut)\(" src/`。机制：第 1.2 节 RFC 3184 [[5]](https://blog.rust-lang.org/2023/10/05/Rust-1.73.0/)[[6]](https://rust-lang.github.io/rfcs/3184-thread-local-cell-methods.html)。
- [ ] **核查 Linux `cdylib` 的 `PT_TLS` 静态尺寸防击穿预留池**：发版前检查 `.so` 的 `PT_TLS` `MemSiz`；超 512 B 预警、超 1,024 B 阻断发布（对比 glibc 512 B / 2,048 B 上限）并追查大符号。命令：`readelf -lW target/release/libfoo.so | grep -A1 TLS && readelf -sW target/release/libfoo.so | awk '$4=="TLS" {print $3, $8}' | sort -rn | head -n 20`。事故：fasterthanli [[17]](https://fasterthanli.me/articles/a-dynamic-linker-murder-mystery)。
- [ ] **杜绝对链接 `std` 的 Rust `cdylib` 执行 `dlclose` 卸载**：审计宿主侧卸载调用，常驻模块加 `RTLD_NODELETE` 或永不卸载（运行期 `dlclose` 阈值 = 0）；热插拔插件改子进程或 Wasm 沙箱。命令：`rg -n "dlclose|Library::close|FreeLibrary" src/ host/`。事故：`rust#59629` [[22]](https://github.com/rust-lang/rust/issues/59629)、`rust#91979` [[20]](https://github.com/rust-lang/rust/issues/91979)、`rust#134820` [[21]](https://github.com/rust-lang/rust/issues/134820)。
- [ ] **审计带 `Drop` 的 `thread_local!` 防 Windows Loader Lock 死锁**：析构体内调 `JoinHandle::join()`、起线程、加载 DLL、拿跨线程锁或调 JNI `DetachCurrentThread` 的数量阈值 = 0；改在 Tokio `on_thread_stop` 显式清理并升 `jni >= 0.22.0`。命令：`rg -n "thread_local!" src/ && rg -n "impl.*Drop for" src/`。事故：QuestDB [[18]](https://questdb.com/blog/windows-dll-loader-lock-rust-jni-deadlock/)、`jni-rs#701` [[19]](https://github.com/jni-rs/jni-rs/issues/701)、`rust#74875` [[15]](https://github.com/rust-lang/rust/issues/74875)。
- [ ] **防析构与 `#[global_allocator]` 触发 `rtabort`**：在 `Drop` 内读其他 `LocalKey` 一律用 `.try_with()`；自定义全局分配器内禁用带 `Drop` 的 `thread_local!`（仅限 `const` + `!Drop`）。命令：`rg -n "global_allocator" -A 30 src/ && rg -n "\.with\(" src/`。机制：第 3.1 节 [[1]](https://doc.rust-lang.org/std/thread/struct.LocalKey.html)。
- [ ] **拦截 `thread_local` 与 `rand` 的 TLS 已知漏洞版本**：CI 执行依赖扫描，存在 `thread_local < 1.1.4` 或受 `RUSTSEC-2026-0097` 影响的 `rand`（阈值 = 0）即阻断合入。命令：`cargo audit --deny warnings && cargo tree -p thread_local -p rand`。事故：`RUSTSEC-2022-0006` [[24]](https://rustsec.org/advisories/RUSTSEC-2022-0006.html)、`RUSTSEC-2026-0097` [[28]](https://rustsec.org/advisories/RUSTSEC-2026-0097.html)。
- [ ] **排查 `async fn` 内误用 OS `thread_local!` 跨 `.await` 传值**：请求级上下文统一迁至 `tokio::task_local!` 或显式 `Context`，且不在 `.with()` 闭包内嵌套 `poll`。命令：`rg -n "thread_local!|task_local!" src/`。机制：第 4.2 节 [[25]](https://docs.rs/tokio/latest/tokio/macro.task_local.html)。
- [ ] **限制单线程 TLS 缓冲上限遏制按线程内存放大**：单个缓冲建议 <= 64 KiB，归还前检测 `buf.capacity() > 65536` 则 `shrink_to(65536)`；线程峰值 > 128 或总缓冲 > 32 MiB 时改有界对象池，本地复算跑 `python3 calc/16.py`。事故：第 5.5 节推演。
- [ ] **禁止将超过 1 KiB 的大数组按值放进 `const {}` 静态 TLS**：静态段会对进程内每条 OS 线程无条件拷贝，超 1 KiB 结构改存 `const { RefCell::new(None) }` + `Box<T>` 延迟堆分配。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release | grep -E "LocalKey|EagerStorage|LazyStorage"`。机制：第 2.2 节 [[10]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/native/mod.rs)。
- [ ] **采集 Windows 静默死锁转储定位 Loader Lock 持有链**：进程 CPU 归零、日志停写 > 60 s 且 `jstack` 挂起时，抓全量转储并在 WinDbg 查 `ntdll!LdrpLoaderLock` 持有者是否停在 `tls_callback`。命令：`procdump -ma <PID> dump.dmp` 后执行 `!locks` 与 `~* k`。事故：QuestDB [[18]](https://questdb.com/blog/windows-dll-loader-lock-rust-jni-deadlock/)。
- [ ] **夜间 CI 跑 Miri 验自定义无锁局部存储内存序与重入安全**：涉及 `#[thread_local]`、`UnsafeCell` 或分桶容器桥接代码时，检出任意数据竞争或别名 UB（阈值 = 0）即阻断。命令：`cargo +nightly miri test`。事故：`RUSTSEC-2022-0006` [[24]](https://rustsec.org/advisories/RUSTSEC-2022-0006.html)、`RUSTSEC-2026-0097` [[28]](https://rustsec.org/advisories/RUSTSEC-2026-0097.html)。

---

## 延伸阅读

本书相邻篇目：

- [RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md)：第 5.3 节剖析 `rand::ThreadRng` 在 TLS 内部重入构造双重 `&mut` 的 `RUSTSEC-2026-0097` 事故。
- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：panic 展开与析构顺序，对照 TLS 析构 panic 触发 `rtabort`。
- [RS-11｜语言机制｜executor、Waker 与 reactor 的内部](./11-executor-waker-reactor.md)：Tokio 多线程工作窃取与跨线程迁移。
- [RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md) 与 [RS-15｜并发与同步｜Cell、RefCell、UnsafeCell 与内部可变性](./15-cell-unsafe-cell-interior-mut.md)：`LocalKey` 配合 `Cell`/`RefCell` 实现单线程内部可变性。
- [RS-14｜并发与同步｜atomic、内存序与 happens-before](./14-atomics-memory-ordering.md) 与 [RS-17｜内存与不安全｜GlobalAlloc、Box 与 jemalloc/mimalloc 替换](./17-allocator-global-alloc.md)：`Acquire`/`Release` 同步边与全局分配器禁含析构 TLS 约束。

兄弟书相关篇目：

- [Go 源码长卷 · GS-11 GMP 调度器](https://zyaochen.github.io/go-source-scroll/11-gmp-scheduler/)：对照 Go 不暴露 GLS、改由 `m`/`p` 内部缓存与显式 `context.Context` 传参的取舍。
- [SRE-Runtime · 05 线程池与舱壁隔离](https://zyaochen.github.io/sre-runtime/05-thread-pools-bulkheads/)、[06 事件循环与异步调度](https://zyaochen.github.io/sre-runtime/06-event-loop-async-gil/)、[07 锁争用与伪共享](https://zyaochen.github.io/sre-runtime/07-lock-contention-false-sharing/) 与 [19 线上泄漏与死锁 Profiling](https://zyaochen.github.io/sre-runtime/19-online-leak-deadlock-profiling/)。
- [SRE-System · 01 CPU 缓存硬件](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/) 与 [05 系统调用、锁与 eBPF](https://zyaochen.github.io/sre-system/05-syscall-lock-ebpf/)。

---

## 参考文献

[1] The Rust Project Developers. Rust Standard Library Documentation: std::thread::LocalKey (2025) [https://doc.rust-lang.org/std/thread/struct.LocalKey.html](https://doc.rust-lang.org/std/thread/struct.LocalKey.html)

[2] sunface. 《Rust 语言圣经》（rust-course）多线程与线程局部变量 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[3] The Rust Project Developers. Rust 1.26.0 Detailed Release Notes: LocalKey::try_with (2018) [https://releases.rs/docs/1.26.0/](https://releases.rs/docs/1.26.0/)

[4] The Rust Release Team. Announcing Rust 1.71.0: Const-initialized thread locals (2023) [https://blog.rust-lang.org/2023/07/13/Rust-1.71.0/](https://blog.rust-lang.org/2023/07/13/Rust-1.71.0/)

[5] The Rust Release Team. Announcing Rust 1.73.0: Thread local initialization (2023) [https://blog.rust-lang.org/2023/10/05/Rust-1.73.0/](https://blog.rust-lang.org/2023/10/05/Rust-1.73.0/)

[6] Mara Bos. Rust RFC 3184: thread_local_cell_methods (2021) [https://rust-lang.github.io/rfcs/3184-thread-local-cell-methods.html](https://rust-lang.github.io/rfcs/3184-thread-local-cell-methods.html)

[7] rust-lang/rust. Issue #29594: Tracking issue for thread_local stabilization (2015) [https://github.com/rust-lang/rust/issues/29594](https://github.com/rust-lang/rust/issues/29594)

[8] Aleksey Kladov (matklad). Fast Thread Locals In Rust (2020) [https://matklad.github.io/2020/10/03/fast-thread-locals-in-rust.html](https://matklad.github.io/2020/10/03/fast-thread-locals-in-rust.html)

[9] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/thread/local.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/thread/local.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/thread/local.rs)

[10] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/sys/thread_local/native/mod.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/native/mod.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/native/mod.rs)

[11] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/sys/thread_local/os.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/os.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/os.rs)

[12] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/sys/thread_local/destructors/linux_like.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/destructors/linux_like.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/destructors/linux_like.rs)

[13] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/sys/thread_local/guard/windows.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/guard/windows.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/thread_local/guard/windows.rs)

[14] rust-lang/rust. PR #126523: std: refactor the TLS implementation (2024) [https://github.com/rust-lang/rust/pull/126523](https://github.com/rust-lang/rust/pull/126523)

[15] rust-lang/rust. Issue #74875: Joining thread in thread local storage destructor never returns on Windows (2020) [https://github.com/rust-lang/rust/issues/74875](https://github.com/rust-lang/rust/issues/74875)

[16] Microsoft Learn. Dynamic-Link Library Best Practices (Loader Lock) (2024) [https://learn.microsoft.com/en-us/windows/win32/dlls/dynamic-link-library-best-practices](https://learn.microsoft.com/en-us/windows/win32/dlls/dynamic-link-library-best-practices)

[17] Amos Wenger (fasterthanli.me). A dynamic linker murder mystery (2020) [https://fasterthanli.me/articles/a-dynamic-linker-murder-mystery](https://fasterthanli.me/articles/a-dynamic-linker-murder-mystery)

[18] Raphaël Dalmon (QuestDB). The Windows DLL loader lock: how a Rust thread can hang your JVM (2026) [https://questdb.com/blog/windows-dll-loader-lock-rust-jni-deadlock/](https://questdb.com/blog/windows-dll-loader-lock-rust-jni-deadlock/)

[19] jni-rs/jni-rs. Issue #701: Deadlock due to DetachCurrentThread @ Windows (2025) [https://github.com/jni-rs/jni-rs/issues/701](https://github.com/jni-rs/jni-rs/issues/701)

[20] rust-lang/rust. Issue #91979: Segmentation fault when thread using dynamically loaded Rust library exits (2021) [https://github.com/rust-lang/rust/issues/91979](https://github.com/rust-lang/rust/issues/91979)

[21] rust-lang/rust. Issue #134820: Repeated dlclose/dlopen of Rust-compiled .so causes crash on Android Bionic (2024) [https://github.com/rust-lang/rust/issues/134820](https://github.com/rust-lang/rust/issues/134820)

[22] rust-lang/rust. Issue #59629: Thread locals keep Rust shared library from unloading dlclose (2019) [https://github.com/rust-lang/rust/issues/59629](https://github.com/rust-lang/rust/issues/59629)

[23] Amanieu d'Antras. thread_local-rs: Per-object thread-local storage for Rust (2026) [https://github.com/Amanieu/thread_local-rs](https://github.com/Amanieu/thread_local-rs)

[24] RustSec Advisory Database. RUSTSEC-2022-0006: thread_local Data race in Iter and IterMut (2022) [https://rustsec.org/advisories/RUSTSEC-2022-0006.html](https://rustsec.org/advisories/RUSTSEC-2022-0006.html)

[25] Tokio Project. tokio::task_local! and tokio::task::LocalKey Documentation (2025) [https://docs.rs/tokio/latest/tokio/macro.task_local.html](https://docs.rs/tokio/latest/tokio/macro.task_local.html)

[26] The Linux Kernel Documentation. this_cpu operations (Per-CPU Variables) (2025) [https://docs.kernel.org/core-api/this_cpu_ops.html](https://docs.kernel.org/core-api/this_cpu_ops.html)

[27] Mitchell Levy (SCALE 22x). Bringing Per-CPU Variables to Rust-for-Linux (2025) [https://www.socallinuxexpo.org/scale/22x/presentations/bringing-cpu-variables-rust-linux](https://www.socallinuxexpo.org/scale/22x/presentations/bringing-cpu-variables-rust-linux)

[28] RustSec Advisory Database. RUSTSEC-2026-0097: rand Unsoundness with a custom logger using rand::rng() (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0097.html](https://rustsec.org/advisories/RUSTSEC-2026-0097.html)

---

上一篇：[RS-15｜并发与同步｜Cell、RefCell、UnsafeCell 与内部可变性](./15-cell-unsafe-cell-interior-mut.md) · [目录](./README.md) · 下一篇：[RS-17｜内存与不安全｜GlobalAlloc、Box 与 jemalloc/mimalloc 替换](./17-allocator-global-alloc.md)
