from django.db import models


class Identity(models.Model):
    user = models.OneToOneField("users.User", on_delete=models.CASCADE)
    email = models.EmailField(unique=True)


class ManagedOrganization(models.Model):
    organization = models.OneToOneField(
        "organizations_ext.Organization", on_delete=models.CASCADE
    )
    slug = models.CharField(max_length=200, unique=True)
    projects = models.JSONField(default=dict)
