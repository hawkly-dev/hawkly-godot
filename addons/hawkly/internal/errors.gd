extends RefCounted
## Inbox for the [code]error[/code] events (C1 §5). The engine logger ([constant LOGGER_SOURCE],
## Godot 4.5+) calls [method capture_log] from any thread; the client takes the errors on the main thread
## in [code]tick()[/code]. Everything here is cheap and bounded: per session, at most
## [constant MAX_SAME_PER_SESSION] errors with the same kind and message and
## [constant MAX_PER_SESSION] in total; the rest is ignored (not counted anywhere: C1 has no drop
## reason for it). Errors caused by the Hawkly addon itself are never reported.

const KINDS: PackedStringArray = ["script", "crash", "engine"]
const MESSAGE_MAX_LENGTH: int = 512
const STACK_MAX_LENGTH: int = 1024
const MAX_SAME_PER_SESSION: int = 3
const MAX_PER_SESSION: int = 50
## Frames kept in [code]stack[/code] (it is also cut at 1 KB).
const MAX_FRAMES: int = 16
const ADDON_PATH: String = "res://addons/hawkly/"
const OWN_PREFIX: String = "Hawkly"
## Logger error types (Logger.ErrorType, Godot 4.5+), copied so this file parses on 4.4.
const ERROR_TYPE_ERROR: int = 0
const ERROR_TYPE_WARNING: int = 1
const ERROR_TYPE_SCRIPT: int = 2
const ERROR_TYPE_SHADER: int = 3

## Source of the engine logger (Godot 4.5+). [code]Logger[/code] and [method OS.add_logger] do not
## exist in 4.4, where a [code].gd[/code] file extending Logger fails to parse even on import, so
## [method create_logger] compiles this text at runtime only when the class exists. The engine
## calls it from any thread: it only copies the data into the inbox and never prints.
const LOGGER_SOURCE: String = """extends Logger

const MAX_FRAMES: int = 16

var inbox: RefCounted = null


func _log_error(function: String, file: String, line: int, code: String, rationale: String, _editor_notify: bool, error_type: int, script_backtraces: Array[ScriptBacktrace]) -> void:
	if inbox == null:
		return
	var frames: Array[Dictionary] = []
	for backtrace: ScriptBacktrace in script_backtraces:
		if backtrace == null or backtrace.is_empty():
			continue
		for i: int in mini(backtrace.get_frame_count(), MAX_FRAMES):
			frames.append({
				"function": backtrace.get_frame_function(i),
				"file": backtrace.get_frame_file(i),
				"line": backtrace.get_frame_line(i),
			})
		break
	inbox.capture_log(function, file, line, code, rationale, error_type, frames)


func _log_message(_message: String, _error: bool) -> void:
	pass
"""

var _mutex: Mutex = Mutex.new()
var _pending: Array[Dictionary] = []
var _counts: Dictionary = {}  # "kind\nmessage" -> errors accepted this session
var _accepted: int = 0


## From the engine logger (any thread). [param frames] holds the script call stack, innermost first,
## as [code]{ function, file, line }[/code].
func capture_log(function: String, file: String, line: int, code: String, rationale: String, error_type: int, frames: Array[Dictionary]) -> void:
	if error_type == ERROR_TYPE_WARNING:
		return
	if file.begins_with(ADDON_PATH) or (not frames.is_empty() and str(frames[0].get("file", "")).begins_with(ADDON_PATH)):
		return
	var message: String = rationale if not rationale.strip_edges().is_empty() else code
	var kind: String = "script" if error_type == ERROR_TYPE_SCRIPT or not frames.is_empty() else "engine"
	var lines: PackedStringArray = []
	if frames.is_empty():
		lines.append(_frame_line(function, file, line))
	for frame: Dictionary in frames.slice(0, MAX_FRAMES):
		lines.append(_frame_line(str(frame.get("function", "")), str(frame.get("file", "")), int(frame.get("line", 0))))
	capture(kind, message, "\n".join(lines))


## Queues one error unless it is the addon's own or over the per-session limits (any thread).
func capture(kind: String, message: String, stack: String = "") -> void:
	var text: String = message.strip_edges()
	if text.is_empty() or text.begins_with(OWN_PREFIX) or not KINDS.has(kind):
		return
	var event: Dictionary = {"kind": kind, "message": text.left(MESSAGE_MAX_LENGTH)}
	var trace: String = stack.strip_edges().left(STACK_MAX_LENGTH)
	if not trace.is_empty():
		event["stack"] = trace
	var key: String = kind + "\n" + event["message"]
	_mutex.lock()
	var same: int = int(_counts.get(key, 0))
	if same < MAX_SAME_PER_SESSION and _accepted < MAX_PER_SESSION:
		_counts[key] = same + 1
		_accepted += 1
		_pending.append(event)
	_mutex.unlock()


## Errors captured since the last call (main thread).
func take() -> Array[Dictionary]:
	_mutex.lock()
	var out: Array[Dictionary] = _pending
	_pending = []
	_mutex.unlock()
	return out


## New session: the per-session limits start over and errors not taken yet are dropped.
func reset() -> void:
	_mutex.lock()
	_pending = []
	_counts = {}
	_accepted = 0
	_mutex.unlock()


## A Logger feeding [param inbox], or null before Godot 4.5. The caller registers it with
## [code]OS.add_logger[/code] and removes it on exit.
static func create_logger(inbox: RefCounted) -> Object:
	if not ClassDB.class_exists("Logger") or not OS.has_method("add_logger"):
		return null
	var script: GDScript = GDScript.new()
	script.source_code = LOGGER_SOURCE
	if script.reload() != OK or not script.can_instantiate():
		return null
	var logger: Object = script.new()
	logger.set("inbox", inbox)
	return logger


static func _frame_line(function: String, file: String, line: int) -> String:
	return "%s (%s:%d)" % [function if not function.is_empty() else "?", file, line]
