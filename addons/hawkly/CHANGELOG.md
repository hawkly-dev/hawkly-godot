# Changelog

Hawkly for Godot follows [semantic versioning](https://semver.org/): a new major version breaks the addon's API, a
minor version adds features without breaking it, and a patch version only fixes bugs.

## 0.3.0 · 2026-12-15

- `Hawkly.set_scene(node)`: names the scene for games that swap levels inside a node that stays put (a
  `SubViewport`, a level container), where `current_scene` never changes. `null` goes back to `current_scene`.

## 0.2.0 · 2026-12-14

- Web exports: batches go out through the browser's `fetch`, compressed by the browser, and data lives in
  `localStorage`. Closing the tab, reloading or leaving the page ends the session as `quit`; a hidden tab sends its
  batch right away and counts as away. `get_tree().quit()` no longer freezes the tab. See
  [Godot platform support](https://hawkly.dev/docs/godot-platforms/).

## 0.1.0 · 2026-12-10

- First public version.
