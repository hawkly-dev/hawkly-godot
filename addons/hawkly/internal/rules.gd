extends RefCounted
## Dev rules from the config (C2 §5): [code]aggregate[/code], [code]cap_session[/code] and
## [code]off[/code]. [code]match[/code] is an exact name or a prefix ending in [code]*[/code]; the first
## matching rule wins. A rule with an unknown action is skipped (only that rule). Essential events
## and the new-player marker ([code]_new_player[/code]) ignore rules; the [code]_progress[/code] and
## [code]_economy[/code] shortcuts are dev events and accept them.
## [br][br]
## [code]cap_session[/code] counts per event name and per session: with [code]item_*[/code] and
## [code]max: 200[/code], [code]item_pickup[/code] and [code]item_drop[/code] get 200 each.

const ESSENTIAL_TYPES: PackedStringArray = ["session_start", "session_end", "scene", "error", "perf"]
## Dev-type events sent by the SDK itself that skip rules, dedupe and rate limit (C1 §5).
const MARKER_NAMES: PackedStringArray = ["_new_player"]
const ACTIONS: PackedStringArray = ["aggregate", "cap_session", "off"]
const MATCH_PATTERN: String = "^[a-z0-9_.:-]{1,64}\\*?$"
## Names remembered by the lookup cache before it starts over (dynamic names never grow it forever).
const CACHE_MAX_NAMES: int = 1024

static var _match_re: RegEx = RegEx.create_from_string(MATCH_PATTERN)

var _rules: Array[Dictionary] = []  # known rules in order: { match, prefix, action, max }
var _by_name: Dictionary = {}  # name -> rule ({} = no rule)
var _cap_counts: Dictionary = {}  # name -> occurrences accepted in this session


static func is_essential(type: String) -> bool:
	return ESSENTIAL_TYPES.has(type)


## True when [param rule] passes C2 validation: a known action with bad fields invalidates the
## whole config; an unknown action only needs [code]match[/code] and is skipped later.
static func is_valid(rule: Variant) -> bool:
	if not rule is Dictionary:
		return false
	var match_text: Variant = rule.get("match")
	var action: Variant = rule.get("action")
	if not match_text is String or not action is String:
		return false
	var m: RegExMatch = _match_re.search(match_text)
	if m == null or m.get_end() != (match_text as String).length():
		return false
	if action == "cap_session":
		var max_value: Variant = rule.get("max")
		return (max_value is int or (max_value is float and is_finite(max_value) and max_value == floorf(max_value))) and max_value >= 1
	return true


## Replaces the rules with the config's [code]rules[/code] (already validated). Cap counters stay:
## a new config in the middle of a session does not reset them.
func load_rules(rules: Variant) -> void:
	_rules = []
	_by_name = {}
	if not rules is Array:
		return
	for rule: Variant in rules:
		if not is_valid(rule) or not ACTIONS.has(rule["action"]):
			continue
		var match_text: String = rule["match"]
		_rules.append({
			"match": match_text.trim_suffix("*"),
			"prefix": match_text.ends_with("*"),
			"action": rule["action"],
			"max": int(rule.get("max", 0)),
		})


## The first rule matching [param name], or an empty dictionary.
func find(name: String) -> Dictionary:
	if _rules.is_empty():
		return {}
	if _by_name.has(name):
		return _by_name[name]
	var found: Dictionary = {}
	for rule: Dictionary in _rules:
		if name == rule["match"] or (rule["prefix"] and name.begins_with(rule["match"])):
			found = rule
			break
	if _by_name.size() >= CACHE_MAX_NAMES:
		_by_name = {}
	_by_name[name] = found
	return found


## [code]cap_session[/code]: the session already accepted [code]max[/code] occurrences of [param name].
func cap_reached(name: String, rule: Dictionary) -> bool:
	return rule.get("action") == "cap_session" and int(_cap_counts.get(name, 0)) >= int(rule["max"])


## Counts an accepted occurrence (sent alone or merged into an [code]agg[/code]) for a capped name.
func accepted(name: String, rule: Dictionary) -> void:
	if rule.get("action") == "cap_session":
		_cap_counts[name] = int(_cap_counts.get(name, 0)) + 1


func reset_session() -> void:
	_cap_counts = {}
