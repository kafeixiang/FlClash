package com.follow.clash.plugins

import com.follow.clash.VpnConsentRequest
import org.junit.Assert.assertEquals
import org.junit.Test

private class Answers {
    val list = mutableListOf<Boolean>()
    val request = VpnConsentRequest { list += it }
}

class VpnConsentTest {
    private var preparation = VpnPreparation.SHOWN
    private var prepares = 0

    private val consent = VpnConsent {
        prepares++
        preparation
    }

    @Test
    fun `a request withdrawn before the main thread runs it shows no dialog`() {
        val withdrawn = Answers()
        withdrawn.request.settle(false)

        consent.request(withdrawn.request)

        assertEquals(0, prepares)
        assertEquals(listOf(false), withdrawn.list)
    }

    @Test
    fun `a request after a withdrawn one waits on the dialog already shown`() {
        val first = Answers()
        val second = Answers()

        consent.request(first.request)
        first.request.settle(false)
        consent.request(second.request)
        consent.onResult(true)

        assertEquals(1, prepares)
        assertEquals(listOf(false), first.list)
        assertEquals(listOf(true), second.list)
    }

    @Test
    fun `the answer to the dialog goes to the newest request`() {
        val first = Answers()
        val second = Answers()

        consent.request(first.request)
        consent.request(second.request)
        consent.onResult(true)

        assertEquals(1, prepares)
        assertEquals(listOf(false), first.list)
        assertEquals(listOf(true), second.list)
    }

    @Test
    fun `a request after the dialog was answered shows it again`() {
        consent.request(Answers().request)
        consent.onResult(false)

        consent.request(Answers().request)

        assertEquals(2, prepares)
    }

    @Test
    fun `a dialog abandoned with its activity no longer holds later requests`() {
        val first = Answers()
        consent.request(first.request)
        consent.cancelAll()

        consent.request(Answers().request)

        assertEquals(listOf(false), first.list)
        assertEquals(2, prepares)
    }

    /** One system prepare: consent granted meanwhile is a grant, not a dialog that failed to open. */
    @Test
    fun `consent the system already has is granted with a single prepare`() {
        preparation = VpnPreparation.GRANTED
        val request = Answers()

        consent.request(request.request)

        assertEquals(1, prepares)
        assertEquals(listOf(true), request.list)
    }

    @Test
    fun `without an activity the request is refused`() {
        preparation = VpnPreparation.UNAVAILABLE
        val request = Answers()

        consent.request(request.request)

        assertEquals(listOf(false), request.list)
    }
}
