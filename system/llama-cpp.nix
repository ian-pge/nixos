{
  config,
  lib,
  pkgs,
  localPackages,
  ...
}: let
  # Clients use publicPort. llama-server itself listens on backendPort, behind
  # the socket-activated proxy below.
  publicPort = 8012;
  backendPort = 8013;
in {
  # CUDA-enabled packages are published separately from cache.nixos.org.
  nix.settings = {
    extra-substituters = ["https://cache.nixos-cuda.org"];
    extra-trusted-public-keys = ["cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M="];
  };

  # Qwen4-35B-A3B on the NVIDIA GPU, local only, for spelling correction
  # (Ctrl+Alt+Tab) and any OpenAI-compatible client on 127.0.0.1:8012,
  # loaded on the first request (see the proxy socket below).
  services.llama-cpp = {
    enable = true;
    # llama.cpp 1.1.1 or later reads Qwen 4's "qwen4" pre-tokenizer. The CUDA
    # build comes from cache.nixos-cuda.org.
    package = pkgs.pkgsCuda.llama-cpp;
    settings = {
      host = "127.0.0.1";
      port = backendPort;
      # The pinned GGUF lives in the Nix store, so it survives reboots.
      model = "${localPackages.qwen4Gguf}/Qwen4-35B-A3B-abliterated-UD-Q8_K_XL-00001-of-00002.gguf";
      alias = "qwen4";
      ctx-size = 32768;
      # --fit (on by default) keeps attention on the GPU and moves as many
      # expert weights to RAM as the 12 GB of VRAM require.
      flash-attn = "on";
      # Leave ~3 GB of VRAM free (default 1 GB) for voxtype's Whisper
      # large-v3-turbo (~1 GB weights + compute buffers) and the desktop;
      # otherwise dictation fails with ErrorOutOfDeviceMemory.
      fit-target = 3072;
      # Unload the model (VRAM + RAM) after 10 minutes without requests; the
      # next request reloads it (~1 min cold start, faster once in page cache).
      sleep-idle-seconds = 600;
    };
  };

  # Create the NVIDIA device nodes before the sandboxed server starts: it may
  # not load kernel modules itself.
  systemd.services.llama-cpp = {
    requires = ["llama-cpp-nvidia-init.service"];
    after = ["llama-cpp-nvidia-init.service"];
    # Not started at boot: reading the 62 GB model then saturates the disk
    # while the session starts (Hyprland 3 s -> 14 s, Quickshell 2 s -> 10 s).
    # The proxy socket below starts it on the first request instead.
    wantedBy = lib.mkForce [];
    serviceConfig = {
      # Count the service as started only once the model answers, so the proxy
      # never forwards a request to a server that is still loading.
      ExecStartPost = pkgs.writeShellScript "llama-cpp-wait-ready" ''
        until ${pkgs.curl}/bin/curl --silent --fail --output /dev/null \
          http://127.0.0.1:${toString backendPort}/health; do
          ${pkgs.coreutils}/bin/sleep 0.5
        done
      '';
      TimeoutStartSec = 300;
    };
  };

  # Socket activation: systemd holds 127.0.0.1:8012 from boot, and the first
  # connection starts llama-server and waits for the model. After that,
  # sleep-idle-seconds unloads and reloads it without stopping the service.
  systemd.sockets.llama-cpp-proxy = {
    description = "llama.cpp on-demand socket";
    wantedBy = ["sockets.target"];
    listenStreams = ["127.0.0.1:${toString publicPort}"];
  };
  systemd.services.llama-cpp-proxy = {
    description = "llama.cpp on-demand proxy";
    requires = ["llama-cpp.service"];
    after = ["llama-cpp.service"];
    serviceConfig = {
      ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd 127.0.0.1:${toString backendPort}";
      DynamicUser = true;
      PrivateTmp = true;
    };
  };
  systemd.services.llama-cpp-nvidia-init = {
    description = "Prepare NVIDIA devices for llama.cpp";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = [
        "${pkgs.nvidia-modprobe}/bin/nvidia-modprobe -c 0 -c 255"
        "${pkgs.nvidia-modprobe}/bin/nvidia-modprobe -u -c 0"
      ];
    };
  };
}
