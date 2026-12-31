module harness.toolblobs;

import harness.gpudecomp;
import harness.lz4;
import harness.models : ToolBlobRef;
import harness.zstd;

import std.algorithm : canFind, sort;
import std.array : appender, join, split;
import std.conv : to;
import std.datetime : Clock, dur, SysTime;
import std.datetime.timezone : UTC;
import std.digest : LetterCase, toHexString;
import std.digest.sha : sha256Of;
import std.file : dirEntries, exists, getSize, mkdirRecurse, read, readText, rename, SpanMode, write;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : baseName, buildPath, dirName;
import std.process : environment;
import std.stdio : File;
import std.string : indexOf, lastIndexOf, replace, splitLines, strip, toLower;

/// Binary frame magic for `nodes/{id}/tool_blobs.bin`.
private enum char[4] HTB_MAGIC = ['H', 'T', 'B', '1'];
private enum size_t HTB_HEADER_SIZE = 20;

private enum ubyte CODEC_RAW = 0;
private enum ubyte CODEC_ZSTD = 1;
private enum ubyte CODEC_ZSTD_DICT = 2;
private enum ubyte CODEC_LZ4 = 3;

private enum ubyte FLAG_TOOL_CALL = 0;
private enum ubyte FLAG_TOOL_OUTPUT = 1;

/// Error raised by tool-blob policy, container I/O, or integrity verification.
class ToolBlobError : Exception
{
    this(string message, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
    {
        super(message, file, line);
    }
}

/// Persistent compression and retention policy (`$CHAT_ROOT/storage_policy.json`).
struct ToolCompressionPolicy
{
    string codec = "zstd";            // "zstd" | "lz4"
    int compressionLevel = 3;         // zstd: 1..3 (default 3); lz4: 0..12 (default 1)
    int retentionHours = 48;          // 2-day default uncompressed retention
    uint minCompressBytes = 128;      // skip framing bloat on tiny payloads
    bool useDictionary = true;        // applies to zstd
    uint dictSizeBytes = 32_768;      // 32 KB (16–64 KB sweet spot)
    bool compressOnCapture = false;   // true or retentionHours == 0 compresses immediately
    string gpuDecompress = "auto";    // "auto" | "always" | "off"
    uint gpuMinBatchBytes = 65_536;   // 64 KB threshold for auto GPU batching
    uint gpuMinBatchItems = 4;        // 4-item threshold for auto GPU batching

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["codec"] = JSONValue(codec);
        o["compressionLevel"] = JSONValue(compressionLevel);
        o["retentionHours"] = JSONValue(retentionHours);
        o["minCompressBytes"] = JSONValue(cast(long) minCompressBytes);
        o["useDictionary"] = JSONValue(useDictionary);
        o["dictSizeBytes"] = JSONValue(cast(long) dictSizeBytes);
        o["compressOnCapture"] = JSONValue(compressOnCapture);
        o["gpuDecompress"] = JSONValue(gpuDecompress);
        o["gpuMinBatchBytes"] = JSONValue(cast(long) gpuMinBatchBytes);
        o["gpuMinBatchItems"] = JSONValue(cast(long) gpuMinBatchItems);
        return o;
    }

    static ToolCompressionPolicy fromJson(JSONValue j)
    {
        ToolCompressionPolicy p;
        if (j.type != JSONType.object)
            return p;
        if ("codec" in j && j["codec"].type == JSONType.string)
            p.codec = j["codec"].str.strip.toLower;
        if ("compressionLevel" in j && j["compressionLevel"].type == JSONType.integer)
            p.compressionLevel = cast(int) j["compressionLevel"].integer;
        else
            p.compressionLevel = defaultLevelForCodec(p.codec);
        if ("retentionHours" in j && j["retentionHours"].type == JSONType.integer)
            p.retentionHours = cast(int) j["retentionHours"].integer;
        if ("minCompressBytes" in j && (j["minCompressBytes"].type == JSONType.integer || j["minCompressBytes"].type == JSONType.uinteger))
            p.minCompressBytes = cast(uint) (j["minCompressBytes"].type == JSONType.uinteger ? j["minCompressBytes"].uinteger : j["minCompressBytes"].integer);
        if ("useDictionary" in j && (j["useDictionary"].type == JSONType.true_ || j["useDictionary"].type == JSONType.false_))
            p.useDictionary = j["useDictionary"].boolean;
        if ("dictSizeBytes" in j && (j["dictSizeBytes"].type == JSONType.integer || j["dictSizeBytes"].type == JSONType.uinteger))
            p.dictSizeBytes = cast(uint) (j["dictSizeBytes"].type == JSONType.uinteger ? j["dictSizeBytes"].uinteger : j["dictSizeBytes"].integer);
        if ("compressOnCapture" in j && (j["compressOnCapture"].type == JSONType.true_ || j["compressOnCapture"].type == JSONType.false_))
            p.compressOnCapture = j["compressOnCapture"].boolean;
        if ("gpuDecompress" in j && j["gpuDecompress"].type == JSONType.string)
            p.gpuDecompress = j["gpuDecompress"].str.strip.toLower;
        if ("gpuMinBatchBytes" in j && (j["gpuMinBatchBytes"].type == JSONType.integer || j["gpuMinBatchBytes"].type == JSONType.uinteger))
            p.gpuMinBatchBytes = cast(uint) (j["gpuMinBatchBytes"].type == JSONType.uinteger ? j["gpuMinBatchBytes"].uinteger : j["gpuMinBatchBytes"].integer);
        if ("gpuMinBatchItems" in j && (j["gpuMinBatchItems"].type == JSONType.integer || j["gpuMinBatchItems"].type == JSONType.uinteger))
            p.gpuMinBatchItems = cast(uint) (j["gpuMinBatchItems"].type == JSONType.uinteger ? j["gpuMinBatchItems"].uinteger : j["gpuMinBatchItems"].integer);
        return p;
    }
}

/// Returns the recommended default compression level for a codec.
int defaultLevelForCodec(string codec) @safe pure
{
    switch (codec.strip.toLower)
    {
    case "lz4":
        return 1;
    case "zstd":
    default:
        return 3;
    }
}

/// Validates codec name, level range, and GPU decompression mode.
void validatePolicy(const ref ToolCompressionPolicy p)
{
    auto c = p.codec.strip.toLower;
    if (c == "zstd")
    {
        if (p.compressionLevel < 1 || p.compressionLevel > 3)
            throw new ToolBlobError(format("zstd compressionLevel must be in 1..3 (got %s)", p.compressionLevel));
    }
    else if (c == "lz4")
    {
        if (p.compressionLevel < 0 || p.compressionLevel > 12)
            throw new ToolBlobError(format("lz4 compressionLevel must be in 0..12 (got %s)", p.compressionLevel));
    }
    else
    {
        throw new ToolBlobError("codec must be 'zstd' or 'lz4' (got '" ~ p.codec ~ "')");
    }

    auto g = p.gpuDecompress.strip.toLower;
    if (g != "auto" && g != "always" && g != "off")
        throw new ToolBlobError("gpuDecompress must be 'auto', 'always', or 'off' (got '" ~ p.gpuDecompress ~ "')");

    if (p.retentionHours < 0)
        throw new ToolBlobError("retentionHours cannot be negative");
}

/// Describes available codecs, valid levels, presets, and GPU decompression modes.
JSONValue codecCatalogJson()
{
    JSONValue zstdInfo = JSONValue.emptyObject;
    zstdInfo["defaultLevel"] = JSONValue(3);
    zstdInfo["minLevel"] = JSONValue(1);
    zstdInfo["maxLevel"] = JSONValue(3);
    zstdInfo["supportsDictionary"] = JSONValue(true);
    JSONValue zPresets = JSONValue.emptyObject;
    zPresets["1"] = JSONValue("fast");
    zPresets["2"] = JSONValue("balanced");
    zPresets["3"] = JSONValue("default-best");
    zstdInfo["presets"] = zPresets;

    JSONValue lz4Info = JSONValue.emptyObject;
    lz4Info["defaultLevel"] = JSONValue(1);
    lz4Info["minLevel"] = JSONValue(0);
    lz4Info["maxLevel"] = JSONValue(12);
    lz4Info["supportsDictionary"] = JSONValue(false);
    lz4Info["decompressor"] = JSONValue("lz4_decompress_safe");
    lz4Info["gpuAccelerated"] = JSONValue(true);
    JSONValue lPresets = JSONValue.emptyObject;
    lPresets["0"] = JSONValue("fast-4");
    lPresets["1"] = JSONValue("default");
    lPresets["3"] = JSONValue("hc-fast");
    lPresets["9"] = JSONValue("hc-default");
    lPresets["12"] = JSONValue("hc-max");
    lz4Info["presets"] = lPresets;

    JSONValue codecs = JSONValue.emptyObject;
    codecs["zstd"] = zstdInfo;
    codecs["lz4"] = lz4Info;

    JSONValue modes = JSONValue.emptyArray;
    modes.array ~= JSONValue("auto");
    modes.array ~= JSONValue("always");
    modes.array ~= JSONValue("off");

    JSONValue out_ = JSONValue.emptyObject;
    out_["codecs"] = codecs;
    out_["gpuDecompressModes"] = modes;
    return out_;
}

/// Result of reading/decompressing one tool blob with provenance telemetry.
struct BlobReadResult
{
    string text;
    string decompressedBy;   // "gpu:opencl", "cpu:lz4_decompress_safe", "cpu:zstd", or "raw"
    bool gpuFallback;
    string fallbackReason;
}

/// Tool call or tool output extracted from a mixed assistant message.
struct ExtractedToolEvent
{
    string eventKind;   // "tool_call" | "tool_output"
    string toolName;
    string toolCallId;
    string text;
    bool isError;
}

struct ExtractedMessage
{
    string cleanProse;
    ExtractedToolEvent[] events;
}

/// Report returned by `compactNode` / `compactAll`.
struct CompactionReport
{
    string[] nodesScanned;
    size_t toolCallsCompressed;
    size_t toolOutputsCompressed;
    size_t skippedHot;
    size_t skippedSmall;
    size_t skippedAlreadyCompressed;
    size_t skippedIncompressible;
    ulong rawBytesProcessed;
    ulong compressedBytesWritten;
    string dictId;
    bool dictTrained;
    string codec;
    int compressionLevel;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        JSONValue na = JSONValue.emptyArray;
        foreach (n; nodesScanned)
            na.array ~= JSONValue(n);
        o["nodesScanned"] = na;
        o["toolCallsCompressed"] = JSONValue(cast(long) toolCallsCompressed);
        o["toolOutputsCompressed"] = JSONValue(cast(long) toolOutputsCompressed);
        o["skippedHot"] = JSONValue(cast(long) skippedHot);
        o["skippedSmall"] = JSONValue(cast(long) skippedSmall);
        o["skippedAlreadyCompressed"] = JSONValue(cast(long) skippedAlreadyCompressed);
        o["skippedIncompressible"] = JSONValue(cast(long) skippedIncompressible);
        o["rawBytesProcessed"] = JSONValue(cast(long) rawBytesProcessed);
        o["compressedBytesWritten"] = JSONValue(cast(long) compressedBytesWritten);
        long saved = rawBytesProcessed > compressedBytesWritten
            ? cast(long)(rawBytesProcessed - compressedBytesWritten) : 0;
        double pct = rawBytesProcessed > 0
            ? (cast(double) saved / cast(double) rawBytesProcessed) * 100.0 : 0.0;
        o["savedBytes"] = JSONValue(saved);
        o["savedPercent"] = JSONValue(pct);
        o["codec"] = JSONValue(codec);
        o["compressionLevel"] = JSONValue(compressionLevel);
        if (dictId.length)
            o["dictId"] = JSONValue(dictId);
        o["dictTrained"] = JSONValue(dictTrained);
        return o;
    }
}

/// Policy controlling intelligent tool-output stripping in follow-up LLM contexts.
struct ContextPolicy
{
    size_t keepRecentToolPairs = 4;
    bool stripOlderToolOutputs = true;
    bool stripOlderToolInputs = false;
    size_t maxInlineToolOutputBytes = 8_192;
    size_t maxOlderToolInputBytes = 2_048;
}

/// Projected conversation context ready for follow-up model turns.
struct ContextProjection
{
    JSONValue[] messages;
    size_t totalLines;
    size_t strippedOutputs;
    size_t strippedInputs;
    size_t truncatedRecentOutputs;
    size_t keptToolEvents;
    ulong rawToolBytes;
    ulong projectedToolBytes;
    size_t estimatedTokensSaved;
    size_t gpuDecompressedCount;
    size_t cpuFallbackCount;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        JSONValue ma = JSONValue.emptyArray;
        foreach (m; messages)
            ma.array ~= m;
        o["messages"] = ma;
        o["totalLines"] = JSONValue(cast(long) totalLines);
        o["strippedOutputs"] = JSONValue(cast(long) strippedOutputs);
        o["strippedInputs"] = JSONValue(cast(long) strippedInputs);
        o["truncatedRecentOutputs"] = JSONValue(cast(long) truncatedRecentOutputs);
        o["keptToolEvents"] = JSONValue(cast(long) keptToolEvents);
        o["rawToolBytes"] = JSONValue(cast(long) rawToolBytes);
        o["projectedToolBytes"] = JSONValue(cast(long) projectedToolBytes);
        o["estimatedTokensSaved"] = JSONValue(cast(long) estimatedTokensSaved);
        o["gpuDecompressedCount"] = JSONValue(cast(long) gpuDecompressedCount);
        o["cpuFallbackCount"] = JSONValue(cast(long) cpuFallbackCount);
        return o;
    }
}

private struct FrameHeader
{
    ubyte codec;
    ubyte flags;
    ushort reserved;
    uint rawLen;
    uint payloadLen;
    uint dictId;
}

private void putU16LE(ubyte[] buf, size_t off, ushort v) @safe pure nothrow
{
    buf[off] = cast(ubyte)(v & 0xFF);
    buf[off + 1] = cast(ubyte)((v >> 8) & 0xFF);
}

private void putU32LE(ubyte[] buf, size_t off, uint v) @safe pure nothrow
{
    buf[off] = cast(ubyte)(v & 0xFF);
    buf[off + 1] = cast(ubyte)((v >> 8) & 0xFF);
    buf[off + 2] = cast(ubyte)((v >> 16) & 0xFF);
    buf[off + 3] = cast(ubyte)((v >> 24) & 0xFF);
}

private ushort getU16LE(const(ubyte)[] buf, size_t off) @safe pure nothrow
{
    return cast(ushort)(buf[off] | (cast(ushort) buf[off + 1] << 8));
}

private uint getU32LE(const(ubyte)[] buf, size_t off) @safe pure nothrow
{
    return cast(uint) buf[off] |
        (cast(uint) buf[off + 1] << 8) |
        (cast(uint) buf[off + 2] << 16) |
        (cast(uint) buf[off + 3] << 24);
}

/// Parses both basic ISO (`20261231T051250Z`) and extended ISO (`2026-12-31T05:12:50Z`).
SysTime parseIsoTimestamp(string iso) @safe
{
    auto s = iso.strip;
    if (!s.length)
        return SysTime.init;
    if (s.length && s[$ - 1] == 'Z')
        s = s[0 .. $ - 1] ~ "+00:00";
    try
        return SysTime.fromISOString(s);
    catch (Exception)
    {
    }
    try
        return SysTime.fromISOExtString(s);
    catch (Exception)
        return SysTime.init;
}

private string nowUtcIso()
{
    return Clock.currTime(UTC()).toISOString();
}

private string sha256Hex(const(ubyte)[] data)
{
    auto digest = sha256Of(data);
    return toHexString!(LetterCase.lower)(digest).idup;
}

private string makeBlobId(string shaHex, ulong offset, uint payloadLen)
{
    auto prefix = shaHex.length >= 12 ? shaHex[0 .. 12] : shaHex;
    return format("tb-%s-%s-%s", prefix, offset, payloadLen);
}

private void atomicWriteText(string path, string content)
{
    auto parent = dirName(path);
    if (parent.length && parent != ".")
        mkdirRecurse(parent);
    auto tmp = path ~ ".tmp";
    write(tmp, content);
    rename(tmp, path);
}

/// Policy file path inside `chatRoot`.
string storagePolicyPath(string chatRoot) @safe pure nothrow
{
    return buildPath(chatRoot, "storage_policy.json");
}

/// Loads `ToolCompressionPolicy` from `$CHAT_ROOT/storage_policy.json` or returns defaults.
ToolCompressionPolicy loadPolicy(string chatRoot)
{
    auto path = storagePolicyPath(chatRoot);
    if (!exists(path))
        return ToolCompressionPolicy.init;
    try
    {
        auto p = ToolCompressionPolicy.fromJson(parseJSON(readText(path)));
        validatePolicy(p);
        return p;
    }
    catch (Exception)
        return ToolCompressionPolicy.init;
}

/// Validates and persists `ToolCompressionPolicy` atomically to `$CHAT_ROOT/storage_policy.json`.
void savePolicy(string chatRoot, const ref ToolCompressionPolicy p)
{
    validatePolicy(p);
    mkdirRecurse(chatRoot);
    atomicWriteText(storagePolicyPath(chatRoot), p.toJson().toPrettyString() ~ "\n");
}

/// Extracts well-delimited inline tool call/output blocks from assistant prose,
/// leaving summaries and findings untouched.
ExtractedMessage extractToolEventsFromText(string text)
{
    ExtractedMessage res;
    if (!text.length)
        return res;

    auto lines = text.splitLines();
    string[] proseLines;
    size_t i = 0;

    while (i < lines.length)
    {
        auto trimmed = lines[i].strip;

        // XML-style <tool_call>...</tool_call> or <tool_output>...</tool_output>
        if (startsWithTag(trimmed, "<tool_call>") || startsWithTag(trimmed, "<tool_output>"))
        {
            bool isOut = startsWithTag(trimmed, "<tool_output>");
            string openTag = isOut ? "<tool_output>" : "<tool_call>";
            string closeTag = isOut ? "</tool_output>" : "</tool_call>";
            auto firstRest = trimmed[openTag.length .. $];
            auto closeIdx = firstRest.indexOf(closeTag);
            string inner;
            if (closeIdx >= 0)
            {
                inner = firstRest[0 .. closeIdx].strip;
                i++;
            }
            else
            {
                auto buf = appender!string();
                if (firstRest.strip.length)
                {
                    buf ~= firstRest;
                    buf ~= "\n";
                }
                i++;
                while (i < lines.length)
                {
                    auto cIdx = lines[i].indexOf(closeTag);
                    if (cIdx >= 0)
                    {
                        auto before = lines[i][0 .. cIdx];
                        if (before.length)
                            buf ~= before;
                        i++;
                        break;
                    }
                    buf ~= lines[i];
                    buf ~= "\n";
                    i++;
                }
                inner = buf.data.strip;
            }
            res.events ~= buildExtractedEvent(isOut ? "tool_output" : "tool_call", inner);
            continue;
        }

        // Single-line TOOL_CALL: {...} or TOOL_OUTPUT: {...}
        if (startsWithTag(trimmed, "TOOL_CALL:") || startsWithTag(trimmed, "TOOL_OUTPUT:"))
        {
            bool isOut = startsWithTag(trimmed, "TOOL_OUTPUT:");
            auto prefixLen = isOut ? "TOOL_OUTPUT:".length : "TOOL_CALL:".length;
            auto payload = trimmed[prefixLen .. $].strip;
            res.events ~= buildExtractedEvent(isOut ? "tool_output" : "tool_call", payload);
            i++;
            continue;
        }

        proseLines ~= lines[i];
        i++;
    }

    res.cleanProse = proseLines.join("\n").strip;
    return res;
}

private bool startsWithTag(string s, string tag) @safe pure nothrow
{
    return s.length >= tag.length && s[0 .. tag.length] == tag;
}

private ExtractedToolEvent buildExtractedEvent(string kind, string raw)
{
    ExtractedToolEvent ev;
    ev.eventKind = kind;
    ev.text = raw;
    try
    {
        auto j = parseJSON(raw);
        if (j.type == JSONType.object)
        {
            if ("tool" in j && j["tool"].type == JSONType.string)
                ev.toolName = j["tool"].str;
            else if ("name" in j && j["name"].type == JSONType.string)
                ev.toolName = j["name"].str;
            else if ("tool_name" in j && j["tool_name"].type == JSONType.string)
                ev.toolName = j["tool_name"].str;

            if ("call_id" in j && j["call_id"].type == JSONType.string)
                ev.toolCallId = j["call_id"].str;
            else if ("id" in j && j["id"].type == JSONType.string)
                ev.toolCallId = j["id"].str;
            else if ("tool_call_id" in j && j["tool_call_id"].type == JSONType.string)
                ev.toolCallId = j["tool_call_id"].str;

            if ("is_error" in j && j["is_error"].type == JSONType.true_)
                ev.isError = true;
            else if ("tool_is_error" in j && j["tool_is_error"].type == JSONType.true_)
                ev.isError = true;
        }
    }
    catch (Exception)
    {
        // Keep raw payload verbatim when not JSON.
    }
    return ev;
}

/// Returns the machine-local pretrained Zstandard dictionary path.
/// Honors `HARNESS_PRETRAINED_ZSTD_DICT` first, then standard per-user app data.
string defaultPretrainedDictPath() @trusted
{
    auto envPath = environment.get("HARNESS_PRETRAINED_ZSTD_DICT", "").strip;
    if (envPath.length)
        return envPath;
    version (Windows)
    {
        auto localApp = environment.get("LOCALAPPDATA", "").strip;
        if (!localApp.length)
            localApp = environment.get("USERPROFILE", "").strip;
        if (!localApp.length)
            return "";
        return buildPath(localApp, "DevCentr", "Harness", "pretrained-tool-dict.zstdict");
    }
    else
    {
        auto xdg = environment.get("XDG_DATA_HOME", "").strip;
        if (xdg.length)
            return buildPath(xdg, "devcentr", "harness", "pretrained-tool-dict.zstdict");
        auto home = environment.get("HOME", "").strip;
        if (!home.length)
            return "";
        return buildPath(home, ".local", "share", "devcentr", "harness", "pretrained-tool-dict.zstdict");
    }
}

/// Manages binary framed tool blobs, immutable zstd dictionaries, retention sweeping,
/// GPU-accelerated LZ4 batch hydration with CPU fallback, and context projection.
struct ToolBlobStore
{
    string root;

    string nodesDir() const @safe pure nothrow { return buildPath(root, "nodes"); }
    string dictsDir() const @safe pure nothrow { return buildPath(root, "dicts"); }
    string activeDictPath() const @safe pure nothrow { return buildPath(root, "tool_dict.zstdict"); }
    string activeDictMetaPath() const @safe pure nothrow { return buildPath(root, "tool_dict.meta.json"); }
    string chatPath(string nodeId) const @safe pure nothrow { return buildPath(nodesDir, nodeId, "chat.jsonl"); }
    string blobPath(string nodeId) const @safe pure nothrow { return buildPath(nodesDir, nodeId, "tool_blobs.bin"); }
    string dictByIdPath(string dictId) const @safe pure nothrow { return buildPath(dictsDir, dictId ~ ".zstdict"); }

    private string[] listNodeIds() const
    {
        string[] ids;
        if (!exists(nodesDir))
            return ids;
        foreach (e; dirEntries(nodesDir, SpanMode.shallow))
            if (e.isDir)
                ids ~= baseName(e.name);
        sort(ids);
        return ids;
    }

    /// Loads the active session zstd dictionary bytes and hex ID if present.
    /// Falls back to the machine-local pretrained dictionary (`defaultPretrainedDictPath()`).
    ubyte[] loadActiveDict(out string dictIdHex, out uint dictIdNum) const
    {
        bool fromPretrained;
        return loadActiveDictImpl(dictIdHex, dictIdNum, fromPretrained);
    }

    private ubyte[] loadActiveDictImpl(out string dictIdHex, out uint dictIdNum, out bool fromPretrained) const
    {
        dictIdHex = "";
        dictIdNum = 0;
        fromPretrained = false;
        string path = exists(activeDictPath) ? activeDictPath : "";
        if (!path.length)
        {
            auto pre = defaultPretrainedDictPath();
            if (pre.length && exists(pre))
            {
                path = pre;
                fromPretrained = true;
            }
        }
        if (!path.length)
            return null;
        auto bytes = cast(ubyte[]) read(path);
        if (!bytes.length)
            return null;
        dictIdNum = zstdDictId(bytes);
        if (dictIdNum != 0)
            dictIdHex = format("%08x", dictIdNum);
        else
            dictIdHex = sha256Hex(bytes)[0 .. 8];
        return bytes;
    }

    /// Snapshots a dictionary into `$CHAT_ROOT/dicts/{dictId}.zstdict` so the chat root stays portable.
    private void ensureDictSnapshot(string dictIdHex, const(ubyte)[] dictBytes) const
    {
        if (!dictIdHex.length || !dictBytes.length)
            return;
        auto p = dictByIdPath(dictIdHex);
        if (!exists(p))
        {
            mkdirRecurse(dictsDir);
            auto tmp = p ~ ".tmp";
            write(tmp, dictBytes);
            rename(tmp, p);
        }
    }

    /// Loads an immutable zstd dictionary by `dictId` (checking local snapshots, active dict, then pretrained).
    ubyte[] loadDictById(string dictId) const
    {
        if (!dictId.length)
            return null;
        auto p = dictByIdPath(dictId);
        if (exists(p))
            return cast(ubyte[]) read(p);
        string activeHex;
        uint activeNum;
        auto active = loadActiveDict(activeHex, activeNum);
        if (active.length && activeHex == dictId)
            return active;
        auto pre = defaultPretrainedDictPath();
        if (pre.length && exists(pre))
        {
            auto bytes = cast(ubyte[]) read(pre);
            if (bytes.length)
            {
                uint did = zstdDictId(bytes);
                string hex = did != 0 ? format("%08x", did) : sha256Hex(bytes)[0 .. 8];
                if (hex == dictId)
                    return bytes;
            }
        }
        return null;
    }

    /// Appends one tool-call or tool-output payload to `nodes/{nodeId}/tool_blobs.bin`.
    void appendBlob(string nodeId, bool isOutput, string rawText,
        const ref ToolCompressionPolicy policy, out ToolBlobRef ref_)
    {
        validatePolicy(policy);
        auto rawBytes = cast(const(ubyte)[]) rawText;
        auto shaHex = sha256Hex(rawBytes);
        auto bp = blobPath(nodeId);
        mkdirRecurse(dirName(bp));

        ubyte codecByte = CODEC_RAW;
        string codecStr = "raw";
        const(ubyte)[] payload = rawBytes;
        string dictIdHex;
        uint dictIdNum = 0;

        if (rawBytes.length >= policy.minCompressBytes)
        {
            if (policy.codec == "lz4")
            {
                auto comp = lz4Compress(rawBytes, policy.compressionLevel);
                if (comp.length < rawBytes.length)
                {
                    codecByte = CODEC_LZ4;
                    codecStr = "lz4";
                    payload = comp;
                }
            }
            else
            {
                ubyte[] dict;
                bool fromPretrained;
                if (policy.useDictionary)
                    dict = loadActiveDictImpl(dictIdHex, dictIdNum, fromPretrained);

                auto comp = zstdCompress(rawBytes, policy.compressionLevel, dict);
                if (comp.length < rawBytes.length)
                {
                    if (dict.length)
                    {
                        if (fromPretrained)
                            ensureDictSnapshot(dictIdHex, dict);
                        codecByte = CODEC_ZSTD_DICT;
                        codecStr = "zstd+dict";
                    }
                    else
                    {
                        codecByte = CODEC_ZSTD;
                        codecStr = "zstd";
                        dictIdHex = "";
                        dictIdNum = 0;
                    }
                    payload = comp;
                }
                else
                {
                    dictIdHex = "";
                    dictIdNum = 0;
                }
            }
        }

        ubyte[HTB_HEADER_SIZE] hdr;
        hdr[0 .. 4] = cast(const(ubyte)[4]) HTB_MAGIC[];
        hdr[4] = codecByte;
        hdr[5] = isOutput ? FLAG_TOOL_OUTPUT : FLAG_TOOL_CALL;
        putU16LE(hdr[], 6, 0);
        putU32LE(hdr[], 8, cast(uint) rawBytes.length);
        putU32LE(hdr[], 12, cast(uint) payload.length);
        putU32LE(hdr[], 16, dictIdNum);

        ulong offset = exists(bp) ? getSize(bp) : 0;
        {
            auto f = File(bp, "ab");
            f.rawWrite(hdr[]);
            if (payload.length)
                f.rawWrite(payload);
            f.flush();
            f.close();
        }

        ref_.blobId = makeBlobId(shaHex, offset, cast(uint) payload.length);
        ref_.codec = codecStr;
        ref_.offset = offset;
        ref_.compressedBytes = cast(uint) payload.length;
        ref_.rawBytes = cast(uint) rawBytes.length;
        ref_.sha256 = shaHex;
        ref_.dictId = dictIdHex;
        ref_.compressedAt = nowUtcIso();
    }

    private struct RawFrame
    {
        FrameHeader hdr;
        ubyte[] payload;
    }

    private RawFrame readFrameAt(string nodeId, ulong offset) const
    {
        auto bp = blobPath(nodeId);
        if (!exists(bp))
            throw new ToolBlobError("Missing tool_blobs.bin for node: " ~ nodeId);

        auto f = File(bp, "rb");
        scope (exit) f.close();
        f.seek(cast(long) offset);

        ubyte[HTB_HEADER_SIZE] hdr;
        auto got = f.rawRead(hdr[]);
        if (got.length != HTB_HEADER_SIZE)
            throw new ToolBlobError("Truncated HTB1 frame header");
        if (cast(char[4]) hdr[0 .. 4] != HTB_MAGIC)
            throw new ToolBlobError("Invalid HTB1 frame magic");

        RawFrame rf;
        rf.hdr.codec = hdr[4];
        rf.hdr.flags = hdr[5];
        rf.hdr.reserved = getU16LE(hdr[], 6);
        rf.hdr.rawLen = getU32LE(hdr[], 8);
        rf.hdr.payloadLen = getU32LE(hdr[], 12);
        rf.hdr.dictId = getU32LE(hdr[], 16);

        if (rf.hdr.payloadLen > 0)
        {
            rf.payload = new ubyte[rf.hdr.payloadLen];
            auto pg = f.rawRead(rf.payload);
            if (pg.length != rf.hdr.payloadLen)
                throw new ToolBlobError("Truncated HTB1 frame payload");
        }
        return rf;
    }

    /// Reads and decompresses a single blob with GPU→CPU fallback and SHA-256 verification.
    BlobReadResult readBlobDetailed(string nodeId, const ref ToolBlobRef ref_, const ref ToolCompressionPolicy policy) const
    {
        auto results = readBlobsBatch(nodeId, (&ref_)[0 .. 1], policy);
        return results[0];
    }

    /// Reads and returns just the UTF-8 payload string for one blob using the chat's policy.
    string readBlob(string nodeId, const ref ToolBlobRef ref_) const
    {
        auto policy = loadPolicy(root);
        return readBlobDetailed(nodeId, ref_, policy).text;
    }

    /// Batch-reads and decompresses multiple blobs, dispatching a single parallel OpenCL GPU
    /// kernel for LZ4 blobs when enabled and automatically falling back to CPU on any error or mismatch.
    BlobReadResult[] readBlobsBatch(string nodeId, const(ToolBlobRef)[] refs, const ref ToolCompressionPolicy policy) const
    {
        auto results = new BlobReadResult[refs.length];
        if (!refs.length)
            return results;

        auto frames = new RawFrame[refs.length];
        size_t[] lz4Indices;
        ulong lz4TotalRaw = 0;

        foreach (i, ref r; refs)
        {
            frames[i] = readFrameAt(nodeId, r.offset);
            if (frames[i].hdr.codec == CODEC_LZ4)
            {
                lz4Indices ~= i;
                lz4TotalRaw += frames[i].hdr.rawLen;
            }
        }

        // Decide whether to attempt GPU batch decompression for LZ4 frames.
        auto gpuMode = policy.gpuDecompress.strip.toLower;
        bool wantGpu = (gpuMode == "always") ||
            (gpuMode == "auto" && (lz4Indices.length >= policy.gpuMinBatchItems || lz4TotalRaw >= policy.gpuMinBatchBytes));

        string batchGpuErr;
        bool gpuTried = false;
        bool gpuBatchOk = false;
        ubyte[][] gpuOuts;

        if (lz4Indices.length > 0 && wantGpu)
        {
            gpuTried = true;
            if (gpuCanDecompress("lz4"))
            {
                auto batchIn = new const(ubyte)[][lz4Indices.length];
                auto batchSizes = new size_t[lz4Indices.length];
                foreach (k, idx; lz4Indices)
                {
                    batchIn[k] = frames[idx].payload;
                    batchSizes[k] = frames[idx].hdr.rawLen;
                }
                gpuBatchOk = gpuDecompressLz4Batch(batchIn, batchSizes, gpuOuts, batchGpuErr);
            }
            else
            {
                auto gi = gpuDecompInfo();
                batchGpuErr = gi.initError.length ? gi.initError : "OpenCL GPU backend unavailable";
            }
        }

        // Map lz4 index -> slot inside gpuOuts
        size_t[size_t] lz4Slot;
        foreach (k, idx; lz4Indices)
            lz4Slot[idx] = k;

        foreach (i, ref r; refs)
        {
            auto rf = frames[i];
            BlobReadResult br;
            ubyte[] decoded;

            switch (rf.hdr.codec)
            {
            case CODEC_RAW:
                decoded = rf.payload;
                br.decompressedBy = "raw";
                break;

            case CODEC_LZ4:
                if (gpuBatchOk)
                {
                    auto slot = lz4Slot[i];
                    auto candidate = gpuOuts[slot];
                    if (verifySha(candidate, r.sha256))
                    {
                        decoded = candidate;
                        br.decompressedBy = "gpu:opencl";
                    }
                    else
                    {
                        // Integrity mismatch from GPU -> seamless CPU fallback.
                        decoded = lz4DecompressSafe(rf.payload, rf.hdr.rawLen);
                        if (!verifySha(decoded, r.sha256))
                            throw new ToolBlobError("SHA-256 verification failed for blob " ~ r.blobId);
                        br.decompressedBy = "cpu:lz4_decompress_safe";
                        br.gpuFallback = true;
                        br.fallbackReason = "GPU output SHA-256 mismatch; recovered on CPU";
                    }
                }
                else
                {
                    decoded = lz4DecompressSafe(rf.payload, rf.hdr.rawLen);
                    if (!verifySha(decoded, r.sha256))
                        throw new ToolBlobError("SHA-256 verification failed for blob " ~ r.blobId);
                    br.decompressedBy = "cpu:lz4_decompress_safe";
                    if (gpuTried)
                    {
                        br.gpuFallback = true;
                        br.fallbackReason = batchGpuErr.length ? batchGpuErr : "GPU decompression unavailable";
                    }
                }
                break;

            case CODEC_ZSTD:
                decoded = zstdDecompress(rf.payload, null, rf.hdr.rawLen);
                if (!verifySha(decoded, r.sha256))
                    throw new ToolBlobError("SHA-256 verification failed for blob " ~ r.blobId);
                br.decompressedBy = "cpu:zstd";
                if (gpuMode == "always")
                {
                    br.gpuFallback = true;
                    br.fallbackReason = "codec zstd not supported by opencl backend";
                }
                break;

            case CODEC_ZSTD_DICT:
                {
                    string did = r.dictId.length ? r.dictId : (rf.hdr.dictId ? format("%08x", rf.hdr.dictId) : "");
                    auto dict = loadDictById(did);
                    if (!dict.length)
                        throw new ToolBlobError("Missing zstd dictionary for dict_id=" ~ did);
                    decoded = zstdDecompress(rf.payload, dict, rf.hdr.rawLen);
                    if (!verifySha(decoded, r.sha256))
                        throw new ToolBlobError("SHA-256 verification failed for blob " ~ r.blobId);
                    br.decompressedBy = "cpu:zstd";
                    if (gpuMode == "always")
                    {
                        br.gpuFallback = true;
                        br.fallbackReason = "codec zstd+dict not supported by opencl backend";
                    }
                }
                break;

            default:
                throw new ToolBlobError(format("Unknown HTB1 codec byte: %s", rf.hdr.codec));
            }

            if (rf.hdr.codec == CODEC_RAW && !verifySha(decoded, r.sha256))
                throw new ToolBlobError("SHA-256 verification failed for raw blob " ~ r.blobId);

            br.text = cast(string) decoded;
            results[i] = br;
        }

        return results;
    }

    private static bool verifySha(const(ubyte)[] data, string expectedHex)
    {
        if (!expectedHex.length)
            return true;
        return sha256Hex(data) == expectedHex.toLower;
    }

    /// Hydrates any `tool_blob` entries in `lines` in place using batch GPU→CPU decompression.
    JSONValue[] hydrateChatLines(string nodeId, JSONValue[] lines, const ref ToolCompressionPolicy policy) const
    {
        ToolBlobRef[] refs;
        size_t[] indices;
        foreach (i, ref rec; lines)
        {
            if (rec.type == JSONType.object && "tool_blob" in rec && rec["tool_blob"].type == JSONType.object)
            {
                auto tb = ToolBlobRef.fromJson(rec["tool_blob"]);
                if (tb.present)
                {
                    refs ~= tb;
                    indices ~= i;
                }
            }
        }
        if (!refs.length)
            return lines;

        auto decoded = readBlobsBatch(nodeId, refs, policy);
        foreach (k, idx; indices)
        {
            lines[idx]["text"] = JSONValue(decoded[k].text);
            lines[idx]["tool_blob_expanded"] = JSONValue(true);
            lines[idx]["decompressed_by"] = JSONValue(decoded[k].decompressedBy);
            if (decoded[k].gpuFallback)
            {
                lines[idx]["gpu_fallback"] = JSONValue(true);
                if (decoded[k].fallbackReason.length)
                    lines[idx]["gpu_fallback_reason"] = JSONValue(decoded[k].fallbackReason);
            }
        }
        return lines;
    }

    /// Finds a tool blob by ID in `nodes/{nodeId}/chat.jsonl` and decompresses it.
    bool getBlobById(string nodeId, string blobId, const ref ToolCompressionPolicy policy,
        out JSONValue recordOut, out BlobReadResult readOut) const
    {
        auto cp = chatPath(nodeId);
        if (!exists(cp))
            return false;
        foreach (rawLine; readText(cp).splitLines())
        {
            auto t = rawLine.strip;
            if (!t.length)
                continue;
            auto rec = parseJSON(t);
            if (rec.type != JSONType.object || "tool_blob" !in rec || rec["tool_blob"].type != JSONType.object)
                continue;
            auto tb = ToolBlobRef.fromJson(rec["tool_blob"]);
            if (tb.blobId == blobId)
            {
                recordOut = rec;
                readOut = readBlobDetailed(nodeId, tb, policy);
                return true;
            }
        }
        return false;
    }

    /// Trains an immutable session-scoped Zstandard dictionary from tool events across all nodes.
    JSONValue trainSessionDictionary(size_t dictSize = 32_768)
    {
        JSONValue o = JSONValue.emptyObject;
        auto policy = loadPolicy(root);
        const(ubyte[])[] samples;
        size_t totalBytes = 0;

        foreach (nodeId; listNodeIds())
        {
            auto cp = chatPath(nodeId);
            if (!exists(cp))
                continue;
            foreach (rawLine; readText(cp).splitLines())
            {
                auto t = rawLine.strip;
                if (!t.length)
                    continue;
                auto rec = parseJSON(t);
                if (rec.type != JSONType.object || "event_kind" !in rec)
                    continue;
                auto kind = rec["event_kind"].str;
                if (kind != "tool_call" && kind != "tool_output")
                    continue;

                string txt;
                if ("tool_blob" in rec && rec["tool_blob"].type == JSONType.object)
                {
                    auto tb = ToolBlobRef.fromJson(rec["tool_blob"]);
                    if (tb.present)
                    {
                        try
                            txt = readBlobDetailed(nodeId, tb, policy).text;
                        catch (Exception)
                            txt = "";
                    }
                }
                else if ("text" in rec && rec["text"].type == JSONType.string)
                {
                    txt = rec["text"].str;
                }

                if (txt.length >= 32)
                {
                    samples ~= cast(const(ubyte)[]) txt;
                    totalBytes += txt.length;
                }
            }
        }

        if (samples.length < 2 || totalBytes < 512)
        {
            o["trained"] = JSONValue(false);
            o["reason"] = JSONValue("insufficient tool samples for dictionary training");
            o["sampleCount"] = JSONValue(cast(long) samples.length);
            o["sampleBytes"] = JSONValue(cast(long) totalBytes);
            return o;
        }

        auto dict = zstdTrainDict(samples, dictSize);
        if (!dict.length)
        {
            o["trained"] = JSONValue(false);
            o["reason"] = JSONValue("zstd dictionary trainer returned empty dictionary (small or low-diversity corpus)");
            o["sampleCount"] = JSONValue(cast(long) samples.length);
            o["sampleBytes"] = JSONValue(cast(long) totalBytes);
            return o;
        }

        uint didNum = zstdDictId(dict);
        string didHex = didNum != 0 ? format("%08x", didNum) : sha256Hex(dict)[0 .. 8];

        mkdirRecurse(dictsDir);
        auto immutablePath = dictByIdPath(didHex);
        if (!exists(immutablePath))
            write(immutablePath, dict);
        // Keep active pointer updated atomically.
        auto tmpActive = activeDictPath ~ ".tmp";
        write(tmpActive, dict);
        rename(tmpActive, activeDictPath);

        JSONValue meta = JSONValue.emptyObject;
        meta["dictId"] = JSONValue(didHex);
        meta["dictBytes"] = JSONValue(cast(long) dict.length);
        meta["sampleCount"] = JSONValue(cast(long) samples.length);
        meta["sampleBytes"] = JSONValue(cast(long) totalBytes);
        meta["trainedAt"] = JSONValue(nowUtcIso());
        atomicWriteText(activeDictMetaPath, meta.toPrettyString() ~ "\n");

        o["trained"] = JSONValue(true);
        foreach (string k, v; meta.object)
            o[k] = v;
        o["path"] = JSONValue(immutablePath);
        return o;
    }

    /// Compacts expired tool calls/outputs in one node using `policy`.
    CompactionReport compactNode(string nodeId, const ref ToolCompressionPolicy policy, bool force = false)
    {
        validatePolicy(policy);
        CompactionReport report;
        report.nodesScanned = [nodeId];
        report.codec = policy.codec;
        report.compressionLevel = policy.compressionLevel;

        auto cp = chatPath(nodeId);
        if (!exists(cp))
            return report;

        auto rawLines = readText(cp).splitLines();
        auto outLines = appender!(string[])();
        bool changed = false;
        auto now = Clock.currTime(UTC());
        auto cutoff = dur!"hours"(policy.retentionHours);

        string activeDictHex;
        uint activeDictNum;
        if (policy.codec == "zstd" && policy.useDictionary)
        {
            loadActiveDict(activeDictHex, activeDictNum);
            report.dictId = activeDictHex;
        }

        foreach (rawLine; rawLines)
        {
            auto t = rawLine.strip;
            if (!t.length)
                continue;

            JSONValue rec;
            try
                rec = parseJSON(t);
            catch (Exception)
            {
                outLines.put(rawLine);
                continue;
            }

            if (rec.type != JSONType.object || "event_kind" !in rec || rec["event_kind"].type != JSONType.string)
            {
                outLines.put(rawLine);
                continue;
            }

            auto kind = rec["event_kind"].str;
            if (kind != "tool_call" && kind != "tool_output")
            {
                // Messages (summaries/findings/prose) and edits remain 100% uncompressed.
                outLines.put(rawLine);
                continue;
            }

            if ("tool_blob" in rec && rec["tool_blob"].type == JSONType.object)
            {
                report.skippedAlreadyCompressed++;
                outLines.put(rawLine);
                continue;
            }

            if (!force && policy.retentionHours > 0)
            {
                if ("at" !in rec || rec["at"].type != JSONType.string)
                {
                    report.skippedHot++;
                    outLines.put(rawLine);
                    continue;
                }
                auto lineAt = parseIsoTimestamp(rec["at"].str);
                if (lineAt == SysTime.init || (now - lineAt) < cutoff)
                {
                    report.skippedHot++;
                    outLines.put(rawLine);
                    continue;
                }
            }

            string text = ("text" in rec && rec["text"].type == JSONType.string) ? rec["text"].str : "";
            if (text.length < policy.minCompressBytes)
            {
                report.skippedSmall++;
                outLines.put(rawLine);
                continue;
            }

            ToolBlobRef tb;
            appendBlob(nodeId, kind == "tool_output", text, policy, tb);
            if (tb.codec == "raw" || tb.compressedBytes >= tb.rawBytes)
            {
                report.skippedIncompressible++;
                outLines.put(rawLine);
                continue;
            }

            rec["text"] = JSONValue("");
            rec["tool_blob"] = tb.toJson();
            changed = true;

            if (kind == "tool_output")
                report.toolOutputsCompressed++;
            else
                report.toolCallsCompressed++;
            report.rawBytesProcessed += tb.rawBytes;
            report.compressedBytesWritten += tb.compressedBytes;
            if (tb.dictId.length)
                report.dictId = tb.dictId;

            outLines.put(rec.toString());
        }

        if (changed)
            atomicWriteText(cp, outLines.data.join("\n") ~ "\n");

        return report;
    }

    /// Sweeps all nodes in the chat store, optionally auto-training a session zstd dictionary first.
    CompactionReport compactAll(const ref ToolCompressionPolicy policy, bool force = false, bool trainDict = false)
    {
        validatePolicy(policy);
        CompactionReport total;
        total.codec = policy.codec;
        total.compressionLevel = policy.compressionLevel;

        bool shouldTryAutoDict = false;
        if (policy.codec == "zstd" && policy.useDictionary)
        {
            string activeHex;
            uint activeNum;
            auto existing = loadActiveDict(activeHex, activeNum);
            if (trainDict)
            {
                auto tr = trainSessionDictionary(policy.dictSizeBytes);
                if ("trained" in tr && tr["trained"].type == JSONType.true_)
                {
                    total.dictTrained = true;
                    total.dictId = tr["dictId"].str;
                }
            }
            else if (!existing.length)
            {
                shouldTryAutoDict = true;
            }
            else
            {
                total.dictId = activeHex;
            }
        }

        auto ids = listNodeIds();
        if (shouldTryAutoDict)
        {
            // Auto-train only when >= 8 tool samples totaling >= 4096 bytes exist.
            size_t sampleCount = 0;
            size_t sampleBytes = 0;
            foreach (nid; ids)
            {
                auto cp = chatPath(nid);
                if (!exists(cp))
                    continue;
                foreach (rawLine; readText(cp).splitLines())
                {
                    auto t = rawLine.strip;
                    if (!t.length)
                        continue;
                    try
                    {
                        auto rec = parseJSON(t);
                        if (rec.type == JSONType.object && "event_kind" in rec)
                        {
                            auto k = rec["event_kind"].str;
                            if ((k == "tool_call" || k == "tool_output") && "text" in rec && rec["text"].type == JSONType.string)
                            {
                                sampleCount++;
                                sampleBytes += rec["text"].str.length;
                            }
                        }
                    }
                    catch (Exception)
                    {
                    }
                }
            }
            if (sampleCount >= 8 && sampleBytes >= 4_096)
            {
                auto tr = trainSessionDictionary(policy.dictSizeBytes);
                if ("trained" in tr && tr["trained"].type == JSONType.true_)
                {
                    total.dictTrained = true;
                    total.dictId = tr["dictId"].str;
                }
            }
        }

        foreach (nid; ids)
        {
            auto sub = compactNode(nid, policy, force);
            total.nodesScanned ~= nid;
            total.toolCallsCompressed += sub.toolCallsCompressed;
            total.toolOutputsCompressed += sub.toolOutputsCompressed;
            total.skippedHot += sub.skippedHot;
            total.skippedSmall += sub.skippedSmall;
            total.skippedAlreadyCompressed += sub.skippedAlreadyCompressed;
            total.skippedIncompressible += sub.skippedIncompressible;
            total.rawBytesProcessed += sub.rawBytesProcessed;
            total.compressedBytesWritten += sub.compressedBytesWritten;
            if (!total.dictId.length && sub.dictId.length)
                total.dictId = sub.dictId;
        }
        return total;
    }

    /// Computes storage metrics across one node or the entire chat store.
    JSONValue storageStats(string onlyNodeId = "") const
    {
        auto policy = loadPolicy(root);
        size_t hotCalls, hotOutputs, coldCalls, coldOutputs;
        size_t messageCount, editCount;
        ulong hotRawBytes, coldRawBytes, coldCompressedBytes;
        size_t byZstd, byZstdDict, byLz4, byRaw;

        string[] ids = onlyNodeId.length ? [onlyNodeId] : listNodeIds();
        foreach (nid; ids)
        {
            auto cp = chatPath(nid);
            if (!exists(cp))
                continue;
            foreach (rawLine; readText(cp).splitLines())
            {
                auto t = rawLine.strip;
                if (!t.length)
                    continue;
                JSONValue rec;
                try
                    rec = parseJSON(t);
                catch (Exception)
                    continue;
                if (rec.type != JSONType.object)
                    continue;
                string kind = ("event_kind" in rec && rec["event_kind"].type == JSONType.string) ? rec["event_kind"].str : "message";
                if (kind == "edit")
                {
                    editCount++;
                    continue;
                }
                if (kind != "tool_call" && kind != "tool_output")
                {
                    messageCount++;
                    continue;
                }

                if ("tool_blob" in rec && rec["tool_blob"].type == JSONType.object)
                {
                    auto tb = ToolBlobRef.fromJson(rec["tool_blob"]);
                    if (kind == "tool_output") coldOutputs++; else coldCalls++;
                    coldRawBytes += tb.rawBytes;
                    coldCompressedBytes += tb.compressedBytes;
                    if (tb.codec == "zstd+dict") byZstdDict++;
                    else if (tb.codec == "zstd") byZstd++;
                    else if (tb.codec == "lz4") byLz4++;
                    else byRaw++;
                }
                else
                {
                    string txt = ("text" in rec && rec["text"].type == JSONType.string) ? rec["text"].str : "";
                    if (kind == "tool_output") hotOutputs++; else hotCalls++;
                    hotRawBytes += txt.length;
                }
            }
        }

        string activeDictHex;
        uint activeDictNum;
        bool fromPretrained;
        auto activeDict = loadActiveDictImpl(activeDictHex, activeDictNum, fromPretrained);
        JSONValue dictInfo = JSONValue.emptyObject;
        dictInfo["present"] = JSONValue(activeDict.length > 0);
        if (activeDict.length > 0)
        {
            dictInfo["dictId"] = JSONValue(activeDictHex);
            dictInfo["bytes"] = JSONValue(cast(long) activeDict.length);
            dictInfo["source"] = JSONValue(fromPretrained ? "pretrained" : "session");
        }
        auto prePath = defaultPretrainedDictPath();
        if (prePath.length)
            dictInfo["pretrainedPath"] = JSONValue(prePath);

        JSONValue backends = JSONValue.emptyObject;
        backends["zstd"] = zstdBackendInfo().toJson();
        backends["lz4"] = lz4BackendInfo().toJson();
        backends["gpu"] = gpuDecompInfo().toJson();

        JSONValue byCodec = JSONValue.emptyObject;
        byCodec["zstd"] = JSONValue(cast(long) byZstd);
        byCodec["zstd+dict"] = JSONValue(cast(long) byZstdDict);
        byCodec["lz4"] = JSONValue(cast(long) byLz4);
        byCodec["raw"] = JSONValue(cast(long) byRaw);

        long savedBytes = coldRawBytes > coldCompressedBytes ? cast(long)(coldRawBytes - coldCompressedBytes) : 0;
        double ratio = coldCompressedBytes > 0 ? cast(double) coldRawBytes / cast(double) coldCompressedBytes : 1.0;
        double savedPct = coldRawBytes > 0 ? (cast(double) savedBytes / cast(double) coldRawBytes) * 100.0 : 0.0;

        JSONValue o = JSONValue.emptyObject;
        o["policy"] = policy.toJson();
        o["catalog"] = codecCatalogJson();
        o["backends"] = backends;
        o["dictionary"] = dictInfo;
        o["messageCount"] = JSONValue(cast(long) messageCount);
        o["editCount"] = JSONValue(cast(long) editCount);
        o["hotToolCalls"] = JSONValue(cast(long) hotCalls);
        o["hotToolOutputs"] = JSONValue(cast(long) hotOutputs);
        o["coldToolCalls"] = JSONValue(cast(long) coldCalls);
        o["coldToolOutputs"] = JSONValue(cast(long) coldOutputs);
        o["hotRawBytes"] = JSONValue(cast(long) hotRawBytes);
        o["coldRawBytes"] = JSONValue(cast(long) coldRawBytes);
        o["coldCompressedBytes"] = JSONValue(cast(long) coldCompressedBytes);
        o["savedBytes"] = JSONValue(savedBytes);
        o["savedPercent"] = JSONValue(savedPct);
        o["compressionRatio"] = JSONValue(ratio);
        o["blobsByCodec"] = byCodec;
        return o;
    }

    /// Builds an intelligent LLM follow-up context: preserves messages/summaries verbatim,
    /// keeps the most recent `keepRecentToolPairs` tool exchanges intact (hydrating via
    /// GPU→CPU batching), caps runaway recent outputs, and strips older tool outputs into
    /// reversible stubs without decompressing cold blobs.
    ContextProjection buildModelContext(string nodeId, const ref ContextPolicy ctxPolicy) const
    {
        ContextProjection proj;
        auto cp = chatPath(nodeId);
        if (!exists(cp))
            return proj;

        auto storePolicy = loadPolicy(root);
        JSONValue[] all;
        foreach (rawLine; readText(cp).splitLines())
        {
            auto t = rawLine.strip;
            if (!t.length)
                continue;
            try
                all ~= parseJSON(t);
            catch (Exception)
                continue;
        }
        proj.totalLines = all.length;

        // Collect indices of all tool events to determine the recent window boundary.
        size_t[] toolCallIndices;
        size_t[] toolIndices;
        foreach (i, ref rec; all)
        {
            if (rec.type != JSONType.object || "event_kind" !in rec || rec["event_kind"].type != JSONType.string)
                continue;
            auto k = rec["event_kind"].str;
            if (k == "tool_call")
            {
                toolCallIndices ~= i;
                toolIndices ~= i;
            }
            else if (k == "tool_output")
            {
                toolIndices ~= i;
            }
        }

        size_t recentCutoffIdx = size_t.max;
        if (ctxPolicy.keepRecentToolPairs == 0)
        {
            recentCutoffIdx = all.length;
        }
        else if (toolCallIndices.length > ctxPolicy.keepRecentToolPairs)
        {
            recentCutoffIdx = toolCallIndices[$ - ctxPolicy.keepRecentToolPairs];
        }
        else if (toolCallIndices.length > 0)
        {
            recentCutoffIdx = toolCallIndices[0];
        }
        else if (toolIndices.length > ctxPolicy.keepRecentToolPairs)
        {
            recentCutoffIdx = toolIndices[$ - ctxPolicy.keepRecentToolPairs];
        }
        else
        {
            recentCutoffIdx = 0;
        }

        // Gather ONLY the cold blobs inside the recent window so older outputs stay compressed on disk.
        ToolBlobRef[] recentRefs;
        size_t[] recentRefLineIndices;
        size_t[size_t] lineToRecentSlot;
        foreach (i, ref rec; all)
        {
            if (i < recentCutoffIdx)
                continue;
            if (rec.type != JSONType.object || "event_kind" !in rec || rec["event_kind"].type != JSONType.string)
                continue;
            auto k = rec["event_kind"].str;
            if (k != "tool_call" && k != "tool_output")
                continue;
            if ("tool_blob" in rec && rec["tool_blob"].type == JSONType.object)
            {
                auto tb = ToolBlobRef.fromJson(rec["tool_blob"]);
                if (tb.present)
                {
                    lineToRecentSlot[i] = recentRefs.length;
                    recentRefs ~= tb;
                    recentRefLineIndices ~= i;
                }
            }
        }

        BlobReadResult[] hydratedRecent;
        if (recentRefs.length > 0)
        {
            hydratedRecent = readBlobsBatch(nodeId, recentRefs, storePolicy);
            foreach (ref br; hydratedRecent)
            {
                if (br.decompressedBy == "gpu:opencl")
                    proj.gpuDecompressedCount++;
                else if (br.gpuFallback)
                    proj.cpuFallbackCount++;
            }
        }

        foreach (i, ref rec; all)
        {
            size_t lineNo = i + 1;
            string kind = (rec.type == JSONType.object && "event_kind" in rec && rec["event_kind"].type == JSONType.string)
                ? rec["event_kind"].str : "message";

            if (kind != "tool_call" && kind != "tool_output")
            {
                proj.messages ~= rec;
                continue;
            }

            string toolName = ("tool_name" in rec && rec["tool_name"].type == JSONType.string) ? rec["tool_name"].str : "unknown";
            string callId = ("tool_call_id" in rec && rec["tool_call_id"].type == JSONType.string) ? rec["tool_call_id"].str : "";
            string summary = ("summary" in rec && rec["summary"].type == JSONType.string) ? rec["summary"].str : "";
            bool isCompressed = ("tool_blob" in rec && rec["tool_blob"].type == JSONType.object);
            ToolBlobRef tb = isCompressed ? ToolBlobRef.fromJson(rec["tool_blob"]) : ToolBlobRef.init;
            string refLabel = tb.present ? tb.blobId : format("line:%s", lineNo);
            size_t rawLen = tb.present ? tb.rawBytes
                : (("text" in rec && rec["text"].type == JSONType.string) ? rec["text"].str.length : 0);
            proj.rawToolBytes += rawLen;

            JSONValue copy = JSONValue.emptyObject;
            foreach (string k, v; rec.object)
                copy[k] = v;

            bool isRecent = (i >= recentCutoffIdx);
            if (!isRecent && kind == "tool_output" && ctxPolicy.stripOlderToolOutputs)
            {
                string stub = format("[tool_output stripped: tool=%s call=%s bytes=%s ref=%s", toolName, callId, rawLen, refLabel);
                if (summary.length)
                    stub ~= " summary=" ~ summary;
                stub ~= " — retrieve via harness tool-blobs get]";
                copy["text"] = JSONValue(stub);
                copy["context_stripped"] = JSONValue(true);
                proj.strippedOutputs++;
                proj.projectedToolBytes += stub.length;
                proj.messages ~= copy;
                continue;
            }

            if (!isRecent && kind == "tool_call" && (ctxPolicy.stripOlderToolInputs || rawLen > ctxPolicy.maxOlderToolInputBytes))
            {
                string stub = format("[tool_call compacted: tool=%s call=%s bytes=%s ref=%s", toolName, callId, rawLen, refLabel);
                if (summary.length)
                    stub ~= " summary=" ~ summary;
                stub ~= " — retrieve via harness tool-blobs get]";
                copy["text"] = JSONValue(stub);
                copy["context_stripped"] = JSONValue(true);
                proj.strippedInputs++;
                proj.projectedToolBytes += stub.length;
                proj.messages ~= copy;
                continue;
            }

            // Recent event (or retained older tool_call): resolve text from batch if compressed.
            string fullText;
            if (auto slotPtr = (i in lineToRecentSlot))
            {
                fullText = hydratedRecent[*slotPtr].text;
                copy["decompressed_by"] = JSONValue(hydratedRecent[*slotPtr].decompressedBy);
            }
            else if (isCompressed)
            {
                auto br = readBlobDetailed(nodeId, tb, storePolicy);
                fullText = br.text;
                copy["decompressed_by"] = JSONValue(br.decompressedBy);
                if (br.decompressedBy == "gpu:opencl")
                    proj.gpuDecompressedCount++;
                else if (br.gpuFallback)
                    proj.cpuFallbackCount++;
            }
            else if ("text" in rec && rec["text"].type == JSONType.string)
            {
                fullText = rec["text"].str;
            }

            if (kind == "tool_output" && ctxPolicy.maxInlineToolOutputBytes > 0 && fullText.length > ctxPolicy.maxInlineToolOutputBytes)
            {
                auto head = fullText[0 .. ctxPolicy.maxInlineToolOutputBytes];
                string truncated = format("%s\n...[truncated %s of %s bytes; ref=%s — retrieve via harness tool-blobs get]",
                    head, fullText.length - ctxPolicy.maxInlineToolOutputBytes, fullText.length, refLabel);
                copy["text"] = JSONValue(truncated);
                copy["context_truncated"] = JSONValue(true);
                proj.truncatedRecentOutputs++;
                proj.projectedToolBytes += truncated.length;
            }
            else
            {
                copy["text"] = JSONValue(fullText);
                proj.projectedToolBytes += fullText.length;
            }
            proj.keptToolEvents++;
            proj.messages ~= copy;
        }

        long byteDelta = proj.rawToolBytes > proj.projectedToolBytes
            ? cast(long)(proj.rawToolBytes - proj.projectedToolBytes) : 0;
        proj.estimatedTokensSaved = cast(size_t)(byteDelta / 4);
        return proj;
    }
}
