#!/usr/bin/env python3
"""Validate the public coordinator origin at package time, identically for both desktop clients."""
import ipaddress, re, sys
from urllib.parse import urlsplit
raw = sys.argv[1]
mode = sys.argv[2] if len(sys.argv) > 2 else 'test'
if mode not in ('test', 'release'):
    sys.exit('请指定正确的构建模式。')
if not raw:
    if mode == 'release':
        sys.exit('正式分发需要显式设置 DESK_DEFAULT_SERVER，不能使用旧测试服务。')
    raise SystemExit(0)
try:
    if not re.fullmatch(r'https://[a-zA-Z0-9.\[\]:-]+/?', raw):
        raise ValueError()
    parsed = urlsplit(raw)
    host = parsed.hostname or ''
    if parsed.port == 0 or parsed.netloc.endswith(':') or not host or len(host) > 253:
        raise ValueError()
    if not re.fullmatch(r'(?:\[[0-9a-fA-F:]+\]|[a-zA-Z0-9.-]+)(?::[0-9]{1,5})?', parsed.netloc):
        raise ValueError()
    if ':' in host or re.fullmatch(r'[0-9.]+', host):
        ip = ipaddress.ip_address(host)
        target = getattr(ip, 'ipv4_mapped', None) or ip
        if target.is_loopback or target.is_unspecified or target.is_multicast:
            raise ValueError()
        host = f'[{ip}]' if ip.version == 6 else str(ip)
    elif host == 'localhost' or host.endswith('.localhost') or not all(
            re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', label) for label in host.split('.')):
        raise ValueError()
    print('https://' + host + (f':{parsed.port}' if parsed.port and parsed.port != 443 else ''))
except ValueError:
    sys.exit('DESK_DEFAULT_SERVER 必须是可跨设备访问的 HTTPS 域名或 IP，可带端口，不能含路径、账号或票据。')
