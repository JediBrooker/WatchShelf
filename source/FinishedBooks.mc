using Toybox.Application;

// "Remove finished books" (issue #122): off by default. When on, a sync deletes
// a downloaded audiobook once ABS has confirmed it is finished, whichever device
// it was finished on. Only the watch's copy goes; ABS keeps the history.
//
// Podcast episodes are never touched: each show has its own setting, and "Keep
// on watch" there turns an episode into an ordinary manual download.
module FinishedBooks {
    // { itemId => KEPT, or the time of the finish a re-download was made after }.
    // O(books), one number each. A book in neither state has no entry.
    const EXEMPT = "finishedExempt";
    const KEPT = 0;
    // When isSyncNeeded may next ask for a sync just to remove a finished book.
    const RETRY_AT = "finishedRetry";

    function enabled() {
        return Application.Properties.getValue(Settings.REMOVE_FINISHED) == true;
    }
    function setEnabled(on) {
        Application.Properties.setValue(Settings.REMOVE_FINISHED, on);
        Application.Storage.deleteValue(RETRY_AT);
    }

    // The sidecar joins a podcast and episode id with "__"; book ids have none.
    function isBook(itemId) { return itemId.find("__") == null; }

    function exemptions() {
        var m = Application.Storage.getValue(EXEMPT);
        return (m == null) ? {} : m;
    }
    function isKept(itemId) { return exemptions()[itemId] == KEPT; }
    function setKept(itemId, on) {
        if (on) { exempt(itemId, KEPT); } else { forget(itemId); }
    }
    function exempt(itemId, value) {
        var m = exemptions();
        m[itemId] = value;
        Store.put(EXEMPT, m);
    }
    function forget(itemId) {
        var m = exemptions();
        if (!m.hasKey(itemId)) { return; }
        m.remove(itemId);
        Store.put(EXEMPT, m);
    }

    // Downloading a finished book again is a reread. Without this the sync that
    // fetched it would delete it straight away. Only a LATER finish counts.
    function noteDownload(itemId) {
        var e = Progress.get(itemId);
        if (Progress.entryFinished(e) && !isKept(itemId)) { exempt(itemId, e[1]); }
    }

    // May this setting ever remove the book? ProgressSync collects ABS's
    // confirmation only for these.
    function covers(itemId) {
        return enabled() && isBook(itemId) && !isKept(itemId);
    }

    // Downloaded books the watch believes are finished and may be removed.
    function candidates() {
        var out = [];
        if (!enabled()) { return out; }
        var index = Application.Storage.getValue(Store.BOOK_INDEX);
        if (index == null) { return out; }
        var progress = Progress.all();
        var exempted = exemptions();
        for (var i = 0; i < index.size(); ++i) {
            var e = progress[index[i]];
            if (!isBook(index[i]) || !Progress.entryFinished(e)) { continue; }
            var since = exempted[index[i]];
            if ((since == null) || ((since != KEPT) && (e[1] > since))) { out.add(index[i]); }
        }
        return out;
    }

    // The candidates ABS confirmed in this run's progress exchange.
    function confirmed(acks) {
        var ids = candidates();
        var out = [];
        for (var i = 0; i < ids.size(); ++i) {
            if (PodcastRetention.sameProgress(ids[i], acks[ids[i]])) { out.add(ids[i]); }
        }
        return out;
    }

    // A finish that reached ABS live leaves nothing unsent, so nothing else would
    // start a sync. Ask for one, at most hourly while ABS cannot confirm it.
    function due(now) {
        return PodcastSchedule.elapsed(now, Application.Storage.getValue(RETRY_AT), PodcastSchedule.RETRY)
            && (candidates().size() > 0);
    }
    // Saved as a sync starts, so a run that dies cannot ask again at once.
    function noteAttempt(now) {
        if (candidates().size() > 0) { Store.put(RETRY_AT, now + PodcastSchedule.RETRY); }
    }
}
