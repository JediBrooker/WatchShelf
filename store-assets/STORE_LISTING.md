# WatchShelf b50 for the Connect IQ Store

Use the four plain-text blocks below with `bin/WatchShelf-b50.iq`.
The sidecar with cover support is available as `ghcr.io/jedibrooker/watchshelf:latest`.
The package and text are ready for review. Neither has been submitted to Garmin.

Finished-book removal in b50 has been tested in the simulator only.

Before submission, check phone setup and cover retrieval with an HTTPS sidecar,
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
- Download just the part of a book you have left to hear. Long books download
  in small parts, so allow time for the transfer.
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

## What's New - b50

```
WATCHSHELF b50

- New: remove finished books from the watch automatically. Turn on Remove
  finished books under Downloaded or in the phone settings. Books go only
  after Audiobookshelf confirms they are finished, including books you
  finished on another device. Books already finished go at the next sync.
- Turn on Keep on watch in a book's menu to keep that book. A finished book
  you download again stays until you finish it again.
- Podcast episodes keep their own setting. Suggested by @lowgatelabs.

NEW IN b49

- Book covers are back on the player. Update the sidecar, connect your
  phone and select a title in Play downloaded. Up to three covers stay
  available offline. Custom proxy headers disable new cover requests.
- Cover requests use a short-lived ticket for one image. Your API key or
  login token stays out of the image URL.
- Choose Use phone (faster) to see where to enter your settings in Connect IQ
  Store. Your library opens when both settings arrive.
- Menus now refresh when you return. See new downloads, updated progress,
  speed changes and podcast settings without reopening the app. Thanks @koto60.
- The player does less work when moving between parts of a long book.

UPDATE THE SIDECAR

Cover art requires the latest sidecar. If you are upgrading from b35,
update the sidecar before downloading books.
Run the commands for your installation from the sidecar directory.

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
- Back now cancels the library picker while it loads. Thanks @koto60.
- Sidecar admins can use DEBUG_CAPTURE_DIR to troubleshoot transfers.
  Thanks @vacy.

b47
- Check how much space a book needs and choose to download what fits.
- For faster encoding on a Raspberry Pi, try TRANSCODE_AAC_CODER=fast and
  TRANSCODE_AUDIO_SAMPLE_RATE=22050. Thanks @koto60.

b46
- When storage is full, Last sync under Downloaded shows music cache usage
  and capacity. Include both when reporting a problem.

b45
- A progress bar shows how much of a book has been deleted.
- Set TRANSCODE_AUDIO_BITRATE_KBPS and TRANSCODE_AUDIO_CHANNELS in the
  sidecar's .env file to change audio quality. Thanks @psasnal.
- Fixed downloads from rclone and other FUSE mounts. Thanks @MavericSB.

b44
- Last sync under Downloaded shows timing, parts, retries and the last
  error code. Include these details when reporting a problem.
- Fixed a network interruption being reported as an expired session.

b43
- Sync now resumes a failed download from the same part.

b42
- Automatic podcast downloads can keep 1 to 5 unfinished episodes per show
  for up to 10 shows. Choose a podcast library, then Shows, then a show.
- Set a sleep timer from a book's menu or phone settings.
- Fixed phone setup with Audiobookshelf API keys, including SSO accounts.

b41
- Fixed the b40 startup error on fenix 8 47 mm AMOLED.

b40
- Added support for the fenix 9 family and other music-capable watches.
- Added "Made in Australia" to the Downloaded menu.

b39
- Store installs offer phone setup on first use.

b37, b38
- Choose a playback speed per book from 1.0x to 2.0x. The watch keeps
  the previous speed when space allows.

b36
- Browse podcast shows and sync progress per episode.
- Set an optional proxy header under Downloaded, then Proxy header.
- Fixed playback of books with hundreds of parts. Thanks @Ayfteyd7Od
  and @idanbauer.
- Fixed login on vivoactive 4 / 4s and Venu / Venu D with an on-watch
  character wheel.
- Fixed an issue that could overwrite a newer position from another device.

Thanks also to @alt-13, @treyg and @pbzdyl for their contributions.
```
