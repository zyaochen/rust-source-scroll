# RS-06｜类型与容器｜HashMap：SipHash、hashbrown 与 RawTable

> **一句话**：Rust 将标准库哈希表拆成随机哈希与 SIMD 开放寻址两层——默认以每表递增的 128 位系统随机种子驱动 SipHash-1-3 阻断 HashDoS，底层自 Rust 1.36 起交由源自 Google SwissTable 的 `hashbrown`（Rust 1.91.1 锁定 `0.15.5`）承载，以单指针双向布局、1 B 控制字节、87.5% 负载上限与 50% 墓碑原地重整兼顾缓存局部性与零分配空表。
>
> 🎯 **这篇文档解决什么问题**：
> - 将 `HashMap` 默认哈希器换成 `FxHashMap` 后，1,000 万条 `u64` 的 `bincode` 反序列化反从 1.11 s 拖慢到 5.21 s（慢 4.7×），规模扩至 8,000 万条时耗达 219 s；
> - 直接对 `HashMap` 迭代序做序列化落盘或状态摘要，单测全绿，多节点灰度却因遍历顺序不一致引发非规范编码乃至共识分叉；
> - `HashMap::with_capacity(10_000)` 实际分配 16,384 桶（272.0 KiB），高频增删稳态仅 20,000 条记录的缓存却每 3.73 s 周期性触发原地重哈希毛刺；
> - 公网解析接口换用非随机哈希器，单次请求提交 10,000 个碰撞键即可触发约 5,000 万次键比对，将亚毫秒查询放大近 5,000 倍。
>
> 使用方式：第 1 章剖析 `Hash`/`Hasher` 契约、SipHash-1-3 与 `RandomState` 播种链；第 2 章解剖 `hashbrown 0.15.5` `RawTable` 内存布局、`Tag` 位码与跨架构 SIMD；第 3 章拆解三角数探测、墓碑判定与 50% 原地重整；第 4 章对比四大哈希器并给出选型决策；第 5 章复盘 28C3 HashDoS、`rust#36481` / `FxHashSet` 退化、`RUSTSEC-2024-0402` 与 `RUSTSEC-2026-0234`。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **默认防御以 `RandomState` 递进播种加 SipHash-1-3 守住公网边界**：Rust 1.91.1 的 `library/core/src/hash/sip.rs` 与 `library/std/src/hash/random.rs` 默认使用 SipHash-1-3（Rust 1.13 经 PR `#33940` 自 SipHash-2-4 切入，8 B 键压缩轮从 8 轮降至 5 轮、ARX 操作从 112 次降至 70 次，省 37.5%） [[3]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/sip.rs)[[4]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/hash/random.rs)[[12]](https://github.com/rust-lang/rust/pull/33940)。每线程首次建表经 Linux 三级非阻塞降级（`GRND_INSECURE` → `GRND_NONBLOCK` → `/dev/urandom`）取 16 B 熵缓存至 TLS，后续建表仅做 `k0.wrapping_add(1)` 消除跨表同序 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/random/linux.rs)[[21]](https://github.com/rust-lang/rust/issues/36481)。
- **`hashbrown` 自 Rust 1.36 接管标准库底层，Rust 1.91.1 锁定 `0.15.5`**：PR `#58623` 于 Rust 1.36 用 SwissTable 端口 `hashbrown` 替换旧 Robin Hood 表 [[13]](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)[[17]](https://abseil.io/blog/20180927-swisstables)（Rust 1.76 仅将 `DefaultHasher` 与 `RandomState` 导出到 `std::hash` 顶层，并非替换表实现 [[14]](https://blog.rust-lang.org/2024/02/08/Rust-1.76.0/)）。`RawTableInner` 占 32 B，叠 16 B `RandomState` 使空表栈占 48 B、堆占 0 B；16,384 桶 `(u64, u64)` 占 278,544 B（272.0 KiB），较每槽 8 B 哈希旧表省 29.2% [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)。
- **1 B `Tag` 与跨架构 SIMD 挡住 99.2% 无关键比对**：`Tag(u8)` 最高位区分满槽（`0`）与特殊槽（`EMPTY = 0xFF`、`DELETED = 0x80`），低 7 位存哈希高 7 位 `h2` 过滤 127/128 = 99.2% 无关键 [[8]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/tag.rs)。x86_64 SSE2 并行扫 16 B，AArch64 NEON 选 8 B（`uint8x8_t`）避开高延时掩码提取 [[9]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/group/sse2.rs)[[10]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/group/neon.rs)。`calc/06.py` 对 65,536 桶模拟显示，87.5% 满载时命中均值仅 1.081 组、`h2` 假阳性仅 0.0214 次/查。
- **三角数探测、窗口墓碑判定与 50% 原地重整构成开放寻址闭环**：`ProbeSeq` 按 $`k(k+1)/2 \cdot W \bmod 2^m`$ 不重不漏访问全表分组 [[18]](https://fgiesen.wordpress.com/2015/02/22/triangular-numbers-mod-2n/)；`erase` 仅在连续满/删跨满 `Group::WIDTH` 时留墓碑；`growth_left` 归零且存活项不超有效容量 50% 时执行零分配 `rehash_in_place` 并挂 Drop guard 防 panic 泄漏 [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)。Rust 1.86 同步稳定了 `HashMap::get_disjoint_mut` [[15]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。
- **非随机哈希与迭代序依赖是线上两类高发事故**：独立 `hashbrown 0.15` 私有化 `RawTable` 改推 `HashTable` 并换默认 `foldhash`，而 `0.15.0` 的 `borsh` 特性因按迭代序编码触发 `RUSTSEC-2024-0402` 并被撤回 [[11]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/CHANGELOG.md)[[23]](https://rustsec.org/advisories/RUSTSEC-2024-0402.html)[[26]](https://github.com/orlp/foldhash)；无随机 `FxHashSet` 同序反序列化会在目标表扩容阶段制造前缀饱和，10M–80M 耗时自 5 s 增至 219 s [[22]](https://morestina.net/1843/the-stable-hashmap-trap)。

沿「结构、时序、成本、演进」四维，本篇落在容器映射层：剖析 `SipHasher13`、`RandomState` 与 `hashbrown 0.15.5` `RawTable` 布局与状态时序，以 `calc/06.py` 复算 ARX 轮数、堆分配字节、探测分布与同序放大倍数，串联 Rust 1.0 至 1.91.1 演进（阅读地图对照《Rust 语言圣经》[[1]](https://github.com/sunface/rust-course) 与标准库文档 [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/collections/hash/map.rs)，实现全部回源源码核实）。边界：`Vec`/`String` 归 [RS-05](./05-vec-string-slice-memory.md)，`Drop` 守卫归 [RS-03](./03-drop-raii-destructors.md)，`Mutex<HashMap>` 并发争用归 [RS-13](./13-send-sync-mutex-channel.md)，`thread_local!` 归 [RS-16](./16-thread-tls-localkey.md)，Go SwissTable 对照见 [GS-06](https://zyaochen.github.io/go-source-scroll/06-map-swisstable/)。

![Rust HashMap 四代演进：从 SipHash-2-4 到 hashbrown](assets/06-hash-sip-hashbrown/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何每次遍历顺序不同，SipHash 对 `u64` 键慢在哪 | `Hash`/`Hasher`/`BuildHasher`、SipHash-1-3 ARX、`RandomState` TLS 递进与 Linux 取熵 | `rustc`、`cargo bench` |
| 第 2 章 | `with_capacity(n)` 为何多开桶，空表占多少，ARM SIMD 宽多少 | `RawTableInner` 32 B、单指针双向布局、`Tag` 高 7 位 `h2`、SSE2 16 B vs NEON 8 B | `-Zprint-type-sizes` |
| 第 3 章 | 删除为何不立刻还容量，高频增删表为何周期性写毛刺 | 三角数探测 `ProbeSeq`、窗口墓碑判定、50% 阈值 `rehash_in_place` | `perf`、`cargo flamegraph` |
| 第 4 章 | 四大主流哈希器怎么选，何时改用 `BTreeMap` / `IndexMap` | 算法成本、`BuildHasher` 体积、`+aes` 门槛与三问选型决策树 | `cargo tree`、`cargo audit` |
| 第 5 章 | 真实 Rust 生态踩过哪些碰撞、迭代序与哈希表校验事故 | 28C3/oCERT-2011-003、`rust#36481` & More Stina、`RUSTSEC-2024-0402`、`RUSTSEC-2026-0234` | `cargo audit`、`clippy` |
| 第 6 章 | 值班与 CI 如何设门禁拦截非随机哈希外泄与墓碑震荡 | 12 项依赖审计、静态规则、容量复算与火焰图核查 | `rg`、`clippy`、`perf` |

---

## 第 1 章 · `Hash`、`Hasher` 与 `BuildHasher`：契约、前缀自由与 `RandomState` 播种链

Rust 将「键如何喂出字节」与「字节如何压缩成 64 位整数」解耦成三个正交 trait：`Hash` 归键类型，`Hasher` 归算法状态，`BuildHasher` 归随表持有的状态工厂。任意键类型无须改代码即可切换底层哈希算法。

### 1.1 三层 trait 抽象、`Borrow<Q>` 零分配查询与前缀自由契约

`library/core/src/hash/mod.rs`（Rust 1.91.1）界定了三层接口与两条易破契约 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/mod.rs)：

- **`Hash` / `Hasher` / `BuildHasher` 分工**：`Hash::hash(&self, state: &mut H)` 按字段顺序喂入状态；`Hasher` 只需实现 `write(&mut self, &[u8])` 与不重置状态的 `finish(&self) -> u64`，其余 `write_u8`..`write_u128` 默认转成 `to_ne_bytes()` 送入 `write`；`HashMap<K, V, S>` 持有 `S: BuildHasher`（默认 `RandomState`），每次查插都由 `build_hasher()` 生成带表种子的临时 `Hasher`。
- **`Eq` 一致性与 `Borrow<Q>` 约束**：核心逻辑不变量为 `k1 == k2 -> hash(k1) == hash(k2)` [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/collections/hash/map.rs)。`get<Q: ?Sized>(&self, k: &Q)` 借 `K: Borrow<Q>` 让 `HashMap<String, V>` 直接用 `&str` 零分配查表，前提是 `K` 与 `Q` 的 `Hash`、`Eq` 严格等价。若经 `Cell`/`RefCell` 在键入表后改动哈希字段，属逻辑错误——可能查不到或重复存键，但底层 `unsafe` 不依赖该不变量，不会触发未定义行为（UB）。
- **前缀自由（Prefix-Freedom）域分隔**：直接拼接变长切片会让 `("ab", "c")` 与 `("a", "bc")` 喂出同一字节流 `"abc"`。Rust 1.91.1 的 `write_str`（Nightly `#96762` 追踪，标准库内已启用）利用合法 UTF-8 永不含字节 `0xFF` 的特性，在 `s.as_bytes()` 后追加 1 B `0xFF` 分隔；切片 `[T]` 则前置 `write_length_prefix(len)` 隔开 `([1, 2, 3], [4, 5])` 与 `([1, 2], [3, 4, 5])` [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/mod.rs)。

```rust
// library/core/src/hash/sip.rs (Rust 1.91.1 节选)
#[inline]
fn write_str(&mut self, s: &str) {
    self.write(s.as_bytes());
    self.write_u8(0xFF); // UTF-8 永不出现 0xFF，单字节即保前缀自由
}
```

### 1.2 SipHash-1-3 的 ARX 压缩轮与整数写入代价

SipHash 由 Jean-Philippe Aumasson 与 Daniel J. Bernstein 于 INDOCRYPT 2012 提出，是面向短输入与抗 HashDoS 的 128 位密钥伪随机函数（PRF），在 AMD FX-8150 上带新密钥处理 16 B 输入耗 140 周期 [[16]](https://eprint.iacr.org/2012/351)。Rust 1.0–1.12 默认使用 SipHash-2-4；Rust 1.13（2016 年 11 月，PR `#33940`）采纳 Aumasson 关于更少轮数足以保护哈希表的意见，将默认切换为 SipHash-1-3 并废弃直接暴露算法的 `SipHasher`，收敛为 `DefaultHasher` [[12]](https://github.com/rust-lang/rust/pull/33940)。

Rust 1.91.1 `library/core/src/hash/sip.rs` 的状态排布暗藏编译器优化意图 [[3]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/sip.rs)：

```rust
// library/core/src/hash/sip.rs (Rust 1.91.1 节选)
#[derive(Debug, Clone, Copy)]
#[repr(C)]
struct State {
    v0: u64, // (v0, v2) 与 (v1, v3) 成对运算，按此排布便于自动向量化
    v2: u64,
    v1: u64,
    v3: u64,
}
const fn reset(&mut self) {
    self.length = 0;
    self.state.v0 = self.k0 ^ 0x736f6d6570736575; // "somepseu"
    self.state.v1 = self.k1 ^ 0x646f72616e646f6d; // "dorandom"
    self.state.v2 = self.k0 ^ 0x6c7967656e657261; // "lygenera"
    self.state.v3 = self.k1 ^ 0x7465646279746573; // "tedbytes"
    self.ntail = 0;
}
```

每轮 `compress!` 对 4 个状态字执行 4 次加法、4 次异或与 6 次循环左移（13、16、32、17、21、32），恰计 14 次 ARX 操作。对 $`L`$ 字节输入，先按 8 B 步进吸收前 $`\lfloor L / 8 \rfloor`$ 块，再在 `finish()` 拼出 `b = ((length as u64 & 0xff) << 56) | tail` 跑 1 次 `c_rounds`，最后 `v2 ^= 0xff` 跑 `d_rounds` 并异或输出：

$$
R(L; c, d) = \left(\left\lfloor \frac{L}{8} \right\rfloor + 1\right) \cdot c + d, \qquad \text{ARX} = 14 \cdot R(L; c, d)
$$

由 `calc/06.py` 精确复算 SipHash-1-3 与 SipHash-2-4 的计算量：

| 键类型与输入 | 有效字节 $`L`$ | 8 B 块数 | SipHash-1-3 轮数 / ARX | SipHash-2-4 轮数 / ARX | 节省比率 |
|---|---:|---:|---:|---:|---:|
| `u32`（4 B） | 4 | 1 | 4 / 56 | 6 / 84 | 33.3% |
| 7 B `&str`（+`0xFF`） | 8 | 2 | 5 / 70 | 8 / 112 | 37.5% |
| `u64`（8 B） | 8 | 2 | 5 / 70 | 8 / 112 | 37.5% |
| 16 B `&str`（+`0xFF`） | 17 | 3 | 6 / 84 | 10 / 140 | 40.0% |
| 32 B 标识符 | 32 | 5 | 8 / 112 | 14 / 196 | 42.9% |
| 64 B 路径键 | 64 | 9 | 12 / 168 | 22 / 308 | 45.5% |
| 256 B URL | 256 | 33 | 36 / 504 | 70 / 980 | 48.6% |

两处细节值得留意：其一，7 B 字符串追加 `0xFF` 后恰满 8 B，块数从 1 跨至 2（5 轮 70 ARX），16 B 字符串补 `0xFF` 变 17 B 跨至 3 块（6 轮 84 ARX）；其二，`sip.rs` 第 247–253 行注释坦言 `SipHasher13` 未覆写 `write_u64`/`write_u32`（`#69152` 权衡了编译速度），单个 `u64` 也要走字节缓冲并跑完 5 轮 70 次 ARX，这是纯整型表微基准里 SipHash 明显慢于 `FxHash` 与 `foldhash` 的直接原因。

![SipHash-1-3 状态字布局与 8 B 分块压缩流](assets/06-hash-sip-hashbrown/fig-03.svg)

### 1.3 `RandomState` 线程局部缓存、每表递增与操作系统熵源降级

`library/std/src/hash/random.rs` 中的 `RandomState` 仅含 `(k0: u64, k1: u64)` 共 16 B [[4]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/hash/random.rs)：

```rust
// library/std/src/hash/random.rs (Rust 1.91.1 节选)
pub fn new() -> RandomState {
    thread_local!(static KEYS: Cell<(u64, u64)> = Cell::new(hashmap_random_keys()));
    KEYS.with(|keys| {
        let (k0, k1) = keys.get();
        keys.set((k0.wrapping_add(1), k1));
        RandomState { k0, k1 }
    })
}
```

这段 9 行代码凝结了两次历史修正：针对 `#31356` 频繁向 OS 重播种拖慢建表的问题，改为每线程首次建表取 16 B 熵缓存在 `thread_local!`，后续建表零系统调用、零原子指令；针对 `#36481` 同线程多表同序合并放大 100 倍的问题，每次 `new()` 把 `k0` 做 `wrapping_add(1)`，使每张表拥有独立迭代序 [[21]](https://github.com/rust-lang/rust/issues/36481)。

底层 `hashmap_random_keys()` 在 `library/std/src/sys/random/linux.rs` 采取三级非阻塞降级，防止早期引导阶段因内核熵池未初始化而阻塞死锁 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/random/linux.rs)：（1）优先调 `getrandom(buf, 16, GRND_INSECURE)`（Linux 5.6+）；（2）遇 `EINVAL` 关闭标志降级 `GRND_NONBLOCK`；（3）遇 `EAGAIN`、`ENOSYS` 或 `seccomp` 返回 `EPERM` 时经 `OnceLock<File>` 懒读 `/dev/urandom`。苹果与 BSD 平台走 `arc4random_buf`。但 `wasm32-unknown-unknown` 无主机熵源，`sys/random/unsupported.rs` 只得拿栈变量地址 `&stack` 与堆地址 `Box::new(0u8)` 拼作种子，明确不具备抗 HashDoS 强度。

![RandomState 播种降级与 SipHash-1-3 路径](assets/06-hash-sip-hashbrown/fig-02.svg)

---

## 第 2 章 · `hashbrown` 与 `RawTable` 内存剖面：反向数据槽、控制字节与零分配空表

计算完 64 位哈希只是前半程，真正决定内存占用与缓存命中率的是堆布局。Rust 1.36 完成的底层替换把标准库送入了 SIMD 时代。

### 2.1 从 Robin Hood 8 B 哈希槽到 `hashbrown 0.15.5` 单字节 `Tag`

Rust 1.0–1.35 的 `HashMap` 采用 Robin Hood 线性探测表，每桶附存 8 B 完整哈希（`(u64, u64)` 场景下元数据占去 33.3% 桶空间），查找逐槽扫描易污染 L1 缓存。2018 年 9 月 Google Abseil 公开 SwissTable 后 [[17]](https://abseil.io/blog/20180927-swisstables)，Amanieu d'Antras 移植出 `hashbrown`，并经 PR `#58623` 在 Rust 1.36（2019 年 7 月 4 日）正式替换 `std::collections::HashMap` 底层实现，同时刻意保留 `std` 的 SipHash-1-3 默认哈希器 [[13]](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)。社区常把 Rust 1.76 误记为替换节点，实际 Rust 1.76（2024 年 2 月）只是把 `DefaultHasher` 与 `RandomState` 稳定导出至 `std::hash` 顶层 [[14]](https://blog.rust-lang.org/2024/02/08/Rust-1.76.0/)。

Rust 1.91.1 的 `library/std/Cargo.toml` 与 `library/Cargo.lock` 启用 `rustc-dep-of-std` 特性并锁定 `hashbrown 0.15.5`。独立 crate 在 `0.15.0` 移除了暴露裸指针不变量的公开 `raw` / `RawTable` 接口，收敛至安全的 `HashTable` API 并把独立默认哈希器由 `aHash` 切为 `foldhash` [[11]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/CHANGELOG.md)[[26]](https://github.com/orlp/foldhash)。内部引擎仍由泛型薄壳 `RawTable<T, A>` 包裹非泛型 `RawTableInner`（防扩容探测逻辑随键值类型重复单态化） [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)：

```rust
// hashbrown v0.15.5 src/raw/mod.rs 节选
struct RawTableInner {
    bucket_mask: usize, // 桶数 - 1（必为 2 的幂；空表为 0）
    // [Padding], T_{n-1}, ..., T_1, T_0 | C_0, C_1, ..., C_{n-1}, C_0..C_{W-1}
    //                                     ^ ctrl 指向此处
    ctrl: NonNull<u8>,
    growth_left: usize, // 触发重哈希前还可消耗的 EMPTY 槽数
    items: usize,       // 当前存活元素数（len()）
}
```

64 位平台上 `RawTableInner` 占 32 B，叠加 16 B `RandomState` 使 `HashMap<K, V>` 栈占 48 B（零大小 `FxBuildHasher` 仅 32 B）。`HashMap::new()` 让 `ctrl` 指向静态对齐的 `Group::static_empty()`，首次 `insert` 前零堆分配，且空表 `get()` 可无分支直接命中全 `EMPTY` 组返回 `None`。

### 2.2 单指针双向寻址布局、尾部镜像与分配几何复算

`hashbrown` 用单次堆分配容纳整张表，并把唯一指针 `ctrl` 立在数据区与控制区交界：控制字节向右正偏移（`ctrl.add(i)`），数据槽向左负偏移（`ctrl.cast::<T>().sub(i + 1)`），末尾额外追加 `Group::WIDTH` 份控制字节，每次 `set_ctrl` 无分支镜像前 `Group::WIDTH` 项，从而令表尾跨界 SIMD 加载零分支回绕 [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)。倒排数据区使 `ctrl` 只需满足 `ctrl_align = max(align_of::<T>(), Group::WIDTH)` 对齐，即可同时保住控制组与紧邻左侧 `T_0` 的对齐，省下 8 B 第二指针。

![RawTable 单指针双向内存布局与控制字节镜像](assets/06-hash-sip-hashbrown/fig-04.svg)

`TableLayout::calculate_layout_for` 给出精确字节公式：

$$
\text{ctrl\_align} = \max(\text{align}(T),\ W), \quad \text{ctrl\_offset} = \left\lceil \frac{\text{size}(T) \cdot B}{\text{ctrl\_align}} \right\rceil \cdot \text{ctrl\_align}, \quad \text{total} = \text{ctrl\_offset} + B + W
$$

常规表（$`B \ge 16`$）负载上限固定为 7/8 = 87.5%（有效容量 `B * 7 / 8`，强制保底 12.5% 空槽）；4 桶与 8 桶小表强制留 1 空槽（有效容量 3 与 7）。`hashbrown 0.15.3`（PR `#615`）进一步修正了极小元素（如 `HashSet<u8>`）在 16 B 对齐下的填充浪费：4 桶耗 36 B 仅存 3 项（12.0 B/项）、8 桶耗 40 B 仅存 7 项（5.7 B/项），改为起步直接开 16 桶耗 48 B 存 14 项（3.4 B/项） [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)[[11]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/CHANGELOG.md)。

按 `calc/06.py` 复算 x86_64 SSE2（$`W = 16`$）分配几何：

| 容器类型与请求容量 | 分配桶数 $`B`$ | 有效容量 | `ctrl_offset` | 总堆分配 | 控制区字节 | 元数据占比 |
|---|---:|---:|---:|---:|---:|---:|
| `HashMap<u64, u64>`（`cap=0`） | 0 | 0 | 0 B | 0 B | 0 B | 0.0% |
| `HashMap<u64, u64>`（`cap=1`） | 4 | 3 | 64 B | 84 B | 20 B | 23.8% |
| `HashMap<u64, u64>`（`cap=10`） | 16 | 14 | 256 B | 288 B | 32 B | 11.1% |
| `HashMap<u64, u64>`（`cap=100`） | 128 | 112 | 2,048 B | 2,192 B | 144 B | 6.6% |
| `HashMap<u64, u64>`（`cap=1,000`） | 2,048 | 1,792 | 32,768 B | 34,832 B | 2,064 B | 5.9% |
| `HashMap<u64, u64>`（`cap=10,000`） | 16,384 | 14,336 | 262,144 B | 278,544 B | 16,400 B | 5.9% |
| `HashMap<u64, u64>`（`cap=65,536`） | 131,072 | 114,688 | 2,097,152 B | 2,228,240 B | 131,088 B | 5.9% |
| `HashMap<String, Vec<u8>>`（`cap=1,000`） | 2,048 | 1,792 | 98,304 B | 100,368 B | 2,064 B | 2.1% |
| `HashSet<u8>`（`cap=1`, `0.15.3+`） | 16 | 14 | 16 B | 48 B | 32 B | 66.7% |

可见 `with_capacity(65_536)` 因跨过 65,536 桶 87.5% 上限（57,344），会直接跳档到 131,072 桶（2,228,240 B）；对比 Rust 1.35 每桶 8 B 哈希旧表，16,384 桶 `(u64, u64)` 从 393,216 B（384.0 KiB）压至 278,544 B（272.0 KiB），净省 114,672 B（29.2%）。

### 2.3 `Tag` 8 位编码与三平台 SIMD 并行匹配架构

`src/control/tag.rs` 将控制字节编码为：`Tag::EMPTY = 0xFF`（`1111_1111`）、`Tag::DELETED = 0x80`（`1000_0000`）、`Tag::full(hash) = 0b0xxx_xxxx`（`0x00..=0x7F`） [[8]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/tag.rs)。最高位为 `1` 即特殊槽（有符号 `< 0`），最低位为 `1` 即 `EMPTY`。与 Abseil C++ SwissTable 取低 7 位作 `H2` 不同，`hashbrown` 直接拿低位作 `h1(hash) = hash as usize`、取 **高 7 位** 作 `h2`（32 位按 `MIN_HASH_LEN` 兼容 `FxHash`），既省去 `h1` 右移，又防低位聚集污染 7 位指纹，过滤 127/128 = 99.2% 无关键，仅 0.8% 假阳性回源数据槽做 `Eq`。

各硬件平台的并行分组宽度并不统一：

| 架构后端 | `Group::WIDTH` | 寄存器/类型 | `match_tag` 核心实现 | 假阳性与权衡 |
|---|---:|---|---|---|
| `x86` / `x86_64` SSE2 | 16 B | `__m128i` | `_mm_cmpeq_epi8` + `_mm_movemask_epi8` 出 `u16` [[9]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/group/sse2.rs) | 零假阳性；`movemask` 单指令收拢 16 位 |
| `aarch64` NEON | 8 B | `uint8x8_t` | `vceq_u8` + `vget_lane_u64` 出 `u64`（步距 8 位） [[10]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/group/neon.rs) | 零假阳性；ARM64 无单指令 16 位 `movemask`，选 64 位寄存器延时更低 |
| `generic` SWAR | 8 B（64 位/`wasm32`）或 4 B | `u64` / `u32` | Stanford `haszero` 位运算 `(cmp - 0x01..) & !cmp & 0x80..` | 满槽允许 < 1% 假阳性（后续 `Eq` 拦截），空槽匹配严格精确 |

![Tag 8 位编码与三架构 SIMD 并行匹配边界](assets/06-hash-sip-hashbrown/fig-05.svg)

---

## 第 3 章 · 查找、插入、删除与扩容：三角数探测、墓碑回收与原地 Rehash

单组扫完未命中且组内无 `EMPTY` 时，探测步进、删除窗口与墓碑清理共同决定了高负载与高频增删下的尾延迟表现。

### 3.1 三角数二次探测与不同负载因子下的探测成本模拟

`ProbeSeq`（`src/raw/mod.rs` 第 76–94 行）每跳执行 `stride += Group::WIDTH; pos = (pos + stride) & bucket_mask`，累计偏移为三角数序列 $`\Delta_k = \frac{k(k+1)}{2} \cdot W \bmod B`$ [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)。当桶数 $`B = 2^m`$ 时，$`k(k+1)/2 \bmod 2^m`$ 构成完全剩余系，保证精准访问每个分组恰好一次而不重不漏 [[18]](https://fgiesen.wordpress.com/2015/02/22/triangular-numbers-mod-2n/)。

`find_or_find_insert_slot_inner` 一趟循环兼顾查键与找插入位：每组先遍历 `match_tag(tag_hash)` 命中位调 `eq(index)`；未命中则顺手记下首个 `EMPTY`/`DELETED` 槽，但仅当整组出现至少一个 `Tag::EMPTY` 时才终止并返回候选插入位。用 `calc/06.py` 在 65,536 桶、`WIDTH = 16` 模拟表上实测 16,000 次命中与 16,000 次未命中查询：

| 负载因子 $`\alpha`$ | 存活项 | 命中均值探测组 | 未命中均值探测组 | 命中均值 `h2` 假阳性 | 未命中均值 `h2` 假阳性 | 命中最大组数 |
|---:|---:|---:|---:|---:|---:|---:|
| 25.0% | 16,384 | 1.000 组 | 1.000 组 | 0.0009 次 | 0.0310 次 | 1 组 |
| 50.0% | 32,768 | 1.000 组 | 1.004 组 | 0.0042 次 | 0.0650 次 | 2 组 |
| 75.0% | 49,152 | 1.019 组 | 1.195 组 | 0.0119 次 | 0.1119 次 | 4 组 |
| 87.5%（上限） | 57,344 | 1.081 组 | 1.969 组 | 0.0214 次 | 0.2202 次 | 11 组 |

即便逼近 87.5% 上限，命中均值仅 1.081 组、`h2` 假阳性仅 0.0214 次/查；未命中均值则因整组全满概率 $`\alpha^{16}`$ 从 75.0% 时的 1.0% 升至 87.5% 时的 11.8%，由 1.195 组攀至 1.969 组——这就是 SwissTable 将负载上限锁死在 7/8 的量化依据。

### 3.2 删除时的相邻窗口墓碑判定与 `growth_left` 消耗机制

直接将删除槽改回 `EMPTY` 会截断既有探测链；无脑写 `DELETED` 墓碑则会淤塞表空间。`RawTableInner::erase(index)` 给出局部窗口判据 [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)：

```rust
// hashbrown v0.15.5 src/raw/mod.rs::erase 节选
let index_before = index.wrapping_sub(Group::WIDTH) & self.bucket_mask;
let empty_before = Group::load(self.ctrl(index_before)).match_empty();
let empty_after  = Group::load(self.ctrl(index)).match_empty();

let ctrl = if empty_before.leading_zeros() + empty_after.trailing_zeros() >= Group::WIDTH {
    Tag::DELETED
} else {
    self.growth_left += 1;
    Tag::EMPTY
};
self.set_ctrl(index, ctrl);
```

只有当 `index` 左侧紧邻非空数与自身及右侧紧邻非空数之和 `>= Group::WIDTH`（存在跨满一整组无 `EMPTY` 的探测窗口），才写 `Tag::DELETED` 且不还 `growth_left`；否则直写 `Tag::EMPTY` 并 `growth_left += 1`。桶数小于 `Group::WIDTH` 的小表永不产生墓碑。

### 3.3 `reserve_rehash_inner` 的 50% 分水岭、`rehash_in_place` 与 `get_disjoint_mut`

向 `EMPTY` 插入扣减 `growth_left`（复用 `DELETED` 不扣）。当高频增删积累的墓碑把 `growth_left` 耗至 0，`reserve_rehash_inner` 按 `full_capacity / 2` 分流 [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)：

- **`new_items <= full_capacity / 2`：零分配原地重整 `rehash_in_place`**。先用 SIMD 批量翻转全部控制字节（`EMPTY|DELETED → EMPTY`、`FULL → DELETED`），再逐个为标成 `DELETED` 的存活项重算哈希归位：新旧位落同一未对齐组（`is_in_same_group`）直接覆写标签免搬移，否则置换直到清空全部墓碑并恢复 `growth_left = full_capacity - items`。入口挂 RAII Drop `guard`，若用户 `Hash::hash` 中途 panic 则逐槽析构未迁移元素防泄漏（参见 [RS-03](./03-drop-raii-destructors.md)）。
- **`new_items > full_capacity / 2`：翻倍扩容 `resize_inner`**。申请下一档 2 的幂新块迁移数据，避免半满表反复重整抖动。

![RawTable 桶槽三态与 50% 墓碑原地重整](assets/06-hash-sip-hashbrown/fig-06.svg)

上层 API 方面，Rust 1.86（2025 年 4 月）稳定了 `HashMap::get_disjoint_mut` [[15]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)，在标准库内完成多键去重校验并一次返回 `[Option<&mut V>; N]`，取代过去易漏判重键致双 `&mut` UB 的手工裸指针绕法（参见 [RS-01](./01-ownership-borrow-nll.md)）。

---

## 第 4 章 · Hasher 生态与性能算术：SipHash、foldhash、aHash 与 `rustc-hash` 横向对比

确认火焰图热点落在哈希计算本身时，可通过 `HashMap<K, V, S>` 的第三泛型参数替换 `BuildHasher`；每次提速都对应一项安全或分布前提的让渡。

### 4.1 四大主流哈希器的设计谱系与隐蔽前提

1. **`std::hash::RandomState`（SipHash-1-3）**：16 B 状态，零依赖，每表递进 128 位 OS 熵。8 B `u64` 需 70 ARX、256 B URL 需 504 ARX，公网不可信键的默认防线 [[3]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/sip.rs)[[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/collections/hash/map.rs)。
2. **`foldhash`（`hashbrown 0.15` 新默认）**：Orson Peters 设计，借 128 位宽乘法高低位折叠混洗，8 B 状态（`per_hasher_seed: u64` 配零大小 `GlobalSeed`，使 `HashMap` 栈占 40 B；分 `fast` / `quality` 两档）。作者明确将其界定为「非密码学、最小 DoS 抵抗（minimally DoS-resistant）」，不适合可被攻击者长期探测逆向种子的公网服务 [[26]](https://github.com/orlp/foldhash)。
3. **`aHash`**：`hashbrown 0.14` 及以前默认，借 AES-NI / ARMv8 AES 硬件轮函数提速长字符串，但 `BuildHasher` 占 32 B（是 `RandomState` 的 2 倍），且标准 Linux x86_64 编译默认**不开启** `+aes`，未传 `RUSTFLAGS="-C target-feature=+aes"`（或 `target-cpu=native`）时静默退回软件乘法 [[27]](https://github.com/tkaitchuck/aHash)。
4. **`rustc-hash` v2（`FxHashMap`）**：旧 `fxhash` crate 已于 2025 年 9 月被 `RUSTSEC-2025-0057` 标为停止维护，建议迁至 `rustc-hash` [[25]](https://rustsec.org/advisories/RUSTSEC-2025-0057.html)。`rustc-hash` v2 由 Orson Peters 改写为多项式 + 单次位旋转配 wyhash 风格切片压缩，默认 0 B 零随机完全确定性 [[28]](https://github.com/rust-lang/rustc-hash)——短整型极快，但零抗 HashDoS 且易触同序反序列化退化。

![四大 Rust Hasher 对照：算法、体积与防护域](assets/06-hash-sip-hashbrown/fig-07.svg)

### 4.2 成本算术、10M 反序列化反常实测与 Go SwissTable 对照

表体积越过 L3 缓存后，大表瓶颈常从哈希指令移向 60–100 ns 的 DRAM 随机访存。Hrvoje（2022）对 1,000 万随机 `u64` 的 `bincode` 实测给出了鲜明对照 [[22]](https://morestina.net/1843/the-stable-hashmap-trap)：

| 实测阶段（1,000 万随机 `u64`） | `std::collections::HashSet`（SipHash-1-3） | `rustc_hash::FxHashSet`（无随机） | 结论 |
|---|---:|---:|---|
| `collect()` 建表 | 1.44 s | 1.39 s | 仅快 3.5%（瓶颈在 DRAM 访存） |
| `bincode::serialize()` | 0.07 s | 0.08 s | 基本持平（顺序扫桶） |
| `bincode::deserialize()` | 1.11 s | 5.21 s | 反慢 4.7×，随规模趋近二次退化 |

对照 Go 1.24+ SwissTable `map`（详见《Go 源码长卷》[GS-06](https://zyaochen.github.io/go-source-scroll/06-map-swisstable/)）：Go 固定 8 槽分组配目录分片增量扩容压平单次扩容毛刺，运行时托管随机种子并在每次 `range` 随机挑起始槽；Rust 坚持零运行时与单块紧凑连续数组（无目录二级跳转与 GC 写屏障），将安全与极速的取舍显式交给泛型参数 `S`。

### 4.3 选型决策与 `BTreeMap` / `IndexMap` 边界

按三问收口容器与哈希器选型：（1）键来自公网或外部不可信输入时守住 `std::collections::HashMap`（或用最坏 $`O(\log n)`$ 零碰撞的 `BTreeMap`）；（2）需要确定性顺序、范围查或规范编码时选 `BTreeMap` / `IndexMap` 或编码前显式排序；（3）仅在完全受控内部热路径且火焰图确认 SipHash 占 CPU > 10% 时替换哈希器——短整型选 `rustc-hash` v2 并配预分配，字符串或通用键选 `foldhash` 或开启 `+aes` 的 `aHash`。

![Rust 映射容器与 Hasher 选型三问决策树](assets/06-hash-sip-hashbrown/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：从 28C3 HashDoS 到稳定哈希二次退化与非规范序列化

哈希表把性能退化与安全故障焊在同一条导火线上：可控碰撞令延迟放大四个数量级，无随机稳定哈希能在零攻击者下自发退化，轻信迭代序或跳过校验则酿成共识分叉与越界读。

### 5.1 【公开事故】28C3 HashDoS 跨生态雪崩与 Rust 1.0–1.13 SipHash 防御定型（2011-12～2016-11）

- **时间与症状**：2011 年 12 月 28 日，Alexander Klink 与 Julian Wälde 在 28C3 演讲并同步发布跨生态通告 `oCERT-2011-003`，证实普通 HTTP `POST` 表单即可把主流 Web 平台单核 CPU 打满数十分钟至数小时 [[19]](https://www.ocert.org/advisories/ocert-2011-003.html)[[20]](https://events.ccc.de/congress/2011/Fahrplan/events/4680.en.html)。受影响列表涵盖 Apache Tomcat（`CVE-2011-4858`，2 MB 载荷耗约 44 min CPU）、PHP（`CVE-2011-4885`）、Python、Plone（1 MB 耗约 7 min CPU）、Ruby（`CVE-2011-4815`）、ASP.NET（MS11-100，4 MB 耗约 650 min CPU）及 V8（`CVE-2011-5037`）。
- **根因**：上述语言使用可逆非随机哈希（DJBX33A/DJBX33X、Java `String.hashCode()`），攻击者离线借等价子串或中途相遇批量构造同桶键，把 $`O(n)`$ 参数插入打退为 $`O(n^2)`$ 链扫描。
- **处置与演进**：行业紧急限流 `POST` 参数条数，长期转向随机密钥哈希；Aumasson 与 Bernstein 于 2012 年提出 SipHash [[16]](https://eprint.iacr.org/2012/351)。Rust 1.0 默认启用随机种子 SipHash-2-4，Rust 1.13（PR `#33940`）切至 SipHash-1-3，在保持 128 位密钥防御的同时省下 33.3%–48.6% 压缩轮 [[12]](https://github.com/rust-lang/rust/pull/33940)。
- **遗留与教训**：标准库守住了默认安全，但业务手动把公网输入送进 `FxHashMap` 或 `const` 固定种子表即可瞬间撤防。

### 5.2 【公开事故】`rust#36481` 迭代顺序放大与 `FxHashSet` 10M–80M 反序列化二次退化（2016-09 / 2022-10）

- **时间与症状**：2016 年 9 月 14 日，`rust-lang/rust#36481` 报告两张 90 万键 `HashMap` 朴素 `extend` 合并按原迭代序耗 40 s、打乱仅耗 0.4 s（100× 放大），且暴露迭代序后攻击者两轮请求即可发起类 HashDoS [[21]](https://github.com/rust-lang/rust/issues/36481)。2022 年 10 月 27 日，Hrvoje 在《The stable HashMap trap》证实 SwissTable 底座配无随机 `FxHashSet<u64>` 仍会触发同源退化：`bincode` 反序列化 10M 耗 5 s（慢于默认 SipHash 的 1.11 s 达 4.7×），20M 耗 20 s，40M 耗 69 s，80M 达 219 s [[22]](https://morestina.net/1843/the-stable-hashmap-trap)。
- **根因**：三条件同时成立时触发：（1）源表与目标表共用同一非随机哈希；（2）按源表桶序喂入；（3）目标表插入期扩容（如 `serde` 为防恶意长度 OOM 截断了初始容量提示）。源表 $`2M`$ 桶负载约 60%，迭代前半段将 $`M`$ 桶目标表均匀填至 ~60%，紧随其后的后半段键对 $`M`$ 取模后全部回绕撞入已密前缀 `[0, 0.46M)`，令局部密度突破 100% 饱和，迫使后续插入沿超长三角探测链逃逸。用 `calc/06.py` 在 61.0% 源负载下复现 `hashbrown` 同序重插放大：

| 重插规模 $`N`$ | 源表负载 | 随机序总探测组 | 同迭代序总探测组 | 放大倍数 | 随机序最大组 | 同序最大组 |
|---:|---:|---:|---:|---:|---:|---:|
| 5,000 | 61.0% | 5,927 | 17,432 | 2.9× | 8 组 | 14 组 |
| 10,000 | 61.0% | 11,126 | 42,548 | 3.8× | 11 组 | 19 组 |
| 20,000 | 61.0% | 22,298 | 111,885 | 5.0× | 10 组 | 25 组 |
| 40,000 | 61.0% | 44,747 | 318,712 | 7.1× | 12 组 | 34 组 |

- **处置**：标准库在 `RandomState::new()` 加 `k0.wrapping_add(1)` 为默认表彻底打散同序 [[4]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/hash/random.rs)；仍用确定性 `FxHashMap` 时以 `with_capacity_and_hasher` 一次预分配、写出前排序/打乱，或改用带随机种子的 `foldhash` / `rustc-hash` `rand` 特性。
- **遗留与教训**：确定性哈希会把输入顺序敏感性重新带回哈希表，凡含序列化还原或跨表合并链路都需专项压测同序还原。

![稳定哈希同序反序列化放大探测链时序](assets/06-hash-sip-hashbrown/fig-09.svg)

### 5.3 【公开事故】`hashbrown 0.15.0` Borsh 非规范序列化漏洞（`RUSTSEC-2024-0402`）与 `rkyv` 哈希表校验越界（`RUSTSEC-2026-0234`）

- **时间与症状**：2024 年 10 月 11 日报告、12 月 4 日发布的 `RUSTSEC-2024-0402`（`GHSA-wwq9-3cpr-mm53`）披露 `hashbrown = 0.15.0` 的 `HashMap::borsh_serialize` 产生非规范编码 [[23]](https://rustsec.org/advisories/RUSTSEC-2024-0402.html)。另一通告 `RUSTSEC-2026-0234`（2026 年 8 月 4 日）披露零拷贝库 `rkyv < 0.8.17` 校验 `ArchivedHashTable` 不足，安全 API `rkyv::access` / `from_bytes` 即可触发标量或 SIMD 越界读或崩溃 [[24]](https://rustsec.org/advisories/RUSTSEC-2026-0234.html)。
- **根因**：Borsh 规范要求 `HashMap` 按键排序编码以保等价对象字节唯一，而 `hashbrown 0.15.0` 直接按桶迭代序写出且一并序列化了 hasher、解码端亦不校验有序性，导致同内容表在不同节点或插入序下产出不同摘要，可引发共识分叉 [[23]](https://rustsec.org/advisories/RUSTSEC-2024-0402.html)。`rkyv` 则因未核验占桶数与表声明长度一致，放过畸形归档令 SIMD 控制组探测越过缓冲区边界 [[24]](https://rustsec.org/advisories/RUSTSEC-2026-0234.html)。
- **处置**：`hashbrown 0.15.0` 被紧急撤回，2024 年 11 月 3 日 `0.15.1` 移除 `borsh` 特性（改用 `borsh` crate 自身实现） [[11]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/CHANGELOG.md)；`rkyv 0.8.17` 补齐范围与占桶总数校验。
- **遗留与教训**：签名、摘要与共识编码不可直接消费 `HashMap` 迭代序（开启 `clippy::iter_over_hash_type`）；零拷贝哈希表校验须把元数据不变量视为内存安全边界。

### 5.4 【示意】高频增删会话表墓碑震荡与公网误换 `FxHashMap` 碰撞推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/06.py` 复算得出）。

- **场景 A（墓碑耗尽触发周期性原地重整）**：某连接网关稳态维护 20,000 条 32 B 会话记录，峰值曾扩至 65,536 桶（2,112.0 KiB，有效容量 57,344，50% 分水岭 28,672），填满后剩余 `growth_left = 37,344`。线上每秒增删各 10,000 条会话；最坏窗口持续留墓碑不还配额时，每 $`37{,}344 / 10{,}000 = 3.73\ \text{s}`$ 即耗尽 `growth_left`。因 `20,000 <= 28,672`，表不扩容而同步跑 `rehash_in_place` 重算 20,000 键，在长尾监控上呈现每 3.73 s 一次写延迟尖刺。处置为定时 `shrink_to` 收紧至 32,768 桶或改用分片代际轮换表。
- **场景 B（公网 API 误用非随机 `FxHashMap` 遭碰撞打击）**：某 JSON 接口为降单核 CPU 将字段表换为 `FxHashMap<String, Value>`。攻击者离线构造 10,000 个同桶且同 7 位 `h2` 的碰撞键随单请求提交，插入期总键比对增至 $`10{,}000 \times 9{,}999 / 2 = 49{,}995{,}000`$（约 $`5.0 \times 10^7`$ 次），扫组 3,130,000 次。按 50 ns/次 `String::eq` 计，正常 10,000 键耗 0.50 ms，攻击载荷耗 2,499.7 ms（2.50 s，放大 4,999×）。换回默认 SipHash-1-3 + `RandomState` 后耗时即回落至毫秒级。

---

## 第 6 章 · Runbook：HashMap 安全审计、性能排障与容量门禁清单

- [ ] **拦截依赖树中的已知哈希表漏洞与停维 crate**：CI 检测出 `hashbrown = 0.15.0`、`rkyv < 0.8.17`、`fxhash` 或任意 `RUSTSEC` 漏洞（阈值 = 0）即阻断发版，升级至 `hashbrown >= 0.15.5`、`rkyv >= 0.8.17` 与 `rustc-hash >= 2.1`。命令：`cargo audit --deny warnings && cargo tree -p hashbrown -p fxhash -p rkyv`。事故：`RUSTSEC-2024-0402` [[23]](https://rustsec.org/advisories/RUSTSEC-2024-0402.html)、`RUSTSEC-2026-0234` [[24]](https://rustsec.org/advisories/RUSTSEC-2026-0234.html)、`RUSTSEC-2025-0057` [[25]](https://rustsec.org/advisories/RUSTSEC-2025-0057.html)。
- [ ] **审计公网入口与外部解析器中的非随机哈希器**：HTTP/gRPC/JSON 入口使用 `FxHashMap`、`BuildHasherDefault`、`const` 固定种子表或 `FnvHashMap` 数量阈值 = 0，统一换回 `std::collections::HashMap` 或 `BTreeMap`。命令：`rg -n "(FxHash(Map|Set)|FnvHash|BuildHasherDefault|with_hasher)" src/`。事故：28C3 [[19]](https://www.ocert.org/advisories/ocert-2011-003.html)、第 5.4 节场景 B。
- [ ] **封堵序列化、签名与共识路径的迭代序依赖**：确定性关键 crate 开启 `clippy::iter_over_hash_type`（告警阈值 = 0），编码前收集至 `Vec` 显式排序或换 `BTreeMap`。命令：`cargo clippy --all-targets -- -W clippy::iter_over_hash_type`。事故：`RUSTSEC-2024-0402` [[23]](https://rustsec.org/advisories/RUSTSEC-2024-0402.html)。
- [ ] **排查确定性哈希表的反序列化与 `extend` 退化**：对规模 > 100,000 的 `FxHashMap`/`FxHashSet` 压测随机序与同序还原耗时，放大 > 2.0× 即补 `with_capacity_and_hasher` 预分配或改 `foldhash`。命令：`rg -n "(FxHash(Map|Set)|deserialize|\.extend\()" src/`。事故：`rust#36481` [[21]](https://github.com/rust-lang/rust/issues/36481)、More Stina [[22]](https://morestina.net/1843/the-stable-hashmap-trap)。
- [ ] **审查手写 `Hash`/`Eq`/`Borrow` 实现与内部可变键**：核对手工 `impl Hash`/`Borrow` 字段集是否严格兼容 `Eq`（违规阈值 = 0），禁将 `Cell`/`RefCell`/`Atomic*` 可变字段纳入键哈希。命令：`rg -n "impl(<[^>]+>)?\s+(Hash|Borrow)<|impl\s+Hash\s+for" src/`。机制：第 1.1 节 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/mod.rs)。
- [ ] **校验大表 `with_capacity` 对齐 7/8 负载门槛**：百万级大表核查请求容量是否刚越过 2 的幂 87.5% 上限（如 65,536 跳档至 131,072 桶多占 100% 堆内存），用 `python3 calc/06.py` 复算最优档位。命令：`rg -n "with_capacity(_and_hasher)?\(" src/`。机制：第 2.2 节 [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)。
- [ ] **采 30 s 火焰图确认 SipHash 为真实瓶颈再换哈希器**：仅当 `SipHasher13` / `DefaultHasher` 样本占比 > 10% 且键源受控时替换；若热点在 `RawTable::find` 缓存缺失则优先瘦身键值。命令：`perf record -F 99 -g -p <PID> -- sleep 30 && perf report --stdio | rg -i "sip|hashbrown|raw_table" | head -n 40`。机制：第 1.2/4.2 节 [[3]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/sip.rs)。
- [ ] **核查 `aHash` 目标架构 `+aes` 硬件指令开关**：依赖 `aHash` 跑长字符串时确认发布构建启用 `+aes`，否则静默回落乘法且每表多付 32 B 状态；无法锁定 CPU 特性时换 `foldhash`。命令：`rustc --print cfg -C target-cpu=native | rg target_feature && cargo tree -i ahash`。机制：第 4.1 节 [[27]](https://github.com/tkaitchuck/aHash)。
- [ ] **定位高频增删缓存的 `rehash_in_place` 写毛刺**：长寿命表稳态 `len << capacity` 且 P99 写延迟周期抖动、`rehash_in_place` 火焰图占比 > 3% 时，以 `shrink_to` 贴紧工作集或换代际轮换表。命令：`perf report --stdio | rg "rehash_in_place|reserve_rehash"`。事故：第 5.4 节场景 A [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)。
- [ ] **核查裸 `wasm32` 与早期引导环境的熵源假设**：面向 `wasm32-unknown-unknown` 处理不可信键时，须由宿主显式注入随机种子或改用 `BTreeMap`（标准库退回栈/堆地址作种子）。命令：`rg -n "wasm32" Cargo.toml .cargo/config.toml`。机制：第 1.3 节 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/random/linux.rs)。
- [ ] **用 Rust 1.86+ `get_disjoint_mut` 清退手工多键裸指针 `unsafe`**：扫描围绕 `HashMap::get_mut` 的 `as *mut` 绕行（阈值 = 0），统一迁往 `get_disjoint_mut`。命令：`rg -n "get_mut\(" -A 4 src/ | rg "unsafe|as \*mut"`。机制：第 3.3 节 [[15]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。
- [ ] **监控常驻大表空洞率与缩容阈值**：暴露大表 `len / capacity`，当比值 < 0.25 持续 15 min 且估算堆占用 > 64 MiB 时告警并评估 `shrink_to`（`clear()` 不释放桶数组）。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release | rg "HashMap|RawTable"`。机制：第 2.2 节 [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)。

---

## 延伸阅读

本书相邻篇目：

- [RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md)：`get_disjoint_mut` 与可变借用拆分安全边界。
- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：`rehash_in_place` Drop guard 背后的展开安全模型。
- [RS-05｜类型与容器｜Vec、String、slice、str 的内存长相与增长策略](./05-vec-string-slice-memory.md)：连续数组扩容几何、`String` UTF-8 不变量与预分配对照。
- [RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md)：多线程 `Mutex<HashMap>` 与锁分片争用分析。
- [RS-16｜并发与同步｜线程局部存储与 thread_local](./16-thread-tls-localkey.md)：`RandomState` 依赖的 `thread_local!` 初始化与访问代价。

兄弟书相关篇目：

- [Go 源码长卷 · GS-06 map 与 SwissTable](https://zyaochen.github.io/go-source-scroll/06-map-swisstable/)：对照 Go 1.24+ SwissTable 8 槽分组、增量扩容与运行时随机迭代起始槽。
- [SRE-Runtime · 11 序列化与载荷放大](https://zyaochen.github.io/sre-runtime/11-serialization-payload-amplification/) 与 [12 正则、解析器与 CPU DoS](https://zyaochen.github.io/sre-runtime/12-regex-parsers-cpu-dos/)：反序列化限容、算法复杂度 DoS 防护与背压隔离。
- [SRE-System · 01 CPU 缓存硬件](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/)：缓存行、SIMD 加载与 DRAM 随机访存延迟模型。

---

## 参考文献

[1] sunface. 《Rust 语言圣经》（rust-course）集合类型 HashMap (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

[2] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/hash/mod.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/mod.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/mod.rs)

[3] The Rust Project Developers. Rust 1.91.1 Source: library/core/src/hash/sip.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/sip.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/sip.rs)

[4] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/hash/random.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/hash/random.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/hash/random.rs)

[5] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/sys/random/linux.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/random/linux.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/random/linux.rs)

[6] The Rust Project Developers. Rust 1.91.1 Source: library/std/src/collections/hash/map.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/collections/hash/map.rs](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/collections/hash/map.rs)

[7] rust-lang/hashbrown. hashbrown v0.15.5 Source: src/raw/mod.rs (2025) [https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)

[8] rust-lang/hashbrown. hashbrown v0.15.5 Source: src/control/tag.rs (2025) [https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/tag.rs](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/tag.rs)

[9] rust-lang/hashbrown. hashbrown v0.15.5 Source: src/control/group/sse2.rs (2025) [https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/group/sse2.rs](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/group/sse2.rs)

[10] rust-lang/hashbrown. hashbrown v0.15.5 Source: src/control/group/neon.rs (2025) [https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/group/neon.rs](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/group/neon.rs)

[11] rust-lang/hashbrown. hashbrown v0.15.5 CHANGELOG.md (2025) [https://github.com/rust-lang/hashbrown/blob/v0.15.5/CHANGELOG.md](https://github.com/rust-lang/hashbrown/blob/v0.15.5/CHANGELOG.md)

[12] Sean McArthur (rust-lang/rust). PR #33940: hashmap: use siphash-1-3 as default hasher (2016) [https://github.com/rust-lang/rust/pull/33940](https://github.com/rust-lang/rust/pull/33940)

[13] The Rust Release Team. Announcing Rust 1.36.0: A new HashMap<K, V> implementation (2019) [https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)

[14] The Rust Release Team. Announcing Rust 1.76.0: Stabilized std::hash::{DefaultHasher, RandomState} (2024) [https://blog.rust-lang.org/2024/02/08/Rust-1.76.0/](https://blog.rust-lang.org/2024/02/08/Rust-1.76.0/)

[15] The Rust Release Team. Announcing Rust 1.86.0: HashMap::get_disjoint_mut (2025) [https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)

[16] Jean-Philippe Aumasson & Daniel J. Bernstein. SipHash: a fast short-input PRF, INDOCRYPT 2012 / IACR ePrint 2012/351 (2012) [https://eprint.iacr.org/2012/351](https://eprint.iacr.org/2012/351)

[17] Sam Benzaquen, Alkis Evlogimenos, Matt Kulukundis & Roman Perepelitsa (Google Abseil). Swiss Tables and absl::Hash (2018) [https://abseil.io/blog/20180927-swisstables](https://abseil.io/blog/20180927-swisstables)

[18] Fabian Giesen. Triangular numbers mod 2^n (2015) [https://fgiesen.wordpress.com/2015/02/22/triangular-numbers-mod-2n/](https://fgiesen.wordpress.com/2015/02/22/triangular-numbers-mod-2n/)

[19] oCERT. oCERT-2011-003: multiple implementations denial-of-service via hash algorithm collision (2011) [https://www.ocert.org/advisories/ocert-2011-003.html](https://www.ocert.org/advisories/ocert-2011-003.html)

[20] Alexander Klink & Julian Wälde. 28C3: Effective Denial of Service attacks against web application platforms (2011) [https://events.ccc.de/congress/2011/Fahrplan/events/4680.en.html](https://events.ccc.de/congress/2011/Fahrplan/events/4680.en.html)

[21] rust-lang/rust. Issue #36481: Exposure of HashMap iteration order allows for O(n²) blowup (2016) [https://github.com/rust-lang/rust/issues/36481](https://github.com/rust-lang/rust/issues/36481)

[22] Hrvoje (More Stina Blog). The stable HashMap trap (2022) [https://morestina.net/1843/the-stable-hashmap-trap](https://morestina.net/1843/the-stable-hashmap-trap)

[23] RustSec Advisory Database. RUSTSEC-2024-0402: hashbrown: Borsh serialization of HashMap is non-canonical (GHSA-wwq9-3cpr-mm53) (2024) [https://rustsec.org/advisories/RUSTSEC-2024-0402.html](https://rustsec.org/advisories/RUSTSEC-2024-0402.html)

[24] RustSec Advisory Database. RUSTSEC-2026-0234: rkyv: Insufficient archive validation can cause out-of-bounds reads in archives containing hash tables (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0234.html](https://rustsec.org/advisories/RUSTSEC-2026-0234.html)

[25] RustSec Advisory Database. RUSTSEC-2025-0057: fxhash - no longer maintained (2025) [https://rustsec.org/advisories/RUSTSEC-2025-0057.html](https://rustsec.org/advisories/RUSTSEC-2025-0057.html)

[26] Orson Peters. foldhash: A fast, non-cryptographic, minimally DoS-resistant hashing algorithm (2025) [https://github.com/orlp/foldhash](https://github.com/orlp/foldhash)

[27] Tom Kaitchuck. aHash: Hardware AES-accelerated non-cryptographic hashing algorithm (2025) [https://github.com/tkaitchuck/aHash](https://github.com/tkaitchuck/aHash)

[28] The Rust Project Developers. rustc-hash: Custom hash algorithm used by rustc (2025) [https://github.com/rust-lang/rustc-hash](https://github.com/rust-lang/rustc-hash)

---

上一篇：[RS-05｜类型与容器｜Vec、String、slice、str 的内存长相与增长策略](./05-vec-string-slice-memory.md) · [目录](./README.md) · 下一篇：[RS-07｜类型与容器｜trait、coherence 与孤儿规则](./07-trait-coherence-orphan.md)
