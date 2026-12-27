# 发布日文和繁体中文文档

在已有的 cjpm 库项目中，可以给同一个 API 和指南提供 `ja` 与 `zh-TW` 两套正文。两套站点的菜单和搜索框都使用英文，cjdoc 不会翻译作者正文。

## 1. 登记语言和指南

在项目根目录的 `cjdoc.toml` 中配置默认语言和两份指南。已有 `[i18n]` 表时修改原表。两份指南使用相同的 `id` 和相对地址，分别指定文件和语言。

```toml
[i18n]
default-language = "ja"
languages = ["ja", "zh-TW"]

[[docs.pages]]
id = "start"
language = "ja"
source = "docs/start-ja.md"
route = "concepts/guides/start.html"

[[docs.pages]]
id = "start"
language = "zh-TW"
source = "docs/start-tw.md"
route = "concepts/guides/start.html"
```

新建 `docs/start-ja.md` 和 `docs/start-tw.md`，分别写入日文与繁体中文指南。其他语言也使用 BCP 47 标签，如 `fr`、`de`、`zh-Hant-TW`。每次最多发布两种语言；标签用连字符，不要写成 `zh_TW`。

## 2. 给同一个声明写两种语言

在已有的 `.cj` 源文件中加入以下函数。未标语言的文字属于 `ja`，带 `[lang=zh-TW]` 的文字属于繁体中文版。这里特意只写日文返回值说明，以便观察缺译时的行为。

```cangjie
/**
 * 整数を二倍にする。
 * @summary[lang=zh-TW] 將整數乘以二。
 * @param value 入力値。
 * @param[lang=zh-TW] value 輸入值。
 * @return 入力値の二倍。
 */
public func twice(value: Int64): Int64 { value * 2 }
```

## 3. 生成并核对正文

在项目根目录生成 HTML 和翻译覆盖报告：

```bash
cjdoc generate --project . --format html --format coverage --all-languages
```

打开 `target/doc/html/ja/index.html`，进入 `twice` 后切换到 `zh-TW`。摘要和参数应显示繁体中文，返回值下应显示 `Translation missing. Original text: ja` 和日文原文。`target/doc/coverage/translations.json` 中该项是 `fallback`。补上 `@return[lang=zh-TW] 輸入值的兩倍。` 后重新生成，这一项会变成 `complete`，页面仍会提示界面使用英文。

从 `target/doc/html/zh-TW/concepts/guides/start.html` 切回 `ja`，应打开对应的日文指南。需要切换后停在同一小节时，见[按章节配对指南](../tutorials/publish-languages.md)。
