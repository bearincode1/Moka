# Moka

A lightweight, native macOS IDE for PHP (Laravel and Symfony), JavaScript, HTML and Python, built as an in-house
replacement for PhpStorm. Written in Swift/AppKit. No JVM, no Electron.

## Install

```sh
scripts/build-app.sh            # builds dist/Moka.app and dist/moka
scripts/build-app.sh --install  # also copies to /Applications and installs the `moka` command
```

Then open a project with `moka ~/code/my-project`, by dragging a folder onto the welcome screen, or from **File › Open…**.

Optional tools that turn on more intelligence (Moka shows what's missing in **Settings › Language Servers**):

| Tool | For | Install |
|---|---|---|
| Intelephense (default) | PHP completion, navigation, diagnostics | `npm i -g intelephense` |
| Phpactor (alternative) | PHP, fully open source | `composer global require phpactor/phpactor` |
| php | `php -l` syntax checks with no server | `brew install php` |
| ripgrep | fast Find in Project | `brew install ripgrep` |
| Pyright | Python | `npm i -g pyright` |
| typescript-language-server | JS/TS | `npm i -g typescript typescript-language-server` |

## Looks and feels like PhpStorm (New UI)

- **Window:** main toolbar (project widget, branch/worktree widget, run configuration with ▶ Run, 🐞 Debug and ■ Stop,
  Search, Settings), tool window stripes on both edges, and docked tool windows with PhpStorm's layout:
  - Left: Project ⌘1, Commit ⌘0, Pull Requests. Structure ⌘7 expands or collapses below the Project file list.
  - Bottom: Terminal ⌥F12, Run ⌘4, Debug ⌘5, Problems ⌘6, Find ⌘3.
  - Right: Agents ⌘9, Database ⌘8, Containers ⌃⌥K (Kubernetes & Docker plugin).
  - ⇧⌘F12 hides all tool windows.
- **Status bar:** breadcrumbs on the left; position, line separator, encoding, indentation and language on the right.
- **Colours:** six built-in themes for both the chrome and the editor (see Themes below).
- **Font:** JetBrains Mono, bundled (OFL).

## Themes (Settings › Appearance)

- **Light and dark:** *Appearance* picks Sync with macOS, Light or Dark. *Light theme* and *Dark theme* choose the theme
  used in each; each list shows only themes made for that appearance.
- **Built-in themes:** Dark Roast and Light Roast (below), Tundra (a cool slate dark theme), Terracotta (a warm clay
  light theme), and Moka Glass Dark / Light (the PhpStorm New UI colours on rounded panels over a translucent window;
  the default pair). Built-ins are read-only: **Duplicate** or **Edit…** makes your own copy.
- **Loading indicator:** in every theme, a coffee drawing replaces the macOS spinner and changes with its size: a cup
  filling from a thin stream in rows and the status bar, the pot heating at medium sizes, and the pot pouring on long waits such as a diff
  loading in Code Review. It stays still when macOS **Reduce Motion** is on.
- **Roast themes:** Light Roast and Dark Roast, a warm vintage pair with a painted rainbow-arc backdrop, enamel icons, Fraunces headings, and coffee wording on the Agents screen.
- **Import…** takes a VS Code theme (`.json`, comments and trailing commas allowed) or a Moka theme file. VS Code colours
  are mapped to Moka's; token colours that would be hard to read are adjusted, and the summary says what changed.
- **Edit…** opens the colour editor: Chrome, Editor and Syntax colour wells with a live preview (PHP highlighted by
  Moka's real lexer). Changes save after a short pause and apply to open windows at once. Warnings flag hard-to-read
  token colours and a window backdrop too close to the panels. **Reset to original** restores a duplicated built-in.
- **Where files live:** `~/Library/Application Support/Moka/themes/<id>.json`, one file per theme (**Reveal in Finder**).
  Files dropped there load without a restart; a file named like a built-in replaces it. Deleting the theme in use
  switches that appearance back to Moka Light / Dark.
- **Islands layout:** tool windows and the editor as rounded, separated surfaces over a window backdrop (like JetBrains
  Islands). Theme default / On / Off, with corner radius (0–24 pt) and gap (0–12 pt) sliders.
- **Transparency:** a background material (Sidebar, Under window, Header, Popover) lets the desktop show through the
  chrome; *Chrome opacity* and *Editor opacity* run from 50% to 100%. The editor stays opaque unless you lower it, and
  Moka warns below 85%. Applies to project windows.

## Projects and worktrees

- One window per project, with a welcome screen of recent projects. Each project restores its open tabs, cursor
  positions, expanded folders, panel sizes and terminals.
- If the project is a git repository, **all of its worktrees live in the same window**. Switch from the branch button in the
  title bar, from the status bar, or with **⌃⌘T**. Each worktree keeps its own tabs, terminals and language-server state.
  Terminals keep running in the background, so an AI agent (Claude Code, Codex) keeps working in one worktree while you edit another.
- **New Worktree… (⌃⌘N)** creates the branch and folder (default `<repo>.worktrees/<branch>`), copies untracked files
  such as `.env`, and runs your setup command (for example `composer install`) in the new worktree's terminal.
- The PHP symbol index cache is keyed by file content and shared by all worktrees of a repository, so a new worktree is
  indexed almost instantly.
- Compare the current file with the same file in another worktree (**Git › Compare File with Worktree…**).
- Team defaults live in `.moka/project.json` (setup command, files to copy, excluded folders, disabled plugins).

## Plugins (Settings › Plugins)

Everything beyond plain editing can be switched off, so each developer chooses how much smartness to trade for lightness:
PHP / Python / JS intelligence (language servers), Project Symbol Index, Laravel & Symfony Navigation, Live Diagnostics,
Git & Worktrees, AI Agent Sessions and Code Review. The Database and Git tool windows load only when you open them.

## Keyboard (PhpStorm-style, macOS keymap)

| Action | Keys |
|---|---|
| Search Everywhere | ⇧⇧ |
| Go to File / Class / Symbol | ⇧⌘O / ⌘O / ⌥⌘O |
| File Structure | ⌘F12 |
| Go to Declaration | ⌘B or ⌘-click |
| Go to Implementation | ⌥⌘B |
| Find Usages | ⌥F7 |
| Back / Forward | ⌘[ / ⌘] |
| Find / Replace / Find in Project | ⌘F / ⌘R / ⇧⌘F |
| Go to Line | ⌘L |
| Completion | ⌃Space |
| Comment line | ⌘/ |
| Duplicate / Delete line | ⌘D / ⌘⌫ |
| Move line | ⌥⇧↑ / ⌥⇧↓ |
| Terminal / New terminal tab | ⌥F12 / ⌥⌘T |
| Project tree / Select current file in it | ⌘1 / ⌥⇧1 |
| Switch / New worktree | ⌃⌘T / ⌃⌘N |
| Reopen closed tab | ⇧⌘T |
| Settings | ⌘, |

## Tool windows (status bar, bottom left)

- **Terminal**: tabs per worktree (SwiftTerm), using your login shell.
- **Find**: Find in Project and Find Usages results.
- **Problems**: diagnostics for open files.
- **Git**: commit (stage, unstage, rollback, amend, commit and push), log, branches, pull, push, fetch, stash, and side-by-side diffs.
- **Debug**: Xdebug frames, variables, watches and evaluate.
- **Database**: MySQL/MariaDB and ClickHouse. Schema browser, SQL consoles (⌘↩ runs the statement under the cursor),
  result grid with CSV/JSON/INSERT export, read-only connections, SSH tunnels, passwords in the Keychain, and a
  "Import from .env" option for Laravel and Symfony settings.

## Run, test, debug

- **Run › Run Current File (⌃R)**, **Run Test at Cursor (⌃⇧R)** with PHPUnit, Pest or pytest, **Rerun (⌃⌘R)**.
- **Run Anything (⌃⌥⌘R)** lists composer and npm scripts, artisan and bin/console commands, make targets and docker compose.
- **Xdebug:** click the gutter to set a breakpoint (or ⌘F8), then **Run › Start Listening** or **Debug Current File (⌃D)**.
  F7, F8, F9 and ⇧F8 step and resume. Path mappings for Docker are read from your compose volumes, and you can edit them in the
  Debug tool window. php.ini: `xdebug.mode=debug`, `xdebug.start_with_request=trigger`, `xdebug.client_port=9003`.
- **HTTP Client:** put the cursor inside a request in a `.http` file and press ⌥⇧⌘↩. Variables come from `http-client.env.json`.
- **Code › Reformat Code (⌥⌘L)** uses the project's own Pint, PHP-CS-Fixer, Prettier, Ruff or Black.
- **Code › Rename (⇧F6)** uses the language server.
- **Code › New Agent Session (⇧⌃⌘N)**, **Start Claude Code (⌃⌘C)** and **Start Codex** open a new-session draft in the Agents panel.
- **Code › Ask Agent… (⌃⌘K)** and **Fix with Agent…** (also in the editor's context menu): a small popover at the selection with an
  instruction and a target (a new session, or one of your sessions). Return sends; ⌥Return only adds the code to that session's
  composer. With nothing selected, the whole file goes.
- **Code › Add to Agent Context (⌥⌘K)**: the selection, or the file, as a chip in the selected session's composer (or a new draft).
  The project tree has the same item, and you can drag files onto a composer.

## Agent Sessions

Run several coding agents in parallel, each in its own git worktree, and review what they did before it touches your main checkout.
Moka speaks the [Agent Client Protocol](https://agentclientprotocol.com) (ACP) to the agent, so you see messages, plans, tool
calls and diffs natively instead of a terminal.

**Supported agents.** Each one is a profile (Settings › Agents) that Moka starts as a subprocess:

| Agent | Command | Prerequisites |
|---|---|---|
| Claude Code | `npx -y @agentclientprotocol/claude-agent-acp` | Node.js (`npx`), and `claude` logged in (`claude` once, then `/login`) |
| Codex | `npx -y @agentclientprotocol/codex-acp` | Node.js (`npx`), and Codex logged in (`codex login`) |
| GitHub Copilot | `copilot --acp` | Copilot CLI installed and logged in (`copilot` then `/login`) |
| Gemini CLI | `gemini --experimental-acp` | `npm i -g @google/gemini-cli`, logged in (`gemini`) |
| OpenCode | `opencode acp` | OpenCode CLI installed and logged in (`opencode auth login`) |
| Xal | `xal run --format jsonl` | Xal installed and configured; headless one-shot integration, with provider/model from Xal's CLI options and effort from Xal's settings |

Settings › Agents has a **Check** button per profile that tells you whether the command is found. You can edit profiles or add
your own (any ACP agent: command, arguments, environment).

ACP agents that advertise model and effort settings expose them in the session composer. Xal support is experimental: each message runs
one headless `xal run`, and Moka replays the recent conversation into it so follow-ups continue the work. Xal can be chosen for any
recipe role; read-only roles run it in Xal's read-only plan mode. Provider and model are optional overrides, while thinking effort
comes from Xal's own settings. A live response needs network access to the selected provider.

**Workflow.**
1. **New Session** (⇧⌃⌘N, or + in the Agents panel, ⌘9 on the right): a draft opens at the top of the list with the agent, the model,
   **Where** and any attached code as chips. Write the first message and press Return (or Start). The editor stays visible on the left.
   **Where** defaults to **Current checkout**: the agent edits your working copy, its row says `here`, your own edits also show in its
   review list, Merge locally is unavailable, and Discard only removes the session record, never your folder or branch. If another
   session is already working in this checkout, the default flips to **New worktree** ("Fix rounding is already editing this checkout."),
   which creates a worktree and branch `agent/<title>` next to the project (`wt` on the row). Sessions started from a task default to a
   new worktree.
2. **Follow and approve.** The list groups sessions into Needs you, Working, Ready for review, Idle and Done (collapsed). It shows the
   sessions you started here; **Mine ▾** also shows recipe sessions and Claude Code sessions run outside Moka, and the
   search field filters by title. **Focus mode** (the ⤢ button, or View › Agents Focus Mode) hides the list and shows your sessions as
   tabs above the conversation. The header shows the agent, model, where it works, cost and files changed; click it for the full
   details. When the agent wants to run a command or edit a file you get a permission card (Allow once, Always allow, Reject). You can
   send follow-up messages while it works.
   If an agent writes a file you have unsaved edits in, the editor shows **Changed on disk by *session*** with **Reload**,
   **Keep mine** and **Compare**; your edits are never overwritten silently.
3. **Review Changes.** Changes open in place of the editor, with the conversation still on the right. Expand a session to see files from its last turn and files still awaiting review from earlier turns. Select a file to compare it with its last kept version (or its original version if never kept). **Edit** opens the worktree file without clearing it. **Keep** accepts just that file version; it does not stage or commit it. A later change to the same file brings it back for review.
4. **Finish...** opens a merge or pull request (GitHub or GitLab), merges locally (merge or squash), or discards the work.
   Uncommitted changes are committed first. For a request, an agent drafts the title and description from the session's
   messages and changed files (or fills the repository's pull request template); edit them freely, or **Regenerate**.
   A local merge or discard can remove the worktree right away. After a request the session stays **In review** until
   the request is merged or closed; **Clean Up…** then removes the worktree and branches.
5. **History.** Finished sessions stay in the Done group with their transcript.

**Project instructions.** Agents read different files on their own (Claude Code reads `CLAUDE.md`, Codex reads `AGENTS.md`,
Gemini reads `GEMINI.md`, and so on). Moka gives every agent it starts the project's other instruction files before its first
prompt: `AGENTS.md`, `CLAUDE.md`, `.claude/CLAUDE.md`, `GEMINI.md` and `.github/copilot-instructions.md` at the project root,
skipping the ones the agent already reads, imports with `@path`, or that repeat one it reads. You can also add rules in
`.moka/steering/*.md`: by default a rule goes to every session; one with front matter `inclusion: fileMatch` and
`fileMatchPattern: "app/Models/**"` is included in full only when the session's attached files match, and listed as a pointer
otherwise. The whole block is capped at 32 KiB; a file that does not fit is named instead. The transcript shows the block as a
collapsed "Project instructions" line. Settings › Agents shows what was found and has the project's on/off switch (saved in
`.moka/project.json`), and each profile lists the files its agent reads natively.

**Where things are stored.** Worktrees live in `<project>.worktrees/`. Session records and transcripts are in
`~/Library/Application Support/Moka/projects/<project-id>-agents/`. Settings (profiles, concurrency limit, default finish action)
are in Settings › Agents.

**Credentials.** To let the agent run your app, Moka copies files like `.env`, `.env.local` and `auth.json` (the list is
`worktreeCopyFiles` in the project settings, globs such as `*.pem` work) from your project into each session's worktree.
Before Finish commits, pushes or merges, it checks exactly what would be published: the session branch itself (not whatever the
worktree has checked out), and for a push only what the remote does not have yet. It refuses if it finds an exact copy of one of
those files under any name, or one of those file names (so an edited `.env` is caught too). Those two are hard stops. It also looks
for secret values (passwords, tokens and keys, read from your credential files at that moment) in file contents, commit and tag
messages and file names. Well-known placeholders such as `password` or `changeme` and plain URLs are ignored. Files over 5 MiB and
binary files are not searched. For a secret value the Finish sheet names the key and the file, never the value. It lists every
finding and lets you publish anyway after you confirm those findings; anything else it finds later asks again, and each
confirmation is logged in the session transcript. If a copied file cannot be fingerprinted, the sheet says so.
Limits: Moka cannot recognise a secret it was never shown, or one that was transformed (encoded, split, reformatted), and it
cannot stop the agent from running `git push` itself, because the agent has your git access. It is a safety net, not a guarantee.

**Agent privacy.** Moka runs no model. Agent login, API keys and billing stay with the agent's own CLI; Moka only exchanges
ACP messages with the subprocess you chose.

## Recipes

Run multi-step agent recipes in the background, such as requirements → design → approved spec → code with parallel
reviews → validation, in one worktree per run. Recipes are JSON files in `.moka/workflows/`, edited as an outline
that is also the live run view. Steps run as roles (spec-writer, coder, reviewer…) with read-only access enforced.
Spec documents are written to `.moka/specs/<run>/` and approved at gates, and loops repeat until a review approves or
a check passes. Runs survive quitting and resume where they stopped. There are 9 built-in recipes: feature-pipeline,
explore-plan-build, tdd, openspec-change, openspec-cli, bugfix, quick-fix, goal and investigate.
**Run Recipe…** (Code menu, or a Task Manager task) opens the launch sheet at once with the recipe you last started,
or quick-fix (plan → approve → implement ⇄ review). The run view shows tokens per step and for the whole run.
The recipe map draws a recipe as a picture (steps, loops, parallel branches, approval gates), with each step's state in
a run: a Map tab in the run view, an Outline | Map switch in the recipe editor, and in the launch sheet.
Recipes (called Workflows until December 2026) replaced Flows: your Flows agent choices became the planner, coder and
reviewer roles' defaults.
Enable it in Settings › Plugins. See **[docs/workflows.md](docs/workflows.md)** for the full guide.

## Kubernetes & Docker

The **Containers** tool window (⌃⌥K, right stripe) opens a shell in a pod or container without leaving Moka. It is
off by default: turn on **Kubernetes & Docker** in Settings › Plugins, and turn it off per project there too.

- **Kubernetes:** pick a context and a namespace (type to search; if you can't list namespaces, type one and press
  Return). Pods are grouped by Deployment (or StatefulSet, DaemonSet, Job) with their status, ready containers and
  age. Moka remembers the last context and namespace per project.
- **Docker:** the running containers of your current Docker context (OrbStack, Docker Desktop).
- **Open Shell:** double-click, Return or the context menu. It opens a new Terminal tab running
  `kubectl exec -it … -- sh -c '… bash || sh'` (or `docker exec -it`). A pod with several containers asks which one.
  Leaving the remote shell ends the tab.
- **Production:** a context with `prod` in its name is marked in red, asks before opening a shell (Cancel is the
  default), and its tab is titled `PROD · <pod>` in red.
- **Your own tools:** it runs your `kubectl` and `docker` with your login shell's environment (PATH, KUBECONFIG, the
  GKE auth plugin), always with an explicit `--context`. It never changes your current kubectl context or reads
  credentials. Lists load when the window opens, when you change context or namespace, and on ⟳. Nothing polls.

## Task Manager and Jira

Open **Task Manager** from the left tool stripe. The Local board stores tasks under
`~/Library/Application Support/Moka/projects/` and supports create, edit, delete, status changes across Beans, Brewing,
Tasting and Served, and links to agent sessions started from a task. Start Agent Session opens a new-session draft in the Agents
panel with the task title, description and source prefilled; Where defaults to a new isolated worktree.

Local tasks follow their agent work: starting a session or recipe run moves the task to Brewing, a completed run or an
opened merge request to Tasting, and a merge through Finish to Served. A finished agent turn, discarded work or a failed
run leaves it where it is, and you can still drag cards by hand. Jira issues are never moved automatically.

To use Jira, enable **Jira Integration** in Settings › Plugins, then open Settings › Tasks & Jira. Enter your Jira Cloud
site, account email and project key, add an API token and save it to macOS Keychain, then load and select a Scrum board
and map its Jira statuses to Moka's four columns. The Jira board shows issues in that board's active sprint(s); if no
sprint is active, it stays empty rather than showing the whole project. Moka offers only transitions Jira reports as available.
Task-to-session links are kept in Moka's Application Support data; Jira issues themselves are not modified except when you
choose a status transition. Disabling the Jira plugin leaves Local tasks available.

Jira API tokens are stored in the macOS Keychain; Moka stores no Jira token in project files or settings JSON.

## Everyday PhpStorm habits that carry over

Auto-save (on tab, window or app switch, and after 15 s idle; can be turned off), **Local History** (⌥⌘H), **Recent Files** (⌘E),
**Recent Locations** (⇧⌘E), inline git blame in the status bar, a TODO tool window, and PSR-4-aware new-class templates.

## Development

```sh
scripts/test-fast.sh               # everyday run: all tests but the slow classes in scripts/slow-tests.txt
swift build && swift test          # every test, before a merge (about 2,000; over ten minutes)
MOKA_SNAPSHOT_DIR=/tmp/moka-shots swift test --filter Snapshots   # the review pictures, which are skipped otherwise
MOKA_LIVE_REVIEW=1 swift test --filter LiveReviewTests   # one review with a real agent (spends quota)
swift run Moka ~/code/project      # debug build
```

`MOKA_AUTOMATION_DIR=/some/dir` turns on a development harness. It reads scripted commands from `<dir>/commands`
(open, type, key, action, snapshot, eval-state, db, term, worktree) and writes window snapshots and state dumps.
It is off unless that variable is set. See `Sources/MokaApp/AutomationHarness.swift`.

## Editor extras

- **Markdown:** `.md` files open with **Editor | Split | Preview** (top-right of the editor). The live preview has
  GitHub-flavoured Markdown (tables, task lists, highlighted code, relative images) and **Mermaid diagrams**, rendered offline
  from bundled markdown-it, Mermaid and highlight.js. Local links open in Moka; web links open in the browser.

- **Code folding:** click the ▾/▸ markers in the gutter, or use ⌘- (toggle), ⌘⇧- (fold all) and ⌘⇧= (unfold all).
- **Multiple cursors:** ⌥-click adds a caret, ⌃G adds the next occurrence, ⌃⌘G selects all occurrences, Esc returns to one caret.
- **Split editor:** ⌥⌘\\ shows the same file in both panes (shared text, separate scroll and folds), ⌘\\ moves the
  current tab to the other pane, ⇧⌘\\ unsplits, and ⌥⌘` focuses the other pane.
- **Eloquent-aware completion:** `$user->` offers columns from your migrations, `$fillable`/`$casts`, `@property`, relations
  and accessors. `User::` offers scopes and builder methods. ⌘B on an attribute jumps to its migration column.
  Doctrine `findBy(['…'])` completes entity fields.
- **GitHub/GitLab:** open the current file and line on the remote, copy that link, or create a pull/merge request (Git menu).

## Inspections and quick-fixes

- **⌥↩ Show Context Actions:** quick-fixes and refactorings from the language server (import class, implement methods,
  generate code). Phpactor offers these for free; Intelephense offers them with a premium licence.
  **⌃⌥O Optimize Imports** uses the server's organize-imports action.
- **PHPStan / Psalm** (plugin, on by default): when a project has `vendor/bin/phpstan` or `vendor/bin/psalm`, saving a PHP file
  analyses it in the background and shows the findings inline and in Problems. It respects `phpstan.neon` / `psalm.xml`,
  and uses level 5 when there is no PHPStan config.

## Database editing and generators

- **Editable table data (MySQL/MariaDB):** a single-table `SELECT` (or Open Table Data) on a table with a primary key becomes
  editable. Double-click a cell, use Set NULL or DEFAULT, add rows with ⌘N, delete with ⌘⌫, use Preview SQL, then Submit (⌘↩) in one
  transaction (rolled back if anything fails). ClickHouse results stay read-only.
- **File › New Laravel/Symfony Class (⌥⌘N):** pick any `artisan make:*` / `bin/console make:*` generator; the created
  files open automatically.

## Tests and code review

- **Tests tool window (⌘4):** Run Test at Cursor (⌃⇧R), Run Tests in File (⌃⇧T) and Run All Tests (⌃⌥T) with PHPUnit, Pest or
  pytest. Results show as a pass/fail tree with timings and failure messages. Double-click jumps to the failing line, and
  you can rerun all or only the failed tests.
- **Code Review tool window (⌃⌘P):** GitHub (through `gh`) and GitLab (through `glab`). It opens on Review requested;
  filter by Open, Mine or Closed too. The selected request has three tabs: **Overview** (score, AI assessment, summary,
  findings), **Changes** (the diff, with AI findings shown under the lines they point at) and **Comments**.
  Comment, Approve, Merge (merge/squash/rebase), and **Check Out in Worktree**, which opens the PR branch as a new
  worktree in the same window.

  **AI review.** *Run AI Review* checks the request's exact head revision out into a temporary read-only worktree and
  runs your agent profile over it with a security-first policy and a strict JSON contract.
  - **Context first.** Before the diff, the reviewer gets a brief: the request's title, description and discussion,
    the linked Jira ticket (a key such as `PAY-12` in the branch, title or description, when Jira is set up), CI's
    results with the tail of failed jobs' logs, and the project's rules (`AGENTS.md`, `CLAUDE.md` and the other
    instruction files, `.moka/steering/`, and the team's `.moka/review-guidelines.md`), all read from the base
    revision so a request can't rewrite the rules it's reviewed by. What Moka couldn't fetch is listed, not fatal.
  - **The same tools on every agent.** Claude Code, Codex and OpenCode read the repository through Moka's own review
    tools (read, search, list, git log, blame and show), and Moka refuses their requests to run anything else. The
    reviewer runs no builds or tests: that's CI's job. A review whose reviewer read nothing beyond the diff is marked **Diff only**, and posting it asks first.
  - **Pickiness.** Essential, Balanced (the default) or Thorough, per project in Settings › Review and saved in
    `.moka/project.json`; the run form can change it for one review. Findings need evidence; hedged doubts go to the
    review's limitations instead of becoming comments. A final pass over the whole change writes the summary.

  You get a deterministic 0–100 score from six monitors (risk, security, tests, CI, coverage, size) next to
  the agent's own advisory risk band. Findings that cannot be anchored to a changed line are kept but not postable.
  Accept, edit or reject, then **Post selected** sends them as inline comments; nothing is posted automatically, and a
  review goes stale when the head revision moves. Reviews live in
  `~/Library/Application Support/Moka/projects/<project-id>-reviews/`; your personal guidelines, sent after the
  project's, are in `~/Library/Application Support/Moka/review-guidelines.md` (Settings › Review).

## Xdebug with Docker

`scripts/xdebug-docker/Dockerfile` is a PHP 8.3 image with Xdebug, used by the live test (`MOKA_LIVE_XDEBUG=1 swift test`).
Your compose volumes are turned into path mappings automatically, and symlinked project folders are handled.

## Known limitations

- Merge-request line comments and some `glab` flags have only been checked against recorded CLI output, not a live GitLab server.
- AI review posts single-line comments on head-side lines only; a finding about a deleted line stays unanchored.
- Codex reviews in its read-only mode, whose sandbox runs read-only shell commands without asking Moka: they can't
  write or reach the network, but they can read files outside the review worktree. Findings are never posted without
  you, so read what you post.
- An AI review has been run end to end with a real agent (Copilot) against a local repository. It has not been run
  against a live GitHub or GitLab request: listing, revisions and posting are covered by unit tests only.
- The review list shows `gh`'s own error in projects whose `origin` is an SSH host alias or whose repository the
  signed-in account cannot see.

## Architecture

See `docs/superpowers/specs/2026-12-01-idem-design.md`. Modules: `MokaCore`, `MokaSyntax` (incremental lexers),
`MokaEditor` (TextKit editor), `MokaLSP` (language-server client), `MokaIndex` (PHP index plus Laravel/Symfony navigator),
`MokaGit`, `MokaGitUI`, `MokaDatabase`, `MokaDebug` (Xdebug/DBGp), `MokaTerminal`, `MokaApp`.

State lives in `~/Library/Application Support/Moka` and caches in `~/Library/Caches/Moka`.
Nothing is written into your repositories unless you save project settings.
