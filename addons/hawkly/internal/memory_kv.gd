extends RefCounted
## Key-value store in memory, for [code]storage.gd[/code]: the Web fallback when the browser blocks
## [code]localStorage[/code] (the SDK still works, but nothing outlives the page), and the store of the
## headless tests of the Web mode.

var items: Dictionary[String, String] = {}
## Writes fail while true (tests: a full or blocked store).
var fail_writes: bool = false


func get_item(key: String) -> Variant:
	return items.get(key)


func set_item(key: String, value: String) -> bool:
	if fail_writes:
		return false
	items[key] = value
	return true


func remove_item(key: String) -> void:
	items.erase(key)


func keys(prefix: String) -> PackedStringArray:
	var out: PackedStringArray = []
	for key: String in items:
		if key.begins_with(prefix):
			out.append(key)
	return out
