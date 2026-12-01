module harness.rpcframe;

import std.conv : to;
import std.stdio;
import std.string : indexOf, splitLines, strip, toLower;

version (Windows)
{
    import core.stdc.stdio : fileno;
    extern (C) int _setmode(int fd, int mode);
    enum _O_BINARY = 0x8000;
}

void setBinaryStdio()
{
    version (Windows)
    {
        import core.stdc.stdio : stdin, stdout;
        _setmode(fileno(stdin), _O_BINARY);
        _setmode(fileno(stdout), _O_BINARY);
    }
}

long contentLengthOf(string headers)
{
    foreach (line; headers.splitLines())
    {
        auto eq = line.indexOf(':');
        if (eq < 0)
            continue;
        if (line[0 .. eq].strip.toLower != "content-length")
            continue;
        try
            return to!long(line[eq + 1 .. $].strip);
        catch (Exception)
            return -1;
    }
    return -1;
}

/// Pull one JSON-RPC message from `buf`. Accepts LSP `Content-Length` frames and newline JSON.
bool takeFrame(ref ubyte[] buf, out string message)
{
    if (!buf.length)
        return false;
    if (buf[0] == '{')
    {
        auto s = cast(string) buf;
        auto nl = s.indexOf('\n');
        if (nl < 0)
            return false;
        auto line = s[0 .. nl];
        if (line.length && line[$ - 1] == '\r')
            line = line[0 .. $ - 1];
        message = line.idup;
        buf = buf[nl + 1 .. $].dup;
        return true;
    }
    auto s = cast(string) buf;
    auto sep = s.indexOf("\r\n\r\n");
    if (sep < 0)
        return false;
    auto len = contentLengthOf(s[0 .. sep]);
    if (len < 0)
        return false;
    auto start = sep + 4;
    if (buf.length < start + cast(size_t) len)
        return false;
    message = (cast(string) buf[start .. start + cast(size_t) len]).idup;
    buf = buf[start + cast(size_t) len .. $].dup;
    return true;
}

void writeContentLength(string json)
{
    auto frame = "Content-Length: " ~ json.length.to!string ~ "\r\n\r\n" ~ json;
    stdout.rawWrite(cast(const(ubyte)[]) frame);
    stdout.flush();
}

void writeNdjson(string json)
{
    stdout.rawWrite(cast(const(ubyte)[])(json ~ "\n"));
    stdout.flush();
}

void serveFrames(void delegate(string message) onMessage)
{
    setBinaryStdio();
    ubyte[] buf;
    ubyte[4096] chunk;
    while (true)
    {
        string message;
        if (!takeFrame(buf, message))
        {
            auto got = stdin.rawRead(chunk);
            if (!got.length)
                return;
            buf ~= got;
            continue;
        }
        onMessage(message);
    }
}
