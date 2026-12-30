module harness.mailbox;

import std.algorithm : canFind, sort;
import std.array : appender, join, split;
import std.conv : to;
import std.datetime : Clock;
import std.datetime.timezone : UTC;
import std.digest : LetterCase, toHexString;
import std.digest.sha : sha256Of;
import std.exception : enforce;
import std.file : append, exists, getSize, mkdirRecurse, read, readText, remove, rename, write;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.string : indexOf, lastIndexOf, strip, toLower;

/// Default maximum urgent wakeup chain depth to prevent runaway loops.
enum int DefaultMaxWakeupDepth = 3;

/// Mutation operation recorded by `commit_delta`.
enum DeltaOp : string
{
    create = "create",
    update = "update",
    delete_ = "delete",
    interfaceChange = "interface_change",
    decision = "decision",
    invariant_ = "invariant",
}

/// Dual-mode delivery policy for subscriber mailbox events.
enum DeliveryMode : string
{
    latent = "latent",
    urgent = "urgent",
}

/// Error raised by mailbox / commit_delta operations with a stable wire code.
class MailboxError : Exception
{
    string code;

    this(string code, string message, string file = __FILE__, size_t line = __LINE__)
    {
        this.code = code;
        super(message, file, line);
    }
}

/// Compact line count change attached to structured delta events.
struct LineDelta
{
    int added;
    int removed;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["added"] = JSONValue(added);
        o["removed"] = JSONValue(removed);
        return o;
    }

    static LineDelta fromJson(JSONValue j)
    {
        LineDelta d;
        if (j.type == JSONType.object)
        {
            if ("added" in j && j["added"].type == JSONType.integer)
                d.added = cast(int) j["added"].integer;
            if ("removed" in j && j["removed"].type == JSONType.integer)
                d.removed = cast(int) j["removed"].integer;
        }
        return d;
    }
}

/// Lean event appended to subscriber inboxes. Full invariants/decisions live in the shared memory pool.
struct MailboxEvent
{
    string eventId;
    string objectId;
    string producerAgent;
    DeltaOp op = DeltaOp.update;
    long seq;
    long version_;
    long expectedVersion = -1;
    LineDelta lineDelta;
    string interfaceSummary;
    string diffRef;
    string memoryRef;
    DeliveryMode deliveryMode = DeliveryMode.latent;
    string origin;
    string reason;
    int wakeupDepth;
    int maxWakeupDepth = DefaultMaxWakeupDepth;
    int coalescedCount = 1;
    string wakeupStatus = "latent_queued";
    string at;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["event_id"] = JSONValue(eventId);
        o["object_id"] = JSONValue(objectId);
        o["producer_agent"] = JSONValue(producerAgent);
        o["op"] = JSONValue(cast(string) op);
        o["seq"] = JSONValue(seq);
        o["version"] = JSONValue(version_);
        if (expectedVersion >= 0)
            o["expected_version"] = JSONValue(expectedVersion);
        o["line_delta"] = lineDelta.toJson();
        o["interface_summary"] = JSONValue(interfaceSummary);
        if (diffRef.length)
            o["diff_ref"] = JSONValue(diffRef);
        o["memory_ref"] = JSONValue(memoryRef);
        o["delivery_mode"] = JSONValue(cast(string) deliveryMode);
        if (origin.length)
            o["origin"] = JSONValue(origin);
        if (reason.length)
            o["reason"] = JSONValue(reason);
        o["wakeup_depth"] = JSONValue(wakeupDepth);
        o["max_wakeup_depth"] = JSONValue(maxWakeupDepth);
        o["coalesced_count"] = JSONValue(coalescedCount);
        o["wakeup_status"] = JSONValue(wakeupStatus);
        o["at"] = JSONValue(at);
        return o;
    }

    static MailboxEvent fromJson(JSONValue j)
    {
        MailboxEvent e;
        if (j.type != JSONType.object)
            return e;
        e.eventId = getStr(j, "event_id");
        e.objectId = getStr(j, "object_id");
        e.producerAgent = getStr(j, "producer_agent");
        DeltaOp parsedOp;
        if (tryParseDeltaOp(getStr(j, "op", "update"), parsedOp))
            e.op = parsedOp;
        e.seq = getLong(j, "seq", 0);
        e.version_ = getLong(j, "version", 0);
        e.expectedVersion = getLong(j, "expected_version", -1);
        if ("line_delta" in j)
            e.lineDelta = LineDelta.fromJson(j["line_delta"]);
        e.interfaceSummary = getStr(j, "interface_summary");
        e.diffRef = getStr(j, "diff_ref");
        e.memoryRef = getStr(j, "memory_ref");
        DeliveryMode dm;
        if (tryParseDeliveryMode(getStr(j, "delivery_mode", "latent"), dm))
            e.deliveryMode = dm;
        e.origin = getStr(j, "origin");
        e.reason = getStr(j, "reason");
        e.wakeupDepth = cast(int) getLong(j, "wakeup_depth", 0);
        e.maxWakeupDepth = cast(int) getLong(j, "max_wakeup_depth", DefaultMaxWakeupDepth);
        e.coalescedCount = cast(int) getLong(j, "coalesced_count", 1);
        e.wakeupStatus = getStr(j, "wakeup_status", "latent_queued");
        e.at = getStr(j, "at");
        return e;
    }
}

/// Full shared memory pool record referenced by `memory_ref`.
struct MemoryEntry
{
    string objectId;
    string memoryRef;
    long version_;
    long seq;
    string eventId;
    string producerAgent;
    DeltaOp op = DeltaOp.update;
    LineDelta lineDelta;
    string interfaceSummary;
    string diffRef;
    string summary;
    string[] invariants;
    string[] decisions;
    string[] artifactRefs;
    string changelogNote;
    string updatedAt;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["object_id"] = JSONValue(objectId);
        o["memory_ref"] = JSONValue(memoryRef);
        o["version"] = JSONValue(version_);
        o["seq"] = JSONValue(seq);
        o["event_id"] = JSONValue(eventId);
        o["producer_agent"] = JSONValue(producerAgent);
        o["op"] = JSONValue(cast(string) op);
        o["line_delta"] = lineDelta.toJson();
        o["interface_summary"] = JSONValue(interfaceSummary);
        if (diffRef.length)
            o["diff_ref"] = JSONValue(diffRef);
        if (summary.length)
            o["summary"] = JSONValue(summary);
        o["invariants"] = toStringArrayJson(invariants);
        o["decisions"] = toStringArrayJson(decisions);
        o["artifact_refs"] = toStringArrayJson(artifactRefs);
        if (changelogNote.length)
            o["changelog_note"] = JSONValue(changelogNote);
        o["updated_at"] = JSONValue(updatedAt);
        return o;
    }

    static MemoryEntry fromJson(JSONValue j)
    {
        MemoryEntry m;
        if (j.type != JSONType.object)
            return m;
        m.objectId = getStr(j, "object_id");
        m.memoryRef = getStr(j, "memory_ref");
        m.version_ = getLong(j, "version", 0);
        m.seq = getLong(j, "seq", 0);
        m.eventId = getStr(j, "event_id");
        m.producerAgent = getStr(j, "producer_agent");
        DeltaOp parsedOp;
        if (tryParseDeltaOp(getStr(j, "op", "update"), parsedOp))
            m.op = parsedOp;
        if ("line_delta" in j)
            m.lineDelta = LineDelta.fromJson(j["line_delta"]);
        m.interfaceSummary = getStr(j, "interface_summary");
        m.diffRef = getStr(j, "diff_ref");
        m.summary = getStr(j, "summary");
        m.invariants = getStrArray(j, "invariants");
        m.decisions = getStrArray(j, "decisions");
        m.artifactRefs = getStrArray(j, "artifact_refs");
        m.changelogNote = getStr(j, "changelog_note");
        m.updatedAt = getStr(j, "updated_at");
        return m;
    }
}

/// Subscriber binding on one canonical `object_id`.
struct SubscriberEntry
{
    string subscriber;
    bool urgentOnly;
    string subscribedAt;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["subscriber"] = JSONValue(subscriber);
        o["urgent_only"] = JSONValue(urgentOnly);
        o["subscribed_at"] = JSONValue(subscribedAt);
        return o;
    }

    static SubscriberEntry fromJson(JSONValue j)
    {
        SubscriberEntry s;
        s.subscriber = getStr(j, "subscriber");
        s.urgentOnly = getBool(j, "urgent_only", false);
        s.subscribedAt = getStr(j, "subscribed_at");
        return s;
    }
}

/// Active worker burst state used to suppress urgent wakeups during parallel churning.
struct BurstState
{
    bool globalActive;
    string reason;
    string[] activeSubscribers;
    string updatedAt;

    bool isSuspended(string subscriber) const @safe pure
    {
        if (globalActive)
            return true;
        foreach (s; activeSubscribers)
            if (s == subscriber)
                return true;
        return false;
    }

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["global_active"] = JSONValue(globalActive);
        o["reason"] = JSONValue(reason);
        o["active_subscribers"] = toStringArrayJson(activeSubscribers);
        o["updated_at"] = JSONValue(updatedAt);
        return o;
    }

    static BurstState fromJson(JSONValue j)
    {
        BurstState b;
        if (j.type != JSONType.object)
            return b;
        b.globalActive = getBool(j, "global_active", false);
        b.reason = getStr(j, "reason");
        b.activeSubscribers = getStrArray(j, "active_subscribers");
        b.updatedAt = getStr(j, "updated_at");
        return b;
    }
}

/// Recorded urgent wakeup event emitted when wakeup gate permits delivery.
struct WakeupRecord
{
    string eventId;
    string targetSubscriber;
    string objectId;
    long seq;
    long version_;
    string origin;
    string reason;
    int depth;
    int maxDepth;
    string at;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["event_id"] = JSONValue(eventId);
        o["target_subscriber"] = JSONValue(targetSubscriber);
        o["object_id"] = JSONValue(objectId);
        o["seq"] = JSONValue(seq);
        o["version"] = JSONValue(version_);
        o["origin"] = JSONValue(origin);
        o["reason"] = JSONValue(reason);
        o["depth"] = JSONValue(depth);
        o["max_depth"] = JSONValue(maxDepth);
        o["at"] = JSONValue(at);
        return o;
    }
}

/// Request payload for atomic `commit_delta`.
struct CommitDeltaRequest
{
    string eventId;
    string objectId;
    string producerAgent;
    DeltaOp op = DeltaOp.update;
    long expectedVersion = -1;
    LineDelta lineDelta;
    string interfaceSummary;
    string diffRef;
    string summary;
    string[] invariants;
    string[] decisions;
    string[] artifactRefs;
    string changelogNote;
    DeliveryMode deliveryMode = DeliveryMode.latent;
    string origin;
    string reason;
    int wakeupDepth;
    int maxWakeupDepth = DefaultMaxWakeupDepth;
    bool includeSelf;

    static CommitDeltaRequest fromJson(JSONValue j)
    {
        CommitDeltaRequest r;
        if (j.type != JSONType.object)
            throw new MailboxError("bad_request", "commit_delta payload must be a JSON object");
        r.eventId = getStr(j, "event_id");
        r.objectId = getStr(j, "object_id");
        r.producerAgent = getStr(j, "producer_agent");
        auto opStr = getStr(j, "op", "update");
        if (!tryParseDeltaOp(opStr, r.op))
            throw new MailboxError("bad_request", "invalid op: " ~ opStr);
        r.expectedVersion = getLong(j, "expected_version", -1);
        if ("line_delta" in j)
            r.lineDelta = LineDelta.fromJson(j["line_delta"]);
        r.interfaceSummary = getStr(j, "interface_summary");
        r.diffRef = getStr(j, "diff_ref");
        r.summary = getStr(j, "summary");
        r.invariants = getStrArray(j, "invariants");
        r.decisions = getStrArray(j, "decisions");
        r.artifactRefs = getStrArray(j, "artifact_refs");
        r.changelogNote = getStr(j, "changelog_note");
        auto dmStr = getStr(j, "delivery_mode", "latent");
        if (!tryParseDeliveryMode(dmStr, r.deliveryMode))
            throw new MailboxError("bad_request", "invalid delivery_mode: " ~ dmStr);
        r.origin = getStr(j, "origin");
        r.reason = getStr(j, "reason");
        r.wakeupDepth = cast(int) getLong(j, "wakeup_depth", 0);
        r.maxWakeupDepth = cast(int) getLong(j, "max_wakeup_depth", DefaultMaxWakeupDepth);
        if (r.maxWakeupDepth <= 0)
            r.maxWakeupDepth = DefaultMaxWakeupDepth;
        r.includeSelf = getBool(j, "include_self", false);
        return r;
    }
}

/// Result returned from atomic `commit_delta`.
struct CommitDeltaResult
{
    bool ok;
    bool duplicate;
    bool conflict;
    string errorCode;
    string errorMessage;
    string eventId;
    string objectId;
    long seq;
    long version_;
    long currentVersion;
    string memoryRef;
    string[] notifiedSubscribers;
    string[] wakeupsTriggered;
    string[] wakeupsSuppressed;
    string wakeupStatus;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["ok"] = JSONValue(ok);
        o["duplicate"] = JSONValue(duplicate);
        o["conflict"] = JSONValue(conflict);
        if (errorCode.length)
            o["error_code"] = JSONValue(errorCode);
        if (errorMessage.length)
            o["error_message"] = JSONValue(errorMessage);
        o["event_id"] = JSONValue(eventId);
        o["object_id"] = JSONValue(objectId);
        o["seq"] = JSONValue(seq);
        o["version"] = JSONValue(version_);
        if (conflict)
            o["current_version"] = JSONValue(currentVersion);
        o["memory_ref"] = JSONValue(memoryRef);
        o["notified_subscribers"] = toStringArrayJson(notifiedSubscribers);
        o["wakeups_triggered"] = toStringArrayJson(wakeupsTriggered);
        o["wakeups_suppressed"] = toStringArrayJson(wakeupsSuppressed);
        if (wakeupStatus.length)
            o["wakeup_status"] = JSONValue(wakeupStatus);
        return o;
    }

    static CommitDeltaResult fromJson(JSONValue j)
    {
        CommitDeltaResult r;
        if (j.type != JSONType.object)
            return r;
        r.ok = getBool(j, "ok", false);
        r.duplicate = getBool(j, "duplicate", false);
        r.conflict = getBool(j, "conflict", false);
        r.errorCode = getStr(j, "error_code");
        r.errorMessage = getStr(j, "error_message");
        r.eventId = getStr(j, "event_id");
        r.objectId = getStr(j, "object_id");
        r.seq = getLong(j, "seq", 0);
        r.version_ = getLong(j, "version", 0);
        r.currentVersion = getLong(j, "current_version", 0);
        r.memoryRef = getStr(j, "memory_ref");
        r.notifiedSubscribers = getStrArray(j, "notified_subscribers");
        r.wakeupsTriggered = getStrArray(j, "wakeups_triggered");
        r.wakeupsSuppressed = getStrArray(j, "wakeups_suppressed");
        r.wakeupStatus = getStr(j, "wakeup_status");
        return r;
    }
}

/// Coalesced inbox digest ready for turn-boundary prompt injection.
struct DigestResult
{
    string subscriber;
    size_t rawEventCount;
    size_t coalescedCount;
    bool hasUrgent;
    bool consumed;
    MailboxEvent[] events;
    string markdown;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["subscriber"] = JSONValue(subscriber);
        o["raw_event_count"] = JSONValue(cast(long) rawEventCount);
        o["coalesced_count"] = JSONValue(cast(long) coalescedCount);
        o["has_urgent"] = JSONValue(hasUrgent);
        o["consumed"] = JSONValue(consumed);
        JSONValue ea = JSONValue.emptyArray;
        foreach (ref e; events)
            ea.array ~= e.toJson();
        o["events"] = ea;
        o["markdown"] = JSONValue(markdown);
        return o;
    }
}

bool tryParseDeltaOp(string raw, out DeltaOp op) @safe pure
{
    switch (raw.strip.toLower)
    {
    case "create":
        op = DeltaOp.create;
        return true;
    case "update":
        op = DeltaOp.update;
        return true;
    case "delete":
        op = DeltaOp.delete_;
        return true;
    case "interface_change":
        op = DeltaOp.interfaceChange;
        return true;
    case "decision":
        op = DeltaOp.decision;
        return true;
    case "invariant":
        op = DeltaOp.invariant_;
        return true;
    default:
        op = DeltaOp.update;
        return false;
    }
}

bool tryParseDeliveryMode(string raw, out DeliveryMode mode) @safe pure
{
    switch (raw.strip.toLower)
    {
    case "latent":
    case "deferred":
        mode = DeliveryMode.latent;
        return true;
    case "urgent":
    case "active":
    case "wakeup":
        mode = DeliveryMode.urgent;
        return true;
    default:
        mode = DeliveryMode.latent;
        return false;
    }
}

/// Normalizes a filesystem path or `iface:<id>` key into canonical forward-slash form.
string normalizeObjectId(string raw) @safe pure
{
    auto s = raw.strip;
    if (!s.length)
        return "";
    if (s.length >= 6 && s[0 .. 6].toLower == "iface:")
        return "iface:" ~ s[6 .. $].strip;

    auto buf = appender!string;
    bool lastSlash;
    foreach (c; s)
    {
        char nc = c == '\\' ? '/' : c;
        if (nc == '/')
        {
            if (!lastSlash)
                buf ~= '/';
            lastSlash = true;
        }
        else
        {
            buf ~= nc;
            lastSlash = false;
        }
    }
    auto norm = buf.data;
    while (norm.length >= 2 && norm[0 .. 2] == "./")
        norm = norm[2 .. $];
    while (norm.length > 1 && norm[$ - 1] == '/')
        norm = norm[0 .. $ - 1];
    return norm;
}

/// Canonical pointer into the shared memory pool.
string makeMemoryRef(string objectId, long version_) @safe pure
{
    return "mem:" ~ objectId ~ "@v" ~ version_.to!string;
}

/// Parses `mem:<object_id>@v<version>` into `(objectId, version)`. Returns false on invalid format.
bool parseMemoryRef(string memRef, out string objectId, out long version_) @safe pure
{
    auto s = memRef.strip;
    if (s.length < 7 || s[0 .. 4] != "mem:")
        return false;
    auto body_ = s[4 .. $];
    auto atIdx = body_.lastIndexOf("@v");
    if (atIdx <= 0 || atIdx + 2 >= body_.length)
        return false;
    objectId = normalizeObjectId(body_[0 .. atIdx]);
    try
        version_ = body_[atIdx + 2 .. $].to!long;
    catch (Exception)
        return false;
    return objectId.length > 0 && version_ >= 1;
}

/// Coalesces multiple raw events targeting the same `object_id` into one net record per object.
MailboxEvent[] coalesceEvents(const MailboxEvent[] raw)
{
    MailboxEvent[] out_;
    size_t[string] indexByObj;

    foreach (ref ev; raw)
    {
        auto obj = normalizeObjectId(ev.objectId);
        if (obj !in indexByObj)
        {
            MailboxEvent copy = ev;
            copy.objectId = obj;
            if (copy.coalescedCount <= 0)
                copy.coalescedCount = 1;
            indexByObj[obj] = out_.length;
            out_ ~= copy;
            continue;
        }
        auto idx = indexByObj[obj];
        auto cur = out_[idx];
        cur.lineDelta.added += ev.lineDelta.added;
        cur.lineDelta.removed += ev.lineDelta.removed;
        cur.coalescedCount += (ev.coalescedCount > 0 ? ev.coalescedCount : 1);
        if (ev.seq >= cur.seq)
        {
            cur.seq = ev.seq;
            cur.version_ = ev.version_;
            cur.eventId = ev.eventId;
            cur.producerAgent = ev.producerAgent;
            cur.op = ev.op;
            if (ev.interfaceSummary.length)
                cur.interfaceSummary = ev.interfaceSummary;
            if (ev.diffRef.length)
                cur.diffRef = ev.diffRef;
            if (ev.memoryRef.length)
                cur.memoryRef = ev.memoryRef;
            if (ev.at.length)
                cur.at = ev.at;
        }
        if (ev.deliveryMode == DeliveryMode.urgent)
        {
            cur.deliveryMode = DeliveryMode.urgent;
            if (ev.origin.length)
                cur.origin = ev.origin;
            if (ev.reason.length)
                cur.reason = ev.reason;
            if (ev.wakeupDepth > cur.wakeupDepth)
                cur.wakeupDepth = ev.wakeupDepth;
            if (ev.maxWakeupDepth > 0)
                cur.maxWakeupDepth = ev.maxWakeupDepth;
            cur.wakeupStatus = ev.wakeupStatus;
        }
        out_[idx] = cur;
    }

    out_.sort!((a, b) {
        if (a.deliveryMode != b.deliveryMode)
            return a.deliveryMode == DeliveryMode.urgent;
        return a.seq > b.seq;
    });
    return out_;
}

/// Formats a compact `<mailbox_digest>` block suitable for turn-boundary prompt injection.
string formatDigestEnvelope(const ref DigestResult digest)
{
    if (!digest.events.length)
        return "";
    size_t urgentCount;
    foreach (ref e; digest.events)
        if (e.deliveryMode == DeliveryMode.urgent)
            urgentCount++;

    auto buf = appender!string;
    buf ~= format(`<mailbox_digest subscriber="%s" events="%s" raw="%s" urgent="%s">` ~ "\n",
        digest.subscriber, digest.events.length, digest.rawEventCount, urgentCount);
    foreach (ref e; digest.events)
    {
        auto tag = e.deliveryMode == DeliveryMode.urgent ? "URGENT " : "";
        auto mult = e.coalescedCount > 1 ? format(" x%s", e.coalescedCount) : "";
        auto summaryPart = e.interfaceSummary.length ? (" (" ~ e.interfaceSummary ~ ")") : "";
        auto wakeupPart = "";
        if (e.deliveryMode == DeliveryMode.urgent)
        {
            wakeupPart = format(" status=%s depth=%s/%s",
                e.wakeupStatus, e.wakeupDepth, e.maxWakeupDepth);
            if (e.origin.length)
                wakeupPart ~= " origin=" ~ e.origin;
            if (e.reason.length)
                wakeupPart ~= ` reason="` ~ e.reason ~ `"`;
        }
        buf ~= format("- [%sv%s +%s/-%s%s] %s%s %s%s\n",
            tag, e.version_, e.lineDelta.added, e.lineDelta.removed, mult,
            e.objectId, summaryPart, e.memoryRef, wakeupPart);
    }
    buf ~= "</mailbox_digest>";
    return buf.data;
}

/// Filesystem-backed subscriber mailbox, shared memory pool, and WAL-atomic `commit_delta` store.
struct MailboxStore
{
    string root;

    string mailboxDir() const @safe { return buildPath(root, "mailbox"); }
    string memoryDir() const @safe { return buildPath(mailboxDir, "memory"); }
    string entriesDir() const @safe { return buildPath(memoryDir, "entries"); }
    string inboxesDir() const @safe { return buildPath(mailboxDir, "inboxes"); }
    string subscribersPath() const @safe { return buildPath(mailboxDir, "subscribers.json"); }
    string memoryIndexPath() const @safe { return buildPath(memoryDir, "index.json"); }
    string memoryHistoryPath() const @safe { return buildPath(memoryDir, "history.jsonl"); }
    string walPath() const @safe { return buildPath(mailboxDir, "wal.jsonl"); }
    string walActivePath() const @safe { return buildPath(mailboxDir, "wal.active.json"); }
    string wakeupsPath() const @safe { return buildPath(mailboxDir, "wakeups.jsonl"); }

    string entryPath(string objectId) const @safe
    {
        return buildPath(entriesDir, safeFileKey(normalizeObjectId(objectId)) ~ ".json");
    }

    string inboxPath(string subscriber) const @safe
    {
        return buildPath(inboxesDir, safeFileKey(subscriber.strip) ~ ".jsonl");
    }

    string inboxAckPath(string subscriber) const @safe
    {
        return buildPath(inboxesDir, safeFileKey(subscriber.strip) ~ ".ack.json");
    }

    void ensure()
    {
        foreach (d; [mailboxDir, memoryDir, entriesDir, inboxesDir])
            mkdirRecurse(d);
        recoverWal();
        if (!exists(subscribersPath))
        {
            JSONValue empty = JSONValue.emptyObject;
            empty["objects"] = JSONValue.emptyObject;
            empty["burst"] = BurstState.init.toJson();
            atomicWriteFile(subscribersPath, empty.toPrettyString() ~ "\n");
        }
        if (!exists(memoryIndexPath))
        {
            JSONValue idx = JSONValue.emptyObject;
            idx["seq"] = JSONValue(0L);
            idx["object_versions"] = JSONValue.emptyObject;
            idx["events"] = JSONValue.emptyObject;
            atomicWriteFile(memoryIndexPath, idx.toPrettyString() ~ "\n");
        }
    }

    /// Replays rollback bundle if a previous `commit_delta` crashed before committing WAL.
    bool recoverWal()
    {
        if (!exists(walActivePath))
            return false;
        JSONValue wal;
        try
            wal = parseJSON(readText(walActivePath));
        catch (Exception)
        {
            safeRemove(walActivePath);
            return false;
        }
        rollbackFromWal(wal, "recovered_incomplete_wal");
        return true;
    }

    /// Registers `subscriber` on a fine-grained `object_id` (path or `iface:<id>`).
    SubscriberEntry[] subscribe(string subscriber, string objectId, bool urgentOnly = false)
    {
        ensure();
        auto sub = subscriber.strip;
        auto obj = normalizeObjectId(objectId);
        if (!sub.length || !obj.length)
            throw new MailboxError("bad_request", "subscriber and object_id are required");

        auto doc = loadSubscribersDoc();
        auto objects = doc["objects"];
        JSONValue list = (obj in objects && objects[obj].type == JSONType.array)
            ? objects[obj] : JSONValue.emptyArray;

        SubscriberEntry[] entries;
        bool updated;
        auto now = nowIso();
        foreach (item; list.array)
        {
            auto e = SubscriberEntry.fromJson(item);
            if (!e.subscriber.length)
                continue;
            if (e.subscriber == sub)
            {
                e.urgentOnly = urgentOnly;
                e.subscribedAt = now;
                updated = true;
            }
            entries ~= e;
        }
        if (!updated)
            entries ~= SubscriberEntry(sub, urgentOnly, now);

        JSONValue arr = JSONValue.emptyArray;
        foreach (ref e; entries)
            arr.array ~= e.toJson();
        objects[obj] = arr;
        doc["objects"] = objects;
        atomicWriteFile(subscribersPath, doc.toPrettyString() ~ "\n");
        return entries;
    }

    /// Removes `subscriber` from `object_id`. Returns true if a subscription was removed.
    bool unsubscribe(string subscriber, string objectId)
    {
        ensure();
        auto sub = subscriber.strip;
        auto obj = normalizeObjectId(objectId);
        if (!sub.length || !obj.length)
            throw new MailboxError("bad_request", "subscriber and object_id are required");

        auto doc = loadSubscribersDoc();
        auto objects = doc["objects"];
        if (obj !in objects || objects[obj].type != JSONType.array)
            return false;

        JSONValue kept = JSONValue.emptyArray;
        bool removed;
        foreach (item; objects[obj].array)
        {
            auto e = SubscriberEntry.fromJson(item);
            if (e.subscriber == sub)
                removed = true;
            else if (e.subscriber.length)
                kept.array ~= e.toJson();
        }
        if (kept.array.length)
            objects[obj] = kept;
        else if (obj in objects.object)
            objects.object.remove(obj);
        doc["objects"] = objects;
        atomicWriteFile(subscribersPath, doc.toPrettyString() ~ "\n");
        return removed;
    }

    /// Lists subscriber table entries, optionally filtered to one `object_id`.
    JSONValue listSubscribers(string objectId = "")
    {
        ensure();
        auto doc = loadSubscribersDoc();
        JSONValue out_ = JSONValue.emptyObject;
        auto objects = JSONValue.emptyObject;
        auto filterObj = normalizeObjectId(objectId);
        if ("objects" in doc && doc["objects"].type == JSONType.object)
        {
            foreach (string k, v; doc["objects"].object)
            {
                if (!filterObj.length || k == filterObj)
                    objects[k] = v;
            }
        }
        out_["objects"] = objects;
        out_["burst"] = ("burst" in doc) ? doc["burst"] : BurstState.init.toJson();
        return out_;
    }

    /// Toggles active worker burst suppression globally or for a single subscriber.
    BurstState setBurst(bool active, string subscriber = "", string reason = "")
    {
        ensure();
        auto doc = loadSubscribersDoc();
        auto burst = ("burst" in doc) ? BurstState.fromJson(doc["burst"]) : BurstState.init;
        auto sub = subscriber.strip;
        if (!sub.length)
        {
            burst.globalActive = active;
        }
        else if (active)
        {
            if (!burst.activeSubscribers.canFind(sub))
                burst.activeSubscribers ~= sub;
        }
        else
        {
            string[] kept;
            foreach (s; burst.activeSubscribers)
                if (s != sub)
                    kept ~= s;
            burst.activeSubscribers = kept;
        }
        if (reason.strip.length || !active)
            burst.reason = active ? reason.strip : "";
        burst.updatedAt = nowIso();
        doc["burst"] = burst.toJson();
        atomicWriteFile(subscribersPath, doc.toPrettyString() ~ "\n");
        return burst;
    }

    BurstState getBurstState()
    {
        ensure();
        auto doc = loadSubscribersDoc();
        return ("burst" in doc) ? BurstState.fromJson(doc["burst"]) : BurstState.init;
    }

    /// Atomically updates the shared memory pool and fans out lean delta events to subscribers.
    /// Guarantees idempotency by `event_id`, monotonic `seq`/`version`, CAS via `expected_version`,
    /// WAL rollback on failure, burst suspension, and `max_wakeup_depth` loop prevention.
    CommitDeltaResult commitDelta(CommitDeltaRequest req, void delegate(string stage) onStage = null)
    {
        ensure();
        CommitDeltaResult res;
        req.objectId = normalizeObjectId(req.objectId);
        req.producerAgent = req.producerAgent.strip;
        req.eventId = req.eventId.strip;
        req.origin = req.origin.strip;
        req.reason = req.reason.strip;
        if (req.maxWakeupDepth <= 0)
            req.maxWakeupDepth = DefaultMaxWakeupDepth;

        if (!req.objectId.length)
            throw new MailboxError("bad_request", "object_id is required");
        if (!req.producerAgent.length)
            throw new MailboxError("bad_request", "producer_agent is required");

        auto idx = loadMemoryIndex();
        auto eventsMap = idx["events"];
        auto versionsMap = idx["object_versions"];

        if (!req.eventId.length)
            req.eventId = generateEventId(req, getLong(idx, "seq", 0) + 1);

        // 1. Idempotency check
        if (req.eventId in eventsMap.object)
        {
            auto prior = CommitDeltaResult.fromJson(eventsMap[req.eventId]);
            prior.ok = true;
            prior.duplicate = true;
            return prior;
        }

        // 2. CAS check on expected_version
        long currentVer = getLong(versionsMap, req.objectId, 0);
        if (req.expectedVersion >= 0 && currentVer != req.expectedVersion)
        {
            res.ok = false;
            res.conflict = true;
            res.errorCode = "cas_conflict";
            res.errorMessage = format("CAS conflict on %s: expected version %s, actual version %s",
                req.objectId, req.expectedVersion, currentVer);
            res.eventId = req.eventId;
            res.objectId = req.objectId;
            res.currentVersion = currentVer;
            res.version_ = currentVer;
            return res;
        }

        long nextSeq = getLong(idx, "seq", 0) + 1;
        long nextVer = currentVer + 1;
        auto memRef = makeMemoryRef(req.objectId, nextVer);
        auto now = nowIso();

        // 3. Determine matched subscribers and urgent wakeup gating
        auto subDoc = loadSubscribersDoc();
        auto burst = ("burst" in subDoc) ? BurstState.fromJson(subDoc["burst"]) : BurstState.init;
        SubscriberEntry[] targets;
        if ("objects" in subDoc && subDoc["objects"].type == JSONType.object &&
            req.objectId in subDoc["objects"].object && subDoc["objects"][req.objectId].type == JSONType.array)
        {
            foreach (item; subDoc["objects"][req.objectId].array)
            {
                auto se = SubscriberEntry.fromJson(item);
                if (!se.subscriber.length)
                    continue;
                if (!req.includeSelf && se.subscriber == req.producerAgent)
                    continue;
                if (se.urgentOnly && req.deliveryMode != DeliveryMode.urgent)
                    continue;
                targets ~= se;
            }
        }

        MemoryEntry mem;
        mem.objectId = req.objectId;
        mem.memoryRef = memRef;
        mem.version_ = nextVer;
        mem.seq = nextSeq;
        mem.eventId = req.eventId;
        mem.producerAgent = req.producerAgent;
        mem.op = req.op;
        mem.lineDelta = req.lineDelta;
        mem.interfaceSummary = req.interfaceSummary.strip;
        mem.diffRef = req.diffRef.strip;
        mem.summary = req.summary.strip;
        mem.invariants = req.invariants.dup;
        mem.decisions = req.decisions.dup;
        mem.artifactRefs = req.artifactRefs.dup;
        mem.changelogNote = req.changelogNote.strip;
        mem.updatedAt = now;

        // Precompute overall wakeup status (and per-target burst check)
        string overallWakeupStatus = "latent_queued";
        if (req.deliveryMode == DeliveryMode.urgent)
        {
            if (!req.origin.length || !req.reason.length)
                overallWakeupStatus = "missing_origin_reason";
            else if (req.wakeupDepth >= req.maxWakeupDepth)
                overallWakeupStatus = "depth_exceeded";
            else if (burst.globalActive)
                overallWakeupStatus = "suspended_burst";
            else
                overallWakeupStatus = "delivered";
        }

        // 4. Prepare WAL rollback bundle before mutating any state file
        auto ePath = entryPath(req.objectId);
        JSONValue wal = JSONValue.emptyObject;
        wal["tx_id"] = JSONValue("tx-" ~ nextSeq.to!string ~ "-" ~ req.eventId);
        wal["event_id"] = JSONValue(req.eventId);
        wal["object_id"] = JSONValue(req.objectId);
        wal["seq"] = JSONValue(nextSeq);
        wal["version"] = JSONValue(nextVer);
        wal["status"] = JSONValue("pending");
        wal["at"] = JSONValue(now);
        wal["prev_index"] = JSONValue(exists(memoryIndexPath) ? readText(memoryIndexPath) : "");
        wal["had_entry"] = JSONValue(exists(ePath));
        wal["prev_entry"] = JSONValue(exists(ePath) ? readText(ePath) : "");
        wal["history_len"] = JSONValue(fileSizeOrZero(memoryHistoryPath));
        wal["wakeups_len"] = JSONValue(fileSizeOrZero(wakeupsPath));

        JSONValue inboxSizes = JSONValue.emptyObject;
        foreach (ref t; targets)
        {
            auto ip = inboxPath(t.subscriber);
            inboxSizes[ip] = JSONValue(fileSizeOrZero(ip));
        }
        wal["inbox_sizes"] = inboxSizes;

        atomicWriteFile(walActivePath, wal.toString() ~ "\n");
        appendWalLog("pending", req.eventId, req.objectId, nextSeq, nextVer, "");

        // 5. Execute batch inside rollback guard
        try
        {
            if (onStage !is null)
                onStage("after_wal");

            // Shared memory write + append-only history
            atomicWriteFile(ePath, mem.toJson().toPrettyString() ~ "\n");
            append(memoryHistoryPath, mem.toJson().toString() ~ "\n");

            if (onStage !is null)
                onStage("after_memory");

            string[] notified;
            string[] wakeupsTriggered;
            string[] wakeupsSuppressed;

            foreach (ref t; targets)
            {
                string targetStatus = "latent_queued";
                if (req.deliveryMode == DeliveryMode.urgent)
                {
                    if (!req.origin.length || !req.reason.length)
                        targetStatus = "missing_origin_reason";
                    else if (req.wakeupDepth >= req.maxWakeupDepth)
                        targetStatus = "depth_exceeded";
                    else if (burst.isSuspended(t.subscriber))
                        targetStatus = "suspended_burst";
                    else
                        targetStatus = "delivered";
                }

                MailboxEvent ev;
                ev.eventId = req.eventId;
                ev.objectId = req.objectId;
                ev.producerAgent = req.producerAgent;
                ev.op = req.op;
                ev.seq = nextSeq;
                ev.version_ = nextVer;
                ev.expectedVersion = req.expectedVersion;
                ev.lineDelta = req.lineDelta;
                ev.interfaceSummary = mem.interfaceSummary;
                ev.diffRef = mem.diffRef;
                ev.memoryRef = memRef;
                ev.deliveryMode = req.deliveryMode;
                ev.origin = req.origin;
                ev.reason = req.reason;
                ev.wakeupDepth = req.wakeupDepth;
                ev.maxWakeupDepth = req.maxWakeupDepth;
                ev.coalescedCount = 1;
                ev.wakeupStatus = targetStatus;
                ev.at = now;

                append(inboxPath(t.subscriber), ev.toJson().toString() ~ "\n");
                notified ~= t.subscriber;

                if (req.deliveryMode == DeliveryMode.urgent)
                {
                    if (targetStatus == "delivered")
                    {
                        WakeupRecord wr = WakeupRecord(
                            req.eventId, t.subscriber, req.objectId, nextSeq, nextVer,
                            req.origin, req.reason, req.wakeupDepth + 1, req.maxWakeupDepth, now);
                        append(wakeupsPath, wr.toJson().toString() ~ "\n");
                        wakeupsTriggered ~= t.subscriber;
                    }
                    else
                    {
                        wakeupsSuppressed ~= t.subscriber ~ ":" ~ targetStatus;
                    }
                }
            }

            if (onStage !is null)
                onStage("after_inboxes");

            res.ok = true;
            res.duplicate = false;
            res.conflict = false;
            res.eventId = req.eventId;
            res.objectId = req.objectId;
            res.seq = nextSeq;
            res.version_ = nextVer;
            res.currentVersion = nextVer;
            res.memoryRef = memRef;
            res.notifiedSubscribers = notified;
            res.wakeupsTriggered = wakeupsTriggered;
            res.wakeupsSuppressed = wakeupsSuppressed;
            res.wakeupStatus = overallWakeupStatus;

            idx["seq"] = JSONValue(nextSeq);
            versionsMap[req.objectId] = JSONValue(nextVer);
            eventsMap[req.eventId] = res.toJson();
            idx["object_versions"] = versionsMap;
            idx["events"] = eventsMap;
            atomicWriteFile(memoryIndexPath, idx.toPrettyString() ~ "\n");

            if (onStage !is null)
                onStage("after_index");

            appendWalLog("committed", req.eventId, req.objectId, nextSeq, nextVer, "");
            safeRemove(walActivePath);
            return res;
        }
        catch (Exception e)
        {
            rollbackFromWal(wal, e.msg);
            throw new MailboxError("io_error", "commit_delta rolled back: " ~ e.msg);
        }
    }

    /// Reads lean inbox events for `subscriber`.
    MailboxEvent[] readInbox(string subscriber, bool includeAcked = false, size_t limit = 0)
    {
        ensure();
        auto sub = subscriber.strip;
        if (!sub.length)
            return [];
        auto path = inboxPath(sub);
        if (!exists(path))
            return [];

        auto ackState = loadAckState(sub);
        MailboxEvent[] out_;
        foreach (line; readText(path).split('\n'))
        {
            auto t = line.strip;
            if (!t.length)
                continue;
            auto ev = MailboxEvent.fromJson(parseJSON(t));
            if (!includeAcked && isAcked(ackState, ev))
                continue;
            out_ ~= ev;
        }
        if (limit > 0 && out_.length > limit)
            out_ = out_[$ - limit .. $];
        return out_;
    }

    /// Builds a coalesced digest for `subscriber`, optionally acknowledging/draining included events.
    DigestResult digest(string subscriber, bool consume = false)
    {
        auto sub = subscriber.strip;
        DigestResult res;
        res.subscriber = sub;
        if (!sub.length)
            return res;

        auto raw = readInbox(sub, false, 0);
        res.rawEventCount = raw.length;
        res.events = coalesceEvents(raw);
        res.coalescedCount = res.events.length;
        foreach (ref e; res.events)
            if (e.deliveryMode == DeliveryMode.urgent)
                res.hasUrgent = true;
        res.markdown = formatDigestEnvelope(res);

        if (consume && raw.length)
        {
            long maxSeq;
            foreach (ref e; raw)
                if (e.seq > maxSeq)
                    maxSeq = e.seq;
            ack(sub, maxSeq, "");
            res.consumed = true;
        }
        return res;
    }

    /// Drains all unread inbox events into a coalesced digest.
    DigestResult drain(string subscriber)
    {
        return digest(subscriber, true);
    }

    /// Marks inbox events acknowledged up to `upToSeq`, by exact `eventId`, or all unread if both are empty/0.
    long ack(string subscriber, long upToSeq = 0, string eventId = "")
    {
        ensure();
        auto sub = subscriber.strip;
        if (!sub.length)
            throw new MailboxError("bad_request", "subscriber is required");

        auto ackState = loadAckState(sub);
        long prevCursor = getLong(ackState, "cursor_seq", 0);
        JSONValue ids = ("event_ids" in ackState && ackState["event_ids"].type == JSONType.object)
            ? ackState["event_ids"] : JSONValue.emptyObject;

        if (eventId.strip.length)
        {
            ids[eventId.strip] = JSONValue(true);
        }
        else if (upToSeq > 0)
        {
            if (upToSeq > prevCursor)
                prevCursor = upToSeq;
        }
        else
        {
            foreach (ref e; readInbox(sub, false, 0))
                if (e.seq > prevCursor)
                    prevCursor = e.seq;
        }

        ackState["cursor_seq"] = JSONValue(prevCursor);
        ackState["event_ids"] = ids;
        ackState["updated_at"] = JSONValue(nowIso());
        atomicWriteFile(inboxAckPath(sub), ackState.toPrettyString() ~ "\n");
        return prevCursor;
    }

    /// Fetches a shared memory record by canonical `object_id` (or `mem:<object_id>@v<version>`) and optional `version`.
    bool getMemory(string objectIdOrRef, out MemoryEntry entry, long requestedVersion = 0)
    {
        ensure();
        string obj = objectIdOrRef.strip;
        long ver = requestedVersion;
        string parsedObj;
        long parsedVer;
        if (parseMemoryRef(obj, parsedObj, parsedVer))
        {
            obj = parsedObj;
            if (ver <= 0)
                ver = parsedVer;
        }
        else
        {
            obj = normalizeObjectId(obj);
        }
        if (!obj.length)
            return false;

        if (ver > 0)
        {
            if (!exists(memoryHistoryPath))
                return false;
            bool found;
            foreach (line; readText(memoryHistoryPath).split('\n'))
            {
                auto t = line.strip;
                if (!t.length)
                    continue;
                auto m = MemoryEntry.fromJson(parseJSON(t));
                if (m.objectId == obj && m.version_ == ver)
                {
                    entry = m;
                    found = true;
                }
            }
            return found;
        }

        auto ep = entryPath(obj);
        if (!exists(ep))
            return false;
        entry = MemoryEntry.fromJson(parseJSON(readText(ep)));
        return true;
    }

    /// Lists latest shared memory pool entries, optionally filtered by `object_id` prefix.
    MemoryEntry[] listMemory(string prefix = "")
    {
        ensure();
        auto idx = loadMemoryIndex();
        auto normPrefix = normalizeObjectId(prefix);
        MemoryEntry[] out_;
        if ("object_versions" in idx && idx["object_versions"].type == JSONType.object)
        {
            string[] keys;
            foreach (string k, _; idx["object_versions"].object)
                if (!normPrefix.length || (k.length >= normPrefix.length && k[0 .. normPrefix.length] == normPrefix))
                    keys ~= k;
            keys.sort();
            foreach (k; keys)
            {
                MemoryEntry m;
                if (getMemory(k, m))
                    out_ ~= m;
            }
        }
        return out_;
    }

    JSONValue[] readWakeups(string subscriber = "", size_t limit = 50)
    {
        ensure();
        return readJsonlFiltered(wakeupsPath, "target_subscriber", subscriber.strip, limit);
    }

    JSONValue[] readWal(size_t limit = 50)
    {
        ensure();
        return readJsonlFiltered(walPath, "", "", limit);
    }

private:
    JSONValue loadSubscribersDoc()
    {
        if (!exists(subscribersPath))
        {
            JSONValue empty = JSONValue.emptyObject;
            empty["objects"] = JSONValue.emptyObject;
            empty["burst"] = BurstState.init.toJson();
            return empty;
        }
        return parseJSON(readText(subscribersPath));
    }

    JSONValue loadMemoryIndex()
    {
        if (!exists(memoryIndexPath))
        {
            JSONValue idx = JSONValue.emptyObject;
            idx["seq"] = JSONValue(0L);
            idx["object_versions"] = JSONValue.emptyObject;
            idx["events"] = JSONValue.emptyObject;
            return idx;
        }
        return parseJSON(readText(memoryIndexPath));
    }

    JSONValue loadAckState(string subscriber)
    {
        auto p = inboxAckPath(subscriber);
        if (!exists(p))
        {
            JSONValue o = JSONValue.emptyObject;
            o["cursor_seq"] = JSONValue(0L);
            o["event_ids"] = JSONValue.emptyObject;
            return o;
        }
        return parseJSON(readText(p));
    }

    bool isAcked(JSONValue ackState, const ref MailboxEvent ev)
    {
        if (ev.seq > 0 && ev.seq <= getLong(ackState, "cursor_seq", 0))
            return true;
        if ("event_ids" in ackState && ackState["event_ids"].type == JSONType.object &&
            ev.eventId in ackState["event_ids"].object)
            return true;
        return false;
    }

    void appendWalLog(string status, string eventId, string objectId, long seq, long version_, string detail)
    {
        JSONValue rec = JSONValue.emptyObject;
        rec["status"] = JSONValue(status);
        rec["event_id"] = JSONValue(eventId);
        rec["object_id"] = JSONValue(objectId);
        rec["seq"] = JSONValue(seq);
        rec["version"] = JSONValue(version_);
        if (detail.length)
            rec["detail"] = JSONValue(detail);
        rec["at"] = JSONValue(nowIso());
        append(walPath, rec.toString() ~ "\n");
    }

    void rollbackFromWal(JSONValue wal, string detail)
    {
        auto obj = getStr(wal, "object_id");
        auto prevIdx = getStr(wal, "prev_index");
        if (prevIdx.length)
            atomicWriteFile(memoryIndexPath, prevIdx);

        if (obj.length)
        {
            auto ep = entryPath(obj);
            if (getBool(wal, "had_entry", false))
                atomicWriteFile(ep, getStr(wal, "prev_entry"));
            else
                safeRemove(ep);
        }

        truncateFile(memoryHistoryPath, cast(size_t) getLong(wal, "history_len", 0));
        truncateFile(wakeupsPath, cast(size_t) getLong(wal, "wakeups_len", 0));

        if ("inbox_sizes" in wal && wal["inbox_sizes"].type == JSONType.object)
        {
            foreach (string path, v; wal["inbox_sizes"].object)
                if (v.type == JSONType.integer)
                    truncateFile(path, cast(size_t) v.integer);
        }

        appendWalLog("rolled_back",
            getStr(wal, "event_id"), obj,
            getLong(wal, "seq", 0), getLong(wal, "version", 0), detail);
        safeRemove(walActivePath);
    }
}

private string generateEventId(const ref CommitDeltaRequest req, long seqHint)
{
    auto seed = format("%s|%s|%s|%s|%s|%s|%s|%s",
        req.objectId, req.producerAgent, cast(string) req.op, req.expectedVersion,
        seqHint, req.interfaceSummary, req.diffRef, nowIso());
    auto hex = toHexString!(LetterCase.lower)(sha256Of(cast(const(ubyte)[]) seed));
    return "evt-" ~ hex[0 .. 16].idup;
}

private string safeFileKey(string raw) @safe
{
    import std.ascii : isAlphaNum;
    auto buf = appender!string;
    foreach (c; raw)
    {
        if (isAlphaNum(cast(char) c) || c == '-' || c == '_')
            buf ~= c;
        else
            buf ~= '_';
        if (buf.data.length >= 40)
            break;
    }
    auto hash = toHexString!(LetterCase.lower)(sha256Of(cast(const(ubyte)[]) raw));
    auto prefix = buf.data.length ? buf.data : "key";
    return prefix ~ "-" ~ hash[0 .. 12].idup;
}

private void atomicWriteFile(string path, string content)
{
    mkdirRecurse(dirName(path));
    auto tmp = path ~ ".tmp";
    write(tmp, content);
    rename(tmp, path);
}

private void safeRemove(string path)
{
    if (exists(path))
    {
        try
            remove(path);
        catch (Exception)
        {
        }
    }
}

private long fileSizeOrZero(string path)
{
    if (!exists(path))
        return 0;
    try
        return cast(long) getSize(path);
    catch (Exception)
        return 0;
}

private void truncateFile(string path, size_t targetLen)
{
    if (!exists(path))
        return;
    try
    {
        auto sz = getSize(path);
        if (sz <= targetLen)
            return;
        if (targetLen == 0)
        {
            safeRemove(path);
            return;
        }
        auto data = cast(const(ubyte)[]) read(path, targetLen);
        auto tmp = path ~ ".tmp";
        write(tmp, data);
        rename(tmp, path);
    }
    catch (Exception)
    {
    }
}

private JSONValue[] readJsonlFiltered(string path, string filterKey, string filterVal, size_t limit)
{
    JSONValue[] out_;
    if (!exists(path))
        return out_;
    foreach (line; readText(path).split('\n'))
    {
        auto t = line.strip;
        if (!t.length)
            continue;
        auto j = parseJSON(t);
        if (filterKey.length && filterVal.length && getStr(j, filterKey) != filterVal)
            continue;
        out_ ~= j;
    }
    if (limit > 0 && out_.length > limit)
        out_ = out_[$ - limit .. $];
    return out_;
}

private string nowIso()
{
    return Clock.currTime(UTC()).toISOString();
}

private string getStr(JSONValue j, string key, string fallback = "")
{
    if (j.type == JSONType.object && key in j.object && j[key].type == JSONType.string)
        return j[key].str;
    return fallback;
}

private long getLong(JSONValue j, string key, long fallback)
{
    if (j.type == JSONType.object && key in j.object && j[key].type == JSONType.integer)
        return j[key].integer;
    return fallback;
}

private bool getBool(JSONValue j, string key, bool fallback)
{
    if (j.type == JSONType.object && key in j.object)
    {
        if (j[key].type == JSONType.true_)
            return true;
        if (j[key].type == JSONType.false_)
            return false;
    }
    return fallback;
}

private string[] getStrArray(JSONValue j, string key)
{
    string[] out_;
    if (j.type == JSONType.object && key in j.object && j[key].type == JSONType.array)
        foreach (item; j[key].array)
            if (item.type == JSONType.string)
                out_ ~= item.str;
    return out_;
}

private JSONValue toStringArrayJson(const string[] items)
{
    JSONValue arr = JSONValue.emptyArray;
    foreach (s; items)
        arr.array ~= JSONValue(s);
    return arr;
}
