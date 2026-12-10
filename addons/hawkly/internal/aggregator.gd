extends RefCounted
## [code]agg[/code] events (C1 §5.1) and the dedupe window (C2 [code]limits.dedupe_window_ms[/code]).
## [br][br]
## One [code]agg[/code] per reason + name + props combination, per batch. The client pushes it into the
## buffer at the first occurrence (that reserves its [code]seq[/code] and keeps the batch ordered by
## [code]seq[/code]) and later occurrences update it in place, O(1). Closing the batch closes every open
## [code]agg[/code]; activity after that opens new ones in the next batch. At most
## [constant MAX_COMBOS_PER_NAME] props combinations per name and batch: the rest share one
## [code]agg[/code] with props [code]{"_other": true}[/code].
## [br][br]
## Dedupe: an occurrence identical to the previous one (same type, name, props and, for a metric,
## value) less than [code]dedupe_window_ms[/code] after it becomes part of an [code]agg[/code] with
## reason [code]dedupe[/code]. The window slides: a loop that keeps repeating stays deduped.

## Mirrors AGG_MAX_COMBOS_PER_NAME in packages/contracts (batch.ts).
const MAX_COMBOS_PER_NAME: int = 20
const OTHER_PROPS: Dictionary = {"_other": true}
## Room reserved in [code]max_event_bytes[/code] and in the batch size for the agg-only fields
## (reason, count, t_first, t_last, sum, min, max at their longest). An occurrence that does not fit
## with it is never aggregated.
const RESERVE_BYTES: int = 200
const COUNT_MAX: int = 4294967295
## Identities remembered by the dedupe window before it starts over.
const DEDUPE_MAX_KEYS: int = 4096

var _open: Dictionary = {}  # agg key -> agg event (in the current buffer)
var _combos: Dictionary = {}  # reason\ntype\nname -> props combinations open in this batch
var _last_seen: Dictionary = {}  # dedupe identity -> ticks of the last occurrence


## Dedupe check for [param event] at [param now_ticks]; always records the occurrence.
func is_repeat(event: Dictionary, now_ticks: int, window_ms: int) -> bool:
	var identity: String = _identity(event)
	var last: Variant = _last_seen.get(identity)
	if last == null and _last_seen.size() >= DEDUPE_MAX_KEYS:
		_last_seen = {}
	_last_seen[identity] = now_ticks
	return last != null and now_ticks - int(last) < window_ms


## Where [param event] goes: [code]{ key, group, props }[/code]. [code]props[/code] is the
## [code]_other[/code] overflow when the name already has its combinations in this batch.
func target(reason: String, event: Dictionary) -> Dictionary:
	var group: String = "%s\n%s\n%s" % [reason, event["type"], event["name"]]
	var props: Dictionary = event.get("props", {})
	var key: String = group + "\n" + _props_key(props)
	if not _open.has(key) and int(_combos.get(group, 0)) >= MAX_COMBOS_PER_NAME:
		props = OTHER_PROPS
		key = group + "\n" + _props_key(props)
	return {"key": key, "group": group, "props": props}


## The agg open for [param key] in this batch, or an empty dictionary.
func open_agg(key: String) -> Dictionary:
	return _open.get(key, {})


func register(where: Dictionary, agg: Dictionary) -> void:
	if not _open.has(where["key"]) and where["props"] != OTHER_PROPS:
		_combos[where["group"]] = int(_combos.get(where["group"], 0)) + 1
	_open[where["key"]] = agg


## The batch was closed (flushed or dropped): every open agg is final.
func close_batch() -> void:
	_open = {}
	_combos = {}


## Forgets the dedupe window too (queue dropped, consent revoked).
func reset() -> void:
	close_batch()
	_last_seen = {}


## New agg from its first occurrence [param event] (keeps its seq, t, scene and w).
static func create(event: Dictionary, reason: String, props: Dictionary) -> Dictionary:
	var t: int = int(event["t"])
	var agg: Dictionary = {
		"type": "agg", "seq": event["seq"], "t": t, "scene": event["scene"], "name": event["name"],
		"reason": reason, "count": 1, "t_first": t, "t_last": t,
	}
	if not props.is_empty():
		agg["props"] = props.duplicate()
	if event.has("w"):
		agg["w"] = event["w"]
	if event["type"] == "metric":
		agg["sum"] = float(event["value"])
		agg["min"] = event["value"]
		agg["max"] = event["value"]
	return agg


## Adds [param event] to [param agg]. False when the agg cannot take it (count at UInt32 max or the
## sum would stop being finite): the caller opens a new agg.
static func merge(agg: Dictionary, event: Dictionary) -> bool:
	if int(agg["count"]) >= COUNT_MAX:
		return false
	if agg.has("sum"):
		var value: float = event["value"]
		var total: float = float(agg["sum"]) + value
		if not is_finite(total):
			return false
		agg["sum"] = total
		if value < float(agg["min"]):
			agg["min"] = value
		if value > float(agg["max"]):
			agg["max"] = value
	agg["count"] = int(agg["count"]) + 1
	agg["t_last"] = maxi(int(agg["t_last"]), int(event["t"]))
	return true


static func _identity(event: Dictionary) -> String:
	var value: String = _json(event["value"]) if event.has("value") else ""
	return "%s\n%s\n%s\n%s" % [event["type"], event["name"], _props_key(event.get("props", {})), value]


static func _props_key(props: Dictionary) -> String:
	return JSON.stringify(props, "", true, true) if not props.is_empty() else ""


static func _json(value: Variant) -> String:
	return JSON.stringify(value, "", false, true)
