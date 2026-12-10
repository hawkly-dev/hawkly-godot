extends RefCounted
## Frame statistics for the [code]perf[/code] events (C1 §5), one window at a time. O(1) per frame:
## counters plus a histogram of fixed frame-time bands, never a list of frames.
## [br][br]
## - [code]fps_avg[/code] = frames / summed frame time.
## - [code]fps_min[/code] = the lowest frame rate over whole 1 s slices of the window (absent when
##   the window has no whole second of frames).
## - [code]frame_ms_p95[/code] = upper edge of the band holding the 95th percentile frame (capped at
##   the longest frame seen, which also covers the last, open-ended band).
## - [code]mem_mb[/code] = static memory, only in debug builds ([method OS.get_static_memory_usage]
##   is 0 in release); absent otherwise.

## Upper edges (ms) of the frame-time bands; one more band holds anything slower.
const BAND_EDGES_MS: PackedFloat64Array = [4.0, 8.0, 12.0, 16.7, 20.0, 25.0, 33.4, 40.0, 50.0, 66.7, 100.0, 150.0, 250.0, 500.0, 1000.0]
const FPS_SLICE_MS: float = 1000.0
## A longer gap is the app being suspended (mobile pause, debugger), not a frame: ignored.
const MAX_FRAME_MS: float = 10000.0
## Shorter windows are not reported (a scene left right after entering it).
const MIN_WINDOW_MS: int = 1000

var started: int = 0
var _frames: int = 0
var _frame_ms_sum: float = 0.0
var _max_frame_ms: float = 0.0
var _bands: PackedInt32Array = []
var _slice_frames: int = 0
var _slice_ms: float = 0.0
var _fps_min: float = -1.0
var _skip_next: bool = false
var _paused_at: int = -1  # monotonic ms the window was paused at (app out of focus), -1 when running


func _init() -> void:
	reset(0)


## Starts a new window at [param now] (monotonic ms).
func reset(now: int) -> void:
	started = now
	_paused_at = -1
	_frames = 0
	_frame_ms_sum = 0.0
	_max_frame_ms = 0.0
	_bands.resize(BAND_EDGES_MS.size() + 1)
	_bands.fill(0)
	_slice_frames = 0
	_slice_ms = 0.0
	_fps_min = -1.0


## Out of focus: the window stops at [param now] (frames are not counted meanwhile, see the client).
func pause(now: int) -> void:
	if _paused_at < 0:
		_paused_at = now


## Focus back: the window goes on, without the time spent out of focus.
func resume(now: int) -> void:
	if _paused_at >= 0:
		started += now - _paused_at
		_paused_at = -1


## The next frame spans a pause (focus back after the app was suspended): not counted.
func skip_next_frame() -> void:
	_skip_next = true


func add_frame(frame_ms: float) -> void:
	if _skip_next:
		_skip_next = false
		return
	if not (frame_ms > 0.0) or frame_ms > MAX_FRAME_MS:
		return
	_frames += 1
	_frame_ms_sum += frame_ms
	_max_frame_ms = maxf(_max_frame_ms, frame_ms)
	var band: int = 0
	while band < BAND_EDGES_MS.size() and frame_ms > BAND_EDGES_MS[band]:
		band += 1
	_bands[band] += 1
	_slice_frames += 1
	_slice_ms += frame_ms
	if _slice_ms >= FPS_SLICE_MS:
		var fps: float = _slice_frames * 1000.0 / _slice_ms
		_fps_min = fps if _fps_min < 0.0 else minf(_fps_min, fps)
		_slice_frames = 0
		_slice_ms = 0.0


## The [code]perf[/code] fields for the window up to [param now], or empty when it is too short
## or has no frames. [param mem_mb] < 0 leaves [code]mem_mb[/code] out.
func report(trigger: String, now: int, mem_mb: float) -> Dictionary:
	var dur: int = (_paused_at if _paused_at >= 0 else now) - started
	if _frames == 0 or _frame_ms_sum <= 0.0 or dur < MIN_WINDOW_MS:
		return {}
	var out: Dictionary = {
		"type": "perf",
		"trigger": trigger,
		"dur_ms": mini(dur, 4294967295),
		"fps_avg": _round1(_frames * 1000.0 / _frame_ms_sum),
	}
	if _fps_min >= 0.0:
		out["fps_min"] = _round1(_fps_min)
	out["frame_ms_p95"] = _round1(_p95())
	if mem_mb >= 0.0:
		out["mem_mb"] = _round1(mem_mb)
	return out


func _p95() -> float:
	var target: int = ceili(_frames * 0.95)
	var seen: int = 0
	for band: int in _bands.size():
		seen += _bands[band]
		if seen >= target:
			return minf(BAND_EDGES_MS[band], _max_frame_ms) if band < BAND_EDGES_MS.size() else _max_frame_ms
	return _max_frame_ms


## Static memory in MB in debug builds, else -1.
static func memory_mb() -> float:
	if not OS.is_debug_build():
		return -1.0
	var used: int = OS.get_static_memory_usage()
	return used / 1048576.0 if used > 0 else -1.0


static func _round1(value: float) -> float:
	return snappedf(value, 0.1)
