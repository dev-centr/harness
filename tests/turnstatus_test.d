module harness_turnstatus_test;

import harness.models : ChatLine, NodeStatus, TurnStatus;
import harness.protorpc_service : HarnessNodeMsg, HarnessRpcClient, HarnessRpcService,
    HarnessSetStatusResp, HarnessSpawnReq, HarnessSpawnResp;
import harness.server : ServerContext, handleRequest;
import harness.session : SessionControl;
import harness.store : ChatStore;
import harness.temporal : TemporalEngine;
import harness.turnstatus : awaitingUserFor, buildPromptEnvelope, extractTurnStatus,
    nodeStatusFor, tryParseTurnStatus, turnStatusCatalog, turnStatusCatalogPayload,
    turnStatusPromptContract, turnStatusSpec, turnStatusWirePrefix;
import protorpc.envelope : RpcDispatcher;
import protorpc.router : connect;
import protorpc.transport : registerMemEndpoint, unregisterMemEndpoint;

import std.algorithm : canFind;
import std.conv : to;
import std.datetime : Clock, hours;
import std.datetime.timezone : UTC;
import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import std.process : thisProcessID;
import std.random : uniform;
import std.string : indexOf;

unittest
{
    // 1. Catalog completeness and strict parsing.
    auto cat = turnStatusCatalog();
    assert(cat.length == 13);

    auto contract = turnStatusPromptContract();
    assert(contract.canFind(turnStatusWirePrefix));
    foreach (ref spec; cat)
    {
        TurnStatus parsed;
        assert(tryParseTurnStatus(spec.id, parsed));
        assert(parsed == spec.status);
        assert(nodeStatusFor(spec.status) == spec.nodeStatus);
        assert(awaitingUserFor(spec.status) == spec.awaitingUser);
        assert(turnStatusSpec(spec.status).label == spec.label);
        assert(contract.canFind(spec.id));
    }

    // Specific projections & icon keys for quota_limited and verification_failed.
    assert(turnStatusSpec(TurnStatus.quotaLimited).icon == "gauge");
    assert(nodeStatusFor(TurnStatus.quotaLimited) == NodeStatus.blocked);
    assert(awaitingUserFor(TurnStatus.quotaLimited));
    assert(turnStatusSpec(TurnStatus.verificationFailed).icon == "bug");
    assert(nodeStatusFor(TurnStatus.verificationFailed) == NodeStatus.failed);
    assert(awaitingUserFor(TurnStatus.verificationFailed));

    TurnStatus bad;
    assert(!tryParseTurnStatus("not_a_real_status", bad));
    assert(bad == TurnStatus.none);
    assert(!tryParseTurnStatus("done", bad)); // canonical form is `completed`, no alias
    assert(!tryParseTurnStatus("", bad));

    auto env = buildPromptEnvelope("Fix build", "<skills/>", contract);
    assert(env.canFind("Fix build"));
    assert(env.canFind("<skills/>"));
    assert(env.canFind(turnStatusWirePrefix));

    auto payload = turnStatusCatalogPayload();
    assert(payload["statuses"].array.length == 13);
    assert(payload["wirePrefix"].str == turnStatusWirePrefix);
}

unittest
{
    // 2. Trailer extraction: plain, fenced, ignored prose mention, malformed, missing.
    auto plain = "Updated the parser and ran tests.\n\nHARNESS_STATUS: {\"status\":\"completed\",\"reason\":\"All tests pass\"}\n";
    auto r1 = extractTurnStatus(plain);
    assert(r1.found);
    assert(r1.status == TurnStatus.completed);
    assert(r1.reason == "All tests pass");
    assert(r1.cleanText == "Updated the parser and ran tests.");

    auto fenced = "Here is the proposal.\n\n```\nHARNESS_STATUS: {\"status\":\"needs_approval\",\"reason\":\"Ready to apply migration\"}\n```\n";
    auto r2 = extractTurnStatus(fenced);
    assert(r2.found);
    assert(r2.status == TurnStatus.needsApproval);
    assert(r2.reason == "Ready to apply migration");
    assert(r2.cleanText == "Here is the proposal.");

    // Earlier mention inside prose should NOT trigger extraction when final line is prose.
    auto midProse = "We discussed HARNESS_STATUS: {\"status\":\"failed\",\"reason\":\"example\"} earlier.\nPlease confirm.";
    auto r3 = extractTurnStatus(midProse);
    assert(!r3.found);
    assert(r3.cleanText == midProse);

    // Malformed JSON fails open.
    auto broken = "Done.\nHARNESS_STATUS: {not json}";
    auto r4 = extractTurnStatus(broken);
    assert(!r4.found);
    assert(r4.cleanText == broken);

    // Unknown status fails open.
    auto unknown = "Done.\nHARNESS_STATUS: {\"status\":\"maybe\",\"reason\":\"hmm\"}";
    auto r5 = extractTurnStatus(unknown);
    assert(!r5.found);
    assert(r5.cleanText == unknown);

    // quota_limited and verification_failed extract cleanly.
    auto quota = "Hit the hourly usage cap.\nHARNESS_STATUS: {\"status\":\"quota_limited\",\"reason\":\"Resets at 06:00\"}";
    auto r6 = extractTurnStatus(quota);
    assert(r6.found);
    assert(r6.status == TurnStatus.quotaLimited);
    assert(r6.reason == "Resets at 06:00");
    assert(r6.cleanText == "Hit the hourly usage cap.");

    auto vfail = "Unit test assertion failed.\nHARNESS_STATUS: {\"status\":\"verification_failed\",\"reason\":\"parser_test line 42\"}";
    auto r7 = extractTurnStatus(vfail);
    assert(r7.found);
    assert(r7.status == TurnStatus.verificationFailed);
    assert(r7.reason == "parser_test line 42");
    assert(r7.cleanText == "Unit test assertion failed.");
}

unittest
{
    // 3. End-to-end SessionControl + TemporalEngine + HTTP + ProtoRPC.
    auto tmp = buildPath(tempDir, "harness-turnstatus-" ~ uniform(100_000, 999_999).to!string);
    mkdirRecurse(tmp);
    scope (exit)
        if (exists(tmp))
            rmdirRecurse(tmp);

    SessionControl sc;
    sc.store = ChatStore(tmp);
    sc.autoRouteSkills = false;
    sc.ensure();

    auto spawned = sc.spawn("ext:test", "coordinator", "task", "status-job", "", "verify statuses", false);
    auto taskId = spawned["node"]["id"].str;

    // Prompt returns statusContract and effectivePrompt without polluting chat.jsonl.
    auto opened = sc.prompt("coordinator", taskId, "Investigate the flaky test", "");
    assert(opened["statusContract"].str.canFind("needs_followup"));
    assert(opened["effectivePrompt"].str.canFind("Investigate the flaky test"));
    assert(opened["effectivePrompt"].str.canFind(turnStatusWirePrefix));
    auto rawLines = sc.store.readChat(taskId);
    assert(!rawLines[$ - 1]["text"].str.canFind(turnStatusWirePrefix));

    // Complete with replyText trailer -> extracts, strips, updates node + turn.
    auto doneRes = sc.complete("coordinator", taskId, "", "",
        "Found the race condition. Want me to apply Option A or B?\n\nHARNESS_STATUS: {\"status\":\"needs_followup\",\"reason\":\"Awaiting option A/B\"}");
    assert(doneRes["turnStatus"].str == "needs_followup");
    assert(doneRes["turnStatusReason"].str == "Awaiting option A/B");
    assert(doneRes["nodeStatus"].str == "awaiting_user");
    assert(doneRes["awaitingUser"].boolean);

    auto node = sc.store.loadNode(taskId);
    assert(node.turnStatus == TurnStatus.needsFollowup);
    assert(node.status == NodeStatus.awaitingUser);
    assert(node.awaitingUser);

    // Temporal fade must NOT dim awaitingUser nodes even after 72h.
    TemporalEngine te = { store: sc.store };
    auto future = Clock.currTime(UTC()) + hours(72);
    assert(te.fadeOpacity(node, future) == 1.0);

    // quota_limited and verification_failed also stay visible (no temporal fade).
    auto qNode = sc.store.setTurnStatus(taskId, TurnStatus.quotaLimited, "Usage cap hit");
    assert(qNode.status == NodeStatus.blocked && qNode.awaitingUser);
    assert(te.fadeOpacity(qNode, future) == 1.0);

    auto vNode = sc.store.setTurnStatus(taskId, TurnStatus.verificationFailed, "2 unit tests failed");
    assert(vNode.status == NodeStatus.failed && vNode.awaitingUser);
    assert(te.fadeOpacity(vNode, future) == 1.0);

    // in_progress closes the open turn so a follow-up prompt succeeds without 409 conflict.
    sc.prompt("coordinator", taskId, "Go with Option A", "");
    auto wipRes = sc.complete("coordinator", taskId, "Patched race; running checks", "in_progress", "");
    assert(wipRes["state"].str == "done");
    assert(wipRes["turnStatus"].str == "in_progress");
    assert(wipRes["nodeStatus"].str == "running");
    assert(!wipRes["awaitingUser"].boolean);
    auto nextTurn = sc.prompt("coordinator", taskId, "Finish verification", "");
    assert(nextTurn["state"].str == "running");
    sc.complete("coordinator", taskId, "Verified green", "completed", "");
    assert(sc.store.loadNode(taskId).status == NodeStatus.done);

    // reportStatus updates node directly.
    auto rep = sc.reportStatus("ext:test", taskId, "blocked", "Missing signing cert");
    assert(rep["turnStatus"].str == "blocked");
    assert(rep["awaitingUser"].boolean);

    // HTTP routes.
    ServerContext ctx;
    ctx.store = sc.store;
    auto listResp = handleRequest(ctx, "GET /api/statuses HTTP/1.1\r\n\r\n");
    assert(listResp.canFind("200 OK"));
    auto listJson = parseJSON(listResp[listResp.indexOf("\r\n\r\n") + 4 .. $]);
    assert(listJson["statuses"].array.length == 13);

    auto msgResp = handleRequest(ctx, "POST /api/message HTTP/1.1\r\n\r\n" ~
        `{"nodeId":"` ~ taskId ~ `","role":"assistant","text":"Waiting on CI run.\nHARNESS_STATUS: {\"status\":\"waiting_external\",\"reason\":\"CI #42 pending\"}"}`);
    assert(msgResp.canFind("200 OK"));
    auto msgJson = parseJSON(msgResp[msgResp.indexOf("\r\n\r\n") + 4 .. $]);
    assert(msgJson["turnStatus"].str == "waiting_external");
    assert(msgJson["turnStatusReason"].str == "CI #42 pending");
    auto chatLine = ChatLine.fromJson(sc.store.readChat(taskId)[$ - 1]);
    assert(chatLine.turnStatus == TurnStatus.waitingExternal);
    assert(chatLine.text == "Waiting on CI run.");

    auto badStatusResp = handleRequest(ctx, "POST /api/status HTTP/1.1\r\n\r\n" ~
        `{"nodeId":"` ~ taskId ~ `","turnStatus":"bogus"}`);
    assert(badStatusResp.canFind("400"));

    auto okStatusResp = handleRequest(ctx, "POST /api/status HTTP/1.1\r\n\r\n" ~
        `{"nodeId":"` ~ taskId ~ `","turnStatus":"needs_review","reason":"PR ready"}`);
    assert(okStatusResp.canFind("200 OK"));
    assert(sc.store.loadNode(taskId).turnStatus == TurnStatus.needsReview);

    // Session HTTP status endpoint.
    auto sesStatus = handleRequest(ctx, "POST /api/session/status HTTP/1.1\r\n\r\n" ~
        `{"nodeId":"` ~ taskId ~ `","turnStatus":"deferred","reason":"Wait until Friday","caller":"ext:desk"}`);
    assert(sesStatus.canFind("200 OK"));
    assert(sc.store.loadNode(taskId).turnStatus == TurnStatus.deferred);

    // Provider turn extracts HARNESS_STATUS and preserves it on the node.
    auto provSess = handleRequest(ctx, "POST /api/provider/session HTTP/1.1\r\n\r\n" ~
        `{"threadId":"t-1","title":"provider-test"}`);
    assert(provSess.canFind("200 OK"));
    auto provSessJson = parseJSON(provSess[provSess.indexOf("\r\n\r\n") + 4 .. $]);
    auto provId = provSessJson["sessionId"].str;
    assert(provSessJson["statusContract"].str.canFind("needs_followup"));

    auto provTurn = handleRequest(ctx, "POST /api/provider/turn HTTP/1.1\r\n\r\n" ~
        `{"sessionId":"` ~ provId ~ `","input":"Hello"}`);
    assert(provTurn.canFind("200 OK"));
    auto provTurnJson = parseJSON(provTurn[provTurn.indexOf("\r\n\r\n") + 4 .. $]);
    assert(provTurnJson["turnStatus"].str == "needs_followup");
    assert(sc.store.loadNode(provId).turnStatus == TurnStatus.needsFollowup);

    // ProtoRPC round-trip.
    auto svc = new HarnessRpcService(tmp);
    auto disp = new RpcDispatcher();
    svc.bind(disp);
    const memName = "harness-turnstatus-ut-" ~ to!string(thisProcessID);
    registerMemEndpoint(memName, disp);
    scope (exit)
        unregisterMemEndpoint(memName);

    auto client = new HarnessRpcClient(connect("mem://" ~ memName));
    HarnessSetStatusResp rpcResp;
    assert(client.setStatus(taskId, "", "Sent to TickTick", rpcResp, "handoff").isOk);
    assert(rpcResp.node.turnStatus == "handoff");
    assert(rpcResp.node.turnStatusReason == "Sent to TickTick");
    assert(rpcResp.node.status == "idle");
}
