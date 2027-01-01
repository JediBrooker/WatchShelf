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

    // Next chunk to fetch: from the position on first, then backwards from it.
    // A sync that stops early then always leaves something to resume, with no
    // gap before it. A window looks at the current position, so listening
    // elsewhere, forwards or backwards, moves it.
    function next(itemId, job) {
        if (!moves(itemId)) { return job["done"]; }
        var durs = job["durs"];
        return firstMissing(itemId, first(itemId, durs),
            Chunks.indexAt(durs, position(itemId)), limit(itemId, durs));
    }

    // The same, once chunk k of this job has been saved.
    function after(itemId, job, k) {
        if (moves(itemId)) { return next(itemId, job); }
        if (hours(itemId) != 0) { return BookStore.nextEmpty(itemId, k + 1); }
        return firstMissing(itemId, baseOf(job), k + 1, Chunks.total(job["durs"]));
    }

    // First chunk not held in from..to-1, else the last one in base..from-1, else
    // `to` or later.
    function firstMissing(itemId, base, from, to) {
        var k = BookStore.nextEmpty(itemId, from);
        if (k < to) { return k; }
        var before = BookStore.gaps(itemId, base, from);
        return (before.size() == 0) ? k : before[before.size() - 1][1] - 1;
    }

    // A window follows the listener, except in a finished book.
    function moves(itemId) {
        return (hours(itemId) != 0) && !Progress.isFinished(itemId);
    }

    function baseOf(job) {
        return (job["base"] != null) ? job["base"] : 0;
    }

    // Runs of chunks this job has to fetch now (see BookStore.gaps).
    function missing(itemId, job) {
        var to = limit(itemId, job["durs"]);
        if (moves(itemId)) { return BookStore.gaps(itemId, first(itemId, job["durs"]), to); }
        if (hours(itemId) == 0) { return BookStore.gaps(itemId, baseOf(job), to); }
        return (job["done"] < to) ? [[job["done"], to]] : [];
    }

    // How many chunks that is; 0 while the job waits.
    function left(itemId, job) {
        var runs = missing(itemId, job);
        var n = 0;
        for (var i = 0; i < runs.size(); ++i) { n += runs[i][1] - runs[i][0]; }
        return n;
    }

    // True for a job that only waits for the listener to move on: at most parts
    // before the position are missing, which the next sync brings along.
    function waits(itemId, job) {
        var runs = missing(itemId, job);
        if (runs.size() == 0) { return true; }
        return moves(itemId)
            && (runs[runs.size() - 1][1] <= Chunks.indexAt(job["durs"], position(itemId)));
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
