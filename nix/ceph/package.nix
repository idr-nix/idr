{ceph}:
# nixpkgs' Ceph with one patch:
#
# - ceph-initial-read-lease.patch: a placement group that an OSD creates on
#   the newest OSD map, as when it moves there, gets read leases of the
#   configured length. Without it their length is zero until the next map, and
#   every request to the group waits that long, although Ceph is healthy.
ceph.overrideAttrs (previous: {
  patches = (previous.patches or []) ++ [./ceph-initial-read-lease.patch];
})
