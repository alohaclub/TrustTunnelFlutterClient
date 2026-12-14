#!/usr/bin/env bash
# Run from a fresh archive checkout: bash build.sh
# Linux / WSL x86_64. Uses the existing JDK and Android SDK.
set -Eeuo pipefail
trap 'printf "\nBuild stopped near line %s. See the error above.\n" "$LINENO" >&2' ERR

die() { printf '%s\n' "$*" >&2; exit 1; }
[[ "$(uname -s):$(uname -m)" == Linux:x86_64 ]] || die 'Run this script in x86_64 Linux or WSL.'
[[ $# == 0 || ( $# == 1 && "$1" == --unsigned-only ) ]] || die 'Usage: bash build.sh [--unsigned-only]'
mode="${1:-}"
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
root="$(pwd -P)"
[[ -f pubspec.yaml && -f android/app/build.gradle ]] || die 'Run build.sh from the extracted full repository.'
for cmd in git java python3 curl tar xz sha256sum; do
    command -v "$cmd" >/dev/null || die "Required in the existing WSL environment: $cmd"
done

sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [[ -z "$sdk" ]]; then
    for candidate in "$HOME/Android/Sdk" "$HOME/android-sdk" /opt/android-sdk /usr/lib/android-sdk; do
        if [[ -d "$candidate/platforms" ]]; then sdk="$candidate"; break; fi
    done
fi
[[ -d "$sdk/platforms" ]] || die 'Set ANDROID_HOME to the existing Linux Android SDK in WSL.'
sdk="$(cd -- "$sdk" && pwd -P)"
# Download missing packages under the checkout; never run sdkmanager on the
# user's SDK. The build SDK view reuses packages that are already installed.
state="$root/.build/trusttunnel-android"
export ANDROID_USER_HOME="$state/android-user"
packages=(platforms/android-34 platforms/android-36 ndk/29.0.14206865 build-tools/35.0.0 platform-tools)
markers=(android.jar android.jar source.properties aapt2 adb)
missing=()
for i in "${!packages[@]}"; do
    [[ -f "$sdk/${packages[i]}/${markers[i]}" ]] || missing+=("$i")
done
if (( ${#missing[@]} )); then
    original_sdk="$sdk"
    downloads="$state/sdk-downloads"
    view="$state/android-sdk"
    mkdir -p -- "$downloads/licenses" "$view" "$ANDROID_USER_HOME"
    if [[ -d "$original_sdk/licenses" ]]; then
        cp -n -- "$original_sdk"/licenses/* "$downloads/licenses/" 2>/dev/null || true
    fi
    install=()
    for i in "${missing[@]}"; do
        if [[ ! -f "$downloads/${packages[i]}/${markers[i]}" ]]; then
            install+=("${packages[i]//\//;}")
        fi
    done
    if (( ${#install[@]} )); then
        manager=''
        for candidate in "$original_sdk"/cmdline-tools/latest/bin/sdkmanager \
                         "$original_sdk"/cmdline-tools/*/bin/sdkmanager \
                         "$original_sdk"/tools/bin/sdkmanager; do
            if [[ -x "$candidate" ]]; then manager="$candidate"; break; fi
        done
        [[ -n "$manager" ]] || manager="$(command -v sdkmanager || true)"
        [[ -n "$manager" ]] || die 'The existing Android environment needs the command-line tool sdkmanager to download missing SDK packages.'
        printf 'Downloading to the project SDK only: %s\n' "${install[*]}"
        # Preserve interactive license prompts; do not accept licenses automatically.
        ANDROID_HOME="$downloads" ANDROID_SDK_ROOT="$downloads" \
            "$manager" --sdk_root="$downloads" --install "${install[@]}"
    fi
    for i in "${!packages[@]}"; do
        package="${packages[i]}"
        from="$original_sdk/$package"
        [[ -f "$from/${markers[i]}" ]] || from="$downloads/$package"
        [[ -f "$from/${markers[i]}" ]] || die "Local SDK installation did not provide $package."
        mkdir -p -- "$(dirname -- "$view/$package")"
        ln -sfnT -- "$from" "$view/$package"
    done
    if [[ -d "$original_sdk/cmdline-tools" ]]; then
        ln -sfnT -- "$original_sdk/cmdline-tools" "$view/cmdline-tools"
    fi
    ln -sfnT -- "$downloads/licenses" "$view/licenses"
    sdk="$view"
fi
if [[ "$mode" != --unsigned-only ]]; then
    command -v keytool >/dev/null || die 'keytool from the JDK is required to sign the APK.'
    tools_dir=''
    while IFS= read -r candidate; do
        if [[ -x "$candidate/apksigner" && -x "$candidate/zipalign" ]]; then tools_dir="$candidate"; break; fi
    done < <(find "$sdk/build-tools" -mindepth 1 -maxdepth 1 -type d | sort -Vr)
    [[ -n "$tools_dir" ]] || die 'The existing Android SDK needs Linux Build-Tools with apksigner and zipalign.'
fi

export ANDROID_HOME="$sdk" ANDROID_SDK_ROOT="$sdk" CI=true
export GRADLE_USER_HOME="$state/gradle" PUB_CACHE="$state/pub"
export TRUSTTUNNEL_ANDROID_MAVEN="$state/maven"
mkdir -p -- "$state" "$GRADLE_USER_HOME/init.d" "$PUB_CACHE"
printf 'android.builder.sdkDownload=false\n' > "$GRADLE_USER_HOME/gradle.properties"
download() { curl --fail --silent --show-error --location --retry 2 --connect-timeout 20 --proto '=https' --proto-redir '=https' "$@"; }

flutter_ver=3.50.3
flutter_sha=2e33e549e2dc61593bad95296ca55da2bae072c2d84e9c010d80a982037364ce
flutter_home="$state/flutter-$flutter_ver/flutter"
if [[ ! -x "$flutter_home/bin/flutter" ]]; then
    printf '\n[1/4] Downloading Flutter %s into the project\n' "$flutter_ver"
    temp="$(mktemp -d "$state/flutter-download.XXXXXXXX")"
    trap 'rm -rf -- "$temp"' EXIT
    download --output "$temp/flutter.tar.xz" "https://storage.googleapis.com/flutter_infra_release/releases/stable/linux/flutter_linux_${flutter_ver}-stable.tar.xz"
    printf '%s  %s\n' "$flutter_sha" "$temp/flutter.tar.xz" | sha256sum -c -
    tar -xf "$temp/flutter.tar.xz" -C "$temp"
    mkdir -p -- "$state/flutter-$flutter_ver"
    mv -- "$temp/flutter" "$flutter_home"
    rm -rf -- "$temp"
    trap - EXIT
else
    printf '\n[1/4] Using project-local Flutter %s\n' "$flutter_ver"
fi

printf '\n[2/4] Preparing the official VPN library (no GitHub token)\n'
python3 - "$TRUSTTUNNEL_ANDROID_MAVEN" <<'PY'
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import parse_qs, urljoin, urlsplit
from urllib.request import Request, urlopen
import hashlib, re, sys, tempfile, time, zipfile

version = "1.3.0-rc.3"
name = f"trusttunnel-client-android-{version}"
page = f"https://github.com/TrustTunnel/TrustTunnelClient/packages/3384636?version={version}"
target = Path(sys.argv[1]) / "com/adguard/trusttunnel/trusttunnel-client-android" / version
target.mkdir(parents=True, exist_ok=True)
files = (f"{name}.pom", f"{name}.aar")

class Assets(HTMLParser):
    def __init__(self):
        super().__init__()
        self.urls = {}
    def handle_starttag(self, tag, attrs):
        if tag != "a":
            return
        href = urljoin(page, dict(attrs).get("href") or "")
        uri = urlsplit(href)
        if uri.scheme != "https" or uri.hostname != "github-registry-files.githubusercontent.com":
            return
        disp = parse_qs(uri.query).get("response-content-disposition", [""])[0]
        if disp.startswith("filename="):
            self.urls[disp[len("filename="):].strip('"')] = href

def fetch(url):
    req = Request(url, headers={"User-Agent": "TrustTunnel-Android-build/1.0"})
    with urlopen(req, timeout=90) as response:
        if urlsplit(response.geturl()).scheme != "https":
            raise ValueError("Non-HTTPS asset response")
        return response.read()

def digest(data):
    return hashlib.sha256(data).hexdigest()

def checksum(data):
    value = data.decode("ascii").strip().split()[0]
    if not re.fullmatch(r"[a-fA-F0-9]{64}", value):
        raise ValueError("Invalid upstream checksum")
    return value.lower()

def present(file):
    try:
        return digest((target / file).read_bytes()) == checksum((target / f"{file}.sha256").read_bytes())
    except (OSError, ValueError, IndexError):
        return False

if not all(map(present, files)):
    for attempt in range(3):
        try:
            assets = Assets()
            assets.feed(fetch(page).decode("utf-8"))
            with tempfile.TemporaryDirectory(dir=target) as staging:
                staged = Path(staging)
                for file in files:
                    sha_data = fetch(assets.urls[f"{file}.sha256"])
                    data = fetch(assets.urls[file])
                    if digest(data) != checksum(sha_data):
                        raise ValueError(f"{file}: SHA-256 mismatch")
                    (staged / file).write_bytes(data)
                    (staged / f"{file}.sha256").write_bytes(sha_data)
                with zipfile.ZipFile(staged / files[1]) as aar:
                    if not {"classes.jar", "AndroidManifest.xml"}.issubset(aar.namelist()):
                        raise ValueError("Invalid VPN Android library")
                for file in staged.iterdir():
                    file.replace(target / file.name)
            break
        except (OSError, KeyError, ValueError, IndexError, zipfile.BadZipFile) as exc:
            if attempt == 2:
                sys.exit(f"Could not download or validate the public VPN package ({type(exc).__name__}): {page}")
            time.sleep(attempt + 1)
PY

cat > "$GRADLE_USER_HOME/init.d/trusttunnel-local-maven.gradle" <<'GRADLE'
gradle.beforeProject { p ->
    p.repositories.exclusiveContent {
        forRepository {
            p.repositories.maven {
                name = "TrustTunnelProjectLocal"
                url = p.uri(System.getenv("TRUSTTUNNEL_ANDROID_MAVEN"))
                metadataSources {
                    mavenPom()
                    ignoreGradleMetadataRedirection()
                }
            }
        }
        filter { includeModule("com.adguard.trusttunnel", "trusttunnel-client-android") }
    }
}
GRADLE

export PATH="$flutter_home/bin:$PATH"
rm -f -- "$root/build/app/outputs/flutter-apk/app-release.apk" \
         "$root/build/app/outputs/apk/release/app-release-unsigned.apk"
printf '\n[3/4] Building the Android APK and checking Play/Firebase dependencies\n'
flutter --suppress-analytics pub get
dart run intl_utils:generate
dart run build_runner build
(cd plugins/vpn_plugin && flutter --suppress-analytics pub get)
flutter --suppress-analytics build apk --release --no-pub

apk="$root/build/app/outputs/flutter-apk/app-release.apk"
[[ -s "$apk" ]] || apk="$root/build/app/outputs/apk/release/app-release-unsigned.apk"
[[ -s "$apk" ]] || die 'Gradle did not produce the expected release APK.'
out="$root/build/trusttunnel-android"
mkdir -p -- "$out"
printf '\n[4/4] Preparing output APKs\n'
cp -- "$apk" "$out/TrustTunnel-unsigned.apk"
printf 'Unsigned APK: %s\n' "$out/TrustTunnel-unsigned.apk"
[[ "$mode" != --unsigned-only ]] || exit 0

"$tools_dir/apksigner" verify "$apk" >/dev/null 2>&1 && die 'Expected an unsigned APK; use a fresh archive without custom signing properties.'
key_dir="$state/signing"
(umask 077; mkdir -p -- "$key_dir")
key="$key_dir/trusttunnel.p12"
pass="$key_dir/password"
if [[ ! -e "$pass" && ! -e "$key" ]]; then
    (umask 077; python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > "$pass")
fi
[[ -s "$pass" ]] || die 'Signing password is missing. Restore your project-local signing files.'
if [[ ! -e "$key" ]]; then
    (umask 077; keytool -genkeypair -storetype PKCS12 -keystore "$key" -alias trusttunnel \
      -storepass:file "$pass" -keyalg RSA -keysize 3072 -validity 10000 -dname 'CN=TrustTunnel Local Android')
fi
stage="$(mktemp -d "$out/.sign.XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
"$tools_dir/zipalign" -P 16 -f 4 "$apk" "$stage/aligned.apk"
"$tools_dir/apksigner" sign --ks "$key" --ks-key-alias trusttunnel --ks-pass "file:$pass" \
    --out "$stage/signed.apk" "$stage/aligned.apk"
"$tools_dir/apksigner" verify "$stage/signed.apk"
mv -f -- "$stage/signed.apk" "$out/TrustTunnel-install.apk"
printf 'Installable APK: %s\n' "$out/TrustTunnel-install.apk"
printf 'Keep %s private and back it up to sign future updates.\n' "$key_dir"
