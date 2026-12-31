module harness.bench;

import harness.gpudecomp;
import harness.lz4;
import harness.toolblobs : defaultPretrainedDictPath;
import harness.zstd;

import core.time : MonoTime;
import std.algorithm : canFind, endsWith, min, sort;
import std.array : appender, array, join;
import std.conv : to;
import std.file : dirEntries, exists, isDir, isFile, mkdirRecurse, readText, rename, SpanMode, write;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : baseName, buildPath, dirName, extension;
import std.process : environment;
import std.string : indexOf, splitLines, strip, toLower;

/// Configuration for the automated compression benchmark test bed.
struct BenchConfig
{
    bool autoLocal = false;
    string[] sources;
    size_t dictSizeBytes = 32_768;
    size_t batchSize = 16;
    size_t minItemBytes = 128;
    size_t maxItemBytes = 512 * 1024;
    size_t maxTrainBytes = 8 * 1024 * 1024;
    size_t maxEvalBytes = 8 * 1024 * 1024;
    string saveDictPath; // empty = do not save, "default" = defaultPretrainedDictPath()
}

struct BenchCorpusFile
{
    string sourceTag; // "antigravity", "cursor", "grok", "gemini", "t3", "custom"
    string path;
    ubyte[][] items;
    size_t totalBytes;
}

struct BenchRow
{
    string granularity;      // "line", "batch", "file"
    string codec;            // "zstd", "zstd+dict", "lz4"
    int level;
    bool usesDict;
    string decompressDevice; // "cpu:zstd", "cpu:lz4_decompress_safe", "gpu:opencl"
    size_t itemCount;
    size_t blockCount;
    ulong rawBytes;
    ulong compressedBytes;
    double ratio;
    double savedPercent;
    double compressMs;
    double compressMBps;
    double decompressMs;
    double decompressMBps;
    bool verified;
    string note;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["granularity"] = JSONValue(granularity);
        o["codec"] = JSONValue(codec);
        o["level"] = JSONValue(level);
        o["usesDict"] = JSONValue(usesDict);
        o["decompressDevice"] = JSONValue(decompressDevice);
        o["itemCount"] = JSONValue(cast(long) itemCount);
        o["blockCount"] = JSONValue(cast(long) blockCount);
        o["rawBytes"] = JSONValue(cast(long) rawBytes);
        o["compressedBytes"] = JSONValue(cast(long) compressedBytes);
        o["ratio"] = JSONValue(ratio);
        o["savedPercent"] = JSONValue(savedPercent);
        o["compressMs"] = JSONValue(compressMs);
        o["compressMBps"] = JSONValue(compressMBps);
        o["decompressMs"] = JSONValue(decompressMs);
        o["decompressMBps"] = JSONValue(decompressMBps);
        o["verified"] = JSONValue(verified);
        if (note.length)
            o["note"] = JSONValue(note);
        return o;
    }
}

private struct SourceCandidate
{
    string tag;
    string path;
}

private bool isSkippedExtension(string path) @safe
{
    auto ext = extension(path).toLower;
    switch (ext)
    {
    case ".mp4":
    case ".mov":
    case ".webm":
    case ".pdf":
    case ".zip":
    case ".7z":
    case ".gz":
    case ".zst":
    case ".zstdict":
    case ".db":
    case ".sqlite":
    case ".sqlite3":
    case ".vscdb":
    case ".png":
    case ".jpg":
    case ".jpeg":
    case ".webp":
    case ".gif":
    case ".exe":
    case ".dll":
    case ".pdb":
    case ".lock":
    case ".bin":
        return true;
    default:
        return false;
    }
}

private bool isTextCandidate(string path) @safe
{
    if (isSkippedExtension(path))
        return false;
    auto ext = extension(path).toLower;
    return ext == ".jsonl" || ext == ".json" || ext == ".md" || ext == ".txt";
}

private string userHomeDir() @trusted
{
    version (Windows)
    {
        auto u = environment.get("USERPROFILE", "").strip;
        if (u.length)
            return u;
    }
    return environment.get("HOME", "").strip;
}

private SourceCandidate[] discoverAutoLocalSources()
{
    SourceCandidate[] list;
    auto home = userHomeDir();
    if (!home.length)
        return list;

    // 1. Antigravity brain transcripts (prefer transcript.jsonl, fall back to transcript_full.jsonl).
    auto agRoot = buildPath(home, ".gemini", "antigravity", "brain");
    if (exists(agRoot) && isDir(agRoot))
    {
        try
        {
            foreach (e; dirEntries(agRoot, SpanMode.shallow))
            {
                if (!e.isDir)
                    continue;
                auto p = buildPath(e.name, ".system_generated", "logs", "transcript.jsonl");
                if (exists(p) && isFile(p))
                    list ~= SourceCandidate("antigravity", p);
                else
                {
                    auto pf = buildPath(e.name, ".system_generated", "logs", "transcript_full.jsonl");
                    if (exists(pf) && isFile(pf))
                        list ~= SourceCandidate("antigravity", pf);
                }
            }
        }
        catch (Exception) {}
    }

    // 2. Cursor agent transcripts (.cursor/projects/*/agent-transcripts/**/*.jsonl)
    auto curRoot = buildPath(home, ".cursor", "projects");
    if (exists(curRoot) && isDir(curRoot))
    {
        try
        {
            foreach (e; dirEntries(curRoot, SpanMode.shallow))
            {
                if (!e.isDir)
                    continue;
                auto atDir = buildPath(e.name, "agent-transcripts");
                if (!exists(atDir) || !isDir(atDir))
                    continue;
                try
                {
                    foreach (fe; dirEntries(atDir, SpanMode.depth))
                    {
                        if (fe.isFile && isTextCandidate(fe.name))
                            list ~= SourceCandidate("cursor", fe.name);
                    }
                }
                catch (Exception) {}
            }
        }
        catch (Exception) {}
    }

    // 3. Grok local data + Downloads exports (*grok*.md / Gemini-*.md)
    auto grokDir = buildPath(home, ".grok");
    if (exists(grokDir) && isDir(grokDir))
    {
        try
        {
            foreach (fe; dirEntries(grokDir, SpanMode.depth))
            {
                if (fe.isFile && isTextCandidate(fe.name))
                    list ~= SourceCandidate("grok", fe.name);
            }
        }
        catch (Exception) {}
    }

    auto downloads = buildPath(home, "Downloads");
    if (exists(downloads) && isDir(downloads))
    {
        try
        {
            foreach (fe; dirEntries(downloads, SpanMode.shallow))
            {
                if (!fe.isFile || !isTextCandidate(fe.name))
                    continue;
                auto bn = baseName(fe.name).toLower;
                if (bn.canFind("grok"))
                    list ~= SourceCandidate("grok", fe.name);
                else if (bn.length >= 7 && bn[0 .. 7] == "gemini-" && bn.endsWith(".md"))
                    list ~= SourceCandidate("gemini", fe.name);
            }
        }
        catch (Exception) {}
    }

    // 4. T3 local transcripts (if present)
    auto t3Dir = buildPath(home, ".t3");
    if (exists(t3Dir) && isDir(t3Dir))
    {
        try
        {
            foreach (fe; dirEntries(t3Dir, SpanMode.depth))
            {
                if (fe.isFile && extension(fe.name).toLower == ".jsonl")
                    list ~= SourceCandidate("t3", fe.name);
            }
        }
        catch (Exception) {}
    }

    sort!((a, b) => a.path < b.path)(list);
    return list;
}

private SourceCandidate[] expandExplicitSources(const(string)[] paths)
{
    SourceCandidate[] list;
    foreach (raw; paths)
    {
        if (!exists(raw))
            continue;
        if (isFile(raw))
        {
            if (!isSkippedExtension(raw))
                list ~= SourceCandidate("custom", raw);
        }
        else if (isDir(raw))
        {
            try
            {
                foreach (fe; dirEntries(raw, SpanMode.depth))
                    if (fe.isFile && isTextCandidate(fe.name))
                        list ~= SourceCandidate("custom", fe.name);
            }
            catch (Exception) {}
        }
    }
    sort!((a, b) => a.path < b.path)(list);
    return list;
}

private ubyte[][] extractItemsFromFile(string tag, string path, size_t minBytes, size_t maxBytes)
{
    ubyte[][] items;
    string content;
    try
        content = readText(path);
    catch (Exception)
        return items;

    auto ext = extension(path).toLower;
    if (ext == ".jsonl")
    {
        foreach (rawLine; content.splitLines())
        {
            auto t = rawLine.strip;
            if (t.length < minBytes)
                continue;
            if (t.length > maxBytes)
                t = t[0 .. maxBytes];

            if (tag == "antigravity")
            {
                // Keep tool calls and tool/step output JSON lines (skip empty/tiny metadata).
                if (t.canFind(`"tool_calls"`) || t.canFind(`"GENERIC"`) ||
                    t.canFind(`"TOOL_RESPONSE"`) || t.canFind(`"type":"tool`) ||
                    t.canFind(`"command"`) || t.canFind(`"content"`))
                {
                    items ~= (cast(const(ubyte)[]) t).dup;
                }
            }
            else if (tag == "cursor")
            {
                if (t.canFind(`"tool`) || t.canFind(`"role"`) || t.canFind(`"message"`))
                    items ~= (cast(const(ubyte)[]) t).dup;
            }
            else
            {
                items ~= (cast(const(ubyte)[]) t).dup;
            }
        }
    }
    else if (ext == ".json")
    {
        auto t = content.strip;
        if (t.length >= minBytes)
            items ~= (cast(const(ubyte)[]) (t.length > maxBytes ? t[0 .. maxBytes] : t)).dup;
    }
    else
    {
        // Markdown / text exports: extract fenced code blocks first, then sizeable paragraphs.
        auto lines = content.splitLines();
        bool inFence = false;
        auto buf = appender!string();
        foreach (line; lines)
        {
            auto tr = line.strip;
            if (tr.length >= 3 && tr[0 .. 3] == "```")
            {
                if (inFence)
                {
                    auto block = buf.data.strip;
                    if (block.length >= minBytes)
                        items ~= (cast(const(ubyte)[]) (block.length > maxBytes ? block[0 .. maxBytes] : block)).dup;
                    buf = appender!string();
                    inFence = false;
                }
                else
                {
                    buf = appender!string();
                    inFence = true;
                }
                continue;
            }
            if (inFence)
            {
                buf ~= line;
                buf ~= "\n";
            }
            else if (tr.length >= minBytes)
            {
                items ~= (cast(const(ubyte)[]) (tr.length > maxBytes ? tr[0 .. maxBytes] : tr)).dup;
            }
        }
        if (inFence)
        {
            auto block = buf.data.strip;
            if (block.length >= minBytes)
                items ~= (cast(const(ubyte)[]) (block.length > maxBytes ? block[0 .. maxBytes] : block)).dup;
        }
    }

    return items;
}

private void appendU32LE(ref typeof(appender!(ubyte[])()) dst, uint v)
{
    dst.put(cast(ubyte)(v & 0xFF));
    dst.put(cast(ubyte)((v >> 8) & 0xFF));
    dst.put(cast(ubyte)((v >> 16) & 0xFF));
    dst.put(cast(ubyte)((v >> 24) & 0xFF));
}

private ubyte[] packLengthPrefixed(const(ubyte[])[] items)
{
    auto buf = appender!(ubyte[])();
    foreach (it; items)
    {
        appendU32LE(buf, cast(uint) it.length);
        buf.put(it);
    }
    return buf.data;
}

private BenchRow runBenchmarkRow(string granularity, string codec, int level, const(ubyte)[] dict,
    bool useGpu, const(ubyte[])[] blocks, size_t itemCount)
{
    BenchRow row;
    row.granularity = granularity;
    row.codec = codec;
    row.level = level;
    row.usesDict = dict.length > 0;
    row.itemCount = itemCount;
    row.blockCount = blocks.length;

    auto rawSizes = new size_t[blocks.length];
    ulong totalRaw = 0;
    foreach (i, b; blocks)
    {
        rawSizes[i] = b.length;
        totalRaw += b.length;
    }
    row.rawBytes = totalRaw;

    // 1. Compress timing
    auto compressed = new ubyte[][blocks.length];
    auto cStart = MonoTime.currTime;
    ulong totalComp = 0;
    foreach (i, b; blocks)
    {
        if (codec == "lz4")
            compressed[i] = lz4Compress(b, level);
        else
            compressed[i] = zstdCompress(b, level, dict);
        totalComp += compressed[i].length;
    }
    auto cEnd = MonoTime.currTime;
    row.compressedBytes = totalComp;
    row.compressMs = (cEnd - cStart).total!"usecs" / 1000.0;
    row.compressMBps = row.compressMs > 0.001 ? ((cast(double) totalRaw / (1024.0 * 1024.0)) / (row.compressMs / 1000.0)) : 0.0;
    row.ratio = totalComp > 0 ? cast(double) totalRaw / cast(double) totalComp : 1.0;
    long saved = totalRaw > totalComp ? cast(long)(totalRaw - totalComp) : 0;
    row.savedPercent = totalRaw > 0 ? (cast(double) saved / cast(double) totalRaw) * 100.0 : 0.0;

    // 2. Decompress timing + exact byte verification
    auto decoded = new ubyte[][blocks.length];
    bool verified = true;
    auto dStart = MonoTime.currTime;

    if (codec == "lz4" && useGpu)
    {
        if (gpuCanDecompress("lz4"))
        {
            string gpuErr;
            auto constIn = new const(ubyte)[][compressed.length];
            foreach (i, c; compressed)
                constIn[i] = c;
            ubyte[][] gpuOuts;
            if (gpuDecompressLz4Batch(constIn, rawSizes, gpuOuts, gpuErr))
            {
                decoded = gpuOuts;
                row.decompressDevice = "gpu:opencl";
            }
            else
            {
                row.decompressDevice = "cpu:lz4_decompress_safe";
                row.note = "GPU fallback: " ~ gpuErr;
                foreach (i, c; compressed)
                    decoded[i] = lz4DecompressSafe(c, rawSizes[i]);
            }
        }
        else
        {
            row.decompressDevice = "cpu:lz4_decompress_safe";
            row.note = "GPU fallback: " ~ gpuDecompInfo().initError;
            foreach (i, c; compressed)
                decoded[i] = lz4DecompressSafe(c, rawSizes[i]);
        }
    }
    else if (codec == "lz4")
    {
        row.decompressDevice = "cpu:lz4_decompress_safe";
        foreach (i, c; compressed)
            decoded[i] = lz4DecompressSafe(c, rawSizes[i]);
    }
    else
    {
        row.decompressDevice = "cpu:zstd";
        foreach (i, c; compressed)
            decoded[i] = zstdDecompress(c, dict, rawSizes[i]);
    }

    auto dEnd = MonoTime.currTime;
    row.decompressMs = (dEnd - dStart).total!"usecs" / 1000.0;
    row.decompressMBps = row.decompressMs > 0.001 ? ((cast(double) totalRaw / (1024.0 * 1024.0)) / (row.decompressMs / 1000.0)) : 0.0;

    foreach (i, b; blocks)
    {
        if (decoded[i] != b)
        {
            verified = false;
            break;
        }
    }
    row.verified = verified;
    return row;
}

/// Runs the automated real-data compression benchmark suite across line, batch, and file granularities.
JSONValue runCompressionBenchmark(const ref BenchConfig cfg)
{
    SourceCandidate[] candidates;
    if (cfg.sources.length)
        candidates = expandExplicitSources(cfg.sources);
    if (cfg.autoLocal || !cfg.sources.length)
    {
        auto autoFound = discoverAutoLocalSources();
        candidates ~= autoFound;
    }

    BenchCorpusFile[] corpus;
    size_t[string] bySourceFiles;
    ulong[string] bySourceBytes;

    // Cap scanning once we have plenty of diverse data for both train and eval splits.
    size_t maxTotalBytes = cfg.maxTrainBytes + cfg.maxEvalBytes;
    ulong scannedBytes = 0;

    // Shuffle deterministically across sources by interleaving tags (round-robin) so Antigravity,
    // Cursor, and Grok are all fairly represented inside train and eval caps!
    SourceCandidate[][string] buckets;
    foreach (c; candidates)
        buckets[c.tag] ~= c;
    string[] tags = buckets.keys.sort.array;
    size_t[] cursors = new size_t[tags.length];
    SourceCandidate[] interleaved;
    bool more = true;
    while (more)
    {
        more = false;
        foreach (ti, tag; tags)
        {
            auto arr = buckets[tag];
            if (cursors[ti] < arr.length)
            {
                interleaved ~= arr[cursors[ti]++];
                more = true;
            }
        }
    }

    foreach (c; interleaved)
    {
        auto items = extractItemsFromFile(c.tag, c.path, cfg.minItemBytes, cfg.maxItemBytes);
        if (!items.length)
            continue;
        size_t fbytes = 0;
        foreach (it; items)
            fbytes += it.length;
        BenchCorpusFile cf;
        cf.sourceTag = c.tag;
        cf.path = c.path;
        cf.items = items;
        cf.totalBytes = fbytes;
        corpus ~= cf;
        bySourceFiles[c.tag] = bySourceFiles.get(c.tag, 0) + 1;
        bySourceBytes[c.tag] = bySourceBytes.get(c.tag, 0) + fbytes;
        scannedBytes += fbytes;
        if (scannedBytes >= maxTotalBytes * 2)
            break;
    }

    // Honest out-of-sample split: even files -> train, odd files -> held-out eval.
    ubyte[][] trainSamples;
    size_t trainBytes = 0;
    size_t trainFiles = 0;

    BenchCorpusFile[] evalFiles;
    ubyte[][] evalItems;
    size_t evalBytes = 0;

    if (corpus.length == 1)
    {
        auto only = corpus[0];
        size_t half = only.items.length / 2;
        if (half == 0) half = only.items.length;
        foreach (i, it; only.items)
        {
            if (i < half && trainBytes < cfg.maxTrainBytes)
            {
                trainSamples ~= it;
                trainBytes += it.length;
            }
            else if (evalBytes < cfg.maxEvalBytes)
            {
                evalItems ~= it;
                evalBytes += it.length;
            }
        }
        trainFiles = 1;
        if (evalItems.length)
        {
            BenchCorpusFile ef;
            ef.sourceTag = only.sourceTag;
            ef.path = only.path;
            ef.items = evalItems;
            ef.totalBytes = evalBytes;
            evalFiles ~= ef;
        }
    }
    else
    {
        foreach (fi, cf; corpus)
        {
            if ((fi % 2) == 0)
            {
                if (trainBytes >= cfg.maxTrainBytes)
                    continue;
                trainFiles++;
                foreach (it; cf.items)
                {
                    if (trainBytes + it.length > cfg.maxTrainBytes && trainSamples.length >= 2)
                        break;
                    trainSamples ~= it;
                    trainBytes += it.length;
                }
            }
            else
            {
                if (evalBytes >= cfg.maxEvalBytes)
                    continue;
                ubyte[][] kept;
                size_t keptBytes = 0;
                foreach (it; cf.items)
                {
                    if (evalBytes + it.length > cfg.maxEvalBytes && evalItems.length > 0)
                        break;
                    kept ~= it;
                    evalItems ~= it;
                    keptBytes += it.length;
                    evalBytes += it.length;
                }
                if (kept.length)
                {
                    BenchCorpusFile ef;
                    ef.sourceTag = cf.sourceTag;
                    ef.path = cf.path;
                    ef.items = kept;
                    ef.totalBytes = keptBytes;
                    evalFiles ~= ef;
                }
            }
        }
    }

    // Train zstd dictionary strictly on the train split.
    ubyte[] dict;
    bool dictTrained = false;
    string dictIdHex;
    string savedDictPath;
    if (trainSamples.length >= 2 && trainBytes >= 512)
    {
        dict = zstdTrainDict(trainSamples, cfg.dictSizeBytes);
        if (dict.length > 0)
        {
            dictTrained = true;
            uint did = zstdDictId(dict);
            dictIdHex = did != 0 ? format("%08x", did) : "";
            if (cfg.saveDictPath.length)
            {
                string dest = cfg.saveDictPath == "default" ? defaultPretrainedDictPath() : cfg.saveDictPath;
                if (dest.length)
                {
                    mkdirRecurse(dirName(dest));
                    auto tmp = dest ~ ".tmp";
                    write(tmp, dict);
                    rename(tmp, dest);
                    savedDictPath = dest;
                }
            }
        }
    }

    // Prepare batch-level blocks (length-prefixed chunks of `batchSize` items).
    size_t bsz = cfg.batchSize > 0 ? cfg.batchSize : 16;
    ubyte[][] batchBlocks;
    for (size_t i = 0; i < evalItems.length; i += bsz)
    {
        size_t end = min(i + bsz, evalItems.length);
        batchBlocks ~= packLengthPrefixed(evalItems[i .. end]);
    }

    // Prepare file-level blocks (one length-prefixed block per held-out conversation file).
    ubyte[][] fileBlocks;
    foreach (ef; evalFiles)
        fileBlocks ~= packLengthPrefixed(ef.items);

    BenchRow[] rows;
    if (evalItems.length > 0)
    {
        // Warm up GPU OpenCL kernel compile before timing.
        cast(void) gpuDecompInfo();

        // 1. Line-level (random-access per item)
        foreach (lvl; [1, 2, 3])
            rows ~= runBenchmarkRow("line", "zstd", lvl, null, false, evalItems, evalItems.length);
        if (dictTrained)
            foreach (lvl; [1, 2, 3])
                rows ~= runBenchmarkRow("line", "zstd+dict", lvl, dict, false, evalItems, evalItems.length);
        foreach (lvl; [0, 1, 3, 9, 12])
            rows ~= runBenchmarkRow("line", "lz4", lvl, null, false, evalItems, evalItems.length);
        foreach (lvl; [1, 9])
            rows ~= runBenchmarkRow("line", "lz4", lvl, null, true, evalItems, evalItems.length);

        // 2. Batch-level
        if (batchBlocks.length > 0)
        {
            foreach (lvl; [1, 3])
                rows ~= runBenchmarkRow("batch", "zstd", lvl, null, false, batchBlocks, evalItems.length);
            if (dictTrained)
                foreach (lvl; [1, 3])
                    rows ~= runBenchmarkRow("batch", "zstd+dict", lvl, dict, false, batchBlocks, evalItems.length);
            foreach (lvl; [1, 9])
                rows ~= runBenchmarkRow("batch", "lz4", lvl, null, false, batchBlocks, evalItems.length);
            foreach (lvl; [1, 9])
                rows ~= runBenchmarkRow("batch", "lz4", lvl, null, true, batchBlocks, evalItems.length);
        }

        // 3. File-level
        if (fileBlocks.length > 0)
        {
            foreach (lvl; [1, 3])
                rows ~= runBenchmarkRow("file", "zstd", lvl, null, false, fileBlocks, evalItems.length);
            if (dictTrained)
                foreach (lvl; [1, 3])
                    rows ~= runBenchmarkRow("file", "zstd+dict", lvl, dict, false, fileBlocks, evalItems.length);
            foreach (lvl; [1, 9])
                rows ~= runBenchmarkRow("file", "lz4", lvl, null, false, fileBlocks, evalItems.length);
            foreach (lvl; [1, 9])
                rows ~= runBenchmarkRow("file", "lz4", lvl, null, true, fileBlocks, evalItems.length);
        }
    }

    JSONValue bySourceJson = JSONValue.emptyObject;
    foreach (tag, fcount; bySourceFiles)
    {
        JSONValue s = JSONValue.emptyObject;
        s["files"] = JSONValue(cast(long) fcount);
        s["bytes"] = JSONValue(cast(long) bySourceBytes.get(tag, 0));
        bySourceJson[tag] = s;
    }

    JSONValue corpusJson = JSONValue.emptyObject;
    corpusJson["trainFiles"] = JSONValue(cast(long) trainFiles);
    corpusJson["trainItems"] = JSONValue(cast(long) trainSamples.length);
    corpusJson["trainBytes"] = JSONValue(cast(long) trainBytes);
    corpusJson["evalFiles"] = JSONValue(cast(long) evalFiles.length);
    corpusJson["evalItems"] = JSONValue(cast(long) evalItems.length);
    corpusJson["evalBytes"] = JSONValue(cast(long) evalBytes);
    corpusJson["batchSize"] = JSONValue(cast(long) bsz);
    corpusJson["bySource"] = bySourceJson;

    JSONValue backends = JSONValue.emptyObject;
    backends["zstd"] = zstdBackendInfo().toJson();
    backends["lz4"] = lz4BackendInfo().toJson();
    backends["gpu"] = gpuDecompInfo().toJson();

    JSONValue rowsArr = JSONValue.emptyArray;
    foreach (ref r; rows)
        rowsArr.array ~= r.toJson();

    JSONValue report = JSONValue.emptyObject;
    report["corpus"] = corpusJson;
    report["dictTrained"] = JSONValue(dictTrained);
    report["dictBytes"] = JSONValue(cast(long) dict.length);
    if (dictIdHex.length)
        report["dictId"] = JSONValue(dictIdHex);
    if (savedDictPath.length)
        report["savedDictPath"] = JSONValue(savedDictPath);
    report["backends"] = backends;
    report["results"] = rowsArr;
    return report;
}

/// Formats a benchmark JSON report into a clean Markdown table.
string formatBenchMarkdown(JSONValue report)
{
    auto buf = appender!string();
    auto c = report["corpus"];
    buf ~= "## Compression Benchmark Summary\n\n";
    buf ~= format("- **Train split:** %s files, %s items, %s bytes\n",
        c["trainFiles"].integer, c["trainItems"].integer, c["trainBytes"].integer);
    buf ~= format("- **Held-out eval split:** %s files, %s items, %s bytes (batch size %s)\n",
        c["evalFiles"].integer, c["evalItems"].integer, c["evalBytes"].integer, c["batchSize"].integer);
    buf ~= format("- **Pretrained zstd dict:** %s (%s bytes%s)\n\n",
        report["dictTrained"].boolean ? "trained" : "not trained",
        report["dictBytes"].integer,
        ("dictId" in report) ? (", id=" ~ report["dictId"].str) : "");

    buf ~= "| Granularity | Codec | Lvl | Device | Blocks | Raw B | Comp B | Ratio | Saved | Comp MB/s | Decomp MB/s | OK |\n";
    buf ~= "| --- | --- | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |\n";
    if ("results" in report && report["results"].type == JSONType.array)
    {
        foreach (r; report["results"].array)
        {
            buf ~= format("| %s | %s | %s | %s | %s | %s | %s | %.2fx | %.1f%% | %.1f | %.1f | %s |\n",
                r["granularity"].str,
                r["codec"].str,
                r["level"].integer,
                r["decompressDevice"].str,
                r["blockCount"].integer,
                r["rawBytes"].integer,
                r["compressedBytes"].integer,
                r["ratio"].type == JSONType.float_ ? r["ratio"].floating : cast(double) r["ratio"].integer,
                r["savedPercent"].type == JSONType.float_ ? r["savedPercent"].floating : cast(double) r["savedPercent"].integer,
                r["compressMBps"].type == JSONType.float_ ? r["compressMBps"].floating : cast(double) r["compressMBps"].integer,
                r["decompressMBps"].type == JSONType.float_ ? r["decompressMBps"].floating : cast(double) r["decompressMBps"].integer,
                r["verified"].boolean ? "yes" : "NO");
        }
    }
    return buf.data;
}
