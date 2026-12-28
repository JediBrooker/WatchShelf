using Toybox.Timer;
using Toybox.WatchUi;

// First-run choice: type the setup on the watch, or enter it on the phone.
//
// Why this screen exists: entering a sidecar URL, username and password on the
// character wheel costs around 359 button presses (the URL alone is ~190).
// Garmin Connect settings avoid ALL of it - AbsApi.serverUrl() already falls
// back to the absServerUrl property and authToken() to absApiKey, so setting
// both there satisfies isConfigured() and the watch never asks for anything.
// That path has worked all along and nothing pointed at it; LibraryView went
// straight into the wheel.
//
// It is offered as a CHOICE rather than advice because phone settings only
// exist for a Connect IQ Store install - a sideloaded app has none, and there
// is no reliable way for the app to tell which it is. Telling a sideloader to
// "use Garmin Connect" would strand them.
//
// Shown only when NOTHING is configured. A re-login after an expired session
// keeps the server URL, so it goes straight to the fields that are missing.
module Setup {
    function start() {
        // Replace the loading view. It already ran onShow and cannot start
        // another fetch when the user backs out of setup.
        WatchUi.switchToView(new SetupMenu(), new SetupMenuDelegate(), WatchUi.SLIDE_LEFT);
    }

    // True when the watch holds no configuration at all - neither an on-watch
    // login nor anything from phone settings.
    function isUnconfigured() {
        return AbsApi.serverUrl() == null;
    }
}

class SetupMenu extends WatchUi.Menu2 {
    function initialize() {
        Menu2.initialize({ :title => WatchUi.loadResource(Rez.Strings.setupTitle) });
        // Phone first: it is the one that costs nothing, and a user who can use
        // it should see it before committing to the wheel.
        addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.setupOnPhone),
            WatchUi.loadResource(Rez.Strings.setupStoreOnly), "phone", null));
        addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.setupOnWatch),
            null, "watch", null));
    }
}

class SetupMenuDelegate extends WatchUi.Menu2InputDelegate {
    function initialize() {
        Menu2InputDelegate.initialize();
    }

    function onSelect(item) {
        var id = item.getId();
        if ((id instanceof Toybox.Lang.String) && id.equals("phone")) {
            var help = new PhoneSetupMenu();
            WatchUi.switchToView(help, new PhoneSetupDelegate(help), WatchUi.SLIDE_LEFT);
            return;
        }
        // switchToView, not push: the login flow replaces this screen so Back
        // from the library does not land back on the setup chooser.
        WatchUi.switchToView(new LoginView(), new LibraryViewDelegate(), WatchUi.SLIDE_LEFT);
    }

    function onBack() {
        WatchUi.popView(WatchUi.SLIDE_RIGHT);
    }
}

// Each step is a scrollable row so short, round screens don't clip a block
// of instructions. Poll only while visible. Settings can arrive one at a time.
class PhoneSetupMenu extends WatchUi.Menu2 {
    private var mTimer;

    function initialize() {
        Menu2.initialize({ :title => WatchUi.loadResource(Rez.Strings.setupPhoneTitle) });
        addItem(new WatchUi.MenuItem("Connect IQ Store",
            WatchUi.loadResource(Rez.Strings.setupMusic), "device", null));
        addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.AppName),
            WatchUi.loadResource(Rez.Strings.setupSettings), "settings", null));
        addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.settingServerUrl),
            WatchUi.loadResource(Rez.Strings.setupSidecar), "url", null));
        addItem(new WatchUi.MenuItem(WatchUi.loadResource(Rez.Strings.settingApiKey),
            WatchUi.loadResource(Rez.Strings.setupSave), "key", null));
    }

    function onShow() {
        if (mTimer != null) { return; }
        mTimer = new Timer.Timer();
        mTimer.start(method(:check), 1000, true);
    }

    function onHide() { stopChecking(); }

    function stopChecking() {
        if (mTimer != null) { mTimer.stop(); mTimer = null; }
    }

    function check() {
        if ((mTimer == null) || !AbsApi.isConfigured()) { return; }
        stopChecking();
        openLibrary();
    }

    function openLibrary() {
        WatchUi.switchToView(new LibraryView(), new LibraryViewDelegate(), WatchUi.SLIDE_LEFT);
    }
}

class PhoneSetupDelegate extends WatchUi.Menu2InputDelegate {
    private var mHelp;
    function initialize(help) {
        Menu2InputDelegate.initialize();
        mHelp = help;
    }
    function onSelect(item) { mHelp.check(); }
    function onBack() {
        if (AbsApi.isConfigured()) { mHelp.check(); }
        else { Setup.start(); }
    }
}
