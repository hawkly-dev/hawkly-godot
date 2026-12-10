extends RefCounted
## Built-in SDK defaults (C2 §7): the limits and session values used before the first config ever
## arrives. Mirrors [code]packages/contracts/generated/sdk-defaults.v1.json[/code] (generated from the
## flag code defaults); [code]tests/test_defaults.gd[/code] fails when the two drift apart.
## [br][br]
## The ingest URL is never built in (C2 §7): without a config the SDK collects but does not send.

const VALUES: Dictionary = {
	"ttl_s": 600,
	"flush": {
		"interval_s": 90,
		"interval_debug_s": 5,
		"max_events": 50,
		"max_bytes": 65536,
	},
	"limits": {
		"max_eps_player": 20,
		"max_event_bytes": 2048,
		"max_props": 20,
		"dedupe_window_ms": 1000,
		"max_queue_bytes": 5242880,
		"max_queue_age_h": 48,
	},
	"session": {
		"timeout_min": 30,
		"idle_min": 5,
		"state_save_s": 30,
	},
	"perf": {
		"interval_min": 5,
	},
}
