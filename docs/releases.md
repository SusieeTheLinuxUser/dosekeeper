# Releases and dev builds

## Stable release

1. Bump `version:` in `pubspec.yaml` with a PR into `dev`.
2. Open a PR from `dev` into `master` and merge it with a merge commit.
3. `git tag vX.Y.Z && git push origin vX.Y.Z` on `master`. `.github/workflows/release.yml` builds a
   signed APK and publishes a GitHub Release.

**The owner decides when there is a stable release.** `master` was merged at 1.1.7 and 1.2.0 without a
`v` tag. The owner chose a debug pre-release for 1.2.0.

### Signing

- `android/key.properties` and `android/keystore/release-key.jks`, both gitignored. The backup of the
  key is in `~/.android/keystores/` on the owner's PC. Without it, no update can ever install over a
  release install.
- CI reads the secrets `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD` and `ANDROID_KEY_ALIAS`,
  and refuses to publish without them.
- Without `key.properties`, a local release build uses the debug key.
- **The owner's phone runs a debug-signed build.** A release APK can't replace it. The move is: back
  up, uninstall, install the release, restore. That is the owner's decision, never an agent's.

## Dev build for the phone

A pre-release from `dev`, tagged `dev-X.Y.Z`. Never `vX.Y.Z-something`: `release.yml` matches
`v*.*.*` and would publish it as a stable release.

**Build it on the owner's PC.** Only that `~/.android/debug.keystore` matches the phone. A debug build
from CI or another machine has a different key and won't install, and the "fix" for that is the
uninstall that wipes everything.

1. Bump `version:` with a PR and merge it.
2. `git fetch origin`, then `git checkout --detach origin/dev` with a clean tree, so that the APK is
   built from the commit the tag points at.
3. `flutter build apk --debug`
4. `apksigner verify --print-certs` on the APK: the SHA-256 must match the previous dev APK
   (`05cbd6a6…5fb4`).
5. Copy it to `dosekeeper-X.Y.Z-debug.apk`.
6. `gh release create dev-X.Y.Z --prerelease --target <full SHA of dev>` with that file. A short SHA
   is rejected.

Debug builds show `-debug` after the version. Don't add an `applicationIdSuffix`: that would install
as a second, empty app.
