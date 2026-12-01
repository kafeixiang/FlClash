package com.follow.clash.plugins

import com.follow.clash.common.PendingCallback

/** One system VPN consent dialog at a time, answered to the newest request; main thread only. */
internal class VpnConsent(
    private val needsConsent: () -> Boolean,
    private val launch: () -> Boolean,
) {
    private val pending = PendingCallback<Boolean>()
    private var showing = false

    fun request(enable: Boolean, callback: (Boolean) -> Unit) {
        pending.replace(callback, supersededValue = false)
        when {
            !enable || !needsConsent() -> pending.resolve(true)
            showing -> Unit
            else -> {
                showing = launch()
                if (!showing) pending.resolve(false)
            }
        }
    }

    fun cancel(callback: (Boolean) -> Unit) = pending.cancel(callback)

    fun onResult(granted: Boolean) {
        if (!showing) return
        showing = false
        pending.resolve(granted)
    }

    fun cancelAll() {
        showing = false
        pending.resolve(false)
    }
}
