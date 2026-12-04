# Quota Bar

原生 macOS 菜单栏额度面板（SwiftUI，LSUIElement 无 Dock 图标）。自动读取本机已有认证，不要求录入账号或密钥。

## 界面

菜单栏面板使用 macOS 原生弹出框和 Liquid Glass 控件。顶部的「汇总」合并各厂商的 Token 用量和活动，
也可以切换至 Codex、Kimi Code 或 DeepSeek 查看各自的额度、账户和用量。DeepSeek API 页展示钱包、
平台消费及其趋势，以及近 30 天的 API 请求量。刷新与设置位于厂商导航右侧，动效遵循系统「减少动态效果」设置。

Token 活动提供四种口径：每日（近 30 天逐日）、每周（近 12 个自然周）、
每月（近 12 个自然月）、累计（全历史点阵）。汇总中的周从周一开始，周/月均按自然周期统计，
累计使用各来源可取得的历史。

## 当前支持

* **Codex**：5 小时 / 周额度与重置时间、积分余额和可用重置卡；token 用量由本地会话日志（`~/.codex/sessions`）逐日精确统计
* **Kimi Code**：同时发现 `~/.kimi-code`（VS Code 扩展 / 新版客户端）和 `~/.kimi`（旧版 CLI），
  展示 5 小时 / 周 / 月额度、Extra Usage 余额；token 用量由本地会话日志（`~/.kimi-code/sessions`）逐日精确统计
* **DeepSeek**：**登录凭据直接取自 DeepSeek Harness（`~/.dsh/.credentials.yaml`）**，
  用户在 DSH 里登录后即可自动统计，本应用不再提供单独的登录入口，也不需要 API Key。
  展示余额（充值 / 赠送 / 累计消费）与逐日 token 用量、按模型拆分。
  token 用量由**两个来源合并**而成：平台接口只统计走本机 API Key 的调用，
  DSH 里走其它 provider（如 wb ai）的调用由本地会话日志（`~/.dsh/sessions/**/*.jsonl.zstd`）补齐。

> DeepSeek 的账户接口用 DSH 的自定义头 `x-dsh-auth-token` 认证——它的凭据不是 JWT，
> 用 `Authorization: Bearer` 会被拒（`code 40003`）。早期版本靠内嵌 WKWebView 登录并收割
> localStorage JWT，现已整套移除。

> 两个来源**同为平台计费口径、刻意不重叠**：`未命中输入 + 命中缓存输入 + 输出`
> （即平台侧的 PROMPT_CACHE_MISS + PROMPT_CACHE_HIT + RESPONSE）。
> 为避免同一批调用被算两次，DSH 侧只计入**非 `deepseek-official`** 的 provider；
> 无法判定 provider 的记录不计入。
>
> 注意 `cacheReadTokens`（命中缓存的输入）**必须计入**——它与 `inputTokens`（未命中输入）
> 互不重叠，都是真实消耗的 prompt token，平台同样计费。早期版本只算了后者，
> 导致 DSH 侧用量少算两三个数量级（实测某日 21 万 vs 实际 1.07 亿）。

> DSH 侧按**每条消息的时间戳**归日（而非会话开始日）：DSH 会话可跨天连续使用，
> 若按会话开始日归集，跨天会话的全部用量都会算到第一天，导致「今日用量」偏少甚至为 0。
> 会话正文是 zstd 压缩，应用内置了 zstd 官方单文件解压器（`Sources/CZstd`，仅解压），
> 用户无需安装 Homebrew 或任何外部组件；同一会话存在多代日志（v3/v4）时只取最新一版，避免重复计数。

厂商活动图采用**逐模型堆叠柱**：每个模型是柱中的一段，柱高即当日、当周、当月（或当小时）总量。
只显示有数据的模型，图例按用量降序；总用量不单独重复绘制，鼠标悬停时在气泡里给出总量与各模型明细。
累计口径使用全历史点阵，悬停可查看当天明细。模型来源：Codex 取会话日志 `turn_context.model`、
Kimi Code 取 `usage.record.model`、DeepSeek 取用量接口 `series[].model`。

> 采用堆叠柱而非多条曲线，可避免绝对多数模型的曲线与总量曲线重合，同时保留总量和各模型占比。

未检测到认证的厂商不会出现在面板中。后台每 5 分钟自动刷新，面板中可手动刷新。

账户卡片也可显示独立的 API 余额。Codex 使用进程环境或 Codex 登录文件中的 `OPENAI_API_KEY`。
Kimi 使用进程环境中的 `MOONSHOT_API_KEY`（中国站）；国际站密钥同时设置 `MOONSHOT_API_REGION=international`。
接口未提供余额时显示「未获取」。

## 下载

从 [Releases](https://github.com/Henry1027666/quota-bar/releases) 下载 zip，
解压后将 `QuotaBar.app` 拖入「应用程序」。首次运行如被 Gatekeeper 拦截，右键 → 打开。

## 自行构建

```bash
swift build
swift test
./run.sh    # 增量构建 release + 组装 .build/QuotaBar.app + 签名 + 启动（推荐）
```

发布新版本（打 tag、推送、创建 GitHub Release 并上传 zip）：

```bash
./release.sh <版本号>   # 例如 ./release.sh 0.2.0
```

前置要求：`xcode-select` 指向 Xcode（CommandLineTools 缺少 SwiftUIMacros 插件，无法编译 SwiftUI），
并已执行过 `sudo xcodebuild -license accept`。

> 注意：以 .app 启动时不继承 shell 环境变量（如 `CODEX_HOME`、`DSH_HOME`）。
> 各厂商认证均从本机配置文件发现；DeepSeek 依赖 DeepSeek Harness 的登录态，
> 请先在其应用内登录。

> 提示：macOS 可能把第三方菜单栏应用的图标默认收入控制中心隐藏区，
> 若启动后看不到图标，请在「控制中心 → 菜单栏」中把 QuotaBar 点亮。

所有认证仅在本机内存中用于请求对应厂商接口，不写入 Quota Bar 自有存储。
