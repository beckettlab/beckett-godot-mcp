# Beckett - MCP for Godot (Lite)

Zero-sidecar Model Context Protocol server embedded in the Godot 4 editor.
No Node.js, no Python, no second process.

Install: the Asset Store and the Asset Library put this folder at
res://addons/beckett/ for you. From a zip, extract it into your project root
so this folder ends up at res://addons/beckett/. Then enable the plugin in
Project Settings > Plugins; it auto-starts and writes .mcp.json so Claude /
Cursor / VS Code connect over local HTTP. Try "get_scene_tree". Setup for
other clients, docs and issues: https://github.com/beckettlab/beckett-godot-mcp

This free Lite edition does the whole basic loop AND lets the AI SEE your
running game: it inspects any node via reflection, authors scenes/scripts/
resources (every script parse-checked before it touches disk), runs the game and
your own GUT or gdUnit4 tests, and reads the screen + live scene tree + runtime
state to tell you what is wrong.
It sees the running game and does not drive it: the game-side runtime ships here as
MIT source, but Lite's tools never send input or other drive commands, and its
bridge refuses them.

The AI can take back what it changed, without git: batch_execute with op=undo
returns the files, project settings and scenes of its session to what they were.
dry_run=true lists all of it first, and what you changed since is left alone.

The Full edition makes the AI the playtester - it drives the game (presses the
buttons, drives input, asserts the results) - and adds animation tools,
background exports, and the bundled knowledge packs:
https://beckettlabs.itch.io/beckett-godot-mcp

MIT licensed (see LICENSE in this folder). Beckett is a third-party tool,
not affiliated with or endorsed by the Godot Foundation.
