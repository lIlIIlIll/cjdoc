# cjdoc 0.8.0 完整实施计划

**下一个破坏性版本：0.8.0。** 本计划以 `main@4662b8ff` 为起点，Phase 5–10 是同一发行目标下的实施阶段，不是独立的产品版本。不要求向后兼容。

Doc IR v23 等编号指数据协议版本；命令中的示例库版本与 cjdoc 发行版本无关。新增命令、配置和目录均为设计提案。分片大小、重复验证次数、性能目标和工期为初步估计，需经原型实测校准后，在正式验收前冻结。

## 一、总体目标

| 维度 | 当前状态 | 0.8.0 目标 |
|---|---|---|
| 文档模型 | Doc IR v22，单体 JSON | Doc IR v23，分片、去重、按需加载 |
| 工程规模 | 10k 已实测，余量有限 | 50k 正式验收，100k 压力测试 |
| 增量生成 | 源码缓存、HTML 页面缓存 | 声明级依赖追踪与增量生成 |
| 本地预览 | 150ms 目录轮询 | 原生文件事件、精确失效 |
| API 管理 | 双版本差异、版本选择器 | 完整 API 演进与迁移分析 |
| 质量治理 | 全量 lint、覆盖率 | 增量门禁、基线、SARIF |
| 跨平台 | Windows 存在能力缺口 | Linux、macOS、Windows 功能一致 |
| 搜索 | 全量静态索引 | 分片索引、跨版本联合搜索 |
| AI 集成 | MCP Tools、Resources | 批量查询、关系分析、分页差异 |
| 开发体验 | CLI 为主 | CLI + IDE + 环境诊断 |
| 性能治理 | 历史基线不可直接比较 | 可复现、持续生效的性能门禁 |

以上是验收目标，不是当前已经实现的能力。

#### 明确允许的破坏性变更

- 删除旧版 Doc IR decoder 和旧 schema 支持。
- 重构公开模型 API，不保留过渡接口。
- 重构命令行参数与 `cjdoc.toml`。
- 重构 HTML、Markdown 和机器产物目录。
- 删除旧 URL 别名页面。
- 重构缓存格式、输出所有权清单和事务格式。
- 重构 Query、MCP 工具及搜索索引协议。
- 删除为旧版本生成器保留的兼容逻辑。
- 重新建立 golden、性能基线和浏览器验收基线。

**不兼容不意味着降低正确性要求。** 旧输入明确拒绝，旧输出目录不得误删；源码真实性、资源上限、离线可用性、事务安全、确定性继续保留。

---

## 二、目标架构

```mermaid
flowchart TD
    A[仓颉项目 / Workspace] --> B[Project Discovery]
    B --> C[Input Snapshot]
    C --> D[Source Parser]
    C --> E[CHIR Provider]
    D --> F[Semantic Binding]
    E --> F
    F --> G[Symbol Graph]
    G --> H[Documentation Analysis]
    H --> I[Doc IR v23 Store]

    I --> J[Query Engine]
    I --> K[Incremental Planner]
    I --> L[API Evolution Engine]

    K --> M[HTML Renderer]
    K --> N[Markdown Renderer]
    K --> O[Search Index Builder]

    L --> P[API History / Diff]
    L --> Q[Quality Gate]

    J --> R[MCP Server]
    J --> S[CLI Query]
    J --> T[IDE Integration]

    M --> U[Transactional Publisher]
    N --> U
    O --> U
    P --> U

    V[Native File Watcher] --> C
    U --> W[Static Site / Preview]
```

核心变化是：**将 Doc IR 从一次性序列化结果升级为可独立读取、可增量更新的文档存储模型。**

解析、分析、渲染、查询、版本比较不再各自构建大量重复的中间数据。

### 模块划分

沿用现有合理边界，新增或重构以下模块。

- src/
  - cli/ — 命令解析、诊断输出、环境检查
  - project/ — 项目发现、构建配置、输入快照
  - filesystem/ — 跨平台文件访问、原生监听
  - source/ — lexer、AST、声明与注释提取
  - semantic/ — AST fallback、CHIR 语义补充
  - provider/ — semantic provider 生命周期
  - binding/ — 符号身份、声明与语义绑定
  - graph/ — 符号关系、反向引用、依赖图
  - documentation/ — Markdown、标签、示例、图片
  - model/ — Doc IR v23 逻辑模型
  - storage/ — 分片编码、读取、索引与资源预算
  - incremental/ — 变更检测、失效传播、缓存
  - quality/
    - lint/
    - coverage/
    - baseline/
    - api_diff/
    - sarif/
  - evolution/ — API 历史、版本映射与迁移
  - query/ — 冻结快照与结构化查询
  - mcp/ — MCP 工具和资源协议
  - render/
    - html/
    - markdown/
    - search/
    - agent/
  - output/ — 事务提交、锁与恢复
  - versions/ — 多版本站点合成
  - preview/ — 本地预览与实时刷新
  - schema_data/ — 当前协议定义

不以移动文件为重构目标。每次调整必须减少重复规则、消除依赖倒置或解决可测量的资源问题。

---

## 三、Phase 5：可靠性与性能基础

**目标：先恢复可信的工程基线，再进行大规模架构改造。**

### P5-01：声明诊断索引化

对应 O1。

**主要文件**

- `src/render/agent/agent_declarations.cj`
- `src/render/agent/agent_snapshot.cj`
- `src/query/chapters.cj`
- `src/render/html/`

当前独立声明生成会重复扫描诊断列表。

统一在冻结快照中构建：

```text
DiagnosticIndex
├── bySymbolId
├── bySourceFile
├── byCode
└── globalDiagnostics
```

只为有实际消费者的字段建立索引。

实施：

1. 枚举 HTML、Markdown、Agent、Query 的诊断筛选路径。
2. 将重复扫描合并到单次索引构建。
3. 保持同一符号内诊断的原始顺序。
4. 保留无符号诊断和文件级诊断。
5. 将索引绑定到对应受众和语言的发布投影。

**验收**

- 相关处理复杂度从 `O(N×D)` 降至 `O(N+D)`。
- 对照 1k、10k 固定语料。
- 优化前后同一版本产物逐字节一致。
- 无额外全量诊断副本。
- 保留 512 MiB 堆验收。

---

### P5-02：重构实时预览监听

合并 B1、B2、B7、O4，不拆成四个重复 Issue。

**主要文件**

- `src/cli/serve.cj`
- `src/source/`
- `src/filesystem/`
- `src/preview/`

#### 1. 修正首次构建竞态

```mermaid
flowchart TD
    A[建立监听] --> B[捕获输入快照]
    B --> C[执行构建]
    C --> D[事务发布]
    D --> E{构建期间输入变化?}
    E -->|是| B
    E -->|否| F[等待文件事件]
    F --> G[合并事件与防抖]
    G --> B
```

构建期间产生的新事件不得被成功提交操作清空。

#### 2. 建立实际输入清单

覆盖：

- `.cj` 源码。
- Markdown 指南。
- 项目 manifest、锁文件。
- `cjdoc.toml`。
- 本地图片。
- API 排序配置。
- 显式依赖源码。
- 文档索引和辅助配置。
- 后续新增的示例引用文件。

明确排除生成目录、缓存目录及工具内部临时目录。

#### 3. 原生文件监听

| 平台 | 推荐实现 |
|---|---|
| Linux | inotify |
| macOS | FSEvents |
| Windows | ReadDirectoryChangesW |
| 不支持的环境 | 有界轮询与内容摘要校验 |

平台能力通过实际 SDK 探针确认后实现。

#### 4. 变更识别

不能再只使用 `size + mtime`。

使用：

- 文件系统事件。
- 文件身份。
- 修改时间与大小。
- 必要的内容摘要。
- 周期性有界一致性核对。

处理同大小修改、时间戳恢复、原子替换、目录移动、删除后重建和事件队列溢出。

#### 5. 预览状态

明确区分：

```text
Idle → Dirty → Building → Publishing → Ready
                   ↓
                 Failed
```

失败保留上一份成功站点；后续有效修改能够自动恢复。

**验收**

- 首次构建期间编辑文件不会丢失更新。
- 修改图片可实时刷新。
- 等长、相同 mtime 的内容修改可以被识别。
- 连续编辑不会产生并发提交。
- 停止服务后无残留 watcher、线程和进程。
- 空闲阶段 CPU 占用目标低于单核 1%。

---

### P5-03：Windows 本地图片完整支持

沿用 [#277](https://github.com/lIlIIlIll/cjdoc/issues/277)。

**主要文件**

- `src/filesystem/bounded_read.cj`
- `src/documentation/assets/collector.cj`
- 图片处理与平台测试。

实施：

1. 抽离跨平台安全相对读取接口。
2. 确认 Windows SDK 和原生文件 API 能力。
3. 实现基于文件句柄的目录归属和文件身份检查。
4. 保持读取前后属于同一稳定文件观测。
5. 统一平台错误分类与图片诊断。
6. 去除 Windows 普通本地图片的无条件降级。

**验收**

- 三平台合法图片生成结果一致。
- PNG、JPEG、GIF、WebP 等现有支持格式保持一致。
- 不放松单图与累计资源预算。
- 不支持或无法证明归属的输入继续明确拒绝。
- 离线重放不重新读取原始图片。

---

### P5-04：平台稳定性与测试基础设施

沿用 [#280](https://github.com/lIlIIlIll/cjdoc/issues/280)，覆盖 #144、#184、#253、#135。

实施：

- 保留真实编译器及子进程退出码。
- 统一 stdout、stderr 和异常日志捕获。
- 建立固定 SDK、固定优化选项的重复验证任务。
- 将 runner 分配失败与产品失败分别记录。
- 将 GC、编译器异常、测试断言失败分别归类。
- 为近期浏览器 Ctrl 点击超时保留针对性复验。

建议验收：

| 场景 | 最低验证要求 |
|---|---|
| Linux 10k 生成与重放 | 连续 10 次 |
| Linux self | 连续 10 次 |
| Windows 产品构建 | 20 次独立构建记录 |
| macOS native | 10 次完整记录 |
| 浏览器关键交互 | 每个关键场景 30 次重复 |

这些是稳定性验收样本要求，不将有限次数无失败解释为运行时缺陷已经彻底消失。

---

### P5-05：恢复性能回归门禁

对应 O7、[#96](https://github.com/lIlIIlIll/cjdoc/issues/96)。

**主要文件**

- `.github/workflows/reader-scale.yml`
- `scripts/reader_capture.py`
- `scripts/reader_compare.py`
- `scripts/perf_gate.py`
- `tests/perf/`
- `docs/maintainer/reader-scale.md`

实施：

1. 冻结 `main@4662b8ff` 作为 v22 参考候选。
2. 重新采集完整 Reader 基线。
3. 固定 SDK、字体、浏览器、语料、编译参数。
4. 在候选采集前登记性能预算。
5. 将测量和性能判定拆为不同检查。
6. 保留失败、取消和重跑数据。
7. 完成冷、热各至少五组有效配对样本。

未来 CI 状态：

| 状态 | 含义 |
|---|---|
| `measured` | 完成采集 |
| `passed` | 满足性能预算 |
| `regressed` | 超出性能预算 |
| `not-comparable` | 比较条件不相同 |
| `resource-limited` | 资源限制拒绝 |
| `invalid-evidence` | 证据不完整 |

只有 `passed` 代表性能门禁通过。

---

### P5-06：统一资源预算诊断

对应 O2 的第一部分。

新增：

```bash
cjdoc generate --project . --stats
cjdoc generate --project . --stats-format json
```

输出示例：

```text
Document resource usage

Declarations          7,640
JSON objects         92,924 / 131,072
Array items         144,643 / 147,456  98.1%
Markdown nodes        2,959 / 32,768

Largest contributors
  Signature tokens    95,300
  Navigation          14,804
  Parameters           9,632
```

实现要求：

- 使用编码和渲染过程中已有计数器。
- 不额外完整解析一次 Doc IR。
- 输出各阶段耗时、缓存命中、内存预算与产物统计。
- 在真正超限前提供明确预警。
- 为降级结果提供机器可读原因。

---

## 四、Phase 6：Doc IR v23 与大规模架构重构

**这是整个计划最核心的阶段。**

考虑到不需要兼容旧版本，我建议将架构升级提前到 Phase 6，而不是等所有功能完成后再迁移。

### P6-01：分离逻辑文档模型与物理存储

当前问题：

- 单个 JSON 文档承担所有内容。
- 多次编码、解码和投影容易产生额外内存。
- 加载一个符号可能需要读取整个工程。
- 大量位置、签名与诊断重复存储。

目标：

```mermaid
flowchart LR
    A[Documentation Model] --> B[Storage Writer]
    B --> C[Manifest]
    B --> D[Shared Tables]
    B --> E[Module Shards]
    B --> F[Documentation Shards]
    B --> G[Diagnostic Shards]
    C --> H[Snapshot Reader]
    D --> H
    E --> H
    F --> H
    G --> H
    H --> I[Renderer / Query / Diff]
```

公开接口不应要求调用者理解物理分片。

推荐读取能力：

```text
DocumentationStore
    metadata()
    modules()
    packages(moduleId)
    declaration(symbolId)
    declarations(packageId)
    documentation(symbolId)
    diagnostics(symbolId)
    relations(symbolId)
    close()
```

读取接口必须返回不可变视图或独立值，不能让调用者修改共享快照。

---

### P6-02：重新设计存储目录

建议将当前单体 `docs.json` 替换为以 manifest 为入口的文档包。

- doc-ir/
  - manifest.json — 版本、项目、能力、分片清单
  - tables/
    - strings.json
    - files.json
    - types.json
  - modules/
    - module-0001.json
  - declarations/
    - shard-0001.json
    - shard-0002.json
  - comments/
    - shard-0001.json
  - diagnostics/
    - shard-0001.json
  - relations/
    - forward-0001.json
    - reverse-0001.json
  - pages/
    - shard-0001.json
  - assets/
    - content-addressed/
  - indexes/
    - symbols.json
    - packages.json

具体策略：

- 采用确定性分片。
- 分片路径不依赖本地工程绝对路径。
- 使用内容摘要校验。
- 单个分片建议控制在 1–4 MiB。
- 大型单条记录使用独立的大记录规则。
- 同时限制分片大小、累计字节、记录数量和展开工作量。
- 单个符号查询不应强制加载全部分片。

提供一个明确的导出命令用于调试和第三方工具：

```bash
cjdoc export --input doc-ir/ --format json --stdout
```

导出的是 v23 的可读逻辑视图，不是旧版 `docs.json` 兼容层。

---

### P6-03：签名、类型与字符串紧凑编码

当前 self 项目 144,643 个数组项中，95,300 个来自签名 token。

重点处理：

| 数据 | 当前方式 | 新方案 |
|---|---|---|
| 签名 | 大量字符串 token | 紧凑 token 流与字典 |
| 文件路径 | 多次重复字符串 | 文件表引用 |
| 类型 | 重复嵌套结构 | 不可变类型记录与引用 |
| 源码位置 | 重复完整位置对象 | 文件引用与范围记录 |
| Markdown | 多处重复 AST | 共享只读节点或独立文档记录 |
| 诊断 | 重复文本和位置 | 诊断码、参数与位置引用 |
| 关系 | 多处重复描述 | 统一关系边与派生索引 |

约束：

- 不允许通过简单拼接字符串破坏 token 边界。
- 不能丢失作者原文、注释位置或语义状态。
- 不从展示文本反推语义身份。
- 共享记录必须具有严格的引用合法性检查。
- 防止循环引用和过量展开。

**验收目标**

- self 文档物理体积下降至少 25%。
- 相同输入下重复生成逐字节一致。
- 通过逻辑模型对照证明信息未丢失。
- 50k 语料的预算不依赖无限制扩大单文件容量。

上述比例需先用原型确认。

---

### P6-04：统一 Symbol Graph

目前符号关系分散在 binding、renderer、query、dependency 等模块中。

建立统一关系模型：

```text
SymbolGraph
    symbols
    ownership
    inheritance
    implementations
    extensions
    overrides
    signatureReferences
    documentationReferences
    reExports
    dependencyReferences
```

关系边至少携带：

- 起点、终点。
- 关系类型。
- 模块与依赖实例身份。
- 来源证据。
- 解析状态。
- 匹配等级。
- 不可用或歧义原因。

正向关系为事实来源，反向索引通过确定性构建生成，避免两套独立逻辑产生不一致。

后续 HTML、Query、API Diff、IDE 共用。

---

### P6-05：重新设计增量生成

对应 O6。

#### 缓存层级

| 层级 | 缓存内容 |
|---|---|
| L1 | 文件内容、lexer、AST 提取结果 |
| L2 | 声明、注释与 Markdown |
| L3 | 模块绑定、语义补充、关系边 |
| L4 | 页面与机器产物 |
| L5 | 搜索索引、版本历史 |

缓存键至少覆盖：

```text
输入内容摘要
+ 相关配置摘要
+ 依赖身份
+ 编译器与 provider 版本
+ renderer 版本
+ 发布语言与受众
```

#### 精确失效规则

| 输入变化 | 必须重算 |
|---|---|
| 仅普通注释变化 | 相关声明、包摘要、搜索、机器产物 |
| 函数签名变化 | 当前声明、相关类型、引用、API diff |
| 新增重载 | 重载选择页、调用入口和路由 |
| 类型继承变化 | 正反关系页面及相关查询索引 |
| 图片变化 | 使用该图片的文档及资源清单 |
| CSS 改动 | 受影响的样式与引用产物 |
| CHIR 配置变化 | 对应语义与绑定结果 |
| 删除声明 | 当前页面、反向引用、索引、不再使用的资源 |

对于无法精确证明的失效范围，退回模块级或全量重建。

**验收**

- 增量构建与无缓存全量构建结果完全一致。
- 覆盖增加、删除、移动、重命名、修改、恢复。
- 支持连续修改和失败后恢复。
- 不能用缓存命中替代源码和依赖真实性检查。

---

### P6-06：重构多版本合站

对应 O3、B3。

将当前全量收集再输出的流程改为：

```mermaid
flowchart LR
    A[扫描版本站点] --> B[建立轻量身份与路径索引]
    B --> C[验证跨版本映射]
    C --> D[逐文件读取]
    D --> E{HTML?}
    E -->|是| F[注入版本导航]
    E -->|否| G[流式复制]
    F --> H[事务输出]
    G --> H
    H --> I[生成统一发现清单]
```

具体事项：

- 不再同时保留全部输入和全部输出内容。
- 复用现有 spool 与事务提交。
- 区分常驻内存预算、累计读取预算和发布容量预算。
- 对大型文档包采用共享的不可变内容存储。
- 重新生成 sitemap、canonical、版本导航。
- 校验 API diff 实际绑定的项目与版本。
- 版本顺序、latest 与渠道选择显式定义。

先通过测量确定新的资源预算，再正式发布新契约，不直接放宽原有检查。

**目标：** 在固定内存条件下完成至少三个 10k 站点的多版本合成验收。

---

### P6-07：统一协议升级与旧代码清理

建议一次性协调以下版本：

| 协议 | 当前 | 目标 |
|---|---|---|
| Doc IR | 22 | 23 |
| Source cache | 11 | 12 |
| Output manifest | 4 | 5 |
| API Surface | 3 | 4 |
| API Diff | 2 | 3 |
| Search Index | 12 | 13 |
| Query Request | 4 | 5 |
| Query Result | 5 | 6 |
| Machine Manifest | 4 | 5 |
| Versions | 2 | 3 |

以上为规划版本，实际只升级发生契约变化的协议。

删除：

- 旧 schema 分发库存。
- 旧版解析分支。
- 历史路径兼容页面。
- 旧协议假数据。
- 不再执行的迁移测试。
- 专门迎合旧生成器的兼容适配。

保留历史研究报告和测量证据，明确其所属版本，不作为当前实现契约。

---

## 五、Phase 7：API 生命周期与质量治理

### P7-01：API 演进历史

对应 F1。

新增命令：

```bash
cjdoc history build \
  --version 1.0.0=docs/v1 \
  --version 1.1.0=docs/v1.1 \
  --version 2.0.0=docs/v2 \
  --output history/
```

新增逻辑模型：

```text
ApiHistory
    versions
    symbolHistory
    introduction
    deprecation
    removal
    signatureChanges
    documentationChanges
    replacement
    confidence
```

身份匹配优先级：

1. 完整且一致的符号身份。
2. 明确声明的迁移映射。
3. 唯一可验证的逻辑身份。
4. 无法判断时保留 ambiguous。

不将名称相似直接认定为 API 重命名。

HTML 新增：

- 版本历史时间线。
- 新旧签名高亮。
- Breaking change 分类。
- 废弃与替代 API 导航。
- 首次出现、最后存在的版本。
- API 变更筛选页。

---

### P7-02：API Diff 深化

丰富差异分类：

| 类别 | 示例 |
|---|---|
| Source compatibility | 参数名、调用方式变化 |
| Binary compatibility | 已具备可靠证据的二进制身份变化 |
| Behavioral contract | 前置条件、后置条件、异常契约变化 |
| Documentation | 文档正文与翻译变化 |
| Metadata | 标签、注解、分组变化 |
| Availability | 平台、cfg 条件可用性变化 |
| Exposure | 重导出及公开入口变化 |

新增：

```bash
cjdoc diff old/ new/ \
  --deny-breaking \
  --deny-potentially-breaking \
  --deny-incomplete \
  --format markdown
```

重点：

- 结构变化与风险等级分离。
- 变更原因可追溯。
- 报告保留前后证据。
- `partial` 不能自动成为兼容结论。
- 没有 ABI 证据时不宣称二进制兼容。
- 行为契约文本变化不自动推断行为兼容性。

---

### P7-03：增量质量门禁

对应 F2。

新增：

```bash
cjdoc check --write-baseline quality.json

cjdoc check \
  --baseline quality.json \
  --deny-new-warnings \
  --deny-coverage-regression
```

基线身份：

```text
DiagnosticFingerprint =
    diagnosticCode
    + moduleIdentity
    + symbolIdentity
    + documentationField
    + normalizedReason
```

避免使用绝对路径和源码行号作为唯一身份。

报告分类：

- Existing：已知问题。
- New：新增问题。
- Resolved：已修复问题。
- Changed：问题类型或严重程度变化。
- Unknown：由于采集不完整无法判断。

支持项目配置：

```toml
[quality]
baseline = "docs/quality-baseline.json"
deny-new-warnings = true
deny-coverage-regression = true
require-complete = true

[quality.coverage]
public-symbols = 95
parameters = 90
examples = 80
```

不允许基线屏蔽当前真实错误、输入损坏或资源限制。

---

### P7-04：SARIF 与 CI 原生集成

新增：

```bash
cjdoc check --format sarif --output diagnostics.sarif
cjdoc check --format json --output diagnostics.json
```

提供：

- GitHub Code Scanning 可消费的 SARIF。
- 文件、行列与源码范围。
- 稳定规则编号。
- 规则说明链接。
- 修复建议。
- 基线新增与已解决状态。
- GitHub Actions、GitCode 等 CI 使用示例。

复用统一诊断模型，不再从终端文字解析诊断。

---

### P7-05：示例工程化

对应 F5。

新增按区域引用外部示例的能力。

例如：

```text
@example file="examples/basic.cj" region="parse"
```

示例系统支持：

- 完整文件引用。
- 命名区域提取。
- 平台与 SDK 适用条件。
- 共享初始化代码。
- 预期输出。
- 编译预期失败用例。
- 编译与运行验证证据。

将示例源文件纳入输入快照与增量依赖图。

**约束：**

- 默认仍不执行用户代码。
- 只有显式授权才执行。
- 保持进程、时间、内存、输出限制。
- HTML 展示捕获的代码及验证状态，不在重放阶段执行。

---

### P7-06：`cjdoc doctor`

对应 F3。

```bash
cjdoc doctor
cjdoc doctor --project .
cjdoc doctor --format json
```

诊断项：

| 分类 | 检查内容 |
|---|---|
| Installation | 产品版本、安装布局 |
| SDK | cjc、cjpm、目标平台 |
| Runtime | 动态库及运行环境 |
| CHIR | worker、协议、实际能力 |
| Project | manifest、配置、workspace |
| Dependencies | 本地依赖、缓存与索引 |
| Output | 输出目录、所有权与可写性 |
| Highlight | 内置语言、外部适配器 |
| Capacity | 既有快照预算与风险 |

输出每一项的状态、失败原因、具体修复命令。

默认只诊断，不修改机器环境，不主动安装依赖。

---

## 六、Phase 8：Reader 与搜索体验升级

### P8-01：搜索索引分片

对应 O5、F6。

将当前全量搜索索引拆为：

```text
search/
    manifest.json
    bootstrap.js
    names/
    signatures/
    descriptions/
    examples/
    relations/
```

策略：

- 首次搜索只加载名称和基础身份。
- 按查询范围选择分片。
- 详细描述和示例延迟加载。
- 有界 LRU 缓存。
- `file://` 使用兼容的离线脚本加载方式。
- HTTP 环境使用相同逻辑索引。

目标：

- 10k 工程首次搜索加载体积下降至少 60%。
- 保持离线运行。
- 分片前后相同查询结果及排序一致。

---

### P8-02：高级搜索与联合搜索

新增统一的查询表达式：

```text
kind:interface
package:std.collection
version:1.2.0
since:1.1.0
deprecated:true
implements:Reader
returns:String
has:example
has:throws
```

HTML、CLI、MCP 共享查询语义。

新增：

- 跨版本搜索。
- 跨依赖搜索。
- 重载聚合。
- 搜索结果按声明类型分组。
- 搜索条件复制与分享。
- 查询历史与最近访问。

本地历史默认仅保存在浏览器，不引入远端服务。

---

### P8-03：类型关系图与影响范围分析

对应 F4。

提供三种视图：

1. 继承和接口实现树。
2. 类型引用及反向引用。
3. API 变更影响范围。

支持：

- 深度限制。
- 模块与依赖筛选。
- 循环关系处理。
- 节点展开和折叠。
- 点击跳转到声明。
- 无 JavaScript 时保留可阅读的关系列表。

图形使用静态 SVG 与轻量交互，不增加大型前端运行时依赖。

---

### P8-04：声明页面增强

建议在现有页面体系上增加：

- API 版本时间线。
- 平台可用性标记。
- `Since`、`Deprecated` 与替代项。
- 实际验证过的示例状态。
- 来源与语义可信度。
- 参数、返回值、异常和契约的独立锚点。
- 直接复制 import、签名和使用示例。
- 同一 API 的其他版本快捷入口。

避免重复展示已有信息，将低频内容放入可展开区域。

---

### P8-05：多语言能力彻底升级

当前支持语言标签扩展，但一次发布仍最多两种语言。

建议解除语言数量与内部固定双语结构之间的耦合，改为显式、有界的语言集合。

```toml
[i18n]
default-language = "zh-CN"
languages = ["zh-CN", "en", "ja", "ko"]
fallback = ["en", "zh-CN"]
```

实现：

- 用户界面文案集中资源化。
- 多语言作者正文独立存储。
- 明确 fallback 链。
- 翻译覆盖率与缺失字段报告。
- 翻译过期检测。
- 语言间共享不变内容。
- SEO `hreflang` 与语言发现。

不通过自动翻译填充作者未提供的内容。

---

## 七、Phase 9：Agent 和编辑器生态

### P9-01：MCP / Query vNext

对应 F7。

建议将工具集控制在少量高内聚操作内。

| 工具 | 能力 |
|---|---|
| `resolve_docs` | 解析工程、版本、依赖与文档身份 |
| `search` | 联合搜索 |
| `get_symbol` | 单声明完整或按章节读取 |
| `get_symbols` | 批量声明读取 |
| `get_relations` | 有界图遍历和影响分析 |
| `diff_api` | 分页结构化 API 差异 |
| `get_history` | API 演进历史 |

Resources 扩展：

```text
cjdoc://snapshot/<id>/overview
cjdoc://snapshot/<id>/packages/<key>
cjdoc://snapshot/<id>/symbols/<key>
cjdoc://snapshot/<id>/guides/<key>
cjdoc://snapshot/<id>/examples/<key>
cjdoc://history/<id>/changes
```

设计重点：

- 使用稳定资源身份，不依赖数组序号。
- 支持分页和批量读取。
- 按完整逻辑单元计算预算。
- 提供摘要、标准、完整三级返回。
- 保留来源和可信度信息。
- 查询不触发重新生成、编译或网络访问。

---

### P9-02：Agent 查询缓存与上下文成本优化

现有 `diff_api` 每次请求都会重新构造两个 API 快照并生成完整差异报告。

建议：

- 延迟构建 API Contract Snapshot。
- 在冻结会话内进行有界复用。
- 对差异结果按查询条件分页。
- 大型正文按章节加载。
- 批量读取共享 scope 元数据。
- 为重复实体提供稳定引用。

验收：

- 同一会话重复比较不重复构建无变化快照。
- Agent 不需要下载全部 API 变更即可查看 breaking 项。
- 相同任务下测量调用次数、读取字节和耗时。
- 不通过省略必要证据换取更低读取成本。

---

### P9-03：确定性迁移指南

基于 API Diff、版本历史、废弃标记和替代项生成：

```bash
cjdoc migrate \
  --from docs/1.0 \
  --to docs/2.0 \
  --format markdown
```

输出内容包括：

- 被移除 API。
- 明确声明的替代 API。
- 参数变化。
- 类型变化。
- 导入路径变化。
- 需要人工判断的歧义项。
- 官方示例与迁移证据。

不依赖大模型，不猜测无法证明的替代关系。

---

### P9-04：IDE 集成

对应 F9。

第一阶段提供稳定的本机机器接口：

```bash
cjdoc inspect --file src/api.cj --line 42
cjdoc check --format json
cjdoc preview --symbol <id>
```

第二阶段开发编辑器插件：

- Hover 文档预览。
- 文档诊断下划线。
- 缺失注释快速修复。
- 自动生成参数说明模板。
- `@see` 引用补全。
- 示例就地验证。
- 从编辑器跳转到本地 API 站点。

优先与现有仓颉语言服务协作，不重新实现类型检查器。

---

### P9-05：统一发布与站点发现

对应 F8。

```bash
cjdoc publish prepare \
  --input site/ \
  --base-url https://docs.example.test/library/ \
  --output dist/
```

生成：

- `sitemap.xml` 或 sitemap index。
- 根 `llms.txt`。
- `robots.txt`。
- canonical 与 `hreflang`。
- 多版本导航。
- 站点完整性清单。
- 离线归档包。
- 部署前链接检查报告。

仅准备静态发布产物，不默认代替用户上传站点。

---

## 八、Phase 10：0.8.0 正式发行验收

### 1. 规模验收矩阵

| 语料 | 目标 |
|---|---|
| 100 声明 | 功能与边界 |
| 1k 声明 | 每个 PR 的常规回归 |
| 当前 cjdoc self | 真实工程回归 |
| 10k 声明 | 正式性能门禁 |
| 50k 声明 | 正式容量验收 |
| 100k 声明 | 压力测试、明确资源边界 |
| Cangjie std | 真实标准库 |
| Cangjie stdx | 真实扩展库 |
| 多模块 Workspace | 模块、重导出及依赖 |
| 多版本、多语言工程 | 合成、查询、跳转及发布 |

50k 与 100k 必须使用真实仓颉源码生成，不允许通过直接构造 JSON 或搜索索引替代。

### 2. 性能验收目标

以下为建议立项指标，正式冻结前需要通过原型测量校准。

| 指标 | 建议目标 |
|---|---:|
| self 冷生成耗时 | 较 v22 降低 30% |
| 单文件注释修改后重建 | 较全量生成降低 80% |
| 10k 生成峰值 RSS | ≤ 700 MiB |
| 50k 生成峰值 RSS | ≤ 2 GiB |
| 10k 首次搜索索引加载量 | 降低 60% |
| 10k 搜索交互 P95 | ≤ 150 ms |
| `serve` 空闲 CPU | < 1% 单核 |
| 相同输入重复生成 | 字节一致 |
| 三平台原生单测 | 零非预期失败、零降级 |
| PR CI 总墙钟 | 目标 ≤ 45 分钟 |

计时只比较同环境、同输入、同功能范围的数据。跨 Doc IR 版本比较逻辑等价性，不要求不同 wire 版本的字节相同。

### 3. 发布门禁

所有正式发行必须同时完成：

- 产品 CLI 与 CHIR worker 构建。
- 三平台原生单测。
- Schema 与 golden 一致性。
- JSON 编解码往返。
- 增量与全量生成等价性。
- HTML 全站链接校验。
- 浏览器桌面、移动端及缩放测试。
- 无 JavaScript 和离线阅读测试。
- MCP / Query 真实协议测试。
- 外部高亮适配器验收。
- 标准库、扩展库和 self 验收。
- 多语言与多版本组合验收。
- 性能基线比较。
- 正式安装包解压后的独立使用验收。
- 官方 Codex 当前 HEAD 复审与全部实际阻塞问题收口。

---

## 九、实施依赖与并行安排

```mermaid
flowchart TD
    A[Phase 5 可信基线与可靠性]
    A --> B[Doc IR v23 设计]
    A --> C[原生监听与 Windows 支持]
    A --> D[Doctor 与诊断输出]
    B --> E[分片存储与 Symbol Graph]
    E --> F[增量生成]
    E --> G[API 历史与 Diff]
    E --> H[质量基线]
    E --> I[分片搜索]
    E --> J[Query 与 MCP]
    F --> K[大型工程验收]
    G --> L[多版本发布]
    H --> M[IDE 集成]
    I --> N[Reader 验收]
    J --> O[Agent 验收]
    C --> P[三平台验收]
    D --> P
    K --> Q[0.8.0 Release]
    L --> Q
    M --> Q
    N --> Q
    O --> Q
    P --> Q
```

可以并行推进五条工作流：

| 工作流 | 职责 |
|---|---|
| Track A | Doc IR、存储、增量计算、性能 |
| Track B | Windows、文件系统、serve、稳定性 |
| Track C | API 演进、质量、示例、诊断 |
| Track D | Reader、搜索、多语言、站点发布 |
| Track E | Query、MCP、IDE、Agent 评测 |

其中 Doc IR v23 的模型、身份和预算定义必须有唯一集成负责人，不能让五条工作流各自定义一套协议。

---

## 十、GitHub 立项与 PR 拆分

建议建立六个里程碑。

| Milestone | 计划内容 | 预计工程量 |
|---|---|---:|
| M5 Reliability | P5-01 至 P5-06 | 15–25 人日 |
| M6 Architecture | P6-01 至 P6-07 | 40–65 人日 |
| M7 API Lifecycle | P7-01 至 P7-06 | 25–40 人日 |
| M8 Reader | P8-01 至 P8-05 | 25–40 人日 |
| M9 Ecosystem | P9-01 至 P9-05 | 25–40 人日 |
| M10 Release | 规模、性能、发行验收 | 15–25 人日 |
| **合计** | | **145–235 人日** |

这是初步工程估算，包含实现、测试、文档和检视修复，不包含不可预期的 SDK 缺陷修复时间及远端排队等待。

#### PR 组织原则

- 一个 PR 解决一个可独立验证的问题。
- 每个 PR 对应明确 Issue 和验收条件。
- 不再将多个互不依赖的大功能塞进同一个 PR。
- 只有必须原子切换的协议变更使用协调集成分支。
- 每个中间提交必须可构建，禁止空实现和临时兼容接口。
- 性能 PR 必须提供同源对照。
- 行为变更 PR 必须提供能区分新旧行为的测试。
- CI 通过后独立检视，再核对官方 Codex 门禁。

#### Doc IR v23 推荐实施方式

```mermaid
flowchart LR
    A[main] --> B[集成分支 v23]
    B --> C[逻辑模型与存储]
    C --> D[Encoder / Decoder]
    D --> E[Renderer 与 Query]
    E --> F[Schema 与 Golden]
    F --> G[规模与等价性验收]
    G --> H[一次性合入 main]
```

不在 `main` 长期保留新旧双格式运行路径。

---

## 十一、第一批执行清单

建议立即进入 Phase 5，按下面顺序启动。

| 顺序 | 任务 | 关联 | 优先级 |
|---|---|---|---|
| 1 | 恢复 Reader 可比较性能基线 | O7、#96 | P0 |
| 2 | 诊断索引化，消除重复扫描 | O1 | P1 |
| 3 | 首次构建、图片监听、等长修改修复 | B1、B2、B7 | P1 |
| 4 | 原生文件事件监听 | O4 | P1 |
| 5 | Windows 本地图片支持 | #277 | P1 |
| 6 | SDK 稳定性实测收口 | #280 | P1 |
| 7 | 资源预算统计与预警 | O2 | P1 |
| 8 | Doc IR v23 技术原型与容量评估 | P6 | P0 |
| 9 | Doctor 环境诊断 | F3 | P2 |
| 10 | 质量基线与 SARIF | F2 | P1 |

**先做可靠性和架构，再做产品功能，最后统一验收并发布 0.8.0。** 当前最紧迫的不是再增加几个命令，而是解决自举文档已经使用 98.1% 数组预算、大工程多版本合站不可行、性能比较门禁失效这三个结构性问题。
