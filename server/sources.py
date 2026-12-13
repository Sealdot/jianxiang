import http.client
import ipaddress
import socket
import ssl
import time
from urllib.parse import urljoin, urlsplit
from bs4 import BeautifulSoup
from . import config

PUBLIC_HOSTS = {
    "mp.weixin.qq.com",
    "www.douyin.com",
    "v.douyin.com",
    "www.iesdouyin.com",
    "m.douyin.com",
}


def extract(url):
    deadline = time.monotonic() + min(config.TIMEOUT, 8)
    try:
        for _ in range(4):
            p = urlsplit(url)
            fixture = (
                config.PROFILE == "test"
                and config.MOCK_ORIGIN
                and (p.scheme + "://" + p.netloc) == config.MOCK_ORIGIN
            )
            if (
                p.username
                or p.password
                or not (
                    fixture
                    or (
                        p.scheme == "https"
                        and p.hostname in PUBLIC_HOSTS
                        and p.port in (None, 443)
                    )
                )
            ):
                return None, "missing", "Original link saved. Content extraction is unavailable for this source."
            timeout = max(0.1, deadline - time.monotonic())
            if fixture:
                con = http.client.HTTPConnection(p.hostname, p.port, timeout=timeout)
            else:
                addresses = socket.getaddrinfo(p.hostname, 443, type=socket.SOCK_STREAM)
                if not addresses or any(
                    not ipaddress.ip_address(r[4][0]).is_global for r in addresses
                ):
                    return None, "missing", "Source address unavailable."
                con = http.client.HTTPSConnection(p.hostname, timeout=timeout)
                sock = socket.create_connection((addresses[0][4][0], 443), timeout)
                try:
                    con.sock = ssl.create_default_context().wrap_socket(
                        sock, server_hostname=p.hostname
                    )
                except BaseException:
                    sock.close()
                    raise
            try:
                con.request(
                    "GET",
                    (p.path or "/") + ("?" + p.query if p.query else ""),
                    headers={
                        "Accept": "text/html",
                        "Accept-Encoding": "identity",
                        "User-Agent": "Jianxiang/2.2",
                    },
                )
                r = con.getresponse()
                if r.status in (301, 302, 303, 307, 308):
                    new = r.getheader("Location")
                    if not new:
                        break
                    url = urljoin(url, new)
                    continue
                if not 200 <= r.status < 300:
                    return None, "missing", "Source returned HTTP " + str(r.status)
                if r.getheader("Content-Encoding", "identity") not in ("", "identity"):
                    return None, "missing", "Unsupported page encoding."
                payload = bytearray()
                while len(payload) <= 2_000_000:
                    if time.monotonic() > deadline:
                        raise TimeoutError()
                    chunk = r.read1(32768)
                    if not chunk:
                        break
                    payload.extend(chunk)
                if len(payload) > 2_000_000:
                    return None, "missing", "Page too large."
            finally:
                con.close()
            soup = BeautifulSoup(bytes(payload), "html.parser")
            for node in soup(["script", "style", "nav", "footer"]):
                node.decompose()
            part = soup.select_one("#js_content, article, main")
            value = part.get_text("\n", strip=True) if part else ""
            if value:
                return value, "available", "Retrieved public page content."
            desc = soup.select_one(
                'meta[name="description"],meta[property="og:description"]'
            )
            if desc and desc.get("content", "").strip():
                return desc["content"].strip(), "partial", "Only a page description was available."
            return None, "missing", "No readable page content found."
    except (OSError, ValueError, http.client.HTTPException):
        return None, "missing", "Connection timed out or source unavailable."
    return None, "missing", "Could not retrieve content after redirect."
