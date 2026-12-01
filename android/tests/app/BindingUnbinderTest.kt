package com.follow.clash

import org.junit.Assert.assertEquals
import org.junit.Test

class BindingUnbinderTest {
    private val queue = ArrayDeque<() -> Unit>()
    private val logs = mutableListOf<String>()
    private var acceptPosts = true

    private val unbinder = BindingUnbinder(
        postToMain = { action ->
            if (acceptPosts) {
                queue += action
                true
            } else {
                false
            }
        },
        log = { logs += it },
    )

    private fun drain() {
        while (queue.isNotEmpty()) {
            queue.removeFirst().invoke()
        }
    }

    @Test
    fun `normal unbind stays unbinding until the platform call succeeds`() {
        var calls = 0
        val handle = unbinder.create { calls++ }
        handle.markBound()

        handle.requestUnbind()
        assertEquals(BindingState.UNBINDING, handle.currentState)
        assertEquals(0, calls)

        handle.requestUnbind()
        drain()

        assertEquals(1, calls)
        assertEquals(BindingState.UNBOUND, handle.currentState)
    }

    @Test
    fun `a failed unbind stays failed and is retried on the next request`() {
        var calls = 0
        val handle = unbinder.create {
            calls++
            if (calls == 1) {
                throw IllegalStateException("binder busy")
            }
        }
        handle.markBound()

        handle.requestUnbind()
        drain()

        assertEquals(1, calls)
        assertEquals(BindingState.UNBIND_FAILED, handle.currentState)
        assertEquals(1, logs.size)

        unbinder.retryPending()
        assertEquals(BindingState.UNBINDING, handle.currentState)
        drain()

        assertEquals(2, calls)
        assertEquals(BindingState.UNBOUND, handle.currentState)

        unbinder.retryPending()
        drain()
        assertEquals(2, calls)
    }

    @Test
    fun `an unregistered binding error discards the binding instead of retrying`() {
        var calls = 0
        val handle = unbinder.create {
            calls++
            throw IllegalArgumentException("Service not registered")
        }
        handle.markBound()

        handle.requestUnbind()
        drain()

        assertEquals(1, calls)
        assertEquals(BindingState.UNBOUND, handle.currentState)

        unbinder.retryPending()
        drain()

        assertEquals(1, calls)
    }

    @Test
    fun `a rejected post leaves the binding failed and retryable`() {
        var calls = 0
        val handle = unbinder.create { calls++ }
        handle.markBound()
        acceptPosts = false

        handle.requestUnbind()

        assertEquals(0, calls)
        assertEquals(BindingState.UNBIND_FAILED, handle.currentState)

        acceptPosts = true
        unbinder.retryPending()
        drain()

        assertEquals(1, calls)
        assertEquals(BindingState.UNBOUND, handle.currentState)
    }

    @Test
    fun `an unbound binding ignores unbind requests`() {
        var calls = 0
        val handle = unbinder.create { calls++ }

        handle.requestUnbind()
        drain()

        assertEquals(0, calls)
        assertEquals(BindingState.UNBOUND, handle.currentState)
    }
}
