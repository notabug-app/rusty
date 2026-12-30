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
    module = { };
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

  envList = lib.mapAttrsToList (k: v: "${k}=${v}") sysCfg.environment;
  homeEnvList = lib.mapAttrsToList (k: v: "${k}=${v}") homeCfg.environment;

  # `stateDirectory`: null = off, true = use the service name, string = custom.
  # With `dynamicUser`, systemd places this at /var/lib/private/<name>.
  sysStateDir =
    if sysCfg.stateDirectory == null then
      null
    else if sysCfg.stateDirectory == true then
      sysCfg.name
    else
      sysCfg.stateDirectory;
  homeStateDir =
    if homeCfg.stateDirectory == null then
      null
    else if homeCfg.stateDirectory == true then
      homeCfg.name
    else
      homeCfg.stateDirectory;

  sysEnvFile = lib.concatStringsSep " " sysCfg.environmentFile;
  homeEnvFile = lib.concatStringsSep " " homeCfg.environmentFile;

  systemService = {
    description = sysCfg.description;
    wantedBy = sysCfg.wantedBy;
    after = sysCfg.after;
    path = [ package ] ++ sysCfg.path;
    serviceConfig = {
      Type = "simple";
      ExecStart = lib.concatStringsSep " " ([ "${package}/bin/${binName}" ] ++ sysCfg.arguments);
    }
    // lib.optionalAttrs (sysCfg.user != null) { User = sysCfg.user; }
    // lib.optionalAttrs (sysCfg.group != null) { Group = sysCfg.group; }
    // lib.optionalAttrs sysCfg.dynamicUser { DynamicUser = true; }
    // lib.optionalAttrs (sysStateDir != null) { StateDirectory = sysStateDir; }
    // lib.optionalAttrs (sysCfg.workingDirectory != null) {
      WorkingDirectory = sysCfg.workingDirectory;
    }
    // lib.optionalAttrs (envList != [ ]) { Environment = envList; }
    // lib.optionalAttrs (sysEnvFile != "") { EnvironmentFile = sysEnvFile; }
    // sysCfg.serviceConfig;
  };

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

  # Convenience modules: plain attrsets using the captured `lib`, so they can
  # be imported anywhere without relying on evaluator-supplied module args.
  nixosModule = {
    config = lib.mkIf sysCfg.enable { systemd.services.${sysCfg.name} = systemService; };
  }
  // sysCfg.module;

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

  # Single module combining both service wirings (plus `module` passthroughs).
  module = {
    config = lib.mkMerge [
      (lib.mkIf sysCfg.enable { systemd.services.${sysCfg.name} = systemService; })
      (lib.mkIf homeCfg.enable { systemd.user.services.${homeCfg.name} = homeService; })
    ];
  }
  // sysCfg.module
  // homeCfg.module;
}
