#!/usr/bin/env bash
# ghost dictate [journal|pause|cancel]  — start/stop voice dictation
source "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/caching.sh"
case "$1" in
    pause)   quickshell -p "$MAIN_QML" ipc call dictation pause ;;
    cancel)  quickshell -p "$MAIN_QML" ipc call dictation cancel ;;
    journal) quickshell -p "$MAIN_QML" ipc call dictation toggle journal ;;
    *)       quickshell -p "$MAIN_QML" ipc call dictation toggle type ;;
esac
