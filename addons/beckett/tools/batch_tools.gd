@tool
extends RefCounted
class_name BeckettBatchTools

## Atomic-ish multi-call (D6 amplifier). Runs a list of tool calls in one request, in order,
## failing fast. For mutations on the open scene it snapshots the scene's undo version up front
## and, on failure, undoes exactly the actions this batch committed — a true rollback for the
## EditorUndoRedoManager-backed tools (create_node, set_property, attach_script, ...). File and
## resource writes (write_script, create_resource, save_scene) do not go on that history and are
## NOT rolled back; the result says so. Sub-calls are re-gated, so read-only / allowlist /
## confirm-destructive rules still apply per step.
##
## One scene switch per batch. Every step runs inside the same editor frame, and Godot 4.7.2 can crash
## (signal 11) when a scene enters and leaves the edited slot within one frame. Through batch_execute on Pixvale's
## scenes, freshly started editors crashed 19 times in 600 such cycles, and none in 600 with one switch per call
## (2026-11-04). So a step that would change the edited scene a second time is refused before it runs:
## second_switch reads the steps up front, switches_scene checks each step just before it runs, and a step after
## which another scene is open counts as the switch.
##
## op=undo (1.18) takes back what earlier calls changed, files included: tools/change_undo.gd.

const CallArgs := preload("res://addons/beckett/core/callargs.gd")
const Reflect := preload("res://addons/beckett/core/reflection.gd")  # the open scene, which the unit suite stands in for
const Journal := preload("res://addons/beckett/core/change_journal.gd")
const ChangeUndo := preload("res://addons/beckett/tools/change_undo.gd")
const ProjectTools := preload("res://addons/beckett/tools/project_tools.gd")  # AUTO_RELOAD_SCENES
const ONE_SWITCH := "one scene switch per batch_execute: "
## With beckett/auto_reload_scenes on, these reload an open scene they write at the end of the frame (sync_written_file).
const _RELOADING_WRITES := ["write_file", "write_script", "script_patch", "rescan_filesystem"]

const RUN_HELP := """Every step runs inside one editor frame, gated like a call of its own (read-only, allowlist, confirm-destructive).

One scene switch per call. A scene that enters and leaves the editor's edited slot within one frame can crash Godot (measured on 4.7.2), so a batch changes the edited scene at most once. A batch whose open_scene paths already show two switches is refused before its first step. Otherwise a step that would change the edited scene again is refused before it runs, and the batch stops there whatever stop_on_error says. These steps can switch: open_scene of a scene that is not the open one, apply_template (it can open its main scene), a batch_execute step holding one of these, and, with beckett/auto_reload_scenes on, write_file, write_script, script_patch or rescan_filesystem on a scene that is open (the editor reloads it at the end of the frame). A step after which another scene is open counts as the switch too. Call batch_execute again for the next scene.

rollback undoes the batch's scene edits in the scene it started on and in the scene it switched to. The switch itself stays (switching back in the same frame is what the rule avoids), and so do file and resource writes.

"""

const UNDO_HELP := """op=undo takes back what a session changed through Beckett: files it wrote or made (scripts, scenes, resources, templates, installed addons), project settings, and edits in the open scenes, saved or not. It needs no git and still works after an editor restart.

  op=undo dry_run=true        list it, change nothing: start here
  op=undo                     take back everything this session changed
  op=undo from=12             change 12 and every later one of this session
  op=undo session=3f9a2c1d    another session's changes (a client that connects anew is a new session)
  op=undo session=all         every session's

The reply, the same for both:
  changes            what goes back, newest first, each with its number: "#12 create_node: res://main.tscn"
  restore, delete    files that go back to what they held, and files Beckett made
  settings           project settings and plugins that go back
  in_editor          what happens to open scenes and to resources the editor has loaded
  left               what stays, wholly or in part, with the reason
  other_sessions     the other sessions with changes on record

What stays: a file somebody changed after Beckett did, a scene edit with a later edit by hand on top of it, a file Beckett made that something else uses by now, and settings while project.godot has a change the editor has not read (reload the project first). An open scene with unsaved edits by hand is not read again from its file; its undo history is stepped back instead, as far as Beckett's steps are on top.

The undo is a change too, and note gives its number: op=undo from=<that number> brings back what it took, except for edits that were never saved.

Not recorded: files changed without a Beckett tool (your own file tools, git, a running game), exports and builds. The record is in res://.beckett/changes, for 30 days and up to 256 MB; a file over 64 MB is not copied. With BECKETT_CONFIRM_DESTRUCTIVE=1 it takes confirm="true"; dry_run does not."""

var server  # mcp_server node (owns .registry and ._gate)


func _register(registry) -> void:
	registry.register({
		"name": "batch_execute",
		"description": "Run several tool calls in one request, in order: steps = [{tool, args}]. "
			+ "Stops at the first failure (stop_on_error, default true) and then rolls back the batch's scene edits (rollback, default true), not its file and resource writes. "
			+ "ok per step only means the handler completed: verify effects with a trailing read-back step (get_* or describe_object; assert_scene / assert_node_state in Full). "
			+ "op=undo takes back what this session changed through Beckett (files, settings, scene edits), or with from=N change N and later. dry_run=true lists it first. Later work by hand stays.",
		"help": RUN_HELP + UNDO_HELP,
		"input_schema": {"type": "object", "properties": {
			"steps": {"type": "array", "description": "ordered [{tool: name, args: {...}}]", "items": {"type": "object"}},
			"stop_on_error": {"type": "boolean", "description": "halt on first failure (default true)"},
			"rollback": {"type": "boolean", "description": "undo scene edits on failure (default true)"},
			"op": {"type": "string", "enum": ["run", "undo"], "description": "run (default) or undo"},
			"dry_run": {"type": "boolean", "description": "undo: only list what it would do"},
			"from": {"type": "integer", "description": "undo: this change and every later one"},
			"session": {"type": "string", "description": "undo: another session, as the dry run lists it, or all"},
		}},
		"handler": Callable(self, "_batch_execute"),
	})


func _batch_execute(args: Dictionary) -> Dictionary:
	match str(args.get("op", "run")):
		"run":
			if args.has("dry_run"):
				return {"error": "dry_run goes with op=undo: a batch has no dry run. Nothing was run."}
			return _run(args)
		"undo":
			return _undo(args)
	return {"error": "op must be run or undo. Nothing was run."}


func _undo(args: Dictionary) -> Dictionary:
	# Passed over in silence, a misspelled dry_run or a `path` would have it take back more than the caller meant.
	for key in args:
		if not key in ["op", "dry_run", "from", "session", "confirm", "idempotency_key", "stop_on_error", "rollback"] and not (key == "steps" and args[key].is_empty()):
			return {"error": "op=undo does not take %s. Nothing was taken back." % str(key).c_escape().left(40),
				"suggestion": "It takes dry_run, from and session. Without them it takes back everything this session changed."}
	if not CallArgs.flag(args, "dry_run"):
		var gate := str(server._gate("batch_execute", {"destructive": true}, args))
		if not gate.is_empty():
			return {"error": gate}
	return ChangeUndo.run(server, args)


func _run(args: Dictionary) -> Dictionary:
	var steps: Variant = args.get("steps", [])
	if not (steps is Array) or (steps as Array).is_empty():
		return {"error": "steps must be a non-empty array of {tool, args}."}
	var stop := CallArgs.flag(args, "stop_on_error", true)
	var want_rollback := CallArgs.flag(args, "rollback", true)
	var registry = server.registry
	var start_scene := Reflect.open_scene_file()
	var second := second_switch(steps as Array, start_scene)
	if second != -1:
		return {"error": ONE_SWITCH + "step %d would change the edited scene a second time in one frame, which can crash the editor. Nothing ran: call batch_execute again for the next scene." % second}
	var auto_reload := bool(ProjectSettings.get_setting(ProjectTools.AUTO_RELOAD_SCENES, false))

	# [UndoRedo, version, scene file] for each scene the batch can edit: the one it starts on, then the one it switches to.
	var undos: Array = []
	var uredo := _scene_undo()
	if uredo != null:
		undos.append([uredo, uredo.get_version(), start_scene])
	var switched_at := -1

	var results: Array = []
	var failed_at := -1
	for i in range((steps as Array).size()):
		var step: Variant = steps[i]
		if not (step is Dictionary):
			results.append({"step": i, "ok": false, "error": "step must be an object {tool, args}"})
			failed_at = i
			if stop:
				break
			continue
		var tname := str(step.get("tool", step.get("name", "")))
		var sargs: Variant = step.get("args", step.get("arguments", {}))
		if not (sargs is Dictionary):
			sargs = {}
		if tname.is_empty() or not registry.has(tname):
			results.append({"step": i, "tool": tname, "ok": false, "error": "unknown tool: %s" % tname})
			failed_at = i
			if stop:
				break
			continue
		var tool: Dictionary = registry.get_tool(tname)
		var gate := str(server._gate(tname, tool, sargs))
		if tname == "batch_execute" and str(sargs.get("op")) == "undo":
			gate = "op=undo cannot be a step of a batch: call batch_execute op=undo on its own."
		if not gate.is_empty():
			results.append({"step": i, "tool": tname, "ok": false, "error": gate})
			failed_at = i
			if stop:
				break
			continue
		var switching := switches_scene(tname, sargs, Reflect.open_scene_file(),
			_open_scenes() if auto_reload else PackedStringArray(), auto_reload)
		if switching and switched_at != -1:
			results.append({"step": i, "tool": tname, "ok": false, "error": ONE_SWITCH + "step %d already changed the edited scene, and a second change in the same frame can crash the editor. This step and the ones after it did not run: call batch_execute again for the next scene." % switched_at})
			failed_at = i
			break  # whatever stop_on_error says: the steps after it were meant for the next scene
		var root_before: int = server._edited_root_id()
		var handler: Callable = tool["handler"]
		# v1.11 error echo, per STEP: the server attaches a batch-wide window at the top
		# level; marking around each sub-call pins every engine error to the step that
		# caused it.
		var echo_mark: int = server.error_echo.mark() if server.error_echo != null else 0
		var raw: Variant = handler.call(sargs)
		var rd: Dictionary = raw if raw is Dictionary else {"text": str(raw)}
		var step_echoes: Array = server.error_echo.echo_since(echo_mark) if server.error_echo != null else []
		# The backstop: another root in the edited slot is a switch, whatever the step was. A reload queued for the end
		# of the frame shows nothing yet, so with auto_reload_scenes on a switching step counts.
		if server._edited_root_id() != root_before or (auto_reload and switching and not rd.has("error")):
			if switched_at == -1:
				switched_at = i
			var now_undo := _scene_undo()
			if now_undo != null and not undos.any(func(u: Array) -> bool: return u[0] == now_undo):
				undos.append([now_undo, Journal.version_before(now_undo), Reflect.open_scene_file()])
		if rd.has("error"):
			var fail_entry := {"step": i, "tool": tname, "ok": false, "error": server.explain_error(str(rd["error"]))}
			if not step_echoes.is_empty():
				fail_entry["engine_errors"] = step_echoes
			results.append(fail_entry)
			failed_at = i
			if stop:
				break
			continue
		var ok_entry := {"step": i, "tool": tname, "ok": true, "result": _summarize(rd)}
		if not step_echoes.is_empty():
			ok_entry["engine_errors"] = step_echoes
		results.append(ok_entry)

	var out: Dictionary = {
		"ok": failed_at == -1,
		"total": (steps as Array).size(),
		"ran": results.size(),
		"failed_at": failed_at,
		"results": results,
	}
	if failed_at != -1 and want_rollback and not undos.is_empty():
		var rolled_back := true
		for k in range(undos.size() - 1, -1, -1):
			if _rollback(undos[k][0], undos[k][1]):
				Journal.rolled_back(undos[k][2])
			else:
				rolled_back = false
		out["rolled_back"] = rolled_back
		out["note"] = "Stopped at step %d. Scene edits %s; file/resource writes are not rolled back." % [
			failed_at, "rolled back" if rolled_back else "left in place"]
	elif failed_at != -1:
		out["rolled_back"] = false
	var now_scene := Reflect.open_scene_file()
	if failed_at != -1 and now_scene != start_scene:
		out["note"] = str(out.get("note", "Stopped at step %d." % failed_at)) + " The edited scene is now %s, not the one the batch started on." % now_scene
	return {"json": out}


# ---------------------------------------------------------------- rollback

## The plain UndoRedo for the open scene's history (or null if unavailable).
func _scene_undo() -> UndoRedo:
	var ur: EditorUndoRedoManager = server.get_undo_redo()
	if ur == null or not ur.has_method("get_object_history_id"):
		return null
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		return null
	var hid: int = ur.get_object_history_id(root)
	return ur.get_history_undo_redo(hid)


## Undo back to the snapshot version — precisely the actions this batch committed.
func _rollback(uredo: UndoRedo, v0: int) -> bool:
	var guard := 0
	while uredo.get_version() != v0 and uredo.has_undo() and guard < 1000:
		uredo.undo()
		guard += 1
	return uredo.get_version() == v0


# ---------------------------------------------------------------- one scene switch per batch

## The step that would change the edited scene a second time, read off the steps before any of them runs, or -1.
## Only open_scene says where it goes, so this follows its paths from `current` (the open scene's file); every
## other way a step can switch is caught by switches_scene just before that step runs.
static func second_switch(steps: Array, current: String) -> int:
	var switched := false
	for i in steps.size():
		var step: Variant = steps[i]
		if not (step is Dictionary) or str(step.get("tool", step.get("name", ""))) != "open_scene":
			continue
		var sargs: Variant = step.get("args", step.get("arguments", {}))
		var path := str((sargs as Dictionary).get("path", "")) if sargs is Dictionary else ""
		if path == current:
			continue
		if switched:
			return i
		switched = true
		current = path
	return -1


## Whether running this step can put another scene in the edited slot: open_scene of a scene that is not the open
## one (`current`), apply_template (it can open its main_scene), a batch_execute with such a step, and, with
## beckett/auto_reload_scenes on, a write to a scene in `open` (the open scenes), which the editor reloads at the end
## of the frame.
## shortcut: a uid:// path or another spelling of the open scene counts as a switch; resolve it if that refusal bites.
static func switches_scene(tool: String, args: Dictionary, current: String, open: PackedStringArray, auto_reload: bool) -> bool:
	if tool == "open_scene":
		return str(args.get("path", "")) != current
	if tool == "apply_template":
		return true
	if tool == "batch_execute":
		var inner: Variant = args.get("steps", [])
		for s in (inner as Array if inner is Array else []):
			if s is Dictionary:
				var sa: Variant = s.get("args", s.get("arguments", {}))
				if switches_scene(str(s.get("tool", s.get("name", ""))), sa if sa is Dictionary else {}, current, open, auto_reload):
					return true
		return false
	if not auto_reload or not (tool in _RELOADING_WRITES):
		return false
	var paths: Variant = args.get("paths", []) if tool == "rescan_filesystem" else [args.get("path", "")]
	if paths is Array:
		for p in paths:
			if open.has(str(p)):
				return true
	return false


static func _open_scenes() -> PackedStringArray:
	return EditorInterface.get_open_scenes() if Engine.is_editor_hint() else PackedStringArray()


func _summarize(rd: Dictionary) -> String:
	if rd.has("text"):
		return str(rd["text"])
	if rd.has("json"):
		return JSON.stringify(rd["json"])
	if rd.has("image_png_base64"):
		return "(image)"
	return "(ok)"
