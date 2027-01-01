# WatchShelf b52 for the Connect IQ Store

Use the four plain-text blocks below with `bin/WatchShelf-b52.iq`.
The sidecar with cover support is available as `ghcr.io/jedibrooker/watchshelf:latest`.
The package and text are ready for review. Neither has been submitted to Garmin.

Updating from b51 keeps downloads. Updating from b50 or earlier deletes every
downloaded book from the watch once, because b51 stores parts differently
(`Versions.V5`). Keep that note in the description and in What's New.

The earlier 10 minutes (#129) work on a Forerunner 255S Music. That was before
they were changed to download backwards from the position, which has been tested
in the simulator only. Before submission, update a watch that holds a b51
download and check that the book still plays. Then download a book you are partway
through, stop the sync early and press Resume: it should start at your position.

Saving a skip back right after Resume (#126) was tried on the same watch before
its last fixes, which have been tested in the simulator only. Resume a book, skip
back 30 seconds before it reaches the old position, then pause. Close the player
and open the book again: the saved position should be the earlier one.

The position fix in b51 (#125) still needs a check on a watch: listen on the
phone, open the book on the watch and press Resume. It should start near the
phone's position.

Also check phone setup and cover retrieval with an HTTPS sidecar,
then disconnect the phone and play the book again. Compare track transitions
on a fēnix 9 Pro and a Descent Mk3i. The reported pause remains unconfirmed
on hardware. Unattended Wi-Fi sync while charging also needs a Venu 4 check.

Keep the fields in plain ASCII and avoid angle brackets. What's New has a
4,000-character limit. Keep the history since b35 in newest-first order.

## App name

```
WatchShelf
```

## Short description

```
Play Audiobookshelf books and podcasts offline on your watch. Sync progress across devices.
```

## Description

```
UPDATING FROM b50 OR EARLIER? The update removes downloaded books and
episodes from the watch once. Download them again afterwards. Your login,
listening progress and podcast subscriptions are kept. Updating from b51
keeps your downloads.

Download audiobooks and podcasts from your own Audiobookshelf library to
your Garmin watch. Pair Bluetooth headphones, leave your phone at home and
pick up where you left off. Sync your progress to continue on another device.

WHAT YOU NEED
- A self-hosted Audiobookshelf server with your own books or podcasts.
- The free WatchShelf sidecar, a small service that prepares audio for your
  watch. Give the sidecar a public HTTPS address. Audiobookshelf itself can
  stay private.

Setup guide and source code (MIT license)
github.com/JediBrooker/WatchShelf

FIRST-TIME SETUP
1. On the watch, open WatchShelf, choose Browse library, then Use phone
   (faster). Keep that screen open.
2. On your phone, open Connect IQ Store, tap Device and select your watch.
   Open My Music, then WatchShelf, then Settings.
3. In WatchShelf URL, enter the sidecar's HTTPS address, for example
   https://watchshelf.example.com. Leave off /health.
4. In Audiobookshelf API key, paste a key for a user with download permission.
   Tap Save. Keep the phone connected until your library opens.

If you left the setup screen, open Browse library again. You can also choose
Type on watch and sign in with the sidecar URL and your Audiobookshelf
username and password.

LISTEN OFFLINE
- Browse by author, series or collection, or open Continue Listening.
- Download just the part of a book you have left to hear, plus about 10
  minutes before it so you can skip back. Long books download in small
  parts, so allow time for the transfer.
- Short on space? Set Download ahead in a book's menu to keep only its next
  1 to 10 hours. Each sync removes what you heard and fetches the next parts.
- Open a book while your phone is connected and Resume picks up where you
  stopped on another device.
- Choose a speed from 1.0x to 2.0x per book. Changing speed may download
  another copy. Switch back instantly if the previous copy is still saved.
- Skip chapters, jump 30 seconds or set a sleep timer for 5 to 120 minutes.
  The timer stops playback at the end of the current part.
- The player shows the time in the current part and your percentage through
  the whole book on the artist line.

FINISHED BOOKS
Turn on Remove finished books under Downloaded or in the phone settings to
free up space. A book is deleted from the watch after Audiobookshelf confirms
it is finished. Your history on the server is kept. Turn on Keep on watch in
a book's menu to keep that book. This is off by default.

COVER ART
Update the sidecar and connect your phone. Select a new book to download
or open an existing title in Play downloaded to fetch its cover. The watch
keeps up to three covers offline and can clear them to make room for
progress and downloads. A custom proxy header disables new cover requests.

PODCASTS
Episodes must already be downloaded in Audiobookshelf. Turn on automatic
downloads per show to keep 1 to 5 unfinished episodes. Choose the order and
speed, and optionally remove finished episodes after progress syncs. Select
Keep on watch to keep an episode.

Automatic downloads are off by default. When enabled, the watch requests
a sync while charging. Garmin controls when it runs. You can also choose
Sync now without connecting the charger.
```

## What's New - b52

```
WATCHSHELF b52

UPDATING FROM b50 OR EARLIER? This removes downloaded books and episodes
from the watch once. Download them again afterwards. Your login, listening
progress and podcast subscriptions are kept. Updating from b51 keeps your
downloads.

- New downloads now include about 10 minutes before your position, so you
  can skip back to catch up on what you last heard. Thanks @koto60.
- The part at your position downloads first and the earlier minutes last.
- Books set to Download ahead get the earlier minutes at their next sync.
  To add them to another book, delete it and download it again.
- Fixed: skipping back right after Resume was forgotten if you stopped
  before reaching your old position. Thanks @koto60.

NEW IN b51
- Fixed: playing a book on the watch could overwrite a newer position from
  your phone. The watch now checks Audiobookshelf when you open a book.
  Reported by @arturl86.
- Download ahead keeps only the next 1 to 10 hours of a book on the watch.
  Set it when downloading, or later in the book's menu. Thanks @koto60.
- Skipping on the last part no longer jumps back to the first one.

NEW IN b50
- Turn on Remove finished books under Downloaded or in the phone settings.
  Books go after Audiobookshelf confirms they are finished. Keep on watch
  in a book's menu keeps that book. Suggested by @lowgatelabs.

NEW IN b49
- Book covers are back on the player. Update the sidecar, connect your
  phone and select a title in Play downloaded. Custom proxy headers
  disable new cover requests.
- Use phone (faster) shows where to enter your settings.
- Menus refresh when you return. Thanks @koto60.

UPDATE THE SIDECAR
Covers need the latest sidecar. If you are upgrading from b35, update it
before downloading books. Run this from the sidecar directory.

Prebuilt image
  docker compose -f docker-compose.ghcr.yml pull
  docker compose -f docker-compose.ghcr.yml up -d
Built from source
  git pull
  docker compose up -d --build
Installed with install.sh? Run the installer again.

EARLIER CHANGES SINCE b35

b48
- Fixed a blank player on books split into many files. Reported by @vacy.
- Fixed "Media Error Occurred" when starting long books. Thanks @koto60.

b47
- Check how much space a book needs and choose to download what fits.
- Faster encoding options for a Raspberry Pi. Thanks @koto60.

b46
- When storage is full, Last sync shows music cache usage and capacity.

b45
- A progress bar shows how much of a book has been deleted.
- Audio quality can be set in the sidecar's .env file. Thanks @psasnal.
- Fixed downloads from rclone and other FUSE mounts. Thanks @MavericSB.

b44
- Last sync under Downloaded shows timing, parts, retries and errors.

b43
- Sync now resumes a failed download from the same part.

b42
- Automatic podcast downloads keep 1 to 5 unfinished episodes per show.
- Set a sleep timer from a book's menu or phone settings.
- Fixed phone setup with Audiobookshelf API keys, including SSO accounts.

b41
- Fixed the b40 startup error on fenix 8 47 mm AMOLED.

b40
- Added the fenix 9 family and other music-capable watches.

b39
- Store installs offer phone setup on first use.

b37, b38
- Choose a playback speed per book from 1.0x to 2.0x.

b36
- Browse podcast shows and sync progress per episode.
- Set an optional proxy header under Downloaded, then Proxy header.
- Fixed playback of books with hundreds of parts. Thanks @Ayfteyd7Od
  and @idanbauer.
- Fixed login on vivoactive 4 / 4s and Venu / Venu D.

Thanks also to @alt-13, @treyg and @pbzdyl for their contributions.
```
