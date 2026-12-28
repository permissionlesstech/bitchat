{
  description = "BitChat development shell (CLI tools only; Xcode builds the app)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
  };

  outputs =
    { nixpkgs, ... }:
    let
      # Expose aarch64-darwin only. Nixpkgs 26.11 dropped x86_64-darwin.
      # pkgs.swiftlint and pkgs.periphery also target aarch64-darwin only on macOS.
      system = "aarch64-darwin";
      pkgs = nixpkgs.legacyPackages.${system};

      # Pin SwiftLint to 0.65.0 to match .github/workflows/swift-tests.yml and .swiftlint.yml.
      # This keeps the local linter version aligned with CI across flake updates.
      swiftlint = pkgs.swiftlint.overrideAttrs (finalAttrs: _: {
        version = "0.65.0";
        src = pkgs.fetchurl {
          url = "https://github.com/realm/SwiftLint/releases/download/${finalAttrs.version}/portable_swiftlint.zip";
          hash = "sha256-1ssKp6L18e8wb8nje8tU3Jom+syPd4SsDD3T7M9ca6Y=";
        };
      });
    in
    {
      # Use mkShellNoCC to omit the Nix C toolchain and Apple SDK.
      # System Xcode (xcodebuild, swift, xcrun) stays active without shellHook hacks.
      devShells.${system}.default = pkgs.mkShellNoCC {
        packages = [
          pkgs.just
          # Matches PERIPHERY_VERSION (3.8.0) in .github/workflows/periphery.yml.
          pkgs.periphery
          swiftlint
        ];
      };
    };
}
