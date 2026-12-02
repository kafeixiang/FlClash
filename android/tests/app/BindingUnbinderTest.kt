package com.follow.clash

import com.follow.clash.service.ManagedService
import kotlinx.coroutines.test.runTest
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
    fun `normal unbind posts once while in flight and ignores further requests after success`() {
        var calls = 0
        val handle = unbinder.create { calls++ }
        handle.markBound()

        handle.requestUnbind()
        assertEquals(1, queue.size)
        assertEquals(0, calls)

        handle.requestUnbind()
        assertEquals(1, queue.size)

        drain()
        assertEquals(1, calls)

        handle.requestUnbind()
        unbinder.retryPending()
        assertEquals(0, queue.size)
    }

    @Test
    fun `a failed unbind is retried on the next request until it succeeds`() {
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
        assertEquals(1, logs.size)

        unbinder.retryPending()
        assertEquals(1, queue.size)
        drain()

        assertEquals(2, calls)

        unbinder.retryPending()
        handle.requestUnbind()
        assertEquals(0, queue.size)
    }

    @Test
    fun `direct unbind retries a failed binding itself`() {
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

        handle.requestUnbind()
        assertEquals(1, queue.size)
        drain()

        assertEquals(2, calls)
        handle.requestUnbind()
        assertEquals(0, queue.size)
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

        unbinder.retryPending()
        handle.requestUnbind()
        assertEquals(0, queue.size)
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
        assertEquals(0, queue.size)
        assertEquals(1, logs.size)

        acceptPosts = true
        unbinder.retryPending()
        assertEquals(1, queue.size)
        drain()

        assertEquals(1, calls)
        unbinder.retryPending()
        assertEquals(0, queue.size)
    }

    @Test
    fun `an unbound binding ignores unbind requests`() {
        var calls = 0
        val handle = unbinder.create { calls++ }

        handle.requestUnbind()
        assertEquals(0, queue.size)
        drain()

        assertEquals(0, calls)
    }

    @Test
    fun `bind queues pending failed unbinds before binding the next service`() = runTest {
        var attempts = 0
        val handle = unbinder.create {
            attempts++
            if (attempts == 1) {
                throw IllegalStateException("binder busy")
            }
        }
        handle.markBound()
        handle.requestUnbind()
        drain()
        assertEquals(1, attempts)

        var queuedBeforeBind = -1
        val system = PlatformServiceSystem(
            unbinder = unbinder,
            bindPlatform = { _, _, _ ->
                queuedBeforeBind = queue.size
                NoopBinding
            },
            stopPlatformServices = {},
            startCoreListener = { Result.success(Unit) },
            stopCoreListener = {},
        )

        system.bind(ServiceMode.VPN) {}
        assertEquals(1, queuedBeforeBind)
        assertEquals(1, queue.size)
        drain()

        assertEquals(2, attempts)
    }

    @Test
    fun `stopServices queues pending failed unbinds before stopping services`() {
        var attempts = 0
        val handle = unbinder.create {
            attempts++
            if (attempts == 1) {
                throw IllegalStateException("binder busy")
            }
        }
        handle.markBound()
        handle.requestUnbind()
        drain()
        assertEquals(1, attempts)

        var queuedBeforeStop = -1
        val system = PlatformServiceSystem(
            unbinder = unbinder,
            bindPlatform = { _, _, _ -> NoopBinding },
            stopPlatformServices = { queuedBeforeStop = queue.size },
            startCoreListener = { Result.success(Unit) },
            stopCoreListener = {},
        )

        system.stopServices()
        assertEquals(1, queuedBeforeStop)
        assertEquals(1, queue.size)
        drain()

        assertEquals(2, attempts)
    }

    private object NoopBinding : ServiceBinding {
        override suspend fun service(): ManagedService = error("unused")

        override fun connectedService(): ManagedService? = null

        override fun unbind() {}
    }
}
