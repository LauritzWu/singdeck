#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only

jc_ui_theme() {
    local scope=$1
    ink='' muted='' accent='' sketch='' red='' bold='' green='' title='' focus='' yellow='' terminal_reset=''
    if [[ -t 1 && "${TERM:-dumb}" != dumb && -z "${NO_COLOR:-}" ]]; then
        terminal_reset=$'\033[0m'
        focus=$'\033[7m'; bold=$'\033[1m'; green=$'\033[32m'; title=$'\033[35m'; yellow=$'\033[33m'
        ink=$'\033[37m'; accent=$'\033[36m'; red=$'\033[31m'
        if [[ ${JC_THEME:-dark} == light ]]; then ink=$'\033[30m'; fi
        muted=$ink; sketch=$ink
        if [[ ${COLORTERM:-} == truecolor || ${COLORTERM:-} == 24bit ]]; then
            if [[ ${JC_THEME:-dark} == light ]]; then
                ink=$'\033[38;2;41;39;35m'; muted=$'\033[38;2;111;102;91m'; accent=$'\033[38;2;0;99;118m'
                sketch=$'\033[38;2;130;105;83m'; red=$'\033[38;2;145;66;54m'
                focus=$'\033[48;2;212;237;243m'; title=$'\033[38;2;101;65;157m'; green=$'\033[38;2;24;107;74m'; yellow=$'\033[38;2;140;83;0m'
            else
                ink=$'\033[38;2;224;229;240m'; muted=$'\033[38;2;163;173;195m'; accent=$'\033[38;2;115;217;236m'
                sketch=$'\033[38;2;140;162;185m'; red=$'\033[38;2;224;160;143m'
                focus=$'\033[48;2;32;55;69m'; title=$'\033[38;2;197;173;255m'; green=$'\033[38;2;117;224;170m'; yellow=$'\033[38;2;255;200;112m'
            fi
        elif [[ $TERM == *256color* ]]; then
            if [[ ${JC_THEME:-dark} == light ]]; then
                ink=$'\033[38;5;235m'; muted=$'\033[38;5;241m'; accent=$'\033[38;5;30m'
                sketch=$'\033[38;5;101m'; red=$'\033[38;5;124m'
                focus=$'\033[48;5;153m'; title=$'\033[38;5;97m'; green=$'\033[38;5;29m'; yellow=$'\033[38;5;94m'
            else
                ink=$'\033[38;5;254m'; muted=$'\033[38;5;249m'; accent=$'\033[38;5;117m'
                sketch=$'\033[38;5;248m'; red=$'\033[38;5;174m'
                focus=$'\033[48;5;24m'; title=$'\033[38;5;183m'; green=$'\033[38;5;115m'; yellow=$'\033[38;5;222m'
            fi
        fi
    fi

    reset=$terminal_reset
    if [[ $scope == menu ]]; then reset+=$ink; fi
}

jc_confirm() {
    local answer default=${2:-Y}
    while true; do
        printf '%s%s [Y/N]（Enter 預設 %s）：%s' "${muted:-}" "$1" "$default" "${reset:-}" >&2
        IFS= read -r answer || return 1
        case "${answer:-$default}" in
            [Yy]) return 0 ;;
            [Nn]) return 1 ;;
            *) printf '\n%s\n' '請輸入 Y 或 N。' >&2 ;;
        esac
    done
}
