{
  description = "Zig 0.18.0-dev with parallel semantic analysis (see issue #1)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      version = "0.18.0-dev.parallel-sema";

      # Built with only a C compiler: bootstrap.c -> zig2 -> zig (stage3).
      # No LLVM, so this compiler uses the self-hosted backends and has no release
      # optimizations of its own. It is the one the correctness tests use.
      bootstrapZig = pkgs: pkgs.stdenv.mkDerivation {
        pname = "zig-parallel-sema";
        inherit version;
        src = self;
        nativeBuildInputs = [ pkgs.llvmPackages.clang ];
        # The generated zig2.c is 228 MB; compiling it needs about 8 GB of RAM.
        requiredSystemFeatures = [ "big-parallel" ];
        dontConfigure = true;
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
          src = self;
          nativeBuildInputs = [ pkgs.cmake llvm.llvm.dev ];
          buildInputs = [ pkgs.libxml2 pkgs.zlib pkgs.zstd llvm.libclang llvm.lld llvm.llvm ];
          cmakeFlags = [
            "-DZIG_VERSION=${version}"
            "-DCMAKE_BUILD_TYPE=Release"
            "-DZIG_STATIC_ZLIB=OFF"
          ];
          preBuild = ''
            export HOME=$TMPDIR
            export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-global-cache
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
          -Dskip-non-native -Dskip-release -Dskip-libc -Dskip-llvm -Dskip-cbe
        touch $out
      '';
    in
    {
      packages = forAll (pkgs: {
        default = bootstrapZig pkgs;
        zig-llvm = llvmZig pkgs;
      });

      checks = forAll (pkgs:
        let zig = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
        in {
          fmt = testStep pkgs zig "test-fmt";
          behavior = testStep pkgs zig "test-behavior";
          errors = testStep pkgs zig "test-errors";
          incremental = testStep pkgs zig "test-incremental";
        });

      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          packages = [ self.packages.${pkgs.stdenv.hostPlatform.system}.default pkgs.llvmPackages.clang ];
        };
      });
    };
}
