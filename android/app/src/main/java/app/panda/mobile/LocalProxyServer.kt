package app.panda.mobile

import app.panda.tv.net.TlsCompat
import app.panda.tv.net.PublicNetwork
import com.google.gson.Gson
import com.google.gson.JsonObject
import com.google.gson.JsonParser
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import org.brotli.dec.BrotliInputStream
import android.annotation.SuppressLint
import android.os.Build
import java.io.BufferedInputStream
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.FileNotFoundException
import java.io.IOException
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.SecureRandom
import java.util.LinkedHashMap
import java.util.Locale
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLContext

data class NativeAction(val name: String, val payload: JsonObject)

class LocalProxyServer(
    private val staticAssetProvider: (String) -> ByteArray?,
    private val storageRoot: File,
    private val appVersion: String,
    private val arch: String = "arm64",
    val sessionKey: String = generateSecret(),
    private val onNativeAction: ((NativeAction) -> Unit)? = null,
    private val updater: MobileUpdater? = null,
    private val onInstallApk: ((File) -> String)? = null,
    private val context: android.content.Context? = null,
    offlineRoot: File? = null,
    private val onOfflineActive: ((Int) -> Unit)? = null,
) {
    private val offline = offlineRoot?.let { root ->
        OfflineDownloads(root) { url ->
            isOwnMediaAddress(url) && (url.encodedPath == "/__panda/seg/$sessionKey" || url.encodedPath.startsWith("/__panda/playlist/$sessionKey/"))
        }
    }
    private val tvBox by lazy { context?.let { app.panda.tv.tvbox.TvBoxNativeHost(it, { port }, onCloudLogin = { scope, provider, specs ->
        onNativeAction?.invoke(NativeAction("cloud-login", gson.toJsonTree(mapOf("scope" to scope, "provider" to provider.id,
            "specs" to specs.map { mapOf("url" to it.url, "md5" to it.md5) })).asJsonObject))
    }) } }
    internal var casting: MobileCasting? = null
    private val gson = Gson()
    private val running = AtomicBoolean(false)
    private var serverSocket: ServerSocket? = null
    private var acceptThread: Thread? = null
    private val workers: ExecutorService = Executors.newCachedThreadPool { runnable ->
        Thread(runnable, "panda-local-proxy-worker").apply {
            isDaemon = true
            // Media seeks and source switches abort in-flight loopback requests. A failed socket
            // write must never reach Android's default uncaught handler, which kills the process.
            setUncaughtExceptionHandler { _, _ -> }
        }
    }

    private val playlistLock = Any()
    private val playlists = object : LinkedHashMap<String, String>(32, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, String>?): Boolean = size > 32
    }

    // Initialize on the first proxy worker, so reading the CA bundle stays off the UI thread.
    private val httpClient by lazy {
        val builder = OkHttpClient.Builder()
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(30, TimeUnit.SECONDS)
            .writeTimeout(15, TimeUnit.SECONDS)
            .followRedirects(true)
            .followSslRedirects(true)
        val assets = context?.assets
        if (assets != null && Build.VERSION.SDK_INT in Build.VERSION_CODES.N..Build.VERSION_CODES.N_MR1) {
            // Android 7 lacks roots used by some media CDNs. Use the same trust anchors as TV.
            runCatching {
                val trust = assets.open("cacerts.pem").use { TlsCompat.buildCompositeTrustManager(it).first }
                val tls = SSLContext.getInstance("TLS").apply { init(null, arrayOf(trust), null) }
                builder.sslSocketFactory(tls.socketFactory, trust)
            }
        }
        builder.build()
    }
    private val publicClient by lazy {
        httpClient.newBuilder()
            .dns(PublicNetwork.safeDns())
            .followRedirects(false)
            .build()
    }

    @Volatile
    var port: Int = 0
        private set

    val origin: String
        get() = "http://127.0.0.1:$port"

    internal fun saveCloudLogin(payload: JsonObject, credential: String) {
        val data = payload.deepCopy().apply { addProperty("credential", credential) }
        checkNotNull(tvBox) { "网盘服务不可用" }.request("cloud-save", app.panda.tv.model.Json.parseObject(gson.toJson(data)))
    }

    fun start(): Int {
        if (running.get() && port > 0) return port
        storageRoot.mkdirs()
        val socket = ServerSocket(0, 64, InetAddress.getByName("127.0.0.1"))
        serverSocket = socket
        port = socket.localPort
        running.set(true)
        acceptThread = Thread({
            while (running.get()) {
                try {
                    val client = socket.accept()
                    workers.execute {
                        try {
                            handleClient(client)
                        } catch (_: Throwable) {
                            // Client aborts (seek/source switch), timeouts and malformed requests are
                            // routine for a media proxy and must stay silent.
                        } finally {
                            try {
                                client.close()
                            } catch (_: Exception) {
                                // The peer already closed the socket.
                            }
                        }
                    }
                } catch (_: IOException) {
                    if (!running.get()) break
                } catch (_: Throwable) {
                    if (!running.get()) break
                }
            }
        }, "panda-local-proxy").apply {
            isDaemon = true
            start()
        }
        return port
    }

    fun stop() {
        casting?.close()
        tvBox?.close()
        offline?.close()
        running.set(false)
        try {
            serverSocket?.close()
        } catch (_: IOException) {
            // ignore
        }
        serverSocket = null
        port = 0
        updater?.shutdown()
        workers.shutdownNow()
    }

    private data class HttpReq(
        val method: String,
        val path: String,
        val query: Map<String, String>,
        val headers: Map<String, String>,
        val body: ByteArray,
    )
    private class HttpReadException(val status: Int) : Exception()

    private fun handleClient(socket: Socket) {
        socket.use { sock ->
            sock.soTimeout = 15_000
            val input = BufferedInputStream(sock.getInputStream())
            val output = sock.getOutputStream()
            val req = try {
                readHttpRequest(input)
            } catch (error: HttpReadException) {
                val message = if (error.status == 413) "Payload Too Large" else "Bad Request"
                writeResponse(output, error.status, mapOf("Content-Type" to "text/plain"), message.toByteArray())
                return
            } ?: run {
                writeResponse(output, 400, mapOf("Content-Type" to "text/plain"), "Bad Request".toByteArray())
                return
            }

            if (req.method == "OPTIONS") {
                writeResponse(output, 204, corsHeaders(), ByteArray(0))
                return
            }

            when {
                req.path == "/__panda/config.json" && req.method == "GET" -> handleConfig(output)
                req.path.startsWith("/__panda/spider/media/") && req.method == "GET" -> {
                    try {
                        val host = tvBox ?: error("TVBox 原生服务不可用")
                        val media = host.openMedia(req.path.removePrefix("/__panda/spider/media/"), req.headers["range"])
                        val headers = corsHeaders() + media.headers.filterKeys { !it.equals("Transfer-Encoding", true) && !it.equals("Content-Length", true) } +
                            ("Content-Type" to media.mime)
                        media.body.use { writeResponseHeaders(output, media.status, headers, -1); it.copyTo(output, 32 * 1024); output.flush() }
                    } catch (_: Exception) { writeResponse(output, 502, corsHeaders(), ByteArray(0)) }
                }
                req.path.startsWith("/__panda/spider/") && req.method == "POST" -> {
                    if (!isAuthorizedHeader(req)) { writeResponse(output, 401, corsHeaders(), ByteArray(0)); return }
                    try {
                        val host = tvBox ?: error("TVBox 原生服务不可用")
                        val value = host.request(req.path.removePrefix("/__panda/spider/"), app.panda.tv.model.Json.parseObject(String(req.body, StandardCharsets.UTF_8)))
                        writeJson(output, 200, gson.toJsonTree(value).asJsonObject)
                    } catch (error: Exception) {
                        writeJson(output, 502, JsonObject().apply { addProperty("error", error.message ?: "TVBox 爬虫运行失败") })
                    }
                }
                req.path == "/proxy" && req.method == "GET" -> {
                    try {
                        val result = tvBox?.proxy(req.query) ?: error("TVBox 代理未就绪")
                        val body = when (val value = result.getOrNull(2)) {
                            is java.io.InputStream -> value
                            is ByteArray -> java.io.ByteArrayInputStream(value)
                            else -> java.io.ByteArrayInputStream(value?.toString().orEmpty().toByteArray(StandardCharsets.UTF_8))
                        }
                        body.use { writeResponseHeaders(output, (result.getOrNull(0) as? Number)?.toInt() ?: 200,
                            corsHeaders() + ("Content-Type" to (result.getOrNull(1)?.toString() ?: "application/octet-stream")), -1); it.copyTo(output) }
                    } catch (_: Exception) { writeResponse(output, 502, corsHeaders(), ByteArray(0)) }
                }
                req.path == "/__panda/fetch" && req.method == "POST" -> {
                    if (!isAuthorizedHeader(req)) {
                        writeResponse(output, 401, mapOf("Content-Type" to "text/plain"), "Unauthorized".toByteArray())
                        return
                    }
                    handleProxyFetch(req, output)
                }
                req.path.startsWith("/__panda/img/") && req.method == "GET" -> {
                    val tokenPart = req.path.removePrefix("/__panda/img/")
                    if (tokenPart != sessionKey) {
                        writeResponse(output, 401, mapOf("Content-Type" to "text/plain"), "Unauthorized".toByteArray())
                        return
                    }
                    handleImageProxy(req, output)
                }
                req.path == "/__panda/playlist" && req.method == "POST" -> {
                    if (!isAuthorizedHeader(req)) {
                        writeResponse(output, 401, mapOf("Content-Type" to "text/plain"), "Unauthorized".toByteArray())
                        return
                    }
                    handleRegisterPlaylist(req, output)
                }
                req.path.startsWith("/__panda/playlist/") && req.method == "GET" -> handleGetPlaylist(req, output)
                req.path.startsWith("/__panda/seg/") && req.method == "GET" -> {
                    val tokenPart = req.path.removePrefix("/__panda/seg/")
                    if (tokenPart != sessionKey) {
                        writeResponse(output, 401, mapOf("Content-Type" to "text/plain"), "Unauthorized".toByteArray())
                        return
                    }
                    handleSegmentProxy(req, output)
                }
                req.path.startsWith("/__panda/storage/") -> {
                    if (!isAuthorizedHeader(req)) {
                        writeResponse(output, 401, mapOf("Content-Type" to "text/plain"), "Unauthorized".toByteArray())
                        return
                    }
                    handleStorage(req, output)
                }
                req.path.startsWith("/__panda/native/") && req.method == "POST" -> {
                    if (!isAuthorizedHeader(req)) {
                        writeResponse(output, 401, mapOf("Content-Type" to "text/plain"), "Unauthorized".toByteArray())
                        return
                    }
                    handleNativeAction(req, output)
                }
                req.path.startsWith("/__panda/cast/") && req.method == "POST" -> {
                    if (!isAuthorizedHeader(req)) {
                        writeResponse(output, 401, emptyMap(), ByteArray(0))
                        return
                    }
                    handleCasting(req, output)
                }
                req.path == "/__panda/update/download" && req.method == "POST" -> {
                    if (!isAuthorizedHeader(req)) {
                        writeResponse(output, 401, mapOf("Content-Type" to "text/plain"), "Unauthorized".toByteArray())
                        return
                    }
                    handleUpdateDownload(req, output)
                }
                req.path == "/__panda/update/status" && req.method == "GET" -> {
                    if (!isAuthorizedHeader(req)) {
                        writeResponse(output, 401, mapOf("Content-Type" to "text/plain"), "Unauthorized".toByteArray())
                        return
                    }
                    handleUpdateStatus(output)
                }
                req.path.startsWith("/__panda/offline/") -> handleOffline(req, output)
                req.path == "/__panda/update/install" && req.method == "POST" -> {
                    if (!isAuthorizedHeader(req)) {
                        writeResponse(output, 401, mapOf("Content-Type" to "text/plain"), "Unauthorized".toByteArray())
                        return
                    }
                    handleUpdateInstall(output)
                }
                req.method == "GET" || req.method == "HEAD" -> handleStatic(req, output)
                else -> writeResponse(output, 404, mapOf("Content-Type" to "text/plain"), "Not Found".toByteArray())
            }
        }
    }

    private fun readHttpRequest(input: BufferedInputStream, mediaOnly: Boolean = false): HttpReq? {
        val headerBuf = ByteArrayOutputStream()
        var matched = 0
        while (headerBuf.size() < MAX_HTTP_HEADER_BYTES) {
            val b = input.read()
            if (b == -1) return null
            headerBuf.write(b)
            matched = when {
                matched == 0 && b == '\r'.code -> 1
                matched == 1 && b == '\n'.code -> 2
                matched == 2 && b == '\r'.code -> 3
                matched == 3 && b == '\n'.code -> 4
                b == '\r'.code -> 1
                else -> 0
            }
            if (matched == 4) break
        }
        if (matched != 4) return null

        val headerStr = String(headerBuf.toByteArray(), StandardCharsets.UTF_8)
        val lines = headerStr.split("\r\n")
        val firstLine = lines.firstOrNull()?.split(" ") ?: return null
        if (firstLine.size < 2) return null

        val method = firstLine[0].uppercase(Locale.US)
        val target = firstLine[1]
        val headers = HashMap<String, String>()
        for (i in 1 until lines.size) {
            val line = lines[i]
            if (line.isEmpty()) break
            val colon = line.indexOf(':')
            if (colon <= 0) continue
            headers[line.substring(0, colon).trim().lowercase(Locale.US)] = line.substring(colon + 1).trim()
        }

        val declaredLength = headers["content-length"]?.let { raw ->
            if (raw.isEmpty() || raw.any { it !in '0'..'9' }) throw HttpReadException(400)
            raw.toLongOrNull() ?: Long.MAX_VALUE
        } ?: 0L
        if (mediaOnly && (declaredLength != 0L || (method != "GET" && method != "HEAD"))) return null
        if (declaredLength > MAX_HTTP_BODY_BYTES) throw HttpReadException(413)
        val contentLength = declaredLength.toInt()
        val body = ByteArray(contentLength)
        var readTotal = 0
        try {
            while (readTotal < contentLength) {
                val n = input.read(body, readTotal, contentLength - readTotal)
                if (n <= 0) throw HttpReadException(400)
                readTotal += n
            }
        } catch (_: IOException) {
            throw HttpReadException(400)
        }

        val qIdx = target.indexOf('?')
        val path = if (qIdx >= 0) target.substring(0, qIdx) else target
        val query = HashMap<String, String>()
        if (qIdx >= 0 && qIdx + 1 < target.length) {
            for (pair in target.substring(qIdx + 1).split('&')) {
                if (pair.isEmpty()) continue
                val eq = pair.indexOf('=')
                if (eq >= 0) {
                    val k = urlDecode(pair.substring(0, eq))
                    val v = urlDecode(pair.substring(eq + 1))
                    query[k] = v
                } else {
                    query[urlDecode(pair)] = ""
                }
            }
        }

        return HttpReq(method, path, query, headers, body)
    }

    private fun isAuthorizedHeader(req: HttpReq): Boolean = req.headers["x-panda-token"] == sessionKey

    private fun handleConfig(output: OutputStream) {
        val obj = JsonObject().apply {
            addProperty("token", sessionKey)
            addProperty("platform", "android")
            addProperty("version", appVersion)
            addProperty("arch", arch)
            addProperty("origin", origin)
        }
        writeResponse(
            output,
            200,
            mapOf("Content-Type" to "application/json; charset=utf-8", "Cache-Control" to "no-store"),
            gson.toJson(obj).toByteArray(StandardCharsets.UTF_8),
        )
    }

    private fun handleProxyFetch(req: HttpReq, output: OutputStream) {
        val json = try {
            JsonParser.parseString(String(req.body, StandardCharsets.UTF_8)).asJsonObject
        } catch (_: Exception) {
            writeResponse(output, 400, mapOf("Content-Type" to "text/plain"), "Invalid JSON".toByteArray())
            return
        }

        val url = json.get("url")?.asString ?: ""
        if (!isHttpUrl(url)) {
            writeResponse(output, 400, mapOf("Content-Type" to "text/plain"), "Invalid URL".toByteArray())
            return
        }
        val method = (json.get("method")?.asString ?: "GET").uppercase(Locale.US)
        val timeoutMs = json.get("timeoutMs")?.asLong?.coerceIn(1000L, 45_000L) ?: 8500L
        val followRedirects = if (json.has("followRedirects")) json.get("followRedirects").asBoolean else true
        val publicOnly = json.get("publicOnly")?.asBoolean == true
        val decompress = json.get("decompress")?.asString ?: "auto"
        val bodyStr = if (json.has("body") && !json.get("body").isJsonNull) json.get("body").asString else null

        val reqBuilder = Request.Builder().url(url)
        if (publicOnly && method != "GET" && method != "POST") {
            writeResponse(output, 400, emptyMap(), ByteArray(0))
            return
        }
        if (publicOnly && method == "POST" && bodyStr != null && bodyStr.toByteArray(StandardCharsets.UTF_8).size > MAX_ROUTE_BYTES) {
            writeResponse(output, 400, emptyMap(), ByteArray(0))
            return
        }
        val customHeaders = json.getAsJsonObject("headers")
        var contentType: String? = null
        if (customHeaders != null) {
            for (entry in customHeaders.entrySet()) {
                val k = entry.key
                if (publicOnly && !isPlaybackHeader(k, entry.value.takeIf { it.isJsonPrimitive && it.asJsonPrimitive.isString }?.asString.orEmpty())) continue
                val v = entry.value.asString
                if (k.equals("content-type", ignoreCase = true)) contentType = v
                reqBuilder.header(k, v)
            }
        }
        if (publicOnly && customHeaders?.entrySet()?.none { it.key.equals("sec-fetch-mode", ignoreCase = true) } != false) {
            reqBuilder.header("Sec-Fetch-Mode", "cors")
        }
        if (method == "POST") {
            val mediaType = (contentType ?: "application/json; charset=utf-8").toMediaTypeOrNull()
            reqBuilder.post((bodyStr ?: "").toRequestBody(mediaType))
        } else {
            reqBuilder.get()
        }

        val client = httpClient.newBuilder()
            .connectTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .readTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .followRedirects(followRedirects)
            .followSslRedirects(followRedirects)
            .build()

        try {
            val request = reqBuilder.build()
            val response = if (publicOnly) openPublic(request, timeoutMs, followRedirects) else client.newCall(request).execute()
            response.use { resp ->
                val lowerHeaders = LinkedHashMap<String, String>()
                val setCookies = resp.headers("Set-Cookie")
                for (name in resp.headers.names()) {
                    val lower = name.lowercase(Locale.US)
                    if (lower == "set-cookie") continue
                    lowerHeaders[lower] = resp.header(name) ?: ""
                }
                if (setCookies.isNotEmpty()) {
                    lowerHeaders["set-cookie"] = setCookies.joinToString("; ")
                }

                var bytes = if (publicOnly) {
                    resp.body?.source()?.let { source ->
                        if (source.request(MAX_ROUTE_BYTES + 1L)) throw IOException("Upstream response too large")
                        source.readByteArray()
                    } ?: ByteArray(0)
                } else resp.body?.bytes() ?: ByteArray(0)
                if (!publicOnly && decompress == "br" && bytes.isNotEmpty()) {
                    val decoded = decompressBrotli(bytes)
                    if (decoded != null && decoded.isNotEmpty()) {
                        bytes = decoded
                    }
                }

                writeResponse(
                    output,
                    200,
                    mapOf(
                        "Content-Type" to "application/octet-stream",
                        "X-Upstream-Status" to resp.code.toString(),
                        "X-Upstream-Url" to resp.request.url.toString(),
                        "X-Upstream-Headers" to gson.toJson(lowerHeaders),
                        "Cache-Control" to "no-store",
                    ),
                    bytes,
                )
            }
        } catch (e: Exception) {
            val msg = (e.message ?: "Network request failed").toByteArray(StandardCharsets.UTF_8)
            writeResponse(
                output,
                200,
                mapOf(
                    "Content-Type" to "text/plain; charset=utf-8",
                    "X-Upstream-Status" to "0",
                    "X-Upstream-Url" to url,
                    "Cache-Control" to "no-store",
                ),
                msg,
            )
        }
    }

    private fun handleImageProxy(req: HttpReq, output: OutputStream) {
        val rawUrl = req.query["u"]?.let { decodeBase64Url(it) } ?: ""
        if (!isHttpUrl(rawUrl)) {
            writeResponse(output, 400, mapOf("Content-Type" to "text/plain"), "Invalid image URL".toByteArray())
            return
        }
        val upstream = Request.Builder()
            .url(rawUrl)
            .header("Referer", "https://movie.douban.com/")
            .header(
                "User-Agent",
                "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36",
            )
            .header("Accept", "image/webp,image/apng,image/*,*/*;q=0.8")
            .build()

        try {
            httpClient.newCall(upstream).execute().use { resp ->
                val data = resp.body?.bytes() ?: ByteArray(0)
                val headers = LinkedHashMap<String, String>(corsHeaders()).apply {
                    put("Content-Type", resp.header("Content-Type") ?: "image/jpeg")
                    put("Cache-Control", "public, max-age=86400")
                }
                writeResponse(output, resp.code, headers, data)
            }
        } catch (_: Exception) {
            writeResponse(output, 502, corsHeaders(), "Bad Gateway".toByteArray())
        }
    }

    private fun handleRegisterPlaylist(req: HttpReq, output: OutputStream) {
        val text = String(req.body, StandardCharsets.UTF_8)
        if (text.isEmpty()) {
            writeResponse(output, 400, mapOf("Content-Type" to "text/plain"), "Empty playlist".toByteArray())
            return
        }
        val id = UUID.randomUUID().toString().lowercase(Locale.US)
        synchronized(playlistLock) {
            playlists[id] = text
        }
        writeResponse(
            output,
            200,
            mapOf("Content-Type" to "application/json; charset=utf-8", "Cache-Control" to "no-store"),
            "{\"id\":\"$id\"}".toByteArray(StandardCharsets.UTF_8),
        )
    }

    private fun handleGetPlaylist(req: HttpReq, output: OutputStream) {
        val tail = req.path.removePrefix("/__panda/playlist/")
        val slash = tail.indexOf('/')
        if (slash <= 0 || tail.substring(0, slash) != sessionKey) {
            writeResponse(output, 401, mapOf("Content-Type" to "text/plain"), "Unauthorized".toByteArray())
            return
        }
        val id = tail.substring(slash + 1).removeSuffix(".m3u8")
        val text = synchronized(playlistLock) { playlists[id] }
        if (text == null) {
            writeResponse(output, 404, mapOf("Content-Type" to "text/plain"), "Not Found".toByteArray())
            return
        }
        val headers = LinkedHashMap<String, String>(corsHeaders()).apply {
            put("Content-Type", "application/vnd.apple.mpegurl; charset=utf-8")
            put("Cache-Control", "no-store")
        }
        writeResponse(output, 200, headers, text.toByteArray(StandardCharsets.UTF_8))
    }

    private fun handleCasting(req: HttpReq, output: OutputStream) {
        val controller = casting
        if (controller == null || req.body.size > 16_384) {
            writeResponse(output, 400, emptyMap(), ByteArray(0))
            return
        }
        try {
            val action = req.path.removePrefix("/__panda/cast/")
            val payload = JsonParser.parseString(req.body.toString(Charsets.UTF_8)).asJsonObject
            writeJson(output, 200, controller.handle(action, payload))
        } catch (_: Exception) {
            writeResponse(output, 502, emptyMap(), ByteArray(0))
        }
    }

    internal fun prepareCast(device: DlnaDevice, url: String, format: String): PreparedCast {
        val source = url.toHttpUrlOrNull()?.takeIf { isOwnMediaAddress(it) } ?: throw IOException("Invalid cast media")
        val media = synchronized(playlistLock) {
            when (format) {
                "hls" -> CastMedia(source, "application/vnd.apple.mpegurl",
                    castPlaylist(source) ?: throw IOException("Playlist expired"), ::castPlaylist, ::castSegment)
                "mp4" -> {
                    if (castSegment(source.toString()) == null) throw IOException("Unsupported cast media")
                    CastMedia(source, "video/mp4", null, ::castPlaylist, ::castSegment)
                }
                else -> throw IOException("Unsupported cast media")
            }
        }
        if (media.videoPaths.isEmpty()) throw IOException("Empty cast media")
        val fetched = CountDownLatch(1)
        val relay = CastRelay(device.link.address, device.peer) { socket -> serveCastMedia(socket, media, fetched) }
        return PreparedCast(relay.origin + media.path, media.mime, fetched, relay)
    }

    private fun isOwnMediaAddress(url: HttpUrl): Boolean = url.scheme == "http" && url.host == "127.0.0.1" && url.port == port &&
        url.username.isEmpty() && url.password.isEmpty() && url.fragment == null

    private fun castPlaylist(url: HttpUrl): String? {
        val prefix = "/__panda/playlist/$sessionKey/"
        if (!isOwnMediaAddress(url) || url.query != null || !url.encodedPath.startsWith(prefix) || !url.encodedPath.endsWith(".m3u8")) return null
        val id = url.encodedPath.removePrefix(prefix).removeSuffix(".m3u8")
        return playlists[id]
    }

    private fun castSegment(reference: String): HttpUrl? = reference.toHttpUrlOrNull()?.takeIf { url ->
        isOwnMediaAddress(url) && url.encodedPath == "/__panda/seg/$sessionKey" &&
            url.queryParameter("u")?.let(::decodeBase64Url)?.let(::isHttpUrl) == true
    }

    private fun serveCastMedia(socket: Socket, media: CastMedia, fetched: CountDownLatch) {
        socket.soTimeout = 4_000
        val req = try {
            readHttpRequest(BufferedInputStream(socket.getInputStream()), mediaOnly = true)
        } catch (_: HttpReadException) {
            return
        } ?: return
        val output = socket.getOutputStream()
        val playlist = media.playlists[req.path]
        val resource = media.resources[req.path]
        when {
            req.query.isNotEmpty() -> writeResponse(output, 404, emptyMap(), ByteArray(0))
            playlist != null -> {
                val headers = mapOf("Content-Type" to media.mime, "Cache-Control" to "no-store")
                if (req.method == "HEAD") writeResponseHeaders(output, 200, headers, playlist.size.toLong())
                else writeResponse(output, 200, headers, playlist)
            }
            resource != null -> {
                val query = resource.queryParameterNames.associateWith { resource.queryParameter(it).orEmpty() }
                handleSegmentProxy(req.copy(query = query), output, onMedia = {
                    if (req.path in media.videoPaths) fetched.countDown()
                }, castMime = if (media.playlists.isEmpty()) media.mime else null)
            }
            else -> writeResponse(output, 404, emptyMap(), ByteArray(0))
        }
    }

    private fun handleSegmentProxy(req: HttpReq, output: OutputStream, onMedia: (() -> Unit)? = null, castMime: String? = null) {
        val rawUrl = req.query["u"]?.let { decodeBase64Url(it) } ?: ""
        val publicOnly = req.query["public"] == "1"
        if (!isHttpUrl(rawUrl)) {
            writeResponse(output, 400, mapOf("Content-Type" to "text/plain"), "Invalid segment URL".toByteArray())
            return
        }
        val reqBuilder = Request.Builder()
            .url(rawUrl)
            .header(
                "User-Agent",
                "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36",
            )
        req.query["r"]?.let { decodeBase64Url(it) }?.takeIf { it.isNotEmpty() }?.let { ref ->
            reqBuilder.header("Referer", ref)
        }
        if (publicOnly) {
            req.query["a"]?.let { decodeBase64Url(it) }?.takeIf { it.length in 1..1024 && it.all { char -> char in ' '..'~' } }
                ?.let { reqBuilder.header("User-Agent", it) }
            req.query["accept"]?.let { decodeBase64Url(it) }?.takeIf { it.length in 1..1024 && it.all { char -> char in ' '..'~' } }
                ?.let { reqBuilder.header("Accept", it) }
        }
        val customHeaders = req.query["h"]?.let(::decodeBase64Url)?.let { encoded ->
            runCatching { JsonParser.parseString(encoded).asJsonObject }.getOrNull()
        }
        customHeaders?.entrySet()?.take(64)?.forEach { (key, value) ->
            val text = value.takeIf { it.isJsonPrimitive && it.asJsonPrimitive.isString }?.asString.orEmpty()
            if (isPlaybackHeader(key, text)) reqBuilder.header(key, text)
        }
        req.headers["range"]?.let { range ->
            reqBuilder.header("Range", range)
        }
        if (req.method == "HEAD") reqBuilder.head()

        try {
            val request = reqBuilder.build()
            val response = if (publicOnly) openPublic(request) else httpClient.newCall(request).execute()
            response.use { resp ->
                if (publicOnly && (resp.code in 300..399 || resp.header("Content-Type").orEmpty().contains("mpegurl", ignoreCase = true))) {
                    throw IOException("Invalid media response")
                }
                val body = resp.body
                val contentLength = resp.header("Content-Length")?.toLongOrNull() ?: body?.contentLength() ?: -1L
                val range = if (resp.code == 200 && resp.header("Content-Encoding") == null) {
                    boundedRange(req.headers["range"], contentLength)
                } else null
                val status = if (range != null) 206 else resp.code
                val length = range?.let { it.last - it.first + 1 } ?: contentLength
                val headers = LinkedHashMap<String, String>(corsHeaders()).apply {
                    put("Content-Type", castMime ?: resp.header("Content-Type") ?: "video/mp2t")
                    put("Accept-Ranges", "bytes")
                    resp.header("Content-Range")?.let { put("Content-Range", it) }
                    if (range != null) put("Content-Range", "bytes ${range.first}-${range.last}/${if (contentLength >= 0L) contentLength.toString() else "*"}")
                    put("Cache-Control", "no-store")
                }
                if (req.method == "HEAD") {
                    writeResponseHeaders(output, status, headers, length)
                } else if (body != null && (length >= 0L || publicOnly || onMedia != null)) {
                    if (resp.isSuccessful) onMedia?.invoke()
                    writeStreamingResponse(output, status, headers, length, body.byteStream(), range?.first ?: 0L)
                } else {
                    writeResponse(output, resp.code, headers, body?.bytes() ?: ByteArray(0))
                }
            }
        } catch (_: Exception) {
            writeResponse(output, 502, corsHeaders(), "Upstream segment error".toByteArray())
        }
    }

    private fun openPublic(initial: Request, timeoutMs: Long? = null, followRedirects: Boolean = true): Response {
        val deadline = timeoutMs?.let { System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(it) }
        var request = initial
        repeat(6) {
            if (!isPublicRouteUrl(request.url)) throw IOException("Non-public upstream URL")
            val client = if (deadline == null) publicClient else {
                val remaining = deadline - System.nanoTime()
                if (remaining <= 0) throw IOException("Upstream request timed out")
                publicClient.newBuilder().callTimeout(maxOf(1L, TimeUnit.NANOSECONDS.toMillis(remaining)), TimeUnit.MILLISECONDS).build()
            }
            val response = client.newCall(request).execute()
            val location = response.header("Location")
            if (!followRedirects || response.code !in REDIRECTS || location == null) return response
            response.close()
            val next = request.url.resolve(location) ?: throw IOException("Invalid upstream redirect")
            val nextBuilder = request.newBuilder().url(next)
            if (next.scheme != request.url.scheme || next.host != request.url.host || next.port != request.url.port) {
                nextBuilder.removeHeader("Cookie").removeHeader("Authorization")
            }
            if (response.code == 303 || (response.code in setOf(301, 302) && request.method == "POST")) {
                nextBuilder.get()
            }
            request = nextBuilder.build()
        }
        throw IOException("Too many upstream redirects")
    }

    private fun handleStorage(req: HttpReq, output: OutputStream) {
        val key = urlDecode(req.path.removePrefix("/__panda/storage/"))
        if (!isValidStorageKey(key)) {
            writeResponse(output, 400, mapOf("Content-Type" to "text/plain"), "Invalid key".toByteArray())
            return
        }
        val target = File(storageRoot, "$key.json")
        when (req.method) {
            "GET" -> {
                try {
                    val contents = target.readBytes()
                    writeResponse(output, 200, mapOf("Content-Type" to "application/json; charset=utf-8", "Cache-Control" to "no-store"), contents)
                } catch (error: IOException) {
                    val missing = error is FileNotFoundException && !target.exists() && storageRoot.isDirectory &&
                        storageRoot.list()?.contains(target.name) == false
                    writeResponse(output, if (missing) 404 else 500, mapOf("Content-Type" to "text/plain"), ByteArray(0))
                }
            }
            "PUT" -> {
                try {
                    storageRoot.mkdirs()
                    val tmp = File.createTempFile("panda-", ".tmp", storageRoot)
                    try {
                        FileOutputStream(tmp).use {
                            it.write(req.body)
                            it.fd.sync()
                        }
                        replaceStorageFile(tmp, target)
                    } finally {
                        tmp.delete()
                    }
                    writeResponse(output, 204, emptyMap(), ByteArray(0))
                } catch (e: Exception) {
                    writeResponse(output, 500, mapOf("Content-Type" to "text/plain"), "Write failed".toByteArray())
                }
            }
            else -> writeResponse(output, 405, mapOf("Content-Type" to "text/plain"), "Method Not Allowed".toByteArray())
        }
    }

    @SuppressLint("NewApi") // SDK 0 is used by the local JVM test stubs.
    private fun replaceStorageFile(source: File, target: File) {
        if (Build.VERSION.SDK_INT == 0 || Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Files.move(source.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE)
        } else if (!source.renameTo(target)) {
            throw IOException("Cannot replace storage file")
        }
    }

    private fun handleNativeAction(req: HttpReq, output: OutputStream) {
        val name = req.path.removePrefix("/__panda/native/")
        val payload = try {
            JsonParser.parseString(String(req.body, StandardCharsets.UTF_8)).asJsonObject
        } catch (_: Exception) {
            JsonObject()
        }
        onNativeAction?.invoke(NativeAction(name, payload))
        writeResponse(output, 204, emptyMap(), ByteArray(0))
    }

    private fun handleUpdateDownload(req: HttpReq, output: OutputStream) {
        val currentUpdater = updater
        if (currentUpdater == null) {
            writeJson(output, 501, JsonObject().apply { addProperty("status", "unsupported") })
            return
        }
        val json = try {
            JsonParser.parseString(String(req.body, StandardCharsets.UTF_8)).asJsonObject
        } catch (_: Exception) {
            writeJson(output, 400, JsonObject().apply { addProperty("status", "error"); addProperty("error", "Invalid JSON") })
            return
        }
        val asset = UpdateAsset(
            name = json.get("name")?.asString ?: "",
            url = json.get("url")?.asString ?: "",
            size = json.get("size")?.asLong ?: 0L,
            sha256 = (json.get("sha256")?.asString ?: "").lowercase(Locale.US),
        )
        if (!MobileUpdater.validateAsset(asset)) {
            writeJson(output, 400, JsonObject().apply { addProperty("status", "error"); addProperty("error", "Invalid asset") })
            return
        }
        val snapshot = currentUpdater.startDownload(asset)
        writeJson(output, 200, snapshotToJson(snapshot))
    }

    private fun handleUpdateStatus(output: OutputStream) {
        val currentUpdater = updater
        if (currentUpdater == null) {
            writeJson(output, 501, JsonObject().apply { addProperty("status", "unsupported") })
            return
        }
        writeJson(output, 200, snapshotToJson(currentUpdater.status()))
    }

    private fun handleUpdateInstall(output: OutputStream) {
        val currentUpdater = updater
        val installer = onInstallApk
        if (currentUpdater == null || installer == null) {
            writeJson(output, 501, JsonObject().apply { addProperty("status", "unsupported") })
            return
        }
        val apkFile = currentUpdater.verifiedReadyFile()
        if (apkFile == null) {
            writeJson(output, 409, JsonObject().apply { addProperty("status", "not-ready") })
            return
        }
        val result = installer.invoke(apkFile)
        val statusCode = if (result == "launched" || result == "permission") 200 else 500
        writeJson(output, statusCode, JsonObject().apply { addProperty("status", result) })
    }

    private fun snapshotToJson(snapshot: UpdateStateSnapshot): JsonObject = JsonObject().apply {
        addProperty("status", snapshot.status)
        snapshot.name?.let { addProperty("name", it) }
        addProperty("transferred", snapshot.transferred)
        addProperty("total", snapshot.total)
        snapshot.error?.let { addProperty("error", it) }
    }

    private fun handleOffline(req: HttpReq, output: OutputStream) {
        val downloads = offline
        if (downloads == null) {
            writeResponse(output, 404, corsHeaders(), ByteArray(0))
            return
        }
        val action = req.path.removePrefix("/__panda/offline/")
        if (action.startsWith("$sessionKey/") && (req.method == "GET" || req.method == "HEAD")) {
            serveOfflineFile(req, output, downloads, downloads.file(action.removePrefix("$sessionKey/")))
            return
        }
        if (!isAuthorizedHeader(req)) {
            writeResponse(output, 401, corsHeaders(), ByteArray(0))
            return
        }
        try {
            val body = if (req.method == "POST") JsonParser.parseString(String(req.body, StandardCharsets.UTF_8)).asJsonObject else JsonObject()
            when {
                action == "status" && req.method == "GET" -> {
                    writeJson(output, 200, downloads.status(networkKind()))
                    return
                }
                req.method != "POST" -> {
                    writeResponse(output, 405, corsHeaders(), ByteArray(0))
                    return
                }
                action == "start" -> downloads.start(body.get("id").asString, body.get("url").asString, body.get("format").asString)
                action == "stop" -> downloads.stop(body.get("id").asString)
                action == "remove" -> downloads.remove(body.getAsJsonArray("ids").take(500).map { it.asString })
                action == "keepalive" -> onOfflineActive?.invoke(body.get("active").asInt.coerceAtLeast(0))
                else -> {
                    writeResponse(output, 404, corsHeaders(), ByteArray(0))
                    return
                }
            }
            writeResponse(output, 204, corsHeaders(), ByteArray(0))
        } catch (_: Exception) {
            writeResponse(output, 400, corsHeaders(), ByteArray(0))
        }
    }

    private fun serveOfflineFile(req: HttpReq, output: OutputStream, downloads: OfflineDownloads, file: File?) {
        if (file == null) {
            writeResponse(output, 404, corsHeaders(), ByteArray(0))
            return
        }
        val available = file.length()
        val total = downloads.servedTotal(file)
        val range = OfflineDownloads.byteRange(req.headers["range"], total)
        val headers = LinkedHashMap<String, String>(corsHeaders()).apply {
            put("Content-Type", OfflineDownloads.contentType(if (file.name.endsWith(".part")) "media.mp4" else file.name))
            put("Accept-Ranges", "bytes")
            put("Cache-Control", "no-store")
        }
        if (range != null && range.isEmpty()) {
            headers["Content-Range"] = "bytes */$total"
            writeResponse(output, 416, headers, ByteArray(0))
            return
        }
        val start = range?.first ?: 0L
        var end = range?.last ?: (total - 1)
        if (end >= available) {
            if (!downloads.awaitBytes(file, end + 1, 8_000)) {
                if (available <= start) {
                    headers["Content-Range"] = "bytes */$total"
                    writeResponse(output, 416, headers, ByteArray(0))
                    return
                }
                end = available - 1
            }
        }
        val length = end - start + 1
        if (range != null) headers["Content-Range"] = "bytes $start-$end/$total"
        val status = if (range != null) 206 else 200
        try {
            writeResponseHeaders(output, status, headers, length)
            if (req.method != "HEAD") {
                java.io.RandomAccessFile(file, "r").use { raf ->
                    raf.seek(start)
                    val buffer = ByteArray(64 * 1024)
                    var remaining = length
                    while (remaining > 0L) {
                        val n = raf.read(buffer, 0, minOf(remaining, buffer.size.toLong()).toInt())
                        if (n <= 0) break
                        output.write(buffer, 0, n)
                        remaining -= n
                    }
                }
            }
            output.flush()
        } catch (_: Exception) {
            // The player sought or closed the copy.
        }
    }

    @SuppressLint("MissingPermission")
    private fun networkKind(): String {
        val manager = context?.getSystemService(android.net.ConnectivityManager::class.java) ?: return "unknown"
        return try {
            val network = manager.activeNetwork ?: return "none"
            val caps = manager.getNetworkCapabilities(network) ?: return "none"
            when {
                !caps.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_INTERNET) -> "none"
                caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) ||
                    caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_ETHERNET) -> "wifi"
                caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_CELLULAR) || manager.isActiveNetworkMetered -> "cellular"
                else -> "wifi"
            }
        } catch (_: Exception) {
            "unknown"
        }
    }

    private fun writeJson(output: OutputStream, status: Int, obj: JsonObject) {
        writeResponse(
            output,
            status,
            mapOf("Content-Type" to "application/json; charset=utf-8", "Cache-Control" to "no-store"),
            gson.toJson(obj).toByteArray(StandardCharsets.UTF_8),
        )
    }

    private fun handleStatic(req: HttpReq, output: OutputStream) {
        val rawPath = urlDecode(if (req.path == "/" || req.path.isEmpty()) "/index.html" else req.path)
        if (rawPath.contains("..") || rawPath.contains('\\')) {
            writeResponse(output, 403, mapOf("Content-Type" to "text/plain"), "Forbidden".toByteArray())
            return
        }
        val clean = rawPath.removePrefix("/")
        val bytes = staticAssetProvider(clean)
        if (bytes == null) {
            writeResponse(output, 404, mapOf("Content-Type" to "text/plain"), "Not Found".toByteArray())
            return
        }
        val ext = clean.substringAfterLast('.', "").lowercase(Locale.US)
        val cache = if (clean.startsWith("assets/")) "public, max-age=31536000, immutable" else "no-cache"
        writeResponse(
            output,
            200,
            mapOf("Content-Type" to mimeType(ext), "Cache-Control" to cache),
            if (req.method == "HEAD") ByteArray(0) else bytes,
        )
    }

    private fun corsHeaders(): Map<String, String> = mapOf(
        "Access-Control-Allow-Origin" to "*",
        "Access-Control-Allow-Methods" to "GET, POST, PUT, OPTIONS",
        "Access-Control-Allow-Headers" to "Content-Type, X-Panda-Token, Range",
    )

    private fun writeResponse(output: OutputStream, status: Int, headers: Map<String, String>, body: ByteArray) {
        try {
            writeResponseHeaders(output, status, headers, body.size.toLong())
            if (body.isNotEmpty()) output.write(body)
            output.flush()
        } catch (_: Exception) {
            // The requesting page navigated, sought, or switched sources and closed its socket.
        }
    }

    private fun writeResponseHeaders(output: OutputStream, status: Int, headers: Map<String, String>, length: Long) {
        val sb = StringBuilder()
        sb.append("HTTP/1.1 ").append(status).append(' ').append(reasonPhrase(status)).append("\r\n")
        for ((k, v) in headers) {
            sb.append(k).append(": ").append(v.replace("\r", "").replace("\n", "")).append("\r\n")
        }
        if (length >= 0) sb.append("Content-Length: ").append(length).append("\r\n")
        sb.append("Connection: close\r\n\r\n")
        output.write(sb.toString().toByteArray(StandardCharsets.UTF_8))
    }

    private fun writeStreamingResponse(
        output: OutputStream,
        status: Int,
        headers: Map<String, String>,
        contentLength: Long,
        stream: java.io.InputStream,
        skip: Long,
    ) {
        try {
            writeResponseHeaders(output, status, headers, contentLength)
            val buffer = ByteArray(16_384)
            var offset = skip
            while (offset > 0L) {
                val n = stream.read(buffer, 0, minOf(offset, buffer.size.toLong()).toInt())
                if (n <= 0) return
                offset -= n
            }
            var remaining = contentLength
            while (remaining != 0L) {
                val count = if (remaining < 0L) buffer.size else minOf(remaining, buffer.size.toLong()).toInt()
                val n = stream.read(buffer, 0, count)
                if (n <= 0) break
                output.write(buffer, 0, n)
                if (remaining > 0L) remaining -= n
            }
            output.flush()
        } catch (_: Exception) {
            // Aborted by the player after a seek or source switch; drop the rest of this transfer.
        }
    }

    companion object {
        private val CLOSED_RANGE = Regex("bytes=(\\d+)-(\\d+)")

        private fun boundedRange(header: String?, total: Long): LongRange? {
            val match = CLOSED_RANGE.matchEntire(header ?: return null) ?: return null
            val start = match.groupValues[1].toLongOrNull() ?: return null
            val end = match.groupValues[2].toLongOrNull() ?: return null
            return (start..end).takeIf { end >= start && end - start < Long.MAX_VALUE && (total < 0L || end < total) }
        }

        private val KEY_REGEX = Regex("^[A-Za-z0-9._-]{1,64}$")
        private val LOCAL_SUFFIX = Regex("(?:^|\\.)(localhost|local|internal|home|lan|test|invalid|onion)$")
        private val PLAYBACK_HEADER_NAME = Regex("[!#$%&'*+.^_`|~a-z0-9-]+")
        private val BLOCKED_PLAYBACK_HEADER = Regex("^(host$|connection$|content-length$|transfer-encoding$|proxy-|x-panda-|x-forwarded-|x-real-ip$|forwarded$|keep-alive$|te$|trailer$|upgrade$)")
        private fun isPlaybackHeader(key: String, value: String): Boolean {
            val name = key.lowercase(Locale.US)
            val limit = if (name == "cookie" || name == "authorization") 16_384 else 1024
            return PLAYBACK_HEADER_NAME.matches(name) && !BLOCKED_PLAYBACK_HEADER.containsMatchIn(name) &&
                value.length in 1..limit && value.all { it in ' '..'~' }
        }
        private val REDIRECTS = setOf(301, 302, 303, 307, 308)
        private const val MAX_ROUTE_BYTES = 2 * 1024 * 1024
        private const val MAX_HTTP_HEADER_BYTES = 65_536
        private const val MAX_HTTP_BODY_BYTES = 8L * 1024 * 1024

        internal fun isIpLiteral(raw: String): Boolean {
            val host = raw.trimEnd('.').trimStart('[').trimEnd(']')
            return ':' in host || (host.isNotEmpty() && host.all { it.isDigit() || it == '.' })
        }

        internal fun isPublicRouteUrl(url: HttpUrl): Boolean {
            val host = url.host.trimEnd('.')
            if (url.username.isNotEmpty() || url.password.isNotEmpty() || url.toString().length > 4096 ||
                LOCAL_SUFFIX.containsMatchIn(host) || ('.' !in host && ':' !in host)) return false
            if (isIpLiteral(host)) {
                return isPublicAddress(InetAddress.getByName(host), allowFakeIp = false)
            }
            return true
        }

        internal fun isPublicAddress(address: InetAddress, allowFakeIp: Boolean = false): Boolean {
            return PublicNetwork.isPublicAddress(address.hostAddress.orEmpty(), allowFakeIp)
        }

        fun generateSecret(): String {
            val bytes = ByteArray(24)
            SecureRandom().nextBytes(bytes)
            val sb = StringBuilder(48)
            for (b in bytes) sb.append(String.format(Locale.US, "%02x", b))
            return sb.toString()
        }

        fun isValidStorageKey(key: String): Boolean = KEY_REGEX.matches(key) && key != "." && !key.contains("..")

        fun isHttpUrl(url: String): Boolean {
            val lower = url.lowercase(Locale.US)
            return lower.startsWith("http://") || lower.startsWith("https://")
        }

        fun decompressBrotli(input: ByteArray): ByteArray? = try {
            BrotliInputStream(ByteArrayInputStream(input)).use { brotli ->
                val out = ByteArrayOutputStream()
                val buf = ByteArray(16_384)
                while (true) {
                    val n = brotli.read(buf)
                    if (n <= 0) break
                    out.write(buf, 0, n)
                }
                out.toByteArray()
            }
        } catch (_: Exception) {
            null
        }

        fun decodeBase64Url(input: String): String? {
            if (input.isEmpty()) return ""
            val out = ByteArrayOutputStream((input.length * 3) / 4 + 2)
            var buffer = 0
            var bits = 0
            for (ch in input) {
                val value = when (ch) {
                    in 'A'..'Z' -> ch.code - 'A'.code
                    in 'a'..'z' -> ch.code - 'a'.code + 26
                    in '0'..'9' -> ch.code - '0'.code + 52
                    '-', '+' -> 62
                    '_', '/' -> 63
                    '=' -> break
                    else -> continue
                }
                buffer = (buffer shl 6) or value
                bits += 6
                if (bits >= 8) {
                    bits -= 8
                    out.write((buffer shr bits) and 0xFF)
                }
            }
            return String(out.toByteArray(), StandardCharsets.UTF_8)
        }

        private fun urlDecode(value: String): String = try {
            URLDecoder.decode(value, "UTF-8")
        } catch (_: Exception) {
            value
        }

        fun mimeType(ext: String): String = when (ext) {
            "html" -> "text/html; charset=utf-8"
            "js", "mjs" -> "application/javascript; charset=utf-8"
            "css" -> "text/css; charset=utf-8"
            "json" -> "application/json; charset=utf-8"
            "svg" -> "image/svg+xml"
            "png" -> "image/png"
            "jpg", "jpeg" -> "image/jpeg"
            "webp" -> "image/webp"
            "woff2" -> "font/woff2"
            "tsv" -> "text/tab-separated-values; charset=utf-8"
            "m3u8" -> "application/vnd.apple.mpegurl; charset=utf-8"
            "wasm" -> "application/wasm"
            else -> "application/octet-stream"
        }

        fun reasonPhrase(status: Int): String = when (status) {
            200 -> "OK"
            204 -> "No Content"
            206 -> "Partial Content"
            400 -> "Bad Request"
            401 -> "Unauthorized"
            403 -> "Forbidden"
            404 -> "Not Found"
            405 -> "Method Not Allowed"
            409 -> "Conflict"
            413 -> "Payload Too Large"
            416 -> "Range Not Satisfiable"
            500 -> "Internal Server Error"
            501 -> "Not Implemented"
            502 -> "Bad Gateway"
            else -> "OK"
        }
    }
}
