extends Node
## Official NDVisibility Custom Metrics SDK for Godot 4.
##
## Batches custom gameplay and funnel metrics asynchronously to
## POST https://api.ndvisibility.com/v1/custom-metrics with automatic
## idempotency keys, UTC ISO 8601 timestamps, client-side validation,
## Retry-After handling on 429, and exponential backoff on 5xx errors.
##
## Security notice: Anything shipped in a game build can be extracted by players.
## Always use a WRITE-ONLY API key scoped to a single game for client telemetry.

signal flush_succeeded(accepted: int, duplicates: int, rejected: int)
signal flush_failed(status_code: int, message: String)

const DEFAULT_BASE_URL := "https://api.ndvisibility.com"
const INGEST_PATH := "/v1/custom-metrics"
const MAX_BATCH_SIZE := 100
const MAX_QUEUE_SIZE := 1000
const MAX_DIMENSIONS_PER_POINT := 5
const MAX_DIMENSION_VALUE_LENGTH := 64
const MAX_ABS_VALUE := 1e15
const MAX_RETRY_ATTEMPTS := 5
const VALID_UNITS := [
	"count",
	"percent",
	"seconds",
	"milliseconds",
	"bytes",
	"usd",
	"eur",
	"gbp",
	"none",
]

var game_id: String = ""
var api_key: String = ""
var base_url: String = DEFAULT_BASE_URL
var enabled: bool = true
var debug_logging: bool = false
var flush_interval_seconds: float = 10.0:
	set(value):
		flush_interval_seconds = maxf(1.0, value)
		if _flush_timer != null:
			_flush_timer.wait_time = flush_interval_seconds
var max_batch_size: int = MAX_BATCH_SIZE:
	set(value):
		max_batch_size = clampi(value, 1, MAX_BATCH_SIZE)

var _default_dimensions: Dictionary = {}
var _queue: Array[Dictionary] = []
var _in_flight_batch: Array[Dictionary] = []
var _is_flushing: bool = false
var _retry_count: int = 0
var _blocked_until_unix: float = 0.0

var _http: HTTPRequest
var _flush_timer: Timer
var _rng := RandomNumberGenerator.new()
var _metric_name_regex := RegEx.new()
var _dim_key_regex := RegEx.new()
var _id_regex := RegEx.new()
var _uuid_regex := RegEx.new()


func _ready() -> void:
	_rng.randomize()
	_metric_name_regex.compile("^[a-z][a-z0-9_.]{0,63}$")
	_dim_key_regex.compile("^[a-z0-9_]{1,32}$")
	_id_regex.compile("^[A-Za-z0-9_.:-]{1,64}$")
	_uuid_regex.compile("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")

	_http = HTTPRequest.new()
	_http.name = "NDVisibilityMetricsHTTP"
	_http.timeout = 15.0
	add_child(_http)
	_http.request_completed.connect(_on_request_completed)

	_flush_timer = Timer.new()
	_flush_timer.name = "NDVisibilityMetricsFlushTimer"
	_flush_timer.wait_time = flush_interval_seconds
	_flush_timer.one_shot = false
	_flush_timer.autostart = true
	add_child(_flush_timer)
	_flush_timer.timeout.connect(flush)


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_CLOSE_REQUEST or what == NOTIFICATION_APPLICATION_PAUSED:
		flush()


## Configure the SDK before sending metrics.
## Always use a write-only key limited to this game inside client builds.
func configure(
	p_game_id: String,
	p_api_key: String,
	p_default_dimensions: Dictionary = {},
	p_base_url: String = DEFAULT_BASE_URL
) -> void:
	game_id = p_game_id.strip_edges()
	api_key = p_api_key.strip_edges()
	base_url = p_base_url.strip_edges().trim_suffix("/")
	if base_url.is_empty():
		base_url = DEFAULT_BASE_URL
	set_default_dimensions(p_default_dimensions)

	if not _uuid_regex.search(game_id):
		_log_warn("game_id does not look like a UUID: '%s'" % game_id)


## Set dimensions automatically merged into every tracked point (per-call dimensions override defaults).
func set_default_dimensions(dimensions: Dictionary) -> void:
	_default_dimensions = _sanitize_dimensions(dimensions)


## Track a custom numeric metric point. Returns true if queued.
func track(
	metric_name: String,
	value: float = 1.0,
	unit: String = "none",
	dimensions: Dictionary = {},
	event_id: String = ""
) -> bool:
	if not enabled:
		return false

	var clean_name := metric_name.strip_edges()
	if not _is_valid_metric_name(clean_name):
		_log_warn("Invalid metric name '%s'. Must match ^[a-z][a-z0-9_.]{0,63}$ and not start with 'ndv.'." % clean_name)
		return false

	if is_nan(value) or is_inf(value) or absf(value) > MAX_ABS_VALUE:
		_log_warn("Invalid metric value for '%s': must be finite and within +/-1e15." % clean_name)
		return false

	var clean_unit := unit.strip_edges().to_lower()
	if not VALID_UNITS.has(clean_unit):
		_log_warn("Invalid unit '%s' for metric '%s'. Valid units: %s" % [unit, clean_name, ", ".join(VALID_UNITS)])
		return false

	var merged_dims := _default_dimensions.duplicate()
	for key in dimensions.keys():
		merged_dims[key] = dimensions[key]
	var clean_dims := _sanitize_dimensions(merged_dims)

	var clean_id := event_id.strip_edges()
	if clean_id.is_empty():
		clean_id = _generate_event_id()
	elif not _id_regex.search(clean_id):
		_log_warn("Invalid event_id '%s'. Falling back to generated ID." % clean_id)
		clean_id = _generate_event_id()

	var point: Dictionary = {
		"id": clean_id,
		"name": clean_name,
		"value": value,
		"unit": clean_unit,
		"timestamp": _utc_iso8601_now(),
	}
	if not clean_dims.is_empty():
		point["dimensions"] = clean_dims

	if _queue.size() >= MAX_QUEUE_SIZE:
		_queue.pop_front()
		_log_warn("Queue full (%d). Dropped oldest point." % MAX_QUEUE_SIZE)

	_queue.append(point)

	if _queue.size() >= max_batch_size:
		flush()

	return true


## Convenience helper for count metrics (e.g., tutorial_completed, boss_defeated).
func increment(metric_name: String, amount: float = 1.0, dimensions: Dictionary = {}, event_id: String = "") -> bool:
	return track(metric_name, amount, "count", dimensions, event_id)


## Convenience helper for millisecond timings (e.g., level_load_ms).
func timing_ms(metric_name: String, milliseconds: float, dimensions: Dictionary = {}, event_id: String = "") -> bool:
	return track(metric_name, milliseconds, "milliseconds", dimensions, event_id)


## Convenience helper for duration in seconds (e.g., session_duration_s).
func timing_seconds(metric_name: String, seconds: float, dimensions: Dictionary = {}, event_id: String = "") -> bool:
	return track(metric_name, seconds, "seconds", dimensions, event_id)


## Returns the number of queued points waiting to be sent.
func get_queued_count() -> int:
	return _queue.size()


## Discards all unsent points in memory.
func clear_queue() -> void:
	_queue.clear()


## Immediately flush up to max_batch_size queued points asynchronously.
func flush() -> void:
	if not enabled or _is_flushing or _queue.is_empty():
		return

	if game_id.is_empty() or api_key.is_empty():
		_log_warn("Cannot flush metrics: call configure(game_id, api_key) first.")
		return

	var now := Time.get_unix_time_from_system()
	if now < _blocked_until_unix:
		_log_debug("Flush paused due to backoff/Retry-After (%.1fs remaining)." % (_blocked_until_unix - now))
		return

	var count := mini(_queue.size(), max_batch_size)
	_in_flight_batch = _queue.slice(0, count)
	_queue = _queue.slice(count)
	_is_flushing = true

	var payload := {
		"gameId": game_id,
		"metrics": _in_flight_batch,
	}
	var body := JSON.stringify(payload)
	var headers := PackedStringArray([
		"Authorization: Bearer " + api_key,
		"Content-Type: application/json",
		"User-Agent: ndvisibility-godot/1.0.0",
	])

	var url := base_url + INGEST_PATH
	var err := _http.request(url, headers, HTTPClient.METHOD_POST, body)
	if err != OK:
		_is_flushing = false
		_requeue_in_flight_with_backoff("HTTPRequest.request() failed with error code %d" % err, 0)


func _on_request_completed(
	result: int,
	response_code: int,
	headers: PackedStringArray,
	body: PackedByteArray
) -> void:
	_is_flushing = false
	var body_text := body.get_string_from_utf8()

	if result != HTTPRequest.RESULT_SUCCESS:
		_requeue_in_flight_with_backoff("Network error (HTTPRequest result=%d)" % result, 0)
		return

	if response_code >= 200 and response_code < 300:
		_retry_count = 0
		_in_flight_batch.clear()
		var accepted := 0
		var duplicates := 0
		var rejected := 0
		var parsed: Variant = JSON.parse_string(body_text)
		if typeof(parsed) == TYPE_DICTIONARY:
			accepted = int(parsed.get("accepted", 0))
			duplicates = int(parsed.get("duplicates", 0))
			rejected = int(parsed.get("rejected", 0))
			if rejected > 0:
				_log_warn("Some metric points were rejected: %s" % JSON.stringify(parsed.get("rejections", [])))
		_log_debug("Flushed metrics: accepted=%d duplicates=%d rejected=%d" % [accepted, duplicates, rejected])
		flush_succeeded.emit(accepted, duplicates, rejected)

		if not _queue.is_empty():
			call_deferred("flush")
		return

	if response_code == 429:
		var retry_after := _parse_retry_after(headers)
		_blocked_until_unix = Time.get_unix_time_from_system() + maxf(retry_after, 60.0)
		_requeue_front(_in_flight_batch)
		_in_flight_batch.clear()
		var msg := "Daily quota reached (HTTP 429). Pausing flushes for %.0fs." % maxf(retry_after, 60.0)
		_log_warn(msg)
		flush_failed.emit(response_code, msg)
		return

	if response_code >= 500:
		_requeue_in_flight_with_backoff("Server error HTTP %d: %s" % [response_code, body_text], response_code)
		return

	# Permanent 4xx (400, 401, 403, 404, 413): drop batch instead of retrying forever.
	_in_flight_batch.clear()
	_retry_count = 0
	var err_msg := "Permanent error HTTP %d (batch dropped): %s" % [response_code, body_text]
	_log_warn(err_msg)
	flush_failed.emit(response_code, err_msg)


func _requeue_in_flight_with_backoff(reason: String, status_code: int) -> void:
	_retry_count += 1
	if _retry_count <= MAX_RETRY_ATTEMPTS:
		var delay := minf(pow(2.0, float(_retry_count)), 60.0)
		_blocked_until_unix = Time.get_unix_time_from_system() + delay
		_requeue_front(_in_flight_batch)
		_log_warn("%s. Retrying in %.0fs (attempt %d/%d)." % [reason, delay, _retry_count, MAX_RETRY_ATTEMPTS])
	else:
		_retry_count = 0
		_log_warn("%s. Max retries reached; dropping %d points." % [reason, _in_flight_batch.size()])
	_in_flight_batch.clear()
	flush_failed.emit(status_code, reason)


func _requeue_front(batch: Array[Dictionary]) -> void:
	if batch.is_empty():
		return
	var combined: Array[Dictionary] = []
	combined.append_array(batch)
	combined.append_array(_queue)
	if combined.size() > MAX_QUEUE_SIZE:
		combined = combined.slice(combined.size() - MAX_QUEUE_SIZE)
	_queue = combined


func _is_valid_metric_name(metric_name: String) -> bool:
	if metric_name.begins_with("ndv."):
		return false
	return _metric_name_regex.search(metric_name) != null


func _sanitize_dimensions(dimensions: Dictionary) -> Dictionary:
	var result: Dictionary = {}
	for raw_key in dimensions.keys():
		if result.size() >= MAX_DIMENSIONS_PER_POINT:
			_log_warn("Maximum of %d dimensions per point reached; extra dimensions ignored." % MAX_DIMENSIONS_PER_POINT)
			break
		var key := str(raw_key).strip_edges().to_lower()
		if not _dim_key_regex.search(key):
			_log_warn("Skipping invalid dimension key '%s' (must match ^[a-z0-9_]{1,32}$)." % key)
			continue
		var val := _strip_control_chars(str(dimensions[raw_key]).strip_edges())
		if val.is_empty():
			continue
		if val.length() > MAX_DIMENSION_VALUE_LENGTH:
			val = val.substr(0, MAX_DIMENSION_VALUE_LENGTH)
		result[key] = val
	return result


func _strip_control_chars(text: String) -> String:
	var out := ""
	for i in range(text.length()):
		var code := text.unicode_at(i)
		if code >= 32 and code != 127:
			out += text[i]
	return out


func _utc_iso8601_now() -> String:
	return Time.get_datetime_string_from_system(true) + "Z"


func _generate_event_id() -> String:
	var parts := PackedStringArray([
		"%08x" % _rng.randi(),
		"%04x" % (_rng.randi() & 0xffff),
		"%04x" % ((_rng.randi() & 0x0fff) | 0x4000),
		"%04x" % ((_rng.randi() & 0x3fff) | 0x8000),
		"%08x%04x" % [_rng.randi(), _rng.randi() & 0xffff],
	])
	return "-".join(parts)


func _parse_retry_after(headers: PackedStringArray) -> float:
	for header in headers:
		var lower := header.to_lower()
		if lower.begins_with("retry-after:"):
			var val := header.substr(header.find(":") + 1).strip_edges()
			if val.is_valid_float():
				return maxf(1.0, val.to_float())
	return 60.0


func _log_debug(message: String) -> void:
	if debug_logging:
		print("[NDVisibilityMetrics] " + message)


func _log_warn(message: String) -> void:
	if debug_logging:
		push_warning("[NDVisibilityMetrics] " + message)
