# Debug symbols

One `<tag>-<device>.debug.xml` per build (`Versions.tag` in
[`source/Constants.mc`](../source/Constants.mc)). These turn a crash log off a
user's watch into file-and-line stack frames.

## Why the device is in the name

**Program counters are per-device.** The same source built for `vivoactive4`
and for `fr965` puts `deleteBook` at `268447414` and `268444875` respectively.
Decoding a log against another device's symbols yields confident, *wrong*
`file:line` — worse than no answer at all. Each `.debug.xml` records the
`partNumber` it was built for, and `tools/decode-crash.py` refuses to decode a
log from a different one.

`make build` writes the current tag+device file here automatically. **Commit it
along with the build.**

## Decoding a crash log

Ask the reporter for the build tag shown in the app and for
`GARMIN/APPS/LOGS/CIQ_LOG.YML` copied off the watch over USB. The log's
`Part-Number:` names their device.

```bash
tools/decode-crash.py CIQ_LOG.YML debug-symbols/b35-fenix8solar51mm.debug.xml
```

```
Error: 'Media Error Occurred'
Part-Number: 006-B3225-00

3 frame(s), decoded against b35-vivoactive4.debug.xml [006-B3225-00 (vivoactive4)]:

  #0  0x100000b4  <init>() at source/ContentIterator.mc:20
  #1  0x100038cb  next() at source/ContentIterator.mc:104
```

If you don't have that tag+device combination, build it — see below — rather
than reaching for the nearest file.

By hand it's the same lookup: take a `pc:` from the log, convert **hex** to
**decimal** (the log is hex, `debug.xml` is decimal — the step that catches
everyone out), find the `<entry>` in `<pcToLineNum>` with the nearest `pc`, and
read its `filename` / `lineNum` / `symbol`. A pc can land mid-instruction or on
a return address, so the nearest entry at or below is the usual answer and the
next one up is the alternative.

For store builds there is also Garmin's
[Error Reporting Application](https://developer.garmin.com/connect-iq/core-topics/exception-reporting-tool/),
which symbolicates automatically from the `debug.xml` inside the uploaded `.iq`.

## Store builds need the package's own symbols

`make package` is a **release** build (`-r`); `make build` is a debug build.
Their program counters differ, so a `<tag>-<device>.debug.xml` written by
`make build` decodes a log from a **Store** install to plausible but wrong
frames. Measured on issue #114: a b47 log off a fenix 7 decoded against
`b47-fenix7.debug.xml` gave a stack that was not a possible call chain;
against a release build of the same source it gave the exact chain
(`Chunks.at` from `BookStore.appendPlaylist` from
`ContentIterator.buildPlaylist`).

A log with a `Store-Version:` line came from a Store install. Decode it
against `<tag>-<device>.store.debug.xml`. Those files are copied out of the
package itself, which carries one `debug.xml` per part number and is a 7-zip
archive:

```bash
mkdir /tmp/iq && tar -xf bin/WatchShelf.iq -C /tmp/iq
cp /tmp/iq/006-B3906-00/debug.xml debug-symbols/b48-fenix7.store.debug.xml
```

The same file comes out of `monkeyc -d <device> -r ...` at the release's
source, which is how to get Store symbols for a tag whose `.iq` is gone.
**Keep each release's `.iq`**: it holds exact symbols for every device, and
only a few are committed here.

## Regenerating symbols for a tag

Symbols are reproducible from source, so any missing tag+device can be rebuilt
**as long as you can check out that tag's source**:

```bash
make build DEVICE=vivoactive4      # writes debug-symbols/<tag>-vivoactive4.debug.xml
```

`b35` and `b37` are **tagged**, so symbols for any device can be regenerated from
either on demand. Note that b35 predates the `symbols` make target, so there the
copy is manual:

```bash
git checkout b35
make build DEVICE=<id>
cp bin/WatchShelf.prg.debug.xml debug-symbols/b35-<id>.debug.xml
```

From b36 onwards `make build` writes the file itself. **Keep tagging each build
you ship** — an untagged build cannot be rebuilt later for a device nobody
happened to build for at the time, which is exactly why b29–b34 are gone.

## Coverage

| Tag | Devices |
|---|---|
| b24–b28 | `fenix8solar51mm` only (part number `006-B4533-00`) — the old files predate per-device naming |
| b35 | `fenix8solar51mm`, `fenix7`, `fr965` — the build most reports come from, so extra devices are kept here |
| b29–b34 | **none**, and not reproducible: archiving had lapsed and these commits aren't tagged |
| b36 | `fenix8solar51mm` — never shipped |
| b37 | `fenix8solar51mm`, `vivoactive4`, `fr965`, `fenix7` |
| b38 | `fenix8solar51mm`, `vivoactive4`, `fr965`, `fenix7` |
| b39 | `fenix8solar51mm`, `vivoactive4`, `fr965`, `fenix7` — the current store build |
| b48 | `fenix7`, `fenix847mm`; Store symbols (`.store.debug.xml`) for `fenix7`, `fenix847mm`, `fr255sm` |
| b49 | `fenix7`, `fenix847mm`; Store symbols for `fenix7`, `fenix847mm`, `fr255sm`, `fenix9pro47mm`, `descentmk351mm` |
| b50 | `fenix7`, `fenix847mm`; Store symbols for `fenix7`, `fenix847mm`, `fr255sm`, `fenix9pro47mm`, `descentmk351mm` |
| b51 | `fenix7`, `fenix847mm`; Store symbols for `fenix7`, `fenix847mm`, `fr255sm`, `fenix9pro47mm`, `descentmk351mm` |
| b52 | `fenix7`, `fenix847mm`; Store symbols for `fenix7`, `fenix847mm`, `fr255sm`, `fenix9pro47mm`, `descentmk351mm` |
