# rails-mcp

A single-file, stdlib-only MCP (Model Context Protocol) stdio server that gives
Claude Code a rails-console-like view into a Rails app. It boots the app once
per session (in the background), then answers ActiveRecord queries instantly —
no `rails runner` boot cost per question.

Because it depends only on the Ruby stdlib (`json`, `stringio`, `timeout`), it
runs under any app's bundle with **zero Gemfile changes**.

## Install

Register it per project (local scope — stored in your user config, not the repo):

```sh
cd /path/to/your/rails/app
claude mcp add rails-console -- bundle exec ruby /path/to/rails-mcp/rails_console_mcp.rb
```

Claude Code launches stdio servers with the project root as cwd, so
`bundle exec` resolves that app's Gemfile and asdf resolves its Ruby version.

## Tools

- **`query(code)`** — read-only eval. Writes are blocked at the ActiveRecord
  adapter level (`while_preventing_writes`) *and* everything runs inside a
  transaction that is always rolled back. Allowlist this one.
- **`execute(code)`** — eval with writes allowed and committed. Keep this one
  on always-ask; it being a separate MCP tool is what makes Claude Code prompt
  for it independently.

Shared semantics:

- The last expression's value is returned via `#inspect`; `puts` output is
  captured and included.
- Each call evaluates in a fresh binding — no local variables persist between
  calls.
- Code changes on disk are picked up automatically before each call (mtime
  polling over the app's Zeitwerk autoload dirs; the app's own evented file
  watcher doesn't fire reliably in a headless process).
- Errors return class, message, and a trimmed backtrace so the model can
  self-correct.

## Safety

- Refuses to boot when `RAILS_ENV=production` (defaults to `development`).
- Eval timeout: 30s, override with `RAILS_MCP_TIMEOUT`.
- Large results are truncated (~5000 chars per section).

## Limitations / trade-offs

- One Rails process per Claude Code session (about the memory cost of a dev
  console).
- The first tool call blocks until Rails finishes booting.
- `Timeout` interrupting a long query can leave that DB connection in a bad
  state; worst case, restart the MCP server (`/mcp` in Claude Code).
- `ActiveRecord::Base.transaction`/`while_preventing_writes` cover the primary
  database; multi-DB apps writing through other connection classes are not
  fully guarded.
