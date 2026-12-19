# Resources and dependency notices

The application license is in [LICENSE](LICENSE). Retain its terms and the corresponding source for any distribution.

- The 1769 King James Version corpus is bundled for offline use. Keep the [Scrollmapper MIT notice and CrossWire KJV 3.1 grant](Sources/LifeWizard/Resources/KJV1769-LICENSE.txt) and [source attribution](docs/kjv-bible-corpus.md). Both KJV source records identify GPL without a version. A [GNU GPL version 3 copy](notices/GPL-3.0.txt) accompanies the notices for reference. The upstream records do not specify version 3 exclusively. See the edition notes and check territorial rights, including UK Crown rights, before redistribution.
- AppIcon.png contains the LifeWizard artwork. Confirm the scope of the artwork license before redistribution.
- [Package.resolved](Package.resolved) records the exact source revisions of all seven Swift dependencies. The [notices](notices/) directory contains the license texts for MLX Swift, MLX Swift LM, Swift Collections, Swift Jinja, Swift Numerics, Swift Syntax and Swift Transformers. Additional notices cover MLX, MLX C, fmt, metal-cpp and the third-party components listed in MLX Swift's acknowledgments. Keep these notices with binary distributions.
- Optional model weights are obtained independently. Review the selected model publisher's terms before redistributing any model. The public source and CI export exclude model weights.

The historical migration fixture sources are included under scripts/historical-migration. Running the authentic migration experiment requires the corresponding historical writer checkout. Use the fixture harness only in an isolated environment with access to that revision. Current-schema reopen tests run directly from this tree.
