<!-- Location: plugins/video_compress/README.md -->

# video_compress — vendored copy (3.1.4)

This is a verbatim copy of the abandoned `video_compress` 3.1.4 package
(pub.dev, last release 2023), vendored into the Buraq repo because its
`android/build.gradle` cannot build under AGP 9.

## What changed

Only `android/build.gradle`. Everything else — Dart code, Kotlin code,
the `com.otaliastudios:transcoder:0.10.5` dependency, iOS/macOS code —
is untouched.

- Removed the `buildscript` block (AGP 8.1.1 + `kotlin-gradle-plugin`
  1.9.10 classpaths).
- `kotlin-android` is now applied **only on AGP < 9**; on AGP 9+ the
  built-in Kotlin extension is used (same conditional pattern as
  photo_manager 3.12.0, which already builds in this project).
- `compileSdkVersion 36`, Java/Kotlin target 17, `lintOptions` →
  `lint` block.
- Removed the `kotlin-stdlib-jdk8` dependency — the Kotlin plugin
  provides the stdlib (again, same as photo_manager).

## Why not upgrade the package instead

There is no newer version: 3.1.4 is the latest on pub.dev. The
maintainer abandoned it, so no AGP 9 fix will ever be published.

## If a maintained fork appears later

Delete this folder and switch `pubspec.yaml` back to the hosted
dependency (`video_compress: ^x.y.z`).
