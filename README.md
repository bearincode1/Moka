<p align="center">
  <img src=".github/readme/moka-icon.png" width="128" height="128" alt="Moka icon: a moka pot pouring coffee that forks like a git branch">
</p>

<h1 align="center">Moka</h1>

<p align="center"><strong>From a task to a merged pull request.</strong></p>

<p align="center">
  <a href="https://moka.bear-in-code.com"><strong>moka.bear-in-code.com</strong></a> ·
  <a href="docs/workflows.md">Docs</a> ·
  <a href="LICENSE">MIT</a>
</p>

Moka is a native Mac app that runs coding-agent workflows. Pick a recipe, approve the spec at a gate, then review
the result. Written in Swift and AppKit: no JVM, no Electron.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/readme/hero-3-gate-steps-dark.svg">
  <img alt="A Moka recipe run waiting at the spec approval gate" src=".github/readme/hero-3-gate-steps-light.svg">
</picture>

## What it does

- **Recipes.** Multi-step agent workflows (spec → code → review → tests) that run in their own git worktree, survive
  quitting the app and end in a pull request with a written description. Nine come built in; yours live in
  `.moka/workflows/` next to your code.
- **Agent sessions.** Run several agents in parallel and follow their messages, plans and diffs natively. Moka speaks
  the [Agent Client Protocol](https://agentclientprotocol.com) to Claude Code, Codex, GitHub Copilot, Gemini CLI and
  OpenCode. It runs no model itself: login and billing stay with each agent's CLI. A dropped connection or an overloaded
  model is tried again, and work that hits your usage limit can go on by itself when it resets. If you do not like what
  a turn did to your files, undo it.
- **Review.** Keep or reject each change, then open a pull request, merge locally or discard. An AI review of
  GitHub and GitLab requests gives findings, checked a second time against the code, that you accept before anything
  is posted. After a push it reads only what changed.
- **A full editor around it.** PHP (Laravel, Symfony), JavaScript, TypeScript, Python and HTML through language servers,
  which hear of the files your agents write: completion that adds the import, parameter info, and replace in the whole
  project with every change shown first. Plus terminal, git (commit by line, merge conflicts, file history), database (MySQL, MariaDB,
  ClickHouse), Xdebug, tests and Kubernetes & Docker shells. Everything beyond plain editing is a plugin you can switch off.

## Install

You need macOS 14 or later, on Apple silicon or Intel. No Xcode needed:

```sh
curl -fsSL https://raw.githubusercontent.com/bearincode1/Moka/main/install.sh | sh
```

This downloads the latest release, copies `Moka.app` to `/Applications` and installs the `moka` command in
`/usr/local/bin`, which may ask for your password. Then open a project with `moka ~/code/my-project`, or from
**File › Open…**. To update, run `moka --update`; `moka --version` shows what you have.

Moka is not notarized by Apple. Installed this way macOS opens it normally; if you download `Moka.zip` from the
releases page in a browser instead, macOS blocks it the first time: allow it in **System Settings › Privacy & Security**.

**From source** (needs Xcode 26 or later, Swift 6.2): `git clone https://github.com/bearincode1/Moka.git && cd Moka && make install`. To
update, `git pull` and `make install` again; `make uninstall` removes Moka either way.

For agents, install and log in to the CLI of the one you use (for example `claude` or `codex`); Moka starts it
through `npx`, so Node.js is needed too. Language servers such as `intelephense`, `pyright` or
`typescript-language-server` are optional: **Settings › Language Servers** shows which ones are missing.

## Development

```sh
make run ARGS=~/code/project   # debug build
make test                      # everyday test run
make test-all                  # every test, before a merge
make release VERSION=0.2.0     # build a universal app and publish it as a GitHub release
```

`make help` lists every target.

## Contributing

Issues and pull requests are welcome. Fork the repository, work on a branch and open a pull request against `main`.

## License

[MIT](LICENSE) © Daniel Sánchez Otero
