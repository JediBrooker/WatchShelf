using Toybox.Application;
using Toybox.Communications;
using Toybox.Media;
using Toybox.WatchUi;

// This is a management screen. Tapping a book queues ALL of its chunks for
// deletion and runs a sync; "Play downloaded" starts playback directly (see
// the note on that branch below for why this isn't wired through Menu2's
// onDone() the way Garmin's own MonkeyMusic sample does it).
class DownloadedMenuDelegate extends WatchUi.Menu2InputDelegate {

    // Rows changed here behind a toast (no view change, so no onShow) are
    // refreshed through the menu itself.
    private var mMenu;

    function initialize(menu) {
        Menu2InputDelegate.initialize();
        mMenu = menu;
    }

    function onSelect(item) {
        var id = item.getId();

        // The "Browse library" row -> open the library (LibraryView logs in first
        // if we're not configured yet, otherwise it lists books to download).
        if ((id instanceof Toybox.Lang.String) && id.equals("browse")) {
            WatchUi.pushView(new LibraryView(), new LibraryViewDelegate(), WatchUi.SLIDE_LEFT);
            return;
        }

        if ((id instanceof Toybox.Lang.String) && id.equals("podcasts")) {
            PodcastMenus.manage();
            return;
        }

        // "Play downloaded" -> the book list (PlayMenu). Picking a book there
        // offers Resume / Play from start / Delete. A normal, always-reachable
        // tap (NOT Menu2 onDone(), which never fires on a plain Menu2).
        if ((id instanceof Toybox.Lang.String) && id.equals("play")) {
            WatchUi.pushView(new PlayMenu(), new PlayMenuDelegate(), WatchUi.SLIDE_LEFT);
            return;
        }

        // "Sync now" -> force a one-shot sync so the two-way progress exchange
        // runs even with no download/delete queued. The FORCE_SYNC flag makes
        // isSyncNeeded() true (onStartSync clears it), and startSync() kicks the
        // system sync that carries it out. Whether it can actually reach ABS
        // depends on connectivity right now (phone in range / WiFi) - the same
        // constraint every sidecar call has.
        if ((id instanceof Toybox.Lang.String) && id.equals("syncnow")) {
            Store.put(Store.FORCE_SYNC, true);
            Communications.startSync();
            Notify.flash(Rez.Strings.syncing);
            return;
        }

        // Persistent fallback for devices whose native sync screen suppresses
        // the errorMessage passed to notifySyncComplete().
        if ((id instanceof Toybox.Lang.String) && id.equals("syncerror")) {
            var detail = Application.Storage.getValue(Store.LAST_SYNC_ERROR);
            if (detail != null) {
                WatchUi.pushView(new ErrorView(detail), new ErrorViewDelegate(), WatchUi.SLIDE_LEFT);
            }
            return;
        }

        // "Last sync" -> when the last run started, how it ended and what it did.
        if ((id instanceof Toybox.Lang.String) && id.equals("lastsync")) {
            var record = LastSync.get();
            if (record != null) {
                WatchUi.pushView(new ErrorView(LastSync.text(record)), new ErrorViewDelegate(), WatchUi.SLIDE_LEFT);
            }
            return;
        }

        // "Log out" -> clear the stored server/token and go straight to a fresh
        // on-watch login (switchToView, not push, so Back doesn't return to a
        // stale pre-logout menu - matches how LoginView.onLogin returns on success).
        if ((id instanceof Toybox.Lang.String) && id.equals("logout")) {
            AbsApi.logout();
            WatchUi.switchToView(new LoginView(), new LibraryViewDelegate(), WatchUi.SLIDE_LEFT);
            return;
        }

        // "Progress conflicts" -> show the diagnostic counters (issue #61).
        // A positive "server ahead" together with a positive "lost" is the
        // clock-skew signature: a genuine remote update normally moves progress
        // forward, not backward.
        if ((id instanceof Toybox.Lang.String) && id.equals("conflicts")) {
            var c = Progress.conflicts();
            if (c != null) {
                var text = WatchUi.loadResource(Rez.Strings.progressConflicts)
                    + ": " + c["count"].toString()
                    + "\nServer ahead: " + c["skew"].toString() + "s"
                    + "\nLost: " + c["lost"].toString() + "s";
                WatchUi.pushView(new ErrorView(text), new ErrorViewDelegate(), WatchUi.SLIDE_LEFT);
            }
            return;
        }

        if ((id instanceof Toybox.Lang.String) && id.equals("removefinished")) {
            var on = !FinishedBooks.enabled();
            FinishedBooks.setEnabled(on);
            item.setSubLabel(PodcastMenus.enabledLabel(on));
            return;
        }

        // "Proxy header" -> set/clear the optional reverse-proxy credential.
        // The row itself is handed over so its subtitle can be refreshed in
        // place when the flow saves.
        if ((id instanceof Toybox.Lang.String) && id.equals("proxyheader")) {
            ProxyHeader.start(item);
            return;
        }

        // "Clear queue" -> abandon anything pending (a crashed/interrupted sync
        // can leave queued jobs behind, since they're only cleared as each book
        // finishes) WITHOUT starting a sync - we want to drop them, not process
        // them. Cover art is fetched at job start, so a job cleared before its
        // first chunk landed has art keys no other path would ever reclaim.
        if ((id instanceof Toybox.Lang.String) && id.equals("clearqueue")) {
            var jobIds = JobStore.list();
            JobStore.clearAll();
            for (var i = 0; i < jobIds.size(); ++i) {
                BookStore.dropArtIfUnindexed(jobIds[i]);
            }
            Store.put(Store.DELETE_LIST, []);
            mMenu.refresh();
            Notify.flash(Rez.Strings.queueCleared);
            return;
        }

        // "Delete all downloads" -> wipes EVERY book, so confirm first (a mis-tap
        // here used to nuke the whole library instantly). The actual delete runs
        // from the confirmation delegate on YES.
        if ((id instanceof Toybox.Lang.String) && id.equals("deleteall")) {
            var index = Application.Storage.getValue(Store.BOOK_INDEX);
            if (index == null) { index = []; }
            if (index.size() == 0) { return; }
            WatchUi.pushView(
                new WatchUi.Confirmation(WatchUi.loadResource(Rez.Strings.confirmDeleteAll)),
                new DeleteAllConfirmDelegate(index), WatchUi.SLIDE_LEFT);
            return;
        }
        // No book rows live in this menu anymore - per-book delete moved to
        // PlayMenu -> BookActionMenu. Unknown ids fall through to nothing.
    }

    function onBack() {
        WatchUi.popView(WatchUi.SLIDE_RIGHT);
    }
}

// "Delete all downloads" confirmation. Only on YES do we queue every book for
// deletion (Downloads.queueDelete kicks the sync that evicts the chunks).
class DeleteAllConfirmDelegate extends WatchUi.ConfirmationDelegate {
    private var mItemIds;
    function initialize(itemIds) {
        ConfirmationDelegate.initialize();
        mItemIds = itemIds;
    }
    function onResponse(response) {
        if (response == WatchUi.CONFIRM_YES) {
            Downloads.queueDelete(mItemIds);
        }
        return true;
    }
}
