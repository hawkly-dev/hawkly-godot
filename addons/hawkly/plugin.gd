@tool
extends EditorPlugin
## Editor side of the Hawkly addon: registers the [code]Hawkly[/code] autoload, the
## [code]hawkly/*[/code] project settings and the Hawkly tab of the Debugger panel (event volume of a
## debug run).

const AUTOLOAD_NAME: String = "Hawkly"
const AUTOLOAD_PATH: String = "res://addons/hawkly/hawkly.gd"
const SDK := preload("res://addons/hawkly/hawkly.gd")
const DebuggerPlugin := preload("res://addons/hawkly/editor/debugger_plugin.gd")

var _debugger: DebuggerPlugin = null


func _enable_plugin() -> void:
	add_autoload_singleton(AUTOLOAD_NAME, AUTOLOAD_PATH)


func _disable_plugin() -> void:
	# Settings stay in project.godot so the public key and config URL survive disabling the plugin.
	remove_autoload_singleton(AUTOLOAD_NAME)


func _enter_tree() -> void:
	_add_setting(SDK.SETTING_ENABLED, true, TYPE_BOOL, PROPERTY_HINT_NONE, "")
	_add_setting(SDK.SETTING_PUBLIC_KEY, "", TYPE_STRING, PROPERTY_HINT_PLACEHOLDER_TEXT, "gh_pk_...")
	_add_setting(SDK.SETTING_CONFIG_URL, "", TYPE_STRING, PROPERTY_HINT_PLACEHOLDER_TEXT, "https://...")
	_debugger = DebuggerPlugin.new()
	add_debugger_plugin(_debugger)


func _exit_tree() -> void:
	if _debugger != null:
		remove_debugger_plugin(_debugger)
		_debugger = null


func _add_setting(setting: String, default_value: Variant, type: Variant.Type, hint: PropertyHint, hint_string: String) -> void:
	if not ProjectSettings.has_setting(setting):
		ProjectSettings.set_setting(setting, default_value)
	ProjectSettings.set_initial_value(setting, default_value)
	ProjectSettings.set_as_basic(setting, true)
	ProjectSettings.add_property_info({
		"name": setting,
		"type": type,
		"hint": hint,
		"hint_string": hint_string,
	})
