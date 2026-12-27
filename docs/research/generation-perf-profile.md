# 生成流水线分阶段耗时与内存剖析（Issue #281）

本记录对应 [#281](https://github.com/lIlIIlIll/cjdoc/issues/281)（`E2-1`），通过 `CJDOC_STAGE_PROFILE` 环境变量与 [`scripts/profile_generation.py`](../../scripts/profile_generation.py) 在本机 Linux 实测采集，为后续性能优化（#282 渲染并行、#283 增量复用、#284 10k+ 容量与 RSS 压降）提供定量归因。

> 注意：以下数据为单机本机观测样本（非固定隔离 CPU 队列或 GitHub runner 门禁结果），不替代 `scripts/perf_gate.py` 或 `docs/maintainer/reader-scale.md` 的成对门禁。

## 实测环境与复现命令

- 工具链：`Cangjie Compiler: 1.2.1 (cjnative)` / `Cangjie Project Manager: 1.2.1`，static stdx 1.2.1
- 堆配置：`cjHeapSize=2GB`
- 命令参数：`--semantic source --lint-profile off --format json --format html`（使用独立临时缓存目录分别测 Cold 与 Warm）
- 复现入口：

```bash
python3 scripts/profile_generation.py \
  --binary target/release/bin/main \
  --project . --format json --format html --jobs 1
```

## 实测数据

### 1. `tests/fixtures/projects/basic`（`formats=json,html`, `jobs=1`）

| Stage | Cold ms | Cold % | Cold RSS MiB | Warm ms | Warm % | Warm RSS MiB |
|---|---:|---:|---:|---:|---:|---:|
| `source.collect` | 134 | 9.3% | 61.1 | 9 | 1.0% | 51.8 |
| `source.metadata_cfg_comments` | 0 | 0.0% | 61.2 | 0 | 0.0% | 52.0 |
| `semantic.analyze` | 0 | 0.0% | 61.2 | 0 | 0.0% | 52.1 |
| `binding.bind` | 0 | 0.0% | 61.7 | 0 | 0.0% | 53.0 |
| `quality.i18n_lint_examples` | 2 | 0.1% | 61.8 | 4 | 0.4% | 57.9 |
| `projection.public` | 8 | 0.6% | 64.0 | 13 | 1.4% | 63.6 |
| `doc_ir.roundtrip_validate` | 111 | 7.7% | 107.5 | 83 | 8.8% | 97.1 |
| `render.artifacts` | 411 | 28.6% | 102.3 | 295 | 31.4% | 118.8 |
| `output.commit_and_overhead` | 773 | 53.7% | 58.6 | 535 | 57.0% | 69.5 |
| **Total (peak RSS)** | **1439** | **100.0%** | **119.4** | **939** | **100.0%** | **135.4** |

### 2. 自举项目 `.`（`formats=json,html`, `jobs=1`）

| Stage | Cold ms | Cold % | Cold RSS MiB | Warm ms | Warm % | Warm RSS MiB |
|---|---:|---:|---:|---:|---:|---:|
| `source.collect` | 49173 | 21.3% | 97.9 | 28862 | 13.4% | 99.2 |
| `source.metadata_cfg_comments` | 4 | 0.0% | 98.1 | 14 | 0.0% | 99.8 |
| `semantic.analyze` | 13 | 0.0% | 107.5 | 27 | 0.0% | 108.9 |
| `binding.bind` | 194 | 0.1% | 186.8 | 257 | 0.1% | 174.6 |
| `quality.i18n_lint_examples` | 156 | 0.1% | 237.1 | 196 | 0.1% | 267.4 |
| `projection.public` | 4255 | 1.8% | 243.5 | 4454 | 2.1% | 241.8 |
| `doc_ir.roundtrip_validate` | 28249 | 12.3% | 717.4 | 30670 | 14.3% | 610.6 |
| `render.artifacts` | 65247 | 28.3% | 223.9 | 71571 | 33.3% | 213.1 |
| `output.commit_and_overhead` | 83191 | 36.1% | 94.1 | 78784 | 36.7% | 93.4 |
| **Total (peak RSS)** | **230482** | **100.0%** | **1021.7** | **214835** | **100.0%** | **1006.2** |

### 3. 自举项目 `.`（`formats=json,html`, `jobs=4`）

| Stage | Cold ms | Cold % | Cold RSS MiB | Warm ms | Warm % | Warm RSS MiB |
|---|---:|---:|---:|---:|---:|---:|
| `source.collect` | 16295 | 7.9% | 125.0 | 12988 | 7.3% | 122.6 |
| `source.metadata_cfg_comments` | 68 | 0.0% | 126.1 | 9 | 0.0% | 123.8 |
| `semantic.analyze` | 24 | 0.0% | 126.2 | 16 | 0.0% | 126.8 |
| `binding.bind` | 229 | 0.1% | 204.9 | 343 | 0.2% | 199.9 |
| `quality.i18n_lint_examples` | 134 | 0.1% | 248.6 | 121 | 0.1% | 284.1 |
| `projection.public` | 4082 | 2.0% | 233.6 | 4485 | 2.5% | 244.6 |
| `doc_ir.roundtrip_validate` | 25723 | 12.5% | 658.5 | 25987 | 14.6% | 695.8 |
| `render.artifacts` | 74795 | 36.4% | 226.0 | 57237 | 32.1% | 241.9 |
| `output.commit_and_overhead` | 84046 | 40.9% | 99.4 | 77109 | 43.2% | 104.8 |
| **Total (peak RSS)** | **205396** | **100.0%** | **972.3** | **178295** | **100.0%** | **1051.1** |

## 关键结论与 Top 3 热点

1. **Top 1 耗时：`output.commit_and_overhead`（占 `self` 总耗时 36.1%–43.2%，约 77–84s）**
   - 即使在极小的 `basic` fixture 上也占 53.7%–57.0%（535–773ms）。
   - 该阶段主要包含 `src/output/` 事务提交对约 15,188 个 spool 产物的逐文件校验、落盘、重命名与清理，且完全串行，不受 `--jobs` 加速。
   - **对 Phase 2 的指导**：#283（增量复用跳过未变动文件的提交与重写）和事务提交批量/并行校验是降低总墙钟时间的最大单一杠杆。

2. **Top 2 耗时：`render.artifacts`（占 `self` 总耗时 28.3%–36.4%，约 57–75s）**
   - `jobs=1` 与 `jobs=4` 下耗时基本持平，证明当前 `--jobs` 仅覆盖了 `source.collect`（`jobs=4` 将冷解析从 49.2s 降至 16.3s，提速 **3.0x**），而页面渲染完全单线程。
   - **对 Phase 2 的指导**：#282 将 `--jobs` 扩展到 HTML/Markdown 渲染（保持确定性顺序提交）预计可将该阶段压缩 2–3x。

3. **Top 3 耗时 + Top 1 内存峰值主因：`doc_ir.roundtrip_validate`（占 12.3%–14.6% 耗时 / 26–31s，直接制造 ~1.05 GiB 峰值 RSS）**
   - 在 `projection.public` 结束时，进程 RSS 仅 **233–244 MiB**；进入 `src/public_engine.cj` 中的 `decodeDocIr(encodeDocIr(result))` 后，RSS 瞬间飙升至 **1,021–1,051 MiB 峰值**（阶段结束回落到 610–717 MiB，进入 `render.artifacts` 后 GC 回收回 **213–242 MiB**）。
   - 该步骤在每次正式生成中完整序列化整份 Doc IR 再完整反序列化为一个丢弃的临时对象树，且随后 `render.artifacts` 还要再次编码 `docs.json`。
   - **对 Phase 2 的指导**：#284 在保证 schema/预算校验等价的前提下消除或流式化该整包 round-trip 分配，有望**单点将 `self` 峰值 RSS 从 ~1.05 GiB 压降至 ~350–450 MiB**，并直接节省 ~26–31s 墙钟时间。

## Phase 2 实测复验（#284：消除冗余 Doc IR Round-Trip 与精确 `CJDOC3027` 归因）

在同机同环境（STS 1.2.1 + static stdx，`cjHeapSize=2GB`，`--jobs 4`）对 `main@3649c90e`（Before）与 `#284` 改动（After：内存内补齐完整 typed schema 校验、消除 `encodeDocIr` / `finishGeneratedDocumentation` / `validateTypedDocumentationSet` 中的冗余 `decodeDocIr` 整包解析、拆分 `projectPublicationDocumentation` 释放中间 `JsonNode` DOM）做配对测量：

| 场景（`.`，`jobs=4`） | 指标 | Before (`main@3649c90e`) | After (`#284`) | 变化 |
|---|---|---:|---:|---:|
| `formats=json` | Cold Total | 60,340 ms | 25,273 ms | **-58.1% (2.39x)** |
| `formats=json` | Warm Total | 52,907 ms | 18,384 ms | **-65.3% (2.88x)** |
| `formats=json` | `doc_ir.validate` | 22,050 ms | 556 ms | **-97.5% (39.7x)** |
| `formats=json` | Peak RSS (Cold / Warm) | 986.3 / 965.3 MiB | 322.1 / 364.5 MiB | **-67.3% / -62.2%** |
| `formats=json,html` | Cold Total | 150,777 ms | 99,245 ms | **-34.2%** |
| `formats=json,html` | Warm Total | 161,239 ms | 94,154 ms | **-41.6%** |
| `formats=json,html` | `render.artifacts` (Warm) | 58,020 ms | 25,531 ms | **-56.0% (2.27x)** |
| `formats=json,html` | Peak RSS (Cold / Warm) | 990.5 / 996.3 MiB | 519.8 / 529.6 MiB | **-47.5% / -46.8%** |

### 固定输入的 v21 编码等价性（#304）

冻结 `92e4882778c005f52f5e65af0bee304687251a8c` 的完整源码和配置（tree `be434d63871b442b4cb4da575683fe1b7cf30a57`）。使用 STS 1.2.1、静态 stdx、产品编译选项和 `cjHeapSize=2GB`，分别运行两份 `cjdoc generate --project <同一份源码> --semantic source --lint-profile off --jobs 4 --format json --no-cache --output <独立目录>`：

| 构建提交 | 主程序 SHA-256 |
|---|---|
| `92e48827`（#298 前） | `3ad4adf4592fc35e02db883a0b52996a2e44594759bbb6e454a4bd411ac303f3` |
| `6a427829`（#298 后） | `55a8f7c63e765e41b643dd6697109604e7f8dbbf4a2d80b162604bc38ecc8f20` |

两份 `docs.json` 逐字节相同，SHA-256 均为 `35213cf919dd5eb5989536d7ff176685e2e67294da8216b55a9e3058729c9346`。均保留 7,413 个声明，`status` 与 `apiCollectionState` 均为 `partial`，无 `CJDOC3027`。该结果只证明相同输入上的 v21 编码等价，不代表 10k 容量或跨版本字节一致。

### 10k 声明语料 `CJDOC3027` 精确归因

对 `scripts/reader_corpus.py --declarations 10000` 生成的固定 10k 语料执行 `--semantic source --lint-profile off --format json`，细分后的 `CJDOC3027` 明确报告：

```text
warning[CJDOC3027]: generated documentation exceeded codec or output resource limits and was replaced by a bounded fallback: invalid Doc IR domain at $.declarations[5305].documentation.localizedTexts.markdown.children[0].children[0]: Markdown occurrence budget exceeded (32769 > 32768)
```

该实测首次确认：10k 语料在不放宽 `DOC_IR_MAX_MARKDOWN_OCCURRENCES = 32768` 硬预算的前提下，触顶的直接原因是 Doc IR v21 对每个带注释声明同时存储了 `comment.markdown` 与 `localizedTexts[*].markdown` 重复 AST 节点（单声明 6–9 个节点，至第 5,305 个声明触顶 32,768）。本阶段严格保持既有 64 MiB / 131,072 / 32,768 硬上限不放宽，将该去重结构优化留待 Phase 3 协调的 **Doc IR v22** 统一处理。
