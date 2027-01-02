## Phone notifications

The only automatic pings are the clients' approval hooks (a command or MCP
request waiting for the user to authorise it). Do not send your own pings on
finishing or on needing input (2026-12-11: about a hundred a day had become
noise).

Ping only when the user asks for it in this session ("ping me when done",
"let me know on my phone"), once, at the point they asked for:

- **Claude Code:** `ai-gotify-notify finished Claude` when the requested work
  is complete and verified, or `ai-gotify-notify input Claude` if they asked to
  be told when you are blocked. Use `finished`, not `complete`: the
  background-job worktree guard refuses `complete`.
- **opencode:** the same commands with `OpenCode` in place of `Claude`.
- **Codex:** do not run the publisher from the sandbox. At the very end of that
  final response, append exactly one invisible marker for the native callback:
  `<!-- ai-gotify:complete -->` or `<!-- ai-gotify:input -->`. Never both.
- Notification failure never changes the work result; do not retry or wait.
