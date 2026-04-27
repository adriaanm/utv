# utv — YouTube viewer with ad blocking (macOS)

# Update submodules to latest upstream + copy scriptlet bundle
sync:
    ./scripts/sync-ubo.sh --update

# Vendor WebKit headers from the iOS SDK for the tvOS bridge.
# tvOS SDK ships no public WebKit headers; iOS SDK has the same WebKit binary surface.
# Re-run after every Xcode update. See docs/tvos-port.md.
sync-webkit-headers:
    #!/usr/bin/env bash
    set -euo pipefail
    sdk=$(xcrun --sdk iphoneos --show-sdk-path)
    src="$sdk/System/Library/Frameworks/WebKit.framework/Headers"
    dst="Sources/VendoredWebKit/include/WebKit"
    if [ ! -d "$src" ]; then
        echo "iOS SDK WebKit headers not found at $src" >&2
        echo "Install Xcode, then: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" >&2
        exit 1
    fi
    rm -rf "$dst" && mkdir -p "$dst"
    cp "$src/"*.h "$dst/"
    count=$(ls -1 "$dst" | wc -l | tr -d ' ')
    # iOS WebKit headers reference UIKit types that are unavailable on tvOS
    # (UIEventButtonMask, UIEditMenuInteractionAnimating). We never use those
    # WebKit APIs from utv, so strip the offending declarations after sync so
    # the WebKit clang module compiles for tvOS.
    sed -i '' '/UIEventButtonMask /d' "$dst/WKNavigationAction.h"
    sed -i '' '/UIEditMenuInteractionAnimating/d' "$dst/WKUIDelegate.h"
    echo "Vendored $count WebKit headers from $sdk"
    echo "  destination: $dst"
    echo "  patched: stripped tvOS-incompatible UIKit references in WKNavigationAction.h, WKUIDelegate.h"

# Build the app (debug)
build: _ensure-resources
    swift build

# Build for tvOS (debug). Personal-sideload only — uses vendored WebKit headers.
build-tv: _ensure-resources
    #!/usr/bin/env bash
    set -euo pipefail
    if [ ! -d Sources/VendoredWebKit/include/WebKit ]; then
        echo "Vendored WebKit headers missing — run 'just sync-webkit-headers' first." >&2
        exit 1
    fi
    sdk=$(xcrun --sdk appletvos --show-sdk-path)
    swift build --triple arm64-apple-tvos17.0 --sdk "$sdk"

# Regenerate tvos/utv-tv.xcodeproj from project.yml (XcodeGen).
gen-tv:
    cd tvos && xcodegen generate

# Build a Release tvOS .app via xcodebuild + XcodeGen project.
bundle-tv: _ensure-resources gen-tv
    #!/usr/bin/env bash
    set -euo pipefail
    if [ ! -d Sources/VendoredWebKit/include/WebKit ]; then
        echo "Vendored WebKit headers missing — run 'just sync-webkit-headers' first." >&2
        exit 1
    fi
    xcodebuild \
        -project tvos/utv-tv.xcodeproj \
        -scheme utv-tv \
        -configuration Release \
        -sdk appletvos \
        -destination 'generic/platform=tvOS' \
        -derivedDataPath .build/tvos-dd \
        CODE_SIGNING_ALLOWED=NO \
        build

# Build, sign, and sideload utv to the single paired Apple TV.
deploy-tv: _ensure-resources gen-tv
    ./scripts/deploy-tv.sh

# Launch utv on the paired Apple TV. Requires $TV_DEVICE_ID (set in .envrc).
launch-tv:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${TV_DEVICE_ID:?TV_DEVICE_ID not set — see .envrc}"
    xcrun devicectl device process launch \
        --device "$TV_DEVICE_ID" \
        com.utv.tv

# Launch utv on the Apple TV with --console (streams stdout/stderr until process exits).
launch-tv-console:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${TV_DEVICE_ID:?TV_DEVICE_ID not set — see .envrc}"
    xcrun devicectl device process launch \
        --device "$TV_DEVICE_ID" \
        --console \
        com.utv.tv

# Terminate any running utv process on the Apple TV (best-effort).
kill-tv:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${TV_DEVICE_ID:?TV_DEVICE_ID not set — see .envrc}"
    # `device info processes` lists installed bundles by their on-device path
    # (e.g. /private/var/containers/Bundle/Application/<UUID>/utv.app/utv) —
    # not by bundle id. Match the .app path so the kill actually fires.
    pid=$(xcrun devicectl device info processes --device "$TV_DEVICE_ID" \
        | awk '/utv\.app\/utv/ {print $1; exit}')
    if [ -n "${pid:-}" ]; then
        xcrun devicectl device process signal --device "$TV_DEVICE_ID" --signal SIGKILL --pid "$pid"
        echo "Killed utv (pid $pid)"
    else
        echo "utv not running"
    fi

# Tail recent crash/launch logs for utv from the Apple TV.
logs-tv:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${TV_DEVICE_ID:?TV_DEVICE_ID not set — see .envrc}"
    out=$(mktemp -d)
    xcrun devicectl device diagnostics fetchLogs \
        --device "$TV_DEVICE_ID" \
        --output "$out" >/dev/null
    echo "Logs at $out"
    find "$out" -name '*utv*' -o -name '*crash*' 2>/dev/null | head -20

# Full iteration loop: deploy fresh build, then launch with console output.
iterate-tv: deploy-tv launch-tv-console


# Capture a probe session: deploy + launch with console, tee to .build/tv-console.log.
# Stop with Ctrl-C; then `just probe-grep` to extract just the YTProbe payloads
# and rejoin them. See docs/tvos-yt-api-probe.md.
probe-tv: deploy-tv
    #!/usr/bin/env bash
    set -euo pipefail
    : "${TV_DEVICE_ID:?TV_DEVICE_ID not set — see .envrc}"
    mkdir -p .build
    out=.build/tv-console.log
    echo "Streaming console to $out — Ctrl-C to stop, then run 'just probe-grep'."
    xcrun devicectl device process launch \
        --device "$TV_DEVICE_ID" \
        --console \
        com.utv.tv 2>&1 | tee "$out"

# Extract YTProbe payloads from the most recent probe-tv session and rejoin
# the chunked JSON blobs. Output: .build/probes/probe.<id>.json per snapshot,
# plus a pretty-printed *.pretty.json next to each if jq is available.
probe-grep:
    #!/usr/bin/env bash
    set -euo pipefail
    log=.build/tv-console.log
    if [ ! -f "$log" ]; then
        echo "$log not found — run 'just probe-tv' first." >&2
        exit 1
    fi
    out=.build/probes
    rm -rf "$out" && mkdir -p "$out"
    # Lines look like:  ... [YTProbe NNNN MM/TT] <chunk>
    OUT_DIR="$out" perl -ne '
        s/\r?\n?$//;       # devicectl --console writes \r\n; strip both before capture
        if (/\[YTProbe (\d{4}) (\d+)\/(\d+)\] (.*)$/) {
            $buf{$1}->[$2 - 1] = $4;
        }
        END {
            my $dir = $ENV{OUT_DIR};
            for my $id (sort keys %buf) {
                open my $fh, ">", "$dir/probe.$id.json" or die $!;
                print $fh join("", grep { defined } @{$buf{$id}});
                close $fh;
            }
        }
    ' "$log"
    if command -v jq >/dev/null 2>&1; then
        for f in "$out"/probe.*.json; do
            [ -f "$f" ] || continue
            jq . "$f" > "${f%.json}.pretty.json" 2>/dev/null || true
        done
    fi
    count=$(ls -1 "$out"/probe.[0-9]*.json 2>/dev/null | grep -v '\.pretty\.json$' | wc -l | tr -d ' ')
    echo "Reassembled $count probe payload(s) into $out/"
    ls -lh "$out" 2>/dev/null || true

# Build and assemble + launch .app bundle
run: build
    ./scripts/bundle-app.sh
    open .build/utv.app

# Ensure submodules are initialised and scriptlets are in place (no network if already done)
_ensure-resources:
    ./scripts/sync-ubo.sh

# Build release .app bundle into .build/utv.app
build-release: _ensure-resources
    #!/usr/bin/env bash
    set -euo pipefail
    swift build -c release
    ./scripts/bundle-app.sh release

# Build release and install to /Applications
install: build-release
    #!/usr/bin/env bash
    set -euo pipefail
    rm -rf /Applications/utv.app
    cp -R .build/utv.app /Applications/utv.app
    xattr -cr /Applications/utv.app
    echo "Installed to /Applications/utv.app"

# Clean build artifacts
clean:
    swift package clean

# Show YouTube-relevant filter changes since last submodule update
diff-filters:
    #!/usr/bin/env bash
    set -euo pipefail
    cd third_party/uAssets
    YT='youtube\.com|youtube-nocookie\.com|youtubei\.googleapis\.com|googlevideo\.com|ytimg\.com'
    echo "==> YouTube-relevant changes in uAssets filters:"
    git diff HEAD@{1}..HEAD -- filters/ | grep -E "^[+-].*($YT)" | head -80 || echo "  (no YouTube-related changes)"
    echo ""
    echo "==> Changed filter files:"
    git diff HEAD@{1}..HEAD --stat -- filters/ || echo "  (no changes)"

# Show current scriptlet bundle version and size
adblock-status:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "==> Scriptlet bundle:"
    ls -lh Sources/utvCore/Resources/ubo-scriptlets.js 2>/dev/null || echo "  NOT FOUND — run 'just sync'"
    echo ""
    echo "==> Content rules:"
    jq length Sources/utvCore/Resources/content-rules.json 2>/dev/null && echo "  rules in content-rules.json" || echo "  NOT FOUND"
    echo ""
    echo "==> Submodule versions:"
    git submodule status --cached | sed 's/^/  /'
