package com.follow.clash

import com.follow.clash.common.RunIntentArbiter
import com.follow.clash.models.SharedState
import com.follow.clash.service.models.NotificationParams
import com.follow.clash.service.models.VpnOptions
import com.google.gson.Gson
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.util.concurrent.atomic.AtomicLong
import kotlin.coroutines.resume

enum class RunState {
    STARTED,
    STARTING,
    STOPPING,
    STOPPED,
}

internal typealias RunRequest = RunIntentArbiter.Token

internal const val MISSING_CONFIG_MESSAGE = "No configuration found."
internal const val INVALID_CONFIG_MESSAGE = "Invalid configuration."
internal const val VPN_PERMISSION_MESSAGE = "VPN permission required."
internal const val START_FAILED_MESSAGE = "Failed to start service."

private enum class StartOutcome {
    STARTED,
    FAILED,
    SUPERSEDED,
}

internal enum class StartFailure(val code: String) {
    VPN_PERMISSION("vpn_permission"),
    SERVICE("service"),
}

/**
 * Callers request a transition; the newest request always wins. No step assigns [runState]:
 * [publish] derives it from the latest intent, the transition in flight and what the host really
 * runs, so no path can leave it claiming a service that is not there.
 */
internal class ServiceStateMachine(private val host: ServiceStateHost) {
    private val transitionLock = Mutex()
    private val startPreparationLock = Mutex()
    private val preparationLock = Any()
    private val sharedStateLock = Any()
    private val mutableRunState = MutableStateFlow(RunState.STOPPED)
    private val arbiter = RunIntentArbiter()
    private val claimedSync = AtomicLong()
    private val settledSync = MutableStateFlow(0L)
    private var appliedSync = 0L

    @Volatile
    private var sharedState = SharedState()

    private var pendingVpnPreparation: (() -> Unit)? = null

    @Volatile
    private var transition: RunState? = null

    val runState = mutableRunState.asStateFlow()

    val isRunRequested: Boolean
        get() = arbiter.isRunningRequested

    suspend fun handleToggleAction() {
        if (isRunRequested) {
            handleStopAction()
        } else {
            handleStartAction()
        }
    }

    suspend fun awaitRunTime(): Long = transitionLock.withLock {
        host.runtime?.startedAtMillis?.takeIf { isRunRequested } ?: 0L
    }

    /**
     * Settles the state after the bound service was lost. [token] is the request the lost run
     * served, so a newer request keeps its intent.
     */
    suspend fun handleServiceLost(token: RunRequest) {
        val dropped = transitionLock.withLock {
            if (host.runtime != null) {
                return@withLock false
            }
            arbiter.resetToStopped(token).also { publish() }
        }
        if (dropped) {
            host.notifyStopped()
        }
    }

    suspend fun handleStartAction() {
        if (isRunRequested) {
            return
        }
        val tile = host.tile()
        if (tile != null) {
            tile.handleStart()
            return
        }
        startFromPreferences()
    }

    suspend fun handleStopAction() {
        if (!isRunRequested) {
            return
        }
        host.showToast(sharedState.stopTip)
        requestStop().await()
        host.notifyStopped()
    }

    suspend fun handleVpnRevokeAction(instance: Long) {
        if (host.instance != instance) {
            return
        }
        handleStopAction()
    }

    fun requestStart(): Deferred<Boolean> {
        if (isStartedAs(sharedState.vpnOptions)) {
            return CompletableDeferred(true)
        }
        return launchStarted(createRequest(running = true), restart = false)
    }

    fun requestRestart(): Deferred<Boolean> =
        launchStarted(createRequest(running = true), restart = true)

    private fun launchStarted(request: RunRequest, restart: Boolean): Deferred<Boolean> {
        val outcome = launchStart(request, claimedSync.get(), restart)
        return host.scope.async { outcome.await() == StartOutcome.STARTED }
    }

    fun requestStop(): Deferred<Boolean> {
        val request = createRequest(running = false)
        return host.scope.async { stop(request) }
    }

    fun claimSharedState(): Long = claimedSync.incrementAndGet()

    fun syncSharedState(revision: Long, state: SharedState?) = synchronized(sharedStateLock) {
        if (state != null && revision > appliedSync) {
            appliedSync = revision
            sharedState = state
            applySharedState()
        }
        settledSync.value = maxOf(settledSync.value, revision)
    }

    // Flutter saves the preferences after it syncs, so they never beat a sync applied here; only
    // the setup params, which a sync leaves out, come from them then.
    private fun restoreSharedState(stored: SharedState): SharedState =
        synchronized(sharedStateLock) {
            sharedState = if (appliedSync == 0L) {
                stored
            } else {
                sharedState.copy(setupParams = stored.setupParams)
            }
            applySharedState()
            sharedState
        }

    // No new request for a settled run: one refused at a prompt would take the service down.
    private fun isStartedAs(options: VpnOptions?): Boolean =
        options != null &&
            runState.value == RunState.STARTED &&
            host.runtime?.serves(options) == true

    // The intent is claimed before the Core is set up, so a second action that lands meanwhile
    // toggles this start off instead of racing a second setup against it.
    private suspend fun startFromPreferences() {
        val request = createRequest(running = true)
        val syncedTo = claimedSync.get()
        val state = restoreSharedState(host.loadSharedState())
        if (state.setupParams == null || state.vpnOptions == null) {
            host.showToast(MISSING_CONFIG_MESSAGE)
            abandon(request)
            return
        }
        if (!setupCore(state)) {
            abandon(request)
        } else if (launchStart(request, syncedTo, restart = false).await() == StartOutcome.FAILED) {
            host.showToast(START_FAILED_MESSAGE)
        }
    }

    private fun launchStart(
        request: RunRequest,
        syncedTo: Long,
        restart: Boolean,
    ): Deferred<StartOutcome> {
        val result = CompletableDeferred<StartOutcome>()
        val launch: (Boolean) -> Unit = { permitted ->
            host.scope.launch {
                result.complete(
                    if (permitted) start(request, syncedTo, restart) else abandon(request),
                )
            }
        }
        val app = host.app()
        if (app != null) {
            app.requestNotificationPermission { permitted ->
                if (permitted) {
                    app.requestLocalNetworkPermission { launch(true) }
                } else {
                    launch(false)
                }
            }
        } else {
            launch(true)
        }
        return result
    }

    private fun applySharedState() {
        host.updateNotificationParams(notificationParams(sharedState))
        host.updateMitm(sharedState.mitm)
    }

    private suspend fun setupCore(state: SharedState): Boolean {
        host.showToast(state.startTip)
        return host.quickSetup(
            initParams(host.homeDirPath, host.sdkInt),
            Gson().toJson(state.setupParams),
        ).fold(
            onSuccess = { message ->
                if (message.isEmpty()) {
                    true
                } else {
                    host.log("Unable to set up core: $message")
                    showConfigError(message)
                    false
                }
            },
            onFailure = { error ->
                host.log("Unable to set up core: $error")
                showConfigError(error.message)
                false
            },
        )
    }

    private fun showConfigError(message: String?) {
        host.showToast(message?.takeIf { it.isNotBlank() } ?: INVALID_CONFIG_MESSAGE)
    }

    private suspend fun start(request: RunRequest, syncedTo: Long, restart: Boolean): StartOutcome {
        val failure = try {
            startPreparationLock.withLock { runStart(request, syncedTo, restart) }
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            host.log("Unable to process service start request: $error")
            StartFailure.SERVICE
        }
        return if (failure == null) StartOutcome.STARTED else abandon(request, failure)
    }

    private suspend fun abandon(request: RunRequest, failure: StartFailure? = null): StartOutcome {
        val dropped = arbiter.resetToStopped(request)
        reconcileStopped()
        if (!dropped) {
            return StartOutcome.SUPERSEDED
        }
        host.notifyStopped(failure)
        return StartOutcome.FAILED
    }

    /** Null once the service runs as asked; a request no longer current is never reported. */
    private suspend fun runStart(
        request: RunRequest,
        syncedTo: Long,
        restart: Boolean,
    ): StartFailure? {
        settledSync.first { it >= syncedTo }
        if (!isCurrent(request)) {
            return StartFailure.SERVICE
        }
        val options = sharedState.vpnOptions ?: return StartFailure.SERVICE
        if (!prepareVpn(request, options)) {
            if (host.app() == null && isCurrent(request)) {
                host.showToast(VPN_PERMISSION_MESSAGE)
            }
            return StartFailure.VPN_PERMISSION
        }
        return transitionLock.withLock {
            val runtime = host.runtime
            when {
                !isCurrent(request) -> StartFailure.SERVICE
                !restart && runtime?.serves(options) == true ->
                    StartFailure.SERVICE.takeUnless { host.adopt(request) }.also { publish() }

                else -> transitioning(RunState.STARTING) {
                    if (restart && runtime != null) {
                        stopService()
                    }
                    StartFailure.SERVICE.takeUnless {
                        isCurrent(request) &&
                            host.startService(options, request) { isRunRequested } &&
                            isCurrent(request)
                    }
                }
            }
        }
    }

    // Flutter's startListener and the native quickSetup both open the Core's listeners before any
    // service exists to answer for them, and Flutter may be gone before it hears of the failure.
    private suspend fun reconcileStopped() = transitionLock.withLock {
        when {
            isRunRequested -> publish()
            host.runtime != null -> stopLocked()
            else -> {
                stopService()
                publish()
            }
        }
    }

    private suspend fun stop(request: RunRequest): Boolean = transitionLock.withLock {
        if (!isCurrent(request)) {
            return@withLock false
        }
        abandonVpnPreparation()
        if (host.runtime != null) {
            stopLocked()
        }
        isCurrent(request)
    }

    private suspend fun stopLocked() = transitioning(RunState.STOPPING) { stopService() }

    private suspend fun stopService() {
        try {
            host.stopService()
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            host.log("Unable to stop service: $error")
        }
    }

    private inline fun <T> transitioning(state: RunState, block: () -> T): T {
        transition = state
        publish()
        try {
            return block()
        } finally {
            transition = null
            publish()
        }
    }

    /** STARTED only for the run the newest request owns; an older run waits as STARTING. */
    @Synchronized
    private fun publish() {
        val runtime = host.runtime
        mutableRunState.value = transition ?: when {
            runtime == null -> RunState.STOPPED
            runtime.satisfiedBy === arbiter.current() -> RunState.STARTED
            isRunRequested -> RunState.STARTING
            else -> RunState.STOPPING
        }
    }

    private suspend fun prepareVpn(request: RunRequest, options: VpnOptions): Boolean {
        val app = host.app()
            ?: return !options.enable || host.isVpnPermissionGranted()
        return suspendCancellableCoroutine { continuation ->
            lateinit var callback: (Boolean) -> Unit
            val abandon = {
                app.cancelVpnPreparation(callback)
                callback(false)
            }
            callback = { granted ->
                releaseVpnPreparation(abandon)
                if (continuation.isActive) {
                    continuation.resume(granted)
                }
            }
            val registered = synchronized(preparationLock) {
                isCurrent(request).also { current ->
                    if (current) pendingVpnPreparation = abandon
                }
            }
            if (!registered) {
                continuation.resume(false)
                return@suspendCancellableCoroutine
            }
            continuation.invokeOnCancellation {
                releaseVpnPreparation(abandon)
                app.cancelVpnPreparation(callback)
            }
            app.prepareVpn(options.enable, callback)
        }
    }

    private fun releaseVpnPreparation(owner: () -> Unit) = synchronized(preparationLock) {
        if (pendingVpnPreparation === owner) {
            pendingVpnPreparation = null
        }
    }

    private fun abandonVpnPreparation() {
        val abandon = synchronized(preparationLock) {
            pendingVpnPreparation.also { pendingVpnPreparation = null }
        } ?: return
        abandon()
    }

    private fun createRequest(running: Boolean): RunRequest =
        arbiter.request(running).also { publish() }

    private fun isCurrent(request: RunRequest): Boolean = arbiter.isCurrent(request)

    internal companion object {
        /** The `core.init` params of the Core protocol; the key spelling is its contract. */
        fun initParams(homeDirPath: String, sdkInt: Int): String = Gson().toJson(
            mapOf(
                "home" to homeDirPath,
                "sdkInt" to sdkInt,
            ),
        )

        fun notificationParams(state: SharedState): NotificationParams = NotificationParams(
            title = state.currentProfileName,
            stopText = state.stopText,
            onlyStatisticsProxy = state.onlyStatisticsProxy,
            showStopAction = state.showStopAction,
        )
    }
}
