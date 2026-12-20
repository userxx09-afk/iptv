package io.tapper.firetv.player

import io.tapper.core.model.Channel
import io.tapper.core.playback.Failover
import io.tapper.firetv.TapperApp
import io.tapper.firetv.data.TvSource
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.net.URLEncoder

/**
 * Where [TapperPlayer] looks once the channel that was picked won't play:
 * other channels on the same login showing the same thing, then the same
 * channel on the household's other logins. Also writes what happened to the
 * Settings error log, so a switch can be checked on the TV afterwards.
 */
interface FailoverSource {
    /** Step 2: other channels on [channel]'s login showing the same thing. */
    fun sameContent(channel: Channel): List<Channel>

    /** Step 3: [channel] on each other login, best first. */
    suspend fun otherLogins(channel: Channel): List<Channel>

    /** The login's name as it shows in Settings > Sources. */
    fun loginName(sourceId: String): String

    fun log(message: String)
}

class PlaybackFailover(
    private val app: TapperApp,
    /** The channel lists loaded right now (the main source and any shown alongside). */
    private val loadedChannels: () -> List<Channel>,
) : FailoverSource {

    override fun sameContent(channel: Channel): List<Channel> =
        Failover.sameContent(channel, loadedChannels())

    override suspend fun otherLogins(channel: Channel): List<Channel> = withContext(Dispatchers.IO) {
        val sources = app.sourceStore.all()
        val from = sources.firstOrNull { it.id == channel.sourceId } ?: return@withContext emptyList()
        if (!isLogin(from)) return@withContext emptyList()
        val loaded = loadedChannels()
        sources.filter { it.id != from.id && isLogin(it) }.mapNotNull { other ->
            runCatching { onLogin(channel, from, other, loaded) }.getOrNull()
        }
    }

    /** A login is a paid account: an Xtream source, or an M3U the user added.
     *  The free playlists aren't logins and are never switched to. */
    private fun isLogin(s: TvSource) =
        !s.builtIn && (s.kind == TvSource.Kind.XTREAM || s.kind == TvSource.Kind.M3U)

    private fun onLogin(channel: Channel, from: TvSource, to: TvSource, loaded: List<Channel>): Channel? {
        // Its channel list, when it's loaded now or was saved on an earlier load.
        val pool = loaded.filter { it.sourceId == to.id }.ifEmpty { app.repository.savedChannels(to).orEmpty() }
        Failover.onOtherLogin(channel, pool)?.let { return it }

        // Never loaded here, but the same provider: the same channel ids work
        // with the other username and password.
        if (from.kind != TvSource.Kind.XTREAM || to.kind != TvSource.Kind.XTREAM) return null
        if (!Failover.sameHost(from.location, to.location)) return null
        val (u1, p1) = app.vault.get(from.id) ?: return null
        val (u2, p2) = app.vault.get(to.id) ?: return null
        val streams = channel.streams.mapNotNull { s ->
            Failover.swapXtreamLogin(s.url, from.location, enc(u1), enc(p1), to.location, enc(u2), enc(p2))
                ?.let { s.copy(url = it) }
        }
        if (streams.isEmpty()) return null
        return channel.copy(sourceId = to.id, streams = streams)
    }

    private fun enc(s: String) = URLEncoder.encode(s, "UTF-8")

    override fun loginName(sourceId: String): String =
        app.sourceStore.all().firstOrNull { it.id == sourceId }?.name ?: sourceId

    override fun log(message: String) = app.logEvent("PLAYBACK", message)
}
