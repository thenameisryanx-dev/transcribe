#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

# Uses only macOS built-in tools (grep/perl) so the check runs without extra installs.
has() { grep -Eq -- "$1" "$2"; }
has_fixed() { grep -Fq -- "$1" "$2"; }
# A bare `! cmd` never trips `set -e`, so negative checks need their own helpers.
lacks() { ! grep -Eq -- "$1" "$2"; }
lacks_fixed() { ! grep -Fq -- "$1" "$2"; }

BUILD_DIR="$("$ROOT_DIR/scripts/swift_build_dir.sh" "$ROOT_DIR")"

# The Swift tests use the pinned ffmpeg in vendor/ffmpeg (downloaded and checked against its
# checksums by scripts/ensure_dev_media_tools.sh; it isn't kept in git).
scripts/ensure_dev_media_tools.sh
# The build compiles MLX's Metal shaders (the Listen pane's speech models), which needs Xcode's Metal Toolchain.
scripts/ensure_metal_toolchain.sh

echo "[1/4] Building Swift app..."
# Quiet when it builds; on a failure, show the compiler's errors (on GitHub they were the only clue, and were hidden).
if ! SWIFT_BUILD_OUTPUT="$(swift build --scratch-path "$BUILD_DIR" 2>&1)"; then
  BUILD_ERRORS="$(print -r -- "$SWIFT_BUILD_OUTPUT" | grep -E 'error: |Killed|signal [0-9]|ld: ' | grep -vE 'ld: warning|-frontend ' | cut -c1-400 | tail -80 || true)"
  # Nothing matched (a crash with no message): show the end of the output instead.
  print -r -- "${BUILD_ERRORS:-$(print -r -- "$SWIFT_BUILD_OUTPUT" | cut -c1-400 | tail -40)}"
  exit 1
fi

# Core features (sidebar panes, run history, default output folder, model options, clear draft)
# are checked by Tests/LectureTranscribeNativeTests/CoreFeaturesTests.swift.
echo "[2/4] Running Swift unit tests..."
# Quiet when the tests pass; on a failure, show which tests failed and why (without the linker's warnings).
if ! SWIFT_TEST_OUTPUT="$(swift test --scratch-path "$BUILD_DIR" 2>&1)"; then
  # A crash ends the run without a failed test, so its message and the last suite started are shown too.
  print -r -- "$SWIFT_TEST_OUTPUT" | grep -E ': error: |^error: |failed \(|Executed [0-9]+ tests?|Fatal error|fatal error|Exited with|signal|libc\+\+abi|MLX error|\[METAL\]' | grep -v 'ld: warning' | tail -80
  print -r -- "$SWIFT_TEST_OUTPUT" | grep -E "^Test (Suite|Case) '.*' started" | tail -2
  exit 1
fi

echo "[3/4] Verifying UI wiring..."
# Sidebar panes opening, the Runs list and the toolbar's model menu are tested by drawing the real window
# (Tests/LectureTranscribeNativeTests/PaneRenderingTests.swift). Controls inside a pane aren't visible to those
# tests, so these check that each control's label is still somewhere in the app: moving or restyling a control
# keeps them passing, deleting it fails them.
APP_SOURCES=Sources/LectureTranscribeNative
in_app() { grep -rFq -- "$1" "$APP_SOURCES"; }
not_in_app() { ! grep -rFq -- "$1" "$APP_SOURCES"; }
in_app '"Start Transcribing"'
in_app '"Clear Draft"'
in_app 'This clears the selected audio file, progress, and run log. It does not remove any run history.'
in_app '"Open Output Folder"'
in_app '"Change Folder…"'
in_app '"About"'
in_app 'Unavailable for'
# The How-To guide opens when asked for, and update checks run on launch.
in_app 'handleHowToGuideRequestIfNeeded()'
in_app 'await updateChecker.checkOnLaunch()'
# Updates install in place (download, swap the app once it quits, reopen), with manual Download as the fallback.
in_app '"Install and Relaunch"'
in_app 'updateChecker.installUpdate()'
in_app 'updateChecker.openDownload()'
# Tracks exports one track as a file, from its row and from File ▸ Export Track.
in_app 'editor.chooseExportLocation(for: track)'
in_app 'Menu("Export Track")'
# Tracks combines two or more audio tracks into one new track.
in_app '"Combine Tracks…"'
in_app 'editor.addCombinedAudioTrack(from: chosen, name: name, keepingSources: keepSources)'
# Tracks deletes a track from its row, and restores deleted ones.
in_app 'editor.deleteTrack(track.id)'
in_app 'editor.restoreDeletedTracks(kind)'
# Listen reads text aloud: clicking a word jumps there, and Edit Text goes back to editing.
in_app 'onClickLocation: model.jump(toLocation:)'
in_app 'Button("Edit Text", action: model.editText)'
# Play makes the speech first, with progress and a Cancel button, and the reader opens once it's made.
in_app 'Button("Cancel", action: model.cancelPreparing)'
in_app 'Picker("Sentences at Once", selection: $model.sentencesAtOnce)'
# Until the voice is downloaded, Listen offers Download Voice (with progress, Cancel and Try Again) instead of Play.
in_app 'VoiceSetupBar(model: model)'
in_app 'Button("Download Voice", action: model.downloadVoice)'
in_app 'Button("Cancel", action: model.cancelVoiceDownload)'
in_app 'Button("Try Again", action: model.downloadVoice)'
# Listen reads with Qwen3-TTS only, from the copy in Sources/Qwen3TTSLocal whose batching works.
not_in_app 'KokoroSynthesizer'
in_app 'synthesizeVoiceBatch('
in_app 'ListenSettingsSection(model: viewModel.listen)'
# Removed on purpose; must not come back.
not_in_app '.disabled(!viewModel.canOpenOutputFolder)'
not_in_app 'canCreateNewTranscript'
# The minimum width belongs to RootView's pane, not the whole window: a window-wide one pushed the sidebar button
# into a toolbar overflow menu while the sidebar slid open.
not_in_app 'minWidth: 1120'
# The Transcribe pane uses Clear Draft, not a New Transcription button; File ▸ New Transcription (⌘N) stays.
lacks_fixed '"New Transcription"' Sources/LectureTranscribeNative/TranscribePaneView.swift
in_app 'Button("New Transcription")'
# The app is all Swift: no Python backend to run, bundle or keep in step.
[[ ! -e transcribe_backend.py && ! -e Sources/LectureTranscribeNative/Resources/python ]]
not_in_app 'TRANSCRIBE_PYTHON'
grep -Eq '^[0-9]+(\.[0-9]+)*$' VERSION
has_fixed '<string>$APP_VERSION</string>' build_macos_dmg.sh
# Installed copies (named Lecture Transcribe before 1.7.0) find the update's app by its bundle ID, so it never changes.
has_fixed 'BUNDLE_ID="com.ryanxu.lecturetranscribe"' build_macos_dmg.sh
has_fixed 'APP_NAME="Hearsay"' build_macos_dmg.sh

echo "[4/4] Verifying launcher entry point..."
LAUNCHER="Open Hearsay.command"
[[ -f "$LAUNCHER" ]]
[[ -x "$LAUNCHER" ]]
[[ ! -e "Open Lecture Transcribe Native.command" ]]
[[ ! -e "Open Lecture Transcribe.command" ]]
[[ -f "scripts/ensure_dev_media_tools.sh" ]]
[[ -x "scripts/swift_build_dir.sh" ]]
zsh -n "scripts/swift_build_dir.sh"
[[ "$(scripts/swift_build_dir.sh "$ROOT_DIR")" != "$ROOT_DIR"/* ]]
zsh -n "$LAUNCHER"
zsh -n "scripts/ensure_dev_media_tools.sh"
has_fixed 'PROJECT_DIR="${0:A:h}"' "$LAUNCHER"
lacks '/Users/[^/]+/' "$LAUNCHER"
has_fixed 'DEV_MEDIA_SETUP=' "$LAUNCHER"
has_fixed '"$DEV_MEDIA_SETUP"' "$LAUNCHER"
# The build compiles MLX's Metal shaders, so the launcher makes sure the Metal Toolchain is installed first.
zsh -n "scripts/ensure_metal_toolchain.sh"
has_fixed '"$PROJECT_DIR/scripts/ensure_metal_toolchain.sh"' "$LAUNCHER"
# The toolchain's mount path changes on remount (e.g. a restart); a cached build description naming the old mount
# is dropped so the build doesn't try to run a Metal compiler that's gone, and one without a stale mount is kept.
METAL_CHECK_DIR="$(mktemp -d)"
mkdir -p "$METAL_CHECK_DIR/stale/out/Intermediates.noindex/XCBuildData/a.xcbuilddata" \
  "$METAL_CHECK_DIR/current/out/Intermediates.noindex/XCBuildData/a.xcbuilddata"
print -r -- '"/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v0.0.0.0.Gone00/Metal.xctoolchain/usr/bin/metal"' \
  > "$METAL_CHECK_DIR/stale/out/Intermediates.noindex/XCBuildData/a.xcbuilddata/manifest.json"
print -r -- '{}' > "$METAL_CHECK_DIR/current/out/Intermediates.noindex/XCBuildData/a.xcbuilddata/manifest.json"
TRANSCRIBE_BUILD_DIR="$METAL_CHECK_DIR/stale" scripts/ensure_metal_toolchain.sh >/dev/null
TRANSCRIBE_BUILD_DIR="$METAL_CHECK_DIR/current" scripts/ensure_metal_toolchain.sh >/dev/null
[[ ! -e "$METAL_CHECK_DIR/stale/out/Intermediates.noindex/XCBuildData" ]]
[[ -f "$METAL_CHECK_DIR/current/out/Intermediates.noindex/XCBuildData/a.xcbuilddata/manifest.json" ]]
rm -rf -- "$METAL_CHECK_DIR"
lacks 'python|\.venv' "$LAUNCHER"
has_fixed 'export FFMPEG_BIN="$PROJECT_DIR/vendor/ffmpeg/$(uname -m)/ffmpeg"' "$LAUNCHER"
has_fixed 'export FFPROBE_BIN="$PROJECT_DIR/vendor/ffmpeg/$(uname -m)/ffprobe"' "$LAUNCHER"
has_fixed 'BUILD_DIR="$("$PROJECT_DIR/scripts/swift_build_dir.sh" "$PROJECT_DIR")"' "$LAUNCHER"
has_fixed 'exec /usr/bin/env swift run --package-path "$PROJECT_DIR" --scratch-path "$BUILD_DIR" LectureTranscribeNative "$@"' "$LAUNCHER"
lacks_fixed 'TRANSCRIBE_PREFER_SOURCE=0 TRANSCRIBE_PREFER_DEV_BINARY=0 exec' "$LAUNCHER"
# The built app starts the Swift program directly, not a shell script, and ships only the pinned ffmpeg.
bash -n build_macos_dmg.sh
has_fixed '<string>$NATIVE_BINARY_NAME</string>' build_macos_dmg.sh
lacks_fixed 'Contents/MacOS/launcher' build_macos_dmg.sh
lacks '[Pp]ython' build_macos_dmg.sh
has_fixed '"$PROJECT_DIR/scripts/ensure_dev_media_tools.sh"' build_macos_dmg.sh
# The app ships MLX's compiled Metal shaders, without which the Listen pane's voice can't run.
has_fixed '"$PROJECT_DIR/scripts/ensure_metal_toolchain.sh"' build_macos_dmg.sh
has_fixed 'mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib' build_macos_dmg.sh
lacks 'homebrew|brew install ffmpeg|command -v ffmpeg' build_macos_dmg.sh
lacks 'homebrew|brew install ffmpeg|command -v ffmpeg' scripts/ensure_dev_media_tools.sh
git ls-files --error-unmatch vendor >/dev/null 2>&1 && { echo "vendor/ffmpeg must not be tracked in git"; exit 1; }
if [[ -d "Hearsay.app" ]]; then
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "Hearsay.app/Contents/Info.plist")" == "LectureTranscribeNative" ]]
  [[ ! -e "Hearsay.app/Contents/MacOS/launcher" ]]
fi

echo "Regression checks passed."
