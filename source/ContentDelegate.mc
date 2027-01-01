using Toybox.Application;
using Toybox.Media;
using Toybox.System;

// Bridges the native media player to our downloaded chapter tracks and pushes
// playback position back to Audiobookshelf.
class ContentDelegate extends Media.ContentDelegate {

    // Falling back more than this many seconds is a skip, not rounding.
    const REWIND_SLACK = 5;

    private var mIterator;
    private var mBookInfo;       // [duration,finalStart,speed] of mSelectedItem, lazy
    private var mArt;
    private var mArgs;           // args for the NEXT iterator reset
    private var mSelectedItem;   // one book for this playback session
    private var mResumeGuardItem;
    private var mResumeFloor;    // exact saved position while first part replays
    private var mResumeGuardActive;
    private var mResumeHigh;     // furthest position in that replay, null without one
    private var mReplayStart;    // start of the part that replays, null until it begins
    private var mSeen;           // the saved entry as this session last saw it
    private var mFromStart;      // playing from the start on purpose
    private var mSessionFinishedItem; // final COMPLETE is terminal for this delegate
    private var mAwaitingResetStart;   // reset-after-final clears latch on START

    // args is the payload passed to Media.startPlayback (our BookActionMenu
    // sends { item, mode }); null when playback is launched from the native
    // Music widget. It flows on to the ContentIterator to position the cursor.
    function initialize(args) {
        ContentDelegate.initialize();
        mArgs = resolveArgs(args);
        mSelectedItem = (mArgs != null) ? mArgs["item"] : null;
        mBookInfo = null;
        mArt = new PlayerArt(mSelectedItem);
        mResumeGuardItem = null;
        mResumeFloor = 0;
        mResumeHigh = null;
        mReplayStart = null;
        mResumeGuardActive = false;
        mSessionFinishedItem = null;
        mAwaitingResetStart = false;
        setResumeGuard(mArgs);
        mSeen = (mSelectedItem != null) ? Progress.get(mSelectedItem) : null;
        mFromStart = (mArgs != null) && (mArgs["mode"] != null) && mArgs["mode"].equals("start");
        LiveProgress.recheck(mSelectedItem);
        SleepTimer.arm();
        resetContentIterator();
    }

    // Resolve a native-widget launch to one concrete book. Finished books are
    // never resumed at their duration (the old path mapped that to the final
    // part); an explicit stale Resume request degrades to start-over instead.
    function resolveArgs(args) {
        if (args != null) {
            var itemId = args["item"];
            var mode = args["mode"];
            if ((itemId != null) && (mode != null) && mode.equals("resume") &&
                Progress.isFinished(itemId)) {
                return { "item" => itemId, "mode" => "start" };
            }
            return args;
        }
        var r = Progress.bestResume();
        if (r != null) { return { "item" => r[0], "mode" => "resume" }; }
        var index = Application.Storage.getValue(Store.BOOK_INDEX);
        if ((index != null) && (index.size() > 0)) {
            return { "item" => index[0], "mode" => "start" };
        }
        return null;
    }

    function setResumeGuard(args) {
        if (args == null) { return; }
        var itemId = args["item"];
        var mode = args["mode"];
        if ((itemId == null) || (mode == null) || !mode.equals("resume")) { return; }
        var e = Progress.get(itemId);
        if ((e != null) && !Progress.entryFinished(e) && (e[0] > 0)) {
            mResumeGuardItem = itemId;
            mResumeFloor = e[0];
            mResumeHigh = 0;
            mReplayStart = null;
            mResumeGuardActive = true;
        }
    }

    function getContentIterator() {
        return mIterator;
    }

    function resetContentIterator() {
        var isReset = mIterator != null;
        // The player also resets when it runs out of parts, for example on a
        // skip from the last one. That is not a wish to start over: keep the
        // place, unless the book was just finished.
        var ranOut = isReset && (mSessionFinishedItem == null) &&
            (mIterator.index() >= mIterator.size() - 1);
        mIterator = new ContentIterator(mArgs);
        // Garmin defines resetContentIterator as resetting to the beginning of
        // the CURRENT playlist. Consume the one-shot resume mode after initial
        // construction, but retain the selected-book filter for later resets.
        if ((mArgs != null) && (mArgs["item"] != null)) {
            mArgs = { "item" => mArgs["item"], "mode" => "start" };
        }
        // A later system reset is an intentional jump to playlist start, so an
        // old exact-resume floor must not suppress that new session's writes.
        // The constructor's first call keeps the guard set above.
        if (isReset) {
            mResumeGuardItem = null;
            mResumeFloor = 0;
            mResumeGuardActive = false;
            mFromStart = !ranOut;
            // Keep the final-event latch through the reset itself so trailing
            // callbacks from the completed iteration remain harmless. The
            // first START from the reset playlist proves a genuine restart.
            if (mSessionFinishedItem != null) { mAwaitingResetStart = true; }
            if (ranOut) {
                mIterator.toLast();
                // Replaying the last part must not move the saved position back.
                setResumeGuard({ "item" => mSelectedItem, "mode" => "resume" });
            }
        }
        return mIterator;
    }

    // Playback events. playbackPosition is seconds WITHIN the current chapter
    // track; ABS wants book-absolute time, so we add the chunk's start offset
    // from its book's BookStore record. We push progress on
    // notify/pause/stop/complete using the CONFIRMED named enum
    // (Media.SONG_EVENT_PLAYBACK_NOTIFY=3, COMPLETE=4, STOP=5, PAUSE=6)
    // rather than magic numbers.
    function onSong(refId, songEvent, playbackPosition) {
        // The native play button resumes the same delegate after a pause;
        // unlike the book-menu Resume action it does not run initialize().
        // Do not use START here: that also occurs at every part boundary.
        if (songEvent == Media.SONG_EVENT_RESUME) {
            SleepTimer.arm();
            LiveProgress.recheck(mSelectedItem);
            return;
        }
        if (songEvent == Media.SONG_EVENT_START) {
            if (mAwaitingResetStart) {
                mSessionFinishedItem = null;
                mAwaitingResetStart = false;
            }
            noteReplay(refId);
            mArt.show();
            return;
        }
        if (songEvent == Media.SONG_EVENT_PLAYBACK_NOTIFY ||
            songEvent == Media.SONG_EVENT_COMPLETE ||
            songEvent == Media.SONG_EVENT_STOP ||
            songEvent == Media.SONG_EVENT_PAUSE) {
            syncProgress(refId, songEvent, playbackPosition);
        }
    }

    // [bookDuration, finalPartStart, speed] for the selected book, read once
    // per playback session (the downloaded set can't change while the player
    // is running - syncs and playback are separate app modes). bookDuration is
    // the sum of the book's per-file durations, or null on records from older
    // builds.
    function ensureBookInfo() {
        if (mBookInfo != null) { return; }
        var meta = BookStore.get(mSelectedItem);
        var total = null;
        var finalStart = null;
        if ((meta != null) && (meta["durs"] != null)) {
            var durs = meta["durs"];
            total = 0;
            for (var d = 0; d < durs.size(); ++d) { total += durs[d]; }
            var n = Chunks.total(durs);
            if (n > 0) {
                var last = Chunks.at(durs, n - 1);
                if (last != null) { finalStart = last["start"]; }
            }
        }
        // ACTIVE variant's speed - meta["speed"] is only the primary slot's,
        // and the book may be playing the alternate.
        mBookInfo = [total, finalStart, BookStore.activeSpeed(mSelectedItem)];
    }

    // [itemId,start,bookDuration,isActualFinalPart,chunkSpan,speed] for one
    // part of the selected book, or null. The iterator's playlist already
    // holds every part's start and span, so read them from there: building a
    // whole-book refId table from Storage on the first START did work
    // proportional to the book inside one callback, which can trip the
    // watchdog on a long book (#107).
    function lookup(refId) {
        if (mSelectedItem == null) { return null; }
        var i = mIterator.indexOf(refId);
        if (i < 0) { return null; }
        ensureBookInfo();
        var start = mIterator.startAt(i);
        return [mSelectedItem, start, mBookInfo[0],
            (mBookInfo[1] != null) && (start == mBookInfo[1]),
            mIterator.spanAt(i), mBookInfo[2]];
    }

    // Another device's position replaced ours while this session plays on from
    // the old place (issue #125). Hold this session's writes until it gets past
    // that position, like the replay after a resume.
    function followServer(itemId) {
        var e = Progress.get(itemId);
        var changed = (e != null) && ((mSeen == null) || (e[0] != mSeen[0]) || (e[1] != mSeen[1]));
        mSeen = e;
        if (changed && !mFromStart) {
            mResumeGuardItem = itemId;
            // Finished elsewhere: only finishing it here too may write.
            mResumeFloor = Progress.entryFinished(e) ? 2147483647 : e[0];
            mResumeHigh = null; // not a replay: going back does not end this one
            mResumeGuardActive = true;
        }
    }

    // A part begins while the guard may be on. The first one is the replay. When
    // it begins again, how far it got before no longer shows a skip back.
    function noteReplay(refId) {
        if (mResumeHigh == null) { return; }
        mResumeHigh = 0;
        if (mReplayStart == null) {
            var i = mIterator.indexOf(refId);
            if (i >= 0) { mReplayStart = mIterator.startAt(i); }
        }
    }

    // The replay after a resume only moves forward, so going back is the
    // listener's choice: into a part before the one that replays, or within this
    // part. A STOP does not count within the part, because its position is not
    // reliable.
    function wentBack(hit, songEvent, absolute) {
        if (mResumeHigh == null) { return false; }
        if (absolute > mResumeHigh) { mResumeHigh = absolute; }
        var earlierPart = (mReplayStart != null) && (hit[1] < mReplayStart);
        var skippedBack = (songEvent != Media.SONG_EVENT_STOP) &&
            (absolute + REWIND_SLACK < mResumeHigh);
        return earlierPart || skippedBack;
    }

    function syncProgress(refId, songEvent, positionInChapter) {
        var hit = lookup(refId);
        if (hit == null) { return; }
        var finished = (songEvent == Media.SONG_EVENT_COMPLETE) && hit[3];
        // Some firmware delivers a trailing notify/pause/stop for the final
        // cached part after its COMPLETE (and retained repeat state can even
        // start that same part again). Final completion is terminal for this
        // delegate: never let a later callback clear isFinished or move the
        // resume cursor backward. An explicit Start/Resume creates a fresh
        // ContentDelegate and therefore a fresh session latch.
        if ((mSessionFinishedItem != null) &&
            hit[0].equals(mSessionFinishedItem)) {
            return;
        }
        var speed = (hit.size() > 5) ? PlaybackSpeed.normalize(hit[5]) : PlaybackSpeed.NORMAL;
        var absolute = hit[1] + PlaybackSpeed.sourceSeconds(positionInChapter, speed);
        // A final COMPLETE is authoritative even on firmware that reports a
        // zero/rounded playbackPosition for AAC. Garmin also permits the
        // PLAYBACK_POSITION_END sentinel (-1) on COMPLETE; use the derived
        // chunk span for every completed non-final part so it can never push a
        // one-second-backward resume cursor between parts.
        if (finished && (hit[2] != null)) {
            absolute = hit[2];
        } else if ((songEvent == Media.SONG_EVENT_COMPLETE) &&
                   (hit.size() > 4) && (hit[4] != null) && (hit[4] > 0)) {
            absolute = hit[1] + hit[4];
        } else if ((hit[2] != null) && (absolute > hit[2])) {
            absolute = hit[2];
        }
        if (absolute < 0) { absolute = 0; }

        followServer(hit[0]);
        // Chunk-aligned resume deliberately replays up to ~3 minutes. Until it
        // catches the exact saved point, suppress local and ABS writes so that
        // replay cannot move the user's cross-device position backward. An
        // explicit Play-from-start session has no guard and may regress.
        if (mResumeGuardActive && (mResumeGuardItem != null) &&
            hit[0].equals(mResumeGuardItem)) {
            if (!finished && (absolute < mResumeFloor) && !wentBack(hit, songEvent, absolute)) { return; }
            mResumeGuardActive = false;
        }
        if (finished) {
            mSessionFinishedItem = hit[0];
        }
        // Persist the position LOCALLY first (survives being offline, and even
        // an app kill mid-listen). The live push then clears the dirty flag if
        // it reaches ABS; if it doesn't (phoneless run), it stays queued and the
        // next sync flushes it. Same timestamp is used for both so the flush and
        // the eventual cross-device merge agree on when this was played.
        var ts = Progress.nowSec();
        Progress.record(hit[0], absolute, ts, finished);
        mSeen = Progress.get(hit[0]);
        // The book's total duration (hit[2]) lets ABS compute a progress
        // fraction; null (older record without durations) keeps ABS's stored
        // duration.
        if (AbsApi.isConfigured()) {
            LiveProgress.submit(hit[0]);
        }
    }

    function onShuffle() {
        mIterator.toggleShuffle();
    }

    // Audiobooks have no thumbs/ads, but the base class may call these.
    function onThumbsUp(refId) {}
    function onThumbsDown(refId) {}
    function onRepeat() {}
}
