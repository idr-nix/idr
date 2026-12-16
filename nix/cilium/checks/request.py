# Sends one request to a broker and prints its answer. The caller chooses
# the socket, the request's text and what descriptors go with it.
import array
import os
import socket
import sys

path, message, files = sys.argv[1], sys.argv[2], sys.argv[3:]
fds = [os.open(f, os.O_RDONLY) for f in files]
sock = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
sock.settimeout(150)
sock.connect(path)
sock.sendmsg([message.encode()], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", fds))] if fds else [])
print(sock.recv(65536).decode())
