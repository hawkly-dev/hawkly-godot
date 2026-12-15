# Hawkly for Godot

Game analytics for retention and player behavior. The Hawkly addon sends your game's sessions, scenes, performance,
errors and your own events to [Hawkly](https://hawkly.dev), where you see D1/D7/D30 retention, progression funnels,
sessions and your game's economy, in the dashboard or by asking Claude.

Hawkly is in closed beta: [join the waiting list](https://hawkly.dev/#waitlist) to get access.

## Requirements

- Godot **4.4 or later**, GDScript. Error events need Godot **4.5+**.
- Godot 3.x and .NET/C# builds are not supported.
- Windows, macOS, Linux, Android, iOS and Web exports. See
  [platform support](https://hawkly.dev/docs/godot-platforms/) for what differs on each one, especially the Web.

## Install

1. Download this repository ([zip](https://github.com/hawkly-dev/hawkly-godot/archive/refs/heads/main.zip)) and copy
   `addons/hawkly/` into your project's `addons/` folder.
2. In **Project › Project Settings › Plugins**, enable **Hawkly**. This registers the `Hawkly` autoload.
3. In the Hawkly dashboard, create your game and paste the `[hawkly]` snippet it shows into `project.godot`
   (`hawkly/public_key` and `hawkly/config_url`).
4. Run the game. Sessions, scenes, performance and errors are sent on their own.

## Usage

```gdscript
Hawkly.event("boss_killed", {"boss": "dragon"})
Hawkly.metric("level_time_s", 42.5, {"level": "level_3"})
Hawkly.progress("level_3", "complete")             # start | complete | fail
Hawkly.earn("gold", 50)
Hawkly.spend("gold", 30)
Hawkly.set_session_property("difficulty", "hard")  # describes the whole session; null removes it
Hawkly.set_scene(level)                            # only if levels swap inside a SubViewport or container
Hawkly.new_player()                                # once, when the game creates the first save

Hawkly.set_consent(false)                          # stop collecting and delete local data
Hawkly.forget_me()                                 # ask Hawkly to delete this player's data
var id: String = Hawkly.get_player_id()            # show it in your privacy screen
```

- Nothing heavy runs on the main thread: sending happens in a worker thread (on the Web, through the browser's
  `fetch`), with an offline queue (up to 5 MB or 48 h; 1 MB on the Web) that resumes on the next launch.
- Headless builds (dedicated servers, CI) never open a session.
- Never put personal data in events: no names, emails, chat text or precise location. The player id is random.

Full documentation: [hawkly.dev/docs](https://hawkly.dev/docs/).

## About this repository

This is a read-only mirror of the addon, published from Hawkly's main repository on every release; pull requests
can't be merged here. Questions and bug reports: open an issue or write to contato@hawkly.dev.

## License

[MIT](addons/hawkly/LICENSE).
