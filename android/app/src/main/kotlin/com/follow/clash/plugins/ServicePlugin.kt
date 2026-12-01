package com.follow.clash.plugins

import com.follow.clash.ServiceController
import com.follow.clash.ServiceState
import com.follow.clash.StartFailure
import com.follow.clash.common.Components
import com.follow.clash.common.GlobalState
import com.follow.clash.core.Core
import com.follow.clash.core.NativeCore
import com.follow.clash.models.RunObservation
import com.follow.clash.models.SharedState
import com.follow.clash.service.NetworkObserver
import com.follow.clash.service.models.VpnOptions
import com.google.gson.Gson
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

internal class StopReporter(
    private val post: (() -> Unit) -> Unit,
    private val send: (revision: Int, failure: StartFailure?) -> Unit,
) {
    private var commandRevision = 0

    fun recordCommand(revision: Int?) {
        if (revision != null) {
            commandRevision = revision
        }
    }

    fun captureStopped(failure: StartFailure?): () -> Unit {
        val revision = commandRevision
        return { post { send(revision, failure) } }
    }
}

class ServicePlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private lateinit var messenger: BinaryMessenger
    private lateinit var channel: MethodChannel
    private lateinit var coreChannel: MethodChannel
    private lateinit var scope: CoroutineScope
    private val gson = Gson()
    private val stopReporter = StopReporter(
        post = { deliver -> scope.launch(Dispatchers.Main) { deliver() } },
        send = { revision, failure ->
            channel.invokeMethod(
                "stopped",
                mapOf("revision" to revision, "failure" to failure?.code),
            )
        },
    )

    @Volatile
    private var dartSession = 0L

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        // The main thread is also Flutter's UI thread, where "init" would load it.
        scope.launch {
            runCatching { Core.load() }
                .onFailure { error -> GlobalState.log("Unable to load the Core: $error") }
        }
        messenger = binding.binaryMessenger
        channel = MethodChannel(messenger, SERVICE_CHANNEL)
        channel.setMethodCallHandler(this)
        // Serial: watchRoute keeps the latest intent by the order calls reach the Core.
        coreChannel = MethodChannel(
            messenger,
            CORE_CHANNEL,
            StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue(),
        )
        coreChannel.setMethodCallHandler(::onCoreMethodCall)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        coreChannel.setMethodCallHandler(null)
        scope.cancel()
        ServiceController.setEventListener(null)
        closeDartSession()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "init" -> initialize(call, result)
            "session" -> attachSession(call, result)
            "shutdown" -> shutdown(result)
            "getRunTime" -> getRunTime(result)
            "syncState" -> syncState(call, result)
            "start" -> run(call, result, ServiceState::requestStart)
            "restart" -> run(call, result, ServiceState::requestRestart)
            "stop" -> stop(call, result)
            else -> result.notImplemented()
        }
    }

    private fun onCoreMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "send" -> sendFrame(call, result)
            else -> result.notImplemented()
        }
    }

    private fun initialize(call: MethodCall, result: MethodChannel.Result) {
        NetworkObserver.start()
        if (call.arguments == FRAMES_FFI) {
            scope.launch {
                runCatching { Core.load() }
                    .onSuccess { result.success("") }
                    .onFailure { error -> result.success(error.message.orEmpty()) }
            }
            return
        }
        ServiceController.setEventListener(::sendEvent)
            .onSuccess { result.success("") }
            .onFailure { error -> result.success(error.message.orEmpty()) }
    }

    private fun attachSession(call: MethodCall, result: MethodChannel.Result) {
        dartSession = (call.arguments as? Number)?.toLong() ?: 0L
        result.success(null)
    }

    private fun closeDartSession() {
        val session = dartSession
        dartSession = 0L
        if (session != 0L) NativeCore.close(session)
    }

    private fun shutdown(result: MethodChannel.Result) {
        ServiceController.setEventListener(null)
        result.success(true)
    }

    private fun sendFrame(call: MethodCall, result: MethodChannel.Result) {
        val data = call.arguments as? ByteArray
        if (data == null) {
            result.error("INVALID_ARGUMENT", "A frame must be a byte array", null)
            return
        }
        ServiceController.sendFrame(data)
            .onSuccess { result.success(null) }
            .onFailure { error -> result.error("CORE_ERROR", error.message, null) }
    }

    private fun getRunTime(result: MethodChannel.Result) {
        scope.launch {
            result.success(ServiceState.awaitRunTime())
        }
    }

    // ATOMIC: a claimed revision must settle even if the engine detaches meanwhile.
    @OptIn(ExperimentalCoroutinesApi::class)
    private fun syncState(call: MethodCall, result: MethodChannel.Result) {
        val data = call.arguments as? String
        val revision = ServiceState.claimSharedState()
        scope.launch(start = CoroutineStart.ATOMIC) {
            val state = runCatching {
                gson.fromJson(data, SharedState::class.java)
            }.getOrNull()
            if (state == null) {
                ServiceState.rejectSharedState(revision)
                result.success("Invalid shared state")
            } else {
                ServiceState.applySharedState(revision, state)
                result.success("")
            }
        }
    }

    // The options are parsed where the command arrives, so its request is claimed in call order.
    private fun run(
        call: MethodCall,
        result: MethodChannel.Result,
        request: (VpnOptions, () -> Unit) -> Deferred<RunObservation?>,
    ) {
        val options = runCatching {
            gson.fromJson(call.argument<String>("options"), VpnOptions::class.java)
        }.getOrNull()
        if (options == null) {
            result.error("INVALID_ARGUMENT", "A run command carries its options", null)
            return
        }
        val revision = call.argument<Int>("revision")
        val settled = request(options) { stopReporter.recordCommand(revision) }
        scope.launch { result.success(settled.await()?.let(gson::toJson)) }
    }

    private fun stop(call: MethodCall, result: MethodChannel.Result) {
        val revision = call.argument<Int>("revision")
        ServiceState.requestStop { stopReporter.recordCommand(revision) }
        result.success(null)
    }

    internal fun captureStopped(failure: StartFailure?): () -> Unit =
        stopReporter.captureStopped(failure)

    private fun sendEvent(value: ByteArray) {
        val message = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall("event", value))
        scope.launch(Dispatchers.Main) {
            messenger.send(SERVICE_CHANNEL, message)
        }
    }

    private companion object {
        val SERVICE_CHANNEL = "${Components.PACKAGE_NAME}/service"
        val CORE_CHANNEL = "${Components.PACKAGE_NAME}/core"
        const val FRAMES_FFI = "ffi"
    }
}
