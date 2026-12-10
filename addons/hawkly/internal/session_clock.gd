extends RefCounted
## Session timing (C1 §1) on the monotonic clock: active time, focus, input and the moment a
## session stopped. [code]active_ms[/code] counts the time in focus and within
## [code]session.idle_min[/code] of the last input. A session times out after
## [code]session.timeout_min[/code] out of focus ([code]background[/code]) or in focus without
## input ([code]idle[/code]); it is considered stopped at the focus loss or at the last input, not
## at the moment the SDK notices. Cheap: called for every input event.

var started: int = 0
var focused: bool = true
var active_ms: int = 0
var _last_tick: int = 0
var _last_input: int = 0
var _focus_lost_at: int = 0
var _active_at_input: int = 0
var _active_at_focus_lost: int = 0


## Starts a session at [param now]. The focus state carries over (it belongs to the window).
func open(now: int) -> void:
	started = now
	active_ms = 0
	_last_tick = now
	_last_input = now
	_focus_lost_at = now
	_active_at_input = 0
	_active_at_focus_lost = 0


func accumulate(now: int, idle_ms: int) -> void:
	var elapsed: int = now - _last_tick
	_last_tick = now
	if elapsed <= 0 or not focused:
		return
	var active_until: int = _last_input + idle_ms
	active_ms += clampi(mini(now, active_until) - (now - elapsed), 0, elapsed)


func input(now: int, idle_ms: int) -> void:
	accumulate(now, idle_ms)
	_last_input = now
	_active_at_input = active_ms


## Focus in also counts as input.
func set_focus(value: bool, now: int, idle_ms: int) -> void:
	accumulate(now, idle_ms)
	if value:
		_last_input = now
		_active_at_input = active_ms
	elif focused:
		_focus_lost_at = now
		_active_at_focus_lost = active_ms
	focused = value


## In focus and with input in the last [param idle_ms]: the player is playing.
func playing(now: int, idle_ms: int) -> bool:
	return focused and now - _last_input < idle_ms


## Empty while the session goes on. Otherwise [code]{ reason, at, active_ms }[/code]: the end
## reason, the tick the session stopped at and the active time up to that tick.
func expired(now: int, timeout_ms: int) -> Dictionary:
	if not focused:
		if now - _focus_lost_at >= timeout_ms:
			return {"reason": "background", "at": _focus_lost_at, "active_ms": _active_at_focus_lost}
	elif now - _last_input >= timeout_ms:
		return {"reason": "idle", "at": _last_input, "active_ms": _active_at_input}
	return {}
