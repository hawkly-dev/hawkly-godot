extends RefCounted
## Small helpers shared by the Hawkly internals: clock, URLs and JSON files.

## Hosts where plain [code]http://[/code] is accepted (local tests). Everything else must be https.
const LOCAL_HOSTS: PackedStringArray = ["127.0.0.1", "localhost"]


## Test-only user argument (after [code]--[/code]): shifts the SDK wall clock by [code]n[/code] ms, e.g.
## [code]--hawkly-clock-offset-ms=-169200000[/code] (47 h back) to fill the offline queue with old events.
## Read only in debug builds; release builds ignore it.
const ARG_CLOCK_OFFSET: String = "--hawkly-clock-offset-ms="

## Offset added to [method now_ms]. Set once at startup from [constant ARG_CLOCK_OFFSET]; 0 otherwise.
static var clock_offset_ms: int = 0


## Milliseconds since the epoch (UTC), as every timestamp in the contracts (plus the debug-only
## [member clock_offset_ms]).
static func now_ms() -> int:
	return int(Time.get_unix_time_from_system() * 1000.0) + clock_offset_ms


## The clock offset given in [param args] (user arguments): 0 in release builds, without the
## argument or with a value that is not an integer. The last occurrence wins.
static func clock_offset_from_args(args: PackedStringArray, debug: bool) -> int:
	if not debug:
		return 0
	var offset: int = 0
	for arg: String in args:
		if arg.begins_with(ARG_CLOCK_OFFSET):
			var value: String = arg.substr(ARG_CLOCK_OFFSET.length())
			offset = value.to_int() if value.is_valid_int() else 0
	return offset


## Splits an absolute http(s) URL into [code]{ scheme, host, port, path, tls }[/code].
## Returns an empty dictionary when the URL is not absolute http(s) or has no host.
static func parse_url(url: String) -> Dictionary:
	var scheme: String = ""
	var rest: String = ""
	if url.begins_with("https://"):
		scheme = "https"
		rest = url.substr(8)
	elif url.begins_with("http://"):
		scheme = "http"
		rest = url.substr(7)
	else:
		return {}
	var slash: int = rest.find("/")
	var authority: String = rest if slash < 0 else rest.substr(0, slash)
	var path: String = "/" if slash < 0 else rest.substr(slash)
	if authority.contains("@") or authority.contains("[") or authority.contains(" "):
		return {}  # credentials and IPv6 literals are not supported
	var host: String = authority
	var port: int = 443 if scheme == "https" else 80
	var colon: int = authority.rfind(":")
	if colon >= 0:
		host = authority.substr(0, colon)
		var port_text: String = authority.substr(colon + 1)
		if not port_text.is_valid_int():
			return {}
		port = port_text.to_int()
		if port < 1 or port > 65535:
			return {}
	if host.is_empty():
		return {}
	return {"scheme": scheme, "host": host.to_lower(), "port": port, "path": path, "tls": scheme == "https"}


## https anywhere; http only for 127.0.0.1/localhost (tests).
static func is_allowed_url(url: String) -> bool:
	var parts: Dictionary = parse_url(url)
	if parts.is_empty():
		return false
	return parts["tls"] or LOCAL_HOSTS.has(parts["host"])


## Parsed JSON content of [param path], or [code]null[/code] when missing or unreadable.
static func read_json(path: String) -> Variant:
	if not FileAccess.file_exists(path):
		return null
	var text: String = FileAccess.get_file_as_string(path)
	if text.is_empty():
		return null
	var json: JSON = JSON.new()
	if json.parse(text) != OK:
		return null
	return json.data


## Moves the SDK folder of an older name ([code]user://gamehawk[/code], before 2026-12-07) to [param to] when
## only the old one exists, so the player's consent choice, IDs and offline queue survive the rename. Returns
## true when it moved.
static func migrate_store_dir(from: String, to: String) -> bool:
	if not DirAccess.dir_exists_absolute(from) or DirAccess.dir_exists_absolute(to):
		return false
	DirAccess.make_dir_recursive_absolute(to.get_base_dir())
	return DirAccess.rename_absolute(from, to) == OK


## Writes [param data] as JSON, creating the directory. The file is replaced atomically (temporary
## file + rename), so a process killed mid-write leaves the previous content. Returns false on
## failure (never throws).
static func write_json(path: String, data: Variant) -> bool:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var temp_path: String = path + ".tmp"
	var file: FileAccess = FileAccess.open(temp_path, FileAccess.WRITE)
	if file == null:
		return false
	var stored: bool = file.store_string(JSON.stringify(data, "", true, true))
	file.flush()
	var error: Error = file.get_error() if stored else ERR_FILE_CANT_WRITE
	file.close()
	if error == OK:
		error = DirAccess.rename_absolute(temp_path, path)
	if error != OK:
		DirAccess.remove_absolute(temp_path)
	return error == OK
