# cjdoc：从仓颉源码生成 API 文档

> 一个用仓颉写的开源文档生成器。签名取自源码，参数说明、异常和示例写在注释里，一条命令生成可搜索、可离线阅读的 API 站点。

[github.com/lIlIIlIll/cjdoc](https://github.com/lIlIIlIll/cjdoc)　·　[在线体验](https://liliilill.github.io/cjdoc/)　·　MIT 许可证

## 它是什么

三方库的文档常常有两份：源码一份，文档站一份。改完代码忘了同步，读者看到的签名就是旧的。

cjdoc 把这两件事合成一件。声明从源码读，说明从 `/** ... */` 注释读，必要时再让编译器补一层类型信息，最后按包、类型、成员生成站点。

拿示例库 PocketKit 的 `TextCatalog` 举例。在「筛选成员」里敲入 `add`，22 个函数里只剩下两个 `add` 重载和一个 `addAll`。本文三张图都截自 v0.7.10 发布前的 PocketKit demo-v2 站点，部分标题与正式版不同。

![PocketKit 成员筛选：两个 add 重载分别接收整数和字符串，addAll 接收字符串数组](assets/article/catalog.webp)

整数重载的 `radix` 默认值是 `10`。想按十六进制传 `16`？展开签名就能看到库作者写的限制：只接受十进制，传别的值会抛 `IllegalArgumentException`，目录里不会多出一条记录。

## 核心功能

- **文档来自源码**　按包整理类、接口、结构体、枚举和函数，构造器、属性、方法都在索引里。泛型约束、命名参数、扩展成员照常列出；默认展示 `public` 和 `protected`，`--audience package` 或 `all` 可以扩大范围。
- **注释就是正文**　注释按 Markdown 渲染。用 `@param`、`@return`、`@throws` 写参数、返回值和异常，`@example` 写用法，`@note`、`@warning`、`@danger` 提醒读者注意。中英文在同一个注释里用 `[lang=en]` 配对。
- **行为说明单独列出**　v0.7.10 用 `@requires` 写调用前提，`@guarantees` 写结果保证。旧的 `@precondition` 和 `@postcondition` 只会留在正文里。还可以写不变量、开销、状态、并发责任、平台和兼容条件。比如上面的 `add`，`@throws` 说明抛什么异常，`@error` 说明失败后目录不变。
- **示例能编译，也能运行**　启用示例检查后，`{must-pass}` 要求编译通过，`{must-fail error="..."}` 要求编译失败且错误符合预期，`{run}` 编译后实际执行。写了 `output` 围栏，cjdoc 就会对比标准输出。每次运行限时 10 秒、限内存 2 GiB。
- **检索**　按 `Ctrl+K`（macOS 为 `⌘K`）或 `/` 打开搜索，可按名称、参数类型或返回类型查；同名重载能展开对照，点签名里的类型跳到相关声明。在 `cjdoc.toml` 里声明注释字段后，还能按「负责人」这类字段筛选。
- **能分享的地址**　包、类型、成员都有可读目录，例如 `packages/pocketkit/authoring/` 和 `pocketkit/TextCatalog/join/`；重载有选择页。旧的包地址、片段和 `symbols/` 链接仍然打得开。默认语言的声明地址不加语言前缀，包页保留语言目录。
- **教程与多语言**　项目介绍、包概述、入门指南可以和 API 参考放在同一个站点，用 `cjdoc-bind` 指向具体声明。作者提供中英文内容后，读者在当前页面切换。
- **检查与导出**　`check` 能找出漏写的参数说明、失效的引用，覆盖率低于设定门槛时可让 CI 失败。`generate` 可选六种格式：HTML、Markdown、JSON、API 快照、覆盖率报告、符号索引。

## 快速上手

在当前终端加载仓颉 STS 1.2.1 SDK。按[安装说明](getting-started/install.md)下载并校验 [cjdoc v0.7.10 正式版](https://github.com/lIlIIlIll/cjdoc/releases/tag/v0.7.10)的 `.tar.gz` 或 `.zip` 归档。解压后把 `cjdoc` 和 `chir-worker-main` 放在同一目录，将该目录加入 `PATH`。运行 `cjdoc --version` 应看到 `cjdoc 0.7.10`。

在 `cjpm.toml` 所在目录执行：

```bash
cjdoc generate --project . --format html
```

默认站点入口是 `target/doc/html/index.html`，双击就能打开，不需要本地服务器。没配置 `[output].formats` 时，省略 `--format html` 只会生成 JSON。

接着往已有包的源码文件里加一个函数：

~~~cangjie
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

运行 `cjdoc serve --project . --port 8080`。等终端提示 `serve: generated html`，在浏览器里打开它打印的预览地址，按 `Ctrl+K` 搜 `greet`。之后每次保存注释或源码，等终端提示重建完成，手动刷新页面就能看到改动。

**示例不只是摆设。** 下面的[示例检查](how-to/check-examples.md)会编译并运行注释里的代码，只在可信项目中开启。请在 Linux 或 Windows 上试，运行环境要能为示例进程施加内存限制。macOS 无法建立该限制，cjdoc 会报 `CJDOC3074` 并拒绝运行示例，仍可正常生成网页。

按 `Ctrl+C` 停掉预览。把函数体里的 `Hello` 改成 `Hi`，注释先不动，执行：

```bash
cjdoc check --project . --check-examples
```

cjdoc 会报 `CJDOC3072`：第一行预期是 `Hello, Cangjie!`，实际输出是 `Hi, Cangjie!`。把 `Hi` 改回 `Hello` 再检查。这个示例就能通过，项目没有其他错误时命令以 `0` 退出。

## 示例画廊

v0.7.10 已支持可读地址、弃用标注与「改用」链接，示例代码和预期输出也能放在同一个框里，分别复制。

**全站搜索**

按 `Ctrl+K` 搜索 `TextCatalog.add`，函数本身和用到它的入门指南会一起命中。只想看函数，可以按类别和包筛：

![搜索结果中的函数签名、摘要、入门指南和筛选项](assets/article/search.webp)

**读调用示例**

往空目录里加一个空字符串，算不算一条记录？`add(String)` 的第二个用例给了答案：预期输出 `count: 1`、`bytes: 0`，记录多了一条，内容长度是零。图中的「后置条件」在 v0.7.10 里叫「结果保证」。

![add(String) 的参数、调用后的状态、示例代码和预期输出](assets/article/add-example.webp)

包表、侧栏和搜索都会标记已弃用的接口。作者写了 `@replacement`，且 cjdoc 能确认替代 API 时，详情页就有「改用」链接。PocketKit 的 [`requireFirstText`](https://liliilill.github.io/cjdoc/examples/demo-v2/html/zh-CN/pocketkit/authoring/requireFirstText/) 就是一个例子：它列出两种异常，并指向 `TextCatalog.first`。

## 发布小贴士

发布前先用上面的生成命令重跑一次，别把改了 `greet` 之前的旧页面打包出去。

生成的整个 `html` 目录可以直接打包发给同事：解压打开就能阅读和搜索，电脑上不需要装仓颉 SDK。要公开，就把目录内容上传到 GitHub Pages 这类静态托管平台。Windows 上有一个已知限制：站点引用的本地图片暂时不会被读入，会报 `CJDOC4026`，Markdown 的替代文本仍保留。

常用格式可以写进项目的 `cjdoc.toml`。要发布多个版本，用 `cjdoc versions compose` 把各版站点合成一个带版本选择器的站点；想让编辑器或编程助手查阅指定版本的文档，`cjdoc query` 和本地 `cjdoc mcp` 读的是同一份冻结快照，不会重新扫描源码。

**如果你用的是 main 分支**，还可以在类型页查看已知实现者和子类型，或用 `--site-base-url` 生成站点地图。这些功能不在 v0.7.10 中。想试用，请[从源码构建](getting-started/install.md#从源码构建)，用新的输出目录从项目源码重新生成文档，别直接覆盖旧站。详见[发布记录](release-notes.md)。

## 学习资源

- [用户手册](README.md)：按「安装、教程、操作指南、参考」组织，从安装走到发布。
- [从空目录生成第一个站点](tutorials/first-site.md)：创建静态库，生成并检查 `greet` 的文档。
- [文档注释参考](reference/doc-comments.md)：标签、属性、示例指令、分组和多语言写法。
- [PocketKit 注释指南](../examples/pocketkit/demo-v2/docs/doc-comments.md)：按任务示例对照源码与生成页面。

仓库里还带有 [cjdoc-api-comments](../skills/cjdoc-api-comments/)，可以复制到项目的 `.agents/skills/` 或 `.claude/skills/`，让编程助手照着真实 API 补注释并核对详情页。

## 写在最后

如果你正在维护一个仓颉三方库，不妨先用 cjdoc 生成一份文档，从使用者的角度翻一遍。哪个函数光看名字就会用，哪两个重载最容易弄混，哪里还缺一段能直接复制的代码——对着文档找这些问题，比对着源码容易得多。

欢迎带着自己的项目来试，也欢迎到 [GitHub](https://github.com/lIlIIlIll/cjdoc) 反馈问题、参与开发。
