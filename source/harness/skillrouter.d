module harness.skillrouter;

import core.time : MonoTime;
import std.algorithm : canFind, min, sort, startsWith;
import std.array : appender, join, split;
import std.ascii : isAlphaNum, isDigit, isUpper, toLower;
import std.bitmanip : littleEndianToNative, nativeToLittleEndian;
import std.conv : to;
import std.digest : LetterCase, toHexString;
import std.digest.sha : sha256Of;
import std.file : dirEntries, exists, getSize, isDir, isFile, mkdirRecurse, read, readText, rename, SpanMode, timeLastModified, write;
import std.json : JSONType, JSONValue, parseJSON;
import std.math : log, sqrt;
import std.path : baseName, buildPath, dirName;
import std.process : environment;
import std.string : indexOf, strip, toLower;

enum uint SkillEmbedDim = 512;
enum int SkillCacheVersion = 3;
enum uint SkillVectorsMagic = 0x534B5631U; // "SKV1"
enum double FastPathThreshold = 4.5;
enum double HybridMinScore = 1.2;
enum double SemanticDuplicateThreshold = 0.90;
enum double SemanticJaccardThreshold = 0.60;
enum size_t MaxTokensPerSkill = 96;
enum size_t MaxSynonymsPerSkill = 128;

string classifySkillSource(string dirOrPath) @safe pure
{
    auto p = dirOrPath.toLower;
    if (p.canFind("/.agents/skills") || p.canFind("\\.agents\\skills"))
        return "shared_agents";
    if (p.canFind("/plugins/") || p.canFind("\\plugins\\") ||
        p.canFind("/builtin/") || p.canFind("\\builtin\\"))
        return "native";
    return "user";
}

int sourceRank(string sourceKind) @safe @nogc pure nothrow
{
    switch (sourceKind)
    {
    case "user":
        return 3;
    case "native":
        return 2;
    case "shared_agents":
        return 1;
    default:
        return 0;
    }
}

struct SharedConsumer
{
    string name;
    string note;
    string signedAt;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["name"] = JSONValue(name);
        o["note"] = JSONValue(note);
        o["signedAt"] = JSONValue(signedAt);
        return o;
    }
}

struct InstallCheckResult
{
    string skillName;
    bool allowed = true;
    string reason = "not_installed";
    string existingPath;
    string existingSource;
    string message;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["skillName"] = JSONValue(skillName);
        o["allowed"] = JSONValue(allowed);
        o["reason"] = JSONValue(reason);
        o["existingPath"] = JSONValue(existingPath);
        o["existingSource"] = JSONValue(existingSource);
        o["message"] = JSONValue(message);
        return o;
    }
}

string defaultSharedAgentsSkillsDir()
{
    version (Windows)
    {
        auto profile = environment.get("USERPROFILE", "").strip;
        if (profile.length)
            return buildPath(profile, ".agents", "skills");
    }
    else
    {
        auto home = environment.get("HOME", "").strip;
        if (home.length)
            return buildPath(home, ".agents", "skills");
    }
    return buildPath(".agents", "skills");
}

string consumersFilePath(string sharedDir) @safe pure
{
    return buildPath(sharedDir, ".consumers.kdl");
}

SharedConsumer[] readSharedConsumers(string sharedDir)
{
    SharedConsumer[] list;
    if (!sharedDir.length)
        return list;
    auto path = consumersFilePath(sharedDir);
    if (!exists(path) || !isFile(path))
        return list;
    string raw;
    try
        raw = readText(path);
    catch (Exception)
        return list;

    bool inBlock = false;
    SharedConsumer cur;
    foreach (origLine; raw.split('\n'))
    {
        auto line = origLine.strip;
        if (!line.length || line.startsWith("//"))
            continue;
        if (!inBlock)
        {
            if (line.startsWith("consumer "))
            {
                auto rest = line["consumer ".length .. $].strip;
                auto q1 = rest.indexOf('"');
                if (q1 >= 0)
                {
                    auto after = rest[q1 + 1 .. $];
                    auto q2 = after.indexOf('"');
                    if (q2 >= 0)
                    {
                        cur = SharedConsumer.init;
                        cur.name = after[0 .. q2];
                        if (rest.canFind('{') && !rest.canFind('}'))
                            inBlock = true;
                        else if (cur.name.length)
                            list ~= cur;
                    }
                }
            }
        }
        else
        {
            if (line.startsWith("}"))
            {
                if (cur.name.length)
                    list ~= cur;
                cur = SharedConsumer.init;
                inBlock = false;
            }
            else if (line.startsWith("note "))
            {
                cur.note = extractKdlQuoted(line["note ".length .. $].strip);
            }
            else if (line.startsWith("signed_at "))
            {
                cur.signedAt = extractKdlQuoted(line["signed_at ".length .. $].strip);
            }
        }
    }
    return list;
}

SharedConsumer[] registerSharedConsumer(string sharedDir, string consumerName, string note = "")
{
    import std.datetime : Clock;
    import std.datetime.timezone : UTC;

    auto name = consumerName.strip.toLower;
    if (!sharedDir.length || !name.length)
        return readSharedConsumers(sharedDir);
    if (!exists(sharedDir))
        mkdirRecurse(sharedDir);

    auto existing = readSharedConsumers(sharedDir);
    auto nowIso = Clock.currTime(UTC()).toISOString();
    bool found = false;
    foreach (ref c; existing)
    {
        if (c.name.toLower == name)
        {
            if (note.strip.length)
                c.note = note.strip;
            c.signedAt = nowIso;
            found = true;
            break;
        }
    }
    if (!found)
        existing ~= SharedConsumer(name, note.strip, nowIso);
    existing.sort!((a, b) => a.name < b.name);

    auto buf = appender!string;
    buf ~= "// Shared agent skills consumer registry.\n";
    buf ~= "// Agents MUST NOT suggest deleting ~/.agents/skills/ while active consumers are listed below.\n";
    buf ~= "// Sign in with: harness skills register-consumer --name=<harness> [--note=\"...\"]\n\n";
    foreach (ref c; existing)
    {
        buf ~= "consumer \"" ~ escapeKdlString(c.name) ~ "\" {\n";
        if (c.note.length)
            buf ~= "  note \"" ~ escapeKdlString(c.note) ~ "\"\n";
        if (c.signedAt.length)
            buf ~= "  signed_at \"" ~ escapeKdlString(c.signedAt) ~ "\"\n";
        buf ~= "}\n";
    }

    auto path = consumersFilePath(sharedDir);
    auto tmpPath = path ~ ".tmp";
    write(tmpPath, buf.data);
    rename(tmpPath, path);
    return existing;
}

private string extractKdlQuoted(string s) @safe pure
{
    auto q1 = s.indexOf('"');
    if (q1 < 0)
        return s;
    auto rest = s[q1 + 1 .. $];
    auto q2 = rest.indexOf('"');
    if (q2 < 0)
        return rest;
    return rest[0 .. q2];
}

private string escapeKdlString(string s) @safe pure
{
    auto buf = appender!string;
    foreach (c; s)
    {
        if (c == '\\')
            buf ~= "\\\\";
        else if (c == '"')
            buf ~= "\\\"";
        else if (c == '\r' || c == '\n')
            buf ~= ' ';
        else
            buf ~= c;
    }
    return buf.data;
}

private string duplicateSuggestion(
    string keptSource,
    string droppedSource,
    string droppedName,
    string reason,
    const SharedConsumer[] sharedConsumers
)
{
    if (keptSource == "user")
        return "User skill overrides lower-precedence " ~ droppedSource ~
            " copy (presumed surgical patch); keep the user copy and avoid deleting shared ~/.agents/skills/ if other harnesses rely on it.";
    if (droppedSource == "shared_agents")
    {
        if (sharedConsumers.length > 0)
        {
            string[] names;
            foreach (ref c; sharedConsumers)
                names ~= c.name;
            return "Shared skill '" ~ droppedName ~ "' in ~/.agents/skills/ is actively used by [" ~
                names.join(", ") ~ "]. Do NOT delete ~/.agents/skills/; disable the overlapping " ~
                keptSource ~ " plugin instead (or rely on harness deduplication).";
        }
        return "Shared skill '" ~ droppedName ~ "' in ~/.agents/skills/ may be used by other harnesses (Cursor, OpenCode, Codex, Claude). Check ~/.agents/skills/.consumers.kdl and prefer disabling the overlapping " ~
            keptSource ~ " plugin over deleting ~/.agents/skills/.";
    }
    if (reason == "semantic_duplicate")
        return "Near-identical skill detected across sources; keep one canonical copy and disable the redundant " ~ droppedSource ~ " source.";
    return "Duplicate skill name '" ~ droppedName ~ "' detected across sources; disable or remove the redundant " ~ droppedSource ~ " copy.";
}

InstallCheckResult checkSkillInstall(string skillName, const ref SkillRouterConfig cfg)
{
    InstallCheckResult res;
    res.skillName = skillName.strip;
    if (!res.skillName.length)
    {
        res.allowed = false;
        res.reason = "empty_name";
        res.message = "Skill name is required.";
        return res;
    }
    auto idx = syncSkillIndex(cfg);
    auto target = res.skillName.toLower;
    foreach (ref s; idx.skills)
    {
        if (s.name.toLower == target)
        {
            res.allowed = false;
            res.existingPath = s.path;
            res.existingSource = s.sourceKind;
            res.reason = "already_in_" ~ s.sourceKind;
            res.message = "Refusing to install duplicate skill '" ~ res.skillName ~
                "': already provided by " ~ s.sourceKind ~ " at " ~ s.path ~ ".";
            return res;
        }
    }
    // Also check dropped exact-name duplicates in shared_agents just in case
    foreach (ref d; idx.lastSync.duplicates)
    {
        if (d.droppedName.toLower == target)
        {
            res.allowed = false;
            res.existingPath = d.droppedPath;
            res.existingSource = d.droppedSource;
            res.reason = "already_in_" ~ d.droppedSource;
            res.message = "Refusing to install duplicate skill '" ~ res.skillName ~
                "': already provided by " ~ d.droppedSource ~ " at " ~ d.droppedPath ~ ".";
            return res;
        }
    }
    res.allowed = true;
    res.reason = "not_installed";
    res.message = "Skill '" ~ res.skillName ~ "' is not installed in any discovered root.";
    return res;
}

string skillVectorsPath(string cachePath) @safe pure
{
    return cachePath ~ ".vectors.bin";
}

struct SkillRouterConfig
{
    string[] skillsDirs;
    string cachePath;
    int topK = 5;
    string workspaceDir;
    bool noFastPath;
    bool forceSync;
    bool noRegisterConsumer;
    string embedEndpoint;
    string embedModel = "nomic-embed-text";
}

struct CachedSkill
{
    string name;
    string path;
    string sourceKind = "user";
    bool suppressed = false;
    long mtimeHnsecs;
    ulong size;
    string sha256;
    string description;
    string[] tokens;
    string[] synonyms;
    float[] vector;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["name"] = JSONValue(name);
        o["path"] = JSONValue(path);
        o["sourceKind"] = JSONValue(sourceKind);
        o["suppressed"] = JSONValue(suppressed);
        o["mtimeHnsecs"] = JSONValue(mtimeHnsecs);
        o["size"] = JSONValue(size);
        o["sha256"] = JSONValue(sha256);
        o["description"] = JSONValue(description);
        o["tokens"] = toJsonStringArray(tokens);
        o["synonyms"] = toJsonStringArray(synonyms);
        return o;
    }

    static CachedSkill fromJson(const ref JSONValue j)
    {
        CachedSkill s;
        s.name = jsonStr(j, "name");
        s.path = jsonStr(j, "path");
        s.sourceKind = jsonStr(j, "sourceKind");
        if (!s.sourceKind.length)
            s.sourceKind = classifySkillSource(s.path);
        s.suppressed = jsonBool(j, "suppressed");
        s.mtimeHnsecs = jsonLong(j, "mtimeHnsecs");
        s.size = jsonUlong(j, "size");
        s.sha256 = jsonStr(j, "sha256");
        s.description = jsonStr(j, "description");
        s.tokens = jsonStrArray(j, "tokens");
        s.synonyms = jsonStrArray(j, "synonyms");
        return s;
    }
}

struct DuplicateSkillReport
{
    string keptName;
    string keptPath;
    string keptSource;
    string droppedName;
    string droppedPath;
    string droppedSource;
    string reason; // "same_name" | "semantic_duplicate"
    double similarity = 1.0;
    bool identicalContent;
    string suggestion;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["keptName"] = JSONValue(keptName);
        o["keptPath"] = JSONValue(keptPath);
        o["keptSource"] = JSONValue(keptSource);
        o["droppedName"] = JSONValue(droppedName);
        o["droppedPath"] = JSONValue(droppedPath);
        o["droppedSource"] = JSONValue(droppedSource);
        o["reason"] = JSONValue(reason);
        o["similarity"] = JSONValue(similarity);
        o["identicalContent"] = JSONValue(identicalContent);
        o["suggestion"] = JSONValue(suggestion);
        return o;
    }

    static DuplicateSkillReport fromJson(const ref JSONValue j)
    {
        DuplicateSkillReport r;
        r.keptName = jsonStr(j, "keptName");
        r.keptPath = jsonStr(j, "keptPath");
        r.keptSource = jsonStr(j, "keptSource");
        r.droppedName = jsonStr(j, "droppedName");
        r.droppedPath = jsonStr(j, "droppedPath");
        r.droppedSource = jsonStr(j, "droppedSource");
        r.reason = jsonStr(j, "reason");
        r.similarity = jsonDouble(j, "similarity", 1.0);
        r.identicalContent = jsonBool(j, "identicalContent");
        r.suggestion = jsonStr(j, "suggestion");
        return r;
    }
}

struct SyncStats
{
    size_t total;
    size_t reindexed;
    size_t unchanged;
    size_t removed;
    size_t suppressed;
    string[] reindexedNames;
    string[] removedNames;
    DuplicateSkillReport[] duplicates;
    SharedConsumer[] sharedConsumers;
    string cachePath;
    double elapsedMs = 0.0;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["total"] = JSONValue(total);
        o["reindexed"] = JSONValue(reindexed);
        o["unchanged"] = JSONValue(unchanged);
        o["removed"] = JSONValue(removed);
        o["suppressed"] = JSONValue(suppressed);
        o["reindexedNames"] = toJsonStringArray(reindexedNames);
        o["removedNames"] = toJsonStringArray(removedNames);
        JSONValue dupArr = JSONValue.emptyArray;
        foreach (ref d; duplicates)
            dupArr.array ~= d.toJson();
        o["duplicates"] = dupArr;
        JSONValue cArr = JSONValue.emptyArray;
        foreach (ref c; sharedConsumers)
            cArr.array ~= c.toJson();
        o["sharedConsumers"] = cArr;
        o["cachePath"] = JSONValue(cachePath);
        o["elapsedMs"] = JSONValue(elapsedMs);
        return o;
    }
}

struct SkillMatch
{
    string name;
    string path;
    string description;
    double score = 0.0;
    string tier;
    string[] matchedTerms;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["name"] = JSONValue(name);
        o["path"] = JSONValue(path);
        o["description"] = JSONValue(description);
        o["score"] = JSONValue(score);
        o["tier"] = JSONValue(tier);
        o["matchedTerms"] = toJsonStringArray(matchedTerms);
        return o;
    }
}

struct RouteResult
{
    string query;
    string tier = "none";
    bool vectorRan;
    double elapsedMs = 0.0;
    SyncStats sync;
    SkillMatch[] matches;
    string envelope;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["query"] = JSONValue(query);
        o["tier"] = JSONValue(tier);
        o["vectorRan"] = JSONValue(vectorRan);
        o["elapsedMs"] = JSONValue(elapsedMs);
        o["sync"] = sync.toJson();
        JSONValue arr = JSONValue.emptyArray;
        foreach (ref m; matches)
            arr.array ~= m.toJson();
        o["matches"] = arr;
        o["envelope"] = JSONValue(envelope);
        return o;
    }
}

struct SkillIndex
{
    int cacheVersion = SkillCacheVersion;
    CachedSkill[] skills;
    SyncStats lastSync;
}

string defaultSkillCachePath()
{
    auto env = environment.get("HARNESS_SKILL_CACHE", "").strip;
    if (env.length)
        return env;
    version (Windows)
    {
        auto localApp = environment.get("LOCALAPPDATA", "");
        if (localApp.length)
            return buildPath(localApp, "AgentWorkspace", "cache", "skill-router", "index.json");
        auto profile = environment.get("USERPROFILE", ".");
        return buildPath(profile, "AgentWorkspace", "cache", "skill-router", "index.json");
    }
    else
    {
        auto xdg = environment.get("XDG_CACHE_HOME", "");
        if (xdg.length)
            return buildPath(xdg, "dev-centr", "skill-router", "index.json");
        auto home = environment.get("HOME", ".");
        return buildPath(home, ".cache", "dev-centr", "skill-router", "index.json");
    }
}

string[] defaultSkillDirs()
{
    string[] dirs;
    void addIfExists(string p)
    {
        p = p.strip;
        if (!p.length)
            return;
        try
        {
            if (exists(p) && isDir(p) && !dirs.canFind(p))
                dirs ~= p;
        }
        catch (Exception)
        {
        }
    }

    auto envDirs = environment.get("HARNESS_SKILLS_DIR", "").strip;
    if (envDirs.length)
    {
        version (Windows)
            enum char sep = ';';
        else
            enum char sep = ':';
        foreach (part; envDirs.split(sep))
            addIfExists(part);
        if (dirs.length)
            return dirs;
    }

    auto agentRules = environment.get("AGENT_RULES_PATH", "").strip;
    if (agentRules.length)
        addIfExists(buildPath(agentRules, "skills"));

    auto personalRules = environment.get("PERSONAL_AGENT_RULES_PATH", "").strip;
    if (personalRules.length)
        addIfExists(buildPath(personalRules, "skills"));

    auto codeRoot = environment.get("CODE_ROOT", "").strip;
    if (!codeRoot.length)
        codeRoot = environment.get("code", "").strip;
    if (codeRoot.length)
        addIfExists(buildPath(codeRoot, "github.com", "dev-centr", "agent-rules", "skills"));

    version (Windows)
    {
        auto profile = environment.get("USERPROFILE", "").strip;
        if (profile.length)
        {
            // Native plugin skill dirs (rank 2: overrides shared ~/.agents/skills, overridden by user skills)
            auto pluginsRoot = buildPath(profile, ".gemini", "config", "plugins");
            if (exists(pluginsRoot) && isDir(pluginsRoot))
            {
                try
                {
                    foreach (de; dirEntries(pluginsRoot, SpanMode.shallow))
                    {
                        if (de.isDir)
                            addIfExists(buildPath(de.name, "skills"));
                    }
                }
                catch (Exception)
                {
                }
            }
            addIfExists(buildPath(profile, ".agents", "skills"));
        }
    }
    else
    {
        auto home = environment.get("HOME", "").strip;
        if (home.length)
        {
            auto pluginsRoot = buildPath(home, ".gemini", "config", "plugins");
            if (exists(pluginsRoot) && isDir(pluginsRoot))
            {
                try
                {
                    foreach (de; dirEntries(pluginsRoot, SpanMode.shallow))
                    {
                        if (de.isDir)
                            addIfExists(buildPath(de.name, "skills"));
                    }
                }
                catch (Exception)
                {
                }
            }
            addIfExists(buildPath(home, ".agents", "skills"));
        }
    }

    return dirs;
}

SkillIndex syncSkillIndex(const ref SkillRouterConfig cfg)
{
    auto t0 = MonoTime.currTime;
    auto cachePath = cfg.cachePath.length ? cfg.cachePath : defaultSkillCachePath();
    auto vecPath = skillVectorsPath(cachePath);
    auto roots = cfg.skillsDirs.length ? cfg.skillsDirs : defaultSkillDirs();
    auto endpoint = cfg.embedEndpoint.length ? cfg.embedEndpoint : environment.get("HARNESS_EMBED_ENDPOINT", "").strip;

    CachedSkill[string] existing;
    size_t[string] existingPos;
    DuplicateSkillReport[] cachedDuplicates;
    size_t prevCount = 0;
    bool loadedCache = false;
    if (!cfg.forceSync && exists(cachePath) && exists(vecPath))
    {
        try
        {
            auto parsed = parseJSON(readText(cachePath));
            if (parsed.type == JSONType.object && jsonLong(parsed, "cacheVersion") == SkillCacheVersion &&
                jsonLong(parsed, "embedDim") == SkillEmbedDim &&
                "skills" in parsed && parsed["skills"].type == JSONType.array)
            {
                size_t idxPos = 0;
                foreach (item; parsed["skills"].array)
                {
                    auto s = CachedSkill.fromJson(item);
                    if (s.name.length)
                    {
                        existing[s.name] = s;
                        existingPos[s.name] = idxPos;
                    }
                    idxPos++;
                }
                if ("duplicates" in parsed && parsed["duplicates"].type == JSONType.array)
                {
                    foreach (dupItem; parsed["duplicates"].array)
                        cachedDuplicates ~= DuplicateSkillReport.fromJson(dupItem);
                }
                prevCount = idxPos;
                loadedCache = true;
            }
        }
        catch (Exception)
        {
            existing.clear();
            existingPos.clear();
            cachedDuplicates = null;
            prevCount = 0;
            loadedCache = false;
        }
    }

    size_t[string] seenIdx;
    CachedSkill[] nextSkills;
    DuplicateSkillReport[] exactDuplicates;
    SharedConsumer[] sharedConsumers;
    bool[string] seenConsumers;
    SyncStats stats;
    stats.cachePath = cachePath;
    bool dirty = !loadedCache || !exists(cachePath) || !exists(vecPath);
    bool vectorsLoaded = false;
    float[][] existingVectors;

    // Discover & auto-sign active shared_agents roots BEFORE generating duplicate suggestions
    foreach (root; roots)
    {
        if (!exists(root) || !isDir(root))
            continue;
        if (classifySkillSource(root) == "shared_agents")
        {
            SharedConsumer[] rootConsumers;
            if (!cfg.noRegisterConsumer)
            {
                try
                    rootConsumers = registerSharedConsumer(root, "devcentr-harness", "Reads shared skills and suppresses duplicates automatically");
                catch (Exception)
                    rootConsumers = readSharedConsumers(root);
            }
            else
                rootConsumers = readSharedConsumers(root);
            foreach (ref c; rootConsumers)
            {
                if (c.name !in seenConsumers)
                {
                    seenConsumers[c.name] = true;
                    sharedConsumers ~= c;
                }
            }
        }
    }

    void ensureExistingVectorsLoaded()
    {
        if (vectorsLoaded)
            return;
        vectorsLoaded = true;
        if (loadedCache && prevCount > 0)
            existingVectors = loadSkillVectors(cachePath, prevCount);
    }

    foreach (root; roots)
    {
        if (!exists(root) || !isDir(root))
            continue;
        string[] entryPaths;
        try
        {
            foreach (de; dirEntries(root, SpanMode.shallow))
            {
                if (de.isDir)
                    entryPaths ~= de.name;
            }
        }
        catch (Exception)
        {
            continue;
        }
        entryPaths.sort();
        foreach (dirPath; entryPaths)
        {
            auto skillFile = buildPath(dirPath, "SKILL.md");
            if (!exists(skillFile) || !isFile(skillFile))
                continue;
            auto folderName = baseName(dirPath);
            auto srcKind = classifySkillSource(skillFile);

            long mtime = 0;
            ulong sz = 0;
            try
            {
                mtime = timeLastModified(skillFile).stdTime;
                sz = getSize(skillFile);
            }
            catch (Exception)
                continue;

            CachedSkill candidate;
            bool isFromCache = false;

            if (!cfg.forceSync)
            {
                if (auto prev = folderName in existing)
                {
                    if (prev.path == skillFile && prev.mtimeHnsecs == mtime && prev.size == sz)
                    {
                        candidate = *prev;
                        candidate.sourceKind = srcKind;
                        candidate.suppressed = false;
                        isFromCache = true;
                    }
                }
            }

            if (!isFromCache)
            {
                string raw;
                try
                    raw = readText(skillFile);
                catch (Exception)
                    continue;

                auto digest = sha256Of(cast(const(ubyte)[]) raw);
                auto hashHex = toHexString!(LetterCase.lower)(digest).idup;

                string parsedName, parsedDesc, bodyText;
                parseSkillFrontmatter(raw, folderName, parsedName, parsedDesc, bodyText);
                if (!parsedName.length)
                    parsedName = folderName;

                if (!cfg.forceSync)
                {
                    if (auto prev = parsedName in existing)
                    {
                        if (prev.sha256 == hashHex)
                        {
                            candidate = *prev;
                            candidate.path = skillFile;
                            candidate.sourceKind = srcKind;
                            candidate.suppressed = false;
                            candidate.mtimeHnsecs = mtime;
                            candidate.size = sz;
                            isFromCache = true;
                            if (prev.path != skillFile || prev.mtimeHnsecs != mtime || prev.size != sz)
                                dirty = true;
                        }
                    }
                }

                if (!isFromCache)
                {
                    candidate.name = parsedName;
                    candidate.path = skillFile;
                    candidate.sourceKind = srcKind;
                    candidate.suppressed = false;
                    candidate.mtimeHnsecs = mtime;
                    candidate.size = sz;
                    candidate.sha256 = hashHex;
                    candidate.description = parsedDesc;
                    candidate.tokens = extractSkillTokens(parsedName, parsedDesc, bodyText);
                    candidate.synonyms = extractSkillSynonyms(parsedName, parsedDesc, bodyText);
                    candidate.vector = embedSkillText(buildEmbedText(candidate), endpoint, cfg.embedModel);
                }
            }

            // Stage 1: Exact-name collision across roots (user > native > shared_agents)
            if (auto pExistIdx = candidate.name in seenIdx)
            {
                auto current = nextSkills[*pExistIdx];
                auto curRank = sourceRank(current.sourceKind);
                auto incRank = sourceRank(candidate.sourceKind);
                bool sameContent = current.sha256 == candidate.sha256;

                if (incRank > curRank)
                {
                    exactDuplicates ~= DuplicateSkillReport(
                        candidate.name, candidate.path, candidate.sourceKind,
                        current.name, current.path, current.sourceKind,
                        "same_name", 1.0, sameContent,
                        duplicateSuggestion(candidate.sourceKind, current.sourceKind, current.name, "same_name", sharedConsumers)
                    );
                    nextSkills[*pExistIdx] = candidate;
                    if (!isFromCache)
                    {
                        stats.reindexed++;
                        stats.reindexedNames ~= candidate.name;
                    }
                    else
                        stats.unchanged++;
                    dirty = true;
                }
                else
                {
                    exactDuplicates ~= DuplicateSkillReport(
                        current.name, current.path, current.sourceKind,
                        candidate.name, candidate.path, candidate.sourceKind,
                        "same_name", 1.0, sameContent,
                        duplicateSuggestion(current.sourceKind, candidate.sourceKind, candidate.name, "same_name", sharedConsumers)
                    );
                }
                continue;
            }

            seenIdx[candidate.name] = nextSkills.length;
            nextSkills ~= candidate;
            if (isFromCache)
                stats.unchanged++;
            else
            {
                stats.reindexed++;
                stats.reindexedNames ~= candidate.name;
                dirty = true;
            }
        }
    }

    foreach (oldName, _; existing)
    {
        if (oldName !in seenIdx)
        {
            stats.removed++;
            stats.removedNames ~= oldName;
            dirty = true;
        }
    }
    stats.removedNames.sort();
    stats.reindexedNames.sort();
    nextSkills.sort!((a, b) => a.name < b.name);
    stats.total = nextSkills.length;

    DuplicateSkillReport[] allDuplicates;
    if (dirty)
    {
        ensureExistingVectorsLoaded();
        foreach (ref s; nextSkills)
        {
            if (s.vector.length == SkillEmbedDim)
                continue;
            if (auto pIdx = s.name in existingPos)
            {
                if (*pIdx < existingVectors.length && existingVectors[*pIdx].length == SkillEmbedDim)
                {
                    s.vector = existingVectors[*pIdx];
                    continue;
                }
            }
            s.vector = embedSkillText(buildEmbedText(s), endpoint, cfg.embedModel);
        }

        // Reset suppression flags before Stage 2 semantic-aggregate pass
        foreach (ref s; nextSkills)
            s.suppressed = false;
        allDuplicates = exactDuplicates.dup;

        bool[string] distinctSources;
        foreach (ref s; nextSkills)
            distinctSources[s.sourceKind] = true;

        // Stage 2: Semantic-aggregate duplicate check across different sources
        if (distinctSources.length > 1)
        {
            for (size_t i = 0; i < nextSkills.length; i++)
            {
                if (nextSkills[i].suppressed)
                    continue;
                for (size_t j = i + 1; j < nextSkills.length; j++)
                {
                    if (nextSkills[j].suppressed)
                        continue;
                    if (nextSkills[i].sourceKind == nextSkills[j].sourceKind)
                        continue;
                    bool identical = (nextSkills[i].sha256 == nextSkills[j].sha256);
                    auto sim = identical ? 1.0 : cosineSim(nextSkills[i].vector, nextSkills[j].vector);
                    auto jac = identical ? 1.0 : descriptionJaccard(nextSkills[i], nextSkills[j]);
                    if (!identical && (sim < SemanticDuplicateThreshold || jac < SemanticJaccardThreshold))
                        continue;

                    auto ri = sourceRank(nextSkills[i].sourceKind);
                    auto rj = sourceRank(nextSkills[j].sourceKind);
                    if (ri == rj)
                        continue;

                    size_t keeperIdx = ri > rj ? i : j;
                    size_t loserIdx = ri > rj ? j : i;

                    // Surgical user-patch protection: never suppress a user skill
                    if (nextSkills[loserIdx].sourceKind == "user")
                        continue;

                    nextSkills[loserIdx].suppressed = true;
                    allDuplicates ~= DuplicateSkillReport(
                        nextSkills[keeperIdx].name, nextSkills[keeperIdx].path, nextSkills[keeperIdx].sourceKind,
                        nextSkills[loserIdx].name, nextSkills[loserIdx].path, nextSkills[loserIdx].sourceKind,
                        "semantic_duplicate", sim,
                        nextSkills[keeperIdx].sha256 == nextSkills[loserIdx].sha256,
                        duplicateSuggestion(nextSkills[keeperIdx].sourceKind, nextSkills[loserIdx].sourceKind, nextSkills[loserIdx].name, "semantic_duplicate", sharedConsumers)
                    );
                    if (loserIdx == i)
                        break;
                }
            }
        }

        saveSkillCacheAtomic(cachePath, nextSkills, allDuplicates);
    }
    else
    {
        allDuplicates = cachedDuplicates.length ? cachedDuplicates : exactDuplicates;
    }

    size_t supCount = 0;
    foreach (ref s; nextSkills)
        if (s.suppressed)
            supCount++;
    stats.suppressed = supCount;
    stats.duplicates = allDuplicates;
    stats.sharedConsumers = sharedConsumers;
    stats.elapsedMs = elapsedMsSince(t0);

    SkillIndex idx;
    idx.cacheVersion = SkillCacheVersion;
    idx.skills = nextSkills;
    idx.lastSync = stats;
    return idx;
}

RouteResult routeSkills(string query, const ref SkillRouterConfig cfg)
{
    auto t0 = MonoTime.currTime;
    RouteResult res;
    res.query = query.strip;
    auto idx = syncSkillIndex(cfg);
    res.sync = idx.lastSync;

    if (!res.query.length || !idx.skills.length)
    {
        res.elapsedMs = elapsedMsSince(t0);
        return res;
    }

    const topK = cfg.topK > 0 ? cfg.topK : 5;
    auto qLower = res.query.toLower;
    auto qTokens = extractQueryTokens(res.query);
    auto qLiterals = extractQueryLiterals(res.query);
    auto wsBoosts = computeWorkspaceBoosts(cfg.workspaceDir);

    // Precompute document frequencies across cached corpus for IDF weighting
    double[string] idfMap;
    const double nDocs = cast(double) idx.skills.length;
    foreach (ref s; idx.skills)
    {
        bool[string] seen;
        foreach (t; s.tokens)
            seen[t] = true;
        foreach (t; s.synonyms)
            seen[t] = true;
        foreach (t; splitTerms(s.name))
            seen[t] = true;
        foreach (t; splitTerms(s.description))
            seen[t] = true;
        foreach (k, _; seen)
        {
            if (auto p = k in idfMap)
                *p += 1.0;
            else
                idfMap[k] = 1.0;
        }
    }
    foreach (k, ref df; idfMap)
        df = log((nDocs + 1.0) / (df + 0.5)) + 1.0;

    struct Scored
    {
        size_t idx;
        double tier0;
        double wsBoost;
        double finalScore;
        string[] matched;
    }

    Scored[] scores = new Scored[idx.skills.length];
    double maxTier0 = 0.0;

    foreach (i, ref s; idx.skills)
    {
        if (s.suppressed)
        {
            scores[i] = Scored(i, -1.0, 0.0, -1.0, null);
            continue;
        }
        bool[string] tokSet;
        bool[string] nameSet;
        bool[string] descSet;
        bool[string] synSet;
        foreach (t; s.tokens)
            tokSet[t] = true;
        foreach (t; splitTerms(s.name))
            nameSet[t] = true;
        foreach (t; splitTerms(s.description))
            descSet[t] = true;
        foreach (t; s.synonyms)
            synSet[t] = true;

        double sc = 0.0;
        string[] matched;
        void addMatch(string term, double pts)
        {
            sc += pts;
            if (!matched.canFind(term) && matched.length < 10)
                matched ~= term;
        }

        // Exact skill name hit
        if (qLower.canFind(s.name.toLower) && s.name.length >= 4)
            addMatch(s.name, 5.0);

        // Literal tokens (filenames, flags, slash commands, env vars, #issues)
        foreach (lit; qLiterals)
        {
            if (lit in tokSet)
                addMatch(lit, 4.5);
            else if (lit in synSet)
                addMatch(lit, 2.5);
        }

        foreach (qt; qTokens)
        {
            double idf = 1.0;
            if (auto p = qt in idfMap)
                idf = min(*p, 3.0) * 0.6 + 0.4;
            if (qt in tokSet)
                addMatch(qt, 3.2 * idf);
            else if (qt in nameSet)
                addMatch(qt, 3.5 * idf);
            else if (qt in descSet)
                addMatch(qt, 2.5 * idf);
            else if (qt in synSet)
                addMatch(qt, 0.95 * idf);
            else
            {
                auto stem = stemTerm(qt);
                if (stem.length >= 4 && stem in synSet)
                    addMatch(qt, 0.75 * idf);
            }
        }

        double wb = 0.0;
        foreach (k, boost; wsBoosts)
        {
            if (s.name.toLower.canFind(k))
                wb += boost;
        }

        scores[i] = Scored(i, sc, wb, sc + wb, matched);
        if (sc > maxTier0)
            maxTier0 = sc;
    }

    // Tier 0: short-circuit before running vector query if cached synonyms/tokens hit strongly
    if (!cfg.noFastPath && maxTier0 >= FastPathThreshold)
    {
        res.tier = "synonym_fast_path";
        res.vectorRan = false;
        scores.sort!((a, b) => a.finalScore > b.finalScore);
        foreach (ref sc; scores)
        {
            if (res.matches.length >= cast(size_t) topK || sc.finalScore < 1.5 || idx.skills[sc.idx].suppressed)
                break;
            auto s = idx.skills[sc.idx];
            res.matches ~= SkillMatch(s.name, s.path, s.description, sc.finalScore, "synonym_fast_path", sc.matched);
        }
        res.envelope = formatSkillEnvelope(res);
        res.elapsedMs = elapsedMsSince(t0);
        return res;
    }

    // Tier 1: hybrid 512-dim dense vector + lexical fallback (load vectors.bin only on fallback)
    auto endpoint = cfg.embedEndpoint.length ? cfg.embedEndpoint : environment.get("HARNESS_EMBED_ENDPOINT", "").strip;
    auto cachePath = cfg.cachePath.length ? cfg.cachePath : defaultSkillCachePath();
    bool needVectors = false;
    foreach (ref s; idx.skills)
    {
        if (s.vector.length != SkillEmbedDim)
        {
            needVectors = true;
            break;
        }
    }
    if (needVectors)
    {
        auto loadedVecs = loadSkillVectors(cachePath, idx.skills.length);
        foreach (i, ref s; idx.skills)
        {
            if (s.vector.length != SkillEmbedDim && i < loadedVecs.length && loadedVecs[i].length == SkillEmbedDim)
                s.vector = loadedVecs[i];
        }
    }
    auto qVec = embedSkillText(res.query, endpoint, cfg.embedModel);
    res.tier = "hybrid_vector";
    res.vectorRan = true;

    foreach (ref sc; scores)
    {
        if (idx.skills[sc.idx].suppressed)
        {
            sc.finalScore = -1.0;
            continue;
        }
        auto cos = cosineSim(qVec, idx.skills[sc.idx].vector);
        if (cos < 0.0)
            cos = 0.0;
        sc.finalScore = cos * 6.0 + sc.tier0 * 0.75 + sc.wsBoost;
    }
    scores.sort!((a, b) => a.finalScore > b.finalScore);

    foreach (ref sc; scores)
    {
        if (res.matches.length >= cast(size_t) topK || sc.finalScore < HybridMinScore || idx.skills[sc.idx].suppressed)
            break;
        auto s = idx.skills[sc.idx];
        res.matches ~= SkillMatch(s.name, s.path, s.description, sc.finalScore, "hybrid_vector", sc.matched);
    }

    if (!res.matches.length)
        res.tier = "none";
    res.envelope = formatSkillEnvelope(res);
    res.elapsedMs = elapsedMsSince(t0);
    return res;
}

string formatSkillEnvelope(const ref RouteResult res)
{
    if (!res.matches.length)
        return "";
    auto buf = appender!string;
    buf ~= "<retrieved_skills tier=\"" ~ res.tier ~ "\" vector_ran=\"" ~
        (res.vectorRan ? "true" : "false") ~ "\" count=\"" ~ res.matches.length.to!string ~ "\">\n";
    foreach (ref m; res.matches)
    {
        buf ~= "- " ~ m.name ~ " (" ~ m.path ~ "): " ~ m.description ~ "\n";
    }
    buf ~= "</retrieved_skills>";
    return buf.data;
}

JSONValue runSkillHook(string stdinJson, string formatName, SkillRouterConfig cfg)
{
    string prompt;
    string cwd;
    auto trimmed = stdinJson.strip;
    if (trimmed.length)
    {
        try
        {
            auto parsed = parseJSON(trimmed);
            if (parsed.type == JSONType.object)
            {
                prompt = jsonStr(parsed, "prompt");
                if (!prompt.length)
                    prompt = jsonStr(parsed, "text");
                if (!prompt.length)
                    prompt = jsonStr(parsed, "user_prompt");
                cwd = jsonStr(parsed, "cwd");
                if (!cwd.length)
                    cwd = jsonStr(parsed, "workspace");
            }
        }
        catch (Exception)
        {
            prompt = trimmed;
        }
    }
    if (!cfg.workspaceDir.length && cwd.length)
        cfg.workspaceDir = cwd;

    auto res = routeSkills(prompt, cfg);
    auto fmt = formatName.strip.toLower;
    if (fmt == "claude")
    {
        JSONValue inner = JSONValue.emptyObject;
        inner["hookEventName"] = JSONValue("UserPromptSubmit");
        if (res.envelope.length)
            inner["additionalContext"] = JSONValue(res.envelope);
        JSONValue outJson = JSONValue.emptyObject;
        outJson["hookSpecificOutput"] = inner;
        return outJson;
    }
    if (fmt == "cursor")
    {
        JSONValue outJson = JSONValue.emptyObject;
        outJson["continue"] = JSONValue(true);
        if (res.envelope.length)
            outJson["additionalContext"] = JSONValue(res.envelope);
        return outJson;
    }
    return res.toJson();
}

/// Deterministic 256-dim dense projection matching chat-atlas/source/chat_atlas/embedder.d.
float[] embedLocalDense(const(char)[] text) @safe
{
    float[] vec = new float[SkillEmbedDim];
    vec[] = 0f;
    if (!text.length)
    {
        vec[0] = 1.0f;
        return vec;
    }

    void addFeature(ulong h, float w) @safe nothrow
    {
        const slot = cast(size_t)(h & (SkillEmbedDim - 1));
        const sign = ((h >> 8) & 1) ? 1.0f : -1.0f;
        vec[slot] += sign * w;
        const slot2 = cast(size_t)((h >> 16) & (SkillEmbedDim - 1));
        const sign2 = ((h >> 24) & 1) ? 1.0f : -1.0f;
        vec[slot2] += sign2 * (w * 0.5f);
    }

    string[] tokens;
    char[64] tokBuf = void;
    size_t tokLen;

    void flushTok() @safe nothrow
    {
        if (!tokLen)
            return;
        auto tok = tokBuf[0 .. tokLen].idup;
        tokens ~= tok;
        addFeature(hashBytes(tok, 0xA11CE55DUL), 2.4f);

        const stemLen = tok.length > 5 ? 5 : tok.length;
        if (stemLen >= 3)
            addFeature(hashBytes(tok[0 .. stemLen], 0x57E30001UL), 1.6f);

        if (tok.length >= 3)
        {
            foreach (i; 0 .. tok.length - 2)
                addFeature(hashBytes(tok[i .. i + 3], 0x36AA0001UL), 0.7f);
        }
        if (tok.length >= 4)
        {
            foreach (i; 0 .. tok.length - 3)
                addFeature(hashBytes(tok[i .. i + 4], 0x46AA0002UL), 0.85f);
        }
        tokLen = 0;
    }

    foreach (char raw; text)
    {
        char ch = raw;
        if (ch >= 'A' && ch <= 'Z')
            ch = cast(char)(ch + 32);
        const isAlnum = (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || (cast(ubyte) ch >= 0x80);
        if (isAlnum)
        {
            if (tokLen < tokBuf.length)
                tokBuf[tokLen++] = ch;
        }
        else
            flushTok();
    }
    flushTok();

    if (tokens.length >= 2)
    {
        foreach (i; 0 .. tokens.length - 1)
        {
            const h = hashCombine(hashBytes(tokens[i], 0xB16A0001UL), hashBytes(tokens[i + 1], 0xB16A0002UL));
            addFeature(h, 1.8f);
        }
    }

    normalizeVec(vec);
    return vec;
}

float[] embedSkillText(const(char)[] text, string endpoint, string model)
{
    version (ProtorpcNoNetwork)
    {
        return embedLocalDense(text);
    }
    else
    {
        if (endpoint.length)
        {
            auto remote = tryEmbedRemoteSocket(text, endpoint, model);
            if (remote.length == SkillEmbedDim)
                return remote;
        }
        return embedLocalDense(text);
    }
}

double cosineSim(const float[] a, const float[] b) @safe @nogc pure nothrow
{
    if (!a.length || a.length != b.length)
        return 0.0;
    double dot = 0.0;
    double na = 0.0;
    double nb = 0.0;
    foreach (i; 0 .. a.length)
    {
        dot += cast(double) a[i] * cast(double) b[i];
        na += cast(double) a[i] * cast(double) a[i];
        nb += cast(double) b[i] * cast(double) b[i];
    }
    if (na <= 1e-12 || nb <= 1e-12)
        return 0.0;
    return dot / (sqrt(na) * sqrt(nb));
}

private void normalizeVec(float[] vec) @safe nothrow
{
    double sumSq = 0;
    foreach (ref v; vec)
    {
        if (v > 0)
            v = cast(float)(1.0 + log(1.0 + v));
        else if (v < 0)
            v = -cast(float)(1.0 + log(1.0 - v));
        sumSq += cast(double) v * cast(double) v;
    }
    if (sumSq > 1e-12)
    {
        const inv = cast(float)(1.0 / sqrt(sumSq));
        foreach (ref v; vec)
            v *= inv;
    }
    else
        vec[0] = 1.0f;
}

version (ProtorpcNoNetwork) {}
else
{
    private float[] tryEmbedRemoteSocket(const(char)[] text, string endpoint, string model)
    {
        import std.socket : AddressFamily, getAddress, Socket, SocketType, ProtocolType;
        import core.time : msecs;
        import std.socket : SocketOption, SocketOptionLevel;

        if (!endpoint.startsWith("http://"))
            return null;
        auto rest = endpoint["http://".length .. $];
        auto slash = rest.indexOf('/');
        auto hostPort = slash >= 0 ? rest[0 .. slash] : rest;
        auto path = slash >= 0 ? rest[slash .. $] : "/v1/embeddings";
        auto colon = hostPort.indexOf(':');
        auto host = colon >= 0 ? hostPort[0 .. colon] : hostPort;
        ushort port = 80;
        if (colon >= 0)
        {
            try
                port = to!ushort(hostPort[colon + 1 .. $]);
            catch (Exception)
                return null;
        }
        try
        {
            auto addrs = getAddress(host, port);
            if (!addrs.length)
                return null;
            auto sock = new Socket(addrs[0].addressFamily, SocketType.STREAM, ProtocolType.TCP);
            scope (exit)
                sock.close();
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 1500.msecs);
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, 1500.msecs);
            sock.connect(addrs[0]);

            JSONValue bodyJson = JSONValue.emptyObject;
            bodyJson["model"] = JSONValue(model.length ? model : "nomic-embed-text");
            bodyJson["input"] = JSONValue(text.length > 6000 ? text[0 .. 6000].idup : text.idup);
            auto payload = bodyJson.toString();

            auto req = "POST " ~ path ~ " HTTP/1.1\r\n" ~
                "Host: " ~ hostPort ~ "\r\n" ~
                "Content-Type: application/json\r\n" ~
                "Connection: close\r\n" ~
                "Content-Length: " ~ payload.length.to!string ~ "\r\n\r\n" ~ payload;
            sock.send(req);

            auto respBuf = appender!(char[]);
            char[4096] chunk = void;
            for (;;)
            {
                auto n = sock.receive(chunk[]);
                if (n <= 0)
                    break;
                respBuf ~= chunk[0 .. n];
            }
            auto respStr = respBuf.data.idup;
            auto sep = respStr.indexOf("\r\n\r\n");
            if (sep < 0)
                return null;
            auto parsed = parseJSON(respStr[sep + 4 .. $]);
            if (parsed.type == JSONType.object && "data" in parsed &&
                parsed["data"].type == JSONType.array && parsed["data"].array.length)
            {
                auto first = parsed["data"].array[0];
                if ("embedding" in first && first["embedding"].type == JSONType.array)
                {
                    auto emb = first["embedding"].array;
                    if (emb.length >= SkillEmbedDim)
                    {
                        float[] folded = new float[SkillEmbedDim];
                        folded[] = 0f;
                        foreach (i, v; emb)
                        {
                            const val = v.type == JSONType.float_ ? cast(float) v.floating :
                                (v.type == JSONType.integer ? cast(float) v.integer : 0f);
                            folded[i % SkillEmbedDim] += val;
                        }
                        double s = 0;
                        foreach (x; folded)
                            s += cast(double) x * x;
                        if (s > 1e-12)
                        {
                            const inv = cast(float)(1.0 / sqrt(s));
                            foreach (ref x; folded)
                                x *= inv;
                        }
                        return folded;
                    }
                }
            }
        }
        catch (Exception)
        {
        }
        return null;
    }
}

float[][] loadSkillVectors(string cachePath, size_t expectedCount)
{
    auto vecPath = skillVectorsPath(cachePath);
    if (!exists(vecPath))
        return null;
    try
    {
        auto raw = cast(const(ubyte)[]) read(vecPath);
        if (raw.length < 12)
            return null;
        ubyte[4] b0 = raw[0 .. 4];
        ubyte[4] b1 = raw[4 .. 8];
        ubyte[4] b2 = raw[8 .. 12];
        const magic = littleEndianToNative!uint(b0);
        const dim = littleEndianToNative!uint(b1);
        const count = littleEndianToNative!uint(b2);
        if (magic != SkillVectorsMagic || dim != SkillEmbedDim)
            return null;
        if (expectedCount > 0 && count != expectedCount)
            return null;
        const size_t expectedBytes = 12 + cast(size_t) count * cast(size_t) dim * float.sizeof;
        if (raw.length != expectedBytes)
            return null;
        auto vecs = new float[][count];
        size_t off = 12;
        foreach (i; 0 .. count)
        {
            auto v = new float[dim];
            foreach (j; 0 .. dim)
            {
                ubyte[4] fb = raw[off .. off + 4];
                v[j] = littleEndianToNative!float(fb);
                off += 4;
            }
            vecs[i] = v;
        }
        return vecs;
    }
    catch (Exception)
    {
        return null;
    }
}

private void saveSkillCacheAtomic(string cachePath, const CachedSkill[] skills, const DuplicateSkillReport[] duplicates)
{
    auto parent = dirName(cachePath);
    if (parent.length && !exists(parent))
        mkdirRecurse(parent);

    // 1. Write compact binary vectors file first (aligned 1:1 with sorted skills[])
    auto vecPath = skillVectorsPath(cachePath);
    auto vecTmp = vecPath ~ ".tmp";
    const size_t totalBytes = 12 + skills.length * SkillEmbedDim * float.sizeof;
    auto binBuf = new ubyte[totalBytes];
    binBuf[0 .. 4] = nativeToLittleEndian(SkillVectorsMagic);
    binBuf[4 .. 8] = nativeToLittleEndian(SkillEmbedDim);
    binBuf[8 .. 12] = nativeToLittleEndian(cast(uint) skills.length);
    size_t off = 12;
    foreach (ref s; skills)
    {
        foreach (j; 0 .. SkillEmbedDim)
        {
            float val = j < s.vector.length ? s.vector[j] : 0.0f;
            binBuf[off .. off + 4] = nativeToLittleEndian(val);
            off += 4;
        }
    }
    write(vecTmp, binBuf);
    rename(vecTmp, vecPath);

    // 2. Write tiny JSON synonym/metadata index (no float arrays)
    JSONValue root = JSONValue.emptyObject;
    root["cacheVersion"] = JSONValue(SkillCacheVersion);
    root["embedDim"] = JSONValue(SkillEmbedDim);
    JSONValue arr = JSONValue.emptyArray;
    foreach (ref s; skills)
        arr.array ~= s.toJson();
    root["skills"] = arr;
    JSONValue dupArr = JSONValue.emptyArray;
    foreach (ref d; duplicates)
        dupArr.array ~= d.toJson();
    root["duplicates"] = dupArr;

    auto tmpPath = cachePath ~ ".tmp";
    write(tmpPath, root.toString() ~ "\n");
    rename(tmpPath, cachePath);
}

private void parseSkillFrontmatter(string raw, string fallbackName, out string name, out string description, out string bodyText)
{
    name = fallbackName;
    description = "";
    bodyText = raw;

    if (!raw.startsWith("---"))
        return;
    size_t pos = 3;
    if (pos < raw.length && raw[pos] == '\r')
        pos++;
    if (pos < raw.length && raw[pos] == '\n')
        pos++;
    else
        return;

    auto closeIdx = raw[pos .. $].indexOf("\n---");
    if (closeIdx < 0)
        return;
    auto fm = raw[pos .. pos + closeIdx];
    auto afterFence = pos + closeIdx + 4;
    if (afterFence < raw.length && raw[afterFence] == '\r')
        afterFence++;
    if (afterFence < raw.length && raw[afterFence] == '\n')
        afterFence++;
    bodyText = afterFence <= raw.length ? raw[afterFence .. $] : "";

    string[] lines = fm.split('\n');
    for (size_t i = 0; i < lines.length; i++)
    {
        auto line = lines[i];
        if (line.length && line[$ - 1] == '\r')
            line = line[0 .. $ - 1];
        if (line.startsWith("name:"))
        {
            auto v = line["name:".length .. $].strip;
            v = trimQuotes(v);
            if (v.length)
                name = v;
        }
        else if (line.startsWith("description:"))
        {
            auto v = line["description:".length .. $].strip;
            if (v == ">-" || v == ">" || v == "|-" || v == "|")
            {
                string[] parts;
                while (i + 1 < lines.length)
                {
                    auto next = lines[i + 1];
                    if (next.length && next[$ - 1] == '\r')
                        next = next[0 .. $ - 1];
                    if (next.startsWith(" ") || next.startsWith("\t"))
                    {
                        auto piece = next.strip;
                        if (piece.length)
                            parts ~= piece;
                        i++;
                    }
                    else
                        break;
                }
                description = parts.join(" ");
            }
            else
            {
                description = trimQuotes(v);
            }
        }
    }
}

private string trimQuotes(string s) @safe pure
{
    if (s.length >= 2 && ((s[0] == '"' && s[$ - 1] == '"') || (s[0] == '\'' && s[$ - 1] == '\'')))
        return s[1 .. $ - 1];
    return s;
}

private string[] extractSkillTokens(string name, string description, string bodyText)
{
    bool[string] seen;
    string[] outTokens;
    void push(string tok)
    {
        tok = tok.strip.toLower;
        if (tok.length < 2 || tok.length > 64 || isStopword(tok) || (tok in seen))
            return;
        if (outTokens.length >= MaxTokensPerSkill)
            return;
        seen[tok] = true;
        outTokens ~= tok;
    }

    push(name);
    foreach (t; splitTerms(name))
        push(t);
    foreach (lit; extractQueryLiterals(description))
        push(lit);
    foreach (lit; extractBacktickSpans(bodyText))
    {
        if (lit.length <= 48 && !lit.canFind(' ') && !lit.canFind('\n'))
            push(lit);
        else
        {
            foreach (sub; extractQueryLiterals(lit))
                push(sub);
        }
    }
    foreach (lit; extractQueryLiterals(bodyText))
        push(lit);
    return outTokens;
}

private string[] extractSkillSynonyms(string name, string description, string bodyText)
{
    bool[string] seen;
    string[] syns;
    void push(string s)
    {
        s = s.strip.toLower;
        if (s.length < 3 || s.length > 48 || isStopword(s) || (s in seen))
            return;
        if (syns.length >= MaxSynonymsPerSkill)
            return;
        seen[s] = true;
        syns ~= s;
    }

    bool[string] seedTerms;
    void addSeedSource(string text, bool seedGroups)
    {
        foreach (t; splitTerms(text))
        {
            if (t.length >= 3 && !isStopword(t))
            {
                if (seedGroups)
                    seedTerms[t] = true;
                push(t);
                auto st = stemTerm(t);
                if (st.length >= 4)
                {
                    if (seedGroups)
                        seedTerms[st] = true;
                    push(st);
                }
            }
        }
    }

    // Only name + description seed cross-domain synonym groups so incidental body mentions never bleed
    addSeedSource(name, true);
    addSeedSource(description, true);

    // Pull rich domain vocabulary from SKILL.md markdown headings and **bold** spans as plain synonyms only
    foreach (line; bodyText.split('\n'))
    {
        auto tr = line.strip;
        if (tr.startsWith("#"))
        {
            while (tr.length && tr[0] == '#')
                tr = tr[1 .. $];
            addSeedSource(tr.strip, false);
        }
        else
        {
            size_t pos = 0;
            while (pos < tr.length)
            {
                auto sIdx = tr[pos .. $].indexOf("**");
                if (sIdx < 0)
                    break;
                auto start = pos + cast(size_t) sIdx + 2;
                auto eIdx = tr[start .. $].indexOf("**");
                if (eIdx < 0)
                    break;
                auto bold = tr[start .. start + cast(size_t) eIdx];
                if (bold.length <= 48)
                    addSeedSource(bold, false);
                pos = start + cast(size_t) eIdx + 2;
            }
        }
    }

    // Bidirectional expansion using built-in developer domain synonym groups (seeded from name+description only)
    foreach (group; domainSynonymGroups)
    {
        bool hit = false;
        foreach (term; group)
        {
            if (term in seedTerms)
            {
                hit = true;
                break;
            }
        }
        if (hit)
        {
            foreach (term; group)
            {
                push(term);
                auto st = stemTerm(term);
                if (st.length >= 4)
                    push(st);
            }
        }
    }

    // One-way rules: only specific triggers expand to broader/ambiguous terms (never the reverse)
    foreach (rule; directedSynonymRules)
    {
        bool hit = false;
        foreach (trig; rule.triggers)
        {
            if (trig in seedTerms)
            {
                hit = true;
                break;
            }
        }
        if (hit)
        {
            foreach (exp; rule.expansions)
            {
                push(exp);
                auto st = stemTerm(exp);
                if (st.length >= 4)
                    push(st);
            }
        }
    }

    return syns;
}

private string buildEmbedText(const ref CachedSkill s)
{
    auto buf = appender!string;
    // Repeat name & description so core identity isn't diluted by expanded synonym lists
    buf ~= s.name ~ " " ~ s.description ~ " " ~ s.name ~ " " ~ s.description;
    if (s.tokens.length)
    {
        buf ~= " ";
        buf ~= s.tokens.join(" ");
    }
    if (s.synonyms.length)
    {
        buf ~= " ";
        buf ~= s.synonyms.join(" ");
    }
    return buf.data;
}

private double descriptionJaccard(const ref CachedSkill a, const ref CachedSkill b)
{
    bool[string] setA;
    bool[string] setB;
    foreach (t; splitTerms(a.name))
        if (t.length >= 2 && !isStopword(t))
            setA[t] = true;
    foreach (t; splitTerms(a.description))
        if (t.length >= 2 && !isStopword(t))
            setA[t] = true;
    foreach (t; splitTerms(b.name))
        if (t.length >= 2 && !isStopword(t))
            setB[t] = true;
    foreach (t; splitTerms(b.description))
        if (t.length >= 2 && !isStopword(t))
            setB[t] = true;
    if (!setA.length || !setB.length)
        return 0.0;
    size_t inter = 0;
    foreach (k, _; setA)
        if (k in setB)
            inter++;
    size_t uni = setA.length + setB.length - inter;
    return uni ? cast(double) inter / cast(double) uni : 0.0;
}

private string[] extractQueryTokens(string q)
{
    bool[string] seen;
    string[] outToks;
    foreach (t; splitTerms(q))
    {
        if (t.length < 2 || isStopword(t) || (t in seen))
            continue;
        seen[t] = true;
        outToks ~= t;
    }
    return outToks;
}

private string[] extractQueryLiterals(string text)
{
    bool[string] seen;
    string[] outLits;
    void push(string s)
    {
        s = s.strip;
        while (s.length && (s[$ - 1] == '.' || s[$ - 1] == ',' || s[$ - 1] == ';' || s[$ - 1] == ':' || s[$ - 1] == ')' || s[$ - 1] == ']'))
            s = s[0 .. $ - 1];
        while (s.length && (s[0] == '(' || s[0] == '['))
            s = s[1 .. $];
        auto low = s.toLower;
        if (low.length < 2 || low.length > 64 || (low in seen))
            return;
        seen[low] = true;
        outLits ~= low;
    }

    foreach (raw; text.split)
    {
        auto w = raw;
        while (w.length && (w[0] == '"' || w[0] == '\'' || w[0] == '(' || w[0] == '[' || w[0] == '`'))
            w = w[1 .. $];
        while (w.length && (w[$ - 1] == '"' || w[$ - 1] == '\'' || w[$ - 1] == ')' || w[$ - 1] == ']' ||
            w[$ - 1] == '`' || w[$ - 1] == ',' || w[$ - 1] == ';' || w[$ - 1] == ':' || w[$ - 1] == '.'))
            w = w[0 .. $ - 1];
        if (!w.length)
            continue;

        bool isFlag = w.startsWith("--") && w.length >= 4;
        bool isSlash = w.startsWith("/") && w.length >= 3 && !w.startsWith("//");
        bool isIssue = w.canFind('#') && w.length >= 3 && isDigit(w[$ - 1]);
        bool isFile = w.canFind('.') && (
            w.endsWith(".kdl") || w.endsWith(".sdl") || w.endsWith(".json5") || w.endsWith(".json") ||
            w.endsWith(".adoc") || w.endsWith(".md") || w.endsWith(".yml") || w.endsWith(".yaml") ||
            w.endsWith(".cmk") || w.endsWith(".ico") || w.endsWith(".svg") || w.endsWith(".woff2"));
        bool isUpperSnake = w.length >= 4 && w.canFind('_') && allUpperSnake(w);
        bool isHyphenId = w.canFind('-') && w.length >= 5 && !isFlag;

        if (isFlag || isSlash || isIssue || isFile || isUpperSnake || isHyphenId)
            push(w);
    }
    return outLits;
}

private bool endsWith(const(char)[] s, const(char)[] suf) @safe @nogc pure nothrow
{
    if (s.length < suf.length)
        return false;
    return s[$ - suf.length .. $] == suf;
}

private bool allUpperSnake(const(char)[] s) @safe @nogc pure nothrow
{
    bool hasAlpha = false;
    foreach (c; s)
    {
        if (isUpper(c))
            hasAlpha = true;
        else if (!isDigit(c) && c != '_')
            return false;
    }
    return hasAlpha;
}

private string[] extractBacktickSpans(string text)
{
    string[] spans;
    size_t pos = 0;
    while (pos < text.length && spans.length < 64)
    {
        auto startRel = text[pos .. $].indexOf('`');
        if (startRel < 0)
            break;
        auto start = pos + cast(size_t) startRel + 1;
        if (start < text.length && text[start] == '`')
        {
            // Skip fenced code blocks
            auto fenceEnd = text[start .. $].indexOf("```");
            if (fenceEnd < 0)
                break;
            pos = start + cast(size_t) fenceEnd + 3;
            continue;
        }
        auto endRel = text[start .. $].indexOf('`');
        if (endRel < 0)
            break;
        auto span = text[start .. start + cast(size_t) endRel].strip;
        if (span.length >= 2 && span.length <= 64)
            spans ~= span;
        pos = start + cast(size_t) endRel + 1;
    }
    return spans;
}

private string[] splitTerms(string text)
{
    string[] outTerms;
    char[64] buf = void;
    size_t len = 0;
    void flush()
    {
        if (!len)
            return;
        outTerms ~= buf[0 .. len].idup;
        len = 0;
    }
    foreach (char c; text)
    {
        char ch = c;
        if (ch >= 'A' && ch <= 'Z')
            ch = cast(char)(ch + 32);
        if ((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9'))
        {
            if (len < buf.length)
                buf[len++] = ch;
        }
        else
            flush();
    }
    flush();
    return outTerms;
}

private string stemTerm(string t) @safe pure
{
    if (t.length <= 4)
        return t;
    if (t.length > 5 && t[$ - 3 .. $] == "ing")
        return t[0 .. $ - 3];
    if (t.length > 5 && t[$ - 2 .. $] == "ed")
        return t[0 .. $ - 2];
    if (t.length > 5 && t[$ - 2 .. $] == "es")
        return t[0 .. $ - 2];
    if (t.length > 4 && t[$ - 1] == 's')
        return t[0 .. $ - 1];
    return t.length > 5 ? t[0 .. 5] : t;
}

private double[string] computeWorkspaceBoosts(string workspaceDir)
{
    double[string] boosts;
    if (!workspaceDir.length)
        return boosts;
    try
    {
        if (!exists(workspaceDir) || !isDir(workspaceDir))
            return boosts;
        if (exists(buildPath(workspaceDir, "dub.sdl")) || exists(buildPath(workspaceDir, "dub.json")))
        {
            boosts["dub"] = 0.8;
            boosts["d-nogc"] = 0.8;
            boosts["ui-test-probe"] = 0.5;
        }
        if (exists(buildPath(workspaceDir, "antora-playbook.yml")) || exists(buildPath(workspaceDir, "antora.yml")))
        {
            boosts["antora"] = 1.0;
            boosts["glossary"] = 0.5;
            boosts["link-registry"] = 0.5;
        }
        if (exists(buildPath(workspaceDir, "package.json")))
        {
            boosts["web-"] = 0.35;
            boosts["ux-defaults"] = 0.35;
            boosts["view-conformance"] = 0.35;
        }
        if (exists(buildPath(workspaceDir, "installer.kdl")))
        {
            boosts["app-icon"] = 0.7;
            boosts["cli-shims"] = 0.7;
            boosts["package-formats"] = 0.7;
        }
    }
    catch (Exception)
    {
    }
    return boosts;
}

private bool isStopword(const(char)[] w) @safe @nogc pure nothrow
{
    switch (w)
    {
    case "the", "and", "for", "with", "that", "this", "from", "are", "was", "were",
        "been", "being", "have", "has", "had", "not", "but", "can", "will", "would",
        "should", "could", "into", "onto", "about", "over", "under", "also", "then",
        "than", "when", "where", "what", "which", "who", "how", "why", "your", "our",
        "their", "its", "use", "using", "used", "make", "get", "set", "run", "running",
        "all", "any", "one", "two", "only", "more", "less", "just", "like", "very",
        "does", "did", "doing", "want", "need", "keep", "file", "files", "you", "they",
        "it", "is", "on", "in", "at", "to", "of", "by", "as", "an", "be", "or", "no",
        "if", "do", "up", "so", "my", "we", "me", "while", "start", "starting",
        "without", "before", "after", "during", "check", "automated":
        return true;
    default:
        return false;
    }
}

private struct SynonymRule
{
    string[] triggers;
    string[] expansions;
}

private immutable SynonymRule[] directedSynonymRules = [
    SynonymRule(
        ["silent", "silently", "windowshide", "create_no_window"],
        ["console", "terminal", "popup", "popups", "invisible", "flash", "flashes", "flashing", "headless", "subprocess", "hidden"]
    ),
];

private immutable string[][] domainSynonymGroups = [
    ["localhost", "preview", "rundock", "devserver", "listener", "detach"],
    ["commit", "git", "stage", "push", "unpushed", "dirty", "ahead"],
    ["font", "typeface", "typography", "woff2", "fontsource", "foundry", "fouc", "preload"],
    ["icon", "logo", "favicon", "ico", "icns", "svg", "mark", "glyph"],
    ["secret", "token", "credential", "password", "bitwarden", "vault", "rotate", "apikey"],
    ["antora", "asciidoc", "adoc", "playbook", "valentus", "facto"],
    ["benchmark", "smoke", "stress"],
    ["worktree", "worktrees", "parallel-checkout", "prune"],
    ["encoding", "utf8", "mojibake", "bom", "transcode", "garbled", "garbage"],
    ["actions", "workflow", "pr-checks", "event-streams", "poll", "watch"],
    ["semver", "winget", "homebrew", "installer", "msi", "msix", "snap", "flatpak", "nfpm"],
    ["plugin", "mcp", "connector", "marketplace", "utcp"],
    ["modal", "dialog", "popover", "tabbed"],
    ["darkmode", "lightmode", "prefers-color-scheme", "color-theme"],
    ["frontmatter", "skill-sync", "junction", "skills-set"],
    ["scratch", "temp", "temporary", "agentworkspace", "agenttemp", "litter"],
    ["changelog", "release-notes", "changelog-details"],
    ["diagram", "flowchart", "mermaid", "plantuml", "kroki", "graphviz", "sequence"],
    ["email", "mail", "smtp", "fbl", "bounce", "abuse", "postmaster", "followup"],
    ["quota", "delegation", "mixr", "escalate", "council", "askthecouncil"],
    ["ticktick", "todo", "manual", "locked", "ebusy", "approval", "physical"],
    ["truncation", "2047", "truncated", "pathman"],
    ["dlang", "nogc", "tgc", "dub", "phobos", "protorpc", "grpc", "probe"],
    ["seo", "sitemap", "robots", "jsonld", "ssr", "ssg", "crawler", "rss", "atom"],
    ["palette", "swatch", "inspiration", "tailwind", "wabi-sabi"],
    ["skeleton", "shimmer", "spinner", "suspense", "placeholder"],
    ["login", "auth", "signup", "oauth", "signin"],
    ["semver", "bump", "pyproject", "tauri", "csproj"],
    ["cron", "timer", "recurring", "reminder", "routine", "lease"],
];

private ulong hashBytes(const(char)[] s, ulong seed) @safe @nogc pure nothrow
{
    ulong h = 14695981039346656037UL ^ seed;
    foreach (c; s)
    {
        h ^= cast(ubyte) c;
        h *= 1099511628211UL;
    }
    h ^= h >> 33;
    h *= 0xff51afd7ed558ccdUL;
    h ^= h >> 33;
    return h;
}

private ulong hashCombine(ulong a, ulong b) @safe @nogc pure nothrow
{
    ulong h = a ^ (b + 0x9e3779b97f4a7c15UL + (a << 6) + (a >> 2));
    h ^= h >> 30;
    return h;
}

private double elapsedMsSince(MonoTime t0)
{
    auto dur = MonoTime.currTime - t0;
    return cast(double) dur.total!"usecs" / 1000.0;
}

private JSONValue toJsonStringArray(const string[] arr)
{
    JSONValue j = JSONValue.emptyArray;
    foreach (s; arr)
        j.array ~= JSONValue(s);
    return j;
}

private string jsonStr(const ref JSONValue j, string key)
{
    if (j.type == JSONType.object && key in j && j[key].type == JSONType.string)
        return j[key].str;
    return "";
}

private long jsonLong(const ref JSONValue j, string key)
{
    if (j.type == JSONType.object && key in j)
    {
        auto t = j[key].type;
        if (t == JSONType.integer)
            return j[key].integer;
        if (t == JSONType.uinteger)
            return cast(long) j[key].uinteger;
    }
    return 0;
}

private ulong jsonUlong(const ref JSONValue j, string key)
{
    if (j.type == JSONType.object && key in j)
    {
        auto t = j[key].type;
        if (t == JSONType.uinteger)
            return j[key].uinteger;
        if (t == JSONType.integer && j[key].integer >= 0)
            return cast(ulong) j[key].integer;
    }
    return 0;
}

private bool jsonBool(const ref JSONValue j, string key)
{
    if (j.type == JSONType.object && key in j)
    {
        auto t = j[key].type;
        if (t == JSONType.true_)
            return true;
        if (t == JSONType.false_)
            return false;
    }
    return false;
}

private double jsonDouble(const ref JSONValue j, string key, double fallback = 0.0)
{
    if (j.type == JSONType.object && key in j)
    {
        auto t = j[key].type;
        if (t == JSONType.float_)
            return j[key].floating;
        if (t == JSONType.integer)
            return cast(double) j[key].integer;
        if (t == JSONType.uinteger)
            return cast(double) j[key].uinteger;
    }
    return fallback;
}

private string[] jsonStrArray(const ref JSONValue j, string key)
{
    string[] res;
    if (j.type == JSONType.object && key in j && j[key].type == JSONType.array)
    {
        foreach (item; j[key].array)
        {
            if (item.type == JSONType.string)
                res ~= item.str;
        }
    }
    return res;
}
