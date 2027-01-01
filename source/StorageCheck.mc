using Toybox.Lang;
using Toybox.Media;

// Issue #101: the firmware gives music apps a fixed budget, the media cache's
// `capacity`, which can sit far below the watch's free space (1299 MB on a
// Forerunner 255s with 1.4 GB still free). A book that did not fit downloaded
// until the firmware refused a part with -1000 STORAGE_FULL, half-way through.
// Before queueing a book, estimate the audio still to come against what is
// left of that budget, so the user can decide up front.
//
// An estimate, never a gate: the sidecar's bitrate comes from /files (older
// sidecars send none, so the default 96 kbps is assumed), and the firmware
// does not say how the budget is shared with other music apps. When the
// firmware reports no capacity at all, nothing is checked.
module StorageCheck {
    const DEFAULT_KBPS = 96;
    const MB = 1048576;

    // Bytes for `seconds` of SOURCE audio encoded at `speed` (percent) and
    // `kbps`: kbps * 125 bytes per output second, output seconds are
    // seconds * 100 / speed, plus 2% for the M4A container.
    function bytesFor(seconds, speed, kbps) {
        if ((seconds <= 0) || (speed <= 0)) { return 0l; }
        return seconds.toLong() * kbps * 125 * 102 / speed;
    }

    // Source second where global chunk k starts, or where the book ends when
    // there is no such chunk.
    function startOf(durs, k) {
        var c = Chunks.at(durs, k);
        if (c != null) { return c["start"]; }
        var total = 0;
        for (var i = 0; i < durs.size(); ++i) {
            if (durs[i] > 0) { total += durs[i]; }
        }
        return total;
    }

    // Source seconds in chunks k..limit-1.
    function secondsFrom(durs, k, limit) {
        var left = startOf(durs, limit) - startOf(durs, k);
        return (left > 0) ? left : 0;
    }

    // Source seconds in runs of chunks (see BookStore.gaps).
    function secondsIn(durs, runs) {
        var total = 0;
        for (var i = 0; i < runs.size(); ++i) { total += secondsFrom(durs, runs[i][0], runs[i][1]); }
        return total;
    }

    function kbpsOf(data) {
        var k = data["kbps"];
        if (Downloads.numeric(k) && (k >= 8) && (k <= 512)) { return k.toNumber(); }
        return DEFAULT_KBPS;
    }

    // Source seconds this selection would still download, or 0 when the file
    // list is unusable (Downloads.queue then reports the real error). Follows
    // queue's own choice of starting chunk: an interrupted download of the same
    // audio at the same speed fetches only the parts it misses; otherwise the
    // newer of the local and server positions picks the first part (see
    // DownloadWindow.firstAt), and a finished book is a full reread.
    function remainingFor(itemId, speed, data) {
        var files = data["files"];
        if (!(files instanceof Lang.Array)) { return 0; }
        var durs = [];
        for (var i = 0; i < files.size(); ++i) {
            if (!(files[i] instanceof Lang.Dictionary)) { return 0; }
            var d = files[i]["duration"];
            if (!Downloads.numeric(d) || (d < 0) || (d > 1000000000)) { return 0; }
            if (d > 0) { durs.add(d.toNumber()); }
        }
        if (durs.size() == 0) { return 0; }

        var pos = 0;
        var finished = false;
        var local = Progress.get(itemId);
        if (local != null) { pos = local[0]; finished = Progress.entryFinished(local); }
        var remote = data["progress"];
        if (Downloads.validProgress(remote)
            && Progress.serverWins(local, remote["currentTime"], remote["lastUpdate"],
                remote["isFinished"])) {
            pos = remote["currentTime"];
            finished = (remote["isFinished"] == true);
        }
        if (finished) { pos = 0; }
        var limit = DownloadWindow.limitAt(itemId, durs, pos);

        var meta = BookStore.get(itemId);
        if ((meta != null) && (BookStore.activeSpeed(itemId) == speed)
            && Chunks.same(meta["durs"], durs) && !Progress.isFinished(itemId)
            && (BookStore.lastHeld(itemId) >= 0)) {
            var from = (DownloadWindow.hours(itemId) == 0)
                ? Downloads.keptBase(itemId, JobStore.get(itemId))
                : DownloadWindow.firstAt(durs, pos);
            return secondsIn(durs, BookStore.gaps(itemId, from, limit));
        }
        return secondsFrom(durs, DownloadWindow.firstAt(durs, pos), limit);
    }

    // Bytes other queued books still have to download. Their bitrate is
    // unknown here, so this book's is assumed; each keeps its own speed.
    function pendingBytes(excludeId, kbps) {
        var total = 0l;
        var ids = JobStore.list();
        var doomed = Downloads.deleteIds();
        for (var i = 0; i < ids.size(); ++i) {
            if (ids[i].equals(excludeId) || Downloads.containsId(doomed, ids[i])) { continue; }
            var job = JobStore.get(ids[i]);
            if ((job == null) || !(job["durs"] instanceof Lang.Array)) { continue; }
            total += bytesFor(secondsIn(job["durs"], DownloadWindow.missing(ids[i], job)),
                PlaybackSpeed.normalize(job["speed"]), kbps);
        }
        return total;
    }

    // [neededMb, freeMb] when this selection will not fit in what is left of
    // the music budget, else null. `size`/`capacity` are the media cache's
    // bytes, as Media.getCacheStatistics() reports them; either may be null.
    function check(itemId, speed, data, size, capacity) {
        if (!(data instanceof Lang.Dictionary) || (size == null)
            || (capacity == null) || (capacity <= 0)) { return null; }
        var seconds = remainingFor(itemId, speed, data);
        if (seconds <= 0) { return null; }
        var kbps = kbpsOf(data);
        var needed = bytesFor(seconds, speed, kbps);
        var free = capacity.toLong() - size - pendingBytes(itemId, kbps);
        if (needed <= free) { return null; }
        if (free < 0) { free = 0l; }
        return [((needed + MB - 1) / MB).toNumber(), (free / MB).toNumber()];
    }

    function shortfall(itemId, speed, data) {
        var stats = null;
        try { stats = Media.getCacheStatistics(); } catch (e) { return null; }
        if (stats == null) { return null; }
        return check(itemId, speed, data, stats.size, stats.capacity);
    }
}
