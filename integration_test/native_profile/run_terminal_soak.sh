#!/usr/bin/env bash
# Opt-in native Cocoa/Flutter arm64 profile soak. Opens its own non-activating
# panel, never the production app. Uses synthetic sessions without network,
# persistent settings, plugins or credentials.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
flutter_bin="${FLUTTER_BIN:-$(command -v flutter)}"
arch="$(/usr/bin/uname -m)"
test "$(/usr/bin/uname -s)" = Darwin || { echo 'macOS required' >&2; exit 2; }
test "$(/usr/bin/stat -f %u /dev/console)" = "$(/usr/bin/id -u)" ||
  { echo 'Run as the logged-in desktop user' >&2; exit 2; }
test -r "$root/.dart_tool/package_config.json" &&
  test -r "$root/.dart_tool/package_graph.json" ||
  { echo 'Prepare the repository workspace and local Flutter cache first' >&2; exit 2; }
cache="${PUB_CACHE:-$HOME/.pub-cache}"
workspace="$(mktemp -d /tmp/wt-native-soak.XXXXXXXX)"
trap 'rm -rf -- "$workspace"' EXIT
mkdir -p "$workspace/"{.dart_tool,lib,home,out}
cp "$root/integration_test/native_profile/terminal_native_soak.dart" "$workspace/lib/main.dart"
cat >"$workspace/pubspec.yaml" <<'YAML'
name: wt_native_profile
publish_to: none
version: 1.0.0
environment:
  sdk: '>=3.13.0 <4.0.0'
dependencies:
  flutter:
    sdk: flutter
flutter:
  uses-material-design: true
YAML

python3 - "$root" "$workspace" <<'PY'
import json
import sys
from pathlib import Path

repo, work = map(Path, sys.argv[1:])
tool = repo / '.dart_tool'
graph = json.loads((tool / 'package_graph.json').read_text())
config = json.loads((tool / 'package_config.json').read_text())
root = {
    'name': 'wt_native_profile',
    'version': '1.0.0',
    'dependencies': ['app_locale', 'flutter', 'terminal_core', 'terminal_plugin', 'xterm'],
    'devDependencies': [],
}
by_name = {package['name']: package for package in graph['packages']}
by_name[root['name']] = root
keep = set()

def visit(name):
    if name in keep:
        return
    keep.add(name)
    for dependency in by_name[name]['dependencies']:
        visit(dependency)

visit(root['name'])
graph['roots'] = [root['name']]
graph['packages'] = [{key: value for key, value in by_name[name].items()
                      if key != 'devDependencies' or name == root['name']}
                     for name in sorted(keep)]
config['packages'] = [package for package in config['packages'] if package['name'] in keep]
for package in config['packages']:
    uri = package['rootUri']
    if ':' not in uri:
        package['rootUri'] = (tool / uri).resolve().as_uri()
config['packages'].append({'name': root['name'], 'rootUri': '../',
                           'packageUri': 'lib/', 'languageVersion': '3.13'})
(work / '.dart_tool/package_graph.json').write_text(json.dumps(graph))
(work / '.dart_tool/package_config.json').write_text(json.dumps(config))
PY

export HOME="$workspace/home" CFFIXED_USER_HOME="$workspace/home"
export XDG_CACHE_HOME="$workspace/cache" PUB_CACHE="$cache"
export CLANG_MODULE_CACHE_PATH="$workspace/module-cache"
export SWIFT_MODULECACHE_PATH="$workspace/module-cache"
cd "$workspace"
sdk="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
"$flutter_bin" --suppress-analytics assemble --no-version-check --output="$workspace/out" \
  -dTargetPlatform=darwin -dBuildMode=profile -dTargetFile="$workspace/lib/main.dart" \
  -dDarwinArchs="$arch" -dSdkRoot="$sdk" -dTreeShakeIcons=false \
  profile_macos_bundle_flutter_assets

app="$workspace/WTProfile.app"
mkdir -p "$app/Contents/"{Frameworks,MacOS,Resources}
cat >"$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.webterminal.private-profile-fixture</string>
<key>CFBundleName</key><string>WebTerminal Local Profile Fixture</string>
<key>CFBundleExecutable</key><string>WTProfile</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
cat >"$workspace/Runner.swift" <<'SWIFT'
import Cocoa
import FlutterMacOS

class Runner: NSObject, NSApplicationDelegate {
  var window: NSWindow?
  func applicationDidFinishLaunching(_ n: Notification) {
    let wantedHz = ProcessInfo.processInfo.environment["WT_SOAK_PREFERRED_HZ"].flatMap(Int.init)
    let screen = NSScreen.screens.first(where: { candidate in
      guard let wantedHz = wantedHz else { return true }
      if #available(macOS 12.0, *) { return candidate.maximumFramesPerSecond == wantedHz }
      return false
    })
    guard let screen = screen else {
      FileHandle.standardError.write(Data("WTP_NO_MATCHED_SCREEN\n".utf8))
      exit(3)
    }
    let bounds = screen.visibleFrame
    let frame = NSRect(x: bounds.maxX - 1010, y: bounds.maxY - 720,
                       width: 1000, height: 675)
    let controller = FlutterViewController()
    let panel = NSPanel(contentRect: frame,
        styleMask: [.titled, .closable, .nonactivatingPanel],
        backing: .buffered, defer: false, screen: screen)
    panel.title = "WebTerminal Local Profile Fixture"
    panel.isReleasedWhenClosed = false
    panel.contentViewController = controller
    panel.setFrame(frame, display: true)
    panel.orderFront(nil)
    window = panel
    let hz: Int
    if #available(macOS 12.0, *) { hz = screen.maximumFramesPerSecond }
    else { hz = 0 }
    FileHandle.standardError.write(Data(
      "WTP_DISPLAY points=\(frame.width)x\(frame.height) scale=\(screen.backingScaleFactor) maxHz=\(hz) visible=\(panel.occlusionState.contains(.visible))\n".utf8))
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
let app = NSApplication.shared
let runner = Runner()
app.setActivationPolicy(.accessory)
app.delegate = runner
app.run()
SWIFT

/usr/bin/xcrun --sdk macosx swiftc -target "${arch}-apple-macos13.0" \
  -F "$workspace/out" -framework Cocoa -framework FlutterMacOS \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  "$workspace/Runner.swift" -o "$app/Contents/MacOS/WTProfile"
shopt -s nullglob
for framework in "$workspace"/out/*.framework "$workspace"/out/native_assets/*.framework; do
  /usr/bin/ditto "$framework" "$app/Contents/Frameworks/$(basename "$framework")"
done
/usr/bin/codesign --force --deep --sign - "$app"
/usr/bin/codesign --verify --deep "$app"

python3 - "$app" <<'PY'
import json
import os
import sys
import subprocess
from pathlib import Path

exe = sys.argv[1] + '/Contents/MacOS/WTProfile'
seconds = int(os.environ.get('WT_SOAK_SECONDS', '75'))
if not 6 <= seconds <= 100:
    raise SystemExit('WT_SOAK_SECONDS must be 6–100')
if 'WT_SOAK_ROUTE' in os.environ:
    routes = [os.environ['WT_SOAK_ROUTE']]
else:
    routes = ['legacy', 'worker']
repeat = int(os.environ.get('WT_SOAK_REPEAT', '1'))
if not 1 <= repeat <= 3:
    raise SystemExit('WT_SOAK_REPEAT must be 1–3')
sequence = [(route, os.environ.get('WT_SOAK_PROBES', '0'))
            for index in range(repeat)
            for route in (routes if index % 2 == 0 else list(reversed(routes)))]
if os.environ.get('WT_SOAK_DIAGNOSTIC_PASS') == '1':
    sequence.extend([('legacy', '1'), ('worker', '1')])
matrix = os.environ.get('WT_SOAK_GLYPH_MATRIX') == '1'
cases = [(route, probes, '', os.environ.get('WT_SOAK_KEY', 'default'), '')
         for route, probes in sequence]
if os.environ.get('WT_SOAK_NORMALIZED_TRACE') == '1':
    cases = [('worker', probes, cell, 'default', cycle)
             for probes, cell, cycle in [
                ('1', 'warm-changing', '20992'),
                ('1', 'changing-fixed', '20992'),
                ('1', 'changing-changing', '20992'),
                ('1', 'changing-changing', '8192'),
                ('0', 'changing-changing', '20992'),
                ('0', 'changing-changing', '8192'),
             ]]
elif matrix:
    selected = ['warm-fixed', 'warm-changing', 'changing-fixed', 'changing-changing']
    cases = [('worker', '1', cell, 'old', '') for cell in selected]
    if os.environ.get('WT_SOAK_KEY_COMPARE') == '1':
        cases.extend(('worker','0',cell,key,'')
                     for cell in ['warm-changing', 'changing-changing']
                     for key in ['old','normalized','normalized','old'])
elif os.environ.get('WT_SOAK_KEY_COMPARE_ORIGINAL') == '1':
    cases = [('worker', '0', '', key, '') for key in ['old','default','default','old']]
for index, (route, probes, cell, key, cycle) in enumerate(cases):
    if route not in ('legacy', 'worker'):
        raise SystemExit('WT_SOAK_ROUTE must be legacy or worker')
    if key not in ('old', 'normalized', 'default'):
        raise SystemExit('WT_SOAK_KEY must be old, normalized, or default')
    print('START_CASE', route, 'diagnostic='+probes, cell, key, cycle, flush=True)
    env = dict(os.environ, WT_SOAK_SECONDS=str(seconds), WT_SOAK_ROUTE=route,
               WT_SOAK_PROBES=probes)
    if key == 'default':
        env.pop('WT_SOAK_KEY', None)
    else:
        env['WT_SOAK_KEY'] = key
    if cell:
        env['WT_SOAK_GLYPH_CASE'] = cell
    elif os.environ.get('WT_SOAK_KEY_COMPARE_ORIGINAL') == '1':
        env.pop('WT_SOAK_GLYPH_CASE', None)
    if cycle:
        env['WT_SOAK_GLYPH_CYCLE'] = cycle
    result = Path(sys.argv[1]).parent / f'case-{index}.json'
    env['WT_SOAK_RESULT_PATH'] = str(result)
    p = subprocess.run([exe], env=env, timeout=seconds + 30)
    print('EXIT_CASE', route, p.returncode, flush=True)
    if p.returncode:
        raise SystemExit(p.returncode)
    if not result.is_file():
        raise SystemExit('Native case exited before recording measurements; remaining cases cancelled')
    print('WT_NATIVE_PROFILE ' + json.dumps(json.loads(result.read_text())), flush=True)
PY
