{
  description = "AI Barrier Linux static package";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-24.05";

  outputs = { self, nixpkgs }:
    let
      # Same gate as scripts/barrier-version.sh: the version the binary reports is the one packaged.
      version = builtins.head (builtins.match ".*public static let current = \"([^\"]+)\".*"
        (builtins.readFile ./Sources/AIBarrierKit/BarrierAction.swift));
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system);
    in {
      packages = forAllSystems (system:
        let pkgs = import nixpkgs { inherit system; };
        in {
          default = pkgs.pkgsStatic.stdenv.mkDerivation {
            pname = "ai-barrier";
            inherit version;
            src = self;
            strictDeps = true;
            buildPhase = ''
              make linux-static CC="$CC" VERSION="${version}"
            '';
            doCheck = true;
            checkPhase = ''
              test "$(build/ai-barrier version)" = "${version}"
              ${pkgs.file}/bin/file build/ai-barrier | ${pkgs.gnugrep}/bin/grep -q "statically linked"
            '';
            installPhase = ''
              install -D -m755 build/ai-barrier "$out/bin/ai-barrier"
              install -D -m644 packaging/linux/ai-barrier.service "$out/lib/systemd/system/ai-barrier.service"
            '';
          };
        });
      checks = forAllSystems (system: { package = self.packages.${system}.default; });
    };
}

