using Toybox.Application;
using Toybox.Communications;
using Toybox.Lang;
using Toybox.Timer;
using Toybox.WatchUi;

// Picked a book -> get its lean file list from the sidecar, store ONE small
// per-book job (file inos + durations + title + resume cursor) via JobStore,
// and run a background sync. Chunk boundaries are derived by the Chunks
// module at download time - never stored per-chunk (see Constants.mc for the
// OOM post-mortem that forced this). Everything goes through the sidecar
// because most books here are single 200MB-1GB files the watch cannot
// download whole.
class BookSpeedMenu extends WatchUi.Menu2 {
    function initialize(title) {
        Menu2.initialize({ :title => title });
        addItem(new WatchUi.MenuItem("1.0x", null, "100", null));
        addItem(new WatchUi.MenuItem("1.25x", null, "125", null));
        addItem(new WatchUi.MenuItem("1.5x", null, "150", null));
        addItem(new WatchUi.MenuItem("1.75x", null, "175", null));
        addItem(new WatchUi.MenuItem("2.0x", null, "200", null));
    }
}

class BookSpeedMenuDelegate extends WatchUi.Menu2InputDelegate {
    private var mItemId;
    private var mDownload;

    function initialize(itemId) {
        Menu2InputDelegate.initialize();
        mItemId = itemId;
        mDownload = new BookDownload(itemId);
        mDownload.prefetchArt();
    }

    function onSelect(item) {
        var speed = item.getId().toNumber();
        WatchUi.popView(WatchUi.SLIDE_RIGHT);
        WatchUi.pushView(new DownloadAheadMenu(mItemId),
            new DownloadAheadDelegate(mDownload, PlaybackSpeed.normalize(speed)), WatchUi.SLIDE_LEFT);
    }

    function onBack() {
        WatchUi.popView(WatchUi.SLIDE_RIGHT);
    }
}

// "Download anyway" for a book that won't fit (issue #101). Yes queues it as
// usual: the parts that fit download, and the sync stops with the storage-full
// error when the budget runs out. The queue runs on a short timer because a
// Confirmation pops itself AFTER onResponse returns, which would pop an
// ErrorView that queueFiles pushed from inside it instead.
class NoRoomConfirmDelegate extends WatchUi.ConfirmationDelegate {
    private var mOwner;
    private var mData;
    private var mTimer;

    function initialize(owner, data) {
        ConfirmationDelegate.initialize();
        mOwner = owner;
        mData = data;
    }

    function onResponse(response) {
        if (response == WatchUi.CONFIRM_YES) {
            mTimer = new Timer.Timer();
            mTimer.start(method(:queueNow), 50, false);
        } else {
            mData = null;
        }
        return true;
    }

    function queueNow() {
        mOwner.queueFiles(mData);
        mData = null;
        mTimer = null;
    }
}

class BookMenuDelegate extends WatchUi.Menu2InputDelegate {
    function initialize() {
        Menu2InputDelegate.initialize();
    }

    function onSelect(item) {
        var itemId = item.getId();
        WatchUi.pushView(new BookSpeedMenu(WatchUi.loadResource(Rez.Strings.chooseSpeed)),
            new BookSpeedMenuDelegate(itemId), WatchUi.SLIDE_LEFT);
    }

    // Keep these delegates for existing callers/tests; both manual and
    // automatic queues now use the same non-UI validation and accounting.
    function plannedChunks(excludeId) { return Downloads.plannedChunks(excludeId); }
    function containsId(arr, itemId) { return Downloads.containsId(arr, itemId); }
    function inBookIndex(itemId) { return Downloads.inBookIndex(itemId); }
    function numOr(value, fallback) { return Downloads.numOr(value, fallback); }

    function onBack() {
        WatchUi.popView(WatchUi.SLIDE_RIGHT);
    }
}

// Keep the selected item, staged image and /files response together. Another
// tap can start its own request before this one (or a confirmation) finishes.
class BookDownload {
    private var mItemId;
    private var mSpeed;
    private var mHours;
    private var mCover;

    function initialize(itemId) { mItemId = itemId; }

    function prefetchArt() {
        mCover = new BookCover(mItemId);
        mCover.begin();
    }

    function start(speed, hours) {
        mSpeed = speed;
        mHours = hours;
        PodcastSettings.adopt(mItemId);
        AbsApi.getFiles(mItemId, method(:onFiles));
    }

    function onFiles(code, data) {
        // Session expired -> re-login instead of a dead-end error.
        if (code == 401) { Login.reauth(); return; }
        if (code != 200 || data == null) {
            WatchUi.pushView(new ErrorView(Errors.message(Rez.Strings.errDetail, code)),
                new ErrorViewDelegate(), WatchUi.SLIDE_LEFT);
            return;
        }

        // Issue #101: ask first when the book won't fit in the music budget
        // the firmware gives this app (see StorageCheck).
        var oldHours = DownloadWindow.hours(mItemId);
        DownloadWindow.setHours(mItemId, mHours);
        var room = StorageCheck.shortfall(mItemId, mSpeed, data);
        DownloadWindow.setHours(mItemId, oldHours); // until it is really queued
        if (room != null) {
            WatchUi.pushView(
                new WatchUi.Confirmation(Lang.format(WatchUi.loadResource(Rez.Strings.confirmNoRoom), room)),
                new NoRoomConfirmDelegate(self, data), WatchUi.SLIDE_LEFT);
            return;
        }
        queueFiles(data);
    }

    function queueFiles(data) {
        var oldHours = DownloadWindow.hours(mItemId);
        DownloadWindow.setHours(mItemId, mHours);
        var error = Downloads.queue(mItemId, mSpeed, data, false);
        if (error != null) {
            DownloadWindow.setHours(mItemId, oldHours);
            WatchUi.pushView(new ErrorView(WatchUi.loadResource(error)),
                new ErrorViewDelegate(), WatchUi.SLIDE_LEFT);
            return;
        }
        if (mCover != null) { mCover.saveIfOwned(); }
        // Fewer hours can leave only parts to drop, which asks for no sync.
        if (DownloadWindow.left(mItemId, JobStore.get(mItemId)) <= 0) {
            Store.put(Store.FORCE_SYNC, true);
        }
        Notify.flash(Rez.Strings.queued);
        Communications.startSync();
    }
}
