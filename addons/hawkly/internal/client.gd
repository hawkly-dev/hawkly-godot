extends RefCounted
## The SDK core, driven by the [code]Hawkly[/code] autoload on the main thread: session, ids,
## validation, batching, config (C2) and the reaction to every C1/C2 response. Network I/O runs on
## the [Transport] worker (Web: the browser's fetch); everything here is cheap bookkeeping.
## In [member web_mode] the page lifecycle replaces the process one: a hidden tab flushes and saves
## at once ([method on_page_hidden]), a closing tab ends the session and hands the queue to
## keepalive requests ([method on_page_unload]), and quitting never waits.
## The offline queue worker loads and saves completed batches. The session ticket
## ([code]session.json[/code], C1 §1) lets the next launch rebuild the session_end of a crashed run.
## Sessions also end by timeout ([code]idle[/code]/[code]background[/code]) and resume on the next
## activity. Automatic events: [code]scene[/code], [code]perf[/code] and [code]error[/code].

const Aggregator := preload("aggregator.gd")
const Batch := preload("batch.gd")
const Config := preload("config.gd")
const Errors := preload("errors.gd")
const Ids := preload("ids.gd")
const Perf := preload("perf.gd")
const Privacy := preload("privacy.gd")
const QueueStore := preload("queue_store.gd")
const RateLimit := preload("rate_limit.gd")
const Rules := preload("rules.gd")
const Sampling := preload("sampling.gd")
const SessionClock := preload("session_clock.gd")
const Storage := preload("storage.gd")
const Transport := preload("transport.gd")
const Util := preload("util.gd")
const Validator := preload("validator.gd")

const PLAYER_FILE: String = "player.json"
const CONFIG_FILE: String = "config.json"
const SESSION_FILE: String = "session.json"
## Written once the new-player marker is queued (C1 §5); kept across consent changes.
const NEW_PLAYER_FILE: String = "new_player.json"
const NEW_PLAYER_EVENT: String = "_new_player"
## A crashed session's ticket, kept until its rebuilt session_end leaves the queue.
const CRASH_TICKET_PREFIX: String = "session-crash."
## Room left in a batch for the envelope when deciding to flush by size.
const ENVELOPE_RESERVE_BYTES: int = 2048
const BACKOFF_MIN_MS: int = 1000
const BACKOFF_MAX_MS: int = 300000
const BACKOFF_JITTER: float = 0.2
const RETRY_AFTER_MAX_S: int = 300
## C2 §1: refetch the config after this many failed sends in a row (covers an ingest_url change).
const FAILURES_BEFORE_CONFIG_REFETCH: int = 3
## Distinct invalid names warned about in the console (debug builds), so a bad call in a loop
## does not flood it.
const MAX_INVALID_WARNINGS: int = 20
## Web: the offline queue lives in localStorage (~5 MB per site, shared with the game and, on sites such
## as itch.io, with other games), so it keeps at most this much whatever the config allows.
const WEB_MAX_QUEUE_BYTES: int = 1048576

## Web export: synchronous queue store, page lifecycle, no waiting on quit. Set before [method start].
var web_mode: bool = false

var player_id: String = ""
var session_id: String = ""
var session_index: int = 0
## Fed by the engine logger from any thread (Godot 4.5+); drained in [method tick].
var errors: Errors = Errors.new()

var _config_url: String
var _public_key: String
var _debug: bool
var _store_dir: String
var _context: Dictionary  # sdk, build, device (+ ids once the session opens)
var _transport: Transport

# Config (C2)
var _config: Dictionary = {}  # last valid 200 body; empty until the first config
var _settings: Dictionary = Config.effective({})
var _etag: String = ""
var _fetched_at_ms: int = 0
var _config_due_ticks: int = 0
var _config_in_flight: int = 0  # job id, 0 = none
var _initial_config_checked: bool = false
var _config_failures: int = 0
var _refetch_requested_for: String = ""  # config_rev from a 202 that already triggered a refetch

# Session (C1 §1)
var _session_open: bool = false
var _clock: SessionClock = SessionClock.new()
var _resumable: bool = false  # the session timed out: the next activity opens one with reason resume
var _ended_tickets: PackedStringArray = []  # tickets of sessions that timed out in this run
var _perf: Perf = Perf.new()
var _scene: String = ""
var _next_seq: int = 1
var _start_event: Dictionary = {}
var _start_queued: bool = false
var _started_ms: int = 0
var _ticket_session: String = ""  # session whose ticket is on disk, "" = none
var _ticket_saved_ticks: int = 0
var _session_props: Dictionary = {}  # C1 §3, memory only; kept on resume, cleared on launch
var _session_props_bytes: int = 0  # JSON size, kept out of the flush size budget for the envelope
var _session_rows: int = 0  # rows queued in this session (an agg is one), for the editor panel

# Queue
var _buffer: Array[Dictionary] = []
var _buffer_bytes: int = 0
var _buffer_since: int = 0
var _pending: Array[Dictionary] = []  # { id, batch, created, bytes }
var _pending_bytes: int = 0
var _queue_store: QueueStore
var _queue_loaded: bool = false
var _queue_dirty: bool = false
var _discard_saved_queue: bool = false
var _dropped: Dictionary = {}  # "reason\nname" -> count
var _in_flight: int = 0  # job id of the batch being sent, 0 = none
var _next_send_ticks: int = 0
var _send_backoff: int = 0
var _send_failures: int = 0
var _last_send_id: int = 0
var _send_attempts: int = 0
var _next_job_id: int = 0

# Stop states
var _collecting: bool = true  # C2 §6 / 403 game_disabled turn it off until the config turns it on
var _disabled_by_ingest: bool = false
var _stopped: bool = false  # 401 (this run) or key revoked (this build)
var _closing: bool = false
var _closed: bool = false
var _unloaded: bool = false  # Web: the page was hidden for good (pagehide); undone by a bfcache restore
var _warned: Dictionary = {}

# Volume (C2 §4, §5, limits) and privacy (C1 §7, §10)
var _rules: Rules = Rules.new()
var _aggregator: Aggregator = Aggregator.new()
var _eps: RateLimit = RateLimit.new()
var _weight: float = 1.0  # sampling: 0 = out of the sample, > 1 goes in w
var _consent: bool = true
var _forgets: Array[Dictionary] = []  # deletion requests not sent yet (also in forget.json)
var _forget_in_flight: int = 0  # job id, 0 = none
var _forget_sending: String = ""  # player_id of the request in flight
var _next_forget_ticks: int = 0
var _forget_backoff: int = 0


func _init(config_url: String, public_key: String, context: Dictionary, debug: bool, store_dir: String = "user://hawkly", transport: Transport = null) -> void:
	_config_url = config_url.trim_suffix("/")
	_public_key = public_key
	_context = context.duplicate(true)
	_debug = debug
	_store_dir = store_dir
	_transport = transport if transport != null else Transport.new()


# ---------------------------------------------------------------------------------------------
# Lifecycle

## Loads ids and the saved config, opens the session (session_start, reason launch) and starts the
## worker. Returns false when this build must not collect at all (key revoked).
func start() -> bool:
	var now: int = _now_ticks()
	_consent = Privacy.load_consent(_store_dir)
	_forgets = Privacy.load_forgets(_store_dir)
	_load_config()
	if not _stopped:
		if _consent:
			_load_or_create_player()
		else:
			_remove_player()  # finishes a revocation interrupted by a crash
		_refresh_weight()
		_collecting = _allowed()
	_queue_store = _create_queue_store(_store_dir.path_join(_queue_prefix()))
	_queue_store.start(not _stopped and _collecting, _now_ms())
	if _stopped or not _collecting:
		_clear_queue()
	if _stopped:
		_queue_store.save([])
		_queue_store.stop()
		return false
	if not _consent:
		Privacy.remove_other_queues(_store_dir, _queue_prefix())
	_recover_crashed_sessions()
	if _collecting:
		_open_session(now)
		_resend_pending_new_player()
	_config_due_ticks = now  # C2 §1: fetch on every launch
	_transport.start()
	return true


func _open_session(now: int, reason: String = "launch") -> void:
	session_index += 1
	session_id = Ids.new_session_id()
	Util.write_json(_store_dir.path_join(PLAYER_FILE), {"player_id": player_id, "session_index": session_index})
	_context["player_id"] = player_id
	_context["session_id"] = session_id
	_context["session_index"] = session_index
	_session_open = true
	_resumable = false
	_clock.open(now)
	_perf.reset(now)
	errors.reset()
	_next_seq = 1
	if reason != "resume":  # C1 §3: a resume in the same run keeps the properties; a launch starts without
		_session_props = {}
		_session_props_bytes = 0
	_session_rows = 0
	_rules.reset_session()
	_start_queued = false
	_started_ms = _now_ms()
	_start_event = {
		"type": "session_start", "seq": Batch.SEQ_SESSION_START, "t": _started_ms, "scene": _scene, "reason": reason
	}
	_queue_start_event()
	_save_ticket(true)
	if _debug:
		print("HAWKLY_SESSION " + session_id)


## Per frame: active time, session timeout, automatic events, flush timer, config refresh, sends
## and responses.
func tick() -> void:
	if _unloaded:
		return
	var now: int = _now_ticks()
	_restore_queue()
	_accumulate_active(now)
	for result: Dictionary in _transport.poll_results():
		_on_result(result, now)
	if _stopped:
		_expire_queue()
		_save_queue()
		return
	_maybe_fetch_config(now)
	_maybe_send_forget(now)
	_check_session_timeout(now)
	_take_errors()
	_maybe_queue_perf_interval(now)
	if _session_open and now - _ticket_saved_ticks >= int(_settings["session"]["state_save_s"]) * 1000:
		_save_ticket(true)
	var interval_s: int = _settings["flush"]["interval_debug_s" if _debug else "interval_s"]
	if not _buffer.is_empty() and now - _buffer_since >= interval_s * 1000:
		_flush()
	_expire_queue()
	_save_queue()
	_maybe_send(now)


## Ends the session, spends up to [param timeout_ms] on delivery, then finishes saving to disk.
## Safe to call twice.
func close(reason: String, timeout_ms: int) -> void:
	if _closed:
		return
	if web_mode:
		# The page's main loop is the game's: waiting here would freeze the tab and send nothing.
		if not _unloaded:
			_unload(reason)
		_closed = true
		_transport.stop(_now_ticks())
		return
	_closed = true
	var deadline: int = _now_ticks() + timeout_ms
	_end_session(reason)
	_closing = true
	while _now_ticks() < deadline:
		tick()
		if not _has_work_now():
			break
		OS.delay_msec(5)
	_transport.stop(deadline)
	for result: Dictionary in _transport.poll_results():
		_on_result(result, _now_ticks())
	if _queue_store != null:
		if not _queue_loaded:
			_queue_store.wait_for_load()
			_restore_queue()
		_queue_store.save(_pending)  # retry a failed write even if no events changed since the last tick
		_queue_store.stop()
		# Sessions that timed out in this run: their session_end is on disk with the queue now.
		for path: String in _ended_tickets:
			_remove_file(path)
		_ended_tickets = []
	# Only now, with the session_end saved in the queue: a crash before this point rebuilds it on the
	# next launch, and the server merges both ends (same reserved seq).
	if not _ticket_session.is_empty():
		_save_ticket(false)


# ---------------------------------------------------------------------------------------------
# Web page lifecycle (web_mode)

## The tab was hidden (another tab, minimized, phone locked). No frame runs until it shows again and
## the browser may close or kill it meanwhile: the buffer becomes a batch, everything is saved and the
## oldest batch goes out now. The autoload reports the focus loss separately ([method on_focus]).
func on_page_hidden() -> void:
	if _closed or _unloaded:
		return
	var now: int = _now_ticks()
	_restore_queue()
	_flush()
	_expire_queue()
	_queue_dirty = true  # saved even when unchanged: the store may have failed a write earlier
	_save_queue()
	_maybe_send(now)


## A result arrived while no frame runs (hidden tab): handle it and send the next batch.
func pump() -> void:
	if _closed or _unloaded:
		return
	var now: int = _now_ticks()
	for result: Dictionary in _transport.poll_results():
		_on_result(result, now)
	_save_queue()
	_maybe_send(now)


## The page is going away (tab or window closed, reload, navigation): ends the session (quit) and hands
## the queue to keepalive requests. The page may come back from the back/forward cache
## ([method on_page_restored]).
func on_page_unload() -> void:
	if _closed or _unloaded:
		return
	_unload("quit")


## The page came back from the back/forward cache after [method on_page_unload]: a new session
## (reason resume) starts.
func on_page_restored() -> void:
	if _closed or not _unloaded:
		return
	_unloaded = false
	_resumable = _collecting and not _stopped
	_maybe_resume()


## Ends the session and, with no frame left to run, sends what fits in the keepalive budget (the
## session_end first) and saves the rest. A batch handed to the browser while online leaves the queue:
## resending it on the next visit would count it twice. Offline, everything stays for the next visit.
func _unload(reason: String) -> void:
	_unloaded = true
	var now: int = _now_ticks()
	_restore_queue()
	for result: Dictionary in _transport.poll_results():
		_on_result(result, now)
	_check_session_timeout(now)  # a session over its timeout in the background ends as background
	_end_session(reason)
	_flush()
	_expire_queue()
	_send_on_unload()
	if _queue_store != null:
		_queue_store.save(_pending)
	for path: String in _ended_tickets:
		_remove_file(path)
	_ended_tickets = []
	if not _ticket_session.is_empty():
		_save_ticket(false)


func _send_on_unload() -> void:
	if _pending.is_empty() or not _can_send() or not _initial_config_checked:
		return
	var online: bool = _transport.online()
	var ends: Array[Dictionary] = []
	var others: Array[Dictionary] = []
	for entry: Dictionary in _pending:
		var has_end: bool = (entry["batch"]["events"] as Array).any(func(event: Dictionary) -> bool: return event.get("type") == "session_end")
		(ends if has_end else others).append(entry)
	var sent: Array[int] = []
	for entry: Dictionary in ends + others:
		var body: PackedByteArray = Batch.encode(_stamped(entry, _send_attempts if entry["id"] == _last_send_id else 0))
		if _transport.send_now(_ingest_url(), _batch_headers(), body) and online:
			sent.append(entry["id"])
	for id: int in sent:
		var idx: int = _find_pending(id)
		if idx >= 0:
			_remove_entry(idx)
	if sent.has(_in_flight):
		_in_flight = 0


## Player input. Ends a session that already timed out and opens one with reason resume.
func on_input() -> void:
	var now: int = _now_ticks()
	_check_session_timeout(now)
	_maybe_resume()
	_clock.input(now, _idle_ms())


## Focus (or app pause on mobile) changes. Focus back counts as input; losing it saves the ticket,
## since the system may kill a paused app.
func on_focus(focused: bool) -> void:
	var now: int = _now_ticks()
	_check_session_timeout(now)
	if focused:
		_maybe_resume()
		_perf.resume(now)
		_perf.skip_next_frame()
	else:
		_perf.pause(now)  # perf measures play: the time out of focus is left out of the window
	_clock.set_focus(focused, now, _idle_ms())
	if not focused and _session_open and not _ticket_session.is_empty():
		_save_ticket(true)


## Frame time in ms (real time, not scaled by [member Engine.time_scale]) for the perf window.
func on_frame(frame_ms: float) -> void:
	if _session_open and _clock.focused:
		_perf.add_frame(frame_ms)


## A new scene instance became current ([param scene] already in C1 format, [code]""[/code] for a
## scene without a file). The autoload opens the session before the main scene exists, so the first
## known scene only fills in the session_start that is still queued. Every later change sends a
## [code]perf[/code] ([code]scene_exit[/code]) for the scene left and a [code]scene[/code]
## [code]{ name, from }[/code] (from left out when the previous scene is unknown).
func set_scene(scene: String) -> void:
	var previous: String = _scene
	_scene = scene
	if scene.is_empty():
		return  # no path to report; the next known scene is sent without from
	if _start_event.get("scene", "x") == "" and _is_buffered(_start_event):
		_buffer_bytes -= Batch.event_bytes(_start_event)
		_start_event["scene"] = scene
		_buffer_bytes += Batch.event_bytes(_start_event)
		return
	if not _session_open:
		return
	var now: int = _now_ticks()
	_queue_perf("scene_exit", now, previous)
	_perf.reset(now)
	var event: Dictionary = {"type": "scene", "name": scene}
	if not previous.is_empty():
		event["from"] = previous
	_queue_auto(event, scene)


# ---------------------------------------------------------------------------------------------
# Public API (C1 §5)

func track_event(name: String, props: Dictionary) -> void:
	if not _accepting():
		return
	var checked_name: Dictionary = Validator.check_name(name)
	if checked_name["error"] != "":
		_reject(name, checked_name["error"])
		return
	var checked_props: Dictionary = Validator.check_props(props, _settings["limits"]["max_props"])
	if checked_props["error"] != "":
		_reject(name, checked_props["error"])
		return
	_queue_regular({"type": "event", "name": checked_name["name"]}, checked_props["props"])


func track_metric(name: String, value: float, props: Dictionary) -> void:
	if not _accepting():
		return
	var checked_name: Dictionary = Validator.check_name(name)
	if checked_name["error"] != "":
		_reject(name, checked_name["error"])
		return
	if not is_finite(value):
		_reject(name, "value must be a finite number")
		return
	var checked_props: Dictionary = Validator.check_props(props, _settings["limits"]["max_props"])
	if checked_props["error"] != "":
		_reject(name, checked_props["error"])
		return
	_queue_regular({"type": "metric", "name": checked_name["name"], "value": value}, checked_props["props"])


## [code]event _progress { step, status }[/code].
func track_progress(step: String, status: String) -> void:
	if not _accepting():
		return
	if not Validator.PROGRESS_STATUSES.has(status):
		_reject("_progress", "status must be start, complete or fail (got '%s')" % status)
		return
	var checked: Dictionary = Validator.check_prop_value(step)
	if checked["error"] != "":
		_reject("_progress", "step: " + checked["error"])
		return
	_queue_regular({"type": "event", "name": "_progress"}, {"step": step, "status": status})


## [code]event _new_player[/code], once per device. [code]new_player.json[/code] holds
## [code]{"sent": false}[/code] from the call until the ingest accepts the batch that carries it, then
## [code]{"sent": true}[/code]; later calls do nothing either way. A launch that still finds it pending queues
## the marker again ([method _resend_pending_new_player]), so a crash before the queue reached the disk, or a
## dropped batch, does not lose it; a duplicate is harmless (retention uses the player's first marker).
## Skips rules like the essential types. Not remembered while nothing is collected (no consent, sampled out,
## collection off), so a later call can still send it.
func track_new_player() -> void:
	if not _accepting() or _new_player_state() != "":
		return
	if _queue_new_player():
		Util.write_json(_store_dir.path_join(NEW_PLAYER_FILE), {"sent": false})


## "" (never called), "pending" (queued, not accepted yet) or "sent".
func _new_player_state() -> String:
	var saved: Variant = Util.read_json(_store_dir.path_join(NEW_PLAYER_FILE))
	if not saved is Dictionary or not saved.has("sent"):
		return ""
	return "sent" if saved["sent"] == true else "pending"


## Queues the marker and flushes it into the offline queue right away. False when it was not queued.
func _queue_new_player() -> bool:
	var before: int = _next_seq
	_queue_regular({"type": "event", "name": NEW_PLAYER_EVENT}, {})
	if _next_seq == before:
		return false
	_flush()
	_save_queue()
	return true


func _resend_pending_new_player() -> void:
	if _session_open and _collecting and _new_player_state() == "pending":
		_queue_new_player()


func _confirm_new_player(entry: Dictionary) -> void:
	for event: Dictionary in entry["batch"]["events"]:
		if event.get("name", "") == NEW_PLAYER_EVENT and event["type"] == "event":
			Util.write_json(_store_dir.path_join(NEW_PLAYER_FILE), {"sent": true})
			return


## [code]metric _economy { currency, flow }[/code], flow [code]earn[/code] or [code]spend[/code].
func track_economy(currency: String, amount: float, flow: String) -> void:
	if not _accepting():
		return
	if not is_finite(amount):
		_reject("_economy", "amount must be a finite number")
		return
	var checked: Dictionary = Validator.check_prop_value(currency)
	if checked["error"] != "":
		_reject("_economy", "currency: " + checked["error"])
		return
	_queue_regular({"type": "metric", "name": "_economy", "value": amount}, {"currency": currency, "flow": flow})


# ---------------------------------------------------------------------------------------------
# Queueing

## Dev calls: a call after a timeout opens a new session (reason resume).
func _accepting() -> bool:
	_check_session_timeout(_now_ticks())
	_maybe_resume()
	return _session_open and _collecting and not _stopped


## Every [code]event[/code]/[code]metric[/code] call ends here. Dev events go through the volume
## controls, in order: rule [code]off[/code]/[code]cap_session[/code], size, then rule
## [code]aggregate[/code] or the dedupe window (into an [code]agg[/code]), then the per-player rate limit.
## Essential types skip all of them.
func _queue_regular(event: Dictionary, props: Dictionary) -> void:
	var name: String = event.get("name", event["type"])
	if _next_seq > Batch.SEQ_MAX_REGULAR:
		_count_drop(name, "invalid")
		return
	var essential: bool = Rules.is_essential(event["type"]) or Rules.MARKER_NAMES.has(name)
	var rule: Dictionary = {} if essential else _rules.find(name)
	if rule.get("action") == "off":
		_count_drop(name, "rule_off")
		return
	if _rules.cap_reached(name, rule):
		_count_drop(name, "rule_cap")
		return
	var full: Dictionary = {"seq": _next_seq, "t": _now_ms(), "scene": _scene}
	full.merge(event)
	if not props.is_empty():
		full["props"] = props
	if _weight > 1.0:
		full["w"] = _weight
	var bytes: int = Batch.event_bytes(full)
	var max_event_bytes: int = _settings["limits"]["max_event_bytes"]
	if bytes > max_event_bytes:
		_reject(name, "event is %d bytes in JSON (max %d)" % [bytes, max_event_bytes])
		return
	var outcome: String = "event" if essential else _admit(full, bytes, rule)
	if outcome.is_empty():
		return
	_rules.accepted(name, rule)
	if outcome == "agg":
		return
	_next_seq += 1
	_push(full, bytes)


## Where a dev occurrence goes: "event" (queue it alone), "agg" (merged into or opened as an
## [code]agg[/code]) or "" (dropped and counted).
func _admit(full: Dictionary, bytes: int, rule: Dictionary) -> String:
	var now: int = _now_ticks()
	var fits_agg: bool = bytes + Aggregator.RESERVE_BYTES <= int(_settings["limits"]["max_event_bytes"])
	if rule.get("action") == "aggregate":
		if not fits_agg:
			_reject(full["name"], "event too large to aggregate (rule aggregate)")
			return ""
		return "agg" if _aggregate(full, "rule", bytes, now) else ""
	var window: int = int(_settings["limits"]["dedupe_window_ms"])
	if window > 0 and _aggregator.is_repeat(full, now, window) and fits_agg:
		return "agg" if _aggregate(full, "dedupe", bytes, now) else ""
	if not _eps.allow(now, int(_settings["limits"]["max_eps_player"])):
		_count_drop(full["name"], "eps_limit")
		return ""
	return "event"


## Merges [param full] into the open [code]agg[/code] of this batch, or opens one (a new row: it takes
## the next [code]seq[/code] and counts in the rate limit).
func _aggregate(full: Dictionary, reason: String, bytes: int, now: int) -> bool:
	var where: Dictionary = _aggregator.target(reason, full)
	var open: Dictionary = _aggregator.open_agg(where["key"])
	if not open.is_empty() and Aggregator.merge(open, full):
		return true
	if not _eps.allow(now, int(_settings["limits"]["max_eps_player"])):
		_count_drop(full["name"], "eps_limit")
		return false
	var agg: Dictionary = Aggregator.create(full, reason, where["props"])
	_next_seq += 1
	_push(agg, bytes + Aggregator.RESERVE_BYTES)
	# Still open only if it did not close a full batch on its way in.
	if not _buffer.is_empty() and is_same(_buffer.back(), agg):
		_aggregator.register(where, agg)
	return true


func _queue_start_event() -> void:
	if _start_queued or not _session_open or not _collecting or _stopped:
		return
	_start_queued = true
	_start_event = _start_event.duplicate()
	_push(_start_event, Batch.event_bytes(_start_event))


## Ends the open session. [param stop] comes from [method SessionClock.expired] for a timeout: the
## end is dated at the moment the session stopped (focus loss or last input), not now.
func _end_session(reason: String, stop: Dictionary = {}) -> void:
	if not _session_open:
		return
	var now: int = _now_ticks()
	_accumulate_active(now)
	if stop.is_empty():
		_queue_perf("scene_exit", now, _scene)  # quitting leaves the scene; a timeout drops the window
	_perf.reset(now)
	_session_open = false
	if not _collecting or _stopped:
		return
	var at: int = clampi(int(stop.get("at", now)), _clock.started, now)
	var dur: int = clampi(at - _clock.started, 0, Batch.UINT32_MAX)
	var end: Dictionary = {
		"type": "session_end",
		"seq": Batch.SEQ_SESSION_END,
		"t": _now_ms() - (now - at),
		"scene": _scene,
		"reason": reason,
		"dur_ms": dur,
		"active_ms": clampi(int(stop.get("active_ms", _clock.active_ms)), 0, dur),
	}
	_push(end, Batch.event_bytes(end))
	_flush()  # session_end goes out right away; one batch belongs to one session (C1 §1)
	if not stop.is_empty():
		_keep_ended_ticket(end)


## C1 §1: a session times out after session.timeout_min out of focus (background) or without input
## (idle). The next activity opens a new one ([method _maybe_resume]).
func _check_session_timeout(now: int) -> void:
	if not _session_open or _closed:
		return
	_accumulate_active(now)
	var stop: Dictionary = _clock.expired(now, int(_settings["session"]["timeout_min"]) * 60000)
	if stop.is_empty():
		return
	_end_session(stop["reason"], stop)
	_resumable = _collecting and not _stopped


func _maybe_resume() -> void:
	if _session_open or not _resumable or _closed or _stopped or not _collecting:
		return
	_open_session(_now_ticks(), "resume")


## Automatic events ([code]scene[/code], [code]perf[/code], [code]error[/code]) are essential: no dev
## rules (C2 §5). The SDK builds them within the limits, so only an error message can be too large.
func _queue_auto(event: Dictionary, scene: String) -> void:
	if not _session_open or not _collecting or _stopped:
		return
	var name: String = event.get("name", event["type"])
	if _next_seq > Batch.SEQ_MAX_REGULAR:
		_count_drop(name, "invalid")
		return
	var full: Dictionary = {"seq": _next_seq, "t": _now_ms(), "scene": scene}
	full.merge(event)
	var bytes: int = Batch.event_bytes(full)
	var max_event_bytes: int = _settings["limits"]["max_event_bytes"]
	if bytes > max_event_bytes and full.has("stack"):
		full.erase("stack")
		bytes = Batch.event_bytes(full)
	while bytes > max_event_bytes and str(full.get("message", "")).length() > 1:
		var message: String = full["message"]
		full["message"] = message.left(message.length() >> 1)
		bytes = Batch.event_bytes(full)
	if bytes > max_event_bytes:
		_count_drop(name, "invalid")
		return
	_next_seq += 1
	_push(full, bytes)


func _queue_perf(trigger: String, now: int, scene: String) -> void:
	var fields: Dictionary = _perf.report(trigger, now, _memory_mb())
	if not fields.is_empty():
		_queue_auto(fields, scene)


## perf.interval_min in the same scene: a perf (interval) for the window, then a new window. Only
## while the player plays (in focus, not idle): nothing periodic is sent from the background.
func _maybe_queue_perf_interval(now: int) -> void:
	if not _session_open or not _clock.playing(now, _idle_ms()):
		return
	if now - _perf.started >= int(_settings["perf"]["interval_min"]) * 60000:
		_queue_perf("interval", now, _scene)
		_perf.reset(now)


## Errors captured by the engine logger since the last tick. Without an open session they are dropped.
func _take_errors() -> void:
	var captured: Array[Dictionary] = errors.take()
	if not _session_open:
		return
	for error: Dictionary in captured:
		var event: Dictionary = {"type": "error"}
		event.merge(error)
		_queue_auto(event, _scene)


func _push(event: Dictionary, bytes: int) -> void:
	if _weight > 1.0 and not event.has("w"):
		event["w"] = _weight  # C2 §4: the weight in force when the event is created, in every event
		bytes += _weight_bytes()
	var max_bytes: int = _settings["flush"]["max_bytes"]
	if not _buffer.is_empty() and _buffer_bytes + bytes + ENVELOPE_RESERVE_BYTES + _session_props_bytes > max_bytes:
		_flush()
	if _buffer.is_empty():
		_buffer_since = _now_ticks()
	_buffer.append(event)
	_buffer_bytes += bytes + 1
	_session_rows += 1
	if _buffer.size() >= int(_settings["flush"]["max_events"]):
		_flush()


## Moves the buffered events into a batch waiting to be sent.
func _flush() -> void:
	_aggregator.close_batch()  # the open aggs are final; later activity opens new ones
	if _buffer.is_empty():
		return
	var batch: Dictionary = Batch.envelope(_context, [], _take_dropped(), _session_props)
	var created: int = int(_buffer[0]["t"])
	_pending.append(_make_entry(batch, _buffer, _buffer_bytes, created, _buffer[0]["seq"]))
	_pending_bytes += int(_pending.back()["bytes"])
	_queue_dirty = true
	_buffer = []
	_buffer_bytes = 0
	_enforce_queue_limit()


func _make_entry(batch: Dictionary, events: Array[Dictionary], event_bytes: int, created: int, slot: int) -> Dictionary:
	# event_bytes includes a comma per event. The empty array already includes both brackets.
	var expires: int = created + int(_settings["limits"]["max_queue_age_h"]) * 3600000
	var bytes: int = Batch.to_json({"created": created, "expires": expires, "batch": batch}).to_utf8_buffer().size() + event_bytes
	batch["events"] = events
	_next_job_id += 1
	return {"id": _next_job_id, "batch": batch, "created": created, "expires": expires, "bytes": bytes, "slot": slot}


## Oldest batches go first when the queue passes max_queue_bytes (counted as queue_full).
func _enforce_queue_limit() -> void:
	var max_queue: int = _settings["limits"]["max_queue_bytes"]
	if web_mode:
		max_queue = mini(max_queue, WEB_MAX_QUEUE_BYTES)
	while _pending_bytes > max_queue and not _pending.is_empty():
		var idx: int = 1 if _pending.size() > 1 and _pending[0]["id"] == _in_flight else 0
		_drop_entry(idx, "queue_full")


func _remove_entry(idx: int) -> Dictionary:
	var entry: Dictionary = _pending.pop_at(idx)
	_pending_bytes -= int(entry["bytes"])
	_queue_dirty = true
	if entry.has("ticket"):
		_remove_file(entry["ticket"])  # the rebuilt end left the queue (sent or dropped)
	return entry


func _drop_entry(idx: int, reason: String) -> void:
	var entry: Dictionary = _remove_entry(idx)
	for event: Dictionary in entry["batch"]["events"]:
		_count_drop(event.get("name", event.get("type", "")), reason)


## Drops everything queued and closes the session without collecting any more events.
func _clear_queue() -> void:
	_session_open = false
	_resumable = false
	_buffer = []
	_buffer_bytes = 0
	_aggregator.reset()
	_pending = []
	_pending_bytes = 0
	_dropped = {}
	_queue_dirty = true
	_discard_saved_queue = true
	_remove_ticket()


func _create_queue_store(path: String) -> QueueStore:
	return QueueStore.new(path, not web_mode)  # Web: no threads, and localStorage writes are synchronous


func _restore_queue() -> void:
	if _queue_loaded or _queue_store == null:
		return
	var loaded: Variant = _queue_store.take_loaded()
	if loaded == null:
		return
	_queue_loaded = true
	if _discard_saved_queue:
		return
	var restored: Array[Dictionary] = loaded
	for entry: Dictionary in restored:
		_next_job_id += 1
		entry["id"] = _next_job_id
		_pending_bytes += int(entry["bytes"])
	restored.append_array(_pending)
	_pending = restored
	_remove_disabled_builds()
	_expire_queue()
	_update_queue_expiration()
	_enforce_queue_limit()


func _expire_queue() -> void:
	if _pending.is_empty():
		return
	var cutoff: int = _now_ms() - int(_settings["limits"]["max_queue_age_h"]) * 3600000
	while not _pending.is_empty() and int(_pending[0]["created"]) < cutoff:
		_drop_entry(0, "queue_expired")


func _remove_disabled_builds() -> void:
	var disabled: Array = _config.get("builds_disabled", [])
	if disabled.is_empty():
		return
	for idx: int in range(_pending.size() - 1, -1, -1):
		var build: Dictionary = _pending[idx]["batch"].get("build", {})
		if build.get("version") in disabled:
			_remove_entry(idx)


func _update_queue_expiration() -> void:
	var lifetime: int = int(_settings["limits"]["max_queue_age_h"]) * 3600000
	for idx: int in _pending.size():
		var entry: Dictionary = _pending[idx]
		var expires: int = int(entry["created"]) + lifetime
		if entry["expires"] == expires:
			continue
		var size_change: int = str(expires).length() - str(entry["expires"]).length()
		var updated: Dictionary = entry.duplicate()
		updated["expires"] = expires
		updated["bytes"] = int(entry["bytes"]) + size_change
		_pending[idx] = updated
		_pending_bytes += size_change
		_queue_dirty = true


func _save_queue() -> void:
	if _queue_loaded and _queue_dirty:
		_queue_store.save(_pending)
		_queue_dirty = false


# ---------------------------------------------------------------------------------------------
# health.dropped

func _reject(name: String, reason: String) -> void:
	_count_drop(name, "invalid")
	if _debug and not _warned.has(name) and _warned.size() < MAX_INVALID_WARNINGS:
		_warned[name] = true
		push_warning("Hawkly: event '%s' dropped as invalid: %s." % [name, reason])


func _count_drop(name: String, reason: String) -> void:
	var key: String = reason + "\n" + name.left(Batch.DROPPED_NAME_MAX_LENGTH)
	_dropped[key] = int(_dropped.get(key, 0)) + 1


func _take_dropped() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for key: String in _dropped:
		var parts: PackedStringArray = key.split("\n", true, 1)
		out.append({"name": parts[1], "reason": parts[0], "count": _dropped[key]})
	_dropped = {}
	return out


# ---------------------------------------------------------------------------------------------
# Sending (C1 §8)

func _can_send() -> bool:
	return not _stopped and _collecting and not _ingest_url().is_empty()


func _ingest_url() -> String:
	return _config.get("ingest_url", "")


func _maybe_send(now: int) -> void:
	if not _queue_loaded or not _initial_config_checked or _in_flight != 0 or _pending.is_empty() or not _can_send() or now < _next_send_ticks:
		return
	var entry: Dictionary = _pending[0]
	_in_flight = entry["id"]
	if _last_send_id != _in_flight:
		_last_send_id = _in_flight
		_send_attempts = 0
	var batch: Dictionary = _stamped(entry, _send_attempts)
	_send_attempts += 1
	_transport.submit({
		"id": entry["id"],
		"kind": "batch",
		"method": HTTPClient.METHOD_POST,
		"url": _ingest_url(),
		"headers": _batch_headers(),
		"batch": batch,
	})


## [param entry]'s batch as sent now: sent_at, config_rev and the queue state in health.
func _stamped(entry: Dictionary, retries: int) -> Dictionary:
	var sent_at: int = _now_ms()
	var batch: Dictionary = Batch.stamp(entry["batch"], sent_at, _config.get("rev", ""))
	var health: Dictionary = batch["health"]
	health["queue_bytes"] = _pending_bytes
	health["queue_batches"] = _pending.size()
	health["oldest_age_s"] = clampi((sent_at - int(entry["created"])) / 1000, 0, Batch.UINT32_MAX)
	health["retries"] = retries
	return batch


func _batch_headers() -> PackedStringArray:
	return PackedStringArray([
		"Authorization: Bearer " + _public_key,
		"Content-Type: application/json",
		"Content-Encoding: gzip",
	])


func _on_result(result: Dictionary, now: int) -> void:
	if result["kind"] == "config":
		_on_config_result(result, now)
	elif result["kind"] == "forget":
		_on_forget_result(result, now)
	else:
		_on_batch_result(result, now)


func _on_batch_result(result: Dictionary, now: int) -> void:
	if result["id"] != _in_flight:
		return
	_in_flight = 0
	var idx: int = _find_pending(result["id"])
	var status: int = result["status"]
	var body: Dictionary = _json_object(result["body"])
	if status == 202:
		_send_backoff = 0
		_send_failures = 0
		if idx >= 0:
			_confirm_new_player(_remove_entry(idx))
		var rev: String = str(body.get("config_rev", ""))
		if not rev.is_empty() and rev != _config.get("rev", "") and rev != _refetch_requested_for:
			_refetch_requested_for = rev
			_config_due_ticks = now
	elif status == 400:
		if idx >= 0:
			_remove_entry(idx)
		if _debug:
			push_warning("Hawkly: batch rejected (400 %s). It was dropped." % body.get("detail", ""))
	elif status == 401:
		_stop("the public key is invalid (401); nothing more is sent in this session", false)
	elif status == 403:
		if body.get("error", "") == "key_revoked":
			_stop("the public key was revoked (403 key_revoked); this build stops sending", true)
		else:
			_disable_by_ingest()
	elif status == 413:
		if idx >= 0:
			_split_or_drop(idx)
	elif status == 429:
		var wait_s: int = _retry_after_s(result, body)
		_next_send_ticks = now + wait_s * 1000
	else:
		_send_backoff += 1
		_next_send_ticks = now + backoff_ms(_send_backoff)
		_send_failures += 1
		if _send_failures >= FAILURES_BEFORE_CONFIG_REFETCH:
			_send_failures = 0
			_config_due_ticks = now


## Batch with [code]413[/code]: halves go back to the front of the queue; a lone event is dropped
## as [code]too_large[/code].
func _split_or_drop(idx: int) -> void:
	var entry: Dictionary = _pending[idx]
	var events: Array[Dictionary] = entry["batch"]["events"]
	if events.size() <= 1:
		_drop_entry(idx, "too_large")
		return
	_remove_entry(idx)
	var half: int = events.size() >> 1
	var first: Array[Dictionary] = events.slice(0, half)
	var second: Array[Dictionary] = events.slice(half)
	var halves: Array[Dictionary] = []
	for part: Array[Dictionary] in [first, second]:
		var batch: Dictionary = (entry["batch"] as Dictionary).duplicate()
		batch["events"] = []
		var health: Dictionary = (batch["health"] as Dictionary).duplicate(true)
		if not halves.is_empty():
			health["dropped"] = [] as Array[Dictionary]  # drops are reported once
		batch["health"] = health
		var bytes: int = 0
		for event: Dictionary in part:
			bytes += Batch.event_bytes(event) + 1
		halves.append(_make_entry(batch, part, bytes, entry["created"], entry["slot"]))
	_pending.insert(idx, halves[1])
	_pending.insert(idx, halves[0])
	_pending_bytes += int(halves[0]["bytes"]) + int(halves[1]["bytes"])
	_enforce_queue_limit()


func _retry_after_s(result: Dictionary, body: Dictionary) -> int:
	var seconds: float = -1.0
	var from_body: Variant = body.get("retry_after_s")
	if from_body is int or from_body is float:
		seconds = float(from_body)
	else:
		var header: String = str((result["headers"] as Dictionary).get("retry-after", ""))
		if header.is_valid_float():
			seconds = header.to_float()
	if seconds < 0.0:
		return int(ceil(backoff_ms(maxi(_send_backoff, 1)) / 1000.0))
	return clampi(int(ceil(seconds)), 1, RETRY_AFTER_MAX_S)


## 1 s, 2 s, 4 s… up to 5 min, ±20% random (C1 §8).
static func backoff_ms(attempt: int) -> int:
	var base: int = BACKOFF_MAX_MS
	if attempt <= 20:
		base = mini(BACKOFF_MIN_MS * (1 << maxi(attempt - 1, 0)), BACKOFF_MAX_MS)
	return int(base * randf_range(1.0 - BACKOFF_JITTER, 1.0 + BACKOFF_JITTER))


func _find_pending(id: int) -> int:
	for i: int in _pending.size():
		if _pending[i]["id"] == id:
			return i
	return -1


func _has_work_now() -> bool:
	if _in_flight != 0 or _config_in_flight != 0 or _forget_in_flight != 0:
		return true
	if not _forgets.is_empty() and not _forget_url().is_empty() and _now_ticks() >= _next_forget_ticks:
		return true
	return not _pending.is_empty() and _can_send() and _now_ticks() >= _next_send_ticks


# ---------------------------------------------------------------------------------------------
# Config (C2)

func _maybe_fetch_config(now: int) -> void:
	if _config_in_flight != 0 or now < _config_due_ticks:
		return
	if _closing and _initial_config_checked and not _ingest_url().is_empty():
		return  # quitting: keep using the config already checked this run
	var headers: PackedStringArray = ["Authorization: Bearer " + _public_key]
	if not _etag.is_empty():
		headers.append("If-None-Match: " + _etag)
	_next_job_id += 1
	_config_in_flight = _next_job_id
	_transport.submit({
		"id": _next_job_id,
		"kind": "config",
		"method": HTTPClient.METHOD_GET,
		"url": Config.request_url(_config_url, _context["sdk"]["version"]),
		"headers": headers,
	})


func _on_config_result(result: Dictionary, now: int) -> void:
	if result["id"] != _config_in_flight:
		return
	_config_in_flight = 0
	_initial_config_checked = true
	var status: int = result["status"]
	if status == 200:
		var body: Variant = _parse_json(result["body"])
		var problem: String = Config.validate(body)
		if problem.is_empty():
			var etag: String = str((result["headers"] as Dictionary).get("etag", ""))
			_apply_config(body, etag if not etag.is_empty() else '"%s"' % body["rev"], now)
			return
		if _debug:
			push_warning("Hawkly: ignoring an invalid config (%s)." % problem)
	elif status == 304 and not _config.is_empty():
		_fetched_at_ms = _now_ms()
		_config_failures = 0
		_config_due_ticks = now + int(_settings["ttl_s"]) * 1000
		_update_collecting()
		_save_config()
		return
	elif status == 401:
		_stop("the public key is invalid (401); nothing is sent in this session", false)
		return
	elif status == 403 and _json_object(result["body"]).get("error", "") == "key_revoked":
		_stop("the public key was revoked (403 key_revoked); this build stops sending", true)
		return
	# 5xx, network, unexpected status or invalid body: keep the saved config, retry with backoff.
	_config_failures += 1
	_config_due_ticks = now + backoff_ms(_config_failures)


func _apply_config(body: Dictionary, etag: String, now: int) -> void:
	var old_queue_age: int = _settings["limits"]["max_queue_age_h"]
	_config = body
	_settings = Config.effective(body)
	_rules.load_rules(body.get("rules"))
	_refresh_weight()
	_etag = etag
	_fetched_at_ms = _now_ms()
	_config_failures = 0
	_config_due_ticks = now + int(_settings["ttl_s"]) * 1000
	_update_collecting()
	_remove_disabled_builds()
	if old_queue_age != _settings["limits"]["max_queue_age_h"]:
		_expire_queue()
		_update_queue_expiration()
	_enforce_queue_limit()
	_save_config()


## C2 §6: enabled + build not disabled → collect; otherwise stop and drop the queue. A 403
## game_disabled keeps collection off until a config fetched afterwards turns it on again.
## Consent (C1 §7) and the player sample (C2 §4) gate collection the same way.
func _update_collecting() -> void:
	var allowed: bool = _allowed()
	if not allowed:
		_disabled_by_ingest = false
		if _collecting:
			_collecting = false
			_clear_queue()
		return
	if not _collecting:
		_disabled_by_ingest = false
		_collecting = true
		if not _closed:
			_open_session(_now_ticks())
	elif _disabled_by_ingest:
		_disabled_by_ingest = false


func _disable_by_ingest() -> void:
	_collecting = false
	_disabled_by_ingest = true
	_clear_queue()


func _stop(message: String, revoked: bool) -> void:
	_stopped = true
	if revoked:
		_clear_queue()
		_save_config(true)
	else:
		_flush()
	if _debug:
		push_warning("Hawkly: " + message + ".")


func _load_config() -> void:
	var saved: Variant = Util.read_json(_store_dir.path_join(CONFIG_FILE))
	if not saved is Dictionary:
		return
	var state: Dictionary = saved
	if state.get("revoked_key", "") == _public_key and not _public_key.is_empty():
		_stopped = true
		return
	# A config saved for another game or server is never reused.
	if state.get("config_url", "") != _config_url or state.get("public_key", "") != _public_key:
		return
	var config: Variant = state.get("config")
	if not Config.validate(config).is_empty():
		return
	_config = config
	_settings = Config.effective(_config)
	_rules.load_rules(_config.get("rules"))
	_etag = str(state.get("etag", ""))
	_fetched_at_ms = int(state.get("fetched_at", 0))
	# start() decides _collecting once the player (and so the sample) is known.


func _save_config(revoked: bool = false) -> void:
	var state: Dictionary = {
		"config_url": _config_url,
		"public_key": _public_key,
		"config": _config,
		"etag": _etag,
		"fetched_at": _fetched_at_ms,
	}
	if revoked:
		state["revoked_key"] = _public_key
	Util.write_json(_store_dir.path_join(CONFIG_FILE), state)


# ---------------------------------------------------------------------------------------------
# Session ticket (C1 §1)

## The offline queue and the ticket belong to one config URL and key.
func _queue_scope() -> String:
	return (_config_url + "\n" + _public_key).sha256_text()


## Overwrites [code]session.json[/code] with the open session's state. Besides the C1 §1 fields it
## keeps what the rebuilt batch needs from the old run (player, session_index, build) and the scope,
## so a ticket is never sent to another game or server. A small atomic write every
## [code]session.state_save_s[/code].
func _save_ticket(open: bool) -> void:
	_ticket_saved_ticks = _now_ticks()
	_ticket_session = session_id
	var ticket: Dictionary = {
		"session_id": session_id,
		"started_at": _started_ms,
		"last_seen": maxi(_now_ms(), _started_ms),
		"active_ms": clampi(_clock.active_ms, 0, Batch.UINT32_MAX),
		"open": open,
		"player_id": player_id,
		"session_index": session_index,
		"build": _context["build"],
		"scope": _queue_scope(),
	}
	if not Util.write_json(_store_dir.path_join(SESSION_FILE), ticket) and _debug and open:
		push_warning("Hawkly: unable to save the session ticket.")


## A session that timed out with the game open: its session_end is in a batch in memory, not yet on
## disk. Its ticket becomes [code]session-crash.<session_id>.json[/code] holding that exact end, so
## a crash before the queue is saved sends the same end (same seq, reason and t) on the next launch.
## The file goes when the batch leaves the queue or, on quit, once the queue is saved.
func _keep_ended_ticket(end: Dictionary) -> void:
	var path: String = _store_dir.path_join("%s%s.json" % [CRASH_TICKET_PREFIX, session_id])
	var ticket: Dictionary = {
		"session_id": session_id,
		"started_at": _started_ms,
		"last_seen": end["t"],
		"active_ms": end["active_ms"],
		"open": true,
		"player_id": player_id,
		"session_index": session_index,
		"build": _context["build"],
		"scope": _queue_scope(),
		"end": end,
	}
	if Util.write_json(path, ticket):
		_ended_tickets.append(path)
		if not _pending.is_empty() and (_pending.back()["batch"]["events"] as Array).has(end):
			var entry: Dictionary = (_pending.back() as Dictionary).duplicate()
			entry["ticket"] = path  # in memory only, like a rebuilt end's ticket
			_pending[_pending.size() - 1] = entry
	_ticket_session = ""
	_remove_file(_store_dir.path_join(SESSION_FILE))


## Removes the session ticket and the tickets of crashed sessions not sent yet (their events are
## being dropped with the queue).
func _remove_ticket() -> void:
	_ticket_session = ""
	_ended_tickets = []
	_remove_file(_store_dir.path_join(SESSION_FILE))
	for path: String in _crash_ticket_paths():
		_remove_file(path)


func _remove_file(path: String) -> void:
	Storage.remove(path)


func _crash_ticket_paths() -> PackedStringArray:
	var out: PackedStringArray = []
	for name: String in Storage.list(_store_dir):
		if name.begins_with(CRASH_TICKET_PREFIX) and name.ends_with(".json"):
			out.append(_store_dir.path_join(name))
	return out


## A ticket still open means the previous run ended without closing its session (crash or killed
## by the system): queue its session_end (reason crash, t = last_seen) in a batch of its own with the
## old session_id, before the new session opens. The ticket is renamed to
## [code]session-crash.<session_id>.json[/code] and kept until that batch leaves the queue, so a
## crash before the queue is saved rebuilds it again on the next launch (same seq: the server keeps
## one). Tickets that cannot be rebuilt are removed.
func _recover_crashed_sessions() -> void:
	var path: String = _store_dir.path_join(SESSION_FILE)
	var saved: Variant = Util.read_json(path)
	if _is_rebuildable(saved):
		var kept: String = _store_dir.path_join("%s%s.json" % [CRASH_TICKET_PREFIX, saved["session_id"]])
		if not Storage.rename(path, kept):
			_remove_file(path)
			_queue_crash_end(saved, "")  # still sent from memory in this run
	else:
		_remove_file(path)
	for crash_path: String in _crash_ticket_paths():
		var ticket: Variant = Util.read_json(crash_path)
		if _is_rebuildable(ticket):
			_queue_crash_end(ticket, crash_path)
		else:
			_remove_file(crash_path)


func _is_rebuildable(ticket: Variant) -> bool:
	if not ticket is Dictionary or ticket.get("open") != true or ticket.get("scope") != _queue_scope():
		return false
	var old_session: Variant = ticket.get("session_id")
	return (
		old_session is String and Ids.is_valid(old_session, Ids.SESSION_PREFIX)
		and _is_integer(ticket.get("started_at")) and _is_integer(ticket.get("last_seen"))
	)


func _queue_crash_end(ticket: Dictionary, ticket_path: String) -> void:
	var old_session: String = ticket["session_id"]
	var started_at: int = int(ticket["started_at"])
	var last_seen: int = maxi(int(ticket["last_seen"]), started_at)
	var active: Variant = ticket.get("active_ms")
	var old_player: Variant = ticket.get("player_id")
	var old_index: Variant = ticket.get("session_index")
	var context: Dictionary = _context.duplicate()
	context["session_id"] = old_session
	context["player_id"] = old_player if old_player is String and Ids.is_valid(old_player, Ids.PLAYER_PREFIX) else player_id
	context["session_index"] = clampi(int(old_index), 1, Batch.UINT32_MAX) if _is_integer(old_index) else maxi(session_index, 1)
	if _is_build(ticket.get("build")):
		context["build"] = ticket["build"]
	var dur: int = clampi(last_seen - started_at, 0, Batch.UINT32_MAX)
	var end: Dictionary = {
		"type": "session_end",
		"seq": Batch.SEQ_SESSION_END,
		"t": last_seen,
		"scene": "",  # the ticket does not keep the scene (C1 §4.5)
		"reason": "crash",
		"dur_ms": dur,
		# active_ms runs on the monotonic clock and dur_ms on the wall clock: never more active than long.
		"active_ms": clampi(int(active), 0, dur) if _is_integer(active) else 0,
	}
	var kept: Variant = ticket.get("end")
	if _is_kept_end(kept):
		# A session that timed out (idle/background) before the run died: resend its own end.
		end = {
			"type": "session_end",
			"seq": Batch.SEQ_SESSION_END,
			"t": int(kept["t"]),
			"scene": kept["scene"],
			"reason": kept["reason"],
			"dur_ms": int(kept["dur_ms"]),
			"active_ms": int(kept["active_ms"]),
		}
	if _weight > 1.0:
		end["w"] = _weight
	var events: Array[Dictionary] = [end]
	var batch: Dictionary = Batch.envelope(context, [], [] as Array[Dictionary])
	var entry: Dictionary = _make_entry(batch, events, Batch.event_bytes(end) + 1, last_seen, Batch.SEQ_SESSION_END)
	if not ticket_path.is_empty():
		entry["ticket"] = ticket_path  # in memory only: QueueStore saves created, expires and batch
	_pending.append(entry)
	_pending_bytes += int(entry["bytes"])
	_queue_dirty = true
	_enforce_queue_limit()


## The session_end kept in the ticket of a session that timed out ([method _keep_ended_ticket]).
static func _is_kept_end(value: Variant) -> bool:
	if not value is Dictionary:
		return false
	var end: Dictionary = value
	var scene: Variant = end.get("scene")
	return (
		end.get("type") == "session_end" and end.get("reason") in ["idle", "background"]
		and scene is String and (scene as String).length() <= Batch.SCENE_MAX_LENGTH
		and _is_integer(end.get("t")) and int(end["t"]) > 0
		and _is_integer(end.get("dur_ms")) and int(end["dur_ms"]) >= 0 and int(end["dur_ms"]) <= Batch.UINT32_MAX
		and _is_integer(end.get("active_ms")) and int(end["active_ms"]) >= 0 and int(end["active_ms"]) <= int(end["dur_ms"])
	)


static func _is_integer(value: Variant) -> bool:
	return value is int or (value is float and is_finite(value) and value == floorf(value))


## The C1 [code]build[/code] block as saved in a ticket.
static func _is_build(value: Variant) -> bool:
	if not value is Dictionary:
		return false
	var build: Dictionary = value
	var version: Variant = build.get("version")
	var engine: Variant = build.get("engine")
	return (
		version is String and not (version as String).is_empty() and (version as String).length() <= Batch.TEXT_MAX_LENGTH
		and engine is String and not (engine as String).is_empty() and (engine as String).length() <= Batch.TEXT_MAX_LENGTH
		and build.get("debug") is bool
	)


# ---------------------------------------------------------------------------------------------
# Privacy (C1 §7, §10), Steam ID (C1 §3) and sampling (C2 §4)

## [code]false[/code]: nothing more is sent (not even drop counts); the queue (memory and disk), the
## session tickets and the player ID are deleted. [code]true[/code] after that: a new player and a new
## session. The choice is saved ([code]consent.json[/code]) and holds across launches.
func set_consent(granted: bool) -> void:
	if granted == _consent:
		return
	_consent = granted
	Privacy.save_consent(_store_dir, granted)
	if not granted:
		_collecting = false
		_clear_queue()  # the queue worker deletes this scope's files on the next save
		_queue_dirty = true
		Privacy.remove_other_queues(_store_dir, _queue_prefix())
		_remove_player()
		return
	if _stopped or _closed:
		return  # saved for the next launch
	_new_player()
	_refresh_weight()
	if not _disabled_by_ingest:
		_update_collecting()  # opens the new session (reason launch) when the config allows it


## Queues [code]POST /v1/forget[/code] for the current player (saved in [code]forget.json[/code] until the
## server accepts it) and then revokes consent. Without a player (no consent) only revokes.
func forget_me() -> void:
	if not player_id.is_empty():
		var request: Dictionary = {"player_id": player_id, "steam_id": _context.get("steam_id")}
		_drop_forget(player_id)
		_forgets.append(request)
		while _forgets.size() > Privacy.MAX_FORGET_REQUESTS:
			_forgets.pop_front()
		if not Privacy.save_forgets(_store_dir, _forgets) and _debug:
			push_warning("Hawkly: unable to save the deletion request; it is kept in memory for this run.")
		_next_forget_ticks = mini(_next_forget_ticks, _now_ticks())
	set_consent(false)


## C1 [code]steam_id[/code] for the next batches (1 to 32 characters); empty turns it off. Kept in
## memory only: the game passes it again on every launch.
func set_steam_id(steam_id: String) -> void:
	var value: String = steam_id.strip_edges()
	if value.is_empty():
		_context.erase("steam_id")
	elif Privacy.is_valid_steam_id(value):
		_context["steam_id"] = value
	elif _debug:
		push_warning("Hawkly: steam_id ignored (1 to %d characters)." % Privacy.STEAM_ID_MAX_LENGTH)


## Session property (C1 §3): same rules as props; [code]null[/code] removes the key. Memory only, cleared
## when a session opens, and sent in the envelope of every batch made after it is set. Like a dev call,
## setting one after a timeout first opens the new session, so the value lands in it. An invalid key or
## value is ignored with a warning (debug builds); the other properties stay.
func set_session_property(raw_key: String, value: Variant) -> void:
	_check_session_timeout(_now_ticks())
	_maybe_resume()
	var checked_key: Dictionary = Validator.check_prop_key(raw_key)
	var key: String = checked_key["key"]
	if checked_key["error"] != "":
		_warn_session_property(key, checked_key["error"])
		return
	if typeof(value) == TYPE_NIL:
		_session_props.erase(key)
	else:
		var checked: Dictionary = Validator.check_prop_value(value)
		if checked["error"] != "":
			_warn_session_property(key, checked["error"])
			return
		var max_props: int = _settings["limits"]["max_props"]
		if not _session_props.has(key) and _session_props.size() >= max_props:
			_warn_session_property(key, "at most %d session properties" % max_props)
			return
		_session_props[key] = checked["value"]
	_session_props_bytes = Batch.to_json(_session_props).to_utf8_buffer().size()


## For the editor panel (debug runs only): the open session ([code]""[/code] when none), the rows it queued
## so far (what the usage counts: an [code]agg[/code] is one) and its active time.
func debug_stats() -> Array:
	_accumulate_active(_now_ticks())
	return [session_id if _session_open else "", _session_rows, _clock.active_ms]


func _warn_session_property(key: String, reason: String) -> void:
	var warned_key: String = "session_props\n" + key
	if _debug and not _warned.has(warned_key) and _warned.size() < MAX_INVALID_WARNINGS:
		_warned[warned_key] = true
		push_warning("Hawkly: session property '%s' ignored: %s." % [key, reason])


func _allowed() -> bool:
	return _consent and _weight > 0.0 and Config.is_collecting_allowed(_config, _context["build"]["version"])


func _refresh_weight() -> void:
	_weight = Sampling.weight(_config, player_id, _debug)


## Extra JSON bytes of [code],"w":<weight>[/code] in an event.
func _weight_bytes() -> int:
	return (',"w":' + Batch.to_json(_weight)).length()


func _remove_player() -> void:
	player_id = ""
	session_index = 0
	_context["player_id"] = ""
	_rules.reset_session()
	_remove_file(_store_dir.path_join(PLAYER_FILE))
	_refresh_weight()


func _forget_url() -> String:
	return Privacy.forget_url(_ingest_url())


## Sends the oldest deletion request when the ingest URL is known. Works without consent: the request
## is what the player asked for.
func _maybe_send_forget(now: int) -> void:
	if _forgets.is_empty() or _forget_in_flight != 0 or now < _next_forget_ticks:
		return
	var url: String = _forget_url()
	if url.is_empty():
		return  # no config yet: stays on disk until one arrives
	var request: Dictionary = _forgets[0]
	_next_job_id += 1
	_forget_in_flight = _next_job_id
	_forget_sending = request["player_id"]
	_transport.submit({
		"id": _next_job_id,
		"kind": "forget",
		"method": HTTPClient.METHOD_POST,
		"url": url,
		"headers": PackedStringArray(["Authorization: Bearer " + _public_key, "Content-Type: application/json"]),
		"body": Privacy.forget_body(request, _now_ms()),
	})


## 202 done; other 4xx (except 429) drop the request; 429, 5xx and network retry with backoff.
func _on_forget_result(result: Dictionary, now: int) -> void:
	if result["id"] != _forget_in_flight:
		return
	_forget_in_flight = 0
	var status: int = result["status"]
	if status == 202 or (status >= 400 and status < 500 and status != 429):
		_forget_backoff = 0
		_drop_forget(_forget_sending)
		Privacy.save_forgets(_store_dir, _forgets)
		if status != 202 and _debug:
			push_warning("Hawkly: deletion request rejected (%d); it was dropped." % status)
		return
	_forget_backoff += 1
	if status == 429:
		_next_forget_ticks = now + _retry_after_s(result, _json_object(result["body"])) * 1000
	else:
		_next_forget_ticks = now + backoff_ms(_forget_backoff)


func _drop_forget(forgotten: String) -> void:
	for i: int in range(_forgets.size() - 1, -1, -1):
		if _forgets[i]["player_id"] == forgotten:
			_forgets.remove_at(i)


func _queue_prefix() -> String:
	return "queue-v1-%s" % _queue_scope()


# ---------------------------------------------------------------------------------------------
# Ids and time

func _load_or_create_player() -> void:
	var saved: Variant = Util.read_json(_store_dir.path_join(PLAYER_FILE))
	if saved is Dictionary and saved.get("player_id") is String and Ids.is_valid(saved["player_id"], Ids.PLAYER_PREFIX):
		player_id = saved["player_id"]
		var index: Variant = saved.get("session_index", 0)
		session_index = clampi(int(index), 0, Batch.UINT32_MAX - 1) if (index is int or index is float) else 0
	else:
		_new_player()


## A new player, saved right away: the sample (C2 §4) depends on it, so it must not change between
## launches even when no session is opened.
func _new_player() -> void:
	player_id = Ids.new_player_id()
	session_index = 0
	Util.write_json(_store_dir.path_join(PLAYER_FILE), {"player_id": player_id, "session_index": session_index})


## C1 §1: active = focused and with input in the last session.idle_min.
func _accumulate_active(now: int) -> void:
	if _session_open:
		_clock.accumulate(now, _idle_ms())


func _idle_ms() -> int:
	return int(_settings["session"]["idle_min"]) * 60000


## Static memory for perf.mem_mb, < 0 when unavailable (release builds); tests override it.
func _memory_mb() -> float:
	return Perf.memory_mb()


func _is_buffered(event: Dictionary) -> bool:
	for queued: Dictionary in _buffer:
		if is_same(queued, event):
			return true
	return false


func _json_object(text: Variant) -> Dictionary:
	var parsed: Variant = _parse_json(text)
	return parsed if parsed is Dictionary else {}


## Parsed JSON or null. JSON.parse_string() would print an engine error for a bad server body.
func _parse_json(text: Variant) -> Variant:
	if not text is String or (text as String).is_empty():
		return null
	var json: JSON = JSON.new()
	return json.data if json.parse(text) == OK else null


## Monotonic clock for scheduling; tests override it.
func _now_ticks() -> int:
	return Time.get_ticks_msec()


## Wall clock for [code]t[/code] and [code]sent_at[/code]; tests override it.
func _now_ms() -> int:
	return Util.now_ms()
