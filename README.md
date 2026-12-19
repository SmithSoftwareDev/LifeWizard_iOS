# LifeWizard for iOS

LifeWizard is an offline-first SwiftUI task manager. The main conversation uses deterministic task services for capture, approvals, reminders and recurring tasks. Each task conversation has its own history and draft. Task facts come from the local ledger. Generated replies have read-only authority.

## Development

Use Swift 6.4.1 on Ubuntu 24.04 with Python 3.9 or newer and Git. The first build needs access to the public Swift packages pinned in Package.resolved.

```bash
scratch=$(mktemp -d)
bash ci/portable.sh "$scratch"
```

The Linux target builds Foundation services. The test driver wraps synchronous XCTest discovery on the main actor and checks all baseline method names and the final summary. The seeded runner then varies task order, draft reopening, scope, provider availability and punctuation. To replay a failure, set `LW_SEED` to the reported integer before running the command.

## Application identity

The development namespace is `org.smithsoftware.lifewizard`. Apple CI uses `org.smithsoftware.lifewizard.iloader-test` for its disposable test app and a separate UI test target. These are distinct installations. Do not use CI artifacts to update a populated installation or remove an existing app to resolve a signing conflict. Never add personal signing profiles, production data or local identity overrides to this tree.

## Apple validation

The Apple workflow uses standard macOS runners with Xcode 26.2, Metal and the iOS 26.2 Simulator. Start it from Actions on the revision to validate. It runs the portable gate, native SwiftData tests, Simulator integration tests and UI automation. Test cases use synthetic data. A separate optional protection observation checks Simulator metadata and requires its strict assertions to pass. Lock-state behavior requires physical evidence.

Unsigned export is opt-in on main. It builds the test identifier in a disposable source copy. If requested, the protection observation must also pass before export. Review the source commit, checksum and accompanying notices in the artifact before use. Developer signing, live accounts and physical hardware are outside these jobs. Raw Xcode build and test logs remain on the temporary runner. Public workflow logs and downloadable artifacts should contain only public data. Keep device profiles, signing credentials, personal evidence and user records on trusted local hardware.

## Storage and providers

Local SwiftData storage uses CloudKit disabled. Local conversations and Apple Intelligence each require explicit activation. The lightweight Qwen 0.5B option supports existing installations. The 1.5B conversion requires additional verification before activation. Model downloads require user action and verified assets. Model weights are excluded from this repository. Use a fresh disposable container for older versions. Writing an older format over newer populated data can lose provenance.

For the complete Scripture corpus and its attribution see [KJV resources](docs/kjv-bible-corpus.md). See [distribution notices](THIRD-PARTY.md) for public distribution requirements.

## License

LifeWizard is distributed under the [GNU Affero General Public License, version 3](LICENSE). Resource and dependency notices accompany this source.
