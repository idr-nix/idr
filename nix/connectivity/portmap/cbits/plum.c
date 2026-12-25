#define _GNU_SOURCE
#include <errno.h>
#include <netdb.h>
#include <netinet/in.h>
#include <plum/plum.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/socket.h>

// UPnP takes the URLs it fetches from whoever answers on the local network,
// and libplum follows them anywhere. The linker sends its calls here (see
// ld-options): TCP reaches only the default gateway, and names are not
// resolved. libplum sends UDP only to the gateway and to the local segment.
static _Atomic in_addr_t gateway = INADDR_NONE;

int __real_connect(int fd, const struct sockaddr *address, socklen_t length);
int __real_getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **result);

int __wrap_connect(int fd, const struct sockaddr *address, socklen_t length) {
  int type;
  socklen_t size = sizeof type;
  if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) < 0)
    return -1;
  // Connecting a UDP socket only selects the local address.
  if (type != SOCK_DGRAM &&
      (length < sizeof(struct sockaddr_in) || address->sa_family != AF_INET ||
       ((const struct sockaddr_in *)address)->sin_addr.s_addr != atomic_load(&gateway))) {
    errno = ENETUNREACH;
    return -1;
  }
  return __real_connect(fd, address, length);
}

int __wrap_getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **result) {
  struct addrinfo numeric = {.ai_family = AF_UNSPEC};
  if (hints)
    numeric = *hints;
  numeric.ai_flags |= AI_NUMERICHOST;
  return __real_getaddrinfo(node, service, &numeric, result);
}

// Returns the mapping's ID, or a negative error.
int idr_plum_start(in_addr_t router, int protocol, uint16_t internal, uint16_t external) {
  atomic_store(&gateway, router);
  plum_config_t config = {.log_level = PLUM_LOG_LEVEL_WARN, .protocol = protocol};
  int result = plum_init(&config);
  if (result < 0)
    return result;
  plum_mapping_t mapping = {
      .protocol = PLUM_IP_PROTOCOL_UDP,
      .internal_port = internal,
      .external_port = external,
  };
  int id = plum_create_mapping(&mapping, NULL);
  if (id < 0)
    plum_cleanup();
  return id;
}

// Returns the mapping's state, or a negative error once libplum gave it up.
int idr_plum_query(int id, int *protocol, char host[PLUM_MAX_HOST_LEN], uint16_t *port) {
  plum_state_t state;
  plum_mapping_t mapping;
  int result = plum_query_mapping(id, &state, &mapping);
  if (result < 0)
    return result;
  *protocol = mapping.mapping_protocol;
  *port = mapping.external_port;
  memcpy(host, mapping.external_host, PLUM_MAX_HOST_LEN);
  return state;
}
