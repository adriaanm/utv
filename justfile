# utv — YouTube viewer with ad blocking (macOS + tvOS)

# Update submodules and copy scriptlet bundle into app Resources
sync:
    ./scripts/sync-ubo.sh

# Generate Xcode project from project.yml
generate:
    cd utv && xcodegen generate

# Build the app (debug)
build:
    xcodebuild -project utv/utv.xcodeproj -scheme utv -configuration Debug build

# Build and run
run: build
    open "$(xcodebuild -project utv/utv.xcodeproj -scheme utv -configuration Debug -showBuildSettings 2>/dev/null | grep ' BUILT_PRODUCTS_DIR' | awk '{print $3}')/utv.app"

# Build iOS app (debug)
build-ios:
    xcodebuild -project utv/utv.xcodeproj -scheme utv-ios -configuration Debug -destination generic/platform=iOS -allowProvisioningUpdates build

# Build tvOS app (debug, simulator)
build-tv:
    xcodebuild -project utv/utv.xcodeproj -scheme utv-tv -configuration Debug -destination 'platform=tvOS Simulator,name=Apple TV' build

# Build release and install to /Applications
install:
    #!/usr/bin/env bash
    set -euo pipefail
    xcodebuild -project utv/utv.xcodeproj -scheme utv -configuration Release build
    BUILT=$(xcodebuild -project utv/utv.xcodeproj -scheme utv -configuration Release -showBuildSettings 2>/dev/null | grep ' BUILT_PRODUCTS_DIR' | awk '{print $3}')
    rm -rf /Applications/utv.app
    cp -R "$BUILT/utv.app" /Applications/utv.app
    xattr -cr /Applications/utv.app
    echo "Installed to /Applications/utv.app"

# Build release .app and package as a .tar.gz for sharing
package:
    #!/usr/bin/env bash
    set -euo pipefail
    xcodebuild -project utv/utv.xcodeproj -scheme utv -configuration Release build
    BUILT=$(xcodebuild -project utv/utv.xcodeproj -scheme utv -configuration Release -showBuildSettings 2>/dev/null | grep ' BUILT_PRODUCTS_DIR' | awk '{print $3}')
    STAGING=$(mktemp -d)
    cp -R "$BUILT/utv.app" "$STAGING/"
    cp scripts/install-utv.sh "$STAGING/"
    cd "$STAGING"
    tar czf utv.tar.gz utv.app install-utv.sh
    mv utv.tar.gz "{{justfile_directory()}}/"
    rm -rf "$STAGING"
    echo "Created utv.tar.gz — transfer to target Mac and run:"
    echo "  tar xzf utv.tar.gz && ./install-utv.sh"

# Clean build artifacts
clean:
    xcodebuild -project utv/utv.xcodeproj -scheme utv clean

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
    ls -lh utv/utv/Resources/ubo-scriptlets.js 2>/dev/null || echo "  NOT FOUND — run 'just sync'"
    echo ""
    echo "==> Content rules:"
    jq length utv/utv/Resources/content-rules.json 2>/dev/null && echo "  rules in content-rules.json" || echo "  NOT FOUND"
    echo ""
    echo "==> Submodule versions:"
    git submodule status --cached | sed 's/^/  /'

# Build, sign, and install tvOS app on a paired Apple TV
deploy-tv:
    #!/usr/bin/env bash
    set -euo pipefail

    # --- Find paired Apple TV ---
    DEVICE_JSON=$(mktemp /tmp/utv-devices-XXXXXX.json)
    trap "rm -f $DEVICE_JSON" EXIT

    xcrun devicectl list devices --json-output "$DEVICE_JSON" >/dev/null 2>&1

    DEVICE_INFO=$(python3 - "$DEVICE_JSON" << 'PYEOF'
    import json, sys, re

    data = json.load(open(sys.argv[1]))
    devices = data.get("result", {}).get("devices", [])

    paired_tvs = [
        d for d in devices
        if d.get("hardwareProperties", {}).get("deviceType") == "appleTV"
        and d.get("connectionProperties", {}).get("pairingState") == "paired"
    ]

    if len(paired_tvs) == 0:
        print("Error: No paired Apple TV found.", file=sys.stderr)
        print("Make sure your Apple TV is on and has been paired via Xcode.", file=sys.stderr)
        sys.exit(1)

    if len(paired_tvs) > 1:
        names = [d.get("deviceProperties", {}).get("name", "Unknown") for d in paired_tvs]
        print(f"Error: {len(paired_tvs)} Apple TVs paired: {', '.join(names)}", file=sys.stderr)
        print("Turn off all but one before deploying.", file=sys.stderr)
        sys.exit(1)

    tv = paired_tvs[0]
    name = tv.get("deviceProperties", {}).get("name", "Unknown")
    hostnames = tv.get("connectionProperties", {}).get("potentialHostnames", [])

    udid = None
    for h in hostnames:
        m = re.match(r'^([0-9A-Fa-f]{8}-[0-9A-Fa-f]{16})\.coredevice\.local$', h)
        if m:
            udid = m.group(1)
            break

    if not udid:
        print("Error: Could not find device UDID in devicectl output.", file=sys.stderr)
        sys.exit(1)

    print(f"{udid}\t{name}")
    PYEOF
    ) || exit 1

    XCODE_DEVICE_ID=$(echo "$DEVICE_INFO" | cut -f1)
    DEVICE_NAME=$(echo "$DEVICE_INFO" | cut -f2)

    # --- Auto-detect DEVELOPMENT_TEAM ---
    DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM:-}"
    if [ -z "$DEVELOPMENT_TEAM" ]; then
        DEVELOPMENT_TEAM=$(defaults read com.apple.dt.Xcode "IDEProvisioningTeamByIdentifier" 2>/dev/null | grep teamID | head -1 | sed 's/.*= //;s/;//;s/ //g')
    fi
    if [ -z "$DEVELOPMENT_TEAM" ]; then
        echo "Error: Could not auto-detect DEVELOPMENT_TEAM"
        echo "Set it via: DEVELOPMENT_TEAM=XXX just deploy-tv"
        exit 1
    fi

    echo "=== Building utv for Apple TV ==="
    echo "Device:      $DEVICE_NAME ($XCODE_DEVICE_ID)"
    echo "Team:        $DEVELOPMENT_TEAM"
    echo ""

    # --- Build ---
    xcodebuild \
        -project utv/utv.xcodeproj \
        -scheme utv-tv \
        -destination "id=$XCODE_DEVICE_ID" \
        -configuration Release \
        -allowProvisioningUpdates \
        -allowProvisioningDeviceRegistration \
        CODE_SIGN_STYLE=Automatic \
        DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM"

    APP_PATH=$(xcodebuild -project utv/utv.xcodeproj -scheme utv-tv -configuration Release -showBuildSettings 2>/dev/null | grep ' BUILT_PRODUCTS_DIR' | awk '{print $3}')/utv.app
    if [ ! -d "$APP_PATH" ]; then
        echo "Error: Built app not found at $APP_PATH"
        exit 1
    fi

    # --- Install ---
    echo ""
    echo "=== Installing on Apple TV ==="
    xcrun devicectl device install app \
        --device "$XCODE_DEVICE_ID" \
        "$APP_PATH"

    echo ""
    echo "=== Done ==="
    echo "utv installed on $DEVICE_NAME"

# Test stream extraction: resolve a video ID to a stream URL via the local server
test-stream videoID:
    #!/usr/bin/env bash
    set -euo pipefail
    # Try to find the server port from the running app
    PORT=$(lsof -iTCP -sTCP:LISTEN -n -P 2>/dev/null | grep utv | awk '{print $9}' | cut -d: -f2 | head -1)
    if [ -z "$PORT" ]; then
        echo "Error: utv is not running or server not started. Launch the app first."
        exit 1
    fi
    echo "==> Requesting stream for {{videoID}} from localhost:$PORT"
    curl -s "http://localhost:$PORT/stream/{{videoID}}" | python3 -m json.tool
    echo ""
    echo "==> HLS manifest:"
    curl -s "http://localhost:$PORT/hls/{{videoID}}.m3u8" | head -20
