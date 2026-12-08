# T3 Pet

A desktop pet for T3 Code, like the Codex pet but driven by T3 Code's local state. macOS only.

- Animates from T3 Code's local database (`~/.t3/userdata/statev2.sqlite`, read-only): working, waiting for you, ready, failed.
- A bell with a badge counts the threads that need your attention.
- Hover the pet to start a new thread, typed or by voice with Hex. Click it for the activity list, where you can open, reply to or dismiss threads.
- ⌃⇧Space starts a new thread by voice.
- Drag it anywhere. Right-click for size and quit.

## Requirements

- macOS 14 or later with the Swift toolchain (Xcode or Command Line Tools)
- T3 Code desktop, with the `t3` CLI at `~/.t3/bin/t3`
- Hex, for voice (optional)

## Install

The repo ships no pet art. Pick a pet on [petdex.dev](https://petdex.dev), download its sprite sheet, and convert it to `spritesheet.png` in this folder:

```sh
sips -s format png ~/Downloads/sprite.webp --out spritesheet.png
./install.sh
```

`install.sh` builds `~/Applications/T3 Pet.app`, installs a login LaunchAgent (`dev.t3pet.agent`) and starts the pet.

Sprite sheets use the Codex / Petdex pet format: 192×208 cells, 8 columns, and 9 rows (or 11 with look-around rows). To change pets, replace `spritesheet.png` and run `./install.sh` again.

## Uninstall

```sh
launchctl bootout gui/$(id -u)/dev.t3pet.agent
rm -rf ~/Applications/T3\ Pet.app ~/Library/LaunchAgents/dev.t3pet.agent.plist
```

## License

MIT
