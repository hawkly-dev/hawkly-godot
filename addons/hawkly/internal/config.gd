extends RefCounted
## C2 config: request headers, response validation, the effective values the SDK runs with and the
## copy saved in [code]user://hawkly/config.json[/code].

const Defaults := preload("defaults.gd")
const Rules := preload("rules.gd")
const Util := preload("util.gd")

const CONTRACT_VERSION: int = 1
const SALT_MAX_LENGTH: int = 128
const SECTIONS: PackedStringArray = ["flush", "limits", "session", "perf"]


## [code]{config_url}/v1/config?v=1&sdk=<version>[/code].
static func request_url(config_url: String, sdk_version: String) -> String:
	return "%s/v1/config?v=%d&sdk=%s" % [config_url.trim_suffix("/"), CONTRACT_VERSION, sdk_version.uri_encode()]


## Returns an empty string when [param body] is a config this SDK can apply, else the reason.
## Mirrors the fields of [code]config.v1.schema.json[/code] the SDK reads; extra fields and unknown
## rule actions are ignored (C2 §5).
static func validate(body: Variant) -> String:
	if not body is Dictionary:
		return "not an object"
	var c: Dictionary = body
	if not _is_number(c.get("v")) or int(c["v"]) != CONTRACT_VERSION:
		return "unsupported v"
	if not c.get("rev") is String or (c["rev"] as String).is_empty():
		return "missing rev"
	if not _is_positive_int(c.get("ttl_s")):
		return "invalid ttl_s"
	if not c.get("enabled") is bool:
		return "invalid enabled"
	if not c.get("ingest_url") is String or not Util.is_allowed_url(c["ingest_url"]):
		return "invalid ingest_url (https only; http only for localhost)"
	for section: String in SECTIONS:
		if not c.get(section) is Dictionary:
			return "missing " + section
		var defaults: Dictionary = Defaults.VALUES[section]
		for key: String in defaults:
			var value: Variant = (c[section] as Dictionary).get(key)
			var ok: bool = _is_int(value) and int(value) >= 0 if key == "dedupe_window_ms" else _is_positive_int(value)
			if not ok:
				return "invalid %s.%s" % [section, key]
	if c.has("builds_disabled") and not c["builds_disabled"] is Array:
		return "invalid builds_disabled"
	if c.has("sampling"):
		var sampling: Variant = c["sampling"]
		if not sampling is Dictionary:
			return "invalid sampling"
		var rate: Variant = sampling.get("player_rate")
		var salt: Variant = sampling.get("salt")
		if not _is_number(rate) or not is_finite(float(rate)) or float(rate) < 0.0 or float(rate) > 1.0:
			return "invalid sampling.player_rate"
		if not salt is String or (salt as String).is_empty() or (salt as String).length() > SALT_MAX_LENGTH:
			return "invalid sampling.salt"
	if c.has("rules"):
		if not c["rules"] is Array:
			return "invalid rules"
		for rule: Variant in c["rules"]:
			if not Rules.is_valid(rule):
				return "invalid rule %s" % JSON.stringify(rule)
	return ""


## Built-in defaults overridden by [param config] (a validated C2 body, or empty before the first
## config). Numbers come back as int.
static func effective(config: Dictionary) -> Dictionary:
	var out: Dictionary = {"ttl_s": int(config.get("ttl_s", Defaults.VALUES["ttl_s"]))}
	for section: String in SECTIONS:
		var defaults: Dictionary = Defaults.VALUES[section]
		var given: Dictionary = config.get(section, {})
		var merged: Dictionary = {}
		for key: String in defaults:
			merged[key] = int(given.get(key, defaults[key]))
		out[section] = merged
	return out


## C2 §6: collection is on only when the game is enabled and this build is not in builds_disabled.
static func is_collecting_allowed(config: Dictionary, build_version: String) -> bool:
	if config.is_empty():
		return true  # no config yet: collect with the defaults, send later (C2 §7)
	if not config.get("enabled", true):
		return false
	var disabled: Variant = config.get("builds_disabled", [])
	return not (disabled is Array and (disabled as Array).has(build_version))


static func _is_number(value: Variant) -> bool:
	return value is int or value is float


static func _is_int(value: Variant) -> bool:
	return value is int or (value is float and is_finite(value) and value == floorf(value))


static func _is_positive_int(value: Variant) -> bool:
	return _is_int(value) and int(value) >= 1
