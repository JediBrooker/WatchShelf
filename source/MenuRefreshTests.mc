using Toybox.Application;
using Toybox.Test;
using Toybox.WatchUi;

// Menus are built once and stay on the stack under the library, a picker or
// the sync screen. Each must show what Storage holds when it is shown again
// (see MenuRows). The real menus and Storage run below.

// A first book that lands while the main menu is open brings "Play downloaded".
(:test)
function downloadedMenuOffersPlayAfterAFirstBookLandsWhileItWasOpen(logger) {
    DeleteFixtures.clear();
    var menu = new DownloadedMenu();
    Test.assertEqual(menu.findItemById("play"), -1);
    DeleteFixtures.downloaded(DeleteFixtures.BOOK, 3, 0);
    menu.onShow();
    Test.assertMessage(menu.findItemById("play") >= 0, "play row after the book landed");
    Test.assertEqual(menu.findItemById("about"), new DownloadedMenu().findItemById("about"));
    DeleteFixtures.clear();
    return true;
}

// "Clear queue" only shows a toast, so the menu never gets an onShow: the row
// must go at once, not sit there until the menu is next shown.
(:test)
function downloadedMenuDropsClearQueueOnceTapped(logger) {
    PodcastFixtures.clear();
    Application.Storage.setValue(Store.DELETE_LIST, [PodcastFixtures.MANUAL]);
    var menu = new DownloadedMenu();
    var at = menu.findItemById("clearqueue");
    Test.assertMessage(at >= 0, "row offered while something is queued");
    new DownloadedMenuDelegate(menu).onSelect(menu.getItem(at));
    if (!(WatchUi has :showToast)) { WatchUi.popView(WatchUi.SLIDE_IMMEDIATE); }
    Test.assertEqual(menu.findItemById("clearqueue"), -1);
    PodcastFixtures.clear();
    return true;
}

// Same rows, new podcast status: the subtitle follows without a rebuild.
(:test)
function downloadedMenuRefreshesThePodcastStatus(logger) {
    PodcastFixtures.clear();
    var menu = new DownloadedMenu();
    Application.Storage.setValue("podcastStatus", "Downloads full");
    menu.onShow();
    Test.assertEqual(menu.getItem(menu.findItemById("podcasts")).getSubLabel(), "Downloads full");
    PodcastFixtures.clear();
    return true;
}

// Delete starts a sync that un-indexes the book, then comes back to the book
// list: the list must drop it.
(:test)
function playMenuDropsADeletedBook(logger) {
    DeleteFixtures.clear();
    DeleteFixtures.downloaded(DeleteFixtures.BOOK, 3, 0);
    DeleteFixtures.downloaded(DeleteFixtures.OTHER, 3, 0);
    var menu = new PlayMenu();
    Test.assertMessage(menu.findItemById(DeleteFixtures.BOOK) >= 0, "listed before the delete");
    BookStore.removeFromIndex(DeleteFixtures.BOOK);
    menu.onShow();
    Test.assertEqual(menu.findItemById(DeleteFixtures.BOOK), -1);
    Test.assertMessage(menu.findItemById(DeleteFixtures.OTHER) >= 0, "the other book stays");
    DeleteFixtures.clear();
    return true;
}

// The percentage follows a sync that landed more parts.
(:test)
function playMenuRefreshesTheSyncedPercentage(logger) {
    DeleteFixtures.clear();
    DeleteFixtures.downloaded(DeleteFixtures.BOOK, 2, 0);
    var menu = new PlayMenu();
    var at = menu.findItemById(DeleteFixtures.BOOK);
    var before = menu.getItem(at).getSubLabel();
    DeleteFixtures.writePages(DeleteFixtures.BOOK, BookStore.SLOT_PRIMARY, 3);
    menu.onShow();
    Test.assertMessage(!menu.getItem(at).getSubLabel().equals(before), "percentage moved");
    DeleteFixtures.clear();
    return true;
}

// An instant switch to a speed the watch holds comes back to this menu.
(:test)
function bookActionMenuShowsTheSwitchedSpeed(logger) {
    DeleteFixtures.clear();
    DeleteFixtures.downloaded(DeleteFixtures.BOOK, 3, 3);
    var meta = BookStore.get(DeleteFixtures.BOOK);
    meta["alt"] = 150;
    Application.Storage.setValue(BookStore.key(DeleteFixtures.BOOK), meta);
    var menu = new BookActionMenu(DeleteFixtures.BOOK, "Book");
    var at = menu.findItemById("speed");
    Test.assertEqual(menu.getItem(at).getSubLabel(), PlaybackSpeed.label(100));
    Test.assertMessage(BookStore.switchTo(DeleteFixtures.BOOK, 150), "alt held");
    menu.onShow();
    Test.assertEqual(menu.getItem(at).getSubLabel(), PlaybackSpeed.label(150));
    DeleteFixtures.clear();
    return true;
}

// "Add show" and a show's settings open on top of the podcast list.
(:test)
function podcastMenusFollowTheShowSettings(logger) {
    PodcastFixtures.clear();
    var list = new PodcastManageMenu();
    var entry = new PodcastBrowseMenu(PodcastFixtures.SHOW, "Test show");
    Test.assertEqual(list.findItemById(PodcastFixtures.SHOW), -1);
    Test.assertMessage(PodcastSettings.save(PodcastFixtures.SHOW, "Test show", true, 1, "newest", false), "enable");
    list.onShow();
    entry.onShow();
    Test.assertMessage(list.findItemById(PodcastFixtures.SHOW) >= 0, "show listed once enabled");
    Test.assertEqual(entry.getItem(entry.findItemById("automatic")).getSubLabel(),
        PodcastMenus.enabledLabel(true));
    Test.assertMessage(PodcastSettings.save(PodcastFixtures.SHOW, "Test show", false, 1, "newest", false), "disable");
    list.onShow();
    Test.assertEqual(list.findItemById(PodcastFixtures.SHOW), -1);
    PodcastFixtures.clear();
    return true;
}
