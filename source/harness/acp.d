module harness.acp;

import harness.mcp : idOf, rpcError, rpcResult;
import harness.rpcframe;
import harness.session;
import harness.turnstatus : turnStatusPromptContract;

import std.algorithm : startsWith;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : baseName;
import std.string : strip;

void serveAcp(ref SessionControl sc)
{
    sc.ensure();
    serveFrames((string message) {
        JSONValue msg;
        try
            msg = parseJSON(message);
        catch (Exception)
        {
            writeNdjson(rpcError(JSONValue(null), -32700, "parse error").toString());
            return;
        }
        JSONValue[] notes;
        bool send;
        auto reply = handleAcp(sc, msg, notes, send);
        foreach (note; notes)
            writeNdjson(note.toString());
        if (send)
            writeNdjson(reply.toString());
    });
}

JSONValue handleAcp(ref SessionControl sc, JSONValue msg, ref JSONValue[] notes, out bool send)
{
    send = ("id" in msg) !is null;
    if ("method" !in msg || msg["method"].type != JSONType.string)
        return rpcError(idOf(msg), -32600, "invalid request");
    auto method = msg["method"].str;
    auto params = ("params" in msg && msg["params"].type == JSONType.object)
        ? msg["params"] : JSONValue.emptyObject;
    auto id = idOf(msg);
    try
    {
        if (method == "initialize")
            return rpcResult(id, initializeResult(params));
        if (method == "session/new")
            return rpcResult(id, sessionNew(sc, params));
        if (method == "session/prompt")
            return rpcResult(id, sessionPrompt(sc, params, notes));
        if (method == "session/cancel")
        {
            send = false;
            sessionCancel(sc, params, notes);
            return JSONValue.emptyObject;
        }
        if (method == "session/resume")
            return rpcResult(id, sessionResume(sc, params, notes));
        if (method == "session/close")
            return rpcResult(id, sessionClose(sc, params, notes));
        if (method.startsWith("$/") || method.startsWith("notifications/"))
        {
            send = false;
            return JSONValue.emptyObject;
        }
        if (!send)
            return JSONValue.emptyObject;
        return rpcError(id, -32601, "method not found");
    }
    catch (SessionError e)
    {
        int code = -32602;
        if (e.code == "not_found")
            code = -32002;
        else if (e.code == "protocol")
            code = -32022;
        return rpcError(id, code, e.msg);
    }
}

private JSONValue initializeResult(JSONValue params)
{
    long requested = 2;
    if ("protocolVersion" in params)
    {
        auto v = params["protocolVersion"];
        if (v.type == JSONType.integer)
            requested = v.integer;
        else if (v.type == JSONType.float_)
            requested = cast(long) v.floating;
        else
            requested = -1;
    }
    if (requested < 2)
        throw new SessionError("protocol", "unsupported protocol version");
    JSONValue prompt = JSONValue.emptyObject;
    JSONValue session = JSONValue.emptyObject;
    session["prompt"] = prompt;
    JSONValue caps = JSONValue.emptyObject;
    caps["session"] = session;
    JSONValue info = JSONValue.emptyObject;
    info["name"] = JSONValue("harness");
    info["title"] = JSONValue("DevCentr Harness");
    info["version"] = JSONValue(harnessVersion);
    JSONValue result = JSONValue.emptyObject;
    result["protocolVersion"] = JSONValue(2);
    result["capabilities"] = caps;
    result["info"] = info;
    result["authMethods"] = JSONValue.emptyArray;
    return result;
}

private JSONValue sessionNew(ref SessionControl sc, JSONValue params)
{
    auto cwd = ("cwd" in params && params["cwd"].type == JSONType.string) ? params["cwd"].str : "";
    auto title = cwd.length ? baseName(cwd) : "acp";
    if (!title.length || title == "." || title == "/")
        title = "acp";
    auto spawned = sc.spawn("ext:acp", "coordinator", "discussion", title, cwd, "acp session", false);
    auto nodeId = spawned["node"]["id"].str;
    JSONValue commands = JSONValue.emptyArray;
    JSONValue result = JSONValue.emptyObject;
    result["sessionId"] = JSONValue(nodeId);
    result["availableCommands"] = commands;
    return result;
}

private JSONValue sessionPrompt(ref SessionControl sc, JSONValue params, ref JSONValue[] notes)
{
    auto sessionId = requireStr(params, "sessionId");
    if ("prompt" !in params || params["prompt"].type != JSONType.array || !params["prompt"].array.length)
        throw new SessionError("bad_request", "prompt must be a non-empty content array");
    auto text = textOf(params["prompt"]);
    if (!text.length)
        throw new SessionError("bad_request", "prompt has no text");
    auto key = ("idempotencyKey" in params && params["idempotencyKey"].type == JSONType.string)
        ? params["idempotencyKey"].str : "";
    auto turned = sc.prompt("ext:acp", sessionId, text, key);
    auto turnId = turned["turnId"].str;
    notes ~= update(sessionId, userMessage(turnId, text));
    notes ~= update(sessionId, stateRunning());
    JSONValue result = JSONValue.emptyObject;
    result["messageId"] = JSONValue(turnId);
    result["statusContract"] = JSONValue(turnStatusPromptContract());
    return result;
}

private void sessionCancel(ref SessionControl sc, JSONValue params, ref JSONValue[] notes)
{
    auto sessionId = requireStr(params, "sessionId");
    try
    {
        sc.interrupt("ext:acp", sessionId);
        notes ~= update(sessionId, stateIdle("cancelled"));
    }
    catch (SessionError e)
    {
        if (e.code != "no_turn")
            throw e;
    }
}

private JSONValue sessionResume(ref SessionControl sc, JSONValue params, ref JSONValue[] notes)
{
    auto sessionId = requireStr(params, "sessionId");
    sc.peek("ext:acp", sessionId, 1);
    if ("replayFrom" in params && params["replayFrom"].type != JSONType.null_)
        throw new SessionError("bad_request", "replay is not supported");
    JSONValue open;
    if (scFindOpen(sc, sessionId))
        notes ~= update(sessionId, stateRunning());
    else
        notes ~= update(sessionId, stateIdle(""));
    JSONValue result = JSONValue.emptyObject;
    result["availableCommands"] = JSONValue.emptyArray;
    return result;
}

private JSONValue sessionClose(ref SessionControl sc, JSONValue params, ref JSONValue[] notes)
{
    auto sessionId = ("sessionId" in params && params["sessionId"].type == JSONType.string)
        ? params["sessionId"].str : "";
    if (sessionId.length)
    {
        try
        {
            sc.cancel("ext:acp", sessionId);
            notes ~= update(sessionId, stateIdle("cancelled"));
        }
        catch (SessionError e)
        {
            if (e.code != "no_turn" && e.code != "not_found")
                throw e;
        }
    }
    return JSONValue.emptyObject;
}

private bool scFindOpen(ref SessionControl sc, string nodeId)
{
    auto peeked = sc.peek("ext:acp", nodeId, 1);
    return ("activeTurn" in peeked) !is null;
}

private string textOf(JSONValue blocks)
{
    string s;
    foreach (b; blocks.array)
    {
        if ("type" !in b)
            continue;
        if (b["type"].str == "text" && "text" in b && b["text"].type == JSONType.string)
            s ~= b["text"].str;
        else if (b["type"].str == "resource_link" && "uri" in b && b["uri"].type == JSONType.string)
            s ~= "\n" ~ b["uri"].str;
    }
    return s.strip;
}

private string requireStr(JSONValue params, string key)
{
    if (key !in params || params[key].type != JSONType.string || !params[key].str.length)
        throw new SessionError("bad_request", "missing " ~ key);
    return params[key].str;
}

private JSONValue update(string sessionId, JSONValue body)
{
    JSONValue params = JSONValue.emptyObject;
    params["sessionId"] = JSONValue(sessionId);
    params["update"] = body;
    JSONValue note = JSONValue.emptyObject;
    note["jsonrpc"] = JSONValue("2.0");
    note["method"] = JSONValue("session/update");
    note["params"] = params;
    return note;
}

private JSONValue userMessage(string messageId, string text)
{
    JSONValue block = JSONValue.emptyObject;
    block["type"] = JSONValue("text");
    block["text"] = JSONValue(text);
    JSONValue content = JSONValue.emptyArray;
    content.array ~= block;
    JSONValue u = JSONValue.emptyObject;
    u["sessionUpdate"] = JSONValue("user_message");
    u["messageId"] = JSONValue(messageId);
    u["content"] = content;
    return u;
}

private JSONValue stateRunning()
{
    JSONValue u = JSONValue.emptyObject;
    u["sessionUpdate"] = JSONValue("state_update");
    u["state"] = JSONValue("running");
    return u;
}

private JSONValue stateIdle(string stopReason)
{
    JSONValue u = JSONValue.emptyObject;
    u["sessionUpdate"] = JSONValue("state_update");
    u["state"] = JSONValue("idle");
    if (stopReason.length)
        u["stopReason"] = JSONValue(stopReason);
    return u;
}
