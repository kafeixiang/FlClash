package com.follow.clash.plugins

import com.follow.clash.VpnConsentRequest

internal enum class VpnPreparation {
    GRANTED,
    SHOWN,
    UNAVAILABLE,
}

/** One system VPN consent dialog at a time, answered to the newest live request; main thread only. */
internal class VpnConsent(private val prepare: () -> VpnPreparation) {
    /** The request the dialog on screen answers; a withdrawn one still stands for that dialog. */
    private var asked: VpnConsentRequest? = null

    fun request(request: VpnConsentRequest) {
        if (!request.isLive) return
        if (asked != null) {
            asked = request
            return
        }
        when (prepare()) {
            VpnPreparation.GRANTED -> request.settle(true)
            VpnPreparation.SHOWN -> asked = request
            VpnPreparation.UNAVAILABLE -> request.settle(false)
        }
    }

    fun onResult(granted: Boolean) = answer(granted)

    fun cancelAll() = answer(false)

    private fun answer(granted: Boolean) {
        val request = asked ?: return
        asked = null
        request.settle(granted)
    }
}
