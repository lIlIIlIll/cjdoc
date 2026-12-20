# cjdoc · Repository metrics

Last successful observation: 2026-12-20T12:37:44Z (UTC)

| Metric | Value |
| :--- | ---: |
| Clones — GitHub rolling 14 days | 2,914 |
| Unique cloners — GitHub rolling 14 days | 474 |
| Clones — sum of archived daily observations | 4,179 |
| Archived dates | 20 |
| Downloads — current stable release assets | 404 |
| Downloads — current prerelease assets | 244 |
| Downloads — all current public release assets | 648 |

## Clone activity

![Daily clone count and daily unique cloners over the last 90 days](clones.svg)

Archived dates: 2026-11-30 through 2026-12-19. The current UTC day is excluded from the daily archive.
Missing dates are not inferred. Unique cloners are deduplicated by GitHub within each reporting period, not across days. CI and other automation may be included.

| Completed UTC window | Observed clones | Coverage | Change vs prior window |
| :--- | ---: | ---: | ---: |
| 7 days | 1,345 | 7/7 | -14.3% |
| 30 days | 4,179 | 20/30 | n/a |
| 90 days | 4,179 | 20/90 | n/a |

Window totals cover observed dates only; comparison requires both windows to be complete and a nonzero prior total.

## Release downloads

![Observed current asset download counters over the last 90 days](downloads.svg)

Counts include only published releases and their current assets, not source archives or unique users. Deleting assets or releases can reduce the snapshot total.

### Distribution downloads (current assets)

| Metric | Downloads |
| :--- | ---: |
| Installable archives — total | 309 |
| Stable archives | 218 |
| Nightly archives | 80 |
| Other prerelease archives | 11 |
| Standalone executables (not included above) | 75 |
| Other assets (checksums and unrecognized files) | 264 |

![Current installable archive downloads by platform](platforms.svg)

| Platform | Archives | Standalone executables |
| :--- | ---: | ---: |
| linux-x64 | 225 | 25 |
| macos-arm64 | 40 | 21 |
| windows-x64 | 44 | 29 |

### Observed archive download increases

![Observed archive download increases between consecutive observation dates](download-increases.svg)

Intervals use observation times, not midnight boundaries. A missing day is not zero; multi-day intervals are retained in JSON but not plotted as daily values. New assets are counted only if created after the previous observation; deleted, reclassified or reset counters can cause undercounting.

Latest interval: 2026-12-19T12:32:03Z → 2026-12-20T12:37:44Z (UTC)

Stable: 3 · Nightly: 4 · Other prerelease: 0. New assets: 3; unmatched/reset: 0; removed: 0.

### Stable releases ranked by current archive downloads

![Top stable releases by installable archive downloads](versions.svg)

| Version | Archives | Standalone executables |
| :--- | ---: | ---: |
| <code>v0.7.8</code> | 124 | 6 |
| <code>v0.7.7</code> | 44 | 7 |
| <code>v0.7.9</code> | 18 | 10 |
| <code>v0.7.4</code> | 8 | 8 |
| <code>v0.7.3</code> | 8 | 13 |
| <code>v0.7.1</code> | 7 | 9 |
| <code>v0.7.6</code> | 6 | 7 |
| <code>v0.7.0</code> | 3 | 4 |

### Most recent published releases

| Release | Channel | Assets | All downloads | Archive downloads |
| :--- | :--- | ---: | ---: | ---: |
| <code>nightly-1.3.0-alpha.20261220001009-f8db7a2665a3567d37fec5e06833f7fb0225eb4b</code> | Nightly | 6 | 10 | 4 |
| <code>nightly-1.3.0-alpha.20261219001009-f8db7a2665a3567d37fec5e06833f7fb0225eb4b</code> | Nightly | 6 | 9 | 3 |
| <code>nightly-1.3.0-alpha.20261218001009-f8db7a2665a3567d37fec5e06833f7fb0225eb4b</code> | Nightly | 6 | 10 | 4 |
| <code>nightly-1.3.0-alpha.20261217001009-f8db7a2665a3567d37fec5e06833f7fb0225eb4b</code> | Nightly | 6 | 10 | 4 |
| <code>nightly-1.3.0-alpha.20261216001009-f8db7a2665a3567d37fec5e06833f7fb0225eb4b</code> | Nightly | 6 | 10 | 4 |
| <code>nightly-1.3.0-alpha.20261214001009-1719e29643df41c5eeac88d601e735d41b7af1c8</code> | Nightly | 6 | 14 | 5 |
| <code>nightly-1.3.0-alpha.20261213001009-1719e29643df41c5eeac88d601e735d41b7af1c8</code> | Nightly | 6 | 13 | 7 |
| <code>nightly-1.3.0-alpha.20261212001009-1719e29643df41c5eeac88d601e735d41b7af1c8</code> | Nightly | 6 | 10 | 4 |
| <code>nightly-1.3.0-alpha.20261211001009-1719e29643df41c5eeac88d601e735d41b7af1c8</code> | Nightly | 6 | 10 | 4 |
| <code>nightly-1.3.0-alpha.20261209001009-1719e29643df41c5eeac88d601e735d41b7af1c8</code> | Nightly | 6 | 10 | 4 |
| <code>nightly-1.3.0-alpha.20261208001013-1719e29643df41c5eeac88d601e735d41b7af1c8</code> | Nightly | 6 | 9 | 3 |
| <code>nightly-1.3.0-alpha.20261207001009-1719e29643df41c5eeac88d601e735d41b7af1c8</code> | Nightly | 6 | 14 | 5 |
| <code>nightly-1.3.0-alpha.20261206001009-1719e29643df41c5eeac88d601e735d41b7af1c8</code> | Nightly | 6 | 10 | 4 |
| <code>nightly-1.3.0-alpha.20261205001009-1719e29643df41c5eeac88d601e735d41b7af1c8</code> | Nightly | 6 | 12 | 5 |
| <code>nightly-1.3.0-alpha.20261203001009-1719e29643df41c5eeac88d601e735d41b7af1c8</code> | Nightly | 6 | 10 | 4 |

[Machine-readable archive and all release totals](metrics.json)
