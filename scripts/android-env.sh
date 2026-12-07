#!/usr/bin/env bash
# XDownloader 构建与运行环境变量脚本
# 用法: source ./scripts/android-env.sh

_XD_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export XDOWNLOADER_ROOT="$(cd "${_XD_SCRIPT_DIR}/.." && pwd)"
export XDOWNLOADER_TOOLCHAINS_ROOT="${XDOWNLOADER_TOOLCHAINS_ROOT:-$(cd "${XDOWNLOADER_ROOT}/../Toolchains" && pwd)}"

export FLUTTER_ROOT="${XDOWNLOADER_TOOLCHAINS_ROOT}/flutter/flutter-3.50.2-linux-x64"
export JAVA_HOME="${XDOWNLOADER_TOOLCHAINS_ROOT}/jdk/temurin-17.0.20.1+1-linux-x64"
export ANDROID_HOME="${XDOWNLOADER_TOOLCHAINS_ROOT}/android-sdk/sdk-linux-x64"
export ANDROID_SDK_ROOT="${ANDROID_HOME}"
export PUB_CACHE="${XDOWNLOADER_TOOLCHAINS_ROOT}/caches/pub"

# 项目内隔离缓存与临时目录
export GRADLE_USER_HOME="${XDOWNLOADER_ROOT}/.cache/gradle"
export ANDROID_USER_HOME="${XDOWNLOADER_ROOT}/.cache/android-user"
export TMPDIR="${XDOWNLOADER_ROOT}/.tmp"
export TMP="${TMPDIR}"
export TEMP="${TMPDIR}"
export JAVA_TOOL_OPTIONS="-XX:-UsePerfData"
export FLUTTER_SUPPRESS_ANALYTICS="true"

mkdir -p "${GRADLE_USER_HOME}" "${ANDROID_USER_HOME}" "${TMPDIR}" "${XDOWNLOADER_ROOT}/dist"

export PATH="${FLUTTER_ROOT}/bin:${JAVA_HOME}/bin:${ANDROID_HOME}/platform-tools:${ANDROID_HOME}/cmdline-tools/23.0/bin:${PATH}"
