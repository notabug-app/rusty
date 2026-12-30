# Parse a Cargo.toml into nixpkgs-style package metadata.
#
#   parseCargoMeta { lib, src } -> { pname, version, meta, package }
#
# `package` is the raw [package] table so callers can reach fields that have no
# nixpkgs meta equivalent (authors, keywords, edition, rust-version, ...).
{ lib }:

{
  src,
  cargoToml ? "${src}/Cargo.toml",
}:

let
  toml = builtins.fromTOML (builtins.readFile cargoToml);
  package = toml.package or (throw "rusty: ${cargoToml} has no [package] section");

  pname = package.name or (throw "rusty: ${cargoToml} [package] has no name");
  version = package.version or "0.0.0";

  # [[bin]] entries: a single bin becomes meta.mainProgram.
  bins = toml.bin or [ ];
  mainProgram = if lib.length bins == 1 then (builtins.head bins).name or pname else null;

  # SPDX identifier -> nixpkgs license set. `lib.licenses` is keyed by nixpkgs'
  # own camelCase names (mit, apache20, gpl3Only), not SPDX ids, so resolve via
  # `getLicenseFromSpdxIdOr`. Unresolvable ids (expressions, LicenseRef-*) are
  # treated as unfree; the raw string stays available in `package.license`.
  spdx = package.license or null;
  license =
    if spdx != null && lib.isString spdx then
      lib.getLicenseFromSpdxIdOr spdx lib.licenses.unfree
    else
      lib.licenses.unfree;

  meta = lib.filterAttrs (_: v: v != null) {
    description = package.description or null;
    homepage = package.homepage or null;
    repository = package.repository or null;
    documentation = package.documentation or null;
    inherit license mainProgram;
    platforms = lib.platforms.all;
  };
in
{
  inherit
    pname
    version
    package
    meta
    ;
  cargoToml = toml;
}
