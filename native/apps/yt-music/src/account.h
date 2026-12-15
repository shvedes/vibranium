#pragma once

#include <QNetworkRequest>

// Google account session (HANDOFF.md WP-12): cookie intake and
// validation, SAPISIDHASH request signing, session-probe
// classification, and the signed-in session state. This module owns
// the identity; the provider applies the signing helpers in its
// request builder, and the service owns IPC and wiring.
//
// The cookie is a full Google session credential: it is never echoed
// back, logged, or written anywhere except the Secret Service (see
// secretstore.h). accountHash is a truncated SHA-1 fingerprint of the
// SAPISID used as a cache namespace and dedupe key, never the cookie.

#include "http.h"
#include "secretstore.h"

#include <QByteArray>
#include <QJsonObject>
#include <QList>
#include <QObject>
#include <QPair>
#include <QString>
#include <QTimer>

#include <memory>
#include <optional>

namespace vb::ytmusic {

// A validated cookie header, split for signing. sapisid3p is empty
// when the __Secure-3PAPISID cookie is absent.
struct ParsedCookie {
    QByteArray cookie; // full raw Cookie header bytes
    QByteArray sapisid; // SAPISID cookie value
    QByteArray sapisid3p; // __Secure-3PAPISID cookie value (may be empty)
};

// Validates a pasted Cookie header and extracts the SAPISID values.
// Valid iff the UTF-8 size is at most 16 KiB, there is no CR or LF,
// and a SAPISID= or __Secure-3PAPISID= cookie with a non-empty value
// is present. Values run up to the next ';' or the end of the header.
// The full header is kept as `cookie` for sending verbatim.
std::optional<ParsedCookie> parseCookieHeader(const QString &raw);

// SAPISIDHASH signing (PROVIDER-RESEARCH.md section 1.3):
//   Authorization: SAPISIDHASH <unix_ts>_<sha1(ts + " " + SAPISID + " " + origin)>
// origin is "https://music.youtube.com" for Music requests. The
// 1P/3P variants follow the same formula with the SAPISID1PHASH /
// SAPISID3PHASH labels and their cookie values; this module provides
// the base form, which the request builder calls per request.
QString sapisidHashHex(qint64 ts, const QByteArray &sapisid, const QString &origin);
QString authorizationHeader(qint64 ts, const QByteArray &sapisid, const QString &origin);

// Cache/dedupe namespace for an account: the first 16 hex characters
// of sha1(sapisid). Pure and deterministic; never a credential.
QString accountHashFor(const QByteArray &sapisid);

// Verdict of the session probe (browse VLLM, see HANDOFF.md WP-12).
enum class SessionProbe { SignedIn, SignedOut, Unknown };

// Classifies a browse VLLM response. Rule, in order:
//   1. SignedIn when a musicPlaylistShelfRenderer object anywhere in
//      the response (recursive search) has a non-empty contents or
//      items array: rows in the liked-songs shelf mean the session
//      is personal.
//   2. SignedOut when the response says not logged in, either as a
//      "logged_in" key with string value "0" anywhere (recursively),
//      as a service-tracking param {key: "logged_in", value: "0"},
//      or as an explicit signInEndpoint (the sign-in prompt) anywhere.
//      A bare "Sign in" button label is NOT enough: it is weak,
//      localizable evidence and appears in chrome that does not
//      decide the session. Only the explicit signals above count.
//   3. SignedIn when the response's own logged_in flag is "1" (key
//      or tracking param): Google served this signed probe request
//      as signed in, even when the shelf renders empty (an
//      emptyState shelf carrying no contents array at all — the
//      live shape behind the 2026-12-15 "verification-failed"
//      reports). Explicit signed-out signals in rule 2 win over a
//      stray "1" in contradictory shapes.
//   4. Unknown otherwise (empty tabs, transient answers): the caller
//      keeps the session and may retry later.
SessionProbe classifySessionProbe(const QJsonObject &browseResponse);

// Secret-free shape evidence about a probe response, for diagnostics
// when the verdict is Unknown (renderer/key names and counts only —
// never values beyond the logged_in 0/1 flags, never body text).
struct SessionProbeHints {
    int shelfCount = 0; // musicPlaylistShelfRenderer objects found
    int shelfMaxArray = 0; // largest array directly inside any shelf renderer
    QString shelfKeys; // sorted union of shelf renderer keys, comma-joined
    bool loggedIn1 = false; // logged_in:"1" (key or tracking pair)
    bool loggedIn0 = false; // logged_in:"0" (key or tracking pair)
    bool signInEndpoint = false; // exact signInEndpoint key anywhere
    bool visitorData = false; // non-empty visitorData string anywhere
};

SessionProbeHints probeHints(const QJsonObject &browseResponse);

// Immutable session snapshot handed to the provider. generation is
// monotonic per AccountManager and fences late completions: a result
// stamped with an older generation must be dropped by the caller.
struct AccountSession {
    QByteArray cookie;
    QByteArray sapisid;
    QByteArray sapisid3p; // may be empty
    QString accountHash;
    quint64 generation = 0;
};

// Credential headers for a signed metadata request, as raw
// (name, value) pairs for the caller to apply generically. The
// header literals live only here (account.cpp) so the playback path
// files never name credential headers at all; the provider decides
// WHEN they apply (WEB_REMIX metadata only) and this helper decides
// WHAT they are. Values are secrets: never log or echo them. The
// base signing label is always used; when only the 3P cookie is
// present its value is the signing input (the 1P/3P label variants
// are deliberately not sent).
QList<QPair<QByteArray, QByteArray>> signingHeaders(const AccountSession &session, qint64 ts,
                                                    const QString &origin);

// Single owner of the signed-in identity (main thread). Does no HTTP
// itself: signIn only validates and stores, and the integration runs
// the probe (browse VLLM) and reports it back via setVerification().
class AccountManager : public QObject {
    Q_OBJECT
public:
    enum class State { SignedOut, Verifying, SignedIn, Invalid };

    explicit AccountManager(QObject *parent = nullptr);

    // Validates rawCookie (see parseCookieHeader). On failure returns
    // false, sets *errorCode to "invalid-cookie" (when given), and
    // leaves any existing session untouched. On success the session
    // is stored with a fresh generation, the state becomes Verifying,
    // and the cookie is persisted through SecretStore when available
    // (a persistence failure does not fail sign-in: the session then
    // lives for this process only).
    bool signIn(const QString &rawCookie, QString *errorCode = nullptr);

    // Applies a probe verdict. SignedIn -> SignedIn state (reason
    // cleared). SignedOut -> Invalid state with reason "signed-out":
    // the session is retained (so the user can see and replace it) but
    // flagged invalid, and its generation is bumped so late
    // completions are fenced. Unknown never changes the state: while
    // Verifying it records reason "verification-unknown" (the service
    // retries bounded times, then failVerification), while SignedIn
    // (a periodic check) it is ignored entirely. With no session,
    // every verdict is ignored.
    void setVerification(SessionProbe probe);

    // Ends a Verifying episode without a verdict (probe retries
    // exhausted, or the verification deadline passed): Invalid state
    // with the given secret-free reason ("verification-failed" /
    // "verification-timeout"), generation bumped like SignedOut. A
    // no-op unless the current state is Verifying, so a late deadline
    // can never demote a signed-in session.
    void failVerification(const QString &reason);

    // Why the current session state is what it is, secret-free and
    // safe to publish: "" (signed out / verifying / signed in),
    // "signed-out", "verification-unknown" (transient, while
    // verifying), "verification-failed", "verification-timeout".
    QString reason() const { return _reason; }

    // Clears the session, bumps the generation, erases the persisted
    // secret, and returns to SignedOut.
    void signOut();
    // Session rotation (WP-30): the server sent updated values for some of
    // the session's cookies. Only names already in the session are taken
    // (never new tracking cookies); malformed values are ignored. The
    // stored secret is updated; emits sessionRefreshed (not
    // sessionChanged: this is the same sign-in, nothing is refetched).
    // Returns the number of values that changed.
    int mergeSessionUpdates(const QList<QPair<QByteArray, QByteArray>> &updates);
    quint64 refreshCount() const { return _refreshes; }
    qint64 lastRefreshMs() const { return _lastRefreshMs; }
    qint64 signedInSinceMs() const { return _signedInSinceMs; }

    State state() const;
    QString stateName() const; // signedOut | verifying | signedIn | invalid

    // Current snapshot, or null when signed out. The snapshot is
    // immutable; sign-in, sign-out and invalidation replace it.
    std::shared_ptr<const AccountSession> session() const;

    // True when no Secret Service is available, i.e. a signed-in
    // session survives only for this process.
    bool persistenceIsSessionOnly() const;

    // Loads a persisted cookie at startup: parse -> session with the
    // state Verifying (the integration verifies once per start). A
    // stored value that no longer parses is erased. No-op when the
    // Secret Service is unavailable or holds nothing.
    void loadPersisted();

signals:
    // Emitted on every session or state change; integrators read
    // session() and state().
    void sessionChanged();
    void sessionRefreshed();

private:
    SecretStore _secrets;
    std::shared_ptr<const AccountSession> _session;
    State _state = State::SignedOut;
    QString _reason; // secret-free failure reason (see reason())
    quint64 _generation = 0;
    quint64 _refreshes = 0;
    qint64 _lastRefreshMs = 0;
    qint64 _signedInSinceMs = 0;
};

// Signed-session renewal (HANDOFF.md WP-31). Google keeps one part of a
// session short-lived (`__Secure-*PSIDTS`) and browsers renew it by
// calling accounts.google.com/RotateCookies while a tab is open. A pasted
// session copy lapses without that, so the rotator does what the browser
// does, for the user's own session only:
//   - rotate after sign-in / restore, then every ~10 min while the app runs;
//   - on failure back off 10 → 20 → 40 min … (max 6 h), so a dead session
//     is never hammered;
//   - rescue(): one immediate rotation, used before a "signed out" verdict
//     is accepted (a lapsed PSIDTS with a still-valid PSID is renewable).
// Rotated values go through AccountManager::mergeSessionUpdates (only
// names already in the session). VB_YT_MUSIC_ACCOUNTS_BASE overrides the
// endpoint base for tests.
class SessionRotator : public QObject {
    Q_OBJECT
public:
    SessionRotator(AccountManager *account, HttpScheduler *http, QObject *parent = nullptr);
    // (Re)arms the schedule for the current session: rotate soon, then
    // periodically. Stops when there is no session.
    void sessionChanged();
    // One immediate attempt; `done(renewed)` reports whether any session
    // value changed. Coalesces with an attempt in flight.
    void rescue(std::function<void(bool)> done);
    QJsonObject diagnostics() const;

    static constexpr qint64 kIntervalMs = 10 * 60 * 1000;
    static constexpr qint64 kMaxBackoffMs = 6 * 60 * 60 * 1000;

private:
    void rotate();
    void finished(const HttpResult &result);
    void scheduleNext(qint64 delayMs);

    AccountManager *_account;
    HttpScheduler *_http;
    QTimer _timer;
    quint64 _inFlight = 0;
    QList<std::function<void(bool)>> _waiters;
    int _failures = 0;
    quint64 _attempts = 0;
    quint64 _renewals = 0;
    qint64 _lastAttemptMs = 0;
    qint64 _lastRenewalMs = 0;
    QString _lastResult;
};

// Marks a signed request so the network layer neither loads nor stores
// jar cookies for it: it carries exactly the user's pasted session, never
// mixed with the anonymous session's state (which is reset on media
// refusals, WP-27). The only place this concern is named (playback-path
// files never mention credential mechanics; see the static guard).
void isolateSignedRequest(QNetworkRequest &request);

} // namespace vb::ytmusic
