# Quota Bar

[中文](README.md) | **English**

A native macOS menu bar quota monitor built with SwiftUI (`LSUIElement`, no Dock icon). Automatically discovers existing local credentials on your Mac — no accounts or API keys need to be entered manually — with one-click Chinese / English switching.

<table>
  <tr>
    <td align="center">
      <img src="docs/screenshots/summary-dark-en.png" width="380" alt="Summary Panel (Dark Mode)" /><br />
      <sub><b>Multi-Provider Summary (Dark · English)</b></sub>
    </td>
    <td align="center">
      <img src="docs/screenshots/provider-zcode-en.png" width="380" alt="Provider Quotas & Per-Model Stacked Activity" /><br />
      <sub><b>Quotas & Per-Model Activity (Dark · English)</b></sub>
    </td>
  </tr>
</table>

## Interface

The menu bar panel uses native macOS popovers and Liquid Glass controls. The top **Summary** tab aggregates token usage and activity across all detected providers, and you can switch to Codex, Kimi Code, or DeepSeek to inspect individual quotas, accounts, and usage. The DeepSeek API tab displays wallet balances, platform spending and trends, and API request volume over the last 30 days. Refresh and settings controls sit to the right of the provider tabs, and animations respect the system **Reduce Motion** preference.

Token activity supports four views: **Daily** (day-by-day over the last 30 days), **Weekly** (last 12 calendar weeks), **Monthly** (last 12 calendar months), and **All-Time** (full-history dot matrix). Weeks in Summary start on Monday, weekly/monthly totals follow calendar boundaries, and All-Time spans all available history per source.

## Currently Supported

* **Codex**: 5-hour / weekly quota windows and reset times, credit balance, and available reset cards; token usage is computed accurately day-by-day from local session logs (`~/.codex/sessions`).
* **Claude Code**: Auto-discovers local credentials (`CLAUDE_CODE_OAUTH_TOKEN`, `~/.claude/.credentials.json`, or macOS Keychain item `Claude Code-credentials`) to display 5-hour / weekly / per-model quotas and Extra Usage, paired with globally deduplicated local token statistics from `~/.claude/projects/**/*.jsonl`.
  > Tip: Works out of the box if you use the terminal **Claude Code CLI**. If you only use **Claude Desktop (Cowork)**, its login is encrypted inside Electron Safe Storage, so Quota Bar displays local token usage first — run `claude auth login` once in Terminal and refresh to unlock live 5h / weekly quota bars.
* **Gemini (Antigravity & Gemini CLI)**: Automatically merges local token usage and per-model breakdowns from Antigravity (`~/.gemini/antigravity/brain/*/.system_generated/logs/transcript.jsonl`) and Gemini CLI (`~/.gemini/tmp/*/chats/session-*.json`). When Google Cloud Code Assist (Standard / Enterprise) OAuth credentials exist (`~/.gemini/oauth_creds.json` or macOS Keychain `gemini-cli-oauth`), per-model quota bars and reset times are displayed as well.
  > Note: Google has discontinued individual `Sign in with Google` in Gemini CLI (directing individual users to Antigravity, while neither Antigravity nor Gemini API Keys expose a public quota API), so individual setups display exact local token statistics and per-model charts.
* **ZCode (Z.ai / BigModel GLM Coding Plan)**: Reads `~/.zcode/v2/provider_config.json` (or `ZAI_API_KEY` / `BIGMODEL_API_KEY`), automatically detects international (`api.z.ai`) vs. China mainland (`open.bigmodel.cn`) endpoints, and displays 5-hour / weekly / monthly MCP quotas plus 30-day daily & today's hourly per-model token usage.
* **Kimi Code**: Discovers both `~/.kimi-code` (VS Code extension / newer client) and `~/.kimi` (legacy CLI), showing 5-hour / weekly / monthly quotas and Extra Usage balance; token usage is computed accurately day-by-day from local session logs (`~/.kimi-code/sessions`).
* **DeepSeek**: **Credentials are read directly from DeepSeek Harness (`~/.dsh/.credentials.yaml`)** — once you sign in inside DSH, Quota Bar tracks usage automatically without a separate login flow or API key. Displays balances (top-up / bonus / cumulative spend), daily token usage, and per-model breakdown. Token usage is **merged from two complementary sources**: the platform API counts requests routed through local API keys, while calls routed through other providers in DSH (such as wb ai) are filled in from local session logs (`~/.dsh/sessions/**/*.jsonl.zstd`).

> DeepSeek's account endpoint authenticates with DSH's custom `x-dsh-auth-token` header — its token is not a JWT, and `Authorization: Bearer` is rejected (`code 40003`). An earlier embedded WKWebView login flow that harvested localStorage JWTs has been removed.

> Both sources use the **same platform billing definition and intentionally do not overlap**: `cache-miss input + cache-hit input + output` (matching `PROMPT_CACHE_MISS + PROMPT_CACHE_HIT + RESPONSE` on the platform side). To avoid double-counting, the DSH log side only counts **non-`deepseek-official`** providers; entries whose provider cannot be determined are excluded.
>
> Note that `cacheReadTokens` (cache-hit input) **must be counted** — it is disjoint from `inputTokens` (cache-miss input), represents real prompt tokens consumed, and is billed by the platform. Earlier versions only counted the latter, underreporting DSH usage by 2–3 orders of magnitude (e.g., 210K vs. 107M actual tokens on a test day).

> DSH usage is bucketed by **each message's timestamp** rather than session start date: DSH sessions can span multiple days, and bucketing by session start date would attribute the entire multi-day session to day one, causing "Today" to read too low or zero. Session logs are zstd-compressed and decompressed using the official single-file zstd decoder bundled in `Sources/CZstd` (decode-only), requiring neither Homebrew nor external dependencies. When multiple log generations (v3/v4) exist for the same session, only the latest version is read to prevent double-counting.

Per-provider activity charts use **per-model stacked bars**: each model is a segment in the bar, so bar height equals the total for that day, week, month (or hour). Only models with non-zero usage are shown, sorted by descending total in the legend; hovering displays both the total and per-model breakdown. All-Time uses a full-history dot matrix with per-day hover details. Model attribution sources: `turn_context.model` for Codex, `usage.record.model` for Kimi Code, and `series[].model` for DeepSeek.

> Stacked bars are used instead of multiple line curves so individual model lines do not overlap with the total curve, while still preserving both total volume and model share.

Providers without detected credentials are hidden from the panel. Data refreshes automatically every 5 minutes in the background and can also be refreshed manually in the panel.

Account cards can also display standalone API balances. Codex reads `OPENAI_API_KEY` from the process environment or Codex auth file. Kimi reads `MOONSHOT_API_KEY` (China endpoint) from the process environment; set `MOONSHOT_API_REGION=international` for international keys. Displays "Unavailable" when the endpoint does not provide a balance.

## Download

Download the zip archive from [Releases](https://github.com/Henry1027666/quota-bar/releases), extract it, and drag `QuotaBar.app` into **Applications**. If macOS Gatekeeper blocks the first launch, right-click → **Open**.

## Build from Source

```bash
swift build
swift test
./run.sh    # Incremental release build + assemble .build/QuotaBar.app + codesign + launch (recommended)
```

Create a new release (tag, push, create a GitHub Release, and upload the zip):

```bash
./release.sh <version>   # e.g. ./release.sh 0.2.0
```

Prerequisites: `xcode-select` must point to full Xcode (CommandLineTools lacks the `SwiftUIMacros` plugin and cannot compile SwiftUI), and `sudo xcodebuild -license accept` must have been run.

> Note: Launching as a `.app` bundle does not inherit shell environment variables (such as `CODEX_HOME` or `DSH_HOME`). Provider credentials are discovered from local configuration files; DeepSeek relies on DeepSeek Harness's login session, so please sign in inside DSH first.

> Tip: macOS may hide third-party menu bar app icons in Control Center by default. If you don't see the icon after launch, enable QuotaBar under **Control Center → Menu Bar**.

All credentials are kept strictly in local memory to call the respective provider APIs and are never written to Quota Bar's own storage.

## License

Copyright © 2026 Hengri Zhang and Runhai He.

This project is licensed under the [PolyForm Noncommercial License 1.0.0](LICENSE). Personal, educational, and other noncommercial use, modification, and distribution are permitted; **commercial use is prohibited**. The bundled third-party zstd decoder (`Sources/CZstd`) remains under its own license ([Sources/CZstd/LICENSE](Sources/CZstd/LICENSE)).

## Support

Quota Bar is free for personal and noncommercial use. If you find it helpful, consider giving the repo a **Star** or buying us a coffee (completely voluntary):

<table>
  <tr>
    <td align="center" valign="top" width="260">
      <img src="docs/sponsor/wechat-pay.jpg" width="180" alt="WeChat Pay" /><br />
      <sub><b>Hengri Zhang · WeChat Pay</b></sub>
    </td>
    <td align="center" valign="top" width="280">
      <img src="docs/sponsor/revolut.jpg" width="180" alt="Revolut @runhai" /><br />
      <sub><b>Runhai He · Revolut (<code>@runhai</code>)</b></sub><br /><br />
      <sub>
        <b>Bank Transfer (SEPA / IBAN)</b><br />
        Recipient: <code>Runhai He</code><br />
        IBAN: <code>LT183250009006188912</code><br />
        BIC: <code>REVOLT21</code>
      </sub>
    </td>
  </tr>
</table>
