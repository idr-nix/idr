package idr.kafka;

import java.net.Inet6Address;
import java.net.InetAddress;
import java.net.UnknownHostException;
import java.util.Arrays;
import java.util.HexFormat;
import java.util.Map;
import org.apache.kafka.common.Configurable;
import org.apache.kafka.common.config.ConfigException;
import org.apache.kafka.common.security.auth.AuthenticationContext;
import org.apache.kafka.common.security.auth.KafkaPrincipal;
import org.apache.kafka.common.security.auth.PlaintextAuthenticationContext;
import org.apache.kafka.common.security.authenticator.DefaultKafkaPrincipalBuilder;

/**
 * Names a connection's principal after the mesh service that it comes from:
 * User:&lt;mesh id&gt; for an address in the mesh's prefix, whose bits 48 to 95
 * are the service's ID. WireGuard takes a peer's packets only from that
 * peer's own addresses, and the workload's firewall admits peers by the same
 * bits, so the address is the identity that the mesh has proved. Any other
 * address, as on a published port, is ANONYMOUS, which no binding names.
 * The default builder serializes the principals for KRaft's forwarding.
 */
public final class MeshPrincipalBuilder extends DefaultKafkaPrincipalBuilder implements Configurable {
  public static final String PREFIX = "idr.mesh.prefix";

  private byte[] prefix;

  public MeshPrincipalBuilder() {
    // Neither is used: build names every principal itself.
    super(null, null);
  }

  @Override
  public void configure(Map<String, ?> configs) {
    Object value = configs.get(PREFIX);
    if (value == null) {
      throw new ConfigException(PREFIX + " must name the mesh's IPv6 prefix");
    }
    try {
      prefix = Arrays.copyOf(InetAddress.getByName(value + "::").getAddress(), 6);
    } catch (UnknownHostException e) {
      throw new ConfigException(PREFIX, value, "not an IPv6 prefix");
    }
  }

  @Override
  public KafkaPrincipal build(AuthenticationContext context) {
    if (context instanceof PlaintextAuthenticationContext
        && context.clientAddress() instanceof Inet6Address address) {
      byte[] bytes = address.getAddress();
      if (Arrays.equals(bytes, 0, 6, prefix, 0, 6)) {
        return new KafkaPrincipal(KafkaPrincipal.USER_TYPE, HexFormat.of().formatHex(bytes, 6, 12));
      }
    }
    return KafkaPrincipal.ANONYMOUS;
  }
}
