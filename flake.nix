{
  description = "Zig 0.18.0-dev.349 (d924f83bf) with parallel semantic analysis (see issue #1)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      version = "0.18.0-dev.349+parallel-sema";

      # Only files that can change the compiler, so that editing documentation, CI or this flake
      # does not rebuild it. `build.zig` imports files from test/ and reads doc/langref.
      sourceFor = pkgs:
        let fs = pkgs.lib.fileset;
        in fs.toSource {
          root = ./.;
          fileset = fs.unions [
            ./src ./lib ./stage1 ./cmake ./test ./tools ./doc/langref.html.in ./doc/langref
            ./bootstrap.c ./build.zig ./build.zig.zon ./CMakeLists.txt ./LICENSE ./README.md
          ];
        };

      # Compilers built by ci/release.sh and attached to GitHub releases, one per system. An entry is
      # used only if it was built from exactly this source, so it can be missing but never stale.
      prebuilt = builtins.fromJSON (builtins.readFile ./prebuilt.json);
      sourceId = pkgs: builtins.unsafeDiscardStringContext (baseNameOf "${sourceFor pkgs}");
      runtimeLibs = pkgs:
        let llvm = pkgs.llvmPackages_23;
        in [ pkgs.libxml2 pkgs.zlib pkgs.zstd llvm.libclang llvm.lld llvm.llvm ]
          ++ pkgs.lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.stdenv.cc.cc.lib;

      prebuiltZig = pkgs: entry: pkgs.stdenv.mkDerivation {
        pname = "zig-parallel-sema";
        inherit version;
        src = pkgs.fetchurl { inherit (entry) url hash; };
        nativeBuildInputs = [ pkgs.autoPatchelfHook ];
        buildInputs = runtimeLibs pkgs;
        dontConfigure = true;
        dontBuild = true;
        dontStrip = true;
        installPhase = "mkdir -p $out && cp -r . $out/";
        meta.mainProgram = "zig";
      };

      # What users get: the download if there is one for this source, else a build from source.
      zigFor = pkgs:
        let entry = prebuilt.${pkgs.stdenv.hostPlatform.system} or null;
        in if entry != null && entry.source == sourceId pkgs
          then prebuiltZig pkgs entry
          else pkgs.lib.warn "no prebuilt compiler for this source and system: building it takes 30 minutes or more (see ci/release.sh)" (llvmZig pkgs);

      # The compiler detects the native ABI from /usr/bin/env, which is missing in Nix builds,
      # including those of projects that use this compiler. nixpkgs' Zig does the same.
      patchEnvPath = pkgs: ''
        substituteInPlace lib/std/zig/system.zig \
          --replace-fail "/usr/bin/env" "${pkgs.coreutils}/bin/env"
      '';

      # Built with only a C compiler: bootstrap.c -> zig2 -> zig (stage3).
      # No LLVM, so this compiler uses the self-hosted backends and has no release
      # optimizations of its own. It is the one the correctness tests use.
      bootstrapZig = pkgs: pkgs.stdenv.mkDerivation {
        pname = "zig-parallel-sema";
        inherit version;
        src = sourceFor pkgs;
        nativeBuildInputs = [ pkgs.llvmPackages.clang ];
        # The generated zig2.c is 228 MB; compiling it needs about 8 GB of RAM.
        requiredSystemFeatures = [ "big-parallel" ];
        dontConfigure = true;
        postPatch = patchEnvPath pkgs;
        buildPhase = ''
          runHook preBuild
          export HOME=$TMPDIR
          export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-global-cache
          export ZIG_LOCAL_CACHE_DIR=$TMPDIR/zig-local-cache
          # clang 16 and later reject the implicit sinl/cosl declarations in the
          # generated compiler_rt.c. bootstrap.c takes the compiler from CC but no
          # flags, so wrap it.
          cat > cc-wrap <<EOF
          #!${pkgs.runtimeShell}
          exec ${pkgs.llvmPackages.clang}/bin/clang -Wno-error=implicit-function-declaration "\$@"
          EOF
          chmod +x cc-wrap
          ${pkgs.llvmPackages.clang}/bin/clang -o bootstrap bootstrap.c
          CC=$PWD/cc-wrap ./bootstrap
          ./zig2 build -p $out -Denable-llvm=false -Dversion-string=${version}
          runHook postBuild
        '';
        dontInstall = true;
        meta.mainProgram = "zig";
      };

      # Built against LLVM like upstream releases. Needed for the LLVM backend,
      # for -fllvm-parts (P8), and for timing numbers (P1).
      llvmZig = pkgs:
        let llvm = pkgs.llvmPackages_23;
        in pkgs.stdenv.mkDerivation {
          pname = "zig-parallel-sema-llvm";
          inherit version;
          src = sourceFor pkgs;
          # Zig links the result itself, so the C++ runtime is not in its search path by default.
          nativeBuildInputs = [ pkgs.cmake llvm.llvm.dev ]
            ++ pkgs.lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.autoPatchelfHook;
          buildInputs = runtimeLibs pkgs;
          cmakeFlags = [
            "-DZIG_VERSION=${version}"
            "-DCMAKE_BUILD_TYPE=Release"
            # The result is attached to a release: it must run on any CPU, not only the builder's.
            "-DZIG_TARGET_MCPU=baseline"
            "-DZIG_STATIC_ZLIB=OFF"
            # The language reference runs about 300 examples and is not needed to use the compiler.
            "-DZIG_EXTRA_BUILD_ARGS=-Dno-langref"
          ];
          postPatch = patchEnvPath pkgs;
          preBuild = ''
            export HOME=$TMPDIR
            export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-global-cache
          '';
          doInstallCheck = true;
          installCheckPhase = ''
            runHook preInstallCheck
            export HOME=$TMPDIR ZIG_GLOBAL_CACHE_DIR=$TMPDIR/check
            echo 'pub fn main() void { @import("std").debug.print("it runs\n", .{}); }' > hello.zig
            $out/bin/zig run --sema-threads=2 hello.zig 2>&1 | grep "it runs"
            $out/bin/zig run -OReleaseFast hello.zig 2>&1 | grep "it runs"
            runHook postInstallCheck
          '';
          meta.mainProgram = "zig";
        };

      # One test step of the source tree, run with the given compiler.
      testStep = pkgs: zig: step: pkgs.runCommand "zig-${step}" {
        nativeBuildInputs = [ zig ];
        requiredSystemFeatures = [ "big-parallel" ];
      } ''
        export HOME=$TMPDIR ZIG_GLOBAL_CACHE_DIR=$TMPDIR/g ZIG_LOCAL_CACHE_DIR=$TMPDIR/l
        cp -r ${self} src && chmod -R u+w src && cd src
        zig build ${step} -Denable-llvm=false -Dversion-string=${version} \
          -Dskip-non-native -Dskip-release -Dskip-libc -Dskip-llvm
        touch $out
      '';
    in
    {
      packages = forAll (pkgs: rec {
        default = zig;
        zig = zigFor pkgs;
        from-source = llvmZig pkgs;
        bootstrap = bootstrapZig pkgs;
      });

      # `pkgs.zig-parallel` for flakes that add this overlay. It keeps this flake's nixpkgs, whose
      # libraries the released compiler was linked against.
      overlays.default = final: prev: {
        zig-parallel = self.packages.${prev.stdenv.hostPlatform.system}.zig;
      };

      checks = forAll (pkgs:
        let zig = self.packages.${pkgs.stdenv.hostPlatform.system}.bootstrap;
        in {
          fmt = testStep pkgs zig "test-fmt";
          behavior = testStep pkgs zig "test-behavior";
          # This snapshot has no test-errors step: compile error cases run in test-cases.
          errors = testStep pkgs zig "test-cases";
          incremental = testStep pkgs zig "test-incremental";
        });

      # What ci/release.sh writes into prebuilt.json to say what a release was built from.
      sourceId = forAll sourceId;

      devShells = forAll (pkgs: {
        # For projects that use this compiler: `nix develop github:OmarSiwy/Temp_Zig_Fork`.
        default = pkgs.mkShell {
          packages = [ self.packages.${pkgs.stdenv.hostPlatform.system}.zig ];
        };
        # For working on the compiler itself: cmake, LLVM and the libraries it links.
        compiler = pkgs.mkShell {
          inputsFrom = [ self.packages.${pkgs.stdenv.hostPlatform.system}.from-source ];
        };
      });
    };
}
