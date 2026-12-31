# Rust 源码长卷

一本按「机制 → 源码 → 演进」三步讲清 Rust 从 1.0 到 1.91 的手绘读本。

正文在 [`book/`](book/README.md)，从总览 RS-00 读起。在线阅读：<https://zyaochen.github.io/rust-source-scroll/>；本地预览：`pip install -r docs-site/requirements.txt && mkdocs serve`。

所属系列：[语言源码长卷与 nginx](https://zyaochen.github.io/lang.html)（跨书检索与运行时对比实验台）。

## 这本书在做什么

Rust 在 1.0 承诺「内存安全 + 零开销抽象」，十一年里真正在演化的是它如何把借用检查、trait 求解、Drop 展开、Pin、async 状态机、同步原语、分配器与验证排障工具链一步步改写成经得起生产验证的编译器与标准库实现。

这本书的目标很朴素：让你写下一行 `.await`、`Mutex::lock()`、`dyn Trait` 或 `MaybeUninit<T>` 时，知道它在 `rustc` 和 `library/` 里对应哪段代码、是哪个 RFC 或 Edition 改的、为什么改、历史上踩过哪些坑，以及线上如何用 Miri、Sanitizer 与火焰图验证排障。

- **23 篇正文 + 1 篇总览**，七阶段：所有权与借用 → 类型与容器 → 语言机制 → 并发与同步 → 内存与不安全 → 编译器与规格 → 安全、Sanitizer 与排障工具链
- **208 张手绘 SVG**（每篇 9 张 + 总览 1 张，统一由 [sketch-figure](https://github.com/zyaochen/skills) 引擎在 spec 上确定性生成，禁止 `<foreignObject>` 与外链字体）
- **71 起公开事故**（全部来自 RustSec / CVE / 官方与工程团队复盘）与 **6 条单命令探针**（[`probes/`](probes/README.md)：用本机 `rustc`/`cargo` 直接观察生态位、LLVM IR、`panic=unwind/abort`、Miri 与 Sanitizer）
- **655 条一手引用**，全部来自 doc.rust-lang.org、rust-lang/rust、Rust RFCs、RustSec、LLVM、Tokio 与公开工程复盘

它不教「Rust 语法怎么写」——已有《The Rust Programming Language》与《Rust 语言圣经》。它聚焦在：为什么编译器在这里报错或放行、标准库这一层到底做了什么、跨 Edition 与版本演进替换了什么。

## 它建立在三本公开底书之上

- [sunface · Rust 语言圣经](https://course.rs/)
- [The Rustonomicon](https://doc.rust-lang.org/nomicon/)
- [Rust Async Book](https://rust-lang.github.io/async-book/)

本书重写了其中机制主线，逐条对齐到 **Rust 1.91.1**（`ed61e7d7e`）源码、RFC 与官方 release note；原底书未覆盖的新演进（Edition 2024、`hashbrown` Swiss Table 与 `foldhash`、新 Trait Solver、AFIT、`Pin` 与 `UnsafePinned`、Tokio 1.41–1.54 调度与自动装箱、Futex Mutex、Polonius Next、Cargo `resolver = "3"`、Strict Provenance 等）均按一手源码与公开文档续写。

## 目录结构

| 路径 | 内容 |
|---|---|
| `book/README.md` | RS-00 总览、阅读路线与问题速查 |
| `book/NN-slug.md` | 第 NN 篇正文，文件名编号与标题里的 `RS-NN` 一致 |
| `book/assets/NN-slug/fig-KK.svg` | 配图 SVG（已生成可直接浏览） |
| `figures/NN-slug/KK.json` | 配图 spec：判断句标题、结构要素、数字与来源 |
| `probes/` | 单命令编译器/运行时探针，说明见 [`probes/README.md`](probes/README.md) |
| `book.json` | 篇号前缀、阶段名与门禁阈值 |
| `tools/check_book.py` | 全书门禁：标题格式、引用一一对应、配图标题对账、Runbook 清单、篇幅与禁用词 |
| `tools/build_figures.py` | 从 spec 生成 SVG；`--check` 校验已提交的 SVG 是否与 spec 一致 |
| `mkdocs.yml`、`docs-site/` | 在线阅读站配置、构建钩子与锁定依赖 |

## 本地校验

```bash
python3 -m unittest discover -s tools     # check_book 单测
python3 -m unittest discover -s docs-site # MkDocs 构建钩子单测
python3 tools/check_book.py --all         # 全部 Markdown 门禁检查
python3 tools/build_figures.py --check    # 配图 spec ↔ SVG 一致性
```

## 限制

- 所有事实只用公开来源。「公开事故」标【公开事故】并附复盘或通告链接；按机制构造的算例标【示意】，参数与算式在正文给出；`probes/` 仅作机制层面的可复现观察，不替代目标硬件压测。
- 算例与布局模型锚定 64 位小端（x86-64 / AArch64）与 Rust 1.91.1 源码，不替代真实线上负载的基准压测。
- 版本号与源码路径随 Rust 迭代推进会逐步变化。如发现过期或疏漏，欢迎提 Issue。

## 许可

[MIT](LICENSE)。文中引用的官方文档、RFC、论文与公开技术复盘，版权归原作者所有。
