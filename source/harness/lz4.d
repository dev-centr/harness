module harness.lz4;

import core.sync.mutex : Mutex;
import std.algorithm : min;
import std.array : appender;
import std.file : thisExePath;
import std.format : format;
import std.json : JSONValue;
import std.path : buildPath, dirName;
import std.process : environment;
import std.string : strip, toStringz;

/// Minimum LZ4 match length in bytes.
private enum size_t MINMATCH = 4;
/// Minimum distance from end-of-input where a match may start (spec MFLIMIT).
private enum size_t MFLIMIT = 12;
/// Minimum number of trailing literal bytes in a valid LZ4 block.
private enum size_t LASTLITERALS = 5;
/// Maximum backward match offset allowed by the 16-bit LZ4 block format.
private enum size_t MAX_OFFSET = 65_535;
private enum size_t HASH_BITS = 14;
private enum size_t HASH_SIZE = 1 << HASH_BITS;
private enum size_t HASH_MASK = HASH_SIZE - 1;

/// Error raised by LZ4 compression or bounds-checked `lz4_decompress_safe` decoding.
class Lz4Error : Exception
{
    this(string message, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
    {
        super(message, file, line);
    }
}

/// Runtime descriptor for the active LZ4 backend.
struct Lz4BackendInfo
{
    bool available;
    string backend;      // "liblz4" or "builtin-d"
    string version_;
    string libraryPath;
    bool hcSupported;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["available"] = JSONValue(available);
        o["backend"] = JSONValue(backend);
        o["version"] = JSONValue(version_);
        if (libraryPath.length)
            o["libraryPath"] = JSONValue(libraryPath);
        o["hcSupported"] = JSONValue(hcSupported);
        return o;
    }
}

private extern (C) @nogc nothrow
{
    alias FnLz4VersionNumber = int function();
    alias FnLz4CompressBound = int function(int inputSize);
    alias FnLz4CompressDefault = int function(const(char)* src, char* dst, int srcSize, int dstCapacity);
    alias FnLz4CompressFast = int function(const(char)* src, char* dst, int srcSize, int dstCapacity, int acceleration);
    alias FnLz4CompressHC = int function(const(char)* src, char* dst, int srcSize, int dstCapacity, int compressionLevel);
    alias FnLz4DecompressSafe = int function(const(char)* src, char* dst, int compressedSize, int dstCapacity);
}

private struct LibLz4Api
{
    bool initialized;
    bool loaded;
    void* handle;
    string path;
    string versionStr;

    FnLz4VersionNumber versionNumber;
    FnLz4CompressBound compressBound;
    FnLz4CompressDefault compressDefault;
    FnLz4CompressFast compressFast;
    FnLz4CompressHC compressHC;
    FnLz4DecompressSafe decompressSafe;
}

private __gshared Mutex gLz4Mutex;
private __gshared LibLz4Api gLz4;

shared static this()
{
    gLz4Mutex = new Mutex();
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
    auto envLib = environment.get("HARNESS_LZ4_LIB", "").strip;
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
            list ~= buildPath(exeDir, "liblz4.dll");
            list ~= buildPath(exeDir, "lz4.dll");
        }
        list ~= "liblz4.dll";
        list ~= "lz4.dll";
        list ~= `C:\msys64\ucrt64\bin\liblz4.dll`;
        list ~= `C:\msys64\mingw64\bin\liblz4.dll`;
    }
    else version (OSX)
    {
        if (exeDir.length)
        {
            list ~= buildPath(exeDir, "liblz4.1.dylib");
            list ~= buildPath(exeDir, "liblz4.dylib");
        }
        list ~= "liblz4.1.dylib";
        list ~= "liblz4.dylib";
        list ~= "/opt/homebrew/lib/liblz4.dylib";
        list ~= "/usr/local/lib/liblz4.dylib";
    }
    else
    {
        if (exeDir.length)
        {
            list ~= buildPath(exeDir, "liblz4.so.1");
            list ~= buildPath(exeDir, "liblz4.so");
        }
        list ~= "liblz4.so.1";
        list ~= "liblz4.so";
    }
    return list;
}

private string formatVersion(int ver) @safe pure
{
    if (ver <= 0)
        return "unknown";
    int major = ver / 10_000;
    int minor = (ver / 100) % 100;
    int patch = ver % 100;
    return format("%s.%s.%s", major, minor, patch);
}

private void ensureInit() @trusted
{
    if (gLz4Mutex is null)
        gLz4Mutex = new Mutex();
    synchronized (gLz4Mutex)
    {
        if (gLz4.initialized)
            return;
        gLz4.initialized = true;
        foreach (candidate; candidateLibPaths())
        {
            auto h = openSharedLib(candidate);
            if (h is null)
                continue;
            LibLz4Api tmp;
            tmp.versionNumber = cast(FnLz4VersionNumber) loadSymbol(h, "LZ4_versionNumber");
            tmp.compressBound = cast(FnLz4CompressBound) loadSymbol(h, "LZ4_compressBound");
            tmp.compressDefault = cast(FnLz4CompressDefault) loadSymbol(h, "LZ4_compress_default");
            tmp.compressFast = cast(FnLz4CompressFast) loadSymbol(h, "LZ4_compress_fast");
            tmp.compressHC = cast(FnLz4CompressHC) loadSymbol(h, "LZ4_compress_HC");
            tmp.decompressSafe = cast(FnLz4DecompressSafe) loadSymbol(h, "LZ4_decompress_safe");

            if (tmp.compressBound !is null && tmp.compressDefault !is null && tmp.decompressSafe !is null)
            {
                tmp.initialized = true;
                tmp.loaded = true;
                tmp.handle = h;
                tmp.path = candidate;
                tmp.versionStr = tmp.versionNumber !is null ? formatVersion(tmp.versionNumber()) : "unknown";
                gLz4 = tmp;
                return;
            }
        }
    }
}

/// Inspects the active LZ4 backend (`liblz4` if installed, else wire-compatible `builtin-d`).
Lz4BackendInfo lz4BackendInfo() @trusted
{
    ensureInit();
    Lz4BackendInfo info;
    info.available = true;
    info.hcSupported = true;
    if (gLz4.loaded)
    {
        info.backend = "liblz4";
        info.version_ = gLz4.versionStr;
        info.libraryPath = gLz4.path;
        info.hcSupported = true; // pure-D HC fallback even if liblz4 lacks HC symbol
    }
    else
    {
        info.backend = "builtin-d";
        info.version_ = "block-1.0";
        info.hcSupported = true;
    }
    return info;
}

/// Worst-case compressed size for a standard LZ4 block.
size_t lz4CompressBound(size_t inputSize) @safe pure nothrow
{
    return inputSize + (inputSize / 255) + 16;
}

private uint readU32LE(const(ubyte)[] s, size_t pos) @safe pure nothrow
{
    return cast(uint) s[pos] |
        (cast(uint) s[pos + 1] << 8) |
        (cast(uint) s[pos + 2] << 16) |
        (cast(uint) s[pos + 3] << 24);
}

private uint hash4(const(ubyte)[] s, size_t pos) @safe pure nothrow
{
    uint v = readU32LE(s, pos);
    return (v * 2_654_435_761U) >> (32 - HASH_BITS);
}

private void emitLength(ref typeof(appender!(ubyte[])()) dst, size_t len) @safe
{
    while (len >= 255)
    {
        dst.put(cast(ubyte) 255);
        len -= 255;
    }
    dst.put(cast(ubyte) len);
}

private void emitSequence(ref typeof(appender!(ubyte[])()) dst, const(ubyte)[] src,
    size_t anchor, size_t ip, size_t offset, size_t matchLen) @safe
{
    size_t litLen = ip - anchor;
    size_t mlCode = matchLen - MINMATCH;
    ubyte token = cast(ubyte) (((litLen >= 15 ? 15 : litLen) << 4) | (mlCode >= 15 ? 15 : mlCode));
    dst.put(token);
    if (litLen >= 15)
        emitLength(dst, litLen - 15);
    if (litLen > 0)
        dst.put(src[anchor .. ip]);
    dst.put(cast(ubyte)(offset & 0xFF));
    dst.put(cast(ubyte)((offset >> 8) & 0xFF));
    if (mlCode >= 15)
        emitLength(dst, mlCode - 15);
}

private void emitLastLiterals(ref typeof(appender!(ubyte[])()) dst, const(ubyte)[] src, size_t anchor) @safe
{
    size_t litLen = src.length - anchor;
    ubyte token = cast(ubyte) ((litLen >= 15 ? 15 : litLen) << 4);
    dst.put(token);
    if (litLen >= 15)
        emitLength(dst, litLen - 15);
    if (litLen > 0)
        dst.put(src[anchor .. $]);
}

/// Wire-compatible pure-D LZ4 block compressor (fast mode).
/// `acceleration >= 1` skips ahead faster on misses at a slight ratio trade-off.
ubyte[] lz4CompressFastPure(const(ubyte)[] src, int acceleration = 1) @safe
{
    if (src.length == 0)
        return null;
    if (acceleration < 1)
        acceleration = 1;

    auto dst = appender!(ubyte[])();
    dst.reserve(src.length + 16);

    if (src.length < MFLIMIT + 1)
    {
        emitLastLiterals(dst, src, 0);
        return dst.data;
    }

    int[HASH_SIZE] hashTable;
    hashTable[] = -1;

    size_t ip = 0;
    size_t anchor = 0;
    size_t limit = src.length - MFLIMIT;
    size_t matchLimit = src.length - LASTLITERALS;
    size_t searchMatchNb = cast(size_t)(acceleration << 6);

    hashTable[hash4(src, 0)] = 0;
    ip = 1;

    while (ip <= limit)
    {
        uint h = hash4(src, ip);
        int candidate = hashTable[h];
        hashTable[h] = cast(int) ip;

        if (candidate >= 0 && (ip - cast(size_t) candidate) <= MAX_OFFSET &&
            readU32LE(src, cast(size_t) candidate) == readU32LE(src, ip))
        {
            // Extend match backward if possible.
            size_t mRef = cast(size_t) candidate;
            while (ip > anchor && mRef > 0 && src[ip - 1] == src[mRef - 1])
            {
                ip--;
                mRef--;
            }

            size_t matchLen = MINMATCH;
            while (ip + matchLen < matchLimit && src[mRef + matchLen] == src[ip + matchLen])
                matchLen++;

            size_t offset = ip - mRef;
            emitSequence(dst, src, anchor, ip, offset, matchLen);

            ip += matchLen;
            anchor = ip;
            searchMatchNb = cast(size_t)(acceleration << 6);
            if (ip > limit)
                break;
            if (ip >= 2)
                hashTable[hash4(src, ip - 2)] = cast(int)(ip - 2);
            hashTable[hash4(src, ip)] = cast(int) ip;
            ip++;
            continue;
        }

        size_t step = searchMatchNb >> 6;
        if (step < 1)
            step = 1;
        searchMatchNb++;
        ip += step;
    }

    emitLastLiterals(dst, src, anchor);
    return dst.data;
}

/// Wire-compatible pure-D LZ4-HC block compressor (bounded hash-chain search).
ubyte[] lz4CompressHCPure(const(ubyte)[] src, int level = 9) @safe
{
    if (src.length == 0)
        return null;
    if (level < 2)
        level = 2;
    if (level > 12)
        level = 12;

    auto dst = appender!(ubyte[])();
    dst.reserve(src.length + 16);

    if (src.length < MFLIMIT + 1)
    {
        emitLastLiterals(dst, src, 0);
        return dst.data;
    }

    size_t maxAttempts;
    if (level <= 2) maxAttempts = 4;
    else if (level <= 3) maxAttempts = 8;
    else if (level <= 5) maxAttempts = 16;
    else if (level <= 6) maxAttempts = 32;
    else if (level <= 9) maxAttempts = 64;
    else if (level <= 11) maxAttempts = 128;
    else maxAttempts = 256;

    size_t chainCap = src.length < (MAX_OFFSET + 1) ? src.length : (MAX_OFFSET + 1);
    size_t hashCap = HASH_SIZE;
    if (src.length < 4096)
        hashCap = 1024;
    size_t hashMask = hashCap - 1;

    int[] head = new int[hashCap];
    head[] = -1;
    int[] chain = new int[chainCap];
    chain[] = -1;

    void insertPos(size_t p)
    {
        if (p + MINMATCH > src.length)
            return;
        uint h = hash4(src, p) & cast(uint) hashMask;
        size_t slot = chainCap == (MAX_OFFSET + 1) ? (p & MAX_OFFSET) : p;
        chain[slot] = head[h];
        head[h] = cast(int) p;
    }

    size_t limit = src.length - MFLIMIT;
    size_t matchLimit = src.length - LASTLITERALS;
    size_t ip = 0;
    size_t anchor = 0;
    size_t indexed = 0;

    while (ip <= limit)
    {
        while (indexed <= ip && indexed + MINMATCH <= src.length)
        {
            insertPos(indexed);
            indexed++;
        }

        size_t ipSlot = chainCap == (MAX_OFFSET + 1) ? (ip & MAX_OFFSET) : ip;
        int candidate = chain[ipSlot];
        size_t bestLen = 0;
        size_t bestOffset = 0;
        size_t attempts = 0;
        uint cur4 = readU32LE(src, ip);

        while (candidate >= 0 && attempts < maxAttempts)
        {
            size_t mRef = cast(size_t) candidate;
            size_t dist = ip - mRef;
            if (dist == 0 || dist > MAX_OFFSET)
                break;

            if (readU32LE(src, mRef) == cur4)
            {
                size_t len = MINMATCH;
                while (ip + len < matchLimit && src[mRef + len] == src[ip + len])
                    len++;
                if (len > bestLen)
                {
                    bestLen = len;
                    bestOffset = dist;
                    if (ip + bestLen >= matchLimit || bestLen >= 256)
                        break;
                }
            }
            size_t refSlot = chainCap == (MAX_OFFSET + 1) ? (mRef & MAX_OFFSET) : mRef;
            candidate = chain[refSlot];
            attempts++;
        }

        if (bestLen >= MINMATCH)
        {
            emitSequence(dst, src, anchor, ip, bestOffset, bestLen);
            ip += bestLen;
            anchor = ip;
        }
        else
        {
            ip++;
        }
    }

    emitLastLiterals(dst, src, anchor);
    return dst.data;
}

/// Strict bounds-checked pure-D equivalent of `LZ4_decompress_safe`.
/// Handles overlapping matches (`offset < matchLen`) byte-by-byte and throws `Lz4Error` on corrupt data.
ubyte[] lz4DecompressSafePure(const(ubyte)[] src, size_t maxOutputSize) @safe
{
    if (src.length == 0)
    {
        if (maxOutputSize == 0)
            return null;
        throw new Lz4Error("LZ4 compressed block is empty for non-empty expected output");
    }

    auto dst = new ubyte[maxOutputSize];
    size_t ip = 0;
    size_t op = 0;
    size_t iend = src.length;
    size_t oend = maxOutputSize;

    for (;;)
    {
        if (ip >= iend)
            throw new Lz4Error("LZ4 unexpected end of input reading token");
        ubyte token = src[ip++];

        // 1. Literal length
        size_t litLen = (token >> 4) & 0x0F;
        if (litLen == 15)
        {
            ubyte s;
            do
            {
                if (ip >= iend)
                    throw new Lz4Error("LZ4 truncated literal length");
                s = src[ip++];
                if (litLen > size_t.max - s)
                    throw new Lz4Error("LZ4 literal length overflow");
                litLen += s;
            }
            while (s == 255);
        }

        if (ip > iend || litLen > iend - ip)
            throw new Lz4Error("LZ4 literal run exceeds input buffer");
        if (op > oend || litLen > oend - op)
            throw new Lz4Error("LZ4 literal run exceeds output capacity");

        if (litLen > 0)
        {
            dst[op .. op + litLen] = src[ip .. ip + litLen];
            ip += litLen;
            op += litLen;
        }

        // End of block (final sequence carries literals only).
        if (ip == iend)
            break;

        // 2. Backward offset (16-bit little-endian)
        if (iend - ip < 2)
            throw new Lz4Error("LZ4 truncated match offset");
        size_t offset = cast(size_t) src[ip] | (cast(size_t) src[ip + 1] << 8);
        ip += 2;
        if (offset == 0 || offset > op)
            throw new Lz4Error("LZ4 invalid match offset");

        // 3. Match length
        size_t matchLen = (token & 0x0F);
        if (matchLen == 15)
        {
            ubyte s;
            do
            {
                if (ip >= iend)
                    throw new Lz4Error("LZ4 truncated match length");
                s = src[ip++];
                if (matchLen > size_t.max - s)
                    throw new Lz4Error("LZ4 match length overflow");
                matchLen += s;
            }
            while (s == 255);
        }
        if (matchLen > size_t.max - MINMATCH)
            throw new Lz4Error("LZ4 match length overflow");
        matchLen += MINMATCH;

        if (op > oend || matchLen > oend - op)
            throw new Lz4Error("LZ4 match run exceeds output capacity");

        // Byte-by-byte copy handles overlapping matches (e.g. RLE where offset < matchLen).
        size_t matchPos = op - offset;
        foreach (k; 0 .. matchLen)
            dst[op + k] = dst[matchPos + k];
        op += matchLen;
    }

    return dst[0 .. op];
}

/// Compresses `input` into a standard LZ4 block.
/// Level mapping: `0` ultra-fast (accel 4), `1` default fast (accel 1), `2..12` LZ4-HC.
ubyte[] lz4Compress(const(ubyte)[] input, int level = 1) @trusted
{
    if (input.length == 0)
        return null;
    if (level < 0) level = 0;
    if (level > 12) level = 12;

    ensureInit();
    if (gLz4.loaded && input.length <= int.max)
    {
        int cap = gLz4.compressBound(cast(int) input.length);
        if (cap > 0)
        {
            auto dst = new ubyte[cap];
            int rc = -1;
            if (level == 0)
            {
                if (gLz4.compressFast !is null)
                    rc = gLz4.compressFast(cast(const(char)*) input.ptr, cast(char*) dst.ptr,
                        cast(int) input.length, cap, 4);
                else
                    rc = gLz4.compressDefault(cast(const(char)*) input.ptr, cast(char*) dst.ptr,
                        cast(int) input.length, cap);
            }
            else if (level == 1)
            {
                rc = gLz4.compressDefault(cast(const(char)*) input.ptr, cast(char*) dst.ptr,
                    cast(int) input.length, cap);
            }
            else if (gLz4.compressHC !is null)
            {
                rc = gLz4.compressHC(cast(const(char)*) input.ptr, cast(char*) dst.ptr,
                    cast(int) input.length, cap, level);
            }
            if (rc > 0)
                return dst[0 .. rc];
        }
    }

    if (level == 0)
        return lz4CompressFastPure(input, 4);
    if (level == 1)
        return lz4CompressFastPure(input, 1);
    return lz4CompressHCPure(input, level);
}

/// Decompresses a standard LZ4 block with strict bounds checking (`LZ4_decompress_safe` or pure-D equivalent).
ubyte[] lz4DecompressSafe(const(ubyte)[] compressed, size_t originalSize) @trusted
{
    if (originalSize == 0 && compressed.length == 0)
        return null;

    ensureInit();
    if (gLz4.loaded && compressed.length <= int.max && originalSize <= int.max)
    {
        auto dst = new ubyte[originalSize];
        int rc = gLz4.decompressSafe(
            compressed.length ? cast(const(char)*) compressed.ptr : null,
            dst.length ? cast(char*) dst.ptr : null,
            cast(int) compressed.length,
            cast(int) originalSize);
        if (rc < 0)
            throw new Lz4Error("LZ4_decompress_safe rejected corrupt or oversized block");
        return dst[0 .. rc];
    }

    return lz4DecompressSafePure(compressed, originalSize);
}
