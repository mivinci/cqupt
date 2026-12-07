#!/bin/bash

set -eo pipefail

banner() {
    printf '%s\n' '
   ____ ___  _   _ ____ _____
  / ___/ _ \| | | |  _ \_   _|
 | |  | | | | | | | |_) || |
 | |__| |_| | |_| |  __/ | |
  \____\__\_\\___/|_|    |_|.edu.cn
'
}

portal_page='http://192.168.200.2/a79.htm'
portal_api='http://192.168.200.2:803/eportal/portal'
probe_url='http://223.5.5.5/'

declare -A agents=(
    ['Android (Chrome)']='Mozilla/5.0 (Linux; Android 12; Pixel 6 Build/SD1A.210817.023; wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/94.0.4606.71 Mobile Safari/537.36'
    ['iOS (Safari)']='Mozilla/5.0 (iPhone13,2; U; CPU iPhone OS 14_0 like Mac OS X) AppleWebKit/602.1.50 (KHTML, like Gecko) Version/10.0 Mobile/15E148 Safari/602.1'
    ['Windows (Edge)']='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/42.0.2311.135 Safari/537.36 Edge/12.246'
    ['macOS (Safari)']='Mozilla/5.0 (Macintosh; Intel Mac OS X 10_11_2) AppleWebKit/601.3.9 (KHTML, like Gecko) Version/9.0.2 Safari/601.3.9'
    ['Linux (Firefox)']='Mozilla/5.0 (X11; Ubuntu; Linux x86_64; rv:15.0) Gecko/20100101 Firefox/15.0.1'
    ['Playstation 5']='Mozilla/5.0 (PlayStation; PlayStation 5/2.26) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/13.0 Safari/605.1.15'
    ['Xbox Series X']='Mozilla/5.0 (Windows NT 10.0; Win64; x64; Xbox; Xbox Series X) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/48.0.2564.82 Safari/537.36 Edge/20.02'
    ['Nintendo Switch']='Mozilla/5.0 (Nintendo Switch; WifiWebAuthApplet) AppleWebKit/601.6 (KHTML, like Gecko) NF/4.0.0.5.10 NintendoBrowser/5.1.0.13343'
    ['Amazon Kindle 4']='Mozilla/5.0 (X11; U; Linux armv7l like Android; en-us) AppleWebKit/531.2+ (KHTML, like Gecko) Version/5.0 Safari/533.2+ Kindle/3.0+'
    ['Google Bot']='Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)'
    ['Bing Bot']='Mozilla/5.0 (compatible; bingbot/2.0; +http://www.bing.com/bingbot.htm)'
    ['Yahoo! Bot']='Mozilla/5.0 (compatible; Yahoo! Slurp; http://help.yahoo.com/help/us/ysearch/slurp)'
)


declare -A nets=(
    ['Other']='xyw'
    ['China Telecom']='telecom'
    ['China Unicom']='unicom'
    ['China Mobile']='cmcc'
)

error() {
    printf 'Error: %s\n' "$*" >&2
}

request() {
    local response
    response=$(curl -q -s --noproxy '*' --max-time 5 --max-filesize 131072 \
        --user-agent "$user_agent" --write-out '\n%{http_code}\n%{redirect_url}\n.' "$@") || return 1
    response=${response%$'\n.'}
    http_redirect=${response##*$'\n'}
    response=${response%$'\n'*}
    http_status=${response##*$'\n'}
    http_body=${response%$'\n'*}
}

decode_query() {
    local LC_ALL=C text=${1//+/ } byte
    while [[ $text == *%* ]]; do
        printf '%s' "${text%%\%*}"
        text=${text#*\%}
        byte=${text:0:2}
        [[ $byte == [[:xdigit:]][[:xdigit:]] && $byte != 00 ]] || return 1
        printf '%b' "\\x$byte"
        text=${text:2}
    done
    printf '%s' "$text"
}

valid_ipv4() {
    local part
    local -a parts
    [[ $1 =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
    IFS=. read -r -a parts <<< "$1"
    for part in "${parts[@]}"; do
        (( part <= 255 )) || return 1
    done
}

# A probe returns 0 for online, 1 for captive, or 2 for an unexpected response.
probe() {
    local redirect='' next_url='<[Nn]ext[Uu][Rr][Ll]>[[:space:]]*([^<]+)'
    local parameter field value
    local -a query
    request "$probe_url" || return 2
    if [[ $http_status == 3?? && -n $http_redirect ]]; then
        redirect=$http_redirect
    elif [[ $http_body =~ $next_url ]]; then
        redirect=${BASH_REMATCH[1]//&amp;/\&}
        redirect=${redirect%"${redirect##*[![:space:]]}"}
    elif [[ $http_status == 404 && -z $http_redirect ]]; then
        return 0
    fi

    case $redirect in
        "$portal_page"\?*|http://192.168.200.2:80/a79.htm\?*) ;;
        *) return 2 ;;
    esac
    wlan_ip='' wlan_mac='' ac_ip='' ac_name='' vlan='0'
    IFS='&' read -r -a query <<< "${redirect#*\?}"
    for parameter in "${query[@]}"; do
        field=${parameter%%=*}
        case $field in
            wlanuserip|mac|wlanacip|wlanacname|vlanid) ;;
            *) continue ;;
        esac
        value=$(decode_query "${parameter#*=}") || return 2
        case $field in
            wlanuserip) wlan_ip=$value ;;
            mac) wlan_mac=${value//[:-]/}; wlan_mac=${wlan_mac^^} ;;
            wlanacip) ac_ip=$value ;;
            wlanacname) ac_name=$value ;;
            vlanid) vlan=${value:-0} ;;
        esac
    done
    valid_ipv4 "$wlan_ip" && valid_ipv4 "$ac_ip" && [[ $wlan_mac =~ ^[0-9A-F]{12}$ ]] || return 2
    return 1
}

# Read only the documented ePortal fields, at their expected JSON paths.
# Selected string values are unescaped ASCII in the protocol; reject escapes there.
portal_fields() {
    LC_ALL=C awk '
        function trim() { sub(/^[[:space:]]+/, "", rest) }
        function accept(token) {
            trim()
            if (substr(rest, 1, length(token)) != token) return 0
            rest = substr(rest, length(token) + 1)
            return 1
        }
        function string_token() {
            if (!match(rest, /^"([^"\\[:cntrl:]]|\\.)*"/)) exit 1
            scalar = substr(rest, 2, RLENGTH - 2)
            rest = substr(rest, RLENGTH + 1)
        }
        function value(path, depth,    key, child, quoted) {
            if (depth > 64) exit 1
            if (accept("{")) {
                if (accept("}")) return
                do {
                    trim()
                    string_token()
                    key = scalar
                    if (!accept(":")) exit 1
                    if (path == "" && key ~ /^(code|result|ret_code|data)$/) child = key
                    else child = path == "data" ? "data." key : "-"
                    value(child, depth + 1)
                } while (accept(","))
                if (!accept("}")) exit 1
                return
            }
            if (accept("[")) {
                if (accept("]")) return
                do { value("-", depth + 1) } while (accept(","))
                if (!accept("]")) exit 1
                return
            }
            quoted = substr(rest, 1, 1) == "\""
            if (quoted) {
                string_token()
            } else {
                if (!match(rest, /^(true|false|null|-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?)/)) exit 1
                scalar = substr(rest, 1, RLENGTH)
                rest = substr(rest, RLENGTH + 1)
            }
            if (path ~ /^(code|result|ret_code|data\.(program_index|page_index|login_method|no_filter_accandpwd|enable_r3|rcn))$/) {
                if (scalar ~ /[\\[:cntrl:]]/ || path in fields) exit 1
                fields[path] = (!quoted && scalar == "null") ? "" : scalar
            }
        }
        { rest = rest $0 "\n" }
        END {
            jsonp = accept("dr1003")
            if (jsonp && !accept("(")) exit 1
            trim()
            if (substr(rest, 1, 1) != "{") exit 1
            value("", 0)
            if (jsonp) {
                if (!accept(")")) exit 1
                accept(";")
            }
            trim()
            if (rest != "") exit 1
            for (key in fields) print key "=" fields[key]
        }
    ' <<< "$http_body"
}

b64() {
    local encoded
    encoded=$(printf '%s' "$1" | base64) || return 1
    printf '%s' "${encoded//$'\n'/}"
}

load_config() {
    local ip_b64 ac_b64 fields field
    ip_b64=$(b64 "$wlan_ip") && ac_b64=$(b64 "$ac_ip") || return 1
    request --referer "$portal_page" --get "$portal_api/page/loadConfig" \
        --data-urlencode callback=dr1003 --data-urlencode "wlan_user_ip=$ip_b64" \
        --data-urlencode "wlan_ac_ip=$ac_b64" --data-urlencode "wlan_vlan_id=$vlan" || return 1
    [[ $http_status == 200 ]] && fields=$(portal_fields) || return 1
    local code='' method=''
    while IFS= read -r field; do
        case $field in
            code=*) code=${field#*=} ;;
            data.login_method=*) method=${field#*=} ;;
            data.program_index=*) program=${field#*=} ;;
            data.page_index=*) page=${field#*=} ;;
            data.no_filter_accandpwd=1) base64_credentials=1 ;;
            data.enable_r3=*) enable_r3=${field#*=} ;;
            data.rcn=*) rcn=${field#*=} ;;
        esac
    done <<< "$fields"
    [[ $code == 1 && $method == 1 && -n $program && -n $page ]]
}

login_param() {
    local LC_ALL=C value=$2 i byte
    printf '%s=' "$1"
    for ((i = 0; i < ${#value}; i++)); do
        printf -v byte '%d' "'${value:i:1}"
        printf '%02x' "$((byte ^ xor_key))"
    done
    printf '&'
}

login() {
    local LC_ALL=C encoded_account=$1 encoded_password=$2 xor_key=0 i byte
    local fields field result='' ret_code=''
    if ((base64_credentials)); then
        encoded_account=$(b64 "$encoded_account") && encoded_password=$(b64 "$encoded_password") || return 2
    fi
    for ((i = 0; i < ${#wlan_ip}; i++)); do
        printf -v byte '%d' "'${wlan_ip:i:1}"
        xor_key=$((xor_key ^ byte))
    done

    # Match the portal encoding and keep the credential fields off curl's argv.
    request --referer "$portal_page" --config - < <(
        printf 'url = "%s/login?' "$portal_api"
        login_param callback dr1003
        login_param login_method 1
        login_param user_account "$encoded_account"
        login_param user_password "$encoded_password"
        login_param is_base64encode "$base64_credentials"
        login_param wlan_user_ip "$wlan_ip"
        login_param wlan_user_ipv6 ''
        login_param wlan_user_mac "$wlan_mac"
        login_param wlan_vlan_id "$vlan"
        login_param wlan_ac_ip "$ac_ip"
        login_param wlan_ac_name "$ac_name"
        login_param authex_enable 0
        login_param enable_r3 "$enable_r3"
        login_param terminal_type 1
        login_param mac_type 0
        login_param rcn "$rcn"
        login_param jsVersion 4.X
        login_param operate portal_login
        login_param program_index "$program"
        login_param page_index "$page"
        printf 'encrypt=1&lang=zh&v=998"\n'
    ) || return 2
    [[ $http_status == 200 ]] || return 2
    fields=$(portal_fields) || return 2
    while IFS= read -r field; do
        case $field in
            result=*) result=${field#*=} ;;
            ret_code=*) ret_code=${field#*=} ;;
        esac
    done <<< "$fields"
    [[ $result == 1 || $result == ok || $ret_code == 2 ]]
}

main() {
    local account net agent expected_ip confirm password status attempt
    local user_agent=${agents['Linux (Firefox)']}
    local -a agent_choices=('Linux (Firefox)')
    local http_body http_status http_redirect wlan_ip wlan_mac ac_ip ac_name vlan
    local program='' page='' base64_credentials=0 enable_r3='' rcn=''
    if [[ ${1:-} == -h || ${1:-} == --help ]]; then
        printf '%s\n' 'Usage: bash cqupt.sh' 'Interactive ePortal login. Requires Bash 5, curl, awk and base64.'
        return
    fi
    banner
    local command
    for command in curl awk base64; do
        command -v "$command" >/dev/null || { error "Required command not found: $command"; return 1; }
    done

    status=0
    probe || status=$?
    case $status in
        0) echo 'Campus network is already online.'; return ;;
        1) ;;
        *) error 'Campus portal redirect not found or invalid.'; return 1 ;;
    esac

    read -r -p 'Account: ' account
    [[ -n $account ]] || { error 'No account provided.'; return 1; }
    PS3="Network provider (select 'Other' if you are a teacher): "
    select net in 'China Mobile' 'China Telecom' 'China Unicom' 'Other'; do
        [[ -n $net ]] && break
    done
    [[ -n $net ]] || return 1
    PS3='User agent: '
    for agent in "${!agents[@]}"; do
        [[ $agent == 'Linux (Firefox)' ]] || agent_choices+=("$agent")
    done
    select agent in "${agent_choices[@]}"; do
        [[ -n $agent ]] && break
    done
    [[ -n $agent ]] || return 1
    user_agent=${agents[$agent]}

    read -r -p "Confirm portal IPv4 (blank for $wlan_ip): " expected_ip
    if [[ -n $expected_ip && $expected_ip != "$wlan_ip" ]]; then
        error 'The specified IPv4 address does not match the portal redirect.'
        return 1
    fi
    read -r -p "Sign in as '$account, $net, $agent, $wlan_ip'? [Y/n]: " confirm
    [[ $confirm != [Nn]* ]] || return 0
    load_config || { error 'Could not read a supported ePortal login configuration.'; return 1; }

    password=${CQUPT_UAC_PASSWORD:-}
    if [[ -z $password ]]; then
        read -rs -p 'Password (invisible): ' password || [[ -n $password ]] || return 1
        printf '\n'
    fi
    [[ -n $password ]] || { error 'No password provided.'; return 1; }

    status=0
    login ",0,$account@${nets[$net]}" "$password" || status=$?
    unset password
    case $status in
        0) ;;
        1) error 'ePortal rejected the login. Check the account, password and ISP.'; return 1 ;;
        *) error 'Login could not be confirmed and was not retried.'; return 1 ;;
    esac

    for attempt in 1 2 3; do
        if probe; then
            echo 'Campus login succeeded; Internet connectivity verified.'
            return
        fi
        [[ $attempt == 3 ]] || sleep 1
    done
    error 'ePortal accepted the login, but Internet connectivity could not be verified.'
    return 1
}

main "$@"
