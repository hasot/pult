# Releasing Pult

Releases are a DMG (drag to Applications) and a zip of `Pult.app`, attached to a GitHub release.
Everything is produced by one script:

```bash
bin/make-release.sh
```

It builds a universal (arm64 + x86_64) release binary in `.build-app/` (kept apart from `.build/` so it
never fights a concurrent `swift build` over the lock), assembles `dist/Pult.app`, and writes:

- `dist/Pult-<version>.dmg`, with Pult.app and an `/Applications` shortcut
- `dist/Pult-<version>.zip` (`ditto -c -k --keepParent`)
- `dist/Pult-<version>.sha256`

At the end it prints the `gh release create` command. It does not run it unless you pass `--publish`,
and even then it creates a **draft** release that you publish on GitHub after checking it.

The version comes from the `VERSION` file (or `PULT_VERSION`). The build number (`CFBundleVersion`) is the
git commit count (or `PULT_BUILD`). The icon is `Resources/AppIcon.icns`, drawn by `scripts/make-icon.swift`;
re-run `swift scripts/make-icon.swift Resources/AppIcon.icns` after changing the drawing.

## Two modes

| | Ad-hoc (default) | Developer ID |
|---|---|---|
| Needs | nothing | Developer ID Application certificate + notarytool profile |
| Env | none | `PULT_SIGN_ID`, `PULT_NOTARY_PROFILE` |
| Signature | ad-hoc (`codesign -s -`) | Developer ID, hardened runtime, secure timestamp |
| Notarized / stapled | no | app and DMG |
| What users see | Gatekeeper blocks the first launch; they must allow it (README, Install) | normal "downloaded from the internet" prompt |

Ad-hoc builds are fine for testers and for people who follow the README. For a smooth public release, use
Developer ID.

## One-time setup for Developer ID

You need a paid Apple Developer Program membership. Only the **Account Holder** of the team can create a
Developer ID Application certificate.

1. **Certificate.** Xcode → Settings → Accounts → select the team → **Manage Certificates…** → **+** →
   **Developer ID Application**. It lands in your login keychain. Check:

   ```bash
   security find-identity -v -p codesigning
   # … "Developer ID Application: Your Name (TEAMID)"
   ```

2. **App-specific password.** On [appleid.apple.com](https://appleid.apple.com) → Sign-In and Security →
   App-Specific Passwords → generate one (for example "pult-notary").

3. **notarytool profile** in the keychain:

   ```bash
   xcrun notarytool store-credentials pult \
     --apple-id you@example.com \
     --team-id TEAMID \
     --password abcd-efgh-ijkl-mnop
   ```

   (An App Store Connect API key works too: `--key AuthKey_XXXX.p8 --key-id XXXX --issuer <uuid>`.)

## Making a release

1. Bump `VERSION`, commit, and push.
2. Build, sign, notarize and staple:

   ```bash
   PULT_SIGN_ID="Developer ID Application: Your Name (TEAMID)" \
   PULT_NOTARY_PROFILE=pult \
   bin/make-release.sh
   ```

   Notarization is submitted twice (the app, then the DMG) and each wait takes a few minutes. If Apple
   rejects a submission the script prints the notarization log and stops.

3. Verify:

   ```bash
   codesign --verify --deep --strict --verbose=2 dist/Pult.app
   codesign -dv --verbose=4 dist/Pult.app 2>&1 | grep -E 'Authority|TeamIdentifier|flags'   # runtime flag set
   spctl -a -vvv -t exec dist/Pult.app          # "accepted", "source=Notarized Developer ID"
   spctl -a -vvv -t open --context context:primary-signature dist/Pult-*.dmg
   xcrun stapler validate dist/Pult.app
   xcrun stapler validate dist/Pult-*.dmg
   lipo -archs dist/Pult.app/Contents/MacOS/Pult   # x86_64 arm64
   ```

   (`spctl` only means something if Gatekeeper is on: `spctl --status` should say `assessments enabled`.)

4. Publish: run the `gh release create v<version> …` command the script printed (or re-run the script with
   `--publish`). It creates a draft release. If the tag `v<version>` does not exist yet, `gh` creates it from
   the default branch, so push your commit first. Review the draft on GitHub and publish it.

While the repository is private, release assets can only be downloaded by people with access to it, and the
README's "Releases" link 404s for everyone else.

## CI

- `.github/workflows/ci.yml` runs `swift build -c release` on `macos-15` (latest stable Xcode) for pushes
  to `main` and pull requests, plus a syntax check of the scripts in `bin/`.
- `.github/workflows/release.yml` runs on tags `v*`: `PULT_VERSION=<tag without v> bin/make-release.sh --publish`,
  which uploads the DMG, zip and checksums to a **draft** release and also keeps them as a workflow artifact.
  So the tag should match `VERSION`.

Without secrets the release workflow still succeeds and produces an ad-hoc build. To sign and notarize in CI,
add these repository secrets (Settings → Secrets and variables → Actions):

| Secret | Value |
|---|---|
| `MACOS_CERTIFICATE_P12` | base64 of the exported Developer ID Application certificate with its private key: Keychain Access → right-click the certificate → Export → `.p12`, then `base64 -i cert.p12 \| pbcopy` |
| `MACOS_CERTIFICATE_PASSWORD` | the password you set when exporting the `.p12` |
| `NOTARY_APPLE_ID` | Apple ID email of the developer account |
| `NOTARY_TEAM_ID` | 10-character Team ID |
| `NOTARY_PASSWORD` | app-specific password from appleid.apple.com |

With only the certificate secrets the build is signed but not notarized. The workflow imports the
certificate into a temporary keychain, finds the `Developer ID Application` identity there, and stores the
notary profile in the same keychain (`PULT_NOTARY_KEYCHAIN`).

## Script reference

`bin/build-app.sh` (also used on its own, writes `./Pult.app` by default):

| Variable | Meaning |
|---|---|
| `PULT_VERSION` | marketing version, default `VERSION` file |
| `PULT_BUILD` | `CFBundleVersion`, default git commit count |
| `PULT_ARCH` | `universal` (default; falls back to the host arch if the toolchain cannot build both) or `native` |
| `PULT_SIGN_ID` | signing identity; unset means ad-hoc |
| `PULT_APP_DIR` | where to put Pult.app (default repo root; `make-release.sh` uses `dist/`) |
| `PULT_SCRATCH` | SwiftPM scratch path, default `.build-app` |

`bin/make-release.sh` adds `PULT_NOTARY_PROFILE`, `PULT_NOTARY_KEYCHAIN`, `PULT_REPO` (default `hasot/pult`)
and the `--publish` flag.

Universal builds use `swift build --arch arm64 --arch x86_64`, which needs full Xcode (not just the Command
Line Tools). With CLT only, the script falls back to the host architecture and says so.
