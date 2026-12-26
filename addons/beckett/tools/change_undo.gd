@tool
extends RefCounted

## `batch_execute op=undo` (1.18): take back what a session changed in this project, or, with dry_run, say what that
## would touch. core/change_journal.gd has the records.
##
## One rule decides everything here: work done by hand after Beckett's is never overwritten. A file goes back only while
## it still is what Beckett left there (chain). An open scene is read again from its file only when everything unsaved in
## it is being taken back; otherwise its own undo history is stepped back, as far as Beckett's steps are on top. A file
## Beckett made stays while something that stays uses it. What stays is named with the reason (`left`).
##
## The undo is recorded like any other call, so it is a change with a number, and undoing that number brings it all back.

const Journal := preload("res://addons/beckett/core/change_journal.gd")
const PathGuard := preload("res://addons/beckett/core/path_guard.gd")
const Reflect := preload("res://addons/beckett/core/reflection.gd")
const CallArgs := preload("res://addons/beckett/core/callargs.gd")
const ProjectTools := preload("res://addons/beckett/tools/project_tools.gd")

const LISTED := 100  # names per list in a reply, then how many more
const NEVER_SAVED := "(the scene never saved)"  # how a reply names a scene that has no file yet
const FILES_MAX := 20000  # files read to see what still uses a file that would be deleted
## The files that can name another file: as text, and as a binary resource.
const _TEXT := ["gd", "cs", "tscn", "tres", "gdshader", "gdshaderinc", "gdextension", "cfg", "json"]
const _BINARY := ["scn", "res", "material", "theme", "anim", "mesh", "meshlib"]


## args: dry_run, from (this change and every later one), session (its id as a reply lists it, or "all").
static func run(server, args: Dictionary) -> Dictionary:
	if Journal.dir.is_empty():
		return {"error": "op=undo: this editor keeps no record of changes, because res://.beckett is a link that leaves the project."}
	var recs := Journal.records().filter(func(r: Dictionary) -> bool: return r.has("edit") or r["was"] != r["now"])
	var pick := _pick(recs, args)
	if pick.has("error"):
		return pick
	var dry := CallArgs.flag(args, "dry_run")
	var plan := plan_of(recs, pick["changes"], pick["from"])
	if not dry:
		for key in plan["as_is"]:  # working it out can take a while in a large project
			if _now(key) != plan["as_is"][key]:
				return {"error": "op=undo: %s was changed while this was being worked out. Nothing was taken back." % key, "suggestion": "Call it again."}
		_apply(plan, server)
	return {"json": _told(recs, pick, plan, dry)}


static func _now(key: String) -> String:
	return Journal.value_text(key) if Journal.is_value(key) else Journal.state(key)


## Which changes are meant: {who, from, changes: {n: true}}, or an error.
static func _pick(recs: Array, args: Dictionary) -> Dictionary:
	var asked := str(args.get("session", "")).strip_edges()
	var who := Journal.session() if asked.is_empty() else asked
	var from := int(args.get("from", 0))
	var changes := {}
	var whose := {}
	for r in recs:
		whose[r["n"]] = r["s"]
		if r["n"] >= from and (who == "all" or r["s"] == who):
			changes[r["n"]] = true
			for n in r.get("holds", []) + r.get("keeps", []):  # edits too old to be on record go with the save that holds them
				if n >= from and n <= Journal.gone(who):
					changes[n] = true
	if not asked.is_empty() and who != "all" and not whose.values().has(who):
		return {"error": "op=undo: no session '%s' has changes on record." % PathGuard._plain(asked).left(40),
			"suggestion": "batch_execute op=undo dry_run=true lists the sessions that have."}
	if from != 0 and not whose.has(from):
		return {"error": "op=undo: there is no change #%d on record." % from,
			"suggestion": "batch_execute op=undo dry_run=true lists the changes."}
	if from > 0 and who != "all" and whose[from] != who:
		return {"error": "op=undo: change #%d was made by session %s, not by %s." % [from, whose[from], "this one" if asked.is_empty() else who],
			"suggestion": "Pass session=%s to take that session's changes back." % whose[from]}
	return {"who": who, "from": from, "changes": changes}


# ---------------------------------------------------------------- the plan

## What taking `picked` ({n: true}), the changes since `from`, back does, with nothing done yet:
##   to      {key: {to, now, back}}  what goes back: the state it goes to, the one it has, the records on the way
##   scenes  {path: {edits, tab: "reload" or "close"}, {edits, back, save: [n], below}, or {}}  what an open scene does,
##           and the edits it loses by that
##   shared  [n]          the undo steps of resource edits that are stepped back
##   left    {name: why}  what one of these changes touched and stays, wholly or in part
##   notes   {name: note} what the editor has still to do about a file that went back
##   as_is   {key: state} what all of this was worked out from, and must still be so when it is done
static func plan_of(recs: Array, picked: Dictionary, from: int = 0) -> Dictionary:
	var plan := {"to": {}, "scenes": {}, "shared": [], "left": {}, "notes": {}, "as_is": {}}
	var by_key := {}
	var edits: Array = []
	for r in recs:
		if not r.has("edit"):
			if not by_key.has(r["key"]):
				by_key[r["key"]] = []
			by_key[r["key"]].append(r)
		elif picked.has(r["n"]):
			edits.append(r)
	for key in by_key:
		if not (by_key[key] as Array).any(func(r: Dictionary) -> bool: return picked.has(r["n"])):
			continue
		var no: String = "" if Journal.is_value(key) else PathGuard.write_path_error(key)
		if no.is_empty():
			var c := chain(by_key[key], _now(key), picked, from)
			if not str(c["why"]).is_empty():
				plan["left"][key] = c["why"]
			if c["to"] == c["now"]:
				continue
			no = _cannot(key, c)
			if no.is_empty():
				plan["to"][key] = c
				continue
		plan["left"][key] = no
	_plan_settings(plan, recs)
	_plan_scenes(plan, by_key, edits, picked, from)
	_plan_resources(plan, edits, picked)
	_plan_saved_edits(plan, by_key, edits)
	_plan_users(plan)
	for key in plan["to"]:
		plan["as_is"][key] = plan["to"][key]["now"]
	for side in plan["left"].keys():  # the editor rewrites these two on its own; they go when their file goes
		if side.get_extension() in ["uid", "import"] and plan["to"].get(side.get_basename(), {}).get("to") == "":
			plan["left"].erase(side)
	return plan


## The records of one file or setting as an undo of `picked` has to see them, newest first. An undo made earlier is left
## out together with what it took back, whoever made that, unless this one goes back to a point between the two (`from`).
## What it left of that in a scene file counts, though: see _rest.
static func _live(recs: Array, picked: Dictionary, from: int) -> Array:
	var out: Array = []
	var over := {}
	for i in range(recs.size() - 1, -1, -1):
		var r: Dictionary = recs[i]
		if over.has(r["n"]):
			continue
		if r.has("undid") and (not picked.has(r["n"]) or r["undid"].all(func(n: int) -> bool: return n >= from)):
			for n in r["undid"]:
				over[n] = true
			if r.get("keeps", []).is_empty():
				continue
			r = _rest(recs, r)
		out.append(r)
	return out


## An undo that stepped some edits back and saved the scene again, and the saves it took back (`also`), as one record: a
## save of what stayed (`keeps`), over what the file held before them. It goes when those edits do, whoever made the undo.
static func _rest(recs: Array, undo: Dictionary) -> Dictionary:
	var out := {"n": undo["n"], "was": undo["was"], "now": undo["now"], "holds": undo["keeps"], "also": undo["undid"]}
	var saves := recs.filter(func(r: Dictionary) -> bool: return undo["undid"].has(r["n"]))
	saves.reverse()
	for r in saves:
		if r.has("by_hand") or r["now"] != out["was"]:
			out["by_hand"] = true
		out["was"] = r["was"]
	if saves.size() < undo["undid"].size():
		out["was"] = Journal.UNREADABLE  # too old to be on record
	return out


## How far back the picked changes can take one file or setting that now is `cur`, going through its records (oldest
## first) from the newest: {to, now, back: [record], why}. `why` is what stopped it on the way, "" = nothing did.
static func chain(recs: Array, cur: String, picked: Dictionary, from: int = 0) -> Dictionary:
	var out := {"to": cur, "now": cur, "back": [], "why": ""}
	var live := _live(recs, picked, from)
	while not live.is_empty() and not _meant(live.back(), picked):
		live.pop_back()
	for r in live:
		if out["to"] == live.back()["was"]:
			break  # it is where it was before all of this
		if r.has("as") and picked.has(r["n"]):
			out["why"] = "change #%d saved a scene with edits made by hand under this name" % r["n"]
		elif r["now"] != out["to"]:
			out["why"] = "it was changed after change #%d, and not by Beckett" % r["n"]
		elif not picked.has(r["n"]) and not r.has("also"):
			out["why"] = "change #%d, which stays, came later" % r["n"]
		elif r.has("by_hand"):
			out["why"] = "change #%d saved it together with edits made by hand" % r["n"]
		else:
			for n in r.get("holds", []):
				if not picked.has(n):
					out["why"] = "change #%d also saved change #%d, which stays" % [r["n"], n]
		if not str(out["why"]).is_empty():
			break
		out["to"] = r["was"]
		out["back"].append(r)
	return out


## Is there something in this record to take back?
static func _meant(r: Dictionary, picked: Dictionary) -> bool:
	return r["holds"].any(func(n: int) -> bool: return picked.has(n)) if r.has("also") else picked.has(r["n"])


## Why `key` cannot go where its chain leads, "" when it can.
static func _cannot(key: String, c: Dictionary) -> String:
	if key.begins_with("plugin:"):
		return ""
	if key.begins_with("setting:"):
		var old := Journal.old_value(c["back"].back())
		if old.is_empty():
			return "before change #%d it held objects, which are kept only while the editor runs" % c["back"].back()["n"]
		return PathGuard.setting_write_error(key.trim_prefix("setting:"), old["value"])
	if key == Journal.PROJECT_FILE and c["to"] == "":
		return "there is no project without it"
	if not str(c["to"]).is_empty() and Journal.kept(c["to"]) == null:
		return "there is no good copy of what it held before change #%d (a file over %d MB is not copied)" % [c["back"].back()["n"], Journal.FILE_MAX / 1048576]
	if Journal.typed_in(key):
		return "the Script or Shader Editor holds unsaved text for it"
	return ""


## Settings and plugins go back through the editor, which writes all of project.godot from what it holds. So they stay
## while that file says, or goes back to, something the editor has not read: an edit in another program, or a write_file.
static func _plan_settings(plan: Dictionary, recs: Array) -> void:
	if not Engine.is_editor_hint():
		return
	var to: Dictionary = plan["to"]
	if to.keys().any(Journal.is_value):
		plan["as_is"][Journal.PROJECT_FILE] = Journal.state(Journal.PROJECT_FILE)
	var set := recs.filter(func(r: Dictionary) -> bool: return Journal.is_value(r["key"]))
	if not to.has(Journal.PROJECT_FILE) and not set.is_empty() and set.back().get("disk") == Journal.state(Journal.PROJECT_FILE):
		return  # as Beckett last saved it
	var also := {}
	for key in to:
		also[key.trim_prefix("setting:")] = to[key]["to"]
	var text := _text_after(Journal.PROJECT_FILE, to)
	var other := Journal.unread(text, true, also)
	if other.is_empty():
		return
	plan["unread"] = text
	if to.has(Journal.PROJECT_FILE):
		plan["notes"][Journal.PROJECT_FILE] = "the editor still holds other settings than this file (%s): reload the project, or its next save writes them back" % other
	for key in to.keys().filter(Journal.is_value):
		to.erase(key)
		plan["left"][key] = "project.godot has a change the editor has not read (%s), and this would be saved over it: reload the project, then call op=undo again" % other


## Open scenes. `un` is what a tab holds and its file does not, `off` the part of that which somebody stepped back,
## `stack` every step of its undo history, `undone` those that can be stepped back now.
static func _plan_scenes(plan: Dictionary, by_key: Dictionary, edits: Array, picked: Dictionary, from: int) -> void:
	var to: Dictionary = plan["to"]
	var left: Dictionary = plan["left"]
	var scenes: Dictionary = plan["scenes"]
	var goes := func(n: int) -> bool: return picked.has(n)
	for path in Journal.open_scenes():
		var h := Journal.history_of(path)
		if h == null:
			if to.erase(path) or edits.any(func(e: Dictionary) -> bool: return e["key"] == path):
				left[path] = "it is open, and its undo history cannot be read: bring it to the front (open_scene) and call op=undo again"
			continue
		var tab := Journal.tab(path, h)
		var un := Journal.unsaved(path, h)
		var off: Array = tab["above"] + tab["lost"]
		var stack := Journal.steps(h)
		var ours := stack.filter(goes)
		var loose := (tab["loose"] as Array).filter(goes)
		if not to.has(path) and ours.is_empty() and loose.is_empty():
			continue
		var top := 0
		while top < stack.size() and picked.has(stack[stack.size() - 1 - top]):
			top += 1
		var undone := stack.slice(stack.size() - top)
		var front: bool = path == Reflect.open_scene_file()
		var file_goes: bool = to.has(path) and to[path]["to"] == tab["disk"]  # to what the tab was opened or saved with
		# With those steps back, the scene can be saved again if the file holds Beckett's own last write, and the tab
		# nothing that a person has not saved. `saves` are the ones with these steps in them, and those since.
		var live := _live(by_key.get(path, []), picked, from)
		var saves := live.duplicate()
		while saves.size() > 1 and not saves.back().get("holds", []).any(func(n: int) -> bool: return undone.has(n)):
			saves.pop_back()
		var below: bool = h.get_version() - top < tab["saved"]
		var again: bool = below and loose.is_empty() and off.is_empty() and not un.has(0) and not live.is_empty() and _meant(live[0], picked) \
				and live[0]["now"] == Journal.state(path) and not saves.any(func(r: Dictionary) -> bool: return r.has("as"))
		# Reading the file again takes back what its chain does. That can leave an edit in it that is on top in the tab:
		# saved by somebody else, or together with work done by hand. Then stepping back does more.
		var all_steps: bool = top > 0 and top == ours.size() and loose.is_empty()
		var more: bool = all_steps and again and to.has(path) \
				and (file_goes or to[path]["back"].all(func(r: Dictionary) -> bool: return r.has("holds") and r["holds"].all(func(n: int) -> bool: return undone.has(n)))) \
				and edits.any(func(e: Dictionary) -> bool: return e["key"] == path and undone.has(e["n"]) and not _still_in(e, by_key[path], to[path]).is_empty())
		if not path.is_empty() and un.all(goes) and not more \
				and off.all(func(n: int) -> bool: return to.has(path) and to[path]["back"].any(func(r: Dictionary) -> bool: return r.get("holds", []).has(n))) \
				and (to.has(path) or (not (front and all_steps) and not un.is_empty() and ours.all(func(n: int) -> bool: return un.has(n)))):
			scenes[path] = {"tab": "close" if to.has(path) and to[path]["to"] == "" else "reload", "edits": un}
			continue
		# The tab keeps edits, or loses them step by step.
		if not file_goes:
			to.erase(path)
			if Journal.state(path) != tab["disk"]:
				left[path] = "its file was changed outside the editor since the scene was opened or saved there"
				continue
		if front and top > 0 and loose.is_empty():
			scenes[path] = {"back": top, "edits": undone, "below": below, "save": [], "keeps": []}
			if top < ours.size():
				left[path] = "edits that stay came after change #%d in it" % ours[ours.size() - 1 - top]
			elif not file_goes and not left.has(path) and live.any(func(r: Dictionary) -> bool: return _meant(r, picked)):
				left[path] = "its file stays as it is: the scene has unsaved edits that stay"
			if again:
				to.erase(path)
				plan["as_is"][path] = live[0]["now"]
				var out: Array = []
				var keeps: Array = (tab["loose"] as Array).duplicate()  # not saved before, and this save writes them too
				for r in saves:
					out += [r["n"]] + r.get("also", [])
					keeps += r.get("holds", []).filter(func(n: int) -> bool: return not undone.has(n))
				scenes[path].merge({"save": out, "keeps": keeps}, true)
				if top == ours.size():
					left.erase(path)
					# What the next undo would say of the file.
					var why: String = chain(by_key[path] + [{"n": 0, "was": live[0]["now"], "now": "saved again", "undid": out, "keeps": keeps}], "saved again", picked, from)["why"]
					if keeps.any(goes):
						left[path] = "change #%d made an edit with no undo step there, and it was saved together with edits that stay" % keeps.filter(goes).back()
					elif not why.is_empty():
						left[path] = why.replace("change #0 ", "this undo ")
			continue
		if file_goes:
			scenes[path] = {}
		if not loose.is_empty():
			left[path] = "change #%d made an edit with no undo step there, and the scene holds other edits: save or drop those first" % loose.back()
		elif not front and top > 0:
			left[path] = "change #%d can only be stepped back in the front tab: bring it to the front (open_scene) and call op=undo again" % stack.back()
		elif not ours.is_empty():
			left[path] = "edits that stay came after change #%d in it" % ours.back()
		elif not file_goes:
			left[path] = "it is open with unsaved edits that stay: save or drop them, then call op=undo again"


## Resource files the editor has loaded: an edit of the loaded copy is stepped back in the history those edits share,
## and a copy with unsaved edits that stay keeps its file.
static func _plan_resources(plan: Dictionary, edits: Array, picked: Dictionary) -> void:
	var to: Dictionary = plan["to"]
	var left: Dictionary = plan["left"]
	var files := {}  # change -> the files it edited in the editor
	for e in edits:
		files[e["n"]] = files.get(e["n"], []) + [e["key"]]
	for f in Journal.pending.keys():
		if not Journal.copy_differs(f):
			Journal.pending.erase(f)  # somebody saved it since, or the call that was made on it changed nothing
	var stack := Journal.steps(Journal.shared_history())
	var back: Array = plan["shared"]
	while back.size() < stack.size():
		var n: int = stack[stack.size() - 1 - back.size()]
		if not picked.has(n) or files.get(n, []).any(func(f: String) -> bool: return left.has(f)):
			break
		back.append(n)
	for f in Journal.pending:
		var stay: Array = Journal.pending[f].filter(func(n: int) -> bool: return picked.has(n) and not back.has(n))
		if not stay.is_empty():
			to.erase(f)
			left[f] = "the editor's copy still holds change #%d, which later edits cover or which has no undo step: undo it in the editor" % stay.back()
	for f in to.keys():
		if not Journal.is_value(f) and (Journal.pending[f].any(func(n: int) -> bool: return not back.has(n)) if Journal.pending.has(f) \
				else Journal.copy_differs(f, to[f]["back"].map(func(r: Dictionary) -> String: return r["was"]))):
			to.erase(f)
			left[f] = "the editor's copy of it has unsaved edits"


## The edits that no undo history will hold after this: is one of them in its file?
static func _plan_saved_edits(plan: Dictionary, by_key: Dictionary, edits: Array) -> void:
	for e in edits:
		var file: String = e["key"]
		var h := Journal.history_of(file)
		if plan["left"].has(file) or (h != null and not plan["scenes"].get(file, {}).has("tab") and (Journal.steps(h) + Journal.tab(file, h)["loose"]).has(e["n"])):
			continue
		var why := _still_in(e, by_key.get(file, []), plan["to"].get(file, {}))
		if not why.is_empty():
			plan["left"][file] = why


## Why an edit is still in its file once that is where its chain `c` leads ({} = as it is now), "" when it is not. The
## file's records say who saved it there, and what took it out, on the way from what the file held when the edit was made
## (or when a person saved it) to what it ends as.
static func _still_in(e: Dictionary, recs: Array, c: Dictionary) -> String:
	var ends: String = Journal.state(e["key"])
	var first := INF  # the oldest change that goes back
	if not c.is_empty():
		ends = c["to"]
		first = ([c["back"].back()["n"]] + c["back"].back().get("also", [])).min()
	if ends in ["", e["disk"]] or first <= e["n"]:
		return ""  # no file, or one from before the edit
	var at: String = e.get("now", e["disk"])
	var saver := -1 if e.has("saved") else 0  # the change that saved it there, -1 = a person did
	var out := 0  # the undo that took it out
	for r in recs:
		if r["n"] <= e.get("saved", e["n"] - 1) or r["n"] >= first:
			continue
		if r["was"] != at and r["was"] == e["disk"]:  # somebody put the file back to before the edit
			at = e["disk"]
			saver = 0
			out = 0
		if r.get("steps", []).has(e["n"]):
			out = r["n"]
		elif r["was"] != at:
			continue
		elif (r.get("holds", []) + r.get("keeps", [])).has(e["n"]):
			saver = r["n"]
			out = 0
		elif r.get("undid", []).has(saver):
			out = r["n"]
		elif r.get("undid", []).has(out):
			out = 0
		at = r["now"]
	if out > 0:
		return ""
	if saver > 0 and at == ends:
		return "change #%d, which stays, saved change #%d in it" % [saver, e["n"]]
	# The editor says when somebody saves a scene, and not when they save a resource file.
	if saver != 0 or (at != ends and not e["key"].get_extension() in ["tscn", "scn"]):
		return "change #%d edited it in the editor, and it was saved since, not by Beckett: that edit may be in it" % e["n"]
	return ""


## A file Beckett made stays while something that stays uses it: another file, a project setting, or a scene open with
## unsaved edits. What stays keeps what it uses in turn, so this goes round until nothing changes.
static func _plan_users(plan: Dictionary) -> void:
	var to: Dictionary = plan["to"]
	var names := {}  # every way to name a file that would go -> the file
	var users := {}  # file that would go -> what uses it
	var classes := PackedStringArray()
	for f in to:
		if to[f]["to"] != "" or not f.begins_with("res://"):
			continue
		names[f] = f
		if f.get_extension() in ["uid", "import"] and FileAccess.file_exists(f.get_basename()):
			users[f] = {f.get_basename(): true}
		var uid := ResourceLoader.get_resource_uid(f)
		if uid != ResourceUID.INVALID_ID:
			names[ResourceUID.id_to_text(uid)] = f
		elif FileAccess.file_exists(f + ".uid"):  # from 4.6 on, get_resource_uid knows only what the editor has scanned
			names[FileAccess.get_file_as_string(f + ".uid").strip_edges()] = f
		var cname := ""
		if f.ends_with(".gd"):
			cname = ProjectTools.declared_class_name(FileAccess.get_file_as_string(f))
		elif f.ends_with(".cs") and f.get_file().get_basename().is_valid_identifier():
			cname = f.get_file().get_basename()  # Godot wants a C# class to have the name of its file
		if not cname.is_empty():
			names[cname] = f
			classes.append(cname)
	if names.is_empty():
		return
	# shortcut: a path a script puts together at run time ("res://levels/%d.tscn" % i) is not seen; it needs the game.
	var quoted := RegEx.create_from_string("[\"']\\*?((?:res|uid)://[^\"'\\n]+|[\\w./ -]+\\.\\w+)[\"']")
	var classed := RegEx.create_from_string("(?<![\\w$%/.\"'])(" + "|".join(classes) + ")(?!\\w)")
	var look := func(who: String, text: String) -> void:
		var found := quoted.search_all(text)
		if not classes.is_empty() and who.get_extension() in ["gd", "cs"]:
			found.append_array(classed.search_all(text))
		for m in found:
			var named: String = m.get_string(1).get_slice("::", 0)
			if not names.has(named) and who.begins_with("res://"):
				named = who.get_base_dir().path_join(named).simplify_path()  # a path relative to the file that has it
			if names.has(named) and names[named] != who:
				if not users.has(names[named]):
					users[names[named]] = {}
				users[names[named]][who] = true
	plan["capped"] = not _each_file(func(path: String) -> void: look.call(path, _text_after(path, to)))
	if plan.has("unread"):
		look.call(Journal.PROJECT_FILE, plan["unread"])
	var off := to.keys().filter(func(k: String) -> bool: return k.begins_with("plugin:") and to[k]["to"] == "false").map(func(k: String) -> String: return "res://addons/%s/" % k.trim_prefix("plugin:"))
	for p in ProjectSettings.get_property_list():
		var setting: String = p["name"]
		var goes_back: Dictionary = to.get("setting:" + setting, {})
		var text := var_to_str(ProjectSettings.get_setting(setting) if goes_back.is_empty() else Journal.old_value(goes_back["back"].back())["value"])
		if setting == "editor_plugins/enabled" or setting.begins_with("autoload/"):
			for folder in off:  # a plugin that goes off takes its line and its autoloads along
				text = text.replace(folder, "")
		look.call("the project setting " + setting, text)
	for root in _open_roots():
		var h := Journal.history_of(root.scene_file_path)
		if h != null and not plan["scenes"].has(root.scene_file_path) and Journal.unsaved(root.scene_file_path, h).has(0):
			look.call("the open scene " + root.scene_file_path, _as_text(root))
	var again := true
	while again:
		again = false
		for f in users:
			for who in users[f]:
				if to.has(f) and not (to.has(who) and to[who]["to"] == ""):
					to.erase(f)
					plan["scenes"].erase(f)
					plan["left"][f] = "%s, which stays, uses it" % who
					again = true


## Every file of the project that can name another one, as the editor sees the project: no dot folders, nothing behind a
## .gdignore, no link that leads outside. False when there were too many to look at.
static func _each_file(visit: Callable) -> bool:
	var dirs: Array = ["res://"]
	var memo := {}
	var seen := 0
	while not dirs.is_empty():
		var at: String = dirs.pop_back()
		for d in DirAccess.get_directories_at(at):
			var sub := at.path_join(d)
			if not d.begins_with(".") and sub != "res://addons/beckett" and not FileAccess.file_exists(sub.path_join(".gdignore")) and not PathGuard.walk_skip(sub, memo):
				dirs.append(sub)
		for f in DirAccess.get_files_at(at):
			if f.get_extension().to_lower() in _TEXT + _BINARY and not PathGuard.walk_skip(at.path_join(f), memo):
				seen += 1
				if seen > FILES_MAX:
					return false
				visit.call(at.path_join(f))
	return true


## What `path` says about other files once the undo is done (for a binary resource, what it says now).
static func _text_after(path: String, to: Dictionary) -> String:
	if path.get_extension().to_lower() in _BINARY:
		return "\"" + "\" \"".join("::".join(ResourceLoader.get_dependencies(path)).split("::")) + "\""
	if to.has(path) and to[path]["to"] != "":
		return (Journal.kept(to[path]["to"]) as PackedByteArray).get_string_from_utf8()
	return FileAccess.get_file_as_string(path)


static func _open_roots() -> Array:
	if not Engine.is_editor_hint():
		return []
	if EditorInterface.has_method("get_open_scene_roots"):  # 4.5
		return EditorInterface.call("get_open_scene_roots")
	return [EditorInterface.get_edited_scene_root()] if EditorInterface.get_edited_scene_root() != null else []


## The scene as its file would read if it were saved now.
static func _as_text(root: Node) -> String:
	var packed := PackedScene.new()
	var at := "user://beckett_undo_look.tscn"
	if packed.pack(root) != OK or ResourceSaver.save(packed, at) != OK:
		return ""
	var text := FileAccess.get_file_as_string(at)
	DirAccess.remove_absolute(at)
	return text


# ---------------------------------------------------------------- doing it

static func _apply(plan: Dictionary, server) -> void:
	var to: Dictionary = plan["to"]
	var files := to.keys().filter(func(k: String) -> bool: return not Journal.is_value(k) and k != Journal.PROJECT_FILE)
	var values := to.keys().any(Journal.is_value)
	var back: Array = []
	var gone: Array = []
	var made := {}  # folders these changes made: they go when nothing is in them any more
	if to.has(Journal.PROJECT_FILE):
		_write_next(Journal.PROJECT_FILE, to[Journal.PROJECT_FILE])  # as it is now: the settings are saved over it next
	_apply_plugins(to, "false")  # before their files go
	_apply_settings(to)
	_apply_steps(plan)
	for path in files:
		var target: String = to[path]["to"]
		if not Journal.writes(path) and Journal.state(path) != to[path]["now"]:  # saving a scene saves text typed in the Script Editor
			plan["left"][path] = "it was changed while this ran, and not by Beckett"
			to.erase(path)
			plan["scenes"].erase(path)
			continue
		if target.is_empty():
			made[str(to[path]["back"].back().get("dir", path))] = true
			for p in [path, path + ".uid", path + ".import"]:  # the editor made the other two for it
				if FileAccess.file_exists(p):
					_write_next(p, to[path])
					_delete(p)
					Journal.wrote(p)
		else:
			_write_back(path, to[path])
		if Journal.state(path) != target:
			_not_written(path, plan)
		else:
			(gone if target.is_empty() else back).append(path)
	var rescan := back.any(func(p: String) -> bool: return p.ends_with(".import"))
	for path in gone:
		var at: String = path.get_base_dir()
		while made.keys().any(func(m: String) -> bool: return at == m or at.begins_with(m + "/")) and DirAccess.dir_exists_absolute(at) \
				and DirAccess.get_files_at(at).is_empty() and DirAccess.get_directories_at(at).is_empty() and DirAccess.remove_absolute(at) == OK:
			rescan = true
			at = at.get_base_dir()
	if Engine.is_editor_hint():
		_tell_editor(plan, gone, back, rescan)
		_queue_tabs(plan["scenes"], server)
	_apply_plugins(to, "true")
	# On Windows save() answers OK for a file it could not replace: what the file says then differs.
	if values and Engine.is_editor_hint() and (ProjectSettings.save() != OK or not Journal.unread(FileAccess.get_file_as_string(Journal.PROJECT_FILE)).is_empty()):
		plan["left"][Journal.PROJECT_FILE] = "the settings are back in the editor, but the file could not be written"
		to.erase(Journal.PROJECT_FILE)
	# What it goes back to can be from after one of these settings was made. Then what the editor just saved is right.
	if to.has(Journal.PROJECT_FILE) and (not values or Journal.unread(_text_after(Journal.PROJECT_FILE, to), true).is_empty()):
		_write_back(Journal.PROJECT_FILE, to[Journal.PROJECT_FILE])
		if Journal.state(Journal.PROJECT_FILE) != to[Journal.PROJECT_FILE]["to"]:
			_not_written(Journal.PROJECT_FILE, plan)


static func _write_back(path: String, c: Dictionary) -> void:
	_write_next(path, c)
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f != null:
		f.store_buffer(Journal.kept(c["to"]))
		f.close()
	Journal.wrote(path)


static func _not_written(path: String, plan: Dictionary) -> void:
	plan["left"][path] = "it could not be written: another program holds it, or it is read-only"
	plan["to"].erase(path)
	plan["scenes"].erase(path)


## Tell the journal that `key` is about to go back as planned (`c`, a chain).
static func _write_next(key: String, c: Dictionary) -> void:
	var changes: Array = []
	for r in c["back"]:
		changes += [r["n"]] + r.get("also", [])
	Journal.takes_back(key, changes)
	if Journal.is_value(key):
		Journal.before_value(key)
	else:
		Journal.before(key)


static func _apply_plugins(to: Dictionary, state: String) -> void:
	for key in to:
		if key.begins_with("plugin:") and to[key]["to"] == state:
			_write_next(key, to[key])
			EditorInterface.set_plugin_enabled(key.trim_prefix("plugin:"), state == "true")


static func _apply_settings(to: Dictionary) -> void:
	for key in to:
		if key.begins_with("setting:"):
			_write_next(key, to[key])
			ProjectSettings.set_setting(key.trim_prefix("setting:"), Journal.old_value(to[key]["back"].back())["value"])


static func _apply_steps(plan: Dictionary) -> void:
	for n in plan["shared"]:
		Journal.shared_history().undo()
		for f in Journal.pending.keys():
			Journal.pending[f].erase(n)
			if Journal.pending[f].is_empty():
				Journal.pending.erase(f)
	for path in plan["scenes"]:
		var s: Dictionary = plan["scenes"][path]
		if not s.has("back"):
			continue
		var h := Journal.history_of(path)
		for i in s["back"]:
			h.undo()
		if not Journal.unsaved(path, h).is_empty():  # at the last save's number, or below it, the editor takes the scene for a saved one
			EditorInterface.mark_scene_as_unsaved()
		if not s["save"].is_empty():
			var was := Journal.state(path)
			Journal.takes_back(path, s["save"], s["keeps"], s["edits"])
			Journal.before(path)
			for f in Journal.pending:  # the save writes these too
				Journal.before_copy(f)
			EditorInterface.save_scene()
			if Journal.state(path) == was and not Journal.unsaved(path, h).is_empty():  # save_scene answers OK whatever happens
				EditorInterface.mark_scene_as_unsaved()
				s["save"] = []
				plan["left"][path] = "its edits are stepped back in the editor, but its file could not be written (another program holds it, or it is read-only): save the scene when it can"


## A file too big to be kept goes to the system's trash: nothing else could bring it back.
static func _delete(path: String) -> void:
	if Journal.fits(path):
		DirAccess.remove_absolute(path)
	else:
		OS.move_to_trash(ProjectSettings.globalize_path(path))


## The editor hears of it once everything is in place: first what is gone, so that a class it declared is free, then the
## scripts, each after those whose classes it names (before them it would not compile), then the rest. Open scenes have
## their own way (_queue_tabs).
static func _tell_editor(plan: Dictionary, gone: Array, back: Array, rescan: bool) -> void:
	for path in gone:
		if not plan["scenes"].has(path):
			EditorInterface.get_resource_filesystem().update_file(path)
	var classes := {}  # class -> the script that declares it
	for path in back:
		if path.ends_with(".gd"):
			classes[ProjectTools.declared_class_name(FileAccess.get_file_as_string(path))] = path
	classes.erase("")
	var ordered: Array = []
	var seen := {}
	for scripts in [true, false]:
		for path in back:
			if path.ends_with(".gd") == scripts:
				_order(path, classes, ordered, seen)
	for path in ordered + (ordered.filter(func(p: String) -> bool: return p.ends_with(".gd")) if seen.has("ring") else []):
		if not plan["scenes"].has(path) and not path.get_extension() in ["uid", "import"]:
			var note := ProjectTools.sync_written_file(path)
			if note.contains("NOTE: "):
				plan["notes"][path] = note.get_slice("NOTE: ", 1)
	if rescan:
		ProjectTools.start_full_scan()


## Append `path` to `out` after the scripts whose classes it names. Scripts that name each other have no such order:
## seen.ring says that there are some, and all of them are handed over twice.
static func _order(path: String, classes: Dictionary, out: Array, seen: Dictionary) -> void:
	if seen.has(path):
		if seen[path]:
			seen["ring"] = true
		return
	seen[path] = true
	if path.ends_with(".gd") and not classes.is_empty():
		for m in RegEx.create_from_string("\\b(?:%s)\\b" % "|".join(classes.keys())).search_all(FileAccess.get_file_as_string(path)):
			if classes[m.get_string()] != path:
				_order(classes[m.get_string()], classes, out, seen)
	seen[path] = false
	out.append(path)


## The editor reads a scene again, or closes it, only in the front tab, and Godot 4.7 can crash when a scene comes to the
## front and leaves it within one frame. So these steps go to the server, which runs them frames apart and takes no
## request until they are through (mcp_server.gd, tab_steps).
static func _queue_tabs(scenes: Dictionary, server) -> void:
	var home := Reflect.open_scene_file()
	var at := home
	for path in scenes:
		var tab := str(scenes[path].get("tab", ""))
		if tab.is_empty() or (tab == "close" and not EditorInterface.has_method("close_scene")):
			continue
		if path != at:
			server.tab_steps.append(Callable(EditorInterface, "open_scene_from_path").bind(path))
			at = path
		server.tab_steps.append(_front_tab.bind(path, tab == "close"))
		if tab == "close":
			at = ""
	if at != home and not home.is_empty() and str(scenes.get(home, {}).get("tab", "")) != "close":
		server.tab_steps.append(Callable(EditorInterface, "open_scene_from_path").bind(home))


## Read the front tab again, or close it. Both drop what it holds, so a tab that is not `path` after all stays as it is.
static func _front_tab(path: String, close: bool) -> void:
	if Reflect.open_scene_file() != path:
		return
	if close:
		EditorInterface.call("close_scene")  # 4.5
		EditorInterface.get_resource_filesystem().update_file(path)
	else:
		EditorInterface.reload_scene_from_path(path)


# ---------------------------------------------------------------- the reply

static func _told(recs: Array, pick: Dictionary, plan: Dictionary, dry: bool) -> Dictionary:
	var to: Dictionary = plan["to"]
	var out := {"dry_run": dry, "session": pick["who"]}
	var goes := {}  # the changes that are taken back, wholly or in part
	for n in plan["shared"]:
		goes[n] = true
	for s in plan["scenes"].values():
		for n in s.get("edits", []) + s.get("save", []):
			goes[n] = true
	for key in to:
		for r in to[key]["back"]:
			for n in [r["n"]] + r.get("holds", []):
				goes[n] = true
	var changes := {}  # n -> {tool, on}
	for r in recs:
		if goes.has(r["n"]) and pick["changes"].has(r["n"]):
			if not changes.has(r["n"]):
				changes[r["n"]] = {"tool": r["tool"], "on": {}}
			changes[r["n"]]["on"][r["key"] if r["key"] != "" else NEVER_SAVED] = true
	var numbers := changes.keys()
	numbers.sort()
	numbers.reverse()
	var files := to.keys().filter(func(k: String) -> bool: return not Journal.is_value(k))
	var lists := {
		"changes": numbers.map(func(n: int) -> String: return "#%d %s: %s" % [n, changes[n]["tool"], ProjectTools._few(changes[n]["on"].keys())]),
		"restore": files.filter(func(k: String) -> bool: return to[k]["to"] != ""),
		"delete": files.filter(func(k: String) -> bool: return to[k]["to"] == ""),
		"settings": to.keys().filter(Journal.is_value),
	}
	for name in lists:
		var list: Array = lists[name]
		if not list.is_empty():
			out[name] = list if list.size() <= LISTED else list.slice(0, LISTED) + ["and %d more" % (list.size() - LISTED)]
	var editor: Dictionary = plan["notes"].duplicate()
	for path in plan["scenes"]:
		editor[path if not path.is_empty() else NEVER_SAVED] = _scene_told(plan["scenes"][path])
	if not plan["shared"].is_empty():
		editor["resources"] = "%d edit(s) stepped back" % plan["shared"].size()
	if not editor.is_empty():
		out["in_editor"] = editor
	var left: Dictionary = plan["left"]
	if not left.is_empty():
		out["left"] = {}
		for name in left.keys().slice(0, LISTED):
			out["left"][name if name != "" else NEVER_SAVED] = left[name]
		if left.size() > LISTED:
			out["left"]["..."] = "and %d more" % (left.size() - LISTED)
	var others := _others(recs, pick["who"])
	if not others.is_empty():
		out["other_sessions"] = others
	var notes := PackedStringArray()
	var last := 0  # the newest undo on record here
	for r in recs:
		if r.has("undid") and pick["changes"].has(r["n"]):
			last = r["n"]
	if pick["changes"].is_empty():
		notes.append("No changes on record for %s." % ("any session" if pick["who"] == "all" else "this session"))
	elif to.is_empty() and editor.is_empty():
		notes.append("Nothing to take back." if left.is_empty() else "Nothing can be taken back.")
	elif dry:
		notes.append("Nothing was changed: this is what op=undo does without dry_run.")
	var did: bool = not dry and (not to.is_empty() or plan["scenes"].values().any(func(s: Dictionary) -> bool: return not s.get("save", []).is_empty()))
	if did or last > 0:
		notes.append("%s change #%d: op=undo from=%d takes it back, except for edits that were never saved." % (
			["This undo is", Journal.number(), Journal.number()] if did else ["The undo before this was", last, last]))
	if not left.is_empty():
		notes.append("What is in left stays, for the reason given.")
	if plan.get("capped", false):
		notes.append("Only %d files were searched for uses of the files in delete." % FILES_MAX)
	if Journal.gone(pick["who"]) > 0:
		notes.append("Changes up to #%d are no longer kept (%d days, %d MB)." % [Journal.gone(pick["who"]), Journal.MAX_DAYS, Journal.MAX_BYTES / 1048576])
	out["note"] = " ".join(notes)
	return out


static func _scene_told(s: Dictionary) -> String:
	if s.is_empty():
		return "its tab keeps its unsaved edits"
	if s.has("back"):
		return "%d edit(s) stepped back%s" % [s["back"], ", and saved" if not s["save"].is_empty() else (", not saved: save_scene writes that" if s["below"] else "")]
	if s["tab"] == "reload":
		return "read again from its file"
	return "its tab is closed" if EditorInterface.has_method("close_scene") else "its tab stays open: close it without saving"


## The other sessions with changes on record, the latest first.
static func _others(recs: Array, who: String) -> Array:
	var by := {}
	for r in recs:
		if who == "all" or r["s"] == who:
			continue
		if not by.has(r["s"]):
			by[r["s"]] = {"session": r["s"], "by": "", "changes": {}}
		var s: Dictionary = by[r["s"]]
		s["changes"][r["n"]] = true
		s["last"] = Time.get_datetime_string_from_unix_time(r["t"], true) + " UTC"
		if not str(r["by"]).is_empty():
			s["by"] = r["by"]
	var out: Array = by.values()
	for s in out:
		s["changes"] = s["changes"].size()
	out.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return a["last"] > b["last"])
	return out.slice(0, 8)
