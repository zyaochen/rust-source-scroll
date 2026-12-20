# RS-21｜编译器与规格｜Cargo、crate 解算与 MVS 树

> **一句话**：Cargo 并未采用 Go 的最小版本选择（MVS，Minimal Version Selection），而是以「最高 SemVer 兼容版本优先 + 有界回溯」构建依赖图——在 Rust 1.91.1 中，这套体系叠加了按最左非零位划界的 Caret 规则、v2/v3 特性与 MSRV 隔离、`Cargo.lock` v4 双层校验以及 Sparse HTTP 静态索引协议，使编译单元隔离与生态迭代速度得以兼顾，也将可复现构建与编译期代码执行的治理边界前移到了清单与锁文件。
>
> 🎯 **这篇文档解决什么问题**：
> - 服务代码一行未改，无锁 CI 构建却在次日突然报 `feature 'edition2024' is required` 或 trait 签名不匹配，排查后发现仅因间接依赖发布了兼容次版本；
> - `cargo build` 在单包下通过，执行 `cargo test --workspace` 或引入过程宏后，原本干净的 `no_std` 嵌入式目标却突然报找不到 `std` 符号；
> - 两个直接依赖返回同名的 `rand::Rng` 或 `http::Request`，代码肉眼一致，`rustc` 却报「期望类型与实际类型来自同一 crate 的两个不同版本」；
> - 无状态容器拉取索引耗时数分钟、共享构建机缓存偶发遭篡改，或引入拼写近似的日志 crate 后遭遇编译期主机信息外泄与运行时私钥窃取。
>
> 使用方式：第 1 章拆解 Package/Crate/Workspace 边界、`Cargo.lock` v4 与公私依赖在 `rustc` 源码里的落地；第 2 章对比 Cargo 选高与 Go MVS 选低、SemVer 规则与 Resolver v3 / PubGrub；第 3 章剖析 Feature 累加公理与特性统一放大；第 4 章解析 Sparse HTTP 协议、私有 Registry 与 `build.rs` 边界；第 5 章复盘 `crates.io` 中断、Cargo 解包漏洞三连击与恶意 crate 供应链事故及 Workspace 示意推演。值班排障可直接翻到第 6 章。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **Package 与 Crate 分属分发域与编译域，大型 Workspace 普遍存在跨主版本共存**：Package（由 `Cargo.toml` 定义）是打包、解算与发布单元，至多含 1 个 library crate 与任意数量 binary crate；Crate 是 `rustc` 的独立编译单元与孤儿规则边界，Workspace 则令全部成员共享唯一根 `Cargo.lock` 与 `target/` 目录 [[8]](https://doc.rust-lang.org/cargo/reference/workspaces.html)。核查 Rust 1.91.1 根目录 `Cargo.lock`（`version = 4`，6,740 行、151,050 B）可见：626 个 `[[package]]` 实例对应 576 个唯一名称（500 个来自 `crates.io` 且 100.0% 携带 SHA-256 `checksum`，126 个本地 Workspace 包），其中 48 个 crate（8.3%）并存 2–3 个不兼容版本（如 `wasmparser` 0.219.2/0.236.1/0.239.0 与 `windows-sys` 0.52.0/0.59.0/0.60.2），额外编译 50 份实例（+8.7%） [[28]](https://github.com/rust-lang/rust/blob/1.91.1/Cargo.lock)。
- **Cargo 是「最高兼容版本 + 回溯」，与 Go MVS 走向相反极点**：Go Modules 按 Russ Cox 提出的 MVS 始终选中满足全部最低约束的最旧版本，图遍历呈多项式复杂度且无上限约束 [[15]](https://research.swtch.com/vgo-mvs)；Cargo 按最左非零位划分 SemVer 兼容桶，默认选最高非 `yanked` 兼容版 [[1]](https://doc.rust-lang.org/cargo/reference/resolver.html)[[3]](https://doc.rust-lang.org/cargo/reference/semver.html)。在 `calc/21.py` 的钻石依赖算例（`app` 声明 `rust-version = "1.80.0"`，两边分别要求 `codec` 的 `^1.1.0` 与 `^1.2.0`）中，Go MVS 选 1.2.0，Cargo `resolver = "2"` 直取 1.5.0（需 Rust 1.85 致旧编译器报错），而 Rust 1.84 稳定的 `resolver = "3"`（RFC 3537，Rust 1.85 起随 Edition 2024 默认启用）按 `fallback` 策略选出 1.4.2 [[14]](https://rust-lang.github.io/rfcs/3537-msrv-resolver.html)[[19]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)[[20]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)。
- **Feature 遵守累加公理，Resolver v2 切断三类特性传染**：Cargo 对同构建域内的特性取集合并集，任何互斥特性在 Workspace 联合构建下都会失效 [[2]](https://doc.rust-lang.org/cargo/reference/features.html)。Rust 1.51 推出的 `resolver = "2"` 隔离了非活动平台、宿主端 `build-dependencies`/过程宏与 `dev-dependencies` [[16]](https://blog.rust-lang.org/2021/03/25/Rust-1.51.0/)；Rust 1.60 的 `dep:` 与 `?/` 弱依赖语法及 `crates.io` 的 300 feature 硬上限控制了隐式特性泄漏 [[2]](https://doc.rust-lang.org/cargo/reference/features.html)。
- **Sparse HTTP 将无状态 CI 流量压低三个数量级，`.crate` 解包历经三次安全加固**：RFC 2789 提出的 Sparse 协议于 Rust 1.68 稳定、Rust 1.70 成为 `crates.io` 默认协议 [[13]](https://rust-lang.github.io/rfcs/2789-sparse-index.html)[[17]](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)[[18]](https://blog.rust-lang.org/2023/06/01/Rust-1.70.0/)。按 `calc/21.py` 复算，150 依赖项目单次拉取由 450.0 MiB 全量 Git 索引降至 375.0 KiB 按需 JSON（降幅 1,228.8×），月均 3,000 次无状态 CI 流量从 1,318.4 GiB 压至 1.07 GiB。解包侧，Rust 1.64 修复了 `.cargo-ok` 软链覆写（CVE-2022-36113）与解压压缩炸弹（CVE-2022-36114），Rust 1.71.1 修复了 UNIX 解包无视 `umask`（CVE-2023-38497）并自动清空旧缓存 [[23]](https://blog.rust-lang.org/2022/09/14/cargo-cves/)[[24]](https://blog.rust-lang.org/2023/08/03/cve-2023-38497/)。
- **源站中断与恶意 `build.rs`/运行时窃密检验了现实供应链防线**：2023 年 7 月 20 日 `crates.io` 因重定向少斜杠中断下载 13 min、累计约 3.7M 失败请求 [[22]](https://blog.rust-lang.org/inside-rust/2023/07/21/crates-io-postmortem/)；2023 年 8 月 9 个 typosquat crate 借 `build.rs` 在编译期外泄主机信息 [[25]](https://blog.rust-lang.org/inside-rust/2023/09/01/crates-io-malware-postmortem/)；2025 年 9 月 `faster_log`（7,181 次下载）与 `async_println`（1,243 次下载）潜伏 122 天在运行时窃取私钥 [[26]](https://blog.rust-lang.org/2025/09/24/crates.io-malicious-crates-fasterlog-and-asyncprintln/)。应用随仓提交 `Cargo.lock`、CI 锁 `--locked` 并叠加 `cargo audit`/`cargo deny` 是隔离漂移与投毒的底线。

沿着全书「结构、时序、成本、演进」四维，本篇落在编译器与规格层：解剖 `Cargo.lock` v4、Sparse NDJSON 与 `rustc` 的 `ExternEntry`/`private_dep` 结构，追踪解算、HTTP/2 拉取与 `build.rs` 时序，以 `calc/21.py` 复算重复编译、特性放大与 CI 带宽成本，并串起 Rust 1.0 至 1.91.1 四代解算演进（阅读地图对照《Rust 语言圣经》Cargo 章节 [[29]](https://github.com/sunface/rust-course)，细节以 The Cargo Book、官方 RFC 与 Rust 1.91.1 源码核实）。边界：Edition 兼容归 [RS-04](./04-edition-2015-2018-2021-2024.md)，孤儿规则归 [RS-07](./07-trait-coherence-orphan.md)，单态化代价归 [RS-08](./08-generics-monomorphization.md)，宏展开归 [RS-22](./22-macros-decl-proc.md)，Go Modules 对照见 [GS-21](https://zyaochen.github.io/go-source-scroll/21-go-modules-mvs/)。

![Cargo 解算四代演进：从 Git 索引到 MSRV 与 PubGrub](assets/21-cargo-crates-mvs/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | Package 与 Crate 差在哪，`Cargo.lock` v4 锁住什么，公私依赖怎样落到 `rustc` | 编译单元边界、v1–v4 锁演进、`.crate` 校验、`ExternEntry::is_private_dep` | `cargo metadata`、`rustc --extern` |
| 第 2 章 | Cargo 与 Go MVS 为何选出不同版本，跨主版本共存为何引发类型报错 | 最左非零位 SemVer、最高兼容回溯、Resolver v3（MSRV）、PubGrub CDCL | `cargo tree -d`、`cargo update --dry-run` |
| 第 3 章 | 单包能编而 Workspace 报错、过程宏为何把 `std` 污染进 `no_std` | Feature 累加公理、Resolver v1/v2 三类隔离、`dep:` 与 `foo?/bar` 弱特性 | `cargo tree -e features`、`cargo hack` |
| 第 4 章 | 无状态 CI 为何慢在索引，私有源与离线构建怎么配，`build.rs` 与过程宏分工 | Sparse HTTP 目录与 NDJSON、RFC 2141 私有源、credential-process、`OUT_DIR` | `cargo vendor`、`cargo build --timings` |
| 第 5 章 | `crates.io`、Cargo 与生态踩过哪些中断、解包漏洞与投毒事故 | 重定向缺斜杠、CVE-2022-36113/36114 & CVE-2023-38497、恶意 `build.rs` / 运行时窃密 | `cargo audit`、`cargo deny` |
| 第 6 章 | 值班排查构建漂移、重复依赖、CI 卡顿或供应链预警怎么落地门禁 | 12 项量化核查、锁文件与 MSRV 门禁、离线容灾基线 | `cargo --locked`、`cargo deny check` |

---

## 第 1 章 · Package、Crate 与 Workspace：编译单元边界与依赖契约

Package 与 Crate 分别对应 Cargo 与 `rustc` 两套不同粒度的契约：Cargo 以 Package 为单位做版本解算、归档传输与调度，`rustc` 以 Crate 为单位做类型检查、trait coherence 判定、单态化与符号链接。

### 1.1 Package、Crate、Target 与编译单元的物理区分

Package 是包含单个 `Cargo.toml` 的源码目录，也是发布到 Registry 与登记进 `Cargo.lock` 的原子实体 [[8]](https://doc.rust-lang.org/cargo/reference/workspaces.html)。一个 Package 内部受两条硬边界约束：

- **至多 1 个 library crate**（默认入口 `src/lib.rs`），定义外部调用方经 `use pkg_name::...` 可见的符号树；
- **任意数量的 binary crate**（`src/main.rs`、`src/bin/*.rs`）、集成测试（`tests/*.rs`）、基准测试与示例，每一个文件都会由 Cargo 触发一次独立的 `rustc` 编译进程。

通过根清单 `[workspace]` 将多个 Package 组织在同一仓库后，所有成员共享根目录唯一 `Cargo.lock` 与默认产物目录 `target/`，保证全局依赖视图与 `.rlib`/`.rmeta` 缓存一致 [[8]](https://doc.rust-lang.org/cargo/reference/workspaces.html)；自 Rust 1.64 起，还可经 `[workspace.package]` 与 `[workspace.dependencies]` 将版本、license、`rust-version` 与依赖范围统一提升至根部继承 [[9]](https://doc.rust-lang.org/cargo/CHANGELOG.html)。

![Package、Crate 与 Workspace 的编译单元边界](assets/21-cargo-crates-mvs/fig-02.svg)

Rust 1.91.1 编译器自身的根清单与锁文件是大型 Workspace 的现成切片 [[28]](https://github.com/rust-lang/rust/blob/1.91.1/Cargo.lock)：根 `Cargo.toml` 声明 `resolver = "2"` 与 44 个顶层 `[workspace.members]`（涵盖 `compiler/rustc`、`clippy`、`miri`、`rustdoc`、`rustfmt` 等，而 `rust-analyzer` 维护独立工作区），并将 `src/bootstrap` 与另类后端列入 `exclude`。经 `calc/21.py` 核验根目录 `Cargo.lock`（`version = 4`，6,740 行、151,050 B），构成如下：

| 指标维度 | Rust 1.91.1 根 `Cargo.lock` 实测值 | 工程含义 |
|---|---:|---|
| 总 `[[package]]` 实例数 | 626 个 | 外部第三方依赖与本地成员的完整实例化节点 |
| 来自 `crates.io` 的外部包 | 500 个 | 100.0% 携带 `source` 与 64 位 SHA-256 `checksum` |
| 本地 Workspace 包 | 126 个 | 无 `source`/`checksum`，按本地路径即时编译 |
| 唯一 crate 名称数 | 576 个 | 低于实例数，反映 SemVer 不兼容版本并存 |
| 同时存在 2 个版本的 crate | 46 个 | 如 `rand`（0.8.5 / 0.9.2）、`getrandom`（0.2.16 / 0.3.3）、`annotate-snippets`（0.9.2 / 0.11.5） |
| 同时存在 3 个版本的 crate | 2 个 | `wasmparser`（0.219.2 / 0.236.1 / 0.239.0）与 `windows-sys`（0.52.0 / 0.59.0 / 0.60.2） |
| 额外编译实例 | +50 个 | 占唯一名称 +8.7%，靠 `-C metadata=<hash>` 隔离链接符号 |

当同一 Package 的多个不兼容版本并存时，Cargo 为每个版本注入不同 `-C metadata=<hash>` 生成独立的 `libfoo-<hash>.rlib`，链接器层面不会冲突，但 `rustc` 类型系统将它们视作毫不相干的两个 crate。

### 1.2 `Cargo.lock` v1 到 v4 演进与 `.crate` 归档的双层完整性结构

`Cargo.toml` 声明宽松兼容区间，`Cargo.lock` 固化单次解算的精确依赖图快照。围绕降低 Git 合并冲突与适配工具链演进，锁文件历经四代格式：

1. **v1（Rust 1.0–1.40）**：将所有包校验和堆在末尾 `[metadata]` 表，多人修改不同依赖极易冲突。
2. **v2（Rust 1.41，2020 年 1 月）**：把 `checksum` 直接内联进各自 `[[package]]` 块，大幅缓解合并冲突。
3. **v3（Rust 1.53，2021 年 6 月）**：修正早期将 Git 依赖默认分支硬编码为 `master` 的遗留，无歧义支持 `main` 等任意默认分支。
4. **v4（Rust 1.78 稳定、Rust 1.83 默认启用）**：2024 年 5 月 Rust 1.78 稳定 v4（Cargo PR `#12852`）并支持生成锁文件时尊重 `rust-version`（PR `#12861`），2024 年 11 月 Rust 1.83 将 `version = 4` 设为新建与更新默认格式（PR `#14595`） [[9]](https://doc.rust-lang.org/cargo/CHANGELOG.html)。v4 统一了 URL 百分比编码规则；需兼容早于 Rust 1.78 工具链的仓库，只要将 `package.rust-version` 设为 1.82 或更早即可避免自动升至 v4 [[9]](https://doc.rust-lang.org/cargo/CHANGELOG.html)。

```toml
# rust-lang/rust @1.91.1 根目录 Cargo.lock 节选（version = 4）
version = 4

[[package]]
name = "annotate-snippets"
version = "0.9.2"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "ccaf7e9dfbb6ab22c82e473cd1a8a7bd313c19a5b7e40970f3d89ef5a5c9e81e"
dependencies = ["unicode-width 0.1.14", "yansi-term"]

[[package]]
name = "annotate-snippets"
version = "0.11.5"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "710e8eae58854cdc1790fcb56cca04d712a17be849eeb81da2a724bf4bae2bc4"
dependencies = ["anstyle", "unicode-width 0.2.1"]
```

分发载体 `<name>-<version>.crate` 本质是标准 `tar.gz` 压缩归档，内含 `<name>-<version>/` 源码树、展开继承字段后的规范 `Cargo.toml` 与 `.cargo_vcs_info.json`。完整性由三点闭环维系：首次解算时 Cargo 从索引 NDJSON 读出 SHA-256 `cksum` 记入 `Cargo.lock` 的 `checksum`；下载 `.crate` 至 `$CARGO_HOME/registry/cache/` 后对字节流重算 SHA-256 双侧比对，任一比特不符即中止；校验通过后才解压至 `$CARGO_HOME/registry/src/`，最后写入 `.cargo-ok` 哨兵标记缓存就绪 [[6]](https://doc.rust-lang.org/cargo/reference/registry-index.html)[[23]](https://blog.rust-lang.org/2022/09/14/cargo-cves/)[[24]](https://blog.rust-lang.org/2023/08/03/cve-2023-38497/)。按制品分工，二进制服务将 `Cargo.lock` 随仓提交以保障可复现构建，而纯公共库通常忽略它（因下游消费时会重新解算），借 CI 尽早暴露上游兼容版本的破坏性回归。

![Cargo.lock v4 与 .crate 归档的双层校验链](assets/21-cargo-crates-mvs/fig-03.svg)

### 1.3 公私依赖契约（RFC 1977 → RFC 3516）与 `rustc` 源码实现

当库 A 在 `[dependencies]` 引入库 B 并把 B 的类型暴露在 A 的 `pub fn` 签名、公有字段或 `impl From<B::Error> for AError` 中时，A 将 B 从 1.x 升级到 2.x 会直接击穿同时依赖 A 与 B 1.x 的下游用户——一次内部升级实质演化为对外的 SemVer 破坏。

社区于 2017 年通过 RFC 1977（`rust-lang/rust#44663`）提出区分公私依赖 [[10]](https://rust-lang.github.io/rfcs/1977-public-private-dependencies.html)；因随后 Edition 与依赖重命名语法演化，2023 年 10 月由 RFC 3516 收窄重构取代：默认所有依赖私有，仅当依赖类型暴露进公共接口时在清单写 `public = true`，并配套 `cargo add --public` 与 `exported_private_dependencies` lint [[11]](https://rust-lang.github.io/rfcs/3516-public-private-dependencies.html)。

尽管 Cargo 侧 `public = true` 在 Rust 1.91.1 仍处 Nightly `-Zpublic-dependency`，`rustc` 内部的传递与检查链路已完整实装。阅读 Rust 1.91.1 源码可见其贯穿三个编译器模块：

```rust
// compiler/rustc_session/src/config.rs (Rust 1.91.1, lines 940-965 节选)
#[derive(Clone, Debug)]
pub struct ExternEntry {
    pub location: ExternLocation,
    /// Set via `--extern priv:name=foo.rlib` for `exported_private_dependencies`.
    pub is_private_dep: bool,
    pub add_prelude: bool,
    pub nounused_dep: bool,
    pub force: bool,
}

// compiler/rustc_privacy/src/lib.rs (Rust 1.91.1, lines 1418-1430 节选)
fn check_def_id(&mut self, def_id: DefId, kind: &str, descr: &dyn fmt::Display) -> bool {
    if self.leaks_private_dep(def_id) {
        self.tcx.emit_node_span_lint(
            lint::builtin::EXPORTED_PRIVATE_DEPENDENCIES,
            self.tcx.local_def_id_to_hir_id(self.item_def_id),
            self.tcx.def_span(self.item_def_id.to_def_id()),
            FromPrivateDependencyInPublicInterface {
                kind,
                descr: descr.into(),
                krate: self.tcx.crate_name(def_id.krate),
            },
        );
    }
    // ...
}
```

Cargo 调用 `rustc` 时为私有依赖传入 `--extern priv:name=foo.rlib`，由 `ExternEntry::is_private_dep` 接收 [[27]](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_session/src/config.rs)；`compiler/rustc_metadata/src/rmeta/decoder.rs` 解码元数据时将之存入 `CrateMetadata::private_dep: bool`（并抑制指向私有依赖路径的修复建议）；隐私检查阶段 `rustc_privacy` 扫描每个公有项签名与 trait 边界，一旦 `leaks_private_dep(def_id)` 命中即报 `exported_private_dependencies` 告警，从编译期把隐蔽的 SemVer 泄漏提前拦下。

---

## 第 2 章 · SemVer 兼容决策与解算模型：Cargo 选高 vs Go MVS 选低

将 Cargo 依赖树随口叫成「MVS 树」是常见的概念误读：Go Modules 走最小版本选择（取满足约束的最旧版本），Cargo 走最高 SemVer 兼容版本加回溯，二者在默认升级策略、可复现依托与求解复杂度上方向相反。

### 2.1 Caret、Tilde 与 0.x.y 的最左非零位 SemVer 兼容规则

Cargo 约定仅当版本号最左端首个非零分段（left-most non-zero component）递增时才视作不兼容的主版本变更 [[3]](https://doc.rust-lang.org/cargo/reference/semver.html)。`Cargo.toml` 里裸写 `"1.2.3"` 默认等价于 Caret 需求 `^1.2.3` [[4]](https://doc.rust-lang.org/cargo/reference/specifying-dependencies.html)；另有仅放行补丁递增的 Tilde（`~1.2.3`）、精确锁死（`=1.2.3`）与逗号复合区间（`>=1.2, <1.5`）。经 `calc/21.py` 复算四组典型需求：

| 声明写法 | 等价数学区间 | 兼容桶键 | 匹配候选版本 | 拒绝候选版本 |
|---|---|---|---|---|
| `^1.2.3`（或 `"1.2.3"`） | $`\ge 1.2.3,\ < 2.0.0`$ | `(1, *, *)` | 1.2.3、1.9.4 | 1.2.2、2.0.0 |
| `^0.2.3`（或 `"0.2.3"`） | $`\ge 0.2.3,\ < 0.3.0`$ | `(0, 2, *)` | 0.2.3、0.2.9 | 0.2.2、0.3.0 |
| `^0.0.3`（或 `"0.0.3"`） | $`\ge 0.0.3,\ < 0.0.4`$ | `(0, 0, 3)` | 0.0.3 | 0.0.2、0.0.4、0.1.0 |
| `~1.2.3` | $`\ge 1.2.3,\ < 1.3.0`$ | 仍归 `(1, *, *)` | 1.2.3、1.2.9 | 1.2.2、1.3.0 |

![SemVer 兼容决策：最左非零位划定主版本边界](assets/21-cargo-crates-mvs/fig-04.svg)

同一兼容桶内，Cargo 强制整棵依赖图仅选 1 个版本——若库 A 写死 `=1.2.3` 而库 B 要求 `^1.3.0`，同属 `(1, *, *)` 桶却交集为空，解算立刻失败。反之 0.8.5 与 0.9.2 分属 `(0, 8, *)` 与 `(0, 9, *)` 两个桶，Cargo 允许它们并存链接，但若库 A 在公有 API 暴露 `rand` 0.8 类型而库 B 期待 `rand` 0.9 同名类型，`rustc` 会因 crate 标识不同拒绝编译。

### 2.2 为什么 Cargo 不是 MVS：最高兼容版本、回溯求解与钻石依赖算例

2018 年 2 月 Russ Cox 在《Minimal Version Selection (Go & Versioning, Part 4)》确立了 Go Modules 原则：每个模块只声明最低版本下界、拒绝上限与排除约束，递归合并构建列表后对同名模块取最大下界，绝不擅自升到未被请求的更新补丁 [[15]](https://research.swtch.com/vgo-mvs)。这换来多项式图遍历与无锁高保真复现，但代价是获取安全补丁需显式执行 `go get`，且跨主版本靠 `/v2` 路径后缀隔离。

Cargo 则做出对称取舍 [[1]](https://doc.rust-lang.org/cargo/reference/resolver.html)：新建 `Cargo.lock` 或执行 `cargo update` 时，每个兼容桶优先尝试最高的非 `yanked` 版本，令新工程默认拿到最新补丁，同时由 `Cargo.lock` 锁死后续复现（已锁版本即使事后被 `yanked` 仍可继续构建）。因为清单允许 `< 1.5`、`= 1.2.3` 等上限约束，且相同 `package.links` 原生库标识在全图至多出现 1 份 [[1]](https://doc.rust-lang.org/cargo/reference/resolver.html)，Cargo 需使用带启发式排序的回溯求解：优先展开约束最窄的节点，遇区间为空或 `links` 冲突时回溯尝试次高版本。

以 `calc/21.py` 构造钻石依赖算例：应用 `app` 声明 `rust-version = "1.80.0"`，同时依赖 `http-lib ^1.1.0`（要求 `codec ^1.1.0`、`rand ^0.8.5`）与 `auth-lib ^1.2.0`（要求 `codec ^1.2.0`、`rand ^0.9.0`）；源站存在 `codec` 1.1.0（MSRV 1.65）、1.2.0（MSRV 1.70）、1.4.2（MSRV 1.78）、1.5.0（MSRV 1.85）、1.5.1（MSRV 1.85，已 `yanked`）与 2.0.0（MSRV 1.85），以及 `rand` 0.8.5、0.9.0、0.9.2。运行 `python3 calc/21.py` 得到精确对照：

| 解算策略 | `codec` 选中版本 | `rand` 选中版本 | `codec` 1.5.1 (`yanked`) 处置 | Rust 1.80 下编译结果 |
|---|---|---|---|---|
| Go MVS 模型 | 1.2.0 | 同路径单版本；跨主版本靠 `/v2` | 不适用 | 通过（未获取 1.4.2 修复） |
| Cargo `resolver = "2"` | 1.5.0 | 0.8.5 与 0.9.2 双版本共存 | 自动跳过（除非已在旧锁中） | 失败（1.5.0 需 Rust 1.85 > 1.80） |
| Cargo `resolver = "3"` | 1.4.2 | 0.8.5 与 0.9.2 双版本共存 | 自动跳过 | 通过（优选 `msrv <= 1.80` 最高版） |

![Cargo 选高 vs Go MVS 选低：四维解算对照](assets/21-cargo-crates-mvs/fig-05.svg)

当锁文件原先固定在 `codec` 1.2.0 与 `rand` 0.9.0，在 `resolver = "3"` 下执行 `cargo update` 后的 `Cargo.lock` 精准变更如下（2.0.0 跨出 `^1` 桶不触碰，1.5.0 因 MSRV 超出 1.80 被让位，`rand` 0.8.5 与 0.9.2 继续双桶共存）：

```diff
 [[package]]
 name = "codec"
-version = "1.2.0"
+version = "1.4.2"
 source = "registry+https://github.com/rust-lang/crates.io-index"
-checksum = "2a...old_sha256"
+checksum = "9f...new_sha256"

 [[package]]
 name = "rand"
-version = "0.9.0"
+version = "0.9.2"
```

需要单点推进或回退时，执行 `cargo update -p codec --precise 1.4.2` 可把变更半径压在单个节点内。

### 2.3 Resolver v3（MSRV 感知，RFC 3537）与 PubGrub 演进路径

Rust 1.84 之前，Cargo 选高策略存在显著的 MSRV 断层：上游库在兼容次版本里抬高 `rust-version` 或切换 Edition 后，无锁下游老编译器构建会直接失败（2025 年 2 月 Edition 2024 稳定后 `base64ct` 1.7.0 与 `bytemuck_derive` 1.9.1 击穿下游 MSRV 的完整复盘见 [RS-04](./04-edition-2015-2018-2021-2024.md) 第 5.1 节）。

2025 年 1 月，Rust 1.84 依 RFC 3537 稳定了 MSRV 感知解算器 `resolver = "3"`，并于 2025 年 2 月随 Rust 1.85 的 Edition 2024 成为默认选项 [[14]](https://rust-lang.github.io/rfcs/3537-msrv-resolver.html)[[19]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)[[20]](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)。其行为由 `.cargo/config.toml` 的 `resolver.incompatible-rust-versions` 控制：v1/v2 默认为 `"allow"`（完全忽略 MSRV），v3 默认为 `"fallback"`——优先选 `dep.rust_version <= pkg.rust_version` 的最高版本（未声明 `rust-version` 时以当前 `rustc` 版本为准），仅当全量无兼容版时回退至最高版交由编译器报错 [[1]](https://doc.rust-lang.org/cargo/reference/resolver.html)[[19]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)。同时自 Rust 1.79 起，`cargo add` 也会自动挑选兼容 MSRV 的版本写入清单；CI 验证最新依赖组合时，可用 `CARGO_RESOLVER_INCOMPATIBLE_RUST_VERSIONS=allow cargo update` 临时覆盖 [[19]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)。

在底层求解器演进上，Cargo 现役手写回溯器与其他模块耦合过紧、冲突报错难以阅读，也不便接入 CVE 感知等策略。Rust 官方于 2025H1 项目目标设立 `pubgrub-in-cargo`（`rust-lang/goals#110`），由 Jacob Finkelman 主导构建完整对齐 Cargo 语义的独立 `pubgrub-rs` 求解库 [[21]](https://goals.rust-lang.org/2025h1/pubgrub-in-cargo.html)。PubGrub 采用冲突驱动子句学习（CDCL），每次回溯提炼最小不可满足子句以剪枝并输出清晰因果解释；Astral 用 Rust 开发的 Python 包管理器 `uv` 亦采用 `pubgrub` 作核心求解器（叠加虚拟包与环境标记分叉），其生产验证与优化正持续反哺 Cargo [[21]](https://goals.rust-lang.org/2025h1/pubgrub-in-cargo.html)。

---

## 第 3 章 · Feature 累加公理与特性统一：从 v1 污染到 v2/v3 隔离

版本解算确定了依赖节点，特性解算（Feature Resolution）决定每个节点编译时打开哪些 `#[cfg(feature = "...")]` 分支。单包能编而 Workspace 失败或产物体积膨胀的根因，绝大多数落在特性统一（feature unification）。

### 3.1 Feature 的累加性不变量、`dep:` 语法与 300 特性上限

The Cargo Book 为特性系统确立了一条累加公理（additive）：开启任意 feature 仅允许增加功能、trait 实现或后端，不可禁用既有 API 或改变原行为；同一构建域内多处依赖同一 crate 时，Cargo 对全部请求取集合并集、只编译一份带并集特性的 crate，因此任意组合同时启用都应能通过编译 [[2]](https://doc.rust-lang.org/cargo/reference/features.html)。

由此可直接识别两类高发误用：其一是互斥特性（如把 `no-std` 或 `sync-only` 设为与 `std`/`async` 互斥的开关），一旦上游任意依赖打开 `std` 便全图崩溃——正确做法是默认正向包含 `default = ["std"]`，由裸机调用方以 `default-features = false` 关闭。其二是隐式可选依赖泄漏：Rust 1.60 之前，声明 `gif = { version = "0.12", optional = true }` 会自动暴露同名公有特性 `gif`，令作者无法在不破坏 SemVer 下隐藏依赖名。Rust 1.60 稳定了命名空间语法 `dep:gif`（不再自动生成同名 feature）与弱依赖特性 `subcrate?/serde`（仅当 `subcrate` 已被其他边启用时才联动开启其 `serde` 特性，不强行拉入新依赖） [[2]](https://doc.rust-lang.org/cargo/reference/features.html)。为防自动生成绑定 crate 令索引 JSON 膨胀，新发布至 `crates.io` 的包还受单包至多 300 个 features 的硬上限约束 [[2]](https://doc.rust-lang.org/cargo/reference/features.html)。

### 3.2 Feature Resolver v1 到 v2 的三类隔离边界与编译放大算术

Edition 2015/2018 默认的 `resolver = "1"` 对整棵依赖图做无差别全局并集。典型破损场景是：裸机目标 `fw-core`（`thumbv7em-none-eabihf`）为 `serde` 关闭了 `default-features` 以保 `no_std`，但引入运行在 x86_64 宿主机的过程宏 `fw-macros`（依赖 `serde` 的 `std` 特性）后，v1 会把宿主侧的 `std` 污染进目标侧，导致固件报找不到 `std`。

Rust 1.51（2021 年 3 月）稳定的 `resolver = "2"`（Edition 2021 默认，v3 完整继承）切断了三类污染边界 [[16]](https://blog.rust-lang.org/2021/03/25/Rust-1.51.0/)[[1]](https://doc.rust-lang.org/cargo/reference/resolver.html)：

1. **非活动平台依赖（Target-specific）**：`[target.'cfg(windows)'.dependencies]` 在构建 Linux/Wasm 时不再并入特性；
2. **宿主构建依赖（Build & Proc-macro）**：`[build-dependencies]` 与过程宏在宿主机独立解算特性，必要时对同一 crate 分别编译宿主与目标两份单元，彻底保住 `no_std` 与交叉编译；
3. **开发测试依赖（Dev-dependencies）**：常规 `cargo build` 不并入 `[dev-dependencies]` 特性（执行 `cargo test` 时仍合并以保证测试与库共享同一类型）。

![Feature Resolver 三代流转：隔离宿主与 MSRV](assets/21-cargo-crates-mvs/fig-06.svg)

需特别留意虚拟工作区（根 `Cargo.toml` 仅有 `[workspace]` 无 `[package]`）：它无法从根 `[package].edition` 推断解算器版本，老仓库若漏写 `resolver = "2"` 或 `"3"` 会静默退回 v1 [[8]](https://doc.rust-lang.org/cargo/reference/workspaces.html)。

以 `calc/21.py` 对 8 成员 Workspace（含 `fw-core` 裸机库、`fw-macros` 过程宏、`api-srv` 服务端及 5 个带可选特性的业务库）做编译单元放大复算：

| 构建场景与参数 | 目标端编译 crate 数 | 宿主端独立单元数 | 激活特性数 | 总编译单元数 | 干净全量编译耗时（算例） |
|---|---:|---:|---:|---:|---:|
| `fw-core` 构建（`resolver = "1"`） | 31（`std` 污染） | 混入目标端 | — | 失败 | 失败（`no_std` 击穿） |
| `fw-core` 构建（`resolver = "2"`） | 18（纯净 `no_std`） | 14（独立） | — | 32 单元 | 正常通过 |
| 单包 `cargo build -p api-srv` | 64 | 含在总数 | 22 | 64 单元 | 14.5 s（1.00× 基线） |
| 全区 `cargo build --workspace --all-features` | 188 | 含在总数 | 96（4.36×） | 188 单元（2.94×） | 46.4 s（3.20×） |

即便启用 `resolver = "2"`，在根目录盲跑 `--workspace --all-features` 仍会让激活特性膨胀 4.36×、编译单元增加 2.94×、冷编译拉长 3.20×。正式构建宜锁定 `-p <bin>` 加精确特性清单，将特性矩阵组合测试交由 `cargo hack --feature-powerset` 夜间单独执行。

---

## 第 4 章 · Registry 协议、私有源与构建脚本：从 Git 克隆到 Sparse HTTP 与 `build.rs` 边界

依赖图解算的输入来自远端 Registry 索引，下载解压之后则可能触发宿主机上的 `build.rs` 脚本——这两处构成了 Cargo 构建链路里最大的网络成本与执行安全边界。

### 4.1 `crates.io` 索引目录布局与 Sparse HTTP 协议（RFC 2789）

无论 Git 还是 Sparse 协议，Cargo Registry 索引均按包名长度分层哈希以防单目录文件数膨胀 [[6]](https://doc.rust-lang.org/cargo/reference/registry-index.html)：1 字节名落 `1/{name}`，2 字节落 `2/{name}`，3 字节落 `3/{first-char}/{name}`，4 字节及以上落全小写 `{first-two}/{second-two}/{name}`（如 `se/rd/serde`）。每个文件为 NDJSON，每行对应一个已发布版本，记录 `deps`、64 位 SHA-256 `cksum`、`features`、`yanked`、`links` 与 `rust_version` [[6]](https://doc.rust-lang.org/cargo/reference/registry-index.html)：

```json
{"name":"serde","vers":"1.0.219","deps":[{"name":"serde_derive","req":"=1.0.219","features":[],"optional":true,"default_features":true,"target":null,"kind":"normal"}],"cksum":"5f0e2c6ed6606019b4e29e69dbaba95b11854410e5347d525002456dbbb786b6","features":{"default":["std"],"derive":["serde_derive"],"std":[]},"yanked":false,"links":null,"rust_version":"1.31"}
```

早期 Cargo 靠完整克隆 `crates.io-index` Git 仓库同步索引，随着包数突破十万级，无状态 CI 每次启动都要先拉数百 MiB 历史对象却只读百余个文件。2019 年 RFC 2789 提出改用 HTTPS 静态文件按需拉取，经 HTTP/2 多路复用直连 CDN 边缘缓存，并用 `ETag`/`If-None-Match` 在二次检查时返回 `304 Not Modified` [[13]](https://rust-lang.github.io/rfcs/2789-sparse-index.html)。Rust 1.68（2023 年 3 月）稳定了 `sparse` 协议与 `https://index.crates.io/`，Rust 1.70（2023 年 6 月）正式将其设为 `crates.io` 默认协议 [[17]](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)[[18]](https://blog.rust-lang.org/2023/06/01/Rust-1.70.0/)（切换后受限防火墙需放行 `https://index.crates.io`，旧 `$CARGO_HOME/registry/*/github.com-*` 目录可清理）。

![Sparse HTTP 按需拉取替代全量 Git 克隆时序](assets/21-cargo-crates-mvs/fig-07.svg)

经 `calc/21.py` 复算无状态 CI（日均 100 次、月计 3,000 次；历史 Git 索引 450.0 MiB 基线 vs Sparse 平均 2.5 KiB/包）的流量差异：

| 依赖包数 $`K`$ | Git 全量索引单次 | Sparse HTTP 单次 | 单次降幅 | 3,000 次/月 Git 流量 | 3,000 次/月 Sparse 流量 |
|---:|---:|---:|---:|---:|---:|
| 50 个 | 450.0 MiB | 125.0 KiB（0.12 MiB） | 3,686.4× | 1,318.4 GiB | 0.36 GiB |
| 150 个 | 450.0 MiB | 375.0 KiB（0.37 MiB） | 1,228.8× | 1,318.4 GiB | 1.07 GiB |
| 500 个 | 450.0 MiB | 1,250.0 KiB（1.22 MiB） | 368.6× | 1,318.4 GiB | 3.58 GiB |

### 4.2 私有 Registry（RFC 2141）、认证提供方与离线 Vendor 链路

Cargo 经 RFC 2141（Alternative Registries）于 Rust 1.34（2019 年 4 月）稳定了替代源机制 [[12]](https://rust-lang.github.io/rfcs/2141-alternative-registries.html)（常被混淆的 RFC 2495 实际对应 MSRV，而非替代源）。配置时在 `.cargo/config.toml` 声明 `sparse+` 索引地址并在 `Cargo.toml` 标注 `registry = "<name>"` [[5]](https://doc.rust-lang.org/cargo/reference/registries.html)：

```toml
# .cargo/config.toml
[registries.private-reg]
index = "sparse+https://crates.example.internal/index/"

[registry]
global-credential-providers = ["cargo:macos-keychain", "cargo:libsecret", "cargo:wincred", "cargo:token"]

# Cargo.toml
[dependencies]
private-auth = { version = "0.4", registry = "private-reg" }
```

配套治理边界有三：`crates.io` 拒收任何依赖替代源的 `cargo publish` 请求以保公网自包含 [[5]](https://doc.rust-lang.org/cargo/reference/registries.html)；Rust 1.74 稳定的 `registry-auth` 与 `credential-process` 将索引读取、下载与发布全链路纳入系统密钥链或外部凭据进程鉴权，替代明文 `credentials.toml` [[5]](https://doc.rust-lang.org/cargo/reference/registries.html)；面对公网抖动或气隙离线构建，通过 `cargo vendor` 加 `[source.crates-io] replace-with = "vendored-sources"` 切换本地归档即可零外网完成可复现编译。

### 4.3 `build.rs` 编译期代码生成与过程宏的取舍边界

Package 根目录的 `build.rs` 会在编译包本体前由宿主机工具链编为可执行文件先行运行 [[7]](https://doc.rust-lang.org/cargo/reference/build-scripts.html)。它与过程宏（展开与 `proc-macro2`/`quote`/`syn` 详 [RS-22](./22-macros-decl-proc.md)）的分工清晰：

- **`build.rs` 职责**：探测与编译 C/C++ 原生库（经 `cc`/`pkg-config` 并以 `package.links` 强制全图唯一链接）、将 Protobuf/C 头文件等外部 IDL 转译生成 `.rs` 写入 `OUT_DIR` 供 `include!` 引入 [[7]](https://doc.rust-lang.org/cargo/reference/build-scripts.html)。自 Rust 1.77 起推荐使用双冒号指令 `cargo::rerun-if-changed=build.rs`；注意 `OUT_DIR` 不会在构建间自动清空，且漏写 `rerun-if-changed` 会让 Cargo 监视全目录变动致反复重跑 [[7]](https://doc.rust-lang.org/cargo/reference/build-scripts.html)。
- **过程宏职责**：输入仅为 Rust 语法 `TokenStream`，在 `rustc` 前端动态加载宿主 dylib 展开代码，不碰外部 C 工具链，代价是引入 `syn`/`quote` 宿主编译耗时。
- **共同安全边界**：两者在 `cargo check`、`cargo build` 乃至 IDE 后台 `rust-analyzer` 刷新时均于宿主机无沙箱执行任意 Rust 代码 [[23]](https://blog.rust-lang.org/2022/09/14/cargo-cves/)[[25]](https://blog.rust-lang.org/inside-rust/2023/09/01/crates-io-malware-postmortem/)，未经审查的三方依赖可在编译期直接读取凭据与外连网络。

![build.rs 与过程宏在构建图里的边界对照](assets/21-cargo-crates-mvs/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：从 Registry 中断、解包漏洞到供应链投毒

SHA-256 校验与类型隔离守住了版本一致性，却挡不住中央源站发布缺陷、本地归档解包漏洞与恶意依赖投毒三类真实风险。

### 5.1 【公开事故】`crates.io` 全站下载中断 13 分钟（2023-07-20）

- **时间与症状**：2023 年 7 月 20 日 12:17 至 12:30 UTC（约 13 min），`crates.io` 全部 crate 下载失败；期间站点均承 4.71K req/s（含 Cargo 自动重试），按 `calc/21.py` 复算 $`780\ \text{s} \times 4{,}710\ \text{req/s} = 3{,}673{,}800`$ 次（复盘披露约 3.7M 失败请求），全球未命中本地缓存的 CI 均中断 [[22]](https://blog.rust-lang.org/inside-rust/2023/07/21/crates-io-postmortem/)。
- **根因**：7 月 19 日合入的 PR `#6834` 将 AWS S3 访问迁至 `object_store` crate 并重构下载重定向 URL 拼接，漏写一处斜杠 `/`，将 `https://crates.io/api/v1/crates/smallvec/1.10.0/download` 错误重定向至无法解析的 `https://static.crates.iocrates/smallvec/smallvec-1.10.0.crate`（正确为 `static.crates.io/crates/...`） [[22]](https://blog.rust-lang.org/inside-rust/2023/07/21/crates-io-postmortem/)。
- **处置**：触发部署的工程师在 Grafana 看到重试引发的请求率异常飙高，同时收到社区成员在 Zulip 附 GitHub Issue `#6850` 的反馈，立即在 Heroku 回滚版本于 12:30 UTC 恢复，并在 staging 验证修复后重发 [[22]](https://blog.rust-lang.org/inside-rust/2023/07/21/crates-io-postmortem/)。
- **遗留与教训**：`crates.io` 随后将端到端下载核验纳入 staging 冒烟测试。消费侧工程集群依赖公网单点源存在热修阻塞风险，核心流水线宜配本地缓存镜像或预演 `cargo vendor` 离线切换。

### 5.2 【公开事故】Cargo `.crate` 归档解包安全漏洞三连击（CVE-2022-36113 / 36114 & CVE-2023-38497）

- **时间与症状**：2022 年 9 月 14 日与 2023 年 8 月 3 日，Rust Security Response WG 连续披露三项 Cargo 解压 `.crate`（`tar.gz`）至 `$CARGO_HOME` 的文件系统漏洞 [[23]](https://blog.rust-lang.org/2022/09/14/cargo-cves/)[[24]](https://blog.rust-lang.org/2023/08/03/cve-2023-38497/)：前两项波及替代源用户（`crates.io` 服务端已提前拒收畸形包），第三项覆盖修复前全部 UNIX（Linux/macOS）Cargo 版本。
- **根因**：
  1. **CVE-2022-36113**：Cargo 解压完毕后向根目录 `.cargo-ok` 写入 `"ok"`，旧版未禁止归档内预埋指向宿主机任意路径的 `.cargo-ok` 符号链接，导致 Cargo 覆写目标文件前 2 B [[23]](https://blog.rust-lang.org/2022/09/14/cargo-cves/)。
  2. **CVE-2022-36114**：解压未限制输出总字节数，替代源上传高压缩比「zip bomb」`.crate` 可耗尽构建机磁盘 [[23]](https://blog.rust-lang.org/2022/09/14/cargo-cves/)。
  3. **CVE-2023-38497**：UNIX 下解压直接照搬归档头权限位而无视系统 `umask`；若归档含全局可写文件，同机其他本地用户可篡改 `$CARGO_HOME/registry/src/` 缓存源码，在受害者下次编译时实现本地代码执行 [[24]](https://blog.rust-lang.org/2023/08/03/cve-2023-38497/)。
- **处置**：2022 年 9 月 22 日 Rust 1.64 修复了 CVE-2022-36113/36114（提供 Rust 1.63.0 源码补丁） [[9]](https://doc.rust-lang.org/cargo/CHANGELOG.html)[[23]](https://blog.rust-lang.org/2022/09/14/cargo-cves/)；2023 年 8 月 3 日 Rust 1.71.1（Cargo CLI 1.71.1 / `cargo` crate 0.72.2+）修复 CVE-2023-38497，强制套用 `umask` 并在访问缓存时自动清空旧版 Cargo 留下的不安全解压目录 [[24]](https://blog.rust-lang.org/2023/08/03/cve-2023-38497/)。
- **遗留与教训**：多租户 Runner 与共享开发机需锁工具链 ≥ Rust 1.71.1 并为独立 `CARGO_HOME` 设 `0700` 目录权限。

### 5.3 【公开事故】`crates.io` 恶意 `build.rs`（2023-08）与运行时窃密 crate（2025-09 `faster_log` / `async_println`）

- **时间与症状**：两起官方复盘的投毒事件分别击中编译期与运行期：2023 年 8 月 16 日，Phylum 的 Louis Lang 举报 9 个仿冒热门包的 typosquat crate [[25]](https://blog.rust-lang.org/inside-rust/2023/09/01/crates-io-malware-postmortem/)；2025 年 9 月 24 日，Socket Threat Research Team 的 Kirill Boychenko 举报于 2025 年 5 月 25 日发布、潜伏 122 天的 `faster_log`（7,181 次下载）与 `async_println`（1,243 次下载），合计 8,424 次（`calc/21.py` 折合日均 69.0 次） [[26]](https://blog.rust-lang.org/2025/09/24/crates.io-malicious-crates-fasterlog-and-asyncprintln/)。
- **根因**：2023 年 8 月的 9 个包在 `build.rs` 植入外泄代码，编译期即向 Telegram 频道回传宿主机 OS、公网 IP 与地理位置（一版更捆绑拉起 PuTTY 安装器） [[25]](https://blog.rust-lang.org/inside-rust/2023/09/01/crates-io-malware-postmortem/)。2025 年 9 月两包则完全保留合法日志库功能且避开 `build.rs` 以躲过编译期检测，改在运行时日志打包阶段扫描文件内容中的以太坊私钥（`0x` + 64 十六进制）、Solana Base58 私钥与字节数组并外传远端接口 [[26]](https://blog.rust-lang.org/2025/09/24/crates.io-malicious-crates-fasterlog-and-asyncprintln/)。
- **处置**：2023 年 8 月团队接报即 yank 全部 9 包并封号，于 8 月 18 日 17:22 UTC 从 `static.crates.io` 物理删除，日志确认仅自动扫描器与镜像拉取 [[25]](https://blog.rust-lang.org/inside-rust/2023/09/01/crates-io-malware-postmortem/)；2025 年 9 月 24 日 15:34 UTC 团队封号并永久删除两包，确认无下游传递依赖 [[26]](https://blog.rust-lang.org/2025/09/24/crates.io-malicious-crates-fasterlog-and-asyncprintln/)。
- **遗留与教训**：事后下架难以覆盖长达 122 天的窗口期，引入新依赖需核查包名拼写、维护史、`build.rs` 行为，并在 CI 叠加 `cargo audit`/`cargo deny` 与出网隔离。

### 5.4 【示意】Workspace 特性统一放大与 SemVer 双版本钻石依赖推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/21.py` 复算得出）。

某网关团队在 8 成员 Workspace 内共存裸机嵌入库 `fw-core`（`thumbv7em-none-eabihf`，`no_std`）、宿主过程宏 `fw-macros`、核心服务 `api-srv` 与 5 个特性隔离业务库。集成前暴露两起典型构建故障：

1. **虚拟工作区漏配 `resolver` 致 `no_std` 击穿**：为 `fw-core` 引入 `fw-macros` 后，因根 `Cargo.toml` 为虚拟工作区且未显式写 `resolver = "2"`，Cargo 退回 v1，将 `fw-macros` 宿主依赖 `serde` 的 `std` 特性传染进目标构建，使目标侧依赖从 18 个胀至 31 个并立刻报 `no_std` 编译错误；补上 `resolver = "3"` 后宿主 14 单元与目标 18 单元彻底隔离（32 独立单元），构建恢复。
2. **CI 全量 `--all-features` 叠加 `rand` 双主版本膨胀**：CI 统一执行 `cargo test --workspace --all-features`，将 `api-srv` 原本 64 单元、22 特性、14.5 s 的冷编译放大至 188 单元（2.94×）、96 特性（4.36×）、46.4 s（3.20×）；同时两子库分别依赖 `rand ^0.8.5` 与 `rand ^0.9.0` 造成 `Cargo.lock` 双版本并存，并在共享随机数接口重构时触发同名 `RngCore` 类型不匹配。用 `cargo tree -d` 定位对齐 `rand ^0.9` 并拆分精确单包构建后回落基线。

![依赖故障排查三问：先查锁与源，再查特性脚本](assets/21-cargo-crates-mvs/fig-09.svg)

---

## 第 6 章 · Runbook：依赖解算、锁文件治理与供应链安全核查清单

- [ ] **CI 强制锁文件不可漂移门禁**：应用与服务仓提交 `Cargo.lock`，全部构建测试加 `--locked`（离线用 `--frozen`），锁漂移允许次数阈值 = 0，触发变更即阻断合并。命令：`cargo build --release --locked && cargo test --locked`。机制：第 1.2 节与 [RS-04](./04-edition-2015-2018-2021-2024.md) MSRV 击穿案例。
- [ ] **核查 Workspace 显式声明 `resolver` 与 `rust-version`**：检查根 `Cargo.toml`（尤其虚拟工作区）是否设 `resolver = "2"`/`"3"` 与 `package.rust-version`，缺失项阈值 = 0；维护老 MSRV（< Rust 1.78）时同步核对 `Cargo.lock` 未自动升至 v4。命令：`rg -n "^(resolver|rust-version)\s*=" Cargo.toml && head -n 5 Cargo.lock`。机制：第 1.2、2.3、3.2 节 [[9]](https://doc.rust-lang.org/cargo/CHANGELOG.html)[[19]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)。
- [ ] **治理 `Cargo.lock` 中的跨主版本重复依赖**：核心底层库（`http`/`bytes`/`rand`/`tokio`/`syn`）重复版本数 > 1 即评估对齐升级，全局多版本 crate 占比 > 10.0% 触发专项收口。命令：`cargo tree -d --invert`。机制：第 1.1、2.2 节与 `rust-1.91.1/Cargo.lock` 8.3% 基线 [[28]](https://github.com/rust-lang/rust/blob/1.91.1/Cargo.lock)。
- [ ] **审计特性统一传染源与冗余特征**：产物二进制体积异常增长 > 15.0% 或 `no_std`/Wasm 报 `std` 缺失时，绘制特性传播图并用 `default-features = false`、`dep:` 与 `?/` 弱特性收敛。命令：`cargo tree -e features -i <crate-name>`。机制：第 3.1–3.2 节 [[2]](https://doc.rust-lang.org/cargo/reference/features.html)。
- [ ] **拦截已知漏洞、已 `yanked` 版本与违规许可证**：CI 接入 `cargo audit` 与 `cargo deny`，High/Critical 通告、已撤回锁版本或黑名单许可证阈值 = 0，检出即阻断。命令：`cargo audit --deny warnings && cargo deny check advisories bans licenses sources`。事故：第 5.3 节恶意包与撤回处理 [[25]](https://blog.rust-lang.org/inside-rust/2023/09/01/crates-io-malware-postmortem/)[[26]](https://blog.rust-lang.org/2025/09/24/crates.io-malicious-crates-fasterlog-and-asyncprintln/)。
- [ ] **核验构建机工具链不低于 CVE 修复基线**：巡检共享 Runner 与开发机 `cargo --version`，低于 `cargo 1.71.1`（对应 Rust 1.71.1 / `cargo` crate `0.72.2`）立即升级并清理旧缓存，确认 `$CARGO_HOME` 权限 `0700`（多用户可写阈值 = 0）。命令：`cargo --version && stat -c '%a %n' "${CARGO_HOME:-$HOME/.cargo}" 2>/dev/null || stat -f '%Lp %N' "${CARGO_HOME:-$HOME/.cargo}"`。事故：CVE-2022-36113/36114 & CVE-2023-38497 [[23]](https://blog.rust-lang.org/2022/09/14/cargo-cves/)[[24]](https://blog.rust-lang.org/2023/08/03/cve-2023-38497/)。
- [ ] **确认无状态 CI 全量启用 Sparse HTTP 协议**：核验 Rust ≥ 1.70 或 `registries.crates-io.protocol = "sparse"`；索引阶段耗时 > 10 s 或单次流量 > 10 MiB 时排查旧环境变量是否强制回退 `git` 并清理残留 `github.com-*` 目录。命令：`env | grep -i CARGO_REGISTRIES ; cargo build -v --locked 2>&1 | head -n 30`。机制：第 4.1 节 [[18]](https://blog.rust-lang.org/2023/06/01/Rust-1.70.0/)。
- [ ] **配置私有源密钥链认证并清理明文 Token**：启用 `[registry] global-credential-providers` 系统密钥链或外部凭据进程，代码仓与镜像中明文 `credentials.toml` 阈值 = 0；核查 `package.publish` 白名单防闭源包误发公网。命令：`rg -n "publish\s*=" Cargo.toml crates/*/Cargo.toml`。机制：第 4.2 节 [[5]](https://doc.rust-lang.org/cargo/reference/registries.html)[[12]](https://rust-lang.github.io/rfcs/2141-alternative-registries.html)。
- [ ] **建立公网源中断的离线 Vendor 应急预案**：核心发布仓预演 `cargo vendor` 与 `[source.crates-io] replace-with` 切换，确保公网 `crates.io` 遇 13 min 级中断时 5 min 内可离线完成热修。命令：`cargo vendor --locked vendor && cargo build --offline --locked`。事故：第 5.1 节 `crates.io` 下载中断 [[22]](https://blog.rust-lang.org/inside-rust/2023/07/21/crates-io-postmortem/)。
- [ ] **静态审计新增依赖的 `build.rs` 与过程宏风险面**：引入新外部包或大版本升级时，用 `cargo metadata` 清点全部 `custom-build` 与 `proc-macro` 目标，未登记外连或进程拉起脚本阈值 = 0。命令：`cargo metadata --format-version 1 | python3 -c 'import json,sys; d=json.load(sys.stdin); print("\n".join(f"{p[\"name\"]}@{p[\"version\"]}" for p in d["packages"] if any(k in t["kind"] for t in p["targets"] for k in ("custom-build","proc-macro"))))'`。事故：2023-08 恶意 `build.rs` [[25]](https://blog.rust-lang.org/inside-rust/2023/09/01/crates-io-malware-postmortem/)。
- [ ] **排查增量构建失效与 `build.rs` 漏打 `rerun-if-changed`**：未改源码却反复重编时开启 `--timings` 定位慢单元，核对 `build.rs` 是否漏发 `cargo::rerun-if-changed` 或在 `OUT_DIR` 外写文件。命令：`cargo build --timings && rg -n "rerun-if-changed" build.rs crates/*/build.rs`。机制：第 4.3 节 [[7]](https://doc.rust-lang.org/cargo/reference/build-scripts.html)。
- [ ] **精准推进单点依赖升级与双轨 MSRV 回归**：禁用无参数全局 `cargo update` 直接合入生产，改用 `--dry-run` 与 `-p <pkg> --precise <ver>`，并配合 `CARGO_RESOLVER_INCOMPATIBLE_RUST_VERSIONS=allow` 与目标 MSRV 工具链双轨核验；本地算例复算运行 `python3 calc/21.py`。命令：`cargo update --dry-run && cargo +1.80 check --locked`。机制：第 2.2–2.3 节 [[19]](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)。

---

## 延伸阅读

本书相邻篇目：

- [RS-04｜所有权与借用｜Edition：2015 / 2018 / 2021 / 2024 的兼容与跃迁](./04-edition-2015-2018-2021-2024.md)：Edition 2024 升级引发的 MSRV 断层案例与跨 Edition 互操作契约。
- [RS-07｜类型与容器｜trait、coherence 与孤儿规则](./07-trait-coherence-orphan.md)：孤儿规则为何以 Crate 为边界，以及跨主版本同库共存对 trait 实现的影响。
- [RS-08｜类型与容器｜泛型、单态化与动态分派的代价](./08-generics-monomorphization.md)：多版本依赖与跨 crate 泛型单态化如何叠加放大二进制体积与编译耗时。
- [RS-22｜编译器与规格｜声明宏、过程宏与 proc-macro2/quote/syn](./22-macros-decl-proc.md)：承接第 4.3 节，拆解过程宏在宿主端的编译、加载与 `TokenStream` 展开。

兄弟书相关篇目：

- [Go 源码长卷 · GS-21 Go Modules 与 MVS](https://zyaochen.github.io/go-source-scroll/21-go-modules-mvs/)：对照 Go 最小版本选择算法、主版本 `/v2` 路径后缀与 `go.sum` 校验链。
- [SRE-Platform · 05 CI/CD 流水线韧性](https://zyaochen.github.io/sre-platform/05-cicd-pipeline-resilience/) 与 [06 制品库与镜像分发](https://zyaochen.github.io/sre-platform/06-artifact-registry-image-distribution/)：构建缓存隔离、私有源高可用与上游制品库中断容灾实践。
- [SRE-Security · 16 供应链 SLSA 与 Sigstore](https://zyaochen.github.io/sre-security/16-supply-chain-slsa-sigstore/)：制品来源证明、SBOM 治理与软件供应链防投毒体系。

---

## 参考文献

[1] The Rust Project Developers. The Cargo Book: Dependency Resolution (2025) [https://doc.rust-lang.org/cargo/reference/resolver.html](https://doc.rust-lang.org/cargo/reference/resolver.html)

[2] The Rust Project Developers. The Cargo Book: Features (2025) [https://doc.rust-lang.org/cargo/reference/features.html](https://doc.rust-lang.org/cargo/reference/features.html)

[3] The Rust Project Developers. The Cargo Book: SemVer Compatibility (2025) [https://doc.rust-lang.org/cargo/reference/semver.html](https://doc.rust-lang.org/cargo/reference/semver.html)

[4] The Rust Project Developers. The Cargo Book: Specifying Dependencies (2025) [https://doc.rust-lang.org/cargo/reference/specifying-dependencies.html](https://doc.rust-lang.org/cargo/reference/specifying-dependencies.html)

[5] The Rust Project Developers. The Cargo Book: Registries (2025) [https://doc.rust-lang.org/cargo/reference/registries.html](https://doc.rust-lang.org/cargo/reference/registries.html)

[6] The Rust Project Developers. The Cargo Book: Registry Index (2025) [https://doc.rust-lang.org/cargo/reference/registry-index.html](https://doc.rust-lang.org/cargo/reference/registry-index.html)

[7] The Rust Project Developers. The Cargo Book: Build Scripts (2025) [https://doc.rust-lang.org/cargo/reference/build-scripts.html](https://doc.rust-lang.org/cargo/reference/build-scripts.html)

[8] The Rust Project Developers. The Cargo Book: Workspaces (2025) [https://doc.rust-lang.org/cargo/reference/workspaces.html](https://doc.rust-lang.org/cargo/reference/workspaces.html)

[9] The Rust Project Developers. The Cargo Book: Changelog (2025) [https://doc.rust-lang.org/cargo/CHANGELOG.html](https://doc.rust-lang.org/cargo/CHANGELOG.html)

[10] The Rust RFC Book. RFC 1977: Public & Private Dependencies (2017) [https://rust-lang.github.io/rfcs/1977-public-private-dependencies.html](https://rust-lang.github.io/rfcs/1977-public-private-dependencies.html)

[11] Ed Page. Rust RFC 3516: Public/Private Dependencies (Superseding RFC 1977) (2023) [https://rust-lang.github.io/rfcs/3516-public-private-dependencies.html](https://rust-lang.github.io/rfcs/3516-public-private-dependencies.html)

[12] The Rust RFC Book. RFC 2141: Alternative Registries (2017) [https://rust-lang.github.io/rfcs/2141-alternative-registries.html](https://rust-lang.github.io/rfcs/2141-alternative-registries.html)

[13] Kornel Lesiński. Rust RFC 2789: Sparse Index (2019) [https://rust-lang.github.io/rfcs/2789-sparse-index.html](https://rust-lang.github.io/rfcs/2789-sparse-index.html)

[14] Ed Page. Rust RFC 3537: MSRV-Aware Dependency Resolver (2023) [https://rust-lang.github.io/rfcs/3537-msrv-resolver.html](https://rust-lang.github.io/rfcs/3537-msrv-resolver.html)

[15] Russ Cox. Minimal Version Selection (Go & Versioning, Part 4) (2018) [https://research.swtch.com/vgo-mvs](https://research.swtch.com/vgo-mvs)

[16] The Rust Release Team. Announcing Rust 1.51.0: Cargo's New Feature Resolver (2021) [https://blog.rust-lang.org/2021/03/25/Rust-1.51.0/](https://blog.rust-lang.org/2021/03/25/Rust-1.51.0/)

[17] The Rust Release Team. Announcing Rust 1.68.0: Cargo's sparse protocol (2023) [https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/](https://blog.rust-lang.org/2023/03/09/Rust-1.68.0/)

[18] The Rust Release Team. Announcing Rust 1.70.0: Sparse by default for crates.io (2023) [https://blog.rust-lang.org/2023/06/01/Rust-1.70.0/](https://blog.rust-lang.org/2023/06/01/Rust-1.70.0/)

[19] The Rust Release Team. Announcing Rust 1.84.0: Cargo considers Rust versions for dependency version selection (2025) [https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/](https://blog.rust-lang.org/2025/01/09/Rust-1.84.0/)

[20] The Rust Release Team. Announcing Rust 1.85.0 and Rust 2024 (2025) [https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/)

[21] Jacob Finkelman. Rust Project Goals 2025H1: Extend pubgrub to match cargo's dependency resolution (2025) [https://goals.rust-lang.org/2025h1/pubgrub-in-cargo.html](https://goals.rust-lang.org/2025h1/pubgrub-in-cargo.html)

[22] Tobias Bieniek (crates.io team). crates.io Postmortem: Broken Crate Downloads (2023) [https://blog.rust-lang.org/inside-rust/2023/07/21/crates-io-postmortem/](https://blog.rust-lang.org/inside-rust/2023/07/21/crates-io-postmortem/)

[23] The Rust Security Response WG. Security advisories for Cargo (CVE-2022-36113, CVE-2022-36114) (2022) [https://blog.rust-lang.org/2022/09/14/cargo-cves/](https://blog.rust-lang.org/2022/09/14/cargo-cves/)

[24] The Rust Security Response WG. Security advisory for Cargo (CVE-2023-38497) (2023) [https://blog.rust-lang.org/2023/08/03/cve-2023-38497/](https://blog.rust-lang.org/2023/08/03/cve-2023-38497/)

[25] Adam Harvey (crates.io team). crates.io Postmortem: User Uploaded Malware (2023) [https://blog.rust-lang.org/inside-rust/2023/09/01/crates-io-malware-postmortem/](https://blog.rust-lang.org/inside-rust/2023/09/01/crates-io-malware-postmortem/)

[26] Walter Pearce (crates.io team). crates.io: Malicious crates faster_log and async_println (2025) [https://blog.rust-lang.org/2025/09/24/crates.io-malicious-crates-fasterlog-and-asyncprintln/](https://blog.rust-lang.org/2025/09/24/crates.io-malicious-crates-fasterlog-and-asyncprintln/)

[27] The Rust Project Developers. Rust 1.91.1 Source: compiler/rustc_session/src/config.rs (2025) [https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_session/src/config.rs](https://github.com/rust-lang/rust/blob/1.91.1/compiler/rustc_session/src/config.rs)

[28] The Rust Project Developers. Rust 1.91.1 Source: Cargo.lock (2025) [https://github.com/rust-lang/rust/blob/1.91.1/Cargo.lock](https://github.com/rust-lang/rust/blob/1.91.1/Cargo.lock)

[29] sunface. 《Rust 语言圣经》（rust-course）Cargo 与包管理指南 (2025) [https://github.com/sunface/rust-course](https://github.com/sunface/rust-course)

---

上一篇：[RS-20｜编译器与规格｜MIR、borrow checker 与 Polonius](./20-mir-borrow-checker.md) · [目录](./README.md) · 下一篇：[RS-22｜编译器与规格｜声明宏、过程宏与 proc-macro2/quote/syn](./22-macros-decl-proc.md)
