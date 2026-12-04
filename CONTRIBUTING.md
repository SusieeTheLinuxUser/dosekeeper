# Contributing to DoseKeeper

DoseKeeper is a medication reminder for Android that actually rings — no account, no server, no network permission. Contributions of code, docs, and bug reports are welcome.

## Build and test

Requires the Android SDK and a Flutter release whose Dart SDK is 3.13.3 or newer (`sdk: ^3.13.3` in `pubspec.yaml`; CI uses Flutter 3.47.4). From the repo root:

```bash
flutter pub get
flutter analyze
flutter test
flutter test test/dst_test.dart   # clock-change test; CI also runs it with TZ set
flutter build apk --debug
(cd android && ./gradlew :app:testDebugUnitTest)   # native Kotlin unit tests
```

To install a debug build on a phone, keeping its data:

```bash
adb install -r build/app/outputs/flutter-apk/app-debug.apk
```

`adb install -r` only replaces the app if both builds are signed with the same key. A debug build uses the debug key, so it can't replace a release-signed install (signature mismatch). The only way around that is uninstalling first, which deletes all medications and history, so never do that on a phone you rely on.

Do not use `flutter install` or `flutter run` — both can uninstall the existing app first, which deletes all medications and dose history and cancels every alarm.

CI (on every push and PR to `dev` and `master`) runs `flutter analyze`, `flutter test` (including the DST test in two time zones), `flutter build apk --debug`, and the native `./gradlew :app:testDebugUnitTest`. Your PR is green when that check passes.

## Branches

`dev` is the default branch. Branch from `dev` and open PRs into `dev`. `master` is prod: releases are a PR from `dev` into `master`. Do not open other PRs into `master`.

## Commits

Keep commits and PRs small and focused. Say what changed and why in the commit message and PR description.

AI-assisted PRs are welcome. Say so in the PR description (which tool or model).

## Reporting bugs

Open a GitHub issue at <https://github.com/SusieeTheLinuxUser/dosekeeper/issues> with steps to reproduce, what you expected, what happened, and your Android version and phone model. Security problems: open an issue without exploit details, or say in the issue that it is a security problem and wait to be contacted.

## License

Contributions are under the repo's license, MIT — see [LICENSE](LICENSE).
