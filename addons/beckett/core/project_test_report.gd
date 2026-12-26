@tool
extends RefCounted

## What a GUT or gdUnit4 run leaves behind, read into one shape (run_project_tests, 1.18): the JUnit XML it wrote, what it
## printed, and how its process ended. The XML alone is not enough. GUT's leaves out a test script that does not load (and
## the run still exits 0), what fails in before_all and after_all, and every failing assert of a test but the first;
## gdUnit4's keeps the failure of a test that passed when it was tried again. Every rule here was measured on GUT 9.4.0,
## 9.6.1 and 9.7.1 and gdUnit4 5.1.1 and 6.2.3, on Godot 4.4.1, 4.6.2 and 4.7.2.
##
## Text in, data out: no process and no editor, so the unit suite feeds it real reports.

const SHOWN := 40  # entries of one list in the reply; the rest is counted, not dropped without a word
const SUITES_SHOWN := 100
const NAMES_SHOWN := 500  # tests that passed, with list_passed
const MESSAGES_MAX := 20000  # characters the messages of all failures share: a few get room for a long one
const TEXT_MAX := 800  # characters of anything else
const TAIL_MAX := 1500  # characters of output shown for a run that left no report


## The reply for a run that is over. `run`: framework ("gut" or "gdunit4"), dir (its addon folder), name ("GUT 9.7.1"),
## engine ("4.7.2"), ran (what it was given), seconds, xml ("" when it left none), out and err (the two streams), exit_code,
## ended_by ("", "cancel" or "timeout") and list_passed. {state, ok, framework, ...}, or {error, suggestion} when the
## framework itself did not load: as a rule no test runs then, and some run and leave no report.
static func read(run: Dictionary) -> Dictionary:
	var gut: bool = run["framework"] == "gut"
	var dir := str(run["dir"])
	var seen := console(str(run["framework"]), str(run["out"]))
	var errors := _errors(str(run["err"]))
	var parts := _elements(str(run["xml"]))
	var reported := not parts.is_empty()
	var ended_by := str(run["ended_by"])
	var began := not str(seen["suite"]).is_empty()
	if not reported and ended_by.is_empty() and (not began or bool(seen["over"])):
		var why := framework_error(str(run["err"]), dir)
		if not why.is_empty():
			return {"error": "%s does not load properly on Godot %s and left no report, so there is no result: %s" % [run["name"], run["engine"], why],
				"suggestion": "Install the release of it made for this Godot version%s. If it was only just copied into the project, run rescan_filesystem first: its classes have to be registered." % (" (GUT 9.6 needs Godot 4.5 or later, 9.4 runs on 4.4)" if gut else " (gdUnit4 6 needs Godot 4.5 or later, 5.x runs on 4.4)")}

	var tests: Array = _gut_tests(parts, seen, errors, dir) if gut else _gdunit_tests(parts, seen)
	for s in tests:  # a failure the report counts and nothing describes is one all the same
		if int(s.get("counted", 0)) > 0 and not tests.any(func(t: Dictionary) -> bool: return t["status"] == "failed" and t["file"] == s["file"] and t["inner"] == s["inner"]):
			s.merge({"status": "failed", "outside": true, "said": [{"message": "The report counts %d failure%s here and does not say what failed." % [s["counted"], "" if s["counted"] == 1 else "s"]}]}, true)
	var lists := {"failures": [], "skipped": [], "risky": [], "flaky": []}
	var counts := {"scripts": 0, "tests": 0}
	var suites := {}
	var named := 0
	for t in tests:
		if not suites.has(t["file"]):
			suites[t["file"]] = {"file": t["file"]}
			counts["scripts"] += 1
		var status := str(t["status"])
		if status.is_empty():
			continue  # the suite itself
		if not t.has("outside"):
			for tally in [counts, suites[t["file"]]]:
				tally[status] = int(tally.get(status, 0)) + 1
			counts["tests"] += 1
		if status == "passed":
			if bool(run["list_passed"]) and named < NAMES_SHOWN:
				var names: Array = suites[t["file"]].get("passed_tests", [])
				names.append(_label(t))
				suites[t["file"]]["passed_tests"] = names
				named += 1
			continue
		var key: String = {"failed": "failures"}.get(status, status)
		for said in (t["said"] if key == "failures" else t["said"].slice(0, 1)):
			lists[key].append([t, said])
	for s in seen["skipped"]:
		lists["skipped"].append([_record(str(s["suite"]), "", "skipped"), {"message": s["message"]}])
	var empty := suites.keys().filter(func(f: String) -> bool: return suites[f].size() == 1 and not seen["skipped"].any(func(s: Dictionary) -> bool: return str(s["suite"]).begins_with(f)))

	var not_loaded := _not_loaded(errors, dir)
	var dropped := not_loaded.filter(func(o: Dictionary) -> bool: return _is_test_script(o["file"]))
	var exit_code := int(run["exit_code"])
	var notes: Array = []
	var state := "passed"
	if not ended_by.is_empty():
		state = "timed_out" if ended_by == "timeout" else "cancelled"
		if reported:
			notes.append("The tests had finished and left their report: the run did not quit by itself.")
	elif not reported and began:
		state = "no_report" if bool(seen["over"]) else "crashed"
		if state == "crashed" and exit_code == 0:
			notes.append("It ended in the middle of a test with exit code 0: the test, or the game's code, called quit().")
	elif not dropped.is_empty() or not lists["failures"].is_empty():
		state = "failed"
	elif not reported:
		state = "no_tests" if bool(seen["none"]) else "did_not_run"
	elif int(counts["tests"]) == 0:
		state = "no_tests"
	elif exit_code != 0 and (gut or exit_code != 101):  # gdUnit4's 101: passed, with orphans
		state = "failed"
		notes.append("No test failed, but the run ended with exit code %d: a hook of the framework can set one, and so can a crash while the game quits." % exit_code)
	elif int(counts.get("passed", 0)) + int(counts.get("flaky", 0)) == 0:
		state = "none_passed"
	if state == "no_tests":
		notes.append("Nothing to run in %s: %s." % [run["ran"], "GUT takes scripts named test_*.gd (prefix and suffix in .gutconfig.json change that) that extend GutTest, and their functions named test_*" if gut else "gdUnit4 takes scripts that extend GdUnitTestSuite, and their functions named test_*"])
	elif not empty.is_empty():
		notes.append("No test in %s%s." % [", ".join(PackedStringArray(empty.slice(0, 10))), " and %d more" % (empty.size() - 10) if empty.size() > 10 else ""])
	if not dropped.is_empty():
		notes.append("%d test script%s did not load, so the tests in %s did not run (see not_loaded).%s" % [dropped.size(), "" if dropped.size() == 1 else "s", "it" if dropped.size() == 1 else "them", "" if gut or reported else " gdUnit4 runs nothing at all while one does not load."])

	var out := {"state": state, "ok": state == "passed", "framework": run["name"], "ran": run["ran"], "seconds": run["seconds"]}
	if reported:
		out["counts"] = counts
	elif not state in ["no_tests", "failed"]:
		if began and state != "no_report":
			out["during"] = _entry(_record(str(seen["suite"]), str(seen["test"]), ""), {})
		if ended_by.is_empty():
			out["exit_code"] = exit_code
		out["last_output"] = _tail(str(run["out"]), str(run["err"]), dir)
	var room := clampi(int(MESSAGES_MAX / maxf(lists["failures"].size(), 1.0)), int(MESSAGES_MAX / float(SHOWN)), 4000)
	for key in lists:
		_add(out, key, lists[key].slice(0, SHOWN).map(func(pair: Array) -> Dictionary: return _entry(pair[0], pair[1], room if key == "failures" else TEXT_MAX)), lists[key].size())
	_add(out, "not_loaded", not_loaded.slice(0, SHOWN), not_loaded.size())
	_add_script_errors(out, errors, lists["failures"], dir, str(run["name"]), seen["warnings"])
	if int(seen["orphans"]) > 0:
		out["orphans"] = {"count": seen["orphans"]}
		_add(out["orphans"], "in", seen["orphans_in"].slice(0, SHOWN), seen["orphans_in"].size())
	var warnings: Array = seen["warnings"].filter(func(w: String) -> bool: return not not_loaded.any(func(o: Dictionary) -> bool: return w.contains(str(o["file"]))))
	_add(out, "warnings", warnings.slice(0, SHOWN), warnings.size())
	if bool(run["list_passed"]):
		_add(out, "suites", suites.values().slice(0, SUITES_SHOWN), suites.size())
		if named < int(counts.get("passed", 0)):
			out["passed_tests_not_shown"] = int(counts["passed"]) - named
	if not notes.is_empty():
		out["notes"] = notes
	return out


## Why the framework's own scripts did not load, "" when they did. Such a run prints that and then, as often as not,
## sits there for good: there is no main loop left that could quit.
static func framework_error(err: String, dir: String) -> String:
	var errors := _errors(err)
	var why := ""
	for e in errors:
		var message := str(e["message"])
		if message.begins_with("Failed to load script \"%s/" % dir):
			why = message
	if not why.is_empty():
		for e in errors:
			if str(e["file"]).begins_with(dir + "/") and str(e["message"]).begins_with("Parse Error: "):
				return "%s (%s:%d)" % [e["message"], e["file"], e["line"]]
	return why


## What the framework printed that its report leaves out: {suite, test (the one that was running, "" between two), failures:
## [{suite, test, said}], flaky: {"<suite>\n<test>": true}, skipped: [{suite, message}], orphans, orphans_in, warnings, none
## (it found no test), over (it came to its summary)}.
static func console(framework: String, text: String) -> Dictionary:
	var seen := {"suite": "", "test": "", "failures": [], "flaky": {}, "skipped": [], "orphans": 0, "orphans_in": [], "warnings": [], "none": false, "over": false}
	if framework == "gut":
		_gut_console(text, seen)
	else:
		_gdunit_console(text, seen)
	return seen


# ---------------------------------------------------------------- GUT

## The tests in a GUT report. It has one failing assert per test; the console has them all, and the ones outside any test.
static func _gut_tests(parts: Array, seen: Dictionary, errors: Array, dir: String) -> Array:
	var out: Array = []
	var by_name := {}
	var suite := ""
	var t := {}
	for p in parts:
		match str(p["tag"]):
			"testsuite":
				suite = "res://" + str(p.get("name", ""))
				out.append(_record(suite, "", ""))
				out[-1]["counted"] = int(p.get("failures", "0"))
			"testcase":
				var status := str(p.get("status", ""))
				t = _record(suite, str(p.get("name", "")), {"pass": "passed", "fail": "failed", "no asserts": "risky"}.get(status, "skipped"))
				if t["status"] != "passed":
					t["said"] = [{}]
				if t["status"] == "skipped":
					t["said"] = [{"message": status}]
				by_name[suite + "\n" + str(t["test"])] = t
				out.append(t)
			"failure":
				t["said"] = [_gut_said(str(p["text"]), 6)]
			"skipped":
				t["said"] = [{"message": str(p["text"])}]
	for f in seen["failures"]:
		var key := "%s\n%s" % [f["suite"], f["test"]]
		if not by_name.has(key):  # before_all, after_all: the report counts them and says no more
			by_name[key] = _record(str(f["suite"]), str(f["test"]), "failed")
			by_name[key]["outside"] = true
			if not parts.is_empty():
				out.append(by_name[key])
		var known: Array = by_name[key]["said"]
		if not f["said"] in known:
			known.append(f["said"])
	# An engine error or push_error inside a test fails it in GUT 9.5+, without a line: the engine's own text has the place.
	var unexpected := RegEx.create_from_string("^Unexpected Errors:\\n\\s*\\[1\\] <[^>]*>(.*)")
	for r in out:
		for said in r.get("said", []):
			var m := unexpected.search(str(said.get("message", ""))) if int(said.get("line", 0)) <= 0 else null
			if m == null:
				continue
			for e in errors:
				if str(e["message"]).get_slice("\n", 0) == m.get_string(1) and e["frames"].any(func(f: Dictionary) -> bool: return f["file"] == r["file"] and f["fn"] == r["test"]):
					said.merge(_place(e, dir), true)
					break
	return out


## One failing assert as GUT words it: the text, then "at line N" (-1: not known). Its further lines are indented. A plain
## assert_true(x) has no text at all.
static func _gut_said(text: String, indent: int) -> Dictionary:
	var said := {}
	var at := RegEx.create_from_string("(?:^|\\n)\\s*at line (-?\\d+)\\s*$").search(text)
	if at != null:
		text = text.left(at.get_start())
		said["line"] = int(at.get_string(1))
	if text.strip_edges().is_empty():
		text = "(no message: the assert was given no text)"
	said["message"] = text.replace("\n" + " ".repeat(indent), "\n")
	return said


static func _gut_console(text: String, seen: Dictionary) -> void:
	var suite := RegEx.create_from_string("^res://.*\\.gd(\\.\\w+)?$")
	var test := RegEx.create_from_string("^\\* (test_[^ <]*|before_all|after_all)(?:<|$)")  # a game may print a list with stars too
	var orphans := RegEx.create_from_string("^    (?:\\[Orphans\\]:  )?(\\d+)\\S* (?:new orphan|Orphans)")
	var all_orphans := RegEx.create_from_string("^(?:Orphans +|\\[Orphans\\]:  )(\\d+)")  # 9.4's total of the run counts one of its own: its numbers per script do not
	var summary := RegEx.create_from_string("^= (?:Run Summary|\\d+ Orphans)")
	var warning := RegEx.create_from_string("^ *\\[(?:GUT )?(?:WARNING|ERROR)\\]:  (.*)$")
	var said: Array = []  # the lines of the failing assert being read: it goes on until "at line N"
	for line in text.split("\n"):
		var total := all_orphans.search(line)
		if total != null:
			seen["orphans"] += int(total.get_string(1))
		elif summary.search(line) != null:
			seen["over"] = true  # it says every failure again
			seen["test"] = ""
		elif seen["over"]:
			continue
		elif suite.search(line) != null:
			seen["suite"] = line
			seen["test"] = ""
			said = []
		elif test.search(line) != null:
			seen["test"] = test.search(line).get_string(1)
			said = []
		elif line.ends_with(" passed.") and line.contains("/"):
			seen["test"] = ""
		elif line.begins_with("    [Failed]:  ") or line == "    [Failed] ":
			said = [line.substr(15)]
		elif not said.is_empty():
			said.append(line)
			if line.strip_edges().begins_with("at line "):
				seen["failures"].append({"suite": seen["suite"], "test": seen["test"], "said": _gut_said("\n".join(PackedStringArray(said)), 4)})
				said = []
		elif line.begins_with("    - [Script skipped]:"):
			seen["skipped"].append({"suite": seen["suite"], "message": line.get_slice("]:", 1).strip_edges()})
		else:
			var o := orphans.search(line)
			var w := warning.search(line)
			if o != null:
				seen["orphans_in"].append("%s > %s" % [seen["suite"], seen["test"]])
			elif w != null and w.get_string(1) != "Nothing was run.":
				seen["warnings"].append(w.get_string(1).left(TEXT_MAX))


# ---------------------------------------------------------------- gdUnit4

static func _gdunit_tests(parts: Array, seen: Dictionary) -> Array:
	var out: Array = []
	var suite := ""
	var s := {}
	var t := {}
	for p in parts:
		match str(p["tag"]):
			"testsuite":
				suite = "res://" + str(p.get("package", "")).path_join(str(p.get("name", ""))) + ".gd"
				s = _record(suite, "", "")
				s["counted"] = int(p.get("failures", "0")) + int(p.get("errors", "0"))
				out.append(s)
			"testcase":
				t = _record(suite, str(p.get("name", "")).xml_unescape(), "passed")
				if seen["flaky"].has(suite + "\n" + str(t["test"])):
					t["status"] = "flaky"
				out.append(t)
			"failure", "error":
				if t["status"] == "passed":
					t["status"] = "failed" if s["counted"] > 0 else "flaky"  # the suite counts every failure but those
				if t["status"] == "failed":
					s["counted"] -= 1  # what is left at the end failed in before() or after()
				var said := _gdunit_said(str(p.get("message", "")).xml_unescape(), str(p["text"]))
				if not said in t["said"]:  # a test that is tried again says the same again
					t["said"].append(said)
			"skipped":
				t["status"] = "skipped"
				t["said"] = [{"message": str(p["text"])}]
	for f in seen["failures"]:
		if out.any(func(o: Dictionary) -> bool: return o["file"] == f["suite"] and int(o.get("counted", 0)) > 0):
			var r := _record(str(f["suite"]), str(f["test"]), "failed")
			r["outside"] = true
			r["said"] = [f["said"]]
			out.append(r)
	return out


## One failure as gdUnit4 words it. The attribute ends in "res://suite.gd:N", but for an error in the game's code N is a
## line of THAT script: the trace says which (6.x "at 'fn' in res://x.gd:5" per frame, 5.x "'at: fn (res://x.gd:5)'").
static func _gdunit_said(attribute: String, text: String) -> Dictionary:
	var said := {}
	var frames := _gdunit_trace().search_all(text)
	if frames.is_empty():
		var at := RegEx.create_from_string("(res://.*):(-?\\d+)$").search(attribute)
		if at != null:
			said = {"file": at.get_string(1), "line": int(at.get_string(2))}
	else:
		said = _gdunit_frame(frames[0])
		if frames.size() > 1:
			said["stack"] = frames.map(func(m: RegExMatch) -> String: return "%s (%s:%d)" % [_gdunit_frame(m)["fn"], _gdunit_frame(m)["file"], _gdunit_frame(m)["line"]])
		said.erase("fn")
	said["message"] = _gdunit_trace().sub(text, "", true)
	return said


static func _gdunit_trace() -> RegEx:
	return RegEx.create_from_string("\\n?\\t(?:at '(.*?)' in (res://.*?\\.\\w+):(\\d+)|'at: (.*?) \\((res://.*?):(\\d+)\\)')")


static func _gdunit_frame(m: RegExMatch) -> Dictionary:
	var i := 1 if m.get_start(1) >= 0 else 4
	return {"fn": m.get_string(i), "file": m.get_string(i + 1), "line": int(m.get_string(i + 2))}


static func _gdunit_console(text: String, seen: Dictionary) -> void:
	var step := RegEx.create_from_string("^  (res://.+?\\.gd) > (.+) (STARTED|PASSED|FAILED|FLAKY|SKIPPED)\\b")
	var orphans := RegEx.create_from_string("(?:WARNING: )?Detected <?\\d+>? (?:possible )?orphan nodes")
	var all_orphans := RegEx.create_from_string("^Overall Summary:.* (\\d+) orphans")
	var outside := RegEx.create_from_string("^ *\\S+(?: > finalize\\(\\)|:finali?ze)")
	var last := ""
	var said: Array = []  # what before() or after() failed with: it goes on until the suite's statistics
	var reading := false
	for line in text.split("\n"):
		var m := step.search(line)
		if m != null:
			seen["suite"] = m.get_string(1)
			last = "%s > %s" % [m.get_string(1), m.get_string(2)]
			seen["test"] = m.get_string(2) if m.get_string(3) == "STARTED" else ""
			if m.get_string(3) == "FLAKY":
				seen["flaky"]["%s\n%s" % [m.get_string(1), m.get_string(2)]] = true
		elif line.begins_with("Run Test Suite: "):
			seen["suite"] = line.trim_prefix("Run Test Suite: ")
			last = "%s > before or after" % seen["suite"]
		elif line.begins_with("Statistics: "):
			if reading:
				_gdunit_outside("\n".join(PackedStringArray(said)), seen)
			reading = false
			said = []
		elif outside.search(line) != null:
			reading = true
			last = "%s > before or after" % seen["suite"]
		elif orphans.search(line) != null:
			if not last in seen["orphans_in"]:
				seen["orphans_in"].append(last)
			if reading:  # 6.x puts it behind the trace of the last failure, on one line
				said.append(line.left(orphans.search(line).get_start()))
		elif reading:
			said.append(line)
		elif line.begins_with("No test cases found"):
			seen["none"] = true
		elif line.begins_with("Overall Summary:"):
			seen["over"] = true
			var total := all_orphans.search(line)
			seen["orphans"] = int(total.get_string(1)) if total != null else 0


## What before() and after() failed with, one entry for each: 6.x ends every failure with its trace, 5.x has "Report:"
## and "line N:" in front of each. A suite that skips itself says why here.
static func _gdunit_outside(text: String, seen: Dictionary) -> void:
	var pos := 0
	for m in _gdunit_trace().search_all(text):
		var message := text.substr(pos, m.get_start() - pos).strip_edges()
		pos = m.get_end()
		if not message.is_empty():  # else a further frame of the one before
			var said := _gdunit_frame(m)
			said["message"] = message
			seen["failures"].append({"suite": seen["suite"], "test": said["fn"], "said": said})
			said.erase("fn")
	if pos > 0:
		return
	var numbered := RegEx.create_from_string("^line (\\S+): ")
	for part in text.split("  Report:", false):
		var at := numbered.search(part.strip_edges())
		var message := part.strip_edges().substr(at.get_end() if at != null else 0)
		if message.begins_with("The Entire test-suite is skipped"):
			seen["skipped"].append({"suite": seen["suite"], "message": message})
		elif not message.is_empty() and message != "WARNING:":  # that one is about orphans
			seen["failures"].append({"suite": seen["suite"], "test": "before or after", "said": {
				"line": int(at.get_string(1)) if at != null and at.get_string(1).is_valid_int() else -1, "message": message}})


# ---------------------------------------------------------------- the engine's errors

## The errors the engine printed: [{kind ("SCRIPT ERROR", "ERROR", "WARNING"...), message, file, line, frames: [{fn, file,
## line}]}]. frames needs Godot 4.5+ (4.4 keeps no call stack outside the debugger).
static func _errors(text: String) -> Array:
	var head := RegEx.create_from_string("^(?:USER )?((?:SCRIPT |SHADER )?ERROR|WARNING): (.*)$")
	var at := RegEx.create_from_string("^   at: (.*) \\((.*):(-?\\d+)\\)$")
	var frame := RegEx.create_from_string("^ +\\[\\d+\\] (.*) \\((res://.*):(\\d+)\\)$")
	var out: Array = []
	var e := {}
	for line in text.split("\n"):
		var m := head.search(line)
		if m != null:
			e = {"kind": m.get_string(1), "message": m.get_string(2), "file": "", "line": 0, "frames": []}
			out.append(e)
			continue
		if e.is_empty() or not line.begins_with("   "):
			if not e.is_empty() and str(e["file"]).is_empty() and str(e["message"]).length() < TEXT_MAX:
				e["message"] = str(e["message"]) + "\n" + line  # a message of several lines
			continue
		m = at.search(line)
		if m != null:
			e["file"] = m.get_string(2)
			e["line"] = int(m.get_string(3))
			continue
		m = frame.search(line)
		if m != null:
			e["frames"].append({"fn": m.get_string(1), "file": m.get_string(2), "line": int(m.get_string(3))})
	return out


## Where in the project an error came from: {file, line}, {} when no script outside `dir` (the framework) had a part in it.
static func _place(e: Dictionary, dir: String) -> Dictionary:
	for f in [e] + e["frames"]:
		if str(f["file"]).begins_with("res://") and not str(f["file"]).begins_with(dir + "/"):
			return {"file": f["file"], "line": f["line"]}
	return {}


## Would tests have run from this script? One that inherits them all has none in its text, but then a name that says so.
static func _is_test_script(file: String) -> bool:
	return file.get_file().to_lower().contains("test") or (FileAccess.file_exists(file) and FileAccess.get_file_as_string(file).contains("func test_"))


## The project's scripts that did not load: [{file, line?, message}].
static func _not_loaded(errors: Array, dir: String) -> Array:
	var load_error := RegEx.create_from_string("^Failed to load script \"(.*)\" with error")
	var out: Array = []
	for e in errors:
		var m := load_error.search(str(e["message"]))
		if m == null or m.get_string(1).begins_with(dir + "/") or out.any(func(o: Dictionary) -> bool: return o["file"] == m.get_string(1)):
			continue
		var entry := {"file": m.get_string(1), "message": str(e["message"]).get_slice("\n", 0)}
		for first in errors:
			if first["file"] == entry["file"] and str(first["message"]).begins_with("Parse Error: "):
				entry["line"] = first["line"]
				entry["message"] = str(first["message"]).left(TEXT_MAX)
				break
		out.append(entry)
	return out


## Script errors that no failure in the reply accounts for. GUT 9.4 lets a test pass that a script error stopped halfway,
## before its remaining asserts: that does not turn the verdict (the framework gave it), it is said.
static func _add_script_errors(out: Dictionary, errors: Array, failures: Array, dir: String, name: String, warnings: Array) -> void:
	var told := {}
	for pair in failures:
		told["%s:%d" % [pair[1].get("file", pair[0]["file"]), int(pair[1].get("line", 0))]] = true
	var found := {}
	var own: Array = []
	for e in errors:
		var message := str(e["message"])
		if e["kind"] != "SCRIPT ERROR" or message.begins_with("Parse Error: ") or message.begins_with("Compile Error: "):
			continue
		var at := _place(e, dir)
		if at.is_empty():
			own.append("%s (%s:%d)" % [message, e["file"], e["line"]])
			continue
		var key := "%s:%d" % [at["file"], at["line"]]
		if told.has(key):
			continue
		if not found.has(key):
			found[key] = {"file": at["file"], "line": at["line"], "message": message.left(TEXT_MAX)}
		else:
			found[key]["times"] = int(found[key].get("times", 1)) + 1
	_add(out, "script_errors", found.values().slice(0, SHOWN), found.size())
	if not own.is_empty():
		warnings.append("%d script error%s inside %s itself, which may not fit this Godot version. The first: %s" % [own.size(), "" if own.size() == 1 else "s", name, str(own[0]).left(TEXT_MAX)])


# ---------------------------------------------------------------- helpers

## The elements of a JUnit report in the order they come: [{tag, text, <attributes>}], [] when it is missing or cut short.
## Not XMLParser: GUT escapes nothing, so a "]]>" in the text of a failing assert ends the CDATA section too early for it.
static func _elements(xml: String) -> Array:
	var out: Array = []
	if not xml.contains("</testsuites>"):
		return out
	var tag := RegEx.create_from_string("<(testsuites|testsuite|testcase|failure|error|skipped)\\b([^>]*)>")
	var attribute := RegEx.create_from_string("([\\w:]+)=\"([^\"]*)\"")
	var end := RegEx.create_from_string("\\]\\]>\\s*</(?:failure|error|skipped)>")
	var pos := 0
	while true:
		var m := tag.search(xml, pos)
		if m == null:
			break
		pos = m.get_end()
		var e := {"tag": m.get_string(1), "text": ""}
		for a in attribute.search_all(m.get_string(2)):
			e[a.get_string(1)] = a.get_string(2)
		if e["tag"] in ["failure", "error", "skipped"]:
			var from := xml.find("<![CDATA[", pos)
			var to := end.search(xml, pos)
			if to != null and from >= 0 and xml.substr(pos, from - pos).strip_edges().is_empty():
				e["text"] = xml.substr(from + 9, to.get_start() - from - 9).strip_edges(false, true).trim_prefix("\n")
				pos = to.get_end()
		out.append(e)
	return out


## `suite` is a script, or a script and an inner class of it ("res://test/test_a.gd.TestInner", GUT's way to write it).
static func _record(suite: String, test: String, status: String) -> Dictionary:
	var m := RegEx.create_from_string("^(.*\\.gd)\\.(\\w+)$").search(suite)
	return {"file": m.get_string(1) if m != null else suite, "inner": m.get_string(2) if m != null else "", "test": test, "status": status, "said": []}


static func _label(t: Dictionary) -> String:
	return str(t["test"]) if str(t["inner"]).is_empty() else "%s.%s" % [t["inner"], t["test"]]


## A test and one thing it said, as the reply has it. `line` is where it went wrong; when nobody knows, `test_line` is where
## the test starts. `suite` is there when that place is not in the test script.
static func _entry(t: Dictionary, said: Dictionary, room: int = TEXT_MAX) -> Dictionary:
	var out := {"test": _label(t), "file": said.get("file", t["file"])}
	if str(t["test"]).is_empty():
		out.erase("test")  # between two tests, or before the first one
	if out["file"] != t["file"]:
		out["suite"] = t["file"]
	if int(said.get("line", 0)) > 0:
		out["line"] = said["line"]
	else:
		var at := _line_of(str(t["file"]), str(t["inner"]), str(t["test"]).get_slice(":", 0))  # "test_x:0 (1, 2)": a parameter set
		if at > 0:
			out["test_line"] = at
	var message := str(said.get("message", "")).strip_edges()
	if not message.is_empty():
		out["message"] = message if message.length() <= room else message.left(room) + " ... (%d characters)" % message.length()
	if said.has("stack"):
		out["stack"] = said["stack"].slice(0, 6)
	return out


## The line `func <test>(` stands on in a script (in its class `inner`, when given), 0 when it is not there.
static func _line_of(file: String, inner: String, test: String) -> int:
	if not FileAccess.file_exists(file):
		return 0
	var inside := inner.is_empty()
	var lines := FileAccess.get_file_as_string(file).split("\n")
	for i in lines.size():
		var line := lines[i].strip_edges()
		if not inside:
			inside = line.begins_with("class ") and line.get_slice(" ", 1).trim_suffix(":") == inner
		elif line.begins_with("func %s(" % test):
			return i + 1
	return 0


static func _add(out: Dictionary, key: String, shown: Array, all: int) -> void:
	if all > 0:
		out[key] = shown
	if all > shown.size():
		out[key + "_not_shown"] = all - shown.size()


## The end of what a run printed, for one that left no report. Without the framework's own frames and the engine's native
## backtrace, which has no names in it.
static func _tail(out: String, err: String, dir: String) -> String:
	var noise := RegEx.create_from_string("^\\[\\d+\\] |^[=-]+$|^\\s*$|\\(%s/" % dir)
	var kept: PackedStringArray = []
	for stream in [[out, 8], [err, 16]]:
		var lines := Array(str(stream[0]).split("\n")).filter(func(l: String) -> bool: return noise.search(l.trim_suffix("\r")) == null)
		kept.append_array(PackedStringArray(lines.slice(-int(stream[1]))))
	var text := "\n".join(kept)
	return text if text.length() <= TAIL_MAX else "..." + text.right(TAIL_MAX)
