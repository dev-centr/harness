/// Multi-transport Protobuf RPC service and client for DevCentr Harness (`devcentr.harness.v1.Harness`).
module harness.protorpc_service;

import core.sync.mutex : Mutex;
import harness.mixr : parseNodeStatus, parseNodeType;
import harness.models;
import harness.session : harnessVersion;
import harness.store;
import harness.turnstatus : tryParseTurnStatus;
import protorpc.codec;
import protorpc.envelope;
import protorpc.router;
import protorpc.transport;
import std.conv : to;
import std.stdio : writeln;

// ---------------------------------------------------------------------------
// Protobuf Service Contract (`devcentr.harness.v1.Harness`)
// ---------------------------------------------------------------------------

enum string harnessMethodHealth = "/devcentr.harness.v1.Harness/Health";
enum string harnessMethodGetGraph = "/devcentr.harness.v1.Harness/GetGraph";
enum string harnessMethodSpawn = "/devcentr.harness.v1.Harness/Spawn";
enum string harnessMethodSetStatus = "/devcentr.harness.v1.Harness/SetStatus";
enum string harnessMethodAppendMessage = "/devcentr.harness.v1.Harness/AppendMessage";

version (ProtorpcNoNetwork)
    enum bool harnessRemoteControlEnabled = false;
else
    enum bool harnessRemoteControlEnabled = true;

struct HarnessEmpty
{
    mixin AssertValidProtoSchema!HarnessEmpty;
}

struct HarnessHealthResp
{
    @protoField(1) string version_;
    @protoField(2) string chatRoot;
    @protoField(3) uint nodeCount;
    @protoField(4) bool remoteControlEnabled;

    mixin AssertValidProtoSchema!HarnessHealthResp;
}

struct HarnessNodeMsg
{
    @protoField(1) string id;
    @protoField(2) string type;
    @protoField(3) string address;
    @protoField(4) string status;
    @protoField(5) string summary;
    @protoField(6) string spawnedBy;
    @protoField(7) string title;
    @protoField(8) string topic;
    @protoField(9) string mixrModel;
    @protoField(10) bool hidden;
    @protoField(11) bool awaitingUser;
    @protoField(12) string turnStatus;
    @protoField(13) string turnStatusReason;

    mixin AssertValidProtoSchema!HarnessNodeMsg;
}

struct HarnessGraphReq
{
    @protoField(1) bool includeHidden;

    mixin AssertValidProtoSchema!HarnessGraphReq;
}

struct HarnessGraphResp
{
    @protoField(1) HarnessNodeMsg[] nodes;

    mixin AssertValidProtoSchema!HarnessGraphResp;
}

struct HarnessSpawnReq
{
    @protoField(1) string parentId;
    @protoField(2) string type;
    @protoField(3) string title;
    @protoField(4) string topic;
    @protoField(5) string reason;
    @protoField(6) bool disambiguation;

    mixin AssertValidProtoSchema!HarnessSpawnReq;
}

struct HarnessSpawnResp
{
    @protoField(1) HarnessNodeMsg node;

    mixin AssertValidProtoSchema!HarnessSpawnResp;
}

struct HarnessSetStatusReq
{
    @protoField(1) string nodeId;
    @protoField(2) string status;
    @protoField(3) string summary;
    @protoField(4) string turnStatus;

    mixin AssertValidProtoSchema!HarnessSetStatusReq;
}

struct HarnessSetStatusResp
{
    @protoField(1) HarnessNodeMsg node;

    mixin AssertValidProtoSchema!HarnessSetStatusResp;
}

struct HarnessAppendMessageReq
{
    @protoField(1) string nodeId;
    @protoField(2) string role;
    @protoField(3) string text;

    mixin AssertValidProtoSchema!HarnessAppendMessageReq;
}

struct HarnessAppendMessageResp
{
    @protoField(1) ulong lineNumber;

    mixin AssertValidProtoSchema!HarnessAppendMessageResp;
}

HarnessNodeMsg toProtoNode(const ref NodeRecord n) @safe pure nothrow
{
    HarnessNodeMsg m;
    m.id = n.id;
    m.type = cast(string) n.type;
    m.address = n.address;
    m.status = cast(string) n.status;
    m.summary = n.summary;
    m.spawnedBy = n.spawnedBy;
    m.title = n.title;
    m.topic = n.topic;
    m.mixrModel = n.mixrModel;
    m.hidden = n.hidden;
    m.awaitingUser = n.awaitingUser;
    m.turnStatus = cast(string) n.turnStatus;
    m.turnStatusReason = n.turnStatusReason;
    return m;
}

// ---------------------------------------------------------------------------
// Service Implementation
// ---------------------------------------------------------------------------

/// Mutex-guarded RPC handler exposing a `ChatStore` over `protorpc`.
class HarnessRpcService
{
    private ChatStore store;
    private Mutex lock;

    this(string chatRoot) @trusted
    {
        store.root = chatRoot;
        lock = new Mutex();
    }

    void bind(RpcDispatcher dispatcher) @safe
    {
        registerProto!(HarnessEmpty, HarnessHealthResp)(dispatcher, harnessMethodHealth,
            (const ref HarnessEmpty _, out HarnessHealthResp resp) @trusted {
                synchronized (lock)
                {
                    resp.version_ = harnessVersion;
                    resp.chatRoot = store.root;
                    resp.nodeCount = cast(uint) store.listNodeIds().length;
                    resp.remoteControlEnabled = harnessRemoteControlEnabled;
                }
                return RpcResult.ok();
            });

        registerProto!(HarnessGraphReq, HarnessGraphResp)(dispatcher, harnessMethodGetGraph,
            (const ref HarnessGraphReq req, out HarnessGraphResp resp) @trusted {
                try
                {
                    synchronized (lock)
                    {
                        foreach (n; store.loadAllNodes())
                        {
                            if (!req.includeHidden && n.hidden)
                                continue;
                            resp.nodes ~= toProtoNode(n);
                        }
                    }
                    return RpcResult.ok();
                }
                catch (Exception ex)
                    return RpcResult.err(StatusCode.internal, ex.msg);
            });

        registerProto!(HarnessSpawnReq, HarnessSpawnResp)(dispatcher, harnessMethodSpawn,
            (const ref HarnessSpawnReq req, out HarnessSpawnResp resp) @trusted {
                if (!req.parentId.length || !req.type.length)
                    return RpcResult.err(StatusCode.invalidArgument, "parentId and type are required");
                try
                {
                    synchronized (lock)
                    {
                        auto child = store.spawn(req.parentId, parseNodeType(req.type),
                            req.title, req.topic, req.reason, req.disambiguation);
                        resp.node = toProtoNode(child);
                    }
                    return RpcResult.ok();
                }
                catch (Exception ex)
                    return RpcResult.err(StatusCode.failedPrecondition, ex.msg);
            });

        registerProto!(HarnessSetStatusReq, HarnessSetStatusResp)(dispatcher, harnessMethodSetStatus,
            (const ref HarnessSetStatusReq req, out HarnessSetStatusResp resp) @trusted {
                if (!req.nodeId.length || (!req.status.length && !req.turnStatus.length))
                    return RpcResult.err(StatusCode.invalidArgument, "nodeId and status or turnStatus are required");
                try
                {
                    synchronized (lock)
                    {
                        NodeRecord n;
                        if (req.turnStatus.length)
                        {
                            TurnStatus ts;
                            if (!tryParseTurnStatus(req.turnStatus, ts))
                                return RpcResult.err(StatusCode.invalidArgument, "invalid turnStatus: " ~ req.turnStatus);
                            n = store.setTurnStatus(req.nodeId, ts, req.summary);
                        }
                        else
                        {
                            n = store.setStatus(req.nodeId, parseNodeStatus(req.status), req.summary);
                        }
                        resp.node = toProtoNode(n);
                    }
                    return RpcResult.ok();
                }
                catch (Exception ex)
                    return RpcResult.err(StatusCode.notFound, ex.msg);
            });

        registerProto!(HarnessAppendMessageReq, HarnessAppendMessageResp)(dispatcher, harnessMethodAppendMessage,
            (const ref HarnessAppendMessageReq req, out HarnessAppendMessageResp resp) @trusted {
                if (!req.nodeId.length || !req.text.length)
                    return RpcResult.err(StatusCode.invalidArgument, "nodeId and text are required");
                try
                {
                    import std.array : split;

                    const role = req.role.length ? req.role : "user";
                    synchronized (lock)
                    {
                        auto lineNo = store.appendChat(req.nodeId,
                            ChatLine(role, req.text, cast(int) req.text.split.length));
                        resp.lineNumber = lineNo;
                    }
                    return RpcResult.ok();
                }
                catch (Exception ex)
                    return RpcResult.err(StatusCode.notFound, ex.msg);
            });
    }
}

// ---------------------------------------------------------------------------
// Typed Client
// ---------------------------------------------------------------------------

/// Typed Protobuf client for `devcentr.harness.v1.Harness`.
class HarnessRpcClient
{
    private RpcClientTransport transport;

    this(RpcClientTransport transport) @safe pure nothrow
    {
        this.transport = transport;
    }

    RpcResult health(out HarnessHealthResp resp) @safe
    {
        HarnessEmpty req;
        return callProto!(HarnessEmpty, HarnessHealthResp)(transport, harnessMethodHealth, req, resp);
    }

    RpcResult getGraph(bool includeHidden, out HarnessGraphResp resp) @safe
    {
        HarnessGraphReq req;
        req.includeHidden = includeHidden;
        return callProto!(HarnessGraphReq, HarnessGraphResp)(transport, harnessMethodGetGraph, req, resp);
    }

    RpcResult spawn(const HarnessSpawnReq req, out HarnessSpawnResp resp) @safe
    {
        return callProto!(HarnessSpawnReq, HarnessSpawnResp)(transport, harnessMethodSpawn, req, resp);
    }

    RpcResult setStatus(string nodeId, string status, string summary, out HarnessSetStatusResp resp, string turnStatus = "") @safe
    {
        HarnessSetStatusReq req;
        req.nodeId = nodeId;
        req.status = status;
        req.summary = summary;
        req.turnStatus = turnStatus;
        return callProto!(HarnessSetStatusReq, HarnessSetStatusResp)(transport, harnessMethodSetStatus, req, resp);
    }

    RpcResult appendMessage(string nodeId, string role, string text, out HarnessAppendMessageResp resp) @safe
    {
        HarnessAppendMessageReq req;
        req.nodeId = nodeId;
        req.role = role;
        req.text = text;
        return callProto!(HarnessAppendMessageReq, HarnessAppendMessageResp)(transport, harnessMethodAppendMessage, req, resp);
    }
}

// ---------------------------------------------------------------------------
// Blocking Server Entrypoint
// ---------------------------------------------------------------------------

/// Serve `HarnessRpcService` over `pipe://`, `unix://`, `tcp://`, or `grpc://`.
int serveHarnessRpc(string chatRoot, string listenUri) @trusted
{
    import std.stdio : stderr;

    version (ProtorpcNoNetwork)
    {
        stderr.writeln("rpc-serve is disabled in this minimal build (ProtorpcNoNetwork).");
        return 1;
    }
    else
    {
        import protorpc.grpc : GrpcTcpServer;

        const uri = parseEndpointUri(listenUri);
        if (!uri.valid)
        {
            stderr.writeln("Invalid listen URI: ", listenUri);
            return 1;
        }

        auto service = new HarnessRpcService(chatRoot);
        auto dispatcher = new RpcDispatcher();
        service.bind(dispatcher);

        final switch (uri.kind)
        {
        case TransportKind.namedPipe:
            version (Windows)
            {
                auto srv = new PipeServer(uri.target, dispatcher);
                writeln("harness rpc-serve listening on pipe://", uri.target, " chat_root=", chatRoot);
                srv.startBackground();
                scope (exit) srv.stop();
                import core.thread : Thread;
                import core.time : msecs;
                for (;;)
                    Thread.sleep(250.msecs);
            }
            else
            {
                stderr.writeln("pipe:// is only supported on Windows.");
                return 1;
            }

        case TransportKind.unixSocket:
            version (Posix)
            {
                auto srv = new UnixServer(uri.target, dispatcher);
                writeln("harness rpc-serve listening on unix://", uri.target, " chat_root=", chatRoot);
                for (;;)
                    srv.serveOne();
            }
            else
            {
                stderr.writeln("unix:// is only supported on POSIX systems.");
                return 1;
            }

        case TransportKind.tcp:
            auto srv = new TcpRpcServer(uri.target, uri.port, dispatcher);
            scope (exit) srv.stop();
            writeln("harness rpc-serve listening on tcp://", uri.target, ":", srv.boundPort, " chat_root=", chatRoot);
            for (;;)
                srv.serveOne();

        case TransportKind.grpc:
            auto srv = new GrpcTcpServer(uri.target, uri.port, dispatcher);
            scope (exit) srv.stop();
            writeln("harness rpc-serve listening on grpc://", uri.target, ":", srv.boundPort, " chat_root=", chatRoot);
            for (;;)
                srv.serveOne();

        case TransportKind.mem:
        case TransportKind.auto_:
            stderr.writeln("Specify an explicit listener scheme: pipe://, unix://, tcp://, or grpc://");
            return 1;
        }
    }
}
