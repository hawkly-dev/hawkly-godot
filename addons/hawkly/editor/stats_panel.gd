@tool
extends MarginContainer
## The "Hawkly" tab of the Debugger panel: events per minute of the session in progress and a short projection
## per hour played, from [code][session_id, rows queued, active ms][/code] (hawkly.gd). Rows are what the usage
## counts (an [code]agg[/code] is one); the rate uses active time, so pauses and idle time do not dilute it.

## Below this much play the rate is too noisy to project.
const MIN_ACTIVE_MS: int = 60000

var _status: Label
var _rate: Label
var _projection: Label


func _init() -> void:
	for side: String in ["left", "right", "top", "bottom"]:
		add_theme_constant_override("margin_" + side, 12)
	var column: VBoxContainer = VBoxContainer.new()
	column.add_theme_constant_override("separation", 6)
	add_child(column)
	_status = _label(column)
	_rate = _label(column)
	_rate.add_theme_font_size_override("font_size", 22)
	_projection = _label(column)
	_show_idle("Run the game from the editor to see its event volume.")


func on_started() -> void:
	_show_idle("Waiting for the first session…")


func on_stopped() -> void:
	if _rate.text.is_empty():
		_show_idle("Run the game from the editor to see its event volume.")
	else:
		_status.text = "Last run"


func show_stats(data: Array) -> void:
	if data.size() < 3:
		return
	var events: int = int(data[1])
	var active_ms: int = int(data[2])
	if str(data[0]).is_empty():
		_show_idle("No session open (timed out, no consent or collection off).")
		return
	_status.text = "Session in progress · %s played · %s events" % [_duration(active_ms), _group(events)]
	if active_ms < MIN_ACTIVE_MS:
		_rate.text = "Measuring…"
		_projection.text = "The projection appears after a minute of play."
		return
	var per_minute: float = events * 60000.0 / active_ms
	_rate.text = "%s events per minute" % _group(roundi(per_minute))
	_projection.text = "≈ %s events per hour played" % _group(_two_significant(roundi(per_minute * 60.0)))


func _show_idle(message: String) -> void:
	_status.text = message
	_rate.text = ""
	_projection.text = ""


func _label(parent: Control) -> Label:
	var label: Label = Label.new()
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	parent.add_child(label)
	return label


static func _duration(ms: int) -> String:
	var minutes: int = ms / 60000
	return "%d min" % minutes if minutes > 0 else "%d s" % (ms / 1000)


## A projection is an estimate: 2,863 → 2,900.
static func _two_significant(value: int) -> int:
	var step: int = 1
	while value / step >= 100:
		step *= 10
	return roundi(float(value) / step) * step


static func _group(value: int) -> String:
	var digits: String = str(absi(value))
	var out: String = ""
	while digits.length() > 3:
		out = "," + digits.right(3) + out
		digits = digits.left(digits.length() - 3)
	return ("-" if value < 0 else "") + digits + out
