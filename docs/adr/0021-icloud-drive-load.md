# ADR-0021: Archives in iCloud Drive — one folder level for blobs (format 2)

- Status: accepted (merged 2026-12-24, first shipped in 0.4.0)
- Deciders: TJ

## Context

Archives may lie in a folder that iCloud Drive syncs (`~/Documents` with "Desktop & Documents").
A fetch of about 7000 mails kept `fileproviderd` and `bird` busy until everything was uploaded.
The sync itself is wanted; its load is not.

Measured on an M4 Pro, macOS 27.3: CPU seconds of `fileproviderd` + `bird` + `cloudd` from the
first write until they were idle again, 400 synthetic mails of 6 KB, two runs each in opposite order.

| What is written | run 1 | run 2 |
|---|---|---|
| `blobs/aa/bb/`, staged in the archive's `tmp/` | 83.1 | 85.3 |
| the same, staged outside the synced folder | 79.7 | 82.0 |
| the same mails in 16 folders, staged in `tmp/` | 46.1 | 47.4 |
| no mails, only an index with `-wal`: 20 commits of 0.4 MB | 3.3 | 3.6 |
| the same with an index of 60 MB (one run, including its creation) | 5.3 | – |

- **Folders are the avoidable cost.** 65,536 possible leaf folders mean nearly one new folder per
  mail (a real archive: 9,517 mails, 9,114 folders). iCloud Drive syncs each as an item of its own.
- **Staging in `tmp/` is not a second upload.** iCloud Drive leaves a folder of that name out by
  itself (`ubiquitousItemIsExcludedFromSync` is true for it). Moving it saves about 4 %.
- **The index is uploaded, with `-wal` and `-shm`,** but costs little CPU. We did not measure
  its network traffic, nor larger indexes.
- **The index can break with two Macs.** The three files travel separately. A main file from one
  moment with a `-wal` from a later one failed `PRAGMA integrity_check` in 5 of 5 simulated
  cases. The lock (`flock`) only holds on one Mac. We did not test this with two real Macs.

## Decision

1. **New archives have format 2: `<root>/blobs/<aa>/<sha256>.eml`,** at most 256 folders. 300,000
   mails are about 1,200 files per folder. This replaces the path in ADR-0001 (1); write, fsync,
   re-hash and rename stay as they were.
2. **Existing archives keep format 1 and its two levels,** for old and new mails. The marker in
   `archive.json` decides, so every mail has exactly one possible path. A marker that contradicts
   the folders (a sync conflict) is refused on opening. Nothing is converted:
   moving every blob would make iCloud Drive process the whole archive again.
3. **`tmp/` and the index stay where they are.** The measurements do not support moving them.

## Consequences

- Measured with the archive writer itself before and after the change, 400 mails, same method:

  | 400 mails into | before | after | |
  |---|---|---|---|
  | a new archive | 86.4 / 94.9 | 63.0 / 64.8 | −30 % |
  | an archive of about 2,000 mails | 86.9 / 80.9 | 54.8 / 55.9 | −34 % |

  In the second row "before" was an archive with 2,000 mails, which still gets nearly one new
  folder per mail. "After" was simulated: an empty archive with all 256 folders, which one of that
  size has. We did not repeat the 7000-mail fetch.
- What remains is iCloud Drive's cost per file. Only packing several mails into one file would
  lower it, and that gives up "any mail tool can read the blobs" (ADR-0001).
- An existing archive gains nothing. To get the new layout, fetch or import into a new archive.
- MailKeeper 0.3.2 and older refuse a format-2 archive ("newer than this version supports")
  instead of missing its mails. App, `mkctl`, `mailkeeperd` and `mailkeeper-mcp` that share an
  archive must all be new enough before a new archive is created.
- One archive must not be used on two Macs at once. The handbook says so.

## Alternatives

- **The index outside the synced folder:** protects it from the two-Mac damage, but saves hardly
  any load. A second or new Mac would have to rebuild it, and what is not in the journal (model
  categories, vectors, PDF text) would be computed again. Worth its own decision if archives are
  to be used on several Macs.
- **Both layouts in one archive** (new mails flat, old ones nested): helps existing archives, but
  an older version would not find the new mails, and every lookup would have two answers.
