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
