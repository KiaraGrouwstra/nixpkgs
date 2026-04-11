{ mkPackage }:
mkPackage (
  {
    lib,
    layers,
    stdenv,
    fetchFromGitHub,
    ...
  }:
  [
    (layers.stdenvMkDerivation { inherit stdenv; })
    (this: old: {
      name = "write-good";
      version = "1.0.8";

      npmFetch.hash = "sha256-0M9RzyeINmUPYcLy654iI+/ehElKrhIAibpiSqlXD2A=";

      stdenvArgs = {
        src = fetchFromGitHub {
          owner = "btford";
          repo = "write-good";
          rev = "v${this.version}";
          hash = "sha256-cq3cj2BwoQMKqo3iU2l+PR/2bJIFMSTRsDGQJ06GWXk=";
        };

        dontNpmBuild = true;

        postInstall = ''
          # Remove the .bin directory as it contains broken symlinks
          rm -rf $out/lib/node_modules/write-good/node_modules/.bin
        '';
      };

      meta = {
        description = "Naive linter for English prose";
        homepage = "https://github.com/btford/write-good";
        license = lib.licenses.mit;
        mainProgram = "write-good";
        maintainers = [ ];
      };
    })
    layers.buildNpmPackage
  ]
)
