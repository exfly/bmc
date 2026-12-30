#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
example="$root/example/ansible-docker"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
# 只执行正式任务中的 shell，所有系统命令均用本地夹具替换。
extract() {
    local task=$1 file=$2 line active=false shell=false
    while IFS= read -r line; do
        if [[ "$line" == "    - name: $task" ]]; then active=true; continue; fi
        if "$active"; then
            if [[ "$line" == '      ansible.builtin.shell: |' ]]; then shell=true; continue; fi
            if "$shell"; then
                [[ "$line" == '        '* ]] || break
                printf '%s\n' "${line#        }"
            fi
        fi
    done < "$file"
}
grep -Eq '"firewall-backend": "nftables"' "$example/files/daemon.json" || fail 'daemon 未使用原生 nftables'
extract '检查已有转发防火墙规则' "$example/install.yaml" > "$work/firewall.sh"
extract '应用 IP forwarding' "$example/install.yaml" > "$work/forward.sh"
[[ -s "$work/firewall.sh" && -s "$work/forward.sh" ]] || fail '缺少防火墙或 forwarding 任务'
for setting in net.ipv4.ip_forward net.ipv6.conf.all.forwarding; do
    grep -Fq "$setting = 1" "$example/install.yaml" || fail "未持久设置 $setting"
done
grep -Fq '/etc/sysctl.d/99-bmc-docker-forwarding.conf' "$example/install.yaml" || fail '缺少持久 forwarding 文件'
mkdir "$work/bin"
cat > "$work/bin/nft" <<'SH'
#!/usr/bin/env bash
printf 'nft %s\n' "$*" >> "$RECORD"
[[ "$*" == 'list ruleset' ]] || exit 91
[[ "${NFT_STATUS:-0}" == 0 ]] || exit "$NFT_STATUS"
printf '%s\n' "${NFT_RULES:-table ip fixture { }}"
SH
for tool in iptables-save ip6tables-save iptables-legacy-save ip6tables-legacy-save; do
    printf '#!/bin/bash\nif [[ -z "${POLICY_TOOL:-}" || "${0##*/}" == "$POLICY_TOOL" ]]; then printf "%%s\\n" "${POLICY:-:FORWARD ACCEPT [0:0]}"; else printf ":FORWARD ACCEPT [0:0]\\n"; fi\nexit "${SAVE_STATUS:-0}"\n' > "$work/bin/$tool"
done
cat > "$work/bin/sysctl" <<'SH'
#!/usr/bin/env bash
printf 'sysctl %s\n' "$*" >> "$RECORD"
[[ "${SYSCTL_STATUS:-0}" == 0 ]] || exit "$SYSCTL_STATUS"
if [[ "$1" == -n ]]; then printf '%s\n' "${FORWARDING:-1}"; else [[ "$1" == -w && "$2" == *=1 ]] || exit 92; fi
SH
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" RECORD="$work/record"
: > "$RECORD"
bash "$work/firewall.sh" || fail '接受策略不应失败'
for policy in ':FORWARD DROP [0:0]' ':FORWARD DROP [7:99]' '-A FORWARD -j DROP' '-A FORWARD -j REJECT'; do
    if POLICY="$policy" bash "$work/firewall.sh" > "$work/output" 2>&1; then fail '接受 iptables FORWARD DROP'; fi
    grep -Fq 'FORWARD DROP' "$work/output" || fail '缺少 DROP 处理提示'
done
large_rules=$(printf '%s\n' ':FORWARD DROP [0:0]'; for ((rule=0; rule<5000; rule++)); do printf '%s\n' '-A FORWARD -s 192.0.2.1 -j ACCEPT'; done)
for tool in iptables-save ip6tables-save iptables-legacy-save ip6tables-legacy-save; do
    if POLICY_TOOL="$tool" POLICY="$large_rules" bash "$work/firewall.sh" > "$work/output" 2>&1; then
        fail "接受 $tool 5000 条规则中的 FORWARD DROP"
    fi
    grep -Fq 'FORWARD DROP' "$work/output" || fail '大规则集缺少 DROP 处理提示'
done
for policy in ':DOCKER-USER - [0:0]' '-A DOCKER-USER -j RETURN'; do
    POLICY="$policy" bash "$work/firewall.sh" || fail '空 DOCKER-USER 链或默认 RETURN 不应失败'
done
for tool in iptables-save ip6tables-save iptables-legacy-save ip6tables-legacy-save; do
    for rule in '-s 192.0.2.0/24 -j DROP' '-j REJECT' '-j CUSTOM' '-s 192.0.2.0/24 -j RETURN' '-m comment --comment audit -j RETURN'; do
        if POLICY_TOOL="$tool" POLICY="-A DOCKER-USER $rule" bash "$work/firewall.sh" > "$work/output" 2>&1; then
            fail "接受 $tool DOCKER-USER 自定义规则 $rule"
        fi
        grep -Fq 'DOCKER-USER' "$work/output" || fail '缺少自定义规则提示'
        grep -Fq '迁移到独立 nft forward 链' "$work/output" || fail '缺少管理员迁移提示'
    done
done
rules=$'table inet firewall {\n chain forward {\n type filter hook forward priority filter; policy drop;\n }\n}'
if NFT_RULES="$rules" bash "$work/firewall.sh" > "$work/output" 2>&1; then fail '接受 nft forward policy drop'; fi
rules=$'table inet firewall {\n chain forward {\n type filter hook forward priority filter; policy accept;\n drop\n }\n}'
if NFT_RULES="$rules" bash "$work/firewall.sh" > "$work/output" 2>&1; then fail '接受 nft forward 显式 drop'; fi
for setting in NFT_STATUS SAVE_STATUS; do
    if env "$setting=42" bash "$work/firewall.sh" > "$work/output" 2>&1; then fail "忽略 $setting 失败"; fi
done
: > "$RECORD"
bash "$work/forward.sh" > "$work/output"
! grep -q 'sysctl -w' "$RECORD" || fail '重复设置已启用的 forwarding'
! grep -q updated "$work/output" || fail '重复运行标记 changed'
FORWARDING=0 bash "$work/forward.sh" > "$work/output"
[[ $(grep -c 'sysctl -w' "$RECORD") == 2 ]] || fail '没有启用双栈 forwarding'
grep -q updated "$work/output" || fail '启用 forwarding 未报告 changed'
if SYSCTL_STATUS=42 bash "$work/forward.sh" > "$work/output" 2>&1; then fail '忽略 sysctl 失败'; fi
! grep -Eq '(flush ruleset|iptables .* (-P|-F)|iptables .*FORWARD ACCEPT)' "$example/install.yaml" || fail '修改了现有防火墙规则'
for module in nf_conntrack nf_nat nft_chain_nat nft_masq veth bridge; do
    grep -Fq "$module" "$example/tasks/ubuntu-dependencies.yaml" || fail "Ubuntu 缺少 $module 检查"
    grep -Fq "$module" "$example/tasks/rocky-dependencies.yaml" || fail "Rocky 缺少 $module 检查"
done
printf '%s\n' 'ansible-docker 原生 nftables mock 测试通过'
