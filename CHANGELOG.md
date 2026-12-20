# Changelog

## 0.2.0
- Works with the cf CLI. WorkerDock finds projects that use Cloudflare's new `cf` CLI and starts them with `cf dev`. These projects have a `cloudflare.config.ts` file. Their bindings show as usual.
- Monorepos in one row. A repo with several Workers shows as one row that opens to list them, with how many are running. You can star the whole repo.
- One config, several Workers. When a `cloudflare.config.ts` gives a different Worker for each `--mode`, each Worker shows in the list and starts on its own.
- Clean local addresses. Open running projects at `https://name.test` or `https://name.localhost` instead of localhost and a port. Set it up once in Settings with your password.
- Works next to Herd, Valet and Local. WorkerDock never takes an address that one of these apps already uses. Each project's Settings tab shows its address, and you can change it.
- Rescan button. Rescan your folders with the button next to + at the bottom of the sidebar.
- No more duplicates from git worktrees. WorkerDock skips copies of a project in other worktrees.
- Your port stays. WorkerDock uses the port set in the project's own config, so tools that point at it keep working.
- Fixed: for a Worker with scheduled jobs, the site button could open a test link instead of the site.

## 0.1.2
- Fixed: a project favorited with its star could not be removed from Favorites afterwards. The star showed empty and did nothing.
- New installer window: a designed background with an arrow from WorkerDock to Applications and a short first-launch hint.
- About window: the licence is shown as plain text.

## 0.1.1
- Fixed: a project marked as a favorite could not be removed from Favorites.

## 0.1.0 (first release build)
- New app icon from the Webtions mark: white tile with a black mark (light style), black tile with a white mark (dark and tinted styles). Menu bar uses the same mark.
- Overview, header, sidebar (favorites, search), bindings diagram/list, selectable logs, port-conflict help, terminal and editor choice, appearance setting, open at login, About window, automatic updates (Sparkle).
- WorkerDock no longer installs dependencies. The "dependencies not installed" banner shows the command with Copy and Open Terminal, and Start is disabled until they are installed.

## M4: Explorer, detection, memory, polish
- Explorer tab embeds Local Explorer in a WKWebView that exists only while the tab is visible and the project is running; Wrangler < 4.82.1 (or Vite plugin < 1.32.0) shows the exact update command for the project's package manager.
- Detects `workerd` processes started from a terminal and matches them to projects by working directory (libproc, no `lsof`).
- Per-project memory (resident size of the whole process group), measured only while the Overview tab is on screen.
- Orphan detection after a crash, with an offer to stop them (guarded against PID reuse).
- README, tests.

## M3: Process manager
- `ProcessManager` actor: `posix_spawn` with its own process group, SIGTERM to the group then SIGKILL after 5s.
- Port allocation from 8787 (inspector from 9230), availability checks, persisted per project.
- "Ready on http://…" is the source of truth for the URL; Vite/custom commands use the first localhost URL printed.
- Log ring buffer (5,000 lines), ANSI stripped, filter / clear / auto-scroll.
- Quit asks before stopping running projects.

## M2: Discovery and config parsing
- Recursive scanner with the required skip list; manual add, hide, remove; rescan; optional FSEvents watching.
- TOML (TOMLKit) / JSON / JSONC parsing; bindings by name only.
- Package manager, Wrangler version, Vite-plugin detection; "dependencies not installed" with Install button.
- Registry persisted as JSON in Application Support.

## M1: Skeleton
- XcodeGen project (macOS 14, sandbox off, local networking allowed).
- Main window (NavigationSplitView), menu bar extra, Settings, login-shell environment resolution with timeout and fallback, Node path override.
