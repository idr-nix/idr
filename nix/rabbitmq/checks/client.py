"""An application of the RabbitMQ checks, run in its workload's namespaces.

It reads its AMQP URL from a file, as the README's application does, and
trusts the workload's certificate bundle for AMQPS.
"""

import os
import ssl
import sys
import time

import pika


def connect(url_file):
    with open(url_file) as f:
        url = f.read().strip()
    parameters = pika.URLParameters(url)
    if url.startswith("amqps://"):
        context = ssl.create_default_context(cafile="/etc/ssl/certs/ca-certificates.crt")
        parameters.ssl_options = pika.SSLOptions(context, parameters.host)
    parameters.connection_attempts = 1
    parameters.socket_timeout = 5
    parameters.blocked_connection_timeout = 30
    return pika.BlockingConnection(parameters)


def publish(url_file, queue, *bodies):
    """Publish persistent messages, each confirmed."""
    connection = connect(url_file)
    channel = connection.channel()
    channel.confirm_delivery()
    for body in bodies:
        channel.basic_publish(
            "", queue, body.encode(), pika.BasicProperties(delivery_mode=2), mandatory=True
        )
    connection.close()


def consume(url_file, queue, *bodies):
    """Take the given messages from the queue, in order."""
    connection = connect(url_file)
    channel = connection.channel()
    got = []
    for _ in bodies:
        method, _, body = channel.basic_get(queue)
        if method is None:
            break
        got.append(body.decode())
        channel.basic_ack(method.delivery_tag)
    connection.close()
    if got != list(bodies):
        sys.exit(f"expected {list(bodies)}, got {got}")


def publish_loop(url_file, queue, stop, log):
    """Publish numbered messages until the stop file exists, reconnecting
    whenever the broker goes; log each number that the broker confirmed."""
    number = 0
    while not os.path.exists(stop):
        try:
            connection = connect(url_file)
            channel = connection.channel()
            channel.confirm_delivery()
            while not os.path.exists(stop):
                number += 1
                channel.basic_publish(
                    "",
                    queue,
                    str(number).encode(),
                    pika.BasicProperties(delivery_mode=2),
                    mandatory=True,
                )
                with open(log, "a") as f:
                    f.write(f"{number}\n")
                time.sleep(0.05)
            connection.close()
        except Exception as error:
            print(f"publisher: {error!r}", flush=True)
            time.sleep(0.5)


def drain(url_file, queue, log):
    """Take every message from the queue; each confirmed number must be
    among them."""
    with open(log) as f:
        confirmed = set(f.read().split())
    connection = connect(url_file)
    channel = connection.channel()
    seen = set()
    # The queue is empty once nothing arrives for a while.
    for method, _, body in channel.consume(queue, auto_ack=True, inactivity_timeout=5):
        if method is None:
            break
        seen.add(body.decode())
    channel.cancel()
    connection.close()
    missing = confirmed - seen
    if not confirmed or missing:
        sys.exit(f"{len(confirmed)} confirmed, missing {sorted(missing, key=int)[:20]}")
    print(f"{len(confirmed)} confirmed messages kept")


commands = {
    "publish": publish,
    "consume": consume,
    "publish-loop": publish_loop,
    "drain": drain,
}

commands[sys.argv[1]](*sys.argv[2:])
