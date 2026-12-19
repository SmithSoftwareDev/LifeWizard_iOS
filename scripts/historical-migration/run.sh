#!/usr/bin/env bash
# Runs an authentic historical SwiftData upgrade test. The M8 writer and M9
# readers are separate `swift test` subprocesses built from separate source
# snapshots. It is intentionally not part of the ordinary package test suite.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage:
  scripts/historical-migration/run.sh \
    --historical-sha <M8 commit> \
    --target-sha <target commit> [--scenario m9|recurrence] \
    [--target-source <checkout containing target commit>] \
    [--work-root <empty-or-new directory>] [--keep]

The current checkout must contain both commits, or --target-source must be an
independent checkout at --target-sha. The script writes only below work-root
and injects XCTest fixtures only into disposable source snapshots.
USAGE
}

historical_sha=""
target_sha=""
target_source=""
work_root=""
keep_work_root=false
scenario=m9

while [[ $# -gt 0 ]]; do
  case "$1" in
    --historical-sha) historical_sha="${2:?missing historical SHA}"; shift 2 ;;
    --target-sha) target_sha="${2:?missing target SHA}"; shift 2 ;;
    --target-source) target_source="${2:?missing target source}"; shift 2 ;;
    --work-root) work_root="${2:?missing work root}"; shift 2 ;;
    --keep) keep_work_root=true; shift ;;
    --scenario) scenario="${2:?missing scenario}"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 64 ;;
  esac
done

[[ -n "$historical_sha" && -n "$target_sha" ]] || { usage >&2; exit 64; }
[[ "$historical_sha" =~ ^[0-9a-f]{40}$ && "$target_sha" =~ ^[0-9a-f]{40}$ ]] || { echo 'Exact full commit SHAs are required' >&2; exit 64; }
case "$scenario" in
  m9)
    reader_fixture=M9ReaderTests.swift
    first_test=HistoricalM9ReaderTests/testReadM8FixtureAndPersistOrganization
    reopen_test=HistoricalM9ReaderTests/testReopenMigratedStoreAfterOrganizationEdit
    # Exercise legacy TaskDraft blobs and recurrence provenance together with
    # organization on the corrected M9 candidate, not the obsolete M9 branch tip.
    recurrence_fixture=1
    ;;
  recurrence)
    reader_fixture=RecurrenceMigrationReaderTests.swift
    first_test=RecurrenceMigrationReaderTests/testReadM8AndApproveLegacyAdvancement
    reopen_test=RecurrenceMigrationReaderTests/testReopenConsumedSourcesAndAdvanceIndependentSuccessor
    recurrence_fixture=1
    ;;
  *) echo "Unsupported scenario: $scenario" >&2; exit 64 ;;
esac

repository_root="$(git rev-parse --show-toplevel)"
fixtures_dir="$repository_root/scripts/historical-migration/fixtures"
for required in FixtureManifest.swift M8WriterTests.swift "$reader_fixture"; do
  [[ -f "$fixtures_dir/$required" ]] || { echo "Missing fixture template: $required" >&2; exit 65; }
done

git -C "$repository_root" cat-file -e "${historical_sha}^{commit}" || {
  echo "Historical commit is unavailable: $historical_sha" >&2
  exit 66
}
[[ "$(git -C "$repository_root" rev-parse "$historical_sha^{commit}")" == "$historical_sha" ]]

if [[ -n "$target_source" ]]; then
  [[ -d "$target_source/.git" ]] || { echo "Target source is not a Git checkout: $target_source" >&2; exit 66; }
  actual_target_sha="$(git -C "$target_source" rev-parse HEAD)"
  [[ "$actual_target_sha" == "$target_sha" ]] || {
    echo "Target source SHA mismatch: expected $target_sha, found $actual_target_sha" >&2
    exit 66
  }
  git -C "$target_source" cat-file -e "${target_sha}^{commit}"
else
  git -C "$repository_root" cat-file -e "${target_sha}^{commit}" || {
    echo "Target commit is unavailable: $target_sha" >&2
    exit 66
  }
  target_source="$repository_root"
fi
[[ "$(git -C "$target_source" rev-parse "$target_sha^{commit}")" == "$target_sha" ]]

if [[ -z "$work_root" ]]; then
  work_root="$(mktemp -d "${RUNNER_TEMP:-/tmp}/lifewizard-historical-migration.XXXXXX")"
else
  mkdir -p "$work_root"
  [[ -z "$(find "$work_root" -mindepth 1 -maxdepth 1 -print -quit)" ]] || {
    echo "Work root must be empty: $work_root" >&2
    exit 66
  }
fi

cleanup() {
  if [[ "$keep_work_root" == false ]]; then
    rm -rf "$work_root"
  else
    echo "Historical migration evidence retained at: $work_root"
  fi
}
trap cleanup EXIT

writer_source="$work_root/m8-writer-source"
target_reader_source="$work_root/m9-reader-source"
writer_store_dir="$work_root/m8-writer-store"
golden_store_dir="$work_root/m8-golden-store"
reader_store_dir="$work_root/m9-reader-store"
manifest_url="$work_root/fixture-output/manifest.json"
metadata_dir="$work_root/metadata"
mkdir -p "$writer_source" "$target_reader_source" "$writer_store_dir" "$golden_store_dir" "$reader_store_dir" "$metadata_dir"

git -C "$repository_root" archive "$historical_sha" | tar -x -C "$writer_source"
git -C "$target_source" archive "$target_sha" | tar -x -C "$target_reader_source"

for source in "$writer_source" "$target_reader_source"; do
  [[ -f "$source/Package.swift" && -d "$source/Tests/LifeWizardTests" ]] || {
    echo "Archived source does not contain the expected SwiftPM test target: $source" >&2
    exit 67
  }
  cp "$fixtures_dir/FixtureManifest.swift" "$source/Tests/LifeWizardTests/FixtureManifest.swift"
done
cp "$fixtures_dir/M8WriterTests.swift" "$writer_source/Tests/LifeWizardTests/HistoricalM8WriterTests.swift"
cp "$fixtures_dir/$reader_fixture" "$target_reader_source/Tests/LifeWizardTests/$reader_fixture"

fixture_hash="$(cat "$fixtures_dir/FixtureManifest.swift" "$fixtures_dir/M8WriterTests.swift" "$fixtures_dir/$reader_fixture" | shasum -a 256 | awk '{print $1}')"
{
  printf 'scenario=%s\n' "$scenario"
  printf 'historical_sha=%s\n' "$historical_sha"
  printf 'target_sha=%s\n' "$target_sha"
  printf 'fixture_sha256=%s\n' "$fixture_hash"
  printf 'writer_source=%s\n' "$writer_source"
  printf 'target_reader_source=%s\n' "$target_reader_source"
  printf 'store_filename=LifeWizard.sqlite\n'
  printf 'first_reader_test=%s\nreopen_reader_test=%s\n' "$first_test" "$reopen_test"
} > "$metadata_dir/metadata.env"
{
  sw_vers || true
  xcodebuild -version || true
  swift --version || true
} > "$metadata_dir/toolchain.txt"

run_selected_test() {
  local source="$1"
  local scratch="$2"
  local filter="$3"
  local log="$4"
  local class_name="${filter%%/*}"
  local test_name="${filter##*/}"
  shift 4
  (
    cd "$source"
    # Do not export GitHub authentication or runner service credentials to
    # fixture programs. Their archived source trees have no .git directory.
    env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" \
      DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}" \
      "$@" swift test --scratch-path "$scratch" --filter "$filter"
  ) 2>&1 | tee "$log"
  grep -Eq 'Executed [1-9][0-9]* test' "$log" || {
    echo "The selected XCTest did not report a nonzero executed-test count: $filter" >&2
    exit 68
  }
  grep -Fq "$class_name" "$log" && grep -Fq "$test_name" "$log" || {
    echo "The requested XCTest was not present in output: $filter" >&2
    exit 68
  }
}

store_url="$writer_store_dir/LifeWizard.sqlite"
common_environment=(
  "LIFEWIZARD_FIXTURE_STORE_URL=$store_url"
  "LIFEWIZARD_FIXTURE_MANIFEST_URL=$manifest_url"
  "LIFEWIZARD_FIXTURE_SOURCE_SHA=$historical_sha"
  "LIFEWIZARD_RECURRENCE_FIXTURE=$recurrence_fixture"
  "TZ=UTC"
)
run_selected_test \
  "$writer_source" \
  "$work_root/m8-writer-build" \
  "HistoricalM8WriterTests/testWriteM8Fixture" \
  "$metadata_dir/m8-writer.log" \
  "${common_environment[@]}"

[[ -f "$store_url" ]] || { echo "Writer did not create the expected on-disk store: $store_url" >&2; exit 69; }
[[ -s "$manifest_url" ]] || { echo "Writer did not create the expected fixture manifest" >&2; exit 69; }

# The writer subprocess has exited. Preserve the entire closed store directory
# (including WAL/SHM companions when present) before each destination scenario.
cp -a "$writer_store_dir/." "$golden_store_dir/"
[[ -f "$golden_store_dir/LifeWizard.sqlite" ]] || { echo "Closed golden store copy is missing" >&2; exit 69; }
cp -a "$golden_store_dir/." "$reader_store_dir/"
store_url="$reader_store_dir/LifeWizard.sqlite"
common_environment=(
  "LIFEWIZARD_FIXTURE_STORE_URL=$store_url"
  "LIFEWIZARD_FIXTURE_MANIFEST_URL=$manifest_url"
  "LIFEWIZARD_FIXTURE_SOURCE_SHA=$historical_sha"
  "TZ=UTC"
)
run_selected_test \
  "$target_reader_source" \
  "$work_root/m9-reader-first-build" \
  "$first_test" \
  "$metadata_dir/m9-reader-first.log" \
  "${common_environment[@]}"
run_selected_test \
  "$target_reader_source" \
  "$work_root/m9-reader-reopen-build" \
  "$reopen_test" \
  "$metadata_dir/m9-reader-reopen.log" \
  "${common_environment[@]}"

{
  printf 'writer_executed_tests=%s\n' "$(grep -Eo 'Executed [1-9][0-9]* test' "$metadata_dir/m8-writer.log" | tail -1)"
  printf 'reader_first_executed_tests=%s\n' "$(grep -Eo 'Executed [1-9][0-9]* test' "$metadata_dir/m9-reader-first.log" | tail -1)"
  printf 'reader_reopen_executed_tests=%s\n' "$(grep -Eo 'Executed [1-9][0-9]* test' "$metadata_dir/m9-reader-reopen.log" | tail -1)"
  printf 'result=passed\n'
} > "$metadata_dir/result.env"

echo "Historical SwiftData migration gate passed."
echo "M8 writer: $historical_sha"
echo "Destination reader ($scenario): $target_sha"
echo "Metadata: $metadata_dir"
