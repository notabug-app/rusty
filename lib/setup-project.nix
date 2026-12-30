# rusty.setup-project — build a Rust project with cached cargo dependencies,
# optional NixOS / home-manager services and opt-in shell completions.
#
# Called as:  import ./setup-project.nix { lib, defaultPkgs } { ...args... }
{
  lib,
  # NB: named `defaultPkgs`, not `pkgs` — the inner function below also has a
  # `pkgs` argument (the per-call override), which would shadow this one.
  defaultPkgs,
}:

{
  # Path to the cargo project root (contains Cargo.toml + Cargo.lock).
  src,

  # Toolchain/source used to build. `pkgs` defaults to the flake's nixpkgs for
  # `system` (defaults to builtins.currentSystem).
  pkgs ? null,
  system ? null,

  # Dependency pinning: exactly one of these is required.
  #   cargoHash = "sha256-...";                 # fetchCargoVendor (fully offline)
  #   cargoLock = { lockFile = ./Cargo.lock; }; # importCargoLock (no hash for registry deps)
  cargoHash ? null,
  cargoLock ? null,

  cargoBuildFeatures ? [ ],
  cargoBuildType ? "release",

  # Overrides for values parsed from Cargo.toml.
  pname ? null,
  version ? null,
  meta ? { },

  # Opt-in shell completions. Each shell: { enable = false; command = null; }
  # `command` is a bash snippet run with $out in scope; the default tries
  # `<bin> --completions <shell>` then `<bin> completions <shell>` (clap v4).
  autocompletion ? { },

  # Opt-in services, fully configurable.
  #   service.system = { enable, name, description, wantedBy, after, user, group,
  #                      dynamicUser, stateDirectory, environmentFile,
  #                      arguments, environment, workingDirectory, serviceConfig,
  #                      path, module };
  #   service.home   = { enable, name, description, wantedBy, after,
  #                      stateDirectory, environmentFile,
  #                      arguments, environment, serviceConfig, module };
  #
  #   dynamicUser    = false | true   -> systemd DynamicUser= (ephemeral user).
  #   stateDirectory = null | true | "name" -> StateDirectory=; with dynamicUser
  #                 this lands at /var/lib/private/<name> (private, 0700),
  #                 bind-mounted to /var/lib/<name> inside the unit.
  #   environmentFile = [ "/path.env", ... ] -> EnvironmentFile= (space-joined;
  #                 prefix a path with "-" to ignore a missing file).
  service ? { },

  # Opt-out dev shell.
  devShell ? { },
}@args:

let
  # `args.pkgs` (per-call) overrides the flake-provided `defaultPkgs`.
  pkgs' = if args ? pkgs && args.pkgs != null then args.pkgs else defaultPkgs;

  cargoMeta = (import ./cargo-meta.nix { inherit lib; }) { inherit src; };

  pname' = if pname != null then pname else cargoMeta.pname;
  version' = if version != null then version else cargoMeta.version;

  # NB: `src` and `meta` are function arguments, but the `package` derivation is
  # `rec` and defines attributes of the same names — inside it they would refer
  # to themselves. Bind non-self-referential copies here.
  src' = lib.cleanSource src;
  meta' = meta;

  binName = cargoMeta.meta.mainProgram or pname';

  # --- dependency pinning -------------------------------------------------
  cargoDeps =
    if cargoLock != null then
      pkgs'.rustPlatform.importCargoLock cargoLock
    else if cargoHash != null then
      pkgs'.rustPlatform.fetchCargoVendor {
        inherit src;
        name = "${pname'}-cargo-deps";
        hash = cargoHash;
      }
    else
      throw "rusty: set either `cargoHash` or `cargoLock` for ${src}";

  # Shared cargo config: point crates at the vendored sources, stay offline.
  # NB: store paths are read-only (0444) and `cp` copies that mode onto the
  # copy, so every artifact we later append to / overwrite must be made
  # writable first.
  cargoConfigScript = ''
    mkdir -p .cargo
    chmod -R u+w .cargo
  ''
  + (
    if cargoLock != null then
      ''
        cp -r --reflink=auto ${cargoDeps} ./cargo-vendor-dir
        chmod -R u+w ./cargo-vendor-dir
        cp ${cargoDeps}/.cargo/config.toml .cargo/config.toml
        chmod u+w .cargo/config.toml
      ''
    else
      ''
        sed "s|@vendor@|${cargoDeps}|g" ${cargoDeps}/.cargo/config.toml > .cargo/config.toml
        chmod u+w .cargo/config.toml
      ''
  )
  + ''
    printf '\n[net]\noffline = true\n' >> .cargo/config.toml
  '';

  featureFlags = lib.optionalString (
    cargoBuildFeatures != [ ]
  ) "--features=${lib.concatStringsSep "," cargoBuildFeatures}";

  cargoBuildCmd =
    if cargoBuildType == "debug" then "cargo build" else "cargo build --profile ${cargoBuildType}";

  # --- dependency build (stub crate: same deps, empty lib) ----------------
  # Compiles every dependency once. Its `target/` is reused by the source
  # build, so code changes / version bumps only recompile the project itself.

  # Dependency-relevant manifest content. The root Cargo.toml is read and its
  # `[package]` version line stripped in Nix, so a version bump does not change
  # the dependency input hash. Member Cargo.tomls + Cargo.lock come from a
  # filtered source (excludes the root Cargo.toml, excludes source files), so
  # neither source edits nor version bumps invalidate the dependency build.
  # Collect every Cargo.toml/Cargo.lock under `src` by *content* (not by store
  # path), so the dependency input depends only on manifest content. The root
  # Cargo.toml has its `[package]` version line stripped, so version bumps don't
  # invalidate the cached dependency build; source edits don't either, because
  # no source file is referenced.
  collectManifests =
    prefix: dir:
    let
      entries = builtins.readDir dir;
      names = builtins.attrNames entries;
      manifests = lib.filter (n: n == "Cargo.toml" || n == "Cargo.lock") names;
      subdirs = lib.filter (n: entries.${n} == "directory") names;
      # `builtins.match` is a full-string match, so the regex must span the
      # whole line. Anchored at the start, this catches the `[package]` version
      # line (`version = "x"`) but not dependency specs like `clap = { version = … }`.
      stripVersion = lib.concatStringsSep "\n" (
        lib.filter (
          line: builtins.match "^[[:space:]]*version[[:space:]]*=[[:space:]]*\"[^\"]*\"$" line == null
        ) (lib.splitString "\n" (builtins.readFile "${dir}/Cargo.toml"))
      );
      here = lib.listToAttrs (
        map (
          n:
          lib.nameValuePair (if prefix == "" then n else "${prefix}/${n}") (
            if n == "Cargo.toml" then stripVersion else builtins.readFile "${dir}/${n}"
          )
        ) manifests
      );
      below = lib.foldl (
        acc: d: acc // collectManifests (if prefix == "" then d else "${prefix}/${d}") "${dir}/${d}"
      ) { } subdirs;
    in
    here // below;

  manifestFiles = collectManifests "" src;

  manifestsSrc = pkgs'.runCommand "${pname'}-manifests" { } ''
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (rel: content: ''
              mkdir -p "$(dirname "$out/${rel}")"
              cat > "$out/${rel}" <<'RUSTYEOF'
        ${content}
        RUSTYEOF
      '') manifestFiles
    )}
  '';

  depsSrc = pkgs'.runCommand "${pname'}-deps-src" { } ''
    src=${manifestsSrc}
    mkdir -p $out/src
    cp $src/Cargo.toml $out/Cargo.toml
    cp $src/Cargo.lock $out/Cargo.lock

    strip_targets() {
      sed -i '/^\[\[bin\]\]/,/^[[:space:]]*$/d; /^\[\[example\]\]/,/^[[:space:]]*$/d; /^\[\[test\]\]/,/^[[:space:]]*$/d; /^\[\[bench\]\]/,/^[[:space:]]*$/d' "$1"
    }

    make_stub_crate() {
      local dir=$1 toml=$2
      # `cp` from a read-only store path copies its 0444 mode onto the copy,
      # which would make the later `>> "$toml"` append fail. Make it writable.
      chmod -R u+w "$dir"
      # Normalize the package version so a project version bump does not change
      # the stub (and thus not invalidate the cached dependency build). Only the
      # dependency graph (Cargo.lock + dependency specs) should matter here.
      sed -i 's/^version[[:space:]]*=[[:space:]]*"[^"]*"/version = "0.0.0"/' "$toml"
      mkdir -p "$dir/src"
      touch "$dir/src/lib.rs"
      strip_targets "$toml"
      grep -q '^\[lib\]' "$toml" || printf '\n[lib]\npath = "src/lib.rs"\n' >> "$toml"
      grep -q '^\[package\]' "$toml" || printf '\n[package]\nname = "rusty-deps-stub"\nversion = "0.0.0"\nedition = "2021"\n' >> "$toml"
    }

    make_stub_crate $out $out/Cargo.toml

    if grep -q '^\[workspace\]' $out/Cargo.toml; then
      members=$(sed -n '/^members[[:space:]]*=[[:space:]]*\[/,/\]/p' $out/Cargo.toml | grep -o '"[^"]*"' | tr -d '"')
      for m in $members; do
        if [[ "$m" == *"*"* ]]; then
          for d in $src/$m; do
            rel=''${d#$src/}
            mkdir -p "$out/$rel"
            cp "$d/Cargo.toml" "$out/$rel/Cargo.toml"
            make_stub_crate "$out/$rel" "$out/$rel/Cargo.toml"
          done
        else
          mkdir -p "$out/$m"
          cp "$src/$m/Cargo.toml" "$out/$m/Cargo.toml"
          make_stub_crate "$out/$m" "$out/$m/Cargo.toml"
        fi
      done
    fi
  '';

  # NB: name deliberately excludes the project version, so a version bump
  # reuses the cached dependency artifacts (only Cargo.lock / toolchain changes
  # invalidate them).
  cargoDepsBuild = pkgs'.stdenv.mkDerivation {
    name = "${pname'}-cargo-deps";
    src = depsSrc;
    nativeBuildInputs = [
      pkgs'.rustc
      pkgs'.cargo
    ];
    buildPhase = ''
      runHook preBuild
      export CARGO_HOME="$TMPDIR/cargo-home"
      mkdir -p "$CARGO_HOME" .cargo
      ${cargoConfigScript}
      ${cargoBuildCmd} --workspace --lib ${featureFlags}
      runHook postBuild
    '';
    installPhase = ''
      mkdir -p $out
      cp -r target $out/target
    '';
  };

  # --- completions ---------------------------------------------------------
  # NB: `recursiveUpdate`, not `//` — a shallow merge would replace a whole
  # shell's attrset, dropping the `command` default when only `enabled` is set.
  autocompletionCfg = lib.recursiveUpdate {
    bash = {
      enabled = false;
      command = null;
    };
    zsh = {
      enabled = false;
      command = null;
    };
    fish = {
      enabled = false;
      command = null;
    };
  } autocompletion;

  completionDirs = {
    bash = "share/bash-completion/completions/${pname'}";
    zsh = "share/zsh/site-functions/_${pname'}";
    fish = "share/fish/vendor_completions.d/${pname'}.fish";
  };

  completionScript = lib.concatLines (
    lib.mapAttrsToList (
      shell: cfg:
      lib.optionalString cfg.enabled ''
        emit_completion ${shell} "$out/${completionDirs.${shell}}" ${
          if cfg.command != null then "\"${cfg.command}\"" else ""
        }
      ''
    ) autocompletionCfg
  );

  # --- source build (reuses dependency artifacts) --------------------------
  package = pkgs'.stdenv.mkDerivation rec {
    pname = pname';
    # NB: explicit assignment, not `inherit version'` — that would bind an
    # attribute literally named `version'`, leaving `version` unset so
    # mkDerivation cannot derive `name`.
    version = version';
    src = src';
    nativeBuildInputs = [
      pkgs'.rustc
      pkgs'.cargo
    ];
    buildPhase = ''
      runHook preBuild
      export CARGO_HOME="$TMPDIR/cargo-home"
      mkdir -p "$CARGO_HOME" .cargo
      ${cargoConfigScript}
      cp -r --reflink=auto ${cargoDepsBuild}/target target
      ${cargoBuildCmd} ${featureFlags}
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      export CARGO_TARGET_DIR="$PWD/target"
      cargo install --path . --root $out --no-track --locked --profile ${cargoBuildType}
      runHook postInstall

      emit_completion() {
        local shell=$1 dest=$2 cmd=$3
        mkdir -p "$(dirname "$dest")"
        if [ -n "$cmd" ]; then
          eval "$cmd" > "$dest"
        else
          "$out/bin/${binName}" --completions "$shell" > "$dest" 2>/dev/null \
            || "$out/bin/${binName}" completions "$shell" > "$dest"
        fi
      }
      ${completionScript}
    '';
    meta = cargoMeta.meta // meta';
  };

  # --- services ------------------------------------------------------------
  # `service.system` seeds the *defaults* of the `services.<name>.*` options;
  # the user overrides them in their system config. `service.home` stays a raw
  # `systemd.user.services.<name>` unit (home-manager has no services.<name>).

  sysCfg = {
    enable = false;
    name = pname';
    description = cargoMeta.meta.description or "${pname'} service";
    wantedBy = [ ];
    after = [ ];
    user = null;
    group = null;
    dynamicUser = false;
    stateDirectory = null;
    environmentFile = [ ];
    arguments = [ ];
    environment = { };
    workingDirectory = null;
    serviceConfig = { };
    path = [ ];
  }
  // (service.system or { });

  homeCfg = {
    enable = false;
    name = pname';
    description = cargoMeta.meta.description or "${pname'} service";
    wantedBy = [ ];
    after = [ ];
    stateDirectory = null;
    environmentFile = [ ];
    arguments = [ ];
    environment = { };
    serviceConfig = { };
    module = { };
  }
  // (service.home or { });

  homeEnvList = lib.mapAttrsToList (k: v: "${k}=${v}") homeCfg.environment;
  homeEnvFile = lib.concatStringsSep " " homeCfg.environmentFile;
  homeStateDir =
    if homeCfg.stateDirectory == null then
      null
    else if homeCfg.stateDirectory == true then
      homeCfg.name
    else
      homeCfg.stateDirectory;

  # --- config.schema.toml -> typed config entries --------------------------
  # The schema is a tree. A table with `type` is a leaf entry; a table without
  # `type` is a group whose sub-tables become nested options under
  # services.<name>.config.<group>.<key>. `secret = true` leaves go to
  # /etc/<name>/secrets.env (mode 0600, KEY=VALUE); the rest to
  # /etc/<name>/config.toml (mode 0644, TOML with [group] sections).
  configSchemaPath = "${src}/config.schema.toml";
  configSchema =
    if builtins.pathExists configSchemaPath then
      builtins.fromTOML (builtins.readFile configSchemaPath)
    else
      { };

  entryType =
    entry:
    let
      t = entry.type or "string";
    in
    if t == "string" then
      lib.types.str
    else if t == "int" then
      lib.types.int
    else if t == "bool" then
      lib.types.bool
    else if t == "enum" then
      lib.types.enum (entry.values or [ ])
    else if t == "list" then
      lib.types.listOf lib.types.str
    else
      lib.types.unspecified;

  isLeaf = node: builtins.isAttrs node && builtins.hasAttr "type" node;

  # Recursively turn the schema tree into nested option declarations.
  schemaToOptions =
    schema:
    lib.mapAttrs (
      name: node:
      if isLeaf node then
        lib.mkOption {
          type = entryType node;
          default = node.default;
          description = node.description or "Config entry ${name}.";
          example = node.example or null;
        }
      else
        lib.mkOption {
          type = lib.types.submodule (
            { ... }:
            {
              options = schemaToOptions node;
            }
          );
          default = { };
          description = "Config group ${name}.";
        }
    ) schema;

  configSubmodule =
    {
      config,
      ...
    }:
    {
      options = schemaToOptions configSchema;
    };

  # Flatten the schema into dotted paths -> leaf node, for secret/env handling.
  flattenSchema =
    prefix: schema:
    lib.concatLists (
      lib.mapAttrsToList (
        name: node:
        let
          path = if prefix == "" then name else "${prefix}.${name}";
        in
        if isLeaf node then [ { inherit path node; } ] else flattenSchema path node
      ) schema
    );
  flatLeaves = flattenSchema "" configSchema;
  secretPaths = lib.map (l: l.path) (lib.filter (l: l.node.secret or false) flatLeaves);

  envName = path: lib.toUpper (lib.replaceStrings [ "-" "." ] [ "_" "_" ] path);
  tomlValue =
    v:
    if builtins.isBool v then
      lib.boolToString v
    else if builtins.isInt v then
      toString v
    else if builtins.isList v then
      "[ " + lib.concatStringsSep ", " (map tomlValue v) + " ]"
    else
      "\"${v}\"";

  # Emit a (sub)table as TOML: non-secret leaves first, then [group] sections.
  tomlEmit =
    prefix: tbl:
    let
      names = lib.attrNames tbl;
      leafNames = lib.filter (k: !(builtins.isAttrs tbl.${k})) names;
      groupNames = lib.filter (k: builtins.isAttrs tbl.${k}) names;
      leafLines = lib.filter (s: s != "") (
        lib.map (
          k:
          let
            path = if prefix == "" then k else "${prefix}.${k}";
          in
          if lib.elem path secretPaths then "" else "${k} = ${tomlValue tbl.${k}}"
        ) leafNames
      );
      groupLines = lib.filter (s: s != "") (
        lib.map (
          k:
          let
            path = if prefix == "" then k else "${prefix}.${k}";
            body = tomlEmit path tbl.${k};
          in
          if body == "" then "" else "[${path}]\n" + body
        ) groupNames
      );
    in
    lib.concatStringsSep "\n" (leafLines ++ groupLines);

  homeService = {
    description = homeCfg.description;
    Install.WantedBy = homeCfg.wantedBy;
    Unit.After = homeCfg.after;
    Service = {
      ExecStart = lib.concatStringsSep " " ([ "${package}/bin/${binName}" ] ++ homeCfg.arguments);
    }
    // lib.optionalAttrs (homeStateDir != null) { StateDirectory = homeStateDir; }
    // lib.optionalAttrs (homeEnvList != [ ]) { Environment = homeEnvList; }
    // lib.optionalAttrs (homeEnvFile != "") { EnvironmentFile = homeEnvFile; }
    // homeCfg.serviceConfig;
  };

  # NixOS module: options.services.<name>.* (defaults seeded from service.system
  # and config.schema.toml, overridable in the system config) wired into
  # systemd.services.<name> + generated /etc/<name>/config.toml and secrets.env.
  nixosModule = { config, ... }: {
    options.services.${sysCfg.name} = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = sysCfg.enable;
        description = "Enable the ${sysCfg.name} service.";
      };
      name = lib.mkOption {
        type = lib.types.str;
        default = sysCfg.name;
        description = "Service name.";
      };
      description = lib.mkOption {
        type = lib.types.str;
        default = sysCfg.description;
        description = "Unit description.";
      };
      wantedBy = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = sysCfg.wantedBy;
        description = "Targets to pull into at boot.";
      };
      after = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = sysCfg.after;
        description = "Order after.";
      };
      user = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = sysCfg.user;
        description = "Run as user.";
      };
      group = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = sysCfg.group;
        description = "Run as group.";
      };
      dynamicUser = lib.mkOption {
        type = lib.types.bool;
        default = sysCfg.dynamicUser;
        description = "Ephemeral user (DynamicUser=); state lands at /var/lib/private/<name>.";
      };
      stateDirectory = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.oneOf [
            lib.types.bool
            lib.types.str
          ]
        );
        default = sysCfg.stateDirectory;
        description = "StateDirectory=; true uses the service name.";
      };
      environmentFile = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = sysCfg.environmentFile;
        description = "EnvironmentFile= paths.";
      };
      arguments = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = sysCfg.arguments;
        description = "Extra ExecStart args.";
      };
      environment = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = sysCfg.environment;
        description = "Environment= vars.";
      };
      workingDirectory = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = sysCfg.workingDirectory;
        description = "WorkingDirectory=.";
      };
      serviceConfig = lib.mkOption {
        type = lib.types.attrsOf lib.types.unspecified;
        default = sysCfg.serviceConfig;
        description = "Extra [Service] directives.";
      };
      path = lib.mkOption {
        type = lib.types.listOf lib.types.package;
        default = sysCfg.path;
        description = "Packages on the unit PATH.";
      };
      config = lib.mkOption {
        type = lib.types.submodule configSubmodule;
        default = { };
        description = "Typed config entries (from config.schema.toml).";
      };
    };
    config = lib.mkIf config.services.${sysCfg.name}.enable {
      systemd.services.${sysCfg.name} = {
        description = config.services.${sysCfg.name}.description;
        wantedBy = config.services.${sysCfg.name}.wantedBy;
        after = config.services.${sysCfg.name}.after;
        path = [ package ] ++ config.services.${sysCfg.name}.path;
        serviceConfig = {
          Type = "simple";
          ExecStart = lib.concatStringsSep " " (
            [ "${package}/bin/${binName}" ] ++ config.services.${sysCfg.name}.arguments
          );
        }
        // lib.optionalAttrs (config.services.${sysCfg.name}.user != null) {
          User = config.services.${sysCfg.name}.user;
        }
        // lib.optionalAttrs (config.services.${sysCfg.name}.group != null) {
          Group = config.services.${sysCfg.name}.group;
        }
        // lib.optionalAttrs config.services.${sysCfg.name}.dynamicUser { DynamicUser = true; }
        // lib.optionalAttrs (config.services.${sysCfg.name}.stateDirectory != null) {
          StateDirectory =
            if config.services.${sysCfg.name}.stateDirectory == true then
              sysCfg.name
            else
              config.services.${sysCfg.name}.stateDirectory;
        }
        // lib.optionalAttrs (config.services.${sysCfg.name}.workingDirectory != null) {
          WorkingDirectory = config.services.${sysCfg.name}.workingDirectory;
        }
        // lib.optionalAttrs (config.services.${sysCfg.name}.environment != { }) {
          Environment = lib.mapAttrsToList (k: v: "${k}=${v}") config.services.${sysCfg.name}.environment;
        }
        //
          lib.optionalAttrs ((secretPaths != [ ]) || config.services.${sysCfg.name}.environmentFile != [ ])
            {
              EnvironmentFile = lib.concatStringsSep " " (
                (lib.optionals (secretPaths != [ ]) [ "/etc/${sysCfg.name}/secrets.env" ])
                ++ config.services.${sysCfg.name}.environmentFile
              );
            }
        // config.services.${sysCfg.name}.serviceConfig;
      };
      environment.etc."${sysCfg.name}/config.toml" = {
        text = tomlEmit "" config.services.${sysCfg.name}.config;
        mode = "0644";
      };
      environment.etc."${sysCfg.name}/secrets.env" = lib.mkIf (secretPaths != [ ]) {
        text = lib.concatStringsSep "\n" (
          lib.map (
            path:
            let
              parts = lib.splitString "." path;
              val = lib.getAttrFromPath parts config.services.${sysCfg.name}.config;
            in
            "${envName path}=${val}"
          ) secretPaths
        );
        mode = "0600";
      };
    };
  };

  homeModule = {
    config = lib.mkIf homeCfg.enable { systemd.user.services.${homeCfg.name} = homeService; };
  }
  // homeCfg.module;

  # --- dev shell -----------------------------------------------------------
  # NB: `devShell` here is the function argument (a plain attrset, default {});
  # the let-bound shell derivation is named `devShell'` to avoid recursion.
  devShellCfg = {
    enable = true;
  }
  // devShell;
  devShell' =
    if devShellCfg.enable then
      pkgs'.mkShell {
        name = pname';
        nativeBuildInputs = [
          pkgs'.rustc
          pkgs'.cargo
        ];
      }
    else
      null;
in
rec {
  inherit
    package
    cargoDeps
    cargoDepsBuild
    manifestsSrc
    depsSrc
    nixosModule
    homeModule
    ;
  pname = pname';
  version = version';
  devShell = devShell';

  # `module` is the NixOS module that registers `services.<name>.*` (system).
  # For home-manager, import `homeModule` separately (raw systemd.user unit).
  module = nixosModule;
}
