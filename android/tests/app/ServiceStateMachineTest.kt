package com.follow.clash

import com.follow.clash.common.AccessControlMode
import com.follow.clash.common.BroadcastAction
import com.follow.clash.common.RunId
import com.follow.clash.common.RunIntentArbiter
import com.follow.clash.common.RunTicket
import com.follow.clash.common.extras
import com.follow.clash.models.RunObservation
import com.follow.clash.models.SharedState
import com.follow.clash.plugins.StopReporter
import com.follow.clash.plugins.VpnConsent
import com.follow.clash.plugins.VpnPreparation
import com.follow.clash.service.ManagedRuns
import com.follow.clash.service.ManagedService
import com.follow.clash.service.RunResources
import com.follow.clash.service.Tunnel
import com.follow.clash.service.models.AccessControlProps
import com.follow.clash.service.models.NotificationParams
import com.follow.clash.service.models.VpnOptions
import com.google.gson.Gson
import com.google.gson.JsonParser
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.ExperimentalForInheritanceCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.WeakHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

private fun vpnOptions(enable: Boolean = true) = VpnOptions(
    enable = enable,
    port = 7890,
    ipv6 = false,
    dnsHijacking = false,
    accessControlProps = AccessControlProps(
        enable = false,
        mode = AccessControlMode.ACCEPT_SELECTED,
        acceptList = emptyList(),
        rejectList = emptyList(),
    ),
    allowBypass = false,
    systemProxy = true,
    bypassDomain = emptyList(),
    routeAddress = emptyList(),
)

private fun configuredState(enable: Boolean = true) = SharedState(
    vpnOptions = vpnOptions(enable),
    setupParams = JsonParser.parseString(
        """{"selected-map":{},"options":{"test-url":"https://example.com"}}""",
    ).asJsonObject,
)

private const val STARTED_AT = 1_700_000_000_000L

/** How long a competitor on another thread gets to slip into a section the ledger should close. */
private const val LOCK_WAIT_MILLIS = 200L

private class FakeTile : TileGateway {
    var startCount = 0

    override fun handleStart() {
        startCount++
    }
}

private class FakeApp(
    private val notificationGranted: Boolean = true,
    private val localNetworkGranted: Boolean = true,
    private val vpnGranted: Boolean = true,
    private val holdVpnPreparation: Boolean = false,
) : AppGateway {
    var beforeVpnPrepared: (() -> Unit)? = null
    var localNetworkRequests = 0
    var held: VpnConsentRequest? = null

    override fun requestNotificationPermission(callback: (Boolean) -> Unit) =
        callback(notificationGranted)

    override fun requestLocalNetworkPermission(callback: (Boolean) -> Unit) {
        localNetworkRequests++
        callback(localNetworkGranted)
    }

    override fun prepareVpn(request: VpnConsentRequest) {
        beforeVpnPrepared?.invoke()
        if (holdVpnPreparation) {
            held = request
            return
        }
        request.settle(vpnGranted)
    }
}

/** The app bridge's main thread: posts wait in [queue], and the production [VpnConsent] decides. */
private class MainThreadApp : AppGateway {
    val queue = ArrayDeque<() -> Unit>()
    var dialogs = 0
    val consent = VpnConsent {
        dialogs++
        VpnPreparation.SHOWN
    }

    override fun requestNotificationPermission(callback: (Boolean) -> Unit) = callback(true)

    override fun requestLocalNetworkPermission(callback: (Boolean) -> Unit) = callback(true)

    override fun prepareVpn(request: VpnConsentRequest) {
        queue.addLast { consent.request(request) }
    }

    fun runPosted() {
        while (queue.isNotEmpty()) queue.removeFirst()()
    }
}

/** The service end of a run: the production [ManagedRuns]; only the descriptor and Core are fake. */
private class FakeService : ManagedService, RunResources {
    private val runs = ManagedRuns(this)
    var starts = 0
    var stops = 0
    var failStart = false
    var lastOptions: VpnOptions? = null
    var beforeStart: (() -> Unit)? = null
    var beforeStop: (() -> Unit)? = null
    var afterTunnelOpened: (() -> Unit)? = null
    var modulesUp = 0
    var attached = 0
    var discarded = 0
    var detached = 0

    val tunnelsHeld: Int
        get() = attached - detached

    override fun start(ticket: RunTicket, options: VpnOptions) {
        starts++
        lastOptions = options
        beforeStart?.invoke()
        check(!failStart) { "The service refused to start" }
        runs.start(ticket, options)
    }

    override fun stop() {
        stops++
        beforeStop?.invoke()
        runs.end()
    }

    /** What VpnService.onRevoke does before its broadcast. */
    fun revoke(): RunId? = runs.end()

    override fun startModules() {
        modulesUp++
    }

    override fun stopModules() {
        modulesUp--
    }

    override fun openTunnel(options: VpnOptions): Tunnel? {
        if (!options.enable) return null
        afterTunnelOpened?.invoke()
        return object : Tunnel {
            override fun attach() {
                attached++
            }

            override fun discard() {
                discarded++
            }

            override fun detach() {
                detached++
            }
        }
    }
}

/** Binding and the Core's listener, the only part of [ServiceRunner] that needs Android. */
private class FakeSystem(private val service: FakeService) : ServiceSystem {
    var binds = 0
    var unbinds = 0
    var stopServicesCalls = 0
    var listenerStops = 0
    var beforeConnect: (() -> Unit)? = null
    var beforeCommit: (() -> Unit)? = null
    var beforeStopServices: (() -> Unit)? = null
    private var current: FakeBinding? = null

    override suspend fun bind(mode: ServiceMode, onLost: (String) -> Unit): ServiceBinding {
        binds++
        return FakeBinding(onLost).also { current = it }
    }

    fun lose() = requireNotNull(current).lose()

    override fun stopServices() {
        stopServicesCalls++
        beforeStopServices?.invoke()
    }

    override fun startListener(): Result<Unit> {
        beforeCommit?.invoke()
        return Result.success(Unit)
    }

    override fun stopListener() {
        listenerStops++
    }

    private inner class FakeBinding(private val onLost: (String) -> Unit) : ServiceBinding {
        private var lost = false

        override suspend fun service(): ManagedService {
            beforeConnect?.invoke()
            check(!lost) { "Service disconnected" }
            return service
        }

        override fun connectedService(): ManagedService? = service.takeUnless { lost }

        override fun unbind() {
            unbinds++
        }

        fun lose() {
            lost = true
            onLost("Service disconnected")
        }
    }
}

private class HookedArbiter : RunIntentArbiter() {
    var onCheck: ((Token) -> Unit)? = null
    var onMint: ((running: Boolean) -> Unit)? = null

    override fun request(running: Boolean): Token = super.request(running).also { onMint?.invoke(running) }

    override fun isCurrent(token: Token): Boolean = super.isCurrent(token).also { onCheck?.invoke(token) }

}

/** The machine's run state, with [beforeWrite] called right before each value lands. */
@OptIn(ExperimentalForInheritanceCoroutinesApi::class)
private class HookedRunState(
    private val inner: MutableStateFlow<RunState> = MutableStateFlow(RunState.STOPPED),
) : MutableStateFlow<RunState> by inner {
    var beforeWrite: ((RunState) -> Unit)? = null

    override var value: RunState
        get() = inner.value
        set(next) {
            beforeWrite?.invoke(next)
            inner.value = next
        }
}

private class FakeHost(
    override val scope: CoroutineScope,
    generation: Long = 1L,
) : ServiceStateHost {
    var storedSharedState = configuredState()
    var setupResult: Result<String> = Result.success("")
    var vpnPermissionGranted = true
    var tile: TileGateway? = null
    var app: AppGateway? = null
    var duringSetup: (suspend () -> Unit)? = null
    var onApp: ((call: Int) -> Unit)? = null
    private var appCalls = 0

    val toasts = mutableListOf<String>()
    val logs = mutableListOf<String>()
    val notificationParams = mutableListOf<NotificationParams>()
    val mitm = mutableListOf<Boolean>()
    var setupCalls = 0
    var stoppedNotifications = 0
    val stopFailures = mutableListOf<StartFailure?>()
    val deliveredStops = mutableListOf<Pair<Int, StartFailure?>>()
    var deferStopDelivery = false
    private val mainQueue = ArrayDeque<() -> Unit>()
    val stopReporter = StopReporter(
        post = { deliver ->
            if (deferStopDelivery) {
                mainQueue += deliver
            } else {
                deliver()
            }
        },
        send = { revision, failure ->
            stoppedNotifications++
            stopFailures += failure
            deliveredStops += revision to failure
        },
    )
    var lastInitParams: String? = null
    var lastSetupParams: String? = null

    val service = FakeService()
    val system = FakeSystem(service)
    val arbiter = HookedArbiter()
    var now = STARTED_AT
    val runStates = HookedRunState()
    val machine by lazy { ServiceStateMachine(this, arbiter, runStates) }

    override val runner = ServiceRunner(
        system = system,
        scope = scope,
        log = { logs += it },
        onLost = { machine.handleServiceLost(it) },
        generation = generation,
        clock = { now },
    )
    override val homeDirPath = "/data/user/0/com.follow.clash/files"
    override val sdkInt = 34

    val runtime: ServiceRuntime?
        get() = runner.runtime

    /** Runs [block] once a new run is committed, before the machine publishes it. */
    fun afterCommit(block: () -> Unit) {
        val before = runtime?.run
        arbiter.onCheck = {
            if (runtime?.run.let { it != null && it != before }) {
                arbiter.onCheck = null
                block()
            }
        }
    }

    val satisfiedBy: RunRequest
        get() = requireNotNull(runtime).satisfiedBy

    val startCalls: Int
        get() = service.starts

    /** Each stop of the runner ends with stopping the services the system may have started. */
    val stopCalls: Int
        get() = system.stopServicesCalls

    override fun log(message: String) {
        logs += message
    }

    override fun showToast(message: String) {
        toasts += message
    }

    override fun updateNotificationParams(params: NotificationParams) {
        notificationParams += params
    }

    override fun updateMitm(enabled: Boolean) {
        mitm += enabled
    }

    override fun loadSharedState(): SharedState = storedSharedState

    override fun isVpnPermissionGranted(): Boolean = vpnPermissionGranted

    override fun tile(): TileGateway? = tile

    override fun app(): AppGateway? {
        onApp?.invoke(++appCalls)
        return app
    }

    fun drainMainQueue() {
        while (mainQueue.isNotEmpty()) {
            mainQueue.removeFirst().invoke()
        }
    }

    override fun captureStopped(failure: StartFailure?): () -> Unit =
        stopReporter.captureStopped(failure)

    override suspend fun quickSetup(initParams: String, setupParams: String): Result<String> {
        setupCalls++
        lastInitParams = initParams
        lastSetupParams = setupParams
        duringSetup?.invoke()
        return setupResult
    }
}

/** Flutter's command carries the options it last synced. */
private val flutterOptions = WeakHashMap<ServiceStateMachine, VpnOptions>()

/** The order ServicePlugin follows: the revision is claimed where the call arrives. */
private fun ServiceStateMachine.sync(state: SharedState) {
    state.vpnOptions?.let { flutterOptions[this] = it }
    applySharedState(claimSharedState(), state)
}

private fun Deferred<RunObservation?>.started(): Deferred<Boolean> =
    CompletableDeferred<Boolean>().also { started ->
        invokeOnCompletion { cause -> started.complete(cause == null && getCompleted() != null) }
    }

/** At [request]'s check inside its transition, lands a stop and then a newer start; returns that start. */
private fun FakeHost.landInTransition(request: RunIntentArbiter.Token): () -> Deferred<Boolean>? {
    var checks = 0
    var newer: Deferred<Boolean>? = null
    arbiter.onCheck = { token ->
        if (token === request && ++checks == 2) {
            arbiter.onCheck = null
            machine.requestStop()
            newer = machine.startAsFlutter()
        }
    }
    return { newer }
}

private fun ServiceStateMachine.startAsFlutter(): Deferred<Boolean> =
    requestStart(flutterOptions[this] ?: vpnOptions()).started()

private fun ServiceStateMachine.restartAsFlutter(): Deferred<Boolean> =
    requestRestart(flutterOptions[this] ?: vpnOptions()).started()

/** The broadcast VpnService.onRevoke sends, through the extras its intent carries. */
private suspend fun ServiceStateMachine.deliverRevoke(run: RunId) =
    handleBroadcast(BroadcastAction.VPN_REVOKED, run.extras()::get)

/** The broadcast VpnService.onStartCommand sends when the system starts it on its own. */
private suspend fun ServiceStateMachine.deliverSystemStart() =
    handleBroadcast(BroadcastAction.VPN_START_REQUESTED) { null }

private fun TestScope.recordStates(machine: ServiceStateMachine, skipCurrent: Boolean = false) =
    mutableListOf<RunState>().also { states ->
        backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) {
            val flow = if (skipCurrent) machine.runState.drop(1) else machine.runState
            flow.toList(states)
        }
    }

/** Runs [block] on its own coroutine at once, as a callback on another thread would start it. */
private fun TestScope.eagerly(block: suspend () -> Unit) {
    backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { block() }
}

@OptIn(ExperimentalCoroutinesApi::class)
class ServiceStateMachineTest {

    @Test
    fun `initParams spells the keys of core init`() {
        val json = ServiceStateMachine.initParams("/files", 34)

        assertEquals("""{"home":"/files","sdkInt":34}""", json)
    }

    @Test
    fun `notification params come straight off the shared state`() {
        val params = ServiceStateMachine.notificationParams(
            SharedState(
                currentProfileName = "Work",
                stopText = "Disconnect",
                onlyStatisticsProxy = true,
            ),
        )

        assertEquals(NotificationParams("Work", "Disconnect", true), params)
    }

    @Test
    fun `notification params carry the stop action switch`() {
        val params = ServiceStateMachine.notificationParams(
            SharedState(showStopAction = false),
        )

        assertEquals(false, params.showStopAction)
    }

    @Test
    fun `a synced shared state hands the service its MITM switch`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine

        machine.sync(configuredState().copy(mitm = true))
        machine.sync(configuredState())

        assertEquals(listOf(true, false), host.mitm)
    }

    @Test
    fun `the run time is reported only while a run is both requested and up`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())

        assertEquals(0L, machine.awaitRunTime())

        machine.startAsFlutter().await()
        assertEquals(STARTED_AT, machine.awaitRunTime())

        machine.requestStop().await()
        assertEquals(0L, machine.awaitRunTime())
    }

    @Test
    fun `a stop request reads as STOPPING until the service is down`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()

        val stop = machine.requestStop()

        assertEquals(RunState.STOPPING, machine.runState.value)
        assertEquals(0L, machine.awaitRunTime())
        assertTrue(stop.await())
        assertEquals(RunState.STOPPED, machine.runState.value)
    }

    @Test
    fun `a start request drives the service to STARTED`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())

        assertTrue(machine.startAsFlutter().await())
        assertEquals(RunState.STARTED, machine.runState.value)
        assertEquals(1, host.startCalls)
    }

    @Test
    fun `a start that the service refuses settles back to STOPPED`() = runTest {
        val host = FakeHost(backgroundScope)
        host.service.failStart = true
        val machine = host.machine
        machine.sync(configuredState())

        assertFalse(machine.startAsFlutter().await())
        assertEquals(RunState.STOPPED, machine.runState.value)
        assertFalse(machine.isRunRequested)
        assertEquals(listOf(StartFailure.SERVICE), host.stopFailures)
    }

    @Test
    fun `a denied notification permission cancels the start`() = runTest {
        val host = FakeHost(backgroundScope)
        host.app = FakeApp(notificationGranted = false)
        val machine = host.machine
        machine.sync(configuredState())

        assertFalse(machine.startAsFlutter().await())
        assertEquals(0, host.startCalls)
        assertEquals(RunState.STOPPED, machine.runState.value)
        assertEquals(1, host.stoppedNotifications)
    }

    @Test
    fun `a start repeated on a settled run asks for nothing and keeps the service`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()
        val token = host.satisfiedBy
        val app = FakeApp(notificationGranted = false)
        host.app = app

        assertTrue(machine.startAsFlutter().await())

        assertTrue(host.satisfiedBy === token)
        assertEquals(0, app.localNetworkRequests)
        assertEquals(1, host.startCalls)
        assertEquals(0, host.stopCalls)
        assertEquals(RunState.STARTED, machine.runState.value)
    }

    @Test
    fun `a start that changes the service kind is refused down to STOPPED`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState(enable = false))
        machine.startAsFlutter().await()
        machine.sync(configuredState(enable = true))
        host.app = FakeApp(vpnGranted = false)

        assertFalse(machine.startAsFlutter().await())

        assertEquals(1, host.stopCalls)
        assertEquals(RunState.STOPPED, machine.runState.value)
        assertFalse(machine.isRunRequested)
    }

    @Test
    fun `a denied vpn permission cancels the start`() = runTest {
        val host = FakeHost(backgroundScope)
        host.app = FakeApp(vpnGranted = false)
        val machine = host.machine
        machine.sync(configuredState())

        assertFalse(machine.startAsFlutter().await())
        assertEquals(0, host.startCalls)
        assertEquals(listOf(StartFailure.VPN_PERMISSION), host.stopFailures)
    }

    /** Flutter opened the Core's listeners before asking, and may be gone before it hears back. */
    @Test
    fun `a start refused before any service came up closes the core without passing STOPPING`() =
        runTest {
            val host = FakeHost(backgroundScope)
            host.app = FakeApp(vpnGranted = false)
            val machine = host.machine
            machine.sync(configuredState())
            val states = mutableListOf<RunState>()
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) {
                machine.runState.toList(states)
            }

            assertFalse(machine.startAsFlutter().await())
            testScheduler.runCurrent()

            assertEquals(1, host.stopCalls)
            assertFalse(states.contains(RunState.STOPPING))
            assertEquals(RunState.STOPPED, machine.runState.value)
        }

    /**
     * Without a foreground app there is nobody to show the system consent dialog, so the machine
     * has to explain the refusal itself.
     */
    @Test
    fun `a missing vpn permission is reported when no app is attached`() = runTest {
        val host = FakeHost(backgroundScope)
        host.vpnPermissionGranted = false
        val machine = host.machine
        machine.sync(configuredState())

        assertFalse(machine.startAsFlutter().await())
        assertTrue(host.toasts.contains(VPN_PERMISSION_MESSAGE))
    }

    @Test
    fun `a proxy-only start does not need the vpn permission`() = runTest {
        val host = FakeHost(backgroundScope)
        host.vpnPermissionGranted = false
        val machine = host.machine
        machine.sync(configuredState(enable = false))

        assertTrue(machine.startAsFlutter().await())
        assertEquals(1, host.startCalls)
    }

    @Test
    fun `the local network prompt is asked once and never blocks the start`() = runTest {
        val host = FakeHost(backgroundScope)
        val app = FakeApp(localNetworkGranted = false)
        host.app = app
        val machine = host.machine
        machine.sync(configuredState())

        assertTrue(machine.startAsFlutter().await())
        assertEquals(1, app.localNetworkRequests)
        assertEquals(1, host.startCalls)
    }

    @Test
    fun `a stop request drives the service to STOPPED`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()

        assertTrue(machine.requestStop().await())
        assertEquals(RunState.STOPPED, machine.runState.value)
        assertEquals(1, host.stopCalls)
        assertEquals(0, host.stoppedNotifications)
    }

    @Test
    fun `stopping an already stopped service touches nothing`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine

        assertTrue(machine.requestStop().await())
        assertEquals(0, host.stopCalls)
    }

    @Test
    fun `a stop that lands mid-preparation keeps the service stopped`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        val app = FakeApp()
        host.app = app
        app.beforeVpnPrepared = { machine.requestStop() }

        assertFalse(machine.startAsFlutter().await())
        assertEquals(0, host.startCalls)
        assertEquals(RunState.STOPPED, machine.runState.value)
    }

    @Test
    fun `a start reports failure when a stop overtakes the service call`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        host.service.beforeStart = { machine.requestStop() }

        assertFalse(machine.startAsFlutter().await())
        assertEquals(0, host.stoppedNotifications)
    }

    @Test
    fun `a lost binding clears the state for the request its run served`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()

        host.system.lose()
        testScheduler.runCurrent()

        assertEquals(RunState.STOPPED, machine.runState.value)
        assertFalse(machine.isRunRequested)
        assertEquals(1, host.stoppedNotifications)
        assertEquals(host.system.binds, host.system.unbinds)
    }

    /** Barrier: the restart waits on the consent dialog when the old run's binding is lost. */
    @Test
    fun `a lost binding never offers STOPPED while a newer start is on its way`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()
        val app = FakeApp(holdVpnPreparation = true)
        host.app = app
        val states = recordStates(machine, skipCurrent = true)

        val restart = machine.restartAsFlutter()
        testScheduler.runCurrent()
        host.system.lose()
        testScheduler.runCurrent()

        assertTrue(machine.isRunRequested)
        assertFalse(states.contains(RunState.STOPPED))
        assertEquals(0, host.stoppedNotifications)
        requireNotNull(app.held).settle(true)
        assertTrue(restart.await())
        assertEquals(RunState.STARTED, machine.runState.value)
    }

    /** Barrier: the binding is lost, its clean-up not yet run, when the same start comes again. */
    @Test
    fun `a start after a loss its clean-up has not settled yet brings a new run up`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()

        host.system.lose()
        assertTrue(machine.startAsFlutter().await())
        testScheduler.runCurrent()

        assertEquals(RunState.STARTED, machine.runState.value)
        assertEquals(2, host.system.binds)
        assertEquals(2, host.startCalls)
        assertEquals(0, host.stoppedNotifications)
    }

    @Test
    fun `handleStartAction hands the start to the tile when one is attached`() = runTest {
        val host = FakeHost(backgroundScope)
        val tile = FakeTile()
        host.tile = tile
        val machine = host.machine

        machine.handleStartAction()

        assertEquals(1, tile.startCount)
        assertEquals(0, host.setupCalls)
    }

    @Test
    fun `handleStartAction is a no-op while a run is already requested`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()
        val startsBefore = host.startCalls

        machine.handleStartAction()

        assertEquals(startsBefore, host.startCalls)
        assertEquals(0, host.setupCalls)
    }

    @Test
    fun `handleStartAction reports a missing configuration`() = runTest {
        val host = FakeHost(backgroundScope)
        host.storedSharedState = SharedState()
        val machine = host.machine

        machine.handleStartAction()

        assertEquals(listOf(MISSING_CONFIG_MESSAGE), host.toasts)
        assertEquals(0, host.setupCalls)
        assertFalse(machine.isRunRequested)
    }

    @Test
    fun `handleStartAction loads the stored configuration and sets the core up`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine

        machine.handleStartAction()

        assertEquals(1, host.setupCalls)
        assertEquals(1, host.startCalls)
        assertEquals(RunState.STARTED, machine.runState.value)
        assertEquals(
            ServiceStateMachine.initParams(host.homeDirPath, host.sdkInt),
            host.lastInitParams,
        )
        assertEquals(Gson().toJson(host.storedSharedState.setupParams), host.lastSetupParams)
    }

    @Test
    fun `a core that rejects the configuration reports its own message`() = runTest {
        val host = FakeHost(backgroundScope)
        host.setupResult = Result.success("proxy group not found")
        val machine = host.machine

        machine.handleStartAction()

        assertTrue(host.toasts.contains("proxy group not found"))
        assertEquals(0, host.startCalls)
    }

    @Test
    fun `a core setup that throws without a message falls back to the generic one`() = runTest {
        val host = FakeHost(backgroundScope)
        host.setupResult = Result.failure(RuntimeException("   "))
        val machine = host.machine

        machine.handleStartAction()

        assertTrue(host.toasts.contains(INVALID_CONFIG_MESSAGE))
        assertEquals(0, host.startCalls)
    }

    @Test
    fun `a service that refuses the start after a good setup is reported`() = runTest {
        val host = FakeHost(backgroundScope)
        host.service.failStart = true
        val machine = host.machine

        machine.handleStartAction()

        assertTrue(host.toasts.contains(START_FAILED_MESSAGE))
        assertFalse(machine.isRunRequested)
    }

    @Test
    fun `handleStopAction stops the service itself and reports it to Flutter`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()
        val tile = FakeTile()
        host.tile = tile

        machine.handleStopAction()

        assertEquals(0, tile.startCount)
        assertEquals(1, host.stopCalls)
        assertEquals(RunState.STOPPED, machine.runState.value)
        assertEquals(1, host.stoppedNotifications)
    }

    @Test
    fun `a toggle during the native setup cancels the start without reporting a failure`() =
        runTest {
            val host = FakeHost(backgroundScope)
            val machine = host.machine
            host.duringSetup = { machine.handleToggleAction() }

            machine.handleStartAction()

            assertEquals(1, host.setupCalls)
            assertEquals(0, host.startCalls)
            assertFalse(host.toasts.contains(START_FAILED_MESSAGE))
            assertFalse(machine.isRunRequested)
            assertEquals(RunState.STOPPED, machine.runState.value)
        }

    /** The setup already opened the Core's ports, so a start that ends there has to close them. */
    @Test
    fun `a native start that does not end up running tears the core setup down`() = runTest {
        val cancelled = FakeHost(backgroundScope)
        val cancelledMachine = cancelled.machine
        cancelled.duringSetup = { cancelledMachine.handleToggleAction() }
        cancelledMachine.handleStartAction()

        val refused = FakeHost(backgroundScope)
        refused.vpnPermissionGranted = false
        refused.machine.handleStartAction()

        val rejected = FakeHost(backgroundScope)
        rejected.setupResult = Result.success("proxy group not found")
        rejected.machine.handleStartAction()

        assertEquals(listOf(1, 1, 1), listOf(cancelled, refused, rejected).map { it.stopCalls })
    }

    @Test
    fun `a native start that runs leaves the core setup alone`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine

        machine.handleStartAction()

        assertEquals(0, host.stopCalls)
        assertEquals(RunState.STARTED, machine.runState.value)
    }

    @Test
    fun `a second start action during the native setup is ignored`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        host.duringSetup = { machine.handleStartAction() }

        machine.handleStartAction()

        assertEquals(1, host.setupCalls)
        assertEquals(1, host.startCalls)
        assertEquals(RunState.STARTED, machine.runState.value)
    }

    @Test
    fun `handleStopAction is a no-op while nothing is running`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine

        machine.handleStopAction()

        assertEquals(0, host.stopCalls)
        assertTrue(host.toasts.isEmpty())
    }

    @Test
    fun `handleStopAction announces itself before stopping`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState().copy(stopTip = "Stopping..."))
        machine.startAsFlutter().await()

        machine.handleStopAction()

        assertEquals(listOf("Stopping..."), host.toasts)
        assertEquals(1, host.stopCalls)
    }

    @Test
    fun `handleToggleAction starts when stopped and stops when started`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine

        machine.handleToggleAction()
        assertEquals(1, host.startCalls)

        machine.handleToggleAction()
        assertEquals(1, host.stopCalls)
    }

    @Test
    fun `a revoke naming an earlier run leaves the current one running`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()
        val revoked = requireNotNull(host.runtime).run
        machine.restartAsFlutter().await()

        machine.deliverRevoke(revoked)

        assertEquals(1, host.stopCalls)
        assertEquals(RunState.STARTED, machine.runState.value)
        assertEquals(0, host.stoppedNotifications)
    }

    @Test
    fun `a revoke stops the vpn service even with Flutter attached`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()
        host.tile = FakeTile()

        machine.deliverRevoke(requireNotNull(host.service.revoke()))

        assertEquals(1, host.stopCalls)
        assertEquals(RunState.STOPPED, machine.runState.value)
        assertEquals(1, host.stoppedNotifications)
        assertEquals(0, host.service.tunnelsHeld)
    }

    @Test
    fun `a synced state pushes the notification straight through`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine

        machine.sync(
            SharedState(
                currentProfileName = "Work",
                stopText = "Disconnect",
                onlyStatisticsProxy = true,
            ),
        )

        assertEquals(listOf(NotificationParams("Work", "Disconnect", true)), host.notificationParams)
    }

    @Test
    fun `a start that a stop overtakes never announces STARTED`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        val states = mutableListOf<RunState>()
        backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) {
            machine.runState.toList(states)
        }
        host.service.beforeStart = { machine.requestStop() }

        assertFalse(machine.startAsFlutter().await())
        testScheduler.runCurrent()

        assertFalse(states.contains(RunState.STARTED))
        assertEquals(RunState.STOPPED, machine.runState.value)
        assertEquals(null, host.runtime)
    }

    @Test
    fun `a start rolled back after the service came up stops it again`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        host.service.beforeStart = {
            host.app = FakeApp(vpnGranted = false)
            machine.startAsFlutter()
        }

        assertFalse(machine.startAsFlutter().await())
        testScheduler.runCurrent()

        assertEquals(1, host.stopCalls)
        assertEquals(null, host.runtime)
        assertEquals(RunState.STOPPED, machine.runState.value)
        assertFalse(machine.isRunRequested)
    }

    @Test
    fun `a start that overtakes another inside the binding window brings up its own run`() =
        runTest {
            val host = FakeHost(backgroundScope)
            val machine = host.machine
            machine.sync(configuredState())
            var second: Deferred<RunObservation?>? = null
            host.service.beforeStart = {
                host.service.beforeStart = null
                second = machine.requestStart(vpnOptions().copy(mtu = 1400))
            }

            assertNull(machine.requestStart(vpnOptions().copy(mtu = 1500)).await())
            assertEquals(1400, requireNotNull(second).await()?.options?.mtu)
            testScheduler.runCurrent()

            assertEquals(RunId(1L, 2L), host.runtime?.run)
            with(host.service) { assertEquals(listOf(1, 1, 0), listOf(attached, discarded, detached)) }
            assertEquals(RunState.STARTED, machine.runState.value)
        }

    @Test
    fun `a start adopts a run only while it is still the newest request`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        assertTrue(machine.startAsFlutter().await())
        machine.requestStop()
        val older = machine.startAsFlutter()
        val olderRequest = host.arbiter.current()
        val newer = host.landInTransition(olderRequest)
        val owners = mutableListOf<RunIntentArbiter.Token?>()
        host.runStates.beforeWrite = { owners += host.runtime?.satisfiedBy }

        assertFalse(older.await())
        assertTrue(requireNotNull(newer()).await())
        testScheduler.runCurrent()

        assertFalse(owners.any { it === olderRequest })
        assertEquals(1, host.startCalls)
        assertEquals(RunState.STARTED, machine.runState.value)
    }

    /** Barrier: the first start has its ticket and waits for its binding when the second lands. */
    @Test
    fun `a start that lands while another waits for its binding takes over from it`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        var second: Deferred<RunObservation?>? = null
        host.system.beforeConnect = {
            host.system.beforeConnect = null
            second = machine.requestStart(vpnOptions().copy(mtu = 1400))
        }

        assertNull(machine.requestStart(vpnOptions().copy(mtu = 1500)).await())
        assertEquals(1400, requireNotNull(second).await()?.options?.mtu)
        testScheduler.runCurrent()

        assertEquals(RunId(1L, 2L), host.runtime?.run)
        assertEquals(1400, host.service.lastOptions?.mtu)
        with(host.service) { assertEquals(listOf(1, 0, 0), listOf(attached, discarded, detached)) }
        assertEquals(0, host.stoppedNotifications)
    }

    /** Barrier: the proxy run's binding is lost while a VPN start tears it down. */
    @Test
    fun `a binding lost while a start replaces it leaves that start its ticket`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        assertTrue(machine.requestStart(vpnOptions(enable = false)).started().await())
        host.service.beforeStop = {
            host.service.beforeStop = null
            host.system.lose()
        }

        assertTrue(machine.requestStart(vpnOptions(enable = true)).started().await())
        testScheduler.runCurrent()

        assertEquals(RunId(1L, 2L), host.runtime?.run)
        assertEquals(RunState.STARTED, machine.runState.value)
        assertEquals(0, host.stoppedNotifications)
    }

    /** Barrier: inside the transition, past the start's own check, a stop and a newer start land. */
    @Test
    fun `a start admits its run only while it is still the newest request`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        val older = machine.startAsFlutter()
        val newer = host.landInTransition(host.arbiter.current())

        assertFalse(older.await())
        assertTrue(requireNotNull(newer()).await())
        testScheduler.runCurrent()

        assertEquals(RunId(1L, 2L), host.runtime?.run)
        with(host.service) { assertEquals(listOf(1, 0, 0), listOf(attached, discarded, detached)) }
    }

    @Test
    fun `a start rebinds when the running service is not the one the options ask for`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        host.service.beforeStart = {
            host.service.beforeStart = null
            machine.requestStart(vpnOptions(enable = true))
        }

        machine.requestStart(vpnOptions(enable = false)).started().await()
        testScheduler.runCurrent()

        assertEquals(2, host.startCalls)
        assertEquals(2, host.system.binds)
        assertEquals(ServiceMode.VPN, host.runtime?.options?.let(ServiceMode::of))
        assertEquals(RunState.STARTED, machine.runState.value)
    }

    @Test
    fun `a stop releases a start that is waiting on the vpn consent`() = runTest {
        val host = FakeHost(backgroundScope)
        val app = FakeApp(holdVpnPreparation = true)
        host.app = app
        val machine = host.machine
        machine.sync(configuredState())

        val start = machine.startAsFlutter()
        testScheduler.runCurrent()
        assertEquals(0, host.startCalls)

        assertTrue(machine.requestStop().await())
        assertFalse(start.await())
        assertEquals(0, host.startCalls)
        assertFalse(requireNotNull(app.held).isLive)
        assertEquals(RunState.STOPPED, machine.runState.value)
    }

    @Test
    fun `a start request that throws is logged and rolled back`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        host.service.beforeStart = { throw IllegalStateException("binder died") }

        assertFalse(machine.startAsFlutter().await())
        assertTrue(host.logs.any { it.contains("binder died") })
        assertFalse(machine.isRunRequested)
        assertEquals(RunState.STOPPED, machine.runState.value)
    }

    @Test
    fun `a restart stops and starts the service under one request`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()

        assertTrue(machine.restartAsFlutter().await())

        assertEquals(1, host.stopCalls)
        assertEquals(2, host.startCalls)
        assertEquals(RunState.STARTED, machine.runState.value)
        assertEquals(0, host.stoppedNotifications)
    }

    @Test
    fun `a stop during a restart keeps the service down`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()
        val states = mutableListOf<RunState>()
        backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) {
            machine.runState.drop(1).toList(states)
        }
        host.service.beforeStart = {
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) {
                machine.handleStopAction()
            }
        }

        assertFalse(machine.restartAsFlutter().await())
        testScheduler.runCurrent()

        assertFalse(states.contains(RunState.STARTED))
        assertEquals(RunState.STOPPED, machine.runState.value)
        assertEquals(null, host.runtime)
        assertFalse(machine.isRunRequested)
        assertEquals(1, host.stoppedNotifications)
    }

    @Test
    fun `a stop between the halves of a restart starts nothing`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()
        host.service.beforeStop = {
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) {
                machine.handleStopAction()
            }
        }

        assertFalse(machine.restartAsFlutter().await())
        testScheduler.runCurrent()

        assertEquals(1, host.startCalls)
        assertEquals(RunState.STOPPED, machine.runState.value)
        assertEquals(1, host.stoppedNotifications)
    }

    /** Barrier: the tunnel is open, not yet the Core's, when the system revokes it. */
    @Test
    fun `a revoke before the Core takes the tunnel discards it and never announces STARTED`() =
        runTest {
            val host = FakeHost(backgroundScope)
            val machine = host.machine
            machine.sync(configuredState())
            val states = recordStates(machine)
            host.service.afterTunnelOpened = {
                val revoked = requireNotNull(host.service.revoke())
                eagerly { machine.deliverRevoke(revoked) }
            }

            assertFalse(machine.startAsFlutter().await())
            testScheduler.runCurrent()

            assertFalse(states.contains(RunState.STARTED))
            assertEquals(RunState.STOPPED, machine.runState.value)
            assertNull(host.runtime)
            assertEquals(1, host.service.discarded)
            assertEquals(0, host.service.attached)
            assertEquals(listOf(StartFailure.SERVICE), host.stopFailures)
        }

    /** Barrier: the first restart's commit, while a second restart is already the newest. */
    @Test
    fun `a superseded restart never announces STARTED for the newer one`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()
        val states = mutableListOf<RunState>()
        backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) {
            machine.runState.drop(1).toList(states)
        }
        var second: Deferred<Boolean>? = null
        host.system.beforeCommit = {
            host.system.beforeCommit = null
            second = machine.restartAsFlutter()
        }

        machine.restartAsFlutter().await()
        assertTrue(requireNotNull(second).await())
        testScheduler.runCurrent()

        assertEquals(listOf(RunState.STARTING, RunState.STARTED), states.distinct())
        assertEquals(RunState.STARTED, states.last())
        assertEquals(1, states.count { it == RunState.STARTED })
        assertEquals(3, host.startCalls)
    }

    /** Barrier: after the start checked its token, before the consent wait registers. */
    @Test
    fun `a stop that lands before the consent wait registers shows no dialog`() = runTest {
        // Eager, so the stop runs to its end inside the barrier as it does on another thread.
        val host = FakeHost(
            CoroutineScope(backgroundScope.coroutineContext + UnconfinedTestDispatcher(testScheduler)),
        )
        val app = FakeApp(holdVpnPreparation = true)
        var dialogs = 0
        app.beforeVpnPrepared = { dialogs++ }
        host.app = app
        val machine = host.machine
        machine.sync(configuredState())
        host.onApp = { call -> if (call == 2) machine.requestStop() }

        assertFalse(machine.startAsFlutter().await())
        testScheduler.runCurrent()
        assertEquals(0, dialogs)

        host.onApp = null
        host.app = FakeApp()
        assertTrue(machine.startAsFlutter().await())
        assertEquals(RunState.STARTED, machine.runState.value)
    }

    @Test
    fun `a shared state that arrived earlier never replaces a later one`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        val earlier = machine.claimSharedState()
        val later = machine.claimSharedState()
        val proxy = configuredState(enable = false).copy(currentProfileName = "B", mitm = true)
        val vpn = configuredState(enable = true).copy(currentProfileName = "A", mitm = false)

        machine.applySharedState(later, proxy)
        machine.applySharedState(earlier, vpn)
        machine.handleStartAction()

        assertEquals(false, host.service.lastOptions?.enable)
        assertEquals("B", host.notificationParams.last().title)
        assertEquals(true, host.mitm.last())
    }

    /** Barrier: the native start arrives with a sync claimed but not yet applied. */
    @Test
    fun `a native start waits for a sync that arrived before it`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState(enable = true))
        val pending = machine.claimSharedState()

        eagerly { machine.handleStartAction() }
        assertEquals(0, host.setupCalls)
        machine.applySharedState(pending, configuredState(enable = false))
        testScheduler.runCurrent()

        assertEquals(false, host.service.lastOptions?.enable)
        assertEquals(RunState.STARTED, machine.runState.value)
    }

    @Test
    fun `a sync that failed to parse still releases the native start waiting on it`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        val pending = machine.claimSharedState()

        eagerly { machine.handleStartAction() }
        machine.rejectSharedState(pending)
        testScheduler.runCurrent()

        assertEquals(RunState.STARTED, machine.runState.value)
    }

    /** Barrier: a later bad sync settles while an earlier good one is still being parsed. */
    @Test
    fun `a later bad sync does not release a native start waiting on an earlier good one`() =
        runTest {
            val host = FakeHost(backgroundScope)
            val machine = host.machine
            machine.sync(configuredState(enable = true))
            val good = machine.claimSharedState()
            val bad = machine.claimSharedState()

            eagerly { machine.handleStartAction() }
            machine.rejectSharedState(bad)
            assertEquals(0, host.setupCalls)
            machine.applySharedState(good, configuredState(enable = false))
            testScheduler.runCurrent()

            assertEquals(false, host.service.lastOptions?.enable)
        }

    @Test
    fun `stored preferences keep a newer sync and add only its setup params`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        host.storedSharedState = configuredState(enable = true).copy(currentProfileName = "Stored")
        machine.sync(SharedState(vpnOptions = vpnOptions(enable = false), currentProfileName = "Synced"))

        machine.handleStartAction()
        testScheduler.runCurrent()

        assertEquals(false, host.service.lastOptions?.enable)
        assertEquals("Synced", host.notificationParams.last().title)
        assertTrue(host.lastSetupParams!!.contains("selected-map"))
    }

    @Test
    fun `a newer full sync keeps its setup params over the stored ones`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        host.storedSharedState = configuredState().copy(
            setupParams = JsonParser.parseString("""{"selected-map":{"G":"Stored"}}""").asJsonObject,
        )
        machine.sync(
            configuredState().copy(
                setupParams = JsonParser.parseString("""{"selected-map":{"G":"Synced"}}""")
                    .asJsonObject,
            ),
        )
        machine.sync(SharedState(vpnOptions = vpnOptions(), currentProfileName = "Patched"))

        machine.handleStartAction()

        assertTrue(host.lastSetupParams!!.contains("Synced"))
        assertEquals("Patched", host.notificationParams.last().title)
    }

    @Test
    fun `a start establishes the options its command carries, not the last synced ones`() =
        runTest {
            val host = FakeHost(backgroundScope)
            val machine = host.machine
            machine.sync(configuredState(enable = true))

            assertTrue(machine.requestStart(vpnOptions(enable = false)).started().await())

            assertEquals(false, host.service.lastOptions?.enable)
            assertEquals(ServiceMode.PROXY, host.runtime?.options?.let(ServiceMode::of))
        }

    /** Barrier: the system revoked the run, its broadcast not yet delivered, when a start comes. */
    @Test
    fun `a start repeated on a revoked run brings it up again instead of adopting it`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()
        val revoked = requireNotNull(host.service.revoke())

        assertTrue(machine.startAsFlutter().await())
        machine.deliverRevoke(revoked)

        assertEquals(2, host.startCalls)
        assertEquals(RunState.STARTED, machine.runState.value)
        assertEquals(1, host.service.tunnelsHeld)
        assertEquals(0, host.stoppedNotifications)
    }

    /** Barrier: committed, not yet published, when the system revokes it. */
    @Test
    fun `a revoke between the commit and the publish never announces STARTED`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        val states = recordStates(machine, skipCurrent = true)
        var revoked: RunId? = null
        host.afterCommit { revoked = host.service.revoke() }

        assertFalse(machine.startAsFlutter().await())
        assertEquals(RunState.STARTING, machine.runState.value)
        machine.deliverRevoke(requireNotNull(revoked))

        assertFalse(states.contains(RunState.STARTED))
        assertEquals(RunState.STOPPED, states.last())
        assertEquals(1, host.stoppedNotifications)
        assertEquals(0, host.service.tunnelsHeld)
        assertNull(host.runtime)
    }

    /** Barrier: the receiver matched A and waits while the restart brings B up. */
    @Test
    fun `a revoke of the old run held behind a restart leaves the new run up`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()
        host.service.beforeStop = {
            host.service.beforeStop = null
            val revoked = requireNotNull(host.service.revoke())
            eagerly { machine.deliverRevoke(revoked) }
        }

        assertTrue(machine.restartAsFlutter().await())
        testScheduler.runCurrent()

        assertEquals(RunState.STARTED, machine.runState.value)
        assertEquals(0, host.stoppedNotifications)
        assertEquals(2, host.service.attached)
        assertEquals(1, host.service.tunnelsHeld)
    }

    /** Barrier: B is up in the service, not yet committed, when B is revoked. */
    @Test
    fun `a revoke of the new run before its commit fails the restart with one report`() =
        runTest {
            val host = FakeHost(backgroundScope)
            val machine = host.machine
            machine.sync(configuredState())
            machine.startAsFlutter().await()
            val states = recordStates(machine, skipCurrent = true)
            host.system.beforeCommit = {
                host.system.beforeCommit = null
                val revoked = requireNotNull(host.service.revoke())
                eagerly { machine.deliverRevoke(revoked) }
            }

            assertFalse(machine.restartAsFlutter().await())
            testScheduler.runCurrent()

            assertFalse(states.contains(RunState.STARTED))
            assertEquals(RunState.STOPPED, machine.runState.value)
            assertEquals(listOf(StartFailure.SERVICE), host.stopFailures)
            assertEquals(0, host.service.tunnelsHeld)
        }

    /** Barrier: B is committed, not yet published, when B is revoked. */
    @Test
    fun `a revoke of the new run after its commit never announces it STARTED`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()
        val states = recordStates(machine, skipCurrent = true)
        var revoked: RunId? = null
        host.afterCommit { revoked = host.service.revoke() }

        assertFalse(machine.restartAsFlutter().await())
        assertEquals(RunState.STARTING, machine.runState.value)
        machine.deliverRevoke(requireNotNull(revoked))

        assertFalse(states.contains(RunState.STARTED))
        assertEquals(RunState.STOPPED, states.last())
        assertEquals(1, host.stoppedNotifications)
        assertEquals(0, host.service.tunnelsHeld)
    }

    @Test
    fun `a revoke queued by an earlier process cannot stop this process's run`() = runTest {
        val earlier = FakeHost(backgroundScope, generation = 1L)
        earlier.machine.sync(configuredState())
        earlier.machine.startAsFlutter().await()
        val queued = requireNotNull(earlier.service.revoke())
        val current = FakeHost(backgroundScope, generation = 2L)

        current.machine.deliverSystemStart()
        current.machine.deliverRevoke(queued)

        assertEquals(queued.serial, current.runtime?.run?.serial)
        assertEquals(RunState.STARTED, current.machine.runState.value)
        assertEquals(STARTED_AT, current.machine.awaitRunTime())
        assertEquals(0, current.stoppedNotifications)
    }

    @Test
    fun `a system start that the service refuses leaves nothing bound or running`() = runTest {
        val host = FakeHost(backgroundScope)
        host.service.failStart = true
        val machine = host.machine

        machine.deliverSystemStart()

        assertTrue(host.toasts.contains(START_FAILED_MESSAGE))
        assertEquals(host.system.binds, host.system.unbinds)
        assertEquals(1, host.stopCalls)
        assertEquals(0, host.service.modulesUp)
        assertEquals(RunState.STOPPED, machine.runState.value)
    }

    /** [tunnel] is what the run did with its descriptor: attached, discarded, detached. */
    private fun stopDuringStart(tunnel: List<Int>, arm: (FakeHost) -> Unit) = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        val states = recordStates(machine)
        arm(host)

        assertFalse(machine.startAsFlutter().await())
        testScheduler.runCurrent()

        assertFalse(states.contains(RunState.STARTED))
        assertFalse(states.contains(RunState.STOPPING))
        assertEquals(RunState.STOPPED, machine.runState.value)
        assertNull(host.runtime)
        assertEquals(0, host.service.tunnelsHeld)
        assertEquals(0, host.service.modulesUp)
        assertEquals(host.system.binds, host.system.unbinds)
        assertEquals(0, host.stoppedNotifications)
        with(host.service) { assertEquals(tunnel, listOf(attached, discarded, detached)) }
        assertEquals(2, host.system.listenerStops)
    }

    /** Barrier: bound and connected, the service not yet started. */
    @Test
    fun `a stop before the service starts keeps it from starting`() {
        lateinit var host: FakeHost
        stopDuringStart(tunnel = listOf(0, 0, 0)) {
            host = it
            it.system.beforeConnect = { it.machine.requestStop() }
        }
        assertEquals(0, host.startCalls)
    }

    /** Barrier: the older start waits for its binding when a stop and then a newer start land. */
    @Test
    fun `a stop before the binding returns keeps the older start off under a newer one`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        var newer: Deferred<Boolean>? = null
        host.system.beforeConnect = {
            host.system.beforeConnect = null
            machine.requestStop()
            newer = machine.startAsFlutter()
        }

        assertFalse(machine.startAsFlutter().await())
        assertTrue(requireNotNull(newer).await())
        testScheduler.runCurrent()

        assertEquals(RunState.STARTED, machine.runState.value)
        assertEquals(RunId(1L, 2L), host.runtime?.run)
        with(host.service) { assertEquals(listOf(1, 0, 0), listOf(attached, discarded, detached)) }
        assertEquals(0, host.stoppedNotifications)
    }

    /** Barrier: the tunnel is open, not yet the Core's. */
    @Test
    fun `a stop before the Core takes the tunnel releases it`() =
        stopDuringStart(tunnel = listOf(0, 1, 0)) {
            it.service.afterTunnelOpened = { it.machine.requestStop() }
        }

    /** Barrier: the Core has the tunnel, the run is not yet committed. */
    @Test
    fun `a stop before the commit releases the run the service brought up`() =
        stopDuringStart(tunnel = listOf(1, 0, 1)) {
            it.system.beforeCommit = { it.machine.requestStop() }
        }

    /** Barrier: the service is up, not yet committed, when its binding is lost. */
    @Test
    fun `a binding lost before the commit refuses it`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        val states = recordStates(machine)
        host.system.beforeCommit = { host.system.lose() }

        assertFalse(machine.startAsFlutter().await())
        testScheduler.runCurrent()

        assertFalse(states.contains(RunState.STARTED))
        assertEquals(RunState.STOPPED, machine.runState.value)
        assertEquals(listOf(StartFailure.SERVICE), host.stopFailures)
    }

    /** Barrier: committed, not yet published, when the binding is lost. */
    @Test
    fun `a binding lost after the commit never announces STARTED and reports one stop`() =
        runTest {
            val host = FakeHost(backgroundScope)
            val machine = host.machine
            machine.sync(configuredState())
            val states = recordStates(machine)
            host.afterCommit { host.system.lose() }

            machine.startAsFlutter().await()
            testScheduler.runCurrent()

            assertFalse(states.contains(RunState.STARTED))
            assertEquals(RunState.STOPPED, machine.runState.value)
            assertEquals(1, host.stoppedNotifications)
            assertEquals(host.system.binds, host.system.unbinds)
        }

    /** Barrier: the prepare post is still queued for the main thread when a stop withdraws it. */
    @Test
    fun `a consent request withdrawn before the main thread runs it shows no dialog`() = runTest {
        val host = FakeHost(backgroundScope)
        val app = MainThreadApp()
        host.app = app
        val machine = host.machine
        machine.sync(configuredState())

        val start = machine.startAsFlutter()
        testScheduler.runCurrent()
        machine.requestStop()
        app.runPosted()

        assertEquals(0, app.dialogs)
        assertFalse(start.await())
    }

    /** Barrier: the stop that withdrew the dialog's request has not run yet. */
    @Test
    fun `a start after a withdrawn consent does not wait for the dialog to be answered`() =
        runTest {
            val host = FakeHost(backgroundScope)
            val app = MainThreadApp()
            host.app = app
            val machine = host.machine
            machine.sync(configuredState())
            val first = machine.startAsFlutter()
            testScheduler.runCurrent()
            app.runPosted()
            assertEquals(1, app.dialogs)

            machine.requestStop()
            val second = machine.requestStart(vpnOptions(enable = false)).started()
            testScheduler.runCurrent()

            assertTrue(second.isCompleted)
            assertTrue(second.await())
            assertFalse(first.await())
            assertEquals(RunState.STARTED, machine.runState.value)
        }

    /** Barrier: the restart is accepted and waits for consent, not yet in a transition, when A is revoked. */
    @Test
    fun `a revoke of the old run while a restart waits for consent keeps the restart`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.startAsFlutter().await()
        val app = FakeApp(holdVpnPreparation = true)
        host.app = app
        val restart = machine.restartAsFlutter()
        testScheduler.runCurrent()
        val consent = requireNotNull(app.held)

        machine.deliverRevoke(requireNotNull(host.service.revoke()))

        assertTrue(consent.isLive)
        assertEquals(RunState.STARTING, machine.runState.value)
        assertEquals(0, host.stoppedNotifications)
        assertEquals(1, host.system.listenerStops)
        consent.settle(true)
        assertTrue(restart.await())
        assertEquals(RunState.STARTED, machine.runState.value)
        assertEquals(1, host.service.tunnelsHeld)
    }

    /** Barrier: the publish after the commit has decided STARTED, not yet written it, when another thread loses the binding. */
    @Test
    fun `a binding lost while the publish writes STARTED waits for that write`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        var loss: Thread? = null
        var lostWhilePublishing = false
        var startedWithoutRun = false
        host.runStates.beforeWrite = { next ->
            if (next == RunState.STARTED && loss == null) {
                val competitor = thread { host.system.lose() }
                loss = competitor
                competitor.join(LOCK_WAIT_MILLIS)
                lostWhilePublishing = !competitor.isAlive
                startedWithoutRun = host.runtime == null
            }
        }

        machine.startAsFlutter().await()
        host.runStates.beforeWrite = null
        requireNotNull(loss).join()
        testScheduler.runCurrent()

        assertFalse(lostWhilePublishing)
        assertFalse(startedWithoutRun)
        assertEquals(RunState.STOPPED, machine.runState.value)
        assertEquals(1, host.stoppedNotifications)
    }

    /** Barrier: an older stop has minted its intent on another thread when a newer start asks for consent. */
    @Test
    fun `an older stop never takes the consent wait of a newer start`() = runTest {
        val host = FakeHost(backgroundScope)
        val app = FakeApp(holdVpnPreparation = true)
        host.app = app
        val machine = host.machine
        machine.sync(configuredState())
        val minted = CountDownLatch(1)
        val resume = CountDownLatch(1)
        host.arbiter.onMint = { running ->
            if (!running) {
                host.arbiter.onMint = null
                minted.countDown()
                resume.await(1, TimeUnit.SECONDS)
            }
        }
        val stop = thread { machine.requestStop() }
        minted.await()

        val start = thread { machine.startAsFlutter() }
        start.join(LOCK_WAIT_MILLIS)
        if (!start.isAlive) testScheduler.runCurrent()
        resume.countDown()
        stop.join()
        start.join()
        testScheduler.runCurrent()

        assertTrue(requireNotNull(app.held).isLive)
        assertEquals(RunState.STARTING, machine.runState.value)
    }

    @Test
    fun `a start on a run of the same mode answers with the options the run actually uses`() =
        runTest {
            val host = FakeHost(backgroundScope)
            val machine = host.machine
            machine.sync(configuredState())
            machine.requestStart(vpnOptions().copy(mtu = 1500)).await()

            host.now = STARTED_AT + 60_000
            val adopted = machine.requestStart(vpnOptions().copy(mtu = 1400)).await()

            assertEquals(1500, adopted?.options?.mtu)
            assertEquals(STARTED_AT, adopted?.startedAt)
            assertEquals(1, host.startCalls)
        }

    @Test
    fun `a restart answers with the options it brought the run up with`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.requestStart(vpnOptions().copy(mtu = 1500)).await()

        host.now = STARTED_AT + 60_000
        val adopted = machine.requestRestart(vpnOptions().copy(mtu = 1400)).await()

        assertEquals(1400, adopted?.options?.mtu)
        assertEquals(STARTED_AT + 60_000, adopted?.startedAt)
        assertEquals(1400, host.runtime?.options?.mtu)
    }

    /** Barrier: a full sync is still being parsed when a patch claimed after it is applied. */
    @Test
    fun `an earlier full sync parsed after a later patch still lands its setup params`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        fun selected(group: String) =
            JsonParser.parseString("""{"selected-map":{"G":"$group"}}""").asJsonObject
        host.storedSharedState =
            configuredState().copy(currentProfileName = "Disk", setupParams = selected("Disk"))
        val full = machine.claimSharedState()
        val patch = machine.claimSharedState()

        eagerly { machine.handleStartAction() }
        machine.applySharedState(
            patch,
            SharedState(vpnOptions = vpnOptions(), currentProfileName = "Patched"),
        )
        assertEquals(0, host.setupCalls)
        machine.applySharedState(
            full,
            configuredState().copy(currentProfileName = "Full", setupParams = selected("Full")),
        )
        testScheduler.runCurrent()

        assertTrue(host.lastSetupParams!!.contains("Full"))
        assertEquals("Patched", host.notificationParams.last().title)
    }

    @Test
    fun `a queued permission failure keeps its own revision after a later start fails`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        host.deferStopDelivery = true
        host.vpnPermissionGranted = false
        machine.sync(configuredState())

        assertNull(
            machine.requestStart(vpnOptions()) { host.stopReporter.recordCommand(1) }.await(),
        )
        host.vpnPermissionGranted = true
        host.service.failStart = true
        assertNull(
            machine.requestStart(vpnOptions()) { host.stopReporter.recordCommand(2) }.await(),
        )

        host.drainMainQueue()

        assertEquals(
            listOf(1 to StartFailure.VPN_PERMISSION, 2 to StartFailure.SERVICE),
            host.deliveredStops,
        )
    }

    @Test
    fun `a failure reconciling while a later start fails still delivers its original revision`() =
        runTest {
            val host = FakeHost(backgroundScope)
            val machine = host.machine
            host.vpnPermissionGranted = false
            machine.sync(configuredState())
            var later: Deferred<RunObservation?>? = null
            host.system.beforeStopServices = {
                host.system.beforeStopServices = null
                host.vpnPermissionGranted = true
                host.service.failStart = true
                later = machine.requestStart(vpnOptions()) { host.stopReporter.recordCommand(2) }
            }

            assertNull(
                machine.requestStart(vpnOptions()) { host.stopReporter.recordCommand(1) }.await(),
            )
            assertNull(requireNotNull(later).await())

            assertEquals(
                setOf(1 to StartFailure.VPN_PERMISSION, 2 to StartFailure.SERVICE),
                host.deliveredStops.toSet(),
            )
            assertEquals(2, host.deliveredStops.size)
        }

    @Test
    fun `a native stop superseded by a newer start does not report stopped for the newer revision`() =
        runTest {
            val host = FakeHost(backgroundScope)
            val machine = host.machine
            machine.sync(configuredState())
            machine.requestStart(vpnOptions()) { host.stopReporter.recordCommand(1) }.await()
            var later: Deferred<RunObservation?>? = null
            host.service.beforeStop = {
                host.service.beforeStop = null
                host.service.failStart = true
                later = machine.requestStart(vpnOptions()) { host.stopReporter.recordCommand(2) }
            }

            machine.handleStopAction()
            assertNull(requireNotNull(later).await())

            assertEquals(listOf(2 to StartFailure.SERVICE), host.deliveredStops)
        }

    @Test
    fun `an adopted run reports its latest Flutter command revision on revoke`() = runTest {
        val host = FakeHost(backgroundScope)
        val machine = host.machine
        machine.sync(configuredState())
        machine.requestStart(vpnOptions()) { host.stopReporter.recordCommand(1) }.await()
        machine.requestStart(vpnOptions()) { host.stopReporter.recordCommand(5) }.await()

        val revoked = requireNotNull(host.service.revoke())
        machine.handleBroadcast(BroadcastAction.VPN_REVOKED, revoked.extras()::get)

        assertEquals(listOf(5 to null), host.deliveredStops)
    }

    @Test
    fun `a service loss racing ahead of a stop still publishes STOPPED without reporting the old run`() =
        runTest {
            val host = FakeHost(backgroundScope)
            val machine = host.machine
            machine.sync(configuredState())
            machine.requestStart(vpnOptions()) { host.stopReporter.recordCommand(1) }.await()

            val stop = machine.requestStop { host.stopReporter.recordCommand(2) }
            assertEquals(RunState.STOPPING, machine.runState.value)
            host.system.lose()

            assertTrue(stop.await())
            testScheduler.runCurrent()

            assertEquals(RunState.STOPPED, machine.runState.value)
            assertEquals(emptyList<Pair<Int, StartFailure?>>(), host.deliveredStops)
        }
}
