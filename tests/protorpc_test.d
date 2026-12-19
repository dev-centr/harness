module harness.protorpc_test;

import core.thread : Thread;
import core.time : msecs;
import harness.protorpc_service;
import harness.store;
import protorpc.envelope : RpcDispatcher;
import protorpc.router : connect;
import protorpc.transport : registerMemEndpoint, unregisterMemEndpoint;
import std.conv : to;
import std.file : exists, rmdirRecurse, tempDir;
import std.path : buildPath;
import std.process : thisProcessID;

unittest
{
    const root = buildPath(tempDir(), "devcentr-harness-protorpc-ut-" ~ to!string(thisProcessID));
    if (exists(root))
        rmdirRecurse(root);
    scope (exit)
    {
        if (exists(root))
            rmdirRecurse(root);
    }

    ChatStore store = { root: root };
    store.initSession("RPC Test Session");

    auto service = new HarnessRpcService(root);
    auto dispatcher = new RpcDispatcher();
    service.bind(dispatcher);

    // 1. In-memory transport
    const memName = "harness-rpc-ut-" ~ to!string(thisProcessID);
    registerMemEndpoint(memName, dispatcher);
    scope (exit)
        unregisterMemEndpoint(memName);

    auto memClient = new HarnessRpcClient(connect("mem://" ~ memName));
    HarnessHealthResp hr;
    assert(memClient.health(hr).isOk);
    assert(hr.nodeCount == 1);

    HarnessSpawnReq spawnReq = HarnessSpawnReq("coordinator", "task", "rpc-child", "ipc", "test", false);
    HarnessSpawnResp spawnResp;
    assert(memClient.spawn(spawnReq, spawnResp).isOk);
    assert(spawnResp.node.id.length > 0);
    assert(spawnResp.node.title == "rpc-child");

    HarnessSetStatusResp statusResp;
    assert(memClient.setStatus(spawnResp.node.id, "running", "working via protorpc", statusResp).isOk);
    assert(statusResp.node.status == "running");

    HarnessAppendMessageResp msgResp;
    assert(memClient.appendMessage(spawnResp.node.id, "user", "hello from protorpc", msgResp).isOk);
    assert(msgResp.lineNumber == 2);

    HarnessGraphResp graphResp;
    assert(memClient.getGraph(false, graphResp).isOk);
    assert(graphResp.nodes.length == 2);

    version (ProtorpcNoNetwork)
    {
    }
    else
    {
        import protorpc.grpc : GrpcTcpServer;

        // 2. gRPC HTTP/2 cleartext transport
        auto grpcServer = new GrpcTcpServer("127.0.0.1", 0, dispatcher);
        grpcServer.startBackground();
        scope (exit)
            grpcServer.stop();

        auto grpcTr = connect("grpc://127.0.0.1:" ~ to!string(grpcServer.boundPort));
        scope (exit)
            grpcTr.close();
        auto grpcClient = new HarnessRpcClient(grpcTr);
        HarnessHealthResp ghr;
        assert(grpcClient.health(ghr).isOk);
        assert(ghr.nodeCount == 2);

        // 3. Windows Named Pipe via auto:// locality routing
        version (Windows)
        {
            import protorpc.transport : PipeServer;

            const pipeName = "devcentr-harness-ut-" ~ to!string(thisProcessID);
            auto pipeServer = new PipeServer(pipeName, dispatcher);
            pipeServer.startBackground();
            scope (exit)
                pipeServer.stop();
            Thread.sleep(50.msecs);

            auto pipeTr = connect("auto://" ~ pipeName);
            scope (exit)
                pipeTr.close();
            assert(pipeTr.isLocal());
            auto pipeClient = new HarnessRpcClient(pipeTr);
            HarnessGraphResp pgr;
            assert(pipeClient.getGraph(false, pgr).isOk);
            assert(pgr.nodes.length == 2);
        }
    }
}
