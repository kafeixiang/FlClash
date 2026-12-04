package com.follow.clash.plugins

import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import com.follow.clash.common.GlobalState
import com.follow.clash.service.NetworkObserver

data class NetworkPath(
    val default: Any?,
    val physical: Any?,
    val wifi: Boolean,
    val vpn: Boolean,
)

// Android repeats the capabilities callback for signal strength and bandwidth estimates.
class NetworkReports(private val onChanged: (Map<String, Boolean>) -> Unit) {
    private var reported: NetworkPath? = null

    fun offer(path: NetworkPath) {
        if (path == reported) return
        reported = path
        onChanged(mapOf("wifi" to path.wifi, "vpn" to path.vpn))
    }

    fun reset() {
        reported = null
    }
}

// `activeNetwork` can name the previous default for seconds after the callbacks moved on.
class DefaultNetworkWatcher(
    private val connectivity: ConnectivityManager,
    onChanged: (Map<String, Boolean>) -> Unit,
) {
    private val handler = Handler(Looper.getMainLooper())
    private val reports = NetworkReports(onChanged)
    private val report = Runnable { reports.offer(path()) }
    private val physicalChanged: () -> Unit = { schedule() }
    private var registered = false

    @Volatile
    private var current: Pair<Network, NetworkCapabilities>? = null

    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = schedule()

        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
            current = network to capabilities
            schedule()
        }

        override fun onLost(network: Network) {
            if (current?.first == network) current = null
            schedule()
        }
    }

    fun start() {
        if (registered) return
        current = connectivity.activeNetwork?.let { network ->
            connectivity.getNetworkCapabilities(network)?.let { network to it }
        }
        runCatching { connectivity.registerDefaultNetworkCallback(callback) }
            .onSuccess { registered = true }
            .onFailure { error -> GlobalState.log("Unable to watch the default network: $error") }
        NetworkObserver.addListener(physicalChanged)
        handler.post(report)
    }

    fun stop() {
        NetworkObserver.removeListener(physicalChanged)
        handler.removeCallbacks(report)
        reports.reset()
        if (!registered) return
        runCatching { connectivity.unregisterNetworkCallback(callback) }
        registered = false
    }

    private fun schedule() {
        handler.removeCallbacks(report)
        handler.postDelayed(report, SETTLE_MILLIS)
    }

    private fun path(): NetworkPath {
        val (network, capabilities) = current ?: (null to null)
        fun has(transport: Int) = capabilities?.hasTransport(transport) == true
        return NetworkPath(
            default = network,
            physical = NetworkObserver.physical,
            wifi = has(NetworkCapabilities.TRANSPORT_WIFI) ||
                has(NetworkCapabilities.TRANSPORT_WIFI_AWARE),
            vpn = has(NetworkCapabilities.TRANSPORT_VPN),
        )
    }
}

private const val SETTLE_MILLIS = 500L
