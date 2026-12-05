module harness_session_test;

import harness.acp : handleAcp;
import harness.mcp : handleMcp;
import harness.models : NodeStatus, NodeType;
import harness.rpcframe : contentLengthOf, takeFrame;
import harness.server : ServerContext, handleRequest;
import harness.session : SessionControl, harnessVersion;
import harness.store : ChatStore;

import std.algorithm : canFind;
import std.conv : to;
import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import std.random : uniform;

unittest
{
    auto tmp = buildPath(tempDir, "harness-session-" ~ uniform(100_000, 999_999).to!string);
    mkdirRecurse(tmp);
    scope (exit)
        if (exists(tmp))
            rmdirRecurse(tmp);

    SessionControl sc;
    sc.store = ChatStore(tmp);
    sc.ensure();
    auto spawned = sc.spawn("ext:test", "coordinator", "task", "docs-sync", "", "wave", false);
    auto taskId = spawned["node"]["id"].str;
    auto neon = sc.spawn("ext:test", "coordinator", "task", "copy", "", "voice", false, "gemini-4-neon-high", "");
    assert(neon["node"]["styleMode"].str == "minimal");
    assert(neon["node"]["stylePolarity"].str == "negative-ok");
    assert(neon["style"]["brief"].str.canFind("do not apply"));
    auto grokNode = sc.spawn("ext:test", "coordinator", "task", "summary", "", "voice", false, "grok-4.7-xhigh", "");
    assert(grokNode["node"]["styleProfile"].str == "grok-4.7");
    assert(grokNode["node"]["stylePolarity"].str == "positive");
    auto child = sc.spawn("coordinator", taskId, "task", "child-job", "", "nested", false);
    auto childId = child["node"]["id"].str;

    auto opened = sc.prompt("coordinator", taskId, "sync the docs", "");
    assert(opened["state"].str == "running");
    assert(opened["turnId"].str.length);
    auto peeked = sc.peek("coordinator", taskId, 8);
    assert(peeked["lines"].array.length <= 8);
    assert("activeTurn" in peeked);

    bool denied;
    try
        sc.interrupt(childId, "coordinator");
    catch (Exception e)
    {
        denied = e.msg.canFind("cannot control");
    }
    assert(denied);

    auto steered = sc.steer("coordinator", taskId, "leave the changelog");
    assert(steered["state"].str == "steered");
    auto approval = sc.requestApproval("coordinator", taskId, "bash", "git status");
    assert(approval["turn"]["approvalState"].str == "pending");
    auto deniedApproval = sc.decide("ext:test", taskId, "", false);
    assert(deniedApproval["state"].str == "cancelled");
    assert(sc.store.loadNode(taskId).status == NodeStatus.idle);
    assert(!sc.store.loadNode(taskId).awaitingUser);

    auto again = sc.prompt(taskId, "coordinator", "docs landed", "");
    assert(again["nodeId"].str == "coordinator");
    sc.complete("coordinator", "coordinator", "acked");

    auto waiting = sc.wait(taskId, "", "coordinator", "warn");
    assert(waiting["waitChecks"].array.length >= 1);

    auto sibling = sc.spawn("coordinator", "coordinator", "task", "other-job", "", "parallel", false);
    bool siblingDenied;
    try
        sc.prompt(taskId, sibling["node"]["id"].str, "no", "");
    catch (Exception e)
    {
        siblingDenied = e.msg.canFind("cannot prompt");
    }
    assert(siblingDenied);

    ServerContext ctx;
    ctx.store = sc.store;
    auto httpSpawn = handleRequest(ctx, "POST /api/session/spawn HTTP/1.1\r\n\r\n" ~
        `{"parentId":"coordinator","type":"task","title":"neon-http","caller":"ext:desk","model":"gemini-4-neon-high"}`);
    assert(httpSpawn.canFind("negative-ok"));
    auto http = handleRequest(ctx, "POST /api/session/prompt HTTP/1.1\r\n\r\n" ~
        `{"nodeId":"` ~ taskId ~ `","text":"from the desk","caller":"ext:desk"}`);
    assert(http.canFind("200 OK"));
    assert(http.canFind("turnId"));
    auto events = handleRequest(ctx, "GET /api/session/subscribe?node=" ~ taskId ~ " HTTP/1.1\r\n\r\n");
    assert(events.canFind("text/event-stream"));
    assert(events.canFind("event: prompt"));
    auto health = handleRequest(ctx, "GET /api/health HTTP/1.1\r\n\r\n");
    assert(health.canFind(harnessVersion));

    bool send;
    auto listed = handleMcp(sc, parseJSON(`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`), send);
    assert(send);
    assert(listed["result"]["tools"].array.length >= 8);
    auto called = handleMcp(sc, parseJSON(`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"harness_interrupt","arguments":{"nodeId":"` ~ taskId ~ `","caller":"ext:mcp"}}}`), send);
    assert(!called["result"]["isError"].boolean);

    JSONValue[] notes;
    auto acpInit = handleAcp(sc, parseJSON(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2,"capabilities":{},"info":{"name":"editor","version":"1"}}}`), notes, send);
    assert(acpInit["result"]["protocolVersion"].integer == 2);
    auto created = handleAcp(sc, parseJSON(`{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":"C:/work/demo"}}`), notes, send);
    auto sessionId = created["result"]["sessionId"].str;
    notes.length = 0;
    auto prompted = handleAcp(sc, parseJSON(`{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"` ~ sessionId ~ `","prompt":[{"type":"text","text":"hello from the editor"}]}}`), notes, send);
    assert(prompted["result"]["messageId"].str.length);
    assert(notes.length == 2);
    assert(notes[0]["params"]["update"]["sessionUpdate"].str == "user_message");
    assert(notes[1]["params"]["update"]["state"].str == "running");
    notes.length = 0;
    handleAcp(sc, parseJSON(`{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"` ~ sessionId ~ `"}}`), notes, send);
    assert(!send);
    assert(notes[0]["params"]["update"]["stopReason"].str == "cancelled");

    ubyte[] framed = cast(ubyte[]) "Content-Length: 2\r\n\r\n{}";
    string message;
    assert(takeFrame(framed, message));
    assert(message == "{}");
    assert(framed.length == 0);
    ubyte[] line = cast(ubyte[]) "{\"a\":1}\n";
    assert(takeFrame(line, message));
    assert(parseJSON(message)["a"].integer == 1);
    assert(contentLengthOf("Content-Length: 12\r\n") == 12);
    assert(sc.store.loadNode(sessionId).type == NodeType.discussion);
}
