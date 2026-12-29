using Toybox.Application;
using Toybox.Test;

// Chunks live in slots numbered from the start of the book, so a book can hold
// any set of chunks: a tail, a gap, a chunk added in front of what is already
// there. None of that may move another chunk, and a missing page must never
// stop a reader. Readers walk only the pages a book has written, so a chunk
// far into a very long book costs one page, not every page before it.
(:test)
module SlotFixtures {
    const BOOK = "__ws_slot_book";
    // 10 hours in one file: chunks 0-199, pages 0-3 at 64 per page.
    const DURS = [36000];

    function ref(k) { return "__ws_slot_ref_" + k.toString(); }
    function page(p) { return Application.Storage.getValue(BookStore.pageKeyFor(BOOK, BookStore.SLOT_PRIMARY, p)); }

    function clear() {
        BookStore.removeFromIndex(BOOK); BookStore.deleteBook(BOOK);
    }
    function book() {
        clear();
        BookStore.ensureMeta(BOOK, "Slots", "Test", DURS, 100);
    }
}

(:test)
function bookSlotsHoldAChunkFarIntoTheBook(logger) {
    SlotFixtures.book();
    Test.assertEqual(BookStore.pageRange(SlotFixtures.BOOK)[1], -1);
    BookStore.saveChunk(SlotFixtures.BOOK, 150, SlotFixtures.ref(150));
    // Only page 2 (chunks 128-191) exists; nothing is written for 0-127, and
    // readers walk only page 2.
    Test.assertEqual(BookStore.pageRange(SlotFixtures.BOOK)[0], 2);
    Test.assertEqual(BookStore.pageRange(SlotFixtures.BOOK)[1], 2);
    Test.assertMessage(SlotFixtures.page(0) == null, "no page before the chunk");
    Test.assertMessage(SlotFixtures.page(1) == null, "no page before the chunk");
    Test.assertEqual(SlotFixtures.page(2).size(), 23);
    Test.assertEqual(SlotFixtures.page(2)[22], SlotFixtures.ref(150));
    Test.assertEqual(BookStore.count(SlotFixtures.BOOK), 1);
    Test.assertEqual(BookStore.firstHeld(SlotFixtures.BOOK), 150);
    Test.assertEqual(BookStore.lastHeld(SlotFixtures.BOOK), 150);
    Test.assertEqual(BookStore.nextChunk(SlotFixtures.BOOK), 151);
    // Readers walk past the missing pages and find it at its real time.
    var playlist = []; var orders = []; var starts = []; var spans = []; var globals = [];
    BookStore.appendPlaylist(SlotFixtures.BOOK, 0, playlist, orders, starts, spans, globals);
    Test.assertEqual(playlist.size(), 1);
    Test.assertEqual(starts[0], 150 * Chunks.LEN);
    Test.assertEqual(globals[0], 150);
    SlotFixtures.clear();
    return true;
}

(:test)
function bookSlotsTakeAnEarlierChunkWithoutMovingAny(logger) {
    SlotFixtures.book();
    BookStore.saveChunk(SlotFixtures.BOOK, 150, SlotFixtures.ref(150));
    BookStore.saveChunk(SlotFixtures.BOOK, 151, SlotFixtures.ref(151));
    // An earlier chunk, on another page, after the later ones.
    BookStore.saveChunk(SlotFixtures.BOOK, 10, SlotFixtures.ref(10));
    Test.assertEqual(BookStore.count(SlotFixtures.BOOK), 3);
    Test.assertEqual(BookStore.firstHeld(SlotFixtures.BOOK), 10);
    Test.assertEqual(BookStore.pageRange(SlotFixtures.BOOK)[0], 0);
    Test.assertEqual(SlotFixtures.page(2)[22], SlotFixtures.ref(150));

    var playlist = []; var orders = []; var starts = []; var spans = []; var globals = [];
    BookStore.appendPlaylist(SlotFixtures.BOOK, 0, playlist, orders, starts, spans, globals);
    Test.assertEqual(playlist.size(), 3);
    Test.assertEqual(playlist[0], SlotFixtures.ref(10));
    Test.assertEqual(playlist[2], SlotFixtures.ref(151));
    Test.assertEqual(starts[0], 1800);
    Test.assertEqual(starts[1], 27000);
    Test.assertEqual(globals[2], 151);
    SlotFixtures.clear();
    return true;
}

(:test)
function bookSlotsDeleteAroundGaps(logger) {
    SlotFixtures.book();
    BookStore.saveChunk(SlotFixtures.BOOK, 10, SlotFixtures.ref(10));
    BookStore.saveChunk(SlotFixtures.BOOK, 150, SlotFixtures.ref(150));
    var known = {};
    BookStore.addRefIds(SlotFixtures.BOOK, known);
    Test.assertEqual(known.size(), 2);

    // Empty slots cost no budget: one eviction takes chunk 150 and its page.
    BookStore.evicted = [];
    Test.assertEqual(BookStore.dropSome(SlotFixtures.BOOK, 0, 0, 1), 1);
    Test.assertEqual(BookStore.evicted[0], SlotFixtures.ref(150));
    BookStore.evicted = null;
    Test.assertMessage(SlotFixtures.page(2) == null, "page with only empty slots left is removed");
    Test.assertEqual(BookStore.count(SlotFixtures.BOOK), 1);

    BookStore.deleteBook(SlotFixtures.BOOK);
    Test.assertMessage(SlotFixtures.page(0) == null, "every page gone");
    Test.assertMessage(BookStore.get(SlotFixtures.BOOK) == null, "metadata gone last");
    return true;
}

// A version change drops every download, but not listening that has yet to
// reach Audiobookshelf, nor the podcast subscriptions.
(:test)
function versionWipeKeepsProgressAndSubscriptions(logger) {
    PodcastFixtures.clear();
    PodcastFixtures.show(2, false);
    PodcastFixtures.downloaded(PodcastFixtures.ONE, true);
    Progress.record(PodcastFixtures.ONE, 120, 100, false);

    Store.wipeDownloads();

    Test.assertEqual(BookStore.count(PodcastFixtures.ONE), 0);
    Test.assertMessage(PodcastSettings.owner(PodcastFixtures.ONE) == null, "ownership went with the audio");
    Test.assertEqual(Progress.get(PodcastFixtures.ONE)[0], 120);
    Test.assertMessage(Progress.hasDirty(), "unsent listening is still queued to send");
    Test.assertEqual(PodcastSettings.list().size(), 1);
    Test.assertEqual(PodcastSettings.get(PodcastFixtures.SHOW)["limit"], 2);
    PodcastFixtures.own(PodcastFixtures.ONE); // the episode can be downloaded again
    PodcastFixtures.clear();
    return true;
}

// Listened offline on the watch, then further on the phone. The book is no
// longer on the watch, but its newer server position must still win.
(:test)
function unsentProgressIsPulledBeforeItIsPushed(logger) {
    PodcastFixtures.clear();
    Progress.record(PodcastFixtures.MANUAL, 120, 100, false);
    var exchange = new PodcastProgressHarness();
    exchange.start(exchange.method(:done));
    Test.assertEqual(exchange.pulls, 1);
    exchange.respond(200, PodcastFixtures.remote(200, 200, false));
    Test.assertEqual(exchange.pushes, 0);
    Test.assertEqual(Progress.get(PodcastFixtures.MANUAL)[0], 200);
    PodcastFixtures.clear();
    return true;
}
