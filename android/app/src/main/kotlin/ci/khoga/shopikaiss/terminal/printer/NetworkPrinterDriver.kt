package ci.khoga.shopikaiss.terminal.printer

import java.io.InputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException

/**
 * Imprimante ticket sur le réseau du lieu (Wi-Fi ou câble), en ESC/POS brut sur TCP, port 9100 par
 * défaut : même transport que l'application ECAS (`thermal_transport.dart`, connexion de 5 s).
 *
 * Une connexion par ordre : les imprimantes réseau ferment souvent une connexion restée ouverte, et
 * une connexion neuve évite d'écrire dans une socket morte après une coupure du Wi-Fi.
 */
class NetworkPrinterDriver(private val address: String) : PrinterDriver {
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
        val socket = Socket()
        try {
            socket.connect(InetSocketAddress(host, port), CONNECT_TIMEOUT_MS)
            socket.soTimeout = CONNECT_TIMEOUT_MS
            socket.tcpNoDelay = true
            return socket
        } catch (e: Exception) {
            try { socket.close() } catch (_: Exception) {}
            throw IllegalStateException(NETWORK_CONNECT_FAILED, e)
        }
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
        const val NETWORK_ADDRESS_INVALID = "network_address_invalid"
        const val NETWORK_CONNECT_FAILED = "network_connect_failed"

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
    }
}
