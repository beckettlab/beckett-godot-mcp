extends RefCounted
## Log capture over a runtime-compiled OS Logger (v1.9.1, extracted from mcp_runtime as
## part of the B7 split; since v1.11 the EDITOR's mcp_server runs its own instance too,
## for per-call error echo - see mark()/echo_since() at the bottom).
## Owns the ring buffer + the runtime-compiled OS Logger that feeds it, and answers the
## bridge's `logs` command. The Logger base class and OS.add_logger() are Godot 4.5+; on
## 4.2-4.4 install() is a graceful no-op and snapshot() reports capture_active=false so an
## empty buffer reads as "capture unavailable", never as "the game logged nothing".
##
## The sink itself is compiled FROM SOURCE at install time: it `extends Logger`, a class
## absent before 4.5, so it can't exist as parsed code anywhere in the addon — that is
## exactly what used to break parsing on older engines. Callbacks may arrive on any thread
## (the engine logs from workers too), hence the mutex around every ring touch.

const CAP := 800
const CallArgs := preload("res://addons/beckett/core/callargs.gd")  # `clear` can arrive as text from a lenient client

var _ring: Array = []
var _dropped := 0
var _seq := 0  # monotonic id stamped on every entry - the error-echo window cursor (v1.11)
var _mutex := Mutex.new()
var _logger: Object = null


## Install the OS Logger (4.5+; no-op otherwise). Safe to call once from the runtime's _ready.
func install() -> void:
	if not ClassDB.class_exists("Logger") or not OS.has_method("add_logger"):
		return
	var src := "\n".join([
		"extends Logger",
		"var host",
		"func _log_message(message, error):",
		"\tif host != null: host._on_message(message, error)",
		"func _log_error(function, file, line, code, rationale, editor_notify, error_type, script_backtraces):",
		"\tif host != null: host._on_error(function, file, line, code, rationale, error_type, script_backtraces)",
	])
	var gd := GDScript.new()
	gd.source_code = src
	if gd.reload() != OK:
		return
	var sink: Object = gd.new()
	if sink == null:
		return
	sink.set("host", self)
	_logger = sink
	OS.call("add_logger", _logger)


func uninstall() -> void:
	if _logger != null:
		# OS.call(): OS.remove_logger() is compile-checked and absent on < 4.5; _logger is
		# only ever non-null on 4.5+, so this dynamic call is only reached where it exists.
		OS.call("remove_logger", _logger)
		_logger = null


## Called by the compiled Logger on every print() (and stderr writes).
func _on_message(message: String, error: bool) -> void:
	_push({"type": "stderr" if error else "print", "t": Time.get_ticks_msec(), "text": message})


## Called by the compiled Logger on every error/warning — including runtime SCRIPT errors,
## with their stack trace(s) in script_backtraces (ScriptBacktrace.format()).
func _on_error(function: String, file: String, line: int, code: String, rationale: String, error_type: int, script_backtraces: Array) -> void:
	var bt := ""
	for b in script_backtraces:
		# Duck-typed instead of `b is ScriptBacktrace`: that class is Godot 4.5+, and a
		# parse-time type reference would break this file on < 4.5. We only reach here from
		# the 4.5+ sink anyway, where these are genuine ScriptBacktraces.
		if b is Object and b.has_method("format") and b.has_method("is_empty") and not b.is_empty():
			bt += b.format(0, 2)
	_push({
		"type": _err_type_name(error_type),
		"t": Time.get_ticks_msec(),
		"function": function, "file": file, "line": line,
		"rationale": rationale if str(rationale) != "" else code,
		"backtrace": bt,
	})


func _err_type_name(t: int) -> String:
	# Logger.ERROR_TYPE_* values (Godot 4.5+): ERROR=0, WARNING=1, SCRIPT=2, SHADER=3.
	# Inlined as literals so this file parses on < 4.5 where the Logger class is absent.
	match t:
		1:
			return "warning"
		2:
			return "script"
		3:
			return "shader"
		_:
			return "error"


func _push(e: Dictionary) -> void:
	_mutex.lock()
	_seq += 1
	e["seq"] = _seq
	_ring.append(e)
	if _ring.size() > CAP:
		_ring.pop_front()
		_dropped += 1
	_mutex.unlock()


## The `logs` bridge command: filtered, level-gated, newest-limited view of the ring.
func snapshot(msg: Dictionary) -> Dictionary:
	var level := str(msg.get("level", "error")).to_lower()
	var needle := str(msg.get("filter", ""))
	var limit: int = maxi(1, int(msg.get("limit", 100)))
	_mutex.lock()
	var snap: Array = _ring.duplicate()
	var dropped := _dropped
	if CallArgs.flag(msg, "clear"):
		_ring.clear()
		_dropped = 0
	_mutex.unlock()
	var out: Array = []
	for e in snap:
		if not _level_pass(str(e.get("type", "")), level):
			continue
		if needle != "" and _entry_text(e).findn(needle) == -1:
			continue
		out.append(e)
	if out.size() > limit:
		out = out.slice(out.size() - limit, out.size())
	# capture_active tells the editor side whether the log sink is actually installed —
	# false on Godot < 4.5 (no Logger API). game_logs surfaces that distinction to the agent.
	return {"ok": true, "entries": out, "count": out.size(), "dropped": dropped, "buffer_size": snap.size(), "capture_active": _logger != null}


func _level_pass(ty: String, level: String) -> bool:
	if level == "all":
		return true
	var is_err := ty == "error" or ty == "script" or ty == "shader"
	if level == "warning":
		return is_err or ty == "warning"
	return is_err


func _entry_text(e: Dictionary) -> String:
	if e.has("text"):
		return str(e["text"])
	return "%s %s %s" % [str(e.get("file", "")), str(e.get("rationale", "")), str(e.get("backtrace", ""))]


# ---------------------------------------------------------------- error echo (v1.11)

## Sequence high-water mark. Take one BEFORE running a tool handler, then hand it to
## echo_since() after: everything pushed in between happened during that handler.
func mark() -> int:
	_mutex.lock()
	var s := _seq
	_mutex.unlock()
	return s


## True when the compiled Logger is actually installed (Godot 4.5+).
func capture_active() -> bool:
	return _logger != null


## Errors/warnings (never prints) pushed after mark `m`, compacted for a tool response.
## Handlers run synchronously on the main thread, so entries in this window were almost
## certainly caused by that handler; the known blind spots are worker-thread logs that
## interleave and errors deferred past the handler's return.
func echo_since(m: int, cap: int = 8) -> Array:
	_mutex.lock()
	var snap: Array = _ring.duplicate()
	_mutex.unlock()
	var out: Array = []
	var total := 0
	for e in snap:
		if int(e.get("seq", 0)) <= m:
			continue
		var ty := str(e.get("type", ""))
		if ty == "print" or ty == "stderr":
			continue
		total += 1
		if out.size() < cap:
			var entry := {
				"severity": ty,
				"message": str(e.get("rationale", "")),
				"where": "%s:%d in %s" % [str(e.get("file", "")), int(e.get("line", 0)), str(e.get("function", ""))],
			}
			var bt := str(e.get("backtrace", ""))
			if not bt.is_empty():
				entry["backtrace"] = bt.substr(0, 400)
			out.append(entry)
	if total > out.size():
		out.append({"severity": "note", "message": "+%d more engine error(s) in this window - see logs_read (editor) / game_logs (game)" % (total - out.size())})
	return out


# ---------------------------------------------------------------- errors of a playtest (1.18)

static var _re_frame: RegEx = null
static var _re_digits: RegEx = null


## The errors (script, engine, push_error, shader; never a warning or a print) pushed after mark `m`, oldest first, for the
## playtest assert no_errors and op=fuzz: [{severity, message, where, backtrace, signature}], at most 20. Left out are those
## Beckett's own scripts raised (an expression that reads a missing node logs "Node not found" itself). Reads the ring from
## its end, so a caller that asks every frame only pays for what is new.
func errors_since(m: int) -> Array:
	var fresh: Array = []
	_mutex.lock()
	var i := _ring.size() - 1
	while i >= 0 and int(_ring[i]["seq"]) > m:
		fresh.append(_ring[i])
		i -= 1
	_mutex.unlock()
	fresh.reverse()
	return errors_in(fresh)


## The same, from entries of the ring (the `logs` command hands them to the editor's own run of a suite).
static func errors_in(entries: Array) -> Array:
	var out: Array = []
	for e in entries:
		if ["print", "stderr", "warning"].has(str(e["type"])):
			continue
		var at := place_of(e)
		var sig := signature(e)
		if str(at["file"]).begins_with("res://addons/beckett/"):
			continue
		var frames := Array(str(e.get("backtrace", "")).split("\n")).filter(func(l: String) -> bool: return not l.contains("(res://addons/beckett/"))
		out.append({"severity": str(e["type"]), "message": str(e.get("rationale", "")).left(300), "signature": sig,
			"where": "%s:%d in %s" % [at["file"], at["line"], at["function"]], "backtrace": "\n".join(PackedStringArray(frames)).left(600)})
		if out.size() >= 20:
			break
	return out


## Where an error came from: the first project script frame of its backtrace, else the place the engine names.
static func place_of(e: Dictionary) -> Dictionary:
	if _re_frame == null:
		_re_frame = RegEx.create_from_string("\\[\\d+\\]\\s+(.+?)\\s+\\((res://[^)]+?):(\\d+)\\)")
	var m := _re_frame.search(str(e.get("backtrace", "")))
	if m != null:
		return {"file": m.get_string(2), "line": m.get_string(3).to_int(), "function": m.get_string(1)}
	return {"file": str(e.get("file", "")), "line": int(e.get("line", 0)), "function": str(e.get("function", ""))}


## What makes two errors the same one: the kind, the text with every number as # (object ids, counts, positions), the script
## and the function. No line number, so an edit further up in the file does not turn a known error into a new one.
static func signature(e: Dictionary) -> String:
	var at := place_of(e)
	return "%s: %s @ %s %s" % [str(e.get("type", "")), _plain(str(e.get("rationale", "")).left(300)), at["file"], at["function"]]


static func is_ignored(sig: String, ignore: Array) -> bool:
	for t in ignore:
		var text := _plain(str(t)).strip_edges()
		if not text.is_empty() and _plain(sig).contains(text):
			return true
	return false


## The playtest assert {type: no_errors, ignore: [texts]}: did the game log an error while the suite ran? `errors` is what
## errors_since gave, `captured` whether this engine lets anyone listen (4.5+).
static func judge(errors: Array, captured: bool, a: Dictionary) -> Dictionary:
	if not captured:
		return {"status": "skip", "detail": "no_errors skipped: this Godot cannot hand over a game's errors (it needs 4.5+)"}
	var ignore: Array = a["ignore"] if a.get("ignore") is Array else ([a["ignore"]] if a.get("ignore") is String else [])
	var bad := errors.filter(func(e: Dictionary) -> bool: return not is_ignored(str(e["signature"]), ignore))
	if bad.is_empty():
		return {"status": "pass", "detail": "no_errors: the game logged none%s" % ("" if errors.is_empty() else " but the %d it is told to ignore" % errors.size())}
	return {"status": "fail", "detail": "no_errors: %s (%s)%s" % [bad[0]["message"], bad[0]["where"], "" if bad.size() == 1 else ", and %d more" % (bad.size() - 1)], "errors": bad.slice(0, 5)}


static func _plain(s: String) -> String:
	if _re_digits == null:
		_re_digits = RegEx.create_from_string("\\d+")
	return _re_digits.sub(s, "#", true)
