package com.follow.clash

import com.follow.clash.models.SharedState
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

    suspend fun handleVpnRevokeAction(instance: Long) = machine.handleVpnRevokeAction(instance)

    suspend fun awaitRunTime(): Long = machine.awaitRunTime()

    fun requestStart(): Deferred<Boolean> = machine.requestStart()

    fun requestRestart(): Deferred<Boolean> = machine.requestRestart()

    fun requestStop(): Deferred<Boolean> = machine.requestStop()

    fun claimSharedState(): Long = machine.claimSharedState()

    fun syncSharedState(revision: Long, state: SharedState?) =
        machine.syncSharedState(revision, state)

    internal suspend fun handleServiceLost(token: RunRequest) = machine.handleServiceLost(token)
}
