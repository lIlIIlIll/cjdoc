# 配置代码高亮

给 Markdown 围栏标上 `cangjie`（或 `cj`）、`toml`、`json`、`bash`，cjdoc 默认就会高亮，无需 Node.js。Python 和 YAML 需要另外启用外部适配器。高亮在生成时完成，读者无需安装工具。

## 什么时候用本页

- 要检查内置高亮效果，或项目已有 `languages` 配置：看第 1 步。
- 想让代码块保持纯文本、便于逐字对照：看“关闭高亮”。
- 想给 Python、YAML 上色：看第 3 步，需要 Node.js 与仓库源码副本。

## 前提条件

- 已按[安装 cjdoc](../getting-started/install.md)安装 `cjdoc`，当前终端已加载仓颉 SDK 环境。
- 前两步只需要已安装的 `cjdoc` 与 Bash。
- 第 3 步（外部语言高亮）另需 Node.js、npm，以及仓库中的 `tools/highlight/` 目录（从源码构建时由 `CJDOC_SOURCE` 指向；预编译发行包用户可先浅克隆对应 tag 获取该目录：`git clone --branch v0.7.10 --depth 1 https://github.com/lIlIIlIll/cjdoc.git && export CJDOC_SOURCE="$PWD/cjdoc"`）。

```bash
mkdir -p "$HOME/.cache/cjdoc/examples"
TASK_ROOT="$(mktemp -d "$HOME/.cache/cjdoc/examples/highlight.XXXXXX")"
printf '%s\n' "$TASK_ROOT"
```

后面所有命令都沿用 `$TASK_ROOT`。

## 1. 确认四种语言的内置高亮

下面的配置只指定指南首页，不设置 `[highlight]`，使用默认语言列表。

````bash
mkdir -p "$TASK_ROOT/src" "$TASK_ROOT/docs"

cat > "$TASK_ROOT/cjpm.toml" <<'EOF'
[package]
cjc-version = "1.2.0"
name = "highlightdemo"
version = "0.1.0"
output-type = "static"
EOF

cat > "$TASK_ROOT/src/api.cj" <<'EOF'
package highlightdemo

/** 原样保留姓名并返回问候语。 */
public func greet(name: String): String { "Hello, ${name}!" }
EOF

cat > "$TASK_ROOT/cjdoc.toml" <<'EOF'
[docs]
index = "docs/index.md"
EOF

cat > "$TASK_ROOT/docs/index.md" <<'EOF'
# Code highlighting example

这些代码块都不需要 Node.js：

```cangjie
public func greet(name: String): String { "Hello, ${name}!" }
```

```toml
[output]
formats = ["html", "json"]
```

```json
{"enabled": true, "count": 2}
```

```bash
cjdoc generate --project . --format html # 生成站点
```

在选择 Python 且配置外部 adapter 前，Python 块保持原文：

```python
def greet(name):
    return f"Hello, {name}!"
```
EOF

cd "$TASK_ROOT"
cjdoc generate --project . --format html --format json --output target/builtin
````

**预期结果**：退出码 `0`，打开 `$TASK_ROOT/target/builtin/html/concepts/index.html`。仓颉的 `public`、TOML 的 `formats`、JSON 的 `true` 和 Bash 的注释都有颜色，Python 块是纯文本。

项目已有 `[highlight].languages` 时，显式列表会**替换**默认列表。要恢复全部内置语言，删除该行或写 `languages = ["cangjie", "toml", "json", "bash"]`。只要仓颉高亮就写 `languages = ["cangjie"]`。`sh`、`zsh` 不会自动当作 `bash`。

## 2. 关闭高亮

把 `mode` 改成 `off`，换一个新的输出目录：

```bash
cat > "$TASK_ROOT/cjdoc.toml" <<'EOF'
[docs]
index = "docs/index.md"

[highlight]
mode = "off"
EOF

cd "$TASK_ROOT"
cjdoc generate --project . --format html --format json --output target/off
```

**预期结果**：打开 `$TASK_ROOT/target/off/html/concepts/index.html`，五段源码仍可读，但没有任何 `cj-tok-*` 标记，也没有颜色。想恢复内置高亮，把 `mode` 改回 `"static"`。

`mode` 只接受 `static` 与 `off`，其它值以 `2` 退出并提示 `error: [highlight].mode must be static or off`。

## 3. 用锁定的 Node adapter 高亮外部语言

准备一个只属于本练习的 adapter 目录，复制四个文件并按锁文件安装依赖；`node_modules` 会装在这里，不写回仓库：

```bash
: "${CJDOC_SOURCE:?请设置为安装时保存的 CJDOC_SOURCE}"
HIGHLIGHT_DIR="$TASK_ROOT/highlight-tool"
mkdir -p "$HIGHLIGHT_DIR"
for file in .node-version adapter.mjs package.json package-lock.json; do
  cp "$CJDOC_SOURCE/tools/highlight/$file" "$HIGHLIGHT_DIR/$file"
done
HIGHLIGHT_ADAPTER="$HIGHLIGHT_DIR/adapter.mjs"
cd "$HIGHLIGHT_DIR"
npm ci --ignore-scripts
```

**预期结果**：`npm ci` 报告 `added 1 package`，`$HIGHLIGHT_DIR/node_modules/highlight.js` 存在。

- `npm ci --ignore-scripts` 按 `package-lock.json` 安装锁定版本且不执行生命周期脚本；请勿改为 `npm install`。
- 即使提供了 adapter 路径，cjdoc 也只向它发送已选中的 Python（`python` 或 `py`）和 YAML（`yaml` 或 `yml`）代码。

把外部语言写进配置，并用两个成对的绝对路径选项启动 adapter：

```bash
cat > "$TASK_ROOT/cjdoc.toml" <<'EOF'
[docs]
index = "docs/index.md"

[highlight]
mode = "static"
languages = ["cangjie", "toml", "json", "bash", "python", "yaml"]
on-error = "warn"
EOF

HIGHLIGHT_NODE="$(command -v node)"
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    HIGHLIGHT_NODE="$(cygpath -m "$HIGHLIGHT_NODE")"
    HIGHLIGHT_ADAPTER="$(cygpath -m "$HIGHLIGHT_ADAPTER")"
    ;;
esac
cd "$TASK_ROOT"
cjdoc generate --project . --format html --format json --output target/external \
  --highlight-node "$HIGHLIGHT_NODE" \
  --highlight-adapter "$HIGHLIGHT_ADAPTER"
```

**预期结果**：退出码 `0` 且没有 `CJDOC3120`。打开 `$TASK_ROOT/target/external/html/concepts/index.html`，仓颉块仍是内置高亮，Python 块里的 `def`、函数名与字符串带语法颜色。

安全与环境边界：

- `--highlight-node` 和 `--highlight-adapter` 必须同时给出，且均为不含 shell 元字符的绝对路径（Windows 需先转为原生路径）。
- `cjdoc.toml` 的 `languages` 只声明要高亮的语言列表，不自动安装语法，也不授权执行外部程序。
- 外部进程仅继承基础环境变量（`PATH`、`SystemRoot`、`WINDIR`、`TEMP`、`TMP`、`TMPDIR`、`LANG`），不继承 `NODE_OPTIONS` 或 `NODE_PATH`。

发布时只复制生成的 `html/` 树，不需要 Node、`node_modules` 或 adapter 目录。

## 高亮的资源上限

高亮是可选展示层，受固定预算约束：

| 对象 | 上限 | 超出时 |
|---|---|---|
| 单个代码块 | 解析上限 256 KiB 源码、65,536 个 span | 该块按纯文本输出 |
| 一次生成合计 | 32,768 个 span、4 MiB 元数据、4 MiB 原始代码准备量 | 后续签名与代码块省略高亮，仅报告一次 `CJDOC3028`（标明耗尽的预算维度 `metadata-bytes`/`total-spans`/`prepared-bytes`/`codec-budget-fallback`、已用/上限及省略的签名与代码块数），代码原文保留；HTML 与目录分片同时生成、或 `export`/`render` 展平目录包时若平面 Doc IR 仅因高亮超限，CLI 以 `CJDOC3028` 报告省略的签名/代码块数，并保留文档内容 |
| 外部适配器 | 输入 2 MiB、输出 3 MiB | 内置适配器超输出上限时主动返回 `plain`/`resource-limit`（保留纯文本，不触发 `on-error`）；宿主收到超限或非法响应时视为后端失败，按 `on-error` 处理 |

这些上限不是可调大的性能参数；保留纯文本仍然是可读文档。

## 失败时怎么办

内置高亮遇到未闭合的引号时，整块保留原文，不会改用外部适配器，也不会因此触发严格模式。内置词法分析失败（例如 JSON 转义无效）或外部进程失败时，代码块同样保留原文，诊断由 `[highlight].on-error` 决定：

| 配置 | 现象 |
|---|---|
| `warn`（默认） | 报告 `warning[CJDOC3120]: highlighting backend unavailable or invalid; code text was preserved`，生成以 `0` 退出，产物可用 |
| `error` | 报告 `error[CJDOC4027]: highlighting backend failed and [highlight].on-error is "error"; code text was preserved`，生成以 `1` 退出，代码原文仍写入产物 |

| 现象 | 原因 | 处理 |
|---|---|---|
| `CJDOC3120` 或 `CJDOC4027` | 内置词法分析失败，或外部适配器不可用或返回无效数据 | 用 `cjdoc export --input <dir>/doc-ir --format json --stdout` 导出逻辑视图并查看 `codeHighlight.reason`；`lexer-failed` 时检查围栏语言、引号、转义和分隔符，`backend-unavailable` 时核对外部路径和依赖 |
| `error: --highlight-adapter and --highlight-node must be supplied together`，退出码 `2` | 只给了一个选项 | 两个一起给；这时不会启动后端 |
| `error: --highlight-node requires an absolute path` 或 `error: --highlight-adapter requires an absolute path` | 传了相对路径 | 用 `command -v node` 与 `$HIGHLIGHT_ADAPTER` 展开后的绝对路径 |
| `error: --highlight-node requires a path without shell metacharacters` | 值里带空格、`;` 等字符 | 直接给可执行文件的绝对路径，不要写 `node --version` 这类命令 |
| `error: [highlight].languages contains duplicate language 'cangjie'`，退出码 `2` | 同一语言在数组里出现两次 | 去重；语言名归一化后也不能重复 |
| `error: [highlight].languages must not be empty`，退出码 `2` | 把数组写成空 | 至少列一个语言，或删掉整行使用默认值 |
| 写了 `languages = ["python"]` 但仍是纯文本 | 只列语言不会启用外部后端 | `generate`、`check` 或 `serve` 时同时给出两个路径选项 |
| `check` 因高亮 warning 失败 | 用了 `--deny-warnings` | 要么修好后端，要么在不需要外部高亮时把它从 `languages` 移除 |

配置键与可选值见[配置参考](../reference/configuration.md)，选项与约束见[CLI 参考](../reference/cli.md#可选语义和高亮后端)。

## 下一步

- [生成并发布完整静态站点](generate-and-publish.md)。
- [按症状排查故障](troubleshoot.md)。
