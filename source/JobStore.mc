using Toybox.Application;

// Persistent store for QUEUED download jobs - one job per Storage key, plus a
// small index, mirroring BookStore's layout:
//
//   "jobidx"        => [ itemId, ... ]
//   "job:" + itemId => { "inos" => [str], "durs" => [num], "title" => str,
//                        "author" => str or null, "speed" => integer percent,
//                        "base" => num,
//                        "done" => num, "gen" => num }
// `base` and `done` are GLOBAL chunk indexes. base is the first
// chunk selected for a tail-only download; done is its persisted next cursor,
// which runs from the position to the end, then back from the position to base.
// Jobs from older builds have no base and are read as base 0.
// An optional "retryAt" (epoch seconds) is set after a failed transfer so the
// job waits before asking for another sync; a successful chunk clears it.
//
// One-job-per-key matters for the same reason BookStore pages do: a
// chapterized book can be hundreds of per-chapter files, so a job's
// inos+durs arrays are O(files) (~15KB at 700 files). Several such books in
// ONE value would cross the documented 32KB-per-value cap - the same crash
// class the b26 redesign eliminated for chunks (see Constants.mc).
//
// Crash-window discipline: put() writes the value BEFORE the index entry,
// remove() drops the index entry BEFORE the value - an interruption can only
// leave an unindexed (invisible, overwritten-on-retry) value, never an index
// entry pointing at data mid-delete. A stray index entry with no value is
// self-healed by callers treating get()==null as "remove and move on".
module JobStore {

    const INDEX = "jobidx";

    // A job's inos+durs arrays are O(files) inside ONE Storage value; past
    // this many files the value approaches the 32KB cap (ABS inode strings
    // can be 19-20 digits on 64-bit filesystems: ~33B/file serialized ->
    // 600 files ~= 20KB, comfortable margin). BookMenuDelegate rejects
    // bigger books at queue time.
    const MAX_FILES = 600;

    // Persist a monotonic generation across removals/clear/requeue. Reusing 1
    // after cancellation could otherwise accept an old in-flight chunk at k=0.
    function nextGeneration() {
        var n = Application.Storage.getValue("jobGeneration");
        n = (n == null) ? 1 : n + 1;
        Store.put("jobGeneration", n);
        return n;
    }

    function key(itemId) {
        return "job:" + itemId;
    }

    // Fresh copy of the queued itemIds ([] if none). Read fresh at every use -
    // never hold across events (see the lost-update post-mortem in
    // Constants.mc).
    function list() {
        var index = Application.Storage.getValue(INDEX);
        return (index == null) ? [] : index;
    }

    function get(itemId) {
        return Application.Storage.getValue(key(itemId));
    }

    function put(itemId, job) {
        Store.put(key(itemId), job);
        var index = list();
        for (var i = 0; i < index.size(); ++i) {
            if (index[i].equals(itemId)) { return; }
        }
        index.add(itemId);
        Store.put(INDEX, index);
    }

    function remove(itemId) {
        var index = list();
        var out = [];
        for (var i = 0; i < index.size(); ++i) {
            if (!index[i].equals(itemId)) { out.add(index[i]); }
        }
        if (out.size() > 0) {
            Store.put(INDEX, out);
        } else {
            Application.Storage.deleteValue(INDEX);
        }
        Application.Storage.deleteValue(key(itemId));
    }

    // Clear via per-entry remove() so every intermediate state keeps the
    // index-before-value discipline: a crash mid-clear leaves a valid,
    // smaller queue - never an index full of entries whose values are gone
    // (which would make isSyncNeeded() true forever with nothing to heal it).
    function clearAll() {
        PodcastSettings.cancelPending();
        var index = list();
        for (var i = 0; i < index.size(); ++i) {
            // Waiting for the listener to move on, not for a download.
            var job = get(index[i]);
            if ((job != null) && DownloadWindow.waits(index[i], job)) { continue; }
            if (PodcastSettings.owner(index[i]) != null) { PodcastSettings.suppress(index[i]); }
            remove(index[i]);
        }
    }
}
