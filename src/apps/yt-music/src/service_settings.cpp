#include "service.h"

#include "service_internal.h"

#include <QDir>

// Settings, maintenance and replace-key cancellation commands of
// Service::handle. Frontend-owned UI preferences are persisted opaquely;
// backend-owned keys go through applySettings.

namespace vb::ytmusic {

std::optional<vb::ipc::Reply> Service::handleSettingsCommands(const CommandContext &c)
{
    const QJsonObject &request = c.request;
    const QString &cmd = c.cmd;
    const QString &clientId = c.clientId;
    auto ok = [](QJsonObject result = {}) { return detail::okReply(std::move(result)); };
    auto fail = [](const QString &code, const QString &message) {
        return detail::failReply(code, message);
    };

    if (cmd == QLatin1String("settingsGet")) {
        QJsonObject out = _settings;
        out.insert(QStringLiteral("providerMode"), _providerMode);
        out.insert(QStringLiteral("audioMode"), _audioMode);
        out.insert(QStringLiteral("ipFamily"), _http.ipFamily());
        out.insert(QStringLiteral("qualityPolicy"),
                   _settings.value(QStringLiteral("qualityPolicy")).toString(QStringLiteral("default")));
        out.insert(QStringLiteral("downloadDir"), _downloads.downloadDir());
        out.insert(QStringLiteral("downloadQuality"),
                   _settings.value(QStringLiteral("downloadQuality")).toString(QStringLiteral("best")));
        out.insert(QStringLiteral("downloadLyrics"),
                   _settings.value(QStringLiteral("downloadLyrics")).toBool(true));
        out.insert(QStringLiteral("downloadConcurrency"),
                   _settings.value(QStringLiteral("downloadConcurrency")).toInt(2));
        out.insert(QStringLiteral("songsOnly"), _settings.value(QStringLiteral("songsOnly")).toBool(false));
        out.insert(QStringLiteral("signedPlayback"), _settings.value(QStringLiteral("signedPlayback")).toBool(false));
        out.insert(QStringLiteral("endlessPlayback"), _endlessPlayback);
        out.insert(QStringLiteral("lyricsSidecar"), _settings.value(QStringLiteral("lyricsSidecar")).toBool(false));
        out.insert(QStringLiteral("trackCacheMiB"), _settings.value(QStringLiteral("trackCacheMiB")).toInt(detail::defaultTrackCacheMiB()));
        out.insert(QStringLiteral("crossfadeSec"), _playback.crossfadeSec());
        out.insert(QStringLiteral("lyricsAuto"),
                   _settings.value(QStringLiteral("lyricsAuto")).toBool(true));
        out.insert(QStringLiteral("discordPresence"), _settings.value(QStringLiteral("discordPresence")).toBool());
        out.insert(QStringLiteral("authenticated"), accountVerified());
        out.insert(QStringLiteral("account"), accountJson());
        if (_provider)
            out.insert(QStringLiteral("capabilities"), _provider->capabilities().toJson());
        return ok(out);
    }
    if (cmd == QLatin1String("settingsSet")) {
        const QString skey = request.value(QStringLiteral("key")).toString();
        const QJsonValue sval = request.value(QStringLiteral("value"));
        if (skey == QLatin1String("providerMode")) {
            const QString mode = sval.toString();
            if (mode != QLatin1String("fixture") && mode != QLatin1String("innertube"))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("providerMode must be fixture or innertube."));
            _settings.insert(skey, mode);
            applySettings(_settings);
            if (!_changedTimer.isActive())
                _changedTimer.start();
           
        } else if (skey == QLatin1String("ipFamily")) {
            const QString family = sval.toString();
            if (family != QLatin1String("automatic") && family != QLatin1String("ipv4")
                && family != QLatin1String("ipv6"))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("Connection type must be Automatic, IPv4, or IPv6."));
            if (!applyIpFamily(family))
                return fail(QStringLiteral("network"), QStringLiteral("Could not switch the connection type."));
            _settings.insert(skey, family);
        } else if (skey == QLatin1String("audioMode")) {
            const QString mode = sval.toString();
            if (mode != QLatin1String("pipewire") && mode != QLatin1String("null")
                && mode != QLatin1String("null-fast"))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("unknown audioMode."));
            _settings.insert(skey, mode);
            applySettings(_settings);
            if (!_changedTimer.isActive())
                _changedTimer.start();
        } else if (skey == QLatin1String("qualityPolicy")) {
            const QString mode = sval.toString();
            if (mode != QLatin1String("default") && mode != QLatin1String("bandwidth-conscious"))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("qualityPolicy must be default or bandwidth-conscious."));
            _settings.insert(skey, mode);
            applySettings(_settings);
        } else if (skey == QLatin1String("trayEnabled")) {
            _settings.insert(skey, sval.toBool());
            applySettings(_settings);
        } else if (skey == QLatin1String("downloadDir")) {
            const QString dir = sval.toString();
            if (!sval.isString() || dir.isEmpty() || !QDir::isAbsolutePath(dir))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("downloadDir must be an absolute path."));
            _settings.insert(skey, dir);
            applySettings(_settings);
        } else if (skey == QLatin1String("downloadQuality")) {
            const QString mode = sval.toString();
            if (mode != QLatin1String("best") && mode != QLatin1String("bandwidth-conscious"))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("downloadQuality must be best or bandwidth-conscious."));
            _settings.insert(skey, mode);
            applySettings(_settings);
        } else if (skey == QLatin1String("downloadLyrics")) {
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("downloadLyrics must be a boolean."));
            _settings.insert(skey, sval.toBool());
            applySettings(_settings);
        } else if (skey == QLatin1String("lyricsSidecar")) {
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"), QStringLiteral("lyricsSidecar must be a boolean."));
            _settings.insert(skey, sval.toBool());
            applySettings(_settings);
        } else if (skey == QLatin1String("songsOnly") || skey == QLatin1String("endlessPlayback")) {
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("%1 must be a boolean.").arg(skey));
            _settings.insert(skey, sval.toBool());
            applySettings(_settings);
        } else if (skey == QLatin1String("signedPlayback")) {
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("signedPlayback must be a boolean."));
            const bool changed = _settings.value(skey).toBool(false) != sval.toBool();
            _settings.insert(skey, sval.toBool());
            applySettings(_settings);
            if (changed) {
                // Enabling the setting during an age-restricted error is
                // the same standing approval as having it on first: retry
                // through the signed profile now.
                if (sval.toBool()
                    && _playback.errorCode() == QLatin1String("age-restricted")
                    && accountVerified() && _provider
                    && _provider->capabilities().authenticatedPlayback)
                    _playback.retryCurrentSigned();
                publishSoon();
            }
        } else if (skey == QLatin1String("crossfadeSec")) {
            // Slider value in seconds, kept to one decimal; 0 turns it off.
            const double value = sval.toDouble(-1);
            if (!sval.isDouble() || !std::isfinite(value) || value < 0 || value > 12)
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("crossfadeSec must be a number of seconds from 0 (off) to 12."));
            _settings.insert(skey, std::round(value * 10.0) / 10.0);
            applySettings(_settings);
        } else if (skey == QLatin1String("trackCacheMiB")) {
            const double value = sval.toDouble(-1);
            if (!sval.isDouble() || value < 0 || value > 16384 || value != int(value))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("trackCacheMiB must be an integer from 0 (off) to 16384."));
            _settings.insert(skey, int(value));
            applySettings(_settings);
        } else if (skey == QLatin1String("downloadConcurrency")) {
            const double value = sval.toDouble(-1);
            if (!sval.isDouble() || value < 1 || value > 4 || value != int(value))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("downloadConcurrency must be an integer from 1 to 4."));
            _settings.insert(skey, int(value));
            applySettings(_settings);
        } else if (skey == QLatin1String("lyricsAuto")) {
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("lyricsAuto must be a boolean."));
            _settings.insert(skey, sval.toBool());
            applySettings(_settings);
        } else if (skey == QLatin1String("discordPresence")) {
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("discordPresence must be a boolean."));
            _settings.insert(skey, sval);
            applySettings(_settings);
        } else if (skey == QLatin1String("sidebarLocked")) {
            // Frontend-owned UI preference, persisted opaquely like
            // trayEnabled's storage half. applySettings reads only
            // specific keys, so it tolerates this key untouched; no
            // backend side effect is needed here.
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("sidebarLocked must be a boolean."));
            _settings.insert(skey, sval.toBool());
        } else if (skey == QLatin1String("trayHintShown")) {
            // Frontend-owned preference: the first-close hint that the
            // app keeps running in the tray is shown once.
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("trayHintShown must be a boolean."));
            _settings.insert(skey, sval.toBool());
        } else if (skey == QLatin1String("queuePanelShown")) {
            // Frontend-owned UI preference (window right panel, the
            // mpd-player pattern): persisted opaquely, boolean only.
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("queuePanelShown must be a boolean."));
            _settings.insert(skey, sval.toBool());
        } else if (skey == QLatin1String("queuePanelWidth")) {
            const double value = sval.toDouble(-1);
            if (!sval.isDouble() || value < 360 || value > 560 || value != int(value))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("queuePanelWidth must be an integer from 360 to 560."));
            _settings.insert(skey, int(value));
        } else if (skey == QLatin1String("recentSearches")) {
            // Frontend-owned search history, persisted opaquely like
            // sidebarLocked. Shape: newest first, each entry either a
            // legacy query string or a {q, t} object (query + search
            // type); kept in the shape sent, sanitized here so
            // storage stays bounded.
            if (!sval.isArray())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("recentSearches must be an array."));
            static const QStringList kRecentTypes = {
                QStringLiteral("all"), QStringLiteral("songs"),
                QStringLiteral("videos"), QStringLiteral("artists"),
                QStringLiteral("albums"), QStringLiteral("playlists")};
            QJsonArray clean;
            for (const QJsonValue &entry : sval.toArray()) {
                if (clean.size() >= 24)
                    break;
                if (entry.isString()) {
                    const QString q = entry.toString().trimmed();
                    if (!q.isEmpty())
                        clean.append(q.left(200));
                } else if (entry.isObject()) {
                    const QJsonObject obj = entry.toObject();
                    const QString q = obj.value(QStringLiteral("q")).toString().trimmed();
                    if (q.isEmpty())
                        continue;
                    QString t = obj.value(QStringLiteral("t")).toString();
                    if (!kRecentTypes.contains(t))
                        t = QStringLiteral("all");
                    clean.append(QJsonObject{{QStringLiteral("q"), q.left(200)},
                                             {QStringLiteral("t"), t}});
                }
            }
            _settings.insert(skey, clean);
        } else if (skey == QLatin1String("playedEpisodes")) {
            // Frontend-owned local "Mark as played" episode list,
            // persisted opaquely like recentSearches. Shape: newest
            // first episode ids; trimmed, deduped, capped.
            if (!sval.isArray())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("playedEpisodes must be an array."));
            QJsonArray clean;
            QStringList seen;
            for (const QJsonValue &entry : sval.toArray()) {
                if (clean.size() >= 500)
                    break;
                if (!entry.isString())
                    continue;
                const QString id = entry.toString().trimmed();
                if (id.isEmpty() || id.size() > 64 || seen.contains(id))
                    continue;
                seen.append(id);
                clean.append(id);
            }
            _settings.insert(skey, clean);
        } else {
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Unknown settings key."));
        }
        persistSettings();
        return ok({{QStringLiteral("settings"), _settings}});
    }
    if (cmd == QLatin1String("forceFetch")) {
        // Outside-the-app edits (for example a playlist added on the
        // web) leave the browse cache stale. Drop it, clear session
        // rating overrides, fetch the sidebar playlist list from the
        // network again, and tell open views to re-browse.
        ++_cacheEpoch;
        clearLikedState();
        _store.clearCaches();
        refreshLibraryPlaylists();
        const QJsonArray scopes{
            QStringLiteral("library:playlists"), QStringLiteral("library:albums"),
            QStringLiteral("library:artists"), QStringLiteral("library:subscriptions"),
            QStringLiteral("library:podcasts"), QStringLiteral("library:episodes"),
            QStringLiteral("library:newEpisodes"), QStringLiteral("library:songs"),
            QStringLiteral("library:liked"), QStringLiteral("history"),
            QStringLiteral("home")};
        broadcastEvent({{QStringLiteral("event"), QStringLiteral("libraryChanged")},
                        {QStringLiteral("command"), QStringLiteral("forceFetch")},
                        {QStringLiteral("scopes"), scopes}});
        return ok({{QStringLiteral("cleared"), true},
                   {QStringLiteral("scopes"), scopes}});
    }
    if (cmd == QLatin1String("cacheClear")) {
        ++_cacheEpoch;
        updateCurrentArtwork(QString{});
        _artwork.clear();
        _store.clearCaches();
        if (!_changedTimer.isActive())
            _changedTimer.start();
        return ok({{QStringLiteral("cleared"), true}});
    }
    if (cmd == QLatin1String("cancelRead")) {
        const QString rk = request.value(QStringLiteral("replaceKey")).toString();
        const QString pendingRead = _byReplaceKey.value(detail::clientReplaceKey(clientId, rk));
        if (!pendingRead.isEmpty())
            failPending(pendingRead, QStringLiteral("cancelled"), QStringLiteral("Cancelled by the client."));
        return ok();
    }

    return std::nullopt;
}

} // namespace vb::ytmusic
