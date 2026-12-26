@tool
extends RefCounted
class_name BeckettProjectTestTools

## run_project_tests (1.18): the project's own GUT or gdUnit4 tests, run by the framework's own command line in a second,
## headless Godot. The run is a job (core/jobs.gd): a call waits for it a while, then says how far it is and how to ask
## again. What the run left behind is read by core/project_test_report.gd, which also says why the XML alone will not do.
##
## The second Godot opens this project as a game, not as an editor: it imports nothing and writes nothing into .godot, so
## the two get along. It does see only what is on disk.

const CallArgs := preload("res://addons/beckett/core/callargs.gd")
const Jobs := preload("res://addons/beckett/core/jobs.gd")
const PathGuard := preload("res://addons/beckett/core/path_guard.gd")
const Report := preload("res://addons/beckett/core/project_test_report.gd")
const Version := preload("res://addons/beckett/core/version.gd")

const FRAMEWORKS := {
	"gut": {"title": "GUT", "dir": "res://addons/gut", "main": "res://addons/gut/gut_cmdln.gd", "base": "GutTest"},
	"gdunit4": {"title": "gdUnit4", "dir": "res://addons/gdUnit4", "main": "res://addons/gdUnit4/bin/GdUnitCmdTool.gd", "base": "GdUnitTestSuite"},
}
const GUT_CONFIG := "res://.gutconfig.json"
const WAIT_MS := 15000  # one call; the run goes on without it
const QUIET_MS := 3000  # how long a run says nothing before it is looked at for a framework that did not load
const TIMEOUT := 300
const TIMEOUT_MIN := 5
const TIMEOUT_MAX := 3600

var server  # mcp_server node

var _run := {}  # the last run: {id, reply} and, until it is over, what _start put there
var _seq := 0


func _register(registry) -> void:
	registry.register({
		"name": "run_project_tests",
		"description": "Run the project's own GUT or gdUnit4 tests in a separate headless Godot: what passed and what failed, each failure with its message, file and line. A crash, a hang, a script that does not load or no tests found is reported as that, never as a pass. Without path: the framework's config, else res://test and res://tests. Answers within 15 s; a longer run gives a job_id to ask again. help(tool=\"run_project_tests\") has the reply fields.",
		"input_schema": {"type": "object", "properties": {
			"path": {"type": "string", "description": "a folder, subfolders included, or one test script"},
			"framework": {"type": "string", "enum": ["auto", "gut", "gdunit4"], "description": "default auto"},
			"timeout": {"type": "integer", "description": "seconds until the run is ended, 5-3600 (default 300)"},
			"list_passed": {"type": "boolean", "description": "also name the tests that passed"},
			"job_id": {"type": "string", "description": "wait on for this run"},
			"cancel": {"type": "boolean", "description": "end the run"},
		}},
		"help": "The framework has to be in the project already (GUT in res://addons/gut, gdUnit4 in res://addons/gdUnit4); it need not be enabled as a plugin. Needs Godot 4.4+. The tests see what is on disk, so save open scenes and scripts first. They run as the project: what they write to user:// or res:// stays.\n\nWhat runs without a path. GUT: res://.gutconfig.json when it names dirs or tests, else res://test and res://tests with their subfolders. gdUnit4: the folder in the project setting gdunit4/settings/test/test_lookup_folder, else the same two. With a path that is all that runs; the other settings in .gutconfig.json (prefix, suffix, hooks) still count.\n\nstate says how it went, and ok is true only for passed:\n- passed: at least one test passed, none failed, every test script loaded and the run ended cleanly.\n- failed: see failures. Also when a test script did not load (not_loaded: its tests never ran), or when the run ended with an error code after all tests passed (notes says so).\n- no_tests: nothing to run was found. none_passed: every test was skipped, pending or without an assert.\n- crashed: the run broke off in the middle of a test, because the engine went down or something called quit(); during names the test, last_output has the last lines.\n- timed_out, cancelled: during is where it was. did_not_run: it ended before the first test, and no_report: the tests ran but the framework wrote no report (gdUnit4 6 lets a project switch it off); see last_output.\n\ncounts: scripts, tests and how many of them passed, failed and so on; a number that is 0 is left out.\n\nfailures: {test, file, line, message}. file and line are the place that went wrong. When that is not in the test script itself, suite names the test script and stack lists the calls. On Godot 4.4 and for some engine errors the framework does not know the line: then there is test_line, where the test begins, in place of line. An inner class is written TestInner.test_x, a parameter set as the framework writes it. gdUnit4 prints a text difference with the letters that went and the ones that came side by side: 'but was xsum' means sum came where x was expected. skipped, risky (GUT: a test without an assert) and flaky (gdUnit4: passed only when tried again) are lists of the same shape.\n\nAlso, when there is something to say: orphans {count, in}, warnings (from the framework), script_errors (errors in the game's or the tests' code that did not fail a test: GUT 9.4 lets a test pass that one of them stopped halfway), suites (with list_passed: the numbers per script and the tests that passed). A list that was cut short has a <name>_not_shown count.\n\nA run is one at a time. An answer with state running has job_id, seconds and now (the test it is in): call again with that job_id until the state is another. The result stays there to be asked for again until the next run.\n\nHeadless: there is no window and nothing is drawn, so a test that compares pictures cannot pass. The keys, actions and clicks a test sends do arrive, although gdUnit4 warns that they do not. C# tests are not run here (gdUnit4Net: dotnet test).",
		"handler": Callable(self, "_run_tests"),
	})


# ---------------------------------------------------------------- handler

func _run_tests(args: Dictionary) -> Dictionary:
	var asked := str(args.get("job_id", ""))
	var cancel := CallArgs.flag(args, "cancel")
	if asked.is_empty() and not cancel:
		if not _over():
			return {"error": "%s is still running: wait for it with job_id=%s, or end it with cancel=true" % [_run["id"], _run["id"]]}
		var refused := _start(args)
		if not refused.is_empty():
			return refused
	elif _run.is_empty() or not asked in ["", _run["id"]]:
		return {"error": "there is no run%s%s" % ["" if asked.is_empty() else " '%s'" % asked.left(40), "" if _run.is_empty() else " (the last one is %s)" % _run["id"]]}
	if cancel and not _over():
		server.jobs.cancel(_run["id"])
	Jobs.poll_until(WAIT_MS, 20, func() -> Dictionary: return {"over": true} if _over() else {})
	if _over():
		var reply: Dictionary = _run["reply"]
		return reply if reply.has("error") else {"json": reply}
	var seen := Report.console(_run["framework"], server.jobs.output_of(_run["id"])["stdio"])
	var out := {"state": "running", "job_id": _run["id"], "framework": _run["name"], "ran": _run["ran"], "seconds": server.jobs.status(_run["id"])["seconds"]}
	if not str(seen["suite"]).is_empty():
		out["now"] = str(seen["suite"]) + ("" if str(seen["test"]).is_empty() else " > %s" % seen["test"])
	out["next"] = "run_project_tests job_id=%s (cancel=true ends it)" % _run["id"]
	return {"json": out}


## {} when the run is on its way, else the refusal.
func _start(args: Dictionary) -> Dictionary:
	if not Jobs.reads_output():
		return {"error": "run_project_tests needs Godot 4.4 or later (this is %s): before that an editor cannot read what another process prints." % _engine()}
	var pick := _framework(str(args.get("framework", "auto")))
	if pick.has("error"):
		return pick
	var id: String = pick["id"]
	var fw: Dictionary = FRAMEWORKS[id]
	var limit := int(args.get("timeout", TIMEOUT))
	if limit < TIMEOUT_MIN or limit > TIMEOUT_MAX:
		return {"error": "timeout is in seconds, %d to %d, not %d" % [TIMEOUT_MIN, TIMEOUT_MAX, limit]}
	var target := _target(id, str(args.get("path", "")).strip_edges())
	if target.has("error"):
		return target
	# A framework whose classes the project does not know prints a page of parse errors, or nothing, and runs no test.
	if not ProjectSettings.get_global_class_list().any(func(c: Dictionary) -> bool: return c["class"] == fw["base"]):
		return {"error": "%s is in %s, but the project does not know its classes yet (%s is not registered), so no test can run." % [fw["title"], fw["dir"], fw["base"]],
			"suggestion": "Call rescan_filesystem, then this again."}

	_seq += 1
	var folder := str(OS.call("get_temp_dir")).replace("\\", "/").path_join("beckett_tests/%d_%d" % [OS.get_process_id(), _seq])
	_remove(folder)  # a process that had this id before may have left one
	var made := DirAccess.make_dir_recursive_absolute(folder)
	if made != OK:
		return {"error": "cannot make a folder for the report at %s: %s" % [folder, error_string(made)]}
	var arguments := ["--headless", "--path", ProjectSettings.globalize_path("res://"), "-s", fw["main"]]
	arguments.append_array(command(id, target["paths"], folder))
	# The project's Beckett autoload is in the second Godot too, and would take this editor's place for its running game: it
	# finds nobody on port 1.
	var port := OS.get_environment("BECKETT_RUNTIME_PORT")
	OS.set_environment("BECKETT_RUNTIME_PORT", "1")
	var job: Dictionary = server.jobs.spawn("tests", OS.get_executable_path(), arguments, {}, limit * 1000, true)
	if port.is_empty():
		OS.unset_environment("BECKETT_RUNTIME_PORT")
	else:
		OS.set_environment("BECKETT_RUNTIME_PORT", port)
	if job.has("error"):
		_remove(folder)
		return job
	_run = {"id": job["job_id"], "reply": {}, "framework": id, "name": ("%s %s" % [fw["title"], Version.from_cfg(fw["dir"] + "/plugin.cfg")]).trim_suffix(" " + Version.UNKNOWN),
		"ran": target["ran"], "folder": folder, "list_passed": CallArgs.flag(args, "list_passed"), "bytes": -1, "look_at": 0}
	return {}


## Which framework: {id}, or {error, suggestion}.
func _framework(asked: String) -> Dictionary:
	asked = asked.strip_edges().to_lower()
	if not asked in ["", "auto"] and not FRAMEWORKS.has(asked):
		return {"error": "framework is auto, gut or gdunit4, not '%s'" % asked.left(40)}
	var found := FRAMEWORKS.keys().filter(func(id: String) -> bool: return FileAccess.file_exists(FRAMEWORKS[id]["main"]))
	if FRAMEWORKS.has(asked):
		if asked in found:
			return {"id": asked}
		return {"error": "%s is not in this project: there is no %s" % [FRAMEWORKS[asked]["title"], FRAMEWORKS[asked]["main"]]}
	if found.size() == 1:
		return {"id": found[0]}
	if found.is_empty():
		return {"error": "Neither GUT (res://addons/gut) nor gdUnit4 (res://addons/gdUnit4) is in this project.",
			"suggestion": "Install one of them: the editor's AssetLib tab has both (Beckett Full: asset_lib_search query=gut or query=gdunit4). Their newest releases need Godot 4.5 or later; for 4.4 take GUT 9.4 or gdUnit4 5.x."}
	return {"error": "Both GUT and gdUnit4 are in this project: pass framework=gut or framework=gdunit4."}


## What to run: {paths, ran}, where no paths means the framework's own config says it; or {error}.
func _target(id: String, path: String) -> Dictionary:
	if not path.is_empty():
		var guard: Dictionary = PathGuard.check_read(path)
		if guard.has("error"):
			return guard
		var at := ProjectSettings.localize_path(path)
		at = at if at == "res://" else at.trim_suffix("/")
		if not at.begins_with("res://"):
			return {"error": "path must lie in the project (res://): %s" % path.left(160)}
		if DirAccess.dir_exists_absolute(at) or (at.get_extension() == "gd" and FileAccess.file_exists(at)):
			if id == "gut" and at.contains(","):
				return {"error": "GUT takes a comma for the end of a path, so it cannot be given %s" % at.left(160)}
			return {"paths": [at], "ran": at}
		return {"error": "path is a folder or a .gd test script, and %s is neither" % at.left(160) if FileAccess.file_exists(at) else "there is no %s" % at.left(160)}
	var paths: Array = ["res://test", "res://tests"]
	if id == "gut":
		var config: Variant = JSON.parse_string(FileAccess.get_file_as_string(GUT_CONFIG)) if FileAccess.file_exists(GUT_CONFIG) else null
		if config is Dictionary and (config.get("dirs") or config.get("tests")):
			return {"paths": [], "ran": GUT_CONFIG}
	else:
		var folder := str(ProjectSettings.get_setting("gdunit4/settings/test/test_lookup_folder", "")).trim_prefix("res://").trim_suffix("/")
		if not folder.is_empty() and DirAccess.dir_exists_absolute("res://" + folder):
			paths = ["res://" + folder]
	paths = paths.filter(func(p: String) -> bool: return DirAccess.dir_exists_absolute(p))
	if paths.is_empty():
		return {"error": "There is no res://test or res://tests folder, so pass path: the folder with the tests, or one test script."}
	return {"paths": paths, "ran": ", ".join(PackedStringArray(paths))}


## The framework's own arguments for running `paths` with the report in `folder`. An empty flag is not idle: GUT adds what
## .gutconfig.json names to what the command line does, unless that says otherwise.
static func command(id: String, paths: Array, folder: String) -> Array:
	if id == "gdunit4":
		var out := ["--ignoreHeadlessMode", "-c", "-rc", "1", "-rd", folder]
		for p in paths:
			out.append_array(["-a", p])
		return out
	var out := ["-gexit", "-gdisable_colors", "-glog=1", "-gjunit_xml_file=%s/results.xml" % folder]
	if paths.is_empty():
		return out
	out.append_array(["-gselect=", "-ginner_class=", "-gunit_test_name="])
	if str(paths[0]).ends_with(".gd"):
		return out + ["-gdir=", "-gtest=%s" % paths[0]]
	return out + ["-gdir=%s" % ",".join(PackedStringArray(paths)), "-ginclude_subdirs", "-gtest="]


# ---------------------------------------------------------------- the run

## Is there nothing running (any more)? Reads the result once when a run has ended. One whose framework did not load never
## ends by itself, so that is looked for when it has been quiet a while.
func _over() -> bool:
	if _run.is_empty() or not _run["reply"].is_empty():
		return true
	server.jobs.tick()
	var st: Dictionary = server.jobs.status(_run["id"])
	if not bool(st["running"]):
		_finish(st, str(st.get("ended_by", "")))
		return true
	if int(st["bytes"]) != int(_run["bytes"]):
		_run["bytes"] = st["bytes"]
		_run["look_at"] = Time.get_ticks_msec() + QUIET_MS
	elif Time.get_ticks_msec() >= int(_run["look_at"]):
		_run["look_at"] = Time.get_ticks_msec() + QUIET_MS
		var said: Dictionary = server.jobs.output_of(_run["id"])
		if not Report.framework_error(said["stderr"], FRAMEWORKS[_run["framework"]]["dir"]).is_empty() and str(Report.console(_run["framework"], said["stdio"])["suite"]).is_empty():
			server.jobs.cancel(_run["id"])
			_finish(server.jobs.status(_run["id"]), "")
			return true
	return false


func _finish(st: Dictionary, ended_by: String) -> void:
	var said: Dictionary = server.jobs.output_of(_run["id"])
	var reply: Dictionary = Report.read({
		"framework": _run["framework"], "dir": FRAMEWORKS[_run["framework"]]["dir"], "name": _run["name"], "engine": _engine(),
		"ran": _run["ran"], "seconds": st["seconds"], "xml": _xml(_run["folder"]), "out": said["stdio"], "err": said["stderr"],
		"exit_code": st["exit_code"], "ended_by": ended_by, "list_passed": _run["list_passed"],
	})
	server.jobs.drop(_run["id"])
	_remove(_run["folder"])
	_run = {"id": _run["id"], "reply": reply}


## The server is stopping: a run must not go on without it.
func stop_background() -> void:
	if not _over():
		server.jobs.cancel(_run["id"])
		_over()


## The report in the run's folder: GUT writes it there (with a time in its name when .gutconfig.json asks for one),
## gdUnit4 into report_1.
static func _xml(folder: String) -> String:
	for dir in [folder, folder + "/report_1"]:
		if DirAccess.dir_exists_absolute(dir):
			for f in DirAccess.get_files_at(dir):
				if f.get_extension() == "xml":
					return FileAccess.get_file_as_string(dir.path_join(f))
	return ""


## The files of a process that was just killed stay in use a moment longer.
static func _remove(folder: String) -> void:
	for i in 50:
		if not DirAccess.dir_exists_absolute(folder):
			return
		_remove_all(folder)
		OS.delay_msec(4 if i > 0 else 0)


## Never through a link: that would empty the folder behind it.
static func _remove_all(path: String) -> void:
	var d := DirAccess.open(path) if path.contains("/beckett_tests/") else null
	if d == null:
		return
	d.include_hidden = true
	for f in d.get_files():
		d.remove(f)
	for sub in d.get_directories():
		if d.is_link(sub):
			d.remove(sub)
		else:
			_remove_all(path + "/" + sub)
	DirAccess.remove_absolute(path)


static func _engine() -> String:
	var v := Engine.get_version_info()
	return "%d.%d.%d" % [v["major"], v["minor"], v["patch"]]
