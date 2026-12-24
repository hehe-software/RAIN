# Testing your local web apps with Rain instead of Chrome

An agent connected to Rain (Claude Code, Codex, or any MCP client) can test a web app you run on this
Mac the way it would with Puppeteer. It loads the app, waits on selectors, clicks and types, checks
the DOM with scripts, reads console errors and requests, and takes a picture. It does all of that in
a Rain **test tab** (one WKWebView), with no Chrome and no node. On one animated web app a test tab
adds about 190 MB to a running Rain, against 352 MB for headless Chrome with Puppeteer.

## Set up once

1. **Turn agents on.** In Rain ▸ Settings ▸ Agents, turn on **Let coding agents use Rain**
   (Touch ID or your password).
2. **Add the agent.** Choose Add Agent ▸ Claude Code, pick a profile, and copy the command Rain
   shows. Paste it into a terminal:

   ```sh
   claude mcp add --scope user rain -- /usr/bin/nc -U "<the socket path Rain shows>"
   ```

   For Codex it is `codex mcp add rain -- /usr/bin/nc -U "<path>"`.
3. **Check the test switch.** Under **Testing Local Sites**, **Let agents test sites on this Mac**
   is on by default. Test tabs open `localhost`, `127.0.0.1`, `[::1]`, and any name ending
   `.localhost` or `.test`. To test another host you run (`myapp.internal`, `*.dev.example`), add it
   in the list; adding one asks for Touch ID.

On an agent's first call, Rain asks you in a small panel at the top right. **Always allow** remembers
Claude Code and Codex for their own session, and test tabs come with it.

## Ask for a test

Start your dev server (for example `vite dev --port 4317`), then tell the agent something like:

> Test the grid view toggle on http://localhost:4317 in Rain: open it in a test tab, click the grid
> view button, check the cards rearrange, and tell me about any console errors. Don't use Puppeteer.

The agent's calls look like this:

| Step | Tool call |
| --- | --- |
| Load | `open_test_tab {url: "http://localhost:4317/"}` → `{page: "p1", status: 200, console_errors: 0}` |
| Wait | `wait_for {page: "p1", selector: "button.grid-toggle", state: "visible"}` |
| Act | `click {page: "p1", selector: "button.grid-toggle"}` |
| Settle | `wait_for {page: "p1", expression: "document.body.classList.contains('grid')"}` or `wait_for {page: "p1", idle: true}` |
| Assert | `evaluate {page: "p1", script: "return document.querySelectorAll('.card').length"}` → `{value: 24}` |
| Errors | `console {page: "p1", kinds: ["error", "pageerror", "rejection", "resource_error"]}` |
| Requests | `network {page: "p1", failed_only: true}` |
| Picture | `screenshot {page: "p1"}` |
| Clean up | `close_tab {page: "p1"}`, or `reset_test_data` for fresh cookies and storage |

Every result from a test tab carries `console_errors`, so the agent notices an error without asking.

## What's there

| Puppeteer | Rain |
| --- | --- |
| `browser.newPage()` in a fresh context | `open_test_tab` (`width`, `height`, `color_scheme: "dark"`) |
| `page.goto`, `reload({ignoreCache})` | `navigate {url}`, `navigate {history: "reload", bypass_cache: true}` |
| `page.evaluate(fn, args)` | `evaluate {script, args}`: an expression, or a function body with `return` and `await` |
| `page.click(sel)`, `type`, `select` | `click`, `type`, `select_option` with `page` + `selector` (+ `nth`) |
| `waitForSelector`, `waitForFunction`, `networkidle0` | `wait_for` with `selector` + `state`, `expression`, or `idle` |
| `page.on('console')`, `on('pageerror')` | `console`: logs, errors, uncaught errors, rejections, failed images, scripts and styles |
| `page.on('response')` | `network`: the document's status, plus every fetch and XHR with status, timing or failure |
| `page.screenshot()` | `screenshot` (the visible area) |
| `browserContext.close()` | `reset_test_data` |
| dialogs | alerts are accepted; `answer_dialog` answers a confirm or prompt a click raised |

Not yet: full-page and element pictures, hover and drag, ⌘ shortcuts, iframes, request mocking,
offline mode, CPU or network throttling, file uploads.

## The rules Rain keeps

- **This Mac only.** A test tab's page only ever comes from an address on this Mac. Rain cancels a
  link, redirect or script that would take the tab to the web before a byte goes there. Images,
  scripts and fetches your app itself makes still reach other hosts, with the tab's empty cookies.
- **Its own cookies.** Each agent connection's test tabs share one empty set of cookies and storage,
  never your sign-ins.
- **Out of sight.** Test tabs aren't in your sidebar. While a test runs, they draw into a
  2-point, 1 % window in the corner of the screen, so animations (GSAP, Lenis, three.js) run as they
  would on screen. Nothing shows, and your focus never moves.
- **They close** when the agent disconnects, after 10 minutes unused, or when you choose **Stop** in
  the bolt menu in the menu bar.
- **Scripts and selectors** work only in test tabs. They never work in the agent's own session or
  in your tabs.
- **The log.** Settings ▸ Agents ▸ Activity lists each call with the host and port. It never keeps
  the script, the page or what the console said.

## When something goes wrong

- **`not_local`:** the address isn't on this Mac. Add its host under Testing Local Sites.
- **A `timeout` whose hint says the screen is locked or asleep:** animations only run while the
  display is awake.
- **`script_timeout`:** the script ran past its timeout (5 s by default, at most 30). Rain closed the
  tab, because a page stuck in a loop can't be stopped any other way. Open it again.
- **`test_kit_off`:** turn on Let agents test sites on this Mac.
- **The menu-bar bolt** shows what an agent is testing ("Testing localhost:4317 — 1 test tab") and
  has Stop.
