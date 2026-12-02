package com.follow.clash

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import com.follow.clash.common.GlobalState
import com.follow.clash.common.intent
import com.follow.clash.core.Core
import com.follow.clash.service.ManagedService
import com.follow.clash.service.NetworkObserver
import com.follow.clash.service.ProxyService
import com.follow.clash.service.VpnService
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlin.coroutines.resume

object ServiceController {
    internal val runner = ServiceRunner(
        system = createAndroidServiceSystem(),
        scope = GlobalState,
        log = GlobalState::log,
        onLost = { request -> ServiceState.handleServiceLost(request) },
    )

    fun sendFrame(data: ByteArray): Result<Unit> = runCatching {
        Core.sendFrame(data)
    }

    suspend fun quickSetup(
        initParams: String,
        setupParams: String,
    ): Result<String> = runCatching {
        NetworkObserver.start()
        suspendCancellableCoroutine { continuation ->
            Core.quickSetup(initParams, setupParams, SystemCaStore::trusts) { result ->
                continuation.resume(result)
            }
        }
    }

    fun setEventListener(callback: ((ByteArray) -> Unit)?): Result<Unit> = runCatching {
        Core.updateEventListener(callback)
    }
}

private enum class BindingState { UNBOUND, BOUND, UNBINDING, UNBIND_FAILED }

internal class BindingUnbinder(
    private val postToMain: (() -> Unit) -> Boolean,
    private val log: (String) -> Unit,
) {
    private val lock = Any()
    private val pendingRetries = LinkedHashSet<Handle>()

    internal inner class Handle(private val unbindPlatform: () -> Unit) {
        private var state = BindingState.UNBOUND

        fun markBound() = synchronized(lock) { state = BindingState.BOUND }

        fun requestUnbind() {
            val shouldPost = synchronized(lock) {
                if (state != BindingState.BOUND && state != BindingState.UNBIND_FAILED) return@synchronized false
                state = BindingState.UNBINDING
                true
            }
            if (!shouldPost) return
            if (!postToMain(::runUnbind)) {
                finishUnbind(IllegalStateException("Unable to post background service unbind"))
            }
        }

        private fun runUnbind() {
            finishUnbind(runCatching(unbindPlatform).exceptionOrNull())
        }

        private fun finishUnbind(error: Throwable?) {
            synchronized(lock) {
                if (error == null || error is IllegalArgumentException) {
                    state = BindingState.UNBOUND
                    pendingRetries.remove(this)
                } else {
                    state = BindingState.UNBIND_FAILED
                    pendingRetries.add(this)
                }
            }
            if (error != null) log("Unable to unbind background service: $error")
        }
    }

    fun create(unbindPlatform: () -> Unit): Handle = Handle(unbindPlatform)

    fun retryPending() {
        synchronized(lock) { pendingRetries.toList() }.forEach(Handle::requestUnbind)
    }
}

internal class PlatformServiceSystem(
    private val unbinder: BindingUnbinder,
    private val bindPlatform: suspend (ServiceMode, (String) -> Unit, BindingUnbinder) -> ServiceBinding,
    private val stopPlatformServices: () -> Unit,
    private val startCoreListener: () -> Result<Unit>,
    private val stopCoreListener: () -> Unit,
) : ServiceSystem {
    override suspend fun bind(mode: ServiceMode, onLost: (String) -> Unit): ServiceBinding {
        unbinder.retryPending()
        return bindPlatform(mode, onLost, unbinder)
    }

    override fun stopServices() {
        unbinder.retryPending()
        stopPlatformServices()
    }

    override fun startListener(): Result<Unit> = startCoreListener()

    override fun stopListener() = stopCoreListener()
}

private fun createAndroidServiceSystem(): ServiceSystem {
    val mainHandler by lazy { Handler(Looper.getMainLooper()) }
    return PlatformServiceSystem(
        unbinder = BindingUnbinder(
            postToMain = { action -> mainHandler.post(action) },
            log = GlobalState::log,
        ),
        bindPlatform = { mode, onLost, unbinder ->
            val intent = when (mode) {
                ServiceMode.VPN -> VpnService::class.intent
                ServiceMode.PROXY -> ProxyService::class.intent
            }
            ManagedServiceBinding(intent, onLost, unbinder).also { it.bind() }
        },
        stopPlatformServices = {
            listOf(VpnService::class.intent, ProxyService::class.intent).forEach { intent ->
                runCatching { GlobalState.application.stopService(intent) }
                    .onFailure { error ->
                        GlobalState.log("Unable to stop ${intent.component?.className}: $error")
                    }
            }
        },
        startCoreListener = Core::startListener,
        stopCoreListener = Core::stopListener,
    )
}

private class ManagedServiceBinding(
    private val intent: Intent,
    private val onDisconnected: (String) -> Unit,
    unbinder: BindingUnbinder,
) : ServiceConnection, ServiceBinding {
    private val serviceState = MutableStateFlow<Result<ManagedService>?>(null)
    private val unbindHandle = unbinder.create {
        GlobalState.application.unbindService(this)
    }

    suspend fun bind() {
        withContext(Dispatchers.Main.immediate) {
            serviceState.value = null
            val bound = GlobalState.application.bindService(
                intent,
                this@ManagedServiceBinding,
                Context.BIND_AUTO_CREATE,
            )
            check(bound) { "bindService() failed" }
            unbindHandle.markBound()
        }
    }

    override suspend fun service(): ManagedService = withTimeout(CONNECTION_TIMEOUT_MILLIS) {
        serviceState.filterNotNull().first().getOrThrow()
    }

    override fun connectedService(): ManagedService? = serviceState.value?.getOrNull()

    override fun unbind() {
        serviceState.value = null
        unbindHandle.requestUnbind()
    }

    override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
        runCatching {
            when (binder) {
                is VpnService.LocalBinder -> binder.service
                is ProxyService.LocalBinder -> binder.service
                null -> error("Binder is empty")
                else -> error("Unsupported service binder: ${binder.javaClass.name}")
            }
        }.onSuccess { service ->
            serviceState.value = Result.success(service)
        }.onFailure { error ->
            disconnect(error.message.orEmpty())
        }
    }

    override fun onServiceDisconnected(name: ComponentName?) {
        disconnect("Service disconnected")
    }

    override fun onBindingDied(name: ComponentName?) {
        disconnect("Service binding died")
    }

    override fun onNullBinding(name: ComponentName?) {
        disconnect("Service returned an empty binder")
    }

    private fun disconnect(message: String) {
        serviceState.value = Result.failure(IllegalStateException(message))
        onDisconnected(message)
    }

    private companion object {
        const val CONNECTION_TIMEOUT_MILLIS = 5_000L
    }
}
