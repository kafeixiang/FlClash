package com.follow.clash

import com.follow.clash.common.BroadcastAction
import com.follow.clash.models.RunObservation
import com.follow.clash.models.SharedState
import com.follow.clash.service.models.VpnOptions
import io.flutter.embedding.engine.FlutterEngine
import kotlinx.coroutines.Deferred

object ServiceState {
    private val machine = ServiceStateMachine(AndroidServiceStateHost)

    val runState = machine.runState

    val isRunRequested: Boolean
        get() = machine.isRunRequested

    fun attachFlutterEngine(engine: FlutterEngine) =
        AndroidServiceStateHost.attachFlutterEngine(engine)

    fun detachFlutterEngine(engine: FlutterEngine) =
        AndroidServiceStateHost.detachFlutterEngine(engine)

    suspend fun handleToggleAction() = machine.handleToggleAction()

    suspend fun handleStartAction() = machine.handleStartAction()

    suspend fun handleStopAction() = machine.handleStopAction()

    suspend fun handleBroadcast(action: BroadcastAction, extra: (String) -> Long?) =
        machine.handleBroadcast(action, extra)

    suspend fun awaitRunTime(): Long = machine.awaitRunTime()

    fun requestStart(options: VpnOptions): Deferred<RunObservation?> = machine.requestStart(options)

    fun requestRestart(options: VpnOptions): Deferred<RunObservation?> = machine.requestRestart(options)

    fun requestStop(): Deferred<Boolean> = machine.requestStop()

    fun claimSharedState(): Long = machine.claimSharedState()

    fun applySharedState(revision: Long, state: SharedState) =
        machine.applySharedState(revision, state)

    fun rejectSharedState(revision: Long) = machine.rejectSharedState(revision)

    internal suspend fun handleServiceLost(token: RunRequest) = machine.handleServiceLost(token)
}
