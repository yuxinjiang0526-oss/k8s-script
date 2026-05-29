#!/usr/bin/env bash
#
# ores.sh — 交互式 Kubernetes 资源管理脚本
#
# 用法：
#   ./ores.sh                                  # 启动进入交互式模式选择
#   ./ores.sh <资源类型> [命名空间]            # 直接进入局部管理模式（可多命名空间用逗号分隔）
#   ./ores.sh pods default,kube-system
#

set -euo pipefail

# ─────────────────────────── 颜色定义 ───────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
RESET='\033[0m'

GRAD2='\033[38;5;38m'
GRAD3='\033[38;5;44m'
GRAD4='\033[38;5;43m'
GRAD5='\033[38;5;49m'
ACCENT='\033[38;5;208m'

# ─────────────────────────── 工具函数 ───────────────────────────
info()    { echo -e "${GREEN}[INFO]${RESET} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET} $*"; }
error()   { echo -e "${RED}[ERROR]${RESET} $*"; }
prompt()  { echo -en "${CYAN}$*${RESET}"; }

# ──────────────────────────── LOGO ────────────────────────────
show_logo() {
    local mode="${1:-startup}"
    local res="${2:-}"
    local ns="${3:-}"

    echo ""
    echo -e "    ${GRAD2}  ██████${RESET}  ${GRAD3}██████${RESET}  ${GRAD4}███████${RESET} ${GRAD5}███████${RESET}"
    echo -e "    ${GRAD2}██    ██${RESET} ${GRAD3}██   ██${RESET} ${GRAD4}██${RESET}      ${GRAD5}██${RESET}"
    echo -e "    ${GRAD2}██    ██${RESET} ${GRAD3}██████${RESET}  ${GRAD4}█████${RESET}   ${GRAD5}███████${RESET}"
    echo -e "    ${GRAD2}██    ██${RESET} ${GRAD3}██   ██${RESET} ${GRAD4}██${RESET}           ${GRAD5}██${RESET}"
    echo -e "    ${GRAD2}  ██████${RESET}  ${GRAD3}██   ██${RESET} ${GRAD4}███████${RESET} ${GRAD5}███████${RESET}"
    echo ""
    echo -e "    ${ACCENT}⎈${RESET}  ${DIM}Interactive Kubernetes Resource Manager${RESET}  ${ACCENT}⎈${RESET}"

    case "$mode" in
        startup)
            echo -e "    ${DIM}Type ${CYAN}help${RESET}${DIM} to see available commands${RESET}"
            ;;
        shutdown)
            echo -e "    ${GREEN}✔  Session ended. Goodbye!${RESET}"
            ;;
        switch)
            echo -e "    ${YELLOW}→ ${res} @ ${ns}${RESET}"
            ;;
    esac
    echo ""
}

check_kubectl() {
    if ! command -v kubectl &>/dev/null; then
        error "kubectl 未安装或不在 PATH 中，请先安装 kubectl。"
        exit 1
    fi
}

# ─────────────── 解析序号（通用） ───────────────
parse_indices() {
    local input="$1"
    local max="$2"
    local -A seen=()

    input="${input// /,}"
    IFS=',' read -ra tokens <<< "$input"
    for token in "${tokens[@]}"; do
        token="$(echo "$token" | xargs)"
        [[ -z "$token" ]] && continue

        if [[ "$token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            local start="${BASH_REMATCH[1]}"
            local end="${BASH_REMATCH[2]}"
            if (( start > end )); then
                warn "无效范围：$token，已跳过。"
                continue
            fi
            for (( i=start; i<=end; i++ )); do
                if (( i >= 1 && i <= max )); then
                    seen[$i]=1
                else
                    warn "序号 $i 超出范围 [1-$max]，已跳过。"
                fi
            done
        elif [[ "$token" =~ ^[0-9]+$ ]]; then
            if (( token >= 1 && token <= max )); then
                seen[$token]=1
            else
                warn "序号 $token 超出范围 [1-$max]，已跳过。"
            fi
        else
            warn "无法识别的输入：'$token'，已跳过。"
        fi
    done

    for key in "${!seen[@]}"; do
        echo "$key"
    done | sort -n
}

# ─────────────── 命名空间选择函数 ───────────────
select_namespaces() {
    local -a all_ns
    local ns_list
    if ! ns_list=$(kubectl get ns -o name 2>/dev/null | sed 's|namespace/||' | sort); then
        error "无法获取命名空间列表。"
        return 1
    fi

    mapfile -t all_ns <<< "$ns_list"
    if [[ ${#all_ns[@]} -eq 0 ]]; then
        error "集群中没有任何命名空间。"
        return 1
    fi

    echo ""
    echo -e "${BOLD}可用命名空间：${RESET}"
    local i=1
    for ns in "${all_ns[@]}"; do
        printf "  ${CYAN}[%d]${RESET} %s\n" "$i" "$ns"
        ((i++))
    done
    echo -e "${DIM}您可以输入序号（支持 1,3,5-7）或直接输入名称（逗号分隔），直接回车选择 default${RESET}"
    prompt "请选择命名空间： "
    read -r input

    if [[ -z "$input" ]]; then
        echo "default"
        return 0
    fi

    # 如果输入仅包含数字、逗号、空格、短横，则视为序号选择
    if [[ "$input" =~ ^[0-9,\ -]+$ ]]; then
        local indices
        indices=$(parse_indices "$input" "${#all_ns[@]}")
        if [[ -z "$indices" ]]; then
            error "未选中任何有效命名空间。"
            return 1
        fi
        while IFS= read -r idx; do
            echo "${all_ns[$((idx-1))]}"
        done <<< "$indices"
    else
        # 否则视为直接输入名称，按逗号分隔
        IFS=',' read -ra names <<< "$input"
        for name in "${names[@]}"; do
            name="$(echo "$name" | xargs)"
            [[ -n "$name" ]] && echo "$name"
        done
    fi
}

# ─────────────── 局部资源操作核心逻辑（支持多命名空间） ───────────────
declare -a RESOURCE_NS=()
declare -a RESOURCE_NAME=()
declare -a RESOURCE_LINE=()
declare RESOURCE_COUNT=0
declare HEADER_LINE=""

fetch_resources() {
    local res_type="$1"
    shift
    local ns_list=("$@")

    RESOURCE_NS=()
    RESOURCE_NAME=()
    RESOURCE_LINE=()
    RESOURCE_COUNT=0
    HEADER_LINE=""

    local total=0
    local header_captured=""

    for ns in "${ns_list[@]}"; do
        local output
        if ! output=$(kubectl get "$res_type" -n "$ns" -o wide 2>&1); then
            if echo "$output" | grep -qi "No resources found"; then
                warn "命名空间 '$ns' 下没有找到任何 $res_type 资源。"
                continue
            elif echo "$output" | grep -qi "the server doesn't have a resource type"; then
                error "资源类型 '$res_type' 不存在，请检查输入。"
                return 2
            else
                error "获取资源失败：$output"
                continue
            fi
        fi

        local header line
        header=$(echo "$output" | head -n1)
        local body
        body=$(echo "$output" | tail -n +2)

        # 统一表头：第一列改为 NS/NAME
        if [[ -z "$header_captured" ]]; then
            # 将原第一列 NAME 替换为 NS/NAME
            local new_header
            new_header=$(echo "$header" | awk '{first=$1; $1="NS/NAME"; print $0; $1=first}')
            HEADER_LINE="$new_header"
            header_captured=1
        fi

        if [[ -z "$body" ]]; then
            continue
        fi

        while IFS= read -r line; do
            if [[ -z "$line" ]]; then
                continue
            fi
            local name
            name=$(echo "$line" | awk '{print $1}')
            local display_line="$ns/$line"
            RESOURCE_NS+=("$ns")
            RESOURCE_NAME+=("$name")
            RESOURCE_LINE+=("$display_line")
            ((total++))
        done <<< "$body"
    done

    RESOURCE_COUNT=$total

    echo ""
    if [[ $RESOURCE_COUNT -eq 0 ]]; then
        if [[ -n "$header_captured" ]]; then
            echo -e "${BOLD}━━━ $res_type @ (${ns_list[*]}) ━━━${RESET}"
            printf "  ${BOLD}%-4s %s${RESET}\n" "No." "$HEADER_LINE"
            echo "  ────────────────────────────────────────────────────────────────"
            info "共 0 个资源。"
        else
            warn "所选命名空间内没有找到任何 $res_type 资源。"
        fi
        return 1
    else
        echo -e "${BOLD}━━━ $res_type @ (${ns_list[*]}) ━━━${RESET}"
        printf "  ${BOLD}%-4s %s${RESET}\n" "No." "$HEADER_LINE"
        echo "  ────────────────────────────────────────────────────────────────"
        for ((i=0; i<RESOURCE_COUNT; i++)); do
            printf "  ${CYAN}%-4s${RESET} %s\n" "[$((i+1))]" "${RESOURCE_LINE[$i]}"
        done
        echo ""
        info "共 $RESOURCE_COUNT 个资源。"
        return 0
    fi
}

get_entries_by_indices() {
    local indices_str="$1"
    local indices
    indices=$(parse_indices "$indices_str" "$RESOURCE_COUNT")

    if [[ -z "$indices" ]]; then
        error "未选中任何有效资源。"
        return 1
    fi

    while IFS= read -r idx; do
        local arr_idx=$((idx-1))
        echo "${RESOURCE_NS[$arr_idx]} ${RESOURCE_NAME[$arr_idx]}"
    done <<< "$indices"
}

# ─────────────── 全局异常 Pod 处理函数 ───────────────
handle_nonrunning() {
    echo ""
    info "正在扫描所有命名空间下异常 (非 Running/Completed) 的 Pod ..."

    local all_pods
    if ! all_pods=$(kubectl get pods --all-namespaces -o wide --no-headers 2>&1); then
        error "获取 Pod 列表失败：$all_pods"
        return 1
    fi

    if echo "$all_pods" | grep -qi "No resources found"; then
        info "当前集群没有任何 Pod。"
        return 0
    fi

    local bad_pods_output
    bad_pods_output=$(echo "$all_pods" | awk '$4 != "Running" && $4 != "Completed"')

    if [[ -z "$bad_pods_output" ]]; then
        info "所有命名空间下的 Pod 均处于正常状态 (Running 或 Completed)。"
        return 0
    fi

    local -a bad_ns=()
    local -a bad_name=()
    local bad_count=0

    while read -ra fields; do
        if [[ ${#fields[@]} -ge 2 ]]; then
            bad_ns+=("${fields[0]}")
            bad_name+=("${fields[1]}")
            (( ++bad_count ))
        fi
    done <<< "$bad_pods_output"

    echo -e "${BOLD}异常 Pod 列表（全局）：${RESET}"
    local i=1
    while read -r line; do
        printf "  ${CYAN}[%d]${RESET} %s\n" "$i" "$line"
        (( ++i ))
    done <<< "$bad_pods_output"
    echo ""

    for (( idx=0; idx < bad_count; idx++ )); do
        echo -e "${BOLD}════════════ describe: ${bad_name[$idx]} (${bad_ns[$idx]}) ════════════${RESET}"
        kubectl describe pod "${bad_name[$idx]}" -n "${bad_ns[$idx]}" 2>&1 || true
        echo -e "${BOLD}════════════ end: ${bad_name[$idx]} ════════════${RESET}"
        echo ""
    done

    info "describe 完成。"

    echo ""
    echo -e "${YELLOW}══════ 删除异常 Pod ══════${RESET}"
    echo " 以下是所有异常 Pod 列表:"
    for (( idx=0; idx < bad_count; idx++ )); do
        printf "  ${CYAN}[%d]${RESET} %s %s\n" "$((idx+1))" "${bad_ns[$idx]}" "${bad_name[$idx]}"
    done
    echo ""
    prompt "请输入要删除的序号（支持 1,3,5-7 或 all 全部删除，直接回车取消）：  "
    read -r del_input

    if [[ -z "$del_input" ]]; then
        info "取消删除。"
    elif [[ "$del_input" == "all" ]]; then
        warn "即将删除以上 ${bad_count} 个异常 Pod，此操作不可撤销！"
        prompt "确认删除所有？输入 yes 继续，其他取消：  "
        read -r confirm
        if [[ "$confirm" == "yes" ]]; then
            for (( idx=0; idx < bad_count; idx++ )); do
                info "正在删除 ${bad_ns[$idx]}/${bad_name[$idx]} ..."
                kubectl delete pod "${bad_name[$idx]}" -n "${bad_ns[$idx]}" 2>&1 || true
            done
            info "已尝试删除所有异常 Pod。"
        else
            info "已取消。"
        fi
    else
        local -A selected=()
        del_input="${del_input// /,}"
        IFS=',' read -ra tokens <<< "$del_input"
        for token in "${tokens[@]}"; do
            token="$(echo "$token" | xargs)"
            [[ -z "$token" ]] && continue
            if [[ "$token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                local start="${BASH_REMATCH[1]}"
                local end="${BASH_REMATCH[2]}"
                if (( start > end )); then
                    warn "无效范围：$token"
                    continue
                fi
                for (( j=start; j<=end; j++ )); do
                    if (( j >= 1 && j <= bad_count )); then
                        selected[$j]=1
                    else
                        warn "序号 $j 超出范围 [1-$bad_count]，已跳过。"
                    fi
                done
            elif [[ "$token" =~ ^[0-9]+$ ]]; then
                if (( token >= 1 && token <= bad_count )); then
                    selected[$token]=1
                else
                    warn "序号 $token 超出范围 [1-$bad_count]，已跳过。"
                fi
            else
                warn "无法识别的输入：'$token'，已跳过。"
            fi
        done

        if (( ${#selected[@]} == 0 )); then
            warn "未选择任何有效 Pod，取消删除。"
        else
            echo ""
            warn "即将删除以下 Pod："
            for idx in $(echo "${!selected[@]}" | tr ' ' '\n' | sort -n); do
                local arr_idx=$((idx-1))
                echo -e "  ${RED}✗ ${bad_ns[$arr_idx]}/${bad_name[$arr_idx]}${RESET}"
            done
            prompt "确认删除？输入 yes 继续，其他取消：  "
            read -r confirm
            if [[ "$confirm" == "yes" ]]; then
                for idx in $(echo "${!selected[@]}" | tr ' ' '\n' | sort -n); do
                    local arr_idx=$((idx-1))
                    info "正在删除 ${bad_ns[$arr_idx]}/${bad_name[$arr_idx]} ..."
                    kubectl delete pod "${bad_name[$arr_idx]}" -n "${bad_ns[$arr_idx]}" 2>&1 || true
                done
                info "删除完成。"
            else
                info "已取消删除。"
            fi
        fi
    fi
}

# ─────────────── 显示帮助 ───────────────
show_help() {
    echo ""
    echo -e "${BOLD}可用命令：${RESET}"
    echo -e "  ${CYAN}describe${RESET}     <序号...>         查看资源详细信息      例：describe 1 2,3"
    echo -e "  ${CYAN}delete${RESET}       <序号...>         删除选中的资源        例：delete 4-6"
    echo -e "  ${CYAN}logs${RESET}         <序号...>         查看 Pod 日志         例：logs 1,3 5-7"
    echo -e "  ${CYAN}exec${RESET}         <序号...>         进入 Pod 内部 Shell   例：exec 1"
    echo -e "  ${CYAN}run${RESET}          <序号...> -- <命令> 在 Pod 内执行命令      例：run 1 -- ls /"
    echo -e "  ${CYAN}nonrunning / nr${RESET}                直接运行全局异常 Pod 扫描与清理"
    echo -e "  ${CYAN}refresh / r${RESET}                    手动刷新资源列表"
    echo -e "  ${CYAN}switch / sw${RESET}                    切换运行模式 (全局/局部) 或 资源类型/命名空间"
    echo -e "  ${CYAN}help / h${RESET}                       显示本帮助"
    echo -e "  ${CYAN}q / exit${RESET}                       退出脚本"
    echo ""
}

# ─────────────────────────── 主流程 ───────────────────────────
main() {
    check_kubectl
    show_logo startup

    local MODE="LOCAL"
    local RESOURCE_TYPE=""
    local -a NS_LIST=()

    if [[ $# -ge 1 ]]; then
        MODE="LOCAL"
        RESOURCE_TYPE="$1"
        if [[ $# -ge 2 ]]; then
            # 命令行传入的命名空间可以是逗号分隔的多个
            IFS=',' read -ra NS_LIST <<< "$2"
        else
            NS_LIST=("default")
        fi
    else
        echo -e "${BOLD}请选择运行模式：${RESET}"
        echo -e "  ${CYAN}[1]${RESET} 全局配置 (全局扫描异常 Pod 状态)"
        echo -e "  ${CYAN}[2]${RESET} 局部配置 (特定命名空间下的指定资源交互)"
        echo ""
        prompt "请输入选项 [1/2] (默认 2):  "
        read -r mode_choice

        if [[ "$mode_choice" == "1" ]]; then
            MODE="GLOBAL"
        else
            MODE="LOCAL"
        fi
    fi

    if [[ "$MODE" == "GLOBAL" ]]; then
        RESOURCE_TYPE="pods"
        NS_LIST=("all-namespaces")  # 仅用作显示，实际全局函数自己处理
        info "已进入全局异常 Pod 管理模式"
        handle_nonrunning
    else
        if [[ -z "$RESOURCE_TYPE" ]]; then
            prompt "请输入资源类型（如 pods, deployments, services）：  "
            read -r RESOURCE_TYPE
            [[ -z "$RESOURCE_TYPE" ]] && error "资源类型不能为空。" && exit 1
        fi
        if [[ ${#NS_LIST[@]} -eq 0 ]]; then
            # 未通过命令行传入命名空间，则调用选择函数
            local selected_ns
            if ! selected_ns=$(select_namespaces); then
                exit 1
            fi
            mapfile -t NS_LIST <<< "$selected_ns"
        fi

        local ns_display
        ns_display=$(IFS=,; echo "${NS_LIST[*]}")
        info "资源类型: ${BOLD}$RESOURCE_TYPE${RESET}  |  命名空间: ${BOLD}$ns_display${RESET}"
        if ! fetch_resources "$RESOURCE_TYPE" "${NS_LIST[@]}"; then
            [[ $? -eq 2 ]] && exit 1
        fi
    fi

    show_help

    # ─────────── 交互循环 ───────────
    while true; do
        echo ""
        if [[ "$MODE" == "GLOBAL" ]]; then
            prompt "[Global: Non-Running Pods] >>> "
        else
            local ns_display
            ns_display=$(IFS=,; echo "${NS_LIST[*]}")
            prompt "[$RESOURCE_TYPE@($ns_display)] >>> "
        fi

        local input
        read -r input

        local cmd=""
        local args=""
        cmd="$(echo "$input" | awk '{print $1}')"

        if [[ -n "$cmd" ]]; then
            args="${input#"$cmd"}"
            args="$(echo "$args" | sed 's/^[[:space:]]*//')"
        fi

        case "$cmd" in
            q|exit|quit)
                show_logo shutdown
                exit 0
                ;;

            help|h|\?)
                show_help
                ;;

            refresh|r)
                if [[ "$MODE" == "GLOBAL" ]]; then
                    handle_nonrunning
                else
                    fetch_resources "$RESOURCE_TYPE" "${NS_LIST[@]}" || true
                fi
                ;;

            switch|sw)
                echo -e "${BOLD}请选择新的运行模式：${RESET}"
                echo -e "  ${CYAN}[1]${RESET} 全局配置 (异常 Pod 管理)"
                echo -e "  ${CYAN}[2]${RESET} 局部配置 (特定资源管理)"
                prompt "请输入选项 [1/2]:  "
                read -r sw_mode

                if [[ "$sw_mode" == "1" ]]; then
                    MODE="GLOBAL"
                    RESOURCE_TYPE="pods"
                    NS_LIST=("all-namespaces")
                    show_logo switch "Global" "Non-Running Pods"
                    handle_nonrunning
                else
                    MODE="LOCAL"
                    prompt "请输入新的资源类型（当前: $RESOURCE_TYPE）：  "
                    read -r new_type
                    [[ -n "$new_type" ]] && RESOURCE_TYPE="$new_type"

                    # 重新选择命名空间
                    echo ""
                    local selected_ns
                    if selected_ns=$(select_namespaces); then
                        mapfile -t NS_LIST <<< "$selected_ns"
                    else
                        warn "命名空间选择失败，保持原有命名空间。"
                    fi

                    local ns_display
                    ns_display=$(IFS=,; echo "${NS_LIST[*]}")
                    show_logo switch "$RESOURCE_TYPE" "$ns_display"
                    fetch_resources "$RESOURCE_TYPE" "${NS_LIST[@]}" || true
                fi
                ;;

            nonrunning|nr)
                handle_nonrunning
                ;;

            describe|desc|d|delete|del|logs|log|l|exec|e|run|cmd)
                if [[ "$MODE" == "GLOBAL" ]]; then
                    warn "全局模式下不支持使用基于序号的基础命令。"
                    warn "请直接使用 'nr' 扫描异常 Pod，或输入 'sw' 切换到局部模式执行此操作。"
                    continue
                fi

                if [[ -z "$args" ]]; then
                    warn "请提供相关参数（序号或命令），例：$cmd 1"
                    continue
                fi

                if (( RESOURCE_COUNT == 0 )); then
                    warn "当前无资源，请先刷新列表。"
                    continue
                fi

                # 针对仅限 Pod 资源的命令进行拦截
                if [[ "$cmd" =~ ^(logs|log|l|exec|e|run|cmd)$ ]]; then
                    if [[ "$RESOURCE_TYPE" != "pods" && "$RESOURCE_TYPE" != "pod" && "$RESOURCE_TYPE" != "po" ]]; then
                        warn "该命令仅适用于 Pod 资源，当前资源类型为 '$RESOURCE_TYPE'。"
                        if [[ "$cmd" =~ ^(logs|log|l)$ ]]; then
                            prompt "是否仍然尝试获取 Logs？(y/N)：  "
                            read -r try_anyway
                            [[ "$try_anyway" != "y" && "$try_anyway" != "Y" ]] && continue
                        else
                            continue
                        fi
                    fi
                fi

                # 解析 run 的指令结构
                local inner_command=""
                if [[ "$cmd" =~ ^(run|cmd)$ ]]; then
                    if [[ "$args" != *" -- "* ]]; then
                        warn "格式错误，请使用：$cmd <序号...> -- <命令>"
                        continue
                    fi
                    local index_part="${args%% -- *}"
                    inner_command="${args#* -- }"
                    args="$(echo "$index_part" | xargs)"
                    if [[ -z "$args" || -z "$inner_command" ]]; then
                        warn "序号或命令不能为空。"
                        continue
                    fi
                fi

                # 获取 (命名空间, 资源名) 对
                local entries
                if ! entries=$(get_entries_by_indices "$args"); then
                    continue
                fi

                # 执行命令
                case "$cmd" in
                    describe|desc|d)
                        while read -r ns name; do
                            echo -e "\n${BOLD}════════════ describe: $ns/$name ════════════${RESET}"
                            kubectl describe "$RESOURCE_TYPE" "$name" -n "$ns" 2>&1 || true
                        done <<< "$entries"
                        ;;
                    delete|del)
                        echo -e "\n${YELLOW}即将删除以下 $RESOURCE_TYPE 资源：${RESET}"
                        while read -r ns name; do
                            echo -e "  ${RED}✗ $ns/$name${RESET}"
                        done <<< "$entries"
                        prompt "\n确认删除？输入 yes 继续，其他取消：  "
                        read -r confirm
                        if [[ "$confirm" == "yes" ]]; then
                            while read -r ns name; do
                                info "正在删除 $ns/$name ..."
                                kubectl delete "$RESOURCE_TYPE" "$name" -n "$ns" 2>&1 || true
                            done <<< "$entries"
                            info "删除完成。"
                        else
                            info "已取消删除。"
                        fi
                        ;;
                    logs|log|l)
                        while read -r ns name; do
                            echo -e "\n${BOLD}════════════ logs: $ns/$name ════════════${RESET}"
                            kubectl logs "$name" -n "$ns" --tail=100 2>&1 || true
                        done <<< "$entries"
                        ;;
                    exec|e)
                        while read -r ns name; do
                            echo -e "\n${BOLD}════════════ exec shell: $ns/$name ════════════${RESET}"
                            if ! kubectl exec "$name" -it -n "$ns" -- /bin/bash; then
                                warn "没有 /bin/bash，尝试使用 /bin/sh ..."
                                kubectl exec "$name" -it -n "$ns" -- /bin/sh 2>&1 || true
                            fi
                        done <<< "$entries"
                        ;;
                    run|cmd)
                        while read -r ns name; do
                            echo -e "\n${BOLD}════════════ exec command: $ns/$name ════════════${RESET}"
                            echo -e "${DIM}kubectl exec $name -n $ns -- $inner_command${RESET}\n"
                            if ! kubectl exec "$name" -n "$ns" -- /bin/bash -lc "$inner_command"; then
                                warn "没有 /bin/bash，尝试使用 /bin/sh ..."
                                kubectl exec "$name" -n "$ns" -- /bin/sh -c "$inner_command" 2>&1 || true
                            fi
                        done <<< "$entries"
                        ;;
                esac

                echo ""
                info "正在刷新资源列表..."
                fetch_resources "$RESOURCE_TYPE" "${NS_LIST[@]}" || true
                ;;

            "")
                if [[ "$MODE" == "GLOBAL" ]]; then
                    handle_nonrunning
                else
                    fetch_resources "$RESOURCE_TYPE" "${NS_LIST[@]}" || true
                fi
                ;;

            *)
                warn "未知命令：'$cmd'。输入 help 查看可用命令。"
                ;;
        esac
    done
}

main "$@"