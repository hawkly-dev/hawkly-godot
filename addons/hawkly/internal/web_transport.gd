extends "transport.gd"
## Transport of the Web export: no thread (the export usually has none). Each job becomes a browser
## [code]fetch[/code] ([code]web.gd[/code]); the batch is serialized to JSON here and gzipped by the
## browser off the game's frame ([code]CompressionStream[/code]). Old browsers without it get the body
## gzipped here, once per batch. Results arrive between frames and wait for [method poll_results].
## [br][br]
## While the page is hidden ([member keepalive]) requests use [code]keepalive[/code], so a tab closed or
## killed in the background still delivers them. [member on_result_ready] lets the autoload process a
## result while no frame runs (hidden tab).

## Called (no arguments) when a result arrives.
var on_result_ready: Callable
## Requests survive the page (set while the tab is hidden).
var keepalive: bool = false

var _web: Object
var _done: Array[Dictionary] = []
var _kinds: Dictionary[int, String] = {}
var _running: bool = false


## [param web]: [code]web.gd[/code] (or a test double with the same methods).
func _init(web: Object) -> void:
	_web = web
	_web.set("on_result", _on_web_result)


func start() -> void:
	_running = true


func is_running() -> bool:
	return _running


func submit(job: Dictionary) -> void:
	if not _running:
		return
	var id: int = job.get("id", 0)
	_kinds[id] = job.get("kind", "")
	var method: String = "GET" if job.get("method", HTTPClient.METHOD_GET) == HTTPClient.METHOD_GET else "POST"
	var headers: Dictionary = header_dict(job.get("headers", PackedStringArray()))
	var kind: String = "none"
	var data: String = ""
	if job.has("batch"):
		if _web.call("can_gzip"):
			kind = "gzip"
			data = Batch.to_json(job["batch"])
		else:
			kind = "base64"
			data = Marshalls.raw_to_base64(Batch.encode(job["batch"]))
	elif job.has("body"):
		kind = "text"
		data = (job["body"] as PackedByteArray).get_string_from_utf8()
	_web.call("send", id, method, job["url"], headers, kind, data, keepalive)


func poll_results() -> Array[Dictionary]:
	var out: Array[Dictionary] = _done
	_done = []
	return out


## Nothing to wait for: the browser owns the requests.
func stop(_deadline_ticks: int) -> void:
	_running = false


func send_now(url: String, headers: PackedStringArray, body: PackedByteArray) -> bool:
	return _web.call("send_now", url, header_dict(headers), body)


func online() -> bool:
	return _web.call("online")


## [code]"Name: value"[/code] lines as a Dictionary.
static func header_dict(lines: PackedStringArray) -> Dictionary:
	var out: Dictionary = {}
	for line: String in lines:
		var parts: PackedStringArray = line.split(":", true, 1)
		if parts.size() == 2:
			out[parts[0].strip_edges()] = parts[1].strip_edges()
	return out


func _on_web_result(id: int, status: int, headers: Dictionary, body: String, error: String) -> void:
	if not _kinds.has(id):
		return
	var kind: String = _kinds[id]
	_kinds.erase(id)
	var lowered: Dictionary = {}
	for key: Variant in headers:
		lowered[str(key).to_lower()] = str(headers[key])
	_done.append({"id": id, "kind": kind, "status": status, "headers": lowered, "body": body, "error": error})
	if on_result_ready.is_valid():
		on_result_ready.call()
