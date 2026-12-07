{
  lib,
  stdenvNoCC,
  fetchurl,
  nodejs,
  writeShellApplication,
}: let
  # The npm release bundles all its dependencies: no npm build needed.
  chrome-devtools-mcp = stdenvNoCC.mkDerivation (finalAttrs: {
    pname = "chrome-devtools-mcp";
    version = "1.15.0";
    src = fetchurl {
      url = "https://registry.npmjs.org/chrome-devtools-mcp/-/chrome-devtools-mcp-${finalAttrs.version}.tgz";
      hash = "sha512-aTzn91oqq4e/uHE8NJvXF21yGS4svisILdBisKJ1jx1BZEuxRbuZTokCAYe2cD7KimB3MY/PTJH4gkIPMu67Pw==";
    };
    installPhase = ''
      mkdir -p $out/lib/chrome-devtools-mcp
      cp -r . $out/lib/chrome-devtools-mcp
    '';
    meta = {
      description = "Chrome DevTools MCP server";
      homepage = "https://github.com/ChromeDevTools/chrome-devtools-mcp";
      license = lib.licenses.asl20;
    };
  });
in
  # Gemini's MCP server for the user's own Chrome window. --autoConnect
  # attaches to the running stable Chrome (remote debugging enabled once in
  # chrome://inspect/#remote-debugging); Chrome asks the user to allow each
  # connection. Idle for 10 minutes, it disconnects and Chrome's
  # "controlled by automated software" banner goes away.
  writeShellApplication {
    name = "quickshell-chrome-mcp";
    runtimeInputs = [nodejs];
    text = ''
      export CHROME_DEVTOOLS_MCP_NO_USAGE_STATISTICS=1
      exec node ${chrome-devtools-mcp}/lib/chrome-devtools-mcp/out/Default/gen/src/bin/chrome-devtools-mcp.js \
        --autoConnect \
        --no-usage-statistics \
        --no-performance-crux \
        --no-category-performance \
        --no-category-emulation \
        --no-category-memory \
        --backgroundNewPages \
        --idleTimeout 10m \
        --screenshotFormat jpeg \
        --screenshotMaxWidth 1600 \
        --workspace "$HOME" \
        --workspace "''${TMPDIR:-/tmp}" \
        "$@"
    '';
  }
