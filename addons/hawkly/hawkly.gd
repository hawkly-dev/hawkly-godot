extends Node
## Hawkly analytics SDK for Godot. Registered as the autoload singleton [code]Hawkly[/code].
##
## Public API from contracts C1 ([code]POST /v1/batch[/code]) and C2 ([code]GET /v1/config[/code])
## in the Hawkly monorepo ([code]docs/contracts.md[/code]).
## [br][br]
## Supports sessions (launch/resume; quit, idle, background and the session_end rebuilt after a crash),
## the automatic [code]scene[/code], [code]perf[/code] and [code]error[/code] events (errors need Godot
## 4.5+), [code]event[/code], [code]metric[/code], the [code]progress[/code]/[code]earn[/code]/[code]spend[/code]
## shortcuts, a persistent offline queue, dev rules, [code]agg[/code], dedupe, the per-player rate limit,
## player sampling, consent, [code]forget_me[/code] and the Steam ID.
## [br][br]
## Rules every implementation must keep: never block or crash the game, nothing heavy on the
## main thread, HTTP off the main thread (native: a worker thread; Web: the browser's fetch, with the
## batch gzipped by the browser, so the Web export needs no thread support).

const Client := preload("internal/client.gd")
const Batch := preload("internal/batch.gd")
const Util := preload("internal/util.gd")
const Errors := preload("internal/errors.gd")
const MemoryKV := preload("internal/memory_kv.gd")
const Storage := preload("internal/storage.gd")
const Web := preload("internal/web.gd")
const WebTransport := preload("internal/web_transport.gd")

const SDK_NAME: String = "godot-gdscript"
const SDK_VERSION: String = "0.3.0"

## Where the SDK keeps its files; the addon was called GameHawk before 2026-12-07 (data moved on first launch).
const STORE_DIR: String = "user://hawkly"
const LEGACY_STORE_DIR: String = "user://gamehawk"

const SETTING_ENABLED: String = "hawkly/enabled"
const SETTING_PUBLIC_KEY: String = "hawkly/public_key"
const SETTING_CONFIG_URL: String = "hawkly/config_url"
## Environment variables that override the settings (keys never go into the repository).
const ENV_CONFIG_URL: String = "HAWKLY_CONFIG_URL"
const ENV_PUBLIC_KEY: String = "HAWKLY_PUBLIC_KEY"
## Test-only user argument (after [code]--[/code]) that opens a session in a headless run.
const ARG_ALLOW_HEADLESS: String = "--hawkly-allow-headless"
## How long quitting may wait for the last batch (session_end) to be sent. Debug builds wait longer: a fresh TLS
## connection plus a periodic batch still in flight can take more than 2 s, and debug runs drive the e2e test.
const QUIT_FLUSH_TIMEOUT_MS: int = 2000
const QUIT_FLUSH_TIMEOUT_DEBUG_MS: int = 5000

## Editor panel (plugin.gd, editor/debugger_plugin.gd): stats sent once a second, only by debug builds run
## from the editor ([method EngineDebugger.is_active]).
const DEBUGGER_STATS_MESSAGE: String = "hawkly:stats"
const DEBUGGER_STATS_INTERVAL_MS: int = 1000

## Valid values for [param status] in [method progress].
const PROGRESS_STATUSES: PackedStringArray = ["start", "complete", "fail"]

var _enabled: bool = true
var _public_key: String = ""
var _config_url: String = ""
var _client: Client = null
var _scene_id: int = 0
# Scene the game named with set_scene() (a weak reference: the game frees its levels); null = current_scene.
var _scene_override: WeakRef = null
var _last_frame_usec: int = 0
var _error_logger: Object = null  # Logger built by Errors.create_logger(), Godot 4.5+
var _debugger_stats_due_ms: int = -1  # -1 = no editor panel (release build or not run from the editor)
# Web export: the page script, and what makes the player "in focus" there (visible tab and focused canvas).
var _web: Web = null
var _web_transport: WebTransport = null
var _page_visible: bool = true
var _window_focused: bool = true
var _web_focused: bool = true


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS  # keep sending while the game is paused
	set_process(false)
	_enabled = ProjectSettings.get_setting(SETTING_ENABLED, true)
	_public_key = _setting_or_env(SETTING_PUBLIC_KEY, ENV_PUBLIC_KEY)
	_config_url = _setting_or_env(SETTING_CONFIG_URL, ENV_CONFIG_URL)
	if not _enabled:
		return
	if DisplayServer.get_name() == "headless" and not OS.get_cmdline_user_args().has(ARG_ALLOW_HEADLESS):
		# C1 §1: headless builds (dedicated servers, CI) never open a session.
		return
	if _public_key.is_empty() or not Util.is_allowed_url(_config_url):
		if OS.is_debug_build():
			push_warning(
				"Hawkly is off: set %s (https) and %s in the project settings (or %s / %s)."
				% [SETTING_CONFIG_URL, SETTING_PUBLIC_KEY, ENV_CONFIG_URL, ENV_PUBLIC_KEY]
			)
		return
	Util.clock_offset_ms = Util.clock_offset_from_args(OS.get_cmdline_user_args(), OS.is_debug_build())
	if Util.clock_offset_ms != 0:
		print("Hawkly: wall clock shifted by %d ms (test argument)." % Util.clock_offset_ms)
	var context: Dictionary = {
		"sdk": {"name": SDK_NAME, "version": SDK_VERSION},
		"build": Batch.build_info(),
		"device": Batch.device_info(),
	}
	var transport: WebTransport = null
	if OS.has_feature("web"):
		_web = Web.new(_web_namespace())
		if not _web.available():
			_web = null
			return
		if not _web.persistent() and OS.is_debug_build():
			push_warning("Hawkly: the browser blocks localStorage here; the offline queue only lasts while the page is open.")
		Storage.use_kv(_web if _web.persistent() else MemoryKV.new())
		transport = WebTransport.new(_web)
	else:
		# Data of the addon's former name (consent choice, IDs, offline queue) moves to the new folder.
		Util.migrate_store_dir(LEGACY_STORE_DIR, STORE_DIR)
	var client: Client = Client.new(_config_url, _public_key, context, OS.is_debug_build(), STORE_DIR, transport)
	client.web_mode = _web != null
	if not client.start():
		return
	_client = client
	if _web != null:
		_web.on_page = _on_web_page
		transport.on_result_ready = _on_web_result_ready
		_web_transport = transport
		_page_visible = _web.visible()
		transport.keepalive = not _page_visible
		_update_web_focus()
	get_tree().root.window_input.connect(_on_window_input)
	_install_error_logger()
	if OS.is_debug_build() and EngineDebugger.is_active():
		_debugger_stats_due_ms = 0
	set_process(true)


func _process(_delta: float) -> void:
	if _client == null:
		return
	# Real frame time (delta is scaled by Engine.time_scale): perf reads the frame rate the player sees.
	var now_usec: int = Time.get_ticks_usec()
	if _last_frame_usec > 0:
		_client.on_frame((now_usec - _last_frame_usec) / 1000.0)
	_last_frame_usec = now_usec
	_refresh_scene()
	_client.tick()
	if _debugger_stats_due_ms >= 0:
		_send_debugger_stats()


func _notification(what: int) -> void:
	match what:
		NOTIFICATION_WM_CLOSE_REQUEST, NOTIFICATION_PREDELETE:
			_close()
		NOTIFICATION_WM_WINDOW_FOCUS_IN, NOTIFICATION_WM_WINDOW_FOCUS_OUT:
			# Web: the canvas focus is the only focus signal (no APPLICATION_FOCUS_* in a browser).
			if _web != null:
				_window_focused = what == NOTIFICATION_WM_WINDOW_FOCUS_IN
				_update_web_focus()
		NOTIFICATION_APPLICATION_FOCUS_IN, NOTIFICATION_APPLICATION_RESUMED:
			if _client != null:
				_client.on_focus(true)
		NOTIFICATION_APPLICATION_FOCUS_OUT, NOTIFICATION_APPLICATION_PAUSED:
			# Mobile: a paused app may be killed; the session ticket (saved here) covers it.
			if _client != null:
				_client.on_focus(false)


func _exit_tree() -> void:
	# get_tree().quit() (and the end of a run) arrive here; the close button arrives first as
	# NOTIFICATION_WM_CLOSE_REQUEST. Closing is idempotent.
	_close()


## Records that something happened (C1 type [code]event[/code]).
## [br][br]
## [param name] must match [code]^[a-z0-9_.:-]{1,64}$[/code] (the SDK lowercases it); names starting
## with [code]_[/code] are reserved. [param props] is a flat dictionary of dimensions used to filter
## and group: keys match [code]^[a-z0-9_]{1,40}$[/code], values are String (up to 256 chars),
## number or bool.
## [codeblock]
## Hawkly.event("boss_killed", {"boss": "dragon", "difficulty": "hard"})
## [/codeblock]
func event(name: String, props: Dictionary = {}) -> void:
	if _client != null:
		_refresh_scene()
		_client.track_event(name, props)


## Records that something measured [param value] (C1 type [code]metric[/code]).
## [br][br]
## [param value] must be a finite float. [param props] follows the same rules as in [method event]
## and holds only dimensions, never values to sum.
## [codeblock]
## Hawkly.metric("level_time_s", 42.5, {"level": "level_3"})
## [/codeblock]
func metric(name: String, value: float, props: Dictionary = {}) -> void:
	if _client != null:
		_refresh_scene()
		_client.track_metric(name, value, props)


## Records progress on a step (funnel). Sends an [code]event[/code] named [code]_progress[/code]
## with props [code]{ step, status }[/code].
## [br][br]
## [param status] is one of [constant PROGRESS_STATUSES]: [code]start[/code],
## [code]complete[/code] or [code]fail[/code].
## [codeblock]
## Hawkly.progress("level_3", "fail")
## [/codeblock]
func progress(step: String, status: String) -> void:
	if _client != null:
		_refresh_scene()
		_client.track_progress(step, status)


## Records [param amount] of [param currency] entering the economy. Sends a [code]metric[/code]
## named [code]_economy[/code] with props [code]{ currency, flow: "earn" }[/code].
## [codeblock]
## Hawkly.earn("gold", 50)
## [/codeblock]
func earn(currency: String, amount: float) -> void:
	if _client != null:
		_refresh_scene()
		_client.track_economy(currency, amount, "earn")


## Records [param amount] of [param currency] leaving the economy. Sends a [code]metric[/code]
## named [code]_economy[/code] with props [code]{ currency, flow: "spend" }[/code].
## [codeblock]
## Hawkly.spend("gold", 30)
## [/codeblock]
func spend(currency: String, amount: float) -> void:
	if _client != null:
		_refresh_scene()
		_client.track_economy(currency, amount, "spend")


## Marks this player as new to the game. Retention counts its cohort from this marker (event
## [code]_new_player[/code]) instead of the first session seen by Hawkly, so players who played before
## the addon was added are not counted as new. Call it when the game creates the first save; if the game
## was already released, only when no save existed before this version. Sent once per device: later
## calls do nothing (remembered in [code]user://hawkly/[/code]).
## [codeblock]
## if not FileAccess.file_exists(SAVE_PATH):
##     Hawkly.new_player()
##     create_save()
## [/codeblock]
func new_player() -> void:
	if _client != null:
		_refresh_scene()
		_client.track_new_player()


## Grants or revokes the player's consent (C1 §7). Anonymous collection is on by default.
## [br][br]
## [code]false[/code] stops sending right away and deletes the offline queue (memory and disk), the
## session ticket and the player ID; nothing is counted. [code]true[/code] after that starts a new
## player and a new session. The choice is saved in [code]user://hawkly/[/code] and holds across
## launches. Does nothing while the SDK is off in this run (disabled, not configured, headless).
## [codeblock]
## Hawkly.set_consent(false)  # the player opted out on the privacy screen
## [/codeblock]
func set_consent(granted: bool) -> void:
	if _client != null:
		_client.set_consent(granted)


## Asks the server to delete this player's data ([code]POST /v1/forget[/code], C1 §10) and then
## behaves like [code]set_consent(false)[/code]. While offline (or before the first config), the
## deletion request is the only thing kept on disk; it is sent on a later launch.
func forget_me() -> void:
	if _client != null:
		_client.forget_me()


## Links the player across machines with their Steam ID (C1 §3, [code]steam_id[/code]). Off by default:
## the game that turns it on is responsible for the player's consent. Pass the SteamID64 as text
## (1 to 32 characters) on every launch, as it is not saved; an empty string turns it off.
## [codeblock]
## Hawkly.set_steam_id(str(Steam.getSteamID()))
## [/codeblock]
func set_steam_id(steam_id: String) -> void:
	if _client != null:
		_client.set_steam_id(steam_id)


## Marks a parameter of the current session (C1 §3, [code]session_props[/code]): experiment variant, mode,
## difficulty. Keys and values follow the rules of [code]props[/code] in [method event] (at most
## [code]max_props[/code] keys); [code]null[/code] removes the key. The value is kept in memory only and
## sent with every batch of the session. A resume after a timeout in the same run keeps them; every launch
## starts without properties, so set them where the game starts play. The latest value of a key
## counts for the whole session in the dashboard. An invalid key or value is ignored with a warning.
## [codeblock]
## Hawkly.set_session_property("difficulty", "hard")
## Hawkly.set_session_property("shop_variant", variant)  # variant the game drew and saved for the player
## [/codeblock]
func set_session_property(key: String, value: Variant) -> void:
	if _client != null:
		_client.set_session_property(key, value)


## Names the scene the player is in, for games that swap levels inside a node that stays put (a
## [SubViewport], a level container) and so keep the same [code]current_scene[/code] (C1 §5,
## [code]scene[/code]). Call it with the new level every time it changes; from then on the SDK follows
## that node instead of [code]current_scene[/code]. The name is the node's scene path without
## [code]res://[/code] and extension, or the node's name when it was built in code. [code]null[/code]
## goes back to [code]current_scene[/code]. A freed node keeps its scene current until the next call.
## [codeblock]
## var level: Node = load("res://levels/level_3.tscn").instantiate()
## $SubViewport.add_child(level)
## Hawkly.set_scene(level)  # scene "levels/level_3"
## [/codeblock]
func set_scene(node: Node) -> void:
	_scene_override = weakref(node) if node != null else null
	if _client != null:
		_refresh_scene()


## Returns the current player ID ([code]p_[/code] + UUIDv7), for the game's privacy screen.
## Returns an empty string when there is none (SDK off, headless run or no consent).
func get_player_id() -> String:
	return _client.player_id if _client != null else ""


func _close() -> void:
	if _client == null:
		return
	var client: Client = _client
	_client = null
	set_process(false)
	if _error_logger != null:
		OS.call("remove_logger", _error_logger)
		_error_logger = null
	client.close("quit", QUIT_FLUSH_TIMEOUT_DEBUG_MS if OS.is_debug_build() else QUIT_FLUSH_TIMEOUT_MS)


# Web export

## Storage namespace of this game: sites such as itch.io serve every game from one origin, so
## localStorage (and so the player id) would otherwise be shared between games.
func _web_namespace() -> String:
	var app: String = str(ProjectSettings.get_setting("application/config/name", ""))
	return "hawkly:%s:" % (app + "\n" + str(ProjectSettings.get_setting("application/run/main_scene", ""))).sha256_text().left(12)


func _on_web_page(what: String, value: bool) -> void:
	if _client == null:
		return
	match what:
		"visibility":
			_page_visible = value
			_web_transport.keepalive = not value  # the browser may close or kill a hidden tab
			_update_web_focus()
			if not value:
				_client.on_page_hidden()
		"pagehide":
			_client.on_page_unload()
		"pageshow":
			_client.on_page_restored()
			_page_visible = _web.visible()
			_web_transport.keepalive = not _page_visible
			_update_web_focus()


## A request finished while the tab is hidden: no frame runs, so the result is handled now.
func _on_web_result_ready() -> void:
	if _client != null and not _page_visible:
		_client.pump()


func _update_web_focus() -> void:
	var focused: bool = _page_visible and _window_focused
	if focused != _web_focused:
		_web_focused = focused
		_client.on_focus(focused)


func _on_window_input(_event: InputEvent) -> void:
	if _client != null:
		_client.on_input()


## Tracks the current scene for [code]scene[/code] fields and events (cheap: compares instance
## ids). A new instance is a new scene, even with the same path (reload). While a scene change is in
## progress [code]current_scene[/code] is null for a frame: the previous scene stays current. The node
## given to [method set_scene] replaces [code]current_scene[/code] while it exists.
func _refresh_scene() -> void:
	var scene: Node = null
	if _scene_override != null:
		scene = _scene_override.get_ref()
		if scene == null:
			return  # the game freed its level: keep the last scene until it names the next one
	elif is_inside_tree():
		scene = get_tree().current_scene
	if scene == null:
		return
	var id: int = scene.get_instance_id()
	if id == _scene_id:
		return
	_scene_id = id
	var path: String = Batch.scene_path(scene.scene_file_path)
	_client.set_scene(path if not path.is_empty() else String(scene.name).left(Batch.SCENE_MAX_LENGTH))


## Debug runs from the editor: [code][session_id, rows queued in the session, active ms][/code] for the
## Hawkly tab of the debugger, once a second.
func _send_debugger_stats() -> void:
	var now: int = Time.get_ticks_msec()
	if now < _debugger_stats_due_ms:
		return
	_debugger_stats_due_ms = now + DEBUGGER_STATS_INTERVAL_MS
	EngineDebugger.send_message(DEBUGGER_STATS_MESSAGE, _client.debug_stats())


## Godot 4.5+: captures script and engine errors through OS.add_logger (error events). 4.4 has no
## hook for script errors, so nothing is captured there.
func _install_error_logger() -> void:
	var logger: Object = Errors.create_logger(_client.errors)
	if logger == null:
		return
	OS.call("add_logger", logger)
	_error_logger = logger


func _setting_or_env(setting: String, env: String) -> String:
	var from_env: String = OS.get_environment(env).strip_edges()
	if not from_env.is_empty():
		return from_env
	return str(ProjectSettings.get_setting(setting, "")).strip_edges()

