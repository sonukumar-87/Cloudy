#!/usr/bin/env python3
"""Regenerate the native macOS project and shared scheme. No external dependencies."""
import hashlib
import json
import sys
from pathlib import Path
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
APP = 'DesktopAssistant'
HELPER = APP + 'Helper'
IDENTITY = 'local.desktopassistant.app'
PROJECT = ROOT / (APP + '.xcodeproj')
TESTS = ('ServiceTests', 'LaunchTests')
TARGETS = (HELPER, APP, *TESTS)
objects = {}


def key(name):
    return hashlib.sha256(name.encode()).hexdigest()[:24].upper()


def add(kind, label, **fields):
    ref = key(kind + '/' + label)
    if ref in objects:
        raise ValueError('Duplicate project entry ' + label)
    objects[ref] = dict(isa=kind, **fields)
    return ref


def encode(value, indent=0):
    pad = '\t' * indent
    if isinstance(value, dict):
        lines = [pad + '\t' + k + ' = ' + encode(v, indent+1) + ';' for k, v in value.items()]
        return '{\n' + '\n'.join(lines) + '\n' + pad + '}'
    if isinstance(value, list):
        return '(' + ', '.join(encode(v) for v in value) + ')'
    return json.dumps(value)


def write(path, content):
    if '--check' in sys.argv:
        if not path.is_file() or path.read_text() != content:
            sys.exit('Project out of date. Check changes before regenerating ' + str(path))
    else:
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_text(content)


def group(label, entries, **attrs):
    return add('PBXGroup', label, children=entries, sourceTree='<group>', **attrs)


def source_group(directory, files):
    entries = {}
    for file, kind in files:
        entries[file] = add('PBXFileReference', directory + '/' + file,
                            path=file, lastKnownFileType=kind, sourceTree='<group>')
    groups.append(group(directory, list(entries.values()), path=directory))
    return entries


def configs(owner, common, base=None):
    configs = []
    for mode in ('Debug', 'Release'):
        settings = common.copy()
        if owner == 'Root':
            settings.update(SWIFT_OPTIMIZATION_LEVEL='-Onone' if mode == 'Debug' else '-O',
                            DEBUG_INFORMATION_FORMAT='dwarf' if mode == 'Debug' else 'dwarf-with-dsym')
            if mode == 'Debug':
                settings.update(ENABLE_TESTABILITY='YES', SWIFT_ACTIVE_COMPILATION_CONDITIONS='DEBUG $(inherited)')
        attrs = dict(baseConfigurationReference=base) if base else {}
        configs.append(add('XCBuildConfiguration', owner + mode, name=mode, buildSettings=settings, **attrs))
    return add('XCConfigurationList', owner, buildConfigurations=configs,
               defaultConfigurationIsVisible=0, defaultConfigurationName='Release')


def phase(kind, label, files, **attrs):
    return add('PBX' + kind + 'BuildPhase', label, buildActionMask=2147483647,
               files=files, runOnlyForDeploymentPostprocessing=0, **attrs)


def dependency(consumer, provider):
    via = add('PBXContainerItemProxy', consumer, containerPortal=key('PBXProject/Root'), proxyType=1,
              remoteGlobalIDString=targets[provider], remoteInfo=provider)
    return add('PBXTargetDependency', consumer, target=targets[provider], targetProxy=via)


groups, targets, products, names = [], {}, {}, {}
launch_file = IDENTITY + '.agent.plist'
config = source_group('Configuration', [
    ('Build.xcconfig', 'text.xcconfig'), ('App-Info.plist', 'text.plist.xml'),
    ('Helper-Info.plist', 'text.plist.xml'), ('App.entitlements', 'text.plist.entitlements'),
    ('Helper.entitlements', 'text.plist.entitlements'), (launch_file, 'text.plist.xml')])
modules = {p.parent.name: add('XCLocalSwiftPackageReference', p.parent.name,
                              relativePath=p.parent.relative_to(ROOT).as_posix())
           for p in sorted((ROOT / 'Packages').glob('*/Package.swift'))}
folders = {APP: 'App', HELPER: 'Helper', TESTS[0]: 'Tests/Integration', TESTS[1]: 'Tests/UI'}
ids = {APP: IDENTITY, HELPER: IDENTITY + '.agent', TESTS[0]: IDENTITY + '.tests', TESTS[1]: IDENTITY + '.uitests'}
types = {APP: 'application', HELPER: 'application', TESTS[0]: 'bundle.unit-test', TESTS[1]: 'bundle.ui-testing'}
for name in TARGETS:
    is_test = name in TESTS
    names[name] = ('Cloudy' if name == APP else name) + ('.xctest' if is_test else '.app')
    products[name] = add('PBXFileReference', name, path=names[name], includeInIndex=0,
                         explicitFileType='wrapper.cfbundle' if is_test else 'wrapper.application',
                         sourceTree='BUILT_PRODUCTS_DIR')
    folder = folders[name]
    sources = source_group(folder, [(p.relative_to(ROOT / folder).as_posix(), 'sourcecode.swift')
                                    for p in sorted((ROOT / folder).rglob('*.swift'))])
    compiled = [add('PBXBuildFile', name + '/' + file, fileRef=ref) for file, ref in sources.items()]
    links, packages = [], []
    for module, ref in modules.items():
        if name == TESTS[1] or (name == HELPER and module != 'ShortcutKit'):
            continue
        if name == TESTS[0] and module not in ('ShortcutKit', 'System', 'Core', 'Permissions', 'Control', 'ScreenText', 'Capture'):
            continue
        label = name + '/' + module
        product = add('XCSwiftPackageProductDependency', label, productName='Assistant' + module, package=ref)
        packages.append(product)
        links.append(add('PBXBuildFile', label, productRef=product))
    resources = []
    if name == APP:
        icon = add('PBXFileReference', 'AssistantIcon', path='App/Resources/Assistant.icns',
                   lastKnownFileType='image.icns', sourceTree='SOURCE_ROOT')
        resources.append(add('PBXBuildFile', 'AssistantIcon', fileRef=icon))
        bridge = add('PBXFileReference','CloudyMCP',path='tools/cloudy-mcp',
                     lastKnownFileType='text.script.python',sourceTree='SOURCE_ROOT')
        resources.append(add('PBXBuildFile','CloudyMCP',fileRef=bridge))
        for component in ('cloudy-windows.mjs','CloudyWindowNotices.txt'):
            item = add('PBXFileReference',component,path='tools/WindowMCP/'+component,
                       lastKnownFileType='text',sourceTree='SOURCE_ROOT')
            resources.append(add('PBXBuildFile',component,fileRef=item))
        match = add('PBXFileReference','VoiceMatch',path='App/Resources/VoiceMatch',
                    lastKnownFileType='folder',sourceTree='SOURCE_ROOT')
        resources.append(add('PBXBuildFile','VoiceMatch',fileRef=match))
        for asset in ('CloudReactions', 'MoonReactions', 'CloudMark', 'MoonMark'):
            characters = add('PBXFileReference', asset, path='App/Resources/'+asset+'.png',
                             lastKnownFileType='image.png', sourceTree='SOURCE_ROOT')
            resources.append(add('PBXBuildFile', asset, fileRef=characters))
    phases = [phase('Sources', name, compiled), phase('Frameworks', name, links), phase('Resources', name, resources)]
    dependencies = []
    flags = dict(PRODUCT_NAME='$(TARGET_NAME)', PRODUCT_BUNDLE_IDENTIFIER=ids[name],
                 SKIP_INSTALL='NO' if name == APP else 'YES')
    if is_test:
        flags.update(GENERATE_INFOPLIST_FILE='YES', LD_RUNPATH_SEARCH_PATHS='$(inherited) @loader_path/../Frameworks')
        if name == TESTS[1]:
            flags['TEST_TARGET_NAME'] = APP
            dependencies.append(dependency(name, APP))
    else:
        role = 'App' if name == APP else 'Helper'
        flags.update(CODE_SIGN_ENTITLEMENTS='Configuration/' + role + '.entitlements',
                     INFOPLIST_FILE='Configuration/' + role + '-Info.plist',
                     ENABLE_APP_SANDBOX='YES' if name == HELPER else 'NO')
    if name == APP:
        flags.update(PRODUCT_NAME='Cloudy', PRODUCT_MODULE_NAME='DesktopAssistant')
        dependencies.append(dependency(name, HELPER))
        embed = add('PBXBuildFile', 'EmbedHelper', fileRef=products[HELPER],
                    settings=dict(ATTRIBUTES=['CodeSignOnCopy', 'RemoveHeadersOnCopy']))
        agent = add('PBXBuildFile', 'InstallAgent', fileRef=config[launch_file])
        for title, location, resource in [('Embed helper', 'SharedSupport', embed),
                                          ('Install agent definition', 'Library/LaunchAgents', agent)]:
            phases.append(phase('CopyFiles', title, [resource], dstPath='Contents/' + location,
                                dstSubfolderSpec=1, name=title))
    targets[name] = add('PBXNativeTarget', name, name=name, productName=name,
                        productReference=products[name], productType='com.apple.product-type.' + types[name],
                        buildConfigurationList=configs(name, flags, config['Build.xcconfig']),
                        buildPhases=phases, buildRules=[], dependencies=dependencies, packageProductDependencies=packages)

products_group = group('Products', list(products.values()), name='Products')
root = add('PBXProject', 'Root', mainGroup=group('Root', groups + [products_group]),
           productRefGroup=products_group, packageReferences=list(modules.values()), targets=list(targets.values()),
           buildConfigurationList=configs('Root', dict(SDKROOT='macosx', MACOSX_DEPLOYMENT_TARGET='26.0',
                                                       CLANG_ENABLE_MODULES='YES', SWIFT_VERSION='6.0')),
           attributes=dict(BuildIndependentTargetsInParallel='YES', LastUpgradeCheck='2600',
                           TargetAttributes={targets[TESTS[1]]: dict(TestTargetID=targets[APP])}),
           compatibilityVersion='Xcode 14.0', developmentRegion='en', knownRegions=['en', 'Base'],
           hasScannedForEncodings=0, projectDirPath='', projectRoot='')
data = dict(archiveVersion=1, classes={}, objectVersion=56, objects=objects, rootObject=root)
write(PROJECT / 'project.pbxproj', '// !$*UTF8*$!\n' + encode(data) + '\n')


def reference(parent, name):
    ET.SubElement(parent, 'BuildableReference', BuildableIdentifier='primary', BlueprintIdentifier=targets[name],
                  BuildableName=names[name], BlueprintName=name, ReferencedContainer='container:' + PROJECT.name)


scheme = ET.Element('Scheme', LastUpgradeVersion='2600', version='1.7')
build = ET.SubElement(scheme, 'BuildAction', parallelizeBuildables='YES', buildImplicitDependencies='YES')
entries = ET.SubElement(build, 'BuildActionEntries')
for name in (APP, *TESTS):
    regular = 'YES' if name == APP else 'NO'
    entry = ET.SubElement(entries, 'BuildActionEntry', buildForTesting='YES', buildForRunning=regular,
                          buildForProfiling=regular, buildForArchiving=regular, buildForAnalyzing=regular)
    reference(entry, name)
debug = dict(buildConfiguration='Debug', selectedDebuggerIdentifier='Xcode.DebuggerFoundation.Debugger.LLDB',
             selectedLauncherIdentifier='Xcode.DebuggerFoundation.Launcher.LLDB')
test = ET.SubElement(scheme, 'TestAction', **debug, shouldUseLaunchSchemeArgsEnv='YES')
cases = ET.SubElement(test, 'Testables')
for name in TESTS:
    reference(ET.SubElement(cases, 'TestableReference', skipped='NO'), name)
launch = ET.SubElement(scheme, 'LaunchAction', **debug, launchStyle='0', useCustomWorkingDirectory='NO')
profile = ET.SubElement(scheme, 'ProfileAction', buildConfiguration='Release', shouldUseLaunchSchemeArgsEnv='YES')
for action in (launch, profile):
    reference(ET.SubElement(action, 'BuildableProductRunnable', runnableDebuggingMode='0'), APP)
ET.SubElement(scheme, 'AnalyzeAction', buildConfiguration='Debug')
ET.SubElement(scheme, 'ArchiveAction', buildConfiguration='Release', revealArchiveInOrganizer='YES')
ET.indent(scheme)
write(PROJECT / 'xcshareddata/xcschemes' / (APP + '.xcscheme'),
      ET.tostring(scheme, encoding='utf-8', xml_declaration=True).decode() + '\n')
print('Project matches sources.' if '--check' in sys.argv else 'Generated ' + PROJECT.name)
