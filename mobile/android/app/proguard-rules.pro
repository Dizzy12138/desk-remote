# kotlinx.serialization: keep generated serializers of the :core models.
-keepattributes *Annotation*, InnerClasses
-keepclassmembers class com.deskremote.core.** {
    *** Companion;
    kotlinx.serialization.KSerializer serializer(...);
}
-keep,includedescriptorclasses class com.deskremote.core.**$$serializer { *; }
-dontwarn okhttp3.internal.platform.**
-dontwarn org.conscrypt.**
-dontwarn org.bouncycastle.**
-dontwarn org.openjsse.**
