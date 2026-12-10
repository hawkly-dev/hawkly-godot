extends RefCounted
## Consent (C1 §7) and player deletion requests (C1 §10, [code]POST /v1/forget[/code]): the files in
## [code]user://hawkly/[/code] and the request format. Stateless; the client owns the state.
## [br][br]
## [code]consent.json[/code] exists only while consent is revoked ([code]{"granted": false}[/code]);
## without it the SDK collects (anonymous collection on by default). [code]forget.json[/code] holds the
## deletion requests not sent yet: after [method Hawkly.forget_me] it is the only player data on disk.

const Ids := preload("ids.gd")
const Util := preload("util.gd")

const CONSENT_FILE: String = "consent.json"
const FORGET_FILE: String = "forget.json"
const CONTRACT_VERSION: int = 1
const STEAM_ID_MAX_LENGTH: int = 32
## Deletion requests kept at most (oldest go first). One per player ever created on this device.
const MAX_FORGET_REQUESTS: int = 16
const QUEUE_FILE_PREFIX: String = "queue-v1-"


static func load_consent(dir: String) -> bool:
	var saved: Variant = Util.read_json(dir.path_join(CONSENT_FILE))
	return not (saved is Dictionary and saved.get("granted") == false)


static func save_consent(dir: String, granted: bool) -> bool:
	var path: String = dir.path_join(CONSENT_FILE)
	if not granted:
		return Util.write_json(path, {"granted": false})
	if FileAccess.file_exists(path):
		return DirAccess.remove_absolute(path) == OK
	return true


## Pending deletion requests: [code]{ player_id, steam_id }[/code] ([code]steam_id[/code] String or null).
static func load_forgets(dir: String) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	var saved: Variant = Util.read_json(dir.path_join(FORGET_FILE))
	if not saved is Dictionary or not saved.get("requests") is Array:
		return out
	for request: Variant in saved["requests"]:
		if not request is Dictionary:
			continue
		var player: Variant = request.get("player_id")
		var steam: Variant = request.get("steam_id")
		if player is String and Ids.is_valid(player, Ids.PLAYER_PREFIX) and (steam == null or is_valid_steam_id(steam)):
			out.append({"player_id": player, "steam_id": steam})
	while out.size() > MAX_FORGET_REQUESTS:
		out.pop_front()
	return out


static func save_forgets(dir: String, requests: Array[Dictionary]) -> bool:
	var path: String = dir.path_join(FORGET_FILE)
	if requests.is_empty():
		return DirAccess.remove_absolute(path) == OK if FileAccess.file_exists(path) else true
	return Util.write_json(path, {"requests": requests})


## C1 [code]steam_id[/code]: 1 to 32 characters.
static func is_valid_steam_id(value: Variant) -> bool:
	return value is String and not (value as String).is_empty() and (value as String).length() <= STEAM_ID_MAX_LENGTH


## [code]POST /v1/forget[/code] lives on the same Function URL as the batch: the
## [code]ingest_url[/code] with [code]/v1/batch[/code] replaced by [code]/v1/forget[/code] (any other
## path is replaced whole). Empty when the URL cannot be parsed.
static func forget_url(ingest_url: String) -> String:
	var parts: Dictionary = Util.parse_url(ingest_url)
	if parts.is_empty():
		return ""
	if ingest_url.ends_with("/v1/batch"):
		return ingest_url.trim_suffix("/v1/batch") + "/v1/forget"
	var default_port: int = 443 if parts["tls"] else 80
	var authority: String = parts["host"] if parts["port"] == default_port else "%s:%d" % [parts["host"], parts["port"]]
	return "%s://%s/v1/forget" % [parts["scheme"], authority]


## JSON body of one attempt ([code]sent_at[/code] stamped per attempt).
static func forget_body(request: Dictionary, sent_at: int) -> PackedByteArray:
	var body: Dictionary = {
		"v": CONTRACT_VERSION, "player_id": request["player_id"], "steam_id": request.get("steam_id"), "sent_at": sent_at
	}
	return JSON.stringify(body, "", false, true).to_utf8_buffer()


## Removes the offline queue files of other scopes (another config URL or key used this directory).
## The current scope's files are removed by the queue worker, which may be writing them.
static func remove_other_queues(dir: String, current_prefix: String) -> void:
	if not DirAccess.dir_exists_absolute(dir):
		return
	for name: String in DirAccess.get_files_at(dir):
		if name.begins_with(QUEUE_FILE_PREFIX) and not name.begins_with(current_prefix):
			DirAccess.remove_absolute(dir.path_join(name))
