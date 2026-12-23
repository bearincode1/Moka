# Recipes

**Recipes** are trees of agent steps, loops, parallel reviews, shell commands and approval gates. Moka runs
them in the background in one git worktree per run, and each agent step gets its own session. You edit a recipe as an
outline, and the run view shows the same outline with live state. That lets you go from a task to an approved spec to
reviewed code without holding the agent's hand at every step, and stop only where you asked to.

Recipes is a plugin (Settings › Plugins › Recipes, which needs the Agents plugin). It was called Workflows until
December 2026, and its files and folders keep that name (`.moka/workflows/`). It replaced **Flows**: the
built-in `quick-fix` recipe is Flows' Plan → Code → Review written as a recipe, and a project's Flows agent choices
(plan, code, review) became the default agents of the planner, coder and reviewer roles unless those were already
set. Old flow runs and the sessions they started are no longer shown.

## At a glance

- **9 built-in recipes**, ready to run: spec-driven features, bug fixes, test-driven work, OpenSpec changes (with or
  without the OpenSpec CLI), goals, and read-only investigations.
- **7 building blocks**: agent step, sequence, loop, parallel, approval gate, shell command and code review.
- **Roles** (spec-writer, coder, reviewer, and others) say which agent and model runs a step, with what instructions,
  and whether it may write.
- **Read-only is enforced**: read-only steps run with a read-only session policy, and the worktree's files are made
  unwritable while only read-only work runs.
- **Spec documents** (`requirements.md`, `design.md`, and others) are written to `.moka/specs/<run>/` in the run's
  branch. Approval gates show them rendered, record what you approved, and can send your requested changes back to the
  step that wrote them.
- **Survives quitting**: every state change is saved. On relaunch, an interrupted run is paused and **Resume**
  continues where it stopped, without redoing finished steps.
- **Recipes are files** (`.moka/workflows/*.workflow.json`), committed with your project and reviewable in git.
  The editor keeps the JSON diff to the lines you changed.

## Running a recipe

1. Open the **Recipes** tool on the left stripe. The top half lists **Runs** and the bottom half lists **All recipes**
   (Project, User, Built-in). The tool's badge counts runs that need you. A run started from a task shows the task's
   key in dim text after its title; hovering the row shows the status, the task, the branch and the base commit.
2. Press **▶** on a recipe, or **Run…** in the recipe editor. Or use **Run Recipe…** (Code menu, or on a Task
   Manager task, which fills in the task and links the run to it): it opens the launch sheet at once with the recipe
   you last started in the project, else `quick-fix`. The **Run** menu at the top of the sheet switches recipe and
   keeps the title and task you typed.
3. The launch sheet asks for the recipe's inputs and shows:
   - the recipe's map under its description (see "The recipe map"), to see what is about to run. It is a picture
     only here: nothing to click;
   - the base commit, with a warning if your checkout has uncommitted changes, which the run won't see;
   - each role the recipe uses, with its access and the agent and model that will run it (you can change them for this
     run only). When a role that reviews (a review block, a step whose verdict a repeat waits for, or a read-only role
     that ends with a verdict) runs on the same agent and model as a role that writes, a line under it says so and,
     when it can, offers **Use ‹another agent or model›**: an agent you've seen work on this Mac, else another model of
     the same agent. Turn it off in Settings › Recipes ("Suggest a different model for reviewers");
   - for a recipe with an approval gate, **Review the spec in a draft PR** (off unless a gate of the recipe sets
     `"reviewIn": "draftPR"`). See "Spec review in a draft PR" below;
   - any validation problems. **Start** stays disabled until there are none.
4. Moka creates a worktree and branch (`agent/<title>`) from the base commit and starts the first step.
5. Each step's session gets the project's instructions before its prompt, like any Agents session (see "Project
   instructions" in the README). File-specific rules in `.moka/steering/` are included when the run's changed files or
   the step's artifacts match them. The step's Prompt tab shows "+ project instructions (N files)" to see the block.

### The run view

- **Header**: the recipe and run title, the status (Running, Needs you, Paused, Ready to finish, In review, Finished, Failed), and a provenance
  row: the task the run started from (`Jira ABC-12 · Fix login`, or `Task LOC-3 · …` for a local task; the key opens the
  ticket when the task has a web URL), or "Started without a task", then the branch and base commit
  (`⎇ agent/fix-login @ a1b2c3d`, or just the base commit before the branch exists). Then the run's cost so far, and
  the spec documents with a ✓ once approved. A document edited after you
  approved it is marked as changed. The buttons are **Pause**, **Resume**, **Stop**, **Retry** (on a failed step), **Finish…** and **Delete
  Run…**.
- **Cost**: the sum of what the run's agent sessions report (step sessions and the run's main session),
  updated as steps finish. It reads `≥ $…` while some step session reports no cost yet, and agents that report none
  (or review steps, which run outside sessions) aren't counted.
- **Tokens**: the header shows the run's total next to the cost, and a line below lists each step's tokens (step
  sessions, and review steps, which report their reviewer's usage). A step whose agent reports no
  tokens reads `Unavailable`; while some do and some don't, the total reads `≥ …` and is marked `(partial)`. A run
  whose agents report nothing shows no tokens at all.
- **Steps** tab: the recipe tree with a status mark on each node (○ pending, ◐ running, ▲ needs you, ✓ done,
  ✗ failed, ■ stopped). It also shows each step's role and agent, `loop ×N` with the current pass, `parallel` with its
  join policy, verdict badges (Approved, Passed, Changes requested), and durations. On a loop you can pick an earlier
  pass to inspect.
- **Map** tab: the same run as a picture (see "The recipe map"), across the top, with the selected step's detail
  pane under it. Every node shows its state, a loop shows `pass 2 of 3`, and the node that needs you is selected for
  you. The selection and the pass you picked on a loop are shared with the Steps tab. A run always opens on Steps.
- **Activity** tab: a timeline of what happened.
- **Detail pane** for the selected step:
  - **Output**, rendered as Markdown;
  - **Prompt**, exactly as sent;
  - **Transcript**;
  - **Files**, the run's diff;
  - **Open in Agents ↗**, to open the step's session.

  Review steps show the usual code-review card. Their reviewer gets the run's brief first: the run's title and
  inputs, its task (with the Jira ticket's text for a Jira task), the approved spec documents, the results of the
  steps named in `checks`, and the project's rules as of the run's base commit. A review whose reviewer read nothing
  beyond the diff says "(diff only)" in its event and still completes.

### When a run needs you

| Situation | What you can do |
| --- | --- |
| **Approval gate** | Read the listed documents (one tab each, with **Open in editor**), then **Approve** or write feedback and **Request changes**. To comment on a passage, select it in the current file and press **Comment** (or right-click › Comment on Selection…): it is highlighted and listed under the document, where you can edit or delete it. Comments are kept until you send them, even if you close the app. **Request changes** sends every comment, grouped per document with its quoted passage, plus the general feedback if you wrote any. A comment whose passage is no longer in the file is marked "passage changed" and still sent. Approving with unsent comments asks first and discards them. The feedback goes to the step that writes those documents. It revises them in the same session, and the gate asks again. Each revision is kept. |
| **Clarifying questions** (steps with `allowQuestions`) | One question at a time: what it decides, then its options with the recommended one already chosen. Pick one, choose **Other…** to write your own answer, or **Ask back instead** to send the step a question of yours. **Back** and **Next** move between the questions; the last page lists your answers (click one to change it) before **Send answers**. **Skip the rest** (⌘↩) sends what you chose so far and the recommendations for the rest. The step may ask up to 3 rounds: it answers your questions back first, and you can turn off **Let it ask a follow-up round** on the last page. Earlier rounds are listed there too. With `"allowQuestions": true` the step asks only when it needs to; with `"allowQuestions": "always"` it always asks first (1 to 5 questions about what you want, the scope and the trade-offs) and does the task once you answer. In a loop it asks first on pass 1 only; later passes ask only when they need to. |
| **Loop hit its pass limit** | **Run one more pass**, **Continue anyway**, or **Stop**. The same when a pass changed nothing: the next one would only find the same, so the loop stops there and says so ("implement changed nothing in pass 2"). |
| **Nothing to review** (a review node found no changes) | **Ask the coder** (opens the last writing step's session), **Review Again**, or **Skip**. |
| **The agent asks for permission or input** | Open the session and answer it there. The step continues when the session goes idle. |

You get a macOS notification when a run needs you, completes or fails, unless you're already looking at it. This
follows the agent notification setting.

### Spec review in a draft PR

With **Review the spec in a draft PR** on, every approval gate of the run also asks your team. Each time a gate asks
for approval on a new revision, Moka commits the worktree's changes (`Spec: <change id>`, then
`Spec: <change id> (revision N)`), pushes the run's branch and opens a **draft** pull or merge request titled
`Spec: <run title>`, whose description is the gate's first document. Later revisions are pushed to the same draft. The
run's main session shows **Spec in review** meanwhile, and the gate shows **In review in draft PR #N** with
**Open PR**. Pushing goes through the same secret checks as Finish.

Moka reads the draft's reviews each time it checks the request (every 90 seconds while Moka is active, 5 minutes
otherwise, and on focus or wake). Only reviews this round has not seen count: those made since the revision was
pushed, and those made while the step was revising the last one:

- the forge's own decision wins when it has one: approved approves the gate once someone approved this round (an
  approval kept from an earlier revision or gate is not enough), "review required" (branch protection wants more
  approvals) waits;
- otherwise each reviewer's latest review counts: any request for changes sends the gate back, else any approval
  approves it;
- a request for changes sends the reviewers' words to the step that revises the documents: the bodies of the round's
  reviews, and its comments. A comment on a line of a gate document is sent as a comment on that passage.

You can still answer the gate in Moka at any time; whichever answer comes first wins. If the draft is closed or merged,
the run says "Draft PR #N was closed. Answer ‹gate› here.", the gate waits for you in Moka, and later revisions stay in
Moka. If the draft can't be opened (no GitHub or GitLab remote, the CLI is signed out, a secret check fails…), the run
logs "Could not open the draft PR: ‹reason›" and the gate waits for you in Moka as usual. The gate shows the reason
with **Retry**: fix the cause and Retry publishes the waiting revision in the draft, and the gate then waits on it too.
A git command that finds the worktree's index locked by another git process waits up to about 3 seconds for it.

On GitLab, Moka sees each reviewer's current state only, with no time: a reviewer who asks for changes, sees the
revision and asks for changes again looks unchanged, so the gate keeps waiting. Answer that round in Moka (or have
them approve first).

### When an agent breaks off

A run is meant to work while you are away, so a passing problem doesn't end it:

- an overloaded model, a dropped connection or a server error is tried again after 3, 15 and 45 seconds. An agent that
  had begun its work is told to go on from where it was, not to start over. The transcript says so each time;
- when your account's **usage limit** cuts a step off and it resets within 6 hours, the step waits and goes on by itself
  a minute after the reset, at most twice in a row. The run's Activity says "‹step› reached the agent's usage limit ·
  goes on by itself at 15:46" and the session reads **Waits until 15:46**. Stop the run or the session to call it off;
- an agent that reaches its own limit for one turn is sent on, up to 3 times;
- a step that ends its turn without a reply is asked for its result once before it fails.

What is left fails the step with the reason the agent gave. **Retry** first tells the same session to go on, so the
work it did is kept, with your answers to its questions; a second Retry starts the step afresh.

### Talking to step sessions

Step sessions appear in the Agents tab, labelled with the run and step. You can message the **running** step at any
time to steer it. To talk to any other step session, pause the run first. The run's main session is locked while the
run is active, because it shares the worktree.

### Finishing

**Finish…** opens the same sheet as agent sessions: push and open a pull or merge request, merge locally (merge or
squash), or discard. The spec documents are committed together with the code, so the branch carries its own
requirements and design.

The sheet writes the request's **title and description** for you. A read-only agent (the `pr-writer` role) gets the
run's request, its documents (proposal, design, tasks…), what the first review asked for, every review verdict and
command result, and the changed files, and writes a short description from them: Summary, Why, What changed, How it
was checked, Notes for reviewers, Left out / follow-ups. When the repository has its own template
(`.github/pull_request_template.md`, `.github/PULL_REQUEST_TEMPLATE.md`, `docs/pull_request_template.md` or
`.gitlab/merge_request_templates/Default.md`, the first found) the agent fills that instead. The description ends with
"Created with Moka agent session (*agent*)". Both fields stay editable while it writes, and what you type is never
replaced; **Regenerate** asks again and replaces both. If no agent is set up, it fails, or it takes longer than 60
seconds, Moka fills the outline itself from the same material and says why under the description ("Written without an
agent: …"). Nothing is written while the request is already open.

When the run's spec was reviewed in a draft PR, Finish offers **Push and mark ready #N** instead of opening a new
request: it pushes the code to the same request, replaces its title and description with the ones in the sheet
(written as above), and marks it ready for review.

**Delete Run…** offers **Delete Run and Worktree** or **Delete Run Only**. Both delete the
run's step sessions.

When its last step is done the run is **Ready to finish** (↑): the code is in its worktree, and **Finish…** is what
is left. When a check outside any loop failed, or a review there asked for changes, and nothing was written after it,
the status and the notification name it ("Ready to finish · verify did not pass"): look at it first. After a pull or merge request is opened the run is **In review**, not finished: Moka follows the request, and the
header offers **Open PR**. The run becomes **Finished · Merged** or **Finished · Closed** when the request is merged or
closed; the session's details then offer **Clean Up…** to remove the worktree and branches. Deleting the run and its
worktree while the request is open asks whether to **Close the PR too** or **Leave it open**. A run never merges on its
own, and never pushes unless you opted in for that run.

Review fix rounds (the agent fixing review comments, failing checks and conflicts on the request) work for plain agent
sessions: pick **Review fixes** at Finish (Manual, Prepare fixes, Full auto) and follow them in the session's Pull
request details.

Runs get them too. Pick **Review fixes** when you launch the run (Prepare fixes by default); Finish shows it again, set
to that mode, and what you pick there is the request's mode. You can change it later in the session's Pull request
details. Each round goes to the session of the step that wrote
the code in the run's code loop (a new session, told what that step reported, if it was deleted). Then the loop's
review step reviews what the round changed, and blocking findings get the agent one more turn. The loop's commands and
checks run again before anything is pushed, and a failure stops the round for you. Each round ends with a line in the
run's Activity log: what it fixed and whether it pushed, has fixes ready, changed nothing or stopped.

## Built-in recipes

| Recipe | What it does | Shape |
| --- | --- | --- |
| **feature-pipeline** | Kiro-style spec-driven feature | requirements → design loop (designer ⇄ design reviewer, ≤2) → **approve spec** → plan → code loop (implement → run tests → parallel correctness review + test review, until both approve, ≤3) → validate; what it finds goes back through the code loop (≤2) |
| **explore-plan-build** | Claude Code's recommended loop | explore (read-only) → plan with acceptance criteria → **approve plan** → build → check → code review, until the review approves (≤3). A check command typed at launch runs as a command |
| **tdd** | Test-driven development | write a failing test ⇄ confirm it fails for the right reason (≤2) → implement → run the tests → code review, until green and approved (≤4) |
| **openspec-change** | [OpenSpec](https://github.com/Fission-AI/OpenSpec)-style change, no CLI needed | explore → **your answers** to its questions → propose (proposal, design, tasks, spec deltas) → **approve change** → apply ⇄ review (≤3; apply may ask if the change is unclear) → archive into `openspec/` |
| **openspec-cli** | OpenSpec with its CLI (`npm install -g @fission-ai/openspec`) | check the CLI (runs `openspec init` if there is no `openspec/`) → explore → **your answers** to its questions → write `openspec/changes/<id>/` ⇄ `openspec validate --strict` until it passes (≤3) → **approve change** → apply ⇄ review (≤3; apply may ask if the change is unclear) → `openspec archive`. Leave the change id empty to use the run's title in kebab-case (`Add dark mode` → `add-dark-mode`) |
| **bugfix** | Root cause first | analyze → **approve bugfix spec** → fix ⇄ review (≤3) → verify; what it finds goes back to the fix (≤2) |
| **quick-fix** | Flows as a recipe | short spec → **approve** → implement ⇄ review (≤3) |
| **goal** | Work toward a goal | work ⇄ check until it's fully met (≤10 passes) |
| **investigate** | Read-only question | one researcher step that writes a cited Markdown report |

**Planning steps ask when in doubt.** Every step that plans or specifies work (quick-fix and explore-plan-build's
`plan`, bugfix's `analyze`, feature-pipeline's `requirements`, `design-draft` and `plan`, tdd's `write-test`, and the
OpenSpec recipes' `apply`) may stop with questions when something the code cannot answer would change the scope,
user-visible behavior, compatibility or acceptance criteria; it decides smaller things itself and notes them as
assumptions. The OpenSpec recipes' `propose` always asks first.

**Tests run before every built-in review.** Each built-in recipe with a review runs the project's tests in a step
just before it (`run-tests`; explore-plan-build and tdd use their `check` and `green` steps) and names that step in the
review's `checks`. With a **test command** set for the project (Settings › Recipes › Tests), that step runs the command
in the worktree and starts no agent; without one, the validator agent runs the tests as before. The launch sheet says
which. The coder sees the last test run next to the findings. A check that failed, or an agent check that ended
without a verdict (tests it could not run), makes the review ask for changes whatever the reviewer found, so a loop
doesn't approve until the tests pass. While the loop has passes left, a failed check sends the coder back at once and
the review is skipped ("not reviewed in this pass"): the code is about to change. The last pass is always reviewed.
A check that has not run yet does not count. Don't want that? Duplicate the recipe and remove the step.

**One spec shape.** quick-fix and explore-plan-build ask the planner for the same one-screen document: a title, what
is true when it's done, **Acceptance criteria** (`AC-1: <observable> — check: <how>`, 2 to 6), Approach, Changes,
**Pointers** (the code the planner found, with line numbers, so later steps don't search again), and Out of scope and
Open questions when there are any. bugfix's analysis and feature-pipeline's requirements use the same criterion line.
Later steps name the ids: the coder lists the ones it couldn't meet, reviewers cite them, and the validating steps
report `AC-n: pass` or `AC-n: fail — <evidence>`. Moka doesn't parse the criteria; they're for you at the gate and for
the agents.

Built-ins are read-only. **Duplicate to project** makes an editable copy in `.moka/workflows/`. A project recipe with
the same name takes precedence over the built-in.

## Building blocks

| Block | What it does |
| --- | --- |
| **Step** | One agent turn: a role, a prompt and optional artifacts. It can also override the agent or model, reuse its session on later loop passes, capture its output, and ask clarifying questions. With `command` (and `commandTimeoutSec`, 600 s by default), a step that renders a non-empty command runs it instead of an agent, as below. |
| **Sequence** | Runs its children in order. The recipe itself is a sequence. |
| **Loop** (`repeat`) | Runs its body 1–50 times until a stop condition holds: a step's verdict (`approved` / `passed`), text in a step's output, or a value in a JSON file. At the limit it **pauses** (the default), **aborts** or **continues**. |
| **Parallel** | Runs branches at the same time. The join policy is `all` (the first failure cancels the rest), `allSettled` (wait for all of them) or `any` (the first success wins). Only read-only work may run in parallel. |
| **Approval** | Stops for you on named spec documents, and names the step that revises them. `"reviewIn": "draftPR"` turns on **Review the spec in a draft PR** by default at launch (`"local"`, or nothing, leaves it off). |
| **Command** | Runs a shell command in the worktree (600 s timeout by default). Exit 0 means `passed`, anything else `failed`. A failure is a verdict for a loop to act on, not a run failure. |
| **Review** | Runs Moka's code review engine on the run's diff against its base. Its output lists what **must be fixed** apart from the optional findings, which don't hold the change back. No blocking findings means `approved`, otherwise `changesRequested`. The default blocking severities are critical, high and medium. Optional `checks` names earlier steps or commands whose latest result the reviewer sees, and `level` (`essential`, `balanced`, `thorough`) overrides the project's pickiness. |

**Verdicts.** Agent steps get a verdict by ending their reply with `VERDICT: APPROVED`, `CHANGES_REQUESTED`, `PASSED`
or `FAILED`; bold text, a list mark or a full stop around the line don't matter. When a loop or a review reads a step's
verdict and the reply has none, the step is asked for it once. The built-in reviewer and validator roles are told to do so. A parallel gets a verdict from its branches
in that pass: `changesRequested` if any branch asks for changes, else `failed` if any failed, else `approved` if any
approved, else `passed` (none when no branch gave one; under `any`, the winner's). So a loop can stop on a parallel.

**The result contract.** Every recipe step's prompt ends with a short contract: work silently, keep only the final
message, and start it with a `STATUS:` line (write steps add `CHANGED:` and `PROBLEMS:`). A step whose final message
starts `STATUS: blocked — <reason>` fails with that reason, and its output is kept; **Retry** runs it again. No
`STATUS` line means done. When the agent adds a message after its report ("Acknowledged."), the report is kept: a
step's result is its last message with a `STATUS:` line, a `VERDICT:` line or questions, else its last message. Agent sessions you start yourself never get the contract.

**A step that runs a command.** When a step's `command` renders to text, Moka runs it in the worktree and starts no
session: exit 0 is `passed`, anything else (or a timeout) `failed`. What later steps and reviews read is a digest: one
line when it passes; when it fails, the lines that look like failures and the last 20 lines, at most 80 lines and
4,000 characters. A plain **Command** block hands on its last 200 lines. The full output is in the step's detail pane. When the command renders empty, the agent runs the
step as written. A step with a command can't sit inside a parallel.

**References** (filled in when the step starts; **Insert reference** in the editor lists only the valid ones):

| Reference | Value |
| --- | --- |
| `{{task}}`, `{{<input>}}` | A launch input |
| `{{<step>.output}}`, `{{<step>.verdict}}` | An earlier step's reply or verdict. Inside a loop, a step later in the body gives its value from the previous pass. That's how review findings reach the coder. |
| `{{previous.output}}` | The step just before, in the same block |
| `{{artifacts.<name>}}` | The path of a spec document declared earlier |
| `{{run.dir}}`, `{{run.branch}}`, `{{run.baseCommit}}`, `{{loop.iteration}}`, `{{loop.max}}` | Run and loop facts |
| `{{project.testCommand}}` | The project's test command, as it was when the run started (empty when unset) |

For safety, a shell command (a command block or a step's `command`) can't include agent output or verdicts. Document paths can't leave the worktree, and a
read-only step's document must live under `{{run.dir}}`.

## Roles

A role holds the instructions added to every step that uses it, its **access** (read-only or write), and optionally an
agent profile and model.

| Role | Access | Job |
| --- | --- | --- |
| spec-writer | read-only | Turns a task into clear requirements |
| designer | write | Writes the technical design |
| design-reviewer | read-only | Reviews a design against the requirements |
| planner | read-only | Breaks an approved design into ordered tasks |
| coder | write | Implements the plan or fixes findings |
| reviewer | read-only | Reviews code changes (used by review blocks) |
| test-reviewer | read-only | Reviews test quality and coverage |
| aggregator | read-only | Combines parallel reviews into one decision (no built-in recipe uses it now) |
| validator | write | Runs the checks and fixes trivial failures |
| researcher | read-only | Investigates a question and reports findings |
| change-proposer | read-only | Writes an OpenSpec-style change |
| change-writer | write | Writes an OpenSpec change's files in `openspec/changes/<id>/` |
| pr-writer | read-only | Writes a pull or merge request's title and description at Finish |

**Roles…** at the bottom of the Recipes tool manages them. Built-in roles are read-only; **Customize for project**
makes a project copy that takes precedence, and **Revert to built-in** removes it. You can also create your own roles.

**Which agent runs a step** is decided in this order:
1. the step's own override;
2. **Settings › Recipes** (role → agent and model, per project);
3. the role file;
4. your default agent.

A level that names an agent not installed on this machine is skipped, and the launch sheet says so. Any agent works,
including Codex.

**A read-only step can't write**, for two reasons. Its session runs with the read-only permission policy, and the
run's worktree files are made unwritable whenever only read-only work is active. Write access returns for write steps,
commands and approval gates, so you can edit at a gate. It also returns when the run ends and before Finish. The
runner writes a read-only step's document itself.

## Editing recipes

Select a project or user recipe to edit it in place:

- **Outline**: add blocks with **+ Step / + Review / + Command / + Approval / + Loop / + Parallel**. You can also
  **Duplicate**, **Delete**, **Wrap in Loop**, **Wrap in Parallel** and **Unwrap**. Drag to reorder or move between
  blocks, and use ⌘Z for undo.
- **Map**: the **Outline | Map** switch under the description shows the recipe as a picture in the outline's place
  (see "The recipe map"). Click a node to select it: the inspector and the toolbar work on it as they do in the
  outline, and a node with a problem carries a dot. Moving blocks by dragging is the outline's job. A recipe opens on
  the view you used last (the outline, until you choose otherwise).
- **Inspector** (right side): every field of the selected block. That includes the role picker (with each role's
  access and resolved agent), the prompt with **Insert reference**, documents, loop stop conditions and limits, join
  policy, and blocking severities. With nothing selected, it shows the recipe's name, description and inputs.
- **Issues**: problems show on the block they belong to and in a footer, using the same rules as the launch sheet.
- **Saving** is automatic, written to the file in one step. If the file changes on disk while you edit, Moka asks
  before overwriting it, and it never overwrites a file it can't parse. **Open JSON** opens the file itself.
  Renaming a recipe renames its file.
- New recipes come from **+** in the Recipes header: blank, or from a built-in.

## The recipe map

The map draws a recipe's structure, left to right, so you can see its shape at a glance. It is another way of looking
at the outline, never a second thing to maintain: it is drawn from the recipe each time, and nothing about it (no
positions, no layout) is written to the recipe file. You can't drag nodes on it.

- A **step**, **review** or **command** is a small box: its title over its role (or "command").
- An **approval gate** is a dashed pill, "you approve".
- A **loop** is a dashed frame around its steps, with its name and limit in the corner (`up to 3`, or `pass 2 of 3` in
  a run).
- The branches of a **parallel** are stacked between a fork line and a join line.
- A row that doesn't fit wraps onto the next line; a very long recipe scrolls.

In a run the nodes take the Steps tab's colours: done, running (with a soft ring that breathes, unless Reduce Motion
is on), needs you, failed or changes requested (the state is also written in the box), skipped or stopped (dimmed).

Where you find it: the **Map** tab of the run view, the **Outline | Map** switch of the recipe editor, and the launch
sheet. Keyboard: with the map focused, the arrow keys walk the nodes in reading order, Home and End jump to the first
and last, and Return goes to the inspector's first field in the editor. VoiceOver reads each node as its title, kind,
role and state.

## Files

| What | Where |
| --- | --- |
| Project recipes and roles | `.moka/workflows/<name>.workflow.json`, `.moka/workflows/roles/<id>.role.json` (commit them) |
| Your own recipes and roles | `~/Library/Application Support/Moka/workflows/` |
| A run's spec documents | `.moka/specs/<run>/` in the run's worktree and branch |
| Run records, outputs, prompts, approval revisions | `~/Library/Application Support/Moka/projects/<project-id>-workflows/runs/<run-id>/` |
| Per-role agent choices, the test command | `.moka/project.json` (`testCommand`), edited in Settings › Recipes |
| A command step's full output | `full-outputs/` in the run's record folder |

When the same name exists in several places, the project wins over your user folder, which wins over the built-ins.

## Keeping runs cheap

Most of a step's cost is the session itself and the files it reads, not its reply. So:

- Set the project's **test command**. Each test run is then a shell command instead of an agent session: a one-pass
  quick-fix starts 2 sessions instead of 3, feature-pipeline 7 instead of 8, and every further loop pass saves one
  more. A passing run hands on one line.
- Keep the **Pointers** in an approved spec: they save the coder and reviewers from searching the code again.
- Steps reply with a short result, not a report, so the next prompt stays small.
- Tests that fail skip the code review of that pass, and a pass that changed nothing ends the loop.
- A step's agent process ends once nothing goes on in its session; opening the session and writing to it starts it again.

## Limits

- Writing steps and commands run one at a time, because a run has one worktree. Parallel branches are read-only.
- A gate sends requested changes to a single step.
- `openspec-cli` needs the OpenSpec CLI on the PATH Moka runs commands with. Without it the run pauses at its first
  step; install it, then **Run one more pass**. If validation or archiving still fails after the last pass, the run
  pauses for you too.
- At most 50 agent, command and review steps per recipe, nested up to 8 levels deep.
- If the app quits during a turn, the interrupted step restarts with a fresh session on Resume. A turn the quit cut
  short is never taken as finished.
