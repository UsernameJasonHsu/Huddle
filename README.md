# Huddle

A personal "office" for GitLab work items, run by [Claude Code](https://claude.com/claude-code) on a
Windows machine. The main session is the Office Manager; it sends each work item assigned to you
through Intake, Builder, Tester, Security and Reviewer subagents, stops at gates for your decision,
and ends with a merge request. The documentation below is in Traditional Chinese, and so are the
notes and merge request texts the agents write.

> **先讀這一段。** 這是一個人自己用的工具整理出來的版本，不是產品。它會用**你自己的 GitLab 帳號**
> push 分支、開 merge request。所有會自動對外寫入的功能預設都是關閉的；打開之前請先讀懂
> `CLAUDE.md` 的規則 3、10、11、13，並且先在一個不重要的專案上試。使用後果自行負責。

## 它做什麼

一張指派給你的 GitLab issue 在辦公室裡的狀態：

```
NEW → BRIEFED → PLANNED →(G1)→ BUILDING → TESTING → SEC_REVIEW → REVIEW → READY →(G3)→ DELIVERED
```

| 關卡 | 什麼時候 | 誰決定 |
|---|---|---|
| G1 | 計畫寫好、開始寫程式之前 | 你 |
| G2 | agent 之間意見不同，或自動迭代超過上限 | 你 |
| G3 | 任何對外寫入（push、開 MR） | 每一次都由 Claude Code 問你；`scripts/gate-guard.ps1` 是把關的 hook |

主要的零件：

| 零件 | 位置 | 說明 |
|---|---|---|
| 辦公室核心 | `scripts/`、`tests/` | 狀態機、產線、關卡，全部是 PowerShell 腳本；agent 只能透過腳本改狀態 |
| 規則 | `CLAUDE.md` | Office Manager 遵守的規則，以及每個零件的說明 |
| 指令與角色 | `.claude/commands/`、`.claude/agents/` | `/triage`、`/huddle`、`/huddle-take`、`/huddle-build`、`/huddle-deliver` 等 |
| 議事部 | `claude-home/` | `/team` 與六個 `team-*` 角色，給你第二意見的唯讀 agent team |
| Autopilot | `config/autopilot.json` | 對列出的專案不問你就走完整條產線，每一步都有腳本檢查 |
| 每週維護 | `/huddle-maintain` | 測試、CI、文件的健康報告，可選擇讓開發者直接修改 |
| Obsidian 辦公室 | `obsidian/huddle-office/` | 把每個 agent 畫成角色的即時畫面，另有筆記與 canvas 的匯出 |
| Watchdog | `watchdog/` | 偵測 agent 卡住或重複，只觀察不干預 |

## 需求

- Windows 11、PowerShell 7（`pwsh`）
- git（含 Git Bash）
- [`glab`](https://gitlab.com/gitlab-org/cli)，已登入你的 GitLab
- Claude Code
- 選用：Pester 5 以上（跑測試）、Python 3.11 以上（watchdog）、Obsidian（辦公室畫面）、
  Teams Workflows 的 webhook（推播）、Jira 個人存取權杖（Jira 區塊）

## 開始使用

1. Clone 這個 repo，之後都在這個資料夾裡開 Claude Code。
2. 修改 `config/` 裡的設定。範例裡的 `gitlab.example.com`、`acme/SupportDesk`、`jason` 都是
   假名，請換成你自己的：
   - `config/work-items.json`：GitLab 主機、專案優先順序、哪些是你的個人專案。
   - `config/office.json`：`workspaceRoot`（worktree 和 clone 放哪裡）、登記的專案與它的 `repoPath`。
     `baseBranch` 和測試指令在第一次 G1 核准時由腳本寫入，不用手填。
3. 登入 GitLab：`glab auth login --hostname <你的主機>`。
4. 檢查還缺什麼：
   ```powershell
   pwsh -NoProfile -File scripts/setup-check.ps1
   ```
5. 在這個資料夾開 Claude Code。開場會列出指派給你的 work item；之後常用的指令：
   - `/triage`：重新整理排序後的清單。
   - `/huddle`：辦公室狀態與待裁決事項。
   - `/huddle-take <group/project#iid>`：接一張單，寫簡報和計畫，到 G1 停下來問你。
   - `/huddle-build`、`/huddle-deliver`：實作與審查，最後開 MR。

## 選用的部分（預設全部關閉）

每一項都要你自己打開。排程一律用對應的 `-Unregister` 移除。

| 功能 | 怎麼打開 |
|---|---|
| 新單偵測與 Teams 推播 | 設定環境變數 `SUPERVISOR_TEAMS_WEBHOOK_URL`，執行 `scripts/register-notify-task.ps1` |
| Jira 區塊 | 在 `config/work-items.json` 加上 `jiraHost`、`jiraTokenEnvVar`、`jiraJql`，權杖放在該環境變數 |
| 議事部（`/team`、`/huddle-council`、`/huddle-scout`） | `scripts/install-claude-home.ps1`，並在 `~/.claude/settings.json` 的 `env` 加上 `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1` 和 `CLAUDE_CODE_ENABLE_TODO_TOOLS=1` |
| Obsidian 辦公室 | 在 `config/office.json` 加上 `vaultPath`，執行 `scripts/install-obsidian-plugin.ps1`，再到 Obsidian 啟用外掛 |
| Watchdog | `scripts/register-watchdog-task.ps1` |
| 主管留言 | 修改 `config/boss-notes.json`，執行 `scripts/register-boss-notes-task.ps1` |
| Autopilot | 修改 `config/autopilot.json`（`enabled`、`projects`），在 session 裡 `/loop 10m /huddle-auto` |
| 每週維護報告 | `scripts/register-maintain-task.ps1 -Project <group/project>` |
| 維護修改（自動開 MR） | 修改 `config/maintain.json` 的 `fixProjects`，註冊時加 `-Fix` |
| 無人值守 | `scripts/register-office-auto-task.ps1`：有事才啟動 session |

密鑰只放在環境變數裡，不要寫進檔案或貼到對話中。

## 測試

```powershell
Invoke-Pester -Path tests
```

完整跑一次要幾十分鐘。`tests/Office.Tests.ps1` 有兩個測試會讀 `config/office.json`，你改了設定之後
它們可能會失敗，那是預期的。

## 已知的限制

- 只支援 Windows：排程用工作排程器，路徑是 Windows 的寫法。
- 只支援 GitLab（透過 `glab`）。
- 議事部在無人值守（`claude -p`）的 session 裡無法組成 agent team，會退回成 subagent。
- 範例和測試裡的專案名稱、帳號、主機都是假名。
- 完整的設計規格（`SPEC.md`）沒有放進這個 repo；`CLAUDE.md` 和程式註解裡的「SPEC §x.y」指的是它的章節。
- 辦公室畫面裡的兩位主管和「我」預設是素色的簡單人形。想換造型，把
  `obsidian/huddle-office/characters.example.js` 複製成 `characters.js` 再修改，然後重跑安裝腳本；請只用你自己
  畫的或有權使用的圖。兩位主管是虛構的角色，名字在 `obsidian/huddle-office/main.js` 的 `BOSS` 可以改。
- Builder 寫 issue 留言與 MR 描述時會載入 `gitlab-convention` 的 `gitlab-issue`、`gitlab-mr` 兩個 skill，
  那是使用者自己團隊的範本，這裡沒有附；沒有它時這兩個步驟會停下來問你。Reviewer 與 Security 也會用到
  `agent-skills` plugin 的技能。

## 授權

[Apache License 2.0](LICENSE)。你可以自由使用、修改和再散布，包含商業用途，條件是：

- 再散布時保留 `LICENSE` 和 `NOTICE` 兩個檔案，也就是註明來源是這個專案
  （<https://github.com/UsernameJasonHsu/Huddle>）。
- 修改過的檔案要註明有改動。

本專案不附任何擔保，使用後果自行負責。

## 第三方內容

- `.claude/skills/` 裡的四個技能來自 Superpowers（MIT），來源與授權全文在
  `.claude/skills/superpowers-vendored.md`。
- `obsidian/huddle-office/three.lib.js` 是 three.js（MIT）的一部分，授權聲明在檔案結尾。
- 重播頁面的繪圖規則借自 cathrynlavery/diagram-design（MIT）。
