module harness.mcp;

import harness.mailbox;
import harness.rpcframe;
import harness.session;
import harness.toolblobs;
import harness.warning_policy;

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
    tools.array ~= tool("harness_mailbox_subscribe",
        "Cross-harness bridge: subscribe an external agent to a canonical filesystem path or iface:<id>.",
        `{"type":"object","properties":{"subscriber":{"type":"string"},"object_id":{"type":"string"},"urgent_only":{"type":"boolean"}},"required":["subscriber","object_id"],"additionalProperties":false}`);
    tools.array ~= tool("harness_mailbox_pull",
        "Cross-harness targeted pull: fetch a coalesced digest for a subscriber (routine inner-loop injection stays native in the harness).",
        `{"type":"object","properties":{"subscriber":{"type":"string"},"consume":{"type":"boolean"}},"required":["subscriber"],"additionalProperties":false}`);
    tools.array ~= tool("harness_commit_delta",
        "Cross-harness atomic commit_delta: write shared memory and fan out lean subscriber notifications in one WAL batch.",
        `{"type":"object","properties":{"event_id":{"type":"string"},"object_id":{"type":"string"},"producer_agent":{"type":"string"},"op":{"type":"string"},"expected_version":{"type":"integer"},"line_delta":{"type":"object"},"interface_summary":{"type":"string"},"diff_ref":{"type":"string"},"summary":{"type":"string"},"invariants":{"type":"array","items":{"type":"string"}},"decisions":{"type":"array","items":{"type":"string"}},"artifact_refs":{"type":"array","items":{"type":"string"}},"delivery_mode":{"type":"string","enum":["latent","urgent"]},"origin":{"type":"string"},"reason":{"type":"string"},"wakeup_depth":{"type":"integer"},"max_wakeup_depth":{"type":"integer"}},"required":["object_id","producer_agent"],"additionalProperties":false}`);
    tools.array ~= tool("harness_memory_get",
        "Targeted deep-dive pull of a shared memory pool record by memory_ref or object_id.",
        `{"type":"object","properties":{"memory_ref":{"type":"string"},"object_id":{"type":"string"},"version":{"type":"integer"}},"additionalProperties":false}`);
    tools.array ~= tool("harness_warning_policy_check",
        "Evaluate compiler/linter output and test status against a declarative KDL/JSON5 warning policy.",
        `{"type":"object","properties":{"policy":{"type":"string"},"compiler_output":{"type":"string"},"toolchain":{"type":"string"},"test_exit_code":{"type":"integer"},"test_output":{"type":"string"},"baseline_output":{"type":"string"},"changelog_note":{"type":"string"},"strict":{"type":"boolean"}},"additionalProperties":false}`);
    tools.array ~= tool("harness_tool_blob_get",
        "Retrieve and decompress one archived tool-call or tool-output blob on demand (GPU OpenCL for LZ4 with automatic CPU fallback).",
        `{"type":"object","properties":{"nodeId":{"type":"string"},"blobId":{"type":"string"},"gpu":{"type":"string","enum":["auto","always","off"]}},"required":["nodeId","blobId"],"additionalProperties":false}`);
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
        case "harness_mailbox_subscribe":
            {
                MailboxStore mb = { root: sc.store.root };
                auto obj = argStr(args, "object_id");
                auto urgentOnly = ("urgent_only" in args && args["urgent_only"].type == JSONType.true_);
                auto entries = mb.subscribe(argStr(args, "subscriber"), obj, urgentOnly);
                payload = JSONValue.emptyObject;
                payload["object_id"] = JSONValue(normalizeObjectId(obj));
                JSONValue arr = JSONValue.emptyArray;
                foreach (ref e; entries)
                    arr.array ~= e.toJson();
                payload["subscribers"] = arr;
                break;
            }
        case "harness_mailbox_pull":
            {
                MailboxStore mb = { root: sc.store.root };
                auto consume = ("consume" in args && args["consume"].type == JSONType.true_);
                payload = mb.digest(argStr(args, "subscriber"), consume).toJson();
                break;
            }
        case "harness_commit_delta":
            {
                MailboxStore mb = { root: sc.store.root };
                auto req = CommitDeltaRequest.fromJson(args);
                auto res = mb.commitDelta(req);
                if (res.conflict)
                    return toolError("cas_conflict: " ~ res.errorMessage);
                payload = res.toJson();
                break;
            }
        case "harness_memory_get":
            {
                MailboxStore mb = { root: sc.store.root };
                auto target = argStr(args, "memory_ref", argStr(args, "object_id"));
                auto ver = cast(long) argInt(args, "version", 0);
                MemoryEntry entry;
                if (!mb.getMemory(target, entry, ver))
                    return toolError("not_found: no shared memory entry for " ~ target);
                payload = entry.toJson();
                break;
            }
        case "harness_warning_policy_check":
            {
                auto policyStr = argStr(args, "policy");
                auto policy = policyStr.length ? parseWarningPolicy(policyStr) : WarningPolicy.init;
                BatchGateInput input;
                input.compilerOutput = argStr(args, "compiler_output");
                input.toolchainHint = argStr(args, "toolchain", "auto");
                input.testExitCode = argInt(args, "test_exit_code", 0);
                input.testFailed = input.testExitCode != 0;
                input.testOutput = argStr(args, "test_output");
                input.changelogNote = argStr(args, "changelog_note");
                input.strict = ("strict" in args && args["strict"].type == JSONType.true_);
                auto baseOut = argStr(args, "baseline_output");
                if (baseOut.length)
                    input.baseline = parseDiagnostics(baseOut, input.toolchainHint);
                payload = evaluateMicroBatch(policy, input).toJson();
                break;
            }
        case "harness_tool_blob_get":
            {
                auto nodeId = argStr(args, "nodeId");
                auto blobId = argStr(args, "blobId");
                if (!nodeId.length || !blobId.length)
                    return toolError("bad_request: nodeId and blobId are required");
                ToolBlobStore tbs = { root: sc.store.root };
                auto pol = loadPolicy(sc.store.root);
                auto gpuOpt = argStr(args, "gpu");
                if (gpuOpt.length)
                    pol.gpuDecompress = gpuOpt;
                validatePolicy(pol);
                JSONValue rec;
                BlobReadResult br;
                if (!tbs.getBlobById(nodeId, blobId, pol, rec, br))
                    return toolError("not_found: unknown tool blob " ~ blobId);
                payload = JSONValue.emptyObject;
                payload["nodeId"] = JSONValue(nodeId);
                payload["blobId"] = JSONValue(blobId);
                payload["line"] = rec;
                payload["text"] = JSONValue(br.text);
                payload["decompressedBy"] = JSONValue(br.decompressedBy);
                payload["gpuFallback"] = JSONValue(br.gpuFallback);
                if (br.fallbackReason.length)
                    payload["fallbackReason"] = JSONValue(br.fallbackReason);
                break;
            }
        default:
            return toolError("unknown tool " ~ name);
        }
        return toolOk(payload);
    }
    catch (MailboxError e)
    {
        return toolError(e.code ~ ": " ~ e.msg);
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
