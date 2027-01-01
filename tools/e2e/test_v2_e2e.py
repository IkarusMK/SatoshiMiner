"""SatoshiMiner against the official Stratum V2 pool and Bitcoin Core (regtest).

Needs MINER_CLI, BITCOIN_DIR (Bitcoin Core with `bin/bitcoin`) and POOL_SV2
(`pool_sv2` from stratum-mining/sv2-apps). Every share is also a block here.
"""
import json
import os
import re
import socket
import subprocess
import threading
import time
from pathlib import Path

import pytest

CLI, CORE, POOL = (os.environ[k] for k in ("MINER_CLI", "BITCOIN_DIR", "POOL_SV2"))
# Throwaway keys from the example configuration of sv2-apps.
STATIC = "2Zdzjqd9c7EB4C9FBuqyDNzErruL4DNrJHoL5jhdE6QVArUTR8"
CERTIFICATE = ("11HpWbvGUzBwSTTVZMX6Dc1bVAupxFfvzkFqWfcQzXwVWWeCFQ6rQTDtrNbv4ncSx11gBb1trRbuhuCuXNptqbQBHnyx4"
               "VJKULV9e4AWew")
KEY = "9auqWEzQDVyd2oe1JVGFLMLHZtCo2FFqZwtKA5gd9xbuEu7PH72"
OTHER_KEY = "9bXiEd8boQVhq7WddEcERUL5tyyJVFYdU8th3HfbNXK3Yw6GRXh"


def free_port():
    with socket.create_server(("127.0.0.1", 0)) as s:
        return s.getsockname()[1]


def wait_until(check, seconds=20):
    end = time.time() + seconds
    while time.time() < end:
        if check():
            return
        time.sleep(0.2)
    raise AssertionError("timed out")


def is_open(port):
    with socket.socket() as s:
        return s.connect_ex(("127.0.0.1", port)) == 0


class Stack:
    def __init__(self, folder: Path):
        self.folder, self.data = folder, folder / "btc"
        self.data.mkdir(mode=0o700)
        self.rpc, self.port = free_port(), free_port()
        self.node = subprocess.Popen(
            [f"{CORE}/bin/bitcoin", "-m", "node", "-regtest", f"-datadir={self.data}", "-ipcbind=unix", "-listen=0",
             f"-rpcport={self.rpc}", "-fallbackfee=0.0002", "-printtoconsole=0"])
        wait_until(lambda: self.call("getblockcount", check=False) == 0)
        self.call("createwallet", "t")
        self.pool_address, self.miner_address = self.call("getnewaddress"), self.call("getnewaddress")
        self.call("generatetoaddress", "140", self.call("getnewaddress"))
        self.start_pool()

    def start_pool(self):
        config = self.folder / "pool.toml"
        config.write_text(f'''static_private_key = "{STATIC}"
certificate = "{CERTIFICATE}"
listen_address = "127.0.0.1:{self.port}"
coinbase_reward_script = "addr({self.pool_address})"
server_id = 1
pool_signature = "test"
shares_per_minute = 12.0
share_batch_size = 1
[template_provider_type.BitcoinCoreIpc]
network = "regtest"
data_dir = "{self.data}"
fee_threshold = 100
min_interval = 1
''')
        self.log = open(self.folder / "pool.log", "a")
        self.pool = subprocess.Popen([POOL, "-c", str(config)], stdout=self.log, stderr=self.log)
        wait_until(lambda: is_open(self.port))

    def stop_pool(self):
        self.pool.terminate()
        self.pool.wait(20)

    def call(self, *args, check=True):
        out = subprocess.run([f"{CORE}/bin/bitcoin-cli", "-regtest", f"-datadir={self.data}",
                              f"-rpcport={self.rpc}", *args], capture_output=True, text=True)
        if out.returncode:
            assert not check, out.stderr
            return None
        try:
            return json.loads(out.stdout)
        except ValueError:
            return out.stdout.strip()

    def rewards(self, start):
        """(address, value, version, transactions) for every block after `start`."""
        for height in range(start + 1, self.call("getblockcount") + 1):
            block = self.call("getblock", self.call("getblockhash", str(height)), "2")
            paid = [o for o in block["tx"][0]["vout"] if o["value"] > 0]
            assert len(paid) == 1
            yield paid[0]["scriptPubKey"]["address"], paid[0]["value"], block["version"], len(block["tx"])

    def close(self):
        self.stop_pool()
        self.call("stop")
        self.node.wait(30)


@pytest.fixture(scope="module")
def stack(tmp_path_factory):
    stack = Stack(tmp_path_factory.mktemp("v2"))
    yield stack
    stack.close()


def start(port, address, seconds, key=KEY):
    return subprocess.Popen([CLI, "mine", "127.0.0.1", str(port), address, str(seconds), "0.1", "gentle", key],
                            stdout=subprocess.PIPE, text=True)


def result(process):
    out, _ = process.communicate(timeout=120)
    print(out)
    last = next(z for z in out.splitlines() if z.startswith("END"))
    return {k: int(re.search(rf"{k}: (\d+)", last)[1]) for k in ("accepted", "rejected", "blocks")}, out


def test_blocks_pay_the_miner(stack):
    for _ in range(30):
        stack.call("sendtoaddress", stack.call("getnewaddress"), "0.01")
    before = stack.call("getblockcount")
    stats, _ = result(start(stack.port, stack.miner_address, 20))
    blocks = list(stack.rewards(before))
    print("version, transactions:", [(hex(b[2]), b[3]) for b in blocks])
    assert stats["accepted"] >= 2 and stats["rejected"] == 0
    assert blocks and all(address == stack.miner_address for address, *_ in blocks)
    assert max(b[3] for b in blocks) > 20


def test_rolled_versions_are_accepted(stack):
    before = stack.call("getblockcount")
    stats, _ = result(start(stack.port, stack.miner_address, 20))
    assert stats["rejected"] == 0
    assert any(version & 0x1FFFE000 for _, _, version, _ in stack.rewards(before))


def test_refuses_a_pool_with_another_key(stack):
    before = stack.call("getblockcount")
    stats, out = result(start(stack.port, stack.miner_address, 5, OTHER_KEY))
    assert "not the pool the key belongs to" in out
    assert stats["accepted"] == 0 and stack.call("getblockcount") == before


def test_continues_after_a_pool_restart(stack):
    process = start(stack.port, stack.miner_address, 30)
    time.sleep(6)
    stack.stop_pool()
    stack.start_pool()
    middle = stack.call("getblockcount")
    stats, out = result(process)
    assert out.count("ready") >= 2
    assert stack.call("getblockcount") > middle and stats["accepted"] >= 1


def test_a_mistyped_address_never_pays_someone_else(stack):
    before = stack.call("getblockcount")
    wrong = stack.miner_address[:-1] + ("q" if stack.miner_address[-1] != "q" else "p")
    _, out = result(start(stack.port, wrong, 10))
    assert "different address" in out
    assert stack.call("getblockcount") == before
