package com.nitroxraycore

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log

internal fun currentUnderlay(context: Context): Int? {
    val manager = context.getSystemService(ConnectivityManager::class.java) ?: return null
    val network = manager.activeNetwork ?: return null
    val capabilities = manager.getNetworkCapabilities(network) ?: return null
    if (!capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) return null
    // Android can report our VPN as the default. Its capabilities inherit the
    // physical transports, which change even while its Network handle stays put.
    var transports = 0
    for (transport in PHYSICAL_TRANSPORTS) {
        if (capabilities.hasTransport(transport)) transports = transports or (1 shl transport)
    }
    return transports.takeIf { it != 0 }
}

private val PHYSICAL_TRANSPORTS = intArrayOf(
    NetworkCapabilities.TRANSPORT_WIFI,
    NetworkCapabilities.TRANSPORT_CELLULAR,
    NetworkCapabilities.TRANSPORT_ETHERNET,
    NetworkCapabilities.TRANSPORT_BLUETOOTH,
)

/**
 * Follows the effective physical transports of the app's default network.
 * The callback only schedules a fresh snapshot after the handover settles.
 */
internal class KtalkHandover(
    private val context: Context,
    initialUnderlay: Int?,
    private val restart: (Int, isCurrent: () -> Boolean) -> Int?,
    private val onRestarting: () -> Unit,
    private val onRecovered: () -> Unit,
    private val onExhausted: (isCurrent: () -> Boolean) -> Unit,
) {
    private val manager = context.getSystemService(ConnectivityManager::class.java)
    private val handler = Handler(Looper.getMainLooper())
    private var registered = false
    @Volatile private var closed = false
    @Volatile private var generation = 0
    private var observedUnderlay = initialUnderlay
    private var establishedUnderlay = initialUnderlay
    private var attempts = 0
    private var running = false

    private val update = Runnable { reconcile() }
    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = scheduleUpdate()
        override fun onLost(network: Network) = scheduleUpdate()
        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) = scheduleUpdate()
    }

    fun start() {
        if (closed || manager == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
        try {
            manager.registerDefaultNetworkCallback(callback)
            registered = true
            scheduleUpdate()
        } catch (e: RuntimeException) {
            Log.w(TAG, "Cannot observe default network for KTalk", e)
        }
    }

    fun close() {
        closed = true
        handler.post {
            handler.removeCallbacks(update)
            if (registered) {
                manager?.unregisterNetworkCallback(callback)
                registered = false
            }
        }
    }

    private fun scheduleUpdate() {
        handler.post {
            if (closed) return@post
            handler.removeCallbacks(update)
            handler.postDelayed(update, NETWORK_SETTLE_MS)
        }
    }

    private fun observeUnderlay(): Int? {
        val underlay = currentUnderlay(context)
        if (observedUnderlay != underlay) {
            observedUnderlay = underlay
            generation++
            attempts = 0
        }
        return underlay
    }

    private fun reconcile() {
        if (closed) return
        val underlay = observeUnderlay() ?: return
        if (running || underlay == establishedUnderlay || attempts >= MAX_ATTEMPTS) return
        establishedUnderlay = null
        attempts++
        running = true
        val attemptGeneration = generation
        val isCurrent = {
            !closed && attemptGeneration == generation && currentUnderlay(context) == underlay
        }
        onRestarting()
        Thread({
            val result = try {
                restart(underlay, isCurrent)
            } catch (e: Exception) {
                Log.w(TAG, "KTalk handover attempt failed", e)
                XrayEngine.ERR_BUSY
            }
            handler.post {
                running = false
                if (closed) return@post
                observeUnderlay()
                if (!isCurrent()) {
                    scheduleUpdate()
                } else if (result == 0) {
                    establishedUnderlay = underlay
                    onRecovered()
                } else if (result != null && attempts == MAX_ATTEMPTS) {
                    onExhausted(isCurrent)
                } else if (result != null) {
                    handler.postDelayed(update, RETRY_DELAY_MS)
                }
            }
        }, "ktalk-handover").apply { isDaemon = true }.start()
    }

    private companion object {
        const val TAG = "KtalkHandover"
        const val NETWORK_SETTLE_MS = 1_000L
        const val RETRY_DELAY_MS = 2_000L
        const val MAX_ATTEMPTS = 2
    }
}
