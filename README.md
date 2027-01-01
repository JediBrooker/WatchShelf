# WatchShelf

A Garmin **Audio Content Provider** app that downloads and plays audiobooks from a
self-hosted [Audiobookshelf](https://audiobookshelf.org) (ABS) server on a **Garmin
Tactix 8** (and other music-capable Garmin watches). Log in on the watch, browse your
whole library, download a book, and listen offline — with two-way progress sync.

> **Current source build `b52`** starts new downloads about 10 minutes before your
> position, so you can skip back, and saves a skip back made right after Resume.
> Updating from b51 keeps downloaded books. Earlier versions of both were tried on
> a Forerunner 255S Music; the final versions were tested in the simulator only.
>
> Build `b51` no longer overwrites a newer position from another device when you
> play a book on the watch, and can keep just the next hours of a book ("Download
> ahead"). **Updating from b50 or earlier removes downloaded books from the watch
> once**; login, progress and podcast subscriptions are kept.
>
> Build `b50` can remove finished audiobooks from the watch (off by default).
>
> Build `b49` added player covers and guided phone setup.
> It also reduced the work at track changes. Physical-watch playback still
> needs testing. See the [transition measurements](docs/playback-transitions.md).
>
> Build `b45` — Deleting a book now removes it in batches and
> moves the progress bar as it goes, instead of sitting at 0% until a long book
> is entirely gone. Simulator only so far.
>
> Build `b44`: a new **Last sync** row shows what the most
> recent sync did: when it started, how it ended (or "Did not finish"), parts
> downloaded, retries, the last reply and the last failure code. Include it when
> reporting a sync problem. It has only run in the simulator so far.
>
> Build `b43`: a failed chunk no longer cancels a download.
> WatchShelf retries it, then keeps the book queued so **Sync now** carries on
> from the same part, with no need to select the book again. Physical-watch
> confirmation is still outstanding.
>
> Build `b42` added optional per-show automatic podcast
> downloads, download order/speed, and safe removal of finished automatic episodes.
> Update the watch and sidecar together. Automatic downloads start off; native
> charging and unattended Wi-Fi behavior still require physical-watch validation.
> The source build tag is separate from the Connect IQ Store version.
>
> b41's startup-crash workaround, sleep timer and phone API-key fix remain included.
> See the [b42 validation report](docs/podcast-auto-sync-validation.md) for tests,
> resource measurements and remaining physical-watch checks.
>
> Since b35: a long-book playback crash fixed, on-watch login no longer requires a
> system keyboard (vívoactive 4 / 4s, Venu / Venu D), an optional reverse-proxy
> auth header, podcast libraries, prebuilt multi-arch sidecar images, and live
> progress pushes that no longer clobber another device's newer position.
>
> b37/b38 add per-book playback speed (1.0x–2.0x), chosen from a downloaded
> book's playback menu. The watch keeps the previous encoding when there is
> room, so switching back to a speed you already have is instant. **Requires an
> updated sidecar** — the watch asks for `fmt=m4a3`, which older ones reject.

## Architecture — the watch talks only to the sidecar

A real ABS library is mostly **single files of 200 MB – 1 GB** (a 25-hour book is one
1 GB file). A watch can't download a file that big in one request, and it can't accept
an "item detail" response large enough to even *list* a many-file book. So WatchShelf
puts a tiny **Node + ffmpeg sidecar** in front of ABS, and the watch talks to **only
the sidecar**:

- lean lists (`/libraries`, `/continue`, `/list`, `/authors`, `/series`,
  `/collections`, `/files`, `/podcasts/candidates`) so nothing overflows the watch;
- `/transcode` cuts a small on-demand AAC/M4A chunk out of any file via HTTP Range
  (it never downloads the whole gigabyte), with a real container so the native
  player shows a position/time indicator;
- `/cover-ticket` prepares a small JPEG for the native player, then `/cover` serves it by ticket;
- `/login` + `/progress` proxy to ABS, so **Audiobookshelf itself never has to be
  exposed to the internet** — it can stay fully private.

The sidecar ships as a prebuilt multi-arch image —
`ghcr.io/jedibrooker/watchshelf:latest` (amd64 + arm64) — if you'd rather drop it
into an existing Docker stack than build it.

You expose the **sidecar** at any HTTPS URL and enter *that* URL on the watch. One
command installs the sidecar and walks you through exposing it:

```
bash -c "$(curl -fsSL https://raw.githubusercontent.com/JediBrooker/WatchShelf/main/sidecar/install.sh)"
```

Or do it by hand — a plain, step-by-step guide (including *why* the sidecar is
needed at all) for each of **Cloudflare Tunnel, nginx, Apache, Caddy, and
Traefik** is in [sidecar/GETTING_STARTED.md](sidecar/GETTING_STARTED.md).

If you'd rather the sidecar didn't answer strangers at all, the watch can send a
**secret header** on every request for your proxy to require — optional, set
on-watch under **Downloaded → Proxy header**, with per-proxy snippets in the
same guide.

## How it works

```
 Watch (WatchShelf, Monkey C)
  |  on-watch login: SIDECAR URL + username + password
  |
  |-- login:    POST {sidecar}/login        -> ABS token (stored; password discarded)
  |-- browse:   GET  {sidecar}/{libraries|continue|list|authors|series|collections}
  |-- select:   POST {sidecar}/cover-ticket  -> temporary ticket for one cover
  |             GET  {sidecar}/cover?ticket  -> optional player art via phone
  |-- open:     GET  {sidecar}/files?item    -> files + saved progress (lean)
  |-- queue:    split from 10 min before the position into ~3-min chunks
  |-- sync:     GET  {sidecar}/transcode?item&file&start&end -> M4A chunk
  |-- play:     native media player -> Bluetooth
  |-- progress: POST {sidecar}/progress      -> sidecar PATCHes ABS
  v
 Sidecar (Node + ffmpeg)  ->  Audiobookshelf (internal)
```

- **The watch only ever talks to the sidecar.** ABS can stay on a private network.
- **Set up on your phone.** For Store installs, choose **Browse library →
  Use phone (faster)** on the watch. In the **Connect IQ Store** app, open
  **Device → My Music → WatchShelf → Settings**. Save the HTTPS sidecar URL
  and Audiobookshelf API key. The watch opens the library when both arrive.
- **Set up on the watch.** Choose **Browse library → Type on watch** and
  enter the sidecar URL, ABS username and password. This works for sideloads
  too. The watch keeps a token and discards the password.
- **Player covers.** Update the sidecar to enable covers. With a phone
  connected, choose a book to download or open a title in **Play downloaded**
  to fetch missing art. The image request uses a 60-second ticket for one
  prepared JPEG. Your API key or login token stays out of the image URL.
  The watch keeps up to three covers offline and discards them if it needs
  space for progress or downloads. Older sidecars still work without covers.
  A custom proxy header disables new cover requests because the
  [Garmin image API](https://developer.garmin.com/connect-iq/api-docs/Toybox/Communications.html#makeImageRequest-instance_function)
  cannot send it.
- **Chunks** are ~3-min, 96 kbps mono AAC by default in a real M4A container
  (~2 MB) — the container is what lets the native player show a position/time
  indicator. Set `TRANSCODE_AUDIO_BITRATE_KBPS` and
  `TRANSCODE_AUDIO_CHANNELS` in the sidecar's `.env` file for a higher bitrate or
  stereo output, and `TRANSCODE_AAC_CODER=fast` or
  `TRANSCODE_AUDIO_SAMPLE_RATE=22050` to encode faster on a slow host; see the
  [sidecar tuning guide](sidecar/README.md#tuning).
- **Music storage.** Garmin gives Connect IQ music apps a fixed storage budget,
  which can be much smaller than the watch's free space. Before downloading a
  book that won't fit, the watch shows the size needed and the space left;
  Confirm downloads what fits. A lower `TRANSCODE_AUDIO_BITRATE_KBPS` fits
  more hours.
- **Position from other devices** is fetched when you open a book under "Play
  downloaded", and on every sync. If another device got further, the watch does
  not overwrite it.
- **Playback speed** is selected per book (1.0x–2.0x); progress stays on the
  Audiobookshelf source timeline.
- **Download ahead** keeps only the next 1 to 10 hours of a book on the watch. Pick
  the hours when downloading it, or later in its menu; the whole book is the
  default. Each sync deletes the parts outside those hours, except the last 10
  minutes you heard, and downloads the missing ones. Playback stops at the last
  downloaded part if no sync comes first.
- **Sleep timer** is off by default. Set 5 minutes to 2 hours from a downloaded
  book's menu or the phone settings. It stops at the end of the current part,
  up to about 3 minutes after the chosen time. Starting or resuming playback
  restarts the countdown; changing the setting updates the active timer.
- **State** lives in `Application.Storage` as chunk *params* (not URLs) to stay small.
- **Playback** is restricted to the selected book. The native player still owns its
  part-local time bar, while the scrolling artist line shows `% of book`.

## Compatible watches

The manifest covers all **93 audio-content-provider device targets** in Garmin's
SDK device catalog checked on **6 October 2026**, including every fēnix 9, fēnix 9
Pro (43/47/51 mm), and fēnix 9 Pro Solar (47/51 mm) target. It also includes the
compatible fēnix E, Approach, D2, Forerunner, Venu, vívoactive, epix, Enduro,
Descent, MARQ, and legacy music editions. Some targets cover several watch models
(for example, tactix and quatix variants share fēnix/epix targets).

Compatibility requires Garmin's **Audio Content Provider** app support and
Connect IQ API 3.1.0 or later. Music-control-only watches and the fēnix 7 Pro
no-Wi-Fi variants do not qualify. Garmin publishes the supported audio devices in
its [Media API documentation](https://developer.garmin.com/connect-iq/api-docs/Toybox/Media.html).

Newly added watches become available in the Connect IQ Store only after the
updated `.iq` package is uploaded and accepted by Garmin. Package compilation
checks every target; it does not replace playback testing on physical watches.

## Build & run

CLI only, no editor — see [BUILD.md](BUILD.md).

```
make build            # -> bin/WatchShelf.prg for the Tactix 8 Solar (fenix8solar51mm)
```

Sideload `bin/WatchShelf.prg` to the watch's `GARMIN/APPS/` (the tactix 8 is MTP on
macOS — use OpenMTP or Android File Transfer; power-cycle the watch if a client can't
see it). WatchShelf appears under the watch's **Music / audio providers**. Open it →
**Browse library** → **Type on watch** (enter your **sidecar** URL, then your ABS
username and password) → choose a library → **Continue listening / All books / By author / By series / By collection**
→ pick a book → it downloads in chunks, from 10 minutes before your position.

## Removing finished books

**Downloaded → Remove finished books** (also in the phone settings) is **Off** by
default. When it is on, a sync deletes a downloaded audiobook from the watch once
Audiobookshelf confirms it is finished, whichever device you finished it on. Your
history and finished status in Audiobookshelf are not changed.

- Books that are already finished when you turn it on go at the next sync.
- To protect one book, open it under **Play downloaded** and turn on **Keep on watch**.
- A finished book you download again stays until you finish it again.
- Podcast episodes are not affected; each show has its own setting (below).

## Podcasts

Podcast libraries appear alongside audiobooks. Open a podcast library, choose
**Shows**, then a show to browse its **Episodes** or set **Automatic downloads**.
Episodes must already be downloaded in ABS; configure ABS feed downloads
separately.

Automatic downloads start **Off**. Enable up to **10 shows**, each keeping the
latest **1–5 unfinished episodes**, with newest-first or oldest-first order and
1.0x–2.0x download speed. Started episodes count as unfinished. Existing unfinished
automatic downloads stay when newer episodes arrive; only vacancies are filled.
Changing the show's speed applies to new additions.

Automatic work requires charging when Garmin initiates it. **Sync now** allows an
immediate check without charging. Successful checks have a six-hour cooldown;
failed attempts retry after an hour. Garmin controls when system sync runs, so
this is not a promise of an exact overnight start. Physical Venu 4 charging and
Wi-Fi behavior still need validation.

Manage subscriptions from **Downloaded → Podcast downloads**, even before any
episode has downloaded. **Remove finished downloads** is separately off by
default and removes only automatic episodes with confirmed server progress.
**Keep on watch** or a manual download protects an episode from this removal.
Turning a show off cancels its pending automatic jobs and keeps downloaded audio.
Deleting an automatic episode or clearing its job excludes it from rediscovery;
a show turns off if another exclusion would exceed 20, until explicitly
re-enabled. Changing the server or login/API-key credential also requires
re-enabling shows.

See [automatic podcast downloads](docs/podcast-auto-sync.md) for the exact
retention rules, bounded sidecar limits and remaining device checks. Older
sidecars continue manual downloads and show **Update sidecar** for automatic sync.

## Known limitations

- **Long books = many chunks** (a 25-hour book → ~500). Sync is slow but works; each
  chunk is a small independent download.
- Garmin's native elapsed/total bar is scoped to the current downloaded part. WatchShelf
  adds whole-book percentage to the player metadata but cannot replace that native bar.
- **Sideloaded installs have no phone settings** (a Connect IQ limitation), so
  their setup is typed on the watch. Entering a URL, username and password on
  the character wheel is roughly 359 button presses — which is why a Store
  install, where Connect IQ Store can supply the same values, is worth preferring.
