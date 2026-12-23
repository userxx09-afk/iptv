package io.tapper.firetv.data

import android.content.Context
import io.tapper.core.model.Channel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/** Two logins to one service share My List and pins; another service doesn't. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class FavoritesAcrossLoginsTest {

    private val context: Context get() = RuntimeEnvironment.getApplication()

    private fun login(id: String, host: String) = TvSource(id, id, TvSource.Kind.XTREAM, host)

    private fun sources() = SourceStore(context).apply {
        add(login("a", "http://line.one.example"))
        add(login("b", "http://LINE.one.example/"))
        add(login("other", "http://two.example"))
    }

    private fun favs(s: SourceStore) = FavoritesStore(context, "tapper_favorites", s::scopeOf)

    private fun ch(source: String, id: String) = Channel(
        id = id, sourceId = source, name = id, number = null, logoUrl = null, group = null,
        countryCode = null, epgChannelId = null, streams = emptyList(),
    )

    @Test
    fun favoriteOnOneLoginShowsOnTheOther() {
        val f = favs(sources())
        f.toggle("a", "vod-5")
        f.togglePinnedChannel("b", "77")
        assertTrue(f.isFavorite("b", "vod-5"))
        assertTrue(f.isPinnedChannel("a", "77"))
        assertFalse(f.isFavorite("other", "vod-5"))
        val shown = listOf(ch("b", "vod-5"), ch("b", "vod-6"), ch("other", "vod-5")).filter(f.favoriteMatcher())
        assertEquals(listOf("b"), shown.map { it.sourceId })
        // Taken off from the other login: off for both.
        f.toggle("b", "vod-5")
        assertFalse(f.isFavorite("a", "vod-5"))
    }

    @Test
    fun savedByLoginBeforeIsCarriedOver_andOutlivesTheLogin() {
        context.getSharedPreferences("tapper_favorites", Context.MODE_PRIVATE).edit()
            .putStringSet("ids", setOf("a|1", "b|1", "b|series-2", "other|3", "free-tv|x|y")).commit()
        val s = sources()
        val f = favs(s)
        assertEquals(4, f.favorites().size)
        s.remove("b")
        val later = favs(SourceStore(context))
        assertTrue(later.isFavorite("a", "1"))
        assertTrue(later.isFavorite("a", "series-2"))
        assertTrue(later.isFavorite("other", "3"))
        assertTrue(later.isFavorite("free-tv", "x|y"))
    }
}
