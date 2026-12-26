@tool
extends RefCounted
class_name BeckettJobs

## Background jobs (D6). Long-running work — today a full project export — runs as a
## detached OS subprocess so the editor (and the MCP request loop) never freezes.
## Handlers stay synchronous (the zero-sidecar constraint): spawn returns immediately
## with a job_id and the agent polls job_status; pipes are drained lazily on each poll.
##
## On Godot 4.4+ the subprocess is spawned with OS.execute_with_pipe (non-blocking)
## so stdout/stderr are captured. Older engines fall back to OS.create_process —
## the job still runs and completion/exit code still report, just without output.
##
## IMPORTANT: the owner must call tick() every frame. A chatty subprocess fills the
## OS pipe buffer (~64KB) and then BLOCKS on write — draining only on status polls
## would deadlock it between polls (observed live with Godot's import progress spam).

const _OUTPUT_CAP := 65536  # keep at most this much tail per job


## v1.9 (B2): the ONE blocking-poll primitive every synchronous tool handler shares.
## The zero-sidecar constraint means a handler that must wait does so by blocking the
## editor thread in a bounded loop; before v1.9 each tool hand-rolled that loop (deadline
## arithmetic, pump, delay) with subtle drift between the copies. poll_until owns the
## shape: run `pump` (optional — e.g. the runtime bridge's poll_once, which must run
## because we hold the very main thread that would otherwise service it), then `tick`;
## a non-empty Dictionary from tick is the result and ends the wait, {} keeps polling.
## After `timeout_ms` it returns {"timeout": true} — which callers treat as failure
## (wait_for_node) or as completion (a fixed sampling window).
##
## What does NOT belong here: transport-internal pump loops (runtime_bridge.send_command's
## bounded byte-read, asset_lib's HTTPClient connect/request/body phases) — those are the
## channel itself, not a handler waiting on a condition; and build_csharp, which is a
## synchronous OS.execute with no loop at all.
static func poll_until(timeout_ms: int, interval_ms: int, tick: Callable, pump: Callable = Callable()) -> Dictionary:
	var t0 := Time.get_ticks_msec()
	var out: Dictionary = {}
	while out.is_empty():
		if pump.is_valid():
			pump.call()
		var r: Variant = tick.call()
		if r is Dictionary and not (r as Dictionary).is_empty():
			out = r
		elif Time.get_ticks_msec() - t0 >= timeout_ms:
			out = {"timeout": true}
		else:
			OS.delay_msec(maxi(1, interval_ms))
	return out


## poll_until for a game window that reports progress (1.17): when timeout_ms runs out while progress.call() (an int, such
## as the frames the window ran) rose during it, the wait gets another timeout_ms, up to max_ms in all. A window that runs
## one physics tick per engine frame takes as long as the game's frames do, so a wait worked out from the physics rate alone
## is short on a game that renders below that rate; a window that stopped moving still times out after timeout_ms.
static func poll_while_moving(timeout_ms: int, max_ms: int, interval_ms: int, tick: Callable, progress: Callable, pump: Callable = Callable()) -> Dictionary:
	var t0 := Time.get_ticks_msec()
	var seen := int(progress.call())
	var out := poll_until(timeout_ms, interval_ms, tick, pump)
	while out.has("timeout"):
		var now := int(progress.call())
		if now <= seen or Time.get_ticks_msec() - t0 + timeout_ms > max_ms:
			break
		seen = now
		out = poll_until(timeout_ms, interval_ms, tick, pump)
	return out

# id -> {id, kind, pid, started, meta, output:String, stdio:FileAccess?, stderr:FileAccess?,
#        done:bool, exit_code:int, began:int, ends:int, ended_by:String, held:Reader?}
var _jobs: Dictionary = {}
var _seq: int = 0


## Spawn `exe` with `arguments` as a background process. Returns {ok, job_id, pid}
## or {error}. `meta` is echoed back from status (e.g. preset/output_path).
## `limit_ms` ends the job after that long, whether or not anybody asks for it (0 = no limit).
## `hold` keeps both streams whole and apart for output_of, in place of the one mixed tail.
func spawn(kind: String, exe: String, arguments: Array, meta: Dictionary = {}, limit_ms: int = 0, hold: bool = false) -> Dictionary:
	_seq += 1
	var id := "%s-%d" % [kind, _seq]
	var args := PackedStringArray()
	for a in arguments:
		args.append(str(a))

	var job := {
		"id": id, "kind": kind, "pid": -1, "started": Time.get_datetime_string_from_system(),
		"meta": meta, "output": "", "stdio": null, "stderr": null,
		"done": false, "exit_code": -1,
		"began": Time.get_ticks_msec(), "ends": Time.get_ticks_msec() + limit_ms if limit_ms > 0 else 0, "ended_by": "",
		"held": null,
	}

	if reads_output():
		# Dynamic call keeps this script parse-safe on engines without the method.
		var d: Variant = OS.call("execute_with_pipe", exe, args, false)
		if typeof(d) == TYPE_DICTIONARY and d.has("pid"):
			job["pid"] = int(d["pid"])
			job["stdio"] = d.get("stdio")
			job["stderr"] = d.get("stderr")
	if int(job["pid"]) < 0:
		var pid := OS.create_process(exe, args)
		if pid < 0:
			return {"error": "failed to spawn %s subprocess" % kind}
		job["pid"] = pid
		job["output"] = "(output capture needs Godot 4.4+; falling back to exit code + artifacts)"
	if hold:
		job["held"] = Reader.new({"stdio": job["stdio"], "stderr": job["stderr"]} if job["stdio"] != null else {})

	_jobs[id] = job
	return {"ok": true, "job_id": id, "pid": int(job["pid"])}


## Poll one job: drains its pipes, refreshes running/exit state.
## Returns {found:false} for an unknown id.
func status(id: String) -> Dictionary:
	if not _jobs.has(id):
		return {"found": false, "error": "unknown job_id '%s'" % id, "jobs": list()}
	var job: Dictionary = _jobs[id]
	_refresh(job)
	var out := {
		"found": true,
		"job_id": id,
		"kind": job["kind"],
		"running": not bool(job["done"]),
		"started": job["started"],
		"meta": job["meta"],
		"output_tail": _clean(_tail(str(job["output"]), 4000)),
	}
	if bool(job["done"]):
		out["exit_code"] = int(job["exit_code"])
	if not str(job["ended_by"]).is_empty():
		out["ended_by"] = job["ended_by"]  # "cancel" or "timeout": it did not end by itself
	if job["held"] != null:
		out["bytes"] = job["held"].size()
		out["seconds"] = snappedf((job.get("ended", Time.get_ticks_msec()) - job["began"]) / 1000.0, 0.1)
	return out


## What a job started with `hold` has printed: {stdio, stderr}. While it runs, up to its last whole line.
func output_of(id: String) -> Dictionary:
	var out := {}
	for key in ["stdio", "stderr"]:
		var raw: PackedByteArray = _jobs[id]["held"].bytes(key)
		out[key] = _clean(raw.slice(0, raw.size() if bool(_jobs[id]["done"]) else raw.rfind(10) + 1).get_string_from_utf8()).replace("\r\n", "\n")
	return out


## Forget a job that is over and whose output has been read.
func drop(id: String) -> void:
	_jobs.erase(id)


## Kill a running job's process. Status stays queryable afterwards.
func cancel(id: String) -> Dictionary:
	if not _jobs.has(id):
		return {"found": false, "error": "unknown job_id '%s'" % id}
	var job: Dictionary = _jobs[id]
	_refresh(job)
	if bool(job["done"]):
		return {"found": true, "job_id": id, "cancelled": false, "note": "already finished"}
	return {"found": true, "job_id": id, "cancelled": _end(job, "cancel")}


## Per-frame upkeep: drain the pipes of every live job so the subprocess never
## stalls on a full pipe, and end one whose time is up. Cheap when nothing is running.
func tick() -> void:
	for id in _jobs:
		var job: Dictionary = _jobs[id]
		if bool(job["done"]):
			continue
		_refresh(job)
		if not bool(job["done"]) and int(job["ends"]) > 0 and Time.get_ticks_msec() >= int(job["ends"]):
			_end(job, "timeout")


## Compact summaries of every job this session (newest last).
func list() -> Array:
	var out: Array = []
	for id in _jobs:
		var job: Dictionary = _jobs[id]
		_refresh(job)
		out.append({
			"job_id": id, "kind": job["kind"], "running": not bool(job["done"]),
			"started": job["started"],
		})
	return out


# ---------------------------------------------------------------- internals

func _refresh(job: Dictionary) -> void:
	_drain(job)
	if bool(job["done"]):
		return
	var pid := int(job["pid"])
	if OS.is_process_running(pid):
		return
	job["done"] = true
	job["ended"] = Time.get_ticks_msec()
	_drain(job)  # final drain after exit
	job["exit_code"] = _exit_code(pid)


## Kill a job's process. Asked about once more, a killed process is an engine error on Linux and macOS, so that is that.
func _end(job: Dictionary, why: String) -> bool:
	if OS.kill(int(job["pid"])) != OK:
		return false
	job["ended_by"] = why
	job["done"] = true
	job["ended"] = Time.get_ticks_msec()
	_drain(job)
	return true


func _drain(job: Dictionary) -> void:
	if job["held"] != null:
		if bool(job["done"]):
			job["held"].finish()
		return
	for key in ["stdio", "stderr"]:
		var fa: FileAccess = job[key]
		if fa == null:
			continue
		while true:
			var chunk := fa.get_buffer(4096)
			if chunk.size() == 0:
				break
			job["output"] = _tail(str(job["output"]) + chunk.get_string_from_utf8(), _OUTPUT_CAP)


## The streams of a job started with `hold`, read on a thread of its own as they come. On Windows a debug Godot waits after
## every print until that has been read, so a reader that looked once per editor frame would hold it to a line per frame.
class Reader:
	extends RefCounted
	var _pipes: Dictionary
	var _held := {"stdio": PackedByteArray(), "stderr": PackedByteArray()}
	var _lock := Mutex.new()
	var _ended := false
	var _thread := Thread.new()

	func _init(pipes: Dictionary) -> void:
		_pipes = pipes
		_thread.start(_run)

	func _run() -> void:
		var heard := 0
		while true:
			_lock.lock()
			var last := _ended  # asked before reading: what the process said just before its end is still taken
			_lock.unlock()
			for key in _pipes:
				for i in 256 if last else 1:  # a child of the process can keep printing into its pipes for good
					var chunk: PackedByteArray = _pipes[key].get_buffer(4096)
					if chunk.is_empty():
						break
					heard = Time.get_ticks_usec()
					_lock.lock()
					_held[key] = hold(_held[key], chunk)
					_lock.unlock()
			if last:
				return
			if Time.get_ticks_usec() - heard > 2000:  # no sleep while it is talking: the next print is on its way
				OS.delay_msec(1)

	## The process is gone: take what is left. Never waits for the pipe, so this is quick.
	func finish() -> void:
		if not _thread.is_started():
			return
		_lock.lock()
		_ended = true
		_lock.unlock()
		_thread.wait_to_finish()

	func bytes(key: String) -> PackedByteArray:
		_lock.lock()
		var out: PackedByteArray = _held[key].duplicate()
		_lock.unlock()
		return out

	func size() -> int:
		_lock.lock()
		var n: int = _held["stdio"].size() + _held["stderr"].size()
		_lock.unlock()
		return n

	## `held` with `chunk` added. Past `most` bytes its middle goes, at line ends: what a run says first (why something did
	## not load) and last (where it stopped, its totals) is what gets read.
	static func hold(held: PackedByteArray, chunk: PackedByteArray, most: int = 4194304) -> PackedByteArray:
		held.append_array(chunk)
		if held.size() <= most:
			return held
		var quarter := int(most / 4.0)
		var tail := held.find(10, held.size() - quarter) + 1
		return held.slice(0, held.rfind(10, quarter) + 1) + held.slice(tail if tail > 0 else held.size() - quarter)


func _exit_code(pid: int) -> int:
	# OS.get_process_exit_code is 4.3+; report -1 (unknown) on older engines.
	if OS.has_method("get_process_exit_code"):
		return int(OS.call("get_process_exit_code", pid))
	return -1


## Can this engine read what a job prints? Below 4.4 a job runs, and only its exit code comes back.
static func reads_output() -> bool:
	# execute_with_pipe exists from 4.3 but its non-blocking flag arrived in 4.4.
	var v := Engine.get_version_info()
	return int(v.get("major", 4)) > 4 \
		or (int(v.get("major", 4)) == 4 and int(v.get("minor", 0)) >= 4)


static func _tail(s: String, n: int) -> String:
	return s if s.length() <= n else "…" + s.substr(s.length() - n)


## Strip ANSI escape sequences + raw control bytes from captured subprocess output.
## Godot's JSON.stringify leaves control chars (e.g. the ESC 0x1B in a colored export log)
## RAW inside JSON strings; a strict MCP client then rejects the whole response as malformed
## — surfacing as "session expired" on the next job_status. Drop ANSI colour codes and lone
## control bytes; keep tab / newline / carriage-return.
static func _clean(s: String) -> String:
	if s.is_empty():
		return s
	var ansi := RegEx.create_from_string("\\x1b\\[[0-9;?]*[ -/]*[@-~]")
	if ansi != null:
		s = ansi.sub(s, "", true)
	var ctrl := RegEx.create_from_string("[\\x00-\\x08\\x0b\\x0c\\x0e-\\x1f]")
	if ctrl != null:
		s = ctrl.sub(s, "", true)
	return s
