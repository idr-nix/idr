"""Delay a UDP reply across gateway promotion, keeping the original sockets."""

import socket
import sys
import time
from pathlib import Path


customer, client = sys.argv[2:4]


def datagram(address, port):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind((address, port))
    sock.settimeout(120)
    return sock


def server():
    with datagram(customer, 8081) as sock:
        Path("/run/held-ipsec-server").touch()
        for _ in range(2):
            packet, sender = sock.recvfrom(128)
            assert (packet, sender) == (b"open", (client, 33001))
            sock.sendto(b"ack", sender)
        # The driver releases the reply only after another gateway is passing
        # traffic. No private packet on this tuple reaches the new gateway first.
        deadline = time.monotonic() + 120
        while not Path("/run/send-held-ipsec-reply").exists():
            if time.monotonic() >= deadline:
                raise TimeoutError("Gateway did not take over")
            time.sleep(0.1)
        sock.sendto(b"existing", sender)
        sock.sendto(b"unrequested", (client, 33002))


def workload():
    with datagram(client, 33001) as connected, datagram(client, 33002) as unused:
        connected.connect((customer, 8081))
        for delay in (0, 3):
            # Keep this bidirectional UDP flow eligible for the kernel's longer
            # stream timeout before simulating the outage.
            time.sleep(delay)
            connected.send(b"open")
            assert connected.recv(128) == b"ack"
        Path("/run/held-ipsec-socket").touch()
        assert connected.recv(128) == b"existing"
        unused.settimeout(2)
        try:
            data, sender = unused.recvfrom(128)
        except TimeoutError:
            Path("/run/held-ipsec-socket-passed").touch()
        else:
            raise RuntimeError(f"Unrequested traffic from {sender}: {data!r}")


if sys.argv[1] == "server":
    server()
else:
    workload()
