#!/bin/bash
set -euo pipefail

PACKAGING_PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACKAGING_BUILD_DIR="$PACKAGING_PROJECT_DIR/.build/package"
PACKAGING_DERIVED_DATA="$PACKAGING_BUILD_DIR/DerivedData"
PACKAGING_OUTPUT_DIR="$PACKAGING_PROJECT_DIR/dist"
PACKAGING_OUTPUT_APP="$PACKAGING_OUTPUT_DIR/iSnipster.app"
PACKAGING_BUILD_LOG="$PACKAGING_BUILD_DIR/build.log"
packaging_actions=(build)

for argument in "$@"; do
    case "$argument" in
        --clean)
            packaging_actions=(clean build)
            ;;
        -h|--help)
            cat <<'USAGE'
用法：./build-app.sh [--clean]

生成 Release 版 dist/iSnipster.app，沿用工程的签名和权限配置。
默认复用构建缓存；--clean 先清理本脚本的构建产物再重新构建。
构建日志：.build/package/build.log
可通过 DEVELOPER_DIR 指定 Xcode.app 或其 Contents/Developer 目录。
USAGE
            exit 0
            ;;
        *)
            printf '未知参数：%s。使用 --help 查看用法。\n' "$argument" >&2
            exit 2
            ;;
    esac
done

# 优先使用指定或已选中的 Xcode；命令行工具单独安装时尝试标准 Xcode 路径。
packaging_xcode_dir="${DEVELOPER_DIR:-}"
if [[ -z "$packaging_xcode_dir" ]]; then
    packaging_xcode_dir="$(/usr/bin/xcode-select -p 2>/dev/null || true)"
    if [[ ! -d "$packaging_xcode_dir/Platforms/MacOSX.platform" ]]; then
        packaging_xcode_dir="/Applications/Xcode.app/Contents/Developer"
    fi
fi
packaging_xcode_dir="${packaging_xcode_dir%/}"
if [[ "$packaging_xcode_dir" == *.app ]]; then
    packaging_xcode_dir="$packaging_xcode_dir/Contents/Developer"
fi
packaging_xcodebuild="$packaging_xcode_dir/usr/bin/xcodebuild"
if [[ ! -x "$packaging_xcodebuild" || ! -d "$packaging_xcode_dir/Platforms/MacOSX.platform" ]]; then
    printf '未找到完整 Xcode，请安装 Xcode 或通过 DEVELOPER_DIR 指定路径。\n' >&2
    exit 1
fi

mkdir -p "$PACKAGING_BUILD_DIR" "$PACKAGING_OUTPUT_DIR"
printf '开始构建 iSnipster Release，日志：%s\n' "$PACKAGING_BUILD_LOG"

# pipefail 确保 xcodebuild 失败时不会因为 tee 成功而继续导出旧产物。
if ! /usr/bin/env DEVELOPER_DIR="$packaging_xcode_dir" "$packaging_xcodebuild" \
    -project "$PACKAGING_PROJECT_DIR/iSnipster.xcodeproj" \
    -scheme iSnipster \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$PACKAGING_DERIVED_DATA" \
    ONLY_ACTIVE_ARCH=NO \
    "${packaging_actions[@]}" 2>&1 | /usr/bin/tee "$PACKAGING_BUILD_LOG"; then
    printf '\n构建失败，本次没有更新导出的 .app。请查看日志：%s\n' "$PACKAGING_BUILD_LOG" >&2
    exit 1
fi

packaging_built_app="$PACKAGING_DERIVED_DATA/Build/Products/Release/iSnipster.app"
if [[ ! -d "$packaging_built_app" || ! -f "$packaging_built_app/Contents/Info.plist" ]]; then
    printf '没有找到预期的构建产物：%s\n' "$packaging_built_app" >&2
    exit 1
fi

# 先完整复制新包，再替换输出，避免合并目录留下旧资源或旧权限文件。
packaging_staging_dir="$(mktemp -d "$PACKAGING_OUTPUT_DIR/.package.XXXXXX")"
cleanup_packaging() {
    if [[ -d "$packaging_staging_dir" ]]; then
        /bin/rm -rf "$packaging_staging_dir"
    fi
}
trap cleanup_packaging EXIT
/usr/bin/ditto "$packaging_built_app" "$packaging_staging_dir/iSnipster.app"
/bin/rm -rf "$PACKAGING_OUTPUT_APP"
/bin/mv "$packaging_staging_dir/iSnipster.app" "$PACKAGING_OUTPUT_APP"

printf '\n打包完成：%s\n' "$PACKAGING_OUTPUT_APP"
printf '构建日志：%s\n' "$PACKAGING_BUILD_LOG"
printf '安装时请先退出旧版本，再将新的 iSnipster.app 复制到“应用程序”目录。\n'
