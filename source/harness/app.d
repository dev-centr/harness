module harness.app;

import harness.acp;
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
import harness.turnstatus;

import std.array : split;
import std.conv : to;
import std.getopt;
import std.json : JSONValue;
import std.stdio;

int main(string[] args)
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
    bool proposeSpawn;
    getopt(args, "node", &node, "role", &role, "text", &text, "propose-spawn", &proposeSpawn,
        "turn-status", &turnStatusStr, "reason", &reason);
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
    auto lineNo = store.appendChat(node, line);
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

void printUsage()
{
    writeln(`harness — DevCentr actor-model harness (D + tgc)

Commands:
  harness init <chat-root> [--title=...]
  harness spawn <chat-root> --parent=... --type=task|discussion|disambiguation [--title=...] [--model=...] [--style=...]
  harness message <chat-root> --node=... --text=... [--role=...] [--turn-status=...] [--reason=...] [--propose-spawn]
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
  harness mcp <chat-root>
  harness acp <chat-root>
`);
}
