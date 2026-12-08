#!/usr/bin/env bash
# 测试进程加载真实函数；只替换 HTTP 健康等待和 claim。Docker 替身由 PATH 选择。
source "$KOMGA_TEST_SCRIPT"
eval "$(declare -f helper | sed '1s/^helper /real_helper /')"
helper() {
  case "$1" in
    ready|claim) python3 "$KOMGA_TEST_PROBE" "$@";;
    *) real_helper "$@";;
  esac
}
wait_ready() { python3 "$KOMGA_TEST_PROBE" probe "$@"; }
"${KOMGA_TEST_ENTRY:-main}" "$@"
