# The default alerts on the metrics of idr-pci. None tells of an old file: the
# program writes it only when its content changes.
{lib}: let
  inherit (import ../telemetry/promql.nix {inherit lib;}) value;
  own = ''source="pci",endpoint="files"'';
  issue = "idr_pci_device_issue{${own}}";
in {
  IdrPciDeviceUnavailable = {
    expr = "${issue} == 1";
    for = "5m";
    annotations.summary = "PCI device ${value "device"} on {{ $labels.machine }} (owner ${value "owner"}, driver ${value "driver"}) is unavailable (${value "reason"}). See the journals of idr-pci-apply and idr-pci-reconcile.";
  };
  IdrPciReconciliationFailed = {
    expr = "idr_pci_reconciliation_success{${own}} == 0 unless on (machine, source) ${issue}";
    for = "5m";
    annotations.summary = "The last reconciliation of PCI devices on {{ $labels.machine }} failed, so changes to assignments may not be in effect. See the journal of idr-pci-apply and idr-pci-reconcile.";
  };
}
