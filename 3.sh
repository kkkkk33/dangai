
#!/usr/bin/env bash
# ================================================================
# Trojan + WebSocket + TLS（Cloudflare Argo Tunnel）独立安装脚本
# 基于原 VMess 脚本修改，仅将 VMess 替换为 Trojan
# 保留：Argo 临时隧道、Trojan 节点生成、订阅服务、Telegram 推送、
#       查看节点、重启/刷新 Argo、修改密码/端口/优选域名、卸载
# ================================================================
set -Eeuo pipefail
export LANG=en_US.UTF-8

RED='\033[1;91m'; GREEN='\033[1;32m'; YELLOW='\033[1;33m'; PURPLE='\033[1;35m'; RESET='\033[0m'
red(){ echo -e "${RED}$*${RESET}"; }
green(){ echo -e "${GREEN}$*${RESET}"; }
yellow(){ echo -e "${YELLOW}$*${RESET}"; }
purple(){ echo -e "${PURPLE}$*${RESET}"; }

WORK_DIR="/etc/sing-box"
CONF_DIR="${WORK_DIR}/conf"
CLIENT_FILE="${WORK_DIR}/url.txt"
SUB_FILE="${WORK_DIR}/sub.txt"
SERVER_NAME="sing-box"
ARGO_PORT="${ARGO_PORT:-2083}"
CFIP="${CFIP:-cdns.doon.eu.org}"
CFPORT="${CFPORT:-2083}"
SUB_PORT="${SUB_PORT:-$(shuf -i 20000-60000 -n 1)}"
SUB_PATH="${SUB_PATH:-$(tr -d '-' </proc/sys/kernel/random/uuid | cut -c1-24)}"

# 原脚本中的 Token 已公开，建议更换后通过环境变量传入
TG_TOKEN="${TG_TOKEN:-8526087156:AAHR5forb44MA061r0zgcPMiGtkkxHD5K6o}"
TG_CHAT_ID="${TG_CHAT_ID:-6303873752}"

STATE_FILE="${WORK_DIR}/trojan.env"

# 安装后的端口、订阅路径和优选域名从状态文件恢复
if [[ -r "$STATE_FILE" ]]; then
    source "$STATE_FILE"
fi

save_state(){
    mkdir -p "$WORK_DIR"
    {
        printf 'ARGO_PORT=%q\n' "$ARGO_PORT"
        printf 'CFIP=%q\n' "$CFIP"
        printf 'CFPORT=%q\n' "$CFPORT"
        printf 'SUB_PORT=%q\n' "$SUB_PORT"
        printf 'SUB_PATH=%q\n' "$SUB_PATH"
    } > "$STATE_FILE"
    chmod 600 "$STATE_FILE"
}

[[ $EUID -eq 0 ]] || { red "请使用 root 用户运行：sudo -i"; exit 1; }

command_exists(){ command -v "$1" >/dev/null 2>&1; }

require_supported_os(){
    if command_exists apt-get; then PKG="apt";
    elif command_exists apk; then PKG="apk";
    elif command_exists dnf; then PKG="dnf";
    elif command_exists yum; then PKG="yum";
    else red "不支持的系统包管理器"; exit 1; fi

    if ! command_exists systemctl && ! command_exists rc-service; then
        red "当前系统既没有 systemd，也没有 OpenRC，无法创建服务"
        exit 1
    fi
}

install_packages(){
    case "$PKG" in
        apt)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y
            apt-get install -y curl jq nginx openssl ca-certificates coreutils
            ;;
        apk)
            apk update
            apk add curl jq nginx openssl ca-certificates coreutils bash
            ;;
        dnf)
            dnf install -y curl jq nginx openssl ca-certificates coreutils
            ;;
        yum)
            yum install -y curl jq nginx openssl ca-certificates coreutils
            ;;
    esac
}

get_arch(){
    case "$(uname -m)" in
        x86_64|amd64) echo amd64;;
        i386|i686|x86) echo 386;;
        aarch64|arm64) echo arm64;;
        armv7l) echo armv7;;
        s390x) echo s390x;;
        *) red "不支持的 CPU 架构：$(uname -m)"; return 1;;
    esac
}

get_realip(){
    local ip
    ip=$(curl -4 -fsS --max-time 5 https://ip.sb 2>/dev/null || true)
    if [[ -n "$ip" ]]; then echo "$ip"; return; fi

    ip=$(curl -6 -fsS --max-time 5 https://ip.sb 2>/dev/null || true)
    [[ -n "$ip" ]] && echo "[$ip]" || echo "未知"
}

get_isp(){
    local value
    value=$(curl -fsS --max-time 5 -H 'User-Agent: Mozilla/5.0' https://api.ip.sb/geoip 2>/dev/null |
        jq -r 'select(.country_code and .isp) | "\(.country_code)-\(.isp|gsub(" ";"_"))"' 2>/dev/null || true)

    [[ -n "$value" && "$value" != "null" ]] && echo "$value" || echo "Trojan-WS-TLS"
}

install_binaries(){
    local arch
    arch=$(get_arch)
    mkdir -p "$CONF_DIR"

    yellow "正在下载 sing-box 与 Cloudflare Argo 组件（架构：$arch）..."

    curl -fL --retry 3 --connect-timeout 15 \
        "https://${arch}.eooce.com/sb" -o "${WORK_DIR}/sing-box"

    curl -fL --retry 3 --connect-timeout 15 \
        "https://${arch}.eooce.com/bot" -o "${WORK_DIR}/argo"

    curl -fL --retry 3 --connect-timeout 15 \
        "https://${arch}.eooce.com/qrencode" -o "${WORK_DIR}/qrencode" || true

    chmod 755 "${WORK_DIR}/sing-box" "${WORK_DIR}/argo"

    [[ -f "${WORK_DIR}/qrencode" ]] && chmod 755 "${WORK_DIR}/qrencode"

    "${WORK_DIR}/sing-box" version >/dev/null
}

# ================================================================
# Trojan 服务端配置
# ================================================================

write_singbox_config(){
    local password="$1" port="$2"

    mkdir -p "$CONF_DIR"

    cat > "${CONF_DIR}/log.json" <<EOF
{
  "log": {
    "disabled": false,
    "level": "error",
    "output": "${WORK_DIR}/sb.log",
    "timestamp": true
  }
}
EOF

    cat > "${CONF_DIR}/dns.json" <<'EOF'
{
  "dns": {
    "servers": [
      {
        "tag": "local",
        "type": "local"
      }
    ],
    "strategy": "prefer_ipv4"
  }
}
EOF

    jq -n \
        --arg password "$password" \
        --argjson port "$port" \
        '{
          inbounds: [
            {
              type: "trojan",
              tag: "trojan-ws",
              listen: "::",
              listen_port: $port,
              users: [
                {
                  name: "trojan-user",
                  password: $password
                }
              ],
              transport: {
                type: "ws",
                path: "/trojan-argo"
              }
            }
          ]
        }' > "${CONF_DIR}/inbounds.json"

    cat > "${CONF_DIR}/outbounds.json" <<'EOF'
{
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF

    "${WORK_DIR}/sing-box" check -C "$CONF_DIR"
}

# ================================================================
# 服务管理
# ================================================================

write_services(){
    if command_exists systemctl; then

        cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=sing-box Trojan service
After=network.target nss-lookup.target

[Service]
User=root
WorkingDirectory=${WORK_DIR}
ExecStart=${WORK_DIR}/sing-box run -C ${CONF_DIR}
Restart=on-failure
RestartSec=5
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF

        cat > /etc/systemd/system/argo.service <<EOF
[Unit]
Description=Cloudflare Argo Tunnel for Trojan
After=network.target sing-box.service

[Service]
Type=simple
ExecStart=/bin/sh -c '${WORK_DIR}/argo tunnel --url http://127.0.0.1:${ARGO_PORT} --no-autoupdate --edge-ip-version auto --protocol http2 > ${WORK_DIR}/argo.log 2>&1'
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

        systemctl daemon-reload
        systemctl enable sing-box argo
        systemctl restart sing-box
        systemctl restart argo

    else

        cat > /etc/init.d/sing-box <<EOF
#!/sbin/openrc-run
description="sing-box Trojan service"
command="${WORK_DIR}/sing-box"
command_args="run -C ${CONF_DIR}"
command_background=true
pidfile="/run/sing-box.pid"
EOF

        cat > /etc/init.d/argo <<EOF
#!/sbin/openrc-run
description="Cloudflare Argo Tunnel for Trojan"
command="/bin/sh"
command_args="-c '${WORK_DIR}/argo tunnel --url http://127.0.0.1:${ARGO_PORT} --no-autoupdate --edge-ip-version auto --protocol http2 > ${WORK_DIR}/argo.log 2>&1'"
command_background=true
pidfile="/run/argo.pid"
EOF

        chmod +x /etc/init.d/sing-box /etc/init.d/argo

        rc-update add sing-box default
        rc-update add argo default

        rc-service sing-box restart
        rc-service argo restart
    fi
}

service_action(){
    local svc="$1" action="$2"

    if command_exists systemctl; then
        systemctl "$action" "$svc"
    else
        rc-service "$svc" "$action"
    fi
}

get_argo_domain(){
    local domain=""

    for _ in $(seq 1 20); do
        domain=$(sed -n 's|.*https://\([^/]*trycloudflare\.com\).*|\1|p' \
            "${WORK_DIR}/argo.log" 2>/dev/null | head -n1 || true)

        [[ -n "$domain" ]] && break
        sleep 2
    done

    if [[ -z "$domain" ]]; then
        red "未能从 Argo 日志中取得 trycloudflare.com 域名。"
        red "请检查：journalctl -u argo -n 80 --no-pager"
        return 1
    fi

    printf '%s' "$domain"
}

# ================================================================
# Trojan 节点生成
# ================================================================

make_trojan_link(){
    local password="$1"
    local domain="$2"
    local isp="$3"

    local encoded_password encoded_domain encoded_name

    encoded_password=$(jq -rn --arg v "$password" '$v|@uri')
    encoded_domain=$(jq -rn --arg v "$domain" '$v|@uri')
    encoded_name=$(jq -rn --arg v "$isp" '$v|@uri')

    printf 'trojan://%s@%s:%s?security=tls&type=ws&host=%s&sni=%s&path=%%2Ftrojan-argo&fp=firefox#%s' \
        "$encoded_password" \
        "$CFIP" \
        "$CFPORT" \
        "$encoded_domain" \
        "$encoded_domain" \
        "$encoded_name"
}

write_subscription(){
    local password="$1"
    local domain="$2"

    local isp ip

    isp=$(get_isp)
    ip=$(get_realip)

    make_trojan_link "$password" "$domain" "$isp" > "$CLIENT_FILE"

    printf '%s' "$(cat "$CLIENT_FILE")" | base64 -w0 > "$SUB_FILE"

    chmod 600 "$CLIENT_FILE"
    chmod 644 "$SUB_FILE"

    SERVER_IP="$ip"
    SERVER_ISP="$isp"
    ARGO_DOMAIN="$domain"
}

# ================================================================
# Nginx 订阅服务
# ================================================================

write_nginx_config(){
    mkdir -p /etc/nginx/conf.d

    if [[ -f /etc/nginx/conf.d/sing-box.conf && ! -f /etc/nginx/conf.d/sing-box.conf.trojan-backup ]]; then
        cp -a /etc/nginx/conf.d/sing-box.conf /etc/nginx/conf.d/sing-box.conf.trojan-backup
    fi

    cat > /etc/nginx/conf.d/sing-box.conf <<EOF
server {
    listen ${SUB_PORT};
    listen [::]:${SUB_PORT};
    server_name _;

    add_header X-Content-Type-Options nosniff;

    location = /${SUB_PATH} {
        alias ${SUB_FILE};
        default_type 'text/plain; charset=utf-8';
        add_header Cache-Control "no-cache, no-store, must-revalidate";
    }

    location / {
        return 404;
    }

    location ~ /\\. {
        deny all;
    }
}
EOF

    nginx -t

    if command_exists ufw; then
        ufw allow "${SUB_PORT}/tcp" >/dev/null 2>&1 || true
    fi

    if command_exists firewall-cmd && command_exists systemctl && systemctl is-active --quiet firewalld; then
        firewall-cmd --permanent --add-port="${SUB_PORT}/tcp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi

    if command_exists iptables; then
        iptables -C INPUT -p tcp --dport "$SUB_PORT" -j ACCEPT 2>/dev/null ||
            iptables -I INPUT -p tcp --dport "$SUB_PORT" -j ACCEPT || true
    fi

    if command_exists systemctl; then
        systemctl enable nginx
        systemctl restart nginx
    else
        rc-update add nginx default 2>/dev/null || true
        rc-service nginx restart
    fi
}

subscription_url(){
    echo "http://$(get_realip):${SUB_PORT}/${SUB_PATH}"
}

# ================================================================
# 查看节点
# ================================================================

show_info(){
    [[ -s "$CLIENT_FILE" && -s "$SUB_FILE" ]] || {
        red "未找到 Trojan 节点，请先安装"
        return 1
    }

    echo

    green "===== Trojan + WebSocket + TLS 节点 ====="

    cat "$CLIENT_FILE"

    echo

    green "原始订阅（V2rayN / Shadowrocket / Loon 等）："
    purple "$(subscription_url)"

    green "Clash / Mihomo 转换订阅："
    purple "https://sublink.eooce.com/clash?config=$(subscription_url)"

    green "Sing-box 转换订阅："
    purple "https://sublink.eooce.com/singbox?config=$(subscription_url)"

    if [[ -x "${WORK_DIR}/qrencode" ]]; then
        "${WORK_DIR}/qrencode" "$(subscription_url)" || true
    fi
}

# ================================================================
# Telegram 推送
# ================================================================

telegram_push(){
    [[ -n "$TG_TOKEN" && -n "$TG_CHAT_ID" ]] || {
        yellow "未设置新的 TG_TOKEN，跳过 Telegram 推送"
        return 0
    }

    local link msg result

    link=$(subscription_url)

    msg="Trojan + WebSocket + TLS 安装完成
服务器：${SERVER_IP:-$(get_realip)}
Argo 域名：${ARGO_DOMAIN:-未知}
Trojan 订阅：${link}
Clash：https://sublink.eooce.com/clash?config=${link}
Sing-box：https://sublink.eooce.com/singbox?config=${link}"

    result=$(curl -fsS --max-time 15 \
        -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
        --data-urlencode "chat_id=${TG_CHAT_ID}" \
        --data-urlencode "text=${msg}" 2>&1) || {
        yellow "Telegram 推送失败（不影响安装）：${result:-请求失败}"
        return 0
    }

    if grep -q '"ok":true' <<<"$result"; then
        green "Telegram 推送成功"
    else
        yellow "Telegram 返回失败：$result"
    fi
}

# ================================================================
# 首次安装
# ================================================================

install_all(){

    if [[ -x "${WORK_DIR}/sing-box" ]] || {
        command_exists systemctl && systemctl is-active --quiet sing-box 2>/dev/null
    }; then
        red "检测到已有 sing-box 安装。为避免覆盖原四合一配置，本脚本停止安装。"
        yellow "如需在已有机器上使用，请先确认原配置已备份并自行选择卸载。"
        return 1
    fi

    require_supported_os
    install_packages

    mkdir -p "$WORK_DIR" "$CONF_DIR"

    install_binaries

    local password domain

    password=$(openssl rand -hex 24)

    write_singbox_config "$password" "$ARGO_PORT"

    write_services

    sleep 3

    domain=$(get_argo_domain) || return 1

    write_subscription "$password" "$domain"

    write_nginx_config

    save_state

    SERVER_IP=$(get_realip)
    ARGO_DOMAIN="$domain"

    green "Trojan 独立安装完成"

    show_info

    telegram_push
}

# ================================================================
# 重启 / 刷新 Argo
# ================================================================

refresh_argo(){
    service_action argo restart

    local domain password

    domain=$(get_argo_domain) || return 1

    password=$(jq -r \
        '.inbounds[] | select(.type=="trojan") | .users[0].password' \
        "${CONF_DIR}/inbounds.json")

    write_subscription "$password" "$domain"

    save_state

    show_info
}

# ================================================================
# 修改 Trojan 密码
# ================================================================

change_password(){
    local new_password

    read -r -p "输入新 Trojan 密码（直接回车随机生成）：" new_password

    [[ -n "$new_password" ]] || new_password=$(openssl rand -hex 24)

    jq --arg password "$new_password" \
        '(.inbounds[] | select(.type=="trojan") | .users[0].password)=$password' \
        "${CONF_DIR}/inbounds.json" > "${CONF_DIR}/inbounds.json.tmp"

    mv "${CONF_DIR}/inbounds.json.tmp" "${CONF_DIR}/inbounds.json"

    "${WORK_DIR}/sing-box" check -C "$CONF_DIR"

    service_action sing-box restart

    local domain

    domain=$(sed -n 's|.*https://\([^/]*trycloudflare\.com\).*|\1|p' \
        "${WORK_DIR}/argo.log" | head -n1)

    [[ -n "$domain" ]] || {
        red "未找到当前 Argo 域名"
        return 1
    }

    write_subscription "$new_password" "$domain"

    save_state

    show_info
}

# ================================================================
# 修改本地端口
# ================================================================

change_port(){
    local new_port

    read -r -p "输入新的 Trojan 本地端口（默认随机 2000-60000）：" new_port

    [[ -n "$new_port" ]] || new_port=$(shuf -i 2000-60000 -n 1)

    [[ "$new_port" =~ ^[0-9]+$ ]] &&
        ((new_port>=1 && new_port<=65535)) || {
        red "端口无效"
        return 1
    }

    ARGO_PORT="$new_port"

    save_state

    jq --argjson port "$new_port" \
        '(.inbounds[] | select(.type=="trojan") | .listen_port)=$port' \
        "${CONF_DIR}/inbounds.json" > "${CONF_DIR}/inbounds.json.tmp"

    mv "${CONF_DIR}/inbounds.json.tmp" "${CONF_DIR}/inbounds.json"

    if command_exists systemctl; then
        sed -i "s#127.0.0.1:[0-9]*#127.0.0.1:${new_port}#" \
            /etc/systemd/system/argo.service

        systemctl daemon-reload
    else
        sed -i "s#127.0.0.1:[0-9]*#127.0.0.1:${new_port}#" \
            /etc/init.d/argo
    fi

    service_action sing-box restart
    service_action argo restart

    yellow "Trojan 本地端口已修改为 ${new_port}"

    refresh_argo
}

# ================================================================
# 修改优选域名 / IP
# ================================================================

change_cfip(){
    local new_ip new_port

    read -r -p "输入 Trojan 优选域名/IP（当前 ${CFIP}）：" new_ip

    [[ -n "$new_ip" ]] || return 0

    read -r -p "输入端口（当前 ${CFPORT}）：" new_port

    [[ -n "$new_port" ]] || new_port="$CFPORT"

    [[ "$new_port" =~ ^[0-9]+$ ]] &&
        ((new_port>=1 && new_port<=65535)) || {
        red "端口无效"
        return 1
    }

    CFIP="$new_ip"
    CFPORT="$new_port"

    save_state

    local password domain

    password=$(jq -r \
        '.inbounds[] | select(.type=="trojan") | .users[0].password' \
        "${CONF_DIR}/inbounds.json")

    domain=$(sed -n 's|.*https://\([^/]*trycloudflare\.com\).*|\1|p' \
        "${WORK_DIR}/argo.log" | head -n1)

    [[ -n "$domain" ]] || {
        red "未找到当前 Argo 域名"
        return 1
    }

    write_subscription "$password" "$domain"

    show_info
}

# ================================================================
# 卸载
# ================================================================

uninstall_all(){
    echo "将停止并删除本脚本安装的 sing-box、Argo 和 Trojan 订阅配置。"

    read -r -p "确认卸载？输入 YES：" answer

    [[ "$answer" == "YES" ]] || {
        yellow "已取消"
        return 0
    }

    if command_exists systemctl; then

        systemctl disable --now sing-box argo 2>/dev/null || true

        rm -f /etc/systemd/system/sing-box.service
        rm -f /etc/systemd/system/argo.service

        systemctl daemon-reload

    else

        rc-service sing-box stop 2>/dev/null || true
        rc-service argo stop 2>/dev/null || true

        rc-update del sing-box default 2>/dev/null || true
        rc-update del argo default 2>/dev/null || true

        rm -f /etc/init.d/sing-box
        rm -f /etc/init.d/argo
    fi

    if command_exists systemctl; then
        systemctl stop nginx 2>/dev/null || true
    else
        rc-service nginx stop 2>/dev/null || true
    fi

    rm -rf "$WORK_DIR"

    rm -f /etc/nginx/conf.d/sing-box.conf

    if [[ -f /etc/nginx/conf.d/sing-box.conf.trojan-backup ]]; then
        mv /etc/nginx/conf.d/sing-box.conf.trojan-backup \
            /etc/nginx/conf.d/sing-box.conf
    fi

    nginx -t >/dev/null 2>&1 && {
        if command_exists systemctl; then
            systemctl start nginx
        else
            rc-service nginx start
        fi
    } || true

    green "Trojan 独立脚本相关配置已卸载。系统依赖包和 Nginx 本体未自动删除。"
}

# ================================================================
# 菜单
# ================================================================

menu(){
    while true; do

        echo

        purple "====== Trojan + WS + TLS 管理菜单 ======"

        green "1. 安装 Trojan（首次安装）"
        green "2. 查看节点与订阅"
        green "3. 重启/刷新 Argo 临时域名"
        green "4. 修改 Trojan 密码"
        green "5. 修改 Trojan 本地端口"
        green "6. 修改 Trojan 优选域名/IP"
        red   "7. 卸载本脚本安装的 Trojan 服务"
        green "0. 退出"

        read -r -p "请选择：" choice

        case "$choice" in
            1) install_all;;
            2) show_info;;
            3) refresh_argo;;
            4) change_password;;
            5) change_port;;
            6) change_cfip;;
            7) uninstall_all;;
            0) exit 0;;
            *) red "无效选项";;
        esac
    done
}

# ================================================================
# 命令行参数
# ================================================================

case "${1:-}" in
    -i|--install)
        install_all
        ;;
    -c|--check)
        show_info
        ;;
    -r|--restart)
        refresh_argo
        ;;
    -u|--uninstall)
        uninstall_all
        ;;
    -h|--help)
        echo "用法：bash $0 [-i|-c|-r|-u|-h]"
        echo "  -i 安装；-c 查看节点；-r 重启并刷新 Argo；-u 卸载；-h 帮助"
        ;;
    "")
        menu
        ;;
    *)
        red "未知参数：$1"
        exit 2
        ;;
esac
