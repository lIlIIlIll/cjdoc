<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/brand/lockup-dark.svg">
    <img src="docs/assets/brand/lockup-light.svg" width="280" alt="cjdoc">
  </picture>
</h1>

<p align="center"><strong>从仓颉源码和文档注释生成可搜索、可离线阅读的 API 站点。</strong></p>

<p align="center">
<a href="https://github.com/lIlIIlIll/cjdoc/releases"><img src="https://img.shields.io/github/v/release/lIlIIlIll/cjdoc?style=flat&amp;label=release" alt="上游发行版"></a>
<a href="https://github.com/lIlIIlIll/cjdoc/actions/workflows/ci.yml?query=branch%3Amain"><img src="https://img.shields.io/github/actions/workflow/status/lIlIIlIll/cjdoc/ci.yml?branch=main&amp;style=flat&amp;label=CI%20main" alt="上游 main CI"></a>
<a href="https://github.com/lIlIIlIll/cjdoc/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-176a54?style=flat" alt="MIT 许可证"></a>
<a href="docs/getting-started/install.md"><img src="https://img.shields.io/badge/Cangjie_SDK-1.2.1-176a54?style=flat" alt="当前源码使用 Cangjie STS 1.2.1 SDK"></a>
</p>

<p align="center">
<a href="https://liliilill.github.io/cjdoc/">在线演示</a> · <a href="#快速开始">快速开始</a> · <a href="#安装">安装</a> · <a href="docs/README.md">用户手册</a>
</p>

<p align="center">
  <a href="docs/assets/readme/preview-themes.webp">
    <img src="docs/assets/readme/preview-themes.webp" width="900" alt="PocketKit 中文文档：authoring 包的两条声明和本页目录、firstTextOrEmpty 的弃用原因，以及展开的 TextCatalog.first 成员">
  </a>
</p>

<p align="center">由当前源码版 cjdoc 生成的 PocketKit 文档（含部分尚未进入发行包的新特性） · 点图查看原图</p>

## 快速开始

在已有 `cjpm` 项目的根目录即可开始，不需要修改 `cjpm.toml`。如果手边还没有项目，可跟着[第一个站点](docs/tutorials/first-site.md)从空目录练习。

### 1. 为一个 API 写注释

在已有包的源码目录新建 `greet.cj`（将首行 `package demo` 改为当前目录的包名，避免与已有函数重名）：

~~~cangjie
package demo

/**
 * 为名字生成问候语。
 *
 * 名字里的空白原样保留，允许空字符串。
 *
 * @param name 要问候的名字。
 * @return 格式为 `Hello, <name>!` 的字符串。
 * @example 问候普通名字和空名字 {must-pass run}
 * ```cangjie
 * println(greet("Cangjie"))
 * println(greet(""))
 * ```
 * ```output
 * Hello, Cangjie!
 * Hello, !
 * ```
 */
public func greet(name: String): String {
    return "Hello, ${name}!"
}
~~~

cjdoc 从源码读取声明签名，从紧邻声明的 `/** ... */` 注释读取说明和示例。`output` 围栏展示作者写下的预期输出；生成站点时不会执行示例代码，也不会自动补写说明或译文。

### 2. 生成并打开静态站点

在项目根目录运行：

```bash
cjdoc generate --project . --format html
```

用浏览器直接打开 `target/doc/html/index.html`（无需本地服务器），在页眉按 `Ctrl+K`（macOS 为 `⌘K`）搜索 `greet`，即可看到签名、参数与返回值说明、示例代码及预期输出。

> [!NOTE]
> 未在 `cjdoc.toml` 中配置 `[output].formats` 时，省略 `--format html` 默认只生成 `target/doc/doc-ir/`（`manifest.json` 及分片目录）。

### 3. 边改边看（本地预览）

```bash
cjdoc serve --project .
```

打开 `http://127.0.0.1:8080/`。修改 `greet.cj` 中的注释并保存，待终端提示重建完成后刷新页面即可看到改动；按 `Ctrl+C` 停止预览。更多选项见[本地预览指南](docs/how-to/preview.md)。

要验证可信项目里的示例代码能否编译并通过预期输出比对，再运行 `cjdoc check --project . --check-examples`；环境要求与诊断处理见[检查示例](docs/how-to/check-examples.md)。

## 安装

支持 Linux x64、macOS ARM64 和 Windows x64，运行前需在当前终端加载匹配版本的仓颉 SDK。

1. 安装并加载 v0.7.10 所需的 [Cangjie STS 1.2.1 SDK](https://cangjie-lang.cn/download/1.2.1)，确认 `cjc -v` 与 `cjpm -v` 均报告 `1.2.1`。
2. 前往 [v0.7.10 发布页](https://github.com/lIlIIlIll/cjdoc/releases/tag/v0.7.10)下载对应平台的**完整归档压缩包**（内含配套 worker，不要只下载单独的可执行文件），[校验后解压](docs/getting-started/install.md#安装预编译发行包)。
3. 保持 `cjdoc` 与 `chir-worker-main`（Windows 均带 `.exe`）在同一目录，将该目录加入 `PATH`。
4. 运行 `cjdoc --version`，确认输出 `cjdoc 0.7.10`。

需要体验当前源码的新特性，可[从源码构建](docs/getting-started/install.md#从源码构建)。若你在解压后的发行包里阅读本文件，可按 `release-manifest.json` 中的 `sourceCommit` 在 [GitHub 仓库](https://github.com/lIlIIlIll/cjdoc)查阅同版本文档。

## 用文档完成什么

| 你的任务 | 从这里开始 |
|---|---|
| 给 API 站点加项目首页、包概述或上手指南 | [加入首页和指南](docs/tutorials/add-guides.md) |
| 把生成的站点发给同事或部署到静态托管 | [生成与发布](docs/how-to/generate-and-publish.md) |
| 找出漏写的说明，给 CI 加文档覆盖率门槛 | [检查质量](docs/how-to/check-quality.md) |
| 为同一套 API 和指南发布中英文切换 | [发布中英文](docs/tutorials/publish-languages.md) |
| 检查升级破坏性变化，发布多版本站点 | [比较 API 与发布版本](docs/how-to/compare-and-version.md) |
| 让编辑器或 Agent 查询冻结文档快照 | [命令行查询与 MCP](docs/how-to/query-and-mcp.md) |

- 查命令、配置或注释标签：打开[用户手册](docs/README.md#查规则)。
- 导出 Markdown、JSON、覆盖率或 API 报告：见[产物与格式参考](docs/reference/artifacts.md)。
- 调整公开范围或包含依赖源码：见[选择输入](docs/how-to/select-inputs.md)。
- 启动失败或输出不符合预期：见[按症状排错](docs/how-to/troubleshoot.md)。

## 让 Agent 编写 API 注释

仓库随附了 `skills/cjdoc-api-comments/` 技能包（要求 Python 3.11+，以及已安装的 `cjdoc` 与匹配的仓颉 SDK）。将其完整复制到你的仓颉项目中即可让编程助手按源码补写注释并打开预览页核对（如目标目录已有同名技能请先确认避免覆盖）：

| Agent | 复制到项目内 | 调用方式 |
|---|---|---|
| Codex | `.agents/skills/` | `$cjdoc-api-comments` |
| Claude Code | `.claude/skills/` | `/cjdoc-api-comments` |

示例提示词：「为 `greet` 补写 cjdoc 注释，说明空名字的结果，并给我 API 详情页链接。」

## 参与开发

修改或构建 cjdoc 本身请读[维护者文档](https://github.com/lIlIIlIll/cjdoc/blob/main/docs/maintainer/README.md)，版本变化与升级说明见[发布记录](https://github.com/lIlIIlIll/cjdoc/blob/main/docs/release-notes.md)。

<details>
<summary>仓库流量与发行包下载统计</summary>

[完整统计仪表盘](https://github.com/lIlIIlIll/cjdoc/tree/metrics)（含克隆趋势、发行包下载、平台分布和版本排名）。下载次数不等于独立下载人数。

![最近 90 个已结束 UTC 日的克隆趋势](https://raw.githubusercontent.com/lIlIIlIll/cjdoc/metrics/clones.svg)

</details>

## 许可证

[MIT](https://github.com/lIlIIlIll/cjdoc/blob/main/LICENSE)。随工具分发的组件见[第三方声明](https://github.com/lIlIIlIll/cjdoc/blob/main/THIRD_PARTY_NOTICES.md)。
