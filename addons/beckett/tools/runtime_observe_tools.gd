@tool
extends RefCounted
class_name BeckettRuntimeObserveTools

## The READ-ONLY half of the play-test loop (L4 See): observe the RUNNING game —
## screenshot, live scene tree, find nodes, read a runtime property, wait for a
## node, sample a property over frames, perf counters, and the runtime log stream.
## Everything here reaches the running game through the BeckettRuntimeBridge but
## only READS it — nothing injects input or mutates state.
##
## This is a CORE module: it ships in the free Lite edition, so Lite can SEE the
## running game (screenshot, live tree, runtime reads). DRIVING it (input, clicks,
## drag/scroll, runtime writes, assertions) is the Full-edition layer in
## runtime_tools.gd. Keeping observe here (core) and the drive TOOLS there (the
## trimmed sentinel) is what lets Lite see the game without shipping the tools
## that drive it. The game-side runtime (runtime/mcp_runtime.gd) is one file for
## both editions and does ship in Lite. Its drive commands stay out of reach
## because Lite's own tools never send them and core/runtime_bridge.gd refuses
## them (command_refusal), not because the code is absent.

var server  # mcp_server node (exposes .bridge)

const MCPJobsScript := preload("res://addons/beckett/core/jobs.gd")  # poll_until (B2)
const CapturesScript := preload("res://addons/beckett/core/captures.gd")  # deliver=link (v1.14)
const CallArgs := preload("res://addons/beckett/core/callargs.gd")  # flags arrive as text from lenient clients
const PathGuard := preload("res://addons/beckett/core/path_guard.gd")  # save_to: no write through a link that leaves the project
const Journal := preload("res://addons/beckett/core/change_journal.gd")  # what op=undo can take back
const GameState := preload("res://addons/beckett/runtime/game_state.gd")  # state_fields: the caps a game's state answer is held to again
const CaptureSource := preload("res://addons/beckett/runtime/capture_source.gd")  # the sizing math both capture targets share (1.17)
const RuntimeBridge := preload("res://addons/beckett/core/runtime_bridge.gd")  # with_kind: what a command with no answer may still do (1.17)

## Long-edge cap applied to a screenshot call that asked for no framing of its own (1.13).
## A bare capture of a 1440p game moved 5.5 MB of base64 for a picture the model reads just
## as well at 1280 px; any explicit sizing argument opts out (see _screenshot).
const DEFAULT_MAX_DIM := 1280


func _register(registry) -> void:
	registry.register({
		"name": "screenshot",
		"description": "Capture an image the agent can see. target=game (default) captures the RUNNING game; target=editor the editor's 2D or 3D view (PNG only). A bare call caps the long edge at max_dim=1280: pass scale, region, max_dim=0, format or save_to to opt out. annotate=ui draws numbered Set-of-Mark boxes and returns the legend. For pure functional state ui_snapshot is cheaper. Token dials, game pixels, delivery: help(tool=\"screenshot\").",
		"help": "Token-cost dials:\n  scale=0.5        quarters the pixels\n  max_dim=N        caps the LONG EDGE in px. A call passing NO framing argument defaults to max_dim=1280, because a bare 1440p capture was measured at 5,583,634 bytes of result body for a picture the model reads just as well smaller. Opt out with scale, region, max_dim=0, format or save_to: any of those means you already decided what you wanted back.\n  format=jpeg|webp with quality (default 0.8) compresses far below PNG on a game frame\n  region=[x, y, w, h]  crops, clamped to the frame\n\nGame pixels (viewport=, 1.17):\n  A pixel-art game draws its world into a SubViewport at game resolution and shows it enlarged through a stretch SubViewportContainer, so a window capture repeats each game pixel N x N times. viewport=<that SubViewport, or the container that shows it> captures the SubViewport's own frame: 288x162 game pixels cost about a quarter of the image tokens of their 1152x648 window. It leaves out whatever the window draws outside the SubViewport (a HUD on a CanvasLayer, a popup). No viewport, or viewport=window, is the window as always; a window capture of such a layout names the viewport= to pass, once per game run.\n  A frame with a short side under 200 px is enlarged in whole nearest steps (each game pixel a k x k block, at most 8x, the long edge within max_dim or else 1280) until it reaches 200: 288x162 comes back as 576x324. scale (which only shrinks) or save_to opts out, and save_to writes the native game pixels.\n  region counts game pixels, so a small region is a zoom; annotate=ui marks the controls inside the SubViewport.\n  The line gives the mapping in GUI px, the space ui_snapshot's rects are in and the Full edition's simulate_input, drag and scroll position= take: \"1 px here = 2 GUI px from (X, Y)\" puts picture pixel (x, y) at (X + 2x, Y + 2y) there, and from is left out when it is (0, 0). It says when the frame may be old (its container is hidden, or its update mode is Disabled or Once), when an HDR frame was converted to 8 bits, and where the OS cursor is when it is over the picture, since no capture draws it.\n  compare_screenshots (Full) takes viewport= too: capture its baseline the same way.\n  PNG suits game pixels: an enlarged frame compresses well, and JPEG blurs every edge.\n\ntarget=editor captures the 2D view when the editor shows it, else the 3D view on screen (the first one shown in a split layout): the editor camera with its gizmos, as the editor last drew it. The Script, AssetLib and Game screens have nothing to capture: ask the user to switch the editor to 2D or 3D, or use target=game. scale, max_dim (1280 on a bare call), region, deliver and save_to apply there; viewport, annotate and format do not.\n\nannotate=ui draws numbered Set-of-Mark boxes over every visible interactive control AND returns the legend as structured {marks:[{i, path, rect, text?}]}. One glance answers both \"does it look right\" and \"what can I click where\"; follow up with click_control path=<the legend path> (Full). The 1280 cap is folded into the same factor that draws the boxes, so an annotated capture stays pixel-accurate at any size.\n\ndeliver (1.14) chooses the CHANNEL, not the framing:\n  inline (default)  the image rides in the result, as it always has\n  link              the frame is parked in the capture store and you get a capture:// resource_link plus the absolute path, with no base64 in the transcript at all\n  both              link and image\nA client older than MCP 2025-06-18 cannot read a resource_link, so deliver=link degrades to both rather than returning a picture nobody can see.\n\nsave_to also writes the frame to a path of your choosing (res://, user:// or absolute) so later captures can be diffed against it (compare_screenshots, Full). That is how a baseline is minted, which is why it opts out of the size cap.",
		"readonly": true,
		# Bootstrap set (tool_registry.gd) and the heaviest member of it (~1.6 KB, most of it the
		# argument list): it is the half of run-and-see that no other tool can stand in for, and the
		# product's headline. L4, so it only rides when the dial is at See or above.
		"always_load": true,
		"input_schema": {"type": "object", "properties": {
			"target": {"type": "string", "description": "game | editor"},
			"region": {"type": "array", "description": "[x,y,w,h] pixel crop"},
			"scale": {"type": "number", "description": "0.05..1.0 downscale before encode (default 1.0)"},
			"max_dim": {"type": "integer", "description": "long-edge cap in px (default 1280 on a bare call; 0 = no cap)"},
			"format": {"type": "string", "description": "png (default) | jpeg | webp (game target)"},
			"quality": {"type": "number", "description": "jpeg/webp quality 0.1..1.0 (default 0.8)"},
			"annotate": {"type": "string", "description": "ui = numbered marks on interactive controls + their legend (game target)"},
			"max_marks": {"type": "integer", "description": "cap on annotate marks (default 40)"},
			"save_to": {"type": "string", "description": "also write the frame here (res://, user:// or absolute): a diff baseline"},
			"deliver": {"type": "string", "description": "inline (default) | link (a capture:// resource_link, no base64) | both"},
			"viewport": {"type": "string", "description": "SubViewport (or its container) path: its own game pixels, not the window"},
		}},
		"handler": Callable(self, "_screenshot"),
	})
	registry.register({
		"name": "get_remote_tree",
		"description": "Dump the live scene tree of the RUNNING game (runtime counterpart of get_scene_tree). SCOPE IT to stay under token limits — a full game tree blows the budget. path=subtree root (name, relative, or absolute /root/...); depth=levels (-1=all); max_nodes (default 250); max_children per node (default 50); collapse=true groups runs of identical leaf siblings (e.g. '8x CPUParticles2D'); state=true adds game-owned state (help(tool=\"get_remote_tree\")). Returns {tree, node_count, truncated?}.",
		"help": "state=true (1.16) returns the game-owned state beside the tree: {state: {<node path>: {...}}, state_nodes: N}.\n\nThe convention: a node that knows what its game means by \"state\" says so. Put it in the group \"beckett_state\" and give its script\n  func _beckett_state() -> Dictionary:\n      return {\"hp\": hp, \"inventory\": items, \"phase\": \"boss\"}\nThe same convention under the other name some tools use works unchanged: the group \"mcp_state\" with _mcp_state() (leftos/godot-mcp and wgt19861219/godot-mcp-enhanced). A node that has both is read through _beckett_state. Beckett calls the method on every read (and, in Full, a playtest state step on every poll), so keep it a plain read of live fields with no side effects.\n\nWhat comes back: every such node of the WHOLE game, autoloads included (not only the subtree path= scopes the tree to), keyed by its path: relative to the scene root, or /root/... for an autoload. Values are plain JSON: numbers, strings, bools, lists and dictionaries; a Vector2, a Color or a node comes back as its text. The reply is capped (40 nodes, 6,000 characters per node, 12,000 in all, 64 entries per list or dictionary, depth 6, 120 characters per string) and says when it cut: state_truncated:true plus state_truncated_nodes, the nodes that lost something. A node that is in the group but cannot answer (no method, or the method did not return a Dictionary) is listed in state_errors with the reason, so a missing key never looks like a game that has no state. With no such node at all, state is {} and state_hint says how to add one.\n\ndepth=0 with state=true is the cheap way to read just the state.\n\nTo ASSERT on it, the Full edition's playtest tool has a state step (the playtest skill has its grammar).",
		"readonly": true,
		"input_schema": {"type": "object", "properties": {
			"path": {"type": "string"},
			"depth": {"type": "integer"},
			"max_nodes": {"type": "integer"},
			"max_children": {"type": "integer"},
			"collapse": {"type": "boolean"},
			"state": {"type": "boolean"},
		}},
		"handler": Callable(self, "_get_remote_tree"),
	})
	registry.register({
		"name": "ui_snapshot",
		"description": "One-call UI snapshot of the RUNNING game: every visible Control as structured data (path, class, text, rect, and the semantic state pixels cannot tell you: disabled, focused, checked, value, selected, editable, tooltip) plus per-control honesty flags. For FUNCTIONAL UI checks this replaces a screenshot plus a read per control; keep screenshot for visual/render bugs. Every field, and the free since_hash re-read: help(tool=\"ui_snapshot\").",
		"help": "Per control: path, class (plus a custom class_name when it has one), text, rect [x, y, w, h] as ints in the root viewport's GUI space, and the semantic state a picture cannot carry:\n  disabled, focused, checked (toggles), value + range (sliders / spin / progress), selected (+ selected_text / tabs / item_count), editable / placeholder / secret (text fields), tooltip, mouse_ignore.\n\nrect is where the control is drawn, in the space the Full edition's clicks, drag and scroll take: CanvasLayer transforms, a Camera2D, SubViewportContainer stretch and embedded windows are applied (1.17). A control that a click from the screen cannot reach the same way (inside a SubViewport no container shows, or in a native window) carries space=<that viewport's path>, and its rect is in that viewport's own pixels. windows[].rect is a window's position and size in the root's GUI space; a native window (native=true) gives its screen position instead.\n\nInteractive controls also carry honesty flags:\n  clipped        scrolled out of view\n  occluded_by    another control would swallow the click (popup, modal, overlay)\n\nTop level: the focus owner, open popup / dialog windows (exclusive = modal), the viewport size, and a stable content 'hash'.\n\nThe hash is the cheap re-read: pass it back as since_hash and an UNCHANGED UI returns {unchanged:true} instead of the payload. Polling a menu costs almost nothing that way.\n\nScope: walks the whole SceneTree root, so autoload HUD layers and popups are included. Narrow with path=, slim with interactive_only=true, cap with max_nodes.",
		"readonly": true,
		"input_schema": {"type": "object", "properties": {
			"path": {"type": "string", "description": "subtree root to scope the walk (name, relative, or /root/...)"},
			"interactive_only": {"type": "boolean", "description": "only buttons/sliders/fields/lists/tabs + focusables (default false = all visible controls)"},
			"occlusion": {"type": "boolean", "description": "compute occluded_by for interactive controls (default true; one hit-test walk per interactive control)"},
			"max_nodes": {"type": "integer", "description": "cap on emitted controls (default 150)"},
			"since_hash": {"type": "string", "description": "hash from a previous call — unchanged UI returns {unchanged:true} instead of the payload"},
		}},
		"handler": Callable(self, "_ui_snapshot"),
	})
	registry.register({
		"name": "find_nodes",
		"description": "Find LIVE nodes in the RUNNING game by type and/or name; returns their paths to feed into runtime_get_property (in Full also runtime_call and runtime_set_property). 'class' matches native classes AND custom class_name scripts (is_class alone misses custom nodes, which read as @Node@NN). name=substring on the node name. path=scope root (default scene root). recursive=true. max=cap (default 100).",
		"readonly": true,
		"input_schema": {"type": "object", "properties": {
			"class": {"type": "string"}, "name": {"type": "string"},
			"path": {"type": "string"}, "recursive": {"type": "boolean"},
			"max": {"type": "integer"},
		}},
		"handler": Callable(self, "_find_nodes"),
	})
	registry.register({
		"name": "runtime_get_property",
		"description": "Read a property of a node in the RUNNING game. Address by path (node path/name) OR a live selector: class (native or custom class_name) / name / text [+ nth, default 0]. The selector resolves fresh each call — no need to re-fetch volatile @Node@NN paths. Returns the value plus the 'resolved' path that matched.",
		"readonly": true,
		"input_schema": {"type": "object", "properties": {
			"path": {"type": "string"}, "property": {"type": "string"},
			"class": {"type": "string"}, "name": {"type": "string"},
			"text": {"type": "string"}, "nth": {"type": "integer"}, "under": {"type": "string"},
		}, "required": ["property"]},
		"handler": Callable(self, "_runtime_get"),
	})
	registry.register({
		"name": "wait_for_node",
		"description": "Block until a node appears in the RUNNING game (by path/name) or timeout. Use after play_scene to sync before you read the game (or, in Full, drive it).",
		"readonly": true,
		"input_schema": {"type": "object", "properties": {
			"path": {"type": "string"}, "timeout_ms": {"type": "integer"},
		}, "required": ["path"]},
		"handler": Callable(self, "_wait_for_node"),
	})
	registry.register({
		"name": "monitor_properties",
		"description": "Sample a node's property in the running game over several frames (detect movement/changes). Returns the sample series.",
		"readonly": true,
		"input_schema": {"type": "object", "properties": {
			"path": {"type": "string"}, "property": {"type": "string"},
			"samples": {"type": "integer"}, "interval_ms": {"type": "integer"},
		}, "required": ["path", "property"]},
		"handler": Callable(self, "_monitor_properties"),
	})
	registry.register({
		"name": "get_performance_monitors",
		"description": "Profiling: read Performance monitors (fps, frame time, memory, object/node counts, draw calls, video mem, physics) — measured engine counters, never estimates. target=game (default with a play session) | editor. duration_s>0 samples over time and returns per-monitor {min, avg, p95, max}. Sampling rules and why an editor-target window is refused: help(tool=\"get_performance_monitors\").",
		# Two success shapes — a snapshot returns `monitors`, an over-time window returns
		# `stats` — so `target` is the only key on both, and it is also what tells the
		# client which of the two it got.
		"output_schema": {"type": "object", "properties": {
			"target": {"type": "string"}, "monitors": {"type": "object"},
			"stats": {"type": "object"}, "samples": {"type": "integer"},
			"window_ms": {"type": "integer"}, "interval_ms": {"type": "integer"},
			"series": {"type": "array"},
		}, "required": ["target"]},
		"help": "target=game is the default whenever a play session is connected; target=editor reads the editor process instead.\n\nWhat the time monitors hold (Godot's own, passed on as they are): process_time and physics_process_time are TIME_PROCESS and TIME_PHYSICS_PROCESS, in seconds. Godot sets them once a second, to the slowest frame of the second before (the scene's process pass plus rendering) and to its slowest physics tick, so neither is the time of one frame, and both read 0 in the game's first second. Navigation's per-frame step counts in process_time on Godot 4.6 and later, and in physics_process_time on 4.4 and older. fps is TIME_FPS: the frames drawn in the last whole second, also set once a second. For the time of every frame, a playtest run (Full) times each frame of its replay window (frame_ms_*).\n\nduration_s > 0 (game only, max 30) SAMPLES OVER TIME: it polls every interval_ms (default 100, minimum 30) while the game keeps running, then returns per-monitor stats {min, avg, p95, max}. process_time.max is then the slowest frame of the seconds the window spans, the second before it included; the memory, object and draw-call figures are read at each poll.\n\nseries=true also returns the raw per-sample series. It is token-heavy, so ask for it only when you need the shape of the curve, not its bounds.\n\nEditor-target sampling is refused honestly rather than faked: a tool call blocks the editor's own loop, so an over-time editor read would measure nothing but a stalled editor.",
		"readonly": true,
		"input_schema": {"type": "object", "properties": {
			"target": {"type": "string", "description": "game | editor | auto"},
			"duration_s": {"type": "number", "description": "sampling window in seconds (0 = single snapshot; max 30; game target only)"},
			"interval_ms": {"type": "integer", "description": "sampling interval (default 100, min 30)"},
			"series": {"type": "boolean", "description": "include the raw per-sample series, capped at 300 samples (default false)"},
		}},
		"handler": Callable(self, "_get_perf"),
	})
	registry.register({
		"name": "game_logs",
		"description": "Read the RUNNING game's captured output off the runtime channel (real-time, no file logging): runtime SCRIPT errors WITH stack traces, push_error/push_warning, and print(). This is the play->see-error->fix signal — the blind spot logs_read (file-based) can't reliably cover. level=error (default: errors+script+shader) | warning (adds warnings) | all (adds print/stderr). limit=newest N (default 100), filter=substring, clear=true empties the buffer after reading.",
		"readonly": true,
		"input_schema": {"type": "object", "properties": {
			"level": {"type": "string", "description": "error | warning | all"},
			"limit": {"type": "integer"}, "filter": {"type": "string"},
			"clear": {"type": "boolean"},
		}},
		"handler": Callable(self, "_game_logs"),
	})
	registry.register({
		"name": "render_probe",
		"description": "Ask WHY a 3D node is or is not on screen, as data instead of pixels — the \"node exists, visible is true, log is clean, and I still see nothing\" case. Returns a 'warnings' list naming the stage that broke, or a verdict that the geometry does reach the camera. USE THIS BEFORE tuning lighting, fog, exposure or palette on anything you cannot clearly see. The stages it checks: help(tool=\"render_probe\").",
		"help": "Stages checked, in the order the renderer would fail them:\n  * the visibility chain (the node and every ancestor);\n  * the world AABB;\n  * the frustum test;\n  * distance vs the far plane and vs the node's visibility range;\n  * layers vs the camera's cull_mask;\n  * per-surface material and cull mode;\n  * the triangle winding the camera actually sees.\n\nThat last one earns its place: facing_camera=0 with back-face culling on means a REVERSED index buffer. Godot treats CLOCKWISE winding as the FRONT face, and a mesh exported the other way is invisible from the side you are looking at while being perfectly present in the tree.\n\nWhy it comes first in a debugging session: an invisible mesh and an under-lit mesh look identical in a screenshot, and \"tune the lighting\" is the expensive wrong answer. Probe first, then light.",
		"readonly": true,
		"input_schema": {"type": "object", "properties": {
			"path": {"type": "string", "description": "node path or name in the running game"},
			"class": {"type": "string"}, "name": {"type": "string"},
			"nth": {"type": "integer"}, "under": {"type": "string"},
		}},
		"handler": Callable(self, "_render_probe"),
	})
	registry.register({
		"name": "set_debug_draw",
		"description": "Switch the RUNNING game's viewport debug draw mode, then screenshot to see one render stage in isolation. unshaded = albedo only (clears lighting/fog/exposure as suspects in one shot). wireframe = is the geometry even there (culled or degenerate meshes show as nothing). overdraw = transparency cost. normal_buffer = flipped or NaN normals. lighting = light contribution only. normal = back to the real image. Reach for this FIRST when the picture is wrong; render_probe then answers the same question in numbers.",
		"input_schema": {"type": "object", "properties": {
			"mode": {"type": "string", "description": "normal | unshaded | lighting | overdraw | wireframe | normal_buffer"},
		}, "required": ["mode"]},
		"handler": Callable(self, "_set_debug_draw"),
	})


# ---------------------------------------------------------------- runtime-channel (read)

func _screenshot(args: Dictionary) -> Dictionary:
	var target := str(args.get("target", "game"))
	if target == "editor":
		return _editor_screenshot(args)
	var cmd := {"cmd": "screenshot"}
	for k in ["region", "scale", "format", "quality", "annotate", "max_marks", "max_dim"]:
		if args.has(k):
			cmd[k] = args[k]
	# Cap the DEFAULT capture only. Any argument that frames or sizes the frame means the
	# caller already decided what they want back: scale/region/max_dim are explicit sizing,
	# format is a deliberate quality call, and save_to is how a baseline gets minted, which
	# must be native. annotate is deliberately NOT in that list: the cap rides in `scale`
	# runtime-side, so the marks and their legend stay correct at any factor.
	if not (args.has("scale") or args.has("region") or args.has("max_dim") \
			or args.has("format") or args.has("save_to")):
		cmd["max_dim"] = DEFAULT_MAX_DIM
	# viewport= (1.17) reads one SubViewport's own game pixels. Without it the game sends the window, exactly as before,
	# and is asked to name a pixel-art layout it sees there (once per game run). Game pixels are enlarged to a readable
	# size unless the caller sized the picture itself (scale) or wants the native frame (save_to, a diff baseline).
	var vsel := viewport_arg(args)
	if vsel.is_empty():
		cmd["hint"] = true
	else:
		cmd["viewport"] = vsel
		if not (args.has("scale") or args.has("save_to")):
			cmd["fit"] = true
	# Big frames + jpeg/webp encode + the annotate walk can push a cold heavy scene
	# past the 4 s default — same reasoning as ui_snapshot's longer deadline.
	var r: Dictionary = _read(cmd, 10000)
	if not bool(r.get("ok", false)):
		return {"error": str(r.get("error", "screenshot failed"))}
	if not vsel.is_empty() and not r.has("src"):
		# A game started before this Beckett ignores the argument and sends the window: never pass that off as game pixels.
		return {"error": PREDATES_VIEWPORT % vsel.left(200)}
	var desc := "game screenshot %dx%d (%s)" % [int(r.get("w", 0)), int(r.get("h", 0)), str(r.get("mime", "image/png"))]
	if int(r.get("w", 0)) != int(r.get("full_w", r.get("w", 0))) or int(r.get("h", 0)) != int(r.get("full_h", r.get("h", 0))):
		desc += " (from %dx%d)" % [int(r.get("full_w", 0)), int(r.get("full_h", 0))]
	if r.has("src"):
		desc = pixels_line(r)
	if r.has("note"):
		desc += " — " + str(r.get("note", ""))
	desc += hint_line(r)
	var b64 := str(r.get("data", r.get("png", "")))
	var out := {"image_base64": b64, "image_mime": str(r.get("mime", "image/png"))}
	# Hold the bytes in a LOCAL across delivery. deliver=link erases image_base64 from `out`,
	# and reading an erased key is a hard GDScript error that aborts the whole handler — so
	# save_to + deliver=link wrote no file, returned no picture and no link, and still came
	# back isError:false. The editor path below has always saved from its own local; so does
	# this one now. Anything that needs the frame after _apply_delivery reads b64, not `out`.
	desc = _apply_delivery(args, out, desc)
	if args.has("save_to"):
		# The bytes are already here — saving them server-side costs nothing and removes the
		# only reason an agent ever had to edit the GAME (adding a capture() helper to the
		# deliverable) just to look at it. It also gives compare_screenshots (Full) a baseline.
		var saved := _save_capture(b64, str(args["save_to"]))
		if saved.is_empty():
			desc += " → saved %s" % str(args["save_to"])
		else:
			desc += " (save failed: %s)" % saved
	out["text"] = desc
	if r.has("marks"):
		# Legend rides as structuredContent, beside the plain line. Before v1.13.0 the
		# serializer's if/elif made these exclusive, so annotated captures had to bury
		# the readable line inside the json to keep both - and the line is not repeated
		# in here now that it does not have to be.
		out["json"] = {"marks": r.get("marks", [])}
	return out


## The text of a viewport= argument as a SubViewport path, or "" for the window (absent, empty, null or "window").
static func viewport_arg(args: Dictionary) -> String:
	var v: Variant = args.get("viewport", "")
	if v == null:
		return ""
	var s := str(v).strip_edges()
	return "" if s.to_lower() == "window" else s


## The error for viewport= answered by a game whose runtime predates it (it sent the window instead).
const PREDATES_VIEWPORT := "viewport=%s: the running game started before this Beckett, so it sent the window, not game pixels. Restart it (stop_scene, then play_scene) and capture again"


## The line under a capture of a SubViewport's game pixels, worded from the runtime's facts: which SubViewport and its
## size, the region cut and the enlargement, the picture's size and type, how many GUI px one picture pixel stands for
## (and from where, when the picture's corner is not the root's (0, 0)), then the notes that apply. GUI px are the root
## viewport's GUI space, the one simulate_input, drag, scroll position= and get_control_rect's gui_center use.
static func pixels_line(r: Dictionary) -> String:
	var line := "game pixels of %s (%dx%d)" % [one_line(r.get("src", "")), int(r.get("full_w", 0)), int(r.get("full_h", 0))]
	var rg: Variant = r.get("region")
	if rg is Array and (rg as Array).size() == 4:
		line += " region [%d, %d, %d, %d]" % [int(rg[0]), int(rg[1]), int(rg[2]), int(rg[3])]
	if int(r.get("k", 1)) > 1:
		line += " at %dx" % int(r.get("k", 1))
	line += ": %dx%d (%s)" % [int(r.get("w", 0)), int(r.get("h", 0)), one_line(r.get("mime", "image/png"))]
	if r.get("px") is float or r.get("px") is int:
		line += "; 1 px here = %s GUI px" % _num(float(r["px"]))
		var at: Variant = r.get("px_from")
		if at is Array and (at as Array).size() == 2:
			line += " from (%d, %d)" % [int(at[0]), int(at[1])]
	if r.has("stale"):
		line += "; may be an old frame (%s)" % one_line(r.get("stale", ""))
	if bool(r.get("hdr", false)):
		line += "; HDR frame converted to 8 bits"
	var cur: Variant = r.get("cursor")
	if cur is Array and (cur as Array).size() == 2:
		line += "; OS cursor at (%d, %d) here, not drawn" % [int(cur[0]), int(cur[1])]
	return line


## The once-per-game-run line a window capture gets when the game reports a pixel-art layout: the viewport= that
## reads its game pixels, the size they come back at, and about what share of this picture's image tokens they cost.
## "" when there is no report, or when the game pixels would not cost at most half (CaptureSource.hint_share, the
## same test the game passes before it spends its once-per-run hint, so a hint it sends is a hint shown).
static func hint_line(r: Dictionary) -> String:
	var hint: Variant = r.get("pixel_hint")
	if not (hint is Dictionary):
		return ""
	var hw := int((hint as Dictionary).get("w", 0))
	var hh := int((hint as Dictionary).get("h", 0))
	var share := CaptureSource.hint_share(int(r.get("w", 0)), int(r.get("h", 0)), hw, hh)
	if share < 2:
		return ""
	var k := CaptureSource.pixel_upscale(hw, hh, DEFAULT_MAX_DIM)
	var size := "%dx%d" % [hw, hh]
	if k > 1:
		size += " as %dx%d" % [hw * k, hh * k]
	return "; game pixels: viewport=%s (%s, about 1/%d the image tokens; leaves out anything drawn outside it)" % [one_line((hint as Dictionary).get("path", "")), size, share]


## A value from the game's reply, as text fit for a line: one line, at most 200 characters.
static func one_line(v: Variant) -> String:
	return str(v).replace("\n", " ").replace("\r", " ").left(200)


## A factor as short text: 2 for 2.0, 0.5, 4.01.
static func _num(v: float) -> String:
	var t := "%.2f" % snappedf(v, 0.01)
	while t.contains(".") and (t.ends_with("0") or t.ends_with(".")):
		t = t.left(t.length() - 1)
	return t


## Names the editor's main screens get in the target=editor error.
const _SCREEN_NAMES := {"CanvasItemEditor": "2D", "Node3DEditor": "3D", "ScriptEditor": "Script", "EditorAssetLibrary": "AssetLib", "GameView": "Game"}


## Which editor view target=editor captures: {kind: "2D"} when the 2D view is on screen, else {kind: "3D", index, of}
## for the first 3D view shown (of = how many a split layout shows), else {error} naming the screen that is up (its
## class, `screen`). Pure, so the unit suite pins every branch. The tool never switches the screen itself: that is the
## user's editor, and a view switched to has not drawn yet.
static func editor_view_pick(shown_2d: bool, shown_3d: Array, screen: String) -> Dictionary:
	if shown_2d:
		return {"kind": "2D"}
	var first := -1
	var count := 0
	for i in shown_3d.size():
		if bool(shown_3d[i]):
			count += 1
			if first < 0:
				first = i
	if first >= 0:
		return {"kind": "3D", "index": first, "of": count}
	var name := str(_SCREEN_NAMES.get(screen, screen))
	if name.is_empty():
		name = "current"
	return {"error": "target=editor: the editor shows its %s screen, which has no 2D or 3D view to capture. Ask the user to switch the editor to 2D or 3D, or use target=game for the running game" % name}


## The class of the editor's main screen on show (CanvasItemEditor, Node3DEditor, ScriptEditor ...), "" when unreadable.
static func main_screen_class() -> String:
	if not Engine.is_editor_hint():
		return ""  # no editor (the unit suite): there is no main screen to read
	var holder: Control = EditorInterface.get_editor_main_screen()
	if holder == null:
		return ""
	var shown: Control = null
	if holder.visible:
		for c in holder.get_children():
			if c is Control and (c as Control).visible:
				shown = c
				break
	else:
		# From Godot 4.8 on each main screen is a dock in one tab container, and this holder is left behind hidden.
		for tabs in EditorInterface.get_base_control().find_children("*", "EditorMainScreen", true, false):
			if tabs is TabContainer:
				shown = (tabs as TabContainer).get_current_tab_control()
	if shown == null:
		return ""
	if not _SCREEN_NAMES.has(shown.get_class()):
		# Script (up to 4.7) and Game sit in a WindowWrapper (what lets them float): name the editor inside it.
		for cls in _SCREEN_NAMES:
			if not shown.find_children("*", cls, true, false).is_empty():
				return cls
	return shown.get_class()


## The long-edge cap of a target=editor capture: max_dim as given, else DEFAULT_MAX_DIM unless scale, region or save_to
## opts out, as on the game target. format is no opt-out here: an editor capture is always PNG, so a format=jpeg call
## (one asking for a smaller payload) keeps the cap, and the line names format as ignored.
static func editor_max_dim(args: Dictionary) -> int:
	if args.has("scale") or args.has("region") or args.has("max_dim") or args.has("save_to"):
		return int(args.get("max_dim", 0))
	return DEFAULT_MAX_DIM


## True when an editor view's container is on screen: a hidden main screen hides it, and the editor stops drawing it.
static func _on_screen(vp: Viewport) -> bool:
	var p := vp.get_parent()
	return p is Control and (p as Control).is_visible_in_tree()


## target=editor: the 2D view when the editor shows it, else the 3D view on screen (get_editor_viewport_3d, called by
## name so the script parses on a build without it). Before 1.17 it read the 2D view alone, which the editor stops
## drawing while another screen is up, so the 3D screen came back as a blank 2x2 frame. Sized like a game capture:
## the 1280 cap on a bare call, scale and max_dim.
func _editor_screenshot(args: Dictionary) -> Dictionary:
	var vp2: Viewport = EditorInterface.get_editor_viewport_2d()
	var views_3d: Array = []
	var shown_3d: Array = []
	if EditorInterface.has_method("get_editor_viewport_3d"):
		for i in 4:
			var v: Variant = EditorInterface.call("get_editor_viewport_3d", i)
			views_3d.append(v)
			shown_3d.append(v is Viewport and _on_screen(v as Viewport))
	var pick := editor_view_pick(vp2 != null and _on_screen(vp2), shown_3d, main_screen_class())
	if pick.has("error"):
		return {"error": str(pick["error"])}
	var vp: Viewport = vp2
	if str(pick["kind"]) == "3D":
		vp = views_3d[int(pick["index"])]
	var img: Image = null
	if vp != null and vp.get_texture() != null:
		img = vp.get_texture().get_image()
	if img == null:
		return {"error": "could not read editor viewport (headless / no RHI?)"}
	var full := Vector2i(img.get_width(), img.get_height())
	var rg = args.get("region", null)
	if rg is Array and rg.size() >= 4:
		var x := clampi(int(rg[0]), 0, img.get_width() - 1)
		var y := clampi(int(rg[1]), 0, img.get_height() - 1)
		var w := clampi(int(rg[2]), 1, img.get_width() - x)
		var h := clampi(int(rg[3]), 1, img.get_height() - y)
		img = img.get_region(Rect2i(x, y, w, h))
	# The game target's sizing: an editor view on a HiDPI screen is as large as any game frame.
	var s := CaptureSource.capped_scale(float(args.get("scale", 1.0)), img.get_width(), img.get_height(), editor_max_dim(args))
	if s < 1.0:
		img.resize(maxi(1, roundi(img.get_width() * s)), maxi(1, roundi(img.get_height() * s)), Image.INTERPOLATE_BILINEAR)
	var b64 := Marshalls.raw_to_base64(img.save_png_to_buffer())
	var desc := "editor %s view %dx%d" % [str(pick["kind"]), img.get_width(), img.get_height()]
	if img.get_width() != full.x or img.get_height() != full.y:
		desc += " (from %dx%d)" % [full.x, full.y]
	if int(pick.get("of", 1)) > 1:
		desc += " (view %d of %d shown)" % [int(pick["index"]) + 1, int(pick["of"])]
	var ignored: Array = []
	for a in ["viewport", "annotate"]:
		if args.has(a):
			ignored.append(a)
	if args.has("format") and str(args["format"]).to_lower() != "png":
		ignored.append("format")
	if not ignored.is_empty():
		desc += "; ignored for target=editor: %s" % ", ".join(PackedStringArray(ignored))
	var out := {"image_png_base64": b64}
	# The editor path takes `deliver` too. It shipped in 1.14.0 wired only into the game
	# path, so target=editor silently ignored the argument — the exact dishonesty class
	# v1.10.2 was spent removing. An editor capture is always PNG.
	desc = _apply_delivery(args, out, desc, "image/png")
	if args.has("save_to"):
		var saved := _save_capture(b64, str(args["save_to"]))
		desc += (" → saved %s" % str(args["save_to"])) if saved.is_empty() else (" (save failed: %s)" % saved)
	out["text"] = desc
	return out


## v1.14 delivery: choose the CHANNEL the picture rides on. Mutates `out` in place and
## returns the (possibly extended) text line.
##
## deliver=link parks the frame in the capture store and drops the inline base64 entirely —
## that is the whole saving, ~1.6 MB of result body for a default 1280 px capture. The text
## block still carries the absolute path, so a client that ignores resource_link can open the
## file with its own read tool and nothing is lost.
##
## Degradation: resource_link is a 2025-06-18 content type. A peer that negotiated
## 2025-03-26 would get the link stripped by the serializer gate, so on those clients
## deliver=link becomes deliver=both rather than a result with no picture in it at all.
func _apply_delivery(args: Dictionary, out: Dictionary, desc: String, mime_hint: String = "") -> String:
	if not args.has("deliver"):
		return desc
	var mode := str(args["deliver"]).strip_edges().to_lower()
	if mode == "inline":
		return desc
	if not (mode in ["link", "both"]):
		# Never swallow a value we did not understand: a typo'd deliver=lnik used to look
		# exactly like deliver=inline, so the caller would go on believing it had a link.
		return desc + " (deliver='%s' is not a known mode — use inline | link | both; returned inline)" % str(args["deliver"])
	var b64 := str(out.get("image_base64", out.get("image_png_base64", "")))
	var mime := str(out.get("image_mime", mime_hint if not mime_hint.is_empty() else "image/png"))
	var stored: Dictionary = CapturesScript.store(b64, mime)
	if stored.has("error"):
		# Never lose the picture over a failed park: fall back to inline and say why.
		return desc + " (deliver=%s failed: %s — returned inline)" % [mode, str(stored["error"])]
	out["resource_links"] = [{
		"uri": str(stored["uri"]),
		"name": str(stored["id"]),
		"description": "Game capture, %d bytes." % int(stored["bytes"]),
		"mimeType": str(stored["mime"]),
	}]
	desc += " → %s (%d B on disk: %s)" % [str(stored["uri"]), int(stored["bytes"]), str(stored["path"])]
	if mode == "link" and server.supports_resource_link():
		out.erase("image_base64")
		out.erase("image_png_base64")
	elif mode == "link":
		desc += " — client negotiated MCP %s, which predates resource_link, so the image still rides inline" % str(server._negotiated_version)
	return desc


## Write a base64 capture to disk. Returns "" on success, else the reason — a failed save
## must never look like a successful one, and must never lose the image either (the caller
## still returns the frame inline).
func _save_capture(b64: String, path: String) -> String:
	if path.is_empty():
		return "empty path"
	# Refuse to mint a 0-byte PNG and call it a baseline. An empty frame reaches here when
	# the runtime answered with no data at all, and the whole point of this function is that
	# "→ saved" means a file worth diffing against exists.
	if b64.is_empty():
		return "no image data to save"
	# save_to takes an absolute path on purpose, so it is not held to the write_file rule. A res:// or
	# user:// path is the project's own space though, and it must not go through a link that leaves it.
	if path.begins_with("res://") or path.begins_with("user://"):
		var lerr: String = PathGuard.link_escape_error(path)
		if not lerr.is_empty():
			return lerr
	Journal.before(path)
	var dir := path.get_base_dir()
	if not dir.is_empty() and not DirAccess.dir_exists_absolute(dir):
		var derr := DirAccess.make_dir_recursive_absolute(dir)
		if derr != OK:
			return "cannot create %s: %s" % [dir, error_string(derr)]
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return error_string(FileAccess.get_open_error())
	f.store_buffer(Marshalls.base64_to_raw(b64))
	f.close()
	return ""


func _ui_snapshot(args: Dictionary) -> Dictionary:
	var cmd := {"cmd": "ui_snapshot"}
	for k in ["path", "interactive_only", "occlusion", "max_nodes", "since_hash"]:
		if args.has(k):
			cmd[k] = args[k]
	# A cold heavy scene can stall frames past the default 4 s deadline (measured on a
	# real RPG right after load) — a snapshot is worth the longer wait, never a desync.
	var r: Dictionary = _read(cmd, 10000)
	if not bool(r.get("ok", false)):
		return {"error": str(r.get("error", "ui_snapshot failed"))}
	var out := r.duplicate()
	out.erase("ok")
	out.erase("_id")
	return {"json": out}


func _get_remote_tree(args: Dictionary) -> Dictionary:
	var cmd := {"cmd": "tree"}
	for k in ["path", "depth", "max_nodes", "max_children", "collapse"]:
		if args.has(k):
			cmd[k] = args[k]
	var r: Dictionary = _read(cmd)
	if not bool(r.get("ok", false)):
		return {"error": str(r.get("error", "tree failed"))}
	var out := {"tree": r.get("tree", {}), "node_count": r.get("node_count", 0)}
	if bool(r.get("truncated", false)):
		out["truncated"] = true
		out["hint"] = str(r.get("hint", ""))
	if CallArgs.flag(args, "state"):
		var sr: Dictionary = server.bridge.send_command({"cmd": "game_state"})
		if not bool(sr.get("ok", false)):
			# The agent asked for state and did not get it: that is an error it can act on, not a tree with a
			# silent hole. The usual cause is a game that started before Beckett was updated (its runtime
			# does not know the command).
			return {"error": "state=true: the running game could not collect its state (%s). If the game started before Beckett was updated, restart it (stop_scene, then play_scene). Call again without state=true for the tree alone." % str(sr.get("error", "no answer")).left(160)}
		out.merge(state_fields(sr))
	return {"json": out}


## The `state` part of a get_remote_tree reply, from the game's `game_state` answer: the states themselves, how
## many nodes answered, what was cut, which nodes could not answer, and a hint when nothing exposes state at
## all. What a game sent is held to the caps again here (recap_states): it ends up in a reply a model reads, and
## the game is another program, so the size it kept to on its side is not taken on trust.
static func state_fields(sr: Dictionary) -> Dictionary:
	var out := {}
	var recapped := recap_states(sr.get("states", {}))
	out["state"] = recapped["states"]
	out["state_nodes"] = _whole(sr.get("count", 0))
	if bool(sr.get("truncated", false)) or bool(recapped["truncated"]):
		out["state_truncated"] = true
		var cut: Array = []
		var theirs: Variant = sr.get("truncated_nodes", [])
		if theirs is Array:
			cut.append_array((theirs as Array).slice(0, 10))
		cut.append_array((recapped["cut"] as Array).slice(0, 10))
		out["state_truncated_nodes"] = _capped_list(cut, 10, 200)
	var errs: Variant = sr.get("errors", [])
	if errs is Array and not (errs as Array).is_empty():
		var shown: Array = []
		for e in (errs as Array).slice(0, 10):
			if e is Dictionary:
				shown.append({"node": str((e as Dictionary).get("node", "")).left(200), "error": str((e as Dictionary).get("error", "")).left(160)})
		out["state_errors"] = shown
	if _whole(sr.get("nodes_total", 0)) == 0:
		out["state_hint"] = "no node is in the group beckett_state (or mcp_state): add the group to a node and give its script func _beckett_state() -> Dictionary, then restart the scene. help(tool=\"get_remote_tree\")"
	return out


## The game's collection of states ({node path: data}) held to the caps game_state.gd collected it under: at most
## MAX_NODES_HARD nodes, MAX_CHARS of data in all and MAX_CHARS_NODE of them for one node, every string, key, list
## and depth cut the same way. The game applies them itself, and an honest answer comes back unchanged; one that
## did not (a game that answers the bridge on its own) is cut here instead of reaching a model whole.
## {states, truncated, cut}: `cut` names the nodes this left out or shortened.
static func recap_states(v: Variant) -> Dictionary:
	var states := {}
	var cut: Array = []
	var truncated := false
	if v is Dictionary:
		var spent := 0
		for k in (v as Dictionary):
			var key := str(k).left(GameState.MAX_PATH)
			if states.size() >= GameState.MAX_NODES_HARD or spent >= GameState.MAX_CHARS or states.has(key):
				cut.append(key)
				truncated = true
				continue
			var budget := {"chars": 0, "max": mini(GameState.MAX_CHARS_NODE, GameState.MAX_CHARS - spent), "truncated": false}
			states[key] = GameState.json_safe((v as Dictionary)[k], budget, 0)
			spent += int(budget["chars"])
			if bool(budget["truncated"]):
				cut.append(key)
				truncated = true
	return {"states": states, "truncated": truncated, "cut": cut}


## A whole number from an answer that may hold anything: 0 for what is not a number.
static func _whole(v: Variant) -> int:
	return int(v) if (v is int or v is float) else 0


static func _capped_list(v: Variant, count: int, each: int) -> Array:
	var out: Array = []
	if v is Array:
		for e in (v as Array).slice(0, count):
			out.append(str(e).left(each))
	return out


func _find_nodes(args: Dictionary) -> Dictionary:
	var cmd := {"cmd": "find"}
	for k in ["class", "name", "path", "recursive", "max"]:
		if args.has(k):
			cmd[k] = args[k]
	var r: Dictionary = _read(cmd)
	if not bool(r.get("ok", false)):
		return {"error": str(r.get("error", "find failed"))}
	return {"json": {"nodes": r.get("nodes", []), "count": r.get("count", 0)}}


## send_command for a command that only reads: a timeout says nothing changed (1.17, RuntimeBridge.with_kind).
func _read(cmd: Dictionary, timeout_ms: int = 4000) -> Dictionary:
	return RuntimeBridge.with_kind(server.bridge.send_command(cmd, timeout_ms), RuntimeBridge.KIND_READ)


## Copy path + selector fields (class/name/text/nth) from tool args into a bridge cmd,
## so every runtime node op accepts either a path or a live selector. (Also in
## runtime_tools.gd — a tiny helper shared by the observe and drive halves.)
func _add_target(cmd: Dictionary, args: Dictionary) -> void:
	for k in ["path", "class", "name", "text", "nth", "under"]:
		if args.has(k):
			cmd[k] = args[k]


## --- render diagnosis (v1.12) ------------------------------------------------
## Observation, so it lives in the CORE module and ships in Lite: the free edition's whole
## promise is that the AI can SEE the running game, and "I can see it is wrong but not why"
## was the largest remaining hole in that promise.

func _render_probe(args: Dictionary) -> Dictionary:
	if not server.bridge.is_game_connected():
		return {"error": "game not running (no runtime connection). Call play_scene first, then wait_until condition=game_connected."}
	var cmd := {"cmd": "render_probe"}
	_add_target(cmd, args)
	# Sampling the index buffer of a dense mesh reads its arrays once — worth a longer
	# deadline than a plain property read, same reasoning as ui_snapshot.
	var r: Dictionary = _read(cmd, 10000)
	if not bool(r.get("ok", false)):
		return {"error": str(r.get("error", "render_probe failed")), "suggestion": str(r.get("suggestion", ""))}
	var out := r.duplicate()
	out.erase("ok")
	out.erase("_id")
	return {"json": out}


func _set_debug_draw(args: Dictionary) -> Dictionary:
	if not server.bridge.is_game_connected():
		return {"error": "game not running (no runtime connection). Call play_scene first, then wait_until condition=game_connected."}
	var r: Dictionary = RuntimeBridge.with_kind(server.bridge.send_command({"cmd": "debug_draw", "mode": str(args.get("mode", "normal"))}), RuntimeBridge.KIND_CHANGE)
	if not bool(r.get("ok", false)):
		return {"error": str(r.get("error", "set_debug_draw failed")), "suggestion": str(r.get("suggestion", ""))}
	var text := "debug draw: %s (was %s)" % [str(r.get("mode", "")), str(r.get("previous", ""))]
	if r.has("note"):
		text += " — " + str(r["note"])
	text += ". Take a screenshot to see it; set_debug_draw mode=normal restores the real image."
	return {"text": text}


func _runtime_get(args: Dictionary) -> Dictionary:
	var cmd := {"cmd": "get", "prop": str(args.get("property", ""))}
	_add_target(cmd, args)
	var r: Dictionary = _read(cmd)
	if not bool(r.get("ok", false)):
		return {"error": str(r.get("error", "get failed"))}
	return {"json": {"value": r.get("value"), "resolved": r.get("resolved", "")}}


func _wait_for_node(args: Dictionary) -> Dictionary:
	if not server.bridge.is_game_connected():
		return {"error": "game not running"}
	var path := str(args.get("path", ""))
	var timeout: int = clampi(int(args.get("timeout_ms", 5000)), 100, 60000)
	var tick := func() -> Dictionary:
		var r: Dictionary = server.bridge.send_command({"cmd": "exists", "path": path}, 1000)
		if bool(r.get("exists", false)):
			return {"found": true}
		# The game answered that this path can never name a node (a ':' property path): waiting would only run the
		# timeout out. A reply without `exists` is the channel's (a timeout, a break), which keeps the wait going.
		if r.has("exists") and not bool(r.get("ok", true)):
			return {"refused": str(r.get("error", ""))}
		return {}
	var res: Dictionary = MCPJobsScript.poll_until(timeout, 120, tick, Callable(server.bridge, "poll_once"))
	if res.has("refused"):
		return {"error": str(res["refused"])}
	if res.has("timeout"):
		return {"error": "timeout waiting for node: %s" % path}
	return {"text": "node appeared: %s" % path}


func _monitor_properties(args: Dictionary) -> Dictionary:
	if not server.bridge.is_game_connected():
		return {"error": "game not running"}
	var path := str(args.get("path", ""))
	var prop := str(args.get("property", ""))
	var n: int = clampi(int(args.get("samples", 10)), 1, 120)
	var interval: int = clampi(int(args.get("interval_ms", 50)), 10, 2000)
	var series: Array = []  # captured by reference into the tick lambda
	var tick := func() -> Dictionary:
		var r: Dictionary = server.bridge.send_command({"cmd": "get", "path": path, "prop": prop}, 1000)
		series.append(r.get("value"))
		return {"done": true} if series.size() >= n else {}
	MCPJobsScript.poll_until(n * interval + 5000, interval, tick, Callable(server.bridge, "poll_once"))
	return {"json": {"path": path, "property": prop, "samples": series}}


func _get_perf(args: Dictionary) -> Dictionary:
	var target := str(args.get("target", "auto"))
	var use_game: bool = target == "game" or (target == "auto" and server.bridge != null and server.bridge.is_game_connected())
	var duration_s: float = clampf(float(args.get("duration_s", 0.0)), 0.0, 30.0)
	if duration_s > 0.0:
		if not use_game:
			return {"error": "duration_s sampling needs target=game with a play session connected — a tool call blocks the editor's own loop, so an over-time editor sample would only measure a stalled editor. Use single snapshots for the editor."}
		return _sample_perf(duration_s, clampi(int(args.get("interval_ms", 100)), 30, 2000), CallArgs.flag(args, "series"))
	if use_game:
		var r: Dictionary = server.bridge.send_command({"cmd": "perf"})
		if not bool(r.get("ok", false)):
			return {"error": str(r.get("error", "perf failed"))}
		return {"json": {"target": "game", "monitors": r.get("monitors", {})}}
	var out: Dictionary = {}
	for pair in _perf_pairs():
		out[pair[0]] = Performance.get_monitor(pair[1])
	return {"json": {"target": "editor", "monitors": out}}


## Sample the running game's monitors over a window (v1.9): poll cmd=perf every interval,
## then reduce each numeric monitor to {min, avg, p95, max}. The handler blocks the EDITOR
## for the window (sync-handler constraint) while the GAME — its own process — keeps running
## frames, so the numbers are real gameplay measurements. Measured, never modeled.
func _sample_perf(duration_s: float, interval_ms: int, want_series: bool) -> Dictionary:
	if not server.bridge.is_game_connected():
		return {"error": "game not running (runtime channel not connected) — play_scene, then wait_until game_connected"}
	var series: Array = []  # captured by reference; poll_until's timeout IS the window end
	var t0 := Time.get_ticks_msec()
	var tick := func() -> Dictionary:
		var r: Dictionary = server.bridge.send_command({"cmd": "perf"}, 1000)
		if bool(r.get("ok", false)) and r.get("monitors", {}) is Dictionary:
			series.append(r.get("monitors"))
		return {}
	MCPJobsScript.poll_until(int(duration_s * 1000.0), interval_ms, tick, Callable(server.bridge, "poll_once"))
	if series.is_empty():
		return {"error": "no samples collected: the game did not answer any poll in the window (busy, or stopped in the debugger: get_play_state)"}
	var stats: Dictionary = {}
	var first: Dictionary = series[0]
	for key in first:
		var vals := PackedFloat64Array()
		for s in series:
			var v: Variant = (s as Dictionary).get(key)
			if v is int or v is float:
				vals.append(float(v))
		if vals.is_empty():
			continue
		vals.sort()
		var total := 0.0
		for v in vals:
			total += v
		stats[key] = {
			"min": vals[0],
			"avg": total / float(vals.size()),
			"p95": vals[clampi(int(ceil(float(vals.size()) * 0.95)) - 1, 0, vals.size() - 1)],
			"max": vals[vals.size() - 1],
		}
	var out := {"target": "game", "samples": series.size(), "window_ms": Time.get_ticks_msec() - t0, "interval_ms": interval_ms, "stats": stats}
	if want_series:
		out["series"] = series.slice(0, 300)
	return {"json": out}


func _perf_pairs() -> Array:
	return [
		["fps", Performance.TIME_FPS],
		["process_time", Performance.TIME_PROCESS],
		["physics_process_time", Performance.TIME_PHYSICS_PROCESS],
		["memory_static", Performance.MEMORY_STATIC],
		["memory_static_max", Performance.MEMORY_STATIC_MAX],
		["object_count", Performance.OBJECT_COUNT],
		["resource_count", Performance.OBJECT_RESOURCE_COUNT],
		["node_count", Performance.OBJECT_NODE_COUNT],
		["orphan_node_count", Performance.OBJECT_ORPHAN_NODE_COUNT],
		["draw_calls", Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME],
		["render_objects", Performance.RENDER_TOTAL_OBJECTS_IN_FRAME],
		["render_primitives", Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME],
		["video_mem_used", Performance.RENDER_VIDEO_MEM_USED],
		["texture_mem", Performance.RENDER_TEXTURE_MEM_USED],
		["buffer_mem", Performance.RENDER_BUFFER_MEM_USED],
		["physics_2d_active", Performance.PHYSICS_2D_ACTIVE_OBJECTS],
		["physics_3d_active", Performance.PHYSICS_3D_ACTIVE_OBJECTS],
	]


func _game_logs(args: Dictionary) -> Dictionary:
	if not server.bridge.is_game_connected():
		return {"error": "game not running (runtime channel not connected) — play_scene, then wait_until game_connected"}
	var cmd := {"cmd": "logs"}
	for k in ["level", "limit", "filter", "clear"]:
		if args.has(k):
			cmd[k] = args[k]
	var r: Dictionary = RuntimeBridge.with_kind(server.bridge.send_command(cmd), RuntimeBridge.KIND_CHANGE if CallArgs.flag(args, "clear") else RuntimeBridge.KIND_READ)
	if not bool(r.get("ok", false)):
		return {"error": str(r.get("error", "logs failed"))}
	var entries: Array = r.get("entries", [])
	var level := str(args.get("level", "error"))
	var meta := "buffer=%d, dropped=%d" % [int(r.get("buffer_size", 0)), int(r.get("dropped", 0))]
	# On Godot < 4.5 the game side can't install the log sink (the Logger API is 4.5+), so
	# the buffer is always empty. Say so explicitly — an empty result here must NOT read as
	# "the game logged no errors" when it really means capture isn't available on this engine.
	if not bool(r.get("capture_active", true)):
		return {"text": "game_logs is unavailable on this Godot version — real-time capture needs the Logger API (OS.add_logger), which is Godot 4.5+. The running game's errors/warnings/prints are NOT captured here; use logs_read (file log) instead, or run on Godot 4.5+."}
	if entries.is_empty():
		return {"text": "no log entries at level=%s (%s)" % [level, meta]}
	var lines: Array = []
	for e in entries:
		lines.append(_fmt_log(e))
	return {"text": "%d entr(ies) (level=%s, %s):\n%s" % [entries.size(), level, meta, "\n".join(lines)]}


func _fmt_log(e: Dictionary) -> String:
	var ty := str(e.get("type", ""))
	if ty == "print" or ty == "stderr":
		return "[%s] %s" % [ty.to_upper(), str(e.get("text", "")).strip_edges()]
	var head := "[%s] %s:%d" % [ty.to_upper(), str(e.get("file", "?")), int(e.get("line", 0))]
	var fn := str(e.get("function", ""))
	if fn != "":
		head += " in %s()" % fn
	var rat := str(e.get("rationale", ""))
	if rat != "":
		head += " — " + rat
	var bt := str(e.get("backtrace", ""))
	if bt != "":
		head += "\n" + bt
	return head
