module harness.warning_policy;

import std.algorithm : canFind, endsWith, startsWith;
import std.array : appender, join, split;
import std.ascii : isAlphaNum, isDigit;
import std.conv : to;
import std.file : exists, readText;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : extension;
import std.string : indexOf, lastIndexOf, strip, toLower;

/// Normalized compiler/linter diagnostic severity.
enum DiagnosticSeverity : string
{
    info = "info",
    warning = "warning",
    error = "error",
    fatal = "fatal",
}

/// Normalized diagnostic emitted by D (LDC/DMD), TypeScript, Biome, or Cargo/rustc.
struct Diagnostic
{
    string toolchain;
    string code;
    string file;
    int line;
    int column;
    string message;
    DiagnosticSeverity severity = DiagnosticSeverity.warning;
    string raw;

    string fingerprint() const @safe pure
    {
        auto normFile = normalizeDiagPath(file);
        auto normCode = code.strip.toLower;
        auto normMsg = message.strip;
        if (normMsg.length > 120)
            normMsg = normMsg[0 .. 120];
        return toolchain.toLower ~ "|" ~ cast(string) severity ~ "|" ~ normCode ~ "|" ~ normFile ~ "|" ~ normMsg;
    }

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["toolchain"] = JSONValue(toolchain);
        o["code"] = JSONValue(code);
        o["file"] = JSONValue(file);
        o["line"] = JSONValue(line);
        if (column > 0)
            o["column"] = JSONValue(column);
        o["message"] = JSONValue(message);
        o["severity"] = JSONValue(cast(string) severity);
        o["fingerprint"] = JSONValue(fingerprint());
        return o;
    }

    static Diagnostic fromJson(JSONValue j)
    {
        Diagnostic d;
        if (j.type != JSONType.object)
            return d;
        d.toolchain = jStr(j, "toolchain", "generic");
        d.code = jStr(j, "code");
        d.file = jStr(j, "file");
        d.line = cast(int) jLong(j, "line", 0);
        d.column = cast(int) jLong(j, "column", 0);
        d.message = jStr(j, "message");
        d.severity = parseSeverity(jStr(j, "severity", "warning"));
        d.raw = jStr(j, "raw");
        return d;
    }
}

/// One deterministic warning policy rule (`allow`, `block`, or `require_signoff`).
struct WarningRule
{
    string action = "allow"; // allow | block | require_signoff
    string toolchain = "*";
    string code = "*";
    string filePattern = "*";
    string messagePattern = "*";
    string reason;

    bool matches(const ref Diagnostic d) const @safe pure
    {
        if (toolchain.length && toolchain != "*" && !globMatch(d.toolchain.toLower, toolchain.toLower))
            return false;
        if (code.length && code != "*" && !globMatch(d.code.toLower, code.toLower))
            return false;
        if (filePattern.length && filePattern != "*" && !globMatch(normalizeDiagPath(d.file).toLower, normalizeDiagPath(filePattern).toLower))
            return false;
        if (messagePattern.length && messagePattern != "*" && !globMatch(d.message.toLower, messagePattern.toLower))
            return false;
        return true;
    }

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["action"] = JSONValue(action);
        o["toolchain"] = JSONValue(toolchain);
        o["code"] = JSONValue(code);
        o["file"] = JSONValue(filePattern);
        o["message"] = JSONValue(messagePattern);
        if (reason.length)
            o["reason"] = JSONValue(reason);
        return o;
    }
}

/// Declarative per-repo/per-toolchain warning policy loaded from KDL or JSON5/JSON.
struct WarningPolicy
{
    string name = "default";
    string defaultAction = "warn"; // allow | warn | block
    bool failOnNewWarning = true;
    bool failOnError = true;
    bool requireChangelog;
    string changelogPath = "CHANGELOG.adoc";
    WarningRule[] rules;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["name"] = JSONValue(name);
        o["default_action"] = JSONValue(defaultAction);
        o["fail_on_new_warning"] = JSONValue(failOnNewWarning);
        o["fail_on_error"] = JSONValue(failOnError);
        o["require_changelog"] = JSONValue(requireChangelog);
        o["changelog_path"] = JSONValue(changelogPath);
        JSONValue ra = JSONValue.emptyArray;
        foreach (ref r; rules)
            ra.array ~= r.toJson();
        o["rules"] = ra;
        return o;
    }
}

/// Policy verdict assigned to one normalized diagnostic.
struct WarningDecision
{
    Diagnostic diagnostic;
    string verdict; // allowed | actionable | blocked | error | new_warning
    bool isNew;
    string ruleAction;
    string ruleReason;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["diagnostic"] = diagnostic.toJson();
        o["verdict"] = JSONValue(verdict);
        o["is_new"] = JSONValue(isNew);
        if (ruleAction.length)
            o["rule_action"] = JSONValue(ruleAction);
        if (ruleReason.length)
            o["rule_reason"] = JSONValue(ruleReason);
        return o;
    }
}

/// Input bundle for a worker incremental micro-batch gate evaluation.
struct BatchGateInput
{
    string compilerOutput;
    string toolchainHint = "auto";
    bool testFailed;
    int testExitCode;
    string testOutput;
    Diagnostic[] baseline;
    string[] changedFiles;
    string changelogNote;
    bool strict;
}

/// Gate evaluation result determining commit vs. quarantine and next-turn prompt injection.
struct BatchGateResult
{
    bool passed;
    bool batchAborted;
    string batchState; // committed | quarantined | needs_warning_review
    string abortReason;
    bool changelogCoupled;
    bool changelogMissing;
    string changelogNote;
    WarningDecision[] allowed;
    WarningDecision[] actionable;
    WarningDecision[] blocked;
    WarningDecision[] errors;
    WarningDecision[] newlyIntroduced;
    string nextTurnInjection;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["passed"] = JSONValue(passed);
        o["batch_aborted"] = JSONValue(batchAborted);
        o["batch_state"] = JSONValue(batchState);
        if (abortReason.length)
            o["abort_reason"] = JSONValue(abortReason);
        o["changelog_coupled"] = JSONValue(changelogCoupled);
        o["changelog_missing"] = JSONValue(changelogMissing);
        if (changelogNote.length)
            o["changelog_note"] = JSONValue(changelogNote);
        o["allowed"] = decisionsJson(allowed);
        o["actionable"] = decisionsJson(actionable);
        o["blocked"] = decisionsJson(blocked);
        o["errors"] = decisionsJson(errors);
        o["newly_introduced"] = decisionsJson(newlyIntroduced);
        o["allowed_count"] = JSONValue(cast(long) allowed.length);
        o["actionable_count"] = JSONValue(cast(long) actionable.length);
        o["blocked_count"] = JSONValue(cast(long) blocked.length);
        o["error_count"] = JSONValue(cast(long) errors.length);
        o["new_warning_count"] = JSONValue(cast(long) newlyIntroduced.length);
        o["next_turn_injection"] = JSONValue(nextTurnInjection);
        return o;
    }
}

/// Starter KDL warning policy written by `harness warning-policy init`.
string defaultWarningPolicyKdl() @safe pure
{
    return `// Declarative deterministic warning policy for worker micro-batches.
// Warning filtering lives in harness code, never in model weights/post-training.
policy "repo-default" {
  default_action "warn"
  fail_on_new_warning true
  fail_on_error true
  require_changelog false
  changelog_path "CHANGELOG.adoc"

  // Example allowlist: known benign upstream deprecation
  // allow toolchain="d" code="deprecation" file="vendor/*" message="*" reason="Pinned upstream dependency"

  // Example blocklist: disallow unchecked deprecations or dead code in core modules
  // block toolchain="cargo" code="unused_must_use" file="src/*" message="*" reason="Ignored Result risks silent failure"
  // require_signoff toolchain="ts" code="TS6133" file="*" message="*" reason="Confirm unused binding before commit"
}
`;
}

/// Loads a warning policy from disk (`.kdl`, `.json5`, or `.json`).
WarningPolicy loadWarningPolicyFile(string path)
{
    if (!path.length || !exists(path))
        return WarningPolicy.init;
    auto text = readText(path);
    auto ext = extension(path).toLower;
    if (ext == ".json" || ext == ".json5")
        return parseWarningPolicyJson5(text);
    return parseWarningPolicy(text);
}

/// Parses a warning policy string, auto-detecting JSON5/JSON vs. KDL.
WarningPolicy parseWarningPolicy(string text)
{
    auto t = text.strip;
    if (!t.length)
        return WarningPolicy.init;
    if (t[0] == '{')
        return parseWarningPolicyJson5(t);
    return parseWarningPolicyKdl(t);
}

/// Parses JSON or JSON5 warning policy (`//`, `/* */` comments, trailing commas allowed).
WarningPolicy parseWarningPolicyJson5(string text)
{
    auto cleaned = stripJson5(text);
    auto j = parseJSON(cleaned);
    WarningPolicy p;
    if (j.type != JSONType.object)
        return p;
    p.name = jStr(j, "name", "default");
    p.defaultAction = jStr(j, "default_action", jStr(j, "defaultAction", "warn")).toLower;
    p.failOnNewWarning = jBool(j, "fail_on_new_warning", jBool(j, "failOnNewWarning", true));
    p.failOnError = jBool(j, "fail_on_error", jBool(j, "failOnError", true));
    p.requireChangelog = jBool(j, "require_changelog", jBool(j, "requireChangelog", false));
    p.changelogPath = jStr(j, "changelog_path", jStr(j, "changelogPath", "CHANGELOG.adoc"));

    if ("rules" in j.object && j["rules"].type == JSONType.array)
    {
        foreach (rj; j["rules"].array)
            if (rj.type == JSONType.object)
                p.rules ~= parseJsonRule(rj, jStr(rj, "action", "allow"));
    }
    foreach (key; ["allow", "block", "require_signoff"])
    {
        if (key in j.object && j[key].type == JSONType.array)
        {
            foreach (rj; j[key].array)
                if (rj.type == JSONType.object)
                    p.rules ~= parseJsonRule(rj, key);
        }
    }
    return p;
}

/// Parses declarative KDL warning policy.
WarningPolicy parseWarningPolicyKdl(string text)
{
    WarningPolicy p;
    bool inRuleBlock;
    WarningRule curRule;

    foreach (origLine; text.split('\n'))
    {
        auto line = stripKdlComment(origLine).strip;
        if (!line.length)
            continue;

        if (inRuleBlock)
        {
            if (line.startsWith("}"))
            {
                p.rules ~= curRule;
                curRule = WarningRule.init;
                inRuleBlock = false;
                continue;
            }
            applyKdlRuleField(curRule, line);
            continue;
        }

        if (line.startsWith("policy "))
        {
            auto rest = line["policy ".length .. $].strip;
            auto q = firstQuoted(rest);
            if (q.length)
                p.name = q;
            continue;
        }
        if (line == "}" || line == "{")
            continue;

        if (line.startsWith("default_action "))
            p.defaultAction = kdlScalarValue(line["default_action ".length .. $]).toLower;
        else if (line.startsWith("fail_on_new_warning "))
            p.failOnNewWarning = kdlBoolValue(line["fail_on_new_warning ".length .. $], true);
        else if (line.startsWith("fail_on_error "))
            p.failOnError = kdlBoolValue(line["fail_on_error ".length .. $], true);
        else if (line.startsWith("require_changelog "))
            p.requireChangelog = kdlBoolValue(line["require_changelog ".length .. $], false);
        else if (line.startsWith("changelog_path "))
            p.changelogPath = kdlScalarValue(line["changelog_path ".length .. $]);
        else if (line.startsWith("allow") || line.startsWith("block") || line.startsWith("require_signoff"))
        {
            auto sp = line.indexOf(' ');
            auto brace = line.indexOf('{');
            string action = sp >= 0 ? line[0 .. sp].strip : (brace >= 0 ? line[0 .. brace].strip : line);
            if (action != "allow" && action != "block" && action != "require_signoff")
                continue;
            auto r = WarningRule.init;
            r.action = action;
            if (brace >= 0 && !line.canFind('}'))
            {
                curRule = r;
                if (sp >= 0 && sp < brace)
                    applyKdlInlineProps(curRule, line[sp + 1 .. brace]);
                inRuleBlock = true;
            }
            else
            {
                auto props = sp >= 0 ? line[sp + 1 .. $] : "";
                if (props.endsWith("}"))
                    props = props[0 .. $ - 1];
                applyKdlInlineProps(r, props);
                p.rules ~= r;
            }
        }
    }
    if (inRuleBlock)
        p.rules ~= curRule;
    return p;
}

/// Normalizes compiler/linter output (D/LDC/DMD, TypeScript, Biome, Cargo/rustc) into structured diagnostics.
Diagnostic[] parseDiagnostics(string output, string toolchainHint = "auto")
{
    auto clean = stripAnsi(output);
    auto hint = toolchainHint.strip.toLower;
    if (!hint.length)
        hint = "auto";

    Diagnostic[] out_;
    auto lines = clean.split('\n');
    for (size_t i = 0; i < lines.length; i++)
    {
        auto rawLine = lines[i].strip;
        if (!rawLine.length)
            continue;

        // 1. JSON lines (Cargo --message-format=json or Biome --reporter=json)
        if (rawLine[0] == '{' && (hint == "auto" || hint == "cargo" || hint == "biome" || hint == "rustc"))
        {
            Diagnostic[] jsonDiags;
            if (tryParseJsonDiagnostics(rawLine, jsonDiags))
            {
                out_ ~= jsonDiags;
                continue;
            }
        }

        // 2. D / LDC / DMD: file(line,col): Warning: msg  OR  file(line): Deprecation: msg
        if (hint == "auto" || hint == "d" || hint == "ldc" || hint == "dmd")
        {
            Diagnostic d;
            if (tryParseDDiagnostic(rawLine, d))
            {
                out_ ~= d;
                continue;
            }
        }

        // 3. TypeScript: file(line,col): warning TS6133: msg  OR  file:line:col - error TS2322: msg
        if (hint == "auto" || hint == "ts" || hint == "typescript" || hint == "tsc")
        {
            Diagnostic d;
            if (tryParseTsDiagnostic(rawLine, d))
            {
                out_ ~= d;
                continue;
            }
        }

        // 4. Biome text: file:line:col lint/... message
        if (hint == "auto" || hint == "biome")
        {
            Diagnostic d;
            if (tryParseBiomeTextDiagnostic(rawLine, d))
            {
                out_ ~= d;
                continue;
            }
        }

        // 5. Cargo / rustc text: warning[code]: msg  (+ optional next line `--> file:line:col`)
        if (hint == "auto" || hint == "cargo" || hint == "rustc")
        {
            Diagnostic d;
            if (tryParseCargoTextDiagnostic(rawLine, d))
            {
                if (i + 1 < lines.length)
                {
                    auto next = lines[i + 1].strip;
                    if (next.startsWith("--> "))
                    {
                        parseColonLoc(next[4 .. $].strip, d.file, d.line, d.column);
                        i++;
                    }
                }
                out_ ~= d;
                continue;
            }
        }
    }
    return out_;
}

/// Evaluates one diagnostic deterministically against `policy` and optional baseline fingerprints.
WarningDecision explainDiagnostic(
    const ref WarningPolicy policy,
    const ref Diagnostic diag,
    const bool[string] baselineFingerprints = null)
{
    WarningDecision dec;
    dec.diagnostic = diag;
    auto fp = diag.fingerprint();
    dec.isNew = baselineFingerprints.length > 0 && (fp !in baselineFingerprints);

    // Errors/fatal are never silenced by warning allowlists.
    if (diag.severity == DiagnosticSeverity.error || diag.severity == DiagnosticSeverity.fatal)
    {
        dec.verdict = policy.failOnError ? "error" : "actionable";
        dec.ruleAction = "error";
        dec.ruleReason = "Compiler/linter error cannot be suppressed by warning allowlist.";
        return dec;
    }

    // Explicit block rules win over allow rules for safety.
    foreach (ref r; policy.rules)
    {
        if (r.action == "block" && r.matches(diag))
        {
            dec.verdict = "blocked";
            dec.ruleAction = "block";
            dec.ruleReason = r.reason.length ? r.reason : "Matched explicit block rule.";
            return dec;
        }
    }
    foreach (ref r; policy.rules)
    {
        if (r.action == "require_signoff" && r.matches(diag))
        {
            dec.verdict = dec.isNew ? "new_warning" : "actionable";
            dec.ruleAction = "require_signoff";
            dec.ruleReason = r.reason.length ? r.reason : "Matched require_signoff rule.";
            return dec;
        }
    }
    foreach (ref r; policy.rules)
    {
        if (r.action == "allow" && r.matches(diag))
        {
            dec.verdict = "allowed";
            dec.ruleAction = "allow";
            dec.ruleReason = r.reason.length ? r.reason : "Matched allowlist rule.";
            return dec;
        }
    }

    if (dec.isNew && policy.failOnNewWarning)
    {
        dec.verdict = "new_warning";
        dec.ruleAction = "new_warning";
        dec.ruleReason = "Newly introduced warning absent from baseline.";
        return dec;
    }

    if (policy.defaultAction == "allow")
    {
        dec.verdict = "allowed";
        dec.ruleAction = "default_allow";
        dec.ruleReason = "Policy default_action is allow.";
    }
    else if (policy.defaultAction == "block")
    {
        dec.verdict = "blocked";
        dec.ruleAction = "default_block";
        dec.ruleReason = "Policy default_action is block.";
    }
    else
    {
        dec.verdict = "actionable";
        dec.ruleAction = "default_warn";
        dec.ruleReason = "Unapproved warning surfaced for review.";
    }
    return dec;
}

/// Evaluates a worker incremental micro-batch (tests as batch-breaker + deterministic warning filter + changelog coupling note).
BatchGateResult evaluateMicroBatch(const ref WarningPolicy policy, const ref BatchGateInput input)
{
    BatchGateResult res;
    res.changelogNote = input.changelogNote.strip;

    auto targetCl = normalizeDiagPath(policy.changelogPath.length ? policy.changelogPath : "CHANGELOG.adoc").toLower;
    bool clInFiles;
    foreach (cf; input.changedFiles)
    {
        if (normalizeDiagPath(cf).toLower == targetCl || normalizeDiagPath(cf).toLower.startsWith("changelog-details/"))
        {
            clInFiles = true;
            break;
        }
    }
    res.changelogCoupled = clInFiles || res.changelogNote.length > 0;
    res.changelogMissing = policy.requireChangelog && !res.changelogCoupled;

    bool[string] baselineSet;
    foreach (ref b; input.baseline)
        baselineSet[b.fingerprint()] = true;

    auto diags = parseDiagnostics(input.compilerOutput, input.toolchainHint);
    foreach (ref d; diags)
    {
        auto dec = explainDiagnostic(policy, d, baselineSet);
        if (dec.verdict == "error")
            res.errors ~= dec;
        else if (dec.verdict == "blocked")
            res.blocked ~= dec;
        else if (dec.verdict == "allowed")
            res.allowed ~= dec;
        else if (dec.verdict == "new_warning")
        {
            res.newlyIntroduced ~= dec;
            res.actionable ~= dec;
        }
        else
            res.actionable ~= dec;
    }

    if (input.testFailed || input.testExitCode != 0)
    {
        res.passed = false;
        res.batchAborted = true;
        res.batchState = "quarantined";
        res.abortReason = "test_exception";
    }
    else if (res.errors.length > 0)
    {
        res.passed = false;
        res.batchAborted = true;
        res.batchState = "quarantined";
        res.abortReason = "compiler_error";
    }
    else if (res.blocked.length > 0)
    {
        res.passed = false;
        res.batchAborted = true;
        res.batchState = "quarantined";
        res.abortReason = "blocked_warning";
    }
    else if (input.strict && res.actionable.length > 0)
    {
        res.passed = false;
        res.batchAborted = true;
        res.batchState = "needs_warning_review";
        res.abortReason = "unapproved_warning";
    }
    else if (res.changelogMissing)
    {
        res.passed = false;
        res.batchAborted = true;
        res.batchState = "quarantined";
        res.abortReason = "missing_changelog";
    }
    else
    {
        res.passed = true;
        res.batchAborted = false;
        res.batchState = "committed";
    }

    res.nextTurnInjection = formatNextTurnInjection(res, input.testOutput);
    return res;
}

/// Formats compact actionable-only warning/abort context for next-turn injection (allowlisted noise excluded).
string formatNextTurnInjection(const ref BatchGateResult res, string testOutput = "")
{
    if (res.passed && !res.actionable.length)
        return "";

    auto buf = appender!string;
    buf ~= format(`<warning_policy_gate state="%s" passed="%s" errors="%s" blocked="%s" actionable="%s" new="%s" allowed_suppressed="%s">` ~ "\n",
        res.batchState, res.passed ? "true" : "false",
        res.errors.length, res.blocked.length, res.actionable.length,
        res.newlyIntroduced.length, res.allowed.length);

    if (res.abortReason.length)
        buf ~= "abort_reason: " ~ res.abortReason ~ "\n";
    if (res.abortReason == "test_exception" && testOutput.strip.length)
    {
        auto clip = testOutput.strip;
        if (clip.length > 400)
            clip = clip[0 .. 400] ~ "...";
        buf ~= "test_output: " ~ clip ~ "\n";
    }
    if (res.changelogMissing)
        buf ~= "changelog_missing: update changelog inside the same micro-batch\n";

    void emitList(string label, const WarningDecision[] items)
    {
        foreach (ref dec; items)
        {
            auto d = dec.diagnostic;
            auto loc = d.file.length ? format("%s:%s", d.file, d.line) : "(no-file)";
            auto codePart = d.code.length ? ("[" ~ d.code ~ "] ") : "";
            auto reasonPart = dec.ruleReason.length ? (" — " ~ dec.ruleReason) : "";
            buf ~= format("- %s %s%s %s%s\n", label, codePart, loc, d.message, reasonPart);
        }
    }

    emitList("[ERROR]", res.errors);
    emitList("[BLOCKED]", res.blocked);
    emitList("[ACTIONABLE]", res.actionable);
    buf ~= "</warning_policy_gate>";
    return buf.data;
}

/// Wildcard matcher supporting `*` and `?`.
bool globMatch(string value, string pattern) @safe pure
{
    size_t vi, pi;
    ptrdiff_t starIdx = -1;
    size_t matchIdx;

    while (vi < value.length)
    {
        if (pi < pattern.length && (pattern[pi] == '?' || pattern[pi] == value[vi]))
        {
            vi++;
            pi++;
        }
        else if (pi < pattern.length && pattern[pi] == '*')
        {
            starIdx = cast(ptrdiff_t) pi;
            matchIdx = vi;
            pi++;
        }
        else if (starIdx >= 0)
        {
            pi = cast(size_t) starIdx + 1;
            matchIdx++;
            vi = matchIdx;
        }
        else
        {
            return false;
        }
    }
    while (pi < pattern.length && pattern[pi] == '*')
        pi++;
    return pi == pattern.length;
}

private bool tryParseJsonDiagnostics(string line, out Diagnostic[] diags)
{
    JSONValue j;
    try
        j = parseJSON(line);
    catch (Exception)
        return false;
    if (j.type != JSONType.object)
        return false;

    // Cargo --message-format=json
    if ("reason" in j.object && jStr(j, "reason") == "compiler-message" && "message" in j.object && j["message"].type == JSONType.object)
    {
        auto msg = j["message"];
        Diagnostic d;
        d.toolchain = "cargo";
        d.severity = parseSeverity(jStr(msg, "level", "warning"));
        d.message = jStr(msg, "message");
        if ("code" in msg.object && msg["code"].type == JSONType.object)
            d.code = jStr(msg["code"], "code");
        if ("spans" in msg.object && msg["spans"].type == JSONType.array && msg["spans"].array.length > 0)
        {
            auto sp = msg["spans"].array[0];
            if (sp.type == JSONType.object)
            {
                d.file = normalizeDiagPath(jStr(sp, "file_name"));
                d.line = cast(int) jLong(sp, "line_start", 0);
                d.column = cast(int) jLong(sp, "column_start", 0);
            }
        }
        d.raw = line;
        diags ~= d;
        return true;
    }

    // Biome --reporter=json
    if ("diagnostics" in j.object && j["diagnostics"].type == JSONType.array)
    {
        foreach (bj; j["diagnostics"].array)
        {
            if (bj.type != JSONType.object)
                continue;
            Diagnostic d;
            d.toolchain = "biome";
            d.code = jStr(bj, "category");
            d.severity = parseSeverity(jStr(bj, "severity", "warning"));
            d.message = jStr(bj, "description", jStr(bj, "message"));
            if ("location" in bj.object && bj["location"].type == JSONType.object)
            {
                auto loc = bj["location"];
                if ("path" in loc.object && loc["path"].type == JSONType.object)
                    d.file = normalizeDiagPath(jStr(loc["path"], "file"));
                else if ("path" in loc.object && loc["path"].type == JSONType.string)
                    d.file = normalizeDiagPath(loc["path"].str);
                d.line = cast(int) jLong(loc, "line", 0);
            }
            d.raw = line;
            diags ~= d;
        }
        return true;
    }

    return false;
}

private bool tryParseDDiagnostic(string line, out Diagnostic d)
{
    // Pattern: file(line,col): Warning: msg   OR   file(line): Deprecation: msg
    auto lp = line.indexOf("): ");
    if (lp > 0)
    {
        auto open = line[0 .. lp].lastIndexOf('(');
        if (open > 0)
        {
            auto rest = line[lp + 3 .. $].strip;
            auto sevPair = splitColonPrefix(rest);
            auto sevLow = sevPair[0].toLower;
            if (sevLow == "warning" || sevLow == "deprecation" || sevLow == "error" || sevLow == "fatal")
            {
                auto loc = line[open + 1 .. lp];
                int ln, col;
                parseCommaLoc(loc, ln, col);
                if (ln > 0)
                {
                    d.toolchain = "d";
                    d.file = normalizeDiagPath(line[0 .. open].strip);
                    d.line = ln;
                    d.column = col;
                    d.severity = sevLow == "deprecation" ? DiagnosticSeverity.warning : parseSeverity(sevLow);
                    d.code = sevLow == "deprecation" ? "deprecation" : extractBracketCode(sevPair[1]);
                    d.message = sevPair[1].strip;
                    d.raw = line;
                    return true;
                }
            }
        }
    }
    if (line.startsWith("Warning: ") || line.startsWith("Deprecation: ") || line.startsWith("Error: "))
    {
        auto pair = splitColonPrefix(line);
        auto low = pair[0].toLower;
        d.toolchain = "d";
        d.severity = low == "deprecation" ? DiagnosticSeverity.warning : parseSeverity(low);
        d.code = low == "deprecation" ? "deprecation" : extractBracketCode(pair[1]);
        d.message = pair[1].strip;
        d.raw = line;
        return true;
    }
    return false;
}

private bool tryParseTsDiagnostic(string line, out Diagnostic d)
{
    // Pattern A: src/app.ts(10,5): warning TS6133: msg
    auto lp = line.indexOf("): ");
    if (lp > 0)
    {
        auto open = line[0 .. lp].lastIndexOf('(');
        if (open > 0)
        {
            auto rest = line[lp + 3 .. $].strip;
            if (parseTsSeverityCode(rest, d.severity, d.code, d.message))
            {
                d.toolchain = "ts";
                d.file = normalizeDiagPath(line[0 .. open].strip);
                parseCommaLoc(line[open + 1 .. lp], d.line, d.column);
                d.raw = line;
                return true;
            }
        }
    }
    // Pattern B: src/app.ts:10:5 - error TS2322: msg
    auto dash = line.indexOf(" - ");
    if (dash > 0)
    {
        auto rest = line[dash + 3 .. $].strip;
        if (parseTsSeverityCode(rest, d.severity, d.code, d.message))
        {
            d.toolchain = "ts";
            parseColonLoc(line[0 .. dash].strip, d.file, d.line, d.column);
            d.raw = line;
            return true;
        }
    }
    return false;
}

private bool parseTsSeverityCode(string rest, out DiagnosticSeverity sev, out string code, out string msg)
{
    auto pair = splitColonPrefix(rest);
    auto toks = pair[0].strip.split(' ');
    if (toks.length >= 2)
    {
        auto sevLow = toks[0].toLower;
        auto maybeCode = toks[1].strip;
        if ((sevLow == "warning" || sevLow == "error" || sevLow == "info") && maybeCode.startsWith("TS"))
        {
            sev = parseSeverity(sevLow);
            code = maybeCode;
            msg = pair[1].strip;
            return true;
        }
    }
    return false;
}

private bool tryParseBiomeTextDiagnostic(string line, out Diagnostic d)
{
    // Pattern: src/app.ts:10:5 lint/correctness/noUnusedVariables ...
    // OR: src/app.ts:10:5: warning [lint/...] message
    auto sp = line.indexOf(' ');
    if (sp <= 0)
        return false;
    auto locPart = line[0 .. sp].strip;
    if (locPart.endsWith(":"))
        locPart = locPart[0 .. $ - 1];
    string f;
    int ln, col;
    if (!parseColonLoc(locPart, f, ln, col) || ln <= 0)
        return false;

    auto rest = line[sp + 1 .. $].strip;
    if (rest.startsWith("lint/") || rest.startsWith("format/"))
    {
        auto sp2 = rest.indexOf(' ');
        d.toolchain = "biome";
        d.file = normalizeDiagPath(f);
        d.line = ln;
        d.column = col;
        d.code = sp2 >= 0 ? rest[0 .. sp2] : rest;
        d.message = sp2 >= 0 ? rest[sp2 + 1 .. $].strip : rest;
        d.severity = DiagnosticSeverity.warning;
        d.raw = line;
        return true;
    }
    auto pair = splitColonPrefix(rest);
    if (pair[0].toLower == "warning" || pair[0].toLower == "error")
    {
        auto code = extractBracketCode(pair[1]);
        if (code.startsWith("lint/") || code.startsWith("format/"))
        {
            d.toolchain = "biome";
            d.file = normalizeDiagPath(f);
            d.line = ln;
            d.column = col;
            d.severity = parseSeverity(pair[0]);
            d.code = code;
            d.message = pair[1].strip;
            d.raw = line;
            return true;
        }
    }
    return false;
}

private bool tryParseCargoTextDiagnostic(string line, out Diagnostic d)
{
    // Pattern: warning[dead_code]: ...  OR  error[E0308]: ...  OR  warning: ...
    if (!(line.startsWith("warning") || line.startsWith("error")))
        return false;
    auto colon = line.indexOf(": ");
    if (colon <= 0)
        return false;
    auto head = line[0 .. colon].strip;
    auto msg = line[colon + 2 .. $].strip;

    string sevStr = head;
    string code;
    auto br = head.indexOf('[');
    if (br > 0 && head.endsWith("]"))
    {
        sevStr = head[0 .. br];
        code = head[br + 1 .. $ - 1];
    }
    if (sevStr != "warning" && sevStr != "error")
        return false;

    d.toolchain = "cargo";
    d.severity = parseSeverity(sevStr);
    d.code = code;
    d.message = msg;
    d.raw = line;
    return true;
}

private string stripJson5(string input)
{
    auto buf = appender!string;
    bool inStr;
    char quote;
    size_t i;
    while (i < input.length)
    {
        char c = input[i];
        if (inStr)
        {
            buf ~= c;
            if (c == '\\' && i + 1 < input.length)
            {
                buf ~= input[i + 1];
                i += 2;
                continue;
            }
            if (c == quote)
                inStr = false;
            i++;
            continue;
        }
        if (c == '"')
        {
            inStr = true;
            quote = c;
            buf ~= c;
            i++;
            continue;
        }
        if (c == '/' && i + 1 < input.length && input[i + 1] == '/')
        {
            while (i < input.length && input[i] != '\n')
                i++;
            continue;
        }
        if (c == '/' && i + 1 < input.length && input[i + 1] == '*')
        {
            i += 2;
            while (i + 1 < input.length && !(input[i] == '*' && input[i + 1] == '/'))
                i++;
            i += 2;
            continue;
        }
        if (c == ',')
        {
            size_t j = i + 1;
            while (j < input.length && (input[j] == ' ' || input[j] == '\t' || input[j] == '\r' || input[j] == '\n'))
                j++;
            if (j < input.length && (input[j] == '}' || input[j] == ']'))
            {
                i++;
                continue;
            }
        }
        buf ~= c;
        i++;
    }
    return buf.data;
}

private string stripAnsi(string input)
{
    auto buf = appender!string;
    size_t i;
    while (i < input.length)
    {
        if (input[i] == '\x1b' && i + 1 < input.length && input[i + 1] == '[')
        {
            i += 2;
            while (i < input.length && !((input[i] >= 'a' && input[i] <= 'z') || (input[i] >= 'A' && input[i] <= 'Z')))
                i++;
            if (i < input.length)
                i++;
            continue;
        }
        buf ~= input[i];
        i++;
    }
    return buf.data;
}

private string stripKdlComment(string line) @safe pure
{
    bool inStr;
    for (size_t i = 0; i < line.length; i++)
    {
        char c = line[i];
        if (c == '"' && (i == 0 || line[i - 1] != '\\'))
            inStr = !inStr;
        else if (!inStr && c == '/' && i + 1 < line.length && line[i + 1] == '/')
            return line[0 .. i];
    }
    return line;
}

private void applyKdlRuleField(ref WarningRule r, string line) @safe pure
{
    if (line.startsWith("toolchain "))
        r.toolchain = kdlScalarValue(line["toolchain ".length .. $]);
    else if (line.startsWith("code "))
        r.code = kdlScalarValue(line["code ".length .. $]);
    else if (line.startsWith("file "))
        r.filePattern = kdlScalarValue(line["file ".length .. $]);
    else if (line.startsWith("message "))
        r.messagePattern = kdlScalarValue(line["message ".length .. $]);
    else if (line.startsWith("reason "))
        r.reason = kdlScalarValue(line["reason ".length .. $]);
}

private void applyKdlInlineProps(ref WarningRule r, string props) @safe pure
{
    size_t i;
    while (i < props.length)
    {
        while (i < props.length && (props[i] == ' ' || props[i] == '\t'))
            i++;
        auto eq = props[i .. $].indexOf('=');
        if (eq < 0)
            break;
        auto key = props[i .. i + eq].strip;
        i += eq + 1;
        string val;
        if (i < props.length && props[i] == '"')
        {
            i++;
            auto buf = appender!string;
            while (i < props.length && props[i] != '"')
            {
                if (props[i] == '\\' && i + 1 < props.length)
                {
                    buf ~= props[i + 1];
                    i += 2;
                    continue;
                }
                buf ~= props[i];
                i++;
            }
            if (i < props.length)
                i++;
            val = buf.data;
        }
        else
        {
            auto start = i;
            while (i < props.length && props[i] != ' ' && props[i] != '\t')
                i++;
            val = props[start .. i].strip;
        }
        switch (key)
        {
        case "toolchain":
            r.toolchain = val;
            break;
        case "code":
            r.code = val;
            break;
        case "file":
            r.filePattern = val;
            break;
        case "message":
            r.messagePattern = val;
            break;
        case "reason":
            r.reason = val;
            break;
        default:
            break;
        }
    }
}

private string firstQuoted(string s) @safe pure
{
    auto q1 = s.indexOf('"');
    if (q1 < 0)
        return "";
    auto rest = s[q1 + 1 .. $];
    auto q2 = rest.indexOf('"');
    if (q2 < 0)
        return "";
    return rest[0 .. q2];
}

private string kdlScalarValue(string raw) @safe pure
{
    auto s = raw.strip;
    auto q = firstQuoted(s);
    if (q.length || (s.length >= 2 && s[0] == '"' && s[1] == '"'))
        return q;
    return s;
}

private bool kdlBoolValue(string raw, bool fallback) @safe pure
{
    auto v = kdlScalarValue(raw).toLower;
    if (v == "true" || v == "1" || v == "yes")
        return true;
    if (v == "false" || v == "0" || v == "no")
        return false;
    return fallback;
}

private WarningRule parseJsonRule(JSONValue j, string action)
{
    WarningRule r;
    r.action = action.toLower;
    r.toolchain = jStr(j, "toolchain", "*");
    r.code = jStr(j, "code", "*");
    r.filePattern = jStr(j, "file", jStr(j, "filePattern", "*"));
    r.messagePattern = jStr(j, "message", jStr(j, "messagePattern", "*"));
    r.reason = jStr(j, "reason");
    return r;
}

private DiagnosticSeverity parseSeverity(string s) @safe pure
{
    switch (s.strip.toLower)
    {
    case "error":
        return DiagnosticSeverity.error;
    case "fatal":
        return DiagnosticSeverity.fatal;
    case "info":
    case "note":
    case "help":
        return DiagnosticSeverity.info;
    default:
        return DiagnosticSeverity.warning;
    }
}

private string normalizeDiagPath(string raw) @safe pure
{
    auto s = raw.strip;
    auto buf = appender!string;
    foreach (c; s)
        buf ~= c == '\\' ? '/' : c;
    auto p = buf.data;
    while (p.length >= 2 && p[0 .. 2] == "./")
        p = p[2 .. $];
    return p;
}

private string[2] splitColonPrefix(string s) @safe pure
{
    auto c = s.indexOf(':');
    if (c < 0)
        return [s, ""];
    return [s[0 .. c].strip, s[c + 1 .. $].strip];
}

private string extractBracketCode(string msg) @safe pure
{
    auto b1 = msg.indexOf('[');
    if (b1 < 0)
        return "";
    auto b2 = msg[b1 + 1 .. $].indexOf(']');
    if (b2 <= 0)
        return "";
    return msg[b1 + 1 .. b1 + 1 + b2].strip;
}

private void parseCommaLoc(string loc, out int line, out int col) @safe pure
{
    auto comma = loc.indexOf(',');
    try
    {
        if (comma >= 0)
        {
            line = loc[0 .. comma].strip.to!int;
            col = loc[comma + 1 .. $].strip.to!int;
        }
        else
        {
            line = loc.strip.to!int;
        }
    }
    catch (Exception)
    {
        line = 0;
        col = 0;
    }
}

private bool parseColonLoc(string loc, out string file, out int line, out int col) @safe pure
{
    auto c2 = loc.lastIndexOf(':');
    if (c2 <= 0)
        return false;
    auto tail = loc[c2 + 1 .. $].strip;
    if (!isDigitsOnly(tail))
        return false;
    auto before = loc[0 .. c2];
    auto c1 = before.lastIndexOf(':');
    if (c1 > 0 && isDigitsOnly(before[c1 + 1 .. $].strip))
    {
        file = normalizeDiagPath(before[0 .. c1]);
        try
        {
            line = before[c1 + 1 .. $].strip.to!int;
            col = tail.to!int;
            return true;
        }
        catch (Exception)
        {
            return false;
        }
    }
    file = normalizeDiagPath(before);
    try
    {
        line = tail.to!int;
        col = 0;
        return true;
    }
    catch (Exception)
    {
        return false;
    }
}

private bool isDigitsOnly(string s) @safe pure nothrow
{
    if (!s.length)
        return false;
    foreach (c; s)
        if (!isDigit(c))
            return false;
    return true;
}

private JSONValue decisionsJson(const WarningDecision[] items)
{
    JSONValue arr = JSONValue.emptyArray;
    foreach (ref d; items)
        arr.array ~= d.toJson();
    return arr;
}

private string jStr(JSONValue j, string key, string fallback = "")
{
    if (j.type == JSONType.object && key in j.object && j[key].type == JSONType.string)
        return j[key].str;
    return fallback;
}

private long jLong(JSONValue j, string key, long fallback)
{
    if (j.type == JSONType.object && key in j.object && j[key].type == JSONType.integer)
        return j[key].integer;
    return fallback;
}

private bool jBool(JSONValue j, string key, bool fallback)
{
    if (j.type == JSONType.object && key in j.object)
    {
        if (j[key].type == JSONType.true_)
            return true;
        if (j[key].type == JSONType.false_)
            return false;
    }
    return fallback;
}
