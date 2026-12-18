#!/usr/bin/env python3
"""Generates Isla.xcodeproj (classic project format) from the files in Isla/ and IslaTests/."""
import hashlib, os, sys

ROOT = sys.argv[1]
swift = sorted(f for f in os.listdir(os.path.join(ROOT, "Isla")) if f.endswith(".swift"))
# Unit tests: the files in IslaTests/ plus the app files they cover. Those app files use Foundation
# only, so the test bundle compiles them itself and needs no host app.
tests = sorted(f for f in os.listdir(os.path.join(ROOT, "IslaTests")) if f.endswith(".swift"))
tested = ["AppCard.swift"]
adapter = os.path.join(ROOT, "Vendor/mediaremote-adapter")
msources = sorted(
    os.path.relpath(os.path.join(d, f), adapter)
    for d, _, fs in os.walk(os.path.join(adapter, "src")) for f in fs if f.endswith(".m"))

def uid(name):
    return hashlib.md5(name.encode()).hexdigest()[:24].upper()

PROJECT, TARGET = uid("project"), uid("target")
MAIN, SRCGRP, PRODGRP, VENDGRP = uid("g.main"), uid("g.src"), uid("g.prod"), uid("g.vendor")
PRODUCT, PLIST, PL = uid("f.product"), uid("f.plist"), uid("f.pl")
SOURCES, FRAMEWORKS, RESOURCES, ADAPTER, CHECK = (uid("p." + n) for n in ("src", "fw", "res", "adapter", "check"))
PCL, TCL = uid("cl.project"), uid("cl.target")
PCFG, TCFG = uid("cfg.project"), uid("cfg.target")
PLBUILD = uid("b.pl")
XCCONFIG = uid("f.xcconfig")
TTARGET, TPRODUCT, TGRP, TSOURCES, TFRAMEWORKS = (uid("t." + n) for n in ("target", "product", "group", "src", "fw"))
TTCL, TTCFG = uid("cl.tests"), uid("cfg.tests")

def q(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'

adapter_script = """set -euo pipefail
SRC="${SRCROOT}/Vendor/mediaremote-adapter"
OUT="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"
mkdir -p "$OUT"
xcrun clang -dynamiclib -fobjc-arc -fvisibility=default -arch arm64 -arch x86_64 -mmacosx-version-min=11.0 -O2 -w \\
  -I"$SRC/include" -I"$SRC/src" \\
%s
  -framework Foundation -framework AppKit -framework ImageIO -framework CoreServices -framework UniformTypeIdentifiers \\
  -o "$OUT/MediaRemoteAdapter.dylib"
codesign --force --sign - "$OUT/MediaRemoteAdapter.dylib"
""" % "\n".join('  "$SRC/%s" \\' % m for m in msources)

# Developer aid: only runs when diagnostics are switched on (see Isla/Diagnostics.swift).
check_script = """[ -f "${SRCROOT}/dist/.isla-diagnostics" ] || exit 0
LOG="${SRCROOT}/typecheck.log"
echo "typecheck started `date`" > "$LOG"
xcrun swiftc -typecheck -sdk "${SDKROOT}" -target arm64-apple-macos${MACOSX_DEPLOYMENT_TARGET} -swift-version 5 "${SRCROOT}"/Isla/*.swift >> "$LOG" 2>&1
echo "typecheck exit $?" >> "$LOG"
exit 0
"""

o = []
o.append("// !$*UTF8*$!\n{\n\tarchiveVersion = 1;\n\tclasses = {\n\t};\n\tobjectVersion = 56;\n\tobjects = {\n")
for f in swift:
    o.append('\t\t%s = {isa = PBXBuildFile; fileRef = %s; };\n' % (uid("b." + f), uid("f." + f)))
o.append('\t\t%s = {isa = PBXBuildFile; fileRef = %s; };\n' % (PLBUILD, PL))
for f in swift:
    o.append('\t\t%s = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = %s; sourceTree = "<group>"; };\n' % (uid("f." + f), q(f)))
o.append('\t\t%s = {isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = "<group>"; };\n' % PLIST)
o.append('\t\t%s = {isa = PBXFileReference; lastKnownFileType = text.script.perl; name = "mediaremote-adapter.pl"; path = "Vendor/mediaremote-adapter/bin/mediaremote-adapter.pl"; sourceTree = SOURCE_ROOT; };\n' % PL)
o.append('\t\t%s = {isa = PBXFileReference; lastKnownFileType = text.xcconfig; path = Config/Signing.xcconfig; sourceTree = SOURCE_ROOT; };\n' % XCCONFIG)
o.append('\t\t%s = {isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = Isla.app; sourceTree = BUILT_PRODUCTS_DIR; };\n' % PRODUCT)
o.append('\t\t%s = {isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (\n\t\t\t); runOnlyForDeploymentPostprocessing = 0; };\n' % FRAMEWORKS)
o.append('\t\t%s = {isa = PBXGroup; children = (\n\t\t\t\t%s,\n\t\t\t\t%s,\n\t\t\t\t%s,\n\t\t\t\t%s,\n\t\t\t\t%s,\n\t\t\t); sourceTree = "<group>"; };\n' % (MAIN, SRCGRP, TGRP, XCCONFIG, VENDGRP, PRODGRP))
o.append('\t\t%s = {isa = PBXGroup; children = (\n%s\t\t\t\t%s,\n\t\t\t); path = Isla; sourceTree = "<group>"; };\n' % (
    SRCGRP, "".join("\t\t\t\t%s,\n" % uid("f." + f) for f in swift), PLIST))
o.append('\t\t%s = {isa = PBXGroup; children = (\n\t\t\t\t%s,\n\t\t\t); name = Vendor; sourceTree = "<group>"; };\n' % (VENDGRP, PL))
o.append('\t\t%s = {isa = PBXGroup; children = (\n\t\t\t\t%s,\n\t\t\t\t%s,\n\t\t\t); name = Products; sourceTree = "<group>"; };\n' % (PRODGRP, PRODUCT, TPRODUCT))
o.append('\t\t%s = {isa = PBXGroup; children = (\n%s\t\t\t); path = IslaTests; sourceTree = "<group>"; };\n' % (
    TGRP, "".join("\t\t\t\t%s,\n" % uid("tf." + f) for f in tests)))
for f in tests:
    o.append('\t\t%s = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = %s; sourceTree = "<group>"; };\n' % (uid("tf." + f), q(f)))
    o.append('\t\t%s = {isa = PBXBuildFile; fileRef = %s; };\n' % (uid("tb." + f), uid("tf." + f)))
for f in tested:
    o.append('\t\t%s = {isa = PBXBuildFile; fileRef = %s; };\n' % (uid("tb.app." + f), uid("f." + f)))
o.append('\t\t%s = {isa = PBXFileReference; explicitFileType = wrapper.cfbundle; includeInIndex = 0; path = IslaTests.xctest; sourceTree = BUILT_PRODUCTS_DIR; };\n' % TPRODUCT)
o.append('\t\t%s = {isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (\n\t\t\t); runOnlyForDeploymentPostprocessing = 0; };\n' % TFRAMEWORKS)
o.append('\t\t%s = {isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (\n%s\t\t\t); runOnlyForDeploymentPostprocessing = 0; };\n' % (
    TSOURCES, "".join("\t\t\t\t%s,\n" % b for b in [uid("tb.app." + f) for f in tested] + [uid("tb." + f) for f in tests])))
o.append('\t\t%s = {isa = PBXNativeTarget; buildConfigurationList = %s; buildPhases = (\n\t\t\t\t%s,\n\t\t\t\t%s,\n\t\t\t); buildRules = (\n\t\t\t); dependencies = (\n\t\t\t); name = IslaTests; productName = IslaTests; productReference = %s; productType = "com.apple.product-type.bundle.unit-test"; };\n' % (
    TTARGET, TTCL, TSOURCES, TFRAMEWORKS, TPRODUCT))
phases = [CHECK, SOURCES, FRAMEWORKS, RESOURCES, ADAPTER]
o.append('\t\t%s = {isa = PBXNativeTarget; buildConfigurationList = %s; buildPhases = (\n%s\t\t\t); buildRules = (\n\t\t\t); dependencies = (\n\t\t\t); name = Isla; productName = Isla; productReference = %s; productType = "com.apple.product-type.application"; };\n' % (
    TARGET, TCL, "".join("\t\t\t\t%s,\n" % p for p in phases), PRODUCT))
o.append('\t\t%s = {isa = PBXProject; attributes = {BuildIndependentTargetsInParallel = 1; LastSwiftUpdateCheck = 1500; LastUpgradeCheck = 1500; TargetAttributes = {%s = {CreatedOnToolsVersion = 15.0; }; }; }; buildConfigurationList = %s; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en, Base, ); mainGroup = %s; productRefGroup = %s; projectDirPath = ""; projectRoot = ""; targets = (\n\t\t\t\t%s,\n\t\t\t\t%s,\n\t\t\t); };\n' % (
    PROJECT, TARGET, PCL, MAIN, PRODGRP, TARGET, TTARGET))
o.append('\t\t%s = {isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = (\n\t\t\t\t%s,\n\t\t\t); runOnlyForDeploymentPostprocessing = 0; };\n' % (RESOURCES, PLBUILD))
def shell(ident, name, script):
    return ('\t\t%s = {isa = PBXShellScriptBuildPhase; alwaysOutOfDate = 1; buildActionMask = 2147483647; files = (\n\t\t\t); inputPaths = (\n\t\t\t); name = %s; outputPaths = (\n\t\t\t); runOnlyForDeploymentPostprocessing = 0; shellPath = /bin/sh; shellScript = %s; };\n'
            % (ident, q(name), q(script)))
o.append(shell(ADAPTER, "Build media bridge", adapter_script))
o.append(shell(CHECK, "Typecheck to log (diagnostics only)", check_script))
o.append('\t\t%s = {isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (\n%s\t\t\t); runOnlyForDeploymentPostprocessing = 0; };\n' % (
    SOURCES, "".join("\t\t\t\t%s,\n" % uid("b." + f) for f in swift)))
def cfg(ident, settings, base=None):
    body = "".join("\t\t\t\t%s = %s;\n" % (k, v) for k, v in sorted(settings.items()))
    ref = "baseConfigurationReference = %s; " % base if base else ""
    return '\t\t%s = {isa = XCBuildConfiguration; %sbuildSettings = {\n%s\t\t\t}; name = Release; };\n' % (ident, ref, body)
o.append(cfg(PCFG, {
    "ALWAYS_SEARCH_USER_PATHS": "NO", "CLANG_ENABLE_MODULES": "YES", "CLANG_ENABLE_OBJC_ARC": "YES",
    "COPY_PHASE_STRIP": "NO", "DEBUG_INFORMATION_FORMAT": "dwarf", "ENABLE_USER_SCRIPT_SANDBOXING": "NO",
    "MACOSX_DEPLOYMENT_TARGET": "14.0", "SDKROOT": "macosx", "SWIFT_COMPILATION_MODE": "wholemodule",
    "SWIFT_OPTIMIZATION_LEVEL": '"-O"', "SWIFT_VERSION": "5.0", "ONLY_ACTIVE_ARCH": "YES",
}))
o.append(cfg(TCFG, {
    # The team and bundle identifier come from Config/Signing.xcconfig (and an uncommitted
    # Config/Local.xcconfig), so each person signs with their own team.
    "CODE_SIGN_IDENTITY": '"Apple Development"', "CODE_SIGN_STYLE": "Automatic", "COMBINE_HIDPI_IMAGES": "YES",
    "ENABLE_HARDENED_RUNTIME": "NO", "GENERATE_INFOPLIST_FILE": "NO",
    "INFOPLIST_FILE": "Isla/Info.plist", "LD_RUNPATH_SEARCH_PATHS": '"$(inherited) @executable_path/../Frameworks"',
    "PRODUCT_NAME": "Isla", "PROVISIONING_PROFILE_SPECIFIER": '""',
    "SWIFT_EMIT_LOC_STRINGS": "NO",
}, base=XCCONFIG))
# Logic tests only: no host app, signed ad hoc so they run without a team.
o.append(cfg(TTCFG, {
    "CODE_SIGN_IDENTITY": '"-"', "CODE_SIGN_STYLE": "Manual", "GENERATE_INFOPLIST_FILE": "YES",
    "LD_RUNPATH_SEARCH_PATHS": '"$(inherited) @loader_path/../Frameworks"',
    "PRODUCT_BUNDLE_IDENTIFIER": "com.example.isla.tests", "PRODUCT_NAME": "IslaTests", "SWIFT_EMIT_LOC_STRINGS": "NO",
}))
for ident, c in ((PCL, PCFG), (TCL, TCFG), (TTCL, TTCFG)):
    o.append('\t\t%s = {isa = XCConfigurationList; buildConfigurations = (\n\t\t\t\t%s,\n\t\t\t); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release; };\n' % (ident, c))
o.append("\t};\n\trootObject = %s;\n}\n" % PROJECT)

proj = os.path.join(ROOT, "Isla.xcodeproj")
os.makedirs(os.path.join(proj, "xcshareddata/xcschemes"), exist_ok=True)
open(os.path.join(proj, "project.pbxproj"), "w").write("".join(o))

ref = '<BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "%s" BuildableName = "Isla.app" BlueprintName = "Isla" ReferencedContainer = "container:Isla.xcodeproj"></BuildableReference>' % TARGET
tref = '<BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "%s" BuildableName = "IslaTests.xctest" BlueprintName = "IslaTests" ReferencedContainer = "container:Isla.xcodeproj"></BuildableReference>' % TTARGET
post = 'if [ -d "${CODESIGNING_FOLDER_PATH}" ]; then mkdir -p "${SRCROOT}/dist"; rm -rf "${SRCROOT}/dist/Isla.app"; /usr/bin/ditto "${CODESIGNING_FOLDER_PATH}" "${SRCROOT}/dist/Isla.app"; date > "${SRCROOT}/dist/built-at.txt"; fi'
post = post.replace("&", "&amp;").replace('"', "&quot;").replace("<", "&lt;").replace(">", "&gt;")
scheme = '''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion = "1500" version = "1.7">
   <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
      <PostActions>
         <ExecutionAction ActionType = "Xcode.IDEStandardExecutionActionsCore.ExecutionActionType.ShellScriptAction">
            <ActionContent title = "Copy app to dist" scriptText = "%s">
               <EnvironmentBuildable>
                  %s
               </EnvironmentBuildable>
            </ActionContent>
         </ExecutionAction>
      </PostActions>
      <BuildActionEntries>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "YES" buildForArchiving = "YES" buildForAnalyzing = "YES">
            %s
         </BuildActionEntry>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "NO" buildForProfiling = "NO" buildForArchiving = "NO" buildForAnalyzing = "NO">
            %s
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration = "Release" selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv = "YES">
      <Testables>
         <TestableReference skipped = "NO">
            %s
         </TestableReference>
      </Testables>
   </TestAction>
   <LaunchAction buildConfiguration = "Release" selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle = "0" useCustomWorkingDirectory = "NO" ignoresPersistentStateOnLaunch = "NO" debugDocumentVersioning = "YES" debugServiceExtension = "internal" allowLocationSimulation = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
         %s
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction buildConfiguration = "Release" shouldUseLaunchSchemeArgsEnv = "YES" savedToolIdentifier = "" useCustomWorkingDirectory = "NO" debugDocumentVersioning = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
         %s
      </BuildableProductRunnable>
   </ProfileAction>
   <AnalyzeAction buildConfiguration = "Release">
   </AnalyzeAction>
   <ArchiveAction buildConfiguration = "Release" revealArchiveInOrganizer = "YES">
   </ArchiveAction>
</Scheme>
''' % (post, ref, ref, tref, tref, ref, ref)
open(os.path.join(proj, "xcshareddata/xcschemes/Isla.xcscheme"), "w").write(scheme)
print("wrote", proj, "with", len(swift), "swift files,", len(tests), "test files and", len(msources), "adapter sources")
