#!/usr/bin/env bash
# 兼容入口（item 96）：全量测试实现已迁到 scripts/tests/test-all.sh；本文件只转发，不保留第二套实现。
exec bash "$(cd "$(dirname "$0")" && pwd -P)/tests/test-all.sh" "$@"
