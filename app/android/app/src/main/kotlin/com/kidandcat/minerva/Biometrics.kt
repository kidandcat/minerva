package com.kidandcat.minerva

import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * The phone's fingerprint (or face), to confirm an order is the owner's when Minerva on the
 * desktop is not sure of their voice (lib/voice/biometrics.dart). The framework's
 * [BiometricPrompt] (Android 9+), so the activity stays a plain FlutterActivity.
 *
 * Channel minerva/auth, the same contract as on the Mac:
 *   available -> Boolean
 *   authenticate {title, reason, fallback?, cancel} -> ok | cancel | fallback | unavailable | failed
 *     (fallback: the label of the button that chooses the PIN; without it the button cancels)
 *   cancel     ends the check in progress (it answers cancel)
 */
class Biometrics(
    private val appContext: Context,
    private val activityProvider: () -> Activity?,
) : MethodChannel.MethodCallHandler {
    private var signal: CancellationSignal? = null
    private var pending: MethodChannel.Result? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "available" -> result.success(available())
            "authenticate" -> authenticate(
                call.argument<String>("title") ?: "",
                call.argument<String>("reason") ?: "",
                call.argument<String>("fallback"),
                call.argument<String>("cancel") ?: "",
                result,
            )
            "cancel" -> {
                signal?.cancel()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun available(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return false
        val ctx = activityProvider() ?: appContext
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val m = ctx.getSystemService(BiometricManager::class.java) ?: return false
            return m.canAuthenticate(BiometricManager.Authenticators.BIOMETRIC_STRONG) == BiometricManager.BIOMETRIC_SUCCESS
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            @Suppress("DEPRECATION")
            val m = ctx.getSystemService(BiometricManager::class.java) ?: return false
            @Suppress("DEPRECATION")
            return m.canAuthenticate() == BiometricManager.BIOMETRIC_SUCCESS
        }
        // Android 9 can't tell: the prompt answers unavailable when there is nothing enrolled.
        return ctx.packageManager.hasSystemFeature(PackageManager.FEATURE_FINGERPRINT)
    }

    private fun authenticate(title: String, reason: String, fallback: String?, cancel: String, result: MethodChannel.Result) {
        val ctx = activityProvider() ?: appContext
        if (!available()) {
            result.success("unavailable")
            return
        }
        signal?.cancel()
        pending?.let { finish(it, "cancel") }
        pending = result
        val s = CancellationSignal()
        signal = s
        // Each prompt answers only its own call (a cancelled one reports after the next began).
        fun done(answer: String) = finish(result, answer)
        val executor = ctx.mainExecutor
        // The negative button answers through its own listener, not as an error.
        val builder = BiometricPrompt.Builder(ctx)
            .setTitle(title)
            .setSubtitle(reason)
            .setNegativeButton(fallback ?: cancel, executor) { _, _ ->
                done(if (fallback != null) "fallback" else "cancel")
            }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) builder.setConfirmationRequired(false)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            builder.setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG)
        }
        try {
            builder.build().authenticate(s, executor, object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult?) = done("ok")

                override fun onAuthenticationError(code: Int, message: CharSequence?) = done(
                    when (code) {
                        BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED,
                        BiometricPrompt.BIOMETRIC_ERROR_CANCELED,
                        BiometricPrompt.BIOMETRIC_ERROR_TIMEOUT -> "cancel"
                        else -> "unavailable" // no hardware, none enrolled, locked out, not in front
                    }
                )
                // A finger that did not match: the prompt stays for another try.
            })
        } catch (e: Exception) {
            done("unavailable")
        }
    }

    private fun finish(r: MethodChannel.Result, answer: String) {
        if (pending !== r) return
        pending = null
        signal = null
        r.success(answer)
    }
}
