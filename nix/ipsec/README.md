## IPsec gateways

An IPsec gateway connects mesh workloads to one customer site over IKEv2.
Workloads send private traffic to the IPsec gateway over WireGuard.

### Configure the IPsec gateway

Configure the mesh and enable nftables on the participating machines.
[Mesh setup](../mesh/README.md)

This IPsec gateway connects a SIP gateway at `100.64.10.1` to a customer trunk at
`192.168.40.10`. On the customer gateway, use `192.168.40.0/24` as the
local selector and `100.64.10.0/24` as the remote selector. Give each
attached workload its own address and mesh peer entry. Both machines must
be able to read the WireGuard PSK source. Keep it separate from the IKE
credential shared with the customer.
[Runtime secrets](../secrets/README.md#secrets-in-module-options)

The roles declare their services' mesh IDs in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/vpn/flake-module.nix
idr.meta.roles.vpn.customerVpnId = "111111111111";

# nix/role/sip/flake-module.nix
idr.meta.roles.sip.privateSipId = "222222222222";
```

```nix
# In the vpn role on vpn-1
networking.nftables.enable = true;
system.services."customer-vpn-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.ipsec];
  idr.mesh = {
    id = meta.customerVpnId;
    peers.${top.self.idr.meta.roles.sip.privateSipId}.psk = {
      sopsFile = ./sip-mesh.enc.json;
      key = "psk";
      generate.wireguard.psk = true;
    };
  };
  idr.ipsec = {
    localAddress = "203.0.113.1";
    remoteAddresses = ["198.51.100.9"];
    localId = "@our-gateway";
    remoteId = "@customer-gateway";
    authentication.psk = {sopsFile = ./customer-ike.enc.json; key = "psk";};
    localSubnets = ["100.64.10.0/24"];
    remoteSubnets = ["192.168.40.0/24"];
    swanctl.connection.reauth_time = "8h";
    attachments.${top.self.idr.meta.roles.sip.privateSipId} = {
      addresses = ["100.64.10.1"];
      inbound = [
        {proto = "udp"; port = 5060;}
        {proto = "udp"; port = {from = 20000; to = 29999;};}
      ];
      outbound = [{proto = "udp"; port = 5060;}];
      outboundLocal = [{proto = "udp"; port = {from = 20000; to = 29999;};}];
    };
  };
};
```

| Attachment rule | Allows a new flow |
|---|---|
| `inbound` | From the customer to a workload destination port |
| `outbound` | From the workload to a customer destination port |
| `outboundLocal` | From a workload source port to a customer port, such as a negotiated media port |

Each list starts empty. Replies to allowed flows pass, including after IPsec gateway
takeover. Set the attachment's `remoteSubnets` to restrict customer destinations.
Set `filterPorts = false` on an attachment to carry every IP protocol
between its addresses and the customer's networks, such as ICMP.

### Connect the customer site

Allow UDP 500 and 4500 between the IKE endpoints, plus IP protocol 50 for
native ESP. Set `forceEncapsulation = true` if the peer requires ESP over
UDP. Coordinate changes of `authentication.psk` with the customer. If IDR
generates it, set `rotate = null`. The IPsec gateway initiates by default
and retries if the customer rejects the connection. Set `initiate = false`
for a responder.

For certificate authentication, replace `authentication.psk` with
`authentication.certificate` (leaf-first PEM chain), `authentication.privateKey`
(matching unencrypted PEM key) and `authentication.ca` (trusted customer CA).
Write a certificate subject in `localId` or `remoteId` with strongSwan's
attribute names, as `pki --print --in <certificate>` prints it: `G` and `T`
where OpenSSL prints `GN` and `title`.
Each IKE credential accepts a runtime secret reference or source. Reloading
credentials keeps the tunnel up. A fresh connection uses the replacement.
Scheduled reauthentication can reuse the existing association's settings.
For an immediate switch, end the IKE association after both sides have the
new credentials. Traffic pauses while the tunnel reconnects.

To change authorities, first let both sides trust the old and new authorities
(`authentication.ca` takes a PEM bundle). Once both are ready, replace the
certificates and keys. Remove the old authority once a fresh connection
using the new certificates carries traffic.

Set `ikeProposals`, `espProposals`, `ikeRekeyTime` and `childRekeyTime`
to match the peer. Empty proposal lists use strongSwan's defaults.
`swanctl.connection` and `swanctl.child` take the other settings of the
connection and its child by their
[swanctl.conf](https://docs.strongswan.org/docs/latest/swanctl/swanctlConf.html)
names, such as `reauth_time` in the example above. With
`swanctl.child.inactivity`, the gateway opens the tunnel only together with
a new IKE association. A child that the timeout closed or the customer
refused stays closed until the customer opens it or the association ends:
traffic from the workloads does not open it.
Sites on one machine share a strongSwan daemon and have separate XFRM
interfaces. Give each PSK site its own remote IKE identity. Certificate
sites with the same endpoints, identities and credentials share one IKE
association: restarting one can pause the others for about ten seconds, and
`inactivity` works only for the site that opened the association. Put the
customer's subnets in one site, or give each site its own local IKE
identity.

### Attach a workload

Import the generated module into the workload on any machine in the same
mesh cluster.

```nix
# In the private-sip service
imports = let
  ipsec = top.self.nixosConfigurations.vpn-1.config.system.services."customer-vpn-${top.self.idr.meta.roles.vpn.id}";
in [
  ipsec.idr.ipsec.attachments.${meta.privateSipId}.module
];
```

A workload can import the modules of several gateways, one for each
customer, whose `remoteSubnets` do not overlap.
The module assigns `idr.ipsecAttachment.addresses` at startup. The SIP and
TURN guides show how to use these addresses and derive the port rules.
[Private SIP carriers](../sip/README.md#private-carriers) ·
[Private TURN over IPsec](../coturn/README.md#private-turn-over-ipsec)

### Connect IPv4 and IPv6 hosts

Choose the IKE endpoint family independently of the protected networks.
With a fixed `localAddress`, use remote endpoints in that address family.
For a dual-stack workload, assign an address and negotiate selectors for
each family. SIP, SDP and TURN advertise addresses in their payloads, so
give those gateways a native address in each family they advertise.

### Configure failover

Set `idr.ipsec.ha.enable = true` on both IPsec gateway machines. Use the same
mesh ID, attachments, traffic selectors, IKE identities and credentials.
Choose how the customer reaches the active IPsec gateway.

- **Separate public IPs.** Set each IPsec gateway's `localAddress` to its own
  address. Configure the customer to accept both for the same IKE identity.
- **Floating public IP.** Set `localAddress` to the floating IP and route
  it to the active machine. To recover from a partition, the hosting network
  must move delivery even if the previous machine still holds the address.
  If a systemd service moves the address, add its name without `.service`
  to `idr.mesh.singleton.units`. Order it before
  `idr-ipsec-vpn-customer-vpn-<role-id>.service` and withdraw the address
  on stop. The uplink is in the `physical` namespace, so give the service
  `serviceConfig.NetworkNamespacePath = "/run/netns/physical"`.
  [Floating IP power-loss and handoff test](checks/failover.nix)

Traffic pauses while the new owner takes over and negotiates fresh security
associations. A silent peer failure also waits for strongSwan to detect it.
[Mesh ownership](../mesh/README.md#a-single-active-instance)

Set `failover = true` on an attachment to move the workload's mesh and
private addresses between replicas.
[SIP call recovery](../sip/README.md#recover-a-udp-trunk-call-on-another-machine)

### Check a deployment

Run these commands as root on the active IPsec gateway.

```sh
systemctl status idr-ipsec-vpn-customer-vpn-<role-id>.service
swanctl --list-sas --uri unix:///run/idr-ipsec/charon.vici
nsenter --net=/run/idr-mesh-netns/customer-vpn-<role-id>/namespace ip route
nsenter --net=/run/idr-mesh-netns/customer-vpn-<role-id>/namespace ip -6 route
```

Send traffic to an allowed address, protocol and port. Check that the
installed CHILD_SA covers the expected prefixes and that its packet
counters increase on both peers.

To debug a peer, raise the IKE daemon's log levels on the machine and read
its log with `journalctl -u idr-ipsec-charon`. `idr.ipsec.daemon.settings`
takes the daemon's
[strongswan.conf](https://docs.strongswan.org/docs/latest/config/strongswanConf.html)
settings.

```nix
# In the vpn role, beside the customer-vpn service
idr.ipsec.daemon.settings.charon-systemd.journal = {ike = 2; cfg = 2;};
```

A [telemetry collector](../telemetry/README.md) receives the journal of
charon, the IKE daemon of all gateways on the machine, as the source
`idr-ipsec`, and that of `idr-ipsec-vpn-customer-vpn-<role-id>.service` as the
source of the gateway service.

For each gateway, `idr_ipsec_tunnel_up` is 1 while a CHILD_SA is installed
or rekeying. An initiator that shares another site's IKE association
samples its child every ten seconds when checking whether to reconnect.
`idr_ipsec_tunnel_expected` is 0 for a responder or an association resting
after inactivity. Alerts cover a missing expected tunnel, repeated
initiations, stale observations and a busy controller on the active
gateway. A standby needs no tunnel. Adding or removing the collector
restarts the gateway's VPN helper.

Use the service's name as `source` to graph the sampled traffic. The
byte and packet counters continue across rekeys and reset when the
controller restarts. This query shows received bytes per second.

```promql
rate(idr_ipsec_received_bytes_total{source="customer-vpn-<role-id>"}[5m])
```
