package app.panda.mobile

import com.google.gson.JsonObject
import com.google.gson.JsonParser
import okhttp3.Call
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.Proxy
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread

/**
 * Offline copies of episodes, one directory per copy. The page hands over a loopback playback
 * address; everything is fetched back through this proxy, so source headers and filters still apply.
 */
class OfflineDownloads(
    private val root: File,
    private val isOwnAddress: (HttpUrl) -> Boolean,
) {
    private class Failure(val code: String) : IOException(code)
    private class Cancelled : IOException("cancelled")

    private class Entry(
        @Volatile var state: String,
        @Volatile var error: String? = null,
    ) {
        val done = AtomicLong()
        val total = AtomicLong()
        val bytes = AtomicLong()
        @Volatile var playable = false
        @Volatile var expectedBytes = 0L
    }

    private class Job(val id: String, val entry: Entry) {
        @Volatile var cancelled = false
        @Volatile var removed = false
        @Volatile var thread: Thread? = null
        val calls: MutableSet<Call> = ConcurrentHashMap.newKeySet()

        fun cancel() {
            cancelled = true
            calls.forEach { it.cancel() }
        }
    }

    private data class Resource(val name: String, val url: HttpUrl)

    private val lock = Any()
    private val entries = ConcurrentHashMap<String, Entry>()
    private val jobs = ConcurrentHashMap<String, Job>()
    @Volatile private var scanned = false

    // Every request goes to 127.0.0.1; a system proxy must never see it.
    private val client by lazy {
        OkHttpClient.Builder()
            .proxy(Proxy.NO_PROXY)
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(60, TimeUnit.SECONDS)
            .followRedirects(false)
            .build()
    }

    fun status(network: String): JsonObject {
        scan()
        val tasks = JsonObject()
        var used = 0L
        for ((id, entry) in entries) {
            val bytes = entry.bytes.get()
            used += bytes
            tasks.add(id, JsonObject().apply {
                addProperty("state", entry.state)
                addProperty("done", entry.done.get())
                addProperty("total", entry.total.get())
                addProperty("bytes", bytes)
                addProperty("playable", entry.playable || entry.state == "done")
                entry.error?.let { addProperty("error", it) }
            })
        }
        return JsonObject().apply {
            add("tasks", tasks)
            addProperty("used", used)
            addProperty("free", root.apply { mkdirs() }.usableSpace)
            addProperty("network", network)
        }
    }

    fun start(id: String, url: String, format: String) {
        require(isValidId(id)) { "Invalid id" }
        require(format == "hls" || format == "mp4") { "Invalid format" }
        val source = url.toHttpUrlOrNull()?.takeIf(isOwnAddress) ?: throw IllegalArgumentException("Invalid url")
        scan()
        val previous = synchronized(lock) { jobs[id] }
        if (previous != null) {
            previous.cancel()
            previous.thread?.join(5_000)
        }
        synchronized(lock) {
            val previousEntry = entries[id]
            if (previousEntry?.state == "done") return
            // A fresh entry, so a stopped run that is still unwinding can't overwrite this one.
            val entry = Entry("running").apply {
                previousEntry?.let {
                    done.set(it.done.get())
                    total.set(it.total.get())
                    bytes.set(it.bytes.get())
                    playable = it.playable
                    expectedBytes = it.expectedBytes
                }
            }
            entries[id] = entry
            val job = Job(id, entry)
            jobs[id] = job
            job.thread = thread(name = "panda-offline-$id", isDaemon = true) { run(job, source, format) }
        }
    }

    fun stop(id: String) {
        synchronized(lock) { jobs[id] }?.cancel()
    }

    fun close() {
        synchronized(lock) { jobs.values.toList() }.forEach { it.cancel() }
    }

    fun remove(ids: List<String>) {
        scan()
        for (id in ids.filter { isValidId(it) }) {
            val job = synchronized(lock) {
                entries.remove(id)
                jobs[id]?.also { it.removed = true }
            }
            if (job != null) job.cancel() else File(root, id).deleteRecursively()
        }
    }

    /** The file to serve for `<id>/<name>`. Finished copies are complete; a running copy exposes the playable prefix. */
    fun file(path: String): File? {
        val id = path.substringBefore('/')
        val name = path.substringAfter('/', "")
        if (!isValidId(id) || !FILE_NAME.matches(name)) return null
        scan()
        val entry = entries[id] ?: return null
        val dir = File(root, id)
        val target = File(dir, name)
        if (target.isFile) {
            if (entry.state == "done") return target
            if (name.endsWith(".m3u8") || name.startsWith("r/") || name == "media.mp4") return target
            return null
        }
        if (name == "media.mp4" && entry.playable) {
            return File(dir, "media.mp4.part").takeIf { it.isFile }
        }
        return null
    }

    /** Full size advertised to the player. A growing MP4 still reports the finished length. */
    fun servedTotal(file: File): Long {
        val id = file.parentFile?.let { parent ->
            if (parent.name == "r") parent.parentFile?.name else parent.name
        } ?: return file.length()
        val expected = entries[id]?.expectedBytes ?: 0L
        return if (file.name.startsWith("media.mp4") && expected > 0) expected else file.length()
    }

    /** Waits until a growing MP4 has `needed` bytes, or the copy stops. */
    fun awaitBytes(file: File, needed: Long, timeoutMs: Long): Boolean {
        val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(timeoutMs)
        while (file.length() < needed) {
            val id = file.parentFile?.name ?: return false
            val state = entries[id]?.state
            if (state != "running") return file.length() >= needed
            if (System.nanoTime() >= deadline) return file.length() >= needed
            try {
                Thread.sleep(40)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                return file.length() >= needed
            }
        }
        return true
    }

    private fun scan() {
        if (scanned) return
        synchronized(lock) {
            if (scanned) return
            root.mkdirs()
            for (dir in root.listFiles().orEmpty()) {
                if (!dir.isDirectory || !isValidId(dir.name)) continue
                val manifest = runCatching {
                    JsonParser.parseString(File(dir, MANIFEST).readText(StandardCharsets.UTF_8)).asJsonObject
                }.getOrNull()
                val complete = manifest?.get("complete")?.asBoolean == true
                val entry = Entry(if (complete) "done" else "partial")
                entry.bytes.set(manifest?.get("bytes")?.asLong?.takeIf { complete } ?: sizeOf(dir))
                if (complete) {
                    entry.total.set(1)
                    entry.done.set(1)
                    entry.playable = true
                } else {
                    entry.playable = playableCopy(dir, manifest?.get("format")?.asString)
                    val savedExpected = manifest?.get("expectedBytes")?.asLong ?: 0L
                    if (savedExpected > 0) {
                        entry.expectedBytes = savedExpected
                        entry.total.set(savedExpected)
                        entry.done.set(File(dir, "media.mp4.part").takeIf { it.isFile }?.length() ?: entry.bytes.get())
                    }
                }
                entries[dir.name] = entry
            }
            scanned = true
        }
    }

    private fun run(job: Job, source: HttpUrl, format: String) {
        val dir = File(root, job.id)
        val entry = job.entry
        try {
            if (!dir.isDirectory && !dir.mkdirs()) throw Failure(STORAGE)
            ensureSpace(MIN_FREE_TO_START)
            writeManifest(dir, format, complete = false, bytes = entry.bytes.get(), expectedBytes = entry.expectedBytes)
            if (format == "mp4") fetchFile(job, source, File(dir, "media.mp4"), progress = true)
            else fetchHls(job, source, dir)
            val bytes = sizeOf(dir)
            writeManifest(dir, format, complete = true, bytes = bytes, expectedBytes = bytes)
            entry.bytes.set(bytes)
            entry.done.set(maxOf(entry.total.get(), 1))
            entry.total.set(maxOf(entry.total.get(), 1))
            entry.playable = true
            entry.expectedBytes = bytes
            entry.state = "done"
        } catch (error: Throwable) {
            entry.bytes.set(sizeOf(dir))
            entry.playable = playableCopy(dir, format)
            when {
                job.cancelled -> entry.state = "partial"
                else -> {
                    entry.state = "failed"
                    entry.error = when {
                        error is Failure -> error.code
                        isNoSpace(error) -> STORAGE
                        else -> NETWORK
                    }
                }
            }
        } finally {
            synchronized(lock) {
                if (jobs[job.id] === job) jobs.remove(job.id)
            }
            if (job.removed) dir.deleteRecursively()
        }
    }

    private fun fetchHls(job: Job, source: HttpUrl, dir: File) {
        val resources = LinkedHashMap<String, Resource>()
        val playlists = LinkedHashMap<String, String>()
        val top = fetchText(job, source)
        if (top.lines().any { it.trim().startsWith("#EXT-X-STREAM-INF:") }) {
            val lines = top.lines().map(String::trim)
            var best: Pair<String, HttpUrl>? = null
            var bestBandwidth = -1L
            lines.forEachIndexed { index, line ->
                if (!line.startsWith("#EXT-X-STREAM-INF:")) return@forEachIndexed
                val uri = lines.drop(index + 1).firstOrNull { it.isNotEmpty() && !it.startsWith("#") } ?: return@forEachIndexed
                val bandwidth = attribute(line, "BANDWIDTH")?.toLongOrNull() ?: 0L
                if (bandwidth > bestBandwidth) {
                    bestBandwidth = bandwidth
                    best = line to resolve(source, uri)
                }
            }
            val (streamTag, variant) = best ?: throw Failure(UNSUPPORTED)
            val master = StringBuilder("#EXTM3U\n")
            var renditions = 0
            for (line in lines) {
                when {
                    line.startsWith("#EXT-X-VERSION:") || line == "#EXT-X-INDEPENDENT-SEGMENTS" -> master.append(line).append('\n')
                    line.startsWith("#EXT-X-MEDIA:") -> {
                        val uri = attribute(line, "URI")
                        if (uri == null) {
                            master.append(line).append('\n')
                        } else {
                            val name = "m${renditions++}.m3u8"
                            playlists[name] = mediaPlaylist(fetchText(job, resolve(source, uri)), resolve(source, uri), resources)
                            master.append(replaceUri(line, name)).append('\n')
                        }
                    }
                }
            }
            playlists["v0.m3u8"] = mediaPlaylist(fetchText(job, variant), variant, resources)
            master.append(streamTag).append('\n').append("v0.m3u8\n")
            playlists[INDEX] = master.toString()
        } else {
            playlists[INDEX] = mediaPlaylist(top, source, resources)
        }
        if (resources.isEmpty()) throw Failure(UNSUPPORTED)

        val entry = job.entry
        entry.total.set(resources.size.toLong())
        val folder = File(dir, "r").apply { mkdirs() }
        val pending = ConcurrentLinkedQueue<Resource>()
        var present = 0L
        var bytes = 0L
        for (resource in resources.values) {
            val target = File(folder, resource.name)
            if (target.isFile) {
                present++
                bytes += target.length()
            } else pending.add(resource)
        }
        entry.done.set(present)
        entry.bytes.set(bytes)
        publishPlaylists(dir, playlists, complete = false)
        entry.playable = playableCopy(dir, "hls")
        val failure = AtomicReference<Throwable?>()
        val threads = (0 until minOf(PARALLEL, pending.size)).map {
            thread(name = "panda-offline-${job.id}-$it", isDaemon = true) {
                while (!job.cancelled && failure.get() == null) {
                    val resource = pending.poll() ?: break
                    try {
                        val target = File(folder, resource.name)
                        fetchFile(job, resource.url, target, progress = false)
                        entry.done.incrementAndGet()
                        entry.bytes.addAndGet(target.length())
                        publishPlaylists(dir, playlists, complete = false)
                        entry.playable = playableCopy(dir, "hls")
                    } catch (error: Throwable) {
                        failure.compareAndSet(null, error)
                    }
                }
            }
        }
        threads.forEach { it.join() }
        if (job.cancelled) throw Cancelled()
        failure.get()?.let { throw it }
        publishPlaylists(dir, playlists, complete = true)
        entry.playable = true
    }

    private fun publishPlaylists(dir: File, playlists: Map<String, String>, complete: Boolean) {
        synchronized(lock) {
            val ordered = playlists.keys.sortedBy { if (it == INDEX) 1 else 0 }
            for (name in ordered) {
                val text = playlists[name] ?: continue
                val body = if (complete) text else prefixPlaylist(text, dir) ?: continue
                writeAtomically(File(dir, name), body.toByteArray(StandardCharsets.UTF_8))
            }
        }
    }

    private fun mediaPlaylist(text: String, base: HttpUrl, resources: MutableMap<String, Resource>): String {
        if (text.lines().any { it.trim().startsWith("#EXT-X-STREAM-INF:") }) throw Failure(UNSUPPORTED)
        val out = StringBuilder()
        var ended = false
        for (raw in text.lines()) {
            val line = raw.trim()
            when {
                line.isEmpty() -> continue
                line.startsWith("#EXT-X-KEY:") || line.startsWith("#EXT-X-MAP:") -> {
                    val uri = attribute(line, "URI")
                    if (uri == null || uri.startsWith("data:")) {
                        out.append(line).append('\n')
                    } else {
                        val url = resolve(base, uri)
                        val fallback = if (line.startsWith("#EXT-X-KEY:")) "key" else "mp4"
                        out.append(replaceUri(line, "r/" + register(url, fallback, resources))).append('\n')
                    }
                }
                line.startsWith("#") -> {
                    // Low-latency parts, preload hints and similar point at more remote files.
                    if (line.contains("URI=\"")) continue
                    if (line == "#EXT-X-ENDLIST") ended = true
                    out.append(line).append('\n')
                }
                else -> out.append("r/").append(register(resolve(base, line), "ts", resources)).append('\n')
            }
        }
        if (!ended) out.append("#EXT-X-ENDLIST\n")
        return out.toString()
    }

    private fun register(url: HttpUrl, fallback: String, resources: MutableMap<String, Resource>): String {
        val identity = url.queryParameter("u")?.let { LocalProxyServer.decodeBase64Url(it) }
            ?: (url.encodedPath + "?" + url.encodedQuery.orEmpty())
        val path = identity.substringBefore('?').substringBefore('#')
        val ext = path.substringAfterLast('/').substringAfterLast('.', "").lowercase(Locale.US)
            .takeIf { it in EXTENSIONS } ?: fallback
        val name = sha1(identity).take(24) + "." + ext
        resources.putIfAbsent(name, Resource(name, url))
        return name
    }

    private fun resolve(base: HttpUrl, reference: String): HttpUrl {
        val url = base.resolve(reference) ?: throw Failure(UNSUPPORTED)
        if (!isOwnAddress(url)) throw Failure(UNSUPPORTED)
        return url
    }

    private fun fetchText(job: Job, url: HttpUrl): String {
        var last: IOException? = null
        repeat(ATTEMPTS) { attempt ->
            if (job.cancelled) throw Cancelled()
            try {
                val call = client.newCall(Request.Builder().url(url).build())
                job.calls.add(call)
                try {
                    call.execute().use { response ->
                        if (!response.isSuccessful) throw IOException("HTTP ${response.code}")
                        val body = response.body ?: throw IOException("Empty playlist")
                        if (body.contentLength() > MAX_PLAYLIST_BYTES) throw Failure(UNSUPPORTED)
                        val text = body.string()
                        if (!text.trimStart().startsWith("#EXTM3U")) throw Failure(UNSUPPORTED)
                        return text
                    }
                } finally {
                    job.calls.remove(call)
                }
            } catch (error: Failure) {
                throw error
            } catch (error: IOException) {
                last = error
                if (job.cancelled) throw Cancelled()
                Thread.sleep(RETRY_DELAY_MS * (attempt + 1))
            }
        }
        throw last ?: IOException("Playlist failed")
    }

    /** Downloads into `<name>.part`, resuming it with a Range request, then renames it. */
    private fun fetchFile(job: Job, url: HttpUrl, target: File, progress: Boolean) {
        val part = File(target.parentFile, target.name + ".part")
        var last: IOException? = null
        var attempt = 0
        while (attempt < ATTEMPTS) {
            if (job.cancelled) throw Cancelled()
            val offset = if (part.isFile) part.length() else 0L
            try {
                ensureSpace(MIN_FREE_TO_CONTINUE)
                val request = Request.Builder().url(url).apply { if (offset > 0) header("Range", "bytes=$offset-") }.build()
                val call = client.newCall(request)
                job.calls.add(call)
                try {
                    call.execute().use { response ->
                        if (response.code == 416 && offset > 0) {
                            if (!part.renameTo(target)) throw Failure(STORAGE)
                            if (progress) job.entry.playable = true
                            return
                        }
                        if (!response.isSuccessful) throw IOException("HTTP ${response.code}")
                        val body = response.body ?: throw IOException("Empty body")
                        val append = offset > 0 && response.code == 206
                        val start = if (append) offset else 0L
                        val length = body.contentLength()
                        val expected = if (length >= 0) start + length else -1L
                        if (progress && expected > 0) {
                            job.entry.total.set(expected)
                            job.entry.expectedBytes = expected
                            target.parentFile?.let { writeManifest(it, "mp4", complete = false, bytes = start, expectedBytes = expected) }
                        }
                        var written = start
                        FileOutputStream(part, append).use { out ->
                            body.byteStream().use { input ->
                                val buffer = ByteArray(64 * 1024)
                                while (true) {
                                    if (job.cancelled) throw Cancelled()
                                    val n = input.read(buffer)
                                    if (n < 0) break
                                    out.write(buffer, 0, n)
                                    written += n
                                    if (progress) {
                                        job.entry.done.set(written)
                                        job.entry.bytes.set(written)
                                        if (!job.entry.playable && written >= 256 * 1024 && mp4FastStart(part)) {
                                            job.entry.playable = true
                                        }
                                    }
                                }
                            }
                        }
                        if (expected >= 0 && written != expected) throw IOException("Truncated")
                        if (written == 0L) throw IOException("Empty body")
                        if (!part.renameTo(target)) throw Failure(STORAGE)
                        if (progress) job.entry.playable = true
                        return
                    }
                } finally {
                    job.calls.remove(call)
                }
            } catch (error: Failure) {
                throw error
            } catch (error: Cancelled) {
                throw error
            } catch (error: IOException) {
                if (job.cancelled) throw Cancelled()
                if (isNoSpace(error)) throw Failure(STORAGE)
                last = error
                // Only attempts that made no progress count towards giving up.
                attempt = if (part.isFile && part.length() > offset) 0 else attempt + 1
                Thread.sleep(RETRY_DELAY_MS * attempt.coerceAtLeast(1))
            }
        }
        throw last ?: IOException("Download failed")
    }

    private fun ensureSpace(minimum: Long) {
        if (root.usableSpace in 1 until minimum) throw Failure(STORAGE)
    }

    private fun writeManifest(dir: File, format: String, complete: Boolean, bytes: Long, expectedBytes: Long = 0L) {
        val manifest = JsonObject().apply {
            addProperty("format", format)
            addProperty("complete", complete)
            addProperty("bytes", bytes)
            if (expectedBytes > 0) addProperty("expectedBytes", expectedBytes)
        }
        writeAtomically(File(dir, MANIFEST), manifest.toString().toByteArray(StandardCharsets.UTF_8))
    }

    private fun playableCopy(dir: File, format: String?): Boolean {
        if (format == "mp4") {
            val complete = File(dir, "media.mp4")
            if (complete.isFile) return true
            val part = File(dir, "media.mp4.part")
            return part.isFile && part.length() >= 256 * 1024 && mp4FastStart(part)
        }
        val index = File(dir, INDEX)
        if (!index.isFile) return false
        val text = runCatching { index.readText(StandardCharsets.UTF_8) }.getOrNull() ?: return false
        return prefixPlaylist(text, dir) != null || text.contains("#EXT-X-ENDLIST")
    }

    private fun writeAtomically(target: File, bytes: ByteArray) {
        val tmp = File(target.parentFile, target.name + ".tmp")
        FileOutputStream(tmp).use {
            it.write(bytes)
            it.fd.sync()
        }
        if (!tmp.renameTo(target)) {
            target.delete()
            if (!tmp.renameTo(target)) throw Failure(STORAGE)
        }
    }

    companion object {
        private const val INDEX = "index.m3u8"
        private const val MANIFEST = "task.json"
        private const val NETWORK = "network"
        private const val STORAGE = "storage"
        private const val UNSUPPORTED = "unsupported"
        private const val PARALLEL = 3
        private const val ATTEMPTS = 3
        private const val RETRY_DELAY_MS = 1_500L
        private const val MAX_PLAYLIST_BYTES = 8L * 1024 * 1024
        private const val MIN_FREE_TO_START = 300L * 1024 * 1024
        private const val MIN_FREE_TO_CONTINUE = 100L * 1024 * 1024
        private val ID = Regex("^[A-Za-z0-9_-]{1,64}$")
        private val FILE_NAME = Regex("^(index\\.m3u8|[mv]\\d{1,3}\\.m3u8|media\\.mp4|r/[0-9a-f]{24}\\.[a-z0-9]{1,5})$")
        private val EXTENSIONS = setOf("ts", "m4s", "mp4", "m4v", "m4a", "aac", "mp3", "vtt", "key", "cmfv", "cmfa")

        fun isValidId(id: String): Boolean = ID.matches(id)

        fun contentType(name: String): String = when (name.substringAfterLast('.').lowercase(Locale.US)) {
            "m3u8" -> "application/vnd.apple.mpegurl; charset=utf-8"
            "mp4", "m4v", "m4s", "cmfv" -> "video/mp4"
            "m4a", "cmfa" -> "audio/mp4"
            "aac" -> "audio/aac"
            "mp3" -> "audio/mpeg"
            "vtt" -> "text/vtt; charset=utf-8"
            "key" -> "application/octet-stream"
            else -> "video/mp2t"
        }

        /** `null` without a header; an empty range when it can't be satisfied. */
        fun byteRange(header: String?, total: Long): LongRange? {
            if (header == null) return null
            val match = Regex("^bytes=(\\d*)-(\\d*)$").matchEntire(header.trim()) ?: return LongRange.EMPTY
            val (first, last) = match.destructured
            if (total <= 0) return LongRange.EMPTY
            return when {
                first.isEmpty() && last.isEmpty() -> LongRange.EMPTY
                first.isEmpty() -> {
                    val suffix = last.toLongOrNull()?.takeIf { it > 0 } ?: return LongRange.EMPTY
                    maxOf(0L, total - suffix) until total
                }
                else -> {
                    val start = first.toLongOrNull() ?: return LongRange.EMPTY
                    val end = last.takeIf { it.isNotEmpty() }?.toLongOrNull()?.coerceAtMost(total - 1) ?: (total - 1)
                    if (start >= total || end < start) LongRange.EMPTY else start..end
                }
            }
        }

        /**
         * Keeps only the contiguous playable prefix of a rewritten playlist.
         * Incomplete copies are published as EVENT lists so the player starts at 0
         * and stops at the cache edge instead of requesting missing segments.
         */
        internal fun prefixPlaylist(text: String, dir: File): String? {
            fun ready(uri: String): Boolean {
                val target = File(dir, uri)
                return target.isFile && target.length() > 0
            }
            if (text.lines().any { it.trim().startsWith("#EXT-X-STREAM-INF:") }) {
                val refs = text.lines().map(String::trim).filter { it.isNotEmpty() && !it.startsWith("#") } +
                    text.lines().mapNotNull { line -> attribute(line.trim(), "URI") }
                return if (refs.isNotEmpty() && refs.all(::ready)) {
                    text.lines().filter { it.trim() != "#EXT-X-ENDLIST" }.joinToString("\n", postfix = "\n")
                } else null
            }
            val header = ArrayList<String>()
            val kept = ArrayList<String>()
            val pending = ArrayList<String>()
            var media = 0
            fun refsReady(lines: List<String>): Boolean = lines.all { line ->
                if (!line.startsWith("#EXT-X-KEY:") && !line.startsWith("#EXT-X-MAP:")) true
                else attribute(line, "URI")?.let(::ready) ?: true
            }
            for (raw in text.lines()) {
                val line = raw.trim()
                if (line.isEmpty() || line == "#EXT-X-ENDLIST" || line.startsWith("#EXT-X-PLAYLIST-TYPE:") || line.startsWith("#EXT-X-START:")) continue
                val mediaUri = !line.startsWith("#")
                val segmentTag = line.startsWith("#EXTINF:") || line.startsWith("#EXT-X-BYTERANGE:") ||
                    line.startsWith("#EXT-X-DISCONTINUITY") || line.startsWith("#EXT-X-PROGRAM-DATE-TIME:") ||
                    line.startsWith("#EXT-X-KEY:") || line.startsWith("#EXT-X-MAP:")
                if (mediaUri || segmentTag) {
                    pending.add(line)
                    if (!mediaUri) continue
                    if (!refsReady(pending) || !ready(line)) break
                    kept.addAll(pending)
                    pending.clear()
                    media++
                    continue
                }
                if (media == 0 && pending.isEmpty()) header.add(line) else pending.add(line)
            }
            if (media == 0) return null
            val out = StringBuilder()
            var inserted = false
            for (line in header) {
                out.append(line).append('\n')
                if (!inserted && line == "#EXTM3U") {
                    out.append("#EXT-X-PLAYLIST-TYPE:EVENT\n")
                    out.append("#EXT-X-START:TIME-OFFSET=0\n")
                    inserted = true
                }
            }
            if (!inserted) {
                out.append("#EXTM3U\n#EXT-X-PLAYLIST-TYPE:EVENT\n#EXT-X-START:TIME-OFFSET=0\n")
            }
            for (line in kept) out.append(line).append('\n')
            return out.toString()
        }

        internal fun mp4FastStart(file: File): Boolean {
            if (!file.isFile || file.length() < 16) return false
            java.io.RandomAccessFile(file, "r").use { raf ->
                var offset = 0L
                val limit = minOf(file.length(), 8L * 1024 * 1024)
                while (offset + 8 <= limit) {
                    raf.seek(offset)
                    val size32 = raf.readInt().toLong() and 0xffffffffL
                    val typeBytes = ByteArray(4)
                    raf.readFully(typeBytes)
                    val type = String(typeBytes, StandardCharsets.US_ASCII)
                    val box = when (size32) {
                        1L -> if (offset + 16 <= file.length()) raf.readLong() else return false
                        0L -> file.length() - offset
                        else -> size32
                    }
                    if (box < 8) return false
                    if (type == "moov") return true
                    if (type == "mdat") return false
                    offset += box
                }
            }
            return false
        }

        internal fun attribute(tag: String, name: String): String? =
            Regex("(?:^|[:,])$name=(\"[^\"]*\"|[^,]*)").find(tag)?.groupValues?.get(1)?.trim('"')

        private fun replaceUri(tag: String, uri: String): String =
            tag.replace(Regex("URI=\"[^\"]*\""), "URI=\"$uri\"")

        private fun sha1(text: String): String =
            MessageDigest.getInstance("SHA-1").digest(text.toByteArray(StandardCharsets.UTF_8)).joinToString("") { "%02x".format(it) }

        private fun sizeOf(dir: File): Long = dir.walkTopDown().filter { it.isFile }.sumOf { it.length() }

        private fun isNoSpace(error: Throwable): Boolean {
            val message = error.message.orEmpty()
            return message.contains("ENOSPC") || message.contains("No space left", ignoreCase = true)
        }
    }
}
