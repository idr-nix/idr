import json
import os
from pathlib import Path


def credential(name):
    return (Path(os.environ["CREDENTIALS_DIRECTORY"]) / name).read_text().rstrip("\r\n")


# Some settings (including SMTP credentials) are guarded by os.getenv
# before GlitchTip asks FileAwareEnv for them.
for key, name in json.loads(os.getenv("IDR_SECRET_ENV", "{}")).items():
    os.environ[key] = credential(name)

from glitchtip.settings import *  # noqa: E402,F403

# Django takes a management command from the first app that has it.
INSTALLED_APPS = ["idr_gt", *INSTALLED_APPS]
SECRET_KEY_FALLBACKS = [
    credential(name) for name in json.loads(os.getenv("IDR_FALLBACKS", "[]"))
]
if os.getenv("IDR_OIDC") == "true":
    ENABLE_USER_REGISTRATION = ENABLE_SOCIAL_APPS_USER_REGISTRATION = False
    MFA_PASSKEY_LOGIN_ENABLED = False
    ACCOUNT_ADAPTER = "idr_gt.auth.Account"
    SOCIALACCOUNT_ADAPTER = "idr_gt.auth.Social"
    AUTHENTICATION_BACKENDS = ["idr_gt.auth.SessionBackend"]
    MIDDLEWARE = [*MIDDLEWARE, "idr_gt.auth.sessions"]
