"""UDP traffic between the namespaces of the datagram check."""

import socket
import struct
import sys
import time

PORT = 5000


def virtual(family, last):
    return f"10.250.0.{last}" if family == socket.AF_INET else f"fd50::{last}"


def client(family, peer, port=PORT):
    s = socket.socket(family, socket.SOCK_DGRAM)
    s.settimeout(3)
    s.connect((virtual(family, peer), port))
    return s


def echo():
    s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    s.bind(("::", PORT))
    while True:
        s.sendto(*s.recvfrom(65535))


def sizes(peer):
    """Every length up to the link's MTU returns intact in both families."""
    for family, headers in [(socket.AF_INET, 28), (socket.AF_INET6, 48)]:
        s = client(family, peer)
        for size in range(1400 - headers + 1):
            data = bytes((size + 7 * i) % 256 for i in range(size))
            s.send(data)
            assert s.recv(65535) == data, (family, size)


def checksum(data):
    data += b"\0" * (len(data) % 2)
    total = sum(struct.unpack(f"!{len(data) // 2}H", data))
    while total > 0xFFFF:
        total = (total & 0xFFFF) + (total >> 16)
    return 0xFFFF - total


def crafted(own, peer):
    """Send packets that only a raw socket can. Only the last one is valid."""
    listener = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    listener.bind((virtual(socket.AF_INET, own), 5555))
    listener.settimeout(1)
    raw = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW)
    source, destination = (socket.inet_aton(virtual(socket.AF_INET, n)) for n in (own, peer))

    def send(data, flags=0, udp_checksum=None, udp_length=None, options=b""):
        size = 8 + len(data)
        udp = struct.pack("!HHHH", 5555, PORT, udp_length or size, 0) + data
        pseudo = source + destination + struct.pack("!HH", 17, udp_length or size)
        if udp_checksum is None:
            udp_checksum = checksum(pseudo + udp)
        udp = udp[:6] + struct.pack("!H", udp_checksum) + udp[8:]
        words = 5 + len(options) // 4
        # The kernel fills in the length and the header checksum.
        header = struct.pack("!BBHHHBBH", 0x40 | words, 0, 0, 7, flags, 64, 17, 0)
        raw.sendto(header + source + destination + options + udp, (virtual(socket.AF_INET, peer), 0))

    send(b"bad checksum", udp_checksum=1)
    send(b"first fragment", flags=0x2000)
    send(b"last fragment", flags=0x0001)
    send(b"too long", udp_length=200)
    send(b"too short", udp_length=9)
    send(b"options", options=b"\1\1\1\0")
    send(b"no checksum", udp_checksum=0)
    assert listener.recv(100) == b"no checksum"
    try:
        raise AssertionError(listener.recv(100))
    except TimeoutError:
        pass


def flood(peer, port, megabits, seconds):
    s = client(socket.AF_INET, peer, port)
    s.setblocking(False)
    data = bytes(1300)
    interval = 10 * len(data) * 8 / (megabits * 1e6)
    due = time.monotonic()
    end = due + seconds
    while time.monotonic() < end:
        for _ in range(10):
            try:
                s.send(data)
            except (BlockingIOError, ConnectionRefusedError):
                pass
        due += interval
        time.sleep(max(0, due - time.monotonic()))


def quiet(peer, seconds):
    """Print the largest round trip in seconds. Every request must return."""
    s = client(socket.AF_INET, peer)
    worst = 0
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        start = time.monotonic()
        s.send(struct.pack("!d", start))
        assert s.recv(100) == struct.pack("!d", start)
        worst = max(worst, time.monotonic() - start)
        time.sleep(0.02)
    print(worst)


command, *arguments = sys.argv[1:]
globals()[command](*map(int, arguments))
