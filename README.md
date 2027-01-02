<p align="center"><img src="assets/banner.jpg" alt="Zi. Hold a key. Speak. It’s typed."></p>

Dictation for the Mac, in 75 languages. Hold <kbd>⌥ Space</kbd>, speak, let go: your words land where the cursor is.

- **Private:** speech is recognized on your Mac. Zi only goes online to download a language.
- **Small:** a 44 MB app, using about 70 MB of memory.
- **Live:** see the words as you say them.
- **Hackable:** rewrite the text with a shell script before it's pasted.

<p align="center"><img src="assets/overlay.jpg" width="640" alt="Words appearing on a glass strip while speaking"></p>

## Install

Needs an Apple silicon Mac with macOS 15 or later, [Blood](https://blood-lang.org) 0.0.28, Rust and the Xcode command line tools.

```sh
git clone https://github.com/DeluxeOwl/zi && cd zi
./build.sh --install
```

Allow the microphone when macOS asks. To let Zi paste, click **Allow…** in its settings and turn on its switch:

<p align="center"><img src="assets/allow-27.png" width="480" alt="System Settings, Privacy & Security, Device Control and Data Access: turn on the switch next to Zi"></p>

Before macOS 27, the list is called *Accessibility*. Rebuilding Zi can make macOS forget the permission: remove Zi from
the list with **−**, then click **Allow…** again.

Then pick your language: Romanian and Albanian are built in, others download once, 30–40 MB each.

## Use

| | |
|---|---|
| Hold <kbd>⌥ Space</kbd> | dictate |
| <kbd>Esc</kbd> while dictating | cancel |
| Open Zi again | settings |
| `/Applications/Zi.app/Contents/MacOS/zi talk.m4a` | print what's said in a file |

<p align="center"><img src="assets/settings.jpg" width="480" alt="Settings: language, shortcut, microphone, look and hooks"></p>

## Hooks

Any executable in `~/Library/Application Support/Zi/hooks` can change the text: it comes in on stdin, and what the hook
prints is pasted.

```bash
#!/bin/bash
# 10-shout
tr a-z A-Z
```

- Hooks run in name order, each on the previous one's output.
- `$1` is the language, such as `en`.
- One that fails or takes over 30 seconds is skipped.

[`10-remove-diacritics`](hooks/10-remove-diacritics) is ready to copy: *Știu că* → *Stiu ca*.

## Develop

The app is [Blood](https://blood-lang.org), starting in [`main.blood`](main.blood). What macOS needs in Objective-C is in
[`native/mac.m`](native/mac.m). `blood test` runs the tests; [docs/publishing.md](docs/publishing.md) covers releases.

## Credits

[tinyasr](https://github.com/dkaraush/tinyasr) does the listening (Apache 2.0; its models were trained mainly on
[YODAS](https://huggingface.co/datasets/espnet/yodas3), CC BY 3.0). [Silero VAD](https://github.com/snakers4/silero-vad)
finds the speech (MIT).
