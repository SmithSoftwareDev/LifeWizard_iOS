"""Add a Simulator-only UI testing target to the disposable xtool wrapper."""
from pathlib import Path
import json
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET

project = Path(sys.argv[1])
pbx = project / "project.pbxproj"
data = json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", str(pbx)]))
objects = data["objects"]
root = objects[data["rootObject"]]
app, = [key for key in root["targets"]
        if objects[key].get("productType") == "com.apple.product-type.application"]
if objects[app]["name"] != "LifeWizard-App":
    raise SystemExit("Unexpected wrapper application")
target = "LifeWizardUITests"
ids = [f"A781DEADBEEF00000000{i:04X}" for i in range(9)]
ui, product, source, build, sources, dependency, configs, debug, release = ids
if any(i in objects for i in ids):
    raise SystemExit("UI target object collision")
source_name = "ConversationUITests.swift"
shutil.copyfile(Path(__file__).with_name(source_name), project.parent / source_name)
objects[source] = dict(isa="PBXFileReference", lastKnownFileType="sourcecode.swift",
                       path=source_name, sourceTree="SOURCE_ROOT")
objects[product] = dict(isa="PBXFileReference", explicitFileType="wrapper.cfbundle",
                        path=target + ".xctest", sourceTree="BUILT_PRODUCTS_DIR")
objects[root["mainGroup"]]["children"].extend([source, product])
objects[build] = dict(isa="PBXBuildFile", fileRef=source)
objects[sources] = dict(isa="PBXSourcesBuildPhase", buildActionMask="2147483647",
                        files=[build], runOnlyForDeploymentPostprocessing="0")
objects[dependency] = dict(isa="PBXTargetDependency", target=app)
for config_id, name in ((debug, "Debug"), (release, "Release")):
    settings = dict(PRODUCT_BUNDLE_IDENTIFIER="org.smithsoftware.lifewizard.uitests",
                    TEST_TARGET_NAME=objects[app]["name"], GENERATE_INFOPLIST_FILE="YES",
                    PRODUCT_NAME="$(TARGET_NAME)", SDKROOT="iphoneos", SWIFT_VERSION="5.0",
                    IPHONEOS_DEPLOYMENT_TARGET="17.0", SUPPORTED_PLATFORMS="iphonesimulator",
                    TARGETED_DEVICE_FAMILY="1", SKIP_INSTALL="YES")
    objects[config_id] = dict(isa="XCBuildConfiguration", name=name, buildSettings=settings)
objects[configs] = dict(isa="XCConfigurationList", buildConfigurations=[debug, release],
                        defaultConfigurationIsVisible="0", defaultConfigurationName="Debug")
objects[ui] = dict(isa="PBXNativeTarget", name=target, productName=target,
                   productReference=product, productType="com.apple.product-type.bundle.ui-testing",
                   buildConfigurationList=configs, buildPhases=[sources], buildRules=[], dependencies=[dependency])
root["targets"].append(ui)
root.setdefault("attributes", {}).setdefault("TargetAttributes", {})[ui] = {"TestTargetID": app}
subprocess.run(["plutil", "-convert", "xml1", "-o", str(pbx), "-"],
               input=json.dumps(data).encode(), check=True)

scheme = ET.Element("Scheme", version="1.7")
entries = ET.SubElement(ET.SubElement(scheme, "BuildAction", parallelizeBuildables="YES",
                                     buildImplicitDependencies="YES"), "BuildActionEntries")
def reference(parent, key):
    item = objects[key]
    ET.SubElement(parent, "BuildableReference", BuildableIdentifier="primary",
                  BlueprintIdentifier=key, BlueprintName=item["name"],
                  BuildableName=objects[item["productReference"]]["path"],
                  ReferencedContainer="container:" + project.name)

for key in (app, ui):
    entry = ET.SubElement(entries, "BuildActionEntry", buildForTesting="YES", buildForRunning="NO",
                          buildForProfiling="NO", buildForArchiving="NO", buildForAnalyzing="NO")
    reference(entry, key)
action = ET.SubElement(scheme, "TestAction", buildConfiguration="Debug",
                       selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB",
                       selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB",
                       shouldUseLaunchSchemeArgsEnv="YES")
testable = ET.SubElement(ET.SubElement(action, "Testables"), "TestableReference", skipped="NO")
reference(testable, ui)
reference(ET.SubElement(action, "MacroExpansion"), app)
folder = project / "xcshareddata/xcschemes"
folder.mkdir(parents=True, exist_ok=True)
ET.ElementTree(scheme).write(folder / (target + ".xcscheme"), encoding="utf-8", xml_declaration=True)
