# kotlinx.serialization: keep generated serializers of the @Serializable models of :core (and any in the app).
# The library also ships rules; these cover the explicit .serializer() lookups.
-keepattributes *Annotation*, InnerClasses
-keepclassmembers class com.deskremote.** {
    *** Companion;
    kotlinx.serialization.KSerializer serializer(...);
}
-keep,includedescriptorclasses class com.deskremote.**$$serializer { *; }

# OkHttp optional TLS providers.
-dontwarn okhttp3.internal.platform.**
-dontwarn org.conscrypt.**
-dontwarn org.bouncycastle.**
-dontwarn org.openjsse.**

# Tink (pulled in by androidx.security:security-crypto) references compile-only annotations; without these R8 fails
# the release build with "Missing class com.google.errorprone.annotations.*".
-dontwarn com.google.errorprone.annotations.**
-dontwarn javax.annotation.**
-dontwarn com.google.api.client.http.**
-dontwarn org.joda.time.**

# Embedded mesh node (gomobile): the Go side calls these classes and the Kotlin Platform implementation through JNI.
-keep class go.** { *; }
-keep class com.deskremote.network.** { *; }
-keep class * implements com.deskremote.network.deskmesh.Platform { *; }
-dontwarn com.deskremote.network.**
