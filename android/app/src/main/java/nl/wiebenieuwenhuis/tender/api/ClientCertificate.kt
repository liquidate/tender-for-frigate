package nl.wiebenieuwenhuis.tender.api

import android.security.KeyChain
import android.webkit.ClientCertRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import nl.wiebenieuwenhuis.tender.TenderApplication
import nl.wiebenieuwenhuis.tender.app.ServerConfig
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.Response
import java.net.Socket
import java.security.KeyStore
import java.security.Principal
import java.security.PrivateKey
import java.security.cert.X509Certificate
import java.util.concurrent.ConcurrentHashMap
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.TrustManagerFactory
import javax.net.ssl.X509ExtendedKeyManager
import javax.net.ssl.X509TrustManager
import kotlin.concurrent.thread

/**
 * A client certificate for a server behind a proxy that asks for one (mutual TLS, such as
 * Cloudflare's mTLS or nginx with `ssl_verify_client`). It lives in the Android key store
 * (installed in Settings, or from the system picker) and the server keeps only its alias. It is
 * offered to that server's hosts (its address and remote address) only when they ask for a
 * certificate; other servers never see it. As `ClientCertificate.swift`.
 */
object ClientCertificate {
    /** Host (lowercased) -> alias, for the saved servers. */
    private val byHost = ConcurrentHashMap<String, String>()
    /** The connect screen's certificate while it tests addresses, before anything is saved. */
    @Volatile private var draft: Pair<String, Set<String>>? = null
    private val material = ConcurrentHashMap<String, Pair<PrivateKey, Array<X509Certificate>>>()

    /** Call when the servers change. */
    fun update(servers: List<ServerConfig>) {
        val map = HashMap<String, String>()
        for (s in servers) {
            val alias = s.certAlias ?: continue
            for (raw in listOfNotNull(s.url, s.remoteUrl)) host(raw)?.let { map[it] = alias }
        }
        byHost.clear(); byHost.putAll(map)
    }

    /** The connect screen: use `alias` for these addresses until `null` is set. */
    fun setDraft(alias: String?, urls: List<HttpUrl>) {
        draft = alias?.let { it to urls.map { u -> u.host.lowercase() }.toSet() }
    }

    private fun host(raw: String): String? =
        ServerConfig.normalizedUrl(raw)?.toHttpUrlOrNull()?.host?.lowercase()

    fun alias(forHost: String?): String? {
        val host = forHost?.lowercase() ?: return null
        draft?.let { (alias, hosts) -> if (host in hosts) return alias }
        return byHost[host]
    }

    /** The key and its chain. Reads the key store, so never on the main thread. */
    fun material(alias: String): Pair<PrivateKey, Array<X509Certificate>>? {
        material[alias]?.let { return it }
        val ctx = TenderApplication.context
        val m = runCatching {
            val key = KeyChain.getPrivateKey(ctx, alias) ?: return null
            val chain = KeyChain.getCertificateChain(ctx, alias) ?: return null
            key to chain
        }.getOrNull() ?: return null
        material[alias] = m
        return m
    }

    /** The certificate's name (its common name), for the settings row. */
    fun name(alias: String): String {
        val subject = material(alias)?.second?.firstOrNull()?.subjectX500Principal?.name ?: return alias
        return Regex("CN=([^,]+)").find(subject)?.groupValues?.get(1) ?: alias
    }

    /**
     * A proxy turned the request away before it reached Frigate: Cloudflare's block page (403
     * from its servers), or nginx's "No required SSL certificate was sent" (400).
     */
    fun isRefusal(res: Response, body: ByteArray): Boolean {
        val server = res.header("Server")?.lowercase() ?: ""
        if (res.code == 403 && server.contains("cloudflare")) return true
        return res.code == 400 && body.take(2048).toByteArray().decodeToString().contains("SSL certificate")
    }

    /** Chooses the certificate by the host being connected to. */
    private val keyManager = object : X509ExtendedKeyManager() {
        private fun choose(host: String?, issuers: Array<out Principal>?): String? {
            alias(host)?.let { return it }
            // No host to go by: offer a saved certificate only to a server asking for its issuer.
            if (host != null || issuers.isNullOrEmpty()) return null
            val wanted = issuers.map { it.name }.toSet()
            return (byHost.values.toSet() + listOfNotNull(draft?.first)).firstOrNull { a ->
                material(a)?.second?.firstOrNull()?.issuerX500Principal?.name in wanted
            }
        }

        override fun chooseClientAlias(keyType: Array<out String>?, issuers: Array<out Principal>?, socket: Socket?): String? =
            choose((socket as? SSLSocket)?.handshakeSession?.peerHost, issuers)

        override fun chooseEngineClientAlias(keyType: Array<out String>?, issuers: Array<out Principal>?, engine: SSLEngine?): String? =
            choose(engine?.peerHost, issuers)

        override fun getPrivateKey(alias: String?): PrivateKey? = alias?.let { material(it)?.first }
        override fun getCertificateChain(alias: String?): Array<X509Certificate>? = alias?.let { material(it)?.second }
        override fun getClientAliases(keyType: String?, issuers: Array<out Principal>?): Array<String>? = null
        override fun getServerAliases(keyType: String?, issuers: Array<out Principal>?): Array<String>? = null
        override fun chooseServerAlias(keyType: String?, issuers: Array<out Principal>?, socket: Socket?): String? = null
    }

    /** The system's trust (and the app's network security config), unchanged. */
    val trustManager: X509TrustManager by lazy {
        val f = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm())
        f.init(null as KeyStore?)
        f.trustManagers.filterIsInstance<X509TrustManager>().first()
    }

    val socketFactory: SSLSocketFactory by lazy {
        SSLContext.getInstance("TLS").apply { init(arrayOf(keyManager), arrayOf(trustManager), null) }.socketFactory
    }

    /** Web views: the certificate when the host asks for one that a server has. */
    fun answer(request: ClientCertRequest) {
        val alias = alias(request.host) ?: return request.ignore()
        thread(name = "client-cert") {
            val m = material(alias)
            if (m != null) request.proceed(m.first, m.second) else request.ignore()
        }
    }
}

/** A web view client that presents the server's client certificate when asked. */
open class CertificateWebViewClient : WebViewClient() {
    override fun onReceivedClientCertRequest(view: WebView, request: ClientCertRequest) = ClientCertificate.answer(request)
}
