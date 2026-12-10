extends RefCounted
## Client-generated IDs (contracts, "Regras gerais"): prefixed, lowercase, hyphenated UUIDv7.

const PLAYER_PREFIX: String = "p_"
const SESSION_PREFIX: String = "s_"


## RFC 9562 UUIDv7: 48-bit Unix time in ms, version 7, variant 10, 74 random bits from [Crypto].
## [param unix_ms] defaults to now.
static func uuid7(unix_ms: int = -1) -> String:
	if unix_ms < 0:
		unix_ms = int(Time.get_unix_time_from_system() * 1000.0)
	var rnd: PackedByteArray = Crypto.new().generate_random_bytes(10)
	var b: PackedByteArray = PackedByteArray()
	b.resize(16)
	for i: int in 6:
		b[i] = (unix_ms >> (8 * (5 - i))) & 0xff
	b[6] = 0x70 | (rnd[0] & 0x0f)
	b[7] = rnd[1]
	b[8] = 0x80 | (rnd[2] & 0x3f)
	for i: int in 7:
		b[9 + i] = rnd[3 + i]
	var h: String = b.hex_encode()
	return "%s-%s-%s-%s-%s" % [h.substr(0, 8), h.substr(8, 4), h.substr(12, 4), h.substr(16, 4), h.substr(20, 12)]


static func new_player_id() -> String:
	return PLAYER_PREFIX + uuid7()


static func new_session_id() -> String:
	return SESSION_PREFIX + uuid7()


## True when [param id] is [param prefix] + a lowercase hyphenated UUIDv7.
static func is_valid(id: String, prefix: String) -> bool:
	var re: RegEx = RegEx.create_from_string(
		"^" + prefix + "[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"
	)
	var m: RegExMatch = re.search(id)
	return m != null and m.get_end() == id.length()
