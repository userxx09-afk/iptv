package io.tapper.firetv.data

import android.content.Context
import io.tapper.core.model.Channel
import io.tapper.core.model.ContentKind

/**
 * Favourites, pinned countries, and pinned categories.
 *
 * Favourites are keyed "scope|channelId" and deliberately span sources — a
 * favourites list organised by provider would be useless, since the whole point
 * is one place for the handful of channels actually watched. The scope
 * ([SourceStore.scopeOf]) is the provider, not the login: two logins to the
 * same service carry the same ids, so a favourite made on one shows on the
 * other, and outlives the login being removed.
 */
class FavoritesStore(
    context: Context,
    prefsName: String = "tapper_favorites",
    private val scopeOf: (sourceId: String) -> String = { it },
) {

    /** Each profile has its own My List and pins; see ProfileStore.favoritesPrefs. */
    private val prefs = context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)

    init {
        // Favourites used to be keyed by login. Rewritten once here, while the
        // logins they name are still set up; the same title favourited on two
        // logins becomes one.
        for (name in listOf(FAVORITES, PINNED)) {
            val now = stored(name)
            if (now != prefs.getStringSet(name, emptySet())) prefs.edit().putStringSet(name, now).apply()
        }
    }

    /** Rescoped on every read too: a setup copied from another TV (SetupSync)
     *  can bring keys in the old form while the app is running. */
    private fun stored(name: String): Set<String> =
        (prefs.getStringSet(name, emptySet()) ?: emptySet()).mapTo(HashSet(), ::rescope)

    fun favorites(): Set<String> = stored(FAVORITES)

    private fun rescope(key: String): String {
        val bar = key.indexOf('|')
        return if (bar < 0) key else scopeOf(key.substring(0, bar)) + key.substring(bar)
    }

    private fun key(sourceId: String, channelId: String) = "${scopeOf(sourceId)}|$channelId"

    private fun toggleIn(name: String, sourceId: String, channelId: String): Boolean {
        val k = key(sourceId, channelId)
        val next = HashSet(stored(name))
        val added = if (k in next) { next.remove(k); false } else { next.add(k); true }
        // A new Set instance is required: SharedPreferences does not copy the set
        // it is handed, so mutating the original in place silently does nothing.
        prefs.edit().putStringSet(name, next).apply()
        return added
    }

    /** A test for "is this one in the list", for filtering a whole catalogue:
     *  the cheap id-only check first (String hashes are cached), the full key
     *  only for the rare hit - building it for every item of a 100k-item list
     *  was most of the cost. */
    private fun matcher(keys: Set<String>): (Channel) -> Boolean {
        val ids = keys.mapTo(HashSet()) { it.substringAfter('|') }
        return { it.id in ids && key(it.sourceId, it.id) in keys }
    }

    fun favoriteMatcher(): (Channel) -> Boolean = matcher(favorites())

    fun isFavorite(sourceId: String, channelId: String) = key(sourceId, channelId) in favorites()

    fun toggle(sourceId: String, channelId: String): Boolean = toggleIn(FAVORITES, sourceId, channelId)

    /** Channels (or shows/movies) pinned to the top of whichever list they
     *  appear in. Same key as favourites, and like them
     *  deliberately not tied to a category or country - a pinned channel
     *  floats to the top of its category list, its country's "All" list and
     *  My List alike, which is where someone who pins it expects to find it. */
    fun hasPinnedChannels(): Boolean = stored(PINNED).isNotEmpty()

    fun pinnedMatcher(): (Channel) -> Boolean = matcher(stored(PINNED))

    fun isPinnedChannel(sourceId: String, channelId: String) = key(sourceId, channelId) in stored(PINNED)

    fun togglePinnedChannel(sourceId: String, channelId: String): Boolean = toggleIn(PINNED, sourceId, channelId)

    private companion object {
        const val FAVORITES = "ids"
        const val PINNED = "pinned_channels"
    }

    fun pinnedCountries(): Set<String> = prefs.getStringSet("pinned", emptySet()) ?: emptySet()

    fun togglePinned(code: String): Boolean {
        val next = pinnedCountries().toMutableSet()
        val added = if (code in next) { next.remove(code); false } else { next.add(code); true }
        prefs.edit().putStringSet("pinned", HashSet(next)).apply()
        return added
    }

    /** Same idea as pinned countries, one level down: a category pinned from
     *  Movies or Shows' own category column. Keyed by kind - Movies and Shows
     *  don't share a category namespace, and a provider could plausibly reuse
     *  the same category name for genuinely different things in each. */
    private fun categoryKey(kind: ContentKind, category: String) = "${kind.name}|$category"

    fun pinnedCategories(kind: ContentKind): Set<String> {
        val prefix = "${kind.name}|"
        return (prefs.getStringSet("pinned_categories", emptySet()) ?: emptySet())
            .filter { it.startsWith(prefix) }
            .map { it.removePrefix(prefix) }
            .toSet()
    }

    fun isPinnedCategory(kind: ContentKind, category: String): Boolean =
        categoryKey(kind, category) in (prefs.getStringSet("pinned_categories", emptySet()) ?: emptySet())

    fun togglePinnedCategory(kind: ContentKind, category: String): Boolean {
        val k = categoryKey(kind, category)
        val next = (prefs.getStringSet("pinned_categories", emptySet()) ?: emptySet()).toMutableSet()
        val added = if (k in next) { next.remove(k); false } else { next.add(k); true }
        prefs.edit().putStringSet("pinned_categories", HashSet(next)).apply()
        return added
    }
}
