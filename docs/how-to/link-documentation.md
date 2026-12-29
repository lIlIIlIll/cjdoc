# 把依赖 API 链接到独立发布的文档站

为依赖库单独生成文档和符号索引，再用文档目录（catalog）和索引摘要把它们接入消费方站点，让消费方页面上的类型与相关链接跳到这份库文档。页面接入之外，本页也说明怎么让源码入口指向仓库提交、怎么链接标准库文档。

## 什么时候用本页

| 你要链接什么 | 跳转位置 |
|---|---|
| 链接到仓颉标准库在线文档（如 `String`、`ArrayList`） | [链接标准库文档](#可选链接标准库文档) |
| 为声明加上指向仓库源码的入口 | [链接到自己仓库的源码](#可选链接到自己仓库的源码) |
| 将外部依赖库文档通过 catalog + SHA-256 摘要接入消费方站点 | 从下方「1. 准备库与消费方源码」开始 |

只想把依赖源码一起生成进同一个站点时，用[选择输入](select-inputs.md)里的 `--include-path-dependencies`，不需要文档目录。

## 前提条件

- 已[安装 cjdoc](../getting-started/install.md)，当前终端已加载对应的仓颉 SDK，`cjpm` 可用。
- Bash 与 Python 3；Python 只用来计算索引文件摘要。
- 两份源码版本一致：库站点的索引必须来自消费方实际使用的库版本，否则匹配不上不是配置错误。

```bash
mkdir -p "$HOME/.cache/cjdoc/examples"
TASK_ROOT="$(mktemp -d "$HOME/.cache/cjdoc/examples/links.XXXXXX")"
mkdir -p "$TASK_ROOT/library/src" "$TASK_ROOT/consumer/src"
```

`$TASK_ROOT` 是本页所有文件的存放位置，后面一直沿用。

## 1. 准备库与消费方源码

库提供一个 `Label` 类型：

```bash
cat > "$TASK_ROOT/library/cjpm.toml" <<'EOF'
[package]
cjc-version = "1.2.0"
name = "linklib"
version = "0.1.0"
output-type = "static"
EOF

cat > "$TASK_ROOT/library/src/api.cj" <<'EOF'
package linklib

/** 提供由库 package 发布的标签。 */
public class Label {
    public init() {}

    /** 返回标签文本。 */
    public func text(): String { "from linklib" }
}
EOF
```

消费方通过路径依赖使用这个类型，并在注释里引用它：

```bash
cat > "$TASK_ROOT/consumer/cjpm.toml" <<'EOF'
[package]
cjc-version = "1.2.0"
name = "linkconsumer"
version = "0.1.0"
output-type = "static"

[dependencies]
linklib = { path = "../library", output-type = "static" }
EOF

cat > "$TASK_ROOT/consumer/src/api.cj" <<'EOF'
package linkconsumer

import linklib

/** 返回真实 linklib 依赖提供的文本。
 * @param label 来自 linklib 的值。
 * @see linklib.Label
 */
public func render(label: linklib.Label): String { label.text() }
EOF
```

`linklib` 的页面由独立库站点提供，所以生成消费方时不要加 `--include-path-dependencies`：加了之后依赖源码会进入本地文档，类型链接可能改指本地页面。

## 2. 生成库文档并固定索引摘要

生成库的 HTML 和符号索引，再对整个索引文件计算 SHA-256：

```bash
cjdoc generate --project "$TASK_ROOT/library" \
  --format html --format symbol-index --output "$TASK_ROOT/library-site"
INDEX="$TASK_ROOT/library-site/html/symbol-index.json"

PIN="$(python3 - "$INDEX" <<'PY'
import hashlib
import sys
from pathlib import Path

digest = hashlib.sha256()
with Path(sys.argv[1]).open("rb") as source:
    for block in iter(lambda: source.read(1024 * 1024), b""):
        digest.update(block)
print(digest.hexdigest())
PY
)"
printf '%s\n' "$PIN"
```

**预期结果**：`$TASK_ROOT/library-site/html/symbol-index.json` 存在，`$PIN` 是 64 位十六进制摘要。库重新生成后索引内容会变，需要重新计算摘要；不要复用旧值。

## 3. 登记库文档并生成消费方

写一份 catalog，说明索引在哪、发布后依赖页面放在哪个相对地址：

```bash
cat > "$TASK_ROOT/cjdoc-documents.json" <<'EOF'
{
  "schemaVersion": "cjdoc.doc-sources/1",
  "documents": [
    {
      "index": "library-site/html/symbol-index.json",
      "baseUrl": "./dependencies/linklib",
      "priority": 0
    }
  ]
}
EOF

cjdoc generate --project "$TASK_ROOT/consumer" \
  --doc-source "$TASK_ROOT/cjdoc-documents.json" \
  --doc-inventory-pin "$INDEX=$PIN" \
  --format html --format json --output "$TASK_ROOT/consumer-site"
```

两个路径基准不同：catalog 里的 `index` 相对 **catalog 文件所在目录**解释，`--doc-source` 与 `--doc-inventory-pin` 的相对路径相对 **`--project` 指定的项目根**。本页都使用绝对路径以避免混淆。`--doc-source` 可以重复，也可以直接给一个含 `cjdoc-documents.json` 的目录。

**预期结果**：退出码为 `0`。`@see linklib.Label` 在外部索引中找到唯一目标后，不再因缺少本地声明报告 `CJDOC3008`。类型仍可能报告 `CJDOC3041`（未解析类型链接）。导出到 bundle 目录外的逻辑 JSON 确认外部链接：

```bash
cjdoc export --input "$TASK_ROOT/consumer-site/doc-ir" --format json --stdout \
  > "$TASK_ROOT/consumer-site.logical.json"
python3 - "$TASK_ROOT/consumer-site.logical.json" <<'PY'
import json
import sys

doc = json.load(open(sys.argv[1], encoding="utf-8"))
print("documentSets:", [(d["library"], d["state"], d["baseUrl"]) for d in doc["documentSets"]])
render = next(d for d in doc["declarations"] if d.get("name") == "render")
nav = render["parameters"][0]["type"]["navigation"]
print("state:", nav["state"], "matchLevel:", nav["matchLevel"])
print("url:", nav["url"])
PY
```

预期：

```text
documentSets: [('linklib', 'declared', './dependencies/linklib')]
state: resolved matchLevel: exact
url: ./dependencies/linklib/linklib/Label/index.html
```

> [!NOTE]
> `matchLevel` 为 `exact` 表示依赖身份、索引摘要与发布文档集身份互相符合。pin 只校验索引文件的字节，不认证远端托管站点，详见[状态与限制](../reference/states-and-limits.md#解析匹配与语义状态)。

## 4. 放入依赖页面并沿链接检查

catalog 不会替你复制或下载文档。把库的完整 HTML 树放到 `baseUrl` 对应位置：

```bash
mkdir -p "$TASK_ROOT/consumer-site/html/dependencies"
cp -R "$TASK_ROOT/library-site/html" "$TASK_ROOT/consumer-site/html/dependencies/linklib"
xdg-open "$TASK_ROOT/consumer-site/html/index.html"
```

macOS 用 `open`，Windows PowerShell 用 `Start-Process` 打开同一个入口。

**预期结果**：在消费方的 `render` 页面点击参数类型 `linklib.Label`，再点击“另请参阅”里的 `linklib.Label`，两处都应打开库站点中的 `Label` 页面。发布时上传完整的 `consumer-site/html/`，包含 `dependencies/linklib/`；只传消费方页面会让链接 404。

## 可选：链接到自己仓库的源码

### 只标出源码位置

`--repository-url` 可自动识别 `github.com`、`gitcode.com`、`gitlab.com`、`gitea.com` 和 `gitee.com`。以下以 GitHub 为例，在 HEAD 已推送的项目根目录从 origin 取得仓库地址。其他平台直接使用仓库的 HTTPS 根地址：

```bash
SOURCE_ROOT="$(git rev-parse --show-toplevel)"
SOURCE_REVISION="$(git rev-parse HEAD)"
SOURCE_REPOSITORY="$(git remote get-url origin)"
case "$SOURCE_REPOSITORY" in
  git@github.com:*) SOURCE_REPOSITORY="https://github.com/${SOURCE_REPOSITORY#git@github.com:}" ;;
esac
SOURCE_REPOSITORY="${SOURCE_REPOSITORY%.git}"

cjdoc generate --project . --format html \
  --repository-url "$SOURCE_REPOSITORY" \
  --repository-revision "$SOURCE_REVISION" \
  --repository-root "$SOURCE_ROOT" \
  --output target/doc-source-links
```

**预期结果**：声明页面的源码入口指向 `https://github.com/<owner>/<repo>/blob/<revision>/<文件>#L<起>-L<止>`。三个选项只标出源码位置，不推送源码：`--repository-url` 与 `--repository-revision` 必须成对给出，`--repository-root` 必须是存在的目录，被引用的源码必须位于该目录内。这三个选项只对 `generate` 与 `serve` 有效。

这类链接的来源状态是 `declared`：它声明了仓库与路径，但没有校对文件摘要。

### 用回执校对源码，或链接自建仓库

在 `cjdoc.toml` 中按[多仓源码来源登记](../reference/configuration.md#sourcerepositories多仓源码来源登记)填写 `[[source.repositories]]`。例如，自建 GitLab 的项目地址是 `https://git.example.test/team/sdk/core` 时，把这段地址填入 `url`，并指定 `provider = "gitlab"`。在回执的 `repository` 对象中也填写相同的 `url`、`provider` 和完整提交号 `revision`。

将可信发布方提供的回执保存到 `receipt` 指定的路径，把通过独立渠道取得的回执 SHA-256 填入 `receipt-sha256`。回执的 `files` 应记录每个仓内文件的路径和原始字节摘要。然后生成快照并离线重放：

```bash
cjdoc generate --project . --format json --output target/source-snapshot
cjdoc render --input target/source-snapshot/doc-ir --format html --output target/source-replay
```

用 `cjdoc export --input target/source-snapshot/doc-ir --format json --stdout` 导出逻辑视图后，在 `files[].provenance` 中检查 `state` 是否为 `verified`、`evidenceKind` 是否为 `caller_pinned_receipt`。打开 `target/source-replay/html/index.html`，进入声明页。上例中 `src/api.cj` 第 4 行的源码链接应指向仓库根下的 `/-/blob/<revision>/src/api.cj#L4`。重放保留快照中的来源证据，不会重新访问仓库或校验回执。

如果收到 `CJDOC1032`，查看同一文件的 `reason`，核对仓库、提交号、回执 pin 和文件摘要。校验失败时仍可阅读声明，但不会显示该文件的源码链接。

## 可选：链接标准库文档

内置可选版本为 `1.0.5`、`1.1.0`、`1.1.0-beta.25`、`1.1.3`、`1.2.0`：

```bash
mkdir -p "$TASK_ROOT/stdlib/src"
cat > "$TASK_ROOT/stdlib/cjpm.toml" <<'EOF'
[package]
cjc-version = "1.2.0"
name = "stdliblinkdemo"
version = "0.1.0"
output-type = "static"
EOF
cat > "$TASK_ROOT/stdlib/src/api.cj" <<'EOF'
package stdliblinkdemo
import std.collection.ArrayList
import std.core as core

/** 接收标准库列表并返回文本。
 * @param values 标准库列表。
 * @return 示例文本。
 */
public func accept(values: ArrayList<String>): String { "ok" }

/** 使用限定类型名声明同一组标准库类型。 */
public func acceptQualified(values: core.String): core.String { "ok" }
EOF

cjdoc generate --project "$TASK_ROOT/stdlib" \
  --format html --stdlib-doc-version 1.2.0 --output "$TASK_ROOT/stdlib-site"
```

**预期结果**：`ArrayList` 与 `String` 链接到 `https://cj-docs.gitcode.com/zh/1.2.0/libs/std/...`。版本参数只选择链接目录，不检查项目是否使用了完全相同的 SDK API。

不在列表里的版本必须同时给出 `--stdlib-doc-base-url`，例如 `--stdlib-doc-version 1.1.3 --stdlib-doc-base-url https://cj-docs.gitcode.com/zh/1.1.3/libs/std`；地址必须是 HTTPS 且以 `/libs/std` 结尾。两个选项只适用于 `generate`，也不要与站点发布标签 `--doc-version` 混淆；`render` 保留快照中的既有链接。

## 失败时怎么办

| 现象 | 原因 | 处理 |
|---|---|---|
| warning `CJDOC2312: documentation source: inventory SHA-256 does not match the independently supplied host pin` | 索引字节与 pin 不一致（库已重生成，或 pin 抄错） | 重新生成库文档、重算摘要、更新 pin 后重新生成消费方 |
| warning `CJDOC2312: documentation source: documentation source catalog is invalid, unavailable or over budget` | catalog 文件不存在、`schemaVersion` 不是 `cjdoc.doc-sources/1`，或 `index` 指向的文件缺失、不安全 | 核对 catalog 路径、字段与索引路径；`index` 相对 catalog 目录解释 |
| warning `CJDOC2313: … invalid href for record …` | 外部符号索引记录缺少 `href`，或它的值不是字符串、含换行或空格等不安全内容 | 按索引文件名和记录名修正 `href`。名称过长或无法安全显示时，`record #N` 指索引数组中的第 N 条记录，从 1 开始计数。若提示已达诊断上限，重新生成索引。被拒绝的地址不会生成链接。若同时看到 `CJDOC3027`，请从 `generate` 或 `check` 的标准错误输出查找记录名，资源受限的快照不保留这些明细 |
| warning `CJDOC2310` / `CJDOC2311: ... no documentation symbol in the selected module dependency context` | 没有可用的库文档匹配，或库版本与消费方使用的不一致 | 用消费方所用版本重新生成库文档，同步索引、摘要与已发布的 HTML |
| 链接已生成但打开是 404 | 库 HTML 树没复制，或位置与 `baseUrl` 不一致 | 把整个 `library-site/html` 复制到 `consumer-site/html/dependencies/linklib`，并确认发布平台保留文件名大小写 |
| 目标仍不确定 | 存在多个候选文档集、版本或语言 | 导出逻辑视图（`cjdoc export --input <dir>/doc-ir --format json --stdout`）查看导航状态收窄条件，不要按同名类型任选一份 |
| `error: repository URL must be a canonical HTTPS root matching its provider`，退出码 `2` | 传了 SSH 地址、非仓库根地址或不能自动识别的域名 | 改用 HTTPS 仓库根地址；自建域名改用 `[[source.repositories]]` 并指定 `provider` |
| `error: --repository-url and --repository-revision must be provided together` | 只给了其中一个 | 三个源码链接选项一起给 |
| `error: repository root must be an accessible directory` | `--repository-root` 不存在 | 指向仓库根的真实路径 |
| `error: repository revision must be non-empty without whitespace, controls or dot segments` | revision 为空、含空白或控制字符，或有 `.`、`..` 路径段 | 用 `git rev-parse HEAD` 的完整提交号 |
| `error: --stdlib-doc-base-url is required for this standard-library documentation version` | 版本不在内置列表 | 补 `--stdlib-doc-base-url` |
| `error: --stdlib-doc-base-url must be HTTPS and end in /libs/std` | 地址不是 HTTPS 或后缀不对 | 使用形如 `https://cj-docs.gitcode.com/zh/<版本>/libs/std` 的地址 |

规则细节见[状态与限制](../reference/states-and-limits.md)与 [CLI 参考](../reference/cli.md)，维护者视角的契约说明见[跨文档链接设计](https://github.com/lIlIIlIll/cjdoc/blob/main/docs/maintainer/document-links.md)。

## 下一步

- [选择依赖源码与可见范围](select-inputs.md)。
- [生成并发布完整站点](generate-and-publish.md)。
- [查完整配置规则](../reference/configuration.md)。
