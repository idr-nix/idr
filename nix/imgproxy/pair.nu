def split-pair [material: string] {
  let value = $material | str trim --right --char "\n"
  if $value !~ '^[0-9a-fA-F]{128}\z' {
    error make --unspanned {msg: "Expected a generated imgproxy signing pair of 64 hex-encoded bytes"}
  }
  {key: ($value | str substring 0..<64), salt: ($value | str substring 64..)}
}
