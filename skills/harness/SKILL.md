---
name: harness
description: >-
  Use when creating, inspecting, spawning, prompting, steering, or waiting on
  actor-graph nodes in DevCentr `harness` via CLI or ACP.
---

# DevCentr Harness CLI & ACP

Drive `harness` through its one-shot CLI (`--json`) or Agent Client Protocol (`harness acp`) instead of registering `harness mcp` in local shell-capable harnesses.

## Commands

```powershell
# Initialize, spawn, prompt, complete with status, and inspect actor graph
harness init .\my-chat
harness spawn .\my-chat --parent=coordinator --type=task --title=docs-sync --model=grok-4.7-high
harness prompt .\my-chat --node=coordinator --text="sync the docs"
harness complete .\my-chat --node=coordinator --turn-status=needs_followup --summary="awaiting confirmation"
harness statuses
harness peek .\my-chat --node=coordinator
harness steer .\my-chat --node=coordinator --text="focus on reference docs"

# Serve local desk HTTP + /api/session/*
harness serve .\my-chat --port=8765

# Editor Agent Client Protocol v2
harness acp .\my-chat
```

## Notes

- One-shot CLI subcommands emit JSON and exit without holding background MCP stdio processes open.
- Reserve `harness mcp` strictly for legacy/shell-less MCP callers.
