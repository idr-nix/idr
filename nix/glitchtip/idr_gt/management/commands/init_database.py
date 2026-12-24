import os
import subprocess

from glitchtip.management.commands import init_database


class Command(init_database.Command):
    # PostgreSQL refuses this lock only while another process initializes the
    # same database. A database that cannot answer raises an error instead.
    def _try_lock(self, connection):
        acquired = super()._try_lock(connection)
        if not acquired and "NOTIFY_SOCKET" in os.environ:
            subprocess.run(["systemd-notify", "--ready"], check=True)
            del os.environ["NOTIFY_SOCKET"]
        return acquired
