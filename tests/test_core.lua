-- Minimal assert harness. Each test is a function; failures print and exit 1.
local core = require("dictate_core")

local passed, failed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1 else failed = failed + 1; print("FAIL " .. name .. ": " .. tostring(err)) end
end
local function eq(actual, expected, label)
  if actual ~= expected then
    error(string.format("%s: expected %q, got %q", label or "value", tostring(expected), tostring(actual)), 2)
  end
end

-- parse_whisper -------------------------------------------------------------

test("parse_whisper trims and joins lines", function()
  eq(core.parse_whisper("  Hello there.\n This is a test. \n"), "Hello there. This is a test.")
end)

test("parse_whisper returns empty for blank output", function()
  eq(core.parse_whisper(""), "")
  eq(core.parse_whisper("   \n\n  "), "")
end)

test("parse_whisper drops blank-audio markers", function()
  eq(core.parse_whisper("[BLANK_AUDIO]\n"), "")
  eq(core.parse_whisper(" [BLANK_AUDIO] Hello [BLANK_AUDIO]\n"), "Hello")
end)

test("parse_whisper collapses repeated spaces", function()
  eq(core.parse_whisper("one   two\n\nthree"), "one two three")
end)

-- apply_replacements --------------------------------------------------------

test("apply_replacements is case-insensitive and keeps surrounding text", function()
  eq(core.apply_replacements("Call anchor corps today.", { ["anchor corps"] = "Anchor Corps" }),
     "Call Anchor Corps today.")
  eq(core.apply_replacements("ANCHOR CORPS rocks", { ["anchor corps"] = "Anchor Corps" }),
     "Anchor Corps rocks")
end)

test("apply_replacements matches whole phrases only", function()
  eq(core.apply_replacements("anchorage is far", { ["anchor"] = "Anchor" }), "anchorage is far")
  eq(core.apply_replacements("the anchor, yes", { ["anchor"] = "Anchor" }), "the Anchor, yes")
end)

test("apply_replacements prefers longer phrases", function()
  eq(core.apply_replacements("anchor corps and anchor", { ["anchor"] = "A", ["anchor corps"] = "AC" }),
     "AC and A")
end)

test("apply_replacements never feeds one replacement into another", function()
  -- The dictionary rewrites the cleaned transcript, not its own output. With
  -- a scan-the-result loop, "foo"->"bar" then "bar"->"baz" pasted "baz".
  eq(core.apply_replacements("foo", { ["foo"] = "bar", ["bar"] = "baz" }), "bar")
end)

test("apply_replacements resolves overlapping equal-length matches leftmost-first", function()
  -- "a b" and "b c" both match in "a b c" and overlap on the b. Equal lengths,
  -- so the old length-only sort left the winner up to pairs() order.
  eq(core.apply_replacements("a b c", { ["a b"] = "X", ["b c"] = "Y" }), "X c")
  eq(core.apply_replacements("a b c", { ["b c"] = "Y", ["a b"] = "X" }), "X c")
end)

test("apply_replacements handles nil and empty tables", function()
  eq(core.apply_replacements("unchanged", nil), "unchanged")
  eq(core.apply_replacements("unchanged", {}), "unchanged")
end)

test("apply_replacements replaces every occurrence", function()
  eq(core.apply_replacements("kinsta then kinsta", { ["kinsta"] = "Kinsta" }), "Kinsta then Kinsta")
end)

-- LineBuffer ----------------------------------------------------------------

test("LineBuffer returns only complete lines and keeps the remainder", function()
  local b = core.LineBuffer.new()
  local lines = b:push('{"a":1}\n{"b":')
  eq(#lines, 1, "first push count"); eq(lines[1], '{"a":1}')
  lines = b:push('2}\n\n{"c":3}\n')
  eq(#lines, 2, "second push count"); eq(lines[1], '{"b":2}'); eq(lines[2], '{"c":3}')
  eq(#b:push(""), 0, "empty push")
end)

test("LineBuffer strips carriage returns", function()
  local b = core.LineBuffer.new()
  eq(b:push("x\r\n")[1], "x")
end)

-- encode/decode -------------------------------------------------------------

test("encode_request produces a single stream-json user line", function()
  local json = require("json")
  local line = core.encode_request('say "hi"\nnow')
  eq(line:sub(-1), "\n", "trailing newline")
  local ev = json.decode(line)
  eq(ev.type, "user"); eq(ev.message.role, "user"); eq(ev.message.content, 'say "hi"\nnow')
end)

test("decode_event returns nil for garbage and a table for json", function()
  eq(core.decode_event("not json"), nil)
  eq(core.decode_event(""), nil)
  eq(core.decode_event('{"type":"system","subtype":"init"}').subtype, "init")
end)

test("decode_result extracts success text", function()
  local status, text = core.decode_result({ type = "result", subtype = "success", is_error = false, result = "Clean." })
  eq(status, "success"); eq(text, "Clean.")
end)

test("decode_result reports errors", function()
  local status, label = core.decode_result({ type = "result", subtype = "error_during_execution", is_error = true })
  eq(status, "error"); eq(label, "error_during_execution")
  status = core.decode_result({ type = "result", subtype = "success", is_error = true, result = "x" })
  eq(status, "error")
end)

test("decode_result ignores non-result events", function()
  eq(core.decode_result({ type = "assistant" }), nil)
end)

-- prompt builders -----------------------------------------------------------

test("build_system_prompt returns base unchanged without dictionary", function()
  eq(core.build_system_prompt("BASE", nil), "BASE")
  eq(core.build_system_prompt("BASE", { terms = {}, replacements = {} }), "BASE")
end)

test("build_system_prompt appends vocabulary and replacements", function()
  local p = core.build_system_prompt("BASE", { terms = { "Kinsta", "Anchor Corps" }, replacements = { ["call rail"] = "CallRail" } })
  assert(p:find("^BASE\n\n"), "starts with base")
  assert(p:find("Vocabulary", 1, true), "has vocabulary header")
  assert(p:find("- Kinsta", 1, true) and p:find("- Anchor Corps", 1, true), "lists terms")
  assert(p:find('"call rail" -> "CallRail"', 1, true), "lists replacement")
end)

test("build_whisper_prompt joins terms within a length budget", function()
  eq(core.build_whisper_prompt({ "Kinsta", "Anchor Corps", "WordPress" }, 100), "Kinsta, Anchor Corps, WordPress")
  eq(core.build_whisper_prompt({ "Kinsta", "Anchor Corps", "WordPress" }, 15), "Kinsta")
  eq(core.build_whisper_prompt(nil, 100), "")
  eq(core.build_whisper_prompt({}, 100), "")
end)

test("apply_replacements ignores an empty key instead of hanging", function()
  eq(core.apply_replacements("abc", { [""] = "x" }), "abc")
end)

test("apply_replacements passes non-ASCII bytes through untouched", function()
  eq(core.apply_replacements("café anchor", { ["anchor"] = "Anchor" }), "café Anchor")
end)

test("build_whisper_prompt fits an exact budget", function()
  eq(core.build_whisper_prompt({ "abc", "de" }, 7), "abc, de")
  eq(core.build_whisper_prompt({ "abc", "de" }, 6), "abc")
end)

test("parse_server_response extracts and cleans text", function()
  eq(core.parse_server_response('{"text":" Hello there. \\n"}'), "Hello there.")
end)

test("parse_server_response returns nil on garbage or missing text", function()
  eq(core.parse_server_response("not json"), nil)
  eq(core.parse_server_response('{"error":"x"}'), nil)
  eq(core.parse_server_response(""), nil)
end)

-- env file / backend adapters / resolve_cleanup ----------------------------

test("parse_env_file handles comments, blanks, quotes, spaces", function()
  local t = core.parse_env_file("# c\n\nDICTATE_BACKEND = gemini\nGEMINI_API_KEY=\"abc=123\"\nOPENAI_API_KEY='x'\nbad line\n")
  eq(t.DICTATE_BACKEND, "gemini"); eq(t.GEMINI_API_KEY, "abc=123"); eq(t.OPENAI_API_KEY, "x"); eq(t.bad, nil)
end)

test("parse_env_file returns empty table for nil or empty", function()
  eq(next(core.parse_env_file(nil)), nil); eq(next(core.parse_env_file("")), nil)
end)

test("parse_env_file strips an unquoted trailing comment but not a quoted one", function()
  local t = core.parse_env_file('KEY=value   # note\nQUOTED="a # b"\nNOSPACE=value#nospace\n')
  eq(t.KEY, "value")
  eq(t.QUOTED, "a # b")
  eq(t.NOSPACE, "value#nospace") -- a comment needs a space before '#'
end)

test("anthropic build shapes the Messages request", function()
  local r = core.backends.anthropic.build("claude-haiku-4-5", "K", "SYS", "hi")
  eq(r.url, "https://api.anthropic.com/v1/messages"); eq(r.headers["x-api-key"], "K")
  eq(r.body.model, "claude-haiku-4-5"); eq(r.body.system[1].text, "SYS"); eq(r.body.messages[1].content, "hi")
  eq(r.body.system[1].cache_control.type, "ephemeral")
end)

test("anthropic parse extracts the text block", function()
  eq(core.backends.anthropic.parse('{"content":[{"type":"text","text":" Clean. "}],"stop_reason":"end_turn"}'), "Clean.")
end)

test("anthropic parse reports errors and refusals", function()
  local t, e = core.backends.anthropic.parse('{"error":{"type":"authentication_error","message":"bad key"}}')
  eq(t, nil); eq(e, "bad key")
  t, e = core.backends.anthropic.parse('{"content":[],"stop_reason":"refusal"}')
  eq(t, nil); eq(e, "refusal")
  eq((core.backends.anthropic.parse("nope")), nil)
end)

test("openai build shapes the chat request without temperature", function()
  local r = core.backends.openai.build("gpt-5-nano", "K", "SYS", "hi")
  eq(r.url, "https://api.openai.com/v1/chat/completions"); eq(r.headers["Authorization"], "Bearer K")
  eq(r.body.messages[1].role, "system"); eq(r.body.messages[2].content, "hi"); eq(r.body.temperature, nil)
end)

test("openai parse extracts choices[1].message.content", function()
  eq(core.backends.openai.parse('{"choices":[{"message":{"role":"assistant","content":"Clean."}}]}'), "Clean.")
  local t, e = core.backends.openai.parse('{"error":{"message":"quota"}}'); eq(t, nil); eq(e, "quota")
  eq((core.backends.openai.parse('{"choices":[]}')), nil)
end)

test("gemini build shapes generateContent with the model in the URL", function()
  local r = core.backends.gemini.build("gemini-3.5-flash-lite", "K", "SYS", "hi")
  eq(r.url, "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent")
  eq(r.headers["x-goog-api-key"], "K"); eq(r.body.system_instruction.parts[1].text, "SYS")
  eq(r.body.contents[1].parts[1].text, "hi"); eq(r.body.generationConfig.temperature, 0)
end)

test("gemini parse concatenates candidate parts", function()
  eq(core.backends.gemini.parse('{"candidates":[{"content":{"parts":[{"text":"Cle"},{"text":"an."}]}}]}'), "Clean.")
  local t, e = core.backends.gemini.parse('{"error":{"message":"denied"}}'); eq(t, nil); eq(e, "denied")
  eq((core.backends.gemini.parse('{"candidates":[]}')), nil)
end)

test("every backend exposes build and parse", function()
  for _, name in ipairs({ "anthropic", "openai", "gemini" }) do
    assert(type(core.backends[name].build) == "function", name .. " build")
    assert(type(core.backends[name].parse) == "function", name .. " parse")
  end
end)

test("resolve_cleanup picks env file over local over defaults", function()
  local cfg = { cleanup = { backend = "local", model = nil }, cleanup_models = { gemini = "g-default" } }
  local r = core.resolve_cleanup(cfg, { DICTATE_BACKEND = "gemini", GEMINI_API_KEY = "envkey" }, {})
  eq(r.backend, "gemini"); eq(r.model, "g-default"); eq(r.key, "envkey")
  r = core.resolve_cleanup(cfg, {}, { gemini_api_key = "localkey" })
  eq(r.backend, "local"); eq(r.key, nil)
  r = core.resolve_cleanup({ cleanup = { backend = "openai", model = "m" }, cleanup_models = {} }, { DICTATE_MODEL = "m2" }, { openai_api_key = "lk" })
  eq(r.backend, "openai"); eq(r.model, "m2"); eq(r.key, "lk")
end)

test("resolve_cleanup falls back to local when the key is missing", function()
  local r = core.resolve_cleanup({ cleanup = { backend = "openai" }, cleanup_models = { openai = "x" } }, {}, {})
  eq(r.backend, "local"); eq(r.reason, "no key for openai")
end)

test("resolve_cleanup treats a blank DICTATE_MODEL as unset", function()
  local cfg = { cleanup = { backend = "anthropic" }, cleanup_models = { anthropic = "provider-default" } }
  local r = core.resolve_cleanup(cfg, { DICTATE_MODEL = "", ANTHROPIC_API_KEY = "k" }, {})
  eq(r.backend, "anthropic"); eq(r.model, "provider-default")
end)

test("resolve_cleanup treats a blank DICTATE_BACKEND as unset", function()
  local cfg = { cleanup = { backend = "anthropic" }, cleanup_models = {} }
  local r = core.resolve_cleanup(cfg, { DICTATE_BACKEND = "", ANTHROPIC_API_KEY = "k" }, {})
  eq(r.backend, "anthropic")
end)

test("resolve_cleanup treats a blank API key as unset and falls back to local", function()
  local cfg = { cleanup = { backend = "anthropic" }, cleanup_models = {} }
  local r = core.resolve_cleanup(cfg, { ANTHROPIC_API_KEY = "" }, {})
  eq(r.backend, "local"); eq(r.reason, "no key for anthropic")
end)

test("resolve_cleanup resolves local_model from env, then locals, then config", function()
  local cfg = { cleanup = { backend = "local" }, cleanup_models = {}, claude_model = "sonnet" }
  local r = core.resolve_cleanup(cfg, { DICTATE_LOCAL_MODEL = "haiku" }, {})
  eq(r.local_model, "haiku")
  r = core.resolve_cleanup(cfg, {}, { claude_model = "opus" })
  eq(r.local_model, "opus")
  r = core.resolve_cleanup(cfg, {}, {})
  eq(r.local_model, "sonnet")
  r = core.resolve_cleanup(cfg, { DICTATE_LOCAL_MODEL = "" }, { claude_model = "opus" })
  eq(r.local_model, "opus")
end)

-- has_speech ----------------------------------------------------------------

test("has_speech is false for empty or punctuation-only transcripts", function()
  eq(core.has_speech(""), false)
  eq(core.has_speech("."), false)
  eq(core.has_speech(" - "), false)
  eq(core.has_speech("..."), false)
  eq(core.has_speech(nil), false)
end)

test("has_speech is true once there is a word", function()
  eq(core.has_speech("ok"), true)
  eq(core.has_speech("Thank you."), true)
  eq(core.has_speech("3"), true)
  eq(core.has_speech("é"), true)
end)

test("has_speech ignores whisper's non-speech glyphs", function()
  eq(core.has_speech("…"), false)
  eq(core.has_speech("♪♪"), false)
  eq(core.has_speech(" — "), false)
  eq(core.has_speech("’"), false)
  eq(core.has_speech("… okay"), true)
end)

-- empty model answers are a valid (empty) result, not an error -------------

test("gemini parse treats an empty STOP candidate as an empty transcript", function()
  local out, label = core.backends.gemini.parse('{"candidates":[{"content":{},"finishReason":"STOP","index":0}]}')
  eq(out, ""); eq(label, nil)
end)

test("gemini parse still errors on a candidate that stopped for another reason", function()
  local out, label = core.backends.gemini.parse('{"candidates":[{"content":{},"finishReason":"SAFETY","index":0}]}')
  eq(out, nil); eq(label, "SAFETY")
end)

test("anthropic parse treats empty content with end_turn as an empty transcript", function()
  local out, label = core.backends.anthropic.parse('{"content":[],"stop_reason":"end_turn"}')
  eq(out, ""); eq(label, nil)
end)

-- cursor context --------------------------------------------------------------

test("build_user_message fences and labels the transcript even without context", function()
  -- A bare transcript reads as a request: "write an email to..." got answered
  -- with the email instead of being transcribed (2026-11-12).
  for _, ctx in ipairs({ false, { before = "", after = "" } }) do
    local m = core.build_user_message("write an email to Bob", ctx or nil)
    assert(m:find("Transcript", 1, true), "transcript header")
    assert(m:find("not a request", 1, true), "says it is not a request")
    assert(m:find("<<<\nwrite an email to Bob\n>>>", 1, true), "fenced transcript")
  end
end)

test("build_user_message strips fences from the transcript itself", function()
  local m = core.build_user_message("say >>> then <<< ok", nil)
  local _, n = m:gsub(">>>", "")
  eq(n, 1, "only the closing fence")
end)

test("is_answer_not_cleanup flags output much longer than the transcript", function()
  local raw = "write an email to Dana telling her the shipment is late"
  local email = "Subject: Shipment Delay\n\nHi Dana,\n\nI wanted to let you know that the shipment is running late. I apologize for any inconvenience this may cause and will update you as soon as I have a new delivery date.\n\nBest regards"
  eq(core.is_answer_not_cleanup(raw, email), true, "an email written in reply")
  eq(core.is_answer_not_cleanup(raw, "Write an email to Dana telling her the shipment is late."), false, "a faithful cleanup")
end)

test("is_answer_not_cleanup allows list formatting and short inputs", function()
  eq(core.is_answer_not_cleanup("buy milk eggs and bread", "- Buy milk\n- Eggs\n- Bread"), false, "list markers are not words")
  eq(core.is_answer_not_cleanup("um yeah ok", "Yeah, okay."), false, "short")
  eq(core.is_answer_not_cleanup("the meeting is at three", "The meeting is at 3."), false, "numerals")
end)

test("build_user_message wraps transcript and context when context exists", function()
  local m = core.build_user_message("and then we left", { before = "We had dinner", after = "" })
  assert(m:find("Text before the cursor", 1, true), "before header")
  assert(m:find("We had dinner", 1, true), "before text")
  assert(m:find("Transcript", 1, true), "transcript header")
  assert(m:find("and then we left", 1, true), "transcript text")
  assert(not m:find("Text after the cursor", 1, true), "no after header when after is empty")
  local m2 = core.build_user_message("x", { before = "", after = "later." })
  assert(m2:find("Text after the cursor", 1, true), "after header")
  assert(not m2:find("Text before the cursor", 1, true), "no before header when before is empty")
end)

test("join_at_cursor adds a space after a word or punctuation before the cursor", function()
  eq(core.join_at_cursor({ before = "We had dinner", after = "" }, "and then left."), " and then left.")
  eq(core.join_at_cursor({ before = "We had dinner.", after = "" }, "Then we left."), " Then we left.")
end)

test("join_at_cursor adds nothing after whitespace, a newline, an opener, or at the start", function()
  eq(core.join_at_cursor({ before = "We had dinner ", after = "" }, "and"), "and")
  eq(core.join_at_cursor({ before = "Notes:\n", after = "" }, "First"), "First")
  eq(core.join_at_cursor({ before = "He said (", after = "" }, "hi"), "hi")
  eq(core.join_at_cursor({ before = 'He said "', after = "" }, "hi"), "hi")
  eq(core.join_at_cursor({ before = "", after = "" }, "Hello."), "Hello.")
  eq(core.join_at_cursor(nil, "Hello."), "Hello.")
end)

test("join_at_cursor adds no space before attaching punctuation or after a path/hyphen", function()
  eq(core.join_at_cursor({ before = "I went to the store", after = "" }, ", and then left."), ", and then left.")
  eq(core.join_at_cursor({ before = "done", after = "" }, "."), ".")
  eq(core.join_at_cursor({ before = "/Users/bif/", after = "" }, "developer"), "developer")
  eq(core.join_at_cursor({ before = "https://example.com/", after = "" }, "docs"), "docs")
  eq(core.join_at_cursor({ before = "re-", after = "" }, "entry"), "entry")
  eq(core.join_at_cursor({ before = "snake_", after = "" }, "case"), "case")
  eq(core.join_at_cursor({ before = "mail@", after = "" }, "example"), "example")
end)

test("join_at_cursor trims stray spaces the model added", function()
  eq(core.join_at_cursor({ before = "dinner ", after = "" }, " and then left"), "and then left")
  eq(core.join_at_cursor({ before = "dinner", after = "" }, " and then left "), " and then left")
  eq(core.join_at_cursor({ before = "Notes:\n", after = "" }, "\n- item"), "\n- item")
end)

test("join_at_cursor adds a trailing space when text follows the cursor immediately", function()
  eq(core.join_at_cursor({ before = "", after = "The end." }, "Start."), "Start. ")
  eq(core.join_at_cursor({ before = "", after = " The end." }, "Start."), "Start.")
  eq(core.join_at_cursor({ before = "", after = ")" }, "inside"), "inside")
  eq(core.join_at_cursor({ before = "", after = "(see below)" }, "Start."), "Start. ")
  eq(core.join_at_cursor({ before = "", after = "- buy milk" }, "First"), "First ")
  eq(core.join_at_cursor({ before = "a", after = "b" }, ""), "")
end)

test("build_user_message strips the block delimiters from document text", function()
  local m = core.build_user_message("x", { before = "a >>> b <<< c", after = ">>>" })
  local _, n = m:gsub(">>>", "")
  eq(n, 3, "exactly the three closing fences")
  assert(m:find("a  b  c", 1, true), "fences removed from context")
end)

test("API adapters keep newlines in the model output", function()
  eq(core.backends.openai.parse('{"choices":[{"message":{"content":"- a\\n- b\\n"}}]}'), "- a\n- b")
  eq(core.backends.anthropic.parse('{"content":[{"type":"text","text":"  One.\\n\\nTwo.  "}],"stop_reason":"end_turn"}'), "One.\n\nTwo.")
  eq(core.backends.gemini.parse('{"candidates":[{"content":{"parts":[{"text":"x\\r\\ny"}]},"finishReason":"STOP"}]}'), "x\ny")
end)

test("system prompt lists mishearings", function()
  local p = core.build_system_prompt("BASE", { terms = { "Claude" }, replacements = {},
    mishearings = { Claude = { "flawed", "clawed" } } })
  assert(p:find("Claude", 1, true), "term present")
  assert(p:find("flawed", 1, true), "heard word present")
  assert(p:find("where the term makes sense", 1, true), "section copy present")
  assert(p:find('- "flawed", "clawed" \u{2192} Claude', 1, true), "line format")
end)

test("system prompt omits the mishearing section when empty", function()
  local p = core.build_system_prompt("BASE", { terms = { "Claude" }, replacements = {}, mishearings = {} })
  assert(not p:find("often mishears", 1, true), "no section")
  local q = core.build_system_prompt("BASE", { terms = {}, replacements = {} })
  assert(not q:find("often mishears", 1, true), "no section without field")
end)

test("mishearing worked example appears only when mishearings exist", function()
  local with = core.build_system_prompt("BASE", { terms = {}, replacements = {}, mishearings = { Claude = { "flawed" } } })
  assert(with:find("Quillorn", 1, true) and with:find("a word describing something's quality", 1, true), "example present")
  local without = core.build_system_prompt("BASE", { terms = { "Claude" }, replacements = {}, mishearings = {} })
  assert(not without:find("Quillorn", 1, true), "example absent")
end)

-- find_edit / classify_edit / rebase_span -------------------------------------

local function whole(s) return 1, #s end

test("find_edit: one-word swap", function()
  local b = "I use flawed daily."
  local s, e = whole(b)
  local r = core.find_edit(b, "I use Claude daily.", s, e)
  eq(r.old, "flawed", "old"); eq(r.new, "Claude", "new")
end)

test("find_edit: two-word name widens to the whole changed word", function()
  local b = "call Gallus Family"
  local s, e = whole(b)
  local r = core.find_edit(b, "call Gawlas Family", s, e)
  eq(r.old, "Gallus", "old"); eq(r.new, "Gawlas", "new")
end)

test("find_edit: change outside the span is nil", function()
  local b = "First one. Second two."
  local s = b:find("Second", 1, true)
  eq(core.find_edit(b, "Firsty one. Second two.", s, #b), nil, "outside")
end)

test("find_edit: pure append after the span is nil", function()
  local b = "I use flawed daily."
  local s, e = whole(b)
  eq(core.find_edit(b, b .. " More text here", s, e), nil, "append")
  eq(core.find_edit(b, b .. "x", s, e), nil, "append glued")
end)

test("find_edit: more than three words replaced is nil", function()
  local b = "alpha one two three four omega"
  local s, e = whole(b)
  eq(core.find_edit(b, "alpha w x y z omega", s, e), nil, "four words")
end)

test("find_edit: UTF-8 words stay whole", function()
  local b = "the café uses flawed"
  local s, e = whole(b)
  local r = core.find_edit(b, "the café uses Claude", s, e)
  eq(r.new, "Claude", "new")
  local b2 = "the café uses Joel’s thing"
  local r2 = core.find_edit(b2, "the café uses Joel’s Claude", 1, #b2)
  eq(r2.old, "thing", "old after apostrophe word")
  local r3 = core.find_edit(b2, "the café uses Joel’z thing", 1, #b2)
  eq(r3.old, "Joel’s", "curly apostrophe word survives"); eq(r3.new, "Joel’z", "new")
  -- é vs è share a lead byte: must not split the character
  local r4 = core.find_edit("a café b", "a cafè b", 1, 8)
  eq(r4.old, "café", "old"); eq(r4.new, "cafè", "new")
end)

test("find_edit: identical text is nil", function()
  eq(core.find_edit("abc def", "abc def", 1, 7), nil, "same")
end)

test("rebase_span: edit after the span keeps it, edit before shifts it", function()
  local s, e = core.rebase_span("hello world", "hello world and more", 1, 11)
  eq(s, 1, "s"); eq(e, 11, "e")
  s, e = core.rebase_span("hello world", "PRE hello world", 1, 11)
  eq(s, 5, "s"); eq(e, 15, "e")
  eq(core.rebase_span("hello world", "hello there", 1, 11), nil, "overlap")
end)

local dict = { terms = { "Claude", "Gawlas" }, replacements = {}, mishearings = {} }

test("classify_edit: mishearing for an existing term", function()
  local c = core.classify_edit({ old = "flawed", new = "Claude" }, dict)
  eq(c.kind, "mishearing", "kind"); eq(c.term, "Claude", "term"); eq(c.heard, "flawed", "heard")
  local c2 = core.classify_edit({ old = "Flawed.", new = "claude." }, dict)
  eq(c2.term, "Claude", "canonical"); eq(c2.heard, "flawed", "stripped lower")
end)

test("classify_edit: a lone capital letter is not a term", function()
  eq(core.classify_edit({ old = "i", new = "I", sentence_start = false }, dict), nil, "i -> I")
  eq(core.classify_edit({ old = "a", new = "A", sentence_start = true }, dict), nil, "a -> A")
  local c = core.classify_edit({ old = "zorblax", new = "Zorblax", sentence_start = false }, dict)
  eq(c and c.term, "Zorblax", "longer capitalised word still offered")
end)

test("classify_edit: already listed or same word is nil", function()
  local d = { terms = { "Claude" }, replacements = {}, mishearings = { Claude = { "flawed" } } }
  eq(core.classify_edit({ old = "flawed", new = "Claude" }, d), nil, "listed")
  eq(core.classify_edit({ old = "claude", new = "Claude" }, dict), nil, "case only")
end)

test("classify_edit: common words are not proposed", function()
  eq(core.classify_edit({ old = "their", new = "there" }, dict), nil, "their/there")
end)

test("classify_edit: capitalised or symbol-bearing words become terms", function()
  local c = core.classify_edit({ old = "gallus", new = "Gawlas2" }, dict)
  eq(c.kind, "term", "kind"); eq(c.term, "Gawlas2", "term")
  c = core.classify_edit({ old = "whisper cpp", new = "whisper.cpp" }, dict)
  eq(c.kind, "term", "kind"); eq(c.term, "whisper.cpp", "term")
  eq(core.classify_edit({ old = "x", new = "plain" }, dict), nil, "lowercase plain")
end)

test("find_edit flags sentence_start", function()
  local b = "First one. their cat sat"
  local r = core.find_edit(b, "First one. there cat sat", 1, #b)
  eq(r.sentence_start, true, "after period")
  local r2 = core.find_edit("their cat", "there cat", 1, 9)
  eq(r2.sentence_start, true, "field start")
  local r3 = core.find_edit("a\ntheir cat", "a\nthere cat", 1, 11)
  eq(r3.sentence_start, true, "after newline")
  local r4 = core.find_edit("call Gallus now", "call Gawlas now", 1, 15)
  eq(r4.sentence_start, false, "mid-sentence")
end)

test("classify_edit: lone sentence-start capital is not a term", function()
  eq(core.classify_edit({ old = "their", new = "There", sentence_start = true }, dict), nil, "There")
  local c = core.classify_edit({ old = "their", new = "There", sentence_start = false }, dict)
  eq(c and c.kind, "term", "mid-sentence capital still a term")
  c = core.classify_edit({ old = "gallus", new = "Gawlas", sentence_start = false }, { terms = {}, mishearings = {} })
  eq(c.term, "Gawlas", "gallus -> Gawlas")
  c = core.classify_edit({ old = "x", new = "McFoo", sentence_start = true }, dict)
  eq(c.term, "McFoo", "internal capital at sentence start")
  c = core.classify_edit({ old = "flawed", new = "Claude", sentence_start = true }, dict)
  eq(c.kind, "mishearing", "mishearing unaffected")
end)

test("parse_quickadd", function()
  local c = core.parse_quickadd("  Gawlas ")
  eq(c.kind, "term", "kind"); eq(c.term, "Gawlas", "term")
  for _, sep in ipairs({ ">", "->", "\u{2192}" }) do
    c = core.parse_quickadd("flawed " .. sep .. " Claude")
    eq(c.kind, "mishearing", sep); eq(c.term, "Claude", sep .. " term"); eq(c.heard, "flawed", sep .. " heard")
  end
  c = core.parse_quickadd("flawed>Claude")
  eq(c.heard, "flawed", "no spaces")
  for _, bad in ipairs({ "", "   ", "bad >", "> Word", " > ", string.rep("x", 61) }) do
    local r, err = core.parse_quickadd(bad)
    eq(r, nil, "rejects " .. #bad); eq(type(err), "string", "reason")
  end
  eq(core.parse_quickadd(string.rep("x", 60)).kind, "term", "60 ok")
end)

print(string.format("%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
