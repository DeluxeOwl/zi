# Zi

Romanian dictation for the Mac. Hold ⌥Space, speak, release: the text is pasted where the cursor is. Escape cancels.
The shortcut, microphone and look are in Settings, in the menu or by opening Zi again.
Runs offline with [tinyasr](https://github.com/dkaraush/tinyasr)'s `ro-sq` model.

    ./build.sh --install       # test, build, sign, put in /Applications, start
    dist/Zi.app/Contents/MacOS/zi file.m4a    # print what's said in a file

Needs [Blood](https://blood-lang.org) 0.0.28, Rust and the Xcode command line tools.

| File | |
|---|---|
| `main.blood` | the app loop |
| `app.blood` | what each key press does |
| `settings.blood` | what can be changed, and how it's saved |
| `asr.blood` | tinyasr, and turning its events into text |
| `native/mac.m` | microphone, shortcut, menu, glass, settings window, pasting |
| `assets` | the icon; `swift assets/make-icon.swift` rebuilds `Zi.icns` |
| `vendor/tinyasr` | tinyasr's source, at the commit in `COMMIT` |
