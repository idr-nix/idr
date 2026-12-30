## MTA-STS

For a domain that [receives mail](../kumomta/README.md#receiving-mail),
publish an [MTA-STS policy](https://www.rfc-editor.org/rfc/rfc8461.html)
to tell supporting senders which MX hosts may receive its mail and
whether to require verified STARTTLS.

### Publish a policy

Point `mta-sts.example.com` at the [Envoy ingress](../envoy/README.md#gateways)
and serve it on port 443 with a [trusted certificate](../idr/certs/README.md).
Use the recipient domain as the policy name, even if its MX hosts are
in another domain.

```nix
# In the mail role on mail-1, alongside KumoMTA
system.services.mail = {
  imports = [top.inputs.idr.modules.service.mta-sts];
  idr.mta-sts."example.com" = {
    mx = ["mx1.example.net" "mx2.example.net"];
    mode = "testing";
    maxAge = 86400;
    ttl = 300;
  };
};

# In the ingress role, on the existing HTTPS route table
system.services.ingress.idr.envoy.resources.routes = let
  mail = top.self.nixosConfigurations.mail-1.config.system.services.mail;
in [{
  name = "https";
  virtual_hosts = [mail.idr.mta-sts."example.com".virtualHost];
}];
```

List all MX targets, including backups. Use DNS names without trailing
dots and Punycode for internationalized names. A pattern such as
`*.example.net` matches exactly one label before `example.net`.
The policy leaves the domain's MX records unchanged.

Check that every ingress answers with HTTP 200 and `text/plain` without
a redirect. For a policy larger than 4096 bytes, raise
[`max_direct_response_body_size_bytes`](https://www.envoyproxy.io/docs/envoy/latest/api-v3/config/route/v3/route.proto#envoy-v3-api-field-config-route-v3-routeconfiguration-max-direct-response-body-size-bytes)
on the route table.

```sh
curl --fail --include https://mta-sts.example.com/.well-known/mta-sts.txt
```

Then publish the policy identifier. The DNS role must own the entire
`_mta-sts.example.com.` TXT set. Use
[authoritative record sets](../pdns/README.md#record-ownership) so each
new identifier replaces the previous one.

```nix
# In the DNS role
system.services.dns.idr.pdns.provision.zones."example.com.".rrsets = let
  mail = top.self.nixosConfigurations.mail-1.config.system.services.mail;
in mail.idr.mta-sts."example.com".rrsets;
```

Check `dig +short TXT _mta-sts.example.com` for a single `v=STSv1`
record. In `testing` mode, validation failures do not block delivery.
Before switching to `enforce`, verify STARTTLS on every MX host with
a publicly trusted certificate valid for that hostname.

### Change or retire a policy

IDR derives the TXT identifier from the policy body. To publish an
update, omit the DNS role's policy declaration while deploying the new
body. PowerDNS keeps the old TXT record. Once every ingress serves the
new body, restore the declaration and deploy. This lets a sender that
sees a new identifier fetch the matching policy.

Senders can keep each older policy for its full `maxAge` in seconds
after it was last served. Also allow for the old TXT record's `ttl`
after all authoritative servers have changed.

- Before adding an MX host, publish a policy allowing both old and new
  hosts and wait for all older policies to expire. Then add the MX record.
- Before removing a host from the policy, remove its MX record and
  keep the host serving until the MX record's TTL has passed.
- To withdraw MTA-STS, publish `mode = "none";` with a short `maxAge`.
  Once every earlier policy has expired, replace the DNS declaration
  with `rrsets."_mta-sts.example.com.".TXT.mode = "retire";`. After
  verifying deletion and waiting out the TXT TTL, remove that declaration,
  the virtual host and the policy.
