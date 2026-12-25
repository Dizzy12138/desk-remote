import io
import socket
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import compare
import pair


class LabTests(unittest.TestCase):
    def test_proof(self):
        def side(sock, secret, host):
            with sock, sock.makefile("rb") as reader:
                sock.settimeout(2)
                return pair.authenticate(sock, reader, secret, host)

        with ThreadPoolExecutor(2) as pool:
            for wrong in [False, True]:
                a, b = socket.socketpair()
                host = pool.submit(side, a, b"x"*32, True)
                view = pool.submit(side, b, b"y"*32 if wrong else b"x"*32, False)
                if wrong:
                    self.assertRaises(ValueError, host.result)
                    self.assertRaises(ValueError, view.result)
                else:
                    self.assertEqual(host.result(), view.result()[::-1])
                    self.assertNotEqual(*host.result())

    def test_truncated(self):
        self.assertRaises(ValueError, pair.bounded_line, io.BytesIO(b"x"*66000+b"\n"))

    def test_complete_windows_only(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)/"log"
            data = """first_present_ms=1300
t_ms=1000 presented=0 fps=0 gap_ms=0
t_ms=2000 presented=40 fps=40 gap_ms=20
t_ms=3000 presented=60 fps=60 gap_ms=20
t_ms=4000 presented=0 fps=0 gap_ms=1000
"""
            path.write_text(data)
            self.assertRaises(ValueError, compare.summary, path)
            path.write_text(data+"presented_total=100 verified=true\n")
            self.assertEqual(compare.summary(path), (None, 1300, 2, 30, .5, 1000))

    def test_duplex_roles(self):
        import duplex
        self.assertEqual(list(duplex.plan(True,900,False)), [
            ("window",12),("window",900),("view",12),("view",900)])
        self.assertEqual(list(duplex.plan(False,900,True)), [
            ("view",12),("view",900),("host",12),("host",900)])

    def test_resolution_changes(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)/"video"
            path.write_text("frameWidth=3840 frameHeight=2160\nframeWidth=2560 frameHeight=1440\n")
            self.assertEqual(compare.resolutions(path), {"3840x2160":1,"2560x1440":1})

    def test_forward_closes_before_listener_restarts(self):
        from unittest.mock import patch
        stale, closed = socket.socketpair()
        ready, sender = socket.socketpair()
        with stale, ready, sender:
            closed.close()
            sender.sendall(b"probe")
            with patch("pair.socket.create_connection", side_effect=[stale, ready]):
                self.assertIs(pair.connect(False), ready)
            self.assertEqual(ready.recv(5), b"probe")
            self.assertEqual(stale.fileno(), -1)
