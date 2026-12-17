#!/usr/bin/env python3
"""Audit the project inputs. With --app, also check a real signed build on this Mac."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / 'DesktopAssistant.xcodeproj'
CFG = ROOT / 'Configuration'
APP = 'DesktopAssistant'
HELPER = APP + 'Helper'
BASE = 'local.desktopassistant.app'
AGENT = BASE + '.agent'
FILE = AGENT + '.plist'
MODULES = set('Core Agent Voice Control Accessibility ScreenText Permissions Capture System Motion Remote ShortcutKit'.split())


def require(condition, message):
    if not condition:
        sys.exit('Check failed. ' + message)


def read_plist(path):
    with path.open('rb') as f:
        return plistlib.load(f)


def check_project():
    broker=ROOT/'tools/WindowMCP'
    checks=json.loads((broker/'bundle-checksums.json').read_text())
    require(set(checks)=={'server.mjs','lanes.js','package.json','package-lock.json','OpenSkydive-LICENSE',
                          'bundle.mjs','cloudy-windows.mjs','CloudyWindowNotices.txt'},'Incomplete window SDK manifest')
    for component,digest in checks.items():
        require(hashlib.sha256((broker/component).read_bytes()).hexdigest()==digest,
                'Update the multi-window SDK bundle with tools/build-window-mcp. Changed file '+component)
    subprocess.run([sys.executable, '-I', ROOT / 'tools/generate_project.py', '--check'], check=True)
    raw = subprocess.check_output(['/usr/bin/plutil', '-convert', 'json', '-o', '-', PROJECT / 'project.pbxproj'])
    data = json.loads(raw)
    objects = data['objects']
    root = objects[data['rootObject']]
    targets = {objects[t]['name']: objects[t] for t in root['targets']}
    require(set(targets) == {APP, HELPER, 'LaunchTests', 'ServiceTests'}, 'Expected four targets.')
    refs = {k: objects[k]['relativePath'] for k in root['packageReferences']}
    require(set(refs.values()) == {'Packages/' + m for m in MODULES}, 'Local package list changed.')
    for path in refs.values():
        package = ROOT / path
        require((package / 'Package.swift').is_file(), path)
        require((package / 'Sources' / ('Assistant' + package.name)).is_dir(), path + ' sources')
    for obj in objects.values():
        if obj['isa'] == 'PBXGroup':
            for ref in obj['children']:
                child = objects[ref]
                if child.get('sourceTree') == '<group>' and child['isa'] == 'PBXFileReference':
                    path = ROOT / obj['path'] / child['path']
                    require(path.is_file() and ROOT in path.resolve().parents, 'Bad source ' + str(path))
        if obj['isa'] == 'PBXBuildFile':
            require(obj.get('fileRef', obj.get('productRef')) in objects, 'Unresolved build file.')
        require(obj['isa'] != 'PBXShellScriptBuildPhase', 'Unexpected build script.')
    for name, target in targets.items():
        deps = [objects[k] for k in target['packageProductDependencies']]
        for dep in deps:
            require(dep['productName'] == 'Assistant' + Path(refs[dep['package']]).name, 'Product mismatch.')
        expected = {APP: MODULES, HELPER: {'ShortcutKit'}, 'LaunchTests': set(),
                    'ServiceTests': {'ShortcutKit', 'System', 'Core', 'Permissions', 'Control', 'ScreenText', 'Capture'}}[name]
        require({x['productName'] for x in deps} == {'Assistant' + k for k in expected}, name + ' linkage')
        phases = [objects[k] for k in target['buildPhases']]
        linked = {objects[f]['productRef'] for p in phases if p['isa'] == 'PBXFrameworksBuildPhase' for f in p['files']}
        require(linked == set(target['packageProductDependencies']), name + ' framework phase')
        built = [objects[objects[f]['fileRef']]['path'] for p in phases if p['isa'] == 'PBXSourcesBuildPhase' for f in p['files']]
        require(built and all(p.endswith('.swift') for p in built), name + ' missing Swift sources')
        deps = {objects[objects[d]['target']]['name'] for d in target['dependencies']}
        require(deps == {APP: {HELPER}, 'LaunchTests': {APP}}.get(name, set()), name + ' dependency')
        if name not in (APP, HELPER):
            continue
        configs = [objects[k] for k in objects[target['buildConfigurationList']]['buildConfigurations']]
        require({c['name'] for c in configs} == {'Debug', 'Release'}, 'Missing build configuration.')
        for cfg in configs:
            require(objects[cfg['baseConfigurationReference']]['path'] == 'Build.xcconfig', 'Shared build settings.')
            settings = cfg['buildSettings']
            require(settings['PRODUCT_BUNDLE_IDENTIFIER'] == (BASE if name == APP else AGENT), 'Wrong identifier.')
            require(settings['ENABLE_APP_SANDBOX'] == ('YES' if name == HELPER else 'NO'), 'Sandbox setting.')
            entitlements = read_plist(ROOT / settings['CODE_SIGN_ENTITLEMENTS'])
            allowed = ['app-sandbox', 'files.bookmarks.app-scope'] if name == HELPER else ['device.audio-input', 'automation.apple-events']
            require(entitlements == {'com.apple.security.' + k: True for k in allowed}, 'Entitlement mismatch.')
            info = read_plist(ROOT / settings['INFOPLIST_FILE'])
            require(info['LSMinimumSystemVersion'] == '$(MACOSX_DEPLOYMENT_TARGET)', 'Deployment version.')
            if name == HELPER:
                require(info.get('LSUIElement') is True, 'Helper must be an agent.')
            else:
                for purpose in ['Microphone', 'ScreenCapture', 'AppleEvents', 'AudioCapture']:
                    require(info.get('NS' + purpose + 'UsageDescription', '').strip(), 'Missing ' + purpose + ' purpose.')
    copies = {}
    for p in targets[APP]['buildPhases']:
        phase = objects[p]
        if phase['isa'] != 'PBXCopyFilesBuildPhase':
            continue
        require(str(phase['dstSubfolderSpec']) == '1', 'Copy must start at the wrapper.')
        for f in phase['files']:
            build = objects[f]
            name = objects[build['fileRef']]['path']
            copies[name] = phase['dstPath']
            if name.endswith('.app'):
                require('CodeSignOnCopy' in build['settings']['ATTRIBUTES'], 'Missing sign-on-copy.')
    require(copies == {HELPER + '.app': 'Contents/SharedSupport', FILE: 'Contents/Library/LaunchAgents'}, 'Embed paths.')
    agent = read_plist(CFG / FILE)
    require(agent['Label'] == AGENT and agent['MachServices'] == {AGENT: True}, 'Agent label or Mach service.')
    require(agent['BundleProgram'] == 'Contents/SharedSupport/' + HELPER + '.app/Contents/MacOS/' + HELPER, 'Agent program.')
    require(agent['RunAtLoad'] and agent['KeepAlive'] == {'SuccessfulExit': False}, 'Agent lifecycle.')
    settings = dict(re.findall(r'^([A-Z_]+)\s*=\s*(.+)$', (CFG / 'Build.xcconfig').read_text(), re.M))
    for k, v in dict(MACOSX_DEPLOYMENT_TARGET='26.0', ARCHS='arm64', SWIFT_VERSION='6.0',
                     ENABLE_HARDENED_RUNTIME='YES', CODE_SIGN_STYLE='Automatic').items():
        require(settings.get(k) == v, 'Incorrect ' + k)
    scheme = ET.parse(PROJECT / 'xcshareddata/xcschemes/DesktopAssistant.xcscheme')
    for ref in scheme.findall('.//BuildableReference'):
        require(objects[ref.get('BlueprintIdentifier')]['name'] == ref.get('BlueprintName'), 'Scheme reference.')
    require({n.get('BlueprintName') for n in scheme.findall('.//Testables//BuildableReference')} ==
            {'ServiceTests', 'LaunchTests'}, 'Test target missing from scheme.')
    print('Project checks passed for four targets, twelve local packages, the shared scheme, entitlements and embed paths.')


def check_app(path, *, signed):
    require(path.name == 'Cloudy.app' and ROOT in path.resolve().parents, 'Use the project-local built app.')
    bridge = path / 'Contents/Resources/cloudy-mcp'
    for name in ('cloudy-windows.mjs','CloudyWindowNotices.txt'):
        component=bridge.parent/name
        require(component.is_file() and not component.is_symlink()
                and component.read_bytes()==(ROOT/'tools/WindowMCP'/name).read_bytes(),
                'Stale or missing server component '+name)
    require(bridge.is_file() and not bridge.is_symlink() and bridge.read_bytes() == (ROOT/'tools/cloudy-mcp').read_bytes(),
            'The embedded MCP client is missing or out of date.')
    agent = read_plist(path / 'Contents/Library/LaunchAgents' / FILE)
    source = ROOT/'App/Resources/VoiceMatch'
    for resource in [source/'Attribution.txt',source/'LICENSE',source/'NOTICE.md',
                     *[f for f in (source/'wespeaker_v2.mlmodelc').rglob('*') if f.is_file() and f.name != '.DS_Store']]:
        bundled=path/'Contents/Resources/VoiceMatch'/resource.relative_to(source)
        require(bundled.is_file() and bundled.read_bytes()==resource.read_bytes(),
                'Missing or stale voice model component '+resource.name)
    model = 'wespeaker_v2.mlmodelc'
    packaged = path/'Contents/Resources/VoiceMatch'/model
    if signed or (source/model).exists():
        require((packaged/'weights/weight.bin').is_file(), 'Voice model weights missing.')
    else:
        require(not packaged.exists() and not packaged.is_symlink(), 'Unexpected bundled voice model.')
    for resource in ('Assistant.icns','CloudMark.png','MoonMark.png','CloudReactions.png','MoonReactions.png'):
        bundled = path / 'Contents/Resources' / resource
        require(bundled.is_file() and bundled.read_bytes() == (ROOT/'App/Resources'/resource).read_bytes(),
                'Missing or stale artwork ' + resource)
    require(agent == read_plist(CFG / FILE), 'Embedded LaunchAgent differs from source.')
    require(os.access(path / agent['BundleProgram'], os.X_OK), 'Missing executable at BundleProgram.')
    teams = set()
    bundles = [(path / 'Contents/SharedSupport' / (HELPER + '.app'), AGENT), (path, BASE)]
    if signed:
        cache = ROOT / '.build/SignatureModules'
        cache.mkdir(parents=True, exist_ok=True)
        entries = plistlib.loads(subprocess.check_output([
            '/usr/bin/swift', '-module-cache-path', cache, ROOT / 'tools/read_entitlements.swift',
            *(bundle for bundle, _ in bundles)]))
        require(len(entries) == len(bundles), 'Unable to read signed entitlements.')
    for index, (bundle, identifier) in enumerate(bundles):
        info = read_plist(bundle / 'Contents/Info.plist')
        require(info['CFBundleIdentifier'] == identifier and str(info['LSMinimumSystemVersion']) == '26.0', 'Bundle identity.')
        if identifier == BASE:
            require(info['CFBundleName'] == 'Cloudy' and info['CFBundleDisplayName'] == 'Cloudy', 'App name must be Cloudy.')
        executable = bundle / 'Contents/MacOS' / info['CFBundleExecutable']
        require(executable.name == bundle.stem and os.access(executable, os.X_OK), 'Executable missing or misnamed.')
        require('arm64' in subprocess.check_output(['/usr/bin/file', '-b', executable], text=True), 'No arm64 slice.')
        if not signed:
            continue
        subprocess.run(['/usr/bin/codesign', '--verify', '--strict', bundle], check=True)
        details = subprocess.check_output(['/usr/bin/codesign', '-dvvv', bundle], stderr=subprocess.STDOUT, text=True)
        team = re.search(r'^TeamIdentifier=([0-9A-Z]{10})$', details, re.M)
        require(team and 'Authority=Apple Development:' in details and 'runtime' in details, 'Apple Development signing with hardened runtime required.')
        teams.add(team.group(1))
        entitlements = entries[index]
        expected = read_plist(CFG / ('App.entitlements' if identifier == BASE else 'Helper.entitlements'))
        require(all(entitlements.get(k) == v for k, v in expected.items()), 'Missing signed capability.')
        require(not entitlements.get('com.apple.security.application-groups'), 'Unexpected shared group.')
        if identifier == AGENT:
            require(not any(entitlements.get(k) for k in ['com.apple.security.network.client', 'com.apple.security.network.server',
                                                           'com.apple.security.device.audio-input']), 'Helper must stay local.')
    if not signed:
        print('Bundle layout verified. Identity, installation and launch remain unchecked.')
        return
    require(len(teams) == 1, 'Signing teams differ.')
    print('Signed bundle checks passed. Verify Login Items and a live ping separately.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    group = parser.add_mutually_exclusive_group()
    group.add_argument('--app', type=Path, help='Check layout and signatures on the signed product.')
    group.add_argument('--layout', type=Path, help='Check the layout of a compile-only product.')
    args = parser.parse_args()
    check_project()
    if args.app or args.layout:
        check_app((args.app or args.layout).resolve(), signed=bool(args.app))
