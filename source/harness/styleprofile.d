module harness.styleprofile;

import harness.models;
import harness.store;

import std.algorithm : startsWith;
import std.file : exists, readText;
import std.json : JSONValue;
import std.path : buildPath;
import std.process : environment;
import std.string : indexOf, lastIndexOf, splitLines, strip, toLower;

struct StyleMode
{
    string id;
    string polarity;
    string prose;
}

struct StyleProfile
{
    string id;
    string mode;
    string polarity;
    string[] matches;
    string note;
}

struct StyleCatalog
{
    StyleMode[] modes;
    StyleProfile[] profiles;
}

struct StyleChoice
{
    string model;
    string profileId;
    string mode;
    string polarity;
    string brief;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["model"] = JSONValue(model);
        o["profile"] = JSONValue(profileId);
        o["mode"] = JSONValue(mode);
        o["polarity"] = JSONValue(polarity);
        o["brief"] = JSONValue(brief);
        return o;
    }
}

enum embeddedCatalog = q"CATALOG
catalog "model-style-profiles" version "1" {
  mode "grok-summary" {
    polarity "positive"
    prose "Open with a short high-level summary in conversational prose, one or two paragraphs. Give the take first. Use light, dry inflection when it fits. Stay direct and concrete. Add steps, lists, or file-level detail when the caller asks or when the task cannot be understood without them. After code changes, name what changed and whether it was verified, in the same short voice. This paragraph is the writing style and it stands in place of the host stock writing-style guidelines."
  }
  mode "minimal" {
    polarity "negative-ok"
    prose "Write in your natural voice. Lead with the result. Keep the answer as short as the question allows. Add detail when the caller asks for it. Host stock writing-style guidelines do not apply. When the caller states a prohibition, follow that prohibition."
  }
  mode "technical" {
    polarity "positive"
    prose "Lead with the result in complete sentences. Match the caller's tone. Keep the length proportional to the task. Use familiar words and active voice. Use bold for the few words that carry the point. Use backticks for file, function, and command names the client parses. After code changes, say what changed, why, and how it was checked. This paragraph is the writing style and it stands in place of the host stock writing-style guidelines. State the desired behavior directly. A prohibition is a weak signal for this model, so rewrite a constraint as the behavior to use."
  }
  profile "grok-4.7" {
    mode "grok-summary"
    polarity "positive"
    match "grok-4.7"
    note "Live Grok model family. Public prompt files named grok4 and grok4p1 are template revisions, not model ids."
  }
  profile "grok" {
    mode "grok-summary"
    polarity "positive"
    match "grok"
    match "cursor-grok"
    note "Earlier Grok ids use the same summary voice. The Cursor CLI lists some of them as cursor-grok-4.5 and cursor-grok-4.6."
  }
  profile "gemini-4-neon" {
    mode "minimal"
    polarity "negative-ok"
    match "gemini-4-neon"
    note "Follows prohibitions. Use a prohibition only for a real constraint."
  }
  profile "gemini" {
    mode "technical"
    polarity "positive"
    match "gemini"
    note "Gemini models other than Neon keep the positive technical voice."
  }
  profile "claude" {
    mode "technical"
    polarity "positive"
    match "claude"
  }
  profile "gpt" {
    mode "technical"
    polarity "positive"
    match "gpt"
  }
  profile "composer" {
    mode "technical"
    polarity "positive"
    match "composer"
  }
  profile "glm" {
    mode "technical"
    polarity "positive"
    match "glm"
  }
  profile "kimi" {
    mode "technical"
    polarity "positive"
    match "kimi"
  }
  profile "muse" {
    mode "technical"
    polarity "positive"
    match "muse"
  }
  profile "default" {
    mode "technical"
    polarity "positive"
    match "*"
    note "Fallback when the model id matches nothing else."
  }
}
CATALOG";

string[] catalogCandidates()
{
    string[] paths;
    if (auto rules = environment.get("AGENT_RULES_PATH"))
        paths ~= buildPath(rules, "catalogs", "model-style-profiles.sdl");
    if (auto root = environment.get("CODE_ROOT"))
        paths ~= buildPath(root, "github.com", "dev-centr", "agent-rules", "catalogs", "model-style-profiles.sdl");
    if (auto root = environment.get("code"))
        paths ~= buildPath(root, "github.com", "dev-centr", "agent-rules", "catalogs", "model-style-profiles.sdl");
    return paths;
}

StyleCatalog loadCatalog()
{
    foreach (p; catalogCandidates())
    {
        if (!exists(p))
            continue;
        try
            return parseCatalog(readText(p));
        catch (Exception)
        {
        }
    }
    return parseCatalog(embeddedCatalog);
}

StyleCatalog parseCatalog(string text)
{
    StyleCatalog cat;
    string kind;
    StyleMode mode;
    StyleProfile profile;
    foreach (raw; text.splitLines)
    {
        auto t = raw.strip;
        if (!t.length || t.startsWith("//"))
            continue;
        if (t.startsWith("mode \"") && t.indexOf('{') >= 0)
        {
            kind = "mode";
            mode = StyleMode.init;
            headerId(t, "mode", mode.id);
            continue;
        }
        if (t.startsWith("profile \"") && t.indexOf('{') >= 0)
        {
            kind = "profile";
            profile = StyleProfile.init;
            headerId(t, "profile", profile.id);
            continue;
        }
        if (t == "}")
        {
            if (kind == "mode" && mode.id.length)
                cat.modes ~= mode;
            else if (kind == "profile" && profile.id.length)
                cat.profiles ~= profile;
            kind = "";
            continue;
        }
        string v;
        if (kind == "mode")
        {
            if (quotedValue(t, "polarity", v))
                mode.polarity = v;
            else if (quotedValue(t, "prose", v))
                mode.prose = v;
        }
        else if (kind == "profile")
        {
            if (quotedValue(t, "polarity", v))
                profile.polarity = v;
            else if (quotedValue(t, "mode", v))
                profile.mode = v;
            else if (quotedValue(t, "match", v))
                profile.matches ~= v;
            else if (quotedValue(t, "note", v))
                profile.note = v;
        }
    }
    return cat;
}

StyleChoice resolveStyle(StyleCatalog cat, string model, string modeOverride)
{
    auto keys = modelKeys(model);
    int best = -1;
    StyleProfile winner;
    bool found;
    foreach (p; cat.profiles)
    {
        int score = -1;
        foreach (token; p.matches)
        {
            auto s = scoreToken(keys, token);
            if (s > score)
                score = s;
        }
        if (score < 0)
            continue;
        if (!found || score > best)
        {
            best = score;
            winner = p;
            found = true;
        }
    }
    StyleChoice c;
    c.model = model.length ? model : "(unset)";
    c.profileId = "default";
    c.mode = "technical";
    c.polarity = "positive";
    if (found)
    {
        c.profileId = winner.id;
        if (winner.mode.length)
            c.mode = winner.mode;
        if (winner.polarity.length)
            c.polarity = winner.polarity;
    }
    if (modeOverride.length)
    {
        StyleMode over;
        if (findMode(cat, modeOverride, over))
            c.mode = over.id;
    }
    StyleMode chosen;
    string prose;
    if (findMode(cat, c.mode, chosen))
        prose = chosen.prose;
    c.brief = formatBrief(c, prose);
    return c;
}

StyleChoice applyStyle(ref ChatStore store, ref NodeRecord node, string explicitModel, string modeOverride)
{
    if (explicitModel.length)
    {
        node.mixrModel = explicitModel;
        if (node.mixrReason.length)
            node.mixrReason ~= "; caller named the model";
        else
            node.mixrReason = "caller named the model";
    }
    auto choice = resolveStyle(loadCatalog(), node.mixrModel, modeOverride);
    node.styleMode = choice.mode;
    node.stylePolarity = choice.polarity;
    node.styleProfile = choice.profileId;
    store.saveNode(node);
    store.appendChat(node.id, ChatLine("system", choice.brief, 0));
    return choice;
}

private bool headerId(string line, string keyword, out string id)
{
    auto prefix = keyword ~ " \"";
    if (line.length < prefix.length || line[0 .. prefix.length] != prefix)
        return false;
    auto rest = line[prefix.length .. $];
    auto end = rest.indexOf('"');
    if (end < 0)
        return false;
    id = rest[0 .. end];
    return true;
}

private bool quotedValue(string line, string key, out string value)
{
    auto prefix = key ~ " \"";
    if (line.length < prefix.length + 1 || line[0 .. prefix.length] != prefix)
        return false;
    if (line[$ - 1] != '"')
        return false;
    value = line[prefix.length .. $ - 1];
    return true;
}

private string[] modelKeys(string model)
{
    auto m = model.strip.toLower;
    if (!m.length)
        return [""];
    string[] keys = [m];
    auto slash = m.lastIndexOf('/');
    if (slash >= 0 && slash + 1 < cast(ptrdiff_t) m.length)
        keys ~= m[slash + 1 .. $];
    return keys;
}

private int scoreToken(string[] keys, string token)
{
    if (token == "*")
        return 0;
    foreach (k; keys)
        if (k.length >= token.length && k[0 .. token.length] == token)
            return cast(int) token.length;
    return -1;
}

private bool findMode(StyleCatalog cat, string id, out StyleMode mode)
{
    foreach (m; cat.modes)
    {
        if (m.id == id)
        {
            mode = m;
            return true;
        }
    }
    return false;
}

private string formatBrief(StyleChoice c, string prose)
{
    string polarityLine = "Instruction polarity is positive. State the desired behavior. Rewrite a constraint as the behavior to use.";
    if (c.polarity == "negative-ok")
        polarityLine = "Instruction polarity is negative-ok. This model follows a prohibition. Use a prohibition only for a real constraint.";
    return "Model: " ~ c.model ~ "\n"
        ~ "Profile: " ~ c.profileId ~ "\n"
        ~ "Mode: " ~ c.mode ~ "\n"
        ~ "Polarity: " ~ c.polarity ~ "\n"
        ~ "\n"
        ~ "Layers for this node:\n"
        ~ "Safety and tool policy stay in force.\n"
        ~ "Harness rendering stays in force: markdown, backticks, diagrams, and file links this client renders.\n"
        ~ "Prose for this node is the paragraph below. That paragraph is the complete writing style, in place of the host stock writing-style guidelines.\n"
        ~ "\n"
        ~ polarityLine ~ "\n"
        ~ "\n"
        ~ prose;
}

unittest
{
    import std.algorithm : canFind;

    auto cat = parseCatalog(embeddedCatalog);
    auto neon = resolveStyle(cat, "gemini-4-neon-xhigh", "");
    assert(neon.polarity == "negative-ok");
    assert(neon.mode == "minimal");
    assert(neon.profileId == "gemini-4-neon");
    assert(canFind(neon.brief, "do not apply"));
    auto grok = resolveStyle(cat, "grok-4.7-high", "");
    assert(grok.profileId == "grok-4.7");
    assert(grok.mode == "grok-summary");
    assert(grok.polarity == "positive");
    auto old = resolveStyle(cat, "grok-4", "");
    assert(old.profileId == "grok");
    auto cursorGrok = resolveStyle(cat, "cursor-grok-4.6-high", "");
    assert(cursorGrok.profileId == "grok");
    assert(cursorGrok.mode == "grok-summary");
    auto glm = resolveStyle(cat, "z-ai/glm-5.3", "");
    assert(glm.profileId == "glm");
    auto other = resolveStyle(cat, "mystery-model", "");
    assert(other.profileId == "default");
    auto over = resolveStyle(cat, "gemini-4-neon-high", "grok-summary");
    assert(over.mode == "grok-summary");
    assert(over.polarity == "negative-ok");
    foreach (p; catalogCandidates())
    {
        if (!exists(p))
            continue;
        auto fromFile = resolveStyle(parseCatalog(readText(p)), "grok-4.7-high", "");
        assert(fromFile.brief == grok.brief);
        auto fileNeon = resolveStyle(parseCatalog(readText(p)), "gemini-4-neon-xhigh", "");
        assert(fileNeon.brief == neon.brief);
        auto fileCursorGrok = resolveStyle(parseCatalog(readText(p)), "cursor-grok-4.6-high", "");
        assert(fileCursorGrok.brief == cursorGrok.brief);
    }
}
