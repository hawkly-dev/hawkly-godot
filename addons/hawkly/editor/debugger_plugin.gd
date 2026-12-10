@tool
extends EditorDebuggerPlugin
## Adds a "Hawkly" tab to the editor's Debugger panel. The game sends its stats only while a debug build runs
## from the editor ([code]hawkly.gd[/code], [code]hawkly:stats[/code]); release builds send nothing.

const StatsPanel := preload("stats_panel.gd")
const PREFIX: String = "hawkly"
const STATS_MESSAGE: String = "hawkly:stats"

var _panels: Dictionary = {}  # debugger session id -> StatsPanel


func _has_capture(prefix: String) -> bool:
	return prefix == PREFIX


func _capture(message: String, data: Array, session_id: int) -> bool:
	if message != STATS_MESSAGE:
		return false
	var panel: StatsPanel = _panels.get(session_id)
	if panel != null:
		panel.show_stats(data)
	return true


func _setup_session(session_id: int) -> void:
	var panel: StatsPanel = StatsPanel.new()
	panel.name = "Hawkly"
	_panels[session_id] = panel
	var session: EditorDebuggerSession = get_session(session_id)
	session.started.connect(panel.on_started)
	session.stopped.connect(panel.on_stopped)
	session.add_session_tab(panel)
