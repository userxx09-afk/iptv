package io.tapper.firetv.data

import android.content.Context
import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject

/**
 * Movies and shows on the Main profile's My List, shared through the same
 * sync folder as watch history - with the other Fire TVs and with GarysTV.
 *
 * Same design as [WatchSync]: every device writes only its own file
 * (tapper-favs-<device>.json) and merges everyone else's on read. Each movie
 * or show is one entry - on or off My List, and when that was decided - and
 * the newest decision wins wherever it was made. So adding a show on one TV
 * and removing another on GarysTV at the same moment loses neither.
 *
 * Only movies (vod-<id>) and shows (series-<id>) travel: live channel ids
 * differ between apps and providers, and other profiles stay on their TV.
 */
class FavoritesSync(private val context: Context) {

    companion object {
        const val PREFIX = "tapper-favs-"
        private const val STATE = "tapper_favsync"
        private const val CHANGES = "fav_changes"

        fun shares(itemId: String) = itemId.startsWith("vod-") || itemId.startsWith("series-")

        /** A toggle on the Main profile's My List, noted beside the list. */
        fun noteLocal(prefs: SharedPreferences, itemId: String, sourceId: String, on: Boolean, at: Long) {
            val all = runCatching { JSONObject(prefs.getString(CHANGES, null) ?: "{}") }.getOrDefault(JSONObject())
            all.put(itemId, JSONObject().put("on", on).put("source", sourceId).put("at", at))
            prefs.edit().putString(CHANGES, all.toString()).apply()
        }

        /** The merge rule: the newest decision wins; a tie goes to the higher device id, so everyone agrees. */
        fun newer(a: Entry, b: Entry): Entry = when {
            b.clock > a.clock -> b
            b.clock < a.clock -> a
            b.device > a.device -> b
            else -> a
        }
    }

    data class Entry(
        val item: String,
        val source: String,
        val on: Boolean,
        val clock: Long,
        val device: String,
        val title: String = "",
    ) {
        fun toJson(): JSONObject = JSONObject()
            .put("item", item).put("source", source).put("on", on)
            .put("clock", clock).put("device", device).put("title", title)

        companion object {
            fun fromJson(o: JSONObject): Entry? {
                val item = o.optString("item")
                if (!shares(item) || o.optLong("clock") <= 0) return null
                return Entry(item, o.optString("source"), o.optBoolean("on"), o.optLong("clock"), o.optString("device"), o.optString("title"))
            }
        }
    }

    private val state get() = context.getSharedPreferences(STATE, Context.MODE_PRIVATE)

    private fun entries(): MutableMap<String, Entry> {
        val raw = runCatching { JSONArray(state.getString("entries", null) ?: "[]") }.getOrDefault(JSONArray())
        val out = LinkedHashMap<String, Entry>()
        for (i in 0 until raw.length()) raw.optJSONObject(i)?.let { Entry.fromJson(it) }?.let { out[it.item] = it }
        return out
    }

    private fun save(all: Map<String, Entry>) {
        val arr = JSONArray()
        all.values.forEach { arr.put(it.toJson()) }
        state.edit().putString("entries", arr.toString()).apply()
    }

    /**
     * One round: this device's own changes in, everyone else's files merged,
     * the Main profile's My List brought into line, this device's file written.
     * Returns how many movies or shows changed on My List here.
     */
    fun sync(backend: SyncBackend, me: String, label: String, sources: List<TvSource>): Int {
        val main = FavoritesStore(context, FavoritesStore.MAIN_PREFS)
        val all = entries()

        // This device's own toggles since last time (and, the first time,
        // everything already on My List, so the others hear of it).
        val notes = runCatching { JSONObject(main.rawPrefs.getString(CHANGES, null) ?: "{}") }.getOrDefault(JSONObject())
        for (item in notes.keys()) {
            val n = notes.optJSONObject(item) ?: continue
            if (!shares(item)) continue
            val had = all[item]
            val clock = maxOf(n.optLong("at"), (had?.clock ?: 0L) + 1)
            all[item] = Entry(item, n.optString("source"), n.optBoolean("on"), clock, me, had?.title.orEmpty())
        }
        if (!state.getBoolean("seeded", false)) {
            val now = System.currentTimeMillis()
            for (k in main.favorites()) {
                val item = k.substringAfter('|')
                if (shares(item) && all[item] == null) all[item] = Entry(item, k.substringBefore('|'), true, now, me)
            }
        }

        // Everyone else's.
        val mine = "$PREFIX$me.json"
        for (name in backend.list(PREFIX)) {
            if (name == mine) continue
            val text = backend.read(name) ?: continue
            val root = runCatching { JSONObject(text) }.getOrNull() ?: continue
            val arr = root.optJSONArray("entries") ?: continue
            for (i in 0 until arr.length()) {
                val e = arr.optJSONObject(i)?.let { Entry.fromJson(it) } ?: continue
                val had = all[e.item]
                all[e.item] = if (had == null) e else newer(had, e)
            }
        }

        // My List here, as the merged entries say.
        val present = main.favorites().map { it.substringAfter('|') }.toSet()
        val known = sources.map { it.id }.toSet()
        val fallback = sources.firstOrNull { it.kind == TvSource.Kind.XTREAM }?.id
        val add = HashSet<String>()
        val remove = HashSet<String>()
        for (e in all.values) {
            if (e.on && e.item !in present) {
                val src = e.source.takeIf { it in known } ?: fallback ?: continue
                add.add("$src|${e.item}")
            } else if (!e.on && e.item in present) {
                remove.add(e.item)
            }
        }
        if (add.isNotEmpty() || remove.isNotEmpty()) main.applyRemote(add, remove)

        save(all)
        // Drop the notes taken in above; a toggle made meanwhile waits for next time.
        val left = runCatching { JSONObject(main.rawPrefs.getString(CHANGES, null) ?: "{}") }.getOrDefault(JSONObject())
        for (item in notes.keys()) {
            if (left.optJSONObject(item)?.optLong("at") == notes.optJSONObject(item)?.optLong("at")) left.remove(item)
        }
        main.rawPrefs.edit().putString(CHANGES, left.toString()).apply()
        state.edit().putBoolean("seeded", true).apply()

        // This device's file: the decisions last made here.
        val own = JSONArray()
        all.values.filter { it.device == me }.forEach { own.put(it.toJson()) }
        backend.write(mine, JSONObject()
            .put("version", 1).put("device", me).put("label", label)
            .put("written", System.currentTimeMillis()).put("entries", own).toString())
        return add.size + remove.size
    }
}
