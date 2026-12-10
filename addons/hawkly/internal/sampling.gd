extends RefCounted
## Player sampling (C2 §4): one fixed number per player, [code]hash(salt + player_id) → [0, 1)[/code].
## Below [code]sampling.player_rate[/code] the player sends everything with [code]w = 1 / player_rate[/code];
## at or above it, nothing (not even sessions). Debug builds are never sampled.
## [br][br]
## Hash: sha256 of the UTF-8 text [code]salt + player_id[/code]; the first 4 bytes as a big-endian uint32,
## divided by 2^32. [code]packages/core[/code] has the same function and test vectors for the server.

const UINT32_RANGE: float = 4294967296.0


## The player's fixed number in [0, 1).
static func player_value(salt: String, player_id: String) -> float:
	var digest: PackedByteArray = (salt + player_id).sha256_buffer()
	var n: int = (digest[0] << 24) | (digest[1] << 16) | (digest[2] << 8) | digest[3]
	return n / UINT32_RANGE


## Weight of this player's events under [param config] (a validated C2 body, or empty): 0 when the
## player is out of the sample (sends nothing), 1 when every player sends (no [code]w[/code]),
## otherwise [code]1 / player_rate[/code]. Without a player or a [code]sampling[/code] block: 1.
static func weight(config: Dictionary, player_id: String, debug: bool) -> float:
	var sampling: Variant = config.get("sampling")
	if debug or player_id.is_empty() or not sampling is Dictionary:
		return 1.0
	var rate: float = float(sampling.get("player_rate", 1.0))
	if rate >= 1.0:
		return 1.0
	if player_value(str(sampling.get("salt", "")), player_id) < rate:
		return 1.0 / rate
	return 0.0
