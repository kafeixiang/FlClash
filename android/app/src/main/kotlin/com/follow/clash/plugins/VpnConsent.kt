package com.follow.clash.plugins

import com.follow.clash.VpnConsentRequest
import com.follow.clash.common.PendingCallback

internal enum class VpnPreparation {
    GRANTED,
    SHOWN,
    UNAVAILABLE,
}

/** One system VPN consent dialog at a time, answered to the newest live request; main thread only. */
internal class VpnConsent(private val prepare: () -> VpnPreparation) {
    private val pending = PendingCallback<Boolean>()
    private var showing = false

    fun request(request: VpnConsentRequest) {
        if (!request.isLive) return
        pending.replace(request::settle, supersededValue = false)
        if (showing) return
        when (prepare()) {
            VpnPreparation.GRANTED -> pending.resolve(true)
            VpnPreparation.SHOWN -> showing = true
            VpnPreparation.UNAVAILABLE -> pending.resolve(false)
        }
    }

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
