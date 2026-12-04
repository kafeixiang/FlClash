package com.follow.clash.plugins

import com.follow.clash.VpnConsentRequest

internal enum class VpnPreparation {
    GRANTED,
    SHOWN,
    UNAVAILABLE,
}

/**
 * One system VPN consent dialog at a time, answered to the newest live request; main thread only.
 * The machine withdraws a request before it hands over a newer one, so only one is kept.
 */
internal class VpnConsent(private val prepare: () -> VpnPreparation) {
    private var newest: VpnConsentRequest? = null
    private var showing = false

    fun request(request: VpnConsentRequest) {
        if (!request.isLive) return
        newest = request
        if (showing) return
        when (prepare()) {
            VpnPreparation.GRANTED -> request.settle(true)
            VpnPreparation.SHOWN -> showing = true
            VpnPreparation.UNAVAILABLE -> request.settle(false)
        }
    }

    fun onResult(granted: Boolean) {
        if (!showing) return
        showing = false
        newest?.settle(granted)
    }

    fun cancelAll() {
        showing = false
        newest?.settle(false)
    }
}
