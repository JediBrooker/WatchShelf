using Toybox.Media;
using Toybox.Test;

// Resume replays from the start of the part holding the saved position. That
// replay must not move the saved position back, but a skip back must.
(:test)
module ResumeGuardFixtures {
    const BOOK = "__ws_resume_guard";
    const SAVED = 1965; // inside part 10 (1800..1980)

    function ref(k) { return "__resume_guard_ref" + k.toString(); }

    function clear() {
        BookStore.removeFromIndex(BOOK); BookStore.deleteBook(BOOK); Progress.remove(BOOK);
    }

    // Resume a one-hour book that has parts 0-10 on the watch.
    function resume() {
        clear();
        BookStore.ensureMeta(BOOK, "Guard", "Test", [3600], 100);
        for (var k = 0; k <= 10; ++k) { BookStore.saveChunk(BOOK, k, ref(k)); }
        BookStore.addToIndex(BOOK);
        Progress.record(BOOK, SAVED, 100, false);
        return new ContentDelegate({ "item" => BOOK, "mode" => "resume" });
    }

    // Send one player event and return the position saved after it.
    function savedAfter(delegate, k, songEvent, positionInPart) {
        delegate.onSong(ref(k), songEvent, positionInPart);
        return Progress.get(BOOK)[0];
    }
}

(:test)
function resumeReplayDoesNotMoveSavedPositionBack(logger) {
    var d = ResumeGuardFixtures.resume();
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_PLAYBACK_NOTIFY, 100), ResumeGuardFixtures.SAVED);
    // A position a little behind the last one is rounding, not a skip.
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_PAUSE, 98), ResumeGuardFixtures.SAVED);
    // Past the saved position, saving starts again.
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_PLAYBACK_NOTIFY, 170), 1800 + 170);
    ResumeGuardFixtures.clear(); return true;
}

(:test)
function resumeKeepsSkipBackInsideThePart(logger) {
    var d = ResumeGuardFixtures.resume();
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_PLAYBACK_NOTIFY, 100), ResumeGuardFixtures.SAVED);
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_PAUSE, 40), 1800 + 40);
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_PLAYBACK_NOTIFY, 50), 1800 + 50);
    ResumeGuardFixtures.clear(); return true;
}

(:test)
function resumeKeepsPreviousIntoAnEarlierPart(logger) {
    var d = ResumeGuardFixtures.resume();
    d.onSong(ResumeGuardFixtures.ref(10), Media.SONG_EVENT_START, 0);
    d.onSong(ResumeGuardFixtures.ref(9), Media.SONG_EVENT_START, 0);
    // Part 9 is 1620..1800.
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 9, Media.SONG_EVENT_PLAYBACK_NOTIFY, 30), 1620 + 30);
    ResumeGuardFixtures.clear(); return true;
}

(:test)
function resumeIgnoresBackwardStopDuringReplay(logger) {
    var d = ResumeGuardFixtures.resume();
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_PLAYBACK_NOTIFY, 100), ResumeGuardFixtures.SAVED);
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_STOP, 0), ResumeGuardFixtures.SAVED);
    ResumeGuardFixtures.clear(); return true;
}

// The player resets when it runs out of parts, and the last one replays.
(:test)
function replayAfterTheLastPartDoesNotMoveSavedPositionBack(logger) {
    var d = ResumeGuardFixtures.resume();
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_COMPLETE, 180), 1980);
    d.resetContentIterator();
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_PLAYBACK_NOTIFY, 15), 1980);
    ResumeGuardFixtures.clear(); return true;
}

// The same part starting again is another replay, not a skip back.
(:test)
function restartingThePartDoesNotMoveSavedPositionBack(logger) {
    var d = ResumeGuardFixtures.resume();
    d.onSong(ResumeGuardFixtures.ref(10), Media.SONG_EVENT_PLAYBACK_NOTIFY, 100);
    d.onSong(ResumeGuardFixtures.ref(10), Media.SONG_EVENT_STOP, 105);
    d.onSong(ResumeGuardFixtures.ref(10), Media.SONG_EVENT_START, 0);
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_PLAYBACK_NOTIFY, 15), ResumeGuardFixtures.SAVED);
    // A skip back in that replay still counts.
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_PLAYBACK_NOTIFY, 90), ResumeGuardFixtures.SAVED);
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_PAUSE, 40), 1800 + 40);
    ResumeGuardFixtures.clear(); return true;
}

// Some firmware sends one more event for the last part after the reset.
(:test)
function lateStopBeforeTheReplayDoesNotMoveSavedPositionBack(logger) {
    var d = ResumeGuardFixtures.resume();
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_COMPLETE, 180), 1980);
    d.resetContentIterator();
    d.onSong(ResumeGuardFixtures.ref(10), Media.SONG_EVENT_STOP, 179);
    d.onSong(ResumeGuardFixtures.ref(10), Media.SONG_EVENT_START, 0);
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_PLAYBACK_NOTIFY, 15), 1980);
    ResumeGuardFixtures.clear(); return true;
}

// The watch dropped part 10 from its cache, so part 9 is the one that replays.
(:test)
function replayWithoutTheLastPartDoesNotMoveSavedPositionBack(logger) {
    ResumeGuardFixtures.resume();
    Progress.record(ResumeGuardFixtures.BOOK, 1700, 100, false);
    var d = new ContentDelegate({ "item" => ResumeGuardFixtures.BOOK, "mode" => "resume" });
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 9, Media.SONG_EVENT_COMPLETE, 180), 1800);
    Test.assertMessage(d.getContentIterator().next() == null, "nothing after part 9");
    d.resetContentIterator();
    d.onSong(ResumeGuardFixtures.ref(9), Media.SONG_EVENT_START, 0);
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 9, Media.SONG_EVENT_PLAYBACK_NOTIFY, 15), 1800);
    // Going back from there is still the listener's choice. Part 8 is 1440..1620.
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 8, Media.SONG_EVENT_PLAYBACK_NOTIFY, 30), 1440 + 30);
    ResumeGuardFixtures.clear(); return true;
}

// Another device got further while this one replays: going back here must not
// overwrite its position.
(:test)
function goingBackKeepsAnotherDevicesPosition(logger) {
    var d = ResumeGuardFixtures.resume();
    Progress.mergeServer(ResumeGuardFixtures.BOOK, 3000, 200, false);
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_PLAYBACK_NOTIFY, 100), 3000);
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 10, Media.SONG_EVENT_PAUSE, 40), 3000);
    Test.assertEqual(ResumeGuardFixtures.savedAfter(d, 9, Media.SONG_EVENT_PLAYBACK_NOTIFY, 30), 3000);
    Progress.clearConflicts();
    ResumeGuardFixtures.clear(); return true;
}
