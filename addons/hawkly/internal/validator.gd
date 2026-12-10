extends RefCounted
## Validates dev calls with the same rules as the server (C1 §4, §6) before anything is queued.
## Invalid calls are never sent: the caller counts them in [code]health.dropped[/code] as
## [code]invalid[/code].

## Dev names: [code]^[a-z0-9_.:-]{1,64}$[/code] without the reserved [code]_[/code] prefix.
const DEV_NAME_PATTERN: String = "^[a-z0-9.:-][a-z0-9_.:-]{0,63}$"
## Dev props keys: [code]^[a-z0-9_]{1,40}$[/code] without the reserved [code]_[/code] prefix.
const DEV_PROP_KEY_PATTERN: String = "^[a-z0-9][a-z0-9_]{0,39}$"
const RESERVED_PREFIX: String = "_"
const PROP_STRING_MAX_LENGTH: int = 256
const PROGRESS_STATUSES: PackedStringArray = ["start", "complete", "fail"]

static var _name_re: RegEx = RegEx.create_from_string(DEV_NAME_PATTERN)
static var _key_re: RegEx = RegEx.create_from_string(DEV_PROP_KEY_PATTERN)


## Lowercases and checks a dev [param name]. Returns [code]{ name, error }[/code]; [code]error[/code]
## is empty when valid.
static func check_name(name: String) -> Dictionary:
	var normalized: String = name.to_lower()
	if normalized.begins_with(RESERVED_PREFIX):
		return {"name": normalized, "error": "names starting with '_' are reserved"}
	if not _full_match(_name_re, normalized):
		return {"name": normalized, "error": "name must match ^[a-z0-9_.:-]{1,64}$"}
	return {"name": normalized, "error": ""}


## Lowercases keys and checks dev [param props] (flat, at most [param max_props] keys, values String
## up to 256 characters, finite number or bool). Returns [code]{ props, error }[/code] with a copy, so
## later changes by the game never reach the queued event.
static func check_props(props: Dictionary, max_props: int) -> Dictionary:
	if props.size() > max_props:
		return {"props": {}, "error": "props: at most %d keys" % max_props}
	var out: Dictionary = {}
	for raw_key: Variant in props:
		if not (raw_key is String or raw_key is StringName):
			return {"props": {}, "error": "props keys must be strings"}
		var checked_key: Dictionary = check_prop_key(String(raw_key))
		var key: String = checked_key["key"]
		if checked_key["error"] != "":
			return {"props": {}, "error": "props " + checked_key["error"]}
		if out.has(key):
			return {"props": {}, "error": "props key '%s' appears twice after lowercasing" % key}
		var checked: Dictionary = check_prop_value(props[raw_key])
		if checked["error"] != "":
			return {"props": {}, "error": "props '%s': %s" % [key, checked["error"]]}
		out[key] = checked["value"]
	return {"props": out, "error": ""}


## Lowercases and checks one props key (also used by session properties, C1 §3). Returns
## [code]{ key, error }[/code]; [code]error[/code] is empty when valid.
static func check_prop_key(raw_key: String) -> Dictionary:
	var key: String = raw_key.to_lower()
	if key.begins_with(RESERVED_PREFIX):
		return {"key": key, "error": "key '%s': keys starting with '_' are reserved" % key}
	if not _full_match(_key_re, key):
		return {"key": key, "error": "key '%s' must match ^[a-z0-9_]{1,40}$" % key}
	return {"key": key, "error": ""}


## A single props value: String/StringName (at most 256 characters), int, finite float or bool.
static func check_prop_value(value: Variant) -> Dictionary:
	match typeof(value):
		TYPE_STRING, TYPE_STRING_NAME:
			var text: String = String(value)
			if text.length() > PROP_STRING_MAX_LENGTH:
				return {"value": null, "error": "strings are limited to %d characters" % PROP_STRING_MAX_LENGTH}
			return {"value": text, "error": ""}
		TYPE_INT, TYPE_BOOL:
			return {"value": value, "error": ""}
		TYPE_FLOAT:
			if not is_finite(value):
				return {"value": null, "error": "numbers must be finite"}
			return {"value": value, "error": ""}
	return {"value": null, "error": "values must be String, number or bool (got %s)" % type_string(typeof(value))}


## The whole string matches (PCRE's [code]$[/code] also matches before a trailing newline).
static func _full_match(re: RegEx, text: String) -> bool:
	var m: RegExMatch = re.search(text)
	return m != null and m.get_start() == 0 and m.get_end() == text.length()
