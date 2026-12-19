# Bundled King James Version corpus

LifeWizard includes a complete, offline copy of the 66-book Protestant King
James Version in `Sources/LifeWizard/Resources/KJV1769.json`. It is a read-only
application resource: task storage, conversation history, reminders, and any
other user data are never written into it.

## Edition and attribution

- **Edition:** King James Version, 1769 edition; the source metadata names it
  `KJV: King James Version (1769) with Strongs Numbers and Morphology and
  CatchWords`. LifeWizard consumes only the canonical book names, chapter and
  verse numbers, and verse text.
- **Digital source** — [Scrollmapper's exported JSON](https://github.com/scrollmapper/bible_databases/blob/59b18c5af5845728c275d5b7178ad0d024172b1f/formats/json/KJV.json). This revision reproduces the recorded download byte for byte. It need not be the revision originally used to download it.
- **Edition records** — [KJV-specific terms](https://github.com/scrollmapper/bible_databases/blob/59b18c5af5845728c275d5b7178ad0d024172b1f/sources/en/KJV/README.md), [source module](https://github.com/scrollmapper/bible_databases/blob/59b18c5af5845728c275d5b7178ad0d024172b1f/sources/en/KJV/KJV.zip) and [CrossWire's module configuration](https://gitlab.com/crosswire-bible-society/kjv/-/blob/master/kjv.conf). The archive contains the CrossWire KJV 3.1 configuration. Only the translation title, book names, chapter and verse numbers and verse text are bundled. Psalm superscriptions and inline wording remain part of the text. No separate concordance, morphology tables, OSIS markup, lexicon or footnote database is included.
- **Rights** — The historical KJV text is in the US public domain. UK reproduction of the Authorized Version is subject to special Crown rights under letters patent. Confirm territorial authorization before distributing the complete text. A digital edition can also have its own rights. Scrollmapper's [MIT license](https://github.com/scrollmapper/bible_databases/blob/59b18c5af5845728c275d5b7178ad0d024172b1f/LICENSE) covers the database packaging. The KJV-specific record and CrossWire module identify GPL without a version. CrossWire separately grants use of its text for any purpose. See the [retained attribution and grant](../Sources/LifeWizard/Resources/KJV1769-LICENSE.txt). Preserve these notices and review downstream terms before redistribution.

The bundled file is compacted JSON generated from that source without changing
the decoded text, book names, chapter numbers, or verse numbers. LifeWizard
does not contact the source or any Bible service at runtime.

## Integrity checks

The source file downloaded for this build had SHA-256:

`f0b09dc49dfb97bb84f03aae1fbf026485048c3cab31a7a41017e2d86ac1d11c`

The compact bundled resource has SHA-256:

`f3f49be9ef15bb35b8165083296102751f07b8d44633ec704863af42b15dcbba`

`KJVScriptureService` rejects a corpus unless it contains exactly 66 books,
1,189 chapters, 31,102 unique nonempty verses, and no duplicate reference.
Portable regressions enumerate the canonical 66 book names and verify
representative KJV passages at Genesis 1:1, Psalms 23:1, John 3:16, and
Revelation of John 22:21.

## Daily rotation

The selection pool is all 31,102 canonical references in bundled
book/chapter/verse order. A local Gregorian calendar date is mapped to its day
offset from 2000-01-01 modulo 31,102. This mapping is deterministic and needs
no saved random seed:

- repeated lookups for the same local date return the same verse;
- adjacent dates are distinct;
- no verse repeats in a rolling 365-day period;
- the exact repeat cycle is 31,102 local calendar days (about 85 years).

The time zone only determines which local civil date is being asked for. A
given YYYY-MM-DD maps to the same reference in every time zone. This is why a
timezone change can legitimately change *today’s* verse when it changes the
local date.

## Notification horizon

When both Morning review and Include daily KJV scripture are enabled,
LifeWizard replaces the old repeating morning review with seven dated local
notification requests. Each has that request date’s resolved KJV verse and
reference. Application launch, foreground activation, clock changes,
timezone changes, and review-setting saves run the existing reconciliation to
replace obsolete requests and replenish the horizon. The seven-request bound
reserves the remaining iOS pending-notification capacity for task reminders
and the optional evening review.

iOS does not guarantee that an app will execute in the background after the
horizon expires. If LifeWizard is not opened or activated in time, later days
will have no morning scripture notification; it will never reuse a stale verse
as a substitute. Today’s verse remains available in More → Today’s KJV
Scripture without sending an additional notification.
