@tool
extends RefCounted

## What Beckett changed in this project, kept so that `batch_execute op=undo` can take it back (1.18).
##
## mcp_server.gd opens a window around every tools/call (begin, end). Inside it a tool that is about to write a file
## says so (before). Once the file really changed, its old bytes go to files/<sha256> and one line to log.jsonl. A call
## that changed something is one CHANGE with a number, and every undo step it makes in the editor carries that number in
## its name ("MCP create_node Sprite2D #12", see step). So the editor's own undo history says whose each step is: one
## without a number was made by hand.
##
## It lives in res://.beckett/changes/: out of git (.beckett/.gitignore), out of exports (core/export_filter.gd), still
## there after an editor restart, and it needs no git. Not followed: files changed without a Beckett tool, what a game
## or the headless runner writes, exports and builds, and files outside res:// and user://.
##
## This file records and reads the undo histories. tools/change_undo.gd decides what goes back and restores it.

const PathGuard := preload("res://addons/beckett/core/path_guard.gd")
const Reflect := preload("res://addons/beckett/core/reflection.gd")

const DIR := "res://.beckett/changes/"
const PROJECT_FILE := "res://project.godot"
## Kept content, all changes together, as it lies on disk (compressed). Past it the oldest changes go.
const MAX_BYTES := 256 * 1024 * 1024
const MAX_DAYS := 30
## A bigger file is known by its hash alone: undo can say that it changed, not bring it back.
const FILE_MAX := 64 * 1024 * 1024
## The state of a file that is there and cannot be read. Never "", which means there is no file.
const UNREADABLE := "?"

static var dir := ""                  # where the log is; "" = nothing is followed (no running server, or a linked folder)
static var undo_redo: Object = null   # the editor's EditorUndoRedoManager
static var pending := {}              # resource file -> [change]: unsaved edits of the editor's copy; 0 = made by hand

static var _recs: Array = []   # the log, oldest first
static var _at := {}           # "<change> <file>" -> its record in _recs
static var _gone := {}         # session (or "all") -> its newest change the caps let go
static var _last := 0          # the newest change number given out
static var _bytes := 0         # what files/ takes
static var _read := ""         # the folder _recs was read from
static var _torn := false      # the log ends in half a line (the editor died writing it)
static var _call := {}         # the tools/call running now
static var _tabs := {}         # open scene -> see tab()
static var _typed := {}        # see typed_in
static var _typed_at := -1     # the frame it was looked up in


## Follow this project's changes: the server calls it when it starts serving.
## shortcut: one editor per project folder; a second one on the same folder gives out the same numbers.
static func start(at: String = DIR) -> void:
	var linked := not PathGuard.write_path_error(at + "log.jsonl").is_empty() or not PathGuard.write_path_error(at + "files/x").is_empty()
	dir = "" if linked else at


# ---------------------------------------------------------------- the window around a call

static func begin(tool: String, who: String, by: String = "") -> void:
	_call = {"tool": tool, "s": who, "by": PathGuard._plain(by).left(60), "n": 0, "files": {}, "values": {}, "edits": {}, "undid": {}}
	for path in open_scenes():  # what each open scene's file holds, noted before this call can change it
		var h := history_of(path)
		if h != null:
			tab(path, h)


static func end() -> void:
	if not dir.is_empty():
		var files: Dictionary = _call.get("files", {})
		for path in files:
			wrote(path)
		for key in _call.get("values", {}):
			var old: Variant = _call["values"][key]
			if value_text(key) != _text(old):
				var read := not files.has(PROJECT_FILE) or unread(FileAccess.get_file_as_string(PROJECT_FILE)).is_empty()
				_add({"key": key, "was": _text(old), "now": value_text(key), "val": Marshalls.variant_to_base64(old), "live": old, "disk": state(PROJECT_FILE) if read else ""})
		for file in _call.get("edits", {}):
			_add({"key": file, "edit": true, "disk": _call["edits"][file]})
		if _bytes > MAX_BYTES:
			_prune()
	_call = {}


## The session whose call this is, "" outside one.
static func session() -> String:
	return str(_call.get("s", ""))


## Who is calling, for work that goes on after the call (playtest op=fuzz saves what it finds minutes later).
static func caller() -> Array:
	return [str(_call.get("tool", "")), session(), str(_call.get("by", ""))]


## `work` recorded as `who`'s: as a change of its own when no call is running.
static func under(who: Array, work: Callable) -> Variant:
	if not _call.is_empty():
		return work.call()
	begin(who[0], who[1], who[2])
	var out: Variant = work.call()
	end()
	return out


## This call is an undo, and what it is about to do to `key` takes back these changes of it: its record says so. For a
## later undo the two cancel out (change_undo.gd, _live). A scene can also be saved again without some edits (`steps`):
## the saves these were in are then the changes taken back, and `keeps` the edits of them that stay in the file.
static func takes_back(key: String, changes: Array, keeps: Array = [], undone: Array = []) -> void:
	_call["undid"][key] = {"undid": changes, "keeps": keeps, "steps": undone}


## This call's change number, given out when it first changes something. 0 = nothing is followed.
static func number() -> int:
	if _call.is_empty() or dir.is_empty():
		return 0
	if int(_call["n"]) == 0:
		records()
		_last += 1
		_call["n"] = _last
	return int(_call["n"])


# ---------------------------------------------------------------- files

## This call is about to write or delete `path`: keep what it holds now. Call it before the folder is made. A save of
## what the editor holds adds the changes that save writes (`holds`), and a mark when edits made by hand go with them:
## "by_hand", or "as" when the scene is saved under a name that is not its own.
static func before(path: String, holds: Variant = null, mark: String = "") -> void:
	var key := _key(path)
	if key.is_empty():
		return
	var files: Dictionary = _call["files"]
	if not files.has(key):
		var e := {"was": state(key)}
		if e["was"] == "":
			if not _new_folder(key).is_empty():
				e["dir"] = _new_folder(key)
		elif fits(key):
			e["bytes"] = FileAccess.get_file_as_bytes(key)
		files[key] = e
	if holds != null:
		files[key]["holds"] = (files[key].get("holds", []) as Array) + (holds as Array)
		if not mark.is_empty():
			files[key][mark] = true


## Has this call said that it writes `path`?
static func writes(path: String) -> bool:
	return (_call["files"] as Dictionary).has(_key(path))


## `path` is written: log it now and not at end(), so it is on record before the editor reloads or imports it.
static func wrote(path: String) -> void:
	var key := _key(path)
	if key.is_empty() or not (_call["files"] as Dictionary).has(key):
		return
	var e: Dictionary = _call["files"][key]
	var now := state(key)
	if now == str(e.get("now", e["was"])):
		return
	if e.has("bytes"):
		e["size"] = _keep(e["was"], e["bytes"])
		e.erase("bytes")
	e["now"] = now
	var rec := e.duplicate()
	rec["key"] = key
	_add(rec)
	pending.erase(key)


## What a file holds: its sha256, "" when there is none, UNREADABLE when it cannot be read.
static func state(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	var sha := FileAccess.get_sha256(path)
	return UNREADABLE if sha.is_empty() else sha


## Is a file small enough to be kept?
static func fits(path: String) -> bool:
	return _length(path) <= FILE_MAX


## The content kept under `sha`, or null when it was not kept or the copy is damaged.
static func kept(sha: String) -> Variant:
	if not _is_sha(sha) or not FileAccess.file_exists(dir + "files/" + sha):
		return null
	var f := FileAccess.open_compressed(dir + "files/" + sha, FileAccess.READ, FileAccess.COMPRESSION_ZSTD)
	if f == null or f.get_length() > FILE_MAX:
		return null
	var bytes := f.get_buffer(f.get_length())
	return bytes if _sha(bytes) == sha else null


## The log's name for a file, "" for one it does not follow (_follows): Beckett's own private files (the token, the port,
## this log) and everything outside res:// and user://.
static func _key(path: String) -> String:
	if _call.is_empty() or dir.is_empty():
		return ""
	var key := ProjectSettings.localize_path(path).simplify_path()
	return key if _follows(key) else ""


static func _follows(key: String) -> bool:
	var low := key.to_lower()
	return (low.begins_with("res://") or low.begins_with("user://")) and not low.begins_with(dir) and low.get_base_dir() != "res://.beckett"


## The topmost folder a write to `key` has to make, "" when its folder is there.
static func _new_folder(key: String) -> String:
	var made := ""
	var at := key.get_base_dir()
	while not DirAccess.dir_exists_absolute(at) and at.get_base_dir() != at:
		made = at
		at = at.get_base_dir()
	return made


static func _length(path: String) -> int:
	var f := FileAccess.open(path, FileAccess.READ)
	return f.get_length() if f != null else 0


static func _sha(bytes: PackedByteArray) -> String:
	if bytes.is_empty():
		return "".sha256_text()  # HashingContext refuses an empty chunk
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	ctx.update(bytes)
	return ctx.finish().hex_encode()


static func _is_sha(text: String) -> bool:
	return text.length() == 64 and text.is_valid_hex_number()


## Store `bytes` under their hash and return what they take on disk, 0 when they cannot be stored (undo then finds no
## copy and says so). A cloned project can hold anything under that name, a link included: only a good copy is left there.
static func _keep(sha: String, bytes: PackedByteArray) -> int:
	var at := dir + "files/" + sha
	if kept(sha) == null:
		if not _inside(dir + "files/x"):
			return 0
		DirAccess.remove_absolute(at)
		DirAccess.make_dir_recursive_absolute(dir + "files")
		var f := FileAccess.open_compressed(at, FileAccess.WRITE, FileAccess.COMPRESSION_ZSTD) if _inside(at) else null
		if f == null:
			return 0
		f.store_buffer(bytes)
		f.close()
		_bytes += _length(at)
	return _length(at)


## The record is written inside the project and nowhere else: any part of its path can have become a link since start().
static func _inside(at: String) -> bool:
	return PathGuard.write_path_error(at).is_empty()


# ---------------------------------------------------------------- project settings and plugins

## Records go by a key: a file's path, or one of these two.
static func is_value(key: String) -> bool:
	return key.begins_with("setting:") or key.begins_with("plugin:")


## This call is about to set "setting:<name>", or turn "plugin:<name>" on or off. The editor then writes all of
## project.godot from what it holds, so when the file has something else by now, its bytes are kept too.
static func before_value(key: String) -> void:
	if _call.is_empty() or (_call["values"] as Dictionary).has(key):
		return
	if Engine.is_editor_hint() and (_call["values"] as Dictionary).is_empty() and not unread(FileAccess.get_file_as_string(PROJECT_FILE)).is_empty():
		before(PROJECT_FILE)
	_call["values"][key] = _value(key)


## A setting that `text`, a project.godot, gives otherwise than the editor holds it: somebody wrote it into the file, and
## the editor has not read it. With `gone`, also one that somebody took out of the file. `also` has values that are as
## good as the editor's: {setting: text}. "" when there is none.
static func unread(text: String, gone: bool = false, also: Dictionary = {}) -> String:
	var file := ConfigFile.new()
	if file.parse(text) != OK:
		return "it cannot be parsed"
	var said := {"config_version": true, "application/config/features": true}  # the engine's own: every save writes them anew
	for section in file.get_sections():
		for key in file.get_section_keys(section):
			var setting: String = section.path_join(key)
			if not said.has(setting) and not _text(file.get_value(section, key)) in [value_text("setting:" + setting), also.get(setting)]:
				return setting
			said[setting] = true
	for p in ProjectSettings.get_property_list() if gone else []:
		var setting: String = p["name"]
		var plain := _text(ProjectSettings.property_get_revert(setting))  # the file leaves out what has its first value
		if not said.has(setting) and not value_text("setting:" + setting) in ["", plain] and not also.get(setting) in ["", plain]:
			return setting
	return ""


## What it holds now, spelled as project.godot spells it; "" = there is no such setting.
static func value_text(key: String) -> String:
	return _text(_value(key))


## The value a record's `was` stands for, as {value}; {} when it cannot be had: it holds objects (an input action's
## events), which are kept while the editor runs and are not read back from a file.
static func old_value(rec: Dictionary) -> Dictionary:
	if rec.has("live"):
		return {"value": rec["live"]}
	var v: Variant = Marshalls.base64_to_variant(str(rec.get("val", "")))
	return {"value": v} if _text(v) == str(rec["was"]) else {}


static func _value(key: String) -> Variant:
	if key.begins_with("plugin:"):
		return Engine.is_editor_hint() and EditorInterface.is_plugin_enabled(key.trim_prefix("plugin:"))
	var setting := key.trim_prefix("setting:")
	return ProjectSettings.get_setting(setting) if ProjectSettings.has_setting(setting) else null


static func _text(v: Variant) -> String:
	return "" if v == null else var_to_str(v)


# ---------------------------------------------------------------- edits in the editor

## The name for an undo step this call makes, with the change's number on it. `of` is what the step edits: a resource,
## or null for a node of the open scene. Ask for it before the edit.
static func step(text: String, of: Object = null) -> String:
	var n := number()
	if n == 0:
		return text
	_edited(of, n, false)
	return "%s #%d" % [text, n]


## An edit with no undo step (animation_manage, call_method): only reading the file again takes it back.
static func touched(of: Object = null) -> void:
	var n := number()
	if n > 0:
		_edited(of, n, true)


static func _edited(of: Object, n: int, loose: bool) -> void:
	var file := Reflect.open_scene_file()
	if of is Resource and not (of as Resource).resource_path.is_empty():
		file = (of as Resource).resource_path.get_slice("::", 0)
	if not (_call["edits"] as Dictionary).has(file):
		_call["edits"][file] = state(file)
	var h := history_of(file)
	var held: Array
	if h != null:
		held = tab(file, h)["loose"]
		if not loose:
			return  # the undo history of the open scene tells
	elif of is Resource and not file.is_empty():
		if not pending.has(file):
			pending[file] = [0] if copy_differs(file) else []
		held = pending[file]
	else:
		return
	if not held.has(n):
		held.append(n)


## batch_execute rolled its steps in the scene `file` back: this call edited nothing there, unless without an undo step.
static func rolled_back(file: String) -> void:
	var h := history_of(file)
	if h != null and not _call.is_empty() and not (tab(file, h)["loose"] as Array).has(_call["n"]):
		(_call["edits"] as Dictionary).erase(file)


## The version `h` stood at before this call: the steps the call made in it are on top, and carry its number.
static func version_before(h: UndoRedo) -> int:
	var version := h.get_version()
	var done := steps(h)
	while _call.get("n", 0) > 0 and not done.is_empty() and done.pop_back() == _call["n"]:
		version -= 1
	return version


## The editor is about to save what it holds: playing saves every edited scene, save_scene the front one (as `save_as`
## when that is given), and both the resource files edited in the editor. A save of nothing but a person's edits, into the
## file those were made on, is not Beckett's to take back.
static func before_saves(save_as: String = "") -> void:
	for path in open_scenes():
		var h := history_of(path)
		var held := unsaved(path, h) if h != null else [0]
		if h == null or held.is_empty() or held.max() > 0 or state(path) != tab(path, h)["disk"]:
			_before_save(path, held)
		if not save_as.is_empty() and path == Reflect.open_scene_file() and _key(save_as) != path:
			_before_save(save_as, held, "as")
	for file in pending:
		before_copy(file)


## `file` is about to be written from the copy of it the editor has loaded. The steps in the history that all resource
## edits share do not say which file they edit, so one made by hand after Beckett's edit of this file may be in it.
static func before_copy(file: String) -> void:
	var held: Array = pending.get(file, [])
	var ours := held.filter(func(n: int) -> bool: return n > 0)
	var done := steps(shared_history())
	while not ours.is_empty() and not done.is_empty() and done.back() > ours[0]:
		done.pop_back()
	_before_save(file, held + [0] if not ours.is_empty() and not done.is_empty() and done.back() == 0 else held)


static func _before_save(path: String, held: Array, mark: String = "by_hand") -> void:
	before(path, held.filter(func(n: int) -> bool: return n > 0), mark if held.has(0) else "")


## The editor saved an open scene (EditorPlugin.scene_saved, which fires while the save runs, the file already written).
static func on_scene_saved(path: String) -> void:
	if dir.is_empty():
		return
	wrote(path)
	var root := EditorInterface.get_edited_scene_root()
	# A name that is not open yet is the front scene's new one, which it gets right after this signal.
	var h := _history(root) if root != null and not open_scenes().has(path) else history_of(path)
	if h == null:
		return
	var id := h.get_instance_id()
	var t: Dictionary = _tabs.get(path, {})
	if t.get("h") == id and t["disk"] == state(path) and t["time"] == FileAccess.get_modified_time(path) and not unsaved(path, h).is_empty():
		return  # the signal also comes when nothing could be written (a read-only file)
	if t.get("h") == id and not (_call.get("files", {}) as Dictionary).has(path):
		_saved_by_hand(path, h)
	for other in _tabs.keys():
		if _tabs[other]["h"] == id:
			_tabs.erase(other)  # saved under another name: the tab is that file's now
	_saved_at(path, h, h.get_version())


## A person saved an open scene, and with it edits of Beckett's: the records of those say so.
static func _saved_by_hand(path: String, h: UndoRedo) -> void:
	var held := {}
	for n in _since_save(tab(path, h), h):
		held[n] = _at.get("%d true %s" % [n, path], {})
	for e in held.values():
		if not e.is_empty():
			e.merge({"now": state(path), "saved": _last}, true)
			_log(e)


## The scenes open in the editor; "" is a front scene that was never saved. They go by their roots where those can be had
## (4.5): from 4.7 on, get_open_scenes goes on giving the old name of a scene that was saved under another one.
static func open_scenes() -> Array:
	if dir.is_empty() or not Engine.is_editor_hint():
		return []
	var out := {}
	if EditorInterface.has_method("get_open_scene_roots"):
		for root in EditorInterface.call("get_open_scene_roots"):
			if root != null:
				out[root.scene_file_path] = true
	else:
		for path in EditorInterface.get_open_scenes():
			out[path] = true
	out.erase("")
	if EditorInterface.get_edited_scene_root() != null:
		out[Reflect.open_scene_file()] = true
	return out.keys()


## The undo history of an open scene, null when it is not open or no telling. The front one goes by its root. Any other
## tab goes by what is known of it (tab), else by its path: a resource that calls itself part of that scene has its
## history. The editor files a scene that was saved under another name under its old one, so that answer can be wrong.
static func history_of(path: String) -> UndoRedo:
	if undo_redo == null or not Engine.is_editor_hint():
		return null
	var root := EditorInterface.get_edited_scene_root()
	if root != null and root.scene_file_path == path:
		return _history(root)
	if path.is_empty():
		return null
	var known: Object = instance_from_id(_tabs[path]["h"]) if _tabs.has(path) else null
	if known != null:
		return known
	var probe := Resource.new()
	probe.resource_path = path + "::beckett"
	var h := _history(probe)
	return null if h != null and _tabs.values().any(func(t: Dictionary) -> bool: return t["h"] == h.get_instance_id()) else h


static func _history(of: Object) -> UndoRedo:
	var id := int(undo_redo.call("get_object_history_id", of))
	return undo_redo.call("get_history_undo_redo", id) if id > 0 else null


## The history that edits of resource files go to, null outside the editor.
static func shared_history() -> UndoRedo:
	return undo_redo.call("get_history_undo_redo", 0) if undo_redo != null else null


## The change each step of `h` belongs to, oldest first, up to where it stands now; 0 = made by hand.
static func steps(h: UndoRedo) -> Array:
	var out: Array = []
	if h != null:
		for i in h.get_current_action() + 1:
			out.append(step_number(h.get_action_name(i)))
	return out


static func step_number(action: String) -> int:
	var at := action.rfind(" #")
	var n := action.substr(at + 2)
	return int(n) if at > 0 and action.begins_with("MCP ") and n.is_valid_int() else 0


## What is known of an open scene:
##   h      its history
##   at     the version it stood at when it was last seen to move
##   saved  the version of it the file holds
##   disk   what the file held then, and time, when it was written
##   above  the changes whose steps the file holds and the scene does not, because somebody stepped back below the save
##   lost   those of them that an edit made down there has dropped from the history (_moved)
##   loose  the changes with an unsaved edit that has no undo step
## A history the editor just made (the scene was opened, or read again) stands at version 1, and that is what the file
## holds. One that is seen later (Beckett was just switched on) counts as saved where it stands when the editor says so.
static func tab(path: String, h: UndoRedo) -> Dictionary:
	if int((_tabs.get(path, {}) as Dictionary).get("h", 0)) != h.get_instance_id():
		_saved_at(path, h, h.get_version() if _dirty(path) == false else 1)
	return _tabs[path]


static func _saved_at(path: String, h: UndoRedo, version: int) -> void:
	_tabs[path] = {"h": h.get_instance_id(), "at": h.get_version(), "saved": version, "disk": state(path), "time": FileAccess.get_modified_time(path), "above": [], "lost": [], "loose": []}
	if not h.version_changed.is_connected(_moved):
		h.version_changed.connect(_moved)


## An undo history moved. Version numbers alone do not say what is saved: a step back and a new edit end on the number of
## the save, and the editor itself takes that scene for a saved one.
static func _moved() -> void:
	for t in _tabs.values():
		var h: UndoRedo = instance_from_id(t["h"])
		if h == null:
			continue
		if h.get_history_count() == 0 and h.get_version() == t["at"] + 1 and t["at"] == t["saved"]:
			t["saved"] += 1  # the editor cleared the history of a saved scene: up to 4.7, closing a tab of the Shader Editor clears all
		t["at"] = h.get_version()
		var below: int = t["saved"] - h.get_version()
		if not h.is_committing_action():
			var from := h.get_current_action() + 1
			t["above"] = range(from, from + maxi(0, below)).map(func(i: int) -> int: return step_number(h.get_action_name(i)) if i < h.get_history_count() else 0)
		elif below >= 0:
			t["lost"] += t["above"]
			t["above"] = []
			t["saved"] = h.get_version() - 1


## The editor's own word (4.7) on whether an open scene has unsaved edits, null when there is none: it has another name
## for the scene (see open_scenes), or two of this one.
static func _dirty(path: String) -> Variant:
	if not Engine.is_editor_hint() or not EditorInterface.has_method("get_unsaved_scenes") or EditorInterface.get_open_scenes().count(path) != 1:
		return null
	return Array(EditorInterface.call("get_unsaved_scenes")).has(path)


## In what an open scene differs from its file, as the change of each edit; 0 = made by hand, or no telling.
static func unsaved(path: String, h: UndoRedo) -> Array:
	var t := tab(path, h)
	var out: Array = t["above"] + t["lost"] + _since_save(t, h)
	# Text typed into a script or shader of the scene, a history that was cleared, or an edit that went past it.
	if typed_in(path) or h.get_version() - t["saved"] > steps(h).size() or (out.is_empty() and _dirty(path) == true):
		out.append(0)
	return out


## The edits in an open scene since it was saved, as the change of each; 0 = made by hand.
static func _since_save(t: Dictionary, h: UndoRedo) -> Array:
	var done := steps(h)
	return t["loose"] + done.slice(maxi(0, done.size() - maxi(0, h.get_version() - t["saved"])))


## Does the Script or the Shader Editor hold text that was never saved for this file, or for a script or shader built into
## it? Finding the tabs takes some 15 ms, so an answer is good for one frame.
static func typed_in(path: String) -> bool:
	if not Engine.is_editor_hint():
		return false
	if _typed_at != Engine.get_process_frames():
		_typed_at = Engine.get_process_frames()
		_typed = {}
		_look_at_shaders()
		_look_at_scripts()
	return _typed.get(path, false)


## _typed gets every file with a tab in the Shader Editor. A tab listens to the shader or include it edits, and counts its
## edits. A save of any scene marks all of them as saved, also a shader built into another scene: that one's file tells.
static func _look_at_shaders() -> void:
	for editor in EditorInterface.get_base_control().find_children("*", "ShaderTextEditor", true, false):
		for box: TextEdit in editor.find_children("*", "CodeEdit", true, false):
			for c in editor.get_incoming_connections():
				var of: Object = (c["signal"] as Signal).get_object()
				if of is Shader or of is ShaderInclude:
					var at: String = of.resource_path
					var file := at.get_slice("::", 0)
					var typed := box.get_version() != box.get_saved_version() or (at != file and box.has_undo() \
						and not FileAccess.get_file_as_string(file).contains(box.text.replace("\\", "\\\\").replace("\"", "\\\"")))
					_typed[file] = typed or _typed.get(file, false)


## Before 4.7 the Script Editor does not say what is unsaved when asked, but each tab counts its edits. The tabs of scripts
## are in the order of get_open_scripts. (A script's own source does not tell: the editor puts typed text there whenever it
## saves a scene, any scene.)
static func _look_at_scripts() -> void:
	var scripts := EditorInterface.get_script_editor()
	if scripts.has_method("get_unsaved_files"):  # 4.7
		for f in scripts.call("get_unsaved_files"):
			_typed[f.get_slice("::", 0)] = true
		return
	var open := scripts.get_open_scripts()
	var tabs := scripts.get_open_script_editors().filter(func(t: Control) -> bool: return t.get_class() == "ScriptTextEditor")
	for i in mini(open.size(), tabs.size()):
		var box: TextEdit = tabs[i].call("get_base_editor")
		if box.get_version() != box.get_saved_version():
			_typed[open[i].resource_path.get_slice("::", 0)] = true


## Does the copy of a resource file that the editor has loaded hold something the file does not? Scripts, scenes and
## imported files are the editor's own to read again: ProjectTools.refresh_loaded_copy leaves out the same ones. It leaves
## a shader with a tab in the Shader Editor too, so there only typed text counts. A file that does not load was written over
## what the copy holds: then the newest of `before`, what the file held earlier, that does load is compared.
static func copy_differs(path: String, before: Array = []) -> bool:
	var ext := path.get_extension().to_lower()
	if ext in ["gd", "cs", "tscn", "scn", "gdextension"] or not ResourceLoader.has_cached(path) \
			or not FileAccess.file_exists(path) or FileAccess.file_exists(path + ".import"):
		return false
	var typed := typed_in(path)
	if ext in ["gdshader", "gdshaderinc"] and _typed.has(path):
		return typed
	var loud := Engine.print_error_messages
	Engine.print_error_messages = false  # the write that broke the file has said so
	var fresh := ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE)
	for sha in before:
		if fresh == null:
			fresh = _load_kept(sha, ext)
	Engine.print_error_messages = loud
	return fresh != null and not Reflect.stored_differences(ResourceLoader.load(path), fresh).is_empty()


static func _load_kept(sha: String, ext: String) -> Resource:
	var bytes: Variant = kept(sha)
	var at := "user://beckett_undo_look." + ext
	var f := FileAccess.open(at, FileAccess.WRITE) if bytes != null else null
	if f == null:
		return null
	f.store_buffer(bytes)
	f.close()
	var out := ResourceLoader.load(at, "", ResourceLoader.CACHE_MODE_IGNORE)
	DirAccess.remove_absolute(at)
	return out


# ---------------------------------------------------------------- the log

## Every record, oldest first: {n, s, t, by, tool, key, undid?, keeps?, steps?} (see takes_back) plus
##   a file      {was, now, size?, dir?, holds?, by_hand?, as?}: states; `dir` is the topmost folder the write made
##   a value     {was, now, val, live?, disk}: key "setting:<name>" or "plugin:<name>"; `disk` is project.godot after it,
##               "" when that call also wrote something there that the editor has not read
##   an edit     {edit: true, disk, saved?, now?}: of the editor's copy of a scene or resource file, "" for a scene never
##               saved (known only while the editor runs); `disk` is what the file held then. With `saved`, a person saved
##               the scene with this edit in it, change #saved being the newest then, and the file holds `now` since
static func records() -> Array:
	if _read != dir and not dir.is_empty():
		_load()
	return _recs


## The newest change of `who` that the caps let go, 0 for none.
static func gone(who: String) -> int:
	return int(_gone.get(who, 0))


static func _add(rec: Dictionary) -> void:
	var full := {"n": number(), "s": _call["s"], "by": _call["by"], "tool": _call["tool"], "t": int(Time.get_unix_time_from_system())}
	full.merge(rec)
	full.merge((_call["undid"] as Dictionary).get(rec["key"], {}))
	_place(full)
	_log(full)


static func _log(rec: Dictionary) -> void:
	var log_file := dir + "log.jsonl"
	var f: FileAccess = null
	if _inside(log_file):
		DirAccess.make_dir_recursive_absolute(dir)
		f = FileAccess.open(log_file, FileAccess.READ_WRITE if FileAccess.file_exists(log_file) else FileAccess.WRITE)
	if f == null:
		return  # kept for as long as the editor runs
	f.seek_end()
	if _torn:
		f.store_string("\n")
		_torn = false
	f.store_line(_line(rec))


static func _line(rec: Dictionary) -> String:
	var out := rec.duplicate()
	out.erase("live")
	return JSON.stringify(out)


## One record per change and file: a later one takes the earlier one's place.
static func _place(rec: Dictionary) -> void:
	var at := "%d %s %s" % [rec["n"], rec.has("edit"), rec["key"]]
	if _at.has(at):
		(_at[at] as Dictionary).merge(rec, true)
	else:
		_at[at] = rec
		_recs.append(rec)
	_last = maxi(_last, int(rec["n"]))


static func _load() -> void:
	_read = dir
	_recs = []
	_at = {}
	_gone = {}
	_last = 0
	var text := FileAccess.get_file_as_string(dir + "log.jsonl") if FileAccess.file_exists(dir + "log.jsonl") else ""
	_torn = not text.is_empty() and not text.ends_with("\n")
	var json := JSON.new()
	for line in text.split("\n", false):
		if json.parse(line) != OK or not (json.data is Dictionary):
			continue
		var d: Dictionary = json.data
		if _is_count(d.get("gone")):
			_gone[str(d.get("s", ""))] = int(d["gone"])
			_last = maxi(_last, int(d["gone"]))
		elif _is_record(d):
			_place(d)
	_prune()


## Is this line a record? It comes from a file, where anything may have written it. JSON's floats become ints.
static func _is_record(d: Dictionary) -> bool:
	for k in ["n", "t"] + ["size", "saved"].filter(func(k: String) -> bool: return d.has(k)):
		if not _is_count(d.get(k), 0 if k == "size" else 1):
			return false
		d[k] = int(d[k])
	for k in ["s", "by", "tool", "key"]:
		if not (d.get(k) is String) or not _is_plain(d[k]):
			return false
	if not is_value(d["key"]) and not _follows(d["key"]):
		return false
	var states := ["was", "now"] + (["disk"] if is_value(d["key"]) else [])
	if d.has("edit"):
		states = ["disk", "now"] if d.has("saved") else ["disk"]
	for k in states:
		if not (d.get(k) is String):
			return false
	for k in ["holds", "undid", "keeps", "steps"]:
		if not (d.get(k, []) is Array):
			return false
		if d.has(k):
			d[k] = (d[k] as Array).map(func(n: Variant) -> int: return int(n) if n is float else 0)
	return true


## A number a log line may give. Nobody makes 10^12 changes, and one that says so would push the numbers after it past
## what a float can count. The next after the newest one is always good, or a line that says 10^12 would end the record.
static func _is_count(v: Variant, least: int = 1) -> bool:
	return v is float and v >= least and v <= maxf(1e12, _last + 1)


## Text of one line that reads as it is written (PathGuard._plain shows such text, but cuts a long path).
static func _is_plain(text: String) -> bool:
	for i in text.length():
		if PathGuard._unsafe_char(text.unicode_at(i)):
			return false
	return true


## Let the oldest changes go: those older than MAX_DAYS, and those that take what is kept past MAX_BYTES (once it is
## past that, down to three quarters of it, so that not every call from then on has to). Their content goes with them.
static func _prune() -> void:
	var room := MAX_BYTES if _bytes <= MAX_BYTES else MAX_BYTES / 4 * 3
	var since := int(Time.get_unix_time_from_system()) - MAX_DAYS * 86400
	var cut := 0
	var need := {}  # content that stays -> what it takes
	_bytes = 0
	for i in range(_recs.size() - 1, -1, -1):
		var r: Dictionary = _recs[i]
		if not need.has(r.get("was")):
			need[r.get("was")] = true
			_bytes += int(r.get("size", 0))
		if _bytes > room or int(r["t"]) < since:
			cut = int(r["n"])
			break
	if cut == 0:
		return
	for r in _recs:
		if int(r["n"]) <= cut:
			_gone[r["s"]] = maxi(gone(r["s"]), int(r["n"]))
	_gone["all"] = cut
	_recs = _recs.filter(func(r: Dictionary) -> bool: return int(r["n"]) > cut)
	var lines := PackedStringArray()
	for s in _gone:
		lines.append(JSON.stringify({"gone": _gone[s], "s": s}))
	need = {}
	_bytes = 0
	for r in _recs:
		lines.append(_line(r))
		if not need.has(r.get("was")):
			need[r.get("was")] = true
			_bytes += int(r.get("size", 0))
	var f := FileAccess.open(dir + "log.jsonl", FileAccess.WRITE) if _inside(dir + "log.jsonl") and _inside(dir + "files/x") else null
	if f == null:
		return
	f.store_string("\n".join(lines) + "\n")
	f.close()
	_torn = false
	for name in DirAccess.get_files_at(dir + "files") if DirAccess.dir_exists_absolute(dir + "files") else PackedStringArray():
		if _is_sha(name) and not need.has(name):
			DirAccess.remove_absolute(dir + "files/" + name)
