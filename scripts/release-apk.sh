#!/usr/bin/env bash
# Release a new FARMIS APK to Farmis-App/download.
#
# Usage:
#   scripts/release-apk.sh <version> [--notes "..."] [--notes-file path] [--skip-build]
#   scripts/release-apk.sh --test    [--notes "..."] [--notes-file path] [--skip-build]
#
#   <version>     Semantic version, no leading "v" (e.g. 1.0.3)
#   --notes       Inline release notes (default: auto-generated)
#   --notes-file  Read release notes from a file
#   --skip-build  Skip gradle build (use existing app-release.apk + .aab)
#   --test        Build whatever branch farmis-all is on and share it as a GitHub
#                 pre-release. The public download, index.html, version numbers
#                 and Play bundle are left alone.
#   --resume      With --test: carry on after a failed build. Keeps android/ as it
#                 is, so Gradle only runs the steps that had not finished.
#
# Performs, in order:
#   1. Sanity checks (gh auth, paths, tag uniqueness, release signing configured)
#   2. Bumps versionName in farmis-all/app.json, package.json, android build.gradle
#   3. Derives android versionCode from the version (1.7.1 → 10701)
#   4. Builds APK (for Uptodown / direct download) and AAB (for Play) via gradlew
#   5. Uploads APK as v<version> release on Farmis-App/download
#   6. Updates index.html (version label + APK size)
#   7. Prints next-step commands (Play AAB, Uptodown APK, git push)

set -euo pipefail

REPO="Farmis-App/download"

SCRIPT_DIR="$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
LANDING_REPO="$( cd "$SCRIPT_DIR/.." && pwd )"
APP_REPO="$( cd "$LANDING_REPO/../farmis-all" && pwd )"
ANDROID_DIR="$APP_REPO/android"
APK_OUT="$ANDROID_DIR/app/build/outputs/apk/release/app-release.apk"
AAB_OUT="$ANDROID_DIR/app/build/outputs/bundle/release/app-release.aab"
INDEX="$LANDING_REPO/index.html"

usage() {
  sed -n '2,18p' "$0" | sed 's|^# \{0,1\}||'
  exit "${1:-1}"
}

[[ $# -lt 1 ]] && usage
case "$1" in -h|--help) usage 0 ;; esac

TEST_BUILD=0
if [[ "$1" == "--test" ]]; then
  TEST_BUILD=1
  [[ -f "$APP_REPO/app.json" ]] || { echo "Error: $APP_REPO/app.json not found" >&2; exit 1; }
  VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["expo"]["version"])' "$APP_REPO/app.json")"
else
  VERSION="$1"
fi
shift
SKIP_BUILD=0
RESUME=0
NOTES=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --notes)       NOTES="$2"; shift 2 ;;
    --notes-file)  NOTES="$(cat "$2")"; shift 2 ;;
    --skip-build)  SKIP_BUILD=1; shift ;;
    --resume)      RESUME=1; shift ;;
    -h|--help)     usage 0 ;;
    *) echo "Unknown arg: $1" >&2; usage ;;
  esac
done

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Error: version must be semver like 1.0.2 (no leading v)" >&2
  exit 1
fi

if [[ $RESUME -eq 1 ]] && [[ $TEST_BUILD -eq 0 || ! -x "$ANDROID_DIR/gradlew" ]]; then
  echo "Error: --resume needs --test and an android/ folder from an earlier test build" >&2
  exit 1
fi

TAG="v$VERSION"
[[ $TEST_BUILD -eq 1 ]] && TAG="v$VERSION-test.$(date +%Y%m%d-%H%M)"

if [[ -z "$NOTES" && $TEST_BUILD -eq 1 ]]; then
  NOTES="Test build for FARMIS testers only. Please do not share it.

Built from $(git -C "$APP_REPO" rev-parse --abbrev-ref HEAD) at $(git -C "$APP_REPO" rev-parse --short HEAD)."
fi

if [[ -z "$NOTES" ]]; then
  NOTES="FARMIS $TAG — Android APK release.

Install instructions: https://farmis-app.github.io/download/

Built from app version $VERSION."
fi

# --- Sanity checks ---
command -v gh   >/dev/null || { echo "Error: gh CLI not installed" >&2; exit 1; }
command -v python3 >/dev/null || { echo "Error: python3 required" >&2; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "Error: gh not authenticated" >&2; exit 1; }

[[ -f "$APP_REPO/app.json" ]]   || { echo "Error: $APP_REPO/app.json not found" >&2; exit 1; }
[[ -f "$APP_REPO/package.json" ]] || { echo "Error: $APP_REPO/package.json not found" >&2; exit 1; }
[[ $TEST_BUILD -eq 1 || -f "$ANDROID_DIR/app/build.gradle" ]] || { echo "Error: $ANDROID_DIR/app/build.gradle not found" >&2; exit 1; }
[[ -f "$INDEX" ]] || { echo "Error: $INDEX not found" >&2; exit 1; }

if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
  echo "Error: release $TAG already exists on $REPO" >&2
  exit 1
fi

echo "→ Preparing FARMIS $TAG"
echo "  App repo:     $APP_REPO"
echo "  Landing repo: $LANDING_REPO"

# --- Signing pre-flight (run BEFORE version bumps so a fail doesn't dirty the repo) ---
GRADLE_PROPS="${HOME}/.gradle/gradle.properties"
SIGNING_OK=0
if [[ -n "${FARMIS_UPLOAD_STORE_FILE:-}" ]]; then
  SIGNING_OK=1
elif [[ -f "$GRADLE_PROPS" ]] && grep -qE '^[[:space:]]*FARMIS_UPLOAD_STORE_FILE=' "$GRADLE_PROPS"; then
  SIGNING_OK=1
fi
if [[ $SIGNING_OK -eq 0 ]]; then
  echo "Error: release signing not configured." >&2
  echo "  Set FARMIS_UPLOAD_STORE_FILE (and the matching password/alias/key vars)" >&2
  echo "  in $GRADLE_PROPS or your shell env. See RELEASING.md → 'One-time signing setup'." >&2
  exit 1
fi

# Metro gets a fresh TMPDIR per build: the RN gradle plugin hardcodes --reset-cache,
# which races with concurrent writes on Node 22+ in the shared OS tmp metro-cache.
# SENTRY_DISABLE_AUTO_UPLOAD=true skips source-map upload (no auth token configured).
# To enable Sentry uploads, set SENTRY_AUTH_TOKEN in your env and unset this var.
# The template gives Gradle 2 GB, which is not enough to shrink the app with R8.
# Set FARMIS_GRADLE_MEMORY (such as 3g or 6g) to change it.
run_gradle() {
  BUILD_TMPDIR="$(mktemp -d -t farmis-build-XXXXXX)"
  trap 'rm -rf "$BUILD_TMPDIR"' EXIT
  ( cd "$ANDROID_DIR" && env TMPDIR="$BUILD_TMPDIR" SENTRY_DISABLE_AUTO_UPLOAD=true ./gradlew "$@" \
    "-Dorg.gradle.jvmargs=-Xmx${FARMIS_GRADLE_MEMORY:-4g} -XX:MaxMetaspaceSize=1g" )
}

# --- Test build: pre-release only, then stop ---
if [[ $TEST_BUILD -eq 1 ]]; then
  if [[ $SKIP_BUILD -eq 0 && $RESUME -eq 0 ]]; then
    # android/ is generated, so rebuild it from this branch's app.json. Otherwise
    # new native features (such as background audio) are missing from the APK.
    BACKUP="$( cd "$APP_REPO/.." && pwd )/farmis-android-backup"
    echo "→ Regenerating android/ for branch $(git -C "$APP_REPO" rev-parse --abbrev-ref HEAD)"
    PREVIOUS=""
    if [[ -d "$ANDROID_DIR" ]]; then
      PREVIOUS="$BACKUP"
      # Keep the first copy: it is the one that built your last public release.
      [[ -e "$BACKUP" ]] && PREVIOUS="$(mktemp -d -t farmis-android-XXXXXX)/android"
      mv "$ANDROID_DIR" "$PREVIOUS"
    fi
    if ! ( cd "$APP_REPO" && CI=1 npx expo prebuild --platform android --no-install ); then
      echo "Error: expo prebuild failed; restoring the previous android/ folder" >&2
      rm -rf "$ANDROID_DIR"
      [[ -n "$PREVIOUS" ]] && mv "$PREVIOUS" "$ANDROID_DIR"
      exit 1
    fi
    # Tells Gradle where the Android SDK is; prebuild does not create it.
    [[ -n "$PREVIOUS" && -f "$PREVIOUS/local.properties" ]] && cp "$PREVIOUS/local.properties" "$ANDROID_DIR/"
  fi
  if [[ $SKIP_BUILD -eq 0 ]]; then
    echo "→ Building test APK (gradlew assembleRelease) — the first build can take 40 minutes or more..."
    run_gradle assembleRelease || {
      echo "Error: the build failed. Once it is fixed, add --resume to carry on from here." >&2
      exit 1
    }
  fi
  [[ -f "$APK_OUT" ]] || { echo "Error: $APK_OUT not found" >&2; exit 1; }

  TEST_APK="/tmp/farmis-test.apk"
  cp "$APK_OUT" "$TEST_APK"
  echo "→ Creating pre-release $TAG on $REPO"
  gh release create "$TAG" "$TEST_APK" \
    --repo "$REPO" \
    --title "FARMIS $TAG (test build)" \
    --notes "$NOTES" \
    --prerelease

  cat <<EOF

✓ Test build $TAG shared. The public download still serves the last real release.
  Open this on the phone:
  https://github.com/$REPO/releases/download/$TAG/farmis-test.apk

  Or install over USB:
  adb install -r $TEST_APK

  Remove it when testing is finished:
  gh release delete $TAG --repo $REPO --cleanup-tag
EOF
  exit 0
fi

# --- Bump versions ---
CURRENT_VERSION_CODE=$(grep -E '^\s*versionCode\s+[0-9]+' "$ANDROID_DIR/app/build.gradle" | awk '{print $2}' | head -1)
# Derived from the version rather than "current + 1": `expo prebuild` regenerates
# android/ and used to reset the counter to 1, and Android refuses to install an
# update whose code is lower than the installed one.
IFS=. read -r V_MAJOR V_MINOR V_PATCH <<< "$VERSION"
if (( 10#$V_MINOR > 99 || 10#$V_PATCH > 99 )); then
  echo "Error: minor and patch must be 99 or lower to derive a versionCode" >&2
  exit 1
fi
NEW_VERSION_CODE=$(( 10#$V_MAJOR * 10000 + 10#$V_MINOR * 100 + 10#$V_PATCH ))
if (( NEW_VERSION_CODE < CURRENT_VERSION_CODE )); then
  echo "Error: versionCode would drop from $CURRENT_VERSION_CODE to $NEW_VERSION_CODE" >&2
  exit 1
fi

echo "→ Bumping versionName → $VERSION, versionCode $CURRENT_VERSION_CODE → $NEW_VERSION_CODE"

# build.gradle (macOS BSD sed)
sed -i '' -E "s/(versionName[[:space:]]+)\"[^\"]+\"/\1\"$VERSION\"/" "$ANDROID_DIR/app/build.gradle"
sed -i '' -E "s/(versionCode[[:space:]]+)[0-9]+/\1$NEW_VERSION_CODE/" "$ANDROID_DIR/app/build.gradle"

# In-app Settings screen — keep APP_VERSION constant in sync
APP_INFO="$APP_REPO/app/settings/app-info.tsx"
[[ -f "$APP_INFO" ]] && sed -i '' -E "s/(const APP_VERSION = ')[^']+(';)/\1$VERSION\2/" "$APP_INFO"

# app.json + package.json (JSON-safe edits via python)
python3 - "$APP_REPO/app.json" "$VERSION" "$NEW_VERSION_CODE" <<'PYEOF'
import json, sys
path, version, version_code = sys.argv[1], sys.argv[2], int(sys.argv[3])
with open(path) as f:
    data = json.load(f)
if isinstance(data.get("expo"), dict):
    data["expo"]["version"] = version
    # Kept here too so `expo prebuild` writes the right code into build.gradle.
    data["expo"].setdefault("android", {})["versionCode"] = version_code
elif "version" in data:
    data["version"] = version
else:
    raise SystemExit(f"No version key found in {path}")
with open(path, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PYEOF

python3 - "$APP_REPO/package.json" "$VERSION" <<'PYEOF'
import json, sys
path, version = sys.argv[1], sys.argv[2]
with open(path) as f:
    data = json.load(f)
data["version"] = version
with open(path, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PYEOF

# --- Build APK + AAB ---
if [[ $SKIP_BUILD -eq 0 ]]; then
  echo "→ Building release APK + AAB (gradlew assembleRelease bundleRelease) — can take several minutes..."
  run_gradle assembleRelease bundleRelease
else
  echo "→ Skipping build (--skip-build); using existing artifacts"
fi

[[ -f "$APK_OUT" ]] || { echo "Error: $APK_OUT not found" >&2; exit 1; }
[[ -f "$AAB_OUT" ]] || { echo "Error: $AAB_OUT not found" >&2; exit 1; }

TMP_APK="/tmp/farmis.apk"
cp "$APK_OUT" "$TMP_APK"
APK_SIZE_MB=$(( $(stat -f%z "$TMP_APK") / 1024 / 1024 ))
AAB_SIZE_MB=$(( $(stat -f%z "$AAB_OUT") / 1024 / 1024 ))
echo "→ APK ready: $TMP_APK (${APK_SIZE_MB} MB)"
echo "→ AAB ready: $AAB_OUT (${AAB_SIZE_MB} MB) — upload manually to Google Play Console"

# --- Publish release ---
echo "→ Creating release $TAG on $REPO"
gh release create "$TAG" "$TMP_APK" \
  --repo "$REPO" \
  --title "FARMIS $TAG" \
  --notes "$NOTES"

# --- Update landing page ---
# The download button shows a single meta line:
#   <span class="btn-meta">APK &middot; NN MB &middot; vX.Y.Z</span>
# Patterns tolerate arbitrary whitespace around the &middot; separators so a
# minor markup tweak won't silently break the auto-update.
echo "→ Updating $INDEX (APK size + version in btn-meta)"
SIZE_RE='(class="btn-meta">APK[[:space:]]*&middot;[[:space:]]*)[0-9]+([[:space:]]*MB)'
VERSION_RE='(MB[[:space:]]*&middot;[[:space:]]*v)[0-9]+\.[0-9]+\.[0-9]+'

# Fail loudly if the expected markup is gone (e.g. another landing-page redesign),
# rather than silently skipping the update like the pre-redesign patterns did.
grep -Eq "$SIZE_RE" "$INDEX" || {
  echo "Error: APK-size pattern not found in $INDEX — btn-meta markup changed? Update release-apk.sh." >&2
  exit 1
}
grep -Eq "$VERSION_RE" "$INDEX" || {
  echo "Error: version pattern not found in $INDEX — btn-meta markup changed? Update release-apk.sh." >&2
  exit 1
}

sed -i '' -E "s|$SIZE_RE|\1${APK_SIZE_MB}\2|" "$INDEX"
sed -i '' -E "s|$VERSION_RE|\1$VERSION|" "$INDEX"

# Confirm both values actually landed in the same line.
grep -Eq "class=\"btn-meta\">APK[[:space:]]*&middot;[[:space:]]*${APK_SIZE_MB}[[:space:]]*MB[[:space:]]*&middot;[[:space:]]*v${VERSION}<" "$INDEX" \
  || echo "Warning: btn-meta not updated as expected (want: APK &middot; ${APK_SIZE_MB} MB &middot; v${VERSION}) — check $INDEX" >&2

rm -f "$TMP_APK"

cat <<EOF

✓ Release $TAG published
  https://github.com/$REPO/releases/tag/$TAG
  Evergreen URL: https://github.com/$REPO/releases/latest/download/farmis.apk

Next steps for store distribution:

  • Google Play Console — upload the AAB:
      $AAB_OUT
    (Internal testing → closed testing → production. See RELEASING.md.)

  • Uptodown — upload the APK:
      $APK_OUT  (or the GitHub release asset)
    https://en.uptodown.com/android/developers

Commit & push the version bumps and landing page changes:

  # app repo
  git -C "$APP_REPO" add app.json package.json app/settings/app-info.tsx
  git -C "$APP_REPO" commit -m "chore: bump to v$VERSION"
  git -C "$APP_REPO" push

  # landing repo
  git -C "$LANDING_REPO" add index.html
  git -C "$LANDING_REPO" commit -m "release: v$VERSION"
  git -C "$LANDING_REPO" push
EOF
