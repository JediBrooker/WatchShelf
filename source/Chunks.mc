// Chunk math shared by BookMenuDelegate (queueing) and SyncDelegate
// (downloading). Chunk boundaries are DERIVED from the book's per-file
// durations every time they're needed, never materialized as per-chunk
// records - a 19h book is ~390 chunks, and storing (or even holding) one
// dictionary per chunk is what used to blow the 512KB audioContentProvider
// memory ceiling ("Media Error Occurred", reproduced in the simulator).
//
// The very FIRST chunk of a book is deliberately short so there's something
// to test playback with almost immediately; all later chunks are song-length
// (~3 min, ~2MB at 96kbps mono), matching how proven ACP apps like Spotify
// download audio. Arithmetic helpers and array builders preserve the same boundaries.
module Chunks {
    const FIRST = 15;    // seconds, global chunk 0 only
    const LEN   = 180;   // seconds, every other chunk

    // Cap on TOTAL chunks on the watch (downloaded + queued, all books).
    // Playback builds O(total chunks) lookup structures inside the 512KB
    // audioContentProvider ceiling - validated safe at 1200 chunks in the
    // simulator; ~2500+ would re-approach the ceiling and resurrect the
    // uncatchable OOM this design exists to kill. 1500 chunks ~= 75 hours of
    // audio, plenty for a watch.
    const MAX_TOTAL = 1500;

    // Test seam: how many entries of a durs array at() and Cursor have stepped
    // over. The playback watchdog cannot be tested directly - the simulator does
    // not enforce it during `monkeydo -t` runs - so the tests pin the amount of
    // work instead (see manyFileBookPlaylistBuilds). Nothing else reads it.
    var steps = 0;

    // True if two per-file duration arrays describe the same audio. Used to
    // detect server-side duration drift on a partially-downloaded book -
    // resumed chunk boundaries derive from the NEW durs while recorded start
    // offsets derive from the OLD ones, so a drifted book must restart clean.
    function same(dursA, dursB) {
        if ((dursA == null) || (dursB == null)) { return dursA == dursB; }
        if (dursA.size() != dursB.size()) { return false; }
        for (var i = 0; i < dursA.size(); ++i) {
            if (dursA[i] != dursB[i]) { return false; }
        }
        return true;
    }

    // Total chunk count across a book's files. durs = [seconds, ...].
    // Integer duration arithmetic keeps metadata validation/resume bounded by
    // MAX_FILES, even when an extremely long book has only a small tail left.
    function fileCount(d, first) {
        if (d <= 0) { return 0; }
        var initial = first ? FIRST : LEN;
        if (d <= initial) { return 1; }
        return 1 + ((d - initial + LEN - 1) / LEN).toNumber();
    }
    function total(durs) {
        var n = 0;
        for (var f = 0; f < durs.size(); ++f) { n += fileCount(durs[f], n == 0); }
        return n;
    }

    // Book-absolute start offset (seconds) of EVERY chunk, in one pass:
    // [ start0, start1, ... ]. Used to map recorded chunk indexes back to
    // positions for playback ordering and ABS progress sync.
    function starts(durs) {
        var out = [];
        var bookOffset = 0;
        for (var f = 0; f < durs.size(); ++f) {
            var d = durs[f];
            if (d <= 0) { continue; }
            var pos = 0;
            while (pos < d) {
                var size = (out.size() == 0) ? FIRST : LEN;
                var end = pos + size;
                if (end > d) { end = d; }
                out.add(bookOffset + pos);
                pos = end;
            }
            bookOffset = bookOffset + d;
        }
        return out;
    }

    // Global chunk index containing `positionSec`, except that an exact chunk
    // boundary selects the NEXT chunk because the preceding one has been fully
    // listened. Returns total(durs) when the position is at/past the book end,
    // which lets queueing reject a finished book without downloading its tail.
    // This deliberately walks the same derived boundaries as total()/at()
    // instead of materializing the O(chunks) starts array in the 512KB UI heap.
    function indexAt(durs, positionSec) {
        if ((durs == null) || (positionSec == null) || (positionSec <= 0)) { return 0; }
        var n = 0; var offset = 0;
        for (var f = 0; f < durs.size(); ++f) {
            var d = durs[f]; if (d <= 0) { continue; }
            if (positionSec < offset + d) {
                var local = positionSec - offset;
                if (n == 0) { return (local < FIRST) ? 0 : 1 + ((local - FIRST) / LEN).toNumber(); }
                return n + (local / LEN).toNumber();
            }
            n += fileCount(d, n == 0); offset += d;
        }
        return n;
    }

    // Span (seconds) of EVERY chunk, in one pass: [ span0, span1, ... ].
    // Companion to starts() - lets a caller avoid calling at() per chunk.
    function spans(durs) {
        var out = [];
        for (var f = 0; f < durs.size(); ++f) {
            var d = durs[f];
            if (d <= 0) { continue; }
            var pos = 0;
            while (pos < d) {
                var size = (out.size() == 0) ? FIRST : LEN;
                var end = pos + size;
                if (end > d) { end = d; }
                out.add(end - pos);
                pos = end;
            }
        }
        return out;
    }

    // Boundaries of global chunk k, or null if k is out of range. Returns
    // { "file" => file index, "cstart"/"cend" => seconds within that file,
    //   "start" => absolute seconds within the whole book }.
    function at(durs, k) {
        if (k < 0) { return null; }
        var n = 0; var offset = 0;
        for (var f = 0; f < durs.size(); ++f) {
            steps += 1;
            var d = durs[f]; if (d <= 0) { continue; }
            var count = fileCount(d, n == 0);
            if (k < n + count) {
                var local = k - n;
                var pos = (n == 0) ? ((local == 0) ? 0 : FIRST + (local - 1) * LEN) : local * LEN;
                var end = pos + ((k == 0) ? FIRST : LEN);
                if (end > d) { end = d; }
                return { "file" => f, "cstart" => pos, "cend" => end, "start" => offset + pos };
            }
            n += count; offset += d;
        }
        return null;
    }

    // at() for a caller that visits MANY chunks of one book in ascending order.
    // at() walks the file list from the top on every call, so asking it for
    // each part of a book costs parts x files: a 207-part book in 78 files took
    // 8,170 steps to build its playlist and was killed by the watchdog as the
    // player opened (issue #114). A Cursor remembers which file it is in and
    // only ever moves forward, so the same build is one pass over the files.
    // It holds four numbers, never an O(chunks) array.
    //
    // seek(k) returns false exactly where at(durs, k) returns null. After a
    // true result, `start` and `span` describe chunk k: at()'s "start", and
    // its "cend" - "cstart". Seeking backwards is allowed; it starts over.
    class Cursor {
        var start;          // book-absolute seconds where the chunk begins
        var span;           // playable seconds in the chunk

        private var mDurs;
        private var mFile;    // index into mDurs of the file being looked at
        private var mBase;    // global index of that file's first chunk
        private var mOffset;  // book-absolute seconds where that file begins
        private var mCount;   // chunks in that file, or -1 when not yet known

        function initialize(durs) {
            mDurs = durs;
            start = 0; span = 0;
            rewind();
        }

        function rewind() {
            mFile = 0; mBase = 0; mOffset = 0; mCount = -1;
        }

        function seek(k) {
            if (k < 0) { return false; }
            if (k < mBase) { rewind(); }
            var files = mDurs.size();
            while (mFile < files) {
                var d = mDurs[mFile];
                if (mCount < 0) { mCount = Chunks.fileCount(d, mBase == 0); }
                if (k < mBase + mCount) {
                    var local = k - mBase;
                    var pos = (mBase == 0)
                        ? ((local == 0) ? 0 : Chunks.FIRST + (local - 1) * Chunks.LEN)
                        : local * Chunks.LEN;
                    var end = pos + ((k == 0) ? Chunks.FIRST : Chunks.LEN);
                    if (end > d) { end = d; }
                    start = mOffset + pos;
                    span = end - pos;
                    return true;
                }
                // fileCount() is 0 for an empty file, so it adds no chunks,
                // and at() skips its duration the same way.
                if (d > 0) { mBase += mCount; mOffset += d; }
                mFile += 1; mCount = -1;
                Chunks.steps += 1;
            }
            return false;
        }
    }
}
