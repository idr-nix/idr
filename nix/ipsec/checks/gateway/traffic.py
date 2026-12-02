"""Echo traffic from a specified private address and report the sender to the test."""

import argparse
import errno
import ipaddress
import selectors
import socket


def family(address):
    return socket.AF_INET6 if ipaddress.ip_address(address).version == 6 else socket.AF_INET


def reply(sender, payload):
    return sender.encode() + b"\n" + payload


def handle_tcp(listener):
    connection, (sender, *_) = listener.accept()
    with connection, connection.makefile("rb") as stream:
        connection.settimeout(5)
        connection.sendall(reply(sender, stream.read()))


def serve(addresses, ports):
    with selectors.DefaultSelector() as selector:
        for address in addresses:
            for port in ports:
                for kind in [socket.SOCK_STREAM, socket.SOCK_DGRAM]:
                    listener = socket.socket(family(address), kind)
                    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                    listener.bind((address, port))
                    if kind == socket.SOCK_STREAM:
                        listener.listen()
                    selector.register(listener, selectors.EVENT_READ)
        while True:
            for event, _ in selector.select():
                listener = event.fileobj
                if listener.type == socket.SOCK_DGRAM:
                    payload, sender = listener.recvfrom(65535)
                    print(sender[0], flush=True)
                    listener.sendto(reply(sender[0], payload), sender)
                else:
                    handle_tcp(listener)


def exchange(args):
    kind = socket.SOCK_STREAM if args.protocol == "tcp" else socket.SOCK_DGRAM
    payload = b"x" * args.size
    with socket.socket(family(args.destination), kind) as connection:
        connection.settimeout(3)
        if args.pmtu:
            # Linux IPV6_MTU_DISCOVER=23, IPV6_PMTUDISC_DO=2 (ipv6(7)).
            # A connected UDP socket receives the ICMPv6 Packet Too Big.
            connection.setsockopt(socket.IPPROTO_IPV6, 23, 2)
            connection.setsockopt(socket.IPPROTO_IPV6, 25, 1)  # IPV6_RECVERR
        if args.source:
            connection.bind((args.source, args.source_port))
        connection.connect((args.destination, args.port))
        try:
            connection.sendall(payload)
            if kind == socket.SOCK_STREAM:
                connection.shutdown(socket.SHUT_WR)
                with connection.makefile("rb") as stream:
                    received = stream.read()
            else:
                received = connection.recv(65535)
        except OSError as error:
            if args.pmtu and error.errno == errno.EMSGSIZE:
                print(connection.getsockopt(socket.IPPROTO_IPV6, 24))  # IPV6_MTU
                return
            raise
        if args.pmtu:
            raise ValueError("the oversized datagram reached the server")
    sender, received_payload = received.split(b"\n", 1)
    if received_payload != payload:
        raise ValueError("reply did not contain the entire request")
    print(str(ipaddress.ip_address(sender.decode())))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    modes = parser.add_subparsers(dest="command", required=True)
    listener = modes.add_parser("listen")
    listener.add_argument("--addresses", nargs="+", required=True)
    listener.add_argument("--ports", type=int, nargs="+", required=True)
    client = modes.add_parser("exchange")
    client.add_argument("protocol", choices=["udp", "tcp"])
    client.add_argument("destination")
    client.add_argument("port", type=int)
    client.add_argument("--source")
    client.add_argument("--source-port", type=int, default=0)
    client.add_argument("--size", type=int, default=48)
    client.add_argument("--pmtu", action="store_true")
    args = parser.parse_args()
    if args.command == "listen":
        serve(args.addresses, args.ports)
    else:
        exchange(args)
