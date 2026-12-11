# `default` pipes `just --list` through a small stock-perl filter that clips long recipe
# docs to your terminal width (…) instead of wrapping. Self-contained — no external files;
# falls back to plain `just --list` where perl is absent. Edit the recipes below, not this.
# List available recipes
default:
    @if command -v perl >/dev/null 2>&1; then just --color always --list | perl -CS -Mutf8 -lpe 'BEGIN{($w)=`stty size 2>/dev/null </dev/tty`=~/ (\d+)/; $w||=100; $col=(-t STDOUT && !exists $ENV{NO_COLOR})} s/\e\[[0-9;]*m//g unless $col; (my $v=$_)=~s/\e\[[0-9;]*m//g; if(length($v)>$w){my($o,$n)=("",0); while(length && $n<$w-1){ if($col && s/^(\e\[[0-9;]*m)//){$o.=$1}else{s/^(.)//;$o.=$1;$n++} } $_=$o."…".($col?"\e[0m":"")}'; else just --list; fi

# Run the unit tests
test:
    swift test

# Pre-merge gate: lint the installer, build everything, run the tests, check the README's shortcut table
gate:
    shellcheck install.sh
    swift build
    swift test
    @just shortcuts-check

# Fail when README.md's shortcut table differs from the one the command registry prints
shortcuts-check:
    #!/usr/bin/env bash
    set -euo pipefail
    bin=$(swift build --show-bin-path)
    readme=$(awk '/^\| Action \| Shortcut \|$/ {t=1} t && !/^\|/ {exit} t' README.md)
    if ! diff -u --label README.md --label 'Jot --print-shortcuts' <(printf '%s\n' "$readme") <("$bin/Jot" --print-shortcuts); then
        echo "README.md's shortcut table is out of date: paste in the output of \`$bin/Jot --print-shortcuts\`" >&2
        exit 1
    fi

app := "build/jot.app"
info_plist := "Support/Info.plist"

# Render Support/AppIcon.icns and the README's icon.png from the Support/icon.svg master
icons:
    plate icon --icns Support/AppIcon.icns --png 256:Support/icon.png Support/icon.svg

# Build build/jot.app (version from VERSION, Sparkle embedded; signed with APPLE_SIGNING_IDENTITY, else the keychain's Developer ID, else ad-hoc)
bundle:
    #!/usr/bin/env bash
    set -euo pipefail
    swift build -c release --product Jot
    bin=$(swift build -c release --show-bin-path)
    rm -rf {{app}}
    mkdir -p {{app}}/Contents/MacOS {{app}}/Contents/Resources {{app}}/Contents/Frameworks
    cp "$bin/Jot" {{app}}/Contents/MacOS/Jot
    cp Support/AppIcon.icns {{app}}/Contents/Resources/AppIcon.icns
    install_name_tool -add_rpath @executable_path/../Frameworks {{app}}/Contents/MacOS/Jot
    ditto "$bin/Sparkle.framework" {{app}}/Contents/Frameworks/Sparkle.framework
    cp {{info_plist}} {{app}}/Contents/Info.plist
    plutil -replace CFBundleShortVersionString -string "$(cat VERSION)" {{app}}/Contents/Info.plist
    plutil -replace CFBundleVersion -string "$(cat VERSION)" {{app}}/Contents/Info.plist
    # Inside-out: each nested Sparkle helper before the framework, the framework before the app.
    # Unset APPLE_SIGNING_IDENTITY → this Mac's Developer ID when the keychain has one: its designated
    # requirement is bundle id + team, stable across builds, so privacy grants survive a rebuild.
    # An ad-hoc signature's is the cdhash — every rebuild is a new app to TCC.
    identity=${APPLE_SIGNING_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Developer ID Application: /&&!f{print $2;f=1}' || true)}
    ts=--timestamp; [ -n "${APPLE_SIGNING_IDENTITY:-}" ] || ts=--timestamp=none
    if [ -n "$identity" ]; then
        sign=(codesign --force --options runtime "$ts" --sign "$identity")
    else
        sign=(codesign --force --sign -)
    fi
    sparkle={{app}}/Contents/Frameworks/Sparkle.framework
    "${sign[@]}" "$sparkle/Versions/B/XPCServices/Installer.xpc"
    "${sign[@]}" --preserve-metadata=entitlements "$sparkle/Versions/B/XPCServices/Downloader.xpc"
    "${sign[@]}" "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app" "$sparkle"
    "${sign[@]}" {{app}}

# Print the directory holding Sparkle's sign_update and generate_keys (resolving packages first)
sparkle-bin:
    @swift package resolve >/dev/null
    @echo "{{justfile_directory()}}/.build/artifacts/sparkle/Sparkle/bin"

# Build and launch the local bundle
run: bundle quit
    @just launch {{app}}

# Install to /Applications and launch
install: bundle quit
    rm -rf /Applications/jot.app
    cp -R {{app}} /Applications/jot.app
    @# the commit this build came from, with -dirty for uncommitted changes
    xattr -w com.lockyc.build-commit "$(git rev-parse HEAD)$([ -n "$(git status --porcelain)" ] && echo -dirty)" /Applications/jot.app
    @just launch /Applications/jot.app

# Quits any running Jot, force-killing one still alive after 3s.
[private]
quit:
    #!/usr/bin/env bash
    killall Jot 2>/dev/null || exit 0
    for _ in {1..30}; do pgrep -x Jot >/dev/null || exit 0; sleep 0.1; done
    killall -9 Jot 2>/dev/null
    while pgrep -x Jot >/dev/null; do sleep 0.1; done

# Opens the app at `path` in the background (no focus, no panel until the hotkey), retrying for
# up to 5s: LaunchServices keeps a quit Jot on its books briefly after the process is gone, and
# `open` fails with error -600 until it lets go.
[private]
launch path:
    #!/usr/bin/env bash
    for _ in {1..20}; do open -g -j "{{path}}" --args --background 2>/dev/null && exit 0; sleep 0.25; done
    open -g -j "{{path}}" --args --background
