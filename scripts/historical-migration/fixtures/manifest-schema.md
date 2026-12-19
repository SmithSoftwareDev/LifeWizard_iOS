# Synthetic fixture manifest

`FixtureManifest.swift` serializes `HistoricalMigrationManifest` as JSON in a
directory outside both temporary SwiftPM source trees. It contains only fixed
synthetic values and is an assertion contract, not a database backup.

The writer records:

- each task’s stable identifier, timestamps, status, metadata, graph links,
  recurrence occurrence/series fields, and suitability fields;
- local reminder identifiers, intent/schedule description, scheduling state,
  fingerprints, and review settings;
- pending and `.executing` proposal identifiers;
- active-clarification identifier, stable candidate ordering, and focused task;
- the single historical task selected for the M9 Inbox-to-Now mutation.

The M9 reader verifies every record before mutating the selected task. It then
reopens the same upgraded store in a new process and verifies the organization
write while checking all unrelated persisted fields against this manifest. The
manifest never includes database bytes, credentials, notification requests, or
personal task/conversation data.
