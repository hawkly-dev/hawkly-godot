extends RefCounted
## The page side of the Web export (no threads needed): a small script installed once in the page
## ([code]window.__hawkly[/code]) that the SDK calls through [JavaScriptBridge].
## [br][br]
## - Requests run on the browser's [code]fetch[/code]; the batch JSON is gzipped by the browser
##   ([code]CompressionStream[/code], off the game's frame). Results come back through [member on_result],
##   between frames.
## - [method send_now] starts a [code]keepalive[/code] request at once, for a tab that is closing: the
##   browser finishes it after the page is gone. Keepalive bodies in flight share a ~64 KB budget.
## - Key-value storage on [code]localStorage[/code] (synchronous, survives a closing tab), with keys under a
##   per-game namespace: sites such as itch.io serve every game from one origin.
## - Page lifecycle through [member on_page]: [code]visibility[/code] (visible: bool), [code]pagehide[/code]
##   and [code]pageshow[/code] (restored from the back/forward cache).

## Bytes of keepalive bodies in flight at once (browsers allow 64 KiB; some room for headers).
const KEEPALIVE_MAX_BYTES: int = 60000
## A request is abandoned after this long, like the native transport.
const REQUEST_TIMEOUT_MS: int = 15000

## Installed once per page. Method names avoid Object's own (get, set): JavaScriptObject would not forward them.
const PAGE_SCRIPT: String = """
(function () {
	if (window.__hawkly) return;
	const REQUEST_TIMEOUT_MS = __TIMEOUT__;
	const KEEPALIVE_MAX_BYTES = __KEEPALIVE__;
	const h = {};
	let store = null;
	try {
		store = window.localStorage;
		store.setItem('__hawkly_probe', '1');
		store.removeItem('__hawkly_probe');
	} catch (e) {
		store = null;
	}
	h.persistent = store !== null;
	h.gzip = typeof CompressionStream === 'function';
	h.kvGet = (k) => { try { return store.getItem(k); } catch (e) { return null; } };
	h.kvSet = (k, v) => { try { store.setItem(k, v); return true; } catch (e) { return false; } };
	h.kvRemove = (k) => { try { store.removeItem(k); } catch (e) {} };
	h.kvKeys = (prefix) => {
		const out = [];
		try {
			for (let i = 0; i < store.length; i++) {
				const k = store.key(i);
				if (k !== null && k.startsWith(prefix)) out.push(k);
			}
		} catch (e) {}
		return JSON.stringify(out);
	};
	h.online = () => navigator.onLine !== false;
	h.visible = () => document.visibilityState !== 'hidden';
	h.onResult = null;
	h.onPage = null;
	let keepaliveBytes = 0;
	const finish = (id, status, headers, body, error) => { if (h.onResult) h.onResult(id, status, headers, body, error); };
	const decode64 = (b64) => {
		const bin = atob(b64);
		const out = new Uint8Array(bin.length);
		for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
		return out;
	};
	// kind: none (no body), text (UTF-8), gzip (text gzipped here), base64 (bytes as they are).
	h.send = (id, method, url, headersJson, kind, data, keepalive) => {
		(async () => {
			const ctl = typeof AbortController === 'function' ? new AbortController() : null;
			const timer = ctl ? setTimeout(() => ctl.abort(), REQUEST_TIMEOUT_MS) : 0;
			let size = 0;
			let counted = false;
			try {
				let body;
				if (kind === 'gzip') {
					const stream = new Blob([data]).stream().pipeThrough(new CompressionStream('gzip'));
					body = new Uint8Array(await new Response(stream).arrayBuffer());
				} else if (kind === 'text') {
					body = new TextEncoder().encode(data);
				} else if (kind === 'base64') {
					body = decode64(data);
				}
				size = body ? body.byteLength : 0;
				const useKeepalive = keepalive && keepaliveBytes + size <= KEEPALIVE_MAX_BYTES;
				if (useKeepalive) { keepaliveBytes += size; counted = true; }
				const response = await fetch(url, {
					method, body, headers: JSON.parse(headersJson), keepalive: useKeepalive,
					mode: 'cors', credentials: 'omit', cache: 'no-store', signal: ctl ? ctl.signal : undefined,
				});
				const headers = {};
				response.headers.forEach((value, key) => { headers[key.toLowerCase()] = value; });
				const text = await response.text();
				finish(id, response.status, JSON.stringify(headers), text, '');
			} catch (e) {
				finish(id, 0, '{}', '', String((e && e.name) || e));
			} finally {
				if (timer) clearTimeout(timer);
				if (counted) keepaliveBytes -= size;
			}
		})();
	};
	h.sendNow = (url, headersJson, b64) => {
		try {
			const body = decode64(b64);
			if (keepaliveBytes + body.byteLength > KEEPALIVE_MAX_BYTES) return false;
			keepaliveBytes += body.byteLength;
			fetch(url, {
				method: 'POST', body, headers: JSON.parse(headersJson), keepalive: true, mode: 'cors', credentials: 'omit',
			}).catch(() => {}).finally(() => { keepaliveBytes -= body.byteLength; });
			return true;
		} catch (e) {
			return false;
		}
	};
	const page = (what, value) => { if (h.onPage) h.onPage(what, value); };
	document.addEventListener('visibilitychange', () => page('visibility', document.visibilityState !== 'hidden'));
	window.addEventListener('pagehide', () => page('pagehide', true));
	window.addEventListener('pageshow', (e) => { if (e.persisted) page('pageshow', true); });
	window.__hawkly = h;
})();
"""

## (id: int, status: int, headers: Dictionary, body: String, error: String)
var on_result: Callable
## (what: String, value: bool)
var on_page: Callable

var _page: JavaScriptObject = null
var _namespace: String = ""
var _result_callback: JavaScriptObject = null
var _page_callback: JavaScriptObject = null


## [param key_prefix] prefixes every storage key (one per game).
func _init(key_prefix: String) -> void:
	_namespace = key_prefix
	JavaScriptBridge.eval(
		PAGE_SCRIPT.replace("__TIMEOUT__", str(REQUEST_TIMEOUT_MS)).replace("__KEEPALIVE__", str(KEEPALIVE_MAX_BYTES)), true
	)
	_page = JavaScriptBridge.get_interface("__hawkly")
	if _page == null:
		return
	_result_callback = JavaScriptBridge.create_callback(_on_js_result)
	_page_callback = JavaScriptBridge.create_callback(_on_js_page)
	_page.onResult = _result_callback
	_page.onPage = _page_callback


## False outside a browser, or when the page script could not be installed.
func available() -> bool:
	return _page != null


## localStorage works (not blocked by the browser or the embedding page).
func persistent() -> bool:
	return _page != null and bool(_page.persistent)


## The browser gzips request bodies (CompressionStream: Chrome 80, Firefox 113, Safari 16.4).
func can_gzip() -> bool:
	return _page != null and bool(_page.gzip)


func online() -> bool:
	return _page == null or bool(_page.online())


func visible() -> bool:
	return _page == null or bool(_page.visible())


## Starts a request; the result arrives later through [member on_result]. [param kind]: none, text,
## gzip (the browser gzips [param data]) or base64 (bytes sent as they are).
func send(id: int, method: String, url: String, headers: Dictionary, kind: String, data: String, keepalive: bool) -> void:
	if _page == null:
		return
	_page.send(id, method, url, JSON.stringify(headers), kind, data, keepalive)


## POSTs [param body] with keepalive right now (the page may be closing). False when the keepalive
## budget is used up or the browser refused it.
func send_now(url: String, headers: Dictionary, body: PackedByteArray) -> bool:
	if _page == null:
		return false
	return bool(_page.sendNow(url, JSON.stringify(headers), Marshalls.raw_to_base64(body)))


# Key-value storage (storage.gd)

func get_item(key: String) -> Variant:
	if _page == null:
		return null
	var value: Variant = _page.kvGet(_namespace + key)
	return value if value is String else null


func set_item(key: String, value: String) -> bool:
	return _page != null and bool(_page.kvSet(_namespace + key, value))


func remove_item(key: String) -> void:
	if _page != null:
		_page.kvRemove(_namespace + key)


func keys(prefix: String) -> PackedStringArray:
	var out: PackedStringArray = []
	if _page == null:
		return out
	var parsed: Variant = JSON.parse_string(str(_page.kvKeys(_namespace + prefix)))
	if parsed is Array:
		for key: Variant in parsed:
			out.append(str(key).substr(_namespace.length()))
	return out


func _on_js_result(args: Array) -> void:
	if not on_result.is_valid() or args.size() < 5:
		return
	var headers: Variant = JSON.parse_string(str(args[2]))
	on_result.call(int(args[0]), int(args[1]), headers if headers is Dictionary else {}, str(args[3]), str(args[4]))


func _on_js_page(args: Array) -> void:
	if on_page.is_valid() and args.size() >= 2:
		on_page.call(str(args[0]), bool(args[1]))
