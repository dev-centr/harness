module harness.mcp;

import harness.rpcframe;
import harness.session;

import std.json : JSONType, JSONValue, parseJSON;

void serveMcp(ref SessionControl sc)
{
    sc.ensure();
    serveFrames((string message) {
        JSONValue msg;
        try
            msg = parseJSON(message);
        catch (Exception e)
        {
            writeContentLength(rpcError(JSONValue(null), -32700, "parse error").toString());
            return;
        }
        bool send;
        auto reply = handleMcp(sc, msg, send);
        if (send)
            writeContentLength(reply.toString());
    });
}

JSONValue handleMcp(ref SessionControl sc, JSONValue msg, out bool send)
{
    send = ("id" in msg) !is null;
    if ("method" !in msg || msg["method"].type != JSONType.string)
        return rpcError(idOf(msg), -32600, "invalid request");
    auto method = msg["method"].str;
    auto params = ("params" in msg && msg["params"].type == JSONType.object)
        ? msg["params"] : JSONValue.emptyObject;
    JSONValue id = idOf(msg);
    try
    {
        if (method == "initialize")
            return rpcResult(id, initializeResult(params));
        if (method == "notifications/initialized" || method == "notifications/cancelled")
        {
            send = false;
            return JSONValue.emptyObject;
        }
        if (method == "ping")
            return rpcResult(id, JSONValue.emptyObject);
        if (method == "tools/list")
            return rpcResult(id, toolsList());
        if (method == "tools/call")
            return rpcResult(id, callTool(sc, params));
        if (!send)
            return JSONValue.emptyObject;
        return rpcError(id, -32601, "method not found");
    }
    catch (Exception e)
    {
        return rpcError(id, -32603, e.msg);
    }
}

private JSONValue initializeResult(JSONValue params)
{
    auto requested = ("protocolVersion" in params && params["protocolVersion"].type == JSONType.string)
        ? params["protocolVersion"].str : "2025-06-18";
    JSONValue result = JSONValue.emptyObject;
    result["protocolVersion"] = JSONValue(requested.length ? requested : "2025-06-18");
    JSONValue caps = JSONValue.emptyObject;
    caps["tools"] = JSONValue.emptyObject;
    result["capabilities"] = caps;
    JSONValue info = JSONValue.emptyObject;
    info["name"] = JSONValue("harness");
    info["version"] = JSONValue(harnessVersion);
    result["serverInfo"] = info;
    return result;
}

private JSONValue toolsList()
{
    JSONValue tools = JSONValue.emptyArray;
    tools.array ~= tool("harness_list",
        "List nodes in this harness graph. Mailbox summary only.",
        `{"type":"object","properties":{"caller":{"type":"string"}},"additionalProperties":false}`);
    tools.array ~= tool("harness_peek",
        "Read one node's mailbox, active turn, and the last few transcript lines.",
        `{"type":"object","properties":{"nodeId":{"type":"string"},"limit":{"type":"integer"},"caller":{"type":"string"}},"required":["nodeId"],"additionalProperties":false}`);
    tools.array ~= tool("harness_spawn",
        "Spawn a child node. Returns when the graph has accepted the child.",
        `{"type":"object","properties":{"parentId":{"type":"string"},"type":{"type":"string","enum":["task","discussion","disambiguation"]},"title":{"type":"string"},"topic":{"type":"string"},"reason":{"type":"string"},"model":{"type":"string"},"styleMode":{"type":"string"},"caller":{"type":"string"}},"required":["parentId","type"],"additionalProperties":false}`);
    tools.array ~= tool("harness_prompt",
        "Open a turn on a node and return nodeId, turnId, statusContract, and effectivePrompt immediately. Does not wait for a model.",
        `{"type":"object","properties":{"nodeId":{"type":"string"},"text":{"type":"string"},"idempotencyKey":{"type":"string"},"caller":{"type":"string"}},"required":["nodeId","text"],"additionalProperties":false}`);
    tools.array ~= tool("harness_steer",
        "Append guidance to the node's open turn.",
        `{"type":"object","properties":{"nodeId":{"type":"string"},"text":{"type":"string"},"caller":{"type":"string"}},"required":["nodeId","text"],"additionalProperties":false}`);
    tools.array ~= tool("harness_interrupt",
        "Stop the node's open turn. The node stays addressable.",
        `{"type":"object","properties":{"nodeId":{"type":"string"},"caller":{"type":"string"}},"required":["nodeId"],"additionalProperties":false}`);
    tools.array ~= tool("harness_wait",
        "Subscribe a node to another node's terminal status. mode is warn or enforce.",
        `{"type":"object","properties":{"nodeId":{"type":"string"},"target":{"type":"string"},"mode":{"type":"string","enum":["warn","enforce"]},"caller":{"type":"string"}},"required":["target"],"additionalProperties":false}`);
    tools.array ~= tool("harness_approval",
        "Ask the caller to approve one action on the open turn.",
        `{"type":"object","properties":{"nodeId":{"type":"string"},"action":{"type":"string"},"detail":{"type":"string"},"caller":{"type":"string"}},"required":["nodeId","action"],"additionalProperties":false}`);
    tools.array ~= tool("harness_approve",
        "Approve or deny the pending approval. decision is approve or deny.",
        `{"type":"object","properties":{"nodeId":{"type":"string"},"approvalId":{"type":"string"},"decision":{"type":"string","enum":["approve","deny"]},"caller":{"type":"string"}},"required":["nodeId","decision"],"additionalProperties":false}`);
    tools.array ~= tool("harness_complete",
        "Mark the open turn done with an optional canonical turnStatus and/or model replyText (extracting HARNESS_STATUS trailer).",
        `{"type":"object","properties":{"nodeId":{"type":"string"},"summary":{"type":"string"},"turnStatus":{"type":"string","enum":["needs_approval","needs_clarification","quota_limited","blocked","verification_failed","failed","needs_followup","needs_review","in_progress","waiting_external","completed","deferred","handoff"]},"replyText":{"type":"string"},"caller":{"type":"string"}},"required":["nodeId"],"additionalProperties":false}`);
    JSONValue o = JSONValue.emptyObject;
    o["tools"] = tools;
    return o;
}

private JSONValue callTool(ref SessionControl sc, JSONValue params)
{
    auto name = ("name" in params && params["name"].type == JSONType.string) ? params["name"].str : "";
    auto args = ("arguments" in params && params["arguments"].type == JSONType.object)
        ? params["arguments"] : JSONValue.emptyObject;
    auto caller = argStr(args, "caller", "ext:mcp");
    try
    {
        JSONValue payload;
        switch (name)
        {
        case "harness_list":
            payload = sc.list(caller);
            break;
        case "harness_peek":
            payload = sc.peek(caller, argStr(args, "nodeId"), argInt(args, "limit", 8));
            break;
        case "harness_spawn":
            payload = sc.spawn(caller, argStr(args, "parentId"), argStr(args, "type"), argStr(args, "title"),
                argStr(args, "topic"), argStr(args, "reason"), false, argStr(args, "model"), argStr(args, "styleMode"));
            break;
        case "harness_prompt":
            payload = sc.prompt(caller, argStr(args, "nodeId"), argStr(args, "text"), argStr(args, "idempotencyKey"));
            break;
        case "harness_steer":
            payload = sc.steer(caller, argStr(args, "nodeId"), argStr(args, "text"));
            break;
        case "harness_interrupt":
            payload = sc.interrupt(caller, argStr(args, "nodeId"));
            break;
        case "harness_wait":
            payload = sc.wait(caller, argStr(args, "nodeId"), argStr(args, "target"),
                argStr(args, "mode").length ? argStr(args, "mode") : "warn");
            break;
        case "harness_approval":
            payload = sc.requestApproval(caller, argStr(args, "nodeId"), argStr(args, "action"), argStr(args, "detail"));
            break;
        case "harness_approve":
            auto decision = argStr(args, "decision");
            if (decision != "approve" && decision != "deny")
                throw new SessionError("bad_request", "decision must be approve or deny");
            payload = sc.decide(caller, argStr(args, "nodeId"), argStr(args, "approvalId"), decision == "approve");
            break;
        case "harness_complete":
            payload = sc.complete(caller, argStr(args, "nodeId"), argStr(args, "summary"),
                argStr(args, "turnStatus"), argStr(args, "replyText"));
            break;
        default:
            return toolError("unknown tool " ~ name);
        }
        return toolOk(payload);
    }
    catch (SessionError e)
    {
        return toolError(e.code ~ ": " ~ e.msg);
    }
}

private JSONValue tool(string name, string description, string schema)
{
    JSONValue t = JSONValue.emptyObject;
    t["name"] = JSONValue(name);
    t["description"] = JSONValue(description);
    t["inputSchema"] = parseJSON(schema);
    return t;
}

private JSONValue toolOk(JSONValue payload)
{
    JSONValue text = JSONValue.emptyObject;
    text["type"] = JSONValue("text");
    text["text"] = JSONValue(payload.toPrettyString());
    JSONValue content = JSONValue.emptyArray;
    content.array ~= text;
    JSONValue o = JSONValue.emptyObject;
    o["content"] = content;
    o["isError"] = JSONValue(false);
    return o;
}

private JSONValue toolError(string message)
{
    JSONValue text = JSONValue.emptyObject;
    text["type"] = JSONValue("text");
    text["text"] = JSONValue(message);
    JSONValue content = JSONValue.emptyArray;
    content.array ~= text;
    JSONValue o = JSONValue.emptyObject;
    o["content"] = content;
    o["isError"] = JSONValue(true);
    return o;
}

private string argStr(JSONValue args, string key, string fallback = "")
{
    if (key in args && args[key].type == JSONType.string)
        return args[key].str;
    return fallback;
}

private int argInt(JSONValue args, string key, int fallback)
{
    if (key in args && args[key].type == JSONType.integer)
        return cast(int) args[key].integer;
    return fallback;
}

JSONValue idOf(JSONValue msg)
{
    if ("id" in msg)
        return msg["id"];
    return JSONValue(null);
}

JSONValue rpcResult(JSONValue id, JSONValue result)
{
    JSONValue o = JSONValue.emptyObject;
    o["jsonrpc"] = JSONValue("2.0");
    o["id"] = id;
    o["result"] = result;
    return o;
}

JSONValue rpcError(JSONValue id, int code, string message)
{
    JSONValue err = JSONValue.emptyObject;
    err["code"] = JSONValue(code);
    err["message"] = JSONValue(message);
    JSONValue o = JSONValue.emptyObject;
    o["jsonrpc"] = JSONValue("2.0");
    o["id"] = id;
    o["error"] = err;
    return o;
}
