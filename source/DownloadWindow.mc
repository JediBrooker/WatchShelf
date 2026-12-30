using Toybox.Application;
using Toybox.WatchUi;

// "Download ahead", set per book: keep only its next N hours on the watch.
// Every sync drops the parts outside that window and fetches the ones missing
// from it. Hours are book time, whatever the playback speed.
//
// Such a book keeps its job for as long as it is on the watch: the job holds the
// file ids later parts need. It waits, with nothing to fetch, until the position
// moves on. Without a job (queue cleared, download refused) nothing is dropped.
module DownloadWindow {
    const MAX_HOURS = 10; // longest choice in the menu
    // Audio before the position that every download includes and a window keeps,
    // so skipping back works.
    const KEEP_SEC = 600;

    // { itemId => hours }, only books that have a window.
    function all() {
        var m = Application.Storage.getValue(Store.AHEAD_HOURS);
        return (m == null) ? {} : m;
    }

    // Hours to keep ahead, 0 = whole book.
    function hours(itemId) {
        var h = all()[itemId];
        return (h == null) ? 0 : h;
    }

    function setHours(itemId, h) {
        var m = all();
        if (h == 0) { m.remove(itemId); } else { m[itemId] = h; }
        Store.put(Store.AHEAD_HOURS, m);
    }

    function label(h) {
        return (h == 0) ? WatchUi.loadResource(Rez.Strings.wholeBook) : h.toString() + "h";
    }

    // A finished book that is queued again is a reread, from 0.
    function position(itemId) {
        var e = Progress.get(itemId);
        return ((e == null) || Progress.entryFinished(e)) ? 0 : e[0];
    }

    // First chunk to download, for a listener at `positionSec`.
    function firstAt(durs, positionSec) {
        return Chunks.indexAt(durs, positionSec - KEEP_SEC);
    }
    function first(itemId, durs) {
        return firstAt(durs, position(itemId));
    }

    // First chunk past what should be downloaded, for a listener at `positionSec`.
    function limitAt(itemId, durs, positionSec) {
        var h = hours(itemId);
        return (h == 0) ? Chunks.total(durs) : Chunks.indexAt(durs, positionSec + h * 3600);
    }
    function limit(itemId, durs) {
        return limitAt(itemId, durs, position(itemId));
    }

    // Most chunks the book will hold at once, when its download starts at `base`.
    function planned(itemId, durs, base) {
        return limit(itemId, durs) - ((hours(itemId) == 0) ? base : first(itemId, durs));
    }

    // Next chunk to fetch. A window fills its first gap, so listening elsewhere,
    // forwards or backwards, moves it.
    function next(itemId, job) {
        if ((hours(itemId) == 0) || Progress.isFinished(itemId)) { return job["done"]; }
        return BookStore.nextEmpty(itemId, first(itemId, job["durs"]));
    }

    // Chunks this job has to fetch now; 0 or less while it waits.
    function left(itemId, job) {
        return limit(itemId, job["durs"]) - next(itemId, job);
    }
}

class DownloadAheadMenu extends WatchUi.Menu2 {
    function initialize(itemId) {
        Menu2.initialize({ :title => WatchUi.loadResource(Rez.Strings.downloadAhead) });
        // Nothing is current yet for a book that is only now being downloaded.
        var current = Downloads.inBookIndex(itemId) ? DownloadWindow.hours(itemId) : -1;
        for (var h = 0; h <= DownloadWindow.MAX_HOURS; ++h) {
            var sub = (h == current) ? WatchUi.loadResource(Rez.Strings.sleepCurrent) : null;
            addItem(new WatchUi.MenuItem(DownloadWindow.label(h), sub, h.toString(), null));
        }
    }
}

// Goes through the ordinary download path, also for a book already on the watch:
// that is what gives it the job its later parts need.
class DownloadAheadDelegate extends WatchUi.Menu2InputDelegate {
    private var mDownload;
    private var mSpeed;

    function initialize(download, speed) {
        Menu2InputDelegate.initialize();
        mDownload = download;
        mSpeed = speed;
    }

    function onSelect(item) {
        WatchUi.popView(WatchUi.SLIDE_RIGHT);
        mDownload.start(mSpeed, item.getId().toNumber());
    }

    function onBack() {
        WatchUi.popView(WatchUi.SLIDE_RIGHT);
    }
}
