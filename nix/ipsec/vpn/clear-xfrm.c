/* A killed IKE daemon can leave kernel policies and ESP SAs behind. Remove
 * entries owned by this interface before using it for a new negotiation. */
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <linux/netlink.h>
#include <netlink/cache.h>
#include <netlink/errno.h>
#include <netlink/netlink.h>
#include <netlink/xfrm/sa.h>
#include <netlink/xfrm/sp.h>

static int clear(struct nl_sock *socket, uint32_t id, int policies)
{
    struct nl_cache *cache = NULL;
    int result = policies ? xfrmnl_sp_alloc_cache(socket, &cache)
                          : xfrmnl_sa_alloc_cache(socket, &cache);
    if (result < 0)
        return result;

    for (struct nl_object *entry = nl_cache_get_first(cache); entry;
         entry = nl_cache_get_next(entry)) {
        uint32_t owner;
        if (policies) {
            struct xfrmnl_sp *policy = (struct xfrmnl_sp *)entry;
            if (xfrmnl_sp_get_if_id(policy, &owner) < 0 || owner != id)
                continue;
            result = xfrmnl_sp_delete(socket, policy, 0);
        } else {
            struct xfrmnl_sa *sa = (struct xfrmnl_sa *)entry;
            if (xfrmnl_sa_get_if_id(sa, &owner) < 0 || owner != id)
                continue;
            result = xfrmnl_sa_delete(socket, sa, 0);
        }
        /* A hard lifetime can expire an entry between dump and delete. */
        if (result == -NLE_OBJ_NOTFOUND)
            result = 0;
        if (result < 0)
            break;
    }
    nl_cache_free(cache);
    return result;
}

int main(int argc, char **argv)
{
    char *end;
    if (argc != 2)
        return 2;
    errno = 0;
    unsigned long id = strtoul(argv[1], &end, 0);
    if (errno || *end || !id || id > UINT32_MAX)
        return 2;
    struct nl_sock *socket = nl_socket_alloc();
    if (!socket)
        return 1;
    int result = nl_connect(socket, NETLINK_XFRM);
    if (result == 0)
        result = clear(socket, id, 1);
    if (result == 0)
        result = clear(socket, id, 0);
    if (result < 0)
        fprintf(stderr, "Clearing XFRM interface %lx: %s\n", id, nl_geterror(result));
    nl_socket_free(socket);
    return result < 0;
}
