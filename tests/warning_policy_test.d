module harness_warning_policy_test;

import harness.warning_policy;

import std.algorithm : canFind;

unittest
{
    // 1. Parse KDL policy (inline + block syntax + comments)
    auto kdl = `
// Repo warning rules
policy "harness-strict" {
  default_action "warn"
  fail_on_new_warning true
  fail_on_error true
  require_changelog true
  changelog_path "CHANGELOG.adoc"

  allow toolchain="d" code="deprecation" file="vendor/*" message="*" reason="Pinned upstream dep"
  block toolchain="cargo" code="unused_must_use" file="src/*" message="*" reason="Ignored Result"
  allow {
    toolchain "ts"
    code "TS6133"
    file "legacy/*"
    reason "Legacy shim"
  }
}
`;
    auto pk = parseWarningPolicy(kdl);
    assert(pk.name == "harness-strict");
    assert(pk.defaultAction == "warn");
    assert(pk.requireChangelog);
    assert(pk.rules.length == 3);
    assert(pk.rules[0].action == "allow" && pk.rules[0].code == "deprecation");
    assert(pk.rules[1].action == "block" && pk.rules[1].toolchain == "cargo");
    assert(pk.rules[2].filePattern == "legacy/*");

    // 2. Parse JSON5 policy (comments + trailing commas)
    auto json5 = `{
  // JSON5 rules
  "name": "json5-policy",
  "default_action": "warn",
  "fail_on_new_warning": true,
  /* block comment */
  "allow": [
    { "toolchain": "d", "code": "deprecation", "file": "vendor/*", "reason": "Upstream", },
  ],
  "block": [
    { "toolchain": "biome", "code": "lint/suspicious/noExplicitAny", "reason": "No any", },
  ],
}`;
    auto pj = parseWarningPolicy(json5);
    assert(pj.name == "json5-policy");
    assert(pj.rules.length == 2);
    assert(pj.rules[0].action == "allow");
    assert(pj.rules[1].action == "block");

    // 3. Diagnostic normalization across D/LDC/DMD, TypeScript, Biome, and Cargo (JSON + text)
    auto mixed = "\x1b[33mvendor/old.d(12,5): Deprecation: function oldFn is deprecated\x1b[0m\r\n" ~
        "source/app.d(44,3): Warning: [W100] unreachable statement\n" ~
        "legacy/old.ts(9,1): warning TS6133: 'tmp' is declared but never used.\n" ~
        "src/core.ts:18:4 - error TS2322: Type 'number' is not assignable to type 'string'.\n" ~
        `{"reason":"compiler-message","message":{"level":"warning","code":{"code":"unused_must_use"},"message":"unused Result","spans":[{"file_name":"src/lib.rs","line_start":22,"column_start":5}]}}` ~ "\n" ~
        "warning[dead_code]: function helper is never used\n" ~
        "  --> src/main.rs:8:4\n" ~
        `{"diagnostics":[{"category":"lint/correctness/noUnusedVariables","severity":"warning","description":"unused var x","location":{"path":{"file":"web/app.ts"},"line":14}}]}` ~ "\n" ~
        "web/fmt.ts:3:2 lint/style/useConst Use const instead\n";

    auto diags = parseDiagnostics(mixed, "auto");
    assert(diags.length == 8);
    assert(diags[0].toolchain == "d" && diags[0].code == "deprecation" && diags[0].file == "vendor/old.d" && diags[0].line == 12);
    assert(diags[1].toolchain == "d" && diags[1].code == "W100" && diags[1].severity == DiagnosticSeverity.warning);
    assert(diags[2].toolchain == "ts" && diags[2].code == "TS6133");
    assert(diags[3].toolchain == "ts" && diags[3].severity == DiagnosticSeverity.error && diags[3].code == "TS2322");
    assert(diags[4].toolchain == "cargo" && diags[4].code == "unused_must_use" && diags[4].file == "src/lib.rs" && diags[4].line == 22);
    assert(diags[5].toolchain == "cargo" && diags[5].code == "dead_code" && diags[5].file == "src/main.rs" && diags[5].line == 8);
    assert(diags[6].toolchain == "biome" && diags[6].code == "lint/correctness/noUnusedVariables" && diags[6].line == 14);
    assert(diags[7].toolchain == "biome" && diags[7].code == "lint/style/useConst" && diags[7].file == "web/fmt.ts");

    // 4. Allowlist filtering + newly introduced warning detection vs baseline + block overrides allow
    auto base = parseDiagnostics("source/app.d(44,3): Warning: [W100] unreachable statement\n", "d");
    BatchGateInput input;
    input.compilerOutput =
        "vendor/old.d(12,5): Deprecation: oldFn is deprecated\n" ~
        "source/app.d(44,3): Warning: [W100] unreachable statement\n" ~
        "source/new.d(7,1): Warning: [W200] implicit narrowing conversion\n";
    input.baseline = base;
    input.changedFiles = ["source/new.d", "CHANGELOG.adoc"];
    input.strict = false;

    auto res = evaluateMicroBatch(pk, input);
    assert(res.passed && !res.batchAborted);
    assert(res.batchState == "committed");
    assert(res.changelogCoupled && !res.changelogMissing);
    assert(res.allowed.length == 1);
    assert(res.newlyIntroduced.length == 1);
    assert(res.newlyIntroduced[0].diagnostic.code == "W200");
    assert(res.actionable.length == 2); // W100 (baseline warn) + W200 (new_warning)
    assert(res.nextTurnInjection.canFind("W200"));
    assert(!res.nextTurnInjection.canFind("oldFn")); // allowlisted noise suppressed from injection

    // Block overrides allow
    auto blockPolicy = parseWarningPolicy(`
policy "override" {
  allow toolchain="d" code="deprecation" file="*" reason="broad allow"
  block toolchain="d" code="deprecation" file="source/core/*" reason="core must stay clean"
}
`);
    auto coreDep = parseDiagnostics("source/core/api.d(5,1): Deprecation: legacy API\n", "d")[0];
    auto dec = explainDiagnostic(blockPolicy, coreDep);
    assert(dec.verdict == "blocked");
    assert(dec.ruleReason == "core must stay clean");

    // 5. Batch-breaker abort on test exception
    BatchGateInput testFail;
    testFail.compilerOutput = "vendor/old.d(12,5): Deprecation: oldFn is deprecated\n";
    testFail.testExitCode = 1;
    testFail.testOutput = "Assertion failure in tests/mailbox_test.d:42";
    testFail.changedFiles = ["CHANGELOG.adoc"];
    auto tfRes = evaluateMicroBatch(pk, testFail);
    assert(!tfRes.passed && tfRes.batchAborted);
    assert(tfRes.batchState == "quarantined");
    assert(tfRes.abortReason == "test_exception");
    assert(tfRes.nextTurnInjection.canFind("Assertion failure"));

    // 6. Strict mode halts on unapproved warning; missing changelog halts when required
    BatchGateInput noCl;
    noCl.changedFiles = ["source/only.d"];
    auto clRes = evaluateMicroBatch(pk, noCl);
    assert(!clRes.passed && clRes.changelogMissing && clRes.abortReason == "missing_changelog");

    BatchGateInput strictWarn;
    strictWarn.compilerOutput = "source/new.d(7,1): Warning: [W200] implicit narrowing conversion\n";
    strictWarn.changedFiles = ["CHANGELOG.adoc"];
    strictWarn.strict = true;
    auto swRes = evaluateMicroBatch(pk, strictWarn);
    assert(!swRes.passed && swRes.batchState == "needs_warning_review");
    assert(swRes.abortReason == "unapproved_warning");
}
