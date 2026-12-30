# CLI 参考

`cjdoc` 的命令、选项、取值范围与退出码。命令在项目根执行，除非显式给出输入路径。

`cjdoc --help`（或 `-h`）列出全部命令；`cjdoc <命令> --help` 只列该命令的选项，例如 `cjdoc generate --help`；带子命令的形式同样可用，如 `cjdoc versions compose --help`。子命令帮助是静态文本，不读取 `cjdoc.toml`、不需要项目，也不会启动工作进程，所以项目配置写错时仍可查阅。未知命令加 `--help` 仍按未知命令处理，退出码 `2`。`cjdoc --version` 输出当前产品版本（如 `cjdoc 0.7.10`），不代表 SDK 或协议版本。

项目配置的 `[output]`、`[analysis]`、`[semantic]` 提供本文各表的默认值；显式 CLI 值总是覆盖它们，取值规则见[配置参考的「常用命令行默认值」](configuration.md#常用命令行默认值outputanalysis-与-semantic)。

需要按步骤完成的任务，见[生成与发布](../how-to/generate-and-publish.md)、[预览](../how-to/preview.md)、[比较与多版本](../how-to/compare-and-version.md)、[离线重放](../how-to/render-snapshots.md)、[查询与 MCP](../how-to/query-and-mcp.md)。

## 快速索引

| 你要查 | 去看 |
|---|---|
| 所有子命令与最小调用 | [命令](#命令) |
| 参数、默认值和适用命令 | [选项速查（按用途分组）](#选项速查按用途分组) |
| `--format`、`--stdout`、字体与报告 | [生成和离线渲染的输出选项](#生成和离线渲染的输出选项) |
| CHIR 语义补充与外部代码高亮 | [可选语义和高亮后端](#可选语义和高亮后端) |
| 本地预览、API 比较、版本合站、查询与 MCP | [`serve`](#serve) · [`diff`](#diff) · [`versions compose`](#versions-compose) · [`query`、`mcp` 与 `schema`](#querymcp-与-schema) |
| 环境变量、优先级与退出码 | [环境变量](#环境变量) · [默认值与优先级](#默认值与优先级) · [退出码](#退出码) |

## 命令

| 命令 | 输入 | 行为 | 最小调用 |
|---|---|---|---|
| `generate` | 项目 | 读取项目并生成选定格式 | `cjdoc generate --project . --format html` |
| `check` | 项目 | 读取项目、检查诊断与门槛，不写出站点 | `cjdoc check --project .` |
| `serve` | 项目 | 生成预览站点并监听输入变化 | `cjdoc serve --project . --port 8080` |
| `render` | `doc-ir/` bundle 目录 | 只读 Doc IR v23 bundle 目录，离线重新渲染（拒绝独立逻辑 JSON 与输入/输出重叠） | `cjdoc render --input doc-ir --format html --output replay` |
| `verify` | `doc-ir/` bundle 目录 | 校验 Doc IR v23 bundle 的 manifest、分片、哈希与 schema | `cjdoc verify --input doc-ir` |
| `export` | `doc-ir/` bundle 目录 | 将 Doc IR v23 bundle 导出为逻辑 JSON（仅支持 `--format json --stdout`） | `cjdoc export --input doc-ir --format json --stdout` |
| `diff` | 两个 API 快照 | 比较两个 `cjdoc.api-surface/3` 快照 | `cjdoc diff old.json new.json --format json` |
| `versions compose` | 已生成的版本站点 | 组合版本站点并注入选择器 | `cjdoc versions compose --version v1=old/html --version v2=new/html --latest v2 --output versions` |
| `query` | 冻结快照 | 执行一个 JSON 查询请求 | `cjdoc query --snapshot target/doc/doc-ir --request request.json` |
| `mcp` | 冻结快照 | 提供 stdio MCP 服务 | `cjdoc mcp --snapshot site/agent/manifest.json` |
| `schema` | schema 名 | 输出 schema 文本，或列出名字 | `cjdoc schema list` |

输入参数里的 `doc-ir/`、`request.json`、版本目录都要先由前面的命令生成。产物路径与 wire 版本见[产物参考](artifacts.md)。

`check` 只写诊断到 stderr：拒绝 `--format`、`--output`、`--stdout`、`--locale`、`--force-owned`。`render` 只接受 `--input`、渲染选项与 `--max-doc-ir-mib`，拒绝项目、缓存、依赖与门槛类选项。

## 选项速查（按用途分组）

「适用命令」按解析器实际校验结果列出；命令不在此列时给出该选项会以 `2` 退出。带 `…` 的选项可重复。

### 项目、输出与展示

| 选项 | 取值 | 默认 | 适用命令 |
|---|---|---|---|
| `--project DIR` | 目录 | `.`；未写时视为项目根 | generate、check、serve |
| `--format NAME` | `json`、`markdown`、`html`、`reader`（仅 generate、render）、`api-surface`、`coverage`、`symbol-index` | `json`；可重复、去重 | generate、render、serve；`diff` 只接受 `text`、`json` |
| `--output DIR` | 目录 | generate/serve 为 `<project>/target/doc`，render 为 `target/doc` | generate、render、serve；compose 必填 |
| `--stdout` | 标志 | 关闭 | generate、render |
| `--input DIR` | Doc IR v23 bundle 目录 | 无 | render、verify、export（必填） |
| `--force-owned` | 标志 | 关闭 | generate、render、serve、compose |
| `--max-doc-ir-mib N` | 整数 `1..64` | `64`，可被 `[limits]` 覆盖 | generate、check、serve、render |
| `--doc-version TEXT` | 文本 | 无 | generate、render（要求 `--format html` 或 `--format reader`） |
| `--site-base-url URL` | `html/` 的公开 HTTP(S) 根地址 | 不生成站点地图 | generate、render（要求 `html` 或 `reader` 目录输出） |
| `--agent-full`、`--no-agent-full` | 标志 | 关闭 | generate、render、serve |
| `--html-font-sans LIST` | 字体族列表 | 无 | generate、render、serve |
| `--html-font-mono LIST` | 字体族列表 | 无 | generate、render、serve |
| `--api-order BASE` | `default`、`stdlib` | 见配置 | generate、render、serve；与 `--api-order-config` 互斥 |
| `--api-order-config FILE` | 只含 `[api-order]` 的 TOML | 无 | generate、render、serve；与 `--api-order` 互斥 |
| `--validation-report FILE` | JSON 报告 | 无 | generate、render |
| `--api-diff-report FILE` | JSON 报告 | 无 | generate、render |

### 分析、质量与缓存

| 选项 | 取值 | 默认 | 适用命令 |
|---|---|---|---|
| `--jobs N` | 整数 `1..64` | `1` | generate、check、serve |
| `--audience LEVEL` | `external`、`package`、`all` | `external` | generate、check、serve |
| `--lint-profile LEVEL` | `off`、`standard`、`strict` | `standard` | generate、check、serve |
| `--check-examples` | 标志 | 关闭 | generate、check、serve |
| `--deny-warnings` | 标志 | 关闭 | generate、check、serve |
| `--min-symbol-coverage N` | 整数 `0..100` | 无门槛 | generate、check、serve |
| `--min-parameter-coverage N` | 整数 `0..100` | 无门槛 | generate、check、serve |
| `--api-surface-baseline FILE` | 文件 | 无 | generate、check、serve |
| `--cfg NAME=VALUE`… | 条件编译键值 | 无 | generate、check、serve |
| `--cache-dir DIR` | 目录 | `<project>/target/cjdoc/cache/source-v11` | generate、check、serve |
| `--no-cache` | 标志 | 关闭 | generate、check、serve |
| `--cache` | 标志 | 关闭 | generate、check、serve（关闭项目配置的 `[analysis].no-cache`，重新使用默认缓存目录） |

### 语义补充与外部高亮

| 选项 | 取值 | 默认 | 适用命令 |
|---|---|---|---|
| `--semantic MODE` | `source`、`chir` | `chir` | generate、check、serve |
| `--cjc PATH` | 可执行文件 | `cjc` | generate、check、serve（要求 `--semantic chir`） |
| `--chir-worker PATH` | 可执行文件 | 与 cjdoc 同目录的 `chir-worker-main` | generate、check、serve（要求 `--semantic chir`） |
| `--chir-import-path DIR`… | 目录 | 无 | generate、check、serve（要求 `--semantic chir`） |
| `--highlight-adapter PATH` | 绝对路径 | 无 | generate、check、serve（与 `--highlight-node` 成对） |
| `--highlight-node PATH` | 绝对路径 | 无 | generate、check、serve（与 `--highlight-adapter` 成对） |

### 依赖、源码仓库与外部文档链接

| 选项 | 取值 | 默认 | 适用命令 |
|---|---|---|---|
| `--include-path-dependencies`、`--no-include-path-dependencies` | 标志 | 关闭 | generate、check、serve |
| `--include-cached-dependencies`、`--no-include-cached-dependencies` | 标志 | 关闭 | generate、check、serve |
| `--cjpm-cache DIR` | 目录 | `$HOME/.cjpm` | generate、check、serve（要求 `--include-cached-dependencies`） |
| `--dependency-source NAME=PATH`… | 依赖源码 | 无 | generate、check、serve |
| `--repository-url URL` | 可[自动识别的 HTTPS 仓库根地址](configuration.md#sourcerepositories多仓源码来源登记)，自建域名用 `[[source.repositories]]` | 无 | generate、serve（与 revision 成对） |
| `--repository-revision REV` | 文本 | 无 | generate、serve（与 URL 成对） |
| `--repository-root DIR` | 目录 | 项目根 | generate、serve（要求 URL 与 revision） |
| `--build-context FILE` | JSON | 无 | generate、check |
| `--doc-source PATH`… | catalog 文件或目录 | 无 | generate、check |
| `--doc-inventory-pin PATH=SHA256`… | 库存字节摘要 | 无 | generate、check |
| `--link-language LANG` | BCP 47 语言标签 | 未指定 | generate、check |
| `--link-language-fallback` | 标志 | 关闭 | generate、check |
| `--link-compatible` | 标志 | 关闭 | generate、check |
| `--stdlib-doc-version VERSION` | 内置目录版本或安全路径段 | 内置目录选择 | generate |
| `--stdlib-doc-base-url URL` | HTTPS 且以 `/libs/std` 结尾 | 无 | generate |

### 语言

| 选项 | 取值 | 默认 | 适用命令 |
|---|---|---|---|
| `--locale LANG` | BCP 47 语言标签 | 见下文 | generate、render、serve |
| `--all-languages` | 标志 | 关闭 | generate、render |
| `--require-language LANG`… | BCP 47 语言标签 | 无 | generate、check、serve |

### 专用子命令选项

| 选项 | 取值 | 默认 | 适用命令 |
|---|---|---|---|
| `--deny-breaking-api` | 标志 | 关闭 | diff |
| `--deny-potentially-breaking-api` | 标志 | 关闭 | diff |
| `--baseline FILE` / `--current FILE` | API 快照 | 无 | diff |
| `--port N` | `0..65535`；`0` 由系统分配空闲端口 | `8080` | serve |
| `--open` | 标志 | 关闭 | serve |
| `--snapshot PATH`… | `doc-ir/`、`agent/manifest.json`、`versions.json` | 无 | query、mcp（1–64 个） |
| `--verification-scope SCOPE` | `whole_bundle`、`touched_shards` | `whole_bundle` | query、mcp；按需模式仅接受 v23 目录与按 `symbolId` 的 `get_symbol` |
| `--request FILE\|-` | 请求 JSON，`-` 为 stdin | 无 | query（恰好一个） |
| `--version ID=PATH`… | 版本 ID 与站点目录 | 无 | versions compose（必填） |
| `--label ID=TEXT`、`--channel ID=TEXT`、`--status ID=TEXT`、`--base-path ID=PATH`、`--release ID=TEXT`、`--diff ID=PATH` | 版本元数据 | 见 `versions compose` 一节 | versions compose |
| `--latest ID` | 版本 ID | 首个 `--version` 的 ID | versions compose |

`--locale` 选择已有的作者正文与指南，不翻译正文。`zh-CN` 和 `en` 提供对应界面，其他语言（如 `ja`、`zh-TW`、`fr`）显示英文界面和回退提示。标签最长 64 个 ASCII 字节，不推断区域别名；非法值报 `unsupported documentation language '<值>'`。省略时 generate 与 serve 使用 `[i18n]` 的 `default-language`（没有该表时为 `zh-CN`）；render 不读配置，默认 `zh-CN`。

`--port` 与 `--open` 仅适用于 serve；其他命令不会忽略它们。命令帮助 `cjdoc <command> --help` 列出该命令可接受的选项。

## 生成和离线渲染的输出选项

`--format` 可重复，重复值去重；没有 CLI 值也没有 `[output].formats` 时只输出 `json`。命令行给出一份格式列表时，它替换配置中的列表，不会与配置合并。`--output` 指定发布根，而不是 HTML 内层目录。多种格式共享一次源码捕获；生成网页请选择 `html` 或 `reader`。

大站点可用 `cjdoc render --input target/doc/doc-ir --format reader --locale en --output site`。`site/html/` 保留规范声明页、包页、重载选择页、指南、导航和搜索；首页按包导航并汇总诊断，不生成历史别名页、`symbol-index.json` 或 `agent/`。只能与 `--format json` 合用，不支持 `--stdout`、`--all-languages`、`--agent-full` 和报告附件。机器查询请保留独立的 `doc-ir/` 目录。站点地图仍有 50,000 个 URL 的上限。

| 场景 | 规则 |
|---|---|
| `--stdout` | 要求恰好一种 JSON 类格式（`json`、`api-surface`、`coverage`、`symbol-index`） |
| `--stdout` 互斥 | `--output`、`--force-owned`、`--all-languages`、`--site-base-url` |
| 错误文本 | `--format markdown --stdout` 或两种格式同用报 `--stdout requires exactly one JSON-producing format` |
| 输出分流 | 结构化数据写 stdout，诊断写 stderr |
| 目录输出 | 受 `--force-owned` 描述的所有权契约约束，不只是「覆盖已有文件」 |

`--max-doc-ir-mib` 的 CLI 值覆盖 `[limits].max-doc-ir-mib`；`render` 不读项目配置，用默认值或自己的选项。

`--site-base-url https://docs.example.test/library/` 生成 [`html/sitemap.xml`](artifacts.md#html-机器读取产物)。只指定一次，末尾的 `/` 可省略。使用以 `https://` 或 `http://` 开头的绝对地址，可带端口和部署子目录。主机名使用 ASCII 字母、数字和连字符，以点分段；路径中的非 ASCII 字符用 UTF-8 百分号编码。不要带用户名、密码、查询、片段、空格、反斜杠、空路径段、`.` 或 `..` 路径段，也不要用百分号编码 ASCII 字符。地址只用于写站点地图，`render` 无需访问站点。

`--html-font-sans`、`--html-font-mono` 接受逗号分隔的字体族列表：

- 每个字体族由字母、数字、空格、`_`、`-` 组成，可整体加双引号，如 `'"Source Han Sans SC", system-ui, sans-serif'`。
- 只允许以空格分隔列表项；制表符、换行、`;`、`{}`、`url(`、空项、长度超过 256 字节都报 `invalid --html-font-sans value`（mono 同理），不写出站点。
- 站点只引用字体名，不下载或打包字体文件；阅读者设备缺失时按列表顺序回退。站点「显示设置」里的字体选择优先于这两个选项。
- 非 serve 命令要求同时请求 `html` 或 `reader` 格式。

`--validation-report`、`--api-diff-report` 附加已存在的报告文件，不执行验证或重新比较；两者都要求 generate/render 的 HTML 目录输出，`--stdout` 下不可用。

`--doc-version` 要求 `--format html` 或 `--format reader`，并额外写出 `html/version.json`。

## 可选语义和高亮后端

语义选项与高亮宿主选项适用于 `generate`、`check`、`serve`。仓颉、TOML、JSON 和 Bash 默认使用内置高亮。只有选择 Python 或 YAML 时才需要成对传入高亮宿主路径；`render` 使用 Doc IR 中已捕获的高亮信息。

| 选项 | 取值与约束 | 默认 |
|---|---|---|
| `--semantic source\|chir` | 其他值报 `--semantic must be source or chir`；项目可用 `[semantic].mode` 设置同样的默认值 | `chir` |
| `--cjc EXECUTABLE` | 显式给出时要求 `--semantic chir`，否则报 `--cjc, --chir-worker, and --chir-import-path require --semantic chir` | `cjc` |
| `--chir-worker EXECUTABLE` | 要求 `--semantic chir`；不写时使用与 cjdoc 可执行文件同目录的 `chir-worker-main`（Windows 为 `chir-worker-main.exe`）；缺失或失败时保留源码信息并报诊断 | 同目录 `chir-worker-main` |
| `--chir-import-path DIR` | 可重复；要求 `--semantic chir` | 无 |
| `--highlight-adapter PATH` | 必须与 `--highlight-node` 同时给出，否则报 `--highlight-adapter and --highlight-node must be supplied together` | 无 |
| `--highlight-node PATH` | 同上；与 adapter 一样必须是绝对路径（`--highlight-adapter requires an absolute path`），且不得含 shell 元字符 | 无 |

两个高亮路径是 argv 值，不是 shell 命令；`;`、`|`、`&`、`$`、`` ` ``、引号、括号、通配符、`~`、控制字符都报 `requires a path without shell metacharacters`。

默认的 `chir` 只是补齐类型与签名信息：worker 不可执行或不存在时报 `CJDOC2101`，与 cjdoc 的版本或协议不匹配时报 `CJDOC2104`，均回退到源码声明；注释内容与源码事实不变，也不会升级为权威类型检查。需要跳过 CHIR 编译时显式写 `--semantic source`（或在项目中设置 `[semantic].mode = "source"`），此时不需要、也不会启动 worker。worker 按可执行文件所在目录定位，不搜索当前目录或 `PATH`，因此在 `PATH` 中通过软链接调用 cjdoc 时仍使用真实安装目录旁的 worker。构建真实 worker 见[CHIR 语义补充](../how-to/chir.md)；适配器准备与失败策略见[代码高亮](../how-to/highlighting.md)。

## serve

`cjdoc serve --project . --port 8080` 先生成完整站点，再在本机 `127.0.0.1` 监听并监视输入。`--port` 默认 `8080`，接受十进制 `0..65535`。`--open` 在绑定成功后请求 `xdg-open`、`open` 或 `cmd.exe /c start` 打开实际监听地址；打开失败时仍可访问终端显示的地址。`--live-reload` 仅在预览服务的 HTTP HTML 响应中注入 `/__cjdoc/reload.js`（不改写磁盘上的静态产物），重建成功后自动刷新页面并在构建失败时展示错误横幅。

| 项目 | 规则 |
|---|---|
| 服务根 | 输出目录下的 `html/`，即使还请求了其他格式；`--format html` 总会补上 |
| 可用的生成类选项 | `--format`、`--output`、`--locale`、`--force-owned`、`--jobs`、`--audience`、`--lint-profile`、`--cfg`、依赖与缓存选项、`--repository-*`、`--require-language`、`--deny-warnings`、`--check-examples`、两个覆盖率门槛、`--api-surface-baseline`、`--max-doc-ir-mib`、`--agent-full`、`--api-order`、`--api-order-config`、字体选项 |
| 语义选项 | `--semantic`、`--cjc`、`--chir-*` 与 generate/check 一致，便于预览与正式站点使用相同设置 |
| 外部高亮 | 同时给出 `--highlight-adapter` 和 `--highlight-node`；启动与重建均使用这一组合 |
| 不适用 | `--stdout`、`--build-context`、`--doc-source`、`--doc-inventory-pin`、`--link-language*`、`--link-compatible`、`--doc-version`、`--site-base-url`、`--all-languages`、两个报告附加选项 |
| 配置来源 | `[output].directory` 决定站点根，`[output].formats` 决定额外产物，`[output].agent-full` 与字体键生效 |

监视范围是项目内的 `.cj`、`.md`、`cjpm.toml`、`cjpm.lock`、`cjdoc.toml`；跳过隐藏项、`target/`、`.git/`、输出目录与缓存目录。文件变更经短暂防抖后在后台线程重建，重建期间 HTTP 服务继续响应上一份成功站点。默认不修改页面，需手动刷新；传 `--live-reload` 后浏览器随成功重建自动刷新。

每次重建都按启动时的命令行重新读取 `cjdoc.toml`：改动的 `[analysis]`、`[semantic]` 等设置会生效，删除的键回到真实默认值，CLI 覆盖仍然优先。输出目录、缓存目录与监听端口在启动时确定，整个会话不变；重建时若解析出不同的输出或缓存位置，服务提示 `output or cache location changed; restart serve`，保留上一份成功站点。

重建失败时服务继续提供上一份成功站点；进程因输入错误退出后，修正输入再重启。`Ctrl+C` 停止。

`--port 0` 让系统选择空闲端口。终端地址、`--open` 与状态接口均使用实际监听端口。指定的端口若已被占用，serve 退出 `2` 并指出无法监听的地址。

状态接口 `http://127.0.0.1:<port>/__cjdoc/status.json` 返回 `cjdoc.serve-status/1`：

| 字段 | 含义 |
|---|---|
| `schemaVersion` | 固定 `cjdoc.serve-status/1` |
| `status` | 最近一次构建成功为 `ok`，否则 `error` |
| `port` | 当前监听端口 |
| `builds` | 初次生成与重建的累计尝试次数，含失败 |
| `successfulBuilds` | 其中成功的累计次数 |
| `generation` | 与 `successfulBuilds` 一致的单调递增成功代次（供 `--live-reload` 判断刷新） |
| `building` | 当前后台是否正在执行构建（`true` / `false`） |
| `lastError` | 最近一次失败的提示，下一次成功后重置为 `""`；具体诊断看服务终端 |

## diff

```text
cjdoc diff OLD NEW [--format text|json|markdown] [--deny-breaking-api|--deny-potentially-breaking-api]
cjdoc diff --baseline OLD --current NEW [--format text|json|markdown] [--deny-breaking-api|--deny-potentially-breaking-api]
```

两个输入都必需，两种写法只能选一种；多余的位置参数报 `unknown option '...'`。`--format` 接受 `text`（默认）、`json` 与 `markdown`（输出适合发布说明或 PR 评论的分组 Markdown 表格）。`--deny-breaking-api` 使 `breaking` 条目失败，`--deny-potentially-breaking-api` 使 `potentially-breaking` 条目失败；两类都要拒绝时同时给出。输入必须是 `cjdoc.api-surface/3` 快照，传入 Doc IR 报 `unsupported API surface schema 'cjdoc.doc-ir/23'`。严格基线是另一个接口：`check --api-surface-baseline` 连新增也拒绝。流程见[比较与多版本](../how-to/compare-and-version.md)。

## versions compose

| 选项 | 约束 |
|---|---|
| `--version ID=PATH` | 必填、可重复；ID 不可重复；PATH 是已生成的站点根（含 `index.html`） |
| `--output DIR` | 必填；组合站点输出，不能与任一输入目录重叠 |
| `--latest ID` | 默认首个 `--version` 的 ID，不按版本号排序；显式值必须属于版本集合 |
| `--label ID=TEXT` | 默认 ID；显示标签 |
| `--channel ID=TEXT` | 默认 `unspecified` |
| `--status ID=TEXT` | 默认 `published` |
| `--base-path ID=PATH` | 默认 ID；受安全相对路由约束，不能与其他版本重叠或占用 `index.html`、`versions.json`、`version-navigation.js`、`latest` |
| `--release ID=TEXT` | 发布说明文本，不要求 URL |
| `--diff ID=PATH` | 关联已存在的 diff 文件 |
| `--force-owned` | 输出所有权规则与 generate 相同 |

每个元数据选项对同一 ID 只能赋值一次，引用的 ID 必须出现在 `--version` 中。最多 64 个站点。产物结构见[产物参考](artifacts.md#版本站点)。

## query、mcp 与 schema

`query` 和 `mcp` 接受 1–64 个 `--snapshot`，值可以是 Doc IR v23 bundle 目录（`doc-ir/`）、`agent/manifest.json` 或版本目录的 `versions.json`；不接受独立的逻辑 JSON 文件。它们不发现项目、不写输出、不联网。`query` 另需恰好一个 `--request`，`-` 表示从 stdin 读一个 UTF-8 JSON 对象；`mcp` 不接受 `--request`。请求、分页与域状态见[查询协议](query-protocol.md)。

`cjdoc schema list` 列出全部 42 个可导出名字，`cjdoc schema <name>` 输出该名字对应的内容；`cjdoc schema` 不带名字报 `schema requires exactly one schema name`，未知名字报 `unknown schema '...'`，都以 `2` 退出。各名字对应的 wire 版本见[产物参考](artifacts.md#schema-与-wire-版本)。

## 环境变量

| 变量 | 用途 | 未设置时 |
|---|---|---|
| `CJDOC_TOOLCHAIN_VERSION` | 记录到源码缓存指纹的编译器版本 | 运行 `<cjc> --version` 并从 `Cangjie Compiler:` 行提取 |
| `CJDOC_TOOLCHAIN_TARGET` | 缓存指纹中的目标平台 | `unknown-target` |
| `CJDOC_TOOLCHAIN_FINGERPRINT` | 缓存指纹中的工具链指纹 | `unknown-toolchain` |
| `CJDOC_STDX_DIGEST` | 缓存指纹中的 stdx 摘要 | `unknown-stdx` |
| `CJDOC_STDX_DEPENDENCY_DIGEST` | stdx 依赖摘要 | 沿用 `CJDOC_STDX_DIGEST` |
| `CJDOC_STDX_VARIANT` | stdx 变体 | `unknown-variant` |
| `CANGJIE_HOME` | 缓存指纹里的 SDK 路径 | 回退到 `CANGJIE_SDK_ROOT`，再回退到 `unknown-sdk` |
| `HOME` | 未给 `--cjpm-cache` 时的 cjpm 缓存根 `$HOME/.cjpm` | 缓存依赖发现报 `CJDOC1021` 并跳过 |

`CJDOC_TOOLCHAIN_*` 与 `CJDOC_STDX_*` 只作为缓存键提示，不认证实际编译器、标准库或 stdx 构建。外部高亮进程只继承 `PATH`、`SystemRoot`、`WINDIR`、`TEMP`、`TMP`、`TMPDIR`、`LANG`，不继承 `NODE_OPTIONS`、`NODE_PATH` 或其他项目环境。

## 默认值与优先级

- 显式 CLI 值优先于项目配置；未指定时按项目配置与内置默认值。`cjdoc.toml` 中的 `[output]`、`[analysis]`、`[semantic]` 只填未给出的选项，`check` 不使用 `[output]`。
- 关闭型开关有对应的 `--no-agent-full`、`--no-include-path-dependencies`、`--no-include-cached-dependencies`，用于在项目中打开后用一次命令关闭；缓存方向由 `--cache-dir`、`--no-cache`、`--cache` 三者中最后出现的那个决定。
- 配置中的相对路径按项目根解析，与调用目录无关；`--project` 指向的项目根不会因调用目录而改变。
- `--max-doc-ir-mib` 覆盖配置；`--min-symbol-coverage`、`--min-parameter-coverage` 不覆盖 `[coverage]`，而是在配置门槛之外再加一套检查，两者都执行。
- `--format` 重复去重；`--cache-dir`、`--no-cache`、`--cache` 按最后出现的那个生效。
- `--validation-report`、`--api-diff-report`、`--doc-source`、`--doc-inventory-pin`、`--require-language`、`--cfg`、`--dependency-source`、`--chir-import-path` 可重复，其含义是并列而不是覆盖。
- 不要靠重复其他参数表达组合语义；除上述选项外重复给出不会产生新行为。

## 退出码

| 范围 | 退出码 | 含义 |
|---|---|---|
| generate、check、diff、versions compose、schema | 0 | 完成且所选策略未失败 |
| 同上 | 1 | 文档 error、`--deny-warnings` 遇到的 warning、覆盖率或 API 门槛失败、示例检查失败 |
| 同上 | 2 | 用法、配置或输入错误（含选项互斥、取值范围、配置文件语法） |
| render | 同上三条 | 输入不是有效的 Doc IR v23 bundle 目录（含传入独立逻辑 JSON 或 `/22`）、输入/输出目录重叠、无法读取或超出 `--max-doc-ir-mib` 时为 `2` |
| verify / export | 0 / 2 | bundle 有效为 `0`；参数不合法、非目录或 bundle 校验失败为 `2` |
| query | 0 | `ok`、`ambiguous`、`not_found`、`source_incomplete` |
| query | 2 | `invalid_request`、`scope_mismatch`、`stale_cursor` |
| query | 3 | `budget_exceeded`、`resource_limit`、`unavailable` |
| mcp 启动 | 2 / 3 | 无效参数或输入 / 输入不可用；启动后按 JSON-RPC 与 tool 结果判断 |

`query` 的 `0` 不代表唯一匹配：必须读结果里的 `status`。`generate` 在诊断失败时仍可能写出输出（有界回退产物），是否可用要看诊断与 `apiCollectionState`。
