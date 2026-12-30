module harness_mailbox_test;

import harness.mailbox;
import harness.mcp : handleMcp;
import harness.server : ServerContext, handleRequest;
import harness.session : SessionControl;
import harness.store : ChatStore;

import std.algorithm : canFind;
import std.conv : to;
import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir, write;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import std.random : uniform;
import std.string : indexOf;

unittest
{
    assert(normalizeObjectId(`./source\harness\\store.d/`) == "source/harness/store.d");
    assert(normalizeObjectId("iface: session-control/v1") == "iface:session-control/v1");

    string parsedObj;
    long parsedVer;
    assert(parseMemoryRef("mem:source/harness/store.d@v4", parsedObj, parsedVer));
    assert(parsedObj == "source/harness/store.d");
    assert(parsedVer == 4);
    assert(!parseMemoryRef("bad-ref", parsedObj, parsedVer));

    auto tmp = buildPath(tempDir, "harness-mailbox-" ~ uniform(100_000, 999_999).to!string);
    mkdirRecurse(tmp);
    scope (exit)
        if (exists(tmp))
            rmdirRecurse(tmp);

    MailboxStore mb = { root: tmp };
    mb.ensure();

    // 1. Fine-grained subscription routing + no cross-object leakage
    mb.subscribe("worker-b", "./source\\harness\\store.d");
    mb.subscribe("worker-c", "iface:session-control/v1");
    mb.subscribe("worker-urgent-only", "source/harness/store.d", true);

    CommitDeltaRequest r1;
    r1.eventId = "evt-1";
    r1.objectId = "source/harness/store.d";
    r1.producerAgent = "worker-a";
    r1.op = DeltaOp.create;
    r1.expectedVersion = 0;
    r1.lineDelta = LineDelta(40, 0);
    r1.interfaceSummary = "Added commitStore";
    r1.diffRef = "git:commit/1";
    r1.summary = "Initial store helper";
    r1.invariants = ["seq strictly increases"];
    r1.decisions = ["Keep inbox lean"];
    r1.artifactRefs = ["docs/subscriber-mailbox-spec.adoc"];

    auto res1 = mb.commitDelta(r1);
    assert(res1.ok && !res1.duplicate && !res1.conflict);
    assert(res1.seq == 1);
    assert(res1.version_ == 1);
    assert(res1.memoryRef == "mem:source/harness/store.d@v1");
    assert(res1.notifiedSubscribers == ["worker-b"]);
    assert(mb.readInbox("worker-c").length == 0);
    assert(mb.readInbox("worker-urgent-only").length == 0);

    // 2. Idempotency by event_id (no double-write or duplicate inbox append)
    auto dup = mb.commitDelta(r1);
    assert(dup.ok && dup.duplicate);
    assert(dup.seq == 1 && dup.version_ == 1);
    assert(mb.readInbox("worker-b").length == 1);

    // 3. Optimistic concurrency control (CAS conflict rejected without clobbering)
    CommitDeltaRequest conflictReq;
    conflictReq.eventId = "evt-conflict";
    conflictReq.objectId = "source/harness/store.d";
    conflictReq.producerAgent = "worker-d";
    conflictReq.expectedVersion = 0; // stale; actual is 1
    conflictReq.lineDelta = LineDelta(9, 9);
    auto cRes = mb.commitDelta(conflictReq);
    assert(!cRes.ok && cRes.conflict);
    assert(cRes.errorCode == "cas_conflict");
    assert(cRes.currentVersion == 1);
    assert(mb.readInbox("worker-b").length == 1);

    MemoryEntry mem1;
    assert(mb.getMemory("mem:source/harness/store.d@v1", mem1));
    assert(mem1.invariants == ["seq strictly increases"]);
    assert(mem1.decisions == ["Keep inbox lean"]);

    // 4. Atomic WAL rollback on failure after shared-memory + inbox mutation
    CommitDeltaRequest failReq;
    failReq.eventId = "evt-will-rollback";
    failReq.objectId = "source/harness/store.d";
    failReq.producerAgent = "worker-a";
    failReq.expectedVersion = 1;
    failReq.lineDelta = LineDelta(100, 50);
    failReq.interfaceSummary = "Should be rolled back";

    bool threw;
    try
    {
        mb.commitDelta(failReq, (string stage) {
            if (stage == "after_inboxes")
                throw new Exception("simulated disk failure");
        });
    }
    catch (MailboxError e)
    {
        threw = e.code == "io_error";
    }
    assert(threw);
    assert(!exists(mb.walActivePath));
    assert(mb.readInbox("worker-b").length == 1);
    MemoryEntry memAfterFail;
    assert(mb.getMemory("source/harness/store.d", memAfterFail));
    assert(memAfterFail.version_ == 1);
    assert(memAfterFail.interfaceSummary == "Added commitStore");

    auto walRows = mb.readWal(10);
    bool sawRollback;
    foreach (ref row; walRows)
        if (row["event_id"].str == "evt-will-rollback" && row["status"].str == "rolled_back")
            sawRollback = true;
    assert(sawRollback);

    // 5. Burst coalescing on multiple latent updates to the same object
    CommitDeltaRequest r2;
    r2.eventId = "evt-2";
    r2.objectId = "source/harness/store.d";
    r2.producerAgent = "worker-a";
    r2.expectedVersion = 1;
    r2.lineDelta = LineDelta(10, 2);
    r2.interfaceSummary = "Added loadIndex";
    auto res2 = mb.commitDelta(r2);
    assert(res2.ok && res2.version_ == 2 && res2.seq == 2);

    CommitDeltaRequest r3;
    r3.eventId = "evt-3";
    r3.objectId = "source/harness/store.d";
    r3.producerAgent = "worker-a";
    r3.expectedVersion = 2;
    r3.lineDelta = LineDelta(5, 3);
    r3.interfaceSummary = "Renamed loadIndex -> readIndex";
    auto res3 = mb.commitDelta(r3);
    assert(res3.ok && res3.version_ == 3 && res3.seq == 3);

    auto dig = mb.digest("worker-b", false);
    assert(dig.rawEventCount == 3);
    assert(dig.coalescedCount == 1);
    assert(dig.events[0].lineDelta.added == 55);
    assert(dig.events[0].lineDelta.removed == 5);
    assert(dig.events[0].version_ == 3);
    assert(dig.events[0].coalescedCount == 3);
    assert(dig.events[0].interfaceSummary == "Renamed loadIndex -> readIndex");
    assert(dig.markdown.canFind("+55/-5 x3"));
    assert(dig.markdown.canFind("mem:source/harness/store.d@v3"));

    // Historical version lookup still works
    MemoryEntry memV1;
    assert(mb.getMemory("source/harness/store.d", memV1, 1));
    assert(memV1.interfaceSummary == "Added commitStore");

    // 6. Urgent wakeup gate: depth cap, missing origin/reason, burst suspension, and valid delivery
    CommitDeltaRequest urgentMissing;
    urgentMissing.eventId = "evt-u-missing";
    urgentMissing.objectId = "source/harness/store.d";
    urgentMissing.producerAgent = "worker-a";
    urgentMissing.deliveryMode = DeliveryMode.urgent;
    auto uMiss = mb.commitDelta(urgentMissing);
    assert(uMiss.wakeupsTriggered.length == 0);
    assert(uMiss.wakeupStatus == "missing_origin_reason");

    CommitDeltaRequest urgentDepth;
    urgentDepth.eventId = "evt-u-depth";
    urgentDepth.objectId = "source/harness/store.d";
    urgentDepth.producerAgent = "worker-a";
    urgentDepth.deliveryMode = DeliveryMode.urgent;
    urgentDepth.origin = "worker-a";
    urgentDepth.reason = "Loop guard check";
    urgentDepth.wakeupDepth = 3;
    urgentDepth.maxWakeupDepth = 3;
    auto uDepth = mb.commitDelta(urgentDepth);
    assert(uDepth.wakeupsTriggered.length == 0);
    assert(uDepth.wakeupStatus == "depth_exceeded");

    // Burst suspension blocks urgent wakeup while keeping it queued
    mb.setBurst(true, "worker-b", "parallel edits in flight");
    CommitDeltaRequest urgentBurst;
    urgentBurst.eventId = "evt-u-burst";
    urgentBurst.objectId = "source/harness/store.d";
    urgentBurst.producerAgent = "worker-a";
    urgentBurst.deliveryMode = DeliveryMode.urgent;
    urgentBurst.origin = "worker-a";
    urgentBurst.reason = "API changed";
    urgentBurst.wakeupDepth = 0;
    urgentBurst.maxWakeupDepth = 3;
    auto uBurst = mb.commitDelta(urgentBurst);
    assert(uBurst.wakeupsTriggered == ["worker-urgent-only"]);
    assert(uBurst.wakeupsSuppressed == ["worker-b:suspended_burst"]);

    // End burst -> urgent wakeup triggers for worker-b too
    mb.setBurst(false, "worker-b");
    CommitDeltaRequest urgentOk;
    urgentOk.eventId = "evt-u-ok";
    urgentOk.objectId = "source/harness/store.d";
    urgentOk.producerAgent = "worker-a";
    urgentOk.deliveryMode = DeliveryMode.urgent;
    urgentOk.origin = "worker-a";
    urgentOk.reason = "Unblocked dependency";
    urgentOk.wakeupDepth = 1;
    urgentOk.maxWakeupDepth = 3;
    auto uOk = mb.commitDelta(urgentOk);
    assert(uOk.wakeupsTriggered.length == 2);
    assert(mb.readWakeups("worker-b").length == 1);
    assert(mb.readWakeups("worker-b")[0]["depth"].integer == 2);

    // 7. Latent digest injection inside SessionControl.prompt (zero extra turns, auto-drained)
    SessionControl sc;
    sc.store = ChatStore(tmp);
    sc.autoRouteSkills = false;
    sc.ensure();
    auto spawned = sc.spawn("ext:test", "coordinator", "task", "consumer", "", "test", false);
    auto consumerId = spawned["node"]["id"].str;
    mb.subscribe(consumerId, "iface:session-control/v1");

    CommitDeltaRequest ifaceDelta;
    ifaceDelta.eventId = "evt-iface-1";
    ifaceDelta.objectId = "iface:session-control/v1";
    ifaceDelta.producerAgent = "coordinator";
    ifaceDelta.op = DeltaOp.interfaceChange;
    ifaceDelta.lineDelta = LineDelta(12, 4);
    ifaceDelta.interfaceSummary = "Added mailboxDigest field";
    mb.commitDelta(ifaceDelta);

    auto prompted = sc.prompt("coordinator", consumerId, "update caller", "");
    assert("mailboxDigestEnvelope" in prompted);
    assert(prompted["effectivePrompt"].str.canFind("<mailbox_digest"));
    assert(prompted["effectivePrompt"].str.canFind("Added mailboxDigest field"));
    // Inbox drained automatically so next read is empty
    assert(mb.readInbox(consumerId).length == 0);

    // 8. HTTP endpoints & CAS 409 response
    ServerContext ctx;
    ctx.store = sc.store;
    auto httpSub = handleRequest(ctx, "POST /api/mailbox/subscribe HTTP/1.1\r\n\r\n" ~
        `{"subscriber":"ext-ui","object_id":"web/app.js"}`);
    assert(httpSub.canFind("200 OK"));
    auto httpDelta = handleRequest(ctx, "POST /api/commit-delta HTTP/1.1\r\n\r\n" ~
        `{"event_id":"http-1","object_id":"web/app.js","producer_agent":"worker-z","expected_version":0,"line_delta":{"added":3,"removed":1},"interface_summary":"tweaked badge"}`);
    assert(httpDelta.canFind("200 OK"));
    auto httpConflict = handleRequest(ctx, "POST /api/commit-delta HTTP/1.1\r\n\r\n" ~
        `{"event_id":"http-2","object_id":"web/app.js","producer_agent":"worker-z","expected_version":0}`);
    assert(httpConflict.canFind("409 Conflict"));
    auto httpInbox = handleRequest(ctx, "GET /api/mailbox/inbox?subscriber=ext-ui HTTP/1.1\r\n\r\n");
    assert(httpInbox.canFind("tweaked badge"));
    auto httpMem = handleRequest(ctx, "GET /api/mailbox/memory?object=web%2Fapp.js HTTP/1.1\r\n\r\n");
    assert(httpMem.canFind("200 OK"));
    auto memBodyIdx = httpMem.indexOf("\r\n\r\n");
    assert(memBodyIdx > 0);
    auto memJson = parseJSON(httpMem[memBodyIdx + 4 .. $]);
    assert(memJson["memory_ref"].str == "mem:web/app.js@v1");

    // 9. Thin MCP bridge tools
    bool send;
    auto mSub = handleMcp(sc, parseJSON(`{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"harness_mailbox_subscribe","arguments":{"subscriber":"ext:other","object_id":"web/app.js"}}}`), send);
    assert(send && !mSub["result"]["isError"].boolean);
    auto mCommit = handleMcp(sc, parseJSON(`{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"harness_commit_delta","arguments":{"event_id":"mcp-1","object_id":"web/app.js","producer_agent":"ext:peer","expected_version":1,"interface_summary":"mcp update"}}}`), send);
    assert(!mCommit["result"]["isError"].boolean);
    auto mPull = handleMcp(sc, parseJSON(`{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"harness_mailbox_pull","arguments":{"subscriber":"ext:other","consume":true}}}`), send);
    assert(!mPull["result"]["isError"].boolean);
    assert(mPull["result"]["content"][0]["text"].str.canFind("mcp update"));
    auto mMem = handleMcp(sc, parseJSON(`{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"harness_memory_get","arguments":{"memory_ref":"mem:web/app.js@v2"}}}`), send);
    assert(!mMem["result"]["isError"].boolean);
    assert(mMem["result"]["content"][0]["text"].str.canFind("mcp update"));

    // 10. Lingering wal.active.json recovery rolls back incomplete commit cleanly
    auto fakeWal = `{"event_id":"evt-crash","object_id":"web/app.js","seq":99,"version":99,"had_entry":true,"prev_entry":` ~
        JSONValue(readText(mb.entryPath("web/app.js"))).toString() ~ `,"history_len":0,"wakeups_len":0,"inbox_sizes":{}}`;
    write(mb.walActivePath, fakeWal);
    assert(mb.recoverWal());
    assert(!exists(mb.walActivePath));
}
