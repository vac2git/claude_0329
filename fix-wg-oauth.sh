#!/usr/bin/env bash
#
# fix-wg-oauth.sh — WireGuard 설정을 수정하여 localhost 트래픽을 VPN에서 제외
# Google Antigravity 등 OAuth 콜백이 localhost를 사용하는 앱의 로그인 문제 해결
#

set -euo pipefail

DRY_RUN=false
RESTART_WG=false
WG_DIR="/etc/wireguard"
POSTUP_RULE='ip rule add to 127.0.0.0/8 lookup main priority 1'
POSTDOWN_RULE='ip rule del to 127.0.0.0/8 lookup main priority 1'

usage() {
    cat <<'USAGE'
사용법: sudo bash fix-wg-oauth.sh [옵션]

WireGuard 설정을 수정하여 localhost(127.0.0.0/8) 트래픽이
VPN 터널을 우회하도록 PostUp/PostDown 규칙을 추가합니다.

옵션:
  --dry-run     실제 수정 없이 변경 내용만 미리 보기
  --restart     수정 후 WireGuard 인터페이스 재시작
  -h, --help    이 도움말 표시

예시:
  sudo bash fix-wg-oauth.sh --dry-run     # 변경 내용 미리 보기
  sudo bash fix-wg-oauth.sh               # 설정 수정 (백업 자동 생성)
  sudo bash fix-wg-oauth.sh --restart     # 수정 후 인터페이스 재시작
USAGE
}

log_info() { echo "[INFO] $*"; }
log_warn() { echo "[WARN] $*" >&2; }
log_error() { echo "[ERROR] $*" >&2; }

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) DRY_RUN=true ;;
            --restart) RESTART_WG=true ;;
            -h|--help) usage; exit 0 ;;
            *) log_error "알 수 없는 옵션: $1"; usage; exit 1 ;;
        esac
        shift
    done
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "이 스크립트는 root 권한이 필요합니다. sudo로 실행하세요."
        exit 1
    fi
}

find_conf_files() {
    local -a conf_files=()
    if [[ ! -d "$WG_DIR" ]]; then
        log_error "WireGuard 설정 디렉토리를 찾을 수 없습니다: $WG_DIR"
        exit 1
    fi

    while IFS= read -r -d '' f; do
        conf_files+=("$f")
    done < <(find "$WG_DIR" -maxdepth 1 -name '*.conf' -print0 2>/dev/null)

    if [[ ${#conf_files[@]} -eq 0 ]]; then
        log_error "$WG_DIR 에서 .conf 파일을 찾을 수 없습니다."
        exit 1
    fi

    echo "${conf_files[@]}"
}

select_conf() {
    local -a files=("$@")

    if [[ ${#files[@]} -eq 1 ]]; then
        echo "${files[0]}"
        return
    fi

    log_info "여러 개의 WireGuard 설정 파일이 발견되었습니다:"
    local i
    for i in "${!files[@]}"; do
        echo "  $((i + 1))) ${files[$i]}"
    done

    local choice
    while true; do
        read -rp "수정할 파일 번호를 선택하세요 (1-${#files[@]}): " choice
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#files[@]} )); then
            echo "${files[$((choice - 1))]}"
            return
        fi
        log_warn "올바른 번호를 입력하세요."
    done
}

already_patched() {
    local conf_file="$1"
    if grep -qF "127.0.0.0/8 lookup main" "$conf_file" 2>/dev/null; then
        return 0
    fi
    return 1
}

backup_conf() {
    local conf_file="$1"
    local backup="${conf_file}.bak.$(date +%Y%m%d_%H%M%S)"
    cp "$conf_file" "$backup"
    log_info "백업 생성: $backup"
}

add_rules() {
    local conf_file="$1"
    local iface
    iface="$(basename "$conf_file" .conf)"
    local tmp
    tmp="$(mktemp)"

    local in_interface=false
    local postup_added=false
    local postdown_added=false

    while IFS= read -r line; do
        # [Interface] 섹션 진입
        if [[ "$line" =~ ^\[Interface\] ]]; then
            in_interface=true
            echo "$line" >> "$tmp"
            continue
        fi

        # 다른 섹션 시작 시 Interface 섹션 종료
        if [[ "$line" =~ ^\[.+\] ]]; then
            # Interface 섹션이 끝나기 전에 규칙이 추가되지 않았으면 추가
            if $in_interface; then
                if ! $postup_added; then
                    echo "PostUp = $POSTUP_RULE" >> "$tmp"
                    postup_added=true
                fi
                if ! $postdown_added; then
                    echo "PostDown = $POSTDOWN_RULE" >> "$tmp"
                    postdown_added=true
                fi
            fi
            in_interface=false
            echo "$line" >> "$tmp"
            continue
        fi

        echo "$line" >> "$tmp"

        # 기존 PostUp 뒤에 새 PostUp 추가
        if $in_interface && [[ "$line" =~ ^PostUp ]] && ! $postup_added; then
            echo "PostUp = $POSTUP_RULE" >> "$tmp"
            postup_added=true
        fi

        # 기존 PostDown 뒤에 새 PostDown 추가
        if $in_interface && [[ "$line" =~ ^PostDown ]] && ! $postdown_added; then
            echo "PostDown = $POSTDOWN_RULE" >> "$tmp"
            postdown_added=true
        fi
    done < "$conf_file"

    # 파일 끝까지 Interface 섹션이었으면 여기서 추가
    if $in_interface; then
        if ! $postup_added; then
            echo "PostUp = $POSTUP_RULE" >> "$tmp"
        fi
        if ! $postdown_added; then
            echo "PostDown = $POSTDOWN_RULE" >> "$tmp"
        fi
    fi

    mv "$tmp" "$conf_file"
    chmod 600 "$conf_file"
    log_info "규칙 추가 완료: $conf_file"
}

show_diff() {
    local conf_file="$1"
    local iface
    iface="$(basename "$conf_file" .conf)"

    echo ""
    echo "=== 추가될 규칙 (${conf_file}) ==="
    echo "  [Interface] 섹션에 다음 줄이 추가됩니다:"
    echo ""
    echo "    PostUp = $POSTUP_RULE"
    echo "    PostDown = $POSTDOWN_RULE"
    echo ""
    echo "  이 규칙은 localhost(127.0.0.0/8) 트래픽이 VPN을 우회하도록 합니다."
    echo "  OAuth 콜백 리다이렉트가 정상적으로 로컬 앱에 전달됩니다."
    echo ""
}

restart_interface() {
    local conf_file="$1"
    local iface
    iface="$(basename "$conf_file" .conf)"

    log_info "WireGuard 인터페이스 재시작 중: $iface"
    wg-quick down "$iface" 2>/dev/null || true
    wg-quick up "$iface"
    log_info "인터페이스 $iface 재시작 완료"
}

main() {
    parse_args "$@"

    if ! $DRY_RUN; then
        check_root
    fi

    local -a conf_files
    read -ra conf_files <<< "$(find_conf_files)"

    local selected
    selected="$(select_conf "${conf_files[@]}")"
    log_info "선택된 설정 파일: $selected"

    if already_patched "$selected"; then
        log_info "이미 localhost 우회 규칙이 적용되어 있습니다. 추가 작업이 필요 없습니다."
        exit 0
    fi

    if $DRY_RUN; then
        show_diff "$selected"
        log_info "(--dry-run) 실제 수정은 수행되지 않았습니다."
        exit 0
    fi

    backup_conf "$selected"
    add_rules "$selected"

    echo ""
    log_info "설정 수정이 완료되었습니다."
    log_info "Google Antigravity에서 OAuth 로그인을 다시 시도하세요."

    if $RESTART_WG; then
        restart_interface "$selected"
    else
        local iface
        iface="$(basename "$selected" .conf)"
        echo ""
        log_info "변경 사항을 적용하려면 WireGuard를 재시작하세요:"
        echo "    sudo wg-quick down $iface && sudo wg-quick up $iface"
    fi
}

main "$@"
