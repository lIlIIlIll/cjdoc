# cjdoc 发布记录

查版本变化和升级注意事项。下载及校验值见 [Releases](https://github.com/lIlIIlIll/cjdoc/releases)。

## 当前源码（尚未发布）

- **代码高亮：** TOML、JSON、Bash 与仓颉代码块默认离线高亮，无需 Node.js。自定义语言列表仍以配置为准，见[代码高亮](how-to/highlighting.md)。
- **机器阅读：** MCP 客户端可以[浏览 Markdown 资源和比较两份快照](how-to/query-and-mcp.md#阅读指南或比较两个版本)。HTML 站点保留 `llms.txt` 入口；指定 `--site-base-url` 还会生成[站点地图](reference/artifacts.md#html-机器读取产物)。

- **切换输出目录：** 输出清单升为 `cjdoc.output/4`。旧目录不支持原地更新，请[使用新目录生成](how-to/manage-outputs.md)，不要删除原有清单。站点 URL 不变。

- **重新生成快照：** 当前源码生成 Doc IR v23。`render` 不读取 v22 及更早版本，请从原项目重新运行 `cjdoc generate --format json`。保存整个 `doc-ir/` 目录；用 `cjdoc verify --input doc-ir` 校验，或用 `cjdoc export --input doc-ir --format json --stdout` 查看[逻辑 JSON](maintainer/doc-ir.md)。
- **阅读类型关系：** 接口与类型页面可查已知实现者、子类型和扩展。语义信息不足时保留不完整状态。
- **发布文档：** 可指定 GitCode、GitLab、Gitea、Gitee 或 GitHub 源码仓库。作者正文支持更多语言标签，未内建的界面语言使用英语。

## 0.7.10

- **构建工具链：** 改用 Cangjie STS 1.2.1 和静态 stdx 1.2.1.1。按[源码安装说明](getting-started/install.md#从源码构建)准备环境。
- **行为契约标签更名：** `@precondition`、`@postcondition` 改为 `@requires`、`@guarantees`，这也是 Doc IR 升为 v21 的原因。旧标签不再生成行为项，会作为未知标签留在作者文本里；更新注释后重新生成站点即可。把 `requires` 或 `guarantees` 声明为注释字段或别名会报配置冲突。详见[文档注释参考](reference/doc-comments.md#行为说明)。中文标题同步调整为「调用前提」「结果保证」「始终满足」「出错时」。
- **集中读提示：** 同一个 API 的提示默认逐条显示；可在「API 提示」选择按类型合并。
- **调整 API 阅读顺序：** 用 `--api-order stdlib` 按标准库习惯排列包与类型成员，或用 `--api-order-config FILE`、`cjdoc.toml` 的 [`[api-order]`](reference/configuration.md#api-orderapi-分节与顺序) 自定义分节、标题和顺序。只改变阅读呈现，不改变 SymbolId、路由、锚点或可见性；`render` 可用同样选项离线重放。
- **阅读示例：** 代码与预期输出同框并可分别复制。支持[正文式和宽屏并排布局](reference/doc-comments.md#html-示例布局)，窄屏始终上下排列。「显示设置」可设置示例折叠、长行换行和长输出展开，也可恢复默认设置。显示方式不改变复制内容。
- **阅读签名：** 参数默认值用 ` = ` 分隔。宽屏将参数和异常的说明与声明对齐，窄屏将说明放到声明下方。
- **浏览完整 API：** 从首页「API 参考」展开包和类型；左栏可以显示当前分支的全部条目，包页的「本页目录」可跳到声明行。关闭 JavaScript 后仍可打开各声明的详情。
- **分享 API：** 包、类型和成员有可读目录地址，例如 `packages/pocketkit/authoring/` 和 `pocketkit/TextCatalog/join/`。默认语言的声明地址不加语言前缀；包页保留当前语言目录。离线链接保留 `index.html`，旧包链接及其片段和旧 `symbols/` 链接仍可打开。详见[生成与发布](how-to/generate-and-publish.md)。
- **定位扩展与重载：** 新增扩展不会改变类型和原有成员的地址。不同包定义的扩展和针对不同泛型实参的扩展，即使方法参数相同，也各有自己的链接。重新生成旧站后，请从成员页重新复制受影响的链接。
- **迁移弃用 API：** 包表、成员、侧栏和搜索标明已弃用声明；详情显示作者说明或可读取的源码注解消息。能确认的 [`@replacement`](reference/doc-comments.md#弃用与迁移) 另有「改用」链接，原名称仍打开原声明。
- **读取机器文档：** 新 HTML 文档包使用 `cjdoc.machine-manifest/4` 和 `cjdoc.read/4`。使用当前 Doc IR 的旧文档包仍可按原始地址查询。
- **学写注释：** PocketKit demo-v2 新增[双语注释指南](../examples/pocketkit/demo-v2/docs/doc-comments.md)，可对照源码与生成的 API 页面。
- **约束并检索 API 注释：** 在模块的 `cjdoc.toml` 配置[标签别名、必填规则和字段](reference/configuration.md#comments项目注释规范)。已捕获字段显示在 API 页，可在网页、CLI 或 MCP 中按完整值筛选；CLI/MCP 还可请求候选值和命中数。
- **配置注释质量：** `[lint]` 可分别禁用或调整 `trivial-summary`、`trivial-param-description` 和 `trivial-return-description`。全局 `severity = "off"` 也关闭这三条规则，除非单独覆盖。
- **选择条件声明：** 缺少 `os`、`arch` 或 `debug` 的值时，诊断提示如何用 `--cfg` 指定它。仍不会默认补入宿主值；用非宿主 `os` 生成文档时不能同时检查示例。
- **记录枚举载荷：** 用 `@param #0`、`@param #1` 按位置写说明。页面、Markdown、查询和翻译覆盖率报告使用同样的序号；`@param[lang=en] #0` 计入英语覆盖率。同一语言重复说明同一位置会报错。重放已有文档时，若没有可用译文且原文冲突，页面和覆盖率报告都会标出冲突，不会选用其中一条原文。
- **修复外部文档链接：** 外部符号索引的无效地址仍被拒绝，现在会指出哪份索引、哪条记录需要修正。
- **升级快照与查询调用方：** 从源码重新生成 Doc IR v21 及站点；`render` 不读取 v20 及更早版本。旧 Doc IR、query-request、query-result、search-index 和 search-contract 输入会被明确拒绝，客户端按 `query-request/4`、`query-result/5`、`search-index/12` 和 `search-contract/3` 更新，见[查询协议](reference/query-protocol.md)。独立 `declaration/3` 和 `page/2` 不变。
- **排查大项目生成：** 遇到 `Out of memory`，按[故障排查](how-to/troubleshoot.md#生成时出现-out-of-memory)设置仓颉运行时堆，不需要修改 Doc IR 大小限制。

从 0.7.9 升级时，把 `cjdoc` 与配套 `chir-worker-main`（Windows 为 `.exe`）安装到同一目录，并重新生成站点。已知限制：运行 cjdoc 需要仓颉 1.2.1 STS SDK；大型项目在 Linux 上仍可能遇到运行时 GC 崩溃（见 [issue #184](https://github.com/lIlIIlIll/cjdoc/issues/184)），此版本未修复；Windows 不嵌入本地图片并报告 `CJDOC4026`，macOS 拒绝运行带 `run` 的注释示例并报告 `CJDOC3074`；CHIR 仍是可选的保守语义补充，缺失时回退到源码声明。

## 0.7.9

### 项目配置与默认 CHIR

- 常用输出与分析设置可以保存在项目根的 `cjdoc.toml`，普通命令行选项覆盖对应配置默认值；未知配置键和不支持的多行字符串会报错，避免设置被静默忽略。已有覆盖率配置与 CLI 门槛仍各自检查。
- 既有分组与标签表继续支持带引号的路径分量和点号两侧的空白，例如 `[["metadata"."groups"]]` 与 `[[metadata . groups]]`；标题、翻译和重复定义检查规则不变。
- `generate`、`check`、`serve` 默认尝试 CHIR 语义补充。匹配版本的 worker 随主程序安装，按 `cjdoc` 的真实可执行文件位置自动定位，不需要配置 worker 路径。
- `--semantic source` 可关闭本次 CHIR 分析；`--chir-worker` 保留为开发或特殊部署的显式覆盖。worker 缺失、版本或协议不匹配时产生诊断，并保留源码/AST 信息。
- CHIR 整模块不可用时保留模块级失败诊断，不再把每条源码声明都误报为独立绑定缺失，避免大项目的源码回退被重复诊断耗尽。
- 默认 CHIR 与失败回退都保留源码可唯一确定的本地继承和扩展导航，公开扩展成员不会因语义补充不支持关系查询而从发布文档中消失；不确定目标仍保持不可用或歧义。
- 子命令支持独立帮助，例如 `cjdoc generate --help`。离线 `render` 不读取项目配置，不启动 worker。

从 0.7.8 升级时，把 `cjdoc` 与配套 `chir-worker-main`（Windows 为 `.exe`）安装到同一目录。推荐下载归档包，它同时包含两个文件；单独下载主程序不包含 worker。现有 Doc IR v18 快照仍可离线重放，无需迁移。大型项目在 STS 1.2.0 上仍可能遇到 [Linux GC 崩溃](https://github.com/lIlIIlIll/cjdoc/issues/184)，此版本未修复该崩溃。

## 0.7.8（2026-11-16 发布）

tag `v0.7.8` 指向提交 [`5c065af`](https://github.com/lIlIIlIll/cjdoc/commit/5c065affd2c45f61549c06808537731ce46b436b)。这个版本换了新的 HTML 站点界面，并采用 Doc IR v18 和新的查询、静态搜索协议。升级前请注意：

- 0.7.7 及更早版本生成的 JSON 快照（Doc IR v16/v17）不能直接使用，需要从源码重新生成。
- 已发布的 HTML 站点需要重新生成后整体替换。

具体做法见[从 0.7.7 升级](#从-077-升级)。

### 重新设计的 HTML 站点

新界面没有改变页面 URL、页面内锚点和机器读取产物的格式（Doc IR v18、search-index/11、page/2、declaration/3），指向旧页面的深链继续可用。

- 三栏布局：左侧是包 → 类型 → 成员的导航树，顶部输入框按名称筛选；中间是正文；宽屏右侧是本页目录。窄屏下导航改为抽屉。
- 按 `Ctrl+K`（macOS 为 `⌘K`）或 `/` 打开搜索弹层，`Esc` 关闭。
- 包页面按种类列出声明表格：名称、种类、一行摘要；重载以参数类型区分。完整签名在声明页和成员详情里。
- 右上角“显示设置”可以选择 8 种主题（含跟随系统）、字体（系统 / 衬线 / 等宽）和字号，选择保存在当前浏览器。
- 生成时可用 `--html-font-sans`、`--html-font-mono` 指定站点字体列表，见 [CLI 参考](reference/cli.md#生成和离线渲染的输出选项)。站点不下载字体文件。
- 禁用脚本时页面内容、当前包的导航、完整包索引链接、语言与版本链接和系统主题仍然可用；搜索、筛选、复制和显示设置需要脚本。

### 从 0.7.7 升级

cjdoc 0.7.8 只读取 `cjdoc.doc-ir/18`，没有旧格式的迁移工具，也不能通过修改 `schemaVersion` 让旧文件通过。

在项目根目录重新生成到一个新的输出目录：

```bash
cjdoc generate --project . --format json --format html --output target/doc-0.7.8
```

| 你手上的旧产物 | 在 0.7.8 怎么处理 |
|---|---|
| Doc IR v16（0.7.7 生成）或 v17 的 `docs.json` | 重新 `generate`；`render` 只接受 `cjdoc.doc-ir/18` |
| 已发布的 HTML 站点 | 重新生成整站后整体替换。不要混用新旧版本的 `style.css`、`search.js` 或搜索索引，否则搜索会报告 `search_index_version_unsupported` 或 `search_contract_unavailable` |
| `versions compose` 组合出的多版本站点 | 每个版本重新生成，再重新 compose；compose 只复制已有站点，不改写内容 |
| 旧格式快照，而对应源码已经拿不到 | 无法升级。已有的 v18 快照不受影响，仍可离线 `render` |
| agent 产物（`declaration/1`、`page/1`）、查询结果和游标 | 重新生成；旧游标不能用于新请求 |

升级后先运行 `cjdoc check --project .` 检查注释与配置，需要编译和运行示例时加 `--check-examples`。确认新站点内容无误后，再替换已发布的目录。

### 在注释和指南里写提示

注释中可以用 `@note`、`@warning`、`@danger` 写提示块，属性形式为 `[id=...]`、`[lang=...]` 或两者组合，语言在 ID 前。指南 Markdown 用引用块标记 `> [!NOTE]`、`> [!WARNING]`、`> [!CAUTION]`。等级由作者选择，cjdoc 不推断风险；HTML 输出静态提示区域，正文仍走安全 Markdown renderer，不产生弹窗或 live region。空提示报告 `CJDOC3117`，ID 冲突报告 `CJDOC3118`。写法见[文档注释参考](reference/doc-comments.md#提示标签)。

### 按标签和分组组织声明

`@tag` 为单个声明添加大小写敏感的 ASCII 分类 ID，可重复；查询和 HTML 筛选按 ID 精确匹配、多个 ID 取交集。模块配置可以提供分组和标签的双语标题，并指定分组的展示顺序；既有组、kind 和详情深链保持可达。完整写法与限制见[配置参考](reference/configuration.md)。

### 更清楚的阅读页面

- 「使用于 / Used by」说明每个引用出现的位置：参数、字段或属性、返回类型、父类型、扩展目标、泛型约束。
- 侧栏只把与当前页面完全对应的条目标为当前页；所属的包和容器类型只显示为上级。
- 类型只有零个或一个成员时，不再显示成员筛选和“全部展开”；来源选择器只在成员确实有多个来源（自身声明、继承、扩展）时出现。
- 嵌套声明的页面保留所属容器的侧栏位置。
- 切换语言或版本时，如果目标里没有对应章节，会打开同一页面的开头并给出说明，不再跳到无效位置。

### 查询、静态搜索与 MCP

命令行 `query`、本地 MCP 服务和 HTML 站点内的搜索现在遵循同一套查询规则。

- 两种匹配模式：`precise` 按声明身份和限定名匹配，多个候选同样匹配时返回 `ambiguous`，不替你挑一个重载；`discovery` 按相关度返回多个候选。`query` 和 MCP 默认 `precise`，HTML 搜索固定为 `discovery`。
- 结果按声明去重，排序稳定。`total` 是过滤后的候选总数，不是当前页的条数。文本匹配只忽略 ASCII 字母大小写，不做 Unicode 规范化。
- 游标只对同一份输入和同一个请求有效。换了条件、预算或输入后，去掉游标从第一页重新查询；继续使用旧游标会返回 `stale_cursor`。
- 可以按 `tags` 筛选，结果里的 `result.facets.tags` 给出标签分布。只给范围、筛选条件或标签而不给查询文字时，返回该范围内的全部候选。
- 已发布站点的静态索引只支持 `search`；对它请求 `full-ir` 返回 `unavailable/search_profile_unavailable`。

字段和错误码见[查询协议参考](reference/query-protocol.md)，客户端配置和翻页示例见 [query 与 MCP](how-to/query-and-mcp.md)。

### 源码来源状态与外部文档链接

每个源文件现在带有来源状态。`verified` 表示你登记的仓库加上你独立提供的 `cjdoc.source-provenance/1` 回执与读取到的文件内容一致；它不证明 Git 提交、远端仓库或构建结果。只要配置了任何一个 `[[source.repositories]]`，没有匹配登记的文件就不再回退到项目仓库：页面省略它的源码链接并报告 `CJDOC1032`，API 内容照常保留。沿用旧式项目仓库映射的文件标为 `declared`。状态含义见[状态与限制](reference/states-and-limits.md#源码来源-provenance)，操作步骤见[链接外部文档](how-to/link-documentation.md)。

### 手册与命令行帮助

- 用户手册按任务重新组织为安装、连续教程、操作指南和参考四组，入口是[用户手册](README.md)。旧的平铺文档（`usage`、`advanced-usage`、`agent-reading`、`configuration`、`contract-review`、`documentation-quality`、`guides`、`i18n`）已由新路径取代，没有重定向。
- `cjdoc --help` 现在列出 `generate --format symbol-index`，并说明 `versions compose --release ID=TEXT` 的值是纯文本，不要求是 URL。两项都只是帮助文本的修正，命令行为没有变化。

### 协议版本对照

| 协议 | 0.7.7 | 0.7.8 |
|---|---|---|
| Doc IR | `cjdoc.doc-ir/16` | `cjdoc.doc-ir/18` |
| query-request | `cjdoc.query-request/1` | `cjdoc.query-request/3` |
| query-result | `cjdoc.query-result/1` | `cjdoc.query-result/4` |
| search-index | `cjdoc.search-index/9` | `cjdoc.search-index/11` |
| search-contract | 无 | `cjdoc.search-contract/2` |
| declaration | `cjdoc.declaration/1` | `cjdoc.declaration/3` |
| page | `cjdoc.page/1` | `cjdoc.page/2` |
| cursor / cursor-binding | `cjdoc.cursor/1`、`cjdoc.cursor-binding/1` | `cjdoc.cursor/2`、`cjdoc.cursor-binding/2` |
| source-provenance | 无 | `cjdoc.source-provenance/1` |

未列出的产物版本不变：`api-surface/3`、`api-diff/2`、`versions/2`、`site-manifest/1`、`machine-manifest/1`、`symbol-index/2`、`navigation-index/2`、`documentation-coverage/2`、`documentation-quality/1`、`doc-sources/1`、`build-context/1`。完整清单见[产物参考](reference/artifacts.md)。

格式不匹配时会明确报错：读取 Doc IR 要求 `schemaVersion` 恰好是 `cjdoc.doc-ir/18`；HTML 搜索遇到版本不符的索引返回 `search_index_version_unsupported`，搜索规则不匹配时返回 `search_contract_unavailable`。

### 环境要求与已知限制

- 运行 cjdoc 需要仓颉 1.2.0 STS SDK。只有从源码构建时另需匹配的静态 stdx。见 [0.7.8 安装指南](https://github.com/lIlIIlIll/cjdoc/blob/v0.7.8/docs/getting-started/install.md)。
- Windows 当前不提供安全捕获站点本地图片的读取实现：图片被省略、报告 `CJDOC4026`、文档可为 `partial`，Markdown 替代文本仍保留。Linux 和 macOS 支持该路径。
- macOS 上不能运行带 `run` 的注释示例，会报告 `CJDOC3074`。HTML 仍然正常生成，但示例没有实际执行。
- 0.7.8 的归档包不含 CHIR worker。需要补充语义时，请用同版本源码和匹配的编译器、静态 stdx [构建 0.7.8 的 worker](https://github.com/lIlIIlIll/cjdoc/blob/v0.7.8/docs/how-to/chir.md)。`CJDOC2101`–`CJDOC2106` 表示语义信息未完全补上；源码声明和注释仍保留。自 0.7.9 开始，归档包附带 worker。
- 资源上限是固定的。超限时会报告诊断、跳过输入或返回资源错误，这时的输出不是完整结果。见[状态与限制](reference/states-and-limits.md#主要资源上限)。

## 更早的版本

### 0.7.7（2026-10-30 发布）

tag `v0.7.7` 指向提交 [`8cc8f71`](https://github.com/lIlIIlIll/cjdoc/commit/8cc8f71a296b1c6321e575b56fadbd0c379e242a)。

- 可以用注释里的 `@group` 把 API 声明分组。分组标题对所有语言相同；非法或冲突的分组标签报告 `CJDOC3130`、`CJDOC3131`。
- Doc IR 为 v16，其余协议版本见上面的对照表。

### 0.7.6（2026-10-28 发布）

tag `v0.7.6` 指向提交 [`653457d`](https://github.com/lIlIIlIll/cjdoc/commit/653457d1aa46ef2939cd10e130d7e1b16fd5d999)。

- 文档包含 `public macro` 的签名、参数、返回类型和注释。
- 包在 `@Derive` 等宏调用里的声明保留其成员、可见性和源码位置。宏展开后才产生的成员不会出现在文档里，相关声明标为不确定。
- Doc IR 为 v16。

### 0.7.5（未发布）

tag [`v0.7.5`](https://github.com/lIlIIlIll/cjdoc/tree/v0.7.5) 的发行流程在 macOS 和 Windows 上构建失败，没有发布 GitHub Release。0.7.6 以新的版本号发布，旧 tag 保持不动。
