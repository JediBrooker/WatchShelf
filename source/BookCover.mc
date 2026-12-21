using Toybox.Communications;
using Toybox.System;

// Foreground only. Start while choosing a speed, then retry missing art when
// opening a downloaded title. Neither audio sync nor playback waits on this.
class BookCover {
    const MIN_FREE_BYTES = 96 * 1024;
    private var mItem;
    private var mServer;
    private var mToken;
    private var mBitmap;

    function initialize(id) { mItem = id; }

    function phoneConnected() { return System.getDeviceSettings().phoneConnected; }

    function send(url, params, options, cb) {
        Communications.makeImageRequest(url, params, options, cb);
    }

    function begin() {
        try {
            // makeImageRequest has no :headers. Never fall back to sending
            // a protected request without its proxy header, or put it in a URL.
            if (!AbsApi.isConfigured() || AbsApi.hasProxyHeader() || !phoneConnected()) { return; }
            // A large Browse menu may still be on the stack. Leave headroom
            // for the image, its serialized copy and the upcoming file list.
            if (System.getSystemStats().freeMemory < MIN_FREE_BYTES || BookStore.art(mItem) != null) { return; }
            mServer = AbsApi.sidecarBase();
            mToken = AbsApi.authToken();
            var px = BookStore.ART_PX;
            send(mServer + "/cover", { "item" => mItem, "w" => px.toString(), "token" => mToken },
                { :maxWidth => px, :maxHeight => px }, method(:onImage));
        } catch (e) {
            // A failed image request must never interrupt the book menu.
        }
    }

    function onImage(code, bitmap) {
        if (code != 200 || bitmap == null) { return; }
        mBitmap = bitmap;
        saveIfOwned();
    }

    // The image and /files can finish in either order. Never create persistent
    // keys for a cancelled picker, a deleted book or a previous login.
    function saveIfOwned() {
        if (mBitmap == null) { return; }
        if (!mServer.equals(AbsApi.serverUrl()) || !mToken.equals(AbsApi.authToken()) ||
            AbsApi.hasProxyHeader() || Downloads.containsId(Downloads.deleteIds(), mItem)) {
            mBitmap = null;
            return;
        }
        if (Downloads.inBookIndex(mItem) || Downloads.containsId(JobStore.list(), mItem)) {
            BookStore.saveArt(BookStore.artKey(mItem), mBitmap);
            mBitmap = null;
        }
    }
}

// Each playback delegate serves one title. A foreground request may still
// be finishing on its first START. Keep checking the cache until the cover
// arrives, without sending the same bitmap to the player on every part.
class PlayerArt {
    private var mItem;
    private var mDefaultShown = false;

    function initialize(id) { mItem = id; }

    function show() {
        if (mItem == null) { return; }
        try {
            var image = BookStore.art(mItem);
            if (image == null && mDefaultShown) { return; }
            setArt(image);
            if (image == null) { mDefaultShown = true; }
            else { mItem = null; }
        } catch (e) {
            // Unsupported or unreadable art must not break playback.
            mItem = null;
        }
    }

    function setArt(image) { Toybox.Media.setAlbumArt(image); }
}
