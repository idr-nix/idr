from django.db import migrations, models


class Migration(migrations.Migration):
    dependencies = [("idr_gt", "0001_initial")]
    operations = [
        migrations.AddField(
            model_name="managedorganization",
            name="projects",
            field=models.JSONField(default=dict),
        ),
    ]
