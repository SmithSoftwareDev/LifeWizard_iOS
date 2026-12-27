# Protection Lab 2

An isolated, synthetic iOS experiment. No production target, user data, network service, app groups, background modes or bundled credentials. The CI job builds only this standalone project. This is an unsigned diagnostic and grants no installation or release permission.

Run `bash checks.sh` on Linux or macOS with Swift 6 and Python 3. The portable contract fixture uses a rejected schema. Run `bash unsigned-build.sh --device-only` on Xcode 26.2 for the isolated build. The archive is just the device product without a Payload directory. No signing, installation or provisioning is performed.

Each new trial uses a separate backup-excluded directory. An operator explicitly starts one measurement in the foreground. UIKit may grant less time than requested. A continuous 45-second upper bound includes sleep. Only a real background sample with the availability flag false across every fresh open and read can qualify. The task ends on first attempted batch, expiry, budget exhaustion, cancellation, or return. A timer cannot wake a suspended app.

The active, unlocked follow-up checks every file again. Share exports a typed JSON record without filenames from the device, serial numbers, raw file identifiers, app identifiers, content, process IDs or absolute timestamps. Keep actual reports private. Local review uses `python3 review.py REPORT.json`. A structural result alone cannot authenticate device origin or prove first-unlock or production storage behavior. Never check physical reports into source control.

The two Class A files must deny fresh opens. The two Class C and three unprotected controls must read exactly. Metadata, unchanged file identities and all seven exact post-unlock reads are required. Reopening never resumes a terminated trial. A missing sample or a timer gap cannot establish an access result. Diagnostics classify gaps as possible suspension only.

Distributed under the project AGPL-3.0 license.
