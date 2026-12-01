package com.follow.clash.plugins

import org.junit.Assert.assertEquals
import org.junit.Test

private class ConsentRecorder {
    val answers = mutableListOf<Boolean>()
    val callback: (Boolean) -> Unit = { answers += it }
}

class VpnConsentTest {
    private var needsConsent = true
    private var hasActivity = true
    private var launches = 0

    private val consent = VpnConsent(
        needsConsent = { needsConsent },
        launch = {
            if (hasActivity) launches++
            hasActivity
        },
    )

    @Test
    fun `a request after a stopped one waits on the dialog already shown`() {
        val first = ConsentRecorder()
        val second = ConsentRecorder()

        consent.request(enable = true, first.callback)
        consent.cancel(first.callback)
        consent.request(enable = true, second.callback)
        consent.onResult(false)

        assertEquals(1, launches)
        assertEquals(emptyList<Boolean>(), first.answers)
        assertEquals(listOf(false), second.answers)
    }

    @Test
    fun `the answer to the dialog goes to the newest request`() {
        val first = ConsentRecorder()
        val second = ConsentRecorder()

        consent.request(enable = true, first.callback)
        consent.request(enable = true, second.callback)
        consent.onResult(true)

        assertEquals(1, launches)
        assertEquals(listOf(false), first.answers)
        assertEquals(listOf(true), second.answers)
    }

    @Test
    fun `a request after the dialog was answered shows it again`() {
        val first = ConsentRecorder()
        consent.request(enable = true, first.callback)
        consent.onResult(false)

        consent.request(enable = true, ConsentRecorder().callback)

        assertEquals(2, launches)
    }

    @Test
    fun `a dialog abandoned with its activity no longer holds later requests`() {
        val first = ConsentRecorder()
        consent.request(enable = true, first.callback)
        consent.cancelAll()

        consent.request(enable = true, ConsentRecorder().callback)

        assertEquals(listOf(false), first.answers)
        assertEquals(2, launches)
    }

    @Test
    fun `no dialog is shown when none is needed`() {
        val proxy = ConsentRecorder()
        val granted = ConsentRecorder()

        consent.request(enable = false, proxy.callback)
        needsConsent = false
        consent.request(enable = true, granted.callback)

        assertEquals(0, launches)
        assertEquals(listOf(true), proxy.answers)
        assertEquals(listOf(true), granted.answers)
    }

    @Test
    fun `without an activity the request is refused`() {
        hasActivity = false
        val request = ConsentRecorder()

        consent.request(enable = true, request.callback)

        assertEquals(listOf(false), request.answers)
    }
}
