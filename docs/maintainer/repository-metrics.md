# 仓库流量与下载统计

`Repository metrics` 是独立的 GitHub Actions 工作流，每天 06:23 UTC 采集一次，也可以手动运行。它不调用 SDK、构建或发布流程，不执行 git clone，不修改现有 Pages 站点或 main 分支。采集成功后，将 JSON、Markdown 仪表盘及 SVG 图表通过 Git 数据 API 原子写入独立的 `metrics` 分支；首次运行创建无父提交的分支。失败不覆盖历史。

## 启用（维护者操作）

**注意：cjdoc 是公开仓库。启用后，原本仅有仓库写权限的用户能查看的克隆统计将公开到 metrics 分支。** 不需要公开这些数字时，不要启用。

1. 在 [Fine-grained personal access tokens](https://github.com/settings/personal-access-tokens/new) 创建仅授权 `lIlIIlIll/cjdoc` 的令牌，Repository permissions 中只授予 `Administration: Read-only`（Metadata 为自动权限），选择合适有效期。
2. 在 [Actions secrets](https://github.com/lIlIIlIll/cjdoc/settings/secrets/actions) 新建 repository secret `CJDOC_TRAFFIC_TOKEN`，填入令牌。不要将令牌提交到代码。
3. 在 [Actions variables](https://github.com/lIlIIlIll/cjdoc/settings/variables/actions) 创建 repository variable `CJDOC_METRICS_PUBLIC`，值为 `true`，显式授权公开统计。
4. 合并工作流后，从 [Actions → Repository metrics](https://github.com/lIlIIlIll/cjdoc/actions/workflows/repository-metrics.yml) 在 main 分支手动运行一次，检查执行结果。
5. 首次成功后打开 [仓库统计仪表盘](https://github.com/lIlIIlIll/cjdoc/tree/metrics)，也可直接读取 [metrics.json](https://github.com/lIlIIlIll/cjdoc/blob/metrics/metrics.json)。

读取 traffic 的 PAT 仅出现在读取克隆数据的步骤；写入采用 Actions 自带的 `GITHUB_TOKEN`（`contents: write`），不要求 PAT 有代码写权限。PR 测试不访问令牌、不发布统计。仓库策略须允许 Actions 写入 metrics 分支。轮换或过期时更新 secret；不要关闭工作流失败提醒。将公开变量置为非 true 可停止未来采集，但不会撤回已公开的历史。

## 指标含义

- 克隆：归档 API 提供的已结束 UTC 日，以日期为键覆盖更新重叠窗口；不累加重复采样。保留 API 原始 14 天总次数和独立克隆者数。当天数据不进入日档案，未返回的日期不推断为零。间隔超过 14 天可能造成永久缺口。
- 独立克隆者：仅代表 GitHub 对指定窗口的去重结果。不能把每日 uniques 相加视为长期独立用户数，不能排除 CI 或机器人。
- Release：分页读取全部 Release 列表，汇总已发布 Release 返回的 Asset download_count；稳定版本与 prerelease（含 nightly）分开，忽略 draft。每日保存一次当前累计计数快照，不将其相加或当作当日下载次数。删除 Release 或替换 Asset 可能造成快照下降；自动生成的源码 ZIP/TAR 不在统计范围内。
- 发行包：仅匹配 cjdoc 发布命名约定 `cjdoc-<version>-<platform>`（Linux x64/macOS ARM64 为 `.tar.gz`、Windows x64 为 `.zip`）。无扩展名的 Linux/macOS 独立可执行文件及 Windows `.exe` 单列；SHA-256、签名、其他未识别附件归入 Other，不计入发行包下载。按平台统计全部当前公开发行包；稳定版按发行包下载次数排名。Nightly 是标签以 `nightly-` 开头的 prerelease，其余 prerelease 单列。上述均为下载事件，不是独立用户、安装数或活跃用户数。
- 发行包增量：按 asset ID 比较前后两次观测，同一 ID、平台和渠道的非下降计数取差值；仅在创建时间晚于前次并不晚于本次观测时计入新资产的全部计数。无法定位基线、新旧分类变化、计数下降以及已删除的资产不猜测下载量，仪表盘列出相应资产数量，此增量可能低估实际下载。观测日期之间有缺口时，保留完整间隔及起止时间，不将多日增量伪装成每日下载；同一 UTC 日重新运行更新区间，仍使用前一观测日期的最后基线。时间是采集观测时间而非精确下载发生时间，GitHub API 分页也不是原子快照。
- 趋势：保留最近 90 个 UTC 日图表，缺失日期保留断点，原始归档不截断；克隆另显示最近 7/30/90 个已结束 UTC 日的观测总量、覆盖天数，且仅在两个完整连续窗口均有覆盖并且前期非零时显示环比。日档案累计克隆次数只覆盖已有观测日，不代表项目创建以来的真实总量。

## Schema 2 与历史兼容

现有 `metrics.json` 的 schema 1 会在下一次成功采集时自动升级为 2，保留 `clones`、`release_history` 及原字段含义。新字段 `archive_history` 保存按渠道分类的当前发行包计数，`download_intervals` 保存按观测日期索引的增量、起止时间及计数异常覆盖信息；`archive_observation` 与 `archive_baseline` 保留最新及前一观测日期的发行包 ID/计数，用于重算同日间隔。旧数据只有附件汇总，无法恢复此前的分类和每个 asset 的计数，不回填假历史；升级后第二个不同 UTC 观测日期才可计算增量。`releases` 仍保留每个当前公开 Release 的原有汇总，另增加分类和 asset 明细。

仪表盘保留 `clones.svg`、`downloads.svg`，增加 `download-increases.svg`（连续观测日期的发行包增量）、`platforms.svg`（当前发行包平台分布）、`versions.svg`（当前稳定发行版排名）。

GitHub schedule 可能延迟或跳过；公开仓库长期不活跃时也可能被自动禁用。检查仪表盘的最后成功时间，必要时手动运行。API 错误、读取历史错误或非快进写入冲突会使任务失败，下一次成功采集可恢复尚在 14 天窗口内的数据。

## 测试

```bash
python -m unittest scripts.test_repository_metrics
```

不依赖仓颉 SDK 或第三方 Python 包。测试覆盖窗口合并、当日排除、历史缺口、Release 快照与分类、schema 1 升级、重复采集、资产新增/删除/计数下降/重新分类、跨日间隔、图表和首次创建及非强制更新。

官方接口：[repository traffic](https://docs.github.com/en/rest/metrics/traffic)、[releases](https://docs.github.com/en/rest/releases/releases)。
