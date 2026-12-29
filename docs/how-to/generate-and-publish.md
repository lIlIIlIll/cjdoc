# 生成并发布文档

在含 `cjpm.toml` 的项目根运行 `cjdoc`。生成的 HTML 可直接打开，也可原样上传到静态托管。没有项目可用时，先完成[第一个站点](../tutorials/first-site.md)。

## 1. 生成 HTML 站点

指定 HTML 格式和发布目录：

```bash
OUT=target/doc-publish
cjdoc generate --project . --format html --output "$OUT"
```

命令成功后打开 `$OUT/html/index.html`。如果没有 `[output].formats` 且省略 `--format`，命令只生成 `$OUT/doc-ir/`（`manifest.json` 及分片目录）。想让项目平时直接生成 HTML，可以在 `cjdoc.toml` 保存默认值：

```toml
[output]
formats = ["html"]
```

这时在项目根执行 `cjdoc generate` 即可，显式的 `--format` 会替换整份格式列表。对现有 `[output]` 表增加或修改 `formats`，不要再写一个同名表。

使用新目录，或复用 cjdoc 之前生成的输出根。不要先建空目录，也不要把手工修改放进生成文件；重新生成会移除不再需要的已管理产物。遇到目录或锁冲突，见[管理输出](manage-outputs.md)。

## 2. 阅读页面、搜索和深链

用浏览器打开生成的 `index.html`，不需要本地服务器。点「搜索文档」，或按 `Ctrl+K`（macOS 为 `⌘K`）、`/`，输入声明名称。在 `docdemo` 中可搜索 `greet`，查看签名、参数、返回值和示例。也可以从首页进入「API 参考」，在包的「浏览声明」中打开 `greet`；关闭 JavaScript 后仍可打开详情。

左侧导航树可按名称筛选包、类型和成员。当前分支只显示部分条目时，点「显示全部 N 项」继续浏览；关闭 JavaScript 时用该处的完整索引链接。宽屏的「本页目录」在右侧，窄屏可在正文前展开。

分享包时可复制包页地址，例如 `/packages/pocketkit/authoring/`。旧包地址和章节链接仍可打开。包页的「本页目录」跳到声明行，点行中的名称才打开独立详情。
双语站的包页保留当前语言目录，例如 `/docs/zh-CN/packages/pocketkit/authoring/`。

在页眉的「显示设置」调整阅读方式：

| 想改变什么 | 设置 |
|---|---|
| 长代码行不想横向滚动 | 「代码块长行 → 自动换行」 |
| 长预期输出一开始就展开 | 「长输出默认状态 → 展开」 |
| 一开始只看示例标题 | 在「示例默认状态」选择折叠 |
| 同一 API 的同级提示集中读 | 「API 提示 → 按类型合并」；默认逐条显示，只有一条时仍单独显示 |
| 还原字号、字体、主题及其他阅读设置 | 「恢复默认设置」；语言和搜索筛选不变 |

分享页面与深链规则：

- **复制链接**：页首的**复制链接**指向当前页面；成员操作区的**复制链接**指向该成员的独立页，**查看源码**是单独入口。浏览器拒绝写入剪贴板时，可直接选中显示的地址手动复制。
- **HTTP 与离线地址**（以 PocketKit 为例）：HTTP 上类型和成员使用目录地址，如 `/pocketkit/TextCatalog/`、`/pocketkit/TextCatalog/join/`；重载集合页 `/pocketkit/TextCatalog/find/` 列出全部重载，具体签名页复制的链接会回到对应签名。离线打开时保留末尾 `index.html`。
- **避免手工拼路径**：若多个声明名在目标文件系统上无法区分（如大小写或 Unicode 等价拼写），生成器会自动分配不同地址，分享时请使用页面上的**复制链接**。

已有独立签名页的重载，新增或调整其他重载的顺序后仍可用原地址打开，例如 `signature-Int64/`。普通成员只有一个签名时直接打开成员页；新增第一个重载后，原成员地址变为签名选择页。签名路径过长时，从选择页仍可打开较短的地址。若收藏了旧版的 `signature-1/` 之类的编号链接，请在选择页打开所需签名，再用**复制链接**更新收藏。

**从接口找实现**：在 PocketKit 展示站搜索 `pocketkit.io.Readable`，打开接口页，在「已知实现者」中点 `pocketkit.io.TextReader`，即可查看它的 `read()` 和 `close()`。继承接口的子接口和继承开放类的子类列在「子类型」中。列表只包含本次文档收录、当前受众可见的直接关系，条目旁标明来源模块。「部分解析」表示关系尚未完全确认。

HTML 中有多条记录时，聚焦分区标题后按 `Enter` 或空格展开，无需 JavaScript。打印时会展开列表。Markdown 的类型页也按「已知实现者」「子类型」「扩展」分列。

扩展声明有独立页面，从类型页可打开扩展块和成员。扩展块通常在类型的 `extensions/` 下。为泛型实参或另一个包定义的扩展也有各自的成员链接。发布后用**复制链接**分享，不必手工拼接。

设置在支持本地存储的浏览器中保留。不同 API 或指南正文里的提示不会合并。换行和折叠不改变复制内容，也不影响[示例检查](check-examples.md)。示例输出是作者写下的预期文本。

## 3. 指定站点字体

要为正文和代码指定默认字体，重新生成时传字体族列表：

```bash
cjdoc generate --project . --format html --output "$OUT" \
  --html-font-sans '"Source Han Sans SC", system-ui, sans-serif' \
  --html-font-mono '"JetBrains Mono", ui-monospace, monospace'
```

刷新页面后使用列表中第一个已安装的字体。cjdoc 不下载字体文件；建议在列表末尾保留通用字体族。读者在显示设置里选过字体时，以读者的选择为准。若报 `invalid --html-font-sans value` 或 mono 对应错误，检查[字体列表规则](../reference/cli.md#生成和离线渲染的输出选项)。

## 4. 通过 HTTP 阅读

想在本地模拟静态托管时，用 Python 3 提供整个 `html/`：

```bash
python3 -m http.server 8000 --bind 127.0.0.1 --directory "$OUT/html"
```

打开 `http://127.0.0.1:8000/`，试一次搜索和深链。端口已被占用时，同时换命令和浏览器地址里的端口。使用结束按 `Ctrl+C`。这个静态服务器不会自动重建，也没有 `__cjdoc/status.json`；要边改边看，用[本地预览](preview.md)。

## 5. 发布整个 HTML 目录

默认生成的 `llms.txt` 将指南、包入口和 `agent/manifest.json` 列在一起。若还需要搜索引擎用的站点地图，把下面的示例地址换成实际托管 `$OUT/html/` 的地址，保留部署子目录：

```bash
cjdoc generate --project . --format html --output "$OUT" \
  --site-base-url https://docs.example.test/library/
```

打开 `$OUT/html/sitemap.xml`，确认 `<loc>` 里的地址都以部署地址开头。已有 `doc-ir/` bundle 目录时也可以用 `cjdoc render --input doc-ir --format html --output "$OUT" --site-base-url https://docs.example.test/library/`（输出目录不得与输入目录重叠）。用 `--all-languages` 发布时，地址不要附加语言目录，所有语言共用一份[站点地图](../reference/artifacts.md#多语言产物布局)。

确认生成命令以 `0` 结束，再把 `$OUT/html/` 的**全部内容**上传到托管平台的文档根目录。保留子目录、相对路径和文件名大小写。若有多语言或多版本，发布共同的站点根，不要只传一棵语言或版本子树。

从托管地址打开首页，搜索一个声明，再直接打开它的链接。若首页可用但搜索、样式或深链失效，检查是否漏传了资源、索引或页面子目录。发布前检查报告、源码链接以及 `agent/` 中的机器文档是否适合公开；[选择受众不等于脱敏](select-inputs.md)。

静态托管要把以 `/` 结尾的目录地址交给该目录的 `index.html`，不需要前端重写规则；站点挂在 `/docs/` 时，声明链接保留 `/docs/`，版本站里的链接也保留当前版本。双语站的默认语言 API 地址没有语言前缀：默认语言是 `zh-CN` 时，`/docs/pocketkit/TextCatalog/` 是中文，`/docs/en/pocketkit/TextCatalog/` 是英文，入口不受浏览器语言影响。

## 6. 按需生成其它格式

一次生成站点、Markdown、快照和报告：

```bash
cjdoc generate --project . \
  --format html --format markdown --format json \
  --format api-surface --format coverage --format symbol-index \
  --output "$OUT"
```

| 输出根下的位置 | 用途 |
|---|---|
| `html/index.html` | 阅读或发布站点 |
| `markdown/index.md` | 阅读 Markdown 文档 |
| `doc-ir/` | 校验、导出、查询或重渲染快照 |
| `api-surface/api-surface.json` | 比较版本间的 API |
| `coverage/coverage.json`、`coverage/quality.json` | 检查覆盖率和文档质量 |
| `symbol-index/symbol-index.json` | 让其他项目链接到本站文档 |

完整文件清单见[输出文件参考](../reference/artifacts.md)。

## 7. 把单个 JSON 写入标准输出

```bash
mkdir -p target
cjdoc generate --project . --format json --stdout > target/project.logical.json
```

退出码为 `0` 后再读取 `target/project.logical.json`；诊断写到标准错误。`--stdout` 的 `--format json` 输出逻辑调试视图 `cjdoc.doc-ir/23`（不能再作为 CLI `--input`/`--snapshot` 读回）；`--stdout` 要求恰好一个 JSON 类格式（`json`、`api-surface`、`coverage` 或 `symbol-index`），不能与 `--output`、`--force-owned`、`--all-languages` 同用。

## 失败时怎么办

| 现象 | 原因 | 处理 |
|---|---|---|
| 没有生成 `html/` | 省略了 `--format html` 且未配置 `[output].formats` | 显式传入 `--format html` 或在 `cjdoc.toml` 中配置 |
| 打开的还是旧页面 | 浏览器或静态服务器仍指向旧目录 | 核对 `$OUT/html/index.html` 路径后刷新页面 |
| 有文件但命令以 `1` 退出 | 存在文档错误或门槛未达标 | 先修复诊断并确认退出码为 `0`，再发布 |
| 写入被拒绝 | 目录归属或锁冲突 | 不要删不明所有权记录或锁，按[管理输出](manage-outputs.md)处理 |

## 下一步

- [本地预览](preview.md)：边改注释边刷新查看效果。
- [管理输出](manage-outputs.md)：复用输出目录、处理冲突与调整源码缓存。
- [比较 API 与发布版本](compare-and-version.md)：检查破坏性变化并组合多版本站点。
