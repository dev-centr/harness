module harness.server;

import harness.closeout : closeoutPayload;
import harness.gpudecomp : gpuDecompInfo;
import harness.lz4 : lz4BackendInfo;
import harness.mailbox;
import harness.mixr;
import harness.models;
import harness.pathcheck;
import harness.planstack;
import harness.session;
import harness.store;
import harness.styleprofile;
import harness.temporal;
import harness.toolblobs;
import harness.turnstatus;
import harness.waitgraph;
import harness.warning_policy;
import harness.zstd : zstdBackendInfo;

import std.array : split;
import std.algorithm : endsWith, startsWith;
import std.conv : to;
import std.datetime.timezone;
import std.file : exists, readText, thisExePath;
import std.json : JSONType, JSONValue, parseJSON;
import std.socket;
import std.stdio : writeln;
import std.path : buildPath, dirName;
import std.string : indexOf, strip;
import std.uri : decodeComponent;

struct ServerContext
{
    ChatStore store;
    Mixr mixr;
    TemporalEngine temporal;
    PathHealthReport pathHealth;
    string webDir;
}

void runServer(string chatRoot, string host = "127.0.0.1", ushort port = 8765, Policy policy = Policy.balanced,
    PathHealthReport initialPathHealth = PathHealthReport.init)
{
    ServerContext ctx;
    ctx.store.root = chatRoot;
    ctx.pathHealth = initialPathHealth.checked ? initialPathHealth : ensureWindowsPathHealth();
    if (ctx.store.listNodeIds().length == 0)
        ctx.store.initSession("Harness desk");
    if (ctx.pathHealth.status == "fixed" || ctx.pathHealth.status == "error")
        ctx.store.appendMetathread("env_health", ctx.pathHealth.toJson());

    if (ctx.store.loadAllNodes().length <= 1)
    {
        ctx.store.setTurnStatus("coordinator", TurnStatus.needsFollowup, "Ready for next instruction");
        ctx.store.spawn("coordinator", NodeType.discussion, "release-plan", "release", "demo seed");
        ctx.store.setTurnStatus("release-plan", TurnStatus.needsFollowup, "Confirm target platforms before tagging");
        ctx.store.spawn("coordinator", NodeType.task, "docs-sync", "", "demo seed");
        ctx.store.setTurnStatus("docs-sync", TurnStatus.needsReview, "Merge docs#3 onto main — ready to inspect");
        ctx.store.spawn("coordinator", NodeType.task, "bitwarden-22642", "", "demo seed");
        ctx.store.setTurnStatus("bitwarden-22642", TurnStatus.inProgress, "Retry bitwarden#22642");
        ctx.store.spawn("coordinator", NodeType.task, "freecli-prohelp", "", "demo seed");
        ctx.store.setTurnStatus("freecli-prohelp", TurnStatus.blocked, "CLA blocked on org");
    }

    ctx.mixr.policy = policy;
    ctx.temporal.store = ctx.store;
    // Non-fatal startup retention sweep for expired (>48h default) tool calls/outputs.
    try
    {
        ToolBlobStore tbs = { root: chatRoot };
        auto pol = loadPolicy(chatRoot);
        auto rep = tbs.compactAll(pol, false, false);
        if (rep.toolCallsCompressed + rep.toolOutputsCompressed > 0)
            ctx.store.appendMetathread("tool_compaction", rep.toJson());
    }
    catch (Exception)
    {
    }
    ctx.webDir = "web";
    if (!exists(buildPath(ctx.webDir, "index.html")))
    {
        import std.file : thisExePath;
        ctx.webDir = buildPath(dirName(thisExePath()), "..", "..", "web");
    }

    auto addr = parseAddress(host, port);
    auto listener = new Socket(AddressFamily.INET, SocketType.STREAM, ProtocolType.TCP);
    listener.bind(addr);
    listener.listen(10);
    scope (exit)
        listener.close();

    writeln("Harness desk http://", host, ":", port, "  chat_root=", chatRoot, "  (tgc via Tgc_default)");

    for (;;)
    {
        Socket client = listener.accept();
        scope (exit)
            client.close();
        ubyte[65536] buf;
        auto n = client.receive(buf);
        if (n <= 0)
            continue;
        auto req = cast(string) buf[0 .. n];
        auto resp = handleRequest(ctx, req);
        client.send(cast(ubyte[]) resp);
    }
}

string handleRequest(ref ServerContext ctx, string req)
{
    auto lineEnd = req.indexOf("\r\n");
    if (lineEnd < 0)
        return errorResponse(400, "bad request");
    auto parts = req[0 .. lineEnd].split(' ');
    if (parts.length < 2)
        return errorResponse(400, "bad request");
    auto method = parts[0];
    auto target = parts[1];
    auto qm = target.indexOf('?');
    string path = qm >= 0 ? target[0 .. qm] : target;
    string query = qm >= 0 ? target[qm + 1 .. $] : "";

    string body;
    auto bi = req.indexOf("\r\n\r\n");
    if (bi >= 0 && method == "POST")
        body = req[bi + 4 .. $];

    if (path.startsWith("/api/session"))
    {
        auto answered = dispatchSession(ctx.store, &ctx.mixr, method, path, query, body);
        return formatResponse(answered.code, answered.ctype, answered.body);
    }

    if (method == "GET")
    {
        if (path == "/" || path == "/index.html")
            return fileResponse(buildPath(ctx.webDir, "index.html"), "text/html");
        if (path.startsWith("/static/"))
            return fileResponse(buildPath(ctx.webDir, path[8 .. $]), mimeFor(path));
        if (path == "/api/graph")
        {
            JSONValue nodes = JSONValue.emptyArray;
            foreach (n; ctx.store.loadAllNodes())
                if (!n.hidden)
                    nodes.array ~= n.toJson();
            JSONValue o = JSONValue.emptyObject;
            o["graph"] = ctx.store.loadGraph().toJson();
            o["nodes"] = nodes;
            return jsonResponse(200, o);
        }
        if (path == "/api/metathread")
        {
            JSONValue o = JSONValue.emptyObject;
            JSONValue la = JSONValue.emptyArray;
            foreach (l; ctx.store.readMetathread(50))
                la.array ~= l;
            o["lines"] = la;
            return jsonResponse(200, o);
        }
        if (path.startsWith("/api/nodes/") && path.endsWith("/chat"))
        {
            auto segs = path.split('/');
            if (segs.length >= 4)
            {
                auto expand = queryParam(query, "expand", "false") == "true";
                JSONValue o = JSONValue.emptyObject;
                JSONValue la = JSONValue.emptyArray;
                foreach (l; ctx.store.readChat(segs[3], 100, expand))
                    la.array ~= l;
                o["lines"] = la;
                return jsonResponse(200, o);
            }
        }
        if (path.startsWith("/api/nodes/") && path.endsWith("/context"))
        {
            auto segs = path.split('/');
            if (segs.length >= 5)
            {
                ContextPolicy cp;
                cp.keepRecentToolPairs = cast(size_t) parseQueryInt(queryParam(query, "keepRecent", "4"), 4);
                cp.stripOlderToolOutputs = queryParam(query, "stripOutputs", "true") != "false";
                cp.stripOlderToolInputs = queryParam(query, "stripInputs", "false") == "true";
                cp.maxInlineToolOutputBytes = cast(size_t) parseQueryInt(queryParam(query, "maxOutputBytes", "8192"), 8192);
                ToolBlobStore tbs = { root: ctx.store.root };
                return jsonResponse(200, tbs.buildModelContext(segs[3], cp).toJson());
            }
        }
        if (path.startsWith("/api/nodes/") && path.indexOf("/tool-blobs/") > 0)
        {
            auto segs = path.split('/');
            if (segs.length >= 6 && segs[4] == "tool-blobs")
            {
                auto nodeId = segs[3];
                auto blobId = segs[5];
                ToolBlobStore tbs = { root: ctx.store.root };
                auto pol = loadPolicy(ctx.store.root);
                auto gpuOverride = queryParam(query, "gpu", "");
                if (gpuOverride.length)
                    pol.gpuDecompress = gpuOverride;
                try
                {
                    validatePolicy(pol);
                    JSONValue rec;
                    BlobReadResult br;
                    if (!tbs.getBlobById(nodeId, blobId, pol, rec, br))
                        return errorResponse(404, "unknown tool blob: " ~ blobId);
                    JSONValue o = JSONValue.emptyObject;
                    o["nodeId"] = JSONValue(nodeId);
                    o["blobId"] = JSONValue(blobId);
                    o["line"] = rec;
                    o["text"] = JSONValue(br.text);
                    o["decompressedBy"] = JSONValue(br.decompressedBy);
                    o["gpuFallback"] = JSONValue(br.gpuFallback);
                    if (br.fallbackReason.length)
                        o["fallbackReason"] = JSONValue(br.fallbackReason);
                    return jsonResponse(200, o);
                }
                catch (Exception e)
                {
                    return errorResponse(400, e.msg);
                }
            }
        }
        if (path == "/api/tool-blobs/stats")
        {
            ToolBlobStore tbs = { root: ctx.store.root };
            return jsonResponse(200, tbs.storageStats(queryParam(query, "node", "")));
        }
        if (path == "/api/tool-blobs/policy")
        {
            JSONValue o = JSONValue.emptyObject;
            o["policy"] = loadPolicy(ctx.store.root).toJson();
            o["catalog"] = codecCatalogJson();
            return jsonResponse(200, o);
        }
        if (path == "/api/temporal")
        {
            string viewScope = queryParam(query, "scope", "global");
            string at = queryParam(query, "at", "");
            double zoom = queryParam(query, "zoom", "1").to!double;
            return jsonResponse(200, ctx.temporal.snapshot(viewScope, at, zoom));
        }
        if (path == "/api/plan-queue")
        {
            // Cross-cutting speculative plan stack — proxies plan-stackd (not a 4th view mode).
            return jsonResponse(200, fetchOverview());
        }
        if (path == "/api/env-health")
        {
            return jsonResponse(200, ctx.pathHealth.toJson());
        }
        if (path == "/api/statuses")
        {
            return jsonResponse(200, turnStatusCatalogPayload());
        }
        if (path == "/api/mailbox/subscribers")
        {
            MailboxStore mb = { root: ctx.store.root };
            return jsonResponse(200, mb.listSubscribers(queryParam(query, "object", "")));
        }
        if (path == "/api/mailbox/inbox")
        {
            MailboxStore mb = { root: ctx.store.root };
            auto sub = queryParam(query, "subscriber", "");
            if (!sub.length)
                return errorResponse(400, "missing subscriber");
            auto inc = queryParam(query, "includeAcked", "false") == "true";
            auto lim = parseQueryInt(queryParam(query, "limit", "0"), 0);
            auto evs = mb.readInbox(sub, inc, lim > 0 ? cast(size_t) lim : 0);
            JSONValue o = JSONValue.emptyObject;
            o["subscriber"] = JSONValue(sub);
            JSONValue arr = JSONValue.emptyArray;
            foreach (ref e; evs)
                arr.array ~= e.toJson();
            o["events"] = arr;
            o["count"] = JSONValue(cast(long) evs.length);
            return jsonResponse(200, o);
        }
        if (path == "/api/mailbox/digest")
        {
            MailboxStore mb = { root: ctx.store.root };
            auto sub = queryParam(query, "subscriber", "");
            if (!sub.length)
                return errorResponse(400, "missing subscriber");
            auto consume = queryParam(query, "consume", "false") == "true";
            return jsonResponse(200, mb.digest(sub, consume).toJson());
        }
        if (path == "/api/mailbox/memory")
        {
            MailboxStore mb = { root: ctx.store.root };
            auto obj = queryParam(query, "object", "");
            if (obj.length)
            {
                auto ver = cast(long) parseQueryInt(queryParam(query, "version", "0"), 0);
                MemoryEntry entry;
                if (!mb.getMemory(obj, entry, ver))
                    return errorResponse(404, "unknown memory object: " ~ obj);
                return jsonResponse(200, entry.toJson());
            }
            auto entries = mb.listMemory(queryParam(query, "prefix", ""));
            JSONValue o = JSONValue.emptyObject;
            JSONValue arr = JSONValue.emptyArray;
            foreach (ref m; entries)
                arr.array ~= m.toJson();
            o["entries"] = arr;
            o["count"] = JSONValue(cast(long) entries.length);
            return jsonResponse(200, o);
        }
        if (path == "/api/mailbox/burst")
        {
            MailboxStore mb = { root: ctx.store.root };
            return jsonResponse(200, mb.getBurstState().toJson());
        }
        if (path == "/api/mailbox/wakeups")
        {
            MailboxStore mb = { root: ctx.store.root };
            auto sub = queryParam(query, "subscriber", "");
            auto lim = parseQueryInt(queryParam(query, "limit", "50"), 50);
            auto items = mb.readWakeups(sub, lim > 0 ? cast(size_t) lim : 50);
            JSONValue o = JSONValue.emptyObject;
            JSONValue arr = JSONValue.emptyArray;
            foreach (ref it; items)
                arr.array ~= it;
            o["wakeups"] = arr;
            return jsonResponse(200, o);
        }
        if (path == "/api/mailbox/wal")
        {
            MailboxStore mb = { root: ctx.store.root };
            auto lim = parseQueryInt(queryParam(query, "limit", "50"), 50);
            auto items = mb.readWal(lim > 0 ? cast(size_t) lim : 50);
            JSONValue o = JSONValue.emptyObject;
            JSONValue arr = JSONValue.emptyArray;
            foreach (ref it; items)
                arr.array ~= it;
            o["wal"] = arr;
            return jsonResponse(200, o);
        }
        if (path == "/api/health" || path == "/health")
        {
            JSONValue comp = JSONValue.emptyObject;
            comp["zstd"] = zstdBackendInfo().toJson();
            comp["lz4"] = lz4BackendInfo().toJson();
            comp["gpu"] = gpuDecompInfo().toJson();

            JSONValue o = JSONValue.emptyObject;
            o["ok"] = JSONValue(true);
            o["name"] = JSONValue("harness");
            o["version"] = JSONValue(harnessVersion);
            o["mixr"] = ctx.mixr.statusJson();
            o["pathHealth"] = ctx.pathHealth.toJson();
            o["zstd"] = zstdBackendInfo().toJson();
            o["compression"] = comp;
            return jsonResponse(200, o);
        }
        if (path == "/v1/models")
        {
            JSONValue data = JSONValue.emptyArray;
            foreach (id; [
                    "z-ai/glm-5.3-flash", "z-ai/glm-5.3", "minimax/minimax-m3",
                    "moonshotai/kimi-k3", "deepseek/deepseek-chat", "mixr-router"
                ])
            {
                JSONValue m = JSONValue.emptyObject;
                m["id"] = JSONValue(id);
                m["object"] = JSONValue("model");
                data.array ~= m;
            }
            JSONValue o = JSONValue.emptyObject;
            o["object"] = JSONValue("list");
            o["data"] = data;
            return jsonResponse(200, o);
        }
    }
    else if (method == "POST")
    {
        auto j = body.length ? parseJSON(body) : JSONValue.emptyObject;
        if (path == "/api/env-health/recheck")
        {
            ctx.pathHealth = ensureWindowsPathHealth();
            if (ctx.pathHealth.status == "fixed" || ctx.pathHealth.status == "error")
                ctx.store.appendMetathread("env_health", ctx.pathHealth.toJson());
            return jsonResponse(200, ctx.pathHealth.toJson());
        }
        if (path == "/api/mailbox/subscribe")
        {
            MailboxStore mb = { root: ctx.store.root };
            try
            {
                auto sub = ("subscriber" in j && j["subscriber"].type == JSONType.string) ? j["subscriber"].str : "";
                auto obj = ("object_id" in j && j["object_id"].type == JSONType.string) ? j["object_id"].str
                    : (("object" in j && j["object"].type == JSONType.string) ? j["object"].str : "");
                auto urgentOnly = ("urgent_only" in j && j["urgent_only"].type == JSONType.true_);
                auto entries = mb.subscribe(sub, obj, urgentOnly);
                JSONValue o = JSONValue.emptyObject;
                o["object_id"] = JSONValue(normalizeObjectId(obj));
                JSONValue arr = JSONValue.emptyArray;
                foreach (ref e; entries)
                    arr.array ~= e.toJson();
                o["subscribers"] = arr;
                return jsonResponse(200, o);
            }
            catch (MailboxError e)
            {
                return errorResponse(400, e.msg);
            }
        }
        if (path == "/api/mailbox/unsubscribe")
        {
            MailboxStore mb = { root: ctx.store.root };
            try
            {
                auto sub = ("subscriber" in j && j["subscriber"].type == JSONType.string) ? j["subscriber"].str : "";
                auto obj = ("object_id" in j && j["object_id"].type == JSONType.string) ? j["object_id"].str
                    : (("object" in j && j["object"].type == JSONType.string) ? j["object"].str : "");
                JSONValue o = JSONValue.emptyObject;
                o["removed"] = JSONValue(mb.unsubscribe(sub, obj));
                return jsonResponse(200, o);
            }
            catch (MailboxError e)
            {
                return errorResponse(400, e.msg);
            }
        }
        if (path == "/api/mailbox/drain")
        {
            MailboxStore mb = { root: ctx.store.root };
            auto sub = ("subscriber" in j && j["subscriber"].type == JSONType.string) ? j["subscriber"].str : "";
            if (!sub.length)
                return errorResponse(400, "missing subscriber");
            return jsonResponse(200, mb.drain(sub).toJson());
        }
        if (path == "/api/mailbox/ack")
        {
            MailboxStore mb = { root: ctx.store.root };
            try
            {
                auto sub = ("subscriber" in j && j["subscriber"].type == JSONType.string) ? j["subscriber"].str : "";
                auto seq = ("seq" in j && j["seq"].type == JSONType.integer) ? j["seq"].integer : 0L;
                auto evId = ("event_id" in j && j["event_id"].type == JSONType.string) ? j["event_id"].str : "";
                JSONValue o = JSONValue.emptyObject;
                o["subscriber"] = JSONValue(sub);
                o["cursor_seq"] = JSONValue(mb.ack(sub, seq, evId));
                return jsonResponse(200, o);
            }
            catch (MailboxError e)
            {
                return errorResponse(400, e.msg);
            }
        }
        if (path == "/api/mailbox/burst")
        {
            MailboxStore mb = { root: ctx.store.root };
            auto active = ("active" in j && j["active"].type == JSONType.true_);
            auto sub = ("subscriber" in j && j["subscriber"].type == JSONType.string) ? j["subscriber"].str : "";
            auto reason = ("reason" in j && j["reason"].type == JSONType.string) ? j["reason"].str : "";
            return jsonResponse(200, mb.setBurst(active, sub, reason).toJson());
        }
        if (path == "/api/commit-delta")
        {
            MailboxStore mb = { root: ctx.store.root };
            try
            {
                auto deltaReq = CommitDeltaRequest.fromJson(j);
                auto res = mb.commitDelta(deltaReq);
                return jsonResponse(res.conflict ? 409 : 200, res.toJson());
            }
            catch (MailboxError e)
            {
                return errorResponse(e.code == "cas_conflict" ? 409 : 400, e.msg);
            }
        }
        if (path == "/api/warning-policy/check")
        {
            auto policy = ("policy" in j && j["policy"].type == JSONType.string && j["policy"].str.length)
                ? parseWarningPolicy(j["policy"].str)
                : (("policy_path" in j && j["policy_path"].type == JSONType.string)
                    ? loadWarningPolicyFile(j["policy_path"].str) : WarningPolicy.init);
            BatchGateInput input;
            input.compilerOutput = ("compiler_output" in j && j["compiler_output"].type == JSONType.string) ? j["compiler_output"].str : "";
            input.toolchainHint = ("toolchain" in j && j["toolchain"].type == JSONType.string) ? j["toolchain"].str : "auto";
            input.testExitCode = ("test_exit_code" in j && j["test_exit_code"].type == JSONType.integer) ? cast(int) j["test_exit_code"].integer : 0;
            input.testFailed = ("test_failed" in j && j["test_failed"].type == JSONType.true_) || input.testExitCode != 0;
            input.testOutput = ("test_output" in j && j["test_output"].type == JSONType.string) ? j["test_output"].str : "";
            input.changelogNote = ("changelog_note" in j && j["changelog_note"].type == JSONType.string) ? j["changelog_note"].str : "";
            input.strict = ("strict" in j && j["strict"].type == JSONType.true_);
            if ("baseline_output" in j && j["baseline_output"].type == JSONType.string)
                input.baseline = parseDiagnostics(j["baseline_output"].str, input.toolchainHint);
            if ("changed_files" in j && j["changed_files"].type == JSONType.array)
                foreach (cf; j["changed_files"].array)
                    if (cf.type == JSONType.string)
                        input.changedFiles ~= cf.str;
            return jsonResponse(200, evaluateMicroBatch(policy, input).toJson());
        }
        if (path == "/api/warning-policy/explain")
        {
            auto policy = ("policy" in j && j["policy"].type == JSONType.string && j["policy"].str.length)
                ? parseWarningPolicy(j["policy"].str)
                : (("policy_path" in j && j["policy_path"].type == JSONType.string)
                    ? loadWarningPolicyFile(j["policy_path"].str) : WarningPolicy.init);
            auto text = ("output" in j && j["output"].type == JSONType.string) ? j["output"].str
                : (("line" in j && j["line"].type == JSONType.string) ? j["line"].str : "");
            auto hint = ("toolchain" in j && j["toolchain"].type == JSONType.string) ? j["toolchain"].str : "auto";
            auto diags = parseDiagnostics(text, hint);
            JSONValue arr = JSONValue.emptyArray;
            foreach (ref d; diags)
                arr.array ~= explainDiagnostic(policy, d).toJson();
            JSONValue o = JSONValue.emptyObject;
            o["policy"] = JSONValue(policy.name);
            o["decisions"] = arr;
            return jsonResponse(200, o);
        }
        if (path == "/api/tool-event")
        {
            try
            {
                auto nodeId = j["nodeId"].str;
                auto kind = ("kind" in j && j["kind"].type == JSONType.string) ? j["kind"].str
                    : (("event_kind" in j && j["event_kind"].type == JSONType.string) ? j["event_kind"].str : "tool_output");
                if (kind != "tool_call" && kind != "tool_output")
                    return errorResponse(400, "kind must be tool_call or tool_output");
                auto toolName = ("tool_name" in j && j["tool_name"].type == JSONType.string) ? j["tool_name"].str
                    : (("tool" in j && j["tool"].type == JSONType.string) ? j["tool"].str : "");
                auto callId = ("tool_call_id" in j && j["tool_call_id"].type == JSONType.string) ? j["tool_call_id"].str
                    : (("call_id" in j && j["call_id"].type == JSONType.string) ? j["call_id"].str : "");
                auto text = ("text" in j && j["text"].type == JSONType.string) ? j["text"].str : "";
                auto summary = ("summary" in j && j["summary"].type == JSONType.string) ? j["summary"].str : "";
                auto isError = ("tool_is_error" in j && j["tool_is_error"].type == JSONType.true_) ||
                    ("is_error" in j && j["is_error"].type == JSONType.true_);
                auto at = ("at" in j && j["at"].type == JSONType.string) ? j["at"].str : "";

                size_t lineNo = kind == "tool_call"
                    ? ctx.store.appendToolCall(nodeId, toolName, callId, text, summary, at)
                    : ctx.store.appendToolOutput(nodeId, toolName, callId, text, isError, summary, at);
                auto rec = ctx.store.readChat(nodeId, 1, false);
                JSONValue o = JSONValue.emptyObject;
                o["line"] = JSONValue(cast(long) lineNo);
                if (rec.length)
                    o["record"] = rec[$ - 1];
                return jsonResponse(200, o);
            }
            catch (Exception e)
            {
                return errorResponse(400, e.msg);
            }
        }
        if (path == "/api/tool-blobs/policy")
        {
            try
            {
                auto current = loadPolicy(ctx.store.root);
                if ("codec" in j && j["codec"].type == JSONType.string)
                {
                    current.codec = j["codec"].str;
                    if ("compressionLevel" !in j)
                        current.compressionLevel = defaultLevelForCodec(current.codec);
                }
                if ("compressionLevel" in j && j["compressionLevel"].type == JSONType.integer)
                    current.compressionLevel = cast(int) j["compressionLevel"].integer;
                if ("retentionHours" in j && j["retentionHours"].type == JSONType.integer)
                    current.retentionHours = cast(int) j["retentionHours"].integer;
                if ("minCompressBytes" in j && j["minCompressBytes"].type == JSONType.integer)
                    current.minCompressBytes = cast(uint) j["minCompressBytes"].integer;
                if ("useDictionary" in j && (j["useDictionary"].type == JSONType.true_ || j["useDictionary"].type == JSONType.false_))
                    current.useDictionary = j["useDictionary"].boolean;
                if ("dictSizeBytes" in j && j["dictSizeBytes"].type == JSONType.integer)
                    current.dictSizeBytes = cast(uint) j["dictSizeBytes"].integer;
                if ("compressOnCapture" in j && (j["compressOnCapture"].type == JSONType.true_ || j["compressOnCapture"].type == JSONType.false_))
                    current.compressOnCapture = j["compressOnCapture"].boolean;
                if ("gpuDecompress" in j && j["gpuDecompress"].type == JSONType.string)
                    current.gpuDecompress = j["gpuDecompress"].str;
                savePolicy(ctx.store.root, current);
                JSONValue o = JSONValue.emptyObject;
                o["policy"] = current.toJson();
                o["catalog"] = codecCatalogJson();
                return jsonResponse(200, o);
            }
            catch (Exception e)
            {
                return errorResponse(400, e.msg);
            }
        }
        if (path == "/api/tool-blobs/compact")
        {
            try
            {
                ToolBlobStore tbs = { root: ctx.store.root };
                auto pol = loadPolicy(ctx.store.root);
                if ("codec" in j && j["codec"].type == JSONType.string)
                {
                    pol.codec = j["codec"].str;
                    if ("compressionLevel" !in j)
                        pol.compressionLevel = defaultLevelForCodec(pol.codec);
                }
                if ("compressionLevel" in j && j["compressionLevel"].type == JSONType.integer)
                    pol.compressionLevel = cast(int) j["compressionLevel"].integer;
                if ("retentionHours" in j && j["retentionHours"].type == JSONType.integer)
                    pol.retentionHours = cast(int) j["retentionHours"].integer;
                if ("gpuDecompress" in j && j["gpuDecompress"].type == JSONType.string)
                    pol.gpuDecompress = j["gpuDecompress"].str;
                auto force = ("force" in j && j["force"].type == JSONType.true_);
                auto trainDict = ("trainDict" in j && j["trainDict"].type == JSONType.true_);
                auto nodeId = ("nodeId" in j && j["nodeId"].type == JSONType.string) ? j["nodeId"].str : "";
                auto rep = nodeId.length
                    ? tbs.compactNode(nodeId, pol, force)
                    : tbs.compactAll(pol, force, trainDict);
                return jsonResponse(200, rep.toJson());
            }
            catch (Exception e)
            {
                return errorResponse(400, e.msg);
            }
        }
        if (path == "/api/tool-blobs/train-dict")
        {
            try
            {
                ToolBlobStore tbs = { root: ctx.store.root };
                auto dictSize = ("dictSizeBytes" in j && j["dictSizeBytes"].type == JSONType.integer)
                    ? cast(size_t) j["dictSizeBytes"].integer : 32_768;
                return jsonResponse(200, tbs.trainSessionDictionary(dictSize));
            }
            catch (Exception e)
            {
                return errorResponse(400, e.msg);
            }
        }
        if (path == "/api/message" || path == "/api/edit-event")
        {
            auto nodeId = j["nodeId"].str;
            auto text = j["text"].str;
            auto role = ("role" in j) ? j["role"].str : "user";
            auto event = ChatLine(role, text, cast(int) text.split.length);
            if ("producing_agent" in j) event.producingAgent = ProducingAgent.fromJson(j["producing_agent"]);
            if (path == "/api/edit-event") event.eventKind = "edit";
            else if ("event_kind" in j && j["event_kind"].type == JSONType.string && j["event_kind"].str.length)
                event.eventKind = j["event_kind"].str;
            if ("tool_name" in j && j["tool_name"].type == JSONType.string)
                event.toolName = j["tool_name"].str;
            if ("tool_call_id" in j && j["tool_call_id"].type == JSONType.string)
                event.toolCallId = j["tool_call_id"].str;
            if ("tool_is_error" in j && j["tool_is_error"].type == JSONType.true_)
                event.toolIsError = true;
            if ("summary" in j && j["summary"].type == JSONType.string)
                event.summary = j["summary"].str;
            if ("at" in j && j["at"].type == JSONType.string)
                event.at = j["at"].str;
            if ("turnStatus" in j && j["turnStatus"].type == JSONType.string && j["turnStatus"].str.length)
            {
                TurnStatus ts;
                if (!tryParseTurnStatus(j["turnStatus"].str, ts))
                    return errorResponse(400, "invalid turnStatus: " ~ j["turnStatus"].str);
                event.turnStatus = ts;
            }
            if ("turnStatusReason" in j && j["turnStatusReason"].type == JSONType.string)
                event.turnStatusReason = j["turnStatusReason"].str;
            else if ("reason" in j && j["reason"].type == JSONType.string)
                event.turnStatusReason = j["reason"].str;
            auto extractTools = ("extract_tools" in j && j["extract_tools"].type == JSONType.true_);
            size_t lineNo;
            if (extractTools && event.eventKind == "message")
            {
                auto lines = ctx.store.appendMessageExtractingTools(nodeId, event);
                lineNo = lines.length ? lines[0] : 0;
            }
            else
            {
                lineNo = ctx.store.appendChat(nodeId, event);
            }
            JSONValue o = JSONValue.emptyObject;
            o["line"] = JSONValue(lineNo);
            auto updatedNode = ctx.store.loadNode(nodeId);
            if (updatedNode.turnStatus != TurnStatus.none)
            {
                o["turnStatus"] = JSONValue(cast(string) updatedNode.turnStatus);
                o["turnStatusReason"] = JSONValue(updatedNode.turnStatusReason);
                o["node"] = updatedNode.toJson();
            }
            if (role == "user" && event.eventKind == "message")
            {
                NodeRecord spawned;
                if (ctx.store.proposeSpawnFromMessage(nodeId, text, spawned))
                    o["spawned"] = spawned.toJson();
            }
            return jsonResponse(200, o);
        }
        if (path == "/api/spawn")
        {
            auto child = ctx.store.spawn(j["parentId"].str, parseNodeType(j["type"].str),
                ("title" in j) ? j["title"].str : "", ("topic" in j) ? j["topic"].str : "",
                ("reason" in j) ? j["reason"].str : "",
                ("disambiguation" in j) && j["disambiguation"].boolean);
            auto plan = ctx.mixr.route(child, ("title" in j) ? j["title"].str : "");
            ctx.mixr.applyToNode(child, plan);
            string explicitModel = ("model" in j && j["model"].type == JSONType.string) ? j["model"].str : "";
            string styleMode = ("styleMode" in j && j["styleMode"].type == JSONType.string) ? j["styleMode"].str : "";
            auto choice = applyStyle(ctx.store, child, explicitModel, styleMode);
            JSONValue route = JSONValue.emptyObject;
            route["node"] = JSONValue(child.id);
            foreach (string k, v; plan.toJson().object)
                route[k] = v;
            ctx.store.appendMetathread("route", route);
            JSONValue o = JSONValue.emptyObject;
            o["node"] = child.toJson();
            o["route"] = plan.toJson();
            o["style"] = choice.toJson();
            o["closeout"] = closeoutPayload(child);
            o["statusContract"] = JSONValue(turnStatusPromptContract());
            return jsonResponse(200, o);
        }
        if (path == "/api/status")
        {
            auto nodeId = j["nodeId"].str;
            auto summary = ("summary" in j) ? j["summary"].str : "";
            auto reason = ("reason" in j && j["reason"].type == JSONType.string) ? j["reason"].str : summary;
            NodeRecord node;
            if ("turnStatus" in j && j["turnStatus"].type == JSONType.string && j["turnStatus"].str.length)
            {
                TurnStatus ts;
                if (!tryParseTurnStatus(j["turnStatus"].str, ts))
                    return errorResponse(400, "invalid turnStatus: " ~ j["turnStatus"].str);
                node = ctx.store.setTurnStatus(nodeId, ts, reason);
            }
            else
            {
                node = ctx.store.setStatus(nodeId, parseNodeStatus(j["status"].str), summary);
            }
            JSONValue o = JSONValue.emptyObject;
            o["node"] = node.toJson();
            return jsonResponse(200, o);
        }
        if (path == "/api/hide")
        {
            const bool hidden = ("hidden" in j) ? j["hidden"].boolean : true;
            auto node = ctx.store.hideNode(j["nodeId"].str, hidden);
            JSONValue o = JSONValue.emptyObject;
            o["node"] = node.toJson();
            return jsonResponse(200, o);
        }
        if (path == "/api/route")
        {
            auto node = ctx.store.loadNode(j["nodeId"].str);
            auto plan = ctx.mixr.route(node, ("hint" in j) ? j["hint"].str : "");
            ctx.mixr.applyToNode(node, plan);
            ctx.store.saveNode(node);
            JSONValue route = JSONValue.emptyObject;
            route["node"] = JSONValue(node.id);
            foreach (string k, v; plan.toJson().object)
                route[k] = v;
            ctx.store.appendMetathread("route", route);
            WaitCheck[] checks;
            WaitGraph wg = { store: ctx.store };
            auto ok = wg.canProceed(node, checks);
            JSONValue o = JSONValue.emptyObject;
            o["route"] = plan.toJson();
            o["waitGraphOk"] = JSONValue(ok);
            JSONValue ca = JSONValue.emptyArray;
            foreach (c; checks)
            {
                JSONValue co = JSONValue.emptyObject;
                co["nodeId"] = JSONValue(c.nodeId);
                co["mode"] = JSONValue(cast(string) c.mode);
                co["ok"] = JSONValue(c.ok);
                co["status"] = JSONValue(c.status);
                co["message"] = JSONValue(c.message);
                ca.array ~= co;
            }
            o["waitChecks"] = ca;
            return jsonResponse(200, o);
        }
        if (path == "/api/bookmark")
        {
            string[] kw;
            if ("keywords" in j)
                foreach (k; j["keywords"].array)
                    kw ~= k.str;
            ctx.temporal.addBookmark(("scope" in j) ? j["scope"].str : "global", kw,
                ("text" in j) ? j["text"].str : "", ("image" in j) ? j["image"].str : "");
            JSONValue o = JSONValue.emptyObject;
            o["ok"] = JSONValue(true);
            return jsonResponse(200, o);
        }
        if (path == "/api/provider/session")
        {
            // t3code HarnessDriver: map a remote thread to a discussion node under coordinator.
            auto threadId = ("threadId" in j) ? j["threadId"].str : "";
            auto title = ("title" in j) ? j["title"].str : "t3-thread";
            if (!title.length)
                title = "t3-thread";
            string nodeId = ("resumeNodeId" in j) ? j["resumeNodeId"].str : "";
            NodeRecord node;
            if (nodeId.length)
            {
                try
                    node = ctx.store.loadNode(nodeId);
                catch (Exception)
                    nodeId = "";
            }
            if (!nodeId.length)
            {
                node = ctx.store.spawn("coordinator", NodeType.discussion, title,
                    threadId, "t3code provider session");
                auto plan = ctx.mixr.route(node, title);
                ctx.mixr.applyToNode(node, plan);
                ctx.store.saveNode(node);
            }
            JSONValue o = JSONValue.emptyObject;
            o["sessionId"] = JSONValue(node.id);
            o["nodeId"] = JSONValue(node.id);
            o["threadId"] = JSONValue(threadId);
            o["title"] = JSONValue(node.title.length ? node.title : title);
            o["mixrModel"] = JSONValue(node.mixrModel);
            o["mixrReason"] = JSONValue(node.mixrReason);
            o["closeout"] = closeoutPayload(node);
            o["statusContract"] = JSONValue(turnStatusPromptContract());
            return jsonResponse(200, o);
        }
        if (path == "/api/provider/turn")
        {
            auto nodeId = j["sessionId"].str;
            auto text = ("input" in j) ? j["input"].str : "";
            const allowSuppressed = ("allowSuppressed" in j) && j["allowSuppressed"].boolean;
            ctx.store.appendChat(nodeId, ChatLine("user", text, cast(int) text.split.length));
            auto node = ctx.store.loadNode(nodeId);
            auto plan = ctx.mixr.route(node, text, allowSuppressed);
            ctx.mixr.applyToNode(node, plan);
            ctx.store.saveNode(node);
            ctx.store.setStatus(nodeId, NodeStatus.running, "t3 turn");

            // Stub assistant until Harness wires live provider completions.
            // Persists route metadata and exercises HARNESS_STATUS extraction end-to-end.
            import std.format : format;
            auto statusContract = turnStatusPromptContract();
            auto assistant = format(
                "Mixr route → **%s** via `%s` (%s).\n\n%s\n\n_Harness received your turn and persisted it on node `%s`. Live model invoke is next; this reply confirms the provider seam._\n\nHARNESS_STATUS: {\"status\":\"needs_followup\",\"reason\":\"Provider seam confirmed; awaiting next turn\"}",
                plan.model, plan.provider, plan.catalogKey, plan.reason, nodeId);
            ctx.store.appendChat(nodeId, ChatLine("assistant", assistant, cast(int) assistant.split.length));
            node = ctx.store.loadNode(nodeId);

            JSONValue o = JSONValue.emptyObject;
            o["sessionId"] = JSONValue(nodeId);
            o["assistantText"] = JSONValue(assistant);
            o["route"] = plan.toJson();
            o["closeout"] = closeoutPayload(node);
            o["turnStatus"] = JSONValue(cast(string) node.turnStatus);
            o["turnStatusReason"] = JSONValue(node.turnStatusReason);
            o["statusContract"] = JSONValue(statusContract);
            return jsonResponse(200, o);
        }
        if (path == "/v1/chat/completions")
        {
            // OpenAI-compat stub: returns Mixr route plan as assistant content.
            string hint;
            if ("messages" in j)
                foreach (m; j["messages"].array)
                    if (("role" in m) && m["role"].str == "user" && ("content" in m))
                        hint = m["content"].str;
            NodeRecord phantom;
            phantom.type = NodeType.task;
            phantom.id = "openai-compat";
            const allowSuppressed = ("allow_suppressed" in j) && j["allow_suppressed"].boolean;
            auto plan = ctx.mixr.route(phantom, hint, allowSuppressed);
            JSONValue message = JSONValue.emptyObject;
            message["role"] = JSONValue("assistant");
            message["content"] = JSONValue(plan.toJson().toString());
            JSONValue choice = JSONValue.emptyObject;
            choice["index"] = JSONValue(0);
            choice["message"] = message;
            choice["finish_reason"] = JSONValue("stop");
            JSONValue o = JSONValue.emptyObject;
            o["id"] = JSONValue("harness-mixr");
            o["object"] = JSONValue("chat.completion");
            o["model"] = JSONValue(("model" in j) ? j["model"].str : plan.model);
            JSONValue choices = JSONValue.emptyArray;
            choices.array ~= choice;
            o["choices"] = choices;
            o["route"] = plan.toJson();
            o["statusContract"] = JSONValue(turnStatusPromptContract());
            return jsonResponse(200, o);
        }
    }
    return jsonResponse(404, JSONValue(["error": JSONValue("not found")]));
}

private string queryParam(string query, string key, string defaultVal)
{
    foreach (part; query.split('&'))
    {
        auto eq = part.indexOf('=');
        if (eq < 0)
            continue;
        if (part[0 .. eq] == key)
        {
            try
                return decodeComponent(part[eq + 1 .. $]);
            catch (Exception)
                return part[eq + 1 .. $];
        }
    }
    return defaultVal;
}

private int parseQueryInt(string raw, int fallback)
{
    try
        return to!int(raw);
    catch (Exception)
        return fallback;
}

private string jsonResponse(int code, JSONValue payload)
{
    auto body = payload.toString();
    return formatResponse(code, "application/json; charset=utf-8", body);
}

private string errorResponse(int code, string msg)
{
    return jsonResponse(code, JSONValue(["error": JSONValue(msg)]));
}

private string fileResponse(string path, string ctype)
{
    if (!exists(path))
        return jsonResponse(404, JSONValue(["error": JSONValue("missing file")]));
    return formatResponse(200, ctype, readText(path));
}

private string formatResponse(int code, string ctype, string body)
{
    import std.format : format;
    string status = code == 200 ? "OK" : (code == 404 ? "Not Found" : (code == 409 ? "Conflict" : (code == 400 ? "Bad Request" : "Error")));
    return format("HTTP/1.1 %s %s\r\nContent-Type: %s\r\nContent-Length: %s\r\nConnection: close\r\n\r\n%s",
        code, status, ctype, body.length, body);
}

private string mimeFor(string path)
{
    if (path.endsWith(".css"))
        return "text/css";
    if (path.endsWith(".js"))
        return "application/javascript";
    if (path.endsWith(".html"))
        return "text/html";
    return "application/octet-stream";
}
