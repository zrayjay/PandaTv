package app.panda.mobile

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.charset.StandardCharsets

class OfflineDownloadsTest {
    @Test
    fun prefixPlaylistKeepsOnlyTheContiguousCachedSegments() {
        val dir = File(System.getProperty("java.io.tmpdir"), "panda-offline-prefix-${System.nanoTime()}").apply { mkdirs() }
        try {
            File(dir, "r").mkdirs()
            File(dir, "r/aaa.ts").writeBytes(byteArrayOf(1, 2, 3))
            File(dir, "r/ccc.ts").writeBytes(byteArrayOf(4, 5, 6))
            val full = """
                #EXTM3U
                #EXT-X-TARGETDURATION:6
                #EXTINF:6.0,
                r/aaa.ts
                #EXTINF:6.0,
                r/bbb.ts
                #EXTINF:6.0,
                r/ccc.ts
                #EXT-X-ENDLIST
            """.trimIndent() + "\n"
            val prefix = OfflineDownloads.prefixPlaylist(full, dir)
            assertNotNull(prefix)
            assertTrue(prefix!!.contains("#EXT-X-PLAYLIST-TYPE:EVENT"))
            assertTrue(prefix.contains("#EXT-X-START:TIME-OFFSET=0"))
            assertTrue(prefix.contains("r/aaa.ts"))
            assertFalse(prefix.contains("r/bbb.ts"))
            assertFalse(prefix.contains("r/ccc.ts"))
            assertFalse(prefix.contains("#EXT-X-ENDLIST"))
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun prefixPlaylistWaitsForTheFirstSegment() {
        val dir = File(System.getProperty("java.io.tmpdir"), "panda-offline-empty-${System.nanoTime()}").apply { mkdirs() }
        try {
            val full = "#EXTM3U\n#EXTINF:6.0,\nr/aaa.ts\n#EXT-X-ENDLIST\n"
            assertNull(OfflineDownloads.prefixPlaylist(full, dir))
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun mp4FastStartDetectsMoovBeforeMdat() {
        val dir = File(System.getProperty("java.io.tmpdir"), "panda-offline-mp4-${System.nanoTime()}").apply { mkdirs() }
        try {
            val fast = File(dir, "fast.mp4")
            fast.writeBytes(box("ftyp") + box("moov") + box("mdat"))
            assertTrue(OfflineDownloads.mp4FastStart(fast))
            val slow = File(dir, "slow.mp4")
            slow.writeBytes(box("ftyp") + box("mdat") + box("moov"))
            assertFalse(OfflineDownloads.mp4FastStart(slow))
        } finally {
            dir.deleteRecursively()
        }
    }

    private fun box(type: String): ByteArray {
        val body = ByteArray(16)
        body[0] = 0
        body[1] = 0
        body[2] = 0
        body[3] = 16
        type.toByteArray(StandardCharsets.US_ASCII).copyInto(body, 4)
        return body
    }
}
