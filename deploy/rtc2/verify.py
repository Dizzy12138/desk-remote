"""Verify the coordinator before embedding its address. No auth material is sent."""
import json
import sys
from urllib.parse import urlsplit
from urllib.request import build_opener, HTTPRedirectHandler


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def check(origin):
    url = urlsplit(origin)
    if url.port == 44205 or url.username or url.password or url.path or url.query or url.fragment:
        raise ValueError("unexpected coordinator origin")
    if origin not in ('http://127.0.0.1:28787', 'http://10.0.6.12:28787') and url.scheme != 'https':
        raise ValueError("external HTTPS required")
    with build_opener(NoRedirect).open(origin + '/v1/public/status', timeout=8) as response:
        status = json.loads(response.read(65536))
    caps = status['capabilities']
    required = dict(rtcLab=True, rtc=True, directOnly=True, leaseScopedAccess=True,
                    relayAllowed=False, clipboardRelay=False, fileRelay=False)
    if status.get('ok') is not True or not all(caps.get(k) is v for k,v in required.items()):
        raise ValueError('RTC lab unavailable or transport policy mismatch')
    if status['components']['managedNetwork'] != 'disabled':
        raise ValueError('unexpected mesh service')
    print('RTC 2.0 独立协调服务就绪，已核对纯直连策略')


if __name__ == '__main__':
    check(sys.argv[1])
