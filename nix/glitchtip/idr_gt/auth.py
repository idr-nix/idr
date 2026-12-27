from re import fullmatch

from allauth.account.models import EmailAddress
from asgiref.sync import sync_to_async
from django.contrib.auth import SESSION_KEY
from django.contrib.auth.backends import ModelBackend
from django.core.exceptions import PermissionDenied
from django.db.models.signals import pre_save
from django.dispatch import receiver
from django.utils.decorators import async_only_middleware
from glitchtip.adapters import CustomDefaultAccountAdapter, CustomSocialAccountAdapter

from .models import Identity


# GlitchTip and allauth have separate APIs for changing the address that
# identifies a declared member. Both write the same EmailAddress model.
@receiver(pre_save, sender=EmailAddress)
def refuse_email_change(**kwargs):
    raise PermissionDenied


class SessionBackend(ModelBackend):
    def authenticate(self, *args, **kwargs):
        return None

    async def aauthenticate(self, *args, **kwargs):
        return None


class Account(CustomDefaultAccountAdapter):
    def can_delete_email(self, email_address):
        return False

    def is_open_for_signup(self, request):
        return False

    async def ais_open_for_signup(self, request):
        return False

    def set_password(self, *args, **kwargs):
        raise PermissionDenied

    async def aset_password(self, *args, **kwargs):
        raise PermissionDenied

    def send_password_reset_mail(self, *args, **kwargs):
        raise PermissionDenied

    async def asend_password_reset_mail(self, *args, **kwargs):
        raise PermissionDenied

    def pre_login(self, request, user, **kwargs):
        login = (kwargs.get("signal_kwargs") or {}).get("sociallogin")
        if not login or login.account.provider != "idr" or not user.is_active:
            raise PermissionDenied
        request.session["idr_identity"] = request.idr_identity

    apre_login = sync_to_async(pre_login)


class Social(CustomSocialAccountAdapter):
    def pre_social_login(self, request, sociallogin):
        account = sociallogin.account
        claims = account.extra_data.get("userinfo", {})
        if (
            account.provider != "idr"
            or claims.get("email_verified") is not True
            or sociallogin.state.get("process") != "login"
            or not sociallogin.user.pk
        ):
            raise PermissionDenied
        try:
            identity = Identity.objects.get(
                user=sociallogin.user, email=claims["email"].lower()
            )
        except (Identity.DoesNotExist, KeyError):
            raise PermissionDenied from None
        request.idr_identity = identity.pk

    apre_social_login = sync_to_async(pre_social_login)


@async_only_middleware
def sessions(get_response):
    async def middleware(request):
        # GlitchTip's own API also updates and deletes addresses in bulk, which
        # sends no signal: refused at the save, it has unset the primary one.
        if request.method not in ("GET", "HEAD", "OPTIONS") and fullmatch(
            "/api/0/users/[^/]+/emails/", request.path_info
        ):
            raise PermissionDenied
        # GlitchTip reads SESSION_KEY directly, bypassing Django's active-user check.
        user = await request.session.aget(SESSION_KEY)
        if (
            user
            and not await Identity.objects.filter(
                pk=await request.session.aget("idr_identity"),
                user_id=user,
                user__is_active=True,
            ).aexists()
        ):
            await request.session.aflush()
        return await get_response(request)

    return middleware
