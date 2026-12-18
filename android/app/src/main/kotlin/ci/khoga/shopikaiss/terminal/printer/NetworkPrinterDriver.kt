package ci.khoga.shopikaiss.terminal.printer

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import ci.khoga.shopikaiss.terminal.LocalLog
import java.io.InputStream
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.concurrent.Callable
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Imprimante ticket sur le réseau (Wi-Fi ou câble), en ESC/POS brut sur TCP, port 9100 par défaut :
 * même transport que l'application ECAS (`thermal_transport.dart`, connexion de 5 s).
 *
 * Cas fréquent : l'imprimante diffuse son propre Wi-Fi (point d'accès « sans Internet ») et la tablette
 * s'y connecte. Android peut alors garder un autre réseau (données mobiles) par défaut : la socket est
 * donc liée d'abord au réseau Wi-Fi, puis au réseau par défaut en secours.
 *
 * Une connexion par ordre : les imprimantes réseau ferment souvent une connexion restée ouverte, et
 * une connexion neuve évite d'écrire dans une socket morte après une coupure du Wi-Fi.
 */
class NetworkPrinterDriver(private val context: Context, private val address: String) : PrinterDriver {
    override val id = PrinterDriver.NETWORK
    override val label = "Imprimante réseau $address"

    override fun write(bytes: ByteArray) {
        connect().use { socket ->
            socket.getOutputStream().apply {
                write(bytes)
                flush()
            }
        }
    }

    override fun status(): PrinterStatus = try {
        connect().use { socket ->
            val out = socket.getOutputStream()
            val inp = socket.getInputStream()
            socket.soTimeout = READ_TIMEOUT_MS
            out.write(EscPos.STATUS_OFFLINE); out.flush()
            val offline = readByte(inp)
            out.write(EscPos.STATUS_PAPER); out.flush()
            val paper = readByte(inp)
            if (offline == null && paper == null) PrinterStatus.unknown("no_status_response") else EscPos.parseStatus(offline, paper)
        }
    } catch (e: Exception) {
        PrinterStatus.failure(e.message ?: NETWORK_CONNECT_FAILED)
    }

    private fun connect(): Socket {
        val (host, port) = parse(address) ?: throw IllegalStateException(NETWORK_ADDRESS_INVALID)
        val wifi = wifiNetwork(context)
        val attempts = if (wifi != null) listOf(wifi, null) else listOf(null)
        var last: Exception? = null
        for (network in attempts) {
            try {
                return open(network, host, port, CONNECT_TIMEOUT_MS)
            } catch (e: Exception) {
                last = e
                LocalLog.w("Imprimante réseau $host:$port injoignable (${if (network != null) "Wi-Fi" else "réseau par défaut"})", e)
            }
        }
        throw IllegalStateException(NETWORK_CONNECT_FAILED, last)
    }

    private fun readByte(inp: InputStream): Int? = try {
        inp.read().takeIf { it >= 0 }
    } catch (_: SocketTimeoutException) {
        null
    }

    companion object {
        const val DEFAULT_PORT = 9100
        const val CONNECT_TIMEOUT_MS = 5000
        const val READ_TIMEOUT_MS = 800
        const val PROBE_TIMEOUT_MS = 400
        const val NETWORK_ADDRESS_INVALID = "network_address_invalid"
        const val NETWORK_CONNECT_FAILED = "network_connect_failed"

        /** Ports ESC/POS bruts : 9100 (usuel), 8899 (modules Wi-Fi des imprimantes point d'accès), 9101/9102. */
        val PROBE_PORTS = listOf(9100, 8899, 9101, 9102)

        /** `hôte[:port]` → (hôte, port), port 9100 par défaut ; null si l'adresse est vide ou invalide. */
        fun parse(address: String): Pair<String, Int>? {
            val text = address.trim()
            if (text.isEmpty() || text.any { it.isWhitespace() || it == '/' || it == '@' }) return null
            val colon = text.lastIndexOf(':')
            if (colon < 0) return text to DEFAULT_PORT
            val host = text.substring(0, colon)
            val port = text.substring(colon + 1).toIntOrNull() ?: return null
            if (host.isEmpty() || host.contains(':') || port !in 1..65535) return null
            return host to port
        }

        /** Réseau Wi-Fi actif (même « sans Internet »), ou null. */
        fun wifiNetwork(context: Context): Network? {
            val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            @Suppress("DEPRECATION")
            return cm.allNetworks.firstOrNull { cm.getNetworkCapabilities(it)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true }
        }

        private fun open(network: Network?, host: String, port: Int, timeoutMs: Int): Socket {
            val socket = Socket()
            try {
                network?.bindSocket(socket)
                val target = network?.getByName(host) ?: InetAddress.getByName(host)
                socket.connect(InetSocketAddress(target, port), timeoutMs)
                socket.soTimeout = CONNECT_TIMEOUT_MS
                socket.tcpNoDelay = true
                return socket
            } catch (e: Exception) {
                try { socket.close() } catch (_: Exception) {}
                throw e
            }
        }

        /**
         * Imprimantes qui répondent sur le Wi-Fi : passerelle d'abord (l'imprimante elle-même quand elle
         * diffuse son Wi-Fi), puis les autres adresses du sous-réseau (/24 au plus), sur [PROBE_PORTS].
         * Renvoie `[{address: "IP:port", gateway: bool}]`, passerelle en tête.
         */
        fun discover(context: Context): List<Map<String, Any>> {
            val network = wifiNetwork(context) ?: return emptyList()
            val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val link: LinkProperties = cm.getLinkProperties(network) ?: return emptyList()
            val own = link.linkAddresses.map { it.address }.filterIsInstance<Inet4Address>().firstOrNull() ?: return emptyList()
            val gateway = link.routes.mapNotNull { it.gateway }.filterIsInstance<Inet4Address>().firstOrNull { !it.isAnyLocalAddress }
            val prefix = own.address.copyOf(3)
            val hosts = buildList {
                gateway?.let { add(it.hostAddress!!) }
                for (i in 1..254) {
                    val ip = InetAddress.getByAddress(prefix + i.toByte()).hostAddress!!
                    if (ip != own.hostAddress && ip != gateway?.hostAddress) add(ip)
                }
            }
            val pool = Executors.newFixedThreadPool(64)
            try {
                val jobs = hosts.flatMap { host -> PROBE_PORTS.map { port -> Triple(host, port, pool.submit(Callable { probe(network, host, port) })) } }
                return jobs.filter { (_, _, job) -> runCatching { job.get(PROBE_TIMEOUT_MS * 4L + 2000, TimeUnit.MILLISECONDS) }.getOrDefault(false) }
                    .map { (host, port, _) -> mapOf("address" to "$host:$port", "gateway" to (host == gateway?.hostAddress)) }
            } finally {
                pool.shutdownNow()
            }
        }

        private fun probe(network: Network, host: String, port: Int): Boolean = try {
            open(network, host, port, PROBE_TIMEOUT_MS).close()
            true
        } catch (_: Exception) {
            false
        }
    }
}
