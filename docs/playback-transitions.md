# Investigating short pauses between parts

A reviewer heard a short pause between roughly two-minute parts on a fēnix 9 Pro but heard none on a Descent Mk3i. No hardware recording, firmware versions or playback speed were supplied. A full part contains 180 seconds of source audio and plays for two minutes at 1.5×. Source file boundaries can also produce shorter parts.

## Watch callbacks

A 1,200-part book exposed two scans. On COMPLETE the app looked up the finished track from the beginning of the playlist. On START it repeated that search to find the cover for the same book. In b49 the progress lookup checks the current and adjacent entries first and falls back to a full search for out-of-order events. The cover comes from the single selected book. Local progress still saves at completion, and live sync still runs asynchronously.

These are **total milliseconds for 30 COMPLETE and START pairs**, measured with `System.getTimer()` on SDK 9.2.0 in a temporary simulator harness. Each run positioned the iterator at the indicated zero-based index and sent COMPLETE with the end sentinel for that part and START for the following part. The test used a single source file, synthetic cached IDs, one saved position, no cover and no network configuration. A warm-up START preceded timing. The results include local progress writes and exclude native track loading, decoding, Bluetooth and live server requests.

| Simulator | Index | Before | b49 |
| --- | ---: | ---: | ---: |
| fēnix 9 Pro 47 mm | 1 | 11 | 11 |
| fēnix 9 Pro 47 mm | 399 | 57 | 10 |
| fēnix 9 Pro 47 mm | 1,198 | 150 | 10 |
| Descent Mk3 51 mm | 1 | 10 | 11 |
| Descent Mk3 51 mm | 399 | 56 | 10 |
| Descent Mk3 51 mm | 1,198 | 150 | 9 |

The change removed the growth in callback time in this test. It does not explain a difference between physical watches or guarantee uninterrupted playback.

## Audio files

I sent adjacent source intervals 15–195 and 195–375 seconds to the sidecar’s `/transcode` route using `fmt=m4a3`, mono AAC at 96 kbps, the default coder and FFmpeg 8.1. A local mock served a continuous 44.1 kHz AAC signal with three frequency-modulated tones. For each pair I counted consecutive samples below −40 dBFS at the end of one part and the start of the next.

At all 15 combinations of sample rate and speed, honoring the MP4 start offset and limiting the decoded samples to the declared duration left **at most 0.27 ms** below that threshold. The table shows the other extreme in milliseconds, decoding full AAC frames with the edit list ignored. It illustrates how much [AAC priming and padding](https://developer.apple.com/documentation/quicktime-file-format/background_aac_encoding) could be exposed by a player. These values vary with the source.

| Output rate | 1× | 1.25× | 1.5× | 1.75× | 2× |
| --- | ---: | ---: | ---: | ---: | ---: |
| 22,050 Hz | 47.62 | 53.20 | 91.84 | 54.69 | 48.25 |
| 44,100 Hz | 24.38 | 29.98 | 45.40 | 31.47 | 25.03 |
| 48,000 Hz | 32.06 | 39.27 | 40.88 | 34.50 | 27.94 |

At 1.5× and 44.1 kHz the two edges contributed about 22.1 and 23.3 ms when untrimmed. Honoring the timing reduced the total to 0.23 ms. No single rate won across speeds. A fixed trim could cut narration. The tests measure quiet samples only and do not rule out a click or time-stretch discontinuity. b49 leaves the audio settings and chunk boundaries unchanged.

## Physical-watch comparison

1. Record both watch firmware versions, the WatchShelf build, sidecar settings and headphone model. Keep headphones, phone connection and activity state consistent.
2. Download the same continuous test book on both watches. Play from the beginning. Listen near 0:15 and 3:15 at 1×, or 0:10 and 2:10 at 1.5×. The first join follows the short starter part. Check whether the pause coincides with the player’s timer resetting.
3. Compare a continuous local encode and the same sidecar parts played in order as local music outside WatchShelf. If both split versions pause and the continuous version plays cleanly, the problem can occur without WatchShelf’s callbacks. Check native track transitions and AAC handling next.
4. If only WatchShelf pauses, repeat with the phone disconnected and compare an early join with a late one. Capture the actual files using [the sidecar capture option](../sidecar/README.md#tuning) and compare the waveform with recorded output. Capture includes private media and progress, so keep it local and disable it after testing.
