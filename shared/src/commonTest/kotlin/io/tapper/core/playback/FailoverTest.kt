package io.tapper.core.playback

import io.tapper.core.model.Channel
import io.tapper.core.model.ContentKind
import io.tapper.core.model.StreamRef
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class FailoverTest {

    private fun ch(
        id: String, name: String, source: String = "a", epg: String? = null,
        url: String = "http://h.com/live/u/p/$id.ts", kind: ContentKind = ContentKind.LIVE,
    ) = Channel(
        id = id, sourceId = source, name = name, number = null, logoUrl = null, group = null,
        countryCode = null, epgChannelId = epg, streams = listOf(StreamRef(url, 0)), kind = kind,
    )

    @Test
    fun providerKeyIsTheSameForEveryLoginAtOneAddress() {
        assertEquals("xtream:line.example.com", Failover.providerKey("http://line.example.com"))
        assertEquals("xtream:line.example.com", Failover.providerKey(" https://Line.Example.com:443/ "))
        assertEquals("xtream:line.example.com", Failover.providerKey("line.example.com:80"))
        assertEquals("xtream:line.example.com:8080", Failover.providerKey("http://line.example.com:8080/"))
    }

    @Test
    fun baseNameDropsQualityMarkers() {
        assertEquals("us espn", Failover.baseName("US: ESPN HD"))
        assertEquals("us espn", Failover.baseName("|US| ESPN FHD"))
        assertEquals("us espn", Failover.baseName("[US] ESPN (Backup)"))
        assertEquals("espn 2", Failover.baseName("ESPN 2 HD"))
    }

    @Test
    fun sameContentByGuideThenName_sameLoginOnly() {
        val espn = ch("1", "US: ESPN", epg = "espn.us")
        val pool = listOf(
            espn,
            ch("2", "US: ESPN HD"),                       // same name
            ch("3", "ESPN East", epg = "ESPN.us"),        // same guide id
            ch("4", "US: ESPN 2"),                        // different channel
            ch("5", "US: ESPN FHD", source = "b"),        // other login: not step 2
        )
        assertEquals(listOf("3", "2"), Failover.sameContent(espn, pool).map { it.id })
    }

    @Test
    fun sameContentSkipsFilms() {
        val film = ch("1", "Heat", kind = ContentKind.MOVIE)
        assertEquals(emptyList(), Failover.sameContent(film, listOf(film, ch("2", "Heat", kind = ContentKind.MOVIE))))
    }

    @Test
    fun otherLoginNeedsNamesToAgreeForSameId() {
        val espn = ch("100", "ESPN", url = "http://h.com/live/u/p/100.ts")
        // Another provider uses 100 for something else; the real ESPN is 555.
        val pool = listOf(
            ch("100", "CNN", source = "b", url = "http://x.com/live/q/r/100.ts"),
            ch("555", "ESPN HD", source = "b", url = "http://x.com/live/q/r/555.ts"),
        )
        assertEquals("555", Failover.onOtherLogin(espn, pool)?.id)
        assertNull(Failover.onOtherLogin(espn, listOf(pool[0])))
    }

    @Test
    fun otherLoginPrefersSameIdOnSameProvider() {
        val espn = ch("100", "ESPN", epg = "espn.us")
        val pool = listOf(
            ch("900", "ESPN", source = "b", epg = "espn.us", url = "http://h.com/live/q/r/900.ts"),
            ch("100", "ESPN", source = "b", epg = "espn.us", url = "http://h.com/live/q/r/100.ts"),
        )
        assertEquals("100", Failover.onOtherLogin(espn, pool)?.id)
    }

    @Test
    fun swapsXtreamLogin() {
        assertEquals(
            "http://h.com:8080/live/bob/pw2/123.ts",
            Failover.swapXtreamLogin(
                "http://h.com:8080/live/al/pw1/123.ts",
                "http://h.com:8080/", "al", "pw1",
                "http://h.com:8080", "bob", "pw2",
            ),
        )
        assertEquals(
            "http://h.com/movie/bob/pw2/9.mkv",
            Failover.swapXtreamLogin("http://h.com/movie/al/pw1/9.mkv", "http://h.com", "al", "pw1", "http://h.com", "bob", "pw2"),
        )
        // Not this login's address.
        assertNull(Failover.swapXtreamLogin("http://h.com/live/zz/pw1/1.ts", "http://h.com", "al", "pw1", "http://h.com", "bob", "pw2"))
        assertNull(Failover.swapXtreamLogin("http://other.com/live/al/pw1/1.ts", "http://h.com", "al", "pw1", "http://h.com", "bob", "pw2"))
    }
}
