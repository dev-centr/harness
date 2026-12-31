module harness.zstd;

import core.sync.mutex : Mutex;
import std.algorithm : max;
import std.conv : to;
import std.file : exists, thisExePath;
import std.format : format;
import std.json : JSONValue;
import std.path : buildPath, dirName;
import std.process : Config, environment, pipeProcess, Redirect, wait;
import std.string : fromStringz, strip, toStringz;

/// Standard Zstandard frame magic bytes (little-endian 0xFD2FB528).
enum immutable(ubyte[4]) ZSTD_MAGIC = [0x28, 0xB5, 0x2F, 0xFD];
enum ulong ZSTD_CONTENTSIZE_UNKNOWN = ulong.max;
enum ulong ZSTD_CONTENTSIZE_ERROR = ulong.max - 1;

/// Error raised by Zstandard compression, decompression, or dictionary operations.
class ZstdError : Exception
{
    this(string message, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
    {
        super(message, file, line);
    }
}

/// Runtime descriptor for the active Zstandard backend.
struct ZstdBackendInfo
{
    bool available;
    string backend;      // "libzstd", "cli", or "none"
    string version_;
    string libraryPath;
    bool dictSupported;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["available"] = JSONValue(available);
        o["backend"] = JSONValue(backend);
        o["version"] = JSONValue(version_);
        if (libraryPath.length)
            o["libraryPath"] = JSONValue(libraryPath);
        o["dictSupported"] = JSONValue(dictSupported);
        return o;
    }
}

/// Returns true if `data` starts with the standard Zstandard frame magic bytes.
bool isZstdFrame(const(ubyte)[] data) @safe pure nothrow
{
    return data.length >= 4 &&
        data[0] == ZSTD_MAGIC[0] &&
        data[1] == ZSTD_MAGIC[1] &&
        data[2] == ZSTD_MAGIC[2] &&
        data[3] == ZSTD_MAGIC[3];
}

private extern (C) @nogc nothrow
{
    alias FnVersionNumber = uint function();
    alias FnCompress = size_t function(void* dst, size_t dstCapacity, const(void)* src, size_t srcSize, int compressionLevel);
    alias FnDecompress = size_t function(void* dst, size_t dstCapacity, const(void)* src, size_t compressedSize);
    alias FnGetFrameContentSize = ulong function(const(void)* src, size_t srcSize);
    alias FnCompressBound = size_t function(size_t srcSize);
    alias FnIsError = uint function(size_t code);
    alias FnGetErrorName = const(char)* function(size_t code);

    alias FnCreateCCtx = void* function();
    alias FnFreeCCtx = size_t function(void* cctx);
    alias FnCreateDCtx = void* function();
    alias FnFreeDCtx = size_t function(void* dctx);

    alias FnCreateCDict = void* function(const(void)* dictBuffer, size_t dictSize, int compressionLevel);
    alias FnFreeCDict = size_t function(void* cdict);
    alias FnCreateDDict = void* function(const(void)* dictBuffer, size_t dictSize);
    alias FnFreeDDict = size_t function(void* ddict);

    alias FnCompressUsingCDict = size_t function(void* cctx, void* dst, size_t dstCapacity, const(void)* src, size_t srcSize, const(void)* cdict);
    alias FnDecompressUsingDDict = size_t function(void* dctx, void* dst, size_t dstCapacity, const(void)* src, size_t srcSize, const(void)* ddict);

    alias FnGetDictIDFromDict = uint function(const(void)* dict, size_t dictSize);
    alias FnGetDictIDFromFrame = uint function(const(void)* src, size_t srcSize);

    alias FnTrainFromBuffer = size_t function(void* dictBuffer, size_t dictBufferCapacity, const(void)* samplesBuffer, const(size_t)* samplesSizes, uint nbSamples);
    alias FnDictIsError = uint function(size_t code);
    alias FnDictGetErrorName = const(char)* function(size_t code);
}

private struct LibZstdApi
{
    bool initialized;
    bool loaded;
    string path;
    string versionStr;
    string cliPath;
    string cliVersion;
    void* handle;

    FnVersionNumber versionNumber;
    FnCompress compress;
    FnDecompress decompress;
    FnGetFrameContentSize getFrameContentSize;
    FnCompressBound compressBound;
    FnIsError isError;
    FnGetErrorName getErrorName;

    FnCreateCCtx createCCtx;
    FnFreeCCtx freeCCtx;
    FnCreateDCtx createDCtx;
    FnFreeDCtx freeDCtx;
    FnCreateCDict createCDict;
    FnFreeCDict freeCDict;
    FnCreateDDict createDDict;
    FnFreeDDict freeDDict;
    FnCompressUsingCDict compressUsingCDict;
    FnDecompressUsingDDict decompressUsingDDict;
    FnGetDictIDFromDict getDictIDFromDict;
    FnGetDictIDFromFrame getDictIDFromFrame;

    FnTrainFromBuffer trainFromBuffer;
    FnDictIsError dictIsError;
    FnDictGetErrorName dictGetErrorName;

    bool hasDictApi() const @safe pure nothrow
    {
        return loaded &&
            createCCtx !is null && freeCCtx !is null &&
            createDCtx !is null && freeDCtx !is null &&
            createCDict !is null && freeCDict !is null &&
            createDDict !is null && freeDDict !is null &&
            compressUsingCDict !is null && decompressUsingDDict !is null &&
            getDictIDFromDict !is null && getDictIDFromFrame !is null &&
            trainFromBuffer !is null && dictIsError !is null && dictGetErrorName !is null;
    }
}

private __gshared Mutex gZstdMutex;
private __gshared LibZstdApi gApi;

shared static this()
{
    gZstdMutex = new Mutex();
}

private void* openSharedLib(string path) @trusted nothrow
{
    version (Windows)
    {
        import core.sys.windows.windows : LoadLibraryA;
        try
            return cast(void*) LoadLibraryA(path.toStringz);
        catch (Exception)
            return null;
    }
    else version (Posix)
    {
        import core.sys.posix.dlfcn : dlopen, RTLD_LAZY;
        try
            return dlopen(path.toStringz, RTLD_LAZY);
        catch (Exception)
            return null;
    }
    else
        return null;
}

private void* loadSymbol(void* handle, const(char)* name) @trusted nothrow
{
    version (Windows)
    {
        import core.sys.windows.windows : GetProcAddress, HMODULE;
        return cast(void*) GetProcAddress(cast(HMODULE) handle, name);
    }
    else version (Posix)
    {
        import core.sys.posix.dlfcn : dlsym;
        return dlsym(handle, name);
    }
    else
        return null;
}

private string[] candidateLibPaths() @trusted
{
    string[] list;
    auto envLib = environment.get("HARNESS_ZSTD_LIB", "").strip;
    if (envLib.length)
        list ~= envLib;

    string exeDir;
    try
        exeDir = dirName(thisExePath());
    catch (Exception)
        exeDir = "";

    version (Windows)
    {
        if (exeDir.length)
        {
            list ~= buildPath(exeDir, "libzstd.dll");
            list ~= buildPath(exeDir, "zstd.dll");
        }
        list ~= "libzstd.dll";
        list ~= "zstd.dll";
        list ~= `C:\msys64\ucrt64\bin\libzstd.dll`;
        list ~= `C:\msys64\mingw64\bin\libzstd.dll`;
    }
    else version (OSX)
    {
        if (exeDir.length)
        {
            list ~= buildPath(exeDir, "libzstd.1.dylib");
            list ~= buildPath(exeDir, "libzstd.dylib");
        }
        list ~= "libzstd.1.dylib";
        list ~= "libzstd.dylib";
        list ~= "/opt/homebrew/lib/libzstd.dylib";
        list ~= "/usr/local/lib/libzstd.dylib";
    }
    else
    {
        if (exeDir.length)
        {
            list ~= buildPath(exeDir, "libzstd.so.1");
            list ~= buildPath(exeDir, "libzstd.so");
        }
        list ~= "libzstd.so.1";
        list ~= "libzstd.so";
    }
    return list;
}

private string findCliFallback() @trusted
{
    auto envBin = environment.get("HARNESS_ZSTD_BIN", "").strip;
    if (envBin.length && exists(envBin))
        return envBin;

    version (Windows)
    {
        string exeDir;
        try
            exeDir = dirName(thisExePath());
        catch (Exception)
            exeDir = "";
        if (exeDir.length)
        {
            auto local = buildPath(exeDir, "zstd.exe");
            if (exists(local))
                return local;
        }
        auto msys = `C:\msys64\ucrt64\bin\zstd.exe`;
        if (exists(msys))
            return msys;
        auto msysMin = `C:\msys64\mingw64\bin\zstd.exe`;
        if (exists(msysMin))
            return msysMin;
    }

    auto pathEnv = environment.get("PATH", "");
    version (Windows)
        enum sep = ';';
    else
        enum sep = ':';
    version (Windows)
        enum exeName = "zstd.exe";
    else
        enum exeName = "zstd";

    import std.algorithm : splitter;
    foreach (dir; pathEnv.splitter(sep))
    {
        auto clean = dir.strip;
        if (!clean.length)
            continue;
        auto candidate = buildPath(clean, exeName);
        if (exists(candidate))
            return candidate;
    }
    return "";
}

private string formatVersion(uint ver) @safe pure
{
    uint major = ver / 10_000;
    uint minor = (ver / 100) % 100;
    uint patch = ver % 100;
    return format("%s.%s.%s", major, minor, patch);
}

private bool bindCore(ref LibZstdApi api, void* h) @trusted nothrow
{
    api.versionNumber = cast(FnVersionNumber) loadSymbol(h, "ZSTD_versionNumber");
    api.compress = cast(FnCompress) loadSymbol(h, "ZSTD_compress");
    api.decompress = cast(FnDecompress) loadSymbol(h, "ZSTD_decompress");
    api.getFrameContentSize = cast(FnGetFrameContentSize) loadSymbol(h, "ZSTD_getFrameContentSize");
    api.compressBound = cast(FnCompressBound) loadSymbol(h, "ZSTD_compressBound");
    api.isError = cast(FnIsError) loadSymbol(h, "ZSTD_isError");
    api.getErrorName = cast(FnGetErrorName) loadSymbol(h, "ZSTD_getErrorName");

    if (api.compress is null || api.decompress is null ||
        api.getFrameContentSize is null || api.compressBound is null ||
        api.isError is null || api.getErrorName is null)
        return false;

    api.createCCtx = cast(FnCreateCCtx) loadSymbol(h, "ZSTD_createCCtx");
    api.freeCCtx = cast(FnFreeCCtx) loadSymbol(h, "ZSTD_freeCCtx");
    api.createDCtx = cast(FnCreateDCtx) loadSymbol(h, "ZSTD_createDCtx");
    api.freeDCtx = cast(FnFreeDCtx) loadSymbol(h, "ZSTD_freeDCtx");
    api.createCDict = cast(FnCreateCDict) loadSymbol(h, "ZSTD_createCDict");
    api.freeCDict = cast(FnFreeCDict) loadSymbol(h, "ZSTD_freeCDict");
    api.createDDict = cast(FnCreateDDict) loadSymbol(h, "ZSTD_createDDict");
    api.freeDDict = cast(FnFreeDDict) loadSymbol(h, "ZSTD_freeDDict");
    api.compressUsingCDict = cast(FnCompressUsingCDict) loadSymbol(h, "ZSTD_compress_usingCDict");
    api.decompressUsingDDict = cast(FnDecompressUsingDDict) loadSymbol(h, "ZSTD_decompress_usingDDict");
    api.getDictIDFromDict = cast(FnGetDictIDFromDict) loadSymbol(h, "ZSTD_getDictID_fromDict");
    api.getDictIDFromFrame = cast(FnGetDictIDFromFrame) loadSymbol(h, "ZSTD_getDictID_fromFrame");

    api.trainFromBuffer = cast(FnTrainFromBuffer) loadSymbol(h, "ZDICT_trainFromBuffer");
    api.dictIsError = cast(FnDictIsError) loadSymbol(h, "ZDICT_isError");
    api.dictGetErrorName = cast(FnDictGetErrorName) loadSymbol(h, "ZDICT_getErrorName");
    return true;
}

private void ensureInit() @trusted
{
    if (gZstdMutex is null)
        gZstdMutex = new Mutex();
    synchronized (gZstdMutex)
    {
        if (gApi.initialized)
            return;
        gApi.initialized = true;
        foreach (candidate; candidateLibPaths())
        {
            auto h = openSharedLib(candidate);
            if (h is null)
                continue;
            LibZstdApi tmp;
            if (bindCore(tmp, h))
            {
                tmp.initialized = true;
                tmp.loaded = true;
                tmp.handle = h;
                tmp.path = candidate;
                tmp.versionStr = tmp.versionNumber !is null ? formatVersion(tmp.versionNumber()) : "unknown";
                gApi = tmp;
                return;
            }
        }
        gApi.cliPath = findCliFallback();
        if (gApi.cliPath.length)
            gApi.cliVersion = probeCliVersion(gApi.cliPath);
    }
}

private string probeCliVersion(string bin) @trusted
{
    try
    {
        auto p = pipeProcess([bin, "--version"], Redirect.stdout | Redirect.stderr, null, Config.suppressConsole);
        ubyte[256] buf;
        string outStr;
        foreach (chunk; p.stdout.byChunk(buf[]))
            outStr ~= cast(string) chunk;
        wait(p.pid);
        return outStr.strip;
    }
    catch (Exception)
        return "cli";
}

private ubyte[] runZstdCli(string[] args, const(ubyte)[] input) @trusted
{
    import core.thread : Thread;
    import std.array : appender;

    auto pipes = pipeProcess(args, Redirect.stdin | Redirect.stdout | Redirect.stderr, null, Config.suppressConsole);
    Exception writeErr;
    auto writer = new Thread({
        try
        {
            if (input.length)
                pipes.stdin.rawWrite(input);
            pipes.stdin.close();
        }
        catch (Exception e)
        {
            writeErr = e;
        }
    });
    writer.start();

    auto outBuf = appender!(ubyte[])();
    ubyte[8192] chunk;
    foreach (c; pipes.stdout.byChunk(chunk[]))
        outBuf.put(c);

    string errStr;
    ubyte[1024] echunk;
    foreach (c; pipes.stderr.byChunk(echunk[]))
        errStr ~= cast(string) c;

    writer.join();
    auto status = wait(pipes.pid);
    if (writeErr !is null)
        throw new ZstdError("zstd CLI stdin error: " ~ writeErr.msg);
    if (status != 0)
        throw new ZstdError("zstd CLI exited with code " ~ status.to!string ~ ": " ~ errStr.strip);
    return outBuf.data;
}

/// Inspects the active Zstandard backend (`libzstd`, `cli`, or `none`).
ZstdBackendInfo zstdBackendInfo() @trusted
{
    ensureInit();
    ZstdBackendInfo info;
    if (gApi.loaded)
    {
        info.available = true;
        info.backend = "libzstd";
        info.version_ = gApi.versionStr;
        info.libraryPath = gApi.path;
        info.dictSupported = gApi.hasDictApi();
    }
    else if (gApi.cliPath.length)
    {
        info.available = true;
        info.backend = "cli";
        info.version_ = gApi.cliVersion;
        info.libraryPath = gApi.cliPath;
        info.dictSupported = false;
    }
    else
    {
        info.available = false;
        info.backend = "none";
        info.version_ = "";
        info.dictSupported = false;
    }
    return info;
}

private string zstdErrText(size_t code) @trusted nothrow
{
    if (gApi.getErrorName is null)
        return "zstd error";
    auto p = gApi.getErrorName(code);
    return p !is null ? p.fromStringz.idup : "zstd error";
}

private string zdictErrText(size_t code) @trusted nothrow
{
    if (gApi.dictGetErrorName is null)
        return "zdict error";
    auto p = gApi.dictGetErrorName(code);
    return p !is null ? p.fromStringz.idup : "zdict error";
}

/// Compresses `input` with Zstandard (default level 3).
/// When `dict` is non-empty and the dictionary API is available, uses `ZSTD_compress_usingCDict`.
ubyte[] zstdCompress(const(ubyte)[] input, int level = 3, const(ubyte)[] dict = null) @trusted
{
    ensureInit();
    if (level < 1) level = 1;
    if (level > 22) level = 22;

    if (gApi.loaded)
    {
        size_t bound = gApi.compressBound(input.length);
        auto dst = new ubyte[bound];
        size_t rc;

        if (dict.length && gApi.hasDictApi())
        {
            auto cctx = gApi.createCCtx();
            if (cctx is null)
                throw new ZstdError("ZSTD_createCCtx failed");
            scope (exit) gApi.freeCCtx(cctx);

            auto cdict = gApi.createCDict(dict.ptr, dict.length, level);
            if (cdict is null)
                throw new ZstdError("ZSTD_createCDict failed");
            scope (exit) gApi.freeCDict(cdict);

            rc = gApi.compressUsingCDict(cctx, dst.ptr, dst.length,
                input.length ? input.ptr : null, input.length, cdict);
        }
        else
        {
            rc = gApi.compress(dst.ptr, dst.length,
                input.length ? input.ptr : null, input.length, level);
        }

        if (gApi.isError(rc))
            throw new ZstdError("ZSTD_compress failed: " ~ zstdErrText(rc));
        return dst[0 .. rc];
    }

    if (gApi.cliPath.length)
        return runZstdCli([gApi.cliPath, "-q", "-c", "-" ~ level.to!string], input);

    throw new ZstdError("No Zstandard backend available (install libzstd or zstd CLI, or set HARNESS_ZSTD_LIB)");
}

/// Decompresses a Zstandard frame into raw bytes.
/// When `dict` is non-empty and the dictionary API is available, uses `ZSTD_decompress_usingDDict`.
ubyte[] zstdDecompress(const(ubyte)[] compressed, const(ubyte)[] dict = null, size_t expectedSize = 0) @trusted
{
    if (!compressed.length)
        throw new ZstdError("Cannot decompress empty buffer");

    ensureInit();
    if (gApi.loaded)
    {
        ulong frameSize = gApi.getFrameContentSize(compressed.ptr, compressed.length);
        if (frameSize == ZSTD_CONTENTSIZE_ERROR)
            throw new ZstdError("ZSTD_getFrameContentSize reported invalid frame");

        size_t dstSize;
        if (frameSize != ZSTD_CONTENTSIZE_UNKNOWN)
            dstSize = cast(size_t) frameSize;
        else if (expectedSize > 0)
            dstSize = expectedSize;
        else if (gApi.cliPath.length)
            return runZstdCli([gApi.cliPath, "-q", "-d", "-c"], compressed);
        else
            throw new ZstdError("Zstandard frame content size is unknown and no expectedSize was provided");

        auto dst = new ubyte[dstSize];
        size_t rc;
        if (dict.length && gApi.hasDictApi())
        {
            auto dctx = gApi.createDCtx();
            if (dctx is null)
                throw new ZstdError("ZSTD_createDCtx failed");
            scope (exit) gApi.freeDCtx(dctx);

            auto ddict = gApi.createDDict(dict.ptr, dict.length);
            if (ddict is null)
                throw new ZstdError("ZSTD_createDDict failed");
            scope (exit) gApi.freeDDict(ddict);

            rc = gApi.decompressUsingDDict(dctx, dst.length ? dst.ptr : null, dst.length,
                compressed.ptr, compressed.length, ddict);
        }
        else
        {
            rc = gApi.decompress(dst.length ? dst.ptr : null, dst.length,
                compressed.ptr, compressed.length);
        }

        if (gApi.isError(rc))
            throw new ZstdError("ZSTD_decompress failed: " ~ zstdErrText(rc));
        return dst[0 .. rc];
    }

    if (gApi.cliPath.length)
        return runZstdCli([gApi.cliPath, "-q", "-d", "-c"], compressed);

    throw new ZstdError("No Zstandard backend available (install libzstd or zstd CLI, or set HARNESS_ZSTD_LIB)");
}

/// Trains a Zstandard dictionary from representative tool-call/tool-output samples.
/// Returns an empty slice cleanly when samples are insufficient or dictionary training is unavailable.
ubyte[] zstdTrainDict(const(ubyte[])[] samples, size_t maxDictBytes = 32_768) @trusted
{
    ensureInit();
    if (!gApi.hasDictApi() || samples.length < 2 || maxDictBytes < 256)
        return null;

    size_t totalBytes;
    size_t[] sizes;
    sizes.reserve(samples.length);
    foreach (s; samples)
    {
        if (!s.length)
            continue;
        totalBytes += s.length;
        sizes ~= s.length;
    }
    if (sizes.length < 2 || totalBytes < 512)
        return null;

    auto flat = new ubyte[totalBytes];
    size_t pos;
    foreach (s; samples)
    {
        if (!s.length)
            continue;
        flat[pos .. pos + s.length] = s[];
        pos += s.length;
    }

    // Clamp dictionary size to a sensible fraction for modest corpora.
    auto dictCap = maxDictBytes;
    auto dictBuf = new ubyte[dictCap];
    size_t rc = gApi.trainFromBuffer(dictBuf.ptr, dictBuf.length, flat.ptr, sizes.ptr, cast(uint) sizes.length);
    if (gApi.dictIsError(rc))
        return null;
    return dictBuf[0 .. rc];
}

/// Returns the dictionary ID embedded in a trained dictionary buffer (0 if unavailable).
uint zstdDictId(const(ubyte)[] dict) @trusted
{
    ensureInit();
    if (!dict.length || !gApi.loaded || gApi.getDictIDFromDict is null)
        return 0;
    return gApi.getDictIDFromDict(dict.ptr, dict.length);
}

/// Returns the dictionary ID referenced by a compressed Zstandard frame (0 if none or unavailable).
uint zstdFrameDictId(const(ubyte)[] frame) @trusted
{
    ensureInit();
    if (!frame.length || !gApi.loaded || gApi.getDictIDFromFrame is null)
        return 0;
    return gApi.getDictIDFromFrame(frame.ptr, frame.length);
}
