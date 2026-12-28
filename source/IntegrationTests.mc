using Toybox.Application;
using Toybox.Media;
using Toybox.Test;
using Toybox.WatchUi;

// Tests that exercise the REAL views and the REAL Storage layout on the
// Connect IQ simulator, rather than pure helper functions. They exist because
// the simulator has no scripted UI driver - monkeydo only runs code - so this
// is how the fixed flows get executed on an emulated device at all.
//
// Everything is created and torn down inside each test; nothing is left in
// Storage for the next one.

// ---------------------------------------------------------------------------
// #44 / #50: a long book used to trip the watchdog while building the playlist.
// buildPlaylist() was O(chunks^2) AND walked the whole OS audio cache. This
// synthesises a book at the scale that was reported failing (a ~20h single-file
// book, several hundred parts) and builds a real ContentIterator over it.
// ---------------------------------------------------------------------------
(:test)
function longBookPlaylistBuilds(logger) {
    var item = "__watchshelf_longbook__";
    var durs = [72000];                       // 20 hours in one file
    var total = Chunks.total(durs);
    Test.assertMessage(total > 350, "fixture must be a genuinely long book, got " + total);

    // Lay the book down exactly as SyncDelegate would: metadata, then refIds
    // paged at PAGE_SIZE, then the index entry.
    Application.Storage.setValue("trk:" + item,
        { "title" => "Long Book", "author" => "Tester", "durs" => durs, "speed" => 100 });
    var page = [];
    var p = 0;
    for (var k = 0; k < total; ++k) {
        page.add("ref" + k.toString());
        if (page.size() == BookStore.PAGE_SIZE) {
            BookStore.notePage(item, p);
            Application.Storage.setValue("trkc:" + item + ":" + p, page);
            page = []; p += 1;
        }
    }
    if (page.size() > 0) {
        BookStore.notePage(item, p);
        Application.Storage.setValue("trkc:" + item + ":" + p, page);
    }
    Application.Storage.setValue(Store.BOOK_INDEX, [item]);

    // The call that used to be killed by the watchdog.
    var it = new ContentIterator({ "item" => item, "mode" => "start" });

    Test.assertEqual(it.size(), total);
    // Order is what the removed sort used to guarantee; it now comes from the
    // page/slot layout, so prove it really is ascending by book position.
    Test.assertEqual(it.startAt(0), 0);
    Test.assertEqual(it.startAt(1), Chunks.LEN);
    Test.assertMessage(it.startAt(total - 1) > it.startAt(total - 2), "ends ascending");
    var starts = Chunks.starts(durs);
    Test.assertEqual(it.startAt(total - 1), starts[total - 1]);
    Test.assertEqual(it.globalAt(total - 1), total - 1);

    // Clean up every key this test wrote.
    for (var q = 0; q <= p; ++q) { Application.Storage.deleteValue("trkc:" + item + ":" + q); }
    Application.Storage.deleteValue("trk:" + item);
    Application.Storage.deleteValue(Store.BOOK_INDEX);

    logger.debug("built a " + total + "-part playlist in order, no watchdog");
    return true;
}

// ---------------------------------------------------------------------------
// #107: the first START used to build a whole-book refId table from Storage
// inside one callback, which tripped the watchdog on a long book. A part's
// progress facts now come from the playlist, and must still match the book's
// derived layout across file boundaries.
// ---------------------------------------------------------------------------
(:test)
function progressLookupReadsThePlaylist(logger) {
    var item = "__watchshelf_lookup__";
    var durs = [195, 360, 400];               // parts cross both file edges
    var total = Chunks.total(durs);
    // Lay the book down as SyncDelegate would (it fits in one page).
    Application.Storage.setValue("trk:" + item,
        { "title" => "Test Book", "author" => "Tester", "durs" => durs,
          "speed" => 100, "pages" => [0, 0] });
    var refs = [];
    for (var k = 0; k < total; ++k) { refs.add("ref" + k.toString()); }
    Application.Storage.setValue("trkc:" + item + ":0", refs);
    Application.Storage.setValue(Store.BOOK_INDEX, [item]);

    var delegate = new ContentDelegate({ "item" => item, "mode" => "start" });
    for (var i = 0; i < total; ++i) {
        var c = Chunks.at(durs, i);
        var hit = delegate.lookup("ref" + i.toString());
        Test.assertEqual(hit[0], item);
        Test.assertEqual(hit[1], c["start"]);
        Test.assertEqual(hit[2], 195 + 360 + 400);
        Test.assertMessage(hit[3] == (i == total - 1), "only the last part is final");
        Test.assertEqual(hit[4], c["cend"] - c["cstart"]);
        Test.assertEqual(hit[5], 100);
    }
    Test.assertMessage(delegate.lookup("not_a_part") == null, "unknown refId has no part");

    // Clean up every key this test wrote, and the sleep timer it armed.
    Application.Storage.deleteValue("trkc:" + item + ":0");
    Application.Storage.deleteValue("trk:" + item);
    Application.Storage.deleteValue(Store.BOOK_INDEX);
    SleepTimer.deadline = null;
    SleepTimer.sessionMinutes = null;
    logger.debug("every part's progress facts come from the playlist");
    return true;
}

// ---------------------------------------------------------------------------
// #114: a mid-sized book split into MANY files was killed by the same watchdog.
// The playlist build asked Chunks.at() for every cached part, and at() walks
// the file list from the top, so the build cost parts x files. A one-file book
// (the fixture above) never shows it: at() stops at file 0. These are the 78
// per-file durations from the report, truncated to whole seconds exactly as
// Downloads.queue stores them: 8.4 hours, 206 parts.
// ---------------------------------------------------------------------------
(:test)
function manyFileBookPlaylistBuilds(logger) {
    var item = "__watchshelf_manyfiles__";
    var durs = [74, 248, 742, 47, 735, 77, 587, 402, 655, 326, 146, 389, 347,
        104, 784, 109, 458, 489, 100, 516, 382, 180, 464, 426, 183, 1003, 48,
        376, 454, 114, 263, 234, 500, 114, 551, 84, 705, 774, 148, 952, 82,
        385, 1068, 77, 551, 59, 384, 519, 155, 672, 580, 59, 358, 621, 455,
        167, 452, 827, 671, 136, 519, 84, 504, 301, 114, 657, 203, 389, 106,
        720, 495, 164, 564, 88, 445, 520, 474, 441];
    var total = Chunks.total(durs);
    Test.assertEqual(durs.size(), 78);
    Test.assertEqual(total, 206);

    BookStore.ensureMeta(item, "Many Files", "Tester", durs, 100);
    for (var k = 0; k < total; ++k) { BookStore.saveChunk(item, k, "ref" + k.toString()); }
    Application.Storage.setValue(Store.BOOK_INDEX, [item]);

    // Opening the book builds the playlist (ContentDelegate -> ContentIterator).
    // That must walk the file list ONCE. This run cannot trip the watchdog
    // itself (the simulator does not enforce it under -t), so the work is
    // counted instead: before the fix the build took 8,170 steps.
    Chunks.steps = 0;
    var delegate = new ContentDelegate({ "item" => item, "mode" => "start" });
    var it = delegate.getContentIterator();
    var playlistSteps = Chunks.steps;
    Test.assertMessage(playlistSteps <= durs.size(),
        "playlist build walked the file list " + playlistSteps + " steps for 78 files");
    Test.assertEqual(it.size(), total);

    // Every part must sit exactly where Chunks.at() puts it, including the
    // short tails that many-file books are full of - in the playlist, and in
    // what a playback event for that part resolves to (#107's lookup).
    Chunks.steps = 0;
    var lookupSteps = 0;
    for (var k = 0; k < total; k += 23) {
        var before = Chunks.steps;
        var hit = delegate.lookup("ref" + k.toString());
        lookupSteps += Chunks.steps - before;
        var c = Chunks.at(durs, k);
        Test.assertEqual(it.startAt(k), c["start"]);
        Test.assertEqual(it.globalAt(k), k);
        Test.assertEqual(hit[1], c["start"]);
        Test.assertEqual(hit[4], c["cend"] - c["cstart"]);
        Test.assertMessage(!hit[3], "part " + k + " is not the final part");
    }
    var last = Chunks.at(durs, total - 1);
    Test.assertEqual(it.startAt(total - 1), last["start"]);
    Test.assertMessage(delegate.lookup("ref" + (total - 1).toString())[3], "last part is final");
    // The lookup finds the final part's start once per session and nothing more.
    Test.assertMessage(lookupSteps <= durs.size(),
        "playback lookups walked the file list " + lookupSteps + " steps for 78 files");

    BookStore.deleteBook(item);
    Application.Storage.deleteValue(Store.BOOK_INDEX);
    SleepTimer.deadline = null;
    SleepTimer.sessionMinutes = null;

    logger.debug("built a " + total + "-part playlist over 78 files, no watchdog");
    return true;
}

// ---------------------------------------------------------------------------
// #48: the login state machine, driven the way the keyboard drives it. On a
// device without WatchUi.TextPicker this is the path that used to die before a
// single character could be typed.
// ---------------------------------------------------------------------------
(:test)
function loginFlowCollectsAllThreeFields(logger) {
    var view = new LoginView();

    // Field 0 is seeded with the saved server URL (or https://), 1 and 2 are
    // collected fresh. setField is exactly what both keyboards call back into.
    view.setField(0, "https://shelf.example.com");
    view.setField(1, "tester");
    view.setField(2, "hunter2");

    // State 3 is "all fields in hand, submit" - reaching it means the flow
    // advanced through every field rather than stalling on one.
    Test.assertEqual(view.state(), 3);
    Test.assertEqual(view.creds().server, "https://shelf.example.com");
    Test.assertEqual(view.creds().username, "tester");
    Test.assertEqual(view.creds().password, "hunter2");

    // Cancelling from any field parks the flow instead of submitting.
    var v2 = new LoginView();
    v2.setField(0, "https://shelf.example.com");
    v2.cancelFlow();
    Test.assertEqual(v2.state(), 99);

    logger.debug("login collects server/user/password and honours cancel");
    return true;
}

// ---------------------------------------------------------------------------
// #57: the proxy-header collector, driven end to end, including the "empty
// name clears everything" gesture.
// ---------------------------------------------------------------------------
(:test)
function proxyHeaderFlowStoresAndClears(logger) {
    Application.Storage.deleteValue(Store.PROXY_NAME);
    Application.Storage.deleteValue(Store.PROXY_VALUE);

    var view = new ProxyHeaderView(null);
    view.setField(0, "X-Client-Authentication");
    Test.assertEqual(view.state(), 1);          // advanced to the secret
    view.setField(1, "s3cr3t");
    Test.assertEqual(view.state(), 2);          // ready to save
    ProxyHeader.save(view.name(), view.value());

    Test.assertMessage(AbsApi.hasProxyHeader(), "header is configured");
    Test.assertEqual(AbsApi.getOptions()[:headers]["X-Client-Authentication"], "s3cr3t");

    // An empty NAME must skip the secret prompt entirely and clear both halves.
    var v2 = new ProxyHeaderView(null);
    v2.setField(0, "");
    Test.assertEqual(v2.state(), 2);            // jumped past the secret
    ProxyHeader.save(v2.name(), v2.value());
    Test.assertMessage(!AbsApi.hasProxyHeader(), "cleared");
    Test.assertMessage(Application.Storage.getValue(Store.PROXY_VALUE) == null,
        "the secret must not survive");

    logger.debug("proxy header collected, applied to requests, and cleared");
    return true;
}

// ---------------------------------------------------------------------------
// #51: a book's recorded speed decides whether selecting a speed re-downloads
// it, and the compressed->source mapping is what keeps ABS progress honest.
// ---------------------------------------------------------------------------
(:test)
function playbackSpeedRoundTrips(logger) {
    var item = "__watchshelf_speed__";
    Application.Storage.deleteValue("trk:" + item);

    BookStore.ensureMeta(item, "Speedy", "Tester", [3600], 150);
    Test.assertEqual(BookStore.get(item)["speed"], 150);

    // A book recorded before b37 has no speed key and must read as 1.0x, so
    // its existing 1.0x chunks are not needlessly re-downloaded.
    Application.Storage.setValue("trk:" + item,
        { "title" => "Old", "author" => "T", "durs" => [3600], "first" => 0 });
    Test.assertEqual(PlaybackSpeed.normalize(BookStore.get(item)["speed"]), 100);

    // 60s of compressed audio at 1.5x is 90s of the ABS source timeline.
    Test.assertEqual(PlaybackSpeed.sourceSeconds(60, 150), 90);
    Test.assertEqual(PlaybackSpeed.sourceSeconds(60, 100), 60);

    Application.Storage.deleteValue("trk:" + item);
    logger.debug("speed persists, defaults to 1.0x on legacy books, maps to source");
    return true;
}

// COMPLETE may arrive after next() moved the cursor. START may arrive before
// it. Delayed and unknown refs must still be resolved by id regardless of order.
(:test)
function playbackCallbacksAroundCursor(logger) {
    DeleteFixtures.clear();
    var id = DeleteFixtures.BOOK;
    DeleteFixtures.downloaded(id, 300, 0);
    var it = new ContentIterator({ "item" => id, "mode" => "start" });
    it.positionAtBook(0, 15 + 255 * 180);
    Test.assertEqual(it.indexOf("__ws_del_ref_4_0"), 256);
    Test.assertEqual(it.indexOf("__ws_del_ref_3_63"), 255);
    Test.assertEqual(it.indexOf("__ws_del_ref_4_1"), 257);
    Test.assertEqual(it.indexOf("__ws_del_ref_0_3"), 3);
    Test.assertEqual(it.indexOf("missing"), -1);
    it.positionAtBook(0, 300 * 180);
    Test.assertEqual(it.indexOf("__ws_del_ref_4_43"), 299);
    Test.assertEqual(it.indexOf("missing"), -1);
    DeleteFixtures.clear();
    return true;
}

// Running out of parts keeps the place. Any other reset, also one after the
// book was finished, starts the playlist over.
(:test)
function resetAfterTheLastPartKeepsThePlace(logger) {
    DeleteFixtures.clear();
    var id = DeleteFixtures.BOOK;
    DeleteFixtures.downloaded(id, 10, 0);
    var delegate = new ContentDelegate({ "item" => id, "mode" => "start" });
    delegate.getContentIterator().positionAtBook(0, 5 * 180);
    Test.assertEqual(delegate.resetContentIterator().index(), 0);

    var last = 9 * 180;
    Progress.record(id, last + 60, 1000, false);
    delegate.getContentIterator().positionAtBook(0, last);
    delegate.getContentIterator().next();
    Test.assertEqual(delegate.getContentIterator().index(), 10);
    Test.assertEqual(delegate.resetContentIterator().index(), 9);

    // The replay writes nothing until it passes the saved position.
    delegate.syncProgress("__ws_del_ref_0_9", Media.SONG_EVENT_PAUSE, 15);
    Test.assertEqual(Progress.get(id)[0], last + 60);
    delegate.syncProgress("__ws_del_ref_0_9", Media.SONG_EVENT_PAUSE, 90);
    Test.assertEqual(Progress.get(id)[0], last + 90);

    delegate.syncProgress("__ws_del_ref_0_9", Media.SONG_EVENT_COMPLETE, -1);
    Test.assertMessage(Progress.isFinished(id), "the final part finishes the book");
    Test.assertEqual(delegate.resetContentIterator().index(), 0);

    DeleteFixtures.clear();
    SleepTimer.deadline = null;
    SleepTimer.sessionMinutes = null;
    return true;
}
