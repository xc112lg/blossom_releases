#!/bin/bash
# ==============================================================================
# blossom superscript — unified build + release dispatcher for Xiaomi "blossom"
#
# Usage:
#   ./build.sh lunaris     # or lineage / evolution / axion / crdroid
#   ./build.sh axion upload   # skip the build, only stage + release + notify
#                              # (uses whatever is already in out/target/product/*/*.zip)
#   curl -sf <raw-url-to-this-file> | bash -s lunaris
#   curl -sf <raw-url-to-this-file> | bash -s -- lineage
#
# One script now does the whole pipeline per target (build → package → GitHub
# release → Telegram announce), merging what used to be build.sh + upload.sh
# (itself a merge of upevo.sh + multi_upload3.sh):
#   1. Build the ROM (Lunaris AOSP / LineageOS / Evolution X / AxionAOSP /
#      crDroid) for device "blossom". crDroid builds on the AxionAOSP source
#      tree with crDroid's cr_config.xml feature-flag overlays layered on top.
#   2. Stage the resulting zip/img/tar into the blossom_releases repo
#   3. Create/replace the GitHub release + tag and upload the artifacts
#   4. Send the Telegram announcement (Telegraph changelog + image fallback)
#
# All five ROMs release into ONE shared GitHub repo: blossom_releases
# (must already exist on GitHub under xc112lg). Each ROM keeps its own
# release tag/version string (e.g. LunarisAOSP-20260712, lineage-23.2-...,
# EvolutionX-16.0-..., AxionAOSP-..., crDroid-...) so releases never collide
# in the shared repo.
#
# Override the release repo without editing the script:
#   RELEASE_REPO=some_other_repo ./build.sh lunaris
# ==============================================================================
# Never trace commands that load credentials or construct authentication requests.
set +x
shopt -s nullglob

redact_build_output() {
    python3 -u /dev/fd/3 3<<'PY'
import base64
import os
from pathlib import Path
import re
import shlex
import sys

secret_name = re.compile(
    r"(?:TOKEN|SECRET|PASSWORD|CREDENTIALS?|API[_-]?KEY|ACCESS[_-]?KEY|PRIVATE[_-]?KEY|AUTHORIZATION)(?:$|_)|^RBE_remote_headers$",
    re.IGNORECASE,
)
secrets = set()
short_values = set()
exported_names = set(os.environ)


def remember(name, value):
    # Cover every exported value, not just names ending in TOKEN or SECRET.
    # Very short/common values are also removed as standalone tokens.
    # This deliberately favors confidentiality over unmodified diagnostics.
    if not value:
        return
    for part in (value, *value.splitlines()):
        if len(part) >= 4:
            secrets.add(part)
        elif part:
            short_values.add(part)
    if secret_name.search(name):
        if name.upper() in ("GH_TOKEN", "GITHUB_TOKEN"):
            secrets.add(base64.b64encode(f"x-access-token:{value}".encode()).decode())
        # RBE headers sometimes expose the API key without its header prefix.
        for key in re.findall(r"(?i)x-buildbuddy-api-key\s*[:=]\s*([^,;\s]+)", value):
            secrets.add(key.strip("'\""))


for name, value in os.environ.items():
    remember(name, value)

env_file = next((path for path in (Path(".env"), Path("../.env")) if path.is_file()), None)
if env_file:
    for line in env_file.read_text().splitlines():
        entry = re.match(r"\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=(.*)", line)
        if not entry:
            continue
        try:
            fields = shlex.split(entry[2], comments=True)
        except ValueError:
            continue
        exported_names.add(entry[1])
        remember(entry[1], " ".join(fields))

# Ninja/Soong can print a failed shell command with every export embedded in
# one long line. Drop the entire line, not just the first assignment.
ansi = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
export_command = re.compile(
    r"\bexport\s*(?=\s|$)|\b(?:declare|typeset)\s+-[A-Za-z]*x[A-Za-z]*(?=\s|$)"
)
bare_assignment = re.compile(
    r"^\s*(?:[+]+\s*)?(?:['\"])?[A-Za-z_][A-Za-z0-9_]*\s*="
)
env_command = re.compile(r"\b(?:env|printenv)\b[^\n]*\b[A-Za-z_][A-Za-z0-9_]*\s*=")
secret_assignment = re.compile(
    r"(?i)\b(?:[A-Za-z0-9_]*(?:TOKEN|SECRET|PASSWORD|CREDENTIALS?|API[_-]?KEY|ACCESS[_-]?KEY|PRIVATE[_-]?KEY)|"
    r"RBE_remote_headers|x-buildbuddy-api-key)\s*[:=]"
)
exported_assignment = re.compile(
    r"(?<![\w])(?:" + "|".join(re.escape(name) for name in sorted(exported_names, key=len, reverse=True))
    + r")\s*="
)
token_formats = re.compile(
    r"\b(?:gh[pousr]_[A-Za-z0-9_]+|github_pat_[A-Za-z0-9_]+|"
    r"[0-9]{7,12}:[A-Za-z0-9_-]{25,})\b"
)
auth_headers = re.compile(r"(?i)(Authorization:\s*(?:Basic|Bearer)\s+)[A-Za-z0-9+/=_-]+")
secrets = sorted(filter(None, secrets), key=len, reverse=True)
# One regex avoids repeatedly scanning every line for every value.
value_pattern = re.compile("|".join(re.escape(value) for value in secrets)) if secrets else None
short_pattern = (
    re.compile(r"(?<![A-Za-z0-9_])(?:" + "|".join(re.escape(v) for v in sorted(short_values, key=len, reverse=True)) + r")(?![A-Za-z0-9_])")
    if short_values else None
)

# A multiline export can contain a quoted literal or a backslash continuation.
# Keep dropping its continuation lines until the shell quoting is closed.
quote = None
continued = False

def continuation_state(line, quote):
    escaped = False
    for ch in line.rstrip("\r\n"):
        if escaped:
            escaped = False
        elif ch == "\\" and quote != "'":
            escaped = True
        elif quote:
            if ch == quote:
                quote = None
        elif ch in ("'", '"'):
            quote = ch
    return quote, escaped

for line in sys.stdin:
    plain = ansi.sub("", line)
    # Do not emit raw export/declare commands, environment dumps, or a failed
    # build command containing an exported variable assignment.
    if continued or quote or export_command.search(plain) or bare_assignment.search(plain) or env_command.search(plain) or exported_assignment.search(plain) or secret_assignment.search(plain):
        quote, continued = continuation_state(plain, quote)
        continue

    # Also scrub sensitive values when tools print them without a variable name.
    if plain.strip() in short_values:
        continue
    if value_pattern:
        line = value_pattern.sub("[redacted]", line)
    if short_pattern:
        line = short_pattern.sub("[redacted]", line)
    line = token_formats.sub("[redacted]", line)
    line = auth_headers.sub(r"\1[redacted]", line)
    sys.stdout.write(line)

PY
}

on_interrupt() {
    trap '' INT TERM
    printf '\nBuild cancelled.\n'
    exit "$1"
}
trap 'on_interrupt 130' INT
trap 'on_interrupt 143' TERM

TARGET="${1:-}"
MODE="${2:-build}"

usage() {
    echo "Usage: $0 <lunaris|lineage|evolution|axion|crdroid|derpfest|alphadroid|mist|infinity|penguinos|risingos> [build|upload]"
    echo "   or: curl -sf <url> | bash -s <lunaris|lineage|evolution|axion|crdroid|derpfest|alphadroid|mist|infinity|penguinos|risingos> [build|upload]"
    echo ""
    echo "  build   (default) run the full pipeline: build + stage + release + notify"
    echo "  upload  skip the build, only stage + release + notify using whatever is"
    echo "          already in out/target/product/*/*.zip"
    exit 1
}

[ -z "$TARGET" ] && usage

case "$TARGET" in
    lunaris|lineage|evolution|axion|crdroid|derpfest|alphadroid|mist|infinity|penguinos|risingos) ;;
    *)
        echo "✗ Unknown target: '$TARGET'"
        usage
        ;;
esac

case "$MODE" in
    build|upload) ;;
    *)
        echo "✗ Unknown mode: '$MODE'"
        usage
        ;;
esac

# ------------------------------------------------------------------------------
# Shared setup (identical across all three variants)
# ------------------------------------------------------------------------------

# Configure git to authenticate against github.com via a request header
# instead of embedding the token in the URL. URL-embedded tokens get stripped
# by git on GitHub's redirect (https://github.com/... → https://github.com/.../),
# which is why we were getting "Username for 'https://github.com':" prompts.
# The header survives redirects and applies to every git/repo operation.
setup_git_auth() {
    [ -z "${GH_TOKEN:-}" ] && return
    git config --global --unset-all url."https://github.com/".insteadOf 2>/dev/null || true
    git config --global --unset-all url."https://${GH_TOKEN}@github.com/".insteadOf 2>/dev/null || true
    git config --global --unset-all http.https://github.com/.extraHeader 2>/dev/null || true
    git config --global http.https://github.com/.extraHeader \
        "Authorization: Basic $(printf 'x-access-token:%s' "$GH_TOKEN" | base64)"
    git config --global user.email "cabreraconte880@gmail.com"
    git config --global user.name "xc112lg"
}

load_env() {
    if [ -f .env ]; then
        export $(cat .env | grep -v '#' | xargs)
    elif [ -f ../.env ]; then
        export $(cat ../.env | grep -v '#' | xargs)
    else
        echo "missing .env" >&2
        exit 1
    fi
    # Notification credentials are interpolated by this shell, so build tools
    # do not need them in their environment.
    export -n TELEGRAM_BOT_TOKEN TELEGRAPH_TOKEN
    # Runs in both build and upload modes — ensures auth is set before any
    # git clone / git push, even when common_prep() is skipped (upload mode).
    setup_git_auth
}

common_prep() {
    load_env
    setup_git_auth
    rm -rf .repo/local_manifests/
    rm -rf device/xiaomi
    rm -rf vendor/xiaomi/blossom
    rm -rf kernel/xiaomi/blossom
    rm -rf packages/apps/Settings
    rm -rf hardware/mediatek
    rm -rf TMP_PATCHES
    rm -rf hardware/lineage/
    rm -rf hardware/pixelworks/interfaces frameworks/opt
    # sudo apt update >/dev/null 2>&1
    # sudo apt install patchelf -y >/dev/null 2>&1
}

repair_build_envsetup_link() {
    local envsetup=build/envsetup.sh target=build/make/envsetup.sh backup
    if [ -f "$envsetup" ] && [ ! -L "$envsetup" ] && [ -f "$target" ]; then
        backup=$(mktemp build/envsetup.sh.before-symlink.XXXXXX) || return 1
        cp -p -- "$envsetup" "$backup" || return 1
        if grep -Fq '# >>> queue-boy automatic RBE envsetup' "$backup" &&
            ! grep -Fq '# >>> queue-boy automatic RBE envsetup' "$target"; then
            printf '\n' >> "$target" || return 1
            sed -n '/^# >>> queue-boy automatic RBE envsetup$/,/^# <<< queue-boy automatic RBE envsetup$/p' \
                "$backup" >> "$target" || return 1
        fi
        ln -sfn make/envsetup.sh "$envsetup" || return 1
        echo "Restored $envsetup symlink; previous file saved as $backup"
    fi
}

sync_rom_sources() (
    set -o pipefail
    repair_build_envsetup_link || return 1
    curl -sf https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/resync.sh | bash || echo "⚠ repo sync had errors, continuing anyway..." >&2
)

apply_soong_patches() (
    set -o pipefail
    local soong=build/soong
    local r8_commit
    git -C "$soong" fetch https://github.com/PixelOS-AOSP/android_build_soong refs/changes/93/10693/2 || return 1
    r8_commit=$(git -C "$soong" rev-parse FETCH_HEAD) || return 1
    if git -C "$soong" merge-base --is-ancestor "$r8_commit" HEAD ||
        git -C "$soong" show --format= "$r8_commit" |
            git -C "$soong" apply --reverse --check >/dev/null 2>&1; then
        echo "Soong R8 patch already applied, skipping."
    else
        git -C "$soong" cherry-pick "$r8_commit" || return 1
    fi

    if grep -Fq 'debug.SetMemoryLimit(55 * 1024 * 1024 * 1024)' "$soong/cmd/soong_build/main.go"; then
        echo "Soong memory limit patch already applied, skipping."
    else
        local memory_patch
        memory_patch=$(mktemp) || return 1
        trap 'rm -f -- "$memory_patch"' EXIT
        curl -fsSL https://github.com/xc112lg/build_soong/commit/79778bd182d3d06aadf8be9e6d8b3abae15bdb77.patch -o "$memory_patch" || return 1
        if git -C "$soong" apply --check "$memory_patch"; then
            git -C "$soong" am "$memory_patch"
        elif [ "${1:-}" = "--allow-memory-fallback" ]; then
            echo "Soong memory patch does not apply. Continuing with GOMEMLIMIT and GOGC."
        else
            return 1
        fi
    fi
)

apply_soong_patches_q2() (
    set -o pipefail
    local soong=build/soong
    local stamp head
    stamp="$(git -C "$soong" rev-parse --absolute-git-dir)/soong-patches-q2-v2.done" || return 1
    head=$(git -C "$soong" rev-parse HEAD) || return 1
    if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$head" ]; then
        echo "Soong patches already applied at $head, skipping."
        return 0
    fi
    local r8_patch
    r8_patch=$(curl -fsSL https://github.com/xc112lg/lg_releases/raw/refs/heads/main/0001-java-Run-local-r8-in-highmem_pool-evo-cnb-q2.patch) || return 1
    if printf '%s\n' "$r8_patch" | git -C "$soong" apply --reverse --check >/dev/null 2>&1; then
        echo "Soong R8 patch already applied, skipping."
    else
        printf '%s\n' "$r8_patch" | git -C "$soong" am || return 1
    fi

    if grep -Fq 'debug.SetMemoryLimit(55 * 1024 * 1024 * 1024)' "$soong/cmd/soong_build/main.go" &&
        grep -Fq 'debug.SetGCPercent(25)' "$soong/cmd/soong_build/main.go"; then
        echo "Soong memory limit patch already applied, skipping."
    else
        local memory_patch
        memory_patch=$(mktemp) || return 1
        trap 'rm -f -- "$memory_patch"' EXIT
        curl -fsSL https://raw.githubusercontent.com/xc112lg/blossom_releases/refs/heads/17-evolution-qpr2/0001-soong-memory-defaults-evo-cnb-q2.patch -o "$memory_patch" || return 1
        if git -C "$soong" apply --check "$memory_patch"; then
            git -C "$soong" am "$memory_patch"
        elif [ "${1:-}" = "--allow-memory-fallback" ]; then
            echo "Soong memory patch does not apply. Continuing with GOMEMLIMIT and GOGC."
        else
            return 1
        fi
    fi
    git -C "$soong" rev-parse HEAD > "$stamp" || return 1
)




common_env_exports() {
    local build_prop=build/soong/scripts/gen_build_prop.py
    if [ -f "$build_prop" ]; then
        grep -q '^[[:space:]]*# props\.append("ro\.adb\.secure=1")' "$build_prop" ||
            sed -i 's/^\([[:space:]]*\)props\.append("ro\.adb\.secure=1")/\1# props.append("ro.adb.secure=1")/' "$build_prop" || return 1
    fi
    export TARGET_USES_PICO_GAPPS=true
    export TARGET_INCLUDE_VIA=true
    export TARGET_INCLUDE_REVAMPED=true
    export SELINUX_IGNORE_NEVERALLOWS=true
    export WITH_GMS=false
    export WITH_GAPPS=false
    export TARGET_INCLUDE_BCR=false
    export TARGET_PREBUILT_BCR=false
    export TARGET_ENABLE_BLUR=true
    export TARGET_USES_BLUR=true
    export AXION_MAINTAINER=xc112lg
    export ALPHA_MAINTAINER="xc112lg | How's Your Day"
    export MISTOS_MAINTAINER="xc112lg"
    export INFINITY_MAINTAINER=xc112lg
    export RISING_MAINTAINER="xc112lg"
    export WITH_SU=true
    export TARGET_USES_MINI_GAPPS=false
    export TARGET_SUPPORTS_QUICK_TAP=true
    export BYPASS_CHARGE_SUPPORTED=true
    sed -i '$a ro.surface_flinger.supports_background_blur=1' device/xiaomi/blossom/system.prop
    sed -i '$a -include vendor/evolution-priv/keys/keys.mk' device/xiaomi/blossom/lineage_blossom.mk
    sed -i '$a SELINUX_IGNORE_NEVERALLOWS := true' device/xiaomi/blossom/BoardConfig.mk
       # source <(curl -sf https://raw.githubusercontent.com/xc112lg/scripts/refs/heads/lunaris/rbe8.sh) >/dev/null 2>&1
   source <(curl -sf https://github.com/xc112lg/lg_releases/raw/refs/heads/main/rbe_env_qpr2.sh}) >/dev/null 2>&1
   set +x
   # Refresh the filter with RBE and Android environment variables.
   # Both stdout and stderr remain filtered.
   exec > >(redact_build_output) 2>&1

cat > packages/apps/CarrierConfig/assets/carrier_config_carrierid_2581_DITO-Telecommunity-Corporation.xml << 'EOF'
<?xml version="1.0" encoding="utf-8" standalone="yes"?>
<carrier_config>
    <boolean name="carrier_volte_available_bool" value="true"/>
</carrier_config>
EOF

cat > packages/apps/CarrierConfig/assets/carrier_config_carrierid_2237_China-Telecom.xml << 'EOF'
<?xml version="1.0" encoding="utf-8" standalone="yes"?>
<carrier_config>
    <boolean name="allow_emergency_numbers_in_call_log_bool" value="true"/>
    <boolean name="show_apn_setting_cdma_bool" value="true"/>
    <string name="sim_country_iso_override_string">cn</string>
    <boolean name="call_forwarding_over_ut_warning_bool" value="true"/>
    <boolean name="call_barring_over_ut_warning_bool" value="true"/>
    <boolean name="call_waiting_over_ut_warning_bool" value="true"/>
    <boolean name="caller_id_over_ut_warning_bool" value="true"/>
    <!-- M: Single video call mode -->
    <boolean name="mtk_allow_one_video_call_only_bool" value="true" />
    <boolean name="allow_hold_video_call_bool" value="false" />
    <boolean name="allow_add_call_during_video_call" value="false" />
    <!-- M: InCallUI features begin. @{ -->
    <boolean name="mtk_allow_cancel_video_upgrade_bool" value="true" />
    <boolean name="mtk_allow_auto_start_timer_for_cancel_upgrade_bool" value="true" />
    <int name="mtk_timer_for_cancel_upgrade_int" value="30" />
    <boolean name="no_sip_message_on_pause_video_bool" value="true" />
    <boolean name="mtk_vt_dialpad_support_bool" value="true" />
    <!-- M: InCallUI features end. @} -->
    <!-- Supplementary Service WWOP Config -->
    <boolean name="mtk_carrier_ss_gsm_ut_support" value="true" />
    <boolean name="mtk_carrier_ss_not_support_call_identity" value="true" />
    <boolean name="ascii_7_bit_support_for_long_message_bool" value="true" />
    <boolean name="vilte_data_is_metered_bool" value="false" />
    <boolean name="ignore_data_enabled_changed_for_video_calls" value="true" />
    <boolean name="carrier_volte_available_bool" value="true"/>
</carrier_config>
EOF

sed -i '/\/class\/typec.*sysfs_usb_nonplat/d' device/mediatek/sepolicy_vndr/basic/non_plat/genfs_contexts

F=frameworks/opt/telephony/src/java/com/android/internal/telephony/uicc/IsimFileHandler.java

if [ ! -f "$F" ]; then
    echo "error: $F not found (run this from the repo root)" >&2
    exit 1
fi

if grep -q '^public final class IsimFileHandler extends IccFileHandler' "$F"; then
    sed -i 's/^public final class IsimFileHandler extends IccFileHandler/public class IsimFileHandler extends IccFileHandler/' "$F"
    echo "patched IsimFileHandler"
elif grep -q '^public class IsimFileHandler extends IccFileHandler' "$F"; then
    echo "skip: IsimFileHandler already patched"
else
    echo "error: unexpected IsimFileHandler declaration, not patched" >&2
    exit 1
fi

#sed -i '/power-service\\.lineage-libperfmgr/d' device/lineage/sepolicy/common/vendor/file_contexts
#grep -c "lineage-libperfmgr" device/lineage/sepolicy/common/vendor/file_contexts

}

# ------------------------------------------------------------------------------
# SELinux neverallow fixes for the blossom device tree.
# Rewrites the offending rules instead of just deleting them, so the permissions
# the device actually needs are kept. Safe to run more than once.
# ------------------------------------------------------------------------------
# ------------------------------------------------------------------------------
# Variant: Evolution X
# ------------------------------------------------------------------------------
clone_evolution_local_manifest() {
    git clone https://github.com/xc112lg/blossom_manifest.git -b 17-evolution-qpr2-fixes .repo/local_manifests
}

run_evolution() {
    common_prep
    rm -rf .repo/local_manifests packages/apps/Evolver vendor/extras
    repo init -u https://github.com/Evolution-X/manifest -b cnb-q2 --git-lfs --depth=1 || return $?
    clone_evolution_local_manifest || return $?
    sync_rom_sources || return $?
    #source <(curl -sf https://raw.githubusercontent.com/xc112lg/scripts/refs/heads/lunaris/rbe8.sh) >/dev/null 2>&1
    apply_soong_patches_q2 || return 1
    local PATH="$PATH"
    PATH="$(printf '%s' "$PATH" | tr ':' '\n' | grep -vxF '/home/ubuntu/luna/build/soong/bin' | paste -sd: -)"
    export PATH
    . build/envsetup.sh || return $?

    common_env_exports rbe_env_qpr2.sh
    cat build/soong/scripts/gen_build_prop.py

perl -i.bak -pe '
    BEGIN {
        $copy = q{$(call find-copy-subdir-files,*,vendor/extras/prebuilt/product/fonts,$(TARGET_COPY_OUT_PRODUCT)/fonts)};
        $fonts = q{FacebookEmoji.ttf LunarisIosEmoji.ttf SwiftUIEmoji.ttf SamsungColorEmoji.ttf OMFSFPro-Regular.ttf sansserifpro.ttf GoogleSansFlex-Regular.ttf Recursive-VF.ttf Cooljazz.ttf Rosemary.ttf};
        $replacement = q{$(foreach entry,} . $copy
            . q{,$(if $(filter } . $fonts
            . q{,$(notdir $(firstword $(subst :, ,$(entry))))),,$(entry)))};
    }
    s/^([ \t]*)\Q$copy\E/$1$replacement/;
' vendor/extras/evolution.mk

git -C vendor/extras diff -- evolution.mk

    # sed -i '\|vendor/extras/prebuilt/product/fonts,\$(TARGET_COPY_OUT_PRODUCT)/fonts|d' vendor/extras/evolution.mk
    # sed -i '/<string-array name="emoji_style_entries">/,/<\/string-array>/{/emoji_style_stock/!{/<item>/d}}' packages/apps/Evolver/res/values/evolution_arrays.xml
    # sed -i '/<string-array name="emoji_style_values">/,/<\/string-array>/{/<item>android<\/item>/!{/<item>/d}}' packages/apps/Evolver/res/values/evolution_arrays.xml
    # sed -i '/fonts_customization_emoji_\(ios\|samsung\|swiftui\|facebook\)\.xml/d' vendor/extras/evolution.mk

    # The blossom patch restores this hidden API during envsetup.
    python3 - frameworks/base/telephony/java/android/telephony/SubscriptionManager.java <<'PY_HIDE' || return 1
from pathlib import Path
import sys

path = Path(sys.argv[1])
source = path.read_text()
method = """    @TelephonyManager.SimState
    public static int getSimStateForSlotIndex(int slotIndex) {"""
old = "     *\n     * @hide\n     */\n" + method
fixed = "     */\n    @Hide\n" + method
if old in source:
    path.write_text(source.replace(old, fixed, 1))
elif fixed not in source:
    sys.exit("Unexpected SubscriptionManager.getSimStateForSlotIndex declaration")
PY_HIDE

    lunch lineage_blossom-cp4a-user || return $?
    m installclean || return $?
    m evolution || return $?

    run_upload_evolution
}

# ------------------------------------------------------------------------------
# Variant: DerpFest
# ------------------------------------------------------------------------------
run_derpfest() {
    local product_makefile=device/xiaomi/blossom/lineage_blossom.mk
    local dexpreopt_config='$(call add-product-dex-preopt-module-config,mediatek-telephony-common,disable)'

    common_prep
    rm -rf .repo/local_manifests vendor/lineage
    repo init -u https://github.com/DerpFest-AOSP/android_manifest.git -b 17 --git-lfs --depth 1 || return 1
    git clone https://github.com/xc112lg/blossom_manifest.git -b 17 .repo/local_manifests || return 1
    sync_rom_sources

    # DerpLauncher 17: prevent an activity-context wallpaper receiver leak.
    python3 - <<'PY_LAUNCHER_RECEIVER' || return 1
from pathlib import Path
import re
import sys

launcher = Path("packages/apps/Launcher3/src/com/android/launcher3/util/WallpaperOffsetInterpolator.java")
try:
    source = launcher.read_text()
except OSError as exc:
    sys.exit(f"[DerpLauncher] Receiver leak fix: {exc}")

# Match only the wallpaper receiver constructor, not other context uses.
receiver = re.compile(
    r"(?m)^(?P<indent>[ \t]*)mWallpaperChangeReceiver\s*=\s*new\s+"
    r"SimpleBroadcastReceiver\(\s*(?P<context>[^,]+?)\s*,\s*"
    r"UI_HELPER_EXECUTOR\s*,\s*i\s*->\s*onWallpaperChanged\(\)\s*\);"
)
matches = list(receiver.finditer(source))
if len(matches) != 1:
    sys.exit(f"[DerpLauncher] Expected one wallpaper receiver in {launcher}; found {len(matches)}")
match = matches[0]
context = re.sub(r"\s+", "", match.group("context"))
if context in ("mContext.getApplicationContext()",
               "workspace.getContext().getApplicationContext()"):
    print("[DerpLauncher] Receiver leak fix already applied; skipping.")
elif context in ("workspace.getContext()", "mContext"):
    indent = match.group("indent")
    comment = (
        indent + "// Receiver registration and cleanup run asynchronously on UI_HELPER_EXECUTOR.\n"
        + indent + "// Use the application context so activity destruction cannot race queued cleanup.\n"
    )
    source = (source[:match.start()] + comment
              + source[match.start():match.start("context")]
              + "mContext.getApplicationContext()" + source[match.end("context"):])
    launcher.write_text(source)
    print("[DerpLauncher] Receiver leak fix applied.")
else:
    sys.exit(f"[DerpLauncher] Unexpected wallpaper receiver context in {launcher}: {context}")
PY_LAUNCHER_RECEIVER

    #source <(curl -sf https://raw.githubusercontent.com/xc112lg/scripts/refs/heads/lunaris/rbe8.sh) >/dev/null 2>&1
    # DerpFest 17 forwards Go memory settings to soong_build.
    export GOMEMLIMIT="${GOMEMLIMIT:-55GiB}"
    export GOGC="${GOGC:-25}"
    apply_soong_patches --allow-memory-fallback || return 1
    . build/envsetup.sh || return 1

    export TARGET_INCLUDE_BCR=false
    common_env_exports

    # The legacy MediaTek telephony JAR fails Android 17 dexpreopt verification.
    if ! grep -Fxq -- "$dexpreopt_config" "$product_makefile"; then
        printf '\n%s\n' "$dexpreopt_config" >> "$product_makefile" || return 1
    fi

    # Private font resources must not add an empty android.R.font public API.
    python3 - frameworks/base/tools/aapt2/java/JavaClassGenerator.cpp <<'PY' || return 1
from pathlib import Path
import sys

generator = Path(sys.argv[1])
original = "const bool force_creation_if_empty = is_public;"
patched = """const bool force_creation_if_empty =
          is_public && (out_package_name != "android" || type->named_type.type != ResourceType::kFont);"""
source = generator.read_text()
if patched not in source:
    if source.count(original) != 1:
        print(f"Unable to locate AAPT's empty resource class rule in {generator}")
        sys.exit(1)
    generator.write_text(source.replace(original, patched, 1))
PY

    python3 - <<'PY' || return 1
from pathlib import Path
import sys

derp_config = Path("vendor/lineage/config/derpfest.mk")
gms_config = Path("vendor/pixel/gms/common/common-vendor.mk")
board_config = Path("device/xiaomi/blossom/BoardConfig.mk")

def replace_rule(path, source, original, replacement):
    if replacement in source:
        return source
    if source.count(original) != 1:
        print(f"Unable to locate the expected rule in {path}: {original}")
        sys.exit(1)
    return source.replace(original, replacement, 1)

board = board_config.read_text()
original_partitions = """# Dynamic sizing = built content + reserve (content: system 1.2G, product 622M, system_ext 557M, vendor 555M).
# No fixed vendor size: a fixed one pads vendor.img and the vendor.img+recovery.img check can then never pass.
BOARD_SYSTEMIMAGE_PARTITION_RESERVED_SIZE := 536870912 # 512 MiB (GApps needs ~333 MiB free on /system)
BOARD_PRODUCTIMAGE_PARTITION_RESERVED_SIZE := 402653184 # 384 MiB (GApps may install to /product)
BOARD_SYSTEM_EXTIMAGE_PARTITION_RESERVED_SIZE := 268435456 # 256 MiB
BOARD_VENDORIMAGE_PARTITION_RESERVED_SIZE := 67108864 # 64 MiB

# Inode counts. The build sizes ext4 inode tables to the exact file count of the
# image, which leaves no headroom: product (997 files) got 1008 inodes and
# system_ext (3668 files) got 3712, so GApps installs fail with ENOSPC on
# /product even though block space is free. Set explicit counts with room to spare.
BOARD_PRODUCTIMAGE_EXTFS_INODE_COUNT := 4096
BOARD_SYSTEM_EXTIMAGE_EXTFS_INODE_COUNT := 8192
BOARD_SYSTEMIMAGE_EXTFS_INODE_COUNT := 8192
"""
derp_partitions = """# Dynamic images use the built content plus a reserve.
BOARD_VENDORIMAGE_PARTITION_RESERVED_SIZE := 67108864 # 64 MiB

ifneq ($(and $(strip $(DERPFEST_VERSION)),$(filter true,$(WITH_GMS))),)
# DerpFest bundles GMS in the images, so use smaller reserves and size inodes from the contents.
BOARD_SYSTEMIMAGE_PARTITION_RESERVED_SIZE := 268435456 # 256 MiB
BOARD_PRODUCTIMAGE_PARTITION_RESERVED_SIZE := 268435456 # 256 MiB
BOARD_SYSTEM_EXTIMAGE_PARTITION_RESERVED_SIZE := 67108864 # 64 MiB
else
# Leave space and free inodes for GApps installed from recovery.
BOARD_SYSTEMIMAGE_PARTITION_RESERVED_SIZE := 536870912 # 512 MiB
BOARD_PRODUCTIMAGE_PARTITION_RESERVED_SIZE := 402653184 # 384 MiB
BOARD_SYSTEM_EXTIMAGE_PARTITION_RESERVED_SIZE := 268435456 # 256 MiB
BOARD_PRODUCTIMAGE_EXTFS_INODE_COUNT := 4096
BOARD_SYSTEM_EXTIMAGE_EXTFS_INODE_COUNT := 8192
BOARD_SYSTEMIMAGE_EXTFS_INODE_COUNT := 8192
endif
"""
board = replace_rule(board_config, board, original_partitions, derp_partitions)

derp = derp_config.read_text()
# Restore Pixel sounds in trees patched by earlier runs.
sounds_inherit = "$(call inherit-product, vendor/pixel/sounds/products/sounds.mk)"
derp = derp.replace(f"# Blossom debloat: {sounds_inherit}", sounds_inherit)
# Keep the two framework black themes from the optional overlay collection.
overlay_include = "include vendor/overlay/overlays.mk"
disabled_overlay_include = f"# Blossom debloat: {overlay_include}"
derp = derp.replace(disabled_overlay_include, overlay_include)
derp = replace_rule(
    derp_config, derp, overlay_include,
    "PRODUCT_PACKAGES += DerpFestBlackTheme UIStyleBlackThemeAndroid",
)
for rule in (
    "include vendor/fontage/config.mk",
    "$(call inherit-product, vendor/pixel/clocks/products/clocks.mk)",
    "$(call inherit-product, vendor/pixel/themepicker/products/themepicker.mk)",
):
    derp = replace_rule(derp_config, derp, rule, f"# Blossom debloat: {rule}")

gms_inherit = "$(call inherit-product, vendor/pixel/gms/products/gms.mk)"
derp = replace_rule(derp_config, derp, gms_inherit,
                    "WITH_GMS_COMMS_SUITE := false\n" + gms_inherit)

# Keep the Play stack, WebView/Trichrome, and the Google onboarding components.
gms = gms_config.read_text()
gms_overlays = "include vendor/pixel/gms/common/overlays.mk"
filters = r"""
PRODUCT_PACKAGES := $(filter \
    com.google.android.extservices com.google.android.gmssystem.prodvic \
    GoogleExtShared GoogleServicesFramework ModuleMetadataGoogle \
    Phonesky PrebuiltGmsCoreVic% AndroidPlatformServices \
    ConfigUpdater PartnerSetupPrebuilt GoogleRestorePrebuilt% \
    SetupWizardPrebuilt% SetupWizardPixelPrebuilt% \
    WebViewGoogle-Stub TrichromeLibrary-Stub \
    FilesPrebuilt StorageManagerGoogle \
    ,$(PRODUCT_PACKAGES))
PRODUCT_COPY_FILES := $(filter-out \
    %/Chrome.apk.gz \
    vendor/pixel/gms/common/proprietary/product/usr/srec/% \
    vendor/pixel/gms/common/proprietary/product/usr/share/ime/google/% \
    ,$(PRODUCT_COPY_FILES))

"""
gms = replace_rule(gms_config, gms, gms_overlays, filters + gms_overlays)

overrides_file = Path("device/xiaomi/blossom/remove_packages/Android.bp")
overrides = overrides_file.read_text()
# Retain these apps, including when excluded by an earlier build or device tree.
retained_packages = (
    "Accord", "OmniStyle", "DerpFestClocks-Words", "LMOSystemUIClock",
    "BatteryStatsViewer", "AxThemeStore", "DerpWalls",
)
retained_entries = {f'"{package}"' for package in retained_packages}
overrides = "".join(
    line for line in overrides.splitlines(keepends=True)
    if line.strip().removesuffix(",").rstrip() not in retained_entries
)
extra_packages = (
    "UdfpsAnimations", "UdfpsIcons", "GameSpace",
    "PrebuiltDeskClockGoogle_76007351", "PrebuiltDeskClockGoogle_76042511",
    "Changelog",
)
entries = {line.strip() for line in overrides.splitlines()}
extra_entries = [f'        "{package}",\n' for package in extra_packages
                 if f'"{package}",' not in entries]
if extra_entries:
    anchor = "    overrides: [\n"
    overrides = replace_rule(overrides_file, overrides, anchor, anchor + "".join(extra_entries))

derp_config.write_text(derp)
gms_config.write_text(gms)
overrides_file.write_text(overrides)
board_config.write_text(board)
PY

    lunch lineage_blossom-cp2a-user || return 1
    m installclean || return 1
    mka derp || return 1

    run_upload_derpfest
}

# ------------------------------------------------------------------------------
# Variant: crDroid (built on the AxionAOSP/lineage-23.2 source tree, with
# crDroid's feature-flag overlay files layered on top — same overlay paths
# crDroid's own docs use when adding cr_config.xml onto a non-crDroid tree)
# ------------------------------------------------------------------------------
run_crdroid() {
    common_prep
    rm -rf .repo/local_manifests packages/apps/Evolver vendor/extras
    repo init -u https://github.com/crdroidandroid/android.git -b 17.0 --git-lfs --depth=1
    git clone https://github.com/xc112lg/blossom_manifest.git -b 17 .repo/local_manifests

    sync_rom_sources

    #source <(curl -sf https://raw.githubusercontent.com/xc112lg/scripts/refs/heads/lunaris/rbe8.sh) >/dev/null 2>&1
    apply_soong_patches || return 1
    . build/envsetup.sh

common_env_exports

#cat >> device/xiaomi/blossom/device.mk << 'EOF'

#PRODUCT_PROPERTY_OVERRIDES += ro.adb.secure=0
#EOF

    lunch lineage_blossom-cp2a-user
    m installclean
    m bacon

    run_upload_crdroid

}

# ------------------------------------------------------------------------------
# Variant: AlphaDroid
# ------------------------------------------------------------------------------
run_alphadroid() {
    common_prep
    rm -rf .repo/local_manifests
    repo init -u https://github.com/alphadroid-project/manifest -b alpha-16.2 --git-lfs --depth=1
    git clone https://github.com/xc112lg/blossom_manifest.git -b 17 .repo/local_manifests
    sync_rom_sources
    sed -i 's/lineage_blossom/alpha_blossom/g' device/xiaomi/blossom/AndroidProducts.mk
    sed -i 's/^PRODUCT_NAME := lineage_blossom$/PRODUCT_NAME := alpha_blossom/' device/xiaomi/blossom/lineage_blossom.mk
    sed -i 's|vendor/lineage/|vendor/alpha/|g' device/xiaomi/blossom/lineage_blossom.mk
    grep '^PRODUCT_NAME' device/xiaomi/blossom/lineage_blossom.mk
    mv device/xiaomi/blossom/lineage_blossom.mk device/xiaomi/blossom/alpha_blossom.mk
    git clone https://github.com/AlphaDroid-Project/hardware_pixelworks_interfaces -b alpha-16.2 hardware/pixelworks/interfaces --depth 1
    sed -i '/^    hardware\/google\/interfaces \\$/a\    hardware/pixelworks/interfaces \\' device/xiaomi/blossom/device.mk
    #sed -i "\$a ro.alpha.maintainer=xc112lg | How's Your Day" device/xiaomi/blossom/system.prop
    #source <(curl -sf https://raw.githubusercontent.com/xc112lg/scripts/refs/heads/lunaris/rbe8.sh) >/dev/null 2>&1
    apply_soong_patches || return 1
    . build/envsetup.sh

    common_env_exports

    breakfast blossom
    m installclean
    brunch blossom

    run_upload_alphadroid
}

# ------------------------------------------------------------------------------
# Variant: ProjectInfinity-X
# ------------------------------------------------------------------------------
run_infinity() {
    common_prep
    rm -rf .repo/local_manifests prebuilts/misc/protobuf_vendorcompat
    repo init --no-repo-verify -u https://github.com/ProjectInfinity-X/manifest -b 17 -g default,-mips,-darwin,-notdefault --git-lfs --depth=1
    git clone https://github.com/xc112lg/blossom_manifest.git -b 17 .repo/local_manifests
    sync_rom_sources

export WITH_ADB_INSECURE=true
    cat build/soong/scripts/gen_build_prop.py

    # sed -i '\|vendor/extras/prebuilt/product/fonts,\$(TARGET_COPY_OUT_PRODUCT)/fonts|d' vendor/extras/evolution.mk
    # sed -i '/<string-array name="emoji_style_entries">/,/<\/string-array>/{/emoji_style_stock/!{/<item>/d}}' packages/apps/Evolver/res/values/evolution_arrays.xml
    # sed -i '/<string-array name="emoji_style_values">/,/<\/string-array>/{/<item>android<\/item>/!{/<item>/d}}' packages/apps/Evolver/res/values/evolution_arrays.xml
    # sed -i '/fonts_customization_emoji_\(ios\|samsung\|swiftui\|facebook\)\.xml/d' vendor/extras/evolution.mk

cat >> device/xiaomi/blossom/system.prop << 'EOF'

# INFI About Phone
ro.product.marketname=iPhone 18 Pro Max Fully Paid
ro.infinity.soc=A20 Pro
ro.infinity.camera=48MP + 48MP + 48MP
EOF

DM=device/xiaomi/blossom/device.mk

if grep -q '^PRODUCT_ENFORCE_VINTF_MANIFEST' "$DM"; then
    echo "skip: PRODUCT_ENFORCE_VINTF_MANIFEST already set"
else
    sed -i '/^PRODUCT_OTA_ENFORCE_VINTF_KERNEL_REQUIREMENTS := false$/a PRODUCT_ENFORCE_VINTF_MANIFEST := false' "$DM"
    echo "added PRODUCT_ENFORCE_VINTF_MANIFEST := false"
fi

grep -n 'VINTF' "$DM"

# sed -i 's|^DEVICE_FRAMEWORK_COMPATIBILITY_MATRIX_FILE|#DEVICE_FRAMEWORK_COMPATIBILITY_MATRIX_FILE|' device/xiaomi/blossom/BoardConfig.mk

echo 'SKIP_VINTF_COMPAT_CHECK := true' >> device/xiaomi/blossom/BoardConfig.mk

    sed -i 's/lineage_blossom/infinity_blossom/g' device/xiaomi/blossom/AndroidProducts.mk
    sed -i 's/^PRODUCT_NAME := lineage_blossom$/PRODUCT_NAME := infinity_blossom/' device/xiaomi/blossom/lineage_blossom.mk
    grep '^PRODUCT_NAME' device/xiaomi/blossom/lineage_blossom.mk

    # 1. Rename the makefile FIRST so subsequent modifications hit the right file
    mv device/xiaomi/blossom/lineage_blossom.mk device/xiaomi/blossom/infinity_blossom.mk

    # 2. Now perform modifications using the correct filename
    sed -i 's#$(call inherit-product, vendor/lineage/config/common_full_phone.mk)#$(call inherit-product, vendor/infinity/config/common_full_phone.mk)#' device/xiaomi/blossom/infinity_blossom.mk
    sed -i '$a -include vendor/evolution-priv/keys/keys.mk' device/xiaomi/blossom/infinity_blossom.mk
    sed -i '$a INFINITY_MAINTAINER := "xc112lg"' device/xiaomi/blossom/BoardConfig.mk
    sed -i '$a -include vendor/evolution-priv/keys/keys.mk' device/xiaomi/blossom/infinity_blossom.mk
    #source <(curl -sf https://raw.githubusercontent.com/xc112lg/scripts/refs/heads/lunaris/rbe8.sh) >/dev/null 2>&1
    apply_soong_patches || return 1
    . build/envsetup.sh

    common_env_exports

    lunch infinity_blossom-user
    m installclean
    m bacon

    run_upload_infinity
}

# ------------------------------------------------------------------------------
# Variant: LineageOS
# ------------------------------------------------------------------------------
run_lineage() {
    common_prep

    rm -rf .repo/local_manifests

    rm -rf .repo/local_manifests
    repo init -u https://github.com/LineageOS/android.git -b lineage-24.0 --git-lfs --depth=1
    git clone https://github.com/xc112lg/blossom_manifest.git -b 17 .repo/local_manifests
    sync_rom_sources
    #source <(curl -sf https://raw.githubusercontent.com/xc112lg/scripts/refs/heads/lunaris/rbe8.sh) >/dev/null 2>&1
    apply_soong_patches || return 1
    . build/envsetup.sh

common_env_exports

cat >> device/xiaomi/blossom/device.mk << 'EOF'

# INFI About Phone
$(call add-product-dex-preopt-module-config, mediatek-common, disable)
$(call add-product-dex-preopt-module-config, mediatek-framework, disable)
$(call add-product-dex-preopt-module-config, mediatek-ims-base, disable)
$(call add-product-dex-preopt-module-config, mediatek-ims-common, disable)
$(call add-product-dex-preopt-module-config, mediatek-ims-extension-plugin, disable)
$(call add-product-dex-preopt-module-config, mediatek-ims-legacy, disable)
$(call add-product-dex-preopt-module-config, mediatek-telecom-common, disable)
$(call add-product-dex-preopt-module-config, mediatek-telephony-base, disable)
$(call add-product-dex-preopt-module-config, mediatek-telephony-common, disable)
EOF

cat >> device/xiaomi/blossom/system.prop << 'EOF'

# INFI About Phone
persist.service.adb.enable=1
persist.service.debuggable=1
persist.sys.usb.config=mtp,adb
ro.adb.secure=0
EOF

    # sed -i '\|vendor/extras/prebuilt/product/fonts,\$(TARGET_COPY_OUT_PRODUCT)/fonts|d' vendor/extras/evolution.mk
    # sed -i '/<string-array name="emoji_style_entries">/,/<\/string-array>/{/emoji_style_stock/!{/<item>/d}}' packages/apps/Evolver/res/values/evolution_arrays.xml
    # sed -i '/<string-array name="emoji_style_values">/,/<\/string-array>/{/<item>android<\/item>/!{/<item>/d}}' packages/apps/Evolver/res/values/evolution_arrays.xml
    # sed -i '/fonts_customization_emoji_\(ios\|samsung\|swiftui\|facebook\)\.xml/d' vendor/extras/evolution.mk

#sed -i '/name: "ImsService",/,/^}/ s/privileged: true,/privileged: true,\n\tcompile_multilib: "32",/' vendor/xiaomi/blossom/Android.bp

    lunch lineage_blossom-cp2a-userdebug
    m installclean
    m bacon

    run_upload_lineage
}

# ------------------------------------------------------------------------------
# Variant: Lunaris AOSP
# ------------------------------------------------------------------------------
run_lunaris() {
    common_prep
    rm -rf .repo/local_manifests packages/apps/Evolver vendor/extras
    repo init -u https://github.com/Lunaris-AOSP/android -b 16.2 --git-lfs --depth=1
    git clone https://github.com/xc112lg/blossom_manifest.git -b main .repo/local_manifests
    sync_rom_sources

    #source <(curl -sf https://raw.githubusercontent.com/xc112lg/scripts/refs/heads/lunaris/rbe8.sh) >/dev/null 2>&1
    apply_soong_patches || return 1
    . build/envsetup.sh

    export ro.lunaris.maintainer=xc112lg
    common_env_exports
    sed -i "\$a ro.lunaris.maintainer=xc112lg | How's Your Day" device/xiaomi/blossom/system.prop

    lunch lineage_blossom-bp4a-user
    m installclean
    m bacon

    run_upload_lunaris
}

# ------------------------------------------------------------------------------
# Variant: AxionAOSP
# ------------------------------------------------------------------------------
run_axion() {
    common_prep
    rm -rf .repo/local_manifests
    repo init -u https://github.com/AxionAOSP/android.git -b lineage-23.2 --git-lfs --depth=1
    git clone https://github.com/xc112lg/blossom_manifest.git -b 17 .repo/local_manifests
    sync_rom_sources

    #source <(curl -sf https://raw.githubusercontent.com/xc112lg/scripts/refs/heads/lunaris/rbe8.sh) >/dev/null 2>&1
    apply_soong_patches || return 1
    . build/envsetup.sh
    sed -i '/^cc_prebuilt_library_shared {$/{N;/name: "libutils-v30",/{:a;N;/\n}$/!ba;d}}' hardware/lineage/compat/Android.bp
    sed -i '$a AXION_MAINTAINER := xc112lg' device/xiaomi/blossom/lineage_blossom.mk
    common_env_exports
    export TARGET_IS_LOW_RAM=true
    #lunch lineage_blossom-bp4a-user
   # m installclean
    axion blossom user va
    m installclean
    ax -br
    run_upload_axion
}

# ------------------------------------------------------------------------------
# Variant: MistOS
# ------------------------------------------------------------------------------
run_mist() {
    common_prep
    rm -rf .repo/local_manifests
    repo init -u https://github.com/Project-Mist-OS/manifest.git -b 17.0 --git-lfs --depth=1
    git clone https://github.com/xc112lg/blossom_manifest.git -b 17 .repo/local_manifests
    sync_rom_sources
    #source <(curl -sf https://raw.githubusercontent.com/xc112lg/scripts/refs/heads/lunaris/rbe8.sh) >/dev/null 2>&1
    apply_soong_patches || return 1
    . build/envsetup.sh

common_env_exports

cat >> device/xiaomi/blossom/system.prop << 'EOF'

# INFI About Phone
ro.mist.display=1320 x 2868, 120 hz
ro.mist.battery=5567mah
ro.mist.soc=Apple A20 Pro
ro.mist.camera=48MP + 48MP + 48MP
ro.mist.front=18MP
ro.mist.platform=A20 Pro (2nm)
ro.mist.screen=6.9' Super Retina XDR OLED
ro.mist.device.name=iPhone 18 Pro Max Fully Paid
EOF

    mistify blossom user
    m installclean
    mist b

    run_upload_mist
}

# ------------------------------------------------------------------------------
# Variant: PenguinOS
# ------------------------------------------------------------------------------
install_penguin_bootanimation() (
    local dest=vendor/aospa/bootanimation/bootanimation.zip
    local url='https://gitlab.com/dtiven13/test3/-/raw/main/bootanimation.zip'
    local sha=b4ebc9a8bf010b54690bca1f4c2d3e1a997a40a9f67bd01b98060a8aff59db3c
    local tmp
    if [[ -f "$dest" ]] && echo "$sha  $dest" | sha256sum --check --status; then
        return 0
    fi
    tmp=$(mktemp "$dest.XXXXXX") || return 1
    trap 'rm -f -- "$tmp"' EXIT
    curl -fsSL --retry 3 --max-time 300 "$url" -o "$tmp" || return 1
    echo "$sha  $tmp" | sha256sum --check --status || return 1
    chmod 644 "$tmp" && mv -f -- "$tmp" "$dest"
)

patch_penguin_ota_targets() {
    local script=vendor/aospa/build.sh
    # package_name.py needs the ZIP, while otapackage only requires its directory.
    if grep -Fqx '    m otapackage target-files-package "$CMD"' "$script"; then
        return 0
    fi
    if ! grep -Fqx '    m otapackage "$CMD"' "$script"; then
        echo "Could not locate the PenguinOS OTA build command in $script" >&2
        return 1
    fi
    sed -i 's/^    m otapackage "\$CMD"$/    m otapackage target-files-package "$CMD"/' "$script"
}

patch_penguin_wallpaper() (
    local tmp
    local base=https://raw.githubusercontent.com/xc112lg/blossom_releases/91ebcf807bcfc6ad7072da04137420925c4a4c7d
    tmp=$(mktemp -d) || return 1
    trap 'rm -rf -- "$tmp"' EXIT
    local settings=packages/apps/Settings
    curl -fsSL --retry 3 --max-time 60 "$base/blossom-penguin-mp4.patch" -o "$tmp/mp4.patch" || return 1
    if git -C "$settings" apply --reverse --check "$tmp/mp4.patch" 2>/dev/null; then
        return 0
    fi
    # An incremental checkout may already have the original GIF renderer.
    curl -fsSL --retry 3 --max-time 60 "$base/blossom-penguin-gif.patch" -o "$tmp/gif.patch" || return 1
    if ! git -C "$settings" apply --reverse --check "$tmp/gif.patch" 2>/dev/null; then
        git -C "$settings" apply "$tmp/gif.patch" || return 1
    fi
    git -C "$settings" apply "$tmp/mp4.patch"
)

run_penguinos() {
    common_prep
    rm -rf .repo/local_manifests
    repo init -u https://github.com/Project-PenguinOS/manifest.git -b celerity  --git-lfs --depth=1
    git clone https://github.com/xc112lg/blossom_manifest.git -b aospa .repo/local_manifests || return 1
    sync_rom_sources

    patch_penguin_ota_targets || return 1
    patch_penguin_wallpaper || return 1
    install_penguin_bootanimation || {
        echo "Could not install the verified PenguinOS boot animation. Stopping build."
        return 1
    }
    apply_soong_patches || return 1
    . build/envsetup.sh
    common_env_exports

    # Avoid staging a previous PenguinOS build after an incremental rebuild.
    rm -f -- out/target/product/blossom/PenguinOS-*-blossom.zip \
        out/target/product/blossom/aospa_blossom-ota.zip || return 1
    ./rom-build.sh blossom --build-type user --vanilla || return 1

    run_upload_penguinos
}

run_upload_penguinos() {
    stage_artifacts
    release_and_notify \
        "PenguinOS-17-$(date '+%Y%m%d')" \
        "https://github.com/xc112lg/banner/raw/refs/heads/main/peguinos-2.png" \
        "PenguinOS 17" \
        "PenguinOS" \
        "NFC not working" \
        "Drop NFC completly
Fixed DT2W" \
        "Debloated
Signed
Includes MIUI Camera,Lunari Dolby
Stock Kernel
Builder dont check its own build due to 2Gb device "
}

# ------------------------------------------------------------------------------
# Variant: RisingOS Revived
# ------------------------------------------------------------------------------
configure_rising_default_fonts() {
    python3 - <<'PY'
from pathlib import Path
import re
import xml.etree.ElementTree as ET

addons = Path("vendor/addons")
config = addons / "config.mk"
font_config = addons / "prebuilt/product/etc/fonts_customization.xml"
font_dir = addons / "prebuilt/product/fonts"
themes = Path("packages/apps/Personalizations/res/xml/rising_settings_themes.xml")

tree = ET.parse(font_config)
root = tree.getroot()
for entry in list(root):
    if not entry.get("name", "").startswith(("google-sans", "variable-")):
        root.remove(entry)
fonts = sorted({font.text.strip() for font in root.iter("font")
                if font.text and (font_dir / font.text.strip()).is_file()})
if not {"GoogleSans-Regular.ttf", "GoogleSans-Italic.ttf"}.issubset(fonts):
    raise SystemExit("Cannot identify the default RisingOS fonts.")

makefile = config.read_text()
makefile, sections = re.subn(
    r"(?ms)^# Fonts\n.*?(?=^# Icon Packs\n)",
    "# Fonts\nPRODUCT_PACKAGES += fonts_customization.xml\n\n",
    makefile,
)
copy_all = "$(call find-copy-subdir-files,*,vendor/addons/prebuilt/product/fonts,$(TARGET_COPY_OUT_PRODUCT)/fonts)"
if sections != 1:
    raise SystemExit("Cannot identify the RisingOS font overlay list.")
if makefile.count(copy_all) == 1:
    copies = " ".join(
        f"vendor/addons/prebuilt/product/fonts/{font}:$(TARGET_COPY_OUT_PRODUCT)/fonts/{font}"
        for font in fonts
    )
    makefile = makefile.replace(copy_all, copies)
elif not all(f"$(TARGET_COPY_OUT_PRODUCT)/fonts/{font}" in makefile for font in fonts):
    raise SystemExit("Cannot identify the RisingOS font copy rule.")

layout = themes.read_text()
layout, removed = re.subn(
    r'(?ms)^([ \t]*)<[^\s<>]+\s+android:key="persist\.sys\.ax_emoji_style"[^<>]*/>\n?',
    "",
    layout,
)
if "persist.sys.ax_emoji_style" in layout or removed > 1:
    raise SystemExit("Cannot remove the RisingOS emoji picker safely.")
ET.fromstring(layout)

config.write_text(makefile)
tree.write(font_config, encoding="utf-8", xml_declaration=True)
themes.write_text(layout)
print("RisingOS default fonts only: extra font overlays and the emoji picker are excluded.")
PY
}

patch_rising_openssl_visibility() {
    local file
    for file in external/rust/crates/openssl/{Android.bp,cargo_embargo.json}; do
        if grep -Eq '^[[:space:]]*"//system/security/keystore2",?[[:space:]]*$' "$file"; then
            echo "Keystore2 already has OpenSSL visibility in $file"
            continue
        fi
        if ! grep -Eq '^[[:space:]]*"//system/security/keystore2/tests",' "$file"; then
            echo "Missing Keystore2 test visibility entry in $file" >&2
            return 1
        fi
        sed -i 's|^\([[:space:]]*\)"//system/security/keystore2/tests",|\1"//system/security/keystore2",\n&|' "$file" || return 1
    done
}

apply_rising_r8_pool_fix() (
    local pool_patch
    pool_patch=$(mktemp) || return 1
    trap 'rm -f -- "$pool_patch"' EXIT
    curl -fsSL https://raw.githubusercontent.com/xc112lg/blossom_releases/refs/heads/17-evolution-qpr2/0001-rising-avoid-duplicate-r8-pool.patch \
        -o "$pool_patch" || return 1
    if git -C build/soong apply --reverse --check "$pool_patch" >/dev/null 2>&1; then
        echo "RisingOS R8 pool fix already applied, skipping."
    else
        git -C build/soong apply --check "$pool_patch" || return 1
        git -C build/soong am "$pool_patch" || return 1
    fi
)

reset_rising_build_environment() {
    local rising_top rising_path rising_entry rising_var
    rising_top=$(pwd -P) || return 1
    [ -f "$rising_top/build/make/core/envsetup.mk" ] || return 1
    rising_path=
    local -a rising_paths
    IFS=: read -r -a rising_paths <<< "$PATH"
    for rising_entry in "${rising_paths[@]}"; do
        case "$rising_entry" in
            *build/soong/bin|*build/soong/bin/)
                [ "$rising_entry" = "$rising_top/build/soong/bin" ] || continue
                ;;
        esac
        rising_path+="${rising_path:+:}$rising_entry"
    done
    export PATH="$rising_path"
    export TOP="$rising_top" ANDROID_BUILD_TOP="$rising_top"
    unset TARGET_PRODUCT TARGET_RELEASE TARGET_BUILD_VARIANT TARGET_BUILD_TYPE
    unset BUILD_VAR_CACHE_READY cached_vars cached_abs_vars
    while IFS= read -r rising_var; do
        unset "$rising_var"
    done < <(compgen -A variable var_cache_; compgen -A variable abs_var_cache_)
}

run_risingos() {
    common_prep || return 1
    repo init -u https://github.com/RisingOS-Revived/android.git -b seventeen-qpr2 --git-lfs --depth=1 || return 1
    clone_evolution_local_manifest || return 1
    sync_rom_sources || return 1
    patch_rising_openssl_visibility || return 1
    apply_soong_patches_q2 || return 1
    apply_rising_r8_pool_fix || return 1
    reset_rising_build_environment || return 1
    . build/envsetup.sh || return 1
    common_env_exports rbe_env_qpr2.sh || return 1
    reset_rising_build_environment || return 1

    export WITH_GMS=false
    export RISING_DEFAULT_FONTS_ONLY=true
    if [ "${RISING_DEFAULT_FONTS_ONLY:-}" = true ]; then
        configure_rising_default_fonts || return 1
    fi
    if grep -q '^RisingMaintainer=' device/xiaomi/blossom/system.prop; then
        sed -i 's/^RisingMaintainer=.*/RisingMaintainer="xc112lg"/' device/xiaomi/blossom/system.prop || return 1
    else
        cat >> device/xiaomi/blossom/system.prop << 'EOF' || return 1

RisingMaintainer="xc112lg"
EOF
    fi
    # The OTA banner needs the resolved device name from the target properties.
    sed -i 's/device = target_info.GetBuildProp("ro\.build\.product")/device = target_info.GetBuildProp("ro.product.device")/' \
        build/make/tools/releasetools/non_ab_ota.py || return 1
    riseup blossom user || return 1
    rise b || return 1
    run_upload_risingos
}

# ------------------------------------------------------------------------------
# Stage 1 (equivalent of upevo.sh): clone the target repo and copy build output
# into it. Sets STAGE_DIR to the directory to cd into for stage 2.
# ------------------------------------------------------------------------------
stage_artifacts() {
    local repo="${RELEASE_REPO:-blossom_releases}"

    local built_zips=(out/target/product/*/*.zip)
    if [[ "$TARGET" == penguinos ]]; then
        built_zips=(out/target/product/blossom/PenguinOS-*-blossom.zip)
        if [[ ${#built_zips[@]} -ne 1 || ! -s "${built_zips[0]}" ]]; then
            echo "Expected one nonempty PenguinOS Blossom release ZIP in the product directory." >&2
            exit 1
        fi
    fi
    if [ ${#built_zips[@]} -eq 0 ]; then
        echo "✗ No built zip found under out/target/product/*/ — did the build succeed?" >&2
        exit 1
    fi

    rm -rf "$repo"
    git clone -q "https://github.com/xc112lg/${repo}" >/dev/null 2>&1

    cp -- "${built_zips[@]}" "$repo/" || exit 1
    cp out/target/product/*/*.tar "$repo/" 2>/dev/null || true

    cd "$repo"

    # Keep the release ZIP and drop duplicate OTA ZIPs from upload staging.
    case "$TARGET" in
        lineage|axion|risingos|penguinos) rm -f -- *-ota.zip ;;
    esac
}

# ------------------------------------------------------------------------------
# Stage 2 (equivalent of multi_upload3.sh): GitHub release + Telegram notify.
# Only the handful of fields that actually differ between ROMs (title, banner,
# issues/fixes/notes bullets, hashtag) are passed in — everything else in the
# Telegram message comes from the one shared TEMPLATE below.
# ------------------------------------------------------------------------------
release_and_notify() {
    local version_default="$1"
    local banner_image="$2"
    local title="$3"
    local hashtag="$4"
    local issues="$5"
    local fixes="$6"
    fixes="${fixes:+$fixes$'\n'}Fixed GApps installation"
    local notes="$7"
    local github_repo_default="${RELEASE_REPO:-blossom_releases}"

    local telegram_message
    read -r -d '' telegram_message << TEMPLATE || true
<b>{{TITLE}} | UNOFFICIAL📱</b>

<b>Device:</b>Blossom
<b>👨‍💻 Builder:</b> <a href="http://t.me/xc112lg">xc112lg</a>
<b>🤖 Android Version:</b> 17
<b>📅 Build Date:</b> {{BUILD_DATE}}
<b>⚙️ <a href="{{CHANGELOG_URL}}">Changelog</a></b>
<b>📸 <a href="https://t.me/xc112lgblossomsc">Screenshots</a></b>

{{DOWNLOADS_SECTION}}

<b>🐞 Issues:</b>
{{ISSUES}}

<b>🐞 Changes:</b>
{{FIXES}}

<b>📝 Notes:</b>
Default smallest width is 399 dp
{{NOTES}}

<b>❤️ Credits & Thanks:</b>
@HaiKitoo and 0kaarun for trees
zyexro and @dre698 for kernel
@Yohanyuan for audio fix
@astechpro20 for msg template
Yui Onanii, fukiame, @snnbyyds, @Sushrut1101, xiaomi-blossom-dev contributors for base tree
kudos to crave.io 
@Anna_Choudhary for the build server
@okaarunh & @Yohanyuan @a12bbb1 @aq0u0ba (banner) for their help
Crdroid Blossom team

<b>🌐 Stay Updated:</b>
📢 @xc112lgblossomupdate
📢 @xc112lgblossomupdate1

#blossom #UNOFFICIAL #{{HASHTAG}} #lunaridolby #Rom
TEMPLATE

    telegram_message="${telegram_message//\{\{TITLE\}\}/$title}"
    telegram_message="${telegram_message//\{\{HASHTAG\}\}/$hashtag}"
    telegram_message="${telegram_message//\{\{ISSUES\}\}/$issues}"
    telegram_message="${telegram_message//\{\{FIXES\}\}/$fixes}"
    telegram_message="${telegram_message//\{\{NOTES\}\}/$notes}"

    export LC_ALL=en_US.UTF-8
    export LANG=en_US.UTF-8

    if ! command -v gh &> /dev/null; then
        echo "GitHub CLI 'gh' not found. Downloading and installing..."
        wget -q https://github.com/cli/cli/releases/download/v2.40.1/gh_2.40.1_linux_amd64.tar.gz
        tar -xf gh_2.40.1_linux_amd64.tar.gz
        sudo mv gh_*_linux_amd64/bin/gh /usr/local/bin/ >/dev/null 2>&1
        echo "GitHub CLI 'gh' installed successfully."
    else
        echo "GitHub CLI 'gh' is already installed."
    fi

    if ! gh auth status &> /dev/null; then
        gh auth login --with-token "$GH_TOKEN" >/dev/null 2>&1
    else
        echo "Already authenticated with GitHub."
    fi

    local version="${custom_version:-$version_default}"
    local base_version="$version"
    local suffix=1

    # Never delete an existing tag/release. If the tag already exists locally,
    # on origin, or as a GitHub release, bump a numeric suffix (+1) until free.
    while gh release view "$version" &> /dev/null \
        || git rev-parse -q --verify "refs/tags/$version" &> /dev/null \
        || git ls-remote --exit-code --tags origin "refs/tags/$version" &> /dev/null; do
        version="${base_version}-${suffix}"
        suffix=$((suffix + 1))
    done
    echo "Using release tag: $version"

    git tag -a "$version" -m "Release $version"
    git push origin "$version" -q >/dev/null 2>&1

    declare -a filenames
    filenames=(*.zip *.img *.txt *.json)

    if ! gh release create "$version" --title "Release $version" --notes "Release notes" >/dev/null 2>&1; then
        echo "Error: Failed to create the release." >&2
        exit 1
    fi

    for filename in "${filenames[@]}"; do
        if ! gh release upload "$version" "$filename" --clobber >/dev/null 2>&1; then
            echo "⚠ Failed to upload $filename — continuing" >&2
        fi
    done

    echo "Files uploaded successfully."

    # ============================================
    # TELEGRAM NOTIFICATION
    # ============================================
    echo "Preparing to send Telegram notification..."

    local RELEASE_TAG="$version"
    local GITHUB_REPO="${GITHUB_REPO:-$github_repo_default}"

    declare -a FILE_ENTRIES
    for filename in "${filenames[@]}"; do
        if [ -f "$filename" ]; then
            local download_url="https://github.com/$GITHUB_OWNER/$GITHUB_REPO/releases/download/$RELEASE_TAG/$filename"
            local file_size
            file_size=$(du -h "$filename" 2>/dev/null | cut -f1)
            FILE_ENTRIES+=("${filename}|${download_url}|${file_size}")
        fi
    done

    local CHANGELOG_URL="https://t.me/ProjectInfinityX/1882"

    if [ -n "${TELEGRAPH_TOKEN:-}" ]; then
        local CHANGELOG_CONTENT
        CHANGELOG_CONTENT=$(curl -fsSL \
            "https://raw.githubusercontent.com/Evolution-X/changelog/refs/heads/bka/changelogs/LATEST.txt" 2>/dev/null)

        if [ -n "$CHANGELOG_CONTENT" ]; then
            local TELEGRAPH_RESPONSE
            TELEGRAPH_RESPONSE=$(curl -s \
                -X POST "https://api.telegra.ph/createPage" \
                -d "access_token=$TELEGRAPH_TOKEN" \
                --data-urlencode "title=Changelog $(date '+%Y-%m-%d')" \
                --data-urlencode "author_name=xc112lg" \
                --data-urlencode "content=[{\"tag\":\"pre\",\"children\":[$(jq -Rs . <<< "$CHANGELOG_CONTENT")]}]")

            CHANGELOG_URL=$(echo "$TELEGRAPH_RESPONSE" | jq -r '.result.url // empty')
            if [ -n "$CHANGELOG_URL" ]; then
                echo "✓ Changelog uploaded: $CHANGELOG_URL"
            else
                CHANGELOG_URL="https://t.me/ProjectInfinityX/1882"
                echo "⚠ Failed to create Telegraph page" >&2
            fi
        fi
    fi

    local DOWNLOADS_SECTION="
<b>📥 Downloads:</b>"

    for file_entry in "${FILE_ENTRIES[@]}"; do
        local filename="${file_entry%%|*}"
        local remaining="${file_entry#*|}"
        local url="${remaining%%|*}"
        local size="${remaining##*|}"

        local label="File"
        local download_links=""

        if [[ "$filename" == *"Vanilla"* ]] || [[ "$filename" == *"vanilla"* ]]; then
            label="📱 Vanilla ROM"
            download_links="<a href=\"${url}\">GitHub</a>"
        elif [[ "$filename" == *"GApps"* ]] || [[ "$filename" == *"gapps"* ]]; then
            label="🎯 GApps Package"
            download_links="<a href=\"${url}\">GitHub</a> | <a href=\"https://sourceforge.net/projects/nikgapps/files/Releases/Android-16/\">SourceForge</a>"
        elif [[ "$filename" == *"recovery"* ]] || [[ "$filename" == *"Recovery"* ]]; then
            label="🔧 Recovery Image"
            download_links="<a href=\"${url}\">Download</a>"
        elif [[ "$filename" == *.zip ]]; then
            label="📦 ROM Package"
            download_links="<a href=\"${url}\">Download</a>"
        elif [[ "$filename" == *.img ]]; then
            label="💾 Image File"
            download_links="<a href=\"${url}\">Download</a>"
        fi

        DOWNLOADS_SECTION+="
🔹 ${label} - ${download_links} (${size})"
    done

    DOWNLOADS_SECTION+="
🔹 🎯 GApps Package <a href=\"https://t.me/xc112lgblossomupdate1/897/\">Bitgapps</a>"

    DOWNLOADS_SECTION+="


<b>📲 <a href=\"https://telegra.ph/flashing-instruction-11-15\">Installation Guide</a></b>"

    # Substitute placeholders now that CHANGELOG_URL/DOWNLOADS_SECTION are known
    telegram_message="${telegram_message//\{\{CHANGELOG_URL\}\}/$CHANGELOG_URL}"
    telegram_message="${telegram_message//\{\{DOWNLOADS_SECTION\}\}/$DOWNLOADS_SECTION}"
    telegram_message="${telegram_message//\{\{BUILD_DATE\}\}/$(date '+%d/%m/%y')}"

    if [ -z "${TELEGRAM_BOT_TOKEN:-}" ] || [ -z "${TELEGRAM_CHAT_ID:-}" ]; then
        echo "⚠ Telegram credentials not set. Skipping Telegram notification." >&2
    else
        echo "Sending Telegram notification..."

        local -a telegram_photo=(--form-string "photo=$banner_image")
        local banner_dir="" image_tool=""
        if command -v magick >/dev/null 2>&1; then
            image_tool=magick
        elif command -v convert >/dev/null 2>&1; then
            image_tool=convert
        fi
        if [[ -n "$image_tool" ]] && banner_dir=$(mktemp -d); then
            if curl -fsSL --max-time 30 "$banner_image" -o "$banner_dir/source" &&
               "$image_tool" "$banner_dir/source[0]" -resize 50% -strip -quality 85 "$banner_dir/banner.jpg"; then
                telegram_photo=(-F "photo=@$banner_dir/banner.jpg;type=image/jpeg")
            else
                echo "Could not resize the Telegram banner; using the original URL." >&2
            fi
        else
            echo "Could not start Telegram banner resizing; using the original URL." >&2
        fi

        local MSG_LENGTH=${#telegram_message}
        echo "Message length: $MSG_LENGTH characters"
        local CAPTION_LIMIT=3500
        local FALLBACK=0

        if [ $MSG_LENGTH -le $CAPTION_LIMIT ]; then
            echo "✓ Message fits in caption - sending merged (image + text in one)"
            local RESPONSE
            RESPONSE=$(curl -sS \
                --form-string "chat_id=$TELEGRAM_CHAT_ID" \
                "${telegram_photo[@]}" \
                --form-string "caption=$telegram_message" \
                --form-string "parse_mode=HTML" \
                "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/sendPhoto")

            if echo "$RESPONSE" | grep -q '"ok":true'; then
                echo "✓ Telegram notification sent successfully (merged)!"
            else
                echo "⚠ Merged send failed, trying fallback..." >&2
                FALLBACK=1
            fi
        else
            echo "⚠ Message too long for caption ($MSG_LENGTH > $CAPTION_LIMIT)" >&2
            echo "✓ Using fallback: Sending image + text as separate messages"
            FALLBACK=1
        fi

        if [ "$FALLBACK" == "1" ]; then
            echo "Sending image first..."
            curl -sS \
                --form-string "chat_id=$TELEGRAM_CHAT_ID" \
                "${telegram_photo[@]}" \
                "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/sendPhoto" > /dev/null

            echo "Sending full message..."
            local TEMP_JSON
            TEMP_JSON=$(mktemp)
            cat > "$TEMP_JSON" << JSONEOF
{
    "chat_id": $TELEGRAM_CHAT_ID,
    "text": $(printf '%s\n' "$telegram_message" | jq -R -s .),
    "parse_mode": "HTML"
}
JSONEOF
            local RESPONSE
            RESPONSE=$(curl -s -X POST \
                -H "Content-Type: application/json" \
                -d @"$TEMP_JSON" \
                "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/sendMessage")
            rm -f "$TEMP_JSON"

            if echo "$RESPONSE" | grep -q '"ok":true'; then
                echo "✓ Telegram notification sent successfully (fallback)!"
            else
                echo "✗ Failed to send Telegram notification" >&2
                echo "Response: $RESPONSE" >&2
            fi
        fi
        if [[ -n "$banner_dir" ]]; then
            rm -f -- "$banner_dir/source" "$banner_dir/banner.jpg"
            rmdir -- "$banner_dir"
        fi
    fi

    echo "✓ Release complete!"
}

# ------------------------------------------------------------------------------
# Variant configs
# ------------------------------------------------------------------------------
run_upload_evolution() {
    stage_artifacts
    release_and_notify \
        "EvolutionX-17.0-$(date '+%Y%m%d')" \
        "https://raw.githubusercontent.com/xc112lg/banner/main/evolution.png" \
        "EvolutionX-17.0" \
        "Evolution-X" \
        "NFC not working" \
        "Drop NFC completly" \
        "Debloated
Nadeko Kernel
Builder dont check its own build"
}

run_upload_derpfest() {
    stage_artifacts
    release_and_notify \
        "DerpFest-17-$(date '+%Y%m%d')" \
        "https://raw.githubusercontent.com/xc112lg/banner/main/derpfest.png" \
        "DerpFest 17" \
        "DerpFest" \
        "NFC not working" \
        "Drop NFC completly" \
        "GMS BUILD DONT INSTALL GAPPS
Debloated
Nadeko Kernel
Builder dont check its own build"
}

run_upload_crdroid() {
    stage_artifacts
    release_and_notify \
        "crDroid-$(date '+%Y%m%d')" \
        "https://raw.githubusercontent.com/xc112lg/banner/main/crDroid.png" \
        "crDroid" \
        "crDroid" \
        "NFC not working" \
        "Drop NFC completly" \
        "Debloated
Nadeko Kernel
Builder dont check its own build"
}

run_upload_alphadroid() {
    stage_artifacts
    release_and_notify \
        "AlphaDroid-16.2-$(date '+%Y%m%d')" \
        "https://github.com/AlphaDroid-Project.png" \
        "AlphaDroid 16.2" \
        "AlphaDroid" \
        "NFC not working" \
        "NFC not working" \
        "Drop NFC completly" \
        "Debloated
Nadeko Kernel
Builder dont check its own build"
}

run_upload_mist() {
    stage_artifacts
    release_and_notify \
        "MistOS-$(date '+%Y%m%d')" \
        "https://raw.githubusercontent.com/xc112lg/banner/main/MistOS.png" \
        "MistOS" \
        "MistOS" \
        "NFC not working" \
        "Drop NFC completly" \
        "Debloated
Nadeko Kernel
Builder dont check its own build"
}

run_upload_infinity() {
    stage_artifacts
    release_and_notify \
        "InfinityX-17-$(date '+%Y%m%d')" \
        "https://raw.githubusercontent.com/xc112lg/banner/main/Project_Infinity_X.png" \
        "ProjectInfinity-X" \
        "InfinityX" \
        "NFC not working" \
        "Drop NFC completly" \
        "Debloated
Sashimi Kernel
Builder dont check its own build"
}

run_upload_lineage() {
    stage_artifacts
    release_and_notify \
        "lineage-24.0-$(date '+%Y%m%d')" \
        "https://raw.githubusercontent.com/xc112lg/banner/main/lineageos.png" \
        "Lineage-24.0" \
        "lineage-24.0" \
        "NFC not working" \
        "Drop NFC completly" \
        "Debloated
Nadeko Kernel
Builder dont check its own build"
}

run_upload_lunaris() {
    stage_artifacts
    release_and_notify \
        "LunarisAOSP-$(date '+%Y%m%d')" \
        "https://raw.githubusercontent.com/xc112lg/banner/main/LunarisAOSP.png" \
        "LunarisAOSP 16.2" \
        "LunarisAOSP" \
        "NFC not working" \
        "Drop NFC completly" \
        "Debloated
Nadeko Kernel
Builder dont check its own build"
}

run_upload_axion() {
    stage_artifacts
    release_and_notify \
        "AxionAOSP-$(date '+%Y%m%d')" \
        "https://avatars.githubusercontent.com/u/197447202?s=200&v=4" \
        "AxionAOSP" \
        "AxionAOSP" \
        "NFC not working" \
        "Drop NFC completly" \
        "Debloated
Nadeko Kernel
Builder dont check its own build"
}

run_upload_risingos() {
    stage_artifacts
    release_and_notify \
        "RisingOS-Revived-17-$(date '+%Y%m%d')" \
        "https://raw.githubusercontent.com/xc112lg/banner/main/RisingOS.png" \
        "RisingOS Revived 17" \
        "RisingOSRevived" \
        "NFC not working" \
        "Drop NFC completly
Remove font showing up on setting" \
        "Debloated
Nadeko Kernel
Builder dont check its own build"
}

# ------------------------------------------------------------------------------
# Dispatch
# ------------------------------------------------------------------------------
if ! command -v python3 >/dev/null; then
    echo "Python 3 is required to redact build output."
    exit 1
fi
exec > >(redact_build_output) 2>&1
load_env
set +x
exec > >(redact_build_output) 2>&1

if [ "$MODE" = "upload" ]; then
    echo "▶ Starting blossom upload-only: $TARGET"
    case "$TARGET" in
        evolution) run_upload_evolution ;;
        lineage)   run_upload_lineage ;;
        lunaris)   run_upload_lunaris ;;
        axion)     run_upload_axion ;;
        crdroid)   run_upload_crdroid ;;
        derpfest)  run_upload_derpfest ;;
        alphadroid) run_upload_alphadroid ;;
        mist)      run_upload_mist ;;
        infinity)  run_upload_infinity ;;
        penguinos) run_upload_penguinos ;;
        risingos)  run_upload_risingos ;;
    esac
    echo "✓ Finished blossom upload-only: $TARGET"
else
    echo "▶ Starting blossom build: $TARGET"
    case "$TARGET" in
        evolution) run_evolution || exit $? ;;
        lineage)   run_lineage || exit $? ;;
        lunaris)   run_lunaris || exit $? ;;
        axion)     run_axion || exit $? ;;
        crdroid)   run_crdroid || exit $? ;;
        derpfest)  run_derpfest || exit $? ;;
        alphadroid) run_alphadroid || exit $? ;;
        mist)      run_mist || exit $? ;;
        infinity)  run_infinity || exit $? ;;
        penguinos) run_penguinos || exit $? ;;
        risingos)  run_risingos || exit $? ;;
    esac
    echo "✓ Finished blossom build: $TARGET"
fi

cd -
#rm -rf .env device/xiaomi
echo "Contents of device/ after cleanup:"
ls device
