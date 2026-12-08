# T3 Pet

A desktop pet for T3 Code, like the Codex pet but driven by T3 Code's local state.

- Animates from `~/.t3/userdata/statev2.sqlite`: running, waiting for you, ready, failed.
- A bell with a badge counts the threads that need your attention.
- Hover to start a new thread by typing or by voice (Hex). Click for the activity list with open, reply and dismiss.
- ⌃⇧Space starts a new thread by voice.

## Install

```sh
./install.sh
```

This builds `~/Applications/T3 Pet.app` and a login LaunchAgent (`dev.t3pet.agent`), then starts it.

## Changing the pet

`spritesheet.png` is the active pet. It uses the Codex / Petdex pet format: 192×208 cells, 8 columns, 9 rows (or 11 with look rows). Copy `curly.png` or `clippy.png` over it, or any sheet from petdex.dev, and run `./install.sh` again.
