extends RefCounted
## Where the SDK keeps its small files (ids, consent, config, session ticket, offline queue). Every read
## and write of the SDK goes through here, by path ([code]user://hawkly/...[/code]).
## [br][br]
## Native builds: files under [code]user://[/code], each write atomic (temporary file + rename).
## Web builds ([method use_kv]): a key-value store, the page's [code]localStorage[/code] (or memory when
## the browser blocks it), one key per path. [code]user://[/code] on the Web is copied to IndexedDB only
## between frames, so what the SDK saves when the tab hides or closes would be lost; [code]localStorage[/code]
## keeps it at once.
##
## A key-value backend answers [code]get_item(key) -> Variant[/code] (String or null),
## [code]set_item(key, value) -> bool[/code], [code]remove_item(key)[/code] and
## [code]keys(prefix) -> PackedStringArray[/code].

static var _kv: Object = null


## Switches every read and write to [param kv] (null: back to files).
static func use_kv(kv: Object) -> void:
	_kv = kv


static func uses_kv() -> bool:
	return _kv != null


## Content of [param path], or null when it does not exist or cannot be read.
static func read_text(path: String) -> Variant:
	if _kv != null:
		return _kv.call("get_item", path)
	if not FileAccess.file_exists(path):
		return null
	var file: FileAccess = FileAccess.open(path, FileAccess.READ)
	if file == null:
		return null
	return file.get_as_text()


## Replaces [param path] with [param text]. Files go through [param temp_path] (default
## [code]<path>.tmp[/code]) and a rename, so a process killed mid-write leaves the previous content.
## Returns false on failure (never throws).
static func write_text(path: String, text: String, temp_path: String = "") -> bool:
	if _kv != null:
		return _kv.call("set_item", path, text)
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var temp: String = temp_path if not temp_path.is_empty() else path + ".tmp"
	var file: FileAccess = FileAccess.open(temp, FileAccess.WRITE)
	if file == null:
		return false
	var stored: bool = file.store_string(text)
	file.flush()
	var error: Error = file.get_error() if stored else ERR_FILE_CANT_WRITE
	file.close()
	if error == OK:
		error = DirAccess.rename_absolute(temp, path)
	if error != OK:
		DirAccess.remove_absolute(temp)
	return error == OK


static func exists(path: String) -> bool:
	if _kv != null:
		return _kv.call("get_item", path) != null
	return FileAccess.file_exists(path)


## True when [param path] is gone afterwards (also when it never existed).
static func remove(path: String) -> bool:
	if _kv != null:
		_kv.call("remove_item", path)
		return true
	if not FileAccess.file_exists(path):
		return true
	return DirAccess.remove_absolute(path) == OK


static func rename(from: String, to: String) -> bool:
	if _kv != null:
		var text: Variant = _kv.call("get_item", from)
		if text == null or not _kv.call("set_item", to, text):
			return false
		_kv.call("remove_item", from)
		return true
	return DirAccess.rename_absolute(from, to) == OK


## Names of the files directly in [param dir] (no folders).
static func list(dir: String) -> PackedStringArray:
	var out: PackedStringArray = []
	if _kv != null:
		var prefix: String = dir.trim_suffix("/") + "/"
		for key: String in _kv.call("keys", prefix):
			var name: String = key.substr(prefix.length())
			if not name.is_empty() and not name.contains("/"):
				out.append(name)
		return out
	if DirAccess.dir_exists_absolute(dir):
		out = DirAccess.get_files_at(dir)
	return out


## Unix seconds of the last write, 0 when unknown (key-value writes leave no temporary files to age).
static func modified_time(path: String) -> int:
	if _kv != null:
		return 0
	return FileAccess.get_modified_time(path)
