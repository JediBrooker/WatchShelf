using Toybox.Application;
using Toybox.Media;
using Toybox.WatchUi;

// The top-level management screen: browse the library, open the downloaded
// books ("Play downloaded" -> PlayMenu, where each book offers Resume / Play
// from start / Delete), sync, log out, and bulk maintenance. The per-book list
// lives in PlayMenu now, not here. The watch's own Music widget (hold the
// music-controls button -> Music Providers -> WatchShelf) reaches the SAME
// downloaded content and is the platform-standard way into playback too.
class DownloadedMenu extends WatchUi.Menu2 {

    function initialize() {
        Menu2.initialize({ :title => titleWithSize() });

        // This "Downloaded" screen is where the audio provider first opens, so it
        // MUST lead to the books. Always show a way into the library; LibraryView
        // logs the user in first if they aren't configured yet.
        addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.browseLibrary), null, "browse", null));

        addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.podcastDownloads),
            Application.Storage.getValue("podcastStatus"), "podcasts", null));

        var index = Application.Storage.getValue(Store.BOOK_INDEX);
        if (index == null) { index = []; }

        // "Play downloaded" -> the book list (PlayMenu), where each book offers
        // Resume / Play from start / Delete. A normal tap handled in onSelect;
        // NOT Menu2's onDone() (that only fires on a CheckboxMenu, never a plain
        // Menu2, so it would be unreachable on real hardware).
        if (index.size() > 0) {
            addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.playDownloaded), null, "play", null));
        }

        // "Sync now" - force an on-demand two-way progress exchange with ABS
        // (push our listens, pull other devices'). The value at a device handoff:
        // the OS only auto-syncs on its own schedule (roughly, on the charger),
        // which won't have fired in the minute between finishing on the watch and
        // picking up in the car - and there is no wake-on-reconnect event to make
        // it instant. This is the deterministic "sync before I switch" control.
        if (AbsApi.isConfigured()) {
            addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.syncNow), null, "syncnow", null));
        }

        // Firmware on some devices shows only the native "Transfer failed"
        // heading and drops notifySyncComplete's descriptive string. Surface the
        // persisted book/part/code here so the failure remains diagnosable after
        // sync mode exits.
        var lastError = Application.Storage.getValue(Store.LAST_SYNC_ERROR);
        if (lastError != null) {
            addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.lastSyncError),
                null, "syncerror", null));
        }

        // What the last run did, including a run that hung or crashed and so
        // never got to report anything. Absent until a first sync has started.
        if (LastSync.get() != null) {
            addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.lastSync),
                null, "lastsync", null));
        }

        // Only offer to log out if actually logged in - avoids a pointless item
        // on a fresh, unconfigured install.
        if (AbsApi.isConfigured()) {
            addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.logOut), null, "logout", null));
        }

        // Progress-conflict diagnostic (issue #61). Only ever appears if a
        // server position has actually displaced unflushed local listening -
        // on a healthy watch this row does not exist. Reachable in the field
        // matters: System.println is only visible in the simulator, so without
        // a row here the counter could never be read off a real device, which
        // would make the instrumentation pointless.
        if (Progress.conflicts() != null) {
            addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.progressConflicts),
                null, "conflicts", null));
        }

        // Issue #122. Also in the phone settings, which a sideloaded app lacks.
        addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.removeFinishedBooks),
            PodcastMenus.enabledLabel(FinishedBooks.enabled()), "removefinished", null));

        // Optional reverse-proxy header (issue #41). Always offered, including
        // on a fresh install: someone whose proxy requires the header cannot
        // log in at all until it is set, so this must NOT be gated on
        // isConfigured() the way "Log out" is. Its subtitle shows the header
        // name in use, or "Not set".
        addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.proxyHeader),
            ProxyHeader.summary(), "proxyheader", null));

        // A crashed/interrupted sync can leave queued jobs behind, which then
        // get reprocessed on every future sync alongside anything new. Offer a
        // way to wipe just the pending queue - sideloaded apps can't be cleanly
        // uninstalled to reset this, so it has to be reachable from in here.
        if (hasQueued()) {
            addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.clearQueue), null, "clearqueue", null));
        }

        if (index.size() > 0) {
            addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.deleteAllDownloads), null, "deleteall", null));
        }
        // Individual books now live under "Play downloaded" (PlayMenu), each with
        // its own Resume / Play from start / Delete actions - not as rows here.

        // Keep the about row text-only. The b40 bitmap IconMenuItem triggered
        // a firmware-side startup crash on fenix847mm (issue #82), after the
        // menu constructor returned. A plain MenuItem uses the same rendering
        // path as the working rows above. Selecting it still does nothing.
        addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.AppName) + " " + Versions.tag,
            WatchUi.loadResource(Rez.Strings.madeInAustralia), "about", null));
    }

    // The rows depend on Storage that a sync changes while this menu sits
    // under the library or the sync screen. Built only once, a first book
    // downloaded part-way got no "Play downloaded" row until the app was
    // reopened.
    function onShow() {
        refresh();
    }

    function refresh() {
        setTitle(titleWithSize());
        MenuRows.sync(self, new DownloadedMenu());
    }

    function hasQueued() {
        var deleteList = Application.Storage.getValue(Store.DELETE_LIST);
        if ((deleteList != null) && (deleteList.size() > 0)) { return true; }
        var jobIds = JobStore.list();
        for (var i = 0; i < jobIds.size(); ++i) {
            var job = JobStore.get(jobIds[i]);
            if ((job == null) || (DownloadWindow.left(jobIds[i], job) > 0)) { return true; }
        }
        return false;
    }

    // Show used cache space in the menu title. CacheStatistics exposes `size`
    // (current bytes) and `capacity` (total bytes) - both Lang.Long. There is no
    // `used` field.
    function titleWithSize() {
        var stats = Media.getCacheStatistics();
        var used = 0;
        if (stats != null && stats.size != null) { used = stats.size; }
        var mb = (used / (1024 * 1024)).toNumber();
        return WatchUi.loadResource(Rez.Strings.downloaded) + " " + Versions.tag + " (" + mb + " MB)";
    }
}
