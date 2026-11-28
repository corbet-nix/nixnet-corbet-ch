# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/vm/yggdrasil-ckr-diag.nix -- shared helpers of the CKR VM tests (not a test).
#
# `testPrelude ifn` is Python for the test driver: `peers_up` (the admin API of the daemon on its unix socket: a JSON request,
# the answer lists every peer with `up` and its key), `diag` (everything worth reading after a failure), and `capture`.
{
  testPrelude = ifn: ''
    import json, re

    SOCK = "/run/yggdrasil-ng/admin.sock"

    def admin(m, request):
        body = json.dumps({"request": request, "arguments": {}, "keepalive": False})
        return m.execute("echo '%s' | socat -T3 - UNIX-CONNECT:%s" % (body, SOCK))[1]

    def peers_up(m):
        # keys of the peers whose link is up, [] if the answer is not readable yet
        try:
            return [p["key"] for p in json.loads(admin(m, "getpeers"))["response"]["peers"] if p["up"]]
        except Exception:
            try:
                return [p["key"] for p in json.loads(admin(m, "getpeers"))["peers"] if p["up"]]
            except Exception:
                return []

    def nft_packets(m, chain, match):
        # packets of the first rule in an nft chain whose text contains `match`
        out = m.succeed("nft list chain ip ckr %s" % chain)
        for line in out.splitlines():
            if match in line:
                found = re.search(r"counter packets (\d+)", line)
                if found is None:
                    raise Exception("the rule with %r in chain %s has no counter:\n%s" % (match, chain, out))
                return int(found.group(1))
        raise Exception("no rule with %r in chain %s:\n%s" % (match, chain, out))

    def wait_peers(m, keys, timeout=90):
        # the mesh link is up when the admin API lists every key as an up peer; a failure here is a peering problem, not a routing one
        for _ in range(timeout // 2):
            if all(k in peers_up(m) for k in keys):
                return
            m.sleep(2)
        diag(m)
        raise Exception("%s: peers %s not up after %d s" % (m.name, keys, timeout))

    def diag(*ms):
        for m in ms:
            print("=== diagnostics of %s ===" % m.name)
            for c in ["ip addr", "ip route | head -40", "ip -s link show ${ifn}", "nft list ruleset", "sysctl net.ipv4.ip_forward net.ipv4.conf.all.rp_filter",
                      "journalctl -u yggdrasil-ng --no-pager | tail -30"]:
                print("$ " + c)
                print(m.execute(c)[1])
            for r in ("getself", "getpeers", "getsessions", "gettun"):
                print("admin %s: %s" % (r, admin(m, r)))

    def capture(gw, src, dst, lan_if="eth2"):
        # 5 s of tcpdump on the gateway's tunnel and LAN leg while `src` pings `dst`
        gw.execute("(timeout 6 tcpdump -ni ${ifn} > /tmp/cap_tun 2>&1 &); (timeout 6 tcpdump -ni %s > /tmp/cap_lan 2>&1 &)" % lan_if)
        gw.sleep(1)
        src.execute("ping -c3 -W1 %s" % dst)
        gw.sleep(4)
        print("gateway ${ifn}:\n" + gw.execute("cat /tmp/cap_tun")[1])
        print("gateway %s:\n" % lan_if + gw.execute("cat /tmp/cap_lan")[1])
  '';
}
