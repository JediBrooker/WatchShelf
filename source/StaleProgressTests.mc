using Toybox.Application;
using Toybox.Media;
using Toybox.Test;

// Issue #125: the book moved on from 31538 s to 38806 s on the phone while the
// watch still held the old position. Playing it on the watch stamped the old
// position "now", which beat the phone's and overwrote it on the server.
// Real playback callbacks, merge and Storage run below; only transport is
// replaced.
(:test)
class StaleLiveHarness extends LiveProgressWorker {
    var callback;
    var pulls = 0;
    var pushes = [];
    function initialize() { LiveProgressWorker.initialize(); }
    function requestPull(id, cb) { callback = cb; pulls += 1; }
    function requestPush(id, pos, duration, ts, finished, cb) { callback = cb; pushes.add(pos); }
    function respond(code, data) { var cb = callback; callback = null; cb.invoke(code, data); }
}

(:test)
module StaleFixtures {
    const BOOK = "__stale_test__";
    const OLD = 31538;      // where the watch was, in the part at 31500
    const PHONE = 38806;    // where the phone got to, in the part at 38700
    const OLD_REF = "__stale_old__";
    const PHONE_REF = "__stale_phone__";
    var mServer;
    var mToken;
    var mIndex;

    function clear() {
        BookStore.deleteBook(BOOK);
        Progress.remove(BOOK);
        Progress.clearConflicts();
        LiveProgress.worker = null;
    }
    // Synced a day ago at OLD, with both parts downloaded.
    function setup() {
        clear();
        mServer = Application.Storage.getValue(Store.SERVER);
        mToken = Application.Storage.getValue(Store.TOKEN);
        mIndex = Application.Storage.getValue(Store.BOOK_INDEX);
        AbsApi.saveLogin("https://stale.invalid", "token");
        var durs = [31500, 18000];
        BookStore.ensureMeta(BOOK, "Book", "Author", durs, 100);
        BookStore.saveChunk(BOOK, Chunks.indexAt(durs, OLD), OLD_REF);
        BookStore.saveChunk(BOOK, Chunks.indexAt(durs, PHONE), PHONE_REF);
        Application.Storage.setValue(Store.BOOK_INDEX, [BOOK]);
        Progress.mergeServer(BOOK, OLD, Progress.nowSec() - 86400, false);
        LiveProgress.worker = new StaleLiveHarness();
        return LiveProgress.worker;
    }
    function restore(key, value) {
        if (value == null) { Application.Storage.deleteValue(key); }
        else { Application.Storage.setValue(key, value); }
    }
    function teardown() {
        clear();
        restore(Store.SERVER, mServer);
        restore(Store.TOKEN, mToken);
        restore(Store.BOOK_INDEX, mIndex);
    }
    function play(mode) { return new ContentDelegate({ "item" => BOOK, "mode" => mode }); }
    // The phone stopped five minutes ago.
    function phone() { return remote(PHONE, Progress.nowSec() - 300); }
    function remote(pos, ts) {
        return { "currentTime" => pos, "lastUpdate" => ts, "duration" => 49500, "isFinished" => false };
    }
    function position() { return Progress.get(BOOK)[0]; }
    function dirty() { return Progress.get(BOOK)[2]; }
}

(:test)
function staleResumeDoesNotOverwriteThePhone(logger) {
    var live = StaleFixtures.setup();
    StaleFixtures.play("resume").onSong(StaleFixtures.OLD_REF, Media.SONG_EVENT_PAUSE, 60);
    live.respond(200, StaleFixtures.phone());
    Test.assertEqual(live.pushes.size(), 0);
    Test.assertEqual(StaleFixtures.position(), StaleFixtures.PHONE);
    Test.assertMessage(!StaleFixtures.dirty(), "nothing left to push");
    Test.assertMessage(Progress.conflicts() == null, "not the clock problem #61 counts");
    StaleFixtures.teardown();
    return true;
}

// The player carries on from the old place, so its later events must not write
// either, until it gets past the phone.
(:test)
function staleSessionStaysQuietUntilItPassesThePhone(logger) {
    var live = StaleFixtures.setup();
    var delegate = StaleFixtures.play("resume");
    delegate.onSong(StaleFixtures.OLD_REF, Media.SONG_EVENT_PLAYBACK_NOTIFY, 60);
    live.respond(200, StaleFixtures.phone());
    delegate.onSong(StaleFixtures.OLD_REF, Media.SONG_EVENT_PLAYBACK_NOTIFY, 75);
    delegate.onSong(StaleFixtures.OLD_REF, Media.SONG_EVENT_STOP, 80);
    Test.assertEqual(live.pushes.size(), 0);
    Test.assertEqual(StaleFixtures.position(), StaleFixtures.PHONE);

    delegate.onSong(StaleFixtures.PHONE_REF, Media.SONG_EVENT_PAUSE, 120);
    Test.assertEqual(live.pushes.size(), 1);
    Test.assertEqual(live.pushes[0], 38820);
    StaleFixtures.teardown();
    return true;
}

// Going back on purpose still works: that is what Play from start is.
(:test)
function staleGuardLeavesPlayFromStartAlone(logger) {
    var live = StaleFixtures.setup();
    var delegate = StaleFixtures.play("start");
    delegate.onSong(StaleFixtures.OLD_REF, Media.SONG_EVENT_PLAYBACK_NOTIFY, 15);
    live.respond(200, StaleFixtures.phone());
    delegate.onSong(StaleFixtures.OLD_REF, Media.SONG_EVENT_PLAYBACK_NOTIFY, 30);
    Test.assertEqual(live.pushes.size(), 1);
    Test.assertEqual(live.pushes[0], 31530);
    StaleFixtures.teardown();
    return true;
}

// Nobody else moved the book, so a rewind on the watch is the newest word.
(:test)
function rewindOnTheWatchStillReachesTheServer(logger) {
    var live = StaleFixtures.setup();
    // The time of that last sync, not "a day ago" again: a second later it
    // would look as if another device had moved the book.
    var synced = Progress.get(StaleFixtures.BOOK)[1];
    StaleFixtures.play("start").onSong(StaleFixtures.OLD_REF, Media.SONG_EVENT_PAUSE, 10);
    live.respond(200, StaleFixtures.remote(StaleFixtures.OLD, synced));
    Test.assertEqual(live.pushes.size(), 1);
    Test.assertEqual(live.pushes[0], 31510);
    StaleFixtures.teardown();
    return true;
}

// The watch's own earlier push is not "another device moved on", also when it
// lands while a newer position (here a skip back) is already waiting.
(:test)
function rewindDuringAPushIsNotUndoneByThatPush(logger) {
    StaleFixtures.setup();
    var now = Progress.nowSec();
    Progress.record(StaleFixtures.BOOK, 31600, now - 60, false);
    Progress.record(StaleFixtures.BOOK, 31570, now - 30, false);
    Progress.markClean(StaleFixtures.BOOK, now - 60, 31600, false);
    Progress.mergeServer(StaleFixtures.BOOK, 31600, now - 60, false);
    Test.assertEqual(StaleFixtures.position(), 31570);
    Test.assertMessage(StaleFixtures.dirty(), "the skip back is still to be pushed");
    StaleFixtures.teardown();
    return true;
}

// Listening further on the watch, offline, beats a shorter listen elsewhere.
(:test)
function furtherOfflineListenBeatsAnEarlierPhoneListen(logger) {
    StaleFixtures.setup();
    var now = Progress.nowSec();
    Progress.record(StaleFixtures.BOOK, 34000, now, false);
    Progress.mergeServer(StaleFixtures.BOOK, 31700, now - 3600, false);
    Test.assertEqual(StaleFixtures.position(), 34000);
    StaleFixtures.teardown();
    return true;
}

// Unsent progress saved by an older build does not say what it was based on:
// it keeps the plain newest-wins rule.
(:test)
function unsentProgressFromAnOlderBuildKeepsNewestWins(logger) {
    StaleFixtures.setup();
    var now = Progress.nowSec();
    Progress.save({ StaleFixtures.BOOK => [StaleFixtures.OLD, now, true, false] });
    Progress.mergeServer(StaleFixtures.BOOK, StaleFixtures.PHONE, now - 300, false);
    Test.assertEqual(StaleFixtures.position(), StaleFixtures.OLD);
    StaleFixtures.teardown();
    return true;
}

// A push is a blind write: without an answer to the check it must wait.
(:test)
function livePushWaitsForASuccessfulCheck(logger) {
    var live = StaleFixtures.setup();
    var delegate = StaleFixtures.play("resume");
    delegate.onSong(StaleFixtures.OLD_REF, Media.SONG_EVENT_PLAYBACK_NOTIFY, 60);
    live.respond(502, null);
    Test.assertEqual(live.pushes.size(), 0);
    Test.assertMessage(StaleFixtures.dirty(), "kept for the next try");
    delegate.onSong(StaleFixtures.OLD_REF, Media.SONG_EVENT_PLAYBACK_NOTIFY, 75);
    Test.assertEqual(live.pulls, 2);
    live.respond(200, {});
    Test.assertEqual(live.pushes.size(), 1);
    StaleFixtures.teardown();
    return true;
}

// A pause is when someone picks up the phone, even a short one.
(:test)
function liveChecksAgainAfterAPause(logger) {
    var live = StaleFixtures.setup();
    var delegate = StaleFixtures.play("resume");
    delegate.onSong(StaleFixtures.OLD_REF, Media.SONG_EVENT_PAUSE, 60);
    live.respond(200, {});
    live.respond(200, { "ok" => true });
    Test.assertEqual(live.pulls, 1);
    delegate.onSong(StaleFixtures.OLD_REF, Media.SONG_EVENT_RESUME, 60);
    delegate.onSong(StaleFixtures.OLD_REF, Media.SONG_EVENT_PLAYBACK_NOTIFY, 75);
    Test.assertEqual(live.pulls, 2);
    StaleFixtures.teardown();
    return true;
}

// The phone was out of reach while playing, then "Sync now".
(:test)
function staleUnsentProgressLosesInASync(logger) {
    var live = StaleFixtures.setup();
    StaleFixtures.play("resume").onSong(StaleFixtures.OLD_REF, Media.SONG_EVENT_PAUSE, 60);
    var sync = new PodcastProgressHarness();
    sync.start(sync.method(:done));
    sync.respond(200, StaleFixtures.phone());
    Test.assertEqual(sync.pushes, 0);
    Test.assertEqual(sync.completed, 1);
    Test.assertEqual(StaleFixtures.position(), StaleFixtures.PHONE);
    StaleFixtures.teardown();
    return true;
}

(:test)
function syncDoesNotPushAfterAFailedCheck(logger) {
    StaleFixtures.setup();
    Progress.record(StaleFixtures.BOOK, 31600, Progress.nowSec(), false);
    var sync = new PodcastProgressHarness();
    sync.start(sync.method(:done));
    sync.respond(502, null);
    Test.assertEqual(sync.pushes, 0);
    Test.assertEqual(sync.completed, 1);
    Test.assertMessage(StaleFixtures.dirty(), "kept for the next sync");
    StaleFixtures.teardown();
    return true;
}

(:test)
function syncCountsBooksWhoseProgressFailed(logger) {
    StaleFixtures.setup();
    var sync = new PodcastProgressHarness();
    sync.start(sync.method(:done));
    sync.respond(502, null);
    Test.assertEqual(sync.failures(), 1);

    Progress.record(StaleFixtures.BOOK, 31600, Progress.nowSec(), false);
    sync = new PodcastProgressHarness();
    sync.start(sync.method(:done));
    sync.respond(200, {});
    sync.respond(500, null);
    Test.assertEqual(sync.failures(), 1);

    sync = new PodcastProgressHarness();
    sync.start(sync.method(:done));
    sync.respond(200, {});
    sync.respond(200, {});
    Test.assertEqual(sync.failures(), 0);
    StaleFixtures.teardown();
    return true;
}

// ---- opening a book asks the server first --------------------------------

(:test)
class PositionCheckHarness extends PositionCheck {
    var callback;
    var timeout;
    function initialize(itemId) { PositionCheck.initialize(itemId); }
    function requestPull(itemId, cb) { callback = cb; }
    function startTimer(cb) { timeout = cb; }
}

(:test)
class BookActionHarness extends BookActionMenuDelegate {
    var check;
    var played = [];
    var flashed = [];
    var syncs = 0;
    function initialize(itemId) { BookActionMenuDelegate.initialize(itemId); }
    function createCheck(itemId) { check = new PositionCheckHarness(itemId); return check; }
    function flash(rez) { flashed.add(rez); }
    function syncNow() { syncs += 1; }
    function launchPlayback(mode) { played.add(mode); }
    function tap(id) { onSelect(new Toybox.WatchUi.MenuItem(id, null, id, null)); }
}

(:test)
function openingABookTakesThePhonePosition(logger) {
    StaleFixtures.setup();
    var menu = new BookActionHarness(StaleFixtures.BOOK);
    menu.check.callback.invoke(200, StaleFixtures.phone());
    Test.assertEqual(StaleFixtures.position(), StaleFixtures.PHONE);
    menu.tap("resume");
    Test.assertEqual(menu.played.size(), 1);
    Test.assertEqual(menu.flashed.size(), 0);
    StaleFixtures.teardown();
    return true;
}

(:test)
function resumeWaitsForTheCheck(logger) {
    StaleFixtures.setup();
    var menu = new BookActionHarness(StaleFixtures.BOOK);
    menu.tap("resume");
    Test.assertEqual(menu.played.size(), 0);
    Test.assertEqual(menu.flashed[0], Rez.Strings.checkingPosition);
    menu.check.callback.invoke(200, StaleFixtures.phone());
    Test.assertEqual(menu.played.size(), 1);
    Test.assertEqual(StaleFixtures.position(), StaleFixtures.PHONE);
    menu.check.timeout.invoke();
    Test.assertEqual(menu.played.size(), 1);
    StaleFixtures.teardown();
    return true;
}

// Out of reach or slow: play what the watch knows, as before.
(:test)
function resumePlaysWithoutAnAnswer(logger) {
    StaleFixtures.setup();
    var menu = new BookActionHarness(StaleFixtures.BOOK);
    menu.tap("resume");
    menu.check.callback.invoke(-104, null);
    Test.assertEqual(menu.played.size(), 1);

    menu = new BookActionHarness(StaleFixtures.BOOK);
    menu.tap("resume");
    menu.check.timeout.invoke();
    Test.assertEqual(menu.played.size(), 1);
    Test.assertEqual(StaleFixtures.position(), StaleFixtures.OLD);
    StaleFixtures.teardown();
    return true;
}

(:test)
function leavingTheBookCancelsAWaitingResume(logger) {
    StaleFixtures.setup();
    var menu = new BookActionHarness(StaleFixtures.BOOK);
    menu.tap("resume");
    menu.tap("start");
    menu.check.callback.invoke(200, StaleFixtures.phone());
    Test.assertEqual(menu.played.size(), 1);
    Test.assertEqual(menu.played[0], "start");
    StaleFixtures.teardown();
    return true;
}

(:test)
function resumeStopsWhenThePhoneFinishedTheBook(logger) {
    StaleFixtures.setup();
    var menu = new BookActionHarness(StaleFixtures.BOOK);
    var done = StaleFixtures.phone();
    done["isFinished"] = true;
    menu.tap("resume");
    menu.check.callback.invoke(200, done);
    Test.assertEqual(menu.played.size(), 0);
    Test.assertEqual(menu.flashed[1], Rez.Strings.alreadyFinished);
    StaleFixtures.teardown();
    return true;
}

// The phone got past the last part on the watch: there is nothing to play.
(:test)
function resumeSyncsWhenThePartIsNotOnTheWatch(logger) {
    StaleFixtures.setup();
    var menu = new BookActionHarness(StaleFixtures.BOOK);
    menu.check.callback.invoke(200, StaleFixtures.remote(45000, Progress.nowSec() - 300));
    menu.tap("resume");
    Test.assertEqual(menu.played.size(), 0);
    Test.assertEqual(menu.syncs, 1);
    Test.assertEqual(menu.flashed[0], Rez.Strings.partNotOnWatch);
    StaleFixtures.teardown();
    return true;
}

(:test)
function aLateAnswerDoesNotBringADeletedBookBack(logger) {
    StaleFixtures.setup();
    var menu = new BookActionHarness(StaleFixtures.BOOK);
    BookStore.removeFromIndex(StaleFixtures.BOOK);
    Progress.remove(StaleFixtures.BOOK);
    menu.check.callback.invoke(200, StaleFixtures.phone());
    Test.assertMessage(Progress.get(StaleFixtures.BOOK) == null, "no progress for a deleted book");
    StaleFixtures.teardown();
    return true;
}

// Marking a book finished on the phone leaves its position where it was.
(:test)
function staleResumeDoesNotReopenABookMarkedFinished(logger) {
    var live = StaleFixtures.setup();
    var delegate = StaleFixtures.play("resume");
    delegate.onSong(StaleFixtures.OLD_REF, Media.SONG_EVENT_PLAYBACK_NOTIFY, 60);
    var marked = StaleFixtures.remote(StaleFixtures.OLD, Progress.nowSec() - 300);
    marked["isFinished"] = true;
    live.respond(200, marked);
    delegate.onSong(StaleFixtures.OLD_REF, Media.SONG_EVENT_PLAYBACK_NOTIFY, 75);
    Test.assertEqual(live.pushes.size(), 0);
    Test.assertMessage(Progress.isFinished(StaleFixtures.BOOK), "still finished");
    StaleFixtures.teardown();
    return true;
}
