package blue.catbird.petrel.jetstream

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

/** Jetstream v1 frames carry a server `cursor` separate from `time_us`; the event keeps it. */
class JetstreamCursorFieldTest {

    private val did = "did:plc:ewvi7nxzyoun6zhxrhs64oiz"

    @Test
    fun `identity event keeps the frame cursor`() {
        val event = JetstreamWire.decode(
            """{"did":"$did","time_us":1725911162329308,"cursor":1725911162400000,"kind":"identity",""" +
                """"identity":{"did":"$did","seq":7,"time":"2024-09-09T19:46:02.102Z"}}""",
        )
        assertEquals(1_725_911_162_400_000L, event.cursor)
        assertEquals(1_725_911_162_329_308L, event.timeUs)
    }

    @Test
    fun `commit account and unrecognized events keep the frame cursor`() {
        val commit = JetstreamWire.decode(
            """{"did":"$did","time_us":10,"cursor":11,"kind":"commit","commit":{"rev":"3l3qo2vutsw2b",""" +
                """"operation":"delete","collection":"app.bsky.feed.like","rkey":"3l3qo2vuowo2b"}}""",
        )
        assertEquals(11L, commit.cursor)
        val account = JetstreamWire.decode(
            """{"did":"$did","time_us":10,"cursor":12,"kind":"account","account":{"active":true,"did":"$did","seq":1,"time":"2024-09-09T19:46:02.102Z"}}""",
        )
        assertEquals(12L, account.cursor)
        val unknown = JetstreamWire.decode("""{"did":"$did","time_us":10,"cursor":13,"kind":"future"}""")
        assertEquals(13L, unknown.cursor)
        val badCommit = JetstreamWire.decode("""{"did":"$did","time_us":10,"cursor":14,"kind":"commit"}""")
        assertEquals(14L, badCommit.cursor)
    }

    @Test
    fun `absent or malformed cursor is null and does not reject the frame`() {
        assertNull(JetstreamWire.decode("""{"did":"$did","time_us":10,"kind":"future"}""").cursor)
        assertNull(JetstreamWire.decode("""{"did":"$did","time_us":10,"cursor":"11","kind":"future"}""").cursor)
        assertNull(JetstreamWire.decode("""{"did":"$did","time_us":10,"cursor":-1,"kind":"future"}""").cursor)
        assertNull(JetstreamWire.decode("""{"did":"$did","time_us":10,"cursor":1.5,"kind":"future"}""").cursor)
    }
}
