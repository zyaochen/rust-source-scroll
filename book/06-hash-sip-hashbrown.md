# RS-06｜类型与容器｜HashMap：SipHash、hashbrown 与 RawTable

> **一句话**：Rust 将标准库哈希表拆成密码学级随机哈希与 SIMD 开放寻址两层防线——默认以每表递增的 128 位操作系统随机种子驱动 SipHash-1-3 阻断 HashDoS，底层自 Rust 1.36 起交由源自 Google SwissTable 的 `hashbrown`（Rust 1.91.1 锁定 `0.15.5`）承载，用单指针双向布局、1 B 控制字节、87.5% 负载因子与 50% 墓碑原地重整兼顾缓存局部性与零分配空表。
>
> 🎯 **这篇文档解决什么问题**：
> - 把 `HashMap` 的默认哈希器换成 `FxHashMap` 给微基准提速后，1,000 万条 `u64` 的 `bincode` 反序列化反倒从 1.11 s 拖慢到 5.21 s（慢 4.7×），数据量扩到 8,000 万条时飙到 219 s；
> - 线上服务仅对 `HashMap` 做序列化落盘或节点间状态摘要，单元测试全绿，多节点灰度却因迭代顺序不一致引发非规范编码甚至共识分叉；
> - 预分配 `HashMap::with_capacity(10_000)` 实际分配了 16,384 个桶（272.0 KiB），高频增删稳态仅 20,000 条记录的缓存表却每隔数秒周期性抖动触发原地重哈希；
> - 面向公网解析 HTTP 或 JSON 键的服务换用非随机哈希器，单次请求传入 10,000 个同桶碰撞键即触发约 5,000 万次键相等比对，将亚毫秒查询放大近 5,000 倍。
>
> 使用方式：第 1 章剖析 `Hash`/`Hasher`/`BuildHasher` 契约、SipHash-1-3 压缩轮与 `RandomState` 播种链；第 2 章解剖 `hashbrown 0.15.5` `RawTable` 双向内存布局、`Tag` 位编码与跨架构 SIMD；第 3 章拆解三角数探测、墓碑回收与 50% 原地重整；第 4 章对比四大主流哈希器并给出选型决策树；第 5 章复盘 28C3 HashDoS、`rust#36481` / `FxHashSet` 退化、`RUSTSEC-2024-0402` 与 `RUSTSEC-2026-0234`。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **默认防御以 `RandomState` 递进播种加 SipHash-1-3 守住公网边界**：`library/core/src/hash/sip.rs` 与 `library/std/src/hash/random.rs`（Rust 1.91.1）默认使用 SipHash-1-3（Rust 1.13 经 PR `#33940` 自 SipHash-2-4 切入，8 B 键压缩轮从 8 轮降到 5 轮、ARX 操作从 112 次降至 70 次，省 37.5%） [[3]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/sip.rs)[[4]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/hash/random.rs)[[12]](https://blog.rust-lang.org/2016/11/10/Rust-1.13/)[[13]](https://github.com/rust-lang/rust/pull/33940)。每个线程首次建表经 Linux 三级非阻塞降级（`GRND_INSECURE` → `GRND_NONBLOCK` → `/dev/urandom`）取 16 B 熵并缓存于 TLS，后续建表执行 `k0.wrapping_add(1)` 消除跨表同序风险 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/random/linux.rs)[[23]](https://github.com/rust-lang/rust/issues/36481)。
- **`hashbrown` 自 Rust 1.36 接管标准库底层，Rust 1.91.1 锁定 `0.15.5`**：PR `#58623` 在 Rust 1.36 用 SwissTable 端口 `hashbrown` 替换旧 Robin Hood 表 [[14]](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)[[15]](https://github.com/rust-lang/rust/pull/58623)[[19]](https://abseil.io/blog/20180927-swisstables)（需区分版本史：Rust 1.76 仅将 `DefaultHasher` 与 `RandomState` 稳定导出至 `std::hash` 顶层，并非替换底层表实现 [[16]](https://blog.rust-lang.org/2024/02/08/Rust-1.76.0/)）。`RawTableInner` 仅 32 B，叠 16 B `RandomState` 使空表栈占 48 B、堆占 0 B；16,384 桶 `(u64, u64)` 仅需 278,544 B（272.0 KiB），较每槽 8 B 哈希元数据的旧表省 29.2% [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)。
- **1 B `Tag` 搭配跨架构 SIMD 把 99.2% 键比对挡在数据槽之外**：`Tag(u8)` 最高位区分满槽（`0`）与特殊槽（`EMPTY = 0xFF`、`DELETED = 0x80`），低 7 位存哈希高 7 位 `h2` 过滤掉 127/128 = 99.2% 无关键 [[8]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/tag.rs)。x86_64 SSE2 每次并行匹配 16 B（`__m128i`），AArch64 NEON 选 8 B（`uint8x8_t`）避开高成本掩码提取 [[9]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/group/sse2.rs)[[10]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/group/neon.rs)。`calc/06.py` 对 65,536 桶表模拟显示，87.5% 满载时命中查找均值仅 1.081 组、`h2` 假阳性仅 0.0214 次/查。
- **三角数探测、窗口墓碑判定与 50% 原地重整构成开放寻址闭环**：`ProbeSeq` 按 $`k(k+1)/2 \cdot W \bmod 2^m`$ 访问每组恰好一次 [[20]](https://fgiesen.wordpress.com/2015/02/22/triangular-numbers-mod-2n/)；`erase` 仅在前后连续满/删段跨满 `Group::WIDTH` 时写墓碑；`growth_left` 耗尽且存活项不超过有效容量 50% 时执行 `rehash_in_place` 零分配清墓碑并挂 Drop guard 防 panic 泄漏 [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)。Rust 1.86 同步稳定了 `HashMap::get_disjoint_mut` [[17]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。
- **无随机哈希与依赖迭代序是线上两类高发陷阱**：独立 `hashbrown 0.15` 私有化 `RawTable` 改推 `HashTable` 并换默认 `foldhash`，但 `0.15.0` 的 `borsh` 特性因按迭代序编码触发非规范序列化漏洞 `RUSTSEC-2024-0402` 并被撤回 [[11]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/CHANGELOG.md)[[25]](https://rustsec.org/advisories/RUSTSEC-2024-0402.html)[[28]](https://github.com/orlp/foldhash)；无随机 `FxHashSet` 按源表迭代序反序列化会在目标表扩容阶段制造前缀饱和，10M–80M 规模耗时从 5 s 飙至 219 s [[24]](https://morestina.net/1843/the-stable-hashmap-trap)。

沿着「结构、时序、成本、演进」四维，本篇落在容器映射层：拆解 `Hash`/`SipHasher13`/`RandomState` 与 `hashbrown 0.15.5` `RawTable` 的内存结构与状态时序，用 `calc/06.py` 复算 ARX 轮数、堆分配字节、不同负载探测分布与同序重插放大倍数，并串联 Rust 1.0 至 1.91.1 的版本演进（阅读地图对照《Rust 语言圣经》[[1]](https://github.com/sunface/rust-course) 与标准库文档 [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/collections/hash/map.rs)，实现细节全部回源 Rust 1.91.1 与 `hashbrown 0.15.5` 源码核实）。边界：`Vec`/`String` 连续内存布局归 [RS-05](./05-vec-string-slice-memory.md)，`Drop` 展开与析构守卫归 [RS-03](./03-drop-raii-destructors.md)，多线程共享 `Mutex<HashMap>` 并发争用归 [RS-13](./13-send-sync-mutex-channel.md)，`thread_local!` 内部机制归 [RS-16](./16-thread-tls-localkey.md)，Go 1.24+ SwissTable 运行时对照见 [GS-06](https://zyaochen.github.io/go-source-scroll/06-map-swisstable/)。

![Rust HashMap 四代演进：从 SipHash-2-4 到 hashbrown](assets/06-hash-sip-hashbrown/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为什么 `HashMap` 每次遍历顺序不同，SipHash 对 `u64` 键慢在哪 | `Hash`/`Hasher`/`BuildHasher`、SipHash-1-3 ARX、`RandomState` TLS 递进与 Linux 三级取熵 | `rustc`、`cargo bench` |
| 第 2 章 | `with_capacity(n)` 为何多分配桶，空表占多少字节，SIMD 在 ARM 上宽多少 | `RawTableInner` 32 B、单指针双向布局、`Tag(u8)` 高 7 位 `h2`、SSE2 16 B vs NEON 8 B | `-Zprint-type-sizes`、`size_of` |
| 第 3 章 | 删除元素为何不立刻还容量，高频增删表为何周期性毛刺 | 三角数探测 `ProbeSeq`、`erase` 窗口墓碑判定、50% 阈值 `rehash_in_place` | `perf`、`cargo flamegraph` |
| 第 4 章 | `SipHash`、`foldhash`、`aHash`、`rustc-hash` 怎么选，何时改用 `BTreeMap` | 算法结构、`BuildHasher` 体积、硬件 `+aes` 门槛、DoS 防护域与决策树 | `cargo tree`、`cargo audit` |
| 第 5 章 | 历史与近年有哪些真实的 HashDoS、迭代序与哈希表校验事故 | 28C3/oCERT-2011-003、`rust#36481` & More Stina、`RUSTSEC-2024-0402`、`RUSTSEC-2026-0234` | `cargo audit`、`clippy` |
| 第 6 章 | 值班与 CI 如何拦截非随机哈希外泄、迭代序依赖与墓碑抖动 | 12 项静态门禁、依赖审计、基准复算与线上火焰图核查 | `rg`、`clippy`、`perf` |

---

## 第 1 章 · `Hash`、`Hasher` 与 `BuildHasher`：契约、前缀自由与 `RandomState` 播种链

Rust 没有把「键怎么序列化成字节流」和「字节流怎么压缩成 64 位整数」耦合在同一个方法里，而是拆成三个正交 trait：键类型实现 `Hash`，算法状态实现 `Hasher`，状态工厂实现 `BuildHasher`。这一拆分让任意键类型无需重编译就能无缝替换底层哈希算法。

### 1.1 三层 trait 抽象、`Borrow<Q>` 零分配查询与前缀自由契约

`library/core/src/hash/mod.rs`（Rust 1.91.1）定义了三层职责边界 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/mod.rs)：

- **`Hash`**：描述「一个类型把哪些字段以何种顺序喂给哈希器」，唯一必需方法是 `fn hash<H: Hasher>(&self, state: &mut H)`。`#[derive(Hash)]` 按字段声明顺序依次转发。
- **`Hasher`**：维护流式状态，要求实现 `write(&mut self, bytes: &[u8])` 与 `finish(&self) -> u64`（注意 `finish` 取 `&self` 且不重置内部状态），并默认把 `write_u8`..`write_u128` 转发为 `i.to_ne_bytes()` 送入 `write`。
- **`BuildHasher`**：随 `HashMap<K, V, S>` 一起持有（默认泛型 `S = RandomState`），每次哈希键时调用 `build_hasher(&self) -> Self::Hasher` 产出带有该表独立种子的临时 `Hasher` 实例。

这套抽象维系两条容易被手写实现踩破的语义契约：

1. **相等蕴含同哈希与 `Borrow<Q>` 一致性**：标准库文档反复强调逻辑不变量 `k1 == k2 -> hash(k1) == hash(k2)` [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/collections/hash/map.rs)。查询接口签名 `pub fn get<Q: ?Sized>(&self, k: &Q) -> Option<&V> where K: Borrow<Q>, Q: Hash + Eq` 允许 `HashMap<String, V>` 直接接收 `&str` 查表而零堆分配，前提是 `K` 与 `Q` 的 `Hash` 和 `Eq` 产出严格等价。若通过 `Cell`/`RefCell` 等内部可变性在键入表后改动参与 `Hash` 或 `Eq` 的字段，会破坏查找路径；Rust 明确将其界定为逻辑错误，表可能出现查不到、重复键或死循环，但底层 `unsafe` 代码不依赖该不变量维系内存安全，因此不会触发未定义行为（UB） [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/mod.rs)。
2. **前缀自由（Prefix-Freedom）分隔符**：如果 `Hash` 直接把变长切片字节串联喂给 `Hasher`，元组 `("ab", "c")` 与 `("a", "bc")` 会产生完全相同的字节流 `"abc"`，造成人为碰撞。Rust 1.91.1 在 `Hasher::write_str`（Nightly `#96762` 追踪，标准库内部已启用）中利用 UTF-8 编码中绝不出现字节 `0xFF` 的性质，在写入 `s.as_bytes()` 后追加 1 字节 `0xFF` 作为域分隔符；对通用切片 `[T]` 则写入长度前缀 `write_length_prefix(self.len())`，从而确保 `([1, 2, 3], [4, 5])` 与 `([1, 2], [3, 4, 5])` 喂入不同的事件序列 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/mod.rs)。

```rust
// library/core/src/hash/sip.rs (Rust 1.91.1 节选)
#[inline]
fn write_str(&mut self, s: &str) {
    // 0xFF 永不出现在合法 UTF-8 字节流中，追加单字节即保证前缀自由
    self.write(s.as_bytes());
    self.write_u8(0xFF);
}
```

### 1.2 SipHash-1-3 的 ARX 压缩轮与整数写入代价

Rust 1.0 起用 SipHash 抵御 2011 年 28C3 披露的哈希碰撞拒绝服务攻击（HashDoS）。SipHash 由 Jean-Philippe Aumasson 与 Daniel J. Bernstein 于 INDOCRYPT 2012 提出，是一族针对短消息优化的伪随机函数（PRF），以 128 位密钥处理 8 B 分块，在 AMD FX-8150 上带新密钥处理 16 B 输入仅需 140 个时钟周期 [[18]](https://eprint.iacr.org/2012/351)。

Rust 1.0 至 1.12 默认采用保守的 SipHash-2-4（每块 2 压缩轮、终结 4 轮）。2016 年 5 月 PR `#33940` 引用 Aumasson 的评估（认为更少轮数的 SipHash-1-3 对哈希表场景已足够安全），随 Rust 1.13（2016 年 11 月）将 `HashMap` 默认算法切换为 SipHash-1-3，同时废弃直接暴露算法版本的 `SipHasher`，统一收敛到不透明的 `DefaultHasher` [[12]](https://blog.rust-lang.org/2016/11/10/Rust-1.13/)[[13]](https://github.com/rust-lang/rust/pull/33940)。

在 Rust 1.91.1 的 `library/core/src/hash/sip.rs` 中，SipHash 内部状态与压缩宏设计藏着两处极精巧的编译器工程细节 [[3]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/sip.rs)：

```rust
// library/core/src/hash/sip.rs (Rust 1.91.1 节选)
#[derive(Debug, Clone, Copy)]
#[repr(C)]
struct State {
    // 算法中 (v0, v2) 与 (v1, v3) 成对参与运算；按此顺序排布便于 LLVM 自动生成 SIMD
    v0: u64,
    v2: u64,
    v1: u64,
    v3: u64,
}

const fn reset(&mut self) {
    self.length = 0;
    self.state.v0 = self.k0 ^ 0x736f6d6570736575; // ASCII "somepseu"
    self.state.v1 = self.k1 ^ 0x646f72616e646f6d; // ASCII "dorandom"
    self.state.v2 = self.k0 ^ 0x6c7967656e657261; // ASCII "lygenera"
    self.state.v3 = self.k1 ^ 0x7465646279746573; // ASCII "tedbytes"
    self.ntail = 0;
}
```

每轮 `compress!` 对 4 个 64 位状态字执行 4 次 `wrapping_add`、4 次 `^` 异或与 6 次 `rotate_left`（旋转常数分别为 13、16、32、17、21、32），合计恰好 14 次 ARX（Add-Rotate-XOR）算术操作。对长度为 $`L`$ 字节的输入，源码先按 8 B 步进吸收前 $`\lfloor L / 8 \rfloor`$ 块，再在 `finish()` 中把长度低 8 位与剩余尾字节拼成 `b = ((length as u64 & 0xff) << 56) | tail` 执行最后一次 `c_rounds`，随后 `v2 ^= 0xff` 执行 `d_rounds`，最终异或四个状态字输出 64 位哈希。因此总轮数公式为：

$$
R(L; c, d) = \left(\left\lfloor \frac{L}{8} \right\rfloor + 1\right) \cdot c + d, \qquad \text{ARX} = 14 \cdot R(L; c, d)
$$

由 `calc/06.py` 精确复算不同键长下 SipHash-1-3 与 SipHash-2-4 的计算量：

| 键类型与输入形态 | 有效字节数 $`L`$ | 8 B 分块数 | SipHash-1-3 轮数 | SipHash-1-3 ARX | SipHash-2-4 轮数 | SipHash-2-4 ARX | 节省比率 |
|---|---:|---:|---:|---:|---:|---:|---:|
| `u32`（4 B） | 4 | 1 | 4 | 56 | 6 | 84 | 33.3% |
| 7 B `&str`（补 `0xFF`） | 8 | 2 | 5 | 70 | 8 | 112 | 37.5% |
| `u64`（8 B） | 8 | 2 | 5 | 70 | 8 | 112 | 37.5% |
| 16 B `&str`（补 `0xFF`） | 17 | 3 | 6 | 84 | 10 | 140 | 40.0% |
| 32 B 标识符 | 32 | 5 | 8 | 112 | 14 | 196 | 42.9% |
| 64 B 路径键 | 64 | 9 | 12 | 168 | 22 | 308 | 45.5% |
| 256 B URL | 256 | 33 | 36 | 504 | 70 | 980 | 48.6% |

这张表同时揭示了两处不易察觉的成本细节。其一，7 B 字符串因 `write_str` 追加 1 字节 `0xFF` 凑满 8 B，分块数从 1 块跨入 2 块，总轮数从 4 轮跳升至 5 轮（70 次 ARX）；16 B 字符串补 `0xFF` 后变 17 B，跨入 3 块需 6 轮（84 次 ARX）。其二，`library/core/src/hash/sip.rs` 第 247–253 行的源码注释直言：`SipHasher13` 与 `DefaultHasher` 有意未覆写 `write_u64`/`write_u32` 等整数快速路径（参考 `#69152`，因额外内联特化会拖慢部分工程的编译速度） [[3]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/sip.rs)。这意味着哈希一个 `u64` 仍要走字节切片与尾缓冲 `tail` 分支并跑完 5 轮 70 次 ARX，这就是 `HashMap<u64, V>` 在纯整型微基准中明显慢于只需几条乘法指令的 `FxHash` 与 `foldhash` 的直接根源。

![SipHash-1-3 状态字布局与 8 B 分块压缩流](assets/06-hash-sip-hashbrown/fig-03.svg)

### 1.3 `RandomState` 线程局部缓存、每表递增与操作系统熵源降级

`SipHasher13` 需要 128 位密钥 `(k0, k1)` 才具备抗碰撞能力，而这组密钥由 `library/std/src/hash/random.rs` 中的 `RandomState`（仅 16 B：`k0: u64, k1: u64`）供给 [[4]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/hash/random.rs)。其初始化路径凝结了两次历史性能与安全补丁：

```rust
// library/std/src/hash/random.rs (Rust 1.91.1 节选)
pub struct RandomState {
    k0: u64,
    k1: u64,
}
impl RandomState {
    pub fn new() -> RandomState {
        thread_local!(static KEYS: Cell<(u64, u64)> = {
            Cell::new(hashmap_random_keys())
        });
        KEYS.with(|keys| {
            let (k0, k1) = keys.get();
            keys.set((k0.wrapping_add(1), k1));
            RandomState { k0, k1 }
        })
    }
}
```

第一处补丁回应 `#31356`：早期版本每次 `HashMap::new()` 都向线程局部 RNG 索取随机数并定期触发系统调用重播种，高频创建小表时造成显著延迟抖动，故改为每个线程首次调用时向操作系统取 16 B 熵并永久缓存在 `thread_local!` 的 `Cell<(u64, u64)>` 中（后续建表零系统调用、零原子指令）。第二处补丁回应 2016 年的 `#36481`：如果同线程建出的所有 `HashMap` 共享同一对 `(k0, k1)`，它们将拥有相同的哈希桶排列与迭代顺序，两张表直接 `extend` 合并会出现百倍性能放大，暴露迭代序后攻击者仅需两轮请求即可发起类 HashDoS 攻击 [[23]](https://github.com/rust-lang/rust/issues/36481)。于是 `RandomState::new()` 每次取出种子后把 `k0` 做 `wrapping_add(1)`，使同一进程内每张新表都拥有不同的迭代顺序。

底层向操作系统取熵的 `hashmap_random_keys()` 同样针对启动期死锁做了精细降级。在 Rust 1.91.1 的 `library/std/src/sys/random/linux.rs` 中，密码学随机读取会阻塞等待内核 CPRNG 熵池就绪，但 `HashMap` 可能在系统极早期启动（例如 `init` 或容器入口）就被构造，阻塞取熵会引发引导死锁；因此 Linux 路径严格执行三级非阻塞降级 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/random/linux.rs)：

1. 优先调用 `getrandom(buf, 16, GRND_INSECURE)`（Linux 5.6+ 支持，熵池未就绪时立即返回当前最优伪随机字节而不阻塞）；
2. 若内核返回 `EINVAL`（旧于 5.6），原子关闭 `GRND_INSECURE_AVAILABLE` 标志并降级尝试 `getrandom(buf, 16, GRND_NONBLOCK)`；
3. 若返回 `EAGAIN`（熵池尚未就绪）或 `ENOSYS`/`EPERM`（旧内核或 `seccomp` 拦截系统调用），经 `OnceLock<File>` 懒打开 `/dev/urandom` 读取 16 B。

而在苹果生态与多数 BSD 平台，标准库走 `arc4random_buf` 等用户态非阻塞接口。需要特别留意一处目标平台边界：在 `wasm32-unknown-unknown` 上不存在主机随机源，`library/std/src/sys/random/unsupported.rs` 只得把栈变量地址 `&stack` 与堆分配地址 `Box::new(0u8)` 转成 `(k1, k2)` 返回，源码注释直白提醒该路径不具备密码学强度。因此在裸 Wasm 目标上处理不可信键时，无法指望标准库默认种子自动提供 HashDoS 防护。

![RandomState 播种降级与 SipHash-1-3 路径](assets/06-hash-sip-hashbrown/fig-02.svg)

---

## 第 2 章 · `hashbrown` 与 `RawTable` 内存剖面：反向数据槽、控制字节与零分配空表

计算完 64 位哈希只是前半程；真正决定 `HashMap` 内存密度与 L1/L2 缓存命中率的，是哈希值落地到堆内存的物理布局。Rust 在 1.36 完成的那次底层大换血，把标准库带入了硬件 SIMD 时代。

### 2.1 从 Robin Hood 8 B 哈希槽到 `hashbrown 0.15.5` 单字节 `Tag`

Rust 1.0 至 1.35 的标准库 `HashMap` 采用基于 Robin Hood 思想的线性探测开放寻址表：每个桶除了存放 `(K, V)`，还额外保存完整的 8 B `u64` 哈希值（以 `0` 表示空槽），单次查找只能逐槽顺序比对。这带来两项硬伤：对 `(u64, u64)` 这类小键值，每槽 8 B 哈希元数据占据整整 33.3% 桶体积；高负载下线性探测步长逐个扫过数据槽，容易把尚未匹配的冷 `(K, V)` 也拉进 L1 缓存行。

2018 年 9 月 Google 在 Abseil 公开了 C++ 版 SwissTable（`absl::flat_hash_map`） [[19]](https://abseil.io/blog/20180927-swisstables)，Amanieu d'Antras 随即将算法移植为 Rust crate `hashbrown`。2019 年 4 月合并的 PR `#58623` 以内部依赖形式将 `hashbrown` 接入 `libstd`，并在 Rust 1.36（2019 年 7 月 4 日）正式替换 `std::collections::HashMap` 底层实现——对外公开 API 保持不变，同时刻意保留 SipHash-1-3 作为 `std` 默认哈希器，与独立 `hashbrown` crate 的快速默认哈希区分开 [[14]](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)[[15]](https://github.com/rust-lang/rust/pull/58623)。

此处顺手澄清社区常被混淆的版本时间线：Rust 1.36 即已由 `hashbrown` 全面接管标准库 `HashMap` 与 `HashSet`；而 Rust 1.76（2024 年 2 月）并未替换表实现，只是将原本藏在 `std::collections::hash_map` 下的 `DefaultHasher` 与 `RandomState` 稳定重导出至 `std::hash` 顶层模块 [[16]](https://blog.rust-lang.org/2024/02/08/Rust-1.76.0/)。在 Rust 1.91.1 源码树的 `library/std/Cargo.toml` 与 `library/Cargo.lock` 中，`std` 启用 `rustc-dep-of-std` 特性并精确锁定 `hashbrown 0.15.5` [[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/collections/hash/map.rs)。

值得关注独立 `hashbrown` crate 在 `0.15.0`（2024 年 10 月）完成的接口收敛：维护者移除了原本直接暴露裸指针不变量的公开 `raw` 特性与 `RawTable` 公开接口，将 `RawEntry` 移至弃用特性，全面引导外部调用方迁往安全且无须重复单态化的 `HashTable` API，并将独立 crate 默认哈希器从 `aHash` 换为 `foldhash` [[11]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/CHANGELOG.md)[[28]](https://github.com/orlp/foldhash)。在 `hashbrown` 内部，`RawTable<T, A>` 仍是整个表引擎的基石，其中与元素类型无关的非泛型状态拆出为 `RawTableInner`，避免对不同 `(K, V)` 组合重复生成扩容与探测机器码 [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)：

```rust
// hashbrown v0.15.5 src/raw/mod.rs 节选
pub struct RawTable<T, A: Allocator = Global> {
    table: RawTableInner,
    alloc: A,
    marker: PhantomData<T>,
}

struct RawTableInner {
    bucket_mask: usize, // 桶总数减 1（buckets 必为 2 的幂；空表为 0）
    // [Padding], T_{n-1}, ..., T_1, T_0 | C_0, C_1, ..., C_{n-1}, C_0..C_{W-1}
    //                                     ^ ctrl 指向此处
    ctrl: NonNull<u8>,
    growth_left: usize, // 触发重哈希/扩容前还可消耗的 EMPTY 槽数量
    items: usize,       // 当前存活元素个数（len()）
}
```

在 64 位平台上，`RawTableInner` 恰好占 4 个机器字（32 B），叠加上层 `RandomState` 的 16 B，一张 `std::collections::HashMap<K, V>` 栈上总计占 48 B（若自定义无状态零大小 `BuildHasher`，如 `FxBuildHasher`，栈体积仅 32 B）。调用 `HashMap::new()` 时，`bucket_mask = 0`、`growth_left = 0`、`items = 0`，`ctrl` 直接指向对齐的静态常量数组 `Group::static_empty()`（全为 `Tag::EMPTY`），在首次插入前完全零堆分配，且 `get()` 对空表也能无分支读取静态空组立即返回 `None` [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)[[9]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/group/sse2.rs)。

### 2.2 单指针双向寻址布局、尾部镜像与分配几何复算

`hashbrown` 最富巧思的布局决定是把整张表塞进单次堆分配，并让唯一指针 `ctrl` 站在数据数组与控制字节数组的交界点上：

- **控制字节向右正偏移**：第 $`i`$ 个桶的 1 B 控制标签位于 `ctrl.add(i)`；
- **数据槽向左负偏移**：第 $`i`$ 个桶的 `(K, V)` 位于 `ctrl.cast::<T>().sub(i + 1)`；
- **尾部镜像组（Replica Group）**：控制字节数组总长并非 `buckets`，而是 `buckets + Group::WIDTH`。每次调用 `set_ctrl(index, tag)` 都会用无分支位运算把前 `Group::WIDTH` 个控制字节同步镜像到末尾 `buckets..buckets + Group::WIDTH`。当探测位置恰好落在表尾（例如 `pos = buckets - 1`）时，SIMD `Group::load(ctrl(pos))` 可以直接无对齐越尾连续读满整组 `Group::WIDTH` 字节，无需拆分两次读取或插入边界回绕判断 [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)。

为何把数据区逆序排在 `ctrl` 左侧，而不是像直觉那样先放控制字节再放数据？因为 `ctrl` 只需要满足 `ctrl_align = max(align_of::<T>(), Group::WIDTH)` 对齐，就能同时让 `ctrl` 指向控制字节首地址、并让紧贴左侧的 `T_0` 天然满足 `align_of::<T>()` 对齐，彻底省去在 `RawTableInner` 里再存一个 `data` 指针（立省 8 B 栈头），同时单块分配把堆分配器往返压到 1 次。

![RawTable 单指针双向内存布局与控制字节镜像](assets/06-hash-sip-hashbrown/fig-04.svg)

`src/raw/mod.rs` 中的 `TableLayout::calculate_layout_for` 精确给出整块分配的偏移与字节数：

$$
\text{ctrl\_align} = \max(\text{align}(T),\ W), \quad \text{ctrl\_offset} = \left\lceil \frac{\text{size}(T) \cdot B}{\text{ctrl\_align}} \right\rceil \cdot \text{ctrl\_align}, \quad \text{total} = \text{ctrl\_offset} + B + W
$$

其中 $`B`$ 为 2 的幂桶数，$`W = \text{Group::WIDTH}`$。负载因子规则同样写死在 `capacity_to_buckets` 与 `bucket_mask_to_capacity` 中：对 $`B \ge 16`$ 的常规表，最大有效负载为 7/8（87.5%），即 `effective_capacity = (B / 8) * 7`，强制留出至少 12.5% 空槽；对 4 桶与 8 桶小表，强制保留 1 个空槽（有效容量 3 与 7）。此外，`hashbrown 0.15.3`（PR `#615`）修复了极小元素（如 `HashSet<u8>`，元素仅 1 B）在 x86_64 16 B 对齐下的填充浪费：旧版 4 桶分配 36 B 仅存 3 项（12.0 B/项），8 桶分配 40 B 仅存 7 项（5.7 B/项），而直接跳过 4/8 桶起步取 16 桶分配 48 B 可存 14 项（压至 3.4 B/项） [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)[[11]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/CHANGELOG.md)。

按 `calc/06.py` 精确复算 x86_64 SSE2（$`W = 16`$）下不同类型与请求容量的分配几何：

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

这解释了线上常见疑惑：调用 `HashMap::with_capacity(65_536)` 并不会只开 65,536 个桶，因为 `65,536 * 8 / 7 = 74,898` 向上取 2 的幂会落到 131,072 桶（有效容量 114,688，堆占 2,228,240 B）；若实际只存 57,000 条以内，传 `57_344` 就能压在 65,536 桶内省下一半内存。与 Rust 1.35 及之前每桶额外存 8 B 哈希的 Robin Hood 表相比，16,384 桶 `(u64, u64)` 从 393,216 B（384.0 KiB）压至 278,544 B（272.0 KiB），单表净省 114,672 B（29.2%）。

### 2.3 `Tag` 8 位编码与三平台 SIMD 并行匹配架构

`hashbrown v0.15.5` 在 `src/control/tag.rs` 中将单字节控制位封装为 `#[repr(transparent)] struct Tag(u8)`，把所有状态编码压缩进最高位与最低位 [[8]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/tag.rs)：

- **`Tag::EMPTY = 0b1111_1111`（`0xFF`）**：从未占用或已安全清零的空槽，最高位为 `1`、最低位为 `1`；
- **`Tag::DELETED = 0b1000_0000`（`0x80`）**：墓碑槽，最高位为 `1`、最低位为 `0`；
- **`Tag::full(hash) = 0b0xxx_xxxx`（`0x00..=0x7F`）**：有效满槽，最高位为 `0`，低 7 位存放 `h2` 哈希指纹。

这个编码有两个关键设计点。第一，判定「是否为特殊槽（空或墓碑）」只需看最高符号位（`tag.0 & 0x80 != 0`），在有符号 8 位 SIMD 语义里正好等价于 `< 0`；判定一个特殊槽是不是 `EMPTY` 只需测最低位 `tag.0 & 0x01 != 0`。第二，也是 `hashbrown` 与 Abseil C++ SwissTable 的重要差异：Abseil 取哈希低 7 位作 `H2`、右移 7 位作 `H1`，而 `hashbrown` 用 `h1(hash) = hash as usize`（直接取低位定桶）并截取 **高 7 位** 作 `h2`（32 位平台为防 `FxHash` 等 `usize` 哈希高 32 位全零，源码以 `MIN_HASH_LEN = min(size_of::<usize>(), 8)` 移位 `MIN_HASH_LEN * 8 - 7` 取高 7 位） [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)[[8]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/tag.rs)。这样既免去热路径上额外的 `h1` 右移指令，又能保证乘性非密码学哈希的最高位高熵落在 `h2` 里，让 7 位指纹精准拦下 127/128 = 99.2% 的不匹配桶，仅 1/128 ≈ 0.8% 的假阳性需要解引用数据区做 `K::eq`。

不同 CPU 架构对控制组的并行扫描宽度存在真实差异，并非所有平台都是 16 B 一组：

| 目标架构后端 | `Group::WIDTH` | 底层寄存器/类型 | `match_tag` 核心实现 | 假阳性特性与架构权衡 |
|---|---:|---|---|---|
| `x86` / `x86_64` SSE2 | 16 B | `__m128i` | `_mm_cmpeq_epi8` + `_mm_movemask_epi8` 产出 `u16` 位图 [[9]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/group/sse2.rs) | 精确零假阳性；`movemask` 单指令压缩 16 字节符号位 |
| `aarch64` NEON | 8 B | `uint8x8_t` | `vceq_u8` + `vget_lane_u64` 产出 `u64` 位图（步距 8 位） [[10]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/control/group/neon.rs) | 精确零假阳性；ARM64 无廉价 16 位 `movemask`，选 64 位寄存器直出掩码延迟更低 |
| `generic` SWAR 回退 | 8 B（64 位/`wasm32`）或 4 B（32 位） | `u64` / `u32` | Stanford 位运算 `haszero` 技巧 `(cmp - 0x01..01) & !cmp & 0x80..80` | 满槽匹配存在 < 1% 字节级假阳性（由后续 `Eq` 兜底），空槽匹配严格精确 |

![Tag 8 位编码与三架构 SIMD 并行匹配边界](assets/06-hash-sip-hashbrown/fig-05.svg)

---

## 第 3 章 · 查找、插入、删除与扩容：三角数探测、墓碑回收与原地 Rehash

把 16 个（或 8 个）控制字节并成一组扫完后，如果组内未命中且没有 `Tag::EMPTY`，探测如何步进、删除如何不截断探测链、墓碑堆满后怎样避免无谓扩容，决定了 `HashMap` 在高负载与高频增删下的尾延迟。

### 3.1 三角数二次探测与不同负载因子下的探测成本模拟

`hashbrown v0.15.5` 的探测序列 `ProbeSeq`（`src/raw/mod.rs` 第 76–94 行）放弃了易引发主聚集（primary clustering）的线性步进，转而使用按分组宽度缩放的三角数二次探测 [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)：

```rust
// hashbrown v0.15.5 src/raw/mod.rs 节选
struct ProbeSeq {
    pos: usize,    // 初始值 = h1(hash) & bucket_mask
    stride: usize, // 初始值 = 0
}
impl ProbeSeq {
    #[inline]
    fn move_next(&mut self, bucket_mask: usize) {
        self.stride += Group::WIDTH;
        self.pos += self.stride;
        self.pos &= bucket_mask;
    }
}
```

以第 0 步为起点 `pos_0`，第 $`k`$ 次跳转累计偏移 $`\Delta_k = \frac{k(k+1)}{2} \cdot W \bmod B`$（即依次跳过 0、1、2、3… 个完整分组）。之所以敢用二次步进而不担心漏访空桶，源自数论中的一个经典性质：当模数 $`M = 2^m`$ 为 2 的幂时，三角数序列 $`T_k = k(k+1)/2 \bmod 2^m`$ 在 $`k \in [0, 2^m - 1]`$ 上构成完全剩余系，保证精确访问每一个分组恰好一次而不重不漏 [[20]](https://fgiesen.wordpress.com/2015/02/22/triangular-numbers-mod-2n/)。

在插入或 `entry()` 路径上，`find_or_find_insert_slot_inner` 只跑一趟循环同时干两件事：每加载一组 `ctrl(probe_seq.pos)`，先对 `match_tag(tag_hash)` 返回的每个置位下标做真实键相等比较 `eq(index)`，命中即返回 `Ok(index)`；未命中则顺手记录遇到的第一个 `EMPTY` 或 `DELETED` 槽作候选 `insert_slot`，但绝不在仅看到 `DELETED` 时提前终止——只有当整组出现至少一个 `Tag::EMPTY`（`group.match_empty().any_bit_set()`），才能断定该键不可能存在于后续探测组，返回 `Err(insert_slot)` [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)。

借助 `calc/06.py` 在 65,536 桶、`Group::WIDTH = 16` 的真实三角数探测 SwissTable 模拟器上，分别对 16,000 次命中与 16,000 次未命中查询测量不同负载因子下的代价：

| 负载因子 $`\alpha`$ | 存活元素数 | 命中均值探测组数 | 未命中均值探测组数 | 命中均值 `h2` 假阳性 | 未命中均值 `h2` 假阳性 | 命中最大探测组数 |
|---:|---:|---:|---:|---:|---:|---:|
| 25.0% | 16,384 | 1.000 组 | 1.000 组 | 0.0009 次 | 0.0310 次 | 1 组 |
| 50.0% | 32,768 | 1.000 组 | 1.004 组 | 0.0042 次 | 0.0650 次 | 2 组 |
| 75.0% | 49,152 | 1.019 组 | 1.195 组 | 0.0119 次 | 0.1119 次 | 4 组 |
| 87.5%（上限） | 57,344 | 1.081 组 | 1.969 组 | 0.0214 次 | 0.2202 次 | 11 组 |

数据非常直观：即便逼近 87.5% 扩容门槛，90% 以上的命中查找仍在第 1 个 16 B 控制组（1 条 SSE2 加载、连数据槽都只读命中那 1 条）内结束，平均探测组数仅 1.081 组，额外误触数据槽做 `Eq` 的假阳性仅 0.0214 次/查；未命中查找则从 75.0% 时的 1.195 组陡增至 87.5% 时的 1.969 组（因为整组 16 槽全满的概率随 $`\alpha^{16}`$ 在高负载急剧上升，$`0.75^{16} = 1.0\%`$ 而 $`0.875^{16} = 11.8\%`$）。这正是 SwissTable 将最大负载卡在 7/8 = 87.5% 而不再往上压的量化理由。

### 3.2 删除时的相邻窗口墓碑判定与 `growth_left` 消耗机制

开放寻址表的经典难题是删除：直接把被删桶改写为 `Tag::EMPTY`，会让原本越过此处才落位到下一组的其他键在未来查找时提前撞上 `EMPTY` 而误判不存在；可若无脑全写成 `Tag::DELETED` 墓碑，表会被墓碑填塞导致未命中探测退化。

`hashbrown v0.15.5` 的 `RawTableInner::erase(index)`（`src/raw/mod.rs` 第 3095–3155 行）给出了一个极聪明的局部窗口判据 [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)：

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

逻辑十分严谨：分别以 `index - Group::WIDTH` 与 `index` 为起点加载前后两组 16 B 控制字节。`empty_before.leading_zeros()` 统计 `index` 左侧紧邻多少个非空槽，`empty_after.trailing_zeros()` 统计 `index` 及右侧紧邻多少个非空槽；只有当二者之和达到或超过 `Group::WIDTH`（说明存在某个包含 `index` 的连续 16 槽窗口完全没有 `EMPTY`，曾经可能有键被迫溢出到后续分组），才写下 `Tag::DELETED`（且不归还 `growth_left`）。否则任意包含 `index` 的分组本来就必然含至少一个 `EMPTY`，查找绝不可能越过此窗口，于是直接写回 `Tag::EMPTY` 并立即执行 `growth_left += 1` 恢复容量配额。顺带得出一个推论：桶数小于 `Group::WIDTH`（如 x86_64 上的 4 桶或 8 桶小表）的表中，`index_before == index`，永远不会产生任何墓碑。

### 3.3 `reserve_rehash_inner` 的 50% 分水岭、`rehash_in_place` 与 `get_disjoint_mut`

当新键插入到 `Tag::EMPTY` 槽时 `growth_left` 减 1；而复用已有 `Tag::DELETED` 墓碑槽不会消耗 `growth_left`。但在高频插入、延迟删除的滑动窗口缓存里，不断生成的新墓碑最终会把 `growth_left` 耗尽归零，触发 `reserve_rehash_inner` [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)。

此时表并没有盲目翻倍分配新堆内存，而是设下一道清晰的 50% 分水岭：

- **分支 A（`new_items <= full_capacity / 2`）：零分配原地重整 `rehash_in_place`**。说明超过一半的有效容量是被 `DELETED` 墓碑锁死的。源码先调 `prepare_rehash_in_place()`，借助单条 SIMD 指令（如 SSE2 符号位操作、NEON `vcltz_s8 | 0x80`）把全表所有控制字节原地批量翻转为 `EMPTY/DELETED → EMPTY`、`FULL → DELETED`（借 `DELETED` 标记「尚未重新归位的存活元素」）。随后遍历每个被标为 `DELETED` 的存活槽重新计算哈希并探位：若新旧槽落在同一未对齐组（`is_in_same_group`）则直接覆写回 `Tag::full(hash)` 免数据搬移；否则与目标槽交换直到整条置换环闭合并清掉全部墓碑，最后重置 `growth_left = full_capacity - items`。更细心的是，入口处挂了一个 RAII Drop `guard`：万一用户自定义 `Hash::hash` 在中途 panic，析构守卫会遍历剩余 `Tag::DELETED` 槽逐个调用元素 `drop` 并更新 `items`，防止内存泄漏或未初始化槽二次析构（与 [RS-03](./03-drop-raii-destructors.md) 的 panic 安全范式一脉相承）。
- **分支 B（`new_items > full_capacity / 2`）：翻倍扩容 `resize_inner`**。申请至少下一档 2 的幂桶数的新块，迁移全部元素后释放旧块，避免接近半满的表反复原地重整抖动。

![RawTable 桶槽三态与 50% 墓碑原地重整](assets/06-hash-sip-hashbrown/fig-06.svg)

在表上层 API 演进方面，Rust 1.86（2025 年 4 月）稳定了 `HashMap::get_disjoint_mut` [[17]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。此前想同时修改同一张表里两个不同键对应的值，要么拆成两次查找克隆键，要么自己写裸指针 `unsafe`（历史上多个生态 crate 因此漏判重复键酿成双 `&mut` UB，见 [RS-01](./01-ownership-borrow-nll.md)）。`get_disjoint_mut([&k1, &k2])` 在标准库内部做两两重复键检查并返回 `[Option<&mut V>; N]`，彻底消除这类手工绕行。

---

## 第 4 章 · Hasher 生态与性能算术：SipHash、foldhash、aHash 与 `rustc-hash` 横向对比

当火焰图证明热点确实卡在 SipHash 计算本身，替换 `HashMap<K, V, S>` 的第三个泛型参数 `S: BuildHasher` 是标准库留出的正式逃生舱。但每一次提速都在悄悄挪动安全与分布假设的边界。

### 4.1 四大主流哈希器的设计谱系与隐蔽前提

1. **`std::hash::RandomState`（SipHash-1-3）**：16 B 状态，零外部依赖，每表由线程局部种子递进隔离。对 8 B `u64` 执行 5 轮 70 次 ARX，对 256 B URL 执行 36 轮 504 次 ARX。唯一无需审查键来源即可直接上线公网的默认选项 [[3]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/sip.rs)[[6]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/collections/hash/map.rs)。
2. **`foldhash`（`hashbrown 0.15` 新默认）**：由 Orson Peters 设计，通过宽整数乘法折叠（128 位乘积高低位异或）混合输入，同时提供 `fast::RandomState` 与 `quality::RandomState` 两档配置，`BuildHasher` 占 16 B。作者在 README 首段明确界定其为「快速、非密码学、最小 DoS 抵抗（minimally DoS-resistant）」，明确提示若攻击者能长期观测程序行为并逆向内部随机状态，就不适合使用 `foldhash` [[28]](https://github.com/orlp/foldhash)。
3. **`aHash`**：曾是 `hashbrown 0.14` 及之前的默认哈希器，核心卖点是利用硬件 AES-NI（x86_64）与 ARMv8 Crypto AES 指令作为高雪崩混洗轮，长字符串吞吐极佳。但 `aHash` 有两项工程易漏点：其一，`BuildHasher` 本身占 32 B（是 `RandomState` 的 2 倍），大批量嵌套小 `HashMap` 会放大结构体体积；其二，除 `aarch64-apple-darwin` 等少数默认开启 AES 的目标外，标准 Linux x86_64 构建默认**不启用** `+aes` 目标特性，未加 `RUSTFLAGS="-C target-cpu=native"` 或 `-C target-feature=+aes` 时会静默退回纯软件乘法实现 [[29]](https://github.com/tkaitchuck/aHash)。
4. **`rustc-hash` v2（`FxHashMap`）**：源自 Firefox 并在 `rustc` 编译器内部高频使用的极速哈希。需要留意依赖治理：早期流行 crate `fxhash` 已于 2025 年 9 月被 `RUSTSEC-2025-0057` 标记为停止维护并建议迁移至官方维护的 `rustc-hash` [[27]](https://rustsec.org/advisories/RUSTSEC-2025-0057.html)。`rustc-hash` v2.x 已由 Orson Peters 重写底层算法，采用多项式哈希配单次位旋转，并对字节切片改用 wyhash 风格压缩，默认 `FxBuildHasher` 为 0 B 零大小且完全确定性（无随机种子） [[30]](https://github.com/rust-lang/rustc-hash)。它能把短整型哈希压到寥寥数条指令，却完全不防 HashDoS，且最容易触发下一章剖析的同序反序列化退化。

![四大 Rust Hasher 对照：算法、体积与防护域](assets/06-hash-sip-hashbrown/fig-07.svg)

### 4.2 成本算术、10M 反序列化反常实测与 Go SwissTable 对照

只看单次插入的微基准容易产生错觉：对 1,000 万个随机 `u64` 直接建表，`FxHashSet` 往往只比默认 `SipHash-1-3` 快几个百分点到数倍（因为表规模超过 L3 缓存后，瓶颈早已从哈希指令转移到 60–100 ns 一次的 DRAM 随机访存）。Hrvoje 在 2022 年 10 月公布的 1,000 万 `u64` 实测（`bincode` 序列化 + 反序列化）直接撕开了这一反直觉现象 [[24]](https://morestina.net/1843/the-stable-hashmap-trap)：

| 实测阶段（1,000 万随机 `u64`） | `std::collections::HashSet`（SipHash-1-3 + `RandomState`） | `rustc_hash::FxHashSet`（无随机稳定哈希） | 对比结论 |
|---|---:|---:|---|
| `collect()` 初次建表 | 1.44 s | 1.39 s | `FxHashSet` 仅快 3.5%（大表受限于 DRAM 访存） |
| `bincode::serialize()` 写出 | 0.07 s | 0.08 s | 基本持平（线性扫描桶数组） |
| `bincode::deserialize()` 还原 | 1.11 s | 5.21 s | `FxHashSet` 反慢 4.7×，随规模扩大趋近二次退化 |

换个视角对照兄弟生态：Go 在 Go 1.24 也全面切向 SwissTable（详见《Go 源码长卷》[GS-06](https://zyaochen.github.io/go-source-scroll/06-map-swisstable/)），但做了三处不同的系统级取舍——Go 将分组宽度固定为 8 槽并拆成可扩展目录（directory）支持增量分批扩容以压平单次 STW/写尖刺，同时由运行时统一管理 AES/wyhash 随机种子并强制在 `range` 迭代时再随机选起始槽，彻底阻断调用方依赖迭代序；Rust 坚持零运行时税，把表做成单块紧凑连续数组（无目录二级间接寻址、无 GC 写屏障），把「用安全默认还是受控极速哈希」的旋钮显式交给类型参数 `S`。

### 4.3 选型决策与 `BTreeMap` / `IndexMap` 边界

面对具体业务，顺着三个问题即可收口选型，不必靠直觉拍脑袋：

1. **键是否来自公网或不可信边界**（HTTP 头、Query/Form、外部 JSON/Protobuf、用户提交标签）：直接守住 `std::collections::HashMap`（SipHash-1-3 + `RandomState`），不换哈希器；若同时要求最坏情况严格确定且无扩容抖动，评估 `BTreeMap`（最坏 $`O(\log n)`$，彻底免疫哈希碰撞）。
2. **是否要求确定性遍历、规范编码或保序**：无论用哪种 `HashMap`，都不要把迭代顺序当成业务语义；需要按键有序或范围查询用 `BTreeMap`，需要保留插入顺序用 `IndexMap`，涉及共识摘要或签名序列化则在编码前显式按键排序。
3. **仅在完全受控的内网热点路径替换哈希器**：先用 `perf` 或 `cargo flamegraph` 确认 `SipHasher13::write`/`finish` 占去 ≥ 10% CPU；以短整型 ID 或编译器节点为主选 `rustc-hash` v2（并做好 `with_capacity_and_hasher` 预分配或开启 `rand` 特性），字符串或复合键通用吞吐选 `foldhash` 或确认开启 `+aes` 的 `aHash`。

![Rust 映射容器与 Hasher 选型三问决策树](assets/06-hash-sip-hashbrown/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：从 28C3 HashDoS 到稳定哈希二次退化与非规范序列化

哈希表是标准库里少数「把性能缺陷与安全漏洞焊在同一根引信上」的容器：碰撞能让延迟放大四个数量级，无随机稳定哈希能在无攻击者时自己触发超线性退化，而对迭代序与底层不变量的轻率假设则会酿成共识分叉甚至内存越界。

### 5.1 【公开事故】28C3 HashDoS 跨生态雪崩与 Rust 1.0–1.13 SipHash 防御定型（2011-12～2016-11）

- **时间与症状**：2011 年 12 月 28 日，安全研究员 Alexander Klink 与 Julian Wälde 在第 28 届混沌通信大会（28C3）发表演讲《Effective Denial of Service attacks against web application platforms》，同步公开跨语言通告 `oCERT-2011-003` [[21]](https://www.ocert.org/advisories/ocert-2011-003.html)[[22]](https://events.ccc.de/congress/2011/Fahrplan/events/4680.en.html)。该披露证实，针对主流 Web 平台只需发出数兆字节的普通 HTTP `POST` 表单即可把单核服务端 CPU 打满数十分钟乃至数小时——包括 Java / Apache Tomcat（`CVE-2011-4858`）、PHP（`CVE-2011-4885`）、Python、Ruby（`CVE-2011-4815`）、ASP.NET（MS11-100）与 V8 引擎（`CVE-2011-5037`）全线受影响。实测显示，2 MB 构造载荷即可耗尽 Tomcat 约 44 min CPU，4 MB 载荷消耗 ASP.NET 约 650 min CPU，1 MB 载荷消耗 Plone 约 7 min CPU。
- **根因**：上述运行时普遍采用非随机、可逆的确定性哈希函数（如 DJBX33A/DJBX33X 或 Java `String.hashCode()`），攻击者可离线借等价子串或中途相遇法批量生成数万个落入同一桶的不同键；当 Web 框架把 `POST` 参数写入哈希表时，预期 $`O(n)`$ 插入退化为 $`O(n^2)`$ 链式扫描。
- **处置与演进**：行业紧急在网关与框架侧引入参数条数上限（如 PHP `max_input_vars`），长期方案则全面转向带秘密随机种子的哈希函数。Aumasson 与 Bernstein 随后于 2012 年提出专门面向短输入哈希表防御的 SipHash [[18]](https://eprint.iacr.org/2012/351)。Rust 团队在 1.0 设计 `std::collections::HashMap` 时直接将随机种子 SipHash-2-4 设为开箱默认，成为首批默认免疫 HashDoS 的系统语言之一；2016 年 11 月在 Rust 1.13 经 PR `#33940` 评估后切换至 SipHash-1-3，在保持 128 位密钥抗碰撞防线的同时削减 33.3%–48.6% 压缩轮数 [[12]](https://blog.rust-lang.org/2016/11/10/Rust-1.13/)[[13]](https://github.com/rust-lang/rust/pull/33940)。
- **遗留与教训**：Rust 靠默认安全把 HashDoS 挡在标准库门外，却无法拦住业务代码手动把公网输入塞进 `FxHashMap` 或 `const`/`static` 固定种子表；性能压测换哈希器时，边界隔离不可退让。

### 5.2 【公开事故】`rust#36481` 迭代顺序放大与 `FxHashSet` 10M–80M 反序列化二次退化（2016-09 / 2022-10）

- **时间与症状**：2016 年 9 月 14 日，`rust-lang/rust#36481` 披露了一个完全无需外部攻击者即可触发的性能悬崖：将两张各含 900,000 个不相交 `u64` 键的 `HashMap` 执行朴素合并 `first_map.extend(second_map)`，当 `second_map` 按原生迭代顺序读出时耗时 40 s，而预先打乱再合并仅耗时 0.4 s（整整 100× 放大）；同文还指出，只要服务端通过报错消息或列表输出暴露 `HashMap` 迭代序，攻击者仅需 2 个请求即可借切片重放发动类 HashDoS [[23]](https://github.com/rust-lang/rust/issues/36481)。六年后（2022 年 10 月 27 日），Hrvoje 在《The stable HashMap trap》中证实，即便底层早已换成 SwissTable（`hashbrown`），对无随机 `FxHashSet<u64>` 执行 `bincode` 反序列化依然会踩中同源退化：10M 元素耗 5 s（比默认 SipHash 的 1.11 s 慢 4.7×），20M 耗 20 s，40M 耗 69 s，80M 飙至 219 s [[24]](https://morestina.net/1843/the-stable-hashmap-trap)。
- **根因**：触发需同时满足三个条件：（1）源表与目标表使用同一确定性哈希函数；（2）输入流按源表的桶迭代序喂入；（3）目标表在插入过程中发生动态扩容（例如 `serde` 为防恶意超大长度提示 OOM，默认截断了初始容量预分配上限）。设源表有 $`2M`$ 桶且负载约 60%，按桶序迭代先吐出满足 $`h_1 \bmod 2M \in [0, M)`$ 的前半段键，把容量为 $`M`$ 桶的目标表均匀填至 ~60%；紧接着吐出的后半段键满足 $`h_1 \bmod 2M \in [M, 2M)`$，对目标表取模后全部回绕落入已经密集占据的前缀区段 `[0, 0.46M)`，导致局部密度瞬间突破 100% 饱和，迫使后续每一次插入都沿超长三角探测链跃出饱和前缀，大表叠加 L3 DRAM 缓存缺失进一步放大耗时。

用 `calc/06.py` 在源表负载 61.0%（精确对应 10M–80M 落入 $`2^{24}`$–$`2^{27}`$ 桶的密度）的 `hashbrown` 模拟表上复现随机序与同迭代序重插的探测组数放大：

| 重插规模 $`N`$ | 源表负载 | 随机序总探测组数 | 同迭代序总探测组数 | 探测放大倍数 | 随机序最大探测 | 同序最大探测 |
|---:|---:|---:|---:|---:|---:|---:|
| 5,000 | 61.0% | 5,927 | 17,432 | 2.9× | 8 组 | 14 组 |
| 10,000 | 61.0% | 11,126 | 42,548 | 3.8× | 11 组 | 19 组 |
| 20,000 | 61.0% | 22,298 | 111,885 | 5.0× | 10 组 | 25 组 |
| 40,000 | 61.0% | 44,747 | 318,712 | 7.1× | 12 组 | 34 组 |

规模每翻倍，同序总探测组数增长约 2.5×–2.85×（对应三角探测逃逸饱和前缀的 $`O(N^{1.5})`$ 步数，叠加大表 DRAM 随机访存进一步逼近实测的近二次时间曲线）。

- **处置**：针对默认 `HashMap`，标准库回应 `#36481` 在 `RandomState::new()` 中加入 `k0.wrapping_add(1)`，确保任意两张标准表天然拥有不同种子与不同迭代序 [[4]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/hash/random.rs)。针对仍需使用确定性 `FxHashMap`/`FxHashSet` 的场景，可用三条规避：以 `with_capacity_and_hasher(len, Default::default())` 一步到位预分配消除扩容；在落盘或转移前打乱或按业务键排序；或为高速哈希器引入每表随机种子（例如 `foldhash` 或开启 `rustc-hash` 的 `rand` 特性）。
- **遗留与教训**：确定性哈希器把「原本只属于不平衡二叉树的输入顺序敏感性」重新带回了哈希表；只要存在序列化/反序列化或跨表复制链路，切勿只跑随机键建表微基准就上线。

![稳定哈希同序反序列化放大探测链时序](assets/06-hash-sip-hashbrown/fig-09.svg)

### 5.3 【公开事故】`hashbrown 0.15.0` Borsh 非规范序列化漏洞（`RUSTSEC-2024-0402`）与 `rkyv` 哈希表校验越界（`RUSTSEC-2026-0234`）

- **时间与症状**：2024 年 10 月 11 日安全研究者向 `hashbrown` 报告 issue `#576`，2024 年 12 月 4 日 RustSec 正式发布漏洞通告 `RUSTSEC-2024-0402`（`GHSA-wwq9-3cpr-mm53`），影响 `hashbrown = 0.15.0` 的 `HashMap::borsh_serialize` [[25]](https://rustsec.org/advisories/RUSTSEC-2024-0402.html)。另一起关联哈希表底层校验的通告为 2026 年 8 月 4 日发布的 `RUSTSEC-2026-0234`：零拷贝框架 `rkyv < 0.8.17` 在验证 `ArchivedHashTable` 时漏校占桶数，安全 API `rkyv::access` 与 `rkyv::from_bytes` 即可触发标量或 SIMD 越界读甚至进程崩溃 [[26]](https://rustsec.org/advisories/RUSTSEC-2026-0234.html)。
- **根因**：Borsh 是区块链与状态机项目广泛采用的规范二进制编解码协议，核心承诺是「逻辑等价对象有唯一字节表示」，其规范要求 `HashMap` 按键排序编码并在解码端校验顺序。`hashbrown 0.15.0` 新合入的 `borsh` 特性却直接按 `HashMap` 内部桶迭代顺序写出键值对，既未排序也未在解码时校验规范序，还把内部 hasher 一并序列化；不同节点因随机种子或插入历史不同，对完全等价的 `HashMap` 产出不同字节流与状态哈希，直接埋下共识分叉隐患 [[25]](https://rustsec.org/advisories/RUSTSEC-2024-0402.html)。`rkyv` 事故则暴露了零拷贝哈希表校验的硬伤：SIMD 组扫描假定控制元数据与声明长度严格一致，校验器未核验占桶总数与相对指针范围，使恶意归档得以诱导底层探测越过缓冲区边界 [[26]](https://rustsec.org/advisories/RUSTSEC-2026-0234.html)。
- **处置**：`hashbrown` 维护者迅速在 crates.io 撤回（yank）`0.15.0`，于 2024 年 11 月 3 日发布 `0.15.1` 彻底移除 `borsh` 特性，要求用户改用 `borsh` crate 自身符合规范的 `hashbrown` 特性 [[11]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/CHANGELOG.md)；`rkyv` 于 `0.8.17` 补齐范围与占桶总数校验。
- **遗留与教训**：任何涉及签名、摘要、缓存键哈希或分布式共识的编码路径，绝不可直接消费 `HashMap` 迭代序（建议启用 Clippy 限制类规则 `clippy::iter_over_hash_type`）；零拷贝反序列化哈希表时，对控制字节与长度不变量的校验地位等同于内存安全边界。

### 5.4 【示意】高频增删会话表墓碑震荡与公网误换 `FxHashMap` 碰撞推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/06.py` 复算得出）。

- **场景 A（墓碑耗尽触发周期性原地重整）**：某连接网关维护一张稳态 20,000 条 32 B 会话记录的 `HashMap`，峰值曾扩至 65,536 桶（总占 2,112.0 KiB，有效容量 57,344，50% 分水岭为 28,672）。建表填满 20,000 条后剩余 `growth_left = 37,344`。线上每秒新增并淘汰各 10,000 条短会话；假设连续窗口内高频删除在最坏情况下持续留下 `Tag::DELETED` 墓碑而不归还 `growth_left`，则每隔 $`37{,}344 / 10{,}000 = 3.73\ \text{s}`$ 配额即被耗尽。因 `20,000 <= 28,672`，表不扩容而是同步执行一次 `rehash_in_place` 对 20,000 个存活键重算 SipHash 并原地换位，在长尾监控上呈现规律的每 3.73 s 一次写延迟尖刺。处置方法为按稳态规模分片或定时以 `shrink_to` 收紧至 32,768 桶（有效容量 28,672，使表密度贴近工作集）或换用双代分桶淘汰结构。
- **场景 B（公网 API 误用非随机 `FxHashMap` 遭碰撞打击）**：某 JSON 解析接口为压降单核 CPU，把请求体字段映射替换为无随机 `FxHashMap<String, Value>`。攻击者离线构造 10,000 个在 `FxHasher` 下同落一桶且共享 7 位 `h2` 的键并随单次请求提交。插入第 $`k`$ 个键时需比对前 $`k - 1`$ 个冲突键，总键相等比对次数飙升至 $`10{,}000 \times 9{,}999 / 2 = 49{,}995{,}000`$（约 $`5.0 \times 10^7`$ 次），控制组扫描达 3,130,000 组。按单次字符串 `Eq` 耗 50 ns 估算，正常 10,000 键耗时 0.50 ms，碰撞载荷耗去 2,499.7 ms（2.50 s，放大 4,999×），并发几条请求即可打满整个工作线程池。恢复为 `std::collections::HashMap`（SipHash-1-3 + `RandomState`）后，攻击者无法预测进程私有 128 位种子，最坏耗时即刻回落至毫秒级。

---

## 第 6 章 · Runbook：HashMap 安全审计、性能排障与容量门禁清单

- [ ] **拦截依赖树中的已知哈希表漏洞与停维 crate**：CI 与发布流水线执行依赖审计，检测到 `hashbrown = 0.15.0`、`rkyv < 0.8.17`、`fxhash`（已停维）或任意 `RUSTSEC` 漏洞通告（阈值 = 0）即阻断发版，升级至 `hashbrown >= 0.15.5`、`rkyv >= 0.8.17` 与 `rustc-hash >= 2.1`。命令：`cargo audit --deny warnings && cargo tree -p hashbrown -p fxhash -p rkyv`。事故：`RUSTSEC-2024-0402` [[25]](https://rustsec.org/advisories/RUSTSEC-2024-0402.html)、`RUSTSEC-2026-0234` [[26]](https://rustsec.org/advisories/RUSTSEC-2026-0234.html)、`RUSTSEC-2025-0057` [[27]](https://rustsec.org/advisories/RUSTSEC-2025-0057.html)。
- [ ] **审计公网入口与外部解析器中的非随机哈希器**：扫描 HTTP/gRPC/JSON/消息消费模块，公网不可信键入口处使用 `FxHashMap`、`BuildHasherDefault`、`const`/`static` 固定种子表或 `FnvHashMap` 的数量阈值 = 0，统一切回 `std::collections::HashMap` 或 `BTreeMap`。命令：`rg -n "(FxHash(Map|Set)|FnvHash|BuildHasherDefault|with_hasher)" src/`。事故：28C3 HashDoS [[21]](https://www.ocert.org/advisories/ocert-2011-003.html) 与第 5.4 节场景 B。
- [ ] **封堵序列化、签名与共识路径上的 `HashMap` 迭代序依赖**：对确定性要求严格的 crate 开启 Clippy 限制规则 `iter_over_hash_type`（告警阈值 = 0），编码前显式收集至 `Vec` 并 `sort_unstable_by` 或换用 `BTreeMap`。命令：`cargo clippy --all-targets -- -W clippy::iter_over_hash_type`。事故：`RUSTSEC-2024-0402` [[25]](https://rustsec.org/advisories/RUSTSEC-2024-0402.html)。
- [ ] **排查确定性哈希表的反序列化与跨表 `extend` 退化**：检查所有使用 `FxHashMap`/`FxHashSet` 配合 `serde`、`bincode` 或 `.extend()` 的路径，未做 `with_capacity_and_hasher` 预分配且元素规模 > 100,000 时，压测对比随机序与同序还原耗时；放大倍数 > 2.0× 则补预分配或切换随机种子哈希器（如 `foldhash`）。命令：`rg -n "(FxHash(Map|Set)|deserialize|\.extend\()" src/`。事故：`rust#36481` [[23]](https://github.com/rust-lang/rust/issues/36481)、More Stina [[24]](https://morestina.net/1843/the-stable-hashmap-trap)。
- [ ] **审查手写 `Hash`/`Eq`/`Borrow` 实现与内部可变键**：静态检索所有手工 `impl Hash for` 与 `impl Borrow<` 代码块，逐条核对参与 `Hash` 的字段是否为 `Eq` 比较字段的子集（违规阈值 = 0），禁止对含 `Cell`/`RefCell`/`Atomic*` 的可变字段派生或手写键哈希。命令：`rg -n "impl(<[^>]+>)?\s+(Hash|Borrow)<|impl\s+Hash\s+for" src/`。机制：第 1.1 节 [[2]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/mod.rs)。
- [ ] **校验 `with_capacity` 预分配对齐 7/8 有效负载门槛**：对百万级大表核查请求容量是否刚好越过 2 的幂的 87.5% 阈值（例如请求 65,536 会分配 131,072 桶、多占 100% 内存），本地跑 `python3 calc/06.py` 复算最优桶档并避免 2× 内存跳变。命令：`rg -n "with_capacity(_and_hasher)?\(" src/`。机制：第 2.2 节 [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)。
- [ ] **采集 CPU 火焰图确认哈希器是否为真实瓶颈**：替换默认 `SipHash-1-3` 前采样 30 s 生产或压测火焰图；仅当 `SipHasher13` / `DefaultHasher` 占比 > 10% 且键来源完全受控时才立项换哈希器，若热点在 `RawTable::find` 缓存缺失则优先瘦身键值或缩表体积。命令：`perf record -F 99 -g -p <PID> -- sleep 30 && perf report --stdio | rg -i "sip|hashbrown|raw_table" | head -n 40`。机制：第 1.2/4.2 节 [[3]](https://github.com/rust-lang/rust/blob/1.91.1/library/core/src/hash/sip.rs)。
- [ ] **核查 `aHash` 目标架构硬件 `+aes` 编译开关**：若项目依赖 `aHash` 追求长字符串性能，检查发布构建日志与 `RUSTFLAGS` 是否在 Linux x86_64/aarch64 启用了 `+aes`（否则静默回退乘法实现，且每表多付 32 B `BuildHasher` 体积）；未启用且不能固定 CPU 指令集时优先换 `foldhash`。命令：`rustc --print cfg -C target-cpu=native | rg target_feature && cargo tree -i ahash`。机制：第 4.1 节 [[29]](https://github.com/tkaitchuck/aHash)。
- [ ] **识别高频增删缓存的 `rehash_in_place` 周期性毛刺**：观察到长寿命 `HashMap` 在稳态 `len()` 远低于 `capacity()` 却周期性出现 P99 写延迟尖峰，且火焰图出现 `rehash_in_place` 样本占比 > 3% 时，收紧容量（`shrink_to`）、改用分片或双缓冲代际轮换表，消除墓碑堆积震荡。命令：`perf report --stdio | rg "rehash_in_place|reserve_rehash"`。事故：第 5.4 节场景 A [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)。
- [ ] **审查 `wasm32-unknown-unknown` 与早期引导环境的熵源假设**：面向裸 `wasm32` 编译且处理外部输入时，知悉 `std::sys::random::unsupported` 退回栈/堆指针地址作种子、不具备抗 HashDoS 强度；要求由宿主显式注入随机种子或改用 `BTreeMap`。命令：`rg -n "wasm32" Cargo.toml .cargo/config.toml`。机制：第 1.3 节 [[5]](https://github.com/rust-lang/rust/blob/1.91.1/library/std/src/sys/random/linux.rs)。
- [ ] **用 Rust 1.86+ `get_disjoint_mut` 替换手工多键可变借用 `unsafe`**：升级工具链至 Rust 1.86+ 后，扫描围绕 `HashMap::get_mut` 写的裸指针强转块（阈值 = 0），统一迁往标准库 `get_disjoint_mut` 消除重复键双 `&mut` 风险。命令：`rg -n "get_mut\(" -A 4 src/ | rg "unsafe|as \*mut"`。机制：第 3.3 节 [[17]](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)。
- [ ] **建立容器堆占用与缩容观测指标**：为常驻大表暴露 `len`、`capacity` 与估算堆字节（`buckets * (size_of::<(K,V)>() + 1)`），当 `len / capacity < 0.25` 持续超过 15 min 且单表超过 64 MiB 时触发告警并评估 `shrink_to`（注意 `clear()` 不释放已分配桶数组）。命令：`RUSTFLAGS="-Zprint-type-sizes" cargo +nightly build --release | rg "HashMap|RawTable"`。机制：第 2.2 节 [[7]](https://github.com/rust-lang/hashbrown/blob/v0.15.5/src/raw/mod.rs)。

---

## 延伸阅读

本书相邻篇目：

- [RS-01｜所有权与借用｜所有权系统、借用与 NLL 的实现](./01-ownership-borrow-nll.md)：`get_disjoint_mut` 与可变借用拆分安全边界。
- [RS-03｜所有权与借用｜Drop、RAII 与析构顺序](./03-drop-raii-destructors.md)：`rehash_in_place` panic 析构守卫背后的展开安全模型。
- [RS-05｜类型与容器｜Vec、String、slice、str 的内存长相与增长策略](./05-vec-string-slice-memory.md)：连续数组扩容几何、`String` UTF-8 不变量与预分配对照。
- [RS-13｜并发与同步｜Send、Sync、Mutex 与 channel 的实现](./13-send-sync-mutex-channel.md)：多线程共享 `Mutex<HashMap>` 与分片锁争用分析。
- [RS-16｜并发与同步｜线程局部存储与 thread_local](./16-thread-tls-localkey.md)：`RandomState` 所依赖的 `thread_local!` 延迟初始化与访问代价。

兄弟书相关篇目：

- [Go 源码长卷 · GS-06 map 与 SwissTable](https://zyaochen.github.io/go-source-scroll/06-map-swisstable/)：对照 Go 1.24+ SwissTable 8 槽分组、目录分片增量扩容与运行时随机迭代起始位。
- [SRE-Runtime · 11 序列化与载荷放大](https://zyaochen.github.io/sre-runtime/11-serialization-payload-amplification/) 与 [12 正则、解析器与 CPU DoS](https://zyaochen.github.io/sre-runtime/12-regex-parsers-cpu-dos/)：线上反序列化限容、算法复杂度 DoS 防护与背压隔离。
- [SRE-System · 01 CPU 缓存硬件](https://zyaochen.github.io/sre-system/01-cpu-cache-hw/)：L1/L2/L3 缓存行、SIMD 向量加载与 DRAM 随机访存延迟模型。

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

[12] The Rust Release Team. Announcing Rust 1.13 (2016) [https://blog.rust-lang.org/2016/11/10/Rust-1.13/](https://blog.rust-lang.org/2016/11/10/Rust-1.13/)

[13] Sean McArthur (rust-lang/rust). PR #33940: hashmap: use siphash-1-3 as default hasher (2016) [https://github.com/rust-lang/rust/pull/33940](https://github.com/rust-lang/rust/pull/33940)

[14] The Rust Release Team. Announcing Rust 1.36.0: A new HashMap<K, V> implementation (2019) [https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/](https://blog.rust-lang.org/2019/07/04/Rust-1.36.0/)

[15] Amanieu d'Antras (rust-lang/rust). PR #58623: Replace HashMap implementation with SwissTable (as an external crate) (2019) [https://github.com/rust-lang/rust/pull/58623](https://github.com/rust-lang/rust/pull/58623)

[16] The Rust Release Team. Announcing Rust 1.76.0: Stabilized std::hash::{DefaultHasher, RandomState} (2024) [https://blog.rust-lang.org/2024/02/08/Rust-1.76.0/](https://blog.rust-lang.org/2024/02/08/Rust-1.76.0/)

[17] The Rust Release Team. Announcing Rust 1.86.0: HashMap::get_disjoint_mut (2025) [https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/)

[18] Jean-Philippe Aumasson & Daniel J. Bernstein. SipHash: a fast short-input PRF, INDOCRYPT 2012 / IACR ePrint 2012/351 (2012) [https://eprint.iacr.org/2012/351](https://eprint.iacr.org/2012/351)

[19] Sam Benzaquen, Alkis Evlogimenos, Matt Kulukundis & Roman Perepelitsa (Google Abseil). Swiss Tables and absl::Hash (2018) [https://abseil.io/blog/20180927-swisstables](https://abseil.io/blog/20180927-swisstables)

[20] Fabian Giesen. Triangular numbers mod 2^n (2015) [https://fgiesen.wordpress.com/2015/02/22/triangular-numbers-mod-2n/](https://fgiesen.wordpress.com/2015/02/22/triangular-numbers-mod-2n/)

[21] oCERT. oCERT-2011-003: multiple implementations denial-of-service via hash algorithm collision (2011) [https://www.ocert.org/advisories/ocert-2011-003.html](https://www.ocert.org/advisories/ocert-2011-003.html)

[22] Alexander Klink & Julian Wälde. 28C3: Effective Denial of Service attacks against web application platforms (2011) [https://events.ccc.de/congress/2011/Fahrplan/events/4680.en.html](https://events.ccc.de/congress/2011/Fahrplan/events/4680.en.html)

[23] rust-lang/rust. Issue #36481: Exposure of HashMap iteration order allows for O(n²) blowup (2016) [https://github.com/rust-lang/rust/issues/36481](https://github.com/rust-lang/rust/issues/36481)

[24] Hrvoje (More Stina Blog). The stable HashMap trap (2022) [https://morestina.net/1843/the-stable-hashmap-trap](https://morestina.net/1843/the-stable-hashmap-trap)

[25] RustSec Advisory Database. RUSTSEC-2024-0402: hashbrown: Borsh serialization of HashMap is non-canonical (GHSA-wwq9-3cpr-mm53) (2024) [https://rustsec.org/advisories/RUSTSEC-2024-0402.html](https://rustsec.org/advisories/RUSTSEC-2024-0402.html)

[26] RustSec Advisory Database. RUSTSEC-2026-0234: rkyv: Insufficient archive validation can cause out-of-bounds reads in archives containing hash tables (2026) [https://rustsec.org/advisories/RUSTSEC-2026-0234.html](https://rustsec.org/advisories/RUSTSEC-2026-0234.html)

[27] RustSec Advisory Database. RUSTSEC-2025-0057: fxhash - no longer maintained (2025) [https://rustsec.org/advisories/RUSTSEC-2025-0057.html](https://rustsec.org/advisories/RUSTSEC-2025-0057.html)

[28] Orson Peters. foldhash: A fast, non-cryptographic, minimally DoS-resistant hashing algorithm (2025) [https://github.com/orlp/foldhash](https://github.com/orlp/foldhash)

[29] Tom Kaitchuck. aHash: Hardware AES-accelerated non-cryptographic hashing algorithm (2025) [https://github.com/tkaitchuck/aHash](https://github.com/tkaitchuck/aHash)

[30] The Rust Project Developers. rustc-hash: Custom hash algorithm used by rustc (2025) [https://github.com/rust-lang/rustc-hash](https://github.com/rust-lang/rustc-hash)

---

上一篇：[RS-05｜类型与容器｜Vec、String、slice、str 的内存长相与增长策略](./05-vec-string-slice-memory.md) · [目录](./README.md) · 下一篇：[RS-07｜类型与容器｜trait、coherence 与孤儿规则](./07-trait-coherence-orphan.md)
