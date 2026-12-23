package io.tapper.core.playback

import io.tapper.core.model.Channel
import io.tapper.core.model.ContentKind

/**
 * The pure half of playback failover: deciding which other channels show the
 * same thing, and finding the same channel on a different login. The player
 * (Fire TV TapperPlayer) owns the order and the retries:
 *
 *  1. The channel that was picked, a few times (and any backup feeds the
 *     playlist lists for it).
 *  2. Other channels on the same login showing the same thing
 *     ([sameContent]) - "ESPN HD" when "ESPN" won't open.
 *  3. The channel that was picked, on another login ([onOtherLogin], or
 *     [swapXtreamLogin] when both logins are with the same provider).
 */
object Failover {

    /** Quality and copy markers providers tack onto channel names. */
    private val noiseWords = setOf(
        "hd", "fhd", "uhd", "sd", "4k", "8k", "hq", "lq", "hevc", "h264", "h265", "x265",
        "1080", "1080p", "1080i", "720", "720p", "480p", "50fps", "60fps", "fps",
        "backup", "bk", "alt",
    )

    /** "US: ESPN HD", "|US| ESPN FHD", "[US] ESPN (Backup)" -> "us espn".
     *  A two-to-three letter prefix before ':' or between bars/brackets is
     *  a country tag and kept as a word, so "UK: Sky News" and
     *  "US: Sky News" stay apart. */
    fun baseName(name: String): String {
        val words = name.lowercase()
            .replace('&', ' ')
            .replace(Regex("[^\\p{L}\\p{N}]+"), " ")
            .trim()
            .split(' ')
            .filter { it.isNotEmpty() && it !in noiseWords }
        return words.joinToString(" ")
    }

    /**
     * Other channels on [original]'s login showing the same thing, best match
     * first: the same guide id, then the same name once quality markers are
     * dropped. Live channels only - a film has nothing "showing".
     */
    fun sameContent(original: Channel, pool: List<Channel>, limit: Int = 3): List<Channel> {
        if (original.kind != ContentKind.LIVE) return emptyList()
        val epg = original.epgChannelId?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
        val base = baseName(original.name).takeIf { it.isNotEmpty() }
        if (epg == null && base == null) return emptyList()
        val byGuide = ArrayList<Channel>()
        val byName = ArrayList<Channel>()
        for (c in pool) {
            if (c.id == original.id || c.sourceId != original.sourceId) continue
            if (c.kind != ContentKind.LIVE || c.streams.isEmpty()) continue
            if (c.streams.map { it.url } == original.streams.map { it.url }) continue
            val cEpg = c.epgChannelId?.trim()?.lowercase()
            when {
                epg != null && cEpg == epg -> byGuide += c
                base != null && baseName(c.name) == base -> byName += c
            }
        }
        return (byGuide + byName).distinctBy { it.id }.take(limit)
    }

    /**
     * [original] in another login's channel list, or null. The same stream
     * id is trusted only when the names agree too (two providers can use the
     * same number for different channels); then the same guide id; then the
     * same name.
     */
    fun onOtherLogin(original: Channel, pool: List<Channel>): Channel? {
        val candidates = pool.filter { it.kind == original.kind && it.streams.isNotEmpty() && it.sourceId != original.sourceId }
        if (candidates.isEmpty()) return null
        val base = baseName(original.name)
        val streamId = original.streams.firstOrNull()?.url?.let(::streamId)
        if (streamId != null) {
            candidates.firstOrNull { c ->
                c.streams.firstOrNull()?.url?.let(::streamId) == streamId && baseName(c.name) == base
            }?.let { return it }
        }
        if (original.kind == ContentKind.LIVE) {
            original.epgChannelId?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }?.let { epg ->
                candidates.firstOrNull { it.epgChannelId?.trim()?.lowercase() == epg && baseName(it.name) == base }
                    ?.let { return it }
                candidates.firstOrNull { it.epgChannelId?.trim()?.lowercase() == epg }?.let { return it }
            }
        }
        if (base.isEmpty()) return null
        return candidates.firstOrNull { baseName(it.name) == base }
    }

    /** The provider's id for a stream: the last path segment without its
     *  extension ("…/live/u/p/1234.ts" -> "1234"). */
    fun streamId(url: String): String? =
        url.substringBefore('?').substringAfterLast('/').substringBeforeLast('.').takeIf { it.isNotEmpty() }

    private val xtreamKinds = setOf("live", "movie", "series")

    /**
     * Rewrites an Xtream stream address from one login to another on the same
     * provider: `{fromBase}/live/{user}/{pass}/123.ts` becomes
     * `{toBase}/live/{user2}/{pass2}/123.ts`. User names and passwords are
     * passed already URL-encoded, exactly as they appear in addresses. Null
     * when [url] isn't an address of the first login.
     */
    fun swapXtreamLogin(
        url: String,
        fromBase: String, fromUser: String, fromPass: String,
        toBase: String, toUser: String, toPass: String,
    ): String? {
        val from = fromBase.trim().trimEnd('/')
        if (!url.startsWith("$from/")) return null
        val parts = url.removePrefix("$from/").split('/')
        if (parts.size < 4 || parts[0] !in xtreamKinds) return null
        if (parts[1] != fromUser || parts[2] != fromPass) return null
        val rest = parts.drop(3).joinToString("/")
        return "${toBase.trim().trimEnd('/')}/${parts[0]}/$toUser/$toPass/$rest"
    }

    /** "http://Host.com:8080/" and "http://host.com:8080" are one provider. */
    fun sameHost(a: String, b: String): Boolean =
        a.trim().trimEnd('/').lowercase() == b.trim().trimEnd('/').lowercase()

    /**
     * What favorites and pins are filed under for an Xtream login: its
     * provider, not the login. Two logins at one address carry the same
     * channel, movie and show ids, so whatever is saved on one is there on
     * the other. "http://Host.com:80/" and "https://host.com" are one provider.
     */
    fun providerKey(location: String): String {
        val host = location.trim().lowercase()
            .substringAfter("://").substringBefore('/')
            .removeSuffix(":80").removeSuffix(":443")
        return "xtream:$host"
    }
}
