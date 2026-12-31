/**
 * Harness desk — discussion vs work separation + three view modes.
 *
 * UX contract:
 * 1. Main chat = discussion cadence only (coordinator + discussion nodes via /api/nodes/{id}/chat).
 *    Worker tool noise must NOT appear here — tasks never load into main-lines.
 * 2. Workers panel = task tiles (status + summary mailbox). Full transcript in fork on drill-in.
 * 3. Temporal scrubber = cross-cutting; scope global|node:*; not a fourth primary mode.
 * 4. View modes: linear | grid | tree (body[data-view]).
 */

let selectedDiscussionId = 'coordinator';
let forkNodeId = null;
let viewMode = 'linear';
let graphData = { nodes: [], graph: { root: 'coordinator' } };
let temporalAt = null;
let activeStatusFilter = null;

const $ = (id) => document.getElementById(id);

const DISCUSSION_TYPES = new Set(['coordinator', 'discussion', 'disambiguation']);
const STATUS_STRIP = {
  linear: 'Linear — discussion in center, compact worker strip.',
  grid: 'Grid — spatial task tiles; discussion stays visible.',
  tree: 'Tree — spawn/dependency canvas; click node to fork.',
};

const TRIAGE_ORDER = [
  'needs_approval',
  'needs_clarification',
  'quota_limited',
  'blocked',
  'verification_failed',
  'failed',
  'needs_followup',
  'needs_review',
  'in_progress',
  'waiting_external',
  'completed',
  'deferred',
  'handoff',
];

const STATUS_ICONS = {
  reply:
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M6.5 4L2.5 8l4 4"/><path d="M2.5 8h6.5a4 4 0 0 1 4 4v.5"/></svg>',
  question:
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><circle cx="8" cy="8" r="6"/><path d="M6.2 6.3a2 2 0 1 1 2.9 1.8c-.7.4-1.1.8-1.1 1.6"/><circle cx="8" cy="11.7" r="0.5" fill="currentColor" stroke="none"/></svg>',
  shield:
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M8 2l5 2v4c0 3.2-2.1 5.4-5 6.3-2.9-.9-5-3.1-5-6.3V4l5-2z"/><path d="M8 5.5v3"/><circle cx="8" cy="10.7" r="0.5" fill="currentColor" stroke="none"/></svg>',
  eye:
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M1.5 8s2.5-4.5 6.5-4.5S14.5 8 14.5 8 12 12.5 8 12.5 1.5 8 1.5 8z"/><circle cx="8" cy="8" r="2"/></svg>',
  spinner:
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><circle cx="8" cy="8" r="5.5" opacity="0.25"/><path d="M8 2.5a5.5 5.5 0 0 1 5.5 5.5"/></svg>',
  hourglass:
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M4.5 2.5h7"/><path d="M4.5 13.5h7"/><path d="M5 2.5c0 3 3 3.5 3 5.5s-3 2.5-3 5.5"/><path d="M11 2.5c0 3-3 3.5-3 5.5s3 2.5 3 5.5"/></svg>',
  ban:
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><circle cx="8" cy="8" r="5.8"/><path d="M4 12L12 4"/></svg>',
  gauge:
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M3 11.5a5.5 5.5 0 1 1 10 0"/><path d="M8 10.5L5.2 7.7"/><path d="M12.2 6.5l-1.1.8"/><circle cx="8" cy="10.5" r="0.7" fill="currentColor" stroke="none"/></svg>',
  bug:
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M6 4.2L4.8 2.6"/><path d="M10 4.2L11.2 2.6"/><path d="M5.7 5.7a2.3 2.3 0 0 1 4.6 0"/><ellipse cx="8" cy="9.2" rx="3.2" ry="3.8"/><path d="M8 6.2v6.6"/><path d="M2.2 6.8h2.5"/><path d="M2 9.2h2.7"/><path d="M2.4 11.6h2.5"/><path d="M11.3 6.8h2.5"/><path d="M11.3 9.2H14"/><path d="M11.1 11.6h2.5"/></svg>',
  pause:
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><rect x="4" y="3.5" width="2.8" height="9" rx="0.8"/><rect x="9.2" y="3.5" width="2.8" height="9" rx="0.8"/></svg>',
  handoff:
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M3 10V5.5a2 2 0 0 1 2-2h7.5"/><path d="M9.5 1.5L13 4.5l-3.5 3"/><path d="M3 12.5h6"/></svg>',
  check:
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><circle cx="8" cy="8" r="5.8"/><path d="M5.4 8.2l1.8 1.8 3.4-3.7"/></svg>',
  x:
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><circle cx="8" cy="8" r="5.8"/><path d="M5.8 5.8l4.4 4.4"/><path d="M10.2 5.8l-4.4 4.4"/></svg>',
  dot:
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><circle cx="8" cy="8" r="3.2" fill="currentColor" opacity="0.7"/></svg>',
};

const BUILTIN_TURN_STATUSES = [
  { id: 'needs_approval', label: 'Needs approval', description: 'Plan, destructive action, or gated step ready; waiting on human sign-off.', category: 'attention', icon: 'shield', color: '#f5b841' },
  { id: 'needs_clarification', label: 'Needs clarification', description: 'Ambiguous or missing info; posed specific question(s) before proceeding.', category: 'attention', icon: 'question', color: '#7dd3fc' },
  { id: 'quota_limited', label: 'Quota limited', description: 'Model, API, or usage quota/rate limit reached; paused until reset or rerouted to another model/harness.', category: 'attention', icon: 'gauge', color: '#f97316' },
  { id: 'blocked', label: 'Blocked', description: 'Hard blocker (missing creds, env error, CLA/permissions, conflict) needing intervention.', category: 'attention', icon: 'ban', color: '#e87a7a' },
  { id: 'verification_failed', label: 'Verification failed', description: 'Build, test, lint, or verification check failed (bug/regression); needs a fix or investigation.', category: 'attention', icon: 'bug', color: '#f43f5e' },
  { id: 'failed', label: 'Failed (error)', description: 'Major/unrecoverable runtime error (tool crash, malformed command, invalid state, or aborted execution).', category: 'terminal', icon: 'x', color: '#e05a5a' },
  { id: 'needs_followup', label: 'Needs follow-up', description: "Answered or progressed; expects user's next turn or follow-up.", category: 'attention', icon: 'reply', color: '#6eb5ff' },
  { id: 'needs_review', label: 'Ready for review', description: 'Deliverable ready for human inspection/verification before closing thread.', category: 'attention', icon: 'eye', color: '#b794f6' },
  { id: 'in_progress', label: 'In progress', description: 'Partial checkpoint; more autonomous steps remain on this thread.', category: 'active', icon: 'spinner', color: '#e8a54b' },
  { id: 'waiting_external', label: 'Waiting (external)', description: 'Waiting on CI, sibling node, timer, upstream PR/issue, or external service.', category: 'waiting', icon: 'hourglass', color: '#5cc8d7' },
  { id: 'completed', label: 'Completed', description: 'Thread goal fully satisfied and verified; no further turns needed.', category: 'terminal', icon: 'check', color: '#5ecf9a' },
  { id: 'deferred', label: 'Deferred', description: 'Intentionally parked or snoozed for later; not complete, not urgent.', category: 'parked', icon: 'pause', color: '#9aa3ad' },
  { id: 'handoff', label: 'Handed off', description: 'Delegated or branched to a child node, another harness, or human task list.', category: 'parked', icon: 'handoff', color: '#6cd4b8' },
];

let turnStatusList = [...BUILTIN_TURN_STATUSES];
let statusWireFormat = 'HARNESS_STATUS: {"status":"<id>","reason":"<short 1-line summary>"}';

const NODE_STATUS_FALLBACKS = {
  awaiting_user: { id: 'awaiting_user', label: 'Needs you', description: 'Waiting on user input.', category: 'attention', icon: 'reply', color: '#6eb5ff' },
  running: { id: 'running', label: 'Working', description: 'Node is actively running.', category: 'active', icon: 'spinner', color: '#e8a54b' },
  done: { id: 'done', label: 'Completed', description: 'Node finished.', category: 'terminal', icon: 'check', color: '#5ecf9a' },
  blocked: { id: 'blocked', label: 'Blocked', description: 'Node is blocked.', category: 'attention', icon: 'ban', color: '#e87a7a' },
  failed: { id: 'failed', label: 'Failed', description: 'Node failed.', category: 'terminal', icon: 'x', color: '#e05a5a' },
  idle: { id: 'idle', label: 'Idle', description: 'No active turn.', category: 'parked', icon: 'dot', color: '#9aa3ad' },
};

const STATUS_META = {};
function rebuildStatusMeta(list) {
  Object.keys(STATUS_META).forEach((k) => delete STATUS_META[k]);
  Object.entries(NODE_STATUS_FALLBACKS).forEach(([k, v]) => { STATUS_META[k] = v; });
  list.forEach((s) => { STATUS_META[s.id] = s; });
}
rebuildStatusMeta(turnStatusList);

async function api(path, opts = {}) {
  const res = await fetch(path, {
    headers: { 'Content-Type': 'application/json' },
    ...opts,
  });
  return res.json();
}

function esc(s) {
  return String(s)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;');
}

function effectiveStatus(node) {
  if (!node) return 'idle';
  return node.turnStatus || node.status || 'idle';
}

function statusInfo(key) {
  const k = key || 'idle';
  return STATUS_META[k] || {
    id: k,
    label: k.charAt(0).toUpperCase() + k.slice(1).replace(/_/g, ' '),
    description: '',
    category: 'parked',
    icon: 'dot',
    color: '#9aa3ad',
  };
}

function statusLabel(s) {
  return statusInfo(s).label;
}

function statusIconHtml(key, { title = '', ariaLabel = '' } = {}) {
  const info = statusInfo(key);
  const svg = STATUS_ICONS[info.icon] || STATUS_ICONS.dot;
  const tip = title || info.label;
  const aria = ariaLabel ? ` role="img" aria-label="${esc(ariaLabel)}"` : ' aria-hidden="true"';
  return `<span class="status-icon status-is-${esc(info.id)} icon-${esc(info.icon)}" data-category="${esc(info.category)}" style="--status-color:${esc(info.color)}" title="${esc(tip)}"${aria}>${svg}</span>`;
}

function statusBadgeHtml(key, reason = '') {
  const info = statusInfo(key);
  const tip = reason ? `${info.label} — ${reason}` : (info.description || info.label);
  return `<span class="status-badge status-is-${esc(info.id)}" data-category="${esc(info.category)}" style="--status-color:${esc(info.color)}" title="${esc(tip)}">${statusIconHtml(info.id, { title: tip })}<span class="status-badge-label">${esc(info.label)}</span></span>`;
}

function lineStatusPillHtml(line) {
  if (!line || !line.turn_status) return '';
  const info = statusInfo(line.turn_status);
  const reason = line.turn_status_reason ? ` <span class="line-status-reason">— ${esc(line.turn_status_reason)}</span>` : '';
  return `<div class="line-status-pill status-is-${esc(info.id)}" data-category="${esc(info.category)}" style="--status-color:${esc(info.color)}">${statusIconHtml(info.id, { title: info.label })}<span>${esc(info.label)}</span>${reason}</div>`;
}

function renderStatusLegend() {
  const grid = $('status-legend-grid');
  if (grid) {
    grid.innerHTML = turnStatusList
      .map(
        (s) => `<div class="status-legend-item" data-category="${esc(s.category)}" style="--status-color:${esc(s.color)}">
          <div class="status-legend-item-head">
            ${statusIconHtml(s.id, { ariaLabel: s.label })}
            <strong class="status-legend-label">${esc(s.label)}</strong>
            <span class="status-category-pill">${esc(s.category)}</span>
          </div>
          <code class="status-legend-id">${esc(s.id)}</code>
          <p class="status-legend-desc">${esc(s.description)}</p>
        </div>`,
      )
      .join('');
  }
  const wire = $('status-legend-wire');
  if (wire) wire.textContent = statusWireFormat;

  const sel = $('fork-status-select');
  if (sel) {
    const current = sel.value;
    sel.innerHTML =
      '<option value="">Set status…</option>' +
      turnStatusList
        .map((s) => `<option value="${esc(s.id)}">${esc(s.label)} (${esc(s.id)})</option>`)
        .join('');
    if (current) sel.value = current;
  }
}

function renderStatusSummary(nodes) {
  const box = $('status-summary');
  if (!box) return;
  const visible = (nodes || []).filter((n) => !n.hidden);
  const counts = {};
  visible.forEach((n) => {
    const k = effectiveStatus(n);
    counts[k] = (counts[k] || 0) + 1;
  });

  const keys = Object.keys(counts).sort((a, b) => {
    const ia = TRIAGE_ORDER.indexOf(a);
    const ib = TRIAGE_ORDER.indexOf(b);
    const ra = ia === -1 ? 99 : ia;
    const rb = ib === -1 ? 99 : ib;
    return ra - rb || a.localeCompare(b);
  });

  box.innerHTML = keys
    .map((k) => {
      const info = statusInfo(k);
      const isActive = activeStatusFilter === k;
      return `<button type="button" class="status-chip status-is-${esc(info.id)}${isActive ? ' is-active' : ''}"
        data-status="${esc(k)}" data-category="${esc(info.category)}" style="--status-color:${esc(info.color)}"
        aria-pressed="${isActive ? 'true' : 'false'}"
        title="${esc(isActive ? `Clear filter: ${info.label}` : `Filter by ${info.label}`)}">
        ${statusIconHtml(info.id, { title: info.label })}
        <span class="status-chip-count">${counts[k]}</span>
      </button>`;
    })
    .join('');

  box.querySelectorAll('.status-chip').forEach((btn) => {
    btn.addEventListener('click', () => {
      const key = btn.dataset.status;
      activeStatusFilter = activeStatusFilter === key ? null : key;
      renderStatusSummary(graphData.nodes);
      renderDiscussionNav(graphData.nodes);
      renderWorkers(graphData.nodes);
      if (viewMode === 'tree') renderTree(graphData.nodes);
    });
  });
}

function isFilteredOut(node) {
  if (!activeStatusFilter) return false;
  return effectiveStatus(node) !== activeStatusFilter;
}

function formatBytes(n) {
  const b = Number(n) || 0;
  if (b < 1024) return `${b} B`;
  if (b < 1024 * 1024) return `${(b / 1024).toFixed(1)} KB`;
  return `${(b / (1024 * 1024)).toFixed(2)} MB`;
}

function chatLineHtml(l) {
  if (l && l.tool_blob && l.tool_blob.blob_id) {
    const tb = l.tool_blob;
    const kind = l.event_kind || 'tool_output';
    const tool = l.tool_name || 'tool';
    const raw = Number(tb.raw_bytes) || 0;
    const comp = Number(tb.compressed_bytes) || 0;
    const pct = raw > 0 ? Math.round(((raw - comp) / raw) * 100) : 0;
    const summary = l.summary ? ` <span class="tool-blob-summary">— ${esc(l.summary)}</span>` : '';
    const expanded = l.tool_blob_expanded && l.text
      ? `<pre class="tool-blob-body">${esc(l.text)}</pre>`
      : `<div class="tool-blob-body-slot" data-blob-id="${esc(tb.blob_id)}"></div>`;
    return `<li class="is-${esc(l.role)} is-tool-blob">
      <div class="tool-blob-pill">
        <span class="tool-blob-kind">${esc(kind)}</span>
        <strong>${esc(tool)}</strong>
        <span class="tool-blob-codec">${esc(tb.codec || 'zstd')}</span>
        <span class="tool-blob-size">${formatBytes(raw)} → ${formatBytes(comp)} (${pct}% saved)</span>
        ${summary}
        <button type="button" class="tool-blob-expand" data-blob-id="${esc(tb.blob_id)}">${l.tool_blob_expanded ? 'Expanded' : 'Expand'}</button>
      </div>
      ${expanded}
    </li>`;
  }
  if (l && (l.event_kind === 'tool_call' || l.event_kind === 'tool_output')) {
    const tool = l.tool_name || 'tool';
    const label = l.summary ? `${l.event_kind} · ${tool} — ${l.summary}` : `${l.event_kind} · ${tool}`;
    return `<li class="is-${esc(l.role)} is-tool-hot"><span class="tool-blob-kind">${esc(label)}</span><pre class="tool-blob-body">${esc(l.text)}</pre></li>`;
  }
  return `<li class="is-${esc(l.role)}"><span class="line-text">${esc(l.text)}</span>${lineStatusPillHtml(l)}</li>`;
}

/** Discussion cadence lines only — hide system/worker/tool scrap from main panel. */
function isDiscussionLine(line) {
  if (line.role === 'system') return false;
  if (line.event_kind === 'tool_call' || line.event_kind === 'tool_output') return false;
  return true;
}

function discussionNodes(nodes) {
  return nodes
    .filter((n) => !n.hidden && DISCUSSION_TYPES.has(n.type))
    .sort((a, b) => {
      if (a.type === 'coordinator') return -1;
      if (b.type === 'coordinator') return 1;
      return (a.title || a.id).localeCompare(b.title || b.id);
    });
}

function taskNodes(nodes) {
  return nodes.filter((n) => n.type === 'task' && !n.hidden);
}

function setViewMode(mode) {
  viewMode = mode;
  document.body.dataset.view = mode;
  document.querySelectorAll('.view-mode-btn').forEach((btn) => {
    btn.classList.toggle('is-active', btn.dataset.view === mode);
  });
  $('workers-panel').hidden = viewMode === 'tree';
  $('tree-panel').hidden = viewMode !== 'tree';
  $('status-strip').textContent = STATUS_STRIP[mode] || '';
  renderWorkers(graphData.nodes);
  if (viewMode === 'tree') renderTree(graphData.nodes);
}

function renderDiscussionNav(nodes) {
  const list = $('discussion-list');
  const items = discussionNodes(nodes);
  list.innerHTML = items
    .map((n) => {
      const st = effectiveStatus(n);
      const info = statusInfo(st);
      const tip = n.turnStatusReason ? `${info.label} — ${n.turnStatusReason}` : info.label;
      const attn = info.category === 'attention' ? ' is-attention' : '';
      const dim = isFilteredOut(n) ? ' is-filtered-out' : '';
      return `<li>
        <button type="button" class="discussion-item${selectedDiscussionId === n.id ? ' is-active' : ''}${attn}${dim}"
          data-id="${esc(n.id)}" data-turn-status="${esc(st)}" data-status-category="${esc(info.category)}"
          style="--status-color:${esc(info.color)}">
          <span class="type-badge type-${esc(n.type)}">${esc(n.type)}</span>
          <span class="discussion-item-title">${esc(n.title || n.id)}</span>
          ${statusIconHtml(st, { title: tip, ariaLabel: tip })}
        </button>
      </li>`;
    })
    .join('');

  list.querySelectorAll('.discussion-item').forEach((btn) => {
    btn.addEventListener('click', () => loadDiscussionChat(btn.dataset.id));
  });
}

async function loadDiscussionChat(nodeId) {
  let node = graphData.nodes.find((n) => n.id === nodeId);
  if (!node) {
    node = graphData.nodes.find((n) => n.type === 'coordinator');
    nodeId = node?.id || 'coordinator';
  }
  selectedDiscussionId = nodeId;
  if (!node) return;

  const st = effectiveStatus(node);
  const reason = node.turnStatusReason ? ` <span class="chat-status-reason" title="${esc(node.turnStatusReason)}">${esc(node.turnStatusReason)}</span>` : '';
  $('chat-title').textContent = node.title || node.id;
  $('thread-meta').innerHTML = `<span class="chat-type-label">${esc(node.type)}</span> ${statusBadgeHtml(st, node.turnStatusReason)}${reason}`;
  $('main-input').placeholder = `Message ${node.title || node.id}…`;

  const { lines } = await api(`/api/nodes/${nodeId}/chat`);
  $('main-lines').innerHTML = (lines || [])
    .filter(isDiscussionLine)
    .map(chatLineHtml)
    .join('');

  renderDiscussionNav(graphData.nodes);
}

function taskCardHtml(t, opacities = {}) {
  const op = opacities[t.id] ?? 1;
  const st = effectiveStatus(t);
  const info = statusInfo(st);
  const dim = isFilteredOut(t) ? ' is-filtered-out' : '';
  const summaryText = t.turnStatusReason || t.summary || '';
  return `<button type="button" class="task-card status-${esc(t.status)}${forkNodeId === t.id ? ' is-selected' : ''}${dim}"
    data-id="${esc(t.id)}" data-turn-status="${esc(st)}" data-status-category="${esc(info.category)}"
    style="opacity:${isFilteredOut(t) ? Math.min(op, 0.28) : op};--status-color:${esc(info.color)}" role="listitem">
    <span class="task-title">${esc(t.title || t.id)}</span>
    <span class="task-summary">${esc(summaryText)}</span>
    <span class="task-foot">
      ${statusBadgeHtml(st, t.turnStatusReason)}
      ${t.mixrModel ? `<span class="task-model" title="${esc(t.mixrReason || '')}">· ${esc(t.mixrModel.split('/').pop())}</span>` : ''}
    </span>
  </button>`;
}

function renderWorkers(nodes, opacities = {}) {
  const tasks = taskNodes(nodes);
  const grid = $('workers-grid');
  grid.innerHTML = tasks.map((t) => taskCardHtml(t, opacities)).join('');

  grid.querySelectorAll('.task-card').forEach((btn) => {
    btn.addEventListener('click', () => openFork(btn.dataset.id));
  });

  const running = tasks.filter((t) => t.status === 'running').length;
  $('run-chip').textContent = tasks.length ? `${running} of ${tasks.length} running` : 'coordinator';
  $('workers-meta').textContent = `${tasks.length} task${tasks.length === 1 ? '' : 's'}`;
}

function buildChildrenMap(nodes) {
  const byId = Object.fromEntries(nodes.map((n) => [n.id, n]));
  const children = {};
  nodes.forEach((n) => {
    children[n.id] = (n.spawned || []).filter((id) => byId[id] && !byId[id].hidden);
  });
  return { byId, children };
}

function renderTree(nodes) {
  const root = graphData.graph?.root || 'coordinator';
  const { byId, children } = buildChildrenMap(nodes);
  if (!byId[root]) return;

  const depths = [];
  const depthOf = {};
  const queue = [{ id: root, depth: 0 }];
  while (queue.length) {
    const { id, depth } = queue.shift();
    if (depthOf[id] != null) continue;
    depthOf[id] = depth;
    if (!depths[depth]) depths[depth] = [];
    depths[depth].push(id);
    (children[id] || []).forEach((cid) => queue.push({ id: cid, depth: depth + 1 }));
  }

  const columns = $('tree-columns');
  columns.innerHTML = depths
    .map((col, depth) => {
      const cells = col
        .map((id) => {
          const n = byId[id];
          const st = effectiveStatus(n);
          const info = statusInfo(st);
          const tip = n.turnStatusReason ? `${info.label} — ${n.turnStatusReason}` : info.label;
          const dim = isFilteredOut(n) ? ' is-filtered-out' : '';
          return `<div class="tree-cell${dim}" data-id="${esc(id)}">
            <button type="button" class="tree-node${forkNodeId === id ? ' is-selected' : ''}"
              data-id="${esc(id)}" data-turn-status="${esc(st)}" data-status-category="${esc(info.category)}"
              style="--status-color:${esc(info.color)}">
              <span class="type-badge type-${esc(n.type)}">${esc(n.type)}</span>
              <span class="tree-node-title">${esc(n.title || n.id)}</span>
              ${statusIconHtml(st, { title: tip, ariaLabel: tip })}
            </button>
            <button type="button" class="tree-spawn" data-parent="${esc(id)}" title="Spawn child">+</button>
          </div>`;
        })
        .join('');
      return `<div class="tree-column" data-depth="${depth}">${cells}</div>`;
    })
    .join('');

  columns.querySelectorAll('.tree-node').forEach((btn) => {
    btn.addEventListener('click', () => openFork(btn.dataset.id));
  });
  columns.querySelectorAll('.tree-spawn').forEach((btn) => {
    btn.addEventListener('click', (e) => {
      e.stopPropagation();
      promptSpawn(btn.dataset.parent);
    });
  });

  requestAnimationFrame(() => drawTreeEdges());
}

function drawTreeEdges() {
  const svg = $('tree-edges');
  const scroll = svg.parentElement;
  const { children } = buildChildrenMap(graphData.nodes);
  const w = scroll.scrollWidth;
  const h = scroll.scrollHeight;
  svg.setAttribute('width', w);
  svg.setAttribute('height', h);
  svg.setAttribute('viewBox', `0 0 ${w} ${h}`);
  svg.innerHTML = '';

  const rootRect = scroll.getBoundingClientRect();
  const pos = (id) => {
    const el = scroll.querySelector(`.tree-node[data-id="${CSS.escape(id)}"]`);
    if (!el) return null;
    const r = el.getBoundingClientRect();
    return {
      x: r.left - rootRect.left + scroll.scrollLeft + r.width,
      y: r.top - rootRect.top + scroll.scrollTop + r.height / 2,
      xIn: r.left - rootRect.left + scroll.scrollLeft,
      yIn: r.top - rootRect.top + scroll.scrollTop + r.height / 2,
    };
  };

  Object.entries(children).forEach(([parentId, kids]) => {
    const p = pos(parentId);
    if (!p) return;
    kids.forEach((childId) => {
      const c = pos(childId);
      if (!c) return;
      const path = document.createElementNS('http://www.w3.org/2000/svg', 'path');
      const mid = (p.x + c.xIn) / 2;
      path.setAttribute(
        'd',
        `M ${p.x} ${p.y} C ${mid} ${p.y}, ${mid} ${c.yIn}, ${c.xIn} ${c.yIn}`,
      );
      path.setAttribute('class', 'tree-edge');
      svg.appendChild(path);
    });
  });
}

async function promptSpawn(parentId) {
  const typeRaw = prompt('Spawn type: task or discussion', 'task');
  if (!typeRaw) return;
  const type = typeRaw.trim().toLowerCase();
  if (!['task', 'discussion'].includes(type)) return;
  const title = prompt('Title', type === 'task' ? 'new-task' : 'new-discussion');
  if (!title) return;
  await api('/api/spawn', {
    method: 'POST',
    body: JSON.stringify({
      parentId,
      type,
      title,
      reason: 'User spawned from desk',
    }),
  });
  await loadGraph();
}

async function openFork(nodeId) {
  forkNodeId = nodeId;
  const node = graphData.nodes.find((n) => n.id === nodeId);
  if (!node) return;

  const st = effectiveStatus(node);
  const reason = node.turnStatusReason ? ` · ${esc(node.turnStatusReason)}` : '';
  $('fork-panel').classList.remove('is-hidden');
  $('fork-title').textContent = node.title || node.id;
  $('fork-status').innerHTML = `<span class="chat-type-label">${esc(node.type)}</span> ${statusBadgeHtml(st, node.turnStatusReason)}${reason} · ${esc(node.mixrModel || 'unrouted')}`;

  const sel = $('fork-status-select');
  if (sel) sel.value = node.turnStatus || '';

  const { lines } = await api(`/api/nodes/${nodeId}/chat`);
  const forkList = $('fork-lines');
  forkList.innerHTML = (lines || []).map(chatLineHtml).join('');
  forkList.querySelectorAll('.tool-blob-expand').forEach((btn) => {
    btn.addEventListener('click', async () => {
      const blobId = btn.dataset.blobId;
      const slot = forkList.querySelector(`.tool-blob-body-slot[data-blob-id="${CSS.escape(blobId)}"]`);
      if (!slot || !forkNodeId) return;
      if (slot.dataset.loaded === '1') {
        slot.hidden = !slot.hidden;
        btn.textContent = slot.hidden ? 'Expand' : 'Hide';
        return;
      }
      btn.textContent = 'Loading…';
      try {
        const res = await api(`/api/nodes/${encodeURIComponent(forkNodeId)}/tool-blobs/${encodeURIComponent(blobId)}`);
        const meta = res.decompressedBy ? `<div class="tool-blob-meta">decompressed via <code>${esc(res.decompressedBy)}</code>${res.gpuFallback ? ` (CPU fallback: ${esc(res.fallbackReason || '')})` : ''}</div>` : '';
        slot.innerHTML = `${meta}<pre class="tool-blob-body">${esc(res.text || '')}</pre>`;
        slot.dataset.loaded = '1';
        btn.textContent = 'Hide';
      } catch {
        btn.textContent = 'Error';
      }
    });
  });

  renderWorkers(graphData.nodes);
  if (viewMode === 'tree') renderTree(graphData.nodes);
}

async function loadStatuses() {
  try {
    const data = await api('/api/statuses');
    if (Array.isArray(data.statuses) && data.statuses.length) {
      turnStatusList = data.statuses;
      rebuildStatusMeta(turnStatusList);
    }
    if (data.wireFormat) statusWireFormat = data.wireFormat;
  } catch {
    // Keep built-in fallback catalog if older server lacks /api/statuses.
  }
  renderStatusLegend();
}

async function loadGraph() {
  graphData = await api('/api/graph');
  const op = {};
  graphData.nodes.forEach((n) => {
    if (n.opacity != null) op[n.id] = n.opacity;
  });

  renderStatusSummary(graphData.nodes);
  renderDiscussionNav(graphData.nodes);
  await loadDiscussionChat(selectedDiscussionId);
  renderWorkers(graphData.nodes, op);
  if (viewMode === 'tree') renderTree(graphData.nodes);

  const scope = $('timeline-scope');
  scope.innerHTML = '<option value="global">Global</option>';
  graphData.nodes.forEach((n) => {
    const opt = document.createElement('option');
    opt.value = `node:${n.id}`;
    opt.textContent = `Subtree: ${n.title || n.id}`;
    scope.appendChild(opt);
  });
}

async function loadTemporal() {
  const scope = $('timeline-scope').value;
  const zoom = $('timeline-zoom').value;
  const q = new URLSearchParams({ scope, zoom });
  if (temporalAt) q.set('at', temporalAt);
  const data = await api(`/api/temporal?${q}`);
  drawHeatmap(data.heatmap || []);

  const op = {};
  (data.nodes || []).forEach((n) => {
    op[n.id] = n.opacity;
  });
  renderWorkers(graphData.nodes, op);

  const bm = $('timeline-bookmarks');
  bm.innerHTML = (data.bookmarks || [])
    .flatMap((b) => (b.keywords || []).map((k) => `<li>${esc(k)}</li>`))
    .join('');
}

function drawHeatmap(buckets) {
  const canvas = $('timeline-heatmap');
  const ctx = canvas.getContext('2d');
  const w = canvas.clientWidth || 600;
  canvas.width = w;
  const h = canvas.height;
  if (!buckets.length) {
    ctx.clearRect(0, 0, w, h);
    return;
  }
  const bw = w / buckets.length;
  ctx.clearRect(0, 0, w, h);
  buckets.forEach((v, i) => {
    ctx.fillStyle = `rgba(110, 181, 255, ${0.08 + v * 0.45})`;
    ctx.fillRect(i * bw, h - v * h, bw - 1, v * h);
  });
}

document.querySelectorAll('.view-mode-btn').forEach((btn) => {
  btn.addEventListener('click', () => setViewMode(btn.dataset.view));
});

$('fork-close').addEventListener('click', () => {
  forkNodeId = null;
  $('fork-panel').classList.add('is-hidden');
  loadGraph();
});

$('btn-status-legend')?.addEventListener('click', () => {
  const legend = $('status-legend');
  const btn = $('btn-status-legend');
  if (!legend || !btn) return;
  const nextHidden = !legend.hidden;
  legend.hidden = nextHidden;
  btn.setAttribute('aria-expanded', nextHidden ? 'false' : 'true');
  btn.classList.toggle('is-active', !nextHidden);
});

$('fork-status-select')?.addEventListener('change', async (e) => {
  const turnStatus = e.target.value;
  if (!forkNodeId || !turnStatus) return;
  const info = statusInfo(turnStatus);
  await api('/api/status', {
    method: 'POST',
    body: JSON.stringify({
      nodeId: forkNodeId,
      turnStatus,
      reason: `User set status to ${info.label}`,
    }),
  });
  await loadGraph();
  await openFork(forkNodeId);
});

$('btn-mark-complete').addEventListener('click', async () => {
  if (!forkNodeId) return;
  await api('/api/status', {
    method: 'POST',
    body: JSON.stringify({
      nodeId: forkNodeId,
      turnStatus: 'completed',
      reason: 'User marked completed',
    }),
  });
  await loadGraph();
  await openFork(forkNodeId);
});

$('btn-archive').addEventListener('click', async () => {
  if (!forkNodeId) return;
  await api('/api/hide', {
    method: 'POST',
    body: JSON.stringify({ nodeId: forkNodeId, hidden: true }),
  });
  forkNodeId = null;
  $('fork-panel').classList.add('is-hidden');
  await loadGraph();
});

$('fork-compose').addEventListener('submit', async (e) => {
  e.preventDefault();
  const text = $('fork-input').value.trim();
  if (!text || !forkNodeId) return;
  await api('/api/message', {
    method: 'POST',
    body: JSON.stringify({ nodeId: forkNodeId, text }),
  });
  $('fork-input').value = '';
  openFork(forkNodeId);
});

$('main-compose').addEventListener('submit', async (e) => {
  e.preventDefault();
  const text = $('main-input').value.trim();
  if (!text || !selectedDiscussionId) return;
  await api('/api/message', {
    method: 'POST',
    body: JSON.stringify({ nodeId: selectedDiscussionId, text }),
  });
  $('main-input').value = '';
  await loadDiscussionChat(selectedDiscussionId);
});

$('btn-spawn-task').addEventListener('click', () => promptSpawn('coordinator'));

$('timeline-scope').addEventListener('change', loadTemporal);
$('timeline-zoom').addEventListener('input', loadTemporal);
$('timeline-scrub').addEventListener('input', () => {
  const pct = Number($('timeline-scrub').value) / 100;
  const now = Date.now();
  temporalAt = new Date(now - (1 - pct) * 7 * 24 * 3600 * 1000).toISOString();
  loadTemporal();
});

window.addEventListener('resize', () => {
  if (viewMode === 'tree') drawTreeEdges();
});

function pqCellHeight(ms) {
  const min = 22;
  const max = 96;
  return Math.round(Math.min(max, Math.max(min, min + (Number(ms) || 0) * 0.0002)));
}

async function loadPlanQueue() {
  const cols = $('plan-queue-columns');
  const meta = $('plan-queue-meta');
  if (!cols) return;
  try {
    const data = await api('/api/plan-queue');
    if (data.offline) {
      meta.textContent = 'plan-stackd offline · :17358';
      cols.innerHTML = '<p class="pq-empty">Start plan-stackd for the speculative wait queue.</p>';
      return;
    }
    meta.textContent = 'live · client devcentr-harness';
    cols.innerHTML = '';
    const windows = data.overview?.windows || [];
    const sessions = [];
    for (const win of windows) {
      for (const sess of win.sessions || []) {
        sessions.push({ ...sess, harnessLabel: win.label || win.harnessId });
      }
    }
    if (!sessions.length) {
      cols.innerHTML = '<p class="pq-empty">No plans yet — <code>plan-stack seed</code>.</p>';
      return;
    }
    for (const sess of sessions) {
      const col = document.createElement('div');
      col.className = 'pq-col';
      const head = document.createElement('div');
      head.className = 'pq-col-title';
      head.textContent = `${sess.harnessLabel} / ${sess.title || sess.sessionId}`;
      col.appendChild(head);
      for (const ph of sess.phases || []) {
        const el = document.createElement('div');
        el.className = 'pq-phase';
        el.dataset.status = ph.status;
        el.style.minHeight = `${pqCellHeight(ph.estimatedWaitMs)}px`;
        el.textContent = ph.title;
        col.appendChild(el);
      }
      cols.appendChild(col);
    }
  } catch (err) {
    meta.textContent = 'error';
    cols.innerHTML = `<p class="pq-empty">${String(err.message || err)}</p>`;
  }
}

function renderEnvHealth(data) {
  const banner = $('env-alert');
  if (!banner || !data) return;
  const shouldAlert = data.status === 'fixed' || data.status === 'error';
  if (!shouldAlert) {
    banner.hidden = true;
    return;
  }

  const isError = data.status === 'error';
  banner.classList.toggle('is-error', isError);
  banner.classList.toggle('is-fixed', !isError);
  $('env-alert-title').textContent = isError
    ? 'Windows PATH truncation check failed'
    : 'Windows PATH truncation detected and repaired for this process';
  $('env-alert-badge').textContent = isError ? 'Action needed' : 'Auto-fixed';
  $('env-alert-summary').textContent =
    data.summary ||
    (isError
      ? data.errorMessage || 'Could not inspect or repair Windows PATH.'
      : 'Windows truncated PATH on launch; Harness restored Machine + User PATH from Registry.');

  const link = $('env-alert-link');
  if (link && data.detailsUrl) link.href = data.detailsUrl;

  const details = $('env-alert-details');
  const list = $('env-alert-list');
  const sample = Array.isArray(data.droppedSample) ? data.droppedSample : [];
  if (details && list && sample.length > 0) {
    const more = data.droppedCount > sample.length ? ` (showing ${sample.length} of ${data.droppedCount})` : '';
    const dupeNote = data.duplicateCount > 0 ? ` · ${data.duplicateCount} Registry duplicate${data.duplicateCount === 1 ? '' : 's'}` : '';
    $('env-alert-details-summary').textContent = `Dropped PATH entries${more}${dupeNote}`;
    list.innerHTML = sample.map((p) => `<li>${esc(p)}</li>`).join('');
    details.hidden = false;
  } else if (details) {
    details.hidden = true;
  }

  banner.hidden = false;
}

async function loadEnvHealth() {
  try {
    const data = await api('/api/env-health');
    renderEnvHealth(data);
  } catch {
    // Non-fatal: desk UI still loads when older server lacks /api/env-health.
  }
}

$('env-alert-dismiss')?.addEventListener('click', () => {
  const banner = $('env-alert');
  if (banner) banner.hidden = true;
});

$('env-alert-recheck')?.addEventListener('click', async () => {
  try {
    const data = await api('/api/env-health/recheck', { method: 'POST', body: '{}' });
    renderEnvHealth(data);
  } catch {
    // Ignore transient recheck failures.
  }
});

setViewMode('linear');
renderStatusLegend();
loadStatuses();
loadEnvHealth();
loadGraph();
loadTemporal();
loadPlanQueue();
setInterval(loadGraph, 8000);
setInterval(loadPlanQueue, 3000);
