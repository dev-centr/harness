module harness_toolblobs_test;

import harness.bench;
import harness.gpudecomp;
import harness.lz4;
import harness.mcp : handleMcp;
import harness.models : ChatLine, NodeType, ToolBlobRef;
import harness.server : handleRequest, ServerContext;
import harness.session : SessionControl;
import harness.store : ChatStore;
import harness.toolblobs;
import harness.zstd;

import std.algorithm : canFind;
import std.conv : to;
import std.datetime : Clock, dur;
import std.datetime.timezone : UTC;
import std.exception : assertThrown;
import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath;
import std.process : environment;
import std.random : uniform;
import std.string : indexOf;

private string makeTmpDir(string tag)
{
    auto p = buildPath(tempDir, "harness-tb-" ~ tag ~ "-" ~ uniform(100_000, 999_999).to!string);
    mkdirRecurse(p);
    return p;
}

private string isoHoursAgo(long hours)
{
    return (Clock.currTime(UTC()) - dur!"hours"(hours)).toISOString();
}

private string repeatPattern(string pat, size_t count)
{
    import std.array : appender;
    auto b = appender!string();
    foreach (_; 0 .. count)
        b ~= pat;
    return b.data;
}

// 1. Zstandard levels 1..3, magic header, dictionary training & policy bounds.
unittest
{
    auto zinfo = zstdBackendInfo();
    assert(zinfo.available, "expected zstd backend (libzstd or CLI)");

    auto payload = cast(const(ubyte)[]) repeatPattern(
        `{"tool":"read_file","arguments":{"path":"z:/code/github.com/dev-centr/harness/source/harness/store.d","startLine":1,"endLine":200}}` ~ "\n",
        24);

    foreach (lvl; [1, 2, 3])
    {
        auto comp = zstdCompress(payload, lvl);
        assert(isZstdFrame(comp));
        assert(comp.length < payload.length);
        auto dec = zstdDecompress(comp, null, payload.length);
        assert(dec == payload);
    }

    // Policy validation rejects zstd level 4 and accepts 1..3.
    ToolCompressionPolicy badZ;
    badZ.codec = "zstd";
    badZ.compressionLevel = 4;
    assertThrown!ToolBlobError(validatePolicy(badZ));

    if (zinfo.dictSupported)
    {
        ubyte[][] samples;
        foreach (i; 0 .. 40)
        {
            auto s = format(`{"event_kind":"tool_call","tool_name":"edit_file","tool_call_id":"call_%03d","arguments":{"Path":"z:/code/github.com/dev-centr/harness/source/harness/module_%s.d","Target":"auto result = store.appendChat(nodeId, line);","Replacement":"auto result = store.appendChat(nodeId, line, true);"}}`, i, i % 5);
            samples ~= (cast(const(ubyte)[]) s).dup;
        }
        auto dict = zstdTrainDict(samples, 32_768);
        assert(dict.length > 0);

        auto probe = cast(const(ubyte)[]) `{"event_kind":"tool_call","tool_name":"edit_file","tool_call_id":"call_999","arguments":{"Path":"z:/code/github.com/dev-centr/harness/source/harness/module_3.d","Target":"auto result = store.appendChat(nodeId, line);","Replacement":"auto result = store.appendChat(nodeId, line, true);"}}`;
        auto plain = zstdCompress(probe, 3);
        auto withDict = zstdCompress(probe, 3, dict);
        assert(withDict.length < plain.length, "dictionary should shrink small repetitive JSON tool call");
        assert(zstdDecompress(withDict, dict, probe.length) == probe);
    }
}

// 2. LZ4 (lz4_decompress_safe) levels 0, 1, 3, 9, 12 + overlapping RLE + corruption guard.
unittest
{
    auto linfo = lz4BackendInfo();
    assert(linfo.available);

    // Empty & tiny (< 13 bytes)
    assert(lz4DecompressSafe(lz4Compress(null, 1), 0).length == 0);
    auto tiny = cast(const(ubyte)[]) "hello!";
    assert(lz4DecompressSafe(lz4Compress(tiny, 1), tiny.length) == tiny);

    // Overlapping RLE (offset == 1)
    auto rle = new ubyte[4096];
    rle[] = cast(ubyte) 'A';
    auto rleComp = lz4Compress(rle, 1);
    assert(rleComp.length < 100);
    assert(lz4DecompressSafe(rleComp, rle.length) == rle);
    assert(lz4DecompressSafePure(rleComp, rle.length) == rle);

    // Structured 64 KB build log: HC level 9/12 should compress tighter than fast level 0/1.
    auto logStr = repeatPattern(
        "INFO 2026-12-31T05:00:00Z building module harness.toolblobs target=x86_64-pc-windows-msvc status=ok elapsed_ms=14\n" ~
        "INFO 2026-12-31T05:00:01Z linking object harness_obj_042.obj flags=/OPT:REF /LTCG warnings=0\n",
        300);
    auto logBytes = cast(const(ubyte)[]) logStr;
    auto c0 = lz4Compress(logBytes, 0);
    auto c1 = lz4Compress(logBytes, 1);
    auto c3 = lz4Compress(logBytes, 3);
    auto c9 = lz4Compress(logBytes, 9);
    auto c12 = lz4Compress(logBytes, 12);
    assert(c9.length <= c0.length);
    assert(c12.length <= c1.length);
    foreach (c; [c0, c1, c3, c9, c12])
        assert(lz4DecompressSafe(c, logBytes.length) == logBytes);

    // High-entropy pseudo-random bytes
    auto randBuf = new ubyte[2048];
    uint state = 0x12345678;
    foreach (ref b; randBuf)
    {
        state = state * 1_664_525u + 1_013_904_223u;
        b = cast(ubyte)(state >> 24);
    }
    assert(lz4DecompressSafe(lz4Compress(randBuf, 9), randBuf.length) == randBuf);

    // Corrupt / truncated block must throw Lz4Error cleanly (bounds safety).
    assertThrown!Lz4Error(lz4DecompressSafePure([cast(ubyte) 0xF0, 0x01, 0x02], 64));
    assertThrown!Lz4Error(lz4DecompressSafePure([cast(ubyte) 0x10, 'x', 0x05, 0x00], 64)); // offset > op

    // Policy validation rejects invalid LZ4 levels.
    ToolCompressionPolicy badL;
    badL.codec = "lz4";
    badL.compressionLevel = 13;
    assertThrown!ToolBlobError(validatePolicy(badL));
    badL.compressionLevel = -1;
    assertThrown!ToolBlobError(validatePolicy(badL));
}

// 3. GPU decompression (OpenCL when available) + automatic CPU fallback + mixed codecs.
unittest
{
    auto tmp = makeTmpDir("gpu");
    scope (exit) if (exists(tmp)) rmdirRecurse(tmp);

    ChatStore store = { root: tmp };
    store.initSession("gpu-test");
    ToolBlobStore tbs = { root: tmp };

    // Overlapping RLE + realistic JSON tool output stored under LZ4.
    ToolCompressionPolicy lz4Pol;
    lz4Pol.codec = "lz4";
    lz4Pol.compressionLevel = 9;
    lz4Pol.gpuDecompress = "always";
    savePolicy(tmp, lz4Pol);

    auto rleText = repeatPattern("AAAAAAAAAAAAAAAA", 256);
    auto jsonText = repeatPattern(`{"status":"ok","file":"source/harness/toolblobs.d","bytes":4096}` ~ "\n", 40);

    ToolBlobRef r1, r2;
    tbs.appendBlob("coordinator", true, rleText, lz4Pol, r1);
    tbs.appendBlob("coordinator", true, jsonText, lz4Pol, r2);
    assert(r1.codec == "lz4" && r2.codec == "lz4");

    // Batch read with GPU "always"
    auto gi = gpuDecompInfo();
    auto gpuRes = tbs.readBlobsBatch("coordinator", [r1, r2], lz4Pol);
    assert(gpuRes[0].text == rleText);
    assert(gpuRes[1].text == jsonText);
    if (gi.available)
    {
        assert(gpuRes[0].decompressedBy == "gpu:opencl", "expected OpenCL GPU decode");
        assert(gpuRes[1].decompressedBy == "gpu:opencl");
    }
    else
    {
        assert(gpuRes[0].gpuFallback && gpuRes[0].decompressedBy == "cpu:lz4_decompress_safe");
    }

    // Explicit CPU mode ("off")
    auto cpuPol = lz4Pol;
    cpuPol.gpuDecompress = "off";
    auto cpuRes = tbs.readBlobDetailed("coordinator", r1, cpuPol);
    assert(cpuRes.text == rleText);
    assert(cpuRes.decompressedBy == "cpu:lz4_decompress_safe");
    assert(!cpuRes.gpuFallback);

    // Zstd blob stored in the SAME tool_blobs.bin alongside LZ4 (mixed-codec node).
    ToolCompressionPolicy zPol;
    zPol.codec = "zstd";
    zPol.compressionLevel = 3;
    zPol.useDictionary = false;
    zPol.gpuDecompress = "always";
    ToolBlobRef rz;
    tbs.appendBlob("coordinator", true, jsonText, zPol, rz);
    assert(rz.codec == "zstd");

    // Reading zstd with gpuDecompress = "always" must cleanly fall back to CPU with telemetry.
    auto zRead = tbs.readBlobDetailed("coordinator", rz, zPol);
    assert(zRead.text == jsonText);
    assert(zRead.decompressedBy == "cpu:zstd");
    assert(zRead.gpuFallback);
    assert(zRead.fallbackReason.length > 0);
}

// 4. 2-day (48h) retention boundary, 128-byte threshold, capture-time compression,
//    inline extraction, dict immutability, pretrained dict fallback, context stripping, and bench.
unittest
{
    auto tmp = makeTmpDir("retention");
    scope (exit) if (exists(tmp)) rmdirRecurse(tmp);

    ChatStore store = { root: tmp };
    store.initSession("retention-test");
    auto bigCall = repeatPattern(`{"path":"z:/code/github.com/dev-centr/harness/source/harness/session.d","action":"read"}`, 8);
    auto bigOut = repeatPattern("line 001: compiling module harness.session successfully without warnings\n", 160);

    // Hot events (1h and 47h old) must stay uncompressed.
    store.appendToolCall("coordinator", "read_file", "hot-1", bigCall, "recent read", isoHoursAgo(1));
    store.appendToolOutput("coordinator", "read_file", "hot-2", bigOut, false, "47h output", isoHoursAgo(47));
    // Expired events (49h old) must be compressed.
    store.appendToolCall("coordinator", "read_file", "cold-1", bigCall, "expired call", isoHoursAgo(49));
    store.appendToolOutput("coordinator", "read_file", "cold-2", bigOut, false, "expired output", isoHoursAgo(49));
    // Tiny expired event (< 128 bytes) must stay inline.
    store.appendToolCall("coordinator", "ping", "tiny-1", `{"ok":true}`, "tiny", isoHoursAgo(50));
    // Assistant summary message (> 48h old) must remain 100% uncompressed.
    ChatLine summaryLine = ChatLine("assistant", "Key finding: retention boundary verified cleanly.", 6);
    summaryLine.at = isoHoursAgo(60);
    store.appendChat("coordinator", summaryLine, false);

    ToolBlobStore tbs = { root: tmp };
    auto pol = loadPolicy(tmp);
    pol.useDictionary = false;
    auto rep = tbs.compactAll(pol, false, false);
    assert(rep.skippedHot == 2, "expected 1h and 47h tool events to remain hot");
    assert(rep.skippedSmall == 1, "expected tiny <128B tool event to remain inline");
    assert(rep.toolCallsCompressed == 1);
    assert(rep.toolOutputsCompressed == 1);
    assert(rep.compressedBytesWritten < rep.rawBytesProcessed);

    auto compactLines = store.readChat("coordinator", -1, false);
    bool foundSummaryUncompressed = false;
    bool foundColdPointer = false;
    foreach (ref l; compactLines)
    {
        if (l["text"].str.canFind("Key finding: retention boundary"))
            foundSummaryUncompressed = ("tool_blob" !in l);
        if ("tool_call_id" in l && l["tool_call_id"].str == "cold-2")
            foundColdPointer = ("tool_blob" in l) && l["text"].str == "";
    }
    assert(foundSummaryUncompressed);
    assert(foundColdPointer);

    // Expanding restores exact text.
    auto expanded = store.readChat("coordinator", -1, true);
    bool foundColdExpanded = false;
    foreach (ref l; expanded)
        if ("tool_call_id" in l && l["tool_call_id"].str == "cold-2")
            foundColdExpanded = (l["text"].str == bigOut) && l["tool_blob_expanded"].boolean;
    assert(foundColdExpanded);

    // Capture-time compression mode.
    pol.compressOnCapture = true;
    savePolicy(tmp, pol);
    store.appendToolOutput("coordinator", "run_command", "cap-1", bigOut, false, "captured");
    auto capRec = store.readChat("coordinator", 1, false)[0];
    assert("tool_blob" in capRec && capRec["text"].str == "");
    assert(store.readChat("coordinator", 1, true)[0]["text"].str == bigOut);

    // Inline tool extraction leaves prose untouched.
    pol.compressOnCapture = false;
    savePolicy(tmp, pol);
    auto mixed = ChatLine("assistant",
        "Summary: all checks passed.\n<tool_call>{\"tool\":\"grep\",\"call_id\":\"ex1\"}</tool_call>\n<tool_output>{\"tool\":\"grep\",\"call_id\":\"ex1\",\"matches\":3}</tool_output>\nTOOL_CALL: {\"tool\":\"status\",\"call_id\":\"ex2\"}\nFinal finding remains readable.",
        20);
    auto written = store.appendMessageExtractingTools("coordinator", mixed);
    assert(written.length == 4);

    // Context stripping: 7 tool pairs with keepRecentToolPairs = 4 strips oldest 3 outputs.
    auto ctxNode = store.spawn("coordinator", NodeType.task, "ctx-worker").id;
    foreach (i; 0 .. 7)
    {
        auto cid = format("p%s", i);
        auto callPayload = format(`{"tool":"read_file","file":"f%s.d"}`, i);
        auto outPayload = repeatPattern(format("output chunk for pair %s\n", i), i == 6 ? 400 : 12);
        store.appendToolCall(ctxNode, "read_file", cid, callPayload, "read " ~ cid);
        store.appendToolOutput(ctxNode, "read_file", cid, outPayload, false, "done " ~ cid);
    }
    store.appendChat(ctxNode, ChatLine("assistant", "Final prose summary intact.", 4), false);

    ContextPolicy cp;
    cp.keepRecentToolPairs = 4;
    cp.stripOlderToolOutputs = true;
    cp.maxInlineToolOutputBytes = 1024;
    auto proj = tbs.buildModelContext(ctxNode, cp);
    assert(proj.strippedOutputs == 3);
    assert(proj.truncatedRecentOutputs == 1);
    assert(proj.estimatedTokensSaved > 0);
    assert(proj.messages[$ - 1]["text"].str == "Final prose summary intact.");

    // Dictionary immutability across retrains & pretrained dict snapshot portability.
    if (zstdBackendInfo().dictSupported)
    {
        auto dTmp = makeTmpDir("dict-port");
        scope (exit) if (exists(dTmp)) rmdirRecurse(dTmp);
        auto preFile = buildPath(dTmp, "pretrained.zstdict");

        ubyte[][] s1, s2;
        foreach (i; 0 .. 25)
        {
            s1 ~= (cast(const(ubyte)[]) format(`{"tool":"alpha","call_id":"a%s","arg":"value_alpha_repeated_%s"}`, i, i % 3)).dup;
            s2 ~= (cast(const(ubyte)[]) format(`{"tool":"beta","call_id":"b%s","arg":"value_beta_repeated_%s"}`, i, i % 4)).dup;
        }
        auto d1 = zstdTrainDict(s1, 16_384);
        auto d2 = zstdTrainDict(s2, 16_384);
        if (d1.length && d2.length)
        {
            write(preFile, d1);
            environment["HARNESS_PRETRAINED_ZSTD_DICT"] = preFile;
            scope (exit) environment.remove("HARNESS_PRETRAINED_ZSTD_DICT");

            ToolBlobStore dtbs = { root: dTmp };
            ToolCompressionPolicy dp;
            dp.codec = "zstd";
            dp.compressionLevel = 3;
            dp.useDictionary = true;
            auto sampleText = repeatPattern(`{"tool":"alpha","call_id":"a99","arg":"value_alpha_repeated_1"}`, 6);
            ToolBlobRef tb1;
            dtbs.appendBlob("coordinator", true, sampleText, dp, tb1);
            assert(tb1.codec == "zstd+dict");

            // Overwrite pretrained dict with d2: old blob MUST still decode via local snapshot!
            write(preFile, d2);
            assert(dtbs.readBlob("coordinator", tb1) == sampleText);
        }
    }

    // Synthetic benchmark test bed check.
    auto bTmp = makeTmpDir("bench");
    scope (exit) if (exists(bTmp)) rmdirRecurse(bTmp);
    foreach (fi; 0 .. 4)
    {
        import std.array : appender;
        auto sb = appender!string();
        foreach (li; 0 .. 12)
            sb ~= format(`{"type":"GENERIC","tool_calls":[{"name":"read_file","args":{"path":"z:/code/file_%s_%s.d","note":"repeated structured content for zstd dictionary"}}],"content":"ok result line %s"}` ~ "\n", fi, li, li);
        write(buildPath(bTmp, format("sample_%s.jsonl", fi)), sb.data);
    }
    BenchConfig bc;
    bc.sources = [bTmp];
    bc.autoLocal = false;
    bc.dictSizeBytes = 16_384;
    bc.batchSize = 4;
    auto brep = runCompressionBenchmark(bc);
    assert(brep["results"].array.length > 0);
    foreach (r; brep["results"].array)
        assert(r["verified"].boolean, "benchmark row failed roundtrip verification");
}

// 5. HTTP & MCP endpoint integration tests.
unittest
{
    auto tmp = makeTmpDir("http");
    scope (exit) if (exists(tmp)) rmdirRecurse(tmp);

    ChatStore store = { root: tmp };
    store.initSession("http-test");

    ServerContext ctx;
    ctx.store = store;

    // Health includes compression backends.
    auto health = handleRequest(ctx, "GET /api/health HTTP/1.1\r\n\r\n");
    assert(health.canFind("200 OK"));
    auto hJson = parseJSON(health[health.indexOf("\r\n\r\n") + 4 .. $]);
    assert("compression" in hJson && "zstd" in hJson["compression"] && "lz4" in hJson["compression"] && "gpu" in hJson["compression"]);

    // Switch policy to LZ4 level 9 via HTTP.
    auto setPol = handleRequest(ctx, "POST /api/tool-blobs/policy HTTP/1.1\r\n\r\n" ~
        `{"codec":"lz4","compressionLevel":9,"retentionHours":48,"gpuDecompress":"auto"}`);
    assert(setPol.canFind("200 OK"));

    // Append expired tool output.
    auto bigText = repeatPattern("build step ok: module harness.server compiled cleanly\n", 40);
    auto oldAt = isoHoursAgo(72);
    auto evResp = handleRequest(ctx, "POST /api/tool-event HTTP/1.1\r\n\r\n" ~
        format(`{"nodeId":"coordinator","kind":"tool_output","tool_name":"run_command","tool_call_id":"hc1","text":%s,"summary":"build log","at":"%s"}`,
            JSONValue(bigText).toString(), oldAt));
    assert(evResp.canFind("200 OK"));

    // Trigger compaction.
    auto compResp = handleRequest(ctx, "POST /api/tool-blobs/compact HTTP/1.1\r\n\r\n{}");
    assert(compResp.canFind("200 OK"));
    auto compJson = parseJSON(compResp[compResp.indexOf("\r\n\r\n") + 4 .. $]);
    assert(compJson["toolOutputsCompressed"].integer == 1);

    // Compact chat view has tool_blob pointer; ?expand=true restores text.
    auto chatCompact = parseJSON(handleRequest(ctx, "GET /api/nodes/coordinator/chat HTTP/1.1\r\n\r\n")
        .letBody());
    string blobId;
    foreach (ref l; chatCompact["lines"].array)
        if ("tool_blob" in l)
            blobId = l["tool_blob"]["blob_id"].str;
    assert(blobId.length > 0);

    auto chatExp = parseJSON(handleRequest(ctx, "GET /api/nodes/coordinator/chat?expand=true HTTP/1.1\r\n\r\n")
        .letBody());
    bool matchedExp = false;
    foreach (ref l; chatExp["lines"].array)
        if ("tool_blob" in l && l["tool_blob"]["blob_id"].str == blobId)
            matchedExp = (l["text"].str == bigText);
    assert(matchedExp);

    // Single blob fetch endpoint.
    auto blobResp = parseJSON(handleRequest(ctx,
        "GET /api/nodes/coordinator/tool-blobs/" ~ blobId ~ "?gpu=always HTTP/1.1\r\n\r\n").letBody());
    assert(blobResp["text"].str == bigText);

    // Context endpoint.
    auto ctxResp = parseJSON(handleRequest(ctx, "GET /api/nodes/coordinator/context?keepRecent=4 HTTP/1.1\r\n\r\n").letBody());
    assert("messages" in ctxResp);

    // Stats endpoint.
    auto statsResp = parseJSON(handleRequest(ctx, "GET /api/tool-blobs/stats HTTP/1.1\r\n\r\n").letBody());
    assert(statsResp["coldToolOutputs"].integer == 1);
    assert(statsResp["blobsByCodec"]["lz4"].integer == 1);

    // MCP harness_tool_blob_get.
    SessionControl sc;
    sc.store = store;
    bool send;
    auto mcpReq = parseJSON(format(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"harness_tool_blob_get","arguments":{"nodeId":"coordinator","blobId":"%s"}}}`, blobId));
    auto mcpReply = handleMcp(sc, mcpReq, send);
    assert(send && !mcpReply["result"]["isError"].boolean);
    auto mcpInner = parseJSON(mcpReply["result"]["content"].array[0]["text"].str);
    assert(mcpInner["text"].str == bigText);
}

private string letBody(string httpResp)
{
    auto idx = httpResp.indexOf("\r\n\r\n");
    return idx >= 0 ? httpResp[idx + 4 .. $] : httpResp;
}
