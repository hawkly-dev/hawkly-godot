extends RefCounted
## Builds the C1 batch: envelope, device/build info, scene paths and the gzip body.

const CONTRACT_VERSION: int = 1
## Reserved [code]seq[/code] values (C1 §4.1).
const SEQ_SESSION_START: int = 0
const SEQ_SESSION_END: int = 4294967295
const SEQ_MAX_REGULAR: int = 4294967294
const UINT16_MAX: int = 65535
const UINT32_MAX: int = 4294967295
const SCENE_MAX_LENGTH: int = 128
const DROPPED_NAME_MAX_LENGTH: int = 128
const GPU_MAX_LENGTH: int = 64
const TEXT_MAX_LENGTH: int = 64


## Godot scene path as C1 [code]scene[/code]: relative, without [code]res://[/code] and extension,
## at most 128 characters ([code]res://levels/level_3.tscn[/code] → [code]levels/level_3[/code]).
## Empty when unknown.
static func scene_path(resource_path: String) -> String:
	if resource_path.is_empty():
		return ""
	var path: String = resource_path.trim_prefix("res://")
	path = path.get_basename() if not path.get_extension().is_empty() else path
	return path.left(SCENE_MAX_LENGTH)


## [code]build[/code] block. [code]debug[/code] always comes from [method OS.is_debug_build].
static func build_info() -> Dictionary:
	var version: String = str(ProjectSettings.get_setting("application/config/version", "")).strip_edges()
	var engine: Dictionary = Engine.get_version_info()
	return {
		"version": version.left(TEXT_MAX_LENGTH) if not version.is_empty() else "unknown",
		"engine": "%d.%d.%d" % [engine["major"], engine["minor"], engine["patch"]],
		"debug": OS.is_debug_build(),
	}


## [code]device[/code] block, rounded so it does not become a fingerprint; unknown fields are left
## out. Must run on the main thread (DisplayServer, RenderingServer).
static func device_info() -> Dictionary:
	var device: Dictionary = {}
	device["os"] = OS.get_name().left(TEXT_MAX_LENGTH)
	var os_version: String = OS.get_version_alias()
	if os_version.is_empty():
		os_version = OS.get_version()
	if OS.has_feature("web"):
		os_version = web_platform()  # os is "Web"; the browser's system is what tells players apart
	if not os_version.is_empty():
		device["os_version"] = os_version.left(TEXT_MAX_LENGTH)
	var locale: String = OS.get_locale()
	if not locale.is_empty():
		device["locale"] = locale.left(32)
	var screen: Vector2i = DisplayServer.screen_get_size()
	if screen.x > 0 and screen.y > 0:
		device["screen"] = "%dx%d" % [screen.x, screen.y]
	# C1 §3: the device model stays empty on desktop (motherboard names would identify players).
	device["model"] = OS.get_model_name().left(TEXT_MAX_LENGTH) if OS.has_feature("mobile") else ""
	var gpu: String = RenderingServer.get_video_adapter_name().strip_edges()
	if not gpu.is_empty():
		device["gpu"] = gpu.left(GPU_MAX_LENGTH)
	var physical: int = int(OS.get_memory_info().get("physical", -1))
	if physical > 0:
		device["ram_gb"] = clampi(roundi(physical / 1073741824.0), 0, UINT16_MAX)
	var cores: int = OS.get_processor_count()
	if cores > 0:
		device["cpu_cores"] = clampi(cores, 0, UINT16_MAX)
	return device


## Web export: the system the browser runs on (from its user agent), "" when unknown.
static func web_platform() -> String:
	for pair: Array in [["web_android", "Android"], ["web_ios", "iOS"], ["web_windows", "Windows"], ["web_macos", "macOS"], ["web_linuxbsd", "Linux"]]:
		if OS.has_feature(pair[0]):
			return pair[1]
	return ""


## The envelope around [param events]. [code]sent_at[/code] and [code]config_rev[/code] are stamped
## again on every send attempt ([method stamp]).
## [code]steam_id[/code] goes in only when the game set one (absent = null in C1).
## [code]session_props[/code] (C1 §3): a copy of the session properties when the batch is made, left out
## when there are none (the session_end rebuilt after a crash never has them).
static func envelope(context: Dictionary, events: Array[Dictionary], dropped: Array[Dictionary], session_props: Dictionary = {}) -> Dictionary:
	var out: Dictionary = {
		"v": CONTRACT_VERSION,
		"sent_at": 0,
		"sdk": context["sdk"],
		"build": context["build"],
		"device": context["device"],
		"player_id": context["player_id"],
		"session_id": context["session_id"],
		"session_index": context["session_index"],
		"config_rev": "",
		"events": events,
		"health": health(dropped),
	}
	if context.get("steam_id") is String:
		out["steam_id"] = context["steam_id"]
	if not session_props.is_empty():
		out["session_props"] = session_props.duplicate()
	return out


## The client fills the current queue counters when it sends the batch.
static func health(dropped: Array[Dictionary]) -> Dictionary:
	return {"queue_bytes": 0, "queue_batches": 0, "oldest_age_s": 0, "retries": 0, "dropped": dropped}


## Copy of [param batch] ready for one send attempt.
static func stamp(batch: Dictionary, sent_at: int, config_rev: String) -> Dictionary:
	var copy: Dictionary = batch.duplicate(true)
	copy["sent_at"] = sent_at
	copy["config_rev"] = config_rev
	return copy


## JSON size in bytes of one event, as the server measures [code]max_event_bytes[/code].
static func event_bytes(event: Dictionary) -> int:
	return to_json(event).to_utf8_buffer().size()


static func to_json(value: Variant) -> String:
	return JSON.stringify(value, "", false, true)


## Request body: JSON compressed with gzip ([code]Content-Encoding: gzip[/code], C1 §2).
static func encode(batch: Dictionary) -> PackedByteArray:
	return to_json(batch).to_utf8_buffer().compress(FileAccess.COMPRESSION_GZIP)


## Inverse of [method encode]; used by tests.
static func decode(body: PackedByteArray) -> Variant:
	var raw: PackedByteArray = body.decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP)
	var json: JSON = JSON.new()
	return json.data if json.parse(raw.get_string_from_utf8()) == OK else null
