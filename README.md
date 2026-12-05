# Aula F75 Max Driver: Guitar Mode

A fork of [Aula F75 Max Driver](https://github.com/VitalyArt/Aula-F75-Max-Driver)
by [Vitaly](https://github.com/VitalyArt) that adds **Guitar Mode**: the
keyboard lighting follows your guitar.

**[Download the latest version](https://github.com/aadityaincode/Aula-F75-Max-Driver-Guitar/releases/latest)**

## What this fork adds

- A **Guitar** tab (macOS): the keyboard brightness follows how hard you play,
  and the lights fade as notes ring out.
- **Ignore Mac audio**: backing tracks played on the Mac don't light the
  keyboard, even when your audio interface loops them back.
- Your normal lighting comes back when Guitar Mode turns off.
- Exact RGB number inputs on colour pickers.

## Requirements

- macOS 14.2 or later (for ignoring Mac audio)
- The keyboard on its 2.4G receiver
- A guitar audio interface connected over USB

## Build

    make macos-run

Everything else (lighting, display, key mapping, Linux and Android) works as
in the original project; see its README.

## Credits

All original driver work is by Vitaly. This fork only adds Guitar Mode.

## License

MIT, same as the original. See [LICENSE](LICENSE).
