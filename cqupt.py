import argparse
import base64
import getpass
import html
import http.client
import ipaddress
import json
import os
import re
import sys
import time
from dataclasses import dataclass
from urllib.parse import parse_qs, urlencode, urlsplit

PORTAL_HOST = "192.168.200.2"
PORTAL_PAGE = f"http://{PORTAL_HOST}/a79.htm"
PORTAL_API = f"http://{PORTAL_HOST}:803/eportal/portal"
PROBE = "http://223.5.5.5/"
CALLBACK = "dr1003"
TIMEOUT = 5
MAX_BODY = 128 * 1024

AGENTS = {
    "android-chrome": "Mozilla/5.0 (Linux; Android 12; Pixel 6 Build/SD1A.210817.023; wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/94.0.4606.71 Mobile Safari/537.36",
    "ios-safari": "Mozilla/5.0 (iPhone13,2; U; CPU iPhone OS 14_0 like Mac OS X) AppleWebKit/602.1.50 (KHTML, like Gecko) Version/10.0 Mobile/15E148 Safari/602.1",
    "windows-edge": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/42.0.2311.135 Safari/537.36 Edge/12.246",
    "macos-safari": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_11_2) AppleWebKit/601.3.9 (KHTML, like Gecko) Version/9.0.2 Safari/601.3.9",
    "linux-firefox": "Mozilla/5.0 (X11; Ubuntu; Linux x86_64; rv:15.0) Gecko/20100101 Firefox/15.0.1",
}

ISP = ("cmcc", "telecom", "unicom", "xyw")


class PortalError(Exception):
    pass


@dataclass(frozen=True)
class Connection:
    ip: str
    mac: str
    ac_ip: str
    ac_name: str
    vlan: str


def get(url, agent):
    target = urlsplit(url)
    headers = {"User-Agent": agent}
    if target.hostname == PORTAL_HOST:
        headers["Referer"] = PORTAL_PAGE
    connection = http.client.HTTPConnection(target.hostname, target.port, timeout=TIMEOUT)
    try:
        path = target.path
        if target.query:
            path += "?" + target.query
        # Direct HTTP: do not use environment proxies or follow redirects.
        connection.request("GET", path, headers=headers)
        with connection.getresponse() as response:
            body = response.read(MAX_BODY + 1)
            if len(body) > MAX_BODY:
                raise PortalError("HTTP response exceeded size limit.")
            return response.status, response.getheader("Location"), body.decode("utf-8", errors="replace")
    except (OSError, http.client.HTTPException):
        raise PortalError("HTTP request failed; check connectivity to the campus network.") from None
    finally:
        connection.close()


def normalize_mac(mac):
    return mac.replace(":", "").replace("-", "").upper()


def probe(agent):
    status, location, body = get(PROBE, agent)
    next_url = re.search(r"<NextURL>\s*([^<]+?)\s*</NextURL>", body, re.IGNORECASE)
    if status == 404 and not location and not next_url:
        return None
    if not (300 <= status < 400 and location):
        location = html.unescape(next_url.group(1)) if next_url else None
    if not location:
        raise PortalError("Campus portal redirect not found; check the network and proxy settings.")

    try:
        target = urlsplit(location)
        if target.scheme != "http" or target.netloc not in (PORTAL_HOST, f"{PORTAL_HOST}:80"):
            raise ValueError
        if target.path != "/a79.htm":
            raise ValueError
        query = parse_qs(target.query)
        ip = str(ipaddress.IPv4Address(query["wlanuserip"][0]))
        ac_ip = str(ipaddress.IPv4Address(query["wlanacip"][0]))
        mac = normalize_mac(query["mac"][0])
        if not re.fullmatch(r"[0-9A-F]{12}", mac):
            raise ValueError
        return Connection(ip, mac, ac_ip, query.get("wlanacname", [""])[0], query.get("vlanid", ["0"])[0])
    except (KeyError, ValueError):
        raise PortalError("Invalid or unexpected campus portal redirect.") from None


def api(path, params, agent):
    status, _, body = get(f"{PORTAL_API}/{path}?{urlencode(params)}", agent)
    if status != 200:
        raise PortalError(f"ePortal {path} returned HTTP {status}.")
    body = body.strip()
    jsonp = re.fullmatch(rf"{CALLBACK}\s*\((.*)\)\s*;?", body, flags=re.DOTALL)
    try:
        result = json.loads(jsonp.group(1) if jsonp else body)
    except ValueError:
        raise PortalError(f"Invalid ePortal {path} response.") from None
    if not isinstance(result, dict):
        raise PortalError(f"Invalid ePortal {path} response.")
    return result


def b64(value):
    return base64.b64encode(value.encode("utf-8")).decode("ascii")


def load_config(client, agent):
    response = api("page/loadConfig", {
        "callback": CALLBACK,
        "wlan_user_ip": b64(client.ip),
        "wlan_ac_ip": b64(client.ac_ip),
        "wlan_vlan_id": client.vlan,
    }, agent)
    config = response.get("data")
    if str(response.get("code")) != "1" or not isinstance(config, dict):
        raise PortalError("ePortal did not provide the login page configuration.")
    if str(config.get("login_method")) != "1" or not all(
        isinstance(config.get(field), (str, int)) and str(config[field])
        for field in ("program_index", "page_index")
    ):
        raise PortalError("Unsupported or incomplete ePortal login configuration.")
    return config


def login(client, config, account, password, agent):
    use_b64 = str(config.get("no_filter_accandpwd")) == "1"
    fields = {
        "callback": CALLBACK,
        "login_method": "1",
        "user_account": b64(account) if use_b64 else account,
        "user_password": b64(password) if use_b64 else password,
        "is_base64encode": "1" if use_b64 else "0",
        "wlan_user_ip": client.ip,
        "wlan_user_ipv6": "",
        "wlan_user_mac": client.mac,
        "wlan_vlan_id": client.vlan,
        "wlan_ac_ip": client.ac_ip,
        "wlan_ac_name": client.ac_name,
        "authex_enable": "0",
        "enable_r3": config.get("enable_r3", ""),
        "terminal_type": "1",
        "mac_type": "0",
        "rcn": config.get("rcn", ""),
        "jsVersion": "4.X",
        "operate": "portal_login",
        "program_index": config["program_index"],
        "page_index": config["page_index"],
    }
    # Portal parameter encoding, not transport encryption.
    key = 0
    for byte in client.ip.encode("ascii"):
        key ^= byte
    params = {
        name: bytes(byte ^ key for byte in str(value if value is not None else "").encode("utf-8")).hex()
        for name, value in fields.items()
    }
    params.update(encrypt="1", lang="zh", v="998")
    return api("login", params, agent)


def get_password(args):
    password = os.getenv("CQUPT_UAC_PASSWORD") or args.passwd
    if password is None:
        if sys.stdin.isatty():
            password = getpass.getpass("Campus password: ")
        else:
            password = sys.stdin.readline().rstrip("\r\n")
    if not password:
        raise PortalError("No login password provided.")
    return password


def run(args):
    agent = AGENTS[args.ua]
    client = probe(agent)
    if client is None:
        print("Campus network is already online.")
        return
    if args.ipv4 != "auto" and args.ipv4 != client.ip:
        raise PortalError("The portal detected a different IPv4 address than --ipv4-addr.")
    if args.mac != "auto" and normalize_mac(args.mac) not in ("000000000000", client.mac):
        raise PortalError("The portal detected a different MAC address than --mac-addr.")

    config = load_config(client, agent)
    account = f",0,{args.account}@{args.isp}"
    password = get_password(args)
    try:
        response = login(client, config, account, password, agent)
    except PortalError as error:
        raise PortalError(f"{error} Login was not retried; verify connectivity before retrying.") from None
    if str(response.get("result")) not in ("1", "ok") and str(response.get("ret_code")) != "2":
        raise PortalError("ePortal rejected the login. Check the account, password and ISP.")

    # Retry only the connectivity check, never the credential submission.
    for attempt in range(3):
        if attempt:
            time.sleep(1)
        try:
            if probe(agent) is None:
                print("Campus login succeeded; Internet connectivity verified.")
                return
        except PortalError:
            pass
    raise PortalError("ePortal accepted the login, but Internet connectivity could not be verified.")


def main(argv=None):
    parser = argparse.ArgumentParser(description="Log in to the CQUPT campus network (ePortal).")
    parser.add_argument("account", help="unified authentication account")
    parser.add_argument("--isp", choices=ISP, default="cmcc", help="network provider (default: cmcc)")
    parser.add_argument("--ipv4-addr", dest="ipv4", default="auto", help="check the portal-detected IPv4 address")
    parser.add_argument("--mac-addr", dest="mac", default="auto", help="check the portal-detected MAC address")
    parser.add_argument("--user-agent", dest="ua", choices=AGENTS, default="linux-firefox")
    parser.add_argument("--force-password", dest="passwd", help="provide the password on the command line (discouraged)")
    args = parser.parse_args(argv)
    try:
        run(args)
    except (PortalError, EOFError) as error:
        print(f"Error: {error or 'No login password provided.'}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("Login canceled.", file=sys.stderr)
        return 130
    return 0


if __name__ == "__main__":
    sys.exit(main())
