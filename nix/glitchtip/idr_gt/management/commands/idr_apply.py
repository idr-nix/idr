import json
import logging
import os
import subprocess
import time
import traceback
from http.client import HTTPConnection
from pathlib import Path
from uuid import UUID

from allauth.socialaccount.models import SocialApp
from django.core.cache import cache
from django.core.management.base import BaseCommand, CommandError
from django.db import connection, transaction
from apps.alerts.api import _prepare_recipient_data
from apps.alerts.models import AlertRecipient, ProjectAlert
from apps.alerts.schema import ProjectAlertIn
from apps.environments.models import Environment
from apps.event_ingest.constants import EVENT_BLOCK_CACHE_KEY
from apps.observability.utils import clear_metrics_cache
from apps.organizations_ext.constants import OrganizationUserRole as Role
from apps.organizations_ext.models import (
    Organization,
    OrganizationOwner,
    OrganizationUser,
)
from apps.projects.models import RESERVED_PROJECT_SLUGS, Project, ProjectKey
from apps.teams.models import Team
from apps.uptime.constants import MonitorType
from apps.uptime.models import Monitor
from apps.uptime.schema import MonitorIn
from apps.users.models import User
from idr_gt.models import Identity, ManagedOrganization
from idr_gt.settings import credential

logger = logging.getLogger(__name__)


def ensure(model, lookup, **fields):
    obj, new = model.objects.get_or_create(**lookup, defaults=fields)
    # AutoSlugField replaces the declared slug with one derived from the
    # display name on insert. It keeps an explicit slug on update.
    update(obj, lookup | fields if new else fields)
    return obj


def update(obj, fields):
    changed = [k for k, v in fields.items() if getattr(obj, k) != v]
    if changed:
        for k in changed:
            setattr(obj, k, fields[k])
        # Monitor.save generates the endpoint when switching to Heartbeat.
        if (
            isinstance(obj, Monitor)
            and obj.monitor_type == MonitorType.HEARTBEAT
            and not obj.endpoint_id
        ):
            changed.append("endpoint_id")
        obj.save(update_fields=changed)


def named(model, parent, fields):
    name = fields.pop("name")
    # GlitchTip allows duplicate display names. Keep the original row and
    # its history when a second rule or monitor is added through the UI.
    matches = model.objects.filter(**parent, name=name).order_by("pk")
    found = list(matches[:2])
    if not found:
        return model.objects.create(**parent, name=name, **fields)
    if len(found) > 1:
        matches.exclude(pk=found[0].pk).delete()
    update(found[0], fields)
    return found[0]


def alerts(project, entries):
    rows = ProjectAlert.objects.filter(project=project)
    rows.exclude(name__in=entries).delete()
    for name, entry in entries.items():
        data = ProjectAlertIn.model_validate(dict(entry, name=name)).model_dump(
            mode="json"
        )
        recipients = data.pop("alert_recipients") or []
        alert = named(ProjectAlert, dict(project=project), data)
        keep = []
        for recipient in recipients:
            fields = _prepare_recipient_data(recipient)
            key = dict(
                alert=alert,
                recipient_type=fields.pop("recipient_type"),
                url=fields.pop("url", "") or "",
            )
            fields.setdefault("config", {})
            keep.append(ensure(AlertRecipient, key, **fields).pk)
        alert.alertrecipient_set.exclude(pk__in=keep).delete()


def monitor_fields(name, entry):
    data = (
        dict(expectedBody="", expectedStatus=200, timeout=None, interval=60, url="")
        | entry
    )
    data.pop("environment", None)
    data.pop("project", None)
    return MonitorIn.model_validate(dict(data, name=name)).model_dump(mode="json")


def monitors(org, entries, projects):
    Monitor.objects.filter(organization=org).exclude(name__in=entries).delete()
    for name, entry in entries.items():
        environment = entry.get("environment")
        project = projects[entry["project"]] if entry.get("project") else None
        fields = monitor_fields(name, entry)
        fields["project"] = project
        fields["environment_id"] = None
        if environment:
            env = ensure(Environment, dict(organization=org, name=environment))
            if project:
                env.projects.add(project)
            fields["environment_id"] = env.pk
        if fields["monitor_type"] != MonitorType.HEARTBEAT:
            fields["endpoint_id"] = None
        named(Monitor, dict(organization=org), fields)


def projects_for(org, entries, teams, previous):
    projects = {}
    for slug, item in entries.items():
        # Explicit primary keys bypass Project.save's automatic random key.
        number = item["id"]
        lookup = dict(pk=number, organization=org, is_deleted=False)
        fields = dict(name=item["name"], platform=item.get("platform"))
        # Only repair a renamed project once its ID and slug have been
        # adopted together. Never take over an unrelated project by ID.
        if previous.get(slug) == number:
            fields["slug"] = slug
        else:
            lookup["slug"] = slug
        project = ensure(Project, lookup, **fields)
        if project.slug != slug:
            raise CommandError("GlitchTip changed the requested project slug")
        projects[slug] = project
        project.teams.set([teams[t] for t in item["teams"]])
        keys = {UUID(k["publicKey"]): name for name, k in item["keys"].items()}
        # The envelope ingestion function checks existence, not is_active.
        ProjectKey.objects.filter(project=project).exclude(public_key__in=keys).delete()
        for key, name in keys.items():
            row, added = ProjectKey.objects.get_or_create(
                project=project, public_key=key, defaults={"name": name}
            )
            if added:
                # Clients can start sending before the new key is committed.
                rejected = [
                    f"{EVENT_BLOCK_CACHE_KEY}{prefix}:{key}"
                    for prefix in (number, "otlp")
                ]
                transaction.on_commit(lambda keys=rejected: cache.delete_many(keys))
            else:
                update(row, dict(name=name, is_active=True))
        alerts(project, item["alerts"])
    ProjectKey.objects.filter(project__organization=org).exclude(
        project__in=projects.values()
    ).delete()
    ProjectAlert.objects.filter(project__organization=org).exclude(
        project__in=projects.values()
    ).delete()
    return projects


def member(org, email, role, oidc):
    user, new = User.objects.get_or_create(email=email)
    if new or (oidc and user.has_usable_password()):
        user.set_unusable_password()
        user.save(update_fields=["password"])
    if oidc:
        ensure(Identity, dict(user=user), email=email.lower())
        if not user.is_active:
            user.is_active = True
            user.save(update_fields=["is_active"])
    return ensure(
        OrganizationUser, dict(organization=org, user=user), role=Role.from_string(role)
    )


def organization(org, entry, oidc, previous):
    members = {
        mail: member(org, mail, role, oidc) for mail, role in entry["members"].items()
    }
    if not members:
        # PostgreSQL refuses to remove the final member of a live organization.
        disabled, _ = User.objects.get_or_create(
            email="retired@idr.invalid", defaults={"is_active": False}
        )
        if disabled.is_active:
            raise CommandError("Reserved retirement identity already active")
        members["retired"] = ensure(
            OrganizationUser, dict(organization=org, user=disabled), role=Role.OWNER
        )
    owner = next(m for m in members.values() if m.role == Role.OWNER)
    ensure(OrganizationOwner, dict(organization=org), organization_user=owner)
    org.organization_users.exclude(pk__in=[m.pk for m in members.values()]).delete()
    teams = {}
    for slug, team in entry["teams"].items():
        obj = ensure(Team, dict(organization=org, slug=slug))
        obj.members.set([members[m] for m in team["members"]])
        teams[slug] = obj
    for team in org.teams.exclude(slug__in=teams):
        team.members.clear()
    for project in org.projects.exclude(
        pk__in=[p["id"] for p in entry["projects"].values()]
    ):
        project.teams.clear()
    projects = projects_for(org, entry["projects"], teams, previous)
    monitors(org, entry["monitors"], projects)
    if oidc:
        SocialApp.objects.filter(organizationsocialapp__organization=org).delete()


def apply(data):
    oidc = data.get("oidc")
    if oidc:
        ensure(
            SocialApp,
            dict(provider="openid_connect", provider_id="idr"),
            name="OpenID Connect",
            client_id=oidc["clientId"],
            secret=oidc["clientSecret"],
            settings=dict(
                server_url=oidc["issuer"].rstrip("/"),
                oauth_pkce_enabled=True,
                token_auth_method="client_secret_basic",
                email_authentication=True,
            ),
        )
    else:
        SocialApp.objects.filter(provider_id="idr", provider="openid_connect").delete()
    entries = data["organizations"]
    users = []
    for slug, entry in entries.items():
        managed = ManagedOrganization.objects.filter(slug=slug).first()
        fields = dict(name=entry["name"], open_membership=False)
        if managed:
            org = Organization.objects.get(pk=managed.organization_id, is_deleted=False)
            update(org, dict(fields, slug=slug))
        else:
            org = ensure(Organization, dict(slug=slug, is_deleted=False), **fields)
        if org.slug != slug:
            raise CommandError("GlitchTip changed the requested organization slug")
        organization(org, entry, oidc, managed.projects if managed else {})
        ensure(
            ManagedOrganization,
            dict(slug=slug, organization=org),
            projects={name: item["id"] for name, item in entry["projects"].items()},
        )
        users.extend(mail.lower() for mail in entry["members"])
    for old in ManagedOrganization.objects.exclude(slug__in=entries):
        organization(
            old.organization,
            dict(members={}, teams={}, projects={}, monitors={}),
            oidc,
            old.projects,
        )
        old.delete()
    if oidc:
        removed = Identity.objects.exclude(email__in=users)
        User.objects.filter(pk__in=removed.values("user_id")).update(is_active=False)
        removed.delete()


def holds_lease():
    try:
        lease = json.loads(Path("/run/idr-mesh/leases/glitchtip.json").read_text())
    except FileNotFoundError:
        return False
    return lease["version"] == 1 and lease["held"] and lease["until"] > time.time()


def serving():
    local = HTTPConnection("::1", int(os.environ["GRANIAN_PORT"]), timeout=2)
    try:
        local.request("GET", "/api/settings/")
        return local.getresponse().status == 200
    except OSError:
        return False
    finally:
        local.close()


def current(check):
    return subprocess.run(check, stdout=subprocess.DEVNULL, check=False).returncode == 0


def validate(data):
    from django.core.validators import validate_slug
    from apps.users.schema import EmailAddressIn

    for slug, org in data["organizations"].items():
        validate_slug(slug)
        if Organization().slugify_function(slug) != slug:
            raise CommandError(f"Invalid organization slug: {slug}")
        for email in org["members"]:
            # GlitchTip serializes profiles through the stricter API email type.
            EmailAddressIn.model_validate({"email": email})
        for team in org["teams"]:
            validate_slug(team)
        for key, project in org["projects"].items():
            validate_slug(key)
            if (
                len(key) > Project._meta.get_field("slug").max_length
                or key in RESERVED_PROJECT_SLUGS
            ):
                raise CommandError(f"Invalid project slug: {key}")
            for name, alert in project["alerts"].items():
                if "__credential" not in json.dumps(alert):
                    ProjectAlertIn.model_validate(dict(alert, name=name))
        for name, entry in org["monitors"].items():
            if "__credential" not in json.dumps(entry):
                monitor_fields(name, entry)


def resolve(obj):
    if set(obj) == {"__credential"}:
        return credential(obj["__credential"])
    return obj


class Command(BaseCommand):
    requires_system_checks = ()

    def add_arguments(self, parser):
        parser.add_argument("declaration")
        parser.add_argument("--validate", action="store_true")
        parser.add_argument("guard", nargs="*")

    def handle(self, *args, **options):
        source = Path(options["declaration"]).read_text()
        if options["validate"]:
            validate(json.loads(source))
            return
        data = json.loads(source, object_hook=resolve)
        if data["version"] != 1:
            raise CommandError("Unknown declaration version")
        guard = options["guard"]
        standalone = not guard

        def authorized():
            return standalone or (current(guard) and holds_lease())

        metrics = Path(os.environ["RUNTIME_DIRECTORY"]) / "provision.prom"
        # The main unit is active while another replica still initializes the
        # database. Accounts created before that ends would conflict with the
        # initial user.
        while not serving():
            time.sleep(3)
        while True:
            success = True
            active = standalone or current(guard)
            leader = active and (standalone or holds_lease())
            if leader:
                try:
                    with transaction.atomic(), connection.cursor() as cursor:
                        cursor.execute("SELECT pg_advisory_xact_lock(7701556)")
                        if authorized():
                            apply(data)
                            # Keep projects created in the UI above explicitly assigned IDs.
                            cursor.execute("""SELECT setval(pg_get_serial_sequence('projects_project','id'), max(id))
                                FROM projects_project HAVING max(id) > COALESCE(pg_sequence_last_value(
                                pg_get_serial_sequence('projects_project','id')::regclass),0)""")
                            if not authorized():
                                raise CommandError("Lost provisioning lease")
                    clear_metrics_cache()
                except Exception as error:
                    # Validation errors and database diagnostics can include webhook URLs.
                    success = False
                    frames = [
                        f"{frame.name}:{frame.lineno}"
                        for frame in traceback.extract_tb(error.__traceback__)
                        if frame.filename == __file__
                    ]
                    logger.error(
                        "GlitchTip provisioning failed (%s) in %s",
                        type(error).__name__,
                        " -> ".join(frames),
                    )
            pending = metrics.with_suffix(".tmp")
            pending.write_text(
                f"idr_glitchtip_provision_current {int(active)}\n"
                f"idr_glitchtip_provision_success {int(success)}\n"
            )
            pending.replace(metrics)
            time.sleep(30 if leader and success else 3)
