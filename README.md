# Zi

Romanian dictation for the Mac. Hold ⌥Space, speak, release: the text is pasted where the cursor is. Escape cancels.
Runs offline with [tinyasr](https://github.com/dkaraush/tinyasr)'s `ro-sq` model.

    ./build.sh --install       # test, build, sign, put in /Applications, start
    dist/Zi.app/Contents/MacOS/zi file.m4a    # print what's said in a file

Needs [Blood](https://blood-lang.org) 0.0.28, Rust and the Xcode command line tools.

| File | |
|---|---|
| `main.blood` | the app loop |
| `app.blood` | what each key press does |
| `asr.blood` | tinyasr, and turning its events into text |
| `native/mac.m` | microphone, shortcut, menu, overlay, pasting |
| `vendor/tinyasr` | tinyasr's source, at the commit in `COMMIT` |
