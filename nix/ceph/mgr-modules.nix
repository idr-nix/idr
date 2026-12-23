# Ceph's manager modules, with a default for `NOTIFY_TYPES` in their base class.
#
# Ceph 20.2's manager reads `NOTIFY_TYPES` from every module it loads, but
# `MgrModule` has no default and most modules define none. Each start of a
# manager then records about 25 module crashes, and `ceph health` warns about
# them (RECENT_MGR_MODULE_CRASH) for two weeks. A copy of the modules, rather
# than a patch to the package, keeps Ceph from being compiled again.
{
  runCommand,
  ceph,
}:
runCommand "ceph-mgr-modules" {} ''
  cp -rs --no-preserve=mode ${ceph.lib}/lib/ceph/mgr $out
  rm $out/mgr_module.py
  sed 's/^class MgrModule(.*/&\n    NOTIFY_TYPES = []  # type: ignore/' ${ceph.lib}/lib/ceph/mgr/mgr_module.py > $out/mgr_module.py
  grep -q '^    NOTIFY_TYPES = \[\]' $out/mgr_module.py
''
