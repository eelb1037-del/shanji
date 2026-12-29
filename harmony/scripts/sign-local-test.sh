#!/bin/sh
# 本机测试机（OpenHarmony 测试根证书受信任环境）自签名脚本。
# 仅适用于像当前 MateBook Pro S 测试/log 构建、系统信任 OpenHarmony Application Root CA 的设备；
# 普通商用 HarmonyOS 设备请改用华为开发者证书和 Profile。
set -e

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
CORE_DIR="${MDREADER_CORE_DIR:-$ROOT_DIR/..}"
VERSION=$(node -p "require('$CORE_DIR/package.json').version")
node "$ROOT_DIR/scripts/sync-version.mjs"
LIB_DIR="/data/storage/el2/base/files/cmdtools/command-line-tools/sdk/default/openharmony/toolchains/lib"
JAVA_BIN="$HOME/.harmonybrew/opt/openjdk/bin/java"
UDID="${1:-98004FB2F361D45ADB10EF974A93308C18D5B02DB29B1A9D947025C2020BE53D}"

mkdir -p "$ROOT_DIR/signing" "$ROOT_DIR/dist"

# 1) 根据本机 UDID 生成调试 Profile JSON（有效期 5 年）
python3 - "$UDID" "$ROOT_DIR/signing/profile-debug.json" <<'PY'
import json, sys, time
udid, out = sys.argv[1], sys.argv[2]
src = '/data/storage/el2/base/files/cmdtools/command-line-tools/sdk/default/openharmony/toolchains/lib/UnsgnedDebugProfileTemplate.json'
d = json.load(open(src))
now = int(time.time())
d['validity'] = {'not-before': now - 3600, 'not-after': now + 365 * 24 * 3600 * 5}
d['bundle-info']['bundle-name'] = 'com.shanji.local'
d['bundle-info']['developer-id'] = 'Shanji Local'
d['debug-info']['device-ids'] = [udid]
open(out, 'w').write(json.dumps(d, ensure_ascii=False, indent=2))
PY

# 2) 用 OpenHarmony SDK 测试调试 Profile 证书签名
"$LIB_DIR/hap-sign-tool" sign-profile -mode localSign \
  -keyAlias 'OpenHarmony Application Profile Debug' -keyPwd 123456 -keystorePwd 123456 \
  -keystoreFile "$LIB_DIR/OpenHarmony.p12" \
  -profileCertFile "$LIB_DIR/OpenHarmonyProfileDebug.pem" \
  -inFile "$ROOT_DIR/signing/profile-debug.json" \
  -outFile "$ROOT_DIR/signing/Shanji-debug.p7b" \
  -signAlg SHA256withECDSA

# 3) 对未签名 HAP 签名
"$LIB_DIR/hap-sign-tool" sign-app -mode localSign \
  -keyAlias 'OpenHarmony Application Release' -keyPwd 123456 -keystorePwd 123456 \
  -keystoreFile "$LIB_DIR/OpenHarmony.p12" \
  -appCertFile "$LIB_DIR/OpenHarmonyApplication.pem" \
  -profileFile "$ROOT_DIR/signing/Shanji-debug.p7b" \
  -signAlg SHA256withECDSA -compatibleVersion 17 \
  -inFile "$ROOT_DIR/dist/Shanji-${VERSION}-unsigned.hap" \
  -outFile "$ROOT_DIR/dist/Shanji-${VERSION}-debug-signed.hap"

echo "Signed: $ROOT_DIR/dist/Shanji-${VERSION}-debug-signed.hap"
