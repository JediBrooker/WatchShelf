using Toybox.Test;

// Issue #101: the firmware's music budget (media cache capacity) can be far
// below the watch's free space. StorageCheck estimates a book's remaining
// audio against what is left of it before queueing.
(:test)
module StorageFixtures {
    const BOOK = "__ws_storage_book";
    const MB = 1048576;
    // One 10-hour file.
    function files(progress, kbps) {
        var d = { "title" => "Long", "author" => "A",
            "files" => [{ "ino" => "7", "duration" => 36000 }], "progress" => progress };
        if (kbps != null) { d["kbps"] = kbps; }
        return d;
    }
    // Test.assertEqual compares arrays by reference.
    function same(got, want) {
        var ok = (got != null) && (got.size() == want.size());
        for (var i = 0; ok && (i < want.size()); ++i) { ok = (got[i] == want[i]); }
        Test.assertMessage(ok, "got " + got + ", want " + want);
    }
    function clear() {
        PodcastFixtures.clear();
        JobStore.remove(BOOK); BookStore.removeFromIndex(BOOK);
        BookStore.deleteBook(BOOK); Progress.remove(BOOK);
    }
}

(:test)
function storageBytesForBitrateAndSpeed(logger) {
    // 1 h at 96 kbps: 3600 * 12000 bytes, plus 2% for the container.
    Test.assertEqual(StorageCheck.bytesFor(3600, 100, 96), 44064000l);
    Test.assertEqual(StorageCheck.bytesFor(3600, 200, 96), 22032000l);
    Test.assertEqual(StorageCheck.bytesFor(3600, 100, 32), 14688000l);
    Test.assertEqual(StorageCheck.bytesFor(0, 100, 96), 0l);
    // 75 h (the Chunks.MAX_TOTAL span) at 320 kbps must not overflow.
    Test.assertMessage(StorageCheck.bytesFor(270000, 100, 320) > 10000000000l, "Long arithmetic");
    return true;
}

(:test)
function storageBitrateFromSidecarOrDefault(logger) {
    Test.assertEqual(StorageCheck.kbpsOf({ "kbps" => 48 }), 48);
    Test.assertEqual(StorageCheck.kbpsOf({}), 96);
    Test.assertEqual(StorageCheck.kbpsOf({ "kbps" => "48" }), 96);
    Test.assertEqual(StorageCheck.kbpsOf({ "kbps" => 9999 }), 96);
    return true;
}

(:test)
function storageRemainingFollowsProgressAndResume(logger) {
    StorageFixtures.clear();
    var id = StorageFixtures.BOOK;
    Test.assertEqual(StorageCheck.remainingFor(id, 100, StorageFixtures.files(null, null)), 36000);
    // Halfway: the download starts at the part holding 18000 s, which begins
    // exactly there (part 100).
    var half = PodcastFixtures.remote(18000, 100, false);
    Test.assertEqual(StorageCheck.remainingFor(id, 100, StorageFixtures.files(half, null)), 18000);
    // Finished: a reread downloads the whole book.
    var done = PodcastFixtures.remote(36000, 100, true);
    Test.assertEqual(StorageCheck.remainingFor(id, 100, StorageFixtures.files(done, null)), 36000);
    // A newer local position beats an older server one (part from 29880 s).
    Progress.record(id, 30000, 200, false);
    Test.assertEqual(StorageCheck.remainingFor(id, 100, StorageFixtures.files(half, null)), 6120);
    Progress.remove(id);

    // Interrupted download at the same speed resumes after its two cached parts.
    BookStore.ensureMeta(id, "Long", "A", [36000], 100);
    BookStore.saveChunk(id, 0, "__storage_ref0__");
    BookStore.saveChunk(id, 1, "__storage_ref1__");
    var resumed = StorageCheck.remainingFor(id, 100, StorageFixtures.files(null, null));
    Test.assertMessage(resumed == 35640, "resume: " + resumed + " next=" + BookStore.nextChunk(id)
        + " speed=" + BookStore.activeSpeed(id) + " meta=" + BookStore.get(id));
    // Another speed is a new encoding of the whole book.
    Test.assertEqual(StorageCheck.remainingFor(id, 150, StorageFixtures.files(null, null)), 36000);
    // Unusable file lists are left to Downloads.queue to report.
    Test.assertEqual(StorageCheck.remainingFor(id, 100, { "files" => [{ "duration" => "x" }] }), 0);
    Test.assertEqual(StorageCheck.remainingFor(id, 100, { "tooManyFiles" => true }), 0);
    StorageFixtures.clear();
    return true;
}

(:test)
function storageCheckWarnsOnlyWhenTheBookWontFit(logger) {
    StorageFixtures.clear();
    var id = StorageFixtures.BOOK;
    var mb = StorageFixtures.MB;
    // Other tests' queued jobs, if any, count against the space too.
    var pending = StorageCheck.pendingBytes(id, 96);
    var data = StorageFixtures.files(null, 96);
    // 10 h at 96 kbps needs 440,640,000 bytes: 421 MB rounded up.
    StorageFixtures.same(StorageCheck.check(id, 100, data, 1000l * mb, 1200l * mb + pending), [421, 200]);
    Test.assertMessage(StorageCheck.check(id, 100, data, 1000l * mb, 1500l * mb + pending) == null, "fits or unknown");
    // Twice the speed halves the audio.
    Test.assertMessage(StorageCheck.check(id, 200, data, 1000l * mb, 1300l * mb + pending) == null, "fits or unknown");
    // A lower sidecar bitrate fits the same book: 32 kbps needs 141 MB.
    Test.assertMessage(StorageCheck.check(id, 100, StorageFixtures.files(null, 32), 1000l * mb, 1200l * mb + pending) == null, "fits or unknown");
    // Already over the limit (the 1300/1299 MB report): nothing is free.
    StorageFixtures.same(StorageCheck.check(id, 100, data, 1300l * mb + pending, 1299l * mb + pending), [421, 0]);
    // No capacity from the firmware: never warn.
    Test.assertMessage(StorageCheck.check(id, 100, data, 1300l * mb, null) == null, "fits or unknown");
    Test.assertMessage(StorageCheck.check(id, 100, data, 1300l * mb, 0l) == null, "fits or unknown");
    Test.assertMessage(StorageCheck.check(id, 100, data, null, 1299l * mb) == null, "fits or unknown");
    StorageFixtures.clear();
    return true;
}

(:test)
function storagePendingCountsOtherQueuedBooks(logger) {
    StorageFixtures.clear();
    var before = StorageCheck.pendingBytes(StorageFixtures.BOOK, 96);
    SyncResumeFixtures.queueManual();
    // The 500 s manual fixture at 1.0x and 96 kbps.
    Test.assertEqual(StorageCheck.pendingBytes(StorageFixtures.BOOK, 96) - before, 6120000l);
    // A book never counts against itself.
    Test.assertEqual(StorageCheck.pendingBytes(PodcastFixtures.MANUAL, 96), before);
    StorageFixtures.clear();
    return true;
}
