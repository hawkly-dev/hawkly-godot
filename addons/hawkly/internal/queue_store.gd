extends RefCounted
## Owns disk I/O for the offline queue. Each flushed batch has a separate file, so two game
## processes can save new batches without overwriting each other's data. A 413 replaces the
## original file atomically with both halves, which share the original slot.

const Ids := preload("ids.gd")
const ABANDONED_WRITE_AGE_S: int = 48 * 3600

var _path: String
var _threaded: bool
var _thread: Thread
var _mutex: Mutex = Mutex.new()
var _wake: Semaphore = Semaphore.new()
var _load_finished: Semaphore = Semaphore.new()
var _loaded: Variant = null
var _snapshot: Variant = null
var _closing: bool = false
var _warned: bool = false
var _writer: String = Ids.new_session_id()
var _written: Dictionary[String, Array] = {}  # file name -> last known entries


func _init(path: String, threaded: bool = true) -> void:
	_path = path
	_threaded = threaded


func start(load_saved: bool, now_ms: int) -> void:
	if not _threaded:
		_loaded = _read(load_saved, now_ms)
		return
	_thread = Thread.new()
	if _thread.start(_run.bind(load_saved, now_ms)) != OK:
		_thread = null
		_loaded = []
		push_warning("Hawkly: unable to start the offline queue worker.")


## Null while the worker is loading. The client calls this until it gets an array.
func take_loaded() -> Variant:
	_mutex.lock()
	var loaded: Variant = _loaded
	_loaded = null
	_mutex.unlock()
	return loaded


func wait_for_load() -> void:
	if _thread != null:
		_load_finished.wait()


## The client changes the array and replaces entries, but never mutates a saved entry in place.
func save(entries: Array[Dictionary]) -> void:
	if not _threaded:
		_write(entries)
		return
	if _thread == null:
		return
	var snapshot: Array[Dictionary] = entries.duplicate()
	_mutex.lock()
	var wake_worker: bool = _snapshot == null
	_snapshot = snapshot
	_mutex.unlock()
	if wake_worker:
		_wake.post()


func stop() -> void:
	if _thread == null:
		return
	_mutex.lock()
	_closing = true
	_mutex.unlock()
	_wake.post()
	_thread.wait_to_finish()
	_thread = null


func _run(load_saved: bool, now_ms: int) -> void:
	var loaded: Array[Dictionary] = _read(load_saved, now_ms)
	_mutex.lock()
	_loaded = loaded
	_mutex.unlock()
	_load_finished.post()
	while true:
		_wake.wait()
		_mutex.lock()
		var snapshot: Variant = _snapshot
		_snapshot = null
		var closing: bool = _closing
		_mutex.unlock()
		if snapshot != null:
			_write(snapshot)
		if closing:
			return


func _read(load_saved: bool, now_ms: int) -> Array[Dictionary]:
	var entries: Array[Dictionary] = []
	var dir: String = _path.get_base_dir()
	if not DirAccess.dir_exists_absolute(dir):
		return entries
	var prefix: String = _path.get_file() + "."
	for name: String in DirAccess.get_files_at(dir):
		if not name.begins_with("queue-v1-"):
			continue
		var path: String = dir.path_join(name)
		if name.ends_with(".tmp"):
			var modified: int = FileAccess.get_modified_time(path)
			if modified > 0 and modified < now_ms / 1000 - ABANDONED_WRITE_AGE_S:
				DirAccess.remove_absolute(path)
			continue
		if not name.ends_with(".jsonl"):
			continue
		var parts: PackedStringArray = name.get_basename().split(".")
		if parts.size() != 3 or not Ids.is_valid(parts[1], Ids.SESSION_PREFIX) or not parts[2].is_valid_int():
			continue
		if not name.begins_with(prefix):
			_remove_expired_scope_file(path, now_ms)
			continue
		if not load_saved:
			_written[path] = []
			continue
		var batches: Variant = _read_batch_file(path, parts[1], parts[2].to_int())
		if batches == null:
			continue  # leave an unreadable file in place for the next launch
		_written[path] = batches
		entries.append_array(batches)
	entries.sort_custom(_comes_before)
	return entries


func _comes_before(a: Dictionary, b: Dictionary) -> bool:
	if a["created"] != b["created"]:
		return a["created"] < b["created"]
	if a["batch"]["session_id"] != b["batch"]["session_id"]:
		return a["batch"]["session_id"] < b["batch"]["session_id"]
	return a["batch"]["events"][0]["seq"] < b["batch"]["events"][0]["seq"]


func _read_batch_file(path: String, session: String, slot: int) -> Variant:
	var entries: Array[Dictionary] = []
	var file: FileAccess = FileAccess.open(path, FileAccess.READ)
	if file == null:
		if FileAccess.file_exists(path):
			_warn_io()
		return null
	var json: JSON = JSON.new()
	while not file.eof_reached() and file.get_position() < file.get_length():
		if json.parse(file.get_line()) != OK or not json.data is Dictionary:
			continue
		var entry: Dictionary = json.data
		var batch: Variant = entry.get("batch")
		if not _is_integer(entry.get("created")) or not _is_integer(entry.get("expires")):
			continue
		if not batch is Dictionary or batch.get("session_id") != session:
			continue
		var events: Variant = batch.get("events")
		if not events is Array or events.is_empty() or not events.all(_is_stored_event):
			continue
		if not batch.get("health") is Dictionary or not batch["health"].get("dropped") is Array:
			continue
		var typed_events: Array[Dictionary] = []
		typed_events.assign(events)
		batch["events"] = typed_events
		entry["created"] = int(entry["created"])
		entry["expires"] = int(entry["expires"])
		entry["slot"] = slot
		entry["bytes"] = _encode(entry).to_utf8_buffer().size() + 1
		entries.append(entry)
	return entries


func _is_stored_event(event: Variant) -> bool:
	return event is Dictionary and _is_integer(event.get("seq"))


func _is_integer(value: Variant) -> bool:
	return value is int or (value is float and is_finite(value) and value == floorf(value))


func _remove_expired_scope_file(path: String, now_ms: int) -> void:
	var file: FileAccess = FileAccess.open(path, FileAccess.READ)
	if file == null:
		return
	var json: JSON = JSON.new()
	var parsed: Error = json.parse(file.get_line())
	file.close()
	if parsed == OK and json.data is Dictionary:
		var expires: Variant = json.data.get("expires")
		if _is_integer(expires) and expires < now_ms:
			DirAccess.remove_absolute(path)


func _write(entries: Array[Dictionary]) -> void:
	var pending: Dictionary[String, Array] = {}
	for entry: Dictionary in entries:
		var path: String = "%s.%s.%d.jsonl" % [_path, entry["batch"]["session_id"], entry["slot"]]
		if not pending.has(path):
			pending[path] = [] as Array[Dictionary]
		(pending[path] as Array[Dictionary]).append(entry)
	for path: String in _written.keys():
		if not pending.has(path):
			var error: Error = DirAccess.remove_absolute(path) if FileAccess.file_exists(path) else OK
			if error not in [OK, ERR_FILE_NOT_FOUND]:
				_warn_io()
				continue
			_written.erase(path)
	for path: String in pending:
		var batches: Array[Dictionary] = pending[path]
		if batches != _written.get(path, []) and _write_batch_file(path, batches):
			_written[path] = batches


func _write_batch_file(path: String, entries: Array[Dictionary]) -> bool:
	var temp_path: String = "%s.%s.tmp" % [path, _writer]
	var file: FileAccess = FileAccess.open(temp_path, FileAccess.WRITE)
	if file == null:
		_warn_io()
		return false
	var error: Error = OK
	for entry: Dictionary in entries:
		if not file.store_line(_encode(entry)):
			error = ERR_FILE_CANT_WRITE
			break
	file.flush()
	if error == OK:
		error = file.get_error()
	file.close()
	if error == OK:
		error = DirAccess.rename_absolute(temp_path, path)
	if error != OK:
		DirAccess.remove_absolute(temp_path)
		_warn_io()
	else:
		_warned = false
	return error == OK


func _encode(entry: Dictionary) -> String:
	return JSON.stringify({"created": entry["created"], "expires": entry["expires"], "batch": entry["batch"]}, "", false, true)


func _warn_io() -> void:
	if not _warned:
		_warned = true
		push_warning("Hawkly: unable to read or write the offline queue.")
