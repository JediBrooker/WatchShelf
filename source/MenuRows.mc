using Toybox.WatchUi;

// Menus are built once, then sit on the stack under the library, a picker or
// the sync screen while Storage changes beneath them. Their onShow passes a
// freshly built copy of themselves, and this brings the shown menu up to date
// with it. Same rows: labels and subtitles are updated in place, which keeps
// the focus where it was. Different rows: the fresh rows replace them.
module MenuRows {
    function sync(menu, fresh) {
        var n = 0;
        var same = true;
        while (fresh.getItem(n) != null) {
            var shown = menu.getItem(n);
            same = same && (shown != null) && shown.getId().equals(fresh.getItem(n).getId());
            n += 1;
        }
        same = same && (menu.getItem(n) == null);
        if (same) {
            for (var i = 0; i < n; ++i) {
                menu.getItem(i).setLabel(fresh.getItem(i).getLabel());
                menu.getItem(i).setSubLabel(fresh.getItem(i).getSubLabel());
            }
            return;
        }
        while (menu.getItem(0) != null) { menu.deleteItem(0); }
        for (var i = 0; i < n; ++i) { menu.addItem(fresh.getItem(i)); }
    }
}
