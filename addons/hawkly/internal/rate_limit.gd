extends RefCounted
## Events per second per player ([code]limits.max_eps_player[/code], C2): a fixed one-second window on
## the monotonic clock. It protects against a dev loop; the excess is dropped and counted as
## [code]eps_limit[/code]. Only new rows count: essential events never pass through it, and an
## occurrence merged into an [code]agg[/code] that is already open does not consume the budget.

const WINDOW_MS: int = 1000

var _window_start: int = 0
var _count: int = 0
var _started: bool = false


func allow(now_ticks: int, max_per_second: int) -> bool:
	if not _started or now_ticks - _window_start >= WINDOW_MS or now_ticks < _window_start:
		_started = true
		_window_start = now_ticks
		_count = 0
	if _count >= max_per_second:
		return false
	_count += 1
	return true
