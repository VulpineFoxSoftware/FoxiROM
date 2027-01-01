/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

package org.foxirom.appsource

import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.UnknownHostException
import java.util.concurrent.TimeUnit
import okhttp3.Dns
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.dnsoverhttps.DnsOverHttps

/**
 * Asks Cloudflare over HTTPS first, so the local network neither sees nor changes the names. If that
 * doesn't work, for example because the network blocks it, the DNS of the system answers.
 */
class CloudflareFirstDns(
    client: OkHttpClient = OkHttpClient(),
    addresses: List<String> = ADDRESSES,
    private val onAnswer: (fromCloudflare: Boolean) -> Unit = {}, // for tests
) : Dns {

    private val cloudflare =
        DnsOverHttps.Builder()
            .client(
                client
                    .newBuilder()
                    // For each address, so there is time left to try others
                    .connectTimeout(2, TimeUnit.SECONDS)
                    .readTimeout(2, TimeUnit.SECONDS)
                    .callTimeout(8, TimeUnit.SECONDS)
                    .build()
            )
            .url("https://cloudflare-dns.com/dns-query".toHttpUrl())
            // Never looks up its own name. These are numbers, so this doesn't ask any DNS.
            .bootstrapDnsHosts(addresses.map(InetAddress::getByName))
            // Otherwise it checks each name with a list of all domain endings, which isn't in this app
            .resolvePrivateAddresses(true)
            .build()

    /** Don't wait for the timeout at every name if it is blocked. */
    @Volatile private var skipUntil = 0L

    override fun lookup(hostname: String): List<InetAddress> {
        if (System.nanoTime() >= skipUntil) {
            try {
                return cloudflare.lookup(hostname).usable(hostname).also {
                    skipUntil = 0L
                    onAnswer(true)
                }
            } catch (e: UnknownHostException) {
                // With a cause: no answer. Without: Cloudflare doesn't know the name.
                if (e.cause != null) {
                    val backoffNanos = if (skipUntil == 0L) {
                        TimeUnit.SECONDS.toNanos(10)
                    } else {
                        TimeUnit.MINUTES.toNanos(10)
                    }
                    skipUntil = System.nanoTime() + backoffNanos
                }
            }
        }
        return Dns.SYSTEM.lookup(hostname).usable(hostname).also { onAnswer(false) }
    }

    /** Ad blockers and some networks answer with 0.0.0.0 or 127.0.0.1 for names they block. */
    private fun List<InetAddress>.usable(hostname: String): List<InetAddress> =
        filterNot { it.isLocalOrReserved() }.ifEmpty { throw UnknownHostException("$hostname is blocked") }

    private fun InetAddress.isLocalOrReserved(): Boolean {
        if (isAnyLocalAddress || isLoopbackAddress || isLinkLocalAddress || isSiteLocalAddress || isMulticastAddress) {
            return true
        }
        val bytes = address
        return when (this) {
            is Inet4Address -> {
                val b0 = bytes[0].toInt() and 0xFF
                val b1 = bytes[1].toInt() and 0xFF
                // CGNAT 100.64.0.0/10, "this network" 0.0.0.0/8, broadcast 255.255.255.255
                (b0 == 100 && (b1 and 0xC0) == 64) ||
                    b0 == 0 ||
                    (b0 == 255 && b1 == 255 && (bytes[2].toInt() and 0xFF) == 255 && (bytes[3].toInt() and 0xFF) == 255)
            }
            is Inet6Address -> {
                // IPv6 ULA fc00::/7 (isSiteLocalAddress only covers deprecated fec0::/10)
                (bytes[0].toInt() and 0xFE) == 0xFC
            }
            else -> true
        }
    }

    companion object {
        /**
         * The ones of cloudflare-dns.com itself come first: some routers use 1.1.1.1 for themselves,
         * they accept a connection there and then never answer.
         */
        private val ADDRESSES =
            listOf(
                "104.16.248.249",
                "104.16.249.249",
                "162.159.36.1",
                "162.159.46.1",
                "2606:4700::6810:f8f9",
                "2606:4700::6810:f9f9",
                "1.0.0.1",
                "1.1.1.1",
            )
    }
}
