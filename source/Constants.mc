using Toybox.Application;

// ---------------------------------------------------------------------------
// Application.Storage keys (object store). These hold app STATE (not user
// settings). Storage (not Properties) because these are code-managed and a
// sync/background process CAN write Storage but NOT Properties.
//
// SIZE MATTERS HERE - this layout exists because the first design stored one
// dictionary entry PER CHUNK in a single Storage value ({ "itemId:idx" =>
// 9-field dict }), and a long audiobook (The Algebraist: 19.4h = 389 chunks)
// made that value large enough that Storage.setValue() died with a FATAL,
// UNCATCHABLE "Out Of Memory Error" - reproduced in the simulator against
// this exact device profile (fenix8solar51mm), which gives an
// audioContentProvider app only 512KB. On the watch that crash surfaces as
// the native "Media Error Occurred" dialog + app exit. Storage values are
// also hard-limited to 32KB each (SDK-documented). So: everything below is
// O(books), never O(chunks) - chunk boundaries are DERIVED via the Chunks
// module, and per-chunk refIds live in one small per-book value.
// ---------------------------------------------------------------------------
module Store {
    // Durable state always takes priority over optional artwork. The SDK
    // reports heap space, not remaining object-store capacity. On a full
    // store, reclaim the covers and retry once. Propagate all other failures.
    function put(key, value) {
        try {
            Application.Storage.setValue(key, value);
        } catch (e instanceof Toybox.Lang.StorageFullException) {
            if (!BookStore.clearArt()) { throw e; }
            Application.Storage.setValue(key, value);
        }
    }

    // Clear everything a version change invalidates: downloads, queued jobs and
    // podcast ownership of episodes that are no longer on the watch. The login,
    // proxy header, listening progress (it may not have reached ABS yet), podcast
    // subscriptions and "Keep on watch" books are not shape-versioned, so they
    // are carried across.
    function wipeDownloads() {
        var keys = [SERVER, TOKEN, PROXY_NAME, PROXY_VALUE, PROGRESS, FinishedBooks.EXEMPT,
            PodcastSettings.INDEX, PodcastSettings.SCOPE, PodcastSettings.EPOCH];
        var shows = PodcastSettings.rawList();
        for (var i = 0; i < shows.size(); ++i) { keys.add(PodcastSettings.key(shows[i])); }
        var values = [];
        for (var i = 0; i < keys.size(); ++i) { values.add(Application.Storage.getValue(keys[i])); }
        Application.Storage.clearValues();
        for (var i = 0; i < keys.size(); ++i) {
            if (values[i] != null) { put(keys[i], values[i]); }
        }
    }

    // Queued download jobs live in JobStore (one job per key + a small
    // index) - O(files) inos/durs arrays per job must not share one value.
    // ALWAYS read queue state fresh per event, never held across events: a
    // long-lived in-memory snapshot persisted wholesale silently clobbers
    // queue writes made while a (background) sync is running.
    //
    // [ itemId, ... ] - books queued for DELETION (whole books only; the UI
    // has no per-chunk delete).
    const DELETE_LIST = "deleteList";
    // [ itemId, ... ] - books with downloaded chunks (index for the menu).
    const BOOK_INDEX  = "bookIndex";
    const APP_VERSION = "appVersion";  // Number, see Versions
    const SERVER      = "absServer";   // server URL saved by on-watch login
    const TOKEN       = "absToken";    // bearer token saved by on-watch login
    // Optional reverse-proxy credential, set on-watch (see ProxyHeader.mc).
    // A proxy in front of the sidecar can require this header before it
    // forwards anything, so the sidecar can be exposed without being open to
    // the internet. Both are needed for the header to be sent.
    // NOTE: these MUST survive the version-change wipe in WatchShelfApp - a
    // user behind a proxy who lost them could not reach the server to re-enter
    // them, which is a lockout, not an inconvenience.
    const PROXY_NAME  = "proxyHdrName";
    const PROXY_VALUE = "proxyHdrValue";

    // Two-way play-progress state, O(books): one small dictionary keyed by
    // itemId (never per-chunk - see the OOM post-mortem above). See Progress.mc
    // for the value shape and the last-write-wins merge.
    const PROGRESS    = "prog";
    // One-shot flag: the user tapped "Sync now". Makes isSyncNeeded() true for
    // exactly one sync (onStartSync deletes it immediately), so an on-demand
    // progress exchange runs even when no download/delete is queued - WITHOUT
    // leaving isSyncNeeded() permanently true (which the OS would turn into
    // endless no-op syncs).
    const FORCE_SYNC  = "forceSync";
    // Last foreground-readable download failure. Some device firmware renders
    // only the native "Transfer failed" heading and drops the descriptive
    // string passed to notifySyncComplete(), so keep the same detail here for
    // DownloadedMenu -> "Last sync failed".
    const LAST_SYNC_ERROR = "syncError";
    // Diagnostic for issue #61: how often a server position has displaced an
    // UNFLUSHED local listen, plus the shape of the last one. Absent until it
    // actually happens, and O(1) - a count and three numbers, never a list.
    const MERGE_CONFLICT  = "mergeConflict";
    // What the most recent sync run actually did, for DownloadedMenu -> "Last
    // sync" (see LastSync in SyncDelegate.mc). One small dictionary of numbers,
    // replaced by each run and never grown by it - O(1) like the two above.
    const LAST_SYNC       = "lastSync";
    // { itemId => hours to keep ahead }, for books that have it set (DownloadWindow.mc).
    const AHEAD_HOURS     = "aheadHours";
}

// ---------------------------------------------------------------------------
// Application.Properties keys. These are USER-EDITABLE in Garmin Connect Mobile
// / Garmin Express and MUST be declared in resources/settings/properties.xml.
// Properties.getValue throws InvalidKeyException for an undeclared key.
// ---------------------------------------------------------------------------
module Settings {
    const SERVER_URL  = "absServerUrl";  // the sidecar's public URL (no trailing slash)
    const API_KEY     = "absApiKey";     // ABS long-lived API key, used as Bearer token
    const PROXY_NAME  = "absProxyHeader";  // e.g. "X-Client-Authentication"
    const PROXY_VALUE = "absProxySecret";  // the shared secret the proxy checks
    const SLEEP_MINUTES = "sleepMinutes";  // sleep timer, 0 = off (SleepTimer.mc)
    const REMOVE_FINISHED = "removeFinishedBooks";  // Boolean (FinishedBooks.mc)
}

// Bump `current` whenever the stored data shape changes so stale caches reset.
module Versions {
    enum {
        V1 = 0,
        V2 = 1,  // per-chunk SYNC_LIST/TRACKS dicts -> per-book jobs + BookStore
        V3 = 2,  // single SYNC_JOBS dict -> JobStore (one job per key + index)
        V4 = 3,  // chunk format ADTS -> real M4A container (the native player
                 // derives track duration by parsing the cached file; raw ADTS
                 // has none, so no time indicator). Old cached chunks are the
                 // wrong format and must re-download - the version-change wipe
                 // in WatchShelfApp handles that.
        V5 = 4   // chunks stored in slots numbered from the start of the book
                 // (64 per page) instead of pages local to a per-book "first",
                 // and no 15 s chunk 0, so every chunk boundary in a book's
                 // first file moved. Old records and cached chunks no longer
                 // match either; every book must re-download.
    }
    const current = V5;
    // Visible build tag - bump every build so we can confirm on-watch which
    // build is actually running (the MTP transfer is unreliable). `current` is
    // deliberately NOT bumped alongside it unless a STORED SHAPE changed, since
    // bumping it wipes Storage and forces every downloaded book to re-download.
    // b35 left it alone because tail-only metadata and finished progress only
    // append optional fields with legacy defaults. b36 likewise: the proxy
    // header added NEW Storage keys rather than changing any existing value's
    // shape. b37 adds per-book "speed" to BookStore metadata, which is also
    // additive - a book recorded before b37 has no speed key, normalize(null)
    // returns 100, and its chunks really were encoded at 1.0x, so they stay
    // valid and must NOT be wiped. b38 adds alt/altFirst/active for the second
    // playback-speed encoding: also additive, and the PRIMARY slot deliberately
    // keeps the original page keys, so every existing record reads correctly
    // with no migration at all. b39 changes no stored shape at all - it only
    // adds a first-run setup chooser and wires up settings prompts. b40 changes
    // no stored shape either - it only adds the "Made in Australia" menu row.
    // b41 makes that row text-only to avoid a firmware-side startup crash.
    // b43 lets a manual job carry the optional "retryAt" automatic jobs already
    // had: additive, and a job without it reads as not paused.
    // b44 adds the LAST_SYNC key: a new key, with no existing value changing shape.
    // b45 deletes a book in batches across sync events; no stored shape changes.
    // b46 adds the media cache size to a storage-full error; no stored shape changes.
    // b47 asks before downloading a book that won't fit in the music cache; no stored shape changes.
    // b48 builds a many-file book's playlist in one pass and reads playback
    // progress facts from that playlist; no stored shape changes.
    // b49 restores foreground player art with the original per-book key.
    // b50 adds the finishedExempt and finishedRetry keys for removing finished
    // books; no existing value changes shape.
    // b51 ships V5: downloads are wiped once. Unsent progress also gains an
    // optional fifth field, syncedAt; entries without it stay valid.
    // b52 starts downloads 10 minutes before the position and saves a skip back
    // made right after Resume; no stored shape changes.
    const tag = "b52";
}
