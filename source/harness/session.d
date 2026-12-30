module harness.session;

import harness.mailbox;
import harness.mixr;
import harness.models;
import harness.skillrouter;
import harness.store;
import harness.styleprofile;
import harness.turnstatus;
import harness.waitgraph;

import std.algorithm : startsWith;
import std.array : split;
import std.conv : to;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : indexOf, strip;

enum harnessVersion = "0.7.2";

/// A caller may steer its own node and its descendants. A child may prompt its parent.
/// It may not steer, interrupt, or cancel an ancestor. `ext:` callers are scoped to this graph.
class SessionError : Exception
{
    string code;

    this(string code, string message, string file = __FILE__, size_t line = __LINE__)
    {
        this.code = code;
        super(message, file, line);
    }
}

struct SessionHttp
{
    int code = 200;
    string ctype = "application/json; charset=utf-8";
    string body;
}

struct SessionControl
{
    ChatStore store;
    Mixr* mixr;
    SkillRouterConfig skillRouter;
    bool autoRouteSkills = true;
    bool autoInjectMailbox = true;

    void ensure()
    {
        store.ensureLayout();
        if (!store.listNodeIds().length)
            store.initSession("Harness session");
    }

    JSONValue list(string caller)
    {
        auto who = normalizeCaller(caller);
        requireRead(who);
        JSONValue nodes = JSONValue.emptyArray;
        foreach (n; store.loadAllNodes())
        {
            if (n.hidden)
                continue;
            auto o = n.toJson();
            JSONValue turn;
            if (findOpenTurn(n.id, turn))
                o["activeTurn"] = turn;
            nodes.array ~= o;
        }
        JSONValue o = JSONValue.emptyObject;
        o["nodes"] = nodes;
        return o;
    }

    JSONValue peek(string caller, string nodeId, int limit)
    {
        auto who = normalizeCaller(caller);
        requireRead(who);
        if (limit <= 0)
            limit = 8;
        if (limit > 40)
            limit = 40;
        auto node = loadOrThrow(nodeId);
        JSONValue lines = JSONValue.emptyArray;
        auto chat = store.readChat(nodeId);
        if (chat.length > cast(size_t) limit)
            chat = chat[$ - cast(size_t) limit .. $];
        foreach (line; chat)
            lines.array ~= line;
        JSONValue o = JSONValue.emptyObject;
        o["node"] = node.toJson();
        o["lines"] = lines;
        JSONValue turn;
        if (findOpenTurn(nodeId, turn))
            o["activeTurn"] = turn;
        return o;
    }

    JSONValue spawn(string caller, string parentId, string type, string title, string topic,
        string reason, bool disambiguation, string model = "", string styleMode = "")
    {
        auto who = normalizeCaller(caller);
        requireControl(who, parentId);
        if (type != "discussion" && type != "task" && type != "disambiguation")
            throw new SessionError("bad_request", "type must be discussion, task, or disambiguation");
        auto child = store.spawn(parentId, parseNodeType(type), title, topic, reason, disambiguation);
        JSONValue route = JSONValue.emptyObject;
        if (mixr !is null)
        {
            auto plan = mixr.route(child, title.length ? title : topic);
            mixr.applyToNode(child, plan);
            route = plan.toJson();
            JSONValue meta = JSONValue.emptyObject;
            meta["node"] = JSONValue(child.id);
            foreach (string k, v; plan.toJson().object)
                meta[k] = v;
            store.appendMetathread("route", meta);
        }
        auto choice = applyStyle(store, child, model, styleMode);
        note(who, "spawn", child.id, "", child.summary);
        JSONValue o = JSONValue.emptyObject;
        o["node"] = child.toJson();
        o["route"] = route;
        o["style"] = choice.toJson();
        return o;
    }

    JSONValue prompt(string caller, string nodeId, string text, string idempotencyKey)
    {
        auto who = normalizeCaller(caller);
        requirePrompt(who, nodeId);
        text = text.strip;
        if (!text.length)
            throw new SessionError("bad_request", "missing text");
        if (idempotencyKey.length)
        {
            JSONValue prior;
            if (findIdempotent(nodeId, idempotencyKey, prior))
                return turnResult(store, nodeId, prior);
        }
        JSONValue open;
        if (findOpenTurn(nodeId, open))
            throw new SessionError("conflict", "node has an open turn");
        auto lineNo = store.appendChat(nodeId, ChatLine("user", text, cast(int) text.split.length));
        auto turnId = nextTurnId(nodeId);
        JSONValue turn = JSONValue.emptyObject;
        turn["id"] = JSONValue(turnId);
        turn["node"] = JSONValue(nodeId);
        turn["caller"] = JSONValue(who);
        turn["state"] = JSONValue("running");
        turn["prompt"] = JSONValue(text);
        turn["steer"] = JSONValue("");
        turn["approvalId"] = JSONValue("");
        turn["approvalAction"] = JSONValue("");
        turn["approvalDetail"] = JSONValue("");
        turn["approvalState"] = JSONValue("");
        turn["idempotencyKey"] = JSONValue(idempotencyKey);
        turn["line"] = JSONValue(lineNo);
        turn["at"] = JSONValue(utcNow());

        JSONValue retrievedSkills = JSONValue.emptyArray;
        string skillEnvelope;
        if (autoRouteSkills)
        {
            try
            {
                auto routed = routeSkills(text, skillRouter);
                foreach (ref m; routed.matches)
                {
                    JSONValue item = JSONValue.emptyObject;
                    item["name"] = JSONValue(m.name);
                    item["path"] = JSONValue(m.path);
                    item["score"] = JSONValue(m.score);
                    item["tier"] = JSONValue(m.tier);
                    retrievedSkills.array ~= item;
                }
                skillEnvelope = routed.envelope;
            }
            catch (Exception)
            {
            }
        }
        turn["retrievedSkills"] = retrievedSkills;
        string mailboxDigestEnvelope;
        JSONValue mailboxDigestJson = JSONValue.emptyObject;
        if (autoInjectMailbox)
        {
            try
            {
                MailboxStore mb = { root: store.root };
                auto drained = mb.digest(nodeId, true);
                if (drained.coalescedCount > 0)
                {
                    mailboxDigestEnvelope = drained.markdown;
                    mailboxDigestJson = drained.toJson();
                    turn["mailboxDigestEvents"] = JSONValue(cast(long) drained.coalescedCount);
                }
            }
            catch (Exception)
            {
            }
        }
        store.appendTurn(nodeId, turn);
        auto summary = clip(text, 80);
        store.setStatus(nodeId, NodeStatus.running, summary);
        note(who, "prompt", nodeId, turnId, summary);
        auto statusContract = turnStatusPromptContract();
        auto res = turnResult(store, nodeId, turn);
        res["retrievedSkills"] = retrievedSkills;
        res["skillEnvelope"] = JSONValue(skillEnvelope);
        if (mailboxDigestEnvelope.length)
        {
            res["mailboxDigest"] = mailboxDigestJson;
            res["mailboxDigestEnvelope"] = JSONValue(mailboxDigestEnvelope);
        }
        res["statusContract"] = JSONValue(statusContract);
        res["effectivePrompt"] = JSONValue(buildPromptEnvelope(text, skillEnvelope, statusContract, mailboxDigestEnvelope));
        return res;
    }

    JSONValue steer(string caller, string nodeId, string text)
    {
        auto who = normalizeCaller(caller);
        requireControl(who, nodeId);
        text = text.strip;
        if (!text.length)
            throw new SessionError("bad_request", "missing text");
        auto turn = requireOpen(nodeId);
        auto state = turn["state"].str;
        if (state != "awaiting_approval")
            state = "steered";
        turn = cloneObject(turn);
        turn["state"] = JSONValue(state);
        turn["steer"] = JSONValue(text);
        turn["at"] = JSONValue(utcNow());
        store.appendTurn(nodeId, turn);
        store.appendChat(nodeId, ChatLine("system", "steer " ~ turn["id"].str ~ ": " ~ clip(text, 120), 0));
        note(who, "steer", nodeId, turn["id"].str, clip(text, 80));
        return turnResult(store, nodeId, turn);
    }

    JSONValue interrupt(string caller, string nodeId)
    {
        return stop(caller, nodeId, "interrupted", "interrupt");
    }

    JSONValue cancel(string caller, string nodeId)
    {
        return stop(caller, nodeId, "cancelled", "cancel");
    }

    JSONValue complete(string caller, string nodeId, string summary, string turnStatusStr = "", string replyText = "")
    {
        auto who = normalizeCaller(caller);
        requireControl(who, nodeId);
        auto turn = requireOpen(nodeId);
        summary = summary.strip;

        TurnStatus resolvedTs = TurnStatus.none;
        if (turnStatusStr.length)
        {
            if (!tryParseTurnStatus(turnStatusStr, resolvedTs))
                throw new SessionError("bad_request", "invalid turnStatus: " ~ turnStatusStr);
        }

        string cleanReply;
        string extractedReason;
        if (replyText.length)
        {
            auto parsed = extractTurnStatus(replyText);
            cleanReply = parsed.cleanText;
            if (resolvedTs == TurnStatus.none && parsed.found)
                resolvedTs = parsed.status;
            if (parsed.found && parsed.reason.length)
                extractedReason = parsed.reason;

            ChatLine assistantLine = ChatLine("assistant", cleanReply, cast(int) cleanReply.split.length);
            assistantLine.turnStatus = resolvedTs;
            assistantLine.turnStatusReason = summary.length ? summary : extractedReason;
            store.appendChat(nodeId, assistantLine, false);
        }

        auto finalReason = summary.length ? summary : extractedReason;
        if (!finalReason.length)
            finalReason = resolvedTs != TurnStatus.none ? turnStatusSpec(resolvedTs).label : "done";

        turn = cloneObject(turn);
        turn["state"] = JSONValue("done");
        if (resolvedTs != TurnStatus.none)
        {
            turn["turnStatus"] = JSONValue(cast(string) resolvedTs);
            turn["turnStatusReason"] = JSONValue(finalReason);
        }
        turn["at"] = JSONValue(utcNow());
        store.appendTurn(nodeId, turn);

        NodeRecord node;
        if (resolvedTs != TurnStatus.none)
        {
            node = store.setTurnStatus(nodeId, resolvedTs, finalReason);
        }
        else
        {
            node = store.setStatus(nodeId, NodeStatus.idle, clip(finalReason, 80));
            node.awaitingUser = false;
            store.saveNode(node);
        }

        auto completeNote = "complete " ~ turn["id"].str;
        if (resolvedTs != TurnStatus.none)
            completeNote ~= " [" ~ cast(string) resolvedTs ~ "]";
        completeNote ~= ": " ~ clip(finalReason, 120);
        store.appendChat(nodeId, ChatLine("system", completeNote, 0));
        note(who, "complete", nodeId, turn["id"].str, clip(finalReason, 80));

        auto res = turnResult(store, nodeId, turn);
        res["nodeStatus"] = JSONValue(cast(string) node.status);
        res["awaitingUser"] = JSONValue(node.awaitingUser);
        if (node.turnStatus != TurnStatus.none)
        {
            res["turnStatus"] = JSONValue(cast(string) node.turnStatus);
            res["turnStatusReason"] = JSONValue(node.turnStatusReason);
        }
        return res;
    }

    JSONValue reportStatus(string caller, string nodeId, string turnStatusStr, string reason = "")
    {
        auto who = normalizeCaller(caller);
        requireControl(who, nodeId);
        TurnStatus ts;
        if (!tryParseTurnStatus(turnStatusStr, ts))
            throw new SessionError("bad_request", "invalid turnStatus: " ~ turnStatusStr);
        auto node = store.setTurnStatus(nodeId, ts, reason);
        note(who, "turn_status", nodeId, "", cast(string) ts ~ (node.turnStatusReason.length ? ": " ~ clip(node.turnStatusReason, 80) : ""));
        JSONValue o = JSONValue.emptyObject;
        o["node"] = node.toJson();
        o["turnStatus"] = JSONValue(cast(string) node.turnStatus);
        o["turnStatusReason"] = JSONValue(node.turnStatusReason);
        o["nodeStatus"] = JSONValue(cast(string) node.status);
        o["awaitingUser"] = JSONValue(node.awaitingUser);
        return o;
    }

    JSONValue wait(string caller, string nodeId, string target, string mode)
    {
        auto who = normalizeCaller(caller);
        auto subscriber = nodeId.length ? nodeId : (isExternal(who) ? "" : who);
        if (!subscriber.length)
            throw new SessionError("bad_request", "missing nodeId");
        requireControl(who, subscriber);
        if (!target.length)
            throw new SessionError("bad_request", "missing target");
        loadOrThrow(target);
        if (mode != "warn" && mode != "enforce")
            throw new SessionError("bad_request", "mode must be warn or enforce");
        auto node = store.loadNode(subscriber);
        bool found;
        foreach (ref w; node.waitOn)
        {
            if (w.node == target)
            {
                w.mode = cast(WaitMode) mode;
                found = true;
            }
        }
        if (!found)
            node.waitOn ~= WaitOn(target, cast(WaitMode) mode);
        store.saveNode(node);
        WaitGraph wg = { store: store };
        auto checks = wg.check(node);
        note(who, "wait", subscriber, "", target ~ " " ~ mode);
        JSONValue o = JSONValue.emptyObject;
        o["node"] = node.toJson();
        o["waitChecks"] = checksJson(checks);
        return o;
    }

    JSONValue requestApproval(string caller, string nodeId, string action, string detail)
    {
        auto who = normalizeCaller(caller);
        requireControl(who, nodeId);
        action = action.strip;
        if (!action.length)
            throw new SessionError("bad_request", "missing action");
        auto turn = requireOpen(nodeId);
        if (turn["approvalState"].str == "pending")
            throw new SessionError("conflict", "approval already pending");
        auto approvalId = turn["id"].str ~ "-a";
        turn = cloneObject(turn);
        turn["state"] = JSONValue("awaiting_approval");
        turn["approvalId"] = JSONValue(approvalId);
        turn["approvalAction"] = JSONValue(action);
        turn["approvalDetail"] = JSONValue(detail);
        turn["approvalState"] = JSONValue("pending");
        turn["at"] = JSONValue(utcNow());
        store.appendTurn(nodeId, turn);
        auto node = store.setStatus(nodeId, NodeStatus.awaitingUser, "approve " ~ action);
        node.awaitingUser = true;
        store.saveNode(node);
        note(who, "approval", nodeId, turn["id"].str, action);
        return turnResult(store, nodeId, turn);
    }

    JSONValue decide(string caller, string nodeId, string approvalId, bool allow)
    {
        auto who = normalizeCaller(caller);
        requireControl(who, nodeId);
        auto turn = requireOpen(nodeId);
        if (turn["approvalState"].str != "pending")
            throw new SessionError("conflict", "no pending approval");
        if (approvalId.length && turn["approvalId"].str != approvalId)
            throw new SessionError("not_found", "unknown approval");
        turn = cloneObject(turn);
        turn["approvalState"] = JSONValue(allow ? "approved" : "denied");
        turn["state"] = JSONValue(allow ? "running" : "cancelled");
        turn["at"] = JSONValue(utcNow());
        store.appendTurn(nodeId, turn);
        auto summary = (allow ? "approved " : "denied ") ~ turn["approvalAction"].str;
        auto node = store.setStatus(nodeId, allow ? NodeStatus.running : NodeStatus.idle, summary);
        node.awaitingUser = false;
        store.saveNode(node);
        note(who, allow ? "approve" : "deny", nodeId, turn["id"].str, summary);
        return turnResult(store, nodeId, turn);
    }

    JSONValue events(long after, string nodeId, int limit)
    {
        if (limit <= 0)
            limit = 100;
        JSONValue o = JSONValue.emptyObject;
        JSONValue rows = JSONValue.emptyArray;
        foreach (rec; store.readEvents(after, nodeId, limit))
            rows.array ~= rec;
        o["events"] = rows;
        return o;
    }

    string subscribe(long after, string nodeId, int limit)
    {
        import std.array : appender;
        auto app = appender!string();
        auto rows = store.readEvents(after, nodeId, limit <= 0 ? 100 : limit);
        if (!rows.length)
            app ~= ": idle\n\n";
        foreach (rec; rows)
        {
            app ~= "id: " ~ rec["seq"].integer.to!string ~ "\n";
            app ~= "event: " ~ rec["verb"].str ~ "\n";
            app ~= "data: " ~ rec.toString() ~ "\n\n";
        }
        return app[];
    }

private:
    JSONValue stop(string caller, string nodeId, string state, string verb)
    {
        auto who = normalizeCaller(caller);
        requireControl(who, nodeId);
        auto turn = requireOpen(nodeId);
        turn = cloneObject(turn);
        if (turn["approvalState"].str == "pending")
            turn["approvalState"] = JSONValue("denied");
        turn["state"] = JSONValue(state);
        turn["at"] = JSONValue(utcNow());
        store.appendTurn(nodeId, turn);
        auto node = store.setStatus(nodeId, NodeStatus.idle, state);
        node.awaitingUser = false;
        store.saveNode(node);
        store.appendChat(nodeId, ChatLine("system", verb ~ " " ~ turn["id"].str, 0));
        note(who, verb, nodeId, turn["id"].str, state);
        return turnResult(store, nodeId, turn);
    }

    void note(string caller, string verb, string nodeId, string turnId, string summary)
    {
        store.appendEvent(verb, nodeId, turnId, caller, summary);
        JSONValue meta = JSONValue.emptyObject;
        meta["node"] = JSONValue(nodeId);
        meta["turn"] = JSONValue(turnId);
        meta["verb"] = JSONValue(verb);
        meta["summary"] = JSONValue(summary);
        store.appendMetathread("session", meta);
    }

    JSONValue requireOpen(string nodeId)
    {
        JSONValue turn;
        if (!findOpenTurn(nodeId, turn))
            throw new SessionError("no_turn", "no open turn");
        return turn;
    }

    bool findOpenTurn(string nodeId, out JSONValue turn)
    {
        JSONValue[string] latest;
        foreach (rec; store.readTurns(nodeId))
        {
            if ("id" !in rec || rec["id"].type != JSONType.string)
                continue;
            latest[rec["id"].str] = rec;
        }
        bool found;
        foreach (id, rec; latest)
        {
            if ("state" !in rec)
                continue;
            auto state = rec["state"].str;
            if (state == "running" || state == "steered" || state == "awaiting_approval")
            {
                turn = rec;
                found = true;
            }
        }
        return found;
    }

    bool findIdempotent(string nodeId, string key, out JSONValue turn)
    {
        bool found;
        foreach (rec; store.readTurns(nodeId))
        {
            if (("idempotencyKey" in rec) && rec["idempotencyKey"].str == key)
            {
                turn = rec;
                found = true;
            }
        }
        return found;
    }

    string nextTurnId(string nodeId)
    {
        return nodeId ~ "-t" ~ (store.readTurns(nodeId).length + 1).to!string;
    }

    NodeRecord loadOrThrow(string nodeId)
    {
        try
            return store.loadNode(nodeId);
        catch (Exception)
            throw new SessionError("not_found", "unknown node: " ~ nodeId);
    }

    void requireRead(string caller)
    {
        if (isExternal(caller))
            return;
        loadOrThrow(caller);
    }

    void requireControl(string caller, string nodeId)
    {
        loadOrThrow(nodeId);
        if (isExternal(caller) || caller == nodeId || ancestorOf(caller, nodeId))
            return;
        throw new SessionError("denied", "caller cannot control " ~ nodeId);
    }

    void requirePrompt(string caller, string nodeId)
    {
        loadOrThrow(nodeId);
        if (isExternal(caller) || caller == nodeId || ancestorOf(caller, nodeId) || ancestorOf(nodeId, caller))
            return;
        throw new SessionError("denied", "caller cannot prompt " ~ nodeId);
    }

    bool ancestorOf(string older, string younger)
    {
        string cur = younger;
        for (int i = 0; i < 64 && cur.length; i++)
        {
            NodeRecord n;
            try
                n = store.loadNode(cur);
            catch (Exception)
                return false;
            if (!n.spawnedBy.length)
                return false;
            if (n.spawnedBy == older)
                return true;
            cur = n.spawnedBy;
        }
        return false;
    }
}

string normalizeCaller(string caller)
{
    return caller.length ? caller : "ext:local";
}

bool isExternal(string caller)
{
    return caller.startsWith("ext:");
}

JSONValue cloneObject(JSONValue j)
{
    JSONValue o = JSONValue.emptyObject;
    if (j.type == JSONType.object)
        foreach (string k, v; j.object)
            o[k] = v;
    return o;
}

JSONValue turnResult(ref ChatStore store, string nodeId, JSONValue turn)
{
    JSONValue o = JSONValue.emptyObject;
        o["nodeId"] = JSONValue(nodeId);
        o["turnId"] = turn["id"];
        o["state"] = turn["state"];
        o["turn"] = turn;
        auto styled = store.loadNode(nodeId);
        if (styled.styleMode.length)
        {
            o["styleMode"] = JSONValue(styled.styleMode);
            o["stylePolarity"] = JSONValue(styled.stylePolarity);
            o["styleProfile"] = JSONValue(styled.styleProfile);
        }
        return o;
}

string clip(string text, size_t max)
{
    if (text.length <= max)
        return text;
    return text[0 .. max];
}

JSONValue checksJson(WaitCheck[] checks)
{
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
    return ca;
}

int sessionHttpCode(string code)
{
    switch (code)
    {
    case "denied":
        return 403;
    case "not_found":
        return 404;
    case "conflict":
    case "no_turn":
        return 409;
    default:
        return 400;
    }
}

SessionHttp dispatchSession(ref ChatStore store, Mixr* mixr, string method, string path, string query, string body)
{
    SessionControl sc;
    sc.store = store;
    sc.mixr = mixr;
    sc.ensure();
    try
    {
        JSONValue j = body.length ? parseJSON(body) : JSONValue.emptyObject;
        auto nodeId = queryValue(query, "node", optStr(j, "nodeId"));
        auto caller = queryValue(query, "caller", optStr(j, "caller"));
        if (method == "GET" && (path == "/api/session" || path == "/api/session/list"))
            return jsonOk(sc.list(caller));
        if (method == "GET" && path == "/api/session/peek")
            return jsonOk(sc.peek(caller, nodeId, toInt(queryValue(query, "limit", "8"))));
        if (method == "GET" && path == "/api/session/events")
            return jsonOk(sc.events(toLong(queryValue(query, "after", "0")), nodeId, toInt(queryValue(query, "limit", "100"))));
        if (method == "GET" && path == "/api/session/subscribe")
        {
            SessionHttp http;
            http.ctype = "text/event-stream; charset=utf-8";
            http.body = sc.subscribe(toLong(queryValue(query, "after", "0")), nodeId, toInt(queryValue(query, "limit", "100")));
            return http;
        }
        if (method != "POST")
            throw new SessionError("not_found", "unknown session route");
        if (path == "/api/session/spawn")
            return jsonOk(sc.spawn(caller, needStr(j, "parentId"), needStr(j, "type"), optStr(j, "title"),
                optStr(j, "topic"), optStr(j, "reason"), optBool(j, "disambiguation"),
                optStr(j, "model"), optStr(j, "styleMode")));
        if (path == "/api/session/prompt")
            return jsonOk(sc.prompt(caller, needStr(j, "nodeId"), needStr(j, "text"), optStr(j, "idempotencyKey")));
        if (path == "/api/session/steer")
            return jsonOk(sc.steer(caller, needStr(j, "nodeId"), needStr(j, "text")));
        if (path == "/api/session/interrupt")
            return jsonOk(sc.interrupt(caller, needStr(j, "nodeId")));
        if (path == "/api/session/cancel")
            return jsonOk(sc.cancel(caller, needStr(j, "nodeId")));
        if (path == "/api/session/complete")
            return jsonOk(sc.complete(caller, needStr(j, "nodeId"), optStr(j, "summary"),
                optStr(j, "turnStatus"), optStr(j, "replyText")));
        if (path == "/api/session/status")
            return jsonOk(sc.reportStatus(caller, needStr(j, "nodeId"), needStr(j, "turnStatus"),
                optStr(j, "reason", optStr(j, "summary"))));
        if (path == "/api/session/wait")
            return jsonOk(sc.wait(caller, optStr(j, "nodeId"), needStr(j, "target"), optStr(j, "mode", "warn")));
        if (path == "/api/session/approval")
            return jsonOk(sc.requestApproval(caller, needStr(j, "nodeId"), needStr(j, "action"), optStr(j, "detail")));
        if (path == "/api/session/approve")
            return jsonOk(sc.decide(caller, needStr(j, "nodeId"), optStr(j, "approvalId"), true));
        if (path == "/api/session/deny")
            return jsonOk(sc.decide(caller, needStr(j, "nodeId"), optStr(j, "approvalId"), false));
        throw new SessionError("not_found", "unknown session route");
    }
    catch (SessionError e)
    {
        JSONValue o = JSONValue.emptyObject;
        o["error"] = JSONValue(e.msg);
        o["code"] = JSONValue(e.code);
        SessionHttp http;
        http.code = sessionHttpCode(e.code);
        http.body = o.toString();
        return http;
    }
    catch (Exception e)
    {
        JSONValue o = JSONValue.emptyObject;
        o["error"] = JSONValue(e.msg);
        o["code"] = JSONValue("bad_request");
        SessionHttp http;
        http.code = 400;
        http.body = o.toString();
        return http;
    }
}

private SessionHttp jsonOk(JSONValue payload)
{
    SessionHttp http;
    http.body = payload.toString();
    return http;
}

private string needStr(JSONValue j, string key)
{
    if (key !in j || j[key].type != JSONType.string || !j[key].str.length)
        throw new SessionError("bad_request", "missing " ~ key);
    return j[key].str;
}

private string optStr(JSONValue j, string key, string fallback = "")
{
    if (j.type == JSONType.object && key in j && j[key].type == JSONType.string)
        return j[key].str;
    return fallback;
}

private bool optBool(JSONValue j, string key)
{
    if (j.type != JSONType.object || key !in j)
        return false;
    auto t = j[key].type;
    if (t == JSONType.true_ || t == JSONType.false_)
        return j[key].boolean;
    return false;
}

private string queryValue(string query, string key, string fallback)
{
    foreach (part; query.split('&'))
    {
        auto eq = part.indexOf('=');
        if (eq > 0 && part[0 .. eq] == key)
            return part[eq + 1 .. $];
    }
    return fallback;
}

private int toInt(string s)
{
    try
        return to!int(s);
    catch (Exception)
        return 0;
}

private long toLong(string s)
{
    try
        return to!long(s);
    catch (Exception)
        return 0;
}
