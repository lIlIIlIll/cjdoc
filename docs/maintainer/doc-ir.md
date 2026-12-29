# Doc IR、schema 与 golden

Doc IR 是 renderer 的唯一输入：源码声明、注释和位置先由 frontend 绑定成内部模型，再编码为严格 JSON。使用者不需要直接编辑这个 JSON；本文面向修改产出或消费它的维护者。

## 当前版本与硬约束

- 当前逻辑视图版本是 **`cjdoc.doc-ir/23`**（`cjdoc schema doc-ir` 与 `cjdoc schema doc-ir-v23` 均为逻辑 schema 的别名），磁盘产物为分片 bundle **`doc-ir/manifest.json`**（`cjdoc.doc-ir-manifest/23`）及配套分片（物理 schema `doc-ir-v23-*` 与逻辑 schema 并列发布）。
- decoder **只接受当前版本**，不迁移旧输入，拒绝 `/22` 及更早版本。`render --input <doc-ir/>`、`verify --input <dir>`、`export --input <dir> --format json --stdout` 以及 `query`/`mcp --snapshot <doc-ir/>` 读取物理 bundle 目录并严格验证 schema、哈希与引用关系；独立逻辑 JSON 文件不被 CLI 当作输入接受。
- `generate`/`render --format json --stdout` 与库 API `encodeDocIr`/`decodeDocIr` 仍使用严格逻辑视图 `cjdoc.doc-ir/23`（内存与 Agent 传输）；`html/agent/docs.json` 是 `agent/manifest.json` 内嵌的逻辑 `/23` 伴随文件，不是独立 CLI 输入。
- `/22` 和更早的 schema 与 golden 不属于 current-only 库存；只分发当前 Doc IR schema，不保留旧版副本或迁移 receipt。
- 根字段 `apiCollectionState` 取 `resolved`、`partial` 或 `unavailable`，独立于展示用的 `status`。它在 source/provider 绑定后、highlight/lint/i18n/导航处理前采集；呈现错误不会把已采集的 API 改成不完整。
- `generator.toolchain` 自动生成时为空字符串：运行时 `cjc --version`、`--cjc` 或包装器变量都不能认证真正链接的 parser SDK 构建。目标项目的 compiler/std/stdx 身份由构建记录（`--build-context`）单独绑定，见 [document-links.md](document-links.md)。

源码定位见 [`src/render/codec/`](../../src/render/codec/)：编码先按出现次数核算预算；校验再按顺序检查模块和包归属、声明及引用、资产和页面。修改校验阶段时保留首个失败的诊断顺序。

## 公共 schema 命令

```bash
cjdoc schema list
cjdoc schema doc-ir
cjdoc schema doc-ir-v23
cjdoc schema doc-ir-v23-manifest
cjdoc schema doc-ir-v23-common
cjdoc schema search-index
cjdoc schema search-index-v12
cjdoc schema query-request
cjdoc schema query-result
cjdoc schema declaration
cjdoc schema page
cjdoc schema source-provenance
```

`docs/schema/` 的生成清单见 [`SCHEMA_NAMES`](../../scripts/repository_inputs/contracts.py)。当前公开 wire 为 Doc IR/23（逻辑 `cjdoc.doc-ir/23` 及物理 bundle 14 个 `doc-ir-v23-*` schema）、declaration/3、page/2、query-request/4、query-result/5、search-index/12 与 search-contract/3；独立来源回执为 `cjdoc.source-provenance/1`。

`just schema` 和 `scripts/check.sh cli` 使用同一校验器：核对 `cjdoc schema list`，逐个导出 schema 并与 `docs/schema/` 逐字节比较。release 包也包含当前发布 schema 与 `release-manifest.json`；发布校验要求当前 schema 与 golden 都被 Git 跟踪。

## 修改 Doc IR 的同步清单

参考 AGENTS.md 的“修改规则”，一次 wire/模型变更至少同时处理：

1. 提升 `cjdoc.doc-ir/N` 版本（破坏性变更必须提升；decoder 保持 current-only）。
2. `src/model/doc_ir_documentation.cj`、`src/model/doc_ir_metadata.cj` 及相关的 `src/model/doc_ir_*.cj` 类型。
3. JSON encoder/decoder：实现位于 `src/render/codec/`，公开入口仍在 `cjdoc.render`。保持严格行为（未知属性、重复键、类型与引用约束都拒绝）。
4. schema source：`src/schema_data/schema_doc_ir.cj` 按发布顺序组装根 schema、外部导航、声明与文档注释；对应定义在 `schema_doc_ir_*.cj`。独立发布契约按文件维护，例如 `agent_schemas.cj`、`query_schemas.cj`（请求）、`query_result_schema.cj`（结果）和 `language_artifact_schemas.cj`。
5. 重新构建后运行 `bash scripts/update_schemas.sh`，把构建产物同步到 `docs/schema/`。
6. 更新 public-contract tests 与相应单测；不要为了让测试变绿而放宽 strict codec 或手改期望产物。
7. 运行 `bash scripts/update_goldens.sh` 生成 `tests/fixtures/golden-v23/<name>/manifest.json` 等文件（golden 目录内不包一层 `doc-ir/`，生成产物位于 `out/doc-ir/`），再检查 diff。golden 不手改；更新脚本自己生成并校验。
8. 若生成输出的 Doc IR 字节发生变化，还要刷新 `tests/perf/baseline.json` 的 Doc IR identity：CI 每个 push 都跑 `python3 scripts/perf_gate.py identities --binary target/release/bin/main --evidence target/ci-evidence/perf-identities.json`，未刷新的 baseline 会让 CI 失败。性能基线的刷新与冻结规则见 [release-process.md](release-process.md) 的“Performance baseline”。
9. 跑 `bash scripts/check.sh`（至少 `native`、`cli`）确认 current-only codec round-trip、两次生成确定性、HTML 全站校验和 schema 同步。

`self` 性能 profile 的 Doc IR 包含项目的源码依赖身份，以及 `cjdoc.toml` 配置的概念页。源码库存也包含测试 `.cj` 文件，因此只改原生测试、作者正文或发布页面配置也可能改变摘要。在固定源码树实跑生成并核对产物后同步 `referenceDocsSha256`；不要改 elapsed/RSS 测量值、阈值或参考环境。只更新摘要不是性能重新标定，也不是性能回归证据。

### `scripts/update_schemas.sh`

- 从 `target/release/bin/main`（或 `main.exe`）导出一整套发布 schema，先写入 staging 再原子替换。
- 严格解析全部 schema（拒绝重复键与非有限数字），校验 `$id`、draft、版本与根契约，然后更新当前 v23 与共享 schema。
- 不发布冻结的历史 Doc IR schema；它不实现完整的官方 Draft 2020-12 meta-schema，真正的严格验证在构建的 yjson-backed decoder 与 `check.sh` 的 round-trip 中。
- 需要先构建 binary；不要手工 normalize 一个失败的期望产物。

### `scripts/update_goldens.sh`

- 先把已提交的 fixture 树归档成不可变快照，只从该快照生成，生成后再核对摘要与 Git identity，最后发布完整的 current v23 golden 集合。
- 拒绝脏的或混合来源的 fixture 输入；不保留 legacy Doc IR golden。
- `source_edges` 使用干净的外部 checkout 时，三个变量必须同时提供，且 expected commit/subtree 在生成前后都要匹配该 Git worktree：

```bash
CJDOC_SOURCE_EDGES_PROJECT=/clean/checkout/tests/fixtures/projects/source_edges \
CJDOC_SOURCE_EDGES_COMMIT=<40-hex-commit> \
CJDOC_SOURCE_EDGES_TREE=<40-hex-subtree> \
bash scripts/update_goldens.sh
```

当前 golden 覆盖 `basic`、`functions`、`types`、`extend_visibility`、`source_edges`、`unsupported`、`workspace`、`conditional-linux`、`path-dependencies` 等 fixture，由 `scripts/check.sh cli` 逐个两次生成、比较并与 golden 字节对齐。生成器和校验器都显式选择 `--semantic source`，固定源码/AST 契约，避免本机编译目标改变跨平台 golden；默认 CHIR 的自动定位、真实语义、失败回退与确定性由安装布局回归和普通 CLI 集成另行覆盖，性能 profile 仍测量默认 CHIR 路径。

## 当前 Doc IR 的分类 metadata

根对象必须包含 `metadata: {groups: [], tags: [], fields: []}`。group wire 记录严格包含 moduleId、packageName、ownerId、id、title、titles 和 order；tag 记录严格包含 moduleId、id、title 和 titles。titles 记录 language/title，数组按稳定 UTF-8 顺序编码；缺字段与 null 不可互换，未知属性被拒绝。

生成时 metadata 配置先绑定完整源码声明 scope，再随公开声明投影捕获。公开 Doc IR 只保存当前发布声明实际使用的定义；audience/cfg 等发布范围收窄后，未再被使用的定义会移除。metadata 计入原有 Doc IR 字节和对象预算，不会扩大 64 MiB 总上限。metadata title/order 不进入 SymbolId 或 API fingerprint。

`render --input` 只使用已捕获的 Doc IR/23，不读取源码目录、`cjdoc.toml` 或来源回执。Doc IR/22 及更早版本不接受迁移；若要重放旧项目内容，必须从保存的源码重新生成当前格式。

`scripts/test_declaration_metadata.py --binary PATH --output-root DIR` 从真实源码捕获双语站点，移走任务副本的源码与配置后，以 compiler guard 验证重放、查询、manifest 完整性和非 breaking 的文档变更。同页 inherited/declared owner 冲突另用明确标注的公开 Doc IR 模型输入检查：syntax provider 的 `superType` 不是 `inheritedMember` 证据，测试不会把模型场景记作编译器产出的继承语义。

## 当前 Doc IR 的逐文件源码来源

每个 `FileDoc` 都必须带 `provenance`；构造默认是 `SourceProvenance.unavailable("no_registration")`。该对象及其 `state`、`reason`、`repository`、`repositoryPath`、`sourceDigest`、`normalizedDigest`、`evidenceIdentity`、`evidenceKind` 字段在 wire 中均必需；无值写 `null`，`evidenceKind` 取 `caller_pinned_receipt` 或 `none`。公开投影和消费者按 `(moduleId, SourceRange.path)` 找对应文件，不再从 `ModuleDoc.repositoryPath` 推断来源；`ModuleDoc.repositoryPath` 已从 v18 移除。

`verified/receipt_matched` 表示登记的仓库 URL、完整小写 40 位 revision、仓内路径和调用方独立 pin 的 `cjdoc.source-provenance/1` 回执匹配，且回执中的文件摘要等于同一次捕获的源码 raw bytes。它不是 Git 对象、远端仓库、构建成功或工作树干净的独立证明。`evidenceIdentity` 是 pin 所指确切回执原始字节的 SHA-256，`evidenceKind` 必须为 `caller_pinned_receipt`。`sourceDigest` 和 `normalizedDigest` 分别记录 raw bytes 与换行归一后的捕获字节摘要。

旧 `ProjectInfo.repository` 映射生成 `declared/legacy_project_repository`：它可产生带有效源码范围的 URL，但没有文件摘要或 receipt evidence，不能标为 verified。没有登记、来源歧义、回执或文件不匹配等失败状态仍被保留；`unavailable`/`ambiguous` 不提供仓库 URL。`SourceReference` 同样要求完整字段集，并区分 `revisionKind` 的 `exact`、`ref`、`unavailable`。普通 render、Agent、Markdown 与 query replay 只投影已捕获的 `FileDoc.provenance`，不会重读源码、Git 或回执；decoder 验证 wire 结构及内部状态一致性，不重新认证调用方的信任决定。多仓登记和回执格式见[跨文档链接维护](document-links.md)。

来源回执是可选证据。模块发现完成后，回执超过单份 16 MiB、单份或累计 100,000 条文件记录，或耗尽共享辅助字节/工作预算时，受影响的 provenance 降级为 `unavailable/resource_limit`，但继续收集源码 API，包括无关文件；不提高预算，也不继续被预算拒绝的证据或 cache 工作。同一路径与 pin 的 receipt cache hit 不重复计入记录数。`CJDOC1028` 错误与有界的 `CJDOC1032` 来源警告仍保留，CLI 不把有错误的生成标为成功。模块/依赖发现或源码扫描本身超限时仍 fail closed，不能把任意截断的源码集合当作完整捕获。

`ReExportDoc.source` 指向暴露声明的文件与位置，按 exposing module 投影为单独的 `source` 记录；它与重导出目标声明自己的 `SymbolDoc.source` 是两个事实。re-export 行的来源链接标为“暴露位置”，目标声明的来源仍表示该声明的定义位置。

`ReExportDoc.targetModuleId` 与 `targetPackageName` 指向直接导入的包，不一定是声明的所有者。每个绑定分别记录 `importedName` 和 `exposedName`：别名可改变对外名，命名导入和星号不能改变。严格 replay 按每跳实际绑定验证该导入名与目标 SymbolId，最终必须到达公开或受保护的顶层声明；无支撑的循环或只有包邻接关系的路径不能当作证据。

同一包的已解析绑定按暴露名和目标 SymbolId 一次建索引；索引和实际遍历仍计入固定工作预算。只缓存通向真实声明的已证明路径，不缓存未验证的旁支。

查询结果 `relations.packageImportContext[]` 始终包含 `source`，并复用严格的 `sourceReference` 定义。即使 import 的绑定状态为 `unavailable` 或 `ambiguous`，来源仍是保留范围与明确状态的对象，不能缺失或写为 `null`；绑定状态不等于源码来源验证状态。

## Doc IR/18 的提示 AST 与本地化 scope

捕获的提示节点为 `kind="admonition"`，`literal=""`，`metadata` 恰为 `{"level":"note|warning|danger"}`，并包含非空 block children。它只能作为 `document` 的直接子节点，正文仍是节点 children；未知 metadata、inline/空/嵌套提示和其它深度的提示都不符合 current schema。Markdown/HTML/Agent/query 投影读取捕获 AST，不重新解释作者字符串。提示 marker 产生的等级只表示作者文本，不是 cjdoc 对代码风险的判定。

`DocComment.localizationScope` 在 wire 中必需，值为 `all` 或 `admonitions`，构造默认值为 `all`；`all` 保持整份注释的既有本地化行为。`admonitions` 表示仅提示可本地化：`defaultLanguage` 必须为 `null`，`localizedTexts` 只含 `note`、`warning`、`danger`，普通摘要、正文与其他标签仍来自捕获的基础注释；scope 不能由空 `localizedTexts` 推断。`DocTag.entryId` 与 `DocTag.source` 的构造默认值均为 `None`，`DocumentationText.entryId` 的构造默认值也为 `None`；三者始终是必需的 nullable wire 字段，缺值写 `null`。提示 ID 与 level/声明关联，冲突或无 ID 条目保留为 unpaired/invalid，不猜配、不丢掉作者内容。提示 wrapper、ID、来源和 scope 均参与严格重放验证与现有 Doc IR 资源预算，不提高 64 MiB、深度、对象或数组上限。

手工构造消费者 fixture 时也必须提供这些 nullable 字段；这不改变 `fieldId` / `contentLanguage` 既有的可选性。i18n 门禁同时验证必需的空值和可选元数据的独立重放。

Windows source-free 回放必须保留子进程的原生运行时 PATH，同时从工具定位入口排除 compiler/cjpm。用无编译器调用断言隔离工具链，不要通过缩窄 PATH 造成运行时 DLL 加载失败。

## 只读访问

`cjdoc.render.DocumentationStore(directory)` 打开并校验完整作者目录，`verificationScope()` 返回 `whole_bundle`。`manifest().bundleDigest` 是本次读取的规范化清单字节的 `sha256:` 摘要。默认模式打开后不再访问磁盘。两种模式都提供作者数据，不按受众删除非公开声明。

只读单个符号时，使用 `DocumentationStore(directory, verificationScope: "touched_shards")`。打开时校验清单、文件表、词表、模块和索引；读取符号时再按原清单校验声明、注释、诊断、正向关系及必要的引用。`manifest()` 的统计来自清单，不代表已遍历所有分片。此模式不支持 `metadata()`、枚举模块、包或声明，以及 `diagnostics(None)`；这些操作抛出 `IllegalStateException`。全量核验仍用 `cjdoc verify --input doc-ir`。

- `modules()`、`packages(moduleId)`、`declarations(moduleId, packageName)` 按模块区分同名包。`metadata()` 返回捕获的项目元数据。
- `declaration(symbolId)`、`documentation(symbolId, language)`、`relations(symbolId)` 在符号不存在时返回 `None`。关系返回类型关系和符号关系；注释使用与呈现器相同的语言选择规则。
- `diagnostics(Some(symbolId))` 保留原顺序和重复项，`diagnostics(None)` 返回未绑定到符号的诊断。`close()` 可重复调用，关闭后不能再次查询，已经取得的值仍可使用。

需要按受众发布时用 `DocumentationReadSnapshot`，不要直接发布作者目录。

## Doc IR/23 的紧凑记录

`pages/<language>/pages.json` 按语言拆分，`ordinal` 记录原始页面序号；全包必须恰好覆盖 `0..N-1`。重放按序号合并，不按页面 ID 排序，否则导航顺序和发布快照 ID 会变化。

`origin: "source"` 精确表示 `{"kind":"source","macroSymbolId":null}`。其余来源继续使用完整对象。带符号和位置的诊断将 `path`、`startLine`、`startColumn`、`startByte`、`endLine`、`endColumn`、`endByte` 直接写在记录上。行列从 1 开始，列和从 0 开始的偏移都按 UTF-8 字节计算。无符号或无位置时仍用 `source` 字段。

`documentation.plainSummary` 只表示一个有位置的默认语言摘要。它保留 `rawText`、`defaultLanguage`、`fieldId`、平铺位置及 `translationState`。正文是字面文本，不再解析 Markdown。解码后摘要、唯一的 `valid` 本地化字段以及可选的阅读标签共享同一棵 `document → paragraph → text` 树，计入三个节点、两条边。`translationState` 为 `null` 时没有阅读标签；`complete` 和 `fallback` 保留原文语言。若有多份译文、格式、节点位置、额外标签或引用证据，就使用完整注释。

`declaration/3` 和 `query-result/5` 保持展开的记录形状。核对机器产物时，按上述规则还原逻辑视图（`export --input <doc-ir/> --format json --stdout` 或 `html/agent/docs.json`）的紧凑字段后再逐字段比较。不要把 `plainSummary` 当作缺失注释。

## Doc IR/21 的项目注释字段

`metadata.fields` 必有。定义按 `(moduleId,id)` 排序，`uses` 按 canonical `symbolId` 排序，`values` 保留作者顺序与重复项。定义与用途必须同属模块；捕获、解码和渲染使用同一可见性规则，包括可见类型的公开扩展成员。收窄时删去失去全部用途的定义。发布、HTML 和搜索只读取冻结值，不重新解析源码或 `cjdoc.toml`。

`declaration/3` 与 `page/2` 不变。重新发布旧文档时须从保存的源码重新生成 Doc IR 和站点，不能只改 `schemaVersion`。

## 导航 wire

`navigation` 与 `TypeRef.semantic` 描述的是不同事实：前者是文档链接决策，后者是语义证据。找到文档链接不会把 `unavailable`/`partial` 语义升级为 resolved，导航的 `exact`/`manual` 也不把 `semanticState` 提升为 resolved。

### TypeRef 的平展语义字段

Doc IR `/18` 继续把三项类型语义事实命名平铺为必需的 `semanticState`、`semanticCanonical`、`semanticProvider`；后两项允许 `null`。公开的 `TypeRef.semantic: SemanticType` 模型完整保留，转换在 codec 内完成，不改变语义或导航。

### 紧凑失败记录

非 resolved、`matchLevel=none` 且 dependency/document-set/index/symbol/URL/API/language 七项上下文全空的失败，在 wire 上以恰好两项的 `[state, reason]` 保存。`state` 只能是 `unresolved`、`ambiguous`、`unavailable`，`reason` 保留完整原文。任何有上下文的失败和全部 resolved 记录仍保存完整的十字段对象；公开 `TypeNavigation` 模型始终保留十个字段。

- decoder 拒绝 resolved 的 tuple、元素数量不对的 tuple、非字符串项，以及本应使用 tuple 却写成无上下文对象的情况。
- tuple 不是成功链接、依赖版本或兼容性证据。
- `scripts/document_navigation.py` 在 wire 与完整模型之间转换（`decode_document_navigation` / `encode_document_navigation`），只做表示转换，不扫描类型名、不改变任何决定。
- `navigation: null` 只表示没有记录独立导航决策：新生成的结构 wrapper、AST 确认的 intrinsic primitive、作用域确认的泛型形参在没有独立可解析目标时不重复发布失败对象。实际 named/generic 引用（缺版本、歧义、未知依赖、隐藏目标等）的失败决策保持非空。质量报告仍统计全部结构节点、原子与非目标位置。

### 其它产物的版本

`symbol-index` 当前是 `cjdoc.symbol-index/2`；HTML 内嵌 `html/symbol-index.json` 与独立 `symbol-index/symbol-index.json` 共用生产逻辑，但路由根不同：独立索引的路由根是整个输出目录（自动加 `html/` 前缀），HTML 内嵌索引不带该前缀。`navigation-index.json` 当前是 `cjdoc.navigation-index/2`（分片续取），冻结的 `navigation-index-v1` 导出仍发布旧的 `cjdoc.navigation-index/1` 文件；API snapshot 与 diff 分别是 `cjdoc.api-surface/3` 与 `cjdoc.api-diff/2`。这些格式各自版本化，不随 Doc IR 版本一起迁移。

## 资源预算与回退

- 分片包按实际字节和物理结构分别计费。清单与普通 JSON 分片各最多 8 MiB；全局符号索引可达 32 MiB。单片最多 262,144 个对象、524,288 个数组项，类型与签名共享 1,048,576 步展开上限。目录发布还受 512 MiB 事务总量限制。
- 单文件逻辑视图最多有 **167,936** 个物理 JSON 对象和 **167,936** 个累计数组项，编码器与严格 decoder 共用边界。数组项按整个文档中各数组长度累计，包括嵌套数组和重复编码的出现次数，不是每个数组独立享有上限。
- 每个 provider 模块批次最多 20,480 个类型节点，类型参数边仍单独限制为 16,384 条。重复引用按出现次数计数，超限保留模块级回退。旧版消费者不兼容 v23，发布及离线重放请使用同版本工具。
- 完整 Doc IR 的 Schema 正则累计上限为 57,671,680 步，独立于结构校验工作量。写盘时分块生成所有权清单和事务计划，仍校验发布后的文件与准备标记；恢复时从磁盘解析完整计划。
- 单文件逻辑视图默认上限为 **64 MiB**；可通过 `[limits].max-doc-ir-mib` 或 `--max-doc-ir-mib` 收紧到 `1..64` MiB，配置规则见 [配置参考](../reference/configuration.md)。单字符串、类型/Markdown 出现次数与边数、嵌套深度等独立预算不变；来源证明、提示 AST、身份和来源范围都计入原预算。
- 导航诊断最多 **4096** 条；导航绑定/解析的累计工作预算为 **262144 步与 32 MiB**，不逐索引或递归子图重置（该预算与依赖文档解析共用，细节见 [document-links.md](document-links.md)）。
- 超限时按既有有界回退编码：保留仍可按 codec 边界编码的部分，并记录 `CJDOC3027`（文档产物超过资源限制）或 `CJDOC3026`（Markdown/概念页解析退化）等诊断。
- 渲染器只读 Doc IR；普通 `render` 不读取原项目、receipt、索引、SDK 或网络，也不重新选版本。

公开 API 的 `GenerationRequest(..., maxDocIrMiB: 32)` 使用同一配置规则。`encodeDocIr`、`decodeDocIr` 和 `validateDocumentationSet` 接受可选的 `maxDocumentBytes` 字节预算，范围为 `1..67108864`。配置属于运行策略，不写入 Doc IR，schema/wire 格式不变。

严格对象的字段白名单直接查询 codec 提供的固定小数组，避免为每个对象构造临时集合。vendored JSON Schema 在每个 schema 实例构造时已捕获私有、detached 的编译资源；内部 pointer `$ref` 只读复用其中的节点，不再为每次引用深拷贝相同子树。公开 schema 副本仍 detached，动态资源上下文和逐次引用工作预算不变。

JSON 解析、raw shape/资源检查、完整 schema 验证、严格模型解码和引用验证仍全部执行。这些分配优化不改变 current-only、错误拒绝、wire 或预算契约，也不省略 `encodeDocIr` 的严格 round-trip。

## 验证

边界测试若用通用 `JsonNode.parse` 构造大文档反例，应显式沿用 Doc IR 的字符串、输入和缓冲字节预算；其默认 **8 MiB** 缓冲可能先于被测 decoder 拒绝合法输入。辅助序列化也使用既有 Doc IR 输出预算，不提高产品上限；反例除目标资源边界外应保持 schema 合法。

```bash
bash scripts/check.sh cli --repo . --worker-binary target/release/bin/chir-worker-main
```

`check.sh cli` 覆盖：逐 schema 与 `docs/schema/` 比较、current v23 golden 双次生成与 round-trip、多格式 HTML 全站校验、输出所有权/安全、i18n 门禁、外部快照门禁。完整门禁与各阶段见 [build.md](build.md)。
