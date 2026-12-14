import re
import urllib.parse

host = "app.example.test"


def redirect():
    url = re.search(r"(?im)^location: (.*)$", raw_headers)
    assert url, raw_headers
    return urllib.parse.urlsplit(url.group(1))._replace(scheme="", netloc="").geturl()


def oidc_login(user):
    assert login(user, user, user + "-password")[0] == 200
    assert https(host, "/_allauth/browser/v1/auth/session", user)[0] == 401
    csrf = beta.succeed(f"grep csrftoken /tmp/{user} | cut -f7").strip()
    form = f"-H 'Origin: https://{host}' -d 'provider=idr&process=login&callback_url=/login/finalize&csrfmiddlewaretoken={csrf}'"
    assert https(host, "/_allauth/browser/v1/auth/provider/redirect", user, form)[
        0
    ] in (302, 303)
    assert "code_challenge_method=S256" in redirect()
    assert https("auth.example.test", redirect(), user)[0] in (302, 303)
    assert "code=" in redirect()
    https(host, redirect(), user)
    return https(host, "/api/0/users/me/", user)
