using Toybox.Application;
using Toybox.Test;

// "Download ahead" on a 10 hour book: 200 parts of 180 s, 2 hours is 40 parts.
// Real callback chains and Storage run below; only transport is replaced.
(:test)
module WindowFixtures {
    const BOOK = "__ws_pod_manual"; // PodcastFixtures.MANUAL, so its clear() covers it

    function clear() {
        PodcastFixtures.clear();
        Application.Storage.deleteValue(Store.AHEAD_HOURS);
    }
    function files(seconds) {
        var data = PodcastFixtures.files(); data["files"][0]["duration"] = seconds;
        return data;
    }
    function queue(seconds, hours) {
        clear();
        DownloadWindow.setHours(BOOK, hours);
        Test.assertMessage(Downloads.queue(BOOK, 100, files(seconds), false) == null, "queued");
    }
    function start() {
        var delegate = new DeleteHarness();
        delegate.defer = false;
        delegate.onStartSync();
        return delegate;
    }
    // Answer every audio request until the sync asks for no more.
    function drain(delegate) {
        var answered = 0;
        while ((answered < delegate.audio) && (answered < 300)) {
            answered += 1;
            delegate.callback.invoke(200, new PodcastFakeAudio());
        }
    }
    function stopAfter(parts) {
        var delegate = start();
        for (var i = 0; i < parts; ++i) { delegate.callback.invoke(200, new PodcastFakeAudio()); }
        delegate.onStopSync();
    }
    // Book second where Resume starts playing, or -1 with nothing to play.
    function resumesAt() {
        var it = new ContentIterator({ "item" => BOOK, "mode" => "resume" });
        return (it.index() < it.size()) ? it.startAt(it.index()) : -1;
    }
    function job() { return JobStore.get(BOOK); }
}

(:test)
function windowStopsAtTheHoursThenWaits(logger) {
    WindowFixtures.queue(36000, 2);
    var delegate = WindowFixtures.start();
    WindowFixtures.drain(delegate);
    Test.assertEqual(BookStore.count(WindowFixtures.BOOK), 40);
    Test.assertEqual(WindowFixtures.job()["done"], 40);
    delegate.progressWorker.respond(200, {});
    Test.assertEqual(delegate.completed, 1);
    Test.assertMessage(!delegate.isSyncNeeded(), "a waiting job asks for no sync");
    Test.assertEqual(new DownloadedMenu().findItemById("clearqueue"), -1);
    JobStore.clearAll();
    Test.assertMessage(WindowFixtures.job() != null, "Clear queue keeps a waiting job");
    WindowFixtures.clear();
    return true;
}

// Halfway: whole book or 2 hours, the parts from 10 minutes back come along.
(:test)
function downloadStartsTenMinutesBack(logger) {
    var hours = [0, 2]; var last = [199, 139];
    for (var i = 0; i < hours.size(); ++i) {
        WindowFixtures.clear();
        DownloadWindow.setHours(WindowFixtures.BOOK, hours[i]);
        Progress.record(WindowFixtures.BOOK, 18000, 100, false);
        Test.assertMessage(Downloads.queue(WindowFixtures.BOOK, 100, WindowFixtures.files(36000), false) == null, "queued");
        WindowFixtures.drain(WindowFixtures.start());
        Test.assertEqual(BookStore.firstHeld(WindowFixtures.BOOK), 96);
        Test.assertEqual(BookStore.lastHeld(WindowFixtures.BOOK), last[i]);
    }
    WindowFixtures.clear();
    return true;
}

// A sync that stops after 3 parts leaves something to resume: the parts from
// the position on come first, the 10 minutes before them last.
(:test)
function stoppedDownloadStillResumes(logger) {
    var hours = [0, 2]; var last = [199, 139];
    for (var i = 0; i < hours.size(); ++i) {
        WindowFixtures.clear();
        DownloadWindow.setHours(WindowFixtures.BOOK, hours[i]);
        Progress.record(WindowFixtures.BOOK, 18000, 100, false);
        Test.assertMessage(Downloads.queue(WindowFixtures.BOOK, 100, WindowFixtures.files(36000), false) == null, "queued");
        WindowFixtures.stopAfter(3);
        Test.assertEqual(WindowFixtures.resumesAt(), 18000);
        Test.assertEqual(StorageCheck.remainingFor(WindowFixtures.BOOK, 100, WindowFixtures.files(36000)),
            (last[i] - 95 - 3) * 180);
        // Selected again: it still includes the 10 minutes.
        Test.assertMessage(Downloads.queue(WindowFixtures.BOOK, 100, WindowFixtures.files(36000), false) == null, "queued again");
        WindowFixtures.drain(WindowFixtures.start());
        Test.assertEqual(BookStore.firstHeld(WindowFixtures.BOOK), 96);
        Test.assertEqual(BookStore.lastHeld(WindowFixtures.BOOK), last[i]);
        Test.assertEqual(BookStore.count(WindowFixtures.BOOK), last[i] - 95);
    }
    WindowFixtures.clear();
    return true;
}

// Stopped two parts into the earlier 10 minutes: the two just before the
// position are held, so there is no gap.
(:test)
function earlierPartsDownloadBackwards(logger) {
    var hours = [0, 2]; var last = [199, 139];
    for (var i = 0; i < hours.size(); ++i) {
        WindowFixtures.clear();
        DownloadWindow.setHours(WindowFixtures.BOOK, hours[i]);
        Progress.record(WindowFixtures.BOOK, 18000, 100, false);
        Test.assertMessage(Downloads.queue(WindowFixtures.BOOK, 100, WindowFixtures.files(36000), false) == null, "queued");
        WindowFixtures.stopAfter(last[i] - 99 + 2);
        Test.assertEqual(BookStore.firstHeld(WindowFixtures.BOOK), 98);
        Test.assertEqual(BookStore.count(WindowFixtures.BOOK), last[i] - 97);
    }
    WindowFixtures.clear();
    return true;
}

// Rewound from 5 h to 4 h and stopped after 4 parts: Resume must not skip ahead
// to the parts still held from 5 h.
(:test)
function stoppedRewindResumesAtThePosition(logger) {
    WindowFixtures.queue(36000, 2);
    Progress.record(WindowFixtures.BOOK, 18000, 100, false);
    WindowFixtures.drain(WindowFixtures.start());
    Progress.record(WindowFixtures.BOOK, 14400, 200, false);
    WindowFixtures.stopAfter(4);
    Test.assertEqual(WindowFixtures.resumesAt(), 14400);
    WindowFixtures.clear();
    return true;
}

// Skipping back 2 minutes leaves one part missing, not the whole window.
(:test)
function skippingBackCountsOnlyMissingParts(logger) {
    WindowFixtures.queue(72000, 10);
    WindowFixtures.drain(WindowFixtures.start());
    Progress.record(WindowFixtures.BOOK, 3700, 100, false);
    WindowFixtures.drain(WindowFixtures.start());
    Progress.record(WindowFixtures.BOOK, 3580, 200, false);
    Test.assertEqual(DownloadWindow.left(WindowFixtures.BOOK, WindowFixtures.job()), 1);
    Test.assertEqual(StorageCheck.pendingBytes("other", 96), StorageCheck.bytesFor(180, 100, 96));
    Test.assertEqual(new DownloadedMenu().findItemById("clearqueue"), -1);
    JobStore.clearAll();
    Test.assertMessage(WindowFixtures.job() != null, "Clear queue keeps a waiting job");
    var delegate = WindowFixtures.start();
    WindowFixtures.drain(delegate);
    Test.assertEqual(delegate.audio, 1);
    Test.assertEqual(DownloadWindow.left(WindowFixtures.BOOK, WindowFixtures.job()), 0);
    WindowFixtures.clear();
    return true;
}

// Back to a speed that is complete from its own start: nothing left to fetch,
// although the download at the other speed began earlier.
(:test)
function switchingToACompleteSpeedEndsTheDownload(logger) {
    WindowFixtures.clear();
    Progress.record(WindowFixtures.BOOK, 22200, 100, false);
    Test.assertMessage(Downloads.queue(WindowFixtures.BOOK, 100, WindowFixtures.files(36000), false) == null, "queued");
    WindowFixtures.drain(WindowFixtures.start());
    Progress.record(WindowFixtures.BOOK, 18000, 200, false);
    Test.assertMessage(Downloads.queue(WindowFixtures.BOOK, 150, WindowFixtures.files(36000), false) == null, "other speed");
    WindowFixtures.stopAfter(3);
    Test.assertMessage(Downloads.switchSpeed(WindowFixtures.BOOK, 100), "switched");
    Test.assertEqual(BookStore.firstHeld(WindowFixtures.BOOK), 120);
    Test.assertMessage(WindowFixtures.job() == null, "complete");
    WindowFixtures.clear();
    return true;
}

// Clear queue still cancels a window whose next hours are missing.
(:test)
function clearQueueCancelsAnUnfinishedWindow(logger) {
    WindowFixtures.queue(36000, 2);
    WindowFixtures.stopAfter(3);
    Test.assertMessage(new DownloadedMenu().findItemById("clearqueue") != -1, "row shown");
    JobStore.clearAll();
    Test.assertMessage(WindowFixtures.job() == null, "cancelled");
    WindowFixtures.clear();
    return true;
}

// An hour in: parts up to 10 minutes back go, the next hour comes.
(:test)
function windowMovesWithTheListener(logger) {
    WindowFixtures.queue(36000, 2);
    WindowFixtures.drain(WindowFixtures.start());
    Progress.record(WindowFixtures.BOOK, 3600, 100, false);
    WindowFixtures.drain(WindowFixtures.start());
    Test.assertEqual(BookStore.firstHeld(WindowFixtures.BOOK), 16);
    Test.assertEqual(BookStore.lastHeld(WindowFixtures.BOOK), 59);
    Test.assertEqual(BookStore.count(WindowFixtures.BOOK), 44);
    WindowFixtures.clear();
    return true;
}

// Listening on the phone moves the position in the sync's own progress exchange.
(:test)
function windowFollowsAPositionFromTheServer(logger) {
    WindowFixtures.queue(36000, 2);
    WindowFixtures.drain(WindowFixtures.start());
    var delegate = WindowFixtures.start();
    Test.assertEqual(delegate.audio, 0);
    delegate.progressWorker.respond(200, PodcastFixtures.remote(20000, 200, false));
    Test.assertMessage(delegate.lastUrl.find("start=19980") != null, "skips the parts heard on the phone");
    WindowFixtures.drain(delegate);
    Test.assertEqual(BookStore.firstHeld(WindowFixtures.BOOK), 107);
    Test.assertEqual(BookStore.lastHeld(WindowFixtures.BOOK), 150);
    WindowFixtures.clear();
    return true;
}

(:test)
function windowEndsWithTheBook(logger) {
    WindowFixtures.queue(36000, 2);
    Progress.record(WindowFixtures.BOOK, 35000, 100, false);
    WindowFixtures.drain(WindowFixtures.start());
    Test.assertEqual(BookStore.lastHeld(WindowFixtures.BOOK), 199);
    Test.assertEqual(DownloadWindow.left(WindowFixtures.BOOK, WindowFixtures.job()), 0);
    WindowFixtures.clear();
    return true;
}

// A rewind on the phone: what is still in the window stays, the gap is filled.
(:test)
function windowFollowsARewind(logger) {
    WindowFixtures.queue(36000, 2);
    Progress.record(WindowFixtures.BOOK, 18000, 100, false);
    WindowFixtures.drain(WindowFixtures.start());
    Test.assertEqual(BookStore.firstHeld(WindowFixtures.BOOK), 96);
    Progress.record(WindowFixtures.BOOK, 14400, 200, false);
    var delegate = WindowFixtures.start();
    WindowFixtures.drain(delegate);
    Test.assertEqual(delegate.audio, 20);
    Test.assertEqual(BookStore.firstHeld(WindowFixtures.BOOK), 76);
    Test.assertEqual(BookStore.lastHeld(WindowFixtures.BOOK), 119);
    Test.assertEqual(BookStore.count(WindowFixtures.BOOK), 44);
    WindowFixtures.clear();
    return true;
}

// Setting hours on a book that is fully on the watch cuts it down on the sync,
// and its later parts are fetched again as the listener gets there.
(:test)
function windowCutsDownAFullyDownloadedBook(logger) {
    WindowFixtures.queue(36000, 0);
    WindowFixtures.drain(WindowFixtures.start());
    Test.assertEqual(BookStore.count(WindowFixtures.BOOK), 200);
    Test.assertMessage(WindowFixtures.job() == null, "a whole book leaves no job");
    Progress.record(WindowFixtures.BOOK, 18000, 100, false);

    DownloadWindow.setHours(WindowFixtures.BOOK, 2);
    Test.assertMessage(Downloads.queue(WindowFixtures.BOOK, 100, WindowFixtures.files(36000), false) == null, "queued");
    Test.assertEqual(BookStore.count(WindowFixtures.BOOK), 200);
    var delegate = WindowFixtures.start();
    Test.assertEqual(delegate.audio, 0);
    Test.assertEqual(BookStore.firstHeld(WindowFixtures.BOOK), 96);
    Test.assertEqual(BookStore.lastHeld(WindowFixtures.BOOK), 139);

    Progress.record(WindowFixtures.BOOK, 21600, 200, false);
    WindowFixtures.drain(WindowFixtures.start());
    Test.assertEqual(BookStore.lastHeld(WindowFixtures.BOOK), 159);
    WindowFixtures.clear();
    return true;
}

// Back to the whole book: everything after the held parts is fetched.
(:test)
function windowTurnedOffFetchesTheRest(logger) {
    WindowFixtures.queue(36000, 2);
    WindowFixtures.drain(WindowFixtures.start());
    DownloadWindow.setHours(WindowFixtures.BOOK, 0);
    Test.assertMessage(Downloads.queue(WindowFixtures.BOOK, 100, WindowFixtures.files(36000), false) == null, "queued");
    WindowFixtures.drain(WindowFixtures.start());
    Test.assertEqual(BookStore.count(WindowFixtures.BOOK), 200);
    Test.assertMessage(WindowFixtures.job() == null, "complete");
    WindowFixtures.clear();
    return true;
}

// Rewound from 5 h to 4 h, and the sync stopped after 5 parts: 80-84 and
// 96-119 are held. The whole book must include 76-79 and 85-95.
(:test)
function windowTurnedOffFillsAGap(logger) {
    WindowFixtures.queue(36000, 2);
    Progress.record(WindowFixtures.BOOK, 18000, 100, false);
    WindowFixtures.drain(WindowFixtures.start());
    Progress.record(WindowFixtures.BOOK, 14400, 200, false);
    var delegate = WindowFixtures.start();
    for (var i = 0; i < 5; ++i) { delegate.callback.invoke(200, new PodcastFakeAudio()); }
    delegate.onStopSync();
    DownloadWindow.setHours(WindowFixtures.BOOK, 0);
    Test.assertMessage(Downloads.queue(WindowFixtures.BOOK, 100, WindowFixtures.files(36000), false) == null, "queued");
    Test.assertEqual(WindowFixtures.job()["done"], 85);
    WindowFixtures.drain(WindowFixtures.start());
    Test.assertEqual(BookStore.count(WindowFixtures.BOOK), 124);
    WindowFixtures.clear();
    return true;
}

// The open job must not save one speed's audio among another's.
(:test)
function windowJobFollowsASpeedSwitch(logger) {
    WindowFixtures.queue(36000, 2);
    WindowFixtures.drain(WindowFixtures.start());
    BookStore.beginVariant(WindowFixtures.BOOK, 150, true);
    BookStore.saveChunk(WindowFixtures.BOOK, 0, "__window_fast_ref__");
    var job = WindowFixtures.job(); job["speed"] = 150; job["done"] = 1;
    JobStore.put(WindowFixtures.BOOK, job);
    Test.assertMessage(Downloads.switchSpeed(WindowFixtures.BOOK, 100), "1.0x is held");
    Test.assertEqual(WindowFixtures.job()["speed"], 100);
    Test.assertEqual(WindowFixtures.job()["done"], 40);
    WindowFixtures.clear();
    return true;
}

// 100 hours fits under the part cap only when limited to a few hours.
(:test)
function windowCountsOnlyItsHoursAgainstTheCap(logger) {
    WindowFixtures.queue(360000, 2);
    DownloadWindow.setHours(WindowFixtures.BOOK, 0);
    Test.assertEqual(Downloads.queue(WindowFixtures.BOOK, 100, WindowFixtures.files(360000), false),
        Rez.Strings.downloadsFull);
    WindowFixtures.clear();
    return true;
}

// One exchange moves this book's position and confirms that another is finished.
(:test)
function windowMovesInTheSyncThatRemovesAFinishedBook(logger) {
    FinishedFixtures.setUp();
    WindowFixtures.queue(36000, 2);
    WindowFixtures.drain(WindowFixtures.start());
    FinishedFixtures.download(FinishedFixtures.BOOK, 3);
    DownloadWindow.setHours(FinishedFixtures.BOOK, 1);
    var delegate = WindowFixtures.start();
    var exchange = delegate.progressWorker;
    exchange.respond(200, PodcastFixtures.remote(20000, 200, false));
    exchange.respond(200, PodcastFixtures.remote(540, 200, true));
    WindowFixtures.drain(delegate);
    Test.assertMessage(!FinishedFixtures.held(FinishedFixtures.BOOK), "finished book removed");
    Test.assertEqual(DownloadWindow.hours(FinishedFixtures.BOOK), 0);
    Test.assertEqual(BookStore.firstHeld(WindowFixtures.BOOK), 107);
    Test.assertEqual(BookStore.lastHeld(WindowFixtures.BOOK), 150);
    FinishedFixtures.clear();
    WindowFixtures.clear();
    return true;
}
