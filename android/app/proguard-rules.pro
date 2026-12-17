-dontwarn com.google.ar.sceneform.**
-dontwarn com.google.ar.**
-dontwarn com.google.devtools.build.android.desugar.runtime.**

# Insta360 SDK: loads classes by name from native code and JSON.
-keep class com.arashivision.** { *; }
-keep class com.insta360.** { *; }
-dontwarn com.arashivision.**
-dontwarn com.insta360.**

# Optional logging backend of slf4j (comes with the Insta360 SDK); not needed.
-dontwarn org.slf4j.impl.StaticLoggerBinder
