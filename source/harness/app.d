module harness.app;

import harness.acp;
import harness.bench;
import harness.gpudecomp;
import harness.lz4;
import harness.mailbox;
import harness.mcp;
import harness.mixr;
import harness.models;
import harness.pathcheck;
import harness.protorpc_service;
import harness.rt;
import protorpc.router : connect;
import harness.server;
import harness.session;
import harness.skillrouter;
import harness.store;
import harness.styleprofile;
import harness.toolblobs;
import harness.turnstatus;
import harness.warning_policy;
import harness.zstd;

import std.array : split;
import std.conv : to;
import std.getopt;
import std.json : JSONValue;
import std.stdio;
import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : runCliWithLaunchWindow, runServiceWithLaunchWindow;

int main(string[] args)
{
    CliLaunchSpec spec;
    spec.toolName = "Harness";
    // mcp and acp speak JSON-RPC on stdin/stdout. Do not capture those streams.
    if (args.length > 1 && (args[1] == "mcp" || args[1] == "acp"))
        return runHarnessCli(args);
    if (args.length > 1 && (args[1] == "serve" || args[1] == "rpc-serve"))
        return runServiceWithLaunchWindow(spec, () => runHarnessCli(args));
    return runCliWithLaunchWindow(spec, () => runHarnessCli(args));
}

int runHarnessCli(string[] args)
{
    auto pathHealth = ensureWindowsPathHealth();
    if (pathHealth.status == "fixed")
        stderr.writeln("[harness] Windows PATH truncation auto-fixed: ", pathHealth.summary,
            " More details: ", pathHealth.detailsUrl);
    else if (pathHealth.status == "error")
        stderr.writeln("[harness] Windows PATH truncation error: ", pathHealth.summary,
            " More details: ", pathHealth.detailsUrl);

    if (args.length < 2)
    {
        printUsage();
        return 1;
    }
    auto cmd = args[1];
    if (cmd == "--version" || cmd == "-V")
    {
        writeln("harness ", harnessVersion);
        return 0;
    }
    if (cmd == "--help" || cmd == "-h" || cmd == "help")
    {
        printUsage();
        return 0;
    }
    args = args[1 .. $];

    switch (cmd)
    {
    case "init":
        return cmdInit(args);
    case "spawn":
        return cmdSpawn(args);
    case "message":
        return cmdMessage(args);
    case "status":
        return cmdStatus(args);
    case "statuses":
        return cmdStatuses(args);
    case "graph":
        return cmdGraph(args);
    case "serve":
        return cmdServe(args, pathHealth);
    case "route":
        return cmdRoute(args);
    case "prompt":
        return cmdPrompt(args);
    case "steer":
        return cmdSteer(args);
    case "interrupt":
        return cmdInterrupt(args);
    case "cancel":
        return cmdCancel(args);
    case "complete":
        return cmdComplete(args);
    case "peek":
        return cmdPeek(args);
    case "wait":
        return cmdWait(args);
    case "approve":
        return cmdApprove(args);
    case "mcp":
        return cmdMcp(args);
    case "acp":
        return cmdAcp(args);
    case "rpc-serve":
        return cmdRpcServe(args);
    case "rpc-call":
        return cmdRpcCall(args);
    case "skills":
        return cmdSkills(args);
    case "mailbox":
        return cmdMailbox(args);
    case "commit-delta":
        return cmdCommitDelta(args);
    case "warning-policy":
        return cmdWarningPolicy(args);
    case "tool-event":
        return cmdToolEvent(args);
    case "compact":
        return cmdCompact(args);
    case "tool-blobs":
        return cmdToolBlobs(args);
    case "context":
        return cmdContext(args);
    default:
        printUsage();
        return 1;
    }
}

int cmdInit(string[] args)
{
    string chatRoot;
    string title = "Harness session";
    getopt(args, "title", &title);
    if (args.length < 2)
        return 1;
    chatRoot = args[1];
    ChatStore store = { root: chatRoot };
    auto coord = store.initSession(title);
    JSONValue o = JSONValue.emptyObject;
    o["root"] = JSONValue(coord.id);
    o["path"] = JSONValue(chatRoot);
    writeln(o.toPrettyString());
    return 0;
}

int cmdSpawn(string[] args)
{
    string chatRoot, parent, type, title, topic, reason, model, styleMode;
    bool disambiguation;
    getopt(args, "parent", &parent, "type", &type, "title", &title, "topic", &topic, "reason", &reason,
        "disambiguation", &disambiguation, "model", &model, "style", &styleMode);
    if (args.length < 2 || !parent.length || !type.length)
        return 1;
    chatRoot = args[1];
    ChatStore store = { root: chatRoot };
    auto child = store.spawn(parent, parseNodeType(type), title, topic, reason, disambiguation);
    auto choice = applyStyle(store, child, model, styleMode);
    JSONValue o = JSONValue.emptyObject;
    o["id"] = JSONValue(child.id);
    o["type"] = JSONValue(cast(string) child.type);
    o["address"] = JSONValue(child.address);
    o["styleMode"] = JSONValue(choice.mode);
    o["stylePolarity"] = JSONValue(choice.polarity);
    o["styleProfile"] = JSONValue(choice.profileId);
    o["brief"] = JSONValue(choice.brief);
    writeln(o.toPrettyString());
    return 0;
}

int cmdMessage(string[] args)
{
    string chatRoot, node, role = "user", text, turnStatusStr, reason;
    bool proposeSpawn, extractTools;
    getopt(args, "node", &node, "role", &role, "text", &text, "propose-spawn", &proposeSpawn,
        "turn-status", &turnStatusStr, "reason", &reason, "extract-tools", &extractTools);
    if (args.length < 2 || !node.length || !text.length)
        return 1;
    chatRoot = args[1];
    ChatStore store = { root: chatRoot };
    ChatLine line = ChatLine(role, text, cast(int) text.split.length);
    if (turnStatusStr.length)
    {
        TurnStatus ts;
        if (!tryParseTurnStatus(turnStatusStr, ts))
        {
            stderr.writeln("bad_request: invalid turnStatus: ", turnStatusStr);
            return 1;
        }
        line.turnStatus = ts;
    }
    if (reason.length)
        line.turnStatusReason = reason;
    size_t lineNo;
    size_t[] extractedLines;
    if (extractTools)
    {
        extractedLines = store.appendMessageExtractingTools(node, line);
        lineNo = extractedLines.length ? extractedLines[0] : 0;
    }
    else
    {
        lineNo = store.appendChat(node, line);
    }
    auto updated = store.loadNode(node);
    if (role == "user" && proposeSpawn)
    {
        NodeRecord spawned;
        if (store.proposeSpawnFromMessage(node, text, spawned))
        {
            JSONValue o = JSONValue.emptyObject;
            o["spawned"] = JSONValue(spawned.id);
            o["line"] = JSONValue(lineNo);
            writeln(o.toPrettyString());
            return 0;
        }
    }
    JSONValue o = JSONValue.emptyObject;
    o["line"] = JSONValue(lineNo);
    if (extractTools)
        o["extractedCount"] = JSONValue(cast(long)(extractedLines.length > 0 ? extractedLines.length - 1 : 0));
    if (updated.turnStatus != TurnStatus.none)
    {
        o["turnStatus"] = JSONValue(cast(string) updated.turnStatus);
        o["turnStatusReason"] = JSONValue(updated.turnStatusReason);
    }
    writeln(o.toPrettyString());
    return 0;
}

int cmdStatus(string[] args)
{
    string chatRoot, node, status, summary, turnStatusStr, reason;
    getopt(args, "node", &node, "status", &status, "summary", &summary,
        "turn-status", &turnStatusStr, "reason", &reason);
    if (args.length < 2 || !node.length || (!status.length && !turnStatusStr.length))
        return 1;
    chatRoot = args[1];
    ChatStore store = { root: chatRoot };
    NodeRecord n;
    if (turnStatusStr.length)
    {
        TurnStatus ts;
        if (!tryParseTurnStatus(turnStatusStr, ts))
        {
            stderr.writeln("bad_request: invalid turnStatus: ", turnStatusStr);
            return 1;
        }
        n = store.setTurnStatus(node, ts, reason.length ? reason : summary);
    }
    else
    {
        n = store.setStatus(node, parseNodeStatus(status), summary);
    }
    JSONValue o = JSONValue.emptyObject;
    o["id"] = JSONValue(n.id);
    o["status"] = JSONValue(cast(string) n.status);
    o["summary"] = JSONValue(n.summary);
    if (n.turnStatus != TurnStatus.none)
    {
        o["turnStatus"] = JSONValue(cast(string) n.turnStatus);
        o["turnStatusReason"] = JSONValue(n.turnStatusReason);
        o["awaitingUser"] = JSONValue(n.awaitingUser);
    }
    writeln(o.toPrettyString());
    return 0;
}

int cmdStatuses(string[] args)
{
    cast(void) args;
    writeln(turnStatusCatalogPayload().toPrettyString());
    return 0;
}

int cmdGraph(string[] args)
{
    if (args.length < 2)
        return 1;
    ChatStore store = { root: args[1] };
    JSONValue arr = JSONValue.emptyArray;
    foreach (n; store.loadAllNodes())
        arr.array ~= n.toJson();
    writeln(arr.toPrettyString());
    return 0;
}

int cmdServe(string[] args, PathHealthReport pathHealth)
{
    string chatRoot, host = "127.0.0.1", policy = "balanced";
    uint port = 8765;
    getopt(args, "host", &host, "port", &port, "policy", &policy);
    if (args.length < 2)
        return 1;
    chatRoot = args[1];
    runServer(chatRoot, host, cast(ushort) port, parsePolicy(policy), pathHealth);
    return 0;
}

int cmdRoute(string[] args)
{
    string chatRoot, node, hint, policy = "balanced";
    getopt(args, "node", &node, "hint", &hint, "policy", &policy);
    if (args.length < 2 || !node.length)
        return 1;
    chatRoot = args[1];
    ChatStore store = { root: chatRoot };
    Mixr mixr;
    mixr.policy = parsePolicy(policy);
    auto rec = store.loadNode(node);
    auto plan = mixr.route(rec, hint);
    mixr.applyToNode(rec, plan);
    store.saveNode(rec);
    JSONValue route = JSONValue.emptyObject;
    route["node"] = JSONValue(node);
    foreach (string k, v; plan.toJson().object)
        route[k] = v;
    store.appendMetathread("route", route);
    writeln(plan.toJson().toPrettyString());
    return 0;
}

SessionControl openControl(string[] args)
{
    SessionControl sc;
    sc.store.root = args[1];
    sc.ensure();
    return sc;
}

int writeSession(JSONValue payload)
{
    writeln(payload.toPrettyString());
    return 0;
}

int failSession(SessionError e)
{
    stderr.writeln(e.code, ": ", e.msg);
    return 1;
}

int cmdPrompt(string[] args)
{
    string node, text, caller, key;
    getopt(args, "node", &node, "text", &text, "caller", &caller, "idempotency-key", &key);
    if (args.length < 2 || !node.length || !text.length)
        return 1;
    auto sc = openControl(args);
    try
        return writeSession(sc.prompt(caller, node, text, key));
    catch (SessionError e)
        return failSession(e);
}

int cmdSteer(string[] args)
{
    string node, text, caller;
    getopt(args, "node", &node, "text", &text, "caller", &caller);
    if (args.length < 2 || !node.length || !text.length)
        return 1;
    auto sc = openControl(args);
    try
        return writeSession(sc.steer(caller, node, text));
    catch (SessionError e)
        return failSession(e);
}

int cmdInterrupt(string[] args)
{
    string node, caller;
    getopt(args, "node", &node, "caller", &caller);
    if (args.length < 2 || !node.length)
        return 1;
    auto sc = openControl(args);
    try
        return writeSession(sc.interrupt(caller, node));
    catch (SessionError e)
        return failSession(e);
}

int cmdCancel(string[] args)
{
    string node, caller;
    getopt(args, "node", &node, "caller", &caller);
    if (args.length < 2 || !node.length)
        return 1;
    auto sc = openControl(args);
    try
        return writeSession(sc.cancel(caller, node));
    catch (SessionError e)
        return failSession(e);
}

int cmdComplete(string[] args)
{
    string node, caller, summary, turnStatusStr, reply;
    getopt(args, "node", &node, "caller", &caller, "summary", &summary,
        "turn-status", &turnStatusStr, "reply", &reply);
    if (args.length < 2 || !node.length)
        return 1;
    auto sc = openControl(args);
    try
        return writeSession(sc.complete(caller, node, summary, turnStatusStr, reply));
    catch (SessionError e)
        return failSession(e);
}

int cmdPeek(string[] args)
{
    string node, caller;
    int limit = 8;
    getopt(args, "node", &node, "caller", &caller, "limit", &limit);
    if (args.length < 2 || !node.length)
        return 1;
    auto sc = openControl(args);
    try
        return writeSession(sc.peek(caller, node, limit));
    catch (SessionError e)
        return failSession(e);
}

int cmdWait(string[] args)
{
    string node, target, caller, mode = "warn";
    getopt(args, "node", &node, "target", &target, "caller", &caller, "mode", &mode);
    if (args.length < 2 || !target.length)
        return 1;
    auto sc = openControl(args);
    try
        return writeSession(sc.wait(caller, node, target, mode));
    catch (SessionError e)
        return failSession(e);
}

int cmdApprove(string[] args)
{
    string node, caller, approval, decision;
    getopt(args, "node", &node, "caller", &caller, "approval", &approval, "decision", &decision);
    if (args.length < 2 || !node.length || (decision != "approve" && decision != "deny"))
        return 1;
    auto sc = openControl(args);
    try
        return writeSession(sc.decide(caller, node, approval, decision == "approve"));
    catch (SessionError e)
        return failSession(e);
}

int cmdMcp(string[] args)
{
    if (args.length < 2)
        return 1;
    SessionControl sc;
    sc.store.root = args[1];
    serveMcp(sc);
    return 0;
}

int cmdAcp(string[] args)
{
    if (args.length < 2)
        return 1;
    SessionControl sc;
    sc.store.root = args[1];
    serveAcp(sc);
    return 0;
}

int cmdRpcServe(string[] args)
{
    string listen;
    getopt(args, "listen", &listen);
    if (args.length < 2 || !listen.length)
    {
        stderr.writeln("Usage: harness rpc-serve <chat-root> --listen=<pipe://|unix://|tcp://|grpc://>");
        return 1;
    }
    return serveHarnessRpc(args[1], listen);
}

int cmdRpcCall(string[] args)
{
    string endpoint, method = "health", parent, node, type, title, topic, reason, status, turnStatusStr, summary, role = "user", text;
    bool includeHidden, disambiguation;
    getopt(args,
        "endpoint", &endpoint,
        "method", &method,
        "include-hidden", &includeHidden,
        "parent", &parent,
        "node", &node,
        "type", &type,
        "title", &title,
        "topic", &topic,
        "reason", &reason,
        "disambiguation", &disambiguation,
        "status", &status,
        "turn-status", &turnStatusStr,
        "summary", &summary,
        "role", &role,
        "text", &text);
    if (!endpoint.length)
    {
        stderr.writeln("Usage: harness rpc-call --endpoint=<auto://|pipe://|unix://|tcp://|grpc://> --method=health|graph|spawn|status|message [...]");
        return 1;
    }

    auto tr = connect(endpoint);
    scope (exit) tr.close();
    auto client = new HarnessRpcClient(tr);

    JSONValue nodeToJson(const ref HarnessNodeMsg n)
    {
        JSONValue o = JSONValue.emptyObject;
        o["id"] = JSONValue(n.id);
        o["type"] = JSONValue(n.type);
        o["address"] = JSONValue(n.address);
        o["status"] = JSONValue(n.status);
        o["summary"] = JSONValue(n.summary);
        o["spawnedBy"] = JSONValue(n.spawnedBy);
        o["title"] = JSONValue(n.title);
        o["topic"] = JSONValue(n.topic);
        o["mixrModel"] = JSONValue(n.mixrModel);
        o["hidden"] = JSONValue(n.hidden);
        o["awaitingUser"] = JSONValue(n.awaitingUser);
        if (n.turnStatus.length)
            o["turnStatus"] = JSONValue(n.turnStatus);
        if (n.turnStatusReason.length)
            o["turnStatusReason"] = JSONValue(n.turnStatusReason);
        return o;
    }

    switch (method)
    {
    case "health":
        HarnessHealthResp resp;
        auto r = client.health(resp);
        if (!r.isOk) { stderr.writeln(r.message); return 1; }
        JSONValue o = JSONValue.emptyObject;
        o["version"] = JSONValue(resp.version_);
        o["chatRoot"] = JSONValue(resp.chatRoot);
        o["nodeCount"] = JSONValue(resp.nodeCount);
        o["remoteControlEnabled"] = JSONValue(resp.remoteControlEnabled);
        o["endpoint"] = JSONValue(tr.endpoint());
        writeln(o.toPrettyString());
        return 0;

    case "graph":
        HarnessGraphResp resp;
        auto r = client.getGraph(includeHidden, resp);
        if (!r.isOk) { stderr.writeln(r.message); return 1; }
        JSONValue arr = JSONValue.emptyArray;
        foreach (ref n; resp.nodes)
            arr.array ~= nodeToJson(n);
        writeln(arr.toPrettyString());
        return 0;

    case "spawn":
        HarnessSpawnReq req = HarnessSpawnReq(parent, type, title, topic, reason, disambiguation);
        HarnessSpawnResp resp;
        auto r = client.spawn(req, resp);
        if (!r.isOk) { stderr.writeln(r.message); return 1; }
        writeln(nodeToJson(resp.node).toPrettyString());
        return 0;

    case "status":
        HarnessSetStatusResp resp;
        auto r = client.setStatus(node, status, summary, resp, turnStatusStr);
        if (!r.isOk) { stderr.writeln(r.message); return 1; }
        writeln(nodeToJson(resp.node).toPrettyString());
        return 0;

    case "message":
        HarnessAppendMessageResp resp;
        auto r = client.appendMessage(node, role, text, resp);
        if (!r.isOk) { stderr.writeln(r.message); return 1; }
        JSONValue o = JSONValue.emptyObject;
        o["line"] = JSONValue(resp.lineNumber);
        writeln(o.toPrettyString());
        return 0;

    default:
        stderr.writeln("Unknown RPC method: ", method);
        return 1;
    }
}

int cmdSkills(string[] args)
{
    if (args.length < 2)
    {
        stderr.writeln("Usage: harness skills <sync|query|hook|audit|register-consumer|check-install> [options]");
        return 1;
    }
    auto sub = args[1];
    auto subArgs = args[1 .. $];

    SkillRouterConfig cfg;
    string[] skillsDirs;
    string cachePath, text, workspace, format = "json", name, note, sharedDir;
    int top = 5;
    bool force, noFastPath, noRegisterConsumer;

    getopt(subArgs,
        "skills-dir", &skillsDirs,
        "cache", &cachePath,
        "force", &force,
        "text", &text,
        "top", &top,
        "workspace", &workspace,
        "no-fast-path", &noFastPath,
        "no-register-consumer", &noRegisterConsumer,
        "format", &format,
        "name", &name,
        "note", &note,
        "shared-dir", &sharedDir);

    cfg.skillsDirs = skillsDirs;
    cfg.cachePath = cachePath;
    cfg.forceSync = force;
    cfg.topK = top > 0 ? top : 5;
    cfg.workspaceDir = workspace;
    cfg.noFastPath = noFastPath;
    cfg.noRegisterConsumer = noRegisterConsumer;

    switch (sub)
    {
    case "sync":
        auto idx = syncSkillIndex(cfg);
        writeln(idx.lastSync.toJson().toPrettyString());
        return 0;

    case "query":
        if (!text.length && subArgs.length >= 2)
            text = subArgs[1];
        if (!text.length)
        {
            stderr.writeln("Usage: harness skills query --text=\"...\" [--top=5] [--workspace=.] [--skills-dir=...] [--cache=...] [--no-fast-path] [--format=json|envelope]");
            return 1;
        }
        auto res = routeSkills(text, cfg);
        if (format == "envelope")
            writeln(res.envelope);
        else
            writeln(res.toJson().toPrettyString());
        return 0;

    case "hook":
        import std.array : appender;
        auto buf = appender!string;
        char[4096] chunk = void;
        while (!stdin.eof)
        {
            auto s = stdin.rawRead(chunk[]);
            if (!s.length)
                break;
            buf ~= s;
        }
        auto hookFmt = format == "json" ? "generic" : format;
        auto outJson = runSkillHook(buf.data, hookFmt, cfg);
        writeln(outJson.toString());
        return 0;

    case "audit":
        auto idx = syncSkillIndex(cfg);
        size_t activeCount = 0;
        foreach (ref s; idx.skills)
            if (!s.suppressed)
                activeCount++;
        JSONValue outJson = JSONValue.emptyObject;
        outJson["total"] = JSONValue(idx.lastSync.total);
        outJson["active"] = JSONValue(activeCount);
        outJson["suppressed"] = JSONValue(idx.lastSync.suppressed);
        outJson["duplicateCount"] = JSONValue(idx.lastSync.duplicates.length);
        JSONValue dupArr = JSONValue.emptyArray;
        foreach (ref d; idx.lastSync.duplicates)
            dupArr.array ~= d.toJson();
        outJson["duplicates"] = dupArr;
        JSONValue cArr = JSONValue.emptyArray;
        foreach (ref c; idx.lastSync.sharedConsumers)
            cArr.array ~= c.toJson();
        outJson["sharedConsumers"] = cArr;
        outJson["cachePath"] = JSONValue(idx.lastSync.cachePath);
        outJson["elapsedMs"] = JSONValue(idx.lastSync.elapsedMs);
        writeln(outJson.toPrettyString());
        return 0;

    case "register-consumer":
        if (!name.length)
        {
            stderr.writeln("Usage: harness skills register-consumer --name=<harness> [--note=\"...\"] [--shared-dir=...]");
            return 1;
        }
        auto targetDir = sharedDir.length ? sharedDir : defaultSharedAgentsSkillsDir();
        auto list = registerSharedConsumer(targetDir, name, note);
        JSONValue outJson = JSONValue.emptyObject;
        outJson["sharedDir"] = JSONValue(targetDir);
        outJson["consumersFile"] = JSONValue(consumersFilePath(targetDir));
        JSONValue cArr = JSONValue.emptyArray;
        foreach (ref c; list)
            cArr.array ~= c.toJson();
        outJson["consumers"] = cArr;
        writeln(outJson.toPrettyString());
        return 0;

    case "check-install":
        if (!name.length && subArgs.length >= 2)
            name = subArgs[1];
        if (!name.length)
        {
            stderr.writeln("Usage: harness skills check-install --name=<skill> [--skills-dir=...] [--cache=...]");
            return 1;
        }
        auto check = checkSkillInstall(name, cfg);
        writeln(check.toJson().toPrettyString());
        return check.allowed ? 0 : 2;

    default:
        stderr.writeln("Unknown skills subcommand: ", sub);
        return 1;
    }
}

int cmdMailbox(string[] args)
{
    if (args.length < 2)
    {
        stderr.writeln("Usage: harness mailbox <subscribe|unsubscribe|list|inbox|drain|digest|ack|burst|memory|wakeups> <chat-root> [options]");
        return 1;
    }
    auto sub = args[1];
    auto subArgs = args[1 .. $];

    string subscriber, objectId, reason, format = "json", eventId;
    bool urgentOnly, includeAcked, consume, burstOn, burstOff, jsonOut;
    int limit;
    long seq, ver;

    getopt(subArgs,
        "subscriber", &subscriber,
        "object", &objectId,
        "urgent-only", &urgentOnly,
        "include-acked", &includeAcked,
        "consume", &consume,
        "format", &format,
        "limit", &limit,
        "seq", &seq,
        "event-id", &eventId,
        "on", &burstOn,
        "off", &burstOff,
        "reason", &reason,
        "version", &ver,
        "json", &jsonOut);

    if (subArgs.length < 2)
    {
        stderr.writeln("Usage: harness mailbox ", sub, " <chat-root> [options]");
        return 1;
    }
    MailboxStore mb = { root: subArgs[1] };

    try
    {
        switch (sub)
        {
        case "subscribe":
            auto entries = mb.subscribe(subscriber, objectId, urgentOnly);
            JSONValue o = JSONValue.emptyObject;
            o["object_id"] = JSONValue(normalizeObjectId(objectId));
            JSONValue arr = JSONValue.emptyArray;
            foreach (ref e; entries)
                arr.array ~= e.toJson();
            o["subscribers"] = arr;
            writeln(o.toPrettyString());
            return 0;

        case "unsubscribe":
            auto removed = mb.unsubscribe(subscriber, objectId);
            JSONValue o = JSONValue.emptyObject;
            o["object_id"] = JSONValue(normalizeObjectId(objectId));
            o["subscriber"] = JSONValue(subscriber);
            o["removed"] = JSONValue(removed);
            writeln(o.toPrettyString());
            return 0;

        case "list":
            writeln(mb.listSubscribers(objectId).toPrettyString());
            return 0;

        case "inbox":
            if (!subscriber.length)
                throw new MailboxError("bad_request", "--subscriber is required");
            auto evs = mb.readInbox(subscriber, includeAcked, limit > 0 ? cast(size_t) limit : 0);
            JSONValue o = JSONValue.emptyObject;
            o["subscriber"] = JSONValue(subscriber);
            JSONValue arr = JSONValue.emptyArray;
            foreach (ref e; evs)
                arr.array ~= e.toJson();
            o["events"] = arr;
            o["count"] = JSONValue(cast(long) evs.length);
            writeln(o.toPrettyString());
            return 0;

        case "drain":
            if (!subscriber.length)
                throw new MailboxError("bad_request", "--subscriber is required");
            auto d = mb.drain(subscriber);
            if (!jsonOut && format == "envelope")
                writeln(d.markdown);
            else
                writeln(d.toJson().toPrettyString());
            return 0;

        case "digest":
            if (!subscriber.length)
                throw new MailboxError("bad_request", "--subscriber is required");
            auto d = mb.digest(subscriber, consume);
            if (!jsonOut && format == "envelope")
                writeln(d.markdown);
            else
                writeln(d.toJson().toPrettyString());
            return 0;

        case "ack":
            if (!subscriber.length)
                throw new MailboxError("bad_request", "--subscriber is required");
            auto cursor = mb.ack(subscriber, seq, eventId);
            JSONValue o = JSONValue.emptyObject;
            o["subscriber"] = JSONValue(subscriber);
            o["cursor_seq"] = JSONValue(cursor);
            if (eventId.length)
                o["acked_event_id"] = JSONValue(eventId);
            writeln(o.toPrettyString());
            return 0;

        case "burst":
            BurstState bs;
            if (burstOn && burstOff)
                throw new MailboxError("bad_request", "pass either --on or --off, not both");
            if (burstOn || burstOff)
                bs = mb.setBurst(burstOn, subscriber, reason);
            else
                bs = mb.getBurstState();
            writeln(bs.toJson().toPrettyString());
            return 0;

        case "memory":
            if (objectId.length)
            {
                MemoryEntry entry;
                if (!mb.getMemory(objectId, entry, ver))
                    throw new MailboxError("not_found", "no shared memory entry for " ~ objectId);
                writeln(entry.toJson().toPrettyString());
            }
            else
            {
                auto entries = mb.listMemory();
                JSONValue o = JSONValue.emptyObject;
                JSONValue arr = JSONValue.emptyArray;
                foreach (ref m; entries)
                    arr.array ~= m.toJson();
                o["entries"] = arr;
                o["count"] = JSONValue(cast(long) entries.length);
                writeln(o.toPrettyString());
            }
            return 0;

        case "wakeups":
            auto items = mb.readWakeups(subscriber, limit > 0 ? cast(size_t) limit : 50);
            JSONValue o = JSONValue.emptyObject;
            JSONValue arr = JSONValue.emptyArray;
            foreach (ref it; items)
                arr.array ~= it;
            o["wakeups"] = arr;
            writeln(o.toPrettyString());
            return 0;

        default:
            stderr.writeln("Unknown mailbox subcommand: ", sub);
            return 1;
        }
    }
    catch (MailboxError e)
    {
        stderr.writeln(e.code, ": ", e.msg);
        return 1;
    }
}

int cmdCommitDelta(string[] args)
{
    CommitDeltaRequest req;
    string opStr = "update", deliveryStr = "latent";
    int added, removed;
    bool jsonOut;
    getopt(args,
        "event-id", &req.eventId,
        "object", &req.objectId,
        "producer", &req.producerAgent,
        "op", &opStr,
        "expected-version", &req.expectedVersion,
        "added", &added,
        "removed", &removed,
        "interface", &req.interfaceSummary,
        "diff-ref", &req.diffRef,
        "summary", &req.summary,
        "invariant", &req.invariants,
        "decision", &req.decisions,
        "artifact", &req.artifactRefs,
        "changelog-note", &req.changelogNote,
        "delivery", &deliveryStr,
        "origin", &req.origin,
        "reason", &req.reason,
        "wakeup-depth", &req.wakeupDepth,
        "max-wakeup-depth", &req.maxWakeupDepth,
        "include-self", &req.includeSelf,
        "json", &jsonOut);

    if (args.length < 2)
    {
        stderr.writeln("Usage: harness commit-delta <chat-root> --object=... --producer=... [options]");
        return 1;
    }
    if (!tryParseDeltaOp(opStr, req.op))
    {
        stderr.writeln("bad_request: invalid op: ", opStr);
        return 1;
    }
    if (!tryParseDeliveryMode(deliveryStr, req.deliveryMode))
    {
        stderr.writeln("bad_request: invalid delivery mode: ", deliveryStr);
        return 1;
    }
    req.lineDelta = LineDelta(added, removed);

    MailboxStore mb = { root: args[1] };
    try
    {
        auto res = mb.commitDelta(req);
        writeln(res.toJson().toPrettyString());
        return res.conflict ? 2 : 0;
    }
    catch (MailboxError e)
    {
        stderr.writeln(e.code, ": ", e.msg);
        return 1;
    }
}

int cmdWarningPolicy(string[] args)
{
    import std.array : appender;
    import std.file : exists, mkdirRecurse, readText, write;
    import std.path : dirName;

    if (args.length < 2)
    {
        stderr.writeln("Usage: harness warning-policy <init|check|explain> [options]");
        return 1;
    }
    auto sub = args[1];
    auto subArgs = args[1 .. $];

    string policyPath, inputPath, baselinePath, testOutputPath, toolchain = "auto", lineText, changelogNote;
    string[] changedFiles;
    int testExit;
    bool strict, force, jsonOut;

    getopt(subArgs,
        "policy", &policyPath,
        "path", &policyPath,
        "input", &inputPath,
        "baseline", &baselinePath,
        "test-output", &testOutputPath,
        "test-exit", &testExit,
        "toolchain", &toolchain,
        "line", &lineText,
        "changed", &changedFiles,
        "changelog-note", &changelogNote,
        "strict", &strict,
        "force", &force,
        "json", &jsonOut);

    string readInputOrStdin(string filePath)
    {
        if (filePath.length)
            return exists(filePath) ? readText(filePath) : "";
        auto buf = appender!string;
        char[4096] chunk = void;
        while (!stdin.eof)
        {
            auto s = stdin.rawRead(chunk[]);
            if (!s.length)
                break;
            buf ~= s;
        }
        return buf.data;
    }

    switch (sub)
    {
    case "init":
        auto target = policyPath.length ? policyPath : ".warning-policy.kdl";
        if (exists(target) && !force)
        {
            stderr.writeln("conflict: policy file already exists: ", target, " (pass --force to overwrite)");
            return 1;
        }
        auto parent = dirName(target);
        if (parent.length && parent != ".")
            mkdirRecurse(parent);
        write(target, defaultWarningPolicyKdl());
        JSONValue o = JSONValue.emptyObject;
        o["path"] = JSONValue(target);
        o["initialized"] = JSONValue(true);
        writeln(o.toPrettyString());
        return 0;

    case "check":
        auto policy = loadWarningPolicyFile(policyPath);
        BatchGateInput input;
        input.compilerOutput = readInputOrStdin(inputPath);
        input.toolchainHint = toolchain;
        input.testExitCode = testExit;
        input.testFailed = testExit != 0;
        if (testOutputPath.length && exists(testOutputPath))
            input.testOutput = readText(testOutputPath);
        if (baselinePath.length && exists(baselinePath))
            input.baseline = parseDiagnostics(readText(baselinePath), toolchain);
        input.changedFiles = changedFiles;
        input.changelogNote = changelogNote;
        input.strict = strict;

        auto res = evaluateMicroBatch(policy, input);
        writeln(res.toJson().toPrettyString());
        return res.passed ? 0 : 2;

    case "explain":
        auto policy = loadWarningPolicyFile(policyPath);
        auto text = lineText.length ? lineText : readInputOrStdin(inputPath);
        auto diags = parseDiagnostics(text, toolchain);
        JSONValue arr = JSONValue.emptyArray;
        foreach (ref d; diags)
            arr.array ~= explainDiagnostic(policy, d).toJson();
        JSONValue o = JSONValue.emptyObject;
        o["policy"] = JSONValue(policy.name);
        o["decisions"] = arr;
        writeln(o.toPrettyString());
        return 0;

    default:
        stderr.writeln("Unknown warning-policy subcommand: ", sub);
        return 1;
    }
}

int cmdToolEvent(string[] args)
{
    string node, kind = "tool_output", toolName, callId, text, summary, at;
    bool isError;
    getopt(args,
        "node", &node,
        "kind", &kind,
        "tool", &toolName,
        "call-id", &callId,
        "text", &text,
        "summary", &summary,
        "is-error", &isError,
        "at", &at);
    if (args.length < 2 || !node.length)
    {
        stderr.writeln("Usage: harness tool-event <chat-root> --node=... --kind=tool_call|tool_output --tool=... [--call-id=...] --text=... [--summary=...] [--is-error] [--at=...]");
        return 1;
    }
    if (kind != "tool_call" && kind != "tool_output")
    {
        stderr.writeln("bad_request: --kind must be tool_call or tool_output");
        return 1;
    }
    ChatStore store = { root: args[1] };
    size_t lineNo;
    if (kind == "tool_call")
        lineNo = store.appendToolCall(node, toolName, callId, text, summary, at);
    else
        lineNo = store.appendToolOutput(node, toolName, callId, text, isError, summary, at);

    auto lines = store.readChat(node, 1, false);
    JSONValue o = JSONValue.emptyObject;
    o["node"] = JSONValue(node);
    o["kind"] = JSONValue(kind);
    o["line"] = JSONValue(cast(long) lineNo);
    if (lines.length)
        o["record"] = lines[$ - 1];
    writeln(o.toPrettyString());
    return 0;
}

int cmdCompact(string[] args)
{
    string node, codec, gpu;
    int level = -999;
    int retentionHours = -1;
    int minBytes = -1;
    bool force, trainDict, noDict;
    getopt(args,
        "node", &node,
        "codec", &codec,
        "level", &level,
        "retention-hours", &retentionHours,
        "min-bytes", &minBytes,
        "gpu", &gpu,
        "force", &force,
        "train-dict", &trainDict,
        "no-dict", &noDict);
    if (args.length < 2)
    {
        stderr.writeln("Usage: harness compact <chat-root> [--node=...] [--codec=zstd|lz4] [--level=...] [--retention-hours=48] [--min-bytes=128] [--gpu=auto|always|off] [--force] [--train-dict] [--no-dict]");
        return 1;
    }
    auto chatRoot = args[1];
    auto policy = loadPolicy(chatRoot);
    if (codec.length)
    {
        policy.codec = codec;
        if (level == -999)
            policy.compressionLevel = defaultLevelForCodec(codec);
    }
    if (level != -999)
        policy.compressionLevel = level;
    if (retentionHours >= 0)
        policy.retentionHours = retentionHours;
    if (minBytes >= 0)
        policy.minCompressBytes = cast(uint) minBytes;
    if (gpu.length)
        policy.gpuDecompress = gpu;
    if (noDict)
        policy.useDictionary = false;

    try
    {
        validatePolicy(policy);
        ToolBlobStore tbs = { root: chatRoot };
        CompactionReport report = node.length
            ? tbs.compactNode(node, policy, force)
            : tbs.compactAll(policy, force, trainDict);
        writeln(report.toJson().toPrettyString());
        return 0;
    }
    catch (Exception e)
    {
        stderr.writeln("error: ", e.msg);
        return 1;
    }
}

int cmdToolBlobs(string[] args)
{
    if (args.length < 2)
    {
        stderr.writeln("Usage: harness tool-blobs <stats|get|policy|train-dict|bench> [chat-root] [options]");
        return 1;
    }
    auto sub = args[1];
    auto subArgs = args[1 .. $];

    string node, blobId, codec, gpu, saveDict, format = "json";
    string[] sources;
    int level = -999;
    int retentionHours = -1;
    int minBytes = -1;
    int dictSize = 32_768;
    int batchSize = 16;
    int maxTrainMb = 8;
    int maxEvalMb = 8;
    bool compressOnCapture, noCompressOnCapture, autoLocal, useDictSet, noDict;

    getopt(subArgs,
        "node", &node,
        "blob", &blobId,
        "codec", &codec,
        "level", &level,
        "retention-hours", &retentionHours,
        "min-bytes", &minBytes,
        "gpu", &gpu,
        "compress-on-capture", &compressOnCapture,
        "no-compress-on-capture", &noCompressOnCapture,
        "dict-size", &dictSize,
        "use-dict", &useDictSet,
        "no-dict", &noDict,
        "auto-local", &autoLocal,
        "source", &sources,
        "batch-size", &batchSize,
        "max-train-mb", &maxTrainMb,
        "max-eval-mb", &maxEvalMb,
        "save-dict", &saveDict,
        "format", &format);

    if (sub == "bench")
    {
        BenchConfig bcfg;
        bcfg.autoLocal = autoLocal;
        bcfg.sources = sources;
        bcfg.dictSizeBytes = dictSize > 0 ? cast(size_t) dictSize : 32_768;
        bcfg.batchSize = batchSize > 0 ? cast(size_t) batchSize : 16;
        bcfg.maxTrainBytes = (maxTrainMb > 0 ? cast(size_t) maxTrainMb : 8) * 1024 * 1024;
        bcfg.maxEvalBytes = (maxEvalMb > 0 ? cast(size_t) maxEvalMb : 8) * 1024 * 1024;
        bcfg.saveDictPath = saveDict;
        try
        {
            auto report = runCompressionBenchmark(bcfg);
            if (format == "markdown" || format == "md")
                writeln(formatBenchMarkdown(report));
            else
                writeln(report.toPrettyString());
            return 0;
        }
        catch (Exception e)
        {
            stderr.writeln("error: ", e.msg);
            return 1;
        }
    }

    if (subArgs.length < 2)
    {
        stderr.writeln("Usage: harness tool-blobs ", sub, " <chat-root> [options]");
        return 1;
    }
    auto chatRoot = subArgs[1];
    ToolBlobStore tbs = { root: chatRoot };

    try
    {
        switch (sub)
        {
        case "stats":
            writeln(tbs.storageStats(node).toPrettyString());
            return 0;

        case "get":
            if (!node.length || !blobId.length)
            {
                stderr.writeln("Usage: harness tool-blobs get <chat-root> --node=... --blob=... [--gpu=auto|always|off]");
                return 1;
            }
            auto policy = loadPolicy(chatRoot);
            if (gpu.length)
                policy.gpuDecompress = gpu;
            validatePolicy(policy);
            JSONValue rec;
            BlobReadResult br;
            if (!tbs.getBlobById(node, blobId, policy, rec, br))
            {
                stderr.writeln("not_found: unknown blob " ~ blobId ~ " in node " ~ node);
                return 1;
            }
            JSONValue o = JSONValue.emptyObject;
            o["node"] = JSONValue(node);
            o["blobId"] = JSONValue(blobId);
            o["record"] = rec;
            o["text"] = JSONValue(br.text);
            o["decompressedBy"] = JSONValue(br.decompressedBy);
            o["gpuFallback"] = JSONValue(br.gpuFallback);
            if (br.fallbackReason.length)
                o["fallbackReason"] = JSONValue(br.fallbackReason);
            writeln(o.toPrettyString());
            return 0;

        case "policy":
            auto policy = loadPolicy(chatRoot);
            bool modified = false;
            if (codec.length)
            {
                policy.codec = codec;
                if (level == -999)
                    policy.compressionLevel = defaultLevelForCodec(codec);
                modified = true;
            }
            if (level != -999) { policy.compressionLevel = level; modified = true; }
            if (retentionHours >= 0) { policy.retentionHours = retentionHours; modified = true; }
            if (minBytes >= 0) { policy.minCompressBytes = cast(uint) minBytes; modified = true; }
            if (gpu.length) { policy.gpuDecompress = gpu; modified = true; }
            if (compressOnCapture) { policy.compressOnCapture = true; modified = true; }
            if (noCompressOnCapture) { policy.compressOnCapture = false; modified = true; }
            if (useDictSet) { policy.useDictionary = true; modified = true; }
            if (noDict) { policy.useDictionary = false; modified = true; }
            if (dictSize > 0 && dictSize != 32_768) { policy.dictSizeBytes = cast(uint) dictSize; modified = true; }
            if (modified)
                savePolicy(chatRoot, policy);
            JSONValue o = JSONValue.emptyObject;
            o["policy"] = policy.toJson();
            o["updated"] = JSONValue(modified);
            o["catalog"] = codecCatalogJson();
            writeln(o.toPrettyString());
            return 0;

        case "train-dict":
            auto size = dictSize > 0 ? cast(size_t) dictSize : 32_768;
            writeln(tbs.trainSessionDictionary(size).toPrettyString());
            return 0;

        default:
            stderr.writeln("Unknown tool-blobs subcommand: ", sub);
            return 1;
        }
    }
    catch (Exception e)
    {
        stderr.writeln("error: ", e.msg);
        return 1;
    }
}

int cmdContext(string[] args)
{
    string node;
    int keepRecent = 4;
    int maxOutputBytes = 8_192;
    bool keepOutputs, stripInputs;
    getopt(args,
        "node", &node,
        "keep-recent", &keepRecent,
        "keep-outputs", &keepOutputs,
        "strip-inputs", &stripInputs,
        "max-output-bytes", &maxOutputBytes);
    if (args.length < 2 || !node.length)
    {
        stderr.writeln("Usage: harness context <chat-root> --node=... [--keep-recent=4] [--keep-outputs] [--strip-inputs] [--max-output-bytes=8192]");
        return 1;
    }
    ToolBlobStore tbs = { root: args[1] };
    ContextPolicy cp;
    cp.keepRecentToolPairs = keepRecent >= 0 ? cast(size_t) keepRecent : 0;
    cp.stripOlderToolOutputs = !keepOutputs;
    cp.stripOlderToolInputs = stripInputs;
    cp.maxInlineToolOutputBytes = maxOutputBytes >= 0 ? cast(size_t) maxOutputBytes : 0;
    auto proj = tbs.buildModelContext(node, cp);
    writeln(proj.toJson().toPrettyString());
    return 0;
}

void printUsage()
{
    writeln(`harness — DevCentr actor-model harness (D + tgc)

Commands:
  harness init <chat-root> [--title=...]
  harness spawn <chat-root> --parent=... --type=task|discussion|disambiguation [--title=...] [--model=...] [--style=...]
  harness message <chat-root> --node=... --text=... [--role=...] [--turn-status=...] [--reason=...] [--propose-spawn] [--extract-tools]
  harness tool-event <chat-root> --node=... --kind=tool_call|tool_output --tool=... [--call-id=...] --text=... [--summary=...] [--is-error] [--at=...]
  harness compact <chat-root> [--node=...] [--codec=zstd|lz4] [--level=...] [--retention-hours=48] [--min-bytes=128] [--gpu=auto|always|off] [--force] [--train-dict] [--no-dict]
  harness tool-blobs <stats|get|policy|train-dict|bench> [chat-root] [options]
  harness context <chat-root> --node=... [--keep-recent=4] [--keep-outputs] [--strip-inputs] [--max-output-bytes=8192]
  harness prompt <chat-root> --node=... --text=... [--caller=...]
  harness steer <chat-root> --node=... --text=... [--caller=...]
  harness interrupt <chat-root> --node=... [--caller=...]
  harness cancel <chat-root> --node=... [--caller=...]
  harness complete <chat-root> --node=... [--summary=...] [--turn-status=...] [--reply=...] [--caller=...]
  harness peek <chat-root> --node=... [--limit=8] [--caller=...]
  harness wait <chat-root> --target=... [--node=...] [--mode=warn|enforce] [--caller=...]
  harness approve <chat-root> --node=... --decision=approve|deny [--approval=...] [--caller=...]
  harness status <chat-root> --node=... [--status=running|done|...] [--turn-status=needs_followup|completed|...] [--reason=...] [--summary=...]
  harness statuses
  harness graph <chat-root>
  harness serve <chat-root> [--port=8765] [--policy=balanced]
  harness rpc-serve <chat-root> --listen=<pipe://...|unix://...|tcp://...|grpc://...>
  harness rpc-call --endpoint=<auto://...|pipe://...|unix://...|tcp://...|grpc://...> --method=health|graph|spawn|status|message [...]
  harness route <chat-root> --node=... [--hint=...]
  harness skills sync [--skills-dir=...] [--cache=...] [--force]
  harness skills query --text="..." [--top=5] [--workspace=.] [--skills-dir=...] [--cache=...] [--no-fast-path] [--format=json|envelope]
  harness skills hook --format=cursor|claude|generic [--top=5] [--workspace=.] [--skills-dir=...] [--cache=...]
  harness skills audit [--skills-dir=...] [--cache=...] [--force]
  harness skills register-consumer --name=<harness> [--note="..."] [--shared-dir=...]
  harness skills check-install --name=<skill> [--skills-dir=...] [--cache=...]
  harness mailbox <subscribe|unsubscribe|list|inbox|drain|digest|ack|burst|memory|wakeups> <chat-root> [options] [--json]
  harness commit-delta <chat-root> --object=... --producer=... [--op=update] [--event-id=...] [--expected-version=-1] [--delivery=latent|urgent] [--json]
  harness warning-policy <init|check|explain> [--policy=...] [--input=FILE] [--toolchain=auto|d|ts|biome|cargo] [--json]
  harness mcp <chat-root>
  harness acp <chat-root>
`);
}
