# NDVisibility Custom Metrics SDK for Godot 4

Official open-source Godot 4 plugin for sending custom gameplay, demo funnel, and performance metrics to **[NDVisibility](https://www.ndvisibility.com)** and comparing them alongside your game page views, favorites, and outbound store clicks.

- **Zero dependencies** — pure GDScript using Godot's built-in `HTTPRequest` (works on Desktop, Mobile, and Web/HTML5 exports).
- **Non-blocking & batched** — queues points in memory and flushes automatically every 10 seconds, at 100 points, or on pause/exit.
- **Idempotent retries** — attaches a UTC ISO 8601 timestamp and unique `id` to every point so retries never double-count.
- **Smart backoff** — respects `Retry-After` on `429` daily quota limits, retries `5xx` with exponential backoff, and drops invalid `4xx` payloads safely.

---

## Installation

### Option 1: Godot Asset Library
1. Open the **AssetLib** tab in Godot 4.
2. Search for **NDVisibility Custom Metrics** and click **Download → Install**.
3. Go to **Project → Project Settings → Plugins** and enable **NDVisibility Custom Metrics**.

### Option 2: Manual / GitHub Release
1. Download the latest release zip from [GitHub Releases](https://github.com/ndvisibility/ndvisibility-godot/releases) (or clone this repo).
2. Copy `addons/ndvisibility_metrics/` into your project's `res://addons/ndvisibility_metrics/`.
3. Enable the plugin in **Project → Project Settings → Plugins**.

Enabling the plugin automatically registers the `NDVisibilityMetrics` Autoload singleton.

---

## Quickstart

Create an API key in [NDVisibility Account Settings → Developer API](https://www.ndvisibility.com/user/account?tab=developer) (or your Organization settings).

> **Security notice:** Anything shipped inside a game client can be extracted by players. When tracking from a Godot client, create a **write-only API key scoped to a single game**. For sensitive business metrics (such as revenue), send them from your own backend server instead.

```gdscript
extends Node

func _ready() -> void:
	# Configure once at startup
	NDVisibilityMetrics.configure(
		"00000000-0000-0000-0000-000000000000", # Your NDVisibility Game ID
		"ndv_live_your_write_only_key",         # Write-only key scoped to this game
		{
			"platform": OS.get_name().to_lower(),
			"build": ProjectSettings.get_setting("application/config/version", "0.1.0"),
		}
	)

	# Track a demo launch
	NDVisibilityMetrics.increment("demo_started")


func _on_level_completed(level_number: int, elapsed_ms: float) -> void:
	NDVisibilityMetrics.increment("level_completed", 1.0, {"level": str(level_number)})
	NDVisibilityMetrics.timing_ms("level_duration_ms", elapsed_ms, {"level": str(level_number)})


func _on_wishlist_button_pressed() -> void:
	NDVisibilityMetrics.increment("in_game_wishlist_clicked", 1.0, {"surface": "end_screen"})
	# Optionally flush right away before opening an external URL
	NDVisibilityMetrics.flush()
```

---

## API Reference

| Method | Description |
| --- | --- |
| `configure(game_id, api_key, default_dimensions = {}, base_url = "https://api.ndvisibility.com")` | Sets credentials, optional default dimensions merged into every point, and optional custom API base URL. |
| `track(name, value = 1.0, unit = "none", dimensions = {}, event_id = "")` | Queues a custom metric point. Returns `true` if valid and queued. |
| `increment(name, amount = 1.0, dimensions = {}, event_id = "")` | Shorthand for `track(name, amount, "count", dimensions, event_id)`. |
| `timing_ms(name, milliseconds, dimensions = {}, event_id = "")` | Shorthand for `track(name, milliseconds, "milliseconds", dimensions, event_id)`. |
| `timing_seconds(name, seconds, dimensions = {}, event_id = "")` | Shorthand for `track(name, seconds, "seconds", dimensions, event_id)`. |
| `flush()` | Immediately sends up to 100 queued points asynchronously. |
| `clear_queue()` | Clears unsent points in memory. |
| `get_queued_count()` | Returns the number of queued points waiting to be sent. |

### Valid Units
`count`, `percent`, `seconds`, `milliseconds`, `bytes`, `usd`, `eur`, `gbp`, `none`

### Signals
- `flush_succeeded(accepted: int, duplicates: int, rejected: int)`
- `flush_failed(status_code: int, message: String)`

### Configuration Properties
- `NDVisibilityMetrics.enabled = true` (set to `false` if the player opts out of telemetry)
- `NDVisibilityMetrics.debug_logging = true` (prints flush responses and client-side validation warnings)
- `NDVisibilityMetrics.flush_interval_seconds = 10.0` (minimum `1.0`)
- `NDVisibilityMetrics.max_batch_size = 100` (`1` to `100`)

---

## Links
- [Custom Metrics API Documentation](https://www.ndvisibility.com/developers/custom-metrics)
- [NDVisibility Platform](https://www.ndvisibility.com)
- [Unity SDK](https://github.com/ndvisibility/ndvisibility-unity) · [Unreal Engine SDK](https://github.com/ndvisibility/ndvisibility-unreal)

## License
MIT License — see [LICENSE](LICENSE).
