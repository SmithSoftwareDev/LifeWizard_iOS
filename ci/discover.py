"""Relink the native Linux build using a MainActor-aware XCTest discovery shim."""
from pathlib import Path
import re
import subprocess
import sys

build = Path(sys.argv[1]).resolve()
swiftc = Path(sys.argv[2]).absolute()
scratch = Path(sys.argv[3]).resolve()
scratch.mkdir(exist_ok=True, parents=True)
original = build / 'LifeWizardPackageDiscoveredTests.derived/LifeWizardTests.swift'
generated, count = re.subn(
    r'^(        \("test\w+", )(test\w+)(\),?)$',
    r'\1mainThreadTest(\2)\3',
    original.read_text(), flags=re.M,
)
shim = '''
// XCTest invokes synchronous test functions on the main thread. Keep isolation
// on the referenced method, and enter it explicitly inside the wrapper.
private func mainThreadTest<T: XCTestCase>(
    _ method: @escaping @MainActor (T) -> @MainActor () throws -> Void
) -> (T) -> () throws -> Void {
    { instance in
        { try MainActor.assumeIsolated { try method(instance)() } }
    }
}
'''
source = scratch / 'Discovery.swift'
source.write_text(generated + '\n' + shim)
object_file = scratch / 'Discovery.o'
subprocess.run([str(swiftc), '-swift-version', '5', '-I', str(build / 'Modules'),
                '-module-name', 'LifeWizardPackageDiscoveredTests', '-parse-as-library',
                '-c', str(source), '-o', str(object_file)], check=True)
link_list = build / 'LifeWizardPackageTests.product/Objects.LinkFileList'
objects = link_list.read_text().splitlines()
matches = [p for p in objects if p.endswith('/LifeWizardPackageDiscoveredTests.build/LifeWizardTests.swift.o')]
if len(matches) != 1 or count == 0:
    sys.exit("Unexpected Linux XCTest discovery format")
objects[objects.index(matches[0])] = str(object_file)
link = scratch / 'Objects.LinkFileList'
link.write_text('\n'.join(objects) + '\n')
binary = scratch / 'audit.xctest'
subprocess.run([str(swiftc), '@' + str(link), '-o', str(binary)], check=True)
print(f'Wrapped {count} synchronous XCTest discovery entries. Test implementations and assertions unchanged.', flush=True)
sys.exit(subprocess.run([str(binary), *sys.argv[4:]], cwd=build).returncode)
