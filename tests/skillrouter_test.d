module harness_skillrouter_test;

import harness.skillrouter;

import std.algorithm : canFind;
import std.conv : to;
import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
import std.math : abs, sqrt;
import std.path : buildPath;
import std.random : uniform;

unittest
{
    auto tmp = buildPath(tempDir, "harness-skillrouter-" ~ uniform(100_000, 999_999).to!string);
    auto skillsDir = buildPath(tmp, "skills");
    auto cachePath = buildPath(tmp, "cache", "index.json");
    mkdirRecurse(skillsDir);
    scope (exit)
        if (exists(tmp))
            rmdirRecurse(tmp);

    void writeSkill(string name, string content)
    {
        auto dir = buildPath(skillsDir, name);
        mkdirRecurse(dir);
        write(buildPath(dir, "SKILL.md"), content);
    }

    writeSkill("service-manager",
        "---\nname: service-manager\ndescription: >-\n  Use for dev/test servers, localhost ports, rundock, SM-1.\n---\n\n# Service Manager\n\n## Starting and Reusing Servers\n\nUse **rundock ensure** and inspect `registry.json`.\n");
    writeSkill("silent-test-shells",
        "---\nname: silent-test-shells\ndescription: >-\n  Use when running tests silently with CREATE_NO_WINDOW and windowsHide.\n---\n\n# Silent Test Shells\n\n## Hidden Subprocess Runners\n\nSuppress flashing console popups during **automated checks**.\n");
    writeSkill("font-project-lock",
        "---\nname: font-project-lock\ndescription: >-\n  Use when pinning fonts in .devcentr/fonts.kdl or Fontsource installs.\n---\n\n# Font Project Lock\n\n## Typography Pins\n\nPrefer local `woff2` preload.\n");
    writeSkill("freecli-cli",
        "---\nname: freecli-cli\ndescription: >-\n  Use when building CLIs with prohelp, help.kdl, arsd.cli, osh-shim.\n---\n\n# FreeCLI CLI\n\n## Command Help\n\nDeclare help in `help.kdl`.\n");

    SkillRouterConfig cfg;
    cfg.skillsDirs = [skillsDir];
    cfg.cachePath = cachePath;
    cfg.topK = 3;

    // 1. Cold build
    auto idx1 = syncSkillIndex(cfg);
    assert(idx1.lastSync.total == 4);
    assert(idx1.lastSync.reindexed == 4);
    assert(idx1.lastSync.unchanged == 0);
    assert(idx1.lastSync.removed == 0);
    assert(exists(cachePath));
    assert(exists(skillVectorsPath(cachePath)));

    auto loadedVecs = loadSkillVectors(cachePath, idx1.skills.length);
    assert(loadedVecs.length == 4);
    foreach (i, ref s; idx1.skills)
    {
        assert(loadedVecs[i].length == SkillEmbedDim);
        double normSq = 0;
        foreach (v; loadedVecs[i])
            normSq += cast(double) v * cast(double) v;
        assert(abs(sqrt(normSq) - 1.0) < 0.02);
        assert(s.synonyms.length > 0);
    }

    // 2. Warm re-sync (0 edits)
    auto idx2 = syncSkillIndex(cfg);
    assert(idx2.lastSync.total == 4);
    assert(idx2.lastSync.reindexed == 0);
    assert(idx2.lastSync.unchanged == 4);
    assert(idx2.lastSync.removed == 0);

    // 3. Per-skill incremental update (edit 1 skill only)
    writeSkill("font-project-lock",
        "---\nname: font-project-lock\ndescription: >-\n  Use when pinning fonts in .devcentr/fonts.kdl, Fontsource, or Variable axes.\n---\n\n# Font Project Lock\n\n## Typography Pins\n\nPrefer local `woff2` preload and variable font axes.\n");
    auto idx3 = syncSkillIndex(cfg);
    assert(idx3.lastSync.total == 4);
    assert(idx3.lastSync.reindexed == 1);
    assert(idx3.lastSync.unchanged == 3);
    assert(idx3.lastSync.reindexedNames == ["font-project-lock"]);

    // 4. Tier-0 fast-path short-circuit on exact literal token (`help.kdl`)
    auto fast = routeSkills("update help.kdl command layout", cfg);
    assert(fast.tier == "synonym_fast_path");
    assert(!fast.vectorRan);
    assert(fast.matches.length >= 1);
    assert(fast.matches[0].name == "freecli-cli");
    assert(fast.envelope.canFind("<retrieved_skills"));
    assert(fast.envelope.canFind("vector_ran=\"false\""));

    // 5. Tier-0 fast-path short-circuit on cached synonym (`localhost` / `preview` / `server`)
    auto synHit = routeSkills("start the dev server on localhost", cfg);
    assert(synHit.tier == "synonym_fast_path");
    assert(!synHit.vectorRan);
    assert(synHit.matches.length >= 1);
    assert(synHit.matches[0].name == "service-manager");

    // 6. Tier-1 vector fallback when fast path is disabled
    SkillRouterConfig vecCfg = cfg;
    vecCfg.noFastPath = true;
    auto vecRes = routeSkills("avoid noisy terminal flashes while verifying software", vecCfg);
    assert(vecRes.tier == "hybrid_vector");
    assert(vecRes.vectorRan);
    assert(vecRes.matches.length >= 1);
    assert(vecRes.matches[0].name == "silent-test-shells");

    // 7. Delete 1 skill and confirm pruning
    rmdirRecurse(buildPath(skillsDir, "freecli-cli"));
    auto idx4 = syncSkillIndex(cfg);
    assert(idx4.lastSync.total == 3);
    assert(idx4.lastSync.removed == 1);
    assert(idx4.lastSync.removedNames == ["freecli-cli"]);

    // 8. Hook adapters (Claude + Cursor)
    auto claudeHook = runSkillHook(`{"prompt":"start preview server on localhost"}`, "claude", cfg);
    assert("hookSpecificOutput" in claudeHook);
    assert(claudeHook["hookSpecificOutput"]["hookEventName"].str == "UserPromptSubmit");
    assert(claudeHook["hookSpecificOutput"]["additionalContext"].str.canFind("service-manager"));

    auto cursorHook = runSkillHook(`{"prompt":"start preview server on localhost"}`, "cursor", cfg);
    assert(cursorHook["continue"].boolean == true);
    assert(cursorHook["additionalContext"].str.canFind("service-manager"));
}

unittest
{
    auto tmp = buildPath(tempDir, "harness-skilldup-" ~ uniform(100_000, 999_999).to!string);
    auto userDir = buildPath(tmp, "user-skills");
    auto nativeDir = buildPath(tmp, "plugins", "cloudflare", "skills");
    auto sharedDir = buildPath(tmp, ".agents", "skills");
    auto cachePath = buildPath(tmp, "cache", "index.json");
    mkdirRecurse(userDir);
    mkdirRecurse(nativeDir);
    mkdirRecurse(sharedDir);
    scope (exit)
        if (exists(tmp))
            rmdirRecurse(tmp);

    void writeSkill(string base, string name, string content)
    {
        auto dir = buildPath(base, name);
        mkdirRecurse(dir);
        write(buildPath(dir, "SKILL.md"), content);
    }

    // 1. Exact same-name across native and shared_agents -> native wins
    writeSkill(nativeDir, "wrangler",
        "---\nname: wrangler\ndescription: >-\n  Use when running wrangler CLI deploys, KV, R2, D1, or Workers configs.\n---\n\n# Wrangler\n");
    writeSkill(sharedDir, "wrangler",
        "---\nname: wrangler\ndescription: >-\n  Use when running wrangler CLI deploys, KV, R2, D1, or Workers configs.\n---\n\n# Wrangler\n");

    // 2. Semantic duplicate with different names across native and shared_agents -> shared_agents suppressed
    auto workersText = "Use when building Cloudflare Workers durable state, queues, alarms, WebSockets, SQLite storage, and wrangler bindings.";
    writeSkill(nativeDir, "workers-guide",
        "---\nname: workers-guide\ndescription: >-\n  " ~ workersText ~ "\n---\n\n# Workers Guide\n");
    writeSkill(sharedDir, "cf-workers-guide",
        "---\nname: cf-workers-guide\ndescription: >-\n  " ~ workersText ~ "\n---\n\n# Workers Guide\n");

    // Verify native > shared_agents
    SkillRouterConfig cfg1;
    cfg1.skillsDirs = [sharedDir, nativeDir];
    cfg1.cachePath = cachePath;
    cfg1.forceSync = true;
    auto idx1 = syncSkillIndex(cfg1);

    bool foundSameName = false;
    bool foundSemantic = false;
    foreach (ref d; idx1.lastSync.duplicates)
    {
        if (d.reason == "same_name" && d.keptName == "wrangler" &&
            d.keptSource == "native" && d.droppedSource == "shared_agents")
            foundSameName = true;
        if (d.reason == "semantic_duplicate" && d.keptName == "workers-guide" &&
            d.droppedName == "cf-workers-guide" && d.keptSource == "native" &&
            d.droppedSource == "shared_agents" && d.similarity >= SemanticDuplicateThreshold)
            foundSemantic = true;
    }
    assert(foundSameName, "Expected native wrangler to beat shared_agents copy");
    assert(foundSemantic, "Expected semantic duplicate cf-workers-guide to be suppressed");
    assert(idx1.lastSync.suppressed >= 1);

    auto q1 = routeSkills("durable state queues alarms websockets wrangler bindings", cfg1);
    foreach (ref m; q1.matches)
        assert(m.name != "cf-workers-guide", "Suppressed duplicate must not appear in matches");

    auto h1 = runSkillHook(`{"prompt":"durable state queues alarms websockets"}`, "cursor", cfg1);
    assert(!h1["additionalContext"].str.canFind("cf-workers-guide"));

    // 3. Surgical user patch: user skill overrides native on same name AND is NEVER suppressed on semantic collision
    writeSkill(userDir, "wrangler",
        "---\nname: wrangler\ndescription: >-\n  Use when running custom patched wrangler CLI deploys, KV, R2, D1, or Workers configs.\n---\n\n# Patched Wrangler\n");
    writeSkill(userDir, "workers-custom",
        "---\nname: workers-custom\ndescription: >-\n  " ~ workersText ~ "\n---\n\n# Workers Guide\n");

    SkillRouterConfig cfg2;
    cfg2.skillsDirs = [userDir, nativeDir, sharedDir];
    cfg2.cachePath = cachePath;
    cfg2.forceSync = true;
    auto idx2 = syncSkillIndex(cfg2);

    bool userWranglerWon = false;
    bool userWorkersKept = false;
    foreach (ref s; idx2.skills)
    {
        if (s.name == "wrangler" && s.sourceKind == "user" && !s.suppressed)
            userWranglerWon = true;
        if (s.name == "workers-custom")
            assert(!s.suppressed, "User skill must never be suppressed");
        if (s.name == "workers-custom" && s.sourceKind == "user" && !s.suppressed)
            userWorkersKept = true;
    }
    assert(userWranglerWon, "User wrangler must win over native and shared_agents");
    assert(userWorkersKept, "User workers-custom must remain active");
}

unittest
{
    auto tmp = buildPath(tempDir, "harness-consumers-" ~ uniform(100_000, 999_999).to!string);
    auto nativeDir = buildPath(tmp, "plugins", "cloudflare", "skills");
    auto sharedDir = buildPath(tmp, ".agents", "skills");
    auto cachePath = buildPath(tmp, "cache", "index.json");
    mkdirRecurse(buildPath(nativeDir, "wrangler"));
    mkdirRecurse(buildPath(sharedDir, "wrangler"));
    write(buildPath(nativeDir, "wrangler", "SKILL.md"),
        "---\nname: wrangler\ndescription: >-\n  Use when running wrangler CLI deploys.\n---\n\n# Wrangler\n");
    write(buildPath(sharedDir, "wrangler", "SKILL.md"),
        "---\nname: wrangler\ndescription: >-\n  Use when running wrangler CLI deploys.\n---\n\n# Wrangler\n");
    scope (exit)
        if (exists(tmp))
            rmdirRecurse(tmp);

    // 1. Register multiple consumers idempotently
    registerSharedConsumer(sharedDir, "cursor", "Cursor Desktop");
    registerSharedConsumer(sharedDir, "opencode", "OpenCode CLI");
    registerSharedConsumer(sharedDir, "cursor", "Cursor Desktop + CLI");
    auto consumers = readSharedConsumers(sharedDir);
    assert(consumers.length == 2);
    assert(consumers[0].name == "cursor");
    assert(consumers[0].note == "Cursor Desktop + CLI");
    assert(consumers[1].name == "opencode");

    // 2. syncSkillIndex auto-signs devcentr-harness and emits consumer-aware suggestion
    SkillRouterConfig cfg;
    cfg.skillsDirs = [nativeDir, sharedDir];
    cfg.cachePath = cachePath;
    cfg.forceSync = true;
    auto idx = syncSkillIndex(cfg);
    assert(idx.lastSync.sharedConsumers.length == 3);

    bool checkedSuggestion = false;
    foreach (ref d; idx.lastSync.duplicates)
    {
        if (d.droppedSource == "shared_agents" && d.droppedName == "wrangler")
        {
            assert(d.suggestion.canFind("Do NOT delete"));
            assert(d.suggestion.canFind("cursor"));
            assert(d.suggestion.canFind("opencode"));
            assert(d.suggestion.canFind("devcentr-harness"));
            checkedSuggestion = true;
        }
    }
    assert(checkedSuggestion, "Expected consumer-aware suggestion protecting shared_agents");

    // 3. Refuse duplicate installs when already present in discovered roots
    auto refused = checkSkillInstall("wrangler", cfg);
    assert(!refused.allowed);
    assert(refused.reason == "already_in_native");

    // 4. Refuse duplicate installs with already_in_shared_agents when provided by shared_agents
    SkillRouterConfig sharedOnlyCfg;
    sharedOnlyCfg.skillsDirs = [sharedDir];
    sharedOnlyCfg.cachePath = buildPath(tmp, "cache", "shared-index.json");
    sharedOnlyCfg.forceSync = true;
    auto sharedRefused = checkSkillInstall("wrangler", sharedOnlyCfg);
    assert(!sharedRefused.allowed);
    assert(sharedRefused.reason == "already_in_shared_agents");

    auto allowed = checkSkillInstall("brand-new-skill", cfg);
    assert(allowed.allowed);
}
