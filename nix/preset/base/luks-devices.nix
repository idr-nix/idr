{
  lib,
  devices,
}:
# Disko's internal attributes include references back to parent devices.
lib.collect (device: (device.type or null) == "luks")
(lib.filterAttrsRecursive (name: _: !lib.hasPrefix "_" name) devices)
