module harness.store;

import harness.closeout : closeoutSystemAddendum, countNonTerminalTasks, defaultCloseout;
import harness.models;
import harness.toolblobs : extractToolEventsFromText, loadPolicy, ToolBlobStore;
import harness.turnstatus : awaitingUserFor, extractTurnStatus, nodeStatusFor, turnStatusSpec;

import std.array : split;
import std.algorithm : canFind, sort, splitter;
import std.array : appender, replace;
import std.conv : to;
import std.datetime : Clock, SysTime;
import std.datetime.timezone : UTC;
import std.exception : enforce;
import std.file : append, dirEntries, exists, mkdirRecurse, readText, SpanMode, write;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.range : empty;
import std.string : strip, toLower;

string utcNow()
{
    return Clock.currTime(UTC()).toISOString();
}

string slugify(string text)
{
    import std.ascii : isAlphaNum;
    string s;
    bool lastDash;
    foreach (c; text.toLower)
    {
        if (isAlphaNum(cast(char) c))
        {
            s ~= c;
            lastDash = false;
        }
        else if (!lastDash && s.length)
        {
            s ~= '-';
            lastDash = true;
        }
    }
    if (s.length && s[$ - 1] == '-')
        s = s[0 .. $ - 1];
    if (s.length > 48)
        s = s[0 .. 48];
    return s.length ? s : "node";
}

struct ChatStore
{
    string root;

    string nodesDir() const @safe { return buildPath(root, "nodes"); }
    string orchDir() const @safe { return buildPath(root, "orchestrator"); }
    string viewsDir() const @safe { return buildPath(root, "views"); }
    string timelineDir() const @safe { return buildPath(root, "timeline"); }
    string graphPath() const @safe { return buildPath(root, "graph.json"); }
    string metaPath() const @safe { return buildPath(orchDir, "meta.jsonl"); }
    string eventsPath() const @safe { return buildPath(orchDir, "events.jsonl"); }
    string turnsPath(string nodeId) const @safe { return buildPath(nodeDir(nodeId), "turns.jsonl"); }

    void ensureLayout()
    {
        foreach (d; [nodesDir, orchDir, viewsDir, timelineDir])
            mkdirRecurse(d);
        if (!exists(metaPath))
            write(metaPath, "");
    }

    GraphIndex loadGraph()
    {
        if (!exists(graphPath))
            return GraphIndex.init;
        return GraphIndex.fromJson(parseJSON(readText(graphPath)));
    }

    void saveGraph(GraphIndex g)
    {
        write(graphPath, g.toJson().toPrettyString() ~ "\n");
    }

    string nodeDir(string nodeId) const @safe
    {
        return buildPath(nodesDir, nodeId);
    }

    NodeRecord loadNode(string nodeId)
    {
        auto path = buildPath(nodeDir(nodeId), "meta.json");
        enforce(exists(path), "unknown node: " ~ nodeId);
        return NodeRecord.fromJson(parseJSON(readText(path)));
    }

    void saveNode(ref NodeRecord node)
    {
        auto nd = nodeDir(node.id);
        mkdirRecurse(nd);
        write(buildPath(nd, "meta.json"), node.toJson().toPrettyString() ~ "\n");
    }

    string[] listNodeIds()
    {
        string[] ids;
        if (!exists(nodesDir))
            return ids;
        foreach (e; dirEntries(nodesDir, SpanMode.shallow))
            if (e.isDir)
                ids ~= e.name;
        sort(ids);
        return ids;
    }

    NodeRecord[] loadAllNodes()
    {
        NodeRecord[] nodes;
        foreach (id; listNodeIds())
            nodes ~= loadNode(id);
        return nodes;
    }

    size_t appendChat(string nodeId, ChatLine line, bool syncTurnStatus = true)
    {
        line.producingAgent.validate();
        import std.exception : enforce;
        enforce(line.eventKind == "message" || line.eventKind == "edit" ||
            line.eventKind == "tool_call" || line.eventKind == "tool_output", "event.kind");
        if (line.role == "assistant" && line.turnStatus == TurnStatus.none && line.eventKind == "message")
        {
            auto parsed = extractTurnStatus(line.text);
            if (parsed.found)
            {
                line.text = parsed.cleanText;
                line.turnStatus = parsed.status;
                if (!line.turnStatusReason.length)
                    line.turnStatusReason = parsed.reason;
            }
        }
        auto nd = nodeDir(nodeId);
        mkdirRecurse(nd);
        auto chatPath = buildPath(nd, "chat.jsonl");
        size_t existing = 0;
        if (exists(chatPath))
        {
            foreach (l; readText(chatPath).splitter('\n'))
                if (l.strip.length)
                    existing++;
        }
        auto at = line.at.length ? line.at : utcNow();
        if ((line.eventKind == "tool_call" || line.eventKind == "tool_output") &&
            !line.toolBlob.present && line.text.length)
        {
            auto policy = loadPolicy(root);
            if ((policy.compressOnCapture || policy.retentionHours == 0) &&
                line.text.length >= policy.minCompressBytes)
            {
                ToolBlobStore tbs = { root: root };
                ToolBlobRef tb;
                tbs.appendBlob(nodeId, line.eventKind == "tool_output", line.text, policy, tb);
                if (tb.codec != "raw" && tb.compressedBytes < tb.rawBytes)
                {
                    line.toolBlob = tb;
                    line.text = "";
                }
            }
        }
        JSONValue rec = JSONValue.emptyObject;
        rec["event_kind"] = JSONValue(line.eventKind);
        if (line.producingAgent.present) rec["producing_agent"] = line.producingAgent.toJson();
        rec["role"] = JSONValue(line.role);
        rec["text"] = JSONValue(line.text);
        rec["tokens"] = JSONValue(line.tokens);
        if (line.toolName.length)
            rec["tool_name"] = JSONValue(line.toolName);
        if (line.toolCallId.length)
            rec["tool_call_id"] = JSONValue(line.toolCallId);
        if (line.toolIsError)
            rec["tool_is_error"] = JSONValue(true);
        if (line.summary.length)
            rec["summary"] = JSONValue(line.summary);
        if (line.toolBlob.present)
            rec["tool_blob"] = line.toolBlob.toJson();
        if (line.turnStatus != TurnStatus.none)
        {
            rec["turn_status"] = JSONValue(cast(string) line.turnStatus);
            if (line.turnStatusReason.length)
                rec["turn_status_reason"] = JSONValue(line.turnStatusReason);
        }
        rec["at"] = JSONValue(at);
        append(chatPath, rec.toString() ~ "\n");
        if (syncTurnStatus && line.role == "assistant" && line.turnStatus != TurnStatus.none)
        {
            setTurnStatus(nodeId, line.turnStatus, line.turnStatusReason);
        }
        else
        {
            auto node = loadNode(nodeId);
            node.lastEventAt = at;
            node.lastTouchedAt = at;
            saveNode(node);
        }
        return existing + 1;
    }

    size_t appendToolCall(string nodeId, string toolName, string toolCallId,
        string inputText, string summary = "", string at = "")
    {
        ChatLine line = ChatLine("assistant", inputText, cast(int) inputText.split.length);
        line.eventKind = "tool_call";
        line.toolName = toolName;
        line.toolCallId = toolCallId;
        line.summary = summary;
        line.at = at;
        return appendChat(nodeId, line, false);
    }

    size_t appendToolOutput(string nodeId, string toolName, string toolCallId,
        string outputText, bool isError = false, string summary = "", string at = "")
    {
        ChatLine line = ChatLine("tool", outputText, cast(int) outputText.split.length);
        line.eventKind = "tool_output";
        line.toolName = toolName;
        line.toolCallId = toolCallId;
        line.toolIsError = isError;
        line.summary = summary;
        line.at = at;
        return appendChat(nodeId, line, false);
    }

    /// Splits embedded `<tool_call>` / `<tool_output>` / `TOOL_CALL:` / `TOOL_OUTPUT:` blocks
    /// out of a model response so main prose stays uncompressed and tool payloads are archived separately.
    size_t[] appendMessageExtractingTools(string nodeId, ChatLine line)
    {
        size_t[] written;
        auto extracted = extractToolEventsFromText(line.text);
        if (extracted.cleanProse.length || !extracted.events.length)
        {
            ChatLine prose = line;
            prose.eventKind = "message";
            prose.text = extracted.cleanProse;
            prose.tokens = cast(int) prose.text.split.length;
            written ~= appendChat(nodeId, prose);
        }
        foreach (ref ev; extracted.events)
        {
            ChatLine tl = ChatLine(ev.eventKind == "tool_output" ? "tool" : "assistant",
                ev.text, cast(int) ev.text.split.length);
            tl.eventKind = ev.eventKind;
            tl.toolName = ev.toolName;
            tl.toolCallId = ev.toolCallId;
            tl.toolIsError = ev.isError;
            tl.producingAgent = line.producingAgent;
            tl.at = line.at;
            written ~= appendChat(nodeId, tl, false);
        }
        return written;
    }

    JSONValue[] readChat(string nodeId, ptrdiff_t limit = -1, bool expandToolBlobs = false)
    {
        JSONValue[] lines;
        auto chatPath = buildPath(nodeDir(nodeId), "chat.jsonl");
        if (!exists(chatPath))
            return lines;
        foreach (l; readText(chatPath).splitter('\n'))
            if (l.strip.length)
                lines ~= parseJSON(l);
        if (limit >= 0 && lines.length > cast(size_t) limit)
            lines = lines[$ - cast(size_t) limit .. $];
        if (expandToolBlobs && lines.length)
        {
            ToolBlobStore tbs = { root: root };
            auto policy = loadPolicy(root);
            lines = tbs.hydrateChatLines(nodeId, lines, policy);
        }
        return lines;
    }

    void appendMetathread(string kind, JSONValue payload)
    {
        JSONValue rec = JSONValue.emptyObject;
        rec["kind"] = JSONValue(kind);
        rec["at"] = JSONValue(utcNow());
        foreach (string k, v; payload.object)
            rec[k] = v;
        append(metaPath, rec.toString() ~ "\n");
    }

    JSONValue[] readMetathread(ptrdiff_t limit = -1)
    {
        JSONValue[] lines;
        if (!exists(metaPath))
            return lines;
        foreach (l; readText(metaPath).splitter('\n'))
            if (l.strip.length)
                lines ~= parseJSON(l);
        if (limit >= 0 && lines.length > cast(size_t) limit)
            lines = lines[$ - cast(size_t) limit .. $];
        return lines;
    }

    NodeRecord initSession(string title = "Session")
    {
        ensureLayout();
        auto graph = loadGraph();
        if (!listNodeIds().empty)
            return loadNode(graph.root);

        auto now = utcNow();
        NodeRecord coord;
        coord.id = "coordinator";
        coord.type = NodeType.coordinator;
        coord.address = nodeDir("coordinator");
        coord.status = NodeStatus.running;
        coord.title = title;
        coord.topic = title;
        coord.summary = "Coordinator for " ~ title;
        coord.createdAt = now;
        coord.lastEventAt = now;
        coord.lastTouchedAt = now;
        coord.gitCloseout = GitCloseout.perNode; // wave-end push owner
        saveNode(coord);
        graph.root = coord.id;
        graph.nodes = JSONValue.emptyObject;
        graph.nodes.object[coord.id] = JSONValue(["type": JSONValue(cast(string) coord.type)]);
        saveGraph(graph);
        JSONValue sum = JSONValue.emptyObject;
        sum["text"] = JSONValue("Harness session started: " ~ title);
        appendMetathread("summary", sum);
        appendChat(coord.id, ChatLine("assistant", "Coordinator online — " ~ title, 12));
        return coord;
    }

    string uniqueId(string base)
    {
        auto graph = loadGraph();
        string candidate = base;
        int n = 2;
        while (candidate in graph.nodes.object)
        {
            candidate = format("%s-%s", base, n);
            n++;
        }
        return candidate;
    }

    NodeRecord spawn(string parentId, NodeType nodeType, string title = "", string topic = "",
        string reason = "", bool disambiguation = false)
    {
        auto parent = loadNode(parentId);
        auto now = utcNow();
        string base = slugify(title.length ? title : (topic.length ? topic : cast(string) nodeType));
        if (disambiguation)
            base = "disambig-" ~ base;
        string nodeId = uniqueId(base);

        NodeRecord child;
        child.id = nodeId;
        child.type = disambiguation ? NodeType.disambiguation : nodeType;
        child.address = nodeDir(nodeId);
        child.spawnedBy = parentId;
        child.status = NodeStatus.idle;
        child.title = title.length ? title : nodeId;
        child.topic = topic.length ? topic : (title.length ? title : nodeId);
        child.summary = reason.length ? reason : ("Spawned from " ~ parentId);
        child.createdAt = now;
        child.lastEventAt = now;
        child.lastTouchedAt = now;

        // Assign before save so meta.json carries close-out for providers / models.
        auto peers = loadAllNodes();
        peers ~= child;
        child.gitCloseout = defaultCloseout(child.type, countNonTerminalTasks(peers));
        saveNode(child);

        // Persist the brief in the child transcript so copied always-on push
        // rules cannot silently win when a provider loads chat.jsonl only.
        appendChat(nodeId, ChatLine("system", closeoutSystemAddendum(child.gitCloseout), 0));

        parent.spawned ~= nodeId;
        parent.lastEventAt = now;
        saveNode(parent);

        auto graph = loadGraph();
        graph.nodes.object[nodeId] = JSONValue([
            "type": JSONValue(cast(string) child.type),
            "spawnedBy": JSONValue(parentId),
        ]);
        saveGraph(graph);

        string marker = format("→ spawned %s `%s`", cast(string) child.type, nodeId);
        if (reason.length)
            marker ~= ": " ~ reason;
        auto lineNo = appendChat(parentId, ChatLine("routing", marker, 0));
        JSONValue sp = JSONValue.emptyObject;
        sp["parent"] = JSONValue(parentId);
        sp["child"] = JSONValue(nodeId);
        sp["type"] = JSONValue(cast(string) child.type);
        sp["parentLine"] = JSONValue(lineNo);
        sp["reason"] = JSONValue(reason);
        appendMetathread("spawn", sp);
        return child;
    }

    NodeRecord setStatus(string nodeId, NodeStatus status, string summary = "")
    {
        auto node = loadNode(nodeId);
        node.status = status;
        if (summary.length)
            node.summary = summary;
        node.lastEventAt = utcNow();
        saveNode(node);
        JSONValue m = JSONValue.emptyObject;
        m["node"] = JSONValue(nodeId);
        m["status"] = JSONValue(cast(string) status);
        m["summary"] = JSONValue(node.summary);
        appendMetathread("summary", m);
        return node;
    }

    NodeRecord setTurnStatus(string nodeId, TurnStatus ts, string reason = "")
    {
        auto node = loadNode(nodeId);
        auto now = utcNow();
        auto spec = turnStatusSpec(ts);
        auto cleanReason = reason.strip;
        if (cleanReason.length > 160)
            cleanReason = cleanReason[0 .. 160];

        node.turnStatus = ts;
        node.turnStatusReason = cleanReason;
        node.turnStatusAt = now;
        node.status = nodeStatusFor(ts);
        node.awaitingUser = awaitingUserFor(ts);
        if (cleanReason.length)
            node.summary = cleanReason;
        else if (!node.summary.length)
            node.summary = spec.label;
        node.lastEventAt = now;
        node.lastTouchedAt = now;
        saveNode(node);

        JSONValue m = JSONValue.emptyObject;
        m["node"] = JSONValue(nodeId);
        m["turnStatus"] = JSONValue(cast(string) ts);
        m["status"] = JSONValue(cast(string) node.status);
        m["reason"] = JSONValue(cleanReason);
        m["awaitingUser"] = JSONValue(node.awaitingUser);
        appendMetathread("turn_status", m);
        return node;
    }

    NodeRecord hideNode(string nodeId, bool hidden = true)
    {
        auto node = loadNode(nodeId);
        node.hidden = hidden;
        saveNode(node);
        return node;
    }

    void appendTurn(string nodeId, JSONValue rec)
    {
        mkdirRecurse(nodeDir(nodeId));
        append(turnsPath(nodeId), rec.toString() ~ "\n");
    }

    JSONValue[] readTurns(string nodeId)
    {
        return readJsonLines(turnsPath(nodeId));
    }

    long appendEvent(string verb, string nodeId, string turnId, string caller, string summary)
    {
        ensureLayout();
        auto lines = readJsonLines(eventsPath);
        long seq = 1;
        if (lines.length && ("seq" in lines[$ - 1]) && lines[$ - 1]["seq"].type == JSONType.integer)
            seq = lines[$ - 1]["seq"].integer + 1;
        JSONValue rec = JSONValue.emptyObject;
        rec["seq"] = JSONValue(seq);
        rec["at"] = JSONValue(utcNow());
        rec["verb"] = JSONValue(verb);
        rec["node"] = JSONValue(nodeId);
        rec["turn"] = JSONValue(turnId);
        rec["caller"] = JSONValue(caller);
        rec["summary"] = JSONValue(summary);
        append(eventsPath, rec.toString() ~ "\n");
        return seq;
    }

    JSONValue[] readEvents(long after, string nodeId, int limit)
    {
        JSONValue[] out_;
        foreach (rec; readJsonLines(eventsPath))
        {
            if ("seq" !in rec || rec["seq"].type != JSONType.integer)
                continue;
            if (rec["seq"].integer <= after)
                continue;
            if (nodeId.length && ("node" !in rec || rec["node"].str != nodeId))
                continue;
            out_ ~= rec;
        }
        if (limit > 0 && out_.length > cast(size_t) limit)
            out_ = out_[$ - cast(size_t) limit .. $];
        return out_;
    }

    bool proposeSpawnFromMessage(string nodeId, string userText, out NodeRecord spawned)
    {
        string lower = userText.toLower;
        string[] markers = [" also ", "also,", "another idea", "separately", "side note", "new topic",
            "while we're at it"];
        bool hit;
        foreach (m; markers)
            if (canFind(lower, m))
                hit = true;
        if (!hit)
            return false;

        if (canFind(lower, " or ") && (canFind(lower, "continue") || canFind(lower, "either")))
        {
            spawned = spawn(nodeId, NodeType.disambiguation, "boundary",
                userText.length > 120 ? userText[0 .. 120] : userText,
                "Mixed continuation + new ideas", true);
            return true;
        }

        spawned = spawn(nodeId, NodeType.discussion,
            userText.length > 40 ? userText[0 .. 40] : userText,
            userText.length > 200 ? userText[0 .. 200] : userText,
            "Model-proposed spawn on drift");
        return true;
    }
}

JSONValue[] readJsonLines(string path)
{
    JSONValue[] lines;
    if (!exists(path))
        return lines;
    foreach (l; readText(path).splitter('\n'))
        if (l.strip.length)
            lines ~= parseJSON(l);
    return lines;
}
