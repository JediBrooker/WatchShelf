using Toybox.Application;
using Toybox.Media;
using Toybox.System;

// Persistent store for DOWNLOADED books. Owns the media-cache lifecycle of
// every recorded chunk. Layout (see Constants.mc for the OOM post-mortem that
// forced O(books) storage):
//
//   "trk:"  + itemId          => { "title" => str, "author" => str,
//                                  "durs" => [num, ...], "first" => num }
//   "trkc:" + itemId + ":" + p       => [ refId, ... ]  PRIMARY variant, page p
//   "trkc:" + itemId + ":a:" + p     => [ refId, ... ]  ALTERNATE variant, page p
//   "artIndex"                => up to three item ids, oldest first
//   "arta:" + itemId          => BitmapResource (player album art, ~ART_PX px)
//   "arti:" + itemId          => BitmapResource (menu icon, ~ICON_PX px)
//
// BitmapResource is a documented legal Storage value type (since CIQ 3.0.0).
// Even at 32bpp an 80px square fits the 32KB Storage value cap. The icon
// keys are legacy and are still cleared on deletion.
//
// Chunks are stored as ARRAYS indexed LOCALLY from meta.first, in pages:
//  - local position == global chunk index - first, so re-recording a chunk
//    after a crash/resume
//    OVERWRITES (and evicts the superseded cached item) instead of duplicating,
//    and "first + count == next chunk to download" holds by construction.
//  - `first` lets an in-progress ABS book omit its already-listened prefix
//    WITHOUT null-padding page 0 (which made count wrong and made first>=256
//    wholly unreachable because every reader stops at the first missing page).
//  - pages keep every Storage value bounded (~11KB worst case at UUID-length
//    refIds) - a single flat per-book value would cross the documented
//    32KB-per-value cap on 33h+ books.
module BookStore {

    const PAGE_SIZE = 256;

    // Cover art pixel sizes (requested from the sidecar AND given to
    // makeImageRequest as :maxWidth/:maxHeight). Sized for the 32KB Storage
    // value cap - see the header comment.
    const ART_PX  = 80;
    const ICON_PX = 48;

    function key(itemId) {
        return "trk:" + itemId;
    }

    // ---- playback-speed variants -------------------------------------------
    // A book can hold TWO encodings of the same audio at different playback
    // speeds. The sidecar bakes the tempo into the bytes with ffmpeg and the
    // watch has no way to change it - Toybox.Media has NO playback-rate API at
    // all - so switching speed otherwise means re-downloading. Keeping the
    // previous encoding parked is what makes switching back to it instant.
    //
    // SLOT_PRIMARY uses the original page keys, so a book recorded before
    // variants existed reads correctly with no migration and no Versions bump
    // (which would have wiped every download).
    //
    // Only the ACTIVE variant is visible to playback: count(), first(),
    // saveChunk() and appendPlaylist() resolve it internally, so
    // every existing caller is unchanged. Exactly two places must span BOTH -
    // addRefIds(), or the end-of-sync orphan sweep evicts the parked copy the
    // moment it is no longer active, and deleteBook().
    const SLOT_PRIMARY = 0;
    const SLOT_ALT     = 1;

    function pageKeyFor(itemId, slot, p) {
        if (slot == SLOT_ALT) { return "trkc:" + itemId + ":a:" + p; }
        return "trkc:" + itemId + ":" + p;
    }
    function pageKey(itemId, p) {
        return pageKeyFor(itemId, activeSlot(itemId), p);
    }

    // Speed held in a slot, or null when that slot is empty. The primary's
    // speed is the legacy "speed" field; a record older than playback speed
    // has none and is 1.0x by definition.
    function slotSpeed(itemId, slot) {
        var meta = get(itemId);
        if (meta == null) { return null; }
        if (slot == SLOT_ALT) { return meta["alt"]; }
        return PlaybackSpeed.normalize(meta["speed"]);
    }

    // The slot playback should read. Absent "active" means the primary, which
    // is what every pre-variant record resolves to.
    function activeSlot(itemId) {
        var meta = get(itemId);
        if ((meta == null) || (meta["active"] == null)) { return SLOT_PRIMARY; }
        return (meta["active"] == SLOT_ALT) ? SLOT_ALT : SLOT_PRIMARY;
    }
    function activeSpeed(itemId) {
        var sp = slotSpeed(itemId, activeSlot(itemId));
        return (sp != null) ? sp : PlaybackSpeed.NORMAL;
    }

    // Which slot already holds this speed, or -1. An empty slot never matches.
    function slotForSpeed(itemId, speed) {
        var want = PlaybackSpeed.normalize(speed);
        if (countFor(itemId, SLOT_PRIMARY) > 0) {
            var sp = slotSpeed(itemId, SLOT_PRIMARY);
            if ((sp != null) && (sp == want)) { return SLOT_PRIMARY; }
        }
        if (countFor(itemId, SLOT_ALT) > 0) {
            var sa = slotSpeed(itemId, SLOT_ALT);
            if ((sa != null) && (sa == want)) { return SLOT_ALT; }
        }
        return -1;
    }
    function artKey(itemId) {
        return "arta:" + itemId;
    }
    function iconKey(itemId) {
        return "arti:" + itemId;
    }

    // Book metadata { "title", "author", "durs", "first", "speed" }, or null if
    // nothing recorded yet. "author" and "first" may be absent/null on records
    // written by older builds; an absent first means the legacy chunk 0.
    function get(itemId) {
        return Application.Storage.getValue(key(itemId));
    }

    function ensureMeta(itemId, title, author, durs, firstChunk, speed) {
        if (get(itemId) == null) {
            if (firstChunk == null) { firstChunk = 0; }
            Store.put(key(itemId),
                { "title" => title, "author" => author, "durs" => durs,
                  "first" => firstChunk, "speed" => PlaybackSpeed.normalize(speed) });
        }
    }

    // Global index of this book's first cached chunk. Legacy metadata predates
    // tail-only downloads and therefore always begins at chunk 0.
    function firstFor(itemId, slot) {
        var meta = get(itemId);
        if (meta == null) { return 0; }
        if (slot == SLOT_ALT) {
            return (meta["altFirst"] == null) ? 0 : meta["altFirst"];
        }
        return (meta["first"] == null) ? 0 : meta["first"];
    }
    function first(itemId) {
        return firstFor(itemId, activeSlot(itemId));
    }

    // ---- cover art (best-effort, never load-bearing) -----------------------

    // Player-size album art / menu icon for a book, or null.
    function art(itemId) {
        return Application.Storage.getValue(artKey(itemId));
    }
    function icon(itemId) {
        return Application.Storage.getValue(iconKey(itemId));
    }

    // A hard bound of three 32 KB values, even with a large podcast queue.
    // Only the foreground saves art. Never use Store.put for optional data.
    const ART_INDEX = "artIndex";
    const ART_LIMIT = 3;

    function saveArt(itemId, bitmap) {
        try {
            var ids = Application.Storage.getValue(ART_INDEX);
            if (ids == null) { ids = []; }
            ids.remove(itemId);
            if (ids.size() >= ART_LIMIT) {
                Application.Storage.deleteValue(artKey(ids[0]));
                ids.remove(ids[0]);
            }
            // Index first so an interrupted write cannot strand a bitmap.
            ids.add(itemId);
            Application.Storage.setValue(ART_INDEX, ids);
            Application.Storage.setValue(artKey(itemId), bitmap);
        } catch (e instanceof Toybox.Lang.StorageFullException) {
            // Even an unsuccessful bitmap write can leave an index entry.
            // Leave space for the next progress or download update.
            clearArt();
        } catch (e) {
            System.println("art save failed: " + e.getErrorMessage());
        }
    }

    function dropArt(itemId) {
        Application.Storage.deleteValue(artKey(itemId));
        Application.Storage.deleteValue(iconKey(itemId));
        var ids = Application.Storage.getValue(ART_INDEX);
        if (ids != null && ids.remove(itemId)) {
            if (ids.size() == 0) { Application.Storage.deleteValue(ART_INDEX); }
            else {
                try { Application.Storage.setValue(ART_INDEX, ids); }
                catch (e instanceof Toybox.Lang.StorageFullException) { clearArt(); }
            }
        }
    }

    // No bitmap reads or new writes while reclaiming space.
    function clearArt() {
        var ids = Application.Storage.getValue(ART_INDEX);
        if (ids == null) { return false; }
        for (var i = 0; i < ids.size(); ++i) {
            Application.Storage.deleteValue(artKey(ids[i]));
        }
        Application.Storage.deleteValue(ART_INDEX);
        return true;
    }

    // Drop a book's art keys unless the book is actually downloaded (indexed).
    // Art is fetched when a job STARTS, before any chunk is recorded - so a
    // job abandoned early (Clear queue, stray-job self-heal) would otherwise
    // strand ~23KB of unreachable bitmaps forever: Storage has no key
    // iteration, and deleteBook (the normal cleanup) only runs for books the
    // user can see. Call this wherever a job dies before its book is indexed.
    function dropArtIfUnindexed(itemId) {
        var index = Application.Storage.getValue(Store.BOOK_INDEX);
        if (index != null) {
            for (var i = 0; i < index.size(); ++i) {
                if (index[i].equals(itemId)) { return; }
            }
        }
        dropArt(itemId);
    }

    // Actual downloaded-chunk count for a book (0 if none). Pages are local to
    // first(), so unlike the former null-padding idea this never counts omitted
    // listened chunks as if they occupied cache space.
    function countFor(itemId, slot) {
        var total = 0;
        var p = 0;
        while (true) {
            var arr = Application.Storage.getValue(pageKeyFor(itemId, slot, p));
            if (arr == null) { return total; }
            total += arr.size();
            p += 1;
        }
        return total;
    }
    function count(itemId) {
        return countFor(itemId, activeSlot(itemId));
    }

    // Chunks this book occupies across BOTH variants. The Chunks.MAX_TOTAL cap
    // is about cached audio, and a parked variant is still cached audio - so
    // the cap must see it or keeping one silently overruns the ceiling the cap
    // exists to defend.
    function totalChunks(itemId) {
        return countFor(itemId, SLOT_PRIMARY) + countFor(itemId, SLOT_ALT);
    }

    // Global next chunk to fetch for a contiguous cached suffix.
    function nextChunk(itemId) {
        return first(itemId) + count(itemId);
    }

    // Record GLOBAL chunk k's cache refId. Only the local page relative to
    // first() is read-modified-written, so the write stays small no matter how
    // long the book is. If a refId is already recorded at k (crash-window
    // re-download), the OLD
    // cached item is evicted and the slot overwritten - no duplicates, ever.
    function saveChunk(itemId, k, refId) {
        var local = k - first(itemId);
        if (local < 0) {
            System.println("saveChunk before first: " + k.toString());
            return;
        }
        var p = (local / PAGE_SIZE).toNumber();
        var idx = local - (p * PAGE_SIZE);
        var arr = Application.Storage.getValue(pageKey(itemId, p));
        if (arr == null) { arr = []; }
        if (idx < arr.size()) {
            var old = arr[idx];
            if ((old != null) && !old.equals(refId)) {
                Media.deleteCachedItem(new Media.ContentRef(old, Media.CONTENT_TYPE_AUDIO));
            }
            arr[idx] = refId;
        } else {
            // Defensive: pad any LOCAL gap (shouldn't occur - downloads are
            // strictly in order) so position remains relative to first().
            while (arr.size() < idx) { arr.add(null); }
            arr.add(refId);
        }
        Store.put(pageKey(itemId, p), arr);
    }

    // Delete a book: evict every recorded chunk from the media cache, then
    // drop its pages and metadata. One page in memory at a time. Pages are
    // deleted in DESCENDING order: every reader (count/appendPlaylist/this probe)
    // stops at the first missing page, so an interrupted delete must leave a
    // contiguous 0..m prefix for its retry to find and finish - deleting
    // ascending would strand pages >=1 forever (unreachable keys plus their
    // cached media) the moment page 0 vanished.
    function deleteBook(itemId) {
        dropSlot(itemId, SLOT_PRIMARY);
        dropSlot(itemId, SLOT_ALT);
        Application.Storage.deleteValue(key(itemId));
        dropArt(itemId);
    }

    // Evict one variant: its cached audio, then its pages. Pages are deleted in
    // DESCENDING order because every reader stops at the first missing page, so
    // an interrupted delete must leave a contiguous 0..m prefix for its retry to
    // find - deleting ascending would strand pages >=1 forever, along with their
    // cached media. Leaves the book's metadata alone; callers that are removing
    // the whole book clear it separately.
    function dropSlot(itemId, slot) {
        for (var p = lastPage(itemId, slot); p >= 0; --p) {
            var arr = Application.Storage.getValue(pageKeyFor(itemId, slot, p));
            if (arr != null) {
                for (var i = 0; i < arr.size(); ++i) { evict(arr[i]); }
            }
            Application.Storage.deleteValue(pageKeyFor(itemId, slot, p));
        }
    }

    // Evict up to `budget` cached parts of a book being deleted and return how
    // many records were consumed, 0 once nothing is left. Takes from the END:
    // the parked speed first, then the highest page, shortening it in Storage
    // after each batch. So a stop between batches leaves a contiguous 0..m
    // prefix whose remaining refIds are all still recorded, and the next call
    // carries on from there without stranding any cached audio.
    function dropSome(itemId, budget) {
        var used = 0;
        var slots = [SLOT_ALT, SLOT_PRIMARY];
        for (var s = 0; (s < slots.size()) && (used < budget); ++s) {
            var last = lastPage(itemId, slots[s]);
            while ((last >= 0) && (used < budget)) {
                var pageKey = pageKeyFor(itemId, slots[s], last);
                var arr = Application.Storage.getValue(pageKey);
                var take = budget - used;
                if (take > arr.size()) { take = arr.size(); }
                for (var i = arr.size() - take; i < arr.size(); ++i) { evict(arr[i]); }
                used += take;
                if (take == arr.size()) {
                    Application.Storage.deleteValue(pageKey);
                    last -= 1;
                } else {
                    Store.put(pageKey, arr.slice(0, arr.size() - take));
                }
            }
        }
        return used;
    }

    function lastPage(itemId, slot) {
        var last = -1;
        while (Application.Storage.getValue(pageKeyFor(itemId, slot, last + 1)) != null) {
            last += 1;
        }
        return last;
    }

    // One unrecognised id must not abort a delete. Media.deleteCachedItem
    // throws when the id is not one the OS knows, and an aborted delete
    // strands every remaining page - the leak the callers exist to avoid. An id
    // the OS does not know has no cached bytes to free anyway. Tests set
    // `evicted` to an array to see which ids were asked for; null otherwise.
    var evicted = null;
    function evict(refId) {
        if (refId == null) { return; }
        if (evicted != null) { evicted.add(refId); }
        try {
            Media.deleteCachedItem(new Media.ContentRef(refId, Media.CONTENT_TYPE_AUDIO));
        } catch (e) {
            System.println("evict skipped " + refId + ": " + e.getErrorMessage());
        }
    }

    // Make an already-held variant active. Instant: the audio for that speed
    // is already on the watch, so nothing downloads. Returns false when that
    // speed is not held and the caller must queue a download instead.
    function switchTo(itemId, speed) {
        var slot = slotForSpeed(itemId, speed);
        if (slot < 0) { return false; }
        setActive(itemId, slot);
        return true;
    }

    function setActive(itemId, slot) {
        var meta = get(itemId);
        if (meta == null) { return; }
        meta["active"] = slot;
        Store.put(key(itemId), meta);
    }

    // Choose and clear the slot that a download at `speed` will fill, and make
    // it active. `keepOther` parks the currently active variant in the other
    // slot so switching back to it later is instant; false evicts it, which is
    // what happens when keeping it would breach Chunks.MAX_TOTAL.
    // Returns the slot now being filled.
    function beginVariant(itemId, speed, firstChunk, keepOther) {
        var want = PlaybackSpeed.normalize(speed);
        var active = activeSlot(itemId);
        var target = active;
        if (keepOther) {
            var activeSp = slotSpeed(itemId, active);
            // Re-downloading the SAME speed reuses its own slot - parking a
            // copy of the speed we are replacing would be pointless.
            if ((activeSp == null) || (activeSp != want)) {
                target = (active == SLOT_PRIMARY) ? SLOT_ALT : SLOT_PRIMARY;
            }
        }
        dropSlot(itemId, target);
        var meta = get(itemId);
        if (meta != null) {
            if (target == SLOT_ALT) {
                meta["alt"] = want;
                meta["altFirst"] = firstChunk;
            } else {
                meta["speed"] = want;
                meta["first"] = firstChunk;
            }
            meta["active"] = target;
            Store.put(key(itemId), meta);
        }
        return target;
    }

    // ---- BOOK_INDEX maintenance (the menu/playback book list) -------------

    function addToIndex(itemId) {
        var index = Application.Storage.getValue(Store.BOOK_INDEX);
        if (index == null) { index = []; }
        for (var i = 0; i < index.size(); ++i) {
            if (index[i].equals(itemId)) { return; }
        }
        index.add(itemId);
        Store.put(Store.BOOK_INDEX, index);
    }

    function removeFromIndex(itemId) {
        var index = Application.Storage.getValue(Store.BOOK_INDEX);
        if (index == null) { return; }
        var out = [];
        for (var i = 0; i < index.size(); ++i) {
            if (!index[i].equals(itemId)) { out.add(index[i]); }
        }
        Store.put(Store.BOOK_INDEX, out);
    }

    // Add every recorded refId of a book to `out` as { refId => true } - a
    // membership set for the end-of-sync orphan sweep.
    // CRITICAL: walks BOTH variants. The end-of-sync orphan sweep evicts any
    // cached audio no book's records claim, so if this reported only the active
    // variant the parked one would be swept at the very next sync - destroying
    // the copy the user is paying storage to keep, and turning an instant speed
    // switch back into a full re-download.
    function addRefIds(itemId, out) {
        addSlotRefIds(itemId, SLOT_PRIMARY, out);
        addSlotRefIds(itemId, SLOT_ALT, out);
    }

    function addSlotRefIds(itemId, slot, out) {
        var p = 0;
        while (true) {
            var arr = Application.Storage.getValue(pageKeyFor(itemId, slot, p));
            if (arr == null) { return; }
            for (var i = 0; i < arr.size(); ++i) {
                if (arr[i] != null) { out[arr[i]] = true; }
            }
            p += 1;
        }
    }

    // Append one book's recorded refs, in their download order, to the
    // playlist's parallel arrays: refId, `order`, book-absolute start seconds,
    // playable span and global chunk index. `order` is the caller-supplied
    // position of this book (its BOOK_INDEX slot), a NUMBER. Never order books
    // by title string: Monkey C String does not support relational operators
    // at runtime (throws UnexpectedTypeException; compiles silently at
    // typecheck=0), and equal titles would interleave two books chunk-by-chunk.
    function appendPlaylist(itemId, order, playlist, orders, startsOut, spansOut, globalsOut) {
        var meta = get(itemId);
        if (meta == null) { return; }

        // k only ever rises here, so one Cursor serves every part. Calling
        // Chunks.at() per part costs parts x files and trips the watchdog on a
        // book split into many files (issue #114).
        var cursor = new Chunks.Cursor(meta["durs"]);
        var firstChunk = first(itemId);
        var local = 0;
        var p = 0;
        while (true) {
            var arr = Application.Storage.getValue(pageKey(itemId, p));
            if (arr == null) { break; }
            for (var i = 0; i < arr.size(); ++i) {
                var k = firstChunk + local;
                if ((arr[i] != null) && cursor.seek(k)) {
                    playlist.add(arr[i]);
                    orders.add(order);
                    startsOut.add(cursor.start);
                    spansOut.add(cursor.span);
                    globalsOut.add(k);
                }
                local += 1;
            }
            p += 1;
        }
    }
}
