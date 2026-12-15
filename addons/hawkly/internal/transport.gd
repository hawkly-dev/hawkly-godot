extends RefCounted
## Runs every HTTP request of the SDK on one worker [Thread], so the main thread never waits on the
## network. The main thread [method submit]s jobs and collects results with [method poll_results];
## the worker serializes, gzips, sends and reads one request at a time.
## [br][br]
## Job: [code]{ id, kind, method, url, headers: PackedStringArray, batch?: Dictionary, body?: PackedByteArray }[/code].
## A [code]batch[/code] is encoded on the worker (JSON + gzip); [code]body[/code] is sent as is. Result: [code]{ id, kind, status,
## headers (lowercase keys), body: String, error: String }[/code]; [code]status[/code] is 0 on a
## network error.

const Batch := preload("batch.gd")
const Util := preload("util.gd")

## Gives up on one request after this long (connect + send + response).
const REQUEST_TIMEOUT_MS: int = 15000
const POLL_INTERVAL_MS: int = 2

var _thread: Thread = null
var _mutex: Mutex = Mutex.new()
var _semaphore: Semaphore = Semaphore.new()
var _jobs: Array[Dictionary] = []
var _results: Array[Dictionary] = []
var _quit: bool = false
## Ticks (ms) after which the worker abandons any request; 0 = no deadline.
var _abort_at: int = 0


func start() -> void:
	if _thread != null:
		return
	_thread = Thread.new()
	_thread.start(_worker_loop)


func is_running() -> bool:
	return _thread != null


func submit(job: Dictionary) -> void:
	_mutex.lock()
	_jobs.append(job)
	_mutex.unlock()
	_semaphore.post()


func poll_results() -> Array[Dictionary]:
	_mutex.lock()
	var out: Array[Dictionary] = _results
	_results = []
	_mutex.unlock()
	return out


## Stops the worker: pending jobs still run, but nothing runs past [param deadline_ticks]
## ([method Time.get_ticks_msec]), so the join is bounded. Called once, from the main thread.
func stop(deadline_ticks: int) -> void:
	if _thread == null:
		return
	_mutex.lock()
	_quit = true
	_abort_at = deadline_ticks
	_mutex.unlock()
	_semaphore.post()
	_thread.wait_to_finish()
	_thread = null


## Starts a request that outlives the process right away (Web: a closing tab). Native builds have no
## such request: false, the batch stays in the offline queue.
func send_now(_url: String, _headers: PackedStringArray, _body: PackedByteArray) -> bool:
	return false


## False when the platform knows the device is offline.
func online() -> bool:
	return true


func _worker_loop() -> void:
	while true:
		_semaphore.wait()
		_mutex.lock()
		var job: Dictionary = _jobs.pop_front() if not _jobs.is_empty() else {}
		var quit: bool = _quit
		_mutex.unlock()
		if not job.is_empty():
			var result: Dictionary = _execute(job)
			_mutex.lock()
			_results.append(result)
			_mutex.unlock()
			continue
		if quit:
			return


func _execute(job: Dictionary) -> Dictionary:
	var result: Dictionary = {
		"id": job.get("id", 0), "kind": job.get("kind", ""), "status": 0, "headers": {}, "body": "", "error": ""
	}
	var body: PackedByteArray = PackedByteArray()
	if job.has("batch"):
		body = Batch.encode(job["batch"])
	elif job.has("body"):
		body = job["body"]
	var parts: Dictionary = Util.parse_url(job["url"])
	if parts.is_empty():
		result["error"] = "invalid url"
		return result
	var deadline: int = Time.get_ticks_msec() + REQUEST_TIMEOUT_MS
	var client: HTTPClient = HTTPClient.new()
	var tls: TLSOptions = TLSOptions.client() if parts["tls"] else null
	if client.connect_to_host(parts["host"], parts["port"], tls) != OK:
		result["error"] = "connect failed"
		return result
	while client.get_status() in [HTTPClient.STATUS_RESOLVING, HTTPClient.STATUS_CONNECTING]:
		if _expired(deadline):
			result["error"] = "timeout"
			client.close()
			return result
		client.poll()
		OS.delay_msec(POLL_INTERVAL_MS)
	if client.get_status() != HTTPClient.STATUS_CONNECTED:
		result["error"] = "cannot connect (status %d)" % client.get_status()
		client.close()
		return result
	var method: HTTPClient.Method = job.get("method", HTTPClient.METHOD_GET)
	if client.request_raw(method, parts["path"], job.get("headers", PackedStringArray()), body) != OK:
		result["error"] = "request failed"
		client.close()
		return result
	while client.get_status() == HTTPClient.STATUS_REQUESTING:
		if _expired(deadline):
			result["error"] = "timeout"
			client.close()
			return result
		client.poll()
		OS.delay_msec(POLL_INTERVAL_MS)
	if not client.has_response():
		result["error"] = "no response (status %d)" % client.get_status()
		client.close()
		return result
	result["status"] = client.get_response_code()
	var headers: Dictionary = {}
	var raw_headers: Dictionary = client.get_response_headers_as_dictionary()
	for key: Variant in raw_headers:
		headers[str(key).to_lower()] = str(raw_headers[key])
	result["headers"] = headers
	var response: PackedByteArray = PackedByteArray()
	while client.get_status() == HTTPClient.STATUS_BODY:
		if _expired(deadline):
			break  # the status already says what happened; a partial body is ignored
		client.poll()
		var chunk: PackedByteArray = client.read_response_body_chunk()
		if chunk.is_empty():
			OS.delay_msec(POLL_INTERVAL_MS)
		else:
			response.append_array(chunk)
	result["body"] = response.get_string_from_utf8()
	client.close()
	return result


func _expired(deadline: int) -> bool:
	var now: int = Time.get_ticks_msec()
	if now >= deadline:
		return true
	_mutex.lock()
	var abort_at: int = _abort_at
	_mutex.unlock()
	return abort_at > 0 and now >= abort_at
