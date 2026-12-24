# 见微 · JianWei

> **源码公开，仅供个人非商业使用。** 允许自行编译、使用和修改。禁止商用，未经授权不得对外分发。详见[个人非商业使用许可协议](LICENSE)。

> Source available for personal, non-commercial use only. Commercial use is prohibited. See [LICENSE](LICENSE).

一款用于查看本机 Codex 用量的 macOS 菜单栏应用。点击山形图标，查看今日 Token、活跃时长、API 等价金额和最近四个主会话。

## 安装与运行

需要 Apple Silicon Mac、macOS 14 或更新版本及支持 Swift 的 Xcode 命令行工具。在仓库根目录运行以下命令。

```sh
zsh build.sh
open Release/见微.app
```

构建脚本会先运行合成测试，再生成本地临时签名的应用。右键菜单栏图标可以设置人民币换算汇率或退出。

## 如何理解统计结果

- 输入包含缓存读取，输出包含推理。合计按用量增量计算，分支回放和子任务按可验证的归属去重。
- 活跃时间按并行任务区间合并，累计时间为各主会话活跃时间之和。可读取睡眠历史时扣除系统睡眠，遇到缺失事件时会使用估算。
- 费用按内置模型标准费率折算，仅用于比较。价格快照与适用范围见应用内金额说明和 Core.swift。缺少单价或请求边界的部分不推算收费。
- 剩余活跃时间根据本地额度快照和近期消耗速度试算。样本超过 15 分钟未更新时，保留同周期上次有效试算，变暗并标注“历史估算 · N 分钟前更新”；超过重置点不沿用旧试算，新样本到达后自动恢复。读取失败与快照过期分开提示。重置倒计时使用自然时间。其他设备产生的用量可能影响估算。

## 本地数据

应用读取 CODEX_HOME（默认 ~/.codex）下的 sessions、archived_sessions 和 session_index.jsonl。会话标题在面板打开时按需读取。应用使用系统电源日志计算睡眠区间，统计索引保存在当前用户的 Application Support 目录。无需 API 密钥。请勿在反馈中上传原始日志、凭证、缓存或含私人会话的截图。

## 开发与测试

日常开发使用 dev，稳定版本使用 main。提交前运行以下检查。生成的应用与测试文件位于 Release，不进入版本库。

```sh
zsh build.sh test
zsh build.sh layout
zsh build.sh savings-layout
zsh build.sh watch --burst
zsh build.sh watch --latency
```

`watch --latency` 静默追加 40 次并分别统计收起（5 秒轮询）与面板可见（2 秒轮询）时，追加完成到 Store 发布新 report 的时延；不含窗口合成与像素上屏。

开发、代码审核与验收均由 **lai** 负责。

## 参考项目与许可

新功能和已有功能的修改均先核对成熟项目的行为、版本和许可。以下是设计对照，不是打包依赖；本次没有引入上游源码或素材。第三方权利不受见微的个人非商业许可替代。后续引入代码须另行核实授权并履行版权、许可及通知义务。

| 上游快照 | 许可 | 对照范围与差异 |
|---|---|---|
| [UsageBar](https://github.com/kubilayege/UsageBar/blob/8dded0317/README.md#work-log) | 该快照未核实明确授权 | 仅参考公开产品说明中的并行去重和父子归属，不复制代码、界面或文案。见微优先取任务边界。 |
| [AgentsView](https://github.com/kenn-io/agentsview/blob/2bdc8c459/internal/parser/codex.go#L119) | MIT | 分叉前缀可能重放父历史；`codexRevertPage`/`codexRevertPageThreadID` 从 `<thread>_<rollout>` 识别回退页归属，`codexForkBaseInherited` 区分继承前缀与自有前缀。见微还核验分页序号、原始字节边界和累计基线。 |
| [Agent Speed](https://github.com/zoefix/agent-speed/blob/7c3a6373a/macos/Sources/AgentSpeedCore/Parsing/CodexParser.swift#L153) | MIT | 累计差分、零增量与回退检查；额度更新与新增用量分开。 |
| [Token Monitor](https://github.com/Javis603/token-monitor/blob/0e494c3c2/src/shared/providers/codex/sessionActivity.js#L114) | MIT | 文件发现缓存及失效；见微另有按偏移追加读取与主动补查。 |
| [CodexScope 入库](https://github.com/poer2023/CodexScope/blob/dea9cdcfd97573038feca75899259ce6a67265e8/src-tauri/src/store.rs#L355) · [统计](https://github.com/poer2023/CodexScope/blob/dea9cdcfd97573038feca75899259ce6a67265e8/src-tauri/src/parser.rs#L216) | MIT | 对照轮次上下文、文件偏移、事件去重、按日及思考强度汇总。 |
| [CodexBar 说明](https://github.com/steipete/CodexBar/blob/d96dcb15f2c1e7cd74e508ab29ea0f316af3bf68/README.md) · [历史配速](https://github.com/steipete/CodexBar/blob/d96dcb15f2c1e7cd74e508ab29ea0f316af3bf68/Sources/CodexBar/HistoricalUsagePace.swift) | MIT | 过期或错误数据可令图标变淡并显示事件标记；配额消耗曲线标注采集时间，历史配速在完整历史周不足时不输出风险值。见微仅保留同周期上次有效试算，变暗并标注历史估算与相对更新时间，重置后不沿用，样本不足时不编造估计。 |
| [Codex Usage Bar 说明](https://github.com/wutop1an/codex-usage-bar/blob/16f4ce075ce37465c9325887f92c46ab730141ca/README.en.md) | MIT | 过期数值灰显并加标记，没有账号数据时显示不可用状态而不是编造百分比。见微以变暗数字、中文“历史估算 · N 分钟前更新”和“上次记录”区分当前与历史，读取异常单独提示。 |

消耗详情对照说明：CodexScope 维护文件级模型和强度状态，用单次用量取数、以会话和累计总量构造事件标识。见微按轮次标识关联上下文，不把文件中最近一次强度直接套到其他轮次。按既有累计差分和分叉证明确认新增，单次用量与差分相符才按请求计价。按模型或强度汇总同一批事件，未知单列，缓存和推理均为子集。分组活跃时间可重叠，不能相加。仅统计已索引范围，不代表完整归档。

额度过期与读取异常：同一额度池、周期和重置点的样本中，最新样本距当前超过 15 分钟（严格大于 900 秒）即视为过期；只要此前满足最少 3 个时间点、30 分钟活跃和 2 个百分点消耗，就保留当时算出的剩余活跃时长和速率，变暗显示为“历史估算 · N 分钟前更新”，不显示大号“快照已过期”标题。样本窗口和试算所用的活跃区间（含睡眠扣除）都以最新样本时刻为锚点，从固定回看范围采集，不再被随当前时钟滑动的 24 小时窗口裁掉，因此同周期内即使距样本超过 24 小时仍保留样本时刻的估算；到达重置点后不再沿用旧试算，下一个周期也不会继承上一周期的估计，新样本到达并满足条件后自动恢复为当前试算。读取状态与快照新旧分开：目录不可读、索引不可用或部分文件不可读时显示对应读取错误并暂停额度试算，不把读取失败伪装成历史估算；读取恢复后按新快照自动恢复。面板保持打开且没有新写入时，静默轮询只推进检查时刻（`checked`），不改写报告的基准时刻（`report.now`）；历史估算的相对更新时间与重置倒计时据此推进，新写入到来时才重新计算报告。以上仅对照上游产品说明与实现思路，见微未复制其代码或文案。

回退页与分页父链：Codex 回退后会把同一逻辑会话拆成 `<thread>_<rollout>.jsonl` 等多个分页，后页的 `history_base` 指向此前页的序号与字节边界并回退可见上下文，但不代表已消耗调用退费。见微参考 AgentsView 按文件名前段线程 UUID 与 `history_base` 续接关系识别回退页归属的思路，但合并前还要求同会话分页形成唯一线性链、序号与字节边界吻合，且最早一页的前缀能由同会话压缩归档证明；合并时保留各页去重后的全部计量事件，不按切点丢弃被回退尾部已产生的用量，只有同事件重复或累计零增量不重复计费。新页从较早基线重启时按经过验证的页切点（`history_base` 序号与字节边界；同线程切点先在该页之前的已验证分页中直接取 `ordinal < end` 的最后一条有效累计，缺少时才回退同会话前缀或压缩根证明）重建新页基线，字节边界比较严格要求切点起点大于前页起点并做溢出保护；不沿用被回退尾部的累计值，也不按时间戳拼接。首笔增量相对该切点基线计算，正差按 confirmed 计入、零差记零增量、负差按 rollback 拒绝且不扣减，切点证明缺失或无效时不确认并保留缺口，不猜算，也不静默扣除。合并分页时页序号（`pageIndex`）与事件下标（`eventIndex`）分开使用，页切点记录只按事件下标定位。证据缺失或边界冲突时不合并。

## 智能节流与节省量统计

点击主面板的叶子或右键菜单栏图标，选择「节省量统计」。支持今日、近 7 天、近 30 天和累计。**默认关闭**。确认开启后，见微在用户级 `hooks.json` 追加一个 Bash PreToolUse 规则。它影响该 Codex 主目录的所有项目。请在 Codex 中审核并信任规则，再新开会话。界面的「已配置」只说明本地配置已写入，不代表 Codex 已信任或运行过规则。

接入方式参考 [RTK Codex Hook](https://github.com/rtk-ai/rtk/tree/v1.4.0/hooks/codex)，统计维度参考 [RTK Gain](https://github.com/rtk-ai/rtk/blob/v1.4.0/src/analytics/gain.rs)，未捆绑或安装 RTK。按 [Codex Hooks 协议](https://developers.openai.com/codex/hooks/)对匹配的单条命令返回 `allow` 和 `updatedInput`。见微通过本机 PATH 启动对应可执行文件一次，不解析自定义 shell 函数或别名。若依赖这类功能，请保持关闭。

| 命令示例 | 可能精简的内容 |
| --- | --- |
| `git status` | 普通仓库根目录下缩写状态，省略部分英文操作提示。保留分区和分支信息，遇到合并、变基等状态跳过 |
| `git diff --stat`、`git diff --cached --stat`、`git diff --staged --stat` | 文件统计的对齐空格，保留文件、行数与增删图 |
| `ls -la`、`ls -lh src` | 长列表中一致的属主和组只显示一次。仅接受一个可选的简单路径 |
| `pytest -v`、`python3 -m pytest -vv` | 去除通过行的进度列，保留测试名和通过标识 |
| `python3 -m unittest -v`、`python -m unittest discover -v` | 合并重复的通过用例名，保留完整限定名 |
| `swift test`、`go test -v ./...` | 合并可配对的开始、通过行，保留耗时和诊断 |

精确范围见 [Savings.swift](Savings.swift)。复合命令、管道、重定向、源码差异和未列入的参数不改写。交互终端跳过精简。普通命令合并标准输出与错误流，最多缓冲 256 KiB 或 5 秒。超限时转为原样输出。非零退出、二进制、含 ANSI 控制码等情况不精简。Codex 仍可能按自身限制截断内容。如需查看原始输出，可关闭后重新运行。

**统计口径**　只对确实精简并成功记账的输出按本地日期和命令类别汇总。字节数实测，Token 由轻量词法规则和典型输出估算。百分比按总量加权。未计入会话历史、缓存、推理、命令包装和额外轮次，不能折算账单、额度或整场任务的节省比例。窗口可见时约 5 秒刷新一次。仅在本机 `~/Library/Application Support/local.qike.skyline/Savings/days.json` 保存汇总，不保存路径、命令正文或输出内容。执行环境不可写或使用不同 HOME 时，面板可能缺少该次数据。

**关闭与恢复**　正常关闭或退出会移除见微规则。若配置未被他人改动，原样恢复文件内容和 POSIX 权限。若中途有编辑，只移除可确认的见微规则，避免并行编辑配置。强制退出释放运行锁，新命令不再改写，下次正常启动尝试清理。卸载前请关闭并确认恢复。若提示待恢复，先退出其他见微实例，检查同目录的 `.jianwei-hook-backup` 与 `hooks.json`，再重试。备份含原配置，请勿上传。见微不修改 `config.toml`，不清除 Codex 自行保存的信任记录。
