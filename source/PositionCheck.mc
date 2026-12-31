using Toybox.System;
using Toybox.Timer;

// Asks the server for a book's position when its menu opens, so Resume starts
// where another device stopped (issue #125). Playing first and comparing later
// is too late: the player is then already at the old place. The answer goes
// through the ordinary merge; this only decides how long Resume waits for it.
class PositionCheck {
    // Out of reach, a request fails by itself at once. This is for a slow
    // answer: after it, Resume plays the position the watch has.
    const WAIT_MS = 5000;

    private var mItem;
    private var mReady;
    private var mCb;
    private var mTimer;

    function initialize(itemId) {
        mItem = itemId;
        mReady = true;
    }

    function requestPull(itemId, cb) { AbsApi.getProgress(itemId, cb); }
    function startTimer(cb) {
        mTimer = new Timer.Timer();
        mTimer.start(cb, WAIT_MS, false);
    }

    function begin() {
        if (!AbsApi.isConfigured()) { return; }
        mReady = false;
        try {
            requestPull(mItem, method(:onPull));
        } catch (e) {
            System.println("position check failed: " + e.getErrorMessage());
            mReady = true;
        }
    }

    function ready() { return mReady; }

    // Invoke cb once the server answered, failed to, or took too long.
    function whenReady(cb) {
        if (mReady) { cb.invoke(); return; }
        mCb = cb;
        try {
            startTimer(method(:release));
        } catch (e) {
            release();
        }
    }

    // Drop a waiting callback. The answer itself is still merged.
    function cancel() {
        if (mTimer != null) { mTimer.stop(); mTimer = null; }
        mCb = null;
    }

    function onPull(code, data) {
        // Deleted while this was under way: do not give it progress again.
        if (AbsApi.progressAnswered(code, data) && Downloads.inBookIndex(mItem)
            && !Downloads.containsId(Downloads.deleteIds(), mItem)) {
            var pr = AbsApi.readProgress(data);
            if (pr != null) { Progress.mergeServer(mItem, pr[0], pr[1], pr[2]); }
        }
        release();
    }

    function release() {
        mReady = true;
        var cb = mCb;
        cancel();
        if (cb != null) { cb.invoke(); }
    }
}
