module harness.turnstatus;

import harness.models : NodeStatus, TurnStatus;

import std.algorithm : startsWith;
import std.array : appender, join;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : splitLines, strip, toLower;

/// Wire prefix emitted on the final line of a model reply.
enum string turnStatusWirePrefix = "HARNESS_STATUS:";

/// Canonical specification for a single model-returned turn/thread status.
struct TurnStatusSpec
{
    TurnStatus status;
    string id;
    string label;
    string description;
    string category;
    NodeStatus nodeStatus;
    bool awaitingUser;
    string icon;
    string color;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["id"] = JSONValue(id);
        o["label"] = JSONValue(label);
        o["description"] = JSONValue(description);
        o["category"] = JSONValue(category);
        o["nodeStatus"] = JSONValue(cast(string) nodeStatus);
        o["awaitingUser"] = JSONValue(awaitingUser);
        o["icon"] = JSONValue(icon);
        o["color"] = JSONValue(color);
        return o;
    }
}

/// Extracted status directive parsed from the tail of a model reply.
struct ParsedTurnStatus
{
    bool found;
    TurnStatus status = TurnStatus.none;
    string reason;
    string cleanText;
}

private immutable TurnStatusSpec[13] CATALOG = [
    TurnStatusSpec(
        TurnStatus.needsApproval,
        "needs_approval",
        "Needs approval",
        "Plan, destructive action, or gated step ready; waiting on human sign-off.",
        "attention",
        NodeStatus.awaitingUser,
        true,
        "shield",
        "#f5b841"
    ),
    TurnStatusSpec(
        TurnStatus.needsClarification,
        "needs_clarification",
        "Needs clarification",
        "Ambiguous or missing info; posed specific question(s) before proceeding.",
        "attention",
        NodeStatus.awaitingUser,
        true,
        "question",
        "#7dd3fc"
    ),
    TurnStatusSpec(
        TurnStatus.quotaLimited,
        "quota_limited",
        "Quota limited",
        "Model, API, or usage quota/rate limit reached; paused until reset or rerouted to another model/harness.",
        "attention",
        NodeStatus.blocked,
        true,
        "gauge",
        "#f97316"
    ),
    TurnStatusSpec(
        TurnStatus.blocked,
        "blocked",
        "Blocked",
        "Hard blocker (missing creds, env error, CLA/permissions, conflict) needing intervention.",
        "attention",
        NodeStatus.blocked,
        true,
        "ban",
        "#e87a7a"
    ),
    TurnStatusSpec(
        TurnStatus.verificationFailed,
        "verification_failed",
        "Verification failed",
        "Build, test, lint, or verification check failed (bug/regression); needs a fix or investigation.",
        "attention",
        NodeStatus.failed,
        true,
        "bug",
        "#f43f5e"
    ),
    TurnStatusSpec(
        TurnStatus.failed,
        "failed",
        "Failed (error)",
        "Major/unrecoverable runtime error (tool crash, malformed command, invalid state, or aborted execution).",
        "terminal",
        NodeStatus.failed,
        true,
        "x",
        "#e05a5a"
    ),
    TurnStatusSpec(
        TurnStatus.needsFollowup,
        "needs_followup",
        "Needs follow-up",
        "Answered or progressed; expects user's next turn or follow-up.",
        "attention",
        NodeStatus.awaitingUser,
        true,
        "reply",
        "#6eb5ff"
    ),
    TurnStatusSpec(
        TurnStatus.needsReview,
        "needs_review",
        "Ready for review",
        "Deliverable ready for human inspection/verification before closing thread.",
        "attention",
        NodeStatus.awaitingUser,
        true,
        "eye",
        "#b794f6"
    ),
    TurnStatusSpec(
        TurnStatus.inProgress,
        "in_progress",
        "In progress",
        "Partial checkpoint; more autonomous steps remain on this thread.",
        "active",
        NodeStatus.running,
        false,
        "spinner",
        "#e8a54b"
    ),
    TurnStatusSpec(
        TurnStatus.waitingExternal,
        "waiting_external",
        "Waiting (external)",
        "Waiting on CI, sibling node, timer, upstream PR/issue, or external service.",
        "waiting",
        NodeStatus.blocked,
        false,
        "hourglass",
        "#5cc8d7"
    ),
    TurnStatusSpec(
        TurnStatus.completed,
        "completed",
        "Completed",
        "Thread goal fully satisfied and verified; no further turns needed.",
        "terminal",
        NodeStatus.done,
        false,
        "check",
        "#5ecf9a"
    ),
    TurnStatusSpec(
        TurnStatus.deferred,
        "deferred",
        "Deferred",
        "Intentionally parked or snoozed for later; not complete, not urgent.",
        "parked",
        NodeStatus.idle,
        false,
        "pause",
        "#9aa3ad"
    ),
    TurnStatusSpec(
        TurnStatus.handoff,
        "handoff",
        "Handed off",
        "Delegated or branched to a child node, another harness, or human task list.",
        "parked",
        NodeStatus.idle,
        false,
        "handoff",
        "#6cd4b8"
    ),
];

/// Returns all 13 canonical turn statuses in triage priority order.
immutable(TurnStatusSpec[]) turnStatusCatalog() @safe pure nothrow
{
    return CATALOG[];
}

/// Strictly parses one of the 13 canonical snake_case status identifiers.
bool tryParseTurnStatus(string raw, out TurnStatus result) @safe pure
{
    auto norm = raw.strip.toLower;
    switch (norm)
    {
    case "needs_followup":
        result = TurnStatus.needsFollowup;
        return true;
    case "needs_clarification":
        result = TurnStatus.needsClarification;
        return true;
    case "needs_approval":
        result = TurnStatus.needsApproval;
        return true;
    case "needs_review":
        result = TurnStatus.needsReview;
        return true;
    case "in_progress":
        result = TurnStatus.inProgress;
        return true;
    case "waiting_external":
        result = TurnStatus.waitingExternal;
        return true;
    case "quota_limited":
        result = TurnStatus.quotaLimited;
        return true;
    case "blocked":
        result = TurnStatus.blocked;
        return true;
    case "verification_failed":
        result = TurnStatus.verificationFailed;
        return true;
    case "deferred":
        result = TurnStatus.deferred;
        return true;
    case "handoff":
        result = TurnStatus.handoff;
        return true;
    case "completed":
        result = TurnStatus.completed;
        return true;
    case "failed":
        result = TurnStatus.failed;
        return true;
    default:
        result = TurnStatus.none;
        return false;
    }
}

/// Returns the catalog spec for a given TurnStatus (or a neutral fallback for `none`).
TurnStatusSpec turnStatusSpec(TurnStatus ts) @safe pure nothrow
{
    foreach (ref spec; CATALOG)
        if (spec.status == ts)
            return spec;
    return TurnStatusSpec(
        TurnStatus.none,
        "",
        "Idle",
        "No model-reported status yet.",
        "parked",
        NodeStatus.idle,
        false,
        "dot",
        "#9aa3ad"
    );
}

NodeStatus nodeStatusFor(TurnStatus ts) @safe pure nothrow
{
    return turnStatusSpec(ts).nodeStatus;
}

bool awaitingUserFor(TurnStatus ts) @safe pure nothrow
{
    return turnStatusSpec(ts).awaitingUser;
}

/// Concise prompt contract sent to models so they report a canonical status trailer.
string turnStatusPromptContract() @safe pure
{
    auto buf = appender!string;
    buf ~= "Return a thread status on the VERY LAST line of your reply using this exact JSON format:\n";
    buf ~= turnStatusWirePrefix ~ ` {"status":"<id>","reason":"<short 1-line summary>"}` ~ "\n";
    buf ~= "Choose exactly one canonical <id>:\n";
    foreach (ref spec; CATALOG)
    {
        buf ~= "- " ~ spec.id ~ ": " ~ spec.description ~ "\n";
    }
    return buf.data.strip;
}

/// Combines user prompt text, optional mailbox digest, skill routing envelope, and status contract.
string buildPromptEnvelope(string promptText, string skillEnvelope, string statusContract, string mailboxDigest = "") @safe pure
{
    string[] parts;
    auto p = promptText.strip;
    if (p.length)
        parts ~= p;
    auto md = mailboxDigest.strip;
    if (md.length)
        parts ~= md;
    auto sk = skillEnvelope.strip;
    if (sk.length)
        parts ~= sk;
    auto sc = statusContract.strip;
    if (sc.length)
        parts ~= sc;
    return parts.join("\n\n");
}

/// Extracts and strips a trailing `HARNESS_STATUS: {...}` directive from a model reply.
/// Scans from the bottom up, tolerating trailing blank lines and an optional wrapper code fence.
/// Fail-open: returns `found = false` and original `replyText` when absent or malformed.
ParsedTurnStatus extractTurnStatus(string replyText)
{
    ParsedTurnStatus res;
    res.cleanText = replyText;
    if (!replyText.length)
        return res;

    auto lines = replyText.splitLines();
    ptrdiff_t idx = cast(ptrdiff_t) lines.length - 1;

    // Skip trailing blank lines.
    while (idx >= 0 && !lines[idx].strip.length)
        idx--;
    if (idx < 0)
        return res;

    bool hasClosingFence;
    ptrdiff_t closingFenceIdx = -1;
    if (isFenceLine(lines[idx]))
    {
        hasClosingFence = true;
        closingFenceIdx = idx;
        idx--;
        while (idx >= 0 && !lines[idx].strip.length)
            idx--;
        if (idx < 0)
            return res;
    }

    auto candidate = lines[idx].strip;
    if (!candidate.startsWith(turnStatusWirePrefix))
        return res;

    auto jsonPart = candidate[turnStatusWirePrefix.length .. $].strip;
    if (!jsonPart.length)
        return res;

    JSONValue parsed;
    try
        parsed = parseJSON(jsonPart);
    catch (Exception)
        return res;

    if (parsed.type != JSONType.object)
        return res;
    if ("status" !in parsed || parsed["status"].type != JSONType.string)
        return res;

    TurnStatus ts;
    if (!tryParseTurnStatus(parsed["status"].str, ts))
        return res;

    string reason;
    if ("reason" in parsed && parsed["reason"].type == JSONType.string)
        reason = parsed["reason"].str.strip;

    ptrdiff_t cutEnd = idx;
    if (hasClosingFence && idx > 0 && isFenceLine(lines[idx - 1]))
    {
        // Directive was wrapped inside its own standalone code fence; drop opening + closing fences.
        cutEnd = idx - 1;
    }
    else if (hasClosingFence)
    {
        // Unpaired closing fence (e.g. directive appended inside a larger fenced block); fail open.
        return res;
    }

    while (cutEnd > 0 && !lines[cutEnd - 1].strip.length)
        cutEnd--;

    res.found = true;
    res.status = ts;
    res.reason = reason;
    res.cleanText = lines[0 .. cutEnd].join("\n").strip;
    return res;
}

/// JSON payload for `GET /api/statuses` and `harness statuses`.
JSONValue turnStatusCatalogPayload()
{
    JSONValue arr = JSONValue.emptyArray;
    foreach (ref spec; CATALOG)
        arr.array ~= spec.toJson();

    JSONValue o = JSONValue.emptyObject;
    o["wirePrefix"] = JSONValue(turnStatusWirePrefix);
    o["wireFormat"] = JSONValue(turnStatusWirePrefix ~ ` {"status":"<id>","reason":"<short 1-line summary>"}`);
    o["promptContract"] = JSONValue(turnStatusPromptContract());
    o["statuses"] = arr;
    return o;
}

private bool isFenceLine(string line) @safe pure nothrow
{
    auto t = line.strip;
    return t.startsWith("```");
}
