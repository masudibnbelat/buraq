# Buraq release ProGuard rules (R8). The Flutter Gradle plugin already
# applies Flutter's own rules; these only keep the parts R8 cannot see
# through reflection — the media libraries (video/audio) and the
# Flutter embedding. Without these, shrinking can strip classes that
# plugins load at runtime.

-keep class io.flutter.** { *; }
-keep class io.flutter.plugins.** { *; }

# video_player (ExoPlayer / media3) and audioplayers / record.
-keep class com.google.android.exoplayer2.** { *; }
-keep class androidx.media3.** { *; }
-keep class xyz.luan.audioplayers.** { *; }
-keep class com.llfbandit.record.** { *; }

# Keep annotations, signatures and inner classes (method channels + JSON).
-keepattributes *Annotation*, Signature, InnerClasses, EnclosingMethod
-dontwarn com.google.android.exoplayer2.**
-dontwarn androidx.media3.**

# Flutter's embedding references Play Core (split install / deferred
# components) which is NOT in the APK classpath — R8 fails the build
# with "Missing class com.google.android.play.core.*". Those classes are
# only used for Play Store deferred components, dead code in a normal
# APK, so silence the warning and let R8 strip them.
-dontwarn com.google.android.play.core.**
