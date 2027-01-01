using Toybox.Application;
using Toybox.Communications;
using Toybox.Media;
using Toybox.System;
using Toybox.Time;
using Toybox.Timer;
using Toybox.Time.Gregorian;

// Downloads queued books to the device media cache, one derived chunk at a
// time. One chunk == one Media track, so the native player gives real chapter
// navigation. Works from the per-book jobs in JobStore - chunk boundaries
// come from Chunks.at(), and each downloaded refId is recorded via
// BookStore.saveChunk (position == chunk index, overwrite-safe). Nothing here
// is ever O(chunks) - or O(queued books x files) - in a single Storage value
// (see Constants.mc for the OOM post-mortem).
//
// STORAGE DISCIPLINE: queue state is read FRESH at every step and only
// read-modify-written - never held in a long-lived field and persisted
// wholesale. A snapshot design silently clobbered any queue change made while
// a sync was running (book queued mid-sync erased after "Queued!" was shown;
// "Clear queue" undone seconds later) and let a deleted book's job survive
// deletion, resurrecting the book with its head chunks permanently missing.
//
// Extends Communications.SyncDelegate. VERIFIED against SDK 9.2.0's api.mir
// (the compiler's own contract, not docs or samples):
// AudioContentProviderApp.getSyncDelegate() is declared
// `as Communications.SyncDelegate or Null`, and Media.SyncDelegate is a
// SEPARATE class (not a subtype), so returning one violates the declared
// contract. Do NOT "fix" this back to Media.SyncDelegate to match the GitHub
// MonkeyMusic sample - that sample is 2018-era and predates the type change;
// build b24 tried exactly that, fixed nothing (both known failures
// persisted), and was reverted.
// Keep the application class name distinct from the SDK base. The Monkey C
// generated <init> can otherwise recurse when this class is subclassed by the
// lifecycle test harness, before initialize() is ever entered.
class WatchShelfSyncDelegate extends Communications.SyncDelegate {

    // Extra attempts per chunk before a recoverable failure pauses its book. A
    // long book is hundreds of requests through a phone or a proxy, so a single
    // dropped one is expected rather than exceptional.
    const CHUNK_RETRIES = 2;
    // Seconds between saves of the "Last sync" record while chunks are landing.
    // Every chunk already costs several Storage writes for the job and the book,
    // so this adds at most one small write a minute, however fast chunks or
    // retries arrive. A run that dies loses at most this much of its own record.
    const LAST_SYNC_CHECKPOINT = 60;
    // Cached parts evicted per event when a book is deleted, and the pause
    // between events. A 20-hour book is ~417 parts; evicting them all in one
    // event left the sync screen at 0% until the whole book was gone (issue
    // #44). The pause ends the event so the progress bar can redraw.
    const DELETE_BATCH = 20;
    const DELETE_PAUSE_MS = 100;

    private var mTotal;         // ops planned at sync start (downloads + deletes)
    private var mDone;          // ops completed
    private var mCarried;       // queued chunks already on the watch at sync start
    private var mRetries;       // consecutive failures of the chunk in flight
    private var mPaused;        // itemId => true: gave up on it for this run
    private var mStopping;
    private var mProgressSync;  // held so its async chain isn't GC'd mid-flight
    private var mPodcast;
    private var mPodcastDone;
    private var mToppedUp;      // re-checked the hours ahead after the progress exchange
    private var mFinishedDone;  // looked for finished books to remove in this run
    private var mForce;
    private var mRun;
    private var mCompleted;
    private var mFinishing;
    private var mSyncError;     // download error surfaced AFTER progress runs, or null
    private var mLastSync;      // this run's record: see LastSync below
    private var mLastSyncDue;   // when the next checkpoint of it is due
    private var mDeleting;      // books this run is deleting, in order
    private var mDeleteTimer;   // pause before the next delete batch

    function initialize() {
        Communications.SyncDelegate.initialize();
        mTotal = 0;
        mDone = 0;
        mCarried = 0; mRetries = 0; mPaused = {}; mStopping = false;
        mSyncError = null; mDeleting = [];
        mRun = 0; mCompleted = true; mFinishing = false;
        mPodcastDone = false; mToppedUp = false; mFinishedDone = false; mForce = false;
    }

    function deletes() {
        var d = Application.Storage.getValue(Store.DELETE_LIST);
        return (d == null) ? [] : d;
    }

    // The system only starts a sync when this is true. Besides queued downloads
    // and deletes, a sync is needed when we have an unflushed local listen to
    // push (Progress.hasDirty), or when the user tapped "Sync now" (the one-shot
    // FORCE_SYNC flag, cleared at the top of onStartSync so it can't loop).
    function charging() { return PodcastSchedule.powered(); }
    function createProgressSync() { return new ProgressSync(); }
    function createPodcastSync() { return new PodcastSync(); }
    function requestAudio(url, options, cb) { Communications.makeWebRequest(url, null, options, cb); }
    function clockSec() { return Progress.nowSec(); }
    function writeLastSync(record) { Store.put(Store.LAST_SYNC, record); }
    function isSyncNeeded() {
        if ((deletes().size() != 0) || Progress.hasDirty()
            || (Application.Storage.getValue(Store.FORCE_SYNC) != null)) { return true; }
        var ids = JobStore.list(); var powered = charging(); var now = Progress.nowSec();
        for (var i = 0; i < ids.size(); ++i) {
            var job = JobStore.get(ids[i]);
            // Preserve old stray-index repair as an ordinary work reason.
            if (job == null) { return true; }
            if (DownloadWindow.left(ids[i], job) <= 0) { continue; }
            // A manual job that just failed must not make the system start the
            // same doomed transfer on every poll. This only limits syncs we ask
            // for: once one is running for any reason, onStartSync resumes it.
            if ((job["autoShow"] == null)
                && !PodcastSchedule.elapsed(now, job["retryAt"], PodcastSchedule.RETRY)) { continue; }
            if (PodcastSchedule.jobAllowed(ids[i], job, false, powered, now)) { return true; }
        }
        return FinishedBooks.due(now) || PodcastSchedule.discoveryNeeded(false, powered, now);
    }

    function onStartSync() {
        // First, so that anything below that hangs or crashes still leaves a
        // record. A record with no end time is how a later view recognises it.
        mLastSync = { "s" => clockSec(), "c" => 0, "r" => 0 };
        saveLastSync();
        if (mProgressSync != null) { mProgressSync.cancel(); }
        if (mPodcast != null) { mPodcast.cancel(); }
        stopDeleteTimer();
        mRun += 1; mCompleted = false; mFinishing = false; mPodcastDone = false; mToppedUp = false;
        mFinishedDone = false;
        mForce = (Application.Storage.getValue(Store.FORCE_SYNC) != null);
        // Recover invalid retention intent even with no enabled subscriptions
        // or while unplugged. Otherwise disabling the final show after a crash
        // could leave its surviving audio hidden forever.
        PodcastRetention.restoreIfInvalid();
        // A delegate normally has one run, but resetting here also makes a
        // simulator/manual re-entry deterministic and prevents stale progress
        // or error state from leaking into a later run.
        mTotal = 0;
        mDone = 0;
        mCarried = 0; mRetries = 0; mPaused = {}; mStopping = false;
        mSyncError = null;
        // Consume the one-shot "Sync now" flag immediately so this sync can't be
        // re-triggered by it forever.
        Application.Storage.deleteValue(Store.FORCE_SYNC);
        // Downloads/deletes run FIRST and drive the sync; the two-way progress
        // exchange runs at the very END (finishSync). It is deliberately NOT put
        // in front of downloads: progress must never gate, delay, or - worst
        // case - regress the historically crash-prone download path. By the time
        // progress runs the downloads are already done, so any progress-request
        // failure is harmless. finishSync is reached from BOTH success paths
        // (nothing-to-download here, and all-downloads-done in downloadNext).
        FinishedBooks.noteAttempt(clockSec());
        beginDeletes(deletes());
        var jobIds = JobStore.list();
        for (var i = 0; i < jobIds.size(); ++i) {
            var job = JobStore.get(jobIds[i]);
            if (job == null) {
                // Stray index entry (crash window) - heal HERE too, not just
                // in downloadNext: a queue of only strays makes mTotal 0 and
                // returns before downloadNext ever runs, leaving
                // isSyncNeeded() true forever (endless no-op syncs). Art may
                // already exist for the dying job - reclaim it.
                JobStore.remove(jobIds[i]);
                BookStore.dropArtIfUnindexed(jobIds[i]);
                continue;
            }
            if (!PodcastSchedule.jobAllowed(jobIds[i], job, mForce, charging(), Progress.nowSec())) { continue; }
            var left = DownloadWindow.left(jobIds[i], job);
            if (left > 0) {
                mTotal += left;
                var carried = DownloadWindow.planned(jobIds[i], job["durs"],
                    DownloadWindow.baseOf(job)) - left;
                if (carried > 0) { mCarried += carried; }
            }
        }
        if ((mTotal == 0) && (DownloadWindow.all().size() == 0)) {
            finishSync();
            return;
        }

        // A resumed download starts at what it already has, not at 0%. The bar
        // only moves when a chunk lands, and on a long book the first whole
        // percent is several chunks away, so 0% reads as a hung sync.
        if (mCarried > 0) { notifyProgress(percent()); }
        deleteNext();
    }

    // Prepare books on DELETE_LIST for deleteNext.
    function beginDeletes(toDelete) {
        // Cancel any queued job for a book being deleted BEFORE counting or
        // downloading anything - otherwise the very sync that deletes the book
        // resumes its job and resurrects it missing its head chunks.
        for (var i = 0; i < toDelete.size(); ++i) {
            JobStore.remove(toDelete[i]);
        }

        // Un-index FIRST, then evict. A hard kill part-way then leaves an
        // UNindexed book with orphan chunks (finished by the next sync, never
        // played) rather than an INDEXED book with missing chunks (which makes
        // playback start a DIFFERENT book's audio). Prune its progress too, so
        // a deleted book can never win bestResume() and misdirect a later
        // native-widget resume to the wrong (or no) book. Each book counts one
        // op per cached part, plus one for dropping its records.
        mDeleting = toDelete;
        for (var i = 0; i < toDelete.size(); ++i) {
            BookStore.removeFromIndex(toDelete[i]);
            Progress.remove(toDelete[i]);
            DownloadWindow.setHours(toDelete[i], 0);
            mTotal += BookStore.totalChunks(toDelete[i]) + 1;
        }
    }

    // Final, DECOUPLED step of every successful sync: exchange play progress
    // with ABS (pull other devices' positions + merge, then push our offline
    // listens), then complete. ProgressSync always invokes its continuation -
    // even if a request errors - so the sync always reaches notifySyncComplete.
    // Kept separate from the download engine on purpose (see onStartSync).
    function finishSync() {
        if (mCompleted || mFinishing) { return; }
        mFinishing = true;
        mProgressSync = createProgressSync();
        mProgressSync.start(method(:onProgressDone));
    }

    function onProgressDone() {
        if (mCompleted) { return; }
        // A run can exchange twice (removeFinished): the last one counts.
        mLastSync["p"] = mProgressSync.failures();
        if (!mFinishedDone) {
            mFinishedDone = true;
            if (removeFinished()) { return; }
        }
        // The exchange can move a position (listening on another device), and
        // with it the hours to keep. At most once per run.
        if (!mToppedUp) {
            mToppedUp = true;
            var left = partsLeft();
            if (left > 0) {
                mTotal += left;
                mFinishing = false;
                trimNext();
                return;
            }
        }
        if (!mPodcastDone && PodcastSchedule.discoveryNeeded(mForce, charging(), Progress.nowSec())) {
            mPodcastDone = true;
            mPodcast = createPodcastSync();
            mPodcast.start(mForce, mProgressSync.acknowledgements(), method(:onPodcastDone));
            return;
        }
        // Report a download error (if any) only now - AFTER the progress exchange
        // has had its chance to flush a dirty offline listen. null on a clean sync.
        // Do not clear a useful prior error after a no-op/force-progress sync;
        // clear it only when real download/delete work completed cleanly.
        if ((mSyncError == null) && (mDone > 0)) {
            Application.Storage.deleteValue(Store.LAST_SYNC_ERROR);
        }
        complete(mSyncError);
    }

    // Delete the books ABS just confirmed as finished (issue #122), exactly as
    // if the user had: DELETE_LIST first, so a stop part-way is finished by the
    // next sync. deleteNext leads back to finishSync, which exchanges progress
    // once more. False if there is nothing to remove.
    function removeFinished() {
        var ids = FinishedBooks.confirmed(mProgressSync.acknowledgements());
        if (ids.size() == 0) { return false; }
        var list = deletes();
        for (var i = 0; i < ids.size(); ++i) {
            if (!containsId(list, ids[i])) { list.add(ids[i]); }
        }
        Store.put(Store.DELETE_LIST, list);
        mFinishing = false;
        beginDeletes(ids);
        deleteNext();
        return true;
    }

    function onPodcastDone() {
        if (mCompleted) { return; }
        mFinishing = false;
        downloadNext();
    }
    function discardAudio(refId) {
        try { Media.deleteCachedItem(new Media.ContentRef(refId, Media.CONTENT_TYPE_AUDIO)); }
        catch (e) { System.println("discarded audio already absent"); }
    }
    function notifyComplete(error) { Communications.notifySyncComplete(error); }
    function complete(error) {
        if (mCompleted) { return; }
        mCompleted = true;
        mLastSync["e"] = clockSec();
        if (mStopping) { mLastSync["x"] = 1; }
        saveLastSync();
        notifyComplete(error);
    }

    // Diagnostics must never be able to break a sync, so a failed write is only
    // logged. This run is the record's only writer, which is why it can be held
    // in a field and saved whole, unlike the queue state (see the top of file).
    function saveLastSync() {
        try {
            writeLastSync(mLastSync);
        } catch (e) {
            System.println("last sync save failed");
        }
        mLastSyncDue = clockSec() + LAST_SYNC_CHECKPOINT;
    }

    // The first reply of a run is saved at once: it separates "the server never
    // answered" from "it answered, then stopped", the question a hang raises.
    function noteChunkReply() {
        if (mLastSync["l"] == null) { mLastSyncDue = 0; }
        mLastSync["l"] = clockSec();
    }

    function checkpointLastSync() {
        if (PodcastSchedule.elapsed(clockSec(), mLastSyncDue, LAST_SYNC_CHECKPOINT)) {
            saveLastSync();
        }
    }
    // Each asynchronous worker is cancelled BEFORE cancelling transport: a
    // late callback must neither restart its chain nor complete a second time.
    function onStopSync() {
        // Set first: cancelling transport can report -1003 for the chunk in
        // flight, and that must neither count as a failure nor start a retry.
        mStopping = true;
        stopDeleteTimer();
        if (mProgressSync != null) { mProgressSync.cancel(); }
        if (mPodcast != null) { mPodcast.cancel(); }
        cancelRequests();
        complete(null);
    }
    function cancelRequests() { Communications.cancelAllRequests(); }

    // Evict the books being deleted one batch per event, reporting progress
    // after each batch, then start the downloads. Books were un-indexed in
    // onStartSync. A book stays on DELETE_LIST until its records are gone, so a
    // stop or crash part-way leaves the rest for the next sync, and BookStore
    // only ever shortens a book from its end, so what is left stays readable.
    function deleteNext() {
        mDeleteTimer = null;
        while (!mCompleted) {
            if (mDeleting.size() == 0) { trimNext(); return; }
            var itemId = mDeleting[0];
            // Re-queued from the menu while this ran: it is not ours to delete.
            if (!containsId(deletes(), itemId)) {
                mDeleting = mDeleting.slice(1, null);
                continue;
            }
            var evicted = BookStore.dropSome(itemId, 0, 0, DELETE_BATCH);
            if (evicted > 0) {
                onOpsDone(evicted);
                if (later(method(:deleteNext))) { return; }
                // No timer: carry on in this event, as every sync did before.
                continue;
            }
            BookStore.deleteBook(itemId);
            FinishedBooks.forget(itemId);
            forgetDelete(itemId);
            mDeleting = mDeleting.slice(1, null);
            onOpsDone(1);
        }
    }

    // Drop the parts outside each book's Download ahead window, one batch per
    // event like deleteNext, then start the downloads.
    function trimNext() {
        mDeleteTimer = null;
        if (mCompleted) { return; }
        var ids = JobStore.list();
        for (var i = 0; i < ids.size(); ++i) {
            // A finished book stays as it is until it is played again.
            if ((DownloadWindow.hours(ids[i]) == 0) || Progress.isFinished(ids[i])) { continue; }
            var job = JobStore.get(ids[i]);
            if (job == null) { continue; }
            var first = DownloadWindow.first(ids[i], job["durs"]);
            var limit = DownloadWindow.limit(ids[i], job["durs"]);
            while (BookStore.dropSome(ids[i], first, limit, DELETE_BATCH) > 0) {
                if (later(method(:trimNext))) { return; }
            }
            job["base"] = first;
            job["done"] = DownloadWindow.next(ids[i], job);
            JobStore.put(ids[i], job);
        }
        downloadNext();
    }

    // Parts the queued books still have to fetch in this run.
    function partsLeft() {
        var total = 0;
        var ids = JobStore.list();
        for (var i = 0; i < ids.size(); ++i) {
            var job = JobStore.get(ids[i]);
            if ((job == null) || (mPaused[ids[i]] != null)
                || !PodcastSchedule.jobAllowed(ids[i], job, mForce, charging(), Progress.nowSec())) { continue; }
            var left = DownloadWindow.left(ids[i], job);
            if (left > 0) { total += left; }
        }
        return total;
    }

    // Run `callback` after a short pause. False if no timer could be set, so
    // the caller carries on without one rather than stalling the sync.
    function later(callback) {
        try {
            mDeleteTimer = new Timer.Timer();
            mDeleteTimer.start(callback, DELETE_PAUSE_MS, false);
            return true;
        } catch (e) {
            mDeleteTimer = null;
            System.println("delete timer unavailable: " + e.getErrorMessage());
            return false;
        }
    }

    function stopDeleteTimer() {
        if (mDeleteTimer != null) { mDeleteTimer.stop(); mDeleteTimer = null; }
    }

    // Remove ONLY this book - a delete the UI queued while this ran must
    // survive for the next sync, not be dropped by a wholesale clear.
    function forgetDelete(itemId) {
        var fresh = deletes();
        var remaining = [];
        for (var i = 0; i < fresh.size(); ++i) {
            if (!fresh[i].equals(itemId)) { remaining.add(fresh[i]); }
        }
        if (remaining.size() > 0) {
            Store.put(Store.DELETE_LIST, remaining);
        } else {
            Application.Storage.deleteValue(Store.DELETE_LIST);
        }
    }

    function containsId(arr, itemId) {
        for (var i = 0; i < arr.size(); ++i) {
            if (arr[i].equals(itemId)) { return true; }
        }
        return false;
    }

    // Download the next chunk of the first queued book. Reads the queue fresh
    // so mid-sync queue changes (new book, clear queue, delete) take effect.
    function downloadNext() {
        if (mCompleted) { return; }
        var jobIds = JobStore.list();
        var itemId = null; var job = null;
        // Skip paused automatic jobs without allowing them to block manual
        // work behind them. Never recursively drain arbitrary queues.
        for (var i = 0; i < jobIds.size(); ++i) {
            var id = jobIds[i]; var candidate = JobStore.get(id);
            if (containsId(deletes(), id)) { JobStore.remove(id); continue; }
            if (candidate == null) {
                JobStore.remove(id); BookStore.dropArtIfUnindexed(id); continue;
            }
            if (mPaused[id] != null) { continue; }
            if (!PodcastSchedule.jobAllowed(id, candidate, mForce, charging(), Progress.nowSec())) { continue; }
            if (DownloadWindow.limit(id, candidate["durs"]) <= candidate["done"]) {
                // Complete, unless it waits for the listener to move on.
                if (DownloadWindow.hours(id) == 0) { JobStore.remove(id); }
                continue;
            }
            itemId = id; job = candidate; break;
        }
        if (itemId == null) { sweepOrphans(); finishSync(); return; }

        // NO cover-art fetch here, deliberately. b29 fetched cover art at sync
        // start via Communications.makeImageRequest - but that call routes image
        // work through the phone (Garmin Connect Mobile), and firing it as the
        // FIRST action of a phoneless WiFi download (a tactix on wifi) faults
        // the ACP image pipeline synchronously, BEFORE the request is even sent,
        // surfacing on-watch as "Media Error Occurred" the moment ANY book is
        // selected to download. It could not be fixed sidecar-side (the crash is
        // on the watch, before /cover leaves it). So the sync goes straight to
        // the first audio chunk - the SDK-sanctioned makeWebRequest path that
        // streams bytes into the media cache, never the 512KB heap. The player's
        // time indicator is UNAFFECTED (it comes from the M4A moov atom, not
        // art). Cover art can only be re-added from a foreground UI context or
        // baked into the audio - never from makeImageRequest inside a sync.

        var c = Chunks.at(job["durs"], job["done"]);
        if (c == null) {
            // Book finished (or cursor out of range) - drop the job, move on.
            JobStore.remove(itemId);
            downloadNext();
            return;
        }

        var options = {
            :method => Communications.HTTP_REQUEST_METHOD_GET,
            // Audio download: hand bytes straight to the media cache.
            :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_AUDIO,
            // The sidecar transcodes chunks to AAC in a REAL M4A/MP4 container
            // (was raw ADTS). The native player derives track duration by
            // parsing the cached file and there is NO API to supply it any
            // other way - raw ADTS carries no duration, which is why the
            // player showed no elapsed/total time. The M4A moov atom carries
            // exact duration, so the position indicator works.
            :mediaEncoding => Media.ENCODING_M4A
        };
        // The optional reverse-proxy header (issue #41) must ride on the AUDIO
        // download too - it is by far the most requests the watch makes, and a
        // proxy that rejects them turns into "Transfer failed" with no clue as
        // to why. Added conditionally so a request without the feature stays
        // byte-identical to before.
        var proxy = AbsApi.proxyHeaders();
        if (proxy != null) { options[:headers] = proxy; }

        // "k" pins WHICH chunk this request is for and "gen" pins WHICH job
        // generation dispatched it: if the cursor moved, or the job was
        // replaced wholesale by a re-queue (gen bumps on every re-queue, so
        // even a same-cursor-value collision like 0==0 is caught), recording
        // the stale bytes would put the wrong audio at the wrong position -
        // the callback validates and discards instead.
        var context = { "item" => itemId, "k" => job["done"], "gen" => job["gen"], "run" => mRun };
        var delegate = new RequestDelegate(method(:onTrackDownloaded), context);
        var url = AbsApi.sidecarChunkUrl(itemId, job["inos"][c["file"]],
                                        c["cstart"], c["cend"], job["speed"]);
        requestAudio(url, options, delegate.method(:onWebResponse));
    }

    // On success `data` is a Media.ContentRef (the doc's union type is loose,
    // but ContentRef is what an audio download delivers). Record its id at the
    // job's cursor position and advance.
    function onTrackDownloaded(code, data, context) {
        if (mCompleted || mStopping || (context["run"] != mRun)) {
            if ((code == 200) && (data != null)) {
                discardAudio(data.getId());
            }
            return;
        }
        noteChunkReply();
        if ((code != 200) || (data == null)) {
            var itemId = context["item"];
            var job = JobStore.get(itemId);
            // A superseded/cancelled request can fail after the foreground has
            // already replaced its job. Ignore that stale result exactly as the
            // success path below ignores stale bytes; never remove the new job.
            if ((job == null) || (context["gen"] != job["gen"]) || (context["k"] != job["done"])) {
                downloadNext();
                return;
            }

            // Try this chunk again straight away before treating it as a real
            // failure. A cancellation is not retried: something stopped it on
            // purpose, and a new request would just be cancelled in turn.
            mLastSync["f"] = code;
            var recoverable = Errors.downloadRecoverable(code);
            if (recoverable && (code != -1003) && (code != -5) && (mRetries < CHUNK_RETRIES)) {
                mRetries += 1;
                mLastSync["r"] += 1;
                checkpointLastSync();
                downloadNext();
                return;
            }
            mRetries = 0;
            // Saved now rather than at the next checkpoint: the code is the most
            // useful field, and this path already writes the job and the error.
            saveLastSync();

            // Download failed. Do NOT end the sync here: a dirty offline listen
            // still needs flushing and other queued books may be fine, so move
            // on and let finishSync report the error after the progress exchange.
            // Keep the job when a later attempt can work: dropping it left a
            // playable partial that no sync would ever continue, so reaching its
            // end meant re-selecting the book. retryAt stops isSyncNeeded asking
            // for the same transfer on every poll, and mPaused stops this run
            // coming back to it. Only a failure retrying cannot fix cancels the
            // job; its committed BookStore suffix stays playable, and re-selecting
            // the book resumes after the last part it holds.
            var keep = recoverable || (job["autoShow"] != null);
            mSyncError = Errors.downloadMessage(code);
            var title = (job["title"] != null) ? job["title"] : "Book";
            var total = Chunks.total(job["durs"]);
            var detail = title + "\nPart " + (context["k"] + 1).toString()
                + "/" + total.toString() + "\n" + mSyncError;
            if (code == -1000) { detail += "\n" + Errors.cacheLineNow(); }
            if (keep) { detail += "\nSync now to resume"; }
            try {
                Store.put(Store.LAST_SYNC_ERROR, detail);
            } catch (e) {
                // If Storage itself is full, the native error still gets the
                // concise message below; never let diagnostics strand sync mode.
                System.println("sync error save failed: " + e.getErrorMessage());
            }
            if (keep) {
                job["retryAt"] = Progress.nowSec() + PodcastSchedule.RETRY;
                JobStore.put(itemId, job);
                mPaused[itemId] = true;
            } else { JobStore.remove(itemId); }
            // Heal the narrow crash window where a prior chunk was saved but
            // the process died before addToIndex(): the valid partial suffix
            // should remain visible/playable while this job is paused or gone.
            if ((BookStore.get(itemId) != null) && (BookStore.count(itemId) > 0)) {
                BookStore.addToIndex(itemId);
            } else if (!keep) {
                BookStore.dropArtIfUnindexed(itemId);
            }
            downloadNext();
            return;
        }

        var itemId = context["item"];
        var refId = data.getId();

        var job = JobStore.get(itemId);
        if ((job == null) || (context["gen"] != job["gen"]) || (context["k"] != job["done"])) {
            // The job was cancelled (cleared/deleted), replaced by a re-queue
            // (generation mismatch), or its cursor moved while this chunk was
            // in flight - these bytes no longer have a valid slot. Evict the
            // now-ownerless cached item and carry on with whatever the queue
            // holds now.
            discardAudio(refId);
            downloadNext();
            return;
        }

        // Scope/ownership and power can change while bytes are in flight.
        // Recheck before committing them, not only before requesting the next
        // chunk. Scope validation may itself cancel this old account's job.
        if (!PodcastSchedule.jobAllowed(itemId, job, mForce, charging(), Progress.nowSec())) {
            discardAudio(refId);
            downloadNext();
            return;
        }

        var k = job["done"];
        BookStore.ensureMeta(itemId, job["title"], job["author"], job["durs"],
            PlaybackSpeed.normalize(job["speed"]));
        BookStore.saveChunk(itemId, k, refId);
        BookStore.addToIndex(itemId);

        // Advance + persist the cursor so a crash won't re-fetch. saveChunk is
        // overwrite-by-position, so even a crash between these writes can only
        // cause a harmless re-download, never a duplicate or a skipped chunk.
        job["done"] = DownloadWindow.after(itemId, job, k);
        job.remove("retryAt");
        mRetries = 0;
        if ((job["done"] >= Chunks.total(job["durs"])) && (DownloadWindow.hours(itemId) == 0)) {
            JobStore.remove(itemId);
        } else {
            JobStore.put(itemId, job);
        }

        mLastSync["c"] += 1;
        checkpointLastSync();
        onOpDone();
        downloadNext();
    }

    // Evict cached audio the OS holds that no book's records claim. Orphans
    // come from crash windows (item cached, callback never recorded it) and
    // would otherwise eat media-cache space forever - the cache outlives the
    // app's own bookkeeping. Runs at the end of every sync; bounded by
    // Chunks.MAX_TOTAL known refIds. Orphans are collected first, then
    // evicted - never delete while walking the OS iterator.
    function sweepOrphans() {
        var known = {};
        var index = Application.Storage.getValue(Store.BOOK_INDEX);
        if (index == null) { index = []; }
        for (var b = 0; b < index.size(); ++b) {
            BookStore.addRefIds(index[b], known);
        }
        // Queued books may have recorded chunks that aren't indexed yet
        // (crash between saveChunk and addToIndex) - their pages are still
        // authoritative, so count them as known too.
        var jobIds = JobStore.list();
        for (var i = 0; i < jobIds.size(); ++i) {
            if (!containsId(index, jobIds[i])) {
                BookStore.addRefIds(jobIds[i], known);
            }
        }

        var pruning = PodcastRetention.pending();
        if (pruning != null) { BookStore.addRefIds(pruning["item"], known); }

        var orphans = [];
        var iter = Media.getContentRefIter({ :contentType => Media.CONTENT_TYPE_AUDIO });
        if (iter != null) {
            var ref = iter.next();
            while (ref != null) {
                if (known[ref.getId()] == null) { orphans.add(ref.getId()); }
                ref = iter.next();
            }
        }
        // This now also runs after a failed download. Housekeeping must not be
        // able to crash the sync before its progress exchange and error report.
        for (var i = 0; i < orphans.size(); ++i) {
            discardAudio(orphans[i]);
        }
    }

    function onOpDone() { onOpsDone(1); }
    function onOpsDone(n) {
        mDone += n;
        notifyProgress(percent());
    }

    function percent() {
        // Mid-sync queue changes can grow/shrink the real work vs the plan
        // made at sync start - clamp so the bar never runs past 100%.
        var whole = mCarried + mTotal;
        var pct = (whole > 0) ? (((mCarried + mDone) / whole.toFloat()) * 100).toNumber() : 0;
        return (pct > 100) ? 100 : pct;
    }

    function notifyProgress(pct) { Communications.notifySyncProgress(pct); }
}

// What the most recent sync run did, for DownloadedMenu -> "Last sync". Serial
// logs are invisible on a real watch and LAST_SYNC_ERROR only speaks when a
// chunk fails, so a run that hung or crashed used to leave no trace at all.
//
// One small dictionary, replaced by each run and never grown by it:
//   "s" start, seconds      "c" chunks completed      "r" retries used
//   "e" end, seconds        "f" last failure code     "l" last chunk reply, seconds
//   "x" present if the run was stopped rather than finishing
//   "p" books whose progress could not be exchanged
// Only "s", "c" and "r" exist from the start. No "e" means the run never ended.
module LastSync {
    function get() { return Application.Storage.getValue(Store.LAST_SYNC); }

    function clock(info) {
        return info.hour.format("%02d") + ":" + info.min.format("%02d");
    }
    function at(sec) { return Gregorian.info(new Time.Moment(sec), Time.FORMAT_MEDIUM); }

    // ErrorView centres this without wrapping, so the top and bottom lines have
    // the least room: lastSyncWorstCaseTextFitsARoundScreen measures every line.
    function text(record) {
        var start = at(record["s"]);
        var end = "Did not finish";
        if (record["e"] != null) {
            end = ((record["x"] != null) ? "Stopped " : "Ended ") + clock(at(record["e"]));
        }
        // There is room for this or the failure code, which says more.
        var failed = record["p"];
        if ((record["f"] == null) && (failed != null) && (failed > 0)) {
            end += "\nProgress failed: " + failed;
        }
        var text = start.month + " " + start.day + " " + clock(start)
            + "\n" + end
            + "\nParts: " + record["c"]
            + "\nRetries: " + record["r"]
            + "\n" + ((record["l"] != null) ? "Last reply " + clock(at(record["l"])) : "No reply");
        return (record["f"] != null) ? text + "\nCode: " + record["f"] : text;
    }
}
