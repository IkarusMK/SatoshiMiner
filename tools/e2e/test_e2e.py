"""SatoshiMiner against the real pool service and real Bitcoin Core (regtest).

Uses the test stack of the SatoshiCortex repository. Usage: see README.
On regtest every share is also a block.
"""
import os
import re
import select
import socket
import subprocess
import threading
import time

from mining_hilfe import fuelle_mempool
from satcortex import mining
from test_mining_stapel import _pruefe_belohnung, _ruf, stapel  # noqa: F401

CLI = os.environ["MINER_CLI"]
DIFFICULTY = "0.1"


def start(port, address, seconds):
    return subprocess.Popen(
        [CLI, "mine", "127.0.0.1", str(port), address, str(seconds), DIFFICULTY],
        stdout=subprocess.PIPE, text=True)


def result(process):
    out, _ = process.communicate(timeout=90)
    print(out)
    last = next(z for z in out.splitlines() if z.startswith("END"))
    return {k: int(re.search(rf"{k}: (\d+)", last)[1])
            for k in ("accepted", "rejected", "blocks")}, out


def test_empty_and_full_blocks_pay_everything_to_the_miner(stapel):  # noqa: F811
    fuelle_mempool(lambda *a: _ruf(stapel, *a), stapel["adresse"])
    before = _ruf(stapel, "getblockcount")
    stats, _ = result(start(mining.STRATUM_PORT, stapel["adresse"], 15))
    after = _ruf(stapel, "getblockcount")
    assert stats["accepted"] >= 2
    assert stats["blocks"] == stats["accepted"]
    assert after > before
    counts, rolled = [], 0
    for height in range(before + 1, after + 1):
        block, _ = _pruefe_belohnung(stapel, height)
        counts.append(len(block["tx"]))
        rolled += block["version"] & 0x1FFFE000 != 0
    print("Transactions per block:", counts, "with rolled version:", rolled)
    assert rolled > 0  # the GPU changes the version in three of four cases
    assert max(counts) > 100  # full blocks: with merkle branches


class Proxy:
    """Forwards to the pool and can cut the line."""

    def __init__(self, target):
        self.target, self.pairs = target, []
        self.server = socket.create_server(("127.0.0.1", 0))
        self.port = self.server.getsockname()[1]
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self):
        while True:
            try:
                client, _ = self.server.accept()
            except OSError:
                return
            pair = (client, socket.create_connection(("127.0.0.1", self.target)))
            self.pairs.append(pair)
            threading.Thread(target=self._pump, args=pair, daemon=True).start()

    @staticmethod
    def _pump(a, b):
        try:
            while True:
                for ready in select.select([a, b], [], [])[0]:
                    data = ready.recv(65536)
                    if not data:
                        return
                    (b if ready is a else a).sendall(data)
        except (OSError, ValueError):
            pass
        finally:
            a.close()
            b.close()

    def cut(self):
        for pair in self.pairs:
            for sock in pair:
                try:
                    sock.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass


def test_reconnects_after_a_cut(stapel):  # noqa: F811
    proxy = Proxy(mining.STRATUM_PORT)
    process = start(proxy.port, stapel["adresse"], 20)
    time.sleep(6)
    proxy.cut()
    time.sleep(1)
    middle = _ruf(stapel, "getblockcount")
    stats, out = result(process)
    assert len(proxy.pairs) == 2
    assert _ruf(stapel, "getblockcount") > middle
    assert stats["accepted"] >= 1


def test_wrong_address_is_reported(stapel):  # noqa: F811
    _, out = result(start(mining.STRATUM_PORT, "bcrt1qfalsch", 4))
    assert "rejects the address" in out
