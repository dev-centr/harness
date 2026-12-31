<div id="top"></div>

<div align="center">

# Harness

Local multi-agent workspace runtime with persistent task graphs, model routing, cross-worker change notifications, and a browser desk UI.

<a href="https://github.com/dev-centr/harness/graphs/contributors"><img src="https://img.shields.io/github/contributors/dev-centr/harness" alt="Contributors"></a>
<a href="https://github.com/dev-centr/harness/network/members"><img src="https://img.shields.io/github/forks/dev-centr/harness" alt="Forks"></a>
<a href="https://github.com/dev-centr/harness/stargazers"><img src="https://img.shields.io/github/stars/dev-centr/harness" alt="Stars"></a>
<a href="https://github.com/dev-centr/harness/issues"><img src="https://img.shields.io/github/issues/dev-centr/harness" alt="Issues"></a>

[Explore the docs »](https://docs.devcentr.org/tools/agent-rules/agent-harness/)

</div>

## In Plain English

Harness lets you run several AI coding agents together inside one organized local workspace. Every conversation and task is saved right on disk, a router picks which AI model handles each job, and a built-in browser dashboard lets you switch between Linear, Grid, and Tree views without losing track of running workers.

When one worker edits a file or shared interface, Harness automatically sends a compact change notice (a **subscriber mailbox** digest) to the other workers watching that file—so coworkers don't step on each other's changes or waste turns re-reading everything from scratch.

## How It Works (Technical)

Harness is **D only**, enables **tgc** (thread-local GC) by default, persists its node graph on disk, and uses **Mixr** for model routing.

| Phase | Ships |
| --- | --- |
| **v0** | `graph.json`, per-node `meta.json` + `chat.jsonl`, orchestrator metathread, CLI |
| **v0.5** | Mixr on-device + suppress lists; `/api/health`, OpenAI-compat stub, `/api/provider/*` for t3code |
| **v1** | Mixr router, wait-graph (`warn` default), HTTP desk (`harness serve`) |
| **v2** | Temporal layout engine — scrubber, fade, heatmap, scoped bookmarks |
| **desk PM** | Status colors for `awaiting_user` / failed; **Mark completed** + **Archive** (`POST /api/hide`) |
| **desk views** | **Linear** / **Grid** / **Tree** — discussion vs workers separation; fork drill-in for full node transcript |
| **plan queue** | Cross-cutting **plan-stack** dock (`GET /api/plan-queue`) — ETA-sized speculative waits; not a 4th view mode |
| **env guard** | Automatic Windows `PATH` truncation detection & process repair on launch; desk alert banner + `GET /api/env-health` linking to [Windows PATH truncation docs](https://docs.devcentr.org/general-knowledge/reference/windows-path-truncation/) |
| **session** | Shared control plane: sibling threads, `harness serve` `/api/session/*`, `harness mcp`, `harness acp` |
| **mailbox** | Per-object subscriber mailboxes, atomic WAL-backed `commit_delta` with CAS, coalesced latent digests vs. urgent wakeups, and micro-batch warning policy ([spec](docs/subscriber-mailbox-spec.adoc)) |
| **tool blobs** | Binary framed `HTB1` tool-call/tool-output compression with 48h uncompressed retention, switchable `zstd` (1–3 + dictionaries) or `lz4` (`lz4_decompress_safe`, 0–12 fast/HC), OpenCL GPU batch decompression with CPU fallback, follow-up context stripping, and real-data benchmark suite ([spec](docs/tool-call-compression.adoc)) |

## Contents

- [In Plain English](#in-plain-english)
- [How It Works (Technical)](#how-it-works-technical)
- [Changelog](#changelog)
- [Build](#build)
- [Quick start](#quick-start)
- [Disk layout](#disk-layout)
- [Harness configuration](#harness-configuration)
- [Architecture](#architecture)
- [Session control](#session-control)
- [Built with](#built-with)

## Changelog

See [CHANGELOG.adoc](CHANGELOG.adoc).

<p align="right">(<a href="#top">back to top</a>)</p>

## Build

Requires [DUB](https://dub.pm/) and LDC/DMD. Thread-local GC via dependency on [`dlang-supplemental/tgc`](../../dlang-supplemental/tgc) (`Tgc_default` → `--DRT-gcopt=gc:tgc` embedded in the binary).

```powershell
cd $env:CODE_ROOT\github.com\dev-centr\harness
dub build
dub test
```

<p align="right">(<a href="#top">back to top</a>)</p>

## Quick start

```powershell
.\harness.exe init .\my-chat
.\harness.exe spawn .\my-chat --parent=coordinator --type=task --title=docs-sync --model=grok-4.7-high
.\harness.exe serve .\my-chat --port=8765
```

Open http://127.0.0.1:8765 for the desk UI. Toggle **Linear**, **Grid**, or **Tree** in the shell bar — discussion chat stays in the main panel; task workers live in the workers region (or the tree canvas in Tree mode). The timeline scrubber and **plan-stack** dock work in every mode (start [plan-stackd](https://github.com/dev-centr/plan-stack) on `:17358` for live queues).

<p align="right">(<a href="#top">back to top</a>)</p>

## Disk layout

Matches [actor-model-agentic-ui](https://docs.devcentr.org/tools/agent-rules/actor-model-agentic-ui/):

```
$CHAT_ROOT/
  graph.json
  storage_policy.json
  tool_dict.zstdict
  dicts/{dict_id}.zstdict
  orchestrator/meta.jsonl
  nodes/{id}/meta.json
  nodes/{id}/chat.jsonl
  nodes/{id}/tool_blobs.bin
  timeline/bookmarks.jsonl
```

<p align="right">(<a href="#top">back to top</a>)</p>

## Harness configuration

Set `HARNESS_NAME = harness` in `$CODE_ROOT/harness.md`.

Parallel / swarm close-out (see agent-rules `general/parallel-git-closeout.md`):

```text
GIT_CLOSEOUT = coordinator-batch
```

Task nodes spawn with `gitCloseout=coordinator-batch` and a system brief: **commit locally, do not push**; the coordinator batches push after the wave.

<p align="right">(<a href="#top">back to top</a>)</p>

## Architecture

- **Primary agent doors:** one-shot CLI (`init`, `spawn`, `prompt`, `steer`, `peek`, `wait`, `approve`, `complete` returning JSON) + [`skills/harness/SKILL.md`](skills/harness/SKILL.md), and `harness acp` (Agent Client Protocol v2) calling `/api/session/*` on `harness serve`.
- **Legacy MCP fallback:** `harness mcp` (stdio) stays available only for shell-less MCP callers; local shell harnesses should use the CLI + Skill directly to avoid schema/daemon overhead.
- **tgc:** per-thread heaps; collections do not stop-the-world sibling threads — fits actor swarms + `@nogc` workers.
- **Discovery vs routing:** [Open Provider Registry / UniProvider](https://github.com/dev-centr/uniprovider) finds endpoints; **Mixr** chooses models. Prefer OPR manifests over hard-coding a single local runner brand.

<p align="right">(<a href="#top">back to top</a>)</p>

## Session control

Sibling threads and other harnesses use one verb set. A call returns when the graph has accepted it. `prompt` returns `nodeId` and `turnId` and leaves the turn `running` until `steer`, `interrupt`, `cancel`, or `complete`.

A node may control itself and its descendants. It may prompt an ancestor, and it may not cancel that ancestor. Callers from outside the graph use an id that starts with `ext:`.

```powershell
.\harness.exe prompt .\my-chat --node=coordinator --text="sync the docs"
.\harness.exe mcp .\my-chat
.\harness.exe acp .\my-chat
```

`spawn` accepts `model` and `styleMode`. The node stores the matched profile, and the child transcript starts with a prose brief from `catalogs/model-style-profiles.sdl` in agent-rules. That paragraph replaces host stock writing-style guidelines. Safety and harness rendering stay. An explicit model replaces the Mixr pick.

`harness mcp` is the tool door (`harness_list`, `harness_peek`, `harness_spawn`, `harness_prompt`, `harness_steer`, `harness_interrupt`, `harness_wait`, `harness_approval`, `harness_approve`, `harness_complete`). `harness_spawn` takes `model` and `styleMode`. `harness acp` is the editor door: `session/new`, `session/prompt`, `session/cancel`. The agent-bus profile for this release maps those MCP tools as `layer=mcp`.

<p align="right">(<a href="#top">back to top</a>)</p>

## Built with

**Runtime**

- [D](https://dlang.org/) — native implementation
- [tgc](https://github.com/dlang-supplemental/tgc) — thread-local garbage collection

**Interface**

- Browser-native HTML, CSS, and JavaScript — local desk UI

<p align="right">(<a href="#top">back to top</a>)</p>

## Observed producing identity

See [Who produced each event](docs/who-produced-each-event.adoc) for per-message/edit identity and explicit Git AI mapping, separate from planned routing.
