# Zi

Dictation for the Mac, in 75 languages. Hold ⌥Space, speak, release: the text is pasted where the cursor is. Escape cancels.
The shortcut, microphone and look are in Settings, in the menu or by opening Zi again.
Everything runs offline with [tinyasr](https://github.com/dkaraush/tinyasr). Romanian and Albanian are built in; picking
another language in Settings downloads its model once, about 35 MB.

    ./build.sh --install       # test, build, sign, put in /Applications, start
    dist/Zi.app/Contents/MacOS/zi file.m4a    # print what's said in a file

Needs [Blood](https://blood-lang.org) 0.0.28, Rust and the Xcode command line tools.

## Hooks

A hook changes the text before it's pasted. It's any executable file in `~/Library/Application Support/Zi/hooks`
(Settings → Hooks → Open Folder): the text comes in on stdin, and what it prints is pasted. The language is its first
argument. Hooks run in the order of their names, each on what the last one printed. One that fails, or takes longer than
30 seconds, is skipped.

[`hooks/10-remove-diacritics`](hooks/10-remove-diacritics) turns "Știu că" into "Stiu ca". To use it:

    cp hooks/10-remove-diacritics ~/Library/Application\ Support/Zi/hooks/

## Files

| File | |
|---|---|
| `main.blood` | the app loop |
| `app.blood` | what each key press does |
| `settings.blood` | what can be changed, and how it's saved |
| `languages.blood` | the languages, and the models they need |
| `hooks.blood` | running the hooks |
| `asr.blood` | tinyasr, and turning its events into text |
| `native/mac.m` | microphone, shortcut, menu, glass, settings window, downloads, pasting |
| `assets` | the icon; `swift assets/make-icon.swift` rebuilds `Zi.icns` |
| `vendor/tinyasr` | tinyasr's source, at the commit in `COMMIT` |

## Publish a version

The Mac app needs a **Developer ID Application** certificate, which comes with the paid Apple Developer Program.
Without one, `./build.sh` still makes an app for your own Mac.

**Once:** create the certificate at [developer.apple.com](https://developer.apple.com/account/resources/certificates),
then save an [app-specific password](https://account.apple.com) for notarization:

    xcrun notarytool store-credentials zi --apple-id YOU@EXAMPLE.COM --team-id YOUR_TEAM_ID

**Each version:**

1. Raise the version in `Info.plist` (`CFBundleShortVersionString`, and `CFBundleVersion` by one) and `package.blood`.

2. Build it, signed for other Macs:

       ZI_SIGN="Developer ID Application" ./build.sh

3. Have Apple notarize it, then attach the result to the app:

       ditto -c -k --keepParent dist/Zi.app dist/Zi.zip
       xcrun notarytool submit dist/Zi.zip --keychain-profile zi --wait
       xcrun stapler staple dist/Zi.app
       spctl -a -vv dist/Zi.app        # should say: accepted, Notarized Developer ID
       ditto -c -k --keepParent dist/Zi.app dist/Zi.zip

4. Commit, push, and release:

       git commit -am "Zi 0.2.0" && git push
       GH_TOKEN=$(gh auth token -u DeluxeOwl) gh release create v0.2.0 dist/Zi.zip --generate-notes

While the repository is private, only people with access to it can download the release.
