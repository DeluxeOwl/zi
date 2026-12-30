# Publish a version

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
       gh release create v0.2.0 dist/Zi.zip --generate-notes
